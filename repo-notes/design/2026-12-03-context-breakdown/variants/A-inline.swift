import SwiftUI

/// One color per category. The fixed overhead every request carries is neutral (silver steps and wing);
/// the conversation takes the series colors, with gold, the screen's one spark, on tool results.
enum ContextPalette {
    static func color(_ id: String) -> Color {
        switch id {
        case "instructions": return Thermocline.Accent.silver.tintToken.color
        case "tools": return Thermocline.Accent.silver.tintToken.color.opacity(0.62)
        case "skills": return Thermocline.Accent.silver.tintToken.color.opacity(0.36)
        case "memory": return Thermocline.Accent.wing.tintToken.color
        case "summary": return Thermocline.Accent.plum.tintToken.color
        case "user": return Thermocline.Accent.crown.tintToken.color
        case "replies": return Thermocline.Accent.green.tintToken.color
        case "thinking": return Thermocline.Accent.chestnut.tintToken.color
        case "tool_results": return Thermocline.Accent.gold.tintToken.color
        case "attachments": return Thermocline.Accent.cheek.tintToken.color
        default: return Thermocline.text3
        }
    }
}

/// The window as one bar: each category's share in its color, free space as the empty track. Thermocline
/// draws it in finch bars (2 pt on, 2 pt off); Classic as a continuous capsule.
struct ContextStackedBar: View {
    let reading: ContextBreakdown
    var height: CGFloat = 12

    var body: some View {
        let parts = ContextFormat.ordered(reading.categories).map { (ContextPalette.color($0.id), reading.fraction($0.tokens)) }
        Canvas { ctx, size in
            if HMTheme.isThermocline {
                let columns = max(Int(size.width / 4), 1)
                var bounds: [(Color, Int)] = []
                var start = 0.0
                for (color, share) in parts {
                    start += share
                    bounds.append((color, Int((start * Double(columns)).rounded())))
                }
                for i in 0..<columns {
                    let color = bounds.first { i < $0.1 }?.0 ?? Thermocline.text3.opacity(0.35)
                    ctx.fill(Path(CGRect(x: CGFloat(i) * 4, y: 0, width: 2, height: size.height)), with: .color(color))
                }
            } else {
                let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
                ctx.fill(track, with: .color(Color(uiColor: .tertiarySystemFill)))
                ctx.clip(to: track)
                var x = 0.0
                for (color, share) in parts {
                    let w = share * size.width
                    ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(color))
                    x += w
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// One legend row: swatch, label, size and share of the window.
struct ContextLegendRow: View {
    let reading: ContextBreakdown
    let category: ContextBreakdown.Category
    var showMeaning = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
            RoundedRectangle(cornerRadius: 2).fill(ContextPalette.color(category.id))
                .frame(width: 10, height: 10)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            AdaptiveTitleRow {
                VStack(alignment: .leading, spacing: 2) {
                    Text(category.label).font(.subheadline)
                    if showMeaning, let meaning = ContextFormat.meaning(category.id) {
                        Text(meaning).font(.caption).foregroundStyle(HMDesign.text2)
                    }
                }
            } trailing: {
                Text(ContextFormat.tokens(category.tokens))
                    .font(HMDesign.number(.subheadline)).foregroundStyle(HMDesign.ink)
                    + Text("  \(Self.share(reading.share(category.tokens)))")
                    .font(HMDesign.number(.caption)).foregroundStyle(HMDesign.text2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(category.label), \(ContextFormat.spoken(category.tokens)) tokens, "
                            + "\(Self.share(reading.share(category.tokens)).replacingOccurrences(of: "%", with: " percent")) of what's in use")
    }

    static func share(_ fraction: Double) -> String {
        let percent = fraction * 100
        return percent > 0 && percent < 1 ? "<1%" : "\(Int(percent.rounded()))%"
    }
}

/// The context part of the chat's sheet: how full, what fills it, the biggest single things, and a way out.
struct ContextSection: View {
    let profile: String
    let session: String
    @State private var store = ContextStore.shared
    @State private var confirming = false
    @State private var supported = true

    private var reading: ContextBreakdown? { store.reading(profile, session) }

    var body: some View {
        if supported {
            Section {
                if let reading {
                    summary(reading)
                    ForEach(ContextFormat.ordered(reading.categories)) { ContextLegendRow(reading: reading, category: $0) }
                    if !reading.biggest.isEmpty { biggest(reading) }
                    compactRow(reading)
                } else if let error = store.error(profile, session) {
                    Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(HMDesign.text2)
                } else {
                    HStack(spacing: HMDesign.small) {
                        ProgressView()
                        Text("Measuring this chat…").foregroundStyle(HMDesign.text2)
                    }
                }
            } header: { HMHeader("Context") } footer: {
                if let reading { Text(footer(reading)) }
            }
            .hmRows()
            .task(id: session) {
                supported = await store.checkSupport()
                if supported { await store.load(profile, session) }
            }
        }
    }

    private func summary(_ r: ContextBreakdown) -> some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            AdaptiveTitleRow {
                Text(r.headline).font(HMDesign.number(.title3, weight: .semibold)).foregroundStyle(HMDesign.ink)
            } trailing: {
                Text(r.detail).font(HMDesign.data).foregroundStyle(HMDesign.text2)
            }
            ContextStackedBar(reading: r)
        }
        .padding(.vertical, HMDesign.micro)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(r.spokenSummary)
        .accessibilityIdentifier("contextSummary")
    }

    private func biggest(_ r: ContextBreakdown) -> some View {
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            Text("Biggest single items").font(HMDesign.data).foregroundStyle(HMDesign.text2)
            ForEach(Array(r.biggest.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline) {
                    Circle().fill(ContextPalette.color(item.category)).frame(width: 6, height: 6)
                    Text(item.label.prefix(1).uppercased() + item.label.dropFirst()).font(.subheadline)
                    Spacer(minLength: HMDesign.small)
                    Text(ContextFormat.tokens(item.tokens)).font(HMDesign.number(.subheadline))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(item.label), \(ContextFormat.spoken(item.tokens)) tokens")
            }
        }
        .padding(.vertical, HMDesign.micro)
    }

    @ViewBuilder private func compactRow(_ r: ContextBreakdown) -> some View {
        if let c = r.compaction, c.isRunning {
            HStack(spacing: HMDesign.small) {
                ProgressView()
                Text(c.message ?? "Compacting…").font(.subheadline).foregroundStyle(HMDesign.text2)
            }
            .accessibilityElement(children: .combine)
        } else if r.canCompact {
            Button {
                confirming = true
            } label: {
                Label("Compact chat", systemImage: "arrow.down.right.and.arrow.up.left").hmTouchTarget()
            }
            .disabled(r.running)
            .accessibilityHint("Summarizes earlier turns to free space. Asks first.")
            .confirmationDialog("Compact this chat?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Compact chat") { Task { await store.compact(profile, session) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Hermes summarizes the earlier turns and keeps the recent ones, like /compress. You can still scroll back through everything here.")
            }
            if let c = r.compaction, let message = c.message {
                Label(message, systemImage: c.failed ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.footnote).foregroundStyle(HMDesign.text2)
            }
        }
    }

    private func footer(_ r: ContextBreakdown) -> String {
        var lines: [String] = []
        if r.running { lines.append("Hermes is replying. You can compact when it finishes.") }
        if !r.canCompact { lines.append("To make room, send /compress in this chat.") }
        lines.append(r.measured ? "The total is Hermes's measurement. The split is estimated from the chat's messages."
                     : "Estimated from the chat's messages. Hermes measures it after its next reply.")
        return lines.joined(separator: " ")
    }
}

/// The Status tab's thin per-chat bar: how full that chat's context is, at a glance.
struct ContextMiniBar: View {
    let profile: String
    let session: String
    @State private var store = ContextStore.shared

    var body: some View {
        Group {
            if let r = store.reading(profile, session), let percent = r.percent {
                HStack(spacing: HMDesign.small) {
                    HMBar(fraction: Double(percent) / 100, tint: UsageWords.severity(Double(percent), spark: false))
                        .frame(maxWidth: 120)
                    Text("\(percent)% context").font(HMDesign.data).foregroundStyle(UsageWords.textColor(Double(percent)))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Context \(percent) percent full")
            }
        }
        .task(id: session) { await store.load(profile, session, peek: true, maxAge: 60) }
    }
}
