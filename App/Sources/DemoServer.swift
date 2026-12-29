import Foundation

/// Sample mode and screenshot QA sign in to a fixture gateway. `DemoURLProtocol` answers its requests
/// locally. The `-HMDemo 1` launch shortcut is Debug-only.
///
/// - `-HMOpenChat default/demo-thermocline` opens the demo conversation (existing DEBUG hook).
/// - `-HMDemoDraft 1` puts a draft in that chat's composer, so the send button shows its live state.
/// - With `-HMTab 2` (Projects): `-HMOpenProject birds` opens that project, `-HMOpenWorkspace context|chats` its
///   workspace on that section, and `-HMOpenNewFromChat 1` the "New project from a chat" sheet.
/// - `-HMDemoFallback 1` makes a different model the last to answer, so the chat header names both models.
/// - `-HMDemoLive 1` makes that chat's reply still running on the "Mac": a live tool row and the stop button.
/// - `-HMDemoKaomoji 1` (with Live) adds a Hermes-style status for checking the Kawaii faces switch.
/// - `-HMDemoApproval 1` (with Live) adds an approval request to the running reply.
/// - `-HMDemoFinishAfter N` (with Live) finishes that reply N seconds after its stream opens. Send the app to the
///   background first and the reply notification fires, as it would on a phone.
enum DemoMode {
    static let origin = URL(string: "https://demo.tail0000.ts.net")!
    static let chatID = "demo-thermocline"
    static let runID = "turn_demo0000000000000000000000000001"

    /// Sample mode: "Explore a sample" on the sign-in screen. The whole app runs on these fixtures, nothing leaves
    /// the phone, so App Review (and anyone without a Mac) can try every screen. Debug builds also take `-HMDemo 1`.
    static let sampleKey = "hm.sampleMode"
    static var login: GatewayLogin { GatewayLogin(server: origin, token: "demo") }
    static var sample: Bool { UserDefaults.standard.bool(forKey: sampleKey) }
    static var isOn: Bool {
        #if DEBUG
        if flag("HMDemo") { return true }
        #endif
        return sample
    }
    #if DEBUG
    static var live: Bool { flag("HMDemoLive") }
    static var approval: Bool { flag("HMDemoApproval") }
    static var draft: Bool { flag("HMDemoDraft") }
    static var finishAfter: TimeInterval? {
        let seconds = UserDefaults.standard.double(forKey: "HMDemoFinishAfter")
        return seconds > 0 ? seconds : nil
    }
    #else
    static var live: Bool { false }
    static var approval: Bool { false }
    static var draft: Bool { false }
    static var finishAfter: TimeInterval? { nil }
    #endif

    /// The live reply finished (`-HMDemoFinishAfter`): the Mac no longer lists it, and the transcript has the answer.
    static var finished: Bool {
        get { finishedLock.withLock { finishedValue } }
        set { finishedLock.withLock { finishedValue = newValue } }
    }
    private static let finishedLock = NSLock()
    nonisolated(unsafe) private static var finishedValue = false

    #if DEBUG
    private static func flag(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: key) || ProcessInfo.processInfo.environment[key] == "1"
    }
    #endif
}

#if DEBUG
/// `-HMDemoMedia YES`'s files. AVPlayer reads files and HTTP itself and never sees DemoURLProtocol, so the media
/// request for these digests is a file written on first use: a soft six-second tone, and bytes that are not audio.
enum DemoMedia {
    static let audioDigest = "demo-media-tone", audioName = "release-note.wav"
    static let brokenDigest = "demo-media-damaged", brokenName = "damaged-copy.m4a"
    static let brokenVideoDigest = "demo-media-damaged-video", brokenVideoName = "damaged-recording.mp4"

    static func file(for digest: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-demo-media", isDirectory: true)
        switch digest {
        case audioDigest: return write(folder.appendingPathComponent(audioName)) { wav(seconds: 6) }
        case brokenDigest: return write(folder.appendingPathComponent(brokenName)) { Data(repeating: 0x5A, count: 4096) }
        case brokenVideoDigest: return write(folder.appendingPathComponent(brokenVideoName)) { Data(repeating: 0x5A, count: 4096) }
        default: return nil
        }
    }

    private static func write(_ url: URL, _ make: () -> Data) -> URL? {
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? make().write(to: url, options: .atomic)) == nil ? nil : url
    }

    /// 16-bit mono PCM at 16 kHz: a quiet 440 Hz tone with short fades.
    static func wav(seconds: Double, rate: Int = 16_000) -> Data {
        let count = Int(seconds * Double(rate))
        var pcm = Data(capacity: count * 2)
        for n in 0..<count {
            let t = Double(n) / Double(rate)
            let fade = min(1, t / 0.2, (seconds - t) / 0.2)
            let sample = Int16(sin(2 * Double.pi * 440 * t) * 0.15 * fade * Double(Int16.max))
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        var d = Data()
        func u32(_ x: UInt32) { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ x: UInt16) { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count)); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2))
        u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }
}
#endif

/// Answers every request while demo mode is on. Unknown routes get a 404 like an older bridge would.
final class DemoURLProtocol: URLProtocol {
    /// Heartbeats for an open event stream, on the loading thread's run loop (where the client must be called).
    private var heartbeat: Timer?
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var schedules: [String: [[String: Any]]] = [:]
    nonisolated(unsafe) private static var draftSessions: [String: String] = [:]
    nonisolated(unsafe) private static var compactedAt: [String: Date] = [:]
    nonisolated(unsafe) private static var runtimePolicies: [String: [String: String]] = [:]
    /// Messages sent in sample mode and their replies, per chat, so they stay in the transcript after reloads.
    nonisolated(unsafe) static var sentRows: [String: [[String: Any]]] = [:]
    /// Sample turns waiting for their event stream: turn id -> (chat, reply).
    nonisolated(unsafe) private static var sampleTurns: [String: (session: String, reply: String)] = [:]
    /// The lane a v1.4 bridge reports for each voice turn: "fast" when the send used its draft, else "agent".
    nonisolated(unsafe) private static var voiceLanes: [String: String] = [:]
    private var sampleTimers: [Timer] = []
    #if DEBUG
    nonisolated(unsafe) private static var switchFixturePhase = UserDefaults.standard.bool(forKey: "HMDemoSwitchAsk") ? "ask" : "pending"
    private static let fixtureChoice = ["model": "deepseek-v4-flash", "provider": "deepseek"]
    #endif

    // Installed only on sample sessions. Requests already queued there remain offline when the sample is closed.
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return fail() }
        let path = url.path
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let method = request.httpMethod ?? "GET"
        #if DEBUG
        // `-HMDemoLatency <ms>`: every request waits, like a slow Mac, so first-load placeholders can be seen.
        let latency = UserDefaults.standard.integer(forKey: "HMDemoLatency")
        if latency > 0 { Thread.sleep(forTimeInterval: Double(latency) / 1000) }
        #endif
        // Voice mode's routes (Voice/VoiceDemoBridge.swift). Every request is noted there for the voice tests.
        VoiceDemoBridge.record(method: method, path: path, body: requestBody)
        #if HM_VOICE_DEMO
        if VoiceDemoBridge.takesNothing, method == "POST", path.hasPrefix("/m/chat/") { return }
        #endif
        if path.hasPrefix("/m/voice/"), VoiceDemoBridge.handle(self, method: method, path: path, body: jsonBody()) { return }

        if method == "GET", path.hasPrefix("/m/turns/"), path.hasSuffix("/events") {
            let id = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
            if let turn = Self.stateLock.withLock({ Self.sampleTurns[id] }) { return sampleStream(id, turn) }
            return stream(after: request.value(forHTTPHeaderField: "Last-Event-ID").flatMap(Int.init))
        }
        if method == "GET", path == "/m/chat/default/\(DemoMode.chatID)/activity" {
            let rows = [["seq": 1, "label": "read weather"], ["seq": 2, "label": "created forecast"],
                        ["seq": 3, "label": "updated forecast"]]
            let after = Int(q("after") ?? "") ?? 0
            return respond(200, ["epoch": "demo", "sequence": 3, "gap": false, "pending": DemoMode.approval,
                                 "rows": rows.filter { ($0["seq"] as? Int ?? 0) > after }])
        }
        #if DEBUG
        // The scroll gate's late photos (`PerfHarness.mixedRows`): `probe-<n>-<w>-<h>` arrives after
        // `-HMDemoImageDelay` ms (default 700), on this thread's run loop so the event stream keeps flowing.
        if method == "GET", path.hasPrefix("/m/chat/default/\(DemoMode.chatID)/media/probe-") {
            let bits = (path.split(separator: "/").last ?? "").split(separator: "-").compactMap { Int($0) }
            guard bits.count == 3, let data = PerfHarness.probeImage(width: bits[1], height: bits[2], seed: bits[0]),
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "image/jpeg"]) else { return fail() }
            let set = UserDefaults.standard.integer(forKey: "HMDemoImageDelay")
            let delay = Double(set > 0 ? set : 700) / 1000 + Double(bits[0] % 5) * 0.15
            let later = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            RunLoop.current.add(later, forMode: .common)
            sampleTimers.append(later)
            return
        }
        if method == "GET", path == "/m/chat/default/\(DemoMode.chatID)/media/scroll-sample",
           let directory = UserDefaults.standard.string(forKey: "HMDemoDir"),
           let data = FileManager.default.contents(atPath: directory + "/sample.jpeg"),
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                          headerFields: ["Content-Type": "image/jpeg"]) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        #endif
        let parts = path.split(separator: "/").map(String.init)
        let body: Any?
        switch (method, parts.first == "m" ? Array(parts.dropFirst()) : parts) {
        case ("GET", ["health"]): body = DemoFixtures.health
        case ("GET", ["status"]): body = DemoFixtures.status()
        case ("GET", ["bots"]): body = ["bots": DemoFixtures.bots]
        case ("GET", ["sessions"]), ("GET", ["desktop"]), ("GET", ["telegram"]):
            if UserDefaults.standard.bool(forKey: "HMDemoEmpty") {
                body = ["data": [Any](), "next": NSNull()]
                break
            }
            if UserDefaults.standard.bool(forKey: "HMDemoError") { return respond(503, ["error": "Demo gateway is unavailable"]) }
            body = ["data": DemoFixtures.sessions(profile: q("profile"), exclude: q("exclude"), source: parts.last), "next": NSNull()]
        case ("GET", ["archived"]): body = ["data": [Any](), "next": NSNull()]
        case ("GET", ["search"]):
            let text = (q("q") ?? "").lowercased()
            body = ["data": DemoFixtures.sessions(profile: q("profile"), exclude: nil, source: nil).filter {
                text.isEmpty || (($0["title"] as? String) ?? "").lowercased().contains(text)
                    || (($0["preview"] as? String) ?? "").lowercased().contains(text)
            }]
        case ("GET", let p) where p.count == 6 && p[0] == "p" && p[2] == "api" && p[3] == "sessions" && p[5] == "messages":
            var rows = DemoFixtures.transcript(session: p[4])
            #if DEBUG
            let long = UserDefaults.standard.integer(forKey: "HMDemoLong")
            if long > 0, p[4] == DemoMode.chatID {
                let t0 = Date().timeIntervalSince1970 - Double(long) * 60 - 7200
                rows = (UserDefaults.standard.bool(forKey: "HMDemoMixed") ? PerfHarness.mixedRows(long, from: t0)
                        : PerfHarness.longRows(long, from: t0)) + rows
            }
            // Hold back the fixture page to exercise a slow transcript load.
            let delay = UserDefaults.standard.integer(forKey: "HMDemoDelay")
            if delay > 0 { Thread.sleep(forTimeInterval: Double(delay) / 1000) }
            #endif
            #if DEBUG
            // A real chat's page exported from the Mac (-HMDemoFile /path.json), to reproduce layout bugs that the
            // short uniform demo rows never trigger.
            if let file = UserDefaults.standard.string(forKey: "HMDemoFile"), p[4] == DemoMode.chatID,
               let data = FileManager.default.contents(atPath: file),
               let real = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                body = real
                break
            }
            // Several real chats with their older pages (-HMDemoDir /dir): `<sid>.json` is the newest page and
            // `<sid>@<offset>.json` each earlier one, exported with the bridge's native_timeline_page.
            if let dir = UserDefaults.standard.string(forKey: "HMDemoDir") {
                let offset = Int(q("offset") ?? "0") ?? 0
                let name = offset == 0 ? "\(p[4]).json" : "\(p[4])@\(offset).json"
                if let data = FileManager.default.contents(atPath: (dir as NSString).appendingPathComponent(name)),
                   let real = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    body = real
                    break
                }
                if offset > 0 { body = ["data": [Any](), "has_more": false, "next_offset": offset]; break }
            }
            #endif
            body = ["data": rows, "has_more": false, "next_offset": 100]
        case ("GET", let p) where p.count == 5 && p[0] == "p" && p[2] == "api" && p[3] == "model" && p[4] == "options":
            body = DemoFixtures.catalog
        case ("GET", let p) where p.count == 3 && p[0] == "runtime":
            var runtime = DemoFixtures.runtime
            let key = p[1] + "/" + p[2]
            if let policy = Self.stateLock.withLock({ Self.runtimePolicies[key] }) { runtime["policy"] = policy }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "HMDemoSwitch") {
                let phase = Self.stateLock.withLock { Self.switchFixturePhase }
                if phase == "applied" { runtime["policy"] = Self.fixtureChoice }
                else if phase != "kept" {
                    var state: [String: Any] = ["pending": Self.fixtureChoice]
                    if phase == "ask" {
                        state["confirmation"] = ["title": "Switch to DeepSeek?", "message": "Re-read this chat?",
                            "context_tokens": 180000, "scope": "session", "warnings": [["kind": "context_cache"]],
                            "estimated_usd": 0.63, "token": "sample-confirm"] as [String: Any]
                    }
                    runtime["switch_state"] = state
                }
            }
            #endif
            body = runtime
        case ("POST", let p) where p.count == 4 && p[0] == "chat" && p[3] == "runtime":
            let request = jsonBody()
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "HMDemoSwitch") {
                guard request["confirmation_token"] as? String == "sample-confirm" else {
                    return respond(400, ["error": "Confirm the sample switch first."])
                }
                Self.stateLock.withLock {
                    Self.switchFixturePhase = request["keep_current"] as? Bool == true ? "kept" : "applied"
                }
                return respond(200, ["timing": "saved"])
            }
            #endif
            let key = p[1] + "/" + p[2]
            Self.stateLock.withLock {
                var policy = Self.runtimePolicies[key] ?? (DemoFixtures.runtime["policy"] as? [String: String] ?? [:])
                if request["reset_model"] as? Bool == true {
                    policy.removeValue(forKey: "model")
                    policy.removeValue(forKey: "provider")
                }
                if request["reset_effort"] as? Bool == true { policy.removeValue(forKey: "effort") }
                for field in ["model", "provider", "effort"] {
                    if let value = request[field] as? String { policy[field] = value }
                }
                Self.runtimePolicies[key] = policy
            }
            body = ["timing": "saved"]
        case ("GET", ["commands"]): body = DemoFixtures.commands
        case ("GET", let p) where p.count == 3 && p[0] == "chat" && p[2] == "media-capabilities":
            body = ["images": true, "files": true, "video": false, "max_file_bytes": 31_457_280, "max_video_bytes": 8_388_608]
        case ("GET", let p) where p.count == 4 && p[0] == "chat" && p[3] == "context":
            let date = Self.stateLock.withLock { Self.compactedAt[p[1] + "/" + p[2]] }
            body = ContextBreakdown.demoBody(session: p[2], compactedAt: date)
        case ("POST", let p) where p.count == 5 && p[0] == "chat" && p[3] == "context" && p[4] == "compact":
            Self.stateLock.withLock { Self.compactedAt[p[1] + "/" + p[2]] = Date() }
            body = ["compaction": ["state": "running", "message": "Compacting. This takes a minute or two."]]
        case ("GET", let p) where p.count == 4 && p[0] == "chat" && p[3] == "queue": body = ["pending": [Any](), "paused": false]
        case ("POST", let p) where p.count == 4 && p[0] == "chat" && ["send", "send-once"].contains(p[3]):
            let text = (jsonBody()["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let voiceTurn = VoiceDemoBridge.voiceTurn(jsonBody())
            let id = voiceTurn?.id
                ?? "turn_sample" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            let reply = DemoFixtures.sampleReply(to: text) + VoiceDemoBridge.replyNote(for: voiceTurn)
            let now = Date().timeIntervalSince1970
            Self.stateLock.withLock {
                var rows = Self.sentRows[p[2], default: []]
                rows.append(["id": 9000 + rows.count, "role": "user", "content": text, "timestamp": now])
                Self.sentRows[p[2]] = rows
                Self.sampleTurns[id] = (p[2], reply)
                if let voiceTurn { Self.voiceLanes[id] = voiceTurn.usedDraft ? "fast" : "agent" }
            }
            return respond(202, ["turn_id": id, "status": "started"])
        case ("POST", let p) where p.count == 3 && p[0] == "chat" && p[2] == "new":
            let draft = jsonBody()["request_id"] as? String ?? UUID().uuidString
            let session = Self.stateLock.withLock {
                let key = p[1] + "/" + draft
                if let s = Self.draftSessions[key] { return s }
                let s = "demo-new-" + UUID().uuidString
                Self.draftSessions[key] = s
                return s
            }
            return respond(201, ["session_id": session])
        case ("POST", let p) where p.count == 4 && p[0] == "chat" && ["schedule", "scheduled", "unschedule"].contains(p[3]):
            return scheduledRequest(key: p[1] + "/" + p[2], action: p[3])
        case ("GET", ["addons", "catalog"]):
            body = DemoFixtures.addons(kind: q("kind") ?? "skills", query: q("q") ?? "")
        case ("GET", ["addons", "detail"]):
            let item = (DemoFixtures.addons(kind: q("kind") ?? "skills", query: "")["items"] as? [[String: Any]] ?? [])
                .first { $0["id"] as? String == q("id") } ?? [:]
            body = ["item": item, "readme": "# \(item["name"] ?? "Skill")\n\nWhat it does, when Hermes loads it, and the steps it follows.",
                    "files": ["SKILL.md", "references/checklist.md"], "env": q("kind") == "mcp"
                        ? [["name": "LINEAR_API_KEY", "description": "From Linear settings → API", "secret": true, "required": true]] : [],
                    "capabilities": q("kind") == "plugins" ? ["Run shell commands", "Read files in your projects"] : [],
                    "suggest": q("kind") == "mcp" ? ["What's assigned to me this week?"] : []]
        case ("GET", ["addons", "scan"]):
            body = ["verdict": "caution", "policy": "ask", "reason": "Runs shell commands in its examples.",
                    "severity_counts": ["medium": 1, "low": 2], "scan_id": "scan_demo",
                    "findings": [["severity": "medium", "title": "Shell command in an example", "file": "SKILL.md"]]]
        case ("GET", let p) where p.count == 4 && p[0] == "chat" && p[3] == "search":
            // Find in chat over the fixture transcript, shaped like the bridge's answer.
            let needle = (q("q") ?? "").lowercased()
            let hits: [[String: Any]] = DemoFixtures.transcript(session: p[2]).compactMap { row in
                guard let role = row["role"] as? String, role == "user" || role == "assistant",
                      let text = row["content"] as? String, needle.count >= 2,
                      let r = text.lowercased().range(of: needle) else { return nil }
                return ["message_id": row["id"] ?? 0, "role": role, "timestamp": row["timestamp"] ?? 0, "snippet": text,
                        "offset": text.lowercased().distance(from: text.lowercased().startIndex, to: r.lowerBound),
                        "length": needle.count]
            }
            body = ["query": needle, "results": hits, "total": hits.count, "truncated": false]
        case ("GET", let p) where p.count == 3 && p[0] == "pins":
            #if DEBUG
            // `-HMPinsDelay <ms>`: the pinned bar arrives after the transcript has laid out, like a slow Mac.
            let pinsDelay = UserDefaults.standard.integer(forKey: "HMPinsDelay")
            if pinsDelay > 0 { Thread.sleep(forTimeInterval: Double(pinsDelay) / 1000) }
            #endif
            body = ["pins": p[2] == DemoMode.chatID ? DemoFixtures.pins : [], "limit": 50]
        case ("POST", ["turns", DemoMode.runID, "approval"]):
            let answer = jsonBody()
            guard answer["request_id"] as? String == "apr_demo_push",
                  let choice = answer["choice"] as? String, ["once", "session", "deny"].contains(choice) else {
                return respond(400, ["error": "Unknown sample approval"])
            }
            body = ["ok": true]
        case ("POST", ["turns", "turn_a", "stop"]) where Self.delaysVoiceText("turn_a"):
            _ = Self.stateLock.withLock { Self.sampleTurns.removeValue(forKey: "turn_a") }
            body = ["ok": true]
        case ("GET", ["turns"]):
            body = ["turns": DemoMode.live && !DemoMode.finished
                ? [["turn_id": DemoMode.runID, "profile": "default", "session_id": DemoMode.chatID, "done": false]] : []]
        case ("GET", ["projects"]): body = DemoFixtures.projects
        case ("GET", ["workspaces"]): body = DemoFixtures.workspaceIndex
        case ("GET", let p) where p.count == 2 && p[0] == "workspaces": body = DemoFixtures.workspace(p[1])
        case ("PUT", let p) where p.count == 3 && p[0] == "workspaces" && ["rules", "instructions"].contains(p[2]):
            let text = jsonBody()[p[2]] as? String ?? ""
            body = ["ok": true, "revision": DemoFixtures.revision(text)]
        case ("DELETE", let p) where p.count == 3 && p[0] == "workspaces" && p[2] == "chats": body = ["ok": true]
        case ("GET", let p) where p.first == "workspace-artifacts": body = ["artifacts": [Any]()]
        case ("GET", ["manage", "bots"]): body = DemoFixtures.manageBots
        case (_, let p) where p.count >= 4 && p[0] == "manage" && p[1] == "bots" && p[3] == "identity":
            #if DEBUG
            let conflict = UserDefaults.standard.bool(forKey: "HMDemoIdentityConflict")
            #else
            let conflict = false
            #endif
            let (status, identity) = DemoBotIdentity.shared.respond(bot: p[2], path: Array(p.dropFirst(4)),
                                                                   method: method, body: jsonBody(), conflict: conflict)
            return respond(status, identity)
        case ("GET", ["manage", "archived"]): body = ["projects": [Any](), "bots": [Any]()]
        case ("GET", ["manage", "pin"]): body = ["configured": true]
        case ("GET", ["capabilities"]):
            body = ["features": ["device_grants", "restart_v1", "auto_projects_v1", "project_rules_v1", "addons_v1", "schedule_v1", "gateway_battery_v1", "context_breakdown_v1", "bot_identity_v1"]
                        + (VoiceDemoBridge.advertised ? ["voice_v1", "voice_draft_v1"] : []),
                    "battery": ["percent": 28, "state": "onBattery", "minutes": 29, "health": 100, "cycles": 428],
                    "device_id": "dev_demo",
                    "manage_devices": true, "can_restart": true, "can_manage_addons": true, "can_edit_identity": true]
        case ("POST", ["autoprojects", "from-chat"]):
            body = ["id": "apj_demo", "state": "queued", "result": NSNull()]
        case ("GET", ["autoprojects", "jobs", "apj_demo"]):
            body = ["id": "apj_demo", "state": "done", "error": NSNull(), "code": NSNull(),
                    "result": ["project_id": "birds", "title": "Local birds", "action": "created", "chats": 3, "files": 3,
                               "rules": true, "instructions": true, "context": true]]
        case ("POST", ["autoprojects", "birds"]): body = ["ok": true, "id": "birds", "action": "keep"]
        case ("POST", ["restart"]):
            body = ["ok": true, "target": "hermes", "mode": "when_idle",
                    "message": "Hermes will restart as soon as nothing is running. Replies in progress finish first."]
        case ("GET", ["devices"]):
            body = ["devices": [["id": "dev_demo", "name": "iPhone", "method": "password",
                                 "expires": Date().addingTimeInterval(150 * 86400).timeIntervalSince1970]]]
        case ("POST", ["push", "presence"]), ("POST", ["push", "read"]): body = ["ok": true, "badge": 0]
        case ("POST", ["push", "token"]): body = ["ok": true]
        case ("GET", ["push", "prefs"]), ("POST", ["push", "prefs"]):
            body = ["replies": true, "failures": true, "approvals": true, "tasks": true]
        default: body = nil
        }
        guard let body else { return respond(404, ["error": "not found"]) }
        respond(200, body)
    }

    /// The request's body, read once: URLSession hands it over as a stream that can only be read one time.
    private(set) lazy var requestBody: Data = {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            let size = 4096
            var buffer = [UInt8](repeating: 0, count: size)
            stream.open()
            defer { stream.close() }
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: size)
                if n <= 0 { break }
                data.append(contentsOf: buffer.prefix(n))
            }
        }
        return data
    }()

    private func jsonBody() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: requestBody) as? [String: Any]) ?? [:]
    }

    private func scheduledRequest(key: String, action: String) {
        let request = jsonBody()
        let result: (Int, [String: Any]) = Self.stateLock.withLock {
            var waiting = Self.schedules[key, default: []]
            if action == "schedule" {
                guard let text = request["text"] as? String, !text.isEmpty,
                      let at = request["at"] as? Double, at > Date.now.timeIntervalSince1970 else {
                    return (400, ["error": "Choose a message and a future time."])
                }
                let row: [String: Any] = ["id": UUID().uuidString, "text": text, "due": at,
                                          "reason": request["reason"] as? String ?? "scheduled"]
                waiting.append(row)
                waiting.sort { ($0["due"] as? Double ?? 0) < ($1["due"] as? Double ?? 0) }
                Self.schedules[key] = waiting
                return (201, ["scheduled": row, "waiting": waiting])
            }
            if action == "unschedule" {
                guard let id = request["id"] as? String, let i = waiting.firstIndex(where: { $0["id"] as? String == id }) else {
                    return (404, ["error": "Message isn't waiting."])
                }
                waiting.remove(at: i)
                Self.schedules[key] = waiting
            }
            return (200, ["waiting": waiting])
        }
        respond(result.0, result.1)
    }

    override func stopLoading() {
        sampleTimers.forEach { $0.invalidate() }
        heartbeat?.invalidate()
        heartbeat = nil
    }

    private func fail() { client?.urlProtocol(self, didFailWithError: URLError(.badURL)) }

    func respond(_ status: Int, _ object: Any) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return fail() }
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// The live reply: replays its numbered events, then keeps the stream open with heartbeats.
    private func stream(after last: Int?) {
        guard DemoMode.live, !DemoMode.finished, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "text/event-stream",
                                                            "X-Hermes-Replay-Epoch": "demo"]) else {
            return respond(404, ["error": "turn not found"])
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let events = DemoFixtures.events()
        for event in events where (event["seq"] as? Int ?? 0) > (last ?? -1) {
            send(event)
        }
        #if DEBUG
        liveSeq = events.count
        if UserDefaults.standard.bool(forKey: "HMDemoThinkingStream") {
            // `-HMDemoThinkingEvery 0.15` streams at a real model's pace, in words rather than whole lines.
            let every = UserDefaults.standard.double(forKey: "HMDemoThinkingEvery")
            let stream = Timer(timeInterval: every > 0 ? every : 4, repeats: true) { [weak self] _ in
                guard let self else { return }
                let sequence = self.liveSeq
                let delta = every > 0 ? (sequence % 9 == 0 ? "\n" : " ") + "thinking about step " + String(sequence)
                                      : "\nStreaming update " + String(sequence)
                self.send(["event": "reasoning.delta", "seq": sequence, "delta": delta])
                self.liveSeq += 1
            }
            RunLoop.current.add(stream, forMode: .common)
            sampleTimers.append(stream)
        }
        if UserDefaults.standard.bool(forKey: "HMDemoReplyStream") { replyStream() }
        if let cues = UserDefaults.standard.string(forKey: "HMDemoCueDir"), !cues.isEmpty { cueStream(cues) }
        let approvalDelay = UserDefaults.standard.double(forKey: "HMDemoApprovalAfter")
        if approvalDelay > 0 {
            let delayed = Timer(timeInterval: approvalDelay, repeats: false) { [weak self] _ in
                self?.send(DemoFixtures.approvalEvent(sequence: events.count))
            }
            RunLoop.current.add(delayed, forMode: .common)
            sampleTimers.append(delayed)
        }
        if let dir = UserDefaults.standard.string(forKey: "HMDemoDir"),
           UserDefaults.standard.bool(forKey: "HMDemoHistoryReplay") {
            let replay = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
                guard FileManager.default.fileExists(atPath: dir + "/checkpoint") else { return }
                timer.invalidate()
                var seq = events.count
                for index in 1...160 {
                    self?.send(["event": "tool.started", "seq": seq, "tool_name": "terminal", "preview": "Step " + String(index)])
                    seq += 1
                    self?.send(["event": "tool.completed", "seq": seq, "tool_name": "terminal"])
                    seq += 1
                }
                self?.send(["event": "stream.checkpoint", "seq": seq, "turn_id": DemoMode.runID,
                            "session_id": DemoMode.chatID, "approvals": []])
            }
            RunLoop.current.add(replay, forMode: .common)
            sampleTimers.append(replay)
        }
        #endif
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.client?.urlProtocol(self, didLoad: Data(": keepalive\n\n".utf8))
        }
        RunLoop.current.add(timer, forMode: .common)
        heartbeat = timer
        if let seconds = DemoMode.finishAfter {
            let finish = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
                guard let self, !DemoMode.finished else { return }
                DemoMode.finished = true
                self.send(["event": "run.completed", "seq": events.count, "turn_id": DemoMode.runID,
                           "session_id": DemoMode.chatID, "output": DemoFixtures.finalReply,
                           "runtime": ["model": "claude-opus-5-5", "provider": "anthropic"]])
                self.heartbeat?.invalidate()
                self.client?.urlProtocolDidFinishLoading(self)
            }
            RunLoop.current.add(finish, forMode: .common)
        }
    }

    #if DEBUG
    /// Shared by every live event this stream sends: the app drops a stream whose sequence skips.
    private var liveSeq = 0

    /// `-HMDemoReplyStream YES` (with Live): the reply itself streams into the transcript, Markdown with a code block and
    /// a table, every `-HMDemoReplyEvery` s (default 0.15), with a tool step every 40 pieces that starts a new bubble.
    /// `-HMDemoReplyWait <file>` holds it until that file exists, so a test can park the list first.
    private func replyStream() {
        let words = DemoFixtures.streamedReply.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let every = UserDefaults.standard.double(forKey: "HMDemoReplyEvery")
        let wait = UserDefaults.standard.string(forKey: "HMDemoReplyWait")
        var piece = 0
        let timer = Timer(timeInterval: every > 0 ? every : 0.15, repeats: true) { [weak self] _ in
            guard let self else { return }
            if let wait, !wait.isEmpty, !FileManager.default.fileExists(atPath: wait) { return }
            if piece > 0, piece % 40 == 0 {
                self.send(["event": "tool.started", "seq": self.liveSeq, "tool_name": "terminal", "preview": "step \(piece / 40)"])
                self.liveSeq += 1
                self.send(["event": "tool.completed", "seq": self.liveSeq, "tool_name": "terminal"])
                self.liveSeq += 1
            }
            let start = (piece * 3) % words.count
            let text = words[start..<min(words.count, start + 3)].joined(separator: " ")
            self.send(["event": "message.delta", "seq": self.liveSeq, "delta": (piece == 0 ? "" : " ") + text])
            self.liveSeq += 1
            piece += 1
        }
        RunLoop.current.add(timer, forMode: .common)
        sampleTimers.append(timer)
    }

    /// The next cue file to send. Shared by every stream, so a reconnect never sends a cue twice.
    nonisolated(unsafe) private static var nextCue = 1

    /// `-HMDemoCueDir <dir>` (with Live): each file `<n>.json` there (n = 1, 2, ...) holds a JSON array of events. They
    /// go out on this stream, in order, once the file appears. HMUIRowStateTests change the set of rows with it.
    private func cueStream(_ dir: String) {
        let poll = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let file = (dir as NSString).appendingPathComponent("\(Self.nextCue).json")
            guard let data = FileManager.default.contents(atPath: file),
                  let events = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
            Self.nextCue += 1
            for event in events {
                self.send(event.merging(["seq": self.liveSeq]) { _, seq in seq })
                self.liveSeq += 1
            }
        }
        RunLoop.current.add(poll, forMode: .common)
        sampleTimers.append(poll)
    }
    #endif

    /// A sample reply: started, a short think, the answer typed out in pieces, then done.
    static func sentRowsFor(_ session: String) -> [[String: Any]] { stateLock.withLock { sentRows[session] ?? [] } }

    private func sampleStream(_ id: String, _ turn: (session: String, reply: String)) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "text/event-stream",
                                                            "X-Hermes-Replay-Epoch": "sample"]) else { return fail() }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HMDemoSwitch"),
           Self.stateLock.withLock({ Self.switchFixturePhase != "applied" }) {
            Self.stateLock.withLock { Self.switchFixturePhase = "ask" }
            send(["event": "runtime.confirmation", "seq": 0, "turn_id": id])
            let poll = Timer(timeInterval: 0.2, repeats: true) { [weak self] timer in
                if Self.stateLock.withLock({ Self.switchFixturePhase == "applied" }) {
                    timer.invalidate()
                    self?.finishSampleStream(id, turn)
                }
            }
            RunLoop.current.add(poll, forMode: .common)
            sampleTimers.append(poll)
            return
        }
        #endif
        finishSampleStream(id, turn)
    }

    private static func delaysVoiceText(_ id: String) -> Bool {
        #if DEBUG
        // Keep the text turn active while the stop-speaking fixture plays; a real stop must prevent its ending.
        id == "turn_a" && UserDefaults.standard.string(forKey: "HMDemoVoiceScenario") == "stop-speaking"
        #else
        false
        #endif
    }

    /// A sample turn's events before `run.completed`. A voice turn's (`lane` set) also carry what a v1.4 bridge may
    /// add and the app must ignore (docs/voice/CONTRACT.md, v1.4): `lane` and a field it doesn't know on `run.started`,
    /// and an event name it doesn't know. Tests/VoiceTurnEventsTests.swift reads such a turn through the real chat.
    static func sampleEvents(id: String, reply: String, lane: String? = nil) -> [[String: Any]] {
        var started: [String: Any] = ["event": "run.started", "turn_id": id]
        if let lane {
            started["lane"] = lane
            started["future_field_clients_must_ignore"] = ["x": 1]
        }
        var events: [[String: Any]] = [started]
        if lane != nil { events.append(["event": "future_event_clients_must_ignore", "turn_id": id, "x": 1]) }
        let words = reply.split(separator: " ", omittingEmptySubsequences: false)
        stride(from: 0, to: words.count, by: 4).forEach { start in
            let piece = words[start..<min(start + 4, words.count)].joined(separator: " ")
            events.append(["event": "message.delta", "delta": (start == 0 ? "" : " ") + piece])
        }
        return events
    }

    private func finishSampleStream(_ id: String, _ turn: (session: String, reply: String)) {
        let delayedVoice = Self.delaysVoiceText(id)
        let textDelay = delayedVoice ? 4.0 : 0
        let lane = Self.stateLock.withLock { Self.voiceLanes.removeValue(forKey: id) }
        let events = Self.sampleEvents(id: id, reply: turn.reply, lane: lane)
        for (n, event) in events.enumerated() {
            let e = event.merging(["seq": n]) { _, seq in seq }
            let timer = Timer(timeInterval: 0.6 + Double(n) * 0.08 + (n == 0 ? 0 : textDelay), repeats: false) { [weak self] _ in
                if !delayedVoice || Self.stateLock.withLock({ Self.sampleTurns[id] != nil }) { self?.send(e) }
            }
            RunLoop.current.add(timer, forMode: .common); sampleTimers.append(timer)
        }
        let end = Timer(timeInterval: 0.8 + Double(events.count) * 0.08 + textDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            if delayedVoice, Self.stateLock.withLock({ Self.sampleTurns[id] == nil }) {
                self.client?.urlProtocolDidFinishLoading(self)
                return
            }
            Self.stateLock.withLock {
                var rows = Self.sentRows[turn.session, default: []]
                rows.append(["id": 9000 + rows.count, "role": "assistant", "content": turn.reply,
                             "timestamp": Date().timeIntervalSince1970])
                Self.sentRows[turn.session] = rows
                Self.sampleTurns[id] = nil
            }
            self.send(["event": "run.completed", "seq": events.count, "turn_id": id, "session_id": turn.session,
                       "output": turn.reply, "runtime": ["model": "sample", "provider": "Prometheus"]])
            self.client?.urlProtocolDidFinishLoading(self)
        }
        RunLoop.current.add(end, forMode: .common); sampleTimers.append(end)
    }

    private func send(_ event: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: event), let line = String(data: data, encoding: .utf8) {
            client?.urlProtocol(self, didLoad: Data("data: \(line)\n\n".utf8))
        }
    }
}

/// Fixture payloads in the bridge's wire shapes. Times are relative to now, so the screenshots read fresh.
enum DemoFixtures {
    static func addons(kind: String, query: String) -> [String: Any] {
        func item(_ id: String, _ name: String, _ desc: String, _ source: String, _ trust: String, installed: Bool = false,
                  update: Bool = false, enabled: Bool? = nil, setup: Bool = false) -> [String: Any] {
            ["id": id, "name": name, "description": desc, "source": source, "trust": trust, "repo": "hermes-agent/" + id,
             "tags": [], "installed": installed, "enabled": enabled as Any, "update_available": update, "needs_setup": setup,
             "version": "1.2.0"]
        }
        let all: [[String: Any]]
        switch kind {
        case "plugins":
            all = [item("voice-notes", "Voice notes", "Transcribe and summarise voice memos", "curated", "curated", installed: true, enabled: true),
                   item("browser-pilot", "Browser pilot", "Drive a real browser for research and forms", "curated", "curated"),
                   item("calendar", "Calendar", "Read and plan around your calendar", "curated", "curated", installed: true, update: true, enabled: true)]
        case "mcp":
            all = [item("linear", "Linear", "Issues, projects and cycles", "curated", "curated", installed: true, enabled: true, setup: true),
                   item("github", "GitHub", "Repos, PRs and issues", "curated", "curated"),
                   item("notion", "Notion", "Pages and databases", "curated", "curated")]
        default:
            all = [item("pdf-wizard", "PDF wizard", "Fill, split and OCR PDFs", "official", "builtin", installed: true),
                   item("arxiv-digest", "arXiv digest", "Daily papers in your fields, summarised", "official", "trusted"),
                   item("3d-print-check", "3D print check", "Pre-flight checks for Bambu plates", "github", "community"),
                   item("design-critic", "Design critic", "Harsh, useful UI critique", "clawhub", "community", installed: true, update: true)]
        }
        let items = query.isEmpty ? all : all.filter { (($0["name"] as? String) ?? "").localizedCaseInsensitiveContains(query) }
        return ["kind": kind, "items": items, "featured": ["arxiv-digest"], "timed_out": [], "note": NSNull()]
    }

    private static var now: Double { Date().timeIntervalSince1970 }
    private static func iso(_ offset: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset))
    }

    static let health: [String: Any] = [
        "ok": true, "phase": "running", "gateway_state": "running", "version": "0.11.2",
        "image_attachments": true, "file_attachments": true, "max_file_bytes": 31_457_280,
    ]

    static let bots: [[String: Any]] = [
        ["id": "default", "name": "Atlas", "blurb": "Front door. Quick answers, Mac control and building things.",
         "model": "claude-opus-5-5", "provider": "anthropic", "reachable": true, "front": true,
         "skills": ["thermocline", "hermes-mobile", "swarm-orchestration", "imessage", "github", "macos-native-app"]],
        ["id": "research", "name": "Research", "blurb": "Peer-reviewed evidence, multilingual search and the STEM briefing.",
         "model": "gpt-6.2-sol", "provider": "openai-codex", "reachable": true, "front": false,
         "skills": ["global-literature-search", "arxiv", "grounded-citations"]],
        ["id": "career", "name": "Mentor", "blurb": "Job search, FSE2 readiness, resumes and interview prep.",
         "model": "claude-sonnet-5-5", "provider": "anthropic", "reachable": true, "front": false,
         "skills": ["job-outreach-drafting", "docx"]],
        ["id": "3d-printing", "name": "3D Printing", "blurb": "Turns requests and photos into print-checked STLs.",
         "model": "deepseek-v4-flash", "provider": "deepseek", "reachable": true, "front": false, "skills": ["stone"]],
        ["id": "captains-log", "name": "Captain's Log", "blurb": "The journal. Entries, check-ins and weekly threads.",
         "model": "claude-haiku-5", "provider": "anthropic", "reachable": true, "front": false],
        ["id": "mentat", "name": "Mentat", "blurb": "The 2am scout: catalysts, AI tools and medtech.",
         "model": "gpt-6.2-sol", "provider": "openai-codex", "reachable": true, "front": false],
        ["id": "sandbox", "name": "Sandbox", "blurb": "Scratch profile for experiments.",
         "model": "deepseek-v4-pro", "provider": "deepseek", "reachable": false, "front": false],
    ]

    private static func session(_ id: String, _ profile: String, title: String, preview: String, ago: TimeInterval,
                                model: String, source: String = "gui", via: String? = "mobile_bridge",
                                pinned: Bool = false, pins: Int = 0, count: Int = 12) -> [String: Any] {
        var row: [String: Any] = ["id": id, "profile": profile, "source": source, "model": model, "title": title,
                                  "preview": preview, "started_at": now - ago - 1800, "last_active": now - ago,
                                  "message_count": count, "pinned": pinned, "archived": false, "pin_count": pins]
        if let via { row["created_via"] = via }
        return row
    }

    static func sessions(profile: String?, exclude: String?, source: String?) -> [[String: Any]] {
        let rows: [[String: Any]] = [
            session(DemoMode.chatID, "default", title: "Thermocline polish for Prometheus",
                    preview: "All 412 Python tests pass. The Swift suites are next.", ago: 4 * 60,
                    model: "claude-opus-5-5", pinned: true, pins: 2, count: 11),
            session("demo-grip", "research", title: "Grip strength in 3D-printed finger prostheses",
                    preview: "Six peer-reviewed studies; two report pinch force above 10 N.", ago: 38 * 60,
                    model: "gpt-6.2-sol", source: "telegram", via: nil),
            session("demo-fse2", "career", title: "FSE2 readiness: Q4 plan",
                    preview: "Three gaps left: Ion depth, SP install hours and the FSM shadow week.", ago: 2.2 * 3600,
                    model: "claude-sonnet-5-5"),
            session("demo-stand", "3d-printing", title: "Phone stand v3, 15° tilt",
                    preview: "Sliced at 0.2 mm: 2 h 14 m, 31 g of PETG. STL attached.", ago: 5.4 * 3600,
                    model: "deepseek-v4-flash", source: "bluebubbles", via: nil),
            session("demo-log", "captains-log", title: "Evening log",
                    preview: "Logged. Three entries today, one thread carried to tomorrow.", ago: 26 * 3600,
                    model: "claude-haiku-5", source: "bluebubbles", via: nil),
            session("demo-echo", "default", title: "BlueBubbles echo guard after update",
                    preview: "Reapplied both patches and restarted the gateway with --detach.", ago: 30 * 3600,
                    model: "claude-opus-5-5", source: "cli", via: nil),
            session("demo-scout", "mentat", title: "Medtech catalysts this week",
                    preview: "Two FDA decisions and one CMS rule worth reading before Friday.", ago: 3.2 * 86400,
                    model: "gpt-6.2-sol"),
            session("demo-brief", "research", title: "STEM briefing format",
                    preview: "Shorter abstracts, one figure each, sources at the end.", ago: 5.5 * 86400,
                    model: "gpt-6.2-sol", source: "desktop", via: nil),
            session("demo-review", "default", title: "Weekly review",
                    preview: "Four commitments closed, two moved, one dropped.", ago: 12 * 86400,
                    model: "claude-opus-5-5"),
        ]
        let skip = Set((exclude ?? "").split(separator: ",").map(String.init))
        return rows.filter { row in
            (profile == nil || row["profile"] as? String == profile) && !skip.contains(row["source"] as? String ?? "")
                && (source != "telegram" || row["source"] as? String == "telegram")
                && (source != "desktop" || ["gui", "desktop", "local"].contains(row["source"] as? String ?? ""))
        }
    }

    private static let reply = """
    ## Why the paper reads green

    The lead bloom sits at **13%** over `#E4E0D7`, so deep wing blue pulls the warm paper toward gray-green. \
    Dark mode is fine: the same bloom reads as depth on ink.

    - Light blooms drop to 5%
    - A faint chestnut bloom keeps the stone warm
    - Glass keeps a paper tint, so it never turns white

    ```swift title=DesignSystem.swift
    let lead = Thermocline.lead.opacity(dark ? 0.13 : 0.05)
    let warm = Thermocline.secondary.opacity(dark ? 0 : 0.05)
    ```

    > [!NOTE]
    > Contrast holds: text on surface-1 is 14.9:1 in light and 13.3:1 in dark.
    """

    static func transcript(session: String) -> [[String: Any]] {
        let sent = DemoURLProtocol.sentRowsFor(session)
        return baseTranscript(session: session) + sent
    }

    /// What a message sent in sample mode gets back: honest about being a sample, and points at the real thing.
    static func sampleReply(to text: String) -> String {
        let quoted = text.count > 80 ? String(text.prefix(80)) + "…" : text
        return "This is sample mode, so this reply is written by Prometheus itself, not an AI. "
            + (quoted.isEmpty ? "" : "With Hermes connected, your agent would now work on \"\(quoted)\": ")
            + "reading files, running tools on your Mac and streaming its progress here, with approvals for anything risky. "
            + "To connect your own Hermes, open Settings and tap Leave Sample Mode, then sign in with your Mac's address."
    }

    private static func baseTranscript(session: String) -> [[String: Any]] {
        let t0 = now - 46 * 60
        if session.hasPrefix("demo-new-") { return [] }
        guard session == DemoMode.chatID else {
            let row = sessions(profile: nil, exclude: nil, source: nil).first { $0["id"] as? String == session }
            return [
                ["id": 1, "role": "user", "content": row?["title"] as? String ?? "Hello", "timestamp": now - 3600],
                ["id": 2, "role": "assistant", "content": row?["preview"] as? String ?? "Hi.", "timestamp": now - 3540],
            ]
        }
        func call(_ id: String, _ name: String, _ preview: String) -> [String: Any] {
            ["id": id, "function": ["name": name, "arguments": "{}"], "preview": preview]
        }
        var rows: [[String: Any]] = [
            ["id": 101, "role": "user", "content": "The light canvas reads green-gray on the phone. Can you find out why?",
             "timestamp": t0],
            ["id": 102, "role": "assistant", "content": "", "timestamp": t0 + 20, "tool_calls": [
                call("c1", "read_file", "App/Sources/Views/DesignSystem.swift"),
                call("c2", "search_files", "RadialGradient"),
                call("c3", "terminal", "python3 tokens_check.py")]],
            ["id": 103, "role": "tool", "tool_name": "read_file", "preview": "340 lines", "ok": true, "timestamp": t0 + 24],
            ["id": 104, "role": "tool", "tool_name": "search_files", "preview": "2 matches", "ok": true, "timestamp": t0 + 31],
            ["id": 105, "role": "tool", "tool_name": "terminal", "preview": "52 pairs checked · 0 failures", "ok": true,
             "timestamp": t0 + 98],
            ["id": 106, "role": "assistant", "content": reply, "timestamp": t0 + 110],
            ["id": 107, "role": "user", "content": "Good. Pin that, then run the Python suite.", "timestamp": now - 14 * 60],
            ["id": 108, "role": "assistant", "content": "", "timestamp": now - 14 * 60 + 8, "tool_calls": [
                call("c4", "terminal", "python -m unittest discover -s Tests")]],
            ["id": 109, "role": "tool", "tool_name": "terminal", "preview": "Ran 412 tests in 38.2s · OK", "ok": true,
             "timestamp": now - 13 * 60],
            ["id": 110, "role": "assistant",
             "content": "All **412** Python tests pass under both interpreters. The Swift suites take about four minutes.\n\n"
                + "| Suite | Result | Notes |\n| --- | --- | --- |\n"
                + "| Python | 412 passed | Both interpreters, the bridge's and Hermes' own |\n"
                + "| Swift | 24 suites | About four minutes on a throwaway simulator, run before every TestFlight build |\n\n"
                + "Both green, so the light canvas fix is ready to ship.",
             "timestamp": now - 12 * 60 - 30],
        ]
        #if DEBUG
        // `-HMDemoShort 1` (with Live): only the running turn's message, shorter than the screen, the way a fresh
        // chat looks while its first reply works.
        if DemoMode.live, UserDefaults.standard.bool(forKey: "HMDemoShort") {
            return [["id": 111, "role": "user", "timestamp": now - 3 * 60, "content":
                "https://x.com/mithril_mex/status/2126933381762138568\n\nNew 3D printing research: figure out how this "
                + "guy is doing all this multicolor printing. Scroll through his posts; we must learn from him and the "
                + "niche 3D printing community."]]
        }
        // `-HMDemoRowState YES`: a turn with a tool list and a photo just above the live turn, for HMUIRowStateTests.
        // The photo comes from the probe image route, so it loads about a second after its row draws.
        if UserDefaults.standard.bool(forKey: "HMDemoRowState") {
            rows.append(["id": 120, "role": "user", "content": "Show me the transcript now.", "timestamp": now - 10 * 60])
            rows.append(["id": 121, "role": "assistant", "content": "", "timestamp": now - 9 * 60, "tool_calls": [
                call("c5", "read_file", "App/Sources/Views/TranscriptList.swift"),
                call("c6", "search_files", "prepareForReuse"),
                call("c7", "terminal", "bash Tests/UI/run-ui.sh")]])
            rows.append(["id": 122, "role": "assistant", "content": "The transcript on the simulator:", "timestamp": now - 8 * 60,
                         "media": [["name": "transcript.jpg", "digest": "probe-7-1200-900", "kind": "image"]]])
        }
        // `-HMDemoMedia YES`: replies that hand over a damaged video, a short audio clip and a damaged audio copy, for
        // HMUIMediaTests. All are files DemoMedia writes on the phone.
        if UserDefaults.standard.bool(forKey: "HMDemoMedia") {
            rows.append(["id": 129, "role": "assistant", "content": "The screen recording came back damaged too.",
                         "timestamp": now - 8 * 60,
                         "media": [["name": DemoMedia.brokenVideoName, "digest": DemoMedia.brokenVideoDigest, "kind": "video"]]])
            rows.append(["id": 130, "role": "user", "content": "Read me the release note.", "timestamp": now - 7 * 60])
            rows.append(["id": 131, "role": "assistant", "content": "Here it is as audio.", "timestamp": now - 6 * 60,
                         "media": [["name": DemoMedia.audioName, "digest": DemoMedia.audioDigest, "kind": "audio"]]])
            rows.append(["id": 132, "role": "assistant", "content": "This copy came back damaged.", "timestamp": now - 5 * 60,
                         "media": [["name": DemoMedia.brokenName, "digest": DemoMedia.brokenDigest, "kind": "audio"]]])
        }
        #endif
        if DemoMode.live {
            rows.append(["id": 111, "role": "user", "content": "Run the Swift suites, then push if they pass.",
                         "timestamp": now - 3 * 60])
            if DemoMode.finished {
                rows.append(["id": 112, "role": "assistant", "content": finalReply, "timestamp": now - 5])
            }
        }
        return rows
    }

    /// What the live reply says when `-HMDemoFinishAfter` ends it.
    static let finalReply = "All 19 Swift suites pass on the iPhone 18 Pro simulator. Pushed four commits to feat/thermocline."

    #if DEBUG
    /// The scroll gate's streamed reply (`-HMDemoReplyStream`): prose, a list, code and a table, so the growing row
    /// changes height by a line, a block and a whole table at a time.
    static let streamedReply = """
    The suite run is done. Here is what changed and why it matters for the queue.
    - The receipt now settles on the newest row only.
    - A restart keeps the pending send.
    ```swift
    let pending = queue.items.filter { $0.state == .pending }
    for item in pending { try await bridge.resend(item) }
    ```
    | Suite | Result | Time |
    | --- | --- | --- |
    | Queue | passed | 4.1 s |
    | Bridge | passed | 9.8 s |
    That keeps every send in order, even after the phone sleeps through a reply. \
    The next step is the widget, which reads the same store.
    """
    #endif

    static var pins: [[String: Any]] {
        [
            ["message_id": 106, "role": "assistant", "pinned_at": now - 13 * 60, "message_at": now - 44 * 60,
             "text": "Why the paper reads green: the lead bloom sits at 13% over the warm paper, so light blooms drop to 5%."],
            ["message_id": 101, "role": "user", "pinned_at": now - 40 * 60, "message_at": now - 46 * 60,
             "text": "The light canvas reads green-gray on the phone. Can you find out why?"],
        ]
    }

    static func events() -> [[String: Any]] {
        var list: [[String: Any]] = [
            ["event": "run.started", "seq": 0, "turn_id": DemoMode.runID],
            ["event": "tool.started", "seq": 1, "tool_name": "terminal", "preview": "Tests/run-swift.sh"],
        ]
        if UserDefaults.standard.bool(forKey: "HMDemoKaomoji") {
            list.append(["event": "reasoning.delta", "seq": list.count, "delta": "(◔_◔) Comparing the colors on Light and Dark."])
            list.append(["event": "status", "seq": list.count, "text": "(｡◕‿◕｡) Checking colors…"])
        }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "HMDemoThinkingStream") {
            let text = (1...80).map { "Reading line " + String($0) }.joined(separator: "\n")
            list.append(["event": "reasoning.delta", "seq": list.count, "delta": text])
        }
        #endif
        if DemoMode.approval {
            list.append(approvalEvent(sequence: list.count))
        }
        return list
    }

    static func approvalEvent(sequence: Int) -> [String: Any] {
        ["event": "approval.request", "seq": sequence, "request_id": "apr_demo_push",
         "command": "git push origin feat/thermocline",
         "description": "Push four commits to the open pull request branch.", "choices": ["once", "session", "deny"]]
    }

    static let catalog: [String: Any] = [
        "model": "claude-opus-5-5", "provider": "anthropic",
        "providers": [
            ["slug": "anthropic", "name": "Anthropic", "authenticated": true, "is_current": true,
             "models": ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5"],
             "capabilities": ["claude-opus-5-5": ["reasoning": true], "claude-sonnet-5-5": ["reasoning": true]]],
            ["slug": "openai-codex", "name": "OpenAI Codex", "authenticated": true,
             "models": ["gpt-6.2-sol", "gpt-6.2-astra"]],
            ["slug": "deepseek", "name": "DeepSeek", "authenticated": true, "models": ["deepseek-v4-pro", "deepseek-v4-flash"]],
        ],
    ]

    static var runtime: [String: Any] {
        var runtime: [String: Any] = [
            "model": "claude-opus-5-5", "provider": "anthropic", "reasoning_tokens": 18_200, "fallback_active": false,
            "policy": ["model": "claude-opus-5-5", "provider": "anthropic", "effort": "high"],
            "models_used": [["model": "claude-opus-5-5", "provider": "anthropic", "calls": 14, "reasoning_tokens": 18_200],
                            ["model": "deepseek-v4-flash", "provider": "deepseek", "calls": 2]],
            "cost": ["usd": 0, "included": true, "included_api_usd": 1.84, "unknown": false],
        ]
        if UserDefaults.standard.bool(forKey: "HMDemoFallback") {
            runtime["last_answer"] = ["model": "grok-4.7", "provider": "xai", "at": now - 240]
        }
        return runtime
    }

    static let commands: [String: Any] = [
        "commands": [
            ["name": "learn", "description": "Learn a reusable skill from what you describe, a URL, or this chat",
             "hint": "<what to learn from>", "category": "Tools & Skills"],
            ["name": "status", "description": "Session and gateway status", "hint": "", "category": "Status"],
            ["name": "usage", "description": "Token use for this chat", "hint": "", "category": "Status"],
            ["name": "compress", "description": "Summarize earlier turns to free context", "hint": "", "category": "Session"],
            ["name": "goal", "description": "Set or show the goal for this chat", "hint": "<goal>", "category": "Session"],
            ["name": "title", "description": "Rename this chat", "hint": "<title>", "category": "Session"],
        ],
        "skills": ["thermocline", "hermes-mobile", "github", "swarm-orchestration"],
        "skill_details": [
            ["name": "thermocline", "category": "design", "description": "Apply Abduel's visual signature."],
            ["name": "hermes-mobile", "category": "software-development", "description": "Test and ship Prometheus."],
            ["name": "github", "category": "software-development", "description": "PRs, issues and reviews with gh."],
            ["name": "swarm-orchestration", "category": "", "description": "Plan, delegate and check real work."],
        ],
    ]

    static func status() -> [String: Any] {
        let jobs: [[String: Any]] = [
            ["name": "STEM briefing", "profile": "research", "schedule": "every day 6:30 AM", "next_run_at": iso(15 * 3600),
             "last_status": "failed", "failure_streak": 2, "last_error": "HTTP 429 from the arXiv export API",
             "paused": false],
            ["name": "Relay drain", "profile": "default", "schedule": "every 2 min", "next_run_at": iso(70),
             "last_status": "ok", "paused": false],
            ["name": "Captain's Log check-in", "profile": "captains-log", "schedule": "every day 9:00 PM",
             "next_run_at": iso(3 * 3600), "last_status": "ok", "paused": false],
            ["name": "Mentat 2am scout", "profile": "mentat", "schedule": "every day 2:00 AM", "next_run_at": iso(10 * 3600),
             "last_status": "ok", "paused": false],
            ["name": "Palace nightly sync", "profile": "default", "schedule": "every day 3:00 AM",
             "next_run_at": iso(11 * 3600), "last_status": "ok", "paused": false],
            ["name": "Weekly review", "profile": "default", "schedule": "Sundays 6:00 PM", "next_run_at": iso(3 * 86400),
             "last_status": "ok", "paused": false],
            ["name": "Price watch: filament", "profile": "3d-printing", "schedule": "every 6 hours", "last_status": "ok",
             "paused": true, "paused_reason": "Paused from the phone on Nov 20"],
        ]
        let recent: [[String: Any]] = [
            ["name": "Relay drain", "status": "ok", "profile": "default", "claimed_at": iso(-50)],
            ["name": "STEM briefing", "status": "failed", "profile": "research", "claimed_at": iso(-9 * 3600),
             "error": "HTTP 429 from the arXiv export API"],
            ["name": "Mentat 2am scout", "status": "ok", "profile": "mentat", "claimed_at": iso(-14 * 3600)],
            ["name": "Captain's Log check-in", "status": "ok", "profile": "captains-log", "claimed_at": iso(-21 * 3600)],
        ]
        let providers: [[String: Any]] = [
            ["provider": "anthropic", "is_default": true, "credentials": [["label": "oauth"]],
             "usage": ["plan": "Max", "checked_at": iso(-120),
                       "windows": [["label": "5-hour", "used_percent": 18, "resets_at": iso(2.5 * 3600)],
                                   ["label": "Weekly", "used_percent": 62, "resets_at": iso(4 * 86400)]]],
             "local_usage": ["calls": 4820, "sessions": 212, "input_tokens": 182_000_000, "output_tokens": 6_100_000,
                             "last_seen": now - 60]],
            ["provider": "openai-codex", "credentials": [["label": "oauth"]],
             "usage": ["plan": "Pro", "checked_at": iso(-120),
                       "windows": [["label": "Weekly", "used_percent": 84, "resets_at": iso(2 * 86400 + 3600)]]],
             "local_usage": ["calls": 1310, "sessions": 74, "input_tokens": 41_000_000, "output_tokens": 2_300_000,
                             "last_seen": now - 3 * 3600]],
            ["provider": "deepseek", "credentials": [["label": "key"], ["label": "key"]],
             "usage": ["key_count": 2, "keys_reporting": 2, "checked_at": iso(-120),
                       "spend": ["usage_monthly": ["usd": 3.42, "reporting": 2]],
                       "balance": ["remaining": 18.2, "currency": "USD"]],
             "local_usage": ["calls": 960, "sessions": 88, "input_tokens": 12_000_000, "output_tokens": 900_000,
                             "last_seen": now - 5 * 3600]],
            ["provider": "fireworks", "historical_only": true,
             "local_usage": ["calls": 44, "sessions": 6, "input_tokens": 310_000, "output_tokens": 22_000,
                             "last_seen": now - 40 * 86400]],
        ]
        return [
            "gateway": ["health": "healthy", "heartbeat_age_s": 3, "state": "running", "started_at": iso(-2 * 86400 - 3 * 3600),
                        "session_store": "ok", "version": "0.11.2", "sha": "5c7bee0", "estop": [Any](), "reasons": [Any](),
                        "platforms": [["name": "iMessage", "state": "connected"], ["name": "Telegram", "state": "connected"],
                                      ["name": "API server", "state": "connected"]]],
            "agents": (DemoMode.live
                ? [["kind": "phone", "title": "Thermocline polish for Prometheus", "profile": "default",
                    "source": "local", "source_label": "Phone", "model": "claude-opus-5-5", "provider": "anthropic",
                    "started_at": iso(-180), "session_id": DemoMode.chatID]] : [])
                + [["kind": "chat", "title": "STEM briefing format", "profile": "research",
                    "source": "desktop", "source_label": "Desktop", "model": "openai/gpt-6.2-sol", "provider": "openai-codex",
                    "started_at": iso(-120), "session_id": "demo-brief"],
                   ["kind": "cron", "title": "Relay drain", "profile": "default", "source": "cron", "source_label": "Cron",
                    "model": "deepseek-v4-flash", "provider": "deepseek", "started_at": iso(-20)],
                   ["kind": "subagent", "title": "Render light and dark contact sheets", "profile": "default",
                    "source": "subagent", "model": "deepseek-v4-flash", "provider": "deepseek", "started_at": iso(-95),
                    "parent_session_id": DemoMode.chatID, "parent_title": "Thermocline polish for Prometheus"]],
            "jobs": [
                "jobs": jobs, "recent": recent,
                "incidents": [["name": "STEM briefing", "state": "open", "profile": "research", "failure_type": "rate limit",
                               "error": "HTTP 429 from the arXiv export API"]],
                "tokens_24h": [["model": "claude-opus-5-5", "runs": 31, "prompt": 1_420_000, "completion": 96_000],
                               ["model": "gpt-6.2-sol", "runs": 6, "prompt": 380_000, "completion": 41_000],
                               ["model": "deepseek-v4-flash", "runs": 12, "prompt": 210_000, "completion": 18_000]],
            ],
            "bots": bots.map { b -> [String: Any] in
                ["id": b["id"] ?? "", "name": b["name"] ?? "", "served": true, "api_key": b["reachable"] ?? false,
                 "new": (b["id"] as? String) == "3d-printing"]
            },
            "changes": ["events": [
                ["type": "added", "kind": "bot", "name": "3d-printing", "profile": "3d-printing", "at": iso(-2 * 86400)],
                ["type": "renamed", "kind": "cron", "name": "Captain's Log check-in", "old_name": "Journal nudge",
                 "profile": "captains-log", "at": iso(-3 * 86400)],
            ]],
            "providers": ["default_provider": "anthropic", "fetched_at": iso(-120), "providers": providers,
                          "ledger": ["profiles_read": 7, "profiles_unavailable": 0]],
        ]
    }

    static let projects: [String: Any] = [
        "schema_version": 1, "configured": true,
        "roots": [["id": "repos", "label": "Repos", "kind": "repo"], ["id": "vault", "label": "Vault", "kind": "vault"]],
        "projects": [
            ["id": "prometheus", "title": "Prometheus", "summary": "Native iPhone remote for Hermes. Build 33 ships Thermocline.",
             "bot_ids": ["default"], "sources": [["provider": "github", "source": "afahmi1/hermes-mobile"]],
             "updated": ["at": Date().timeIntervalSince1970 - 2 * 3600, "chats": 2, "files": 1, "fields": ["rules", "context"]],
             "related_files": [["root": "repos", "path": "hermes-mobile/DESIGN.md"],
                               ["root": "repos", "path": "hermes-mobile/App/Sources/Views/DesignSystem.swift"]]],
            ["id": "thermocline", "title": "Thermocline",
             "summary": "The visual signature: bird-measured palette, glass and depth, light and dark as a pair.",
             "bot_ids": ["default"], "managed": true, "sources": [["provider": "github", "source": "afahmi1/thermocline"]],
             "related_files": [["root": "vault", "path": "topics/thermocline.md"]]],
            ["id": "bme-207", "title": "BME 207 grip study",
             "summary": "Design of experiments on 3D-printed prosthetic finger grip strength.",
             "bot_ids": ["research", "3d-printing"], "sources": [["provider": "vault", "source": "school/bme-207"]]],
            ["id": "fse2", "title": "FSE2 readiness", "summary": "Gaps, evidence and the path to Field Service Manager.",
             "bot_ids": ["career"]],
            ["id": "birds", "title": "Local birds", "summary": "Field notes and photos for the personal site.",
             "bot_ids": ["research"], "managed": true,
             "auto": ["origin": "spotted", "state": "spotted", "chats": 3, "days": 5, "created": 1_700_000_000]],
        ],
    ]

    static let workspaceIndex: [String: Any] = [
        "projects": ["prometheus", "thermocline", "birds"], "profiles": ["default", "research"], "mode": "owner",
        "workspaces": [["id": "prometheus", "assigned": ["default"], "eligible": ["default", "research"]],
                       ["id": "thermocline", "assigned": ["default"], "eligible": ["default"]],
                       ["id": "birds", "assigned": ["research"], "eligible": ["default", "research"]]],
    ]

    /// Stands in for the bridge's sha256 revision: any stable string works for the app.
    static func revision(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        return String(hash, radix: 16)
    }

    static func workspace(_ id: String) -> [String: Any] {
        let rules: String, instructions: String, files: [[String: Any]], chats: [[String: Any]], artifacts: [[String: Any]]
        switch id {
        case "birds":
            // A project Hermes made from three chats: what the project screen shows it filled in.
            rules = "- Never post exact nest locations.\n- Credit every photo to its photographer.\n- Only birds seen in Santa Clara County."
            instructions = "- Field notes live in the vault under topics/birds.\n- Draft one species page per bird in the site repo."
            files = [["id": "fb1", "name": "Context.md", "size": 2310, "sha": "b1", "editable": true],
                     ["id": "fb2", "name": "field-notes.md", "size": 1840, "sha": "b2", "editable": true],
                     ["id": "fb3", "name": "README.md", "size": 960, "sha": "b3", "editable": true]]
            chats = [["profile": "research", "session_id": "demo-birds-1", "title": "Bird ID from the Alviso marsh photos"],
                     ["profile": "research", "session_id": "demo-birds-2", "title": "Species pages for the personal site"],
                     ["profile": "default", "session_id": "demo-birds-3", "title": "Crop and caption the egret shots"]]
            artifacts = [["id": "art_b1d5b1d5b1d5b1d5b1d5b1d5b1d5b1d5", "name": "species-list.csv", "size": 742, "project_id": "birds",
                          "profile": "research", "session_id": "demo-birds-2", "mime": "text/csv"]]
        default:
            rules = "- Never edit ~/HermesMobile: the live bridge runs from it.\n- Run Tests/run-swift.sh before every upload."
            instructions = "Keep the native layout. Thermocline colors, type and motion only."
            files = [["id": "f0", "name": "Context.md", "size": 3120, "sha": "a0", "editable": true],
                     ["id": "f1", "name": "palette.md", "size": 2140, "sha": "a1", "editable": true]]
            chats = [["profile": "default", "session_id": DemoMode.chatID, "title": "Thermocline polish for Prometheus"]]
            artifacts = []
        }
        return [
            "instructions": instructions, "instructions_revision": revision(instructions),
            "rules": rules, "rules_revision": revision(rules),
            "files": files, "chats": chats, "artifacts": artifacts,
            "profiles": ["default", "research"], "mode": "owner", "editable": true,
            "assignment": ["editable": true, "revision": 1, "assigned": [id == "birds" ? "research" : "default"], "inactive": [Any](),
                           "eligible": ["default", "research"]],
        ]
    }

    static let manageBots: [String: Any] = [
        "personas": [["id": "persona-editor", "name": "Editor", "persona": "Tightens drafts to short, active sentences.",
                      "host": "default"]],
        "hosts": [["id": "default", "name": "Atlas"]],
        "manageable": ["3d-printing", "sandbox"],
    ]
}
