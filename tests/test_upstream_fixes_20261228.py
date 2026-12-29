"""2026-12-28 上游动态报告对应自实现修复的回归测试。"""

import json
import os
import sqlite3
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

from collector.commands import quota_cycles, quota_detail
from collector.core import deepseek_price, ledger, pricing, timeutil
from collector.core.cache import ToolCache
from collector.core.timeutil import Ranges
from collector.quotas import codex as codex_quota
from collector.quotas import common as quota_common
from collector.quotas import cursor as cursor_quota
from collector.quotas import grok as grok_quota
from collector.quotas import grok_bot as grok_bot_quota
from collector.quotas import grok_bot_helper
from collector.quotas import kimi as kimi_quota
from collector.quotas.context import Context
from collector.tools import claude as claude_tool
from collector.tools import codex as codex_tool
from collector.tools import gemini as gemini_tool
from collector.tools import kimicode as kimicode_tool
from collector.tools import qoder as qoder_tool
from collector import sync


def _varint(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def _field_varint(number, value):
    return _varint((number << 3) | 0) + _varint(value)


def _field_bytes(number, payload):
    return _varint((number << 3) | 2) + _varint(len(payload)) + payload


def _make_antigravity_gen(model, epoch, inp, out, cached=0, thoughts=0, reply=None,
                          response_id=None, enum=None, ttft_sec=None, stream_sec=None):
    usage = b""
    if enum is not None:
        usage += _field_varint(1, enum)
    usage += _field_varint(2, inp)
    usage += _field_varint(3, out + thoughts if reply is None else reply + thoughts)
    if cached:
        usage += _field_varint(5, cached)
    if response_id:
        usage += _field_bytes(7, response_id.encode("utf-8"))
    if thoughts:
        usage += _field_varint(9, thoughts)
    if reply is not None:
        usage += _field_varint(10, reply)
    ts_payload = _field_bytes(4, _field_varint(1, int(epoch)))
    record = _field_bytes(19, model.encode("utf-8")) + _field_bytes(4, usage) + _field_bytes(9, ts_payload)
    if enum is not None:
        record += _field_varint(3, enum)
    if ttft_sec is not None:
        record += _field_bytes(11, _field_varint(1, int(ttft_sec)))
    if stream_sec is not None:
        record += _field_bytes(12, _field_varint(1, int(stream_sec)))
    return _field_bytes(1, record)


class TestUsageCalendarAndTimezone(unittest.TestCase):
    def test_calendar_preserves_historical_zone_and_strips_from_sync(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "ledger.json")
            book = ledger.Ledger(path, now=lambda: 1_760_000_000)
            book.open()
            book.observe_usage_zone(now=1_760_000_000, zone_name="Asia/Shanghai", offset_seconds=8 * 3600)
            self.assertTrue(book.dirty)
            book.dirty = False
            book.observe_usage_zone(now=1_760_000_500, zone_name="Asia/Shanghai", offset_seconds=8 * 3600)
            self.assertFalse(book.dirty)
            self.assertEqual(book.data["_usage_calendar"]["through"], 1_760_000_500)

            book.observe_usage_zone(now=1_760_010_000, zone_name="America/Los_Angeles", offset_seconds=-7 * 3600)
            self.assertTrue(book.dirty)
            past = book.usage_calendar_past()
            self.assertEqual(len(past), 1)
            self.assertEqual(past[0][1], "Asia/Shanghai")

            # 2025-10-09T17:00:00Z 在上海是 10-10 01:00，在洛杉矶是 10-09 10:00
            ts = datetime(2025, 10, 9, 17, 0, tzinfo=timezone.utc).timestamp()
            self.assertEqual(timeutil.usage_local_time(ts, past=past).date().isoformat(), "2025-10-10")
            self.assertEqual(timeutil.usage_local_time(ts, past=past).hour, 1)

            # 坏的 _usage_calendar 不会导致账本读失败
            bad = dict(book.data, _usage_calendar={"zone": "UTC", "offset": 999999, "through": 1, "past": "oops"})
            parsed = ledger.parse(json.dumps(bad))
            self.assertNotIn("_usage_calendar", parsed)

            # 同步快照不带 _usage_calendar，也不带 Antigravity _refill
            captured = {}

            class DummySources:
                def ledger(self):
                    return {"v": 1, "tools": {"claude": {"2025-10-10": {"in": 1}}},
                            "_usage_calendar": book.data["_usage_calendar"]}

                def anchors(self):
                    return {"antigravity-gemini-weekly": [{"reset": 2_000_000_000, "max_used": 5, "_refill": {"cuts": []}}]}

            with mock.patch.object(sync, "write_configured", side_effect=lambda payload, _src: captured.update(payload) or True):
                self.assertEqual(sync.write_sync({}, DummySources()), 0)
            self.assertNotIn("_usage_calendar", captured["_ledger"])
            self.assertNotIn("_refill", captured["_quota_anchors"]["antigravity-gemini-weekly"][0])


class TestDeepSeekFlashAliases(unittest.TestCase):
    def test_dash_version_flash_aliases_never_fall_back_to_pro_or_opus(self):
        book = pricing.PriceBook(catalog={"models": {
            "deepseek/deepseek-v4-pro": {"in": 0.66, "out": 1.98, "cache_read": 0.022, "cache_write": 0.0},
            "deepseek/deepseek-v4.1-flash": {"in": 0.14, "out": 0.56, "cache_read": 0.01, "cache_write": 0.0},
            "deepseek/deepseek-v4-flash-0731": {"in": 0.10, "out": 0.40, "cache_read": 0.01, "cache_write": 0.0},
        }}, overrides={}, official={})
        self.assertEqual(pricing.deepseek_flash_name("deepseek/deepseek-v4-1-flash"), "deepseek-v4.1-flash")
        self.assertEqual(pricing.deepseek_flash_name("deepseek/deepseek-v4-flash-0731"), "deepseek-v4-flash-0731")
        self.assertEqual(book.pricing_id("deepseek-v4-1-flash"), "deepseek/deepseek-v4.1-flash")
        self.assertEqual(book.pricing_id("deepseek-v4-2-flash"), "deepseek/deepseek-v4.1-flash")
        self.assertIsNone(book.pricing_id("deepseek-v3-flash"))
        self.assertIsNone(book.resolve("deepseek-v3-flash"))
        self.assertEqual(deepseek_price.official_model("deepseek-v4-1-flash", book), "deepseek-v4-flash")
        self.assertEqual(deepseek_price.official_model("deepseek-v4-flash-0731", book), "deepseek-v4-flash")


class TestKimiDesktopSessions(unittest.TestCase):
    def _write_modern_wire(self, root, session_folder, sid, records):
        session_dir = Path(root) / "sessions" / "proj" / session_folder
        agent_dir = session_dir / "agents" / "main"
        agent_dir.mkdir(parents=True, exist_ok=True)
        (session_dir / "state.json").write_text(json.dumps({"id": sid, "cwd": "/tmp/demo"}), encoding="utf-8")
        wire = agent_dir / "wire.jsonl"
        wire.write_text("".join(json.dumps(r) + "\n" for r in records), encoding="utf-8")
        return wire

    def test_desktop_sessions_included_without_touching_cli_credentials_and_deduped_across_roots(self):
        with tempfile.TemporaryDirectory() as tmp:
            cli = Path(tmp) / ".kimi-code"
            desktop = Path(tmp) / "Library/Application Support/kimi-desktop/daimon-share/daimon/runtime/kimi-code/home"
            now_ms = int(datetime.now(timezone.utc).timestamp() * 1000)
            rec_shared = {
                "type": "usage.record", "time": now_ms, "model": "kimi-k2",
                "usage": {"inputOther": 100, "output": 50, "inputCacheRead": 0, "inputCacheCreation": 0},
            }
            rec_desktop_only = {
                "type": "usage.record", "time": now_ms + 500, "model": "kimi-k2",
                "usage": {"inputOther": 40, "output": 30, "inputCacheRead": 0, "inputCacheCreation": 0},
            }
            step_end = {
                "type": "context.append_loop_event", "time": now_ms + 400,
                "event": {"type": "step.end", "usage": rec_desktop_only["usage"],
                          "llmServerDecodeMs": 1000, "llmFirstTokenLatencyMs": 200},
            }
            self._write_modern_wire(cli, "cli-copy", "shared-sid", [rec_shared])
            self._write_modern_wire(desktop, "desktop-copy", "shared-sid", [rec_shared, step_end, rec_desktop_only])
            cred_file = desktop / "credentials" / "kimi-code.json"
            cred_file.parent.mkdir(parents=True, exist_ok=True)
            cred_file.write_text(json.dumps({"access_token": "desktop-only-token"}), encoding="utf-8")

            env_clean = {k: v for k, v in os.environ.items()
                         if k not in ("TOKEI_KIMI_DIR", "KIMI_CODE_HOME", "KIMI_SHARE_DIR")}
            with mock.patch.dict(os.environ, env_clean, clear=True), \
                    mock.patch("collector.core.paths.home", return_value=tmp):
                ctx = Context(env=env_clean)
                self.assertIsNone(kimi_quota._credentials(ctx, int(now_ms / 1000)))
                result = kimicode_tool.scan(pricing.PriceBook({}, {}, {}), Ranges(), cache_dir=str(Path(tmp) / "cache"))
                today = result["ranges"]["today"]
                self.assertEqual(today["in"], 140)
                self.assertEqual(today["out"], 80)
                self.assertEqual(today["sessions"], 1)
                self.assertTrue(today["perf"]["models"])


class TestClaudeSideCallSpelling(unittest.TestCase):
    def test_cost_state_model_spelling_matches_assistant_message(self):
        book = pricing.PriceBook(catalog={
            "anthropic/claude-opus-5.5": {"in": 4.0, "out": 20.0, "cache_read": 0.2, "cache_write": 5.0},
        }, overrides={}, official={})
        entry = {
            "events": [{
                "in": 1000, "out": 500, "cr": 200, "cw": 0, "cw5": None, "cw1": None, "ws": 0,
                "model": "anthropic/claude-opus-5.5", "mid": "m1", "rid": "r1", "eid": "e1",
                "sidechain": False, "line": 1, "ts": "2026-12-28T01:00:00+00:00", "cost": 0.014,
            }],
            "costs": [{
                "line": 2, "at": 1_798_419_600.0,
                "usage": {"claude-opus-5-5[1m]": {
                    "in": 1000, "out": 500, "cr": 200, "cw": 0, "cw5": 0, "cw1": 0, "ws": 0,
                }},
            }],
        }
        sides = claude_tool.side_calls("/tmp/session.jsonl", entry, [], book)
        self.assertEqual(sides, [])
        self.assertGreaterEqual(ledger.CLAUDE_ACCOUNTING_VERSION, 4)


class TestQoderAutoModel(unittest.TestCase):
    def test_auto_model_replaced_by_concrete_usage_model_and_stream_merge(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "session.jsonl"
            lines = [
                {"type": "runtime-config", "model": "Auto"},
                {"type": "assistant", "timestamp": "2026-12-28T01:00:01Z",
                 "message": {"id": "msg-1", "model": "Auto", "content": [],
                             "usage": {"input_tokens": 100, "output_tokens": 20}}},
                {"type": "assistant", "timestamp": "2026-12-28T01:00:02Z",
                 "message": {"id": "msg-1", "model": "Auto", "content": [],
                             "usage": {"input_tokens": 100, "output_tokens": 50,
                                       "request_id": "req-1", "model": "qwen3-coder-plus", "credits": 1.5}}},
            ]
            path.write_text("".join(json.dumps(row) + "\n" for row in lines), encoding="utf-8")
            parsed = qoder_tool.parse_cli_file(str(path))
            self.assertEqual(len(parsed["responses"]), 1)
            resp = parsed["responses"][0]
            self.assertEqual(resp["id"], "req-1")
            self.assertEqual(resp["model"], "qwen3-coder-plus")
            self.assertEqual(resp["out"], 50)
            self.assertEqual(resp["credits"], 1.5)
            self.assertIn("msg-1", parsed["provisional_ids"])


class TestAntigravityAndGeminiFixes(unittest.TestCase):
    def _create_db(self, path, gens, checkpoints=()):
        conn = sqlite3.connect(path)
        conn.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB)")
        conn.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB, step_type INTEGER)")
        for idx, blob in enumerate(gens):
            conn.execute("INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", (idx, blob))
        for idx, (meta, step_type) in enumerate(checkpoints):
            conn.execute("INSERT INTO steps (idx, metadata, step_type) VALUES (?, ?, ?)", (idx, meta, step_type))
        conn.commit()
        conn.close()

    def test_cross_fork_dedup_checkpoint_usage_and_experiment_pricing(self):
        with tempfile.TemporaryDirectory() as tmp:
            now = int(datetime.now(timezone.utc).timestamp())
            gen1 = _make_antigravity_gen("gemini-4-helium-high", now, 100, 40, cached=20, thoughts=10,
                                         response_id="resp-shared", enum=7, ttft_sec=1, stream_sec=2)
            # 检查点步骤：主用量用未出现在 gen_metadata 的响应 ID，枚举号 7 应映射为 gemini-4-helium-high
            cp_usage = (_field_varint(1, 7) + _field_varint(2, 50) + _field_varint(3, 30)
                        + _field_bytes(7, b"resp-cp"))
            cp_meta = _field_bytes(1, _field_varint(1, now)) + _field_bytes(9, cp_usage)
            db1 = Path(tmp) / "parent.db"
            db2 = Path(tmp) / "fork.db"
            self._create_db(db1, [gen1], checkpoints=[(cp_meta, 23)])
            self._create_db(db2, [gen1])

            book = pricing.PriceBook(catalog={}, overrides={}, official={})
            self.assertEqual(book.alias("gemini-4-helium-control"), "google/gemini-helium")
            self.assertEqual(gemini_tool.event_cost(book, "unknown", 1000, 1000, 0, 0), 0.0)

            res = gemini_tool.scan(book, Ranges(), cache_dir=str(Path(tmp) / "cache"), dirs=[tmp])
            today = res["ranges"]["today"]
            # resp-shared 只算一次（100+50 非缓存输入，40+30 输出，20 缓存，10 思考）
            self.assertEqual(today["in"], 150)
            self.assertEqual(today["out"], 70)
            self.assertEqual(today["cached"], 20)
            self.assertEqual(today["thoughts"], 10)
            # 检查点无耗时，不计入速度样本
            models = today["perf"]["models"]
            self.assertEqual(len(models), 1)
            self.assertEqual(next(iter(models.values()))["n"], 1)

    def test_fork_dedup_lowers_inflated_v4_day_while_preserving_archived_day(self):
        with tempfile.TemporaryDirectory() as tmp:
            now = int(datetime.now(timezone.utc).timestamp())
            today_key = datetime.fromtimestamp(now).astimezone().date().isoformat()
            archived_key = "2026-12-01"
            gen = _make_antigravity_gen("gemini-4-helium-high", now, 100, 40, response_id="resp-dup", enum=3)
            db1 = Path(tmp) / "a.db"
            db2 = Path(tmp) / "b.db"
            self._create_db(db1, [gen])
            self._create_db(db2, [gen])
            ledger_path = os.path.join(tmp, "ledger.json")
            book_ledger = ledger.Ledger(ledger_path, now=lambda: now)
            book_ledger.data = {"v": 1, "tools": {"gemini": {
                today_key: {"in": 200, "out": 80, "cached": 0, "thoughts": 0, "cost": 1.0,
                            "models": {"gemini-4-helium-high": {"in": 200, "out": 80, "cached": 0, "thoughts": 0, "cost": 1.0}},
                            "_ledger_version": gemini_tool.LEDGER_VERSION},
                archived_key: {"in": 500, "out": 100, "cached": 0, "thoughts": 0, "cost": 2.0,
                               "models": {}, "_ledger_version": gemini_tool.LEDGER_VERSION},
            }}}
            book = pricing.PriceBook(catalog={}, overrides={}, official={})
            ledger.activate(book_ledger)
            try:
                res = gemini_tool.scan(book, Ranges(), cache_dir=str(Path(tmp) / "cache"), dirs=[tmp])
            finally:
                ledger.deactivate()
            self.assertEqual(book_ledger.data["tools"]["gemini"][today_key]["in"], 100)
            self.assertEqual(book_ledger.data["tools"]["gemini"][archived_key]["in"], 500)
            self.assertEqual(res["ranges"]["all"]["in"], 600)

    def test_early_weekly_refill_splits_after_confirmation(self):
        now = 1_760_000_000
        reset = now + 4 * 86400
        key = "antigravity-gemini-weekly"
        anchors = {}
        # 先看到较高已用百分比 40%
        quota_detail.record_antigravity_readings(
            anchors, {"antigravity": {"available": True, "updated": now - 600,
                                      "windows": [{"id": key, "used_pct": 40.0, "reset": reset}]}}, now - 600)
        # 单次跌到 1% 只进 pending，不立即切段
        quota_detail.record_antigravity_readings(
            anchors, {"antigravity": {"available": True, "updated": now - 180,
                                      "windows": [{"id": key, "used_pct": 1.0, "reset": reset}]}}, now - 180)
        segs_pending = list(quota_detail._antigravity_week_segments(anchors, key, now - 180, reset))
        self.assertEqual(len(segs_pending), 1)
        self.assertTrue(segs_pending[0][6])
        # 第二次确认仍处于低位，切开新段并保留前段峰值 40%
        quota_detail.record_antigravity_readings(
            anchors, {"antigravity": {"available": True, "updated": now,
                                      "windows": [{"id": key, "used_pct": 2.0, "reset": reset}]}}, now)
        segs = list(quota_detail._antigravity_week_segments(anchors, key, now, reset))
        self.assertEqual(len(segs), 2)
        self.assertEqual(segs[0][0], now - 180)
        self.assertTrue(segs[0][5])
        self.assertEqual(segs[1][2], 40.0)
        self.assertFalse(segs[1][3])


class TestCodexFixes(unittest.TestCase):
    def test_auto_review_sibling_replay_and_exact_reset_boundary(self):
        # 精确到达重置时刻应视为翻篇
        now = 1_760_000_000
        shown = codex_quota.windows({"primary": {"used_percent": 90, "window_minutes": 300, "resets_at": now}},
                                    now, consumed={"p5": 100})
        self.assertTrue(shown["p5_stale"])

        # 兄弟线程继承的 codex-auto-review 快照会被剔除
        with tempfile.TemporaryDirectory() as tmp:
            child_path = Path(tmp) / "rollout-child.jsonl"
            child_path.write_text(json.dumps({
                "timestamp": "2026-12-28T01:05:00Z", "type": "event_msg",
                "payload": {"type": "token_count", "info": {"last_token_usage": {}, "total_token_usage": {}}},
            }) + "\n", encoding="utf-8")
            ev_sib = ["2026-12-28T01:00:00Z", "2026-12-28", 100, 10, 20, 5, 100, 10, 20, 5,
                      "codex-auto-review", "rid-1", None, None, False, None]
            ev_child_first = ["2026-12-28T01:05:00Z", "2026-12-28", 100, 10, 20, 5, 50, 5, 10, 2,
                              "codex-auto-review", None, None, None, False, None]
            ev_child_next = ["2026-12-28T01:06:00Z", "2026-12-28", 180, 15, 35, 8, 80, 5, 15, 3,
                             "codex-auto-review", "rid-2", None, None, False, None]
            ev_sib[2:6] = ev_child_first[2:6]
            ev_sib[6:10] = ev_child_first[6:10]
            entries = {
                "/tmp/sibling.jsonl": {"sid": "s1", "parent": "p", "page": None, "events": [ev_sib]},
                str(child_path): {"sid": "s2", "parent": "p", "page": None, "events": [ev_child_first, ev_child_next]},
            }
            replays = codex_tool.review_replay_days(entries)
            self.assertEqual(replays.get(str(child_path)), "2026-12-28")
            self.assertEqual(codex_tool.copied_prefix(str(child_path), entries, replays), 1)

    def test_resumed_session_does_not_replay_stale_week_or_five_hour_quota(self):
        now = 1_760_000_000
        week_reset = now + 5 * 86400
        five_reset = now + 3 * 3600
        old_ts = datetime.fromtimestamp(now - 600, tz=timezone.utc).isoformat()
        fresh_ts = datetime.fromtimestamp(now - 120, tz=timezone.utc).isoformat()
        now_ts = datetime.fromtimestamp(now, tz=timezone.utc).isoformat()
        resumed = {
            "limits": {"plan_type": "plus",
                       "primary": {"used_percent": 40, "window_minutes": 300, "resets_at": five_reset},
                       "secondary": {"used_percent": 30, "window_minutes": 10080, "resets_at": week_reset}},
            "limits_ts": now_ts, "week_since": old_ts, "five_since": old_ts, "plan": "plus",
        }
        independent = {
            "limits": {"plan_type": "plus",
                       "primary": {"used_percent": 100, "window_minutes": 300, "resets_at": five_reset},
                       "secondary": {"used_percent": 32, "window_minutes": 10080, "resets_at": week_reset}},
            "limits_ts": fresh_ts, "week_since": fresh_ts, "five_since": fresh_ts, "plan": "plus",
        }
        resolved_limits, _ = codex_quota.resolve_week_replay(resumed, [resumed, independent], None, now)
        self.assertEqual(resolved_limits["secondary"]["used_percent"], 32)
        five_replay = codex_quota.resolve_five_replay(resumed, [resumed, independent], None, now)
        self.assertIsNotNone(five_replay)
        self.assertEqual(five_replay[1]["used_percent"], 100)

        # 混合 +00:00 与 Z 格式时间戳，且后续不可比候选（周额度差 > 3%）不得清掉先前的 100% 耗尽命中
        old_z = datetime.fromtimestamp(now - 600, tz=timezone.utc).isoformat().replace("+00:00", "Z")
        fresh_plus = datetime.fromtimestamp(now - 180, tz=timezone.utc).isoformat()
        later_incomparable = datetime.fromtimestamp(now - 60, tz=timezone.utc).isoformat()
        resumed_z = dict(resumed, week_since=old_z, five_since=old_z)
        indep_plus = dict(independent, limits_ts=fresh_plus)
        incomp = {
            "limits": {"plan_type": "plus",
                       "primary": {"used_percent": 20, "window_minutes": 300, "resets_at": five_reset},
                       "secondary": {"used_percent": 40, "window_minutes": 10080, "resets_at": week_reset}},
            "limits_ts": later_incomparable, "week_since": later_incomparable, "five_since": later_incomparable,
            "plan": "plus",
        }
        resolved_mixed, _ = codex_quota.resolve_week_replay(resumed_z, [resumed_z, indep_plus], None, now)
        self.assertEqual(resolved_mixed["secondary"]["used_percent"], 32)
        five_mixed = codex_quota.resolve_five_replay(resumed_z, [resumed_z, incomp, indep_plus], None, now)
        self.assertIsNotNone(five_mixed)
        self.assertEqual(five_mixed[1]["used_percent"], 100)

    def test_cached_live_invalidates_expired_window_and_file_days_follow_calendar(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache_path = os.path.join(tmp, "codex_quota_cache.json")
            now = 1_760_000_000
            with open(cache_path, "w", encoding="utf-8") as handle:
                json.dump({"fetched_at": now - 10, "account_key": "acct", "auth_key": "auth",
                           "limits": {"primary": {"used_percent": 50, "window_minutes": 300, "resets_at": now}}},
                          handle)
            self.assertIsNone(codex_quota._cached_live(cache_path, 300, now, "acct", "auth"))

            # 2025-10-09T17:00:00Z 在上海是 2025-10-10 01:00
            ledger_book = ledger.Ledger(os.path.join(tmp, "ledger.json"), now=lambda: 1_760_010_000)
            ledger_book.open()
            ledger_book.observe_usage_zone(now=1_760_000_000, zone_name="Asia/Shanghai", offset_seconds=8 * 3600)
            ledger_book.observe_usage_zone(now=1_760_010_000, zone_name="America/Los_Angeles", offset_seconds=-7 * 3600)
            event = ["2025-10-09T17:00:00+00:00", "2025-10-09", 100, 0, 20, 0, 100, 0, 20, 0,
                     "gpt-5.5", "rid-tz", None, None, False, None]
            book = pricing.PriceBook(catalog={}, overrides={}, official={})
            ledger.activate(ledger_book)
            try:
                days = codex_tool.file_days([event], book)
            finally:
                ledger.deactivate()
            self.assertIn("2025-10-10", days)
            self.assertNotIn("2025-10-09", days)


class TestGrokBotAndGrokCliFixes(unittest.TestCase):
    def test_grok_bot_event_key_seconds_and_quota_only_retry(self):
        self.assertEqual(grok_bot_helper.event_key({"usageEventId": "evt-99", "eventKey": "old"}), "usage-id:evt-99")
        self.assertEqual(cursor_quota._grok_bot_model_name("—"), "unknown")

        with tempfile.TemporaryDirectory() as tmp:
            now = int(datetime.now(timezone.utc).timestamp())
            marker = "m1"
            with mock.patch("collector.quotas.common.paths.user_dir", return_value=tmp):
                quota_common.save_quota("grok_bot", marker, {"available": True, "windows": [{"used_pct": 10}]}, now - 600)
                quota_common.save_quota("grok_bot", marker, {"available": True, "windows": [{"used_pct": 12}]}, now,
                                        preserve_fetched_at=True)
                entry = quota_common.cache_entry("grok_bot")
                self.assertEqual(entry["fetched_at"], now - 600)

                started = []
                ctx = Context(env={})
                ctx.now = lambda: now
                with mock.patch.object(grok_bot_helper, "start", side_effect=lambda c, m, quota_only=False: started.append(quota_only) or (True, True)):
                    ret = grok_bot_quota._retry_quota_only(
                        ctx, marker, {"quotaFetched": False, "usageFetched": True},
                        {"available": True, "stale": True, "windows": [{"used_pct": 10}]})
                self.assertIsNotNone(ret)
                self.assertEqual(started, [True])

                # _quota_only 回填时不得用 unavailable 覆盖已有的 complete usage_fetch，且保留已有 usage
                prev_usage = {"ranges": {"all": {"tokens": 123, "requests": 1}}}
                prev_fetch = {"status": "complete", "received_events": 1, "reported_events": 1}
                quota_common.save_quota("grok_bot", marker, {
                    "available": True,
                    "windows": [{"used_pct": 12}],
                    "usage": prev_usage,
                    "usage_fetch": prev_fetch,
                }, now - 30)
                quota_only_payload = {
                    "quotaFetched": True,
                    "usageFetched": False,
                    "updated": now,
                    "_quota_only": True,
                    "sandUsage": {"usagePercent": 15, "hasNonZeroIncludedLimit": True,
                                  "currentPeriodStart": now - 3600, "nextResetTimestampUtc": now + 3600},
                }
                merged = grok_bot_quota._use_result(ctx, quota_only_payload, marker)
                self.assertEqual(merged.get("usage_fetch"), prev_fetch)
                self.assertEqual(merged.get("usage"), prev_usage)
                self.assertEqual(merged["windows"][0]["used_pct"], 15.0)

                # 若此前没有 usage_fetch，则 _quota_only 的 unavailable 兜底状态应被丢弃
                quota_common.save_quota("grok_bot", "m2", {"available": True, "windows": [{"used_pct": 5}]}, now - 30)
                merged_no_prev = grok_bot_quota._use_result(ctx, quota_only_payload, "m2")
                self.assertNotIn("usage_fetch", merged_no_prev)

    def test_grok_cli_timeout_is_15_and_avoids_false_expired_login(self):
        self.assertEqual(grok_quota.CLI_TIMEOUT, 15)
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            bin_dir = home / "bin"
            bin_dir.mkdir()
            exe = bin_dir / "grok"
            exe.write_text("#!/bin/sh\n", encoding="utf-8")
            exe.chmod(0o700)
            (home / "auth.json").write_text(json.dumps({
                "https://auth.x.ai": {"access_token": "tok", "expires_at": "2020-01-01T00:00:00Z"},
            }), encoding="utf-8")
            ctx = Context(env={})
            ctx.now = lambda: 1_760_000_000
            with mock.patch("collector.quotas.common.paths.user_dir", return_value=tmp), \
                    mock.patch.object(ctx, "run", side_effect=TimeoutError):
                with mock.patch.object(grok_quota, "_from_cli", return_value={}):
                    live = grok_quota._live(ctx, str(home), has_log=True)
                self.assertIsNone(live)


if __name__ == "__main__":
    unittest.main()
