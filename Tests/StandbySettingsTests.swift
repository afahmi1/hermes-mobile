import Foundation

/// Settings > Voice > Wake phrase (docs/voice/STANDBY.md, section 9): what each fact puts on the screen, and the store with
/// the demo's phone around the real center and teacher.
@main @MainActor
struct StandbySettingsTests {
    typealias Panel = WakePhrasePanel

    static func main() async {
        hiddenWithoutTheFeature()
        everyMissingItem()
        everyState()
        modelsAndQuestions()
        whatItLearned()
        plainWords()
        await theWalk()
        await everyScene()
        await downloads()
        await deletingTheModel()
        await anotherPhrase()
        await targetAndSound()
        await teachingInTheDemo()
        print("StandbySettings: ok (every missing item, every state, models, teaching, the walk, 15 scenes)")
    }

    static func hiddenWithoutTheFeature() {
        precondition(!Panel.isShown(listed: false, enabled: true) && !Panel.isShown(listed: false, enabled: false), "the bridge does not list it")
        precondition(Panel.isShown(listed: true, enabled: false) && Panel.isShown(listed: true, enabled: true))
        precondition(!Panel.isShown(listed: nil, enabled: false) && Panel.isShown(listed: nil, enabled: true), "the Mac does not answer")
    }

    static func everyMissingItem() {
        let expected: [(StandbyNeed, String, String)] = [
            (.signIn, "Sign in", "Sign In"), (.phrase, "can’t be used", "Change It"), (.microphone, "needs the microphone", "Allow Microphone"),
            (.voiceModels, "speech model isn’t on this iPhone", "Download"), (.wakeModels, "listening model isn’t on this iPhone", "Download"),
            (.aiConsent, "AI provider", "Review"), (.unreachable, "isn’t answering", "Try Again"), (.bridge, "doesn’t offer", "Try Again"),
        ]
        precondition(Set(expected.map(\.0)) == Set(StandbyNeed.allCases))
        for (need, text, action) in expected {
            var panel = Panel(enabled: true, need: need, microphone: .notAsked, files: [.speech: .missing, .listening: .missing])
            precondition(panel.step?.text.contains(text) == true && panel.step?.action == action && panel.line == nil, "\(need): \(String(describing: panel.step))")
            precondition(panel.stepModel == (need == .voiceModels ? .speech : need == .wakeModels ? .listening : nil))
            panel.enabled = false
            precondition(panel.step == nil && panel.line == nil && panel.stepModel == nil, "off asks for nothing")
        }
        precondition(Panel(enabled: true, need: .microphone, microphone: .off).step?.action == "Open Settings", "iOS asks once")
        // The files are there and the center has not looked again yet: no button for something that is done.
        for need in [StandbyNeed.voiceModels, .wakeModels] {
            precondition(Panel(enabled: true, need: need).step == nil && Panel(enabled: true, need: need).line?.tone == .waiting)
        }
    }

    static func everyState() {
        let expected: [(StandbyState, String, Panel.Line.Tone, Bool)] = [
            (.off, "Starting…", .waiting, false), (.arming, "Starting…", .waiting, false), (.listening, "Listening for “Hey Prometheus”.", .on, false),
            (.conversation, "In a conversation.", .on, false), (.paused(.interrupted), "Paused: another app", .paused, true),
            (.paused(.call), "Paused during your call.", .paused, false), (.paused(.needsForeground), "Paused: the microphone", .paused, true),
            (.paused(.borrowerBusy), "Paused while voice mode", .paused, false), (.failed(.audio), "The microphone couldn’t start.", .failed, true),
            (.failed(.detector), "The listening model couldn’t start.", .failed, true),
        ]
        precondition(expected.count == 4 + StandbyState.Pause.allCases.count + StandbyState.Failure.allCases.count)
        for (state, text, tone, again) in expected {
            let line = Panel(enabled: true, state: state).line
            precondition(line?.text.hasPrefix(text) == true && line?.tone == tone && line?.again == again, "\(state): \(String(describing: line))")
            precondition(Panel(enabled: false, state: state).line == nil && Panel(enabled: true, state: state).step == nil)
        }
    }

    static func modelsAndQuestions() {
        for model in Panel.Model.allCases {
            var panel = Panel(enabled: true, need: model == .speech ? .voiceModels : .wakeModels)
            for (files, action, progress) in [(Panel.Files.missing, "Download", Double?.none), (.downloading(0.425), "Stop", 0.425), (.failed("No."), "Try Again", nil)] {
                panel.files[model] = files
                precondition(panel.row(model).action == action && panel.row(model).progress == progress && panel.step == panel.row(model), "\(model) \(files)")
            }
            panel.files[model] = .downloading(0.425)
            precondition(panel.row(model).text == "Downloading the \(model.name): 42%")
            panel.files[model] = .failed("No.")
            precondition(panel.row(model).text == "No.")
        }
        precondition(Panel().row(.listening).text == "About 550 MB" && Panel().row(.listening).action == "Delete")
        precondition(Panel.question(.listening).message.hasPrefix("104 MB to download, about 550 MB on the phone") && Panel.question(.speech).message.contains("230 MB"))
    }

    static func whatItLearned() {
        var panel = Panel()
        precondition(panel.taught == "Not yet" && panel.canTeach && panel.teachLine.contains("less often"))
        precondition(Panel.rows(phrase: "Hey Prometheus", takes: []).map(\.kind) == [.next, .later, .later, .later, .later])
        panel.takes = ["hey promethius", "hey prometheus", "hey promethius"]
        precondition(panel.taught == "3 of 5" && panel.teachLine == "It also listens for one way you say it.")
        let rows = Panel.rows(phrase: "Hey, Prometheus!", takes: panel.takes)
        precondition(rows.map(\.kind) == [.learned, .asTyped, .repeated, .next, .later] && rows.map(\.id) == [1, 2, 3, 4, 5])
        precondition(rows[0].spelling == "hey promethius" && rows.prefix(3).allSatisfy { !$0.text.isEmpty })
        panel.takes.append("they prometheus")
        precondition(panel.taught == "4 of 5" && panel.teachLine == "It also listens for 2 ways you say it.", "how many; the words are one tap away, with their delete buttons")
        panel.takes = Array(repeating: "hey prometheus", count: 5)
        precondition(panel.taught == "5 of 5" && panel.teachLine == "It hears it just as you typed it.")
        panel.files[.listening] = .missing
        precondition(!panel.canTeach && panel.teachLine == "Needs the listening model first.")
        precondition(!Panel(phrase: "Hey").canTeach)
    }

    /// Everything these types can say: no empty line, and none of our own words.
    static func plainWords() {
        var said = [Panel.truths, Panel.attribution] + Panel.Model.allCases.flatMap { [Panel.question($0).title, Panel.question($0).message] }
        for need in StandbyNeed.allCases {
            for files in [Panel.Files.missing, .downloading(0.5)] {
                let step = Panel(enabled: true, need: need, files: [.speech: files, .listening: files]).step!
                said += [step.text, step.action]
            }
        }
        for state in StandbyState.Pause.allCases.map(StandbyState.paused) + StandbyState.Failure.allCases.map(StandbyState.failed) + [.off, .listening, .conversation] {
            said.append(Panel(enabled: true, state: state).line!.text)
        }
        said += StandbyTeacher.Problem.allCases.map { StandbyTeacher.note(.stopped($0), listening: false)! }
        said += [true, false].map { StandbyTeacher.note(.done, listening: $0)! }
        precondition([.closed, .opening, .ready, .recording, .spelling].allSatisfy { StandbyTeacher.note($0, listening: true) == nil })
        said += [WakeEnrollment.Refusal.nothingHeard, .unlike, .unusable(nil)].map(\.text)
        said += [WakePhraseCheck.Problem.empty, .hasNumbers, .tooShort(letters: 1), .tooShort(letters: 6), .tooLong, .tooCommon, .unspellable].map(\.text)
        for line in said {
            precondition(!line.isEmpty && line.count < 175, line)
            for word in ["standby", "detector", "enrol", "variant", "gateway", "bridge", "session"] { precondition(!line.lowercased().contains(word), line) }
        }
        precondition(WakePhraseCheck.Problem.tooShort(letters: 6).text.hasPrefix("Too short: 6 letters.") && WakePhraseCheck.Problem.tooShort(letters: 1).text.contains("1 letter."))
    }
}

// MARK: the store

extension StandbySettingsTests {
    static func wait(_ line: Int = #line, _ what: @autoclosure () -> String = "", until done: () -> Bool) async {
        for _ in 0..<6_000 {
            if done() { return }
            try? await Task.sleep(for: .microseconds(500))
        }
        preconditionFailure("line \(line): still waiting \(what())")
    }

    static func settle() async { for _ in 0..<20 { await Task.yield(); try? await Task.sleep(for: .microseconds(300)) } }

    static func demo(_ scene: WakePhraseDemo.Scene) -> WakePhraseDemo { WakePhraseDemo(scene, tenth: .milliseconds(1)) }

    /// The switch, then one item at a time in the order of the contract. It arms after the last one and not before.
    static func theWalk() async {
        let demo = demo(.off), store = demo.store
        await settle()
        precondition(!store.enabled && store.panel.step == nil && store.panel.line == nil && !store.panel.canTeach)
        var states: [StandbyState] = []
        store.center.onTransition = { states.append($0) }
        store.turn(true)
        let order: [StandbyNeed] = [.signIn, .microphone, .voiceModels, .wakeModels, .aiConsent, .unreachable]
        for need in order {
            await wait(#line, "\(need), at \(String(describing: store.center.need))") { store.center.need == need && store.panel.step != nil }
            precondition(states.isEmpty && store.center.state == .off, "\(need) is missing and it does not listen")
            if let model = store.panel.stepModel { store.download(model) } else { await store.settle() }
        }
        await wait { store.center.state == .listening }
        precondition(demo.lacking.isEmpty && store.panel.step == nil && store.panel.line?.tone == .on && store.panel.canTeach)
        store.turn(false)
        precondition(store.center.state == .off && !store.enabled && store.panel.line == nil)
        // Left out: turned off in the middle of the walk, nothing is asked any more.
        let half = Self.demo(.off).store
        half.turn(true)
        await wait { half.panel.step != nil }
        half.turn(false)
        await settle()
        precondition(half.panel.step == nil && half.center.state == .off)
    }

    static func everyScene() async {
        typealias Scene = WakePhraseDemo.Scene
        let needs: [Scene: StandbyNeed] = [.signin: .signIn, .microphone: .microphone, .denied: .microphone, .speech: .voiceModels, .model: .wakeModels,
                                           .consent: .aiConsent, .mac: .unreachable, .downloading: .wakeModels, .retry: .wakeModels]
        let states: [Scene: StandbyState] = [.untaught: .listening, .teaching: .listening, .listening: .listening, .paused: .paused(.call), .failed: .failed(.audio)]
        precondition(needs.count + states.count + 1 == Scene.allCases.count)
        for scene in Scene.allCases {
            let store = demo(scene).store
            if let need = needs[scene] {
                await wait(#line, "\(scene)") { store.center.need == need && store.panel.step != nil }
            } else if let state = states[scene] {
                await wait(#line, "\(scene)") { store.center.state == state }
                precondition(store.panel.line != nil && store.panel.step == nil)
            } else {
                await settle()
                precondition(!store.enabled)
            }
            switch scene {
            case .downloading:
                await wait { store.panel.step?.progress == 0.4 }
                store.stop(.listening)
                await wait { store.panel.step?.action == "Download" }
            case .retry: await wait { store.panel.step?.action == "Try Again" }
            case .denied: precondition(store.panel.step?.action == "Open Settings")
            case .untaught: precondition(store.panel.taught == "Not yet")
            case .teaching: precondition(store.panel.taught == "2 of 5" && store.panel.teachLine.contains("2 ways"))
            case .listening: precondition(store.panel.taught == "5 of 5")
            default: break
            }
        }
    }

    static func downloads() async {
        let demo = demo(.retry), store = demo.store
        await wait { if case .failed = store.files[.listening] { return true } else { return false } }
        precondition(store.panel.step?.text == "The download stopped. Check the connection and try again.")
        store.look()
        precondition(store.panel.step?.action == "Try Again", "coming back to the screen keeps the reason")
        store.download(.listening); store.download(.listening)
        await wait { if case .downloading(let part) = store.files[.listening] { return part > 0 } else { return false } }
        await wait { store.center.state == .listening }
        precondition(store.files[.listening] == .installed)
        // The files of an own phone: what is not whole after the last byte is said, not hidden.
        let phone = WakePhraseStore.Phone(
            microphone: { .allowed }, askMicrophone: {}, openSettings: {}, signIn: {}, askConsent: {}, callMac: {}, isInstalled: { _ in false },
            download: { model, progress in
                progress(0.6); progress(0.3)
                if model == .speech { throw WakePhraseStore.Failure(text: "No room.") }
            }, deleteListeningModel: { throw CocoaError(.fileWriteNoPermission) }, phraseProblem: WakePhraseCheck.problem)
        let other = WakePhraseStore(center: store.center, settings: StandbySettings(defaults: UserDefaults(suiteName: "hm.standby.demo")!), phone: phone)
        other.download(.speech); other.download(.listening)
        await wait { other.files[.speech] == .failed("No room.") }
        await wait { if case .failed(let why) = other.files[.listening] { return why.contains("arrive whole") } else { return false } }
        other.deleteListeningModel()
        precondition(other.deleteProblem?.contains("couldn’t be deleted") == true)
    }

    static func deletingTheModel() async {
        let demo = demo(.listening), store = demo.store
        await wait { store.center.state == .listening }
        store.deleteListeningModel()
        precondition(!store.enabled && store.center.state == .off && store.files[.listening] == .missing && store.deleteProblem == nil)
        precondition(!store.panel.canTeach && store.teacher.takes.count == 5, "what it learned stays for the next download")
        store.turn(true)
        await wait { store.panel.stepModel == .listening }
    }

    static func anotherPhrase() async {
        let store = demo(.listening).store
        await wait { store.center.state == .listening }
        precondition(store.propose("Hey") == .refused(.tooShort(letters: 3)) && store.propose("what do you want") == .refused(.tooCommon) && store.phrase == "Hey Prometheus")
        precondition(store.propose(" Hey Prometheus ") == .unchanged)
        precondition(store.propose("hey prometheus!") == .accepted && store.teacher.takes.count == 5 && store.phrase == "hey prometheus!", "the same words")
        precondition(store.propose("Hey Hermes") == .asks && store.phrase == "hey prometheus!" && store.teacher.takes.count == 5, "he is asked first")
        store.accept("Hey Hermes")
        precondition(store.phrase == "Hey Hermes" && store.teacher.takes.isEmpty && store.panel.line?.text == "Listening for “Hey Hermes”.")
        precondition(store.propose("Hey Hermes Two") == .accepted, "nothing learned, nothing to ask")
        precondition(store.center.state == .listening)
    }

    static func targetAndSound() async {
        let demo = demo(.listening), store = demo.store
        await wait { store.center.state == .listening }
        precondition(store.target == StandbyTarget(profile: nil, session: nil) && store.earcon)
        store.pin("career/abc")
        precondition(store.target == StandbyTarget(profile: "career", session: "abc"))
        store.pin(nil)
        precondition(store.target.session == nil)
        store.earcon = false
        store.earcon = false
        precondition(!StandbySettings(defaults: UserDefaults(suiteName: "hm.standby.demo")!).earcon)
        precondition(store.center.state == .listening)
    }

    static func teachingInTheDemo() async {
        let store = demo(.teaching).store, teacher = store.teacher
        await wait { store.center.state == .listening }
        precondition(teacher.action == "Continue" && teacher.hint.isEmpty && teacher.shown.count == 2)
        teacher.begin()
        precondition(teacher.action == nil && teacher.waiting == "Getting ready…")
        var refusals = 0
        while teacher.stage != .done {
            await wait(#line, "\(teacher.stage)") { teacher.stage == .ready }
            precondition(teacher.action == "Tap, Then Say It" && !teacher.hint.isEmpty)
            if case .refused = teacher.last { refusals += 1; precondition(teacher.hint == "Not clear enough to use. Say it again.") }
            teacher.take()
            precondition(teacher.action == nil && teacher.waiting == "Listening…")
            await wait(#line, "\(teacher.stage)") { teacher.stage == .ready || teacher.stage == .done }
        }
        precondition(refusals == 1 && store.panel.taught == "5 of 5" && teacher.action == "Teach Again" && teacher.hasAll)
        await wait { store.center.state == .listening }
        precondition(StandbyTeacher.note(teacher.stage, listening: store.panel.state == .listening) == "That’s all five. Say it now to try it.")
        teacher.begin()
        precondition(teacher.shown.isEmpty && teacher.takes.count == 5 && !teacher.hasAll, "again: five empty rows, and nothing is lost yet")
        teacher.close()
        precondition(teacher.shown.count == 5)
        teacher.forget("hey promethius")
        precondition(store.panel.taught == "4 of 5" && teacher.action == "Continue" && !teacher.hasAll && !teacher.shown.contains("hey promethius"))
    }
}
