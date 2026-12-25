import XCTest
import ZirmetoNotebook
import ZirmetoEngine
import ZirmetoEngineTesting
@testable import Zirmeto

/// The app's player over a real library: positions saved to the note, the reload when the audio changes, and the
/// failure state.
@MainActor final class PlaybackStoreTests: XCTestCase {
    func testAPendingNoteFileStatCannotTakeThePlayerBackFromASavedVoiceSample() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let started = expectation(description: "Note file stat started")
        var finishStat: CheckedContinuation<String?, Never>?
        let playback = PlaybackStore(controller: test.graph.playback.controller, library: test.graph.library,
                                     fileSignature: { _ in
            await withCheckedContinuation { continuation in
                finishStat = continuation
                started.fulfill()
            }
        })
        playback.requestShow(note, owner: PlaybackOwner())
        await fulfillment(of: [started], timeout: 15)
        let stat = try XCTUnwrap(finishStat)
        let sampleID = UUID()
        let sample = PlaybackSource(noteID: sampleID, url: test.root.appendingPathComponent("sample.caf"), title: "Voice")
        playback.showImmediately(sample, at: 0, owner: PlaybackOwner())
        XCTAssertTrue(playback.controller.playRange(sampleID, from: 0.2, to: 1))
        XCTAssertTrue(playback.owns(sampleID))
        let playingSample = playback.state.sample

        stat.resume(returning: "note-file-signature")
        await playback.settle()
        XCTAssertTrue(playback.owns(sampleID), "Finishing the older Note request must not replace the sample")
        XCTAssertEqual(playback.state.sample, playingSample)
        XCTAssertTrue(playback.state.isPlaying)
    }

    func testLeavingBeforeFilePreparationCompletesDoesNotReopenThePlayer() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let playback = test.graph.playback, owner = PlaybackOwner()
        playback.requestShow(note, owner: owner)
        playback.leave(owner)
        await playback.settle()
        XCTAssertNil(playback.state.noteID)
        XCTAssertNil(test.playback.loadedURL)
    }

    func testANewerRequestWinsBeforeFilePreparationBegins() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let playback = test.graph.playback, oldOwner = PlaybackOwner(), owner = PlaybackOwner()
        playback.requestShow(note, owner: oldOwner)
        playback.requestShow(note, owner: owner)
        playback.leave(oldOwner)
        await playback.settle()
        XCTAssertTrue(playback.owns(note.id))
        playback.leave(owner)
        XCTAssertNil(playback.state.noteID)
    }

    func testAFinalSaveStoresThePositionAndTheLibraryPreview() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let playback = PlaybackStore(playback: test.playback, library: test.graph.library,
                                     preview: { note, position in "\(note.title) at \(Int(position))" })
        await playback.show(try XCTUnwrap(test.graph.library.note(note.id)), owner: PlaybackOwner())
        playback.seek(1)
        playback.play()
        playback.pause()
        await playback.settle()
        await test.graph.library.settle()

        let stored = try XCTUnwrap(NoteRepository(root: test.root).load().notes.first { $0.id == note.id })
        XCTAssertEqual(stored.playbackPosition, 1)
        XCTAssertEqual(stored.previewText, "Plain at 1")
        XCTAssertEqual(test.graph.library.note(note.id)?.playbackPosition, 1, "the screens show it")
    }

    func testANoteOpensAtItsSavedPositionAndTheSameScreenKeepsThePlayer() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        var note = try await seedNote(in: test)
        let saved = await test.graph.library.commit(note.id) { $0.playbackPosition = 1.5 }
        note = try XCTUnwrap(saved)
        let playback = test.graph.playback, owner = PlaybackOwner()
        await playback.show(note, owner: owner)
        XCTAssertTrue(playback.owns(note.id))
        XCTAssertEqual(playback.state.position, 1.5)
        playback.seek(1.75)
        await playback.show(note, owner: owner)
        XCTAssertEqual(playback.state.position, 1.75, "the same file is not opened again")

        playback.leave(PlaybackOwner())
        XCTAssertTrue(playback.owns(note.id), "another screen's leave does nothing")
        playback.leave(owner)
        XCTAssertNil(playback.state.noteID)
    }

    func testTheCompressedCopyReplacingTheCaptureIsOpenedWherePlaybackWas() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let library = test.graph.library, playback = test.graph.playback, owner = PlaybackOwner()
        await playback.show(try XCTUnwrap(library.note(note.id)), owner: owner)
        playback.seek(1.25)
        playback.play()

        let compressed = test.root.appendingPathComponent(note.id.uuidString).appendingPathComponent("audio.m4a")
        try Data([1]).write(to: compressed)
        let moved = await library.commit(note.id) { $0.audioFilename = "audio.m4a" }
        await playback.show(try XCTUnwrap(moved), owner: owner)

        XCTAssertEqual(test.playback.loadedURL, compressed)
        XCTAssertEqual(test.playback.position, 1.25)
        XCTAssertTrue(playback.state.isPlaying, "still playing")
    }

    func testTheSameFileWrittenAgainIsOpenedAgainWherePlaybackWas() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let library = test.graph.library, playback = test.graph.playback, owner = PlaybackOwner()
        let shown = try XCTUnwrap(library.note(note.id))
        await playback.show(shown, owner: owner)
        playback.seek(1.25)
        let url = try XCTUnwrap(library.audioURL(shown))
        try Data([1, 2, 3]).write(to: url)

        // The screen shows the note again with the same name and duration: the file's new size tells it apart.
        test.playback.loadError = CocoaError(.fileReadCorruptFile)
        await playback.show(shown, owner: owner)
        XCTAssertTrue(playback.failed(note.id), "the rewritten file was opened again")
    }

    func testAPlayerRefusedWhileARecordingRunsOpensWhenTheRecordingLetsItGo() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let playback = test.graph.playback, owner = PlaybackOwner()
        let shown = try XCTUnwrap(test.graph.library.note(note.id))
        playback.setBlocked(true)
        XCTAssertNil(NotePlayer.key(for: shown, blocked: playback.isBlocked), "the screen asks for no player")
        await playback.show(shown, owner: owner)
        XCTAssertFalse(playback.owns(note.id), "nothing opens while a recording runs")

        playback.setBlocked(false)
        let key = try XCTUnwrap(NotePlayer.key(for: shown, blocked: playback.isBlocked), "the key changes, so the screen shows it again")
        XCTAssertEqual(key.noteID, note.id)
        await playback.show(shown, owner: owner)
        XCTAssertTrue(playback.owns(note.id))
    }

    func testAFailedPositionSaveShowsNoAlert() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let playback = test.graph.playback
        await playback.show(try XCTUnwrap(test.graph.library.note(note.id)), owner: PlaybackOwner())
        // The note's directory cannot be written, so its writes fail.
        let directory = test.root.appendingPathComponent(note.id.uuidString)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        playback.seek(1)
        playback.play()
        playback.pause()
        await playback.settle()
        await test.graph.library.settle()
        XCTAssertNil(test.graph.errors.current, "dropped, as on Android: the next save counts")

        // Another edit of the note in the same state does show the alert.
        await test.graph.library.commit(note.id) { $0.title = "Renamed" }
        XCTAssertNotNil(test.graph.errors.current)
    }

    /// A final save stores the Library preview at the position (`PreviewText` through the app's `NotePreview`).
    func testAFinalSaveThroughTheAppRefreshesTheLibraryPreview() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        var note = Note(title: "Spoken", audioFilename: "audio.caf")
        note.duration = 2
        note.transcript = [TranscriptSegment(text: "First words.", start: 0, end: 1),
                           TranscriptSegment(text: "Later words.", start: 1, end: 2)]
        try NoteRepository(root: test.root).save(note)
        try Data().write(to: test.root.appendingPathComponent(note.id.uuidString).appendingPathComponent("audio.caf"))
        await test.graph.start()
        let playback = test.graph.playback
        await playback.show(try XCTUnwrap(test.graph.library.note(note.id)), owner: PlaybackOwner())
        playback.seek(1.5)
        playback.play()
        playback.pause()
        await playback.settle()
        await test.graph.library.settle()
        XCTAssertEqual(test.graph.library.note(note.id)?.previewText, "…words.", "from the word playing at 1.5 s")
    }

    func testAFileThatCannotBePlayedShowsAsFailedForItsNote() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        test.playback.loadError = CocoaError(.fileReadCorruptFile)
        let playback = test.graph.playback
        await playback.show(try XCTUnwrap(test.graph.library.note(note.id)), owner: PlaybackOwner())
        XCTAssertTrue(playback.failed(note.id))
        XCTAssertFalse(playback.owns(note.id))
        XCTAssertNil(test.graph.errors.current, "no global alert")
    }

    func testASpeakerSampleDoesNotMoveTheSavedPosition() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = try await seedNote(in: test)
        let playback = test.graph.playback
        await playback.show(try XCTUnwrap(test.graph.library.note(note.id)), owner: PlaybackOwner())
        playback.seek(0.5)
        XCTAssertTrue(playback.playSample(note, from: 1, to: 1.8))
        XCTAssertNotNil(playback.state.sample)
        playback.stopSample()
        await playback.settle()
        await test.graph.library.settle()
        XCTAssertNil(playback.state.sample)
        XCTAssertFalse(playback.state.isPlaying)
        XCTAssertEqual(test.graph.library.note(note.id)?.playbackPosition, 0.5)
    }

    /// Event-gated regression test exercising `PlaybackStore`: starting playback while an exclusive writer lease
    /// is publishing `audio.m4a` and deleting `capture.caf` waits on `AudioSourceLeases`, opens the authoritative
    /// `audio.m4a` from `NoteStore` even when the caller holds a stale `capture.caf` snapshot, retains its reader
    /// lease while owning the player, and releases it on `leave`.
    func testPlaybackWaitsForWriterPublicationOpensAuthoritativeM4AAndRetainsLeaseUntilLeaving() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let noteStore = try NoteStore(root: test.root)
        let library = LibraryStore(noteStore: noteStore) { _ in }
        var initial = Note(title: "Preserved", audioFilename: RecordingController.captureFilename)
        initial.duration = 2
        try await noteStore.create(initial)
        let noteDir = noteStore.directory(for: initial.id)
        let cafURL = noteDir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = noteDir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("caf-pcm".utf8).write(to: cafURL)
        library.adopt(initial)
        XCTAssertEqual(library.note(initial.id)?.audioFilename, RecordingController.captureFilename)

        let audioLeases = AudioSourceLeases()
        let playback = PlaybackStore(playback: test.playback, library: library, audioLeases: audioLeases)
        let owner = PlaybackOwner()

        // Hold an exclusive writer reservation simulating in-flight post-transcription M4A publication.
        let writerLease = try XCTUnwrap(audioLeases.tryAcquireWriter(initial.id))

        // Start playback with the stale `capture.caf` note snapshot while publication is in flight.
        playback.requestShow(initial, owner: owner)
        while audioLeases.waitingReaderCount(for: initial.id) == 0 {
            await Task.yield()
        }
        XCTAssertNil(test.playback.loadedURL, "playback must wait for writer publication before opening audio")

        // Complete publication in `NoteStore` and remove `capture.caf` while `library`'s mirror stays stale.
        try await noteStore.mutate(initial.id) { stored in
            stored.audioFilename = RecordingController.compressedFilename
            stored.duration = 2.5
        }
        try Data("m4a-bytes".utf8).write(to: m4aURL)
        try FileManager.default.removeItem(at: cafURL)
        XCTAssertEqual(library.note(initial.id)?.audioFilename, RecordingController.captureFilename,
                       "mirror remains stale")

        writerLease.release()
        await playback.settle()

        XCTAssertEqual(test.playback.loadedURL, m4aURL,
                       "playback must open authoritative audio.m4a after writer publication")
        XCTAssertTrue(playback.owns(initial.id))
        XCTAssertTrue(audioLeases.isLeased(initial.id),
                      "playback must retain its reader lease while owning the player")
        XCTAssertNil(audioLeases.tryAcquireWriter(initial.id),
                     "writer reservation must be rejected while playback holds its reader lease")

        playback.leave(owner)
        XCTAssertFalse(audioLeases.isLeased(initial.id),
                       "playback must release its reader lease once it leaves")
        let afterLeaveWriter = audioLeases.tryAcquireWriter(initial.id)
        XCTAssertNotNil(afterLeaveWriter)
        afterLeaveWriter?.release()
    }

    /// A two-second note with an audio file, then the launch that loads it.
    private func seedNote(in test: TestGraph) async throws -> Note {
        var note = Note(title: "Plain", audioFilename: "audio.caf")
        note.duration = 2
        try NoteRepository(root: test.root).save(note)
        try Data().write(to: test.root.appendingPathComponent(note.id.uuidString).appendingPathComponent("audio.caf"))
        await test.graph.start()
        return note
    }
}
