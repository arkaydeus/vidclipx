import Darwin
import Foundation
import Synchronization
import Testing
@testable import VidClipXCore

/// Builds fake tools (shell scripts) and a manifest pointing at them.
private struct Fixture {
    let directory: TemporaryDirectory
    let root: URL
    var manifest: ToolManifest
    var files: [URL: URL] = [:]

    init() async throws {
        directory = try TemporaryDirectory()
        root = directory.url.appending(path: "tools", directoryHint: .isDirectory)
        manifest = try ToolManifest(tools: [])
        for id in ToolID.allCases {
            try await add(id, version: "1.0", archive: id == .ytDlp ? .none : .zip)
        }
    }

    /// Adds (or replaces) a tool whose script prints "<id> <version>" and exits with `exitCode`.
    mutating func add(_ id: ToolID, version: String, archive: ArchiveKind, exitCode: Int = 0) async throws {
        let source = directory.url.appending(path: "src-\(id.rawValue)-\(version)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let script = source.appending(path: "\(id.rawValue)-bin")
        try "#!/bin/sh\necho \(id.rawValue) \(version)\nexit \(exitCode)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        var download = script
        if archive == .zip {
            download = source.appending(path: "\(id.rawValue).zip")
            _ = try await ProcessRunner.run(Command(URL(filePath: "/usr/bin/ditto"), ["-c", "-k", script.path, download.path]))
        }
        let url = URL(string: "https://example.invalid/\(id.rawValue)/\(version)/\(download.lastPathComponent)")!
        files[url] = download
        let spec = ToolSpec(
            id: id, version: version, url: url, sha256: try Checksum.sha256(of: download), archive: archive,
            pathInArchive: script.lastPathComponent, executable: id.rawValue, versionArguments: ["--version"]
        )
        manifest = try manifest[id] == nil ? ToolManifest(tools: manifest.tools + [spec]) : manifest.replacing(spec)
    }

    func manager(manifest: ToolManifest? = nil, fetcher: (any FileFetcher)? = nil) -> ToolManager {
        ToolManager(manifest: manifest ?? self.manifest, root: root, fetcher: fetcher ?? LocalFetcher(files: files))
    }
}

@Suite struct ToolManagerTests {
    @Test func installsEveryToolAndReportsPaths() async throws {
        let fixture = try await Fixture()
        let manager = fixture.manager()
        #expect(await manager.installedPaths() == nil)
        #expect(await manager.status(of: .ffmpeg) == .notInstalled)

        let phases = Mutex<[ToolID: [InstallPhase]]>([:])
        let paths = try await manager.installAll { id, phase in phases.withLock { $0[id, default: []].append(phase) } }

        #expect(paths.ffmpeg == fixture.root.appending(path: "ffmpeg/1.0/ffmpeg"))
        let output = try await ProcessRunner.run(Command(paths.ytDlp))
        #expect(output.stdoutLines == ["yt-dlp 1.0"])
        for id in ToolID.allCases {
            guard case .installed = await manager.status(of: id, deep: true) else {
                Issue.record("\(id) not installed"); continue
            }
            let recorded = phases.withLock { $0[id] ?? [] }
            #expect(recorded.last == .finished)
            #expect(recorded.contains(.verifying) && recorded.contains(.testing))
        }
        // Staging is cleaned up.
        let staging = fixture.root.appending(path: ".staging")
        #expect((try? FileManager.default.contentsOfDirectory(atPath: staging.path))?.isEmpty ?? true)
    }

    @Test func rejectsChecksumMismatchAndInstallsNothing() async throws {
        var fixture = try await Fixture()
        var spec = try #require(fixture.manifest[.deno])
        spec.sha256 = String(repeating: "0", count: 64)
        fixture.manifest = try fixture.manifest.replacing(spec)
        let manager = fixture.manager()

        await #expect(throws: ToolInstallError.self) { try await manager.install(.deno) }
        #expect(await manager.status(of: .deno) == .notInstalled)
    }

    @Test func rejectsBinaryThatFailsSmokeTest() async throws {
        var fixture = try await Fixture()
        try await fixture.add(.ffprobe, version: "1.0", archive: .zip, exitCode: 1)
        let manager = fixture.manager()

        let error = await #expect(throws: ToolInstallError.self) { try await manager.install(.ffprobe) }
        guard case .smokeTestFailed(.ffprobe, _) = error else {
            Issue.record("unexpected error \(String(describing: error))"); return
        }
        #expect(await manager.status(of: .ffprobe) == .notInstalled)
    }

    @Test func concurrentInstallsShareOneDownload() async throws {
        let fixture = try await Fixture()
        let fetcher = LocalFetcher(files: fixture.files)
        let manager = fixture.manager(fetcher: fetcher)

        async let a = manager.install(.ffmpeg)
        async let b = manager.install(.ffmpeg)
        let (first, second) = try await (a, b)
        #expect(first == second)
        #expect(fetcher.downloadedURLs.count == 1)

        // Already installed: no further download.
        _ = try await manager.install(.ffmpeg)
        #expect(fetcher.downloadedURLs.count == 1)
    }

    @Test func deepVerificationDetectsTampering() async throws {
        let fixture = try await Fixture()
        let manager = fixture.manager()
        let tool = try await manager.install(.deno)
        try "#!/bin/sh\necho evil\n".write(to: tool.executable, atomically: false, encoding: .utf8)

        guard case .installed = await manager.status(of: .deno) else {
            Issue.record("quick check should still pass"); return
        }
        guard case .invalid = await manager.status(of: .deno, deep: true) else {
            Issue.record("deep check should fail"); return
        }
        _ = try await manager.install(.deno)
        guard case .installed = await manager.status(of: .deno, deep: true) else {
            Issue.record("reinstall should repair"); return
        }
    }

    @Test func installsWithUppercaseChecksumFromJSON() async throws {
        let fixture = try await Fixture()
        let spec = try #require(fixture.manifest[.ytDlp])
        let encoded = try JSONEncoder().encode(fixture.manifest)
        let json = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: spec.sha256, with: spec.sha256.uppercased())
        let manifest = try JSONDecoder().decode(ToolManifest.self, from: Data(json.utf8))
        #expect(manifest[.ytDlp]?.sha256 == spec.sha256)
        let tool = try await fixture.manager(manifest: manifest).install(.ytDlp)
        #expect(FileManager.default.isExecutableFile(atPath: tool.executable.path))
    }

    @Test(arguments: ["missing", "link", "linked-directory/tool", "directory"])
    func rejectsMissingAndNonRegularArchiveMembers(path: String) async throws {
        let fixture = try await Fixture()
        let directory = fixture.directory.url.appending(path: "archive")
        let outside = fixture.directory.url.appending(path: "extracted-evil")
        let fm = FileManager.default
        try fm.createDirectory(at: directory.appending(path: "directory"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let target = outside.appending(path: "tool")
        let script = "#!/bin/sh\nexit 0\n"
        try script.write(to: target, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: directory.appending(path: "link"), withDestinationURL: target)
        try fm.createSymbolicLink(at: directory.appending(path: "linked-directory"), withDestinationURL: outside)
        let zip = fixture.directory.url.appending(path: "fixture.zip")
        _ = try await ProcessRunner.run(
            Command(URL(filePath: "/usr/bin/zip"), ["-qry", zip.path, "."], currentDirectory: directory)
        )

        var spec = try #require(fixture.manifest[.deno])
        spec.sha256 = try Checksum.sha256(of: zip)
        spec.pathInArchive = path
        let manager = fixture.manager(
            manifest: try fixture.manifest.replacing(spec), fetcher: LocalFetcher(files: [spec.url: zip])
        )
        let phases = Mutex<[InstallPhase]>([])
        await #expect(throws: ToolInstallError.missingInArchive(.deno, path: path)) {
            try await manager.install(.deno) { phase in phases.withLock { $0.append(phase) } }
        }
        #expect(phases.withLock { !$0.contains(.testing) })
        #expect(await manager.status(of: .deno) == .notInstalled)
        #expect(try String(contentsOf: target, encoding: .utf8) == script)
    }

    @Test func downloadFailureIdentifiesTheToolAndStage() async throws {
        let fixture = try await Fixture()
        let manager = fixture.manager(fetcher: LocalFetcher())
        let error = await #expect(throws: ToolInstallError.self) { try await manager.install(.deno) }
        guard case let .ioFailed(.deno, .downloading, message) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(message.contains("HTTP 404"))
    }

    @Test func cancelsSoleWaiterAndCleansStaging() async throws {
        let fixture = try await Fixture()
        let cancelled = Mutex(false)
        let fetcher = LocalFetcher(files: fixture.files) { _, _ in
            do { try await Task.sleep(for: .seconds(6)) }
            catch {
                cancelled.withLock { $0 = true }
                throw error
            }
        }
        let manager = fixture.manager(fetcher: fetcher)
        let task = Task { try await manager.install(.ytDlp) }
        defer { task.cancel() }
        try await #require(eventually { fetcher.downloadedURLs.count == 1 })
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - started < .seconds(2))
        try await #require(eventually { cancelled.withLock { $0 } && fixture.stagingIsEmpty })
        #expect(await manager.status(of: .ytDlp) == .notInstalled)
    }

    @Test func cancellationStopsInProgressSmokeTestBeforePublication() async throws {
        let fixture = try await Fixture()
        var spec = try #require(fixture.manifest[.ytDlp])
        let pidFile = fixture.directory.url.appending(path: "smoke-test.pid")
        spec.versionArguments = [pidFile.path]
        let source = try #require(fixture.files[spec.url])
        let script = #"""
        #!/bin/sh
        echo "$$" > "$1"
        exec /bin/sleep 30
        """#
        try script.write(to: source, atomically: true, encoding: .utf8)
        spec.sha256 = try Checksum.sha256(of: source)
        let manager = fixture.manager(manifest: try fixture.manifest.replacing(spec))
        let task = Task { try await manager.install(.ytDlp) }
        defer { task.cancel() }
        try await #require(eventually {
            (try? Data(contentsOf: pidFile))?.isEmpty == false
        })
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(pid_t(text))
        #expect(kill(pid, 0) == 0)

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await #require(eventually { fixture.stagingIsEmpty && kill(pid, 0) == -1 && errno == ESRCH })
        #expect(await manager.status(of: .ytDlp) == .notInstalled)
    }

    @Test func cancellationLeavesJoinedInstallAndCompletionForOtherWaiter() async throws {
        let fixture = try await Fixture()
        let gate = ProgressGate()
        let fetcher = LocalFetcher(files: fixture.files) { _, progress in try await gate.wait(progress) }
        let manager = fixture.manager(fetcher: fetcher)
        let a = Mutex<[InstallPhase]>([])
        let b = Mutex<[InstallPhase]>([])
        let first = Task { try await manager.install(.ytDlp) { phase in a.withLock { $0.append(phase) } } }
        defer { first.cancel(); gate.release() }
        try await #require(eventually { a.withLock { $0.contains(where: Self.isDownloadProgress) } })
        let second = Task { try await manager.install(.ytDlp) { phase in b.withLock { $0.append(phase) } } }
        defer { second.cancel() }
        try await #require(eventually { b.withLock { $0.contains(where: Self.isDownloadProgress) } })
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        gate.release()
        _ = try await second.value
        #expect(fetcher.downloadedURLs.count == 1)
        #expect(a.withLock { !$0.contains(.finished) })
        #expect(b.withLock { $0.filter { $0 == .finished }.count } == 1)
    }

    @Test func installAllNotifiesWhenItJoinsDirectInstall() async throws {
        let fixture = try await Fixture()
        let spec = try #require(fixture.manifest[.ytDlp])
        let gate = ProgressGate()
        let fetcher = LocalFetcher(files: fixture.files) { url, progress in
            if url == spec.url { try await gate.wait(progress) }
        }
        let manager = fixture.manager(fetcher: fetcher)
        let direct = Mutex<[InstallPhase]>([])
        let all = Mutex<[InstallPhase]>([])
        let first = Task { try await manager.install(.ytDlp) { phase in direct.withLock { $0.append(phase) } } }
        defer { first.cancel(); gate.release() }
        try await #require(eventually { direct.withLock { $0.contains(where: Self.isDownloadProgress) } })
        let second = Task {
            try await manager.installAll { id, phase in
                if id == .ytDlp { all.withLock { $0.append(phase) } }
            }
        }
        defer { second.cancel() }
        try await #require(eventually { all.withLock { $0.contains(where: Self.isDownloadProgress) } })
        gate.release()
        #expect(try await first.value.executable == second.value.ytDlp)
        #expect(direct.withLock { $0.last } == .finished)
        #expect(all.withLock { $0.last } == .finished)
        #expect(fetcher.downloadedURLs.filter { $0 == spec.url }.count == 1)
    }

    @Test func installAllCancelsSlowSiblingWhenAnotherFails() async throws {
        let fixture = try await Fixture()
        let slow = try #require(fixture.manifest[.ytDlp]?.url)
        let failing = try #require(fixture.manifest[.deno]?.url)
        let started = Mutex(false)
        let cancelled = Mutex(false)
        let fetcher = LocalFetcher(files: fixture.files) { url, _ in
            if url == slow {
                started.withLock { $0 = true }
                do { try await Task.sleep(for: .seconds(6)) }
                catch {
                    cancelled.withLock { $0 = true }
                    throw error
                }
            } else if url == failing {
                _ = try await eventually { started.withLock { $0 } }
                throw FileFetcherError.httpStatus(503, url)
            }
        }
        let manager = fixture.manager(fetcher: fetcher)
        let error = await #expect(throws: ToolInstallError.self) { try await manager.installAll() }
        guard case .ioFailed(.deno, .downloading, _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        try await #require(eventually { cancelled.withLock { $0 } && fixture.stagingIsEmpty })
        #expect(await manager.status(of: .ytDlp) == .notInstalled)
    }

    @Test func failedReplacementPreservesTheInstalledExecutableAndMarker() async throws {
        let fixture = try await Fixture()
        let original = try await fixture.manager().install(.ytDlp)
        let marker = original.executable.deletingLastPathComponent().appending(path: InstallMarker.fileName)
        let originalMarker = try Data(contentsOf: marker)
        let manager = ToolManager(
            manifest: fixture.manifest, root: fixture.root, fetcher: LocalFetcher(files: fixture.files)
        ) { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        let error = await #expect(throws: ToolInstallError.self) { try await manager.install(.ytDlp, force: true) }
        guard case .ioFailed(.ytDlp, .publishing, _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(await manager.status(of: .ytDlp, deep: true) == .installed(original))
        #expect(try Data(contentsOf: marker) == originalMarker)
        #expect(fixture.stagingIsEmpty)
    }

    @Test func concurrentReadersSeeAnInstalledVersionThroughoutReplacement() async throws {
        let fixture = try await Fixture()
        let writer = fixture.manager()
        let reader = fixture.manager()
        let installed = try await writer.install(.ytDlp)
        let observations = Mutex(0)
        let faults = Mutex<[ToolStatus]>([])
        let observing = Task {
            while !Task.isCancelled {
                let status = await reader.status(of: .ytDlp, deep: true)
                observations.withLock { $0 += 1 }
                if status != .installed(installed) { faults.withLock { $0.append(status) } }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { observing.cancel() }
        for _ in 0..<5 { _ = try await writer.install(.ytDlp, force: true) }
        observing.cancel()
        await observing.value
        #expect(observations.withLock { $0 } > 5)
        #expect(faults.withLock { $0 }.isEmpty)
    }

    @Test func concurrentPinsAndUnmanagedSiblingsStayIntact() async throws {
        var fixture = try await Fixture()
        let firstPin = fixture.manifest
        try await fixture.add(.ytDlp, version: "2.0", archive: .none)
        let folder = fixture.root.appending(path: "yt-dlp")
        let stray = folder.appending(path: "notes.txt")
        let unmarked = folder.appending(path: "3.0")
        try FileManager.default.createDirectory(at: unmarked, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: stray)
        let firstManager = fixture.manager(manifest: firstPin)
        let secondManager = fixture.manager()
        async let first = firstManager.install(.ytDlp)
        async let second = secondManager.install(.ytDlp)
        let (one, two) = try await (first, second)
        #expect(try await ProcessRunner.run(Command(one.executable)).stdoutLines == ["yt-dlp 1.0"])
        #expect(try await ProcessRunner.run(Command(two.executable)).stdoutLines == ["yt-dlp 2.0"])
        #expect(try Data(contentsOf: stray) == Data("keep".utf8))
        #expect(FileManager.default.fileExists(atPath: unmarked.path))
    }

    private static func isDownloadProgress(_ phase: InstallPhase) -> Bool {
        if case let .downloading(bytes, _) = phase { bytes > 0 } else { false }
    }
}

private extension Fixture {
    var stagingIsEmpty: Bool {
        let staging = root.appending(path: ".staging")
        return (try? FileManager.default.contentsOfDirectory(atPath: staging.path))?.isEmpty ?? true
    }
}

private final class ProgressGate: Sendable {
    private let released = Mutex(false)

    func release() { released.withLock { $0 = true } }

    func wait(_ progress: @Sendable (Int64, Int64?) -> Void) async throws {
        var bytes: Int64 = 0
        while !released.withLock({ $0 }) {
            bytes += 256 * 1024
            progress(bytes, nil)
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Downloads the real pinned tools. Run with `VIDCLIPX_NETWORK_TESTS=1 swift test`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VIDCLIPX_NETWORK_TESTS"] == "1"))
struct PinnedToolsNetworkTests {
    @Test(.timeLimit(.minutes(10)))
    func pinnedManifestInstallsAndRuns() async throws {
        let directory = try TemporaryDirectory()
        let manifest = try ToolManifest.bundled()
        let manager = ToolManager(manifest: manifest, root: directory.url)
        let paths = try await manager.installAll()

        let ytDlp = try await ProcessRunner.run(Command(paths.ytDlp, ["--version"]))
        #expect(ytDlp.stdoutLines.first == manifest[.ytDlp]?.version)
        let ffmpeg = try await ProcessRunner.run(Command(paths.ffmpeg, ["-hide_banner", "-encoders"]))
        #expect(ffmpeg.stdout.contains("h264_videotoolbox"))
        #expect(ffmpeg.stdout.contains("hevc_videotoolbox"))
        let deno = try await ProcessRunner.run(Command(paths.deno, ["--version"]))
        #expect(deno.stdoutLines.first?.hasPrefix("deno \(manifest[.deno]!.version)") == true)
    }
}
