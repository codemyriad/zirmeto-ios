import Foundation

public enum ProcessingSpeed {
    /// Plausible whole-job realtime speed range (0.05x to 200x realtime), rejecting corrupt or extreme readings.
    public static let minRealtime: Double = 0.05
    public static let maxRealtime: Double = 200.0

    /// Larger is faster: 60 s of audio processed in 30 s is 2x realtime.
    public static func realtime(audioMs: Int64, elapsedMs: Int64) -> Double? {
        audioMs > 0 && elapsedMs > 0 ? Double(audioMs) / Double(elapsedMs) : nil
    }

    /// Folds a measured realtime speed into the persisted EMA (`old * 0.75 + new * 0.25`, matching `finalizationMs`).
    /// Invalid or out-of-range measurements leave `previous` unchanged.
    public static func update(previous: Double?, measured: Double) -> Double? {
        guard measured.isFinite, (minRealtime...maxRealtime).contains(measured) else { return previous }
        if let previous, previous.isFinite, (minRealtime...maxRealtime).contains(previous) {
            return previous * 0.75 + measured * 0.25
        }
        return measured
    }

    /// Converts a realtime speed multiplier (`audioMs / elapsedMs`) into wall-time-per-audio-time (`1 / speed`),
    /// returning nil for invalid or out-of-range values.
    public static func rate(fromRealtime speed: Double?) -> Double? {
        guard let speed, speed.isFinite, (minRealtime...maxRealtime).contains(speed) else { return nil }
        return 1.0 / speed
    }
}
