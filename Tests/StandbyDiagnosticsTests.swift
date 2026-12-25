import Foundation

/// The diagnostics rows against the contract's own text (docs/voice/STANDBY.md, section 10): every event, field and
/// fixed value is read from the document, so a name that drifts on either side fails here.
@main @MainActor
struct StandbyDiagnosticsTests {
    static func main() async throws {
        let contract = try Contract()
        try contract.matchesTheEnums()
        try everyRow(contract)
        try oddValues(contract)
        try theMacTakesEveryNumber()
        try version2()
        await eachBridgeItsVersion()
        try batches(contract)
        await sharingSwitch()
        await threeTriesThenDrop()
        await boundedQueue()
        print("StandbyDiagnostics: ok (\(contract.fields.count) events from the contract, version 2 against the bridge, batches, sharing, retries)")
    }

    static let arm = UUID()

    static func rows() -> [StandbyRow] {
        let beat = StandbyBeat(up: 86_400, battery: 71, charging: false, thermal: .serious, lowPower: true, gatePercent: 12, looks: 1_234,
                               lookMsP50: 210, lookMsP90: 480, stage2Percent: 7, buffers: 864_000, zeroBuffers: 3, out: .btA2DP,
                               otherAudio: true, memoryMB: 312, wakes: 9, state: .paused(.borrowerBusy))
        var events: [StandbyRow.Event] = [
            .arm(recipe: .parMix, out: .speaker, input: .micBuiltIn, rate: 48_000, why: .foreground), .beat(beat),
            .resume(step: 5, ok: false, code: 560_557_684), .resume(step: 0, ok: true, code: nil), .stall(3), .restart(4),
            .wake(WakeEvent(score: -0.321_49, phraseEnd: 48_000, variant: 2, look: 3, lookMs: 214), sent: true),
            .error(StandbyFault(code: 560_557_684), at: .resume), .error(StandbyFault(code: -50), at: .engine),
            .ear(StandbyEar(recipe: .parMix, answer: .different, differences: StandbyEar.Difference.allCases, sham: false, part: 2, out: .speaker)),
        ]
        events += StandbyDisarm.allCases.map { .disarm($0) } + StandbyState.Pause.allCases.map { .pause($0) }
        events += StandbyConversationEnd.Why.allCases.map { .conversation(StandbyConversationEnd(why: $0, turns: 3, seconds: 41)) }
        return events.map { StandbyRow(time: 1_798_160_000, event: $0) }
    }

    static func everyRow(_ contract: Contract) throws {
        var seen: Set<String> = []
        for row in rows() {
            try contract.check(row.fields)
            seen.insert(row.fields["e"] as! String)
        }
        precondition(seen == Set(contract.fields.keys), "a row for every event: \(Set(contract.fields.keys).symmetricDifference(seen))")
        // Every beat field is filled, so the Mac's reader has all of them.
        let beat = rows().first { $0.fields["e"] as? String == "beat" }!.fields
        precondition(Set(beat.keys).subtracting(["t", "e"]) == contract.fields["beat"]!)
        precondition(beat["state"] as? String == "paused" && beat["therm"] as? String == "serious" && beat["out"] as? String == "bt_a2dp")
        let wake = StandbyRow(time: 1, event: .wake(WakeEvent(score: -0.321_49, phraseEnd: 48_000, variant: 2, look: 3, lookMs: 214), sent: false))
        precondition(wake.fields["score"] as? Double == -0.321 && wake.fields["sent"] as? Bool == false)
        precondition(wake.fields["phraseEnd"] == nil, "no position in his audio leaves the phone")
    }

    static func oddValues(_ contract: Contract) throws {
        // '!int' and '!rec' read as four letters. A code that is not four letters goes without them.
        precondition(StandbyFault(code: 560_557_684).fourCC == "!int" && StandbyFault(code: 561_145_187).fourCC == "!rec")
        precondition(StandbyFault(code: -50).fourCC == nil && StandbyFault(code: 0).fourCC == nil && StandbyFault(code: .max).fourCC == nil)
        for own in [StandbyFault.notActive, .noInput, .noBuffers, .categoryLost, .raised] {
            precondition(own.fourCC?.count == 4 && StandbyFault(code: own.code) == own)
        }
        precondition(StandbyFault(NSError(domain: NSOSStatusErrorDomain, code: 560_557_684)).code == 560_557_684)
        // JSONSerialization raises on a number that is not one, and that would end the app.
        for score in [Float.nan, .infinity, -.infinity] {
            let row = StandbyRow(time: 1, event: .wake(WakeEvent(score: score, phraseEnd: 0, variant: 0, look: 1, lookMs: 1), sent: false))
            precondition(row.fields["score"] == nil && JSONSerialization.isValidJSONObject(row.fields))
        }
        let wild = StandbyBeat(up: -5, battery: 140, charging: nil, thermal: .nominal, lowPower: false, gatePercent: 1_000, looks: -1, lookMsP50: 0,
                               lookMsP90: 0, stage2Percent: -3, buffers: 0, zeroBuffers: 0, out: nil, otherAudio: false, memoryMB: nil, wakes: 0, state: .off)
        let fields = StandbyRow(time: 1, event: .beat(wild)).fields
        try contract.check(fields)
        precondition(fields["batt"] as? Int == 100 && fields["gate_pct"] as? Int == 100 && fields["stage2_pct"] as? Int == 0 && fields["up"] as? Int == 0)
        precondition(fields["chg"] == nil && fields["out"] == nil && fields["mem_mb"] == nil, "what the phone does not know is left out")
    }

    /// One value outside the bridge's bounds refuses the whole report, and with it everything else that happened. The bridge's
    /// own check reads these rows (Bridge/bridge_diagnostics.py).
    static func theMacTakesEveryNumber() throws {
        let now = 1_798_160_000
        var bodies: [[String: Any]] = [], names: [String] = []
        func post(_ name: String, _ event: StandbyRow.Event, version: String = "1.1.1") {
            let row = StandbyBatch.Queued(arm: arm, row: StandbyRow(time: now, event: event))
            bodies.append(StandbyBatch.next([row], version: version, build: version == "1.1.1" ? "101" : version)!.body)
            names.append(name)
        }
        for value in [Int.max, .min, -1, 60_001, 0, 5] {
            var beat = StandbyBeat(up: value, battery: value, charging: true, thermal: .fair, lowPower: false, gatePercent: value, looks: value,
                                   lookMsP50: value, lookMsP90: value, stage2Percent: value, buffers: value, zeroBuffers: value, out: .speaker,
                                   otherAudio: false, memoryMB: value, wakes: value, state: .listening)
            post("beat \(value)", .beat(beat))
            beat.lookMsP50 = 0
            post("beat, half of it, \(value)", .beat(beat))
            for score in [-Float.greatestFiniteMagnitude, -100.5, 0.000_6, .greatestFiniteMagnitude, .nan, -.infinity, -0.4] {
                post("wake \(value) \(score)", .wake(WakeEvent(score: score, phraseEnd: 1, variant: value, look: value, lookMs: value), sent: false))
            }
            post("arm \(value)", .arm(recipe: .parMix, out: .speaker, input: .micBuiltIn, rate: value, why: .user))
            post("resume \(value)", .resume(step: value, ok: false, code: value))
            post("conv \(value)", .conversation(StandbyConversationEnd(why: .user, turns: value, seconds: value)))
            post("stall \(value)", .stall(value))
            post("restart \(value)", .restart(value))
            post("error \(value)", .error(StandbyFault(code: value), at: .play))
            post("ear \(value)", .ear(StandbyEar(recipe: .parMix, answer: .same, differences: [], sham: true, part: value, out: nil)))
        }
        for version in ["1.2-beta", "", String(repeating: "1.", count: 20), "unknown"] { post("version \(version)", .stall(1), version: version) }
        let refused = try zip(names, bridge(bodies, now: now)).filter { !$1 }.map(\.0)
        precondition(refused.isEmpty, "the bridge refuses \(refused.count) of \(names.count): \(refused.prefix(8))")

        // At the bound, and not dropped or set to zero.
        func fields(_ event: StandbyRow.Event) -> [String: Any] { StandbyRow(time: 1, event: event).fields }
        let slow = fields(.wake(WakeEvent(score: 3, phraseEnd: 0, variant: 0, look: 1, lookMs: 75_000), sent: false))
        precondition(slow["look_ms"] as? Int == 60_000 && slow["score"] as? Double == 0)
        precondition(fields(.resume(step: 9, ok: true, code: nil))["step"] as? Int == 5 && fields(.conversation(StandbyConversationEnd(why: .user, seconds: 90_000)))["secs"] as? Int == 86_400)
    }

    // MARK: version 2 (docs/voice/bridge.md)

    /// Every row that only version 2 has, with every word it can hold and with numbers from anywhere.
    static func newRows() -> [StandbyRow] {
        var events: [StandbyRow.Event] = []
        let moments = StandbySituation.App.allCases.map { StandbyMoment(number: 1, since: 127, situation: StandbySituation(app: $0, otherAudio: true, secondsLeft: 28.7)) }
            + [StandbyMoment(), StandbyMoment(number: .max, since: -4, situation: StandbySituation(secondsLeft: -1)), StandbyMoment(number: -1, since: .max, situation: StandbySituation(secondsLeft: .infinity))]
        for reason in StandbyNotice.Reason.allCases {
            events.append(.said(StandbyNotice(kind: .began, reason: reason, wasSuspended: false), twin: StandbyNotice(kind: .inactive, reason: reason, source: .system), moments[2]))
        }
        for source in StandbyNotice.Source.allCases { events.append(.said(StandbyNotice(kind: .inactive, source: source), twin: nil, moments[0])) }
        for advice in StandbyNotice.Advice.allCases {
            events.append(.said(StandbyNotice(kind: .recommendation, advice: advice), twin: StandbyNotice(kind: .ended, shouldResume: advice == .resume), moments[1]))
        }
        for moment in moments { events.append(.said(StandbyNotice(kind: .ended), twin: nil, moment)) }
        for call in StandbyResumePlan.Call.allCases {
            for (order, deactivation) in zip(StandbyResumePlan.Order.allCases, StandbyResumePlan.Deactivation.allCases) {
                for (fault, ms) in [(nil, 12), (StandbyFault(code: .max, domain: .avfaudio), -1), (StandbyFault(code: .min, domain: .osstatus), .max), (StandbyFault.noBuffers, 3_000)] as [(StandbyFault?, Int)] {
                    for (step, moment) in moments.enumerated() {
                        events.append(.tried(StandbyTry.Call(call: call, fault: fault, ms: ms), step: step * 2 - 1, StandbyResumePlan(order: order, starts: step * 2, deactivation: deactivation), moment))
                    }
                }
            }
        }
        events += [.pause(.interrupted, number: 1), .pause(.needsForeground, number: .max), .resume(step: 0, ok: true, code: nil, number: 2)]
        return events.map { StandbyRow(time: 1_798_160_000, event: $0) }
    }

    static func version2() throws {
        let rows = newRows()
        func body(_ row: StandbyRow, detailed: Bool) -> [String: Any] {
            StandbyBatch.next([StandbyBatch.Queued(arm: arm, row: row)], version: "1.1.1", build: "102", detailed: detailed)!.body
        }
        // A bridge of version 2 takes all of them and all of version 1.
        let new = try bridge((rows + Self.rows()).map { body($0, detailed: true) }, now: 1_798_160_000)
        precondition(!new.contains(false), "refused: \(zip(rows + Self.rows(), new).first { !$1 }!.0.fields(version: 2))")
        // The numbers of an interruption stay at home when the bridge is one of version 1, and it takes what is left.
        let old = (Self.rows() + rows.filter { !$0.isVersion2 }).map { body($0, detailed: false) }
        let taken = try bridge(old, now: 1_798_160_000)
        let numbered = old.map { ($0["rows"] as! [[String: Any]])[0] }.filter { $0["n"] != nil }.map { $0["e"] as! String }
        precondition(!taken.contains(false) && Set(numbered) == ["stall", "restart"], "the n of those two is a count: \(numbered)")
        // The lists are the same on both sides, word for word.
        let words = try python("print(json.dumps({e + '.' + f: sorted(r) for e, rules in d.STANDBY_ADDED.items() for f, r in rules.items() if isinstance(r, frozenset)}))")
        let theirs = try JSONSerialization.jsonObject(with: words) as! [String: [String]]
        func ours<Word: CaseIterable & RawRepresentable>(_ type: Word.Type) -> Set<String> where Word.RawValue == String { Set(type.allCases.map(\.rawValue)) }
        let mine: [String: Set<String>] = [
            "intr.old": ["began", "ended"], "intr.new": ["inactive", "recommendation"], "intr.reason": ours(StandbyNotice.Reason.self), "intr.why": ours(StandbyNotice.Reason.self),
            "intr.src": ours(StandbyNotice.Source.self), "intr.rec": ours(StandbyNotice.Advice.self), "intr.app": ours(StandbySituation.App.self), "try.app": ours(StandbySituation.App.self),
            "conv.why": ours(StandbyConversationEnd.Why.self), "try.call": ours(StandbyResumePlan.Call.self), "try.domain": ours(StandbyFault.Domain.self), "try.order": ours(StandbyResumePlan.Order.self), "try.deact": ours(StandbyResumePlan.Deactivation.self),
        ]
        precondition(mine.allSatisfy { Set(theirs[$0.key] ?? []) == $0.value }, "\(mine.filter { Set(theirs[$0.key] ?? []) != $0.value })")
        precondition(Set(theirs.keys) == Set(mine.keys), "\(theirs.keys)")
        precondition((0...5).map { StandbyNotice.Reason(UInt($0)).rawValue } == ["default", "app_was_suspended", "built_in_mic_muted", "scene_was_backgrounded", "route_disconnected", "device_unauthenticated"])
        precondition(StandbyNotice.Reason(6) == .other && StandbyNotice.Reason(.max) == .other)
        // Whose number an error is.
        for (name, domain) in [("com.apple.coreaudio.avfaudio", StandbyFault.Domain.avfaudio), (NSOSStatusErrorDomain, .osstatus), ("AudioEngineGuard", .other), (NSCocoaErrorDomain, .other)] {
            precondition(StandbyFault(NSError(domain: name, code: 7)) == StandbyFault(code: 7, domain: domain), name)
        }
    }

    /// What waits is sent in the version the bridge has when it is sent.
    static func eachBridgeItsVersion() async {
        let mac = Mac(), reporter = mac.reporter()
        reporter.detailed = true
        for row in [newRows()[0], rows()[0], newRows()[0]] { reporter.add(row, arm: arm) }
        reporter.detailed = false
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.map(\.count) == [1], "only what version 1 has: \(mac.bodies)")
        for row in [newRows()[0], newRows()[1]] { reporter.add(row, arm: arm) }
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.count == 1, "nothing left to send, and no empty report")
        reporter.detailed = true
        for row in [newRows()[0], rows()[0]] { reporter.add(row, arm: arm) }
        reporter.close()
        await mac.settle()
        precondition(mac.bodies.map(\.count) == [1, 2])
    }

    /// Python's word for each report, from the code the Mac runs.
    static func bridge(_ bodies: [[String: Any]], now: Int) throws -> [Bool] {
        let answer = try python("for body in json.load(sys.stdin): print(int(bool(d.clean_standby(body, \(now)))))", bodies)
        let words = String(decoding: answer, as: UTF8.self).split(separator: "\n")
        precondition(words.count == bodies.count, "the bridge's check did not run")
        return words.map { $0 == "1" }
    }

    /// Runs a line with the bridge's own module as `d`.
    static func python(_ line: String, _ bodies: [[String: Any]] = []) throws -> Data {
        let code = "import json, sys; sys.path.insert(0, 'Bridge'); import bridge_diagnostics as d\n" + line
        let python = Process(), input = Pipe(), output = Pipe()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        python.arguments = ["python3", "-B", "-c", code]
        (python.standardInput, python.standardOutput) = (input, output)
        try python.run()
        let data = try JSONSerialization.data(withJSONObject: bodies)
        DispatchQueue.global().async { input.fileHandleForWriting.write(data); try? input.fileHandleForWriting.close() }
        let answer = output.fileHandleForReading.readDataToEndOfFile()
        python.waitUntilExit()
        precondition(python.terminationStatus == 0, "the bridge's code did not run: exit \(python.terminationStatus)")
        return answer
    }

    // MARK: batches

    static func batches(_ contract: Contract) throws {
        // 400 mixed rows, then a second arming: whole, in order, each batch one arming, 24 rows and 4,095 bytes at most.
        let all = rows(), other = UUID()
        var queue = (0..<400).map { StandbyBatch.Queued(arm: arm, row: StandbyRow(time: $0, event: all[$0 % all.count].event)) }
        queue += (400..<410).map { StandbyBatch.Queued(arm: other, row: StandbyRow(time: $0, event: .stall($0))) }
        var times: [Int] = [], arms: [String] = [], largest = 0
        while let batch = StandbyBatch.next(queue, version: "1.1.1", build: "101") {
            queue.removeFirst(batch.count)
            let data = try JSONSerialization.data(withJSONObject: batch.body)
            let body = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            let sent = body["rows"] as! [[String: Any]]
            precondition(Set(body.keys) == ["v", "arm", "version", "build", "rows"] && body["v"] as? Int == 1)
            precondition(body["version"] as? String == "1.1.1" && body["build"] as? String == "101" && UUID(uuidString: body["arm"] as! String) != nil)
            precondition(data.count < 4_096 && !sent.isEmpty && sent.count <= 24 && sent.count == batch.count)
            for row in sent { try contract.check(row) }
            times += sent.map { $0["t"] as! Int }
            arms.append(body["arm"] as! String)
            largest = max(largest, sent.count)
        }
        precondition(times == Array(0..<410) && arms.last == other.uuidString && arms.filter { $0 == other.uuidString }.count == 1)
        let beats = (0..<24).map { _ in StandbyBatch.Queued(arm: arm, row: all[1]) }
        precondition(StandbyBatch.next(beats, version: "1", build: "1")!.count < 24, "24 full beats are over the size: split")
        let small = (0..<30).map { StandbyBatch.Queued(arm: arm, row: StandbyRow(time: $0, event: .stall($0))) }
        precondition(StandbyBatch.next(small, version: "1", build: "1")!.count == 24 && largest <= 24)
        precondition(StandbyBatch.next([], version: "1", build: "1") == nil)
    }

    // MARK: sending

    static func sharingSwitch() async {
        let mac = Mac()
        mac.sharing = false
        let reporter = mac.reporter()
        reporter.add(rows()[0], arm: arm)
        reporter.flush()
        mac.sharing = true
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.isEmpty, "nothing is kept while sharing is off")
        reporter.add(rows()[0], arm: arm)
        mac.sharing = false  // turned off with a row waiting
        reporter.flush()
        mac.sharing = true
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.isEmpty)
        reporter.add(rows()[0], arm: arm)
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.count == 1)
        // Another Mac: what waits still goes to the old one, once. The new one gets only its own rows.
        let next = Mac()
        reporter.add(StandbyRow(time: 7, event: .disarm(.gateway)), arm: arm)
        reporter.close()
        mac.successor = next
        reporter.add(StandbyRow(time: 8, event: .stall(1)), arm: UUID())
        reporter.flush()
        await mac.settle()
        await next.settle()
        precondition(mac.bodies.map(\.first).suffix(1) == [7] && mac.bodies.count == 2 && next.bodies.map(\.first) == [8])
        reporter.close()
        await next.settle()
        precondition(next.bodies.count == 1, "nothing left to send")
    }

    static func threeTriesThenDrop() async {
        let mac = Mac()
        mac.failures = 2
        let reporter = mac.reporter()
        reporter.add(StandbyRow(time: 1, event: .stall(1)), arm: arm)
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.count == 3 && mac.waits == [1, 2] && Set(mac.bodies.map(\.first)) == [1], "the third try got through")
        (mac.failures, mac.bodies) = (3, [])
        reporter.add(StandbyRow(time: 2, event: .stall(2)), arm: arm)
        mac.onWait = { [unowned mac] in  // a row that arrives while the first batch is failing
            mac.onWait = nil
            reporter.add(StandbyRow(time: 3, event: .stall(3)), arm: arm)
            reporter.flush()
        }
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.map(\.first) == [2, 2, 2, 3], "dropped after three, and the next batch goes on: \(mac.bodies)")
    }

    static func boundedQueue() async {
        let mac = Mac(), reporter = mac.reporter()
        for time in 0..<250 { reporter.add(StandbyRow(time: time, event: .stall(time)), arm: arm) }
        reporter.flush()
        await mac.settle()
        precondition(mac.bodies.map(\.count).reduce(0, +) == 200 && mac.bodies.first?.first == 50, "the newest 200 are kept")
    }

    /// The signed-in Mac's side: fails as often as told, and remembers each post's first time and row count.
    @MainActor final class Mac {
        var sharing = true, failures = 0
        var bodies: [(first: Int, count: Int)] = []
        var waits: [Int] = []
        var onWait: (() -> Void)?
        private var idle = 0

        func reporter() -> StandbyReporter {
            StandbyReporter(version: "1.1.1", build: "101", post: { [unowned self] in successor?.take() ?? take() },
                            wait: { [unowned self] attempt in waits.append(attempt); onWait?() })
        }

        /// The Mac that is signed in once this one is not.
        var successor: Mac?

        private func take() -> StandbyReporter.Post? {
            guard sharing else { return nil }
            return { body in
                try await MainActor.run {
                    let rows = body["rows"] as! [[String: Any]]
                    self.bodies.append((rows[0]["t"] as! Int, rows.count))
                    self.idle = 0
                    guard self.failures > 0 else { return }
                    self.failures -= 1
                    throw APIError.badResponse
                }
            }
        }

        /// Sends run in tasks. Give them the main actor until none has posted for a while.
        func settle() async {
            idle = 0
            while idle < 50 { idle += 1; await Task.yield(); try? await Task.sleep(for: .microseconds(200)) }
        }
    }
}

/// Section 10 as data: the fields of each event and the fixed values of a field, from the contract's bullets.
struct Contract {
    var fields: [String: Set<String>] = [:]
    var values: [String: [String: Set<String>]] = [:]
    var ports: Set<String> = []

    init() throws {
        let text = try String(contentsOfFile: "docs/voice/STANDBY.md", encoding: .utf8)
        let section = text.components(separatedBy: "\n## 10.")[1].components(separatedBy: "\n## 11.")[0]
        // A bullet and its continuation lines are one line here.
        let joined = section.replacingOccurrences(of: #"\n +(?=[^ \-])"#, with: " ", options: .regularExpression)
        for line in joined.components(separatedBy: "\n") {
            if line.hasPrefix("- `out` and `in` are port types") { ports = Self.names(line.components(separatedBy: ":")[1]); continue }
            guard line.hasPrefix("  - `"), let colon = line.firstIndex(of: ":") else { continue }
            let rest = String(line[line.index(after: colon)...])
            for event in Self.names(Self.outside(String(line[..<colon]))) {
                fields[event] = Self.names(Self.outside(rest))
                let pattern = try NSRegularExpression(pattern: "`([a-z0-9_]+)` \\(([^)]*)\\)")
                for match in pattern.matches(in: rest, range: NSRange(rest.startIndex..., in: rest)) {
                    let inside = Self.names(String(rest[Range(match.range(at: 2), in: rest)!]))
                    if !inside.isEmpty { values[event, default: [:]][String(rest[Range(match.range(at: 1), in: rest)!])] = inside }
                }
            }
        }
        precondition(fields.count == 11 && ports.count == 15 && fields["beat"]!.count == 17, "read \(fields)")
    }

    /// Without what stands in brackets.
    private static func outside(_ text: String) -> String { text.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression) }

    private static func names(_ text: String) -> Set<String> {
        let parts = text.components(separatedBy: "`")
        return Set(stride(from: 1, to: parts.count, by: 2).map { parts[$0] })
    }

    func matchesTheEnums() throws {
        precondition(Set(StandbyPort.allCases.map(\.rawValue)) == ports)
        precondition(Set(StandbyArmReason.allCases.map(\.rawValue)) == values["arm"]!["why"])
        precondition(Set(StandbyDisarm.allCases.map(\.rawValue)) == values["disarm"]!["why"])
        precondition(Set(StandbyState.Pause.allCases.map(\.rawValue)) == values["pause"]!["why"])
        precondition(Set(StandbyConversationEnd.Why.allCases.map(\.rawValue)).subtracting(["no_audio"]) == values["conv"]!["why"], "and one word of version 2")
        precondition(Set(StandbyFault.Site.allCases.map(\.rawValue)) == values["error"]!["at"])
        precondition(Set(StandbyBeat.Thermal.allCases.map(\.rawValue)) == values["beat"]!["therm"])
        precondition(Set(StandbyEar.Answer.allCases.map(\.rawValue)) == values["ear"]!["ans"])
        precondition(Set(StandbyEar.Difference.allCases.map(\.rawValue)) == values["ear"]!["diffs"])
    }

    /// One row the way the bridge reads it: known names and values only, whole numbers, and no free text at all.
    func check(_ row: [String: Any]) throws {
        let event = row["e"] as! String
        guard let known = fields[event] else { preconditionFailure("unknown event \(event)") }
        precondition(row["t"] is Int, "t is a whole number")
        for (name, value) in row where name != "t" && name != "e" {
            precondition(known.contains(name), "\(event) has no field \(name)")
            let texts = (value as? [String]) ?? (value as? String).map { [$0] } ?? []
            if name == "out" || name == "in" { precondition(texts.count == 1 && ports.contains(texts[0])) }
            else if name == "recipe" { precondition(texts[0].range(of: "^[a-z0-9_]{1,24}$", options: .regularExpression) != nil) }
            else if name == "fourcc" { precondition(texts[0].range(of: "^[ -~]{4}$", options: .regularExpression) != nil) }
            else if name == "state" { precondition(["off", "arming", "listening", "conversation", "paused", "failed"].contains(texts[0])) }
            else if let allowed = values[event]?[name] { precondition(!texts.isEmpty && Set(texts).isSubset(of: allowed), "\(event).\(name) \(texts)") }
            else {
                precondition(texts.isEmpty && value is NSNumber, "\(event).\(name) is text")
                if name != "score" { precondition((value as! NSNumber).doubleValue == Double((value as! NSNumber).intValue), "\(event).\(name)") }
            }
        }
    }
}
