import SwiftUI
import WidgetKit

struct StatusEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

/// Reads the snapshot the app writes to the App Group folder. The widget never makes a network request.
struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry { StatusEntry(date: Date(), snapshot: .preview()) }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(StatusEntry(date: Date(), snapshot: context.isPreview ? .preview() : current()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        let now = Date()
        // The app reloads the widget whenever something visible changes; this refresh only keeps relative times honest.
        completion(Timeline(entries: [StatusEntry(date: now, snapshot: current())], policy: .after(now.addingTimeInterval(30 * 60))))
    }

    private func current() -> WidgetSnapshot { AgentSurfaceGroup.store?.read() ?? .signedOut() }
}

struct StatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PrometheusStatus", provider: StatusProvider()) { entry in
            StatusWidgetView(snapshot: entry.snapshot, now: entry.date)
        }
        .configurationDisplayName("Hermes")
        .description("Your gateway's status and your most recent chats.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

struct StatusWidgetView: View {
    let snapshot: WidgetSnapshot
    let now: Date
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .containerBackground(for: .widget) { Thermocline.surface1 }
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryInline:
            Label("\(name) · \(snapshot.gateway.label)", systemImage: WidgetStyle.gatewaySymbol(snapshot.gateway))
                .widgetURL(AgentLinks.open)
        case .accessoryCircular:
            circular.widgetURL(firstLink)
        case .accessoryRectangular:
            rectangular.widgetURL(firstLink)
        case .systemSmall:
            small.widgetURL(firstLink)
        default:
            list(rows: family == .systemLarge ? 6 : 3)
        }
    }

    private var name: String {
        if snapshot.sample { return "Sample" }
        return snapshot.gatewayName.isEmpty ? "Hermes" : snapshot.gatewayName
    }

    private var accent: Thermocline.Accent { WidgetStyle.accent(snapshot.accent) }

    /// The chat that needs the person most, else the most recent one.
    private var firstLink: URL { snapshot.chats.first?.link ?? AgentLinks.open }

    // MARK: Lock Screen

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: snapshot.needsYou > 0 ? "hand.raised.fill" : WidgetStyle.gatewaySymbol(snapshot.gateway))
                    .font(.title3.weight(.semibold))
                if snapshot.running > 0 {
                    Text("\(snapshot.running)").font(.caption2.weight(.semibold)).monospacedDigit()
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenSummary)
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Image(systemName: WidgetStyle.gatewaySymbol(snapshot.gateway))
                Text("\(name) · \(snapshot.gateway.label)").font(.headline).lineLimit(1)
            }
            if let chat = snapshot.chats.first {
                Text(chat.title).font(.subheadline).lineLimit(1).privacySensitive()
                Text(WidgetStyle.chatWord(chat.state) ?? chat.bot).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Text(snapshot.gateway == .signedOut ? "Open Prometheus to sign in" : "No recent chats")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Home Screen

    private var header: some View {
        HStack(spacing: 6) {
            Circle().fill(WidgetStyle.gatewayColor(snapshot.gateway)).frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(name)
                .font(.subheadline.weight(.semibold)).tracking(-0.2)
                .foregroundStyle(Thermocline.text)
                .lineLimit(1)
            Spacer(minLength: 4)
            GodfireMark(monochrome: true).frame(width: 16, height: 16).foregroundStyle(Thermocline.text3)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), \(snapshot.gateway.label)")
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            WidgetStyle.label(snapshot.gateway.label).foregroundStyle(Thermocline.text2)
            Spacer(minLength: 0)
            if let chat = snapshot.chats.first {
                if let word = WidgetStyle.chatWord(chat.state) {
                    Label { Text(word) } icon: {
                        Image(systemName: WidgetStyle.chatSymbol(chat.state) ?? "sparkles")
                            .foregroundStyle(chat.state == .working ? accent.tint : accent.spark)
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Thermocline.text)
                    .lineLimit(1).minimumScaleFactor(0.8)
                }
                Text(chat.title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Thermocline.text)
                    .lineLimit(3)
                    .privacySensitive()
                if let at = chat.lastActive, chat.state == .idle {
                    Text(WidgetStyle.ago(at, now: now) == "now" ? "Just now" : WidgetStyle.ago(at, now: now) + " ago")
                        .font(Thermocline.Font.mono(11, relativeTo: .caption2))
                        .foregroundStyle(Thermocline.text3)
                }
            } else {
                Text(emptyText).font(.footnote).foregroundStyle(Thermocline.text2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func list(rows: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(WidgetStyle.gatewayColor(snapshot.gateway)).frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(name)
                            .font(.subheadline.weight(.semibold)).tracking(-0.2)
                            .foregroundStyle(Thermocline.text)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        WidgetStyle.label(snapshot.gateway.label).foregroundStyle(Thermocline.text2)
                        if snapshot.running > 0 {
                            WidgetStyle.label("· \(snapshot.running) active").foregroundStyle(Thermocline.text3)
                        }
                    }
                    .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                Link(destination: AgentLinks.newChat(profile: snapshot.defaultBot)) {
                    Image(systemName: "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accent.onFill)
                        .frame(width: 32, height: 32)
                        .background(accent.fill, in: Circle())
                }
                .accessibilityLabel("New chat")
            }
            .padding(.bottom, 6)
            if snapshot.chats.isEmpty {
                Spacer(minLength: 0)
                Text(emptyText).font(.footnote).foregroundStyle(Thermocline.text2)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(snapshot.chats.prefix(rows).enumerated()), id: \.element.id) { index, chat in
                        if index > 0 { Rectangle().fill(Thermocline.line).frame(height: 0.5) }
                        Link(destination: chat.link) { row(chat) }
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ chat: WidgetSnapshot.Chat) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(chat.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Thermocline.text)
                    .lineLimit(1)
                    .privacySensitive()
                HStack(spacing: 4) {
                    if let word = WidgetStyle.chatWord(chat.state) {
                        Image(systemName: WidgetStyle.chatSymbol(chat.state) ?? "sparkles")
                            .foregroundStyle(chat.state == .working ? accent.tint : accent.spark)
                        Text(word).foregroundStyle(Thermocline.text)
                    } else {
                        Text(chat.bot)
                    }
                }
                .font(Thermocline.Font.mono(11, relativeTo: .caption2))
                .foregroundStyle(Thermocline.text3)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let at = chat.lastActive, chat.state == .idle {
                Text(WidgetStyle.ago(at, now: now))
                    .font(Thermocline.Font.mono(11, relativeTo: .caption2))
                    .foregroundStyle(Thermocline.text3)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var emptyText: String {
        snapshot.gateway == .signedOut ? "Open Prometheus to sign in to your Hermes gateway." : "Your recent chats show here."
    }

    private var spokenSummary: String {
        var parts = ["\(name), \(snapshot.gateway.label)"]
        if snapshot.needsYou > 0 { parts.append("\(snapshot.needsYou) waiting for you") }
        if snapshot.running > 0 { parts.append("\(snapshot.running) active") }
        return parts.joined(separator: ", ")
    }
}
