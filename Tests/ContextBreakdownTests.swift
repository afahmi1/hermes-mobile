import Foundation

@main struct ContextBreakdownTests {
    static func decode(_ object: [String: Any]) throws -> ContextAnswer {
        try JSONDecoder().decode(ContextAnswer.self, from: JSONSerialization.data(withJSONObject: object))
    }

    static func main() throws {
        // A full reading, as the bridge sends it.
        let full: [String: Any] = [
            "used": 393_364, "window": 1_000_000, "percent": 39, "measured": true, "source": "provider_usage",
            "split_estimated": true, "summaries": 1, "messages": 325, "model": "claude-mythos-5-2[1m]",
            "running": false, "stale": false, "can_compact": true, "age": 3,
            "categories": [["id": "tool_results", "label": "Tool results", "tokens": 219_168],
                           ["id": "instructions", "label": "Instructions", "tokens": 63_577],
                           ["id": "summary", "label": "Earlier summary", "tokens": 44_122],
                           ["id": "future_kind", "label": "Something new", "tokens": 10]],
            "biggest": [["label": "earlier summary", "category": "summary", "tokens": 44_122]],
            "compaction": ["state": "done", "message": "Compressed: 120 → 14 messages", "at": 1.0],
        ]
        guard case .reading(let r) = try decode(full) else { preconditionFailure("full reading decodes") }
        precondition(r.used == 393_364 && r.window == 1_000_000 && r.percent == 39 && r.measured && r.canCompact)
        precondition(r.headline == "39% of 1M", r.headline)
        precondition(r.detail == "393k of 1M tokens · measured", r.detail)
        precondition(r.largest?.id == "tool_results" && r.compaction?.isRunning == false && r.compaction?.failed == false)
        precondition(r.spokenSummary == "39 percent of the context window is in use, 393 thousand of 1 million tokens. "
                     + "The largest part is tool results, 219 thousand.", r.spokenSummary)
        precondition(ContextFormat.ordered(r.categories).map(\.id) == ["instructions", "summary", "tool_results", "future_kind"])
        precondition(abs(r.fraction(219_168) - 0.219168) < 1e-9)

        // Pending, and an estimate with no known window (older keys absent).
        guard case .pending = try decode(["pending": true]) else { preconditionFailure("pending decodes") }
        guard case .reading(let e) = try decode(["used": 41_900, "categories": [Any](), "biggest": [Any](),
                                                  "compaction": ["state": "refused", "message": "Hermes is replying."]])
        else { preconditionFailure("minimal reading decodes") }
        precondition(e.headline == "~42k tokens" && e.detail == "42k tokens · estimated" && !e.canCompact, e.headline)
        precondition(e.spokenSummary == "About 42 thousand tokens are in the context window, estimated.", e.spokenSummary)
        precondition(e.compaction?.failed == true && e.fraction(41_900) == 1 && e.largest == nil)

        // Sizes read at a glance and aloud.
        let cases: [(Int, String, String)] = [(0, "0", "0"), (950, "950", "950"), (1_000, "1k", "1 thousand"),
                                              (1_250, "1.3k", "1 thousand"), (9_960, "10k", "10 thousand"),
                                              (41_234, "41k", "41 thousand"), (999_400, "999k", "999 thousand"),
                                              (1_000_000, "1M", "1 million"), (1_234_567, "1.2M", "1.2 million")]
        for (n, short, said) in cases {
            precondition(ContextFormat.tokens(n) == short, "\(n): \(ContextFormat.tokens(n))")
            precondition(ContextFormat.spoken(n) == said, "\(n): \(ContextFormat.spoken(n))")
        }
        for id in ContextFormat.order { precondition(ContextFormat.meaning(id) != nil, id) }

        // The sample-mode fixtures decode, add up, and shrink after a compaction.
        ContextBreakdown.demoCompactedAt = nil
        for session in ["demo-thermocline", "demo-brief"] {
            guard case .reading(let d) = try decode(ContextBreakdown.demoBody(session: session)) else { preconditionFailure(session) }
            precondition(d.categories.reduce(0) { $0 + $1.tokens } == d.used && d.percent != nil && d.biggest.count >= 3)
        }
        ContextBreakdown.demoCompactedAt = Date(timeIntervalSinceNow: -10)
        guard case .reading(let after) = try decode(ContextBreakdown.demoBody(session: "demo-thermocline")) else { preconditionFailure() }
        precondition(after.compaction?.state == "done" && after.used < 300_000)
        ContextBreakdown.demoCompactedAt = nil

        // Older bridges don't offer it.
        func caps(_ features: [String]) throws -> BridgeCapabilities {
            try JSONDecoder().decode(BridgeCapabilities.self, from: JSONSerialization.data(withJSONObject:
                ["features": features, "device_id": "t", "manage_devices": false]))
        }
        let new = try caps(["context_breakdown_v1"]), old = try caps(["push_v2"])
        precondition(new.contextBreakdown && !old.contextBreakdown)
        print("Context breakdown passed")
    }
}
