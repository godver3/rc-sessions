import XCTest

/// Drives the app against a running helper. Needs RCS_SERVER / RCS_TOKEN passed through
/// TEST_RUNNER_RCS_SERVER / TEST_RUNNER_RCS_TOKEN; screenshots go to RCS_SHOTS (default /tmp/rcs).
final class RCSessionsUITests: XCTestCase {
    private var app: XCUIApplication!
    private let env = ProcessInfo.processInfo.environment

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["RCS_SERVER"] = env["RCS_SERVER"] ?? "http://localhost:4748"
        app.launchEnvironment["RCS_TOKEN"] = env["RCS_TOKEN"] ?? ""
        app.launchEnvironment["RCS_RESET"] = "1"
        app.launch()
    }

    private func shot(_ name: String) {
        let dir = env["RCS_SHOTS"] ?? "/tmp/rcs"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }

    func testListGroupsByFolder() {
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        shot("list")
        // Collapse the first folder and check it stays collapsed after a relaunch.
        let header = app.staticTexts["~"]
        if header.exists {
            header.tap()
            shot("collapsed")
            app.terminate(); app.launch()
            XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
            shot("collapsed-relaunch")
            app.staticTexts["~"].tap()
        }
    }

    func testTapStoppedSessionOffersResume() {
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let stopped = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Not running'")).firstMatch
        guard stopped.waitForExistence(timeout: 5) else { return }
        stopped.tap()
        XCTAssertTrue(app.buttons["Resume with Remote Control"].waitForExistence(timeout: 5))
        shot("resume-dialog")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()  // iOS 27 hides Cancel; tap outside
    }

    /// Starts a real Remote Control session on the Mac. Only runs when RCS_CREATE_FOLDER is set.
    func testCreateSession() throws {
        guard let folder = env["RCS_CREATE_FOLDER"] else { throw XCTSkip("RCS_CREATE_FOLDER not set") }
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(folder)
        let plus = app.buttons["New session in \(folder)"]
        XCTAssertTrue(plus.waitForExistence(timeout: 10))
        plus.tap()
        let name = app.textFields["Name (optional)"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("RC Sessions UI test")
        shot("new-session")
        app.buttons["Start"].tap()
        // With no Claude app in the simulator the link falls back to Safari.
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 90))
        shot("opened-link")
    }

    func testHidingSessionsAndFolders() {
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let rows = app.collectionViews.firstMatch.cells

        // Swipe-hide one session; the "hidden" row appears and brings it back.
        let first = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Dev server ports'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.swipeLeft()
        app.buttons["Hide"].firstMatch.tap()
        XCTAssertFalse(first.waitForExistence(timeout: 2))
        shot("hidden-one")

        // Batch select: two sessions, hide both.
        app.buttons["View options"].firstMatch.tap()
        app.buttons["Select sessions"].tap()
        XCTAssertTrue(app.buttons["Select all"].firstMatch.waitForExistence(timeout: 5))
        rows.element(boundBy: 1).tap()
        rows.element(boundBy: 2).tap()
        shot("batch-select")
        app.buttons["Hide"].firstMatch.tap()
        shot("batch-hidden")

        // The "~" folder stays even with its sessions hidden; hide the folder explicitly.
        XCTAssertTrue(app.buttons["New session in ~"].exists)
        app.buttons["~ options"].tap()
        app.buttons["Hide folder"].tap()
        XCTAssertFalse(app.buttons["New session in ~"].waitForExistence(timeout: 2))
        shot("folder-hidden")

        // Reveal everything hidden, then unhide the folder.
        let reveal = app.buttons.containing(NSPredicate(format: "label CONTAINS 'hidden'")).firstMatch
        while !reveal.isHittable { app.swipeUp() }
        reveal.tap()
        while !app.buttons["~ options"].isHittable { app.swipeDown() }
        shot("show-hidden")
        app.buttons["~ options"].tap()
        app.buttons["Unhide folder"].tap()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 5))
    }

    /// Uses a running helper-started session named by RCS_CHAT_TITLE; sends a message from the native view.
    func testNativeChat() throws {
        guard let title = env["RCS_CHAT_TITLE"] else { throw XCTSkip("RCS_CHAT_TITLE not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))

        // A read-only session first.
        let other = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Dev server ports'")).firstMatch
        if other.waitForExistence(timeout: 5) {
            other.tap()
            sleep(3)
            shot("native-readonly")
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }

        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let field = app.textViews["Message"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Reply with only the word nativeview.")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["nativeview"].waitForExistence(timeout: 90))
        shot("native-chat")
    }

    /// Opens a session with images (RCS_IMAGE_TITLE) in the native view and taps one.
    func testNativeImages() throws {
        guard let title = env["RCS_IMAGE_TITLE"] else { throw XCTSkip("RCS_IMAGE_TITLE not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        sleep(6)
        var image = app.descendants(matching: .any).matching(identifier: "chat-image").firstMatch
        var tries = 0
        while !(image.exists && image.isHittable) && tries < 10 {
            // Start at the bottom: nudge up first (the newest image can sit behind the bottom bar).
            if tries < 2 { app.swipeUp() } else { app.swipeDown() }
            sleep(1); tries += 1
            image = app.descendants(matching: .any).matching(identifier: "chat-image").firstMatch
        }
        shot("native-images")
        XCTAssertTrue(image.isHittable)
        image.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
        sleep(1)
        shot("image-viewer")
        app.buttons["Close"].tap()
    }

    /// Scrolls up through an image-heavy session and checks the view holds still while images load.
    func testScrollPositionHolds() throws {
        guard let title = env["RCS_IMAGE_TITLE"] else { throw XCTSkip("RCS_IMAGE_TITLE not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        sleep(5)
        for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        sleep(1)
        // Pick a text element in the middle of the screen as the reference point.
        let mid = app.frame.midY
        let texts = app.staticTexts.allElementsBoundByIndex.filter { $0.exists && $0.isHittable && abs($0.frame.midY - mid) < 250 && !$0.label.isEmpty }
        guard let ref = texts.first else { return XCTFail("no reference text") }
        let label = ref.label, before = ref.frame.minY
        shot("scroll-before")
        sleep(10) // images load, transcript and list polls run
        let after = app.staticTexts[label].firstMatch.frame.minY
        shot("scroll-after")
        XCTAssertEqual(before, after, accuracy: 2, "view moved from \(before) to \(after)")
    }

    // MARK: Questions and permission prompts (need running helper-started sessions)

    private func sendToSession(title: String, text: String) throws {
        // Find the session id from the helper, then type into it, as the app would.
        let base = env["RCS_SERVER"] ?? "http://localhost:4748", token = env["RCS_TOKEN"] ?? ""
        func request(_ path: String, body: [String: String]? = nil) throws -> Data {
            var req = URLRequest(url: URL(string: base + path)!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONEncoder().encode(body)
            }
            var out: Data?
            let done = expectation(description: path)
            URLSession.shared.dataTask(with: req) { d, _, _ in out = d; done.fulfill() }.resume()
            wait(for: [done], timeout: 30)
            return out ?? Data()
        }
        let listing = try JSONSerialization.jsonObject(with: try request("/api/sessions")) as! [String: Any]
        let sessions = (listing["folders"] as! [[String: Any]]).flatMap { $0["sessions"] as! [[String: Any]] }
        guard let id = sessions.first(where: { ($0["title"] as? String) == title })?["id"] as? String else {
            throw XCTSkip("No session titled \(title)")
        }
        _ = try request("/api/sessions/\(id)/input", body: ["text": text])
    }

    private func openNative(_ title: String) {
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
    }

    func testAnswerQuestion() throws {
        guard let title = env["RCS_QUESTION_TITLE"] else { throw XCTSkip("RCS_QUESTION_TITLE not set") }
        openNative(title)
        try sendToSession(title: title, text: "UI test: call AskUserQuestion once with two questions: (1) header \"Colour\", question \"Which colour?\", options Red, Green, Blue, single select; (2) header \"Size\", question \"Which sizes?\", options Small, Medium, Large, multiSelect true. Then reply with only the answers, as: ANSWERS colour=<colour> sizes=<sizes>.")
        XCTAssertTrue(app.staticTexts["Claude is asking"].waitForExistence(timeout: 90))
        shot("question-card")
        app.buttons["Blue"].tap()
        XCTAssertTrue(app.buttons["Small"].waitForExistence(timeout: 5))
        app.buttons["Small"].tap()
        app.buttons["Large"].tap()
        shot("question-card-2")
        app.buttons["Submit answers"].tap()
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'ANSWERS colour=Blue'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 90))
        XCTAssertTrue(reply.label.contains("Small") && reply.label.contains("Large"), reply.label)
        XCTAssertFalse(app.staticTexts["Claude is asking"].exists)
        shot("question-answered")
    }

    func testAnswerPermission() throws {
        guard let title = env["RCS_PERMISSION_TITLE"] else { throw XCTSkip("RCS_PERMISSION_TITLE not set") }
        let marker = "/tmp/rcs-perm-ui-\(Int(Date().timeIntervalSince1970))"
        openNative(title)
        try sendToSession(title: title, text: "UI test: run exactly this Bash command and nothing else: touch \(marker) . Then say PERMISSION-DONE.")
        XCTAssertTrue(app.staticTexts["Claude wants to use Bash"].waitForExistence(timeout: 90))
        shot("permission-card")
        app.buttons["Allow"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'PERMISSION-DONE'")).firstMatch.waitForExistence(timeout: 90))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
        shot("permission-allowed")
    }

    /// A waiting session with no hook record (RCS_MENU_TITLE): answered from the menu read off its terminal.
    func testTerminalMenu() throws {
        guard let title = env["RCS_MENU_TITLE"] else { throw XCTSkip("RCS_MENU_TITLE not set") }
        openNative(title)
        XCTAssertTrue(app.staticTexts["Claude is waiting for you"].waitForExistence(timeout: 30))
        shot("menu-card")
        func option(_ label: String) -> XCUIElement {
            app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@ OR label CONTAINS %@", label, ", \(label)")).firstMatch
        }
        option("3").tap() // Blue
        XCTAssertTrue(app.staticTexts["Which sizes?"].waitForExistence(timeout: 15))
        app.buttons.containing(NSPredicate(format: "label CONTAINS 'Small'")).firstMatch.tap()
        sleep(2)
        app.buttons.containing(NSPredicate(format: "label CONTAINS 'Large'")).firstMatch.tap()
        sleep(2)
        shot("menu-multi")
        app.buttons["Next ⇥"].tap()
        let submit = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Submit answers'")).firstMatch
        XCTAssertTrue(submit.waitForExistence(timeout: 15))
        shot("menu-review")
        submit.tap()
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'ANSWERS colour=Blue'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 90))
        XCTAssertTrue(reply.label.contains("Small") && reply.label.contains("Large"), reply.label)
        shot("menu-answered")
    }

    /// A re-asked question with previews and no hook record (RCS_PREVIEW_TITLE): the card comes from
    /// the transcript and shows the chosen option's preview.
    func testQuestionWithPreviews() throws {
        guard let title = env["RCS_PREVIEW_TITLE"] else { throw XCTSkip("RCS_PREVIEW_TITLE not set") }
        openNative(title)
        XCTAssertTrue(app.staticTexts["Claude is asking"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'TITLE: PLAIN'")).firstMatch.waitForExistence(timeout: 5))
        shot("preview-card")
        app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Fancy'")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'FANCY'")).firstMatch.waitForExistence(timeout: 5))
        shot("preview-fancy")
        app.buttons["Next"].tap()
        app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'No'")).firstMatch.tap()
        app.buttons["Submit answers"].tap()
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'ANSWERS title=Fancy'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 90))
        XCTAssertTrue(reply.label.contains("footer=No"), reply.label)
        shot("preview-answered")
    }

    func testUnread() {
        app.terminate()
        app.launchEnvironment["RCS_UNREAD_TEST"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["New"].waitForExistence(timeout: 20))
        let newButton = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Show ' AND label ENDSWITH 'unread sessions'")).firstMatch
        XCTAssertTrue(newButton.waitForExistence(timeout: 10))
        let before = Int(newButton.label.components(separatedBy: " ")[1]) ?? 0
        XCTAssertGreaterThan(before, 0)
        // The New folder sits at the top and can be switched off and on.
        XCTAssertTrue(app.staticTexts["New"].waitForExistence(timeout: 5))
        shot("unread-list")
        app.buttons["View options"].tap()
        app.descendants(matching: .any).matching(identifier: "Show New folder").firstMatch.tap()
        XCTAssertFalse(app.staticTexts["New"].waitForExistence(timeout: 2))
        app.buttons["View options"].tap()
        app.descendants(matching: .any).matching(identifier: "Show New folder").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["New"].waitForExistence(timeout: 5))
        newButton.tap()
        XCTAssertTrue(app.buttons["Show all sessions"].waitForExistence(timeout: 5))
        shot("unread-only")

        // Mark the first unread one as read with a swipe; the count drops by one.
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Unread'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.swipeRight()
        app.buttons["Read"].firstMatch.tap()
        sleep(1)
        app.buttons["Show all sessions"].tap()
        let after = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Show ' AND label ENDSWITH 'unread sessions'")).firstMatch
        XCTAssertTrue(after.waitForExistence(timeout: 5))
        XCTAssertEqual(Int(after.label.components(separatedBy: " ")[1]), before - 1)
        shot("unread-after")
    }

    /// Pastes an image into the composer of a helper-started session (RCS_IMAGE_SESSION_TITLE) and
    /// checks Claude can read it.
    func testPasteScreenshot() throws {
        guard let title = env["RCS_IMAGE_SESSION_TITLE"] else { throw XCTSkip("RCS_IMAGE_SESSION_TITLE not set") }
        // A recognisable image on the clipboard.
        let size = CGSize(width: 600, height: 300)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 120), .foregroundColor: UIColor.black]
            ("PASTE 42" as NSString).draw(at: CGPoint(x: 20, y: 80), withAttributes: attrs)
        }
        UIPasteboard.general.image = image

        openNative(title)
        let field = app.textViews["Message"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeKey("v", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "attachment-thumb").firstMatch.waitForExistence(timeout: 10))
        field.typeText("UI test: what number is written in the attached image? Reply with only: NUMBER=<n>")
        shot("paste-composer")
        app.buttons["Send"].tap()
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'NUMBER=42'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 90))
        shot("paste-answered")
    }

    /// A notification for a session (RCS_NOTIFY_SESSION_ID / RCS_NOTIFY_TITLE) shows while the app is in
    /// the background, and tapping it opens that chat.
    func testNotificationOpensChat() throws {
        guard let id = env["RCS_NOTIFY_SESSION_ID"], let title = env["RCS_NOTIFY_TITLE"] else { throw XCTSkip("RCS_NOTIFY_* not set") }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launchEnvironment["RCS_TEST_NOTIFY_SESSION"] = id
        app.launchEnvironment["RCS_TEST_NOTIFY_TITLE"] = title
        app.launch()
        // First run: allow notifications.
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        XCUIDevice.shared.press(.home)
        let banner = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 30))
        shot("notification-banner")
        banner.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 15))
        shot("notification-opened")
    }

    /// Opens a session (RCS_COMPACT_TITLE) and scrolls to its "Conversation compacted" marker.
    func testCompactionMarker() throws {
        guard let title = env["RCS_COMPACT_TITLE"] else { throw XCTSkip("RCS_COMPACT_TITLE not set") }
        openNative(title)
        let marker = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Conversation compacted'")).firstMatch
        // The chat opens at the bottom; look there first, then scroll back through earlier messages.
        var tries = 0
        while !marker.waitForExistence(timeout: tries == 0 ? 8 : 1) && tries < 25 { app.swipeDown(); tries += 1 }
        XCTAssertTrue(marker.exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'continued from a previous conversation'")).firstMatch.exists)
        shot("compaction-marker")
    }

    /// Opens chats (RCS_SCROLL_TITLES, separated by "|") a couple of times each and checks they land
    /// at the bottom: the last message ends just above the bottom bar, not hidden under it and not
    /// floating above blank space.
    func testOpensAtBottom() throws {
        guard let titles = env["RCS_SCROLL_TITLES"]?.split(separator: "|").map(String.init) else { throw XCTSkip("RCS_SCROLL_TITLES not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        for title in titles {
            for attempt in 1...2 {
                let search = app.searchFields.firstMatch
                search.tap()
                let existing = (search.value as? String) ?? ""
                if !existing.isEmpty && existing != search.placeholderValue {
                    search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
                }
                search.typeText(title)
                let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 10))
                row.tap()
                let last = app.descendants(matching: .any).matching(identifier: "last-item").firstMatch
                XCTAssertTrue(last.waitForExistence(timeout: 15))
                sleep(3) // images load, rows settle
                // Top of the bottom bar: the composer, or the read-only notice.
                let candidates = [app.textViews["Message"],
                                  app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Read-only'")).firstMatch]
                let barTop = candidates.filter(\.exists).map { $0.frame.minY }.min() ?? app.windows.firstMatch.frame.maxY
                let gap = barTop - last.frame.maxY
                shot("bottom-\(title.prefix(12))-\(attempt)")
                XCTAssertTrue(gap > -10 && gap < 90, "\(title) #\(attempt): last message ends \(gap)pt above the bottom bar")
                app.navigationBars.buttons.element(boundBy: 0).tap()
            }
        }
    }

    /// A working session (RCS_RUNNING_TITLE) shows in the Running folder at the top, which can be
    /// switched off and on.
    func testRunningFolder() throws {
        guard let title = env["RCS_RUNNING_TITLE"] else { throw XCTSkip("RCS_RUNNING_TITLE not set") }
        let header = app.descendants(matching: .any).matching(identifier: "pinned-Running").firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 30))
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertLessThan(row.frame.minY, app.windows.firstMatch.frame.midY, "running session should be near the top")
        shot("running-folder")
        app.buttons["View options"].tap()
        app.descendants(matching: .any).matching(identifier: "Show Running folder").firstMatch.tap()
        XCTAssertFalse(header.waitForExistence(timeout: 3))
        app.buttons["View options"].tap()
        app.descendants(matching: .any).matching(identifier: "Show Running folder").firstMatch.tap()
        XCTAssertTrue(header.waitForExistence(timeout: 5))
    }

    /// With a helper-started session working (RCS_RUNNING_TITLE): a message sent meanwhile shows as
    /// "Sending…" until the transcript has it, and Stop interrupts the work.
    func testStopAndQueuedMessage() throws {
        guard let title = env["RCS_RUNNING_TITLE"] else { throw XCTSkip("RCS_RUNNING_TITLE not set") }
        openNative(title)
        let stop = app.buttons["Stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 20), "Stop should show while Claude works")
        let field = app.textViews["Message"]
        field.tap()
        field.typeText("UI test: queued while working. When you get to this, reply with only: QUEUED-OK")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "outgoing-message").firstMatch.waitForExistence(timeout: 3))
        shot("outbox-sending")
        app.swipeDown(velocity: .slow) // dismiss keyboard so Stop is reachable
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        stop.tap()
        XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: 30), "Send should come back once the work stops")
        shot("after-stop")
    }

    /// Stop interrupts a turn in progress (RCS_STOP_TITLE: a session busy writing a long reply).
    func testStop() throws {
        guard let title = env["RCS_STOP_TITLE"] else { throw XCTSkip("RCS_STOP_TITLE not set") }
        openNative(title)
        let stop = app.buttons["Stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 20), "Stop should show while Claude works")
        shot("stop-visible")
        stop.tap()
        XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: 20), "Send should come back once the turn stops")
        shot("stop-done")
    }

    /// A message sent mid-run (session RCS_MIDRUN_TITLE) shows in the chat with its caption.
    func testMidRunMessageShown() throws {
        guard let title = env["RCS_MIDRUN_TITLE"] else { throw XCTSkip("RCS_MIDRUN_TITLE not set") }
        openNative(title)
        let note = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'MID-RUN NOTE'")).firstMatch
        var tries = 0
        while !note.waitForExistence(timeout: tries == 0 ? 8 : 1) && tries < 10 { app.swipeDown(); tries += 1 }
        XCTAssertTrue(note.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Sent while Claude was working'")).firstMatch.exists)
        shot("midrun-message")
    }

    /// Background-task notifications (session RCS_EVENTS_TITLE) show as grey notes, not as your messages.
    func testTaskNotificationsAsNotes() throws {
        guard let title = env["RCS_EVENTS_TITLE"] else { throw XCTSkip("RCS_EVENTS_TITLE not set") }
        openNative(title)
        let note = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Background task:'")).firstMatch
        var tries = 0
        while !note.waitForExistence(timeout: tries == 0 ? 8 : 1) && tries < 15 { app.swipeDown(); tries += 1 }
        XCTAssertTrue(note.exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '<task-notification>'")).firstMatch.exists)
        shot("task-notification-note")
    }

    /// Usage sheet, the model pickers, and switching a running session's model. The switch needs
    /// RCS_MODEL_TITLE: an idle helper-started session that's fine to change.
    func testModelsAndUsage() throws {
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        app.buttons["View options"].tap()
        app.buttons["Usage"].tap()
        XCTAssertTrue(app.staticTexts["Current session"].waitForExistence(timeout: 40))
        XCTAssertTrue(app.staticTexts["Current week (all models)"].exists)
        shot("usage")
        app.buttons["Done"].tap()

        app.buttons["New session in ~"].tap()
        let picker = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Model'")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        XCTAssertTrue(app.buttons["Sonnet 5.5"].waitForExistence(timeout: 5))
        shot("new-session-models")
        app.buttons["Sonnet 5.5"].tap()
        let effortPicker = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Effort'")).firstMatch
        XCTAssertTrue(effortPicker.exists)
        effortPicker.tap()
        XCTAssertTrue(app.buttons["Xhigh"].waitForExistence(timeout: 5))
        app.buttons["Xhigh"].tap()
        shot("new-session-sonnet")
        app.buttons["Cancel"].tap()

        guard let title = env["RCS_MODEL_TITLE"] else { throw XCTSkip("RCS_MODEL_TITLE not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.textViews["Message"].waitForExistence(timeout: 10))
        sleep(2)
        app.buttons["Session options"].tap()
        let model = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Model'")).firstMatch
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        shot("chat-options-model")
        model.tap()
        XCTAssertTrue(app.buttons["Opus 5.5"].waitForExistence(timeout: 5))
        shot("chat-model-menu")
        app.buttons["Opus 5.5"].tap()
        XCTAssertTrue(app.staticTexts["Model set to Opus 5.5 for this session"].waitForExistence(timeout: 20))
        shot("chat-model-switched")

        sleep(6)   // the Mac's session status catches up
        app.buttons["Session options"].tap()
        let effort = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Effort'")).firstMatch
        XCTAssertTrue(effort.waitForExistence(timeout: 5))
        effort.tap()
        XCTAssertTrue(app.buttons["High"].waitForExistence(timeout: 5))
        shot("chat-effort-menu")
        app.buttons["High"].tap()
        XCTAssertTrue(app.staticTexts["Effort set to high for this session"].waitForExistence(timeout: 20))
        shot("chat-effort-set")
    }

    /// Opens RCS_DIALOG_TITLE (a session showing a terminal dialog) and checks its hint buttons.
    /// Looks only; it doesn't press anything.
    func testDialogHintButtons() throws {
        guard let title = env["RCS_DIALOG_TITLE"] else { throw XCTSkip("RCS_DIALOG_TITLE not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.buttons["Continue (Enter)"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Cancel (Esc)"].exists)
        shot("dialog-buttons")
    }

    /// Needs a session that has ended its turn with a background command still running.
    func testStopBackground() throws {
        guard let title = env["RCS_BG_TITLE"] else { throw XCTSkip("RCS_BG_TITLE not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.staticTexts["Background task"].waitForExistence(timeout: 10))
        row.tap()
        app.buttons["Session options"].tap()
        let stop = app.buttons["Stop background tasks"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        shot("stop-background-menu")
        stop.tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: row.staticTexts["Background task"])
        waitForExpectations(timeout: 30)
        shot("stop-background-after")
    }

    func testPinChat() throws {
        guard let title = env["RCS_PIN_TITLE"] else { throw XCTSkip("RCS_PIN_TITLE not set") }
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 1.0)
        app.buttons["Pin"].tap()
        // Pinned (like Running and New) shows when not searching.
        search.buttons["Clear text"].tap()
        let header = app.buttons["pinned-Pinned"]
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        shot("pinned")
        // Unpin from the Pinned section's own row (the first match is now at the top).
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.press(forDuration: 1.0)
        app.buttons["Unpin"].tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: header)
        waitForExpectations(timeout: 5)
    }

    /// Needs a note on the Mac titled RCS_NOTE_TITLE.
    func testNotesList() throws {
        guard let title = env["RCS_NOTE_TITLE"] else { throw XCTSkip("RCS_NOTE_TITLE not set") }
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        app.buttons["View options"].tap()
        app.buttons["Notifications"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10))
        shot("notes")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Notifications'")).firstMatch.waitForExistence(timeout: 5))
    }

    /// Needs a session titled RCS_CODE_TITLE whose reply is a code block.
    func testCodeBlockCopy() throws {
        guard let title = env["RCS_CODE_TITLE"] else { throw XCTSkip("RCS_CODE_TITLE not set") }
        app.terminate()
        app.launchEnvironment["RCS_OPEN_MODE"] = "native"
        app.launch()
        XCTAssertTrue(app.buttons["New session in ~"].waitForExistence(timeout: 20))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText(title)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let copy = app.buttons["Copy code"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 15))
        copy.tap()
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 2))
        shot("code-copied")
    }
}
