"""Relay identity & status holder for macOS native `NativeRelayHost` (`--native-relay`)."""
import hashlib
import json
import os
import re
import secrets
from pathlib import Path
from pairing_store import endpoint


class RelayTunnel:
    """Persists per-endpoint room secret (`0o600`) and mirrors state reported by `NativeRelayHost`."""

    def __init__(self, directory, port, url, registration_key='', *, _allow_loopback=False, native_managed=True):
        if not isinstance(url, str) or not (url.startswith('https://') or (_allow_loopback and url.startswith('http://127.0.0.1:'))):
            raise ValueError('Relay requires HTTPS')
        self.url = endpoint(url)
        if not isinstance(registration_key, str) or len(registration_key) > 4096 or any(ord(c) < 32 for c in registration_key):
            raise ValueError('Invalid registration key')
        self.registration_key = registration_key
        self.native_managed = bool(native_managed)
        self.port = port
        file = Path(directory) / ('relay-' + hashlib.sha256(self.url.encode()).hexdigest()[:24] + '.json')
        if file.exists():
            self.code = json.loads(file.read_text())['code']
            if not re.fullmatch(r'[A-Za-z0-9_-]{43}', self.code):
                raise ValueError('Invalid relay identity')
        else:
            self.code = secrets.token_urlsafe(32)
            with open(file, 'x', opener=lambda p, flags: os.open(p, flags, 0o600)) as out:
                json.dump({'code': self.code}, out)
        self.state = dict(
            state='stopped', endpoint=None, mode='relay', provider='alma-relay',
            error=None, configured_endpoint=self.url,
            reconnect_count=0, connected_since=None, active_rooms=0,
        )

    async def start(self):
        if self.state.get('state') in ('stopped', 'needs_setup'):
            self.state.update(state='starting', endpoint=None, error=None, connected_since=None, active_rooms=0)

    async def stop(self):
        self.state.update(state='stopped', endpoint=None, error=None, connected_since=None, active_rooms=0)

    async def wake(self):
        pass

    def report(self, body):
        """Accept live connection status reported by macOS `NativeRelayHost`."""
        st = body.get('state')
        if st not in ('stopped', 'starting', 'connected', 'reconnecting', 'needs_setup'):
            raise ValueError('Invalid relay state')
        ep = self.url if st in ('connected', 'reconnecting') else None
        err = str(body.get('error') or '')[:500] or None
        rc = body.get('reconnect_count')
        rooms = body.get('active_rooms')
        self.state.update(
            state=st,
            endpoint=ep,
            error=err,
            reconnect_count=int(rc) if rc is not None else int(self.state.get('reconnect_count', 0)),
            connected_since=body.get('connected_since'),
            active_rooms=int(rooms) if rooms is not None else 0,
        )
