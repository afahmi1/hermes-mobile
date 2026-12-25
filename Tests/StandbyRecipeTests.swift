import Foundation

/// The recipes (contract section 5), the session writes they allow (P1, P2, P5, P6), the stall meter (P8), the settings
/// keys (section 9) and the Mac's tuning (section 14).
@main
struct StandbyRecipeTests {
    static func main() throws {
        try recipes()
        sessionWrites()
        meter()
        settings()
        tuning()
        print("StandbyRecipe: ok (recipes, session writes, stall meter, settings, tuning)")
    }

    static func recipes() throws {
        let mix = StandbyRecipe.parMix
        precondition(StandbyRecipe.all.map(\.id) == ["par_mix"] && StandbyRecipe.named("par_mix") == mix)
        precondition(mix.options == [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP] && mix.microphone == .builtIn)
        // The builds before had a second one. Its name can still be on the phone or on the Mac.
        for id in ["par_mix_hq", "par_voicechat", nil] { precondition(StandbyRecipe.named(id) == nil, id ?? "none") }
        for recipe in StandbyRecipe.all {
            precondition(recipe.category == .playAndRecord && recipe.mode == .standard)
            let copy = try JSONDecoder().decode(StandbyRecipe.self, from: JSONEncoder().encode(recipe))
            precondition(copy == recipe)
        }
        // P5: a recipe that would change how his other audio sounds cannot be written down, so it cannot arrive as data.
        let text = String(decoding: try JSONEncoder().encode(mix), as: UTF8.self)
        for (safe, unsafe) in [("\"default\"", "\"voiceChat\""), ("\"default\"", "\"measurement\""), ("allowBluetoothA2DP", "allowBluetoothHFP"),
                               ("mixWithOthers", "duckOthers"), ("\"playAndRecord\"", "\"record\""),
                               ("allowBluetoothA2DP", "bluetoothHighQualityRecording"), ("\"builtIn\"", "\"airPods\"")] {
            precondition(text.contains(safe), safe)
            precondition((try? JSONDecoder().decode(StandbyRecipe.self, from: Data(text.replacingOccurrences(of: safe, with: unsafe).utf8))) == nil, unsafe)
        }
    }

    static func sessionWrites() {
        // P2: the category only when it differs. P6: haptics and system sounds stay. The microphone is asked for again
        // after activation, when iOS lists every input.
        precondition(StandbySessionPlan.arm(categoryDiffers: true) == [.setCategory, .allowHaptics, .refuseAlerts, .preferMicrophone, .activate, .preferMicrophone])
        precondition(StandbySessionPlan.arm(categoryDiffers: false) == [.allowHaptics, .refuseAlerts, .preferMicrophone, .activate, .preferMicrophone])
        // P1, P2: these two wait for the foreground. The rest may run anywhere.
        precondition(StandbySessionPlan.Call.allCases.filter(\.needsForeground) == [.setCategory, .activate])
        // Asking for an input is optional. Without the category or the activation there is nothing to hold.
        precondition(StandbySessionPlan.Call.allCases.filter(\.isRequired) == [.setCategory, .activate])
    }

    static func meter() {
        var meter = StandbyMeter()
        meter.started(at: 10)
        precondition(!meter.stalled(at: 11.9) && meter.stalled(at: 12.1), "no buffer for 2 s")
        var now = 12.0
        for _ in 0..<49 { now += 0.1; meter.took(seconds: 0.1, silent: true, at: now) }
        precondition(!meter.stalled(at: now), "4.9 s of exact zeros")
        now += 0.1
        meter.took(seconds: 0.1, silent: true, at: now)
        precondition(meter.stalled(at: now), "5 s of exact zeros")
        meter.took(seconds: 0.1, silent: false, at: now)
        precondition(!meter.stalled(at: now) && meter.buffers == 51 && meter.zeroBuffers == 50)
        meter.started(at: now)
        precondition(meter.buffers == 51 && meter.zeroBuffers == 50, "a restart keeps the totals")
    }

    static func settings() {
        let name = "StandbyRecipeTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var settings = StandbySettings(defaults: defaults)
        precondition(!settings.enabled && settings.phrase == "Hey Prometheus" && settings.variants.isEmpty)
        precondition(settings.chat == "new" && settings.earcon && settings.tuningData == nil)
        precondition(settings.phrases == WakePhraseSet(phrase: "Hey Prometheus", variants: []))
        settings.enabled = true
        settings.phrase = "Okay Firebringer"
        settings.variants = ["okay fire bringer"]
        settings.chat = "default/abc"
        settings.earcon = false
        settings.tuningData = Data("{}".utf8)
        for (key, value) in ["enabled": true, "phrase": "Okay Firebringer", "variants": ["okay fire bringer"], "chat": "default/abc",
                             "earcon": false, "tuning": Data("{}".utf8)] as [String: any Equatable] {
            precondition((defaults.object(forKey: "hm.standby." + key) as? NSObject)?.isEqual(value) == true, key)
        }
        // The Mac's recipe wins, then the one kept on the phone, then the safe default.
        settings.recipeID = "par_mix"
        precondition(settings.recipe(from: .standard) == .parMix && defaults.string(forKey: "hm.standby.recipe") == "par_mix")
        // What a build before this one left behind changes nothing: section 5 has one recipe, and the AirPods key is reserved.
        defaults.set(true, forKey: "hm.standby.airpodsMic")
        for old in ["par_mix_hq", "gone_in_this_build", nil] {
            settings.recipeID = old
            for asked in [StandbyTuning.standard, StandbyTuning(answer: Data(#"{"v":1,"tuning":{"recipe":"par_mix_hq"}}"#.utf8))] {
                precondition(asked.recipe == nil && settings.recipe(from: asked) == .parMix, old ?? "none")
            }
        }
        precondition(StandbyTarget("new") == StandbyTarget(profile: nil, session: nil) && StandbyTarget("") == StandbyTarget("new"))
        precondition(StandbyTarget("career/20261224_a/b") == StandbyTarget(profile: "career", session: "20261224_a/b"))
    }

    static func tuning() {
        func parsed(_ tuning: String, v: String = "1") -> StandbyTuning { StandbyTuning(answer: Data("{\"v\":\(v),\"tuning\":\(tuning)}".utf8)) }
        for nothing in [StandbyTuning(answer: nil), StandbyTuning(answer: Data("not json".utf8)), StandbyTuning(answer: Data("[1]".utf8)),
                        parsed("{}"), parsed("[]"), parsed("{\"threshold\":-1}", v: "2"), parsed("{\"later_key\":4}")] {
            precondition(nothing == .standard)
        }
        let all = parsed("""
            {"threshold":-0.6,"first_look_s":1.5,"look_every_s":0.75,"stop_after_s":4,"tail_every_s":0,"cooldown_s":5,"lead_ms":300,
             "gate_open":0.6,"gate_close":0.2,"beat_every_s":120,"recipe":"par_mix"}
            """)
        precondition(all.wake == WakeTuning(threshold: -0.6, firstLook: 1.5, lookEvery: 0.75, stopAfter: 4, tailEvery: 0, cooldown: 5, leadMs: 300,
                                            gateOpen: 0.6, gateClose: 0.2))
        precondition(all.recipe == .parMix && all.beatEvery == 120 && all.resume == StandbyResumePlan())
        // The way back after an interruption: closed words, and the defaults for a Mac that says nothing or something else.
        let plan = StandbyResumePlan()
        precondition(plan.order == .activateFirst && plan.starts == 3 && plan.deactivation == .never)
        precondition(parsed(#"{"resume_order":"engine_first","resume_starts":5,"resume_deactivate":"after_failed_start"}"#).resume
            == StandbyResumePlan(order: .engineFirst, starts: 5, deactivation: .afterFailedStart))
        for nothing in [#""resume_order":"start_first""#, #""resume_order":1"#, #""resume_starts":"5""#, #""resume_starts":true"#, #""resume_deactivate":true"#] {
            precondition(parsed("{\(nothing)}") == .standard, nothing)
        }
        for (asked, used) in [("0", 1), ("-4", 1), ("1", 1), ("6", 6), ("7", 6), ("1e300", 6)] { precondition(parsed("{\"resume_starts\":\(asked)}").resume.starts == used, asked) }
        // The app clamps again, whatever the Mac let through.
        let wild = parsed("""
            {"threshold":-9,"first_look_s":0,"look_every_s":99,"stop_after_s":-1,"tail_every_s":0.2,"cooldown_s":1e300,"lead_ms":1e300,
             "gate_open":7,"gate_close":-7,"beat_every_s":1,"recipe":"par_voicechat"}
            """)
        precondition(wild.wake == WakeTuning(threshold: -2, firstLook: 0.5, lookEvery: 2, stopAfter: 1, tailEvery: 1, cooldown: 10, leadMs: 500,
                                             gateOpen: 0.95, gateClose: 0.05))
        precondition(wild.recipe == nil && wild.beatEvery == 60 && parsed("{\"beat_every_s\":1e9}").beatEvery == 3_600)
        // A value of the wrong type is a default, not a zero.
        let types = parsed("{\"threshold\":\"-1\",\"lead_ms\":true,\"gate_open\":null,\"recipe\":7,\"cooldown_s\":[3]}")
        precondition(types == .standard)
    }
}
