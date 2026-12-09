"""Isolated read-only Dream memory curation for AGY with host-side atomic MoMoMemory commit.

The ACP session runs strictly under ReadOnlyPolicy (never writing directly to memories/ or SQLite).
Instead, it reads evidence via bounded host-mediated read ops and emits structured JSON proposals,
which the host validates and commits atomically via MoMoMemory / _run_memory_tool_op, preserving
`record_superagent_memory_write`, `auto_link_voiceprint_memory_file`, and `verify_review_receipt`.
"""
from __future__ import annotations

from collections.abc import Callable
import contextlib
import json
from pathlib import Path
import tempfile
import threading
from typing import Any

from backends.registry import read_configured_model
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
    return op, dict(args)


def _default_host_memory_op(data_dir: Path, op: str, args: dict[str, Any], *, session_id: str) -> dict[str, Any]:
    """Standalone host-side MoMoMemory / ContextStore executor for Dream when no Gateway instance is passed."""
    from context_store import ContextStore
    import memory_review
    from momo_memory import MoMoMemory, execute_memory_tool, memory_home

    notebook_home = memory_home(data_dir)
    record_write = bool(session_id and session_id.startswith(("momo-review-", "momo-transcript-")))
    norm_op = op
    if op == "memory":
        norm_op = "update_core_memory"
    elif op == "relabel_speakers":
        norm_op = "relabel_recording_speakers"
    elif op == "notebook":
        act = str(args.get("action") or "list").strip().lower()
        norm_op = {
            "list": "list_memory_notebooks",
            "read": "read_memory_notebook",
            "write": "write_memory_notebook",
            "move": "move_memory_notebook",
            "remove": "remove_memory_notebook",
        }.get(act, f"unknown_notebook_{act}")

    def _record(res: dict[str, Any]) -> dict[str, Any]:
        if record_write:
            memory_review.record_superagent_memory_write(
                notebook_home,
                session_id,
                json.dumps(res, ensure_ascii=False),
            )
        return res

    def _link_voiceprint(res: dict[str, Any], *, title: Any = None, content: Any = None, from_path: Any = None) -> None:
        written = str(res.get("path") or "")
        if res.get("success") is True and written.startswith("people/") and (data_dir / "context").exists():
            with contextlib.suppress(Exception):
                vp_store = ContextStore(data_dir / "context")
                try:
                    linked = memory_review.auto_link_voiceprint_memory_file(
                        vp_store, written, title=title, content=content, from_path=from_path
                    )
                    if linked:
                        res["linked_voiceprints"] = linked
                finally:
                    vp_store.close()

    if norm_op == "update_core_memory":
        with MoMoMemory(data_dir).store() as ms:
            res = json.loads(
                execute_memory_tool(
                    ms,
                    action=str(args.get("action") or "").strip() or None,
                    target=str(args.get("target") or "memory").strip().lower(),
                    content=args.get("content"),
                    old_text=args.get("old_text"),
                    new_text=args.get("new_text"),
                    operations=args.get("operations"),
                )
            )
        return _record(res)

    if norm_op in (
        "list_memory_notebooks",
        "read_memory_notebook",
        "write_memory_notebook",
        "move_memory_notebook",
        "remove_memory_notebook",
    ):
        mem = MoMoMemory(data_dir)
        cat = str(args.get("category") or "").strip() or None
        slug = args.get("slug")
        rel_path = str(args.get("path") or "").strip() or None
        if norm_op == "list_memory_notebooks":
            return {"success": True, "notes": mem.list_notebook(cat, path_prefix=rel_path)}
        if norm_op == "read_memory_notebook":
            return mem.read_notebook(cat or (None if rel_path else "briefing"), slug, path=rel_path)
        if norm_op == "remove_memory_notebook":
            try:
                res = mem.remove_notebook(cat, slug, path=rel_path)
            except Exception as exc:
                res = {"success": False, "error": str(exc)}
            return _record(res)
        if norm_op == "move_memory_notebook":
            try:
                res = mem.move_notebook(
                    cat,
                    slug,
                    path=str(args.get("from_path") or rel_path or "").strip() or None,
                    to_path=str(args.get("to_path") or "").strip() or None,
                    to_category=str(args.get("to_category") or "").strip() or None,
                    to_slug=args.get("to_slug"),
                    overwrite=bool(args.get("overwrite", False)),
                )
            except Exception as exc:
                res = {"success": False, "error": str(exc)}
            _link_voiceprint(res, from_path=res.get("from_path"))
            return _record(res)
        try:
            res = mem.write_notebook(
                cat or (None if rel_path else "briefing"),
                str(args.get("content") or ""),
                slug=slug,
                title=args.get("title"),
                mode=str(args.get("mode") or "replace"),
                path=rel_path,
                deduplicate_append=record_write,
            )
        except Exception as exc:
            res = {"success": False, "error": str(exc)}
        _link_voiceprint(res, title=args.get("title") or res.get("title"), content=str(args.get("content") or ""))
        return _record(res)

    if norm_op == "relabel_recording_speakers":
        store = ContextStore(data_dir / "context")
        try:
            res = store.relabel_speakers(
                str(args.get("source_id") or ""),
                str(args.get("target_speaker") or ""),
                is_owner=args.get("is_owner", False),
                from_speaker=args.get("from_speaker"),
                span_ids=args.get("span_ids") if isinstance(args.get("span_ids"), list) else None,
                scope=str(args.get("scope") or "selection"),
                reason=str(args.get("reason") or ""),
                importance=args.get("importance", "incidental"),
                benefit=args.get("benefit", ""),
                supporting_source_ids=args.get("supporting_source_ids"),
            )
        except Exception as exc:
            res = {"success": False, "error": str(exc)}
        finally:
            store.close()
        return _record(res)

    if norm_op == "read_daily_evidence":
        import daily_review

        store = ContextStore(data_dir / "context")
        try:
            return daily_review.read_page(store, args["review_id"], args.get("page"), args.get("completed_page"))
        finally:
            store.close()

    return {"success": False, "error": f"Unsupported standalone op: {norm_op}"}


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
        '       {"op": "relabel_speakers", "args": {"source_id": "...", "target_speaker": "...", "from_speaker": "...", "reason": "..."}}\n'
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
        model: str = "",
        max_read_rounds: int = 6,
    ) -> None:
        self.data_dir = Path(data_dir)
        self._run_tool_op = run_tool_op
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None
        self._pool = pool
        self._client_factory = client_factory
        self._explicit_model = model
        self.max_read_rounds = max(1, int(max_read_rounds))

    def _resolve_model(self) -> str:
        if self._explicit_model.strip():
            return self._explicit_model.strip()
        _, cfg_model = read_configured_model(self.data_dir)
        return cfg_model or DEFAULT_ONESHOT_MODEL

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
        policy = ReadOnlyPolicy(momo_cli_path=self.momo_cli_path)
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
                    parsed = extract_json_payload(raw_text)
                except ValueError:
                    parsed = None

                if isinstance(parsed, dict) and isinstance(parsed.get("read_requests"), list) and parsed["read_requests"] and not parsed.get("memory_review"):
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
            client = self._client_factory(work_dir) if self._client_factory else AgyAcpClient(cwd=work_dir)
            try:
                client.start()
                sid = client.new_session(cwd=work_dir, system_prompt_append=sys_prompt, model=model)
                try:
                    return _run_session(client, sid)
                finally:
                    client.close_session(sid)
            finally:
                client.close()
