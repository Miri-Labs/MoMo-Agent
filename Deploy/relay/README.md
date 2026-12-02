# MoMo Agent E2EE WSS Relay

Stateless, zero-knowledge WebSocket relay for MoMo Agent remote connections.

## Security Model

- The relay **never** receives device Bearer tokens, pairing secrets, or plaintext HTTP payloads.
- Mac (`RelayTunnel`) registers with `sha256(routingToken)` only.
- iPhone (`RelayTransport`) connects exclusively to `/c/<routingToken>/__alma_e2e__` and negotiates an end-to-end **P-256 ECDH + AES-256-GCM** session directly with the Mac.
- Any plaintext HTTP request under `/c/...` is immediately rejected with `403 Forbidden`.
- Supports **chunked encrypted request uploads up to 8 MiB** (`hreq_start` / `hreq_chunk` / `hreq_end`) and multiplexed SSE + RPC streams over a single persistent WSS connection.

---

## Option 1: Docker Compose + Caddy on a VPS (Recommended for China / HK / SG)

Requires a VPS with a domain pointing at it (`A`/`AAAA` record) and ports `80`/`443` open.

```bash
cd Deploy/relay
export RELAY_DOMAIN=relay.yourdomain.com
export RELAY_REGISTRATION_KEY="$(openssl rand -hex 24)"
docker compose up -d --build
```

Verify health:

```bash
curl https://relay.yourdomain.com/healthz
# {"agents":0,"ok":true}
```

Then in **MoMo Agent (Mac) → 连接手机 → 远程中继 (E2EE Relay)**:
- 中继地址: `https://relay.yourdomain.com`
- 注册密钥: your `RELAY_REGISTRATION_KEY`

---

## Option 2: Standalone Go Binary

```bash
cd Deploy/relay
go build -o momo-relay .
PORT=8787 RELAY_REGISTRATION_KEY="your-secret" ./momo-relay
```

Put behind any TLS reverse proxy (Caddy, Nginx, Cloudflare Tunnel) that supports WebSocket upgrades on `/agent` and `/c/`.

---

## Option 3: Cloudflare Workers + Durable Objects (Zero VPS)

```bash
cd Deploy/relay/cloudflare
npx wrangler secret put RELAY_REGISTRATION_KEY
npx wrangler deploy
```

Use the resulting `https://momo-agent-relay.<your-subdomain>.workers.dev` (or custom domain) in MoMo Agent Mac settings.
