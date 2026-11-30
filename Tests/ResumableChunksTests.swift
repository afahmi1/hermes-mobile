import Foundation

/// The resumable upload contract (docs/delivery.md) as the background session follows it: chunk ranges, the Mac's
/// offset wins on every answer, 409/422 resync a bounded number of times, transient failures back off and give up.
/// Also: a job record survives a relaunch, and the chain walks a whole file against a fake Mac that drops answers.
@main struct ResumableChunksTests {
    static func main() throws {
        typealias C = UploadChunking
        // Ranges: full chunks, then the short tail, then nothing.
        precondition(C.range(offset: 0, size: 20, chunk: 8) == 0..<8)
        precondition(C.range(offset: 16, size: 20, chunk: 8) == 16..<20, "the last chunk stops at the end")
        precondition(C.range(offset: 20, size: 20, chunk: 8) == nil)
        precondition(C.range(offset: -1, size: 20, chunk: 8) == nil)
        precondition(C.range(offset: 0, size: 20, chunk: 0) == nil)

        // 2xx: the Mac's offset, not ours; without one, the end of what we sent.
        precondition(C.outcome(status: 200, offset: 6, complete: false, sent: 0..<8, failures: 0, restarts: 0, name: "a") == .advance(6))
        precondition(C.outcome(status: 200, offset: nil, complete: false, sent: 0..<8, failures: 0, restarts: 0, name: "a") == .advance(8))
        precondition(C.outcome(status: 200, offset: 20, complete: true, sent: 16..<20, failures: 0, restarts: 0, name: "a") == .complete)
        // A lost acknowledgment: 409 carries the real offset.
        precondition(C.outcome(status: 409, offset: 16, complete: false, sent: 8..<16, failures: 0, restarts: 0, name: "a") == .resync(16))
        // A damaged file: 422 restarts from 0. A Mac that keeps refusing stops after three.
        precondition(C.outcome(status: 422, offset: 0, complete: false, sent: 16..<20, failures: 0, restarts: 2, name: "a") == .resync(0))
        precondition(C.outcome(status: 422, offset: 0, complete: false, sent: 16..<20, failures: 0, restarts: 3, name: "a") == .fail(.rejected("a")))
        precondition(C.outcome(status: 409, offset: nil, complete: false, sent: 0..<8, failures: 0, restarts: 0, name: "a") == .fail(.rejected("a")))
        // No answer, or a busy Mac: back off 2, 4, 8, 16, 30 s, then give up as "busy" (the message stays saved).
        precondition(C.outcome(status: nil, offset: nil, complete: false, sent: 0..<8, failures: 0, restarts: 0, name: "a") == .retry(after: 2))
        precondition(C.outcome(status: 503, offset: nil, complete: false, sent: 0..<8, failures: 2, restarts: 0, name: "a") == .retry(after: 8))
        precondition(C.outcome(status: nil, offset: nil, complete: false, sent: 0..<8, failures: 7, restarts: 0, name: "a") == .retry(after: 30))
        precondition(C.outcome(status: nil, offset: nil, complete: false, sent: 0..<8, failures: 8, restarts: 0, name: "a") == .fail(.macBusy))
        precondition(C.outcome(status: 507, offset: nil, complete: false, sent: 0..<8, failures: 0, restarts: 0, name: "a") == .fail(.macFull))
        precondition(C.outcome(status: 404, offset: nil, complete: false, sent: 0..<8, failures: 0, restarts: 0, name: "a") == .fail(.rejected("a")))

        // Job bookkeeping: a success clears the counters a resync or retry built up.
        var job = UploadJob(id: "abc123", file: "x.mov", name: "x.mov", size: 20, chunk: 8, offset: 0)
        job.apply(.retry(after: 2)); job.apply(.resync(8))
        precondition(job.failures == 1 && job.restarts == 1 && job.offset == 8)
        job.apply(.advance(16))
        precondition(job.failures == 0 && job.restarts == 0 && job.offset == 16)
        job.apply(.complete)
        precondition(job.complete && job.offset == 20)

        // The record survives a relaunch, and old ones are pruned.
        UploadJobStore.save(job)
        precondition(UploadJobStore.load("abc123") == job, "job record didn't round-trip")
        var stale = job; stale.id = "old999"; stale.updated = Date(timeIntervalSinceNow: -3 * 86400)
        UploadJobStore.save(stale)
        UploadJobStore.prune()
        precondition(UploadJobStore.load("old999") == nil && UploadJobStore.load("abc123") != nil)
        UploadJobStore.remove("abc123")

        // The chain, end to end, against a fake Mac with the bridge's rules (bridge_uploads.append): wrong offset is
        // 409 with the real one, the last byte checks the hash, and every third answer is lost on the way back.
        let file = Data((0..<1000).map { UInt8($0 % 251) })
        var mac = Data()
        var sim = UploadJob(id: "sim", file: "f", name: "f.bin", size: file.count, chunk: 128, offset: 0)
        var calls = 0, lost = 0
        while !sim.complete {
            calls += 1
            precondition(calls < 200, "the chain did not converge")
            guard let range = C.range(offset: sim.offset, size: sim.size, chunk: sim.chunk) else { fatalError("no range") }
            var status: Int? = 200, reported: Int? = nil, complete = false
            if range.lowerBound != mac.count {
                status = 409; reported = mac.count
            } else {
                mac.append(file[range])
                reported = mac.count
                complete = mac.count == file.count
                if complete && mac != file { status = 422; reported = 0; mac = Data(); complete = false }
            }
            if calls % 3 == 0 && !complete { status = nil; reported = nil; lost += 1 }  // answer lost; the Mac kept it
            sim.apply(C.outcome(status: status, offset: reported, complete: complete, sent: range,
                                failures: sim.failures, restarts: sim.restarts, name: sim.name))
            precondition(sim.problem == nil, sim.problem ?? "")
        }
        precondition(mac == file, "the Mac's copy differs")
        precondition(lost > 0, "the test never lost an answer")
        print("ResumableChunks: \(calls) requests, \(lost) lost answers, file intact")
    }
}
