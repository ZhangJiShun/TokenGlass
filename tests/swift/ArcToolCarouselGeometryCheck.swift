import Foundation

// 弧形转盘几何检查：重点守住 2 个工具不瞬移跳边、4 个及以上偶数个工具在边界不跳边。
@main
struct ArcToolCarouselGeometryCheck {
    static var failures: [String] = []
    static func check(_ ok: Bool, _ msg: String) {
        if !ok {
            failures.append(msg)
            print("FAIL " + msg)
        }
    }
    static func near(_ a: Double, _ b: Double, tol: Double = 0.001) -> Bool {
        abs(a - b) < tol
    }

    static func main() {
        // 1. 两个工具：左右一对，不首尾循环，停稳和动画全程都连续不跳边。
        check(near(ArcToolCarouselGeometry.offset(0, phi: 0, n: 2), 0), "2 个工具选中第 0 个时它在正中")
        check(near(ArcToolCarouselGeometry.offset(1, phi: 0, n: 2), 1), "2 个工具选中第 0 个时第 1 个在右边")
        check(near(ArcToolCarouselGeometry.offset(0, phi: 1, n: 2), -1), "2 个工具选中第 1 个时第 0 个在左边")
        check(near(ArcToolCarouselGeometry.offset(1, phi: 1, n: 2), 0), "2 个工具选中第 1 个时它在正中")

        for step in 0...100 {
            let phi = Double(step) / 100.0
            let o0 = ArcToolCarouselGeometry.offset(0, phi: phi, n: 2)
            let o1 = ArcToolCarouselGeometry.offset(1, phi: phi, n: 2)
            check(near(o0, -phi), "2 个工具拖动中第 0 个连续左移（phi=\(phi)）")
            check(near(o1, 1 - phi), "2 个工具拖动中第 1 个连续左移（phi=\(phi)）")
        }
        // 从第 1 个往左/右拖出边界时有阻尼，不会甩出循环。
        let under = ArcToolCarouselGeometry.clampDragPhi(-1.0, n: 2)
        let over = ArcToolCarouselGeometry.clampDragPhi(2.0, n: 2)
        check(under < 0 && under > -0.4, "2 个工具左越界阻尼回弹（得到 \(under)）")
        check(over > 1 && over < 1.4, "2 个工具右越界阻尼回弹（得到 \(over)）")
        check(near(ArcToolCarouselGeometry.clampDragPhi(0.42, n: 2), 0.42), "2 个工具区间内跟手")
        check(near(ArcToolCarouselGeometry.clampDragPhi(-2.5, n: 3), -2.5), "3 个及以上不限制拖动范围")

        let dragLeft = ArcToolCarouselGeometry.dragEndTarget(start: 0, phi: 0.6, predictedEndWidth: -180, stepWidth: 62, n: 2)
        check(near(dragLeft.target, 1) && dragLeft.index == 1, "2 个工具大幅左甩停在第 1 个")
        let dragRight = ArcToolCarouselGeometry.dragEndTarget(start: 1, phi: 0.4, predictedEndWidth: 180, stepWidth: 62, n: 2)
        check(near(dragRight.target, 0) && dragRight.index == 0, "2 个工具大幅右甩停在第 0 个")
        let bounceLeft = ArcToolCarouselGeometry.dragEndTarget(start: 0, phi: -0.2, predictedEndWidth: 120, stepWidth: 62, n: 2)
        check(near(bounceLeft.target, 0) && bounceLeft.index == 0, "2 个工具左端越界松手回到第 0 个")
        let bounceRight = ArcToolCarouselGeometry.dragEndTarget(start: 1, phi: 1.2, predictedEndWidth: -120, stepWidth: 62, n: 2)
        check(near(bounceRight.target, 1) && bounceRight.index == 1, "2 个工具右端越界松手回到第 1 个")

        check(ArcToolCarouselGeometry.followTarget(currentPhi: 0, targetIndex: 1, n: 2) == 1, "2 个工具外部切到第 1 个")
        check(ArcToolCarouselGeometry.followTarget(currentPhi: 1, targetIndex: 0, n: 2) == 0, "2 个工具外部切回第 0 个")
        check(ArcToolCarouselGeometry.followTarget(currentPhi: 1, targetIndex: 1, n: 2) == nil, "2 个工具目标未变不动")

        let tintLow = ArcToolCarouselGeometry.tintBlend(phi: -0.2, n: 2)
        let tintHigh = ArcToolCarouselGeometry.tintBlend(phi: 1.2, n: 2)
        check(tintLow.first == 0 && near(tintLow.fraction, 0), "2 个工具左越界颜色保持第 0 个")
        check((tintHigh.first == 1 && near(tintHigh.fraction, 0)) || (tintHigh.second == 1 && near(tintHigh.fraction, 1)),
              "2 个工具右越界颜色保持第 1 个")

        // 2. 3 个工具：保持首尾循环、左右对称。
        check(near(ArcToolCarouselGeometry.offset(0, phi: 0, n: 3), 0), "3 个工具第 0 个居中")
        check(near(ArcToolCarouselGeometry.offset(1, phi: 0, n: 3), 1), "3 个工具第 1 个在右")
        check(near(ArcToolCarouselGeometry.offset(2, phi: 0, n: 3), -1), "3 个工具第 2 个在左")
        check(near(ArcToolCarouselGeometry.followTarget(currentPhi: 0, targetIndex: 2, n: 3) ?? 99, -1), "3 个工具走最近一侧")

        // 3. 4 个工具：停稳时正对面边界（±2）完全隐去，两侧对称，切换过程无跳现跳隐。
        check(near(ArcToolCarouselGeometry.itemOpacity(distance: 0, n: 4), 1.0), "4 个工具正中不透明")
        check(near(ArcToolCarouselGeometry.itemOpacity(distance: 1, n: 4), 0.78), "4 个工具左右邻位保留原透明度")
        check(near(ArcToolCarouselGeometry.itemOpacity(distance: 2, n: 4), 0.0), "4 个工具正对面边界隐去")
        check(ArcToolCarouselGeometry.itemOpacity(distance: 1.99, n: 4) < 0.01, "4 个工具接近边界时渐隐完毕")
        check(ArcToolCarouselGeometry.itemOpacity(distance: 1.5, n: 4) > 0.1 && ArcToolCarouselGeometry.itemOpacity(distance: 1.5, n: 4) < 0.5,
              "4 个工具中段平滑淡出淡入")
        // 5+ 工具（含 6 个偶数）：±2.5 处本就为 0，原曲线不变。
        check(near(ArcToolCarouselGeometry.itemOpacity(distance: 2, n: 5), 0.46), "5 个工具第 2 格透明度不变")
        check(near(ArcToolCarouselGeometry.itemOpacity(distance: 2.5, n: 6), 0.0), "6 个工具第 2.5 格已隐去")
        check(near(ArcToolCarouselGeometry.itemOpacity(distance: 3.0, n: 6), 0.0), "6 个工具正对面边界隐去")

        if failures.isEmpty {
            print("arc tool carousel geometry checks passed")
        } else {
            exit(1)
        }
    }
}
