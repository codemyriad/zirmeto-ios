import Foundation
import Synchronization
import XCTest
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoInference
import ZirmetoNotebook
import ZirmetoWhistle
@testable import Zirmeto

/// Cold imports must wait for installed Parakeet verification, independently of simulator memory reporting.
@MainActor final class ColdImportAdmissionTests: XCTestCase {
    func testInstalledParakeetPreventsTemporaryWhistleMemoryRejectionOfAutomaticImport() async throws {
        try await exercise(temporaryWhistleFailure: .memory)
    }

    func testOneProcessorFinishesVerificationBeforeReadingTheNotes() async throws {
        try await exercise(temporaryWhistleFailure: nil, startupProcessors: 1)
    }

    func testInstalledParakeetDoesNotPinAutomaticImportToTemporaryRunnableWhistle() async throws {
        try await exercise(temporaryWhistleFailure: nil)
    }

    func testUnavailableExplicitWhistleWaitsForTheInstalledParakeetFallback() async throws {
        try await exercise(temporaryWhistleFailure: .model, preference: .whistle, bundleVerified: false)
    }

    func testExplicitWhistleReleasesStartupWithoutWaitingForParakeetVerification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cold-explicit-\(UUID())")
        let suite = "zirmeto.cold-explicit.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("whistle", forKey: "speech.modelPreference")
        let entered = expectation(description: "background Parakeet verifier entered")
        let ready = expectation(description: "explicit Whistle startup completed")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let verified = Mutex(false)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(),
            whistle: .init(arm64: true, operatingSystemSupported: true, bundleVerified: true,
                           pipelineAccepted: true, deviceAccepted: true),
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30,
            availableMemory: { ParakeetMemory.beforeLoadBytes }, installed: { true },
            verified: { verified.withLock { $0 } },
            verify: { entered.fulfill(); release.wait(); verified.withLock { $0 = true }; return true },
            verifyBundle: { true })
        let graph = TestGraph(root: root, suite: suite, speechModels: store, modelRoot: root.appendingPathComponent("Models"))
        defer { graph.tearDown() }
        let published = expectation(description: "released background verification published")
        let previous = store.onChange
        var notified = false
        store.onChange = {
            previous()
            if store.installation == .verified && !notified { notified = true; published.fulfill() }
        }
        let start = Task { let report = await graph.graph.start(); ready.fulfill(); return report }
        await fulfillment(of: [entered, ready], timeout: 30) // Outer hang guard; verifier is still gated.
        XCTAssertTrue(graph.graph.startup.isReady)
        XCTAssertEqual(store.installation, .checking)
        XCTAssertEqual(store.selectedRecognizer(), .parakeet)
        XCTAssertFalse(verified.withLock { $0 })
        release.signal()
        _ = await start.value
        await fulfillment(of: [published], timeout: 30)
    }

    func testStartupReleasesAfterFailedVerificationAndKeepsTheFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cold-failed-\(UUID())")
        let suite = "zirmeto.cold-failed.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let entered = expectation(description: "failing verifier entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(),
            whistle: .init(arm64: true, operatingSystemSupported: true, bundleVerified: true,
                           pipelineAccepted: true, deviceAccepted: true),
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30,
            availableMemory: { ParakeetMemory.beforeLoadBytes }, installed: { true }, verified: { false },
            verify: { entered.fulfill(); release.wait(); throw CocoaError(.fileReadCorruptFile) }, verifyBundle: { true })
        let graph = TestGraph(root: root, suite: suite, speechModels: store, modelRoot: root.appendingPathComponent("Models"))
        defer { graph.tearDown() }
        let start = Task { await graph.graph.start() }
        await fulfillment(of: [entered], timeout: 30)
        XCTAssertFalse(graph.graph.startup.isReady)
        release.signal()
        let report = await start.value
        XCTAssertTrue(report.failed.isEmpty, "Failed model verification must not fail application startup")
        XCTAssertTrue(graph.graph.startup.isReady)
        XCTAssertEqual(store.installation, .unavailable)
        XCTAssertEqual(store.installation, .unavailable, "Failed integrity is never promoted to verified Parakeet")
    }

    func testMissingOrIncapableDevicesDoNotStartInstalledModelVerification() async throws {
        for (physicalMemory, installed) in [(UInt64(6) << 30, false), (UInt64(3) << 30, true)] {
            let suite = "zirmeto.cold-absent.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let calls = Mutex(0)
            let store = SpeechModelsStore(root: FileManager.default.temporaryDirectory, defaults: defaults,
                storage: FakeStorage(), whistle: .init(arm64: true, operatingSystemSupported: true, bundleVerified: true,
                                                     pipelineAccepted: true, deviceAccepted: true),
                parakeetLinked: true, platform: .iOS26, physicalMemory: physicalMemory,
                installed: { installed }, verified: { false }, verify: { calls.withLock { $0 += 1 }; return true },
                verifyBundle: { true })
            await store.verifyInstalledSpeech()
            XCTAssertEqual(store.installation, .missing)
            XCTAssertEqual(calls.withLock { $0 }, 0)
        }
    }

    private func exercise(temporaryWhistleFailure: JobFailure?, preference: SpeechModelPreference = .parakeet,
                          bundleVerified: Bool = true, startupProcessors: Int = 2) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cold-admission-\(UUID())")
        let suite = "zirmeto.cold-admission.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(preference.rawValue, forKey: "speech.modelPreference")
        defaults.set(NSNumber(value: 1), forKey: SettingsKeys.modelsConsentAt)
        let started = expectation(description: "installed model verification entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let checked = Mutex(false)
        let observations = AdmissionTrace()
        let acceptance = WhistleCapability(arm64: true, operatingSystemSupported: true, bundleVerified: true,
                                          pipelineAccepted: true, deviceAccepted: true)
        let models = SpeechModelsStore(root: root.appendingPathComponent("Models"), defaults: defaults,
            storage: FakeStorage(), whistle: acceptance, parakeetLinked: true, platform: .iOS26,
            physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { true }, verified: { checked.withLock { $0 } }, verify: {
                started.fulfill()
                release.wait() // Event gate on utility worker, never a main-actor sleep or time assertion.
                checked.withLock { $0 = true }
                return true
            }, verifyBundle: { bundleVerified })
        let parakeet = AdmissionProbe(recognizer: .parakeet, failure: nil, observations: observations)
        let whistle = AdmissionProbe(recognizer: .whistle, failure: temporaryWhistleFailure, observations: observations)
        let speech = RoutedTranscriber(legacy: parakeet, candidates: [parakeet, whistle]) { models.selectedRecognizer() }
        let graph = TestGraph(root: root, suite: suite, transcriber: speech, speechModels: models,
                              modelRoot: root.appendingPathComponent("Models"), startupProcessors: startupProcessors,
                              audio: FakeAudioProcessing(duration: 16.627, opensAnyFile: true))
        defer { graph.tearDown() }
        graph.graph.settings.queueHold = .user // Admission persists jobs but never runs fake/native inference.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audio = root.appendingPathComponent("Synthetic English cold admission.wav")
        // Minimal valid mono PCM WAV; FakeAudioProcessing supplies the admission test's duration.
        let header: [UInt8] = Array("RIFF".utf8) + [38, 0, 0, 0] + Array("WAVEfmt ".utf8)
            + [16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0x3e, 0, 0, 0, 0x7d, 0, 0, 2, 0, 16, 0]
            + Array("data".utf8) + [2, 0, 0, 0, 0, 0]
        try Data(header).write(to: audio)
        let prior = Note(title: "Earlier note")
        try NoteRepository(root: root).save(prior)
        let read = expectation(description: "an earlier note was read")
        let checkedAtRead = Mutex<Bool?>(nil)
        let start = Task {
            await Note.$onDecode.withValue({ id in
                if id == prior.id {
                    let verified = checked.withLock { $0 }
                    checkedAtRead.withLock { $0 = verified }
                    read.fulfill()
                }
            }) { await graph.graph.start() }
        }
        let imported = graph.graph.imports.importFile(audio, opensNote: true)
        await fulfillment(of: startupProcessors > 1 ? [started, read] : [started], timeout: 30)
        if startupProcessors == 1 { XCTAssertNil(checkedAtRead.withLock { $0 }) }
        XCTAssertFalse(graph.graph.library.isLoaded)
        XCTAssertNil(graph.graph.library.note(prior.id))
        XCTAssertEqual(models.installation, .checking,
                       "Unchecked Parakeet weights cannot be selected yet")
        let prematureReady = graph.graph.startup.isReady
        var beforeRelease: [String: Any] = [:]
        if prematureReady {
            // On unfixed main, complete the import while the verifier remains gated to diagnose the exact loss.
            if let outcome = await imported.value, case .created(let id) = outcome {
                beforeRelease = ["noteStatus": graph.graph.library.note(id).map { String(describing: $0.status) } ?? "missing",
                                 "jobRecognizer": graph.graph.processing.state.jobs[id]?.recognizer ?? "none"]
            }
        }
        XCTAssertFalse(prematureReady, "Startup released import/recording admission before installed-model verification")
        release.signal()
        _ = await start.value
        if startupProcessors == 1 { await fulfillment(of: [read], timeout: 30) }
        XCTAssertEqual(checkedAtRead.withLock { $0 }, startupProcessors == 1)
        XCTAssertEqual(graph.graph.library.note(prior.id)?.title, prior.title)
        guard let outcome = await imported.value, case .created(let id) = outcome else {
            return XCTFail("Expected a new automatic audio import")
        }
        XCTAssertEqual(models.installation, .verified)
        XCTAssertEqual(models.selectedRecognizer(), .parakeet)
        XCTAssertEqual(graph.graph.processing.state.jobs[id]?.recognizer, "parakeet")
        XCTAssertEqual(graph.graph.processing.state.jobs[id]?.state, .queued)
        let storedNote = await graph.graph.library.noteStore?.note(id)
        XCTAssertEqual(storedNote?.status, .queued)
        let calls = observations.values
        let diagnostic: [String: Any] = ["scenario": temporaryWhistleFailure == nil ? "runnableWhistle" : "whistleMemoryRejected",
            "fakeAdapters": true, "simulatorMemoryNotConsulted": true, "startupReleasedBeforeVerification": prematureReady,
            "beforeVerifierRelease": beforeRelease, "unavailabilityChecked": calls,
            "finalJobRecognizer": graph.graph.processing.state.jobs[id]?.recognizer ?? "none"]
        let bytes = try JSONSerialization.data(withJSONObject: diagnostic, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
        attachment.name = "cold-import-admission-\(temporaryWhistleFailure == nil ? "runnable" : "memory")"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertFalse(calls.contains("whistle"), "Cold admission consulted the temporary fallback instead of verified preferred Parakeet")
    }
}

private struct AdmissionProbe: Transcribing {
    let recognizer: SpeechRecognizer
    let failure: JobFailure?
    let observations: AdmissionTrace
    func unavailability(locale: Locale) async -> JobFailure? {
        observations.record(recognizer.rawValue)
        return failure
    }
    func assetStatus(locale: Locale) async -> ModelPartStatus { .ready }
    func speechLanguages() async -> [SpeechLanguage] { [] }
    func installAssets(locale: Locale, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
    func transcribe(_ request: TranscriptionRequest, events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws -> TranscriptionResult {
        throw TranscriptionError.failed(.model) // Queue hold must prevent decoding in this admission-only test.
    }
}

private final class AdmissionTrace: Sendable {
    private let items = Mutex<[String]>([])
    func record(_ value: String) { items.withLock { $0.append(value) } }
    var values: [String] { items.withLock { $0 } }
}
