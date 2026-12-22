import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

@main struct UpstreamWatchCheck {
    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tokei-upstream-watch-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir.appendingPathComponent("reports"), withIntermediateDirectories: true)

        // 没有报告：整块不显示（朋友的 App 就是这样）
        expect(UpstreamWatchReport.load(dir: dir) == nil, "no latest.md must hide the section")

        let report = """
        # 上游动态 2026-12-22（上游 v1.0.60 → v1.0.62，9 个提交）

        **一句话**：示例摘要

        ## 清单
        1. **A**
           建议：跟（我们还没有）  工作量：中
        2. **B**
           建议：跟 (小)
        3. **C**
           建议：不跟（保持我们的口径）
        4. **D**
           建议：无需处理。

        ## 建议
        1. **A**（中，重复段落不应算进清单）
        """
        try report.write(to: dir.appendingPathComponent("latest.md"), atomically: true, encoding: .utf8)
        try "".write(to: dir.appendingPathComponent("reports/2026-12-15.md"), atomically: true, encoding: .utf8)
        try "".write(to: dir.appendingPathComponent("reports/2026-12-22.md"), atomically: true, encoding: .utf8)

        guard let r = UpstreamWatchReport.load(dir: dir) else { expect(false, "report should load"); return }
        expect(r.reportDate == "2026-12-22", "date comes from the title: \(r.reportDate)")
        expect(r.subtitle == "v1.0.60 → v1.0.62，9 个提交", "subtitle strips duplicate prefix: \(String(describing: r.subtitle))")
        expect(r.summary == "示例摘要", "summary line parsed: \(String(describing: r.summary))")
        expect(r.followCount == 2, "only 「建议：跟」 counts, not 不跟 / 无需处理: \(r.followCount)")
        expect(r.followItems.count == 2, "followItems count: \(r.followItems.count)")
        expect(r.followItems[0].title == "A" && r.followItems[0].effort == "中", "first item parsed: \(r.followItems[0])")
        expect(r.followItems[0].displayLine == "A（中）", "display line includes effort")
        expect(r.followItems[1].title == "B" && r.followItems[1].effort == nil, "second item parsed: \(r.followItems[1])")
        expect(r.previewText == "含 A、B", "previewText joins titles: \(String(describing: r.previewText))")
        expect(r.reportCount == 2, "report count: \(r.reportCount)")
        expect(r.status.text == "2 条待跟进" && r.status.highlighted, "follow-up status: \(r.status)")
        expect(UpstreamWatchReport.shortDate("2026-12-05") == "12月5日", "short date")

        // 超过 3 条时预览文本加「等」，且改动标题会变更 readKey。
        let fourItems = """
        # 上游动态 2026-12-29（上游 v1.0.62 → v1.0.65，12 个提交）
        **一句话**：四条更新
        ## 清单
        1. **一**
           建议：跟（原因）  工作量：小
        2. **二**
           建议：跟（原因）  工作量：小
        3. **三**
           建议：跟（原因）  工作量：中
        4. **四**
           建议：跟（原因）  工作量：大
        """
        try fourItems.write(to: dir.appendingPathComponent("latest.md"), atomically: true, encoding: .utf8)
        let r4 = UpstreamWatchReport.load(dir: dir)
        expect(r4?.followCount == 4 && r4?.followItems.count == 4, "four follow items")
        expect(r4?.previewText == "含 一、二、三 等", "preview truncates after 3 items: \(String(describing: r4?.previewText))")
        expect(r4?.readKey != r.readKey, "new report yields a new readKey")
        let sameDateUpdated = fourItems.replacingOccurrences(of: "**四**", with: "**四改**")
        try sameDateUpdated.write(to: dir.appendingPathComponent("latest.md"), atomically: true, encoding: .utf8)
        expect(UpstreamWatchReport.load(dir: dir)?.readKey != r4?.readKey, "edited follow item yields a new readKey")

        // 报告之后又查过、上游没动
        try "# 上游动态 2026-12-15（起点）\n**一句话**：无\n".write(to: dir.appendingPathComponent("latest.md"),
                                                               atomically: true, encoding: .utf8)
        try #"{"last_seen":"x","reported_at":"2026-12-15","checked_at":"2026-12-22"}"#
            .write(to: dir.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
        let quiet = UpstreamWatchReport.load(dir: dir)
        expect(quiet?.checkedLater == true && quiet?.status.text == "无新提交" && quiet?.status.highlighted == false,
               "checked after the report → 无新提交")
        expect(quiet?.followItems.isEmpty == true, "no follow items when quiet")

        // 报告当天查的：不算「又查过」
        try #"{"checked_at":"2026-12-15"}"#.write(to: dir.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
        expect(UpstreamWatchReport.load(dir: dir)?.status.text == "无需跟进", "same-day check → 无需跟进")

        // 坏的 state.json 不影响显示
        try "not json".write(to: dir.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
        expect(UpstreamWatchReport.load(dir: dir)?.checkedDate == nil, "corrupt state.json is ignored")

        print("Upstream watch checks passed")
    }
}
