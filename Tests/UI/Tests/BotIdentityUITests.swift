import XCTest

final class BotIdentityUITests: XCTestCase {
    private let coffee = "I take my coffee black."
    private let leaves = "I keep pressed leaves in a red scrapbook."
    private let changedByBot = "I started taking my coffee with oat milk."

    override func setUp() { continueAfterFailure = false }

    private func launch(_ extra: [String] = [], tab: String = "1", environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.example.hermesmobile")
        app.launchArguments = ["-HMDemo", "1", "-HMNoWhatsNew", "1", "-appTheme", "thermocline", "-HMTab", tab] + extra
        app.launchEnvironment = environment
        app.launch()
        return app
    }

    private func item(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func button(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func tap(_ element: XCUIElement, in app: XCUIApplication, scroll: Bool = false,
                     file: StaticString = #filePath, line: UInt = #line) {
        if scroll {
            for _ in 0..<5 where !element.isHittable { app.swipeUp() }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 10), "Missing \(element)", file: file, line: line)
        XCTAssertTrue(element.isHittable, "Not hittable: \(element)", file: file, line: line)
        element.tap()
    }

    private func openBot(_ app: XCUIApplication, _ bot: String = "Atlas") {
        let row = app.staticTexts[bot].firstMatch
        tap(row, in: app, scroll: true)
        XCTAssertTrue(app.staticTexts["identity.bot.name"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["identity.bot.name"].label, bot)
    }

    private func openSection(_ app: XCUIApplication, _ key: String) {
        let card = item(app, "identity.card." + key)
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        tap(card, in: app, scroll: true)
        let file = app.staticTexts["identity.section.file"]
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        XCTAssertEqual(file.label, ["user": "USER.md", "memory": "MEMORY.md", "personality": "SOUL.md"][key])
        XCTAssertTrue(app.buttons["identity.section.done"].isHittable)
    }

    private func input(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["identity.input"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        return field
    }

    private func findFact(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let fact = button(app, containing: text)
        for _ in 0..<5 where !fact.isHittable { app.swipeUp() }
        XCTAssertTrue(fact.waitForExistence(timeout: 10))
        return fact
    }

    func testIdentityCardsAreSquareAndStackAtAccessibilitySizes() {
        for accessible in [false, true] {
            let size = accessible ? "UICTContentSizeCategoryAccessibilityM" : "UICTContentSizeCategoryL"
            let app = launch(["-UIPreferredContentSizeCategoryName", size])
            openBot(app)
            let cards = ["user", "memory", "personality"].map { item(app, "identity.card." + $0) }
            for card in cards { XCTAssertTrue(card.waitForExistence(timeout: 10)) }
            XCTAssertTrue(cards[0].label.contains("8 entries"))
            XCTAssertTrue(cards[1].label.contains("2 entries"))
            XCTAssertTrue(cards[2].label.contains("SOUL.md"))
            XCTAssertFalse(cards[0].label.contains(coffee))
            if accessible {
                XCTAssertEqual(cards[0].frame.minX, cards[1].frame.minX, accuracy: 1)
                XCTAssertLessThan(cards[0].frame.minY, cards[1].frame.minY)
            } else {
                for card in cards {
                    XCTAssertEqual(card.frame.width, card.frame.height, accuracy: 2)
                    XCTAssertEqual(card.frame.width, cards[0].frame.width, accuracy: 2)
                    XCTAssertEqual(card.frame.minY, cards[0].frame.minY, accuracy: 1)
                }
            }
            app.terminate()
        }
    }

    func testEditFactFromChatInFourTapsIncludingSave() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline"], tab: "0")
        // The only taps: face, card, entry, check. Typing does not require a field tap or scroll.
        tap(app.buttons["chat.botPage"], in: app)                         // 1
        let card = item(app, "identity.card.user")
        tap(card, in: app)                                                // 2
        tap(button(app, containing: coffee), in: app)                     // 3
        let field = input(app)
        let check = app.buttons["identity.save"]
        XCTAssertTrue(app.navigationBars["Edit Entry"].exists)
        XCTAssertTrue(item(app, "identity.room").exists)
        XCTAssertFalse(check.isEnabled)
        XCTAssertEqual(field.value as? String, coffee)
        XCTAssertTrue((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false)
        field.typeText(" Always.")
        XCTAssertEqual(field.value as? String, coffee + " Always.", "Caret starts at the end")
        tap(check, in: app)                                               // 4
        XCTAssertTrue(button(app, containing: coffee + " Always.").waitForExistence(timeout: 10))
        XCTAssertTrue(item(app, "identity.savedNote").exists)
    }

    func testDuplicateAddIsNotAnnouncedAsASave() {
        let app = launch()
        openBot(app)
        openSection(app, "user")
        tap(app.buttons["identity.add"], in: app)
        input(app).typeText(coffee)
        tap(app.buttons["identity.save"], in: app)
        XCTAssertTrue(app.staticTexts["This entry is already there"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Changes saved"].exists)
        XCTAssertFalse(app.buttons["identity.undo"].exists)
        XCTAssertFalse(app.buttons["identity.history"].exists)
    }

    func testLongPressOffersEditAndDelete() {
        let app = launch()
        openBot(app)
        openSection(app, "user")
        let fact = findFact(coffee, in: app)
        fact.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 5))
        tap(app.buttons["Edit"], in: app)
        XCTAssertEqual(input(app).value as? String, coffee)
        tap(app.buttons["identity.cancel"], in: app)
        fact.press(forDuration: 0.8)
        tap(app.buttons["Delete"], in: app)
        XCTAssertTrue(app.staticTexts["Fact deleted"].waitForExistence(timeout: 10))
        XCTAssertFalse(fact.exists)
    }

    func testAddThenSwipeDeleteAndUndo() {
        let app = launch()
        openBot(app)
        openSection(app, "memory")
        let footer = item(app, "identity.facts.footer")
        XCTAssertTrue(footer.waitForExistence(timeout: 5))
        XCTAssertTrue(footer.label.contains("Atlas reads this when a chat starts"))
        XCTAssertTrue(footer.label.hasSuffix("of 1,300 characters used."))
        XCTAssertFalse(item(app, "identity.savedNote").exists)
        tap(app.buttons["identity.add"], in: app)
        let added = "The sketchbook is in the green bag."
        input(app).typeText(added)
        tap(app.buttons["identity.save"], in: app)
        let row = findFact(added, in: app)
        row.swipeLeft()
        let delete = app.buttons["Delete"]
        if delete.exists { delete.tap() }
        XCTAssertTrue(app.staticTexts["Fact deleted"].waitForExistence(timeout: 10))
        XCTAssertFalse(row.exists)
        tap(app.buttons["identity.undo"], in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(item(app, "identity.savedNote").waitForNonExistence(timeout: 12))
        tap(app.buttons["identity.history"], in: app)
        tap(app.buttons["identity.history.undo"], in: app)
        XCTAssertTrue(row.waitForNonExistence(timeout: 10))
    }

    func testLongPersonalityPreservesExactTextThroughTypingPasteAndUndo() throws {
        let pasteURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "IdentityPaste", withExtension: "txt"))
        let fixture = try Data(contentsOf: pasteURL)
        let paste = try XCTUnwrap(String(data: fixture, encoding: .utf8))
        let app = launch(["-HMDemoLongPersonality", "1"],
                         environment: ["HM_TEST_IDENTITY_PASTE_BASE64": fixture.base64EncodedString()])
        openBot(app)
        openSection(app, "personality")
        let edit = app.buttons["identity.personality.edit"]
        tap(edit, in: app)
        var field = input(app)
        let original = (field.value as? String) ?? ""
        XCTAssertEqual(original.count, 15_000)
        XCTAssertTrue(original.hasPrefix("# Field Guide"))
        XCTAssertTrue(app.navigationBars["SOUL.md"].exists)

        let pasteButton = app.buttons["Paste fixture"]
        let pasted = Data((original + paste).utf8)
        tap(pasteButton, in: app)
        assertText(pasted, in: field)
        tap(app.buttons["Undo typing"], in: app)
        assertText(Data(original.utf8), in: field)
        tap(pasteButton, in: app)
        assertText(pasted, in: field)
        field.typeText(" A sketch.")
        let expected = Data((original + paste + " A sketch.").utf8)
        XCTAssertEqual(Data(((field.value as? String) ?? "").utf8), expected, "Typing stays after the styled heading and paste")
        tap(app.buttons["identity.save"], in: app)
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        XCTAssertTrue(item(app, "identity.personality.text").exists)

        tap(edit, in: app)
        field = input(app)
        XCTAssertEqual(Data(((field.value as? String) ?? "").utf8), expected, "Read back the saved bytes")
        tap(app.buttons["identity.cancel"], in: app)
        tap(app.buttons["identity.history"], in: app)
        tap(app.buttons["identity.history.undo"], in: app)
        tap(edit, in: app)
        XCTAssertEqual(Data(((input(app).value as? String) ?? "").utf8), Data(original.utf8))
    }

    private func assertText(_ bytes: Data, in field: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let matches = NSPredicate { _, _ in Data(((field.value as? String) ?? "").utf8) == bytes }
        let wait = XCTNSPredicateExpectation(predicate: matches, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 8), .completed, "Expected exact UTF-8", file: file, line: line)
    }

    func testDiscardPromptKeepsDraftUntilConfirmed() {
        let app = launch()
        openBot(app)
        openSection(app, "memory")
        tap(app.buttons["identity.add"], in: app)
        let field = input(app)
        field.typeText("Not saved")
        let cancel = app.buttons["identity.cancel"]
        tap(cancel, in: app)
        let alert = app.alerts["Discard your changes?"]
        tap(alert.buttons["Keep Editing"], in: app)
        XCTAssertEqual(field.value as? String, "Not saved")
        tap(cancel, in: app)
        tap(alert.buttons["Discard"], in: app)
        XCTAssertFalse(button(app, containing: "Not saved").exists)
        XCTAssertTrue(app.navigationBars["Memory"].exists)
    }

    func testConflictKeepsMineAndAddsItWithoutReplacingTheirs() {
        let app = launch(["-HMDemoIdentityConflict", "1"])
        openBot(app)
        openSection(app, "user")
        tap(button(app, containing: coffee), in: app)
        input(app).typeText(" On weekdays.")
        tap(app.buttons["identity.save"], in: app)
        XCTAssertTrue(app.staticTexts["The bot changed this while you were editing."].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[changedByBot].exists)
        XCTAssertTrue(app.staticTexts[coffee + " On weekdays."].exists)
        tap(app.buttons["identity.saveMine"], in: app)
        XCTAssertTrue(button(app, containing: changedByBot).waitForExistence(timeout: 10))
        _ = findFact(coffee + " On weekdays.", in: app)
    }

    func testTwoBotsKeepSeparateFactsAndHaveSearchOnlyWhenNeeded() {
        let app = launch()
        openBot(app)
        openSection(app, "user")
        XCTAssertTrue(button(app, containing: coffee).waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["identity.search"].exists)
        XCTAssertFalse(button(app, containing: leaves).exists)
        tap(app.buttons["identity.section.done"], in: app)
        app.navigationBars.buttons.firstMatch.tap()
        openBot(app, "Research")
        openSection(app, "user")
        XCTAssertTrue(button(app, containing: leaves).waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["identity.search"].exists)
        XCTAssertFalse(button(app, containing: coffee).exists)
        tap(app.buttons["identity.section.done"], in: app)
        openSection(app, "memory")
        let footer = item(app, "identity.facts.footer")
        XCTAssertTrue(footer.waitForExistence(timeout: 5))
        XCTAssertTrue(footer.label.hasPrefix("This store is off."))
        XCTAssertTrue(app.buttons["identity.add"].isEnabled)
    }

    func testChatAvatarOpensBotWhileModelControlStillWorks() {
        let app = launch(["-HMOpenChat", "default/demo-thermocline"], tab: "0")
        let avatar = app.buttons["chat.botPage"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 20))
        let composer = app.textViews["chat-composer"]
        tap(composer, in: app)
        composer.typeText("A draft")
        tap(avatar, in: app)
        XCTAssertTrue(app.staticTexts["identity.bot.name"].waitForExistence(timeout: 10))
        XCTAssertTrue(item(app, "identity.card.user").waitForExistence(timeout: 10))
        tap(app.buttons["identity.bot.close"], in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        composer.typeText(" stays.")
        XCTAssertEqual(composer.value as? String, "A draft stays.")
        let runtime = app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Opus")).firstMatch
        tap(runtime, in: app)
        XCTAssertTrue(item(app, "contextSummary").waitForExistence(timeout: 10))
    }

    /// Opt-in: the host captures the idle simulator framebuffer at each checkpoint.
    func testCaptureIdentityScreens() throws {
        let rawPath = ProcessInfo.processInfo.environment["HM_IDENTITY_SHOTS"]
        try XCTSkipUnless(rawPath != nil, "run by Tests/UI/capture-identity.py")
        let handoff = URL(fileURLWithPath: try XCTUnwrap(rawPath), isDirectory: true)
        let modeFilter = ProcessInfo.processInfo.environment["HM_IDENTITY_SHOT_MODES"] ?? "accessibility,light,dark"
        let conflictOnly = ProcessInfo.processInfo.environment["HM_IDENTITY_CONFLICT_ONLY"] == "1"
        let detailsOnly = ProcessInfo.processInfo.environment["HM_IDENTITY_DETAILS_ONLY"] == "1"
        func checkpoint(_ name: String) throws {
            let ready = handoff.appendingPathComponent(name + ".ready")
            let done = handoff.appendingPathComponent(name + ".done")
            let fallback = handoff.appendingPathComponent(name + ".fallback")
            let png = handoff.appendingPathComponent(name + ".png")
            try Data().write(to: ready, options: .atomic)
            let files = FileManager.default
            let deadline = Date().addingTimeInterval(20)
            while !files.fileExists(atPath: done.path), Date() < deadline {
                if files.fileExists(atPath: fallback.path), !files.fileExists(atPath: png.path) {
                    try XCUIScreen.main.screenshot().pngRepresentation.write(to: png, options: .atomic)
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.10))
            }
            XCTAssertTrue(files.fileExists(atPath: done.path), "Host didn't capture \(name)")
        }
        for mode in modeFilter.split(separator: ",").map(String.init) {
            func shot(_ screen: String) throws { try checkpoint(mode + "--" + screen) }
            let size = mode == "accessibility" ? "UICTContentSizeCategoryAccessibilityM" : "UICTContentSizeCategoryL"
            let appearance = ["-appMode", mode == "dark" ? "dark" : "light", "-HMDemoIdentityConflict", "1",
                              "-UIPreferredContentSizeCategoryName", size]
            func capturePersonality(_ app: XCUIApplication) throws {
                openSection(app, "personality")
                XCTAssertTrue(item(app, "identity.personality.text").waitForExistence(timeout: 10))
                try shot("personality-read")
                tap(app.buttons["identity.personality.edit"], in: app)
                _ = input(app)
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
                try shot("personality-edit")
                tap(app.buttons["identity.cancel"], in: app)
                tap(app.buttons["identity.section.done"], in: app)
            }
            func captureFooter(_ app: XCUIApplication) throws {
                let footer = item(app, "identity.facts.footer")
                let bottom = app.frame.maxY - 16
                for _ in 0..<6 {
                    if footer.exists, footer.isHittable, footer.frame.maxY <= bottom { break }
                    app.swipeUp()
                }
                XCTAssertTrue(footer.isHittable && footer.frame.maxY <= bottom)
                try shot("list-end")
            }
            if detailsOnly {
                let app = launch(appearance)
                openBot(app)
                openSection(app, "user")
                try captureFooter(app)
                tap(app.buttons["identity.section.done"], in: app)
                try capturePersonality(app)
                app.terminate()
                continue
            }
            if !conflictOnly {
                let chat = launch(appearance + ["-HMOpenChat", "default/demo-thermocline"], tab: "0")
                tap(chat.buttons["chat.botPage"], in: chat)
                XCTAssertTrue(item(chat, "identity.card.user").waitForExistence(timeout: 10))
                try shot("agent-page")
                chat.terminate()
            }
            let app = launch(appearance)
            openBot(app)
            XCTAssertTrue(item(app, "identity.card.user").waitForExistence(timeout: 10))
            if !conflictOnly {
                try shot("bot-page")
                openSection(app, "memory")
                try shot("memory-list")
                tap(app.buttons["identity.section.done"], in: app)
            }
            openSection(app, "user")
            if !conflictOnly {
                try captureFooter(app)
                let fact = button(app, containing: coffee)
                for _ in 0..<5 where !fact.isHittable { app.swipeDown() }
                XCTAssertTrue(fact.isHittable)
                fact.press(forDuration: 0.8)
                XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 5))
                try shot("long-press")
                tap(app.buttons["Edit"], in: app)
                let field = input(app)
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
                try shot("edit-entry")
                field.typeText(" " + String(repeating: "abcdefghijklmnopqrstuvwxyz ", count: 8))
                XCTAssertTrue(item(app, "identity.overLimit").exists)
                XCTAssertFalse(app.buttons["identity.save"].isEnabled)
                try shot("over-limit")
                tap(app.buttons["identity.cancel"], in: app)
                tap(app.alerts.buttons["Discard"], in: app)
                XCTAssertTrue(app.buttons["identity.cancel"].waitForNonExistence(timeout: 6))
            }
            tap(button(app, containing: coffee), in: app)
            input(app).typeText(" On weekdays.")
            tap(app.buttons["identity.save"], in: app)
            XCTAssertTrue(app.staticTexts["The bot changed this while you were editing."].waitForExistence(timeout: 10))
            try shot("conflict")
            if conflictOnly { app.terminate(); continue }
            tap(app.buttons["identity.useTheirs"], in: app, scroll: true)
            tap(app.buttons["identity.section.done"], in: app)
            try capturePersonality(app)
            app.navigationBars.buttons.firstMatch.tap()
            openBot(app, "Research")
            openSection(app, "memory")
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "No facts yet")).firstMatch.waitForExistence(timeout: 10))
            try shot("empty")
            app.terminate()
        }
    }
}
