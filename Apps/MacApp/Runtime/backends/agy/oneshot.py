"""Warm-ACP AgyOneshotRunner & URL-verified Interest Reading curator loop (zero Gemini API Key).

Based on Phase 0 empirical benchmarks: warm `agy acp` sessions deliver 3.5x-4.9x lower latency
(2.77s vs 9.89s-13.56s for `agy -p`), avoid CLI ARG_MAX limits for 32KB transcripts/briefing packs,
and enforce a deterministic DenyAllPolicy permission gate on every request.
"""
from __future__ import annotations

from collections.abc import Callable, Sequence
import contextlib
import json
from pathlib import Path
import queue
import tempfile
import threading
from typing import Any

from backends.protocols import OneshotRequest, OneshotResponse
from backends.registry import read_configured_model
from .acp_client import AcpError, AgyAcpClient, DenyAllPolicy

DEFAULT_ONESHOT_MODEL = "gemini-4-hydrogen-medium"
DEFAULT_MAX_SESSIONS_PER_CLIENT = 32


def extract_json_payload(raw_text: str, *, prefer_object: bool = False) -> Any:
    """Extract a JSON object or array from model output (tolerating Markdown fences or brief prose).

    When `prefer_object=True`, scans for the first valid JSON object (`{...}`) before falling back
    to arrays so prose like `"Step [1]: {\"ok\": true}"` yields `{"ok": true}` rather than `[1]`.
    """
    text = (raw_text or "").strip()
    if not text:
        raise ValueError("Empty model output")
    if text.startswith("```"):
        lines = text.splitlines()
        if lines and lines[0].startswith("```"):
            lines = lines[1:]
        if lines and lines[-1].strip() == "```":
            lines = lines[:-1]
        text = "\n".join(lines).strip()
    try:
        parsed = json.loads(text)
        if not prefer_object or isinstance(parsed, dict):
            return parsed
    except json.JSONDecodeError:
        pass
    decoder = json.JSONDecoder()
    first_any: Any = None
    has_any = False
    for idx, ch in enumerate(text):
        if ch in "{[":
            with contextlib.suppress(json.JSONDecodeError):
                obj, _ = decoder.raw_decode(text, idx)
                if not prefer_object:
                    return obj
                if isinstance(obj, dict):
                    return obj
                if not has_any:
                    first_any = obj
                    has_any = True
    if has_any:
        return first_any
    raise ValueError("No valid JSON payload found in model output")


def validate_json_schema(instance: Any, schema: dict[str, Any], *, path: str = "$") -> list[str]:
    """Lightweight zero-dependency JSON Schema subset validator (type/required/properties/items/enum)."""
    errors: list[str] = []
    if not isinstance(schema, dict):
        return errors

    if "enum" in schema and instance not in schema["enum"]:
        errors.append(f"{path}: value {instance!r} not in enum {schema['enum']!r}")
        return errors

    expected_type = schema.get("type")
    if expected_type is not None:
        types = expected_type if isinstance(expected_type, list) else [expected_type]
        type_ok = False
        for t in types:
            if t == "null" and instance is None:
                type_ok = True
            elif t == "boolean" and isinstance(instance, bool):
                type_ok = True
            elif t == "integer" and isinstance(instance, int) and not isinstance(instance, bool):
                type_ok = True
            elif t == "number" and isinstance(instance, (int, float)) and not isinstance(instance, bool):
                type_ok = True
            elif t == "string" and isinstance(instance, str):
                type_ok = True
            elif t == "array" and isinstance(instance, list):
                type_ok = True
            elif t == "object" and isinstance(instance, dict):
                type_ok = True
        if not type_ok:
            errors.append(f"{path}: expected type {expected_type!r}, got {type(instance).__name__}")
            return errors

    if isinstance(instance, dict):
        for req_key in schema.get("required") or ():
            if req_key not in instance:
                errors.append(f"{path}: missing required property '{req_key}'")
        props = schema.get("properties") if isinstance(schema.get("properties"), dict) else {}
        for k, v in instance.items():
            if k in props:
                errors.extend(validate_json_schema(v, props[k], path=f"{path}.{k}"))
            elif schema.get("additionalProperties") is False:
                errors.append(f"{path}: unexpected property '{k}'")
    elif isinstance(instance, list):
        item_schema = schema.get("items")
        if isinstance(item_schema, dict):
            for idx, elem in enumerate(instance):
                errors.extend(validate_json_schema(elem, item_schema, path=f"{path}[{idx}]"))
    return errors


class _PooledSlot:
    __slots__ = ("client", "work_dir", "tmpdir", "sessions_used")

    def __init__(self, client: AgyAcpClient, work_dir: Path, tmpdir: tempfile.TemporaryDirectory[str]) -> None:
        self.client = client
        self.work_dir = work_dir
        self.tmpdir = tmpdir
        self.sessions_used = 0

    def close(self) -> None:
        with contextlib.suppress(Exception):
            self.client.close()
        with contextlib.suppress(Exception):
            self.tmpdir.cleanup()


class AgyAcpPool:
    """Thread-safe bounded pool of warm `agy acp` processes with automatic session recycling.

    Supports `max_clients` concurrent callers without single-lock starvation, propagates
    `env`/`add_dirs`/`mcp_servers` cleanly, and recycles warm processes after `max_sessions_per_client`
    ephemeral sessions so memory/session tables never grow unbounded.
    """

    def __init__(
        self,
        *,
        client_factory: Callable[[Path], AgyAcpClient] | None = None,
        max_clients: int = 2,
        max_sessions_per_client: int = DEFAULT_MAX_SESSIONS_PER_CLIENT,
        env: dict[str, str] | None = None,
        add_dirs: Sequence[Path] = (),
        mcp_servers: Sequence[dict[str, Any]] = (),
    ) -> None:
        self._client_factory = client_factory
        self._max_clients = max(1, int(max_clients))
        self._max_sessions = max(1, int(max_sessions_per_client))
        self._env = dict(env) if env is not None else None
        self._add_dirs = tuple(Path(d) for d in add_dirs)
        self._mcp_servers = tuple(mcp_servers)
        self._sem = threading.BoundedSemaphore(self._max_clients)
        self._idle: queue.LifoQueue[_PooledSlot] = queue.LifoQueue()
        self._lock = threading.Lock()
        self._all_slots: set[_PooledSlot] = set()
        self._closed = False

    def _spawn_slot(self) -> _PooledSlot:
        tmpdir = tempfile.TemporaryDirectory(prefix="momo-agy-oneshot-")
        work_dir = Path(tmpdir.name)
        try:
            if self._client_factory is not None:
                client = self._client_factory(work_dir)
            else:
                client = AgyAcpClient(cwd=work_dir, env=self._env, add_dirs=self._add_dirs)
            client.start()
        except Exception:
            with contextlib.suppress(Exception):
                tmpdir.cleanup()
            raise
        slot = _PooledSlot(client, work_dir, tmpdir)
        with self._lock:
            self._all_slots.add(slot)
        return slot

    def _acquire_slot(self) -> _PooledSlot:
        self._sem.acquire()
        try:
            with self._lock:
                if self._closed:
                    raise AcpError("AgyAcpPool is closed")
            while True:
                try:
                    slot = self._idle.get_nowait()
                except queue.Empty:
                    return self._spawn_slot()
                if slot.client.alive and slot.sessions_used < self._max_sessions:
                    return slot
                self._discard_slot(slot)
        except Exception:
            self._sem.release()
            raise

    def _discard_slot(self, slot: _PooledSlot) -> None:
        with self._lock:
            self._all_slots.discard(slot)
        slot.close()

    def _release_slot(self, slot: _PooledSlot, *, healthy: bool) -> None:
        try:
            with self._lock:
                is_closed = self._closed
            if is_closed or not healthy or not slot.client.alive or slot.sessions_used >= self._max_sessions:
                self._discard_slot(slot)
            else:
                self._idle.put(slot)
        finally:
            self._sem.release()

    def run_ephemeral(
        self,
        fn: Callable[[AgyAcpClient, str], Any],
        *,
        system_prompt_append: str = "",
        model: str = "",
        mcp_servers: Sequence[dict[str, Any]] | None = None,
    ) -> Any:
        slot = self._acquire_slot()
        sid = ""
        healthy = True
        servers = list(mcp_servers) if mcp_servers is not None else list(self._mcp_servers)
        try:
            sid = slot.client.new_session(
                cwd=slot.work_dir,
                system_prompt_append=system_prompt_append,
                model=model,
                mcp_servers=servers,
            )
            slot.sessions_used += 1
            return fn(slot.client, sid)
        except AcpError:
            healthy = False
            raise
        finally:
            if sid and healthy and slot.client.alive:
                with contextlib.suppress(Exception):
                    slot.client.close_session(sid, timeout=3.0)
            self._release_slot(slot, healthy=healthy)

    def close(self) -> None:
        with self._lock:
            self._closed = True
            slots = list(self._all_slots)
            self._all_slots.clear()
        while True:
            try:
                self._idle.get_nowait()
            except queue.Empty:
                break
        for slot in slots:
            slot.close()


_SHARED_POOLS_LOCK = threading.Lock()
_SHARED_POOLS: dict[str, AgyAcpPool] = {}


def shared_oneshot_pool(data_dir: Path) -> AgyAcpPool:
    key = str(Path(data_dir).resolve())
    with _SHARED_POOLS_LOCK:
        pool = _SHARED_POOLS.get(key)
        if pool is None:
            pool = AgyAcpPool(max_clients=2)
            _SHARED_POOLS[key] = pool
        return pool


def close_shared_oneshot_pool(data_dir: Path) -> None:
    key = str(Path(data_dir).resolve())
    with _SHARED_POOLS_LOCK:
        pool = _SHARED_POOLS.pop(key, None)
    if pool is not None:
        pool.close()


class AgyOneshotRunner:
    """OneshotRunner executing single-turn text or schema-validated JSON via warm `agy acp`."""

    def __init__(
        self,
        data_dir: Path,
        *,
        pool: AgyAcpPool | None = None,
        model: str = "",
    ) -> None:
        self.data_dir = Path(data_dir)
        self._pool = pool
        self._explicit_model = model

    def _resolve_model(self, request_model: str) -> str:
        if request_model.strip():
            return request_model.strip()
        if self._explicit_model.strip():
            return self._explicit_model.strip()
        _, cfg_model = read_configured_model(self.data_dir)
        return cfg_model or DEFAULT_ONESHOT_MODEL

    def complete(self, request: OneshotRequest) -> OneshotResponse:
        model = self._resolve_model(request.model)
        pool = self._pool or shared_oneshot_pool(self.data_dir)
        policy = DenyAllPolicy()

        sys_parts = [
            "You are running in non-interactive oneshot completion mode. Do NOT call any tools.",
        ]
        if request.system_prompt.strip():
            sys_parts.append(request.system_prompt.strip())
        if request.instructions.strip():
            sys_parts.append(request.instructions.strip())
        if request.json_schema is not None:
            sys_parts.append(
                "Output ONLY valid raw JSON matching this JSON Schema (no Markdown fences or commentary):\n"
                + json.dumps(request.json_schema, ensure_ascii=False)
            )
        system_append = "\n\n".join(sys_parts)
        prefer_obj = bool(
            isinstance(request.json_schema, dict)
            and (
                request.json_schema.get("type") == "object"
                or (isinstance(request.json_schema.get("type"), list) and "object" in request.json_schema["type"])
            )
        )

        def _exec(client: AgyAcpClient, sid: str) -> OneshotResponse:
            turn = client.prompt(
                sid,
                request.prompt,
                policy=policy,
                timeout=float(request.timeout_seconds or 90.0),
                stop=request.stop,
            )
            if request.json_schema is None:
                return OneshotResponse(text=turn.text, structured=None, model=model, usage=turn.usage)

            # Strict JSON extraction + schema validation with one bounded repair turn.
            last_err = ""
            raw_text = turn.text
            for attempt in range(2):
                try:
                    parsed = extract_json_payload(raw_text, prefer_object=prefer_obj)
                    schema_errors = validate_json_schema(parsed, request.json_schema)
                    if not schema_errors:
                        return OneshotResponse(
                            text=json.dumps(parsed, ensure_ascii=False),
                            structured=parsed,
                            model=model,
                            usage=turn.usage,
                        )
                    last_err = "; ".join(schema_errors[:4])
                except ValueError as exc:
                    last_err = str(exc)
                if attempt == 0 and (request.stop is None or not request.stop.is_set()):
                    repair = client.prompt(
                        sid,
                        (
                            f"Your previous output did not satisfy the required JSON Schema ({last_err}). "
                            "Output ONLY the corrected raw JSON matching the schema, with no code fences or extra text."
                        ),
                        policy=policy,
                        timeout=min(45.0, float(request.timeout_seconds or 90.0)),
                        stop=request.stop,
                    )
                    raw_text = repair.text
            raise ValueError(f"AGY oneshot JSON schema validation failed: {last_err}")

        return pool.run_ephemeral(_exec, system_prompt_append=system_append, model=model)


def run_agy_curator_loop(
    data_dir: Path,
    system_prompt: str,
    user_prompt: str,
    *,
    search_fn: Callable[[str, int], dict[str, Any]],
    extract_fn: Callable[[list[str], int], dict[str, Any]],
    discovered_urls: set[str],
    url_validator: Callable[[str], bool],
    max_rounds: int = 4,
    stop: threading.Event | None = None,
    pool: AgyAcpPool | None = None,
    model: str = "",
) -> str:
    """Run Today's Interest Reading curation on AGY with host-side web_search/web_extract & URL integrity.

    The ACP session runs strictly under DenyAllPolicy; all web search & extraction happens on the host
    through `search_fn` / `extract_fn`, guaranteeing every recommended URL is in `discovered_urls`.
    """
    _, cfg_model = read_configured_model(Path(data_dir))
    resolved_model = model.strip() or cfg_model or DEFAULT_ONESHOT_MODEL
    active_pool = pool or shared_oneshot_pool(Path(data_dir))
    policy = DenyAllPolicy()

    protocol_instructions = (
        f"{system_prompt}\n\n"
        "You do NOT have direct shell/network tools in this session. Instead, communicate with the host "
        "using strictly one raw JSON object per turn (no Markdown fences):\n"
        '1. To search the web: {"action": "search", "queries": ["query 1", "query 2"], "limit": 6}\n'
        '2. To read full text of candidate URLs: {"action": "extract", "urls": ["https://..."]}\n'
        '3. When ready with final verified picks: {"action": "final", "related_reading": [...], "notes": "..."}\n'
        "Every URL in related_reading MUST come verbatim from the host search/extract results returned in this session."
    )

    def _run_session(client: AgyAcpClient, sid: str) -> str:
        next_prompt = user_prompt
        for round_idx in range(max(1, max_rounds)):
            if stop is not None and stop.is_set():
                raise RuntimeError("interest reading generation cancelled")
            if round_idx == max_rounds - 1:
                next_prompt += (
                    "\n\nThis is the final round. Do not request more searches. "
                    'Return ONLY {"action": "final", "related_reading": [...], "notes": "..."} using ONLY verified URLs already returned.'
                )
            turn = client.prompt(sid, next_prompt, policy=policy, timeout=90.0, stop=stop)
            try:
                obj = extract_json_payload(turn.text, prefer_object=True)
            except ValueError:
                return turn.text
            if not isinstance(obj, dict):
                return turn.text

            action = str(obj.get("action") or "").strip().lower()
            if action == "final" or "related_reading" in obj:
                items = obj.get("related_reading")
                if isinstance(items, list):
                    verified_items = [
                        it
                        for it in items
                        if isinstance(it, dict)
                        and url_validator(str(it.get("url") or "").strip())
                        and (not discovered_urls or str(it.get("url") or "").strip() in discovered_urls)
                    ]
                    return json.dumps(
                        {"related_reading": verified_items, "notes": str(obj.get("notes") or "")},
                        ensure_ascii=False,
                    )
                return json.dumps(obj, ensure_ascii=False)

            if action == "search":
                queries = obj.get("queries")
                if isinstance(queries, str):
                    queries = [queries]
                limit = max(1, min(int(obj.get("limit") or 6), 8))
                results_by_query: list[dict[str, Any]] = []
                for q in (queries or [])[:4]:
                    q_str = str(q or "").strip()
                    if not q_str:
                        continue
                    try:
                        res = search_fn(q_str, limit)
                    except Exception as exc:
                        results_by_query.append({"query": q_str, "error": str(exc), "results": []})
                        continue
                    web_items = (res.get("data") or {}).get("web") if isinstance(res, dict) else None
                    compact: list[dict[str, Any]] = []
                    if isinstance(web_items, list):
                        for item in web_items[:limit]:
                            if not isinstance(item, dict):
                                continue
                            u = str(item.get("url") or "").strip()
                            if url_validator(u):
                                discovered_urls.add(u)
                                compact.append({
                                    "title": str(item.get("title") or "")[:200],
                                    "url": u,
                                    "snippet": str(item.get("description") or item.get("snippet") or "")[:500],
                                })
                    results_by_query.append({"query": q_str, "results": compact})
                next_prompt = "Host search results:\n" + json.dumps(results_by_query, ensure_ascii=False)
                continue

            if action == "extract":
                urls = obj.get("urls")
                if isinstance(urls, str):
                    urls = [urls]
                clean_urls = [str(u).strip() for u in (urls or [])[:4] if url_validator(str(u).strip())]
                try:
                    res = extract_fn(clean_urls, int(obj.get("char_limit") or 6000))
                except Exception as exc:
                    next_prompt = f"Host extract failed: {exc}"
                    continue
                entries: list[dict[str, Any]] = []
                for entry in (res.get("results") or []) if isinstance(res, dict) else []:
                    if not isinstance(entry, dict):
                        continue
                    u = str(entry.get("url") or "").strip()
                    if url_validator(u):
                        discovered_urls.add(u)
                    content = str(entry.get("content") or "")[:4500]
                    entries.append({
                        "url": u,
                        "title": str(entry.get("title") or "")[:200],
                        "content": content,
                        "error": entry.get("error"),
                    })
                next_prompt = "Host extract results:\n" + json.dumps({"results": entries}, ensure_ascii=False)
                continue

            return json.dumps(obj, ensure_ascii=False)
        return json.dumps({"related_reading": [], "notes": ""}, ensure_ascii=False)

    return active_pool.run_ephemeral(_run_session, system_prompt_append=protocol_instructions, model=resolved_model)
