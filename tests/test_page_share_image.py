"""整页截图必须裁掉悬浮底栏垫脚和临时滚动缓冲（避免底部多出大片空白）。

悬浮底栏叠在内容上，各页面滚动区底部都会垫出 `floatingTabBarInset`（整条滑出 76pt、圆钮 70pt），
普通页面滚动区还会垫出临时的 `toolScrollSlack`。`PageScrollMarker` 必须挂在这些底部垫脚之前，
这样 `PageShareImage.capture` 才能把裁切下沿对齐到页面真实内容的底边。
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"


def func_body(text: str, signature: str) -> str:
    start = text.index(signature)
    brace = text.index("{", start)
    depth = 0
    for i in range(brace, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[start:i + 1]
    raise AssertionError(f"未找到函数结束括号: {signature}")


class PageShareImageTests(unittest.TestCase):
    def test_page_scroll_marker_precedes_bottom_scroll_padding(self):
        panel = (SRC / "PanelView.swift").read_text(encoding="utf-8")

        page_scroll = func_body(panel, "func pageScroll(for m: PanelMode)")
        marker_in_projects = page_scroll.index(".background(PageScrollMarker())")
        inset_in_projects = page_scroll.index(".padding(.bottom, floatingTabBarInset)")
        self.assertLess(
            marker_in_projects,
            inset_in_projects,
            "pageScroll(for:)（项目页）里 .background(PageScrollMarker()) 必须放在 "
            ".padding(.bottom, floatingTabBarInset) 之前，不然整页截图会把悬浮底栏留白一起截进去",
        )

        page_area = func_body(panel, "func pageScrollArea(for m: PanelMode)")
        marker_in_area = page_area.index(".background(PageScrollMarker())")
        slack_in_area = page_area.index(".padding(.bottom, toolScrollSlack)")
        inset_in_area = page_area.index(".padding(.bottom, floatingTabBarInset)")
        self.assertLess(
            marker_in_area,
            slack_in_area,
            "pageScrollArea(for:) 里 .background(PageScrollMarker()) 必须放在 "
            ".padding(.bottom, toolScrollSlack) 之前，不然工具行展开/收起时截图会把临时滚动缓冲截进去",
        )
        self.assertLess(
            marker_in_area,
            inset_in_area,
            "pageScrollArea(for:) 里 .background(PageScrollMarker()) 必须放在 "
            ".padding(.bottom, floatingTabBarInset) 之前，不然整页截图会把悬浮底栏留白一起截进去",
        )

    def test_page_share_capture_crops_to_content_marker(self):
        share = (SRC / "PageShareImage.swift").read_text(encoding="utf-8")
        marker = func_body(share, "struct PageScrollMarker")
        self.assertIn(
            "PageShareImage.shownContent",
            marker,
            "PageScrollMarker 上报滚动区时必须同步更新 PageShareImage.shownContent，供整页截图量真实内容底边",
        )
        self.assertIn(
            "PageShareImage.shownScroll",
            marker,
            "PageScrollMarker 仍须更新 PageShareImage.shownScroll",
        )

        capture = func_body(share, "static func capture(")
        self.assertRegex(
            capture,
            r"contentRegion\s*\(",
            "PageShareImage.capture 必须用 contentRegion(marker:) 把截图范围裁到真实内容底边",
        )
        self.assertRegex(
            capture,
            r"snapshotBody\([^)]*region:\s*region",
            "PageShareImage.capture 必须把 region 传给 snapshotBody，不能再无条件截整个 documentView",
        )


if __name__ == "__main__":
    unittest.main()
