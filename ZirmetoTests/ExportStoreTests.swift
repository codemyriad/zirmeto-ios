import XCTest
import ZirmetoCore
import ZirmetoEngineTesting
import ZirmetoNotebook
import ZirmetoEngine
@testable import Zirmeto

@MainActor final class ExportStoreTests: XCTestCase {
    func testATranscriptExportShowsTheLatestEditAndIsRemovedWhenTheShareSheetCloses() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        var note = Note(title: "Meeting: Monday", createdAt: Date(timeIntervalSince1970: 1_791_472_200), audioFilename: "audio.caf")
        note.duration = 65; note.status = .ready
        note.speakers = [NoteSpeaker(id: "S1", name: "Giulia"), NoteSpeaker(id: "S2", name: "Speaker 2")]
        note.transcript = [TranscriptSegment(text: "Hello", start: 1, end: 2, speakerID: "S1"),
                           TranscriptSegment(text: "Welcome", start: 3, end: 4, speakerID: "S2")]
        try NoteRepository(root: test.root).save(note)
        await test.graph.start()
        test.graph.library.update(note.id) { $0.transcript[1].text = "Good evening" }

        let url = try await test.graph.exports.exportTranscript(note.id, format: .text)

        XCTAssertEqual(url.lastPathComponent, "Meeting_ Monday.txt")
        XCTAssertEqual(plainSpaces(try String(contentsOf: url, encoding: .utf8)),
                       "Giulia · 00:00:01\nHello\n\nSpeaker 2 · 00:00:03\nGood evening\n")
        test.graph.exports.discard(url)
        await test.graph.exports.waitForDiscards()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: test.graph.environment.exports.path))
    }

    func testAnAudioOnlyNoteHasNoTranscriptToExport() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = Note(title: "Solo audio", audioFilename: "audio.caf")
        try NoteRepository(root: test.root).save(note)
        await test.graph.start()
        do {
            _ = try await test.graph.exports.exportTranscript(note.id, format: .subtitles)
            XCTFail("an audio-only note exported a transcript")
        } catch {
            XCTAssertEqual(error, .notAvailable(.afterTranscription))
            XCTAssertEqual(ExportCopy.message(error), "Available after transcription")
        }
    }

    func testSingleZirmetoKeepsCompletedEditsAndVersionsDuringRetranscription() async throws {
        for status in [NoteStatus.queued, .transcribing, .failed] {
            let test = TestGraph(audio: FakeAudioProcessing()); defer { test.tearDown() }
            var note = transcribedNote()
            note.saveCurrentVersion(.transcription)
            let repository = try NoteRepository(root: test.root)
            try repository.save(note)
            try Data("caff".utf8).write(to: repository.directory(for: note.id).appendingPathComponent(note.audioFilename))
            await test.graph.start()
            // Persisted edits on screen are committed by exportPortable before the snapshot is made.
            test.graph.library.update(note.id) {
                $0.transcript = [.init(text: "Hand edited words", start: 0, end: 1, speakerID: "S1")]
                $0.status = status
            }
            let url = try await test.graph.exports.exportPortable(note.id)
            let stored = try XCTUnwrap(test.graph.library.note(note.id))
            XCTAssertFalse(ExportSheetState(note: stored, jobPending: true).audioOnly)
            XCTAssertEqual(ExportSheetState.portableSnapshot(stored), stored)
            let document = ZirmetoDocument.read(url)
            XCTAssertEqual(document.state, .ok)
            XCTAssertEqual(document.selected()?.transcript?.words.map(\.text), ["Hand", "edited", "words"])
            XCTAssertEqual(Set(document.variants.compactMap { $0.transcript?.words.map(\.text).joined(separator: " ") }),
                           ["Hello everyone", "Hand edited words"])
            let text = try await test.graph.exports.exportTranscript(note.id, format: .text)
            XCTAssertTrue(try String(contentsOf: text, encoding: .utf8).contains("Hand edited words"))
        }
    }

    func testFirstRunZirmetoHasNoWordsOrTextChoices() async throws {
        for status in [NoteStatus.audioOnly, .queued, .transcribing, .failed] {
            let test = TestGraph(audio: FakeAudioProcessing()); defer { test.tearDown() }
            var note = Note(title: "First run", audioFilename: "audio.caf")
            note.status = status
            try NoteRepository(root: test.root).save(note)
            try Data("caff".utf8).write(to: test.root.appendingPathComponent(note.id.uuidString).appendingPathComponent(note.audioFilename))
            await test.graph.start()
            await test.graph.library.commit(note.id) { $0.status = status }
            let stored = try XCTUnwrap(test.graph.library.note(note.id))
            XCTAssertTrue(ExportSheetState(note: stored, jobPending: true).audioOnly)
            let url = try await test.graph.exports.exportPortable(note.id)
            let document = ZirmetoDocument.read(url)
            XCTAssertEqual(document.state, .ok)
            XCTAssertEqual(document.selected()?.transcript?.words, [])
        }
    }

    func testTheLaunchSweepRemovesExportsLeftFromTheLastRun() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let left = test.graph.environment.exports.appendingPathComponent("\(UUID().uuidString)/left.txt")
        try FileManager.default.createDirectory(at: left.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: left)

        let report = await test.graph.start()

        XCTAssertTrue(report.ran.contains(.sweep))
        XCTAssertFalse(FileManager.default.fileExists(atPath: test.graph.environment.exports.path))
    }

    func testAnExportMadeDuringLaunchWaitsForTheSweepAndSurvivesIt() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = transcribedNote()
        try NoteRepository(root: test.root).save(note)
        let export = Task { try await test.graph.exports.exportTranscript(note.id, format: .subtitles) }

        await test.graph.start()
        let url = try await export.value

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the launch sweep ran before the export")
    }

    func testTheShareSheetRemovesAnExportOnceItIsDismissedAndNotWhenAnActivityIsCancelled() async throws {
        let test = TestGraph(); defer { test.tearDown() }
        let note = transcribedNote()
        try NoteRepository(root: test.root).save(note)
        await test.graph.start()
        let url = try await test.graph.exports.exportTranscript(note.id, format: .webVTT)
        let item = test.graph.exports.shareItem(url)
        var session = ShareSession()
        session.present(item)

        XCTAssertFalse(ShareSheet.closes(activity: .mail, completed: false), "backing out of Mail keeps the sheet")
        XCTAssertTrue(ShareSheet.closes(activity: .airDrop, completed: true))
        XCTAssertTrue(ShareSheet.closes(activity: nil, completed: false), "closing the sheet without an activity")
        XCTAssertNil(session.dismiss(current: item), "the sheet still shows the item")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let dismissed = try XCTUnwrap(session.dismiss(current: nil))
        dismissed.onComplete?()
        dismissed.onComplete?()
        await test.graph.exports.waitForDiscards()

        XCTAssertEqual(dismissed.id, item.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(session.dismiss(current: nil), "a dismissal ends one item once")
    }

    func testTheMenuGivesTheReasonATranscriptCannotBeExported() {
        XCTAssertNil(ExportCopy.reason(.available))
        XCTAssertEqual(ExportCopy.reason(.afterTranscription), "Available after transcription")
        XCTAssertEqual(ExportCopy.reason(.notReadable), "Not available for this transcript")
        var damaged = transcribedNote()
        damaged.document = DocumentInfo(state: .invalidMetadata)
        XCTAssertEqual(TranscriptExports.availability(of: damaged), .notReadable)
    }

    func testExportDateAndClockUseTheSameExplicitZoneAcrossMidnight() throws {
        let cases: [(TimeZone, String, String)] = [
            (try XCTUnwrap(TimeZone(secondsFromGMT: 20_700)), "2026-01-01T00:15:00Z", "Jan 1, 2026, 6:00 AM · 00:04"),
            (try XCTUnwrap(TimeZone(secondsFromGMT: -12_600)), "2026-01-01T00:15:00Z", "Dec 31, 2025, 8:45 PM · 00:04"),
            (try XCTUnwrap(TimeZone(secondsFromGMT: 50_400)), "2025-12-31T12:15:00Z", "Jan 1, 2026, 2:15 AM · 00:04"),
            (try XCTUnwrap(TimeZone(identifier: "Etc/GMT-14")), "2025-12-31T12:15:00Z", "Jan 1, 2026, 2:15 AM · 00:04"),
            (try XCTUnwrap(TimeZone(identifier: "Etc/GMT+12")), "2026-01-01T00:15:00Z", "Dec 31, 2025, 12:15 PM · 00:04"),
            (try XCTUnwrap(TimeZone(identifier: "EST5EDT")), "2026-01-01T00:15:00Z", "Dec 31, 2025, 7:15 PM · 00:04"),
            (try XCTUnwrap(TimeZone(identifier: "EST5EDT")), "2026-07-01T00:15:00Z", "Jun 30, 2026, 8:15 PM · 00:04")
        ]
        let globalZone = TimeZone.current.identifier
        let globalLocale = Locale.current.identifier
        for (zone, timestamp, expected) in cases {
            let date = try XCTUnwrap(ISO8601DateFormatter().date(from: timestamp))
            let value = ExportCopy.subtitle(meetingTime: .instant(date), durationMs: 4_000, speakers: 1,
                                            locale: Locale(identifier: "en_US"), timeZone: zone)
            XCTAssertEqual(plainSpaces(value), expected, zone.identifier)
        }
        XCTAssertEqual(TimeZone.current.identifier, globalZone)
        XCTAssertEqual(Locale.current.identifier, globalLocale)
    }

    func testExportPreservesUnzonedLabelVerbatimAndNeverFabricatesAnUnknownDate() throws {
        let local = "2026-01-01T00:15:00"
        for zone in [try XCTUnwrap(TimeZone(secondsFromGMT: 50_400)),
                     try XCTUnwrap(TimeZone(identifier: "EST5EDT"))] {
            let locale = Locale(identifier: "en_US")
            XCTAssertEqual(ExportCopy.subtitle(meetingTime: .local(local), durationMs: 65_000, speakers: 2,
                                                locale: locale, timeZone: zone),
                           "2026-01-01T00:15:00 · 01:05 · 2 speakers")
            XCTAssertEqual(ExportCopy.subtitle(meetingTime: .unknown, durationMs: 65_000, speakers: 2,
                                                locale: locale, timeZone: zone), "01:05 · 2 speakers")
        }
    }

    private func transcribedNote() -> Note {
        var note = Note(title: "Meeting", audioFilename: "audio.caf")
        note.duration = 5; note.status = .ready
        note.transcript = [TranscriptSegment(text: "Hello everyone", start: 1, end: 2, speakerID: "S1")]
        return note
    }

    func testTheSubtitleLineCountsSpeakersFromTwo() {
        let at = Date(timeIntervalSince1970: 1_791_472_200)
        let locale = Locale(identifier: "en_US"), utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(plainSpaces(ExportCopy.subtitle(createdAt: at, durationMs: 3_790_000, speakers: 3, locale: locale, timeZone: utc)),
                       "Oct 8, 2026, 3:10 PM · 1:03:10 · 3 speakers")
        XCTAssertEqual(plainSpaces(ExportCopy.subtitle(createdAt: at, durationMs: 4_000, speakers: 1, locale: locale, timeZone: utc)),
                       "Oct 8, 2026, 3:10 PM · 00:04")
    }

    /// Event-gated regression test exercising `ExportStore.exportPortable` and `ExportStore.exportArchive`:
    /// both wait for an active `AudioSourceLeases` writer publication, resolve the authoritative `audio.m4a`
    /// directly from `NoteStore` even while `LibraryStore`'s mirror remains stale on `capture.caf`, and
    /// preserve local transcript edits held on `LibraryStore`.
    func testPortableAndArchiveExportsWaitForWriterResolveAuthoritativeM4AWithStaleMirrorAndPreserveEdits() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-store-lease-\(UUID().uuidString)", isDirectory: true)
        let exportFolder = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let noteStore = try NoteStore(root: root)
        // Deliberately do not call `library.load()` so `LibraryStore` does not subscribe to `noteStore.changes()`,
        // keeping the mirror deterministically stale after `noteStore` swaps `capture.caf` -> `audio.m4a`.
        let library = LibraryStore(noteStore: noteStore) { _ in }
        var note = Note(title: "Stale Mirror Export", audioFilename: RecordingController.captureFilename)
        note.duration = 5
        note.status = .ready
        note.transcript = [TranscriptSegment(text: "Original words", start: 0, end: 1, speakerID: "S1")]
        try await noteStore.create(note)
        let noteDir = noteStore.directory(for: note.id)
        let cafURL = noteDir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = noteDir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("caf-pcm".utf8).write(to: cafURL)

        library.adopt(note)
        XCTAssertEqual(library.note(note.id)?.audioFilename, RecordingController.captureFilename)

        let audioLeases = AudioSourceLeases()
        let exports = ExportStore(
            library: library,
            audio: FakeAudioProcessing(duration: 5.5, opensAnyFile: true),
            folder: exportFolder,
            texts: ExportCopy.texts(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!),
            audioLeases: audioLeases,
            ready: {}
        )

        // Apply a real local transcript edit through `LibraryStore.update` before starting portable export.
        library.update(note.id) {
            $0.transcript = [TranscriptSegment(text: "Hand edited portable words", start: 0, end: 1, speakerID: "S1")]
        }

        // 1. Portable export: starts while writer lease is held, commits the local edit, blocks on
        // `audioLeases.withLease`, then wakes after `noteStore` swaps to `audio.m4a` and deletes `capture.caf`
        // while `library`'s mirror stays stale on `capture.caf`.
        let writer1 = try XCTUnwrap(audioLeases.tryAcquireWriter(note.id))
        let portableTask = Task { try await exports.exportPortable(note.id) }
        while audioLeases.waitingReaderCount(for: note.id) == 0 {
            await Task.yield()
        }

        try await noteStore.mutate(note.id) { stored in
            stored.audioFilename = RecordingController.compressedFilename
            stored.duration = 5.5
        }
        try Data("m4a-bytes".utf8).write(to: m4aURL)
        try FileManager.default.removeItem(at: cafURL)
        XCTAssertEqual(library.note(note.id)?.audioFilename, RecordingController.captureFilename,
                       "mirror must still reference deleted capture.caf")

        writer1.release()
        let portableURL = try await portableTask.value
        let document = ZirmetoDocument.read(portableURL)
        XCTAssertEqual(document.state, .ok)
        XCTAssertEqual(document.selected()?.transcript?.words.map(\.text), ["Hand", "edited", "portable", "words"])
        XCTAssertFalse(audioLeases.isLeased(note.id))

        // 2. Archive export: mirror is STILL stale on `capture.caf` with a fresh local edit; waits on writer lease,
        // resolves authoritative `audio.m4a` from `noteStore`, and preserves the local edit in the ZIP archive.
        var archiveEdited = try XCTUnwrap(library.note(note.id))
        archiveEdited.transcript = [TranscriptSegment(text: "Archive edited words", start: 0, end: 1, speakerID: "S1")]
        archiveEdited.saveCurrentVersion(.editedTranscript)
        library.adopt(archiveEdited)
        XCTAssertEqual(library.note(note.id)?.audioFilename, RecordingController.captureFilename,
                       "mirror remains stale on capture.caf before archive export")

        let writer2 = try XCTUnwrap(audioLeases.tryAcquireWriter(note.id))
        let archiveTask = Task { try await exports.exportArchive([note.id]) { _ in } }
        while audioLeases.waitingReaderCount(for: note.id) == 0 {
            await Task.yield()
        }
        writer2.release()

        let archiveURL = try await archiveTask.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertFalse(audioLeases.isLeased(note.id))

        let zip = try ZIPArchive(url: archiveURL)
        let entry = try XCTUnwrap(zip.entries.first { $0.name.hasSuffix(".opus") })
        var bytes = Data()
        try zip.read(entry, remainingBytes: 20 << 30) { bytes.append($0) }
        let memberURL = root.appendingPathComponent("archive-member.opus")
        try bytes.write(to: memberURL)
        let memberDoc = ZirmetoDocument.read(memberURL)
        XCTAssertEqual(memberDoc.state, .ok)
        XCTAssertEqual(memberDoc.selected()?.transcript?.words.map(\.text), ["Archive", "edited", "words"])
    }

    /// The time formatter puts a narrow no-break space before "PM".
    private func plainSpaces(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
}
