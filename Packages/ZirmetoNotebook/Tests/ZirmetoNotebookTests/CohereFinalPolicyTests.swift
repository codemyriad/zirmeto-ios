import ZirmetoCore
import CryptoKit
import Foundation
import Testing
@testable import ZirmetoNotebook

@Suite struct CohereFinalPolicyTests {
    private struct UpstreamPin: Decodable {
        let repository: String
        let commit: String
        let path: String
        let files: [String: String]
    }

    private func parityRootURL(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "transcription-parity")
        return try #require(url, "Missing fixture \(name) in transcription-parity")
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func pinnedFixturesAndLanguageModelHashesMatchUpstream() throws {
        let upstreamData = try Data(contentsOf: parityRootURL("UPSTREAM.json"))
        let pin = try JSONDecoder().decode(UpstreamPin.self, from: upstreamData)
        #expect(pin.repository == "codemyriad/cassini-ux")
        #expect(pin.path == "vectors/transcription-parity")
        for (relPath, expectedHash) in pin.files {
            let url = try parityRootURL("UPSTREAM.json").deletingLastPathComponent().appendingPathComponent(relPath)
            let data = try Data(contentsOf: url)
            #expect(sha256Hex(data) == expectedHash, "Hash mismatch for \(relPath)")
        }

        let lid = try #require(CohereLanguage.defaultClassifier(), "Bundled lid.176.ftz should load and pass SHA-256")
        _ = lid
    }

    @Test func damagedOrMissingLanguageModelDegradesToUndWithoutDiscardingWords() throws {
        #expect(throws: CohereLanguage.LoadError.hashMismatch) {
            _ = try CohereLanguage.Classifier(data: Data("corrupt-weights".utf8))
        }
        var evidence = CohereLanguage.Evidence(classifier: { nil })
        evidence.add(track: 0, texts: ["Buongiorno a tutti oggi parliamo della nostra prossima riunione"])
        #expect(evidence.finish() == "und")
    }

    @Test func notePersistsRecognitionProfileWithoutMigratingLegacyNotes() throws {
        var note = Note(title: "Test")
        note.recordingDetails = RecordingDetails(
            writingDown: .init(recognitionProfile: CohereFinalProfile.vadFinalV1.rawValue)
        )
        let data = try JSONEncoder().encode(note)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let details = try #require(json["recordingDetails"] as? [String: Any])
        let writingDown = try #require(details["writingDown"] as? [String: Any])
        #expect(writingDown["recognitionProfile"] as? String == "cohere-vad-final-v1")

        let decoded = try JSONDecoder().decode(Note.self, from: data)
        #expect(decoded.recordingDetails?.writingDown?.recognitionProfile == "cohere-vad-final-v1")

        // Legacy note without recordingDetails decodes cleanly with nil (no migration).
        var legacyJSON = json
        legacyJSON.removeValue(forKey: "recordingDetails")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let legacyNote = try JSONDecoder().decode(Note.self, from: legacyData)
        #expect(legacyNote.recordingDetails == nil)

        // Historical note recorded with retired cohere-final-v1 keeps its historical metadata untouched (D120).
        var historicalNote = Note(title: "Historical")
        historicalNote.recordingDetails = RecordingDetails(writingDown: .init(recognitionProfile: "cohere-final-v1"))
        let historicalData = try JSONEncoder().encode(historicalNote)
        let decodedHistorical = try JSONDecoder().decode(Note.self, from: historicalData)
        #expect(decodedHistorical.recordingDetails?.writingDown?.recognitionProfile == "cohere-final-v1")
    }

    @Test func diskRawCacheAppendsLinearlyReloadsAllEntriesToleratesTruncatedLineAndRespectsDeletedParent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-jsonl-\(UUID().uuidString)", isDirectory: true)
        let noteDir = root.appendingPathComponent("note-1", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cacheURL = noteDir
            .appendingPathComponent("work", isDirectory: true)
            .appendingPathComponent("cohere-raw-cache.jsonl")
        let cache = CohereDiskRawCache(fileURL: cacheURL)

        let count = 50
        var keys: [CohereRawCacheKey] = []
        var sizes: [Int] = []
        for i in 0..<count {
            let hash = String(format: "%064x", i + 1)
            let key = CohereRawCacheKey(modelIdentity: "cohere@pin", pcmSha256: hash, sampleCount: 16_000 + i)
            let value = CohereRecognizedWords(
                text: "word\(i)",
                words: [CohereRawWord(text: "word\(i)", startMs: 0, endMs: 100)]
            )
            cache.set(value, for: key)
            keys.append(key)
            let attrs = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
            sizes.append((attrs[.size] as? Int) ?? 0)
        }

        // Verify strictly linear O(1)-per-entry growth (each append adds one line, never rewrites/duplicates).
        for i in 1..<sizes.count {
            let delta = sizes[i] - sizes[i - 1]
            #expect(delta > 0 && delta < 512, "Unexpected per-entry growth delta \(delta) at index \(i)")
        }

        // Reload all N entries into a fresh instance.
        let reloaded = CohereDiskRawCache(fileURL: cacheURL)
        for (i, key) in keys.enumerated() {
            #expect(reloaded.get(key)?.text == "word\(i)")
        }

        // Simulate a crash mid-write leaving a truncated trailing line without trailing newline;
        // all N prior entries must reload cleanly, and a subsequent append must prepend '\n' so the new entry reloads too.
        let handle = try FileHandle(forWritingTo: cacheURL)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"version\":1,\"key\":{\"modelIdentity\":\"trunc".utf8))
        try handle.close()

        let afterCrash = CohereDiskRawCache(fileURL: cacheURL)
        for (i, key) in keys.enumerated() {
            #expect(afterCrash.get(key)?.text == "word\(i)")
        }

        let postCrashKey = CohereRawCacheKey(modelIdentity: "cohere@pin", pcmSha256: String(repeating: "a", count: 64), sampleCount: 16_000)
        afterCrash.set(
            CohereRecognizedWords(text: "recovered", words: [CohereRawWord(text: "recovered", startMs: 0, endMs: 120)]),
            for: postCrashKey
        )
        let afterRecoveryAppend = CohereDiskRawCache(fileURL: cacheURL)
        for (i, key) in keys.enumerated() {
            #expect(afterRecoveryAppend.get(key)?.text == "word\(i)")
        }
        #expect(afterRecoveryAppend.get(postCrashKey)?.text == "recovered")

        // Delete the parent note directory; an in-flight set() must NOT recreate <note>/work/.
        try FileManager.default.removeItem(at: noteDir)
        let extraKey = CohereRawCacheKey(modelIdentity: "cohere@pin", pcmSha256: String(repeating: "f", count: 64), sampleCount: 16_000)
        cache.set(CohereRecognizedWords(text: "late", words: [CohereRawWord(text: "late", startMs: 0, endMs: 100)]), for: extraKey)
        #expect(!FileManager.default.fileExists(atPath: noteDir.path))
    }

    @Test func placeWordsClampsToAudioEndWhenEarlierThanSegmentStart() {
        // Matches reference.py and Android TrackPlacement.placeWords when audioEndMs < segment.startMs.
        let placed = CohereFinal.placeWords(
            raw: CohereRecognizedWords(text: "late", words: [CohereRawWord(text: "late", startMs: 100, endMs: 300)]),
            segment: CohereFinal.Span(startSample: 32_000, endSample: 48_000),
            sampleCount: 16_000,
            offsetMs: 0,
            audioEndMs: 1_500,
            speaker: "source"
        )
        #expect(placed == [Word("source", 1_500, 1_500, "late")])
    }

    @Test func normalizeQuotesPairsAcrossMergedSpeakerRunAndResetsAtTurnBoundary() {
        // Simulates a Whistle/Parakeet transcript whose two segments are attributed/merged to the same speaker,
        // followed by a second speaker with an orphan quote.
        var note = Note(title: "Quotes", audioFilename: "capture.caf")
        let voice = NoteSpeaker.oneVoice(prefix: "diar_run_")
        note.transcript = Note.oneVoice([
            TranscriptSegment(text: "\"hello", start: 0.0, end: 0.5, words: [TimedWord(text: "\"hello", start: 0.0, end: 0.5)]),
            TranscriptSegment(text: "world\"", start: 0.6, end: 1.0, words: [TimedWord(text: "world\"", start: 0.6, end: 1.0)]),
            TranscriptSegment(text: "\" \"alone", start: 2.0, end: 2.5, words: [
                TimedWord(text: "\"", start: 2.0, end: 2.1),
                TimedWord(text: "\"alone", start: 2.2, end: 2.5),
            ]),
        ], voice)
        note.speakers = [voice]
        let stamp = VersionStamp(before: UUID(), after: UUID(), date: Date(timeIntervalSince1970: 1_700_000_000))
        note.saveCurrentVersion(.transcription, id: stamp.before, date: stamp.date)

        // Turns assign the first two segments to speaker A (a merged run) and the third to speaker B.
        let turns = [
            SpeakerTurn(speakerID: "spk_a", start: 0.0, end: 1.5),
            SpeakerTurn(speakerID: "spk_b", start: 1.8, end: 3.0),
        ]
        note.applySpeakerAnalysis(turns: turns, matches: [:], voiceNames: [:], autoName: false, stamp: stamp,
                                  normalizeQuotes: true)

        #expect(note.transcript.count == 3)
        // Speaker A's two segments pair across the merged run into curly quotes.
        #expect(note.transcript[0].text == "\u{201C}hello")
        #expect(note.transcript[1].text == "world\u{201D}")
        // Speaker B has two straight quotes: first opens, second closes (no orphan dropped).
        #expect(note.transcript[2].words.map(\.text) == ["\u{201C}", "\u{201D}alone"])

        // Default applySpeakerAnalysis (normalizeQuotes: false) is text-neutral so Identify speakers never rewrites 5'10" or straight quotes.
        var existing = Note(title: "Existing", audioFilename: "capture.caf")
        existing.transcript = [
            TranscriptSegment(text: "5'10\" tall", start: 0.0, end: 1.0, words: [
                TimedWord(text: "5'10\"", start: 0.0, end: 0.5),
                TimedWord(text: "tall", start: 0.5, end: 1.0),
            ]),
        ]
        existing.applySpeakerAnalysis(turns: [SpeakerTurn(speakerID: "spk_a", start: 0.0, end: 1.5)],
                                      matches: [:], voiceNames: [:], autoName: false, stamp: stamp)
        #expect(existing.transcript[0].text == "5'10\" tall")
        #expect(existing.transcript[0].words[0].text == "5'10\"")

        // A speaker whose only word was an orphan straight quote is removed from both transcript and analyzed speakers.
        var quoteOnlySpeaker = Note(title: "QuoteOnly", audioFilename: "capture.caf")
        quoteOnlySpeaker.transcript = Note.oneVoice([
            TranscriptSegment(text: "hello", start: 0.0, end: 0.5, words: [TimedWord(text: "hello", start: 0.0, end: 0.5)]),
            TranscriptSegment(text: "\"", start: 1.0, end: 1.2, words: [TimedWord(text: "\"", start: 1.0, end: 1.2)]),
        ], voice)
        quoteOnlySpeaker.speakers = [voice]
        quoteOnlySpeaker.saveCurrentVersion(.transcription, id: stamp.before, date: stamp.date)
        quoteOnlySpeaker.applySpeakerAnalysis(
            turns: [SpeakerTurn(speakerID: "spk_a", start: 0.0, end: 0.8), SpeakerTurn(speakerID: "spk_b", start: 0.9, end: 1.5)],
            matches: [:], voiceNames: [:], autoName: false, stamp: stamp, normalizeQuotes: true
        )
        #expect(quoteOnlySpeaker.transcript.map(\.text) == ["hello"])
        #expect(quoteOnlySpeaker.speakers?.map(\.id) == ["spk_a"])

        // Real Note.applySpeakerAnalysis with expectedRawFingerprint preserves user-edited straight quotes (5'10" tall).
        var editedNote = Note(title: "Edited", audioFilename: "capture.caf")
        let originalRecognized = Note.oneVoice([
            TranscriptSegment(text: "\"hello world\"", start: 0.0, end: 1.0, words: [
                TimedWord(text: "\"hello", start: 0.0, end: 0.5),
                TimedWord(text: "world\"", start: 0.5, end: 1.0),
            ]),
        ], voice)
        let originalFP = ProvenanceRecord.fingerprint(of: originalRecognized)
        editedNote.transcript = Note.oneVoice([
            TranscriptSegment(text: "5'10\" tall", start: 0.0, end: 1.0, words: [
                TimedWord(text: "5'10\"", start: 0.0, end: 0.5),
                TimedWord(text: "tall", start: 0.5, end: 1.0),
            ]),
        ], voice)
        editedNote.speakers = [voice]
        editedNote.saveCurrentVersion(.transcription, id: stamp.before, date: stamp.date)
        editedNote.applySpeakerAnalysis(
            turns: [SpeakerTurn(speakerID: "spk_a", start: 0.0, end: 1.5)],
            matches: [:], voiceNames: [:], autoName: false, stamp: stamp,
            normalizeQuotes: true, expectedRawFingerprint: originalFP
        )
        #expect(editedNote.transcript[0].text == "5'10\" tall")
        #expect(editedNote.transcript[0].words[0].text == "5'10\"")

        // Real Note.applySpeakerAnalysis with matching expectedRawFingerprint normalizes quotes and matches expected fingerprint
        // for both real turns and empty turns.
        let expectedNormalizedFP = ProvenanceRecord.fingerprint(of: CohereFinal.normalizeQuotes(originalRecognized))
        for turnSet in [[SpeakerTurn(speakerID: "spk_a", start: 0.0, end: 1.5)], []] {
            var quotedNote = Note(title: "Quoted", audioFilename: "capture.caf")
            quotedNote.transcript = originalRecognized
            quotedNote.speakers = [voice]
            quotedNote.saveCurrentVersion(.transcription, id: stamp.before, date: stamp.date)
            quotedNote.applySpeakerAnalysis(
                turns: turnSet, matches: [:], voiceNames: [:], autoName: false, stamp: stamp,
                normalizeQuotes: true, expectedRawFingerprint: originalFP
            )
            #expect(quotedNote.transcript.map(\.text) == ["\u{201C}hello world\u{201D}"])
            #expect(ProvenanceRecord.fingerprint(of: quotedNote.transcript) == expectedNormalizedFP)
        }

        // Standalone single-speaker orphan quote item is dropped cleanly while preserving word ID and lowConfidenceSpeaker metadata.
        let keptID = UUID()
        let singleOrphan = CohereFinal.normalizeQuotes([
            TranscriptSegment(text: "\" hello", start: 0.0, end: 1.0, speakerID: "spk_a", words: [
                TimedWord(text: "\"", start: 0.0, end: 0.1),
                TimedWord(id: keptID, text: "hello", start: 0.2, end: 0.8, lowConfidenceSpeaker: true),
            ]),
        ])
        #expect(singleOrphan.count == 1)
        #expect(singleOrphan[0].words.map(\.text) == ["hello"])
        #expect(singleOrphan[0].words[0].id == keptID)
        #expect(singleOrphan[0].words[0].lowConfidenceSpeaker == true)
        #expect(singleOrphan[0].text == "hello")

        // Apple Speech whitespace-bearing words preserve single spacing without doubling spaces,
        // and unchanged segments in the same quoted run keep their original text verbatim.
        let appleSpeech = CohereFinal.normalizeQuotes([
            TranscriptSegment(text: "\"hello world\"", start: 0.0, end: 1.0, speakerID: "spk_a", words: [
                TimedWord(text: "\"hello", start: 0.0, end: 0.5),
                TimedWord(text: " world\"", start: 0.5, end: 1.0),
            ]),
            TranscriptSegment(text: "unchanged  spacing", start: 1.0, end: 2.0, speakerID: "spk_a", words: [
                TimedWord(text: "unchanged", start: 1.0, end: 1.5),
                TimedWord(text: "  spacing", start: 1.5, end: 2.0),
            ]),
        ])
        #expect(appleSpeech.count == 2)
        #expect(appleSpeech[0].text == "\u{201C}hello world\u{201D}")
        #expect(appleSpeech[0].words.map(\.text) == ["\u{201C}hello", " world\u{201D}"])
        #expect(appleSpeech[1].text == "unchanged  spacing")

        // Separate punctuation + quote atoms keep original attachment without inserting a space before "!".
        let punctuationAtoms = CohereFinal.normalizeQuotes([
            TranscriptSegment(text: "\"Hello world!\"", start: 0.0, end: 1.5, speakerID: "spk_a", words: [
                TimedWord(text: "\"Hello", start: 0.0, end: 0.5),
                TimedWord(text: " world", start: 0.5, end: 1.0),
                TimedWord(text: "!\"", start: 1.0, end: 1.5),
            ]),
        ])
        #expect(punctuationAtoms.count == 1)
        #expect(punctuationAtoms[0].text == "\u{201C}Hello world!\u{201D}")
        #expect(punctuationAtoms[0].words.map(\.text) == ["\u{201C}Hello", " world", "!\u{201D}"])
    }

    @Test func plainItemsBetweenQuotesKeepTheirExactTextAndTiming() {
        let plain = ["e\u{301}", "“yes”", "雪", "👩‍💻", "\"\u{301}", "＂", "a\u{0}b"]
        let items = plain.enumerated().map { i, value in
            TimedWord(text: value, start: Double(i), end: Double(i) + 0.9, lowConfidenceSpeaker: true)
        }
        let middle = TranscriptSegment(text: "Keep this spacing", start: 0, end: 7, speakerID: "a",
                                       words: items, wordEndsBoundedByAudio: true)
        let opening = TranscriptSegment(text: "\"open", start: 0, end: 0, speakerID: "a")
        let closing = TranscriptSegment(text: "close\"", start: 7, end: 8, speakerID: "a")
        let orphan = TranscriptSegment(text: "\"", start: 8, end: 9, speakerID: "b")
        let normalized = CohereFinal.normalizeQuotes([opening, middle, closing, orphan])
        #expect(normalized.map(\.text) == ["“open", middle.text, "close”"])
        #expect(normalized.first(where: { $0.id == middle.id }) == middle)
        #expect(normalized.flatMap(\.words).map { Array($0.text.utf8) } == plain.map { Array($0.utf8) })
    }

    @Test func wordQuotePairingSkipsPlainTextButKeepsOrphanAndEmptyItemRules() {
        let plain = Word("a", 3, 5, "a\u{301} 雪")
        let combined = Word("a", 5, 6, "\"\u{301}")
        let normalized = CohereFinal.normalizeQuotes([
            Word("a", 0, 3, "\"Hi"), plain, combined, Word("a", 6, 9, "there\""),
            Word("b", 9, 10, "\t\"\n"), Word("b", 10, 11, ""), Word("b", 11, 12, " "),
        ])
        #expect(normalized == [
            Word("a", 0, 3, "“Hi"), plain, combined, Word("a", 6, 9, "there”"), Word("b", 11, 12, " "),
        ])
    }
}
