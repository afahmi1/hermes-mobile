import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler finish: @escaping (UNNotificationContent) -> Void) {
        guard let blob = request.content.userInfo["sealed"] as? String,
              let key = try? RelayDeviceKey.load(create: false),
              let data = try? RelayEnvelope.open(blob, with: key),
              let content = Self.preview(data, fallback: request.content) else {
            finish(request.content)
            return
        }
        finish(content)
    }

    static func preview(_ data: Data, fallback: UNNotificationContent) -> UNNotificationContent? {
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let aps = payload["aps"] as? [String: Any],
              let alert = aps["alert"] as? [String: String],
              let title = alert["title"], let body = alert["body"],
              let content = fallback.mutableCopy() as? UNMutableNotificationContent else { return nil }
        content.title = title
        content.subtitle = alert["subtitle"] ?? ""
        content.body = body
        content.threadIdentifier = aps["thread-id"] as? String ?? ""
        content.categoryIdentifier = aps["category"] as? String ?? ""
        content.interruptionLevel = ["time-sensitive": .timeSensitive, "passive": .passive][aps["interruption-level"] as? String ?? ""] ?? .active
        content.sound = aps["sound"] as? String == "default" ? .default : nil
        content.badge = aps["badge"] as? NSNumber
        content.relevanceScore = aps["relevance-score"] as? Double ?? 0
        content.userInfo = payload
        return content
    }
}
