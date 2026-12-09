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

### 1.3 Empirical Decisions & Round-1 Hardening Probes (`agy 1.5.27`)
1. **`AgyOneshotRunner` transport**: Use a bounded pool (`max_clients=2`, auto-recycling after 32 sessions) of warm `agy acp --stdio --disable-telemetry --sandbox` processes (`session/new` 8ms, `session/set_model` 1ms, `session/prompt` 2.77s, `session/close` <1ms) paired with `DenyAllPolicy` and host-side JSON extraction (`prefer_object=True`) / schema validation (plus one bounded schema-repair turn). Dream and ambient triage run on isolated clients/pools using `DEFAULT_ONESHOT_MODEL` (`gemini-4-hydrogen-medium`) so long Dream runs can never starve recording summaries.
2. **Global config & permission isolation**: Empirically verified on `agy 1.5.27` that launching with `--include-default-customizations=false --cli_dir_name momo-agent-acp` isolates CLI settings under `~/.gemini/antigravity-cli/momo-agent-acp/settings.json` (locked to `{"toolPermission": "request-review", "agentMode": "default", "permissions": {"allow": [], "deny": []}}`, mode `0600`) while continuing to read the user's authenticated Google OAuth login. This guarantees global `~/.gemini` rules, skills, MCP servers, or loose `always-proceed` allowlists never bypass MoMo's `session/request_permission` gate.
3. **macOS Seatbelt + Host HTTP MCP bridge under `~/Library/Application Support`**:
   - Empirically tested inside `~/Library/Application Support/MoMoAgent-acp-sandbox-test-*/Agent/workspace`: without `--add-dir`, macOS Seatbelt blocks shell access to sibling directories under `Agent/` (exit code 1); passing `--add-dir <data>` restores local directory access (exit code 0).
   - Empirically verified that `agy acp` advertises `mcpCapabilities.http: true` and natively connects to MoMo's authenticated loopback HTTP MCP server (`POST /momo/internal/agy/mcp` with `X-MoMo-Bridge`) directly from the ACP server process (outside the macOS Seatbelt shell sandbox), while STILL invoking client-side `session/request_permission` (`call_mcp_tool` with `ServerName: "momo"`, `ToolName: "<name>"`). Exposing MoMo context, memory, recordings, Today todos, Apple PIM, and web-search/extract tools via `mcp_bridge.py` guarantees full functionality under Seatbelt with zero API keys.
4. **Logged-out OAuth login flow**: Empirically verified on an isolated `$HOME` that `agy acp --login` uses an interactive stdin paste prompt (`terminal-login`, which fails immediately on `stdin=DEVNULL`), whereas ACP JSON-RPC `initialize` → `authenticate(methodId="oauth-personal")` starts a real loopback OAuth callback listener (`127.0.0.1:<port>`) and opens browser sign-in automatically. `AgyAuthProvider.login()` uses ACP `authenticate` directly and falls back to an actionable `ModelSetupError` instructing the user to run `agy` once in Terminal if automatic browser auth cannot complete. Auth URL validation in both Python and Swift is strictly pinned to `https://accounts.google.com/o/oauth2/auth` and `/o/oauth2/v2/auth`.
5. **Model discovery & quota mapping**: `AgyAuthProvider.catalog()` parses `agy models` TSV and filters to official ACP-supported `gemini*` models (excluding third-party models blocked for non-IDE ACP clients). `model_setup.verify_and_save` preserves both the full Gemini catalog and `quota` snapshot so Mac Settings keeps the quota banner and dropdown intact after "保存并重启". Transient network errors on `agy usage --json` raise a network `ModelSetupError` rather than falsely claiming the user is logged out.

## 2. HuggingFace-Style Pluggable `backends/` Module Graph

```text
Apps/MacApp/Runtime/backends/
├── __init__.py          # Public API: AutoBackend, register_backend, list_backends, ModelSetupError, protocols
├── protocols.py         # Frozen dataclasses, shared ModelSetupError & @runtime_checkable Protocols:
│                        #   BackendCapabilities, AuthStatus, QuotaBucket, QuotaSnapshot,
│                        #   OneshotRequest, OneshotResponse, AuthProvider, OneshotRunner, RuntimeBackend
├── registry.py          # Explicit RLock-guarded registry + AutoBackend.from_config(data_dir)
│                        #   Opportunistically loads backends.agy (missing folder = zero impact on other providers)
├── direct_http/
│   ├── __init__.py
│   └── oneshot.py       # Shared OpenAI/Codex/Anthropic oneshot & bounded tool loop (zero behavioral change)
├── superagent/
│   ├── __init__.py      # @register_backend("superagent", aliases=(openai-codex, codex, anthropic, claude, custom, deepseek, ...))
│   └── backend.py       # Thin delegation to existing SuperAgentGateway / superagent_runtime / model_setup
└── agy/
    ├── __init__.py      # @register_backend("agy") + provider_notice label registration
    ├── auth.py          # Local `agy` discovery, ACP `authenticate` login, Gemini-filtered `agy models`, `agy usage --json`
    ├── acp_client.py    # Resilient ACP v1 stdio JSON-RPC 2.0 client, isolated `--cli_dir_name`, lexical shell gate,
    │                    #   ReadOnlyPolicy / ScopedWorktreePolicy, and OneTimeGrantStore for `momo-choices`
    ├── mcp_bridge.py    # Authenticated loopback HTTP MCP server (`POST /momo/internal/agy/mcp`) for Seatbelt-safe tools
    ├── oneshot.py       # Bounded multi-client AgyAcpPool (auto-recycling), AgyOneshotRunner & URL-verified curator loop
    ├── triage.py        # Ambient transcript / Life Pulse triage + isolated worktree Worker runner -> momo-choices
    ├── dream.py         # Dedicated-client read-only Dream session -> structured proposal -> host MoMoMemory atomic commit
    ├── gateway.py       # AgyGateway serving the exact Mac/iPhone/Watch HTTP/SSE contract (`dsh_ready=False`, `engine="agy"`,
    │                    #   per-`work_id` sessions, non-blocking steer/stop, `polled_at` claiming & startup reconciliation)
    └── backend.py       # Composes AgyBackend implementing RuntimeBackend
```

### Key Properties
- **Zero edits to `Vendor/SuperAgent/`**: Upstream fork diff remains 0.
- **Zero scattered `if provider == "agy"` branches**: `momo_agent.py`, `model_setup.py`, `superagent_gateway.py`, and `interest_reading.py` resolve through `AutoBackend` / `provider_notice` registration. Deleting `Apps/MacApp/Runtime/backends/agy/` leaves Codex, Claude, and Custom API 100% functional.
- **Zero Gemini API Key on AGY**: Main chat, ambient transcript/Life Pulse triage, Workers, recording summaries, morning briefing, Today todos, interest reading, and Dream memory consolidation all execute over the signed-in `agy` subscription route. Life illustrations remain Codex-only (identical to Claude/API).

## 3. Security Boundaries & Invariant Compliance

- **Official interfaces only**: Only public `agy` CLI (`--version`, `models`, `usage --json`) and `agy acp --stdio --disable-telemetry --sandbox --include-default-customizations=false --cli_dir_name momo-agent-acp` JSON-RPC 2.0 methods (`initialize`, `authenticate`, `session/*`) are used.
- **Mandatory sandbox, isolated CLI settings & no telemetry**: Every `agy acp` process launches with `--sandbox`, `--disable-telemetry`, `--include-default-customizations=false`, and a MoMo-owned `--cli_dir_name` settings file locked to `toolPermission: "request-review"`.
- **Deterministic client-side `session/request_permission` gate**:
  - `_pick_option_id` strictly selects `allow_once` / `reject_once` and NEVER selects persistent `allow_always` options.
  - `DenyAllPolicy` (oneshot / curator): rejects every tool execution request.
  - `ReadOnlyPolicy` (Dream / ambient triage): fails closed when no verifiable target path is present, rejects all writes/edits and arbitrary shell commands, permits only read-only workspace inspection inside `allowed_read_roots`, strictly read-only `momo-cli` queries (parsed lexically, honoring `"$DSH_SUPERAGENT_MOMO_CLI"` while blocking unquoted shell chaining and `--action=disconnect` / mutating flags), and strictly read-only `momo` MCP tools.
  - `ScopedWorktreePolicy` (Workers & main chat): removes arbitrary script interpreters (`python`, `node`, `awk`, `sed`, `swift`, `uv`) and `git -c` from the auto-allowlist; inspects `--opt=/path` values and `rawInput.Cwd`; enforces `allowed_read_roots` on reads (failing closed on missing paths); confines writes strictly to the task's isolated worktree root (`os.path.realpath`); and escalates out-of-scope or external actions via `momo-choices` backed by `OneTimeGrantStore` (unlocking only user-confirmed previously escalated targets for a single retry).
- **Dream memory integrity**: Dream on AGY never writes directly to `memories/` from the ACP sandbox. The dedicated-client read-only session emits structured memory/notebook/relabel proposals, which the host validates and commits atomically via `SuperAgentGateway._run_memory_tool_op`, preserving `hb_cb` heartbeats (`dsh_ready=False`), `record_superagent_memory_write`, `auto_link_voiceprint_memory_file`, and `verify_review_receipt`.
- **Architecture invariants**: All checks in `Tests/Support/check-architecture-invariants.py` remain untouched and passing.

## 4. Verification Summary

- **Architecture invariants**: `python3 Tests/Support/check-architecture-invariants.py` → `PASS` (all 30 checks, `git diff origin/main -- Vendor/SuperAgent/` = 0 lines).
- **Unified Python test suite**: `python3 -B Tests/Support/run-agent-runtime-tests.py` → **257 tests ran, OK (skipped=7)** in `12.77s`, including expanded unit & integration suites across `test_backends_registry.py`, `test_agy_acp_client.py`, `test_agy_backend.py`, and `test_model_setup.py` (covering real `momo-cli --help`, `__main__` `model_setup.py` subprocess errors, all policy bypass vectors, `OneTimeGrantStore`, per-`work_id` sessions + `steer` + `set_model` on resume, cancel preservation, orphan reconciliation, trigger `polled_at` / coalescing, Worker `.html`/`.md` deliverable attachment, and HTTP MCP bridge).
- **Live local `agy 1.5.27` smoke test** (isolated `~/Library/Application Support/MoMoAgent-acp-sandbox-test-*` workspace, isolated `--cli_dir_name`, all `*_API_KEY` env vars stripped, cleaned up afterward):
  - `AgyAuthProvider.status()`: `connected=True`, `14` Gemini ACP models discovered, quota parsed (`本周剩余 78% · 5小时剩余 87%`).
  - Live `AgyGateway` + `AgyAcpClient` + `ReadOnlyPolicy` under macOS Seatbelt (`--sandbox --include-default-customizations=false --cli_dir_name ... --add-dir ...`): executed Host HTTP MCP `momo_read_notebook("projects/smoke-check.md")` inside `~/Library/Application Support/...` and returned the exact notebook marker in `10.87s`, with `settings.json` locked to `request-review`.
- **Mac SwiftUI target compile check**: unsigned `xcodebuild -project MoMoAgent.xcodeproj -scheme MoMoAgentMac -configuration Debug CODE_SIGNING_ALLOWED=NO build` (Swift 6 strict concurrency; temporary DerivedData and Vendor symlinks cleaned immediately).

