@main
struct VoiceAudioSessionPlanTests {
    typealias Plan = VoiceAudioSessionPlan

    static func main() {
        let a2dp: Set<Plan.Option> = [.defaultToSpeaker, .allowBluetoothA2DP]
        for echo in [false, true] {
            for headset in [false, true] {
                for route in [VoiceAudioRoute.automatic, .speaker] {
                    let normal = Plan(borrowed: false, echoCancellation: echo, headsetMicrophone: headset, route: route)
                    let original: [Plan.Call] = [
                        .setPlayAndRecord(headset && echo ? .voiceChat : .standard,
                                          headset ? a2dp.union([.allowBluetoothHFP]) : a2dp),
                        .setPreferredIOBufferDuration(0.02), .activate, .overrideOutput(route),
                        .setPreferredInput(headset && route == .automatic ? .systemDefault : .builtIn)
                    ]
                    precondition(normal.start == original && normal.enableVoiceProcessing == echo)
                    precondition(normal.stop == [.deactivateNotifyingOthers])
                    let borrowed = Plan(borrowed: true, echoCancellation: echo, headsetMicrophone: headset, route: route)
                    precondition(borrowed.start.isEmpty && borrowed.stop.isEmpty && !borrowed.enableVoiceProcessing)
                    for isDefault in [false, true] {
                        for hasHFP in [false, true] {
                            let reassert = !headset && (!isDefault || hasHFP)
                            precondition(normal.afterGraphSetup(modeIsDefault: isDefault, hasHFP: hasHFP) == (reassert ? original : []))
                            precondition(borrowed.afterGraphSetup(modeIsDefault: isDefault, hasHFP: hasHFP).isEmpty)
                        }
                    }
                }
            }
        }
        precondition(Plan.recorderStart(borrowed: false) == [
            .setPlayAndRecord(.spokenAudio, [.defaultToSpeaker, .allowBluetoothHFP]), .activate
        ])
        precondition(Plan.stop(borrowed: false) == [.deactivateNotifyingOthers])
        precondition(Plan.recorderStart(borrowed: true).isEmpty && Plan.stop(borrowed: true).isEmpty)
        print("VoiceAudioSessionPlan: ok (8 configurations per mode, 4 graph states each, memo start/stop)")
    }
}
