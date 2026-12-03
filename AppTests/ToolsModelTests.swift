import Foundation
import Synchronization
import Testing
import VidClipXCore
@testable import VidClipX

@MainActor
@Suite struct ToolsModelTests {
    @Test func startupKeepsSetupVisibleForAModifiedExecutable() async throws {
        let fixture = try Fixture()
        let paths = try await fixture.installAll()
        try fixture.tamper(with: paths.ytDlp)
        let model = fixture.model()
        #expect(!model.hasChecked)

        await model.refresh()

        #expect(model.hasChecked)
        #expect(model.paths == nil)
        #expect(model.canManageTools)
        guard case .invalid = model.state(of: .ytDlp) else {
            Issue.record("Expected startup to require repair")
            return
        }
        #expect(model.state(of: .deno) == .installed(paths.deno))
    }

    @Test func knownFailureBlocksReadinessThroughSettingsRefreshAndUnrelatedReinstall() async throws {
        let fixture = try Fixture()
        let paths = try await fixture.installAll()
        let model = fixture.model()
        await model.refresh()
        #expect(model.paths == paths)
        try fixture.tamper(with: paths.ytDlp)

        await model.refresh()  // Verify Checksums
        let invalid = model.state(of: .ytDlp)
        guard case .invalid = invalid else {
            Issue.record("Expected verification to require repair")
            return
        }
        #expect(!model.allReady)

        await model.refresh()  // Settings appearance
        #expect(model.state(of: .ytDlp) == invalid)
        #expect(model.paths == nil)

        await model.reinstall(.deno)
        #expect(model.state(of: .ytDlp) == invalid)
        #expect(model.state(of: .deno) == .installed(paths.deno))
        #expect(model.paths == nil)
    }

    @Test func retryReplacesCorruptBytesAfterFailedRepair() async throws {
        let fixture = try Fixture()
        let paths = try await fixture.installAll()
        let model = fixture.model()
        try fixture.tamper(with: paths.ytDlp)
        await model.refresh()
        let url = try #require(fixture.manifest[.ytDlp]?.url)
        fixture.fetcher.failNext(url)

        await model.installMissing()
        #expect(model.hasFailures)
        #expect(!model.allReady)
        #expect(fixture.fetcher.downloads(from: url) == 2)
        #expect(try Data(contentsOf: paths.ytDlp) == fixture.corruption)

        await model.installMissing()
        #expect(model.paths == paths)
        #expect(model.state(of: .ytDlp) == .installed(paths.ytDlp))
        #expect(fixture.fetcher.downloads(from: url) == 3)
        #expect(try Data(contentsOf: paths.ytDlp) == fixture.fetcher.payloads[url])
    }

    @Test func settingsAppearanceKeepsProgressAndLateUpdatesKeepInstalledState() async throws {
        let fixture = try Fixture()
        let model = fixture.model()
        await model.refresh()
        let url = try #require(fixture.manifest[.ytDlp]?.url)
        fixture.fetcher.setPaused(true, for: url)
        let install = Task { await model.installMissing() }
        defer {
            fixture.fetcher.setPaused(false, for: url)
            install.cancel()
        }
        try await #require(eventually { fixture.fetcher.downloads(from: url) == 1 })
        let downloading = ToolsModel.State.installing(.downloading(bytes: 0, expected: nil))
        #expect(model.state(of: .ytDlp) == downloading)

        await model.refresh()  // Settings appearance while installing
        #expect(model.state(of: .ytDlp) == downloading)
        let expected = ToolsModel.State.installing(.downloading(bytes: 256 * 1024, expected: 512 * 1024))
        fixture.fetcher.emitProgress(for: url, bytes: 256 * 1024, expected: 512 * 1024)
        try await #require(eventually { model.state(of: .ytDlp) == expected })
        #expect(!model.allReady)

        fixture.fetcher.setPaused(false, for: url)
        await install.value
        let paths = try #require(model.paths)
        fixture.fetcher.emitProgress(for: url, bytes: 512 * 1024, expected: 512 * 1024)
        await Task.yield()
        #expect(model.state(of: .ytDlp) == .installed(paths.ytDlp))
        #expect(model.paths == paths)
    }

    @Test func manifestErrorsFinishStartupAndDisableInstallation() async throws {
        let fixture = try Fixture()
        let loaders: [() throws -> ToolManifest] = [
            { throw CocoaError(.fileNoSuchFile) },
            { try ToolManifest.decode(Data("invalid manifest".utf8)) },
            { try ToolManifest(tools: []) },
        ]
        let url = try #require(fixture.manifest[.ytDlp]?.url)
        for loader in loaders {
            let model = fixture.model(loadManifest: loader)
            await model.refresh()
            #expect(model.hasChecked)
            #expect(!model.allReady)
            #expect(model.configurationError?.contains("manifest") == true)
            #expect(!model.canManageTools)
            await model.installMissing()
            await model.reinstall(.ytDlp)
        }
        #expect(fixture.fetcher.downloads(from: url) == 0)
    }

    // MARK: yt-dlp version override (spec §3)

    @Test func aCustomYtDlpIsVerifiedInstalledUsedAndKeptAcrossLaunches() async throws {
        let fixture = try Fixture()
        let pinned = try await fixture.installAll()
        let model = fixture.model()
        await model.refresh()
        #expect(model.paths == pinned)
        #expect(model.customYtDlp == nil)
        #expect(model.bundledYtDlp?.version == "1.0")

        await model.installCustomYtDlp(version: " \(Fixture.customVersion) ")
        #expect(model.customVersionState == .idle)
        let custom = try #require(model.customYtDlp)
        #expect(custom.version == Fixture.customVersion)
        #expect(custom.url == YtDlpRelease.releaseURL(version: Fixture.customVersion, file: YtDlpRelease.assetName))
        #expect(custom.sha256 == Checksum.sha256(of: fixture.customPayload))
        let customPath = fixture.root.appending(path: "yt-dlp/\(Fixture.customVersion)/yt-dlp")
        #expect(model.paths?.ytDlp.path == customPath.path)
        #expect(try Data(contentsOf: customPath) == fixture.customPayload)
        // The other tools, and the pinned yt-dlp on disk, are untouched.
        #expect(model.paths?.ffmpeg == pinned.ffmpeg)
        #expect(FileManager.default.fileExists(atPath: pinned.ytDlp.path))

        // A relaunch keeps using the custom version, without fetching the checksums again.
        let sums = YtDlpRelease.releaseURL(version: Fixture.customVersion, file: "SHA2-256SUMS")
        let relaunched = fixture.model()
        await relaunched.refresh()
        #expect(relaunched.customYtDlp?.version == Fixture.customVersion)
        #expect(relaunched.paths?.ytDlp.path == customPath.path)
        #expect(fixture.fetcher.dataRequests(from: sums) == 1)

        // Restore Default goes back to the bundled pin.
        await relaunched.restoreDefaultYtDlp()
        #expect(relaunched.customYtDlp == nil)
        #expect(relaunched.paths == pinned)
        let afterRestore = fixture.model()
        await afterRestore.refresh()
        #expect(afterRestore.paths == pinned)
        #expect(afterRestore.customYtDlp == nil)
    }

    @Test func enteringTheBundledVersionRestoresTheDefault() async throws {
        let fixture = try Fixture()
        let pinned = try await fixture.installAll()
        let model = fixture.model()
        await model.refresh()
        await model.installCustomYtDlp(version: Fixture.customVersion)
        #expect(model.customYtDlp != nil)
        await model.installCustomYtDlp(version: "1.0")
        #expect(model.customYtDlp == nil)
        #expect(model.paths == pinned)
    }

    @Test func mediaToolsRemainAvailableWhileChangingTheDownloader() async throws {
        let fixture = try Fixture()
        let pinned = try await fixture.installAll()
        let model = fixture.model()
        await model.refresh()
        let url = YtDlpRelease.releaseURL(version: Fixture.customVersion, file: YtDlpRelease.assetName)
        fixture.fetcher.setPaused(true, for: url)
        let install = Task { await model.installCustomYtDlp(version: Fixture.customVersion) }
        defer {
            fixture.fetcher.setPaused(false, for: url)
            install.cancel()
        }
        try await #require(eventually { fixture.fetcher.downloads(from: url) == 1 })
        #expect(model.paths == nil)
        #expect(model.customYtDlp == nil)
        #expect(model.mediaPaths?.ffmpeg == pinned.ffmpeg)
        #expect(model.mediaPaths?.ffprobe == pinned.ffprobe)
        #expect(ExportModel.managedRun(model)() != nil)
        let harness = try ProjectModelTests.Harness(canIngest: { EditorModel.managedIngest(model)() != nil })
        let source = try harness.editor.file("local.mp4")
        let project = try harness.writeProject("Local", source: source, edit: EditModel())
        harness.projects.openProject(at: project)
        try await #require(harness.editor.eventually { harness.projects.documentURL == project })
        fixture.fetcher.setPaused(false, for: url)
        await install.value
        #expect(model.customYtDlp?.version == Fixture.customVersion)
    }

    @Test(arguments: [false, true])
    func failedOrCancelledRestoreKeepsTheOverrideAcrossLaunches(cancel: Bool) async throws {
        let fixture = try Fixture()
        let pinned = try await fixture.installAll()
        let model = fixture.model()
        await model.refresh()
        await model.installCustomYtDlp(version: Fixture.customVersion)
        let custom = try #require(model.paths?.ytDlp)
        try FileManager.default.removeItem(at: pinned.ytDlp)
        let url = try #require(fixture.manifest[.ytDlp]?.url)
        if cancel {
            fixture.fetcher.setPaused(true, for: url)
        } else {
            fixture.fetcher.failNext(url)
        }
        let restore = Task { await model.restoreDefaultYtDlp() }
        defer {
            fixture.fetcher.setPaused(false, for: url)
            restore.cancel()
        }
        if cancel {
            try await #require(eventually { fixture.fetcher.downloads(from: url) == 2 })
            #expect(model.customYtDlp?.version == Fixture.customVersion)
            #expect(model.mediaPaths?.ffmpeg == pinned.ffmpeg)
            #expect(ExportModel.managedRun(model)() != nil)
            restore.cancel()
        }
        await restore.value
        if !cancel {
            guard case .failed = model.customVersionState else {
                Issue.record("Expected a visible restore failure")
                return
            }
        }
        #expect(model.paths?.ytDlp == custom)
        let relaunched = fixture.model()
        await relaunched.refresh()
        #expect(relaunched.customYtDlp?.version == Fixture.customVersion)
        #expect(relaunched.paths?.ytDlp == custom)
    }

    @Test func aCustomYtDlpThatFailsVerificationKeepsTheCurrentVersion() async throws {
        let fixture = try Fixture(customChecksum: String(repeating: "a", count: 64))
        let pinned = try await fixture.installAll()
        let model = fixture.model()
        await model.refresh()

        await model.installCustomYtDlp(version: Fixture.customVersion)
        guard case let .failed(message) = model.customVersionState else {
            Issue.record("Expected a verification failure, got \(model.customVersionState)")
            return
        }
        #expect(message.contains("failed verification"))
        #expect(model.customYtDlp == nil)
        #expect(model.paths == pinned)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "yt-dlp/\(Fixture.customVersion)").path))

        // Versions that aren't yt-dlp release names, or releases without the macOS asset, are refused.
        await model.installCustomYtDlp(version: "latest")
        #expect(model.customVersionState == .failed(YtDlpRelease.ResolveError.invalidVersion("latest").description))
        await model.installCustomYtDlp(version: "2026.01.01")
        guard case let .failed(missing) = model.customVersionState else {
            Issue.record("Expected a missing release, got \(model.customVersionState)")
            return
        }
        #expect(missing.contains("wasn’t found"))
        model.dismissCustomVersionError()
        #expect(model.customVersionState == .idle)
        #expect(model.paths == pinned)
    }

    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

@MainActor
private extension ToolsModel {
    func state(of id: ToolID) -> State? { rows.first { $0.id == id }?.state }
}

private final class Fixture {
    static let customVersion = "2026.12.01"

    let root: URL
    let manifest: ToolManifest
    let fetcher: FixtureFetcher
    let corruption = Data("#!/bin/sh\necho modified\n".utf8)
    let customPayload = Data("#!/bin/sh\necho custom yt-dlp\n".utf8)
    let suite = "VidClipXTests.tools.\(UUID().uuidString)"

    /// `customChecksum` is what the custom release's SHA2-256SUMS lists for `yt-dlp_macos`.
    init(customChecksum: String? = nil) throws {
        var payloads: [URL: Data] = [:]
        let sums = """
            \(String(repeating: "0", count: 64))  yt-dlp
            \(customChecksum ?? Checksum.sha256(of: customPayload))  yt-dlp_macos
            """
        payloads[YtDlpRelease.releaseURL(version: Self.customVersion, file: "SHA2-256SUMS")] = Data(sums.utf8)
        payloads[YtDlpRelease.releaseURL(version: Self.customVersion, file: YtDlpRelease.assetName)] = customPayload
        let specs = ToolID.allCases.map { id in
            let url = URL(string: "https://example.invalid/\(id.rawValue)")!
            let payload = Data("#!/bin/sh\necho \(id.rawValue)\n".utf8)
            payloads[url] = payload
            return ToolSpec(
                id: id, version: "1.0", url: url, sha256: Checksum.sha256(of: payload),
                archive: .none, pathInArchive: id.rawValue, executable: id.rawValue, versionArguments: []
            )
        }
        manifest = try ToolManifest(tools: specs)
        fetcher = FixtureFetcher(payloads: payloads)
        root = FileManager.default.temporaryDirectory.appending(path: "vidclipx-model-\(UUID().uuidString)")
    }

    @MainActor
    func model(loadManifest: (() throws -> ToolManifest)? = nil) -> ToolsModel {
        // Never the app's own defaults: a yt-dlp override saved there would leak in.
        ToolsModel(
            root: root, fetcher: fetcher, defaults: UserDefaults(suiteName: suite)!,
            loadManifest: loadManifest ?? { self.manifest }
        )
    }

    func installAll() async throws -> ToolPaths {
        try await ToolManager(manifest: manifest, root: root, fetcher: fetcher).installAll()
    }

    func tamper(with executable: URL) throws { try corruption.write(to: executable) }

    deinit {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

private final class FixtureFetcher: FileFetcher {
    typealias Progress = @Sendable (Int64, Int64?) -> Void

    private struct State {
        var downloads: [URL: Int] = [:]
        var dataRequests: [URL: Int] = [:]
        var progress: [URL: Progress] = [:]
        var failing: Set<URL> = []
        var paused: Set<URL> = []
    }

    let payloads: [URL: Data]
    private let state = Mutex(State())

    init(payloads: [URL: Data]) { self.payloads = payloads }

    func failNext(_ url: URL) { state.withLock { _ = $0.failing.insert(url) } }

    func setPaused(_ paused: Bool, for url: URL) {
        state.withLock {
            if paused { $0.paused.insert(url) } else { $0.paused.remove(url) }
        }
    }

    func downloads(from url: URL) -> Int { state.withLock { $0.downloads[url, default: 0] } }

    func dataRequests(from url: URL) -> Int { state.withLock { $0.dataRequests[url, default: 0] } }

    func emitProgress(for url: URL, bytes: Int64, expected: Int64) {
        let progress = state.withLock { $0.progress[url] }
        progress?(bytes, expected)
    }

    func download(from url: URL, to destination: URL, progress: @escaping Progress) async throws {
        let fails = state.withLock {
            $0.downloads[url, default: 0] += 1
            $0.progress[url] = progress
            return $0.failing.remove(url) != nil
        }
        if fails { throw FileFetcherError.httpStatus(503, url) }
        while state.withLock({ $0.paused.contains(url) }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await data(from: url).write(to: destination)
    }

    func data(from url: URL) async throws -> Data {
        state.withLock { $0.dataRequests[url, default: 0] += 1 }
        guard let payload = payloads[url] else { throw FileFetcherError.httpStatus(404, url) }
        return payload
    }
}
