@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import VidClipXCore

/// The Edited preview composition and gain tap on a synthetic H.264 source (24 fps, 2 s,
/// 440 Hz sine), rendered offline through `AVAssetReaderAudioMixOutput`.
@MainActor
@Suite(.enabled(if: ManagedMediaTools.available, "Managed ffmpeg/ffprobe are not installed"))
struct EditedPreviewTests {
    private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }

    private func fixture() async throws -> (asset: AVURLAsset, bounds: EditBounds) {
        let url = try await SyntheticMedia.shared.url(for: SyntheticMedia.h264MP4)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let timing = try await PreviewTiming.read(from: url, hasVideo: true)
        let grid = FrameGrid(rate: FrameRate(numerator: 24, denominator: 1)!, presentationTimes: timing.videoFrameTimes, videoEnd: timing.videoEnd)
        return (asset, EditBounds(grid: grid, duration: timing.duration))
    }

    @Test func compositionHoldsOnlyTheKeptRangesInOrder() async throws {
        let (asset, bounds) = try await fixture()
        var edit = EditModel()
        edit.addRange(frames: 36, through: 41, in: bounds)
        edit.addRange(frames: 6, through: 17, in: bounds)
        let timeline = EditedTimeline(edit: edit, bounds: bounds)
        let preview = try await EditedPreviewBuilder(asset: asset).makePreview(for: timeline)
        let composition = preview.composition
        #expect(composition.duration == timeline.duration.cmTime)
        #expect(timeline.duration == t(3, 4))
        let video = try #require(composition.tracks(withMediaType: .video).first)
        let segments = video.segments.filter { !$0.isEmpty }
        #expect(segments.map { RationalTime($0.timeMapping.source.start) } == [t(1, 4), t(3, 2)])
        #expect(segments.map { RationalTime($0.timeMapping.target.start) } == [.zero, t(1, 2)])
        #expect(preview.audioTrackID != nil)

        // Each composition frame shows the mapped source frame.
        let generator = AVAssetImageGenerator(asset: composition)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let sourceGenerator = AVAssetImageGenerator(asset: asset)
        sourceGenerator.requestedTimeToleranceBefore = .zero
        sourceGenerator.requestedTimeToleranceAfter = .zero
        for compositionFrame: Int64 in [0, 11, 12, 17] {
            let sourceFrame = timeline.sourceFrame(forCompositionFrame: compositionFrame)
            let edited = try await generator.image(at: timeline.grid.seekTime(forFrame: compositionFrame).cmTime).image
            let original = try await sourceGenerator.image(at: bounds.grid.seekTime(forFrame: sourceFrame).cmTime).image
            #expect(Self.fingerprint(edited) == Self.fingerprint(original), "composition frame \(compositionFrame)")
        }
    }

    @Test func tapAppliesBoostsAboveUnityAndFadesAtJoins() async throws {
        let (asset, bounds) = try await fixture()
        var edit = EditModel()
        let firstResult = edit.addRange(frames: 0, through: 11, in: bounds)
        let first = try #require(firstResult)
        let secondResult = edit.addRange(frames: 24, through: 35, in: bounds)
        let second = try #require(secondResult)
        edit.setMasterGain(Decibels(6))
        edit.setGain(Decibels(6), ofRange: first)
        edit.setGain(Decibels(-6), ofRange: second)
        edit.setFade(.start, ofRange: second, to: t(1, 10))
        let timeline = EditedTimeline(edit: edit, bounds: bounds)
        let preview = try await EditedPreviewBuilder(asset: asset).makePreview(for: timeline)
        let tap = AudioGainTap(envelope: timeline.envelope(for: edit))

        let edited = try await Self.render(preview.composition, mix: tap.audioMix(trackID: try #require(preview.audioTrackID)))
        let original = try await Self.render(preview.composition, mix: nil)
        let rate = 48000.0
        func peak(_ samples: [Float], from start: Double, to end: Double) -> Float {
            let range = Int(start * rate)..<min(samples.count, Int(end * rate))
            return samples[range].map(abs).max() ?? 0
        }
        let reference = peak(original, from: 0.1, to: 0.2)
        try #require(reference > 0.05)
        // +12 dB in the first range (master +6, range +6): about ×3.98.
        let boosted = peak(edited, from: 0.1, to: 0.2) / reference
        #expect(abs(boosted - 3.98) < 0.1, "boost ratio \(boosted)")
        // 0 dB in the second (master +6, range −6), after its 100 ms fade-in.
        let unity = peak(edited, from: 0.65, to: 0.7) / reference
        #expect(abs(unity - 1) < 0.05, "unity ratio \(unity)")
        // The join at 0.5 s fades out (20 ms default) and in (100 ms override).
        #expect(peak(edited, from: 0.499, to: 0.501) < reference * 0.25)
        let midFadeIn = peak(edited, from: 0.545, to: 0.555) / reference
        #expect(abs(midFadeIn - 0.5) < 0.1, "mid fade-in \(midFadeIn)")
        // The final 20 ms fade-out ends near silence.
        #expect(peak(edited, from: 0.995, to: 1.0) < reference * 0.3)

        // Changing the envelope while the item exists takes effect for later buffers.
        tap.update(.passThrough)
        #expect(tap.currentEnvelope.isPassThrough)
        #expect(tap.meter.reading().left > 0)
    }

    @Test func firstKeptFrameExcludesAudioLeadIn() async throws {
        let directory = try TemporaryDirectory()
        let tools = try #require(ManagedMediaTools.paths)
        let file = directory.url.appending(path: "audio-leads.mov")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-itsoffset", "1",
            "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=1",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le", file.path,
        ]), timeout: .seconds(20))
        let media = try await MediaIngestor(
            ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe, cache: MediaCache(root: directory.url.appending(path: "cache"))
        ).ingest(file)
        let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
        let firstPresentation = try #require(media.frameGrid.presentationTimes?.first)
        try #require(firstPresentation == RationalTime(value: 1, timescale: 1))
        #expect(bounds.nearestBoundary(to: .zero) == firstPresentation)
        var edit = EditModel()
        edit.addRange(frames: 0, through: bounds.lastFrame, in: bounds)
        #expect(edit.ranges.first?.start == firstPresentation)
        let timeline = EditedTimeline(edit: edit, bounds: bounds)
        #expect(timeline.grid.time(ofFrame: 0) == .zero)
        let preview = try await EditedPreviewBuilder(asset: AVURLAsset(url: file)).makePreview(for: timeline)
        #expect(try await preview.composition.load(.duration) == CMTime(value: 1, timescale: 1))
    }

    /// Decoded mono samples at 48 kHz.
    static func render(_ asset: AVAsset, mix: AVAudioMix?) async throws -> [Float] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 1,
        ])
        output.audioMix = mix
        reader.add(output)
        #expect(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = buffer.dataBuffer else { continue }
            let length = block.dataLength
            var data = [Float](repeating: 0, count: length / 4)
            _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            samples += data
        }
        #expect(reader.status == .completed)
        return samples
    }

    /// A coarse picture fingerprint: mean luma of an 8×8 grid.
    static func fingerprint(_ image: CGImage) -> [Int] {
        let size = 8
        var pixels = [UInt8](repeating: 0, count: size * size)
        let context = CGContext(
            data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return pixels.map { Int($0) / 8 }
    }
}
