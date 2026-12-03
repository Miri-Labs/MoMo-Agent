# 本人声纹名称与身份同步

本记录对应 PR #165；12 月 1 日验证以 `3e7d6a0a` 的 main 为基线，整合代码提交为 `27011423`。12 月 3 日已同步最新 main 并重新验证，结果见下方。本轮交付源码与测试，不安装真机、不调整应用版本。

## 行为

- iPhone 声纹录入支持可选姓名；延迟返回的档案不会覆盖已经输入或清空的草稿，主动清空已有姓名会恢复为「我」。
- Mac 转录同步携带本人标记、声纹档案 ID 与聚类信息；同名的本人和他人分别归属，选择器优先使用明确身份，并将本人别名解析到已有本人档案。
- 标注提案在同一个数据库事务中记录本人档案 ID。批准时，同一档案使用当前姓名；本人档案被替换、取消本人身份，或旧提案缺少身份快照时，提案失效并要求重新核对。无声纹档案时仍可使用默认「我」，不强制创建档案。
- 提案批准后的名称同时写入转录与手机纠偏队列。手机明确收到「我」时会重置本地本人姓名；省略姓名时保留已有值。已处理投递的重试不会回滚姓名。
- 合并保留 main 的增量转录下载、分页恢复、乐观界面更新及后台重匹配；乐观标注也显示本人自定义姓名。

## 兼容性

身份快照保存在现有提案 JSON 中，无数据库 schema 迁移。未批准、缺少身份快照的旧本人提案不会自动执行；已批准结果继续按原有幂等规则返回。他人提案的身份指纹与审批路径不变。

当前 Xcode 26.6 编译 `RecordingStore.boundReceiver()` 时无法将匿名元组数组的 `.first` 推断为具名返回元组。本轮只补齐 `deviceID` / `libraryInstanceID` 标签，返回值与持久化行为不变。

## 12 月 1 日验证

均使用隔离的测试资料；未读取或改写用户声纹、录音或应用容器。

| 检查 | 结果 |
| --- | --- |
| `Tests/AgentRuntime/test_context.py` | 30 项通过；新增改名、恢复默认名、同名换人、取消本人身份、旧提案兼容、无档案路径；确认转录和手机队列一致、重试幂等 |
| `Tests/AgentRuntime/test_personal_context.py` | 14 项通过，涵盖审批、拒绝、过期、重启与网关交互 |
| `Tests/AgentRuntime/test_memory_review.py` | 36 项通过 |
| 生产 Archive 源码的 `VoiceprintTests` / `MacAudioUploadStoreTests` | 32 项通过，包含姓名重置、同名身份和重试不回滚 |
| iPhone 17 Pro / iOS 26.5 模拟器，默认字号 | `MacAudioRelayIntegrationTests` 与 `RemoteContextSyncTests` 共 25 项通过、1 项真实服务用例按既有条件跳过；iPhone 与内嵌 Watch 构建成功 |
| `Tests/Support/check-architecture-invariants.py` | 通过 |
| `git diff --check` | 通过 |

回归测试先确认旧实现失败，再修改生产代码。首次 Mac 测试复现了 4 个审批错误；Archive 测试确认了重置后仍显示旧名。修复后全部针对性用例通过；同步最新 main 后再次执行了 iPhone、context、审批和架构检查。

完整 SPM 测试仍会遇到未涉及的 `MoMoSpeech` 编译问题；默认 `MoMoAgent` 测试方案会编译未涉及的 `PhonePlayerVoiceOverTests`，当前 SDK 缺少其 `XCUIVoiceOverService`。因此 Archive 使用直接链接生产源码的临时 Swift Package，iPhone 使用现有 `MoMoAgentThroughput` 方案仅选择上述集成测试。没有把这些检查等同于完整测试套件通过，也没有验证真机录入或真实声纹识别准确率。

复现主要命令：

```sh
PYTHONDONTWRITEBYTECODE=1 uv run --with aiohttp --with pyyaml --with openai python Tests/AgentRuntime/test_context.py
PYTHONDONTWRITEBYTECODE=1 uv run --with aiohttp --with pyyaml --with openai python Tests/AgentRuntime/test_personal_context.py
PYTHONDONTWRITEBYTECODE=1 uv run --with aiohttp --with pyyaml --with openai python Tests/AgentRuntime/test_memory_review.py
PYTHONDONTWRITEBYTECODE=1 uv run python Tests/Support/check-architecture-invariants.py
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test \
  -project MoMoAgent.xcodeproj -scheme MoMoAgentThroughput \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath /tmp/momo-pr165-ios -jobs 4 -parallel-testing-enabled NO \
  -only-testing:MoMoAgentIntegrationTests/MacAudioRelayIntegrationTests \
  -only-testing:MoMoAgentIntegrationTests/RemoteContextSyncTests CODE_SIGNING_ALLOWED=NO
```

## 12 月 3 日同步与验证

同步 main `b26fd7e5ea0ff8d68a140370fe875402d2c97495`，合并代码提交为 `b774d5a981b8f7ca66f568ed83a6c75c11138e4e`。合并无冲突，保留 main 新增的连接稳定性与传输实现；没有改写 PR 原有提交历史。

在该代码提交上重新执行上述针对性检查：Python 80 项、Archive 32 项、iPhone 集成 25 项通过；1 项真实 Mac 服务与真人音频验收仍按既有条件跳过，共 137 项通过、1 项跳过。架构不变量与 diff 检查通过。完整测试套件及真机验收边界沿用前述说明。

首次 iPhone 构建发现本地旧 `TailscaleKit.xcframework` 缺少 main 新使用的 `resetLane` / `openDirectStream` / `DirectHTTPStream`。使用本机已有 Go 1.27.1 和当前源码运行项目构建脚本后，依赖构建与 iPhone 集成测试均通过；没有变更系统工具链设置或依赖版本。

```sh
GOTOOLCHAIN=go1.27.1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  bash Scripts/build-tailscale-kit.sh
```

收尾已删除本轮 iPhone DerivedData、临时 Archive Package、Tailscale 中间编译目录与静态库，保留最新必需的 `TailscaleKit.xcframework` 和小型验证摘要；没有运行中的模拟器。12 月 1 日遗留的本任务缓存也已清理。未清理共享工具链缓存、模型、实际用户数据或其他工作区。清理后实测磁盘可用空间 59.52 GiB；此数值是当前可用空间，不代表本轮释放量。
