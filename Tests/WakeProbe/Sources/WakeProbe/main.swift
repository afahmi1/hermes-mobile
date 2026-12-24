import FluidAudio
import Foundation
import WakeCore

// Usage: WakeProbe <command> [--option value ...]. run.sh calls these; each prints what it needs when an option is missing.
//   clip   --models DIR --wav FILE [--phrase TEXT]           one clip through candidate A, printed
setvbuf(stdout, nil, _IOLBF, 0)

struct Options {
    let values: [String: String]
    init(_ arguments: ArraySlice<String>) {
        var values: [String: String] = [:]
        var name: String?
        for argument in arguments {
            if argument.hasPrefix("--") { name = String(argument.dropFirst(2)); values[name!] = "" } else if let key = name { values[key] = argument; name = nil }
        }
        self.values = values
    }
    func string(_ name: String, _ fallback: String? = nil) -> String {
        if let value = values[name] ?? fallback { return value }
        print("missing --\(name)")
        exit(2)
    }
    func url(_ name: String) -> URL { URL(fileURLWithPath: string(name)) }
    func int(_ name: String, _ fallback: Int) -> Int { values[name].flatMap(Int.init) ?? fallback }
    func double(_ name: String, _ fallback: Double) -> Double { values[name].flatMap(Double.init) ?? fallback }

    var gate: WakeGate.Settings {
        let base = WakeGate.Settings()
        return WakeGate.Settings(
            openAt: Float(double("open", Double(base.openAt))), quietBelow: Float(double("quiet", Double(base.quietBelow))),
            hangoverFrames: int("hang", base.hangoverFrames), preRollFrames: int("pre", base.preRollFrames),
            capFrames: values["cap"].flatMap(Int.init), cooldownFrames: 0)
    }
}

guard CommandLine.arguments.count > 1 else { print("usage: WakeProbe <command> [--option value ...]"); exit(2) }
let options = Options(CommandLine.arguments.dropFirst(2))
switch CommandLine.arguments[1] {
case "clip":
    let models = options.url("models"), units = Models.units(options.string("units", "cpu"))
    let runner = await AsrRunner(vad: try await Models.vad(models, units), asr: try await Models.recognizer(models, units),
                                 settings: options.gate)
    let samples = try AudioConverter().resampleAudioFile(path: options.string("wav"))
    let silence = [Float](repeating: 0, count: sampleRate)
    let log = try await runner.run(id: "clip", samples: silence + samples + silence + silence)
    let matcher = WakeMatcher(phrase: options.string("phrase", "hey prometheus"), threshold: 0.75)
    print("\(log.ms) ms of audio, \(log.heardMs) ms behind the gate, vad \(log.vadCost.wall) s, asr \(log.asrCost.wall) s, cpu \(log.asrCost.cpu) s")
    print("vad \(log.vad)")
    for utterance in log.utterances {
        print("utterance \(utterance.openMs)-\(utterance.closeMs) ms")
        for heard in utterance.heard {
            let best = matcher.best(heard.text)
            print("  \(heard.ms) ms \(heard.kind) \"\(heard.text)\" score \(best?.score ?? 0)")
        }
    }
default:
    print("unknown command \(CommandLine.arguments[1])")
    exit(2)
}
