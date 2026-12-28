import CryptoKit
import Foundation
import Security

/// Where the main key is kept.
protocol KeyPlace: Sendable {
    /// Nil when there is none. With `ask`, macOS may ask the person. Without it, a key that needs a question counts as refused.
    func read(ask: Bool) throws -> Data?
    func write(_ key: Data) throws
    func remove() throws
}

/// One main key protects what Axon keeps on this Mac. Each use gets a key of its own, made from the main one, so that none can stand in for another.
public final class Keys: @unchecked Sendable {
    public static let shared = Keys(KeychainPlace(), mark: Config.state.appendingPathComponent("key-mark"))
    public enum Problem: LocalizedError, Equatable {
        /// There has never been a key.
        case none
        /// There was one, and things may be protected with it.
        case lost
        case refused
        public var errorDescription: String? {
            switch self {
            case .none: "Axon has no key yet."
            case .lost: "Axon's key is gone from the Keychain. What was encrypted with it cannot be read any more."
            case .refused: "macOS does not let Axon read its key from the Keychain."
            }
        }
    }
    private let place: KeyPlace, mark: URL, lock = NSLock()
    private var main: SymmetricKey?
    /// `mark` is a file that tells a lost or replaced key from one that never was. It says nothing about the key itself.
    init(_ place: KeyPlace, mark: URL) { self.place = place; self.mark = mark }

    /// The key for one use. It never makes a main key.
    public func key(for use: String, ask: Bool = false) throws -> SymmetricKey { try lock.withLock { Self.derive(try find(ask), use) } }
    /// Makes the main key if there has never been one.
    public func make() throws {
        try lock.withLock { do { _ = try find(true) } catch Problem.none { try create() } }
    }
    /// Gives up a lost key. Only after the person agreed, because nothing that it protected can be read again.
    public func startOver() throws {
        try lock.withLock {
            main = nil
            try place.remove()
            try? FileManager.default.removeItem(at: mark)
            try create()
        }
    }

    private func create() throws {
        let k = SymmetricKey(size: .bits256)
        try place.write(k.withUnsafeBytes { Data($0) })
        try note(k)
        main = k
    }
    private func find(_ ask: Bool) throws -> SymmetricKey {
        if let main { return main }
        let known = try? Data(contentsOf: mark)
        guard let d = try place.read(ask: ask) else { throw known == nil ? Problem.none : .lost }
        let k = SymmetricKey(data: d)
        if known == nil { try note(k) } else if known != Self.fingerprint(k) { throw Problem.lost }
        main = k
        return k
    }
    private func note(_ k: SymmetricKey) throws {
        try FileManager.default.createDirectory(at: mark.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fingerprint(k).write(to: mark, options: .atomic)
    }
    private static func derive(_ k: SymmetricKey, _ use: String) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: k, info: Data("axon.\(use)".utf8), outputByteCount: 32) }
    private static func fingerprint(_ k: SymmetricKey) -> Data { derive(k, "mark").withUnsafeBytes { Data($0) } }
}

/// The login Keychain. macOS lets only the program that made the entry read it without a question. Without a certificate, an
/// update of Axon counts as another program. A signed Axon can state here that its signature decides, and write the key again.
struct KeychainPlace: KeyPlace {
    var service = "dev.axon.app"
    private var entry: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "main key"] }

    func read(ask: Bool) throws -> Data? {
        SecKeychainSetUserInteractionAllowed(ask)
        defer { SecKeychainSetUserInteractionAllowed(true) }
        var out: CFTypeRef?
        let code = SecItemCopyMatching(entry.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { a, _ in a } as CFDictionary, &out)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let d = out as? Data else { throw Keys.Problem.refused }
        return d
    }
    func write(_ key: Data) throws {
        try check(SecItemAdd(entry.merging([kSecValueData: key, kSecAttrLabel: "Axon", kSecAttrDescription: "encryption key"]) { a, _ in a } as CFDictionary, nil))
    }
    func remove() throws {
        let code = SecItemDelete(entry as CFDictionary)
        if code != errSecItemNotFound { try check(code) }
    }
    private func check(_ code: OSStatus) throws {
        guard code == errSecSuccess else { throw AxonError("The Keychain refused: \(SecCopyErrorMessageString(code, nil) as String? ?? "\(code)")") }
    }
}

/// Encrypts one request with a key of its own. That key is stored with the request, locked with Axon's key, and deleted with it.
struct RequestLock {
    private let key: SymmetricKey, id: String
    /// What is stored with the request.
    let locked: Data

    init(new id: String, _ axon: SymmetricKey) throws {
        self.id = id
        key = SymmetricKey(size: .bits256)
        locked = try AES.GCM.seal(key.withUnsafeBytes { Data($0) }, using: axon, authenticating: Data(id.utf8)).combined!
    }
    init(_ id: String, _ locked: Data, _ axon: SymmetricKey) throws {
        self.id = id; self.locked = locked
        key = SymmetricKey(data: try AES.GCM.open(.init(combined: locked), using: axon, authenticating: Data(id.utf8)))
    }
    /// `name` says which part this is, so that parts cannot be swapped.
    func seal(_ d: Data, _ name: String) throws -> Data { try AES.GCM.seal(d, using: key, authenticating: Data("\(id) \(name)".utf8)).combined! }
    func open(_ d: Data, _ name: String) throws -> Data { try AES.GCM.open(.init(combined: d), using: key, authenticating: Data("\(id) \(name)".utf8)) }
}
