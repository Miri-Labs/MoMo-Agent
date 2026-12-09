"""Isolated read-only Dream memory curation for AGY with host-side atomic MoMoMemory commit.

The ACP session runs strictly under ReadOnlyPolicy on its own dedicated ACP client (never blocking
recording summary or morning briefing pools). It reads evidence via bounded host-mediated read ops
and emits structured JSON proposals, which the host validates and commits atomically via
`SuperAgentGateway._run_memory_tool_op`, preserving `record_superagent_memory_write`,
`auto_link_voiceprint_memory_file`, and `verify_review_receipt`.
"""
from __future__ import annotations

from collections.abc import Callable, Sequence
import contextlib
import json
from pathlib import Path
import tempfile
import threading
from types import SimpleNamespace
from typing import Any

from .acp_client import AgyAcpClient, ReadOnlyPolicy
from .oneshot import DEFAULT_ONESHOT_MODEL, AgyAcpPool, extract_json_payload

DREAM_READ_OPS: frozenset[str] = frozenset({
    "read_daily_evidence",
    "list_memory_notebooks",
    "read_memory_notebook",
    "list_recordings",
    "read_recording",
    "list_connector_activity",
    "list_people_roster",
    "session_search",
    "phone_context",
    "search_memory",
    "read_memory_evidence",
    "search_recordings",
})

DREAM_WRITE_OPS: frozenset[str] = frozenset({
    "memory",
    "update_core_memory",
    "notebook",
    "write_memory_notebook",
    "move_memory_notebook",
    "remove_memory_notebook",
    "relabel_speakers",
    "relabel_recording_speakers",
})

_FORBIDDEN_PATH_TOKENS = ("..", "\x00", ".env", "api-key", "auth.json", "momo-bridge.json")


def validate_dream_proposal(entry: Any) -> tuple[str, dict[str, Any]]:
    """Validate a single host-side Dream write proposal before touching MoMoMemory."""
    if not isinstance(entry, dict):
        raise ValueError("Proposal item must be a JSON object")
    op = str(entry.get("op") or "").strip()
    args = entry.get("args")
    if op not in DREAM_WRITE_OPS:
        raise ValueError(f"Unsupported Dream write op: {op!r}")
    if not isinstance(args, dict):
        raise ValueError(f"Dream op '{op}' requires dict args")

    if op in ("memory", "update_core_memory"):
        target = str(args.get("target") or "memory").strip().lower()
        if target not in ("memory", "user"):
            raise ValueError(f"Invalid core memory target: {target!r}")
    elif op in ("notebook", "write_memory_notebook", "move_memory_notebook", "remove_memory_notebook"):
        if op == "notebook":
            act = str(args.get("action") or "").strip().lower()
            if act not in ("write", "move", "remove"):
                raise ValueError(f"Invalid notebook write action: {act!r}")
        for key in ("path", "from_path", "to_path"):
            raw_p = args.get(key)
            if raw_p is None:
                continue
            p_str = str(raw_p).strip()
            if p_str.startswith("/") or any(tok in p_str.lower() for tok in _FORBIDDEN_PATH_TOKENS):
                raise ValueError(f"Unsafe notebook path in Dream proposal: {p_str!r}")
    norm_args = dict(args)
    if op in ("relabel_speakers", "relabel_recording_speakers"):
        if norm_args.get("from_speaker") and not norm_args.get("scope") and not norm_args.get("span_ids"):
            norm_args["scope"] = "cluster"
    return op, norm_args


def _default_host_memory_op(data_dir: Path, op: str, args: dict[str, Any], *, session_id: str) -> dict[str, Any]:
    """Delegate directly to `SuperAgentGateway._run_memory_tool_op` without duplicating MoMoMemory logic."""
    from superagent_gateway import SuperAgentGateway

    return SuperAgentGateway._run_memory_tool_op(
        SimpleNamespace(data=Path(data_dir)),
        op,
        args,
        session_id=session_id,
    )


def _build_dream_system_prompt() -> str:
    return (
        "你是 MoMo Agent 的闲时记忆整理器（Dream Memory Review），运行在严格只读沙盒中。\n"
        "禁止直接用文件系统或 shell 工具修改任何文件。\n"
        "请通过严格单条纯 JSON（不要 Markdown 代码围栏）与宿主协作：\n"
        "1. 若需进一步读取记忆活页、分页证据或录音详情，输出：\n"
        '   {"read_requests": [{"op": "list_memory_notebooks|read_memory_notebook|read_daily_evidence|list_recordings|read_recording|list_connector_activity|list_people_roster|session_search|search_memory|read_memory_evidence", "args": {...}}]}\n'
        "2. 当整理完毕，输出所有待宿主原子落盘的变更提案及最终回执：\n"
        "   {\n"
        '     "proposals": [\n'
        '       {"op": "memory", "args": {"action": "add|replace|remove", "target": "memory|user", "content": "..."}},\n'
        '       {"op": "notebook", "args": {"action": "write|move|remove", "path": "people/alice.md", "title": "...", "content": "...", "mode": "replace"}},\n'
        '       {"op": "relabel_speakers", "args": {"source_id": "...", "target_speaker": "...", "from_speaker": "...", "scope": "cluster", "span_ids": [], "reason": "...", "importance": "incidental", "benefit": "...", "supporting_source_ids": []}}\n'
        "     ],\n"
        '     "memory_review": {"outcome": "updated|no_change", "reason": "简明说明保存、合并或无需改动的原因"}\n'
        "   }\n"
        "若无需任何修改，proposals 填 [] 且 memory_review.outcome 填 no_change。"
    )


class AgyDreamRunner:
    """Runs isolated read-only Dream curation via AGY ACP and commits validated proposals through MoMoMemory."""

    def __init__(
        self,
        data_dir: Path,
        *,
        run_tool_op: Callable[..., dict[str, Any]] | None = None,
        momo_cli_path: Path | None = None,
        pool: AgyAcpPool | None = None,
        client_factory: Callable[[Path], AgyAcpClient] | None = None,
        env: dict[str, str] | None = None,
        add_dirs: Sequence[Path] = (),
        model: str = "",
        max_read_rounds: int = 6,
    ) -> None:
        self.data_dir = Path(data_dir)
        self._run_tool_op = run_tool_op
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None
        self._pool = pool
        self._client_factory = client_factory
        self._env = dict(env) if env is not None else None
        self._add_dirs = tuple(Path(d) for d in add_dirs)
        self._explicit_model = model
        self.max_read_rounds = max(1, int(max_read_rounds))

    def _resolve_model(self) -> str:
        # Default Dream curation to the fast/light Gemini model unless explicitly overridden.
        if self._explicit_model.strip():
            return self._explicit_model.strip()
        return DEFAULT_ONESHOT_MODEL

    def _exec_host_op(self, op: str, args: dict[str, Any], *, session_id: str) -> dict[str, Any]:
        if self._run_tool_op is not None:
            return self._run_tool_op(op, args, session_id=session_id)
        return _default_host_memory_op(self.data_dir, op, args, session_id=session_id)

    def run(
        self,
        session_id: str,
        prompt: str,
        *,
        stop: threading.Event | None = None,
        heartbeat: Callable[[], None] | None = None,
    ) -> str:
        from memory_review import InvalidReviewReceipt, outcome as verify_review_receipt
        from momo_memory import memory_home

        sys_prompt = _build_dream_system_prompt()
        policy = ReadOnlyPolicy(
            allowed_read_roots=(self.data_dir / "workspace",),
            momo_cli_path=self.momo_cli_path,
        )
        model = self._resolve_model()

        def _beat() -> None:
            if stop is not None and stop.is_set():
                raise TimeoutError("Memory review stopped")
            if heartbeat is not None:
                heartbeat()

        def _apply_proposals(raw_proposals: Any) -> list[dict[str, Any]]:
            results: list[dict[str, Any]] = []
            if not isinstance(raw_proposals, list):
                return results
            for entry in raw_proposals:
                _beat()
                op, args = validate_dream_proposal(entry)
                res = self._exec_host_op(op, args, session_id=session_id)
                results.append({"op": op, "result": res})
            return results

        def _run_session(client: AgyAcpClient, sid: str) -> str:
            next_input = prompt
            correction_used = False

            for _round in range(self.max_read_rounds + 2):
                _beat()
                turn = client.prompt(sid, next_input, policy=policy, timeout=180.0, stop=stop)
                _beat()
                raw_text = turn.text.strip()
                try:
                    parsed = extract_json_payload(raw_text, prefer_object=True)
                except ValueError:
                    parsed = None

                if (
                    isinstance(parsed, dict)
                    and isinstance(parsed.get("read_requests"), list)
                    and parsed["read_requests"]
                    and not parsed.get("memory_review")
                ):
                    read_results: list[dict[str, Any]] = []
                    for req in parsed["read_requests"][:8]:
                        if not isinstance(req, dict):
                            continue
                        rop = str(req.get("op") or "").strip()
                        rargs = req.get("args") if isinstance(req.get("args"), dict) else {}
                        if rop not in DREAM_READ_OPS:
                            read_results.append({"op": rop, "error": f"Read op '{rop}' is not permitted"})
                            continue
                        try:
                            read_results.append({"op": rop, "result": self._exec_host_op(rop, rargs, session_id=session_id)})
                        except Exception as exc:
                            read_results.append({"op": rop, "error": str(exc)})
                    next_input = (
                        "Host read_results:\n"
                        + json.dumps(read_results, ensure_ascii=False)[:24000]
                        + "\nContinue reading if necessary, or return your final proposals + memory_review JSON."
                    )
                    continue

                commit_results: list[dict[str, Any]] = []
                if isinstance(parsed, dict) and parsed.get("proposals"):
                    try:
                        commit_results = _apply_proposals(parsed["proposals"])
                    except ValueError as err:
                        if not correction_used:
                            correction_used = True
                            next_input = (
                                f"Host rejected invalid proposal ({err}). "
                                "Fix the proposal fields (safe relative paths only, valid op/args) and return valid JSON."
                            )
                            continue
                        raise

                if isinstance(parsed, dict) and isinstance(parsed.get("memory_review"), dict):
                    receipt_output = json.dumps({"memory_review": parsed["memory_review"]}, ensure_ascii=False)
                else:
                    receipt_output = raw_text

                try:
                    verify_review_receipt(memory_home(self.data_dir), session_id, receipt_output)
                    return receipt_output
                except InvalidReviewReceipt as err:
                    if correction_used:
                        raise
                    correction_used = True
                    next_input = (
                        f"Host receipt verification failed ({err}). "
                        + (f"Previous host commit receipts: {json.dumps(commit_results, ensure_ascii=False)}\n" if commit_results else "")
                        + "Keep already-persisted writes. If a write failed or is still needed, emit corrected proposals; "
                        'otherwise explain why no change was needed and return ONLY {"proposals": [...], "memory_review": {"outcome": "updated|no_change", "reason": "..."}}.'
                    )
            raise InvalidReviewReceipt("Dream memory review exceeded maximum read rounds without a verified receipt")

        if self._pool is not None:
            return self._pool.run_ephemeral(_run_session, system_prompt_append=sys_prompt, model=model)

        with tempfile.TemporaryDirectory(prefix="momo-agy-dream-") as tmp:
            work_dir = Path(tmp)
            client = (
                self._client_factory(work_dir)
                if self._client_factory
                else AgyAcpClient(cwd=work_dir, env=self._env, add_dirs=self._add_dirs)
            )
            try:
                client.start()
                sid = client.new_session(cwd=work_dir, system_prompt_append=sys_prompt, model=model)
                try:
                    return _run_session(client, sid)
                finally:
                    with contextlib.suppress(Exception):
                        client.close_session(sid, timeout=3.0)
            finally:
                client.close()
