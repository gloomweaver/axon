import Foundation
import Security

/// Where secret values live. Tests use one in memory, or the Keychain under a service of their own.
public protocol SecretStore: Sendable {
    func get(_ service: String, _ account: String) throws -> String?
    func set(_ service: String, _ account: String, _ value: String) throws
    func remove(_ service: String, _ account: String) throws
    func removeAll(_ service: String) throws
}

public struct Keychain: SecretStore {
    public init() {}
    private func query(_ service: String, _ account: String? = nil) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        q[kSecAttrAccount] = account
        return q
    }
    private func check(_ s: OSStatus) throws {
        guard s == errSecSuccess else { throw AxonError("The Keychain answered: \(SecCopyErrorMessageString(s, nil).map { $0 as String } ?? "error \(s)")") }
    }
    public func get(_ service: String, _ account: String) throws -> String? {
        var out: CFTypeRef?
        let s = SecItemCopyMatching(query(service, account).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &out)
        if s == errSecItemNotFound { return nil }
        try check(s)
        return (out as? Data).map { String(decoding: $0, as: UTF8.self) }
    }
    public func set(_ service: String, _ account: String, _ value: String) throws {
        let data = [kSecValueData: Data(value.utf8)] as [CFString: Any]
        let s = SecItemUpdate(query(service, account) as CFDictionary, data as CFDictionary)
        if s != errSecItemNotFound { return try check(s) }
        try check(SecItemAdd(query(service, account).merging(data) { $1 }.merging([kSecAttrLabel: "Axon: \(account)"]) { $1 } as CFDictionary, nil))
    }
    public func remove(_ service: String, _ account: String) throws {
        let s = SecItemDelete(query(service, account) as CFDictionary)
        if s != errSecItemNotFound { try check(s) }
    }
    public func removeAll(_ service: String) throws {
        while case let s = SecItemDelete(query(service) as CFDictionary), s != errSecItemNotFound { try check(s) }
    }
}
