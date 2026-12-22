"""Pure derived Threads & People Memory Graph + Active-Focus context engine.

Strictly read-only over Markdown memory notebooks (`memories/**/*.md`) and existing
behavioral evidence in `context.sqlite` (`voice_profiles`, `sources`, `connector_items`).
Never writes inferred facts into SQLite — materializes rebuildable derived snapshots under
`runtime/memory-graph-cache.json` keyed by content-addressed watermarks. Zero LLM tokens used.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from contextlib import closing
import datetime as dt
import hashlib
import json
import logging
import math
import os
from pathlib import Path
import re
import sqlite3
import threading
import time
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from momo_memory import _page_id, memory_home

log = logging.getLogger("momo.memory_graph")

GRAPH_SCHEMA_VERSION = 2
GRAPH_BACKGROUND_TTL_SECONDS = 900.0

INDEX_OR_EXCLUDED_PATHS = frozenset({
    "MEMORY.md",
    "USER.md",
    "MIND.md",
    "BRIEFING.md",
    "LEARNINGS.md",
    "PROACTIVE_PREFERENCES.md",
    "projects/overview.md",
    "projects/external-leads-and-samples.md",
})

_WIKILINK_RE = re.compile(r"\[\[([^\]|]+?)(?:\|([^\]]+))?\]\]")
_BACKTICK_PATH_RE = re.compile(
    r"`([A-Za-z0-9_\-\u4e00-\u9fff]+/[A-Za-z0-9_\-\u4e00-\u9fff/]+\.md)`"
)
_BARE_PATH_RE = re.compile(
    r"(?<![A-Za-z0-9_/\[\(`])([A-Za-z0-9_\-\u4e00-\u9fff]+/[A-Za-z0-9_\-\u4e00-\u9fff/]+\.md)"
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
    ("法务", "法务合规"),
    ("合规", "合规协作"),
    ("专利", "合规专利"),
    ("妻子", "家庭同住"),
    ("丈夫", "家庭同住"),
    ("配偶", "家庭同住"),
    ("伴侣", "家庭同住"),
    ("家庭", "家庭日常"),
    ("家人", "家庭日常"),
    ("同行", "结伴同行"),
    ("旅行", "结伴出行"),
    ("两只猫", "家里猫咪"),
    ("宠物", "家里宠物"),
    ("联调", "工程联调"),
    ("架构", "架构工程"),
    ("前端", "前端研发"),
    ("后端", "后端研发"),
    ("数据", "数据协作"),
    ("算法", "算法研发"),
    ("模型", "模型研发"),
    ("工程", "工程协作"),
    ("设计", "设计协作"),
    ("产品", "产品共创"),
    ("需求", "需求对齐"),
    ("增长", "增长运营"),
    ("销售", "商务销售"),
    ("市场", "市场推广"),
    ("运营", "运营协同"),
    ("调研", "专题调研"),
    ("访谈", "访谈共创"),
    ("评审", "方案评审"),
    ("规划", "规划对齐"),
    ("发布", "发布协作"),
    ("反馈", "一线反馈"),
    ("适配", "技术适配"),
    ("交付", "交付协作"),
)

_EXPLICIT_REL_AFTER_LINK_RE = re.compile(
    r"\[\[([^\]|]+?)(?:\|[^\]]+)?\]\]\s*[（(]([^）)\n]{2,12})[）)]"
)
_FRONTMATTER_RE = re.compile(r"^\ufeff?---\s*\n(.*?)\n[ \t]*---(?:\s*\n|$)", re.DOTALL)
_STATUS_LINE_RE = re.compile(r"^(?:[-*]\s*)?(?:\*\*)?(?:当前)?状态(?:\*\*)?\s*[：:]\s*(.+)$")
_GENERIC_ENTITY_STOPWORDS = frozenset({
    "项目", "人物", "生活", "专题", "笔记", "待办", "今日", "本周", "总览", "进展",
    "方案", "问题", "评审", "总结", "计划", "优化", "改进", "测试", "发布", "协作",
    "日常", "会议", "沟通", "记录", "分析", "调研", "架构", "设计", "工程", "模型",
})

# Section-heading hints ONLY match explicit `## ` headings (never loose body mentions like "MoMo 帮你记下").
_SECTION_HEADING_HINTS: tuple[tuple[str, str], ...] = (
    ("momo", "projects/momo-agent.md"),
)

_MEM_CACHE_LOCK = threading.Lock()
_MEM_GRAPH_CACHE: dict[str, dict[str, Any]] = {}
_BUILD_LOCKS: dict[str, threading.Lock] = {}
_BG_REFRESH_IN_FLIGHT: set[str] = set()


def _clean_markdown_inline(text: str, path_labels: dict[str, str] | None = None) -> str:
    s = str(text or "")

    def _replace_wiki(m: re.Match[str]) -> str:
        if m.group(2) and m.group(2).strip():
            return m.group(2).strip()
        raw = m.group(1).strip().lstrip("/")
        norm = raw if raw.endswith(".md") else f"{raw}.md"
        if path_labels and norm in path_labels:
            return path_labels[norm]
        return Path(raw).stem.strip()

    s = _WIKILINK_RE.sub(_replace_wiki, s)
    s = _MD_LINK_RE.sub(lambda m: m.group(1).strip() if not m.group(2).startswith("momoagent://") else "", s)
    s = _BACKTICK_PATH_RE.sub("", s)
    s = s.replace("**", "").replace("__", "")
    s = re.sub(r"`([^`]+)`", r"\1", s)
    s = re.sub(r"\s*·\s*$", "", s)
    s = re.sub(r"\s+", " ", s).strip(" ·—-：:")
    return s


def _parse_frontmatter(text: str) -> tuple[dict[str, str], str]:
    """Parse lightweight top-level YAML frontmatter key/value pairs without external deps."""
    raw = (text or "").lstrip("\ufeff \t\r\n")
    m = _FRONTMATTER_RE.match(raw)
    if not m:
        return {}, text or ""
    meta: dict[str, str] = {}
    for line in m.group(1).splitlines():
        s = line.strip()
        if not s or s.startswith("#") or ":" not in s:
            continue
        k, v = s.split(":", 1)
        key = k.strip().lower()
        val = v.strip().strip("\"'").strip()
        if key and val:
            meta[key] = val
    return meta, raw[m.end():]


_STATUS_H1_TAG_RE = re.compile(r"[（(\[【]([^）)\]】]{2,10})[）)\]】]")
_CJK_ASCII_GAP_RE = re.compile(r"(?<=[\u4e00-\u9fff])\s+(?=[A-Za-z0-9])|(?<=[A-Za-z0-9])\s+(?=[\u4e00-\u9fff])")

_STATUS_ARCHIVED_RE = re.compile(r"\b(?:archived|deprecated|cancelled|canceled)\b|已归档|已离职|历史状态|已放弃|已取消")
_STATUS_DONE_RE = re.compile(r"\b(?:done|completed|finished|closed)\b|已完成|已完结|已结束|已结案|已上线收尾|已收官")
_STATUS_WAITING_RE = re.compile(r"\b(?:waiting|blocked|paused|on[-_ ]hold)\b|等待中|待反馈|待确认|已暂停|已搁置|阻塞中")
_STATUS_ACTIVE_RE = re.compile(r"\b(?:active|in[-_ ]progress|ongoing)\b|进行中|推进中|活跃|跟进中")

_STATUS_LABELS_ZH: dict[str, str] = {
    "waiting": "等待中",
    "done": "已完成",
    "archived": "已归档",
}

_EVIDENCE_PRIORITY_BY_SIGNAL: dict[str, int] = {
    "live_events": 0,
    "live_todos": 0,
    "live_reminders": 1,
    "person_overlap": 2,
    "journal_co": 3,
    "brief_co": 3,
    "person_co_section": 4,
    "person_overlap_peer": 4,
    "behavioral_co": 5,
    "hierarchy": 6,
    "explicit_ref": 7,
}


def _normalize_match_text(text: str) -> str:
    """Lowercase and collapse whitespace between CJK and ASCII so 'AI 访谈平台' matches 'AI访谈平台'."""
    return _CJK_ASCII_GAP_RE.sub("", str(text or "").lower())


def _normalize_lifecycle_status(raw: str, *, strict_exact: bool = False) -> str | None:
    s = str(raw or "").strip().lower()
    if not s:
        return None
    if strict_exact:
        # Used for explicit frontmatter/status-line values where short words like "归档" / "结案" / "hold" are unambiguous.
        if s in ("归档", "离职", "历史", "取消", "废弃"):
            return "archived"
        if s in ("完成", "完结", "结束", "结案"):
            return "done"
        if s in ("hold", "等待", "暂停", "搁置", "阻塞"):
            return "waiting"
    if _STATUS_ARCHIVED_RE.search(s):
        return "archived"
    if _STATUS_DONE_RE.search(s):
        return "done"
    if _STATUS_WAITING_RE.search(s):
        return "waiting"
    if _STATUS_ACTIVE_RE.search(s):
        return "active"
    return None


def _extract_lifecycle_status(frontmatter: dict[str, str], body: str, h1: str) -> str:
    fm_status = _normalize_lifecycle_status(frontmatter.get("status", ""), strict_exact=True)
    if fm_status:
        return fm_status
    for ln in body.splitlines()[:14]:
        m = _STATUS_LINE_RE.match(ln.strip())
        if m:
            parsed = _normalize_lifecycle_status(m.group(1), strict_exact=True)
            if parsed:
                return parsed
    # On H1 headings, only parse explicit bracketed/parenthetical tags like `（已完成）` or `[已归档]`
    # so active titles like "订单归档系统" or "Stakeholder 沟通" are never misclassified.
    for m_tag in _STATUS_H1_TAG_RE.finditer(h1 or ""):
        h1_status = _normalize_lifecycle_status(m_tag.group(1), strict_exact=True)
        if h1_status in ("done", "archived", "waiting"):
            return h1_status
    return "active"


def _iter_incident_edges(edges: Any, node_id: str):
    """Yield `(other_id, edge)` for every edge touching `node_id`."""
    edge_iter = edges.values() if isinstance(edges, dict) else (edges or ())
    for e in edge_iter:
        if e["a"] == node_id:
            yield e["b"], e
        elif e["b"] == node_id:
            yield e["a"], e


def _match_entities_in_text(
    text: str,
    entity_terms: dict[str, list[str]],
    nodes: dict[str, dict[str, Any]],
) -> list[tuple[float, str]]:
    """Unified high-precision entity matcher shared by Signal F live ingestion and Worker 1-hop ego recall."""
    q_norm = _normalize_match_text(text)
    if len(q_norm) < 2:
        return []
    matched: list[tuple[float, str]] = []
    for nid, nd in nodes.items():
        kind = str(nd.get("kind") or "")
        terms = entity_terms.get(nid)
        if not terms:
            lbl = str(nd.get("label") or "").rstrip("…").strip()
            terms = [lbl] if len(lbl) >= 2 else []
        best_len = 0
        for term in terms:
            t_norm = _normalize_match_text(term)
            if not t_norm:
                continue
            hit = False
            if t_norm.isascii():
                min_ascii = 3 if kind == "person" else 4
                if len(t_norm) >= min_ascii:
                    hit = bool(re.search(rf"\b{re.escape(t_norm)}\b", q_norm))
            else:
                if len(t_norm) >= 2:
                    hit = t_norm in q_norm
            if hit and len(t_norm) > best_len:
                best_len = len(t_norm)
        if best_len > 0:
            raw_days = nd.get("days_since_active")
            days = int(raw_days) if raw_days is not None else 999
            rec_bonus = 2.0 if days <= 7 else (1.0 if days <= 30 else 0.0)
            st = str(nd.get("status") or "active")
            life_mult = 0.25 if st in ("done", "archived") else 1.0
            score = (min(6.0, float(best_len)) + rec_bonus) * life_mult
            matched.append((score, nid))
    matched.sort(key=lambda x: (-x[0], x[1]))
    return matched


def _smart_short_label(raw: str, max_units: float = 7.5, explicit_short: str = "") -> str:
    """Domain-agnostic short label compressor for mixed CJK/ASCII titles."""
    def _width(t: str) -> float:
        return sum(1.0 if ord(c) > 127 else 0.52 for c in t)

    if explicit_short and explicit_short.strip():
        cand = explicit_short.strip()
        if _width(cand) <= max_units + 0.5:
            return cand
        raw = cand

    s = re.sub(r"[（(][^）)]+[）)]", "", raw).strip() or raw.strip()
    for sep in (" · ", "｜", " | ", " — ", "：", ": "):
        if sep in s:
            head = s.split(sep, 1)[0].strip()
            if len(head) >= 2:
                s = head
                break

    # Generic leading year prefix removal when a meaningful title follows (e.g. "2026 春节返乡行程").
    year_stripped = re.sub(r"^20\d{2}\s*年?\s*", "", s).strip()
    if len(year_stripped) >= 4:
        s = year_stripped

    compact = s
    if _width(compact) > max_units:
        # Generic CJK/ASCII compound compression without hardcoding any vault-specific project names:
        # 1) "<Prefix><A>与<B><Platform/System Suffix>" (e.g. "AI访谈与用研平台" -> "AI 访谈平台")
        m_pair = re.match(
            r"^([A-Za-z0-9.+-]*)\s*([\u4e00-\u9fff]{2,4})(?:与|及|和)[\u4e00-\u9fff]{2}(平台|系统|引擎|工具|框架|中心|服务|工作台)$",
            compact,
        )
        if m_pair:
            prefix = (m_pair.group(1).strip() + " ") if m_pair.group(1).strip() else ""
            cand = f"{prefix}{m_pair.group(2)}{m_pair.group(3)}"
            if _width(cand) <= max_units:
                compact = cand
        # 2) "<Brand> 个人/专属 <Noun> 与 <Secondary...>" (e.g. "MoMo个人智能体与主动上下文" -> "MoMo 智能体")
        if _width(compact) > max_units:
            m_brand = re.match(
                r"^([A-Za-z0-9.+-]+)\s*(?:个人|专属|本地)?([\u4e00-\u9fff]{2,4})(?:与|及|和).+$",
                compact,
            )
            if m_brand:
                cand = f"{m_brand.group(1)} {m_brand.group(2)}"
                if _width(cand) <= max_units:
                    compact = cand

    if _width(compact) <= max_units:
        return compact

    tokens = re.findall(r"[A-Za-z0-9.+-]+|.", compact)
    out = ""
    used = 0.0
    for tok in tokens:
        tw = _width(tok)
        if used + tw > max_units - 0.8:
            # Avoid stubby 2-char truncations like "访谈…" or "Agent…" when the next ASCII word
            # still fits comfortably within a slight allowance or can be partially retained.
            if tok.isascii() and len(tok) > 1 and used < max_units * 0.55:
                if used + tw <= max_units + 0.6:
                    out += tok
                    used += tw
                else:
                    for ch in tok:
                        cw = _width(ch)
                        if used + cw > max_units - 0.8:
                            break
                        out += ch
                        used += cw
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


def _extract_explicit_link_rels(text: str, valid_paths: set[str]) -> dict[str, str]:
    """Extract concise explicit relation annotations written right after wikilinks, e.g. `[[path]]（外聘专家）`."""
    rels: dict[str, str] = {}
    for m in _EXPLICIT_REL_AFTER_LINK_RE.finditer(text or ""):
        target = m.group(1).strip().lstrip("/")
        if not target.endswith(".md"):
            target += ".md"
        if target not in valid_paths:
            continue
        tag = m.group(2).strip(" ·—-：:、,，")
        # Accept concise 2-6 CJK/mixed semantic relation labels; reject dates, URLs, or raw aliases.
        if not tag or len(tag) < 2 or len(tag) > 6:
            continue
        if re.search(r"20\d{2}|^\d{1,2}[/-]\d{1,2}$|https?://|录音|说话人|用户\d+|^[A-Za-z0-9_.-]+$", tag):
            continue
        if target not in rels:
            rels[target] = tag
    return rels


def _extract_person_meta(text: str, stem: str) -> dict[str, Any]:
    fm, body = _parse_frontmatter(text)
    lines = body.splitlines()
    h1 = next((ln.strip().lstrip("#").strip() for ln in lines if ln.strip().startswith("#")), stem)
    parts = re.split(r"\s*[·｜|]\s*", h1, maxsplit=1)
    name_part = parts[0].strip()
    role_tag = parts[1].strip() if len(parts) > 1 else ""
    status = _extract_lifecycle_status(fm, body, h1)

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
    short_label = fm.get("short_title") or (
        display_name.split()[0] if (len(display_name) > 6 and " " in display_name) else display_name
    )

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
        "status": status,
        "aliases": sorted(aliases),
        "summary": summary,
        "is_family": is_family,
        "sections": dict(sections),
    }


def _extract_non_person_meta(path: str, text: str) -> dict[str, Any]:
    fm, body = _parse_frontmatter(text)
    lines = body.splitlines()
    stem = Path(path).stem
    h1 = next((ln.strip().lstrip("#").strip() for ln in lines if ln.strip().startswith("#")), stem)
    parts = re.split(r"\s*[·：:|｜]\s*", h1, maxsplit=1)
    short_raw = parts[0].strip()
    subtitle = parts[1].strip() if len(parts) > 1 else ""
    short_clean = _smart_short_label(short_raw, max_units=7.5, explicit_short=fm.get("short_title", ""))
    status = _extract_lifecycle_status(fm, body, h1)

    summary = ""
    for ln in lines[1:]:
        s = ln.strip()
        if not s or s.startswith(("#", "|", "---", ">")) or _STATUS_LINE_RE.match(s):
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
        "status": status,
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
        if not path.parent.parent.is_dir():
            return
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        tmp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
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


def _stat_sqlite_with_wal(path: Path, *, bucket_seconds: int = 0) -> str | None:
    """Stat both main SQLite file and its `-wal` sibling so uncheckpointed WAL writes invalidate caches."""
    max_mtime_ns = 0
    total_size = 0
    found = False
    for candidate in (path, Path(f"{path}-wal")):
        try:
            st = candidate.stat()
        except OSError:
            continue
        found = True
        total_size += st.st_size
        if st.st_mtime_ns > max_mtime_ns:
            max_mtime_ns = st.st_mtime_ns
    if not found:
        return None
    if bucket_seconds > 0:
        return str(int((max_mtime_ns // 1_000_000_000) // bucket_seconds))
    return f"{total_size}:{max_mtime_ns}"


def _read_sqlite_watermark(
    con: sqlite3.Connection | None,
    tables: set[str],
    data_dir: Path,
    now_ts: float,
) -> str:
    parts: list[str] = []
    if con is not None:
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
        if "phone_source_snapshots" in tables:
            row = con.execute(
                "SELECT COUNT(*), COALESCE(MAX(synced_at), 0) FROM phone_source_snapshots WHERE kind IN ('calendar','reminders')"
            ).fetchone()
            parts.append(f"ps:{row[0]}:{int(row[1])}")
            if row[0] > 0:
                # Hourly bucket so elapsed 48h calendar events age out without waiting until midnight.
                parts.append(f"hr:{int(now_ts // 3600)}")
    td_stamp = _stat_sqlite_with_wal(data_dir / "runtime" / "interest_reading.sqlite")
    if td_stamp is not None:
        parts.append(f"td:{td_stamp}")
    cv_stamp = _stat_sqlite_with_wal(data_dir / "runtime" / "conversation.sqlite", bucket_seconds=300)
    if cv_stamp is not None:
        parts.append(f"cv:{cv_stamp}")
    return "|".join(parts) or "nosql"


def _load_open_todos_readonly(data_dir: Path, today: dt.date, now_ts: float) -> list[dict[str, Any]]:
    """Reuse situational_context's rollover-aware open todo loader with minimal-schema read-only fallback."""
    todo_db = data_dir / "runtime" / "interest_reading.sqlite"
    if not todo_db.is_file():
        return []
    try:
        from situational_context import _load_open_today_todos

        loaded = _load_open_today_todos(data_dir, now_ts, limit=30)
        if loaded:
            return [
                {
                    "day": str(item.get("day") or today.isoformat()),
                    "title": str(item.get("title") or "").strip(),
                    "text": f"{item.get('title') or ''} {item.get('detail') or ''}".strip(),
                    "due": str(item.get("due") or "").strip(),
                }
                for item in loaded
                if str(item.get("title") or "").strip()
            ]
    except (ImportError, sqlite3.Error, OSError, ValueError, TypeError) as exc:
        log.warning("memory_graph: situational today_todos loader fallback: %s", exc)

    # Lightweight fallback for minimal/legacy `today_todos` schemas (aligns with `day <= today` rollover).
    try:
        with closing(sqlite3.connect(f"{todo_db.resolve().as_uri()}?mode=ro", uri=True, timeout=1.0)) as tcon:
            tcon.row_factory = sqlite3.Row
            if not tcon.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='today_todos'").fetchone():
                return []
            rows = tcon.execute(
                """
                SELECT day, title, detail, due
                FROM today_todos
                WHERE completed = 0 AND dismissed = 0 AND day <= ?
                ORDER BY day DESC, sort_order ASC
                LIMIT 30
                """,
                (today.isoformat(),),
            ).fetchall()
            return [
                {
                    "day": str(r["day"] or today.isoformat()),
                    "title": str(r["title"] or "").strip(),
                    "text": f"{r['title'] or ''} {r['detail'] or ''}".strip(),
                    "due": str(r["due"] or "").strip(),
                }
                for r in rows
                if str(r["title"] or "").strip()
            ]
    except (sqlite3.Error, OSError) as exc:
        log.warning("memory_graph: failed reading today_todos: %s", exc)
        return []


def _extract_live_signals(
    data_dir: Path,
    today: dt.date,
    now_ts: float,
    con: sqlite3.Connection | None,
    tables: set[str],
) -> dict[str, list[dict[str, Any]]]:
    """Read-only extraction of real-time open todos, upcoming 48h calendar/reminders, and 24h chat topics."""
    out: dict[str, list[dict[str, Any]]] = {
        "todos": _load_open_todos_readonly(data_dir, today, now_ts),
        "events": [],
        "reminders": [],
        "chats": [],
    }

    # 2. Upcoming 48h Calendar Events & Open Reminders (context.sqlite -> phone_source_snapshots)
    # Wire contract matches `phone_sources.py` FIELDS (`id, title, source_name, start, end, all_day`)
    # and `situational_context.py` (reminder due timestamp lives in `start`).
    if con is not None and "phone_source_snapshots" in tables:
        try:
            rows = con.execute(
                """
                SELECT kind, payload
                FROM phone_source_snapshots
                WHERE kind IN ('calendar', 'reminders')
                ORDER BY synced_at DESC
                """
            ).fetchall()
            cal_seen = False
            rem_seen = False
            horizon_48h = now_ts + 48 * 3600.0
            horizon_rem = now_ts + 72 * 3600.0
            for row in rows:
                kind = str(row["kind"] or "")
                try:
                    doc = json.loads(row["payload"] or "{}")
                except (json.JSONDecodeError, TypeError, ValueError) as exc:
                    log.warning("memory_graph: malformed phone_source_snapshots(%s): %s", kind, exc)
                    continue
                if doc.get("state") != "enabled":
                    continue
                tz_name = str(doc.get("timezone") or "").strip()
                tz: dt.tzinfo | None = None
                if tz_name:
                    try:
                        tz = ZoneInfo(tz_name)
                    except ZoneInfoNotFoundError:
                        tz = None
                records = doc.get("records") or []
                if kind == "calendar" and not cal_seen:
                    cal_seen = True
                    cal_matches: list[tuple[float, dict[str, Any]]] = []
                    for ev in records:
                        try:
                            s_ts = float(ev["start"])
                            e_ts = float(ev.get("end", s_ts))
                        except (KeyError, TypeError, ValueError):
                            continue
                        if e_ts >= now_ts - 3600.0 and s_ts <= horizon_48h:
                            title = str(ev.get("title") or "").strip()
                            if title:
                                dt_start = dt.datetime.fromtimestamp(s_ts, tz=tz)
                                start_lbl = (
                                    dt_start.strftime("%m/%d 全天")
                                    if ev.get("all_day")
                                    else dt_start.strftime("%m/%d %H:%M")
                                )
                                cal_matches.append((
                                    s_ts,
                                    {
                                        "title": title,
                                        "text": title,
                                        "start_label": start_lbl,
                                    },
                                ))
                    cal_matches.sort(key=lambda x: x[0])
                    out["events"] = [item for _, item in cal_matches[:20]]
                elif kind == "reminders" and not rem_seen:
                    rem_seen = True
                    rem_candidates: list[tuple[int, float, str, dict[str, Any]]] = []
                    for rem in records:
                        raw_start = rem.get("start")
                        due_ts: float | None = None
                        if isinstance(raw_start, (int, float)):
                            due_ts = float(raw_start)
                            if due_ts > horizon_rem:
                                continue
                        title = str(rem.get("title") or "").strip()
                        if not title:
                            continue
                        bucket = 0 if due_ts is not None else 1
                        sort_ts = due_ts if due_ts is not None else float("inf")
                        rem_candidates.append((bucket, sort_ts, str(rem.get("id") or ""), {"title": title, "text": title}))
                    rem_candidates.sort(key=lambda x: (x[0], x[1], x[2]))
                    out["reminders"] = [item for _, _, _, item in rem_candidates[:25]]
        except (sqlite3.Error, ValueError, TypeError) as exc:
            log.warning("memory_graph: failed reading phone_source_snapshots: %s", exc)

    # 3. Recent 24h User Chat Messages (runtime/conversation.sqlite)
    # Bounded PK reverse scan (`ORDER BY seq DESC LIMIT 200`) avoids full-table scans on large conversation histories.
    conv_db = data_dir / "runtime" / "conversation.sqlite"
    if conv_db.is_file():
        try:
            with closing(sqlite3.connect(f"{conv_db.resolve().as_uri()}?mode=ro", uri=True, timeout=1.0)) as ccon:
                ccon.row_factory = sqlite3.Row
                if ccon.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='messages'").fetchone():
                    cutoff_24h = now_ts - 24 * 3600.0
                    for r in ccon.execute(
                        "SELECT role, content, created_at FROM messages ORDER BY seq DESC LIMIT 200"
                    ):
                        created = r["created_at"]
                        if isinstance(created, (int, float)) and created < cutoff_24h:
                            break
                        if str(r["role"] or "") != "user":
                            continue
                        content = str(r["content"] or "").strip()
                        if len(content) >= 6:
                            out["chats"].append({
                                "title": _trim_summary_clause(content.splitlines()[0], 60),
                                "text": content[:400],
                            })
                            if len(out["chats"]) >= 30:
                                break
        except (sqlite3.Error, OSError) as exc:
            log.warning("memory_graph: failed reading conversation.sqlite: %s", exc)

    return out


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
    md_wm: str,
    input_signature: str,
    today: dt.date,
    now_ts: float,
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
        if rel in INDEX_OR_EXCLUDED_PATHS or rel.startswith(("journal/", "archive/", "projects/meeting-briefs/")):
            continue
        top = rel.split("/")[0] if "/" in rel else ""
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
            meta = _extract_non_person_meta(rel, txt)
            kind = "matter"

        inline_date = _extract_latest_inline_date(txt, today)
        mtime_date = dt.date.fromtimestamp(mt).isoformat()
        parts = Path(rel).parts
        parent_node = (
            f"{parts[0]}/{parts[1]}.md"
            if (len(parts) >= 3 and kind != "person")
            else None
        )
        nodes[rel] = {
            "id": rel,
            "memory_id": _page_id(rel),
            "kind": kind,
            "parent_node": parent_node if (parent_node in valid_paths and parent_node != rel) else None,
            "label": meta["short_label"],
            "full_title": meta["full_title"],
            "display_name": meta["display_name"],
            "mono": meta.get("mono"),
            "role_tag": meta["role_tag"],
            "status": meta.get("status", "active"),
            "summary": meta["summary"],
            "is_family": meta.get("is_family", False),
            "aliases": meta.get("aliases", []),
            "last_evidence_date": inline_date or mtime_date,
            "direct_7d": 0.0,
            "direct_30d": 0.0,
            "direct_all": 0.0,
            "live": {"todos": 0, "events": 0, "reminders": 0, "chats": 0},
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
                "best_ev_key": None,
                "best_ev": None,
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
        if ev_snippet:
            ev_pri = _EVIDENCE_PRIORITY_BY_SIGNAL.get(signal, 8)
            inv_date = _invert_iso_date(ev_date) if ev_date else "9999-99-99"
            cand_key = (ev_pri, inv_date)
            if e["best_ev_key"] is None or cand_key < e["best_ev_key"]:
                e["best_ev_key"] = cand_key
                e["best_ev"] = ev_snippet
        if signal in ("journal_co", "brief_co"):
            e["co_count"] += 1

    # Signal A: Directory parent-child inside multi-level thread folders
    for nid, nd in nodes.items():
        parent = nd["parent_node"]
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
                rel_hint="子线项目" if nd["kind"] == "project" else "细分脉络",
                rel_priority=3,
                ev_date=nd["last_evidence_date"],
                ev_snippet=f"「{nd['label']}」隶属于「{nodes[parent]['label']}」主线",
            )

    # Signal B: Structured `people/*.md` sections (`## 当前交集` & `## 常一起出现`)
    node_ids_set = set(nodes.keys())
    path_labels = {nid: nd["label"] for nid, nd in nodes.items()}
    for pid, nd in nodes.items():
        if nd["kind"] != "person":
            continue
        secs = nd["_sections"]
        for ln in secs.get("当前交集", []):
            refs = _extract_path_refs(ln, node_ids_set)
            if not refs:
                continue
            explicit_rels = _extract_explicit_link_rels(ln, node_ids_set)
            cleaned = _clean_markdown_inline(ln, path_labels=path_labels)
            d_inline = _extract_latest_inline_date(ln, today) or nd["last_evidence_date"]
            age = _parse_date_to_days(d_inline, today)
            w7 = 4.6 if (age is not None and age <= 7) else 2.2
            w30 = 4.6 if (age is not None and age <= 30) else 2.5
            for target in refs:
                if target == pid:
                    continue
                tnd = nodes[target]
                target_kind = tnd["kind"]
                explicit_tag = explicit_rels.get(target)
                if target_kind == "person":
                    rel_lbl = (
                        explicit_tag
                        or _infer_rel_label(cleaned, "")
                        or ("家庭日常" if (nd["is_family"] and tnd["is_family"]) else _infer_rel_label(tnd["role_tag"], "项目协同"))
                    )
                    add_edge(
                        pid,
                        target,
                        w_all=2.4,
                        w_30d=2.2,
                        w_7d=1.8 if (age is not None and age <= 7) else 0.8,
                        signal="person_overlap_peer",
                        rel_hint=rel_lbl,
                        rel_priority=0 if explicit_tag else 3,
                        ev_date=d_inline,
                        ev_snippet=_trim_summary_clause(cleaned, 90),
                    )
                else:
                    # Strong identity/family role cues (e.g. 外聘专家 / 家庭同住) take precedence over topic words,
                    # otherwise prefer the specific bullet clause so generic role_tags don't flatten every project.
                    default_lbl = "家庭同住" if (target_kind == "life" and nd["is_family"]) else (
                        "日常相关" if target_kind == "life" else "当前交集"
                    )
                    strong_role = ""
                    if any(k in nd["role_tag"] for k in ("外聘", "妻子", "丈夫", "配偶", "伴侣")):
                        strong_role = _infer_rel_label(nd["role_tag"], "")
                    rel_lbl = (
                        explicit_tag
                        or strong_role
                        or _infer_rel_label(cleaned, "")
                        or _infer_rel_label(nd["role_tag"], "")
                        or _infer_rel_label(tnd["role_tag"], default_lbl)
                    )
                    add_edge(
                        pid,
                        target,
                        w_all=5.0,
                        w_30d=w30,
                        w_7d=w7,
                        signal="person_overlap",
                        rel_hint=rel_lbl,
                        rel_priority=0 if explicit_tag else 1,
                        ev_date=d_inline,
                        ev_snippet=_trim_summary_clause(cleaned, 90),
                    )

        co_text = "\n".join(secs.get("常一起出现", []))
        if co_text.strip():
            for clause in re.split(r"[。；;\n，,]+", co_text):
                refs = [r for r in _extract_path_refs(clause, node_ids_set) if r != pid]
                if not refs:
                    continue
                explicit_rels = _extract_explicit_link_rels(clause, node_ids_set)
                cleaned = _clean_markdown_inline(clause, path_labels=path_labels)
                for target in refs:
                    tnd = nodes[target]
                    tk = tnd["kind"]
                    explicit_tag = explicit_rels.get(target)
                    fallback = "日常相关" if tk == "life" else (
                        "家庭日常" if (nd["is_family"] and tnd.get("is_family")) else "常一起协作"
                    )
                    rel_lbl = (
                        explicit_tag
                        or _infer_rel_label(cleaned, "")
                        or _infer_rel_label(tnd["role_tag"], fallback)
                    )
                    add_edge(
                        pid,
                        target,
                        w_all=3.0,
                        w_30d=2.6,
                        w_7d=2.0,
                        signal="person_co_section",
                        rel_hint=rel_lbl,
                        rel_priority=0 if explicit_tag else 2,
                        ev_date=nd["last_evidence_date"],
                        ev_snippet=_trim_summary_clause(cleaned, 90),
                    )

    # Signal C: Explicit body cross-references across entity notes
    for nid, nd in nodes.items():
        _, txt, _ = all_md[nid]
        refs = _extract_path_refs(txt, node_ids_set)
        explicit_rels = _extract_explicit_link_rels(txt, node_ids_set)
        age = _parse_date_to_days(nd["last_evidence_date"], today)
        w7 = 2.0 if (age is not None and age <= 7) else 0.5
        w30 = 2.2 if (age is not None and age <= 30) else 0.8
        for target in refs:
            if target == nid:
                continue
            tnd = nodes[target]
            explicit_tag = explicit_rels.get(target)
            k_pair = {nd["kind"], tnd["kind"]}
            if "life" in k_pair:
                fallback = "日常相关"
                cue_src = (nd["role_tag"] if nd["kind"] == "person" else tnd["role_tag"])
            elif k_pair == {"project", "topic"}:
                fallback = "深度关联"
                cue_src = nd["role_tag"] + " " + tnd["role_tag"]
            elif "person" in k_pair:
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
                rel_hint=explicit_tag or _infer_rel_label(cue_src, fallback),
                rel_priority=0 if explicit_tag else 4,
                ev_date=nd["last_evidence_date"],
                ev_snippet=f"「{nd['label']}」笔记关联了「{tnd['label']}」",
            )

    # Signal D: Dated journal & meeting-brief bullet-level hyperedges
    person_alias_pairs: list[tuple[str, str]] = []
    for pid, nd in nodes.items():
        if nd["kind"] == "person":
            for al in nd["aliases"]:
                if len(al) >= 2 and not _ANON_FEISHU_ID_RE.match(al):
                    person_alias_pairs.append((al, pid))
    person_alias_pairs.sort(key=lambda x: -len(x[0]))

    # High-precision unambiguous title hints for life & custom matter notes (>= 3 chars)
    safe_life_hints: list[tuple[str, str]] = [
        (nd["display_name"].lower(), lid)
        for lid, nd in nodes.items()
        if nd["kind"] in ("life", "matter")
        and len(nd["display_name"]) >= 3
        and nd["display_name"] not in _GENERIC_ENTITY_STOPWORDS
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

    dated_docs.sort(key=lambda item: item[1], reverse=True)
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
                    headline = _clean_markdown_inline(m_bold.group(1), path_labels=path_labels)
                    body_tail = _clean_markdown_inline(m_bold.group(2), path_labels=path_labels)
                    raw_bullet = f"{headline}：{body_tail}" if body_tail else headline
                    bullet_summary = _trim_summary_clause(raw_bullet, 72)
                else:
                    bullet_summary = _trim_summary_clause(_clean_markdown_inline(raw_first, path_labels=path_labels), 72)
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
                        nd["recent_bullets"].append((date_str, 0, bullet_summary))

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
        ev_snip = (
            f"近7天同场录音共现 {w7_raw} 次"
            if ("voice" in kinds and w7_raw > 0)
            else ("近30天同场录音共现" if "voice" in kinds else f"近30天飞书小群共现 {w} 次")
        )
        add_edge(
            pa,
            pb,
            w_all=min(3.0, 0.55 * w),
            w_30d=min(3.0, 0.55 * w),
            w_7d=min(3.0, 0.75 * w7_raw),
            signal="behavioral_co",
            rel_hint=lbl,
            rel_priority=5,
            ev_snippet=ev_snip,
        )

    # Build unified entity match index (explicit aliases & titles only — no auto 2-char given-name substring guesses)
    entity_match_terms: dict[str, list[str]] = {}
    for nid, nd in nodes.items():
        terms: list[str] = []
        if nd["kind"] == "person":
            for al in nd["aliases"]:
                a = str(al or "").strip()
                min_len = 3 if a.isascii() else 2
                if len(a) >= min_len and not _ANON_FEISHU_ID_RE.match(a) and a not in terms:
                    terms.append(a)
        else:
            label_cand = "" if nd["label"].endswith("…") else nd["label"]
            for cand in (label_cand, nd["display_name"]):
                c = re.sub(r"[（(][^）)]+[）)]", "", str(cand or "")).strip()
                min_len = 4 if c.isascii() else 2
                if len(c) >= min_len and c not in _GENERIC_ENTITY_STOPWORDS and c not in terms:
                    terms.append(c)
            clean_dn = re.sub(r"[（(][^）)]+[）)]", "", str(nd["display_name"] or "")).strip()
            head_tok = re.split(r"[·：:|｜、,，/]", clean_dn, maxsplit=1)[0].strip()
            min_head = 4 if head_tok.isascii() else 2
            if len(head_tok) >= min_head and head_tok not in _GENERIC_ENTITY_STOPWORDS and head_tok not in terms:
                terms.append(head_tok)
        if terms:
            entity_match_terms[nid] = terms

    # Signal F: Real-time "Now + Next 48h" live signals (open today todos, 48h calendar/reminders, 24h user chats)
    live_sig = _extract_live_signals(data_dir, today, now_ts, con, tables)
    today_iso = today.isoformat()

    live_bullets_added: Counter[str] = Counter()

    def _apply_live_items(
        items: list[dict[str, Any]],
        *,
        live_key: str,
        boost_7d: float,
        boost_cap: float,
        rel_default: str,
        prefix_fn,
        touch_date: bool,
    ) -> None:
        per_node_boost: Counter[str] = Counter()
        for item in items:
            ents = {eid for _, eid in _match_entities_in_text(item["text"], entity_match_terms, nodes)}
            if not ents:
                continue
            snippet = prefix_fn(item)
            for eid in ents:
                nd = nodes[eid]
                nd["live"][live_key] += 1
                if per_node_boost[eid] < boost_cap:
                    delta = min(boost_7d, boost_cap - per_node_boost[eid])
                    nd["direct_7d"] += delta
                    nd["direct_30d"] += delta
                    nd["direct_all"] += delta * 0.5
                    per_node_boost[eid] += delta
                if touch_date and today_iso > nd["last_evidence_date"]:
                    nd["last_evidence_date"] = today_iso
                if live_key in ("todos", "events") and live_bullets_added[eid] < 2:
                    nd["recent_bullets"].append((today_iso, 1, snippet))
                    live_bullets_added[eid] += 1
            ent_list = sorted(ents)
            if 2 <= len(ent_list) <= 5 and live_key in ("todos", "events", "reminders"):
                for i in range(len(ent_list)):
                    for j in range(i + 1, len(ent_list)):
                        add_edge(
                            ent_list[i],
                            ent_list[j],
                            w_all=1.2,
                            w_30d=1.6,
                            w_7d=2.2,
                            signal=f"live_{live_key}",
                            rel_hint=_infer_rel_label(item["text"], rel_default),
                            rel_priority=3,
                            ev_date=today_iso,
                            ev_snippet=snippet,
                        )

    _apply_live_items(
        live_sig["todos"],
        live_key="todos",
        boost_7d=2.6,
        boost_cap=6.0,
        rel_default="今日待办",
        prefix_fn=lambda it: f"[今日待办] {_trim_summary_clause(it['title'], 60)}",
        touch_date=True,
    )
    _apply_live_items(
        live_sig["events"],
        live_key="events",
        boost_7d=3.0,
        boost_cap=6.5,
        rel_default="近期日程",
        prefix_fn=lambda it: f"[日程 {it.get('start_label', '')}] {_trim_summary_clause(it['title'], 56)}".strip(),
        touch_date=True,
    )
    _apply_live_items(
        live_sig["reminders"],
        live_key="reminders",
        boost_7d=1.8,
        boost_cap=4.0,
        rel_default="待办提醒",
        prefix_fn=lambda it: f"[提醒] {_trim_summary_clause(it['title'], 60)}",
        touch_date=False,
    )
    _apply_live_items(
        live_sig["chats"],
        live_key="chats",
        boost_7d=1.4,
        boost_cap=3.5,
        rel_default="近期对话",
        prefix_fn=lambda it: f"[对话] {_trim_summary_clause(it['title'], 60)}",
        touch_date=False,
    )

    # Roll up recent activity from child thread files into parent thread
    for nid, nd in nodes.items():
        parent = nd["parent_node"]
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
        nd["recent_bullets"].sort(key=lambda x: (x[0], x[1]), reverse=True)
        seen_b: set[str] = set()
        uniq_b: list[tuple[str, str]] = []
        for d_s, _, t_s in nd["recent_bullets"]:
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
        for other, e in _iter_incident_edges(edges, center_id):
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

    def _lifecycle_factor(nd: dict[str, Any], window: str) -> float:
        if window == "all":
            return 1.0
        st = nd.get("status", "active")
        if st in ("done", "archived"):
            return 0.28
        if st == "waiting":
            return 0.95
        return 1.0

    def rank_hubs(scope: str, window: str, limit: int = 7) -> list[str]:
        s_key = f"score_{window}"
        if scope == "threads":
            cands: list[tuple[float, str]] = []
            for nid, nd in nodes.items():
                if nd["kind"] == "person":
                    continue
                if window == "7d" and nd["days_since_active"] > 10:
                    continue
                if window == "30d" and nd["days_since_active"] > 35:
                    continue
                nbs = build_orbit(nid, window, limit=6)
                min_nb = 1 if nd["parent_node"] is None else 2
                if len(nbs) < min_nb:
                    continue
                # Rank all non-person threads (projects, life, topics, custom matters) fairly by salience;
                # only give a modest preference to top-level threads over nested sub-notes.
                bonus = 1.15 if nd["parent_node"] is None else 1.0
                cands.append((nd[s_key] * bonus * _lifecycle_factor(nd, window), nid))
            cands.sort(key=lambda x: (-x[0], x[1]))
            selected: list[str] = []
            per_parent: Counter[str] = Counter()
            for _, nid in cands:
                if len(selected) >= limit:
                    break
                parent = nodes[nid]["parent_node"]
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
            cands.append((nd[s_key] * _lifecycle_factor(nd, window), nid))
        cands.sort(key=lambda x: (-x[0], x[1]))
        chosen = [nid for _, nid in cands[:limit]]
        family_cands = [nid for _, nid in cands if nodes[nid].get("is_family") and nid not in chosen]
        if family_cands and len(chosen) >= 2:
            chosen = chosen[: limit - 1] + [family_cands[0]]
        return chosen

    hubs = {
        "threads": {w: rank_hubs("threads", w, 7) for w in ("7d", "30d", "all")},
        "people": {w: rank_hubs("people", w, 7) for w in ("7d", "30d", "all")},
    }
    # Graceful fallback: if a narrower window has zero hubs, fall back to wider window's hubs.
    for scope in ("threads", "people"):
        if not hubs[scope]["30d"]:
            hubs[scope]["30d"] = hubs[scope]["all"][:5]
        if not hubs[scope]["7d"]:
            hubs[scope]["7d"] = hubs[scope]["30d"][:5]

    def _format_live_cue(nd: dict[str, Any]) -> list[str]:
        lv = nd.get("live") or {}
        parts: list[str] = []
        if lv.get("events"):
            parts.append(f"48h日程 {lv['events']} 场")
        if lv.get("todos"):
            parts.append(f"今日待办 {lv['todos']} 项")
        if lv.get("reminders") and len(parts) < 2:
            parts.append(f"提醒 {lv['reminders']} 项")
        return parts

    # Compact Active-Focus block for Master / Morning Briefing injection
    focus_lines = [f"## 近期关注脉络（近 7 天，截至 {today.isoformat()}）"]
    thread_hubs_7 = hubs["threads"]["7d"][:5]
    if thread_hubs_7:
        focus_lines.append("### 活跃主线")
        for pid in thread_hubs_7:
            nd = nodes[pid]
            nbs = build_orbit(pid, "7d", limit=4)
            peeps = [x["label"] for x in nbs if x["kind"] == "person"][:3]
            subs = [x["label"] for x in nbs if x["kind"] != "person"][:2]
            latest = nd["recent_bullets"][0][1] if nd["recent_bullets"] else nd["summary"][:52]
            live_parts = _format_live_cue(nd)
            meta_bits = [f"`{pid}`", nd["last_evidence_date"]]
            st_lbl = _STATUS_LABELS_ZH.get(str(nd.get("status") or ""))
            if st_lbl:
                meta_bits.append(st_lbl)
            if live_parts:
                meta_bits.append("/".join(live_parts))
            seg = [f"- **{nd['label']}**（{'，'.join(meta_bits)}）：{latest}"]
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
            threads_lbl = [x["label"] for x in nbs if x["kind"] != "person"][:2]
            b = nd["behavioral"]
            sig_parts = list(_format_live_cue(nd))
            if b.get("dm_msgs_7d"):
                sig_parts.append(f"私聊{b['dm_msgs_7d']}条")
            if b.get("voice_spans_7d"):
                sig_parts.append(f"录音{b['voice_spans_7d']}段")
            if b.get("grp_msgs_7d"):
                sig_parts.append(f"群聊{b['grp_msgs_7d']}条")
            sig_str = f"（{'/'.join(sig_parts)}）" if sig_parts else ""
            thread_str = f" · 交集：{'/'.join(threads_lbl)}" if threads_lbl else ""
            focus_lines.append(f"- **{nd['display_name']}**（{nd['role_tag'] or '联系人'}）{sig_str}{thread_str} [`{pid}`]")

    active_focus_prompt = "\n".join(focus_lines) if (thread_hubs_7 or peep_hubs_7) else ""

    # Wire-compact nodes & edges for iOS client
    wire_nodes: dict[str, dict[str, Any]] = {}
    for nid, nd in nodes.items():
        days = nd["days_since_active"]
        b = nd["behavioral"]
        act_parts = list(_format_live_cue(nd))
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
        node_obj: dict[str, Any] = {
            "id": nid,
            "memory_id": nd["memory_id"],
            "kind": nd["kind"],
            "label": nd["label"],
            "full_title": nd["full_title"],
            "mono": nd.get("mono"),
            "tone": _pick_tone(nid, nd["kind"], days),
            "days_since_active": days,
            "date_label": _format_date_label(nd["last_evidence_date"], days),
            "activity_hint": " · ".join(act_parts[:4]),
            "summary": _trim_summary_clause(summary, 140),
        }
        if nd.get("status") and nd["status"] != "active":
            node_obj["status"] = nd["status"]
        wire_nodes[nid] = node_obj

    wire_edges: list[dict[str, Any]] = []
    for e in edges.values():
        if e["w_all"] <= 0.1:
            continue
        edge_obj: dict[str, Any] = {
            "a": e["a"],
            "b": e["b"],
            "rel": e["rel"] or "关联",
            "w_7d": round(e["w_7d"], 2),
            "w_30d": round(e["w_30d"], 2),
            "w_all": round(e["w_all"], 2),
        }
        if e.get("best_ev"):
            edge_obj["evidence"] = _trim_summary_clause(str(e["best_ev"]), 90)
        if e.get("last_date"):
            ed_days = _parse_date_to_days(e["last_date"], today)
            if ed_days is not None:
                edge_obj["last_date"] = _format_date_label(e["last_date"], ed_days)
        wire_edges.append(edge_obj)

    wire_edges.sort(key=lambda e: (e["a"], e["b"]))
    stats = {
        "entity_nodes": len(wire_nodes),
        "total_edges": len(wire_edges),
        "active_edges_7d": sum(1 for e in wire_edges if e["w_7d"] >= 0.8),
    }
    wire_digest_payload = {
        "version": GRAPH_SCHEMA_VERSION,
        "generated_at": today.isoformat(),
        "hubs": hubs,
        "nodes": wire_nodes,
        "edges": wire_edges,
        "stats": stats,
    }
    content_hash = hashlib.sha256(
        json.dumps(wire_digest_payload, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    ).hexdigest()[:20]
    watermark = f"v{GRAPH_SCHEMA_VERSION}:{today.isoformat()}:{content_hash}"

    return {
        "version": GRAPH_SCHEMA_VERSION,
        "generated_at": today.isoformat(),
        "watermark": watermark,
        "hubs": hubs,
        "nodes": wire_nodes,
        "edges": wire_edges,
        "active_focus_prompt": active_focus_prompt,
        "_entity_terms": entity_match_terms,
        "_meta": {
            "schema_version": GRAPH_SCHEMA_VERSION,
            "built_at": round(now_ts, 3),
            "built_day": today.isoformat(),
            "md_watermark": md_wm,
            "input_signature": input_signature,
        },
        "stats": stats,
    }


def _get_build_lock(cache_key: str) -> threading.Lock:
    with _MEM_CACHE_LOCK:
        lock = _BUILD_LOCKS.get(cache_key)
        if lock is None:
            lock = threading.Lock()
            _BUILD_LOCKS[cache_key] = lock
        return lock


def _stat_disk_cache(path: Path) -> tuple[int, int, int] | None:
    try:
        st = path.stat()
        return (st.st_ino, st.st_mtime_ns, st.st_size)
    except OSError:
        return None


def _is_valid_materialized_snapshot(obj: Any) -> bool:
    return (
        isinstance(obj, dict)
        and obj.get("version") == GRAPH_SCHEMA_VERSION
        and isinstance(obj.get("watermark"), str)
        and bool(obj.get("watermark"))
        and isinstance(obj.get("nodes"), dict)
        and isinstance(obj.get("hubs"), dict)
        and "threads" in obj["hubs"]
        and "people" in obj["hubs"]
    )


def _load_materialized_snapshot(base: Path) -> dict[str, Any] | None:
    """O(1) multi-process-coherent read of the materialized graph snapshot (no SQLite, no rebuild)."""
    cache_key = str(base.resolve())
    disk_cache_path = base / "runtime" / "memory-graph-cache.json"
    disk_sig = _stat_disk_cache(disk_cache_path)

    with _MEM_CACHE_LOCK:
        entry = _MEM_GRAPH_CACHE.get(cache_key)
        if entry is not None:
            snap = entry.get("snapshot")
            if _is_valid_materialized_snapshot(snap) and entry.get("disk_sig") == disk_sig:
                return snap

    if disk_sig is None:
        return None

    try:
        loaded = json.loads(disk_cache_path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError, ValueError) as exc:
        log.warning("memory_graph: ignoring unreadable disk cache: %s", exc)
        return None

    if not _is_valid_materialized_snapshot(loaded):
        return None

    meta = loaded.get("_meta") if isinstance(loaded.get("_meta"), dict) else {}
    with _MEM_CACHE_LOCK:
        _MEM_GRAPH_CACHE[cache_key] = {
            "snapshot": loaded,
            "disk_sig": disk_sig,
            "fast_key": None,
            "input_signature": str(meta.get("input_signature") or ""),
        }
    return loaded


def _is_materialized_stale(
    snapshot: dict[str, Any],
    *,
    today: dt.date,
    now_ts: float,
    md_wm: str,
    ttl_seconds: float = GRAPH_BACKGROUND_TTL_SECONDS,
) -> bool:
    meta = snapshot.get("_meta") if isinstance(snapshot.get("_meta"), dict) else {}
    if meta.get("schema_version") != GRAPH_SCHEMA_VERSION:
        return True
    if meta.get("built_day") != today.isoformat():
        return True
    if meta.get("md_watermark") != md_wm:
        return True
    try:
        built_at = float(meta.get("built_at") or 0.0)
    except (TypeError, ValueError):
        return True
    if built_at <= 0.0 or (now_ts - built_at) >= ttl_seconds:
        return True
    return False


def _spawn_background_refresh(base: Path) -> None:
    """Coalesced daemon-thread background refresh for out-of-server readers (gateway/triage/search)."""
    cache_key = str(base.resolve())
    with _MEM_CACHE_LOCK:
        if cache_key in _BG_REFRESH_IN_FLIGHT:
            return
        _BG_REFRESH_IN_FLIGHT.add(cache_key)

    def _run() -> None:
        try:
            if base.is_dir():
                refresh_memory_graph(base)
        except Exception as exc:
            log.warning("memory_graph: background refresh failed: %s", exc)
        finally:
            with _MEM_CACHE_LOCK:
                _BG_REFRESH_IN_FLIGHT.discard(cache_key)

    threading.Thread(target=_run, daemon=True, name="momo-graph-bg-refresh").start()


def peek_memory_graph_watermark(data_dir: str | Path) -> str | None:
    """Return the materialized graph's content watermark in O(1) without building or opening SQLite."""
    snap = _load_materialized_snapshot(Path(data_dir))
    return str(snap["watermark"]) if snap else None


def refresh_memory_graph(
    data_dir: str | Path,
    *,
    store: Any = None,
    now: float | None = None,
    force: bool = False,
) -> tuple[dict[str, Any], bool]:
    """Single-flight materializer: rebuilds and atomically persists `runtime/memory-graph-cache.json`
    only when inputs changed (or `force=True`). Returns `(snapshot, content_watermark_changed)`.
    """
    base = Path(data_dir)
    cache_key = str(base.resolve())
    disk_cache_path = base / "runtime" / "memory-graph-cache.json"
    build_lock = _get_build_lock(cache_key)

    with build_lock:
        now_ts = time.time() if now is None else float(now)
        today = dt.date.fromtimestamp(now_ts)
        mem_dir = memory_home(base) / "memories"
        md_wm, entries = _compute_vault_watermark(mem_dir)
        db_path = base / "context" / "context.sqlite"
        ctx_stat = _stat_sqlite_with_wal(db_path)
        td_stat = _stat_sqlite_with_wal(base / "runtime" / "interest_reading.sqlite")
        cv_stat = _stat_sqlite_with_wal(base / "runtime" / "conversation.sqlite", bucket_seconds=300)
        fast_key: tuple[Any, ...] = (today.isoformat(), md_wm, ctx_stat, td_stat, cv_stat, int(now_ts // 3600))

        existing = _load_materialized_snapshot(base)
        prev_watermark = existing.get("watermark") if existing else None

        # Fast warm-hit path: avoid reopening SQLite when neither vault nor DB/WAL changed.
        if not force and existing is not None and (store is None or ctx_stat is not None):
            with _MEM_CACHE_LOCK:
                entry = _MEM_GRAPH_CACHE.get(cache_key)
                if entry is not None and entry.get("fast_key") == fast_key:
                    return existing, False

        con: sqlite3.Connection | None = None
        owns_con = False
        tables: set[str] = set()
        try:
            if store is not None and getattr(store, "db", None) is not None:
                con = store.db
            else:
                if db_path.is_file():
                    con = sqlite3.connect(f"{db_path.resolve().as_uri()}?mode=ro", uri=True)
                    con.row_factory = sqlite3.Row
                    owns_con = True
            if con is not None:
                tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            sql_wm = _read_sqlite_watermark(con, tables, data_dir=base, now_ts=now_ts)
            input_signature = f"v{GRAPH_SCHEMA_VERSION}:{today.isoformat()}:{md_wm}:{sql_wm}"

            if not force and existing is not None:
                meta = existing.get("_meta") if isinstance(existing.get("_meta"), dict) else {}
                if meta.get("input_signature") == input_signature:
                    updated_meta = dict(meta)
                    updated_meta["built_at"] = round(now_ts, 3)
                    updated_meta["built_day"] = today.isoformat()
                    updated_meta["md_watermark"] = md_wm
                    existing["_meta"] = updated_meta
                    with _MEM_CACHE_LOCK:
                        _MEM_GRAPH_CACHE[cache_key] = {
                            "snapshot": existing,
                            "disk_sig": _stat_disk_cache(disk_cache_path),
                            "fast_key": fast_key,
                            "input_signature": input_signature,
                        }
                    return existing, False

            built = _build_graph_uncached(
                base,
                entries=entries,
                md_wm=md_wm,
                input_signature=input_signature,
                today=today,
                now_ts=now_ts,
                con=con,
                tables=tables,
            )
            _atomic_write_json(disk_cache_path, built)
            disk_sig = _stat_disk_cache(disk_cache_path)
            with _MEM_CACHE_LOCK:
                _MEM_GRAPH_CACHE[cache_key] = {
                    "snapshot": built,
                    "disk_sig": disk_sig,
                    "fast_key": fast_key,
                    "input_signature": input_signature,
                }
            watermark_changed = built["watermark"] != prev_watermark
            return built, watermark_changed
        finally:
            if owns_con and con is not None:
                con.close()


def read_memory_graph(
    data_dir: str | Path,
    *,
    store: Any = None,
    now: float | None = None,
    include_prompt: bool = False,
    include_internal: bool = False,
    allow_stale: bool = False,
    on_stale: Any = None,
    background_refresh: bool = False,
    force_refresh: bool = False,
) -> dict[str, Any]:
    """Return materialized Threads & People memory graph snapshot (0 LLM tokens).

    When `allow_stale=True` (used by HTTP `/v1/memories/graph` and live chat/search hot paths),
    an existing materialized snapshot is served immediately without synchronous rebuilding;
    if vault files or TTL drifted, `on_stale()` (or a coalesced background daemon thread when
    `background_refresh=True`) refreshes `runtime/memory-graph-cache.json` asynchronously.
    """
    base = Path(data_dir)
    if allow_stale and not force_refresh:
        cached = _load_materialized_snapshot(base)
        if cached is not None:
            now_ts = time.time() if now is None else float(now)
            today = dt.date.fromtimestamp(now_ts)
            md_wm, _ = _compute_vault_watermark(memory_home(base) / "memories")
            if _is_materialized_stale(cached, today=today, now_ts=now_ts, md_wm=md_wm):
                if callable(on_stale):
                    try:
                        on_stale()
                    except Exception as exc:
                        log.warning("memory_graph: on_stale hook failed: %s", exc)
                elif background_refresh:
                    _spawn_background_refresh(base)
            return _filter_snapshot_fields(cached, include_prompt=include_prompt, include_internal=include_internal)

    snap, _ = refresh_memory_graph(base, store=store, now=now, force=force_refresh)
    return _filter_snapshot_fields(snap, include_prompt=include_prompt, include_internal=include_internal)


def _filter_snapshot_fields(
    snapshot: dict[str, Any],
    *,
    include_prompt: bool,
    include_internal: bool,
) -> dict[str, Any]:
    if include_prompt and include_internal:
        return snapshot
    out: dict[str, Any] = {}
    for k, v in snapshot.items():
        if k == "active_focus_prompt" and not include_prompt:
            continue
        if k.startswith("_") and not include_internal:
            continue
        out[k] = v
    return out


def format_active_focus_prompt(
    data_dir: str | Path,
    *,
    store: Any = None,
    now: float | None = None,
    max_chars: int = 1400,
) -> tuple[str, str]:
    """Return `(active_focus_markdown, daily_stable_fingerprint)` for LLM prompt injection."""
    use_materialized = now is None
    snap = read_memory_graph(
        data_dir,
        store=store,
        now=now,
        include_prompt=True,
        allow_stale=use_materialized,
        background_refresh=use_materialized,
    )
    text = str(snap.get("active_focus_prompt") or "").strip()
    if max_chars > 0 and len(text) > max_chars:
        text = text[: max_chars - 1].rstrip() + "…"
    fp = hashlib.sha1(text.encode("utf-8")).hexdigest()[:16] if text else ""
    return text, fp


def _invert_iso_date(date_str: str) -> str:
    """Invert an ISO date string lexicographically so min() selects newest date first."""
    return "".join(chr(ord("9") - ord(c) + ord("0")) if "0" <= c <= "9" else c for c in date_str)


def format_entity_ego_context_with_ids(
    data_dir: str | Path,
    query_text: str,
    *,
    max_entities: int = 3,
    max_neighbors: int = 5,
    max_chars: int = 900,
    exclude_ids: set[str] | frozenset[str] = frozenset(),
    now: float | None = None,
) -> tuple[str, list[str]]:
    """Match entities mentioned in `query_text` and return `(markdown_block, matched_node_ids)`."""
    q = str(query_text or "").strip()
    if len(q) < 2:
        return "", []
    try:
        use_materialized = now is None
        snap = read_memory_graph(
            data_dir,
            now=now,
            include_prompt=False,
            include_internal=True,
            allow_stale=use_materialized,
            background_refresh=use_materialized,
        )
    except (sqlite3.Error, json.JSONDecodeError, OSError, ValueError) as exc:
        log.warning("memory_graph: ego subgraph recall failed: %s", exc)
        return "", []
    nodes: dict[str, Any] = snap.get("nodes") or {}
    edges: list[dict[str, Any]] = snap.get("edges") or []
    term_map: dict[str, list[str]] = snap.get("_entity_terms") or {}
    if not nodes:
        return "", []

    matched_scores = [
        (score, nid)
        for score, nid in _match_entities_in_text(q, term_map, nodes)
        if nid not in exclude_ids
    ]
    if not matched_scores:
        return "", []

    picked_ids = [nid for _, nid in matched_scores[: max(1, max_entities)]]
    lines = ["## 相关实体局部图谱（按当前话题自动召回 · 1-hop）"]
    for nid in picked_ids:
        nd = nodes[nid]
        meta_bits: list[str] = []
        st_lbl = _STATUS_LABELS_ZH.get(str(nd.get("status") or ""))
        if st_lbl:
            meta_bits.append(f"状态：{st_lbl}")
        act = str(nd.get("activity_hint") or "").strip()
        if act:
            meta_bits.append(act)
        elif nd.get("date_label"):
            meta_bits.append(f"更新于 {nd['date_label']}")
        meta_str = f"（{' · '.join(meta_bits)}）" if meta_bits else ""
        lines.append(f"- **{nd.get('label') or nid}** [`{nid}`]{meta_str}")

        summary = str(nd.get("summary") or "").strip()
        if summary:
            lines.append(f"  近况：{_trim_summary_clause(summary, 96)}")

        nbs: list[tuple[float, str]] = []
        for other, e in _iter_incident_edges(edges, nid):
            if other not in nodes:
                continue
            w = float(e.get("w_7d") or 0.0) * 1.4 + float(e.get("w_30d") or 0.0) * 0.6 + float(e.get("w_all") or 0.0) * 0.2
            if w <= 0.1:
                continue
            o_lbl = str(nodes[other].get("label") or other)
            rel = str(e.get("rel") or "关联")
            nbs.append((w, f"{o_lbl}（{rel}）"))
        nbs.sort(key=lambda x: (-x[0], x[1]))
        if nbs:
            lines.append("  关联：" + " · ".join(item[1] for item in nbs[: max(1, max_neighbors)]))

    rendered = "\n".join(lines).strip()
    if max_chars > 0 and len(rendered) > max_chars:
        rendered = _trim_summary_clause(rendered, max_chars - 1)
    return rendered, picked_ids


def format_entity_ego_context(
    data_dir: str | Path,
    query_text: str,
    *,
    max_entities: int = 3,
    max_neighbors: int = 5,
    max_chars: int = 900,
    now: float | None = None,
) -> str:
    """Match entities mentioned in `query_text` and format a compact 1-hop Ego Subgraph for Worker bootstrap."""
    rendered, _ = format_entity_ego_context_with_ids(
        data_dir,
        query_text,
        max_entities=max_entities,
        max_neighbors=max_neighbors,
        max_chars=max_chars,
        now=now,
    )
    return rendered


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
        use_materialized = now is None
        snap = read_memory_graph(
            data_dir,
            now=now,
            include_prompt=False,
            allow_stale=use_materialized,
            background_refresh=use_materialized,
        )
        nodes = snap.get("nodes") or {}
        if rel not in nodes:
            return []
        w_key = f"w_{window}" if window in ("7d", "30d", "all") else "w_30d"
        ranked: list[tuple[float, dict[str, str]]] = []
        for other, e in _iter_incident_edges(snap.get("edges") or [], rel):
            if other not in nodes:
                continue
            w = float(e.get(w_key) or 0.0)
            if w <= 0.1:
                continue
            nd = nodes[other]
            entry: dict[str, str] = {
                "path": other,
                "label": str(nd.get("label") or other),
                "kind": str(nd.get("kind") or "note"),
                "rel": str(e.get("rel") or "关联"),
            }
            if e.get("evidence"):
                entry["evidence"] = str(e["evidence"])
            ranked.append((w, entry))
        ranked.sort(key=lambda item: (-item[0], item[1]["path"]))
        return [item[1] for item in ranked[: max(1, limit)]]
    except (sqlite3.Error, json.JSONDecodeError, OSError, ValueError) as exc:
        log.warning("memory_graph: related_nodes_for_path(%s) failed: %s", relative_path, exc)
        return []
