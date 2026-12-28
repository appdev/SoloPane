import AppKit
import CryptoKit
import Foundation
import Security
import UserNotifications

@objc(UnlockHelperProtocol)
protocol UnlockHelperProtocol: NSObjectProtocol {
    func setSecret(_ secret: Data, reply: @escaping (Int32) -> Void)
    func clearSecret(reply: @escaping () -> Void)
    func status(reply: @escaping (_ hasSecret: Bool, _ version: String) -> Void)
    func unlock(reply: @escaping (_ result: Int32) -> Void)
    func postEventAccess(reply: @escaping (_ granted: Bool) -> Void)
    func requestPostEventAccess(reply: @escaping (_ granted: Bool) -> Void)
}

enum CodeSigningKind: Equatable, Sendable {
    case adhoc
    case certificate(leafSHA1: String, teamID: String?)
}

enum CodeSigning {
    /// Current process code-signing identity. Returns `.adhoc` when no certificate chain is present.
    static func current() -> CodeSigningKind {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return .adhoc }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return .adhoc }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first
        else { return .adhoc }
        let der = SecCertificateCopyData(leaf) as Data
        let hash = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
        let team = (dict[kSecCodeInfoTeamIdentifier as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return .certificate(leafSHA1: hash, teamID: team)
    }

    /// Requires the peer's identifier to match and to be signed with the exact same certificate
    /// (or Apple Team ID when present). Returns `nil` for ad-hoc builds (deny all).
    static func peerRequirement(identifier: String, own: CodeSigningKind) -> String? {
        guard case let .certificate(hash, team) = own else { return nil }
        if let team {
            return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        }
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(hash)\""
    }
}

/// Pure helper script builder & escapers (covered by unit tests).
enum HelperInstallScript {
    static let helperIdentifier = "ren.onekb.openuu.unlockd"
    static let helperInstallPath = "/Library/PrivilegedHelperTools/ren.onekb.openuu.unlockd"
    static let launchDaemonPlistPath = "/Library/LaunchDaemons/ren.onekb.openuu.unlockd.plist"
    static let secretDirPath = "/Library/Application Support/OpenUU/unlockd"

    static func shellSingleQuote(_ raw: String) -> String {
        let escaped = raw.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    static func appleScriptEscape(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    static func makeInstallShellScript(appBundlePath: String, leafSHA1: String) -> String {
        let src = shellSingleQuote("\(appBundlePath)/Contents/MacOS/OpenUUUnlockHelper")
        let req = "=identifier \"\(helperIdentifier)\" and certificate leaf = H\"\(leafSHA1)\""
        return """
        set -e
        SRC=\(src)
        DST=\(helperInstallPath)
        PLIST=\(launchDaemonPlistPath)
        install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
        install -o root -g wheel -m 755 "$SRC" "$DST"
        codesign --verify --strict -R '\(req)' "$DST" || { rm -f "$DST"; exit 3; }
        cat > "$PLIST" <<'EOF'
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>\(helperIdentifier)</string>
          <key>Program</key><string>\(helperInstallPath)</string>
          <key>AssociatedBundleIdentifiers</key><array><string>ren.onekb.openuu</string></array>
          <key>MachServices</key><dict><key>\(helperIdentifier)</key><true/></dict>
        </dict></plist>
        EOF
        chown root:wheel "$PLIST"
        chmod 644 "$PLIST"
        launchctl bootout system/\(helperIdentifier) 2>/dev/null || true
        launchctl bootstrap system "$PLIST"
        """
    }

    static func makeUninstallShellScript() -> String {
        return """
        launchctl bootout system/\(helperIdentifier) 2>/dev/null || true
        rm -f \(helperInstallPath) \(launchDaemonPlistPath)
        rm -rf \(shellSingleQuote(secretDirPath))
        """
    }

    static func makeAppleScript(
        shellScript: String,
        userName: String? = nil,
        password: String? = nil,
        prompt: String? = nil
    ) -> String {
        let escCmd = appleScriptEscape(shellScript)
        let promptClause: String
        if let p = prompt, !p.isEmpty {
            promptClause = " with prompt \"\(appleScriptEscape(p))\""
        } else {
            promptClause = ""
        }
        if let user = userName, let pass = password, !user.isEmpty, !pass.isEmpty {
            let escUser = appleScriptEscape(user)
            let escPass = appleScriptEscape(pass)
            return "do shell script \"\(escCmd)\" user name \"\(escUser)\" password \"\(escPass)\" with administrator privileges"
        }
        return "do shell script \"\(escCmd)\"\(promptClause) with administrator privileges"
    }
}

enum MacUnlockHelperState: String, Sendable {
    case adhocBuild
    case notInstalled
    case needsUpdate
    case enabled
}

struct MacAutoUnlockOutcome: Sendable {
    let succeeded: Bool
    let statusHint: String
    let unlockedByOpenUU: Bool
    let helperExitCode: Int32
    let elapsedMs: Int

    init(
        succeeded: Bool,
        statusHint: String,
        unlockedByOpenUU: Bool = false,
        helperExitCode: Int32 = 0,
        elapsedMs: Int = 0
    ) {
        self.succeeded = succeeded
        self.statusHint = statusHint
        self.unlockedByOpenUU = unlockedByOpenUU
        self.helperExitCode = helperExitCode
        self.elapsedMs = elapsedMs
    }
}

/// Coordinates macOS on-host lock-screen auto-unlock via the root-installed privileged helper
/// (`/Library/PrivilegedHelperTools/ren.onekb.openuu.unlockd`) with bidirectional certificate-hash
/// XPC verification, 10s failure cooldown, and 2-consecutive-failure circuit breaker.
@MainActor
final class AutoUnlockCoordinator: ObservableObject {
    private static let machServiceName = HelperInstallScript.helperIdentifier
    private static let cooldownSeconds: TimeInterval = 10.0
    private static let maxConsecutiveFailures = 2
    private static let circuitTrippedPrefKey = "openuu.host.autoUnlockCircuitTripped"

    @Published private(set) var helperState: MacUnlockHelperState = .adhocBuild
    @Published private(set) var installedHelperVersion: String = ""
    @Published private(set) var hasSecret: Bool = false
    @Published private(set) var hasPostEventAccess: Bool = false
    @Published private(set) var isCircuitTripped: Bool = UserDefaults.standard.bool(forKey: AutoUnlockCoordinator.circuitTrippedPrefKey)
    @Published private(set) var isUnlocking: Bool = false
    var onHelperStateUpdated: (() -> Void)?

    private let signingKind: CodeSigningKind = CodeSigning.current()
    private var bundledHelperVersionCache: String?
    private var lastAttemptDate: Date = .distantPast
    private var consecutiveFailures: Int = 0
    private var xpcConnection: NSXPCConnection?

    var isCertificateSigned: Bool {
        signingKind != .adhoc
    }

    init() {
        refreshHelperState()
    }

    func refreshHelperState() {
        guard signingKind != .adhoc else {
            helperState = .adhocBuild
            hasSecret = false
            installedHelperVersion = ""
            onHelperStateUpdated?()
            return
        }
        Task { @MainActor in
            await refreshHelperStateAsync()
        }
    }

    func refreshHelperStateAsync() async {
        guard signingKind != .adhoc else {
            helperState = .adhocBuild
            hasSecret = false
            hasPostEventAccess = false
            installedHelperVersion = ""
            onHelperStateUpdated?()
            return
        }
        guard let (hasSec, version) = await callHelperStatus(timeoutSeconds: 2.0) else {
            // If the root helper binary is already installed on disk but XPC rejected/failed
            // (e.g., signed with a different certificate or older incompatible helper), prompt update.
            let binaryOnDisk = FileManager.default.fileExists(atPath: HelperInstallScript.helperInstallPath)
            helperState = binaryOnDisk ? .needsUpdate : .notInstalled
            hasSecret = false
            hasPostEventAccess = false
            installedHelperVersion = ""
            invalidateConnection()
            onHelperStateUpdated?()
            return
        }
        installedHelperVersion = version
        let expected = await resolveBundledHelperVersion()
        if !expected.isEmpty && version != expected {
            helperState = .needsUpdate
            hasSecret = hasSec
            hasPostEventAccess = false
        } else {
            helperState = .enabled
            hasSecret = hasSec
            hasPostEventAccess = await callHelperPostEventAccess(timeoutSeconds: 2.0)
        }
        onHelperStateUpdated?()
    }

    /// One-step enable flow: installs/updates helper if needed (trying adminPassword silently first,
    /// falling back to system admin prompt), then verifies & saves the user's login password.
    func enable(password: String) async -> (Bool, String) {
        guard signingKind != .adhoc else {
            return (false, "unsupported_build")
        }
        guard !password.isEmpty else {
            return (false, "empty_secret")
        }

        await refreshHelperStateAsync()
        if helperState == .notInstalled || helperState == .needsUpdate {
            let (ok, err) = await installHelper(adminPassword: password)
            if !ok {
                return (false, err)
            }
        }

        var data = password.data(using: .utf8) ?? Data()
        defer { data.resetBytes(in: 0..<data.count) }
        guard !data.isEmpty else { return (false, "empty_secret") }

        let code = await callHelperSetSecret(data)
        if code == 0 {
            hasSecret = true
            helperState = .enabled
            resetFailureCounter()
            let granted = await pollHelperAccessibility()
            onHelperStateUpdated?()
            return granted ? (true, "") : (true, "needs_accessibility")
        }
        switch code {
        case 1: return (false, "wrong_secret")
        case 5: return (false, "no_console_user")
        default: return (false, "save_failed_\(code)")
        }
    }

    /// Installs or updates the privileged helper into `/Library/PrivilegedHelperTools/`.
    /// When `adminPassword` is provided, tries silent authorization first; falls back to the system prompt.
    func installHelper(adminPassword: String?) async -> (Bool, String) {
        guard case let .certificate(leafSHA1, _) = signingKind else {
            return (false, "unsupported_build")
        }
        let bundlePath = Bundle.main.bundlePath
        if bundlePath.contains("/AppTranslocation/") {
            return (false, "needs_move_to_applications")
        }
        let bundledHelperPath = "\(bundlePath)/Contents/MacOS/OpenUUUnlockHelper"
        guard FileManager.default.isExecutableFile(atPath: bundledHelperPath) else {
            return (false, "helper_binary_missing")
        }

        let shellScript = HelperInstallScript.makeInstallShellScript(
            appBundlePath: bundlePath,
            leafSHA1: leafSHA1
        )

        var succeeded = false
        var lastError = "install_failed"

        let installPrompt = L10n.t("unlock.admin_prompt_install")
        if let pw = adminPassword, !pw.isEmpty {
            let user = NSUserName()
            let (ok, errCode) = await Self.runOsascriptPrivileged(
                shellScript: shellScript,
                userName: user,
                password: pw,
                prompt: nil
            )
            if ok {
                succeeded = true
            } else if errCode == -128 {
                return (false, "cancelled")
            }
        }

        if !succeeded {
            let (ok, errCode) = await Self.runOsascriptPrivileged(
                shellScript: shellScript,
                userName: nil,
                password: nil,
                prompt: installPrompt
            )
            if ok {
                succeeded = true
            } else if errCode == -128 {
                return (false, "cancelled")
            } else {
                lastError = "install_failed_\(errCode)"
            }
        }

        guard succeeded else {
            return (false, lastError)
        }

        invalidateConnection()
        // Poll helper XPC up to 3s (every 250ms) until the new daemon responds.
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await refreshHelperStateAsync()
            if helperState == .enabled {
                return (true, "")
            }
        }
        return (false, "helper_start_timeout")
    }

    /// Clears stored secret via XPC, then removes LaunchDaemon & root helper/secret directory.
    func uninstallHelper() async -> (Bool, String) {
        if helperState == .enabled || helperState == .needsUpdate {
            await callHelperClearSecret()
        }
        invalidateConnection()

        let script = HelperInstallScript.makeUninstallShellScript()
        let (ok, errCode) = await Self.runOsascriptPrivileged(
            shellScript: script,
            userName: nil,
            password: nil,
            prompt: L10n.t("unlock.admin_prompt_uninstall")
        )
        if !ok {
            return (false, errCode == -128 ? "cancelled" : "uninstall_failed_\(errCode)")
        }

        hasSecret = false
        hasPostEventAccess = false
        installedHelperVersion = ""
        helperState = signingKind == .adhoc ? .adhocBuild : .notInstalled
        resetFailureCounter()
        onHelperStateUpdated?()
        return (true, "")
    }

    func requestHelperAccessibility() async -> Bool {
        guard helperState == .enabled else {
            hasPostEventAccess = false
            return false
        }
        let granted = await callHelperRequestPostEventAccess(timeoutSeconds: 7.0)
        if hasPostEventAccess != granted {
            hasPostEventAccess = granted
            onHelperStateUpdated?()
        }
        return granted
    }

    func pollHelperAccessibility() async -> Bool {
        guard helperState == .enabled else {
            hasPostEventAccess = false
            return false
        }
        let granted = await callHelperPostEventAccess(timeoutSeconds: 2.0)
        if hasPostEventAccess != granted {
            hasPostEventAccess = granted
            onHelperStateUpdated?()
        }
        return granted
    }

    func resetFailureCounter() {
        consecutiveFailures = 0
        isCircuitTripped = false
        UserDefaults.standard.set(false, forKey: Self.circuitTrippedPrefKey)
        lastAttemptDate = .distantPast
    }

    func evaluateEligibility(enabledOnHost: Bool, peerAllowed: Bool, peerTrusted: Bool) -> (Bool, String) {
        if signingKind == .adhoc {
            return (false, "unsupported")
        }
        if helperState != .enabled {
            return (false, "needs_helper")
        }
        if !enabledOnHost || isCircuitTripped {
            return (false, "disabled_on_host")
        }
        if !hasSecret {
            return (false, "no_secret")
        }
        if !hasPostEventAccess {
            return (false, "needs_accessibility")
        }
        if !peerAllowed {
            return (false, "peer_not_allowed")
        }
        if !peerTrusted {
            return (false, "untrusted_peer")
        }
        return (true, "ok")
    }

    /// Synchronously reserves the single-flight unlock slot BEFORE dispatching an async Task.
    func tryBeginUnlock() -> (Bool, String) {
        if isUnlocking {
            return (false, "rate_limited")
        }
        if signingKind == .adhoc {
            return (false, "unsupported")
        }
        if isCircuitTripped {
            return (false, "disabled_on_host")
        }
        if Date().timeIntervalSince(lastAttemptDate) < Self.cooldownSeconds {
            return (false, "rate_limited")
        }
        if helperState != .enabled {
            return (false, "needs_helper")
        }
        if !hasSecret {
            return (false, "no_secret")
        }
        if !hasPostEventAccess {
            return (false, "needs_accessibility")
        }
        isUnlocking = true
        lastAttemptDate = Date()
        return (true, "ok")
    }

    func executeReservedUnlock(onCircuitTripped: @escaping @MainActor () -> Void) async -> MacAutoUnlockOutcome {
        defer { isUnlocking = false }

        let start = Date()
        let code = await callHelperUnlock()
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)

        if code == 6 {
            consecutiveFailures = 0
            isCircuitTripped = false
            lastAttemptDate = .distantPast
            return MacAutoUnlockOutcome(
                succeeded: true,
                statusHint: "ok",
                unlockedByOpenUU: false,
                helperExitCode: code,
                elapsedMs: elapsedMs
            )
        }
        if code == 0 {
            var unlocked = !ScreenLockMonitor.querySessionLocked()
            if !unlocked {
                for _ in 0..<16 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    if !ScreenLockMonitor.querySessionLocked() {
                        unlocked = true
                        break
                    }
                }
            }
            if unlocked {
                consecutiveFailures = 0
                isCircuitTripped = false
                lastAttemptDate = .distantPast
                return MacAutoUnlockOutcome(
                    succeeded: true,
                    statusHint: "ok",
                    unlockedByOpenUU: true,
                    helperExitCode: code,
                    elapsedMs: elapsedMs
                )
            }
        }

        // Only code 1 (wrong_secret) and 3 (timeout) count toward circuit breaker.
        // Code 8 = needs_accessibility (revoked in System Settings); 9 = rate_limited; others = unsupported.
        let hint: String
        switch code {
        case 1: hint = "wrong_secret"
        case 2: hint = "no_secret"
        case 3: hint = "timeout"
        case 8:
            hint = "needs_accessibility"
            if hasPostEventAccess {
                hasPostEventAccess = false
                onHelperStateUpdated?()
            }
        case 9: hint = "rate_limited"
        default: hint = "unsupported"
        }

        if hint == "wrong_secret" || hint == "timeout" {
            consecutiveFailures += 1
            if consecutiveFailures >= Self.maxConsecutiveFailures {
                isCircuitTripped = true
                UserDefaults.standard.set(true, forKey: Self.circuitTrippedPrefKey)
                postCircuitBreakerNotification()
                onCircuitTripped()
            }
        }
        return MacAutoUnlockOutcome(
            succeeded: false,
            statusHint: hint,
            unlockedByOpenUU: false,
            helperExitCode: code,
            elapsedMs: elapsedMs
        )
    }

    private func invalidateConnection() {
        xpcConnection?.invalidate()
        xpcConnection = nil
    }

    private func getConnection() -> NSXPCConnection? {
        if let conn = xpcConnection {
            return conn
        }
        guard let peerReq = CodeSigning.peerRequirement(
            identifier: Self.machServiceName,
            own: signingKind
        ) else {
            return nil
        }
        let conn = NSXPCConnection(machServiceName: Self.machServiceName, options: .privileged)
        conn.setCodeSigningRequirement(peerReq)
        conn.remoteObjectInterface = NSXPCInterface(with: UnlockHelperProtocol.self)
        conn.invalidationHandler = { [weak self] in
            Task { @MainActor in
                self?.xpcConnection = nil
            }
        }
        conn.resume()
        xpcConnection = conn
        return conn
    }

    private func callHelperStatus(timeoutSeconds: Double) async -> (Bool, String)? {
        guard let conn = getConnection() else { return nil }
        return await Self.xpcStatus(box: SendableXPCBox(conn), timeoutSeconds: timeoutSeconds)
    }

    private func callHelperSetSecret(_ data: Data) async -> Int32 {
        guard let conn = getConnection() else { return -2 }
        return await Self.xpcSetSecret(box: SendableXPCBox(conn), data: data)
    }

    private func callHelperClearSecret() async {
        guard let conn = getConnection() else { return }
        await Self.xpcClearSecret(box: SendableXPCBox(conn))
    }

    private func callHelperUnlock() async -> Int32 {
        guard let conn = getConnection() else { return -2 }
        return await Self.xpcUnlock(box: SendableXPCBox(conn))
    }

    private func callHelperPostEventAccess(timeoutSeconds: Double) async -> Bool {
        guard let conn = getConnection() else { return false }
        return await Self.xpcPostEventAccess(box: SendableXPCBox(conn), timeoutSeconds: timeoutSeconds)
    }

    private func callHelperRequestPostEventAccess(timeoutSeconds: Double) async -> Bool {
        guard let conn = getConnection() else { return false }
        return await Self.xpcRequestPostEventAccess(box: SendableXPCBox(conn), timeoutSeconds: timeoutSeconds)
    }

    // All XPC proxy/reply closures MUST be `nonisolated` so Swift 6 does not insert
    // `@MainActor` isolation checks on XPC's background reply queue (which would SIGTRAP).
    private nonisolated static func xpcStatus(box: SendableXPCBox, timeoutSeconds: Double) async -> (Bool, String)? {
        await withCheckedContinuation { cont in
            let once = OnceContinuation(cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                once.resume(returning: nil)
            }
            let raw: AnyObject = box.conn.remoteObjectProxyWithErrorHandler { _ in
                once.resume(returning: nil)
            } as AnyObject
            guard let proxy = raw as? UnlockHelperProtocol else {
                once.resume(returning: nil)
                return
            }
            proxy.status { hasSec, version in
                once.resume(returning: (hasSec, version))
            }
        }
    }

    private nonisolated static func xpcSetSecret(box: SendableXPCBox, data: Data) async -> Int32 {
        await withCheckedContinuation { cont in
            let once = OnceContinuation(cont)
            Task {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                once.resume(returning: 3)
            }
            let raw: AnyObject = box.conn.remoteObjectProxyWithErrorHandler { _ in
                once.resume(returning: -1)
            } as AnyObject
            guard let proxy = raw as? UnlockHelperProtocol else {
                once.resume(returning: -2)
                return
            }
            proxy.setSecret(data) { code in
                once.resume(returning: code)
            }
        }
    }

    private nonisolated static func xpcClearSecret(box: SendableXPCBox) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = OnceContinuation(cont)
            Task {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                once.resume(returning: ())
            }
            let raw: AnyObject = box.conn.remoteObjectProxyWithErrorHandler { _ in
                once.resume(returning: ())
            } as AnyObject
            guard let proxy = raw as? UnlockHelperProtocol else {
                once.resume(returning: ())
                return
            }
            proxy.clearSecret {
                once.resume(returning: ())
            }
        }
    }

    private nonisolated static func xpcUnlock(box: SendableXPCBox) async -> Int32 {
        await withCheckedContinuation { cont in
            let once = OnceContinuation(cont)
            Task {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                once.resume(returning: 3)
            }
            let raw: AnyObject = box.conn.remoteObjectProxyWithErrorHandler { _ in
                once.resume(returning: -1)
            } as AnyObject
            guard let proxy = raw as? UnlockHelperProtocol else {
                once.resume(returning: -2)
                return
            }
            proxy.unlock { code in
                once.resume(returning: code)
            }
        }
    }

    private nonisolated static func xpcPostEventAccess(box: SendableXPCBox, timeoutSeconds: Double) async -> Bool {
        await withCheckedContinuation { cont in
            let once = OnceContinuation(cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                once.resume(returning: false)
            }
            let raw: AnyObject = box.conn.remoteObjectProxyWithErrorHandler { _ in
                once.resume(returning: false)
            } as AnyObject
            guard let proxy = raw as? UnlockHelperProtocol else {
                once.resume(returning: false)
                return
            }
            proxy.postEventAccess { granted in
                once.resume(returning: granted)
            }
        }
    }

    private nonisolated static func xpcRequestPostEventAccess(box: SendableXPCBox, timeoutSeconds: Double) async -> Bool {
        await withCheckedContinuation { cont in
            let once = OnceContinuation(cont)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                once.resume(returning: false)
            }
            let raw: AnyObject = box.conn.remoteObjectProxyWithErrorHandler { _ in
                once.resume(returning: false)
            } as AnyObject
            guard let proxy = raw as? UnlockHelperProtocol else {
                once.resume(returning: false)
                return
            }
            proxy.requestPostEventAccess { granted in
                once.resume(returning: granted)
            }
        }
    }

    private func postCircuitBreakerNotification() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = L10n.t("brand.name")
        content.body = L10n.t("unlock.status_circuit_tripped")
        let req = UNNotificationRequest(
            identifier: "openuu.autounlock.circuitbreaker",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    /// Executes AppleScript off the main thread via `/usr/bin/osascript -` (stdin pipe, never argv)
    /// to avoid both main-thread UI stalls and NSAppleScript's main-thread-only requirement.
    private static func runOsascriptPrivileged(
        shellScript: String,
        userName: String?,
        password: String?,
        prompt: String?
    ) async -> (Bool, Int) {
        await Task.detached(priority: .userInitiated) {
            var source: String? = HelperInstallScript.makeAppleScript(
                shellScript: shellScript,
                userName: userName,
                password: password,
                prompt: prompt
            )
            defer { source = nil }
            guard let scriptSource = source, var data = scriptSource.data(using: .utf8) else {
                return (false, -1)
            }
            defer { data.resetBytes(in: 0..<data.count) }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-"]
            let stdinPipe = Pipe()
            let stderrPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = stderrPipe

            do {
                try proc.run()
            } catch {
                return (false, -1)
            }
            try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
            try? stdinPipe.fileHandleForWriting.close()
            proc.waitUntilExit()

            if proc.terminationStatus == 0 {
                return (true, 0)
            }
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            if errStr.contains("(-128)") {
                return (false, -128)
            }
            return (false, Int(proc.terminationStatus))
        }.value
    }

    private func resolveBundledHelperVersion() async -> String {
        if let cached = bundledHelperVersionCache {
            return cached
        }
        let bundlePath = Bundle.main.bundlePath
        let ver = await Task.detached(priority: .utility) {
            let path = "\(bundlePath)/Contents/MacOS/OpenUUUnlockHelper"
            guard FileManager.default.isExecutableFile(atPath: path) else { return "" }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = ["--version"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else { return "" }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } catch {
                return ""
            }
        }.value
        bundledHelperVersionCache = ver
        return ver
    }
}

private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

private final class SendableXPCBox: @unchecked Sendable {
    let conn: NSXPCConnection
    init(_ conn: NSXPCConnection) { self.conn = conn }
}
