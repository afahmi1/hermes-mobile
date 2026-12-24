import FluidAudio
import Foundation
import WakeCore

/// The recommended detector over the corpus. Where someone says a phrase, that phrase is armed, with the speaker's own
/// enrollment if he has one (--enroll own). Everywhere else every typed phrase is armed, once as typed and once with
/// each voice's enrollment, so false accepts are counted for what people would really have armed.
func detect(_ options: Options) async throws {
    let models = options.url("models"), units = Models.units(options.string("units", "cpu")), corpus = options.url("corpus")
    let (mel, encoder) = try await Ctc.models(models, units)
    let vocabulary = try Ctc.vocabulary(models)
    let detector = Detector(
        vad: try await Models.vad(models, units), ctc: try CtcDirect(mel: mel, encoder: encoder), gate: options.gate, looks: options.looks,
        recognizer: options.values["rest"] == nil ? nil : try await Models.recognizer(models, units), runUpMs: options.int("rest", 0))
    func arm(_ phrase: String, _ variants: [String] = [], _ voice: String? = nil) throws -> Detector.Phrase {
        guard let ready = WakePhrase(typed: phrase, variants: variants, vocabulary: vocabulary, blank: vocabulary.count) else {
            throw ProbeError("the model cannot spell \(phrase)")
        }
        return Detector.Phrase(phrase: ready, enrolled: voice)
    }

    let manifest = try readLines(Clip.self, from: corpus.appendingPathComponent("manifest.jsonl"))
    let typed = Set(manifest.filter { $0.kind == "positive" }.compactMap(\.phrase)).sorted()
    var takes: [String: [String: [String]]] = [:]
    if options.string("enroll", "none") == "own" {
        for clip in manifest where clip.kind == "enroll" {
            guard let text = try await detector.heard(try readClip(corpus, clip), vocabulary: vocabulary) else { continue }
            takes[clip.phrase!, default: [:]][clip.voice!, default: []].append(text)
        }
    }
    let enrolled = try typed.flatMap { phrase in
        try (takes[phrase] ?? [:]).sorted { $0.key < $1.key }.map { voice, heard in
            try arm(phrase, WakeEnrollment.variants(phrase: phrase, heard: heard), voice)
        }
    }
    let everything = try typed.map { try arm($0) } + enrolled

    let out = try LineWriter(options.url("out"))
    for clip in try options.clips(corpus) {
        let phrases: [Detector.Phrase]
        if ["positive", "real", "name"].contains(clip.kind), let phrase = clip.phrase {
            phrases = [try enrolled.first { $0.phrase.typed == phrase && $0.enrolled == clip.voice } ?? arm(phrase)]
        } else {
            phrases = everything
        }
        let samples = try readClip(corpus, clip)
        var log = try await detector.run(id: clip.id, samples: samples, phrases: phrases)
        if clip.command != nil, let end = clip.phraseEndMs { log.control = try await detector.rest(samples, from: end) }
        try out.write(log)
    }
}