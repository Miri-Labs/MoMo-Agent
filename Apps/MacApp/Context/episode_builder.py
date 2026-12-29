"""Multi-stream Episode builder: fuses audio, screen, calendar, location, motion, and IM into unified timeline Episodes."""
from __future__ import annotations

import datetime as _dt
from pathlib import Path
from typing import Any, Sequence

from stream_store import CLOUD_EGRESS_ALLOWED, EgressPolicy, StreamEvent, StreamStore

EPISODE_MERGE_GAP_SECONDS = 300.0
PRIMARY_MODALITIES = frozenset({"audio", "screen", "calendar"})
COMPANION_MODALITIES = frozenset({"location", "motion", "im", "email", "doc", "chat"})


def _fmt_hm(ts: float, tz: _dt.tzinfo) -> str:
    return _dt.datetime.fromtimestamp(ts, tz).strftime("%H:%M")


def _episode_title(tracks: dict[str, list[StreamEvent]], start_at: float, end_at: float, tz: _dt.tzinfo) -> str:
    if tracks.get("calendar"):
        cal_title = tracks["calendar"][0].title.strip()
        if cal_title:
            return cal_title
    if tracks.get("audio"):
        aud = tracks["audio"][0]
        if aud.title and not aud.title.startswith("录音片段"):
            return aud.title
    if tracks.get("screen"):
        apps: list[str] = []
        for ev in tracks["screen"]:
            app_name = str(ev.facets.get("app_name") or ev.facets.get("app_bundle") or "").strip()
            if app_name and app_name not in apps:
                apps.append(app_name)
        if apps:
            return f"电脑工作 · {' / '.join(apps[:2])}"
    if tracks.get("location"):
        loc_title = tracks["location"][0].title.strip()
        if loc_title and loc_title != "到访地点":
            return f"在 {loc_title}"
    return f"活动片段 {_fmt_hm(start_at, tz)}–{_fmt_hm(end_at, tz)}"


def build_episodes(
    data_or_context_dir: str | Path,
    *,
    start_at: float,
    end_at: float,
    modalities: Sequence[str] | None = None,
    egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
    merge_gap_seconds: float = EPISODE_MERGE_GAP_SECONDS,
    tz: _dt.tzinfo | None = None,
) -> dict[str, Any]:
    """Build chronological multi-stream Episodes fusing overlapping & contiguous streams in `[start_at, end_at]`."""
    local_tz = tz or _dt.datetime.fromtimestamp(end_at).astimezone().tzinfo or _dt.timezone.utc
    with StreamStore(data_or_context_dir) as ss:
        page = ss.query_window(
            start_at,
            end_at,
            modalities=list(modalities) if modalities else None,
            egress_allowed=egress_allowed,
            limit=500,
            order="asc",
        )
    events: list[StreamEvent] = page["events"]
    if not events:
        return {"window": {"start": start_at, "end": end_at}, "episodes": [], "event_count": 0}

    primary = [ev for ev in events if ev.modality in PRIMARY_MODALITIES]
    companions = [ev for ev in events if ev.modality not in PRIMARY_MODALITIES]

    # Seed episode clusters from primary tracks (audio, screen, calendar); fall back to all events if none.
    seeds = primary if primary else events
    clusters: list[dict[str, Any]] = []
    for ev in seeds:
        if clusters and (ev.start_at - clusters[-1]["end_at"]) <= merge_gap_seconds:
            cur = clusters[-1]
            cur["end_at"] = max(cur["end_at"], ev.end_at)
            cur["events"].append(ev)
        else:
            clusters.append({"start_at": ev.start_at, "end_at": ev.end_at, "events": [ev]})

    # Attach overlapping companion tracks (location, motion, im, email, chat) to every overlapping episode.
    if primary and companions:
        unmatched: list[StreamEvent] = []
        for comp in companions:
            attached = False
            for cl in clusters:
                if comp.start_at <= cl["end_at"] + 60.0 and comp.end_at >= cl["start_at"] - 60.0:
                    cl["events"].append(comp)
                    attached = True
            if not attached:
                unmatched.append(comp)
        for ev in unmatched:
            clusters.append({"start_at": ev.start_at, "end_at": ev.end_at, "events": [ev]})
        clusters.sort(key=lambda c: (c["start_at"], c["end_at"]))

    episodes: list[dict[str, Any]] = []
    for idx, cl in enumerate(clusters):
        tracks: dict[str, list[StreamEvent]] = {}
        for ev in cl["events"]:
            tracks.setdefault(ev.modality, []).append(ev)
        s_ts = float(cl["start_at"])
        e_ts = float(cl["end_at"])
        serialized_tracks = {
            mod: [
                {
                    "id": ev.id,
                    "title": ev.title,
                    "start_at": ev.start_at,
                    "end_at": ev.end_at,
                    "start_local": _fmt_hm(ev.start_at, local_tz),
                    "end_local": _fmt_hm(ev.end_at, local_tz),
                    "boundary_complete": ev.boundary_complete,
                    "origin_ref": ev.origin_ref,
                    "preview": ev.text[:220],
                    "facets": ev.facets,
                }
                for ev in sorted(evs, key=lambda x: (x.start_at, x.id))
            ]
            for mod, evs in sorted(tracks.items())
        }
        episodes.append({
            "episode_id": f"ep:{int(s_ts)}:{idx}",
            "title": _episode_title(tracks, s_ts, e_ts, local_tz),
            "start_at": s_ts,
            "end_at": e_ts,
            "start_local": _fmt_hm(s_ts, local_tz),
            "end_local": _fmt_hm(e_ts, local_tz),
            "duration_minutes": round(max(0.0, e_ts - s_ts) / 60.0, 1),
            "modalities": sorted(tracks.keys()),
            "tracks": serialized_tracks,
        })

    return {
        "window": {"start": start_at, "end": end_at},
        "episodes": episodes,
        "event_count": len(events),
    }
