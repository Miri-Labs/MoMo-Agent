#!/usr/bin/env python3
"""Loopback-only demo agent for README screenshots. Never touches real user data.

Serves fictional content (content.py) through the same HTTP API the iPhone and Mac
clients use: chat, Today, memories, life-illustration stickers and status.

  python3 docs/design/readme-showcase/demo/server.py --lang zh --dir /tmp/momo-readme-demo

Writes <dir>/phone-pairing.json (copy to the simulator app's Documents as
momo-simulator-pairing.json), <dir>/showcase-timeline.json (copy as
momo-showcase-timeline.json) and a Mac preview data dir at <dir>/mac
(connection.json + api-key) for `MOMO_UI_PREVIEW=1 ... --data-dir <dir>/mac`.
Requires aiohttp (e.g. the MoMo runtime venv).
"""
import argparse
import asyncio
import datetime as dt
import hashlib
import json
import pathlib
import sys
import uuid

from aiohttp import web

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from content import CONTENT  # noqa: E402

RUN_ID = "5F12C378-A804-4E20-A46D-0000000D3E50"
CREDENTIAL = "readme-demo-local-only-credential"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lang", choices=sorted(CONTENT), default="zh")
    ap.add_argument("--port", type=int, default=19400)
    ap.add_argument("--dir", type=pathlib.Path, default=pathlib.Path("/tmp/momo-readme-demo"))
    ap.add_argument("--tz", default="Asia/Shanghai")
    ap.add_argument("--chat", choices=("showcase", "empty", "lunch-pr", "lunch-followup"), default="showcase",
                    help="empty / lunch-pr / lunch-followup: the README hero's Mac chat states")
    ap.add_argument("--decided", action="store_true", help="with --chat lunch-pr or lunch-followup: the card is already confirmed")
    a = ap.parse_args()
    if a.decided and a.chat not in ("lunch-pr", "lunch-followup"):
        ap.error("--decided needs --chat lunch-pr or lunch-followup")
    c = CONTENT[a.lang]
    from zoneinfo import ZoneInfo
    zone = ZoneInfo(a.tz)
    now = dt.datetime.now(zone)
    midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
    day = midnight.date().isoformat()

    def at(hour):
        return (midnight + dt.timedelta(hours=hour)).timestamp()

    ids = {k: str(uuid.uuid5(uuid.NAMESPACE_URL, f"momo-readme-{a.lang}-{k}")).upper() for k in ("workspace", "assistant", "instance")}
    base = f"http://127.0.0.1:{a.port}"
    connection = dict(workspace_id=ids["workspace"], assistant_id=ids["assistant"], instance_id=ids["instance"],
                      base_url=base, data_url=base + "/context")
    a.dir.mkdir(parents=True, exist_ok=True)
    (a.dir / "phone-pairing.json").write_text(json.dumps(dict(runID=RUN_ID, connection=json.dumps(connection), credential=CREDENTIAL)))
    (a.dir / "showcase-timeline.json").write_text(json.dumps([dict(hour=h, turns=t) for h, t in c["timeline"]], ensure_ascii=False))
    mac = a.dir / "mac"
    mac.mkdir(exist_ok=True)
    (mac / "api-key").write_text(CREDENTIAL)
    profile = mac / "profile"
    profile.mkdir(exist_ok=True)
    (profile / "config.yaml").write_text("provider: openai-codex\nmodel: gpt-5.4\n")

    assistant_lower = ids["assistant"].lower()
    session_id = "momo-main-" + assistant_lower

    # Chat
    CHATS = {"showcase": ("chat", None), "empty": (None, None), "lunch-pr": ("lunch_pr", "open-pr"), "lunch-followup": ("lunch_followup", "send-followup")}
    messages, runs = [], []
    run = None
    chat_key, card_id = CHATS[a.chat]
    chat = list(c[chat_key]) if chat_key else []
    if a.decided and card_id:
        chat.append(c[f"{chat_key}_opened"])
    for seq, (hour, role, text) in enumerate(chat, start=1):
        if role == "user":
            run = f"run-{seq}"
            runs.append(dict(run_id=run, session_id=session_id, status="completed", output=None, error=None, created_at=at(hour)))
        messages.append(dict(id=f"m{seq}", seq=seq, role=role, content=text, created_at=at(hour), run_id=run, operation_id=None))
    last_seq = messages[-1]["seq"] if messages else 0
    choice_states = {f"m1:{card_id}": dict(message_id="m1", card_key=card_id, card_id=card_id, card_kind="decision",
                                           disposition="proceed", status="submitted", updated_at=at(14.9))
                     } if a.decided and card_id else {}

    # Today
    images = HERE / "images"
    todos = [dict(id=f"t{i}", day=day, category=cat, title=title, detail=detail, due=due, source="", status=status,
                  completed=done, origin="", origin_day=day, carried_days=0, completion_hint="")
             for i, (cat, title, detail, due, status, done) in enumerate(c["todos"])]
    reading_items = [dict(id=f"r{i}", day=day, title=title, source=source, url=f"https://example.com/{slug}-{i}",
                          hook=hook, reason=reason, minutes=minutes, topic_slug=slug, angle="",
                          image_file=f"{a.lang}-{file}", image_is_title_card=False, opened=False, saved=False)
                     for i, (file, title, source, hook, reason, minutes, slug) in enumerate(c["reading"])]
    reading = dict(day=day, status="ready", generated_at=at(6), items=reading_items, generating=False)
    days = [(midnight - dt.timedelta(days=n)).date().isoformat() for n in range(4)]
    edition = dict(day=day, briefing_markdown=c["briefing"], briefing_generated_at=at(6.5), todos_updated_at=at(9.5),
                   updated_at=at(9.5), reading=reading, todos=todos, todos_generating=False, available_days=days,
                   edition_summaries=[dict(day=d, has_briefing=True, reading_count=3, preview="", generated_at=at(6.5) - 86400 * n)
                                      for n, d in enumerate(days)])

    # Memories
    memories = [dict(id=f"n{i}", kind=kind, basis="explicit", status="current", revision=1, evidence=[], path=path, text=text)
                for i, (path, kind, text) in enumerate(c["memories"])]

    # Stickers
    assets, stickers = {}, []
    for i, (file, h0, h1, place, summary, lat, lon) in enumerate(c["stickers"]):
        full = (images / file).read_bytes()
        thumb = (images / file.replace(".png", "-thumb.png")).read_bytes()
        sha, tsha = hashlib.sha256(full).hexdigest(), hashlib.sha256(thumb).hexdigest()
        assets[sha], assets[tsha] = full, thumb
        stickers.append(dict(id=f"sticker-{i}", deleted=False, window_start=at(h0), window_end=at(h1), logical_day=day,
                             timezone=a.tz, place=place, summary=summary, latitude=lat, longitude=lon,
                             place_start=at(h0), place_end=at(h1),
                             route_points=[dict(latitude=lat, longitude=lon, timestamp=at(h0), end_timestamp=at(h1), kind="visit", title=place)],
                             asset_sha256=sha, thumbnail_sha256=tsha, width=1024, height=1024,
                             source_ids=[f"demo-{i}"], created_at=at(h1) + 600, updated_at=at(h1) + 600))
    illustration_settings = dict(enabled=True, interval_hours=3, day_start_hour=0, provider="openai-codex", supported=True,
                                 service_status="ready", updated_at=now.timestamp(), pending_count=0, needs_review_count=0)
    status = dict(workspace_id=ids["workspace"], source_sync=True, memory_writer="SuperAgent", memory_pending=0,
                  memory_needs_review=0, memories_watermark="1", sources_watermark="1")
    summaries = {}
    sources = []
    unknown = set()

    def page(after=0, before=None):
        rows = [m for m in messages if m["seq"] > after and (before is None or m["seq"] < before)]
        return dict(data=rows, next_cursor=rows[-1]["seq"] if rows else after, has_more=False, choice_states=choice_states)

    async def handle(r: web.Request):
        p = r.path
        if r.headers.get("Authorization") != f"Bearer {CREDENTIAL}":
            return web.json_response({"error": {"code": "auth", "message": "demo credential required"}}, status=401)
        body = {}
        if r.method == "POST" and r.can_read_body and r.content_type == "application/json":
            try:
                body = await r.json()
            except Exception:
                body = {}
        q = r.query
        J = web.json_response
        # Gateway (BASE)
        if p == "/v1/capabilities":
            return J(dict(features=dict(run_submission=True, runs_idempotency=dict(supported=True, durable=True, retention_seconds=86400))))
        if p == "/transport/v1/config":
            return J(dict(enabled=False))
        if p == "/momo/v1/conversation":
            return J(dict(conversation_id="conversation-" + assistant_lower, session_id=session_id, assistant_id=ids["assistant"],
                          instance_id=ids["instance"], read_through=last_seq,
                          capabilities=dict(shared_conversation=True, server_owned_completion=True, durable_steering=True,
                                            independent_chat_while_waiting=True, system_push=False,
                                            message_idempotency=dict(supported=True, durable=True, retention_seconds=86400),
                                            message_streaming=False, conversation_events=False, recording_references=True)))
        if p == "/momo/v1/conversation/messages" and r.method == "GET":
            return J(page(int(q.get("after", 0)), int(q["before"]) if "before" in q else None))
        if p == "/momo/v1/conversation/runs":
            return J(dict(data=runs, background_work=[], next_cursor=None, has_more=False, message_states={}))
        if p == "/momo/v1/conversation/snapshot":
            return J(dict(conversation_id="conversation-" + assistant_lower, cursor=last_seq, messages=page(), runs=runs,
                          background_work=[], message_states={}, provider_notice=None))
        if p == "/momo/v1/conversation/works":
            return J(dict(active=[], recent=[], skipped=[]))
        if p == "/momo/v1/conversation/mode":
            return J(dict(mode="standard"))
        if p == "/momo/v1/conversation/push":
            return J(dict(configured=False, registered=False, enabled=False, topic="com.momoagent.ios", environment=None))
        if p in ("/momo/v1/conversation/read", "/momo/v1/conversation/push/visible", "/read", "/adopt"):
            return J({})
        if p == "/momo/v1/briefing/edition":
            d = q.get("day", day)
            return J(dict(edition, day=d)) if d == day else J(dict(edition, day=d, briefing_markdown=c["briefing"], todos=[], reading=dict(reading, day=d)))
        if p == "/momo/v1/briefing/editions":
            return J(dict(editions=edition["edition_summaries"]))
        if p == "/momo/v1/briefing/reading":
            return J(reading)
        if p.startswith("/momo/v1/briefing/reading/image/"):
            name = p.rsplit("/", 1)[-1].split("-", 1)[-1]
            f = images / name
            return web.FileResponse(f) if f.is_file() else J({"error": {"code": "missing"}}, status=404)
        # Context service (DATA)
        if p == "/context/v1/status":
            return J(status)
        if p == "/context/v1/memories":
            return J(dict(workspace_id=ids["workspace"], revision=1, items=memories, next_cursor=None))
        if p == "/context/v1/sources" and r.method == "POST":
            src = f"{body.get('library_id')}/{body.get('session_id')}"
            rev = f"{body.get('generation')}:{body.get('version')}:{body.get('text_sha256')}:{1 if body.get('deleted') else 0}"
            sources.append(src)
            return J(dict(source_id=src, source_revision=rev, revision=len(sources)))
        if p == "/context/v1/sources":
            return J(dict(items=[], next_cursor=None))
        if p == "/context/v1/summaries" and r.method == "POST":
            text = body.get("text", "")
            summary = next((v for k, v in c["summaries"].items() if k in text), text[:60])
            sid = f"summary-{len(summaries)}"
            summaries[sid] = dict(id=sid, revision=body.get("revision"), state="done", text=summary)
            return J(summaries[sid])
        if p == "/context/v1/summaries":
            s = summaries.get(q.get("id", ""))
            return J(s) if s else J({"error": {"code": "missing"}}, status=404)
        if p.endswith("/life-illustrations/settings"):
            return J(illustration_settings)
        if p.endswith("/life-illustrations/manifest"):
            return J(dict(items=stickers, next_cursor=str(len(stickers)), has_more=False))
        if "/life-illustrations/assets/" in p:
            sha = p.rsplit("/", 1)[-1]
            return web.Response(body=assets[sha], content_type="image/png") if sha in assets else J({"error": {}}, status=404)
        if p == "/context/v1/transcription/status":
            return J(dict(settings=dict(enabled=True, paused=False, vad_threshold=0.5, speaker_lock_threshold=0.7, speaker_lock_margin=0.05,
                                        window_max_seconds=30, window_flush_silence_seconds=1.2, language_hint="auto", custom_hotwords=[],
                                        audio_retention_days=30, audio_max_gb=20, auto_enroll_from_confirm=True),
                          queue=dict(pending=0, processing=0, done=12, silent=0, failed=0),
                          storage=dict(chunk_count=12, total_bytes=1, total_mb=1), voiceprint_count=2))
        if p.startswith("/context/v1/voiceprints/profiles"):
            return J(dict(profiles=[]))
        if p in ("/context/v1/device-telemetry", "/context/v1/health"):
            return J(dict(device_id=body.get("device_id"), revision=body.get("revision")))
        if p == "/context/v1/phone-sources":
            return J(dict(device_id=body.get("device_id"), kind=body.get("kind"), revision=body.get("revision")))
        if p == "/context/v1/audio/chunks/batch-status":
            return J(dict(statuses={k: dict(uploaded=True, transcription_status="done") for k in body.get("chunk_ids", [])}))
        if p.startswith("/context/v1/audio/chunks"):
            return J(dict(results=[]) if p.endswith("batch") else dict(accepted=True, deduplicated=True, chunk_id="", source_id="", sha256="", transcription_status="done"))
        if (r.method, p) not in unknown:
            unknown.add((r.method, p))
            print("unhandled", r.method, p, flush=True)
        return J({"error": {"code": "demo_missing", "message": p}}, status=404)

    async def control(r: web.Request):
        return web.json_response(dict(
            agent_online=True,
            tunnel=dict(state="connected", endpoint=None, mode="lan", provider=None, error=None, setup_command=None, configured_endpoint=None),
            backup_relay=None,
            devices=[],
            invitation=None,
            paired_device_id=None,
        ))

    async def run():
        app = web.Application(client_max_size=64 * 1024 * 1024)
        app.router.add_route("*", "/{tail:.*}", handle)
        ctrl = web.Application()
        ctrl.router.add_route("*", "/{tail:.*}", control)
        for application, port in ((app, a.port), (ctrl, a.port + 3)):
            runner = web.AppRunner(application)
            await runner.setup()
            await web.TCPSite(runner, "127.0.0.1", port).start()
        # Publish connection.json atomically only after both loopback ports are bound and ready.
        conn_tmp = mac / "connection.json.tmp"
        conn_tmp.write_text(json.dumps(connection))
        conn_tmp.replace(mac / "connection.json")
        print(f"README demo ({a.lang}) on {base}; files in {a.dir}", flush=True)
        await asyncio.Event().wait()

    asyncio.run(run())


if __name__ == "__main__":
    main()
