import Foundation

/// Decides which audio the recognizer gets to hear. The caller runs voice activity on every frame, all day, and hands
/// the probability to `step`; the gate says when to start an utterance, keep feeding, stop, or stay quiet.
///
/// The wake phrase only counts at the start of an utterance, so an utterance that has run for `capFrames` without it
/// is not worth hearing: the gate stops feeding (`.skip`) until the speech pauses. That bounds the cost of a room
/// where people talk or a television runs.
public struct WakeGate: Sendable {
    public struct Settings: Sendable, Equatable {
        /// Voice probability that opens the gate, and the lower one that counts as quiet while it is open.
        public var openAt: Float
        public var quietBelow: Float
        /// Quiet frames in a row that end an utterance.
        public var hangoverFrames: Int
        /// Frames from before the opening one that belong to the utterance. The first sound of a phrase is often in
        /// the frame before the one voice activity reacts to.
        public var preRollFrames: Int
        /// Frames of one utterance to hear before giving up on it; nil hears all of it.
        public var capFrames: Int?
        /// Frames after a detection in which nothing opens the gate.
        public var cooldownFrames: Int

        public init(openAt: Float = 0.5, quietBelow: Float = 0.35, hangoverFrames: Int = 3, preRollFrames: Int = 2,
                    capFrames: Int? = nil, cooldownFrames: Int = 8) {
            self.openAt = openAt
            self.quietBelow = quietBelow
            self.hangoverFrames = max(1, hangoverFrames)
            self.preRollFrames = max(0, preRollFrames)
            self.capFrames = capFrames.map { max(1, $0) }
            self.cooldownFrames = max(0, cooldownFrames)
        }
    }

    public enum Step: Sendable, Equatable {
        /// Closed. Keep the frame for a later pre-roll.
        case idle
        /// A new utterance: feed the pre-roll frames, then this one.
        case open
        /// Feed this frame.
        case feed
        /// Feed this frame, then finish the utterance.
        case close
        /// Speech goes on past the cap: the utterance is over for the recognizer, wait for a pause.
        case skip
    }

    private enum State: Equatable { case closed, open(frames: Int, quiet: Int), skipping(quiet: Int), cooling(left: Int) }

    public let settings: Settings
    private var state = State.closed

    public init(_ settings: Settings = Settings()) { self.settings = settings }

    /// True while the recognizer is hearing an utterance.
    public var isOpen: Bool { if case .open = state { return true } else { return false } }

    public mutating func step(_ probability: Float) -> Step {
        switch state {
        case .closed:
            guard probability >= settings.openAt else { return .idle }
            state = .open(frames: 1, quiet: 0)
            return .open
        case .open(let frames, let quiet):
            let quietNow = probability < settings.quietBelow ? quiet + 1 : 0
            if quietNow >= settings.hangoverFrames {
                state = .closed
                return .close
            }
            if let cap = settings.capFrames, frames + 1 >= cap {
                state = .skipping(quiet: quietNow)
                return .close
            }
            state = .open(frames: frames + 1, quiet: quietNow)
            return .feed
        case .skipping(let quiet):
            let quietNow = probability < settings.quietBelow ? quiet + 1 : 0
            state = quietNow >= settings.hangoverFrames ? .closed : .skipping(quiet: quietNow)
            return .skip
        case .cooling(let left):
            state = left <= 1 ? .closed : .cooling(left: left - 1)
            return .idle
        }
    }

    /// Call when the phrase was heard. The gate closes and stays closed for the cooldown, so one phrase wakes once.
    public mutating func detected() {
        state = settings.cooldownFrames > 0 ? .cooling(left: settings.cooldownFrames) : .closed
    }

    public mutating func reset() { state = .closed }
}
