import Foundation
import Synchronization
import Testing
@testable import ZirmetoNotebook

@Suite struct NoteRepositoryTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    /// Writes `fields` as the note.json of a new folder and returns the folder.
    private func write(_ json: String, id: UUID = UUID()) throws -> URL {
        let folder = root.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: folder.appendingPathComponent("note.json"))
        return folder
    }

    private func note(id: UUID, extra: String = "", schema: Int = 2, duration: Double = 1, audio: String = "audio.m4a") -> String {
        #"{"schemaVersion":\#(schema),"id":"\#(id)","title":"T","createdAt":0,"audioFilename":"\#(audio)","duration":\#(duration),"audio":{"plain":{}},"origin":"recorded"\#(extra)}"#
    }

    @Test func unreadableNotesAreCountedAndKeptOnDisk() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let good = UUID()
        _ = try write(note(id: good), id: good)
        let rejected = try [
            write(note(id: UUID(), schema: 3)),                                   // a newer schema
            write(note(id: UUID())),                                              // an id that is not its folder
            { let id = UUID(); return try write(note(id: id, duration: -1), id: id) }(),
            { let id = UUID(); return try write(note(id: id, extra: #","originalAudioFilename":"../x.opus""#), id: id) }(),
            { let id = UUID(); return try write(note(id: id, audio: "note.json"), id: id) }(),
            write("not json"),
        ]
        let missing = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let report = try repository.load()
        #expect(report.notes.map(\.id) == [good])
        #expect(report.unreadableCount == rejected.count + 1)
        let damaged = try #require(rejected.last)
        #expect(Set(report.damaged.map(\.lastPathComponent)) == [damaged.lastPathComponent, missing.lastPathComponent],
                "only a note.json that is missing or not a note may be rebuilt")
        for folder in rejected {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("note.json").path))
        }
    }

    @Test func pairedReadsKeepTranscriptOrderAndDecodeEachNoteOnce() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        var ids: [UUID] = []
        for i in 0..<13 {
            var value = Note(title: "Caffè \(i)", createdAt: Date(timeIntervalSinceReferenceDate: Double(i)))
            let word = TimedWord(text: "雪 \(i)", start: 0.125, end: 0.625, lowConfidenceSpeaker: true)
            value.transcript = [TranscriptSegment(text: word.text, start: 0, end: 1, speakerID: "speaker-1", words: [word])]
            value.duration = 1
            var data = try JSONEncoder().encode(value)
            // Reach the size of a long note with JSON whitespace, without thousands of test words.
            data.append(Data(repeating: 32, count: 1024 * 1024 - data.count))
            let folder = repository.directory(for: value.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(NoteRepository.metadataFilename))
            ids.append(value.id)
        }
        let serial = try repository.load(processors: 1)
        #expect(serial.notes.map(\.id) == Array(ids.reversed()))
        let purging = root.appendingPathComponent(UUID().uuidString + ".purging")
        try FileManager.default.createDirectory(at: purging, withIntermediateDirectories: true)
        #if DEBUG
        let decodes = Mutex<[UUID: Int]>([:])
        let actual = try Note.$onDecode.withValue({ id in
            decodes.withLock { $0[id, default: 0] += 1 }
        }) { try repository.load(processors: 2) }
        let counts = decodes.withLock { $0 }
        #expect(counts.count == ids.count && counts.values.allSatisfy { $0 == 1 })
        #else
        let actual = try repository.load(processors: 2)
        #endif
        #expect(!FileManager.default.fileExists(atPath: purging.path))
        #expect(actual == serial)
    }

    @Test func aFailedDecodeInALargeLibraryKeepsEveryDirectoryAndItsRepairStatus() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        let pad = String(repeating: " ", count: 1024 * 1024)
        var broken: [URL] = []
        var newer: [URL] = []
        for _ in 0..<6 {
            broken.append(try write("{" + pad))
            let id = UUID()
            newer.append(try write(note(id: id, schema: 3) + pad, id: id))
        }
        let good = UUID()
        _ = try write(note(id: good) + pad, id: good)
        let missing = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let documents = (broken + newer).map { $0.appendingPathComponent(NoteRepository.metadataFilename) }
        let originals = try documents.map { try Data(contentsOf: $0) }
        let serial = try repository.load(processors: 1)
        let actual = try repository.load(processors: 3)
        #expect(actual == serial)
        #expect(actual.notes.map(\.id) == [good])
        #expect(Set(actual.damaged.map(\.lastPathComponent)) == Set((broken + [missing]).map(\.lastPathComponent)))
        #expect(actual.unreadableCount == broken.count + newer.count + 1)
        for (file, before) in zip(documents, originals) {
            let after = try Data(contentsOf: file)
            #expect(before == after)
        }
    }

    @Test func filenamesFollowTheAllowlist() {
        for name in ["audio.m4a", "capture.caf", "playback.caf", "a", "A-1_b.opus", String(repeating: "a", count: 64)] {
            #expect(NoteRepository.isAllowedFilename(name), "\(name)")
        }
        for name in ["", ".", "..", ".hidden", "note.json", "a/b", "../a", "a b", "è.m4a", "-a", String(repeating: "a", count: 65)] {
            #expect(!NoteRepository.isAllowedFilename(name), "\(name)")
        }
    }

    @Test func anInvalidNoteIsNotSaved() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try NoteRepository(root: root)
        #expect(throws: RepositoryError.self) { try repository.save(Note(title: "Unsafe", audioFilename: "note.json")) }
        var original = Note(title: "Unsafe")
        original.originalAudioFilename = "."
        #expect(throws: RepositoryError.self) { try repository.save(original) }
    }
}
