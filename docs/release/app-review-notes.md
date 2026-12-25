# MoMo Agent App Review 说明 / Review Notes

更新日期：2026-12-22。适用于首次提交 App Store 正式审核（App ID `6845394740`，Bundle ID `com.xiyee.momoagent.ios`）。

## 提交基础信息

| 字段 | 当前值 |
| --- | --- |
| 产品名称 | MoMo Agent（iPhone + Apple Watch + Watch Widget） |
| App Store Connect App ID | `6845394740` |
| iOS Bundle ID | `com.xiyee.momoagent.ios` |
| Watch Bundle ID | `com.xiyee.momoagent.ios.watchkitapp` |
| Watch Widget Bundle ID | `com.xiyee.momoagent.ios.watchkitapp.widget` |
| 最低系统版本 | iOS 18.0 / watchOS 10.0 |
| 审核联系人 | 仅在 App Store Connect → App Review Information 填写真实姓名与联系电话（不提交至公开 Git 仓库）；公开支持邮箱：`2995571554@qq.com` |
| 需要演示账号 | 否（无需注册或登录 MoMo Agent 账号） |
| 隐私政策 URL | `https://momoagent.im/privacy/`（中文） / `https://momoagent.im/en/privacy/`（英文） |
| 支持与下载 URL | `https://momoagent.im/download/`（中文） / `https://momoagent.im/en/download/`（英文） |
| 开源仓库 | `https://github.com/Miri-Labs/MoMo-Agent` |
| 审核演示视频 | **提交前务必补充**：录制 60–90 秒真机演示视频（Watch 录音 → iPhone 同步 → Mac 转写与聊天/今日/记忆），以附件或非公开链接提交。 |

---

## English Review Notes（可直接填入 App Store Connect → App Review Information → Notes）

```text
MoMo Agent is an open-source, local-first personal AI companion for iPhone, Apple Watch, and macOS (source code: https://github.com/Miri-Labs/MoMo-Agent; website & companion Mac app download: https://momoagent.im/en/download/).

NO ACCOUNT REQUIRED
No MoMo Agent account or login is required to open, explore, or test the app.

HOW TO TEST STANDALONE ON iPHONE & APPLE WATCH (WITHOUT A MAC)
1. Launch MoMo Agent on iPhone to view the interactive onboarding walkthrough, then tap "Start Pairing" -> "Pair Later" (稍后配对) to enter the main 4-tab interface (Chat, Today, Transcripts, Memory).
2. On a paired Apple Watch (or with Bluetooth earphones enabled in Settings -> Recording Device), start a recording, place markers, pause/resume, and stop. Recordings transfer to iPhone automatically, where you can inspect status, play back audio, manage storage, and share/export records.
3. Open Settings to inspect Privacy Policy, Help & Support, storage controls, and opt-in context source toggles.

COMPANION MAC BACKEND (FOR FULL TRANSCRIPTION & PERSONAL AGENT)
MoMo Agent follows a self-hosted, local-first architecture: heavy speech transcription (CoreML), speaker diarization, Markdown memory, and user-configured AI provider calls run locally on the user's own Apple Silicon Mac (notarized macOS app available free at https://momoagent.im/en/download/).
- Pairing: Open MoMo Agent on macOS and scan the pairing QR code from iPhone (over LAN, embedded Tailscale, or end-to-end encrypted relay).
- AI Models: Users connect their own AI provider credentials directly on their Mac; MoMo Agent does not sell subscriptions, process payments, or operate developer cloud storage for user data.
- [Attach/link end-to-end demo video showing Watch + iPhone + Mac pairing, transcription, Today digest, and Memory before final submission.]

PERMISSIONS & BACKGROUND MODES EXPLANATION
All sensitive permissions are strictly optional, off by default, and requested only when the user enables the corresponding feature:
- Microphone & Background Audio (iPhone & Watch): Used strictly for user-initiated recording (Apple Watch or selected Bluetooth earphones) and voice input/voiceprint enrollment.
- Camera: Used to scan the Mac pairing QR code and optionally take photos to attach to chat messages.
- Local Network: Used for low-latency encrypted LAN sync between paired Apple Watch, iPhone, and Mac.
- HealthKit (Optional, iPhone only): Read-only sync (`toShare: []`) of user-selected 7-day wellness metrics (sleep, workouts, Activity rings, steps, heart rate, HRV, SpO2, respiratory rate, environmental audio) to the user's own Mac for personal context. Never used for advertising, marketing, or data brokering. Apple Watch does NOT link or use HealthKit.
- Calendar & Reminders (Optional): Read-only sync of schedule and incomplete reminders to the user's paired Mac; never modified by the iPhone app.
- Location & Motion (Optional): All location features are OFF by default. On iPhone, low-power visit and transit activity context syncs strictly to the user's own Mac (can be disabled or cleared anytime in Settings). On Apple Watch, "Location Context & Auto-Resume" (`Watch -> Recording Info`) is OFF by default so standard Watch recording runs purely on `UIBackgroundModes: audio` with zero location prompt; when a user explicitly enables it, Watch records low-power coarse (~3 km) region anchors to annotate the transcript timeline and life journal (syncing with iPhone Visits when enabled) while also helping resume recording for up to 1 hour after calls or Siri interruptions (stops automatically at ≤10% battery, never writes workouts or Activity rings).
- Background Processing / Fetch / Remote Notifications: Used to deliver queued audio/context sync to the paired Mac and receive APNs notifications for completed agent replies and reminders via `push.momoagent.im`.
- Optional Diagnostics Upload: Users can manually tap "Upload Diagnostics" in Settings to upload a redacted technical diagnostics ZIP (zero chat text, transcripts, memories, or secrets) to `diag.momoagent.im` (auto-deleted after 14 days). Nothing is uploaded automatically.

CONTENT SAFETY & MODERATION (GUIDELINE 1.2)
MoMo Agent is a strictly private, single-user self-hosted companion with NO public feed, NO community, NO user-to-user features, and NO photo/face-editing templates. Generated content stays strictly on the user's own devices and cannot be viewed by other users.
- Pre-generation Filtering: Deterministic multilingual safety rules run on-device (`ContentSafetyGuard`) and on the local Mac runtime (`content_safety.py`) before generation, blocking explicit sexual content, nonconsensual intimate/nude edits of uploaded photos, CSAM, and actionable self-harm/violence prompts with a clear on-screen Content Safety Notice.
- Reporting & Instant Hide: Users can long-press any AI chat message or life illustration and tap "Report Content" (or use Settings -> Terms & Content Safety -> Report a Content Safety Issue) to submit a report, immediately hide the content on-device, receive confirmation with a reference ID, and optionally email developer support (2995571554@qq.com).
- Editorial Art Boundary: Automated life illustrations and reading covers use strictly text-only summaries and never accept or process user photos or human faces.

EXPORT COMPLIANCE
MoMo Agent is publicly available open-source software using standard OS HTTPS/TLS and open-source private-network encryption (Tailscale/WireGuard/NaCl) exclusively for private device-to-device synchronization. ITSAppUsesNonExemptEncryption is set to false.
```

---

## 中文审核说明参考（内部对照）

MoMo Agent 是一款面向 Apple Watch、iPhone 与 Apple Silicon Mac 的开源本地优先个人智能体。无需注册账号即可打开使用：首次启动可观看欢迎演示，点击「稍后配对」即可直接进入主界面，在 Apple Watch 或蓝牙耳机上完成录音、同步到 iPhone、回放与储存空间管理。配对用户自有 Mac（开源公证客户端可于 `https://momoagent.im/download/` 免费获取）后，可使用本地 CoreML 语音转写、声纹识别、上下文对话、今日专刊、插画手账与长期记忆库。所有健康、日历、提醒事项、位置与运动权限均默认关闭、按需授权，数据仅留在用户自有设备中。

---

## 首次 App Store 审核重点风险与预案（提交前必看）

> ⚠️ 以下两项在 TestFlight 公测审核时通常较宽松，但在 **App Store 正式审核** 时是高频重点检查项，请提前确认应对方案：

### 1. Apple Watch `UIBackgroundModes: [audio, location]`（Guideline 2.5.4 & 5.1.5，已对标同类过审方案完成整改）
- **当前实现（默认关闭 + 真实地点上下文闭环）**：
  - Watch 端已零 HealthKit 链接、零 `workout-processing`，不会污染 Apple 健身圆环或体能训练记录。
  - `WatchRuntime.continuityEnabled` **默认 `false`**：首次安装并在 Watch 开始录音时**仅使用标准 `audio` 后台模式，不会弹出任何定位权限请求**。
  - 用户需主动进入 Watch「录音信息 → 地点上下文与自动续录」打开开关并授权后，才启动低功耗粗定位（3 km / 500 m）：一方面将录音期间的大致区域锚点回传至 iPhone「到访地点」与生活手账以补充独立戴表出门时的地点上下文，另一方面在通话/Siri 中断后 1 小时内辅助自动续录（电量 ≤10% 自动停用）。
- **应急预案**：
  - 如 App Store 审核仍针对 Watch `location` 后台模式提出额外问询，在审核回复中重申默认关闭与时间轴地点上下文用途；若仍被要求移除，可在 1 天内切回纯 `audio` 模式复审。

### 2. 伴侣型 App 的独立可用性与完整演示（Guideline 2.1 & 4.2）
- **现状**：iPhone 端核心 AI 对话、今日专刊、转写与记忆依赖配对的 Mac 后端；未配对 Mac 时审核员只能体验引导页、手表/蓝牙录音、时间轴列表与设置。
- **风险**：若审核员没有安装 macOS 端，容易以 2.1（Information Needed：无法测试完整功能）或 4.2（Minimum Functionality：仅靠 iPhone 端功能不足）打回要求补充材料。
- **缓解动作（务必在点提交前完成）**：
  1. 录制 **60–90 秒真机演示视频**（画面包含 Apple Watch 录音 → iPhone 同步 → Mac 配对与实时转写 → iPhone 聊天 / 今日专刊 / 记忆库），直接作为 **App Review Attachment** 上传至 App Store Connect（或在审核备注附上无登录墙的直链）。
  2. 在 App Store 描述首段明确说明：“MoMo Agent 是 Apple Watch、iPhone 与 Mac 三端协同的本地优先个人智能体，需搭配免费开源的 macOS 客户端使用完整本地转写与个人记忆功能。”
  3. 保持 `MoMoDistributionChannel = appstore`（见 `app-store-launch-kit.md`），防止审核员在沙盒环境中误触发 TestFlight 更新横幅（Guideline 2.2 / 2.5.2）。
