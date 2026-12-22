"""Read-only zero-threshold weekly activity matrix & Horizon Review task preset.

Reuses `memory_graph` for person-card alias parsing and `ScheduledTaskStore` for
scheduling, UI/MCP controls, and dual-backend (DSH + AGY) tool-using Agent dispatch.
Zero custom LLM layer, zero regex business heuristics, zero hardcoded decay thresholds.
"""
from __future__ import annotations

from collections import defaultdict
from contextlib import closing
import datetime as dt
import json
from pathlib import Path
import re
import sqlite3
from typing import Any

from memory_graph import _GENERIC_SPEAKER_RE, _extract_person_meta
from momo_memory import memory_home
from transcript_speakers import classify_transcript_span

DEFAULT_LOOKBACK_DAYS = 45
DEFAULT_HORIZON_TASK_ID = "st_horizon_review"
DEFAULT_HORIZON_TITLE = "跨周幕僚长巡检"
DEFAULT_HORIZON_TIME = "21:00"
DEFAULT_HORIZON_WEEKDAYS: tuple[int, ...] = (6,)  # Sunday 21:00 local time

# Compact, backend-agnostic, tool-first mandate (comfortably < 600 chars for DSH triggers).
# Relies on already hot-injected MIND.md + PROACTIVE_PREFERENCES.md instead of duplicating them.
DEFAULT_HORIZON_PROMPT = (
    "执行一次低频跨周幕僚长巡检（Super Input, Minimal Output）：\n"
    "1. 运行 `\"$DSH_SUPERAGENT_MOMO_CLI\" horizon-review --matrix` 获取近 45 天零阈值跨渠道按周互动事实表与日志路径索引，并对照你已读到的 `MIND.md` 活状态。\n"
    "2. 只关注两类日常提醒抓不到的线索：① 负向潜触发（重要人物/客户/推进线曾有未闭环期待或承诺，之后异常安静）；② 跨周弱信号汇聚（跨多天/多人/多条线反复浮现的结构性变化或隐性风险）。\n"
    "3. 开口前务必用现有工具交叉核实（检索/阅读相关 `journal/`、`projects/`、`people/` 活页、原飞书/邮件会话或录音原文），确认未自然完结或转移渠道；若核实 `MIND.md` 中某条已闭环，顺手清理更新。\n"
    "4. 严格执行决策变更门禁（0–2 条）：若没有任何线索达到“此刻知道会改变决定、触发关键联系或避免损失”的门槛，严禁凑周报或发“无异常”，直接静默结案（`[dropped]` 或清理笔记后 `[deposited]`）；仅对真正过关的 1–2 条发简短克制的自然中文提醒（点明日期依据，不露内部文件名与术语）。"
)

_JOURNAL_DATE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2})\.md$")
_CJK_ONLY_RE = re.compile(r"^[\u4e00-\u9fff]+$")
_FOCUSED_GROUP_MAX_OTHERS = 15


def _ro_connect(path: Path) -> sqlite3.Connection | None:
    if not path.is_file():
        return None
    try:
        con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
        con.row_factory = sqlite3.Row
        return con
    except sqlite3.Error:
        return None


def _resolve_vault_dir(data_dir: Path) -> Path:
    direct = data_dir / "memories"
    if direct.is_dir():
        return direct
    alt = memory_home(data_dir) / "memories"
    return alt if alt.is_dir() else direct


def _extract_parenthetical_inner(text: str) -> str:
    for open_ch, close_ch in (("（", "）"), ("(", ")")):
        start = text.find(open_ch)
        if start != -1:
            end = text.find(close_ch, start + 1)
            if end != -1:
                return text[start + 1 : end].strip()
    return ""


class _AliasResolver:
    """Collision-free canonicalizer reusing `memory_graph._extract_person_meta` + `voice_profiles`."""

    def __init__(self, vault_dir: Path, con: sqlite3.Connection | None, tables: set[str]) -> None:
        self.owner_keys: set[str] = {"我", "本人", "owner", "me", "user"}
        alias_candidates: dict[str, set[str]] = defaultdict(set)
        known_canonicals: set[str] = set()

        people_dir = vault_dir / "people"
        if people_dir.is_dir():
            for md_path in sorted(people_dir.glob("*.md")):
                if md_path.is_symlink() or not md_path.is_file():
                    continue
                canonical = md_path.stem.strip()
                if not canonical:
                    continue
                known_canonicals.add(canonical)
                try:
                    meta = _extract_person_meta(md_path.read_text(encoding="utf-8", errors="ignore"), canonical)
                except OSError:
                    meta = {"aliases": [canonical]}
                for alias in meta.get("aliases") or [canonical]:
                    a = str(alias or "").strip()
                    if a:
                        alias_candidates[a.lower()].add(canonical)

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
                    self.owner_keys.update(a.lower() for a in vp_aliases)
                    continue
                mf = str(row["memory_file"] or "").strip()
                canonical = Path(mf).stem.strip() if (mf.startswith("people/") and mf.endswith(".md")) else raw_name
                if not canonical:
                    continue
                known_canonicals.add(canonical)
                for a in (canonical, raw_name, *vp_aliases):
                    if a:
                        alias_candidates[a.lower()].add(canonical)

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

        # Exact alias matches only when unique across all known people (never naive substrings).
        self.exact_map: dict[str, str] = {
            k: next(iter(v)) for k, v in alias_candidates.items() if len(v) == 1
        }
        suffix_candidates: dict[str, set[str]] = defaultdict(set)
        for cname in known_canonicals:
            if len(cname) == 3 and _CJK_ONLY_RE.fullmatch(cname):
                suf = cname[1:].lower()
                if suf not in self.exact_map:
                    suffix_candidates[suf].add(cname)
        self.suffix_map: dict[str, str] = {
            k: next(iter(v)) for k, v in suffix_candidates.items() if len(v) == 1
        }

    def is_owner_or_generic(self, name: str) -> bool:
        cleaned = str(name or "").strip()
        if not cleaned:
            return True
        if cleaned.lower() in self.owner_keys or cleaned.startswith(("我（", "我(")):
            return True
        return bool(_GENERIC_SPEAKER_RE.fullmatch(cleaned)) or bool(re.fullmatch(r"用户\s*\d+", cleaned))

    def canonicalize(self, raw_name: str) -> str:
        cleaned = str(raw_name or "").strip()
        if not cleaned:
            return ""
        low = cleaned.lower()
        if low in self.exact_map:
            return self.exact_map[low]
        if low in self.suffix_map:
            return self.suffix_map[low]
        # Bilingual display names like "Mingxuan ZHOU 周明宣": match ONLY an exact token, never substrings.
        tokens = [t.strip("()（）[]【】") for t in re.split(r"[\s/·]+", cleaned) if t.strip("()（）[]【】")]
        if len(tokens) > 1:
            hits = {self.exact_map[t.lower()] for t in tokens if t.lower() in self.exact_map}
            if len(hits) == 1:
                return next(iter(hits))
        return cleaned


def _resolve_as_of_date(as_of: str | dt.date | dt.datetime | None, tz: dt.tzinfo) -> dt.date:
    if as_of is None:
        return dt.datetime.now(tz).date()
    if isinstance(as_of, dt.datetime):
        return as_of.astimezone(tz).date() if as_of.tzinfo else as_of.date()
    if isinstance(as_of, dt.date):
        return as_of
    return dt.date.fromisoformat(str(as_of).strip()[:10])


def _iso_week_slots(start_date: dt.date, end_date: dt.date) -> list[tuple[tuple[int, int], str]]:
    seen: list[tuple[int, int]] = []
    cur = start_date
    while cur <= end_date:
        key = cur.isocalendar()[:2]
        if not seen or seen[-1] != key:
            seen.append(key)
        cur += dt.timedelta(days=1)
    multi_year = len({y for y, _ in seen}) > 1
    return [(k, f"{k[0] % 100:02d}-W{k[1]:02d}" if multi_year else f"W{k[1]:02d}") for k in seen]


def _clean_preview(text: str, max_chars: int = 140) -> str:
    one_line = " ".join(str(text or "").replace("|", "/").split()).strip()
    return one_line if len(one_line) <= max_chars else one_line[: max_chars - 1].rstrip() + "…"


def _format_channel_label(connector: str, channel: str, looks_dm: bool) -> str:
    if connector == "email":
        return "邮件"
    if looks_dm:
        return "飞书私聊"
    ch = str(channel or "").strip().removeprefix("飞书群·").removeprefix("飞书群 ").strip()
    return f"飞书群:{ch[:18]}" if ch else "飞书群"


def build_weekly_activity_matrix(
    data_dir: str | Path,
    *,
    as_of: str | dt.date | dt.datetime | None = None,
    lookback_days: int = DEFAULT_LOOKBACK_DAYS,
    local_tz: dt.tzinfo | None = None,
) -> dict[str, Any]:
    """Build a zero-threshold, purely factual cross-channel weekly activity matrix (strictly `<= as_of`)."""
    base = Path(data_dir)
    tz = local_tz or dt.datetime.now().astimezone().tzinfo or dt.timezone.utc
    end_date = _resolve_as_of_date(as_of, tz)
    span_days = max(7, min(180, int(lookback_days)))
    start_date = end_date - dt.timedelta(days=span_days - 1)
    start_ts = dt.datetime(start_date.year, start_date.month, start_date.day, 0, 0, 0, tzinfo=tz).timestamp()
    end_ts = dt.datetime(end_date.year, end_date.month, end_date.day, 23, 59, 59, 999999, tzinfo=tz).timestamp()

    week_slots = _iso_week_slots(start_date, end_date)
    week_key_to_label = dict(week_slots)
    week_labels = [lbl for _, lbl in week_slots]
    vault_dir = _resolve_vault_dir(base)
    entities: dict[str, dict[str, Any]] = {}

    def _record(entity: str, ts: float, channel: str, preview: str) -> None:
        if not entity:
            return
        day_date = dt.datetime.fromtimestamp(ts, tz).date()
        if day_date < start_date or day_date > end_date:
            return
        wk_lbl = week_key_to_label.get(day_date.isocalendar()[:2])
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

    con = _ro_connect(base / "context" / "context.sqlite")
    if con is not None:
        with closing(con) as db:
            tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
            resolver = _AliasResolver(vault_dir, db, tables)

            # 1. Feishu DMs, focused groups (<=15 participants), and Email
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

                sid_best_name: dict[str, str] = {}
                thread_events: dict[str, list[dict[str, Any]]] = defaultdict(list)
                for r in raw_rows:
                    if str(r["policy_action"] or "").lower() in ("drop", "archive_only"):
                        continue
                    connector = str(r["connector"] or "").lower()
                    if connector == "feishu" and str(r["item_type"] or "").lower() not in ("feishu_message", "message", ""):
                        continue
                    sid = str(r["sender_id"] or "").strip()
                    if sid.lower().startswith("cli_") or str(r["msg_type"] or "").lower() in ("interactive", "system"):
                        continue
                    sender = str(r["sender"] or "").strip()
                    is_self = bool(r["is_self"]) or (
                        bool(sender) and (sender.lower() in resolver.owner_keys or sender.startswith(("我（", "我(")))
                    )
                    if sid and sender and not is_self and not resolver.is_owner_or_generic(sender):
                        prev = sid_best_name.get(sid)
                        if not prev or len(sender) > len(prev):
                            sid_best_name[sid] = sender
                    ev = {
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
                    }
                    tid = ev["thread_id"] or f"{connector}:{ev['channel']}:{ev['title']}"
                    thread_events[tid].append(ev)

                for evs in thread_events.values():
                    connector, channel, title, chat_type = (
                        evs[0]["connector"], evs[0]["channel"], evs[0]["title"], evs[0]["chat_type"],
                    )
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
                        if not resolver.is_owner_or_generic(raw_sender):
                            others_set.add(resolver.canonicalize(raw_sender))

                    dm_peer: str | None = None
                    if looks_dm:
                        if len(others_set) == 1:
                            dm_peer = next(iter(others_set))
                        elif not others_set:
                            for label in (channel, title):
                                if "·" in label:
                                    tail = label.split("·", 1)[1].strip()
                                    if tail and not resolver.is_owner_or_generic(tail):
                                        dm_peer = resolver.canonicalize(tail)
                                        break
                    elif connector == "feishu" and len(others_set) > _FOCUSED_GROUP_MAX_OTHERS:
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
                        _record(resolver.canonicalize(raw_sender), ev["occurred_at"], ch_label, snippet or "(无文本预览)")

            # 2. Voice recording spans (bounded on both ends; strictly `start_ts <= recorded_at <= end_ts`)
            if "sources" in tables:
                overrides: dict[tuple[str, str], tuple[str, int]] = {}
                if "span_speaker_overrides" in tables:
                    for ov in db.execute("SELECT source_id, span_id, speaker, is_owner FROM span_speaker_overrides"):
                        overrides[(str(ov["source_id"]), str(ov["span_id"]))] = (
                            str(ov["speaker"] or ""),
                            int(ov["is_owner"] or 0),
                        )

                src_rows = db.execute(
                    """SELECT id, payload FROM sources
                       WHERE deleted = 0
                         AND updated >= ?
                         AND COALESCE(CAST(json_extract(payload, '$.recorded_at') AS REAL), updated) <= ?
                       ORDER BY updated ASC""",
                    (start_ts - 86400.0, end_ts + 86400.0),
                ).fetchall()
                for srow in src_rows:
                    sid = str(srow["id"])
                    try:
                        spans = (json.loads(srow["payload"] or "{}")).get("spans") or []
                    except Exception:
                        continue
                    for sp in spans:
                        if not isinstance(sp, dict):
                            continue
                        ra = sp.get("recorded_at")
                        if not isinstance(ra, (int, float)) or ra < start_ts or ra > end_ts:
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
                        _record(resolver.canonicalize(spk), float(ra), "录音", _clean_preview(body) if body else "(语音片段)")

    rows: list[dict[str, Any]] = []
    for bucket in entities.values():
        rows.append({
            "name": bucket["name"],
            "total_active_days": len(bucket["all_days"]),
            "week_counts": {lbl: len(bucket["week_days"][lbl]) for lbl in week_labels},
            "last_day": bucket["last_day"],
            "last_channel": bucket["last_channel"],
            "last_preview": bucket["last_preview"],
            "_last_ts": bucket["last_ts"],
        })
    rows.sort(key=lambda r: (-r["total_active_days"], -r["_last_ts"], r["name"]))
    for r in rows:
        r.pop("_last_ts", None)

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


def list_window_journals(
    data_dir: str | Path,
    *,
    as_of: str | dt.date | dt.datetime | None = None,
    lookback_days: int = DEFAULT_LOOKBACK_DAYS,
    local_tz: dt.tzinfo | None = None,
) -> list[dict[str, Any]]:
    """Return a lightweight chronological index of daily journals strictly within `[start_day, as_of]`."""
    base = Path(data_dir)
    tz = local_tz or dt.datetime.now().astimezone().tzinfo or dt.timezone.utc
    end_date = _resolve_as_of_date(as_of, tz)
    span_days = max(7, min(180, int(lookback_days)))
    start_date = end_date - dt.timedelta(days=span_days - 1)
    vault_dir = _resolve_vault_dir(base)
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

    out: list[dict[str, Any]] = []
    for day_str, path in found:
        try:
            text = path.read_text(encoding="utf-8", errors="ignore").strip()
        except OSError:
            continue
        if not text:
            continue
        first_line = text.splitlines()[0].lstrip("#").strip()
        out.append({
            "date": day_str,
            "path": path.relative_to(vault_dir).as_posix(),
            "title": first_line[:80],
            "chars": len(text),
        })
    return out


def build_horizon_matrix_report(
    data_dir: str | Path,
    *,
    as_of: str | dt.date | dt.datetime | None = None,
    lookback_days: int = DEFAULT_LOOKBACK_DAYS,
    local_tz: dt.tzinfo | None = None,
) -> dict[str, Any]:
    """Read-only Horizon Review evidence index for tool-using Agents (`momo-cli horizon-review --matrix`)."""
    base = Path(data_dir)
    vault_dir = _resolve_vault_dir(base)
    mind_path = vault_dir / "MIND.md"
    matrix = build_weekly_activity_matrix(base, as_of=as_of, lookback_days=lookback_days, local_tz=local_tz)
    journals = list_window_journals(base, as_of=as_of, lookback_days=lookback_days, local_tz=local_tz)
    return {
        "as_of": matrix["as_of"],
        "start_day": matrix["start_day"],
        "lookback_days": matrix["lookback_days"],
        "has_mind_md": mind_path.is_file() and mind_path.stat().st_size > 0,
        "weekly_matrix": matrix,
        "journal_index": journals,
    }
