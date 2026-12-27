"""GitHub repo star counter and post-install nudge guardrails."""
import unittest
from _swift_harness import CORE_SRC, SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class GitHubRepoStarsTests(unittest.TestCase):
    @skip_unless_macos_swift()
    def test_repo_star_policy_behavior(self):
        result = run_swift_check([CORE_SRC / "RepoStarPolicy.swift", SWIFT_TESTS_DIR / "RepoStarPolicyCheck.swift"])
        self.assertIn("repo star policy checks passed", result.stdout)

    def test_network_and_privacy_guards(self):
        code = (SRC / "GitHubRepoStars.swift").read_text(encoding="utf-8")
        self.assertIn("UpdateSecurity.isAllowedMetadataURL", code)
        self.assertIn("If-None-Match", code)
        self.assertIn("http.statusCode == 304", code)
        self.assertIn("maskPersonalInfo", code)
        self.assertIn("AppPreferences.githubStarsEnabled", code)
        self.assertNotIn("lanshuagent.com", code)
        self.assertNotIn("cclank/tokei", code)

    def test_views_wire_star_capsule_and_nudge_card(self):
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")
        settings = (SRC / "PanelView+Settings.swift").read_text(encoding="utf-8")
        self.assertIn("@AppStorage(AppPreferences.githubStarsEnabled.name)", panel)
        self.assertIn("OverviewStarNudgeCard(starStore: starStore)", panel)
        self.assertIn("GitHubStarCapsuleButton(", settings)
        self.assertIn('settingsToggleRow(L("GitHub 仓库 Star 数"), isOn: $githubStarsEnabled)', settings)
        self.assertNotIn("struct GitHubIcon:", settings)


if __name__ == "__main__":
    unittest.main()
