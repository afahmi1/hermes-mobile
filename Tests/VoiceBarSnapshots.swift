import SwiftUI
import UIKit

// Renders the voice bar in every state, light and dark, at a small (375 pt) and a large (440 pt) phone width, to PNGs.
// Tests/UI/voice-snapshots.sh [output-dir] builds this for Mac Catalyst, so it needs no simulator. (Tests/render-snapshots.sh,
// the repo's other renderer, needs a booted simulator.)

private let widths: [(name: String, points: CGFloat)] = [("375", 375), ("440", 440)]

@MainActor
private func states() -> [(String, AnyView)] {
    func bar(_ model: VoiceBarModel, level: Double = 0.6, nowMs: Int = 0, reduceMotion: Bool = false) -> AnyView {
        AnyView(VoiceBarContent(model: model, nowMs: { nowMs }, reduceMotionOverride: reduceMotion) {
            VoiceMeter(level: level)
        })
    }
    // A failure: voice mode ends and its one line sits above the message box (the input row is left out here).
    func notice(_ notice: VoiceMode.Notice) -> AnyView {
        AnyView(VoiceNoticeRow(notice: notice, dismiss: {}, act: {}))
    }
    let question = "Where is the bug in the scroll handler, and can you check the tests too?"
    let caption = "I found it. It’s in the scroll handler, where the settle pass moves the list while you drag."
    let hold = VoiceBarModel(state: .hearing(partial: "Check the logs and"),
                             silenceHold: VoiceSilenceHold(startMs: 0, deadlineMs: 2_200))
    var readyToHold = VoiceBarModel(state: .listening)
    readyToHold.talkMode = .holdToTalk
    var holding = VoiceBarModel(state: .hearing(partial: "Check the microphone."))
    holding.talkMode = .holdToTalk
    holding.isHoldingToTalk = true
    return [
        ("01-download", bar(VoiceBarModel(state: .preparing(progress: 0.42), downloading: true))),
        ("02-loading", bar(VoiceBarModel(state: .preparing(progress: 0.5)))),
        ("03-listening", bar(VoiceBarModel(state: .listening))),
        ("04-hearing", bar(VoiceBarModel(state: .hearing(partial: "where is the bug in the scroll handler and can you also check the tests and tell me")), level: 0.85)),
        ("05-sending", bar(VoiceBarModel(state: .sending(text: question)))),
        ("06-waiting", bar(VoiceBarModel(state: .waiting))),
        ("07-speaking", bar(VoiceBarModel(state: .speaking(caption: caption, utteranceID: "u1"), canGiveFeedback: true))),
        ("08-speaking-noted", bar(VoiceBarModel(state: .speaking(caption: "Checking that now.", utteranceID: "u2"),
                                                canGiveFeedback: true, feedbackNoted: true))),
        ("09-after-reply", bar(VoiceBarModel(state: .listening, canGiveFeedback: true))),
        ("10-mic-off", bar(VoiceBarModel(state: .listening, micMuted: true))),
        ("11-paused", bar(VoiceBarModel(state: .paused))),
        ("12-send-failed", bar(VoiceBarModel(state: .listening, note: "That didn’t send. Your words are in the chat."))),
        ("13-failed-microphone", notice(VoiceMode.notice("Voice mode needs the microphone. Allow it in Settings.", failure: .microphone))),
        ("14-failed-service", notice(VoiceMode.notice("The speech service on the Mac is not running.", failure: .speechService))),
        ("15-failed-models", notice(VoiceMode.notice("The speech models could not load: The Internet connection appears to be offline.",
                                                     failure: .models))),
        ("16-hold-draining", bar(hold, nowMs: 1_050)),
        ("17-hold-reduce-motion", bar(hold, nowMs: 1_050, reduceMotion: true)),
        ("18-press-to-talk-ready", bar(readyToHold)),
        ("19-press-to-talk-held", bar(holding)),
    ]
}

/// The bar as the chat shows it: on the composer's glass, under the last line of a reply.
@MainActor
private func framed(_ content: AnyView, width: CGFloat, dark: Bool) -> some View {
    VStack(spacing: 0) {
        Text("…and the tests cover the settle pass too.")
            .font(.body).foregroundStyle(HMDesign.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
        VStack(spacing: HMDesign.micro) { content }
            .padding(.top, HMDesign.micro)
            .hmBar(.top)
    }
    .frame(width: width)
    .background(HMDesign.canvas)
    .tint(HMDesign.accent)  // the app's root tint
    .environment(\.colorScheme, dark ? .dark : .light)
}

@MainActor
private func render(_ view: some View, named name: String, to dir: URL) -> Bool {
    let renderer = ImageRenderer(content: view)
    renderer.scale = 3
    guard let image = renderer.uiImage, let data = image.pngData() else {
        print("FAILED to render \(name)")
        return false
    }
    do { try data.write(to: dir.appendingPathComponent(name + ".png")) } catch { return false }
    print("rendered \(name) \(Int(image.size.width))x\(Int(image.size.height))")
    return true
}

@main
enum VoiceBarSnapshots {
    @MainActor
    static func main() {
        let dir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory())
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var failed = 0
        for (name, view) in states() {
            for width in widths {
                for dark in [false, true] {
                    let file = "voice-\(name)-\(width.name)-\(dark ? "dark" : "light")"
                    if !render(framed(view, width: width.points, dark: dark), named: file, to: dir) { failed += 1 }
                }
            }
        }
        // No accessibility-size renders: Mac Catalyst ignores Dynamic Type (UIFont.preferredFont returns the same size for
        // every category), so they would show the default size under an AX name. Check those on a simulator.
        if failed > 0 { print("\(failed) snapshots failed"); exit(1) }
    }
}
