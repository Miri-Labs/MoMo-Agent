/**
 * Stateless blind end-to-end encrypted WebSocket relay on Cloudflare Workers + Durable Objects.
 *
 * Each Mac agent's sha256(routingToken) maps to a dedicated Durable Object room router.
 * All client traffic enters via /c/<routingToken>/__alma_e2e__ and carries opaque
 * P-256 ECDH + AES-256-GCM ciphertext. Plaintext HTTP requests under /c/ are rejected 403.
 */

const TOKEN_HASH_RE = /^[0-9a-f]{64}$/;
const ROUTING_TOKEN_RE = /^[A-Za-z0-9_-]{16,128}$/;
const MAX_MESSAGE_BYTES = 1024 * 1024;
const MAX_QUEUED_FRAMES = 32;
const ROOM_OPEN_TIMEOUT_MS = 10_000;

function sanitizeCloseCode(code) {
  const n = Number(code);
  if ([1000, 1001, 1002, 1003, 1007, 1008, 1009, 1011].includes(n) || (n >= 3000 && n <= 4999)) {
    return n;
  }
  return 1000;
}

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function constantTimeEqual(a, b) {
  const enc = new TextEncoder();
  const ab = enc.encode(a || "");
  const bb = enc.encode(b || "");
  if (ab.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ab.length; i++) diff |= ab[i] ^ bb[i];
  return diff === 0;
}

function bytesToBase64(bytes) {
  let binary = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(binary);
}

function base64ToBytes(b64) {
  const binary = atob(b64);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
  return out;
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/healthz") {
      return Response.json({ ok: true, runtime: "cloudflare-workers" }, { headers: { "Cache-Control": "no-store" } });
    }
    if (url.pathname === "/agent") {
      const th = url.searchParams.get("th") || "";
      if (!TOKEN_HASH_RE.test(th)) return new Response("invalid tokenHash", { status: 400 });
      const stub = env.RELAY_ROOMS.get(env.RELAY_ROOMS.idFromName(th));
      return stub.fetch(request);
    }
    if (url.pathname.startsWith("/c/")) {
      const rest = url.pathname.slice(3);
      const slash = rest.indexOf("/");
      if (slash <= 0) return new Response("invalid relay route", { status: 404 });
      const routingToken = rest.slice(0, slash);
      const subpath = rest.slice(slash);
      if (!ROUTING_TOKEN_RE.test(routingToken)) return new Response("invalid relay route", { status: 404 });
      if (subpath !== "/__alma_e2e__") {
        return Response.json({ error: "E2E tunnel required" }, { status: 403 });
      }
      const th = await sha256Hex(routingToken);
      const stub = env.RELAY_ROOMS.get(env.RELAY_ROOMS.idFromName(th));
      return stub.fetch(request);
    }
    return new Response("not found", { status: 404 });
  },
};

export class RelayRoom {
  constructor(state, env) {
    this.state = state;
    this.env = env;
    this.agent = null;
    this.agentRegistered = false;
    this.agentTokenHash = null;
    this.rooms = new Map(); // roomId -> { ws, opened, queue }
  }

  async fetch(request) {
    const url = new URL(request.url);
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected websocket", { status: 426 });
    }
    if (url.pathname === "/agent") {
      return this.handleAgent(url.searchParams.get("th") || "");
    }
    if (url.pathname.startsWith("/c/") && url.pathname.endsWith("/__alma_e2e__")) {
      return this.handleClient();
    }
    return new Response("not found", { status: 404 });
  }

  dropRoom(roomId, closeCode, reason, notifyAgent) {
    const room = this.rooms.get(roomId);
    if (!room) return;
    this.rooms.delete(roomId);
    if (room.openTimer) {
      clearTimeout(room.openTimer);
      room.openTimer = null;
    }
    try {
      room.ws.close(sanitizeCloseCode(closeCode), reason || "");
    } catch {}
    if (notifyAgent && this.agent && this.agentRegistered) {
      try {
        this.agent.send(JSON.stringify({ t: "wclose", id: roomId, code: sanitizeCloseCode(closeCode) }));
      } catch {}
    }
  }

  handleAgent(tokenHash) {
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    server.accept();

    const registrationKey = this.env.RELAY_REGISTRATION_KEY || "";

    server.addEventListener("message", (event) => {
      if (typeof event.data !== "string" || event.data.length > MAX_MESSAGE_BYTES) return;
      let frame;
      try {
        frame = JSON.parse(event.data);
      } catch {
        return;
      }

      if (!this.agentRegistered || this.agent !== server) {
        if (frame.t !== "register" || frame.tokenHash !== tokenHash) {
          server.close(4002, "invalid registration");
          return;
        }
        if (registrationKey && !constantTimeEqual(frame.key, registrationKey)) {
          server.close(4003, "invalid registration key");
          return;
        }
        // Read current this.agent at registration time (not WS accept time) to avoid stale preemption.
        const previous = this.agent;
        if (previous && previous !== server) {
          this.closeAllRooms(1001, "agent replaced");
          try {
            previous.close(4000, "replaced");
          } catch {}
        }
        this.agent = server;
        this.agentRegistered = true;
        this.agentTokenHash = tokenHash;
        server.send(JSON.stringify({ t: "registered" }));
        return;
      }

      const room = this.rooms.get(frame.id);
      if (frame.t === "wopened" && room) {
        room.opened = true;
        if (room.openTimer) {
          clearTimeout(room.openTimer);
          room.openTimer = null;
        }
        for (const pending of room.queue) {
          server.send(JSON.stringify(pending));
        }
        room.queue.length = 0;
      } else if (frame.t === "werr" && room) {
        this.dropRoom(frame.id, 1008, frame.message || "room rejected", false);
      } else if (frame.t === "wclose" && room) {
        this.dropRoom(frame.id, frame.code || 1000, "closed by agent", false);
      } else if (frame.t === "wmsg" && room) {
        try {
          if (typeof frame.s === "string" && frame.s.length > 0) {
            room.ws.send(frame.s);
          } else if (typeof frame.b === "string" && frame.b.length > 0) {
            room.ws.send(base64ToBytes(frame.b));
          }
        } catch {
          // Always notify Mac with wclose on client write failure so SSE tasks never leak.
          this.dropRoom(frame.id, 1001, "client write failed", true);
        }
      }
    });

    const cleanup = () => {
      if (this.agent === server) {
        this.agent = null;
        this.agentRegistered = false;
        this.closeAllRooms(1001, "agent disconnected");
      }
    };
    server.addEventListener("close", cleanup);
    server.addEventListener("error", cleanup);

    return new Response(null, { status: 101, webSocket: client });
  }

  handleClient() {
    if (!this.agent || !this.agentRegistered) {
      return new Response("agent offline", { status: 503 });
    }
    if (this.rooms.size >= 64) {
      return new Response("too many rooms", { status: 503 });
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    server.accept();

    const roomId = crypto.randomUUID().replace(/-/g, "");
    const room = { ws: server, opened: false, queue: [], openTimer: null };
    room.openTimer = setTimeout(() => {
      if (!room.opened) {
        this.dropRoom(roomId, 1001, "agent open timeout", true);
      }
    }, ROOM_OPEN_TIMEOUT_MS);
    this.rooms.set(roomId, room);

    try {
      this.agent.send(JSON.stringify({ t: "wopen", id: roomId, path: "/__alma_e2e__" }));
    } catch {
      this.dropRoom(roomId, 1001, "agent unavailable", false);
      return new Response(null, { status: 101, webSocket: client });
    }

    server.addEventListener("message", (event) => {
      let frame;
      if (typeof event.data === "string") {
        if (event.data.length > MAX_MESSAGE_BYTES) {
          this.dropRoom(roomId, 1009, "message too large", true);
          return;
        }
        frame = { t: "wmsg", id: roomId, s: event.data };
      } else if (event.data instanceof ArrayBuffer) {
        if (event.data.byteLength > MAX_MESSAGE_BYTES) {
          this.dropRoom(roomId, 1009, "message too large", true);
          return;
        }
        frame = { t: "wmsg", id: roomId, b: bytesToBase64(new Uint8Array(event.data)) };
      } else {
        return;
      }
      if (!room.opened) {
        if (room.queue.length >= MAX_QUEUED_FRAMES) {
          this.dropRoom(roomId, 1008, "pre-open queue overflow", true);
          return;
        }
        room.queue.push(frame);
        return;
      }
      try {
        this.agent?.send(JSON.stringify(frame));
      } catch {
        this.dropRoom(roomId, 1001, "agent unavailable", false);
      }
    });

    const cleanup = () => {
      this.dropRoom(roomId, 1000, "client closed", true);
    };
    server.addEventListener("close", cleanup);
    server.addEventListener("error", cleanup);

    return new Response(null, { status: 101, webSocket: client });
  }

  closeAllRooms(code, reason) {
    for (const [roomId, room] of this.rooms) {
      if (room.openTimer) {
        clearTimeout(room.openTimer);
        room.openTimer = null;
      }
      try {
        room.ws.close(sanitizeCloseCode(code), reason);
      } catch {}
      this.rooms.delete(roomId);
    }
  }
}
