import AppKit
import SwiftUI

private struct CodexResumeOpenKey: Equatable {
    var expanded: Bool
    var presets: [CodexResumePreset]
    var preferredPresetId: String?
}

struct CodexResumePreset: Identifiable, Equatable {
    var id: String
    var badgeNumber: Int?
    var time: CodexResumeTime
}

struct CodexResumeQuickRequest: Equatable {
    var token: Int
    var presetId: String
    var time: CodexResumeTime
}

@MainActor
final class CodexResumeStore: ObservableObject {
    static let shared = CodexResumeStore()

    @Published private(set) var tasks: [CodexResumeTask] = []
    @Published private(set) var recentThreads: [CodexLocalThread] = []
    @Published var feedbackText: String?
    @Published var errorText: String?

    private var refreshGeneration = 0
    private var feedbackClearTask: Task<Void, Never>?

    init() {
        let codexHome = TokeiPaths.codexHomeDir()
        self.tasks = CodexResumeAutomation.listActiveTasks(codexHome: codexHome)
        self.recentThreads = CodexResumeAutomation.listRecentThreads(codexHome: codexHome, limit: 8)
    }

    func refresh() {
        refreshGeneration &+= 1
        let gen = refreshGeneration
        let codexHome = TokeiPaths.codexHomeDir()
        Task.detached(priority: .userInitiated) {
            let loadedTasks = CodexResumeAutomation.listActiveTasks(codexHome: codexHome)
            let loadedThreads = CodexResumeAutomation.listRecentThreads(codexHome: codexHome, limit: 8)
            await MainActor.run {
                guard gen == self.refreshGeneration else { return }
                self.tasks = loadedTasks
                self.recentThreads = loadedThreads
            }
        }
    }

    func schedule(thread: CodexLocalThread, hour: Int, minute: Int, message: String) {
        let codexHome = TokeiPaths.codexHomeDir()
        do {
            let saved = try CodexResumeAutomation.schedule(
                threadId: thread.id,
                threadTitle: thread.title,
                hour: hour,
                minute: minute,
                message: message,
                codexHome: codexHome
            )
            errorText = nil
            showFeedback(L("已安排 %@ 发送「%@」", saved.nextOccurrenceLabel(), saved.prompt))
            refresh()
        } catch {
            errorText = error.localizedDescription
            feedbackText = nil
        }
    }

    func updateTime(id: String, hour: Int, minute: Int) {
        let codexHome = TokeiPaths.codexHomeDir()
        do {
            let updated = try CodexResumeAutomation.updateTime(
                id: id,
                hour: hour,
                minute: minute,
                codexHome: codexHome
            )
            errorText = nil
            showFeedback(L("已改为 %@ 触发", updated.nextOccurrenceLabel()))
            refresh()
        } catch {
            errorText = error.localizedDescription
            feedbackText = nil
        }
    }

    func cancel(id: String) {
        let codexHome = TokeiPaths.codexHomeDir()
        do {
            try CodexResumeAutomation.cancel(id: id, codexHome: codexHome)
            errorText = nil
            showFeedback(L("已取消定时续跑"))
            refresh()
        } catch {
            errorText = error.localizedDescription
            feedbackText = nil
        }
    }

    private func showFeedback(_ text: String) {
        feedbackText = text
        feedbackClearTask?.cancel()
        feedbackClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if self?.feedbackText == text {
                    self?.feedbackText = nil
                }
            }
        }
    }
}

/// 5h 额度用尽且还没有安排续跑任务时，紧贴额度条下方出现的快捷引导条。
struct CodexDepletedResumeBanner: View {
    var resetTime: CodexResumeTime
    var onQuickSetup: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: Theme.fontSize(10.5)))
                .foregroundStyle(Theme.warnRed)
            Text(L("5h 额度已用尽 · %@ 恢复", resetTime.hhmm))
                .font(.num(Theme.fontSize(10.5)))
                .foregroundStyle(Theme.warnRed)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onQuickSetup) {
                Text(L("设恢复后续跑"))
                    .ink(10, Theme.tPrimary, weight: .semibold)
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .background(Capsule().fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 9).padding(.vertical, 6.5)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.warnRed.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.warnRed.opacity(0.26), lineWidth: 0.5))
    }
}

/// Codex 卡底部的可折叠「恢复后继续」区（方案 A：独立分卡 + 列表去套娃 + 居中展开/收起底栏）：
/// 0 额度直接写入 `~/.codex/automations/<id>/automation.toml`，与 Codex「定时任务」入口双向同步。
struct CodexResumeSection: View {
    var presets: [CodexResumePreset]
    var preferredPresetId: String?
    @Binding var expanded: Bool
    @Binding var quickRequest: CodexResumeQuickRequest?

    @ObservedObject private var store = CodexResumeStore.shared
    @State private var selectedThreadId: String?
    @State private var showAllThreads = false
    @State private var selectedPresetId: String = "custom"
    @State private var customTime = CodexResumeTime(hour: 1, minute: 0)
    @State private var messageDraft: String = CodexResumeAutomation.defaultMessage
    @State private var showFormWhenHasTasks = false
    @State private var showHelp = false

    @State private var editingTaskId: String?
    @State private var editPresetId: String = "custom"
    @State private var editCustomTime = CodexResumeTime(hour: 1, minute: 0)

    private var summaryText: some View {
        Group {
            if let soonest = store.tasks.first {
                HStack(spacing: 4) {
                    Circle().fill(Theme.codex).frame(width: 6, height: 6)
                    Text(L("%@ · %@ 个", soonest.hhmm, "\(store.tasks.count)"))
                        .font(.num(Theme.fontSize(10.5)))
                        .foregroundStyle(Theme.tSecondary)
                }
            } else {
                Text(L("未设置"))
                    .font(.system(size: Theme.fontSize(10.5)))
                    .foregroundStyle(Theme.tTertiary)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AccountDisclosureRow(
                icon: "play.circle",
                iconColor: Theme.codex,
                title: L("恢复后继续"),
                expanded: $expanded
            ) {
                summaryText
            }
            DisclosureReveal(open: expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    if let feedback = store.feedbackText {
                        statusStrip(text: feedback, color: Theme.okGreen, icon: "checkmark.circle.fill")
                    }
                    if let error = store.errorText {
                        statusStrip(text: error, color: Theme.warnRed, icon: "exclamationmark.triangle.fill")
                    }

                    if !store.tasks.isEmpty {
                        scheduledTasksCard
                    }

                    if !store.tasks.isEmpty && !showFormWhenHasTasks {
                        addAnotherButton
                    }

                    if store.tasks.isEmpty || showFormWhenHasTasks {
                        newTaskCard
                    }
                }
                .padding(.top, 6).padding(.bottom, 6)
            }
        }
        .onAppear {
            syncDefaultPresetIfNeeded(presets: presets, preferredPresetId: preferredPresetId)
            store.refresh()
        }
        .onChange(of: CodexResumeOpenKey(expanded: expanded, presets: presets, preferredPresetId: preferredPresetId)) { state in
            if state.expanded {
                syncDefaultPresetIfNeeded(presets: state.presets, preferredPresetId: state.preferredPresetId)
                store.refresh()
            }
        }
        .onChange(of: quickRequest) { req in
            guard let req else { return }
            showFormWhenHasTasks = true
            editingTaskId = nil
            selectedPresetId = req.presetId
            customTime = req.time
            if selectedThreadId == nil {
                selectedThreadId = store.recentThreads.first?.id
            }
            store.refresh()
            quickRequest = nil
        }
    }

    // MARK: - 上卡：已安排任务（独立圆角子卡）

    private var scheduledTasksCard: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(Theme.codex).frame(width: 6, height: 6)
                Text(L("已安排"))
                    .ink(11, Theme.tPrimary, weight: .semibold)
                Text("\(store.tasks.count)")
                    .font(.num(Theme.fontSize(9.5), .semibold))
                    .foregroundStyle(Theme.codex)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Theme.codex.opacity(0.16)))
                Spacer(minLength: 4)
                Text(L("与 Codex 同步"))
                    .ink(10, Theme.tTertiary)
            }
            .padding(.horizontal, 11).padding(.vertical, 7.5)

            Rectangle().fill(Theme.separator).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(store.tasks.enumerated()), id: \.element.id) { index, task in
                    if index > 0 {
                        Rectangle().fill(Theme.separator).frame(height: 0.5)
                            .padding(.vertical, 8)
                    }
                    taskRow(task)
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
        }
        .background(
            shape.fill(
                LinearGradient(
                    colors: [Theme.codex.opacity(0.09), Theme.cardFill],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        )
        .overlay(shape.stroke(Theme.codex.opacity(0.26), lineWidth: 0.75))
        .clipShape(shape)
    }

    private func taskRow(_ task: CodexResumeTask) -> some View {
        let isEditing = editingTaskId == task.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle().fill(Theme.codex).frame(width: 6, height: 6)
                Text(task.threadTitle)
                    .ink(11.5, Theme.tPrimary, weight: .semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button {
                    withAnimation(Motion.disclose(opening: !isEditing)) {
                        if isEditing {
                            editingTaskId = nil
                        } else {
                            editingTaskId = task.id
                            let t = CodexResumeTime(hour: task.hour, minute: task.minute)
                            editCustomTime = t
                            if let matched = presets.first(where: { $0.time == t }) {
                                editPresetId = matched.id
                            } else {
                                editPresetId = "custom"
                            }
                        }
                    }
                } label: {
                    Image(systemName: "pencil")
                        .ink(9.5, isEditing ? Theme.codex : Theme.tSecondary, weight: .semibold)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(isEditing ? Theme.codex.opacity(0.16) : Theme.controlFill))
                }
                .buttonStyle(.plain)
                .tip(L("调整触发时间"))

                Button {
                    store.cancel(id: task.id)
                    if editingTaskId == task.id { editingTaskId = nil }
                } label: {
                    Image(systemName: "xmark")
                        .ink(9, Theme.tSecondary, weight: .bold)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Theme.controlFill))
                }
                .buttonStyle(.plain)
                .tip(L("取消定时续跑"))
            }

            HStack(spacing: 6) {
                Text(task.nextOccurrenceLabel())
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.codex)
                    .padding(.horizontal, 6.5).padding(.vertical, 1.5)
                    .background(Capsule().fill(Theme.codex.opacity(0.15)))
                Text(L("「%@」", task.prompt))
                    .ink(10, Theme.tTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, 13)

            if isEditing {
                Rectangle().fill(Theme.separator).frame(height: 0.5)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 7) {
                    let preview = resolvedTime(presetId: editPresetId, custom: editCustomTime)
                    HStack {
                        Text(L("调整触发时间"))
                            .ink(10.5, Theme.tSecondary, weight: .semibold)
                        Spacer()
                        Text(nextLabel(for: preview))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(Theme.codex)
                    }
                    presetButtonsRow(selectedId: $editPresetId, custom: $editCustomTime)
                    if editPresetId == "custom" || presets.isEmpty {
                        customTimePickerRow(time: $editCustomTime)
                    }
                    HStack(spacing: 6) {
                        Spacer()
                        Button(L("取消")) {
                            withAnimation(Motion.disclose(opening: false)) { editingTaskId = nil }
                        }
                        .buttonStyle(.plain)
                        .ink(10.5, Theme.tSecondary, weight: .medium)
                        .padding(.horizontal, 8).padding(.vertical, 3.5)

                        Button(L("保存时间")) {
                            let target = resolvedTime(presetId: editPresetId, custom: editCustomTime)
                            store.updateTime(id: task.id, hour: target.hour, minute: target.minute)
                            editingTaskId = nil
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: Theme.fontSize(10), weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Capsule().fill(Color.accentColor))
                    }
                }
            }
        }
    }

    private var addAnotherButton: some View {
        Button {
            withAnimation(Motion.disclose(opening: true)) {
                showFormWhenHasTasks = true
                syncDefaultPresetIfNeeded(presets: presets, preferredPresetId: preferredPresetId)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus")
                    .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                Text(L("再给一个对话设续跑"))
                    .font(.system(size: Theme.fontSize(10.5), weight: .medium))
            }
            .foregroundStyle(Theme.tSecondary)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 0.75, dash: [3.5, 3]))
                    .foregroundStyle(Theme.separator)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 下卡：新建续跑（独立圆角子卡，3 个清晰步骤区块）

    private var newTaskCard: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let visibleThreads = showAllThreads ? store.recentThreads : Array(store.recentThreads.prefix(3))
        let chosenThread = store.recentThreads.first { $0.id == selectedThreadId } ?? store.recentThreads.first
        let targetTime = resolvedTime(presetId: selectedPresetId, custom: customTime)
        let hiddenCount = max(0, store.recentThreads.count - 3)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(L("新建续跑"))
                    .ink(11, Theme.tPrimary, weight: .semibold)
                Spacer(minLength: 4)
                Button {
                    store.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .ink(9.5, Theme.tSecondary, weight: .semibold)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Theme.controlFill))
                }
                .buttonStyle(.plain)
                .tip(L("刷新对话与定时任务列表"))

                if !store.tasks.isEmpty {
                    Button {
                        withAnimation(Motion.disclose(opening: false)) {
                            showFormWhenHasTasks = false
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .ink(9, Theme.tSecondary, weight: .bold)
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Theme.controlFill))
                    }
                    .buttonStyle(.plain)
                    .tip(L("收起新建区"))
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7.5)

            Rectangle().fill(Theme.separator).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 10) {
                // 区块 1：选对话（去套娃单容器列表 + 居中底栏展开/收起）
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        stepHeader(number: "1", title: L("选对话"))
                        Spacer()
                        if !store.recentThreads.isEmpty {
                            Text(L("本机最近 %@ 条", "\(store.recentThreads.count)"))
                                .font(.num(Theme.fontSize(10)))
                                .foregroundStyle(Theme.tTertiary)
                        }
                    }
                    if store.recentThreads.isEmpty {
                        Text(L("暂未读到本机 Codex 对话"))
                            .ink(10.5, Theme.tTertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.controlFill.opacity(0.28)))
                    } else {
                        let listShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                        VStack(spacing: 0) {
                            ForEach(Array(visibleThreads.enumerated()), id: \.element.id) { index, thread in
                                if index > 0 {
                                    Rectangle().fill(Theme.separator).frame(height: 0.5)
                                }
                                let isSelected = (chosenThread?.id == thread.id)
                                Button {
                                    selectedThreadId = thread.id
                                } label: {
                                    HStack(spacing: 8) {
                                        ZStack {
                                            Circle()
                                                .strokeBorder(isSelected ? Theme.codex : Theme.tTertiary, lineWidth: 1.4)
                                                .frame(width: 13, height: 13)
                                            if isSelected {
                                                Circle().fill(Theme.codex).frame(width: 13, height: 13)
                                                Circle().fill(.white).frame(width: 5, height: 5)
                                            }
                                        }
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            Text(thread.title)
                                                .ink(11, Theme.tPrimary, weight: .semibold)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Text("\(thread.projectName) · \(relativeTimeLabel(thread.updatedAt))")
                                                .font(.num(Theme.fontSize(9.5)))
                                                .foregroundStyle(Theme.tTertiary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 9).padding(.vertical, 7.5)
                                    .background(isSelected ? Theme.codex.opacity(0.16) : Color.clear)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }

                            if hiddenCount > 0 {
                                Rectangle().fill(Theme.separator).frame(height: 0.5)
                                Button {
                                    withAnimation(Motion.disclose(opening: !showAllThreads)) {
                                        showAllThreads.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(showAllThreads ? L("收起多余对话") : L("展开更多对话（还有 %@ 条）", "\(hiddenCount)"))
                                            .font(.num(Theme.fontSize(10.5), .medium))
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: Theme.fontSize(9), weight: .semibold))
                                            .rotationEffect(.degrees(showAllThreads ? 180 : 0))
                                    }
                                    .foregroundStyle(Theme.tSecondary)
                                    .frame(maxWidth: .infinity, minHeight: 29)
                                    .background(Theme.controlFill.opacity(0.25))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .background(listShape.fill(Theme.controlFill.opacity(0.32)))
                        .overlay(listShape.stroke(Theme.separator, lineWidth: 0.6))
                        .clipShape(listShape)
                    }
                }

                Rectangle().fill(Theme.separator).frame(height: 0.5)

                // 区块 2：触发时间
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        stepHeader(number: "2", title: L("触发时间"))
                        Spacer()
                        Text(nextLabel(for: targetTime))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(Theme.codex)
                    }
                    presetButtonsRow(selectedId: $selectedPresetId, custom: $customTime)
                    if selectedPresetId == "custom" || presets.isEmpty {
                        customTimePickerRow(time: $customTime)
                    }
                }

                Rectangle().fill(Theme.separator).frame(height: 0.5)

                // 区块 3：到点发送的消息 + 底部操作栏
                VStack(alignment: .leading, spacing: 6) {
                    stepHeader(number: "3", title: L("到点发送的消息"))
                    Group {
                        if RenderMode.offscreen {
                            Text(messageDraft.isEmpty ? L("例如：继续任务") : messageDraft)
                                .font(.system(size: Theme.fontSize(11.5)))
                                .foregroundStyle(messageDraft.isEmpty ? Theme.tTertiary : Theme.tPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            TextField(L("例如：继续任务"), text: $messageDraft)
                                .textFieldStyle(.plain)
                                .font(.system(size: Theme.fontSize(11.5)))
                                .foregroundStyle(Theme.tPrimary)
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill.opacity(0.42)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.separator, lineWidth: 0.6))
                }

                HStack(spacing: 6) {
                    Button {
                        withAnimation(Motion.disclose(opening: !showHelp)) { showHelp.toggle() }
                    } label: {
                        Text("?")
                            .ink(10, showHelp ? Theme.tPrimary : Theme.tTertiary, weight: .bold)
                            .frame(width: 17, height: 17)
                            .background(Circle().fill(showHelp ? Theme.controlFill : Color.clear))
                            .overlay(Circle().stroke(Theme.separator, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .tip(L("查看运行说明"))

                    Text(L("免额度直接写入"))
                        .ink(10, Theme.tTertiary)
                    Spacer(minLength: 4)

                    Button {
                        guard let chosenThread else { return }
                        let time = resolvedTime(presetId: selectedPresetId, custom: customTime)
                        store.schedule(
                            thread: chosenThread,
                            hour: time.hour,
                            minute: time.minute,
                            message: messageDraft
                        )
                        showFormWhenHasTasks = false
                    } label: {
                        Text(L("保存定时续跑"))
                            .font(.system(size: Theme.fontSize(10.5), weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13).padding(.vertical, 5.5)
                            .background(Capsule().fill(Color.accentColor))
                            .opacity(chosenThread == nil ? 0.45 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(chosenThread == nil)
                }

                if showHelp {
                    Text(L("直接写本机 Codex 定时任务，不耗额度、无需开侧窗口；到点时用当时登录账号继续，需保持电脑未休眠且 Codex 开着。"))
                        .ink(10, Theme.tSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill.opacity(0.35)))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.separator, lineWidth: 0.5))
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
        }
        .background(shape.fill(Theme.cardFill))
        .overlay(shape.stroke(Theme.cardEdge, lineWidth: 0.75))
        .clipShape(shape)
    }

    // MARK: - 子部件

    private func stepHeader(number: String, title: String) -> some View {
        HStack(spacing: 5) {
            Text(number)
                .font(.num(Theme.fontSize(9), .bold))
                .foregroundStyle(Theme.tSecondary)
                .frame(width: 14, height: 14)
                .background(Circle().fill(Theme.controlFill))
            Text(title)
                .ink(10.5, Theme.tSecondary, weight: .semibold)
        }
    }

    private func presetButtonsRow(selectedId: Binding<String>, custom: Binding<CodexResumeTime>) -> some View {
        HStack(spacing: 5) {
            ForEach(presets) { preset in
                let isSelected = selectedId.wrappedValue == preset.id
                Button {
                    selectedId.wrappedValue = preset.id
                    custom.wrappedValue = preset.time
                } label: {
                    HStack(spacing: 4) {
                        if let badge = preset.badgeNumber {
                            AccountBadge(number: badge, tint: Theme.codex, size: 13)
                        }
                        Text(L("恢复 %@", preset.time.hhmm))
                            .font(.num(Theme.fontSize(10), isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Theme.codex : Theme.tSecondary)
                    }
                    .padding(.horizontal, 7.5).padding(.vertical, 4)
                    .background(Capsule().fill(isSelected ? Theme.codex.opacity(0.16) : Theme.controlFill))
                    .overlay(
                        Capsule().stroke(isSelected ? Theme.codex.opacity(0.45) : Color.clear, lineWidth: 0.6)
                    )
                }
                .buttonStyle(.plain)
            }
            let customSelected = selectedId.wrappedValue == "custom" || presets.isEmpty
            Button {
                selectedId.wrappedValue = "custom"
            } label: {
                Text(L("自定义"))
                    .font(.system(size: Theme.fontSize(10), weight: customSelected ? .semibold : .medium))
                    .foregroundStyle(customSelected ? Theme.codex : Theme.tSecondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(customSelected ? Theme.codex.opacity(0.16) : Theme.controlFill))
                    .overlay(
                        Capsule().stroke(customSelected ? Theme.codex.opacity(0.45) : Color.clear, lineWidth: 0.6)
                    )
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private func customTimePickerRow(time: Binding<CodexResumeTime>) -> some View {
        let dateBinding = Binding<Date>(
            get: {
                let cal = Calendar.current
                var comps = cal.dateComponents([.year, .month, .day], from: Date())
                comps.hour = time.wrappedValue.hour
                comps.minute = time.wrappedValue.minute
                return cal.date(from: comps) ?? Date()
            },
            set: { newDate in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: newDate)
                time.wrappedValue = CodexResumeTime(hour: comps.hour ?? 0, minute: comps.minute ?? 0)
            }
        )
        return HStack(spacing: 6) {
            DatePicker("", selection: dateBinding, displayedComponents: .hourAndMinute)
                .datePickerStyle(.stepperField)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            Button {
                time.wrappedValue = time.wrappedValue.adding(minutes: 1)
            } label: {
                Text(L("+1分"))
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.tSecondary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
            Button {
                time.wrappedValue = time.wrappedValue.adding(minutes: 5)
            } label: {
                Text(L("+5分"))
                    .font(.num(Theme.fontSize(10), .semibold))
                    .foregroundStyle(Theme.tSecondary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.controlFill))
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    private func statusStrip(text: String, color: Color, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: Theme.fontSize(10)))
                .foregroundStyle(color)
            Text(text)
                .ink(10, color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.10)))
    }

    private func syncDefaultPresetIfNeeded(presets: [CodexResumePreset], preferredPresetId: String?) {
        if let preferred = preferredPresetId, let matched = presets.first(where: { $0.id == preferred }) {
            selectedPresetId = matched.id
            customTime = matched.time
        } else if let first = presets.first {
            selectedPresetId = first.id
            customTime = first.time
        } else {
            selectedPresetId = "custom"
            let nowComps = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(3600))
            customTime = CodexResumeTime(hour: nowComps.hour ?? 1, minute: nowComps.minute ?? 0)
        }
    }

    private func resolvedTime(presetId: String, custom: CodexResumeTime) -> CodexResumeTime {
        if let matched = presets.first(where: { $0.id == presetId }) {
            return matched.time
        }
        return custom
    }

    private func nextLabel(for time: CodexResumeTime) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let nowMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let targetMinutes = time.hour * 60 + time.minute
        return targetMinutes > nowMinutes ? L("今天 %@", time.hhmm) : L("明天 %@", time.hhmm)
    }

    private func relativeTimeLabel(_ epoch: Int) -> String {
        guard epoch > 0 else { return L("最近") }
        let delta = max(0, Int(Date().timeIntervalSince1970) - epoch)
        if delta < 60 { return L("刚刚") }
        if delta < 3600 { return L("%@分钟前", "\(delta / 60)") }
        if delta < 86400 { return L("%@小时前", "\(delta / 3600)") }
        return Fmt.resetStamp(epoch)
    }
}
