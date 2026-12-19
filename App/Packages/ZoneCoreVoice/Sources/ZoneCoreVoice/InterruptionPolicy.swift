// by zayd/cold @ zayd.wtf

import Foundation

/// What Zone does when iOS takes the microphone away (an alarm, a call, Siri, another app that
/// records) and when it gives it back.
///
/// A recording is never ended by an interruption. It is held: the microphone is off, everything
/// heard so far is recognized and saved, and the same recording picks up when the interruption
/// ends. Before 2026-11-03 an interruption ended the recording and filed it as a failure to retry,
/// although its text was complete. In a meeting that day a snoozed alarm went off every nine
/// minutes, and each time iOS handed the microphone back within three seconds and said Zone could
/// resume: one recording became three, each behind a retry card.
///
/// The app runs these decisions; they are plain values so the tests can cover every case.
public enum InterruptionPolicy {
    /// A held recording that has not resumed after this long ends and keeps its words. Holding
    /// costs nothing (the microphone is off), so the limit only keeps a recording from waiting
    /// forever for an interruption that never reports its end.
    public static let holdLimit: TimeInterval = 30 * 60
    /// While a recording runs, no audio for this long means the input stalled: iOS stopped the
    /// engine without saying so. The capture engine restarts it, and holds the recording when
    /// it cannot.
    public static let inputStallThreshold: TimeInterval = 2

    /// What the microphone was doing when the interruption began.
    public enum MicState: Equatable, Sendable {
        /// Off: nothing to do.
        case off
        /// Armed for the keyboard, no recording.
        case standingBy
        /// A recording in progress (paused by the person or not).
        case recording
        /// A recording already held by an earlier interruption.
        case held
    }

    public enum Began: Equatable, Sendable {
        case nothing
        /// Release the microphone, and take it back if iOS says to resume.
        case standDown
        /// Keep the recording: recognize and save what was heard, wait to resume.
        case hold
    }

    public static func began(_ state: MicState) -> Began {
        switch state {
        case .off, .held: return .nothing
        case .standingBy: return .standDown
        case .recording: return .hold
        }
    }

    public enum Ended: Equatable, Sendable {
        case nothing
        /// Take the microphone back and continue the held recording.
        case resume
        /// Arm the microphone again for the keyboard.
        case rearm
        /// Stay held until Zone comes to the front (or the hold limit).
        case waitForApp
    }

    /// - Parameters:
    ///   - shouldResume: iOS's hint that the interruption is over and Zone may take the
    ///     microphone back.
    ///   - appActive: Zone is on screen, so the person can see the recording continue.
    public static func ended(_ state: MicState, wasStandingBy: Bool, shouldResume: Bool, appActive: Bool) -> Ended {
        switch state {
        case .held:
            // A held recording is the person's: they never stopped it. On screen it continues
            // even without the hint, because they can see it; in the background only with it.
            return shouldResume || appActive ? .resume : .waitForApp
        case .off:
            return wasStandingBy && shouldResume ? .rearm : .nothing
        case .standingBy, .recording:
            return .nothing
        }
    }

    public enum Foreground: Equatable, Sendable {
        case nothing
        case resume
        /// Held past the limit: end it, keeping the words.
        case finish
    }

    /// Zone came to the front. iOS does not always report an interruption's end (Apple's docs
    /// say there is no guarantee), so a recording still held resumes here.
    public static func foreground(heldSince: Date?, now: Date) -> Foreground {
        guard let heldSince else { return .nothing }
        return now.timeIntervalSince(heldSince) >= holdLimit ? .finish : .resume
    }

    public static func holdExpired(heldSince: Date, now: Date) -> Bool {
        now.timeIntervalSince(heldSince) >= holdLimit
    }

    /// The input stopped delivering audio while the engine should be running.
    public static func inputStalled(lastBufferAge: TimeInterval) -> Bool {
        lastBufferAge >= inputStallThreshold
    }
}

/// The text of a recording made of several recognizer runs, one per stretch between
/// interruptions. Joined with single spaces; a run that recognized nothing adds nothing.
public enum SegmentText {
    public static func join(_ first: String, _ second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }
}
