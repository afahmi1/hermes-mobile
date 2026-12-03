import UserNotifications

enum NotificationActions {
    static let replyCategory = UNNotificationCategory(identifier: "reply", actions: [
        UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                      textInputButtonTitle: "Send", textInputPlaceholder: "Reply…")
    ], intentIdentifiers: [])
}
