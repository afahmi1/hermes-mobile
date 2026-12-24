import Foundation

/// InlineAudio: who owns the audio session while a reply's clip plays in the chat. The policy's answers for every
/// order of play, pause, end and voice start or end, and the coordinator that applies them.
@main
struct InlineAudioTests {
    @MainActor static func main() {
        takesAndReleases()
        leavesVoiceAlone()
        voiceStopsClipsFirst()
        ownersAreCounted()
        clipStartedDuringVoice()
        baseHoldEffects()
        coordinatorPausesAndPerforms()
        words()
        quickLookOnly()
        print("InlineAudio: ok")
    }

    /// Containers AVPlayer can't open go to the file card; everything else a reply hands over plays inline.
    static func quickLookOnly() {
        for name in ["clip.webm", "clip.MKV", "voice.ogg", "a.b.webm"] {
            precondition(!MediaFormats.playsInline(name), "\(name) gets the file card")
        }
        for name in ["Motion.mp4", "A-7-steps.m4a", "note.opus", "clip.mov", "song.MP3", "take.wav", "old.avi", "noext"] {
            precondition(MediaFormats.playsInline(name), "\(name) plays inline")
        }
    }

    /// The row's clock, the same time for VoiceOver, and the failure line built from the system's error.
    static func words() {
        precondition(MediaWords.clock(0) == "0:00" && MediaWords.clock(7.9) == "0:07" && MediaWords.clock(65) == "1:05")
        precondition(MediaWords.clock(3723) == "1:02:03" && MediaWords.clock(nil) == "--:--" && MediaWords.clock(.nan) == "--:--")
        precondition(MediaWords.spoken(0) == "0 seconds" && MediaWords.spoken(1) == "1 second")
        precondition(MediaWords.spoken(65) == "1 minute 5 seconds" && MediaWords.spoken(3600) == "1 hour")
        precondition(MediaWords.spoken(nil) == "unknown length")
        let under = NSError(domain: NSOSStatusErrorDomain, code: -12847)
        let cannotOpen = NSError(domain: "AVFoundationErrorDomain", code: -11828, userInfo: [
            NSLocalizedDescriptionKey: "Cannot Open", NSLocalizedFailureReasonErrorKey: "This media format is not supported.",
            NSUnderlyingErrorKey: under])
        let text = MediaWords.reason(cannotOpen)
        precondition(text == "Cannot Open. This media format is not supported. (AVFoundation -11828, OSStatus -12847)", text)
        let offline = NSError(domain: NSURLErrorDomain, code: -1009, userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
        precondition(MediaWords.reason(offline) == "The Internet connection appears to be offline. (URL -1009)", MediaWords.reason(offline))
        precondition(MediaWords.reason(nil) == "The player stopped without saying why.")
    }

    static func takesAndReleases() {
        var p = InlineAudioPolicy()
        precondition(p.played("a") == [.takeSession], "the first clip takes the session as .playback")
        precondition(p.played("a") == [] && p.played("b") == [], "a second report or a second clip changes nothing")
        precondition(p.stopped("a") == [], "one clip still plays: keep the session")
        precondition(p.stopped("b") == [.releaseSession], "the last one out releases")
        precondition(p.stopped("b") == [] && !p.holdsSession, "a late or repeated stop does nothing")
        precondition(p.stopped("never") == [], "a stop from a clip that never played does nothing")
        precondition(p.played("c") == [.takeSession], "the next clip takes it again")
    }

    static func leavesVoiceAlone() {
        var p = InlineAudioPolicy()
        precondition(p.voiceWillStart("voice") == [], "nothing playing: nothing to stop or release")
        precondition(p.played("a") == [] && !p.holdsSession, "during voice a clip does not touch the session")
        precondition(p.stopped("a") == [], "and never deactivates the voice session when it stops")
        precondition(p.voiceDidEnd("voice") == [] && !p.voiceActive)
        precondition(p.played("a") == [.takeSession], "after voice a clip takes the session again")
    }

    static func voiceStopsClipsFirst() {
        var p = InlineAudioPolicy()
        _ = p.played("a")
        _ = p.played("b")
        precondition(p.voiceWillStart("voice") == [.pauseAll, .releaseSession], "pause, then hand the session back")
        precondition(p.playing.isEmpty && !p.holdsSession && p.voiceActive)
        precondition(p.stopped("a") == [] && p.stopped("b") == [], "the paused players' own stops change nothing")
        precondition(p.voiceDidEnd("voice") == [], "nothing plays after voice: nothing to take")
    }

    static func ownersAreCounted() {
        var p = InlineAudioPolicy()
        _ = p.voiceWillStart("voice")
        _ = p.voiceWillStart("recorder")
        precondition(p.voiceDidEnd("recorder") == [] && p.voiceActive, "voice mode still owns the session")
        precondition(p.played("a") == [], "so a clip still leaves it alone")
        precondition(p.voiceDidEnd("voice") == [.takeSession], "voice over, the playing clip takes it")
        precondition(p.voiceDidEnd("voice") == [], "a repeated end is harmless")
        precondition(p.stopped("a") == [.releaseSession])
    }

    static func clipStartedDuringVoice() {
        var p = InlineAudioPolicy()
        _ = p.voiceWillStart("voice")
        _ = p.played("a")
        precondition(p.voiceDidEnd("voice") == [.takeSession], "voice released its session; the clip needs one")
        precondition(p.voiceWillStart("voice") == [.pauseAll, .releaseSession], "and voice again stops it first")
    }

    static func baseHoldEffects() {
        var inline = InlineAudioPolicy()
        inline.beginBaseHold()
        let play = inline.played("a")
        let stop = inline.stopped("a")

        var voice = InlineAudioPolicy()
        voice.beginBaseHold()
        _ = voice.played("a")
        let voiceStart = voice.voiceWillStart("voice")
        _ = voice.played("b")
        let voiceEnd = voice.voiceDidEnd("voice")

        var transfer = InlineAudioPolicy()
        transfer.beginBaseHold()
        _ = transfer.played("a")
        let baseEnd = transfer.endBaseHold()
        let secondEnd = transfer.endBaseHold()
        let lastStop = transfer.stopped("a")

        var takeover = InlineAudioPolicy()
        _ = takeover.played("a")
        takeover.beginBaseHold()
        let wasTransferred = !takeover.holdsSession
        let borrowedStop = takeover.stopped("a")

        let checks = [
            ("inline does not take or release a base hold", play.isEmpty && stop.isEmpty),
            ("voice pauses a clip without releasing a base hold", voiceStart == [.pauseAll]),
            ("voice end does not reacquire over a base hold", voiceEnd.isEmpty),
            ("when the base hold ends, a playing clip takes ownership once and can release it",
             baseEnd == [.takeSession] && secondEnd.isEmpty && lastStop == [.releaseSession]),
            ("the base can take over inline ownership without the old clip deactivating it", wasTransferred && borrowedStop.isEmpty)
        ]
        let failures = checks.filter { !$0.1 }.map { $0.0 }
        precondition(failures.isEmpty, failures.joined(separator: "; "))
    }

    @MainActor static func coordinatorPausesAndPerforms() {
        let audio = InlineAudio()
        var done: [InlineAudioPolicy.Effect] = []
        audio.perform = { done.append($0) }
        var paused: [String] = []
        audio.played("a") { paused.append("a") }
        audio.played("b") { paused.append("b") }
        precondition(done == [.takeSession], "\(done)")
        audio.voiceWillStart("voice")
        precondition(paused.sorted() == ["a", "b"] && done == [.takeSession, .releaseSession], "\(paused) \(done)")
        audio.stopped("a")
        audio.stopped("b")
        precondition(done.count == 2, "stops after a voice start do nothing")
        audio.voiceDidEnd("voice")
        audio.played("c") { paused.append("c") }
        audio.stopped("c")
        precondition(done == [.takeSession, .releaseSession, .takeSession, .releaseSession], "\(done)")
        precondition(paused.count == 2, "a stopped player is not paused again")
    }
}
