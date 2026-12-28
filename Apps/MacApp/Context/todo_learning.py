"""First-principles Today Todo provenance binding, empirical calibration, and prompt synthesis.

Single source of truth shared between:
- Fast online calibration (`interest_reading.py`): binds extracted todos to ground-truth context
  provenance via short `ref` handles and computes deterministic per-slice / per-thread priors from
  the user's own accept/complete vs dismiss history.
- Slow offline distillation (`chat_feedback_sources.py` + `chat_feedback.py`): derives consistent
  provenance-aware topic buckets and shares the effective-feedback SQL query so repeated cross-day
  dismissals distill directly into `PROACTIVE_PREFERENCES.md` and feed straight back into prompt assembly.
"""
from __future__ import annotations

from collections import defaultdict
import json
import re
import sqlite3
from typing import Any, Callable

from chat_feedback_sources import PROACTIVE_PREFERENCES_HOT_MAX_CHARS

_PROVENANCE_STR_LIMITS: dict[str, int] = {
    "source_kind": 32,
    "connector": 24,
    "thread_id": 96,
    "channel": 120,
    "chat_mode": 16,
    "sender": 80,
    "source_id": 120,
}
_PROVENANCE_BOOL_KEYS: tuple[str, ...] = (
    "mentions_self",
    "mentions_all",
    "mentions_others_only",
    "owner_participated",
    "bot_replied_after",
    "mentioned_replied_after",
    "addressed_to_self",
)
_SOURCE_KIND_LABELS: dict[str, str] = {
    "recording": "录音",
    "journal": "日志",
    "note": "项目笔记",
    "chat": "近期对话",
    "feishu_doc": "飞书云文档",
    "schedule": "日程/提醒",
    "manual": "手动添加",
}
_POSITIVE_ACTIONS = frozenset({"completed", "confirmed", "delegated", "manual_added", "renewed"})
_ACTION_LABELS: dict[str, str] = {
    "confirmed": "确认收入",
    "delegated": "交给MoMo做",
    "completed": "已完成",
    "dismissed": "右滑删除",
    "manual_added": "手动补录",
    "renewed": "拉回今日",
}
_TOPIC_SLUG_RE = re.compile(r"[^a-z0-9\u4e00-\u9fff:_-]+")
_REF_HANDLE_RE = re.compile(r"\b([crjnsh]\d+)\b")


def _safe_int(val: Any, default: int = 0) -> int:
    try:
        return int(val)
    except (TypeError, ValueError):
        return default


def normalize_source_meta(raw: Any) -> dict[str, Any]:
    """Parse and canonicalize a todo's factual provenance dict (strictly typed, drops noise)."""
    data: Any = raw
    if isinstance(data, str):
        text = data.strip()
        if not text:
            return {}
        try:
            data = json.loads(text)
        except ValueError:
            return {}
    if not isinstance(data, dict):
        return {}
    out: dict[str, Any] = {}
    for key, limit in _PROVENANCE_STR_LIMITS.items():
        val = data.get(key)
        if isinstance(val, str):
            clean = val.strip()
            if clean:
                out[key] = clean[:limit]
    for key in _PROVENANCE_BOOL_KEYS:
        if key in data and isinstance(data[key], bool):
            out[key] = data[key]
    return out


def serialize_source_meta(raw: Any) -> str:
    """Serialize canonical provenance JSON (`{}` when empty)."""
    clean = normalize_source_meta(raw)
    if not clean:
        return "{}"
    return json.dumps(clean, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def _meta_from_connector_item(item: dict[str, Any]) -> dict[str, Any]:
    connector = item.get("connector")
    item_type = item.get("type") or item.get("item_type")
    meta: dict[str, Any] = {
        "source_kind": (item_type.strip().lower() if isinstance(item_type, str) and item_type.strip() else "")
        or (connector.strip().lower() if isinstance(connector, str) and connector.strip() else "connector"),
        "connector": connector.strip().lower() if isinstance(connector, str) else "",
        "thread_id": item.get("thread_id") if isinstance(item.get("thread_id"), str) else "",
        "channel": item.get("channel") if isinstance(item.get("channel"), str) else "",
        "chat_mode": item.get("chat_mode").strip().lower() if isinstance(item.get("chat_mode"), str) else "",
        "sender": item.get("sender") if isinstance(item.get("sender"), str) else "",
    }
    for key in _PROVENANCE_BOOL_KEYS:
        if isinstance(item.get(key), bool):
            meta[key] = item[key]
    return normalize_source_meta(meta)


def annotate_pack_with_refs(pack: dict[str, Any]) -> tuple[dict[str, Any], dict[str, dict[str, Any]]]:
    """Attach short deterministic `ref` handles (`c1`, `r1`, `j1`, `n1`, `h1`, `s1`) to context items.

    Returns `(annotated_pack, ref_map)` without mutating the caller's `pack`.
    """
    annotated = dict(pack or {})
    ref_map: dict[str, dict[str, Any]] = {}

    def _tag_list(
        section_key: str,
        prefix: str,
        meta_builder: Callable[[dict[str, Any]], dict[str, Any]],
    ) -> None:
        raw_items = annotated.get(section_key)
        if not isinstance(raw_items, list):
            return
        tagged: list[Any] = []
        idx = 0
        for item in raw_items:
            if not isinstance(item, dict):
                tagged.append(item)
                continue
            idx += 1
            ref = f"{prefix}{idx}"
            meta = meta_builder(item)
            if meta:
                ref_map[ref] = meta
            tagged.append({**item, "ref": ref})
        annotated[section_key] = tagged

    _tag_list("recent_connector_updates", "c", _meta_from_connector_item)
    _tag_list(
        "recent_recordings_36h",
        "r",
        lambda it: normalize_source_meta({
            "source_kind": "recording",
            "source_id": it.get("source_id") if isinstance(it.get("source_id"), str) else "",
            "owner_participated": _safe_int(it.get("owner_turns"), 0) > 0,
        }),
    )
    _tag_list(
        "recent_journals",
        "j",
        lambda it: normalize_source_meta({
            "source_kind": "journal",
            "source_id": it.get("note") if isinstance(it.get("note"), str) else "",
        }),
    )
    _tag_list(
        "project_and_core_notes",
        "n",
        lambda it: normalize_source_meta({
            "source_kind": "note",
            "source_id": it.get("note") if isinstance(it.get("note"), str) else "",
        }),
    )
    _tag_list(
        "recent_chat_requests",
        "h",
        lambda _it: normalize_source_meta({"source_kind": "chat", "owner_participated": True}),
    )

    sit = annotated.get("situation_and_schedule")
    if isinstance(sit, dict) and isinstance(sit.get("schedule"), dict):
        sched = dict(sit["schedule"])
        s_idx = 0
        for subkey in ("due_reminders", "upcoming_events"):
            raw_sub = sched.get(subkey)
            if not isinstance(raw_sub, list):
                continue
            tagged_sub: list[Any] = []
            for item in raw_sub:
                if not isinstance(item, dict):
                    tagged_sub.append(item)
                    continue
                s_idx += 1
                ref = f"s{s_idx}"
                sid = item.get("id") or item.get("title") or ""
                ref_map[ref] = normalize_source_meta({
                    "source_kind": "schedule",
                    "source_id": sid if isinstance(sid, str) else "",
                    "owner_participated": True,
                })
                tagged_sub.append({**item, "ref": ref})
            sched[subkey] = tagged_sub
        annotated["situation_and_schedule"] = {**sit, "schedule": sched}

    return annotated, ref_map


def resolve_todo_source_meta(entry: dict[str, Any], ref_map: dict[str, dict[str, Any]]) -> dict[str, Any]:
    """Deterministically resolve an LLM-emitted `ref` back to ground-truth provenance.

    Never trusts raw `source_meta` injected by the model; returns `{}` if no valid `ref` matches.
    """
    raw_ref = entry.get("ref")
    if not isinstance(raw_ref, str):
        return {}
    clean = raw_ref.strip()
    if clean in ref_map:
        return dict(ref_map[clean])
    for match in _REF_HANDLE_RE.finditer(clean):
        candidate = match.group(1)
        if candidate in ref_map:
            return dict(ref_map[candidate])
    return {}


def describe_provenance_slice(meta: dict[str, Any], *, source: str = "") -> tuple[str, str]:
    """Map structured provenance to a general `(slice_key, human_label)` without domain hardcoding."""
    clean = normalize_source_meta(meta)
    kind = clean.get("source_kind", "")
    connector = clean.get("connector", "")
    chat_mode = clean.get("chat_mode", "")

    if kind == "feishu_message" or (connector == "feishu" and chat_mode):
        if chat_mode == "p2p":
            return "feishu:p2p", "飞书私聊"
        if chat_mode == "group":
            if clean.get("mentions_self"):
                return "feishu:group:mentions_self", "飞书群聊·@本人"
            if clean.get("mentions_all"):
                return "feishu:group:mentions_all", "飞书群聊·@所有人"
            if clean.get("mentions_others_only"):
                return "feishu:group:mentions_others", "飞书群聊·仅@他人"
            if clean.get("owner_participated"):
                return "feishu:group:participated", "飞书群聊·本人参与"
            return "feishu:group:uninvolved", "飞书群聊·未@本人且未参与"
        return "feishu:message", "飞书消息"

    if kind == "email" or connector == "email":
        if clean.get("addressed_to_self") is False:
            return "email:cc_or_list", "邮件·非直发/抄送"
        return "email:direct", "邮件·直发本人"

    if kind in _SOURCE_KIND_LABELS:
        return kind, _SOURCE_KIND_LABELS[kind]

    clean_source = " ".join(str(source or "").split()).strip()
    if clean_source:
        slug = _TOPIC_SLUG_RE.sub("_", clean_source.lower()).strip("_")[:24] or "other"
        return f"legacy:{slug}", clean_source
    return "", ""


def derive_todo_feedback_topic(category: str, meta: Any) -> str:
    """Derive a stable provenance-aware topic key shared by online stats and `chat_feedback`."""
    cat = str(category or "work").strip().lower() or "work"
    slice_key, _ = describe_provenance_slice(normalize_source_meta(meta))
    if not slice_key or slice_key.startswith("legacy:"):
        return f"todo:{cat}"
    return f"todo:{cat}:{slice_key}"


def query_effective_todo_feedback(
    conn: sqlite3.Connection,
    *,
    since_ts: float,
    now_ts: float | None = None,
    balanced_order: bool = False,
    limit: int | None = None,
) -> list[dict[str, Any]]:
    """Single-source-of-truth SQL query for authoritative effective `todo_feedback` joined with `today_todos`.

    Forward-compatible with pre-migration databases missing `detail` or `source_meta` columns.
    """
    fb_cols = {r[1] for r in conn.execute("PRAGMA table_info(todo_feedback)").fetchall()}
    td_cols = {r[1] for r in conn.execute("PRAGMA table_info(today_todos)").fetchall()}
    detail_expr = (
        "COALESCE(NULLIF(f.detail, ''), t.detail, '')"
        if ("detail" in fb_cols and "detail" in td_cols)
        else ("COALESCE(t.detail, '')" if "detail" in td_cols else "''")
    )
    if "source_meta" in fb_cols and "source_meta" in td_cols:
        meta_expr = (
            "CASE WHEN f.source_meta IS NOT NULL AND f.source_meta NOT IN ('', '{}') "
            "THEN f.source_meta ELSE COALESCE(t.source_meta, '{}') END"
        )
    elif "source_meta" in td_cols:
        meta_expr = "COALESCE(t.source_meta, '{}')"
    else:
        meta_expr = "'{}'"
    origin_expr = "COALESCE(t.origin, 'auto')" if "origin" in td_cols else "'auto'"

    time_clause = "f.created_at >= ?"
    params: list[Any] = [float(since_ts)]
    if now_ts is not None:
        time_clause += " AND f.created_at <= ?"
        params.append(float(now_ts))

    if balanced_order:
        outer = """
            SELECT id, day, item_id, category, title, detail, source, source_meta, origin, action, created_at,
                   ROW_NUMBER() OVER (
                       PARTITION BY action, category ORDER BY created_at DESC, id DESC
                   ) AS cat_rank
            FROM effective WHERE item_rank = 1
            ORDER BY cat_rank ASC, created_at DESC, id DESC
        """
    else:
        outer = """
            SELECT id, day, item_id, category, title, detail, source, source_meta, origin, action, created_at
            FROM effective WHERE item_rank = 1
            ORDER BY created_at DESC, id DESC
        """
    if limit is not None:
        outer += " LIMIT ?"
        params.append(int(limit))

    sql = f"""
        WITH effective AS (
            SELECT f.id, f.day, f.item_id, f.category, f.title, f.source, f.action, f.created_at,
                   {detail_expr} AS detail,
                   {meta_expr} AS source_meta,
                   {origin_expr} AS origin,
                   ROW_NUMBER() OVER (
                       PARTITION BY f.item_id ORDER BY f.created_at DESC, f.id DESC
                   ) AS item_rank
            FROM todo_feedback f
            JOIN today_todos t ON t.id = f.item_id
            WHERE {time_clause}
              AND ((t.completed = 1 AND t.dismissed = 0 AND f.action = 'completed')
                OR (t.dismissed = 1 AND t.completed = 0 AND f.action = 'dismissed')
                OR (t.completed = 0 AND t.dismissed = 0
                    AND f.action IN ('confirmed', 'delegated', 'manual_added', 'renewed')))
        )
        {outer}
    """
    return [dict(r) for r in conn.execute(sql, params).fetchall()]


def summarize_todo_feedback_priors(rows: list[dict[str, Any]]) -> dict[str, list[dict[str, Any]]]:
    """Compute zero-token empirical accept/complete vs dismiss priors from effective user feedback."""
    slice_counts: dict[str, dict[str, Any]] = defaultdict(
        lambda: {"label": "", "positive": 0, "dismissed": 0, "dismiss_days": set(), "is_legacy": False}
    )
    thread_counts: dict[str, dict[str, Any]] = defaultdict(
        lambda: {"channel": "", "positive": 0, "dismissed": 0, "dismiss_days": set()}
    )

    for r in rows:
        action = str(r.get("action") or "").strip().lower()
        is_dismissed = action == "dismissed"
        is_positive = action in _POSITIVE_ACTIONS
        if not (is_dismissed or is_positive):
            continue
        meta = normalize_source_meta(r.get("source_meta"))
        # Dismissing a user's own manually-added todo is never negative feedback on AI extraction.
        if r.get("origin") == "manual" or meta.get("source_kind") == "manual":
            continue
        day_str = str(r.get("day") or "").strip()
        slice_key, label = describe_provenance_slice(meta, source=str(r.get("source") or ""))
        if slice_key:
            bucket = slice_counts[slice_key]
            bucket["label"] = label
            bucket["is_legacy"] = slice_key.startswith("legacy:")
            if is_dismissed:
                bucket["dismissed"] += 1
                if day_str:
                    bucket["dismiss_days"].add(day_str)
            else:
                bucket["positive"] += 1

        tid = meta.get("thread_id", "")
        if tid:
            tb = thread_counts[tid]
            if meta.get("channel"):
                tb["channel"] = meta["channel"]
            if is_dismissed:
                tb["dismissed"] += 1
                if day_str:
                    tb["dismiss_days"].add(day_str)
            else:
                tb["positive"] += 1

    def _classify(positive: int, dismissed: int, dismiss_days: int, *, include_mixed: bool) -> str | None:
        total = positive + dismissed
        if total < 3:
            return None
        dismiss_rate = dismissed / total
        if dismissed >= 3 and dismiss_rate >= 0.75:
            return "strong_negative" if dismiss_days >= 2 else "recent_negative"
        if positive >= 3 and (positive / total) >= 0.75:
            return "positive"
        return "mixed" if include_mixed else None

    polarity_rank = {"strong_negative": 0, "recent_negative": 1, "positive": 2, "mixed": 3}

    slice_priors: list[dict[str, Any]] = []
    for skey, st in slice_counts.items():
        if st["is_legacy"]:
            continue
        polarity = _classify(st["positive"], st["dismissed"], len(st["dismiss_days"]), include_mixed=True)
        if polarity is None:
            continue
        slice_priors.append({
            "key": skey,
            "label": st["label"],
            "positive": st["positive"],
            "dismissed": st["dismissed"],
            "dismiss_days": len(st["dismiss_days"]),
            "polarity": polarity,
        })
    slice_priors.sort(key=lambda x: (polarity_rank[x["polarity"]], -(x["dismissed"] + x["positive"])))

    thread_priors: list[dict[str, Any]] = []
    for tid, st in thread_counts.items():
        polarity = _classify(st["positive"], st["dismissed"], len(st["dismiss_days"]), include_mixed=False)
        if polarity is None:
            continue
        thread_priors.append({
            "thread_id": tid,
            "channel": st["channel"] or tid,
            "positive": st["positive"],
            "dismissed": st["dismissed"],
            "dismiss_days": len(st["dismiss_days"]),
            "polarity": polarity,
        })
    thread_priors.sort(key=lambda x: (polarity_rank[x["polarity"]], -(x["dismissed"] + x["positive"])))
    return {"slice_priors": slice_priors[:8], "thread_priors": thread_priors[:8]}


def format_todo_feedback_prompt_block(
    all_rows: list[dict[str, Any]],
    sampled_rows: list[dict[str, Any]],
    *,
    days: int = 21,
) -> str:
    """Render calibrated empirical priors + provenance-annotated feedback samples for todo extraction."""
    if not sampled_rows:
        return ""

    priors = summarize_todo_feedback_priors(all_rows)
    lines = [
        f"=== 过去 {days} 天待办反馈与实证校准（每项去重一次，结构先验来自本人真实采纳/删除分布）===",
        "- 先按语义去重：已完成或删除的同一事项不要换个说法再提。完成主要用于去重，单次完成不代表认可整类事项。",
        "- 未处理、过期、系统替换、完成后又删除都不能用于推断偏好。单次删除只针对该事项，不推断类别偏好。",
        "- 检查同一来源中被接受或完成的反例，不得仅因粗粒度来源名一刀切屏蔽整个渠道；但**不同结构切片或不同会话的完成反例不抵消另一切片/会话的高频删除**。",
        "- 当某一结构切片或具体会话出现强负向先验（跨多日多次删除且极少采纳/完成）时，**默认不再从该切片/会话抽待办**；仅当新证据优先成立（明确 @ 本人、私聊直发或本人明确承诺跟进）时才可例外。",
    ]

    if priors["slice_priors"] or priors["thread_priors"]:
        lines.append("经验先验统计（严格来自你过去的操作分布）：")
        for sp in priors["slice_priors"]:
            pol = sp["polarity"]
            if pol == "strong_negative":
                verdict = "强负向先验（跨日多次删除，默认不抽，除非明确直接归属本人）"
            elif pol == "recent_negative":
                verdict = "近期连续删除（谨慎评估，弱归属候选优先跳过）"
            elif pol == "positive":
                verdict = "正向先验（正常优先抽取）"
            else:
                verdict = "混合信号（按当下归属证据判断）"
            lines.append(
                f"  * 切片「{sp['label']}」：采纳/完成 {sp['positive']} 次，删除 {sp['dismissed']} 次 → {verdict}"
            )
        for tp in priors["thread_priors"]:
            pol = tp["polarity"]
            if pol == "strong_negative":
                verdict = "强负向会话（跨日多次删除，默认跳过，仅明确 @ 本人或本人承诺时例外）"
            elif pol == "recent_negative":
                verdict = "近期连续删除会话（谨慎评估，弱归属候选优先跳过）"
            else:
                verdict = "正向会话（用户常采纳，正常抽取）"
            lines.append(
                f"  * 会话「{tp['channel']}」(thread_id={tp['thread_id']})：采纳/完成 {tp['positive']} 次，删除 {tp['dismissed']} 次 → {verdict}"
            )

    lines.append("近期样本（按动作与类别均衡抽样，最多 36 条）：")
    for r in sampled_rows:
        cat_cn = "工作" if r.get("category") == "work" else "生活"
        meta = normalize_source_meta(r.get("source_meta"))
        slice_key, slice_label = describe_provenance_slice(meta, source=str(r.get("source") or ""))
        source_display = slice_label if (slice_label and not slice_key.startswith("legacy:")) else str(r.get("source") or "")
        detail_excerpt = " ".join(str(r.get("detail") or "").split()).strip()[:48]
        meta_parts: list[str] = []
        if source_display:
            meta_parts.append(f"来源：{source_display}")
        if detail_excerpt:
            meta_parts.append(detail_excerpt)
        suffix = f"（{'；'.join(meta_parts)}）" if meta_parts else ""
        lines.append(
            f"- [{r.get('day', '')}] {_ACTION_LABELS.get(str(r.get('action') or ''), str(r.get('action') or ''))} · {cat_cn}：{r.get('title', '')}{suffix}"
        )
    return "\n".join(lines) + "\n"


def build_today_todos_prompt(
    day: str,
    pack: dict[str, Any],
    *,
    dismissed_or_done: list[str] | None = None,
    active_carried_todos: list[dict[str, Any]] | None = None,
    prior_auto_candidates: list[dict[str, Any]] | None = None,
    feedback_block: str = "",
    annotated_pack: dict[str, Any] | None = None,
    serialize_pack_fn: Callable[..., str] | None = None,
) -> str:
    """Build an ownership-first, preference-aware Today Todos extraction prompt with grounded `ref` handles."""
    if serialize_pack_fn is None:
        from interest_reading import _serialize_budgeted_context_pack

        serialize_pack_fn = _serialize_budgeted_context_pack

    effective_pack = annotated_pack if annotated_pack is not None else annotate_pack_with_refs(pack)[0]
    prefs_budget = PROACTIVE_PREFERENCES_HOT_MAX_CHARS
    pack_json = serialize_pack_fn(
        [
            ("proactive_preferences", effective_pack.get("proactive_preferences"), prefs_budget, prefs_budget),
            ("situation_and_schedule", effective_pack.get("situation_and_schedule"), 3_500, 5_000),
            ("recent_connector_updates", effective_pack.get("recent_connector_updates") or [], 7_000, 10_000),
            ("recent_recordings_36h", effective_pack.get("recent_recordings_36h") or [], 6_000, 9_000),
            ("recent_chat_requests", effective_pack.get("recent_chat_requests") or [], 2_000, 3_000),
            ("recent_journals", effective_pack.get("recent_journals") or [], 3_500, 5_000),
            ("project_and_core_notes", effective_pack.get("project_and_core_notes") or [], 3_500, 5_500),
            ("user_and_core_memory", effective_pack.get("user_and_core_memory"), 2_000, 4_000),
        ],
        total_budget=33_000,
    )

    active_block = ""
    if active_carried_todos:
        lines: list[str] = []
        for it in active_carried_todos[:24]:
            tid = str(it.get("id") or "").strip()
            cat_cn = "工作" if str(it.get("category") or "") == "work" else "生活"
            title = str(it.get("title") or "").strip()
            detail = str(it.get("detail") or "").strip()
            carried = int(it.get("carried_days") or 0)
            age_tag = f"已顺延{carried}天" if carried > 0 else "今日已确认"
            detail_part = f"（{detail}）" if detail else ""
            lines.append(f"- [id={tid}] [{cat_cn} · {age_tag}] {title}{detail_part}")
        if lines:
            active_block = (
                "\n=== 用户清单中已在推进的待办（含从之前顺延的未完成事项）===\n"
                "处理规则（极重要）：\n"
                "1. **严格语义消重**：上述事项已经在用户今日待办里，严禁在 `work`/`life` 中重复或换个说法再生成同义待办！\n"
                "2. **温和完成核对（可选 `completion_hints`）**：如果下方最新录音、日志、飞书/邮件或聊天里有**明确、具体的完成证据**（例如明确提到“已经发了/办完了/对齐完了”），"
                "可在输出 JSON 的 `completion_hints` 里轻声提示 `{\"id\": \"原id\", \"hint\": \"≤12字依据\"}`（如 `录音中似已完成`、`飞书已确认发出`）；"
                "如果不确定或没提到，**不要瞎猜、留空即可**，绝对不要替用户删掉它。\n"
                + "\n".join(lines)
                + "\n"
            )

    candidates_block = ""
    if prior_auto_candidates:
        cand_lines: list[str] = []
        for it in prior_auto_candidates[:10]:
            cat_cn = "工作" if str(it.get("category") or "") == "work" else "生活"
            cday = str(it.get("day") or "").strip()
            title = str(it.get("title") or "").strip()
            detail = str(it.get("detail") or "").strip()
            detail_part = f"（{detail}）" if detail else ""
            cand_lines.append(f"- [{cday} · {cat_cn}] {title}{detail_part}")
        if cand_lines:
            candidates_block = (
                "\n=== 近两日 AI 曾建议但用户未操作的候选池（请结合今日新上下文重新评估）===\n"
                "评估规则：不要机械复制！结合今日最新资料判断：\n"
                "- 若最新上下文显示已经完成/已解决 → 直接丢弃；\n"
                "- 若已过时效/不再重要/已被上述已在推进的待办覆盖 → 直接丢弃；\n"
                "- 若今天仍真实待办且重要 → 重新纳入下方 `work` 或 `life` 输出（可刷新 `detail`/`due`/`source`）。\n"
                + "\n".join(cand_lines)
                + "\n"
            )

    excl_block = ""
    if dismissed_or_done:
        excl_lines = "\n".join(f"- {t}" for t in dismissed_or_done[:24])
        excl_block = f"\n=== 近期已完成或已删除的事项（同一事项不要重复再提，有明确新请求、新期限或新一期交付时可列为新事项并注明变化）===\n{excl_lines}\n"

    fb_part = f"\n{feedback_block}" if feedback_block else ""

    return (
        f"你是用户的私人管家 MoMo，今天是 {day}。请从下方用户的多维上下文（近 36 小时录音、提醒事项/日程、昨日日志、项目笔记、飞书/邮件、长期偏好 `proactive_preferences`、聊天与画像）中，"
        "为用户梳理今天真正需要**主人本人**推进的待办清单，**严格拆成「工作（work）」和「生活（life）」两类**。\n\n"
        "### 极重要原则（第一性原理：责任归属 + 未闭环 + 尊重已学偏好）\n"
        "1. **两道硬门禁（适用于所有来源：飞书、邮件、录音、日志、聊天）**：\n"
        "   - **归属权门禁（必须是主人的活）**：只有存在明确归属证据时才抽为待办——例如**飞书/邮件未回复来信优先抽取**（`recent_connector_updates` 中 `chat_mode: \"p2p\"` 且 `awaiting_reply: true` 的飞书私聊、或 `addressed_to_self: true` 且 `awaiting_reply: true` 的直发邮件）、群聊中明确 `@` 主人本人（`mentions_self: true`）、主人亲自承诺或主动接手（`owner_participated: true` 且有主人明确承接语句）、或无其他责任人的个人事务。\n"
        "     * 多人场景（`chat_mode: \"group\"`、抄送邮件 `addressed_to_self: false`、多人会议录音）中明确指向他人或机器人（`mentions_others_only: true` 或正文 `@` 明确不是主人）、或主人既未被指派也未参与（`owner_participated: false` 且 `mentions_self: false`）的旁听请求，默认只是背景动态，**严禁**抽成主人的待办，即使语气紧急也不要硬凑。\n"
        "   - **未闭环门禁（必须尚未解决）**：已有解决证据（例如 `bot_replied_after: true`、`mentioned_replied_after: true`、被 `@` 同事已承接处理、或最新上下文显示已办完）的事项不再抽取。\n"
        "   - **遵守长期偏好与实证反馈**：认真遵守 `proactive_preferences` 与下方实证校准统计；**不要**把在聊天框里调试 MoMo 软件本身的元对话塞成工作待办。\n"
        "2. **生活待办宁缺毋滥**：**life（生活）**仅抽真实个人生活琐事、办事、家人/朋友约定、体检/运动/采购、生活类提醒事项等。**若今天确实没有具体生活待办，直接返回 `[]`，严禁编造鸡汤或空话！**\n"
        "3. **动词开头、一目了然，并附证据引用 `ref`**：\n"
        "   - `title`：简洁动词短语，建议 8–22 个汉字（如 `交接首批 Benchmark 标注包`、`向 Haoyu 确认 Tapien 上线时间`）。\n"
        "   - `detail`：可选，1 句具体补充（≤45 字，如关键口径、联系人或前置核对点）；无必要可留空 `\"\"`。\n"
        "   - `due`：仅在资料中有明确时间锚点时填写（如 `今天`、`今天 15:00`、`本周五`），绝不瞎猜截止时间，无则留空 `\"\"`。\n"
        "   - `source`：2–4 字自然来源标签（如 `昨日录音`、`提醒事项`、`日程`、`项目笔记`、`飞书`、`邮件`、`近期对话`），严禁暴露 UUID、文件路径或内部术语。\n"
        "   - `ref`：可选，填写上方上下文中对应来源条目的 `ref`（如 `c1`、`r2`、`j1`、`n1`、`h1`、`s1`），用于系统后台学习溯源，无对应条目时留空 `\"\"`。\n"
        "4. **数量克制，宁少勿滥**：`work` 最多 5 条，`life` 最多 5 条，按优先级排序；没有够格的新待办就直接输出少于 5 条甚至 `[]`，绝不为了凑满 5 条而把别人的活塞进来。\n"
        "5. **只输出纯 JSON（不要 Markdown 代码围栏，不要解释）**：\n"
        "{\n"
        '  "work": [{"title": "...", "detail": "...", "due": "...", "source": "...", "ref": "c1"}],\n'
        '  "life": [{"title": "...", "detail": "...", "due": "...", "source": "...", "ref": ""}],\n'
        '  "completion_hints": [{"id": "仅限上方已在推进清单中的id", "hint": "≤12字，无明确证据则输出空数组[]"}]\n'
        "}\n"
        f"{active_block}"
        f"{candidates_block}"
        f"{excl_block}"
        f"{fb_part}\n"
        "=== 用户近期多维上下文 ===\n"
        + pack_json
    )
