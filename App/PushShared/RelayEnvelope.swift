import CryptoKit
import Foundation

enum RelayEnvelope {
    static func open(_ encoded: String, with key: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
        guard let bytes = Data(base64Encoded: encoded), bytes.count >= 60 else {
            throw CocoaError(.coderReadCorrupt)
        }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: bytes.prefix(32))
        let secret = try key.sharedSecretFromKeyAgreement(with: peer)
        let symmetric = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
            sharedInfo: Data("Prometheus push v1".utf8), outputByteCount: 32)
        let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(32))
        return try AES.GCM.open(box, using: symmetric)
    }
}
