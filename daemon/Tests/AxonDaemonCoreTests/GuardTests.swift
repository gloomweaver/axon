import Foundation
import Testing

@testable import AxonDaemonCore

private func blocked(_ bundle: String = "", signed: String = "", team: String = "", _ rules: String = "", trusted: Bool = true) -> Bool {
    Guard.isProtected(Guard.Identity(bundle: bundle, signed: signed, team: team), .parse(rules, trusted: trusted))
}

@Suite struct GuardTests {
    @Test(arguments: [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.Passwords", "com.apple.passwords", "com.apple.keychainaccess", "com.apple.SecurityAgent",
        "com.apple.LocalAuthentication.UIAgent", "com.apple.UserNotificationCenter", "com.apple.settings.PrivacySecurity.extension", "com.callpod.keepermac.lite",
    ]) func protectsByDefault(_ id: String) { #expect(blocked(id)) }
    @Test(arguments: ["com.apple.Safari", "com.apple.TextEdit", "com.apple.systempreferences", "com.bitwarden.desktopish", ""]) func leavesOtherAppsAlone(_ id: String) { #expect(!blocked(id)) }
    @Test func aRenamedCopyIsKnownByItsSignature() {
        #expect(blocked("com.example.notes", signed: "com.bitwarden.desktop"))
        #expect(blocked("com.example.notes", team: "2BUA8C4S2C"))
    }
    @Test func theUserCanAddApps() {
        #expect(blocked("com.example.bank", "protect com.example.bank"))
        #expect(blocked("com.example.bank", "protect com.example.bank", trusted: false))
        #expect(blocked("com.example.bank", team: "ABCDE12345", "protect ABCDE12345"))
        #expect(!blocked("com.example.bank", "# protect com.example.bank"))
    }
    @Test func onlyATrustedFileTakesADefaultOff() {
        #expect(!blocked("com.bitwarden.desktop", team: "LTZ2PFU5D6", "allow com.bitwarden.desktop"))
        #expect(blocked("com.bitwarden.desktop", "allow com.bitwarden.desktop", trusted: false))
        #expect(blocked("com.1password.1password", "allow com.bitwarden.desktop"))
    }
    @Test(arguments: ["com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.loginwindow"]) func systemDialogsCannotBeTakenOff(_ id: String) { #expect(blocked(id, "allow \(id)")) }
    @Test func aFileOfThisUserIsNotTrusted() throws {
        let f = NSTemporaryDirectory() + "guard\(Int.random(in: 0...99_999)).conf"
        try "allow com.bitwarden.desktop\nprotect com.example.bank\n".write(toFile: f, atomically: true, encoding: .utf8)
        defer { unlink(f); unlink(f + ".link") }
        #expect(Guard.Rules.load(f) == Guard.Rules(protect: ["com.example.bank"]))
        try FileManager.default.createSymbolicLink(atPath: f + ".link", withDestinationPath: f)
        #expect(Guard.Rules.load(f + ".link") == Guard.Rules())
    }
    /// The identifiers above, against what this macOS really ships.
    @Test(arguments: [
        "/System/Applications/Passwords.app", "/System/Library/CoreServices/Applications/Keychain Access.app", "/System/Library/CoreServices/UserNotificationCenter.app",
        "/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle",
    ]) func knowsTheRealOnes(_ path: String) {
        let i = Guard.identity(app: URL(fileURLWithPath: path))
        #expect(i.bundle == i.signed && Guard.isProtected(i, Guard.Rules()), "\(i)")
    }
    @Test func refusesToOpenByAnyName() {
        for n in ["Passwords", "passwords.app", "com.apple.Passwords", "/System/Applications/Passwords.app", "Keychain Access"] { #expect(throws: ToolError.self) { try Guard.open(n) } }
        #expect(throws: Never.self) { try Guard.open("TextEdit") }
    }
    @Test func theModelCannotReachTheRules() {
        let named = AxonTools(highlight: false).definitions.flatMap { d in ((d["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]).keys }
        #expect(!named.contains { ["allow", "force", "unsafe", "override"].contains($0) })
    }
}
