import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message: message) }
}

private func waitUntil(timeout: TimeInterval = 2.0, on queue: DispatchQueue, _ predicate: @escaping () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        var matched = false
        queue.sync { matched = predicate() }
        if matched { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    var matched = false
    queue.sync { matched = predicate() }
    return matched
}

@main
struct DockRestarterCheck {
    static func main() throws {
        let mainQ = DispatchQueue(label: "tokei.dock.check.main")
        let workQ = DispatchQueue(label: "tokei.dock.check.work")

        // 1. 执行中防重入 + 成功后定时清零
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var calls = 0
        let okRestarter = DockRestarter(
            clearDelay: 0.12,
            workQueue: workQ,
            mainQueue: mainQ,
            execute: {
                calls += 1
                started.signal()
                _ = release.wait(timeout: .now() + 2)
                return true
            }
        )
        mainQ.sync {
            okRestarter.restart()
            // 执行中重复点击必须被忽略
            okRestarter.restart()
        }
        try expect(started.wait(timeout: .now() + 2) == .success, "首次 restart 应启动后台执行")
        try expect(mainQ.sync { okRestarter.running && okRestarter.outcome == nil }, "执行中 running 应为 true 且 outcome 为 nil")
        mainQ.sync { okRestarter.restart() }
        release.signal()
        try expect(waitUntil(on: mainQ) { !okRestarter.running && okRestarter.outcome == .done }, "成功后应进入 .done")
        try expect(calls == 1, "并发重复点击只能执行 1 次，实际 \(calls)")
        try expect(waitUntil(on: mainQ) { okRestarter.outcome == nil }, "成功后应在 clearDelay 后自动清回 nil")

        // 2. 失败分支应进入 .failed 并自动清零
        let failRestarter = DockRestarter(
            clearDelay: 0.10,
            workQueue: workQ,
            mainQueue: mainQ,
            execute: { false }
        )
        mainQ.sync { failRestarter.restart() }
        try expect(waitUntil(on: mainQ) { !failRestarter.running && failRestarter.outcome == .failed }, "失败后应进入 .failed")
        try expect(waitUntil(on: mainQ) { failRestarter.outcome == nil }, "失败提示应在 clearDelay 后自动清回 nil")

        // 3. 连续触发：新一轮重启的定时器覆盖旧定时器，旧定时器不能误清掉新结果
        var nextResults = [true, false]
        let chainRestarter = DockRestarter(
            clearDelay: 0.25,
            workQueue: workQ,
            mainQueue: mainQ,
            execute: { nextResults.removeFirst() }
        )
        mainQ.sync { chainRestarter.restart() }
        try expect(waitUntil(on: mainQ) { !chainRestarter.running && chainRestarter.outcome == .done }, "第一次应成功")
        Thread.sleep(forTimeInterval: 0.14)
        var clearedOnStart = false
        mainQ.sync {
            chainRestarter.restart()
            clearedOnStart = chainRestarter.running && chainRestarter.outcome == nil
        }
        try expect(clearedOnStart, "新一轮启动时应先清掉上一次残留的 outcome")
        try expect(waitUntil(on: mainQ) { !chainRestarter.running && chainRestarter.outcome == .failed }, "第二次应进入 .failed")
        // 此时已超过第一次的 0.25s，但尚未到第二次的 0.25s，结果仍须保留
        Thread.sleep(forTimeInterval: 0.14)
        try expect(mainQ.sync { chainRestarter.outcome == .failed }, "旧定时器不应误清掉新一轮的结果")
        try expect(waitUntil(on: mainQ) { chainRestarter.outcome == nil }, "第二次的定时器到期后应清回 nil")

        print("dock restarter checks passed")
    }
}
