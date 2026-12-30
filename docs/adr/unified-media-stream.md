# 统一媒介流架构重构与 Mac 屏幕流接入

2026-12-29。状态：已采纳并实施。

## 背景

MoMo Agent 的产品定位是 Personal Agent，目标是将现实声音、屏幕活动、外部消息、文档、手机位置、日程、健康与主对话统一汇聚为个人上下文底座。

此前 Mac 端上下文层（`Apps/MacApp/Context/`）以录音表 `sources` 为唯一中心生长，后续接入的飞书、邮件、手机源与健康各自建立竖井表（`connector_items`、`phone_source_snapshots`、`health_snapshots`）与独立工具，导致四类耦合：

1. 下游消费者（检索、即时态势、主动路由、Dream、晨报、周报、插画、图谱）直连多张底层物理表，重复实现时间窗过滤、时区换算、去重与增量游标。
2. 主动管线（`superagent_gateway.py`、`recording_triage.py`、`backends/agy/triage.py`）硬编码 `transcripts` 与 `life_signals` 二元输入模型。
3. Agent 只读工具按媒介碎片化（`list_recordings`、`read_recording`、`read_phone_context`、`read_health`、`list_connector_activity`）。
4. 排除与遗忘表 `memory_exclusions` 外键绑定录音表 `sources(id)`，其他媒介无法共享同一套遗忘与墓碑语义。

接入 Mac 屏幕流前，本 ADR 将所有媒介统一规范为「媒介流（Media Stream）」真源，并让 Mac 屏幕流作为第一个原生规范化流接入。

## 决策

1. **三层分离与独立 `streams.sqlite` 真源**
   - 采集与原始物理资产层（`Apps/MacApp/Context/streams/`）按媒介物理规律保持隔离：音频保留 `context.sqlite` 中的 `audio_chunks`、`voice_*` 与客户端增量同步 `sources`（仅限同步协议、声纹标注与播放器逐句定位）；屏幕保留 `<data_dir>/screen_frames/` 滚动关键帧目录；手机源、健康数据与外部连接器全部直接写入 `streams.sqlite`，不再建立或双写 `phone_source_snapshots`、`health_snapshots`、`connector_items` 三张旧竖井表；瞬态设备状态（电量、磁盘、`HIDIdleTime`）仅保留最新快照，不进入历史事件流。
   - 规范化媒介流真源落盘于独立的 `context/streams.sqlite`（WAL 模式），仅保留 3 张核心表（`stream_meta`、`stream_events`、`stream_cursors`），彻底隔离高频屏幕写入与音频同步写锁。
   - 每次写入、内容更新、元数据更新或墓碑排除均在同事务内递增单调 `ingest_seq` 并标记 `change_kind`（`created` / `content_updated` / `metadata_updated` / `tombstoned`），匿名说话人聚类编号从 `content_hash` 剥离以避免无意义抖动。

2. **强制治理与三原语读取接口 (`StreamStore`)**
   - 每条事件显式携带 `trust_level`（`user_explicit` / `self_authored` / `observed_ambient`）、`egress_policy`（`local_only` / `redacted_cloud_ok` / `cloud_ok`）与 `routing_flags`（`search`、`situational`、`dream`、`pulse`、`realtime`）。
   - `StreamStore.query_window`、`pull_since`、`read_event` 强制要求调用方显式传入 `egress_allowed`，云端提示词与工具路径统一使用 `CLOUD_EGRESS_ALLOWED`，禁止泄露 `local_only` 数据。
   - 区分两类移除语义：来源开关停用或断开连接使用可逆软删（`soft_delete_by_origin_prefix`），重新开启后可正常恢复同步；显式遗忘（`exclude_event`）写入 `excluded=1` 永久墓碑，防止后续重同步复活。

3. **下游去媒介化与 MCP 工具收口**
   - `memory_search.py` 切为按 `stream_cursors('memory_search')` 驱动的 O(delta) 增量 FTS5 索引，直接响应墓碑删除。
   - `context_mcp.py`、`momo_cli.py` 与 `backends/agy/mcp_bridge.py` 将按媒介拆分的只读工具直接收敛为 `query_streams`、`search_streams`、`read_stream_event`（不留长期双轨别名），仅保留声纹重标、原音回放等物理操作工具。
   - 主动管线由 `routing_flags` 驱动 `realtime`（`recording_triage.py` 强制拦截 `screen` 与 `metadata_updated`/`tombstoned`）与 `pulse`（`life_pulse.py` 90 分钟全媒介增量）双车道；Dream、晨报、周报、插画与图谱统一切至 `StreamStore`。

4. **Mac 屏幕流作为第一个原生规范化流**
   - `DesktopScreenObserver.swift` 采用事件触发（App 切换、AX 标题/URL 变更、键鼠 2.5s 防抖与 45s 稳态心跳）、单帧 `SCScreenshotManager`（不占用 `DesktopLease`）、64-bit dHash 去重与 Apple Vision Neural Engine 本地 OCR；提供四层硬隐私墙（`IsSecureEventInputEnabled`、内置密码管理器/无痕窗黑名单、用户排除与 `local_only` App 列表、Python 侧二次密钥正则脱敏）及「仅窗口元数据」降级模式。
   - `streams/screen.py` 将同工作上下文的连续去重 OCR 聚合成 1–10 分钟工作段（`routing_flags` 禁止含 `realtime`），默认保留 24 小时 / 200 MB 低分辨率压缩关键帧（支持一键切为 OCR 后即焚），仅在用户显式追问视觉细节时随 `read_stream_event(include_keyframes=True)` 按需返回。

5. **兼容边界与静态守卫**
   - iPhone / Watch / Android 调用的 `/v1/*` 写入口保持线协议兼容，服务端入口直接写入 `streams.sqlite`；启动时对旧盘可能残留的历史表执行一次性幂等迁移并将主动游标对齐至安全水位，避免历史刷屏。
   - 在 `Tests/Support/check-architecture-invariants.py` 中新增静态守卫，锁定除一次性升级迁移 `stream_migration.py` 外全仓禁止读写 `phone_source_snapshots`、`health_snapshots`、`connector_items`，锁定语义消费方禁止直读原始 `sources` 表，强制显式 `egress_allowed`，屏幕流禁入 `realtime` 且与 `DesktopLease` 隔离。
