import SwiftUI

/// The composer's voice control: the send glyph's circle with a waveform, so it reads as the same slot.
struct HMVoiceGlyph: View {
    var body: some View {
        if HMTheme.isThermocline {
            let accent = HMTheme.thermoclineAccent
            Image(systemName: "waveform.circle.fill").font(.title)
                .symbolRenderingMode(.palette)
                .foregroundStyle(accent.onFill, accent.fill)
        } else {
            Image(systemName: "waveform.circle.fill").font(.title)
        }
    }
}

/// The bar's top row: what he is saying, the sentence being spoken, or one short line about the state.
struct VoiceBarLine: View {
    let model: VoiceBarModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let large = typeSize.isAccessibilitySize
        let caption = model.state.isSpeaking
        ZStack(alignment: .topLeading) {
            // Reserve the same space whether or not a caption is playing. Use the row's padding
            // for the third caption line instead of taking any more room from the chat.
            if !large {
                Text(" \n \n ").font(.subheadline).lineSpacing(-1.5).hidden()
            }
            line(large: large, caption: caption)
                .padding(.top, large || !caption ? HMDesign.small : 0)
        }
        // VoiceOver reads these words as the status's value (VoiceBarContent), so once is enough.
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func line(large: Bool, caption: Bool) -> some View {
        let text = VoiceBarText.line(model) ?? ""
        if let progress = model.preparing {
            ZStack(alignment: .topLeading) {
                Text(" ").font(.callout).lineLimit(2, reservesSpace: true).hidden()
                VStack(alignment: .leading, spacing: HMDesign.small) {
                    Text(text).font(.callout).foregroundStyle(HMDesign.text2).lineLimit(large ? 4 : 1).minimumScaleFactor(0.8)
                    VoiceProgressBar(fraction: progress)
                }
            }
        } else {
            Text(text)
                .font(!large && caption ? .subheadline : .callout)
                .lineSpacing(!large && caption ? -1.5 : 0)
                .foregroundStyle(model.note != nil && VoiceBarText.showsNote(model.state) ? HMDesign.warningText
                                 : VoiceBarText.isWords(model.state) ? HMDesign.ink : HMDesign.text2)
                .lineLimit(large ? 5 : caption ? 3 : 2)
                .truncationMode(VoiceBarText.isPartial(model.state) ? .head : .tail)
                .fixedSize(horizontal: false, vertical: large)
        }
    }
}

/// The model download's progress: a 3 pt track with the accent filling it. Drawn, not a platform control, so it
/// looks the same in Thermocline and Classic and renders in snapshots.
struct VoiceProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(HMDesign.separator)
                Capsule().fill(HMDesign.accent).frame(width: max(3, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 3)
    }
}

/// The dot before the status: the live dot while the microphone listens, the accent while it speaks.
struct VoiceStatusMark: View {
    let model: VoiceBarModel

    var body: some View {
        Group {
            if model.micMuted, model.state.isActive {
                Image(systemName: "mic.slash.fill").font(.caption).foregroundStyle(HMDesign.text2)
            } else if model.state == .paused {
                Image(systemName: "pause.fill").font(.caption).foregroundStyle(HMDesign.text2)
            } else {
                Circle().fill(color).frame(width: 8, height: 8)
            }
        }
        .frame(width: 14)
        .accessibilityHidden(true)
    }

    private var color: Color {
        if model.talkMode == .holdToTalk, !model.isHoldingToTalk, !model.state.isSpeaking { return HMDesign.text3 }
        switch model.state {
        case .listening, .hearing: return HMDesign.danger
        case .speaking: return HMDesign.accent
        default: return HMDesign.text3
        }
    }
}

/// Five finch bars (Thermocline's progress motif) following the microphone's level. With Reduce Motion the bars
/// hold still and only their ink changes.
struct VoiceMeter: View {
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let shape: [Double] = [0.55, 0.85, 1, 0.8, 0.5]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Self.shape.indices, id: \.self) { index in
                let height = reduceMotion ? 10 : 4 + 12 * min(1, max(0, level)) * Self.shape[index]
                Capsule().fill(level > 0.08 ? HMDesign.accent : HMDesign.text3)
                    .frame(width: 2, height: height)
            }
        }
        .frame(height: 16)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
    }
}

/// The meter on the live session: the only view that reads `inputLevel`, so ten updates a second redraw five bars.
struct LiveVoiceMeter: View {
    let session: VoiceSession
    var body: some View { VoiceMeter(level: session.inputLevel) }
}

/// The drawing is shared by the SwiftUI buttons and the UIKit hold target.
struct VoiceControlGlyph: View {
    let symbol: String
    var selected = false
    var prominent = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(systemName: symbol)
            .font(.body.weight(.medium))
            .foregroundStyle(prominent && HMTheme.isThermocline ? HMDesign.bubbleText
                             : prominent || selected ? HMDesign.ink : HMDesign.text2)
            .frame(width: 36, height: 36)
            .background {
                if prominent && HMTheme.isThermocline {
                    Circle().fill(HMDesign.accentFill)
                        .shadow(color: HMDesign.accent.opacity(scheme == .dark ? HMGlow.coreOpacity : 0), radius: HMGlow.coreRadius)
                } else if prominent || selected {
                    Circle().fill(HMDesign.selectedFill)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// A 44 pt icon control on the bar.
struct VoiceIconButton: View {
    let symbol: String
    let label: String
    var value: String? = nil
    var hint: String = ""
    let id: String
    var selected = false
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VoiceControlGlyph(symbol: symbol, selected: selected, prominent: prominent)
                .frame(minWidth: HMDesign.touch, minHeight: HMDesign.touch).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? "")
        .accessibilityHint(hint)
        .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
        .accessibilityIdentifier(id)
    }
}

/// What a finished voice session left to say, above the message box: one plain line and, when one helps, a
/// button (Settings for the microphone, Try again).
struct VoiceNoticeRow: View {
    let notice: VoiceMode.Notice
    var dismiss: () -> Void
    var act: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Side by side normally; at the accessibility sizes the buttons go under the line instead of squeezing it.
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: HMDesign.micro) {
                    line
                    HStack(spacing: HMDesign.small) { actionButton; Spacer(minLength: 0); dismissButton }
                }
            } else {
                HStack(alignment: .center, spacing: HMDesign.small) {
                    Image(systemName: "waveform.slash").foregroundStyle(HMDesign.text2).accessibilityHidden(true)
                    line
                    actionButton
                    dismissButton
                }
            }
        }
        .buttonStyle(.borderless)
        .padding(.leading, HMDesign.gutter).padding(.trailing, HMDesign.micro)
        .accessibilityElement(children: .contain)
    }

    private var line: some View {
        Text(notice.text).font(HMDesign.metadata).foregroundStyle(HMDesign.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("voice-notice")
    }

    @ViewBuilder private var actionButton: some View {
        if let action = notice.action {
            Button(action == .openSettings ? "Settings" : "Try again", action: act)
                .font(.footnote.weight(.semibold))
                .frame(minHeight: HMDesign.touch)
                .accessibilityHint(action == .openSettings ? "Opens Settings to allow the microphone." : "Starts voice mode again.")
        }
    }

    private var dismissButton: some View {
        Button(action: dismiss) { Image(systemName: "xmark").font(.footnote).hmTouchTarget() }
            .foregroundStyle(HMDesign.text2)
            .accessibilityLabel("Dismiss")
    }
}

/// The question before the first model download: what it is, how big, and that the audio stays on the phone.
struct VoiceModeAlerts: ViewModifier {
    let voice: VoiceMode?

    func body(content: Content) -> some View {
        content.alert("Download the speech model?", isPresented: Binding(
            get: { voice?.askingToDownload == true }, set: { if !$0 { voice?.declineDownload() } })) {
            Button("Download") { voice?.agreeToDownload() }
            Button("Not now", role: .cancel) { voice?.declineDownload() }
        } message: {
            Text(VoiceBarText.downloadQuestion)
        }
    }
}
