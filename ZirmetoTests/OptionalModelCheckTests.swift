import Foundation
import Synchronization
import XCTest
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook
@testable import Zirmeto

/// The optional models are checked after the launch work, so the notes, Record and the queue never wait for them.
@MainActor final class OptionalModelCheckTests: XCTestCase {
    func testNotesShowAndTranscribeWhileAnOptionalModelIsStillChecked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("optional-check-\(UUID())")
        let note = try savedNote(in: root)
        let entered = expectation(description: "search model check entered")
        let started = expectation(description: "launch finished")
        let searchReady = expectation(description: "search told"), titlesReady = expectation(description: "titles told")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let searchChecked = Mutex(false), titlesChecked = Mutex(false)
        let search = SemanticSearchModelStore(root: root, installed: { true }, verified: { searchChecked.withLock { $0 } },
            verify: { entered.fulfill(); release.wait(); searchChecked.withLock { $0 = true }; return true })
        let titles = LocalLLMModelStore(root: root, installed: { true }, verified: { titlesChecked.withLock { $0 } },
            verify: { titlesChecked.withLock { $0 = true }; return true })
        let words = [TranscriptSegment(text: "Hello there.", start: 0, end: 1.5)]
        let test = TestGraph(root: root, transcriber: FakeTranscriber(.returns(words, total: 2)),
                             semanticSearchModels: search, localLLMModels: titles)
        defer { test.tearDown() }
        let graph = test.graph
        let tellSearch = search.onModelReady, tellTitles = titles.onModelReady
        search.onModelReady = { await tellSearch(); searchReady.fulfill() }
        titles.onModelReady = { await tellTitles(); titlesReady.fulfill() }

        let start = Task { _ = await graph.start(); started.fulfill() }
        await fulfillment(of: [entered, started], timeout: 30) // Outer hang guard; the check is still held.
        XCTAssertTrue(graph.startup.isReady, "Record and imports wait for this")
        XCTAssertEqual(graph.library.notes.map(\.id), [note.id])
        XCTAssertEqual(search.installation, .checking)
        XCTAssertEqual(titles.installation, .checking, "it waits its turn")
        XCTAssertFalse(titlesChecked.withLock { $0 }, "one file is read at a time")
        let guide = ModelGuideFactsLoader.build(
            ports: graph.settingsPorts, settings: graph.settings, processing: graph.processing, library: graph.library,
            remaining: .init(parakeet: 0, cohere: 0, speakers: 0, voices: 0, semanticSearch: 0, titleRefinement: 0))
        XCTAssertEqual(guide.semanticSearchState, .downloading(percent: 100), "not \"Not downloaded\"")
        XCTAssertEqual(guide.titleRefinementState, .downloading(percent: 100))

        graph.settings.recordConsent()
        graph.settings.identifySpeakers = false
        await graph.processing.transcribe(note.id)
        await graph.processing.coordinator?.awaitIdle()
        await waitUntil { graph.library.note(note.id)?.status == .ready }
        XCTAssertEqual(graph.library.note(note.id)?.text, "Hello there.")
        XCTAssertFalse(search.isInstalled)

        release.signal()
        await fulfillment(of: [searchReady, titlesReady], timeout: 30)
        XCTAssertTrue(search.isInstalled)
        XCTAssertTrue(titles.isInstalled)
        await start.value
    }

    func testAModelThatFailsItsCheckIsNotOfferedAndTheNextOneIsStillChecked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("optional-failed-\(UUID())")
        let note = try savedNote(in: root)
        let titlesReady = expectation(description: "titles told")
        let searchTold = Mutex(false), titlesChecked = Mutex(false)
        let search = SemanticSearchModelStore(root: root, installed: { true }, verified: { false }, verify: { false })
        let titles = LocalLLMModelStore(root: root, installed: { true }, verified: { titlesChecked.withLock { $0 } },
            verify: { titlesChecked.withLock { $0 = true }; return true })
        let test = TestGraph(root: root, semanticSearchModels: search, localLLMModels: titles)
        defer { test.tearDown() }
        search.onModelReady = { searchTold.withLock { $0 = true } }
        titles.onModelReady = { titlesReady.fulfill() }

        let report = await test.graph.start()
        await fulfillment(of: [titlesReady], timeout: 30)
        await search.settleVerification()
        XCTAssertEqual(report.failed, [:])
        XCTAssertEqual(test.graph.library.notes.map(\.id), [note.id])
        XCTAssertEqual(search.installation, .unavailable)
        XCTAssertFalse(searchTold.withLock { $0 })
        XCTAssertTrue(titles.isInstalled)
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() && clock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out")
    }

    private func savedNote(in root: URL) throws -> Note {
        var note = Note(title: "Plain", audioFilename: "audio.caf")
        note.duration = 2
        try NoteRepository(root: root).save(note)
        try Data().write(to: root.appendingPathComponent(note.id.uuidString).appendingPathComponent("audio.caf"))
        return note
    }
}
