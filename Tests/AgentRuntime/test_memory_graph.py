"""Unit tests for Apps/MacApp/Context/memory_graph.py and its Mac integrations."""
from __future__ import annotations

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

    # Family member has heavy direct voice spans in last 7 days (holistic life signal).
    family_spans = [
        {"id": f"fam-{i}", "recorded_at": now_ts - 3600 * (i + 1), "speaker": "小满", "is_owner": False, "text": "周末收拾行李"}
        for i in range(40)
    ]
    con.execute(
        "INSERT INTO sources VALUES (?,?,?,?,?)",
        ("src-home-1", "rev-1", now_ts - 1800, 0, json.dumps({"spans": family_spans})),
    )

    # Office recording with temporal-proximity voice co-occurrence between 林青 and 陆沉.
    office_spans = [
        {"id": "o-1", "recorded_at": now_ts - 7200, "speaker": "林青", "is_owner": False, "text": "对齐星火样本"},
        {"id": "o-2", "recorded_at": now_ts - 7150, "speaker": "陆沉", "is_owner": False, "text": "下午出盲测分数"},
        {"id": "o-3", "recorded_at": now_ts - 7100, "speaker": "我", "is_owner": True, "text": "好，按这个节奏推进"},
    ]
    con.execute(
        "INSERT INTO sources VALUES (?,?,?,?,?)",
        ("src-work-1", "rev-1", now_ts - 7000, 0, json.dumps({"spans": office_spans})),
    )

    # Feishu 1v1 DM with 林青 + focused group with 林青, 陆沉, 周明.
    for i in range(12):
        ts_val = now_ts - 3600 * (i + 1)
        con.execute(
            "INSERT INTO connector_items VALUES (?,?,?,?,?,?,?,?,?,?,?)",
            (
                f"dm-{i}",
                "feishu",
                "feishu_message",
                "dm-alice",
                "飞书私聊 · 林青",
                "林青" if i % 2 == 0 else "我（测试）",
                "飞书私聊 · 林青",
                "推进星图评测",
                ts_val,
                ts_val,
                json.dumps({"chat_type": "p2p", "is_self": i % 2 == 1}),
            ),
        )
    for i, sender in enumerate(["林青", "林青", "陆沉", "陆沉", "周明", "周明"]):
        ts_val = now_ts - 5000 - i * 100
        con.execute(
            "INSERT INTO connector_items VALUES (?,?,?,?,?,?,?,?,?,?,?)",
            (
                f"grp-{i}",
                "feishu",
                "feishu_message",
                "grp-core",
                "飞书群聊 · 产研核心",
                sender,
                "飞书群聊 · 产研核心",
                "对齐版本",
                ts_val,
                ts_val,
                json.dumps({"chat_type": "group", "is_self": False}),
            ),
        )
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

        self.assertEqual(snap["version"], 1)
        nodes = snap["nodes"]
        # Meta / index / journal docs must never become entity nodes.
        for excluded in ("MEMORY.md", "projects/overview.md", "projects/external-leads-and-samples.md"):
            self.assertNotIn(excluded, nodes)
        self.assertFalse(any(nid.startswith("journal/") for nid in nodes))

        # Project hubs and People hubs are cleanly separated.
        proj_hubs = snap["hubs"]["projects"]["7d"]
        people_hubs = snap["hubs"]["people"]["7d"]
        self.assertTrue(all(nodes[nid]["kind"] != "person" for nid in proj_hubs))
        self.assertTrue(all(nodes[nid]["kind"] == "person" for nid in people_hubs))
        self.assertIn("projects/alpha/poc.md", proj_hubs)
        self.assertIn("projects/momo-agent.md", proj_hubs)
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
        self.assertTrue((self.data / "runtime" / "memory-graph-rec-cache.json").is_file())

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
        self.assertEqual(full.get("version"), 1)
        self.assertTrue(full.get("watermark"))
        self.assertIn("projects/alpha/poc.md", full.get("nodes") or {})
        self.assertIn("people/林青.md", full.get("nodes") or {})

        wm = urllib.parse.quote(full["watermark"], safe="")
        fast = fetch(f"?since_watermark={wm}")
        self.assertTrue(fast.get("unchanged"))
        self.assertEqual(fast.get("watermark"), full["watermark"])
        self.assertNotIn("nodes", fast)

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

        # Done project must be demoted behind active projects in 7d hubs.
        proj_hubs = snap["hubs"]["projects"]["7d"]
        if "projects/completed-sprint.md" in proj_hubs:
            self.assertLess(
                proj_hubs.index("projects/alpha/poc.md"),
                proj_hubs.index("projects/completed-sprint.md"),
            )

        edge_pairs = {(e["a"], e["b"]): e for e in snap["edges"]}
        poc_edge = edge_pairs[tuple(sorted(("people/林青.md", "projects/alpha/poc.md")))]
        self.assertEqual(poc_edge["rel"], "客户主理")
        self.assertTrue(poc_edge.get("evidence"))
        peer_edge = edge_pairs[tuple(sorted(("people/林青.md", "people/陆沉.md")))]
        self.assertEqual(peer_edge["rel"], "算法搭档")

    def test_live_todos_calendar_chat_signals_and_ego_subgraph_recall(self) -> None:
        # 1. Seed runtime/interest_reading.sqlite with an open today todo
        todo_db = self.data / "runtime" / "interest_reading.sqlite"
        todo_db.parent.mkdir(parents=True, exist_ok=True)
        with sqlite3.connect(todo_db) as tcon:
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

        # 2. Seed context.sqlite phone_source_snapshots with an upcoming 48h calendar event
        ctx_db = self.data / "context" / "context.sqlite"
        with sqlite3.connect(ctx_db) as ccon:
            ccon.execute(
                """
                CREATE TABLE IF NOT EXISTS phone_source_snapshots (
                    device_id TEXT, kind TEXT, revision INTEGER, payload TEXT, synced_at REAL
                )
                """
            )
            cal_payload = json.dumps(
                {
                    "state": "enabled",
                    "records": [
                        {
                            "id": "ev-1",
                            "title": "星火 POC 客户评审会",
                            "notes": "陆沉一起参会",
                            "start": self.now_ts + 7200,
                            "end": self.now_ts + 10800,
                        }
                    ],
                },
                ensure_ascii=False,
            )
            ccon.execute(
                "INSERT INTO phone_source_snapshots VALUES (?,?,?,?,?)",
                ("phone-1", "calendar", 1, cal_payload, self.now_ts),
            )
            ccon.commit()

        snap = memory_graph.read_memory_graph(self.data, now=self.now_ts, include_prompt=True)
        poc_node = snap["nodes"]["projects/alpha/poc.md"]
        self.assertIn("48h日程 1 场", poc_node["activity_hint"])
        self.assertIn("今日待办 1 项", poc_node["activity_hint"])
        self.assertIn("今日待办 1 项", snap["active_focus_prompt"])

        # Wire snapshot must NOT leak internal _entity_terms.
        wire = memory_graph.read_memory_graph(self.data, now=self.now_ts, include_prompt=False)
        self.assertNotIn("_entity_terms", wire)
        self.assertNotIn("active_focus_prompt", wire)

        # Entity-triggered 1-hop ego subgraph recall for Worker bootstrap
        ego = memory_graph.format_entity_ego_context(
            self.data,
            "明天和林青开星火 POC 评审会需要注意什么？",
            now=self.now_ts,
        )
        self.assertIn("星火 POC", ego)
        self.assertIn("林青", ego)
        self.assertIn("今日待办 1 项", ego)
        self.assertIn("关联：", ego)

        # Generic unrelated query returns empty string (0 extra prompt tokens for generic tasks)
        self.assertEqual(
            memory_graph.format_entity_ego_context(self.data, "帮我写一个快速排序函数", now=self.now_ts),
            "",
        )


if __name__ == "__main__":
    unittest.main()
