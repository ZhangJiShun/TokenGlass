import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class DockRestartTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_dock_restarter_state_machine(self):
        """重启程序坞控制器：防重入、成功/失败结果与定时清零、新点击覆盖旧定时器（不碰真实 Dock）。"""
        result = run_swift_check(
            [
                CORE_SRC / "SubprocessRunner.swift",
                SRC / "DockRestarter.swift",
                SWIFT_TESTS_DIR / "DockRestarterCheck.swift",
            ]
        )
        self.assertIn("dock restarter checks passed", result.stdout)

    def test_dock_restart_wired_in_quick_popover_and_tools_page(self):
        restarter = (SRC / "DockRestarter.swift").read_text(encoding="utf-8")
        self.assertIn("/usr/bin/killall", restarter)
        self.assertIn('"Dock"', restarter)

        quick = (SRC / "BrightnessPopover.swift").read_text(encoding="utf-8")
        self.assertIn("DockRestarter", quick, "快捷弹层应接入共享的 DockRestarter")
        self.assertIn('"dock.rectangle"', quick, "快捷弹层应使用与小工具页一致的程序坞图标")
        self.assertIn("dock.restart()", quick, "快捷弹层按钮应触发重启程序坞")
        self.assertIn('L("重启程序坞")', quick)
        # 按钮顺序与「小工具」页一致：擦屏幕 -> 重启程序坞 -> 防休眠
        self.assertLess(quick.index('QuickTile(icon: "display"'), quick.index("dock.restart()"))
        self.assertLess(quick.index("dock.restart()"), quick.index('QuickTile(icon: "cup.and.saucer"'))

        tools = (SRC / "PanelView+Tools.swift").read_text(encoding="utf-8")
        self.assertIn("DockRestarter.shared", tools, "小工具页应复用共享的 DockRestarter.shared")
        self.assertNotIn("/usr/bin/killall", tools, "小工具页不再保留重复的 killall 调用")


if __name__ == "__main__":
    unittest.main()
