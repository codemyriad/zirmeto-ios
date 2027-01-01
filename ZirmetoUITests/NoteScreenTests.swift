import XCTest

/// The Note screen end to end on the seeded fixture note "A quieter kind of productivity": three passages of Alex and
/// Sam over 24 s of audio.
final class NoteScreenTests: XCTestCase {
    private static let fixture = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"

    @MainActor private func open(seed: String = "library", _ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", seed, "--open-fixture", Self.fixture] + arguments
        app.launchAndWait()
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 15))
        return app
    }

    @MainActor private func header(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(name), at")).firstMatch
    }

    @MainActor private func wait(_ predicate: String, _ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        element.wait(until: NSPredicate(format: predicate), within: timeout)
    }

    /// One element per paragraph and one per speaker header, not one per word; the header names the speaker and its
    /// time, and opens Name a speaker.
    @MainActor func testEachTurnIsOneElementWithAHeaderThatNamesTheSpeaker() {
        let app = open()
        let turns = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "turn-"))
        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(app.links.count, 0, "no stop per word: the words are not links to VoiceOver")
        XCTAssertEqual(turns.element(boundBy: 0).label,
                       "What if being productive meant paying closer attention, rather than doing more?")
        let alex = header(app, "Alex")
        XCTAssertEqual(alex.label, "Alex, at 0 seconds")
        XCTAssertTrue(header(app, "Sam").exists)
        XCTAssertGreaterThanOrEqual(alex.frame.height, 44 - 0.001, "a 44 pt target, read through a floating-point transform")
        let inlineSpeakers = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "headerSpeaker-"))
        XCTAssertEqual(inlineSpeakers.count, 2, "both speakers have individual header actions")
        XCTAssertTrue(app.buttons["headerSpeaker-alex"].isHittable)
        XCTAssertTrue(app.buttons["headerSpeaker-sam"].isHittable)
        alex.tap()
        XCTAssertTrue(app.textFields["speakerNameField"].waitForExistence(within: 5), "the header opens Name a speaker")
    }

    @MainActor func testAnInlineHeaderNameOpensNamingForThatSpeaker() {
        let app = open()
        let sam = app.buttons["headerSpeaker-sam"]
        XCTAssertTrue(sam.waitForExistence(within: 5))
        sam.tap()
        let name = app.textFields["speakerNameField"]
        XCTAssertTrue(name.waitForExistence(within: 5))
        XCTAssertTrue(name.waitForValue("Sam"), "the inline name opens its own speaker")
    }

    @MainActor func testCompactTitleFollowsTheHeaderOutOfAndBackIntoView() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "long", "--open-fixture",
                               "11111111-1111-1111-1111-111111111111"]
        app.launchAndWait()
        let title = app.staticTexts["noteTitle"]
        let compact = app.staticTexts["noteCompactTitle"]
        XCTAssertTrue(title.waitForExistence(within: 15))
        XCTAssertTrue(poll(within: uiWaitFloor) { title.isHittable && !compact.exists },
                      "the full header initially supplies the title")
        XCTAssertTrue(app.scroll(attempts: 8) { compact.exists && compact.isHittable && !title.isHittable })
        XCTAssertEqual(compact.label, "Three hour workshop")
        XCTAssertTrue(app.scroll(up: false, attempts: 8) { title.isHittable && !compact.exists },
                      "returning to the header removes the compact title")
        XCTAssertTrue(app.buttons["headerSpeaker-alex"].isHittable)
        XCTAssertTrue(app.buttons["headerSpeaker-sam"].isHittable)
    }

    /// The title hands off just beyond the navigation bar, rather than a viewport swipe later.
    @MainActor func testCompactTitleAppearsJustPastTheNavigationBarAndHidesTheOriginalFromAccessibility() {
        checkCompactTitleAtNavigationBoundary()
    }

    @MainActor func testIPadCompactTitleAppearsJustPastTheNavigationBarAndHidesTheOriginalFromAccessibility() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the iPad reading column")
        checkCompactTitleAtNavigationBoundary()
    }

    @MainActor private func checkCompactTitleAtNavigationBoundary() {
        let app = openLongMeeting()
        let title = app.staticTexts["noteTitle"]
        let boundary = app.navigationBars.allElementsBoundByIndex.map(\.frame.maxY).max() ?? 0
        let delta = title.frame.maxY - boundary + 8
        XCTAssertGreaterThan(delta, 0)
        let compact = app.staticTexts["noteCompactTitle"]
        // A pan consumes touch-recognition travel (different on iOS 18). Correct only while some
        // title pixels remain below the bar; a covered title without a compact replacement must fail.
        for _ in 0..<4 {
            guard !compact.exists, title.exists else { break }
            let remaining = title.frame.maxY - boundary
            guard remaining > 0 else { break }
            dragReading(app, by: max(24, remaining + 8))
        }
        assertSingleMeetingTitle(app, below: boundary, compact: true)

        for _ in 0..<8 {
            if title.exists, title.isHittable, title.frame.maxY > boundary, !compact.exists { break }
            dragReading(app, by: -max(delta + 24, 48))
        }
        assertSingleMeetingTitle(app, below: boundary, compact: false)
    }

    /// Find changes the scroll inset even without a new gesture; its opaque background must not cover the only title.
    @MainActor func testFindKeepsOneAccessibleTitleAcrossItsInsetAndGentleScrolling() {
        checkFindTitleAcrossInsetsAndScrolling()
    }

    @MainActor func testIPadFindKeepsOneAccessibleTitleAcrossItsInsetAndGentleScrolling() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the iPad reading column")
        checkFindTitleAcrossInsetsAndScrolling()
    }

    @MainActor private func checkFindTitleAcrossInsetsAndScrolling() {
        let app = openLongMeeting()
        let title = app.staticTexts["noteTitle"]
        let navBottom = app.navigationBars.allElementsBoundByIndex.map(\.frame.maxY).max() ?? 0
        let gentleDelta = max(0, title.frame.maxY - navBottom - 16)
        if gentleDelta > 0 { dragReading(app, by: gentleDelta) }
        app.buttons["searchTranscript"].tap()
        let close = app.buttons["Close search"]
        XCTAssertTrue(close.waitForExistence(within: uiWaitFloor))
        let findBottom = close.frame.maxY + 8 // the Find bar's opaque bottom padding
        assertSingleMeetingTitle(app, below: findBottom)

        // If opening Find preserved the header, move only far enough to cover its last eight points.
        let afterOpen = app.staticTexts["noteTitle"]
        let findDelta = afterOpen.exists ? max(24, afterOpen.frame.maxY - findBottom + 8) : 24
        dragReading(app, by: findDelta)
        assertSingleMeetingTitle(app, below: findBottom, compact: true)

        // Focusing Find can move the scroll offset independently of the user's drag. Return until the
        // actual header is exposed, checking before each gesture rather than assuming the inverse distance.
        let estimatedReturn = max(gentleDelta + findDelta + findBottom - navBottom + 32, 48)
        for _ in 0..<8 {
            let returnedTitle = app.staticTexts["noteTitle"]
            if returnedTitle.exists && returnedTitle.isHittable && returnedTitle.frame.maxY > findBottom
                && !app.staticTexts["noteCompactTitle"].exists { break }
            dragReading(app, by: -estimatedReturn)
        }
        assertSingleMeetingTitle(app, below: findBottom, compact: false)
        close.tap()
        XCTAssertTrue(app.textFields["transcriptSearch"].waitForNonExistence(within: uiWaitFloor))
        assertSingleMeetingTitle(app, below: navBottom, compact: false)
    }

    @MainActor private func openLongMeeting() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "long", "--open-fixture",
                               "11111111-1111-1111-1111-111111111111"]
        app.launchAndWait()
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: uiWaitFloor))
        return app
    }

    /// Slow, measured drags avoid fling across the obscured-title interval. Completion is the actual scroll-idle event.
    @MainActor private func dragReading(_ app: XCUIApplication, by delta: CGFloat,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let completed = app.staticTexts["uiTestState-readingScrollCompleted"]
        XCTAssertTrue(completed.waitForExistence(within: uiWaitFloor), file: file, line: line)
        let scroll = app.scrollViews["noteReadingScroll"]
        guard scroll.waitForExistence(within: uiWaitFloor) else {
            XCTFail("the reading scroll view must exist", file: file, line: line)
            return
        }
        var remaining = max(24, abs(delta)) * (delta >= 0 ? 1 : -1)
        while abs(remaining) > 0.001 {
            let frame = scroll.frame
            let close = app.buttons["Close search"]
            let navBottom = app.navigationBars.allElementsBoundByIndex.map(\.frame.maxY).max() ?? frame.minY
            let top = max(frame.minY, close.exists ? close.frame.maxY + 8 : navBottom) + 8
            let keyboard = app.keyboards.firstMatch
            let player = app.descendants(matching: .any).matching(identifier: "playbackBar").firstMatch
            var bottom = frame.maxY
            if keyboard.exists { bottom = min(bottom, keyboard.frame.minY) }
            if player.exists { bottom = min(bottom, player.frame.minY) }
            bottom -= 8
            let capacity = bottom - top
            guard capacity >= 24 else {
                XCTFail("a 24 pt reading drag must fit above the player and keyboard", file: file, line: line)
                return
            }
            // Split a long return into spatially bounded gestures; every endpoint remains in the reading viewport.
            let segments = ceil(abs(remaining) / capacity)
            let distance = remaining / segments
            guard abs(distance) >= 24 else {
                XCTFail("every bounded reading gesture must clear the 24 pt recognition distance", file: file, line: line)
                return
            }
            let centerY = (top + bottom) / 2
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX, dy: centerY + distance / 2))
            let end = start.withOffset(CGVector(dx: 0, dy: -distance))
            let before = completed.value as? String
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            guard poll(within: uiWaitFloor, { (completed.value as? String) != before }) else {
                XCTFail("the measured drag must reach scroll idle", file: file, line: line)
                return
            }
            remaining -= distance
        }
    }

    @MainActor private func assertSingleMeetingTitle(_ app: XCUIApplication, below boundary: CGFloat,
                                                    compact expectedCompact: Bool? = nil,
                                                    file: StaticString = #filePath, line: UInt = #line) {
        let title = app.staticTexts["noteTitle"]
        let compact = app.staticTexts["noteCompactTitle"]
        let accessibleTitles = app.staticTexts.matching(NSPredicate(
            format: "identifier == 'noteTitle' OR identifier == 'noteCompactTitle'"))
        let coherent = poll(within: uiWaitFloor) {
            guard accessibleTitles.count == 1 else { return false }
            if let expectedCompact, compact.exists != expectedCompact { return false }
            if compact.exists {
                return compact.isHittable && !title.exists && compact.label == "Three hour workshop"
            }
            return title.exists && title.isHittable && title.frame.maxY > boundary
        }
        if !coherent {
            let state = app.staticTexts["uiTestState-meetingTitleGeometry"].value as? String ?? "no geometry"
            print("Title visibility: \(state); expected compact=\(String(describing: expectedCompact)); title=\(title.exists ? String(describing: title.frame) : "absent"); compact=\(compact.exists); boundary=\(boundary)")
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "Title visibility failure"
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertTrue(coherent, "exactly one accessible meeting title remains visible above the transcript", file: file, line: line)
    }

    // ports: ScreenBehaviourTest#aWordTapAsksToPlayFromThatWord
    @MainActor func testAWordTapPlaysFromThere() {
        let app = open()
        let play = app.buttons["playButton"]
        XCTAssertTrue(play.waitForExistence(within: 5))
        let third = app.descendants(matching: .any)["turn-w2"]
        XCTAssertTrue(third.waitForExistence(within: 5))
        third.tap()
        XCTAssertTrue(wait("label == 'Pause'", play), "a word tap plays")
        let seek = app.staticTexts["uiTestState-playbackSeekTarget"]
        XCTAssertTrue(seek.waitForValue("14.0"), "the player sought to the tapped passage's exact start")
    }

    // ports: ScreenBehaviourTest#aDragDuringPlaybackPausesFollowingAndShowsTheChip
    // ports: ScreenBehaviourTest#aDragWithPlaybackPausedLeavesFollowingOn
    @MainActor func testADragDuringPlaybackShowsFollowPlaybackAndTheChipResumesIt() {
        // This test needs an actual scroll gesture: at the default phone size the short fixture can fit after
        // fonts settle. AX1 makes it overflow on a phone while keeping the second turn reachable; iPad needs AX5.
        let category = UIDevice.current.userInterfaceIdiom == .pad
            ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryAccessibilityM"
        let app = open(["-UIPreferredContentSizeCategoryName", category])
        let chip = app.buttons["followPlayback"]
        let transcript = app.descendants(matching: .any)["turn-w0"]
        XCTAssertTrue(transcript.waitForExistence(within: 5))
        let scroll = app.staticTexts["uiTestState-readingScrollCompleted"]
        XCTAssertTrue(scroll.waitForExistence(within: 15))
        let before = scroll.value as? String
        let last = app.descendants(matching: .any)["turn-w2"]
        XCTAssertGreaterThan(last.frame.maxY, app.scrollViews.firstMatch.frame.maxY, "the fixture overflows before the drag")
        transcript.swipeUp()
        XCTAssertTrue(poll(within: uiWaitFloor) { (scroll.value as? String) != before }, "the drag finished")
        XCTAssertTrue((scroll.value as? String)?.hasSuffix(":true") == true, "paused: a drag leaves following on")
        XCTAssertFalse(chip.exists, "paused: no Follow playback chip after the drag finishes")
        let play = app.buttons["playButton"]
        play.tap()
        XCTAssertTrue(play.wait(until: NSPredicate(format: "label == 'Pause' AND value == 'Playing'"), within: 3))
        // Playing scrolls the transcript back to the active word; the drag comes once that scroll has stopped.
        let second = app.descendants(matching: .any)["turn-w1"]
        var frame = CGRect.null
        XCTAssertTrue(poll(within: uiWaitFloor) { defer { frame = second.frame }; return second.frame == frame })
        second.swipeDown()
        XCTAssertTrue(chip.waitForExistence(within: 3), "a drag during playback pauses following")
        chip.tap()
        XCTAssertTrue(wait("exists == false", chip), "the chip resumes following")
    }

    /// "1 of N", next and previous wrap, "No matches", Close search.
    @MainActor func testInNoteSearchCountsAndWraps() {
        let app = open()
        app.buttons["searchTranscript"].tap()
        let field = app.textFields["transcriptSearch"]
        XCTAssertTrue(field.waitForExistence(within: 5))
        field.typeText("no")
        let counter = app.staticTexts["searchCounter"]
        XCTAssertTrue(counter.waitForExistence(within: 5))
        XCTAssertEqual(counter.label, "1 of 3")
        app.buttons["Next match"].tap()
        XCTAssertEqual(counter.label, "2 of 3")
        app.buttons["Next match"].tap()
        app.buttons["Next match"].tap()
        XCTAssertEqual(counter.label, "1 of 3", "next wraps around")
        app.buttons["Previous match"].tap()
        XCTAssertEqual(counter.label, "3 of 3", "previous wraps around")
        XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "turn-")).count, 3,
                       "paragraphs without a match stay")
        field.typeText("zzz")
        XCTAssertTrue(wait("label == 'No matches'", counter))
        app.buttons["Close search"].tap()
        XCTAssertTrue(wait("exists == false", field))
    }

    // ports: NoteViewModelTest#aJobRowMakesTheSealedTranscriptReadOnly
    /// The processing seed runs a job that never ends, so Transcribe again queues the fixture behind it.
    @MainActor func testAQueuedNoteKeepsItsTranscriptButCannotBeRenamed() {
        let app = open(seed: "processing", DeviceUnderTest.workingSpeech)
        app.buttons["Share and more"].tap()
        app.buttons["transcribeAgain"].tapWhenSettled()
        XCTAssertTrue(app.staticTexts["Queued"].waitForExistence(within: 10))
        XCTAssertTrue(app.descendants(matching: .any)["turn-w0"].exists, "the transcript stays under the card")
        header(app, "Alex").tap()
        let alert = app.alerts["Wait until transcription finishes"]
        XCTAssertTrue(alert.waitForExistence(within: 5))
        alert.buttons["Close"].tap()
        XCTAssertFalse(app.textFields["speakerNameField"].exists, "no Name sheet")
        app.buttons["Share and more"].tap()
        let remove = app.collectionViews.buttons["Remove from queue"]
        XCTAssertTrue(remove.waitForExistence(within: 3), "no Transcribe again while queued")
        XCTAssertFalse(app.collectionViews.buttons["transcribeAgain"].exists)
        remove.tap()
        XCTAssertTrue(wait("exists == false", app.staticTexts["Queued"], timeout: 10))
    }

    /// The Queued card counts the queued notes before this one; the running job is not counted.
    @MainActor func testTheQueuedCardCountsTheNotesAheadOfIt() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "processing"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        // The seed's job runs first, so the notes queued below wait behind it.
        let running = app.buttons.matching(NSPredicate(format: "identifier == 'noteRow' AND label BEGINSWITH %@",
                                                       "Weekly planning call")).firstMatch
        XCTAssertTrue(running.wait(until: NSPredicate(format: "label CONTAINS ', transcribing'"), within: 15))
        let fixture = app.buttons.matching(NSPredicate(format: "identifier == 'noteRow' AND label BEGINSWITH %@",
                                                       "A quieter kind of productivity")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(within: 5))
        fixture.tap()
        app.buttons["Share and more"].tap()
        app.buttons["transcribeAgain"].tapWhenSettled()
        let ahead = app.staticTexts["queuedAhead"]
        XCTAssertTrue(ahead.waitForExistence(within: 10))
        XCTAssertEqual(ahead.label, "Starts after the current transcription.")

        app.navigationBars.buttons["Back to all meetings"].tap()
        let walk = app.scrolledLibraryRow("Thoughts from the morning walk")
        walk.tap()
        let transcribe = app.buttons["Transcribe"].firstMatch
        XCTAssertTrue(transcribe.waitForExistence(within: 5))
        transcribe.tap()
        XCTAssertTrue(ahead.wait(until: NSPredicate(format: "label == '1 ahead of this note.'"), within: 10))
    }

    /// The back button reads "Back to all meetings" to VoiceOver, stays arrow-only and does not shift when the title
    /// appears on scroll.
    @MainActor func testTheBackButtonSaysBackToAllMeetings() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "long",
                               "--open-fixture", "11111111-1111-1111-1111-111111111111"]
        app.launchAndWait()
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 15))
        let back = app.navigationBars.buttons["Back to all meetings"]
        guard back.waitForExistence(within: 5) else {
            XCTFail("Expected 'Back to all meetings' back button")
            return
        }
        let topFrame = back.frame
        let compact = app.staticTexts["noteCompactTitle"]
        XCTAssertTrue(app.scroll(attempts: 8) {
            compact.exists && compact.isHittable && !app.staticTexts["noteTitle"].isHittable
        })
        XCTAssertEqual(back.frame.minX, topFrame.minX, accuracy: 1)
        XCTAssertEqual(back.frame.width, topFrame.width, accuracy: 1)
        // Arrow-only round button (width ~= height, never a wide "All meetings" pill).
        XCTAssertLessThan(topFrame.width, 60)
        back.tap()
        XCTAssertTrue(app.textFields["librarySearch"].waitForExistence(within: 5))
    }

    // ports: NoteViewModelTest#searchFromTheLibraryIsPrefilledAndStepsThroughMatches
    /// A note opened from a Library search opens with its search filled in, scrolled to the first match, here the
    /// last of 60 paragraphs.
    @MainActor func testANoteOpenedFromALibrarySearchScrollsToTheFirstMatch() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "long"]
        app.launchAndWait()
        let search = app.textFields["librarySearch"]
        XCTAssertTrue(search.waitForExistence(within: 15))
        search.tap()
        search.typeText("lighthouse")
        // The search answers a moment after the last keystroke; the workshop was on the screen before it did.
        XCTAssertTrue(app.staticTexts["Silent memo"].waitForNonExistence(within: 5), "the search has answered")
        let row = app.staticTexts["Three hour workshop"]
        XCTAssertTrue(row.waitForExistence(within: 5))
        row.tap()
        let counter = app.staticTexts["searchCounter"]
        XCTAssertTrue(counter.waitForExistence(within: 10))
        XCTAssertEqual(counter.label, "1 of 1")
        XCTAssertEqual(app.textFields["transcriptSearch"].value as? String, "lighthouse")
        let match = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "We end the day at the lighthouse."))
            .firstMatch
        XCTAssertTrue(match.waitForExistence(within: 5))
        XCTAssertTrue(wait("hittable == true", match), "the match is on screen")
    }

    // ports: ScreenBehaviourTest#aDocumentWithNoWordsSaysSo
    @MainActor func testANoteTranscribedToNoWordsSaysSo() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "long", "--open-fixture",
                               "22222222-2222-2222-2222-222222222222"]
        app.launchAndWait()
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 15))
        XCTAssertTrue(app.descendants(matching: .any)["noSpeech"].waitForExistence(within: 5))
    }

    // ports: NoteOverlaysBehaviourTest#renameConfirmsTheNewTitle
    /// The title can be renamed while the transcript is read-only.
    @MainActor func testAQueuedNoteCanStillBeRenamed() {
        let app = open(seed: "processing", DeviceUnderTest.workingSpeech)
        app.buttons["Share and more"].tap()
        app.buttons["transcribeAgain"].tapWhenSettled()
        XCTAssertTrue(app.staticTexts["Queued"].waitForExistence(within: 10))
        app.buttons["Share and more"].tap()
        app.collectionViews.buttons["Rename"].tapWhenSettled()
        let field = app.textFields["renameField"]
        XCTAssertTrue(field.waitForExistence(within: 5))
        field.tap()
        field.clearAndType("Supplier call")
        app.buttons["Save"].tap()
        XCTAssertTrue(wait("label == 'Supplier call'", app.staticTexts["noteTitle"]))
    }

    // ports: ModelDownloadFlowTest (Cancel in the transcribing details sheet's download banner)
    /// The job's model download shows its part in the details sheet, and Cancel stops the job: the sheet closes and
    /// the note is audio only again. Without Apple speech the downloaded speech model is Parakeet's.
    @MainActor func testCancelInTheCardsDownloadStopsTheJob() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "processing", "--model-downloading",
                               "--open-fixture", "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"] + DeviceUnderTest.downloadedSpeech
        app.launchAndWait()
        let details = app.buttons["transcribingDetails"]
        XCTAssertTrue(details.waitForExistence(within: 15))
        details.tap()
        let banner = app.descendants(matching: .any)["banner.DL_DOWNLOADING"]
        XCTAssertTrue(banner.waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["Downloading speech recognition — 46%"].exists)
        banner.buttons["Cancel"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["transcribingDetailsSheet"].waitForNonExistence(within: 10))
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(within: 10), "the note is audio only again")
    }

    // ports: ScreenBehaviourTest#newDraftTextKeepsTheProgressCardInView
    /// New draft text scrolls the end of the draft into view below the pinned status strip; a scroll up stops that, and
    /// stopping and resuming keeps the held-away scroll position.
    @MainActor func testTheDraftFollowsItsEndBelowTheFixedCard() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "processing", "--draft-growing",
                               "--open-fixture", "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        app.appendDraft(sentences: 24)
        // The draft's header and its paragraphs carry the section's identifier; the last one ends it.
        let parts = app.descendants(matching: .any).matching(identifier: "draftTranscript")
        XCTAssertTrue(parts.firstMatch.waitForExistence(within: 15))
        var draft: XCUIElement { parts.element(boundBy: parts.count - 1) }
        XCTAssertTrue(poll(within: 15) { app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Sentence 24 ")).firstMatch.exists },
                      "the requested draft arrived; parts: \(parts.allElementsBoundByIndex.map { $0.label })")
        let window = app.windows.firstMatch.frame
        let stop = app.buttons["transcribingStop"]
        // The draft outgrows the screen; its end stays in view and so does the pinned status strip.
        XCTAssertTrue(poll(within: 30) { draft.frame.height > window.height / 2 && draft.frame.maxY <= window.maxY + 1 },
                      "the end of the draft follows the new text")
        XCTAssertTrue(stop.isHittable, "the status strip stays fixed above the draft")
        XCTAssertTrue(app.descendants(matching: .any)["transcribingScrolledDivider"].exists,
                      "scrolled draft shows the 1 pt divider beneath the pinned strip")

        draft.swipeDown()
        XCTAssertTrue(poll(within: 15) { draft.frame.maxY > window.maxY + 100 })
        let follow = app.staticTexts["uiTestState-draftFollow"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=false"),
                      "the user's scroll ended with automatic following paused")
        let endBeforeAppend = draft.frame.maxY
        app.appendDraft(sentences: 2)
        XCTAssertTrue(poll(within: 15) { app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Sentence 26 ")).firstMatch.exists },
                      "new text arrived after the drag; parts: \(parts.allElementsBoundByIndex.map { $0.label })")
        XCTAssertTrue(poll(within: 15) { draft.frame.maxY > endBeforeAppend + 1 },
                      "the rendered draft grew below its previous end")
        XCTAssertGreaterThan(draft.frame.maxY, window.maxY + 100, "after a scroll up, new text does not scroll")
        XCTAssertTrue(stop.isHittable)

        // Stopping and resuming keeps the shared scroll container and its held-away position.
        stop.tap()
        let resume = app.buttons["Resume"]
        XCTAssertTrue(resume.waitForExistence(within: 10))
        XCTAssertGreaterThan(draft.frame.maxY, window.maxY + 100, "paused draft preserves the held-away scroll position")
        resume.tap()
        XCTAssertTrue(stop.waitForExistence(within: 10))
        XCTAssertEqual(follow.value as? String, "scrolling=false,following=false")
        XCTAssertGreaterThan(draft.frame.maxY, window.maxY + 100, "resumed draft stays where the reader left it")
    }

    /// The note screen's Rename is the Library's dialog: Save waits for a change, and a blank title says why.
    @MainActor func testRenameFollowsTheLibrarysRule() {
        let app = open()
        app.buttons["Share and more"].tap()
        app.collectionViews.buttons["Rename"].tapWhenSettled()
        let field = app.textFields["renameField"]
        XCTAssertTrue(field.waitForExistence(within: 5))
        XCTAssertFalse(app.buttons["Save"].isEnabled, "an unchanged title is not saved")
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        field.clearAndType(" ")
        XCTAssertTrue(app.staticTexts["Enter a title."].waitForExistence(within: 3))
        XCTAssertFalse(app.buttons["Save"].isEnabled)
    }

    // ports: SheetBehaviourTest#aPlainNoteDisablesTextExportAndHasNoDocumentInfo
    @MainActor func testAPlainNotesMenuHasNoDocumentInfoAndCannotExportText() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed-test-data", "--open-fixture",
                               "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 15))
        app.buttons["Share and more"].tap()
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(within: 3))
        XCTAssertFalse(app.buttons["Document info"].exists)
        app.buttons["Export"].tapWhenSettled()
        let audio = app.buttons["exportChoice-zirmetoFile"]
        XCTAssertTrue(audio.waitForExistence(within: 15), "an own recording exports a Zirmeto file")
        XCTAssertTrue(audio.isSelected)
        XCTAssertFalse(app.buttons["exportChoice-markdown"].exists)
        XCTAssertFalse(app.buttons["exportMoreFormats"].exists)
        XCTAssertFalse(app.buttons["exportChoice-json"].exists)
        app.buttons["exportConfirm"].tapWhenSettled()
        closeShareSheet(app)
    }

    @MainActor func testDocumentInfoShowsTheNotesFacts() {
        let app = open()
        app.buttons["Share and more"].tap()
        app.buttons["Document info"].tapWhenSettled()
        XCTAssertTrue(app.navigationBars["Document info"].waitForExistence(within: 5))
        XCTAssertTrue(app.staticTexts["00:24"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(wait("exists == false", app.navigationBars["Document info"]))
    }

    /// The plain note's banner says what it is and offers Transcribe; the subtitle shows outside reading mode.
    @MainActor func testAPlainNoteShowsItsBannerAndSubtitle() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed-test-data", "--open-fixture",
                               "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["Plain audio"].exists)
        XCTAssertTrue(app.staticTexts["No transcript yet."].exists)
        let subtitle = app.staticTexts["noteSubtitle"].label
        XCTAssertTrue(subtitle.hasPrefix("Yesterday, 9:41") && subtitle.hasSuffix("AM · 00:24"), subtitle)
        XCTAssertTrue(app.buttons["Transcribe"].exists)
        XCTAssertFalse(app.buttons["searchTranscript"].exists, "no search without a transcript")
        XCTAssertFalse(app.buttons["Dismiss"].exists, "Plain audio has no close, as in Android's catalogue")
    }

    // ports: TranscribingPhase1Test#detailsSheetStepsStatsAndStopLifecycle
    @MainActor func testTranscribingDetailsSheetShowsProgressStepsStatsAndClosesWhenStopped() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "processing", "--open-fixture",
                               "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        let details = app.buttons["transcribingDetails"]
        XCTAssertTrue(details.waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["uiTestState-transcribingAudioDone"].waitForValue("29:53 of 48:13"))
        // Scroll back to the start of the draft so the un-scrolled state can be verified.
        let parts = app.descendants(matching: .any).matching(identifier: "draftTranscript")
        let header = app.staticTexts["Transcript so far"]
        XCTAssertTrue(parts.element(boundBy: parts.count - 1).scroll(up: false, attempts: 3) { header.exists && header.isHittable })
        XCTAssertFalse(app.descendants(matching: .any)["transcribingScrolledDivider"].exists,
                       "no divider while the draft rests at the top")

        details.tap()
        let sheet = app.descendants(matching: .any)["transcribingDetailsSheet"]
        XCTAssertTrue(sheet.waitForExistence(within: 5))
        XCTAssertEqual(app.staticTexts["transcribingDetailsPercent"].label, "52%")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'audioDoneStat' AND label CONTAINS %@",
                                                                           "29:53 of 48:13")).firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["wordsSoFarStat"].exists)
        let wordsStep = app.descendants(matching: .any)["Step 3 of 5: Words"]
        XCTAssertEqual(wordsStep.value as? String, "in progress")
        let speakersStep = app.descendants(matching: .any)["Step 4 of 5: Speakers & matching"]
        XCTAssertEqual(speakersStep.value as? String, "not started")

        let sheetStop = app.buttons["transcribingDetailsStop"]
        XCTAssertEqual(sheetStop.label, "Stop and keep progress")
        sheetStop.tap()
        XCTAssertTrue(sheet.waitForNonExistence(within: 10), "stopping closes the details sheet once the job pauses")
        let resume = app.buttons["Resume"]
        XCTAssertTrue(resume.waitForExistence(within: 10))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "agenda")).firstMatch.exists,
                      "checkpoint draft words stay visible while paused")
        resume.tap()
        XCTAssertTrue(details.waitForExistence(within: 10))
        XCTAssertFalse(sheet.exists, "resuming does not reopen a dismissed details sheet")
    }

    // ports: TranscribingPhase1Test#compactSpeakerSuggestionInLiveDraft
    @MainActor func testCompactSpeakerSuggestionInLiveDraftNamesWithSeparateTargets() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "processing", "--draft-speaker-suggestion",
                               "--open-fixture", "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.buttons["transcribingDetails"].waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["uiTestState-transcribingAudioDone"].waitForValue("29:53 of 48:13"))

        let yes = app.buttons["suggestionYes"]
        let no = app.buttons["suggestionNo"]
        XCTAssertTrue(yes.waitForExistence(within: 10))
        XCTAssertTrue(no.exists)
        XCTAssertEqual(no.label, "Not Sam Rivera")
        XCTAssertEqual(yes.label, "Yes, Sam Rivera")
        XCTAssertGreaterThanOrEqual(no.frame.width, 44 - 0.001)
        XCTAssertGreaterThanOrEqual(no.frame.height, 44 - 0.001)
        XCTAssertGreaterThanOrEqual(yes.frame.width, 44 - 0.001)
        XCTAssertGreaterThanOrEqual(yes.frame.height, 44 - 0.001)
        XCTAssertFalse(no.frame.intersects(yes.frame), "No and Yes are separate 44 pt targets")

        yes.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sam Rivera, at")).firstMatch
            .waitForExistence(within: 5), "Yes names the speaker in the live draft")
        XCTAssertTrue(yes.waitForNonExistence(within: 5))
    }

    // ports: TranscribingPhase1Test#frenchLargeFontLayout
    @MainActor func testTranscribingStripAndDetailsSheetAdaptInFrenchAtLargestDynamicType() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-testing", "--reset-test-data", "--seed", "processing", "--draft-speaker-suggestion",
            "--open-fixture", "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
            "-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ] + DeviceUnderTest.workingSpeech
        app.launchAndWait(fresh: true)
        let details = app.buttons["transcribingDetails"]
        let stop = app.buttons["transcribingStop"]
        XCTAssertTrue(details.waitForExistence(within: 15))
        XCTAssertTrue(details.label.hasPrefix("Transcription · "), details.label)
        XCTAssertEqual(stop.label, "Arrêter et garder la progression")
        XCTAssertGreaterThanOrEqual(details.frame.height, 44 - 0.001)
        XCTAssertGreaterThanOrEqual(stop.frame.width, 44 - 0.001)
        XCTAssertGreaterThanOrEqual(stop.frame.height, 44 - 0.001)
        XCTAssertFalse(details.frame.intersects(stop.frame))

        details.tap()
        let sheet = app.descendants(matching: .any)["transcribingDetailsSheet"]
        XCTAssertTrue(sheet.waitForExistence(within: 5))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@",
                                                                           "Intervenants et reconnaissance")).firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["audioDoneStat"].exists)
    }

    @MainActor func testUnifiedRecordingHeaderTapToRenameAndMarkMoment() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "recording"]
        app.launchAndWait()
        XCTAssertTrue(app.buttons["recordButton"].waitForExistence(within: 15))
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["pauseResumeRecording"].waitForEnabled(within: 15))
        XCTAssertTrue(app.staticTexts["recordingTimer"].exists)
        let title = app.staticTexts["noteTitle"]
        XCTAssertTrue(title.waitForExistence(within: 5))

        title.tap()
        let field = app.textFields["renameField"]
        XCTAssertTrue(field.waitForExistence(within: 5))
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        field.clearAndType("Unified standup")
        app.buttons["Save"].tap()
        XCTAssertTrue(poll(within: 5) { title.label == "Unified standup" }, "tap-to-rename updates recording header")

        let mark = app.buttons["markMomentButton"]
        XCTAssertTrue(mark.waitForEnabled(within: 5))
        mark.tap()
        XCTAssertTrue(app.otherElements["bookmarksSection"].waitForExistence(within: 5),
                      "BookmarksSection shows live marked moments during Recording")

        app.buttons["stopRecording"].tap()
        XCTAssertTrue(app.buttons["playButton"].waitForEnabled(within: 15), "Stop transitions seamlessly to Completed")
        XCTAssertEqual(app.staticTexts["noteTitle"].label, "Unified standup", "renamed title persists across Stop")
    }

    @MainActor func testTranscribingSupportsSearchAndFollowLivePill() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "processing", "--draft-growing",
                               "--open-fixture", "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        app.appendDraft(sentences: 24)
        let parts = app.descendants(matching: .any).matching(identifier: "draftTranscript")
        XCTAssertTrue(parts.firstMatch.waitForExistence(within: 15))
        var draft: XCUIElement { parts.element(boundBy: parts.count - 1) }
        XCTAssertTrue(poll(within: 15) {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Sentence 24 ")).firstMatch.exists
        })

        // Search on words transcribed so far.
        let search = app.buttons["searchTranscript"]
        XCTAssertTrue(search.waitForExistence(within: 5), "in-meeting Search is available during Transcribing")
        search.tap()
        let query = app.textFields["transcriptSearch"]
        XCTAssertTrue(query.waitForExistence(within: 5))
        XCTAssertTrue(wait("hasKeyboardFocus == true", query))
        query.typeText("Sentence 10")
        XCTAssertTrue(query.waitForValue("Sentence 10"))
        let counter = app.staticTexts["searchCounter"]
        XCTAssertTrue(wait("label == '1 of 1'", counter))

        // A shorter query must find sentences 1 and 10–19. Re-entering the last digit narrows it again.
        query.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(query.waitForValue("Sentence 1"))
        XCTAssertTrue(wait("label == '1 of 11'", counter))
        query.typeText("0")
        XCTAssertTrue(query.waitForValue("Sentence 10"))
        XCTAssertTrue(wait("label == '1 of 1'", counter))
        app.buttons["Close search"].tap()
        XCTAssertTrue(query.waitForNonExistence(within: 5))

        // Scroll up to reveal Follow live pill, then tap it to resume following.
        draft.swipeDown()
        let follow = app.staticTexts["uiTestState-draftFollow"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=false"))
        let followLive = app.buttons["followLive"]
        XCTAssertTrue(followLive.waitForExistence(within: 5), "Follow live pill shows when scrolled up")
        followLive.tapWhenSettled()
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))
        XCTAssertTrue(followLive.waitForNonExistence(within: 5))
    }

    @MainActor func testUnifiedMeetingScrollContinuityAcrossRecordingTranscribingAndCompleted() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "recording", "--draft-growing"]
            + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.buttons["recordButton"].waitForExistence(within: 15))
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["stopRecording"].waitForEnabled(within: 15))
        XCTAssertTrue(app.descendants(matching: .any)["recordingLiveTranscript"].waitForExistence(within: 15))

        // Wait for the live transcript turns to render, then drag slowly to bring Sentence 12 (middle of 24 turns) into view.
        let anyTurn = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "turn-")).firstMatch
        XCTAssertTrue(anyTurn.waitForExistence(within: 15))
        let head = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 1 of the continuity check")).firstMatch
        let passage = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 12 of the continuity check")).firstMatch
        let scroll = app.scrollViews["noteReadingScroll"]
        XCTAssertTrue(scroll.waitForExistence(within: 10))
        let dock = app.otherElements["recordingBottomDock"]
        func visibleScrollBounds() -> CGRect {
            var bounds = scroll.frame
            if dock.exists, !dock.frame.isEmpty {
                let bottomLimit = min(bounds.maxY, dock.frame.minY)
                bounds.size.height = max(0, bottomLimit - bounds.minY)
            }
            return bounds
        }
        func isInViewport(_ element: XCUIElement, centered: Bool = false) -> Bool {
            guard element.exists else { return false }
            let frame = element.frame
            let bounds = visibleScrollBounds()
            guard !frame.isEmpty, !bounds.isEmpty else { return false }
            if centered {
                let margin = bounds.height * 0.3
                return frame.midY >= bounds.minY + margin && frame.midY <= bounds.maxY - margin
            }
            return bounds.intersects(frame)
        }
        let follow = app.staticTexts["uiTestState-draftFollow"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))
        let initialUpTowardTop = !isInViewport(head)
        for _ in 0..<20 {
            if (follow.value as? String) == "scrolling=false,following=false",
               isInViewport(passage, centered: true) {
                break
            }
            let bounds = visibleScrollBounds()
            // Keep drag step smaller than the 40% centered band and safely above FollowLiveChip (~52 pt above dock).
            let topY = bounds.minY + bounds.height * 0.32
            let bottomY = bounds.minY + bounds.height * 0.62
            let passageAbove = passage.exists && !passage.frame.isEmpty
                ? passage.frame.midY < bounds.midY
                : initialUpTowardTop
            let startY = passageAbove ? topY : bottomY
            let endY = passageAbove ? bottomY : topY
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: startY))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: endY))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            _ = poll(within: 5) { (follow.value as? String)?.hasPrefix("scrolling=false") == true }
        }
        XCTAssertTrue(poll(within: 10) { isInViewport(passage) },
                      "Sentence 12 must be visible in the middle of the transcript during Recording")
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=false"))

        // Transition 1: Recording -> Transcribing with an initially short replacement draft (3 sentences)
        // that does NOT cover Sentence 12 yet; the held passage must stay visible until transcription catches up.
        app.buttons["stopRecording"].tap()
        XCTAssertTrue(app.buttons["transcribingDetails"].waitForExistence(within: 15),
                      "Stop transitions into Transcribing")
        app.appendDraft(sentences: 3)
        XCTAssertTrue(poll(within: 10) { isInViewport(passage) },
                      "Sentence 12 must stay visible while the replacement draft only covers the beginning")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists,
                       "short replacement draft must not replace the held live transcript before covering it")

        // Once the replacement draft catches up past Sentence 12 (all 24 sentences), it takes over cleanly.
        app.appendDraft(sentences: 21)
        XCTAssertTrue(poll(within: 15) {
            app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists
        })
        XCTAssertTrue(poll(within: 10) { isInViewport(passage) },
                      "Sentence 12 must remain visible once the replacement draft catches up")

        // Transition 2: Transcribing -> Completed
        app.appendDraft(sentences: 1)
        XCTAssertTrue(app.buttons["playButton"].waitForEnabled(within: 15),
                      "Transcribing completes into Completed")
        XCTAssertTrue(poll(within: 10) { isInViewport(passage) },
                      "Sentence 12 must remain visible across Transcribing -> Completed")
    }

    @MainActor func testAReaderAtTheEndKeepsTheLiveWordsUntilTheDraftReachesThem() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "recording", "--draft-growing"]
            + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.buttons["recordButton"].waitForExistence(within: 15))
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["stopRecording"].waitForEnabled(within: 15))
        XCTAssertTrue(app.descendants(matching: .any)["recordingLiveTranscript"].waitForExistence(within: 15))
        let follow = app.staticTexts["uiTestState-draftFollow"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))

        app.buttons["stopRecording"].tap()
        XCTAssertTrue(app.buttons["transcribingDetails"].waitForExistence(within: 15))
        let done = app.staticTexts["uiTestState-transcribingAudioDone"]
        XCTAssertTrue(done.waitForExistence(within: 15))
        let before = done.value as? String
        app.appendDraft(sentences: 3)
        XCTAssertTrue(poll(within: 15) { done.exists && (done.value as? String) != before }, "the short draft arrived")
        let draft = app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch
        XCTAssertFalse(draft.exists, "a short draft must not replace the longer live words")

        app.appendDraft(sentences: 21)
        XCTAssertTrue(poll(within: 15) { draft.exists }, "the draft takes over once it reaches their end")
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))
    }

    @MainActor func testPendingHandoffAnchorIsInvalidatedByUserInteraction() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "recording", "--draft-growing"]
            + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.buttons["recordButton"].waitForExistence(within: 15))
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["stopRecording"].waitForEnabled(within: 15))
        XCTAssertTrue(app.descendants(matching: .any)["recordingLiveTranscript"].waitForExistence(within: 15))

        let anyTurn = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "turn-")).firstMatch
        XCTAssertTrue(anyTurn.waitForExistence(within: 15))
        let passage = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 12 of the continuity check")).firstMatch
        let scroll = app.scrollViews["noteReadingScroll"]
        XCTAssertTrue(scroll.waitForExistence(within: 10))
        let follow = app.staticTexts["uiTestState-draftFollow"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))

        // Scroll up to Sentence 12 so Stop captures a pending handoff anchor at Sentence 12.
        for _ in 0..<10 {
            if (follow.value as? String) == "scrolling=false,following=false",
               passage.exists, scroll.frame.intersects(passage.frame) {
                break
            }
            let frame = scroll.frame
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.minY + frame.height * 0.35))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.minY + frame.height * 0.72))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            _ = poll(within: 5) { (follow.value as? String)?.hasPrefix("scrolling=false") == true }
        }
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=false"))

        // Enter Transcribing with a short initial draft (3 sentences) so the handoff anchor is still pending.
        app.buttons["stopRecording"].tap()
        XCTAssertTrue(app.buttons["transcribingDetails"].waitForExistence(within: 15))
        app.appendDraft(sentences: 3)

        // Tap Follow live to explicitly override the pending handoff anchor.
        let followLive = app.buttons["followLive"]
        XCTAssertTrue(followLive.waitForExistence(within: 5))
        followLive.tapWhenSettled()
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))

        // Now grow the replacement draft past Sentence 12 all the way to Sentence 24.
        // The invalidated anchor must NOT yank the viewport back to Sentence 12.
        app.appendDraft(sentences: 21)
        let tail = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 24 of the continuity check")).firstMatch
        XCTAssertTrue(poll(within: 15) {
            tail.exists && scroll.frame.intersects(tail.frame)
        }, "growing past the old anchor timestamp must keep following the live end instead of jumping back")
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))
    }

    @MainActor func testRetainedTranscriptSurvivesScrollAndSearchDuringPartialDraft() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "recording", "--draft-growing"]
            + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.buttons["recordButton"].waitForExistence(within: 15))
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["stopRecording"].waitForEnabled(within: 15))
        XCTAssertTrue(app.descendants(matching: .any)["recordingLiveTranscript"].waitForExistence(within: 15))

        let anyTurn = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "turn-")).firstMatch
        XCTAssertTrue(anyTurn.waitForExistence(within: 15))
        let head = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 1 of the continuity check")).firstMatch
        let passage12 = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 12 of the continuity check")).firstMatch
        let passage18 = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 18 of the continuity check")).firstMatch
        let scroll = app.scrollViews["noteReadingScroll"]
        XCTAssertTrue(scroll.waitForExistence(within: 10))
        let dock = app.otherElements["recordingBottomDock"]
        func visibleScrollBounds() -> CGRect {
            var bounds = scroll.frame
            if dock.exists, !dock.frame.isEmpty {
                let bottomLimit = min(bounds.maxY, dock.frame.minY)
                bounds.size.height = max(0, bottomLimit - bounds.minY)
            }
            return bounds
        }
        func isInViewport(_ element: XCUIElement, centered: Bool = false) -> Bool {
            guard element.exists else { return false }
            let frame = element.frame
            let bounds = visibleScrollBounds()
            guard !frame.isEmpty, !bounds.isEmpty else { return false }
            if centered {
                let margin = bounds.height * 0.3
                return frame.midY >= bounds.minY + margin && frame.midY <= bounds.maxY - margin
            }
            return bounds.intersects(frame)
        }
        let follow = app.staticTexts["uiTestState-draftFollow"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))

        // Scroll to Sentence 12 (middle of 24 turns) so Stop captures a handoff anchor at Sentence 12.
        let initialUpTowardTop = !isInViewport(head)
        for _ in 0..<20 {
            if (follow.value as? String) == "scrolling=false,following=false",
               isInViewport(passage12, centered: true) {
                break
            }
            let bounds = visibleScrollBounds()
            let topY = bounds.minY + bounds.height * 0.32
            let bottomY = bounds.minY + bounds.height * 0.62
            let passageAbove = passage12.exists && !passage12.frame.isEmpty
                ? passage12.frame.midY < bounds.midY
                : initialUpTowardTop
            let startY = passageAbove ? topY : bottomY
            let endY = passageAbove ? bottomY : topY
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: startY))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: endY))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            _ = poll(within: 5) { (follow.value as? String)?.hasPrefix("scrolling=false") == true }
        }
        XCTAssertTrue(poll(within: 10) { isInViewport(passage12) },
                      "Sentence 12 must be visible before stopping Recording")
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=false"))

        // Enter Transcribing with a short initial draft (3 sentences) so the live transcript is retained.
        app.buttons["stopRecording"].tap()
        XCTAssertTrue(app.buttons["transcribingDetails"].waitForExistence(within: 15))
        // Each sentence in TestFixtures.continuityDraft has nine words. Wait for the prepared
        // replacement before checking which transcript is on screen.
        let prepared = app.staticTexts["uiTestState-preparedDraftLastIndex"]
        let wordsPerSentence = 9
        app.appendDraft(sentences: 3)
        XCTAssertTrue(prepared.waitForValue(String(3 * wordsPerSentence - 1)))
        XCTAssertTrue(poll(within: 10) { isInViewport(passage12) },
                      "Sentence 12 must stay visible while the replacement draft only covers the beginning")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists,
                       "short replacement draft must not replace the held live transcript before covering it")

        // 1. Scrolling within the retained transcript (toward Sentence 15) must NOT release retention to the 3-sentence draft.
        let bounds = visibleScrollBounds()
        let dragStart = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: bounds.minY + bounds.height * 0.65))
        let dragEnd = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: bounds.minY + bounds.height * 0.40))
        dragStart.press(forDuration: 0, thenDragTo: dragEnd, withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(poll(within: 5) { (follow.value as? String)?.hasPrefix("scrolling=false") == true })
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists,
                       "scrolling inside a retained transcript must not release it to a short replacement draft")

        // 2. Navigating search to Sentence 18 must NOT release retention and must update the held passage.
        let search = app.buttons["searchTranscript"]
        XCTAssertTrue(search.waitForExistence(within: 5))
        search.tap()
        let query = app.textFields["transcriptSearch"]
        XCTAssertTrue(query.waitForExistence(within: 5))
        XCTAssertTrue(wait("hasKeyboardFocus == true", query))
        query.typeText("Sentence 18")
        XCTAssertTrue(query.waitForValue("Sentence 18"))
        // The counter for an earlier keystroke can already exist while the full query is being matched.
        XCTAssertTrue(wait("label == '1 of 1'", app.staticTexts["searchCounter"]))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists,
                       "search navigation must keep the retained transcript while the replacement draft is too short")
        XCTAssertTrue(poll(within: 10) { isInViewport(passage18) },
                      "Sentence 18 must be revealed in the retained transcript")
        app.buttons["Close search"].tap()
        XCTAssertTrue(query.waitForNonExistence(within: 5))

        XCTAssertTrue(poll(within: 10) { isInViewport(passage18) }, "Closing search must keep Sentence 18 visible")

        // 3. Growing to 14 sentences covers the old Sentence 12 anchor, but NOT the updated Sentence 18 anchor.
        app.appendDraft(sentences: 11)
        XCTAssertTrue(prepared.waitForValue(String(14 * wordsPerSentence - 1)))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists,
                       "retained transcript must stay held until the replacement covers the updated Sentence 18 passage")
        XCTAssertTrue(poll(within: 10) { isInViewport(passage18) }, "The partial draft must keep Sentence 18 visible")

        // 4. Growing to all 24 sentences covers Sentence 18, handing off cleanly without jumping back to Sentence 12.
        app.appendDraft(sentences: 10)
        XCTAssertTrue(poll(within: 15) {
            app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists
        })
        XCTAssertTrue(poll(within: 10) { isInViewport(passage18) },
                      "takeover must preserve the updated Sentence 18 passage")
    }

    @MainActor func testScrollingDuringHeldCompressionUpdatesRetainedPassage() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "recording", "--draft-growing",
                               "--hold-compression"] + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        XCTAssertTrue(app.buttons["recordButton"].waitForExistence(within: 15))
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["stopRecording"].waitForEnabled(within: 15))
        XCTAssertTrue(app.descendants(matching: .any)["recordingLiveTranscript"].waitForExistence(within: 15))

        let anyTurn = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "turn-")).firstMatch
        XCTAssertTrue(anyTurn.waitForExistence(within: 15))
        let head = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 1 of the continuity check")).firstMatch
        let passage12 = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 12 of the continuity check")).firstMatch
        let passage18 = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 18 of the continuity check")).firstMatch
        let scroll = app.scrollViews["noteReadingScroll"]
        XCTAssertTrue(scroll.waitForExistence(within: 10))
        let dock = app.otherElements["recordingBottomDock"]
        func visibleScrollBounds() -> CGRect {
            var bounds = scroll.frame
            if dock.exists, !dock.frame.isEmpty {
                let bottomLimit = min(bounds.maxY, dock.frame.minY)
                bounds.size.height = max(0, bottomLimit - bounds.minY)
            }
            return bounds
        }
        func isInViewport(_ element: XCUIElement, centered: Bool = false) -> Bool {
            guard element.exists else { return false }
            let frame = element.frame
            let bounds = visibleScrollBounds()
            guard !frame.isEmpty, !bounds.isEmpty else { return false }
            if centered {
                let margin = bounds.height * 0.3
                return frame.midY >= bounds.minY + margin && frame.midY <= bounds.maxY - margin
            }
            return bounds.intersects(frame)
        }
        let follow = app.staticTexts["uiTestState-draftFollow"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))

        // Scroll to Sentence 12 before stopping Recording.
        let initialUpTowardTop = !isInViewport(head)
        for _ in 0..<20 {
            if (follow.value as? String) == "scrolling=false,following=false",
               isInViewport(passage12, centered: true) {
                break
            }
            let bounds = visibleScrollBounds()
            let topY = bounds.minY + bounds.height * 0.32
            let bottomY = bounds.minY + bounds.height * 0.62
            let passageAbove = passage12.exists && !passage12.frame.isEmpty
                ? passage12.frame.midY < bounds.midY
                : initialUpTowardTop
            let startY = passageAbove ? topY : bottomY
            let endY = passageAbove ? bottomY : topY
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: startY))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: endY))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            _ = poll(within: 5) { (follow.value as? String)?.hasPrefix("scrolling=false") == true }
        }
        XCTAssertTrue(poll(within: 10) { isInViewport(passage12) },
                      "Sentence 12 must be visible before stopping Recording")
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=false"))

        // Stop recording; compression is held so the note is in intermediate `.audioOnly` mode retaining the live transcript.
        app.buttons["stopRecording"].tap()
        XCTAssertTrue(app.buttons["stopRecording"].waitForNonExistence(within: 15))
        XCTAssertFalse(app.buttons["transcribingDetails"].exists,
                       "compression must still be held before transcription starts")
        XCTAssertTrue(poll(within: 10) { isInViewport(passage12) })

        // Scroll to Sentence 18 while compression is held (use a controlled step and reverse if overshot).
        for _ in 0..<20 {
            if isInViewport(passage18, centered: true) { break }
            let bounds = visibleScrollBounds()
            let topY = bounds.minY + bounds.height * 0.35
            let bottomY = bounds.minY + bounds.height * 0.65
            let passageAbove = passage18.exists && !passage18.frame.isEmpty && passage18.frame.midY < bounds.midY
            let startY = passageAbove ? topY : bottomY
            let endY = passageAbove ? bottomY : topY
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: startY))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX, dy: endY))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            _ = poll(within: 5) { (follow.value as? String)?.hasPrefix("scrolling=false") == true }
        }
        XCTAssertTrue(poll(within: 10) { isInViewport(passage18) },
                      "Sentence 18 must be visible while compression is held")

        // Release compression so transcription starts; 14 sentences cover old Sentence 12 but not Sentence 18.
        app.releaseCompression()
        XCTAssertTrue(app.buttons["transcribingDetails"].waitForExistence(within: 15),
                      "releasing compression transitions into Transcribing")
        app.appendDraft(sentences: 14)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists,
                       "retained transcript must stay held until replacement covers Sentence 18 scrolled during compression")
        XCTAssertTrue(poll(within: 10) { isInViewport(passage18) })

        // Once all 24 sentences arrive, takeover preserves Sentence 18 instead of snapping back to Sentence 12.
        app.appendDraft(sentences: 10)
        XCTAssertTrue(poll(within: 15) {
            app.descendants(matching: .any).matching(identifier: "draftTranscript").firstMatch.exists
        })
        XCTAssertTrue(poll(within: 10) { isInViewport(passage18) },
                      "Sentence 18 scrolled during compression must survive takeover")
    }

    @MainActor func testDraftSpeakerRenamingWorksAtAccessibilityTextSize() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-testing", "--reset-test-data", "--seed", "processing", "--draft-speaker-suggestion",
            "--open-fixture", "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
        ] + DeviceUnderTest.workingSpeech
        app.launchAndWait(fresh: true)
        XCTAssertTrue(app.buttons["transcribingDetails"].waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["uiTestState-transcribingAudioDone"].waitForValue("29:53 of 48:13"))

        XCTAssertFalse(app.buttons["headerSpeakersCollapsed"].exists,
                       "draft header speakers must stay individual buttons at accessibility text sizes")
        let speaker = app.buttons["headerSpeaker-s1"]
        XCTAssertTrue(speaker.waitForExistence(within: 10))
        speaker.tap()

        let field = app.textFields["speakerNameField"]
        XCTAssertTrue(field.waitForExistence(within: 5),
                      "tapping a draft header speaker at AX5 must open Name a speaker rather than a read-only alert")
        field.tap()
        field.clearAndType("Morgan")
        app.buttons["saveSpeakerName"].tap()
        XCTAssertTrue(field.waitForNonExistence(within: 10))
        XCTAssertTrue(poll(within: 10) { speaker.label.contains("Morgan") },
                      "renamed draft speaker must appear in the header at AX5: \(speaker.label)")
    }

    @MainActor func testRecordingTimerAndEssentialControlsStayPinnedWhileScrollingAndSearchingAtLargeText() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "recording", "--draft-growing",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge"]
            + DeviceUnderTest.workingSpeech
        app.launchAndWait(fresh: true)
        XCTAssertTrue(app.buttons["recordButton"].waitForExistence(within: 15))
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["stopRecording"].waitForEnabled(within: 15))
        XCTAssertTrue(app.descendants(matching: .any)["recordingLiveTranscript"].waitForExistence(within: 15))

        let timer = app.staticTexts["recordingTimer"]
        let stop = app.buttons["stopRecording"]
        let mark = app.buttons["markMomentButton"]
        let scroll = app.scrollViews["noteReadingScroll"]
        XCTAssertTrue(timer.waitForExistence(within: 5))
        XCTAssertTrue(stop.isHittable)
        XCTAssertTrue(mark.isHittable)

        // Scroll the transcript at AX5 and verify timer + essential controls remain pinned and visible.
        scroll.swipeDown()
        XCTAssertTrue(timer.exists && !timer.frame.isEmpty, "recording timer must stay pinned while scrolling at AX5")
        XCTAssertTrue(stop.exists && stop.isHittable, "Stop must stay pinned while scrolling at AX5")
        XCTAssertTrue(mark.exists && mark.isHittable, "Mark a moment must stay pinned while scrolling at AX5")

        // Open and focus in-meeting Search; timer, Stop, and Mark a moment must stay pinned while searching.
        let search = app.buttons["searchTranscript"]
        XCTAssertTrue(search.waitForExistence(within: 5))
        search.tap()
        let query = app.textFields["transcriptSearch"]
        XCTAssertTrue(query.waitForExistence(within: 5))
        query.tap()
        query.typeText("Sentence 10")
        XCTAssertTrue(timer.exists && !timer.frame.isEmpty, "recording timer must stay pinned while Search is focused")
        XCTAssertTrue(stop.exists && stop.isHittable, "Stop must stay pinned while Search is focused")
        XCTAssertTrue(mark.exists && mark.isHittable, "Mark a moment must stay pinned while Search is focused")
    }

    @MainActor func testTranscribingMarkedMomentsRevealCoveredTurnAndLeaveUncoveredInert() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "processing", "--draft-growing",
                               "--seed-bookmarks", "--open-fixture", "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"]
            + DeviceUnderTest.workingSpeech
        app.launchAndWait()
        // 3 sentences (9 s) cover the 00:03 bookmark while keeping Marked moments reachable with auto-follow active.
        app.appendDraft(sentences: 3)
        XCTAssertTrue(poll(within: 15) {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Sentence 3 ")).firstMatch.exists
        })

        let follow = app.staticTexts["uiTestState-draftFollow"]
        let followLive = app.buttons["followLive"]
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=true"))
        XCTAssertFalse(followLive.exists)

        let toggle = app.buttons["markedMomentsToggle"]
        XCTAssertTrue(toggle.waitForExistence(within: 10))
        toggle.tap()

        // Covered moment at 00:03 is interactive (without "Seek to" label); uncovered moment at 08:20 is inert.
        let covered = app.buttons["00:03"]
        XCTAssertTrue(covered.waitForExistence(within: 5), "covered moment during Transcribing is interactive")
        XCTAssertFalse(covered.label.localizedCaseInsensitiveContains("Seek"),
                       "Transcribing moment must not expose playback seek")
        XCTAssertFalse(app.buttons["08:20"].exists, "uncovered moment beyond transcribed words must remain non-interactive")
        XCTAssertTrue(app.staticTexts["08:20"].exists, "uncovered moment timestamp is still shown")

        // Tapping the covered moment reveals its turn, pauses auto-follow, and exposes Follow live.
        covered.tap()
        XCTAssertTrue(follow.waitForValue("scrolling=false,following=false"))
        XCTAssertTrue(followLive.waitForExistence(within: 5), "tapping covered moment exposes Follow live")
        let targetTurn = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Sentence 2 of the running draft")).firstMatch
        XCTAssertTrue(poll(within: 10) { targetTurn.exists && targetTurn.isHittable },
                      "tapping covered moment reveals its corresponding turn")
    }
}

private extension XCUIElement {
    func clearAndType(_ text: String) {
        if let current = value as? String, !current.isEmpty {
            typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        typeText(text)
    }
}
