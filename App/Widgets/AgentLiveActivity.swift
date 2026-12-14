import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// A running Hermes turn on the Lock Screen and in the Dynamic Island.
struct AgentLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentActivityAttributes.self) { context in
            AgentLockScreenView(context: context)
                .activityBackgroundTint(Thermocline.surface1)
                .activitySystemActionForegroundColor(Thermocline.text)
                .widgetURL(Self.link(context))
        } dynamicIsland: { context in
            let accent = WidgetStyle.accent(context.attributes.accent)
            let state = context.state
            let mark = WidgetStyle.islandMark(state.phase, accent: accent)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: WidgetStyle.symbol(state.phase, step: state.step.kind))
                            .foregroundStyle(mark)
                        WidgetStyle.label(context.attributes.botName)
                            .foregroundStyle(Thermocline.Palette.text3Token.color(for: .dark))
                            .lineLimit(1)
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ElapsedText(state: state)
                        .font(Thermocline.Font.mono(14, weight: .medium, relativeTo: .footnote))
                        .foregroundStyle(Thermocline.Palette.textToken.color(for: .dark))
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(state.title)
                        .font(.headline)
                        .foregroundStyle(Thermocline.Palette.textToken.color(for: .dark))
                        .lineLimit(1)
                        .privacySensitive()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        StepLine(step: state.step, phase: state.phase, mark: mark,
                                 ink: Thermocline.Palette.textToken.color(for: .dark),
                                 quiet: Color(red: 0xB5 / 255, green: 0xAE / 255, blue: 0xA5 / 255))
                        if let approval = state.approval {
                            ApprovalButtons(attributes: context.attributes, approval: approval, scheme: .dark)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Image(systemName: WidgetStyle.symbol(state.phase, step: state.step.kind))
                    .foregroundStyle(mark)
                    .accessibilityLabel(WidgetStyle.phaseWord(state.phase))
            } compactTrailing: {
                if state.phase.needsYou {
                    Text(state.phase == .approval ? "Approve?" : "Answer")
                        .font(Thermocline.Font.mono(12, weight: .medium, relativeTo: .caption))
                        .foregroundStyle(mark)
                } else {
                    ElapsedText(state: state)
                        .font(Thermocline.Font.mono(13, weight: .medium, relativeTo: .caption))
                        .foregroundStyle(Thermocline.Palette.textToken.color(for: .dark))
                        .frame(maxWidth: 52)
                }
            } minimal: {
                Image(systemName: WidgetStyle.symbol(state.phase, step: state.step.kind))
                    .foregroundStyle(mark)
                    .accessibilityLabel(WidgetStyle.phaseWord(state.phase))
            }
            .widgetURL(Self.link(context))
            .keylineTint(mark)
        }
    }

    /// The chat itself once it has a session on the Mac; a brand-new chat opens the app.
    static func link(_ context: ActivityViewContext<AgentActivityAttributes>) -> URL {
        guard let session = context.state.session else { return AgentLinks.open }
        return AgentLinks.chat(profile: context.attributes.profile, session: session)
    }
}

/// The Lock Screen banner.
struct AgentLockScreenView: View {
    let context: ActivityViewContext<AgentActivityAttributes>

    private var state: AgentActivityAttributes.ContentState { context.state }
    private var accent: Thermocline.Accent { WidgetStyle.accent(context.attributes.accent) }

    var body: some View {
        let mark = WidgetStyle.mark(state.phase, accent: accent)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HStack(spacing: 6) {
                    GodfireMark(monochrome: true)
                        .frame(width: 14, height: 14)
                        .foregroundStyle(Thermocline.text3)
                        .accessibilityHidden(true)
                    WidgetStyle.label(context.attributes.botName + (context.attributes.sample ? " · Sample" : ""))
                        .foregroundStyle(Thermocline.text3)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if context.isStale && !state.phase.isFinal {
                    WidgetStyle.label("Not updated").foregroundStyle(Thermocline.warm)
                } else {
                    ElapsedText(state: state)
                        .font(Thermocline.Font.mono(13, weight: .medium, relativeTo: .footnote))
                        .foregroundStyle(Thermocline.text2)
                }
            }
            Text(state.title)
                .font(.headline.weight(.semibold))
                .tracking(-0.2)
                .foregroundStyle(Thermocline.text)
                .lineLimit(1)
                .privacySensitive()
            StepLine(step: state.step, phase: state.phase, mark: mark, ink: Thermocline.text, quiet: Thermocline.text2)
            if let approval = state.approval {
                ApprovalButtons(attributes: context.attributes, approval: approval, scheme: nil)
            } else if context.isStale && !state.phase.isFinal {
                Text("Open Prometheus to refresh.")
                    .font(.footnote)
                    .foregroundStyle(Thermocline.text2)
            }
        }
        .padding(16)
    }
}

/// The state mark (symbol and word, never color alone), the step and its one-line detail.
private struct StepLine: View {
    let step: AgentActivityAttributes.Step
    let phase: AgentActivityAttributes.ContentState.Phase
    let mark: Color
    let ink: Color
    let quiet: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: WidgetStyle.symbol(phase, step: step.kind))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(mark)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                if let detail = step.detail {
                    Text(detail)
                        .font(Thermocline.Font.mono(12, relativeTo: .caption))
                        .foregroundStyle(quiet)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .privacySensitive()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Approve once and Deny. iOS asks for Face ID, Touch ID or the passcode before either runs
/// (`AnswerApprovalIntent.authenticationPolicy`), because an approval runs a command on the person's computer.
private struct ApprovalButtons: View {
    let attributes: AgentActivityAttributes
    let approval: AgentActivityAttributes.Approval
    /// The Dynamic Island is always dark; the Lock Screen follows the system.
    let scheme: ColorScheme?

    var body: some View {
        let accent = WidgetStyle.accent(attributes.accent)
        let fill = scheme.map { accent.fill(for: $0) } ?? accent.fill
        let onFill = scheme.map { accent.onFill(for: $0) } ?? accent.onFill
        let ink = scheme.map { Thermocline.Palette.textToken.color(for: $0) } ?? Thermocline.text
        HStack(spacing: 8) {
            Button(intent: AnswerApprovalIntent(account: attributes.account, profile: attributes.profile,
                                                approval: approval, approve: false)) {
                Text("Deny")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .foregroundStyle(ink)
                    .overlay(Capsule().strokeBorder(ink.opacity(0.18), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Unlock to deny this command.")
            if approval.canApproveOnce {
                Button(intent: AnswerApprovalIntent(account: attributes.account, profile: attributes.profile,
                                                    approval: approval, approve: true)) {
                    Text("Allow once")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .foregroundStyle(onFill)
                        .background(fill, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Unlock to let Hermes run this command once.")
            }
        }
    }
}

/// Counts up while the turn runs; a fixed duration once it ended.
private struct ElapsedText: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        if let ended = state.endedAt {
            Text(WidgetStyle.elapsed(from: state.startedAt, to: ended)).monospacedDigit()
        } else {
            Text(timerInterval: state.startedAt...Date.distantFuture, countsDown: false)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }
}
