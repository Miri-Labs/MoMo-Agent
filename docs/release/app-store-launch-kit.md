# MoMo Agent App Store 上架全流程执行手册

更新日期：2026-12-22  
App Store Connect App ID：`6845394740`｜Bundle ID：`com.xiyee.momoagent.ios`｜Team ID：`KHGQ8M69XJ`

本文档沉淀所有 App Store 上架所需的元数据文案、问卷标准答案、合规流程、演示视频清单与最终发版步骤。其中可通过 API 预填的 App Store Connect 草稿项已同步写入 Version `1.0`（状态仍保持 `PREPARE_FOR_SUBMISSION`，不会自动提交审核）。

---

## 一、App Store Connect 商店文案（四语对齐）

> 字符上限核对：名称 ≤ 30 字符｜副标题 ≤ 30 字符｜宣传文本 ≤ 170 字符｜关键词 ≤ 100 字符（含英文逗号，无多余空格）。

### 1. 简体中文（`zh-Hans`，主语言）
- **名称**：`MoMo Agent`
- **副标题**：`全天候本地优先个人智能体`（12 字符）
- **宣传文本**：`让生活成为你的上下文。全天候无感记录、完全自托管的开源个人智能体——Apple Watch、iPhone 与 Mac 原生协同，打造会自己生长的长期记忆库。`（74 字符）
- **关键词**：`MoMo,个人智能体,AI助理,语音转写,录音,手账,记忆库,Apple Watch,效率,自托管`（48 字符）
- **隐私政策 URL**：`https://momoagent.im/privacy/`
- **营销 URL**：`https://momoagent.im/`
- **技术支持 URL**：`https://momoagent.im/download/`
- **版权**：`2026 Miri Labs`
- **分类**：主分类 `效率`（Productivity）｜副分类 `工具`（Utilities）

### 2. 英语（`en-US`）
- **Name**: `MoMo Agent: Personal AI`（23 chars；注：`en-US` 下纯名称 `MoMo Agent` 已被其他开发者账号占用，App Store 商店展示名须唯一，主屏幕图标名仍保持 `MoMo Agent`）
- **Subtitle**: `Local-First Personal AI Agent`（29 chars）
- **Promotional Text**: `Make life your context. An open-source, self-hosted personal agent uniting Apple Watch, iPhone, and Mac for all-day capture, private transcription, and long-term memory.`（169 chars）
- **Keywords**: `personal agent,AI assistant,voice notes,transcription,Apple Watch,journal,memory,local,self-hosted`（98 chars）
- **Privacy Policy URL**: `https://momoagent.im/en/privacy/`
- **Marketing URL**: `https://momoagent.im/en/`
- **Support URL**: `https://momoagent.im/en/download/`
- **Description**:
```text
Make life your context.

MoMo Agent is an open-source, local-first personal AI agent built natively for Apple Watch, iPhone, and Apple Silicon Mac. Your recordings, transcripts, and long-term memories stay on your own devices—with zero developer cloud storage and no tracking.

KEY FEATURES
• Effortless All-Day Capture (Apple Watch & Bluetooth Earphones): Tap once on Apple Watch or capture via Bluetooth earphones with offline buffering, quick markers, and fast sync to your iPhone.
• Local-First Mac Companion Backend: Pair with the free, open-source MoMo Agent macOS app (momoagent.im/en/download) to run CoreML speech transcription, speaker recognition, and context organization locally on your own Mac.
• Context-Aware MoMo Chat: Ask questions, follow up on promises, and review conversations without repeating background context every time.
• Personalized "Today" Digest: Bring together sleep rhythm, daily highlights, action items, and optional Calendar, Reminders, Health, and location context in one calm morning view.
• Illustrated Transcript Timeline & Audio Playback: Revisit your day with generated journal illustrations, place journeys, speaker-labeled transcripts, and instant original-audio playback.
• Growing Markdown Memory Vault: Organize people, projects, and preferences into transparent, editable Markdown notes you fully own and can delete anytime.
• Private Encrypted Sync & Remote Mac Control: Connect your iPhone and Mac over LAN, embedded Tailscale, or end-to-end encrypted relay—no developer account required.

Note: Apple Watch and iPhone recording, sync, and playback work standalone. Full local speech transcription, memory organization, and AI chat require pairing with the free open-source MoMo Agent macOS app on your Apple Silicon Mac and your own AI model provider credentials.
```

### 3. 日语（`ja`）
- **名称**：`MoMo Agent`
- **サブタイトル**：`ローカル優先のパーソナルAIエージェント`（20 chars）
- **プロモーション用テキスト**：`日常すべてをコンテキストに。Apple Watch・iPhone・Mac が連携するオープンソース＆ローカル優先のパーソナル AI エージェント。`（74 chars）
- **キーワード**：`MoMo,パーソナルAI,AIアシスタント,文字起こし,録音,日記,メモリ,Apple Watch,仕事効率化`（54 chars）
- **プライバシーポリシー URL**：`https://momoagent.im/en/privacy/`
- **マーケティング URL**：`https://momoagent.im/en/`
- **サポート URL**：`https://momoagent.im/en/download/`

### 4. 韩语（`ko`）
- **이름**：`MoMo Agent`
- **부제**：`로컬 우선 개인 AI 에이전트`（15 chars）
- **프로모션 텍스트**：`일상을 컨텍스트로. Apple Watch, iPhone, Mac이 네이티브로 연결되는 오픈소스 로컬 우선 개인 AI 에이전트.`（70 chars）
- **키워드**：`MoMo,개인 AI,AI 비서,음성 전사,녹음,일기,메모리,Apple Watch,생산성,셀프호스팅`（54 chars）
- **개인정보 처리방침 URL**：`https://momoagent.im/en/privacy/`
- **마케팅 URL**：`https://momoagent.im/en/`
- **지원 URL**：`https://momoagent.im/en/download/`

---

## 二、App Store Connect「App 隐私（Privacy Nutrition Labels）」逐项填表指南

> Apple App Store Connect REST API 不支持直接写入 App Privacy 问卷，必须在 App Store Connect 网页端 **App 隐私（App Privacy）** 页面手工勾选并点击「发布」。

### 核查结论与填写策略
MoMo Agent **不运营开发者云端数据收集服务器**，不含广告 SDK / IDFA / 第三方统计 SDK。所有录音、健康、日历、提醒、位置与运动数据仅在用户自己的 Apple Watch、iPhone 与 Mac 之间传输。

但根据 Apple《[App 隐私详细信息](https://developer.apple.com/app-store/app-privacy-details/)》定义，请特别核对两类边界：
1. **推送通知（APNs Device Token）**：通过 `push.momoagent.im` 向用户设备下发 APNs 推送，中继会持有设备 Push Token 与 7 天投递去重记录（属于 `Device ID` / 设备标识，仅用于 `App Functionality`，不关联用户身份、不用于追踪）。
2. **用户手动触发的脱敏诊断上传（`diag.momoagent.im`）**：在「设置 → 问题诊断」中，仅当用户主动点击「一键上传诊断日志」时上传脱敏后的技术运行日志（不含聊天正文、转写、记忆或密钥，14 天后自动清除）。建议在 App Privacy 问卷中一并诚实申报 `Diagnostics → Other Diagnostic Data`（App Functionality / Not Linked / Not Tracking），确保零争议。
3. **第三方 AI 模型调用**：由用户自有 Mac 直接向用户自行配置的 AI 服务商发起（iPhone 端不直接发送给固定开发者后端），不属于开发者收集的数据。

因此推荐在 App Privacy 问卷中按如下**诚实且最小化**方式填写：

1. **您或您的第三方合作伙伴是否会从此 App 收集数据？**
   - 推荐选择：**是（Yes）** → 勾选以下 2 项：
     - **标识符（Identifiers） → 设备 ID（Device ID）**
       - 用途：**App 功能（App Functionality）**（仅用于 `push.momoagent.im` APNs 推送通知路由）
       - 是否与用户身份关联：**否（Not Linked to the User）**
       - 是否用于追踪：**否（Not Used for Tracking）**
     - **诊断（Diagnostics） → 其他诊断数据（Other Diagnostic Data）**
       - 用途：**App 功能（App Functionality）**（仅当用户主动点击一键上传脱敏诊断包至 `diag.momoagent.im` 时发送，14 天自动清理）
       - 是否与用户身份关联：**否（Not Linked to the User）**
       - 是否用于追踪：**否（Not Used for Tracking）**
2. **所有其他类目（联系信息、健康与健身、财务信息、位置、敏感信息、联系人、用户内容、浏览历史、搜索历史、使用数据）**：**全部不勾选**（均仅保留在用户自有设备本地）。
3. **隐私政策 URL**：确认中英文已填写 `https://momoagent.im/privacy/` 与 `https://momoagent.im/en/privacy/`。

---

## 三、年龄分级（Age Rating）与内容版权

- **内容版权（Content Rights）**：`不含有、不展示且不访问第三方内容`（`DOES_NOT_USE_THIRD_PARTY_CONTENT`）
- **年龄分级（Age Rating）**：所有暴力、色情、赌博、恐怖、烟酒毒品、医疗/治疗信息、竞赛、战利品箱、广告、年龄验证、社交媒体均填 **无 / 否**；预计结果为 **4+**（若因自由对话/AI 聊天被 Apple 要求标注 `Unrestricted Web Access` 或 `Messaging and Chat`，按审核反馈复核即可，默认保持诚实准确）。

---

## 四、定价、发行地区与中国大陆 ICP 备案策略

1. **定价**：免费（Free / USD $0.00）。
2. **中国大陆（`CHN`）发行要求**：
   - 中国工信部与 Apple 政策要求在中国大陆 App Store 上架联网类 App 须在 App Store Connect 填写 **App ICP 备案号**。
   - **建议分两阶段上线（最快拿到上架资格）**：
     - **阶段 1（海外全球首发）**：在「定价与销售范围」中选择**除中国大陆以外的全部国家/地区**，无需等待 ICP 备案即可直接提审并在美区、港区、日区、台区等 170+ 地区上线！
     - **阶段 2（补齐中国大陆）**：因 `.im` 域名不可办理工信部 ICP 备案，需使用列入工信部白名单的域名（如 `.cn` / `.com`）及中国大陆境内云服务器，通过阿里云/腾讯云等接入商完成 iOS App（Bundle ID `com.xiyee.momoagent.ios`、公钥/指纹）的工信部 App ICP 备案与 AIGC 合规材料（详见 [china-icp-and-compliance-guide.md](china-icp-and-compliance-guide.md)），取得备案号后填入 App Store Connect →「中国大陆合规信息」，再勾选开放中国大陆区。

---

## 五、出口合规（Export Compliance）与开源加密备案

- 代码已在 `Info.plist` 中声明 `ITSAppUsesNonExemptEncryption = false`（与历次 TestFlight Build 162–167 保持一致）。
- MoMo Agent 是公开开源软件（`https://github.com/Miri-Labs/MoMo-Agent`），仅使用标准 HTTPS/TLS 与开源私网加密（Tailscale/WireGuard/NaCl）。
- 如需满足美国 EAR § 742.15(b) / § 740.13(e) 开源公开加密代码免许可通知要求，只需发一封一次性通知邮件至 `crypt@bis.doc.gov` 与 `enc@nsa.gov`，正文附上开源仓库地址 `https://github.com/Miri-Labs/MoMo-Agent` 即可（无需年度报告或 ERN 审批）。

---

## 六、App Review 审核演示视频脚本（60–90 秒，提交前录制）

> 在 App Store Connect → Version 1.0 → App Review Information → Attachment 上传（≤ 500 MB，`.mp4` / `.mov`），大幅降低 2.1 / 4.2 拒审概率。

| 时间段 | 画面内容 | 目的 |
| --- | --- | --- |
| 0:00–0:12 | iPhone 首次启动欢迎引导页 → 点击「稍后配对」展示未配对状态下的 4 个 Tab 与设置页「隐私政策」入口 | 证明无需账号、无崩溃、符合 5.1.1 |
| 0:12–0:28 | Apple Watch 点击开始录音、打标记、停止录音 → 切回 iPhone 转录页看到音频已同步并可本地播放 | 证明独立采集与 WatchConnectivity 真实可用 |
| 0:28–0:45 | 打开 macOS 端 MoMo Agent 展示配对二维码 → iPhone 扫码配对并确认连接成功 | 证明伴侣 Mac 端配对流程完整 |
| 0:45–1:05 | Mac 完成本地转写 → iPhone 展示「今日专刊」、带插画与说话人的「转录时间轴」、原音回放、以及「记忆库」 | 证明全部核心功能真实落地 |
| 1:05–1:20 | 在 iPhone 聊天页向 MoMo 提问并收到带来源引用的上下文回复；顺带展示设置页健康/日历/地点均为可选开关 | 证明个人上下文闭环与权限按需授权 |

---

## 七、正式发版构建与提交检查清单（Ready-to-Submit Runbook）

在准备正式提交 `1.0.0` 前，按顺序核对：

1. **核对 Apple Watch「地点上下文与自动续录」**：已默认关闭（普通录音仅走 `audio` 且不弹定位窗），开启后记录 3 km 粗略区域上下文补充时间轴/手账并辅助 1 小时内中断续录；如审核仍有问询按 [app-review-notes.md](app-review-notes.md) 回复或切换纯 `audio` 预案。
2. **确认官网 `momoagent.im/privacy/` 已同步更新**（移除旧 Watch HealthKit 描述，补齐 `diag.momoagent.im` 可选脱敏诊断上传说明）。
3. **仅在明确准备发版时**，按 `AGENTS.md` 规则更新 `Config/App.xcconfig` 版本号（例如 `MARKETING_VERSION = 1.0.0`，递增 `CURRENT_PROJECT_VERSION`）。
4. **使用 App Store 专用构建配置防止审核沙盒误弹 TestFlight 横幅**：
   - `project.yml` 与 `Apps/iPhoneApp/Resources/Info.plist` 已显式声明 `MoMoDistributionChannel = "$(MOMO_DISTRIBUTION_CHANNEL)"`（`Config/App.xcconfig` 默认为 `auto`，`Config/Beta.xcconfig` 设为 `testflight`）。在 App Store 正式包发布 xcconfig（或 `xcodebuild archive` 构建参数）中设置 `MOMO_DISTRIBUTION_CHANNEL=appstore`，即可将 `appstore` 写入打包后的 `Info.plist`，强制走 App Store 通道（同时在 `versions.json` 补齐 `iosAppStore` 字段）：
   ```json
   {
     "schemaVersion": 1,
     "updatedAt": "2026-12-14T12:00:00Z",
     "ios": {
       "channel": "testflight",
       "latestVersion": "0.8.41",
       "latestBuild": 167,
       "url": "https://testflight.apple.com/join/CyXeY2MP"
     },
     "iosAppStore": {
       "channel": "appstore",
       "latestVersion": "1.0.0",
       "latestBuild": 168,
       "url": "https://apps.apple.com/app/id6845394740"
     }
   }
   ```
5. **一键 CI 归档、静态终检并上传 App Store Connect**（合入 `main` 后执行，不会自动创建 GitHub Release 或挂入 TestFlight 公测组）：
   ```bash
   gh workflow run release.yml --ref main -f build_mac=false -f build_ios_appstore=true
   ```
   （本地如需手动校验归档产物，可运行：）
   ```bash
   python3 -B Tests/Support/verify-release-bundle.py --app <path-to-MoMoAgent.app> --variant appstore --output /tmp/momo-release-audit.json
   ```
6. **App Store Connect 网页端最终人工确认 4 件事**：
   - [ ] 核对并点击发布 **App 隐私（App Privacy）** 问卷
   - [ ] 核对 **定价（免费）与销售范围（是否先排除中国大陆）**
   - [ ] 核对已上传的 **iPhone 6.9"（`1320×2868`）与 Apple Watch（`416×496`）四语商店截图**（可随时用 `docs/release/render-app-store-screenshots.py` 重新渲染），并上传 **60–90 秒审核演示视频**
   - [ ] 选中 `1.0.0` 构建包，复核全部字段后点击 **添加以供审核（Submit for Review）**
