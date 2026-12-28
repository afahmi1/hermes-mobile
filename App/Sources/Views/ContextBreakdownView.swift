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

/// One legend row: swatch, label, size and share of what is in use; optionally what the category is.
struct ContextLegendRow: View {
    let reading: ContextBreakdown
    let category: ContextBreakdown.Category
    var showMeaning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
                RoundedRectangle(cornerRadius: 2).fill(ContextPalette.color(category.id))
                    .frame(width: 10, height: 10)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                AdaptiveTitleRow {
                    Text(category.label).font(.subheadline)
                } trailing: {
                    Text(ContextFormat.tokens(category.tokens))
                        .font(HMDesign.number(.subheadline)).foregroundStyle(HMDesign.ink)
                        + Text("  \(Self.share(reading.share(category.tokens)))")
                        .font(HMDesign.number(.caption)).foregroundStyle(HMDesign.text2)
                }
            }
            if showMeaning, let meaning = ContextFormat.meaning(category.id) {
                Text(meaning).font(.caption).foregroundStyle(HMDesign.text2).padding(.leading, 18)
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

/// The context part of the chat's sheet: one glanceable row (how full, what fills it most) that opens the
/// full breakdown, so the sheet's model and effort controls stay in reach.
struct ContextSection: View {
    let profile: String
    let session: String
    @State private var store = ContextStore.shared

    private var reading: ContextBreakdown? { store.reading(profile, session) }

    var body: some View {
        Group {
          if store.supported != false {
            Section {
                if let reading {
                    NavigationLink {
                        ContextDetailView(profile: profile, session: session)
                    } label: {
                        ContextSummary(reading: reading, showLargest: true)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(reading.spokenSummary)
                    .accessibilityHint("Shows what fills this chat's context")
                    .accessibilityIdentifier("contextSummary")
                } else if let error = store.error(profile, session) {
                    Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(HMDesign.text2)
                    Button("Retry") { Task { await store.load(profile, session, maxAge: 0) } }
                } else {
                    HStack(spacing: HMDesign.small) {
                        ProgressView()
                        Text("Measuring this chat…").foregroundStyle(HMDesign.text2)
                    }
                }
            } header: { HMHeader("Context") }
            .hmRows()
          }
        }
        .task(id: ContextStore.Key(profile: profile, session: session)) { await store.load(profile, session) }
    }
}

/// Headline, source and the stacked bar; optionally the largest part in words.
struct ContextSummary: View {
    let reading: ContextBreakdown
    var showLargest = false

    var body: some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            AdaptiveTitleRow {
                Text(reading.headline).font(HMDesign.number(.title3, weight: .semibold)).foregroundStyle(HMDesign.ink)
            } trailing: {
                Text(reading.detail).font(HMDesign.data).foregroundStyle(HMDesign.text2)
            }
            ContextStackedBar(reading: reading)
            if showLargest, let top = reading.largest {
                Text("Mostly \(top.label.lowercased()) · \(ContextLegendRow.share(reading.share(top.tokens)))")
                    .font(.subheadline).foregroundStyle(HMDesign.text2)
            }
            if let c = reading.compaction, c.isRunning {
                Label(c.message ?? "Compacting…", systemImage: "hourglass").font(.footnote).foregroundStyle(HMDesign.text2)
            }
        }
        .padding(.vertical, HMDesign.micro)
    }
}

/// The full breakdown: every category with what it means, the biggest single items, and Compact chat.
struct ContextDetailView: View {
    let profile: String
    let session: String
    @State private var store = ContextStore.shared
    @State private var confirming = false

    private var reading: ContextBreakdown? { store.reading(profile, session) }

    var body: some View {
        Form {
            if let r = reading {
                Section {
                    ContextSummary(reading: r)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(r.spokenSummary)
                }.hmRows()
                Section {
                    ForEach(ContextFormat.ordered(r.categories)) { ContextLegendRow(reading: r, category: $0, showMeaning: true) }
                } header: { HMHeader("What fills it") } footer: {
                    Text(r.measured ? "The total is Hermes's measurement. The split is estimated from the chat's messages."
                         : "Estimated from the chat's messages. Hermes measures it after its next reply.").foregroundStyle(HMDesign.text2)
                }.hmRows()
                if !r.biggest.isEmpty {
                    Section {
                        ForEach(Array(r.biggest.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
                                Circle().fill(ContextPalette.color(item.category)).frame(width: 8, height: 8)
                                Text(item.label.prefix(1).uppercased() + item.label.dropFirst())
                                Spacer(minLength: HMDesign.small)
                                Text(ContextFormat.tokens(item.tokens)).font(HMDesign.number(.body))
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(item.label), \(ContextFormat.spoken(item.tokens)) tokens")
                        }
                    } header: { HMHeader("Biggest single items") }.hmRows()
                }
                compactSection(r)
            } else if let error = store.error(profile, session) {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(HMDesign.text2)
            } else {
                HStack(spacing: HMDesign.small) { ProgressView(); Text("Measuring this chat…").foregroundStyle(HMDesign.text2) }
            }
        }
        .hmCanvas()
        .navigationTitle("Context")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load(profile, session, maxAge: 0) }
        .task(id: ContextStore.Key(profile: profile, session: session)) { await store.load(profile, session) }
    }

    @ViewBuilder private func compactSection(_ r: ContextBreakdown) -> some View {
        Section {
            if let c = r.compaction, c.isRunning {
                HStack(spacing: HMDesign.small) {
                    ProgressView()
                    Text(c.message ?? "Compacting…").foregroundStyle(HMDesign.text2)
                }
                .accessibilityElement(children: .combine)
            } else if r.canCompact {
                Button {
                    confirming = true
                } label: {
                    Label("Compact chat", systemImage: "arrow.down.right.and.arrow.up.left").hmTouchTarget()
                }
                .disabled(r.running || store.isSubmitting(profile, session))
                .accessibilityHint("Summarizes earlier turns to free space. Asks first.")
                .confirmationDialog("Compact this chat?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Compact chat") { Task { await store.compact(profile, session) } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Hermes summarizes the earlier turns and keeps the recent ones. You can still scroll back through everything here.")
                }
            }
            if let c = r.compaction, !c.isRunning, let message = c.message {
                Label(message, systemImage: c.failed ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.footnote).foregroundStyle(HMDesign.text2)
            }
            if let error = store.error(profile, session) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(HMDesign.text2)
            }
        } footer: {
            Text(r.running ? "Hermes is replying. You can compact when it finishes."
                 : r.canCompact ? "Frees room by summarizing earlier turns. Hermes also compacts on its own as a chat fills up."
                 : "To make room, send /compress in this chat.").foregroundStyle(HMDesign.text2)
        }.hmRows()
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
            } else {
                Color.clear.frame(height: 0).accessibilityHidden(true)  // an empty view never appears, so its task never runs
            }
        }
        .task(id: ContextStore.Key(profile: profile, session: session)) {
            await store.load(profile, session, peek: true, maxAge: 60)
        }
    }
}
