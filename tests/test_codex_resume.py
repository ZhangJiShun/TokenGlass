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

    def test_codex_resume_wiring_and_safety_contracts(self):
        prefs_src = (CORE_SRC / "AppPreferences.swift").read_text(encoding="utf-8")
        self.assertIn("accountsCodexResumeExpanded", prefs_src)

        card_src = (SRC / "AccountQuotaCards.swift").read_text(encoding="utf-8")
        self.assertIn("AppPreferences.accountsCodexResumeExpanded.name", card_src)
        self.assertIn("CodexResumeSection", card_src)
        self.assertIn("CodexDepletedResumeBanner", card_src)

        page_src = (SRC / "AccountsPageView.swift").read_text(encoding="utf-8")
        self.assertIn("CodexResumeStore.shared.refresh()", page_src)

        view_src = (SRC / "CodexResumeSectionView.swift").read_text(encoding="utf-8")
        self.assertIn(".onChange(of: CodexResumeOpenKey(", view_src)
        self.assertIn(".onChange(of: quickRequest) { req in", view_src)

        for path in (CORE_SRC / "CodexResumeAutomation.swift", SRC / "CodexResumeSectionView.swift"):
            text = path.read_text(encoding="utf-8")
            self.assertNotIn(".agents/", text, f"{path.name} must not contain personal .agents/ paths")
            code_only = "\n".join(line.split("//")[0] for line in text.splitlines())
            self.assertNotIn("快照", code_only, f"{path.name} UI copy must not use jargon 快照")


if __name__ == "__main__":
    unittest.main()
