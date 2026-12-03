import Foundation
import Testing
@testable import VidClipXCore

/// Re-encode exports with the managed ffmpeg and VideoToolbox, checked with ffprobe (spec §9).
@Suite(.enabled(if: ManagedMediaTools.available, "Managed ffmpeg/ffprobe are not installed"))
struct ExportIntegrationTests {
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
        engine = ExportEngine(ffmpeg: ManagedMediaTools.paths!.ffmpeg)
    }

    /// 2 s at 24 fps, 64×64, where frame N has luma 5·N (so each output frame names its source
    /// frame), with a 440 Hz sine at amplitude 1/8.
    func indexedSource() async throws -> URL {
        let url = directory.url.appending(path: "indexed.mp4")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-y",
            "-f", "lavfi", "-i", "color=c=black:s=64x64:r=24,geq=lum='N*5':cb=128:cr=128",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
            "-t", "2", "-c:v", "libx264", "-crf", "8", "-g", "12", "-bf", "2", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "256k", "-shortest", url.path,
        ]), timeout: .seconds(60))
        return url
    }

    /// Frames 6–17 at −6 dB with the default 20 ms fades, then frames 30–41 at 0 dB with a
    /// 100 ms fade-in; master gain 0 dB. Output: 24 frames, 1 s.
    func multiRangeEdit(on media: IngestedMedia) -> EditModel {
        let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
        var edit = EditModel()
        let first = edit.addRange(frames: 6, through: 17, in: bounds)!
        let second = edit.addRange(frames: 30, through: 41, in: bounds)!
        edit.setGain(Decibels(-6), ofRange: first)
        edit.setFade(.start, ofRange: second, to: RationalTime(value: 1, timescale: 10))
        return edit
    }

    func export(_ media: IngestedMedia, edit: EditModel, options: ExportOptions, name: String) async throws -> URL {
        let destination = directory.url.appending(path: "Exports/\(name)")
        let source = ExportSource(media: media)
        #expect(source.url == media.source)
        let output = try await engine.run(ExportEngine.Job(source: source, edit: edit, options: options, destination: destination))
        #expect(FileManager.default.fileExists(atPath: output.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path)
        #expect(!leftovers.contains { $0.hasSuffix(".vidclipx-partial") })
        return output
    }

    // MARK: ffprobe

    struct Probed: Decodable {
        struct Stream: Decodable {
            var codec_type: String
            var codec_name: String?
            var codec_tag_string: String?
            var width: Int?
            var height: Int?
            var r_frame_rate: String?
            var start_time: String?
            var duration: String?
            var nb_frames: String?
            var tags: [String: String]?
        }

        var streams: [Stream]
        var format: [String: String]?

        var video: Stream? { streams.first { $0.codec_type == "video" } }
        var audio: Stream? { streams.first { $0.codec_type == "audio" } }
    }

    func probe(_ url: URL) async throws -> Probed {
        let result = try await ProcessRunner.run(Command(tools.ffprobe, [
            "-v", "error", "-print_format", "json", "-show_streams", "-show_entries", "format=format_name,duration", url.path,
        ]))
        let data = Data(result.stdout.utf8)
        return try JSONDecoder().decode(Probed.self, from: data)
    }

    /// The luma of each output frame, decoded to raw YUV, divided by 5: the source frame index.
    func frameIndexes(_ url: URL) async throws -> [Int] {
        let raw = directory.url.appending(path: "\(UUID().uuidString).yuv")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-y", "-i", url.path, "-map", "0:v", "-fps_mode", "passthrough",
            "-pix_fmt", "yuv420p", "-f", "rawvideo", raw.path,
        ]))
        let data = try Data(contentsOf: raw)
        let frameSize = 64 * 64 * 3 / 2
        return stride(from: 0, to: data.count - frameSize + 1, by: frameSize).map { offset in
            // The centre 32×32 of the luma plane.
            var sum = 0
            for row in 16..<48 {
                for column in 16..<48 { sum += Int(data[offset + row * 64 + column]) }
            }
            return Int((Double(sum) / 1024 / 5).rounded())
        }
    }

    /// Mono float samples at 48 kHz.
    func samples(_ url: URL) async throws -> [Float] {
        let raw = directory.url.appending(path: "\(UUID().uuidString).f32")
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-y", "-i", url.path, "-map", "0:a", "-ac", "1", "-ar", "48000",
            "-f", "f32le", raw.path,
        ]))
        let data = try Data(contentsOf: raw)
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    func peak(_ samples: [Float], from start: Double, to end: Double) -> Float {
        let lower = max(0, Int(start * 48000)), upper = min(samples.count, Int(end * 48000))
        guard lower < upper else { return 0 }
        return samples[lower..<upper].map(abs).max() ?? 0
    }

    func seconds(_ text: String?) -> Double { text.flatMap(Double.init) ?? .nan }

    // MARK: Tests

    @Test func h264MultiRangeExportKeepsOnlyTheRangesWithGainsAndFades() async throws {
        let media = try await ingestor.ingest(try await indexedSource())
        let edit = multiRangeEdit(on: media)
        #expect(edit.duration == RationalTime(value: 1, timescale: 1))
        let output = try await export(media, edit: edit, options: .default, name: "Indexed (clip).mp4")

        let probed = try await probe(output)
        let video = try #require(probed.video)
        let audio = try #require(probed.audio)
        #expect(video.codec_name == "h264")
        #expect(video.codec_tag_string == "avc1")
        #expect(video.tags?["encoder"]?.contains("h264_videotoolbox") == true)
        #expect(audio.codec_name == "aac")
        #expect(probed.format?["format_name"]?.contains("mp4") == true)

        // Duration within ±1 frame of the kept 1 s, 24 frames, audio and video in step.
        let frame = 1.0 / 24
        #expect(abs(seconds(video.duration) - 1) <= frame)
        #expect(video.nb_frames == "24")
        #expect(abs(seconds(audio.duration) - seconds(video.duration)) <= frame)
        #expect(abs(seconds(video.start_time)) < 0.001)
        #expect(abs(seconds(audio.start_time)) <= frame)

        // Only the kept frames, in order.
        #expect(try await frameIndexes(output) == Array(6...17) + Array(30...41))

        // Gains: −6 dB on the first range, unity on the second; fades at the edges.
        let pcm = try await samples(output)
        let first = peak(pcm, from: 0.15, to: 0.35)
        let second = peak(pcm, from: 0.7, to: 0.9)
        #expect(abs(first / 0.125 - 0.501) < 0.06, "first range peak \(first)")
        #expect(abs(second / 0.125 - 1) < 0.08, "second range peak \(second)")
        // The join: the first range fades out over 20 ms, the second fades in over 100 ms.
        #expect(peak(pcm, from: 0.497, to: 0.503) < 0.02)
        let halfwayIn = peak(pcm, from: 0.545, to: 0.555)
        #expect(halfwayIn > 0.04 && halfwayIn < 0.085, "100 ms fade-in at 50 ms: \(halfwayIn)")
        #expect(peak(pcm, from: 0, to: 0.002) < 0.02)
    }

    @Test func hevcExportIsTaggedHvc1() async throws {
        let media = try await ingestor.ingest(try await indexedSource())
        let output = try await export(
            media, edit: multiRangeEdit(on: media), options: ExportOptions(mode: .hevc), name: "Indexed (clip).mp4"
        )
        let probed = try await probe(output)
        let video = try #require(probed.video)
        #expect(video.codec_name == "hevc")
        #expect(video.codec_tag_string == "hvc1")
        #expect(video.tags?["encoder"]?.contains("hevc_videotoolbox") == true)
        #expect(probed.audio?.codec_name == "aac")
        #expect(abs(seconds(video.duration) - 1) <= 1.0 / 24)
        #expect(try await frameIndexes(output) == Array(6...17) + Array(30...41))
    }

    @Test(arguments: [SyntheticMedia.vp9WebM, SyntheticMedia.av1WebM])
    func vp9AndAV1OriginalsExportFromTheOriginal(source: SyntheticMedia.Source) async throws {
        let file = try await SyntheticMedia.shared.copy(of: source, into: directory.url)
        let media = try await ingestor.ingest(file)
        #expect(media.plan.kind == .proxy)
        // The export never touches the proxy: remove it first.
        try FileManager.default.removeItem(at: media.previewURL)
        let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
        var edit = EditModel()
        edit.addRange(frames: 0, through: 11, in: bounds)
        edit.addRange(frames: 24, through: 35, in: bounds)
        let output = try await export(media, edit: edit, options: .default, name: "\(source.name) (clip).mp4")

        let probed = try await probe(output)
        let video = try #require(probed.video)
        #expect(video.codec_name == "h264")
        #expect(video.codec_tag_string == "avc1")
        #expect(video.width == 320 && video.height == 180)
        #expect(video.nb_frames == "24")
        #expect(abs(seconds(video.duration) - 1) <= 1.0 / 24)
        #expect(probed.audio?.codec_name == "aac")
        #expect(abs(seconds(probed.audio?.duration) - seconds(video.duration)) <= 1.0 / 24)
    }

    @Test func movBitrateAndLowerFrameRateOptionsReachTheOutput() async throws {
        let file = try await SyntheticMedia.shared.copy(of: SyntheticMedia.h264MP4, into: directory.url)
        let media = try await ingestor.ingest(file)
        let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
        var edit = EditModel()
        edit.addRange(frames: 0, through: 47, in: bounds)
        let options = ExportOptions(
            mode: .hevc, quality: .bitrate(kilobits: 1000), frameRate: .fixed(FrameRate(numerator: 12, denominator: 1)!),
            container: .mov
        )
        let output = try await export(media, edit: edit, options: options, name: "clip (clip).mov")
        let probed = try await probe(output)
        #expect(probed.format?["format_name"]?.contains("mov") == true)
        let video = try #require(probed.video)
        #expect(video.codec_tag_string == "hvc1")
        #expect(video.r_frame_rate == "12/1")
        #expect(video.nb_frames == "24")
        #expect(abs(seconds(video.duration) - 2) <= 1.0 / 12)
    }
}
