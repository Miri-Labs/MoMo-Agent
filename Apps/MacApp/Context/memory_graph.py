"""Pure derived Project & People Memory Graph + Active-Focus context engine.

Strictly read-only over Markdown memory notebooks (`memories/**/*.md`) and existing
behavioral evidence in `context.sqlite` (`voice_profiles`, `sources`, `connector_items`).
Never writes inferred facts into SQLite — stores only rebuildable derived caches under
`runtime/` keyed by content watermarks. Zero LLM tokens used.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from contextlib import closing
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import threading
import time
from typing import Any

from momo_memory import _page_id, memory_home

GRAPH_SCHEMA_VERSION = 1

INDEX_OR_EXCLUDED_PATHS = frozenset({
    "MEMORY.md",
    "USER.md",
    "BRIEFING.md",
    "LEARNINGS.md",
    "PROACTIVE_PREFERENCES.md",
    "projects/overview.md",
    "projects/external-leads-and-samples.md",
})

_WIKILINK_RE = re.compile(r"\[\[([^\]|]+?)(?:\|([^\]]+))?\]\]")
_BACKTICK_PATH_RE = re.compile(
    r"`((?:projects|people|topics|life|journal)/[A-Za-z0-9_\-\u4e00-\u9fff/]+\.md)`"
)
_BARE_PATH_RE = re.compile(
    r"(?<![A-Za-z0-9_/\[\(`])((?:projects|people|topics|life|journal)/[A-Za-z0-9_\-\u4e00-\u9fff/]+\.md)"
)
_DATE_RE = re.compile(r"\b(20\d{2})-(\d{2})-(\d{2})\b")
_JOURNAL_DATE_RE = re.compile(r"(20\d{2}-\d{2}-\d{2})\.md$")
_BRIEF_DATE_RE = re.compile(r"^projects/meeting-briefs/(20\d{2}-\d{2}-\d{2})-")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\(([^)]+)\)")
_GENERIC_SPEAKER_RE = re.compile(r"^(?:说话人|speaker|用户)\s*\d+$", re.IGNORECASE)
_ANON_FEISHU_ID_RE = re.compile(r"用户\d+")

_TONES = ("sky", "lavender", "mint", "peach", "butter", "rose")

_REL_CUES: tuple[tuple[str, str], ...] = (
    ("统筹", "统筹推进"),
    ("主导", "主导推进"),
    ("外聘", "外聘专家"),
    ("研究员", "研究共创"),
    ("知识库", "知识库"),
    ("盲标", "专家盲标"),
    ("标注", "标注评测"),
    ("评测", "质量评测"),
    ("质检", "质量评测"),
    ("大纲", "大纲共创"),
    ("追问", "追问优化"),
    ("稳定性", "稳定性"),
    ("巡检", "线上巡检"),
    ("基础设施", "基础设施"),
    ("报价", "商务报价"),
    ("试用", "客户试用"),
    ("演示", "客户演示"),
    ("客户", "客户协同"),
    ("招募", "样本招募"),
    ("海外", "海外协同"),
    ("招聘", "招聘协调"),
    ("面试", "面试协调"),
    ("财务", "财务对接"),
    ("发票", "财务对接"),
    ("行政", "行政合规"),
    ("专利", "合规专利"),
    ("妻子", "家庭同住"),
    ("丈夫", "家庭同住"),
    ("配偶", "家庭同住"),
    ("家庭", "家庭日常"),
    ("两只猫", "家里猫咪"),
    ("宠物", "家里宠物"),
    ("联调", "工程联调"),
    ("架构", "架构工程"),
    ("工程", "工程协作"),
    ("模型", "模型研发"),
    ("发布", "发布协作"),
    ("反馈", "一线反馈"),
    ("适配", "技术适配"),
    ("交付", "交付协作"),
)

# Section-heading hints ONLY match explicit `## ` headings (never loose body mentions like "MoMo 帮你记下").
_SECTION_HEADING_HINTS: tuple[tuple[str, str], ...] = (
    ("momo", "projects/momo-agent.md"),
)

_MEM_CACHE_LOCK = threading.Lock()
_MEM_GRAPH_CACHE: dict[str, tuple[str, dict[str, Any]]] = {}


def _clean_markdown_inline(text: str) -> str:
    s = str(text or "")
    s = _WIKILINK_RE.sub(lambda m: (m.group(2) or Path(m.group(1)).stem).strip(), s)
    s = _MD_LINK_RE.sub(lambda m: m.group(1).strip() if not m.group(2).startswith("momoagent://") else "", s)
    s = _BACKTICK_PATH_RE.sub("", s)
    s = s.replace("**", "").replace("__", "")
    s = re.sub(r"`([^`]+)`", r"\1", s)
    s = re.sub(r"\s*·\s*$", "", s)
    s = re.sub(r"\s+", " ", s).strip(" ·—-：:")
    return s


def _smart_short_label(raw: str, max_units: float = 7.5) -> str:
    """Shorten mixed CJK/ASCII titles cleanly without slicing mid-word."""
    s = re.sub(r"[（(][^）)]+[）)]", "", raw).strip() or raw.strip()
    # Trim verbose common prefixes when a clear secondary token exists.
    for sep in (" · ", "｜", " | ", " — ", "：", ": "):
        if sep in s:
            head = s.split(sep, 1)[0].strip()
            if len(head) >= 2:
                s = head
                break

    # Apply compact aliases before width check so verbose core titles stay balanced on orbit pills.
    compact = re.sub(r"^MoMo\s*个人智能体.*$", "MoMo 智能体", s)
    compact = re.sub(r"^AI\s*访谈与用研平台.*$", "AI 访谈平台", compact)
    compact = re.sub(r"^20\d{2}\s*春节返乡行程.*$", "春节返乡", compact)

    def _width(t: str) -> float:
        return sum(1.0 if ord(c) > 127 else 0.55 for c in t)

    if _width(compact) <= max_units:
        return compact

    tokens = re.findall(r"[A-Za-z0-9.+-]+|.", compact)
    out = ""
    used = 0.0
    for tok in tokens:
        tw = _width(tok)
        if used + tw > max_units - 0.8:
            break
        out += tok
        used += tw
    trimmed = out.strip(" ·—-：:、,，/")
    return (trimmed or out.strip() or compact[:6]) + "…"


def _trim_summary_clause(text: str, max_len: int = 72) -> str:
    """Trim a summary snippet cleanly without leaving unclosed parens or dangling slashes."""
    s = str(text or "").strip()
    if len(s) <= max_len:
        return s
    cut = s[:max_len]
    # Drop any trailing unclosed parenthetical fragment like `(Cloudflare WAF /` or `（#1965`.
    for open_ch, close_ch in (("(", ")"), ("（", "）")):
        last_open = cut.rfind(open_ch)
        if last_open != -1 and cut.rfind(close_ch) < last_open and last_open >= max_len // 3:
            cut = cut[:last_open]
    cut = cut.rstrip(" /、，,；;：:·—-（(")
    if not cut:
        cut = s[:max_len].rstrip()
    if cut[-1] in "。！？.!?…":
        return cut
    return cut + "…"


def _parse_date_to_days(date_str: str | None, today: dt.date) -> int | None:
    if not date_str:
        return None
    try:
        return max(0, (today - dt.date.fromisoformat(date_str)).days)
    except ValueError:
        return None


def _format_date_label(date_str: str | None, days: int) -> str:
    if days == 0:
        return "今天"
    if days == 1:
        return "昨天"
    if date_str and len(date_str) >= 10:
        return date_str[5:].replace("-", "/")
    return "近期"


def _pick_tone(node_id: str, kind: str, days: int) -> str:
    if days > 30:
        return "mist"
    if kind == "life":
        return "peach"
    idx = int(hashlib.md5(node_id.encode("utf-8")).hexdigest()[:6], 16) % len(_TONES)
    return _TONES[idx]


def _extract_path_refs(text: str, valid_paths: set[str]) -> list[str]:
    found: list[str] = []
    seen: set[str] = set()
    for rx in (_WIKILINK_RE, _BACKTICK_PATH_RE, _BARE_PATH_RE):
        for m in rx.finditer(text):
            raw = m.group(1).strip().lstrip("/")
            if not raw.endswith(".md"):
                raw = raw + ".md"
            if raw in valid_paths and raw not in seen:
                seen.add(raw)
                found.append(raw)
    return found


def _extract_latest_inline_date(text: str, today: dt.date) -> str | None:
    best: str | None = None
    limit_day = today + dt.timedelta(days=1)
    for m in _DATE_RE.finditer(text):
        cand = f"{m.group(1)}-{m.group(2)}-{m.group(3)}"
        try:
            d = dt.date.fromisoformat(cand)
        except ValueError:
            continue
        if d <= limit_day and (best is None or cand > best):
            best = cand
    return best


def _extract_person_meta(text: str, stem: str) -> dict[str, Any]:
    lines = text.splitlines()
    h1 = next((ln.lstrip("#").strip() for ln in lines if ln.strip().startswith("#")), stem)
    parts = re.split(r"\s*[·｜|]\s*", h1, maxsplit=1)
    name_part = parts[0].strip()
    role_tag = parts[1].strip() if len(parts) > 1 else ""

    aliases: set[str] = {stem}
    m_paren = re.search(r"[（(]([^）)]+)[）)]", name_part)
    display_name = re.sub(r"[（(][^）)]+[）)]", "", name_part).strip() or stem
    aliases.add(display_name)
    if m_paren:
        for tok in re.split(r"[，,、;；/]+", m_paren.group(1)):
            tok = re.sub(r"^(?:录音称|曾称|又称|英文名|简称)\s*", "", tok.strip())
            if tok and len(tok) >= 2:
                aliases.add(tok)

    for ln in lines[1:6]:
        s = ln.strip()
        if s.startswith(("（", "(")) and s.endswith(("）", ")")):
            for aid in _ANON_FEISHU_ID_RE.findall(s):
                aliases.add(aid)
            for bt in re.findall(r"`([^`]+)`", s):
                if "@" not in bt and len(bt) >= 3:
                    aliases.add(bt.strip())

    sections: dict[str, list[str]] = defaultdict(list)
    cur_sec = "_lead"
    for ln in lines[1:]:
        if ln.startswith("## "):
            cur_sec = ln[3:].strip()
        else:
            sections[cur_sec].append(ln)

    summary_lines = [
        _clean_markdown_inline(ln)
        for ln in sections.get("人物与相处要点", [])
        if ln.strip() and not ln.strip().startswith("#")
    ]
    summary = " ".join(summary_lines)[:180] or role_tag or display_name
    short_label = display_name.split()[0] if (len(display_name) > 6 and " " in display_name) else display_name

    mono = short_label[0] if short_label else "?"
    if len(display_name) == 2 and display_name.startswith(("大", "小", "老", "阿")):
        mono = display_name[1]

    is_family = any(
        kw in (role_tag + summary)
        for kw in ("妻子", "丈夫", "配偶", "家庭", "妈妈", "母亲", "爸爸", "父亲", "家人", "共同生活", "同住")
    )

    return {
        "display_name": display_name,
        "short_label": short_label[:8],
        "mono": mono,
        "full_title": h1,
        "role_tag": role_tag,
        "aliases": sorted(aliases),
        "summary": summary,
        "is_family": is_family,
        "sections": dict(sections),
    }


def _extract_non_person_meta(path: str, text: str) -> dict[str, Any]:
    lines = text.splitlines()
    stem = Path(path).stem
    h1 = next((ln.lstrip("#").strip() for ln in lines if ln.strip().startswith("#")), stem)
    parts = re.split(r"\s*[·：:|｜]\s*", h1, maxsplit=1)
    short_raw = parts[0].strip()
    subtitle = parts[1].strip() if len(parts) > 1 else ""
    short_clean = _smart_short_label(short_raw, max_units=8.5)

    summary = ""
    for ln in lines[1:]:
        s = ln.strip()
        if not s or s.startswith(("#", "|", "---")):
            continue
        cleaned = _clean_markdown_inline(re.sub(r"^[-*]\s+", "", s))
        cleaned = re.sub(r"^20\d{2}-\d{2}-\d{2}\s*[：:]\s*", "", cleaned)
        if len(cleaned) >= 12:
            summary = cleaned[:150]
            break
    if not summary:
        summary = subtitle or h1

    return {
        "display_name": short_raw,
        "short_label": short_clean,
        "full_title": h1,
        "role_tag": subtitle[:40],
        "summary": summary,
    }


def _infer_rel_label(context_text: str, fallback: str) -> str:
    txt = context_text or ""
    for kw, label in _REL_CUES:
        if kw in txt:
            return label
    return fallback


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError:
        pass


def _compute_vault_watermark(mem_dir: Path) -> tuple[str, list[tuple[str, Path, float]]]:
    entries: list[tuple[str, Path, float]] = []
    if not mem_dir.is_dir():
        return "empty", entries
    h = hashlib.sha256()
    for p in sorted(mem_dir.rglob("*.md")):
        if not p.is_file():
            continue
        try:
            rel = p.relative_to(mem_dir).as_posix()
            if any(part.startswith(".") for part in Path(rel).parts):
                continue
            st = p.stat()
        except OSError:
            continue
        entries.append((rel, p, st.st_mtime))
        h.update(f"{rel}:{st.st_size}:{st.st_mtime_ns}\n".encode("utf-8"))
    return h.hexdigest()[:20], entries


def _read_sqlite_watermark(con: sqlite3.Connection, tables: set[str]) -> str:
    parts: list[str] = []
    if "sources" in tables:
        row = con.execute("SELECT COUNT(*), COALESCE(MAX(updated), 0) FROM sources WHERE deleted=0").fetchone()
        parts.append(f"s:{row[0]}:{int(row[1])}")
    if "span_speaker_overrides" in tables:
        row = con.execute("SELECT COUNT(*) FROM span_speaker_overrides").fetchone()
        parts.append(f"ov:{row[0]}")
    if "voice_profiles" in tables:
        row = con.execute("SELECT COUNT(*) FROM voice_profiles").fetchone()
        parts.append(f"vp:{row[0]}")
    if "connector_items" in tables:
        row = con.execute(
            "SELECT COUNT(*), COALESCE(MAX(occurred_at), 0) FROM connector_items WHERE connector='feishu'"
        ).fetchone()
        parts.append(f"c:{row[0]}:{int(row[1])}")
    return "|".join(parts) or "nosql"


def _extract_behavioral_signals(
    data_dir: Path,
    today: dt.date,
    con: sqlite3.Connection | None,
    tables: set[str],
) -> dict[str, Any]:
    """Read-only extraction of voice profiles, recent recordings (per-source cached), and Feishu threads."""
    out: dict[str, Any] = {
        "voice_profiles": [],
        "owner_keys": {"我", "本人", "owner", "me", "user"},
        "dm_stats": {},
        "group_stats": {},
        "voice_stats": {},
        "peer_co_7d": Counter(),
        "peer_co_30d": Counter(),
        "peer_co_kind": defaultdict(set),
    }
    if con is None:
        return out

    now_ts = dt.datetime.combine(today, dt.time(23, 59, 59)).timestamp()
    cutoff_30 = now_ts - 30 * 86400.0
    cutoff_7 = now_ts - 7 * 86400.0

    if "voice_profiles" in tables:
        for row in con.execute("SELECT name, aliases, memory_file, is_owner FROM voice_profiles"):
            try:
                aliases = [str(a).strip() for a in json.loads(row["aliases"] or "[]") if str(a).strip()]
            except Exception:
                aliases = []
            if row["is_owner"]:
                if row["name"]:
                    out["owner_keys"].add(str(row["name"]).strip().lower())
                for a in aliases:
                    out["owner_keys"].add(a.lower())
            else:
                out["voice_profiles"].append({
                    "name": str(row["name"] or "").strip(),
                    "aliases": aliases,
                    "memory_file": row["memory_file"],
                })

    if "connector_items" in tables:
        for row in con.execute(
            "SELECT DISTINCT sender FROM connector_items WHERE sender LIKE '我（%' OR sender LIKE '我(%' LIMIT 8"
        ):
            s = str(row["sender"] or "").strip()
            out["owner_keys"].add(s.lower())
            m = re.search(r"[（(]([^）)]+)[）)]", s)
            if m:
                out["owner_keys"].add(m.group(1).strip().lower())

    def is_owner_or_generic(name: str) -> bool:
        c = str(name or "").strip()
        if not c or c.lower() in out["owner_keys"] or c.startswith(("我（", "我(")):
            return True
        return bool(_GENERIC_SPEAKER_RE.match(c))

    # 1. Recordings with lightweight per-source summary cache under runtime/
    if "sources" in tables:
        rec_cache_path = data_dir / "runtime" / "memory-graph-rec-cache.json"
        rec_cache: dict[str, dict[str, Any]] = {}
        if rec_cache_path.is_file():
            try:
                loaded = json.loads(rec_cache_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict) and loaded.get("version") == 1 and isinstance(loaded.get("sources"), dict):
                    rec_cache = loaded["sources"]
            except Exception:
                rec_cache = {}

        overrides: dict[str, dict[str, tuple[str, int]]] = defaultdict(dict)
        if "span_speaker_overrides" in tables:
            for r in con.execute("SELECT source_id, span_id, speaker, is_owner FROM span_speaker_overrides"):
                overrides[r["source_id"]][r["span_id"]] = (str(r["speaker"] or ""), int(r["is_owner"] or 0))

        rec_cache_dirty = False
        live_source_ids: set[str] = set()
        for row in con.execute(
            "SELECT id, revision, updated FROM sources WHERE deleted=0 AND updated>=? ORDER BY updated DESC LIMIT 90",
            (cutoff_30 - 86400.0,),
        ):
            sid = str(row["id"])
            live_source_ids.add(sid)
            ov = overrides.get(sid, {})
            ov_sig = hashlib.sha1(
                json.dumps(sorted(ov.items()), ensure_ascii=False).encode("utf-8")
            ).hexdigest()[:12] if ov else "0"
            sig = f"{row['revision']}:{int(row['updated'] or 0)}:{ov_sig}"
            cached_src = rec_cache.get(sid)

            if cached_src and cached_src.get("sig") == sig:
                events = cached_src.get("events") or []
            else:
                payload_row = con.execute("SELECT payload FROM sources WHERE id=?", (sid,)).fetchone()
                events = []
                if payload_row and payload_row["payload"]:
                    try:
                        spans = (json.loads(payload_row["payload"])).get("spans") or []
                    except Exception:
                        spans = []
                    for sp in spans:
                        ra = sp.get("recorded_at")
                        if not isinstance(ra, (int, float)):
                            continue
                        sp_id = sp.get("id")
                        if sp_id in ov:
                            lbl, is_own = ov[sp_id]
                            if is_own:
                                continue
                        else:
                            if sp.get("is_owner") is True:
                                continue
                            lbl = sp.get("speaker") or sp.get("speaker_name") or ""
                        lbl = str(lbl or "").strip()
                        if is_owner_or_generic(lbl):
                            continue
                        events.append([float(ra), lbl])
                rec_cache[sid] = {"sig": sig, "events": events}
                rec_cache_dirty = True

            timed_7: list[tuple[float, str]] = []
            timed_30: list[tuple[float, str]] = []
            for ts, lbl in events:
                if ts < cutoff_30 or is_owner_or_generic(lbl):
                    continue
                day_s = time.strftime("%Y-%m-%d", time.localtime(ts))
                vs = out["voice_stats"].setdefault(lbl, {"spans_7d": 0, "spans_30d": 0, "_days": set(), "last_day": ""})
                vs["spans_30d"] += 1
                vs["_days"].add(day_s)
                if day_s > vs["last_day"]:
                    vs["last_day"] = day_s
                timed_30.append((ts, lbl))
                if ts >= cutoff_7:
                    vs["spans_7d"] += 1
                    timed_7.append((ts, lbl))

            for timed, counter in ((timed_30, out["peer_co_30d"]), (timed_7, out["peer_co_7d"])):
                if len(timed) < 2:
                    continue
                timed.sort(key=lambda x: x[0])
                pairs: set[tuple[str, str]] = set()
                last_at: dict[str, float] = {}
                for ts, lbl in timed:
                    for other_lbl, other_ts in last_at.items():
                        if other_lbl != lbl and (ts - other_ts) <= 600.0:
                            pairs.add(tuple(sorted((lbl, other_lbl))))
                    last_at[lbl] = ts
                for pair in pairs:
                    counter[pair] += 2
                    out["peer_co_kind"][pair].add("voice")

        if rec_cache_dirty:
            pruned = {k: v for k, v in rec_cache.items() if k in live_source_ids}
            _atomic_write_json(rec_cache_path, {"version": 1, "sources": pruned})

    # 2. Feishu DMs & focused groups (<=15 participants) via SQL json_extract
    if "connector_items" in tables:
        threads: dict[str, dict[str, Any]] = {}
        for row in con.execute(
            """
            SELECT thread_id, title, sender, channel, occurred_at,
                   json_extract(metadata, '$.policy_action') AS policy_action,
                   json_extract(metadata, '$.sender_id') AS sender_id,
                   json_extract(metadata, '$.msg_type') AS msg_type,
                   json_extract(metadata, '$.is_self') AS is_self,
                   json_extract(metadata, '$.chat_type') AS chat_type
            FROM connector_items
            WHERE connector='feishu'
              AND item_type IN ('feishu_message', 'message')
              AND occurred_at >= ? AND occurred_at <= ?
            ORDER BY occurred_at DESC
            LIMIT 8000
            """,
            (cutoff_30, now_ts + 300.0),
        ):
            if str(row["policy_action"] or "").lower() in ("drop", "archive_only"):
                continue
            sid = str(row["sender_id"] or row["sender"] or "").strip().lower()
            if sid.startswith("cli_") or str(row["msg_type"] or "").lower() in ("interactive", "system"):
                continue
            tid = str(row["thread_id"] or "")
            if not tid:
                continue
            ts = float(row["occurred_at"])
            day_s = time.strftime("%Y-%m-%d", time.localtime(ts))
            sender = str(row["sender"] or "").strip()
            is_self = (
                bool(row["is_self"])
                or (not sender)
                or (sender.lower() in out["owner_keys"])
                or sender.startswith(("我（", "我("))
            )
            tb = threads.setdefault(tid, {
                "channel": str(row["channel"] or ""),
                "title": str(row["title"] or ""),
                "chat_type": str(row["chat_type"] or "").lower(),
                "my_7d": 0, "my_30d": 0,
                "others": {},
                "days_7d": set(), "days_30d": set(),
                "last_day": "",
            })
            tb["days_30d"].add(day_s)
            if ts >= cutoff_7:
                tb["days_7d"].add(day_s)
            if day_s > tb["last_day"]:
                tb["last_day"] = day_s
            if is_self:
                tb["my_30d"] += 1
                if ts >= cutoff_7:
                    tb["my_7d"] += 1
            elif sender:
                ost = tb["others"].setdefault(sender, {"c7": 0, "c30": 0, "last_day": ""})
                ost["c30"] += 1
                if ts >= cutoff_7:
                    ost["c7"] += 1
                if day_s > ost["last_day"]:
                    ost["last_day"] = day_s

        for tid, tb in threads.items():
            others = list(tb["others"].keys())
            looks_dm = (
                tb["channel"].startswith("飞书私聊")
                or tb["title"].startswith("飞书私聊")
                or tb["chat_type"] in ("p2p", "dm", "direct")
            )
            if looks_dm and len(others) == 1:
                p = others[0]
                ost = tb["others"][p]
                dm = out["dm_stats"].setdefault(p, {"msgs_7d": 0, "msgs_30d": 0, "last_day": ""})
                dm["msgs_30d"] += tb["my_30d"] + ost["c30"]
                dm["msgs_7d"] += tb["my_7d"] + ost["c7"]
                if tb["last_day"] > dm["last_day"]:
                    dm["last_day"] = tb["last_day"]
            elif others and len(others) <= 15:
                act_30 = [p for p, ost in tb["others"].items() if ost["c30"] >= 2 and not is_owner_or_generic(p)]
                act_7 = [p for p, ost in tb["others"].items() if ost["c7"] >= 2 and not is_owner_or_generic(p)]
                for p, ost in tb["others"].items():
                    if is_owner_or_generic(p):
                        continue
                    gs = out["group_stats"].setdefault(p, {"msgs_7d": 0, "msgs_30d": 0, "last_day": ""})
                    gs["msgs_30d"] += ost["c30"]
                    gs["msgs_7d"] += ost["c7"]
                    if ost["last_day"] > gs["last_day"]:
                        gs["last_day"] = ost["last_day"]
                for act, counter in ((act_30, out["peer_co_30d"]), (act_7, out["peer_co_7d"])):
                    act_s = sorted(act)
                    for i in range(len(act_s)):
                        for j in range(i + 1, len(act_s)):
                            counter[(act_s[i], act_s[j])] += 1
                            out["peer_co_kind"][(act_s[i], act_s[j])].add("feishu_group")

    return out


def _build_graph_uncached(
    data_dir: Path,
    *,
    entries: list[tuple[str, Path, float]],
    watermark: str,
    today: dt.date,
    con: sqlite3.Connection | None,
    tables: set[str],
) -> dict[str, Any]:
    all_md: dict[str, tuple[Path, str, float]] = {}
    for rel, path, mt in entries:
        try:
            all_md[rel] = (path, path.read_text(encoding="utf-8", errors="ignore"), mt)
        except OSError:
            continue

    valid_paths = set(all_md.keys())
    behav = _extract_behavioral_signals(data_dir, today, con, tables)

    nodes: dict[str, dict[str, Any]] = {}
    alias_to_person: dict[str, str] = {}
    vp_aliases_by_path: dict[str, set[str]] = defaultdict(set)
    for vp in behav["voice_profiles"]:
        mf = vp.get("memory_file")
        if mf and mf in valid_paths:
            if vp["name"]:
                vp_aliases_by_path[mf].add(vp["name"])
            for a in vp.get("aliases") or []:
                vp_aliases_by_path[mf].add(a)

    for rel, (path, txt, mt) in all_md.items():
        if rel in INDEX_OR_EXCLUDED_PATHS or rel.startswith(("journal/", "projects/meeting-briefs/")):
            continue
        top = rel.split("/")[0]
        if top == "people":
            meta = _extract_person_meta(txt, path.stem)
            all_al = set(meta["aliases"]) | vp_aliases_by_path.get(rel, set())
            meta["aliases"] = sorted(all_al)
            for al in all_al:
                k = al.strip().lower()
                if len(k) >= 2 and k not in behav["owner_keys"]:
                    alias_to_person[k] = rel
            kind = "person"
        elif top == "projects":
            meta = _extract_non_person_meta(rel, txt)
            kind = "project"
        elif top == "topics":
            meta = _extract_non_person_meta(rel, txt)
            kind = "topic"
        elif top == "life":
            meta = _extract_non_person_meta(rel, txt)
            kind = "life"
        else:
            continue

        inline_date = _extract_latest_inline_date(txt, today)
        mtime_date = dt.date.fromtimestamp(mt).isoformat()
        parts = Path(rel).parts
        parent_project = f"projects/{parts[1]}.md" if (len(parts) >= 3 and parts[0] == "projects") else None
        nodes[rel] = {
            "id": rel,
            "memory_id": _page_id(rel),
            "kind": kind,
            "parent_project": parent_project if (parent_project in valid_paths and parent_project != rel) else None,
            "label": meta["short_label"],
            "full_title": meta["full_title"],
            "display_name": meta["display_name"],
            "mono": meta.get("mono"),
            "role_tag": meta["role_tag"],
            "summary": meta["summary"],
            "is_family": meta.get("is_family", False),
            "aliases": meta.get("aliases", []),
            "last_evidence_date": inline_date or mtime_date,
            "direct_7d": 0.0,
            "direct_30d": 0.0,
            "direct_all": 0.0,
            "recent_bullets": [],
            "behavioral": {},
            "_sections": meta.get("sections", {}),
        }

    def resolve_person_name(name: str) -> str | None:
        k = str(name or "").strip().lower()
        if not k or k in behav["owner_keys"]:
            return None
        if k in alias_to_person:
            return alias_to_person[k]
        k2 = re.sub(r"[（(][^）)]+[）)]", "", k).strip()
        return alias_to_person.get(k2)

    for raw_name, dm in behav["dm_stats"].items():
        pid = resolve_person_name(raw_name)
        if not pid or pid not in nodes:
            continue
        nd = nodes[pid]
        b = nd["behavioral"]
        b["dm_msgs_7d"] = b.get("dm_msgs_7d", 0) + dm["msgs_7d"]
        b["dm_msgs_30d"] = b.get("dm_msgs_30d", 0) + dm["msgs_30d"]
        if dm["last_day"] and dm["last_day"] > nd["last_evidence_date"]:
            nd["last_evidence_date"] = dm["last_day"]
        if dm["msgs_7d"] > 0:
            nd["direct_7d"] += min(9.0, 2.0 + math.log1p(dm["msgs_7d"]) * 1.6)
        if dm["msgs_30d"] > 0:
            nd["direct_30d"] += min(10.0, 2.0 + math.log1p(dm["msgs_30d"]) * 1.6)

    for raw_name, gs in behav["group_stats"].items():
        pid = resolve_person_name(raw_name)
        if not pid or pid not in nodes:
            continue
        nd = nodes[pid]
        b = nd["behavioral"]
        b["grp_msgs_7d"] = b.get("grp_msgs_7d", 0) + gs["msgs_7d"]
        b["grp_msgs_30d"] = b.get("grp_msgs_30d", 0) + gs["msgs_30d"]
        if gs["last_day"] and gs["last_day"] > nd["last_evidence_date"]:
            nd["last_evidence_date"] = gs["last_day"]
        if gs["msgs_7d"] > 0:
            nd["direct_7d"] += min(3.5, math.log1p(gs["msgs_7d"]) * 0.75)

    for raw_name, vs in behav["voice_stats"].items():
        pid = resolve_person_name(raw_name)
        if not pid or pid not in nodes:
            continue
        nd = nodes[pid]
        b = nd["behavioral"]
        b["voice_spans_7d"] = b.get("voice_spans_7d", 0) + vs["spans_7d"]
        b["voice_spans_30d"] = b.get("voice_spans_30d", 0) + vs["spans_30d"]
        if vs["last_day"] and vs["last_day"] > nd["last_evidence_date"]:
            nd["last_evidence_date"] = vs["last_day"]
        if vs["spans_7d"] > 0:
            nd["direct_7d"] += min(10.0, 2.5 + math.log1p(vs["spans_7d"]) * 1.25)
        if vs["spans_30d"] > 0:
            nd["direct_30d"] += min(12.0, 2.5 + math.log1p(vs["spans_30d"]) * 1.25)

    edges: dict[tuple[str, str], dict[str, Any]] = {}

    def add_edge(
        a: str,
        b: str,
        *,
        w_all: float = 0.0,
        w_7d: float = 0.0,
        w_30d: float = 0.0,
        signal: str,
        rel_hint: str | None = None,
        rel_priority: int = 10,
        ev_date: str | None = None,
        ev_snippet: str | None = None,
    ) -> None:
        if a == b or a not in nodes or b not in nodes:
            return
        key = (a, b) if a < b else (b, a)
        e = edges.get(key)
        if e is None:
            e = {
                "a": key[0],
                "b": key[1],
                "w_7d": 0.0,
                "w_30d": 0.0,
                "w_all": 0.0,
                "signals": set(),
                "rel": None,
                "rel_priority": 99,
                "last_date": "",
                "snippets": [],
                "co_count": 0,
            }
            edges[key] = e
        e["w_all"] += w_all
        e["w_30d"] += w_30d
        e["w_7d"] += w_7d
        e["signals"].add(signal)
        if rel_hint and rel_priority < e["rel_priority"]:
            e["rel"] = rel_hint
            e["rel_priority"] = rel_priority
        if ev_date and ev_date > e["last_date"]:
            e["last_date"] = ev_date
        if ev_snippet and len(e["snippets"]) < 3 and ev_snippet not in e["snippets"]:
            e["snippets"].append(ev_snippet)
        if signal in ("journal_co", "brief_co"):
            e["co_count"] += 1

    # Signal A: Directory parent-child inside projects/
    for nid, nd in nodes.items():
        parent = nd["parent_project"]
        if parent and parent in nodes:
            d_age = _parse_date_to_days(nd["last_evidence_date"], today)
            w7 = 2.6 if (d_age is not None and d_age <= 7) else 0.4
            w30 = 2.6 if (d_age is not None and d_age <= 30) else 0.6
            add_edge(
                parent,
                nid,
                w_all=2.8,
                w_30d=w30,
                w_7d=w7,
                signal="hierarchy",
                rel_hint="子线项目",
                rel_priority=3,
                ev_date=nd["last_evidence_date"],
            )

    # Signal B: Structured `people/*.md` sections (`## 当前交集` & `## 常一起出现`)
    for pid, nd in nodes.items():
        if nd["kind"] != "person":
            continue
        secs = nd["_sections"]
        for ln in secs.get("当前交集", []):
            refs = _extract_path_refs(ln, set(nodes.keys()))
            if not refs:
                continue
            cleaned = _clean_markdown_inline(ln)
            d_inline = _extract_latest_inline_date(ln, today) or nd["last_evidence_date"]
            age = _parse_date_to_days(d_inline, today)
            w7 = 4.6 if (age is not None and age <= 7) else 2.2
            w30 = 4.6 if (age is not None and age <= 30) else 2.5
            for target in refs:
                if target == pid:
                    continue
                target_kind = nodes[target]["kind"]
                if target_kind == "person":
                    add_edge(
                        pid,
                        target,
                        w_all=2.4,
                        w_30d=2.2,
                        w_7d=1.8 if (age is not None and age <= 7) else 0.8,
                        signal="person_overlap_peer",
                        rel_hint="家庭日常" if (nd["is_family"] and nodes[target]["is_family"]) else "项目协同",
                        rel_priority=3,
                        ev_date=d_inline,
                        ev_snippet=cleaned[:90],
                    )
                else:
                    # Prefer the person's role_tag + specific clause text; for life nodes default to 日常相关.
                    default_lbl = "家庭同住" if (target_kind == "life" and nd["is_family"]) else (
                        "日常相关" if target_kind == "life" else "当前交集"
                    )
                    rel_lbl = _infer_rel_label(nd["role_tag"], "") or _infer_rel_label(cleaned, default_lbl)
                    add_edge(
                        pid,
                        target,
                        w_all=5.0,
                        w_30d=w30,
                        w_7d=w7,
                        signal="person_overlap",
                        rel_hint=rel_lbl,
                        rel_priority=1,
                        ev_date=d_inline,
                        ev_snippet=cleaned[:90],
                    )

        co_text = "\n".join(secs.get("常一起出现", []))
        if co_text.strip():
            for clause in re.split(r"[。；;\n，,]+", co_text):
                refs = [r for r in _extract_path_refs(clause, set(nodes.keys())) if r != pid]
                if not refs:
                    continue
                cleaned = _clean_markdown_inline(clause)
                for target in refs:
                    tk = nodes[target]["kind"]
                    fallback = "日常相关" if tk == "life" else (
                        "家庭日常" if (nd["is_family"] and nodes[target].get("is_family")) else "常一起协作"
                    )
                    rel_lbl = _infer_rel_label(cleaned, fallback)
                    add_edge(
                        pid,
                        target,
                        w_all=3.0,
                        w_30d=2.6,
                        w_7d=2.0,
                        signal="person_co_section",
                        rel_hint=rel_lbl,
                        rel_priority=2,
                        ev_date=nd["last_evidence_date"],
                        ev_snippet=cleaned[:90],
                    )

    # Signal C: Explicit body cross-references across entity notes
    for nid, nd in nodes.items():
        _, txt, _ = all_md[nid]
        refs = _extract_path_refs(txt, set(nodes.keys()))
        age = _parse_date_to_days(nd["last_evidence_date"], today)
        w7 = 2.0 if (age is not None and age <= 7) else 0.5
        w30 = 2.2 if (age is not None and age <= 30) else 0.8
        for target in refs:
            if target == nid:
                continue
            tnd = nodes[target]
            k_pair = {nd["kind"], tnd["kind"]}
            if "life" in k_pair:
                fallback = "日常相关"
                cue_src = (nd["role_tag"] if nd["kind"] == "person" else tnd["role_tag"])
            elif k_pair == {"project", "topic"}:
                fallback = "深度关联"
                cue_src = nd["role_tag"] + " " + tnd["role_tag"]
            elif "person" in k_pair:
                # Prefer the person's own role_tag rather than generic project body keywords!
                person_nd = nd if nd["kind"] == "person" else tnd
                fallback = "关联协作者"
                cue_src = person_nd["role_tag"]
            else:
                fallback = "关联脉络"
                cue_src = nd["role_tag"] + " " + tnd["role_tag"]
            add_edge(
                nid,
                target,
                w_all=2.2,
                w_30d=w30,
                w_7d=w7,
                signal="explicit_ref",
                rel_hint=_infer_rel_label(cue_src, fallback),
                rel_priority=5,
                ev_date=nd["last_evidence_date"],
            )

    # Signal D: Dated journal & meeting-brief bullet-level hyperedges
    person_alias_pairs: list[tuple[str, str]] = []
    for pid, nd in nodes.items():
        if nd["kind"] == "person":
            for al in nd["aliases"]:
                if len(al) >= 2 and not _ANON_FEISHU_ID_RE.match(al):
                    person_alias_pairs.append((al, pid))
    person_alias_pairs.sort(key=lambda x: -len(x[0]))

    # High-precision unambiguous life-note title hints (only for life/*.md titles >= 3 chars)
    safe_life_hints: list[tuple[str, str]] = [
        (nd["display_name"].lower(), lid)
        for lid, nd in nodes.items()
        if nd["kind"] == "life" and len(nd["display_name"]) >= 3
    ]

    def match_people_in_text(text: str) -> set[str]:
        matched: set[str] = set()
        low = text.lower()
        for al, pid in person_alias_pairs:
            if al.isascii():
                if re.search(rf"\b{re.escape(al.lower())}\b", low):
                    matched.add(pid)
            elif al in text:
                matched.add(pid)
        return matched

    dated_docs: list[tuple[str, str, str, str]] = []
    for rel, (_, txt, _) in all_md.items():
        if rel.startswith("journal/"):
            m = _JOURNAL_DATE_RE.search(rel)
            if m:
                dated_docs.append((rel, m.group(1), "journal_co", txt))
        elif rel.startswith("projects/meeting-briefs/"):
            m = _BRIEF_DATE_RE.match(rel)
            if m:
                dated_docs.append((rel, m.group(1), "brief_co", txt))

    for _, date_str, sig_kind, txt in dated_docs:
        age = _parse_date_to_days(date_str, today)
        if age is None:
            continue
        decay = math.exp(-age / 10.0)
        for sec_blk in re.split(r"\n(?=##\s+)", txt):
            sec_lines = sec_blk.splitlines()
            current_sec_project: str | None = None
            if sec_lines and sec_lines[0].startswith("## "):
                sec_hdr = sec_lines[0][3:].strip().lower()
                for kw, target_proj in _SECTION_HEADING_HINTS:
                    if kw in sec_hdr and target_proj in nodes:
                        current_sec_project = target_proj
                        break
            for blk in re.split(r"\n(?=[-*]\s+)", sec_blk):
                blk_s = blk.strip()
                if len(blk_s) < 12 or blk_s.startswith("#"):
                    continue
                explicit_ents = set(_extract_path_refs(blk_s, set(nodes.keys())))
                named_people = match_people_in_text(blk_s)
                ents = explicit_ents | named_people
                if current_sec_project:
                    ents.add(current_sec_project)
                else:
                    low_blk = blk_s.lower()
                    for kw, life_id in safe_life_hints:
                        if kw in low_blk:
                            ents.add(life_id)
                if not ents:
                    continue

                raw_first = re.sub(r"^[-*\s]+", "", blk_s.splitlines()[0])
                m_bold = re.match(r"^\*\*([^*]{2,55})\*\*[：:]\s*(.*)$", raw_first)
                if m_bold:
                    headline = _clean_markdown_inline(m_bold.group(1))
                    body_tail = _clean_markdown_inline(m_bold.group(2))
                    raw_bullet = f"{headline}：{body_tail}" if body_tail else headline
                    bullet_summary = _trim_summary_clause(raw_bullet, 72)
                else:
                    bullet_summary = _trim_summary_clause(_clean_markdown_inline(raw_first), 72)
                ev_label = f"[{date_str[5:]}] {bullet_summary}"

                for eid in ents:
                    nd = nodes[eid]
                    if date_str > nd["last_evidence_date"]:
                        nd["last_evidence_date"] = date_str
                    nd["direct_all"] += 0.6 + decay
                    if age <= 30:
                        nd["direct_30d"] += 0.9 + 1.4 * decay
                    if age <= 7:
                        nd["direct_7d"] += 1.4 + 2.0 * decay
                    if age <= 21:
                        nd["recent_bullets"].append((date_str, bullet_summary))

                ent_list = sorted(ents)
                if 2 <= len(ent_list) <= 6:
                    pair_w = 1.6 * decay
                    w7 = (1.8 * decay) if age <= 7 else 0.0
                    w30 = (1.6 * decay) if age <= 30 else 0.0
                    for i in range(len(ent_list)):
                        for j in range(i + 1, len(ent_list)):
                            na, nb = nodes[ent_list[i]], nodes[ent_list[j]]
                            fallback = "日常相关" if ("life" in (na["kind"], nb["kind"])) else "近期共现"
                            rel_lbl = _infer_rel_label(bullet_summary, fallback)
                            add_edge(
                                ent_list[i],
                                ent_list[j],
                                w_all=0.8 + pair_w,
                                w_30d=w30,
                                w_7d=w7,
                                signal=sig_kind,
                                rel_hint=rel_lbl,
                                rel_priority=4,
                                ev_date=date_str,
                                ev_snippet=ev_label,
                            )

    # Signal E: Behavioral co-occurrence from recordings & focused Feishu groups
    for (na, nb), w in behav["peer_co_30d"].items():
        pa, pb = resolve_person_name(na), resolve_person_name(nb)
        if not pa or not pb or pa == pb:
            continue
        w7_raw = behav["peer_co_7d"].get((na, nb), 0)
        kinds = behav["peer_co_kind"].get((na, nb), set())
        lbl = "同场录音" if "voice" in kinds else "飞书同群"
        add_edge(
            pa,
            pb,
            w_all=min(3.0, 0.55 * w),
            w_30d=min(3.0, 0.55 * w),
            w_7d=min(3.0, 0.75 * w7_raw),
            signal="behavioral_co",
            rel_hint=lbl,
            rel_priority=3,
        )

    # Roll up recent activity from child project files into parent project
    for nid, nd in nodes.items():
        parent = nd["parent_project"]
        if parent and parent in nodes:
            pnd = nodes[parent]
            pnd["direct_7d"] += nd["direct_7d"] * 0.22
            pnd["direct_30d"] += nd["direct_30d"] * 0.22
            if nd["last_evidence_date"] > pnd["last_evidence_date"]:
                pnd["last_evidence_date"] = nd["last_evidence_date"]

    # Score nodes cleanly
    deg_7d: Counter[str] = Counter()
    deg_30d: Counter[str] = Counter()
    deg_all: Counter[str] = Counter()
    for e in edges.values():
        if e["w_7d"] >= 1.0:
            deg_7d[e["a"]] += e["w_7d"]
            deg_7d[e["b"]] += e["w_7d"]
        if e["w_30d"] >= 1.0:
            deg_30d[e["a"]] += e["w_30d"]
            deg_30d[e["b"]] += e["w_30d"]
        deg_all[e["a"]] += e["w_all"]
        deg_all[e["b"]] += e["w_all"]

    for nid, nd in nodes.items():
        age = _parse_date_to_days(nd["last_evidence_date"], today)
        nd["days_since_active"] = age if age is not None else 999
        nd["recent_bullets"].sort(key=lambda x: x[0], reverse=True)
        seen_b: set[str] = set()
        uniq_b: list[tuple[str, str]] = []
        for d_s, t_s in nd["recent_bullets"]:
            if t_s not in seen_b:
                seen_b.add(t_s)
                uniq_b.append((d_s, t_s))
        nd["recent_bullets"] = uniq_b[:3]

        rec7 = math.exp(-nd["days_since_active"] / 5.0) * 5.0 if nd["days_since_active"] <= 10 else 0.0
        rec30 = math.exp(-nd["days_since_active"] / 14.0) * 5.0 if nd["days_since_active"] <= 35 else 0.0
        nd["score_7d"] = round(nd["direct_7d"] + rec7 + min(4.5, math.log1p(deg_7d[nid]) * 1.1), 2)
        nd["score_30d"] = round(nd["direct_30d"] + rec30 + min(4.5, math.log1p(deg_30d[nid]) * 1.1), 2)
        nd["score_all"] = round(nd["direct_all"] + min(6.0, math.log1p(deg_all[nid]) * 1.4), 2)

    def build_orbit(center_id: str, window: str, limit: int = 6) -> list[dict[str, Any]]:
        w_key = f"w_{window}"
        center_kind = nodes[center_id]["kind"]
        cands = []
        for e in edges.values():
            other = e["b"] if e["a"] == center_id else (e["a"] if e["b"] == center_id else None)
            if not other:
                continue
            w = e[w_key]
            if window == "7d" and w < 0.8 and nodes[other]["days_since_active"] > 10:
                continue
            if window == "30d" and w < 0.6 and nodes[other]["days_since_active"] > 35:
                continue
            if w <= 0.1:
                continue
            rel = e["rel"] or (f"共现 {e['co_count']} 次" if e["co_count"] >= 2 else "关联")
            cands.append({
                "id": other,
                "label": nodes[other]["label"],
                "kind": nodes[other]["kind"],
                "rel": rel,
                "weight": round(w, 2),
                "days": nodes[other]["days_since_active"],
            })
        cands.sort(key=lambda x: (-x["weight"], x["days"], x["label"]))

        people_c = [x for x in cands if x["kind"] == "person"]
        non_people_c = [x for x in cands if x["kind"] != "person"]
        chosen = (
            non_people_c[:3] + people_c[:3]
            if center_kind == "person"
            else people_c[:3] + non_people_c[:3]
        )
        used = {x["id"] for x in chosen}
        for x in cands:
            if len(chosen) >= limit:
                break
            if x["id"] not in used:
                chosen.append(x)
                used.add(x["id"])
        chosen.sort(key=lambda x: (-x["weight"], x["days"], x["label"]))
        return chosen[:limit]

    def rank_hubs(scope: str, window: str, limit: int = 7) -> list[str]:
        s_key = f"score_{window}"
        if scope == "projects":
            cands: list[tuple[float, str]] = []
            for nid, nd in nodes.items():
                if nd["kind"] not in ("project", "life", "topic"):
                    continue
                if window == "7d" and nd["days_since_active"] > 10:
                    continue
                if window == "30d" and nd["days_since_active"] > 35:
                    continue
                nbs = build_orbit(nid, window, limit=6)
                min_nb = 1 if (nd["kind"] == "life" or nd["parent_project"] is None) else 2
                if len(nbs) < min_nb:
                    continue
                bonus = (
                    1.35 if (nd["kind"] == "project" and nd["parent_project"] is None)
                    else (1.15 if nd["kind"] == "project" else (1.2 if nd["kind"] == "life" else 0.72))
                )
                cands.append((nd[s_key] * bonus, nid))
            cands.sort(key=lambda x: (-x[0], x[1]))
            selected: list[str] = []
            per_parent: Counter[str] = Counter()
            for _, nid in cands:
                if len(selected) >= limit:
                    break
                parent = nodes[nid]["parent_project"]
                if parent and per_parent[parent] >= 2:
                    continue
                selected.append(nid)
                if parent:
                    per_parent[parent] += 1
            return selected

        cands = []
        for nid, nd in nodes.items():
            if nd["kind"] != "person":
                continue
            if window == "7d" and nd["days_since_active"] > 10:
                continue
            if window == "30d" and nd["days_since_active"] > 35:
                continue
            if not build_orbit(nid, window, limit=6):
                continue
            cands.append((nd[s_key], nid))
        cands.sort(key=lambda x: (-x[0], x[1]))
        chosen = [nid for _, nid in cands[:limit]]
        family_cands = [nid for _, nid in cands if nodes[nid].get("is_family") and nid not in chosen]
        if family_cands and len(chosen) >= 2:
            chosen = chosen[: limit - 1] + [family_cands[0]]
        return chosen

    hubs = {
        "projects": {w: rank_hubs("projects", w, 7) for w in ("7d", "30d", "all")},
        "people": {w: rank_hubs("people", w, 7) for w in ("7d", "30d", "all")},
    }
    # Graceful fallback: if a narrower window has zero hubs, fall back to wider window's hubs.
    for scope in ("projects", "people"):
        if not hubs[scope]["30d"]:
            hubs[scope]["30d"] = hubs[scope]["all"][:5]
        if not hubs[scope]["7d"]:
            hubs[scope]["7d"] = hubs[scope]["30d"][:5]

    # Compact Active-Focus block for Master / Morning Briefing injection
    focus_lines = [f"## 近期关注脉络（近 7 天，截至 {today.isoformat()}）"]
    proj_hubs_7 = hubs["projects"]["7d"][:5]
    if proj_hubs_7:
        focus_lines.append("### 活跃项目与生活主线")
        for pid in proj_hubs_7:
            nd = nodes[pid]
            nbs = build_orbit(pid, "7d", limit=4)
            peeps = [x["label"] for x in nbs if x["kind"] == "person"][:3]
            subs = [x["label"] for x in nbs if x["kind"] != "person"][:2]
            latest = nd["recent_bullets"][0][1] if nd["recent_bullets"] else nd["summary"][:52]
            seg = [f"- **{nd['label']}**（`{pid}`，{nd['last_evidence_date']}）：{latest}"]
            if peeps:
                seg.append(f"相关人：{'/'.join(peeps)}")
            if subs:
                seg.append(f"关联：{'/'.join(subs)}")
            focus_lines.append(" · ".join(seg))

    peep_hubs_7 = hubs["people"]["7d"][:6]
    if peep_hubs_7:
        focus_lines.append("### 高频协作与生活人物")
        for pid in peep_hubs_7:
            nd = nodes[pid]
            nbs = build_orbit(pid, "7d", limit=4)
            projs = [x["label"] for x in nbs if x["kind"] in ("project", "life", "topic")][:2]
            b = nd["behavioral"]
            sig_parts = []
            if b.get("dm_msgs_7d"):
                sig_parts.append(f"私聊{b['dm_msgs_7d']}条")
            if b.get("voice_spans_7d"):
                sig_parts.append(f"录音{b['voice_spans_7d']}段")
            if b.get("grp_msgs_7d"):
                sig_parts.append(f"群聊{b['grp_msgs_7d']}条")
            sig_str = f"（近7天 {'/'.join(sig_parts)}）" if sig_parts else ""
            proj_str = f" · 交集：{'/'.join(projs)}" if projs else ""
            focus_lines.append(f"- **{nd['display_name']}**（{nd['role_tag'] or '联系人'}）{sig_str}{proj_str} [`{pid}`]")

    active_focus_prompt = "\n".join(focus_lines) if (proj_hubs_7 or peep_hubs_7) else ""

    # Wire-compact nodes & edges for iOS client
    wire_nodes: dict[str, dict[str, Any]] = {}
    for nid, nd in nodes.items():
        days = nd["days_since_active"]
        b = nd["behavioral"]
        act_parts = []
        if b.get("dm_msgs_7d"):
            act_parts.append(f"近7天私聊 {b['dm_msgs_7d']} 条")
        if b.get("voice_spans_7d"):
            act_parts.append(f"录音 {b['voice_spans_7d']} 段")
        if b.get("grp_msgs_7d"):
            act_parts.append(f"群聊 {b['grp_msgs_7d']} 条")
        summary = nd["summary"]
        if nd["recent_bullets"]:
            latest_b = nd["recent_bullets"][0][1]
            if not latest_b.endswith("…") and len(latest_b) < 48 and summary and summary != nd["full_title"]:
                sep = "" if latest_b.endswith(("。", "！", "？", ".", "!", "?")) else "。"
                summary = f"最新：{latest_b}{sep}{summary}"
            else:
                summary = f"最新：{latest_b}"
        wire_nodes[nid] = {
            "id": nid,
            "memory_id": nd["memory_id"],
            "kind": nd["kind"],
            "label": nd["label"],
            "full_title": nd["full_title"],
            "mono": nd.get("mono"),
            "tone": _pick_tone(nid, nd["kind"], days),
            "days_since_active": days,
            "date_label": _format_date_label(nd["last_evidence_date"], days),
            "activity_hint": " · ".join(act_parts),
            "summary": _trim_summary_clause(summary, 140),
        }

    wire_edges = [
        {
            "a": e["a"],
            "b": e["b"],
            "rel": e["rel"] or "关联",
            "w_7d": round(e["w_7d"], 2),
            "w_30d": round(e["w_30d"], 2),
            "w_all": round(e["w_all"], 2),
        }
        for e in edges.values()
        if e["w_all"] > 0.1
    ]

    return {
        "version": GRAPH_SCHEMA_VERSION,
        "generated_at": today.isoformat(),
        "watermark": watermark,
        "hubs": hubs,
        "nodes": wire_nodes,
        "edges": wire_edges,
        "active_focus_prompt": active_focus_prompt,
        "stats": {
            "entity_nodes": len(wire_nodes),
            "total_edges": len(wire_edges),
            "active_edges_7d": sum(1 for e in wire_edges if e["w_7d"] >= 0.8),
        },
    }


def read_memory_graph(
    data_dir: str | Path,
    *,
    store: Any = None,
    now: float | None = None,
    include_prompt: bool = False,
) -> dict[str, Any]:
    """Return watermark-cached Project & People memory graph snapshot (0 LLM tokens)."""
    base = Path(data_dir)
    today = dt.date.fromtimestamp(now) if now is not None else dt.date.today()
    mem_dir = memory_home(base) / "memories"
    md_wm, entries = _compute_vault_watermark(mem_dir)

    con: sqlite3.Connection | None = None
    owns_con = False
    tables: set[str] = set()
    sql_wm = "nosql"
    try:
        if store is not None and getattr(store, "db", None) is not None:
            con = store.db
        else:
            db_path = base / "context" / "context.sqlite"
            if db_path.is_file():
                con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
                con.row_factory = sqlite3.Row
                owns_con = True
        if con is not None:
            tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            sql_wm = _read_sqlite_watermark(con, tables)

        watermark = f"v{GRAPH_SCHEMA_VERSION}:{today.isoformat()}:{md_wm}:{sql_wm}"
        cache_key = str(base.resolve())
        with _MEM_CACHE_LOCK:
            hit = _MEM_GRAPH_CACHE.get(cache_key)
            if hit and hit[0] == watermark:
                snap = hit[1]
                return snap if include_prompt else _strip_prompt(snap)

        disk_cache_path = base / "runtime" / "memory-graph-cache.json"
        if disk_cache_path.is_file():
            try:
                loaded = json.loads(disk_cache_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict) and loaded.get("watermark") == watermark and loaded.get("version") == GRAPH_SCHEMA_VERSION:
                    with _MEM_CACHE_LOCK:
                        _MEM_GRAPH_CACHE[cache_key] = (watermark, loaded)
                    return loaded if include_prompt else _strip_prompt(loaded)
            except Exception:
                pass

        built = _build_graph_uncached(
            base,
            entries=entries,
            watermark=watermark,
            today=today,
            con=con,
            tables=tables,
        )
        with _MEM_CACHE_LOCK:
            _MEM_GRAPH_CACHE[cache_key] = (watermark, built)
        _atomic_write_json(disk_cache_path, built)
        return built if include_prompt else _strip_prompt(built)
    finally:
        if owns_con and con is not None:
            con.close()


def _strip_prompt(snapshot: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in snapshot.items() if k != "active_focus_prompt"}


def format_active_focus_prompt(
    data_dir: str | Path,
    *,
    store: Any = None,
    now: float | None = None,
    max_chars: int = 1400,
) -> tuple[str, str]:
    """Return `(active_focus_markdown, daily_stable_fingerprint)` for LLM prompt injection."""
    snap = read_memory_graph(data_dir, store=store, now=now, include_prompt=True)
    text = str(snap.get("active_focus_prompt") or "").strip()
    if max_chars > 0 and len(text) > max_chars:
        text = text[: max_chars - 1].rstrip() + "…"
    # Fingerprint only changes when the rendered focus block itself meaningfully changes.
    fp = hashlib.sha1(text.encode("utf-8")).hexdigest()[:16] if text else ""
    return text, fp


def related_nodes_for_path(
    data_dir: str | Path,
    relative_path: str,
    *,
    limit: int = 3,
    window: str = "30d",
    now: float | None = None,
) -> list[dict[str, str]]:
    """Return top 1-hop related nodes for a note path from the cached graph (fail-open)."""
    try:
        rel = str(relative_path or "").strip().lstrip("/")
        if not rel:
            return []
        snap = read_memory_graph(data_dir, now=now, include_prompt=False)
        nodes = snap.get("nodes") or {}
        if rel not in nodes:
            return []
        w_key = f"w_{window}" if window in ("7d", "30d", "all") else "w_30d"
        ranked: list[tuple[float, dict[str, str]]] = []
        for e in snap.get("edges") or []:
            other = e["b"] if e["a"] == rel else (e["a"] if e["b"] == rel else None)
            if not other or other not in nodes:
                continue
            w = float(e.get(w_key) or 0.0)
            if w <= 0.1:
                continue
            nd = nodes[other]
            ranked.append((w, {
                "path": other,
                "label": str(nd.get("label") or other),
                "kind": str(nd.get("kind") or "note"),
                "rel": str(e.get("rel") or "关联"),
            }))
        ranked.sort(key=lambda item: (-item[0], item[1]["path"]))
        return [item[1] for item in ranked[: max(1, limit)]]
    except Exception:
        return []
