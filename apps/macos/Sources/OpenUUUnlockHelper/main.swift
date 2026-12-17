import Carbon
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import OpenDirectory
import Security
import SystemConfiguration

private let kMachServiceName = "ren.onekb.openuu.unlockd"
private let kAppBundleIdentifier = "ren.onekb.openuu"
private let kHelperVersion = "2.3.1"
private let kHelperRateLimitSeconds: TimeInterval = 30.0

/// Result codes returned by UnlockHelperProtocol.
/// 0 = ok (unlocked by helper), 1 = wrong_secret, 2 = no_secret, 3 = timeout,
/// 4 = save_failed, 5 = no_console_user, 6 = already_unlocked,
/// 7 = unsupported (cannot verify lock state), 8 = needs_accessibility, 9 = rate_limited (helper 30s guard)
@objc(UnlockHelperProtocol)
protocol UnlockHelperProtocol: NSObjectProtocol {
    func setSecret(_ secret: Data, reply: @escaping (Int32) -> Void)
    func clearSecret(reply: @escaping () -> Void)
    func status(reply: @escaping (_ hasSecret: Bool, _ version: String) -> Void)
    func unlock(reply: @escaping (_ result: Int32) -> Void)
    func postEventAccess(reply: @escaping (_ granted: Bool) -> Void)
    func requestPostEventAccess(reply: @escaping (_ granted: Bool) -> Void)
}

private enum CodeSigningKind: Equatable {
    case adhoc
    case certificate(leafSHA1: String, teamID: String?)
}

private enum CodeSigning {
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

    static func peerRequirement(identifier: String, own: CodeSigningKind) -> String? {
        guard case let .certificate(hash, team) = own else { return nil }
        if let team {
            return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        }
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(hash)\""
    }
}

/// Parent-only diagnostic logger writing to `/Library/Logs/OpenUU/unlockd.log` (root:wheel 0644, 1MB rotation).
/// Never logs password characters or keycode sequences.
private enum UnlockLogger {
    private static let logDir = URL(fileURLWithPath: "/Library/Logs/OpenUU", isDirectory: true)
    private static let logFile = logDir.appendingPathComponent("unlockd.log")
    private static let rotatedFile = logDir.appendingPathComponent("unlockd.log.1")
    private static let maxBytes: Int64 = 1_048_576
    private static let lock = NSLock()

    static func log(_ message: String) {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        chmod(logDir.path, 0o755)
        chown(logDir.path, 0, 0)

        var st = stat()
        if stat(logFile.path, &st) == 0 && st.st_size >= maxBytes {
            unlink(rotatedFile.path)
            rename(logFile.path, rotatedFile.path)
        }

        let ts = isoTimestamp()
        let line = "[\(ts)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        let fd = open(logFile.path, O_CREAT | O_APPEND | O_WRONLY, 0o644)
        guard fd >= 0 else { return }
        fchmod(fd, 0o644)
        fchown(fd, 0, 0)
        data.withUnsafeBytes { buf in
            if let base = buf.baseAddress {
                _ = Darwin.write(fd, base, buf.count)
            }
        }
        close(fd)
    }

    private static func isoTimestamp() -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: Date())
    }
}

/// Root-only file store for the lock-screen credential (`/Library/Application Support/OpenUU/unlockd/secret`)
/// and hard 30s injection rate-limit timestamp (`last_inject`).
private enum SecretFile {
    static let parentDir = URL(fileURLWithPath: "/Library/Application Support/OpenUU", isDirectory: true)
    static let dir = parentDir.appendingPathComponent("unlockd", isDirectory: true)
    static let file = dir.appendingPathComponent("secret")
    static let lastInjectFile = dir.appendingPathComponent("last_inject")

    private static func ensureDir() -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return false
        }
        chmod(dir.path, 0o700)
        chown(dir.path, 0, 0)
        var dirURL = dir
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? dirURL.setResourceValues(rv)
        return true
    }

    static func save(_ data: Data) -> Bool {
        guard ensureDir() else { return false }

        let tmpPath = dir.appendingPathComponent("secret.tmp.\(UUID().uuidString)").path
        let fd = open(tmpPath, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { return false }

        var writeOK = false
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n <= 0 {
                    return
                }
                offset += n
                remaining -= n
            }
            writeOK = (fsync(fd) == 0)
        }
        fchmod(fd, 0o600)
        fchown(fd, 0, 0)
        close(fd)

        guard writeOK else {
            unlink(tmpPath)
            return false
        }
        guard rename(tmpPath, file.path) == 0 else {
            unlink(tmpPath)
            return false
        }
        return true
    }

    static func load() -> Data? {
        guard exists() else { return nil }
        return try? Data(contentsOf: file)
    }

    static func exists() -> Bool {
        var st = stat()
        guard stat(file.path, &st) == 0 else { return false }
        return st.st_size > 0
    }

    static func clear() {
        var st = stat()
        if stat(file.path, &st) == 0 && st.st_size > 0 && st.st_size <= 65536 {
            let fd = open(file.path, O_WRONLY)
            if fd >= 0 {
                let zeros = [UInt8](repeating: 0, count: Int(st.st_size))
                zeros.withUnsafeBytes { buf in
                    if let base = buf.baseAddress {
                        _ = Darwin.write(fd, base, buf.count)
                    }
                }
                _ = fsync(fd)
                close(fd)
            }
        }
        unlink(file.path)
        unlink(lastInjectFile.path)
    }

    /// Seconds elapsed since the last helper injection attempt (nil if none recorded).
    static func secondsSinceLastInject() -> TimeInterval? {
        guard let str = try? String(contentsOf: lastInjectFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let ts = Double(str)
        else {
            return nil
        }
        let delta = Date().timeIntervalSince1970 - ts
        return max(0, delta)
    }

    /// Records the current epoch timestamp to `last_inject` (0600) BEFORE spawning the injector child.
    static func recordInjectTimestamp() {
        guard ensureDir() else { return }
        let str = String(format: "%.3f", Date().timeIntervalSince1970)
        guard let data = str.data(using: .utf8) else { return }
        let tmpPath = dir.appendingPathComponent("last_inject.tmp.\(UUID().uuidString)").path
        let fd = open(tmpPath, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { return }
        data.withUnsafeBytes { buf in
            if let base = buf.baseAddress {
                _ = Darwin.write(fd, base, buf.count)
            }
        }
        _ = fsync(fd)
        fchmod(fd, 0o600)
        fchown(fd, 0, 0)
        close(fd)
        if rename(tmpPath, lastInjectFile.path) != 0 {
            unlink(tmpPath)
        }
    }

    /// Clears `last_inject` when the child aborted without submitting any password attempt (e.g., code 6 or 8).
    static func clearLastInjectTimestamp() {
        unlink(lastInjectFile.path)
    }
}

/// 控制台用户的 audit session。
/// daemon 通过 `launchctl asuser` 拉起的子进程只换了 bootstrap 命名空间，仍留在系统后台会话里，
/// WindowServer 会丢掉这种来源的按键，所以注入前必须先加入控制台用户的会话。
private enum AuditSession {
    static func current() -> au_asid_t? {
        var info = auditinfo_addr()
        guard getaudit_addr(&info, Int32(MemoryLayout<auditinfo_addr>.size)) == 0 else { return nil }
        return info.ai_asid
    }

    /// 从系统动态存储读控制台会话 ID，不依赖 GUI 会话，daemon 里也能读到。
    static func console(forUID uid: uid_t) -> au_asid_t? {
        guard let value = SCDynamicStoreCopyValue(nil, "State:/Users/ConsoleUser" as CFString) as? [String: Any],
              let sessions = value["SessionInfo"] as? [[String: Any]]
        else { return nil }
        let mine = sessions.filter { ($0["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == uid }
        // 快速切换用户时同一个用户可能有多个会话，优先取在控制台上的那个
        let picked = mine.first { ($0["kCGSessionOnConsoleKey"] as? NSNumber)?.boolValue == true } ?? mine.first
        guard let asid = picked?["kCGSSessionAuditIDKey"] as? NSNumber else { return nil }
        return au_asid_t(asid.int32Value)
    }

    /// 加入目标会话。必须在第一次调用 CoreGraphics 之前执行，否则已经建立的 WindowServer 连接不会跟着切换。
    static func join(_ target: au_asid_t) -> (ok: Bool, detail: String) {
        let before = current()
        let beforeText = before.map(String.init) ?? "nil"
        if before == target {
            return (true, "asid_before=\(beforeText) target=\(target) already_in_target=1")
        }
        var port: mach_port_name_t = 0
        let portRC = audit_session_port(target, &port)
        guard portRC == 0, port != 0 else {
            return (false, "asid_before=\(beforeText) target=\(target) port_rc=\(portRC) errno=\(errno)")
        }
        _ = audit_session_join(port)
        mach_port_deallocate(mach_task_self_, port)
        let after = current()
        let afterText = after.map(String.init) ?? "nil"
        return (after == target, "asid_before=\(beforeText) target=\(target) asid_after=\(afterText)")
    }
}

/// Builds a reverse lookup table (UTF-16 character -> hardware CGKeyCode + CGEventFlags)
/// from the console user's ASCII keyboard layout via Carbon `UCKeyTranslate`.
private enum KeyMap {
    struct Stroke {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
        let modifierCount: Int
    }

    static func build(forUser uid: uid_t) -> (table: [UInt16: Stroke], layoutID: String) {
        let preferredID = resolveUserASCIILayoutID(uid: uid)
        let candidates = preferredID == "com.apple.keylayout.ABC"
            ? [preferredID, "com.apple.keylayout.US"]
            : [preferredID, "com.apple.keylayout.ABC", "com.apple.keylayout.US"]

        for candidate in candidates {
            if let layoutData = loadUnicodeKeyLayoutData(inputSourceID: candidate) {
                let table = buildTable(from: layoutData)
                if !table.isEmpty {
                    return (table, candidate)
                }
            }
        }
        return ([:], preferredID)
    }

    private static func resolveUserASCIILayoutID(uid: uid_t) -> String {
        guard let homeDir = homeDirectory(for: uid) else {
            return "com.apple.keylayout.ABC"
        }
        let plistPath = "\(homeDir)/Library/Preferences/com.apple.HIToolbox.plist"
        guard let data = FileManager.default.contents(atPath: plistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            return "com.apple.keylayout.ABC"
        }

        if let currentID = plist["AppleCurrentKeyboardLayoutInputSourceID"] as? String,
           isASCIIKeyboardLayout(inputSourceID: currentID)
        {
            return currentID
        }

        if let enabled = plist["AppleEnabledInputSources"] as? [[String: Any]] {
            for entry in enabled {
                if let kind = entry["InputSourceKind"] as? String, kind == "Keyboard Layout",
                   let name = entry["KeyboardLayout Name"] as? String
                {
                    let guessedID = "com.apple.keylayout.\(name.replacingOccurrences(of: " ", with: ""))"
                    if isASCIIKeyboardLayout(inputSourceID: guessedID) {
                        return guessedID
                    }
                }
                if let bundleID = entry["Bundle ID"] as? String,
                   isASCIIKeyboardLayout(inputSourceID: bundleID)
                {
                    return bundleID
                }
            }
        }

        return "com.apple.keylayout.ABC"
    }

    private static func homeDirectory(for uid: uid_t) -> String? {
        guard let pw = getpwuid(uid), let dirPtr = pw.pointee.pw_dir else { return nil }
        return String(cString: dirPtr)
    }

    private static func isASCIIKeyboardLayout(inputSourceID: String) -> Bool {
        let filter: [String: Any] = [
            kTISPropertyInputSourceID as String: inputSourceID,
            kTISPropertyInputSourceIsASCIICapable as String: kCFBooleanTrue as Any,
            kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String,
        ]
        guard let list = TISCreateInputSourceList(filter as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource],
              !list.isEmpty
        else {
            return false
        }
        return true
    }

    private static func loadUnicodeKeyLayoutData(inputSourceID: String) -> Data? {
        let filter: [String: Any] = [
            kTISPropertyInputSourceID as String: inputSourceID,
        ]
        guard let list = TISCreateInputSourceList(filter as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource],
              let source = list.first,
              let rawPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else {
            return nil
        }
        return Unmanaged<CFData>.fromOpaque(rawPtr).takeUnretainedValue() as Data
    }

    private static func buildTable(from layoutData: Data) -> [UInt16: Stroke] {
        var table: [UInt16: Stroke] = [:]
        // Modifier combos ordered from fewest modifiers to most: none, Shift, Option, Shift+Option.
        let combos: [(carbonMod: UInt32, flags: CGEventFlags, count: Int)] = [
            (0, [], 0),
            (UInt32(shiftKey >> 8) & 0xFF, .maskShift, 1),
            (UInt32(optionKey >> 8) & 0xFF, .maskAlternate, 1),
            (UInt32((shiftKey | optionKey) >> 8) & 0xFF, [.maskShift, .maskAlternate], 2),
        ]

        let keyboardType = UInt32(LMGetKbdType())
        layoutData.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return
            }
            for combo in combos {
                for keyCode: UInt16 in 0..<128 {
                    var deadKeyState: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var actualLen: Int = 0
                    let status = UCKeyTranslate(
                        ptr,
                        keyCode,
                        UInt16(kUCKeyActionDown),
                        combo.carbonMod,
                        keyboardType,
                        OptionBits(kUCKeyTranslateNoDeadKeysMask),
                        &deadKeyState,
                        chars.count,
                        &actualLen,
                        &chars
                    )
                    guard status == noErr, actualLen == 1 else { continue }
                    let ch = chars[0]
                    // Keep printable ASCII/Unicode characters; skip control characters (0x00..0x1F, 0x7F).
                    guard ch >= 0x20 && ch != 0x7F else { continue }
                    if let existing = table[ch], existing.modifierCount <= combo.count {
                        continue
                    }
                    table[ch] = Stroke(
                        keyCode: CGKeyCode(keyCode),
                        flags: combo.flags,
                        modifierCount: combo.count
                    )
                }
            }
        }
        return table
    }
}

private final class HelperService: NSObject, UnlockHelperProtocol, @unchecked Sendable {
    private let workLock = NSLock()

    func setSecret(_ secret: Data, reply: @escaping (Int32) -> Void) {
        var mutableSecret = secret
        defer { mutableSecret.resetBytes(in: 0..<mutableSecret.count) }

        guard !mutableSecret.isEmpty,
              let password = String(data: mutableSecret, encoding: .utf8),
              !password.isEmpty
        else {
            reply(1)
            return
        }

        guard let (username, _) = currentConsoleUser() else {
            reply(5)
            return
        }

        guard verifyConsoleUserPassword(username: username, password: password) else {
            reply(1)
            return
        }

        guard SecretFile.save(mutableSecret) else {
            reply(4)
            return
        }
        reply(0)
    }

    func clearSecret(reply: @escaping () -> Void) {
        SecretFile.clear()
        reply()
    }

    func status(reply: @escaping (_ hasSecret: Bool, _ version: String) -> Void) {
        reply(SecretFile.exists(), kHelperVersion)
    }

    func postEventAccess(reply: @escaping (_ granted: Bool) -> Void) {
        reply(checkPostEventAccessInConsoleSession())
    }

    private func checkPostEventAccessInConsoleSession() -> Bool {
        guard let (_, uid) = currentConsoleUser(),
              let consoleASID = AuditSession.console(forUID: uid)
        else {
            return false
        }
        let selfPath = CommandLine.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = [
            "asuser", String(uid), selfPath,
            "--check-post-access", "--asid", String(consoleASID),
        ]
        let stdoutPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let deadline = Date().addingTimeInterval(1.5)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let exitCode: Int32
            if proc.isRunning {
                proc.terminate()
                exitCode = 3
            } else {
                exitCode = proc.terminationStatus
            }
            if exitCode != 0 {
                let childOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let detail = String(data: childOut, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !detail.isEmpty {
                    UnlockLogger.log("check_access exit=\(exitCode) child=\(detail)")
                }
            }
            return exitCode == 0
        } catch {
            UnlockLogger.log("check_access spawn_error=\(error.localizedDescription)")
            return false
        }
    }

    func requestPostEventAccess(reply: @escaping (_ granted: Bool) -> Void) {
        guard let (_, uid) = currentConsoleUser(),
              let consoleASID = AuditSession.console(forUID: uid)
        else {
            UnlockLogger.log("request_access result=no_console_session granted=0")
            reply(false)
            return
        }

        let selfPath = CommandLine.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = [
            "asuser", String(uid), selfPath,
            "--request-post-access", "--asid", String(consoleASID),
        ]
        let stdoutPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        var resultStr = "spawn_failed"
        var granted = false
        do {
            try proc.run()
            let deadline = Date().addingTimeInterval(5.0)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            if proc.isRunning {
                proc.terminate()
                resultStr = "timeout"
            } else {
                resultStr = "exit_\(proc.terminationStatus)"
                granted = (proc.terminationStatus == 0)
            }
        } catch {
            resultStr = "spawn_error"
        }

        let childOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        if let text = String(data: childOut, encoding: .utf8) {
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                UnlockLogger.log("[req_child] \(rawLine)")
            }
        }

        if !granted {
            granted = checkPostEventAccessInConsoleSession()
        }
        UnlockLogger.log("request_access result=\(resultStr) granted=\(granted ? 1 : 0)")
        reply(granted)
    }

    func unlock(reply: @escaping (_ result: Int32) -> Void) {
        let callerPID = NSXPCConnection.current()?.processIdentifier ?? -1
        workLock.lock()
        let code = performUnlock(callerPID: callerPID)
        workLock.unlock()
        reply(code)
    }

    private func performUnlock(callerPID: pid_t) -> Int32 {
        let start = Date()
        let sinceLast = SecretFile.secondsSinceLastInject()
        let sinceStr = sinceLast.map { String(format: "%.1fs", $0) } ?? "none"
        UnlockLogger.log("request  caller_pid=\(callerPID) since_last_inject=\(sinceStr)")

        if let elapsed = sinceLast, elapsed < kHelperRateLimitSeconds {
            UnlockLogger.log("blocked  reason=rate_limited limit=\(Int(kHelperRateLimitSeconds))s elapsed=\(sinceStr)")
            return 9
        }

        guard let (_, uid) = currentConsoleUser() else {
            UnlockLogger.log("abort    reason=no_console_user")
            return 5
        }

        guard var secretData = SecretFile.load(), !secretData.isEmpty else {
            UnlockLogger.log("abort    reason=no_secret")
            return 2
        }
        defer { secretData.resetBytes(in: 0..<secretData.count) }

        // 找不到控制台会话就没法把按键送进锁屏，不拉起子进程，也不占用 30 秒的注入窗口
        guard let consoleASID = AuditSession.console(forUID: uid) else {
            UnlockLogger.log("abort    reason=no_console_audit_session uid=\(uid)")
            return 7
        }

        // Persist rate-limit timestamp BEFORE spawning child so even a crash cannot cause double submission.
        SecretFile.recordInjectTimestamp()

        let selfPath = CommandLine.arguments[0]
        let parentASID = AuditSession.current().map(String.init) ?? "nil"
        UnlockLogger.log("spawn    uid=\(uid) console_asid=\(consoleASID) daemon_asid=\(parentASID) helper=\(selfPath)")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = [
            "asuser", String(uid), selfPath,
            "--aqua-inject", "--uid", String(uid), "--asid", String(consoleASID),
        ]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            UnlockLogger.log("error    spawn_failed=\(error.localizedDescription)")
            return 7
        }

        // Swift throwing write(contentsOf:) avoids uncaught NSFileHandleOperationException on early EPIPE.
        try? stdinPipe.fileHandleForWriting.write(contentsOf: secretData)
        try? stdinPipe.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(18.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        let exitCode: Int32
        if proc.isRunning {
            proc.terminate()
            exitCode = 3
        } else {
            exitCode = proc.terminationStatus
        }

        // If the child exited without submitting any password (already unlocked or missing Accessibility),
        // release the 30s rate-limit window so the user can retry immediately after granting permission.
        if exitCode == 6 || exitCode == 8 {
            SecretFile.clearLastInjectTimestamp()
        }

        let childOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        if let text = String(data: childOut, encoding: .utf8) {
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                UnlockLogger.log("[child]  \(rawLine)")
            }
        }

        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        UnlockLogger.log("done     exit=\(exitCode) elapsed_ms=\(elapsedMs)")
        return exitCode
    }

    static func runAquaInjectMode(uid: uid_t, sessionDetail: String) -> Int32 {
        let start = Date()
        func emit(_ line: String) {
            print(line)
            fflush(stdout)
        }
        emit("session  \(sessionDetail) joined=1")

        // 0. Check post-event (Accessibility) permission before reading lock state or typing.
        guard CGPreflightPostEventAccess() else {
            emit("access   post_event=0")
            return 8
        }
        emit("access   post_event=1")

        // 1. Fail-closed: MUST positively observe CGSSessionScreenIsLocked == true inside Aqua.
        guard let lockedBeforeWake = isConsoleScreenLocked() else {
            emit("locked_before=nil")
            return 7
        }
        let (keyTable, layoutID) = KeyMap.build(forUser: uid)
        emit("locked_before=\(lockedBeforeWake ? 1 : 0) layout=\(layoutID) table_size=\(keyTable.count)")
        if !lockedBeforeWake {
            return 6
        }

        var secretData = FileHandle.standardInput.readDataToEndOfFile()
        defer { secretData.resetBytes(in: 0..<secretData.count) }
        guard !secretData.isEmpty,
              let password = String(data: secretData, encoding: .utf8),
              !password.isEmpty
        else {
            emit("abort=no_secret")
            return 2
        }

        guard let eventSource = CGEventSource(stateID: .hidSystemState) else {
            emit("abort=no_event_source")
            return 7
        }

        // 2. Wake display and tap Shift so loginwindow reveals the password field.
        var assertionID: IOPMAssertionID = 0
        let wakeOk = IOPMAssertionDeclareUserActivity(
            "OpenUU Remote Auto-Unlock" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        defer {
            if wakeOk == kIOReturnSuccess && assertionID != 0 {
                IOPMAssertionRelease(assertionID)
            }
        }
        postSimpleKey(56, source: eventSource) // kVK_Shift

        // 3. Wait for kCGSSessionSecureInputPID to belong to `loginwindow` (every 50ms, max 3s).
        let focusStart = Date()
        var focusConfirmed = false
        var lastSecurePID: pid_t = 0
        var lastProcName = "none"
        let focusDeadline = Date().addingTimeInterval(3.0)
        while Date() < focusDeadline {
            if isConsoleScreenLocked() == false {
                emit("abort=unlocked_during_focus_wait")
                return 6
            }
            if let pid = currentSecureInputPID(), pid > 0 {
                let name = processName(for: pid)
                lastSecurePID = pid
                lastProcName = name
                if name == "loginwindow" {
                    focusConfirmed = true
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let waitedMs = Int(Date().timeIntervalSince(focusStart) * 1000)
        emit("focus    secure_input_pid=\(lastSecurePID)(\(lastProcName)) waited_ms=\(waitedMs) confirmed=\(focusConfirmed ? 1 : 0)")

        // 4. Re-verify lock state before clearing input box.
        guard let lockedAfterFocus = isConsoleScreenLocked() else {
            return 7
        }
        if !lockedAfterFocus {
            return 6
        }

        // Clear any stray characters: Cmd+A (resolved via active layout) then Delete, wait 150ms.
        let selectAllKeyCode = keyTable[UInt16(UnicodeScalar("a").value)]?.keyCode ?? 0
        postKeyWithModifier(keyCode: selectAllKeyCode, flags: .maskCommand, source: eventSource) // 'a' + Cmd
        Thread.sleep(forTimeInterval: 0.04)
        postSimpleKey(51, source: eventSource) // kVK_Delete
        Thread.sleep(forTimeInterval: 0.15)

        // 5. Type password char-by-char using real hardware keycodes (40ms inter-char delay).
        var totalChars = 0
        var keycodeCount = 0
        var unicodeFallbackCount = 0

        for unit in password.utf16 {
            guard isConsoleScreenLocked() == true else {
                emit("abort=unlocked_mid_typing typed=\(totalChars)")
                return 6
            }
            totalChars += 1
            if let stroke = keyTable[unit] {
                postHardwareStroke(stroke, source: eventSource)
                keycodeCount += 1
            } else {
                postUnicodeFallback(unit, source: eventSource)
                unicodeFallbackCount += 1
            }
            Thread.sleep(forTimeInterval: 0.04)
        }
        emit("typed    total=\(totalChars) keycode=\(keycodeCount) unicode_fallback=\(unicodeFallbackCount)")

        // 6. Wait 100ms, confirm still locked, then press Return strictly once.
        Thread.sleep(forTimeInterval: 0.10)
        guard isConsoleScreenLocked() == true else {
            emit("abort=unlocked_before_return")
            return 6
        }
        postSimpleKey(36, source: eventSource) // kVK_Return
        let returnAtMs = Int(Date().timeIntervalSince(start) * 1000)
        emit("return_sent_at_ms=\(returnAtMs)")

        // 7. Poll lock state every 250ms up to 10s.
        let pollDeadline = Date().addingTimeInterval(10.0)
        while Date() < pollDeadline {
            Thread.sleep(forTimeInterval: 0.25)
            if isConsoleScreenLocked() == false {
                let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
                emit("result   locked_after=0 elapsed_ms=\(elapsedMs)")
                return 0
            }
        }
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        emit("result   locked_after=1 elapsed_ms=\(elapsedMs)")
        return 1
    }

    private static func postSimpleKey(_ keyCode: CGKeyCode, source: CGEventSource) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return }
        down.flags = []
        up.flags = []
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.008)
        up.post(tap: .cghidEventTap)
    }

    private static func postKeyWithModifier(keyCode: CGKeyCode, flags: CGEventFlags, source: CGEventSource) {
        let modKeys = modifierKeyCodes(for: flags)
        for mk in modKeys {
            if let md = CGEvent(keyboardEventSource: source, virtualKey: mk, keyDown: true) {
                md.flags = flags
                md.post(tap: .cghidEventTap)
            }
        }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        {
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.008)
            up.post(tap: .cghidEventTap)
        }
        for mk in modKeys.reversed() {
            if let mu = CGEvent(keyboardEventSource: source, virtualKey: mk, keyDown: false) {
                mu.flags = []
                mu.post(tap: .cghidEventTap)
            }
        }
    }

    private static func postHardwareStroke(_ stroke: KeyMap.Stroke, source: CGEventSource) {
        if stroke.flags.isEmpty {
            postSimpleKey(stroke.keyCode, source: source)
        } else {
            postKeyWithModifier(keyCode: stroke.keyCode, flags: stroke.flags, source: source)
        }
    }

    private static func postUnicodeFallback(_ unit: UInt16, source: CGEventSource) {
        var ch = unit
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { return }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
        up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.008)
        up.post(tap: .cghidEventTap)
    }

    private static func modifierKeyCodes(for flags: CGEventFlags) -> [CGKeyCode] {
        var keys: [CGKeyCode] = []
        if flags.contains(.maskCommand) { keys.append(55) }   // kVK_Command
        if flags.contains(.maskShift) { keys.append(56) }     // kVK_Shift
        if flags.contains(.maskAlternate) { keys.append(58) } // kVK_Option
        if flags.contains(.maskControl) { keys.append(59) }   // kVK_Control
        return keys
    }

    private func currentConsoleUser() -> (String, uid_t)? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard let cfUser = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) as String?,
              !cfUser.isEmpty,
              cfUser != "loginwindow"
        else {
            return nil
        }
        return (cfUser, uid)
    }

    private func verifyConsoleUserPassword(username: String, password: String) -> Bool {
        do {
            let session = ODSession.default()
            let node = try ODNode(session: session, type: ODNodeType(kODNodeTypeLocalNodes))
            let record = try node.record(
                withRecordType: kODRecordTypeUsers,
                name: username,
                attributes: nil
            )
            try record.verifyPassword(password)
            return true
        } catch {
            return false
        }
    }

    private static func isConsoleScreenLocked() -> Bool? {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return nil
        }
        if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return num.boolValue
        }
        return false
    }

    private static func currentSecureInputPID() -> pid_t? {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
              let num = dict["kCGSSessionSecureInputPID"] as? NSNumber
        else {
            return nil
        }
        return num.int32Value
    }

    private static func processName(for pid: pid_t) -> String {
        var buf = [UInt8](repeating: 0, count: 256)
        let len = proc_name(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return "unknown" }
        let count = buf.prefix(Int(len)).firstIndex(of: 0) ?? Int(len)
        return String(decoding: buf.prefix(count), as: UTF8.self)
    }

    static func cleanupLegacyKeychainEntry() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ren.onekb.openuu.autounlock",
            kSecAttrAccount as String: "console-user-secret",
        ]
        SecItemDelete(query as CFDictionary)
    }
}

private final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service = HelperService()
    private let ownSigning = CodeSigning.current()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        guard let req = CodeSigning.peerRequirement(identifier: kAppBundleIdentifier, own: ownSigning) else {
            return false
        }
        newConnection.setCodeSigningRequirement(req)
        newConnection.exportedInterface = NSXPCInterface(with: UnlockHelperProtocol.self)
        newConnection.exportedObject = service
        newConnection.resume()
        return true
    }
}

private func cliArgValue(_ flag: String) -> String? {
    guard let idx = CommandLine.arguments.firstIndex(of: flag),
          idx + 1 < CommandLine.arguments.count
    else { return nil }
    return CommandLine.arguments[idx + 1]
}

signal(SIGPIPE, SIG_IGN)
if CommandLine.arguments.contains("--version") {
    print(kHelperVersion)
    exit(0)
}
if CommandLine.arguments.contains("--aqua-inject") {
    let uid: uid_t = cliArgValue("--uid").flatMap { UInt32($0) } ?? getuid()

    // 先加入控制台用户的会话，再做任何 CoreGraphics 调用。没有目标会话或加入失败都不注入。
    guard let target = cliArgValue("--asid").flatMap({ Int32($0) }) else {
        print("session  abort=no_target_asid")
        exit(7)
    }
    let (joined, detail) = AuditSession.join(au_asid_t(target))
    guard joined else {
        print("session  \(detail) joined=0")
        exit(7)
    }
    exit(HelperService.runAquaInjectMode(uid: uid, sessionDetail: detail))
}
if CommandLine.arguments.contains("--request-post-access") {
    guard let target = cliArgValue("--asid").flatMap({ Int32($0) }) else {
        print("session  abort=no_target_asid")
        exit(7)
    }
    let (joined, detail) = AuditSession.join(au_asid_t(target))
    guard joined else {
        print("session  \(detail) joined=0")
        exit(7)
    }
    let granted = CGRequestPostEventAccess()
    print("access   \(detail) requested=1 granted=\(granted ? 1 : 0)")
    exit(granted ? 0 : 1)
}
if CommandLine.arguments.contains("--check-post-access") {
    guard let target = cliArgValue("--asid").flatMap({ Int32($0) }) else {
        print("session  abort=no_target_asid")
        exit(7)
    }
    let (joined, detail) = AuditSession.join(au_asid_t(target))
    guard joined else {
        print("session  \(detail) joined=0")
        exit(7)
    }
    let granted = CGPreflightPostEventAccess()
    if !granted {
        print("access   \(detail) preflight=0")
    }
    exit(granted ? 0 : 1)
}

HelperService.cleanupLegacyKeychainEntry()
private let delegate = HelperListenerDelegate()
private let listener = NSXPCListener(machServiceName: kMachServiceName)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
