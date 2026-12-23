import XCTest

/// The model download screen on a device without Apple's speech model or the speaker models: a Transcribe opens the
/// consent, its guide link opens the offline model guide, its details link opens Model credits and file details directly
/// in one tap, "Not now" goes back to the note without transcribing, and "Download and transcribe" transcribes the note.
/// Nothing is downloaded: the models are faked. Where the system has no Apple speech (`DeviceUnderTest`), the device is
/// a Parakeet one, whose download the screen then shows.
final class ModelDownloadFlowTests: XCTestCase {
    /// With `parakeet` the fake transcriber stands for Parakeet Ultra, as on a device that can hold it.
    @MainActor private func launchWithoutModels(parakeet: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed", "library", "--models-missing"]
            + (parakeet ? ["--parakeet"] : [])
        app.launchAndWait()
        XCTAssertTrue(app.textFields["librarySearch"].waitForExistence(within: 15))
        return app
    }

    @MainActor private func transcribeTheWalk(_ app: XCUIApplication) {
        // The download banner pushes this row down; scroll it clear of the floating notice and capture bar.
        XCTAssertTrue(app.otherElements["banner.DL_RECORD_NOW"].waitForExistence(within: 5))
        let row = app.scrolledLibraryRow("Thoughts from the morning walk")
        row.tap()
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(within: 5))
        app.buttons["Transcribe"].tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 5))
    }

    // ports: ModelDownloadFlowTest#notDownloadedRowOpensTheConsentAndNotNowGoesBack
    @MainActor func testTranscribeOpensTheConsentItsGuideAndDetailsOpenAndNotNowGoesBack() {
        let app = launchWithoutModels(parakeet: !DeviceUnderTest.appleSpeech)
        transcribeTheWalk(app)
        XCTAssertTrue(app.buttons["Download and transcribe"].exists)
        XCTAssertTrue(part(app, "Telling speakers apart").label.hasSuffix("65 MB"))
        let language = app.staticTexts["speechLanguageLine"]
        if DeviceUnderTest.appleSpeech {
            XCTAssertTrue(app.staticTexts["Speech recognition"].exists, "iOS does not tell the size of Apple's assets")
            XCTAssertFalse(app.staticTexts["modelDownloadRemaining"].exists, "no remaining total without the speech size")
            // D59 (2): Apple Speech hears only the language set in Settings, so the screen names it and where to change it.
            XCTAssertTrue(language.exists)
            XCTAssertTrue(language.label.hasPrefix("Zirmeto recognises speech in "), language.label)
            XCTAssertTrue(language.label.hasSuffix(". To transcribe another language, change it in Settings › Speech language."),
                          language.label)
            let name = language.label.dropFirst("Zirmeto recognises speech in ".count).prefix { $0 != "." }
            XCTAssertTrue(!name.isEmpty && !name.contains("-") && !name.contains("_"),
                          "the language's name, as Settings shows it, not its code: \(name)")
        } else {
            XCTAssertEqual(part(app, "Speech recognition").label, "Speech recognition, 466 MB")
            XCTAssertTrue(app.staticTexts["modelDownloadRemaining"].label.contains("560\u{00A0}MB left to download"))
            XCTAssertFalse(language.exists, "Parakeet hears the language")
        }

        // Open the offline guide on its own line, then file details from its end, then back out to the download screen.
        let guideLink = app.buttons["modelDownloadGuide"]
        XCTAssertTrue(guideLink.waitForExistence(within: 5))
        XCTAssertEqual(guideLink.label, "What can I download?")
        guideLink.tap()
        XCTAssertTrue(app.navigationBars["What can I download?"].waitForExistence(within: 15))
        let guideDetails = app.buttons["modelGuideFileDetails"]
        app.scroll { guideDetails.exists && guideDetails.isHittable && app.frame.contains(guideDetails.frame) }
        XCTAssertTrue(guideDetails.waitForExistence(within: 5))
        guideDetails.tap()
        XCTAssertTrue(app.navigationBars["Model credits and file details"].waitForExistence(within: 15))
        app.navigationBars["Model credits and file details"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["What can I download?"].waitForExistence(within: 15))
        app.navigationBars["What can I download?"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))

        // Open file details directly in one tap from the inline link after the space/checksum sentence.
        let sources = app.buttons["modelDownloadSources"]
        app.scroll { sources.exists && sources.isHittable && app.frame.contains(sources.frame) }
        XCTAssertTrue(sources.waitForExistence(within: 5))
        XCTAssertTrue(sources.label.contains("Model credits and file details"), sources.label)
        sources.tap()
        XCTAssertTrue(app.navigationBars["Model credits and file details"].waitForExistence(within: 15))
        app.navigationBars["Model credits and file details"].buttons.element(boundBy: 0).tap()

        XCTAssertTrue(app.staticTexts["modelDownloadWait"].waitForExistence(within: 5))
        XCTAssertTrue(app.staticTexts["modelDownloadWait"].label.contains("Zirmeto keeps your recording."))

        let notNow = app.buttons["modelDownloadNotNow"]
        XCTAssertTrue(notNow.waitForExistence(within: 5))
        notNow.tap()
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(within: 5), "back on the note, still audio only")
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForNonExistence(within: 5))
    }

    // ports: ModelDownloadViewModelTest#showsTheMissingPartsWithTheirSizesAndTheSpaceTheInstallNeeds (on the screen)
    /// On a Parakeet device each part shows its download by the shared transfer size rule, and the screen shows the
    /// Parakeet benefit, the offline guide link, remaining transfer, free space needed and one-tap file details.
    @MainActor func testAParakeetDeviceShowsEachPartsDownloadAndTheTotal() {
        let app = launchWithoutModels(parakeet: true)
        transcribeTheWalk(app)
        XCTAssertTrue(app.staticTexts["modelDownloadBenefit"].label.contains("Parakeet Ultra lets you transcribe offline in 25 European languages"))
        XCTAssertTrue(app.buttons["modelDownloadGuide"].exists)
        XCTAssertEqual(part(app, "Speech recognition").label, "Speech recognition, 466 MB")
        XCTAssertEqual(part(app, "Telling speakers apart").label, "Telling speakers apart, 65 MB")
        XCTAssertEqual(part(app, "Recognising saved voices").label, "Recognising saved voices, 28 MB")
        // A fresh transfer includes the shared speech detector (559,414,629 B -> 560 MB decimal). Keep the unit beside the figure.
        XCTAssertEqual(app.staticTexts["modelDownloadRemaining"].label, "560\u{00A0}MB left to download")
        let sources = app.buttons["modelDownloadSources"]
        XCTAssertTrue(sources.exists)
        XCTAssertTrue(sources.label.contains("Needs about 1.2 GB free to install. Each file is checked before it’s used."), sources.label)
        XCTAssertTrue(sources.label.contains("Model credits and file details"), sources.label)
        XCTAssertFalse(app.staticTexts["speechLanguageLine"].exists, "Parakeet hears the language")
        XCTAssertTrue(app.buttons["Download and transcribe"].exists)
        XCTAssertTrue(app.staticTexts["modelDownloadWait"].exists)
    }

    @MainActor private func part(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }

    @MainActor func testCloseKeepsTheRecordingAndCanReopenTheOffer() {
        let app = launchWithoutModels(parakeet: true)
        transcribeTheWalk(app)
        app.buttons["closeModelDownload"].tap()
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(within: 15))
        XCTAssertFalse(app.staticTexts["modelDownloadTitle"].exists)
        app.buttons["Transcribe"].tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))
    }

    @MainActor func testDownloadAndTranscribeTranscribesTheNote() {
        let app = launchWithoutModels(parakeet: !DeviceUnderTest.appleSpeech)
        transcribeTheWalk(app)
        app.buttons["Download and transcribe"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "What if being productive")).firstMatch
            .waitForExistence(within: 15))
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForNonExistence(within: 5))
    }

    @MainActor func testStandaloneConsentButtonMatchesRemainingTransferAfterPartialDownload() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-testing", "--reset-test-data", "--seed", "library",
            "--models-missing", "--stage-partial-speaker-download"
        ]
        app.launchAndWait()
        XCTAssertTrue(app.textFields["librarySearch"].waitForExistence(within: 15))
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(within: 5))
        let speakersRow = app.buttons["speakersRow"]
        XCTAssertTrue(speakersRow.waitForExistence(within: 5))
        speakersRow.tap()
        XCTAssertTrue(app.navigationBars["Speakers"].waitForExistence(within: 15))
        XCTAssertTrue(app.waitForSettingsPage("speakers"))
        let tellApartRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Telling speakers apart")).firstMatch
        app.scroll { tellApartRow.exists && tellApartRow.isHittable && app.frame.contains(tellApartRow.frame) }
        XCTAssertTrue(tellApartRow.waitForExistence(within: 5))
        tellApartRow.tap()

        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))
        let remainingLine = app.staticTexts["modelDownloadRemaining"]
        XCTAssertTrue(remainingLine.waitForExistence(within: 5))
        let primaryButton = app.buttons["modelDownloadPrimary"]
        XCTAssertTrue(primaryButton.waitForExistence(within: 5))

        let suffix = " left to download"
        XCTAssertTrue(remainingLine.label.hasSuffix(suffix), remainingLine.label)
        let remainingAmount = String(remainingLine.label.dropLast(suffix.count))
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        XCTAssertEqual(primaryButton.label, "Download \(remainingAmount)")
        XCTAssertNotEqual(remainingAmount, "92 MB", "resumed download must subtract the staged partial prefix")
        XCTAssertNotEqual(remainingAmount, "93 MB", "resumed download must subtract the staged partial prefix")
    }
}
