/// 账号页：打开面板时正在使用的工具按最近活动靠前（开着期间锁定不重排），其余卡片沿用原顺序；用户可隐藏某些卡片（「调整」）。
enum AccountCardOrdering {
    /// 账号页可能出现的全部工具卡，也是「调整」里开关列表的顺序。
    static let allTools = ["claude", "codex", "antigravity", "grok-bot", "grok"]

    static func ordered(_ ids: [String], active: [String]) -> [String] {
        let available = Set(ids)
        var seen = Set<String>()
        let recent = active.filter { available.contains($0) && seen.insert($0).inserted }
        return recent + ids.filter { !seen.contains($0) }
    }

    /// 去掉用户隐藏的卡片；`revealed` 是从提醒跳过来、这次临时显示的那张（即使被隐藏也放行）。
    static func visible(_ ids: [String], hidden: Set<String>, revealed: String?) -> [String] {
        ids.filter { !hidden.contains($0) || $0 == revealed }
    }

    /// 隐藏名单存成逗号分隔的字符串（存「隐藏的」而不是「显示的」：以后新增的工具卡默认显示）。未知 id 忽略。
    static func decodeHidden(_ raw: String) -> Set<String> {
        Set(raw.split(separator: ",").map(String.init).filter { allTools.contains($0) })
    }

    /// 按 `allTools` 的顺序写回，同一份名单写出来的字符串永远一样。
    static func encodeHidden(_ hidden: Set<String>) -> String {
        allTools.filter { hidden.contains($0) }.joined(separator: ",")
    }
}
