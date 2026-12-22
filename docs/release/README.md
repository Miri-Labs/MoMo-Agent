# MoMo Agent App Store 上架与审核材料

更新日期：2026-12-22。适用范围：iPhone + Apple Watch（App Store ID `6845394740`，Bundle ID `com.xiyee.momoagent.ios`）及配对的 Apple Silicon Mac 后端。

> 历史注记：2026-10-15 的初版文档针对旧的“手机本地 SenseVoiceSmall + Pi Agent”架构，现已按当前 **Apple Watch + iPhone + Mac 本地优先架构** 全面重写，并与线上官网 `https://momoagent.im/privacy/` 保持一致。

## 文件索引

- [中文隐私政策](privacy-policy.zh-CN.md)（对应线上 `https://momoagent.im/privacy/`）
- [English Privacy Policy](privacy-policy.en.md)（对应线上 `https://momoagent.im/en/privacy/`）
- [App Review 审核说明与风险预案](app-review-notes.md)（中英文审核备注、权限说明与 2.5.4 / 4.2 风险排查）
- [App Store 上架全流程执行手册](app-store-launch-kit.md)（四语商店元数据、App Privacy 问卷逐项答案、年龄分级、出口合规、中国大陆 ICP 备案策略、审核演示视频脚本与发版命令）
- [中国大陆 APP ICP 与合规备案指南](china-icp-and-compliance-guide.md)（`.im` 域名限制、iOS 证书公钥/指纹提取命令、ICP/公安/AIGC 备案路径）
- [App Store 商店截图渲染脚本](render-app-store-screenshots.py)（基于官方 Apple 设备边框与最新原生界面生成 `zh-Hans`/`en-US`/`ja`/`ko` 四语 iPhone 6.9" `1320×2868` 与 Apple Watch `416×496` 截图）

## 代码与构建合规摘要

以下合规项已随源码与静态检查脚本 (`Tests/Support/verify-release-bundle.py`) 固化：

| 合规领域 | 当前实现与代码证据 |
| --- | --- |
| 隐私清单（Required Reason APIs） | iPhone（`Apps/iPhoneApp/Resources/PrivacyInfo.xcprivacy`）、Watch（`Apps/WatchApp/Resources/PrivacyInfo.xcprivacy`）与 Watch Widget（`Apps/WatchWidget/Resources/PrivacyInfo.xcprivacy`）均声明 `NSPrivacyTracking = false` 及全部已用 API 原因（DiskSpace `85F4.1`/`E174.1`、FileTimestamp `C617.1`、SystemBootTime `35F9.1`、UserDefaults `CA92.1`）。 |
| 出口合规（Encryption） | `project.yml` 及三端 `Info.plist` 均声明 `ITSAppUsesNonExemptEncryption = false`（使用系统 HTTPS/TLS 及公开开源仓库代码）。 |
| 应用内隐私政策与支持入口（Guideline 5.1.1） | `Apps/iPhoneApp/Features/Settings/SettingsView.swift` 在「关于与隐私」区块提供「隐私政策」与「帮助与支持」外链，按系统语言自动跳转 `momoagent.im/privacy/` 或 `momoagent.im/en/privacy/`。 |
| 权限提示文案与多语言一致 | `Apps/iPhoneApp/Resources/InfoPlist.xcstrings` 与 `Apps/WatchApp/Resources/InfoPlist.xcstrings` 已对齐真实读写行为（日历与提醒事项为只读同步、相机含扫码与聊天拍照、麦克风含蓝牙耳机/声纹/语音输入）并覆盖 `zh-Hans` / `en` / `ja` / `ko`。 |
| Apple Watch 地点上下文与自动续录 | PR #348 已彻底移除 Watch 端 HealthKit / `HKWorkoutSession`（不写入体能训练或健身圆环）；Watch「录音信息 → 地点上下文与自动续录」**默认关闭（严格按需开启）**，普通录音仅走标准 `audio` 后台模式且零定位弹窗；用户手动开启后以低功耗记录大致区域（同步至 iPhone「到访地点」与生活手账）并在通话/Siri 中断后 1 小时内辅助自动续录（电量 ≤10% 自动停用）。 |
| 更新检查频道隔离（Guideline 2.2 / 2.5.2） | `project.yml` 与 iPhone `Info.plist` 声明 `MoMoDistributionChannel = "$(MOMO_DISTRIBUTION_CHANNEL)"`（`Config/App.xcconfig` 默认 `auto`，`Config/Beta.xcconfig` 为 `testflight`）；归档 App Store 包时传入 `MOMO_DISTRIBUTION_CHANNEL=appstore`，由 `Apps/iPhoneApp/Features/Updates/PhoneUpdaterCore.swift` 覆盖沙盒检测、优先解析 `versions.json` 的 `iosAppStore` 字段，并强制 App Store 频道仅允许 `apps.apple.com` 域名。 |
| 无广告 / 无追踪 / 无自有账号 | 生产代码中未接入广告 SDK、IDFA、第三方行为统计或开发者云端账号系统；Gmail 等外部连接器采用 `MoMoGmailAuthentication = userProvided`（用户自带凭据）；仅推送网关（`push.momoagent.im`）与用户主动触发的一键脱敏诊断上传（`diag.momoagent.im`，14 天自动清理）经过 Cloudflare Workers 网关。 |
