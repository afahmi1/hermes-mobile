import Foundation

/// What happens after one chunk of a resumable upload is answered. Pure, so the offset contract in
/// docs/delivery.md (POST announce, PATCH with `Upload-Offset`, 409/422 carry the real offset) is tested without a
/// network. The foreground loop in `API.upload` and the background session below both follow it.
enum UploadChunking {
    enum Outcome: Equatable {
        /// The Mac has this many bytes; send the next chunk from here.
        case advance(Int)
        /// Every byte arrived and the SHA-256 matched.
        case complete
        /// The Mac is somewhere else (a lost acknowledgment, or 422 after a damaged file restarts at 0).
        case resync(Int)
        /// A dropped connection or a busy Mac: send the same chunk again after this many seconds.
        case retry(after: TimeInterval)
        /// Stop and tell the person.
        case fail(UploadProblem)
    }

    /// The most transient failures in a row before giving up, and the most 409/422 answers in a row: a Mac that keeps
    /// asking for a fresh start is not converging.
    static let maxFailures = 8
    static let maxRestarts = 3

    /// The bytes of the next chunk: from `offset`, at most `chunk` long, never past the end. Nil once nothing is left.
    static func range(offset: Int, size: Int, chunk: Int) -> Range<Int>? {
        guard offset >= 0, offset < size, chunk > 0 else { return nil }
        return offset..<min(size, offset + chunk)
    }

    /// `status` nil means the request never got an answer (a URLError).
    static func outcome(status: Int?, offset reported: Int?, complete: Bool, sent: Range<Int>,
                        failures: Int, restarts: Int, name: String) -> Outcome {
        guard let status else {
            return failures < maxFailures ? .retry(after: backoff(failures + 1)) : .fail(.macBusy)
        }
        switch status {
        case 200..<300:
            if complete { return .complete }
            return .advance(reported ?? sent.upperBound)
        case 409, 422:
            guard let reported else { return .fail(.rejected(name)) }
            return restarts < maxRestarts ? .resync(reported) : .fail(.rejected(name))
        case 502, 503, 504:
            return failures < maxFailures ? .retry(after: backoff(failures + 1)) : .fail(.macBusy)
        case 507:
            return .fail(.macFull)
        default:
            return .fail(.rejected(name))
        }
    }

    /// 2, 4, 8, 16, 30, 30 ... seconds.
    static func backoff(_ attempt: Int) -> TimeInterval { TimeInterval(min(30, 1 << max(1, min(attempt, 5)))) }
}

/// One upload the background session is carrying, saved to disk so a relaunch (or iOS waking the app for the
/// session's events) knows the file, the size and where it got to.
struct UploadJob: Codable, Equatable {
    var id: String
    /// The name in `HermesUploads/`.
    var file: String
    var name: String
    var size: Int
    var chunk: Int
    var offset: Int
    var complete = false
    var failures = 0
    var restarts = 0
    var problem: String?
    var updated = Date()

    /// Apply one answer. Returns the next step for the session to take: send `range`, wait, or stop.
    mutating func apply(_ outcome: UploadChunking.Outcome) {
        updated = Date()
        switch outcome {
        case .advance(let n): offset = n; failures = 0; restarts = 0
        case .complete: offset = size; complete = true; failures = 0
        case .resync(let n): offset = n; restarts += 1
        case .retry: failures += 1
        case .fail(let p): problem = p.errorDescription ?? "The upload stopped."
        }
    }
}

/// Job records, one JSON file per upload id, in Application Support (never pruned with the upload copies).
enum UploadJobStore {
    static var folder: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesUploadJobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func url(_ id: String) -> URL { folder.appendingPathComponent(safe(id) + ".json") }

    static func load(_ id: String) -> UploadJob? {
        (try? Data(contentsOf: url(id))).flatMap { try? JSONDecoder().decode(UploadJob.self, from: $0) }
    }

    static func save(_ job: UploadJob) {
        if let data = try? JSONEncoder().encode(job) { try? data.write(to: url(job.id), options: .atomic) }
    }

    static func remove(_ id: String) { try? FileManager.default.removeItem(at: url(id)) }

    static func all() -> [UploadJob] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(UploadJob.self, from: $0) } }
    }

    /// Records for uploads finished or abandoned more than a day ago.
    static func prune(now: Date = Date()) {
        for job in all() where now.timeIntervalSince(job.updated) > 86400 { remove(job.id) }
    }

    private static func safe(_ id: String) -> String { String(id.filter { $0.isLetter || $0.isNumber }.prefix(64)) }
}

/// Big files keep uploading while the app is in the background, suspended or terminated by iOS: every chunk is an
/// `uploadTask(fromFile:)` on a background `URLSession`, and the session's delegate queues the next chunk itself when
/// one finishes, so the chain goes on without the app on screen. iOS relaunches the app for the session's events
/// (`handleEventsForBackgroundURLSession`), the delegate picks the saved job up and continues. When the person opens
/// the app again the send announces the upload once more, the bridge answers with its real offset (or "complete"),
/// and the message goes out. Swiping the app away in the switcher cancels background transfers (iOS rule); the next
/// launch resumes from the Mac's offset.
final class BackgroundUploads: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let identifier = "wtf.zayd.hermesmobile.uploads"
    static let shared = BackgroundUploads()

    private let lock = NSLock()
    private var made: URLSession?
    private var bodies: [Int: Data] = [:]
    private var waiters: [String: [CheckedContinuation<Void, Error>]] = [:]
    private var watchers: [String: @Sendable (Int) -> Void] = [:]
    /// The system's "you may sleep now" handler, kept until the session says it delivered every event.
    var finishedEvents: (() -> Void)? {
        get { lock.withLock { pendingHandler } }
        set { lock.withLock { pendingHandler = newValue } }
    }
    private var pendingHandler: (() -> Void)?

    var session: URLSession {
        lock.withLock {
            if let made { return made }
            let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
            configuration.isDiscretionary = false
            configuration.sessionSendsLaunchEvents = true
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.timeoutIntervalForResource = 7 * 86400
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let s = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            made = s
            return s
        }
    }

    /// Re-attach to the session at launch, so events for chunks that finished while the app was gone are delivered.
    func reconnect() { _ = session }

    static var chunkFolder: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HermesUploadChunks", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Upload `file` from `offset` (what the bridge said on announce) to the end. Returns when the bridge has every
    /// byte. `template` is the authorised `PATCH /m/uploads/<id>` request; each chunk copies it.
    func run(id: String, file: String, name: String, size: Int, offset: Int, chunk: Int, template: URLRequest,
             progress: (@Sendable (Int) -> Void)?) async throws {
        var job = UploadJobStore.load(id).map { old -> UploadJob in
            var j = old
            j.offset = offset; j.size = size; j.chunk = chunk; j.file = file; j.problem = nil; j.complete = false
            return j
        } ?? UploadJob(id: id, file: file, name: name, size: size, chunk: chunk, offset: offset)
        job.updated = Date()
        UploadJobStore.save(job)
        if let progress { lock.withLock { watchers[id] = progress } }
        let inFlight = await session.allTasks.contains { Self.tag($0)?.id == id && $0.state != .completed }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                lock.withLock { waiters[id, default: []].append(done) }
                if !inFlight {
                    do { try enqueue(job, template: template, after: nil) }
                    catch { finish(id, with: error) }
                }
            }
        } onCancel: {
            self.session.getAllTasks { tasks in tasks.filter { Self.tag($0)?.id == id }.forEach { $0.cancel() } }
            self.finish(id, with: CancellationError())
        }
        lock.withLock { _ = watchers.removeValue(forKey: id) }
    }

    // MARK: Chain

    private struct Tag: Codable { let id: String; let offset: Int; let length: Int }

    private static func tag(_ task: URLSessionTask) -> Tag? {
        task.taskDescription.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(Tag.self, from: $0) }
    }

    /// Copy the next chunk into its own file and hand it to the session.
    private func enqueue(_ job: UploadJob, template: URLRequest, after delay: TimeInterval?) throws {
        guard let range = UploadChunking.range(offset: job.offset, size: job.size, chunk: job.chunk) else {
            throw UploadProblem.rejected(job.name)
        }
        let source = UploadFiles.folder.appendingPathComponent(job.file)
        guard let handle = try? FileHandle(forReadingFrom: source) else { throw UploadProblem.missingFile(job.name) }
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        guard let bytes = try handle.read(upToCount: range.count), bytes.count == range.count else {
            throw UploadProblem.missingFile(job.name)
        }
        let part = Self.chunkFolder.appendingPathComponent("\(job.id)-\(range.lowerBound).part")
        try bytes.write(to: part, options: .atomic)
        var request = template
        request.httpMethod = "PATCH"
        request.httpBody = nil
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(range.lowerBound), forHTTPHeaderField: "Upload-Offset")
        request.setValue(String(range.count), forHTTPHeaderField: "Content-Length")
        request.timeoutInterval = 300
        let task = session.uploadTask(with: request, fromFile: part)
        let tag = Tag(id: job.id, offset: range.lowerBound, length: range.count)
        task.taskDescription = (try? JSONEncoder().encode(tag)).flatMap { String(data: $0, encoding: .utf8) }
        if let delay { task.earliestBeginDate = Date().addingTimeInterval(delay) }
        task.resume()
    }

    private func finish(_ id: String, with error: Error?) {
        let pending = lock.withLock { waiters.removeValue(forKey: id) ?? [] }
        for waiter in pending {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let tag = Self.tag(task) else { return }
        let watcher = lock.withLock { watchers[tag.id] }
        watcher?(tag.offset + Int(totalBytesSent))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { bodies[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let body = lock.withLock { bodies.removeValue(forKey: task.taskIdentifier) } ?? Data()
        guard let tag = Self.tag(task) else { return }
        try? FileManager.default.removeItem(at: Self.chunkFolder.appendingPathComponent("\(tag.id)-\(tag.offset).part"))
        if (error as? URLError)?.code == .cancelled { return }
        guard var job = UploadJobStore.load(tag.id) else { return finish(tag.id, with: UploadProblem.rejected("file")) }
        let http = task.response as? HTTPURLResponse
        let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let outcome = UploadChunking.outcome(
            status: error == nil ? http?.statusCode : nil, offset: (obj["offset"] as? NSNumber)?.intValue,
            complete: obj["complete"] as? Bool ?? false, sent: tag.offset..<(tag.offset + tag.length),
            failures: job.failures, restarts: job.restarts, name: job.name)
        job.apply(outcome)
        UploadJobStore.save(job)
        let watcher = lock.withLock { watchers[tag.id] }
        switch outcome {
        case .complete:
            watcher?(job.size)
            UploadJobStore.remove(job.id)
            finish(job.id, with: nil)
        case .fail(let problem):
            finish(job.id, with: problem)
        case .advance, .resync, .retry:
            watcher?(job.offset)
            guard let template = task.originalRequest else { return finish(job.id, with: UploadProblem.rejected(job.name)) }
            var delay: TimeInterval?
            if case .retry(let after) = outcome { delay = after }
            do { try enqueue(job, template: template, after: delay) } catch { finish(job.id, with: error) }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = lock.withLock { () -> (() -> Void)? in
            let h = pendingHandler
            pendingHandler = nil
            return h
        }
        DispatchQueue.main.async { handler?() }
    }
}
