import SwiftUI
import AppKit

// 标题栏铃铛（提醒中心，2026-12-06 效果图 v2 确认）：平时灰色，有要处理的事带数字角标；
// 点开是画在面板里面的叠层（和「快捷」「四家一览」同一种做法），两页：待处理、订阅到期日总表。
// 已接入订阅到期、本机上游动态周报（仅在 ~/.tokei/upstream-watch/latest.md 存在且有待跟进条目时出现）。

/// 上游动态周报的本机状态：只读 ~/.tokei/upstream-watch/latest.md，已读记号存在 UserDefaults。
/// 没有报告或没有待跟进条目时不占角标、也不在「待处理」里出现（朋友版不会显示）。
final class UpstreamWatchStore: ObservableObject {
    static let shared = UpstreamWatchStore()
    static let readKeyDefaultsKey = "upstreamWatchReadKey"

    @Published private(set) var report: UpstreamWatchReport?
    @Published private(set) var readKey: String?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.readKey = defaults.string(forKey: Self.readKeyDefaultsKey)
        self.report = UpstreamWatchReport.load()
    }

    func refresh() {
        let next = UpstreamWatchReport.load()
        if next != report { report = next }
        let saved = defaults.string(forKey: Self.readKeyDefaultsKey)
        if saved != readKey { readKey = saved }
    }

    /// 有待跟进条目的最新报告（无新提交 / 无需跟进时不打扰提醒中心）。
    var actionableReport: UpstreamWatchReport? {
        guard let report, report.followCount > 0 else { return nil }
        return report
    }

    var isRead: Bool {
        guard let report else { return true }
        if RenderMode.offscreen,
           let shot = ProcessInfo.processInfo.environment["TOKEI_REMINDER_SHOT"] {
            if shot == "todo-read" { return true }
            if shot == "todo-expanded" { return false }
        }
        return readKey == report.readKey
    }

    var unreadReport: UpstreamWatchReport? {
        guard let report = actionableReport, !isRead else { return nil }
        return report
    }

    func markRead(_ report: UpstreamWatchReport) {
        readKey = report.readKey
        defaults.set(report.readKey, forKey: Self.readKeyDefaultsKey)
    }
}

struct ReminderAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// 标题栏里的铃铛按钮。
struct ReminderBellButton: View {
    var usage: UsageSnapshot?
    @Binding var open: Bool
    @ObservedObject private var store = SubscriptionReminderStore.shared
    @ObservedObject private var upstream = UpstreamWatchStore.shared

    var body: some View {
        let count = store.due(usage).count + (upstream.unreadReport == nil ? 0 : 1)
        ToolbarIconButton(icon: count > 0 ? "bell.badge" : "bell", active: open,
                          color: count > 0 ? Theme.tPrimary : nil) {
            withAnimation(open ? Motion.popoverClose : Motion.popoverOpen) { open.toggle() }
        }
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: Theme.fontSize(8.5), weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3.5)
                    .frame(minWidth: 13, minHeight: 13)
                    .background(Capsule().fill(Theme.warnOrange))
                    .offset(x: 2, y: -1)
                    .allowsHitTesting(false)
            }
        }
        .anchorPreference(key: ReminderAnchorKey.self, value: .bounds) { $0 }
        .iconTip(count > 0 ? L("提醒 · %@ 项待处理", "\(count)") : L("提醒"))
    }
}

/// 叠层：定位在铃铛下面，点弹层外任意处收起。
struct ReminderLayer: ViewModifier {
    @Binding var open: Bool
    var usage: UsageSnapshot?
    var panelVisible: Bool
    /// 「看账号」：切到账号页并滚到那张卡（参数是工具键）。
    var onJump: (String) -> Void
    /// Claude 的日期改在账号管理里，改完要让面板重读一次。
    var onDataChanged: () -> Void
    @State private var tab: ReminderPopover.Tab = ReminderLayer.shotTab

    /// 截图用：`TOKEI_REMINDER_SHOT=todo|all|todo-expanded|todo-read` 让弹层一开始就展开在对应状态（只在离屏截图里生效）。
    private static var shotValue: String? {
        RenderMode.offscreen ? ProcessInfo.processInfo.environment["TOKEI_REMINDER_SHOT"] : nil
    }
    private static var shotTab: ReminderPopover.Tab { shotValue == "all" ? .all : .todo }
    private static var shotExpanded: Bool { shotValue == "todo-expanded" }

    @State private var mount = PopoverMount()

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ReminderAnchorKey.self) { anchor in
                GeometryReader { proxy in
                    if let anchor {
                        let r = proxy[anchor]
                        let width = min(ReminderPopover.width, proxy.size.width - 20)
                        let left = max(10, (proxy.size.width - width) / 2)
                        let anchorX = min(max(0, (r.midX - left) / width), 1)
                        ZStack(alignment: .topLeading) {
                            if open {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture { close() }
                            }
                            if mount.mounted || open {
                            ReminderPopover(usage: usage, tab: $tab,
                                            initialUpstreamExpanded: Self.shotExpanded,
                                            onJump: { tool in
                                close()
                                onJump(tool)
                            }, onDataChanged: onDataChanged)
                            .scaleEffect(open ? 1 : 0.55, anchor: UnitPoint(x: anchorX, y: 0))
                            .opacity(open ? 1 : 0)
                            .allowsHitTesting(open)
                            .modifier(AnimationCompletionObserver(value: open ? 1 : 0, target: 0) { [token = mount.token(for: open)] in
                                if mount.shouldFinish(token, open: open) { mount.finish(token, open: open) }
                            })
                            .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                            .transition(.scale(scale: 0.55, anchor: UnitPoint(x: anchorX, y: 0)).combined(with: .opacity))
                            .offset(x: left, y: r.maxY + 4)
                            }
                        }
                        .animation(open ? Motion.popoverOpen : Motion.popoverClose, value: open)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                    }
                }
            }
            .onChange(of: open) { value in mount.change(value) }
            .onAppear {
                UpstreamWatchStore.shared.refresh()
                if open { mount.change(true) }
            }
            .onChange(of: panelVisible) { visible in
                if visible { UpstreamWatchStore.shared.refresh() }
                else { open = false }
            }
            .onChange(of: open) { isOpen in
                if isOpen {
                    UpstreamWatchStore.shared.refresh()
                    if Self.shotValue == nil { tab = .todo }
                }
            }
            .onAppear { if Self.shotValue != nil { open = true } }
    }

    private func close() { withAnimation(Motion.popoverClose) { open = false } }
}

struct ReminderPopover: View {
    enum Tab: Hashable { case todo, all }
    static let width: CGFloat = 340
    var usage: UsageSnapshot?
    @Binding var tab: Tab
    var initialUpstreamExpanded = false
    var onJump: (String) -> Void
    var onDataChanged: () -> Void
    @ObservedObject private var store = SubscriptionReminderStore.shared
    @ObservedObject private var upstream = UpstreamWatchStore.shared
    @State private var upstreamExpanded = false

    var body: some View {
        let now = Int(Date().timeIntervalSince1970)
        let entries = store.entries(usage)
        let due = SubscriptionReminderPolicy.due(entries, acknowledged: store.state.acknowledged, now: now)
        let unreadUpstream = upstream.unreadReport
        let readUpstream: UpstreamWatchReport? = (unreadUpstream == nil) ? upstream.actionableReport : nil
        let todoCount = due.count + (unreadUpstream == nil ? 0 : 1)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(L("提醒"))
                    .ink(12.5, Theme.tPrimary, weight: .bold)
                Spacer(minLength: 0)
                ChoiceSegmented(options: [(id: Tab.todo, label: todoCount == 0 ? L("待处理") : L("待处理 %@", "\(todoCount)")),
                                          (id: Tab.all, label: L("订阅到期日"))],
                                selection: $tab)
                    .frame(width: max(168, Theme.fontSize(168)))
            }
            .padding(.leading, 4)
            if tab == .todo {
                todoPage(due, unreadUpstream: unreadUpstream, readUpstream: readUpstream, entries: entries, now: now)
            } else {
                allPage(entries, now: now)
            }
        }
        .padding(8)
        .frame(width: Self.width)
        .brightnessGlass(cornerRadius: Theme.popoverCornerRadius)
        .onAppear {
            if initialUpstreamExpanded { upstreamExpanded = true }
        }
        .onChange(of: unreadUpstream?.readKey) { _ in
            upstreamExpanded = false
        }
    }

    // MARK: 待处理

    @ViewBuilder
    private func todoPage(_ due: [SubscriptionEntry],
                          unreadUpstream: UpstreamWatchReport?,
                          readUpstream: UpstreamWatchReport?,
                          entries: [SubscriptionEntry],
                          now: Int) -> some View {
        let hasActive = unreadUpstream != nil || !due.isEmpty
        if !hasActive {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: Theme.fontSize(20)))
                    .foregroundStyle(Theme.okGreen)
                Text(L("暂无需要处理的事"))
                    .ink(11, Theme.tSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else {
            let rows = VStack(spacing: 7) {
                if let report = unreadUpstream {
                    upstreamUnreadRow(report)
                }
                ForEach(due) { e in dueRow(e, now: now) }
            }
            if due.count + (unreadUpstream == nil ? 0 : 1) > 3 {
                ScrollView(.vertical, showsIndicators: false) { rows }
                    .frame(maxHeight: 420)
            } else {
                rows
            }
        }
        if let report = readUpstream {
            upstreamReadRow(report)
        }
        let unfilled = entries.filter { $0.until == nil }.count
        if unfilled > 0 {
            HStack(spacing: 4) {
                Text(L("还有 %@ 个账号没填到期日，", "\(unfilled)"))
                    .foregroundStyle(Theme.tTertiary)
                Button(L("去填写")) { withAnimation(Motion.page) { tab = .all } }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
            }
            .font(.system(size: Theme.fontSize(10)))
            .padding(.horizontal, 4)
        }
    }

    private func upstreamUnreadRow(_ report: UpstreamWatchReport) -> some View {
        let detailText: String = {
            if let subtitle = report.subtitle {
                return L("%@ · 共 %@ 份", subtitle, report.reportCount)
            }
            return L("共 %@ 份", report.reportCount)
        }()
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: Theme.fontSize(12), weight: .medium))
                .foregroundStyle(Color.purple)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.purple.opacity(0.16)))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(L("上游动态 · %@", UpstreamWatchReport.shortDate(report.reportDate)))
                        .ink(12, Theme.tPrimary, weight: .semibold)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(report.status.text)
                        .font(.system(size: Theme.fontSize(9), weight: .semibold))
                        .foregroundStyle(Theme.warnOrange)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(Capsule().fill(Theme.warnOrange.opacity(0.16)))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(detailText)
                    .ink(10.5, Theme.tSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if upstreamExpanded && !report.followItems.isEmpty {
                    let list = VStack(alignment: .leading, spacing: 3) {
                        ForEach(report.followItems) { item in
                            HStack(alignment: .top, spacing: 4) {
                                Text("\(item.index).")
                                    .font(.num(Theme.fontSize(9.5)))
                                    .foregroundStyle(Theme.tTertiary)
                                    .frame(width: 14, alignment: .trailing)
                                Text(item.displayLine)
                                    .ink(9.5, Theme.tSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Group {
                        if report.followItems.count > 7 {
                            ScrollView(.vertical, showsIndicators: false) { list }
                                .frame(maxHeight: 165)
                        } else {
                            list
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color(light: Color.white.opacity(0.42), dark: Color.white.opacity(0.06))))
                } else if let preview = report.previewText {
                    Text(preview)
                        .ink(9.5, Theme.tSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color(light: Color.white.opacity(0.42), dark: Color.white.opacity(0.06))))
                }
                HStack(spacing: 6) {
                    ReminderActionButton(title: L("打开报告"), tint: .purple) {
                        upstream.markRead(report)
                        NSWorkspace.shared.open(report.latestURL)
                    }
                    if !report.followItems.isEmpty {
                        ReminderActionButton(title: upstreamExpanded ? L("收起要点") : L("看 %@ 条要点", report.followItems.count)) {
                            withAnimation(Motion.disclose(opening: !upstreamExpanded)) {
                                upstreamExpanded.toggle()
                            }
                        }
                    }
                    ReminderActionButton(title: L("标为已读")) {
                        withAnimation(Motion.page) {
                            upstreamExpanded = false
                            upstream.markRead(report)
                        }
                    }
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: Theme.subCardRadius, style: .continuous)
            .fill(Color.purple.opacity(0.10))
            .overlay(RoundedRectangle(cornerRadius: Theme.subCardRadius, style: .continuous)
                .strokeBorder(Color.purple.opacity(0.24), lineWidth: 0.5)))
    }

    private func upstreamReadRow(_ report: UpstreamWatchReport) -> some View {
        Button {
            NSWorkspace.shared.open(report.latestURL)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                    .foregroundStyle(Color.purple)
                Text(L("已读 · 上游动态 %@ · %@", UpstreamWatchReport.shortDate(report.reportDate), report.status.text))
                    .ink(10.5, Theme.tSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                Text(L("打开"))
                    .ink(10, Theme.accent, weight: .semibold)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .overlay(alignment: .top) { Rectangle().fill(Theme.separator).frame(height: 0.5) }
        }
        .buttonStyle(.plain)
    }

    private func dueRow(_ e: SubscriptionEntry, now: Int) -> some View {
        let expired = e.state(now: now) == .expired
        let color = expired ? Theme.warnRed : Theme.warnOrange
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: "calendar")
                .font(.system(size: Theme.fontSize(12), weight: .medium))
                .foregroundStyle(color)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.16)))
            VStack(alignment: .leading, spacing: 3) {
                Text(SubscriptionReminderText.title(e, now: now))
                    .ink(12, Theme.tPrimary, weight: .semibold)
                Text(SubscriptionReminderText.detail(e))
                    .ink(10.5, Theme.tSecondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ReminderActionButton(title: renewTitle(e)) {
                        if store.markRenewed(e) { onDataChanged() }
                    }
                    ReminderActionButton(title: L("看账号")) { onJump(e.tool) }
                }
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: Theme.subCardRadius, style: .continuous)
            .fill(Color(light: Color.black.opacity(0.045), dark: Color.white.opacity(0.07))))
    }

    private func renewTitle(_ e: SubscriptionEntry) -> String {
        guard e.source == .manual else { return L("已续费") }
        return e.cycle == .year ? L("已续费，顺延一年") : L("已续费，顺延一个月")
    }

    // MARK: 订阅到期日总表

    @ViewBuilder
    private func allPage(_ entries: [SubscriptionEntry], now: Int) -> some View {
        if entries.isEmpty {
            Text(L("还没识别到账号"))
                .ink(11, Theme.tSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        } else {
            let rows = VStack(spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, e in
                    if index > 0 { Rectangle().fill(Theme.separator).frame(height: 0.5) }
                    allRow(e, now: now)
                }
            }
            // 账号多时表在弹层里自己滚，不超出面板。
            if entries.count > 7 {
                ScrollView(.vertical, showsIndicators: false) { rows }.frame(height: 320)
            } else {
                rows
            }
        }
        Text(L("新登录的账号会自动出现在这张表里。能读到官方到期日的自动填好；读不到的在这里或卡片上手填一次。"))
            .ink(9.5, Theme.tTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    private func allRow(_ e: SubscriptionEntry, now: Int) -> some View {
        HStack(spacing: 8) {
            Circle().fill(Self.toolColor(e.tool)).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.toolName)
                    .ink(11.5, Theme.tPrimary, weight: .semibold)
                let who = [e.account, e.plan].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !who.isEmpty {
                    Text(who)
                        .ink(9.5, Theme.tSecondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 1) {
                if let until = e.until, let state = e.state(now: now) {
                    Text(Self.stateText(state))
                        .font(.num(Theme.fontSize(11), .semibold))
                        .foregroundStyle(Self.stateColor(state))
                    Text(SubscriptionReminderText.day(until) + " · " + (e.source == .manual ? L("手填") : L("自动读取")))
                        .font(.num(Theme.fontSize(9)))
                        .foregroundStyle(Theme.tTertiary)
                } else {
                    Text(L("未填写"))
                        .ink(11, Theme.tTertiary)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            let actionFont = Font.system(size: Theme.fontSize(10.5), weight: .semibold)
            if e.isManualEditable, canEdit(e) {
                Button(e.until == nil ? L("填写") : L("修改")) { edit(e) }
                    .buttonStyle(.plain)
                    .font(actionFont)
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(L("修改"))
                    .font(actionFont)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 7)
    }

    /// 桌面版单账号没拆分时没有组织号，改不了。
    private func canEdit(_ e: SubscriptionEntry) -> Bool {
        e.tool != SubscriptionCatalog.claudeTool || SubscriptionCatalog.claudeOrg(e) != nil
    }

    private func edit(_ e: SubscriptionEntry) {
        if let org = SubscriptionCatalog.claudeOrg(e),
           let account = usage?.claudeStat.accountRows?.first(where: { $0.orgKey.lowercased() == org }) {
            ClaudeAccountProfileEditor.present(for: account) { onDataChanged() }
        } else {
            SubscriptionDateEditor.present(for: e)
        }
    }

    private static func stateText(_ state: CodexSubscriptionState) -> String {
        switch state {
        case .active(let days), .expiringSoon(let days): return L("%@ 天", "\(days)")
        case .expired: return L("已过期")
        case .tokenOutdated: return L("待更新")
        }
    }

    private static func stateColor(_ state: CodexSubscriptionState) -> Color {
        switch state {
        case .active: return Theme.tPrimary
        case .expiringSoon: return Theme.warnOrange
        case .expired: return Theme.warnRed
        case .tokenOutdated: return Theme.tSecondary
        }
    }

    static func toolColor(_ tool: String) -> Color {
        switch tool {
        case "claude": return Theme.claude
        case "codex": return Theme.codex
        case "antigravity": return Theme.gemini
        case "grok-bot": return Theme.grokBot
        case "grok": return Theme.grok
        default: return Theme.tSecondary
        }
    }
}

/// 弹层里的小按钮：淡灰底，悬停加深；传入 tint 时用于主操作按钮。
private struct ReminderActionButton: View {
    var title: String
    var tint: Color? = nil
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        let fg = tint ?? Theme.tPrimary
        let bg: Color = {
            if let tint { return tint.opacity(hover ? 0.24 : 0.16) }
            return hover ? Theme.controlFillStrong : Theme.controlFill
        }()
        Button(action: action) {
            Text(title)
                .ink(10.5, fg, weight: .semibold)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(bg))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
