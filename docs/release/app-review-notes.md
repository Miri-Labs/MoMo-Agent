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
- Location & Motion (Optional): On iPhone, low-power visit and transit activity context synced strictly to the user's own Mac (can be disabled or cleared anytime in Settings). On Apple Watch, optional coarse low-power background location continuity (`Watch -> More -> Call-Interruption Protection`) is used without writing HealthKit workouts or storing Watch coordinates.
- Background Processing / Fetch / Remote Notifications: Used to deliver queued audio/context sync to the paired Mac and receive APNs notifications for completed agent replies and reminders via `push.momoagent.im`.
- Optional Diagnostics Upload: Users can manually tap "Upload Diagnostics" in Settings to upload a redacted technical diagnostics ZIP (zero chat text, transcripts, memories, or secrets) to `diag.momoagent.im` (auto-deleted after 14 days). Nothing is uploaded automatically.

EXPORT COMPLIANCE
MoMo Agent is publicly available open-source software using standard OS HTTPS/TLS and open-source private-network encryption (Tailscale/WireGuard/NaCl) exclusively for private device-to-device synchronization. ITSAppUsesNonExemptEncryption is set to false.
```

---

## 中文审核说明参考（内部对照）

MoMo Agent 是一款面向 Apple Watch、iPhone 与 Apple Silicon Mac 的开源本地优先个人智能体。无需注册账号即可打开使用：首次启动可观看欢迎演示，点击「稍后配对」即可直接进入主界面，在 Apple Watch 或蓝牙耳机上完成录音、同步到 iPhone、回放与储存空间管理。配对用户自有 Mac（开源公证客户端可于 `https://momoagent.im/download/` 免费获取）后，可使用本地 CoreML 语音转写、声纹识别、上下文对话、今日专刊、插画手账与长期记忆库。所有健康、日历、提醒事项、位置与运动权限均默认关闭、按需授权，数据仅留在用户自有设备中。

---

## 首次 App Store 审核重点风险与预案（提交前必看）

> ⚠️ 以下两项在 TestFlight 公测审核时通常较宽松，但在 **App Store 正式审核** 时是高频重点检查项，请提前确认应对方案：

### 1. Apple Watch `UIBackgroundModes: [audio, location]` + `CLBackgroundActivitySession`（Guideline 2.5.4 & 5.1.5）
- **当前实现（PR #348 已移除 Watch HealthKit / `HKWorkoutSession`）**：
  - Watch 端已零 HealthKit 链接、零 `workout-processing`，不会污染 Apple 健身圆环或体能训练记录。
  - 当前通过 `CLBackgroundActivitySession` + 3km 粗定位实现「通话防断保护」（不读取或保存手表坐标，手表端「更多 → 通话防断保护」可关闭，1 小时超时及低电量自动释放）。
- **残留审核风险与应对策略**：
  - 当前 `continuityEnabled` 默认为 `true` 且手表 `NSLocationWhenInUseUsageDescription` 直接描述为“用低功耗定位维持后台连续性”，App Store 正式审核易以 2.5.4 / 5.1.5 质疑定位未直接服务于位置功能。
  - 提审前建议参考同类已过审产品做法（默认关闭 + 与用户主动开启的地点上下文功能联动，或在首发包中移除 Watch `location` 后台模式仅保留 `audio`）。

### 2. 伴侣型 App 的独立可用性与完整演示（Guideline 2.1 & 4.2）
- **现状**：iPhone 端核心 AI 对话、今日专刊、转写与记忆依赖配对的 Mac 后端；未配对 Mac 时审核员只能体验引导页、手表/蓝牙录音、时间轴列表与设置。
- **风险**：若审核员没有安装 macOS 端，容易以 2.1（Information Needed：无法测试完整功能）或 4.2（Minimum Functionality：仅靠 iPhone 端功能不足）打回要求补充材料。
- **缓解动作（务必在点提交前完成）**：
  1. 录制 **60–90 秒真机演示视频**（画面包含 Apple Watch 录音 → iPhone 同步 → Mac 配对与实时转写 → iPhone 聊天 / 今日专刊 / 记忆库），直接作为 **App Review Attachment** 上传至 App Store Connect（或在审核备注附上无登录墙的直链）。
  2. 在 App Store 描述首段明确说明：“MoMo Agent 是 Apple Watch、iPhone 与 Mac 三端协同的本地优先个人智能体，需搭配免费开源的 macOS 客户端使用完整本地转写与个人记忆功能。”
  3. 保持 `MoMoDistributionChannel = appstore`（见 `app-store-launch-kit.md`），防止审核员在沙盒环境中误触发 TestFlight 更新横幅（Guideline 2.2 / 2.5.2）。
