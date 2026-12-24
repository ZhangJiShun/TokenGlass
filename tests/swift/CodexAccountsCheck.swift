import Foundation

struct CodexResetCardSet: Codable, Equatable {
    var cardCount: Int
    var expiryTimes: [Int]
    var updatedEpoch: Int?
}

private func expect(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

@main
enum CodexAccountsCheck {
    static func main() throws {
        let acctA = "11111111-1111-1111-1111-111111111111"
        let acctB = "22222222-2222-2222-2222-222222222222"

        var registry = CodexAccountRegistry()
        expect(CodexAccounts.payload(from: registry) == nil, "empty registry emits nil")

        // Single account emits nil
        _ = CodexAccounts.applyObservation(
            accountId: acctA,
            dict: [
                "email": "a@example.com",
                "plan": "plus",
                "p5": 10.0,
                "r5": 1_700_010_000,
                "pw": 70.0,
                "rw": 1_700_100_000,
                "q_updated": 1_700_000_000,
                "subscription_until": 1_705_000_000,
            ],
            isActive: true,
            now: 1_700_000_000,
            in: &registry
        )
        expect(CodexAccounts.payload(from: registry) == nil, "single account emits nil")
        expect(registry.activeAccountId == acctA, "active account recorded")

        // Add second vaulted account
        _ = CodexAccounts.applyObservation(
            accountId: acctB,
            dict: [
                "email": "b@example.com",
                "plan": "pro",
                "p5": 0.0,
                "pw": 16.0,
                "q_updated": 1_700_000_010,
                "subscription_until": 1_706_000_000,
                "reset_cards": ["count": 2, "expires": [1_709_000_000, 1_710_000_000]],
            ],
            isActive: false,
            now: 1_700_000_010,
            in: &registry
        )
        let rows = CodexAccounts.payload(from: registry)!
        expect(rows.count == 2, "two accounts emitted")
        expect(rows[0]["number"] as? Int == 1 && rows[0]["live"] as? Bool == true, "account 1 is live")
        expect(rows[1]["number"] as? Int == 2 && rows[1]["live"] as? Bool == false, "account 2 is signed out")
        expect(rows[1]["email"] as? String == "b@example.com", "account 2 email preserved")
        expect((rows[1]["reset_cards"] as? [String: Any])?["count"] as? Int == 2, "account 2 reset cards preserved")

        // Swap numbers
        expect(CodexAccounts.swapNumbers(acctA, acctB, in: &registry), "swap succeeds")
        let swapped = CodexAccounts.payload(from: registry)!
        expect(swapped[0]["account_id"] as? String == acctB && swapped[0]["number"] as? Int == 1, "B is now 1")
        expect(swapped[1]["account_id"] as? String == acctA && swapped[1]["number"] as? Int == 2, "A is now 2")

        // Timeline tracks switches
        expect(CodexAccounts.recordActiveSwitch(accountId: acctB, at: 1_700_000_500, in: &registry), "switch recorded")
        expect(registry.timeline.count == 2, "timeline has 2 entries")
        expect(registry.activeAccountId == acctB, "active switched to B")

        // Attach via temp storage & confirm zero secret strings stored
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("codex-accts-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try AtomicFileStore.writePrivateJSON(registry, to: tmpFile, outputFormatting: [.sortedKeys], syncDirectory: false)
        let savedText = try String(contentsOf: tmpFile, encoding: .utf8)
        expect(!savedText.contains("access_token") && !savedText.contains("refresh_token") && !savedText.contains("id_token"), "no tokens persisted")

        // Remove account compacts numbering back to 1
        expect(CodexAccounts.removeAccount(acctA, in: &registry), "remove A succeeds")
        expect(registry.accounts.count == 1 && registry.accounts[acctB]?.number == 1, "remaining account renumbered to 1")
        expect(CodexAccounts.payload(from: registry) == nil, "back to single account emits nil")

        // Offline/empty observation must not clear loginExpired
        var reg2 = CodexAccountRegistry()
        _ = CodexAccounts.applyObservation(
            accountId: acctA,
            dict: ["auth_expired": true],
            isActive: true,
            now: 1_800_000_000,
            in: &reg2
        )
        expect(reg2.accounts[acctA]?.loginExpired == true, "auth_expired persisted")
        _ = CodexAccounts.applyObservation(
            accountId: acctA,
            dict: [:],
            isActive: true,
            now: 1_800_000_010,
            in: &reg2
        )
        expect(reg2.accounts[acctA]?.loginExpired == true, "empty observation must not clear loginExpired")
        _ = CodexAccounts.applyObservation(
            accountId: acctA,
            dict: ["p5": 12.0, "q_updated": 1_800_000_020],
            isActive: true,
            now: 1_800_000_020,
            in: &reg2
        )
        expect(reg2.accounts[acctA]?.loginExpired == false, "fresh quota observation clears loginExpired")

        print("codex accounts checks passed")
    }
}
