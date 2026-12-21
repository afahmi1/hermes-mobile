import Foundation

@main
struct VoiceDiagnosticsTests {
    @MainActor static func main() {
        var reports: [[String: Any]] = []
        let defaults = UserDefaults(suiteName: "VoiceDiagnosticsTests.\(UUID())")!
        precondition(VoiceDiagnostics.isSharing(in: defaults), "voice diagnostics default on")
        defaults.setVolatileDomain([VoiceDiagnostics.sharingKey: false], forName: UserDefaults.argumentDomain)
        precondition(!VoiceDiagnostics.isSharing(in: defaults), "an explicit opt-out wins")
        let diagnostics = VoiceDiagnostics(echoCancellation: false, outputVolume: { 60 }) { reports.append($0) }
        diagnostics.route(input: [.microphone], output: [.speaker], volume: 55, initial: true)
        for _ in 0..<14 { diagnostics.route(input: [.microphone], output: [.bluetoothA2DP], volume: 60, initial: false) }
        diagnostics.count(.streamBytes, by: 48_200)
        diagnostics.frame(.sentenceStart)
        diagnostics.pcm(bytes: 48_000)
        diagnostics.scheduledFrames = 24_000
        diagnostics.playedFrames = 12_000
        diagnostics.flush(ended: false)
        diagnostics.route(input: [.bluetoothHFP], output: [.bluetoothHFP], volume: 60, initial: false)
        diagnostics.rescheduledFrames = 12_000
        diagnostics.restartsMidReply = 1
        diagnostics.underruns = 2
        diagnostics.problem(.streamIO)
        diagnostics.playedFrames = 24_000
        diagnostics.count(.endOfUtteranceSignals, by: 5)
        diagnostics.count(.endOfUtteranceSends, by: 2)
        diagnostics.count(.endOfUtteranceCancelled)
        diagnostics.count(.endOfUtteranceResumed)
        diagnostics.count(.draftsSent, by: 3)
        diagnostics.count(.draftsCancelled, by: 2)
        diagnostics.count(.draftsAttached)
        diagnostics.flush(ended: true)

        precondition(reports[0]["eou_signals"] as? Int == 0 && reports[0]["eou_sends"] as? Int == 0
                     && reports[0]["eou_cancelled"] as? Int == 0 && reports[0]["eou_resumed"] as? Int == 0,
                     "the end-of-utterance counters are always in the row, at zero until something happens")
        precondition(reports[1]["eou_signals"] as? Int == 5 && reports[1]["eou_sends"] as? Int == 2
                     && reports[1]["eou_cancelled"] as? Int == 1 && reports[1]["eou_resumed"] as? Int == 1)
        let drafts = ["drafts_sent", "drafts_cancelled", "drafts_attached"]
        precondition(drafts.map { reports[0][$0] as? Int } == [0, 0, 0], "the drafts counters too: numbers, zero until used")
        precondition(drafts.map { reports[1][$0] as? Int } == [3, 2, 1], "\(drafts.map { reports[1][$0] ?? "-" })")
        precondition(reports.map { $0["revision"] as! Int } == [1, 2])
        precondition(reports.map { $0["ended"] as! Bool } == [false, true])
        precondition(reports[0]["id"] as? String == reports[1]["id"] as? String)
        precondition(reports.map { $0["played_ms"] as! Int } == [500, 1_000])
        precondition(reports.map { $0["bluetooth_output"] as! String } == ["a2dp", "hfp"])
        precondition(reports.map { $0["headset_microphone_used"] as! Bool } == [false, true])
        let final = reports[1]
        precondition(final["stream_bytes"] as? Int == 48_200)
        precondition(final["pcm_received_ms"] as? Int == 1_000 && final["scheduled_ms"] as? Int == 1_000)
        precondition(final["gate_mutes"] == nil && final["gate_unmutes"] == nil && final["gate_muted_ms"] == nil)
        precondition(final["rescheduled_ms"] as? Int == 500 && final["restarts_mid_reply"] as? Int == 1)
        precondition(final["underruns"] as? Int == 2 && final["echo_cancellation"] as? Bool == false)
        precondition(final["output_volume_pct"] as? Int == 60 && final["route_changes"] as? Int == 15)
        let routes = final["routes"] as! [[String: Any]]
        precondition(routes.count == 12 && routes[0]["output"] as? [String] == ["speaker"])
        precondition((final["frames"] as? [String: Int])?["sentence_start"] == 1)
        precondition(final["errors"] as? [String: Int] == ["stream_io": 1])
        precondition(JSONSerialization.isValidJSONObject(final))
        diagnostics.reset()
        diagnostics.flush(ended: true)
        precondition(reports[2]["id"] as? String != final["id"] as? String)
        precondition(reports[2]["played_ms"] as? Int == 0)
        precondition(reports[2]["underruns"] as? Int == 0 && reports[2]["rescheduled_ms"] as? Int == 0)
        precondition(reports[2]["eou_sends"] as? Int == 0 && reports[2]["eou_cancelled"] as? Int == 0, "a new session starts at zero")
        precondition(reports[2]["drafts_sent"] as? Int == 0 && reports[2]["drafts_attached"] as? Int == 0)
        print("VoiceDiagnostics: ok")
    }
}
