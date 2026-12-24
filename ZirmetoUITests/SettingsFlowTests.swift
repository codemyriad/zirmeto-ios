import XCTest

/// Settings and "Source code and notices" over the UI-test models: Apple's speech model installed where the system has
/// Apple speech (`DeviceUnderTest`), the speaker models not downloaded, notifications denied.
final class SettingsFlowTests: XCTestCase {
    @MainActor private func openSettings(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "library", "--notifications-denied"] + arguments
        app.launchAndWait()
        XCTAssertTrue(app.textFields["librarySearch"].waitForExistence(within: 15))
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(within: 5))
        return app
    }

    /// Scrolls the screen up until the whole of `element` is on it. Hittable is not enough: an element cut by the bottom
    /// edge is hittable, and its tap point can fall in the home indicator's strip, where the tap does nothing. On an
    /// iPhone 16 (iOS 18.2) "Source code and notices" stopped at y 827.7–865.7 of 852 and the tap at y 846.7 did not
    /// open the notices.
    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        app.scroll { element.exists && element.isHittable && app.frame.contains(element.frame) }
        XCTAssertTrue(element.waitForExistence(within: 2), "\(element) is not on the screen")
    }

    @MainActor private func row(_ app: XCUIApplication, startingWith title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    /// Any element whose label starts with `title`: a row that is not a button reads as one element.
    @MainActor private func element(_ app: XCUIApplication, startingWith title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    @MainActor private func downloadAndAssertRequests(_ app: XCUIApplication, group: String) {
        let download = app.buttons["modelDownloadPrimary"]
        XCTAssertTrue(download.waitForExistence(within: 15))
        download.tapWhenSettled()
        let requested = app.staticTexts["uiTestState-modelInstallRequested"]
        XCTAssertTrue(requested.waitForExistence(within: 15), "No installer received a request")
        let completed = app.staticTexts["uiTestState-modelInstallCompleted"]
        XCTAssertTrue(completed.waitForExistence(within: 15), "The install queue never completed")
        // The completion marker is emitted only once the entire queue has drained and refreshed.
        // Exact journals after that event also exclude unrelated and duplicate requests.
        XCTAssertEqual(requested.value as? String, group)
        XCTAssertEqual(completed.value as? String,
                       "requested=\(group);completed=\(group);consented=\(group)")
    }

    // ports: SettingsViewModelTest#showsTheModelRowsTheCountsTheVersionAndTheNotificationsBanner (on the screen)
    /// Where the system has no Apple speech (iOS 18) the default device has no recognizer: no picker, and the speech
    /// row says it is not available. That repeats, on purpose, the row of
    /// `testWithoutAppleSpeechOrAnotherRecognizerTheSpeechRowIsNotAvailable`; the rest of the screen is this test's own. The Whistle and Parakeet rows of iOS 18 are checked by ParakeetSuggestionTests and
    /// `testOnAParakeetDeviceTheSpeechRowShowsItsDownload`.
    @MainActor func testSettingsShowsTheModelRowsTheBannerTheCountsAndTheBundleVersion() {
        let app = openSettings()
        XCTAssertTrue(app.waitForSettingsPage("map"))
        XCTAssertTrue(app.buttons["transcriptionRow"].exists)
        XCTAssertTrue(app.buttons["speakersRow"].label.contains("On"))
        XCTAssertTrue(app.buttons["savedVoicesRow"].label.contains("0 people"))
        XCTAssertTrue(app.buttons["recentlyDeletedRow"].label.contains("0 meetings"))
        XCTAssertFalse(app.switches.firstMatch.exists, "Choices live one level below the map")
        XCTAssertFalse(app.staticTexts["On-device models"].exists)
        let version = element(app, startingWith: "Zirmeto 1.0")
        reveal(version, in: app)
        let language = app.buttons["appLanguageRow"]
        reveal(language, in: app)
        XCTAssertTrue(language.label.contains("English"))
        let notifications = element(app, startingWith: "Notifications are off")
        reveal(notifications, in: app)
        XCTAssertTrue(notifications.exists)
        XCTAssertTrue(app.buttons["Turn on"].exists)
        app.scroll(up: false) { app.buttons["transcriptionRow"].isHittable }
        openPage(app, "transcriptionRow", title: "Transcription")
        XCTAssertEqual(app.descendants(matching: .any)["speechLanguagePicker"].exists, DeviceUnderTest.appleSpeech)
        let speech = element(app, startingWith: "Speech recognition")
        XCTAssertTrue(speech.waitForExistence(within: 15))
        if DeviceUnderTest.appleSpeech {
            XCTAssertTrue(speech.label.contains("Ready"))
            XCTAssertTrue(speech.label.contains("Managed by iOS"))
        } else { XCTAssertEqual(speech.label, "Speech recognition, Not available") }
    }

    @MainActor private func openPage(_ app: XCUIApplication, _ id: String, title: String) {
        let button = app.buttons[id]
        reveal(button, in: app)
        button.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(within: 15))
        XCTAssertTrue(app.waitForSettingsPage(String(id.dropLast(3))))
    }

    @MainActor func testTranscriptionDownloadShowsProgressAndCancelWithoutReopeningConsent() {
        let app = openSettings(["--d78", "--d78-capable", "--hold-model-download"])
        openPage(app, "transcriptionRow", title: "Transcription")
        let download = app.buttons["downloadParakeet"]
        XCTAssertTrue(download.waitForEnabled(within: 15))
        download.tap()
        let primary = app.buttons["modelDownloadPrimary"]
        XCTAssertTrue(primary.waitForExistence(within: 15))
        primary.tapWhenSettled()
        assertProgressAndCancel(app, page: "transcription", title: "Transcription", checkChoice: true)
    }

    @MainActor func testSpeakersDownloadShowsProgressAndCancelOnItsPage() {
        let app = openSettings(["--parakeet", "--models-missing", "--hold-model-download"])
        openPage(app, "speakersRow", title: "Speakers")
        let selected = row(app, startingWith: "Telling speakers apart")
        reveal(selected, in: app)
        selected.tap()
        let download = app.buttons["modelDownloadPrimary"]
        XCTAssertTrue(download.waitForExistence(within: 15))
        download.tapWhenSettled()
        assertProgressAndCancel(app, page: "speakers", title: "Speakers", checkChoice: false)
    }

    @MainActor private func assertProgressAndCancel(_ app: XCUIApplication, page: String, title: String, checkChoice: Bool) {
        XCTAssertTrue(app.navigationBars[title].waitForExistence(within: 15))
        XCTAssertTrue(app.waitForSettingsPage(page))
        let banner = app.descendants(matching: .any)["banner.DL_DOWNLOADING"]
        reveal(banner, in: app)
        XCTAssertTrue(banner.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "46%"))
            .firstMatch.waitForExistence(within: 15))
        if checkChoice {
            app.scroll(up: false) { app.buttons["chooseParakeet"].isHittable }
            XCTAssertFalse(app.buttons["chooseParakeet"].isEnabled)
            XCTAssertFalse(app.buttons["downloadParakeet"].exists)
            reveal(banner, in: app)
        }
        let cancel = app.buttons["Cancel"]
        reveal(cancel, in: app)
        cancel.tap()
        // Cancellation publishes a positive journal event; absence is checked only after it.
        XCTAssertTrue(app.staticTexts["uiTestState-modelInstallCancelled"].waitForValue("cancelled"))
        XCTAssertFalse(banner.exists)
    }

    /// On a Parakeet device the speech row shows the model's precision and its download by the shared size rule, and
    /// Transcription has no Speech language picker: Parakeet hears the language.
    @MainActor func testOnAParakeetDeviceTheSpeechRowShowsItsDownload() {
        let app = openSettings(["--parakeet"])
        openPage(app, "transcriptionRow", title: "Transcription")
        // The picker would sit above this toggle, in the same section: once the toggle is there, so would it be.
        XCTAssertTrue(app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Transcribe right away"))
            .firstMatch.waitForExistence(within: 5))
        XCTAssertFalse(app.descendants(matching: .any)["speechLanguagePicker"].exists)
        XCTAssertFalse(element(app, startingWith: "Speech language").exists)
        let speech = element(app, startingWith: "Speech recognition")
        reveal(speech, in: app)
        XCTAssertEqual(speech.label, "Speech recognition, INT8 · 444 MB, Ready")
    }

    /// The iOS 18 facts on a device with no recognizer that can run: no Speech language picker and no "Managed by iOS";
    /// the speech row only says it is not available.
    @MainActor func testWithoutAppleSpeechOrAnotherRecognizerTheSpeechRowIsNotAvailable() {
        let app = openSettings(["--ios18-platform"])
        openPage(app, "transcriptionRow", title: "Transcription")
        XCTAssertTrue(app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Transcribe right away"))
            .firstMatch.waitForExistence(within: 5))
        XCTAssertFalse(app.descendants(matching: .any)["speechLanguagePicker"].exists)
        XCTAssertFalse(element(app, startingWith: "Speech language").exists)
        XCTAssertFalse(element(app, startingWith: "The language of speech is chosen separately").exists)
        let speech = element(app, startingWith: "Speech recognition")
        reveal(speech, in: app)
        XCTAssertEqual(speech.label, "Speech recognition, Not available")
        XCTAssertFalse(row(app, startingWith: "Speech recognition").exists, "a Not available row is not a button")
        app.navigationBars.buttons.firstMatch.tap()
        openPage(app, "speakersRow", title: "Speakers")
        let speakers = row(app, startingWith: "Telling speakers apart")
        XCTAssertTrue(speakers.label.contains("88 MB"))
        // D59: the download screen does not point at the Speech language picker Settings hides.
        speakers.tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 5))
        XCTAssertTrue(app.buttons["modelDownloadPrimary"].exists)
        XCTAssertTrue(app.buttons["modelDownloadPrimary"].label.hasPrefix("Download"))
        // The line would come with the plan, which lists the speaker models.
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Telling speakers apart"))
            .firstMatch.waitForExistence(within: 5))
        XCTAssertFalse(app.staticTexts["speechLanguageLine"].exists)
    }

    /// A Parakeet device without Ultra: its row is a button that opens the download screen with the sizes.
    @MainActor func testOnAParakeetDeviceAMissingSpeechModelOpensTheDownloadWithItsSize() {
        let app = openSettings(["--parakeet", "--models-missing"])
        openPage(app, "transcriptionRow", title: "Transcription")
        let speech = row(app, startingWith: "Speech recognition")
        reveal(speech, in: app)
        XCTAssertEqual(speech.label, "Speech recognition, INT8 · 444 MB, Not downloaded")
        speech.tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 5))
        XCTAssertTrue(app.buttons["modelDownloadPrimary"].exists)
        XCTAssertTrue(app.buttons["modelDownloadPrimary"].label.hasPrefix("Download"))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", "Speech recognition, 466 MB")).firstMatch
            .exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Telling speakers apart"))
            .firstMatch.exists, "The speech row downloads only speech")
        downloadAndAssertRequests(app, group: "speech")
    }

    @MainActor func testEachSpeakerRowDownloadsOnlyTheSpeakerBundleWhileSpeechIsMissing() {
        for label in ["Telling speakers apart", "Recognising saved voices"] {
            let app = openSettings(["--parakeet", "--models-missing"])
            openPage(app, "speakersRow", title: "Speakers")
            let selected = row(app, startingWith: label)
            reveal(selected, in: app)
            selected.tap()
            XCTAssertTrue(app.buttons["modelDownloadPrimary"].waitForExistence(within: 5))
            XCTAssertTrue(app.buttons["modelDownloadPrimary"].label.hasPrefix("Download"))
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Telling speakers apart"))
                .firstMatch.exists)
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Speech recognition"))
                .firstMatch.exists, "A speaker row must not add the missing speech model")
            XCTAssertFalse(app.staticTexts["speechLanguageLine"].exists)
            downloadAndAssertRequests(app, group: "speakers")
            XCTAssertTrue(app.navigationBars["Speakers"].waitForExistence(within: 5))
            let pending = element(app, startingWith: "Telling speakers apart")
            reveal(pending, in: app)
            XCTAssertTrue(pending.label.contains("Downloads with next transcription"), pending.label)
            app.navigationBars.buttons.firstMatch.tap()
            openPage(app, "transcriptionRow", title: "Transcription")
            XCTAssertTrue(row(app, startingWith: "Speech recognition").label.contains("Not downloaded"))
            app.terminate()
        }
    }

    // ports: SettingsViewModelTest#onlyANotDownloadedOrAFailedRowOpensModelDownload (on the screen)
    @MainActor func testANotDownloadedRowOpensTheStandaloneDownload() {
        let app = openSettings()
        openPage(app, "speakersRow", title: "Speakers")
        let speakers = row(app, startingWith: "Telling speakers apart")
        reveal(speakers, in: app)
        speakers.tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 5))
        let primary = app.buttons["modelDownloadPrimary"]
        XCTAssertTrue(primary.exists, "with no note the screen offers a standalone Download")
        XCTAssertTrue(primary.label.hasPrefix("Download"), primary.label)
        primary.tap()
        XCTAssertTrue(app.navigationBars["Speakers"].waitForExistence(within: 5))
        // The fake models install nothing: agreed to and still missing, the row waits for the next transcription.
        let pending = element(app, startingWith: "Telling speakers apart")
        reveal(pending, in: app)
        XCTAssertTrue(pending.label.contains("Downloads with next transcription"), pending.label)
    }

    @MainActor func testInstalledModelChoiceKeepsItsSizeAndSurvivesRelaunch() {
        let app = openSettings(["--d78", "--d78-capable", "--d78-verified"])
        openPage(app, "transcriptionRow", title: "Transcription")
        let cohere = app.buttons["chooseCohereNano"], parakeet = app.buttons["chooseParakeet"]
        XCTAssertTrue(cohere.wait(until: NSPredicate(format: "selected == true"), within: 15))
        XCTAssertFalse(app.buttons["chooseWhistle"].exists, "Whistle is retired")
        XCTAssertTrue(app.staticTexts["installedParakeetSize"].label.contains("444 MB"))
        XCTAssertFalse(app.buttons["downloadParakeet"].exists)
        parakeet.tap()
        XCTAssertTrue(parakeet.wait(until: NSPredicate(format: "selected == true"), within: 15))
        app.launchArguments.removeAll { $0 == "--reset-test-data" }
        app.launchAndWait(fresh: true)
        app.buttons["settingsButton"].tap()
        openPage(app, "transcriptionRow", title: "Transcription")
        XCTAssertTrue(parakeet.wait(until: NSPredicate(format: "selected == true"), within: 15))
        cohere.tap()
        XCTAssertTrue(cohere.wait(until: NSPredicate(format: "selected == true"), within: 15))
    }

    @MainActor func testRemovingParakeetRequiresConfirmationAndDeletesOnSecondTap() {
        let app = openSettings(["--d78", "--d78-capable", "--d78-verified"])
        openPage(app, "transcriptionRow", title: "Transcription")
        let cohere = app.buttons["chooseCohereNano"], parakeet = app.buttons["chooseParakeet"]
        XCTAssertTrue(cohere.wait(until: NSPredicate(format: "selected == true"), within: 15))
        parakeet.tap()
        XCTAssertTrue(parakeet.wait(until: NSPredicate(format: "selected == true"), within: 15))

        // Step 1: low-prominence overflow menu opens confirmation 6; Cancel keeps Parakeet selected.
        let options = app.buttons["removeModelOptions-speech"]
        XCTAssertTrue(options.waitForExistence(within: 10))
        options.tap()
        let removeTrigger = app.buttons["removeModelAction-speech"]
        XCTAssertTrue(removeTrigger.waitForExistence(within: 5))
        XCTAssertEqual(removeTrigger.label, "Remove…")
        removeTrigger.tap()

        let alert = app.alerts["Remove Parakeet Ultra?"]
        XCTAssertTrue(alert.waitForExistence(within: 5))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(within: 5))
        XCTAssertTrue(parakeet.isSelected)

        // Step 2: confirming Remove deletes Parakeet files and falls back to Cohere.
        options.tap()
        XCTAssertTrue(removeTrigger.waitForExistence(within: 5))
        removeTrigger.tap()
        XCTAssertTrue(alert.waitForExistence(within: 5))
        alert.buttons["Remove"].tap()
        XCTAssertTrue(cohere.wait(until: NSPredicate(format: "selected == true"), within: 15))
        XCTAssertFalse(options.exists)
    }

    @MainActor func testSpeakerChoicesPersistAndAboutOpensPrivacyDirectly() {
        let app = openSettings()
        openPage(app, "speakersRow", title: "Speakers")
        let recognition = app.switches["recogniseSavedVoicesToggle"]
        XCTAssertTrue(recognition.waitForValue("1"))
        recognition.switches.firstMatch.tap()
        XCTAssertTrue(recognition.waitForValue("0"))
        XCTAssertEqual(app.switches["autoNameVoicesToggle"].value as? String, "0")
        app.launchArguments = ["--ui-testing", "--seed", "library"]
        app.launchAndWait(fresh: true)
        app.buttons["settingsButton"].tap()
        openPage(app, "speakersRow", title: "Speakers")
        XCTAssertTrue(app.switches["recogniseSavedVoicesToggle"].waitForValue("0"))
        app.navigationBars.buttons.firstMatch.tap()
        openPage(app, "aboutRow", title: "About")
        let help = app.descendants(matching: .any)["aboutHelp"]
        let reportProblem = app.descendants(matching: .any)["aboutReportProblem"]
        let privacy = app.buttons["aboutPrivacy"]
        XCTAssertTrue(help.exists)
        XCTAssertTrue(reportProblem.exists)
        XCTAssertTrue(reportProblem.label.contains("Report a problem"), reportProblem.label)
        XCTAssertTrue(reportProblem.label.contains("Tell us what went wrong"), reportProblem.label)
        XCTAssertLessThan(help.frame.minY, reportProblem.frame.minY, "Report a problem sits after Help")
        XCTAssertLessThan(reportProblem.frame.minY, privacy.frame.minY, "Report a problem sits before Privacy")
        XCTAssertTrue(app.descendants(matching: .any)["aboutSourceCode"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "{year}")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Codemyriad OÜ")).firstMatch.exists)
        privacy.tap()
        XCTAssertTrue(app.navigationBars["Privacy"].waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Zirmeto for iOS keeps"))
            .firstMatch.waitForExistence(within: 15))
    }

    @MainActor func testDecliningSpeakerDownloadTurnsSwitchBackOff() {
        let app = openSettings(["--models-missing"])
        openPage(app, "speakersRow", title: "Speakers")
        for id in ["identifySpeakersToggle", "recogniseSavedVoicesToggle"] {
            let toggle = app.switches[id]
            XCTAssertTrue(toggle.waitForValue("1"))
            toggle.switches.firstMatch.tap()
            XCTAssertTrue(toggle.waitForValue("0"))
            toggle.switches.firstMatch.tap()
            XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))
            app.buttons["modelDownloadNotNow"].tap()
            XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForNonExistence(within: 15))
            XCTAssertTrue(toggle.waitForValue("0"))
        }
        app.switches["identifySpeakersToggle"].switches.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))
    }

    @MainActor func testDecliningDownloadFromSavedVoicesLeavesIdentifySpeakersOn() {
        let app = openSettings(["--models-missing"])
        let savedVoices = app.buttons["savedVoicesRow"]
        reveal(savedVoices, in: app)
        savedVoices.tap()
        let addVoice = app.buttons["addSavedVoice"]
        XCTAssertTrue(addVoice.waitForExistence(within: 15))
        addVoice.tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))
        let notNow = app.buttons["modelDownloadNotNow"]
        XCTAssertTrue(notNow.waitForExistence(within: 5))
        notNow.tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForNonExistence(within: 15))
        XCTAssertTrue(addVoice.waitForExistence(within: 15))
        app.navigationBars["Saved voices"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(within: 15))
        openPage(app, "speakersRow", title: "Speakers")
        XCTAssertTrue(app.switches["identifySpeakersToggle"].waitForValue("1"))
    }

    // ports: SettingsBehaviourTest#licenceRowsOpenAndBackClosesTheText
    @MainActor func testLicenceRowsOpenTheirTextAndBackClosesIt() {
        let app = openSettings()
        openPage(app, "aboutRow", title: "About")
        let notices = app.buttons["aboutLicences"]
        reveal(notices, in: app)
        notices.tap()
        XCTAssertTrue(app.navigationBars["Source code and notices"].waitForExistence(within: 5))
        for title in ["Zirmeto", "Third-party notices", "Model notices", "Where the models come from", "Privacy",
                      "Source code on GitHub"] {
            XCTAssertTrue(row(app, startingWith: title).exists, "\(title) row")
        }
        row(app, startingWith: "Privacy").tap()
        XCTAssertTrue(app.navigationBars["Privacy"].waitForExistence(within: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Zirmeto for iOS keeps")).firstMatch.exists)
        app.navigationBars["Privacy"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Source code and notices"].waitForExistence(within: 5))

        row(app, startingWith: "Zirmeto").tap()
        XCTAssertTrue(app.navigationBars["Zirmeto"].waitForExistence(within: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "GNU GENERAL PUBLIC LICENSE")).firstMatch
            .waitForExistence(within: 5))
        app.navigationBars["Zirmeto"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Source code and notices"].waitForExistence(within: 5))
        app.navigationBars["Source code and notices"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["About"].waitForExistence(within: 5))
    }

    @MainActor func testSemanticSearchModelDownloadAndTwoStepRemoval() {
        let app = openSettings()
        openPage(app, "speakersRow", title: "Speakers")
        let download = app.buttons["downloadSemanticSearch"]
        reveal(download, in: app)
        XCTAssertTrue(download.waitForExistence(within: 15))
        download.tap()

        let options = app.buttons["removeModelOptions-semanticSearch"]
        reveal(options, in: app)
        XCTAssertTrue(options.waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["semanticSearchModelStatus"].waitForExistence(within: 15))

        options.tap()
        let removeAction = app.buttons["removeModelAction-semanticSearch"]
        XCTAssertTrue(removeAction.waitForExistence(within: 15))
        removeAction.tapWhenSettled()

        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(within: 15))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(within: 15))
        XCTAssertTrue(options.exists, "Cancelling removal keeps the semantic search model installed")

        options.tap()
        XCTAssertTrue(removeAction.waitForExistence(within: 15))
        removeAction.tapWhenSettled()
        XCTAssertTrue(alert.waitForExistence(within: 15))
        alert.buttons["Remove"].tap()
        XCTAssertTrue(alert.waitForNonExistence(within: 15))
        XCTAssertTrue(download.waitForExistence(within: 15))
        XCTAssertFalse(options.exists)
    }

    @MainActor func testSemanticSearchModelCancelAndOfflineError() {
        let app = openSettings(["--semantic-model-hold-download"])
        openPage(app, "speakersRow", title: "Speakers")
        let download = app.buttons["downloadSemanticSearch"]
        reveal(download, in: app)
        XCTAssertTrue(download.waitForExistence(within: 15))
        download.tap()

        let cancel = app.buttons["cancelSemanticSearch"]
        XCTAssertTrue(cancel.waitForExistence(within: 15))
        cancel.tap()
        XCTAssertTrue(download.waitForExistence(within: 15))
        XCTAssertFalse(app.staticTexts["semanticSearchModelError"].exists)

        let offlineApp = openSettings(["--semantic-model-offline"])
        openPage(offlineApp, "speakersRow", title: "Speakers")
        let offlineDownload = offlineApp.buttons["downloadSemanticSearch"]
        reveal(offlineDownload, in: offlineApp)
        XCTAssertTrue(offlineDownload.waitForExistence(within: 15))
        offlineDownload.tap()
        let error = offlineApp.staticTexts["semanticSearchModelError"]
        XCTAssertTrue(error.waitForExistence(within: 15))
        XCTAssertTrue(error.label.contains("No connection"), error.label)
    }

    @MainActor func testTranscriptionOpensOfflineModelGuideAndFileDetailsPreservingState() {
        let app = openSettings(["--d78", "--d78-capable", "--d78-verified"])
        openPage(app, "transcriptionRow", title: "Transcription")
        let cohere = app.buttons["chooseCohereNano"]
        let parakeet = app.buttons["chooseParakeet"]
        XCTAssertTrue(cohere.wait(until: NSPredicate(format: "selected == true"), within: 15))
        parakeet.tap()
        XCTAssertTrue(parakeet.wait(until: NSPredicate(format: "selected == true"), within: 15))

        let guideRow = app.buttons["modelGuideRow"]
        reveal(guideRow, in: app)
        XCTAssertTrue(guideRow.label.contains("What can I download?"), guideRow.label)
        guideRow.tap()

        XCTAssertTrue(app.navigationBars["What can I download?"].waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["modelGuideSection-nano"].waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["modelGuideNanoTradeoff"].exists)
        XCTAssertTrue(app.staticTexts["modelGuideRecordFirst"].exists)

        let detailsLink = app.buttons["modelGuideFileDetails"]
        reveal(detailsLink, in: app)
        XCTAssertEqual(detailsLink.label, "Model credits and file details")
        detailsLink.tap()

        XCTAssertTrue(app.navigationBars["Model credits and file details"].waitForExistence(within: 15))
        XCTAssertTrue(app.otherElements["modelFileDetailsScroll"].waitForExistence(within: 15)
                      || app.scrollViews["modelFileDetailsScroll"].waitForExistence(within: 15))
        app.navigationBars["Model credits and file details"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["What can I download?"].waitForExistence(within: 15))
        app.navigationBars["What can I download?"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Transcription"].waitForExistence(within: 15))

        // Selection is unchanged after reading the guide and file details.
        app.scroll(up: false) { parakeet.isHittable }
        XCTAssertTrue(parakeet.isSelected)
    }

    @MainActor func testModelGuideScrollsAtAX5() {
        let app = openSettings([
            "--d78", "--d78-capable",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
        ])
        openPage(app, "transcriptionRow", title: "Transcription")
        let guideRow = app.buttons["modelGuideRow"]
        reveal(guideRow, in: app)
        guideRow.tap()

        XCTAssertTrue(app.navigationBars["What can I download?"].waitForExistence(within: 15))
        let detailsLink = app.buttons["modelGuideFileDetails"]
        reveal(detailsLink, in: app)
        XCTAssertTrue(detailsLink.isHittable)
        detailsLink.tap()
        XCTAssertTrue(app.navigationBars["Model credits and file details"].waitForExistence(within: 15))
    }
}
