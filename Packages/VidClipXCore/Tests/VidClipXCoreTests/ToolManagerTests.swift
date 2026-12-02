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
        manifest = ToolManifest(tools: [])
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
        manifest = manifest[id] == nil ? ToolManifest(tools: manifest.tools + [spec]) : manifest.replacing(spec)
    }

    func manager(manifest: ToolManifest? = nil, fetcher: LocalFetcher? = nil) -> ToolManager {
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
        fixture.manifest = fixture.manifest.replacing(spec)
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

    @Test func newPinReplacesOldVersion() async throws {
        var fixture = try await Fixture()
        _ = try await fixture.manager().install(.ytDlp)
        #expect(FileManager.default.fileExists(atPath: fixture.root.appending(path: "yt-dlp/1.0").path))

        try await fixture.add(.ytDlp, version: "2.0", archive: .none)
        let manager = fixture.manager()
        #expect(await manager.status(of: .ytDlp) == .notInstalled)
        let tool = try await manager.install(.ytDlp)

        #expect(try await ProcessRunner.run(Command(tool.executable)).stdoutLines == ["yt-dlp 2.0"])
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "yt-dlp/1.0").path))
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
        _ = try await manager.install(.deno, force: true)
        guard case .installed = await manager.status(of: .deno, deep: true) else {
            Issue.record("reinstall should repair"); return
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
