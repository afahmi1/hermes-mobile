import CryptoKit
import Foundation
import UserNotifications

@main struct DecryptFixture {
    static func main() throws {
        let values = CommandLine.arguments
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64Encoded: values[1])!)
        let plaintext = try RelayEnvelope.open(values[2], with: privateKey)
        let fallback = UNMutableNotificationContent()
        fallback.body = "New activity in Prometheus"
        let preview = NotificationService.preview(plaintext, fallback: fallback)
        precondition(preview?.body == "Encrypted fixture 🔑" && preview?.title == "Approval")
        precondition(preview?.threadIdentifier == "chat-thread" && preview?.categoryIdentifier == "reply")
        precondition(preview?.interruptionLevel == .timeSensitive && preview?.badge == 2)
        precondition(preview?.userInfo["session"] as? String == "test-session")
        precondition(NotificationService.preview(Data(), fallback: fallback) == nil)
        precondition(fallback.body == "New activity in Prometheus")
        let other = Curve25519.KeyAgreement.PrivateKey()
        precondition((try? RelayEnvelope.open(values[2], with: other)) == nil)
    }
}
