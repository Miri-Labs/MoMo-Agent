"""Device-scoped notification outbox. No Agent work or network runs in its transactions."""
import asyncio, json, os, re, sqlite3, time, uuid
from contextlib import closing
from pathlib import Path
from urllib.parse import urlsplit
from aiohttp import ClientSession, ClientTimeout, web

TOPIC = 'com.momoagent.ios.beta'
PUBLIC_TOPIC = 'com.xiyee.momoagent.ios'
TOPICS = frozenset((TOPIC, 'com.momoagent.ios', PUBLIC_TOPIC))
DEFAULT_GATEWAY_URL = 'https://push.momoagent.im'
KINDS = {'final', 'failed', 'needs_input'}
MAX_PREVIEW_CHARS = 140
_CFG_KEYS = frozenset({'url', 'credential', 'environment', 'topic'})
_REQ_CFG_KEYS = frozenset({'url', 'credential', 'environment'})


def build_push_preview(text, limit=MAX_PREVIEW_CHARS):
    if not isinstance(text, str):
        return None
    s = re.sub(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]', ' ', text)
    s = re.sub(r'```[\s\S]*?```', ' ', s)
    s = re.sub(r'!\[([^\]]*)\]\([^)]+\)', r'\1', s)
    s = re.sub(r'\[([^\]]+)\]\([^)]+\)', r'\1', s)
    s = re.sub(r'(?m)^\s{0,3}(?:#{1,6}\s+|>\s+|[-*+]\s+)', '', s)
    s = re.sub(r'\s+', ' ', re.sub(r'[*_`~]+', '', s)).strip()
    if not s:
        return None
    return s if len(s) <= limit else s[: max(1, limit - 1)].rstrip() + '…'


def _validate_gateway_url(raw_url):
    cleaned = raw_url.rstrip('/')
    u = urlsplit(cleaned)
    if (u.scheme != 'https' and not (u.scheme == 'http' and u.hostname in ('127.0.0.1', 'localhost'))) or u.username or u.password or u.path not in ('', '/') or u.query or u.fragment:
        raise ValueError('Invalid notification gateway endpoint')
    return cleaned


def _write_private_json(path, value):
    path = Path(path)
    tmp = path.with_name(f'.{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp')
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as h:
            json.dump(value, h, sort_keys=True)
            h.write('\n')
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        os.chmod(path, 0o600)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


def _read_private_config(path: Path) -> dict:
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise ValueError('push-gateway.json must be private (0600)')
    return json.loads(path.read_text())


class GatewayProvider:
    def __init__(self, configuration, instance_id, *, config_path=None):
        self.instance_id = instance_id
        self.ready = self.supports_badge = False
        self._config_path = Path(config_path) if config_path else None
        self._enroll_backoff_until = 0.0
        self._apply_configuration(configuration)

    @classmethod
    def auto_enroll(cls, url, instance_id, config_path):
        p = cls.__new__(cls)
        p.url, p.credential, p.environment, p.topic = _validate_gateway_url(url), None, 'production', PUBLIC_TOPIC
        p.instance_id, p.ready, p.supports_badge = instance_id, False, False
        p._config_path, p._enroll_backoff_until = Path(config_path), 0.0
        return p

    def _apply_configuration(self, value):
        if not _REQ_CFG_KEYS <= set(value) or set(value) - _CFG_KEYS:
            raise ValueError('Invalid notification gateway configuration')
        url, cred, env, topic = _validate_gateway_url(value['url']), value['credential'], value['environment'], value.get('topic', TOPIC)
        if not isinstance(cred, str) or not re.fullmatch(r'[A-Za-z0-9_-]{40,160}', cred):
            raise ValueError('Invalid notification instance credential')
        if topic not in TOPICS:
            raise ValueError('Invalid push topic')
        if env not in ('development', 'production'):
            raise ValueError('Invalid push environment')
        self.url, self.credential, self.environment, self.topic = url, cred, env, topic

    async def _enroll(self):
        if self._config_path and self._config_path.exists():
            self._apply_configuration(_read_private_config(self._config_path))
            return True
        if time.time() < self._enroll_backoff_until:
            return False
        async with ClientSession(timeout=ClientTimeout(total=12), trust_env=True, headers={'User-Agent': 'MoMoAgent-Mac/1.0'}) as s:
            async with s.post(self.url + '/v1/enroll', json={'instance_id': self.instance_id}, allow_redirects=False) as r:
                if r.status in (403, 409):
                    self._enroll_backoff_until = time.time() + 3600
                    return False
                if r.status not in (200, 201):
                    return False
                enrolled = await r.json()
        cfg = {'url': self.url, 'credential': enrolled['credential'], 'environment': enrolled['environment'], 'topic': enrolled['topic']}
        self._apply_configuration(cfg)
        if self._config_path:
            _write_private_json(self._config_path, cfg)
        return True

    async def request(self, method, path, body=None):
        if not self.credential:
            return {'state': 'disabled'}
        async with ClientSession(timeout=ClientTimeout(total=12), trust_env=True, headers={'User-Agent': 'MoMoAgent-Mac/1.0'}) as s:
            async with s.request(method, self.url + path, json=body, headers={'Authorization': 'Bearer ' + self.credential}, allow_redirects=False) as r:
                if r.status == 429 or r.status >= 500:
                    return {'state': 'retry', 'retry_after': min(3600, max(1, int(r.headers.get('Retry-After', '30'))))}
                if r.status in (401, 403):
                    self.ready = self.supports_badge = False
                    return {'state': 'disabled'}
                return await r.json() if r.status in (200, 201) else {'state': 'disabled'}

    async def check(self):
        if self.credential is None and not await self._enroll():
            self.ready = self.supports_badge = False
            return False
        v = await self.request('GET', '/v1/status')
        self.ready = (v.get('configured') is True and v.get('instance_id') == self.instance_id
                      and v.get('topic') == self.topic and v.get('environment') == self.environment)
        self.supports_badge = self.ready and (v.get('badge') is True)
        return self.ready

    async def register(self, device):
        return await self.request('PUT', '/v1/devices/' + device['device_id'], {k: device[k] for k in ('token', 'revision', 'topic', 'environment', 'registered_at')})

    async def revoke(self, device):
        return await self.request('DELETE', '/v1/devices/' + device['device_id'], {'revision': device['revision']})

    async def send(self, delivery):
        return await self.request('POST', '/v1/notifications', delivery)


def load_provider(data, connection, *, default_url=None):
    path = Path(data) / 'push-gateway.json'
    if not path.exists():
        return GatewayProvider.auto_enroll(default_url, connection['instance_id'], path) if default_url else None
    return GatewayProvider(_read_private_config(path), connection['instance_id'], config_path=path)


class PushOutbox:
    def __init__(self, store, connection, pairing_path, provider=None, now=time.time, *, data_dir=None):
        self.store, self.db, self.connection = store, store.db, connection
        self.pairing_path, self.provider, self.now = Path(pairing_path), provider, now
        self.data_dir = Path(data_dir) if data_dir is not None else None
        self.next_check, self._wake, self._wake_loop = 0, None, None
        self.db.executescript('''
        CREATE TABLE IF NOT EXISTS push_seen(device TEXT NOT NULL,event_key TEXT NOT NULL,PRIMARY KEY(device,event_key));
        CREATE TABLE IF NOT EXISTS push_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS push_devices(device_id TEXT PRIMARY KEY, token TEXT NOT NULL,
          topic TEXT NOT NULL, environment TEXT NOT NULL, revision INTEGER NOT NULL, registered_at REAL NOT NULL,
          registration_id TEXT NOT NULL, enabled INTEGER NOT NULL, gateway_state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS push_events(event_key TEXT PRIMARY KEY, kind TEXT NOT NULL, payload TEXT NOT NULL,
          message_seq INTEGER, created_at REAL NOT NULL, expires REAL NOT NULL, active INTEGER NOT NULL DEFAULT 1, preview TEXT);
        CREATE TABLE IF NOT EXISTS notification_deliveries(delivery_id TEXT PRIMARY KEY, event_key TEXT NOT NULL,
          device_id TEXT NOT NULL, token_revision INTEGER NOT NULL, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
          next_attempt REAL NOT NULL DEFAULT 0, last_reason TEXT, UNIQUE(event_key,device_id));
        CREATE INDEX IF NOT EXISTS idx_notification_deliveries_device_state ON notification_deliveries(device_id, state);
        ''')
        if 'preview' not in {r[1] for r in self.db.execute('PRAGMA table_info(push_events)').fetchall()}:
            self.db.execute('ALTER TABLE push_events ADD COLUMN preview TEXT')

    def _signal_wake(self):
        if self._wake is not None and self._wake_loop is not None:
            try:
                if not self._wake_loop.is_closed():
                    self._wake_loop.call_soon_threadsafe(self._wake.set)
            except RuntimeError:
                pass

    def paired(self, ident):
        if not self.pairing_path.exists():
            return False
        try:
            with closing(sqlite3.connect(self.pairing_path.as_uri() + '?mode=ro', uri=True)) as db:
                return db.execute("SELECT 1 FROM devices WHERE id=? AND state='approved'", (ident,)).fetchone() is not None
        except sqlite3.Error:
            return False

    def status(self, device):
        row = self.db.execute('SELECT * FROM push_devices WHERE device_id=?', (device,)).fetchone()
        return dict(configured=bool(self.provider and self.provider.ready),
                    registered=bool(row and row['enabled'] and row['gateway_state'] == 'registered'),
                    enabled=bool(row and row['enabled']),
                    topic=self.provider.topic if self.provider else (row['topic'] if row else TOPIC),
                    environment=self.provider.environment if self.provider else None)

    def register(self, device, value):
        if not self.paired(device):
            raise web.HTTPForbidden()
        if set(value) != {'token', 'topic', 'environment', 'registration_id'} or value['topic'] not in TOPICS or value['environment'] not in ('development', 'production'):
            raise ValueError('Invalid push registration')
        if self.provider and value['environment'] != self.provider.environment:
            raise ValueError('Push signing environment mismatch')
        if self.provider and value['topic'] != self.provider.topic:
            raise ValueError('Push topic mismatch')
        uuid.UUID(value['registration_id'])
        token = value['token']
        if not isinstance(token, str) or not re.fullmatch(r'[0-9a-f]{32,512}', token):
            raise ValueError('Invalid device token')
        old = self.db.execute('SELECT * FROM push_devices WHERE device_id=?', (device,)).fetchone()
        if old and old['enabled'] and all(old[k] == value[k] for k in ('token', 'topic', 'environment', 'registration_id')):
            return self.status(device)
        rev = (old['revision'] + 1) if old else 1
        with self.db:
            self.db.execute('''INSERT INTO push_devices(device_id,token,topic,environment,revision,registered_at,registration_id,enabled,gateway_state)
              VALUES(?,?,?,?,?,?,?,1,'pending') ON CONFLICT(device_id) DO UPDATE SET token=excluded.token,topic=excluded.topic,
              environment=excluded.environment,revision=excluded.revision,registered_at=excluded.registered_at,
              registration_id=excluded.registration_id,enabled=1,gateway_state='pending',attempts=0,next_attempt=0''',
                            (device, token, value['topic'], value['environment'], rev, self.now(), value['registration_id']))
            self.db.execute("UPDATE notification_deliveries SET token_revision=? WHERE device_id=? AND state IN ('pending','retry')", (rev, device))
        self._signal_wake()
        return self.status(device)

    def revoke(self, device):
        with self.db:
            self.db.execute("UPDATE push_devices SET enabled=0,revision=revision+1,gateway_state='revoke_pending',next_attempt=0,attempts=0 WHERE device_id=? AND enabled=1", (device,))
            self.db.execute("UPDATE notification_deliveries SET state='disabled' WHERE device_id=? AND state IN ('pending','retry')", (device,))
        self._signal_wake()

    def briefing_alerts_enabled(self):
        pref = self.db.execute("SELECT value FROM push_meta WHERE key='briefing_alerts'").fetchone()
        return self.provider is not None and (pref is None or pref[0] != 'off')

    def emit(self, key, kind, *, run_id, message=None, control_id=None, generation=None, historical=False, preview=None):
        if kind not in KINDS:
            raise ValueError('Invalid event kind')
        payload = dict(v=1, kind=kind, instance_id=self.connection['instance_id'], assistant_id=self.connection['assistant_id'],
                       conversation_id=self.store.identity['id'], run_id=run_id)
        if message:
            payload['message_id'] = message['id']
        if control_id:
            payload.update(control_id=control_id, execution_generation=generation)
        raw_preview = preview if preview is not None else ((message.get('content') or message.get('text')) if isinstance(message, dict) else None)
        clean_preview = build_push_preview(raw_preview)
        if clean_preview is None:
            try:
                from app_language import localized_push_fallback, resolve_app_language
                lang = resolve_app_language(data_dir=self.data_dir)
                if lang != 'zh-Hans':
                    clean_preview = localized_push_fallback(kind, lang)
            except Exception:
                pass
        now = self.now()
        with self.db:
            created = self.db.execute(
                'INSERT OR IGNORE INTO push_events(event_key,kind,payload,message_seq,created_at,expires,active,preview) VALUES(?,?,?,?,?,?,?,?)',
                (key, kind, json.dumps(payload, sort_keys=True), message['seq'] if message else None, now, now + 86400, 0 if historical else 1, clean_preview),
            ).rowcount
            if not created or historical:
                return
            for dev in self.db.execute('SELECT * FROM push_devices WHERE enabled=1').fetchall():
                if not self.paired(dev['device_id']):
                    continue
                delivery_id = str(uuid.uuid5(uuid.NAMESPACE_URL, f"{self.connection['instance_id']}:{key}:{dev['device_id']}"))
                self.db.execute('INSERT OR IGNORE INTO notification_deliveries(delivery_id,event_key,device_id,token_revision,state) VALUES(?,?,?,?,?)',
                                (delivery_id, key, dev['device_id'], dev['revision'], 'pending' if self.provider else 'disabled'))
        self._signal_wake()

    def read(self, device, seq):
        with self.db:
            self.db.execute('INSERT INTO reads VALUES(?,?) ON CONFLICT(device) DO UPDATE SET through_seq=max(through_seq,excluded.through_seq)', (device, seq))

    def visible_controls(self, device, controls):
        if not isinstance(controls, list) or len(controls) > 100:
            raise ValueError('Invalid controls')
        keys = []
        for c in controls:
            if not isinstance(c, dict):
                raise ValueError('Invalid visible control')
            if set(c) == {'kind', 'run_id'} and c['kind'] == 'failed' and isinstance(c['run_id'], str):
                keys.append('failed:' + c['run_id'])
            elif set(c) == {'run_id', 'control_id', 'execution_generation'} and type(c['execution_generation']) is int:
                keys.append(f"control:{c['run_id']}:{c['execution_generation']}:{c['control_id']}")
            else:
                raise ValueError('Invalid visible control')
        if any(len(k) > 600 for k in keys):
            raise ValueError('Invalid locator')
        with self.db:
            for k in keys:
                self.db.execute('INSERT OR IGNORE INTO push_seen VALUES(?,?)', (device, k))

    def unread_badge_count(self, device):
        seen = self.db.execute('SELECT through_seq FROM reads WHERE device=?', (device,)).fetchone()
        if seen is not None:
            n = self.db.execute("SELECT count(*) FROM messages WHERE seq > ? AND role = 'assistant' AND source_session IS NULL", (seen[0],)).fetchone()[0]
        else:
            n = self.db.execute(
                """SELECT count(*) FROM notification_deliveries d JOIN push_events e ON e.event_key = d.event_key
                   WHERE d.device_id = ? AND d.state IN ('pending', 'retry', 'accepted')
                     AND e.active = 1 AND e.expires > ? AND e.message_seq IS NOT NULL""",
                (device, self.now()),
            ).fetchone()[0]
        return min(999, max(1, int(n)))

    def suppress(self, delivery):
        ev = self.db.execute('SELECT * FROM push_events WHERE event_key=?', (delivery['event_key'],)).fetchone()
        seen_key = 'failed:' + json.loads(ev['payload'])['run_id'] if ev['kind'] == 'failed' else ev['event_key']
        if self.db.execute('SELECT 1 FROM push_seen WHERE device=? AND event_key=?', (delivery['device_id'], seen_key)).fetchone() or not ev['active']:
            return 'suppressed'
        if ev['expires'] <= self.now():
            return 'expired'
        seen = self.db.execute('SELECT through_seq FROM reads WHERE device=?', (delivery['device_id'],)).fetchone()
        return 'suppressed' if (ev['message_seq'] is not None and seen and seen[0] >= ev['message_seq']) else None

    async def tick(self):
        for dev in self.db.execute('SELECT device_id FROM push_devices WHERE enabled=1').fetchall():
            if not self.paired(dev[0]):
                self.revoke(dev[0])
        if self.provider is None:
            return
        if self.now() >= self.next_check:
            self.next_check = self.now() + 60
            try:
                await self.provider.check()
            except Exception:
                self.provider.ready = False
                if hasattr(self.provider, 'supports_badge'):
                    self.provider.supports_badge = False
        if not self.provider.ready:
            return
        for saved in self.db.execute("SELECT * FROM push_devices WHERE gateway_state IN ('pending','revoke_pending') AND next_attempt<=? LIMIT 8", (self.now(),)).fetchall():
            dev = dict(saved)
            try:
                res = await asyncio.wait_for(self.provider.register(dev) if dev['enabled'] else self.provider.revoke(dev), 15)
            except Exception:
                res = {'state': 'retry'}
            st = res.get('state')
            nxt = ('registered' if dev['enabled'] else 'revoked') if st == 'accepted' else ('disabled' if st in ('disabled', 'invalid_device') else dev['gateway_state'])
            with self.db:
                self.db.execute('UPDATE push_devices SET gateway_state=?,attempts=attempts+1,next_attempt=? WHERE device_id=? AND revision=?',
                                (nxt, self.now() + max(min(3600, float(res.get('retry_after', 0))), min(3600, 2 ** min(10, dev['attempts'] + 1))), dev['device_id'], dev['revision']))
        for saved in self.db.execute("SELECT * FROM notification_deliveries WHERE state IN ('pending','retry') AND next_attempt<=? LIMIT 8", (self.now(),)).fetchall():
            d = dict(saved)
            dev = self.db.execute('SELECT * FROM push_devices WHERE device_id=?', (d['device_id'],)).fetchone()
            reason = self.suppress(d)
            if not dev or not dev['enabled'] or not self.paired(d['device_id']):
                reason = 'disabled'
            if reason:
                with self.db:
                    self.db.execute('UPDATE notification_deliveries SET state=? WHERE delivery_id=?', (reason, d['delivery_id']))
                continue
            if dev['gateway_state'] != 'registered':
                continue
            if dev['revision'] != d['token_revision']:
                with self.db:
                    self.db.execute('UPDATE notification_deliveries SET token_revision=? WHERE delivery_id=?', (dev['revision'], d['delivery_id']))
                d['token_revision'] = dev['revision']
            ev = self.db.execute('SELECT payload, preview FROM push_events WHERE event_key=?', (d['event_key'],)).fetchone()
            payload = {**json.loads(ev[0]), 'delivery_id': d['delivery_id']}
            req = dict(device_id=d['device_id'], revision=d['token_revision'], payload=payload)
            if ev[1]:
                req['preview'] = ev[1]
            if getattr(self.provider, 'supports_badge', False):
                req['badge'] = self.unread_badge_count(d['device_id'])
            try:
                res = await asyncio.wait_for(self.provider.send(req), 15)
            except Exception:
                res = {'state': 'retry'}
            st = res.get('state') if res.get('state') in ('accepted', 'invalid_device', 'disabled', 'retry') else 'retry'
            with self.db:
                cur = self.db.execute('SELECT * FROM push_devices WHERE device_id=?', (d['device_id'],)).fetchone()
                if not cur or cur['revision'] != d['token_revision']:
                    continue
                if not self.paired(d['device_id']):
                    self.revoke(d['device_id'])
                    continue
                self.db.execute("UPDATE notification_deliveries SET state=?,attempts=attempts+1,next_attempt=? WHERE delivery_id=? AND state IN ('pending','retry')",
                                ('invalid_token' if st == 'invalid_device' else st,
                                 self.now() + max(min(3600, float(res.get('retry_after', 0))), min(300, 2 ** min(8, d['attempts'] + 1))),
                                 d['delivery_id']))
                if st == 'invalid_device':
                    self.db.execute("UPDATE push_devices SET enabled=0,gateway_state='invalid_token' WHERE device_id=? AND revision=?", (d['device_id'], d['token_revision']))

    async def run(self):
        self._wake_loop, self._wake = asyncio.get_running_loop(), asyncio.Event()
        try:
            while True:
                self._wake.clear()
                try:
                    await self.tick()
                except asyncio.CancelledError:
                    raise
                except Exception:
                    pass
                try:
                    await asyncio.wait_for(self._wake.wait(), timeout=2)
                except TimeoutError:
                    pass
        finally:
            self._wake = self._wake_loop = None
