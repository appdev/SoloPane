#if !OPENUU_APP_STORE
import Combine
import Foundation
import SwiftUI
import UIKit

enum MobileAppVersion {
    static let fallback = "0.15.0"
    /// Non-empty prerelease identifier marks a Beta build and renders the BETA badge.
    /// Set to `""` on stable releases.
    static let prereleaseTag = ""

    static var current: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return fallback
    }

    static var isBeta: Bool {
        !prereleaseTag.isEmpty || current.contains("-")
    }

    static var fullSemVer: String {
        if current.contains("-") || prereleaseTag.isEmpty {
            return current
        }
        return "\(current)-\(prereleaseTag)"
    }

    static var display: String {
        fullSemVer.hasPrefix("v") ? fullSemVer : "v\(fullSemVer)"
    }

    static func parseSemVer(_ raw: String) -> (Int, Int, Int)? {
        parseSemVerFull(raw)?.0
    }

    private static func parseSemVerFull(_ raw: String) -> ((Int, Int, Int), [String])? {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("v") || clean.hasPrefix("V") {
            clean.removeFirst()
        }
        if let plusIdx = clean.firstIndex(of: "+") {
            clean = String(clean[..<plusIdx])
        }
        let coreStr: String
        let preParts: [String]
        if let dashIdx = clean.firstIndex(of: "-") {
            coreStr = String(clean[..<dashIdx])
            let preRaw = String(clean[clean.index(after: dashIdx)...])
            preParts = preRaw.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        } else {
            coreStr = clean
            preParts = []
        }
        let parts = coreStr.split(separator: ".")
        guard let maj = parts.first.flatMap({ Int($0) }) else { return nil }
        let min = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        let pat = parts.count > 2 ? (Int(parts[2]) ?? 0) : 0
        return ((maj, min, pat), preParts)
    }

    static func compareSemVer(_ a: String, _ b: String) -> Int? {
        guard let (ac, ap) = parseSemVerFull(a), let (bc, bp) = parseSemVerFull(b) else { return nil }
        if ac.0 != bc.0 { return ac.0 - bc.0 }
        if ac.1 != bc.1 { return ac.1 - bc.1 }
        if ac.2 != bc.2 { return ac.2 - bc.2 }
        if ap.isEmpty && bp.isEmpty { return 0 }
        if ap.isEmpty { return 1 }
        if bp.isEmpty { return -1 }
        let n = max(ap.count, bp.count)
        for i in 0..<n {
            if i >= ap.count { return -1 }
            if i >= bp.count { return 1 }
            let ai = ap[i], bi = bp[i]
            if ai == bi { continue }
            if let an = Int(ai), let bn = Int(bi) { return an - bn }
            if Int(ai) != nil { return -1 }
            if Int(bi) != nil { return 1 }
            return ai < bi ? -1 : 1
        }
        return 0
    }

    static func isNewer(current: String, latest: String) -> Bool {
        (compareSemVer(latest, current) ?? 0) > 0
    }
}

enum MobileUpdateChannel: String, CaseIterable, Identifiable {
    case stable = "stable"
    case beta = "beta"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .stable: return L10n.t("upd.channel.stable")
        case .beta: return L10n.t("upd.channel.beta")
        }
    }
}

enum MobileUpdatePolicy: String, CaseIterable, Identifiable {
    case launchAndDaily = "launch_and_daily"
    case dailyOnly = "daily"
    case manualOnly = "manual"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .launchAndDaily: return L10n.t("upd.policy.launch_daily")
        case .dailyOnly: return L10n.t("upd.policy.daily")
        case .manualOnly: return L10n.t("upd.policy.manual")
        }
    }
}

struct MobileReleaseInfo: Equatable {
    let hasUpdate: Bool
    let isPrerelease: Bool
    let currentVersion: String
    let latestVersion: String
    let tagName: String
    let title: String
    let releaseNotes: String
    let publishedAt: String
    let htmlURL: String
    let assetName: String
    let downloadURL: String
    let assetSizeBytes: Int64

    var formattedSize: String {
        guard assetSizeBytes > 0 else { return "" }
        return String(format: "%.1f MB", Double(assetSizeBytes) / 1_048_576.0)
    }

    var formattedDate: String {
        guard !publishedAt.isEmpty else { return "" }
        return String(publishedAt.prefix(10))
    }
}

private struct GithubReleaseResp: Decodable {
    let tag_name: String?
    let name: String?
    let body: String?
    let html_url: String?
    let published_at: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [GithubAssetResp]?
}

private struct GithubAssetResp: Decodable {
    let name: String?
    let size: Int64?
    let browser_download_url: String?
}

@MainActor
final class MobileAppUpdater: ObservableObject {
    static let githubLatestAPI = "https://api.github.com/repos/appdev/SoloPane/releases/latest"
    static let githubReleasesListAPI = "https://api.github.com/repos/appdev/SoloPane/releases?per_page=15"
    static let githubReleasesPage = "https://github.com/appdev/SoloPane/releases/latest"

    private enum PrefKey {
        static let policy = "openuu.ios.updater.policy"
        static let channel = "openuu.ios.updater.channel"
        static let lastCheckEpoch = "openuu.ios.updater.lastCheckEpoch"
        static let skippedVersion = "openuu.ios.updater.skippedVersion"
    }

    @Published var policy: MobileUpdatePolicy = MobileUpdatePolicy(
        rawValue: UserDefaults.standard.string(forKey: PrefKey.policy) ?? ""
    ) ?? .manualOnly {
        didSet {
            UserDefaults.standard.set(policy.rawValue, forKey: PrefKey.policy)
        }
    }

    @Published var channel: MobileUpdateChannel = MobileUpdateChannel(
        rawValue: UserDefaults.standard.string(forKey: PrefKey.channel) ?? ""
    ) ?? .stable {
        didSet {
            guard oldValue != channel else { return }
            UserDefaults.standard.set(channel.rawValue, forKey: PrefKey.channel)
            releaseInfo = nil
            lastCheckErrorMessage = nil
            refreshLastCheckLabel()
            Task { await checkForUpdates(manual: false, suppressPopup: true) }
        }
    }

    @Published var isChecking: Bool = false
    @Published var releaseInfo: MobileReleaseInfo?
    @Published var statusSummary: String = L10n.t("upd.status.not_checked")
    @Published var showingUpdateSheet: Bool = false

    private var lastCheckErrorMessage: String?

    var onLog: ((String) -> Void)?
    private var dailyTask: Task<Void, Never>?
    private var langObserver: Any?

    var hasAvailableUpdate: Bool {
        releaseInfo?.hasUpdate == true
    }

    init() {
        refreshLastCheckLabel()
        langObserver = NotificationCenter.default.addObserver(
            forName: .openuuLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLocalizedStatus()
            }
        }
    }

    func refreshLocalizedStatus() {
        if isChecking {
            statusSummary = L10n.t("upd.status.checking")
            return
        }
        if let info = releaseInfo {
            statusSummary = info.hasUpdate
                ? L10n.f("upd.status.found", info.tagName)
                : L10n.f("upd.status.latest", MobileAppVersion.display)
            return
        }
        if let err = lastCheckErrorMessage {
            statusSummary = L10n.f("upd.status.failed", L10n.translateCoreMessage(err))
            return
        }
        refreshLastCheckLabel()
    }

    deinit {
        dailyTask?.cancel()
    }

    func startScheduledChecks() {
        dailyTask?.cancel()
        dailyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2200))
            guard let self, !Task.isCancelled else { return }
            self.runScheduledCheckIfDue(isLaunch: true)

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(6 * 3600))
                guard !Task.isCancelled else { break }
                self.runScheduledCheckIfDue(isLaunch: false)
            }
        }
    }

    private func runScheduledCheckIfDue(isLaunch: Bool) {
        switch policy {
        case .manualOnly:
            return
        case .launchAndDaily:
            if isLaunch || isDailyDue() {
                Task { await checkForUpdates(manual: false) }
            }
        case .dailyOnly:
            if isDailyDue() {
                Task { await checkForUpdates(manual: false) }
            }
        }
    }

    private func isDailyDue() -> Bool {
        let last = UserDefaults.standard.double(forKey: PrefKey.lastCheckEpoch)
        if last <= 0 { return true }
        return (Date().timeIntervalSince1970 - last) >= 24 * 3600
    }

    private func refreshLastCheckLabel() {
        let last = UserDefaults.standard.double(forKey: PrefKey.lastCheckEpoch)
        guard last > 0 else {
            statusSummary = L10n.f("upd.status.current", MobileAppVersion.display)
            return
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        statusSummary = L10n.f("upd.status.last_checked", fmt.string(from: Date(timeIntervalSince1970: last)))
    }

    func skipCurrentAvailableVersion() {
        guard let ver = releaseInfo?.latestVersion, !ver.isEmpty else { return }
        UserDefaults.standard.set(ver, forKey: PrefKey.skippedVersion)
        showingUpdateSheet = false
        onLog?(L10n.f("vm.log_upd_skipped", ver))
    }

    func checkForUpdates(manual: Bool, suppressPopup: Bool = false) async {
        guard !isChecking else { return }
        isChecking = true
        lastCheckErrorMessage = nil
        if manual {
            statusSummary = L10n.t("upd.status.checking")
        }
        defer { isChecking = false }

        let activeChannel = channel
        func fail(_ lastError: String) {
            guard manual else { return }
            lastCheckErrorMessage = lastError
            statusSummary = L10n.f("upd.status.failed", L10n.translateCoreMessage(lastError))
        }

        let endpoint = activeChannel == .beta ? Self.githubReleasesListAPI : Self.githubLatestAPI
        guard let url = URL(string: endpoint) else { return fail(L10n.t("upd.err.unreachable")) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6.5)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("OpenUU-iOS/\(MobileAppVersion.current)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return fail(L10n.t("upd.err.http"))
            }
            let dto: GithubReleaseResp?
            if activeChannel == .beta {
                let list = try JSONDecoder().decode([GithubReleaseResp].self, from: data)
                dto = Self.selectBestRelease(from: list, channel: activeChannel)
            } else {
                let single = try JSONDecoder().decode(GithubReleaseResp.self, from: data)
                dto = (single.draft == true) ? nil : single
            }
            guard let dto,
                  let rawTag = dto.tag_name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTag.isEmpty else {
                return fail(L10n.t("upd.err.unreachable"))
            }

            let curVer = MobileAppVersion.fullSemVer
            let latestClean = rawTag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            let newer = MobileAppVersion.isNewer(current: curVer, latest: rawTag)
            let isPre = (dto.prerelease == true) || rawTag.contains("-")
            let asset = (dto.assets ?? []).first {
                ($0.name ?? "").lowercased().hasSuffix(".ipa") && ($0.browser_download_url?.isEmpty == false)
            }

            let primaryDL = asset?.browser_download_url ?? ""
            let info = MobileReleaseInfo(
                hasUpdate: newer && !primaryDL.isEmpty,
                isPrerelease: isPre,
                currentVersion: curVer,
                latestVersion: latestClean,
                tagName: rawTag.hasPrefix("v") ? rawTag : "v\(rawTag)",
                title: (dto.name?.isEmpty == false ? dto.name! : "SoloPane \(rawTag)"),
                releaseNotes: (dto.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                publishedAt: dto.published_at ?? "",
                htmlURL: (dto.html_url?.isEmpty == false ? dto.html_url! : Self.githubReleasesPage),
                assetName: asset?.name ?? "",
                downloadURL: primaryDL,
                assetSizeBytes: asset?.size ?? 0
            )

            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: PrefKey.lastCheckEpoch)
            self.releaseInfo = info

            if info.hasUpdate {
                statusSummary = L10n.f("upd.status.found", info.tagName)
                onLog?(L10n.f("upd.status.found", info.tagName))
                let skipped = UserDefaults.standard.string(forKey: PrefKey.skippedVersion) ?? ""
                if !suppressPopup && (manual || skipped != info.latestVersion) {
                    showingUpdateSheet = true
                }
            } else {
                statusSummary = L10n.f("upd.status.latest", MobileAppVersion.display)
                if manual && !suppressPopup {
                    showingUpdateSheet = true
                }
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private static func selectBestRelease(from list: [GithubReleaseResp], channel: MobileUpdateChannel) -> GithubReleaseResp? {
        var best: GithubReleaseResp?
        for item in list {
            if item.draft == true { continue }
            guard let tag = item.tag_name?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else { continue }
            if channel == .stable && item.prerelease == true { continue }
            if let cur = best, let curTag = cur.tag_name {
                if (MobileAppVersion.compareSemVer(tag, curTag) ?? 0) > 0 {
                    best = item
                }
            } else {
                best = item
            }
        }
        return best
    }

    func triggerOneClickDownloadIPA() {
        let target = (releaseInfo?.downloadURL.isEmpty == false)
            ? releaseInfo!.downloadURL
            : (releaseInfo?.htmlURL ?? Self.githubReleasesPage)
        if let url = URL(string: target) {
            UIApplication.shared.open(url)
        }
    }

    func triggerSideStoreInstall() {
        guard let dl = releaseInfo?.downloadURL, !dl.isEmpty,
              let encoded = dl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let sideURL = URL(string: "sidestore://install?url=\(encoded)") else {
            triggerOneClickDownloadIPA()
            return
        }
        UIApplication.shared.open(sideURL) { ok in
            if !ok {
                self.triggerOneClickDownloadIPA()
            }
        }
    }
}

struct MobileBetaVersionTag: View {
    var compact: Bool = false

    var body: some View {
        Text("BETA")
            .font(.system(size: compact ? 8.5 : 9.5, weight: .heavy, design: .monospaced))
            .tracking(0.5)
            .foregroundStyle(OpenUUTheme.warning)
            .padding(.horizontal, compact ? 5 : 6)
            .padding(.vertical, compact ? 1.5 : 2)
            .background(OpenUUTheme.warning.opacity(0.16), in: Capsule())
            .overlay(
                Capsule()
                    .stroke(OpenUUTheme.warning.opacity(0.45), lineWidth: 0.75)
            )
            .fixedSize()
    }
}

struct MobileUpdateSheet: View {
    @ObservedObject var updater: MobileAppUpdater
    @ObservedObject private var lang = AppLanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let info = updater.releaseInfo
        let hasUpdate = info?.hasUpdate == true

        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    if UIImage(named: "BrandIcon") != nil {
                        Image("BrandIcon")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        Image(systemName: "arrow.down.app.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(OpenUUTheme.textPrimary)
                            .frame(width: 44, height: 44)
                            .background(OpenUUTheme.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(hasUpdate ? L10n.f("upd.sheet.found", info?.tagName ?? "") : L10n.t("upd.sheet.latest"))
                                .font(.system(size: 17, weight: .bold))
                                .foregroundStyle(OpenUUTheme.textPrimary)
                            if MobileAppVersion.isBeta {
                                MobileBetaVersionTag(compact: true)
                            }
                        }

                        let meta = [
                            L10n.f("upd.status.current", MobileAppVersion.display),
                            info?.isPrerelease == true ? "[\(L10n.t("upd.sheet.beta_badge"))]" : nil,
                            info?.formattedDate.isEmpty == false ? info!.formattedDate : nil,
                            info?.formattedSize.isEmpty == false ? info!.formattedSize : nil,
                        ].compactMap { $0 }.joined(separator: " · ")
                        Text(meta)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(OpenUUTheme.textSecondary)
                    }
                    Spacer()
                }

                Text(L10n.t("upd.sheet.notes_title"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(OpenUUTheme.textSecondary)

                ScrollView {
                    MobileMarkdownReleaseNotesView(
                        markdown: (info?.releaseNotes.isEmpty == false)
                            ? info!.releaseNotes
                            : L10n.t("upd.sheet.no_notes")
                    )
                    .padding(12)
                }
                .background(OpenUUTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(OpenUUTheme.hairline, lineWidth: 0.5)
                )

                if hasUpdate {
                    VStack(spacing: 9) {
                        Button {
                            updater.triggerOneClickDownloadIPA()
                        } label: {
                            Label(L10n.f("upd.sheet.download", ".ipa"), systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(OpenUUTheme.background)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(OpenUUTheme.primaryCTA, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 10) {
                            Button {
                                updater.triggerSideStoreInstall()
                            } label: {
                                Text(L10n.f("upd.sheet.install_via", "SideStore"))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(OpenUUTheme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(OpenUUTheme.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(OpenUUTheme.hairline, lineWidth: 0.5)
                                    )
                            }
                            .buttonStyle(.plain)

                            Button {
                                updater.skipCurrentAvailableVersion()
                            } label: {
                                Text(L10n.t("upd.sheet.skip"))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(OpenUUTheme.textSecondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(OpenUUTheme.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(OpenUUTheme.hairline, lineWidth: 0.5)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Button {
                        Task { await updater.checkForUpdates(manual: true) }
                    } label: {
                        Text(updater.isChecking ? L10n.t("settings.checking") : L10n.t("upd.sheet.recheck"))
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(OpenUUTheme.background)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(OpenUUTheme.primaryCTA, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(updater.isChecking)
                }
            }
            .padding(18)
            .background(OpenUUTheme.background.ignoresSafeArea())
            .navigationTitle(L10n.t("upd.sheet.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let url = URL(string: info?.htmlURL ?? MobileAppUpdater.githubReleasesPage) {
                        Link("GitHub", destination: url)
                            .font(.subheadline)
                            .foregroundStyle(OpenUUTheme.textSecondary)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("btn.close")) { dismiss() }
                        .foregroundStyle(OpenUUTheme.textPrimary)
                }
            }
        }
    }
}

// ============================================================================
// Structured GitHub-Flavored Markdown Renderer for Release Notes (iOS)
// ============================================================================

private enum MobileMarkdownBlock: Identifiable {
    case heading(id: Int, level: Int, text: String)
    case divider(id: Int)
    case codeBlock(id: Int, language: String, code: String)
    case blockquote(id: Int, text: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case listItem(id: Int, level: Int, marker: String, text: String)
    case paragraph(id: Int, text: String)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .divider(let id),
             .codeBlock(let id, _, _),
             .blockquote(let id, _),
             .table(let id, _, _),
             .listItem(let id, _, _, _),
             .paragraph(let id, _):
            return id
        }
    }
}

struct MobileMarkdownReleaseNotesView: View {
    let markdown: String

    var body: some View {
        let blocks = Self.parseBlocks(markdown)
        VStack(alignment: .leading, spacing: 9) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let text):
                    VStack(alignment: .leading, spacing: 4) {
                        Self.inlineText(
                            text,
                            baseFont: .system(
                                size: level == 1 ? 16.5 : (level == 2 ? 15 : (level == 3 ? 14 : 13.2)),
                                weight: .bold
                            )
                        )
                        .foregroundStyle(OpenUUTheme.textPrimary)
                        if level <= 2 {
                            Rectangle()
                                .fill(OpenUUTheme.hairline)
                                .frame(height: 0.5)
                        }
                    }
                    .padding(.top, level <= 2 ? 4 : 2)

                case .divider:
                    Rectangle()
                        .fill(OpenUUTheme.hairline)
                        .frame(height: 0.5)
                        .padding(.vertical, 3)

                case .codeBlock(_, let lang, let code):
                    VStack(alignment: .leading, spacing: 5) {
                        if !lang.isEmpty {
                            Text(lang)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(OpenUUTheme.textSecondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(OpenUUTheme.textPrimary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(OpenUUTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(OpenUUTheme.hairline, lineWidth: 0.5)
                    )

                case .blockquote(_, let text):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(OpenUUTheme.primaryCTA)
                            .frame(width: 3)
                        Self.inlineText(text, baseFont: .system(size: 12.5))
                            .foregroundStyle(OpenUUTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(OpenUUTheme.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                case .table(_, let headers, let rows):
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(spacing: 0) {
                            HStack(alignment: .top, spacing: 10) {
                                ForEach(headers.indices, id: \.self) { col in
                                    Self.inlineText(headers[col], baseFont: .system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(OpenUUTheme.textPrimary)
                                        .frame(width: 145, alignment: .leading)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(OpenUUTheme.background.opacity(0.7))

                            ForEach(rows.indices, id: \.self) { rIdx in
                                Rectangle().fill(OpenUUTheme.hairline).frame(height: 0.5)
                                let row = rows[rIdx]
                                HStack(alignment: .top, spacing: 10) {
                                    ForEach(headers.indices, id: \.self) { col in
                                        let cell = col < row.count ? row[col] : ""
                                        Self.inlineText(cell, baseFont: .system(size: 11.5))
                                            .foregroundStyle(OpenUUTheme.textPrimary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(width: 145, alignment: .leading)
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(OpenUUTheme.hairline, lineWidth: 0.5)
                        )
                    }

                case .listItem(_, let level, let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker)
                            .font(.system(size: 12.5, weight: .semibold, design: marker.hasSuffix(".") ? .monospaced : .default))
                            .foregroundStyle(OpenUUTheme.textSecondary)
                            .frame(minWidth: marker.hasSuffix(".") ? 18 : 10, alignment: .trailing)
                        Self.inlineText(text, baseFont: .system(size: 13))
                            .foregroundStyle(OpenUUTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(level) * 14)

                case .paragraph(_, let text):
                    Self.inlineText(text, baseFont: .system(size: 13))
                        .foregroundStyle(OpenUUTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func inlineText(_ raw: String, baseFont: Font) -> Text {
        if var attr = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            for run in attr.runs {
                if run.inlinePresentationIntent?.contains(.code) == true {
                    attr[run.range].font = .system(size: 12, weight: .medium, design: .monospaced)
                    attr[run.range].backgroundColor = Color.white.opacity(0.1)
                }
            }
            return Text(attr).font(baseFont)
        }
        return Text(raw).font(baseFont)
    }

    private static func parseBlocks(_ source: String) -> [MobileMarkdownBlock] {
        let lines = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var out: [MobileMarkdownBlock] = []
        var nextID = 1
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    let cl = lines[i]
                    if cl.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(cl)
                    i += 1
                }
                out.append(.codeBlock(id: nextID, language: lang, code: codeLines.joined(separator: "\n")))
                nextID += 1
                continue
            }

            if (trimmed.hasPrefix("---") || trimmed.hasPrefix("***") || trimmed.hasPrefix("___")),
               trimmed.allSatisfy({ $0 == "-" || $0 == "*" || $0 == "_" || $0 == " " }),
               trimmed.filter({ $0 != " " }).count >= 3 {
                out.append(.divider(id: nextID))
                nextID += 1
                i += 1
                continue
            }

            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                let rest = trimmed.dropFirst(hashes.count)
                if hashes.count <= 6, rest.first == " " {
                    out.append(.heading(
                        id: nextID,
                        level: min(4, hashes.count),
                        text: rest.trimmingCharacters(in: .whitespaces)
                    ))
                    nextID += 1
                    i += 1
                    continue
                }
            }

            if trimmed.hasPrefix("|"), i + 1 < lines.count {
                let sepTrim = lines[i + 1].trimmingCharacters(in: .whitespaces)
                if sepTrim.hasPrefix("|") && sepTrim.contains("-") &&
                   sepTrim.allSatisfy({ "|:- \t".contains($0) }) {
                    let headers = parseTableRow(trimmed)
                    var rows: [[String]] = []
                    i += 2
                    while i < lines.count {
                        let rl = lines[i].trimmingCharacters(in: .whitespaces)
                        guard rl.hasPrefix("|") else { break }
                        rows.append(parseTableRow(rl))
                        i += 1
                    }
                    if !headers.isEmpty {
                        out.append(.table(id: nextID, headers: headers, rows: rows))
                        nextID += 1
                        continue
                    }
                }
            }

            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let ql = lines[i].trimmingCharacters(in: .whitespaces)
                    guard ql.hasPrefix(">") else { break }
                    let body = ql.dropFirst().trimmingCharacters(in: .whitespaces)
                    if !body.isEmpty {
                        quoteLines.append(body)
                    }
                    i += 1
                }
                if !quoteLines.isEmpty {
                    out.append(.blockquote(id: nextID, text: quoteLines.joined(separator: "\n")))
                    nextID += 1
                }
                continue
            }

            if let listMatch = parseListLine(line) {
                out.append(.listItem(
                    id: nextID,
                    level: listMatch.level,
                    marker: listMatch.marker,
                    text: listMatch.text
                ))
                nextID += 1
                i += 1
                continue
            }

            var paraLines: [String] = [trimmed]
            i += 1
            while i < lines.count {
                let nl = lines[i]
                let nt = nl.trimmingCharacters(in: .whitespaces)
                if nt.isEmpty || nt.hasPrefix("#") || nt.hasPrefix("```") ||
                   nt.hasPrefix(">") || nt.hasPrefix("|") || nt.hasPrefix("---") ||
                   parseListLine(nl) != nil {
                    break
                }
                paraLines.append(nt)
                i += 1
            }
            out.append(.paragraph(id: nextID, text: paraLines.joined(separator: " ")))
            nextID += 1
        }

        return out
    }

    private static func parseTableRow(_ row: String) -> [String] {
        var s = row.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseListLine(_ rawLine: String) -> (level: Int, marker: String, text: String)? {
        var leadingSpaces = 0
        for ch in rawLine {
            if ch == " " { leadingSpaces += 1 }
            else if ch == "\t" { leadingSpaces += 2 }
            else { break }
        }
        let level = min(3, leadingSpaces / 2)
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

        for prefix in ["- ", "* ", "+ "] {
            if trimmed.hasPrefix(prefix) {
                let bullet = level == 0 ? "•" : (level == 1 ? "◦" : "▪")
                return (level, bullet, String(trimmed.dropFirst(prefix.count)))
            }
        }

        let digits = trimmed.prefix(while: \.isNumber)
        if !digits.isEmpty {
            let afterDigits = trimmed.dropFirst(digits.count)
            if afterDigits.hasPrefix(". ") {
                return (level, "\(digits).", String(afterDigits.dropFirst(2)))
            }
        }
        return nil
    }
}
#endif
