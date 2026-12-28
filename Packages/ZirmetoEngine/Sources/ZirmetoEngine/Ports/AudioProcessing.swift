import Foundation

public struct AudioSummary: Hashable, Sendable {
    public var duration: TimeInterval
    /// Levels sampled across the whole file, 0...1.
    public var waveform: [Float]
    public init(duration: TimeInterval, waveform: [Float]) { self.duration = duration; self.waveform = waveform }

    /// Framing/rounding tolerance for `referenceDuration`: `min(0.5 s, max(0.05 s, 1%))`.
    public static func durationTolerance(for referenceDuration: TimeInterval) -> TimeInterval {
        min(0.5, max(0.05, referenceDuration * 0.01))
    }

    /// Returns true when `inspected` is finite and positive, and—if `persisted` is finite and positive—
    /// not shorter than `persisted` by more than `durationTolerance(for: persisted)`.
    /// Used before deleting leftover audio files or overwriting `audio.m4a` so a truncated readable
    /// capture never deletes a surviving full-length recording or overwrites `note.duration`.
    public static func isDurationConsistent(_ inspected: TimeInterval, withPersisted persisted: TimeInterval) -> Bool {
        guard inspected.isFinite, inspected > 0 else { return false }
        guard persisted.isFinite, persisted > 0 else { return true }
        return inspected + durationTolerance(for: persisted) >= persisted
    }
}

/// File-level audio work: reading a summary, compressing a capture, decoding Opus for playback and encoding it for a
/// Zirmeto document.
public protocol AudioProcessing: Sendable {
    func inspect(_ url: URL) async throws -> AudioSummary
    func compress(_ source: URL, to destination: URL) async throws
    func decodeOpus(_ source: URL, to destination: URL) async throws
    /// Encodes any audio file as 48 kHz mono Ogg Opus, mixing every channel down.
    func encodeOpus(_ source: URL, to destination: URL) async throws
}
