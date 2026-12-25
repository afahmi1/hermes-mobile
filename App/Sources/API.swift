import Foundation
import Security
import CryptoKit

struct MediaCapabilities: Decodable {
    let images: Bool
    let files: Bool
    let video: Bool
    let maxVideoBytes: Int
    let maxFileBytes: Int
    /// The bridge takes big files through resumable uploads, up to this size each.
    var maxUploadBytes: Int? = nil
    /// Hermes's cap on all media in one message (newer bridges). 128 MB is Hermes's default.
    var maxMessageBytes: Int = 128 * 1024 * 1024
    /// The Mac takes photos as their original files (HEIC, PNG, ...), not only JPEG.
    var originalImages = false
    /// The Mac hands any video file to the agent by path (newer bridges), so a picked video goes up as it is.
    var videoFiles = false
    /// Hermes's native image limit per message (newer bridges). Bigger batches go as several messages.
    var nativeImages: Int? = nil
    /// Optional, from bridges that state them: the inline image cap, and the largest request body it reads.
    var maxImageBytes: Int? = nil
    var maxBodyBytes: Int? = nil
    var maxChunkBytes: Int? = nil
    enum CodingKeys: String, CodingKey {
        case images, files, video
        case maxVideoBytes = "max_video_bytes"
        case maxFileBytes = "max_file_bytes"
        case maxUploadBytes = "max_upload_bytes"
        case maxMessageBytes = "max_message_bytes"
        case originalImages = "original_images"
        case videoFiles = "video_files"
        case nativeImages = "native_images"
        case maxImageBytes = "max_image_bytes"
        case maxBodyBytes = "max_body_bytes"
        case maxChunkBytes = "max_chunk_bytes"
    }

    /// What the phone sends inline and how big each upload chunk is, from what this bridge said it takes.
    /// The 8 MB defaults stand when the bridge says nothing; nothing ever goes over its stated caps.
    var uploadLimits: UploadFiles.Limits {
        var limits = UploadFiles.Limits()
        let floor = 256 * 1024
        limits.inline = max(floor, min(limits.inline, maxFileBytes, maxImageBytes ?? .max))
        // The bridge reads a request body up to its media cap in base64 plus 2 MB (hermes_mobile_bridge
        // _media_body_cap); a raw chunk under the media cap always fits. A stated body or chunk cap wins.
        let body = maxBodyBytes.map { $0 - 64 * 1024 } ?? maxFileBytes
        limits.chunk = max(floor, min(limits.chunk, body, maxChunkBytes ?? .max))
        if let maxUploadBytes { limits.copy = max(limits.copy, maxUploadBytes) }
        return limits
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        images = try c.decodeIfPresent(Bool.self, forKey: .images) ?? false
        // Bridges from before file attachments only advertised images/video.
        files = try c.decodeIfPresent(Bool.self, forKey: .files) ?? false
        video = try c.decodeIfPresent(Bool.self, forKey: .video) ?? false
        maxVideoBytes = try c.decodeIfPresent(Int.self, forKey: .maxVideoBytes) ?? 4 * 1024 * 1024
        maxFileBytes = try c.decodeIfPresent(Int.self, forKey: .maxFileBytes) ?? maxVideoBytes
        maxUploadBytes = try c.decodeIfPresent(Int.self, forKey: .maxUploadBytes)
        let message = try c.decodeIfPresent(Int.self, forKey: .maxMessageBytes) ?? 0
        if message > 0 { maxMessageBytes = message }
        originalImages = try c.decodeIfPresent(Bool.self, forKey: .originalImages) ?? false
        videoFiles = try c.decodeIfPresent(Bool.self, forKey: .videoFiles) ?? false
        nativeImages = try c.decodeIfPresent(Int.self, forKey: .nativeImages)
        maxImageBytes = (try? c.decodeIfPresent(Int.self, forKey: .maxImageBytes)).flatMap { $0 > 0 ? $0 : nil }
        maxBodyBytes = (try? c.decodeIfPresent(Int.self, forKey: .maxBodyBytes)).flatMap { $0 > 0 ? $0 : nil }
        maxChunkBytes = (try? c.decodeIfPresent(Int.self, forKey: .maxChunkBytes)).flatMap { $0 > 0 ? $0 : nil }
    }
}

/// Why a big file didn't make it to the Mac. Each says what happened and what to do, never a status code.
enum UploadProblem: LocalizedError, Equatable {
    /// The phone's copy is gone (cleaned up, or the app was reinstalled). Nothing can bring it back.
    case missingFile(String)
    /// The Mac kept refusing the bytes after a few fresh starts.
    case rejected(String)
    /// The Mac has no room for it.
    case macFull
    /// The Mac answered but is busy (502/503). Waiting and trying again fixes it.
    case macBusy

    var errorDescription: String? {
        switch self {
        case .missingFile(let name): "“\(name)” is no longer on this phone. Attach it again, then send."
        case .rejected(let name): "Your Mac couldn’t take “\(name)”. Try sending it again, or send a smaller file."
        case .macFull: "Your Mac is out of disk space. Free some space on the Mac, then send again."
        case .macBusy: "Your Mac is busy. Your message is saved and sends when it’s ready."
        }
    }

    /// Waiting fixes it; everything else needs the person.
    var isTransient: Bool { self == .macBusy }
}

enum APIError: LocalizedError {
    case notSignedIn
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notSignedIn: "Sign in to your Hermes server first."
        case .http(401, let message): message.isEmpty ? "Sign in to Hermes again." : message
        case .http(let code, let msg): msg.isEmpty ? "The server answered \(code)." : msg
        case .badResponse: "The server sent something unexpected."
        }
    }
}

/// Talks to the Hermes Mobile bridge on the Mac. Every chat and setting lives in Hermes's own
/// state.db there; this client keeps nothing but the server address and a sign-in token.
private final class BridgeTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var detached = false
    func detach() { lock.withLock { detached = true } }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        if lock.withLock({ detached }) { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // The bridge serves fixed API routes. Login bodies and bearer tokens must stay at this origin.
        completionHandler(nil)
    }
}

final class API: @unchecked Sendable {
    private static let lock = NSLock()
    static let accounts: SavedGateways = {
        #if DEBUG
        if DemoMode.isOn {
            return SavedGateways(defaults: UserDefaults(suiteName: "Hermes.DemoGateways")!,
                                 read: { _ in nil }, write: { _, _ in false }, remove: { _ in false })
        }
        #endif
        return SavedGateways(defaults: .standard, read: Keychain.read, write: Keychain.write, remove: Keychain.delete)
    }()
    private static var client: API = {
        if DemoMode.isOn { return API(DemoMode.login) }
        return API(accounts.restore())
    }()

    static var shared: API { lock.withLock { client } }
    private let login: GatewayLogin?
    let accountID: String?
    var baseURL: URL? { login?.server }
    var token: String? { login?.token }
    var isSignedIn: Bool { login != nil }
    private let transport = BridgeTransport()
    private init(_ login: GatewayLogin?) {
        self.login = login
        self.accountID = login.map(Self.accountID(for:))
        self.current = Self.makeSessions(transport)
    }

    deinit { sessions.forEach { $0.invalidateAndCancel() } }

    /// All outstanding work keeps its original destination. Closing the old sessions detaches local streams.
    static func activate(_ login: GatewayLogin?) {
        let old = lock.withLock {
            let previous = client
            client = API(login)
            return previous
        }
        old.transport.detach()
        for session in old.sessions {
            session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
        }
    }

    private let sessionLock = NSLock()
    private var current: (plain: URLSession, stream: URLSession)
    /// Those `leaveConnections()` turned away from, as long as something still runs on them.
    private let left = NSHashTable<URLSession>.weakObjects()
    private var session: URLSession { sessionLock.withLock { current.plain } }
    private var streamSession: URLSession { sessionLock.withLock { current.stream } }
    private var sessions: [URLSession] { sessionLock.withLock { [current.plain, current.stream] + left.allObjects } }

    private static func makeSessions(_ transport: BridgeTransport) -> (plain: URLSession, stream: URLSession) {
        (makeSession(stream: false, transport: transport), makeSession(stream: true, transport: transport))
    }

    /// The Mac gave no answer in time, and nobody said that the connection is gone: it slept, or the phone was out of reach.
    /// URLSession keeps an HTTP/2 connection like that and puts every later request into it, also after `flush()`, until TCP
    /// gives it up, which can take minutes after both are back. So the next requests go to new sessions, on new connections.
    /// What still runs on the old ones goes on there.
    func leaveConnections() {
        let fresh = Self.makeSessions(transport)
        let old = sessionLock.withLock { () -> [URLSession] in
            let old = [current.plain, current.stream]
            old.forEach(left.add)
            current = fresh
            return old
        }
        // Later, because a task made on an ended session is a crash, and a request may have taken its session just now.
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) { old.forEach { $0.finishTasksAndInvalidate() } }
    }

    private static func makeSession(stream: Bool, transport: BridgeTransport) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = stream ? 45 : 60
        if stream { configuration.timeoutIntervalForResource = 3600 }
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        // Sample mode (and `-HMDemo 1` in debug builds) answers every request from DemoServer.swift's fixtures.
        if DemoMode.isOn { configuration.protocolClasses = [DemoURLProtocol.self] }
        return URLSession(configuration: configuration, delegate: transport, delegateQueue: nil)
    }

    // MARK: plumbing

    private func request(_ path: String, method: String = "GET", body: Any? = nil, auth: Bool = true, server: URL? = nil) throws -> URLRequest {
        guard API.shared === self, let base = server ?? baseURL, path.hasPrefix("/"), !path.hasPrefix("//"),
              let url = URL(string: path, relativeTo: base) else { throw APIError.notSignedIn }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if auth {
            guard let token else { throw APIError.notSignedIn }
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Reads are small: fail fast and retry rather than staring at a spinner for a minute. A body can be
        // 30 MB of attachments on a cellular link, so writes get room.
        r.timeoutInterval = method == "GET" ? 20 : ((r.httpBody?.count ?? 0) > 512 * 1024 ? 600 : 60)
        return r
    }

    /// A read that died on a connection left over from before the app was suspended is retried once on a
    /// fresh one. The person never sees "cancelled" or a minute-long hang after coming back to the app.
    private func load(_ r: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: r)
        } catch let error as URLError where !Task.isCancelled && (r.httpMethod ?? "GET") == "GET"
                    && [.cancelled, .networkConnectionLost, .timedOut, .notConnectedToInternet].contains(error.code) {
            try await Task.sleep(for: .milliseconds(250))
            return try await session.data(for: r)
        }
    }

    /// Called when the app comes back to the foreground. iOS (and Tailscale's tunnel) drop sockets while the
    /// app is suspended, but URLSession keeps the dead ones pooled: the next request waits out its whole
    /// timeout before failing. Cancel stale reads and the live stream, and force new connections.
    func refreshConnections() async {
        for s in sessionLock.withLock({ left.allObjects }) {
            s.getAllTasks { tasks in tasks.filter { ($0.originalRequest?.httpMethod ?? "GET") == "GET" }.forEach { $0.cancel() } }
        }
        for s in [session, streamSession] {
            for task in await s.allTasks where (task.originalRequest?.httpMethod ?? "GET") == "GET" { task.cancel() }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in s.flush { done.resume() } }
        }
    }

    private func send(_ r: URLRequest) async throws -> Data {
        let (data, resp) = try await load(r)
        guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode, Self.errorText(data)) }
        return data
    }

    static func errorText(_ data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        if let s = obj["error"] as? String { return s }
        if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return m }
        if let m = obj["message"] as? String { return m }
        return ""
    }

    private func get<T: Decodable>(_ path: String, as: T.Type) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await send(try request(path)))
    }

    /// For feature files outside this one (Addons.swift): the same signed GET / POST and error mapping.
    func getJSON<T: Decodable>(_ path: String, as type: T.Type) async throws -> T { try await get(path, as: type) }
    func postJSON<T: Decodable>(_ path: String, body: [String: Any], as type: T.Type) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await send(try request(path, method: "POST", body: body)))
    }
    static func escapePath(_ s: String) -> String { esc(s) }
    /// For feature files outside this one (Voice/VoiceAPI.swift): any method, a JSON object back.
    func callJSON(_ path: String, method: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        try await json(path, method: method, body: body)
    }
    /// For feature files outside this one: a signed GET on the long-lived stream session. The caller's delegate
    /// receives the response and the bytes as they arrive; the session's own delegate still refuses redirects.
    func streamTask(_ path: String, accept: String, delegate: URLSessionDataDelegate) throws -> URLSessionDataTask {
        var r = try request(path)
        r.timeoutInterval = 45
        r.setValue(accept, forHTTPHeaderField: "Accept")
        let task = streamSession.dataTask(with: r)
        task.delegate = delegate
        return task
    }

    private func json(_ path: String, method: String, body: Any?) async throws -> [String: Any] {
        let data = try await send(try request(path, method: method, body: body))
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func esc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? s
    }
    private func p(_ profile: String, _ tail: String) -> String { "/m/p/\(Self.esc(profile))\(tail)" }

    // MARK: sign-in

    func signIn(server: URL, username: String, password: String, device: String) async throws -> GatewayLogin {
        try await authenticate(server, path: "/m/login", body: ["username": username, "password": password, "device": device])
    }

    func pair(server: URL, code: String, device: String) async throws -> GatewayLogin {
        try await authenticate(server, path: "/m/pair", body: ["code": code, "device": device])
    }

    private func authenticate(_ server: URL, path: String, body: [String: String]) async throws -> GatewayLogin {
        let r = try request(path, method: "POST", body: body, auth: false, server: server)
        let data = try await send(r)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let t = obj["token"] as? String, !t.isEmpty else { throw APIError.badResponse }
        guard let origin = SavedGateways.origin(server) else { throw APIError.badResponse }
        return GatewayLogin(server: origin, token: t)
    }

    func capabilities() async throws -> BridgeCapabilities {
        try await get("/m/capabilities", as: BridgeCapabilities.self)
    }

    // MARK: draft backup (bridge `drafts_v1`)

    /// Only this gateway's own client may touch its drafts: a request for another address means the person
    /// switched gateways, and the copy waits until they are back.
    private func draftRequest(_ path: String, method: String, body: Any? = nil, server: URL, install: String) throws -> URLRequest {
        guard let base = baseURL, ComposerDisk.key(for: base) == ComposerDisk.key(for: server) else { throw APIError.notSignedIn }
        var r = try request(path, method: method, body: body)
        r.setValue(install, forHTTPHeaderField: "X-HM-Install")
        r.timeoutInterval = 20
        return r
    }

    private static func draftQuery(_ scope: String) -> String {
        "scope=" + (scope.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? scope)
    }

    func putDraft(_ draft: DraftMirror.Draft, scope: String, server: URL, install: String) async throws {
        var body: [String: Any] = ["scope": scope, "text": draft.text, "edited": draft.edited]
        body["pastes"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.pastes))
        body["attachments"] = draft.attachments.map { a -> [String: Any] in
            var ref: [String: Any] = ["filename": a.filename, "mime": a.mime]
            if let f = a.localFile { ref["localFile"] = f }
            if let h = a.sha256 { ref["sha256"] = h }
            if let n = a.size { ref["size"] = n }
            return ref
        }
        _ = try await send(try draftRequest("/m/drafts", method: "PUT", body: body, server: server, install: install))
    }

    /// The bridge's copy of a draft, or nil when it has none.
    func getDraft(scope: String, server: URL, install: String) async throws -> DraftMirror.Draft? {
        do {
            let data = try await send(try draftRequest("/m/drafts?" + Self.draftQuery(scope), method: "GET", server: server, install: install))
            struct Wire: Decodable {
                struct Ref: Decodable { let filename: String?; let mime: String?; let localFile: String?; let sha256: String?; let size: Int? }
                let text: String?; let pastes: [PastedText]?; let attachments: [Ref]?; let edited: Double?
            }
            struct Response: Decodable { let draft: Wire }
            let wire = try JSONDecoder().decode(Response.self, from: data).draft
            let files = (wire.attachments ?? []).compactMap { r -> SendAttachment? in
                guard let name = r.localFile else { return nil }
                return SendAttachment(mime: r.mime ?? "application/octet-stream", filename: r.filename ?? name, base64: "",
                                      localFile: name, sha256: r.sha256, size: r.size)
            }
            return DraftMirror.Draft(text: wire.text ?? "", pastes: wire.pastes ?? [], attachments: files, edited: wire.edited ?? 0)
        } catch APIError.http(404, _) {
            return nil
        }
    }

    func deleteDraft(scope: String, before: Double, server: URL, install: String) async throws {
        let path = "/m/drafts?" + Self.draftQuery(scope) + "&before=" + String(format: "%.3f", before)
        _ = try await send(try draftRequest(path, method: "DELETE", server: server, install: install))
    }

    /// `target` is "hermes" (the gateway) or "bridge" (this phone's connection on the Mac). For Hermes, `now`
    /// interrupts running replies; otherwise it restarts once nothing is running.
    func restart(_ target: String, now: Bool = false) async throws -> RestartResult {
        let r = try request("/m/restart", method: "POST", body: ["target": target, "now": now])
        return try JSONDecoder().decode(RestartResult.self, from: try await send(r))
    }

    func devices() async throws -> [DeviceGrant] {
        struct Response: Decodable { let devices: [DeviceGrant] }
        return try await get("/m/devices", as: Response.self).devices
    }

    func pairingCode() async throws -> DevicePairCode {
        let result = try await send(request("/m/devices/pair-code", method: "POST"))
        return try JSONDecoder().decode(DevicePairCode.self, from: result)
    }

    func revokeDevice(_ id: String) async throws {
        _ = try await send(request("/m/devices/\(Self.esc(id))", method: "DELETE"))
    }

    /// Revoke the grant a saved, non-active gateway issued to this phone. Best effort: the host may be
    /// asleep, and the caller removes the local credential either way.
    func revokeSavedDevice(_ login: GatewayLogin) async throws {
        var r = try request("/m/devices/current", method: "DELETE", auth: false, server: login.server)
        r.setValue("Bearer " + login.token, forHTTPHeaderField: "Authorization")
        r.timeoutInterval = 6
        _ = try await send(r)
    }

    static func accountID(for login: GatewayLogin) -> String {
        SHA256.hash(data: Data((login.server.absoluteString + "|" + login.token).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: push

    /// Registers this install's APNs token and bundle ID, then returns whether this Mac can send pushes.
    func registerPush(token: String, environment: String, topic: String?, account: String, relay: [String: String]? = nil) async throws -> Bool {
        var body: [String: Any] = ["token": token, "environment": environment, "account": account,
                                   "client_filters": true]
        if let topic { body["topic"] = topic }
        if let relay { body["relay"] = relay }
        let result = try await json("/m/push/token", method: "POST", body: body)
        return result["enabled"] as? Bool ?? false
    }

    /// A Live Activity's APNs token (bridge `live_activity_v1`), so the Mac can update it while the app is suspended.
    func registerActivityPush(token: String, activity: String, environment: String, topic: String?, profile: String,
                              session: String?) async throws {
        var body: [String: Any] = ["token": token, "activity": activity, "environment": environment, "profile": profile]
        if let topic { body["topic"] = topic }
        if let session { body["session"] = session }
        _ = try await json("/m/push/activity", method: "POST", body: body)
    }

    /// Tell the bridge the app left or is on screen (and which chat it shows), so it knows when to push. The app
    /// repeats an "on screen" report while it stays there: the bridge forgets one after `ttl` seconds. Returns the
    /// badge (unread chats) when the bridge reports it.
    func pushPresence(away: Bool, following: Bool, visible: (profile: String, session: String)?,
                      after: Int) async throws -> PushPresenceReply {
        var body: [String: Any] = ["away": away, "following": following, "local_after": after]
        if let visible, !away { body["visible"] = ["profile": visible.profile, "session": visible.session] }
        var request = try request("/m/push/presence", method: "POST", body: body)
        request.timeoutInterval = 5  // a stalled heartbeat must not hold up a report that the app left
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(PushPresenceReply.self, from: await send(request))
    }

    /// A chat was opened: it stops counting toward the badge on every device. Returns the new badge.
    func pushRead(profile: String, session: String) async throws -> Int? {
        try await json("/m/push/read", method: "POST", body: ["profile": profile, "session": session])["badge"] as? Int
    }

    /// Which notifications this device gets (bridge_push.CATEGORIES), each on unless turned off.
    func pushPrefs() async throws -> PushPrefs {
        try await get("/m/push/prefs", as: PushPrefs.self)
    }

    func setPushPrefs(_ prefs: PushPrefs) async throws -> PushPrefs {
        let data = try await send(try request("/m/push/prefs", method: "POST", body: prefs.body))
        return try JSONDecoder().decode(PushPrefs.self, from: data)
    }

    // MARK: reads

    func mediaCapabilities(profile: String) async throws -> MediaCapabilities {
        let caps = try await get("/m/chat/\(Self.esc(profile))/media-capabilities", as: MediaCapabilities.self)
        UploadFiles.limits = caps.uploadLimits
        return caps
    }

    func health() async throws -> HealthInfo {
        var probe = try request("/m/health")
        probe.timeoutInterval = 5
        return try JSONDecoder().decode(HealthInfo.self, from: try await send(probe))
    }

    /// Everything the Mac's status dashboard shows (bots, cron jobs, running agents, providers, what's new).
    func status(refreshProviders: Bool = false) async throws -> JV {
        var r = try request("/m/status" + (refreshProviders ? "?refresh=providers" : ""))
        r.timeoutInterval = 100  // a provider refresh asks each provider for its usage
        let data = try await send(r)
        return JV(try JSONSerialization.jsonObject(with: data))
    }
    func bots() async throws -> [Bot] {
        struct R: Decodable { let bots: [Bot] }
        return try await get("/m/bots", as: R.self).bots
    }
    /// Read-only project list (bridge schema V1). Old bridges answer 404; that and other failures
    /// become a ProjectsFailure with fixed wording, never the server's text.
    /// The chats Hermes files under one of its own Projects, newest first.
    func hermesProjectChats(_ id: String) async throws -> HermesProjectChats {
        var r = try request("/m/projects/\(Self.esc(id))/chats")
        r.cachePolicy = .reloadIgnoringLocalCacheData
        return try JSONDecoder().decode(HermesProjectChats.self, from: try await send(r))
    }

    func projects() async throws -> ProjectsSnapshot {
        do {
            var catalogRequest = try request("/m/projects")
            catalogRequest.timeoutInterval = 15
            catalogRequest.cachePolicy = .reloadIgnoringLocalCacheData
            return try ProjectsSnapshot.decode(try await send(catalogRequest))
        } catch let error as ProjectsFailure {
            throw error
        } catch APIError.notSignedIn {
            throw ProjectsFailure.signedOut
        } catch APIError.http(let code, _) {
            throw ProjectsFailure.fromHTTP(code)
        } catch APIError.badResponse {
            throw ProjectsFailure.malformed
        } catch {
            throw ProjectsFailure.classify(error)
        }
    }
    // MARK: workspaces (signed-in, app only)

    private func workspaceCall<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() }
        catch let e as WorkspacesFailure { throw e }
        catch APIError.notSignedIn { throw WorkspacesFailure.signedOut }
        catch APIError.http(let code, _) { throw WorkspacesFailure.fromHTTP(code) }
        catch APIError.badResponse { throw WorkspacesFailure.malformed }
        catch is CancellationError { throw CancellationError() }
        catch let e as URLError where e.code == .cancelled { throw e }
        catch { throw WorkspacesFailure.network }
    }

    /// Like `send`, but keeps the bridge's machine `code` so 409/403 become distinct, fixed-text failures.
    private func wsSend(_ r: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: r)
        guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
            throw WorkspacesFailure.fromResponse(status: http.statusCode, code: code)
        }
        return data
    }

    private func workspaceGET(_ path: String) async throws -> Data {
        var r = try request(path)
        r.timeoutInterval = 15
        r.cachePolicy = .reloadIgnoringLocalCacheData
        return try await wsSend(r)
    }

    private func workspaceWrite(_ path: String, method: String, body: [String: Any]?) async throws -> Data {
        var r = try request(path, method: method, body: body)
        r.timeoutInterval = 20
        return try await wsSend(r)
    }

    private func workspaceJSON(_ path: String, method: String, body: [String: Any]?) async throws -> [String: Any] {
        let data = try await workspaceWrite(path, method: method, body: body)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func workspaceIndex() async throws -> WorkspaceIndex {
        try await workspaceCall { try WorkspaceIndex.decode(try await workspaceGET("/m/workspaces")) }
    }

    func workspaceDetail(project: String) async throws -> WorkspaceDetail {
        try await workspaceCall { try WorkspaceDetail.decode(try await workspaceGET("/m/workspaces/\(Self.esc(project))")) }
    }

    /// Returns the new revision (nil from a build-4 bridge). `revision` makes a concurrent edit a 409.
    func saveWorkspaceInstructions(project: String, text: String, revision: String?) async throws -> String? {
        try WorkspaceValidation.checkInstructions(text)
        return try await workspaceCall {
            var b: [String: Any] = ["instructions": text]
            if let revision { b["revision"] = revision }
            let o = try await workspaceJSON("/m/workspaces/\(Self.esc(project))/instructions", method: "PUT", body: b)
            guard o["ok"] as? Bool == true else { throw APIError.badResponse }
            return o["revision"] as? String
        }
    }

    /// Build 59: a project's rules (hard do's and don'ts), same contract as instructions. Returns the new revision.
    func saveWorkspaceRules(project: String, text: String, revision: String?) async throws -> String? {
        try WorkspaceValidation.checkRules(text)
        return try await workspaceCall {
            var b: [String: Any] = ["rules": text]
            if let revision { b["revision"] = revision }
            let o = try await workspaceJSON("/m/workspaces/\(Self.esc(project))/rules", method: "PUT", body: b)
            guard o["ok"] as? Bool == true else { throw APIError.badResponse }
            return o["revision"] as? String
        }
    }

    /// Build 59: take a chat out of a project. The Mac remembers it, so Hermes never links it there again.
    func unlinkWorkspaceChat(project: String, profile: String, session: String) async throws {
        try await workspaceCall {
            let o = try await workspaceJSON("/m/workspaces/\(Self.esc(project))/chats", method: "DELETE",
                                            body: ["profile": profile, "session_id": session])
            guard o["ok"] as? Bool == true else { throw APIError.badResponse }
        }
    }

    func saveWorkspaceAssignment(project: String, profiles: [String], revision: Int) async throws -> WorkspaceAssignment {
        try await workspaceCall {
            let data = try await workspaceWrite("/m/workspaces/\(Self.esc(project))/assignment", method: "PUT",
                                                body: ["profiles": profiles, "revision": revision])
            return try WorkspaceAssignment.decodeEnvelope(data)
        }
    }

    func workspaceFileContent(project: String, id: String) async throws -> WorkspaceFileContent {
        try await workspaceCall {
            let data = try await workspaceGET("/m/workspaces/\(Self.esc(project))/files/\(Self.esc(id))")
            guard data.count <= 64 * 1024, let c = try? JSONDecoder().decode(WorkspaceFileContent.self, from: data) else {
                throw APIError.badResponse
            }
            return c
        }
    }

    func saveWorkspaceFile(project: String, id: String, content: String, sha: String) async throws -> WorkspaceFileMeta {
        try await workspaceCall {
            let data = try await workspaceWrite("/m/workspaces/\(Self.esc(project))/files/\(Self.esc(id))", method: "PUT",
                                                body: ["content": content, "sha": sha])
            guard let m = try? JSONDecoder().decode(WorkspaceFileMeta.self, from: data) else { throw APIError.badResponse }
            return m
        }
    }

    func addWorkspaceFile(project: String, name: String, data: Data) async throws -> WorkspaceFile {
        try await workspaceCall {
            let body = try await workspaceWrite("/m/workspaces/\(Self.esc(project))/files", method: "POST",
                                                body: WorkspaceValidation.fileBody(name: name, data: data))
            guard let f = try? JSONDecoder().decode(WorkspaceFile.self, from: body) else { throw APIError.badResponse }
            return f
        }
    }

    func deleteWorkspaceFile(project: String, id: String) async throws {
        try await workspaceCall {
            let o = try await workspaceJSON("/m/workspaces/\(Self.esc(project))/files/\(Self.esc(id))", method: "DELETE", body: nil)
            guard o["ok"] as? Bool == true else { throw APIError.badResponse }
        }
    }

    func createWorkspaceChat(project: String, profile: String, title: String?) async throws -> WorkspaceChat {
        try await workspaceCall {
            var b: [String: Any] = ["profile": profile]
            if let title { b["title"] = title }
            let body = try await workspaceWrite("/m/workspaces/\(Self.esc(project))/chats", method: "POST", body: b)
            guard let c = try? JSONDecoder().decode(WorkspaceChat.self, from: body) else { throw APIError.badResponse }
            return c
        }
    }

    /// One chat's artifacts, or (`session == nil`) one bot's library within ONE project. The bridge refuses a
    /// library request with no project, so a bot's files never mix across projects.
    func workspaceArtifacts(profile: String, session: String? = nil, project: String? = nil) async throws -> [WorkspaceArtifact] {
        try await workspaceCall {
            var path = "/m/workspace-artifacts/\(Self.esc(profile))" + (session.map { "/\(Self.esc($0))" } ?? "")
            if session == nil, let project { path += "?project=\(Self.esc(project))" }
            return try WorkspaceArtifact.decodeList(try await workspaceGET(path))
        }
    }

    /// Downloads one artifact, never more than 8 MiB, with the server's Content-Disposition name.
    func workspaceFile(id: String, fallbackName: String) async throws -> WorkspaceDownload {
        guard WorkspaceArtifact.isValidID(id) else { throw WorkspacesFailure.malformed }
        return try await workspaceCall {
            var r = try request("/m/workspace-file/\(id)")
            r.setValue("*/*", forHTTPHeaderField: "Accept")
            r.timeoutInterval = 60
            r.cachePolicy = .reloadIgnoringLocalCacheData
            let (bytes, resp) = try await session.bytes(for: r)
            guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
            guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode, "") }
            let cap = WorkspaceLimits.artifactDownloadBytes
            if resp.expectedContentLength > Int64(cap) { throw WorkspacesFailure.tooLarge }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > cap { throw WorkspacesFailure.tooLarge }
            }
            return WorkspaceDownload(
                data: data,
                filename: ArtifactPreview.filename(disposition: http.value(forHTTPHeaderField: "Content-Disposition"), fallback: fallbackName),
                mime: http.value(forHTTPHeaderField: "Content-Type"))
        }
    }

    func sessions(cursor: String?, profile: String? = nil, exclude: [String] = [], source: String? = nil) async throws -> SessionPage {
        let limit = cursor == nil ? 16 : 40
        var q = ["limit=\(limit)", "view=compact"]
        if let cursor { q.append("cursor=\(cursor)") }
        if let profile { q.append("profile=\(Self.esc(profile))") }
        if !exclude.isEmpty { q.append("exclude=\(exclude.joined(separator: ","))") }
        if source == "archived" {
            do { return try await get("/m/archived?" + q.joined(separator: "&"), as: SessionPage.self) }
            catch APIError.http(404, _) {
                let rows = try await search("", archived: true, profile: profile, scope: "all")
                return SessionPage(errors: nil, reset: nil, data: rows, next: nil)
            }
        }
        let path = source == "telegram" ? "/m/telegram?" : source == "desktop" ? "/m/desktop?" : "/m/sessions?"
        return try await get(path + q.joined(separator: "&"), as: SessionPage.self)
    }
    /// Archive or pin many sessions in one request. The bridge fans the gateway's
    /// per-session PATCH out in parallel and returns the rows it could not change.
    /// Archiving a chat with pinned messages is refused by the bridge unless `confirmPins` says the person
    /// saw how many pins it holds. Refused chats come back in `heldForPins`; the pins are never deleted.
    func updateSessions(profile: String, ids: [String], fields: [String: Bool], confirmPins: Bool = false) async throws -> SessionFlagResult {
        var body: [String: Any] = ["profile": profile, "ids": ids, "fields": fields]
        if confirmPins { body["confirm_pins"] = true }
        let r = try request("/m/sessions/flags", method: "POST", body: body)
        let (data, resp) = try await session.data(for: r)
        guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
        let d = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let held = (d["pins"] as? [String: Any] ?? [:]).compactMapValues { ($0 as? NSNumber)?.intValue }
        if http.statusCode == 409, !held.isEmpty {
            return SessionFlagResult(updated: [], errors: d["errors"] as? [String: String] ?? [:], heldForPins: held)
        }
        guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode, Self.errorText(data)) }
        return SessionFlagResult(updated: d["updated"] as? [String] ?? [],
                                 errors: d["errors"] as? [String: String] ?? [:], heldForPins: held,
                                 unreachable: d["unreachable"] as? [String] ?? [])
    }

    // MARK: pinned messages

    private func pinPath(_ profile: String, _ session: String, _ message: Int? = nil) -> String {
        "/m/pins/\(Self.esc(profile))/\(Self.esc(session))" + (message.map { "/\($0)" } ?? "")
    }

    func pins(profile: String, session: String) async throws -> [MessagePin] {
        try await get(pinPath(profile, session), as: PinList.self).pins
    }

    /// Pins one stored message and returns the chat's full pin list.
    func pin(profile: String, session: String, message: Int) async throws -> [MessagePin] {
        let data = try await send(try request(pinPath(profile, session), method: "POST", body: ["message_id": message]))
        return try JSONDecoder().decode(PinList.self, from: data).pins
    }

    func unpin(profile: String, session: String, message: Int) async throws -> [MessagePin] {
        let data = try await send(try request(pinPath(profile, session, message), method: "DELETE"))
        return try JSONDecoder().decode(PinList.self, from: data).pins
    }

    func unpinAll(profile: String, session: String) async throws {
        _ = try await send(try request(pinPath(profile, session), method: "DELETE"))
    }

    func search(_ text: String, archived: Bool = false, profile: String? = nil, source: String? = nil, scope: String? = nil) async throws -> [SessionSummary] {
        let path = try Self.searchPath(text, archived: archived, profile: profile, source: source, scope: scope)
        return try await get(path, as: SearchPage.self).data
    }

    /// An explicit read on a paired destination. Chat writes still require the active client.
    func searchDestination(_ login: GatewayLogin, text: String) async throws -> [SessionSummary] {
        let path = try Self.searchPath(text, archived: false, profile: nil, source: nil, scope: "all")
        var r = try request(path, auth: false, server: login.server)
        r.setValue("Bearer " + login.token, forHTTPHeaderField: "Authorization")
        r.timeoutInterval = 8
        r.cachePolicy = .reloadIgnoringLocalCacheData
        return try JSONDecoder().decode(SearchPage.self, from: try await send(r)).data
    }

    private static func searchPath(_ text: String, archived: Bool, profile: String?, source: String?, scope: String?) throws -> String {
        var components = URLComponents()
        components.path = "/m/search"
        var query = [URLQueryItem(name: "q", value: text)]
        if let scope { query.append(URLQueryItem(name: "scope", value: scope)) }
        if archived { query.append(URLQueryItem(name: "archived", value: "1")) }
        if let profile { query.append(URLQueryItem(name: "profile", value: profile)) }
        if let source { query.append(URLQueryItem(name: "source", value: source)) }
        components.queryItems = query
        // Form-style query decoders interpret literal plus signs as spaces.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let path = components.string else { throw APIError.badResponse }
        return path
    }
    func messages(profile: String, session: String, limit: Int = 100, offset: Int = 0) async throws -> MessagesPage {
        let page = try await timeline(profile: profile, session: session, limit: limit, offset: offset)
        guard let rows = page.rows else { throw APIError.badResponse }
        return MessagesPage(data: rows, hasMore: page.hasMore, nextOffset: page.nextOffset)
    }

    func timeline(profile: String, session id: String, limit: Int = 100, offset: Int = 0,
                  validator: String? = nil) async throws -> (rows: [StoredMessage]?, validator: String?, hasMore: Bool?, nextOffset: Int?) {
        var r = try request(p(profile, "/api/sessions/\(Self.esc(id))/messages?limit=\(limit)&offset=\(offset)&order=latest"))
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("timeline-v1", forHTTPHeaderField: "X-Hermes-Transcript")
        r.setValue(validator, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await load(r)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 304, let validator { return (nil, validator, nil, nil) }
        guard http.statusCode == 200 else { throw APIError.http(http.statusCode, Self.errorText(data)) }
        let page = try JSONDecoder().decode(MessagesPage.self, from: data)
        return (page.data, http.value(forHTTPHeaderField: "ETag"), page.hasMore, page.nextOffset)
    }
    func catalog(profile: String, fetch: CatalogFetch = .cached) async throws -> ModelCatalog {
        try await get(fetch.path(escapedProfile: Self.esc(profile)), as: ModelCatalog.self)
    }
    struct SessionActivity: Decodable {
        struct Row: Decodable, Identifiable {
            let seq: Int
            let label: String
            var id: Int { seq }
        }
        let epoch: String
        let sequence: Int
        let rows: [Row]
        let gap: Bool
        let pending: Bool
    }

    func activity(profile: String, session: String, epoch: String?, after: Int) async throws -> SessionActivity {
        let path = "/m/chat/\(Self.esc(profile))/\(Self.esc(session))/activity?after=\(after)"
        return try await get(path + (epoch.map { "&epoch=" + Self.esc($0) } ?? ""), as: SessionActivity.self)
    }

    func served(profile: String, session: String) async throws -> ServedRuntime {
        try await get("/m/runtime/\(Self.esc(profile))/\(Self.esc(session))", as: ServedRuntime.self)
    }

    // MARK: writes

    /// Create a chat the way the desktop app does (canonical `session.create`, source `gui`),
    /// so it lands in the desktop's Recents and model/effort switches persist on it.
    func commandPalette(profile: String) async throws -> CommandPalette {
        try await get("/m/commands?profile=\(Self.esc(profile))", as: CommandPalette.self)
    }

    func slash(profile: String, session: String, command: String) async throws -> SlashResult {
        let obj = try await json("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/slash", method: "POST", body: ["command": command])
        return SlashResult(output: obj["output"] as? String, warning: obj["warning"] as? String,
                           type: obj["type"] as? String, message: obj["message"] as? String,
                           display: obj["display"] as? String, notice: obj["notice"] as? String)
    }

    /// A file Hermes named by path in a reply of this chat. The bridge re-checks the path against the chat.
    func chatFile(profile: String, session: String, path: String) async throws -> Data {
        var parts = URLComponents()
        parts.path = "/m/chat/\(Self.esc(profile))/\(Self.esc(session))/file"
        parts.queryItems = [URLQueryItem(name: "path", value: path)]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let rel = parts.string else { throw APIError.badResponse }
        return try await send(try request(rel))
    }

    struct BranchResult: Decodable {
        let sessionId: String
        let title: String?
        let copiedMessages: Int?
        /// The message was in a part Hermes had compressed: the branch starts from that part's summary.
        var compressed: Bool? = nil
        enum CodingKeys: String, CodingKey { case title, compressed; case sessionId = "session_id"; case copiedMessages = "copied_messages" }
    }

    /// Hermes's own branch: a new chat with this one's history through `message` (a stored messages.id).
    func branch(profile: String, session: String, message: Int, title: String? = nil) async throws -> BranchResult {
        var body: [String: Any] = ["message_id": message]
        if let title, !title.isEmpty { body["title"] = title }
        let data = try await send(try request("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/branch", method: "POST", body: body))
        return try JSONDecoder().decode(BranchResult.self, from: data)
    }

    /// Every message in a chat containing `query`, oldest first (the whole history, not just loaded pages).
    func searchChat(profile: String, session: String, query: String) async throws -> ChatSearchResult {
        var parts = URLComponents()
        parts.queryItems = [URLQueryItem(name: "q", value: query)]
        let qs = parts.percentEncodedQuery ?? ""
        return try await get("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/search?\(qs)", as: ChatSearchResult.self)
    }

    func chatMedia(profile: String, session: String, digest: String) async throws -> Data {
        try await send(try request("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/media/\(Self.esc(digest))"))
    }

    private final class Thumbnail {
        let data: Data
        let validator: String
        init(_ data: Data, validator: String) { self.data = data; self.validator = validator }
    }

    // One cache per signed-in client. A path can change in place, so reuse always requires a 304.
    private let thumbnails: NSCache<NSURL, Thumbnail> = {
        let cache = NSCache<NSURL, Thumbnail>()
        cache.countLimit = 32
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    func chatThumbnail(profile: String, session: String, digest: String) async throws -> Data {
        var r = try mediaRequest(profile: profile, session: session, digest: digest)
        guard let key = r.url as NSURL? else { throw APIError.badResponse }
        let cached = thumbnails.object(forKey: key)
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("tile-v1", forHTTPHeaderField: "X-Hermes-Preview")
        r.setValue(cached?.validator, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await load(r)
        try Task.checkCancellation()
        guard API.shared === self else { throw APIError.notSignedIn }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        if http.statusCode == 304, let cached { return cached.data }
        guard http.statusCode == 200 else { throw APIError.http(http.statusCode, Self.errorText(data)) }
        if let tag = http.value(forHTTPHeaderField: "ETag"), data.count <= 2 * 1024 * 1024 {
            thumbnails.setObject(Thumbnail(data, validator: tag), forKey: key, cost: data.count)
        } else {
            thumbnails.removeObject(forKey: key)
        }
        return data
    }

    /// Map large GIFs from a temporary file so the transcript need not buffer the whole response in RAM.
    func chatGIF(profile: String, session chat: String, digest: String) async throws -> Data {
        let request = try mediaRequest(profile: profile, session: chat, digest: digest)
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard http.statusCode == 200 else { throw APIError.http(http.statusCode, "") }
        return try Data(contentsOf: file, options: .alwaysMapped)
    }

    /// A request the player can stream: the bridge serves Range, so video scrubs without downloading whole.
    func mediaRequest(profile: String, session: String, digest: String) throws -> URLRequest {
        #if DEBUG
        // Sample mode's clips are files on the phone: AVPlayer reads HTTP itself and never sees DemoURLProtocol.
        if DemoMode.isOn, let file = DemoMedia.file(for: digest) { return URLRequest(url: file) }
        #endif
        return try request("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/media/\(Self.esc(digest))")
    }

    /// Create a skill file, or append a note to one this bot already has. Returns the names Hermes now lists.
    func saveSkill(profile: String, action: String, name: String, description: String = "", body: String = "", note: String = "") async throws -> [String] {
        var payload: [String: Any] = ["profile": profile, "action": action, "name": name]
        if !description.isEmpty { payload["description"] = description }
        if !body.isEmpty { payload["body"] = body }
        if !note.isEmpty { payload["note"] = note }
        let obj = try await json("/m/skills", method: "POST", body: payload)
        return obj["skills"] as? [String] ?? []
    }

    func createSession(profile: String, draftID: UUID, project: String? = nil) async throws -> String {
        var body: [String: Any] = ["request_id": draftID.uuidString]
        if let project { body["project"] = project }  // a Hermes project: the Mac starts the chat in its folder
        let obj = try await json("/m/chat/\(Self.esc(profile))/new", method: "POST", body: body)
        guard let id = obj["session_id"] as? String else { throw APIError.badResponse }
        return id
    }

    func updateSession(profile: String, session: String, fields: [String: Any]) async throws {
        _ = try await json(p(profile, "/api/sessions/\(Self.esc(session))"), method: "PATCH", body: fields)
    }

    // MARK: projects that make themselves (Build 54)

    /// Why "Make a project" could not finish. Fixed wording; the bridge's error text and codes stay on the Mac.
    enum AutoProjectFailure: Error, Equatable {
        case signedOut, unavailable, draftFailed, noChats, failed, malformed
        var message: String {
            switch self {
            case .signedOut: "Your session ended. Sign in to Hermes again."
            case .unavailable: "This Mac doesn't support auto-projects yet. Update the bridge, then try again."
            case .noChats: "Add a chat to this project before refreshing it."
            case .draftFailed: "Hermes couldn't draft this project right now. Try again in a minute."
            case .failed: "Making the project failed on your Mac. Try again."
            case .malformed: "The Mac sent something this app couldn't read."
            }
        }
        static func from(status: Int, code: String?) -> AutoProjectFailure {
            if status == 401 { return .signedOut }
            if code == "unavailable" || status == 503 { return .unavailable }
            if code == "no_chats" { return .noChats }
            if code == "draft_failed" { return .draftFailed }
            return .failed
        }
    }

    /// One background job for making a project. `state` is queued/reading/drafting/saving/done/failed.
    private struct AutoProjectJob: Decodable {
        let id: String
        let state: String
        let error: String?
        let code: String?
        let result: MadeProject?
    }

    private func autoProjectCall(_ path: String, method: String = "GET", body: Any? = nil) async throws -> Data {
        do {
            let (status, data) = try await manageRaw(path, method: method, body: body)
            guard (200..<300).contains(status) else {
                let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
                throw AutoProjectFailure.from(status: status, code: code)
            }
            return data
        } catch let f as AutoProjectFailure { throw f }
        catch is CancellationError { throw CancellationError() }
        catch APIError.notSignedIn { throw AutoProjectFailure.signedOut }
        catch { throw AutoProjectFailure.failed }
    }

    /// Start "make this chat a project" and wait for it, then return what Hermes made (or updated).
    func makeProject(profile: String, session: String) async throws -> MadeProject {
        let started = try await autoProjectCall("/m/autoprojects/from-chat", method: "POST",
                                                body: ["profile": profile, "session_id": session])
        guard let startObj = try? JSONSerialization.jsonObject(with: started) as? [String: Any],
              let jobID = startObj["id"] as? String, !jobID.isEmpty else { throw AutoProjectFailure.malformed }
        // The draft can take a little while (reading the chat, one Hermes call). Poll until it settles.
        for _ in 0..<60 {
            let data = try await autoProjectCall("/m/autoprojects/jobs/" + Self.esc(jobID))
            guard let job = try? JSONDecoder().decode(AutoProjectJob.self, from: data) else { throw AutoProjectFailure.malformed }
            switch job.state {
            case "done":
                guard let result = job.result else { throw AutoProjectFailure.malformed }
                return result
            case "failed":
                throw AutoProjectFailure.from(status: 200, code: job.code)
            default:
                try await Task.sleep(for: .seconds(1))
            }
        }
        throw AutoProjectFailure.failed
    }

    /// Keep a spotted project (clears its badge). Needs the owner's sign-in on this phone.
    func keepAutoProject(id: String) async throws {
        _ = try await autoProjectCall("/m/autoprojects/" + Self.esc(id), method: "POST", body: ["action": "keep"])
    }

    /// Dismiss a spotted project: the Mac archives it and remembers its topic so it is never re-suggested.
    func dismissAutoProject(id: String) async throws {
        _ = try await autoProjectCall("/m/autoprojects/" + Self.esc(id), method: "POST", body: ["action": "dismiss"])
    }

    private static func choiceBody(_ choice: RuntimeChoice, previous: RuntimeChoice? = nil) -> [String: Any] {
        var body: [String: Any] = [:]
        if let v = choice.provider { body["provider"] = v }
        if let v = choice.model { body["model"] = v }
        if let v = choice.effort { body["effort"] = v }
        // "Bot default" after a pick: hand the setting back to the bot (the desktop's /model reset).
        if let previous {
            if choice.model == nil, previous.model != nil { body["reset_model"] = true }
            if choice.effort == nil, previous.effort != nil { body["reset_effort"] = true }
        }
        return body
    }

    /// Persist the chat's model/provider/effort on the session in Hermes (`session.mutate`), exactly
    /// what the desktop's picker does, so every device sees it and the next turn runs on it.
    /// `previous` is what the chat had; fields cleared since then are reset to the bot's own setting.
    enum RuntimeLock: Equatable { case saved, automatic(String), unavailable, nextTurn, needsConfirmation(title: String, message: String, token: String?) }

    /// Save a model/effort pick on the chat. A guarded model (Hermes's cost or capability warning) comes back
    /// as needsConfirmation with Hermes's own text; send it again with `confirm` once the person agrees.
    func keepRuntime(profile: String, session: String, token: String) async throws {
        _ = try await json("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/runtime", method: "POST",
                           body: ["keep_current": true, "confirmation_token": token])
    }

    func lockRuntime(profile: String, session: String, choice: RuntimeChoice, previous: RuntimeChoice? = nil,
                     confirm: Bool = false, token: String? = nil) async throws -> RuntimeLock {
        var body = Self.choiceBody(choice, previous: previous)
        guard !body.isEmpty else { return .saved }
        let settings = UserDefaults.standard
        body["context_mode"] = settings.string(forKey: "contextSwitchMode") ?? "smart"
        body["context_limit"] = settings.object(forKey: "contextSwitchLimit") as? Double ?? 0.5
        if confirm { body["confirm"] = true; body["confirmation_token"] = token }
        let result = try await json("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/runtime", method: "POST", body: body)
        switch result["timing"] as? String {
        case "next_turn":
            if let applied = result["applied"] as? [String: Any], let model = applied["model"] as? [String: Any],
               model["status"] as? String == "next_send" { return .unavailable }
            return .nextTurn
        case "confirm":
            let guardInfo = result["confirm"] as? [String: Any] ?? [:]
            if let warning = try? JSONDecoder().decode(ServedRuntime.Warning.self,
                                                        from: JSONSerialization.data(withJSONObject: guardInfo)) {
                return .needsConfirmation(title: warning.title, message: warning.detail, token: warning.token)
            }
            return .needsConfirmation(title: guardInfo["title"] as? String ?? "Model selection warning",
                                      message: guardInfo["message"] as? String ?? "This model needs a confirmation.", token: guardInfo["token"] as? String)
        case "saved":
            if let applied = result["applied"] as? [String: Any], let model = applied["model"] as? [String: Any],
               let notice = model["notice"] as? String { return .automatic(notice) }
            return .saved
        default: throw APIError.badResponse
        }
    }

    // MARK: resumable uploads

    /// Attachments as the bridge takes them: small ones inline, big ones uploaded first and referred to by id.
    func wire(_ attachments: [SendAttachment], progress: (@Sendable (Double) -> Void)? = nil) async throws -> [[String: Any]] {
        let total = Double(max(1, attachments.filter(\.isUpload).reduce(0) { $0 + $1.byteCount }))
        var done = 0
        var out: [[String: Any]] = []
        for a in attachments {
            if a.isUpload {
                let base = done
                let id = try await upload(a) { sent in progress?(Double(base + sent) / total) }
                done += a.byteCount
                out.append(["mime": a.mime, "filename": a.filename, "upload_id": id])
            } else {
                out.append(["mime": a.mime, "filename": a.filename, "base64": a.base64])
            }
        }
        return out
    }

    /// Send one big file in chunks (8 MB, or less when the bridge takes smaller bodies) at the offset the bridge
    /// reports, resuming after any drop. The id is derived from the file itself, so a relaunch or retry picks up
    /// where the last attempt stopped. Gives up with a plain `UploadProblem` instead of retrying forever.
    func upload(_ a: SendAttachment, sent: (@Sendable (Int) -> Void)? = nil) async throws -> String {
        guard let url = a.fileURL, let sha = a.sha256, let size = a.size else { throw APIError.badResponse }
        guard FileManager.default.fileExists(atPath: url.path) else { throw UploadProblem.missingFile(a.filename) }
        let id = UploadFiles.uploadID(a)
        let announce: [String: Any] = ["upload_id": id, "filename": a.filename, "mime": a.mime, "size": size, "sha256": sha]
        var state: [String: Any] = [:]
        var busy = 0
        while true {
            do {
                state = try await json("/m/uploads", method: "POST", body: announce)
                break
            } catch APIError.http(404, _) {
                throw APIError.http(426, "Your Mac's bridge is too old for big files. Update it, or choose a file under 8 MB.")
            } catch APIError.http(let code, let message) {
                let problem = Self.uploadProblem(code, name: a.filename)
                guard problem == .macBusy, busy < 4 else { throw problem ?? APIError.http(code, message) }
                busy += 1
                try await Task.sleep(for: .seconds(min(30, 2 << busy)))
            }
        }
        var offset = (state["offset"] as? NSNumber)?.intValue ?? 0
        var complete = state["complete"] as? Bool ?? false
        // A real Mac: every chunk goes through the background session, so the upload keeps going when the app leaves
        // the screen or iOS ends it. The fixtures (sample mode) answer in-process, which a background session can't use.
        if !complete, !DemoMode.isOn, let local = a.localFile {
            sent?(offset)
            try await BackgroundUploads.shared.run(id: id, file: local, name: a.filename, size: size, offset: offset,
                                                   chunk: UploadFiles.limits.chunk,
                                                   template: try request("/m/uploads/\(id)", method: "PATCH"), progress: sent)
            sent?(size)
            return id
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw UploadProblem.missingFile(a.filename) }
        defer { try? handle.close() }
        let chunkSize = UploadFiles.limits.chunk
        var failures = 0
        var restarts = 0   // 409/422 in a row: the Mac keeps asking for a fresh start
        while !complete {
            try Task.checkCancellation()
            sent?(offset)
            try handle.seek(toOffset: UInt64(offset))
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { throw UploadProblem.missingFile(a.filename) }
            var r = try request("/m/uploads/\(id)", method: "PATCH")
            r.httpBody = chunk
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            r.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
            r.timeoutInterval = 300
            do {
                let (data, resp) = try await session.data(for: r)
                guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                if (200..<300).contains(http.statusCode) {
                    offset = (obj["offset"] as? NSNumber)?.intValue ?? offset + chunk.count
                    complete = obj["complete"] as? Bool ?? false
                    failures = 0
                    restarts = 0
                } else if [409, 422].contains(http.statusCode), let real = (obj["offset"] as? NSNumber)?.intValue {
                    // A lost acknowledgment or a damaged file: continue where the Mac actually is. A Mac that keeps
                    // saying so is not converging, so stop after a few instead of looping for ever.
                    restarts += 1
                    guard restarts <= 3 else { throw UploadProblem.rejected(a.filename) }
                    offset = real
                } else if let problem = Self.uploadProblem(http.statusCode, name: a.filename) {
                    throw problem
                } else {
                    throw APIError.http(http.statusCode, Self.errorText(data))
                }
            } catch let error where failures < 8 && !Task.isCancelled
                        && (error is URLError || (error as? UploadProblem)?.isTransient == true) {
                // Wi-Fi to cellular, a tunnel blip, the Mac waking or busy: wait a little, ask where it got to, continue.
                failures += 1
                try await Task.sleep(for: .seconds(min(30, 1 << failures)))
                if let now = try? await json("/m/uploads/\(id)", method: "GET", body: nil) {
                    offset = (now["offset"] as? NSNumber)?.intValue ?? offset
                    complete = now["complete"] as? Bool ?? false
                }
            }
        }
        sent?(size)
        return id
    }

    /// Upload answers the person can act on. 409 on announce means the id clashes with a different file.
    static func uploadProblem(_ code: Int, name: String) -> UploadProblem? {
        switch code {
        case 507: .macFull
        case 502, 503, 504: .macBusy
        case 409, 422: .rejected(name)
        default: nil
        }
    }

    /// Start a turn. The Mac holds it; it keeps running if the phone locks or loses signal.
    /// `voiceSession`: a voice turn (docs/voice/CONTRACT.md): the bridge speaks the reply on that voice session.
    /// `voiceTiming` adds the phone's clock facts to that `voice` object, for the bridge's latency rows, and the draft
    /// the send confirms (`draft`, contract v1.4), when there is one.
    /// Without a voice session the body is exactly what a text send has always been.
    func startRun(profile: String, session: String, text: String, choice: RuntimeChoice,
                  projectContext: String? = nil, submission: UUID? = nil, attachments: [SendAttachment] = [], recovering: Bool = false,
                  voiceSession: String? = nil, voiceTiming: VoiceSendTiming? = nil,
                  progress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        var body = Self.choiceBody(choice)
        body["text"] = text
        ProjectContext.apply(to: &body, projectID: projectContext)
        if let submission { body["submission_id"] = submission.uuidString }
        if let voiceSession {
            var voice: [String: Any] = ["session": voiceSession]
            for (key, value) in voiceTiming?.fields ?? [:] { voice[key] = value }
            if let draft = voiceTiming?.draftField { voice["draft"] = draft }
            body["voice"] = voice
        }
        let endpoint = "/m/chat/\(Self.esc(profile))/\(Self.esc(session))/"
        if recovering, let submission, !attachments.isEmpty {
            var probe = body
            probe["manifest"] = try attachments.map { item -> [String: String] in
                let hash: String
                if item.isUpload, let sha = item.sha256 { hash = sha } else {
                    guard let data = Data(base64Encoded: item.base64) else { throw APIError.badResponse }
                    hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                }
                return ["filename": item.filename, "mime": item.mime, "sha256": hash]
            }
            do {
                let receipt = try await json(endpoint + "send-receipt", method: "POST", body: probe)
                let expected = "turn_" + submission.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
                guard receipt["turn_id"] as? String == expected else { throw APIError.badResponse }
                return expected
            } catch APIError.http(404, _) {
                // A missing receipt or older bridge needs the original send with its original UUID.
            }
        }
        if !attachments.isEmpty {
            guard submission != nil else { throw APIError.badResponse }
            if attachments.contains(where: \.isClip) { body["video_analysis_consent"] = true }
            body["attachments"] = try await wire(attachments, progress: progress)
        }
        let action = submission == nil ? "send" : "send-once"
        let obj = try await json(endpoint + action, method: "POST", body: body)
        guard let id = obj["turn_id"] as? String else { throw APIError.badResponse }
        return id
    }

    /// Queue the next message or steer the running reply, optionally with the files staged in the composer.
    /// Returns how many attachments the bridge accepted: an older bridge ignores them and reports none.
    /// `spoken`: a steer said out loud in voice mode; the bridge passes it to Hermes as a voice aside.
    @discardableResult
    func followUp(run: String, mode: String, text: String, submission: UUID, choice: RuntimeChoice,
                  attachments: [SendAttachment] = [], spoken: Bool = false,
                  progress: (@Sendable (Double) -> Void)? = nil) async throws -> Int {
        var body = mode == "queue" ? Self.choiceBody(choice) : [:]
        // Older bridges ignore unknown JSON fields. A distinct route refuses an unsupported
        // override before it can submit the message with the wrong model.
        let action = body.isEmpty ? mode : "queue-with-runtime"
        body["text"] = text
        body["submission_id"] = submission.uuidString
        if spoken, mode == "steer" { body["spoken"] = true }
        if !attachments.isEmpty {
            body["attachments"] = try await wire(attachments, progress: progress)
        }
        let result = try await json("/m/turns/\(Self.esc(run))/\(action)", method: "POST", body: body)
        let expected = mode == "queue" ? "queued" : "steer_accepted"
        guard result["status"] as? String == expected else { throw APIError.badResponse }
        return (result["attachments"] as? NSNumber)?.intValue ?? 0
    }

    /// Same as `followUp`, plus the admission Hermes filed a queued message under (newer bridges).
    func followUpReceipt(run: String, mode: String, text: String, submission: UUID, choice: RuntimeChoice,
                         attachments: [SendAttachment] = [], spoken: Bool = false,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> (files: Int, admission: String?) {
        var body = mode == "queue" ? Self.choiceBody(choice) : [:]
        let action = body.isEmpty ? mode : "queue-with-runtime"
        body["text"] = text
        body["submission_id"] = submission.uuidString
        if spoken, mode == "steer" { body["spoken"] = true }
        if !attachments.isEmpty {
            body["attachments"] = try await wire(attachments, progress: progress)
        }
        let result = try await json("/m/turns/\(Self.esc(run))/\(action)", method: "POST", body: body)
        let expected = mode == "queue" ? "queued" : "steer_accepted"
        guard result["status"] as? String == expected else { throw APIError.badResponse }
        return ((result["attachments"] as? NSNumber)?.intValue ?? 0, result["admission_id"] as? String)
    }

    /// The chat's queue as Hermes holds it. Nil from a bridge that predates queue controls.
    func queueState(profile: String, session: String) async throws -> QueueState? {
        do {
            let obj = try await json("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/queue", method: "GET", body: nil)
            return QueueState(obj)
        } catch APIError.http(404, let message) where message.contains("not found") {
            return nil
        }
    }

    /// edit | cancel | steer | resolve one queued row. Returns the admission it now lives under.
    func queueAction(profile: String, session: String, admission: String, action: String, text: String? = nil,
                     submission: UUID? = nil) async throws -> (admission: String?, queue: QueueState?) {
        var body: [String: Any] = [:]
        if let text { body["text"] = text }
        if let submission { body["submission_id"] = submission.uuidString }
        let obj = try await json("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/queue/\(Self.esc(admission))/\(action)",
                                 method: "POST", body: body)
        return (obj["admission_id"] as? String, QueueState(obj["queue"]))
    }

    func stopRun(profile: String, run: String) async throws {
        _ = try await json("/m/turns/\(Self.esc(run))/stop", method: "POST", body: [:])
    }

    /// A title for this chat from what it's about now (Hermes's own generator on its cheap helper model).
    func suggestTitle(profile: String, session: String) async throws -> String {
        let obj = try await json("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/title-suggestion", method: "POST", body: [:])
        guard let title = obj["title"] as? String, !title.isEmpty else { throw APIError.badResponse }
        return title
    }

    /// Send later from the Mac. Returns this chat's waiting messages.
    struct ScheduledSend: Identifiable, Hashable {
        static let maxAhead: TimeInterval = 8 * 24 * 3600  // bridge_schedule.MAX_AHEAD
        let id: String
        let text: String
        let due: Date
        let reason: String?
        let error: String?
        var isRetry: Bool { reason != "scheduled" && reason != "reset" }
    }
    func schedule(profile: String, session: String, action: String, body: [String: Any] = [:]) async throws -> [ScheduledSend] {
        let obj = try await json("/m/chat/\(Self.esc(profile))/\(Self.esc(session))/\(action)", method: "POST", body: body)
        guard let waiting = obj["waiting"] as? [[String: Any]],
              action != "schedule" || (obj["scheduled"] as? [String: Any])?["id"] is String else { throw APIError.badResponse }
        return waiting.compactMap { r in
            guard let id = r["id"] as? String, let due = (r["due"] as? NSNumber)?.doubleValue else { return nil }
            return ScheduledSend(id: id, text: r["text"] as? String ?? "", due: Date(timeIntervalSince1970: due),
                                 reason: r["reason"] as? String, error: r["error"] as? String)
        }
    }

    /// Answer a question Hermes asked mid-reply (its clarify tool), the way the desktop does.
    func answerQuestion(run: String, requestId: String, answer: String, generation: Int?) async throws {
        var body: [String: Any] = ["request_id": requestId, "answer": answer]
        if let generation { body["execution_generation"] = generation }
        _ = try await json("/m/turns/\(Self.esc(run))/clarify", method: "POST", body: body)
    }

    func approve(profile: String, run: String, choice: String, requestId: String?, generation: Int?) async throws {
        var body: [String: Any] = ["choice": choice]
        if let requestId { body["request_id"] = requestId }
        if let generation { body["execution_generation"] = generation }
        _ = try await json("/m/turns/\(Self.esc(run))/approval", method: "POST", body: body)
    }

    /// Turns still running on the Mac (to re-attach after the app was killed).
    func liveTurns() async throws -> [LiveTurn] {
        struct R: Decodable { let turns: [LiveTurn] }
        return try await get("/m/turns", as: R.self).turns
    }

    /// Server-sent events for a run, resuming after `lastSeq` (the gateway replays its backlog).
    func events(profile: String, run: String, after lastSeq: Int?, epoch: String? = nil,
                routeRevision: UInt64) -> AsyncThrowingStream<RunEvent, Error> {
        // A slow UI catches up from its last applied ID instead of buffering unlimited tokens.
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(256)) { continuation in
            // Freeze the account's URL and bearer together before starting transport work.
            let r: URLRequest
            do {
                var request = try self.request("/m/turns/\(Self.esc(run))/events")
                request.timeoutInterval = 45
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue("checkpoint-v1", forHTTPHeaderField: "X-Hermes-Replay")
                if let epoch { request.setValue(epoch, forHTTPHeaderField: "X-Hermes-Replay-Epoch") }
                if let lastSeq { request.setValue(String(lastSeq), forHTTPHeaderField: "Last-Event-ID") }
                r = request
            } catch {
                continuation.finish(throwing: error)
                return
            }
            let task = Task {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { [self] in
                        do {
                            let (bytes, resp) = try await streamSession.bytes(for: r)
                            guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
                            guard http.statusCode == 200 else { throw APIError.http(http.statusCode, "") }  // 404 = turn gone
                            let wireEpoch = http.value(forHTTPHeaderField: "X-Hermes-Replay-Epoch")
                            // Liveness, not content: "connected" the moment the bridge answers, and "alive" on each
                            // bridge heartbeat, so the chat can tell a quiet reply from a dead socket.
                            continuation.yield(RunEvent(seq: nil, name: "stream.open", raw: [:], replayEpoch: wireEpoch))
                            for try await line in bytes.lines {
                                if line.hasPrefix(": keepalive") {
                                    continuation.yield(RunEvent(seq: nil, name: "stream.alive", raw: [:], replayEpoch: wireEpoch))
                                    continue
                                }
                                guard line.hasPrefix("data:") else { continue }
                                let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                                guard let d = payload.data(using: .utf8),
                                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                                let name = (obj["event"] as? String) ?? (obj["type"] as? String) ?? ""
                                let event = RunEvent(seq: obj["seq"] as? Int, name: name, raw: obj, replayEpoch: wireEpoch)
                                switch continuation.yield(event) {
                                case .enqueued: break
                                case .dropped:
                                    continuation.finish(throwing: URLError(.networkConnectionLost))
                                    return
                                case .terminated: return
                                @unknown default: return
                                }
                            }
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                    group.addTask {
                        for await _ in StreamRoutes.shared.changes(after: routeRevision) {
                            guard !Task.isCancelled else { return }
                            continuation.finish(throwing: StreamRouteChanged())
                            return
                        }
                    }
                    await group.next()
                    group.cancelAll()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

enum Keychain {
    private static let service = Bundle.main.bundleIdentifier ?? "HermesMobile"

    static func write(_ key: String, _ value: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: key]
        let data: [String: Any] = [kSecValueData as String: Data(value.utf8),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        return SecItemAdd(query.merging(data) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    static func read(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ key: String) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        let status = SecItemDelete(q as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

extension WorkspaceClient {
    static func live(project: String) -> WorkspaceClient {
        let api = API.shared
        return WorkspaceClient(
            detail: { try await api.workspaceDetail(project: project) },
            saveInstructions: { try await api.saveWorkspaceInstructions(project: project, text: $0, revision: $1) },
            addFile: { try await api.addWorkspaceFile(project: project, name: $0, data: $1) },
            deleteFile: { try await api.deleteWorkspaceFile(project: project, id: $0) },
            createChat: { try await api.createWorkspaceChat(project: project, profile: $0, title: $1) },
            saveAssignment: { try await api.saveWorkspaceAssignment(project: project, profiles: $0, revision: $1) },
            fileContent: { try await api.workspaceFileContent(project: project, id: $0) },
            saveFile: { try await api.saveWorkspaceFile(project: project, id: $0, content: $1, sha: $2) },
            saveRules: { try await api.saveWorkspaceRules(project: project, text: $0, revision: $1) },
            unlinkChat: { try await api.unlinkWorkspaceChat(project: project, profile: $0, session: $1) })
    }
}
extension API {
    /// Raw status + body for the owner-management routes (they map `code` themselves). Never logs bodies.
    func manageRaw(_ path: String, method: String, body: Any?) async throws -> (Int, Data) {
        var r = try request(path, method: method, body: body)
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, resp) = try await session.data(for: r)
        guard let http = resp as? HTTPURLResponse else { throw APIError.badResponse }
        return (http.statusCode, data)
    }
}
