"""Account cards prioritize locally active tools without dropping unavailable cards."""
import unittest
from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class AccountCardOrderingTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_active_cards_precede_inactive_cards_stably(self):
        result = run_swift_check([SRC / "AccountCardOrdering.swift", SWIFT_TESTS_DIR / "AccountCardOrderingCheck.swift"])
        self.assertIn("account card ordering checks passed", result.stdout)

    def test_accounts_page_snapshots_local_activity_on_panel_open(self):
        page = (SRC / "AccountsPageView.swift").read_text()
        delegate = (SRC / "AppDelegate.swift").read_text()
        self.assertIn("AccountCardOrdering.ordered(available, active: store.accountCardActiveTools)", page)
        self.assertIn("activityTracker.active(now: now, hold: dynamicSettings.hold", delegate)
        # 仅在打开面板那一刻快照一次在用工具；开着期间不重排，避免设置时卡片突然跳走。
        show = delegate.split("private func showPanel(anchorButton", 1)[1].split("panelController.show(", 1)[0]
        self.assertIn("updateAccountCardActivity()", show)
        self.assertEqual(
            delegate.count("updateAccountCardActivity("),
            2,
            "AppDelegate 中 updateAccountCardActivity( 只能出现定义与 showPanel 调用两处",
        )
        expiry = delegate.split("private func scheduleDynamicExpiry()", 1)[1].split("private func fitStatusItemWidth(", 1)[0]
        self.assertNotIn("Set(ActivityTool.all)", expiry, "面板开着时不要为账号页额外扩大到期重排范围")

    def test_accounts_page_respects_hidden_cards_and_reveal(self):
        page = (SRC / "AccountsPageView.swift").read_text()
        panel = (SRC / "PanelView.swift").read_text()
        # 账号页按用户隐藏名单过滤，提醒跳转的那张临时放行；名单走统一偏好键。
        self.assertIn("AccountCardOrdering.visible(ordered, hidden: hidden, revealed: revealed)", page)
        self.assertIn("@AppStorage(AppPreferences.accountCardsHidden.name)", page)
        # 开关列表遍历全部工具（没数据的也能提前关掉），而不是只列当前有数据的。
        self.assertIn("ForEach(AccountCardOrdering.allTools", page)
        # 每张能显示的卡都在开关列表里有一项，新加卡片时两头不会漏。
        for tool in ("claude", "codex", "antigravity", "grok-bot", "grok"):
            self.assertIn(f'tool == "{tool}"', page)
        # 提醒「看账号」先标记临时显示，再切页。
        body = panel.split("func openAccountCard(_ tool: String) {", 1)[1].split("\n    }", 1)[0]
        self.assertIn("store.accountCardRevealed = tool", body)
        # 复制页面成图时不带「调整」等操作控件。
        self.assertIn("@Environment(\\.maskPersonalInfo) private var capturing", page)

    def test_switch_animates_before_cards_relayout(self):
        # 开关和卡片显隐同一帧改，整页重排会冻住滑块弹簧、一下跳到头（Jason 装机后反馈）。
        # 开关只改草稿，停稳后再写入隐藏名单；开关的 set 里不许直接写 hiddenRaw。
        page = (SRC / "AccountsPageView.swift").read_text()
        toggle = page.split('Toggle("", isOn: Binding(', 1)[1].split("))", 1)[0]
        self.assertNotIn("hiddenRaw", toggle, "开关的 set 里不要直接写 hiddenRaw，改走 setShown（先动画、停稳再写入）")
        self.assertIn("draftHidden ?? hidden", toggle)
        body = page.split("private func setShown(", 1)[1].split("\n    }\n", 1)[0]
        self.assertIn("asyncAfter(deadline: .now() + Self.switchSettle)", body)
        self.assertIn("flushDraft(animated: true)", body)
        set_editing = page.split("private func setEditing(", 1)[1].split("\n    }\n", 1)[0]
        self.assertIn("flushDraft(animated: false)", set_editing)
        on_activity = page.split(".onPageActivity {", 1)[1].split("\n        }\n", 1)[0]
        self.assertIn("flushDraft(animated: false)", on_activity)
        self.assertIn(".onDisappear { flushDraft(animated: false) }", page)
