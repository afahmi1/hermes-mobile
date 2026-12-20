import SwiftUI
import UIKit

/// Voice mode in the composer's place (docs/voice/app.md, "Screens"). The transcript above stays scrollable and
/// keeps updating; the bar only says what voice mode is doing and holds its controls. Two rows of fixed height:
/// the words (his partial words, the caption being spoken, or a short line about the state) and the controls.
/// The height holds still from state to state, so the transcript above never jumps while he talks.
struct VoiceBar: View {
    let voice: VoiceMode
    let session: VoiceSession
    var botName = "Hermes"
    var typeInstead: () -> Void

    var body: some View {
        VoiceBarContent(model: VoiceBarModel(session: session, voice: voice, botName: botName),
                        actions: VoiceBarActions(end: { voice.end() }, typeInstead: typeInstead,
                                                 toggleMic: { voice.toggleMicrophone() },
                                                 sendNow: { session.sendNow() },
                                                 stopSpeaking: { session.stopReplyAndListen() },
                                                 hold: .init(begin: { session.beginTalkHold() }, release: { session.releaseTalkHold() },
                                                             cancel: { session.cancelTalkHold() }, toggle: { session.toggleTalkHold() }),
                                                 sayAgain: { voice.sayAgain() },
                                                 soundedWrong: { voice.soundedWrong() }), nowMs: { session.now }) {
            LiveVoiceMeter(session: session)
        }
    }
}

struct VoiceBarActions {
    struct Hold {
        let begin: () -> Void
        let release: () -> Void
        let cancel: () -> Void
        let toggle: () -> Void
    }

    var end: () -> Void = {}
    var typeInstead: () -> Void = {}
    var toggleMic: () -> Void = {}
    var sendNow: () -> Void = {}
    var stopSpeaking: () -> Void = {}
    var hold: Hold?
    var sayAgain: () -> Void = {}
    var soundedWrong: () -> Void = {}
}

struct VoiceBarContent<Meter: View>: View {
    let model: VoiceBarModel
    var actions = VoiceBarActions()
    var nowMs: () -> Int = { 0 }
    var reduceMotionOverride: Bool? = nil  // Catalyst snapshots cannot set the system environment value.
    @ViewBuilder var meter: () -> Meter
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: typeSize.isAccessibilitySize ? HMDesign.micro : 0) {
            HStack(alignment: .top, spacing: 0) {
                VoiceBarLine(model: model)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.canGiveFeedback { feedback }
            }
            .overlay(alignment: .bottomLeading) {
                if let hold = model.silenceHold, !(reduceMotionOverride ?? reduceMotion) {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(HMDesign.separator)
                                Capsule().fill(HMDesign.accent)
                                    .frame(width: geometry.size.width * hold.remaining(at: nowMs()))
                            }
                        }
                        .frame(height: 2)
                    }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: HMDesign.micro) {
                    status
                    HStack(spacing: HMDesign.micro) { Spacer(minLength: 0); controls }
                }
            } else {
                HStack(spacing: HMDesign.micro) { status; Spacer(minLength: HMDesign.small); controls }
            }
        }
        .padding(.leading, HMDesign.gutter).padding(.trailing, HMDesign.small)
        .padding(.bottom, typeSize.isAccessibilitySize ? HMDesign.micro : 0)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Voice mode")
        .accessibilityIdentifier("voice-bar")
    }

    private var status: some View {
        HStack(spacing: HMDesign.micro) {
            VoiceStatusMark(model: model)
            Text(VoiceBarText.status(model).uppercased())
                .font(HMType.label).tracking(1.3)
                .foregroundStyle(HMDesign.text2)
                .fixedSize(horizontal: false, vertical: true)
            if model.listens, model.silenceHold == nil, !typeSize.isAccessibilitySize { meter().accessibilityHidden(true) }
        }
        .frame(minHeight: HMDesign.touch)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(VoiceBarText.status(model))
        .accessibilityValue(VoiceBarText.line(model) ?? "")
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("voice-status")
    }

    @ViewBuilder private var feedback: some View {
        VoiceIconButton(symbol: "arrow.counterclockwise", label: "Say that again",
                        hint: "Speaks the last reply again.", id: "voice-repeat", action: actions.sayAgain)
        VoiceIconButton(symbol: model.feedbackNoted ? "checkmark" : "ear.trianglebadge.exclamationmark",
                        label: model.feedbackNoted ? "Marked as sounding wrong" : "Sounded wrong",
                        hint: model.feedbackNoted ? "" : "Tells the Mac this reply was spoken wrong, so it can learn.",
                        id: "voice-misheard", action: actions.soundedWrong)
            .disabled(model.feedbackNoted)
    }

    @ViewBuilder private var controls: some View {
        if model.preparing == nil, model.state != .paused {
            mainControl
            if model.talkMode == .handsFree {
                VoiceIconButton(symbol: model.micMuted ? "mic.slash.fill" : "mic.fill",
                                label: "Microphone", value: model.micMuted ? "Off" : "On",
                                hint: model.micMuted ? "Turns the microphone back on." : "Turns the microphone off. Replies still play.",
                                id: "voice-mic", selected: model.micMuted, action: actions.toggleMic)
                    .accessibilityAddTraits(.isToggle)
            }
        }
        VoiceIconButton(symbol: "keyboard", label: "Type instead", hint: "Ends voice mode and opens the keyboard.",
                        id: "voice-keyboard", action: actions.typeInstead)
        Button(action: actions.end) {
            Text(model.preparing == nil ? "End" : "Cancel")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HMDesign.ink)
                .padding(.horizontal, 14).frame(minHeight: 34)
                .background(HMDesign.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(HMDesign.separator, lineWidth: 0.5))
                .frame(minHeight: HMDesign.touch).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.preparing == nil ? "End voice mode" : "Cancel the download")
        .accessibilityHint("The chat and any running reply carry on.")
        .accessibilityIdentifier("voice-end")
    }

    @ViewBuilder private var mainControl: some View {
        if model.talkMode == .holdToTalk {
            let enabled = !model.awaitingFinal && (model.isHoldingToTalk || model.state == .listening
                || model.state == .waiting || model.state.isSpeaking)
            ZStack {
                VoiceControlGlyph(symbol: model.isHoldingToTalk ? "waveform" : "mic.fill", prominent: enabled)
                    .accessibilityHidden(true)
                if let hold = actions.hold {
                    VoiceHoldControl(enabled: enabled, holding: model.isHoldingToTalk, speaking: model.state.isSpeaking,
                                     actions: hold)
                }
            }
            .frame(width: HMDesign.touch, height: HMDesign.touch)
        } else if model.state.isSpeaking {
            VoiceIconButton(symbol: "stop.fill", label: "Stop speaking", hint: "Stops the audio. The reply continues in chat.",
                            id: "voice-main", prominent: true, action: actions.stopSpeaking)
        } else if case .hearing = model.state, !model.micMuted, !model.awaitingFinal {
            VoiceIconButton(symbol: "arrow.up", label: "Send now", hint: "Sends what you’ve said so far.",
                            id: "voice-main", prominent: true, action: actions.sendNow)
        } else {
            Color.clear.frame(width: HMDesign.touch, height: HMDesign.touch).accessibilityHidden(true)
        }
    }
}

/// Touch tracking distinguishes lift (send) from cancellation (discard). VoiceOver activation toggles instead.
struct VoiceHoldControl: UIViewRepresentable {
    let enabled: Bool
    let holding: Bool
    let speaking: Bool
    let actions: VoiceBarActions.Hold

    func makeUIView(context: Context) -> HoldTarget { HoldTarget() }

    func updateUIView(_ control: HoldTarget, context: Context) {
        control.isEnabled = enabled
        control.isAccessibilityElement = true
        control.accessibilityIdentifier = "voice-main"
        control.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
        control.accessibilityLabel = holding ? "Send" : "Start talking"
        control.accessibilityHint = holding ? "Sends what you’ve said."
            : speaking ? "Stops the spoken reply and opens the microphone. Double-tap again to send."
            : "Opens the microphone. Double-tap again to send."
        control.actions = actions
    }

    final class HoldTarget: UIControl {
        var actions: VoiceBarActions.Hold?

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard isEnabled else { return false }
            actions?.begin()
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            super.endTracking(touch, with: event)
            actions?.release()
        }

        override func cancelTracking(with event: UIEvent?) {
            super.cancelTracking(with: event)
            actions?.cancel()
        }

        override func accessibilityActivate() -> Bool {
            guard isEnabled else { return false }
            actions?.toggle()
            return true
        }
    }
}
