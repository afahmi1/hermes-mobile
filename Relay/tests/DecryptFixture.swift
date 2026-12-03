import CryptoKit
import Foundation

@main struct DecryptFixture {
    static func main() throws {
        let values = CommandLine.arguments
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64Encoded: values[1])!)
        let plaintext = try RelayEnvelope.open(values[2], with: privateKey)
        let payload = try JSONDecoder().decode([String: String].self, from: plaintext)
        precondition(payload["body"] == "Encrypted fixture 🔑")
        let other = Curve25519.KeyAgreement.PrivateKey()
        precondition((try? RelayEnvelope.open(values[2], with: other)) == nil)
    }
}
