import AVFoundation
import ZirmetoCore
import ZirmetoNotebook

/// Reads an audio file from a start offset and converts it block by block. Only one consumer calls `nextBuffer()`, one
/// call at a time, so the AVFoundation objects inside are never used concurrently; `failure` and `reachedEnd` are read
/// once the consumer is done. Apple Speech reads it as analyzer input (`next()`), Parakeet as 16 kHz mono floats.
final class FileReader: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case read(String)
        /// The file ended before its length said.
        case short
        case convert
    }

    let startTime: TimeInterval
    let duration: TimeInterval
    private(set) var failure: Failure?
    /// Every frame from the start offset was read and converted.
    private(set) var reachedEnd = false
    /// The first frame read, at the file's rate.
    let startFrame: AVAudioFramePosition
    /// The output-rate sample index corresponding to `startFrame`.
    let startOutputSample: Int64
    /// The file's own sample rate.
    var sourceRate: Double { file.processingFormat.sampleRate }
    /// Frames in the file at its own rate.
    var length: AVAudioFramePosition { file.length }
    private let file: AVAudioFile
    private let output: AVAudioFormat
    private let converter: AVAudioConverter?
    private let blockFrames: AVAudioFrameCount
    private var first = true

    /// `downmix` averages the channels of a file with more channels than `format` (Parakeet hears one); otherwise
    /// the converter's own channel map applies.
    init(url: URL, from offset: TimeInterval, to format: AVAudioFormat, downmix: Bool = false,
         checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws {
        try NativeFLAC.validateIfPresent(url, checkCancellation: checkCancellation)
        file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        duration = Double(file.length) / rate
        startFrame = min(AppleSpeechWindows.frame(atMs: CheckpointState.ms(max(0, offset)), sampleRate: rate), file.length)
        file.framePosition = startFrame
        startTime = Double(startFrame) / rate
        startOutputSample = rate == format.sampleRate
            ? Int64(startFrame)
            : Int64((Double(startFrame) * format.sampleRate / rate).rounded(.down))
        output = format
        converter = file.processingFormat == format ? nil : AVAudioConverter(from: file.processingFormat, to: format)
        converter?.downmix = downmix
        blockFrames = AVAudioFrameCount(AppleSpeechWindows.samples(AppleSpeechWindows.blockMs, sampleRate: Int(rate)))
    }

    /// Opens `url` at an output-rate sample index, optionally backing up by `warmupSamples` when resampling
    /// (`sourceRate != format.sampleRate`) so the converter's filter is warm before `fromOutputSample`.
    init(url: URL, fromOutputSample: Int64, warmupSamples: Int64 = 0, to format: AVAudioFormat, downmix: Bool = false,
         checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws {
        try NativeFLAC.validateIfPresent(url, checkCancellation: checkCancellation)
        file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let outRate = format.sampleRate
        duration = Double(file.length) / rate
        blockFrames = AVAudioFrameCount(AppleSpeechWindows.samples(AppleSpeechWindows.blockMs, sampleRate: Int(rate)))
        let needsResample = rate != outRate
        let targetOutput = max(0, fromOutputSample - (needsResample ? max(0, warmupSamples) : 0))
        let targetFrame: AVAudioFramePosition
        if !needsResample {
            targetFrame = AVAudioFramePosition(targetOutput)
        } else {
            targetFrame = AVAudioFramePosition((Double(targetOutput) * rate / outRate).rounded(.down))
        }
        // Align to blockFrames so every subsequent read lands on the exact same block boundaries as a 0:00 read.
        let strideFrames = max(1, AVAudioFramePosition(blockFrames))
        let alignedFrame = (targetFrame / strideFrames) * strideFrames
        startFrame = min(alignedFrame, file.length)
        file.framePosition = startFrame
        startTime = Double(startFrame) / rate
        startOutputSample = !needsResample
            ? Int64(startFrame)
            : Int64((Double(startFrame) * outRate / rate).rounded(.down))
        output = format
        converter = file.processingFormat == format ? nil : AVAudioConverter(from: file.processingFormat, to: format)
        converter?.downmix = downmix
    }

    /// The next block in the output format and whether it is the first; nil at the end of the file or after a failure.
    func nextBuffer() -> (AVAudioPCMBuffer, first: Bool)? {
        while failure == nil, !reachedEnd {
            guard let buffer = read() else { continue }
            guard buffer.frameLength > 0 else { continue }
            defer { first = false }
            return (buffer, first)
        }
        return nil
    }

    /// One block in the output format, the converter's tail at the end of the file, or nil once it failed or ended.
    private func read() -> AVAudioPCMBuffer? {
        guard file.framePosition < file.length else {
            reachedEnd = true
            return converter.flatMap { drain($0) }
        }
        guard let block = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: blockFrames) else {
            failure = .convert
            return nil
        }
        do { try file.read(into: block, frameCount: blockFrames) } catch {
            failure = .read(String(describing: error))
            return nil
        }
        guard block.frameLength > 0 else { failure = .short; return nil }
        guard let converter else { return block }
        let ratio = output.sampleRate / block.format.sampleRate
        let capacity = AVAudioFrameCount((Double(block.frameLength) * ratio).rounded(.up)) + 32
        return convert(converter, block, capacity: capacity)
    }

    /// The frames the converter still holds once the input ended.
    private func drain(_ converter: AVAudioConverter) -> AVAudioPCMBuffer? {
        convert(converter, nil, capacity: AVAudioFrameCount(output.sampleRate))
    }

    /// Converts `block`, or flushes the converter when it is nil.
    private func convert(_ converter: AVAudioConverter, _ block: AVAudioPCMBuffer?,
                         capacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else {
            failure = .convert
            return nil
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, inputStatus in
            guard let block else { inputStatus.pointee = .endOfStream; return nil }
            if consumed { inputStatus.pointee = .noDataNow; return nil }
            consumed = true
            inputStatus.pointee = .haveData
            return block
        }
        guard status != .error, error == nil else { failure = .convert; return nil }
        return converted
    }
}
