# MoMo Agent Privacy Policy

- Effective Date: December 22, 2026
- Platforms: iPhone, Apple Watch & macOS
- Maintainer: Miri Labs (Open-source repository: `https://github.com/Miri-Labs/MoMo-Agent`)
- Privacy & Support Email: `2995571554@qq.com`
- Published URL: `https://momoagent.im/en/privacy/`

MoMo Agent is an open-source, local-first personal agent. Your recordings, transcripts, Markdown memories, and personal context stay on your own devices—with no developer-hosted cloud storage, no ads, and no cross-app tracking.

- **Zero developer cloud**: We do not operate central servers that collect or retain your audio, chats, or memories.
- **Opt-in permissions only**: Health, Calendar, Reminders, Location, Motion, and external connectors are off by default until you enable them.
- **Full local ownership**: Your data stays in standard local files on your devices and can be exported or deleted anytime.

## 1. Data We Do Not Collect

MoMo Agent requires no developer account to open or use. We do not collect, sell, rent, or broker your recordings, messages, contacts, health metrics, or location data, and we include no third-party advertising SDKs, analytics trackers, or IDFA tracking.

## 2. Device Permissions & Local Data Processing

All Apple platform permissions are optional and processed locally across your own paired devices only when you grant access:

- **Microphone & Audio Recordings**: Captured only when you start recording on Apple Watch, Bluetooth earphones, or iPhone, or use voice input / voiceprint enrollment. Audio is synced solely to your own paired iPhone and Mac for local transcription and playback.
- **Camera & Photo Library**: Accessed only when you scan your Mac pairing QR code, capture a photo, or select images to attach to a chat message.
- **Apple Health (HealthKit, Optional, iPhone only)**: When enabled by you, reads recent sleep, workouts, Activity rings, steps, heart rate, HRV, blood oxygen, respiratory rate, and environmental audio levels in read-only mode (`toShare: []`) and syncs them only to your paired Mac; MoMo Agent never writes or modifies Health records, and Apple Watch does not access or link HealthKit. Health data is never used for advertising, marketing, or data brokering, nor shared with third-party data brokers.
- **Calendar & Reminders (Optional)**: When authorized, reads calendar events and incomplete reminders in read-only mode on iPhone and syncs them to your paired Mac to help understand your schedule; the iPhone app never modifies your Calendar or Reminders.
- **Location & Motion Activity (Optional, Off by Default)**: On iPhone, when enabled, records low-power visit locations and motion states (walking, running, cycling, automotive) and syncs them only to your paired Mac; you can disable or clear these records at any time. On Apple Watch, "Location Context & Auto-Resume" is off by default; only when you explicitly enable and authorize it does Watch record low-power coarse (~3 km) region context during recording (enriching your timeline and life journal alongside iPhone Visits and helping auto-resume for up to 1 hour after calls or Siri interruptions, without writing workouts or Activity rings).
- **Local Network, Private Sync & Push Notifications**: Your iPhone and Mac communicate directly over LAN, embedded Tailscale, or end-to-end encrypted relay between your own devices. Apple Push Notification service (APNs) tokens routed through `push.momoagent.im` are used solely to deliver fixed-copy replies and reminders without message content (delivery deduplication records expire after 7 days).
- **Privacy-Safe Technical Diagnostics & Optional Upload**: The app stores lightweight technical diagnostics (containing zero message text, transcripts, memories, or secrets) locally and syncs them to your paired Mac. Only when you explicitly tap "Upload Diagnostics" in Settings does it upload a redacted diagnostics ZIP to `diag.momoagent.im` to help troubleshoot issues; uploaded bundles are automatically deleted after 14 days. Optional Apple crash reports are controlled by your iOS system settings.

## 3. User-Selected AI Model Providers & Connectors

When you chat with your agent or run AI summaries, only the context required for your request is sent directly from your own Mac to the AI model provider you configured (such as OpenAI / Codex, Anthropic / Claude, DeepSeek, or a custom endpoint) under your own account or API key and governed by that provider's privacy policy. MoMo Agent developers never see or store your requests.

Optional third-party connectors (such as email or Feishu access using your own credentials/OAuth) are disabled by default and can be disconnected and purged locally at any time.

## 4. Storage, Retention & Deletion

All recordings, transcripts, voiceprints, and Markdown memories live on your own Apple Watch, iPhone, and Mac (by default under `~/Library/Application Support/MoMoAgent` on macOS).

You can disable any data source, delete individual records, or erase all data at any time by uninstalling the apps and deleting that local directory. Local deletion does not retract data already transmitted to your chosen third-party AI provider.

## 5. Children's Privacy & Policy Updates

MoMo Agent is not directed to children under 13 (or the applicable age of digital consent in your region), and we do not knowingly collect personal data from children. If our data practices change, we will update this page and revise the effective date above.

## 6. Contact

If you have questions about this Privacy Policy, app permissions, or data deletion, please reach out:

- Privacy & support email: `2995571554@qq.com`
- Open-source repository: `https://github.com/Miri-Labs/MoMo-Agent`
