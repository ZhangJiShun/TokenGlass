"""2026-12-21 独立实现的几项能力回归测试：
1. OpenAI 价格表重复模型拦截、行标签上限回退、Fast/Ultrafast 分档隔离；
2. Codex 服务档位识别、分叉/父会话设置隔离、单次覆盖、续读继承与分档计价；
3. Antigravity 未加引号空格路径解析、Orca 会话发现；
4. Muse 桌面版与 Skydive 纯本机采集、隐私脱敏与同步隔离。
"""

import json
import os
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest import mock

from collector import pricing_update, sync
from collector.core import price_data
from collector.core.pricing import PriceBook
from collector.core.timeutil import Ranges
from collector.quotas import antigravity
from collector.tools import codex, gemini, muse, skydive


def _tier_table(heading, prices, label_suffix=""):
    rows = [
        f"### {heading} pricing data",
        "",
        "| Model | Short context input | Short context output | Short context cached input | Long context input | Long context output | Long context cached input |",
        "| --- | --- | --- | --- | --- | --- | --- |",
    ]
    for model in ("gpt-6.2-astra", "gpt-6.3-astra", "gpt-9-test"):
        suffix = label_suffix if model == "gpt-6.2-astra" else ""
        rows.append(f"| {model}{suffix} | " + " | ".join(f"${v}" for v in prices) + " |")
    return "\n".join(rows)


TIER_PAGE = "\n\n".join([
    "Prices per 1M tokens.",
    _tier_table("Standard", [8, 40, 0.4, 16, 60, 0.8]),
    _tier_table("Fast", [16, 80, 0.8, 32, 120, 1.6]),
    _tier_table("Ultrafast", [24, 120, 1.2, 48, 180, 2.4]),
    "Short context: ≤272K input tokens. Long context: >272K input tokens.",
    _tier_table("Batch", [4, 20, 0.2, 8, 30, 0.4]),
])


class OpenAIPricingHardeningTests(unittest.TestCase):
    def test_tiers_stay_isolated_and_batch_excluded(self):
        parsed = pricing_update.parse_openai_page(TIER_PAGE)
        p = parsed["openai/gpt-6.2-astra"]
        self.assertEqual((p["in"], p["out"], p["cache_read"]), (8, 40, 0.4))
        self.assertEqual(p["service_tiers"]["fast"]["out"], 80)
        self.assertEqual(p["service_tiers"]["ultrafast"]["long_context"]["out"], 180)
        self.assertNotIn("batch", p["service_tiers"])

    def test_duplicate_model_in_section_raises(self):
        dup = TIER_PAGE.replace(
            "| gpt-9-test | $8 | $40 | $0.4 | $16 | $60 | $0.8 |",
            "| gpt-6.2-astra | $16 | $80 | $0.8 | $32 | $120 | $1.6 |",
        )
        with self.assertRaises(ValueError):
            pricing_update.parse_openai_page(dup)

    def test_row_label_threshold_fallback_requires_agreement(self):
        no_note = "\n\n".join([
            "Prices per 1M tokens.",
            _tier_table("Standard", [8, 40, 0.4, 16, 60, 0.8], " (<272K context length)"),
            _tier_table("Fast", [16, 80, 0.8, 32, 120, 1.6], " (≤272K context length)"),
        ])
        parsed = pricing_update.parse_openai_page(no_note)
        self.assertEqual(parsed["openai/gpt-6.2-astra"]["long_context"]["threshold"], 272000)

        conflict = "\n\n".join([
            "Prices per 1M tokens.",
            _tier_table("Standard", [8, 40, 0.4, 16, 60, 0.8], " (<272K context length)"),
            _tier_table("Fast", [16, 80, 0.8, 32, 120, 1.6], " (<200K context length)"),
        ])
        with self.assertRaises(ValueError):
            pricing_update.parse_openai_page(conflict)

    def test_h2_boundary_truncates_sections_and_unclosed_standard_fails(self):
        h2_page = "\n\n".join([
            "Prices per 1M tokens. Short context: ≤272K input tokens.",
            _tier_table("Standard", [8, 40, 0.4, 16, 60, 0.8]),
            _tier_table("Ultrafast", [24, 120, 1.2, 48, 180, 2.4]),
            "## Batch pricing data\n| Model | Short context input | Short context output | Short context cached input |\n| --- | --- | --- | --- |\n| gpt-6.2-astra | $1 | $2 | $0.1 |",
        ])
        parsed = pricing_update.parse_openai_page(h2_page)
        self.assertEqual(parsed["openai/gpt-6.2-astra"]["service_tiers"]["ultrafast"]["in"], 24)
        self.assertNotIn("batch", parsed["openai/gpt-6.2-astra"]["service_tiers"])
        # 如果 Ultrafast 后面出现 ## Batch 且包含未出现在 Ultrafast 的模型，绝不能误挂进 ultrafast
        h2_extra = "\n\n".join([
            "Prices per 1M tokens. Short context: ≤272K input tokens.",
            _tier_table("Standard", [8, 40, 0.4, 16, 60, 0.8]),
            "### Ultrafast pricing data\n\n| Model | Input | Output | Cached input |\n| --- | --- | --- | --- |\n| gpt-6.2-astra | $24 | $120 | $1.2 |",
            "## Batch\n\n| Model | Input | Output | Cached input |\n| --- | --- | --- | --- |\n| gpt-6.3-astra | $1 | $2 | $0.1 |",
        ])
        parsed_extra = pricing_update.parse_openai_page(h2_extra)
        self.assertNotIn("service_tiers", parsed_extra["openai/gpt-6.3-astra"])
        unclosed = "Prices per 1M tokens.\n\n" + _tier_table("Standard", [8, 40, 0.4, 16, 60, 0.8])
        with self.assertRaises(ValueError):
            pricing_update.parse_openai_page(unclosed)

    def test_codex_cost_respects_tier_and_manual_override(self):
        parsed = pricing_update.parse_openai_page(TIER_PAGE)
        official = {"models": {k: dict(v, source=price_data.OPENAI_PRICING_SOURCE) for k, v in parsed.items()}}
        book = PriceBook(catalog={}, overrides={}, official=official)
        # 100K input (0 cached), 10K output
        self.assertAlmostEqual(book.codex_cost("openai/gpt-6.2-astra", 100_000, 0, 10_000, tier="default"), 1.2)
        self.assertAlmostEqual(book.codex_cost("openai/gpt-6.2-astra", 100_000, 0, 10_000, tier="priority"), 2.4)
        self.assertAlmostEqual(book.codex_cost("openai/gpt-6.2-astra", 100_000, 0, 10_000, tier="ultrafast"), 3.6)
        # 300K long context + priority
        self.assertAlmostEqual(book.codex_cost("openai/gpt-6.2-astra", 300_000, 0, 10_000, tier="fast"), 10.8)
        # 手动覆盖后不再套用官方加速档
        manual = {"models": {"openai/gpt-6.2-astra": {"in": 5, "out": 20, "cache_read": 0.5}}}
        book_manual = PriceBook(catalog={}, overrides=manual, official=official)
        self.assertAlmostEqual(book_manual.codex_cost("openai/gpt-6.2-astra", 100_000, 0, 10_000, tier="priority"), 0.7)


class CodexServiceTierTests(unittest.TestCase):
    def _record(self, idx, kind, **payload):
        return json.dumps({
            "timestamp": f"2026-12-20T01:00:{idx:02d}Z",
            "type": kind,
            "payload": payload,
        }).encode("utf-8") + b"\n"

    def test_parser_tracks_tiers_ignores_parent_and_supports_override(self):
        parser = codex.FileParser("one")
        parser.feed(self._record(1, "session_meta", id="one", model="gpt-6.2-astra"))
        parser.feed(self._record(2, "event_msg", type="thread_settings_applied", thread_id="one",
                                 thread_settings={"model": "gpt-6.2-astra", "service_tier": "priority"}))
        # 父会话复制过来的设置必须忽略
        parser.feed(self._record(3, "event_msg", type="thread_settings_applied", thread_id="parent",
                                 thread_settings={"model": "gpt-6.2-astra", "service_tier": "ultrafast"}))
        # 无 service_tier 键的 thread_settings_applied 不应覆写当前档位
        parser.feed(self._record(4, "event_msg", type="thread_settings_applied", thread_id="one",
                                 thread_settings={"model": "gpt-6.2-astra"}))
        usage = {"input_tokens": 100_000, "cached_input_tokens": 0, "output_tokens": 10_000, "reasoning_output_tokens": 0}
        parser.feed(self._record(5, "token_usage_record", thread_id="one", model="gpt-6.2-astra",
                                 response_id="r1", usage=usage, thread_token_usage=usage))
        # 单次响应覆盖仅影响这一条
        parser.feed(self._record(6, "token_usage_record", thread_id="one", model="gpt-6.2-astra",
                                 response_id="r2", usage=usage, thread_token_usage=usage, service_tier="default"))
        # 显式 null 视为无覆盖，继续继承会话档位
        parser.feed(self._record(7, "token_usage_record", thread_id="one", model="gpt-6.2-astra",
                                 response_id="r3", usage=usage, thread_token_usage=usage, service_tier=None))
        self.assertEqual([e[codex.TIER] for e in parser.events], ["fast", "standard", "fast"])


class AntigravityDiscoveryTests(unittest.TestCase):
    def test_unquoted_gemini_dir_with_spaces_is_preserved(self):
        cmd = "123 agy acp --gemini-dir /Users/alice/Library/Application Support/orca/agy-sessions/p1 -p hello --extension_server_port 51234"
        parsed = antigravity.parse_processes(cmd)
        self.assertEqual(len(parsed), 1)
        self.assertEqual(parsed[0]["gemini_dir"], "/Users/alice/Library/Application Support/orca/agy-sessions/p1")
        decoy = antigravity.parse_processes("456 agy acp --not-gemini-dir /tmp/wrong")
        self.assertIsNone(decoy[0]["gemini_dir"])

    def test_orca_sessions_discovered_in_gemini_roots(self):
        with tempfile.TemporaryDirectory() as tmp:
            orca_conv = Path(tmp) / "Library/Application Support/orca/agy-sessions/profile-a/conversations"
            orca_conv.mkdir(parents=True)
            db = orca_conv / "abc.db"
            db.write_bytes(b"")
            with mock.patch.dict(os.environ, {"HOME": tmp}, clear=False), \
                 mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("TOKEI_GEMINI_DIR", None)
                with mock.patch("collector.core.paths.home", return_value=tmp):
                    files = gemini.session_files()
            self.assertIn(os.path.realpath(str(db)), files)


@unittest.skipUnless(sys.platform == "darwin", "macOS only")
class MuseAndSkydiveTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.home = Path(self._tmp.name)
        self.user_dir = self.home / ".tokei"
        self.user_dir.mkdir(parents=True)
        self.now = datetime(2026, 12, 21, 15, 0).astimezone()
        self.ranges = Ranges(self.now)
        patches = [
            mock.patch("collector.core.paths.home", return_value=str(self.home)),
            mock.patch("collector.core.paths.user_dir", return_value=str(self.user_dir)),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def test_muse_opt_in_usage_ack_and_sync_exclusion(self):
        # 默认关闭
        self.assertEqual(muse.scan(None, self.ranges), {"available": False, "enabled": False})
        (self.user_dir / "config.json").write_text(json.dumps({"muse_enabled": True}))
        tx = self.home / "Library/Caches/com.meta.endo/HatchEmbedDurableCache/chat-main-transcript.json"
        tx.parent.mkdir(parents=True)
        t_str = (self.now - timedelta(minutes=5)).isoformat()
        payload = {
            "sourceKey": "private-account-key",
            "messagesById": {
                "cmd": {"id": "cmd", "role": "user", "content": "/usage on", "createdAt": t_str},
                "ack": {"id": "ack", "role": "assistant", "replyToMessageId": "cmd",
                        "content": "Usage mode: \u2068on\u2069.", "createdAt": t_str},
                "st_cmd": {"id": "st_cmd", "role": "user", "content": "/status", "createdAt": t_str},
                "st": {"id": "st", "role": "assistant", "replyToMessageId": "st_cmd",
                       "content": "total_input_tokens=70 total_output_tokens=10 usage=on", "createdAt": t_str},
                "r1": {"id": "r1", "role": "assistant",
                       "content": "hello\n[usage] context_tokens=1000 response_tokens=200 source=provider",
                       "createdAt": t_str,
                       "analytics": {"requestSentAtMs": 1000, "firstTokenAtMs": 1500, "lastTokenAtMs": 3500}},
            },
        }
        tx.write_text(json.dumps(payload))
        got = muse.scan(None, self.ranges)
        self.assertTrue(got["available"])
        self.assertIs(got["usage_off"], False)
        self.assertEqual(got["snapshot_total"], 80)
        today = got["ranges"]["today"]
        self.assertEqual((today["input"], today["output"], today["count"], today["ttft_ms"], today["tps"]),
                         (1000, 200, 1, 500, 100.0))
        archive = (self.user_dir / "muse_history.sqlite3").read_bytes()
        self.assertNotIn(b"private-account-key", archive)
        self.assertNotIn(b"hello", archive)
        safe = sync.safe_payload({"muse": got, "musecode": {}, "_errors": {"muse": "local"}})
        self.assertNotIn("muse", safe)
        self.assertIn("musecode", safe)
        self.assertNotIn("muse", safe["_errors"])

    def test_skydive_union_persistence_and_sync_exclusion(self):
        base = self.home / "Library/Application Support/com.openai.sky.dive/Tasks"
        day_start = self.now.replace(hour=0, minute=0, second=0, microsecond=0).timestamp()

        def make_db(scope):
            p = base / scope / "primary.sqlite3"
            p.parent.mkdir(parents=True)
            db = sqlite3.connect(p)
            self.addCleanup(db.close)
            db.execute("PRAGMA journal_mode=wal")
            db.execute("CREATE TABLE history_items(id TEXT PRIMARY KEY, created REAL, record BLOB)")
            db.execute("CREATE TABLE tasks(id INTEGER PRIMARY KEY, record BLOB)")
            return db

        db1 = make_db("scope-secret-1")
        db1.executemany("INSERT INTO history_items VALUES(?,?,?)", [
            ("sessA/win1/1", day_start + 10, b"body"),
            ("sessA/win1/2", day_start + 70, b"body"),
        ])
        db1.execute("INSERT INTO tasks VALUES(1,?)", (json.dumps({"created": day_start + 15, "title": "secret"}).encode(),))
        db1.commit()

        db2 = make_db("scope-secret-2")
        db2.executemany("INSERT INTO history_items VALUES(?,?,?)", [
            ("sessB/win1/1", day_start + 40, b"body"),
            ("sessB/win1/2", day_start + 110, b"body"),
        ])
        db2.commit()

        first = skydive.scan(None, self.ranges, now=self.now.timestamp())
        self.assertEqual(first["ranges"]["today"], {"sessions": 2, "seconds": 100.0, "tasks": 1})
        # 删除源库后仍保留历史
        (base / "scope-secret-1/primary.sqlite3").unlink()
        (base / "scope-secret-2/primary.sqlite3").unlink()
        after = skydive.scan(None, self.ranges, now=self.now.timestamp())
        self.assertEqual(after["ranges"]["today"], {"sessions": 2, "seconds": 100.0, "tasks": 1})
        archive_text = (self.user_dir / "skydive_history.json").read_text()
        for word in ("scope-secret", "sessA", "secret", "body"):
            self.assertNotIn(word, archive_text)
        safe = sync.safe_payload({"skydive": after, "_errors": {"skydive": "local", "codex": "err"}})
        self.assertNotIn("skydive", safe)
        self.assertEqual(safe["_errors"], {"codex": "err"})
        # 损坏存档不能被空表覆盖
        archive_path = self.user_dir / "skydive_history.json"
        archive_path.write_text("{corrupt-json")
        corrupt = skydive.scan(None, self.ranges, now=self.now.timestamp())
        self.assertTrue(corrupt.get("partial"))
        self.assertEqual(archive_path.read_text(), "{corrupt-json")


if __name__ == "__main__":
    unittest.main()
