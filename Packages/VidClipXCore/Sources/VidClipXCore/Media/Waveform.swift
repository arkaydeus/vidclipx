@preconcurrency import AVFoundation
import Foundation

/// Audio peaks for the timeline waveform: the loudest sample (0…255, linear) in each bucket
/// of `samplesPerPeak` samples at `sampleRate`, across all channels.
public struct WaveformPeaks: Sendable, Hashable {
    public static let defaultPeaksPerSecond = 200

    public var sampleRate: Int
    public var samplesPerPeak: Int
    public var peaks: [UInt8]

    public init(sampleRate: Int, samplesPerPeak: Int, peaks: [UInt8]) {
        self.sampleRate = max(1, sampleRate)
        self.samplesPerPeak = max(1, samplesPerPeak)
        self.peaks = peaks
    }

    /// Seconds covered by one peak.
    public var secondsPerPeak: Double { Double(samplesPerPeak) / Double(sampleRate) }
    public var duration: Double { Double(peaks.count) * secondsPerPeak }

    /// The loudest peak between two times (seconds; drawing only), 0…1.
    public func maxPeak(from start: Double, to end: Double) -> Float {
        guard !peaks.isEmpty, end > start else { return 0 }
        let first = max(0, Int((start / secondsPerPeak).rounded(.down)))
        let last = min(peaks.count, Int((end / secondsPerPeak).rounded(.up)))
        guard first < last else { return 0 }
        var loudest: UInt8 = 0
        for index in first..<last where peaks[index] > loudest { loudest = peaks[index] }
        return Float(loudest) / 255
    }

    // MARK: File format

    private static let magic: [UInt8] = Array("VCXPEAK2".utf8)

    /// `VCXPEAK2`, then sample rate, samples per peak and peak count as little-endian UInt32,
    /// then one byte per peak.
    public func encoded() -> Data {
        var data = Data(Self.magic)
        for value in [sampleRate, samplesPerPeak, peaks.count] {
            withUnsafeBytes(of: UInt32(clamping: value).littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: peaks)
        return data
    }

    public static func decode(_ data: Data) -> WaveformPeaks? {
        let bytes = [UInt8](data)
        let header = magic.count + 12
        guard bytes.count >= header, Array(bytes[0..<magic.count]) == magic else { return nil }
        func field(_ index: Int) -> Int {
            let offset = magic.count + index * 4
            return Int(UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24)
        }
        let (sampleRate, samplesPerPeak, count) = (field(0), field(1), field(2))
        guard sampleRate > 0, samplesPerPeak > 0, bytes.count == header + count else { return nil }
        return WaveformPeaks(sampleRate: sampleRate, samplesPerPeak: samplesPerPeak, peaks: Array(bytes[header...]))
    }
}

/// Folds interleaved float samples into peaks.
public struct PeakAccumulator: Sendable {
    // At 200 peaks/s this still supports more than 11 hours of audio.
    private static let maximumBuckets = 8_388_608

    public let samplesPerPeak: Int
    public let channels: Int
    public private(set) var exceededCapacity = false
    public private(set) var peaks: [UInt8] = []
    private var nextFrame = 0

    public init(samplesPerPeak: Int, channels: Int) {
        self.samplesPerPeak = max(1, samplesPerPeak)
        self.channels = max(1, channels)
    }

    /// Adds interleaved samples at their presentation position, leaving any gap silent.
    public mutating func add(_ samples: UnsafeBufferPointer<Float>, startingAt start: Int? = nil) {
        let start = start ?? nextFrame
        let frameCount = samples.count / channels
        let (end, overflow) = start.addingReportingOverflow(frameCount)
        guard !exceededCapacity, frameCount > 0 else { return }
        let bucketCount = end > 0 ? (end - 1) / samplesPerPeak + 1 : 0
        if overflow || bucketCount > Self.maximumBuckets {
            exceededCapacity = true
            return
        }
        guard end > 0 else { return }
        let first = max(0, start)
        if peaks.count < bucketCount {
            peaks.append(contentsOf: repeatElement(0, count: bucketCount - peaks.count))
        }

        var frame = first
        while frame < end {
            let bucket = frame / samplesPerPeak
            let count = min(end - frame, samplesPerPeak - frame % samplesPerPeak)
            let sampleStart = (frame - start) * channels
            var magnitude: Float = 0
            for index in sampleStart..<(sampleStart + count * channels) {
                let value = abs(samples[index])
                if value.isFinite { magnitude = max(magnitude, value) }
            }
            let peak = UInt8((min(1, magnitude) * 255).rounded())
            peaks[bucket] = max(peaks[bucket], peak)
            frame += count
        }
        nextFrame = end
    }

    public mutating func add(_ samples: [Float], startingAt start: Int? = nil) {
        samples.withUnsafeBufferPointer { add($0, startingAt: start) }
    }

    public func finish() -> [UInt8] { peaks }

}

/// Reads a file's first audio track with `AVAssetReader` and computes its peaks,
/// caching them on disk (spec §4.4).
public enum WaveformExtractor {
    /// The cached peaks at `cacheURL`, or freshly extracted ones written there.
    /// `nil` when the file has no audio track or its timestamps exceed the waveform budget.
    public static func peaks(
        for media: URL, cachedAt cacheURL: URL, peaksPerSecond: Int = WaveformPeaks.defaultPeaksPerSecond
    ) async throws -> WaveformPeaks? {
        try Task.checkCancellation()
        if let data = try? Data(contentsOf: cacheURL), let cached = WaveformPeaks.decode(data) {
            return cached
        }
        guard let peaks = try await extract(from: media, peaksPerSecond: peaksPerSecond) else { return nil }
        let data = peaks.encoded()
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Task.checkCancellation()
        try data.write(to: cacheURL, options: .atomic)
        return peaks
    }

    /// Decodes every audio sample of `media`. Cancellation is checked between buffers.
    public static func extract(from media: URL, peaksPerSecond: Int = WaveformPeaks.defaultPeaksPerSecond) async throws -> WaveformPeaks? {
        try await extract(from: AVURLAsset(url: media), peaksPerSecond: peaksPerSecond)
    }

    static func extract(from asset: AVAsset, peaksPerSecond: Int = WaveformPeaks.defaultPeaksPerSecond) async throws -> WaveformPeaks? {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let formats = try await track.load(.formatDescriptions)
        let description = formats.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let sampleRate = Int(description?.mSampleRate ?? 48_000)
        let channels = max(1, Int(description?.mChannelsPerFrame ?? 2))
        return try await MediaSampleReader.run { checkCancellation in
            try read(
                asset: asset, track: track, sampleRate: sampleRate, channels: channels,
                peaksPerSecond: peaksPerSecond, checkCancellation: checkCancellation
            )
        }
    }

    private static func read(
        asset: AVAsset, track: AVAssetTrack, sampleRate: Int, channels: Int,
        peaksPerSecond: Int, checkCancellation: () throws -> Void
    ) throws -> WaveformPeaks? {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CocoaError(.fileReadCorruptFile) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let samplesPerPeak = max(1, sampleRate / max(1, peaksPerSecond))
        var accumulator = PeakAccumulator(samplesPerPeak: samplesPerPeak, channels: channels)
        var scratch: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            try checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            let count = length / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            if scratch.count < count { scratch = [Float](repeating: 0, count: count) }
            let status = scratch.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: bytes.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            let pts = CMSampleBufferGetOutputPresentationTimeStamp(buffer)
            guard pts.isNumeric, let scale = Int32(exactly: sampleRate),
                  let start = Int(exactly: pts.convertScale(scale, method: .roundHalfAwayFromZero).value)
            else { continue }
            scratch.withUnsafeBufferPointer {
                accumulator.add(UnsafeBufferPointer(rebasing: $0[0..<count]), startingAt: start)
            }
            if accumulator.exceededCapacity { return nil }
        }
        try checkCancellation()
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        return WaveformPeaks(sampleRate: sampleRate, samplesPerPeak: samplesPerPeak, peaks: accumulator.finish())
    }
}
