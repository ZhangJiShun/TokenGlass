import AppKit
import SwiftUI

/// Hosting view for non-activating overlay panels so the very first mouse click responds immediately.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Shared multi-screen `.screenSaver`-level borderless overlay factory used by KeyboardLock & WipeScreen.
enum FullscreenCoverWindow {
    static func screenUnderMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) } ?? NSScreen.main
    }

    /// 按钮所在屏：优先原来那块，不在了就用鼠标所在屏，再不行用第一块；矩形是 CGEvent 全局坐标（主屏左上角为原点）。
    struct ScreenGeometry: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
    }

    /// 含可用区域（菜单栏、程序坞占位）的屏幕几何快照，给需要根据工作区变化重新定位的面板用。
    struct ScreenWorkspaceGeometry: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let visibleFrame: CGRect
    }

    static func layout(screens: [ScreenGeometry], preferred: CGDirectDisplayID?, fallback: CGDirectDisplayID?, size: CGSize) -> (id: CGDirectDisplayID, rect: CGRect)? {
        guard let chosen = screens.first(where: { $0.id == preferred })
                ?? screens.first(where: { $0.id == fallback }) ?? screens.first else { return nil }
        let primaryHeight = screens.first?.frame.height ?? 0
        let frame = chosen.frame
        let rect = CGRect(x: frame.midX - size.width / 2, y: primaryHeight - frame.midY - size.height / 2,
                          width: size.width, height: size.height)
        return (chosen.id, rect)
    }

    static func screenID(_ screen: NSScreen?) -> CGDirectDisplayID? {
        screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    static func currentScreens() -> [ScreenGeometry] {
        NSScreen.screens.compactMap { screen -> ScreenGeometry? in
            guard let id = screenID(screen) else { return nil }
            return ScreenGeometry(id: id, frame: screen.frame)
        }
    }

    static func currentScreenWorkspaces() -> [ScreenWorkspaceGeometry] {
        NSScreen.screens.compactMap { screen -> ScreenWorkspaceGeometry? in
            guard let id = screenID(screen) else { return nil }
            return ScreenWorkspaceGeometry(id: id, frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }

    static func screensChanged<T: Equatable>(from previous: [T], to current: [T]) -> Bool {
        previous != current
    }

    /// 仅在屏幕列表、分辨率、排列坐标或主屏顺序真实变化时回调；
    /// macOS XDR 在 EDR headroom 渐变时每一帧都会发 didChangeScreenParametersNotification，不能无条件重建窗口。
    @discardableResult
    static func observeScreenGeometryChanges(
        center: NotificationCenter = .default,
        snapshot: @escaping () -> [ScreenGeometry] = currentScreens,
        onChange: @escaping () -> Void
    ) -> NSObjectProtocol {
        var last = snapshot()
        return center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            let current = snapshot()
            guard screensChanged(from: last, to: current) else { return }
            last = current
            onChange()
        }
    }

    /// 同上，但同时比对 `visibleFrame`（菜单栏高度、程序坞位置/自动隐藏变化也会触发）。
    @discardableResult
    static func observeScreenWorkspaceChanges(
        center: NotificationCenter = .default,
        snapshot: @escaping () -> [ScreenWorkspaceGeometry] = currentScreenWorkspaces,
        onChange: @escaping () -> Void
    ) -> NSObjectProtocol {
        var last = snapshot()
        return center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            let current = snapshot()
            guard screensChanged(from: last, to: current) else { return }
            last = current
            onChange()
        }
    }

    static func currentLayout(preferred: CGDirectDisplayID?, size: CGSize) -> (id: CGDirectDisplayID, rect: CGRect)? {
        return layout(screens: currentScreens(), preferred: preferred, fallback: screenID(screenUnderMouse()), size: size)
    }

    static func show<Content: View>(
        opaque: Bool,
        backgroundColor: NSColor,
        acceptsMouseMovedEvents: Bool = false,
        acceptsFirstMouse: Bool = false,
        @ViewBuilder content: (NSScreen) -> Content
    ) -> [NSWindow] {
        NSScreen.screens.map { screen in
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = opaque
            panel.backgroundColor = backgroundColor
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.acceptsMouseMovedEvents = acceptsMouseMovedEvents
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            let rootView = content(screen)
            panel.contentView = acceptsFirstMouse
                ? FirstMouseHostingView(rootView: rootView)
                : NSHostingView(rootView: rootView)
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            return panel
        }
    }

    static func closeAll(_ windows: inout [NSWindow]) {
        for window in windows {
            window.orderOut(nil)
        }
        windows = []
    }
}
