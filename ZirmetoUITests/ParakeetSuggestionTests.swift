import XCTest

final class ParakeetSuggestionTests: XCTestCase {
    private let walk = "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"
    private let title = "Get better transcripts with Parakeet Ultra"

    @MainActor func testSettingsSuggestionOpensTheSpeechOnlyConsentPlan() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed-test-data", "--d78", "--d78-capable"]
        app.launchAndWait()
        app.buttons["settingsButton"].tap()
        app.buttons["transcriptionRow"].tap()
        XCTAssertTrue(app.buttons["downloadParakeet"].waitForExistence(within: 15))
        let download = app.buttons["downloadParakeet"]
        app.scroll { download.exists && download.isHittable }
        download.tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))
        let speech = app.staticTexts["Speech recognition"].firstMatch
        XCTAssertTrue(speech.waitForExistence(within: 15))
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Telling speakers apart")).firstMatch.exists, "The optional Parakeet download does not add speaker-model downloads")
    }

    @MainActor func testThreeGigabyteDeviceUsesCohereWithoutAnUpgradeSuggestion() {
        transcribeWithCohereOnAThreeGigabyteDevice()
    }

    /// The iOS 18 facts: a 3 GB device still uses Cohere Transcribe 2 Nano (Whistle is retired, Parakeet requires >= 4 GB).
    @MainActor func testWithoutAppleSpeechAThreeGigabyteDeviceStillUsesCohere() {
        transcribeWithCohereOnAThreeGigabyteDevice(["--ios18-platform"])
    }

    @MainActor private func transcribeWithCohereOnAThreeGigabyteDevice(_ arguments: [String] = []) {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data", "--seed-test-data", "--d78", "--open-fixture", walk]
            + arguments
        app.launchAndWait()
        let transcribe = app.buttons["Transcribe"].firstMatch
        XCTAssertTrue(transcribe.waitForExistence(within: 15))
        transcribe.tap()
        XCTAssertTrue(app.descendants(matching: .any)["turn-w0"].waitForExistence(within: 15))
        XCTAssertFalse(app.staticTexts[title].exists)
        let back = app.navigationBars.buttons.firstMatch
        back.tap()
        XCTAssertTrue(app.buttons["settingsButton"].waitForExistence(within: 15))
        app.buttons["settingsButton"].tap()
        XCTAssertTrue(app.waitForSettingsPage("map"))
        XCTAssertFalse(app.staticTexts[title].exists)
        let transcription = app.buttons["transcriptionRow"]
        XCTAssertTrue(transcription.waitForExistence(within: 15))
        transcription.tap()
        XCTAssertTrue(app.buttons["chooseCohereNano"].waitForExistence(within: 15))
        XCTAssertFalse(app.buttons["chooseWhistle"].exists)
        XCTAssertFalse(app.staticTexts["Parakeet Ultra"].exists)
    }
}
