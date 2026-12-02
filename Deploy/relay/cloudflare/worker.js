/**
 * Stateless blind end-to-end encrypted WebSocket relay on Cloudflare Workers + Durable Objects.
 *
 * Each Mac agent's sha256(routingToken) maps to a dedicated Durable Object room router.
 * All client traffic enters via /c/<routingToken>/__alma_e2e__ and carries opaque
 * P-256 ECDH + AES-256-GCM ciphertext. Plaintext HTTP requests under /c/ are rejected 403.
 */

const TOKEN_HASH_RE = /^[0-9a-f]{64}$/;
const ROUTING_TOKEN_RE = /^[A-Za-z0-9_-]{16,128}$/;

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

  handleAgent(tokenHash) {
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    server.accept();

    const registrationKey = this.env.RELAY_REGISTRATION_KEY || "";
    const previous = this.agent;

    server.addEventListener("message", (event) => {
      if (typeof event.data !== "string") return;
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
        for (const pending of room.queue) {
          server.send(JSON.stringify(pending));
        }
        room.queue.length = 0;
      } else if (frame.t === "werr" && room) {
        this.rooms.delete(frame.id);
        try {
          room.ws.close(1008, frame.message || "room rejected");
        } catch {}
      } else if (frame.t === "wclose" && room) {
        this.rooms.delete(frame.id);
        try {
          room.ws.close(frame.code || 1000, "closed by agent");
        } catch {}
      } else if (frame.t === "wmsg" && room) {
        try {
          if (typeof frame.s === "string" && frame.s.length > 0) {
            room.ws.send(frame.s);
          } else if (typeof frame.b === "string" && frame.b.length > 0) {
            room.ws.send(base64ToBytes(frame.b));
          }
        } catch {
          this.rooms.delete(frame.id);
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
    const room = { ws: server, opened: false, queue: [] };
    this.rooms.set(roomId, room);

    try {
      this.agent.send(JSON.stringify({ t: "wopen", id: roomId, path: "/__alma_e2e__" }));
    } catch {
      this.rooms.delete(roomId);
      server.close(1001, "agent unavailable");
      return new Response(null, { status: 101, webSocket: client });
    }

    server.addEventListener("message", (event) => {
      let frame;
      if (typeof event.data === "string") {
        frame = { t: "wmsg", id: roomId, s: event.data };
      } else if (event.data instanceof ArrayBuffer) {
        frame = { t: "wmsg", id: roomId, b: bytesToBase64(new Uint8Array(event.data)) };
      } else {
        return;
      }
      if (!room.opened) {
        room.queue.push(frame);
        return;
      }
      try {
        this.agent?.send(JSON.stringify(frame));
      } catch {
        server.close(1001, "agent unavailable");
      }
    });

    const cleanup = () => {
      if (this.rooms.delete(roomId) && this.agent && this.agentRegistered) {
        try {
          this.agent.send(JSON.stringify({ t: "wclose", id: roomId, code: 1000 }));
        } catch {}
      }
    };
    server.addEventListener("close", cleanup);
    server.addEventListener("error", cleanup);

    return new Response(null, { status: 101, webSocket: client });
  }

  closeAllRooms(code, reason) {
    for (const [, room] of this.rooms) {
      try {
        room.ws.close(code, reason);
      } catch {}
    }
    this.rooms.clear();
  }
}
