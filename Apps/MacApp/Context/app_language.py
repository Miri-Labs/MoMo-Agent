"""Canonical four-language (zh-Hans, en, ja, ko) preference & prompt helpers for Mac runtime."""
from __future__ import annotations

import os
from pathlib import Path
import threading
import uuid

SUPPORTED_LANGUAGES = ("zh-Hans", "en", "ja", "ko")
DEFAULT_LANGUAGE = "zh-Hans"

_INSTRUCTION_NAMES = {
    "zh-Hans": "Simplified Chinese",
    "en": "English",
    "ja": "Japanese",
    "ko": "Korean",
}

_ACCEPT_LANGUAGE = {
    "zh-Hans": "zh-CN,zh;q=0.9,en;q=0.8",
    "en": "en-US,en;q=0.9",
    "ja": "ja-JP,ja;q=0.9,en;q=0.8",
    "ko": "ko-KR,ko;q=0.9,en;q=0.8",
}

_BRIEFING_HEADING_PREFIX = {
    "zh-Hans": "# 晨间简报 · ",
    "en": "# Morning Briefing · ",
    "ja": "# 朝のブリーフィング · ",
    "ko": "# 아침 브리핑 · ",
}

_BRIEFING_SECTIONS = {
    "zh-Hans": ("## 状态与节律", "## 昨日原音与推进脉络", "## 今日脉络与最新进展"),
    "en": ("## Rhythm & Energy", "## Yesterday & Key Highlights", "## Today's Pulse & Latest Updates"),
    "ja": ("## 体調とリズム", "## 昨日の振り返りと流れ", "## 今日のハイライトと最新動向"),
    "ko": ("## 컨디션과 리듬", "## 어제의 기록과 흐름", "## 오늘의 흐름과 최신 진행"),
}

_BRIEFING_NOTICE_LABELS = {
    "zh-Hans": ("## 留意", "依据："),
    "en": ("## Worth Noting", "Evidence: "),
    "ja": ("## 留意点", "根拠："),
    "ko": ("## 살펴볼 점", "근거: "),
}

_PUSH_FALLBACK_COPY = {
    "zh-Hans": {
        "final": "MoMo 有新回复",
        "failed": "有一件事未完成",
        "needs_input": "MoMo 需要你的确认",
    },
    "en": {
        "final": "New reply from MoMo",
        "failed": "Something couldn't be completed",
        "needs_input": "MoMo needs your confirmation",
    },
    "ja": {
        "final": "MoMoから新しい返信があります",
        "failed": "完了できなかったタスクがあります",
        "needs_input": "MoMoが確認を求めています",
    },
    "ko": {
        "final": "MoMo의 새 답장이 있습니다",
        "failed": "완료하지 못한 작업이 있습니다",
        "needs_input": "MoMo가 확인을 요청합니다",
    },
}

_CACHE_LOCK = threading.Lock()
_DISK_CACHE: dict[str, tuple[tuple[int, int, int], str]] = {}


def _stat_sig(st: os.stat_result) -> tuple[int, int, int]:
    return (st.st_mtime_ns, st.st_ino, st.st_size)


def _atomic_write_text(path: Path, text: str) -> os.stat_result:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        os.chmod(path, 0o600)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise
    return path.stat()


def normalize_app_language(raw: str | None) -> str | None:
    """Normalize a BCP-47 / Apple locale identifier into one of SUPPORTED_LANGUAGES."""
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip().replace("_", "-").lower()
    if not cleaned:
        return None
    primary = cleaned.split("-", 1)[0]
    if primary == "zh":
        return "zh-Hans"
    if primary in ("en", "ja", "ko"):
        return primary
    return None


def _language_file(data_dir: str | Path) -> Path:
    return Path(data_dir) / "runtime" / "app-language.txt"


def _launch_language_file(data_dir: str | Path) -> Path:
    return Path(data_dir) / "runtime" / "mac-launch-language.txt"


def record_app_language(data_dir: str | Path | None, raw: str | None) -> str | None:
    """Persist the latest client UI language if it changed on disk."""
    normalized = normalize_app_language(raw)
    if normalized is None or data_dir is None:
        return normalized
    path = _language_file(data_dir)
    key = str(path)
    with _CACHE_LOCK:
        cached = _DISK_CACHE.get(key)
        if cached is not None and cached[1] == normalized:
            try:
                if _stat_sig(path.stat()) == cached[0]:
                    return normalized
            except OSError:
                _DISK_CACHE.pop(key, None)
        try:
            st = _atomic_write_text(path, normalized + "\n")
            _DISK_CACHE[key] = (_stat_sig(st), normalized)
        except OSError:
            pass
    return normalized


def sync_launch_language(data_dir: str | Path | None, raw: str | None = None) -> str | None:
    """Sync `MOMO_APP_LANGUAGE` into `app-language.txt` when the Mac app's launch language changes.

    Preserves an interactive client language recorded on disk across restarts when Mac's own
    launch language has not changed, while ensuring switching Mac's UI language and restarting
    takes effect immediately (including before orchestrator boot seeding).
    """
    launch_lang = normalize_app_language(raw if raw is not None else os.environ.get("MOMO_APP_LANGUAGE"))
    if launch_lang is None or data_dir is None:
        return launch_lang
    marker = _launch_language_file(data_dir)
    previous: str | None = None
    try:
        previous = normalize_app_language(marker.read_text(encoding="utf-8"))
    except OSError:
        previous = None
    if previous != launch_lang:
        try:
            _atomic_write_text(marker, launch_lang + "\n")
        except OSError:
            pass
        record_app_language(data_dir, launch_lang)
    return launch_lang


def resolve_app_language(
    raw: str | None = None,
    *,
    data_dir: str | Path | None = None,
    default: str = DEFAULT_LANGUAGE,
) -> str:
    """Resolve effective app UI language: explicit override > persisted client > env > default."""
    if explicit := normalize_app_language(raw):
        return explicit
    if data_dir is not None:
        path = _language_file(data_dir)
        key = str(path)
        try:
            sig = _stat_sig(path.stat())
            with _CACHE_LOCK:
                cached = _DISK_CACHE.get(key)
                if cached is not None and cached[0] == sig:
                    return cached[1]
            disk_val = normalize_app_language(path.read_text(encoding="utf-8"))
            if disk_val:
                with _CACHE_LOCK:
                    _DISK_CACHE[key] = (sig, disk_val)
                return disk_val
        except OSError:
            with _CACHE_LOCK:
                _DISK_CACHE.pop(key, None)
    if env_val := normalize_app_language(os.environ.get("MOMO_APP_LANGUAGE")):
        return env_val
    return normalize_app_language(default) or DEFAULT_LANGUAGE


def accept_language_header(lang: str | None = None, *, data_dir: str | Path | None = None) -> str:
    return _ACCEPT_LANGUAGE[resolve_app_language(lang, data_dir=data_dir)]


def briefing_heading(day: str, lang: str | None = None, *, data_dir: str | Path | None = None) -> str:
    resolved = resolve_app_language(lang, data_dir=data_dir)
    return _BRIEFING_HEADING_PREFIX[resolved] + day


def briefing_section_headings(lang: str | None = None, *, data_dir: str | Path | None = None) -> tuple[str, str, str]:
    """Return `(rhythm_heading, morning_pulse_heading, daytime_pulse_heading)` for `lang`."""
    resolved = resolve_app_language(lang, data_dir=data_dir)
    return _BRIEFING_SECTIONS[resolved]


def briefing_notice_labels(lang: str | None = None, *, data_dir: str | Path | None = None) -> tuple[str, str]:
    """Return `(notice_heading, evidence_prefix)` for `lang`."""
    resolved = resolve_app_language(lang, data_dir=data_dir)
    return _BRIEFING_NOTICE_LABELS[resolved]


def localized_push_fallback(kind: str, lang: str | None = None, *, data_dir: str | Path | None = None) -> str | None:
    resolved = resolve_app_language(lang, data_dir=data_dir)
    return _PUSH_FALLBACK_COPY.get(resolved, _PUSH_FALLBACK_COPY[DEFAULT_LANGUAGE]).get(kind)


def session_language_switch_note(lang: str | None = None, *, data_dir: str | Path | None = None) -> str:
    """Turn-level note injected when a warm session's active UI language changes (including back to zh-Hans)."""
    resolved = resolve_app_language(lang, data_dir=data_dir)
    if resolved == "zh-Hans":
        return (
            "[Output Language Requirement]\n"
            "The user's interface language is now Simplified Chinese. Reply in the same language as the "
            "user's message; default to natural Simplified Chinese for proactive updates, status notices, "
            "and `momo-choices` cards."
        )
    return prompt_language_directive(resolved).strip()


def prompt_language_directive(lang: str | None = None, *, data_dir: str | Path | None = None, scope: str = "general") -> str:
    """Return an explicit output-language directive for non-zh-Hans languages (empty for zh-Hans)."""
    resolved = resolve_app_language(lang, data_dir=data_dir)
    if resolved == "zh-Hans":
        return ""
    name = _INSTRUCTION_NAMES[resolved]
    if scope == "briefing":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write every `items[].headline`, `items[].detail`, "
            f"`items[].evidence`, and any fallback prose in natural, idiomatic {name} (overriding any Chinese "
            f"examples above). Keep JSON keys (`candidates`, `items`, `fact_a`, `fact_b`, `connection`, "
            f"`kill_reason`, `headline`, `detail`, `evidence`), proper nouns, and verbatim quotes intact."
        )
    if scope == "weekly_wrapped":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write the `===CHAT_INTRO===`, all visible HTML story copy, "
            f"slide titles, labels, share-card text, buttons, and `===LEDGER_JSON===` human descriptions in natural, "
            f"idiomatic {name} (overriding Chinese wording examples above). Keep the exact `===CHAT_INTRO===`, "
            f"`===LEDGER_JSON===`, `===HTML===` delimiters, JSON keys, CSS/JS tokens, proper nouns, and "
            f"`{{{{STICKER:...}}}}` / `{{{{AUDIO_CLIP:...}}}}` placeholders intact."
        )
    if scope == "interest_reading":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write `hook`, `reason`, and `topic_label` in natural, "
            f"idiomatic {name} (overriding the Chinese length/language examples above). Keep original article "
            f"`title`, URLs, proper nouns, and JSON schema keys intact."
        )
    if scope == "memory_review":
        rhythm_h, morning_h, _ = _BRIEFING_SECTIONS[resolved]
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write newly added memory summaries, journal notes, "
            f"and `BRIEFING.md` updates in natural {name} unless the user explicitly asked for another language. "
            f"When updating `BRIEFING.md`, use `{rhythm_h}` and `{morning_h}` as the section headings "
            f"(overriding the Chinese heading names above). Preserve existing managed markers "
            f"(`<!-- momo-fb:... -->`), verbatim transcript quotes, proper nouns, and file paths."
        )
    if scope == "recording_summary":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Keep the first line `ICON: <sf_symbol>` in exact ASCII "
            f"using one whitelisted SF Symbol name from above, and write the Markdown recording summary body "
            f"in concise, natural {name} (overriding the Chinese output instruction above). Keep proper nouns, "
            f"product/code identifiers, and verbatim quotes intact."
        )
    if scope == "today_todos":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write `title`, `detail`, `due`, `source`, and any "
            f"`completion_hints[].hint` in concise, natural {name} (overriding the Chinese wording/length "
            f"examples above). Keep JSON keys, `ref` values, proper nouns, and IDs intact."
        )
    if scope == "timeline_chapters":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write every `chapters[...][].title` in concise, "
            f"natural {name} (overriding the Chinese title example above). Keep JSON keys, IDs, timestamps, "
            f"and `split`/`merge`/`keep` decision enums intact."
        )
    if scope == "chat_feedback":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write each operation's `rule_text` in clear, concise "
            f"{name} (overriding the Chinese wording rule above). Keep JSON keys, `bucket_key`, `target_file`, "
            f"`category`, and enum values intact."
        )
    if scope == "proactive_triage":
        return (
            f"\n\n[Output Language Requirement]\n"
            f"The user's interface language is {name}. Write any user-facing `title`, `reply_text`, and "
            f"`choices` copy (`title`, `detail`, `label`, `reply`, `submit_label`, `dismiss_label`) in "
            f"warm, natural {name} (overriding Chinese wording instructions above). Keep the JSON schema, "
            f"`decision` enum, IDs, proper nouns, and tool parameters intact."
        )
    return (
        f"\n\n[Output Language Requirement]\n"
        f"The user's interface language is {name}. Reply in the same language as the user's message; "
        f"when the user's message does not specify a language or when sending proactive updates, status notices, "
        f"or `momo-choices` cards (`title`, `detail`, `label`, `reply`, `submit_label`, `dismiss_label`), "
        f"write in natural, idiomatic {name} instead of Simplified Chinese. Keep JSON keys, tool parameters, "
        f"proper nouns, verbatim quotes, code, and URLs intact."
    )
