"""Periodic low-frequency Horizon Review (幕僚长跨周巡检) & zero-threshold factual weekly activity matrix.

Architecture principles:
- Strictly read-only over `context/context.sqlite` and `memories/**/*.md`.
- Zero regex business heuristics, zero hardcoded closure wordlists, zero magic decay cutoffs:
  Python builds an unfiltered, collision-free factual weekly activity matrix + chronological
  journals + live `MIND.md`, then hands execution to MoMo's real tool-using Agent runtime
  (`AgyWorkerRunner` under AGY, or a `life_signals` Worker trigger under SuperAgent/DSH) so
  the Agent can cross-verify suspected silent threads in raw recordings, notebooks, and Feishu/email
  before deciding whether to stay silent (`[dropped]` / `[deposited]`) or surface 1–2 items.
- Durable run ledger under `memories/horizon/` (`.json` only, never polluting `.md` vault indexes).
"""
from __future__ import annotations

from collections import defaultdict
from contextlib import closing
import datetime as dt
import json
import logging
from pathlib import Path
import re
import sqlite3
import time
from typing import Any

from chat_feedback_sources import PROACTIVE_PREFERENCES_HOT_MAX_CHARS
from momo_memory import memory_home
from transcript_speakers import classify_transcript_span

log = logging.getLogger("momo.horizon_review")

DEFAULT_CONFIG: dict[str, Any] = {
    "enabled": True,
    "weekday": 6,  # 0=Monday .. 6=Sunday (default Sunday 21:00, 30m after Weekly Wrapped)
    "hour": 21,
    "minute": 0,
    "lookback_days": 45,
}

_GENERIC_SPEAKER_RE = re.compile(r"^(?:说话人|speaker|用户)\s*\d+$", re.IGNORECASE)
_EDITION_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
_JOURNAL_DATE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2})\.md$")
_CJK_ONLY_RE = re.compile(r"^[\u4e00-\u9fff]+$")
_FOCUSED_GROUP_MAX_OTHERS = 15


def horizon_dir(data: str | Path) -> Path:
    return Path(data) / "memories" / "horizon"


def _runs_dir(data: str | Path) -> Path:
    return horizon_dir(data) / "runs"


def _safe_edition_id(edition_id: str) -> str:
    cleaned = str(edition_id or "").strip()
    if not _EDITION_ID_RE.fullmatch(cleaned) or ".." in cleaned:
        raise ValueError(f"Invalid horizon review edition_id: {edition_id!r}")
    return cleaned


def _atomic_write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def read_horizon_config(data: str | Path) -> dict[str, Any]:
    cfg = dict(DEFAULT_CONFIG)
    path = horizon_dir(data) / "config.json"
    if path.is_file():
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                if "enabled" in loaded:
                    cfg["enabled"] = bool(loaded["enabled"])
                if "weekday" in loaded:
                    cfg["weekday"] = max(0, min(6, int(loaded["weekday"])))
                if "hour" in loaded:
                    cfg["hour"] = max(0, min(23, int(loaded["hour"])))
                if "minute" in loaded:
                    cfg["minute"] = max(0, min(59, int(loaded["minute"])))
                if "lookback_days" in loaded:
                    cfg["lookback_days"] = max(14, min(180, int(loaded["lookback_days"])))
        except Exception:
            pass
    return cfg


def write_horizon_config(data: str | Path, updates: dict[str, Any]) -> dict[str, Any]:
    cfg = read_horizon_config(data)
    if "enabled" in updates and updates["enabled"] is not None:
        cfg["enabled"] = bool(updates["enabled"])
    if "weekday" in updates and updates["weekday"] is not None:
        cfg["weekday"] = max(0, min(6, int(updates["weekday"])))
    if "hour" in updates and updates["hour"] is not None:
        cfg["hour"] = max(0, min(23, int(updates["hour"])))
    if "minute" in updates and updates["minute"] is not None:
        cfg["minute"] = max(0, min(59, int(updates["minute"])))
    if "lookback_days" in updates and updates["lookback_days"] is not None:
        cfg["lookback_days"] = max(14, min(180, int(updates["lookback_days"])))
    _atomic_write_json(horizon_dir(data) / "config.json", cfg)
    return cfg


def iso_week_edition_id(end_date: dt.date) -> str:
    iso_year, iso_week, _ = end_date.isocalendar()
    return f"{iso_year}-W{iso_week:02d}"


def due_horizon_window(
    data: str | Path,
    now_dt: dt.datetime | None = None,
) -> tuple[str, str] | None:
    """Return `(edition_id, as_of_day)` when a scheduled Horizon Review is due.

    Default cadence: Sunday 21:00 local time, with a 48-hour catch-up window so
    briefly asleep Macs still run once without spamming stale weeks after long outages.
    """
    cfg = read_horizon_config(data)
    if not cfg["enabled"]:
        return None
    now = now_dt or dt.datetime.now().astimezone()
    target_weekday = int(cfg["weekday"])
    target_hour = int(cfg["hour"])
    target_minute = int(cfg["minute"])

    days_since = (now.weekday() - target_weekday) % 7
    candidate_date = now.date() - dt.timedelta(days=days_since)
    trigger_dt = dt.datetime(
        candidate_date.year,
        candidate_date.month,
        candidate_date.day,
        target_hour,
        target_minute,
        tzinfo=now.tzinfo,
    )
    if trigger_dt > now:
        trigger_dt -= dt.timedelta(days=7)

    elapsed = (now - trigger_dt).total_seconds()
    if elapsed < 0 or elapsed > 48 * 3600:
        return None

    if target_weekday == 0 and target_hour < 12:
        as_of_date = trigger_dt.date() - dt.timedelta(days=1)
    else:
        as_of_date = trigger_dt.date()
    return iso_week_edition_id(as_of_date), as_of_date.isoformat()


def edition_exists(data: str | Path, edition_id: str) -> bool:
    safe_id = _safe_edition_id(edition_id)
    return (_runs_dir(data) / f"{safe_id}.json").is_file()


def archive_horizon_run(
    data: str | Path,
    *,
    edition_id: str,
    as_of: str,
    lookback_days: int,
    status: str = "dispatched",
    summary: str = "",
    work_id: str | None = None,
    message_id: str | None = None,
    delivered: bool = False,
    evidence_summary: dict[str, Any] | None = None,
    now_ts: float | None = None,
) -> Path:
    safe_id = _safe_edition_id(edition_id)
    ts = time.time() if now_ts is None else float(now_ts)
    record = {
        "edition_id": safe_id,
        "as_of": as_of,
        "lookback_days": int(lookback_days),
        "status": str(status or "dispatched"),
        "summary": str(summary or "")[:600],
        "work_id": work_id,
        "delivered": bool(delivered),
        "message_id": message_id,
        "evidence_summary": dict(evidence_summary or {}),
        "created_at": ts,
        "updated_at": ts,
    }
    path = _runs_dir(data) / f"{safe_id}.json"
    _atomic_write_json(path, record)
    return path


def record_horizon_outcome(
    data: str | Path,
    *,
    edition_id: str,
    status: str,
    delivered: bool | None = None,
    message_id: str | None = None,
    summary: str | None = None,
    work_id: str | None = None,
    now_ts: float | None = None,
) -> dict[str, Any]:
    """Update an archived Horizon Review run when the real Agent worker settles."""
    safe_id = _safe_edition_id(edition_id)
    path = _runs_dir(data) / f"{safe_id}.json"
    ts = time.time() if now_ts is None else float(now_ts)
    record: dict[str, Any] = {}
    if path.is_file():
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                record = loaded
        except Exception:
            record = {}
    record.setdefault("edition_id", safe_id)
    record.setdefault("created_at", ts)
    # Never downgrade an already-notified edition back to silent/dispatched.
    if record.get("delivered") and status in ("silent", "dispatched"):
        return record
    record["status"] = str(status)
    if delivered is not None:
        record["delivered"] = bool(delivered)
    if message_id is not None:
        record["message_id"] = message_id
    if summary is not None and str(summary).strip():
        record["summary"] = str(summary).strip()[:600]
    if work_id is not None:
        record["work_id"] = work_id
    record["updated_at"] = ts
    _atomic_write_json(path, record)
    return record


def list_archived_runs(data: str | Path, *, limit: int = 20) -> list[dict[str, Any]]:
    rdir = _runs_dir(data)
    if not rdir.is_dir():
        return []
    runs: list[dict[str, Any]] = []
    for path in sorted(rdir.glob("*.json"), reverse=True):
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                runs.append(loaded)
        except Exception:
            continue
    runs.sort(key=lambda r: (float(r.get("created_at") or 0.0), str(r.get("edition_id") or "")), reverse=True)
    return runs[: max(1, int(limit))]


def load_recent_runs(
    data: str | Path,
    *,
    limit: int = 3,
    exclude_edition_id: str | None = None,
) -> list[dict[str, Any]]:
    """Return compact recent run summaries for anti-repetition across consecutive weeks."""
    out: list[dict[str, Any]] = []
    for run in list_archived_runs(data, limit=limit + 4):
        eid = str(run.get("edition_id") or "")
        if exclude_edition_id and eid == exclude_edition_id:
            continue
        out.append({
            "edition_id": eid,
            "as_of": run.get("as_of"),
            "status": run.get("status"),
            "delivered": bool(run.get("delivered")),
            "summary": run.get("summary") or "",
        })
        if len(out) >= limit:
            break
    return out


def _ro_connect(path: Path) -> sqlite3.Connection | None:
    if not path.is_file():
        return None
    try:
        con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
        con.row_factory = sqlite3.Row
        return con
    except sqlite3.Error:
        return None


def _table_exists(con: sqlite3.Connection, table: str) -> bool:
    row = con.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone()
    return row is not None


def _resolve_vault_dir(data_dir: Path) -> Path:
    direct = data_dir / "memories"
    if direct.is_dir():
        return direct
    alt = memory_home(data_dir) / "memories"
    if alt.is_dir():
        return alt
    return direct


def _extract_parenthetical_inner(text: str) -> str:
    for open_ch, close_ch in (("（", "）"), ("(", ")")):
        start = text.find(open_ch)
        if start != -1:
            end = text.find(close_ch, start + 1)
            if end != -1:
                return text[start + 1 : end].strip()
    return ""


def _parse_person_card_aliases(path: Path) -> tuple[str, list[str]]:
    """Extract canonical name and explicitly listed aliases from a `people/*.md` card."""
    canonical = path.stem.strip()
    aliases: list[str] = [canonical] if canonical else []
    try:
        head = path.read_text(encoding="utf-8", errors="ignore")[:1200]
    except OSError:
        return canonical, aliases

    lines = head.splitlines()
    # Optional YAML frontmatter aliases
    if lines and lines[0].strip() == "---":
        for line in lines[1:25]:
            stripped = line.strip()
            if stripped == "---":
                break
            if stripped.lower().startswith("aliases:"):
                raw_val = stripped.split(":", 1)[1].strip().strip("[]")
                for part in re.split(r"[,，/、|]", raw_val):
                    tok = part.strip().strip("'\"")
                    if tok:
                        aliases.append(tok)

    # H1 heading: e.g. `# 林明轩 · 产品协作（明宣 / Mingxuan）`
    for line in lines[:20]:
        stripped = line.strip()
        if stripped.startswith("# "):
            heading = stripped[2:].strip()
            primary = re.split(r"[·|—–-]", heading, maxsplit=1)[0].strip()
            inner_primary = _extract_parenthetical_inner(primary)
            if inner_primary:
                primary_clean = primary.split("（", 1)[0].split("(", 1)[0].strip()
                if primary_clean:
                    aliases.append(primary_clean)
                for part in re.split(r"[,，/、|]", inner_primary):
                    tok = part.strip()
                    if tok:
                        aliases.append(tok)
            elif primary:
                aliases.append(primary)
            inner_heading = _extract_parenthetical_inner(heading)
            if inner_heading and inner_heading != inner_primary:
                for part in re.split(r"[,，/、|]", inner_heading):
                    tok = part.strip()
                    if tok and len(tok) <= 24:
                        aliases.append(tok)
            break

    # Deduplicate while preserving order
    seen: set[str] = set()
    uniq: list[str] = []
    for a in aliases:
        key = a.lower()
        if a and key not in seen:
            seen.add(key)
            uniq.append(a)
    return canonical, uniq


class _EntityResolver:
    """Collision-free entity canonicalizer built from `voice_profiles` and `people/*.md`.

    Strictly avoids naive substring matching (e.g. preventing an internal colleague alias
    from colliding with an external contact whose full name contains similar characters).
    """

    def __init__(self, vault_dir: Path, con: sqlite3.Connection | None, tables: set[str]) -> None:
        self.owner_keys: set[str] = {"我", "本人", "owner", "me", "user"}
        alias_candidates: dict[str, set[str]] = defaultdict(set)
        known_canonicals: set[str] = set()

        # 1. Load people/*.md cards first
        people_dir = vault_dir / "people"
        if people_dir.is_dir():
            for md_path in sorted(people_dir.glob("*.md")):
                if md_path.is_symlink() or not md_path.is_file():
                    continue
                canonical, aliases = _parse_person_card_aliases(md_path)
                if not canonical:
                    continue
                known_canonicals.add(canonical)
                for a in aliases:
                    alias_candidates[a.lower()].add(canonical)

        # 2. Load voice_profiles from context.sqlite
        if con is not None and "voice_profiles" in tables:
            for row in con.execute("SELECT name, aliases, memory_file, is_owner FROM voice_profiles"):
                raw_name = str(row["name"] or "").strip()
                try:
                    vp_aliases = [str(a).strip() for a in json.loads(row["aliases"] or "[]") if str(a).strip()]
                except Exception:
                    vp_aliases = []
                if row["is_owner"]:
                    if raw_name:
                        self.owner_keys.add(raw_name.lower())
                    for a in vp_aliases:
                        self.owner_keys.add(a.lower())
                    continue

                mf = str(row["memory_file"] or "").strip()
                canonical = ""
                if mf.startswith("people/") and mf.endswith(".md"):
                    stem = Path(mf).stem.strip()
                    if stem:
                        canonical = stem
                if not canonical:
                    canonical = raw_name
                if not canonical:
                    continue
                known_canonicals.add(canonical)
                alias_candidates[canonical.lower()].add(canonical)
                if raw_name:
                    alias_candidates[raw_name.lower()].add(canonical)
                for a in vp_aliases:
                    alias_candidates[a.lower()].add(canonical)

        # 3. Extract owner name from Feishu `我（...）` sender strings
        if con is not None and "connector_items" in tables:
            for row in con.execute(
                "SELECT DISTINCT sender FROM connector_items WHERE sender LIKE '我（%' OR sender LIKE '我(%' LIMIT 8"
            ):
                s = str(row["sender"] or "").strip()
                if s:
                    self.owner_keys.add(s.lower())
                    inner = _extract_parenthetical_inner(s)
                    if inner:
                        self.owner_keys.add(inner.lower())

        # 4. Commit ONLY unambiguous exact aliases
        self.exact_map: dict[str, str] = {
            alias_l: next(iter(targets))
            for alias_l, targets in alias_candidates.items()
            if len(targets) == 1
        }

        # 5. Unambiguous 2-char CJK given-name suffix fallback (for 3-char Chinese canonical names)
        suffix_candidates: dict[str, set[str]] = defaultdict(set)
        for cname in known_canonicals:
            if len(cname) == 3 and _CJK_ONLY_RE.fullmatch(cname):
                suffix = cname[1:]
                if suffix.lower() not in self.exact_map:
                    suffix_candidates[suffix.lower()].add(cname)
        self.suffix_map: dict[str, str] = {
            suf: next(iter(targets))
            for suf, targets in suffix_candidates.items()
            if len(targets) == 1
        }

    def is_owner_or_generic(self, name: str) -> bool:
        cleaned = str(name or "").strip()
        if not cleaned:
            return True
        low = cleaned.lower()
        if low in self.owner_keys or cleaned.startswith(("我（", "我(")):
            return True
        return bool(_GENERIC_SPEAKER_RE.fullmatch(cleaned))

    def canonicalize(self, raw_name: str) -> str:
        cleaned = str(raw_name or "").strip()
        if not cleaned:
            return ""
        low = cleaned.lower()
        if low in self.exact_map:
            return self.exact_map[low]
        if low in self.suffix_map:
            return self.suffix_map[low]
        # Handle bilingual display names like "Mingxuan ZHOU 周明宣" or "Alex Chen (陈晨)":
        # match ONLY if an exact token equals a known canonical/alias — never arbitrary substrings.
        tokens = [t.strip("()（）[]【】") for t in re.split(r"[\s/·]+", cleaned) if t.strip("()（）[]【】")]
        if len(tokens) > 1:
            hits = {self.exact_map[t.lower()] for t in tokens if t.lower() in self.exact_map}
            if len(hits) == 1:
                return next(iter(hits))
        return cleaned


def _resolve_as_of_date(
    as_of: str | dt.date | dt.datetime | None,
    tz: dt.tzinfo,
) -> dt.date:
    if as_of is None:
        return dt.datetime.now(tz).date()
    if isinstance(as_of, dt.datetime):
        return as_of.astimezone(tz).date() if as_of.tzinfo else as_of.date()
    if isinstance(as_of, dt.date):
        return as_of
    return dt.date.fromisoformat(str(as_of).strip()[:10])


def _iso_week_slots(start_date: dt.date, end_date: dt.date) -> list[tuple[tuple[int, int], str]]:
    """Return ordered `((iso_year, iso_week), display_label)` slots covering `[start_date, end_date]`."""
    seen: list[tuple[int, int]] = []
    cur = start_date
    while cur <= end_date:
        y, w, _ = cur.isocalendar()
        key = (y, w)
        if not seen or seen[-1] != key:
            seen.append(key)
        cur += dt.timedelta(days=1)
    years = {y for y, _ in seen}
    multi_year = len(years) > 1
    return [
        (key, f"{key[0] % 100:02d}-W{key[1]:02d}" if multi_year else f"W{key[1]:02d}")
        for key in seen
    ]


def _clean_preview(text: str, max_chars: int = 140) -> str:
    one_line = " ".join(str(text or "").replace("|", "/").split()).strip()
    if len(one_line) <= max_chars:
        return one_line
    return one_line[: max_chars - 1].rstrip() + "…"


def _format_channel_label(connector: str, channel: str, looks_dm: bool) -> str:
    if connector == "email":
        return "邮件"
    if looks_dm:
        return "飞书私聊"
    ch = str(channel or "").strip()
    if ch.startswith("飞书群·"):
        ch = ch[4:].strip()
    elif ch.startswith("飞书群 "):
        ch = ch[4:].strip()
    return f"飞书群:{ch[:18]}" if ch else "飞书群"


def build_weekly_activity_matrix(
    data_dir: str | Path,
    *,
    as_of: str | dt.date | dt.datetime | None = None,
    lookback_days: int = 45,
    local_tz: dt.tzinfo | None = None,
) -> dict[str, Any]:
    """Build a zero-threshold, purely factual cross-channel weekly activity matrix.

    Reads `context/context.sqlite` strictly read-only up to `as_of` (inclusive, zero future
    leakage) and aggregates active calendar days per ISO week across Feishu DMs/focused groups,
    emails, and voice recording spans, paired with each entity's raw latest visible interaction.
    """
    base = Path(data_dir)
    tz = local_tz or dt.datetime.now().astimezone().tzinfo or dt.timezone.utc
    end_date = _resolve_as_of_date(as_of, tz)
    span_days = max(7, min(180, int(lookback_days)))
    start_date = end_date - dt.timedelta(days=span_days - 1)
    start_ts = dt.datetime(start_date.year, start_date.month, start_date.day, 0, 0, 0, tzinfo=tz).timestamp()
    end_ts = dt.datetime(end_date.year, end_date.month, end_date.day, 23, 59, 59, 999999, tzinfo=tz).timestamp()

    week_slots = _iso_week_slots(start_date, end_date)
    week_key_to_label = {k: lbl for k, lbl in week_slots}
    week_labels = [lbl for _, lbl in week_slots]

    vault_dir = _resolve_vault_dir(base)
    ctx_path = base / "context" / "context.sqlite"
    entities: dict[str, dict[str, Any]] = {}

    def _record(entity: str, ts: float, channel: str, preview: str) -> None:
        if not entity:
            return
        local_dt = dt.datetime.fromtimestamp(ts, tz)
        day_date = local_dt.date()
        if day_date < start_date or day_date > end_date:
            return
        iso_y, iso_w, _ = day_date.isocalendar()
        wk_lbl = week_key_to_label.get((iso_y, iso_w))
        if not wk_lbl:
            return
        day_str = day_date.isoformat()
        bucket = entities.setdefault(
            entity,
            {
                "name": entity,
                "week_days": {lbl: set() for lbl in week_labels},
                "all_days": set(),
                "last_ts": -1.0,
                "last_day": "",
                "last_channel": "",
                "last_preview": "",
            },
        )
        bucket["week_days"][wk_lbl].add(day_str)
        bucket["all_days"].add(day_str)
        if ts >= bucket["last_ts"]:
            bucket["last_ts"] = ts
            bucket["last_day"] = day_str
            bucket["last_channel"] = channel
            bucket["last_preview"] = preview

    con = _ro_connect(ctx_path)
    if con is not None:
        with closing(con) as db:
            tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
            resolver = _EntityResolver(vault_dir, db, tables)

            # 1. Connector items (Feishu DMs, focused groups <= 15 participants, Email)
            if "connector_items" in tables:
                raw_rows = db.execute(
                    """
                    SELECT connector, item_type, thread_id, title, sender, channel,
                           occurred_at, content,
                           json_extract(metadata, '$.policy_action') AS policy_action,
                           json_extract(metadata, '$.sender_id') AS sender_id,
                           json_extract(metadata, '$.msg_type') AS msg_type,
                           json_extract(metadata, '$.is_self') AS is_self,
                           json_extract(metadata, '$.chat_type') AS chat_type
                    FROM connector_items
                    WHERE connector IN ('feishu', 'email')
                      AND occurred_at >= ? AND occurred_at <= ?
                    ORDER BY occurred_at ASC
                    """,
                    (start_ts, end_ts),
                ).fetchall()

                # Pass 1: canonicalize Feishu sender_id -> best human display name, and group by thread
                sid_best_name: dict[str, str] = {}
                filtered_rows: list[dict[str, Any]] = []
                for r in raw_rows:
                    if str(r["policy_action"] or "").lower() in ("drop", "archive_only"):
                        continue
                    connector = str(r["connector"] or "").lower()
                    item_type = str(r["item_type"] or "").lower()
                    if connector == "feishu" and item_type not in ("feishu_message", "message", ""):
                        continue
                    sid = str(r["sender_id"] or "").strip()
                    msg_type = str(r["msg_type"] or "").lower()
                    if sid.lower().startswith("cli_") or msg_type in ("interactive", "system"):
                        continue
                    sender = str(r["sender"] or "").strip()
                    is_self = bool(r["is_self"]) or (
                        bool(sender) and (sender.lower() in resolver.owner_keys or sender.startswith(("我（", "我(")))
                    )
                    if sid and sender and not is_self and not resolver.is_owner_or_generic(sender):
                        # Prefer a non-generic human display name for this sender_id
                        prev = sid_best_name.get(sid)
                        if not prev or len(sender) > len(prev):
                            sid_best_name[sid] = sender
                    filtered_rows.append({
                        "connector": connector,
                        "thread_id": str(r["thread_id"] or ""),
                        "title": str(r["title"] or ""),
                        "channel": str(r["channel"] or ""),
                        "chat_type": str(r["chat_type"] or "").lower(),
                        "sender": sender,
                        "sender_id": sid,
                        "is_self": is_self,
                        "occurred_at": float(r["occurred_at"]),
                        "content": str(r["content"] or ""),
                    })

                thread_events: dict[str, list[dict[str, Any]]] = defaultdict(list)
                for ev in filtered_rows:
                    tid = ev["thread_id"] or f"{ev['connector']}:{ev['channel']}:{ev['title']}"
                    thread_events[tid].append(ev)

                for tid, evs in thread_events.items():
                    connector = evs[0]["connector"]
                    channel = evs[0]["channel"]
                    title = evs[0]["title"]
                    chat_type = evs[0]["chat_type"]
                    looks_dm = (
                        channel.startswith("飞书私聊")
                        or title.startswith("飞书私聊")
                        or chat_type in ("p2p", "dm", "direct")
                    )
                    others_set: set[str] = set()
                    for ev in evs:
                        if ev["is_self"]:
                            continue
                        raw_sender = sid_best_name.get(ev["sender_id"], ev["sender"]) if ev["sender_id"] else ev["sender"]
                        if resolver.is_owner_or_generic(raw_sender):
                            continue
                        others_set.add(resolver.canonicalize(raw_sender))

                    # Also infer DM counterpart from `飞书私聊 · <姓名>` when owner sent all recent messages
                    dm_peer: str | None = None
                    if looks_dm:
                        if len(others_set) == 1:
                            dm_peer = next(iter(others_set))
                        elif not others_set:
                            for candidate_label in (channel, title):
                                if "·" in candidate_label:
                                    tail = candidate_label.split("·", 1)[1].strip()
                                    if tail and not resolver.is_owner_or_generic(tail):
                                        dm_peer = resolver.canonicalize(tail)
                                        break
                    elif connector == "feishu" and len(others_set) > _FOCUSED_GROUP_MAX_OTHERS:
                        # Skip broadcast / giant company-wide channels (matching memory_graph scope)
                        continue

                    ch_label = _format_channel_label(connector, channel, looks_dm)
                    for ev in evs:
                        snippet = _clean_preview(ev["content"] or ev["title"])
                        if ev["is_self"]:
                            if looks_dm and dm_peer:
                                _record(dm_peer, ev["occurred_at"], ch_label, f"[我发] {snippet}" if snippet else "[我发消息]")
                            continue
                        raw_sender = sid_best_name.get(ev["sender_id"], ev["sender"]) if ev["sender_id"] else ev["sender"]
                        if resolver.is_owner_or_generic(raw_sender):
                            continue
                        canonical = resolver.canonicalize(raw_sender)
                        _record(canonical, ev["occurred_at"], ch_label, snippet or "(无文本预览)")

            # 2. Voice recording spans (`sources` + `span_speaker_overrides`)
            if "sources" in tables:
                overrides: dict[tuple[str, str], tuple[str, int]] = {}
                if "span_speaker_overrides" in tables:
                    for ov in db.execute("SELECT source_id, span_id, speaker, is_owner FROM span_speaker_overrides"):
                        overrides[(str(ov["source_id"]), str(ov["span_id"]))] = (
                            str(ov["speaker"] or ""),
                            int(ov["is_owner"] or 0),
                        )

                src_rows = db.execute(
                    "SELECT id, payload FROM sources WHERE deleted = 0 AND updated >= ? ORDER BY updated ASC",
                    (start_ts - 86400.0,),
                ).fetchall()
                for srow in src_rows:
                    sid = str(srow["id"])
                    try:
                        payload = json.loads(srow["payload"] or "{}")
                    except Exception:
                        continue
                    for sp in payload.get("spans") or []:
                        if not isinstance(sp, dict):
                            continue
                        ra = sp.get("recorded_at")
                        if not isinstance(ra, (int, float)):
                            continue
                        ts = float(ra)
                        if ts < start_ts or ts > end_ts:
                            continue
                        ov = overrides.get((sid, str(sp.get("id") or "")))
                        if ov is not None:
                            sp_eff = dict(sp)
                            sp_eff["speaker"] = ov[0]
                            sp_eff["is_owner"] = bool(ov[1])
                        else:
                            sp_eff = sp
                        spk, is_owner, body = classify_transcript_span(sp_eff)
                        if is_owner is True or not spk or resolver.is_owner_or_generic(spk):
                            continue
                        canonical = resolver.canonicalize(spk)
                        preview = _clean_preview(body) if body else "(语音片段)"
                        _record(canonical, ts, "录音", preview)

    # Build deterministic sorted rows (zero threshold cutoffs: every active entity appears)
    rows: list[dict[str, Any]] = []
    for bucket in entities.values():
        week_counts = {lbl: len(bucket["week_days"][lbl]) for lbl in week_labels}
        rows.append({
            "name": bucket["name"],
            "total_active_days": len(bucket["all_days"]),
            "week_counts": week_counts,
            "last_day": bucket["last_day"],
            "last_channel": bucket["last_channel"],
            "last_preview": bucket["last_preview"],
            "_last_ts": bucket["last_ts"],
        })
    rows.sort(key=lambda r: (-r["total_active_days"], -r["_last_ts"], r["name"]))
    for r in rows:
        r.pop("_last_ts", None)

    # Render clean Markdown factual table
    if rows:
        header = "| 人物 | " + " | ".join(week_labels) + " | 最后一条可见动态 |"
        sep = "| --- | " + " | ".join("---:" for _ in week_labels) + " | --- |"
        md_lines = [header, sep]
        for r in rows:
            cells = [str(r["week_counts"][lbl]) if r["week_counts"][lbl] > 0 else "·" for lbl in week_labels]
            last_info = f"{r['last_day']} [{r['last_channel']}] {r['last_preview']}".strip()
            md_lines.append(f"| {r['name']} | " + " | ".join(cells) + f" | {last_info} |")
        markdown = "\n".join(md_lines)
    else:
        markdown = "（时间窗口内暂无跨渠道人物互动记录）"

    return {
        "as_of": end_date.isoformat(),
        "start_day": start_date.isoformat(),
        "lookback_days": span_days,
        "weeks": week_labels,
        "entity_count": len(rows),
        "rows": rows,
        "markdown": markdown,
    }


def _collect_chronological_journals(
    vault_dir: Path,
    start_date: dt.date,
    end_date: dt.date,
) -> list[dict[str, str]]:
    """Read full daily journals strictly within `[start_date, end_date]` (no truncation)."""
    journal_root = vault_dir / "journal"
    if not journal_root.is_dir():
        return []
    found: list[tuple[str, Path]] = []
    for path in journal_root.rglob("*.md"):
        if path.is_symlink() or not path.is_file():
            continue
        m = _JOURNAL_DATE_RE.fullmatch(path.name)
        if not m:
            continue
        day_str = m.group(1)
        try:
            d = dt.date.fromisoformat(day_str)
        except ValueError:
            continue
        if start_date <= d <= end_date:
            found.append((day_str, path))
    found.sort(key=lambda pair: pair[0])
    journals: list[dict[str, str]] = []
    for day_str, path in found:
        try:
            text = path.read_text(encoding="utf-8").strip()
        except OSError:
            continue
        if text:
            journals.append({
                "date": day_str,
                "path": path.relative_to(vault_dir).as_posix(),
                "content": text,
            })
    return journals


def build_horizon_evidence(
    data_dir: str | Path,
    *,
    as_of: str | dt.date | dt.datetime | None = None,
    lookback_days: int | None = None,
    local_tz: dt.tzinfo | None = None,
    mind_md_override: str | None = None,
    exclude_edition_id: str | None = None,
) -> dict[str, Any]:
    """Assemble the three clean read-only inputs for Horizon Review (strictly `<= as_of`)."""
    base = Path(data_dir)
    cfg = read_horizon_config(base)
    tz = local_tz or dt.datetime.now().astimezone().tzinfo or dt.timezone.utc
    end_date = _resolve_as_of_date(as_of, tz)
    span_days = int(lookback_days) if lookback_days is not None else int(cfg["lookback_days"])
    span_days = max(7, min(180, span_days))
    start_date = end_date - dt.timedelta(days=span_days - 1)
    edition_id = iso_week_edition_id(end_date)

    vault_dir = _resolve_vault_dir(base)

    if mind_md_override is not None:
        mind_md = str(mind_md_override).strip()
    else:
        mind_path = vault_dir / "MIND.md"
        mind_md = mind_path.read_text(encoding="utf-8").strip() if mind_path.is_file() else ""

    prefs_path = vault_dir / "PROACTIVE_PREFERENCES.md"
    proactive_prefs = (
        prefs_path.read_text(encoding="utf-8").strip()[:PROACTIVE_PREFERENCES_HOT_MAX_CHARS]
        if prefs_path.is_file()
        else ""
    )

    weekly_matrix = build_weekly_activity_matrix(
        base,
        as_of=end_date,
        lookback_days=span_days,
        local_tz=tz,
    )
    journals = _collect_chronological_journals(vault_dir, start_date, end_date)
    recent_runs = load_recent_runs(
        base,
        limit=3,
        exclude_edition_id=exclude_edition_id or edition_id,
    )

    return {
        "edition_id": edition_id,
        "as_of": end_date.isoformat(),
        "start_day": start_date.isoformat(),
        "lookback_days": span_days,
        "mind_md": mind_md,
        "proactive_preferences": proactive_prefs,
        "weekly_matrix": weekly_matrix,
        "journals": journals,
        "recent_runs": recent_runs,
        "summary": {
            "has_mind_md": bool(mind_md),
            "mind_md_chars": len(mind_md),
            "matrix_entities": weekly_matrix["entity_count"],
            "weeks_count": len(weekly_matrix["weeks"]),
            "journal_days": len(journals),
            "recent_runs_count": len(recent_runs),
        },
    }


def has_sufficient_evidence(evidence: dict[str, Any]) -> bool:
    summary = evidence.get("summary") or {}
    if summary.get("has_mind_md"):
        return True
    if int(summary.get("journal_days") or 0) >= 2:
        return True
    if int(summary.get("matrix_entities") or 0) >= 2:
        return True
    return False


def build_horizon_agent_prompt(
    evidence: dict[str, Any],
    *,
    trigger_kind: str = "scheduled",
) -> str:
    """Build the Chief-of-Staff Horizon Review mandate for MoMo's real tool-using Agent runtime."""
    as_of = str(evidence.get("as_of") or "")
    start_day = str(evidence.get("start_day") or "")
    edition_id = str(evidence.get("edition_id") or "")
    mind_md = str(evidence.get("mind_md") or "").strip() or "（当前尚未建立 MIND.md）"
    prefs_md = str(evidence.get("proactive_preferences") or "").strip()
    matrix_md = str((evidence.get("weekly_matrix") or {}).get("markdown") or "")
    journals = evidence.get("journals") or []
    recent_runs = evidence.get("recent_runs") or []
    mode_tag = "定时巡检" if trigger_kind == "scheduled" else "手动触发"

    journal_blocks = []
    for j in journals:
        journal_blocks.append(f"### {j['date']} ({j['path']})\n{j['content']}")
    journals_text = "\n\n".join(journal_blocks) if journal_blocks else "（窗口内暂无日志记录）"

    prefs_section = (
        f"\n## 用户主动守护偏好（PROACTIVE_PREFERENCES.md）\n{prefs_md}\n"
        if prefs_md
        else ""
    )
    recent_section = (
        "\n## 近期已完成的跨周巡检记录（防重复提醒：无实质新变化不要反复念叨同一件事）\n"
        + json.dumps(recent_runs, ensure_ascii=False, indent=2)
        + "\n"
        if recent_runs
        else ""
    )

    return f"""[跨周幕僚长巡检 · Horizon Review | {edition_id} | {start_day} 至 {as_of} | {mode_tag}]

你是 MoMo，主人的私人幕僚长。这是一次低频跨周巡检，目标是执行 **Super Input, Minimal Output**：安静消化过去数周的海量信号，并**用你的真实工具做二次查证**，只在真正发现「如果现在不提，主人可能会漏看或因此改变决策」的 1–2 条高杠杆线索时开口——否则保持完全静默。

## 你只找两类日常实时提醒抓不到的信号
1. **负向潜触发（本该发生却没发生）**：重要人物、客户、伙伴或关键推进线曾有明确未闭环的期待、承诺、报价、排期或回访（见 `MIND.md`、日志或最后一条可见动态），但随后异常安静、迟迟没下文。
2. **跨周弱信号汇聚（结构性变化或隐性风险）**：单次看似偶发的小事，跨多天、多人或多条线反复浮现，合在一起揭示出值得主人重新评估的假设、隐性瓶颈、精力透支或外部风险敞口。

## 必须先用工具交叉查实（绝不凭单表盲猜）
- 怀疑某条线“突然安静”或存在跨周模式时，**务必先并行调用现有工具做二次查实**（如 `search_memory` / `read_memory_notebook` 查对应 `projects/` 与 `people/` 活页、`connectors` / `list_connector_activity` 查原飞书/邮件会话、`recordings` / `search` 查线下录音）——确认它既没有已自然完结（已交付/已取消/已收尾），也没有转移到另一群聊或线下沟通。
- 如果查证过程中发现 `MIND.md` 里某条“正在等”其实已经闭环，顺手用 `write_memory_notebook(path='MIND.md', ...)` 清理掉该条，让第一人称心智保持干净。

## 极简输出门禁（Decision-Change Test · 宁静勿扰）
- 每条候选都必须通过检验：**主人此刻看到这一句，会不会真的改变一个决定、主动发出一条关键联系，或避免一次实质损失？**
- **0 条过关（默认常态）**：严禁为了交差硬凑“周报总结”！如果未做用户可见外部变更，直接静默结案（SuperAgent Worker 调用 `orchestrator_report(state='dropped', summary='[deposited] ...')` 或 `state='dropped'`；AGY Worker 在回复开头标注 `[deposited]` 若更新了 `MIND.md`，否则标注 `[dropped]`），完全不向聊天发消息。
- **1–2 条真正过关（最多 2 条）**：直接输出给主人的温暖、克制、直击要害的自然中文消息（点明具体日期、跨源核实依据与建议考虑的一个动作；如有明确可一键推进的下一步可附 `momo-choices` 卡片；严禁暴露 `MIND.md`、`journal/`、`PROACTIVE_PREFERENCES.md`、表名或内部术语，严禁防御性免责套话）。

## 输入一：用户第一人称内部心智快照（MIND.md）
{mind_md}
{prefs_section}
## 输入二：跨渠道按周互动事实表（飞书私聊 / 专注群 / 邮件 / 录音 · 零阈值全量事实，数字为当周活跃天数，`·` 表示 0 天）
{matrix_md}

## 输入三：按时间顺序的近期日志（{start_day} 至 {as_of}）
{journals_text}
{recent_section}"""
