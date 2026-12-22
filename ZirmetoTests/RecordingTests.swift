import XCTest
import AVFoundation
import ZirmetoNotebook
import ZirmetoEngine
import ZirmetoEngineTesting
@testable import Zirmeto

/// Recording through the app graph: the Library's note mirror, the router, real CAF repair, inspection and M4A
/// compression.
@MainActor final class RecordingTests: XCTestCase {
    /// D95 saves position zero through LibraryRecordingNotes/LibraryStore while the controller is starting.
    /// The Library index and row projection must follow that mirror write and the subsequent active state.
    func testPositionZeroCommitKeepsTheActiveRecordingRowInSyncWithItsCard() async throws {
        let test = TestGraph(transcriber: FakeTranscriber(.returns([], total: 1), status: .unsupported),
                             audio: FakeAudioProcessing(duration: 2, opensAnyFile: true))
        defer { test.tearDown() }
        let graph = test.graph
        await graph.start()
        await graph.recording.start()
        await waitUntil { graph.recording.state.isActive }
        await graph.recording.controller.settle()
        await graph.library.settle()
        await graph.libraryScreen.settle()
        let id = try XCTUnwrap(graph.recording.state.noteID)
        let mirrored = try XCTUnwrap(graph.library.note(id))
        let row = try XCTUnwrap(graph.libraryScreen.content.sections.flatMap(\.rows).first { $0.id == id })
        let card = try XCTUnwrap(graph.libraryScreen.recordingCard)
        XCTAssertEqual(card.noteID, id)
        XCTAssertEqual(row.status, .recording)
        XCTAssertTrue(row.isRecording)
        XCTAssertEqual(mirrored.audio, .live)
        XCTAssertNotNil(mirrored.meetingTime.instant)
        XCTAssertEqual(row.meetingTime, mirrored.meetingTime)
        let store = try XCTUnwrap(graph.library.noteStore)
        let storedNote = await store.note(id)
        let stored = try XCTUnwrap(storedNote)
        XCTAssertEqual(stored.meetingTime, mirrored.meetingTime)
        let persisted = try XCTUnwrap(try NoteRepository(root: test.root).load().notes.first { $0.id == id })
        XCTAssertEqual(persisted.meetingTime, mirrored.meetingTime)
        XCTAssertEqual(persisted.audio, .live)

        graph.recording.controller.pause()
        graph.recording.controller.resume()
        await graph.libraryScreen.settle()
        let resumed = try XCTUnwrap(graph.libraryScreen.content.sections.flatMap(\.rows).first { $0.id == id })
        XCTAssertEqual(resumed.status, .recording)
        XCTAssertTrue(resumed.isRecording)
        XCTAssertEqual(resumed.meetingTime, mirrored.meetingTime)

        graph.recording.screen.finish()
        await waitUntil { !graph.recording.state.inProgress }
        await graph.recording.controller.settle()
        await graph.library.settle()
    }

    func testUnavailableSpeechFinishesAudioOnlyWithoutAQueueOrConsentScreen() async throws {
        for consented in [false, true] {
            let test = TestGraph(transcriber: FakeTranscriber(.returns([], total: 1), status: .unsupported))
            defer { test.tearDown() }
            let graph = test.graph
            await graph.start()
            if consented { graph.settings.recordConsent() }
            await graph.recording.start()
            await waitUntil { graph.recording.state.isActive }
            let id = try XCTUnwrap(graph.recording.state.noteID)
            graph.recording.screen.finish()
            await waitUntil { graph.router.path == [.note(id)] }
            await graph.recording.controller.settle()
            await graph.library.settle()
            XCTAssertEqual(graph.router.path, [.note(id)])
            XCTAssertEqual(graph.library.note(id)?.status, .audioOnly)
            XCTAssertNil(graph.library.note(id)?.failure)
            XCTAssertTrue(try JobRepository(root: test.root).load().isEmpty)
            try await graph.processing.reconcileOnStart(activeNoteID: nil)
            XCTAssertNil(graph.library.note(id)?.failure, "launch repair must not invent an interrupted transcription")
            XCTAssertFalse(graph.notices.library(LibraryFacts(liveNotes: 1, audioOnly: true)).contains { $0.kind == .dlRecordNow })
        }
    }

    /// Two seconds of a tone in the recorder's format: 48 kHz 16-bit mono PCM in CAF.
    private func writeCapture(to url: URL) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000))
        buffer.frameLength = 96_000
        for index in 0..<96_000 { buffer.floatChannelData![0][index] = Float(sin(Double(index) * 2 * .pi * 440 / 48_000)) * 0.3 }
        try file.write(from: buffer)
    }

    func testARecordingKilledMidCaptureIsRecoveredWithAPlayableDuration() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let repository = try NoteRepository(root: test.root)
        var note = Note(title: "Killed", audioFilename: "capture.caf")
        note.status = .recording; note.audio = .live
        try repository.save(note)
        let url = repository.audioURL(for: note)
        try writeCapture(to: url)
        // The process died before the CAF header was written: the data chunk claims all two seconds.
        let bytes = try Data(contentsOf: url)
        try bytes.prefix(bytes.count * 6 / 10).write(to: url)

        await test.graph.start()
        await test.graph.library.settle()
        let recovered = try XCTUnwrap(test.graph.library.note(note.id))
        XCTAssertEqual(recovered.audio, .plain)
        XCTAssertGreaterThan(recovered.duration, 1)
        XCTAssertLessThan(recovered.duration, 2)
        XCTAssertEqual(test.graph.recording.recovered.map(\.noteID), [note.id])
        let banner = try XCTUnwrap(test.graph.notices.library(LibraryFacts(loading: true)).first { $0.kind == .recovered })
        XCTAssertEqual(BannerCopy.title(banner), "1 recording recovered")
        XCTAssertEqual(banner.args.count, 1)
        XCTAssertFalse(test.graph.processing.state.isQueued(note.id), "recovery never queues")
    }

    func testADirectoryThatKeptItsAudioIsRebuiltBeforeTheLibraryLoads() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let id = UUID()
        let folder = test.root.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeCapture(to: folder.appendingPathComponent("capture.caf"))

        await test.graph.start()
        let note = try XCTUnwrap(test.graph.library.note(id))
        XCTAssertTrue(note.title.hasPrefix("Recovered recording "))
        XCTAssertEqual(note.origin, .recovered)
        XCTAssertEqual(note.duration, 2, accuracy: 0.01)
        XCTAssertEqual(test.graph.library.unreadableCount, 0)
        XCTAssertEqual(test.graph.recording.recovered.map(\.noteID), [id], "reported as a recovered recording")
    }

    func testFinishingARecordingOpensItsNoteCompressesAndQueuesIt() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let graph = test.graph
        await graph.start()
        graph.settings.recordConsent()
        graph.settings.identifySpeakers = false

        await graph.recording.start()
        XCTAssertTrue(graph.router.path.last == .recording || graph.router.path.last?.noteID != nil)
        await waitUntil { graph.recording.state.isActive }
        let id = try XCTUnwrap(graph.recording.state.noteID)
        await waitUntil { graph.router.path == [.note(id)] }
        XCTAssertEqual(graph.library.note(id)?.audio, .live, "the Library shows the recording at once")
        XCTAssertEqual(graph.recording.screen.title, "Voice note 7 Oct, 09:41")
        XCTAssertEqual(test.liveActivity.started.map(\.noteID), [id])

        graph.recording.screen.finish()
        await waitUntil { graph.router.path == [.note(id)] }
        await graph.recording.controller.settle()
        await graph.library.settle()
        let note = try XCTUnwrap(graph.library.note(id))
        XCTAssertEqual(note.audio, .plain)
        XCTAssertEqual(note.title, "Voice note 7 Oct, 09:41")
        XCTAssertEqual(note.audioFilename, "audio.m4a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: test.root.appendingPathComponent(id.uuidString).appendingPathComponent("capture.caf").path))
        await waitUntil { graph.processing.state.isQueued(id) || graph.processing.state.isRunning(id) || graph.library.note(id)?.status == .ready }
    }

    /// Android's `RecordingController.next`: with the speech model installed nothing needs consent, so a finished
    /// recording is queued even though no consent was ever recorded.
    func testAFinishedRecordingIsQueuedWhenTheModelIsInstalledWithoutRecordedConsent() async throws {
        let test = TestGraph(transcriber: FakeTranscriber(.frozen(done: 1, total: 2))); defer { test.tearDown() }
        let graph = test.graph
        await graph.start()
        graph.settings.identifySpeakers = false
        XCTAssertNil(graph.settings.modelsConsentAt)

        await graph.recording.start()
        await waitUntil { graph.recording.state.isActive }
        let id = try XCTUnwrap(graph.recording.state.noteID)
        graph.recording.screen.finish()
        await waitUntil { graph.processing.state.isRunning(id) }
        XCTAssertEqual(graph.router.path, [.note(id)], "nothing to ask")
        graph.processing.stopAll()
    }

    func testAFinishedRecordingWithoutConsentOrInstalledModelOffersTheDownload() async throws {
        let test = TestGraph(transcriber: FakeTranscriber(.returns([], total: 1), status: .notDownloaded))
        defer { test.tearDown() }
        let graph = test.graph
        await graph.start()

        await graph.recording.start()
        await waitUntil { graph.recording.state.isActive }
        let id = try XCTUnwrap(graph.recording.state.noteID)
        graph.recording.screen.finish()
        await waitUntil { graph.router.path == [.note(id), .modelDownload(noteID: id)] }
        await graph.recording.controller.settle()
        XCTAssertNil(graph.processing.state.jobs[id], "asking queues nothing")
        XCTAssertEqual(graph.library.note(id)?.status, .audioOnly)
    }

    func testTheLiveActivityButtonsControlTheRecording() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let graph = test.graph
        await graph.start()
        await graph.recording.start()
        await waitUntil { graph.recording.state.isActive }
        let id = try XCTUnwrap(graph.recording.state.noteID)
        RecordingIntentRouter.perform(.pause, noteID: UUID().uuidString)
        XCTAssertNil(graph.recording.state.activeRecording?.pause, "an activity of another recording does nothing")
        RecordingIntentRouter.perform(.pause, noteID: id.uuidString)
        XCTAssertEqual(graph.recording.state.activeRecording?.pause, .user)
        XCTAssertEqual(test.liveActivity.updates.last?.isPaused, true)
        RecordingIntentRouter.perform(.resume, noteID: id.uuidString)
        XCTAssertNil(graph.recording.state.activeRecording?.pause)
        graph.router.dismissRecording(activeNoteID: id)
        XCTAssertTrue(graph.router.path.isEmpty)
        graph.recording.returnToRecording()
        XCTAssertEqual(graph.router.path, [.note(id)])
        RecordingIntentRouter.perform(.finish, noteID: id.uuidString)
        await waitUntil { !graph.recording.state.inProgress }
        XCTAssertEqual(graph.router.path, [.note(id)])
        XCTAssertFalse(test.liveActivity.isRunning)
    }

    /// Finding 1: Leaving `.recording` setup via iPhone Back or iPad sidebar cancels `pendingStart`, while keeping
    /// `.recording` on the stack during an intentional Settings round trip preserves it.
    func testLeavingRecordingSetupCancelsPendingStartInBothLayoutsWhilePreservingSettingsRoundTrip() async throws {
        // 1. Compact stack (iPhone Back / swipe-back)
        do {
            let test = TestGraph(); defer { test.tearDown() }
            test.microphone.access = .denied
            test.microphone.answer = false
            let graph = test.graph
            await graph.start()
            graph.router.isSplit = false

            await graph.recording.start()
            XCTAssertEqual(graph.router.path, [.recording])
            XCTAssertTrue(graph.recording.screen.pendingStart)

            // Native Back / swipe-back removes `.recording` from `router.path`.
            graph.router.path.removeLast()
            XCTAssertFalse(graph.recording.screen.pendingStart)

            test.microphone.access = .granted
            graph.recording.appActivityChanged(isActive: true)
            await graph.recording.controller.settle()
            XCTAssertEqual(graph.recording.state, .idle, "granting permission later must not start recording off screen")
            XCTAssertTrue(graph.router.path.isEmpty)
        }

        // 2. Split view (iPad sidebar replacing `.recording` with another meeting)
        do {
            let test = TestGraph(); defer { test.tearDown() }
            test.microphone.access = .denied
            test.microphone.answer = false
            let graph = test.graph
            await graph.start()
            graph.router.isSplit = true
            let otherID = UUID()

            await graph.recording.start()
            XCTAssertEqual(graph.router.path, [.recording])
            XCTAssertTrue(graph.recording.screen.pendingStart)

            graph.router.show(.note(otherID))
            XCTAssertEqual(graph.router.path, [.note(otherID)])
            XCTAssertFalse(graph.recording.screen.pendingStart)

            test.microphone.access = .granted
            graph.recording.appActivityChanged(isActive: true)
            await graph.recording.controller.settle()
            XCTAssertEqual(graph.recording.state, .idle, "iPad sidebar navigation cancels pending start")
            XCTAssertEqual(graph.router.path, [.note(otherID)])
        }

        // 3. Intentional Settings round trip (`.recording` stays on the stack)
        do {
            let test = TestGraph(); defer { test.tearDown() }
            test.microphone.access = .denied
            test.microphone.answer = false
            let graph = test.graph
            await graph.start()

            await graph.recording.start()
            XCTAssertEqual(graph.router.path, [.recording])
            XCTAssertTrue(graph.recording.screen.pendingStart)

            graph.recording.appActivityChanged(isActive: false)
            test.microphone.access = .granted
            graph.recording.appActivityChanged(isActive: true)
            await waitUntil { graph.recording.state.isActive }
            let id = try XCTUnwrap(graph.recording.state.noteID)
            XCTAssertEqual(graph.router.path, [.note(id)], "returning from Settings starts and opens the new capture")
            graph.recording.screen.finish()
            await waitUntil { !graph.recording.state.inProgress }
            await graph.recording.controller.settle()
        }
    }

    /// Finding 2: After an automatic microphone stop that retained audio, pressing Record uses the transient `.recording`
    /// setup route and opens the new capture rather than staying on the previous failed meeting.
    func testStartingAFreshCaptureAfterAutomaticStopOpensTheNewMeeting() async throws {
        let test = TestGraph(transcriber: FakeTranscriber(.returns([], total: 1), status: .unsupported))
        defer { test.tearDown() }
        let graph = test.graph
        await graph.start()

        await graph.recording.start()
        await waitUntil { graph.recording.state.isActive }
        let firstID = try XCTUnwrap(graph.recording.state.noteID)
        XCTAssertEqual(graph.router.path, [.note(firstID)])

        test.capture.send(.failed)
        await waitUntil { graph.recording.screen.ended?.noteID == firstID }
        await graph.recording.controller.settle()
        XCTAssertEqual(graph.router.path, [.note(firstID)])

        // Return to library, then press Record again for a fresh capture.
        graph.router.popToLibrary()
        await graph.recording.start()
        await waitUntil { graph.recording.state.isActive }
        let secondID = try XCTUnwrap(graph.recording.state.noteID)
        XCTAssertNotEqual(secondID, firstID)
        await waitUntil { graph.router.path == [.note(secondID)] }
        XCTAssertEqual(graph.router.path, [.note(secondID)], "fresh capture replaces setup route with new meeting")

        graph.recording.screen.finish()
        await waitUntil { !graph.recording.state.inProgress }
        await graph.recording.controller.settle()
    }

    /// Finding 5 & 6: While sealing (`.finishing`) is held, renaming preserves the user's title over the captured title
    /// and All meetings dismisses the finishing note immediately.
    func testHeldFinishPreservesUserRenameAndAllowsDismissal() async throws {
        let test = TestGraph(transcriber: FakeTranscriber(.returns([], total: 1), status: .unsupported))
        defer { test.tearDown() }
        let graph = test.graph
        await graph.start()

        await graph.recording.start()
        await waitUntil { graph.recording.state.isActive }
        let id = try XCTUnwrap(graph.recording.state.noteID)
        await waitUntil { graph.router.path == [.note(id)] }

        let enteredStop = AsyncStream.makeStream(of: Void.self)
        let releaseStop = AsyncStream.makeStream(of: Void.self)
        test.capture.onStop = {
            enteredStop.continuation.yield(())
            var iter = releaseStop.stream.makeAsyncIterator()
            _ = await iter.next()
        }

        graph.recording.screen.finish()
        var enteredIter = enteredStop.stream.makeAsyncIterator()
        _ = await enteredIter.next()
        XCTAssertEqual(graph.recording.state, .finishing(noteID: id))

        // Finding 5: Rename saved while `.finishing` is held must survive sealing.
        XCTAssertTrue(graph.libraryScreen.rename(id, to: "Renamed while saving"))
        XCTAssertEqual(graph.library.note(id)?.title, "Renamed while saving")

        // Finding 6: All meetings (`minimise()`) while `.finishing` is held must dismiss `.note(id)` immediately.
        graph.recording.screen.minimise()
        XCTAssertTrue(graph.router.path.isEmpty, "All meetings dismisses the finishing note while sealing is held")

        releaseStop.continuation.yield(())
        await waitUntil { !graph.recording.state.inProgress }
        await graph.recording.controller.settle()
        await graph.library.settle()

        let sealed = try XCTUnwrap(graph.library.note(id))
        XCTAssertEqual(sealed.title, "Renamed while saving", "sealing must not overwrite a rename saved while finishing")
        XCTAssertEqual(sealed.titleSource, .user)
        XCTAssertTrue(graph.router.path.isEmpty, "dismissed finishing screen stays dismissed after sealing completes")
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() && clock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out")
    }
}
