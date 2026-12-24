import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class CodexAccountsTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_registry_swap_remove_and_no_secret_persistence(self):
        result = run_swift_check(
            [
                CORE_SRC / "AtomicFileStore.swift",
                CORE_SRC / "TokeiPaths.swift",
                CORE_SRC / "CodexAuthSwitcher.swift",
                SRC / "CodexAccounts.swift",
                SWIFT_TESTS_DIR / "CodexAccountsCheck.swift",
            ]
        )
        self.assertIn("codex accounts checks passed", result.stdout)

    def test_multi_account_dial_resolve_keeps_claude_and_codex_scoped(self):
        src = (SRC / "QuotaDialModel.swift").read_text(encoding="utf-8")
        self.assertIn('id.hasPrefix("codex#")', src)
        self.assertIn('preferred(prefix: "claude#")', src)
        self.assertIn('preferred(prefix: "codex#")', src)

    def test_sync_and_overview_integrate_codex_multi_account(self):
        self.assertIn(
            "CodexAccounts.attach(to: &raw, activeAccountId: stableCodexAccountId, allowAuthFallback: false)",
            (SRC / "DataLoader.swift").read_text(encoding="utf-8"),
        )
        self.assertIn("codexAccountQuotas", (SRC / "PanelView+ToolCards.swift").read_text(encoding="utf-8"))
        self.assertIn("codexAccountEntry", (SRC / "SubscriptionReminders.swift").read_text(encoding="utf-8"))
        self.assertIn("notifyCodexAccountChanged", (SRC / "WakeOrchestrator.swift").read_text(encoding="utf-8"))
        self.assertIn("AppPreferences.codexHideSignedOut", (SRC / "AppDelegate.swift").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
