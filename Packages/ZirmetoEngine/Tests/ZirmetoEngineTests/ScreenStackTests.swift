import Foundation
import Testing
import ZirmetoEngine

/// The stack rules the app's `Router` carries out: how the Library opens screens on a phone and in split view, how
/// notes are popped to and closed, what a note screen's session keeps, and what the scene keeps of the stack.
@Suite struct ScreenStackTests {
    let a = UUID(), b = UUID()

    @Test func theLibraryPushesOnPhonesAndReplacesTheDetailInSplitView() {
        var screens = ScreenStack()
        screens.show(.note(a))
        screens.show(.settings)
        #expect(screens.stack == [.library, .note(a), .settings])
        screens.isSplit = true
        screens.show(.note(b))
        #expect(screens.path == [.note(b)])
    }

    @Test func aNewRecordedOrImportedNoteReplacesTheSplitDetailAndSelection() {
        let paths: [[Route]] = [[.settings], [.note(a), .savedVoices]]
        for path in paths {
            var screens = ScreenStack(path: path, isSplit: true)
            screens.openNote(b)
            #expect(screens.path == [.note(b)])
            #expect(screens.selectedNoteID == b)
            #expect(screens.hidesBackButton(.note(b)))
            screens.offerModelDownload(for: b)
            #expect(screens.path == [.note(b), .modelDownload(noteID: b)])
            #expect(screens.selectedNoteID == b)
        }
    }

    @Test func reopeningTheSameRouteHasANewRequestButEditsAndPoppingBackKeepIt() throws {
        var screens = ScreenStack(isSplit: true)
        screens.show(.note(a, query: "Thursday"))
        let first = screens.session(a).opening
        #expect(first > 0)
        screens.markStarted(a)
        screens.keepSearch("changed", for: a)
        screens.push(.settings)
        screens.openNote(a)
        #expect(screens.session(a).opening == first)
        #expect(screens.session(a).search == "changed")
        screens.show(.note(a, query: "Thursday"))
        #expect(screens.path == [.note(a, query: "Thursday")])
        #expect(screens.session(a).opening != first)
        #expect(!screens.session(a).started && screens.session(a).search == nil)
        let second = screens.session(a).opening
        screens.show(.note(a, query: "Thursday"))
        #expect(screens.session(a).opening != second, "equal route values are still distinct requests")
        var restored = ScreenStack()
        restored.restore(screens.encodedPath)
        #expect(restored.session(a).opening == 0, "request identities are never persisted")
    }

    @Test func inSplitViewTheDetailsFirstScreenIsSelectedAndHasNoBackButton() {
        var screens = ScreenStack(path: [.note(a), .savedVoices])
        #expect(screens.selectedNoteID == nil, "a phone has no selection")
        #expect(!screens.hidesBackButton(.note(a)))
        screens.isSplit = true
        #expect(screens.selectedNoteID == a)
        #expect(screens.hidesBackButton(.note(a)))
        #expect(!screens.hidesBackButton(.savedVoices), "a screen pushed over it goes back to it")
        screens.path = [.note(a, query: "Thursday", start: .documentInfo)]
        #expect(screens.hidesBackButton(.note(a)), "a fresh payload is still the same split-view root screen")
        #expect(!screens.hidesBackButton(.note(b)))
        screens.show(.settings)
        #expect(screens.selectedNoteID == nil)
        #expect(screens.hidesBackButton(.settings))
    }

    @Test func closingANotePopsItAndTheScreensAboveIt() {
        var screens = ScreenStack(path: [.note(a), .savedVoices])
        screens.close(noteID: b)
        #expect(screens.path == [.note(a), .savedVoices])
        screens.close(noteID: a)
        #expect(screens.path == [])
    }

    // ports: DeepLinksTest#anImportedNoteGoesOnTopWithTheLibraryUnderIt
    /// An imported or recorded note opens on top, or is popped to when it is open already: never a second entry.
    @Test func anOpenedNoteGoesOnTopOrIsPoppedTo() {
        var screens = ScreenStack()
        screens.openNote(a)
        #expect(screens.stack == [.library, .note(a)])
        screens.push(.modelDownload(noteID: a))
        screens.openNote(a)
        #expect(screens.stack == [.library, .note(a)], "no second entry for the same note")
        screens.path = [.note(a, query: "word"), .settings]
        screens.openNote(a)
        #expect(screens.path == [.note(a, query: "word")], "the open screen keeps its query")
    }

    @Test func theModelDownloadOpensOverTheNoteOnlyWhileItIsOnTop() {
        var screens = ScreenStack(path: [.note(a)])
        screens.offerModelDownload(for: a)
        #expect(screens.path == [.note(a), .modelDownload(noteID: a)])
        screens.path = [.note(a), .settings]
        screens.offerModelDownload(for: a)
        #expect(screens.path == [.note(a), .settings])
        screens.path = [.note(a, query: "launch", start: .documentInfo)]
        screens.offerModelDownload(for: a)
        #expect(screens.path.last == .modelDownload(noteID: a), "a note opened with a query or a start action is the same screen")
    }

    // ports: NoteViewModelTest#aRowStartedFromTheLibraryRunsOnceOnly
    @Test func aStartActionRunsOnceForTheScreenAndAgainForAFreshOpen() {
        var screens = ScreenStack()
        screens.show(.note(a, start: .documentInfo))
        #expect(!screens.session(a).started)
        screens.markStarted(a)
        screens.push(.savedVoices)
        screens.openNote(a)
        #expect(screens.session(a).started, "popping back to the screen keeps it")
        screens.popToLibrary()
        #expect(screens.session(a) == NoteSession(), "the session leaves with the screen")
        screens.show(.note(a, start: .documentInfo))
        #expect(!screens.session(a).started, "a fresh open runs it")
    }

    @Test func recordingSetupReplacesWithItsNoteAndIsNotPersisted() {
        var screens = ScreenStack()
        screens.show(.recording)
        #expect(screens.path == [.recording])
        var restored = ScreenStack()
        restored.restore(screens.encodedPath)
        #expect(restored.path.isEmpty, "transient recording setup is never persisted across launches")

        screens.replaceRecording(with: a)
        #expect(screens.path == [.note(a)])
        #expect(screens.session(a).opening > 0)

        screens.show(.recording)
        screens.popRecording()
        #expect(screens.path == [.note(a)])
    }

    // ports: NoteViewModelTest#searchFromTheLibraryIsPrefilledAndStepsThroughMatches
    /// The kept stack carries no start action and each note's search as the user left it: changed, or closed.
    @Test func theKeptStackCarriesTheSearchesAndNoStartAction() {
        var screens = ScreenStack()
        screens.push(.note(a, query: "word", start: .export(.subtitles)))
        screens.push(.note(b, query: "other"))
        screens.keepSearch("words", for: a)
        screens.keepSearch(nil, for: b)
        var restored = ScreenStack()
        restored.restore(screens.encodedPath)
        #expect(restored.path == [.note(a, query: "words"), .note(b)])
    }

    @Test func aRestoreLeavesAnOpenStackAndAnUnreadableOneAlone() {
        var screens = ScreenStack(path: [.trash])
        screens.restore(ScreenStack(path: [.settings]).encodedPath)
        #expect(screens.path == [.trash])
        var empty = ScreenStack()
        empty.restore(Data("garbage".utf8))
        #expect(empty.path == [])
    }

    @Test func theBackLabelOfANoteComesFromTheScreenBelowWhateverItWasOpenedWith() {
        let screens = ScreenStack(path: [.settings, .note(a, query: "word", start: .rename)])
        #expect(screens.below(noteID: a) == .settings)
        #expect(screens.below(noteID: b) == nil)
        #expect(screens.below(.settings) == .library)
    }

    @Test func settingAStackRootsItAndKeepsTheSharedBottom() {
        var screens = ScreenStack(path: [.settings, .licenses])
        screens.markStarted(a)
        screens.set([.settings, .savedVoices])
        #expect(screens.path == [.settings, .savedVoices])
        #expect(screens.sessions.isEmpty, "no session without its screen")
    }
}

@Suite struct NoteStartActionTests {
    /// The Library's start actions are the Note screen's own effects.
    @Test func eachStartActionIsANoteEffect() {
        #expect(NoteStartAction.export(.subtitles).effect == .exportTranscript(.subtitles))
        #expect(NoteStartAction.documentInfo.effect == .documentInfo)
        #expect(NoteStartAction.rename.effect == .rename)
    }
}
