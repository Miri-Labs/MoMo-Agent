"""Durable conversation cursor; notifications wake readers but never carry truth."""
import asyncio, json
from aiohttp import web


class ConversationEvents:
    def __init__(self, db, conversation_id):
        self.db, self.conversation_id = db, conversation_id
        self.listeners, self.ephemeral_listeners, self._closing = set(), {}, False
        db.executescript('''
        CREATE TABLE IF NOT EXISTS conversation_events(cursor INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, payload TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS conversation_event_state(key TEXT PRIMARY KEY, payload TEXT NOT NULL);
        ''')

    @property
    def cursor(self):
        return self.db.execute('SELECT coalesce(max(cursor),0) FROM conversation_events').fetchone()[0]

    def append(self, kind, payload):
        self.db.execute('INSERT INTO conversation_events(kind,payload) VALUES(?,?)',
                        (kind, json.dumps(payload, ensure_ascii=False, separators=(',', ':'))))
        for listener in self.listeners:
            listener.set()

    def publish(self, kind, payload):
        with self.db:
            self.append(kind, payload)
            ev = payload.get('run_event', {})
            if kind == 'run.event' and ev.get('event') in ('run.completed', 'run.failed', 'run.cancelled', 'run.interrupted'):
                self.db.execute(
                    "DELETE FROM conversation_events WHERE kind='run.event' AND json_extract(payload,'$.run_event.run_id')=? "
                    "AND json_extract(payload,'$.run_event.event') IN ('message.delta','message.interim','replay.truncated')",
                    (ev['run_id'],),
                )

    def changed(self, key, kind, payload):
        encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(',', ':'))
        prev = self.db.execute('SELECT payload FROM conversation_event_state WHERE key=?', (key,)).fetchone()
        if prev and prev[0] == encoded:
            return
        with self.db:
            self.db.execute('INSERT OR REPLACE INTO conversation_event_state VALUES(?,?)', (key, encoded))
            self.append(kind, payload)

    def after(self, cursor, limit=100, *, max_payload_bytes=6 * 1024 * 1024):
        result, size = [], 0
        rows = self.db.execute('SELECT * FROM conversation_events WHERE cursor>? ORDER BY cursor LIMIT ?', (cursor, limit))
        try:
            for row in rows:
                payload = row['payload']
                n = len(payload.encode())
                if result and size + n > max_payload_bytes:
                    break
                size += n
                value = dict(conversation_id=self.conversation_id, cursor=row['cursor'], kind=row['kind'], **json.loads(payload))
                if 'run_event' in value:
                    value['run_event']['seq'] = row['cursor']
                result.append(value)
        finally:
            rows.close()
        return result

    def publish_ephemeral(self, kind, payload):
        event = dict(conversation_id=self.conversation_id, kind=kind, **payload)
        for wake, queue in list(self.ephemeral_listeners.items()):
            if len(queue) < 64:
                queue.append(event)
            wake.set()

    def close(self):
        self._closing = True
        for listener in list(self.listeners):
            listener.set()

    async def subscribe(self, request, authorized, heartbeat=10, write_timeout=15.0):
        keys = set(request.query)
        if 'after' not in keys or not keys <= {'after', 'domains'} or len(request.query.getall('after')) != 1:
            raise web.HTTPBadRequest(reason='Invalid event cursor')
        include_domains = 'domains' in keys
        if include_domains and request.query.getall('domains') != ['1']:
            raise web.HTTPBadRequest(reason='Invalid domains option')
        try:
            cursor = int(request.query['after'])
        except ValueError:
            raise web.HTTPBadRequest(reason='Invalid event cursor')
        if not 0 <= cursor <= self.cursor:
            raise web.HTTPConflict(reason='event_cursor_invalid')

        response = web.StreamResponse(headers={'Content-Type': 'text/event-stream', 'Cache-Control': 'no-store', 'X-Accel-Buffering': 'no'})
        wake, ephemeral_queue = asyncio.Event(), []
        self.listeners.add(wake)
        if include_domains:
            self.ephemeral_listeners[wake] = ephemeral_queue

        async def send(value):
            if not authorized():
                raise ConnectionError('Subscription revoked')
            encoded = ('data: ' + json.dumps(value, ensure_ascii=False, separators=(',', ':')) + '\n\n').encode()
            for offset in range(0, len(encoded), 64 * 1024):
                async with asyncio.timeout(write_timeout):
                    await response.write(encoded[offset:offset + 64 * 1024])

        try:
            await response.prepare(request)
            if self._closing:
                return response
            await send(dict(conversation_id=self.conversation_id, kind='ready', head_cursor=self.cursor))
            while not self._closing:
                wake.clear()
                if batch := self.after(cursor):
                    for value in batch:
                        await send(value)
                        cursor = value['cursor']
                    continue
                if ephemeral_queue:
                    pending = list(ephemeral_queue)
                    ephemeral_queue.clear()
                    for value in pending:
                        await send(value)
                    continue
                if self._closing:
                    break
                try:
                    await asyncio.wait_for(wake.wait(), heartbeat)
                except TimeoutError:
                    if self._closing:
                        break
                    await send(dict(conversation_id=self.conversation_id, kind='heartbeat'))
        except (ConnectionError, TimeoutError):
            response.force_close()
        finally:
            self.listeners.discard(wake)
            self.ephemeral_listeners.pop(wake, None)
        return response
