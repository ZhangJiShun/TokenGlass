import unittest

from _swift_harness import CORE_SRC, ROOT, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class CodexAuthSwitcherTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_switcher_and_state_bridge_behavior(self):
        result = run_swift_check(
            [
                CORE_SRC / "AtomicFileStore.swift",
                CORE_SRC / "TokeiPaths.swift",
                CORE_SRC / "CodexAuthSwitcher.swift",
                CORE_SRC / "CodexDesktopStateBridge.swift",
                SWIFT_TESTS_DIR / "CodexAuthSwitcherCheck.swift",
            ]
        )
        self.assertIn("codex auth switcher checks passed", result.stdout)

    def test_codex_sync_wiring_and_safety_contracts(self):
        sync_src = (SRC / "CodexAccountSync.swift").read_text(encoding="utf-8")
        self.assertIn("CodexAuthSwitcher.saveCurrent", sync_src)
        self.assertIn("CodexAuthSwitcher.restore", sync_src)
        self.assertIn("CodexAuthSwitcher.prepareCapture", sync_src)
        self.assertIn("CodexAuthSwitcher.rollback", sync_src)
        self.assertIn("CodexDesktopStateBridge.bridgeLocalState", sync_src)
        self.assertIn("CodexDesktopStateBridge.rollbackLocalState", sync_src)
        self.assertIn('desktopBundleID = "com.openai.codex"', sync_src)
        self.assertIn("CodexAccountSync.shared", (SRC / "AccountsPageView.swift").read_text(encoding="utf-8"))

        # Safety invariants
        for path in (CORE_SRC / "CodexAuthSwitcher.swift", CORE_SRC / "CodexDesktopStateBridge.swift", SRC / "CodexAccountSync.swift"):
            text = path.read_text(encoding="utf-8")
            self.assertNotIn(".agents/", text, f"{path.name} must not contain personal .agents/ paths")
            code_only = "\n".join(line.split("//")[0] for line in text.splitlines())
            self.assertNotIn("快照", code_only, f"{path.name} UI copy must not use jargon 快照")
            self.assertNotIn("codex logout", code_only, f"{path.name} must never invoke codex logout")

        # TokeiPaths exports all required codex switch paths
        paths_src = (CORE_SRC / "TokeiPaths.swift").read_text(encoding="utf-8")
        for sym in (
            "codexHomeDir",
            "codexAccountsFile",
            "codexSwitchVaultDir",
            "codexSwitchBackupsDir",
            "codexAuthMutationLockFile",
        ):
            self.assertIn(sym, paths_src)


if __name__ == "__main__":
    unittest.main()
