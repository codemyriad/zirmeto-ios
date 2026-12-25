import Testing
import ZirmetoNotebook

/// Android's ProcessingSpeedTest.
@Suite struct ProcessingSpeedTests {
    // ports: ProcessingSpeedTest#realtimeSpeedIsAudioOverElapsedTime
    @Test func realtimeSpeedIsAudioOverElapsedTime() {
        #expect(ProcessingSpeed.realtime(audioMs: 60_000, elapsedMs: 30_000) == 2.0)
        #expect(ProcessingSpeed.realtime(audioMs: 30_000, elapsedMs: 60_000) == 0.5)
        #expect(ProcessingSpeed.realtime(audioMs: 60_000, elapsedMs: 0) == nil)
        #expect(ProcessingSpeed.realtime(audioMs: 0, elapsedMs: 30_000) == nil)
    }

    @Test func emaUpdateAndRateConversionEnforceBounds() {
        #expect(ProcessingSpeed.update(previous: nil, measured: 4.0) == 4.0)
        #expect(ProcessingSpeed.update(previous: 4.0, measured: 8.0) == 5.0)
        #expect(ProcessingSpeed.update(previous: 4.0, measured: 0) == 4.0)
        #expect(ProcessingSpeed.update(previous: 4.0, measured: .nan) == 4.0)
        #expect(ProcessingSpeed.update(previous: 4.0, measured: 500.0) == 4.0)
        #expect(ProcessingSpeed.rate(fromRealtime: 2.0) == 0.5)
        #expect(ProcessingSpeed.rate(fromRealtime: nil) == nil)
        #expect(ProcessingSpeed.rate(fromRealtime: 0) == nil)
        #expect(ProcessingSpeed.rate(fromRealtime: -1) == nil)
        #expect(SettingsKeys.speed(for: "parakeet") == "processing.speed.parakeet")
    }
}
