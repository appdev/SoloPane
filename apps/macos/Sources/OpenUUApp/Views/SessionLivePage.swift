import AppKit
import SwiftUI

/// The connected part of a device page: remote displays, open windows and running apps.
struct SessionLivePage: View {
    @ObservedObject var session: RemotePeerSession
    var onToast: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle(L10n.t("session.full_desktop"))
                RemoteDesktopPicker(session: session)
            }
            openWindowsSection
            runningAppsSection
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: Open windows

    @ViewBuilder
    private var openWindowsSection: some View {
        // Desktop windows have their own controls above.
        let panes = session.openPanes.filter { !$0.isFullDesktop }
        if !panes.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle(L10n.f("session.open_windows_title", panes.count))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 8)], spacing: 8) {
                    ForEach(panes) { openWindowRow($0) }
                }
            }
        }
    }

    private func openWindowRow(_ pane: OpenPaneItem) -> some View {
        HStack(spacing: 0) {
            Button {
                session.focusWindows(subKey: pane.id, fallbackAppName: pane.appName)
            } label: {
                HStack(spacing: 8) {
                    AppIcon(image: pane.bundleID.flatMap { session.compositedIcons[$0] }, size: 20)
                    Text(pane.title)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 10)
                .frame(height: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(pane.title)

            CloseButton(size: 28, label: L10n.f("session.close_window_a11y", pane.title)) {
                session.closeWindows(subKey: pane.id)
            }
            .padding(.trailing, 5)
        }
        .modifier(CardSurface(isOn: false))
    }

    // MARK: Running apps

    private var runningAppsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle(L10n.f("session.running_apps_title", session.runningApps.count))
                Spacer()
                if session.supportsMultiDisplay {
                    HStack(spacing: 6) {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                        Text(L10n.t("session.auto_sync"))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                } else {
                    // An older remote side only answers when asked.
                    Button {
                        session.refreshApps()
                    } label: {
                        Label(L10n.t("session.refresh_apps"), systemImage: "arrow.clockwise")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 28)

            if session.remoteApps.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("session.syncing_apps"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 8)], spacing: 8) {
                    ForEach(session.runningApps) { app in
                        appCard(app).transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: session.runningApps.map(\.id))
            }
        }
    }

    private func appCard(_ app: RemoteAppSummary) -> some View {
        let isOpen = session.openPanes.contains { $0.bundleID == app.bundle_id }
        let subtitle: String
        if isOpen {
            subtitle = L10n.t("session.app_opened")
        } else if session.justOpenedApps.contains(app.id) {
            subtitle = L10n.t("session.app_just_opened")
        } else {
            subtitle = L10n.f("session.app_window_count", Int(app.window_count))
        }
        return Button {
            if isOpen {
                session.focusWindows(subKey: app.bundle_id, fallbackAppName: app.name)
            } else {
                session.openApp(app)
                onToast(app.name)
            }
        } label: {
            HStack(spacing: 10) {
                AppIcon(image: session.compositedIcons[app.bundle_id], size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                        .font(.system(size: 12.5, weight: .medium))
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(isOpen ? Color.accentColor : Color.secondary)
                }
                .lineLimit(1)
                .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(CardSurface(isOn: isOpen))
        .help(app.name)
    }
}

// MARK: - Remote displays

/// Remote monitors drawn to scale. Clicking one opens its window or brings it to the front.
struct RemoteDesktopPicker: View {
    @ObservedObject var session: RemotePeerSession
    @Environment(\.colorScheme) private var colorScheme

    private struct Tile: Identifiable {
        let id: UInt32
        let role: String
        let name: String
        let resolution: String
        let size: CGSize
        let isOpen: Bool
        let isThrottled: Bool
    }

    var body: some View {
        let tiles = makeTiles()
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 20) {
                monitors(tiles)
                status(tiles).frame(minWidth: 190, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 14) {
                monitors(tiles)
                status(tiles)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(colorScheme == .dark ? 0.25 : 0.045))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private func makeTiles() -> [Tile] {
        // An older remote side with one display does not describe it.
        let displays = session.remoteDisplays.isEmpty
            ? [HostDisplayOptionSnapshot(windowID: MultiWindowCaptureManager.fullDesktopWindowID, title: "", locationHint: "主屏")]
            : session.remoteDisplays
        let parsed = displays.map { RemoteDisplayTitle($0.title) }
        let sizes = RemoteDisplayTitle.thumbnailSizes(for: parsed.map(\.pixels))
        return zip(displays, zip(parsed, sizes)).map { display, info in
            Tile(
                id: display.windowID,
                role: L10n.t(display.locationHint == "副屏" ? "display.secondary" : "display.primary"),
                name: info.0.name,
                resolution: info.0.resolution,
                size: info.1,
                isOpen: session.desktopWindow(showing: display.windowID) != nil,
                isThrottled: session.isDisplayThrottled(display.windowID)
            )
        }
    }

    private func monitors(_ tiles: [Tile]) -> some View {
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(tiles) { monitor($0) }
        }
        .fixedSize()
    }

    private func monitor(_ tile: Tile) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let preview = session.displayPreviews.images[tile.id]
        let locked = session.hostLockState.isLockedOrFailing
        let darkBackground = locked || preview != nil
        let badge = !tile.isOpen ? tile.role
            : L10n.f(tile.isThrottled ? "session.display_throttled" : "session.display_viewing", tile.role)
        return Button {
            session.openDisplay(tile.id)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if locked {
                        Image(systemName: "lock.fill").accessibilityHidden(true)
                        Text(L10n.t("session.display_locked"))
                    }
                    Text(badge)
                }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(darkBackground ? Color.white : (tile.isOpen ? Color.accentColor : Color.secondary))
                    .padding(.trailing, tile.isOpen ? 18 : 0)
                Spacer(minLength: 0)
                Text(tile.name.isEmpty ? L10n.t("session.full_desktop") : tile.name)
                    .font(.system(size: 13, weight: .semibold))
                Text(tile.resolution)
                    .font(.system(size: 11))
                    .foregroundStyle(darkBackground ? Color.white.opacity(0.9) : Color.secondary)
            }
            .foregroundStyle(darkBackground ? Color.white : Color.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: tile.size.width, height: tile.size.height, alignment: .topLeading)
            .background {
                if let preview {
                    Image(nsImage: preview)
                        .resizable()
                        .aspectRatio(contentMode: locked ? .fill : .fit)
                        .frame(width: tile.size.width, height: tile.size.height)
                        .background(.black)
                        .overlay(Color.black.opacity(locked ? 0.25 : 0))
                        .overlay(LinearGradient(colors: [.black.opacity(0.65), .clear, .black.opacity(0.85)],
                                                startPoint: .top, endPoint: .bottom))
                        .clipShape(shape)
                        .accessibilityHidden(true)
                } else if locked {
                    shape.fill(LinearGradient(colors: [Color(red: 0.23, green: 0.36, blue: 0.53),
                                                       Color(red: 0.12, green: 0.14, blue: 0.24)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverFillStyle(cornerRadius: 8))
        .background(tile.isOpen ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.07), in: shape)
        .overlay(shape.strokeBorder(tile.isOpen ? Color.accentColor : Color.primary.opacity(0.18), lineWidth: 2))
        .overlay(alignment: .topTrailing) {
            if tile.isOpen {
                CloseButton(size: 24, label: L10n.f("session.close_window_a11y", tile.role)) {
                    session.closeDisplay(tile.id)
                }
                .padding(5)
            }
        }
        .accessibilityLabel("\(badge), \(tile.name) \(tile.resolution)")
        .help(tile.name)
    }

    private func status(_ tiles: [Tile]) -> some View {
        let open = tiles.filter(\.isOpen)
        let canOpenAll = tiles.count > 1 && session.supportsMultiDisplay
        let title: String
        if open.isEmpty {
            title = L10n.t("session.display_none")
        } else if tiles.count > 1, open.count == tiles.count {
            title = tiles.count == 2 ? L10n.t("session.display_both") : L10n.f("session.display_all", tiles.count)
        } else {
            title = L10n.f("session.display_viewing_list", open.map(\.role).joined(separator: " + "))
        }
        let hint: String
        if tiles.count == 1 {
            hint = L10n.t(open.isEmpty ? "session.display_hint_single_off" : "session.display_hint_single_on")
        } else if open.isEmpty {
            hint = L10n.t("session.display_hint_none")
        } else if !canOpenAll {
            hint = L10n.t("session.display_hint_switch")
        } else {
            hint = L10n.t(open.count == tiles.count ? "session.display_hint_all" : "session.display_hint_more")
        }
        let closes = canOpenAll ? open.count == tiles.count : !open.isEmpty
        let action = canOpenAll
            ? (closes ? "session.display_close_all" : "session.display_open_all")
            : (closes ? "session.display_close" : "session.display_open_primary")

        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(hint)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                if closes {
                    open.forEach { session.closeDisplay($0.id) }
                } else {
                    (canOpenAll ? tiles.filter { !$0.isOpen } : Array(tiles.prefix(1))).forEach { session.openDisplay($0.id) }
                }
            } label: {
                Text(L10n.t(action))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(closes ? Color.primary : Color.white)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverFillStyle(cornerRadius: 7))
            .background(closes ? Color.primary.opacity(0.12) : Color.accentColor, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.top, 8)
        }
    }
}

/// Splits the "name · width×height" title the remote side sends for a display.
struct RemoteDisplayTitle {
    let name: String
    let resolution: String
    let pixels: CGSize

    init(_ title: String) {
        let parts = title.components(separatedBy: " · ")
        let numbers = (parts.last ?? "").components(separatedBy: "×").compactMap(Double.init)
        if parts.count > 1, numbers.count == 2, numbers[0] > 0, numbers[1] > 0 {
            name = parts.dropLast().joined(separator: " · ")
            resolution = parts[parts.count - 1]
            pixels = CGSize(width: numbers[0], height: numbers[1])
        } else {
            name = title
            resolution = ""
            pixels = CGSize(width: 1920, height: 1080)
        }
    }

    /// One scale for all displays so their relative sizes stay true, with a floor that keeps the text readable.
    static func thumbnailSizes(for pixels: [CGSize]) -> [CGSize] {
        guard let widest = pixels.map(\.width).max(), let tallest = pixels.map(\.height).max() else { return [] }
        let limit = pixels.count == 1 ? CGSize(width: 178, height: 100) : CGSize(width: 214, height: 120)
        let total = pixels.reduce(0) { $0 + $1.width }
        let scale = min(limit.width / widest, limit.height / tallest, 440 / total)
        return pixels.map { CGSize(width: max(112, ($0.width * scale).rounded()), height: max(72, ($0.height * scale).rounded())) }
    }
}

// MARK: - Session switches

/// Pinned to the bottom of the page. On always means the feature works, and the second line says what that does.
struct SessionSwitchBar: View {
    @ObservedObject var session: RemotePeerSession
    @Binding var clipboardSync: Bool

    var body: some View {
        if session.phase.isConnected {
            // Without playback here the remote side captures no audio, so it cannot silence its speakers.
            let speakersForced = session.isAudioMuted
            VStack(spacing: 0) {
                Divider()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 8)], spacing: 8) {
                    SessionSwitch(
                        title: L10n.t("session.switch_local_audio"),
                        detail: L10n.t(session.isAudioMuted ? "session.switch_local_audio_off" : "session.switch_local_audio_on"),
                        isOn: !session.isAudioMuted
                    ) { session.isAudioMuted.toggle() }
                    SessionSwitch(
                        title: L10n.t("session.switch_speakers"),
                        detail: L10n.t(
                            speakersForced ? "session.switch_speakers_forced"
                                : session.muteHostSpeakers ? "session.switch_speakers_off" : "session.switch_speakers_on"
                        ),
                        isOn: speakersForced || !session.muteHostSpeakers
                    ) { session.muteHostSpeakers.toggle() }
                    .disabled(speakersForced)
                    SessionSwitch(
                        title: L10n.t("session.switch_clipboard"),
                        detail: L10n.t(clipboardSync ? "session.switch_clipboard_on" : "session.switch_clipboard_off"),
                        isOn: clipboardSync
                    ) { clipboardSync.toggle() }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
            }
        }
    }
}

private struct SessionSwitch: View {
    let title: String
    let detail: String
    let isOn: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Capsule()
                    .fill(!isEnabled ? Color.primary.opacity(0.14) : isOn ? Color.accentColor : Color.primary.opacity(0.28))
                    .frame(width: 34, height: 20)
                    .overlay(alignment: isOn ? .trailing : .leading) {
                        Circle()
                            .fill(Color.white.opacity(isEnabled ? 1 : 0.55))
                            .frame(width: 16, height: 16)
                            .padding(2)
                    }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(isOn && isEnabled ? Color.accentColor : Color.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverFillStyle(cornerRadius: 8))
        .animation(.easeOut(duration: 0.15), value: isOn)
        .help(detail)
        .accessibilityRepresentation {
            Toggle("\(title), \(detail)", isOn: Binding(get: { isOn }, set: { _ in action() }))
        }
    }
}

// MARK: - Shared pieces

private struct AppIcon: View {
    let image: NSImage?
    let size: CGFloat

    var body: some View {
        if let image {
            Image(nsImage: image).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: "app.fill")
                .font(.system(size: size * 0.7))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }
}

private struct CloseButton: View {
    let size: CGFloat
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverFillStyle(cornerRadius: size / 4))
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct HoverFillStyle: ButtonStyle {
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        HoverFill(cornerRadius: cornerRadius, isPressed: configuration.isPressed) { configuration.label }
    }

    private struct HoverFill<Label: View>: View {
        let cornerRadius: CGFloat
        let isPressed: Bool
        @ViewBuilder let label: Label
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            label
                .background(
                    Color.primary.opacity(!isEnabled ? 0 : isPressed ? 0.12 : isHovered ? 0.07 : 0),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .onHover { isHovered = $0 }
        }
    }
}

private struct CardSurface: ViewModifier {
    let isOn: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .background(isHovered ? Color.primary.opacity(0.05) : .clear, in: shape)
            .background(isOn ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(0.75), in: shape)
            .overlay(shape.strokeBorder(isOn ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.09), lineWidth: 1))
            .onHover { isHovered = $0 }
    }
}
