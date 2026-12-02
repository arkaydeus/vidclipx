@preconcurrency import AVFoundation
import Foundation

/// Presentation coordinates in the asset AVPlayer will use, including its track edits.
public struct PreviewTiming: Sendable, Hashable, Codable {
    public let duration: RationalTime?
    public let videoFrameTimes: [RationalTime]
    public let videoEnd: RationalTime?
    public let videoAspectRatio: Double?

    static func read(from url: URL, hasVideo: Bool) async throws -> PreviewTiming {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = RationalTime(try await asset.load(.duration))
        guard hasVideo else {
            return PreviewTiming(duration: duration, videoFrameTimes: [], videoEnd: nil, videoAspectRatio: nil)
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let range = try await track.load(.timeRange)
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let display = CGRect(origin: .zero, size: size).applying(transform)
        let aspectRatio = display.height > 0 && display.width > 0 ? Double(display.width / display.height) : nil

        let times = try await MediaSampleReader.run { checkCancellation in
            try presentationTimes(in: asset, track: track, range: range, checkCancellation: checkCancellation)
        }
        return PreviewTiming(
            duration: duration, videoFrameTimes: times, videoEnd: RationalTime(range.end), videoAspectRatio: aspectRatio
        )
    }

    private static func presentationTimes(
        in asset: AVURLAsset, track: AVAssetTrack, range: CMTimeRange, checkCancellation: () throws -> Void
    ) throws -> [RationalTime] {
        // A compressed output reads the sample table without decoding the video.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CocoaError(.fileReadCorruptFile) }
        reader.add(output)
        try checkCancellation()
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var times: [RationalTime] = []
        while let buffer = output.copyNextSampleBuffer() {
            try checkCancellation()
            let outputPTS = CMSampleBufferGetOutputPresentationTimeStamp(buffer)
            let offset = CMTimeSubtract(outputPTS, buffer.presentationTimeStamp)
            for sample in 0..<buffer.numSamples {
                var timing = CMSampleTimingInfo()
                guard CMSampleBufferGetSampleTimingInfo(buffer, at: sample, timingInfoOut: &timing) == noErr else { continue }
                let presentation = CMTimeAdd(timing.presentationTimeStamp, offset)
                guard CMTimeRangeContainsTime(range, time: presentation),
                      let time = RationalTime(presentation) else { continue }
                times.append(time)
            }
        }
        try checkCancellation()
        guard reader.status == .completed, !times.isEmpty else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        // B-frames arrive in decode order.
        times.sort()
        // Equal PTS share a presentation instant and cannot be addressed independently.
        var uniqueCount = 1
        for index in times.indices.dropFirst() where times[index] != times[uniqueCount - 1] {
            times[uniqueCount] = times[index]
            uniqueCount += 1
        }
        times.removeLast(times.count - uniqueCount)
        return times
    }
}
