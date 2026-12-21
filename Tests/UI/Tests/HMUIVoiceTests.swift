import XCTest

/// Voice mode inside the chat (docs/voice/app.md, "Screens"), in demo mode: `-HMDemoVoice 1` lists voice_v1 on the
/// demo bridge and gives the session a scripted recognizer and silent canned audio; `-HMDemoVoiceSlow 4` plays the
/// audio four times slower so a caption stays up long enough to read. The bar's status element carries the state as
/// its label and the words (his, or the caption being spoken) as its value.
final class HMUIVoiceTests: XCTestCase {
    let bundle = "com.example.hermesmobile"
    // The phone's durable outbox survives app relaunches even though the demo server doesn't.
    // Isolate test cases and suite runs; the service-down regression still relaunches the very same chat.
    private let chat = "default/demo-new-\(UUID().uuidString)"
    override func setUp() { continueAfterFailure = false }

    private func launch(voice: Bool, _ extra: [String] = [], pace: String = "natural", mode: String = "handsFree",
                        slowdown: Int = 4, chat: String? = nil) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline",
                               "-HMOpenChat", chat ?? self.chat, "-hm.voice.replyPace", pace, "-hm.voice.talkMode", mode]
            + (voice ? ["-HMDemoVoice", "1", "-HMDemoVoiceSlow", String(slowdown)] : []) + extra
        app.launch()
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func text(_ app: XCUIApplication, beginning prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    // A visible word is not necessarily a submitted message: the live partial can also appear in the UI snapshot.
    private func transcriptText(_ app: XCUIApplication, matching predicate: NSPredicate) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "timeline-"))
            .descendants(matching: .any).matching(predicate).firstMatch
    }

    private func value(_ element: XCUIElement) -> String { (element.value as? String) ?? "" }

    private func waitUntil(_ description: String, timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, description)
    }

    /// Sample mode asks once before anything goes to an AI provider; answers it whenever it shows, until `done`.
    private func allowing(_ app: XCUIApplication, _ description: String, timeout: TimeInterval = 25, until done: () -> Bool) {
        let allow = app.buttons["Allow"]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !done() {
            if allow.exists, allow.isHittable { allow.tap() }
            usleep(150_000)
        }
        XCTAssertTrue(done(), "\(description)\n\(app.debugDescription)")
    }

    /// Opens the chat and starts voice mode; returns the bar's status element.
    private func startVoice(_ app: XCUIApplication) -> XCUIElement {
        let control = element(app, "voice-mode")
        XCTAssertTrue(control.waitForExistence(timeout: 20), "the voice control is in the send slot")
        control.tap()
        let status = element(app, "voice-status")
        XCTAssertTrue(status.waitForExistence(timeout: 10), "the voice bar takes the composer's place")
        return status
    }

    func testVoiceControlOnlyWithVoiceCapability() {
        let plain = launch(voice: false)
        XCTAssertTrue(plain.buttons["Send message"].waitForExistence(timeout: 20))
        XCTAssertFalse(element(plain, "voice-mode").exists, "no voice_v1: no voice control")
        plain.terminate()
        let app = launch(voice: true)
        XCTAssertTrue(element(app, "voice-mode").waitForExistence(timeout: 20), "voice_v1 listed: the control shows")
        XCTAssertFalse(app.buttons["Send message"].exists, "it takes the empty send slot")
    }

    func testOfflineVoicePreviewReportsRouteWithEchoOnAndOff() {
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-HMTab", "4"]
        app.launch()
        let echo = app.switches["settings.voiceEchoCancellation"]
        let headset = app.switches["settings.voiceHeadsetMicrophone"]
        let preview = app.buttons["settings.voiceTestVoice"]
        let result = app.staticTexts["settings.voiceTestResult"]
        func show(_ control: XCUIElement, above: Bool = false) {
            let body = app.frame.insetBy(dx: 0, dy: 145)
            // An element under the translucent nav bar can still report hittable. Put its center inside
            // the scroll viewport, especially when moving back up from the preview result to the switches.
            for _ in 0..<14 {
                let y = control.exists ? control.frame.midY : nil
                if let y, body.minY...body.maxY ~= y, control.isHittable { return }
                let towardTop = y.map { $0 < body.minY } ?? above
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: towardTop ? 0.43 : 0.66))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: towardTop ? 0.66 : 0.43))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.05)
            }
            XCTFail("voice settings control is not fully in the viewport: \(control)")
        }
        func flip(_ toggle: XCUIElement, above: Bool = false) {
            show(toggle, above: above)
            // SwiftUI exposes the whole row as the switch. The trailing control handles the actual tap.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
        show(headset)
        let originalHeadset = value(headset)
        flip(headset)
        XCTAssertNotEqual(value(headset), originalHeadset)
        flip(headset)
        XCTAssertEqual(value(headset), originalHeadset)
        show(echo)
        if value(echo) != "1" { flip(echo) }
        XCTAssertEqual(value(echo), "1")

        func checkPreview(echo enabled: Bool) {
            show(preview)
            XCTAssertTrue(app.buttons["settings.voiceTestSound"].exists, "the tone test is still available")
            preview.tap()
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let permission = springboard.alerts.containing(NSPredicate(format: "label CONTAINS[c] %@", "microphone")).firstMatch
            if permission.waitForExistence(timeout: 1) { permission.buttons["Allow"].firstMatch.tap() }
            XCTAssertTrue(result.waitForExistence(timeout: 12))
            XCTAssertTrue(result.label.hasPrefix("Played on "), result.label)
            XCTAssertTrue(result.label.hasSuffix(enabled ? "Echo cancellation on." : "Echo cancellation off."), result.label)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = enabled ? "Voice settings, echo on" : "Voice settings, echo off"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        checkPreview(echo: true)
        flip(echo, above: true)
        XCTAssertEqual(value(echo), "0")
        checkPreview(echo: false)
        flip(echo, above: true)
        XCTAssertEqual(value(echo), "1")
    }

    func testScriptedExchangeShowsWordsThenCaptionAndLandsInChat() {
        let app = launch(voice: true)
        let status = startVoice(app)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the keyboard is down")
        waitUntil("his words show as he says them") { status.label == "Hearing you" && self.value(status).hasPrefix("Where is") }
        allowing(app, "the reply's sentence is the caption while it plays") {
            status.label == "Speaking" && value(status).hasPrefix("I found it")
        }
        XCTAssertTrue(text(app, beginning: "Where is the bug in the scroll handler").waitForExistence(timeout: 10),
                      "his turn is a normal message in the transcript")
        XCTAssertTrue(text(app, beginning: "This is sample mode").waitForExistence(timeout: 20),
                      "and the reply is a normal message too")
        element(app, "voice-end").tap()
    }

    func testTalkingOverTheReplyDropsTheCaption() {
        let app = launch(voice: true, ["-HMDemoVoiceBarge", "1"], slowdown: 8)
        let status = startVoice(app)
        func shows(_ label: String, _ prefix: String) -> Bool {
            app.descendants(matching: .any).matching(identifier: "voice-status").matching(NSPredicate(
                format: "label == %@ AND value BEGINSWITH %@", label, prefix)).firstMatch.exists
        }
        allowing(app, "the reply is speaking") { shows("Speaking", "I found it") }
        // The live words can give way to Sending soon between polls. Sample faster than XCTNSPredicateExpectation
        // and match the label and value in one accessibility snapshot, not across two states.
        allowing(app, "his words replace the caption", timeout: 15) {
            shows("Hearing you", "Wait")
        }
        allowing(app, "back to listening", timeout: 40) { status.label == "Listening" }
        XCTAssertFalse(value(status).contains("I found it"), "the cut-off caption is gone")
        element(app, "voice-end").tap()
    }

    func testNaturalPauseDoesNotSend() {
        let app = launch(voice: true, ["-HMDemoVoiceScenario", "pause"])
        _ = startVoice(app)
        let pending = app.descendants(matching: .any).matching(identifier: "voice-status").matching(NSPredicate(
            format: "label == %@ AND value == %@", "Sending soon", "Check the logs and")).firstMatch
        let premature = transcriptText(app, matching: NSPredicate(
            format: "label == %@ OR label == %@", "Check the logs and.", "Check the logs and"))
        waitUntil("the bar shows the hold after the first part") { pending.exists }
        XCTAssertFalse(premature.exists, "the pause hasn't sent the first part")
        let combined = transcriptText(app, matching: NSPredicate(format: "label BEGINSWITH %@", "Check the logs and look for warnings"))
        allowing(app, "one combined message arrives after speech resumes") {
            combined.exists
        }
        XCTAssertFalse(premature.exists, "the first part never becomes its own message")
        element(app, "voice-end").tap()
    }

    func testSendNowSubmitsJustTheWordsSoFar() {
        let app = launch(voice: true, ["-HMDemoVoiceScenario", "send-now"], pace: "patient")
        _ = startVoice(app)
        let pending = app.descendants(matching: .any).matching(identifier: "voice-status").matching(NSPredicate(
            format: "label == %@ AND value == %@", "Sending soon", "Check the logs and")).firstMatch
        waitUntil("the pause and its partial are visible") { pending.exists }
        let send = element(app, "voice-main")
        XCTAssertEqual(send.label, "Send now")
        let sent = transcriptText(app, matching: NSPredicate(format: "label == %@ OR label == %@", "Check the logs and.", "Check the logs and"))
        XCTAssertFalse(sent.exists)
        send.tap()
        allowing(app, "tapping sends before the held pause expires") {
            sent.exists
        }
        let remainder = transcriptText(app, matching: NSPredicate(format: "label BEGINSWITH %@", "Check the logs and look"))
        XCTAssertFalse(remainder.exists, "the unspoken remainder wasn't sent")
        element(app, "voice-end").tap()
    }

    /// The recognizer's end-of-utterance ends the turn before the hold. The scripted line pauses for 1280 ms after
    /// words that read complete, less than the Patient hold of 1800 ms, and the demo's model signals in that pause
    /// as the real one does. A send inside the pause, with no tap, can only be the end-of-utterance rule (1200 ms
    /// floor): the hold would still be running when the words go on. The second launch is the control,
    /// `-HMVoiceEOU 0`: the same line is then one message, as it was before.
    func testEndOfUtteranceSendsBeforeTheHold() {
        let first = "Check the logs today", whole = "Check the logs today and look for warnings"
        func message(_ app: XCUIApplication, _ words: String) -> XCUIElement {
            transcriptText(app, matching: NSPredicate(format: "label == %@ OR label == %@", words + ".", words))
        }
        let app = launch(voice: true, ["-HMDemoVoiceScenario", "eou"], pace: "patient")
        let status = startVoice(app)
        allowing(app, "the first part goes out in the pause, with no tap") { message(app, first).exists }
        XCTAssertFalse(message(app, whole).exists, "the hold never got to join the two parts")
        // The bar has left his words for the reply: nothing is held back waiting for the 1800 ms hold.
        allowing(app, "the reply to the early turn is spoken") { status.label == "Speaking" }
        XCTAssertFalse(value(status).hasPrefix("Check the logs"), "the bar no longer shows his words")
        XCTAssertFalse(transcriptText(app, matching: NSPredicate(format: "label CONTAINS %@", "look for warnings")).exists,
                       "the rest of the line was never said or sent")
        element(app, "voice-end").tap()
        app.terminate()

        let control = launch(voice: true, ["-HMDemoVoiceScenario", "eou", "-HMVoiceEOU", "0"], pace: "patient",
                             chat: "default/demo-new-\(UUID().uuidString)")
        _ = startVoice(control)
        allowing(control, "without the assist the pause holds and one message goes out") { message(control, whole).exists }
        XCTAssertFalse(message(control, first).exists, "the first part is never its own message")
        element(control, "voice-end").tap()
    }

    /// Drafts (contract v1.4). The demo bridge lists voice_draft_v1 and ends a voice turn's sample reply with its verdict:
    /// "Started from your draft." when the send confirmed its draft, "Drafts cancelled: N." for drafts the phone took
    /// back since the last send. First launch: one line and a pause; the draft goes out at 350 ms and the send uses it.
    /// Second launch: a pause after "Check the logs today", then the rest; that draft is cancelled when he goes on and
    /// the whole line goes as one message with a draft of its own. Third launch: the first again with the Debug flag
    /// `-HMVoiceDraft 0`, so no draft at all. Each reply shows once, and the bar shows only its usual states, ending on
    /// Listening.
    func testDraftUsedAndDraftCancelled() {
        let usual: Set<String> = ["Getting ready", "Listening", "Hearing you", "Sending soon", "Sending", "Working", "Speaking"]
        func exchange(_ scenario: String, said: String, reply notes: [String], absent: [String], flags: [String] = []) {
            let app = launch(voice: true, ["-HMDemoVoiceScenario", scenario] + flags, chat: "default/demo-new-\(UUID().uuidString)")
            let status = startVoice(app)
            var seen: [String] = []
            // The sample reply opens with "This is sample mode" and quotes his words; his own message does neither.
            func replies() -> Set<String> {
                rows(app) { label in label.contains("This is sample mode") && label.contains(said) && notes.allSatisfy(label.contains) }
            }
            allowing(app, "\(scenario): the reply comes back and the bar listens again", timeout: 45) {
                let label = status.label
                if seen.last != label { seen.append(label) }
                return label == "Listening" && !replies().isEmpty && seen.contains("Speaking")
            }
            XCTAssertEqual(replies().count, 1, "\(scenario): the reply shows once\n\(app.debugDescription)")
            XCTAssertEqual(rows(app) { $0 == said + "." || $0 == said }.count, 1, "\(scenario): his words are one message")
            for text in absent {
                XCTAssertTrue(rows(app) { $0.contains(text) }.isEmpty, "\(scenario): no \"\(text)\" anywhere")
            }
            XCTAssertTrue(Set(seen).isSubset(of: usual), "\(scenario): only the usual bar states: \(seen)")
            let hearing = seen.firstIndex(of: "Hearing you"), speaking = seen.lastIndex(of: "Speaking")
            XCTAssertTrue(hearing != nil && speaking != nil && hearing! < speaking!, "\(scenario): hearing, then speaking: \(seen)")
            element(app, "voice-end").tap()
            app.terminate()
        }
        exchange("draft", said: "Where is the bug in the scroll handler?", reply: ["Started from your draft."],
                 absent: ["Drafts cancelled"])
        exchange("draft-resume", said: "Check the logs today and look for warnings",
                 reply: ["Started from your draft.", "Drafts cancelled: 1."], absent: ["Check the logs today."])
        exchange("draft", said: "Where is the bug in the scroll handler?", reply: [],
                 absent: ["Started from your draft", "Drafts cancelled"], flags: ["-HMVoiceDraft", "0"])
    }

    /// Transcript rows, by item ID, holding an element whose label passes `test`. One snapshot; a row's nested
    /// elements that repeat its text count once, and the same words in two rows count twice.
    private func rows(_ app: XCUIApplication, _ test: (String) -> Bool) -> Set<String> {
        guard let root = try? app.snapshot() else { return [] }
        var out: Set<String> = []
        func holds(_ s: XCUIElementSnapshot) -> Bool { test(s.label) || s.children.contains(where: holds) }
        func walk(_ s: XCUIElementSnapshot) {
            for prefix in ["timeline-eager-", "timeline-"] where s.identifier.hasPrefix(prefix) {
                if holds(s) { out.insert(String(s.identifier.dropFirst(prefix.count))) }
                return
            }
            s.children.forEach(walk)
        }
        walk(root)
        return out
    }

    func testStopSpeakingByTouchKeepsTextReply() {
        let app = launch(voice: true, ["-HMDemoVoiceScenario", "stop-speaking"])
        let status = startVoice(app)
        let stop = app.buttons.matching(identifier: "voice-main").matching(NSPredicate(format: "label == %@", "Stop speaking")).firstMatch
        allowing(app, "the bar offers Stop speaking during audio") { stop.exists }
        let tail = transcriptText(app, matching: NSPredicate(format: "label CONTAINS %@", "then sign in with your Mac"))
        XCTAssertFalse(tail.exists, "the text turn is still running before the tap")
        stop.tap()
        waitUntil("the caption goes away and the microphone stays open", timeout: 3) {
            status.label == "Listening" || status.label == "Working"
        }
        XCTAssertFalse(stop.exists)
        XCTAssertTrue(tail.waitForExistence(timeout: 12), "the text reply completes after the spoken reply is cut\n\(app.debugDescription)")
        element(app, "voice-end").tap()
    }

    func testHoldToTalkSendsOnRelease() {
        let app = launch(voice: true, mode: "holdToTalk")
        let status = startVoice(app)
        waitUntil("Hold to talk starts with a closed microphone") { status.label == "Ready" }
        let hold = element(app, "voice-main")
        XCTAssertEqual(hold.label, "Start talking")
        XCTAssertFalse(element(app, "voice-mic").exists, "the hold is the only microphone control")
        let words = text(app, beginning: "Check the microphone")
        hold.press(forDuration: 0.12)
        XCTAssertFalse(words.exists, "a short press with no words sends nothing")
        XCTAssertEqual(status.label, "Ready")
        hold.press(forDuration: 2.4)
        allowing(app, "releasing sends the words and plays a reply") {
            words.exists && status.label == "Speaking"
        }
        XCTAssertEqual(hold.label, "Start talking", "the microphone is closed after release")
        element(app, "voice-end").tap()
    }

    func testEndingReturnsTheComposer() {
        let app = launch(voice: true)
        // The transcript also exposes rich-text views. Only the message box should disappear.
        let box = app.textViews["chat-composer"]
        let status = startVoice(app)
        XCTAssertFalse(box.exists, "no message box while voice mode is on")
        element(app, "voice-end").tap()
        waitUntil("the bar goes") { !status.exists }
        XCTAssertTrue(box.waitForExistence(timeout: 5), "the message box is back")
        XCTAssertTrue(element(app, "voice-mode").exists, "with the voice control in the send slot")
        // Type instead: one tap from voice mode to the keyboard.
        _ = startVoice(app)
        element(app, "voice-keyboard").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the keyboard comes up")
    }

    func testSpeechServiceDownKeepsTextChat() {
        // Exercise a second launch on the same sample chat, after the demo server has issued row IDs once.
        let earlier = launch(voice: false)
        let earlierBox = earlier.textViews["chat-composer"]
        XCTAssertTrue(earlierBox.waitForExistence(timeout: 10))
        earlierBox.tap()
        earlierBox.typeText("Check the previous launch")
        earlier.buttons["Send message"].tap()
        allowing(earlier, "the previous sample turn finishes") {
            text(earlier, beginning: "This is sample mode").exists && !earlier.buttons["Stop reply"].exists
        }
        earlier.terminate()

        let app = launch(voice: true, ["-HMDemoVoiceDown", "1"])
        let control = element(app, "voice-mode")
        XCTAssertTrue(control.waitForExistence(timeout: 20))
        control.tap()
        let notice = element(app, "voice-notice")
        XCTAssertTrue(notice.waitForExistence(timeout: 15), "the unavailable notice shows")
        XCTAssertTrue(notice.label.contains("speech service"), notice.label)
        XCTAssertFalse(element(app, "voice-status").exists, "voice mode ended")
        let box = app.textViews["chat-composer"]
        XCTAssertTrue(box.waitForExistence(timeout: 5))
        box.tap()
        let prompt = "Is the gateway up?"
        box.typeText(prompt)
        XCTAssertEqual(value(box), prompt, "the restored composer accepts the whole draft")
        let send = app.buttons["Send message"]
        XCTAssertTrue(send.isEnabled, "the draft can be sent")
        send.tap()
        let reply = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@ AND label CONTAINS %@", "This is sample mode", prompt)).firstMatch
        allowing(app, "a typed message still sends and gets its reply") { reply.exists }
        waitUntil("the typed turn finishes") { !app.buttons["Stop reply"].exists }
        XCTAssertEqual(app.state, .runningForeground, "the sample chat stays open after the reply")
    }
}
