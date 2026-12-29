"""Unit tests for Apps/MacApp/Context/memory_graph.py and its Mac integrations."""
from __future__ import annotations

from contextlib import closing
import datetime as dt
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

import memory_graph
from memory_search import MemorySearch
from momo_memory import memory_home
import morning_briefing


def _write_note(data_dir: Path, rel: str, content: str) -> Path:
    mem_dir = memory_home(data_dir) / "memories"
    path = mem_dir / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(textwrap.dedent(content).strip() + "\n", encoding="utf-8")
    return path


def _seed_context_sqlite(data_dir: Path, now_ts: float) -> None:
    ctx_dir = data_dir / "context"
    ctx_dir.mkdir(parents=True, exist_ok=True)
    db_path = ctx_dir / "context.sqlite"
    con = sqlite3.connect(db_path)
    con.executescript(
        """
        CREATE TABLE voice_profiles (
            id TEXT PRIMARY KEY,
            name TEXT,
            aliases TEXT,
            memory_file TEXT,
            is_owner INTEGER DEFAULT 0
        );
        CREATE TABLE sources (
            id TEXT PRIMARY KEY,
            revision TEXT,
            updated REAL,
            deleted INTEGER DEFAULT 0,
            payload TEXT
        );
        CREATE TABLE span_speaker_overrides (
            source_id TEXT,
            span_id TEXT,
            speaker TEXT,
            is_owner INTEGER DEFAULT 0
        );
        CREATE TABLE connector_items (
            id TEXT PRIMARY KEY,
            connector TEXT,
            item_type TEXT,
            thread_id TEXT,
            title TEXT,
            sender TEXT,
            channel TEXT,
            content TEXT,
            occurred_at REAL,
            updated_at REAL,
            metadata TEXT
        );
        """
    )
    con.execute(
        "INSERT INTO voice_profiles VALUES (?,?,?,?,?)",
        ("vp-owner", "我", "[]", None, 1),
    )
    con.execute(
        "INSERT INTO voice_profiles VALUES (?,?,?,?,?)",
        ("vp-alice", "林青", '["Alice"]', "people/林青.md", 0),
    )
    con.execute(
        "INSERT INTO voice_profiles VALUES (?,?,?,?,?)",
        ("vp-family", "小满", "[]", "people/小满.md", 0),
    )

    # Family member has heavy direct voice spans in last 7 days (holistic life signal),
    # and office recording has temporal-proximity voice co-occurrence between 林青 and 陆沉.
    from stream_store import StreamEventWrite, StreamStore
    from streams.connectors import publish_connector_records

    with StreamStore(ctx_dir) as sstore:
        sstore.upsert_events([
            StreamEventWrite(
                id="audio:src-home-1:fam-0",
                modality="audio",
                channel="watch_audio",
                start_at=now_ts - 3600 * 40,
                end_at=now_ts - 3600,
                boundary_complete=True,
                title="家里录音",
                text="\n".join("[小满] 周末收拾行李" for _ in range(40)),
                actors=({"name": "小满", "role": "contact", "spans": 40},),
                facets={
                    "source_id": "src-home-1",
                    "turn_meta": [[now_ts - 3600 * (i + 1), now_ts - 3600 * (i + 1) + 5.0, "c", "小满", f"fam-{i}"] for i in range(40)],
                },
                origin_ref="momoagent://source/src-home-1/fam-0",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search", "dream", "pulse"}),
            ),
            StreamEventWrite(
                id="audio:src-work-1:o-1",
                modality="audio",
                channel="mac_audio",
                start_at=now_ts - 7200,
                end_at=now_ts - 7100,
                boundary_complete=True,
                title="办公同步",
                text="[林青] 对齐星火样本\n[陆沉] 下午出盲测分数\n[我] 好，按这个节奏推进",
                actors=(
                    {"name": "林青", "role": "contact", "spans": 1},
                    {"name": "陆沉", "role": "contact", "spans": 1},
                    {"name": "我", "role": "owner", "spans": 1},
                ),
                facets={
                    "source_id": "src-work-1",
                    "turn_meta": [
                        [now_ts - 7200, now_ts - 7190, "c", "林青", "o-1"],
                        [now_ts - 7150, now_ts - 7140, "c", "陆沉", "o-2"],
                        [now_ts - 7100, now_ts - 7090, "o", "我", "o-3"],
                    ],
                },
                origin_ref="momoagent://source/src-work-1/o-1",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search", "dream", "pulse"}),
            ),
        ])

    # Feishu 1v1 DM with 林青 + focused group with 林青, 陆沉, 周明.

    conn_records: list[dict] = []
    for i in range(12):
        ts_val = now_ts - 3600 * (i + 1)
        conn_records.append(
            {
                "id": f"dm-{i}",
                "connector": "feishu",
                "item_type": "feishu_message",
                "thread_id": "dm-alice",
                "title": "飞书私聊 · 林青",
                "sender": "林青" if i % 2 == 0 else "我（测试）",
                "channel": "飞书私聊 · 林青",
                "content": "推进星图评测",
                "occurred_at": ts_val,
                "updated_at": ts_val,
                "metadata": json.dumps({"chat_type": "p2p", "is_self": i % 2 == 1}),
            }
        )
    for i, sender in enumerate(["林青", "林青", "陆沉", "陆沉", "周明", "周明"]):
        ts_val = now_ts - 5000 - i * 100
        conn_records.append(
            {
                "id": f"grp-{i}",
                "connector": "feishu",
                "item_type": "feishu_message",
                "thread_id": "grp-core",
                "title": "飞书群聊 · 产研核心",
                "sender": sender,
                "channel": "飞书群聊 · 产研核心",
                "content": "对齐版本",
                "occurred_at": ts_val,
                "updated_at": ts_val,
                "metadata": json.dumps({"chat_type": "group", "is_self": False}),
            }
        )
    with closing(StreamStore(db_path.parent)) as sstore:
        publish_connector_records(sstore, conn_records)
    con.commit()
    con.close()


class MemoryGraphTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.data = Path(self.tmp.name)
        self.now_dt = dt.datetime(2026, 12, 22, 10, 0, 0)
        self.now_ts = self.now_dt.timestamp()
        memory_graph._MEM_GRAPH_CACHE.clear()

        # Meta/index notes (MUST be excluded from graph nodes)
        _write_note(self.data, "MEMORY.md", "# 核心记忆\n- 持续跟进 [[projects/alpha.md]]")
        _write_note(self.data, "projects/overview.md", "# 在研项目总览\n- [[projects/alpha.md]]\n- [[projects/momo-agent.md]]")
        _write_note(self.data, "projects/external-leads-and-samples.md", "# 外部隔离池\n- [[projects/alpha.md]]")

        # Real projects + sub-project + solo MoMo project
        _write_note(
            self.data,
            "projects/alpha.md",
            "# Alpha 平台 · 产研总览\n2026-12-21：推进核心能力与客户交付。",
        )
        _write_note(
            self.data,
            "projects/alpha/poc.md",
            "# 星火 POC · 行业定制\n2026-12-21：与 [[people/林青.md|林青]]、[[people/陆沉.md|陆沉]] 对齐样本评测与 [[topics/eval.md]]。",
        )
        _write_note(
            self.data,
            "projects/momo-agent.md",
            "# MoMo个人智能体与主动上下文\n2026-12-21：推进记忆双图谱与星轨视图。",
        )
        _write_note(
            self.data,
            "projects/momo-agent/graph.md",
            "# MoMo 记忆图谱 · 派生与星轨\n2026-12-21：确定性零 Token 构建。",
        )

        # Topic & Life notes
        _write_note(
            self.data,
            "topics/eval.md",
            "# 质量评测体系 · 盲标与指标\n2026-12-20：聚焦 [[projects/alpha/poc.md]] 的盲测口径。",
        )
        _write_note(
            self.data,
            "life/winter-trip.md",
            "# 跨年旅行计划 · 4 天慢逛\n2026-12-20：和 [[people/小满.md|小满]] 确认机酒与咖啡馆。",
        )

        # People notes (with structured 当前交集 & 常一起出现)
        _write_note(
            self.data,
            "people/林青.md",
            """
            # 林青（Alice） · 行业研究与统筹
            ## 人物与相处要点
            统筹星火 POC 与大纲共创。
            ## 当前交集
            - [[projects/alpha/poc.md]]：2026-12-21 统筹星火 POC 客户交付与样本评审。
            - [[projects/alpha.md]]：核心产研协同。
            ## 常一起出现
            [[people/陆沉.md]] 负责模型评测，[[people/周明.md]] 协作工程稳定性。
            """,
        )
        _write_note(
            self.data,
            "people/陆沉.md",
            """
            # 陆沉 · 模型与评测研发
            ## 人物与相处要点
            负责追问模型与质量评测。
            ## 当前交集
            - [[projects/alpha/poc.md]]：2026-12-21 推进样本评测。
            - [[topics/eval.md]]：维护周度盲标。
            ## 常一起出现
            [[people/林青.md]] 统筹业务，[[people/周明.md]] 支持线上稳定性。
            """,
        )
        _write_note(
            self.data,
            "people/周明.md",
            """
            # 周明 · 稳定性与基础设施
            ## 人物与相处要点
            保障线上稳定与发布。
            ## 当前交集
            - [[projects/alpha.md]]：2026-12-19 排查线上延迟。
            ## 常一起出现
            [[people/陆沉.md]]、[[people/林青.md]] 同场联调。
            """,
        )
        _write_note(
            self.data,
            "people/小满.md",
            """
            # 小满 · 配偶与共同生活
            ## 人物与相处要点
            家里共同生活与旅行同行。
            ## 当前交集
            - [[life/winter-trip.md]]：2026-12-20 规划跨年旅行计划。
            """,
        )

        # Dated journal with BOTH a MoMo section heading AND a work bullet mentioning "MoMo 帮你记录"
        _write_note(
            self.data,
            "journal/2026-12/2026-12-21.md",
            """
            # 2026-12-21 · 星火 POC 评审与 MoMo 研发
            ## 工作进展
            - **星火 POC 样本对齐**：[[people/林青.md|林青]] 与 [[people/陆沉.md|陆沉]] 对齐 [[projects/alpha/poc.md]]，MoMo 自动记下要点。
            ## MoMo 研发
            - **双图谱引擎设计**：落地项目与人物独立派生图谱（[[projects/momo-agent/graph.md]]）。
            ## 生活与日常
            - **跨年旅行计划确认**：与 [[people/小满.md|小满]] 敲定咖啡店清单。
            """,
        )
        _seed_context_sqlite(self.data, self.now_ts)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_dual_graph_excludes_meta_prevents_momo_pollution_and_preserves_holistic_life(self) -> None:
        snap = memory_graph.read_memory_graph(self.data, now=self.now_ts, include_prompt=True)

        self.assertEqual(snap["version"], 2)
        nodes = snap["nodes"]
        # Meta / index / journal docs must never become entity nodes.
        for excluded in ("MEMORY.md", "projects/overview.md", "projects/external-leads-and-samples.md"):
            self.assertNotIn(excluded, nodes)
        self.assertFalse(any(nid.startswith("journal/") for nid in nodes))

        # Thread hubs (projects, life, topics, matters) and People hubs are cleanly separated.
        thread_hubs = snap["hubs"]["threads"]["7d"]
        people_hubs = snap["hubs"]["people"]["7d"]
        self.assertNotIn("projects", snap["hubs"])
        self.assertTrue(all(nodes[nid]["kind"] != "person" for nid in thread_hubs))
        self.assertTrue(all(nodes[nid]["kind"] == "person" for nid in people_hubs))
        self.assertIn("projects/alpha/poc.md", thread_hubs)
        self.assertIn("projects/momo-agent.md", thread_hubs)
        self.assertIn("people/林青.md", people_hubs)
        # Holistic family guarantee: 小满 (40 voice spans + life trip) must appear in 7d People hubs.
        self.assertIn("people/小满.md", people_hubs)

        # Anti-pollution: mentioning "MoMo" in a work bullet must NOT falsely connect work colleagues to momo-agent.md.
        edge_pairs = {(e["a"], e["b"]): e for e in snap["edges"]}
        for colleague in ("people/林青.md", "people/陆沉.md", "people/周明.md"):
            pair = tuple(sorted((colleague, "projects/momo-agent.md")))
            self.assertNotIn(pair, edge_pairs, f"Loose 'MoMo' text polluted {colleague} -> momo-agent.md")

        # Clause-level relation accuracy: 周明 linked to 林青 should get 稳定性/工程协作, NOT 统筹推进.
        lm_pair = tuple(sorted(("people/林青.md", "people/周明.md")))
        self.assertIn(lm_pair, edge_pairs)
        self.assertNotEqual(edge_pairs[lm_pair]["rel"], "统筹推进")

        # Life edge must use warm life label (家庭同住 / 日常相关), never work label 常一起协作.
        life_pair = tuple(sorted(("people/小满.md", "life/winter-trip.md")))
        self.assertIn(life_pair, edge_pairs)
        self.assertIn(edge_pairs[life_pair]["rel"], ("家庭同住", "日常相关"))

        # Active-focus prompt block must be compact and include both projects & people.
        prompt, fp = memory_graph.format_active_focus_prompt(self.data, now=self.now_ts)
        self.assertTrue(prompt)
        self.assertTrue(fp)
        self.assertIn("星火 POC", prompt)
        self.assertIn("林青", prompt)
        self.assertIn("小满", prompt)

    def test_watermark_cache_hit_and_invalidation_on_edit(self) -> None:
        first = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        second = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        self.assertEqual(first["watermark"], second["watermark"])
        self.assertTrue((self.data / "runtime" / "memory-graph-cache.json").is_file())
        self.assertFalse((self.data / "runtime" / "memory-graph-rec-cache.json").exists())

        # Editing a markdown note changes the watermark and refreshes graph immediately.
        _write_note(
            self.data,
            "projects/alpha/poc.md",
            "# 星火 POC · 行业定制\n2026-12-22：新增 [[people/周明.md|周明]] 联调稳定性。",
        )
        third = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        self.assertNotEqual(first["watermark"], third["watermark"])
        pairs = {(e["a"], e["b"]) for e in third["edges"]}
        self.assertIn(tuple(sorted(("people/周明.md", "projects/alpha/poc.md"))), pairs)

    def test_search_memory_enriches_note_hits_with_one_hop_related_nodes(self) -> None:
        search = MemorySearch(self.data)
        res = search.search("星火 POC 样本", kind="note", limit=5)
        poc_hit = next((m for m in res["matches"] if m.get("path") == "projects/alpha/poc.md"), None)
        self.assertIsNotNone(poc_hit)
        related_paths = {r["path"] for r in poc_hit.get("related_nodes") or []}
        self.assertTrue(
            "people/林青.md" in related_paths or "people/陆沉.md" in related_paths,
            f"Expected 1-hop related people on search hit, got {related_paths}",
        )

    def test_morning_briefing_pack_includes_active_focus_graph(self) -> None:
        chat_db = sqlite3.connect(":memory:")
        chat_db.row_factory = sqlite3.Row
        chat_db.executescript(
            """
            CREATE TABLE messages (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                role TEXT,
                content TEXT,
                created_at REAL,
                operation_id TEXT,
                metadata TEXT
            );
            CREATE TABLE inputs (
                operation_id TEXT PRIMARY KEY,
                intent TEXT,
                delivery_state TEXT
            );
            """
        )
        chat_db.execute(
            "INSERT INTO messages(role, content, created_at, operation_id, metadata) VALUES (?,?,?,?,?)",
            ("user", "帮我看下今天星火 POC 进展", self.now_ts - 600, "op-1", "{}"),
        )
        bundle = morning_briefing.build_holistic_briefing_pack(self.data, chat_db, now=self.now_ts)
        self.assertIn("active_focus_graph", bundle["pack"])
        self.assertIn("星火 POC", bundle["pack"]["active_focus_graph"])

    def test_http_memory_graph_endpoint_and_watermark_fast_path(self) -> None:
        import urllib.parse
        import urllib.request
        from context_server import ContextService

        (self.data / "api-key").write_text("fixture-graph-token", encoding="utf-8")
        service = ContextService(self.data, {"data_url": "http://127.0.0.1:0", "workspace_id": "test"})
        service.threads[0].start()
        self.addCleanup(service.close)
        base_url = f"http://127.0.0.1:{service.server.server_port}/v1/memories/graph"
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

        def fetch(query: str = "") -> dict:
            req = urllib.request.Request(
                base_url + query,
                headers={"Authorization": "Bearer fixture-graph-token"},
            )
            with opener.open(req, timeout=5) as resp:
                self.assertEqual(resp.status, 200)
                return json.load(resp)

        full = fetch()
        self.assertFalse(full.get("unchanged", False))
        self.assertEqual(full.get("version"), 2)
        self.assertTrue(full.get("watermark"))
        self.assertIn("threads", full.get("hubs") or {})
        self.assertIn("people", full.get("hubs") or {})
        self.assertIn("projects/alpha/poc.md", full.get("nodes") or {})
        self.assertIn("people/林青.md", full.get("nodes") or {})

        wm = urllib.parse.quote(full["watermark"], safe="")
        fast = fetch(f"?since_watermark={wm}")
        self.assertTrue(fast.get("unchanged"))
        self.assertEqual(fast.get("watermark"), full["watermark"])
        self.assertNotIn("nodes", fast)

        # `/v1/status` exposes the materialized graph watermark in O(1).
        status_req = urllib.request.Request(
            f"http://127.0.0.1:{service.server.server_port}/v1/status",
            headers={"Authorization": "Bearer fixture-graph-token"},
        )
        with opener.open(status_req, timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            status_doc = json.load(resp)
        self.assertEqual(status_doc.get("memory_graph_watermark"), full["watermark"])

        # Editing a note after materialization must NOT trigger a synchronous rebuild on normal HTTP GET.
        _write_note(
            self.data,
            "projects/alpha/poc.md",
            "# 星火 POC · 行业定制\n2026-12-22：新增 [[people/周明.md|周明]] 压测结论。",
        )
        from unittest.mock import patch

        with patch.object(
            memory_graph, "_build_graph_uncached", side_effect=AssertionError("HTTP GET must not rebuild synchronously")
        ):
            stale_ok = fetch()
            self.assertEqual(stale_ok.get("watermark"), full["watermark"])

        # Explicit `?refresh=1` rebuilds cleanly without leaking internal fields.
        refreshed = fetch("?refresh=1")
        self.assertFalse(refreshed.get("unchanged", False))
        self.assertNotEqual(refreshed.get("watermark"), full["watermark"])
        self.assertNotIn("_input_sig", refreshed)
        self.assertNotIn("_entity_terms", refreshed)
        self.assertNotIn("active_focus_prompt", refreshed)
        pairs = {(e["a"], e["b"]) for e in refreshed.get("edges") or []}
        self.assertIn(tuple(sorted(("people/周明.md", "projects/alpha/poc.md"))), pairs)

    def test_access_route_permits_context_memory_graph(self) -> None:
        access_dir = str(ROOT / "Apps/MacApp/Access")
        if access_dir not in sys.path:
            sys.path.insert(0, access_dir)
        from rtc_transport import permitted_route

        self.assertEqual(
            permitted_route("GET", "/context/v1/memories/graph"),
            ("/v1/memories/graph", True, False),
        )
        self.assertEqual(
            permitted_route("GET", "/context/v1/memories/graph?since_watermark=abc123"),
            ("/v1/memories/graph?since_watermark=abc123", True, False),
        )
        self.assertIsNone(permitted_route("POST", "/context/v1/memories/graph"))

    def test_short_labels_and_summary_clause_trimming(self) -> None:
        self.assertEqual(memory_graph._smart_short_label("AI访谈与用研平台 · 产研总览"), "AI 访谈平台")
        self.assertEqual(memory_graph._smart_short_label("MoMo个人智能体与主动上下文"), "MoMo 智能体")
        self.assertEqual(memory_graph._smart_short_label("数据采集与分析系统"), "数据采集系统")
        self.assertEqual(memory_graph._smart_short_label("2026 春节返乡行程"), "春节返乡行程")
        self.assertEqual(memory_graph._smart_short_label("超长自定义标题", explicit_short="短标题"), "短标题")
        # Mixed CJK + long ASCII word must retain the ASCII word rather than collapsing to a 2-char stub.
        self.assertEqual(memory_graph._smart_short_label("访谈 Benchmark 周包"), "访谈 Benchmark…")
        self.assertEqual(memory_graph._smart_short_label("Agent Harness与跨会话记忆讨论"), "Agent Harness…")

        trimmed = memory_graph._trim_summary_clause(
            "#declaude 与 Robotic 调研：中午关注 GitHub/HN 热榜第一的 Robotic（Cloudflare WAF / 逆向分析与部署要点）",
            max_len=58,
        )
        self.assertNotIn("（", trimmed)
        self.assertFalse(trimmed.endswith("/…"))
        self.assertTrue(trimmed.endswith("…"))

    def test_lifecycle_demotion_and_explicit_link_relation_annotations(self) -> None:
        _write_note(
            self.data,
            "projects/completed-sprint.md",
            """
            ---
            status: done
            short_title: 旧版结案
            ---
            # 旧版冲刺项目
            2026-12-21：已全部收官结案，归档留存。关联 [[people/林青.md]]（项目顾问）与 [[people/周明.md]]。
            """,
        )
        _write_note(
            self.data,
            "people/林青.md",
            """
            # 林青 · 产品与客户负责人
            ## 人物与相处要点
            统筹星火 POC 与大纲共创。
            ## 当前交集
            - [[projects/alpha/poc.md]]（客户主理）：2026-12-21 推进客户交付。
            - [[projects/completed-sprint.md]]（历史顾问）：2026-12-21 收尾归档。
            ## 常一起出现
            [[people/陆沉.md]]（算法搭档）负责评测，[[people/周明.md]]（压测支援）保障上线。
            """,
        )
        snap = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        nodes = snap["nodes"]
        self.assertEqual(nodes["projects/completed-sprint.md"]["label"], "旧版结案")
        self.assertEqual(nodes["projects/completed-sprint.md"].get("status"), "done")

        # Done thread must be demoted behind active threads in 7d hubs.
        thread_hubs = snap["hubs"]["threads"]["7d"]
        if "projects/completed-sprint.md" in thread_hubs:
            self.assertLess(
                thread_hubs.index("projects/alpha/poc.md"),
                thread_hubs.index("projects/completed-sprint.md"),
            )

        edge_pairs = {(e["a"], e["b"]): e for e in snap["edges"]}
        poc_edge = edge_pairs[tuple(sorted(("people/林青.md", "projects/alpha/poc.md")))]
        self.assertEqual(poc_edge["rel"], "客户主理")
        self.assertTrue(poc_edge.get("evidence"))
        peer_edge = edge_pairs[tuple(sorted(("people/林青.md", "people/陆沉.md")))]
        self.assertEqual(peer_edge["rel"], "算法搭档")

    def test_live_todos_calendar_chat_signals_and_ego_subgraph_recall(self) -> None:
        from context_store import ContextStore
        import phone_sources

        # 1. Seed runtime/interest_reading.sqlite with an open today todo
        todo_db = self.data / "runtime" / "interest_reading.sqlite"
        todo_db.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(todo_db)) as tcon:
            tcon.execute(
                """
                CREATE TABLE today_todos (
                    id TEXT PRIMARY KEY, day TEXT, category TEXT, title TEXT,
                    detail TEXT, due TEXT, status TEXT, completed INTEGER,
                    dismissed INTEGER, sort_order INTEGER, created_at REAL
                )
                """
            )
            tcon.execute(
                "INSERT INTO today_todos VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                ("td-1", "2026-12-22", "work", "与林青复核星火 POC 交付清单", "", "今天", "confirmed", 0, 0, 0, self.now_ts),
            )
            tcon.commit()

        # 2. Seed phone_source_snapshots through the real phone_sources wire validator (`FIELDS`)
        store = ContextStore(self.data / "context")
        self.addCleanup(store.close)
        device_id = "11111111-1111-1111-1111-111111111111"
        phone_sources.sync_phone_source(
            store,
            {
                "device_id": device_id,
                "kind": "calendar",
                "revision": 1,
                "state": "enabled",
                "observed_at": self.now_ts,
                "window_start": self.now_ts - 3600,
                "window_end": self.now_ts + 72 * 3600,
                "timezone": "Asia/Shanghai",
                "records": [
                    {
                        "id": "ev-1",
                        "title": "星火 POC 客户评审会",
                        "source_name": "Work",
                        "start": self.now_ts + 7200,
                        "end": self.now_ts + 10800,
                        "all_day": False,
                    }
                ],
            },
        )
        phone_sources.sync_phone_source(
            store,
            {
                "device_id": device_id,
                "kind": "reminders",
                "revision": 1,
                "state": "enabled",
                "observed_at": self.now_ts,
                "window_start": self.now_ts - 3600,
                "window_end": self.now_ts,
                "timezone": "Asia/Shanghai",
                "records": [
                    {
                        "id": "rem-near",
                        "title": "跟陆沉确认星火 POC 盲标口径",
                        "source_name": "工作",
                        "start": self.now_ts + 3600,
                    },
                    {
                        "id": "rem-far",
                        "title": "下个月再看跨年旅行计划",
                        "source_name": "生活",
                        "start": self.now_ts + 10 * 86400,
                    },
                ],
            },
        )

        # 3. Seed runtime/conversation.sqlite in WAL mode and assert bounded PK scan plan
        conv_db = self.data / "runtime" / "conversation.sqlite"
        with closing(sqlite3.connect(conv_db)) as cvcon:
            cvcon.execute("PRAGMA journal_mode=WAL")
            cvcon.execute(
                "CREATE TABLE messages (seq INTEGER PRIMARY KEY AUTOINCREMENT, role TEXT, content TEXT, created_at REAL)"
            )
            cvcon.execute(
                "INSERT INTO messages(role, content, created_at) VALUES (?,?,?)",
                ("user", "今天重点盯一下星火 POC 的交付验收", self.now_ts - 600),
            )
            cvcon.commit()
            plan_rows = cvcon.execute(
                "EXPLAIN QUERY PLAN SELECT role, content, created_at FROM messages ORDER BY seq DESC LIMIT 200"
            ).fetchall()
            plan_text = " ".join(str(r[-1]) for r in plan_rows).upper()
            self.assertNotIn("TEMP B-TREE", plan_text)

        snap = memory_graph.read_memory_graph(self.data, now=self.now_ts, include_prompt=True)
        poc_node = snap["nodes"]["projects/alpha/poc.md"]
        self.assertIn("48h日程 1 场", poc_node["activity_hint"])
        self.assertIn("今日待办 1 项", poc_node["activity_hint"])
        self.assertIn("今日待办 1 项", snap["active_focus_prompt"])

        # Near-due reminder (using wire `start`) connects 陆沉 <-> 星火 POC; far-future (>72h) reminder is filtered out.
        edge_pairs = {(e["a"], e["b"]): e for e in snap["edges"]}
        lu_poc = edge_pairs[tuple(sorted(("people/陆沉.md", "projects/alpha/poc.md")))]
        self.assertIn("[提醒]", lu_poc.get("evidence") or "")
        # High-priority live todo evidence beats older journal/person-overlap snippets on 林青 <-> 星火 POC.
        lin_poc = edge_pairs[tuple(sorted(("people/林青.md", "projects/alpha/poc.md")))]
        self.assertIn("[今日待办]", lin_poc.get("evidence") or "")
        trip_node = snap["nodes"]["life/winter-trip.md"]
        self.assertNotIn("提醒", trip_node["activity_hint"])

        # Wire snapshot must NOT leak internal _entity_terms.
        wire = memory_graph.read_memory_graph(self.data, now=self.now_ts, include_prompt=False)
        self.assertNotIn("_entity_terms", wire)
        self.assertNotIn("active_focus_prompt", wire)

        # Entity-triggered 1-hop ego subgraph recall + follow-up deduplication via exclude_ids
        ego, matched_ids = memory_graph.format_entity_ego_context_with_ids(
            self.data,
            "明天和林青开星火 POC 评审会需要注意什么？",
            now=self.now_ts,
        )
        self.assertIn("星火 POC", ego)
        self.assertIn("林青", ego)
        self.assertIn("今日待办 1 项", ego)
        self.assertIn("关联：", ego)
        self.assertIn("people/林青.md", matched_ids)
        self.assertIn("projects/alpha/poc.md", matched_ids)

        # Follow-up mentioning already-recalled 林青 plus new 周明 only recalls 周明.
        followup_ego, followup_ids = memory_graph.format_entity_ego_context_with_ids(
            self.data,
            "顺便让林青拉上周明一起看稳定性",
            exclude_ids=set(matched_ids),
            now=self.now_ts,
        )
        self.assertEqual(followup_ids, ["people/周明.md"])
        self.assertIn("周明", followup_ego)
        self.assertNotIn("**林青**", followup_ego)

        # Generic unrelated query returns empty string (0 extra prompt tokens for generic tasks)
        self.assertEqual(
            memory_graph.format_entity_ego_context(self.data, "帮我写一个快速排序函数", now=self.now_ts),
            "",
        )

    def test_wal_mode_uncheckpointed_write_invalidates_graph_watermark(self) -> None:
        todo_db = self.data / "runtime" / "interest_reading.sqlite"
        todo_db.parent.mkdir(parents=True, exist_ok=True)
        writer = sqlite3.connect(todo_db)
        self.addCleanup(writer.close)
        writer.execute("PRAGMA journal_mode=WAL")
        writer.execute(
            """
            CREATE TABLE today_todos (
                id TEXT PRIMARY KEY, day TEXT, category TEXT, title TEXT,
                detail TEXT, due TEXT, status TEXT, completed INTEGER,
                dismissed INTEGER, sort_order INTEGER, created_at REAL
            )
            """
        )
        writer.commit()

        # Hold a read transaction open so subsequent WAL writes stay in `-wal` without checkpointing.
        reader = sqlite3.connect(todo_db)
        self.addCleanup(reader.close)
        reader.execute("BEGIN")
        reader.execute("SELECT COUNT(*) FROM today_todos").fetchone()

        snap1 = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        self.assertNotIn("今日待办", snap1["nodes"]["projects/alpha/poc.md"]["activity_hint"])

        writer.execute(
            "INSERT INTO today_todos VALUES (?,?,?,?,?,?,?,?,?,?,?)",
            ("td-wal", "2026-12-22", "work", "复核星火 POC 压测报告", "", "今天", "confirmed", 0, 0, 0, self.now_ts),
        )
        writer.commit()
        self.assertTrue(Path(f"{todo_db}-wal").is_file())

        snap2 = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        self.assertNotEqual(snap1["watermark"], snap2["watermark"])
        self.assertIn("今日待办 1 项", snap2["nodes"]["projects/alpha/poc.md"]["activity_hint"])

    def test_lifecycle_false_positive_guard_and_entity_match_precision(self) -> None:
        _write_note(
            self.data,
            "projects/archive-engine.md",
            """
            # 订单归档系统 · Stakeholder 沟通与归档引擎
            2026-12-21：推进订单归档系统冷热分层与 Stakeholder 评审，联动 [[people/周明.md]]。
            """,
        )
        _write_note(
            self.data,
            "projects/winter-campaign.md",
            """
            # 冬季推广活动（已完成）
            2026-12-20：活动收官，关联 [[people/林青.md]]。
            """,
        )
        _write_note(
            self.data,
            "projects/ai-interview.md",
            """
            # AI访谈与用研平台 · 产研总览
            2026-12-21：核心版本推进中，关联 [[people/林青.md]]。
            """,
        )
        _write_note(
            self.data,
            "people/张明天.md",
            """
            # 张明天 · 视觉设计
            ## 人物与相处要点
            负责设计规范。
            ## 当前交集
            - [[projects/alpha.md]]：2026-12-21 协助设计走查。
            """,
        )

        _write_note(
            self.data,
            "projects/benchmark-weekly.md",
            """
            # 访谈 Benchmark 周包 · 专家盲标与标注台接入
            > 关联主活页：projects/alpha.md（拆页说明，不应混入摘要）
            2026-12-21：推进周度盲标评分与标注台验收，关联 [[people/林青.md]]。
            """,
        )

        snap = memory_graph.read_memory_graph(self.data, now=self.now_ts, include_internal=True)
        nodes = snap["nodes"]
        # Active title containing "归档" and "Stakeholder" (substring "hold") MUST NOT be demoted!
        self.assertNotIn("status", nodes["projects/archive-engine.md"])
        # Explicit parenthetical H1 tag `（已完成）` MUST be parsed as done.
        self.assertEqual(nodes["projects/winter-campaign.md"].get("status"), "done")
        # Blockquote split-archive header must be skipped when extracting summary.
        self.assertNotIn("关联主活页", nodes["projects/benchmark-weekly.md"]["summary"])
        # Truncated label "访谈 Benchmark…" must NOT add a stripped stub into entity match terms.
        bench_terms = snap["_entity_terms"].get("projects/benchmark-weekly.md") or []
        self.assertNotIn("访谈", bench_terms)
        self.assertNotIn("访谈 Benchmark", bench_terms)
        self.assertIn("访谈 Benchmark 周包", bench_terms)

        # CJK-ASCII space normalization: label "AI 访谈平台" matches space-less query "AI访谈平台".
        ego_ai = memory_graph.format_entity_ego_context(self.data, "帮我看下AI访谈平台最近进展", now=self.now_ts)
        self.assertIn("AI 访谈平台", ego_ai)

        # Common word "明天" must NOT falsely match "张明天" via stripped-surname substring guessing.
        self.assertEqual(
            memory_graph.format_entity_ego_context(self.data, "明天上午十点帮我定个闹钟", now=self.now_ts),
            "",
        )

    def test_ego_recall_preserves_today_zero_day_recency_bonus_over_older_entities(self) -> None:
        # Four equal-length entities: one updated TODAY (days_since_active == 0) and three updated 40+ days ago.
        # With max_entities=3, the today entity MUST win recency bonus (never misread 0 as falsy -> 999).
        _write_note(self.data, "projects/today-hot.md", "# 蓝鲸引擎\n2026-12-22：今日热推。")
        _write_note(self.data, "projects/old-a.md", "# 红狐引擎\n2026-10-01：历史版本。")
        _write_note(self.data, "projects/old-b.md", "# 白鹤引擎\n2026-10-02：历史版本。")
        _write_note(self.data, "projects/old-c.md", "# 青松引擎\n2026-10-03：历史版本。")

        snap = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        self.assertEqual(snap["nodes"]["projects/today-hot.md"]["days_since_active"], 0)

        ego, matched_ids = memory_graph.format_entity_ego_context_with_ids(
            self.data,
            "对比红狐引擎、白鹤引擎、青松引擎和蓝鲸引擎的方案",
            max_entities=3,
            now=self.now_ts,
        )
        self.assertEqual(matched_ids[0], "projects/today-hot.md")
        self.assertIn("蓝鲸引擎", ego)

    def test_edge_evidence_prefers_newest_journal_over_template_and_older_entry(self) -> None:
        _write_note(
            self.data,
            "journal/2026-12/2026-12-10.md",
            """
            # 2026-12-10 · 早期讨论
            ## 工作进展
            - **早期方案**：[[people/周明.md|周明]] 与 [[projects/alpha/poc.md]] 讨论初版架构。
            """,
        )
        _write_note(
            self.data,
            "journal/2026-12/2026-12-21.md",
            """
            # 2026-12-21 · 星火 POC 最新压测
            ## 工作进展
            - **最新压测闭环**：[[people/周明.md|周明]] 完成 [[projects/alpha/poc.md]] 并发压测验收。
            """,
        )
        _write_note(
            self.data,
            "projects/alpha/poc.md",
            "# 星火 POC · 行业定制\n2026-12-21：关联 [[people/周明.md|周明]] 与 [[topics/eval.md]]。",
        )

        snap = memory_graph.read_memory_graph(self.data, now=self.now_ts)
        edge_pairs = {(e["a"], e["b"]): e for e in snap["edges"]}
        zm_poc = edge_pairs[tuple(sorted(("people/周明.md", "projects/alpha/poc.md")))]
        ev = zm_poc.get("evidence") or ""
        self.assertIn("12-21", ev)
        self.assertIn("最新压测闭环", ev)
        self.assertNotIn("笔记关联了", ev)

    def test_triage_worker_ego_probe_isolates_current_turn_from_chat_history(self) -> None:
        runtime_dir = str(ROOT / "Apps/MacApp/Runtime")
        if runtime_dir not in sys.path:
            sys.path.insert(0, runtime_dir)
        from backends.agy.triage import _extract_ego_query_probe

        worker_context = (
            "[近期对话脉络]\n"
            "主人：昨天和林青聊的星火 POC 评测怎么样了？\n"
            "MoMo：已记录在星火 POC 笔记中。\n\n"
            "[主人本轮原始消息（完整原件）]\n"
            "帮我写一个 Python 快速排序函数"
        )
        probe = _extract_ego_query_probe("写快速排序", "实现并测试快速排序", worker_context)
        self.assertIn("帮我写一个 Python 快速排序函数", probe)
        self.assertNotIn("林青", probe)
        self.assertNotIn("星火 POC", probe)
        self.assertEqual(memory_graph.format_entity_ego_context(self.data, probe, now=self.now_ts), "")

    def test_threads_scope_includes_custom_folders_excludes_archive_and_stabilizes_content_watermark(self) -> None:
        _write_note(
            self.data,
            "travel/kyoto-autumn.md",
            """
            # 京都红叶行程 · 家庭出行
            2026-12-22：与 [[people/小满.md|小满]] 一起敲定京都红叶行程酒店与机票。
            """,
        )
        _write_note(
            self.data,
            "travel/kyoto-autumn/dining.md",
            """
            # 京都餐厅清单
            2026-12-22：整理 [[people/小满.md|小满]] 喜欢的怀石与咖啡店。
            """,
        )
        _write_note(
            self.data,
            "archive/deprecated-experiment.md",
            """
            # 废弃实验
            2026-12-22：已归档冷数据，关联 [[people/林青.md]]。
            """,
        )

        snap1, changed1 = memory_graph.refresh_memory_graph(self.data, now=self.now_ts)
        self.assertTrue(changed1)
        self.assertIn("travel/kyoto-autumn.md", snap1["nodes"])
        self.assertEqual(snap1["nodes"]["travel/kyoto-autumn.md"]["kind"], "matter")
        self.assertIn("travel/kyoto-autumn/dining.md", snap1["nodes"])
        self.assertNotIn("archive/deprecated-experiment.md", snap1["nodes"])
        self.assertIn("travel/kyoto-autumn.md", snap1["hubs"]["threads"]["7d"])

        # Parent-child edge works for custom folders too with non-project relation label.
        edge_pairs = {(e["a"], e["b"]): e for e in snap1["edges"]}
        hier = edge_pairs[tuple(sorted(("travel/kyoto-autumn.md", "travel/kyoto-autumn/dining.md")))]
        self.assertEqual(hier["rel"], "细分脉络")

        # Irrelevant stream churn (Feishu message mentioning unknown person) must NOT change content watermark!
        from stream_store import StreamStore
        from streams.connectors import publish_connector_records

        with closing(StreamStore(self.data / "context")) as sstore:
            publish_connector_records(
                sstore,
                [
                    {
                        "id": "dm-noise-1",
                        "connector": "feishu",
                        "item_type": "feishu_message",
                        "thread_id": "dm-stranger",
                        "title": "飞书私聊 · 陌生快递员",
                        "sender": "陌生快递员",
                        "channel": "飞书私聊 · 陌生快递员",
                        "content": "您的快递已放门口",
                        "occurred_at": self.now_ts - 60,
                        "updated_at": self.now_ts - 60,
                        "metadata": json.dumps({"chat_type": "p2p", "is_self": False}),
                    }
                ],
            )

        snap2, changed2 = memory_graph.refresh_memory_graph(self.data, now=self.now_ts)
        self.assertFalse(changed2)
        self.assertEqual(snap1["watermark"], snap2["watermark"])
        self.assertEqual(memory_graph.peek_memory_graph_watermark(self.data), snap1["watermark"])


if __name__ == "__main__":
    unittest.main()
