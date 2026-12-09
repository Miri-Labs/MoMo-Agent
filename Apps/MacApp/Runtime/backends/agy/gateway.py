"""AgyGateway: serves MoMo's exact local Gateway HTTP/SSE contract via Antigravity ACP (zero DSH, zero Gemini API Key)."""
from __future__ import annotations

import asyncio
from collections.abc import Callable
from contextlib import suppress
import json
import logging
import os
from pathlib import Path
import threading
import time
from typing import Any
import uuid

from aiohttp import web

from backends.registry import read_configured_model
from runtime_engine import PROACTIVE_MODES, read_engine_config, write_engine_config
from superagent_gateway import SuperAgentGateway
from superagent_runtime import MOMO_PROMPT_CONFIG
from .acp_client import (
    AgyAcpClient,
    ScopedWorktreePolicy,
    format_escalations_as_momo_choices,
)
from .auth import AgyAuthProvider, record_quota_notice_if_exhausted
from .dream import AgyDreamRunner
from .oneshot import AgyAcpPool, AgyOneshotRunner, close_shared_oneshot_pool
from .triage import AgyTriageRunner, AgyWorkerRunner, WorkerTrace

log = logging.getLogger("momo.agy_gateway")

DEFAULT_AGY_CHAT_MODEL = "gemini-4-neon-high"


def _iso_now(ts: float | None = None) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts if ts is not None else time.time()))


def _materialize_momo_cli(data: Path, python_executable: Path) -> Path:
    repo = Path(__file__).resolve().parents[4]
    cli_path = Path(data) / "agy/bin/momo-cli"
    cli_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    script = (
        "#!/bin/sh\n"
        f'exec "{python_executable}" "{repo / "Apps/MacApp/Runtime/momo_cli.py"}" --data-dir "{data}" "$@"\n'
    )
    cli_path.write_text(script, encoding="utf-8")
    cli_path.chmod(0o700)
    return cli_path


class AgyGateway(SuperAgentGateway):
    """Self-contained Antigravity ACP Gateway implementing MoMo's full local HTTP/SSE contract.

    Inherits all conversation storage, SSE streaming, PushOutbox, Today/Briefing/Reading routes,
    attachment validation, and ContextStore integration from SuperAgentGateway with `manage_dsh=False`
    (zero Node/DSH subprocesses, zero Gemini API Key).
    """

    def __init__(
        self,
        data: Path,
        connection: dict[str, Any],
        *,
        python_executable: Path,
        base_env: dict[str, str],
        client_factory: Callable[[Path], AgyAcpClient] | None = None,
        manage_acp: bool = True,
    ) -> None:
        super().__init__(
            data,
            connection,
            python_executable=python_executable,
            base_env=base_env,
            manage_dsh=False,
        )
        self._client_factory = client_factory
        self._manage_acp = manage_acp
        _, cfg_model = read_configured_model(self.data)
        self.dsh_provider = "agy"
        self.model_name = cfg_model or DEFAULT_AGY_CHAT_MODEL
        self.dsh_ready = True
        self.dsh_error = None
        self._momo_cli_path = _materialize_momo_cli(self.data, self.python_executable)
        self._oneshot_pool = AgyAcpPool(client_factory=client_factory)
        self._chat_client: AgyAcpClient | None = None
        self._chat_session_id: str | None = None
        self._chat_lock = threading.Lock()
        self._active_stops: dict[str, threading.Event] = {}
        self._worker_traces: dict[str, WorkerTrace] = {}
        self._last_trigger_seq: int = 0
        self._cached_state = {
            "backend": "agy",
            "status": "ready",
            "model": self.model_name,
        }

    def _acp_env(self) -> dict[str, str]:
        env = dict(os.environ)
        env.update(self.base_env)
        env["DSH_SUPERAGENT_MOMO_CLI"] = str(self._momo_cli_path)
        env["DSH_SUPERAGENT_MOMO_WORKSPACE"] = str(self.data / "workspace")
        return env

    def _make_client(self, cwd: Path) -> AgyAcpClient:
        if self._client_factory is not None:
            return self._client_factory(cwd)
        return AgyAcpClient(cwd=cwd, env=self._acp_env())

    def _build_main_chat_system_prompt(self) -> str:
        from momo_memory import MoMoMemory

        mem_sections: list[str] = []
        with suppress(Exception):
            mem = MoMoMemory(self.data)
            for fname in ("USER.md", "MEMORY.md"):
                fpath = mem.memories_dir / fname
                if fpath.is_file():
                    content = fpath.read_text(encoding="utf-8").strip()
                    if content:
                        mem_sections.append(f"## {fname}\n{content[:4000]}")
        cli_str = str(self._momo_cli_path)
        parts = [
            MOMO_PROMPT_CONFIG["communication"],
            MOMO_PROMPT_CONFIG["scope"],
            MOMO_PROMPT_CONFIG["delivery"],
            MOMO_PROMPT_CONFIG["skills"]["momo"],
            (
                f"MoMo CLI 路径：`{cli_str}`（环境变量 `$DSH_SUPERAGENT_MOMO_CLI` 已配置）。\n"
                f"隔离工作区：`{self.data / 'workspace'}`。\n"
                "涉及工作区外修改、对外发送或不可逆操作前，先核实前提，并用 ```momo-choices 卡片请用户一键确认。"
            ),
        ]
        if mem_sections:
            parts.append("# 当前个人长期记忆快照\n\n" + "\n\n".join(mem_sections))
        return "\n\n".join(parts)

    def _ensure_chat_session(self) -> tuple[AgyAcpClient, str]:
        workspace = self.data / "workspace"
        workspace.mkdir(parents=True, exist_ok=True, mode=0o700)
        if self._chat_client is None or not self._chat_client.alive:
            if self._chat_client is not None:
                with suppress(Exception):
                    self._chat_client.close()
            self._chat_client = self._make_client(workspace)
            self._chat_client.start()
            self._chat_session_id = None

        if self._chat_session_id:
            return self._chat_client, self._chat_session_id

        # Try resuming persisted AGY chat session if available.
        saved_sid_row = self.bridge.db.execute("SELECT value FROM meta WHERE key='agy_chat_session_id'").fetchone()
        saved_sid = str(saved_sid_row[0]).strip() if saved_sid_row and saved_sid_row[0] else ""
        if saved_sid:
            try:
                self._chat_client.resume_session(saved_sid, cwd=workspace)
                self._chat_session_id = saved_sid
                return self._chat_client, saved_sid
            except Exception:
                pass

        sid = self._chat_client.new_session(
            cwd=workspace,
            system_prompt_append=self._build_main_chat_system_prompt(),
            model=self.model_name,
        )
        self._chat_session_id = sid
        with self.bridge.db:
            self.bridge.db.execute(
                "INSERT OR REPLACE INTO meta(key,value) VALUES('agy_chat_session_id',?)",
                (sid,),
            )
        return self._chat_client, sid

    # ── Lifecycle ───────────────────────────────────────────────────────────────

    async def on_startup(self, app: web.Application) -> None:
        await super().on_startup(app)
        row = self.bridge.db.execute("SELECT value FROM meta WHERE key='agy_trigger_cursor'").fetchone()
        self._last_trigger_seq = int(row[0]) if row and str(row[0]).isdigit() else 0
        if self._manage_acp:
            self._tasks.append(asyncio.create_task(self._agy_dispatch_loop()))

    async def on_cleanup(self, app: web.Application) -> None:
        for ev in list(self._active_stops.values()):
            ev.set()
        await super().on_cleanup(app)
        await asyncio.to_thread(self._close_acp_resources)

    def _close_acp_resources(self) -> None:
        with self._chat_lock:
            if self._chat_client is not None:
                with suppress(Exception):
                    self._chat_client.close()
                self._chat_client = None
                self._chat_session_id = None
        with suppress(Exception):
            self._oneshot_pool.close()
        with suppress(Exception):
            close_shared_oneshot_pool(self.data)

    # ── Direct /v1/runs (Recording summary, Morning briefing, Dream) ───────────

    def _call_configured_llm_oneshot(self, prompt: str, stop: threading.Event | None = None) -> str:
        from backends.protocols import OneshotRequest

        runner = AgyOneshotRunner(self.data, pool=self._oneshot_pool, model=self.model_name)
        return runner.complete(
            OneshotRequest(
                prompt=prompt,
                instructions="Follow the user prompt accurately.",
                max_tokens=4096,
                timeout_seconds=90.0,
                stop=stop,
                model=self.model_name,
            )
        ).text

    def _call_configured_llm_memory_review(
        self,
        session_id: str,
        prompt: str,
        stop: threading.Event | None = None,
        heartbeat=None,
    ) -> str:
        runner = AgyDreamRunner(
            self.data,
            run_tool_op=self._run_memory_tool_op,
            momo_cli_path=self._momo_cli_path,
            pool=self._oneshot_pool,
            client_factory=self._client_factory,
            model=self.model_name,
        )
        return runner.run(session_id, prompt, stop=stop, heartbeat=heartbeat)

    def _call_dsh_memory_review(self, session_id: str, prompt: str, stop: threading.Event | None = None) -> str:
        return self._call_configured_llm_memory_review(session_id, prompt, stop=stop)

    # ── Health / Capabilities / Proactive ──────────────────────────────────────

    async def handle_health(self, _: web.Request) -> web.Response:
        return web.json_response(
            {
                "status": "ok" if self.dsh_ready else "starting",
                "engine": "agy",
                "backend": "agy",
                "dsh_ready": self.dsh_ready,
            }
        )

    async def handle_capabilities(self, request: web.Request) -> web.Response:
        if refused := self._check_bearer(request):
            return refused
        cfg = read_engine_config(self.data)
        features = {
            "chat_completions": False,
            "chat_completions_streaming": False,
            "responses_api": False,
            "responses_streaming": False,
            "run_submission": True,
            "runs_idempotency": {
                "supported": True,
                "durable": True,
                "retention_seconds": self.bridge.RETENTION_SECONDS,
            },
            "run_status": True,
            "run_events_sse": True,
            "run_stop": True,
            "run_steer": True,
            "proactive_agent": True,
        }
        return web.json_response(
            {
                "object": "momo.api_server.capabilities",
                "platform": "antigravity-acp",
                "engine": "agy",
                "backend": "agy",
                "proactive_mode": cfg["proactive_mode"],
                "dsh_ready": self.dsh_ready,
                "model": self.model_name,
                "auth": {"type": "bearer", "required": True},
                "runtime": {
                    "mode": "server_agent",
                    "engine": "agy",
                    "tool_execution": "server",
                    "split_runtime": False,
                    "description": "Antigravity ACP (agy) self-contained backend bridged into MoMo Agent.",
                },
                "features": features,
                "endpoints": {
                    "health": {"method": "GET", "path": "/health"},
                    "runs": {"method": "POST", "path": "/v1/runs"},
                    "run_status": {"method": "GET", "path": "/v1/runs/{run_id}"},
                    "proactive": {"method": "GET", "path": "/momo/v1/proactive"},
                },
            }
        )

    async def handle_get_proactive(self, request: web.Request) -> web.Response:
        if refused := self._check_bearer(request):
            return refused
        cfg = read_engine_config(self.data)
        return web.json_response(
            {
                "engine": "agy",
                "backend": "agy",
                "proactive_mode": cfg["proactive_mode"],
                "dsh_ready": self.dsh_ready,
                "dsh_port": None,
                "dsh_error": self.dsh_error,
                "state": self._cached_state,
                "rules": [],
                "tickets": self._cached_tickets[:20],
                "decisions": self._cached_decisions[:20],
            }
        )

    async def handle_post_proactive(self, request: web.Request) -> web.Response:
        if refused := self._check_bearer(request):
            return refused
        body = await request.json()
        if not isinstance(body, dict):
            return web.json_response({"error": {"code": "invalid_request", "message": "JSON object required"}}, status=400)
        new_mode = body.get("proactive_mode")
        if new_mode is not None:
            if new_mode not in PROACTIVE_MODES:
                return web.json_response({"error": {"code": "invalid_request", "message": "Invalid proactive_mode"}}, status=400)
            write_engine_config(self.data, proactive_mode=new_mode)
        cfg = read_engine_config(self.data)
        return web.json_response({"engine": "agy", "proactive_mode": cfg["proactive_mode"]})

    # ── Cancellation & WorkDetail projection ───────────────────────────────────

    async def handle_stop_run(self, request: web.Request) -> web.Response:
        if refused := self._check_bearer(request):
            return refused
        run_id = request.match_info["run_id"]
        if ev := self._active_stops.get(run_id):
            ev.set()
        chat_row = self.bridge.db.execute("SELECT * FROM chat_runs WHERE run_id=?", (run_id,)).fetchone()
        if chat_row and chat_row["ticket_id"]:
            if tev := self._active_stops.get(str(chat_row["ticket_id"])):
                tev.set()
        with self.bridge.db:
            self.bridge.db.execute(
                "UPDATE chat_runs SET status='cancelled', cancellable=0, cancel_requested=1, updated_at=? WHERE run_id=?",
                (time.time(), run_id),
            )
        self._finish_run_stream(run_id, "cancelled")
        self.publish_live_state()
        return web.json_response({"run_id": run_id, "status": "cancelled"})

    async def _handle_cancel_work(self, ident: str, body: dict) -> web.Response:
        if set(body) - {"operation_id", "execution_generation", "target_run_id"} or type(body.get("execution_generation")) is not int:
            raise ValueError("Invalid cancellation")
        str(uuid.UUID(body["operation_id"]))
        ticket_id = ident.removeprefix("superagent:").removeprefix("proactive-")
        for key in (ident, ticket_id, str(body.get("target_run_id") or "")):
            if key and (ev := self._active_stops.get(key)):
                ev.set()
        self._upsert_ticket_state(ticket_id, state="ended", outcome="stopped")
        run_row = self.bridge.db.execute(
            "SELECT * FROM chat_runs WHERE work_id=? OR run_id=? OR (ticket_id IS NOT NULL AND ticket_id=?) ORDER BY seq DESC LIMIT 1",
            (ident, body.get("target_run_id") or "", ticket_id),
        ).fetchone()
        if run_row:
            if rev := self._active_stops.get(str(run_row["run_id"])):
                rev.set()
            with self.bridge.db:
                self.bridge.db.execute(
                    "UPDATE chat_runs SET status='cancelled', cancellable=0, cancel_requested=1, updated_at=? WHERE run_id=?",
                    (time.time(), run_row["run_id"]),
                )
            self._finish_run_stream(run_row["run_id"], "cancelled")
        self.publish_live_state()
        return web.json_response({"id": ident, "cancel_requested": True, "state": "cancelled"}, status=200)

    def _parse_worker_session(
        self,
        ticket_id: str,
        *,
        is_active: bool = False,
    ) -> tuple[int, int, str | None, list[dict], list[dict]]:
        trace = self._worker_traces.get(ticket_id)
        if trace is None:
            return 0, 0, None, [], []
        return (
            trace.turn_count,
            trace.step_count,
            trace.worktree_path,
            list(trace.todos),
            list(trace.activities),
        )

    def _upsert_ticket(self, ticket: dict[str, Any]) -> None:
        tid = str(ticket.get("id") or "")
        if not tid:
            return
        self._cached_tickets = [t for t in self._cached_tickets if t.get("id") != tid]
        self._cached_tickets.insert(0, ticket)
        if len(self._cached_tickets) > 60:
            self._cached_tickets = self._cached_tickets[:60]

    def _upsert_ticket_state(
        self,
        ticket_id: str,
        *,
        state: str,
        outcome: str | None = None,
        summary: str | None = None,
    ) -> None:
        now_iso = _iso_now()
        updated: list[dict[str, Any]] = []
        for t in self._cached_tickets:
            if t.get("id") == ticket_id:
                nt = dict(t)
                nt["state"] = state
                nt["updatedAt"] = now_iso
                if summary is not None:
                    nt["summary"] = summary
                if state == "ended":
                    nt["ended"] = {"outcome": outcome or "completed", "at": now_iso, "reason": summary or ""}
                updated.append(nt)
            else:
                updated.append(t)
        self._cached_tickets = updated

    def _record_decision(self, decision: dict[str, Any]) -> None:
        self._cached_decisions.insert(0, decision)
        if len(self._cached_decisions) > 60:
            self._cached_decisions = self._cached_decisions[:60]

    # ── Async Trigger Dispatch Loop (Chat + Proactive Ambient/Life Pulse) ──────

    async def _agy_dispatch_loop(self) -> None:
        while not self._stopping:
            rows = self.bridge.db.execute(
                "SELECT * FROM triggers WHERE seq > ? ORDER BY seq ASC LIMIT 20",
                (self._last_trigger_seq,),
            ).fetchall()
            if not rows:
                self._trigger_wakeup.clear()
                with suppress(asyncio.TimeoutError):
                    await asyncio.wait_for(self._trigger_wakeup.wait(), timeout=1.0)
                continue

            for row in rows:
                self._last_trigger_seq = int(row["seq"])
                with self.bridge.db:
                    self.bridge.db.execute(
                        "INSERT OR REPLACE INTO meta(key,value) VALUES('agy_trigger_cursor',?)",
                        (str(self._last_trigger_seq),),
                    )
                kind = str(row["kind"] or "")
                if kind == "chat":
                    await self._dispatch_chat_trigger(row)
                else:
                    asyncio.create_task(self._dispatch_proactive_trigger(row))

    async def _dispatch_chat_trigger(self, trig: Any) -> None:
        run_id = str(trig["run_id"] or "")
        if not run_id:
            return
        run_row = self.bridge.db.execute("SELECT * FROM chat_runs WHERE run_id=?", (run_id,)).fetchone()
        if run_row is None or run_row["status"] in ("cancelled", "completed"):
            return

        ticket_id = f"agy-chat-{uuid.uuid4().hex[:10]}"
        now = time.time()
        now_iso = _iso_now(now)
        stop_ev = threading.Event()
        self._active_stops[run_id] = stop_ev
        self._active_stops[ticket_id] = stop_ev

        trace = WorkerTrace(ticket_id=ticket_id, worktree_path=str(self.data / "workspace"))
        self._worker_traces[ticket_id] = trace

        ticket_doc: dict[str, Any] = {
            "id": ticket_id,
            "title": str(run_row["title"] or "对话处理")[:80],
            "state": "active",
            "strength": "explicit",
            "threads": [f"momo:{trig['thread_id']}"],
            "createdAt": now_iso,
            "updatedAt": now_iso,
            "directory": str(self.data / "workspace"),
        }
        self._upsert_ticket(ticket_doc)

        with self.bridge.db:
            self.bridge.db.execute(
                "UPDATE chat_runs SET status='started', ticket_id=?, updated_at=? WHERE run_id=? AND status='queued'",
                (ticket_id, now, run_id),
            )
        refreshed = self.bridge.db.execute("SELECT * FROM chat_runs WHERE run_id=?", (run_id,)).fetchone()
        if refreshed is not None:
            self.store.events.changed("run:" + run_id, "run.updated", {"run": self._project_chat_run(refreshed)})
        self.publish_live_state()

        prompt_text = str(trig["text"] or "").strip()
        cli_str = str(self._momo_cli_path)

        def _run_chat_turn() -> tuple[str, str]:
            with self._chat_lock:
                client, sid = self._ensure_chat_session()
                trace.turn_count += 1
                policy = ScopedWorktreePolicy(
                    self.data / "workspace",
                    momo_cli_path=self._momo_cli_path,
                    allowed_read_roots=(self.data / "workspace",),
                    allow_momo_cli_writes=True,
                )
                turn = client.prompt(
                    sid,
                    prompt_text,
                    policy=policy,
                    timeout=240.0,
                    stop=stop_ev,
                    on_update=lambda su: trace.record_acp_update(su, cli_path=cli_str),
                )
                reply = turn.text.strip()
                if turn.escalations and "```momo-choices" not in reply:
                    card = format_escalations_as_momo_choices(turn.escalations)
                    if card:
                        reply = (reply + "\n\n" + card).strip() if reply else card
                return reply, turn.stop_reason

        try:
            reply_text, stop_reason = await asyncio.to_thread(_run_chat_turn)
            if stop_reason == "cancelled" or stop_ev.is_set():
                self._upsert_ticket_state(ticket_id, state="ended", outcome="stopped", summary="已停止")
                with self.bridge.db:
                    self.bridge.db.execute(
                        "UPDATE chat_runs SET status='cancelled', cancellable=0, updated_at=? WHERE run_id=?",
                        (time.time(), run_id),
                    )
                self._finish_run_stream(run_id, "cancelled")
                self.publish_live_state()
                return

            if not reply_text:
                reply_text = "我刚刚没收到完整回复，你可以再说一遍试试。"
            self._upsert_ticket_state(ticket_id, state="ended", outcome="completed", summary=reply_text[:400])
            self._deliver_outbound(
                {
                    "id": f"agy-out-{run_id}",
                    "kind": "reply",
                    "text": reply_text,
                    "ticket_id": ticket_id,
                    "channel": {
                        "id": str(trig["thread_id"] or f"chat:{run_row['work_id']}"),
                        "address": {"messageId": str(trig["message_id"] or "")},
                    },
                }
            )
        except Exception as exc:
            log.warning("AGY chat turn failed (%s): %s", run_id, exc)
            notice = self._record_provider_issue(exc, provider="agy")
            if notice is None and "quota" in str(exc).lower():
                with suppress(Exception):
                    quota = await asyncio.to_thread(AgyAuthProvider().quota)
                    notice = record_quota_notice_if_exhausted(self.data, quota)
            err_msg = notice["short_error"] if notice else "Antigravity 执行失败，请稍后重试。"
            self._upsert_ticket_state(ticket_id, state="ended", outcome="failed", summary=err_msg)
            with self.bridge.db:
                self.bridge.db.execute(
                    "UPDATE chat_runs SET status='failed', error=?, cancellable=0, updated_at=? WHERE run_id=?",
                    (err_msg, time.time(), run_id),
                )
            self._finish_run_stream(run_id, "failed")
            self.publish_live_state()
        finally:
            self._active_stops.pop(run_id, None)
            self._active_stops.pop(ticket_id, None)

    async def _dispatch_proactive_trigger(self, trig: Any) -> None:
        cfg = read_engine_config(self.data)
        mode = cfg.get("proactive_mode", "auto")
        if mode == "off":
            return

        kind = str(trig["kind"] or "transcripts")
        text = str(trig["text"] or "").strip()
        title = str(trig["title"] or "后台观察").strip()
        source_id = str(trig["source_id"] or "").strip() or None
        trig_id = str(trig["id"] or f"agy-trig-{uuid.uuid4().hex[:8]}")
        if not text:
            return

        triage = AgyTriageRunner(
            self.data,
            momo_cli_path=self._momo_cli_path,
            pool=self._oneshot_pool,
            client_factory=self._client_factory,
            model=self.model_name,
        )
        try:
            decision = await asyncio.to_thread(
                triage.evaluate,
                kind=kind,
                text=text,
                title=title,
                source_id=source_id,
            )
        except Exception as exc:
            log.warning("AGY proactive triage failed (%s): %s", trig_id, exc)
            self._record_provider_issue(exc, provider="agy")
            return

        now_iso = _iso_now()
        self._record_decision(
            {
                "id": f"dec-{uuid.uuid4().hex[:10]}",
                "triggerId": trig_id,
                "kind": kind,
                "decision": decision.decision,
                "title": decision.title,
                "reason": decision.reason,
                "at": now_iso,
            }
        )

        if mode == "observe" or decision.decision == "ignore":
            self.publish_live_state()
            return

        ticket_id = f"agy-work-{uuid.uuid4().hex[:10]}"
        if decision.decision == "deposit" and isinstance(decision.deposit_note, dict):
            note = decision.deposit_note
            path = str(note.get("path") or "").strip()
            content = str(note.get("content") or "").strip()
            if path and content and ".." not in path and not path.startswith("/"):
                with suppress(Exception):
                    self._run_memory_tool_op(
                        "write_memory_notebook",
                        {
                            "path": path,
                            "title": note.get("title"),
                            "content": content,
                            "mode": str(note.get("mode") or "replace"),
                        },
                    )
            summary = f"[deposited] {decision.reason or f'已静默更新 {path}'}"
            self._upsert_ticket(
                {
                    "id": ticket_id,
                    "title": decision.title,
                    "state": "ended",
                    "strength": "inferred",
                    "threads": [f"momo:{trig['thread_id']}"],
                    "createdAt": now_iso,
                    "updatedAt": now_iso,
                    "summary": summary,
                    "ended": {"outcome": "dropped", "at": now_iso, "reason": summary},
                }
            )
            self.publish_live_state()
            return

        if decision.decision == "reply" and decision.reply_text:
            body_text = decision.reply_text
            if decision.choices and "```momo-choices" not in body_text:
                body_text += "\n\n```momo-choices\n" + json.dumps(decision.choices, ensure_ascii=False) + "\n```"
            self._upsert_ticket(
                {
                    "id": ticket_id,
                    "title": decision.title,
                    "state": "ended",
                    "strength": "inferred",
                    "threads": [f"momo:{trig['thread_id']}"],
                    "createdAt": now_iso,
                    "updatedAt": now_iso,
                    "summary": body_text[:400],
                    "ended": {"outcome": "completed", "at": now_iso, "reason": decision.reason},
                }
            )
            self._deliver_outbound(
                {
                    "id": f"agy-proactive-{ticket_id}",
                    "kind": "reply",
                    "text": body_text,
                    "ticket_id": ticket_id,
                    "channel": {"id": f"proactive:{ticket_id}"},
                }
            )
            return

        if decision.decision == "worker":
            stop_ev = threading.Event()
            self._active_stops[ticket_id] = stop_ev
            self._upsert_ticket(
                {
                    "id": ticket_id,
                    "title": decision.title,
                    "state": "active",
                    "strength": "inferred",
                    "threads": [f"momo:{trig['thread_id']}"],
                    "createdAt": now_iso,
                    "updatedAt": now_iso,
                    "mandate": {"scope": decision.worker_scope or decision.reason},
                }
            )
            self.publish_live_state()
            worker = AgyWorkerRunner(
                self.data,
                momo_cli_path=self._momo_cli_path,
                client_factory=self._client_factory,
                env=self._acp_env(),
                model=self.model_name,
            )

            def _on_trace(tr: WorkerTrace) -> None:
                self._worker_traces[ticket_id] = tr

            try:
                res = await asyncio.to_thread(
                    worker.run_task,
                    ticket_id=ticket_id,
                    title=decision.title,
                    scope=decision.worker_scope or decision.reason,
                    context_text=text,
                    stop=stop_ev,
                    on_trace=_on_trace,
                )
                if res.trace is not None:
                    self._worker_traces[ticket_id] = res.trace
                outcome = "completed" if res.status == "completed" else ("stopped" if res.status == "cancelled" else res.status)
                self._upsert_ticket_state(ticket_id, state="ended", outcome=outcome, summary=res.summary)
                if res.status == "completed" and res.reply_text:
                    self._deliver_outbound(
                        {
                            "id": f"agy-worker-{ticket_id}",
                            "kind": "reply",
                            "text": res.reply_text,
                            "ticket_id": ticket_id,
                            "channel": {"id": f"proactive:{ticket_id}"},
                        }
                    )
                else:
                    self.publish_live_state()
            except Exception as exc:
                log.warning("AGY proactive worker failed (%s): %s", ticket_id, exc)
                self._record_provider_issue(exc, provider="agy")
                self._upsert_ticket_state(ticket_id, state="ended", outcome="failed", summary=str(exc)[:200])
                self.publish_live_state()
            finally:
                self._active_stops.pop(ticket_id, None)


def run_agy_gateway(
    data: Path,
    connection: dict[str, Any],
    *,
    python_executable: Path,
    base_env: dict[str, str],
) -> None:
    """Start ContextService + AgyGateway on MoMo's configured loopback ports (zero DSH, zero Gemini API Key)."""
    from context_server import ContextService

    auth = AgyAuthProvider()
    if not auth.binary():
        raise ValueError("Antigravity CLI (agy) is not installed; install agy or switch model provider")

    context = ContextService(data, connection)
    gateway = AgyGateway(
        data,
        connection,
        python_executable=python_executable,
        base_env=base_env,
        manage_acp=True,
    )
    app = gateway.create_app()
    print(
        json.dumps(
            {
                "application": "MoMoAgent",
                "engine": "agy",
                "backend": "agy",
                "data_directory": str(data),
                "model": gateway.model_name,
            }
        ),
        flush=True,
    )

    async def start_context(_: web.Application) -> None:
        context.start()

    app.on_startup.append(start_context)
    try:
        web.run_app(app, host="127.0.0.1", port=connection["port"], print=None, access_log=None)
    finally:
        context.close()
