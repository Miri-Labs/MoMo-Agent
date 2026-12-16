# Android v0.8.38 对齐待办

与 [方案](../plan/android-v0838-parity.md) 成对维护。

- [x] done | P0 生产加固：Tailscale Release 严格明文放行策略（`StrictCleartextGuardInterceptor`）、Keystore 密钥缓存、Chat 切 Tab 保活与 `onRenderProcessGone` 恢复、Today 最旧日竞态与离线新增 ID 映射、Android 14/15 `CaptureForegroundService` 加固与单实例账本、远程桌面 `TextureView` 渲染与手势/排序修复、强制本地解绑 | 已通过 148/148 单元测试、Lint 0 错误与 Debug/R8 Release 构建验证
- [x] done | P1 核心功能对齐：Chat `pendingControls` 交互控制卡片/实时工具块/拍照与多图附件/完整任务详情、可拖拽变速音频播放器、跨天区间 Markdown 分享、凌晨折叠、实时总结卡片、说话人标注与声纹档案管理、Mac 语音转写设置、邮箱/飞书连接器、手机遥测同步、存储空间页、Markdown 记忆渲染与 `[[wiki-link]]` 跳转、触控板与非遮挡键盘 | 已完成四语 455 词条齐平并通过编译与合约测试
- [x] done | Android 端持续录音分片采集并上传 Mac CoreML 后端（`POST /context/v1/audio/chunks`、二进制 `batch` & `batch-status`，含 `CaptureForegroundService` 前台通知、WAL SQLite 账本与校验后安全回收） | 已通过 `AudioUploadCoordinatorTest` 与 Android 15 模拟器前台服务实测
- [x] done | 远程桌面支持 `POST /desktop/v2/offer` WebRTC 视频流与双 DataChannel（`momo-desktop-v1` / `momo-desktop-fast-v1`），含 SDP 净化、`TextureView` 1×–6× 缩放、触控板模式、非遮挡键盘与 `desktop/v1` MJPEG 自动回退 | 已通过 `MemoryTreeAndDesktopSdpTest` 与 Debug/R8 Release 验收
- [x] done | 离线待办与延伸阅读反馈持久化 Outbox 队列（`Mutex` 串行原子落盘，重启可恢复并按 FIFO 重放，新增待办自动映射服务端 ID，`X-MoMo-Prefetch: 1` 预取） | 已通过 `TodayOutboxTest` 与 `TodayAndV0838ContractTest`
- [x] done | 日/韩语（`values-ja`、`values-ko`）与英/中四语全部 455 个词条 100% 补齐 | 已通过四语词条一致性脚本校验与 Android Lint 0 错误校验
- [x] done | Release 构建开启 R8 代码与资源裁剪（`proguard-rules.pro` 覆盖序列化 / WebView Bridge / WebRTC）并接入严格明文拦截 | 已通过 `:app:assembleRelease` 与 `:app:lintVitalRelease`
- [x] done | 仅在升级时读取旧版 `EncryptedSharedPreferences`，迁移至原生 `AndroidKeyStore` AES-256-GCM 加密存储（`KeystoreVault.kt` + 密钥内存缓存 + 身份三元组 `checkpointSend`） | 已通过 `PairingStoreVaultTest` 与 Lint 校验
- [ ] open | 正式发布签名密钥配置、ABI 分包 / AAB 与 GitHub Actions CI 自动构建 | 完成标准：接入发布签名证书并在 CI 中自动产出单 ABI / AAB 签名包（可将 4-ABI 通用包 ~69 MB 降至 `arm64-v8a` ~23 MB）
- [ ] open | 真机配对与全链路端到端实测（连接真实运行中的 Mac `v0.8.38` 验证 Relay/Tailscale 扫码配对、今日刊、持续录音转写、语音听写、声纹录入、原音回听与 WebRTC 远程桌面） | 完成标准：在真实 Android 手机与 Mac `v0.8.38` 上跑通全部核心链路并留存验收记录
- [ ] open | 跨端后续能力：FCM 后台推送（需 Mac `push_notifications.py` 扩展 Android 通道）、Android 本机上下文采集（Health Connect / 日历 / 定位）与真地图瓦片足迹底图 | 完成标准：在两端协议确认后分阶段立项接入
