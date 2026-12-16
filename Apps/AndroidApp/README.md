# MoMo Agent for Android

Version **0.8.38** (`versionCode 10`). Production Android port aligned with the
Mac & iPhone `v0.8.38` client: four-tab layout (`Chat`, `Today`, `Transcripts`,
`Memory`), shared `v0.8.38` Web chat renderer and animated MoMo Avatar,
end-to-end encrypted WebSocket Relay (`relay-e2e/v1`), parallel multi-route
racing, continuous background audio capture to Mac CoreML, speaker voiceprints,
Mac speech settings, connectors, and WebRTC `desktop/v2` remote desktop control
with MJPEG fallback.

## Flow

```text
Welcome experience → Pairing (QR / Manual) → Chat / Today / Transcripts / Memory → Desktop / Settings
```

- **Welcome & Pairing**: Three interactive scenarios with a single animated
  Avatar, QR scanner supporting `relay`, `tailscale`, direct `https`, and
  pinned-TLS `lan`, plus manual configuration, `momoagent://` deep links, and
  dark cold-launch splash theming. Credentials and outbox checkpoints are stored
  in a native `AndroidKeyStore` AES-256-GCM vault (`KeystoreVault.kt`) with
  in-memory key caching. Transport encryption is enforced via
  `StrictCleartextGuardInterceptor` (allowing only HTTPS, loopback, and
  WireGuard-encrypted Tailscale `http://100.64.0.0/10:8767`).
- **Chat**: Keeps the `v0.8.38` Web renderer (`assets/chat`, Chrome 83
  compatible) mounted across tab switches with `onRenderProcessGone` recovery,
  streaming `patchTailMessage` updates, live tool execution blocks, interactive
  control cards (approval allow-once/always/deny, clarify input, computer
  handoff, unknown-run reconcile, work report retry), `&domains=1`
  invalidations, upward `before=` pagination, `/conversation/read` read cursors,
  `momo-choices` quick replies, long-press copy menu, background works
  overview/detail (including checklists & deliverable previews)/cancel, chat mode
  (`/mode`), Mac CoreML voice dictation, camera capture + multi-photo picker +
  document import, and sandboxed HTML/Markdown/Weekly Story attachment previews.
- **Today**: Single-RTT `/momo/v1/briefing/edition` magazine with `HorizontalPager`
  day switching, `X-MoMo-Prefetch: 1` neighbor prefetch, async cold-start disk
  cache restoration, persistent FIFO offline outbox (`TodayOutboxOp`) with
  server ID reconciliation for offline-added todos, work/life todos with
  delegation to MoMo, curated reading with bookmarking & cover images, and
  clickable `momoagent://memory/` & `momoagent://source/` references.
- **Continuous Capture, Transcripts & Voiceprints**: Foreground microphone
  service (`CaptureForegroundService`, `START_NOT_STICKY`, bounded WakeLock,
  AudioFocus pause/resume, orphan recovery, 60s 16 kHz mono 24 kbps AAC-LC M4A
  chunks) backed by a singleton WAL-mode SQLite ledger (`AudioChunkLedger`) and
  AIMD upload coordinator (`AudioUploadCoordinator`, 64 MB local retention
  budget). Transcripts group by Mac natural calendar day with collapsible
  early-morning `dayStartHour` fold, full-text search, seekable speed-adjustable
  `AudioMiniPlayerBar` (`/chunks` + `/clip` + `/stream`), custom cross-day
  Markdown export via system Share Sheet, live summary lookup/polling card,
  retranscription, inline speaker attribution, and daily Life Illustration
  stickers (background decoding, delete confirmation, Mercator-corrected route
  trail).
- **Memory**: Hierarchical folder tree (`root`, `projects`, `people`, `topics`,
  `journal`), disk-cached `since_revision` delta sync (`removed_ids`), full-screen
  rendered Markdown viewer with in-app `[[wiki-link]]` navigation, source/render
  toggle, copy/share, `409` retry, forget action, Dream trigger, evidence audio
  playback, and "Ask MoMo to edit".
- **Settings & Integrations**: Route diagnostics & benchmarking, Mac CoreML
  Speech Settings (`/context/v1/speech/settings`), Speakers & Voiceprints Roster
  management (create/delete/record/play/rematch), External Connectors (Email via
  Composio OAuth + Feishu), Device Telemetry Sync, local Storage Usage
  breakdown, and forced local unpair with full local wipe.
- **Remote Desktop**: Prefers `desktop/v2` WebRTC (`POST /desktop/v2/offer`,
  HEVC/H.264 `TextureView`-backed `WebRtcTextureViewRenderer`, ordered
  `"momo-desktop-v1"` control channel, and unordered zero-retransmit
  `"momo-desktop-fast-v1"` hover/scroll channel) with automatic fallback to
  `desktop/v1` MJPEG. Supports Direct, Trackpad (relative cursor + 2-finger
  scroll/right-click), and Scroll modes, smooth 1×–6× pinch-to-zoom & pan, and a
  non-blocking docked live keyboard bar with Mac modifiers (`⌘`, `⌃`, `⌥`, `⇧`),
  arrows, and shortcuts.
- **Localization**: Full parity across English (`values`), Simplified Chinese
  (`values-zh-rCN`), Japanese (`values-ja`), and Korean (`values-ko`) — **455
  keys** in every locale.

## Source layout

```text
app/src/main/assets/chat/        # v0.8.38 Web renderer + Chrome 83 compat & avatar
app/src/main/assets/brand/       # Pebble wordmarks and MoMoStill
app/src/main/java/com/momoagent/android/
├── capture/                     # CaptureForegroundService + CaptureController
├── data/                        # AgentApi, AgentModels, RelayCipher/Transport,
│                                # ConnectionRoutes, KeystoreVault, AudioChunkLedger
├── remote/                      # PairingManager, ConversationStore, TodayStore,
│                                # ContextStore, AudioUploadCoordinator, AudioPlaybackManager,
│                                # DeviceTelemetrySync, DesktopRtcClient/Store
└── ui/                          # Welcome, Connect, Main (4 tabs), Chat, Today,
                                 # Transcripts, LifeIllustrationStrip, Memory,
                                 # Desktop, Settings, SettingsSubScreens
```

## Build and verify

Use JDK 21 and Android SDK 35:

```sh
cd Apps/AndroidApp
./gradlew :app:testDebugUnitTest :app:lintDebug :app:lintVitalRelease :app:assembleDebug :app:assembleRelease
```

Verified on `v0.8.38` (`versionCode 10`):
- **148/148 JVM unit tests pass** (including live bidirectional Python
  `Apps/MacApp/Access/relay_crypto.py` ↔ Kotlin `RelayCipher` interop, strict
  Tailscale cleartext guard, route TLS fingerprint preservation, Mac v0.8.38
  controls/speech/voiceprints/connectors/telemetry wire contracts, AIMD batch
  audio upload & verified file reclaim, offline Today outbox replay + server ID
  reconciliation, cross-day Markdown export, Keystore vault, parallel 500ms
  route racer, incremental memory delta sync, and WebRTC SDP sanitization).
- **`lintDebug` & `lintVitalRelease`**: 0 errors.
- **Architecture invariants**: `python3 Tests/Support/check-architecture-invariants.py` passes.
- **APKs**: `app/build/outputs/apk/debug/app-debug.apk` and R8-minified
  `app/build/outputs/apk/release/app-release-unsigned.apk`.

## Remaining items

- Release signing keystore, ABI splits / AAB packaging, and GitHub Actions CI build job.
- Live end-to-end physical Android device + running Mac `v0.8.38` walkthrough.
- Future cross-platform extensions: FCM push (requires Mac backend support), Android Health Connect / Calendar / Location sources, and tile-backed map trails.

## License

AGPL-3.0-only, matching the rest of the repository.
