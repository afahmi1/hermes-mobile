import Foundation

/// When to run a phrase model that hears a few seconds at a time, and what to make of its answers. The model costs the
/// same whatever it hears, so the number of looks is the battery bill: none in silence, a few at the start of each
/// utterance, none while speech simply goes on.
public struct WakeLooks: Sendable {
    public struct Settings: Sendable, Equatable {
        /// Audio of an utterance before the first look, and between looks after that.
        public var firstMs: Int
        public var everyMs: Int
        /// An utterance older than this is not looked at again; nil keeps looking for as long as speech lasts.
        public var untilMs: Int?
        /// The most audio one look hears.
        public var windowMs: Int
        /// `CtcPhrase` score that counts as the phrase.
        public var threshold: Float
        /// How far into the utterance the phrase may start; nil allows it anywhere in the window.
        public var startWithinMs: Int?

        public init(firstMs: Int = 1_000, everyMs: Int = 500, untilMs: Int? = 3_000, windowMs: Int = 3_000,
                    threshold: Float = -0.4, startWithinMs: Int? = nil) {
            self.firstMs = firstMs
            self.everyMs = max(1, everyMs)
            self.untilMs = untilMs
            self.windowMs = windowMs
            self.threshold = threshold
            self.startWithinMs = startWithinMs
        }
    }

    public struct Wake: Sendable, Equatable {
        public let score: Float
        /// Audio time of the phrase. What was said after `endMs` is the command.
        public let startMs: Int
        public let endMs: Int
    }

    public let settings: Settings
    private var beganMs: Int?
    private var nextMs = 0

    public init(_ settings: Settings = Settings()) { self.settings = settings }

    /// An utterance starts, `atMs` being the first audio that belongs to it (pre-roll included).
    public mutating func begin(atMs: Int) {
        beganMs = atMs
        nextMs = atMs + settings.firstMs
    }

    public mutating func end() { beganMs = nil }

    /// The audio to look at now, or nil when no look is due. `last` marks the end of the utterance, which is always
    /// worth a look unless it came too late.
    public mutating func due(atMs now: Int, last: Bool = false) -> Range<Int>? {
        guard let began = beganMs, now > began, last || now >= nextMs else { return nil }
        if let until = settings.untilMs, now - began > until + settings.everyMs { return nil }
        nextMs = now + settings.everyMs
        return max(began, now - settings.windowMs)..<now
    }

    /// What a look found: `hit` in rows of `rowMs` from the start of the audio it was given.
    public func judge(_ hit: CtcPhrase.Hit?, lookedFromMs from: Int, rowMs: Int = 80) -> Wake? {
        guard let hit, let began = beganMs, hit.score >= settings.threshold else { return nil }
        let start = from + hit.start * rowMs
        if let within = settings.startWithinMs, start - began > within { return nil }
        return Wake(score: hit.score, startMs: start, endMs: from + hit.end * rowMs)
    }
}
