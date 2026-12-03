import Darwin
import Foundation

/// How far an export has got.
public struct ExportProgress: Sendable, Hashable {
    /// 0…1 of the clip's duration, or nil before ffmpeg reports a time.
    public var fraction: Double?
    /// Encoding speed as a multiple of real time.
    public var speed: Double?
    /// Seconds of encoding left at the current speed.
    public var secondsRemaining: Double?

    public init(fraction: Double? = nil, speed: Double? = nil, secondsRemaining: Double? = nil) {
        self.fraction = fraction
        self.speed = speed
        self.secondsRemaining = secondsRemaining
    }

    public static let starting = ExportProgress()
}

/// Runs exports (spec §4.7, §5): plans the ffmpeg arguments, runs the managed ffmpeg, reports
/// progress from `-progress pipe:1`, and publishes the result.
///
/// ffmpeg writes a hidden staging file beside the destination. The destination is replaced only
/// after ffmpeg succeeds, so a cancelled or failed export never leaves a partial clip. Cancelling
/// the task stops ffmpeg (SIGTERM, then SIGKILL) and removes the staging file once it has exited.
public struct ExportEngine: Sendable {
    public struct Job: Sendable, Hashable {
        public var source: ExportSource
        public var edit: EditModel
        public var options: ExportOptions
        public var destination: URL

        public init(source: ExportSource, edit: EditModel, options: ExportOptions, destination: URL) {
            self.source = source
            self.edit = edit
            self.options = options
            self.destination = destination
        }
    }

    public var ffmpeg: URL

    public init(ffmpeg: URL) {
        self.ffmpeg = ffmpeg
    }

    /// Exports `job` and returns the published file (the destination).
    public func run(_ job: Job, progress: @escaping @Sendable (ExportProgress) -> Void = { _ in }) async throws -> URL {
        try Task.checkCancellation()
        let destination = job.destination.standardizedFileURL
        guard Self.canonicalPath(destination) != Self.canonicalPath(job.source.url) else {
            throw ExportError.destinationIsSource
        }
        let folder = destination.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw ExportError.cannotCreateFolder(path: folder.path, reason: error.localizedDescription)
        }
        let staging = Self.stagingURL(for: destination)
        let plan = try ExportPlanner.plan(source: job.source, edit: job.edit, options: job.options, output: staging)
        do {
            try await encode(plan, progress: progress)
            try Task.checkCancellation()
            try publish(staging, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        progress(ExportProgress(fraction: 1, secondsRemaining: 0))
        return destination
    }

    /// A hidden file beside `destination` that ffmpeg writes until the export succeeds.
    public static func stagingURL(for destination: URL) -> URL {
        let token = UUID().uuidString.prefix(8)
        return destination.deletingLastPathComponent()
            .appending(path: ".\(destination.lastPathComponent).\(token).vidclipx-partial")
    }

    private func encode(_ plan: ExportPlan, progress: @escaping @Sendable (ExportProgress) -> Void) async throws {
        var parser = FFmpegProgress()
        var reported = -1.0
        progress(.starting)
        do {
            // Waits for ffmpeg to exit (also when cancelled) before returning or throwing.
            try await MediaIngestor.run(Command(ffmpeg, plan.arguments)) { line in
                // Each report ends with `progress=continue` (or `end`), after its time and speed.
                parser.feed(line)
                guard line.hasPrefix("progress="), !parser.isFinished,
                      let fraction = parser.fraction(of: plan.duration) else { return }
                // The final step (publishing) reports 1.
                let shown = min(0.99, fraction)
                guard shown - reported >= 0.005 else { return }
                reported = shown
                var remaining: Double?
                if let speed = parser.speed, let encoded = parser.outTimeMicroseconds {
                    remaining = max(0, plan.duration.seconds - Double(encoded) / 1_000_000) / speed
                }
                progress(ExportProgress(fraction: shown, speed: parser.speed, secondsRemaining: remaining))
            }
        } catch let error as ProcessRunnerError {
            switch error {
            case let .nonZeroExit(_, tail), let .killedBySignal(_, tail):
                throw ExportError.ffmpegFailed(tail.joined(separator: "\n"))
            default:
                throw ExportError.ffmpegFailed(error.description)
            }
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func publish(_ staging: URL, to destination: URL) throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? Int64) ?? 0
        guard size > 0 else { throw ExportError.missingOutput }
        // rename(2) replaces an existing file (the save panel already asked) atomically.
        guard rename(staging.path, destination.path) == 0 else {
            throw ExportError.cannotSave(path: destination.path, reason: String(cString: strerror(errno)))
        }
    }
}
