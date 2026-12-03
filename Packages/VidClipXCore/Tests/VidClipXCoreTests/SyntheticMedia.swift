import Foundation
@testable import VidClipXCore

/// The managed ffmpeg/ffprobe from the app's tools folder (spec §3). Media integration tests
/// are skipped when they aren't installed (run the app once, or `mise run test-network`).
enum ManagedMediaTools {
    static let paths: (ffmpeg: URL, ffprobe: URL)? = {
        guard let manifest = try? ToolManifest.bundled() else { return nil }
        func path(_ id: ToolID) -> URL? {
            guard let spec = manifest[id] else { return nil }
            let url = ToolManager.defaultRoot
                .appending(path: id.rawValue, directoryHint: .isDirectory)
                .appending(path: spec.version, directoryHint: .isDirectory)
                .appending(path: spec.executable)
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        guard let ffmpeg = path(.ffmpeg), let ffprobe = path(.ffprobe) else { return nil }
        return (ffmpeg, ffprobe)
    }()

    static var available: Bool { paths != nil }
}

/// Synthetic sources (ffmpeg `testsrc2` + a sine tone) with known GOP sizes (spec §9),
/// generated once per test run with the managed ffmpeg.
actor SyntheticMedia {
    struct Source: Sendable {
        var name: String
        /// Frames per second, as ffmpeg's `-r` value.
        var rate: String
        var gop: Int
        var seconds: Int
        var arguments: [String]
    }

    static let shared = SyntheticMedia()

    static let h264MP4 = Source(name: "h264.mp4", rate: "24", gop: 12, seconds: 2, arguments: [
        "-c:v", "libx264", "-g", "12", "-keyint_min", "12", "-sc_threshold", "0", "-bf", "2", "-pix_fmt", "yuv420p",
        "-c:a", "aac",
    ])
    static let hevcMOV = Source(name: "hevc.mov", rate: "30000/1001", gop: 15, seconds: 2, arguments: [
        "-c:v", "libx265", "-x265-params", "keyint=15:min-keyint=15:scenecut=0:open-gop=0:log-level=error", "-tag:v", "hvc1",
        "-pix_fmt", "yuv420p", "-c:a", "aac",
    ])
    static let h264MKV = Source(name: "h264.mkv", rate: "24", gop: 12, seconds: 2, arguments: [
        "-c:v", "libx264", "-g", "12", "-keyint_min", "12", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
        "-c:a", "libopus",
    ])
    static let hevcMKV = Source(name: "hevc.mkv", rate: "25", gop: 25, seconds: 2, arguments: [
        "-c:v", "libx265", "-x265-params", "keyint=25:min-keyint=25:scenecut=0:open-gop=0:log-level=error",
        "-pix_fmt", "yuv420p", "-c:a", "aac",
    ])
    static let vp9WebM = Source(name: "vp9.webm", rate: "24", gop: 12, seconds: 2, arguments: [
        "-c:v", "libvpx-vp9", "-g", "12", "-keyint_min", "12", "-deadline", "realtime", "-cpu-used", "8",
        "-c:a", "libopus",
    ])

    static let h264PCMMOV = Source(name: "h264-pcm.mov", rate: "24", gop: 12, seconds: 2, arguments: [
        "-c:v", "libx264", "-g", "12", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le",
    ])
    static let av1WebM = Source(name: "av1.webm", rate: "24", gop: 12, seconds: 2, arguments: [
        "-c:v", "libaom-av1", "-cpu-used", "8", "-threads", "2", "-g", "12", "-c:a", "libopus",
    ])

    private let directory: URL
    private var made: [String: URL] = [:]

    private init() {
        // Shared across runs; each file's name includes a hash of how it is made.
        directory = FileManager.default.temporaryDirectory
            .appending(path: "vidclipx-synthetic-media", directoryHint: .isDirectory)
    }

    /// The generated file (shared; copy it before modifying).
    func url(for source: Source) async throws -> URL {
        if let url = made[source.name] { return url }
        guard let tools = ManagedMediaTools.paths else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let recipe = Checksum.sha256(of: Data("\(tools.ffmpeg.path)|\(source)".utf8)).prefix(12)
        let url = directory.appending(path: "\(recipe)-\(source.name)")
        if FileManager.default.fileExists(atPath: url.path) {
            made[source.name] = url
            return url
        }
        let partial = directory.appending(path: ".\(UUID().uuidString)-\(source.name)")
        let arguments = [
            "-nostdin", "-v", "error", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=\(source.rate)",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
            "-t", "\(source.seconds)",
        ] + source.arguments + ["-shortest", partial.path]
        do {
            _ = try await ProcessRunner.run(Command(tools.ffmpeg, arguments), timeout: .seconds(120))
            try replaceAtomically(url, with: partial)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        made[source.name] = url
        return url
    }

    /// A private copy of a synthetic source in `directory`.
    func copy(of source: Source, into directory: URL) async throws -> URL {
        let original = try await url(for: source)
        let copy = directory.appending(path: source.name)
        try FileManager.default.copyItem(at: original, to: copy)
        return copy
    }

    /// Keyframe times expected from a fixed GOP: every `gop` frames.
    static func expectedKeyframes(_ source: Source) -> [RationalTime] {
        let rate = FrameRate(source.rate)!
        let grid = FrameGrid(rate: rate)
        let frames = Int64((Double(source.seconds) * rate.framesPerSecond).rounded(.up))
        return stride(from: Int64(0), to: frames, by: source.gop).map { grid.time(ofFrame: $0) }
    }
}
