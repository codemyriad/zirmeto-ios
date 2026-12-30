import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import ZirmetoWhistle
import Foundation
import Synchronization
import Testing
@testable import ZirmetoInference

/// Deterministic, event-gated tests (D88: zero fixed sleeps) for D-1336:
/// - Thermal, Low Power Mode, D75.1 3 GB RAM floor, and available-memory headroom guards.
/// - Live closed-segment word emission (`onLiveWords`).
/// - Pause under thermal/Low Power Mode releasing `NativeBudget`, followed by lossless resume from checkpoint
///   with zero dropped segments.
/// - Monotonic generation coordination preventing stale wakeups after `stop(noteID:)` or `preempt()`.
@Suite(.serialized) struct LiveTranscriptionGuardTests {
    final class EventGate: Sendable {
        private let lock = Mutex<(signaled: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

        func signal() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock { s in
                if s.signaled { return [] }
                s.signaled = true
                let list = s.waiters
                s.waiters.removeAll()
                return list
            }
            for cont in waiters { cont.resume() }
        }

        func wait() async {
            await withCheckedContinuation { cont in
                let ready: Bool = lock.withLock { s in
                    if s.signaled { return true }
                    s.waiters.append(cont)
                    return false
                }
                if ready { cont.resume() }
            }
        }
    }

    private static func make48kPCM16LE(seconds: Int, startSecond: Int = 0) -> Data {
        let rate = 48_000
        let totalFrames = seconds * rate
        var data = Data(capacity: totalFrames * 2)
        for offset in 0..<seconds {
            let sec = startSecond + offset
            let amp = Double(min(sec + 5, 50)) / 100.0 * 0.5
            for f in 0..<rate {
                let sampleDouble: Double
                if f >= rate / 4 && f < rate * 11 / 20 {
                    let phase = 2.0 * Double.pi * 1_000.0 * Double(f) / Double(rate)
                    sampleDouble = sin(phase) * amp
                } else {
                    sampleDouble = 0
                }
                var i16 = Int16(max(-32768, min(32767, Int((sampleDouble * 32768.0).rounded())))).littleEndian
                withUnsafeBytes(of: &i16) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    private static func writeCAF(to url: URL, sampleRate: Double = 48_000, pcm: Data, finalized: Bool) throws {
        var out = Data()
        out.append(contentsOf: "caff".utf8)
        out.append(contentsOf: [0, 1, 0, 0])
        out.append(contentsOf: "desc".utf8)
        appendBE(&out, Int64(32))
        appendBE(&out, sampleRate.bitPattern)
        out.append(contentsOf: "lpcm".utf8)
        appendBE(&out, UInt32(2))
        appendBE(&out, UInt32(2))
        appendBE(&out, UInt32(1))
        appendBE(&out, UInt32(1))
        appendBE(&out, UInt32(16))
        out.append(contentsOf: "data".utf8)
        appendBE(&out, finalized ? Int64(pcm.count + 4) : Int64(-1))
        appendBE(&out, UInt32(0))
        out.append(pcm)
        try out.write(to: url)
    }

    private static func appendCAF(to url: URL, extraPCM: Data) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: extraPCM)
    }

    private static func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    @Test func coherePublishesAClosedPhraseWithoutWaitingForTheNextWholeSecond() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), url = root.appendingPathComponent("capture.caf")
        let snapshots = Mutex<[Int]>([]), calls = Mutex(0)
        let transcriber = try HeadStartPrecomputeTests.recordingCohere(root: root, onDecode: { _ in
            calls.withLock { $0 += 1 }
        })
        let pre = CAFPrefixPrecomputer(
            checkpoints: CheckpointFiles(noteDirectory: { _ in root }), budget: NativeBudget(),
            mode: { .transcribeWhileRecording }, engine: { .cohere(transcriber) },
            pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 }, isLowPowerModeEnabled: { false }),
            onLiveWords: { _, words, _ in snapshots.withLock { $0.append(words.count) } }
        )
        // The first burst ends at 550 ms. With only 1 s safe, there is too little silence to close it.
        let pcm = Self.make48kPCM16LE(seconds: 2), bytesPerTenth = 9_600
        try Self.writeCAF(to: url, pcm: pcm.prefix(11 * bytesPerTenth), finalized: false)
        await pre.runOnce(noteID: id, captureURL: url)
        #expect(calls.withLock { $0 } == 0)
        // Now 1.7 s are safe. The first span has closed and the second must stay open.
        try Self.appendCAF(to: url, extraPCM: pcm[11 * bytesPerTenth ..< 18 * bytesPerTenth])
        await pre.runOnce(noteID: id, captureURL: url)
        #expect(calls.withLock { $0 } == 1)
        #expect(snapshots.withLock { $0 } == [5])
    }

    @Test func onlyLiveWordsCanResumeWhenMemoryPressureReturnsToNormal() {
        let warning = MemoryWarningState()
        #expect(!warning.isActive)
        #expect(!warning.pausesIndexing)
        #expect(!warning.pressureReturnedToNormal())

        warning.receivedWarning()
        warning.receivedWarning()
        #expect(warning.isActive)
        #expect(warning.pausesIndexing)
        #expect(warning.pressureReturnedToNormal())
        #expect(!warning.pressureReturnedToNormal())
        #expect(!warning.isActive)
        #expect(warning.pausesIndexing)

        warning.receivedWarning()
        #expect(warning.isActive)
        warning.becameActive()
        #expect(!warning.isActive)
        #expect(!warning.pausesIndexing)
        #expect(!warning.pressureReturnedToNormal())
    }

    @Test func cohereGrowingCAFPausesForMemoryWarningAndResumesWithoutRepeatingWords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), url = root.appendingPathComponent("capture.caf")
        let checkpoint = CheckpointFiles(noteDirectory: { _ in root })
        let budget = NativeBudget()
        let warning = MemoryWarningState(), calls = Mutex(0), acquired = Mutex(0), released = Mutex(0)
        let first = EventGate(), paused = EventGate(), complete = EventGate()
        let transcriber = try HeadStartPrecomputeTests.recordingCohere(root: root, onDecode: { _ in
            calls.withLock { $0 += 1 }
        })
        // Only one closed phrase before the memory warning.
        try Self.writeCAF(to: url, pcm: Self.make48kPCM16LE(seconds: 2), finalized: false)
        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoint, budget: budget, mode: { .transcribeWhileRecording }, engine: { .cohere(transcriber) },
            pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 }, isLowPowerModeEnabled: { false },
                            isMemoryWarningActive: { warning.isActive }),
            pollInterval: .seconds(60),
            onLiveWords: { note, words, _ in
                #expect(note == id)
                if words.count == 5 { first.signal() }
                if words.count == 20 { complete.signal() }
            },
            onPressureStateChanged: { _, reason in if reason == .lowMemoryHeadroom { paused.signal() } },
            onBeginAudioWork: { acquired.withLock { $0 += 1 } },
            onEndAudioWork: { released.withLock { $0 += 1 } }
        )
        pre.start(noteID: id, captureURL: url)
        await first.wait()
        warning.receivedWarning()
        pre.wake()
        await paused.wait()
        #expect(!budget.isHeld)
        #expect(calls.withLock { $0 } == 1)
        try Self.appendCAF(to: url, extraPCM: Self.make48kPCM16LE(seconds: 3, startSecond: 2))
        try #require(warning.pressureReturnedToNormal())
        pre.wake()
        await complete.wait()
        await pre.preempt()
        pre.wake()
        #expect(!budget.isHeld)
        #expect(calls.withLock { $0 } == 4)
        #expect(acquired.withLock { $0 } == 2)
        #expect(released.withLock { $0 } == 2)
        #expect(pre.hasPrecomputeCheckpoint(for: id))
        pre.discardPrecomputedSpans(for: id)
        #expect(!pre.hasPrecomputeCheckpoint(for: id))
    }

    @Test func switchingEnginesBeforeStopDoesNotKeepTheCAFForAnIncompatibleCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), url = root.appendingPathComponent("capture.caf")
        let transcriber = try HeadStartPrecomputeTests.recordingCohere(root: root, onDecode: { _ in })
        let useCohere = Mutex(true)
        let pre = CAFPrefixPrecomputer(
            checkpoints: CheckpointFiles(noteDirectory: { _ in root }), budget: NativeBudget(),
            mode: { .transcribeWhileRecording }, engine: { useCohere.withLock { $0 } ? .cohere(transcriber) : .none },
            pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 }, isLowPowerModeEnabled: { false })
        )
        try Self.writeCAF(to: url, pcm: Self.make48kPCM16LE(seconds: 3), finalized: false)
        await pre.runOnce(noteID: id, captureURL: url)
        try #require(pre.hasPrecomputeCheckpoint(for: id))
        useCohere.withLock { $0 = false }
        #expect(!pre.hasPrecomputeCheckpoint(for: id))
    }

    @Test func cohereLiveImmediateResumeDuringDecodeRejectsOldGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), url = root.appendingPathComponent("capture.caf")
        let budget = NativeBudget(), entered = EventGate(), finish = DispatchSemaphore(value: 0)
        let resumed = EventGate(), published = Mutex(0), calls = Mutex(0)
        let transcriber = try HeadStartPrecomputeTests.recordingCohere(root: root, onDecode: { _ in
            if calls.withLock({ $0 += 1; return $0 }) == 1 {
                entered.signal()
                finish.wait()
            }
        })
        try Self.writeCAF(to: url, pcm: Self.make48kPCM16LE(seconds: 2), finalized: false)
        let pre = CAFPrefixPrecomputer(
            checkpoints: CheckpointFiles(noteDirectory: { _ in root }), budget: budget,
            mode: { .transcribeWhileRecording }, engine: { .cohere(transcriber) },
            pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 }, isLowPowerModeEnabled: { false }),
            onLiveWords: { _, _, _ in published.withLock { $0 += 1 }; resumed.signal() }
        )
        pre.start(noteID: id, captureURL: url)
        await entered.wait()
        pre.suspend()
        pre.start(noteID: id, captureURL: url)
        finish.signal()
        await resumed.wait()
        await pre.stop(noteID: id)
        #expect(calls.withLock { $0 } == 2)
        #expect(published.withLock { $0 } == 1)
        #expect(!budget.isHeld)
    }

    @Test func stoppingAndRemovingAModelMustJoinTheSameInFlightDecode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), url = root.appendingPathComponent("capture.caf")
        let budget = NativeBudget(), entered = EventGate(), finish = DispatchSemaphore(value: 0)
        let transcriber = try HeadStartPrecomputeTests.recordingCohere(root: root, onDecode: { _ in
            entered.signal()
            finish.wait()
        })
        try Self.writeCAF(to: url, pcm: Self.make48kPCM16LE(seconds: 3), finalized: false)
        let pre = CAFPrefixPrecomputer(
            checkpoints: CheckpointFiles(noteDirectory: { _ in root }), budget: budget,
            mode: { .transcribeWhileRecording }, engine: { .cohere(transcriber) },
            pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 }, isLowPowerModeEnabled: { false })
        )
        pre.start(noteID: id, captureURL: url)
        await entered.wait()
        #expect(pre.cancelCurrent(noteID: UUID()) == nil)
        let stop = pre.cancelCurrent(noteID: id)
        let removal = pre.cancelCurrent()
        #expect(stop != nil)
        #expect(stop == removal)
        #expect(budget.isHeld)
        finish.signal()
        await removal?.value
        await stop?.value
        #expect(!budget.isHeld)
        #expect(pre.cancelCurrent() == nil)
        #expect(!pre.hasPrecomputeCheckpoint(for: id))
    }

    @Test func cohereCancelDuringNativeCallLeavesWriterFreeAndRejectsLateWords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), url = root.appendingPathComponent("capture.caf")
        let budget = NativeBudget(), entered = EventGate(), finish = DispatchSemaphore(value: 0)
        let published = Mutex(0)
        let transcriber = try HeadStartPrecomputeTests.recordingCohere(root: root, onDecode: { _ in
            entered.signal()
            finish.wait()
        })
        try Self.writeCAF(to: url, pcm: Self.make48kPCM16LE(seconds: 3), finalized: false)
        let pre = CAFPrefixPrecomputer(
            checkpoints: CheckpointFiles(noteDirectory: { _ in root }), budget: budget,
            mode: { .transcribeWhileRecording }, engine: { .cohere(transcriber) },
            pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 }, isLowPowerModeEnabled: { false }),
            onLiveWords: { _, _, _ in published.withLock { $0 += 1 } }
        )
        let running = Task { await pre.runOnce(noteID: id, captureURL: url) }
        await entered.wait()
        do {
            defer { running.cancel(); finish.signal() }
            try Self.appendCAF(to: url, extraPCM: Self.make48kPCM16LE(seconds: 2, startSecond: 3))
            #expect(try LiveCAFReader.inspect(url: url).totalFrames == 5 * 48_000)
        }
        await running.value
        #expect(!budget.isHeld)
        #expect(published.withLock { $0 } == 0)
        #expect(!pre.hasPrecomputeCheckpoint(for: id))
    }

    @Test func cohereGuardsBeforeLoadingAndAgainBeforeEachDecode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), url = root.appendingPathComponent("capture.caf")
        let loads = Mutex(0), calls = Mutex(0), available = Mutex(CohereMemory.beforeLoadBytes)
        let transcriber = try HeadStartPrecomputeTests.recordingCohere(root: root, onLoad: {
            loads.withLock { $0 += 1 }
            available.withLock { $0 = CohereMemory.beforeWindowBytes - 1 }
        }, onDecode: { _ in calls.withLock { $0 += 1 } })
        let unverified = try HeadStartPrecomputeTests.recordingCohere(root: root.appendingPathComponent("unverified"),
            verified: false, onLoad: { loads.withLock { $0 += 1 } })
        try Self.writeCAF(to: url, pcm: Self.make48kPCM16LE(seconds: 3), finalized: false)
        let priorWarning = MemoryWarningState()
        priorWarning.receivedWarning()
        let normal = PrecomputePressure(thermalState: { .nominal }, availableMemory: { available.withLock { $0 } },
                                        isLowPowerModeEnabled: { false }, physicalMemory: { 4 << 30 },
                                        isMemoryWarningActive: { priorWarning.isActive })
        let budget = NativeBudget()
        func run(_ mode: TranscriptionMode = .transcribeWhileRecording, _ pressure: PrecomputePressure,
                 adapter: CohereTranscriber? = nil) async {
            let pre = CAFPrefixPrecomputer(checkpoints: CheckpointFiles(noteDirectory: { _ in root }), budget: budget,
                                            mode: { mode }, engine: { .cohere(adapter ?? transcriber) }, pressure: pressure)
            await pre.runOnce(noteID: id, captureURL: url)
        }
        // A warning before Record blocks the load. A normal event alone cannot override low headroom.
        await run(.transcribeWhileRecording, normal)
        try #require(priorWarning.pressureReturnedToNormal())
        available.withLock { $0 = CohereMemory.beforeLoadBytes - 1 }
        await run(.transcribeWhileRecording, normal)
        available.withLock { $0 = CohereMemory.beforeLoadBytes }
        #expect(loads.withLock { $0 } == 0)
        await run(.afterStop, normal)
        await run(.recordOnly, normal)
        await run(.transcribeWhileRecording, normal, adapter: unverified)
        for change in 0..<7 {
            var pressure = normal
            switch change {
            case 0: pressure.isAppActive = { false }
            case 1: pressure.isLowPowerModeEnabled = { true }
            case 2: pressure.thermalState = { .serious }
            case 3: pressure.physicalMemory = { SpeechCapability.cohereMinimumPhysicalMemory - 1 }
            case 4: pressure.availableMemory = { CohereMemory.beforeLoadBytes - 1 }
            case 5: pressure.hasForegroundSavedJob = { true }
            default: pressure.isMemoryWarningActive = { true }
            }
            await run(.transcribeWhileRecording, pressure)
        }
        try #require(budget.tryAcquire())
        await run(.transcribeWhileRecording, normal)
        budget.release()
        #expect(loads.withLock { $0 } == 0)
        await run(.transcribeWhileRecording, normal)
        #expect(loads.withLock { $0 } == 1)
        #expect(calls.withLock { $0 } == 0)
        #expect(!budget.isHeld)
    }

    private static func deterministicWhistleBackend(
        onPrepare: (@Sendable () -> Void)? = nil,
        onTranscribe: (@Sendable () -> Void)? = nil
    ) -> WhistleSessionBackend {
        let zeroVADState: WhistleVAD.State = {
            let filterData = try! JSONEncoder().encode(SpeechInputFilter())
            let filterJSON = String(decoding: filterData, as: UTF8.self)
            let json = #"{"filter":\#(filterJSON),"recurrent":[0]}"#
            return try! JSONDecoder().decode(WhistleVAD.State.self, from: Data(json.utf8))
        }()
        return WhistleSessionBackend(
            makeVAD: { _ in
                WhistleSessionBackend.VADHandle(
                    probability: { frame in
                        let peak = frame.map(abs).max() ?? 0
                        return peak >= 0.01 ? 0.9 : 0.05
                    },
                    state: { zeroVADState },
                    restore: { _ in }
                )
            },
            prepare: { _, _ in onPrepare?() },
            transcribe: { samples, _, _, submitted, resultReady in
                submitted?()
                onTranscribe?()
                let dur = Double(samples.count) / 16_000.0
                let peakBucket = Int(((samples.map(abs).max() ?? 0) * 1000).rounded())
                let text = "seg\(samples.count)_\(peakBucket)"
                let end = max(0.1, dur - 0.05)
                let json = #"{"text":"\#(text)","language":"en","words":[{"word":"\#(text)","start":0.05,"end":\#(end),"probability":0.99}]}"#
                let res = try WhistleResult.parse(Data(json.utf8), samples: samples.count)
                await resultReady?()
                return res
            },
            close: { true }
        )
    }

    // MARK: - 1. Resource / Thermal / Low Power / Physical RAM Floor Guard

    @Test func precomputePressureRespectsThermalLowPowerMemoryAndPhysicalFloor() {
        let nominal = PrecomputePressure(
            isAppActive: { true },
            thermalState: { .nominal },
            availableMemory: { 2 << 30 },
            hasForegroundSavedJob: { false },
            isLowPowerModeEnabled: { false },
            physicalMemory: { 4 << 30 }
        )
        #expect(nominal.yieldReason(minMemoryBytes: Int64(WhistleCapability.loadHeadroom)) == nil)
        #expect(nominal.yieldReason(minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                                    minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory) == nil)

        // Fair thermal state stays permitted; serious and critical pause live preview.
        var fair = nominal
        fair.thermalState = { .fair }
        #expect(fair.yieldReason() == nil)

        var serious = nominal
        serious.thermalState = { .serious }
        #expect(serious.yieldReason() == .thermal)

        var critical = nominal
        critical.thermalState = { .critical }
        #expect(critical.yieldReason() == .thermal)

        // Low Power Mode pauses live preview.
        var lowPower = nominal
        lowPower.isLowPowerModeEnabled = { true }
        #expect(lowPower.yieldReason() == .lowPowerMode)

        // D75.1 3 GB RAM floor: 3 GB device (~2.8 GiB reported) allows Whistle, denies Parakeet; < 2 GiB denies all.
        var threeGB = nominal
        threeGB.physicalMemory = { 2_800 << 20 }
        #expect(threeGB.yieldReason(minMemoryBytes: Int64(WhistleCapability.loadHeadroom),
                                    minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes) == nil)
        #expect(threeGB.yieldReason(minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                                    minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory) == .physicalMemoryFloor)

        var subFloor = nominal
        subFloor.physicalMemory = { 1_500 << 20 }
        #expect(subFloor.yieldReason() == .physicalMemoryFloor)

        // Available memory headroom, backgrounding, and foreground saved job.
        var lowHeadroom = nominal
        lowHeadroom.availableMemory = { 128 << 20 }
        #expect(lowHeadroom.yieldReason(minMemoryBytes: Int64(WhistleCapability.loadHeadroom)) == .lowMemoryHeadroom)

        var backgrounded = nominal
        backgrounded.isAppActive = { false }
        #expect(backgrounded.yieldReason() == .backgrounded)

        var foregroundJob = nominal
        foregroundJob.hasForegroundSavedJob = { true }
        #expect(foregroundJob.yieldReason() == .foregroundJob)
    }

    // MARK: - 2. Thermal Pause & Resume With Zero Dropped Segments

    @Test func whistleLiveTranscriptionPausesUnderThermalAndResumesWithoutDroppingSegments() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        // First compute the exact reference words over a 12 s CAF in a single uninterrupted pass.
        let fullPCM = Self.make48kPCM16LE(seconds: 12)
        let refNote = Note(title: "Reference", audioFilename: "capture.caf")
        try await store.save(refNote)
        let refURL = store.audioURL(for: refNote)
        try Self.writeCAF(to: refURL, pcm: fullPCM, finalized: false)
        let refWords = Mutex<[DraftWord]>([])
        let refPre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: { .whistle(.init(acceptance: { capability }, backend: Self.deterministicWhistleBackend(), skipBundleVerification: true)) },
            pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 },
                                         isLowPowerModeEnabled: { false }, physicalMemory: { 4 << 30 }),
            safetyMarginFrames: 4_800,
            onLiveWords: { _, words, _ in refWords.withLock { $0 = words } }
        )
        await refPre.runOnce(noteID: refNote.id, captureURL: refURL)
        let expectedWords = refWords.withLock { $0 }
        #expect(expectedWords.count >= 6, "Expected deterministic reference to emit multiple closed VAD segments")

        // Now run live continuous mode on a growing CAF: start with 6 s, trigger thermal .serious after >= 3 words,
        // append the remaining 6 s while paused, clear thermal, wake, and verify every segment is recovered cleanly.
        let note = Note(title: "LivePauseResume", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        let firstHalf = fullPCM.prefix(6 * 48_000 * 2)
        let secondHalf = fullPCM.dropFirst(6 * 48_000 * 2)
        try Self.writeCAF(to: cafURL, pcm: Data(firstHalf), finalized: false)

        let thermal = Mutex(ProcessInfo.ThermalState.nominal)
        let budget = NativeBudget()
        let latestWords = Mutex<[DraftWord]>([])
        let gotFirstBatch = EventGate()
        let pausedForThermal = EventGate()
        let gotAllWords = EventGate()
        let targetCount = expectedWords.count

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: budget,
            mode: { .transcribeWhileRecording },
            engine: { .whistle(.init(acceptance: { capability }, backend: Self.deterministicWhistleBackend(), skipBundleVerification: true)) },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { thermal.withLock { $0 } },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 4 << 30 }
            ),
            safetyMarginFrames: 4_800,
            pollInterval: .seconds(60),
            onLiveWords: { _, words, _ in
                latestWords.withLock { $0 = words }
                if words.count >= 3 { gotFirstBatch.signal() }
                if words.count >= targetCount { gotAllWords.signal() }
            },
            onPressureStateChanged: { _, reason in
                if reason == .thermal { pausedForThermal.signal() }
            }
        )

        pre.start(noteID: note.id, captureURL: cafURL)
        await gotFirstBatch.wait()

        // Trigger thermal pressure and wake the follower so it yields immediately.
        thermal.withLock { $0 = .serious }
        pre.wake()
        await pausedForThermal.wait()

        // While paused under thermal pressure, NativeBudget MUST be released.
        #expect(budget.tryAcquire(), "NativeBudget must be released while paused for thermal pressure")
        budget.release()

        // Audio capture continues unaffected while live preview is paused.
        try Self.appendCAF(to: cafURL, extraPCM: Data(secondHalf))

        // Thermal pressure clears -> wake follower -> resumes from checkpoint with zero dropped segments.
        thermal.withLock { $0 = .nominal }
        pre.wake()
        await gotAllWords.wait()
        await pre.stop(noteID: note.id)

        let finalLiveWords = latestWords.withLock { $0 }
        #expect(finalLiveWords.map(\.text) == expectedWords.map(\.text),
                "Thermal pause and resume must preserve every closed VAD segment without drops")
        #expect(finalLiveWords.map(\.startMs) == expectedWords.map(\.startMs))
    }

    // MARK: - 3. Low Power Mode Deferral & Automatic Resume

    @Test func whistleLiveTranscriptionDefersUnderLowPowerModeAndStartsWhenCleared() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        let note = Note(title: "LowPowerLive", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 6), finalized: false)

        let lowPower = Mutex(true)
        let prepareCalls = Mutex(0)
        let pausedGate = EventGate()
        let liveWordsGate = EventGate()
        let collectedWords = Mutex<[DraftWord]>([])

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .whistle(.init(
                    acceptance: { capability },
                    backend: Self.deterministicWhistleBackend(onPrepare: { prepareCalls.withLock { $0 += 1 } }),
                    skipBundleVerification: true
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { lowPower.withLock { $0 } },
                physicalMemory: { 4 << 30 }
            ),
            safetyMarginFrames: 4_800,
            pollInterval: .seconds(60),
            onLiveWords: { _, words, _ in
                collectedWords.withLock { $0 = words }
                if !words.isEmpty { liveWordsGate.signal() }
            },
            onPressureStateChanged: { _, reason in
                if reason == .lowPowerMode { pausedGate.signal() }
            }
        )

        pre.start(noteID: note.id, captureURL: cafURL)
        await pausedGate.wait()
        #expect(prepareCalls.withLock { $0 } == 0, "Low Power Mode must not allocate native models while deferred")

        lowPower.withLock { $0 = false }
        pre.wake()
        await liveWordsGate.wait()
        await pre.stop(noteID: note.id)

        #expect(prepareCalls.withLock { $0 } == 1)
        #expect(!collectedWords.withLock { $0 }.isEmpty)
    }

    // MARK: - 4. Generation Guard Against Stale Wakeup After Stop / Preempt

    @Test func stopAndPreemptGenerationPreventStaleWakeupFromRestarting() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        let note = Note(title: "StopRace", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 6), finalized: false)

        let transcribeCount = Mutex(0)
        let gotWords = EventGate()

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .whistle(.init(
                    acceptance: { capability },
                    backend: Self.deterministicWhistleBackend(onTranscribe: { transcribeCount.withLock { $0 += 1 } }),
                    skipBundleVerification: true
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 4 << 30 }
            ),
            safetyMarginFrames: 4_800,
            pollInterval: .seconds(60),
            onLiveWords: { _, words, _ in
                if !words.isEmpty { gotWords.signal() }
            }
        )

        pre.start(noteID: note.id, captureURL: cafURL)
        await gotWords.wait()
        await pre.stop(noteID: note.id)

        let countAfterStop = transcribeCount.withLock { $0 }
        try Self.appendCAF(to: cafURL, extraPCM: Self.make48kPCM16LE(seconds: 4, startSecond: 6))
        // Stale thermal/power wakeups after stop must never restart the follower.
        pre.wake()
        await pre.preempt()
        pre.wake()

        #expect(transcribeCount.withLock { $0 } == countAfterStop,
                "Stale wakeups after stop/preempt must never restart live transcription")
    }

    // MARK: - 5. WakeSignal Timeout Delivered Before Continuation Registration

    @Test func wakeSignalDoesNotLoseTimeoutDeliveredBeforeWaiterRegistration() async {
        let signal = WakeSignal()
        let epoch = signal.currentEpoch()
        let capturedFire = Mutex<(@Sendable () -> Void)?>(nil)
        let firedBeforeRegister = Mutex(false)

        await signal.wait(
            since: epoch,
            timeout: .seconds(60),
            cancel: CancelFlag(),
            beforeRegister: {
                let fire = capturedFire.withLock { $0 }
                fire?()
                firedBeforeRegister.withLock { $0 = true }
            },
            scheduleTimeout: { fire in
                capturedFire.withLock { $0 = fire }
                return Task {}
            }
        )

        #expect(firedBeforeRegister.withLock { $0 }, "Timeout was deterministically delivered before continuation registration")
    }

    // MARK: - 6. Cancelled Parakeet Restoration Preserves Checkpoint & Clips

    private final class StubSpeechDecoder: SpeechDecoding {
        func decode(_ samples: [Float]) throws -> RecognizedTokens {
            RecognizedTokens(text: "▁hello", tokens: ["▁hello"], timestamps: [0.2], durations: [0.3])
        }
    }

    private final class StubSpeechDetector: SpeechDetecting, @unchecked Sendable {
        func reset() {}
        func acceptWaveform(_ window: [Float]) {}
        func empty() -> Bool { true }
        func front() -> SpeechFeed.Segment { .init(0, []) }
        func pop() {}
        func flush() {}
    }

    private final class StubDiarizer: StreamingDiarizer, @unchecked Sendable {
        var turns: [DiarizerTurn] = []
        var elapsedMs: Int64 = 0
        var state: DiarizerState { DiarizerState(cache: [0.5], elapsedMs: elapsedMs, turns: turns) }
        init(restored: DiarizerState?) {
            if let restored { turns = restored.turns; elapsedMs = restored.elapsedMs }
        }
        func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
            let durationMs = Int64(audio.samples.count) * 1000 / Int64(audio.sampleRate)
            let turn = DiarizerTurn(startMs, startMs + durationMs, 0)
            turns.append(turn)
            elapsedMs += 10
            return [turn]
        }
    }

    private struct StubSpeakerEngines: SpeakerEngines {
        func openDiarizer(restored: DiarizerState?) throws -> any StreamingDiarizer {
            StubDiarizer(restored: restored)
        }
        func prints(_ audio: any PcmSource, windows: [String: [PrintWindow]],
                    active: () throws -> Void) throws -> [String: Voiceprint] { [:] }
        func run<Value: Sendable>(_ work: @Sendable () throws -> Value) async throws -> Value { try work() }
    }

    private static func installSparseModel(_ model: ModelDescriptor, in root: URL) throws {
        let dir = model.directory(in: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for artifact in model.artifacts {
            let url = dir.appendingPathComponent(artifact.name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(artifact.size))
            try handle.close()
        }
        try Data("notices".utf8).write(to: dir.appendingPathComponent(ModelDescriptor.noticeFile))
    }

    @Test func parakeetCancelledPrefixVerificationPreservesCheckpointAndClips() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let parakeetModels = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let note = Note(title: "ParakeetClipPreserve", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        let fullPCM = Self.make48kPCM16LE(seconds: 35)
        try Self.writeCAF(to: cafURL, pcm: fullPCM, finalized: false)

        // Seed a valid Parakeet precompute checkpoint + clips.pcm sidecar.
        let clipsURL = try #require(checkpoints.clipsURL(for: note.id))
        let expectedClipSamples = 16_000
        let clipBytes = Data(repeating: 0x3F, count: expectedClipSamples * 4)
        try FileManager.default.createDirectory(at: clipsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try clipBytes.write(to: clipsURL)

        let reader = try LiveCAFReader(url: cafURL)
        var hasher = LiveCAFReader.IncrementalPrefixHasher()
        let committedFrames: UInt64 = 30 * 48_000
        let prefixSha = try hasher.advance(to: committedFrames, using: reader)
        reader.close()

        let seeded = CheckpointState(
            source: cafURL.lastPathComponent,
            signature: CheckpointState.signature(of: cafURL),
            model: SpeechRecognizer.parakeet.checkpointModel(language: ""),
            segments: [TranscriptSegment(text: "hello", start: 0.2, end: 0.5, words: [TimedWord(text: "hello", start: 0.2, end: 0.5)])],
            doneMs: 28_000,
            totalMs: 0,
            elapsedMs: 100,
            inferenceMs: 50,
            resumedFromMs: 0,
            wordsComplete: false,
            recognition: RecognitionCheckpoint(start: 416_000, end: 448_000, position: 448_000),
            speakers: SpeakerCheckpoint(prefix: "spk", failed: false, diarizer: DiarizerState(cache: [0.5], elapsedMs: 10, turns: []), clipSamples: expectedClipSamples, voiceClips: [:]),
            origin: .precompute,
            recognitionSampleCount: 448_000,
            committedPrefix: CommittedPrefix(
                kind: .cafPcm16LeFrames,
                sourceSampleRateHz: 48_000,
                committedUnitCount: committedFrames,
                prefixSha256: prefixSha
            )
        )
        try checkpoints.save(seeded, for: note.id)

        // Trigger thermal .serious on the 4th thermalState() read (inside verifyHasher.advance during restoration).
        let thermalChecks = Mutex(0)
        let speakerEnginesCalled = Mutex(false)
        let runtime = SpeechRuntime(
            makeDecoder: { _ in StubSpeechDecoder() },
            makeDetector: { _ in StubSpeechDetector() }
        )

        let pre = CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: {
                .parakeet(.init(
                    models: parakeetModels,
                    runtime: runtime,
                    speakerEngines: {
                        speakerEnginesCalled.withLock { $0 = true }
                        return StubSpeakerEngines()
                    },
                    identifySpeakers: { true },
                    printsReady: { true }
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: {
                    let count = thermalChecks.withLock { $0 += 1; return $0 }
                    // Calls 1..3: runOnce entry, runPass entry, LiveCAFReader open loop; call 4+: verifyHasher.advance.
                    return count >= 4 ? .serious : .nominal
                },
                availableMemory: { 4 << 30 },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 6 << 30 }
            ),
            safetyMarginFrames: 4_800
        )

        await pre.runOnce(noteID: note.id, captureURL: cafURL)

        // Prefix verification cancellation must return immediately before opening ClipFile or touching clips.pcm.
        #expect(!speakerEnginesCalled.withLock { $0 }, "Cancelled verification must exit before opening ClipFile")
        let preservedClips = try Data(contentsOf: clipsURL)
        #expect(preservedClips == clipBytes, "clips.pcm must remain untouched when prefix verification is cancelled")
        let preservedCheckpoint = try #require(try checkpoints.load(note.id))
        #expect(preservedCheckpoint.speakers?.clipSamples == expectedClipSamples)
    }
}
