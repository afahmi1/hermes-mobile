import Foundation
import Observation

/// What is filling one chat's context window, from the bridge (`context_breakdown_v1`).
/// `used` is Hermes's measured total when `measured` is true; the split into categories is always an estimate,
/// scaled so the parts add up to `used`.
struct ContextBreakdown: Decodable, Equatable {
    struct Category: Decodable, Equatable, Identifiable {
        let id: String
        let label: String
        let tokens: Int
    }

    struct Item: Decodable, Equatable {
        let label: String
        let category: String
        let tokens: Int
    }

    struct Compaction: Decodable, Equatable {
        let state: String
        let message: String?
        var isRunning: Bool { state == "running" }
        var failed: Bool { state == "failed" || state == "refused" }
    }

    var used: Int
    var window: Int?
    var percent: Int?
    var measured: Bool
    var source: String
    var categories: [Category]
    var biggest: [Item]
    var summaries: Int
    var messages: Int
    var model: String?
    var running: Bool
    var stale: Bool
    var canCompact: Bool
    var compaction: Compaction?

    enum CodingKeys: String, CodingKey {
        case used, window, percent, measured, source, categories, biggest, summaries, messages, model, running, stale
        case canCompact = "can_compact", compaction
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        used = try c.decode(Int.self, forKey: .used)
        window = try c.decodeIfPresent(Int.self, forKey: .window)
        percent = try c.decodeIfPresent(Int.self, forKey: .percent)
        measured = try c.decodeIfPresent(Bool.self, forKey: .measured) ?? false
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "estimate"
        categories = try c.decodeIfPresent([Category].self, forKey: .categories) ?? []
        biggest = try c.decodeIfPresent([Item].self, forKey: .biggest) ?? []
        summaries = try c.decodeIfPresent(Int.self, forKey: .summaries) ?? 0
        messages = try c.decodeIfPresent(Int.self, forKey: .messages) ?? 0
        model = try c.decodeIfPresent(String.self, forKey: .model)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        stale = try c.decodeIfPresent(Bool.self, forKey: .stale) ?? false
        canCompact = try c.decodeIfPresent(Bool.self, forKey: .canCompact) ?? false
        compaction = try c.decodeIfPresent(Compaction.self, forKey: .compaction)
    }

    /// The share of the window (or of the total, when the window is unknown) one category takes, 0...1.
    func fraction(_ tokens: Int) -> Double {
        let whole = Double(window ?? used)
        return whole > 0 ? min(1, Double(tokens) / whole) : 0
    }

    /// The share of what is in use one category takes, 0...1: the legend's percentages add up to 100.
    func share(_ tokens: Int) -> Double { used > 0 ? min(1, Double(tokens) / Double(used)) : 0 }

    var largest: Category? { categories.max { $0.tokens < $1.tokens } }

    /// "39% of 1M" or, with no known window, "~240k tokens".
    var headline: String {
        if let percent, let window { return "\(percent)% of \(ContextFormat.tokens(window))" }
        return "\(measured ? "" : "~")\(ContextFormat.tokens(used)) tokens"
    }

    /// "393k of 1M tokens, measured by Hermes" and the like: the figure and where it came from.
    var detail: String {
        let amount = window.map { "\(ContextFormat.tokens(used)) of \(ContextFormat.tokens($0)) tokens" }
            ?? "\(ContextFormat.tokens(used)) tokens"
        switch source {
        case "provider_usage": return amount + " · measured"
        case "provider_usage_plus_estimate": return amount + " · measured, plus newer messages"
        default: return amount + " · estimated"
        }
    }

    /// One sentence for VoiceOver: how full, how sure, and what takes the most.
    var spokenSummary: String {
        var parts: [String] = []
        if let percent, let window {
            parts.append("\(percent) percent of the context window is in use, \(ContextFormat.spoken(used)) of \(ContextFormat.spoken(window)) tokens")
        } else {
            parts.append("About \(ContextFormat.spoken(used)) tokens are in the context window")
        }
        if !measured { parts[0] += ", estimated" }
        if let top = largest { parts.append("The largest part is \(top.label.lowercased()), \(ContextFormat.spoken(top.tokens))") }
        return parts.joined(separator: ". ") + "."
    }
}

/// One answer from the bridge: a reading, or `{"pending": true}` while one is still being computed.
enum ContextAnswer: Decodable {
    case pending
    case reading(ContextBreakdown)

    private enum Keys: String, CodingKey { case pending }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if try c.decodeIfPresent(Bool.self, forKey: .pending) == true { self = .pending; return }
        self = .reading(try ContextBreakdown(from: decoder))
    }
}

enum ContextFormat {
    /// 950, 41k, 1.2M: two significant figures, a reading at a glance.
    static func tokens(_ n: Int) -> String {
        switch n {
        case ..<1000: return "\(n)"
        case ..<10_000: return trim(Double(n) / 1000, digits: 1) + "k"
        case ..<1_000_000: return "\(Int((Double(n) / 1000).rounded()))k"
        default: return trim(Double(n) / 1_000_000, digits: 1) + "M"
        }
    }

    /// "41 thousand", "1.2 million": what VoiceOver reads for a token count.
    static func spoken(_ n: Int) -> String {
        switch n {
        case ..<1000: return "\(n)"
        case ..<1_000_000: return "\(Int((Double(n) / 1000).rounded())) thousand"
        default: return trim(Double(n) / 1_000_000, digits: 1) + " million"
        }
    }

    private static func trim(_ value: Double, digits: Int) -> String {
        let scale = pow(10, Double(digits))
        let text = String(format: "%.\(digits)f", (value * scale).rounded() / scale)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    /// The order the stacked bar and legend use, whatever order a bridge sends.
    static let order = ["instructions", "tools", "skills", "memory", "summary", "user", "replies", "thinking",
                        "tool_results", "attachments"]

    static func ordered(_ categories: [ContextBreakdown.Category]) -> [ContextBreakdown.Category] {
        categories.sorted { (order.firstIndex(of: $0.id) ?? order.count) < (order.firstIndex(of: $1.id) ?? order.count) }
    }

    /// The legend's one-line explanation of each category.
    static func meaning(_ id: String) -> String? {
        [
            "instructions": "Hermes's system prompt, rules files and per-message notes",
            "tools": "Descriptions of every tool Hermes can call",
            "skills": "The index of skills Hermes can load",
            "memory": "What Hermes remembers about you",
            "summary": "Compacted earlier turns",
            "user": "What you typed",
            "replies": "Hermes's answers",
            "thinking": "Reasoning for the reply in progress",
            "tool_results": "Commands Hermes ran and what they returned",
            "attachments": "Photos, files and documents",
        ][id]
    }
}

extension BridgeCapabilities {
    var contextBreakdown: Bool { features.contains("context_breakdown_v1") }
}

/// Context readings per chat. One shared store so the chat sheet and the Status rows reuse each other's reading.
@MainActor @Observable
final class ContextStore {
    static let shared = ContextStore()

    struct Key: Hashable { let profile: String; let session: String }

    private(set) var readings: [Key: ContextBreakdown] = [:]
    private(set) var loadedAt: [Key: Date] = [:]
    private(set) var errors: [Key: String] = [:]
    /// nil until checked: whether the bridge serves the breakdown at all (older bridges don't).
    private(set) var supported: Bool?
    private var checkedAt: Date?
    private var inFlight: Set<Key> = []

    func reading(_ profile: String, _ session: String) -> ContextBreakdown? { readings[Key(profile: profile, session: session)] }
    func error(_ profile: String, _ session: String) -> String? { errors[Key(profile: profile, session: session)] }

    func reset() {
        readings = [:]; loadedAt = [:]; errors = [:]; supported = nil; checkedAt = nil; inFlight = []
    }

    /// Asks the bridge once every five minutes whether it has the feature.
    func checkSupport() async -> Bool {
        if let supported, let checkedAt, Date().timeIntervalSince(checkedAt) < 300 { return supported }
        guard let caps = try? await API.shared.capabilities() else { return supported ?? false }
        supported = caps.contextBreakdown
        checkedAt = Date()
        return caps.contextBreakdown
    }

    /// Loads a reading. `peek` (the Status rows) never makes the bridge wait: it takes a cached reading or
    /// starts one and asks again shortly. The chat sheet waits a few seconds and polls while one is computed
    /// or a compaction runs.
    func load(_ profile: String, _ session: String, peek: Bool = false, maxAge: TimeInterval = 20) async {
        let key = Key(profile: profile, session: session)
        if let at = loadedAt[key], Date().timeIntervalSince(at) < maxAge, readings[key]?.compaction?.isRunning != true { return }
        guard !inFlight.contains(key), await checkSupport() else { return }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        let base = "/m/chat/\(API.escapePath(profile))/\(API.escapePath(session))/context"
        for attempt in 0..<(peek ? 4 : 20) {
            if Task.isCancelled { return }
            do {
                guard case .reading(let reading) = try await API.shared.getJSON(base + (peek ? "?peek=1" : ""),
                                                                                  as: ContextAnswer.self) else {
                    try await Task.sleep(for: .seconds(attempt == 0 ? 1 : 2))
                    continue
                }
                readings[key] = reading
                loadedAt[key] = Date()
                errors[key] = nil
                if reading.compaction?.isRunning == true && !peek {
                    try await Task.sleep(for: .seconds(3))
                    loadedAt[key] = nil
                    continue
                }
                return
            } catch is CancellationError {
                return
            } catch {
                errors[key] = (error as? LocalizedError)?.errorDescription ?? "Couldn't read this chat's context."
                return
            }
        }
    }

    /// Asks Hermes to compact the chat (like /compress). Progress shows on the next reading.
    func compact(_ profile: String, _ session: String) async {
        let key = Key(profile: profile, session: session)
        let path = "/m/chat/\(API.escapePath(profile))/\(API.escapePath(session))/context/compact"
        do {
            _ = try await API.shared.postJSON(path, body: [:], as: ContextCompactAck.self)
            loadedAt[key] = nil
            if var reading = readings[key] {
                reading.compaction = .init(state: "running", message: "Compacting. This takes a minute or two.")
                readings[key] = reading
            }
            await load(profile, session)
        } catch {
            errors[key] = (error as? LocalizedError)?.errorDescription ?? "Couldn't start compacting."
        }
    }
}

private struct ContextCompactAck: Decodable {}

// MARK: - Sample mode

extension ContextStore {
    /// Debug sample mode only: `-HMOpenRuntime 1` opens the chat's sheet (model, effort, context) at launch,
    /// for screenshots and UI tests. Always false in Release.
    nonisolated static var openSheetAtLaunch: Bool {
        #if DEBUG
        return DemoMode.isOn && UserDefaults.standard.bool(forKey: "HMOpenRuntime")
        #else
        return false
        #endif
    }
}

extension ContextBreakdown {
    /// Fixture readings for sample mode (DemoServer.swift): offline screenshots and UI tests.
    nonisolated(unsafe) static var demoCompactedAt: Date?

    static func demoBody(session: String) -> [String: Any] {
        let brief = session == "demo-brief"
        var compaction: [String: Any]?
        var shrink = 1.0
        if let at = demoCompactedAt {
            let done = Date().timeIntervalSince(at) > 2.5
            compaction = done ? ["state": "done", "message": "Compressed: 214 → 31 messages"]
                : ["state": "running", "message": "Compacting. This takes a minute or two."]
            if done { shrink = 0.3 }
        }
        let raw: [(String, String, Int)] = brief
            ? [("instructions", "Instructions", 28_000), ("tools", "Tool definitions", 36_000), ("skills", "Skills list", 14_000),
               ("memory", "Memory", 2_000), ("user", "Your messages", 6_000), ("replies", "Replies", 21_000),
               ("thinking", "Thinking", 4_000), ("tool_results", "Tool results", 125_000)]
            : [("instructions", "Instructions", 31_000), ("tools", "Tool definitions", 38_000), ("skills", "Skills list", 15_000),
               ("memory", "Memory", 2_100), ("summary", "Earlier summary", 44_000), ("user", "Your messages", 9_300),
               ("replies", "Replies", 18_400), ("thinking", "Thinking", 7_200), ("tool_results", "Tool results", 236_000),
               ("attachments", "Attachments", 12_800)]
        let fixed: Set = ["instructions", "tools", "skills", "memory"]
        let cats = raw.map { id, label, n -> [String: Any] in
            ["id": id, "label": label, "tokens": fixed.contains(id) ? n : Int(Double(n) * shrink)]
        }
        let used = cats.reduce(0) { $0 + ($1["tokens"] as? Int ?? 0) }
        let window = brief ? 272_000 : 1_000_000
        let biggest: [[String: Any]] = brief
            ? [["label": "terminal output", "category": "tool_results", "tokens": 18_000],
               ["label": "web page", "category": "tool_results", "tokens": 12_000],
               ["label": "file contents", "category": "tool_results", "tokens": 9_000]]
            : [["label": "earlier summary", "category": "summary", "tokens": Int(44_000 * shrink)],
               ["label": "terminal output", "category": "tool_results", "tokens": Int(41_000 * shrink)],
               ["label": "file contents", "category": "tool_results", "tokens": Int(28_000 * shrink)],
               ["label": "web page", "category": "tool_results", "tokens": Int(19_000 * shrink)],
               ["label": "code run output", "category": "tool_results", "tokens": Int(12_000 * shrink)]]
        var body: [String: Any] = [
            "used": used, "window": window, "percent": Int((Double(used) * 100 / Double(window)).rounded()),
            "measured": true, "source": "provider_usage", "split_estimated": true, "categories": cats,
            "biggest": biggest, "summaries": brief ? 0 : 1, "messages": brief ? 96 : 214,
            "model": brief ? "gpt-6.2-sol" : "claude-opus-5-5", "running": false, "stale": false, "can_compact": true,
        ]
        body["compaction"] = compaction
        return body
    }
}
