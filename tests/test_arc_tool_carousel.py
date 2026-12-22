import unittest

from _swift_harness import SRC, SWIFT_TESTS_DIR, run_swift_check, skip_unless_macos_swift


class ArcToolCarouselTests(unittest.TestCase):
    """总览弧形转盘：2 个工具左右互换不瞬移，4 个工具正对面边界平滑隐去。"""

    @skip_unless_macos_swift()
    def test_carousel_geometry_and_bounds(self):
        result = run_swift_check([
            SRC / "ArcToolCarouselGeometry.swift",
            SWIFT_TESTS_DIR / "ArcToolCarouselGeometryCheck.swift",
        ])
        self.assertIn("arc tool carousel geometry checks passed", result.stdout)

    def test_geometry_is_pure(self):
        text = (SRC / "ArcToolCarouselGeometry.swift").read_text(encoding="utf-8")
        for bad in ("import SwiftUI", "import AppKit"):
            self.assertNotIn(bad, text)

    def test_view_uses_shared_geometry(self):
        view = (SRC / "ArcToolCarousel.swift").read_text(encoding="utf-8")
        for needle in (
            "ArcToolCarouselGeometry.offset(",
            "ArcToolCarouselGeometry.clampDragPhi(",
            "ArcToolCarouselGeometry.dragEndTarget(",
            "ArcToolCarouselGeometry.followTarget(",
            "ArcToolCarouselGeometry.tintBlend(",
            "ArcToolCarouselGeometry.itemOpacity(",
        ):
            self.assertIn(needle, view)


if __name__ == "__main__":
    unittest.main()
