@main
struct AccountCardOrderingCheck {
    static func main() {
        let defaultOrder = ["claude", "codex", "antigravity", "grok-bot", "grok"]
        func check(_ active: [String], _ expected: [String]) {
            precondition(AccountCardOrdering.ordered(defaultOrder, active: active) == expected)
        }
        check([], defaultOrder)
        check(["codex"], ["codex", "claude", "antigravity", "grok-bot", "grok"])
        check(["grok", "codex"], ["grok", "codex", "claude", "antigravity", "grok-bot"])
        check(["codex", "grok"], ["codex", "grok", "claude", "antigravity", "grok-bot"])
        check(["unknown"], defaultOrder)
        check(["unknown", "codex", "codex"], ["codex", "claude", "antigravity", "grok-bot", "grok"])
        precondition(AccountCardOrdering.ordered(["claude", "codex"], active: ["codex"]) == ["codex", "claude"])

        // 开关列表覆盖账号页所有卡片，顺序固定。
        precondition(AccountCardOrdering.allTools == defaultOrder)

        // 隐藏：过滤掉隐藏的，保持传进来的顺序。
        let ordered = ["codex", "claude", "grok"]
        precondition(AccountCardOrdering.visible(ordered, hidden: [], revealed: nil) == ordered)
        precondition(AccountCardOrdering.visible(ordered, hidden: ["grok"], revealed: nil) == ["codex", "claude"])
        precondition(AccountCardOrdering.visible(ordered, hidden: Set(ordered), revealed: nil).isEmpty)
        // 从提醒跳过来：被隐藏的那张临时放行，其余隐藏的照旧。
        precondition(AccountCardOrdering.visible(ordered, hidden: ["codex", "grok"], revealed: "codex") == ["codex", "claude"])
        // 临时显示的卡如果没数据（不在列表里），不会凭空出现。
        precondition(AccountCardOrdering.visible(ordered, hidden: ["grok-bot"], revealed: "grok-bot") == ordered)

        // 存取：未知 id 和空段忽略，写回按固定顺序，往返不变。
        precondition(AccountCardOrdering.decodeHidden("") == [])
        precondition(AccountCardOrdering.decodeHidden("grok,,unknown,codex") == ["grok", "codex"])
        precondition(AccountCardOrdering.encodeHidden(["grok", "claude"]) == "claude,grok")
        precondition(AccountCardOrdering.encodeHidden(["unknown"]) == "")
        let all = Set(defaultOrder)
        precondition(AccountCardOrdering.decodeHidden(AccountCardOrdering.encodeHidden(all)) == all)
        print("account card ordering checks passed")
    }
}
