import Foundation

/// The pure parts of voice playback: the ledger that names the utterance playing and the time played of it,
/// and the s16le decoder. The engine around them needs a device (docs/voice/app.md).
@main
struct VoiceAudioTests {
    static func main() {
        var ledger = VoicePlaybackLedger(sampleRate: 24_000)
        precondition(ledger.position(at: 0) == nil && ledger.isDrained(at: 0), "empty")
        ledger.begin("u_ack1")
        precondition(ledger.append(frames: 2_400, nowFrame: 0) == 0)          // 100 ms
        precondition(ledger.append(frames: 4_800, nowFrame: 100) == 2_400)     // queued behind it
        ledger.begin("u_r1")
        precondition(ledger.append(frames: 24_000, nowFrame: 200) == 7_200)   // 1 s
        precondition(ledger.position(at: 0) == VoicePlaybackPosition(utteranceID: "u_ack1", playedMs: 0))
        precondition(ledger.position(at: 3_600) == VoicePlaybackPosition(utteranceID: "u_ack1", playedMs: 150),
                     "time played counts across pieces of one utterance")
        precondition(ledger.position(at: 7_200) == VoicePlaybackPosition(utteranceID: "u_r1", playedMs: 0))
        precondition(ledger.position(at: 19_200) == VoicePlaybackPosition(utteranceID: "u_r1", playedMs: 500))
        precondition(!ledger.isDrained(at: 31_199) && ledger.isDrained(at: 31_200))
        precondition(ledger.position(at: 31_200) == nil, "nothing playing once drained")

        // The queue ran dry; the next piece of the same utterance starts now and its time continues.
        precondition(ledger.append(frames: 2_400, nowFrame: 40_000) == 40_000)
        precondition(ledger.position(at: 41_200) == VoicePlaybackPosition(utteranceID: "u_r1", playedMs: 1_050))
        ledger.clear()
        precondition(ledger.position(at: 0) == nil && ledger.queueEnd == 0, "a drop clears everything")
        ledger.append(frames: 10, nowFrame: 0)
        precondition(ledger.position(at: 0)?.utteranceID == "u_r1", "audio after a drop keeps the utterance begun last")

        // s16le: little-endian, full scale, and an odd byte carried into the next payload.
        var decoder = VoicePCMDecoder()
        precondition(decoder.decode(Data([0x00, 0x40, 0x00, 0xC0])) == [0.5, -0.5])
        precondition(decoder.decode(Data([0xFF, 0x7F, 0x00])) == [32_767 / 32_768], "odd byte held back")
        precondition(decoder.decode(Data([0x80])) == [-1], "and joined with the next payload")
        decoder.reset()
        precondition(decoder.decode(Data([0x01])) == [] && decoder.decode(Data()) == [])
        print("VoiceAudio: ok")
    }
}
