import Foundation

/// GitHub 仓库 Star 数刷新节拍、接口解析与安装后引导出现时机的纯领域策略（零 UI 依赖）。
public enum RepoStarPolicy {
    /// 安装满 3 天才考虑轻推一次。
    public static let minInstallAge: TimeInterval = 3 * 24 * 3600
    /// 打开面板满 5 次，确保用户已实际用上产品。
    public static let minPanelOpens: Int = 5
    /// 点「稍后再说」后延后 14 天。
    public static let snoozeInterval: TimeInterval = 14 * 24 * 3600
    /// 最多延后 1 次；再延后就直接收起不再打扰。
    public static let maxSnoozes: Int = 1
    /// Star 数缓存有效期（与自动更新检查同节拍：1 小时）。
    public static let refreshInterval: TimeInterval = 3600

    public struct PromptState: Equatable, Sendable {
        public var firstSeenAt: Double
        public var panelOpenCount: Int
        public var completed: Bool
        public var snoozeCount: Int
        public var snoozedUntil: Double

        public init(
            firstSeenAt: Double = 0,
            panelOpenCount: Int = 0,
            completed: Bool = false,
            snoozeCount: Int = 0,
            snoozedUntil: Double = 0
        ) {
            self.firstSeenAt = firstSeenAt
            self.panelOpenCount = panelOpenCount
            self.completed = completed
            self.snoozeCount = snoozeCount
            self.snoozedUntil = snoozedUntil
        }
    }

    public static func recordFirstSeen(state: PromptState, now: Date) -> PromptState {
        var next = state
        if next.firstSeenAt <= 0 {
            next.firstSeenAt = now.timeIntervalSince1970
        }
        return next
    }

    public static func recordPanelOpen(state: PromptState, now: Date) -> PromptState {
        var next = recordFirstSeen(state: state, now: now)
        next.panelOpenCount += 1
        return next
    }

    public static func shouldShowPrompt(state: PromptState, now: Date) -> Bool {
        guard !state.completed, state.firstSeenAt > 0 else { return false }
        let timestamp = now.timeIntervalSince1970
        guard timestamp - state.firstSeenAt >= minInstallAge else { return false }
        guard state.panelOpenCount >= minPanelOpens else { return false }
        guard state.snoozeCount <= maxSnoozes else { return false }
        if state.snoozedUntil > 0 && timestamp < state.snoozedUntil { return false }
        return true
    }

    public static func markCompleted(state: PromptState) -> PromptState {
        var next = state
        next.completed = true
        return next
    }

    public static func markSnoozed(state: PromptState, now: Date) -> PromptState {
        var next = state
        if next.snoozeCount >= maxSnoozes {
            next.completed = true
            next.snoozedUntil = 0
        } else {
            next.snoozeCount += 1
            next.snoozedUntil = now.timeIntervalSince1970 + snoozeInterval
        }
        return next
    }

    public static func shouldRefreshStars(
        enabled: Bool,
        lastFetchedAt: Double,
        now: Date,
        force: Bool = false
    ) -> Bool {
        guard enabled else { return false }
        if force || lastFetchedAt <= 0 { return true }
        return now.timeIntervalSince1970 - lastFetchedAt >= refreshInterval
    }

    /// 构造 `https://api.github.com/repos/<owner>/<name>`，严格校验两段仓库名避免路径注入。
    public static func repoMetadataAPI(repo: String) -> URL? {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        let isAllowedByte: (UInt8) -> Bool = { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                || byte == 0x5F || byte == 0x2E || byte == 0x2D
        }
        guard parts.count == 2, parts.allSatisfy({ seg in
            !seg.isEmpty && seg != "." && seg != ".." && seg.utf8.allSatisfy(isAllowedByte)
        }) else { return nil }
        return URL(string: "https://api.github.com/repos/\(repo)")
    }

    /// 解析 GitHub 仓库详情接口中的 `stargazers_count`；拒绝布尔值、负数和非整数。
    public static func parseStarCount(from data: Data) -> Int? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let number = object["stargazers_count"] as? NSNumber else {
            return nil
        }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, value.rounded() == value,
              value <= Double(Int.max) else {
            return nil
        }
        return Int(value)
    }

    /// 固定使用英文逗号千分位格式化（不受系统地区设置影响）。
    public static func formatStarCount(_ count: Int) -> String {
        guard count >= 0 else { return "0" }
        let digits = Array(String(count))
        var out = ""
        out.reserveCapacity(digits.count + digits.count / 3)
        for (index, ch) in digits.enumerated() {
            if index > 0 && (digits.count - index) % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return out
    }
}
