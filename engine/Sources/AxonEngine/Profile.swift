import Foundation

/// What one sandbox may see of this Mac, from ~/.axon/profiles/<name>/profile.json. It never holds secret values.
public struct Profile: Codable, Equatable, Sendable {
    public struct Browser: Codable, Equatable, Sendable {
        public var enabled = false, engine = "chromium"
        public init(enabled: Bool = false) { self.enabled = enabled }
    }
    public struct Mount: Codable, Equatable, Sendable {
        public var host: String, guest: String, allowSensitive: Bool?
        enum CodingKeys: String, CodingKey {
            case host, guest
            case allowSensitive = "allow_sensitive"
        }
        public init(host: String, guest: String, allowSensitive: Bool? = nil) { self.host = host; self.guest = guest; self.allowSensitive = allowSensitive }
    }
    public struct Secret: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case proxy, env }
        public var env: String, keychainAccount: String, mode: Kind, allowDomains: [String]?
        enum CodingKeys: String, CodingKey {
            case env, mode
            case keychainAccount = "keychain_account"
            case allowDomains = "allow_domains"
        }
        public init(env: String, mode: Kind, allowDomains: [String]? = nil) { self.env = env; keychainAccount = env.lowercased(); self.mode = mode; self.allowDomains = allowDomains }
    }
    public var name: String, target: Mode, browser: Browser, mountsRO: [Mount], apps: [String], secrets: [Secret], egressAllowlist: [String]
    enum CodingKeys: String, CodingKey {
        case name, target, browser, apps, secrets
        case mountsRO = "mounts_ro"
        case egressAllowlist = "egress_allowlist"
    }

    public init(name: String, target: Mode = .vmMacOS) { self.name = name; self.target = target; browser = Browser(); mountsRO = []; apps = []; secrets = []; egressAllowlist = [] }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        target = try c.decode(Mode.self, forKey: .target)
        browser = try c.decodeIfPresent(Browser.self, forKey: .browser) ?? Browser()
        mountsRO = try c.decodeIfPresent([Mount].self, forKey: .mountsRO) ?? []
        apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
        secrets = try c.decodeIfPresent([Secret].self, forKey: .secrets) ?? []
        egressAllowlist = try c.decodeIfPresent([String].self, forKey: .egressAllowlist) ?? []
    }

    /// Reads and checks a manifest. A misspelled key is an error, because it could silently switch a protection off.
    public static func parse(_ data: Data, home: String = NSHomeDirectory()) throws -> Profile {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? JSON else { throw AxonError("profile.json is not a JSON object.") }
        try known(j, ["name", "target", "browser", "mounts_ro", "apps", "secrets", "egress_allowlist"], "profile.json")
        try known(j["browser"] as? JSON ?? [:], ["enabled", "engine"], "browser")
        for m in j["mounts_ro"] as? [JSON] ?? [] { try known(m, ["host", "guest", "allow_sensitive"], "mounts_ro") }
        for s in j["secrets"] as? [JSON] ?? [] { try known(s, ["env", "keychain_account", "mode", "allow_domains"], "secrets") }
        let p: Profile
        do { p = try JSONDecoder().decode(Profile.self, from: data) } catch let e as DecodingError { throw AxonError("profile.json is not valid: \(Self.explain(e))") }
        try p.validate(home: home)
        return p
    }
    private static func known(_ j: JSON, _ keys: Set<String>, _ place: String) throws {
        if let k = j.keys.sorted().first(where: { !keys.contains($0) }) { throw AxonError("Unknown key \"\(k)\" in \(place).") }
    }
    private static func explain(_ e: DecodingError) -> String {
        switch e {
        case .keyNotFound(let k, let c): return "\"\((c.codingPath + [k]).map(\.stringValue).joined(separator: "."))\" is missing."
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c): return "\"\(c.codingPath.map(\.stringValue).joined(separator: "."))\": \(c.debugDescription)"
        @unknown default: return "\(e)"
        }
    }

    public static func check(name: String) throws {
        guard name.has(#"\A[A-Za-z0-9_-]{1,64}\z"#) else { throw AxonError("A profile name can only have letters, digits, - and _.") }
    }
    static func isDomain(_ s: String) -> Bool { s.count <= 253 && s.has(#"\A([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]\z"#) }

    public func validate(home: String = NSHomeDirectory()) throws {
        try Self.check(name: name)
        guard target.isVM else { throw AxonError("The target of a profile must be vm_macos or vm_linux.") }
        guard browser.engine == "chromium" else { throw AxonError("The only browser engine is chromium.") }
        for m in mountsRO {
            _ = try HostPath.check(m.host, allowSensitive: m.allowSensitive == true, home: home)
            guard m.guest.hasPrefix("/"), m.guest.count > 1, !m.guest.components(separatedBy: "/").contains(".."), !m.guest.has(#"[\x00-\x1f]"#) else {
                throw AxonError("The guest path \(m.guest) must be a full path without \"..\".")
            }
        }
        if !apps.isEmpty, target != .vmMacOS { throw AxonError("apps only work with vm_macos.") }
        for a in apps {
            guard try HostPath.check(a, home: home).hasSuffix(".app") else { throw AxonError("\(a) is not an app.") }
        }
        if let d = egressAllowlist.first(where: { !Self.isDomain($0.hasPrefix("*.") ? String($0.dropFirst(2)) : $0) }) { throw AxonError("\"\(d)\" in egress_allowlist is not a domain. Use api.example.com or *.example.com, in lower case.") }
        for s in secrets {
            guard s.env.has(#"\A[A-Za-z_][A-Za-z0-9_]*\z"#), !s.env.has(#"(?i)\A(PATH|HOME|USER|SHELL|IFS|ENV|BASH_ENV|ZDOTDIR|DYLD_.*|LD_.*|.*_PROXY)\z"#) else { throw AxonError("\"\(s.env)\" cannot be the name of a secret.") }
            guard !s.keychainAccount.isEmpty else { throw AxonError("\(s.env) needs a keychain_account.") }
            let domains = s.allowDomains ?? []
            if s.mode == .proxy, domains.isEmpty { throw AxonError("\(s.env) uses the proxy, so it needs allow_domains.") }
            if s.mode == .env, !domains.isEmpty { throw AxonError("\(s.env) uses env, where allow_domains has no effect. Remove it, or use proxy.") }
            for d in domains {
                guard Self.isDomain(d) else { throw AxonError("\"\(d)\" in allow_domains is not a domain. Use a full name such as api.example.com, in lower case.") }
                guard allows(d) else { throw AxonError("\(s.env) is for \(d), which is not in egress_allowlist.") }
            }
        }
        if Set(secrets.map(\.env)).count != secrets.count { throw AxonError("Two secrets have the same name.") }
    }

    /// Whether the sandbox may reach this host at all.
    public func allows(_ host: String) -> Bool { egressAllowlist.isEmpty || egressAllowlist.contains { $0 == host || $0.hasPrefix("*.") && host.hasSuffix($0.dropFirst()) } }
}

/// Paths on this Mac that a profile may share.
public enum HostPath {
    /// Below the home folder. Sharing one of these, or a folder around it, gives away accounts.
    static let sensitive = [
        ".ssh", ".aws", ".azure", ".gnupg", ".kube", ".docker", ".netrc", ".git-credentials", ".npmrc", ".pypirc", ".password-store", ".vault-token", ".terraform.d", ".axon",
        ".config/gcloud", ".config/gh", ".config/git/credentials", ".config/op", ".config/1Password", ".claude", ".claude.json", ".codex", ".mozilla", ".zsh_history", ".bash_history",
        "Library/Keychains", "Library/Safari", "Library/Cookies", "Library/Mail", "Library/Messages", "Library/Accounts", "Library/HTTPStorages", "Library/Containers", "Library/Group Containers",
        "Library/Application Support/Google", "Library/Application Support/Chromium", "Library/Application Support/BraveSoftware", "Library/Application Support/Microsoft Edge",
        "Library/Application Support/Arc", "Library/Application Support/Vivaldi", "Library/Application Support/com.operasoftware.Opera", "Library/Application Support/Firefox",
        "Library/Application Support/Zen", "Library/Application Support/1Password", "Library/Application Support/Bitwarden", "Library/Application Support/com.apple.TCC",
    ]
    static let system = ["/Library/Keychains", "/private/var/db", "/private/etc/master.passwd"]

    static func real(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
    /// Returns the path with every link followed. A path that does not exist yet is returned as written.
    static func check(_ path: String, allowSensitive: Bool = false, home: String = NSHomeDirectory()) throws -> String {
        let full = path == "~" ? home : path.hasPrefix("~/") ? home + path.dropFirst() : path
        guard full.hasPrefix("/"), !full.has(#"[\x00-\x1f:]"#) else { throw AxonError("\(path) must be a full path, or start with ~/, and have no colon in it.") }
        // The path as written, and where its links lead.
        let written = (full as NSString).standardizingPath, real = real(full)
        if !allowSensitive {
            let secret = system + sensitive.map { "\(home)/\($0)" }
            for s in secret + secret.compactMap(Self.real) {
                for p in [written, real].compactMap({ $0 }) where within(p, s) || within(s, p) {
                    throw AxonError("\(path) would share \(s.replacingOccurrences(of: home, with: "~")), which can hold passwords or signed-in accounts. Share something smaller, or set \"allow_sensitive\": true for it.")
                }
            }
        }
        // Without the folders in between, nobody can say where ".." leads.
        if real == nil, full.components(separatedBy: "/").contains("..") { throw AxonError("\(path) does not exist.") }
        return real ?? written
    }
    /// The usual disk format ignores case, so this does too.
    static func within(_ path: String, _ folder: String) -> Bool {
        let p = path.lowercased(), f = folder.lowercased()
        return p == f || p.hasPrefix(f.hasSuffix("/") ? f : f + "/")
    }
}

/// The profiles on this Mac.
public struct ProfileStore: Sendable {
    public let root: URL
    public var secrets: SecretStore
    public init(root: URL = Config.state.appendingPathComponent("profiles"), secrets: SecretStore = Keychain()) { self.root = root; self.secrets = secrets }

    public func folder(_ name: String) -> URL { root.appendingPathComponent(name) }
    public func browser(_ name: String) -> URL { folder(name).appendingPathComponent("browser") }
    private func file(_ name: String) -> URL { folder(name).appendingPathComponent("profile.json") }

    public func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { (try? Profile.check(name: $0)) != nil && FileManager.default.fileExists(atPath: file($0).path) }.sorted()
    }
    /// Finds a profile by name. Speech has no capitals, hyphens or underscores, so those may differ.
    public func find(_ spoken: String) -> String? {
        func plain(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let all = names()
        if all.contains(spoken) { return spoken }
        let close = all.filter { plain($0) == plain(spoken) }
        return close.count == 1 ? close[0] : nil
    }
    public func unknown(_ name: String) -> AxonError {
        let all = names()
        return AxonError("There is no profile named \(name). " + (all.isEmpty ? "Make one with: axon profile create NAME" : "Available: \(all.joined(separator: ", "))."))
    }
    public func load(_ name: String) throws -> Profile {
        try Profile.check(name: name)
        guard let d = try? Data(contentsOf: file(name)) else { throw unknown(name) }
        let p = try Profile.parse(d)
        guard p.name == name else { throw AxonError("The profile in \(name) calls itself \(p.name).") }
        return p
    }
    public func save(_ p: Profile) throws {
        try p.validate()
        try FileManager.default.createDirectory(at: folder(p.name), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try e.encode(p).write(to: file(p.name), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(p.name).path)
    }
    @discardableResult
    public func create(_ name: String, target: Mode = .vmMacOS) throws -> Profile {
        try Profile.check(name: name)
        // Names that sound the same could not be told apart by voice.
        if let old = find(name) { throw AxonError("There is already a profile named \(old).") }
        let p = Profile(name: name, target: target)
        try save(p)
        return p
    }
    /// Removes the folder and the Keychain items. Works for a damaged profile too.
    public func delete(_ name: String) throws {
        try Profile.check(name: name)
        guard names().contains(name) else { throw unknown(name) }
        try secrets.removeAll(Self.service(name))
        try FileManager.default.removeItem(at: folder(name))
    }

    static func service(_ name: String) -> String { "dev.axon.profile.\(name)" }
    public func setSecret(_ name: String, _ secret: Profile.Secret, value: String) throws {
        guard !value.isEmpty else { throw AxonError("The secret is empty.") }
        var p = try load(name)
        p.secrets.removeAll { $0.env == secret.env }
        p.secrets.append(secret)
        try p.validate() // before anything reaches the Keychain
        try secrets.set(Self.service(name), secret.keychainAccount, value)
        try save(p)
    }
    public func deleteSecret(_ name: String, _ env: String) throws {
        var p = try load(name)
        guard let s = p.secrets.first(where: { $0.env == env }) else { throw AxonError("\(name) has no secret named \(env).") }
        p.secrets.removeAll { $0.env == env }
        try save(p)
        if !p.secrets.contains(where: { $0.keychainAccount == s.keychainAccount }) { try secrets.remove(Self.service(name), s.keychainAccount) }
    }
    public func value(_ profile: Profile, _ s: Profile.Secret) throws -> String {
        guard let v = try secrets.get(Self.service(profile.name), s.keychainAccount) else { throw AxonError("The Keychain has no value for \(s.env). Set it with: axon profile secret set \(profile.name) \(s.env)") }
        return v
    }
}
