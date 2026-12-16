# Android 客户端对齐 Mac v0.8.38 方案（生产级完整对齐与深度加固）

状态：done
当前切片：对齐上游 `Miri-Labs/MoMo-Agent` 最新 `v0.8.38`（提交 `416ca942`）的 Mac 后端协议与移动端全量核心体验，完成 P0 阻塞问题全量修复（Tailscale Release 明文放行与严格拦截、Keystore UI 线程卡顿、Chat WebView 切 Tab 销毁与崩溃恢复、Today 最旧日期竞态与离线新增 ID 映射、Android 14/15 前台录音服务、远程桌面 `TextureView` WebRTC 渲染与手势取消 Bug、强制本地解绑清理）及 P1 产品能力补齐（Chat 交互控制卡片/实时工具块/相机与多图附件/完整任务详情、可拖拽变速音频播放器、跨天区间 Markdown 分享、凌晨折叠、实时总结卡片、说话人标注与声纹档案库、Mac 语音转写设置、邮箱/飞书连接器、手机状态遥测同步、存储空间页、全屏渲染 Markdown 与 `[[wiki-link]]` 跳转、墨卡托足迹图、触控板模式与非遮挡底栏键盘）。

## 现状与目标

上游自 Android PR #71（`0.6.1`）后合并了 616 个提交至 `v0.8.38`。本次实现完成了以下模块与生产级加固：

1. **安全、网络与存储层（P0 加固）**：
   - `res/xml/network_security_config.xml` & `data/AgentApi.kt`：`StrictCleartextGuardInterceptor` 强制拦截一切公网/非受信任 `http://`，仅精确放行环回与 WireGuard 加密的 Tailscale `http://100.64.0.0/10:8767`，彻底修复 Release 包下 Tailscale 直连失败。
   - `data/KeystoreVault.kt` & `data/PairingStore.kt`：原生 `AndroidKeyStore` AES-256-GCM 叠加内存 `SecretKey` 缓存消除 Binder 同步卡顿；支持 `dayStartHour`、设备遥测开关、`momoagent://` 深链与夜间冷启动主题（`values-night/themes.xml`）。
   - `data/RelayCipher.kt` & `data/RelayTransport.kt`：与 Mac `Apps/MacApp/Access/relay_crypto.py` 字节级兼容的 `relay-e2e/v1`；追踪并自动回收全部溢出房间，放宽首包超时下限（3s）并仅对幂等流重试；修复 `desktopFrames` Relay 错误丢失。
   - `data/ConnectionRoutes.kt` & `ui/AppViewModel.kt`：`ConnectionRouteCatalog` 全程线程安全同步并保留 `ReportedDirectEndpoint.tlsSHA256`；新增解绑失联时的「强制本地移除」与完整本地数据/录音/账本异步清理；新增 `DeviceTelemetrySync` 同步电量/低电量/热状态/剩余存储/音频路由至 Mac `POST /context/v1/device-telemetry`。
   - `ui/QrScanner.kt` & `remote/PairingManager.kt`：不吞 `CancellationException`、安全关闭 MLKit 扫码器、配对传入真实设备名、终态自动清理 pending 状态。
2. **持续录音采集与 Mac CoreML 音频管线**：
   - `capture/CaptureForegroundService.kt`：改为 `START_NOT_STICKY` + 空 Intent 守卫与 API 30 权限分支（消除 Android 14/15 `SecurityException`）、单色状态栏通知图标 `ic_stat_momo`、有界 `PARTIAL_WAKE_LOCK`、`AudioFocus` 来电暂停恢复、异步 SHA-256 与账本落盘缩小 60s 切段空窗、启动自动回收孤儿 `.m4a` 分段。
   - `data/AudioChunkLedger.kt` & `remote/AudioUploadCoordinator.kt`：进程级单实例 WAL SQLite 账本，排除 `failed` 终态消除无限 12s 轮询，接入 `STATE_MISSING` 与 64 MB 本地保留预算自动清理；AIMD 单段探测 + 二进制批量帧（12 段 / 3.2 MB）+ `batch-status` 校验回滚。
3. **对话层、交互控制与媒体附件**：
   - `ui/MainScreen.kt`、`ui/ChatWebView.kt`、`remote/ConversationStore.kt`、`ui/ChatScreen.kt`、`ui/Composer.kt`：切 Tab 保持 `ChatScreen` 挂载不销毁 WebView；WebView 与预览器增加 `onRenderProcessGone` 崩溃自动重建；阅读位置内存缓存 + 异步防抖落盘；草稿/附件输入不再触发 WebView `renderFrame` 整帧重绘；新增流式 `tool.started`/`completed`/`failed` 实时工具块与 `pendingControls` 交互卡片（授权一次/始终/拒绝、澄清输入、接管电脑直达桌面、未知状态核对、失败汇报重试、Mac 卡顿提示）；输入栏保留语音听写常驻、拍照（`TakePicture`）、最多 4 张多图选择与通用文本/代码文档读取；任务详情完整展示 `todos` 清单与可预览交付附件。
4. **今日 / 转录 / 声纹 / 生活插画 / 记忆**：
   - `remote/TodayStore.kt` & `ui/TodayScreen.kt`：冷启动异步磁盘恢复并防竞态（`restoreJob.join()`）；离线新增待办重放后自动将本地 `tdm_local_*` ID 映射为 Mac 服务端真实 ID 并更新队列中后续操作；修复 `HorizontalPager` 竞态；延伸阅读支持收藏（`saved`）与 `momoagent://source/` 跳转转录。
   - `remote/AudioPlaybackManager.kt` & `remote/ContextStore.kt` & `ui/TranscriptsScreen.kt`：升级为可拖拽进度、暂停恢复、1.0×/1.25×/1.5×/2.0× 变速与错误可见的 `AudioMiniPlayerBar`，修复超过 8 秒片段截断问题；支持「分享」跨天自定义起止时间导出单个 Markdown、按 `dayStartHour` 折叠凌晨片段、实时查询/轮询总结卡片、重转写失败显式反馈，以及点击说话人标签原地标注/录入声纹/排除错误归属。
   - `ui/SettingsSubScreens.kt` & `ui/SettingsScreen.kt`：新增 Mac 语音与转写设置（自动转写、语言偏好、热词、保留期、VAD/声纹阈值）、说话人与声纹档案管理（新建/删除、手机录音录入样本、试听样本、全局重匹配）、外部连接器（邮箱 Composio Key + Gmail/Outlook OAuth 轮询 + 同步/断开、飞书状态与同步/断开）及本地存储空间分布页。
   - `ui/MemoryScreen.kt` & `ui/LifeIllustrationStrip.kt`：记忆详情升级为全屏渲染 Markdown（`MarkdownDocumentWebView`）支持 `[[wiki-link]]` 应用内跳转、原文/渲染切换、复制与分享；每日贴纸大图解码迁至 `Dispatchers.Default`、补齐删除确认弹窗，足迹轨迹升级为墨卡托纬度校正（`cos(midLat)`）平滑路径与停留点标记。
5. **远程桌面 `desktop/v2` WebRTC 与非遮挡键盘**：
   - `remote/DesktopStore.kt` & `ui/DesktopScreen.kt`：支持动态路由供给（`connectionProvider`）、原子序列号、拖拽期防乱序串行化与权限/占用态不永久降级 WebRTC；修复 `pointerInput` 缩放自取消 Bug；用自定义 `WebRtcTextureViewRenderer`（`TextureView` + `EglRenderer`）替换 `SurfaceViewRenderer` 消除 Compose `Dialog` 裁切/层级问题；新增「触控板」模式（相对光标 + 加速 + 虚拟光标指示 + 双指滚动/右键）与 1×–6× 缩放单指平移；键盘改为底部非遮挡实时输入栏（`imePadding`），打字同时实时可见 Mac 画面。
6. **四语完整本地化**：`values`（en）、`values-zh-rCN`（简中）、`values-ja`（日）、`values-ko`（韩）全部 **455 个词条** 100% 齐平，Lint 零错误、零缺失翻译。

## 验收证据

- **跨语言密码学互操作**：`PythonRelayCryptoInteropTest` 直接拉起仓内 `Apps/MacApp/Access/relay_crypto.py` 与 Kotlin `RelayCipher` 完成路由 Token 校验、P-256 ECDH/HKDF-SHA256 握手与双向 AES-256-GCM 密文帧收发验证。
- **JVM 单元测试**：`./gradlew :app:testDebugUnitTest` **148/148 通过，0 跳过，0 失败**（新增 Tailscale/明文拦截、路由 TLS 指纹保留、Mac v0.8.38 全部新增控制/语音/声纹/连接器/遥测端点协议校验、离线新增待办 Server ID 映射回放及跨天区间 Markdown 导出测试）。
- **架构不变量与 Lint**：`python3 Tests/Support/check-architecture-invariants.py` 通过；`./gradlew :app:lintDebug` 与 `:app:lintVitalRelease` 均 **0 错误**。
- **双包构建**：产出 `0.8.38`（`versionCode 10`）的 Debug APK（`app-debug.apk`）与 R8 全量混淆裁剪 Release APK（`app-release-unsigned.apk`）。

剩余外部与平台级待办见 [docs/todos/android-v0838-parity.md](../todos/android-v0838-parity.md)。
