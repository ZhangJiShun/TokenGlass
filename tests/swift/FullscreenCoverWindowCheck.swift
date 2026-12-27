import AppKit

@main
struct FullscreenCoverWindowCheck {
    static func main() {
        let first = FullscreenCoverWindow.ScreenGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let second = FullscreenCoverWindow.ScreenGeometry(id: 2, frame: CGRect(x: 1000, y: 100, width: 1200, height: 900))
        let size = CGSize(width: 240, height: 48)
        let moved = FullscreenCoverWindow.layout(screens: [first, second], preferred: 2, fallback: 1, size: size)
        precondition(moved?.id == 2 && moved?.rect == CGRect(x: 1480, y: 226, width: 240, height: 48))
        let removed = FullscreenCoverWindow.layout(screens: [first], preferred: 2, fallback: 1, size: size)
        precondition(removed?.id == 1 && removed?.rect == CGRect(x: 380, y: 376, width: 240, height: 48))

        // screensChanged 对比：完全一致返回 false，增删/改分辨率/改坐标/切主屏顺序均返回 true
        precondition(!FullscreenCoverWindow.screensChanged(from: [first, second], to: [first, second]))
        precondition(FullscreenCoverWindow.screensChanged(from: [first], to: [first, second]))
        precondition(FullscreenCoverWindow.screensChanged(from: [first, second], to: [first]))
        let resized = FullscreenCoverWindow.ScreenGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        precondition(FullscreenCoverWindow.screensChanged(from: [first], to: [resized]))
        let shifted = FullscreenCoverWindow.ScreenGeometry(id: 2, frame: CGRect(x: 1100, y: 100, width: 1200, height: 900))
        precondition(FullscreenCoverWindow.screensChanged(from: [first, second], to: [first, shifted]))
        precondition(FullscreenCoverWindow.screensChanged(from: [first, second], to: [second, first]))

        func pumpMainRunLoop() {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        // 几何监听回归：模拟 120Hz EDR_RAMP 空通知风暴，只有真实变化才触发回调，且移除后不再触发
        let geoCenter = NotificationCenter()
        var currentGeo = [first]
        var geoCalls = 0
        let geoToken = FullscreenCoverWindow.observeScreenGeometryChanges(
            center: geoCenter,
            snapshot: { currentGeo },
            onChange: { geoCalls += 1 }
        )
        for _ in 0..<10 {
            geoCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        pumpMainRunLoop()
        precondition(geoCalls == 0, "identical screen geometry must not trigger rebuild on EDR notification storm")

        currentGeo = [first, second]
        geoCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        pumpMainRunLoop()
        precondition(geoCalls == 1, "adding a display must trigger rebuild once")

        for _ in 0..<5 {
            geoCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        pumpMainRunLoop()
        precondition(geoCalls == 1, "unchanged dual-screen geometry must not trigger repeated rebuilds")

        geoCenter.removeObserver(geoToken)
        currentGeo = [first]
        geoCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        pumpMainRunLoop()
        precondition(geoCalls == 1, "removed observer must not fire")

        // 工作区监听回归：仅 visibleFrame 变化（程序坞移动/隐藏）也应触发一次，重复空通知不触发
        let wsCenter = NotificationCenter()
        let wsA = FullscreenCoverWindow.ScreenWorkspaceGeometry(
            id: 1,
            frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
            visibleFrame: CGRect(x: 0, y: 40, width: 1000, height: 735)
        )
        let wsDockHidden = FullscreenCoverWindow.ScreenWorkspaceGeometry(
            id: 1,
            frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
            visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 775)
        )
        var currentWS = [wsA]
        var wsCalls = 0
        let wsToken = FullscreenCoverWindow.observeScreenWorkspaceChanges(
            center: wsCenter,
            snapshot: { currentWS },
            onChange: { wsCalls += 1 }
        )
        for _ in 0..<5 {
            wsCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        pumpMainRunLoop()
        precondition(wsCalls == 0, "identical workspace geometry must not trigger callback")

        currentWS = [wsDockHidden]
        wsCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        pumpMainRunLoop()
        precondition(wsCalls == 1, "visibleFrame change must trigger workspace callback once")

        for _ in 0..<5 {
            wsCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        pumpMainRunLoop()
        precondition(wsCalls == 1, "unchanged workspace after dock change must not re-trigger")
        wsCenter.removeObserver(wsToken)

        print("screen layout checks passed")
    }
}
