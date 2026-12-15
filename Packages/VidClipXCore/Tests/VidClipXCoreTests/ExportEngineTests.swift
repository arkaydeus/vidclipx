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
        try shellScript("""
        for out; do :; done
        printf partial > "$out"
        echo "out_time_us=1500000"
        echo "speed=2.0x"
        echo "progress=continue"
        \(then)
        """)
    }

    private func shellScript(_ body: String) throws -> URL {
        let script = directory.url.appending(path: "fake-tool-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    func job(destination: URL) -> ExportEngine.Job {
        let edit = EditModel(ranges: [KeepRange(start: .zero, end: RationalTime(value: 3, timescale: 1))])
        return ExportEngine.Job(
            source: ExportSource(url: directory.url.appending(path: "source.mp4"), info: exportInfo()),
            edit: edit, options: ExportOptions(mode: .h264), destination: destination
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

    @Test(arguments: [false, true])
    func cancellingStopsFFmpegAndRemovesThePartialFile(passthrough: Bool) async throws {
        let pidFile = directory.url.appending(path: "pid")
        let engine = ExportEngine(
            ffmpeg: try fakeFFmpeg("echo $$ > '\(pidFile.path)'; exec sleep 30"),
            ffprobe: passthrough ? try geometryProbe() : nil
        )
        let destination = directory.url.appending(path: "Exports/clip.mp4")
        let sawProgress = Mutex(false)
        let job = passthrough ? passthroughJob(destination: destination) : job(destination: destination)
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

    enum DestinationChange: CaseIterable {
        case created, replaced, editedInPlace
    }

    @Test(arguments: DestinationChange.allCases)
    func aDestinationChangedDuringEncodeIsPreserved(change: DestinationChange) async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        if change != .created { try Data("approved".utf8).write(to: destination) }
        let export = job(destination: destination)
        let (engine, ready, release) = try gatedEncode()
        let task = Task { try await engine.run(export) }
        defer { task.cancel() }
        try await #require(eventually { FileManager.default.fileExists(atPath: ready.path) })
        let options: Data.WritingOptions = change == .editedInPlace ? [] : .atomic
        try Data("another app’s file".utf8).write(to: destination, options: options)
        try Data().write(to: release)
        await #expect(throws: ExportError.destinationChanged(path: export.destination.path)) { try await task.value }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "another app’s file")
        #expect(!folderContents(directory.url).contains { $0.hasSuffix(".vidclipx-partial") })
    }

    @Test func aPermissionChangeAfterOpeningAllowsExport() async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        var export = job(destination: destination)
        let source = export.source.url
        try Data("source".utf8).write(to: source)
        let opened = try SourceFingerprint.of(source)
        export.source.fingerprint = opened
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: source.path)
        let current = try SourceFingerprint.of(source)
        try #require(current.changedSeconds != opened.changedSeconds || current.changedNanoseconds != opened.changedNanoseconds)
        #expect(current.cacheKey == opened.cacheKey)
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        #expect(try await engine.run(export) == destination)
    }

    @Test func anExtendedAttributeAfterOpeningAllowsExport() async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        var export = job(destination: destination)
        let source = export.source.url
        try Data("source".utf8).write(to: source)
        let opened = try SourceFingerprint.of(source)
        export.source.fingerprint = opened
        #expect(setxattr(source.path, "com.vidclipx.test", "1", 1, 0, 0) == 0)
        let current = try SourceFingerprint.of(source)
        try #require(current.changedSeconds != opened.changedSeconds || current.changedNanoseconds != opened.changedNanoseconds)
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        #expect(try await engine.run(export) == destination)
    }

    @Test func aNewModificationTimeAloneBlocksExport() async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        var export = job(destination: destination)
        let source = export.source.url
        try Data("source".utf8).write(to: source)
        let opened = try SourceFingerprint.of(source)
        export.source.fingerprint = opened
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: source.path)
        let current = try SourceFingerprint.of(source)
        #expect(current.inode == opened.inode && current.size == opened.size)
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        await #expect(throws: ExportError.sourceChanged) { try await engine.run(export) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aMissingSourceIsReportedAsUnavailable() async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        var export = job(destination: destination)
        let source = export.source.url
        try Data("source".utf8).write(to: source)
        let opened = try SourceFingerprint.of(source)
        export.source.fingerprint = opened
        try FileManager.default.removeItem(at: source)
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        await #expect(throws: ExportError.sourceUnavailable(path: opened.path)) { try await engine.run(export) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!ExportError.sourceUnavailable(path: opened.path).description.contains("modified"))
    }

    @Test func rewritingTheSourceInPlaceBlocksExport() async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        var export = job(destination: destination)
        let source = export.source.url
        try Data("source".utf8).write(to: source)
        let opened = try SourceFingerprint.of(source)
        export.source.fingerprint = opened
        try Data("longer source".utf8).write(to: source)
        #expect(try SourceFingerprint.of(source).inode == opened.inode)
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        await #expect(throws: ExportError.sourceChanged) { try await engine.run(export) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test(arguments: [false, true])
    func aReplacedSourceInvalidatesItsIngestFingerprint(duringEncode: Bool) async throws {
        let destination = directory.url.appending(path: "clip.mp4")
        var export = job(destination: destination)
        let source = export.source.url
        try Data("old".utf8).write(to: source)
        // Use a whole second so restoring the mtime through Date loses no nanoseconds.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: source.path)
        let fingerprint = try SourceFingerprint.of(source)
        export.source.fingerprint = fingerprint
        let (engine, ready, release) = try gatedEncode()
        if !duringEncode {
            try replaceSource(source)
            try Data().write(to: release)
        }
        let task = Task { try await engine.run(export) }
        defer { task.cancel() }
        if duringEncode {
            try await #require(eventually { FileManager.default.fileExists(atPath: ready.path) })
            try replaceSource(source)
            try Data().write(to: release)
        }
        await #expect(throws: ExportError.sourceChanged) { try await task.value }
        let replacement = try SourceFingerprint.of(source)
        #expect(replacement.inode != fingerprint.inode)
        #expect(replacement.size == fingerprint.size)
        #expect(replacement.modifiedSeconds == fingerprint.modifiedSeconds)
        #expect(replacement.modifiedNanoseconds == fingerprint.modifiedNanoseconds)
        #expect(FileManager.default.fileExists(atPath: ready.path) == duringEncode)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!folderContents(directory.url).contains { $0.hasSuffix(".vidclipx-partial") })
    }

    private func replaceSource(_ source: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        try Data("new".utf8).write(to: source, options: .atomic)
        if let modified = attributes[.modificationDate] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        }
    }

    @Test func rejectsHardLinksAndCaseAliasesOfTheSource() async throws {
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        let source = directory.url.appending(path: "source.mp4")
        let alias = directory.url.appending(path: "hard-link.mp4")
        try Data("source bytes".utf8).write(to: source)
        try FileManager.default.linkItem(at: source, to: alias)
        await #expect(throws: ExportError.destinationIsSource) { try await engine.run(job(destination: alias)) }
        let caseVariant = directory.url.appending(path: "SOURCE.mp4")
        if FileManager.default.fileExists(atPath: caseVariant.path) {
            await #expect(throws: ExportError.destinationIsSource) { try await engine.run(job(destination: caseVariant)) }
        }
        #expect(try String(contentsOf: source, encoding: .utf8) == "source bytes")
        #expect(try String(contentsOf: alias, encoding: .utf8) == "source bytes")
    }

    @Test func publishesLongNamesAndCleansAbandonedOutputWithoutTouchingAnActiveEncode() async throws {
        let activeDestination = directory.url.appending(path: "active.mp4")
        let longDestination = directory.url.appending(path: String(repeating: "x", count: 251) + ".mp4")
        let abandoned = ExportEngine.stagingURL(for: longDestination)
        try FileManager.default.createDirectory(at: abandoned.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("stale".utf8).write(to: abandoned)
        let interrupted = ExportEngine.stagingURL(for: longDestination)
        let recovery = interrupted.deletingLastPathComponent().appending(path: "previous-destination")
        try FileManager.default.createDirectory(at: recovery.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("recovery".utf8).write(to: recovery)

        let (engine, ready, release) = try gatedEncode()
        let activeExport = job(destination: activeDestination)
        let task = Task { try await engine.run(activeExport) }
        defer { task.cancel() }
        try await #require(eventually { FileManager.default.fileExists(atPath: ready.path) })
        // The active encode cleaned the orphan; the next encode must leave the active output alone.
        #expect(!FileManager.default.fileExists(atPath: abandoned.deletingLastPathComponent().path))
        let other = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        _ = try await other.run(job(destination: longDestination))
        #expect(try String(contentsOf: longDestination, encoding: .utf8) == "partial")
        try Data().write(to: release)
        _ = try await task.value
        #expect(try String(contentsOf: activeDestination, encoding: .utf8) == "partial")
        let partials = folderContents(directory.url).filter { $0.hasSuffix(".vidclipx-partial") }
        #expect(partials == [recovery.deletingLastPathComponent().lastPathComponent])
        #expect(try String(contentsOf: recovery, encoding: .utf8) == "recovery")
    }

    @Test func anotherExportSkipsCleanupLockBeforeTheCreatorTakesIt() async throws {
        let engine = ExportEngine(ffmpeg: try fakeFFmpeg("exit 0"))
        let first = job(destination: directory.url.appending(path: "first.mp4"))
        let second = job(destination: directory.url.appending(path: "second.mp4"))
        let folder = directory.url
        let result = try await engine.run(first, stagingCreated: { stagingDirectory in
            var locked: [URL] = []
            ExportEngine.removeAbandonedExports(in: folder) { directory in
                locked.append(directory)
                return -1
            }
            #expect(locked.isEmpty)
            let secondResult = try await engine.run(second)
            #expect(secondResult == second.destination)
            #expect(FileManager.default.fileExists(atPath: stagingDirectory.path))
        })
        #expect(result == first.destination)
        #expect(folderContents(folder).contains("first.mp4"))
        #expect(folderContents(folder).contains("second.mp4"))
        #expect(!folderContents(folder).contains { $0.hasSuffix(".vidclipx-partial") })
    }

    @Test(arguments: [false, true])
    func failedPassthroughStepOffersFullReencodeForTheSameJob(failJoin: Bool) async throws {
        let flag = failJoin ? "-f concat" : "-noautorotate"
        let ffmpeg = try fakeFFmpeg("""
        case " $* " in
          *" \(flag) "*) echo "Synthetic step failure" >&2; exit 1 ;;
        esac
        """)
        let engine = ExportEngine(ffmpeg: ffmpeg, ffprobe: try geometryProbe())
        let destination = directory.url.appending(path: "clip.mp4")
        try Data("approved".utf8).write(to: destination)
        let original = passthroughJob(destination: destination)
        let error = await #expect(throws: ExportError.self) { try await engine.run(original) }
        if case let .passthroughNeedsFallback(reason) = error {
            #expect(reason.contains(failJoin ? "join the segments" : "encode a video cut"))
            #expect(reason.contains("Synthetic step failure"))
        } else {
            Issue.record("Expected a passthrough fallback, got \(String(describing: error))")
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "approved")
        var reencode = original
        reencode.options = ExportOptions(mode: .h264)
        #expect(try await engine.run(reencode) == destination)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "partial")
        #expect(!folderContents(directory.url).contains { $0.hasSuffix(".vidclipx-partial") })
    }

    @Test func aPassthroughDiskWriteFailureDoesNotOfferAReencode() async throws {
        let ffmpeg = try fakeFFmpeg("echo 'Error writing trailer: No space left on device' >&2; exit 1")
        let engine = ExportEngine(ffmpeg: ffmpeg, ffprobe: try geometryProbe())
        let destination = directory.url.appending(path: "clip.mp4")
        await #expect(throws: ExportError.ffmpegFailed("Error writing trailer: No space left on device")) {
            try await engine.run(passthroughJob(destination: destination))
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    private func geometryProbe() throws -> URL {
        try shellScript("""
        case " $* " in
          *" stream=width,height:"*) echo '{"streams":[{"width":1920,"height":1080}]}' ;;
          *) exit 1 ;;
        esac
        """)
    }

    private func passthroughJob(destination: URL) -> ExportEngine.Job {
        var job = job(destination: destination)
        job.options.mode = .passthrough
        job.source.info.audio = nil
        job.source.info.video?.profile = "High"
        return job
    }

    private func gatedEncode() throws -> (engine: ExportEngine, ready: URL, release: URL) {
        let ready = directory.url.appending(path: "ready")
        let release = directory.url.appending(path: "release")
        let script = try fakeFFmpeg("""
        touch '\(ready.path)'
        until [ -f '\(release.path)' ]; do sleep 0.01; done
        """)
        return (ExportEngine(ffmpeg: script), ready, release)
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
