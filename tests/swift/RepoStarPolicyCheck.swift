import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct RepoStarPolicyCheck {
    static func main() {
        let day: TimeInterval = 24 * 3600
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. 首次记录只写一次，不覆盖已有安装时间
        let empty = RepoStarPolicy.PromptState()
        let first = RepoStarPolicy.recordFirstSeen(state: empty, now: t0)
        expect(first.firstSeenAt == t0.timeIntervalSince1970, "应记录首次启动时间")
        let again = RepoStarPolicy.recordFirstSeen(state: first, now: t0.addingTimeInterval(5 * day))
        expect(again.firstSeenAt == first.firstSeenAt, "再次调用不应覆盖首次时间")

        // 2. 未满 3 天或打开不足 5 次不触发；满 3 天且 >= 5 次触发
        var state = first
        for _ in 0..<4 {
            state = RepoStarPolicy.recordPanelOpen(state: state, now: t0.addingTimeInterval(day))
        }
        expect(!RepoStarPolicy.shouldShowPrompt(state: state, now: t0.addingTimeInterval(4 * day)), "打开不足 5 次不应显示")
        state = RepoStarPolicy.recordPanelOpen(state: state, now: t0.addingTimeInterval(2 * day))
        expect(!RepoStarPolicy.shouldShowPrompt(state: state, now: t0.addingTimeInterval(2 * day + 3600)), "未满 3 天不应显示")
        expect(RepoStarPolicy.shouldShowPrompt(state: state, now: t0.addingTimeInterval(3 * day)), "满 3 天且满 5 次应显示")

        // 3. 稍后再说：延后 14 天，最多延后 1 次，第二次直接完成不再打扰
        let after3Days = t0.addingTimeInterval(3 * day)
        let snoozed1 = RepoStarPolicy.markSnoozed(state: state, now: after3Days)
        expect(snoozed1.snoozeCount == 1 && !snoozed1.completed, "第一次延后应计数为 1 且未完成")
        expect(!RepoStarPolicy.shouldShowPrompt(state: snoozed1, now: after3Days.addingTimeInterval(13 * day)), "延后未满 14 天不应显示")
        expect(RepoStarPolicy.shouldShowPrompt(state: snoozed1, now: after3Days.addingTimeInterval(14 * day)), "延后满 14 天应再次显示")
        let snoozed2 = RepoStarPolicy.markSnoozed(state: snoozed1, now: after3Days.addingTimeInterval(14 * day))
        expect(snoozed2.completed, "第二次延后应直接标记完成")
        expect(!RepoStarPolicy.shouldShowPrompt(state: snoozed2, now: after3Days.addingTimeInterval(100 * day)), "完成后永久不再显示")

        // 4. 点去点亮或关闭：永久不再显示
        let done = RepoStarPolicy.markCompleted(state: state)
        expect(!RepoStarPolicy.shouldShowPrompt(state: done, now: after3Days.addingTimeInterval(30 * day)), "completed 后不再显示")

        // 5. 刷新节拍
        expect(!RepoStarPolicy.shouldRefreshStars(enabled: false, lastFetchedAt: 0, now: t0, force: true), "开关关闭时永不刷新")
        expect(RepoStarPolicy.shouldRefreshStars(enabled: true, lastFetchedAt: 0, now: t0), "无缓存时应刷新")
        expect(!RepoStarPolicy.shouldRefreshStars(enabled: true, lastFetchedAt: t0.timeIntervalSince1970, now: t0.addingTimeInterval(3599)), "未满 1 小时不刷新")
        expect(RepoStarPolicy.shouldRefreshStars(enabled: true, lastFetchedAt: t0.timeIntervalSince1970, now: t0.addingTimeInterval(3600)), "满 1 小时应刷新")
        expect(RepoStarPolicy.shouldRefreshStars(enabled: true, lastFetchedAt: t0.timeIntervalSince1970, now: t0.addingTimeInterval(10), force: true), "force=true 应刷新")

        // 6. 仓库 API 地址校验
        expect(RepoStarPolicy.repoMetadataAPI(repo: "ZhangJiShun/TokenGlass")?.absoluteString == "https://api.github.com/repos/ZhangJiShun/TokenGlass", "合法仓库应构造正确 API")
        expect(RepoStarPolicy.repoMetadataAPI(repo: "../evil/repo") == nil, "拒绝 .. 路径")
        expect(RepoStarPolicy.repoMetadataAPI(repo: "a/b/c") == nil, "拒绝多余斜杠")
        expect(RepoStarPolicy.repoMetadataAPI(repo: "") == nil, "拒绝空串")

        // 7. JSON 解析
        expect(RepoStarPolicy.parseStarCount(from: Data("{\"stargazers_count\": 128}".utf8)) == 128, "解析正整数")
        expect(RepoStarPolicy.parseStarCount(from: Data("{\"stargazers_count\": 0}".utf8)) == 0, "解析 0")
        expect(RepoStarPolicy.parseStarCount(from: Data("{\"stargazers_count\": true}".utf8)) == nil, "拒绝布尔值")
        expect(RepoStarPolicy.parseStarCount(from: Data("{\"stargazers_count\": -5}".utf8)) == nil, "拒绝负数")
        expect(RepoStarPolicy.parseStarCount(from: Data("{\"stargazers_count\": 1.5}".utf8)) == nil, "拒绝小数")
        expect(RepoStarPolicy.parseStarCount(from: Data("not-json".utf8)) == nil, "拒绝非法 JSON")

        // 8. 格式化
        expect(RepoStarPolicy.formatStarCount(0) == "0", "格式化 0")
        expect(RepoStarPolicy.formatStarCount(68) == "68", "格式化 68")
        expect(RepoStarPolicy.formatStarCount(128) == "128", "格式化 128")
        expect(RepoStarPolicy.formatStarCount(1286) == "1,286", "格式化 1286")
        expect(RepoStarPolicy.formatStarCount(12345) == "12,345", "格式化 12345")

        print("repo star policy checks passed")
    }
}
