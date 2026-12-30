import unittest

from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class CodexResumeAutomationTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_resume_automation_core_behavior(self):
        result = run_swift_check(
            [
                CORE_SRC / "AtomicFileStore.swift",
                CORE_SRC / "TokeiPaths.swift",
                CORE_SRC / "CodexResumeAutomation.swift",
                SWIFT_TESTS_DIR / "CodexResumeAutomationCheck.swift",
            ]
        )
        self.assertIn("codex resume automation checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_codex_relay_core_behavior(self):
        result = run_swift_check(
            [
                CORE_SRC / "AtomicFileStore.swift",
                CORE_SRC / "TokeiPaths.swift",
                CORE_SRC / "CodexResumeAutomation.swift",
                CORE_SRC / "CodexRelayCore.swift",
                SWIFT_TESTS_DIR / "CodexRelayCoreCheck.swift",
            ]
        )
        self.assertIn("codex relay core checks passed", result.stdout)

    @skip_unless_macos_swift()
    def test_panel_edit_shortcuts_and_multiline_newline(self):
        result = run_swift_check(
            [
                SRC / "PanelEditShortcuts.swift",
                SWIFT_TESTS_DIR / "PanelEditShortcutsCheck.swift",
            ]
        )
        self.assertIn("panel edit shortcuts checks passed", result.stdout)

    def test_codex_resume_wiring_and_safety_contracts(self):
        prefs_src = (CORE_SRC / "AppPreferences.swift").read_text(encoding="utf-8")
        self.assertIn("accountsCodexResumeExpanded", prefs_src)
        self.assertIn("accountsCodexResumeTab", prefs_src)

        card_src = (SRC / "AccountQuotaCards.swift").read_text(encoding="utf-8")
        self.assertIn("AppPreferences.accountsCodexResumeExpanded.name", card_src)
        self.assertIn("CodexResumeSection", card_src)
        self.assertIn("CodexDepletedResumeBanner", card_src)
        self.assertIn("relayOrchestrator.relayJob", card_src)

        page_src = (SRC / "AccountsPageView.swift").read_text(encoding="utf-8")
        self.assertIn("CodexResumeStore.shared.refresh()", page_src)

        view_src = (SRC / "CodexResumeSectionView.swift").read_text(encoding="utf-8")
        self.assertIn(".onChange(of: CodexResumeOpenKey(", view_src)
        self.assertIn(".onChange(of: quickRequest) { req in", view_src)
        self.assertIn("editMessageDraft", view_src)
        self.assertIn("保存修改", view_src)
        self.assertIn("ResumeMessageTextView", view_src)
        self.assertIn("pasteAsPlainText", view_src)
        self.assertIn("store.update(", view_src)
        self.assertIn("AppPreferences.accountsCodexResumeTab.name", view_src)
        self.assertIn("单次续跑", view_src)
        self.assertIn("循环接力", view_src)
        self.assertIn("开启多账号自动接力", view_src)

        app_del = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertIn("CodexRelayOrchestrator.shared.start()", app_del)
        self.assertIn("CodexRelayOrchestrator.shared.stop()", app_del)

        app_store = (SRC / "AppStore.swift").read_text(encoding="utf-8")
        self.assertIn("CodexRelayOrchestrator.shared.observeCodex(local.codexStat)", app_store)

        panel_src = (SRC / "PanelWindow.swift").read_text(encoding="utf-8")
        self.assertIn("PanelEditShortcuts.handleEditKeyEquivalent", panel_src)

        main_src = (SRC / "main.swift").read_text(encoding="utf-8")
        self.assertIn("PanelEditShortcuts.buildStandardMainMenu()", main_src)

        for path in (
            CORE_SRC / "CodexResumeAutomation.swift",
            CORE_SRC / "CodexRelayCore.swift",
            SRC / "CodexRelayOrchestrator.swift",
            SRC / "CodexResumeSectionView.swift",
        ):
            text = path.read_text(encoding="utf-8")
            self.assertNotIn(".agents/", text, f"{path.name} must not contain personal .agents/ paths")
            code_only = "\n".join(line.split("//")[0] for line in text.splitlines())
            self.assertNotIn("快照", code_only, f"{path.name} UI copy must not use jargon 快照")


if __name__ == "__main__":
    unittest.main()
