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
    let root: URL
    let manifest: ToolManifest
    let fetcher: FixtureFetcher
    let corruption = Data("#!/bin/sh\necho modified\n".utf8)

    init() throws {
        var payloads: [URL: Data] = [:]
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
        ToolsModel(root: root, fetcher: fetcher, loadManifest: loadManifest ?? { self.manifest })
    }

    func installAll() async throws -> ToolPaths {
        try await ToolManager(manifest: manifest, root: root, fetcher: fetcher).installAll()
    }

    func tamper(with executable: URL) throws { try corruption.write(to: executable) }

    deinit { try? FileManager.default.removeItem(at: root) }
}

private final class FixtureFetcher: FileFetcher {
    typealias Progress = @Sendable (Int64, Int64?) -> Void

    private struct State {
        var downloads: [URL: Int] = [:]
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
        guard let payload = payloads[url] else { throw FileFetcherError.httpStatus(404, url) }
        return payload
    }
}
