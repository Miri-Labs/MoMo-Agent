# Pluggable `backends/` Architecture & Self-Contained AGY (`agy`) Backend

Date: 2026-12-09
Branch: `XiyeeNishino/feat-pluggable-agy-backend`
Scope: `Apps/MacApp/Runtime/backends/`, `Apps/MacApp/Runtime/`, `Apps/MacApp/Context/interest_reading.py`, `Apps/MacApp/Desktop/`

## 1. Phase 0 Empirical Live Spike (`agy 1.5.27`)

All measurements were collected in isolated `/tmp` directories via official documented `agy` CLI and `agy acp --stdio --disable-telemetry --sandbox` interfaces (no real MoMo user state or credentials touched).

### 1.1 CLI Discovery & Quota
| Command | Wall-Clock Latency | Observed Output Contract |
| --- | --- | --- |
| `agy --version` | `<0.1s` | `1.5.27` |
| `agy models` | `4.27s` | 20 models; non-TTY stdout is clean TSV `<model_id>\t<display_name>`, progress text goes to stderr |
| `agy usage --json` | `6.61s` | JSON envelope: `status: "SUCCESS"`, `command.data.groups[].buckets[]` with `id`, `name`, `window` (`weekly` / `5h`), `remaining_fraction` (`0.0–1.0`), `reset_time` (ISO-8601 UTC) |

### 1.2 Print Mode (`agy -p`) vs Warm ACP (`agy acp --stdio --disable-telemetry --sandbox`)
| Operation | `agy -p --output-format json --json-schema` | `agy acp --stdio --disable-telemetry --sandbox` |
| --- | --- | --- |
| Process startup + handshake | ~4.9s cold start per invocation | `initialize`: **0.08s**; 1st `session/new`: **2.26s**; 2nd `session/new` (warm): **0.008s**; `session/close`: **<0.001s** |
| Model switching | `--model <id>` CLI flag (`rc=1`, `6.40s` on invalid model) | `session/set_model`: **0.001s** with exact full `modelId` (e.g., `gemini-4-hydrogen-low`); `configOptions` also exposes `model`, `thought_level`, `mode` |
| Structured JSON prompt | `gemini-4-hydrogen-low`: **9.89s** (`duration_seconds=4.94s`, 2 turns)<br>`gemini-4-carbon-low`: **13.56s** (`duration_seconds=8.77s`, 2 turns) | `gemini-4-hydrogen-low`: **2.77s** (3.5×–4.9× faster; 1 turn) |
| System prompt injection | Prompt-text prefix only | `_meta.antigravity.systemPrompt.append`: verified honored on turn 1 (`4.36s`), turn 2 reached **85% prefix cache hit** (`14095 / 16599` `cachedReadTokens`) |
| Large prompt payload (32 KB+) | Flag quirk: `-p` takes prompt immediately (`-p <prompt>` at end); `-p ""` + stdin fails (`empty prompt`); CLI argv size risks | Unlimited JSON-RPC stdin framing |
| Tool permission enforcement | `--sandbox` only (no interactive client gate) | Deterministic server→client `session/request_permission` RPC on every `execute` (`run_command`) and `edit` (`write_file`) call with `toolCall.{name, kind, args, locations, rawInput}` and `options: [allow_once, reject_once]`; denying prevented both `probe.txt` and `test_write.txt` creation |
| Mid-flight cancellation | SIGTERM | `session/cancel` notification → `stopReason: "cancelled"` in **0.81s** |

### 1.3 Empirical Decisions
1. **`AgyOneshotRunner` transport**: Use a pooled/ephemeral warm `agy acp --stdio --disable-telemetry --sandbox` session (`session/new` 8ms, `session/set_model` 1ms, `session/prompt` 2.77s, `session/close` <1ms) paired with a deny-all `ReadOnlyPolicy` permission handler and host-side JSON extraction / schema validation (plus one bounded schema-repair turn on malformed JSON). This is 3.5×–4.9× faster than cold `agy -p`, handles 32 KB+ recording summaries and Today context packs without CLI `ARG_MAX` limits, and guarantees untrusted transcript/connector data can never execute tools.
2. **Model discovery & quota mapping**: Discover models via `agy models` (TSV parsing, cached/bounded with sensible defaults if offline) and quota via `agy usage --json` → `QuotaSnapshot` (`groups` / `buckets`), mapping exhausted (`remaining_fraction <= 0`) or auth/rate-limit signals into MoMo's app-owned `provider_notice` taxonomy without leaking raw CLI stderr or tokens.

## 2. HuggingFace-Style Pluggable `backends/` Module Graph

```text
Apps/MacApp/Runtime/backends/
├── __init__.py          # Public API: AutoBackend, register_backend, list_backends, protocols
├── protocols.py         # Frozen dataclasses & @runtime_checkable Protocols:
│                        #   BackendCapabilities, AuthStatus, QuotaBucket, QuotaSnapshot,
│                        #   OneshotRequest, OneshotResponse, AuthProvider, OneshotRunner, RuntimeBackend
├── registry.py          # Explicit registry + AutoBackend.from_config(data_dir) / for_provider(name)
│                        #   Opportunistically loads backends.agy (missing folder = zero impact on other providers)
├── direct_http/
│   ├── __init__.py
│   └── oneshot.py       # Shared OpenAI/Codex/Anthropic oneshot & bounded tool loop (zero behavioral change)
├── superagent/
│   ├── __init__.py      # @register_backend("superagent", aliases=(openai-codex, codex, anthropic, claude, custom, deepseek, ...))
│   └── backend.py       # Thin delegation to existing SuperAgentGateway / superagent_runtime / model_setup
└── agy/
    ├── __init__.py      # @register_backend("agy") + provider_notice label registration
    ├── auth.py          # Local `agy` discovery, login verification, `agy acp --login`, `agy models`, `agy usage --json`
    ├── acp_client.py    # Resilient ACP v1 stdio JSON-RPC 2.0 client + watchdog + ReadOnlyPolicy / ScopedWorktreePolicy
    ├── oneshot.py       # Warm-ACP AgyOneshotRunner + read-only curator loop with strict URL integrity
    ├── triage.py        # Ambient transcript / Life Pulse triage + isolated worktree Worker runner -> momo-choices
    ├── dream.py         # Isolated read-only Dream session -> structured proposal -> host-side MoMoMemory atomic commit
    ├── gateway.py       # AgyGateway serving the exact Mac/iPhone/Watch HTTP/SSE contract (zero DSH subprocesses)
    └── backend.py       # Composes AgyBackend implementing RuntimeBackend
```

### Key Properties
- **Zero edits to `Vendor/SuperAgent/`**: Upstream fork diff remains 0.
- **Zero scattered `if provider == "agy"` branches**: `momo_agent.py`, `model_setup.py`, `superagent_gateway.py`, and `interest_reading.py` resolve through `AutoBackend` / `provider_notice` registration. Deleting `Apps/MacApp/Runtime/backends/agy/` leaves Codex, Claude, and Custom API 100% functional.
- **Zero Gemini API Key on AGY**: Main chat, ambient transcript/Life Pulse triage, Workers, recording summaries, morning briefing, Today todos, interest reading, and Dream memory consolidation all execute over the signed-in `agy` subscription route. Life illustrations remain Codex-only (identical to Claude/API).

## 3. Security Boundaries & Invariant Compliance

- **Official interfaces only**: Only public `agy` CLI (`--version`, `models`, `usage --json`, `acp --login`) and `agy acp --stdio --disable-telemetry --sandbox` JSON-RPC 2.0 methods are used.
- **Mandatory sandbox & no telemetry**: Every `agy acp` process launches with `--sandbox` and `--disable-telemetry`.
- **Deterministic client-side `session/request_permission` gate**:
  - `DenyAllPolicy` (oneshot / curator): rejects every tool execution request.
  - `ReadOnlyPolicy` (Dream / ambient triage): rejects all file writes/edits, destructive commands, and external mutations; permits only read-only workspace inspection or safe read-only `momo-cli` queries.
  - `ScopedWorktreePolicy` (Workers & main chat): allows read-only operations and `momo-cli`, confines file edits/writes strictly to the task's isolated worktree root (canonicalized via `os.path.realpath` to prevent symlink/traversal escape), rejects out-of-scope mutations or external side effects (`git push`, `rm -rf`, `curl -X POST`, external sends), and records escalation metadata so the response surfaces a clean `momo-choices` confirmation card.
- **Dream memory integrity**: Dream on AGY never writes directly to `memories/` from the ACP sandbox. The isolated read-only session emits structured memory/notebook/relabel proposals, which the host validates and commits atomically via `MoMoMemory` / `_run_memory_tool_op`, preserving `record_superagent_memory_write`, `auto_link_voiceprint_memory_file`, and `verify_review_receipt`.
- **Architecture invariants**: All checks in `Tests/Support/check-architecture-invariants.py` remain untouched and passing.

## 4. Verification Summary

- **Architecture invariants**: `python3 Tests/Support/check-architecture-invariants.py` → `PASS` (all 30 checks, zero edits to `Vendor/SuperAgent/`).
- **Unified Python test suite**: `TZ=UTC python3 -B Tests/Support/run-agent-runtime-tests.py` → **248 tests ran, OK (skipped=7)** in `9.38s`, including 17 new tests across `test_backends_registry.py`, `test_agy_acp_client.py`, and `test_agy_backend.py`.
- **Live local `agy 1.5.27` smoke test** (isolated `/tmp` workspace, all `*_API_KEY` env vars stripped):
  - `AgyAuthProvider.status()`: `connected=True`, `20` models discovered, quota parsed (`本周剩余 80% · 5小时剩余 92%`) in `10.72s`.
  - `AgyOneshotRunner.complete(..., json_schema=...)`: validated structured JSON returned in `5.28s`.
  - `AgyAcpClient` + `ReadOnlyPolicy`: `_meta.antigravity.systemPrompt.append` verified honored, `write_file` deterministically blocked (`blocked.txt` not created) in `7.80s`.
- **Mac SwiftUI target compile check**: `xcodebuild -project MoMoAgent.xcodeproj -scheme MoMoAgentMac -configuration Debug -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build` (Swift 6 strict concurrency) → `** BUILD SUCCEEDED **` in `46s` (temporary DerivedData cleaned immediately).

