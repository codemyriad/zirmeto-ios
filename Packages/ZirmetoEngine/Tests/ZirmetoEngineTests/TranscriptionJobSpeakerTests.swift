import Foundation
import Testing
@testable import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

extension TranscriptionJobTests {
    /// The speaker step after the words: its failures, its provenance and speakers-only jobs.
    @Suite struct Speakers {
        // ports: TranscriptionJobTest#aDiarizerFailureDegradesToOneVoice
        @Test func aSpeakerFailureDegradesToOneVoice() async throws {
            let h = try await Harness(analyzer: FailingAnalyzer())
            let (outcome, events) = await h.run()
            #expect(outcome == .done)
            #expect(events.contains(.speakersUnavailable))
            #expect(!events.contains { $0.stage == .matching })
            let note = try #require(await h.note())
            #expect(note.speakerAnalysisFailure == .speakers)
            #expect(note.transcript.flatMap(\.words).count == 70)
            #expect(h.provenance(of: note)?.speakerDiarization == nil)
            #expect(h.applied.isEmpty)
            OneVoice.expectOneVoice(note)
        }

        @Test func aFailedSpeakerSaveAlsoDegradesToOneVoice() async throws {
            let h = try await Harness()
            h.host.failsApplying = true
            #expect(await h.run().outcome == .done)
            #expect(await h.note()?.speakerAnalysisFailure == .speakers)
        }

        @Test func aShortReplyGetsItsSpeakerAndBothDurationRulesInTheSavedNote() async throws {
            let analysis = SpeakerAnalysis(
                turns: [.init(speakerID: "a", start: 0, end: 30),
                        .init(speakerID: "b", start: 30, end: 30.25),
                        .init(speakerID: "a", start: 31, end: 45),
                        .init(speakerID: "b", start: 45, end: 70)],
                prints: [], turnPolicy: .shortReplies)
            let h = try await Harness(analyzer: FakeAnalyzer(analysis: analysis))
            #expect(await h.run().outcome == .done)
            let note = try #require(await h.note())
            let labels = note.transcript.flatMap { segment in segment.words.map { _ in segment.speakerID } }
            try #require(labels.count == 70)
            #expect(labels[29] == "a" && labels[30] == "b" && labels[31] == "a")
            let record = try #require(h.provenance(of: note)?.speakerDiarization)
            #expect(record.minDurationOn == 0.15)
            #expect(record.incremental?.contains("longer than 0.3 s") == true)
        }

        // ports: TranscriptionJobTest#provenanceEqualsThe010Record (adapted: the iOS record; ProvenanceGoldenTests pins
        // the key sets against Android's)
        @Test func provenanceCarriesTheEngineAndTheSpeakerRecord() async throws {
            let analysis = SpeakerAnalysis(
                turns: [.init(speakerID: "a", start: 0, end: 30), .init(speakerID: "b", start: 30, end: 70),
                        .init(speakerID: "a", start: 70, end: 71)],
                prints: [SpeakerPrint(speakerID: "a", model: VoiceprintModel.sha256, vector: [1, 0], speechSeconds: 30)],
                elapsedMs: 640)
            let h = try await Harness(analyzer: FakeAnalyzer(analysis: analysis))
            #expect(await h.run().outcome == .done)
            let provenance = try #require(h.provenance(of: await h.note()))
            let record = provenance.record()
            #expect(record.keys == ["backend", "engine", "model", "device", "source", "version", "language", "x-inferenceMs",
                                    "x-segmentation", "x-resumedFromMs", "x-speakerDiarization", "x-incrementalDiarization",
                                    "x-speakerIdentification"])
            #expect(record["engine"]?.string == "apple-speechtranscriber")
            #expect(record["backend"]?.string == TranscriptProvenance.appleSpeechBackend)
            #expect(record["model"]?.string == "Fake SpeechTranscriber it-IT", "what the transcriber names its model")
            #expect(record["device"]?.string == RunDevice.current().description)
            #expect(record["source"]?.string == "recording")
            #expect(record["language"]?.string == "it-IT")
            #expect(record["x-segmentation"]?.string == TranscriptProvenance.appleSegmentation)
            let diarization = try #require(record["x-speakerDiarization"]?.object)
            #expect(diarization.keys == ["backend", "model", "modelRevision", "modelSha256", "threshold", "minDurationOn",
                                         "minDurationOff", "elapsedMs", "turnCount", "speakerCount", "assignment",
                                         "sourceSeparation"])
            #expect(diarization["backend"]?.string == TranscriptProvenance.SpeakerDiarization.sortformerBackend)
            #expect(diarization["model"]?.string == "nvidia/Nemotron-3-Diarization INT8")
            #expect(diarization["modelSha256"]?.string == ModelCatalog.diarizationModel.sha256)
            #expect(diarization["modelRevision"]?.string == ModelCatalog.diarizationSourceRevision)
            #expect(diarization["elapsedMs"] == .int(640))
            #expect(diarization["sourceSeparation"] == .bool(false))
            #expect(provenance.speakerDiarization?.turnCount == 3)
            #expect(provenance.speakerDiarization?.speakerCount == 2, "the speakers of the words, as Android counts them")
            let identification = try #require(provenance.speakerIdentification)
            #expect(identification.model == VoiceprintModel.name && identification.sha256 == VoiceprintModel.sha256)
            #expect(identification.dim == 2 && identification.speakersWithPrints == 1)
            #expect(identification.autoApplied == 0 && identification.suggested == 0, "the fake host matches nobody")
            #expect(h.applied.map(\.generation) == [7])
        }

        /// The counts come from the speakers as the note took them: named from a saved voice, or only offered one.
        @Test func theIdentificationCountsTheMatchesTheNoteTook() throws {
            let prints = ["a", "b", "c"].map { SpeakerPrint(speakerID: $0, model: "m:sha", vector: [1, 0, 0], speechSeconds: 9) }
            let analysis = SpeakerAnalysis(turns: [], prints: prints)
            var note = Note(title: "Three")
            note.transcript = ["a", "b", "c", "d"].enumerated().map { index, id in
                TranscriptSegment(text: id, start: Double(index), end: Double(index) + 1, speakerID: id)
            }
            let voice = UUID()
            note.speakers = [NoteSpeaker(id: "a", name: "Luca"), NoteSpeaker(id: "b", name: "Sara"),
                             NoteSpeaker(id: "c", name: "Speaker 3"), NoteSpeaker(id: "d", name: "Speaker 4"),
                             NoteSpeaker(id: "gone", name: "Elsewhere")]
            note.speakers?[0].match = .auto(voice: voice, score: 0.9)
            note.speakers?[1].match = .confirmed(voice: UUID(), score: 0.9)
            note.speakers?[2].match = .suggested(voice: UUID(), score: 0.7)
            note.speakers?[4].match = .auto(voice: UUID(), score: 0.9)
            let identification = try #require(TranscriptionJob.identification(analysis, note))
            #expect(identification.speakersWithPrints == 3)
            #expect(identification.autoApplied == 2)
            #expect(identification.suggested == 1)
            #expect(identification.dim == 3 && identification.model == VoiceprintModel.name
                    && identification.sha256 == VoiceprintModel.sha256)
            #expect(identification.autoThreshold == 0.72 && identification.suggestThreshold == 0.5
                    && identification.margin == 0.08, "Android's thresholds")
            #expect(TranscriptionJob.identification(SpeakerAnalysis(turns: [], prints: []), note) == nil,
                    "no voiceprint model")
            // ports: JobProvenance#identification (the record is written while the model ran, even without prints)
            let none = try #require(TranscriptionJob.identification(SpeakerAnalysis(turns: [], prints: [], printsReady: true), note))
            #expect(none.speakersWithPrints == 0 && none.dim == 512)
        }

        @Test func withoutTheSpeakerStepTheWordsAreSavedAlone() async throws {
            let h = try await Harness(settings: JobSettings(allowSpeechDownload: true, identifySpeakers: false,
                                                           allowSpeakerDownload: true))
            let (outcome, events) = await h.run()
            #expect(outcome == .done)
            #expect(events.contains(.namingClosed(matching: false)))
            #expect(!events.contains { $0.stage == .speakers })
            #expect(events.compactMap(\.started).first?.speakers == false)
            #expect(h.applied.isEmpty)
        }

        @Test func aSpeakersOnlyJobLeavesTheWordsAlone() async throws {
            let h = try await Harness()
            let words = [TranscriptSegment(text: "Kept", start: 0, end: 1)]
            _ = try await h.notes.mutate(h.noteID) { $0.transcript = words }
            let (outcome, events) = await h.run(kind: .speakersOnly)
            #expect(outcome == .done)
            #expect(h.transcriber.starts.isEmpty)
            #expect(await h.note()?.transcript == words)
            #expect(h.applied.count == 1)
            #expect(events.contains { $0.stage == .speakers })
        }

        @Test func aSpeakersOnlyJobEndsWithTheSpeakerModelDownloadFailure() async throws {
            let failure = SpeakerAnalysisError.download(.notEnoughStorage, requiredFreeBytes: 54_000_000)
            let h = try await Harness(analyzer: InstallFailingAnalyzer(failure: failure))
            let (outcome, _) = await h.run(kind: .speakersOnly)
            #expect(outcome == .downloadFailed(DownloadFailure(error: .notEnoughStorage, part: .speakers,
                                                               requiredFreeBytes: 54_000_000)))
            #expect(h.applied.isEmpty)
        }

        @Test func aTranscriptionWhoseSpeakerModelsFailToDownloadKeepsItsWordsInOneVoice() async throws {
            let h = try await Harness(analyzer: InstallFailingAnalyzer(failure: .download(.noConnection, requiredFreeBytes: 0)))
            let (outcome, events) = await h.run()
            #expect(outcome == .done)
            #expect(events.contains(.speakersUnavailable))
            #expect(await h.note()?.speakerAnalysisFailure == .speakers)
            OneVoice.expectOneVoice(await h.note())
        }

        @Test func aStopInTheSpeakerStepKeepsTheWordsAndResumesWithTheSpeakers() async throws {
            let analyzer = FakeAnalyzer(analysis: OneVoice.twoSpeakers, suspends: true)
            let h = try await Harness(analyzer: analyzer)
            let stop = StopSignal()
            let running = Task { await h.run(stop: stop) }
            try await h.until("the speaker step runs") { analyzer.analyzeCount == 1 }
            stop.stop(.pause(.user))
            // The analysis ends at its next check once the stop has cancelled it.
            try await h.until("the stop cancels the analysis") { analyzer.cancelledWhileWaiting == 1 }
            analyzer.resume()
            let (outcome, _) = await running.value
            #expect(outcome == .paused(.user))
            #expect(try h.files.load(h.noteID)?.wordsComplete == true)
            #expect(await h.note()?.transcript.flatMap(\.words).count == 70, "the words are in the note")
            OneVoice.expectOneVoice(await h.note())
            let versions = await h.note()?.versions?.count

            let (resumed, _) = await h.run()
            #expect(resumed == .done)
            #expect(h.transcriber.starts == [0], "the words are not transcribed again")
            #expect(h.applied.count == 1)
            #expect(!h.files.exists(h.noteID))
            let note = try #require(await h.note())
            #expect(note.versions?.count == versions, "the one-voice words are recognised as saved, not saved again")
            #expect(Set(note.transcript.compactMap(\.speakerID)) == ["a", "b"])
        }

        @Test func editingDuringSpeakerPausePreservesOriginalVersionAndRejectsFalseProvenanceOnFailure() async throws {
            let analyzer = FakeAnalyzer(analysis: OneVoice.twoSpeakers, suspends: true)
            let h = try await Harness(analyzer: analyzer)
            let stop = StopSignal()
            let running = Task { await h.run(stop: stop) }
            try await h.until("the speaker step runs") { analyzer.analyzeCount == 1 }
            stop.stop(.pause(.user))
            try await h.until("the stop cancels the analysis") { analyzer.cancelledWhileWaiting == 1 }
            analyzer.resume()
            #expect(await running.value.0 == .paused(.user))

            let originalNote = try #require(await h.note())
            let originalSegments = originalNote.transcript
            #expect(h.provenanceFiles.record(of: originalSegments, in: h.noteID) != nil)

            // User edits the paused transcript before resuming; speaker application then fails.
            let edited = [TranscriptSegment(text: "User edited text", start: 0, end: 1,
                                            speaker: originalSegments.first?.speaker,
                                            speakerID: originalSegments.first?.speakerID,
                                            words: [TimedWord(text: "User edited text", start: 0, end: 1)])]
            _ = try await h.notes.mutate(h.noteID) { $0.transcript = edited }
            h.host.failsApplying = true

            let (resumed, _) = await h.run()
            #expect(resumed == .done)
            let finalNote = try #require(await h.note())
            #expect(finalNote.speakerAnalysisFailure == .speakers)
            #expect(finalNote.transcript == edited, "user edit must survive speaker failure")
            let savedTranscriptionVersion = try #require(finalNote.versions?.last(where: { $0.kind == .transcription }))
            #expect(savedTranscriptionVersion.segments == originalSegments,
                    "original recognition version must not be overwritten with user edits")
            #expect(h.provenanceFiles.record(of: finalNote.transcript, in: h.noteID) == nil,
                    "user edits must never acquire recognition provenance")
            #expect(h.provenanceFiles.record(of: originalSegments, in: h.noteID) != nil,
                    "original recognition provenance must remain intact")
        }

        @Test func editingDuringSpeakerPauseRejectsFalseProvenanceOnSuccessfulResume() async throws {
            let analyzer = FakeAnalyzer(analysis: OneVoice.twoSpeakers, suspends: true)
            let h = try await Harness(analyzer: analyzer)
            let stop = StopSignal()
            let running = Task { await h.run(stop: stop) }
            try await h.until("the speaker step runs") { analyzer.analyzeCount == 1 }
            stop.stop(.pause(.user))
            try await h.until("the stop cancels the analysis") { analyzer.cancelledWhileWaiting == 1 }
            analyzer.resume()
            #expect(await running.value.0 == .paused(.user))

            let originalNote = try #require(await h.note())
            let originalSegments = originalNote.transcript
            let edited = [TranscriptSegment(text: "5'10\" tall", start: 0, end: 1,
                                            speaker: originalSegments.first?.speaker,
                                            speakerID: originalSegments.first?.speakerID,
                                            words: [
                                                TimedWord(text: "5'10\"", start: 0, end: 0.5),
                                                TimedWord(text: "tall", start: 0.5, end: 1.0),
                                            ])]
            _ = try await h.notes.mutate(h.noteID) { $0.transcript = edited }

            let (resumed, _) = await h.run()
            #expect(resumed == .done)
            let finalNote = try #require(await h.note())
            #expect(finalNote.transcript.map(\.text) == ["5'10\" tall"],
                    "user-edited straight quote must not be rewritten on successful speaker resume")
            #expect(h.provenanceFiles.record(of: finalNote.transcript, in: h.noteID) == nil,
                    "edited transcript must never acquire false recognition provenance on successful resume")
            #expect(h.provenanceFiles.record(of: originalSegments, in: h.noteID) != nil,
                    "original recognition provenance must remain intact")
        }

        @Test func editingQuotedTranscriptDuringSpeakerPauseAndDisablingSpeakersOnResumePreservesEdit() async throws {
            let quotedScript = [
                TranscriptSegment(text: "\"hello world\"", start: 0, end: 70, words: [
                    TimedWord(text: "\"hello", start: 0, end: 0.5),
                    TimedWord(text: "world\"", start: 0.5, end: 70.0),
                ]),
            ]
            let analyzer = FakeAnalyzer(analysis: OneVoice.twoSpeakers, suspends: true)
            let h = try await Harness(script: quotedScript, analyzer: analyzer)
            let stop = StopSignal()
            let running = Task { await h.run(stop: stop) }
            try await h.until("the speaker step runs") { analyzer.analyzeCount == 1 }
            stop.stop(.pause(.user))
            try await h.until("the stop cancels the analysis") { analyzer.cancelledWhileWaiting == 1 }
            analyzer.resume()
            #expect(await running.value.0 == .paused(.user))

            let originalNote = try #require(await h.note())
            let originalSegments = originalNote.transcript
            let edited = [TranscriptSegment(text: "5'10\" tall", start: 0, end: 70,
                                            speaker: originalSegments.first?.speaker,
                                            speakerID: originalSegments.first?.speakerID,
                                            words: [
                                                TimedWord(text: "5'10\"", start: 0, end: 0.5),
                                                TimedWord(text: "tall", start: 0.5, end: 70.0),
                                            ])]
            _ = try await h.notes.mutate(h.noteID) { $0.transcript = edited }
            // User disables speaker identification before resuming.
            h.host.settings = JobSettings(allowSpeechDownload: true, identifySpeakers: false,
                                          allowSpeakerDownload: true, voicesGeneration: 7)

            let (resumed, _) = await h.run()
            #expect(resumed == .done)
            let finalNote = try #require(await h.note())
            #expect(finalNote.transcript == edited, "user edit must not be overwritten when resuming with speaker ID disabled")
            #expect(h.provenanceFiles.record(of: finalNote.transcript, in: h.noteID) == nil)
            #expect(h.provenanceFiles.record(of: originalSegments, in: h.noteID) != nil)
        }

        @Test func aCompletedCheckpointFindsAnOlderRunWithNormalizedQuotesAndKeepsLaterEdits() async throws {
            let script = [TranscriptSegment(text: "\"hello world\"", start: 0, end: 70, words: [
                TimedWord(text: "\"hello", start: 0, end: 1), TimedWord(text: "world\"", start: 1, end: 70)
            ])]
            let h = try await Harness(script: script, settings: JobSettings(allowSpeechDownload: true,
                                      identifySpeakers: false, allowSpeakerDownload: true))
            defer { try? FileManager.default.removeItem(at: h.root) }
            #expect(await h.run().0 == .done)
            let finished = try #require(await h.note())
            #expect(finished.transcript.map(\.text) == ["“hello world”"])
            let record = try #require(h.provenanceFiles.record(of: finished.transcript, in: h.noteID))
            #expect(!record.describes(script))
            let unrelated = [TranscriptSegment(text: "Unrelated version", start: 0, end: 70)]
            try h.provenanceFiles.save(ProvenanceRecord(provenance: record.provenance, transcript: unrelated), for: h.noteID)
            let checkpoint = try #require(h.checkpoints.saved.last)
            #expect(checkpoint.wordsComplete)
            try h.files.save(checkpoint, for: h.noteID)
            let edit = [TranscriptSegment(text: "My own words", start: 0, end: 70)]
            _ = try await h.notes.mutate(h.noteID) { $0.transcript = edit }
            #expect(await h.run().0 == .done)
            let resumed = try #require(await h.note())
            #expect(resumed.transcript == edit)
            #expect(resumed.versions?.count == finished.versions?.count)
            #expect(h.provenanceFiles.record(of: edit, in: h.noteID) == nil)
            #expect(h.provenanceFiles.record(of: finished.transcript, in: h.noteID) == record)
        }

        @Test func recoveryAfterSpeakerNormalizedQuotesCrossingTurnBoundaryPreservesTranscriptAndEdits() async throws {
            // Quotes cross a speaker turn boundary ("hello on speaker A, world" on speaker B):
            // speaker-specific D47 normalization yields "hello" / "world" (both orphan quotes dropped),
            // whose fingerprint differs from both raw ("hello / world") and one-voice (“hello / world”).
            let crossSpeakerScript = [
                TranscriptSegment(text: "\"hello", start: 0, end: 35, words: [
                    TimedWord(text: "\"hello", start: 0, end: 35),
                ]),
                TranscriptSegment(text: "world\"", start: 35, end: 70, words: [
                    TimedWord(text: "world\"", start: 35, end: 70),
                ]),
            ]
            let twoSpeakerTurns = SpeakerAnalysis(
                turns: [
                    SpeakerTurn(speakerID: "a", start: 0, end: 35),
                    SpeakerTurn(speakerID: "b", start: 35, end: 70),
                ],
                prints: []
            )
            let h = try await Harness(script: crossSpeakerScript, analyzer: FakeAnalyzer(analysis: twoSpeakerTurns))
            #expect(await h.run().0 == .done)

            let afterFirstRun = try #require(await h.note())
            #expect(afterFirstRun.transcript.map(\.text) == ["hello", "world"])
            let versionCountAfterFirstRun = afterFirstRun.versions?.count ?? 0
            #expect(h.provenanceFiles.record(of: afterFirstRun.transcript, in: h.noteID) != nil)

            // Simulate crash right after recordSpeakers saved provenance, before checkpoint deletion:
            // re-persist the completed words checkpoint, then let the user edit the note before Resume.
            let savedCheckpoint = try #require(h.checkpoints.saved.last)
            try h.files.save(savedCheckpoint, for: h.noteID)
            let edited = [
                TranscriptSegment(text: "User edited recovery", start: 0, end: 70,
                                  speaker: afterFirstRun.transcript.first?.speaker,
                                  speakerID: afterFirstRun.transcript.first?.speakerID,
                                  words: [TimedWord(text: "User edited recovery", start: 0, end: 70)]),
            ]
            _ = try await h.notes.mutate(h.noteID) { $0.transcript = edited }

            let (resumed, _) = await h.run()
            #expect(resumed == .done)
            let finalNote = try #require(await h.note())
            #expect(finalNote.transcript.map(\.text) == ["User edited recovery"],
                    "recovery resume must not overwrite the already-saved/edited transcript")
            #expect((finalNote.versions?.count ?? 0) == versionCountAfterFirstRun,
                    "recovery resume must not create another transcription version")
            #expect(h.provenanceFiles.record(of: finalNote.transcript, in: h.noteID) == nil,
                    "user edit must not acquire recognition provenance")
        }

        @Test func quotedTranscriptNormalizesAndKeepsProvenanceAcrossSpeakerOutcomesAndLeavesSpeakersOnlyUntouched() async throws {
            let quotedScript = [
                TranscriptSegment(text: "\"hello world\"", start: 0, end: 70, words: [
                    TimedWord(text: "\"hello", start: 0, end: 0.5),
                    TimedWord(text: "world\"", start: 0.5, end: 70.0),
                ]),
            ]

            // 1. Speaker analysis succeeds: quotes normalize and provenance stays attached with diarization.
            do {
                let h = try await Harness(script: quotedScript,
                                          analyzer: FakeAnalyzer(analysis: SpeakerAnalysis(turns: [SpeakerTurn(speakerID: "a", start: 0, end: 70)], prints: [])))
                #expect(await h.run().0 == .done)
                let note = try #require(await h.note())
                #expect(note.transcript.map(\.text) == ["\u{201C}hello world\u{201D}"])
                let rec = try #require(h.provenanceFiles.record(of: note.transcript, in: h.noteID))
                #expect(rec.speakerDiarization != nil)
            }

            // 2. Speaker analysis returns empty turns: quotes normalize and provenance still describes the note.
            do {
                let h = try await Harness(script: quotedScript,
                                          analyzer: FakeAnalyzer(analysis: SpeakerAnalysis(turns: [], prints: [])))
                #expect(await h.run().0 == .done)
                let note = try #require(await h.note())
                #expect(note.transcript.map(\.text) == ["\u{201C}hello world\u{201D}"])
                #expect(h.provenanceFiles.record(of: note.transcript, in: h.noteID) != nil,
                        "empty turns must re-point provenance to the quote-normalized transcript")
            }

            // 3. Speaker analysis fails: quotes normalize and provenance still describes the note.
            do {
                let h = try await Harness(script: quotedScript, analyzer: FailingAnalyzer())
                #expect(await h.run().0 == .done)
                let note = try #require(await h.note())
                #expect(note.speakerAnalysisFailure == .speakers)
                #expect(note.transcript.map(\.text) == ["\u{201C}hello world\u{201D}"])
                #expect(h.provenanceFiles.record(of: note.transcript, in: h.noteID) != nil)
            }

            // 4. Identify speakers (.speakersOnly) on an existing note with 5'10" leaves text and provenance untouched.
            do {
                let h = try await Harness(analyzer: FakeAnalyzer(analysis: SpeakerAnalysis(turns: [SpeakerTurn(speakerID: "a", start: 0, end: 2)], prints: [])))
                let existing = [
                    TranscriptSegment(text: "5'10\" tall", start: 0, end: 1, words: [
                        TimedWord(text: "5'10\"", start: 0, end: 0.5),
                        TimedWord(text: "tall", start: 0.5, end: 1.0),
                    ]),
                ]
                _ = try await h.notes.mutate(h.noteID) { $0.transcript = existing }
                let priorProvenance = ProvenanceRecord(
                    provenance: .appleRun(language: "en", inferenceMs: 10, resumedFromMs: 0, model: "test",
                                          device: RunDevice(model: "test", system: "iOS 26")),
                    transcript: existing
                )
                try h.provenanceFiles.save(priorProvenance, for: h.noteID)

                #expect(await h.run(kind: .speakersOnly).0 == .done)
                let note = try #require(await h.note())
                #expect(note.transcript.map(\.text) == ["5'10\" tall"], ".speakersOnly must never rewrite straight quotes")
                #expect(note.transcript[0].words.map(\.text) == ["5'10\"", "tall"])
                let rec = try #require(h.provenanceFiles.record(of: note.transcript, in: h.noteID))
                #expect(rec.words == priorProvenance.words)
            }
        }
    }
}
