"""Isolated read-only Dream memory curation for AGY with native HTTP MCP reads and host-side atomic commit.

The ACP session runs strictly under McpOnlyPolicy on its own dedicated ACP client (never blocking
recording summary or morning briefing pools). It reads evidence natively via official ACP HTTP MCP
(either AgyGateway's read-only capability endpoint or an ephemeral per-run loopback MCP server)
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
import time
from types import SimpleNamespace
from typing import Any

from .acp_client import AgyAcpClient, McpOnlyPolicy
from .mcp_bridge import (
    DREAM_MCP_READ_TOOLS,
    EphemeralMcpHttpServer,
    dream_readonly_tool_specs,
    execute_memory_mcp_op,
)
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


def _default_dream_base_context(data_dir: Path, session_id: str) -> str:
    """Build the same rich Dream baseline context used by SuperAgent (`USER.md`/`MEMORY.md`, compaction alerts, vault tree, recordings, connectors)."""
    from superagent_gateway import SuperAgentGateway

    system_prompt, _, _ = SuperAgentGateway._build_memory_review_session(
        SimpleNamespace(data=Path(data_dir)),
        session_id,
    )
    return system_prompt


def _build_dream_system_prompt(base_context: str = "") -> str:
    agy_protocol = (
        "## AGY 只读沙盒与原生 MCP 工具协议\n"
        "你是 MoMo Agent 的闲时记忆整理器（Dream Memory Review），当前运行在严格只读沙盒中。\n"
        "禁止使用 shell 或文件系统工具读取或修改任何文件。\n"
        "上文基线上下文提到的只读查询工具在当前会话均已通过原生 MoMo Host MCP 接入（名称带 `momo_` 前缀），请直接调用：\n"
        "- `momo_read_daily_evidence`、`momo_list_notebooks`、`momo_read_notebook`\n"
        "- `momo_list_recordings`、`momo_read_recording`、`momo_search_recordings`\n"
        "- `momo_list_connector_activity`、`momo_list_people_roster`、`momo_session_search`\n"
        "- `momo_phone_context`、`momo_search_memory`、`momo_read_memory_evidence`\n"
        "写入操作不直接经工具执行；完成全部查证后，只输出一条纯 JSON 对象（不要 Markdown 代码围栏或额外说明），由宿主校验后原子落盘：\n"
        "{\n"
        '  "proposals": [\n'
        '    {"op": "memory", "args": {"action": "add|replace|remove", "target": "memory|user", "content": "..."}},\n'
        '    {"op": "notebook", "args": {"action": "write|move|remove", "path": "people/alice.md", "title": "...", "content": "...", "mode": "replace"}},\n'
        '    {"op": "relabel_speakers", "args": {"source_id": "...", "target_speaker": "...", "from_speaker": "...", "scope": "cluster", "span_ids": [], "reason": "...", "importance": "incidental", "benefit": "...", "supporting_source_ids": []}}\n'
        "  ],\n"
        '  "memory_review": {"outcome": "updated|no_change", "reason": "简明说明保存、合并或无需改动的原因"}\n'
        "}\n"
        "若无需任何修改，proposals 填 [] 且 memory_review.outcome 填 no_change。"
    )
    cleaned = (base_context or "").strip()
    if cleaned:
        return f"{cleaned}\n\n{agy_protocol}"
    return agy_protocol


class AgyDreamRunner:
    """Runs isolated read-only Dream curation via AGY ACP native MCP and commits validated proposals via MoMoMemory."""

    def __init__(
        self,
        data_dir: Path,
        *,
        run_tool_op: Callable[..., dict[str, Any]] | None = None,
        pool: AgyAcpPool | None = None,
        client_factory: Callable[[Path], AgyAcpClient] | None = None,
        env: dict[str, str] | None = None,
        add_dirs: Sequence[Path] = (),
        mcp_servers: Sequence[dict[str, Any]] = (),
        base_system_prompt: str = "",
        model: str = "",
    ) -> None:
        self.data_dir = Path(data_dir)
        self._run_tool_op = run_tool_op
        self._pool = pool
        self._client_factory = client_factory
        self._env = dict(env) if env is not None else None
        self._add_dirs = tuple(Path(d) for d in add_dirs)
        self._mcp_servers = tuple(mcp_servers)
        self._base_system_prompt = base_system_prompt
        self._explicit_model = model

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

        base_context = self._base_system_prompt.strip() or _default_dream_base_context(self.data_dir, session_id)
        sys_prompt = _build_dream_system_prompt(base_context)
        allowed_dream_tools = (
            DREAM_MCP_READ_TOOLS
            if session_id.startswith("momo-review-")
            else (DREAM_MCP_READ_TOOLS - {"momo_read_daily_evidence"})
        )
        policy = McpOnlyPolicy(allowed_tools=allowed_dream_tools, allowed_servers=("momo",))
        model = self._resolve_model()
        last_update_beat = [0.0]

        def _beat() -> None:
            if stop is not None and stop.is_set():
                raise TimeoutError("Memory review stopped")
            if heartbeat is not None:
                heartbeat()

        def _on_update(su: dict[str, Any]) -> None:
            if stop is not None and stop.is_set():
                return
            now = time.monotonic()
            utype = str(su.get("sessionUpdate") or "")
            if utype in ("tool_call", "tool_call_update") or (now - last_update_beat[0]) >= 2.0:
                last_update_beat[0] = now
                if heartbeat is not None:
                    heartbeat()

        def _apply_proposals(raw_proposals: Any, committed: list[dict[str, Any]]) -> None:
            if not isinstance(raw_proposals, list):
                return
            # Validate every proposal upfront so a malformed later entry never leaves partial writes.
            validated = [validate_dream_proposal(entry) for entry in raw_proposals]
            for op, args in validated:
                _beat()
                res = self._exec_host_op(op, args, session_id=session_id)
                committed.append({"op": op, "result": res})

        def _ephemeral_mcp_call(tool_name: str, tool_args: dict[str, Any]) -> Any:
            _beat()
            return execute_memory_mcp_op(
                lambda host_op, host_args: self._exec_host_op(host_op, host_args, session_id=session_id),
                tool_name,
                tool_args,
            )

        def _run_session(client: AgyAcpClient, sid: str) -> str:
            next_input = prompt
            for attempt in range(2):
                _beat()
                turn = client.prompt(
                    sid,
                    next_input,
                    policy=policy,
                    timeout=300.0 if attempt == 0 else 120.0,
                    stop=stop,
                    on_update=_on_update,
                )
                _beat()
                raw_text = turn.text.strip()
                try:
                    parsed = extract_json_payload(raw_text, prefer_object=True)
                except ValueError as err:
                    if attempt == 0:
                        next_input = (
                            f"Host failed to parse JSON output ({err}). "
                            'Return ONLY one raw JSON object (no Markdown fences): '
                            '{"proposals": [...], "memory_review": {"outcome": "updated|no_change", "reason": "..."}}.'
                        )
                        continue
                    raise InvalidReviewReceipt(f"Dream output is not valid JSON: {err}") from err

                if not isinstance(parsed, dict):
                    if attempt == 0:
                        next_input = (
                            "Host expected a JSON object. Return ONLY one raw JSON object: "
                            '{"proposals": [...], "memory_review": {"outcome": "updated|no_change", "reason": "..."}}.'
                        )
                        continue
                    raise InvalidReviewReceipt("Dream output must be a JSON object")

                commit_results: list[dict[str, Any]] = []
                if parsed.get("proposals"):
                    try:
                        _apply_proposals(parsed["proposals"], commit_results)
                    except ValueError as err:
                        if attempt == 0:
                            committed_note = (
                                f"Already committed writes (DO NOT re-submit these): "
                                f"{json.dumps(commit_results, ensure_ascii=False)}\n"
                                if commit_results
                                else ""
                            )
                            next_input = (
                                f"Host rejected invalid proposal ({err}).\n"
                                f"{committed_note}"
                                "Fix only the remaining/invalid proposal fields (safe relative paths only, valid op/args) and return valid JSON."
                            )
                            continue
                        raise

                if isinstance(parsed.get("memory_review"), dict):
                    receipt_output = json.dumps({"memory_review": parsed["memory_review"]}, ensure_ascii=False)
                else:
                    receipt_output = raw_text

                try:
                    verify_review_receipt(memory_home(self.data_dir), session_id, receipt_output)
                    return receipt_output
                except InvalidReviewReceipt as err:
                    if attempt == 1:
                        raise
                    next_input = (
                        f"Host receipt verification failed ({err}). "
                        + (
                            f"Previous host commit receipts: {json.dumps(commit_results, ensure_ascii=False)}\n"
                            if commit_results
                            else ""
                        )
                        + "Keep already-persisted writes. If a write failed or is still needed, emit corrected proposals; "
                        'otherwise explain why no change was needed and return ONLY {"proposals": [...], "memory_review": {"outcome": "updated|no_change", "reason": "..."}}.'
                    )
            raise InvalidReviewReceipt("Dream memory review failed without a verified receipt")

        with contextlib.ExitStack() as stack:
            if self._mcp_servers:
                active_mcp_servers = list(self._mcp_servers)
            else:
                mcp_srv = stack.enter_context(
                    EphemeralMcpHttpServer(
                        name="momo",
                        tool_specs=dream_readonly_tool_specs(),
                        call_tool=_ephemeral_mcp_call,
                        server_name="momo-dream-mcp",
                    )
                )
                active_mcp_servers = [mcp_srv.mcp_server_config()]

            if self._pool is not None:
                return self._pool.run_ephemeral(
                    _run_session,
                    system_prompt_append=sys_prompt,
                    model=model,
                    mcp_servers=active_mcp_servers,
                )

            tmp = stack.enter_context(tempfile.TemporaryDirectory(prefix="momo-agy-dream-"))
            work_dir = Path(tmp)
            client = (
                self._client_factory(work_dir)
                if self._client_factory
                else AgyAcpClient(cwd=work_dir, env=self._env, add_dirs=self._add_dirs)
            )
            try:
                client.start()
                sid = client.new_session(
                    cwd=work_dir,
                    system_prompt_append=sys_prompt,
                    model=model,
                    mcp_servers=active_mcp_servers,
                )
                try:
                    return _run_session(client, sid)
                finally:
                    with contextlib.suppress(Exception):
                        client.close_session(sid, timeout=3.0)
            finally:
                client.close()
