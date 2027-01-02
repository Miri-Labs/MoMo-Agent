# Testing & Worktree Guide

Unwritten environment conventions for running Python, Swift, and `Vendor/SuperAgent` tests cleanly from fresh git worktrees.

## Python `Tests/AgentRuntime/` & `Tests/Python/` Suites

Run the unified CI test suite, targeted unittest subsets, or ad-hoc runtime probes (`aiohttp` / `aiortc` / `mcp`) via:

```sh
python3 -B Tests/Support/run-agent-runtime-tests.py
python3 -B Tests/Support/run-agent-runtime-tests.py Tests/AgentRuntime/test_superagent_runtime.py -k <pattern>
python3 -B Tests/Support/run-agent-runtime-tests.py --exec -c "import aiohttp; print(aiohttp.__version__)"
```

- Auto-selects an interpreter matching `REQUIRED_TEST_MODULES` (`aiohttp`, `aiortc`/`av`, etc. — active Python on CI/venv, or `~/Library/Application Support/MoMoAgent/Agent/runtime/venv/bin/python3` on macOS; override via `MOMO_TEST_PYTHON`).
- Runs with `-B`, `PYTHONDONTWRITEBYTECODE=1`, and `cwd` pinned to the checkout root so test and `--exec` probe runs stay free of `__pycache__` clutter. Pass repo-root-relative or absolute script paths to `--exec` (and `PYTHONPATH=Apps/MacApp/Runtime` / `sys.path.insert(0, 'Apps/MacApp/Runtime')` when importing flat runtime modules); default mode keeps `-c` for `unittest --catch`.
- Keep `Tests/Support/run-agent-runtime-tests.py` as the single source of truth for CI test coverage (`.github/workflows/ci.yml` delegates to it; `check-architecture-invariants.py` enforces that every `Tests/**/test_*.py` is covered by `CORE_TEST_DIRS` or justified in `NON_CI_TEST_FILES`).

## Web Chat Renderer & Brand Motion (`node`)

Run the zero-dependency Node.js tests covering `Apps/iPhoneApp/Features/Assistant/Rendering/Web/` (`vendor/marked.js`, `chat-core.js`, `chat-localization.js`, `brand-motion.js`, and the `chat.js` raw-HTML / `momo-choices` parser boundary) via:

```sh
(set -e; for f in Tests/Support/*.test.cjs; do node "$f"; done)
```

- Runs in `<0.3s` with no build step or package install; `.github/workflows/ci.yml` auto-discovers every `Tests/Support/*.test.cjs` suite alongside `Vendor/SuperAgent` (enforced by `check-architecture-invariants.py`).

## Localization Catalogs (`*.xcstrings` & `chat-localization.js`)

Run the zero-dependency catalog and WebKit dictionary parity gates (also run by `.githooks/pre-push` and `.github/workflows/ci.yml`):

```sh
python3 -B Tests/Support/check-localization.py --catalog-only
python3 -B Tests/Support/sync-chat-localization.py
```

- Modes for `check-localization.py`: `--catalog-only` validates all four languages and placeholder parity cross-platform; omitting it on macOS also extracts keys via `xcrun xcstringstool extract`; `--compiled-directory <DerivedData>` verifies exact compiler-emitted `.stringsdata` keys across architectures (including watchOS `arm64_32`).
- Android `values*/strings.xml` parity runs in `check-architecture-invariants.py` (see `## Android Client`).
- Pass `--write` to `sync-chat-localization.py` after editing `Chat renderer UI` keys in `Localizable.xcstrings`.

## `Vendor/SuperAgent` in a Fresh Worktree

1. **Install dependencies offline** (avoids network fetches and finishes in ~1s from the local pnpm store):
   ```sh
   pnpm --dir Vendor/SuperAgent install --frozen-lockfile --offline
   ```
   - If the local pnpm store lags behind `pnpm-lock.yaml` (`ERR_PNPM_NO_OFFLINE_TARBALL`), retry with `--prefer-offline` (fetching only the missing tarball when online), or remove the partial `Vendor/SuperAgent/node_modules` and inspect `Vendor/SuperAgent/lib/index.js` directly for read-only verification when running strictly offline.
2. **Run full checks and rebuild `lib/`**:
   ```sh
   pnpm --dir Vendor/SuperAgent check
   ```
   - Enforces `tsc --noEmit`, all Vitest specs (including `tests/docs.spec.ts` → `docs/007-architecture.md` module/test tables, `tests/class-docs.spec.ts` → JSDoc on classes, and `tests/locales.spec.ts` → localized `HealthBoard` keys), and `tsdown` bundle output in `Vendor/SuperAgent/lib/`.
   - `Apps/MacApp/Runtime/superagent_runtime.py::superagent_fingerprint()` hashes `Vendor/SuperAgent/lib/index.js`; always commit the rebuilt `lib/*.js` bundle when modifying `src/`.
   - If `tsdown` reorders union keys inside untouched `Vendor/SuperAgent/lib/*.d.ts` files, restore those untouched `.d.ts` files (`git checkout -- Vendor/SuperAgent/lib/<untouched>.d.ts`) to keep diffs clean.
3. **Record local patches**: append a concise entry to `Vendor/SuperAgent.UPSTREAM.json` (`local_patches`) describing the change and validation.
4. **Clean up before finishing**: remove `Vendor/SuperAgent/node_modules` inside temporary worktrees once verification completes.

## Swift Packages & App Builds in a Fresh Worktree

- **`Packages/MoMoAgentAgentClient`** runs standalone without local symlinks, though `Package.swift` resolves `stasel/WebRTC` (`155.0.0`, ~45 MB binary XCFramework). Pass `--cache-path` when running across multiple worktrees to reuse downloaded SwiftPM artifacts:
  ```sh
  swift test --package-path Packages/MoMoAgentAgentClient --cache-path ~/Library/Caches/org.swift.swiftpm
  ```
- **`Packages/MoMoAgentKit`** (`MoMoRecordingTests`, `MoMoLinkTests`, `MoMoArchiveTests`, `MoMoContractsTests`, `MoMoAudioDSPTests`) runs standalone with zero native binary symlinks:
  ```sh
  swift test --package-path Packages/MoMoAgentKit --filter MoMoRecordingTests
  ```
- **`Packages/MoMoMacSpeech`** (`MoMoMacSpeechTests`) runs standalone with zero native binary symlinks (CoreML model-fixture tests auto-skip via `XCTSkipUnless` when local weights/fixtures are absent):
  ```sh
  swift test --package-path Packages/MoMoMacSpeech
  ```
- **Tailnet lifecycle & transport recovery (`EmbeddedTailnet` / `EmbeddedTailnetTransport`)** runs standalone against an offline `TailscaleKit` SDK double inside a self-cleaning temp directory:
  ```sh
  python3 -B Tests/Support/test-tailnet-recovery.py
  ```
- **Standalone macOS Desktop checks (`Tests/MacDesktop/`)** compile and run inside a self-cleaning temp scratch directory (reusing SwiftPM cache, leaving zero `.build` artifacts):
  ```sh
  python3 -B Tests/Support/run-mac-desktop-checks.py
  python3 -B Tests/Support/run-mac-desktop-checks.py DesktopAudioTimelineChecks
  ```
  (`DesktopTranscriptSelectionChecks.swift` uses `@testable import MoMo_Agent` and requires a full Xcode `MoMoAgentMac` build.)
- **Xcode iOS / macOS / watchOS builds** require gitignored `Vendor/TailscaleKit/Build` (plus `libtailscale*.a` and `libtailscale_ios.h`, or rebuilding via `Vendor/TailscaleKit/Makefile`). Symlink `Vendor/TailscaleKit/Build` from the primary checkout as needed (`Vendor/TailscaleKit/.gitignore` and root `.gitignore` ignore both directories and symlinks). If a symlinked `Vendor/TailscaleKit/Build/TailscaleKit.xcframework` is older than `Vendor/TailscaleKit/swift/` (e.g. missing newly added APIs like `TailscaleNode.create`), rebuild it via `make -C Vendor/TailscaleKit` rather than debugging Swift call sites.
- **Compile `[test]`-only Xcode targets (`build-for-testing`)**: `project.yml` binds `MoMoAgentIntegrationTests`, `MoMoAgentUITests`, `MoMoAgentWatchIntegrationTests`, and `MoMoAgentWatchUITests` strictly to `[test]`, so plain `xcodebuild -scheme MoMoAgent build` skips them. Whenever changing app-layer types, stored properties, or memberwise initializers under `Apps/iPhoneApp/` or `Apps/WatchApp/`, run `xcodebuild -scheme MoMoAgent ... build-for-testing` (or grep `Tests/iPhoneIntegrationTests/` and `Tests/WatchIntegrationTests/` for call sites).
- **Keep `-derivedDataPath` and `--scratch-path` out of `/tmp`**: macOS symlinks `/tmp -> /private/tmp`, which can break SwiftPM XCFramework extraction (`Paths differ`). Stage temporary `DerivedData` under `~/Library/Caches/...` and delete it once verification finishes.
- **CI Release Xcode alignment & Swift 6.2 compatibility**: CI releases build on `xcode-27` with the latest stable Xcode 27.x (iOS 27+ / macOS 27+ SDK, avoiding `ITMS-90725` and prerelease RC/beta toolchains). `Tests/Support/check-architecture-invariants.py` still statically guards against plain `private var` stored properties that synthesize a `private` memberwise `init` under older Swift 6.2 / Xcode 26.6 toolchains.
- **Clean up before finishing**: remove temporary symlinks and SPM `.build` / `DerivedData` directories inside temporary worktrees once verification completes.

## Android Client (`Apps/AndroidApp/`)

- Runs JVM unit tests and Android Lint via Gradle (JDK 17 + Android SDK required locally; automated on `ubuntu-latest` by `.github/workflows/android-ci.yml` for changes to `Apps/AndroidApp/**` or `Apps/MacApp/Access/relay_crypto.py`):
  ```sh
  Apps/AndroidApp/gradlew -p Apps/AndroidApp :app:testDebugUnitTest :app:lintDebug
  ```
- Static Android invariants (Release cleartext/redirect guard, `strings.xml` multi-locale key/placeholder parity, `onRenderProcessGone` Compose `key(...)` remounting, JS-bridge teardown & `evaluateJavascript` U+2028/U+2029 escaping, `markdown-document.js` `momoagent://` URI allowlist parity, and client `RelayTransport.kt` attachment body-limit parity when present) run with zero SDK dependencies via `python3 -B Tests/Support/check-architecture-invariants.py`.
