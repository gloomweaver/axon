import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Security

/// What Axon never does, whatever the model asks for. No tool call can change these rules.
///
/// Anything new that reads the screen or sends input has to pass here:
/// - `read(pid:)` before reading or capturing an app, and `hides(_:)` for each element or window from another process
/// - `input(_:)` before acting on an element
/// - `keyboard(_:)` and `pointer(at:)` before posting events. `Input` calls both itself.
public enum Guard {
    // MARK: Protected apps

    /// Password managers. A user can take one off this list, see `Rules`.
    static let apps: [String] = [
        "com.apple.Passwords", "com.apple.keychainaccess",
        "com.1password", "com.agilebits", "com.bitwarden.desktop",
        "com.callpod.keepermac", "com.keepersecurity", "com.lastpass", "com.dashlane", "in.sinew.Enpass-Desktop",
        "me.proton.pass", "com.nordsec.nordpass", "org.keepassxc.keepassxc", "org.keepassx.keepassxc", "com.hicknhacksoftware.MacPass",
        "com.sibersystems.RoboForm", "com.sibersystems.RoboFormMac", "pw.buttercup.desktop", "io.ente.auth",
    ]
    /// Signing teams that make nothing but password managers. This also covers their helpers and renamed copies.
    static let teams: Set<String> = ["2BUA8C4S2C", "LTZ2PFU5D6", "234QNB7GCA"] // 1Password, Bitwarden, Keeper
    /// The windows in which macOS asks for a password or a permission. These cannot be taken off.
    static let dialogs: [String] = [
        "com.apple.SecurityAgent", "com.apple.LocalAuthentication", "com.apple.LocalAuthenticationRemoteService",
        "com.apple.AuthenticationServicesCore", "com.apple.AuthenticationServices", "com.apple.authkit", "com.apple.AuthKitUI",
        "com.apple.AMSUIAuthenticationViewService", "com.apple.UserNotificationCenter", "com.apple.tcc", "com.apple.accessibility.universalAccessAuthWarn",
        "com.apple.UniversalAccessControl", "com.apple.coreservices.uiagent", "com.apple.CoreLocationAgent", "com.apple.NetAuthAgent",
        "com.apple.EscrowSecurityAlert", "com.apple.security.Keychain-Circle-Notification",
    ]
    /// Protected like the dialogs, but these have windows on screen when they ask nothing.
    static let system: [String] = ["com.apple.loginwindow", "com.apple.settings.PrivacySecurity"]

    /// Who a program is: the bundle identifier it states, and the identifier and team in its signature.
    struct Identity: Equatable { var bundle = "", signed = "", team = "", name = "" }

    /// The identifier itself or anything below it, so com.1password covers com.1password.1password.
    static func matches(_ id: String, _ list: [String]) -> Bool {
        let id = id.lowercased()
        return list.contains {
            let want = $0.lowercased(); return id == want || id.hasPrefix(want + ".")
        }
    }
    static func isDialog(_ i: Identity) -> Bool { matches(i.bundle, dialogs) || matches(i.signed, dialogs) }
    static func isProtected(_ i: Identity, _ rules: Rules) -> Bool {
        func on(_ list: [String]) -> Bool { matches(i.bundle, list) || matches(i.signed, list) }
        if isDialog(i) || on(system) || on(rules.protect) || rules.protect.contains(i.team) && !i.team.isEmpty { return true }
        return !on(rules.allow) && (on(apps) || teams.contains(i.team))
    }

    /// The user's own changes to the list. `allow` counts only when nobody but root can write the file, because the agent
    /// can run commands as the user. Extra protection counts in any case.
    struct Rules: Equatable {
        static let path = "/Library/Application Support/Axon/guard.conf"
        var protect: [String] = [], allow: [String] = []

        static func parse(_ text: String, trusted: Bool) -> Rules {
            var r = Rules()
            for line in text.split(whereSeparator: \.isNewline) {
                let w = line.split(whereSeparator: \.isWhitespace).map(String.init)
                guard w.count >= 2 else { continue }
                if w[0] == "protect" { r.protect.append(w[1]) } else if w[0] == "allow", trusted { r.allow.append(w[1]) }
            }
            return r
        }
        static func load(_ path: String = path) -> Rules {
            let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return Rules() }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var s = stat()
            guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, let d = try? file.read(upToCount: 64_000) else { return Rules() }
            return parse(String(decoding: d, as: UTF8.self), trusted: s.st_uid == 0 && s.st_mode & 0o022 == 0)
        }
    }

    private struct Process: Hashable { let pid: pid_t, started: UInt64 }
    private static let lock = NSLock()
    private static var known: [Process: Identity] = [:]

    static func identity(pid: pid_t) -> Identity {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size
        // The start time tells a reused pid apart.
        let key = Process(pid: pid, started: got ? info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec : 0)
        lock.lock(); let hit = known[key]; lock.unlock()
        if got, let hit { return hit }
        var code: SecCode?
        SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code)
        var still: SecStaticCode?
        if let code { SecCodeCopyStaticCode(code, [], &still) }
        var i = signature(still)
        if let a = NSRunningApplication(processIdentifier: pid) {
            i.bundle = a.bundleIdentifier ?? i.bundle
            i.name = a.localizedName ?? i.name
        }
        // A program that is still starting may not be known to AppKit yet, so only a full answer is kept.
        if got, !i.bundle.isEmpty { lock.lock(); if known.count > 2000 { known = [:] }; known[key] = i; lock.unlock() }
        return i
    }
    static func identity(app url: URL) -> Identity {
        var code: SecStaticCode?
        SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        var i = signature(code)
        i.bundle = Bundle(url: url)?.bundleIdentifier ?? i.bundle
        i.name = url.deletingPathExtension().lastPathComponent
        return i
    }
    /// Read without checking that the signature is valid: a broken one must not take an app off the list.
    private static func signature(_ code: SecStaticCode?) -> Identity {
        var raw: CFDictionary?
        guard let code, SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &raw) == errSecSuccess, let d = raw as? [String: Any] else { return Identity() }
        let plist = d[kSecCodeInfoPList as String] as? [String: Any]
        let id = d[kSecCodeInfoIdentifier as String] as? String ?? ""
        return Identity(bundle: plist?["CFBundleIdentifier"] as? String ?? "", signed: id, team: d[kSecCodeInfoTeamIdentifier as String] as? String ?? "", name: id)
    }

    private static func refusal(_ i: Identity) -> ToolError {
        isDialog(i) || matches(i.bundle, system) || matches(i.signed, system)
            ? ToolError("This is a macOS sign-in or permission window. Axon never reads or operates those. Ask the user to answer it.")
            : ToolError("\(TreePruner.clean(i.name)) is protected. Axon never reads or operates it. Ask the user to do this part.")
    }

    private static var hidden: [pid_t: (yes: Bool, at: UInt64)] = [:]
    /// True when nothing of this process may reach the model. Asked for every element of a window, so the answer is kept for a second.
    public static func hides(_ pid: pid_t) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock(); let last = hidden[pid]; lock.unlock()
        if let last, now - last.at < 1_000_000_000 { return last.yes }
        let yes = isProtected(identity(pid: pid), .load())
        lock.lock(); hidden[pid] = (yes, now); lock.unlock()
        return yes
    }
    /// Before reading, capturing or moving an app's windows.
    public static func read(pid: pid_t) throws {
        let i = identity(pid: pid)
        if isProtected(i, .load()) { throw refusal(i) }
    }
    /// Before opening an app by name, path or bundle identifier.
    static func open(_ name: String) throws {
        guard let url = locate(name) else { return } // the running app is checked again once it is open
        let i = identity(app: url)
        if isProtected(i, .load()) { throw refusal(i) }
    }
    private static func locate(_ name: String) -> URL? {
        if name.hasPrefix("/") { return URL(fileURLWithPath: name) }
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return u }
        let file = name.hasSuffix(".app") ? name : name + ".app"
        return (Apps.folders + ["/System/Library/CoreServices/Applications", "/System/Library/CoreServices"]).map { URL(fileURLWithPath: $0 + "/" + file) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Input

    /// macOS turns this on while a password is typed, so that no other program can listen in.
    static func secureInput() throws {
        guard IsSecureEventInputEnabled() else { return }
        let holder = secureInputHolder().map { TreePruner.clean(identity(pid: $0).name) } ?? ""
        let who = holder.isEmpty ? "macOS does not say which app turned it on" : "macOS names \(holder) as the app that turned it on"
        throw ToolError(
            "Secure keyboard entry is on, which usually means a password is being typed. Axon does not click or type until it is off. \(who). If no password field is open, the user can quit that app."
        )
    }
    /// macOS sometimes names the wrong app here, so this is only for the message.
    static func secureInputHolder() -> pid_t? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]]
        return users?.lazy.compactMap { ($0["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value }.first { $0 > 0 }
    }

    static func isSecure(_ e: AXUIElement) -> Bool { LiveElement.string(e, kAXSubroleAttribute) == kAXSecureTextFieldSubrole }
    private static let password = ToolError("This is a password field. Axon never types or clicks there. Ask the user to fill it in.")

    /// Before clicking, setting or typing into this element.
    public static func input(_ e: AXUIElement) throws {
        try secureInput()
        var pid: pid_t = 0
        AXUIElementGetPid(e, &pid)
        try read(pid: pid)
        if isSecure(e) { throw password }
        if (LiveElement.copy(e, kAXMenuItemCmdCharAttribute) as? String)?.uppercased() == "V" { try paste() }
    }

    /// Before key presses. Without a pid they go to the app in front.
    public static func keyboard(_ chord: Chord? = nil, to pid: pid_t? = nil) throws {
        try secureInput()
        if let pid { try read(pid: pid) } else { try noDialog() }
        if let p = pid ?? Apps.frontmost()?.pid {
            let i = identity(pid: p)
            if i.bundle == Apps.ownUI { throw ToolError("Axon's own window is in front, so no keys were sent.") }
            try read(pid: p)
            // Part of a window can belong to another process.
            if let e = LiveElement.child(AXUIElementCreateApplication(p), kAXFocusedUIElementAttribute) { try input(e) }
        }
        if let chord, chord.key == 9, chord.modifiers.contains(.command) { try paste() }
    }

    /// Before a mouse click at this point of the screen.
    public static func pointer(at p: CGPoint) throws {
        try secureInput()
        // Some system dialogs are invisible to accessibility, so this asks for the windows, down to the first ordinary one.
        for w in windows() where w.alpha > 0 && w.frame.contains(p) {
            let i = identity(pid: w.pid)
            if !matches(i.bundle, system), isProtected(i, .load()) { throw refusal(i) }
            if w.layer == 0 { return }
        }
    }

    /// Password managers mark what they copy. Pasting it would hand it to whatever page is open.
    private static func paste() throws {
        if NSPasteboard.general.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true {
            throw ToolError("The clipboard holds a password, so Axon does not paste it. Ask the user to paste it.")
        }
    }

    /// True while macOS asks for a password or a permission.
    static func isAsking() -> Bool { windows().contains { $0.alpha > 0 && $0.frame.height > 60 && $0.frame.width > 60 && isDialog(identity(pid: $0.pid)) } }

    private struct Window { let pid: pid_t, frame: CGRect, layer: Int, alpha: Double }
    /// Front to back.
    private static func windows() -> [Window] {
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return all.compactMap { w in
            guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, let b = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: b) else {
                return nil
            }
            return Window(pid: pid, frame: f, layer: w[kCGWindowLayer as String] as? Int ?? 0, alpha: (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1)
        }
    }
    /// A dialog, or a panel such as 1Password's Quick Access, can take the keys while another app counts as the one in front.
    private static func noDialog() throws {
        let rules = Rules.load()
        for w in windows() where w.alpha > 0 && w.frame.height > 60 && w.frame.width > 60 {
            let i = identity(pid: w.pid)
            if isDialog(i) || w.layer > 0 && !matches(i.bundle, system) && isProtected(i, rules) { throw refusal(i) }
        }
    }
}
