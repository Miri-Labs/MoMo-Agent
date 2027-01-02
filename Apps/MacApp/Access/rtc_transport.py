"""Single authenticated HTTP route allowlist shared by AccessService and Relay."""
import re
from urllib.parse import parse_qs, urlsplit

_CTX_GET = {
    '/v1/status', '/v1/sources', '/v1/source', '/v1/source/delta',
    '/v1/memories', '/v1/memories/graph', '/v1/health', '/v1/phone-sources',
    '/v1/summaries', '/v1/summaries/completed', '/v1/device-telemetry', '/v1/situation',
    '/v1/connectors', '/v1/transcription/status', '/v1/speech/settings',
    '/v1/audio/chunks', '/v1/audio/stream', '/v1/audio/clip',
    '/v1/voiceprints/profiles', '/v1/voiceprints/guests',
}
_CTX_POST = {
    '/v1/recordings/search', '/v1/summaries/lookup', '/v1/sources',
    '/v1/memories/forget', '/v1/memories/dream', '/v1/speakers/ack',
    '/v1/health', '/v1/phone-sources', '/v1/summaries',
    '/v1/device-telemetry', '/v1/keyboard-diag', '/v1/transcription/retranscribe',
    '/v1/speech/settings', '/v1/speech/dictate',
    '/v1/audio/chunks', '/v1/audio/chunks/batch', '/v1/audio/chunks/batch-status',
    '/v1/voiceprints/profiles', '/v1/voiceprints/bind-transcript',
    '/v1/voiceprints/reject', '/v1/voiceprints/rematch',
    '/v1/voiceprints/guests/claim', '/v1/voiceprints/guests/dismiss',
}
_CTX_CONNECTOR_POST = {
    '/v1/connectors/email/key', '/v1/connectors/email/oauth/start',
    '/v1/connectors/email/oauth/check', '/v1/connectors/sync', '/v1/connectors/disconnect',
}
_DESKTOP_POST = {
    '/desktop/v1/request', '/desktop/v1/claim', '/desktop/v1/release',
    '/desktop/v1/heartbeat', '/desktop/v1/input', '/desktop/v1/frame-ack', '/desktop/v2/offer',
}
_BRIEFING_TODO_POST = {
    '/momo/v1/briefing/todos/confirm', '/momo/v1/briefing/todos/delegate',
    '/momo/v1/briefing/todos/toggle', '/momo/v1/briefing/todos/renew',
    '/momo/v1/briefing/todos/add', '/momo/v1/briefing/todos/dismiss',
    '/momo/v1/briefing/todos/refresh',
}
_CONV_POST = {
    '/messages', '/read', '/adopt', '/mode', '/push', '/push/revoke',
    '/push/visible', '/feedback', '/choices/respond', '/attachments',
}
_PREF_POST = {
    '/momo/v1/memories/learned-preferences/decide',
    '/momo/v1/memories/learned-preferences/edit',
    '/momo/v1/memories/learned-preferences/revoke',
}
_SPACE_POST = {
    '/momo/v1/space/star',
    '/momo/v1/space/notes',
    '/momo/v1/space/notes/delete',
}


def _single(query, key):
    vals = query.get(key)
    return vals[0] if vals and len(vals) == 1 else None


def _all_digits(query, allowed_keys):
    return set(query) <= allowed_keys and all(len(v) == 1 and v[0].isascii() and v[0].isdigit() for v in query.values())


def permitted_route(method, path):
    """One allowlist for direct HTTPS, Tailnet, and Relay; never an arbitrary proxy target."""
    if not isinstance(path, str) or len(path) > 8192 or any(ord(c) < 32 for c in path):
        return None
    parts = urlsplit(path)
    if parts.scheme or parts.netloc or parts.fragment or not parts.path.startswith('/'):
        return None
    p, qstr = parts.path, parts.query
    context = p.startswith('/context/')
    target = p[len('/context'):] if context else p
    with_q = target + ('?' + qstr if qstr else '')
    q = parse_qs(qstr, keep_blank_values=True) if qstr else {}

    if not context:
        if not qstr:
            if method == 'GET' and p == '/desktop/v1/frames': return p, False, True
            if (method == 'GET' and p in ('/desktop/v1/status', '/desktop/v1/frame')) or (method == 'POST' and p in _DESKTOP_POST):
                return p, False, False
            if (method == 'GET' and p == '/momo/v1/proactive') or (method == 'POST' and p in ('/momo/v1/proactive', '/momo/v1/proactive/ingest', '/momo/v1/briefing/regenerate', '/momo/v1/diagnostics/upload')):
                return p, False, False
            if method == 'POST' and p in _BRIEFING_TODO_POST: return p, False, False
            if (method == 'GET' and p == '/momo/v1/memories/learned-preferences') or (method == 'POST' and p in _PREF_POST):
                return p, False, False
            if (method in ('GET', 'POST') and p == '/momo/v1/profile/preferences') or (method == 'POST' and p in _SPACE_POST):
                return p, False, False
            if p.startswith('/momo/v1/scheduled-tasks'):
                suf = p.removeprefix('/momo/v1/scheduled-tasks')
                if (suf == '' and method == 'GET') or (method == 'POST' and re.fullmatch(r'/[A-Za-z0-9_-]{4,64}/(?:toggle|delete|run)', suf)):
                    return p, False, False
                return None
        if p == '/momo/v1/space':
            if method != 'GET' or not (set(q) <= {'limit', 'cursor'}):
                return None
            lim = _single(q, 'limit')
            cur = _single(q, 'cursor')
            lim_ok = ('limit' not in q) or (lim is not None and lim.isascii() and lim.isdigit() and 1 <= int(lim) <= 500)
            cur_ok = ('cursor' not in q) or (cur is not None and bool(re.fullmatch(r'[A-Za-z0-9_-]{1,360}', cur)))
            return (path, False, False) if (lim_ok and cur_ok) else None
        if not qstr and method == 'GET' and re.fullmatch(r'/momo/v1/space/thumb/[a-f0-9]{64}', p):
            return p, False, False
        if p == '/momo/v1/model/quota':
            ok = method == 'GET' and (not q or (set(q) == {'refresh'} and _single(q, 'refresh') in ('0', '1', 'true', 'false')))
            return (path, False, False) if ok else None
        if p == '/momo/v1/briefing/editions':
            lim = _single(q, 'limit')
            ok = method == 'GET' and (not q or (set(q) == {'limit'} and lim is not None and lim.isascii() and lim.isdigit() and 1 <= int(lim) <= 90))
            return (path, False, False) if ok else None
        if p == '/momo/v1/briefing/edition':
            day = _single(q, 'day')
            ok = method == 'GET' and (not q or (set(q) == {'day'} and day is not None and re.fullmatch(r'\d{4}-\d{2}-\d{2}', day)))
            return (path, False, False) if ok else None
        if p.startswith('/momo/v1/briefing/reading'):
            suf = p.removeprefix('/momo/v1/briefing/reading')
            day = _single(q, 'day')
            if method == 'GET' and suf == '' and (not q or (set(q) == {'day'} and day is not None and re.fullmatch(r'\d{4}-\d{2}-\d{2}', day))):
                return path, False, False
            if not qstr and ((method == 'POST' and suf in ('/refresh', '/feedback')) or (method == 'GET' and re.fullmatch(r'/image/[a-f0-9]{16,64}\.jpg', suf))):
                return p, False, False
            return None
        if method == 'GET' and re.fullmatch(r'/api/sessions/[A-Za-z0-9_-]+/messages', target):
            lim, off = q.get('limit', ['100'])[0], q.get('offset', ['0'])[0]
            ok = (set(q) <= {'limit', 'offset', 'order', 'include_compacted'} and all(len(v) == 1 for v in q.values())
                  and q.get('order', ['latest'])[0] in ('oldest', 'latest') and q.get('include_compacted', ['true']) == ['true']
                  and lim.isascii() and lim.isdigit() and 1 <= int(lim) <= 100 and off.isascii() and off.isdigit())
            return (path, False, False) if ok else None
        if target.startswith('/momo/v1/conversation'):
            suf = target[len('/momo/v1/conversation'):]
            if not qstr:
                if (method == 'GET' and (suf in ('', '/push', '/mode') or (re.fullmatch(r'/work/[A-Za-z0-9_%:-]+', suf) and '..' not in suf))) or (
                    method in ('GET', 'HEAD') and re.fullmatch(r'/attachments/[a-f0-9]{64}', suf)
                ) or (
                    method == 'POST' and (suf in _CONV_POST or (re.fullmatch(r'/work/[A-Za-z0-9_%:-]+/(cancel|report-retry|retry|dismiss-attention|dismiss|restore|message)', suf) and '..' not in suf))
                ):
                    return path, False, False
            if method == 'GET' and suf == '/feedback':
                aft, lim = _single(q, 'after_ts'), _single(q, 'limit')
                ok = (set(q) <= {'after_ts', 'limit'}
                      and ('after_ts' not in q or (aft is not None and re.fullmatch(r'\d+(?:\.\d+)?', aft)))
                      and ('limit' not in q or (lim is not None and lim.isascii() and lim.isdigit() and 1 <= int(lim) <= 1000)))
                return (path, False, False) if ok else None
            if method == 'GET' and suf == '/snapshot':
                if not qstr or _all_digits(q, {'runs_before'}) or _all_digits(q, {'after_seq'}):
                    return path, False, False
            if method == 'GET' and suf == '/works' and _all_digits(q, {'limit'}): return path, False, False
            if method == 'GET' and suf == '/runs' and _all_digits(q, {'after', 'limit'}): return path, False, False
            if method == 'GET' and suf in ('/messages', '/events') and not {'after', 'before'} <= set(q) and _all_digits(q, {'after', 'before', 'limit'}):
                return path, False, False
            if method == 'GET' and suf == '/subscribe':
                aft = _single(q, 'after')
                if 'after' in q and set(q) <= {'after', 'domains'} and aft is not None and aft.isascii() and aft.isdigit() and ('domains' not in q or q['domains'] == ['1']):
                    return path, False, True
            return None
        if method == 'GET' and re.fullmatch(r'/v1/runs/[A-Za-z0-9_-]+/events', target):
            return with_q, False, True
        if (method == 'GET' and re.fullmatch(r'/v1/(capabilities|runs/[A-Za-z0-9_-]+)', target)) or (
            method == 'POST' and re.fullmatch(r'/v1/runs(?:/[A-Za-z0-9_-]+/(?:stop|approval|clarify|resolve-unknown))?', target)
        ):
            return with_q, False, False
        return None

    # Context routes (`/context/...`)
    if target.startswith('/v1/life-illustrations/'):
        suf = target.removeprefix('/v1/life-illustrations/')
        ok = (not qstr and ((method == 'GET' and (suf == 'settings' or re.fullmatch(r'assets/[a-f0-9]{64}', suf)))
                            or (method == 'POST' and suf in ('settings', 'delete', 'retry', 'regenerate')))
              or (method == 'GET' and suf == 'manifest' and _all_digits(q, {'cursor', 'limit'})))
        return (with_q, True, False) if ok else None
    if target.startswith('/v1/connectors'):
        ok = not qstr and ((method == 'GET' and target == '/v1/connectors') or (method == 'POST' and target in _CTX_CONNECTOR_POST))
        return (target, True, False) if ok else None
    if target == '/v1/timeline-day-context':
        lim = _single(q, 'limit')
        ok = (method == 'POST' and not qstr) or (method == 'GET' and (not qstr or (set(q) == {'limit'} and lim is not None and lim.isascii() and lim.isdigit() and 1 <= int(lim) <= 400)))
        return (with_q, True, False) if ok else None
    if target.startswith('/v1/voiceprints/'):
        suf = target.removeprefix('/v1/voiceprints/')
        if (method in ('GET', 'PATCH', 'DELETE') and re.fullmatch(r'profiles/[A-Za-z0-9_-]+', suf)) or (
            method == 'POST' and re.fullmatch(r'profiles/[A-Za-z0-9_-]+/samples', suf)
        ) or (method == 'DELETE' and re.fullmatch(r'profiles/[A-Za-z0-9_-]+/samples/[A-Za-z0-9_-]+', suf)) or (
            method == 'GET' and re.fullmatch(r'profiles/[A-Za-z0-9_-]+/samples/[A-Za-z0-9_-]+/audio', suf)
        ):
            return with_q, True, False
    if (method == 'GET' and target in _CTX_GET) or (method == 'POST' and target in _CTX_POST) or (method == 'PATCH' and target in ('/v1/speech/settings', '/v1/speech/dictate')):
        return with_q, True, False
    return None
