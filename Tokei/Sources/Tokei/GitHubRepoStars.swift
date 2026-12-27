import AppKit
import Foundation
import SwiftUI
import TokeiUpdateSecurity

/// GitHub 仓库 Star 数缓存与安装后引导状态。
/// 只读公开的 `api.github.com/repos/<owner>/<name>`，受 `AppPreferences.githubStarsEnabled` 守门；
/// 跳转经 `UpdateSecurity.isAllowedMetadataURL` 校验，不带任何个人或用量数据。
final class GitHubStarStore: NSObject, ObservableObject, URLSessionTaskDelegate {
    static let shared = GitHubStarStore()
    static var repoURL: URL { URL(string: "https://github.com/\(Updater.updateRepo)")! }

    @Published private(set) var starCount: Int?
    @Published private(set) var lastUpdatedAt: Date?
    @Published private(set) var showsNudge: Bool = false
    @Published private(set) var nudgeThanks: Bool = false

    private var inFlight = false
    private var activeTask: URLSessionDataTask?
    private var previewMode = false
    private var previewEnabledOverride: Bool?
    private var thanksHideWorkItem: DispatchWorkItem?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    override init() {
        super.init()
        reloadFromDefaults()
    }

    private func reloadFromDefaults(now: Date = Date()) {
        let defaults = UserDefaults.standard
        let cachedCount = defaults.value(for: AppPreferences.githubStarsCount)
        starCount = cachedCount >= 0 ? cachedCount : nil
        let cachedUpdated = defaults.value(for: AppPreferences.githubStarsUpdatedAt)
        lastUpdatedAt = cachedUpdated > 0 ? Date(timeIntervalSince1970: cachedUpdated) : nil
        showsNudge = RepoStarPolicy.shouldShowPrompt(state: loadPromptState(), now: now)
    }

    private func loadPromptState() -> RepoStarPolicy.PromptState {
        let defaults = UserDefaults.standard
        return RepoStarPolicy.PromptState(
            firstSeenAt: defaults.value(for: AppPreferences.starPromptFirstSeenAt),
            panelOpenCount: defaults.value(for: AppPreferences.starPromptOpenCount),
            completed: defaults.value(for: AppPreferences.starPromptCompleted),
            snoozeCount: defaults.value(for: AppPreferences.starPromptSnoozeCount),
            snoozedUntil: defaults.value(for: AppPreferences.starPromptSnoozedUntil)
        )
    }

    private func savePromptState(_ state: RepoStarPolicy.PromptState) {
        let defaults = UserDefaults.standard
        defaults.setValue(state.firstSeenAt, for: AppPreferences.starPromptFirstSeenAt)
        defaults.setValue(state.panelOpenCount, for: AppPreferences.starPromptOpenCount)
        defaults.setValue(state.completed, for: AppPreferences.starPromptCompleted)
        defaults.setValue(state.snoozeCount, for: AppPreferences.starPromptSnoozeCount)
        defaults.setValue(state.snoozedUntil, for: AppPreferences.starPromptSnoozedUntil)
    }

    func recordLaunchIfNeeded(now: Date = Date()) {
        guard !RenderMode.offscreen, !previewMode else { return }
        let current = loadPromptState()
        let next = RepoStarPolicy.recordFirstSeen(state: current, now: now)
        if next != current { savePromptState(next) }
        showsNudge = RepoStarPolicy.shouldShowPrompt(state: next, now: now)
    }

    func recordPanelOpen(now: Date = Date()) {
        guard !RenderMode.offscreen, !previewMode else { return }
        let next = RepoStarPolicy.recordPanelOpen(state: loadPromptState(), now: now)
        savePromptState(next)
        showsNudge = RepoStarPolicy.shouldShowPrompt(state: next, now: now)
    }

    func refreshIfNeeded(force: Bool = false, now: Date = Date()) {
        guard !RenderMode.offscreen, !previewMode, !inFlight else { return }
        let defaults = UserDefaults.standard
        let enabled = defaults.value(for: AppPreferences.githubStarsEnabled)
        let lastFetched = defaults.value(for: AppPreferences.githubStarsUpdatedAt)
        guard RepoStarPolicy.shouldRefreshStars(enabled: enabled, lastFetchedAt: lastFetched, now: now, force: force) else {
            return
        }
        guard let url = RepoStarPolicy.repoMetadataAPI(repo: Updater.updateRepo),
              UpdateSecurity.isAllowedMetadataURL(url) else {
            return
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TokenGlass/\(Updater.releaseTag)", forHTTPHeaderField: "User-Agent")
        let etag = defaults.value(for: AppPreferences.githubStarsETag)
        if !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        inFlight = true
        let task = session.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            self.inFlight = false
            self.activeTask = nil
            // 请求途中用户关掉了开关：直接忽略返回。
            guard UserDefaults.standard.value(for: AppPreferences.githubStarsEnabled) else { return }
            guard let http = response as? HTTPURLResponse,
                  let landed = http.url, UpdateSecurity.isAllowedMetadataURL(landed) else {
                return
            }
            let finishedAt = Date()
            if http.statusCode == 304 {
                // 未变化：只续期检查时间戳，保留缓存数字与 ETag。
                UserDefaults.standard.setValue(finishedAt.timeIntervalSince1970, for: AppPreferences.githubStarsUpdatedAt)
                self.lastUpdatedAt = finishedAt
                return
            }
            guard (200...299).contains(http.statusCode),
                  let data,
                  let count = RepoStarPolicy.parseStarCount(from: data) else {
                return
            }
            let storeDefaults = UserDefaults.standard
            storeDefaults.setValue(count, for: AppPreferences.githubStarsCount)
            storeDefaults.setValue(finishedAt.timeIntervalSince1970, for: AppPreferences.githubStarsUpdatedAt)
            if let nextETag = http.value(forHTTPHeaderField: "ETag"), !nextETag.isEmpty {
                storeDefaults.setValue(nextETag, for: AppPreferences.githubStarsETag)
            }
            self.starCount = count
            self.lastUpdatedAt = finishedAt
        }
        activeTask = task
        task.resume()
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled {
            activeTask?.cancel()
            activeTask = nil
            inFlight = false
            return
        }
        reloadFromDefaults()
        refreshIfNeeded(force: true)
    }

    func openRepository(fromNudge: Bool) {
        if !previewMode {
            NSWorkspace.shared.open(Self.repoURL)
        }
        guard fromNudge else { return }
        thanksHideWorkItem?.cancel()
        if !RenderMode.offscreen && !previewMode {
            savePromptState(RepoStarPolicy.markCompleted(state: loadPromptState()))
        }
        withAnimation(Motion.page) {
            nudgeThanks = true
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(Motion.page) {
                self.showsNudge = false
                self.nudgeThanks = false
            }
        }
        thanksHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    func snoozeNudge(now: Date = Date()) {
        if !RenderMode.offscreen && !previewMode {
            savePromptState(RepoStarPolicy.markSnoozed(state: loadPromptState(), now: now))
        }
        withAnimation(Motion.page) {
            showsNudge = false
            nudgeThanks = false
        }
    }

    func dismissNudgePermanently() {
        if !RenderMode.offscreen && !previewMode {
            savePromptState(RepoStarPolicy.markCompleted(state: loadPromptState()))
        }
        withAnimation(Motion.page) {
            showsNudge = false
            nudgeThanks = false
        }
    }

    /// 离屏截图专用：不联网、不写 `UserDefaults`。
    func usePreview(starCount: Int?, showNudge: Bool) {
        previewMode = true
        previewEnabledOverride = starCount != nil
        self.starCount = starCount
        lastUpdatedAt = starCount != nil ? Date() : nil
        showsNudge = showNudge
        nudgeThanks = false
    }

    func previewOverrideEnabled() -> Bool? {
        previewMode ? previewEnabledOverride : nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let allowed = request.url.map { UpdateSecurity.isAllowedMetadataURL($0) } ?? false
        completionHandler(allowed ? request : nil)
    }
}

struct GitHubIcon: View {
    var size: CGFloat = 16
    private static let icon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "github-mark", withExtension: "png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = true
        return img
    }()
    var body: some View {
        if let img = Self.icon {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "link")
                .font(.system(size: size * 0.7, weight: .bold))
        }
    }
}

private enum StarPalette {
    static let gold = Color(light: Color(hex: 0xC98A12), dark: Color(hex: 0xF5B942))
    static let goldSoft = Color(light: Color(hex: 0xF5B942, alpha: 0.18), dark: Color(hex: 0xF5B942, alpha: 0.16))
    static let goldBorder = Color(light: Color(hex: 0xC98A12, alpha: 0.28), dark: Color(hex: 0xF5B942, alpha: 0.30))
    static let ctaGradient = LinearGradient(
        colors: [Color(hex: 0xF8C85A), Color(hex: 0xE5A324)],
        startPoint: .top,
        endPoint: .bottom
    )
    static let ctaInk = Color(hex: 0x261A05)
}

/// 设置页右上角 GitHub Star 胶囊：开启且已有数字时为分体双段 `GitHub | ★ 128`，否则回退原 `GitHub` 按钮。
struct GitHubStarCapsuleButton: View {
    let starCount: Int?
    let starsEnabled: Bool
    let lastUpdatedAt: Date?
    let action: () -> Void

    @State private var hovered = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var tooltipText: String {
        guard starsEnabled, let count = starCount else {
            return L("%@ · 点击前往 GitHub", Updater.updateRepo)
        }
        let formatted = RepoStarPolicy.formatStarCount(count)
        if let updated = lastUpdatedAt {
            return L("%@ · %@ Stars · 更新于 %@ · 点击前往 GitHub",
                     Updater.updateRepo, formatted, Self.timeFormatter.string(from: updated))
        }
        return L("%@ · %@ Stars · 点击前往 GitHub", Updater.updateRepo, formatted)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                HStack(spacing: 4.5) {
                    GitHubIcon(size: 12)
                    Text("GitHub")
                        .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                }
                .foregroundStyle(hovered ? Theme.tPrimary : Theme.tSecondary)

                if starsEnabled, let count = starCount {
                    Rectangle()
                        .fill(Theme.separator)
                        .frame(width: 0.75, height: 11)
                    HStack(spacing: 3) {
                        Image(systemName: "star.fill")
                            .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                            .foregroundStyle(StarPalette.gold)
                        Text(RepoStarPolicy.formatStarCount(count))
                            .font(.num(Theme.fontSize(10.5), .semibold))
                            .foregroundStyle(Theme.tPrimary)
                    }
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(hovered ? Theme.controlFillStrong : Theme.controlFill))
            .overlay(Capsule().strokeBorder(Theme.separator.opacity(0.75), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(Motion.hover) { hovered = inside }
        }
        .tip(tooltipText)
        .accessibilityLabel(tooltipText)
    }
}

/// 总览页底部轻量 Star 引导卡（方案 A）：与面板同材质液态玻璃 + 柔和暖金色点缀。
struct OverviewStarNudgeCard: View {
    @ObservedObject var starStore: GitHubStarStore
    @AppStorage(AppPreferences.githubStarsEnabled.name) private var githubStarsEnabled = AppPreferences.githubStarsEnabled.defaultValue
    @Environment(\.maskPersonalInfo) private var capturing

    private var effectiveStarsEnabled: Bool {
        starStore.previewOverrideEnabled() ?? githubStarsEnabled
    }

    private var subtitleText: String {
        if effectiveStarsEnabled, let count = starStore.starCount, count > 0 {
            return L("免费开源工具 · 已有 %@ 位开发者点亮 Star", RepoStarPolicy.formatStarCount(count))
        }
        return L("免费开源工具 · 顺手点颗 Star，能帮到更多人")
    }

    var body: some View {
        if !capturing && (starStore.showsNudge || starStore.nudgeThanks) {
            Group {
                if starStore.nudgeThanks {
                    thanksContent
                } else {
                    promptContent
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                LinearGradient(
                    colors: [Color(hex: 0xF5B942, alpha: 0.13), Color.clear],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            )
            .glassCard()
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .strokeBorder(StarPalette.goldBorder, lineWidth: 1)
            )
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private var thanksContent: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Theme.okGreen.opacity(0.18))
                    .frame(width: 24, height: 24)
                Image(systemName: "checkmark")
                    .font(.system(size: Theme.fontSize(11), weight: .bold))
                    .foregroundStyle(Theme.okGreen)
            }
            VStack(alignment: .leading, spacing: 1.5) {
                Text(L("感谢支持 ✦"))
                    .ink(12, Theme.tPrimary, weight: .semibold)
                Text(L("这张提示不会再出现"))
                    .ink(9.8, Theme.tSecondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var promptContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(StarPalette.goldSoft)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(StarPalette.goldBorder, lineWidth: 0.75)
                        )
                        .frame(width: 28, height: 28)
                    Image(systemName: "star.fill")
                        .font(.system(size: Theme.fontSize(13), weight: .semibold))
                        .foregroundStyle(StarPalette.gold)
                }
                .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L("TokenGlass 用着顺手吗？"))
                        .ink(12.5, Theme.tPrimary, weight: .semibold)
                    Text(subtitleText)
                        .ink(10.2, Theme.tSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    starStore.dismissNudgePermanently()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: Theme.fontSize(9.5), weight: .semibold))
                        .foregroundStyle(Theme.tTertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .iconTip(L("关闭"))
            }

            HStack(spacing: 8) {
                Button {
                    starStore.openRepository(fromNudge: true)
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: "star.fill")
                            .font(.system(size: Theme.fontSize(9.5), weight: .bold))
                        Text(L("去 GitHub 点亮"))
                            .font(.system(size: Theme.fontSize(11), weight: .bold))
                    }
                    .foregroundStyle(StarPalette.ctaInk)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(Capsule().fill(StarPalette.ctaGradient))
                    .shadow(color: Color(hex: 0xE5A324, alpha: 0.28), radius: 5, y: 2)
                }
                .buttonStyle(.plain)

                Button {
                    starStore.snoozeNudge()
                } label: {
                    Text(L("稍后再说"))
                        .font(.system(size: Theme.fontSize(10.5), weight: .medium))
                        .foregroundStyle(Theme.tSecondary)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 38)
        }
    }
}
