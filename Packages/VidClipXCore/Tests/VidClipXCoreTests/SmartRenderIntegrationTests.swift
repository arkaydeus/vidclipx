@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import VidClipXCore

/// The passthrough (smart render) corpus (spec §6, §9): synthetic CFR sources with known GOPs
/// whose frames carry their own index as a 10-bit pattern, so every output frame names the
/// source frame it shows, even after a lossy re-encode.
actor SmartRenderCorpus {
    struct Source: Sendable, CustomStringConvertible {
        var name: String
        var rate: String
        var gop: Int
        var frames: Int
        var codec: String
        var pixelFormat: String
        /// Video and audio encoder arguments.
        var arguments: [String]

        var description: String { name }
        var isHEVC: Bool { codec == "hevc" }
        var tenBit: Bool { pixelFormat.contains("10") }
    }

    static let shared = SmartRenderCorpus()

    static let h264Baseline = Source(
        name: "h264-baseline.mp4", rate: "24", gop: 12, frames: 96, codec: "h264", pixelFormat: "yuv420p",
        arguments: ["-c:v", "libx264", "-profile:v", "baseline", "-g", "12", "-keyint_min", "12", "-sc_threshold", "0", "-c:a", "aac"]
    )
    static let h264Main = Source(
        name: "h264-main.mp4", rate: "25", gop: 10, frames: 100, codec: "h264", pixelFormat: "yuv420p",
        arguments: ["-c:v", "libx264", "-profile:v", "main", "-g", "10", "-keyint_min", "10", "-sc_threshold", "0", "-bf", "2", "-c:a", "aac"]
    )
    static let h264High = Source(
        name: "h264-high.mp4", rate: "30000/1001", gop: 15, frames: 120, codec: "h264", pixelFormat: "yuv420p",
        arguments: [
            "-c:v", "libx264", "-profile:v", "high", "-g", "15", "-keyint_min", "15", "-sc_threshold", "0", "-bf", "3",
            "-b_strategy", "0", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-c:a", "aac",
        ]
    )
    /// Opus can't be copied into MP4 for Apple players, so passthrough encodes it to AAC.
    static let h264HighMKVOpus = Source(
        name: "h264-high-opus.mkv", rate: "24", gop: 12, frames: 96, codec: "h264", pixelFormat: "yuv420p",
        arguments: ["-c:v", "libx264", "-profile:v", "high", "-g", "12", "-keyint_min", "12", "-sc_threshold", "0", "-bf", "2", "-c:a", "libopus"]
    )
    static let hevcMain = Source(
        name: "hevc-main.mp4", rate: "24", gop: 12, frames: 96, codec: "hevc", pixelFormat: "yuv420p",
        arguments: [
            "-c:v", "libx265", "-profile:v", "main",
            "-x265-params", "keyint=12:min-keyint=12:scenecut=0:open-gop=0:bframes=3:log-level=error", "-tag:v", "hvc1", "-c:a", "aac",
        ]
    )
    static let hevcMain10 = Source(
        name: "hevc-main10.mp4", rate: "24", gop: 12, frames: 96, codec: "hevc", pixelFormat: "yuv420p10le",
        arguments: [
            "-c:v", "libx265", "-profile:v", "main10",
            "-x265-params", "keyint=12:min-keyint=12:scenecut=0:open-gop=0:bframes=3:log-level=error", "-tag:v", "hvc1", "-c:a", "aac",
        ]
    )
    /// x265's default open GOPs: copied video loses the leading pictures of the next keyframe.
    static let hevcOpenGOP = Source(
        name: "hevc-open-gop.mp4", rate: "24", gop: 12, frames: 96, codec: "hevc", pixelFormat: "yuv420p",
        arguments: [
            "-c:v", "libx265", "-profile:v", "main",
            "-x265-params", "keyint=12:min-keyint=12:scenecut=0:open-gop=1:bframes=3:log-level=error", "-tag:v", "hvc1", "-c:a", "aac",
        ]
    )

    static let width = 320
    static let height = 240
    /// Ten blocks of 32×32 along the top encode the frame index in binary.
    static let pattern = "geq=lum='if(lt(Y\\,32)\\,255*mod(floor(N/pow(2\\,floor(X/32)))\\,2)\\,lum(X\\,Y))':cb='cb(X,Y)':cr='cr(X,Y)'"

    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "vidclipx-smart-render-corpus", directoryHint: .isDirectory)
    private var made: [String: URL] = [:]

    func url(for source: Source) async throws -> URL {
        if let url = made[source.name] { return url }
        guard let tools = ManagedMediaTools.paths else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let recipe = Checksum.sha256(of: Data("\(tools.ffmpeg.path)|\(source)|\(source.arguments)|\(source.pixelFormat)|\(Self.pattern)".utf8)).prefix(12)
        let url = directory.appending(path: "\(recipe)-\(source.name)")
        if !FileManager.default.fileExists(atPath: url.path) {
            let partial = directory.appending(path: ".\(UUID().uuidString)-\(source.name)")
            let arguments = [
                "-nostdin", "-v", "error", "-y",
                "-f", "lavfi", "-i", "testsrc2=size=\(Self.width)x\(Self.height):rate=\(source.rate),\(Self.pattern)",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                "-frames:v", "\(source.frames)", "-pix_fmt", source.pixelFormat,
            ] + source.arguments + ["-shortest", partial.path]
            do {
                _ = try await ProcessRunner.run(Command(tools.ffmpeg, arguments), timeout: .seconds(120))
                try FileManager.default.moveItem(at: partial, to: url)
            } catch {
                try? FileManager.default.removeItem(at: partial)
                if !FileManager.default.fileExists(atPath: url.path) { throw error }
            }
        }
        made[source.name] = url
        return url
    }
}

@Suite(.enabled(if: ManagedMediaTools.available, "Managed ffmpeg/ffprobe are not installed"))
struct SmartRenderIntegrationTests {
    let directory: TemporaryDirectory
    let tools = ManagedMediaTools.paths!
    let ingestor: MediaIngestor
    let engine: ExportEngine

    init() throws {
        directory = try TemporaryDirectory()
        ingestor = MediaIngestor(
            ffmpeg: ManagedMediaTools.paths!.ffmpeg, ffprobe: ManagedMediaTools.paths!.ffprobe,
            cache: MediaCache(root: directory.url.appending(path: "cache/media"))
        )
        engine = ExportEngine(ffmpeg: ManagedMediaTools.paths!.ffmpeg, ffprobe: ManagedMediaTools.paths!.ffprobe)
    }

    static let h264Corpus = [SmartRenderCorpus.h264Baseline, SmartRenderCorpus.h264Main, SmartRenderCorpus.h264High]
    static let hevcCorpus = [SmartRenderCorpus.hevcMain, SmartRenderCorpus.hevcMain10]

    // MARK: Helpers

    func open(_ source: SmartRenderCorpus.Source) async throws -> IngestedMedia {
        let original = try await SmartRenderCorpus.shared.url(for: source)
        let copy = directory.url.appending(path: source.name)
        try FileManager.default.copyItem(at: original, to: copy)
        return try await ingestor.ingest(copy)
    }

    /// Four ranges over a source with GOP `g` and `n` frames (all inclusive frame numbers):
    /// - `[5, 2g+5]`: head, one copied GOP, tail;
    /// - `[3g+2, 3g+4]`: no keyframe inside, so it is re-encoded whole;
    /// - `[4g, 5g+2]`: starts on a keyframe, so no head;
    /// - `[n-g-3, n-1]`: runs to the end of the file, so no tail.
    func ranges(for source: SmartRenderCorpus.Source) -> [ClosedRange<Int64>] {
        let g = Int64(source.gop)
        let n = Int64(source.frames)
        return [5...(2 * g + 5), (3 * g + 2)...(3 * g + 4), (4 * g)...(5 * g + 2), (n - g - 3)...(n - 1)]
    }

    /// The ranges with the editor's default settings: the standard 20 ms default fade, 0 dB gains
    /// and no per-range fade overrides. Passthrough ignores the default fade (spec §12).
    func edit(_ ranges: [ClosedRange<Int64>], on media: IngestedMedia, fade: RationalTime = EditModel.standardFade) -> EditModel {
        let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
        var edit = EditModel(defaultFade: fade)
        for range in ranges { edit.addRange(frames: range.lowerBound, through: range.upperBound, in: bounds) }
        return edit
    }

    func export(_ media: IngestedMedia, edit: EditModel, name: String, container: ExportContainer = .mp4) async throws -> URL {
        let destination = directory.url.appending(path: "Exports/\(name)")
        let output = try await engine.run(ExportEngine.Job(
            source: ExportSource(media: media), edit: edit, options: ExportOptions(container: container), destination: destination
        ))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path)
        #expect(!leftovers.contains { $0.hasSuffix(".vidclipx-partial") })
        return output
    }

    struct Probed: Decodable {
        struct Stream: Decodable {
            var codec_type: String
            var codec_name: String?
            var codec_tag_string: String?
            var profile: String?
            var pix_fmt: String?
            var color_space: String?
            var start_time: String?
            var duration: String?
            var nb_frames: String?
            var nb_read_frames: String?
        }

        var streams: [Stream]
        var format: [String: String]?
        var video: Stream? { streams.first { $0.codec_type == "video" } }
        var audio: Stream? { streams.first { $0.codec_type == "audio" } }
    }

    func probe(_ url: URL) async throws -> Probed {
        let result = try await ProcessRunner.run(Command(tools.ffprobe, [
            "-v", "error", "-count_frames", "-print_format", "json", "-show_streams", "-show_entries", "format=format_name,duration", url.path,
        ]))
        return try JSONDecoder().decode(Probed.self, from: Data(result.stdout.utf8))
    }

    /// The source frame index each decoded frame shows, read from its bit pattern.
    func frameIndexes(_ url: URL) async throws -> [Int] {
        let raw = directory.url.appending(path: "\(UUID().uuidString).gray")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-y", "-noautorotate", "-i", url.path, "-map", "0:v", "-fps_mode", "passthrough",
            "-pix_fmt", "gray", "-f", "rawvideo", raw.path,
        ]))
        return Self.indexes(in: try Data(contentsOf: raw), width: SmartRenderCorpus.width, stride: SmartRenderCorpus.width)
    }

    static func indexes(in data: Data, width: Int, stride: Int) -> [Int] {
        let frameSize = stride * SmartRenderCorpus.height
        return Swift.stride(from: 0, to: data.count - frameSize + 1, by: frameSize).map { offset in
            bitPattern { row, column in Int(data[offset + row * stride + column]) }
        }
    }

    static func bitPattern(_ luma: (Int, Int) -> Int) -> Int {
        var index = 0
        for bit in 0..<10 {
            var sum = 0
            for row in 8..<24 {
                for column in 8..<24 { sum += luma(row, bit * 32 + column) }
            }
            if sum / 256 > 128 { index |= 1 << bit }
        }
        return index
    }

    /// Each decoded frame's MD5, in presentation order.
    func frameHashes(_ url: URL, pixelFormat: String) async throws -> [String] {
        let result = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-noautorotate", "-i", url.path, "-map", "0:v", "-fps_mode", "passthrough",
            "-pix_fmt", pixelFormat, "-f", "framemd5", "-",
        ]))
        return result.stdoutLines.filter { !$0.hasPrefix("#") }.compactMap { line in
            line.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Each audio packet's MD5, copied without decoding.
    func audioPacketHashes(_ url: URL) async throws -> [String] {
        let result = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-i", url.path, "-map", "0:a:0", "-c", "copy", "-f", "framemd5", "-",
        ]))
        return result.stdoutLines.filter { !$0.hasPrefix("#") }.compactMap { line in
            line.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }

    /// Decodes the video with AVFoundation (Apple's decoder, as QuickTime and Safari use it)
    /// and returns each frame's index, or the frames read before AVAssetReader failed.
    func appleFrameIndexes(_ url: URL) async throws -> (indexes: [Int], failed: Bool) {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        reader.add(output)
        reader.startReading()
        var indexes: [Int] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            try #require(CVPixelBufferGetWidth(buffer) == SmartRenderCorpus.width)
            try #require(CVPixelBufferGetHeight(buffer) == SmartRenderCorpus.height)
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            // Video-range luma: 16…235; the threshold sits in the middle either way.
            indexes.append(Self.bitPattern { row, column in Int(base[row * stride + column]) })
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        return (indexes, reader.status == .failed)
    }

    func seconds(_ text: String?) -> Double { text.flatMap(Double.init) ?? .nan }

    /// Checks one passthrough output against its source (spec §9): the frames at every cut are the
    /// source's (frame hashes), copied frames are bit-exact, and ffprobe's duration, frame count,
    /// codec tag and A/V sync hold.
    func verify(
        _ output: URL, media: IngestedMedia, source: SmartRenderCorpus.Source, edit: EditModel,
        expectedFrames: [Int], segments: [SmartRenderSegment]
    ) async throws {
        let probed = try await probe(output)
        let video = try #require(probed.video)
        let frame = media.frameGrid.frameDuration.seconds
        #expect(video.codec_name == source.codec)
        #expect(video.codec_tag_string == (source.isHEVC ? "hvc1" : "avc1"))
        #expect(video.nb_frames == "\(expectedFrames.count)")
        #expect(video.nb_read_frames == "\(expectedFrames.count)")
        #expect(abs(seconds(video.duration) - edit.duration.seconds) <= frame + 1e-6, "duration \(video.duration ?? "-")")
        if source.tenBit { #expect(video.pix_fmt == "yuv420p10le") }
        // The re-encoded cuts carry the source's colour tags (the High source is tagged BT.709).
        if source.name == SmartRenderCorpus.h264High.name { #expect(video.color_space == "bt709") }

        // Every frame, including both sides of every cut, is the intended source frame.
        let indexes = try await frameIndexes(output)
        #expect(indexes == expectedFrames)

        // Copied frames are bit-exact: their decoded hashes equal the source frames' hashes.
        let format = source.tenBit ? "yuv420p10le" : "yuv420p"
        let sourceHashes = try await frameHashes(media.source, pixelFormat: format)
        let outputHashes = try await frameHashes(output, pixelFormat: format)
        try #require(outputHashes.count == expectedFrames.count)
        var position = 0
        for segment in segments {
            let count = try #require(segment.frameCount)
            if segment.kind == .copy {
                for offset in 0..<count {
                    let index = position + offset
                    #expect(outputHashes[index] == sourceHashes[expectedFrames[index]], "copied frame \(expectedFrames[index])")
                }
            }
            position += count
        }
        #expect(position == expectedFrames.count)

        // Audio in step: the same start within half an audio packet (10.7 ms), and the same length
        // within two packets (the sources' own audio ends up to 15 ms before their video).
        let audio = try #require(probed.audio)
        #expect(abs(seconds(audio.start_time) - seconds(video.start_time)) <= 0.0107)
        #expect(abs(seconds(audio.duration) - seconds(video.duration)) <= 0.0427)

        // Apple's decoder plays the joined stream frame for frame.
        if source.pixelFormat == "yuv420p" || source.isHEVC {
            let apple = try await appleFrameIndexes(output)
            #expect(!apple.failed)
            #expect(apple.indexes == expectedFrames)
        }
    }

    // MARK: H.264

    @Test(arguments: SmartRenderIntegrationTests.h264Corpus)
    func h264CutsCopyTheMiddleAndReencodeOnlyNearCuts(source: SmartRenderCorpus.Source) async throws {
        let media = try await open(source)
        let ranges = ranges(for: source)
        let edit = edit(ranges, on: media)
        let segments = try SmartRenderPlanner.segments(source: ExportSource(media: media), edit: edit)
        #expect(segments.map(\.kind) == [.encode, .copy, .encode, .encode, .copy, .encode, .encode, .copy])
        let g = source.gop
        #expect(segments.map { $0.frameCount ?? -1 } == [g - 5, g, 6, 3, g, 3, 3, g])

        let output = try await export(media, edit: edit, name: "\(source.name) (clip).mp4")
        let expected = ranges.flatMap { $0.map(Int.init) }
        try await verify(output, media: media, source: source, edit: edit, expectedFrames: expected, segments: segments)

        // Default settings (the default fade doesn't apply in passthrough) and AAC: the audio
        // packets are copied, not re-encoded.
        #expect(edit.defaultFade == EditModel.standardFade)
        #expect(SmartRenderPlanner.passthroughAudio(media.info, edit: edit) == .copy)
        let sourcePackets = Set(try await audioPacketHashes(media.source))
        let outputPackets = try await audioPacketHashes(output)
        #expect(!outputPackets.isEmpty)
        #expect(outputPackets.allSatisfy(sourcePackets.contains))
    }

    @Test func keyframeAlignedRangesAreCopiedLosslesslyIntoMOV() async throws {
        let source = SmartRenderCorpus.h264High
        let media = try await open(source)
        let g = Int64(source.gop)
        let ranges = [g...(3 * g - 1), (5 * g)...(6 * g - 1)]
        let edit = edit(ranges, on: media)
        let segments = try SmartRenderPlanner.segments(source: ExportSource(media: media), edit: edit)
        #expect(segments.map(\.kind) == [.copy, .copy])
        let output = try await export(media, edit: edit, name: "aligned (clip).mov", container: .mov)
        #expect(try await probe(output).format?["format_name"]?.contains("mov") == true)
        try await verify(output, media: media, source: source, edit: edit, expectedFrames: ranges.flatMap { $0.map(Int.init) }, segments: segments)
    }

    @Test(arguments: [SmartRenderCorpus.h264Main, SmartRenderCorpus.hevcMain])
    func portraitSourcesPreserveDisplayRotationAndCodedFrames(source: SmartRenderCorpus.Source) async throws {
        let original = try await SmartRenderCorpus.shared.url(for: source)
        let rotated = directory.url.appending(path: "portrait.mp4")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-display_rotation:v:0", "90", "-i", original.path, "-c", "copy", rotated.path,
        ]))
        let media = try await ingestor.ingest(rotated)
        let sourceTrack = try await videoTrackGeometry(rotated)
        #expect(sourceTrack.0 == CGSize(width: SmartRenderCorpus.height, height: SmartRenderCorpus.width))
        let g = Int64(source.gop)
        let mixed = [5...(2 * g + 5), (4 * g)...(5 * g + 2)]
        let aligned = [0...(3 * g - 1), (4 * g)...(6 * g - 1)]
        let originalEdit = edit(mixed, on: media)
        let exportSource = ExportSource(media: media)
        let snapped = SmartRenderPlanner.snappedToKeyframes(originalEdit, source: exportSource)
        if source.isHEVC {
            await #expect {
                _ = try await export(media, edit: originalEdit, name: "mixed.mp4")
            } throws: { error in
                guard case let ExportError.passthroughNeedsFallback(reason) = error else { return false }
                return reason.contains("HEVC")
            }
        } else {
            let segments = try SmartRenderPlanner.segments(source: exportSource, edit: originalEdit)
            #expect(segments.contains { $0.kind == .encode })
            #expect(segments.contains { $0.kind == .copy })
            let output = try await export(media, edit: originalEdit, name: "mixed.mp4")
            try await verify(
                output, media: media, source: source, edit: originalEdit,
                expectedFrames: mixed.flatMap { $0.map(Int.init) }, segments: segments
            )
            let outputTrack = try await videoTrackGeometry(output)
            #expect(outputTrack == sourceTrack)
        }
        let segments = try SmartRenderPlanner.segments(source: exportSource, edit: snapped)
        #expect(segments.allSatisfy { $0.kind == .copy })
        let output = try await export(media, edit: snapped, name: "snapped.mov", container: .mov)
        try await verify(
            output, media: media, source: source, edit: snapped,
            expectedFrames: aligned.flatMap { $0.map(Int.init) }, segments: segments
        )
        let outputTrack = try await videoTrackGeometry(output)
        #expect(outputTrack == sourceTrack)
    }

    private func videoTrackGeometry(_ url: URL) async throws -> (CGSize, CGAffineTransform) {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        return (CGRect(origin: .zero, size: size).applying(transform).size, transform)
    }

    @Test func gainsAndFadeOverridesEncodeTheAudioOnceToAAC() async throws {
        let source = SmartRenderCorpus.h264Main
        let media = try await open(source)
        let ranges = ranges(for: source)
        var edit = edit(ranges, on: media, fade: RationalTime(value: 1, timescale: 50))
        edit.setGain(Decibels(-6), ofRange: edit.ranges[0].id)
        edit.setFade(.end, ofRange: edit.ranges[3].id, to: RationalTime(value: 1, timescale: 10))
        #expect(SmartRenderPlanner.passthroughAudio(media.info, edit: edit) == .encodeAdjustments)
        let segments = try SmartRenderPlanner.segments(source: ExportSource(media: media), edit: edit)
        let output = try await export(media, edit: edit, name: "gain (clip).mp4")
        try await verify(output, media: media, source: source, edit: edit, expectedFrames: ranges.flatMap { $0.map(Int.init) }, segments: segments)

        // Re-encoded: no packet survives from the source, and the first range is about 6 dB down.
        let sourcePackets = Set(try await audioPacketHashes(media.source))
        #expect(try await audioPacketHashes(output).allSatisfy { !sourcePackets.contains($0) })
        let pcm = try await samples(output)
        let firstRange = peak(pcm, from: 0.2, to: 0.6)
        let lastRange = peak(pcm, from: edit.duration.seconds - 0.4, to: edit.duration.seconds - 0.15)
        #expect(abs(firstRange / lastRange - 0.501) < 0.06, "\(firstRange) vs \(lastRange)")
        // The 100 ms fade-out override applies; the 20 ms default fade doesn't. The 440 Hz tone
        // is at full level 30 ms into the first range (no default fade-in, only the -6 dB gain),
        // and about half-way down 50 ms before the end (the override's mid-point).
        #expect(abs(peak(pcm, from: 0, to: 0.01) / firstRange - 1) < 0.15)
        let end = edit.duration.seconds
        #expect(abs(peak(pcm, from: end - 0.055, to: end - 0.045) / lastRange - 0.5) < 0.12)
    }

    @Test func gainsOnlyStillOmitTheDefaultFade() async throws {
        let source = SmartRenderCorpus.h264Main
        let media = try await open(source)
        var edit = edit([5...24], on: media)
        edit.setMasterGain(Decibels(-6))
        #expect(SmartRenderPlanner.passthroughAudio(media.info, edit: edit) == .encodeAdjustments)
        let output = try await export(media, edit: edit, name: "master (clip).mp4")
        #expect(try await probe(output).audio?.codec_name == "aac")
        let pcm = try await samples(output)
        // No 20 ms fade-in: the first 10 ms are already at the gained level.
        let body = peak(pcm, from: 0.2, to: 0.5)
        #expect(abs(peak(pcm, from: 0, to: 0.01) / body - 1) < 0.15)
    }

    @Test func opusAudioIsEncodedToAACWithoutAdjustments() async throws {
        let source = SmartRenderCorpus.h264HighMKVOpus
        let media = try await open(source)
        let ranges = ranges(for: source)
        let edit = edit(ranges, on: media)
        #expect(!SmartRenderPlanner.canCopyAudio(media.info, edit: edit))
        let segments = try SmartRenderPlanner.segments(source: ExportSource(media: media), edit: edit)
        let output = try await export(media, edit: edit, name: "opus (clip).mp4")
        #expect(try await probe(output).audio?.codec_name == "aac")
        try await verify(output, media: media, source: source, edit: edit, expectedFrames: ranges.flatMap { $0.map(Int.init) }, segments: segments)
    }

    @Test(arguments: [false, true])
    func audioMarkersStayWithTheirVideoRangesAtEveryJoin(audioHasGap: Bool) async throws {
        let source = SmartRenderCorpus.h264Baseline
        let original = try await SmartRenderCorpus.shared.url(for: source)
        let input = directory.url.appending(path: audioHasGap ? "audio-gap.mkv" : "audio-markers.mp4")
        let centers = [0.6, 0.9, 1.6, 1.9, 2.6, 2.9]
        let frequencies = [400, 600, 800, 1000, 1200, 1400]
        let markers = zip(centers, frequencies).map { time, frequency in
            "if(lt(abs(t-\(time))\\,0.04)\\,0.5*sin(2*PI*\(frequency)*t)\\,0)"
        }.joined(separator: "+")
        var arguments = [
            "-nostdin", "-v", "error", "-i", original.path,
            "-f", "lavfi", "-i", "aevalsrc=\(markers):s=48000:d=4",
            "-map", "0:v:0", "-map", "1:a:0", "-c:v", "copy", "-c:a", "aac",
        ]
        if audioHasGap { arguments += ["-af", "aselect='not(between(t,1.69,1.81))'"] }
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, arguments + [input.path]))
        let media = try await ingestor.ingest(input)
        let ranges: [ClosedRange<Int64>] = [12...23, 36...47, 60...71]
        let edit = edit(ranges, on: media)
        #expect(SmartRenderPlanner.canCopyAudio(media.info, edit: edit))
        let output = try await export(media, edit: edit, name: "audio-markers (clip).mp4")
        #expect(try await frameIndexes(output) == ranges.flatMap { $0.map(Int.init) })
        let sourcePackets = Set(try await audioPacketHashes(input))
        let outputPackets = try await audioPacketHashes(output)
        #expect(!outputPackets.isEmpty)
        if audioHasGap {
            #expect(try await probe(output).audio?.codec_name == "aac")
            #expect(outputPackets.allSatisfy { !sourcePackets.contains($0) })
        } else {
            #expect(outputPackets.allSatisfy(sourcePackets.contains))
        }

        let pcm = try await samples(output)
        for (index, frequency) in frequencies.enumerated() {
            // A half-second of video per range, with a unique marker 100 ms inside each cut.
            let center = Double(index / 2) * 0.5 + (index.isMultiple(of: 2) ? 0.1 : 0.4)
            let start = Int((center - 0.02) * 48_000)
            let end = start + 1920
            try #require(pcm.count >= end)
            let crossings = (start + 1..<end).count { pcm[$0 - 1] <= 0 && pcm[$0] > 0 }
            #expect(abs(Double(crossings) / 0.04 - Double(frequency)) <= 25, "marker \(index)")
            #expect(peak(pcm, from: center - 0.02, to: center + 0.02) > 0.25)
            #expect(peak(pcm, from: center - 0.08, to: center - 0.065) < 0.05)
            #expect(peak(pcm, from: center + 0.065, to: center + 0.08) < 0.05)
        }
    }

    @Test func videoOnlyPassthroughPublishesWithoutAudio() async throws {
        let original = try await SmartRenderCorpus.shared.url(for: SmartRenderCorpus.h264Baseline)
        let silent = directory.url.appending(path: "silent.mp4")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-i", original.path, "-map", "0:v:0", "-c", "copy", silent.path,
        ]))
        let media = try await ingestor.ingest(silent)
        let output = try await export(media, edit: edit([12...23], on: media), name: "silent (clip).mp4")
        #expect(try await probe(output).audio == nil)
        #expect(try await frameIndexes(output) == Array(12...23))
    }

    // MARK: HEVC

    @Test(arguments: SmartRenderIntegrationTests.hevcCorpus, [false, true])
    func hevcCutsOffKeyframesNeedAFallbackAndSnappingCopiesLosslessly(source: SmartRenderCorpus.Source, singleGOP: Bool) async throws {
        let media = try await open(source)
        let g = source.gop
        let n = source.frames
        let shortRange = Int64(g + 1)...Int64(2 * g - 2)
        let edit = edit(singleGOP ? [shortRange] : ranges(for: source), on: media)
        do {
            _ = try await export(media, edit: edit, name: "\(source.name) (clip).mp4")
            Issue.record("HEVC with re-encoded cuts should ask for a fallback")
        } catch let ExportError.passthroughNeedsFallback(reason) {
            #expect(reason.contains("HEVC"))
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.url.appending(path: "Exports").path)
        #expect(leftovers.isEmpty)

        // Snap to keyframes: every range widens to whole GOPs and is copied.
        let exportSource = ExportSource(media: media)
        let snapped = try #require(SmartRenderPlanner.check(source: exportSource, edit: edit)?.snappedEdit)
        let expectedRanges = singleGOP ? [g...(2 * g - 1)]
            : [0...(3 * g - 1), (3 * g)...(4 * g - 1), (4 * g)...(6 * g - 1), (n - 2 * g)...(n - 1)]
        let segments = try SmartRenderPlanner.segments(source: exportSource, edit: snapped)
        #expect(segments.allSatisfy { $0.kind == .copy })
        let output = try await export(media, edit: snapped, name: "\(source.name) (snapped).mp4")
        try await verify(
            output, media: media, source: source, edit: snapped, expectedFrames: expectedRanges.flatMap { Array($0) }, segments: segments
        )
    }

    @Test func validationRejectsCopiedOpenGOPsThatLoseFrames() async throws {
        let source = SmartRenderCorpus.hevcOpenGOP
        let media = try await open(source)
        let g = Int64(source.gop)
        let edit = edit([g...(3 * g - 1)], on: media)
        let segments = try SmartRenderPlanner.segments(source: ExportSource(media: media), edit: edit)
        #expect(segments.map(\.kind) == [.copy])
        await #expect {
            _ = try await export(media, edit: edit, name: "open (clip).mp4")
        } throws: { error in
            guard case let ExportError.passthroughNeedsFallback(reason) = error else { return false }
            return reason.contains("frames decoded") || reason.contains("decode")
        }
    }

    // MARK: Audio helpers

    func samples(_ url: URL) async throws -> [Float] {
        let raw = directory.url.appending(path: "\(UUID().uuidString).f32")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-y", "-i", url.path, "-map", "0:a", "-ac", "1", "-ar", "48000", "-f", "f32le", raw.path,
        ]))
        let data = try Data(contentsOf: raw)
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    func peak(_ samples: [Float], from start: Double, to end: Double) -> Float {
        let lower = max(0, Int(start * 48000)), upper = min(samples.count, Int(end * 48000))
        guard lower < upper else { return 0 }
        return samples[lower..<upper].map(abs).max() ?? 0
    }
}
