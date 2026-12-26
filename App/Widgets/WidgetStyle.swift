import SwiftUI

/// Thermocline roles for the widget extension. The app's DesignSystem.swift depends on app state, so the extension
/// maps the same vendored tokens (Thermocline.swift) here.
enum WidgetStyle {
    static func accent(_ raw: String) -> Thermocline.Accent { Thermocline.Accent(rawValue: raw) ?? .crown }

    /// One mono label: uppercase 11 pt, 1.3 pt tracking.
    static func label(_ text: String) -> some View {
        Text(text).font(Thermocline.Font.label).textCase(.uppercase).tracking(1.3)
    }

    /// The color of a state mark. Gold (spark) is reserved for "Hermes is waiting on you", once per view.
    static func mark(_ phase: AgentActivityAttributes.ContentState.Phase, accent: Thermocline.Accent) -> Color {
        switch phase {
        case .working: return accent.tint
        case .approval, .question: return accent.spark
        case .done: return Thermocline.success
        case .failed: return Thermocline.danger
        case .stopped: return Thermocline.text3
        }
    }

    /// Dark-island variant: the Dynamic Island is always black.
    static func islandMark(_ phase: AgentActivityAttributes.ContentState.Phase, accent: Thermocline.Accent) -> Color {
        switch phase {
        case .working: return accent.tint(for: .dark)
        case .approval, .question: return accent.spark(for: .dark)
        case .done: return Color(red: 0xA3 / 255, green: 0xC5 / 255, blue: 0x4F / 255)
        case .failed: return Color(red: 0xE6 / 255, green: 0x2F / 255, blue: 0x10 / 255)
        case .stopped: return Thermocline.Palette.text3Token.color(for: .dark)
        }
    }

    static func symbol(_ phase: AgentActivityAttributes.ContentState.Phase, step: AgentActivityAttributes.Step.Kind) -> String {
        switch phase {
        case .approval: return "hand.raised.fill"
        case .question: return "questionmark.bubble.fill"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .stopped: return "stop.circle.fill"
        case .working:
            switch step {
            case .tool: return "terminal.fill"
            case .sending: return "arrow.up.circle.fill"
            case .reconnecting, .offline: return "wifi.exclamationmark"
            case .waiting: return "hourglass"
            case .stopping: return "stop.circle"
            default: return "sparkles"
            }
        }
    }

    static func phaseWord(_ phase: AgentActivityAttributes.ContentState.Phase) -> String {
        switch phase {
        case .working: return "Working"
        case .approval: return "Needs approval"
        case .question: return "Question"
        case .done: return "Done"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        }
    }

    // MARK: the wake phrase

    typealias Standby = StandbyActivityAttributes.ContentState

    /// Only the ear in the accent means that it listens. Warm: he has to open the app. Never gold, nobody waits for him.
    static func mark(_ card: Standby, stale: Bool, accent: Thermocline.Accent) -> Color {
        if card.asksForHim(stale: stale) { return Thermocline.warm }
        switch card.phase {
        case .listening, .conversation: return accent.tint
        case .starting, .call, .interrupted, .borrowed, .stopped, .expired: return Thermocline.text3
        }
    }

    static func symbol(_ card: Standby, stale: Bool) -> String {
        if card.asksForHim(stale: stale) { return "ear.trianglebadge.exclamationmark" }
        switch card.phase {
        case .listening: return "ear"
        case .conversation: return "waveform"
        case .starting: return "hourglass"
        case .call, .interrupted, .borrowed: return "pause.fill"
        case .stopped, .expired: return "clock"
        }
    }

    /// Beside the mark in the compact island, seven letters at most. None while it listens: that is most of the day, and the ear
    /// says it.
    static func word(_ card: Standby, stale: Bool) -> String? {
        if card.phase == .stopped { return "Stopped" }
        if card.asksForHim(stale: stale) { return "Check" }
        switch card.phase {
        case .starting, .listening, .stopped, .expired: return nil
        case .conversation: return "Talking"
        case .call, .interrupted, .borrowed: return "Paused"
        }
    }

    static func gatewayColor(_ gateway: WidgetSnapshot.Gateway) -> Color {
        switch gateway {
        case .online: return Thermocline.success
        case .degraded, .starting, .checking: return Thermocline.warm
        case .down, .unreachable, .signIn: return Thermocline.danger
        case .signedOut: return Thermocline.text3
        }
    }

    static func gatewaySymbol(_ gateway: WidgetSnapshot.Gateway) -> String {
        switch gateway {
        case .online: return "checkmark.circle.fill"
        case .degraded: return "exclamationmark.triangle.fill"
        case .starting, .checking: return "clock.fill"
        case .down, .unreachable: return "xmark.circle.fill"
        case .signIn: return "lock.fill"
        case .signedOut: return "person.crop.circle.badge.questionmark"
        }
    }

    static func chatSymbol(_ state: WidgetSnapshot.Chat.State) -> String? {
        switch state {
        case .idle: return nil
        case .working: return "sparkles"
        case .approval: return "hand.raised.fill"
        case .question: return "questionmark.bubble.fill"
        }
    }

    static func chatWord(_ state: WidgetSnapshot.Chat.State) -> String? {
        switch state {
        case .idle: return nil
        case .working: return "Working"
        case .approval: return "Needs approval"
        case .question: return "Question"
        }
    }

    /// "now", "5m", "3h", "2d": short enough for a widget row, refreshed with each timeline entry.
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86_400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86_400)d"
        }
    }

    /// "4:07" or "1:02:33" between two dates.
    static func elapsed(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
