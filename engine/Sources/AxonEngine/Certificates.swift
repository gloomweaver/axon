import CryptoKit
import Foundation
import Security

/// A certificate authority for one session. Its key exists only in the memory of this process, and the certificate
/// itself says that it is good for these domains only.
struct SessionCA {
    private let key = P256.Signing.PrivateKey(), name = DER.name("Axon session \(UUID().uuidString.prefix(8))"), domains: [String]
    let der: Data
    var pem: String { "-----BEGIN CERTIFICATE-----\n\(der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]))\n-----END CERTIFICATE-----\n" }

    init(domains: [String]) throws {
        self.domains = domains
        let permitted = DER.tlv(0xA0, domains.map { DER.seq(DER.tlv(0x82, Data($0.utf8))) }.reduce(Data(), +))
        der = try DER.certificate(
            issuer: name, subject: name, key: key.publicKey, signer: key,
            extensions: [
                DER.ext([2, 5, 29, 19], critical: true, DER.seq(DER.tlv(1, Data([0xFF])), DER.int(Data([0])))), // an authority, but not for other authorities
                DER.ext([2, 5, 29, 15], critical: true, DER.tlv(3, Data([1, 0x06]))), // may sign certificates
                DER.ext([2, 5, 29, 30], critical: true, DER.seq(permitted)),
                DER.ext([2, 5, 29, 14], DER.tlv(4, DER.id(key.publicKey))),
            ])
    }

    func identity(for host: String) throws -> SecIdentity {
        guard domains.contains(host) else { throw AxonError("No certificate may be made for \(host).") }
        let leaf = P256.Signing.PrivateKey()
        let cert = try DER.certificate(
            issuer: name, subject: DER.name(host), key: leaf.publicKey, signer: key,
            extensions: [
                DER.ext([2, 5, 29, 19], critical: true, DER.seq()),
                DER.ext([2, 5, 29, 15], critical: true, DER.tlv(3, Data([7, 0x80]))),
                DER.ext([2, 5, 29, 37], DER.seq(DER.oid([1, 3, 6, 1, 5, 5, 7, 3, 1]))), // for servers
                DER.ext([2, 5, 29, 17], DER.seq(DER.tlv(0x82, Data(host.utf8)))),
                DER.ext([2, 5, 29, 35], DER.seq(DER.tlv(0x80, DER.id(key.publicKey)))),
            ])
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let c = SecCertificateCreateWithData(nil, cert as CFData), let k = SecKeyCreateWithData(leaf.x963Representation as CFData, attributes, nil), let i = SecIdentityCreate(nil, c, k) else {
            throw AxonError("Could not make a certificate for \(host).")
        }
        return i
    }
}

/// Just enough of the X.509 encoding for the two certificates above.
private enum DER {
    static func tlv(_ tag: UInt8, _ body: Data) -> Data {
        if body.count < 128 { return Data([tag, UInt8(body.count)]) + body }
        let n = withUnsafeBytes(of: body.count.bigEndian) { Data($0.drop { $0 == 0 }) }
        return Data([tag, 0x80 | UInt8(n.count)]) + n + body
    }
    static func seq(_ parts: Data...) -> Data { tlv(0x30, parts.reduce(Data(), +)) }
    static func int(_ bytes: Data) -> Data { tlv(2, (bytes.first ?? 0) & 0x80 == 0 ? bytes : Data([0]) + bytes) }
    static func oid(_ n: [UInt64]) -> Data {
        var out = Data([UInt8(n[0] * 40 + n[1])])
        for v in n.dropFirst(2) {
            var part = [UInt8(v & 0x7F)], rest = v >> 7
            while rest > 0 { part.insert(UInt8(rest & 0x7F) | 0x80, at: 0); rest >>= 7 }
            out += part
        }
        return tlv(6, out)
    }
    static func ext(_ id: [UInt64], critical: Bool = false, _ value: Data) -> Data { seq(oid(id), critical ? tlv(1, Data([0xFF])) : Data(), tlv(4, value)) }
    static func name(_ common: String) -> Data { seq(tlv(0x31, seq(oid([2, 5, 4, 3]), tlv(0x0C, Data(common.utf8))))) }
    static func id(_ k: P256.Signing.PublicKey) -> Data { Data(Insecure.SHA1.hash(data: k.x963Representation)) }
    static func time(_ d: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(0x17, Data(f.string(from: d).utf8))
    }
    static func certificate(issuer: Data, subject: Data, key: P256.Signing.PublicKey, signer: P256.Signing.PrivateKey, extensions: [Data]) throws -> Data {
        let algorithm = seq(oid([1, 2, 840, 10045, 4, 3, 2]))
        let serial = Data([0x40 | UInt8.random(in: 0..<64)] + (0..<15).map { _ in UInt8.random(in: 0...255) })
        // The guest's clock can be off by a little.
        let body = seq(
            tlv(0xA0, int(Data([2]))), int(serial), algorithm, issuer, seq(time(Date(timeIntervalSinceNow: -86400)), time(Date(timeIntervalSinceNow: 7 * 86400))), subject,
            seq(seq(oid([1, 2, 840, 10045, 2, 1]), oid([1, 2, 840, 10045, 3, 1, 7])), tlv(3, Data([0]) + key.x963Representation)), tlv(0xA3, tlv(0x30, extensions.reduce(Data(), +))))
        return seq(body, algorithm, tlv(3, Data([0]) + (try signer.signature(for: body)).derRepresentation))
    }
}
