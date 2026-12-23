"""First-principles Today Todo provenance binding, empirical calibration, and prompt synthesis.

Single source of truth shared between:
- Fast online calibration (`interest_reading.py`): binds extracted todos to ground-truth context
  provenance via short `ref` handles and computes deterministic per-slice / per-thread priors from
  the user's own accept/complete vs dismiss history.
- Slow offline distillation (`chat_feedback_sources.py` + `chat_feedback.py`): derives consistent
  provenance-aware topic buckets so repeated cross-day dismissals distill into editable rules in
  `PROACTIVE_PREFERENCES.md`, which then feed straight back into `build_today_todos_prompt`.
"""
from __future__ import annotations

from collections import defaultdict
import json
import re
from typing import Any, Callable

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


def normalize_source_meta(raw: Any) -> dict[str, Any]:
    """Parse and canonicalize a todo's factual provenance dict (drops unknown/empty noise)."""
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
        val = str(data.get(key) or "").strip()
        if val:
            out[key] = val[:limit]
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
    connector = str(item.get("connector") or "").strip().lower()
    item_type = str(item.get("type") or item.get("item_type") or "").strip().lower()
    meta: dict[str, Any] = {
        "source_kind": item_type or connector or "connector",
        "connector": connector,
        "thread_id": str(item.get("thread_id") or "").strip(),
        "channel": str(item.get("channel") or "").strip(),
        "chat_mode": str(item.get("chat_mode") or "").strip().lower(),
        "sender": str(item.get("sender") or "").strip(),
    }
    for key in _PROVENANCE_BOOL_KEYS:
        if isinstance(item.get(key), bool):
            meta[key] = item[key]
    return normalize_source_meta(meta)


def annotate_pack_with_refs(pack: dict[str, Any]) -> tuple[dict[str, Any], dict[str, dict[str, Any]]]:
    """Attach short deterministic `ref` handles (`c1`, `r1`, `j1`, `n1`, `h1`) to context items.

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
            tagged.append({"ref": ref, **item})
        annotated[section_key] = tagged

    _tag_list("recent_connector_updates", "c", _meta_from_connector_item)
    _tag_list(
        "recent_recordings_36h",
        "r",
        lambda it: normalize_source_meta({
            "source_kind": "recording",
            "source_id": str(it.get("source_id") or ""),
            "owner_participated": int(it.get("owner_turns") or 0) > 0,
        }),
    )
    _tag_list(
        "recent_journals",
        "j",
        lambda it: normalize_source_meta({
            "source_kind": "journal",
            "source_id": str(it.get("note") or ""),
        }),
    )
    _tag_list(
        "project_and_core_notes",
        "n",
        lambda it: normalize_source_meta({
            "source_kind": "note",
            "source_id": str(it.get("note") or ""),
        }),
    )
    _tag_list(
        "recent_chat_requests",
        "h",
        lambda _it: normalize_source_meta({"source_kind": "chat", "owner_participated": True}),
    )
    return annotated, ref_map


def resolve_todo_source_meta(entry: dict[str, Any], ref_map: dict[str, dict[str, Any]]) -> dict[str, Any]:
    """Deterministically resolve an LLM-emitted `ref` back to factual context provenance."""
    ref = str(entry.get("ref") or "").strip()
    if ref and ref in ref_map:
        return dict(ref_map[ref])
    existing = normalize_source_meta(entry.get("source_meta"))
    return existing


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
            if clean.get("mentions_others_only") and clean.get("bot_replied_after"):
                return "feishu:group:mentions_others_bot_replied", "飞书群聊·仅@他人且机器人已回复"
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


def derive_todo_feedback_topic(category: str, meta: Any, *, source: str = "") -> str:
    """Derive a stable provenance-aware topic key shared by online stats and `chat_feedback`."""
    cat = str(category or "work").strip().lower() or "work"
    slice_key, _ = describe_provenance_slice(normalize_source_meta(meta), source=source)
    if not slice_key:
        return f"todo:{cat}"
    return f"todo:{cat}:{slice_key}"


def summarize_todo_feedback_priors(rows: list[dict[str, Any]]) -> dict[str, list[dict[str, Any]]]:
    """Compute zero-token empirical accept/complete vs dismiss priors from effective user feedback."""
    slice_counts: dict[str, dict[str, Any]] = defaultdict(
        lambda: {"label": "", "positive": 0, "dismissed": 0, "is_legacy": False}
    )
    thread_counts: dict[str, dict[str, Any]] = defaultdict(
        lambda: {"channel": "", "positive": 0, "dismissed": 0}
    )

    for r in rows:
        action = str(r.get("action") or "").strip().lower()
        is_dismissed = action == "dismissed"
        is_positive = action in _POSITIVE_ACTIONS
        if not (is_dismissed or is_positive):
            continue
        meta = normalize_source_meta(r.get("source_meta"))
        slice_key, label = describe_provenance_slice(meta, source=str(r.get("source") or ""))
        if slice_key:
            bucket = slice_counts[slice_key]
            bucket["label"] = label
            bucket["is_legacy"] = slice_key.startswith("legacy:")
            if is_dismissed:
                bucket["dismissed"] += 1
            else:
                bucket["positive"] += 1

        tid = meta.get("thread_id", "")
        if tid:
            tb = thread_counts[tid]
            if meta.get("channel"):
                tb["channel"] = meta["channel"]
            if is_dismissed:
                tb["dismissed"] += 1
            else:
                tb["positive"] += 1

    slice_priors: list[dict[str, Any]] = []
    for skey, st in slice_counts.items():
        if st["is_legacy"]:
            continue
        total = st["positive"] + st["dismissed"]
        if total < 3:
            continue
        dismiss_rate = st["dismissed"] / total
        if st["dismissed"] >= 3 and dismiss_rate >= 0.75:
            polarity = "strong_negative"
        elif st["positive"] >= 3 and (st["positive"] / total) >= 0.75:
            polarity = "positive"
        else:
            polarity = "mixed"
        slice_priors.append({
            "key": skey,
            "label": st["label"],
            "positive": st["positive"],
            "dismissed": st["dismissed"],
            "polarity": polarity,
        })
    slice_priors.sort(
        key=lambda x: (
            0 if x["polarity"] == "strong_negative" else (1 if x["polarity"] == "positive" else 2),
            -(x["dismissed"] + x["positive"]),
        )
    )

    thread_priors: list[dict[str, Any]] = []
    for tid, st in thread_counts.items():
        total = st["positive"] + st["dismissed"]
        if total < 3:
            continue
        dismiss_rate = st["dismissed"] / total
        if st["dismissed"] >= 3 and dismiss_rate >= 0.75:
            polarity = "strong_negative"
        elif st["positive"] >= 3 and (st["positive"] / total) >= 0.75:
            polarity = "positive"
        else:
            continue
        thread_priors.append({
            "thread_id": tid,
            "channel": st["channel"] or tid,
            "positive": st["positive"],
            "dismissed": st["dismissed"],
            "polarity": polarity,
        })
    thread_priors.sort(
        key=lambda x: (
            0 if x["polarity"] == "strong_negative" else 1,
            -(x["dismissed"] + x["positive"]),
        )
    )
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
        "- 当某一结构切片或具体会话出现强负向先验（多次删除且极少采纳/完成）时，**默认不再从该切片/会话抽待办**；仅当新证据优先成立（明确 @ 本人、私聊直发或本人明确承诺跟进）时才可例外。",
    ]

    if priors["slice_priors"] or priors["thread_priors"]:
        lines.append("经验先验统计（严格来自你过去的操作分布）：")
        for sp in priors["slice_priors"]:
            if sp["polarity"] == "strong_negative":
                verdict = "强负向先验（默认不抽，除非明确直接归属本人）"
            elif sp["polarity"] == "positive":
                verdict = "正向先验（正常优先抽取）"
            else:
                verdict = "混合信号（按当下归属证据判断）"
            lines.append(
                f"  * 切片「{sp['label']}」：采纳/完成 {sp['positive']} 次，删除 {sp['dismissed']} 次 → {verdict}"
            )
        for tp in priors["thread_priors"]:
            verdict = "强负向会话（默认跳过，仅明确 @ 本人或本人承诺时例外）" if tp["polarity"] == "strong_negative" else "正向会话（用户常采纳，正常抽取）"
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
    serialize_pack_fn: Callable[..., str] | None = None,
) -> str:
    """Build an ownership-first, preference-aware Today Todos extraction prompt with grounded `ref` handles."""
    if serialize_pack_fn is None:
        from interest_reading import _serialize_budgeted_context_pack

        serialize_pack_fn = _serialize_budgeted_context_pack

    annotated_pack, _ = annotate_pack_with_refs(pack)
    pack_json = serialize_pack_fn(
        [
            ("situation_and_schedule", annotated_pack.get("situation_and_schedule"), 3_500, 5_000),
            ("recent_connector_updates", annotated_pack.get("recent_connector_updates") or [], 7_000, 10_000),
            ("recent_recordings_36h", annotated_pack.get("recent_recordings_36h") or [], 6_000, 9_000),
            ("proactive_preferences", annotated_pack.get("proactive_preferences"), 1_500, 3_500),
            ("recent_chat_requests", annotated_pack.get("recent_chat_requests") or [], 2_000, 3_000),
            ("recent_journals", annotated_pack.get("recent_journals") or [], 3_500, 5_000),
            ("project_and_core_notes", annotated_pack.get("project_and_core_notes") or [], 3_500, 5_500),
            ("user_and_core_memory", annotated_pack.get("user_and_core_memory"), 2_000, 4_000),
        ],
        total_budget=30_000,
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
        "   - **未闭环门禁（必须尚未解决）**：已有解决证据（例如 `bot_replied_after: true`、被 `@` 同事已承接处理、或最新上下文显示已办完）的事项不再抽取。\n"
        "   - **遵守长期偏好与实证反馈**：认真遵守 `proactive_preferences` 与下方实证校准统计；**不要**把在聊天框里调试 MoMo 软件本身的元对话塞成工作待办。\n"
        "2. **生活待办宁缺毋滥**：**life（生活）**仅抽真实个人生活琐事、办事、家人/朋友约定、体检/运动/采购、生活类提醒事项等。**若今天确实没有具体生活待办，直接返回 `[]`，严禁编造鸡汤或空话！**\n"
        "3. **动词开头、一目了然，并附证据引用 `ref`**：\n"
        "   - `title`：简洁动词短语，建议 8–22 个汉字（如 `交接首批 Benchmark 标注包`、`向 Haoyu 确认 Tapien 上线时间`）。\n"
        "   - `detail`：可选，1 句具体补充（≤45 字，如关键口径、联系人或前置核对点）；无必要可留空 `\"\"`。\n"
        "   - `due`：仅在资料中有明确时间锚点时填写（如 `今天`、`今天 15:00`、`本周五`），绝不瞎猜截止时间，无则留空 `\"\"`。\n"
        "   - `source`：2–4 字自然来源标签（如 `昨日录音`、`提醒事项`、`日程`、`项目笔记`、`飞书`、`邮件`、`近期对话`），严禁暴露 UUID、文件路径或内部术语。\n"
        "   - `ref`：可选，填写上方上下文中对应来源条目的 `ref`（如 `c1`、`r2`、`j1`、`n1`、`h1`），用于系统后台学习溯源，无对应条目时留空 `\"\"`。\n"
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
