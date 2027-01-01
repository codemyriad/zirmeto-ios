import Dispatch
import Foundation
import Synchronization
import ZirmetoCore

/// What a load found: the readable notes, newest first, and the note directories whose `note.json` could not be used.
/// Those stay on disk untouched.
public struct LoadReport: Sendable, Equatable {
    public var notes: [Note]
    public var unreadable: [URL]
    /// The unreadable directories whose `note.json` is missing or is not a note at all, which `CaptureRecovery` may
    /// rebuild. One from a newer Zirmeto, one refused for its content and one that can't be read now are not among them.
    public var damaged: [URL]
    public init(notes: [Note] = [], unreadable: [URL] = [], damaged: [URL] = []) {
        self.notes = notes; self.unreadable = unreadable; self.damaged = damaged
    }
    public var unreadableCount: Int { unreadable.count }
}

/// One durable metadata document per note, at `<root>/<id>/note.json`. A damaged document never hides other notes.
public struct NoteRepository: Sendable {
    public static let metadataFilename = "note.json"

    public let root: URL
    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    public func audioURL(for note: Note) -> URL { directory(for: note.id).appendingPathComponent(note.audioFilename) }
    public func originalAudioURL(for note: Note) -> URL {
        note.originalAudioFilename.map { directory(for: note.id).appendingPathComponent($0) } ?? audioURL(for: note)
    }

    public func save(_ note: Note) throws {
        guard Self.isValid(note) else { throw RepositoryError.invalidDocument }
        let folder = directory(for: note.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try DurableFile.write(encoder.encode(note), to: folder.appendingPathComponent(Self.metadataFilename))
    }

    /// Reads every note, after finishing the deletes Zirmeto closed in the middle of.
    public func load() throws -> LoadReport {
        try load(processors: ProcessInfo.processInfo.activeProcessorCount)
    }

    func load(processors: Int) throws -> LoadReport {
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        removeInterruptedDeletes(in: folders)
        var report = LoadReport()
        func include(_ folder: URL, _ read: Document) {
            let metadataFile = folder.appendingPathComponent(Self.metadataFilename)
            do {
                let stored = try read.get()
                var note = stored.note
                guard note.id.uuidString == folder.lastPathComponent, Self.isValid(note) else { throw RepositoryError.invalidDocument }
                let needsMeetingTime = note.origin == .importedDocument && !stored.hadMeetingTime
                let needsMoments = note.origin == .importedDocument && !note.portableMomentsSynced
                if needsMeetingTime || needsMoments {
                    let metadata = ZirmetoDocument.readMetadataChecked(originalAudioURL(for: note))
                    if PortableTranscript.readableStates.contains(metadata.state), metadata.manifest != nil {
                        if needsMeetingTime {
                            note.meetingTime = MeetingTime.read(metadata)
                        }
                        if needsMoments {
                            note.bookmarks = Bookmark.merged(imported: PortableTranscript.moments(in: metadata), local: note.bookmarks)
                            note.portableMomentsSynced = true
                        }
                        // A valid manifest can also establish that the start is unknown or that there are no portable moments.
                        // Persist either result once. Failed I/O or unsupported/damaged metadata never replaces existing values.
                        // A failed metadata save leaves the legacy file intact and eligible for another attempt.
                        try? save(note)
                    }
                }
                report.notes.append(note)
            } catch {
                report.unreadable.append(folder)
                if error is DecodingError || !FileManager.default.fileExists(atPath: metadataFile.path) {
                    report.damaged.append(folder)
                }
            }
        }
        // Keep the first 8 MiB sequential so small Libraries and other startup work have a processor.
        // Pair only mid-sized files. Decoding two large transcripts at once can raise peak memory.
        var serialBytes = 8 * 1024 * 1024
        var pending: (folder: URL, bytes: Data)?
        func drain() {
            if let first = pending {
                pending = nil
                include(first.folder, Self.decode(first.bytes))
            }
        }

        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            let bytes: Data
            do {
                bytes = try Data(contentsOf: folder.appendingPathComponent(Self.metadataFilename))
            } catch {
                drain()
                include(folder, .failure(error))
                continue
            }
            guard serialBytes <= 0, processors > 1, (256 * 1024...1280 * 1024).contains(bytes.count) else {
                if serialBytes > 0 { serialBytes -= bytes.count }
                drain()
                include(folder, Self.decode(bytes))
                continue
            }
            if let first = pending {
                pending = nil
                let documents = Self.decodePair([first.bytes, bytes])
                include(first.folder, documents[0])
                include(folder, documents[1])
            } else {
                pending = (folder, bytes)
            }
        }
        drain()
        report.notes.sort { $0.sortDate > $1.sortDate }
        report.unreadable.sort { $0.lastPathComponent < $1.lastPathComponent }
        report.damaged.sort { $0.lastPathComponent < $1.lastPathComponent }
        return report
    }

    private typealias Document = Swift.Result<StoredNote, any Error>

    private static func decode(_ data: Data) -> Document {
        Document { try JSONDecoder().decode(StoredNote.self, from: data) }
    }

    /// The caller reads the files and applies the results in order, including all portable metadata writes.
    /// Only JSON decoding overlaps. Each input has already been checked against the size limit.
    private static func decodePair(_ data: [Data]) -> [Document] {
        let results = Mutex<[Int: Document]>([:])
        #if DEBUG
        let observer = Note.onDecode
        #endif
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            #if DEBUG
            let document = Note.$onDecode.withValue(observer) { decode(data[i]) }
            #else
            let document = decode(data[i])
            #endif
            results.withLock { $0[i] = document }
        }
        // Both iterations have returned, including errors.
        return results.withLock { [$0[0]!, $0[1]!] }
    }

    /// Inspect root-key presence using the same decoder/map as Note, without parsing its transcript JSON twice.
    /// Explicit values (including unknown or null) are cached facts; only a genuinely absent key needs backfill.
    private struct StoredNote: Decodable, Sendable {
        let note: Note
        let hadMeetingTime: Bool

        private enum Keys: String, CodingKey { case meetingTime }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            hadMeetingTime = container.contains(.meetingTime)
            note = try Note(from: decoder)
        }
    }

    /// Deletes the note's directory. It is first renamed out of the notes (`<id>.purging`), in one atomic step, so a
    /// delete that Zirmeto closed in the middle of never leaves audio without its `note.json` for a launch to rebuild
    /// into a note again; the next `load` finishes it. A directory that is already gone counts as deleted, as on
    /// Android.
    public func delete(_ id: UUID) throws {
        let fileManager = FileManager.default
        let doomed = purgingDirectory(for: id)
        if fileManager.fileExists(atPath: doomed.path) { try fileManager.removeItem(at: doomed) }
        let directory = directory(for: id)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        try fileManager.moveItem(at: directory, to: doomed)
        try? fileManager.removeItem(at: doomed) // Gone from the notes already; a leftover goes at the next load.
    }

    private static let purgingSuffix = ".purging"

    private func purgingDirectory(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString + Self.purgingSuffix, isDirectory: true)
    }

    /// Finishes the deletes that Zirmeto closed in the middle of.
    private func removeInterruptedDeletes(in folders: [URL]) {
        for folder in folders where folder.lastPathComponent.hasSuffix(Self.purgingSuffix)
            && UUID(uuidString: String(folder.lastPathComponent.dropLast(Self.purgingSuffix.count))) != nil {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A file name a note may point at inside its own directory: no paths, no hidden files, never the metadata itself.
    public static func isAllowedFilename(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.unicodeScalars.count <= 64, name != metadataFilename else { return false }
        func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
            ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
        }
        return isASCIIAlphanumeric(first)
            && name.unicodeScalars.allSatisfy { isASCIIAlphanumeric($0) || $0 == "." || $0 == "_" || $0 == "-" }
    }

    static func isValid(_ note: Note) -> Bool {
        isAllowedFilename(note.audioFilename)
            && (note.originalAudioFilename.map(isAllowedFilename) ?? true)
            && note.duration.isFinite && note.duration >= 0
    }
}

public enum RepositoryError: LocalizedError {
    case invalidDocument
    public var errorDescription: String? { "This recording’s metadata is not supported or is damaged. Its files have been preserved." }
}
