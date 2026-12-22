#!/usr/bin/env python3
"""Live local PoC server: Real `agy` AgyGateway (segmented_reply=True) + PR #439 Web Chat Renderer.

Boots an isolated temp-dir `AgyGateway` talking to the real `agy` ACP CLI, serves MoMo's exact
PR #439 Web renderer (`chat.css`, `chat-core.js`, `chat.js`), and streams real multi-bubble SSE
events + telemetry so you (or CUA / ego-browser) can send real messages and observe live
Muse-style multi-bubble pacing, centered 3-dot wave typing pauses, spine rounding, and barge-in.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import time
import uuid

from aiohttp import ClientSession, web

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

from backends.agy import AgyGateway, SegmentedReplyConfig
import momo_agent

WEB_DIR = ROOT / "Apps/iPhoneApp/Features/Assistant/Rendering/Web"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


POC_HTML = r"""<!doctype html>
<html lang="zh-CN" data-desktop>
<head>
  <meta charset="utf-8">
  <meta name="color-scheme" content="light dark">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>MoMo × Muse 分段回复 PoC（Real AGY）</title>
  <link rel="stylesheet" href="/renderer/vendor/katex.css">
  <link rel="stylesheet" href="/renderer/chat.css">
  <style>
    :root {
      --shell-bg: #f5f4f0;
      --panel-bg: #ffffff;
      --panel-border: rgba(28, 28, 28, 0.08);
      --accent: #1c1c1c;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --shell-bg: #141416;
        --panel-bg: #1c1c1f;
        --panel-border: rgba(255, 255, 255, 0.09);
        --accent: #f3f2ee;
      }
    }
    * { box-sizing: border-box; }
    html, body {
      margin: 0;
      padding: 0;
      height: 100%;
      background: var(--shell-bg);
      font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', sans-serif;
      overflow: hidden;
    }
    .layout {
      display: grid;
      grid-template-columns: minmax(0, 1fr) 340px;
      height: 100vh;
      max-width: 1180px;
      margin: 0 auto;
      gap: 16px;
      padding: 16px;
    }
    .chat-card {
      display: flex;
      flex-direction: column;
      background: var(--paper, #fff);
      border: 1px solid var(--panel-border);
      border-radius: 20px;
      overflow: hidden;
      box-shadow: 0 10px 34px rgba(20, 20, 20, 0.06);
      min-height: 0;
    }
    .chat-header {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 14px 20px;
      border-bottom: 1px solid var(--panel-border);
      background: var(--paper, #fff);
      flex: none;
    }
    .chat-title {
      display: flex;
      align-items: center;
      gap: 10px;
      font-size: 14px;
      font-weight: 600;
      color: var(--ink);
    }
    .badge {
      font-size: 11px;
      font-weight: 600;
      padding: 3px 8px;
      border-radius: 999px;
      background: rgba(52, 199, 89, 0.14);
      color: #1f7a38;
    }
    .status-pill {
      font-size: 12px;
      color: var(--muted);
    }
    .chat-scroll {
      flex: 1 1 auto;
      overflow-y: auto;
      padding: 8px 18px 12px;
      min-height: 0;
    }
    #transcript {
      padding-bottom: 4px !important;
    }
    #response-slot {
      padding: 0 0 8px !important;
    }
    .composer-bar {
      display: flex;
      align-items: flex-end;
      gap: 10px;
      padding: 12px 16px 14px;
      border-top: 1px solid var(--panel-border);
      background: var(--paper, #fff);
      flex: none;
    }
    #composer-input {
      flex: 1;
      min-height: 40px;
      max-height: 110px;
      resize: none;
      border: 1px solid var(--panel-border);
      border-radius: 18px;
      padding: 10px 14px;
      font: 14px/1.4 -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', sans-serif;
      background: var(--shell-bg);
      color: var(--ink);
      outline: none;
    }
    #composer-input:focus {
      border-color: rgba(28, 28, 28, 0.28);
    }
    #send-btn {
      height: 40px;
      padding: 0 18px;
      border: 0;
      border-radius: 999px;
      background: var(--accent);
      color: var(--paper, #fff);
      font-size: 13.5px;
      font-weight: 600;
      cursor: pointer;
    }
    #send-btn:disabled { opacity: 0.45; cursor: default; }
    .telemetry-card {
      display: flex;
      flex-direction: column;
      background: var(--panel-bg);
      border: 1px solid var(--panel-border);
      border-radius: 20px;
      padding: 16px;
      overflow: hidden;
      box-shadow: 0 10px 34px rgba(20, 20, 20, 0.05);
      min-height: 0;
    }
    .telemetry-title {
      font-size: 13px;
      font-weight: 600;
      color: var(--ink);
      margin: 0 0 8px;
    }
    .telemetry-meta {
      font-size: 11.5px;
      color: var(--muted);
      line-height: 1.5;
      margin-bottom: 12px;
      padding-bottom: 10px;
      border-bottom: 1px solid var(--panel-border);
    }
    .quick-prompts {
      display: flex;
      flex-wrap: wrap;
      gap: 6px;
      margin-bottom: 12px;
    }
    .quick-btn {
      font-size: 11.5px;
      padding: 5px 10px;
      border-radius: 999px;
      border: 1px solid var(--panel-border);
      background: var(--shell-bg);
      color: var(--ink);
      cursor: pointer;
    }
    .trace-list {
      flex: 1;
      overflow-y: auto;
      display: flex;
      flex-direction: column;
      gap: 6px;
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 11px;
    }
    .trace-item {
      padding: 7px 9px;
      border-radius: 10px;
      background: var(--shell-bg);
      color: var(--ink);
      line-height: 1.45;
      word-break: break-word;
    }
    .trace-item .ts {
      color: var(--muted);
      font-weight: 600;
      margin-right: 6px;
    }
    .trace-item.bubble { border-left: 3px solid #2b8a3e; }
    .trace-item.typing { border-left: 3px solid #d97706; }
    .trace-item.user { border-left: 3px solid #2563eb; }
    .trace-item.done { border-left: 3px solid #6b7280; }
  </style>
  <script defer src="/renderer/vendor/marked.js"></script>
  <script defer src="/renderer/vendor/purify.js"></script>
  <script defer src="/renderer/vendor/katex.js"></script>
  <script defer src="/renderer/vendor/remend.js"></script>
  <script defer src="/renderer/vendor/highlight.js"></script>
  <script defer src="/renderer/chat-localization.js"></script>
  <script defer src="/renderer/chat-core.js"></script>
  <script defer src="/renderer/brand-motion.js"></script>
  <script defer src="/renderer/chat.js"></script>
</head>
<body>
  <div class="layout">
    <section class="chat-card" aria-label="MoMo 分段回复 PoC">
      <header class="chat-header">
        <div class="chat-title">
          <span>Momo · 分段回复 PoC</span>
          <span class="badge">Real AGY + PR #439 UI</span>
        </div>
        <div id="status-pill" class="status-pill">就绪 · 等待发消息</div>
      </header>
      <div class="chat-scroll" id="chat-scroll">
        <div id="history-loader" role="status" aria-live="polite" hidden></div>
        <main id="transcript" aria-label="聊天记录"></main>
        <div id="response-slot">
          <div id="working" aria-hidden="true" data-animating="false" hidden>
            <span class="typing-bubble" aria-hidden="true"><span class="typing-dots"><span></span><span></span><span></span></span></span>
            <span class="activity-mark" aria-hidden="true"><img class="brand-thinking" src="/renderer/brand-thinking.png" alt=""><canvas class="brand-pebbles" width="64" height="56"></canvas></span>
            <span class="working-label activity-shimmer">正在准备回复</span>
          </div>
        </div>
        <div id="bottom"></div>
      </div>
      <form class="composer-bar" id="composer-form">
        <textarea id="composer-input" rows="1" placeholder="输入消息发给真实 agy（支持随时插话打断）…"></textarea>
        <button id="send-btn" type="submit">发送</button>
      </form>
    </section>

    <aside class="telemetry-card">
      <h2 class="telemetry-title">实时分段节奏遥测</h2>
      <div class="telemetry-meta" id="telemetry-meta">
        后端：Real <code>agy</code> ACP (`AgyGateway`)<br>
        渲染：PR #439 <code>21/6px</code> 脊柱 + <code>56×38</code> 居中三点波浪<br>
        规则：短句 1 条不拆 · 多意群 2–4 条 · 代码/列表保护
      </div>
      <div class="quick-prompts">
        <button type="button" class="quick-btn" data-prompt="晚上好呀 Momo，刚把 PR 439 合了，你觉得下一步先打磨分段节奏还是传文件卡片更好？简单聊聊">多意群对话</button>
        <button type="button" class="quick-btn" data-prompt="嗨，在吗？">短句不强拆</button>
        <button type="button" class="quick-btn" data-prompt="给我写个 3 行 Python 斐波那契函数">代码块保护</button>
      </div>
      <div class="trace-list" id="trace-list"></div>
    </aside>
  </div>

  <button id="jump" aria-label="回到最新消息" hidden>↓</button>
  <div id="announcer" class="sr-only" role="status" aria-live="polite"></div>

  <script>
  window.addEventListener('DOMContentLoaded', () => {
    const scrollBox = document.getElementById('chat-scroll');
    const form = document.getElementById('composer-form');
    const input = document.getElementById('composer-input');
    const statusPill = document.getElementById('status-pill');
    const traceList = document.getElementById('trace-list');

    const state = {
      sessionID: 'poc-agy-segmented-1',
      locale: 'zh-Hans',
      appearance: {
        dark: window.matchMedia('(prefers-color-scheme: dark)').matches,
        reduceMotion: false,
        scale: 1,
        platform: 'macos',
        desktopHeader: true,
        nativeJump: false,
      },
      messages: [],
      busy: false,
      stopped: false,
      canRegenerate: false,
      contextState: 'idle',
      waitingForReply: false,
      chatEntryReady: true,
      hasOlderMessages: false,
      loadingOlderMessages: false,
      messageFeedback: {},
      choiceStates: {},
      chatFeedbackSupported: false,
      feedbackSyncEpoch: 0,
      readingPosition: null,
    };

    const runOriginMs = new Map();
    const seenIds = new Set();

    function addTrace(cls, label, detail) {
      const div = document.createElement('div');
      div.className = `trace-item ${cls}`;
      const ts = new Date().toLocaleTimeString('zh-CN', { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });
      div.innerHTML = `<span class="ts">${ts}</span><strong>${label}</strong> ${detail}`;
      traceList.appendChild(div);
      traceList.scrollTop = traceList.scrollHeight;
    }

    function renderSnapshot() {
      if (window.MoMoChat && typeof window.MoMoChat.render === 'function') {
        window.MoMoChat.render(structuredClone(state));
      }
      requestAnimationFrame(() => {
        scrollBox.scrollTop = scrollBox.scrollHeight;
      });
    }

    function pushMessage(msg) {
      if (!msg || !msg.id || seenIds.has(msg.id)) return false;
      seenIds.add(msg.id);
      const sentAtMs = msg.created_at ? Math.round(msg.created_at * 1000) : Date.now();
      state.messages.push({
        id: msg.id,
        turnID: msg.run_id || msg.id,
        role: msg.role,
        state: 'complete',
        blocks: [{ id: `${msg.id}:text`, type: 'text', text: msg.content || '' }],
        sentAtMs,
        delivery: msg.role === 'user' ? 'delivered' : undefined,
      });
      return true;
    }

    async function sendText(raw) {
      const text = String(raw || '').trim();
      if (!text) return;
      input.value = '';
      const t0 = performance.now();
      const localId = `local-user-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
      state.busy = true;
      state.waitingForReply = true;
      statusPill.textContent = 'agy 思考中 · 三点波浪已亮起';
      addTrace('user', 'USER SEND', `「${text.slice(0, 42)}」`);
      // Optimistically render user bubble until server echoes canonical user row
      const localMsg = {
        id: localId,
        turnID: localId,
        role: 'user',
        state: 'complete',
        blocks: [{ id: `${localId}:text`, type: 'text', text }],
        sentAtMs: Date.now(),
        delivery: 'delivered',
      };
      state.messages.push(localMsg);
      renderSnapshot();

      try {
        const resp = await fetch('/api/chat', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ content: text }),
        });
        const reader = resp.body.getReader();
        const decoder = new TextDecoder();
        let buf = '';
        let activeRunId = null;
        let bubbleIdx = 0;
        let lastBubbleAt = t0;

        while (true) {
          const { value, done } = await reader.read();
          if (done) break;
          buf += decoder.decode(value, { stream: true });
          const frames = buf.split('\n\n');
          buf = frames.pop() || '';
          for (const frame of frames) {
            let evName = 'message';
            let dataLines = [];
            for (const line of frame.split('\n')) {
              if (line.startsWith('event:')) evName = line.slice(6).trim();
              else if (line.startsWith('data:')) dataLines.push(line.slice(5).trim());
            }
            if (!dataLines.length) continue;
            let payload;
            try { payload = JSON.parse(dataLines.join('\n')); } catch { continue; }

            if (evName === 'run.accepted') {
              activeRunId = payload.run_id;
              runOriginMs.set(activeRunId, t0);
              if (payload.user_message) {
                const idx = state.messages.findIndex(m => m.id === localId);
                if (idx >= 0) {
                  seenIds.add(payload.user_message.id);
                  state.messages[idx] = {
                    id: payload.user_message.id,
                    turnID: payload.user_message.run_id || activeRunId,
                    role: 'user',
                    state: 'complete',
                    blocks: [{ id: `${payload.user_message.id}:text`, type: 'text', text: payload.user_message.content }],
                    sentAtMs: Math.round((payload.user_message.created_at || Date.now() / 1000) * 1000),
                    delivery: 'read',
                  };
                  renderSnapshot();
                }
              }
            } else if (evName === 'message.committed') {
              const now = performance.now();
              const msg = payload.message;
              if (msg && msg.role === 'assistant') {
                bubbleIdx += 1;
                const sinceStart = Math.round(now - t0);
                const gap = bubbleIdx === 1 ? sinceStart : Math.round(now - lastBubbleAt);
                lastBubbleAt = now;
                pushMessage(msg);
                // Keep waitingForReply true while run is still active -> PR #439 3-dot wave glows under this bubble!
                state.busy = true;
                state.waitingForReply = true;
                renderSnapshot();
                const label = bubbleIdx === 1 ? `BUBBLE #1 (+${sinceStart}ms)` : `BUBBLE #${bubbleIdx} (gap +${gap}ms)`;
                addTrace('bubble', label, `「${(msg.content || '').slice(0, 48)}」`);
                statusPill.textContent = `已发第 ${bubbleIdx} 条 · 三点波浪等待下一条…`;
              }
            } else if (evName === 'run.completed' || evName === 'run.cancelled' || evName === 'run.failed') {
              const totalMs = Math.round(performance.now() - t0);
              state.busy = false;
              state.waitingForReply = false;
              renderSnapshot();
              statusPill.textContent = evName === 'run.completed'
                ? `完成 · 共 ${bubbleIdx} 条气泡 (${totalMs}ms)`
                : `已结束 (${evName})`;
              addTrace('done', evName.toUpperCase(), `共 ${bubbleIdx} 条气泡 · 总耗时 ${totalMs}ms`);
            }
          }
        }
      } catch (err) {
        state.busy = false;
        state.waitingForReply = false;
        renderSnapshot();
        statusPill.textContent = `出错：${err.message}`;
        addTrace('done', 'ERROR', err.message);
      }
    }

    form.addEventListener('submit', (e) => {
      e.preventDefault();
      sendText(input.value);
    });
    input.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' && !e.shiftKey) {
        e.preventDefault();
        sendText(input.value);
      }
    });
    document.querySelectorAll('.quick-btn').forEach(btn => {
      btn.addEventListener('click', () => sendText(btn.dataset.prompt));
    });

    renderSnapshot();
    window.__POC_STATE__ = state;
  });
  </script>
</body>
</html>
"""


class PocServer:
    def __init__(self, *, port: int, model: str, trace_out: Path | None = None) -> None:
        self.port = port
        self.model = model
        self.trace_out = trace_out
        self._tmp = tempfile.TemporaryDirectory(prefix="momo-agy-seg-poc-")
        self.data_dir = Path(self._tmp.name) / "agent"
        self.gw_port = _free_port()
        momo_agent.initialize(self.data_dir, self.gw_port)
        self.conn = json.loads((self.data_dir / "connection.json").read_text(encoding="utf-8"))
        self.api_key = (self.data_dir / "api-key").read_text(encoding="utf-8").strip()
        self.trace_events: list[dict] = []
        self.push_events: list[dict] = []

        self.gateway = AgyGateway(
            self.data_dir,
            self.conn,
            python_executable=Path(sys.executable),
            base_env=dict(os.environ),
            segmented_reply=True,
            segmented_reply_config=SegmentedReplyConfig(
                enabled=True,
                max_bubbles=4,
                min_first_chars=3,
                min_bubble_chars=8,
                max_total_chars=600,
                min_delay_s=0.95,
                max_delay_s=1.55,
                jitter_s=0.2,
                delay_scale=1.0,
                poll_interval_s=0.04,
            ),
        )
        self.gateway.model_name = model
        orig_push = self.gateway.push.emit

        def _spy_push(key, kind, **kwargs):
            self.push_events.append({"t_ms": int(time.time() * 1000), "key": str(key), "kind": str(kind), "run_id": kwargs.get("run_id")})
            return orig_push(key, kind, **kwargs)

        self.gateway.push.emit = _spy_push
        self.gw_runner: web.AppRunner | None = None
        self.poc_runner: web.AppRunner | None = None

    def _record(self, kind: str, **payload) -> None:
        entry = {"t_ms": int(time.time() * 1000), "mono_ms": int(time.monotonic() * 1000), "kind": kind, **payload}
        self.trace_events.append(entry)
        if self.trace_out is not None:
            self.trace_out.parent.mkdir(parents=True, exist_ok=True)
            self.trace_out.write_text(
                json.dumps(
                    {
                        "model": self.model,
                        "events": self.trace_events,
                        "push_events": self.push_events,
                        "messages": self._dump_messages(),
                    },
                    ensure_ascii=False,
                    indent=2,
                ),
                encoding="utf-8",
            )

    def _dump_messages(self) -> list[dict]:
        rows = self.gateway.store.db.execute(
            "SELECT seq, id, role, content, created_at, run_id, source_key FROM messages ORDER BY seq ASC"
        ).fetchall()
        return [dict(r) for r in rows]

    async def handle_index(self, request: web.Request) -> web.Response:
        return web.Response(text=POC_HTML, content_type="text/html", charset="utf-8")

    async def handle_state(self, request: web.Request) -> web.Response:
        runs = [
            dict(r)
            for r in self.gateway.bridge.db.execute(
                "SELECT seq, run_id, status, created_at, updated_at FROM chat_runs ORDER BY seq ASC"
            ).fetchall()
        ]
        return web.json_response(
            {
                "model": self.model,
                "messages": self._dump_messages(),
                "runs": runs,
                "events": self.trace_events,
                "push_events": self.push_events,
                "stitched_excerpt": self.gateway._recent_conversation_excerpt(limit=8),
            }
        )

    async def handle_chat(self, request: web.Request) -> web.StreamResponse:
        body = await request.json()
        content = str(body.get("content") or "").strip()
        if not content:
            return web.json_response({"error": "empty"}, status=400)
        op_id = str(uuid.uuid4())
        t0 = time.monotonic()
        self._record("user.sent", content=content, operation_id=op_id)

        resp = web.StreamResponse(
            status=200,
            headers={
                "Content-Type": "text/event-stream; charset=utf-8",
                "Cache-Control": "no-cache",
                "Connection": "keep-alive",
            },
        )
        await resp.prepare(request)

        url = f"http://127.0.0.1:{self.gw_port}/momo/v1/conversation/messages"
        headers = {
            "Authorization": f"Bearer {self.api_key}",
            "Accept": "text/event-stream",
            "Content-Type": "application/json",
        }
        async with ClientSession() as session:
            async with session.post(url, headers=headers, json={"operation_id": op_id, "content": content}) as upstream:
                buf = ""
                async for chunk in upstream.content.iter_any():
                    buf += chunk.decode("utf-8", errors="replace")
                    while "\n\n" in buf:
                        frame, buf = buf.split("\n\n", 1)
                        ev_name = ""
                        data_lines = []
                        for line in frame.splitlines():
                            if line.startswith("event:"):
                                ev_name = line[6:].strip()
                            elif line.startswith("data:"):
                                data_lines.append(line[5:].strip())
                        if data_lines:
                            try:
                                parsed = json.loads("\n".join(data_lines))
                            except Exception:
                                parsed = None
                            if isinstance(parsed, dict):
                                elapsed_ms = int((time.monotonic() - t0) * 1000)
                                if ev_name == "message.committed":
                                    msg = parsed.get("message") or {}
                                    self._record(
                                        "bubble.committed",
                                        run_id=parsed.get("run_id"),
                                        elapsed_ms=elapsed_ms,
                                        role=msg.get("role"),
                                        message_id=msg.get("id"),
                                        content=msg.get("content"),
                                    )
                                elif ev_name.startswith("run."):
                                    self._record(ev_name, run_id=parsed.get("run_id"), elapsed_ms=elapsed_ms)
                        await resp.write((frame + "\n\n").encode("utf-8"))
        await resp.write_eof()
        return resp

    async def start(self) -> None:
        gw_app = self.gateway.create_app()
        self.gw_runner = web.AppRunner(gw_app)
        await self.gw_runner.setup()
        gw_site = web.TCPSite(self.gw_runner, "127.0.0.1", self.gw_port)
        await gw_site.start()
        self.gateway.port = self.gw_port

        poc_app = web.Application()
        poc_app.router.add_get("/", self.handle_index)
        poc_app.router.add_get("/api/state", self.handle_state)
        poc_app.router.add_post("/api/chat", self.handle_chat)
        poc_app.router.add_static("/renderer", WEB_DIR)
        self.poc_runner = web.AppRunner(poc_app)
        await self.poc_runner.setup()
        poc_site = web.TCPSite(self.poc_runner, "127.0.0.1", self.port)
        await poc_site.start()
        print(
            json.dumps(
                {
                    "status": "ready",
                    "url": f"http://127.0.0.1:{self.port}/",
                    "gateway_port": self.gw_port,
                    "model": self.model,
                },
                ensure_ascii=False,
            ),
            flush=True,
        )

    async def stop(self) -> None:
        if self.poc_runner is not None:
            await self.poc_runner.cleanup()
        if self.gw_runner is not None:
            await self.gw_runner.cleanup()
        self.gateway._close_acp_resources()
        self.gateway.bridge.db.close()
        self.gateway.store.db.close()
        self._tmp.cleanup()


async def _main() -> None:
    parser = argparse.ArgumentParser(description="Live AGY Muse-style segmented reply PoC server")
    parser.add_argument("--port", type=int, default=18942)
    parser.add_argument("--model", default="gemini-4-neon-high")
    parser.add_argument("--trace-out", default="")
    args = parser.parse_args()

    srv = PocServer(
        port=args.port,
        model=args.model,
        trace_out=Path(args.trace_out) if args.trace_out else None,
    )
    await srv.start()
    stop_event = asyncio.Event()
    try:
        await stop_event.wait()
    except (KeyboardInterrupt, asyncio.CancelledError):
        pass
    finally:
        await srv.stop()


if __name__ == "__main__":
    asyncio.run(_main())
