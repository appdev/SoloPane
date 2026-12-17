import Foundation

@main
enum AutoUnlockSigningTests {
    static func main() {
        // 1. CodeSigning.peerRequirement
        precondition(
            CodeSigning.peerRequirement(identifier: "ren.onekb.openuu.unlockd", own: .adhoc) == nil,
            "ad-hoc must return nil"
        )

        let selfSigned = CodeSigningKind.certificate(
            leafSHA1: "1E5B03AD856CE52AEDAC20812D330303ACDED64C",
            teamID: nil
        )
        let selfReq = CodeSigning.peerRequirement(identifier: "ren.onekb.openuu.unlockd", own: selfSigned)
        precondition(
            selfReq == "identifier \"ren.onekb.openuu.unlockd\" and certificate leaf = H\"1E5B03AD856CE52AEDAC20812D330303ACDED64C\"",
            "self-signed requirement mismatch: \(String(describing: selfReq))"
        )

        let devID = CodeSigningKind.certificate(
            leafSHA1: "1E5B03AD856CE52AEDAC20812D330303ACDED64C",
            teamID: "AB12CD34EF"
        )
        let devReq = CodeSigning.peerRequirement(identifier: "ren.onekb.openuu", own: devID)
        precondition(
            devReq == "anchor apple generic and identifier \"ren.onekb.openuu\" and certificate leaf[subject.OU] = \"AB12CD34EF\"",
            "Developer ID requirement mismatch: \(String(describing: devReq))"
        )

        // 2. Shell single-quoting & AppleScript escaping for spaces, single quotes, and Chinese paths
        let trickyPaths = [
            "/Applications/OpenUU.app",
            "/Users/evan/My Apps/OpenUU.app",
            "/Users/evan/Evan's Apps/OpenUU.app",
            "/Users/evan/应用程序/测试'目录/OpenUU.app",
        ]
        for path in trickyPaths {
            let quoted = HelperInstallScript.shellSingleQuote(path)
            let sh = Process()
            sh.executableURL = URL(fileURLWithPath: "/bin/sh")
            sh.arguments = ["-c", "printf '%s' \(quoted)"]
            let out = Pipe()
            sh.standardOutput = out
            try! sh.run()
            sh.waitUntilExit()
            let roundtrip = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
            precondition(roundtrip == path, "shellSingleQuote roundtrip failed for \(path): got \(String(describing: roundtrip))")

            // Full install script must pass `sh -n` syntax validation
            let script = HelperInstallScript.makeInstallShellScript(
                appBundlePath: path,
                leafSHA1: "1E5B03AD856CE52AEDAC20812D330303ACDED64C"
            )
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/sh")
            check.arguments = ["-n", "-c", script]
            try! check.run()
            check.waitUntilExit()
            precondition(check.terminationStatus == 0, "install script failed sh -n for path \(path)")

            precondition(
                script.contains("<key>AssociatedBundleIdentifiers</key><array><string>ren.onekb.openuu</string></array>"),
                "install script plist missing AssociatedBundleIdentifiers"
            )

            // AppleScript wrapper must escape backslashes and double quotes properly
            let asSrc = HelperInstallScript.makeAppleScript(
                shellScript: script,
                userName: "evan",
                password: #"p@ss"w\o'rd"#
            )
            precondition(asSrc.contains(#"password "p@ss\"w\\o'rd""#), "AppleScript password escape failed")
            precondition(asSrc.contains("with administrator privileges"), "AppleScript missing admin privileges")

            let asPrompt = HelperInstallScript.makeAppleScript(
                shellScript: script,
                prompt: #"OpenUU 需要安装 "解锁助手""#
            )
            precondition(asPrompt.contains(#"with prompt "OpenUU 需要安装 \"解锁助手\"""#), "AppleScript prompt escape failed")
        }

        // 3. Uninstall script passes sh -n
        let uninstall = HelperInstallScript.makeUninstallShellScript()
        let ucheck = Process()
        ucheck.executableURL = URL(fileURLWithPath: "/bin/sh")
        ucheck.arguments = ["-n", "-c", uninstall]
        try! ucheck.run()
        ucheck.waitUntilExit()
        precondition(ucheck.terminationStatus == 0, "uninstall script failed sh -n")

        print("AutoUnlockSigningTests passed (CodeSigning, shell quoting, AppleScript escaping, sh -n)")
    }
}
