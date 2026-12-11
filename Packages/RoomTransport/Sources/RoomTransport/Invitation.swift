import Foundation
import CryptoKit
import Security
import X509

enum JoinError: Error { case invalidInvitation, identity, frame, denied }

public struct RoomInvitation {
    let pin: Data
    let secret: Data

    init(pin: Data, secret: Data) {
        self.pin = pin
        self.secret = secret
    }

    // The room identifier is the digest of its fresh public key.
    public var qrPayload: String { "SG1." + (pin + secret).base64EncodedString() }
    public var serviceName: String { pin.prefix(16).map { String(format: "%02x", $0) }.joined() }
    public var manualCode: String { qrPayload }

    public init(qrData: Data) throws {
        guard qrData.count == 68, let text = String(data: qrData, encoding: .ascii) else {
            throw JoinError.invalidInvitation
        }
        try self.init(code: text)
    }

    public init(code: String) throws {
        guard code.utf8.count == 68, code.hasPrefix("SG1."),
              let bytes = Data(base64Encoded: String(code.dropFirst(4))), bytes.count == 48 else {
            throw JoinError.invalidInvitation
        }
        self.init(pin: Data(bytes.prefix(32)), secret: Data(bytes.suffix(16)))
    }

    func transcript(_ nonce: Data) -> Data {
        Data("Sugoroku/v1/client-join".utf8) + pin + nonce
    }
}

func randomBytes(_ count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw JoinError.identity }
    return Data(bytes)
}

func fingerprint(_ key: SecKey) -> Data? {
    guard let bytes = SecKeyCopyExternalRepresentation(key, nil) else { return nil }
    return Data(SHA256.hash(data: bytes as Data))
}

struct RoomIdentity {
    let tls: sec_identity_t
    let invitation: RoomInvitation

    init() throws {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let pub = SecKeyCopyPublicKey(key), let pin = fingerprint(pub) else { throw JoinError.identity }
        let signer = try Certificate.PrivateKey(key)
        let name = try DistinguishedName { CommonName("Sugoroku room") }
        let now = Date()
        let cert = try Certificate(version: .v3, serialNumber: .init(), publicKey: signer.publicKey,
            notValidBefore: now.addingTimeInterval(-300), notValidAfter: now.addingTimeInterval(86400 * 365),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
            }, issuerPrivateKey: signer)
        let leaf = try SecCertificate.makeWithCertificate(cert)
        guard let identity = SecIdentityCreate(nil, leaf, key), let tls = sec_identity_create(identity) else {
            throw JoinError.identity
        }
        self.tls = tls
        invitation = RoomInvitation(pin: pin, secret: try randomBytes(16))
    }
}
