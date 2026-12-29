"""上游动态周报：面板读报告的规则（Swift）和脚本记录状态的规则（Python）。"""
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift

ROOT = Path(__file__).resolve().parent.parent


def load_watch(watch_dir, extra_env=None):
    env = {"TOKEI_UPSTREAM_WATCH_DIR": str(watch_dir)}
    if extra_env:
        env.update(extra_env)
    with mock.patch.dict(os.environ, env):
        spec = importlib.util.spec_from_file_location("upstream_watch", ROOT / "scripts" / "upstream_watch.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    return module


class UpstreamWatchPanelTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_report_parsing_and_status(self):
        result = run_swift_check(
            [CORE_SRC / "TokeiPaths.swift", SRC / "L10n.swift", SRC / "UpstreamWatch.swift",
             SWIFT_TESTS_DIR / "UpstreamWatchCheck.swift"],
            parse_as_library=True,
        )
        self.assertIn("Upstream watch checks passed", result.stdout)

    def test_section_only_shows_when_a_report_exists(self):
        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        self.assertIn("if let report = UpstreamWatchReport.load() { settingsUpstreamSection(report)", settings)

    def test_reminder_center_integrates_actionable_report(self):
        reminder = (SRC / "ReminderCenterView.swift").read_text(encoding="utf-8")
        self.assertIn("UpstreamWatchStore.shared", reminder)
        self.assertIn("guard let report, report.followCount > 0 else { return nil }", reminder)
        self.assertIn("upstreamUnreadRow(report)", reminder)
        self.assertIn("upstreamReadRow(report)", reminder)


class UpstreamWatchScriptTests(unittest.TestCase):
    def test_finish_archives_report_and_records_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            watch = load_watch(Path(tmp) / "watch")
            report = Path(tmp) / "r.md"
            report.write_text("# 上游动态 2026-12-22\n", encoding="utf-8")
            watch.finish(str(report), "abc123")
            state = json.loads((Path(tmp) / "watch" / "state.json").read_text())
            self.assertEqual(state["last_seen"], "abc123")
            self.assertEqual(state["checked_at"], state["reported_at"])
            self.assertTrue((Path(tmp) / "watch" / "latest.md").is_file())
            self.assertEqual(len(list((Path(tmp) / "watch" / "reports").glob("*.md"))), 1)

    def test_write_state_keeps_other_fields_and_survives_corrupt_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            watch = load_watch(Path(tmp))
            (Path(tmp) / "state.json").write_text("not json")
            self.assertEqual(watch.last_seen(), watch.FREEZE)
            watch.write_state(last_seen="a", reported_at="2026-12-15")
            watch.write_state(checked_at="2026-12-22")
            state = json.loads((Path(tmp) / "state.json").read_text())
            self.assertEqual(state, {"last_seen": "a", "reported_at": "2026-12-15", "checked_at": "2026-12-22"})

    def test_pending_filters_active_tools_and_only_boolean_quota_flags(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            watch_dir = root / "watch"
            usage_path = root / "last_usage.json"
            config_path = root / "config.json"
            watch = load_watch(watch_dir, {
                "TOKEI_USAGE_JSON": str(usage_path),
                "TOKEI_CONFIG_JSON": str(config_path),
            })

            # 无报告时输出 NO_PENDING_REPORT
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                self.assertEqual(watch.pending(), 0)
            self.assertIn("NO_PENDING_REPORT", buf.getvalue())

            # 有待处理报告时输出精简工具摘要和仅布尔 *_quota_enabled，不泄露其他配置/账号字段
            watch_dir.mkdir(parents=True)
            (watch_dir / "latest.md").write_text("# 上游动态 2026-12-28\n", encoding="utf-8")
            (watch_dir / "state.json").write_text(json.dumps({
                "last_seen": "tip-111", "reported_at": "2026-12-28", "checked_at": "2026-12-28",
            }), encoding="utf-8")
            usage_path.write_text(json.dumps({
                "codex": {"account": "secret@example.com", "ranges": {
                    "month": {"in": 100, "out": 20, "sessions": 2},
                    "year": {"in": 500, "out": 50, "sessions": 8},
                }},
                "idle_tool": {"ranges": {"month": {"in": 0, "out": 0, "sessions": 0}}},
                "quota_only": {"quota": {"available": True}},
            }), encoding="utf-8")
            config_path.write_text(json.dumps({
                "codex_quota_enabled": True,
                "grok_bot_quota_enabled": False,
                "fake_quota_enabled": "yes",
                "api_secret": "sk-should-never-appear",
            }), encoding="utf-8")

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                self.assertEqual(watch.pending(), 0)
            out = buf.getvalue()
            self.assertIn("PENDING_REPORT", out)
            self.assertIn("TIP tip-111", out)
            self.assertIn("- codex: month_tokens=120 year_tokens=550 year_sessions=8 quota=False", out)
            self.assertIn("- quota_only:", out)
            self.assertNotIn("idle_tool", out)
            self.assertNotIn("secret@example.com", out)
            self.assertIn("- codex_quota_enabled: true", out)
            self.assertIn("- grok_bot_quota_enabled: false", out)
            self.assertNotIn("fake_quota_enabled", out)
            self.assertNotIn("sk-should-never-appear", out)

            # 同步完成后再查应返回 NO_PENDING_REPORT
            watch.write_state(auto_synced_tip="tip-111")
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                self.assertEqual(watch.pending(), 0)
            self.assertIn("NO_PENDING_REPORT", buf.getvalue())
            self.assertIn("already_synced", buf.getvalue())

    def test_record_sync_injects_block_idempotently_and_keeps_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            watch_dir = root / "watch"
            (watch_dir / "reports").mkdir(parents=True)
            watch = load_watch(watch_dir)
            original = (
                "# 上游动态 2026-12-28（上游 v1 → v2，3 个提交）\n\n"
                "**一句话**：测试摘要\n\n"
                "## 清单\n"
                "1. **示例项**\n"
                "   建议：跟（原因）\n"
            )
            (watch_dir / "latest.md").write_text(original, encoding="utf-8")
            (watch_dir / "reports" / "2026-12-28.md").write_text(original, encoding="utf-8")
            (watch_dir / "state.json").write_text(json.dumps({
                "last_seen": "tip-222", "reported_at": "2026-12-28", "checked_at": "2026-12-28",
            }), encoding="utf-8")

            s1 = root / "s1.md"
            s1.write_text("- 已自动落地并装机：第一版\n", encoding="utf-8")
            self.assertEqual(watch.record_sync("tip-222", "done", str(s1)), 0)

            s2 = root / "s2.md"
            s2.write_text("## 自动同步结果\n- 已自动落地并装机：第二版\n", encoding="utf-8")
            self.assertEqual(watch.record_sync("tip-222", "done", str(s2)), 0)

            for path in (watch_dir / "latest.md", watch_dir / "reports" / "2026-12-28.md"):
                content = path.read_text(encoding="utf-8")
                self.assertTrue(content.startswith("# 上游动态 2026-12-28"))
                self.assertEqual(content.count(watch.AUTO_SYNC_START), 1)
                self.assertEqual(content.count("## 自动同步结果"), 1)
                self.assertIn("第二版", content)
                self.assertNotIn("第一版", content)
                self.assertLess(content.index("**一句话**"), content.index(watch.AUTO_SYNC_START))
                self.assertLess(content.index(watch.AUTO_SYNC_END), content.index("## 清单"))

            state = json.loads((watch_dir / "state.json").read_text(encoding="utf-8"))
            self.assertEqual(state["last_seen"], "tip-222")
            self.assertEqual(state["reported_at"], "2026-12-28")
            self.assertEqual(state["auto_synced_tip"], "tip-222")
            self.assertEqual(state["auto_sync_status"], "done")
            self.assertIn("auto_synced_at", state)

    def test_verify_live_checks_process_freshness_and_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            usage_path = root / "last_usage.json"
            watch = load_watch(root / "watch", {"TOKEI_USAGE_JSON": str(usage_path)})
            usage_path.write_text(json.dumps({"codex": {"ranges": {}}, "grok_bot": {"quota": {"available": True}}}),
                                  encoding="utf-8")
            mtime = int(usage_path.stat().st_mtime)
            ok_proc = subprocess.CompletedProcess(["pgrep"], 0)
            with mock.patch.object(watch.subprocess, "run", return_value=ok_proc):
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    self.assertEqual(watch.verify_live(mtime, wait=0), 0)
                self.assertIn("LIVE_OK", buf.getvalue())

            usage_path.write_text(json.dumps({"codex": {"error": "boom"}}), encoding="utf-8")
            mtime = int(usage_path.stat().st_mtime)
            with mock.patch.object(watch.subprocess, "run", return_value=ok_proc):
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    self.assertEqual(watch.verify_live(mtime, wait=0), 1)
                self.assertIn("codex.error=boom", buf.getvalue())

            usage_path.write_text(json.dumps({"grok_bot": {"quota": {"error": "timeout"}}}), encoding="utf-8")
            mtime = int(usage_path.stat().st_mtime)
            with mock.patch.object(watch.subprocess, "run", return_value=ok_proc):
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    self.assertEqual(watch.verify_live(mtime, wait=0), 1)
                self.assertIn("grok_bot.quota.error=timeout", buf.getvalue())


if __name__ == "__main__":
    unittest.main()
