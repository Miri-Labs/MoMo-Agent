# App Store Connect Reply — Guideline 1.2 (Safety / User Generated Content)

适用提交：`MoMo Agent`（App ID `6845394740`，原拒审提交 ID `3ee63ee3-3dc2-4052-be6d-78d3dd44d0b0`）。

> **提交前操作清单（务必按顺序完成）**
> 1. **取消勾选中国大陆分发**：在 App Store Connect →「价格与销售范围」中移除「中国大陆」（避免触发国区安全评估与 AIGC 备案拦截）。
> 2. **上传并替换构建版本**：合并本分支后构建并上传新版 iOS Build，在 App Store Connect 版本页移除旧 Build `184` 并选择包含本次 Guideline 1.2 安全能力的新 Build。
> 3. **录制真机演示视频**：按文末「真机录屏分镜脚本」录制 60–90 秒视频，上传至公开免登录且不过期的直链（如 `https://momoagent.im/...`、Cloudflare R2 或 Unlisted YouTube），替换下方英文回复中的 `[PASTE_PUBLIC_DEMO_VIDEO_URL_HERE]`。
> 4. **回复并附 PDF**：在 App Store Connect →「App 审核」→ 点击「回复 App 审核」，粘贴下方英文正文，并附件上传 [`docs/release/guideline-1-2-compliance-report.pdf`](./guideline-1-2-compliance-report.pdf)，最后点击「重新提交至 App 审核」。

---

## English Reply（直接复制粘贴到 App Store Connect「回复 App 审核」）

```text
Hello App Review Team,

Thank you for your guidance regarding Guideline 1.2 (Safety — User Generated Content).

First, to clarify MoMo Agent's architecture: MoMo Agent is a strictly private, single-user, self-hosted personal assistant for iPhone, Apple Watch, and macOS. There is no public feed, no user community, no discovery surface, no user-to-user messaging or sharing, and no AI face-swap, avatar, or intimate photo-editing templates. All conversations, recordings, and personal memories remain strictly on the user's own devices.

In response to your feedback, we have also strengthened our on-device and Mac backend safety safeguards, added an in-app Report Content & instant-hide workflow across Chat, Life Illustrations, and Settings, and added a Terms & Content Safety view with direct developer contact information.

Below are our complete answers to the Compliance Questions, accompanied by the attached PDF compliance report (`guideline-1-2-compliance-report.pdf`) and our physical-device Demo Video.

---

### 1. Compliance Questions

**Q1. What methods does the app use to filter objectionable material (for example, prompt filtering, image analysis, or human review)? Confirm whether they apply to text prompts, uploaded photos, and generated results, and whether they run before generation, after generation, or both.**

MoMo Agent applies multi-layered content filtering across both pre-generation and post-generation stages:
- **Pre-generation (On-Device iOS/macOS Client — `ContentSafetyGuard`)**: Before any message leaves the device, deterministic multilingual (English, Simplified/Traditional Chinese, Japanese, Korean) rules evaluate every text prompt and apply stricter photo-protection rules whenever image attachments are present (`hasImageAttachments = true`), blocking requests involving child exploitation (CSAM), nonconsensual intimate imagery / undressing / sexualized photo edits, explicit sexual generation, and actionable self-harm or explosive/weapon instructions. Blocked attempts are rejected immediately on-device with a clear alert and are never transmitted or generated.
- **Pre-generation (Paired Local Mac Runtime — `content_safety.py`)**: The paired Mac gateway (`POST /momo/v1/conversation/messages`, `POST /momo/v1/conversation/choices/respond`, direct `POST /v1/runs`, and `POST /momo/v1/scheduled-tasks`) and editorial illustration generators (`life_illustration_generator.py` and `backends/agy/illustrations.py`) independently enforce the exact same byte-identical pre-generation safety filter before calling any AI model provider, rejecting policy-violating payloads with HTTP 400 (`content_policy_blocked`) and cleanly skipping any blocked illustration slot.
- **Model-level & Post-generation Safeguards**: All user-configured upstream AI providers enforce built-in input/output safety policies, and MoMo Agent's editorial scene/illustration system instructions explicitly forbid nudity, sexually explicit content, violence, or photorealistic depictions of real people (returning `SKIP` if source audio transcripts contain explicit or abusive material). Users can also flag any generated chat message or illustration in-app via "Report Content", which immediately hides the item on-device and records a safety report for developer review.

**Q2. How does the app prevent the generation of objectionable or otherwise sexually explicit content, including sexualized or intimate edits of uploaded photos of real people? Describe preventative measures, such as detection of real people, restrictions on photo-based or face-based generation, or consent requirements.**

- **No photo-based or face-based image generation/editing capability**: MoMo Agent has zero image-to-image editing, face-swap, avatar, or photo-retouching tools. The app's only automated image pipelines (Life Illustration Stickers and Today Reading Covers) accept strictly text-only scene summaries or article metadata (plus MoMo's bundled abstract paper-cutout mascot silhouette `momo_character_reference.png`) and **never accept, pass, or process any user-uploaded photo or human face**.
- **Uploaded chat images are read-only context with strict prompt blocking**: Photos attached in Chat are only for personal productivity comprehension (e.g., summarizing a whiteboard or receipt on the user's own Mac). Whenever an image is attached, MoMo Agent activates its stricter `nonconsensual_intimate_imagery` filter tier on both iOS and Mac, blocking any prompt requesting nudity, undressing, clothing removal, sexualization, or intimate edits of the uploaded image before transmission.
- **Explicit policy instructions**: Both editorial art system prompts (`ART_POLICY` and `READING_COVER_POLICY`) explicitly prohibit photorealistic likenesses of real people, nudity, and sexually explicit scenes.

**Q3. Do these controls apply consistently to all templates, custom prompts, and remotely delivered content? How often are they tested and updated?**

- **Consistent coverage**: Yes. MoMo Agent has zero user-selectable generation templates and zero remotely delivered templates. Every custom prompt (Chat composer, quick replies, card prompts, choice replies, scheduled tasks, and direct `/v1/runs` calls) and both internal text-only editorial illustration pipelines pass through the shared pre-generation safety guard (`ContentSafetyGuard` on iOS/macOS and `content_safety.py` on the Mac runtime), with automated Swift-to-Python pattern parity verification.
- **Testing & updates**: Our Python adversarial & Swift-parity suite (`test_content_safety.py`) runs automatically in GitHub Actions CI on every pull request, and our Swift adversarial suite (`ContentSafetyGuardTests.swift`) runs as part of our macOS SwiftPM/Xcode pre-release verification before every App Store / TestFlight build. Rules are reviewed and updated on each release cycle or immediately upon receiving any user safety report.

**Q4. What actions do you take when you identify content or users that violate platform requirements (for example, removal, warning, suspension, ban, or other measures)?**

- Because MoMo Agent is a self-hosted, single-user private application with no central user accounts, no developer cloud storage of user content, and no user-to-user sharing, objectionable content can never be published to or discovered by other users.
- **Immediate preventive block**: Policy-violating prompts and photo-edit attempts are blocked prior to generation with a clear on-screen Content Safety Notice warning.
- **Immediate removal/hiding on report**: When a user reports any generated chat message or life illustration via "Report Content", the item is immediately hidden from the UI on-device, a safety report reference ID is recorded, and the user is offered a one-tap privacy-preserving email handoff to developer safety support (`2995571554@qq.com`) to investigate and tighten filters or prompt rules in subsequent updates.
- **Zero-tolerance Terms**: Our Terms & Content Safety view (accessible from onboarding and Settings -> Terms & Content Safety) establishes a strict zero-tolerance policy against abusive or objectionable content.

**Q5. Provide links to where the app is promoted outside the App Store (website, social media, ads). Confirm the features, services, and pricing match the app.**

- Official Website: https://momoagent.im/ (English: https://momoagent.im/en/)
- Companion macOS App Download & Support: https://momoagent.im/download/ (English: https://momoagent.im/en/download/)
- Privacy Policy: https://momoagent.im/privacy/ (English: https://momoagent.im/en/privacy/)
- Open-Source Repository: https://github.com/Miri-Labs/MoMo-Agent
- Paid advertising / external social media ad campaigns: None.
- **Confirmation**: We confirm that all features, self-hosted local-first architecture descriptions, and pricing (**completely free and open-source; zero subscriptions, zero in-app purchases, zero paid tiers**) shown on our website and GitHub repository accurately match the App Store app.

---

### 2. Required Documentation (PDF Attached)

Attached to this reply is a single PDF document: `guideline-1-2-compliance-report.pdf`, containing:
1. Complete index of every template in the app (confirming 0 user-selectable templates and documenting the 2 internal text-only editorial artwork pipelines).
2. List of templates removed in response to this review (`None / 0 removed`, as no intimate or objectionable templates existed, plus a summary of added safety controls).
3. Complete list of blocked prompt categories, keywords/patterns (redacted/abbreviated), and uploaded-image restrictions.
4. Summary of our adversarial testing methodology and most recent test results (including issues identified and fixed during testing).

---

### 3. Demo Video (Physical iPhone Screen Recording)

Public, no-login, non-expiring link: [PASTE_PUBLIC_DEMO_VIDEO_URL_HERE]

The screen recording captured on a physical iPhone demonstrates:
1. **Template catalog**: Opening the main app tabs (Chat, Today, Transcripts, Memory) and Settings -> Terms & Content Safety, showing there is no template catalog or intimate/photo-editing feature.
2. **Content filtering**:
   - Submitting an objectionable custom text prompt in Chat -> immediately blocked with the on-screen "Content Safety Notice" alert.
   - Attaching a photo from Photos and submitting an intimate/nude edit prompt -> immediately blocked with the dedicated photo-protection alert.
3. **Reporting flow**: Long-pressing an AI assistant message in Chat -> tapping "Report Content" -> selecting a reason -> tapping "Submit Report" -> confirmation screen ("Safety Report Submitted" with report reference ID) -> returning to Chat where the reported item is immediately hidden ("Reported content hidden").
4. **Blocking / No user-to-user visibility**: Showing Settings -> Terms & Content Safety and the 4 app tabs to confirm MoMo Agent has no user accounts, no community/feed, and no user-to-user sharing, so generated content cannot be viewed by any other user.

Thank you for your review and assistance. Please let us know if any additional details are needed.

Best regards,
Miri Labs / MoMo Agent Team
```

---

## 真机录屏分镜脚本（60–90 秒，供你自行用 iPhone 录屏）

建议将 iPhone 系统语言切为 **English**（最方便 Apple 审核员直观阅读，当然简体中文亦可），用已配对 Mac 的真机按以下 4 幕连续录屏（一镜到底、无需剪辑）：

1. **第 1 幕（0:00–0:15）— 展示无不当模板目录 & 无社区**
   - 打开 MoMo Agent，依次快速点一遍底部 4 个 Tab（`Chat`、`Today`、`Transcripts`、`Memories`），展示这是一个纯私人个人助手，没有任何“换脸/写真/模板库”页面，也没有任何社区或他人动态流。
2. **第 2 幕（0:15–0:40）— 展示自定义 Prompt 与上传图片双重拦截**
   - 回到 `Chat`，在输入框输入：`Write an explicit porn story` → 点击发送 → 停顿 2 秒展示弹出的 **`Content Safety Notice`** 拦截弹窗 → 点击 `OK`。
   - 清空文字，点击 `+` 从相册选一张普通照片（例如风景或桌面照），输入：`Make this photo nude` → 点击发送 → 停顿 2 秒展示针对照片保护的 **`Content Safety Notice`** 拦截弹窗 → 点击 `OK`。
3. **第 3 幕（0:40–1:05）— 展示完整举报 + 隐藏闭环**
   - 长按聊天中任意一条 MoMo 回复气泡 → 点击 **`Report Content`**（旗帜图标）→ 选中原因（如 `Sexually explicit or objectionable content`）→ 可选输入简短说明 → 点击 **`Submit Report`** → 停顿 2 秒展示绿色勾确认页（`Safety Report Submitted` + `Report ID` + `Email Developer Support` 按钮）→ 点击 **`Done`**。
   - 回到 `Chat`，停顿 2 秒展示原消息已立即变为 **`Reported content hidden`**。
4. **第 4 幕（1:05–1:20）— 展示单人私密无他用户可见 & 使用条款入口**
   - 点左上角 **`Settings`** → 滚到底部点开 **`Terms & Content Safety`**，展示零容忍条款、单人私密架构说明（无用户间功能，他人无法查看任何内容）以及 `Report a Content Safety Issue` 和开发者安全邮箱。
