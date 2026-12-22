import Foundation

/// 总览弧形转盘的纯几何与位置计算（不依赖界面，方便单独测试）。
enum ArcToolCarouselGeometry {
    static let radius = 260.0
    /// 中间那枚图标的圆心离顶边多高。
    static let topY = 30.0
    static let span = 34.0
    static let discBox = 44.0

    // 离中间 0 / 1 / 2 / 2.5 格时的角度（度）、缩放、不透明度（v10 效果图 B 定稿）
    static let angle: [Double] = [0, 15.5, 28.5, 34]
    static let scale: [Double] = [1, 0.72, 0.56, 0.4]
    static let alpha: [Double] = [1, 0.78, 0.46, 0]

    static func mod(_ a: Int, _ n: Int) -> Int {
        let count = max(n, 1)
        return ((a % count) + count) % count
    }

    /// 第 j 个离中间几格。2 个工具时保持左右一对、不首尾循环；3 个及以上循环取最近的一侧。
    static func offset(_ j: Int, phi: Double, n: Int) -> Double {
        let count = max(n, 1)
        if count <= 2 { return Double(j) - phi }
        let half = Double(count) / 2
        var o = (Double(j) - phi + half).truncatingRemainder(dividingBy: Double(count))
        if o < 0 { o += Double(count) }
        return o - half
    }

    /// 拖动途中限制连续位置：2 个工具时越出 0...1 加阻尼回弹，不再循环甩边。
    static func clampDragPhi(_ raw: Double, n: Int) -> Double {
        let count = max(n, 1)
        guard count <= 2 else { return raw }
        let maxPhi = Double(count - 1)
        if raw < 0 { return raw / (1 - raw * 3.0) }
        if raw > maxPhi {
            let over = raw - maxPhi
            return maxPhi + over / (1 + over * 3.0)
        }
        return raw
    }

    static func dragEndTarget(start: Double, phi: Double, predictedEndWidth: Double,
                              stepWidth: Double, n: Int) -> (target: Double, index: Int) {
        let count = max(n, 1)
        let projected = start - predictedEndWidth / stepWidth
        if count <= 2 {
            let target = min(Double(count - 1), max(0, projected.rounded()))
            return (target, Int(target))
        }
        let target = min(phi + 2, max(phi - 2, projected)).rounded()
        return (target, mod(Int(target), count))
    }

    static func followTarget(currentPhi: Double, targetIndex: Int, n: Int) -> Double? {
        let count = max(n, 1)
        let clampedTarget = max(0, min(count - 1, targetIndex))
        if count <= 2 {
            guard abs(currentPhi - Double(clampedTarget)) > 0.001 else { return nil }
            return Double(clampedTarget)
        }
        let current = mod(Int(currentPhi.rounded()), count)
        guard clampedTarget != current else { return nil }
        var d = mod(clampedTarget - current, count)
        if d > count / 2 { d -= count }
        return currentPhi.rounded() + Double(d)
    }

    static func tintBlend(phi: Double, n: Int) -> (first: Int, second: Int, fraction: Double) {
        let count = max(n, 1)
        let p = count <= 2 ? max(0, min(Double(count - 1), phi)) : phi
        let i0 = Int(floor(p))
        return (mod(i0, count), mod(i0 + 1, count), p - floor(p))
    }

    /// 分段三次插值（每段两端斜率连续），大小和透明度变化没有「拐点」。
    static func smooth(_ tab: [Double], _ a: Double) -> Double {
        let a = min(a, 2.5)
        let lo: Int, hi: Int, f: Double
        if a <= 2 { lo = min(Int(a), 1); hi = lo + 1; f = a - Double(lo) } else { lo = 2; hi = 3; f = (a - 2) / 0.5 }
        let t0 = tab[lo], t1 = tab[hi]
        let m0 = lo > 0 ? (tab[lo + 1] - tab[lo - 1]) / 2 : 0
        let m1 = hi < 3 ? (tab[hi + 1] - tab[hi - 1]) / 2 : (tab[3] - tab[2])
        let f2 = f * f, f3 = f2 * f
        return (2 * f3 - 3 * f2 + 1) * t0 + (f3 - 2 * f2 + f) * m0 + (-2 * f3 + 3 * f2) * t1 + (f3 - f2) * m1
    }

    /// 4 个工具时正对面边界（±2）仍落在可见区间里，两侧对称渐隐到 0，切换时不会从一端跳到另一端。
    static func itemOpacity(distance a: Double, n: Int) -> Double {
        let base = min(1, max(0, smooth(alpha, a)))
        guard n == 4 else { return base }
        let t = min(1, max(0, a - 1))
        let fade = 1 - t * t * (3 - 2 * t)
        return base * fade
    }

    static func point(_ deg: Double, width: Double) -> (x: Double, y: Double) {
        let t = deg * .pi / 180
        return (width / 2 + radius * sin(t), topY + radius - radius * cos(t))
    }
}
