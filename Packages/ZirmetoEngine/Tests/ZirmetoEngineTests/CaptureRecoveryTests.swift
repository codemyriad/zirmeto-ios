import Foundation
import ZirmetoCore
import Testing
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

/// Recovery at launch (RecoveryRepositoryTest adapted to CAF, CatalogueRebuildTest for bare audio directories).
@Suite struct CaptureRecoveryTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let clock = FakeClock(now: Date(timeIntervalSince1970: 1_791_452_460))
    let audio = FakeAudioProcessing(summary: AudioSummary(duration: 42, waveform: [0.3]), opensAnyFile: true)
    let repairer = FakeCaptureRepairer()

    var recovery: CaptureRecovery {
        CaptureRecovery(audio: audio, repairer: repairer, clock: clock, recoveredTitle: { _ in "Recovered recording 8 Oct" })
    }

    /// A live note whose capture holds `bytes` (no file when nil).
    func liveNote(_ store: NoteStore, title: String = "Recording", createdAt: Date = Date(timeIntervalSince1970: 1_000),
                  bytes: Data? = Data(repeating: 1, count: 64)) async throws -> Note {
        var note = Note(title: title, createdAt: createdAt, audioFilename: "capture.caf")
        note.status = .recording; note.audio = .live
        try await store.save(note)
        if let bytes { try bytes.write(to: store.audioURL(for: note)) }
        return note
    }

    /// Rebuilds as a launch does: the notes are read first, then the directories without a usable `note.json` are
    /// rebuilt. The store then holds what reading everything again finds.
    func rebuild(in repository: NoteRepository) async throws -> [RecoveredRecording] {
        let store = NoteStore(persistence: repository)
        try await store.load()
        let rebuilt = await recovery.rebuild(in: store)
        let report = await store.loadReport, onDisk = try repository.load()
        #expect(report == onDisk)
        return rebuilt
    }

    /// A note directory holding `json` as its `note.json` (none when nil) and `audio` (none when nil).
    func folder(_ repository: NoteRepository, _ id: UUID, json: String?, audio: String? = "capture.caf") throws {
        let folder = repository.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let json { try Data(json.utf8).write(to: folder.appendingPathComponent("note.json")) }
        if let audio { try Data([1]).write(to: folder.appendingPathComponent(audio)) }
    }

    func file(_ store: NoteStore, _ id: UUID, _ name: String) -> URL { store.directory(for: id).appendingPathComponent(name) }

    private func recordedDocument(at instant: Date) throws -> Data {
        let words = [Word("S1", 0, 400, "English"), Word("S1", 500, 900, "meeting")]
        return Data(try ZirmetoDocument.create(ImportFixtures.opus(packets: 50),
            transcript: Transcript(words, language: "en"), title: "Recovered English meeting", processing: JSONObject(),
            speakerLabels: ["S1": "Ada"], recordedAt: instant))
    }

    @Test(arguments: [false, true])
    func portableRebuildKeepsRecordedTimeSourceAndPlayback(_ hadPlayback: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let id = UUID()
        let folder = repository.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recordedAt = Date(timeIntervalSince1970: 1_791_451_920)
        let source = folder.appendingPathComponent(ImportService.documentFilename)
        let sourceBytes = try recordedDocument(at: recordedAt)
        try sourceBytes.write(to: source)
        let playback = folder.appendingPathComponent(ImportService.playbackFilename)
        let playbackBytes = Data("caff-existing-playback".utf8)
        if hadPlayback {
            try playbackBytes.write(to: playback)
            audio.failDecodes(with: CocoaError(.fileReadUnknown))
        }

        #expect(try await rebuild(in: repository).map(\.noteID) == [id])
        let rebuilt = try #require(try repository.load().notes.first)
        #expect(rebuilt.meetingTime == .instant(recordedAt))
        #expect(rebuilt.title == "Recovered English meeting")
        #expect(rebuilt.origin == .importedDocument)
        #expect(rebuilt.audioFilename == ImportService.playbackFilename)
        #expect(rebuilt.originalAudioFilename == ImportService.documentFilename)
        #expect(rebuilt.audio.isPlayable)
        #expect(rebuilt.status == .ready)
        #expect(rebuilt.text == "English meeting")
        #expect(rebuilt.language == "en")
        #expect(rebuilt.speakers?.first?.name == "Ada")
        #expect(rebuilt.document?.state == .ok)
        #expect(try Data(contentsOf: source) == sourceBytes)
        #expect(try Data(contentsOf: playback) == (hadPlayback ? playbackBytes : Data("caff".utf8)))
        let store = try NoteStore(root: root)
        try await store.load()
        #expect(await recovery.recover(in: store, activeNoteID: nil).isEmpty)
        #expect(await store.note(id)?.meetingTime == .instant(recordedAt))
        #expect(try Data(contentsOf: source) == sourceBytes)
        #expect(try Data(contentsOf: playback) == (hadPlayback ? playbackBytes : Data("caff".utf8)))
        #expect(repairer.urls.isEmpty, "Zirmeto document audio is never treated as an interrupted CAF capture")
        #expect(try await rebuild(in: repository).isEmpty, "Rebuild is idempotent")
    }

    @Test func corruptCatalogueWithUndecodablePortableAudioRetainsDocumentAndMeetingMetadata() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let id = UUID()
        let folder = repository.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let corrupt = Data("{not valid JSON".utf8)
        try corrupt.write(to: folder.appendingPathComponent(NoteRepository.metadataFilename))
        let recordedAt = Date(timeIntervalSince1970: 1_791_451_920)
        let source = folder.appendingPathComponent(ImportService.documentFilename)
        let sourceBytes = try recordedDocument(at: recordedAt)
        try sourceBytes.write(to: source)
        audio.failDecodes(with: CocoaError(.fileReadUnknown))

        #expect(try await rebuild(in: repository).map(\.noteID) == [id])
        let rebuilt = try #require(try repository.load().notes.first)
        #expect(rebuilt.meetingTime == .instant(recordedAt))
        #expect(rebuilt.audioFilename == ImportService.documentFilename)
        #expect(rebuilt.originalAudioFilename == nil)
        #expect(rebuilt.audio == .unplayable(.unsupportedFormat))
        #expect(rebuilt.origin == .importedDocument)
        #expect(rebuilt.text == "English meeting")
        #expect(rebuilt.document?.state == .ok)
        #expect(try Data(contentsOf: source) == sourceBytes)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(ImportService.playbackFilename).path))
        let backups = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(CaptureRecovery.corruptPrefix) }
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: #require(backups.first)) == corrupt)
        #expect(repairer.urls.isEmpty)
    }

    // ports: RecoveryRepositoryTest#aTruncatedOpusCaptureIsRepairedToPlainWithASaneDuration
    @Test func aLiveCaptureIsRepairedToPlainWithItsDuration() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        let note = try await liveNote(store)
        let recovered = await recovery.recover(in: store, activeNoteID: nil)
        #expect(recovered == [RecoveredRecording(noteID: note.id, createdAt: note.createdAt, recoveredAt: clock.now, duration: 42)])
        #expect(repairer.urls == [store.audioURL(for: note)])
        let saved = try #require(await store.note(note.id))
        #expect(saved.audio == .plain)
        #expect(saved.status == .audioOnly)
        #expect(saved.duration == 42)
        #expect(saved.waveform == [0.3])
    }

    // ports: RecoveryRepositoryTest#theActiveCaptureIsLeftAlone
    @Test func theActiveCaptureIsLeftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        let note = try await liveNote(store)
        #expect(await recovery.recover(in: store, activeNoteID: note.id).isEmpty)
        #expect(await store.note(note.id) == note)
        #expect(repairer.urls.isEmpty)
    }

    // ports: RecoveryRepositoryTest#aCaptureWithoutAudioIsUnplayable
    @Test func aCaptureWithoutAudioIsUnplayableAndKept() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        let missing = try await liveNote(store, bytes: nil)
        audio.set(summary: nil)
        let garbage = try await liveNote(store, createdAt: Date(timeIntervalSince1970: 2_000))
        #expect(await recovery.recover(in: store, activeNoteID: nil).map(\.noteID) == [missing.id, garbage.id], "oldest first")
        for id in [missing.id, garbage.id] {
            let saved = try #require(await store.note(id))
            #expect(saved.audio == .unplayable(.interrupted))
            #expect(saved.failure == .audio)
        }
        #expect(FileManager.default.fileExists(atPath: file(store, garbage.id, "capture.caf").path), "audio is never deleted")
    }

    // ports: RecoveryRepositoryTest#aFinishedCaptureWithoutADurationIsRepairedButNotReported
    @Test func aFinishedCaptureWithoutADurationIsRepairedButNotReported() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        let note = try await liveNote(store)
        try await store.mutate(note.id) { $0.audio = .plain; $0.status = .audioOnly; $0.duration = 0 }
        #expect(await recovery.recover(in: store, activeNoteID: nil).isEmpty)
        #expect(await store.note(note.id)?.duration == 42)
    }

    // ports: RecoveryRepositoryTest#recoveryRunsOnce
    @Test func recoveryRunsOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        let note = try await liveNote(store)
        #expect(await recovery.recover(in: store, activeNoteID: nil).count == 1)
        let after = await store.note(note.id)
        #expect(await recovery.recover(in: store, activeNoteID: nil).isEmpty)
        #expect(await store.note(note.id) == after)
        #expect(repairer.urls.count == 1)
    }

    @Test func theLeftoversOfAnUnfinishedFinishAreDeleted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        // Compression stopped halfway: the half-written M4A goes, the capture stays.
        var halfway = Note(title: "Halfway", audioFilename: "capture.caf"); halfway.duration = 3
        try await store.save(halfway)
        try Data([1]).write(to: file(store, halfway.id, "capture.caf"))
        try Data([2]).write(to: file(store, halfway.id, "audio.m4a"))
        // Compression finished but the capture was not removed yet.
        var compressed = Note(title: "Compressed", audioFilename: "audio.m4a"); compressed.duration = 3
        try await store.save(compressed)
        try Data([1]).write(to: file(store, compressed.id, "capture.caf"))
        try Data([2]).write(to: file(store, compressed.id, "audio.m4a"))
        // An import keeps its original next to its M4A.
        var imported = Note(title: "Imported", audioFilename: "audio.m4a"); imported.originalAudioFilename = "capture.caf"
        imported.duration = 3
        try await store.save(imported)
        try Data([1]).write(to: file(store, imported.id, "capture.caf"))
        try Data([2]).write(to: file(store, imported.id, "audio.m4a"))

        await recovery.recover(in: store, activeNoteID: nil)
        let exists = { (id: UUID, name: String) in FileManager.default.fileExists(atPath: file(store, id, name).path) }
        #expect(exists(halfway.id, "capture.caf") && !exists(halfway.id, "audio.m4a"))
        #expect(!exists(compressed.id, "capture.caf") && exists(compressed.id, "audio.m4a"))
        #expect(exists(imported.id, "capture.caf") && exists(imported.id, "audio.m4a"))
    }

    @Test func theActiveRecordingKeepsItsFiles() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        let note = try await liveNote(store)
        try Data([2]).write(to: file(store, note.id, "audio.m4a"))
        await recovery.recover(in: store, activeNoteID: note.id)
        #expect(FileManager.default.fileExists(atPath: file(store, note.id, "audio.m4a").path))
    }

    // ports: CatalogueRebuildTest#rebuildRecreatesRowsJobsAndLinks (a bare audio directory)
    @Test func aDirectoryWithAudioAndNoNoteIsRebuilt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let id = UUID()
        let folder = repository.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("capture.caf"))
        try Data([2]).write(to: folder.appendingPathComponent("audio.m4a"))

        let rebuilt = try await rebuild(in: repository)
        #expect(rebuilt.map(\.noteID) == [id])
        #expect(rebuilt.first?.duration == 42, "reported with what it holds")
        let note = try #require(try repository.load().notes.first)
        #expect(note.id == id)
        #expect(note.title == "Recovered recording 8 Oct")
        #expect(note.origin == .recovered)
        #expect(note.audioFilename == "capture.caf", "the capture is the recording's own audio")
        #expect(note.audio == .plain)
        #expect(note.duration == 42)
    }

    // ports: CatalogueRebuildTest#aCorruptDatabaseIsSetAsideAndRebuilt
    @Test func aDamagedNoteIsSetAsideAndRebuilt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let id = UUID()
        let folder = repository.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"id\": tru".utf8).write(to: folder.appendingPathComponent("note.json"))
        try Data([2]).write(to: folder.appendingPathComponent("audio.m4a"))
        audio.set(summary: nil)

        #expect(try await rebuild(in: repository).map(\.noteID) == [id])
        let note = try #require(try repository.load().notes.first)
        #expect(note.audioFilename == "audio.m4a")
        #expect(note.audio == .unplayable(.interrupted))
        let setAside = folder.appendingPathComponent("note.json.corrupt-1791452460000")
        #expect(try Data(contentsOf: setAside) == Data("{\"id\": tru".utf8))
    }

    // ports: CatalogueRebuildTest#rebuildSkipsDirectoriesWithoutAudioAndSyncsVoiceLinks, rebuildIsIdempotent
    @Test func readableNewerOrSilentDirectoriesAreLeftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let kept = Note(title: "Kept", audioFilename: "audio.m4a")
        try repository.save(kept)
        try Data([2]).write(to: repository.audioURL(for: kept))
        // A note from a newer Zirmeto is not damaged.
        let newer = UUID()
        try FileManager.default.createDirectory(at: repository.directory(for: newer), withIntermediateDirectories: true)
        let future = Data("{\"schemaVersion\": 3, \"id\": \"\(newer.uuidString)\"}".utf8)
        try future.write(to: repository.directory(for: newer).appendingPathComponent("note.json"))
        try Data([2]).write(to: repository.directory(for: newer).appendingPathComponent("audio.m4a"))
        // No audio: nothing to rebuild from.
        let silent = UUID()
        try FileManager.default.createDirectory(at: repository.directory(for: silent), withIntermediateDirectories: true)
        try Data("text".utf8).write(to: repository.directory(for: silent).appendingPathComponent("notes.txt"))

        #expect(try await rebuild(in: repository).isEmpty)
        #expect(try Data(contentsOf: repository.directory(for: newer).appendingPathComponent("note.json")) == future)
        #expect(try repository.load().notes.map(\.id) == [kept.id])
        #expect(try await rebuild(in: repository).isEmpty)
    }

    /// The launch's load with every kind of directory: the rebuilt notes show with the others, the rest stay as they
    /// are and are counted, and a second launch finds the same.
    @MainActor @Test func theLibraryShowsRebuiltNotesWithTheOthersAndCountsTheRest() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root), recovery = self.recovery
        let kept = Note(title: "Kept")
        try repository.save(kept)
        let missing = UUID(), damaged = UUID(), interrupted = UUID(), newer = UUID(), refused = UUID(), silent = UUID()
        try folder(repository, missing, json: nil)
        try folder(repository, damaged, json: "{\"id\": tru", audio: "audio.m4a")
        // Zirmeto closed after setting the damaged file aside and before writing the new note.
        try folder(repository, interrupted, json: nil)
        let earlier = repository.directory(for: interrupted).appendingPathComponent(CaptureRecovery.corruptPrefix + "1")
        try Data("{".utf8).write(to: earlier)
        let future = "{\"schemaVersion\": 3, \"id\": \"\(newer.uuidString)\"}"
        try folder(repository, newer, json: future)
        let misplaced = String(decoding: try JSONEncoder().encode(Note(title: "Another directory's note")), as: UTF8.self)
        try folder(repository, refused, json: misplaced)
        try folder(repository, silent, json: nil, audio: nil)

        let library = LibraryStore(noteStore: NoteStore(persistence: repository)) { _ in }
        await library.load { store in
            #expect(!library.isLoaded, "nothing shows before the rebuild is done")
            #expect(library.unreadableCount == 0)
            _ = await recovery.rebuild(in: store)
        }
        #expect(library.isLoaded)
        #expect(library.notes.count == 4)
        #expect(Set(library.notes.map(\.id)) == [kept.id, missing, damaged, interrupted])
        #expect(library.note(kept.id) == kept)
        #expect(library.note(damaged)?.origin == .recovered)
        #expect(library.unreadableCount == 3, "the newer, the refused and the silent directory")
        #expect(try Data(contentsOf: earlier) == Data("{".utf8))
        for (id, json) in [(newer, future), (refused, misplaced)] {
            let names = try FileManager.default.contentsOfDirectory(atPath: repository.directory(for: id).path)
            #expect(Set(names) == ["note.json", "capture.caf"])
            #expect(try Data(contentsOf: repository.directory(for: id).appendingPathComponent("note.json")) == Data(json.utf8))
        }

        let next = LibraryStore(noteStore: NoteStore(persistence: repository)) { _ in }
        await next.load { store in
            let again = await recovery.rebuild(in: store)
            #expect(again.isEmpty)
        }
        #expect(next.notes == library.notes)
        #expect(next.unreadableCount == 3)
    }

    /// A rebuild that could not be saved leaves the directory counted, for the next launch to try again.
    @MainActor @Test func aRebuildThatCouldNotBeSavedIsTriedAgainAtTheNextLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = try CountingNotePersistence(root: root), recovery = self.recovery
        let id = UUID()
        try folder(try NoteRepository(root: root), id, json: "{")
        persistence.failSaves(true)
        let library = LibraryStore(noteStore: NoteStore(persistence: persistence)) { _ in }
        await library.load { store in _ = await recovery.rebuild(in: store) }
        #expect(library.notes.isEmpty)
        #expect(library.unreadableCount == 1)

        persistence.failSaves(false)
        let next = LibraryStore(noteStore: NoteStore(persistence: persistence)) { _ in }
        await next.load { store in _ = await recovery.rebuild(in: store) }
        #expect(next.notes.map(\.id) == [id])
        #expect(next.unreadableCount == 0)
    }
}

/// The note rows of a recording (NoteRepositoryTest).
@Suite struct RecordingNotesTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    // ports: NoteRepositoryTest#aRecordingStartsLiveAndEndsPlain
    @Test func aRecordingStartsLiveAndEndsPlain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        var note = Note(title: "Recording 9 ott", createdAt: Date(timeIntervalSince1970: 42), audioFilename: "capture.caf")
        note.audio = .live
        try await store.create(note)
        #expect(FileManager.default.fileExists(atPath: store.directory(for: note.id).path))
        #expect(store.captureURL(for: note) == store.directory(for: note.id).appendingPathComponent("capture.caf"))
        let reloaded = try NoteStore(root: root)
        let row = try #require(try await reloaded.load().notes.first)
        #expect(row.audio == .live)
        #expect(row.origin == .recorded)
        #expect(row.createdAt == Date(timeIntervalSince1970: 42))

        let finished = try await store.update(note.id) { $0.audio = .plain; $0.duration = 61 }
        #expect(finished?.audio == .plain)
        #expect(finished?.duration == 61)
    }

    // ports: NoteRepositoryTest#aRecordingThatCouldNotStartIsDiscarded
    @Test func aRecordingThatCouldNotStartIsDiscarded() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root)
        var note = Note(title: "Nota", audioFilename: "capture.caf"); note.audio = .live
        try await store.create(note)
        try Data([1, 2, 3]).write(to: store.audioURL(for: note))
        try await store.discard(note.id)
        #expect(!FileManager.default.fileExists(atPath: store.directory(for: note.id).path))
        #expect(await store.note(note.id) == nil)
    }
}
