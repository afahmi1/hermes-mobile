import Foundation

@main
struct VoiceDiagnosticsTests {
    @MainActor static func main() {
        var reports: [[String: Any]] = []
        let diagnostics = VoiceDiagnostics(outputVolume: { 60 }) { reports.append($0) }
        diagnostics.route(input: [.microphone], output: [.speaker], volume: 55, initial: true)
        for _ in 0..<15 { diagnostics.route(input: [.headsetMic], output: [.headphones], volume: 60, initial: false) }
        diagnostics.count(.streamBytes, by: 48_200)
        diagnostics.frame(.sentenceStart)
        diagnostics.pcm(bytes: 48_000)
        diagnostics.scheduledFrames = 24_000
        diagnostics.playedFrames = 12_000
        diagnostics.duck(true, now: 100)
        diagnostics.flush(now: 150, ended: false)
        diagnostics.duck(false, now: 220)
        diagnostics.problem(.streamIO)
        diagnostics.playedFrames = 24_000
        diagnostics.flush(now: 250, ended: true)

        precondition(reports.map { $0["revision"] as! Int } == [1, 2])
        precondition(reports.map { $0["ended"] as! Bool } == [false, true])
        precondition(reports[0]["id"] as? String == reports[1]["id"] as? String)
        precondition(reports.map { $0["played_ms"] as! Int } == [500, 1_000])
        precondition(reports.map { $0["gate_muted_ms"] as! Int } == [50, 120])
        let final = reports[1]
        precondition(final["stream_bytes"] as? Int == 48_200)
        precondition(final["pcm_received_ms"] as? Int == 1_000 && final["scheduled_ms"] as? Int == 1_000)
        precondition(final["gate_mutes"] as? Int == 1 && final["gate_unmutes"] as? Int == 1)
        precondition(final["output_volume_pct"] as? Int == 60 && final["route_changes"] as? Int == 15)
        let routes = final["routes"] as! [[String: Any]]
        precondition(routes.count == 12 && routes[0]["output"] as? [String] == ["speaker"])
        precondition((final["frames"] as? [String: Int])?["sentence_start"] == 1)
        precondition(final["errors"] as? [String: Int] == ["stream_io": 1])
        precondition(JSONSerialization.isValidJSONObject(final))
        diagnostics.reset()
        diagnostics.flush(now: 300, ended: true)
        precondition(reports[2]["id"] as? String != final["id"] as? String)
        precondition(reports[2]["played_ms"] as? Int == 0)
        print("VoiceDiagnostics: ok")
    }
}
