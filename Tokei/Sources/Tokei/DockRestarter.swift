import Foundation
import Combine

/// 一键重启 macOS 程序坞（`killall Dock`，系统会自动重新拉起）。
/// 小工具页「程序坞」卡与标题栏「快捷」弹层共用这一份状态与执行入口，避免并发重复执行。
final class DockRestarter: ObservableObject {
    enum Outcome: Equatable {
        case done
        case failed
    }

    static let shared = DockRestarter()

    @Published private(set) var outcome: Outcome?
    @Published private(set) var running = false

    private var attempt = 0
    private var clearWorkItem: DispatchWorkItem?
    private let clearDelay: TimeInterval
    private let execute: () -> Bool
    private let workQueue: DispatchQueue
    private let mainQueue: DispatchQueue

    init(
        clearDelay: TimeInterval = 4,
        workQueue: DispatchQueue = .global(qos: .userInitiated),
        mainQueue: DispatchQueue = .main,
        execute: @escaping () -> Bool = DockRestarter.killDock
    ) {
        self.clearDelay = clearDelay
        self.workQueue = workQueue
        self.mainQueue = mainQueue
        self.execute = execute
    }

    deinit {
        clearWorkItem?.cancel()
    }

    func restart() {
        guard !running else { return }
        running = true
        outcome = nil
        attempt += 1
        let current = attempt
        clearWorkItem?.cancel()
        clearWorkItem = nil

        workQueue.async { [weak self] in
            guard let self else { return }
            let ok = self.execute()
            self.mainQueue.async { [weak self] in
                guard let self else { return }
                self.running = false
                self.outcome = ok ? .done : .failed
                // 几秒后提示自己收起；期间又点了一次就让新的那次说了算。
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.attempt == current else { return }
                    self.outcome = nil
                }
                self.clearWorkItem = item
                self.mainQueue.asyncAfter(deadline: .now() + self.clearDelay, execute: item)
            }
        }
    }

    private static func killDock() -> Bool {
        SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/killall"),
            arguments: ["Dock"],
            timeout: 10,
            discardOutput: true
        ).succeeded
    }
}
