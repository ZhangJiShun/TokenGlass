import SwiftUI

/// 「账号」页：按工具聚合，一个工具一张卡（Codex / Claude / Grok / Grok Bot）；会话同步放在 Claude 卡里所选账号下面。
/// 标题行的「调整」可以选显示哪些卡片（2026-12-27 效果图「账号页自定义卡片」）：只管显示 / 隐藏，顺序仍按在用自动排。
struct AccountsPageView: View {
    let store: Store
    /// 观察面板闸门而不是 Store：面板收起时不随后台刷新重算（见 StoreGate）。
    @ObservedObject private var gate: StoreGate
    /// 跳到设置「AI 工具」里某一行（参数是那一行的 key，如 "ai-grok"）。
    var onOpenSettings: (String) -> Void

    init(store: Store, onOpenSettings: @escaping (String) -> Void = { _ in }) {
        self.store = store
        self._gate = ObservedObject(wrappedValue: store.gate)
        self.onOpenSettings = onOpenSettings
        self._editing = State(initialValue: AccountsShot.editing)
    }
    @ObservedObject private var sync = AccountSync.shared
    @ObservedObject private var codexSync = CodexAccountSync.shared
    @AppStorage("grokLiveQuotaEnabled") private var grokLiveQuotaEnabled = false
    @AppStorage("grokBotQuotaEnabled") private var grokBotQuotaEnabled = false
    @AppStorage(AppPreferences.accountCardsHidden.name) private var hiddenRaw = AppPreferences.accountCardsHidden.defaultValue
    /// 复制页面成图时为 true：「调整」、页底提示、临时显示提示条都不进图。
    @Environment(\.maskPersonalInfo) private var capturing
    /// 「调整」面板是否展开。
    @State private var editing: Bool
    /// 这一页上次报告的是不是正在显示：只在「显示 → 切走」那一下把临时显示的卡藏回去。
    @State private var pageWasActive = false
    /// 拨了开关、还没写入的隐藏名单（见 `setShown`）；开关显示以它为准，卡片仍按已写入的。
    @State private var draftHidden: Set<String>?
    @State private var draftToken = 0

    private var hidden: Set<String> { AccountsShot.hidden ?? AccountCardOrdering.decodeHidden(hiddenRaw) }

    var body: some View {
        let usage = store.usage
        let available: [String] = usage.map { usage in
            [
                "claude",
                CodexAccountCard.hasContent(usage.codexStat) ? "codex" : nil,
                AntigravityAccountCard.isVisible(usage.antigravityStat) ? "antigravity" : nil,
                GrokBotAccountCard.isVisible(usage.grokBotStat.quotaSnapshot, queryEnabled: grokBotQuotaEnabled) ? "grok-bot" : nil,
                GrokAccountCard.isVisible(usage.grokStat, liveEnabled: grokLiveQuotaEnabled) ? "grok" : nil,
            ].compactMap { $0 }
        } ?? []
        let revealed = store.accountCardRevealed ?? AccountsShot.revealed
        let ordered = AccountCardOrdering.ordered(available, active: store.accountCardActiveTools)
        let shown = AccountCardOrdering.visible(ordered, hidden: hidden, revealed: revealed)
        let hiddenCount = available.count - AccountCardOrdering.visible(available, hidden: hidden, revealed: nil).count
        VStack(alignment: .leading, spacing: Theme.cardSpacing + 2) {
            header
                .padding(.horizontal, 4)
                .staggerIn(0)

            DisclosureReveal(open: editing && !capturing) {
                editor(available: Set(available))
            }

            ForEach(shown, id: \.self) { tool in
                let temporary = revealed == tool && hidden.contains(tool)
                VStack(alignment: .leading, spacing: 6) {
                    if temporary && !capturing { revealedBar(tool) }
                    card(tool, usage: usage)
                        .overlay {
                            if temporary && !capturing {
                                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                                    .strokeBorder(Theme.warnOrange.opacity(0.85), lineWidth: 1.5)
                                    .allowsHitTesting(false)
                            }
                        }
                }
                .staggerIn((shown.firstIndex(of: tool) ?? 0) + 1)
                .id(SubscriptionCatalog.cardScrollID(tool: tool))
            }

            if !capturing && usage != nil {
                if shown.isEmpty {
                    allHiddenState
                } else if hiddenCount > 0 && !editing {
                    hiddenFooter(hiddenCount)
                }
            }
        }
        // 每次真正切到账号页再读一遍会话同步状态（常驻页切回来不会再有 onAppear，预搭着的时候也不读）。
        .onPageShown {
            sync.refresh()
            codexSync.refresh()
            CodexResumeStore.shared.refresh()
        }
        .onPageActivity { active in
            if active {
                pageWasActive = true
            } else if pageWasActive {
                pageWasActive = false
                flushDraft(animated: false)
                if store.accountCardRevealed != nil { store.accountCardRevealed = nil }
                if editing { editing = false }
            }
        }
        .onDisappear { flushDraft(animated: false) }
    }

    // MARK: - 标题行

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(L("账号额度")).font(.system(size: Theme.fontSize(14), weight: .semibold))
            Spacer(minLength: 6)
            if !editing {
                Text(L("读自本机缓存 · 剩余额度"))
                    .font(.system(size: Theme.fontSize(10.5))).foregroundStyle(Theme.tTertiary)
                    .lineLimit(1)
            }
            if !capturing {
                Button { setEditing(!editing) } label: {
                    HStack(spacing: 4) {
                        if !editing {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                        }
                        Text(editing ? L("完成") : L("调整"))
                            .font(.system(size: Theme.fontSize(10.5), weight: editing ? .semibold : .medium))
                    }
                    .foregroundStyle(editing ? Color.white : Theme.tSecondary)
                    .padding(.horizontal, editing ? 11 : 8)
                    .padding(.vertical, 3.5)
                    .background(Capsule().fill(editing ? Theme.accent : Theme.controlFill))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(editing ? L("收起") : L("选择账号页显示哪些卡片"))
            }
        }
        .frame(minHeight: 22)
    }

    private func setEditing(_ on: Bool) {
        withAnimation(Motion.disclose(opening: on)) {
            if !on { flushDraft(animated: false) }
            editing = on
            if on { store.accountCardRevealed = nil }
        }
    }

    // MARK: - 调整面板

    private func editor(available: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("在账号页显示"))
                .ink(9.5, Theme.tTertiary)
                .padding(.horizontal, 6)
            // 和设置页分组卡（`settingsCardContainer`）同一套尺寸；不直接调它，避免账号页和面板主视图互相引用。
            VStack(spacing: 6) {
                ForEach(AccountCardOrdering.allTools, id: \.self) { tool in
                    editorRow(tool, hasData: available.contains(tool))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(VerticalOnlyClip(bleed: 8))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassCard()
            Text(L("顺序仍按最近在用的排前面。只影响账号页，总览和菜单栏不变。"))
                .ink(9.5, Theme.tTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
        }
    }

    private func editorRow(_ tool: String, hasData: Bool) -> some View {
        let info = Self.toolInfo(tool)
        return HStack(spacing: 10) {
            AccountToolIcon(mark: info.mark, size: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(info.name).font(.system(size: Theme.fontSize(12))).foregroundStyle(Theme.tPrimary)
                if !hasData {
                    Text(L("暂无数据，有数据后才出现")).ink(9.5, Theme.tTertiary)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { !(draftHidden ?? hidden).contains(tool) },
                set: { show in setShown(tool, show) }))
                .toggleStyle(PanelSwitchStyle(compact: true))
                .labelsHidden()
                .fixedSize()
        }
        .padding(.vertical, 6)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.separator).frame(height: 0.5).offset(y: -3.25)
        }
    }

    /// 拨开关：滑块先按设置页同一种弹簧滑过去（只改 `draftHidden`，很轻），停稳后再真正写入、让下面的卡片淡出 / 淡入。
    /// 卡片显示或拆掉要整页重排，实测占住界面线程约 0.2–0.4 秒；和滑块同一帧做的话弹簧被冻住、一下跳到头
    /// （和 `Motion.switchInOrder` 同一条规矩：先把动画画出来，再做重活）。连着拨几个，只在最后一次停稳后统一写一次。
    private func setShown(_ tool: String, _ show: Bool) {
        var next = draftHidden ?? hidden
        if show { next.remove(tool) } else { next.insert(tool) }
        draftHidden = next
        draftToken &+= 1
        let token = draftToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.switchSettle) {
            guard token == draftToken else { return }
            flushDraft(animated: true)
        }
    }

    private func flushDraft(animated: Bool) {
        guard let draft = draftHidden else { return }
        draftToken &+= 1
        draftHidden = nil
        let encoded = AccountCardOrdering.encodeHidden(draft)
        if animated {
            withAnimation(Motion.page) { hiddenRaw = encoded }
        } else {
            hiddenRaw = encoded
        }
    }

    /// 开关滑块弹簧（`Motion.spring`，response 0.34）基本停稳的时间。
    private static let switchSettle: TimeInterval = 0.36

    // MARK: - 隐藏后的提示

    private func revealedBar(_ tool: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "eye.slash")
                .font(.system(size: Theme.fontSize(10), weight: .semibold))
            Text(L("这张卡已在账号页隐藏，本次临时显示"))
                .font(.system(size: Theme.fontSize(10.5)))
                .lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 6)
            Button {
                var next = hidden
                next.remove(tool)
                draftToken &+= 1
                draftHidden = nil
                withAnimation(Motion.page) {
                    hiddenRaw = AccountCardOrdering.encodeHidden(next)
                    store.accountCardRevealed = nil
                }
            } label: {
                Text(L("恢复显示")).font(.system(size: Theme.fontSize(10.5), weight: .semibold)).foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(Theme.warnOrange)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.warnOrange.opacity(0.12)))
    }

    private func hiddenFooter(_ count: Int) -> some View {
        HStack(spacing: 4) {
            Text(L("已隐藏 %@ 张卡片", count)).foregroundStyle(Theme.tTertiary)
            Text("·").foregroundStyle(Theme.tTertiary)
            Button { setEditing(true) } label: { Text(L("调整")).foregroundStyle(Theme.accent) }
                .buttonStyle(.plain)
        }
        .font(.system(size: Theme.fontSize(10.5)))
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private var allHiddenState: some View {
        VStack(spacing: 6) {
            Text(L("账号卡都隐藏了")).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.tTertiary)
            Button { setEditing(true) } label: {
                Text(L("调整显示哪些卡片")).font(.system(size: Theme.fontSize(11.5))).foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    // MARK: - 卡片

    @ViewBuilder
    private func card(_ tool: String, usage: UsageSnapshot?) -> some View {
        if tool == "claude", let claude = usage?.claudeStat {
            ClaudeAccountsCard(claude: claude, sync: sync, onChange: { store.refresh() })
        } else if tool == "codex", let codex = usage?.codexStat {
            CodexAccountCard(codex: codex, sync: codexSync, onChange: { store.refresh() })
        } else if tool == "antigravity", let agy = usage?.antigravityStat {
            AntigravityAccountCard(quota: agy)
        } else if tool == "grok-bot", let bot = usage?.grokBotStat.quotaSnapshot {
            GrokBotAccountCard(quota: bot, queryEnabled: grokBotQuotaEnabled)
        } else if tool == "grok", let grok = usage?.grokStat {
            GrokAccountCard(grok: grok, liveEnabled: grokLiveQuotaEnabled,
                            onOpenSettings: { onOpenSettings("ai-grok") })
        }
    }

    /// 开关列表里每个工具的名字和图标，和卡片标题（`ToolCardHeader`）用的同一套。
    static func toolInfo(_ tool: String) -> (name: String, mark: AccountToolMark) {
        switch tool {
        case "claude": return ("Claude", .tool(.claude))
        case "codex": return ("Codex", .tool(.codex))
        case "antigravity": return ("Antigravity", .tool(.antigravity))
        case "grok-bot": return ("Grok Bot", .mask("grok", Theme.grokBot))
        default: return ("Grok", .mask("grok", Theme.tPrimary))
        }
    }
}
