import Foundation
import Synchronization
import Testing
@testable import VidClipXCore

/// The export runner with a stand-in ffmpeg: progress, publication, cancellation and failure.
@Suite struct ExportEngineTests {
    let directory: TemporaryDirectory

    init() throws {
        directory = try TemporaryDirectory()
    }

    /// A shell script standing in for ffmpeg. It writes "partial" to its last argument (the
    /// output), prints progress, then runs `then`.
    func fakeFFmpeg(_ then: String) throws -> URL {
        let script = directory.url.appending(path: "ffmpeg-\(UUID().uuidString)")
        try Data("""
        #!/bin/sh
        for out; do :; done
        printf partial > "$out"
        echo "out_time_us=1500000"
        echo "speed=2.0x"
        echo "progress=continue"
        \(then)
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    func job(destination: URL) -> ExportEngine.Job {
        let edit = EditModel(ranges: [KeepRange(start: .zero, end: RationalTime(value: 3, timescale: 1))])
        return ExportEngine.Job(
            source: ExportSource(url: directory.url.appending(path: "source.mp4"), info: exportInfo()),
            edit: edit, options: .default, destination: destination
        )
    }

    func folderContents(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    @Test func successPublishesTheDestinationAndReportsProgress() async throws {
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("echo progress=end"))
        // The Exports folder is created when missing.
        let destination = directory.url.appending(path: "Exports/My Clip (clip).mp4")
        let updates = Mutex<[ExportProgress]>([])
        let result = try await engine.run(job(destination: destination)) { update in updates.withLock { $0.append(update) } }
        #expect(result == destination.standardizedFileURL)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "partial")
        #expect(folderContents(destination.deletingLastPathComponent()) == ["My Clip (clip).mp4"])
        let reported = updates.withLock { $0 }
        #expect(reported.first == .starting)
        #expect(reported.contains(ExportProgress(fraction: 0.5, speed: 2, secondsRemaining: 0.75)))
        #expect(reported.last == ExportProgress(fraction: 1, secondsRemaining: 0))
    }

    @Test func anExistingFileIsReplacedOnlyAfterSuccess() async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        try Data("old".utf8).write(to: destination)
        let failing = ExportEngine(ffmpeg: try fakeFFmpeg("echo 'Encoder not found' >&2; exit 1"))
        let error = await #expect(throws: ExportError.self) { try await failing.run(job(destination: destination)) }
        #expect(error == .ffmpegFailed("Encoder not found"))
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old")
        let partials = folderContents(directory.url).filter { name in name.hasSuffix(".vidclipx-partial") }
        #expect(partials.isEmpty)

        _ = try await ExportEngine(ffmpeg: try fakeFFmpeg("exit 0")).run(job(destination: destination))
        #expect(try String(contentsOf: destination, encoding: .utf8) == "partial")
    }

    @Test func cancellingStopsFFmpegAndRemovesThePartialFile() async throws {
        let pidFile = directory.url.appending(path: "pid")
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("echo $$ > '\(pidFile.path)'; exec sleep 30"))
        let destination = directory.url.appending(path: "Exports/clip.mp4")
        let sawProgress = Mutex(false)
        let job = job(destination: destination)
        let task = Task {
            try await engine.run(job) { update in
                if update.fraction != nil { sawProgress.withLock { $0 = true } }
            }
        }
        let started = try await eventually {
            sawProgress.withLock { seen in seen } && FileManager.default.fileExists(atPath: pidFile.path)
        }
        try #require(started)
        let folder = destination.deletingLastPathComponent()
        let staged = folderContents(folder).contains { name in name.hasSuffix(".vidclipx-partial") }
        #expect(staged)
        let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // ffmpeg has exited and nothing is left behind.
        #expect(kill(pid, 0) != 0)
        #expect(folderContents(folder).isEmpty)
    }

    @Test func refusesToOverwriteTheSource() async throws {
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        let source = directory.url.appending(path: "source.mp4")
        await #expect(throws: ExportError.destinationIsSource) { try await engine.run(job(destination: source)) }
    }

    @Test func anEmptyOutputIsAFailure() async throws {
        let script = directory.url.appending(path: "empty-ffmpeg")
        try Data("#!/bin/sh\nfor out; do :; done\n: > \"$out\"\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let destination = directory.url.appending(path: "clip.mov")
        await #expect(throws: ExportError.missingOutput) { try await ExportEngine(ffmpeg: script).run(job(destination: destination)) }
        #expect(folderContents(directory.url) == ["empty-ffmpeg"])
    }
}
