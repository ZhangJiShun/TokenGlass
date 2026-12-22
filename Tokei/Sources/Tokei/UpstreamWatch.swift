import Foundation

/// 上游动态周报的摘要：`scripts/upstream_watch.py` 每周一写到 `~/.tokei/upstream-watch/`
/// （`latest.md`、`reports/*.md`、`state.json`）。只读本机文件，不联网；没有报告时为 nil，设置里就不显示这一块
/// ——所以只有 Jason 自己的电脑上有，朋友的 App 不会出现。
struct UpstreamWatchReport: Equatable {
    struct FollowItem: Equatable, Identifiable {
        let index: Int
        let title: String
        let effort: String?
        var id: Int { index }

        var displayLine: String {
            if let effort, !effort.isEmpty { return L("%@（%@）", title, effort) }
            return title
        }
    }

    let dir: URL
    /// 最新报告的日期（yyyy-MM-dd，取自报告标题）。
    let reportDate: String
    /// 标题括号里的版本 / 提交概要（如「v1.0.60 → v1.0.63，78 个提交」）。
    let subtitle: String?
    /// 报告开头的「**一句话**：…」摘要（没有待跟进标题时兜底）。
    let summary: String?
    /// 报告里建议「跟」的条数。
    let followCount: Int
    /// 报告里建议「跟」的明细要点（标题 + 工作量），每次读报告实时解析。
    let followItems: [FollowItem]
    /// 最近一次检查的日期；比报告日期晚，说明之后查过、上游没有新提交。
    let checkedDate: String?
    let reportCount: Int

    var latestURL: URL { dir.appendingPathComponent("latest.md") }
    var checkedLater: Bool { (checkedDate ?? "") > reportDate }
    /// 用于记录已读状态：换新报告或同日报告内容更新时都会自动恢复未读。
    var readKey: String {
        let titles = followItems.map(\.title).joined(separator: "|")
        return "\(reportDate)|\(followCount)|\(titles)"
    }
    /// 折叠态下的一行要点预览。
    var previewText: String? {
        if !followItems.isEmpty {
            let head = followItems.prefix(3).map(\.title).joined(separator: "、")
            return followItems.count > 3 ? L("含 %@ 等", head) : L("含 %@", head)
        }
        return summary
    }

    static func load(dir: URL = TokeiPaths.upstreamWatchDir()) -> UpstreamWatchReport? {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("latest.md"), encoding: .utf8) else {
            return nil
        }
        let lines = text.components(separatedBy: "\n")
        let titleLine = lines.first ?? ""
        let date = titleLine.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression)
            .map { String(titleLine[$0]) } ?? ""
        let subtitle = parseSubtitle(titleLine)
        let summary = parseSummary(lines)
        let items = parseFollowItems(lines)
        // 报告格式见定时任务：每条写「建议：跟 / 不跟 / 无需处理」，只数「跟」。
        let lineCount = lines.filter { $0.range(of: #"建议：跟(?:[（( ，,。]|$)"#, options: .regularExpression) != nil }.count
        let follow = max(items.count, lineCount)
        var checked: String?
        if let data = try? Data(contentsOf: dir.appendingPathComponent("state.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            checked = object["checked_at"] as? String
        }
        let reports = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("reports").path)) ?? []
        return UpstreamWatchReport(dir: dir, reportDate: date, subtitle: subtitle, summary: summary,
                                   followCount: follow, followItems: items, checkedDate: checked,
                                   reportCount: max(1, reports.filter { $0.hasSuffix(".md") }.count))
    }

    /// 提取标题括号里的说明，并去掉与「上游动态」重复的前导「上游 」。
    private static func parseSubtitle(_ titleLine: String) -> String? {
        guard let range = titleLine.range(of: #"[（(]([^）)]+)[）)]\s*$"#, options: .regularExpression) else {
            return nil
        }
        var raw = String(titleLine[range])
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "（）()"))
            .trimmingCharacters(in: .whitespaces)
        if raw.hasPrefix("上游 ") { raw = String(raw.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
        return raw.isEmpty ? nil : raw
    }

    private static func parseSummary(_ lines: [String]) -> String? {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let range = trimmed.range(of: #"^\*\*一句话\*\*[：:]\s*"#, options: .regularExpression) {
                let value = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// 解析清单里所有「建议：跟」的编号条目，跳过「不用管的 / 建议」等汇总段落避免重复。
    private static func parseFollowItems(_ lines: [String]) -> [FollowItem] {
        var active = true
        var sawListHeading = false
        var currentTitle: String?
        var currentLines: [String] = []
        var result: [FollowItem] = []

        func flush() {
            guard let title = currentTitle else { return }
            let joined = currentLines.joined(separator: "\n")
            let isFollow = currentLines.contains {
                $0.range(of: #"建议：跟(?:[（( ，,。]|$)"#, options: .regularExpression) != nil
            }
            if isFollow {
                var effort: String?
                if let r = joined.range(of: #"工作量：([^\s）)]+)"#, options: .regularExpression) {
                    effort = String(joined[r]).replacingOccurrences(of: "工作量：", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                result.append(FollowItem(index: result.count + 1, title: title, effort: effort))
            }
            currentTitle = nil
            currentLines = []
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") {
                flush()
                if trimmed == "## 清单" {
                    sawListHeading = true
                    active = true
                } else if sawListHeading {
                    active = false
                } else {
                    // 没写「## 清单」的精简样例：遇到「不用管的 / 建议」同样停止。
                    active = !(trimmed.contains("不用管") || trimmed.contains("建议"))
                }
                continue
            }
            guard active else { continue }
            if let headerRange = trimmed.range(of: #"^\d+\.\s+\*\*(.+?)\*\*"#, options: .regularExpression) {
                flush()
                let match = String(trimmed[headerRange])
                if let open = match.range(of: "**"),
                   let close = match.range(of: "**", range: open.upperBound..<match.endIndex) {
                    let title = String(match[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
                    if !title.isEmpty { currentTitle = title }
                }
                continue
            }
            if currentTitle != nil {
                currentLines.append(trimmed)
            }
        }
        flush()
        return result
    }

    /// 状态标签的文字和是否醒目（有待跟进时用橙色）。
    var status: (text: String, highlighted: Bool) {
        if followCount > 0 { return (L("%@ 条待跟进", followCount), true) }
        return (checkedLater ? L("无新提交") : L("无需跟进"), false)
    }

    /// 2026-12-15 → 12月15日
    static func shortDate(_ iso: String) -> String {
        let parts = iso.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) else { return iso }
        return L("%@月%@日", month, day)
    }
}
