"""查询命令（统计页、回顾页、项目足迹）：虚构样本上的回归验证。

样本最初由旧脚本生成入库（inputs.json 是新采集器形状的输入）；`expected.json` 已按
「全工具逐日表与账本合并」（日志被清理后仍保留模型明细、分项 token、24h 与星期分布）口径更新。
"""

import json
import os
import unittest
from datetime import date

from collector.commands import daily, projects, wrapped
from collector.commands.inputs import Inputs

FIXTURES = os.path.join(os.path.dirname(__file__), "fixtures", "commands")
PERIODS = ("all", "1d", "7d", "30d", "365d")


def load(name):
    with open(os.path.join(FIXTURES, name), encoding="utf-8") as handle:
        return json.load(handle)


def differences(old, new, where="", out=None):
    out = [] if out is None else out
    if isinstance(old, dict) and isinstance(new, dict):
        for key in sorted(set(old) | set(new)):
            if key not in new:
                out.append(f"{where}.{key}: 新的缺这一项")
            elif key not in old:
                out.append(f"{where}.{key}: 新的多出这一项")
            else:
                differences(old[key], new[key], f"{where}.{key}", out)
    elif isinstance(old, list) and isinstance(new, list):
        if len(old) != len(new):
            out.append(f"{where}: 条数 旧 {len(old)} / 新 {len(new)}")
        for index, (a, b) in enumerate(zip(old, new)):
            differences(a, b, f"{where}[{index}]", out)
    elif isinstance(old, (int, float)) and isinstance(new, (int, float)) and not isinstance(old, bool):
        if abs(old - new) > 1e-9 * max(1.0, abs(old), abs(new)):
            out.append(f"{where}: 旧 {old} / 新 {new}")
    elif old != new:
        out.append(f"{where}: 旧 {old!r} / 新 {new!r}")
    return out


class CommandFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        data = load("inputs.json")
        cls.inputs = Inputs(data["tools"], data["ledger"], data["provider_days"], date.fromisoformat(data["today"]))
        cls.expected = load("expected.json")

    def check(self, old, new, where):
        problems = differences(old, json.loads(json.dumps(new)), where)
        self.assertEqual(problems, [], "\n".join(problems[:20]))

    def test_daily_costs(self):
        for period in PERIODS:
            with self.subTest(period=period):
                self.check(self.expected["daily"][period], daily.build_daily_costs(self.inputs, period), "daily")

    def test_wrapped(self):
        for period in PERIODS:
            with self.subTest(period=period):
                self.check(self.expected["wrapped"][period], wrapped.build_wrapped(self.inputs, period), "wrapped")

    def test_dashboard_is_daily_plus_wrapped(self):
        for period in PERIODS:
            with self.subTest(period=period):
                self.check(self.expected["dashboard"][period], wrapped.build_dashboard(self.inputs, period), "dashboard")

    def test_projects(self):
        old = sorted(self.expected["projects"], key=lambda item: (item["last_active"], item["path"]), reverse=True)
        self.check(old, projects.build_projects(self.inputs, ports={}), "projects")

    def test_sample_covers_the_tricky_paths(self):
        # 样本要真的走到这些分支，否则上面的一致没有意义
        daily_all = self.expected["daily"]["all"]
        self.assertTrue(any(row["cost_cny"] for row in daily_all["daily"]))
        self.assertTrue(daily_all["provider_models"])
        self.assertTrue(any(row["tool"] == "grok_bot" for row in daily_all["models"]))
        self.assertTrue(any(row["cb_credits"] for row in daily_all["daily"]))
        self.assertTrue(any(row["copilot"] for row in daily_all["daily"]))   # 只有账本里有
        wrapped_all = self.expected["wrapped"]["all"]
        self.assertIn("Old Project", sum(wrapped_all["day_projects"].values(), []))   # 账本里归档的项目名
        self.assertTrue(any(name == "?" for name in (p["name"] for p in wrapped_all["projects"])))
        self.assertTrue(self.expected["projects"])

    def test_bad_values_do_not_break_the_page(self):
        data = load("inputs.json")
        data["tools"]["gemini"]["days"]["2026-12-14"]["in"] = "坏数据"
        inputs = Inputs(data["tools"], data["ledger"], data["provider_days"], date.fromisoformat(data["today"]))
        result = daily.build_daily_costs(inputs)
        self.assertTrue(result["daily"])


def _hours(hour, amount):
    slots = [0] * 24
    slots[hour] = amount
    return slots


class LedgerFallbackDetailTests(unittest.TestCase):
    TODAY = date(2026, 12, 28)

    def test_claude_all_logs_cleaned_restores_models_hours_weekday_and_counters(self):
        ledger = {
            "v": 1,
            "tools": {
                "claude": {
                    "2026-12-10": {
                        "in": 100, "out": 200, "cr": 700, "cw": 50, "cost": 1.25,
                        "models": {
                            "claude-sonnet-5-5": {"in": 60, "out": 120, "cr": 500, "cw": 20, "cost": 0.65},
                            "claude-opus-5-5": {"in": 40, "out": 80, "cr": 200, "cw": 30, "cost": 0.60},
                        },
                        "hours": _hours(15, 1050),
                        "projects": ["Tokei", "Pelmet"],
                    },
                    "2026-12-11": {
                        "in": 50, "out": 100, "cr": 250, "cw": 0, "cost": 0.50,
                        "models": {
                            "claude-sonnet-5-5": {"in": 50, "out": 100, "cr": 250, "cw": 0, "cost": 0.50},
                        },
                        "hours": _hours(2, 400),
                        "projects": ["Tokei"],
                    },
                }
            },
        }
        inputs = Inputs({"claude": {"days": {}}}, ledger, {}, self.TODAY)
        daily_out = daily.build_daily_costs(inputs, "all")
        wrapped_out = wrapped.build_wrapped(inputs, "all")

        by_name = {m["name"]: m for m in daily_out["models"]}
        self.assertIn("Sonnet 5.5", by_name)
        self.assertIn("Opus 5.5", by_name)
        self.assertEqual(by_name["Sonnet 5.5"]["tool"], "claude")
        self.assertEqual(by_name["Sonnet 5.5"]["tokens"], 1100)
        self.assertAlmostEqual(by_name["Sonnet 5.5"]["cost"], 1.15)
        self.assertEqual(by_name["Opus 5.5"]["tokens"], 350)
        self.assertEqual(daily_out["daily"][0]["c_in"], 100)
        self.assertEqual(daily_out["daily"][0]["c_out"], 200)
        self.assertEqual(daily_out["daily"][0]["c_cr"], 700)
        self.assertEqual(daily_out["daily"][0]["c_cw"], 50)

        self.assertEqual(wrapped_out["total_tokens"], 1450)
        self.assertAlmostEqual(wrapped_out["total_cost"], 1.75)
        self.assertEqual(wrapped_out["top_model"], {"name": "Sonnet 5.5", "tokens": 1100})
        self.assertEqual(wrapped_out["hours"][15], 1050)
        self.assertEqual(wrapped_out["hours"][2], 400)
        self.assertEqual(sum(wrapped_out["hours"]), 1450)
        self.assertEqual(wrapped_out["weekday"][date(2026, 12, 10).weekday()], 1050)
        self.assertEqual(wrapped_out["weekday"][date(2026, 12, 11).weekday()], 400)
        self.assertEqual(wrapped_out["day_projects"]["2026-12-10"], ["Pelmet", "Tokei"])

    def test_other_cleaned_tools_restore_models_and_hours_including_missing_tool_keys(self):
        ledger = {
            "v": 1,
            "tools": {
                "gemini": {
                    "2026-12-01": {
                        "in": 100, "out": 20, "cached": 60, "thoughts": 10, "cost": 0.4,
                        "models": {"gemini-4-neon": {"in": 100, "out": 20, "cached": 60, "thoughts": 10, "cost": 0.4}},
                        "hours": _hours(9, 130),
                    }
                },
                "grok": {
                    "2026-12-02": {
                        "in": 30, "out": 10, "cr": 40, "cw": 0, "reason": 5, "cost": 0.2,
                        "models": {"grok-4.6": {"in": 30, "out": 10, "cr": 40, "cw": 0, "reason": 5, "cost": 0.2}},
                        "hours": _hours(10, 85),
                    }
                },
                "mimocode": {
                    "2026-12-03": {
                        "in": 10, "out": 5, "cr": 20, "cw": 0, "reason": 0, "cost": 0.1,
                        "models": {"claude-sonnet-5-5": {"in": 10, "out": 5, "cr": 20, "cw": 0, "reason": 0, "cost": 0.1}},
                        "hours": _hours(11, 35),
                    }
                },
                "kimicode": {
                    "2026-12-04": {
                        "in": 20, "out": 10, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0,
                        "models": {"kimi-k3": {"in": 20, "out": 10, "cr": 0, "cw": 0, "reason": 0, "cost": 0.0}},
                        "hours": _hours(12, 30),
                    }
                },
                "deepseek_harness": {
                    "2026-12-05": {
                        "in": 10, "out": 5, "cr": 50, "cw": 0, "reason": 5, "cost": 0.05, "cost_cny": 0.36,
                        "models": {"deepseek-flash": {"in": 10, "out": 5, "cr": 50, "cw": 0, "reason": 5, "cost": 0.05, "cost_cny": 0.36}},
                        "hours": _hours(13, 70),
                    }
                },
                "qoder_ide": {
                    "2026-12-06": {"in": 100, "out": 25, "cached": 40, "hours": _hours(14, 125)}
                },
                "qoderwork": {
                    "2026-12-07": {"in": 60, "out": 15, "hours": _hours(16, 75)}
                },
            },
        }
        # Deliberately omit qoder and qoderwork from inputs.tools to verify no KeyError
        inputs = Inputs({}, ledger, {}, self.TODAY)
        daily_out = daily.build_daily_costs(inputs, "all")
        wrapped_out = wrapped.build_wrapped(inputs, "all")

        tools_present = {m["tool"] for m in daily_out["models"]}
        self.assertEqual(
            tools_present,
            {"gemini", "grok", "mimocode", "kimicode", "deepseek_harness", "qoder", "qoderwork"},
        )
        self.assertEqual(wrapped_out["hours"][9], 130)
        self.assertEqual(wrapped_out["hours"][10], 85)
        self.assertEqual(wrapped_out["hours"][11], 35)
        self.assertEqual(wrapped_out["hours"][12], 30)
        self.assertEqual(wrapped_out["hours"][13], 70)
        self.assertEqual(wrapped_out["hours"][14], 125)
        self.assertEqual(wrapped_out["hours"][16], 75)
        expected_total = 130 + 85 + 35 + 30 + 70 + 125 + 75
        self.assertEqual(wrapped_out["total_tokens"], expected_total)
        self.assertEqual(sum(wrapped_out["weekday"]), expected_total)

    def test_partial_day_cleanup_keeps_live_project_ranking(self):
        tools = {
            "claude": {
                "days": {
                    "2026-12-10": {
                        "in": 10, "out": 10, "cr": 0, "cw": 0, "cost": 0.1,
                        "models": {"claude-haiku-5-5": {"in": 10, "out": 10, "cr": 0, "cw": 0, "cost": 0.1}},
                        "hours": _hours(8, 20),
                    }
                },
                "project_usage_days": {
                    "2026-12-10": {
                        "/tmp/app": {"tokens": 20, "cost": 0.1, "cost_cny": 0.0, "models": {"claude-haiku-5-5": 20}, "sessions": ["s1"]}
                    }
                },
            }
        }
        ledger = {
            "v": 1,
            "tools": {
                "claude": {
                    "2026-12-10": {
                        "in": 100, "out": 100, "cr": 0, "cw": 0, "cost": 1.0,
                        "models": {"claude-opus-5-5": {"in": 100, "out": 100, "cr": 0, "cw": 0, "cost": 1.0}},
                        "hours": _hours(15, 200),
                        "projects": ["app"],
                    }
                }
            },
        }
        inputs = Inputs(tools, ledger, {}, self.TODAY)
        wrapped_out = wrapped.build_wrapped(inputs, "all")
        self.assertEqual(wrapped_out["total_tokens"], 200)
        self.assertEqual(wrapped_out["top_model"], {"name": "Opus 5.5", "tokens": 200})
        self.assertEqual(wrapped_out["hours"][15], 200)
        self.assertEqual([(p["name"], p["tokens"]) for p in wrapped_out["projects"]], [("app", 20)])

    def test_old_ledger_without_models_or_hours_keeps_live_details(self):
        tools = {
            "codebuddy": {
                "days": {
                    "2026-12-03": {
                        "in": 70, "out": 80, "cr": 0, "cw": 0, "cost": 0.0, "credits": 3.25,
                        "models": {"glm-5.1": {"in": 70, "out": 80, "cr": 0, "cw": 0, "cost": 0.0, "credits": 3.25}},
                        "hours": _hours(11, 150),
                    }
                }
            }
        }
        ledger = {
            "v": 1,
            "tools": {
                "codebuddy": {
                    "2026-12-03": {"in": 70, "out": 80, "cost": 0.0, "credits": 5.0}
                }
            },
        }
        inputs = Inputs(tools, ledger, {}, self.TODAY)
        daily_out = daily.build_daily_costs(inputs, "all")
        wrapped_out = wrapped.build_wrapped(inputs, "all")
        self.assertEqual(daily_out["daily"][0]["cb_credits"], 5.0)
        self.assertEqual(len(daily_out["models"]), 1)
        self.assertEqual(daily_out["models"][0]["tool"], "codebuddy")
        self.assertEqual(wrapped_out["hours"][11], 150)

    def test_newer_live_ledger_version_wins_even_when_smaller(self):
        tools = {
            "gemini": {
                "days": {
                    "2026-12-08": {
                        "in": 100, "out": 20, "cached": 50, "thoughts": 10, "cost": 0.5,
                        "_ledger_version": 5,
                        "models": {"gemini-4-neon": {"in": 100, "out": 20, "cached": 50, "thoughts": 10, "cost": 0.5}},
                        "hours": _hours(14, 130),
                    }
                }
            }
        }
        ledger = {
            "v": 1,
            "tools": {
                "gemini": {
                    "2026-12-08": {
                        "in": 300, "out": 60, "cached": 150, "thoughts": 30, "cost": 1.5,
                        "_ledger_version": 4,
                        "models": {"gemini-4-neon": {"in": 300, "out": 60, "cached": 150, "thoughts": 30, "cost": 1.5}},
                        "hours": _hours(14, 390),
                    }
                }
            },
        }
        inputs = Inputs(tools, ledger, {}, self.TODAY)
        daily_out = daily.build_daily_costs(inputs, "all")
        wrapped_out = wrapped.build_wrapped(inputs, "all")
        self.assertEqual(daily_out["models"][0]["tokens"], 130)
        self.assertAlmostEqual(daily_out["models"][0]["cost"], 0.5)
        self.assertEqual(wrapped_out["hours"][14], 130)
        self.assertEqual(wrapped_out["top_model"]["tokens"], 130)

    def test_zero_activity_ledger_day_does_not_create_empty_row_or_active_day(self):
        ledger = {
            "v": 1,
            "tools": {
                "claude": {
                    "2026-12-19": {
                        "in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0,
                        "models": {"<synthetic>": {"in": 0, "out": 0, "cr": 0, "cw": 0, "cost": 0}},
                        "hours": [0] * 24,
                        "projects": ["auto-intel-mcp-test"],
                    }
                }
            },
        }
        inputs = Inputs({"claude": {"days": {}}}, ledger, {}, self.TODAY)
        daily_out = daily.build_daily_costs(inputs, "all")
        wrapped_out = wrapped.build_wrapped(inputs, "all")
        self.assertEqual(daily_out["daily"], [])
        self.assertEqual(daily_out["models"], [])
        self.assertEqual(wrapped_out["active_days"], 0)
        self.assertEqual(wrapped_out["total_tokens"], 0)

    def test_matching_live_and_ledger_day_is_not_double_counted(self):
        day = {
            "in": 100, "out": 50, "cr": 200, "cw": 10, "cost": 0.9,
            "models": {"claude-sonnet-5-5": {"in": 100, "out": 50, "cr": 200, "cw": 10, "cost": 0.9}},
            "hours": _hours(18, 360),
        }
        inputs = Inputs(
            {"claude": {"days": {"2026-12-20": dict(day)}}},
            {"v": 1, "tools": {"claude": {"2026-12-20": dict(day)}}},
            {},
            self.TODAY,
        )
        daily_out = daily.build_daily_costs(inputs, "all")
        wrapped_out = wrapped.build_wrapped(inputs, "all")
        self.assertEqual(daily_out["daily"][0]["tokens"], 360)
        self.assertAlmostEqual(daily_out["daily"][0]["total"], 0.9)
        self.assertEqual(daily_out["models"][0]["tokens"], 360)
        self.assertEqual(wrapped_out["total_tokens"], 360)
        self.assertAlmostEqual(wrapped_out["total_cost"], 0.9)
        self.assertEqual(sum(wrapped_out["hours"]), 360)


if __name__ == "__main__":
    unittest.main()
