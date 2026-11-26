import CryptoKit
import Foundation
import Security
import Network

/// A new ephemeral TLS identity for each server session. The clipboard carries
/// its public SPKI fingerprint. No shared private key ships in the application.
struct RemoteEditorIdentity {
    let identity: sec_identity_t
    let pin: String

    init() throws {
        let key = P256.Signing.PrivateKey()
        let ecdsaSHA256 = Data([0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])
        let name = Self.der(0x30, Self.der(0x31, Self.der(0x30, Data([0x06, 3, 0x55, 4, 3]) + Self.der(0x0c, Data("YouRec".utf8)))))
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyMMddHHmmss'Z'"
        func date(_ offset: Double) -> Data { Self.der(0x17, Data(clock.string(from: Date(timeIntervalSinceNow: offset)).utf8)) }
        let validity = Self.der(0x30, date(-3600) + date(86_400 * 7))
        let publicKey = key.publicKey.derRepresentation
        let serial = Data([0x01]) + Data(SHA256.hash(data: publicKey).prefix(15))
        let tbs = Self.der(0x30, Self.der(2, serial) + ecdsaSHA256 + name + validity + name + publicKey)
        let signature = try key.signature(for: tbs).derRepresentation
        let certificate = Self.der(0x30, tbs + ecdsaSHA256 + Self.der(3, Data([0]) + signature))
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let cert = SecCertificateCreateWithData(nil, certificate as CFData),
              let privateKey = SecKeyCreateWithData(key.x963Representation as CFData, attributes as CFDictionary, nil),
              let pair = SecIdentityCreate(nil, cert, privateKey), let local = sec_identity_create(pair)
        else { throw RemoteFailure(500, "Could not create a private connection.") }
        identity = local
        pin = "sha256//" + Data(SHA256.hash(data: publicKey)).base64EncodedString()
    }

    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        var length = body.count, out = Data([tag])
        if length < 128 { out.append(UInt8(length)) }
        else {
            var bytes = [UInt8]()
            while length > 0 { bytes.insert(UInt8(length & 255), at: 0); length >>= 8 }
            out.append(0x80 | UInt8(bytes.count)); out.append(contentsOf: bytes)
        }
        return out + body
    }
}
