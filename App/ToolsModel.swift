import AppKit
import Observation
import VidClipXCore

/// UI state for the managed external tools (yt-dlp, ffmpeg, ffprobe, deno).
@MainActor
@Observable
final class ToolsModel {
    enum State: Equatable {
        case checking
        case missing
        case installing(InstallPhase)
        case installed(URL)
        case invalid(String)
        case failed(String)

        var isInstalled: Bool {
            if case .installed = self { true } else { false }
        }
    }

    struct Row: Identifiable {
        let spec: ToolSpec
        var state: State
        var id: ToolID { spec.id }
    }

    /// Installing a custom yt-dlp version (Settings → Tools).
    enum CustomVersionState: Equatable {
        case idle
        /// Fetching the release's `SHA2-256SUMS`.
        case resolving(String)
        case failed(String)
    }

    /// The custom yt-dlp version in use, saved as the resolved spec (version, URL and checksum).
    static let ytDlpOverrideKey = "YtDlpCustomVersion"

    private(set) var rows: [Row] = []
    private(set) var hasChecked = false
    private(set) var isBusy = false
    private(set) var configurationError: String?
    private(set) var customVersionState = CustomVersionState.idle

    private var manager: ToolManager?
    /// The pins shipped with the app.
    private let bundledManifest: ToolManifest?
    private let root: URL
    private let fetcher: any FileFetcher
    private let defaults: UserDefaults

    init(
        root: URL = ToolManager.defaultRoot, fetcher: any FileFetcher = URLSessionFileFetcher(),
        defaults: UserDefaults = .standard,
        loadManifest: () throws -> ToolManifest = ToolManifest.bundled
    ) {
        self.root = root
        self.fetcher = fetcher
        self.defaults = defaults
        do {
            let bundled = try loadManifest()
            guard ToolID.allCases.allSatisfy({ bundled[$0] != nil }) else {
                throw ToolInstallError.incompleteManifest
            }
            bundledManifest = bundled
            var manifest = bundled
            if let override = Self.savedOverride(in: defaults), let custom = try? bundled.replacing(override) {
                manifest = custom
            }
            manager = ToolManager(manifest: manifest, root: root, fetcher: fetcher)
            rows = manifest.tools.map { Row(spec: $0, state: .checking) }
        } catch {
            bundledManifest = nil
            manager = nil
            configurationError = "The bundled tool manifest could not be read: \(error)"
            hasChecked = true
        }
    }

    private static func savedOverride(in defaults: UserDefaults) -> ToolSpec? {
        guard let data = defaults.data(forKey: ytDlpOverrideKey),
              let spec = try? JSONDecoder().decode(ToolSpec.self, from: data), spec.id == .ytDlp,
              YtDlpRelease.isValidVersion(spec.version) else { return nil }
        return spec
    }

    private func installedPath(_ id: ToolID) -> URL? {
        if case let .installed(url) = rows.first(where: { $0.id == id })?.state { url } else { nil }
    }

    var mediaPaths: (ffmpeg: URL, ffprobe: URL)? {
        guard let ffmpeg = installedPath(.ffmpeg), let ffprobe = installedPath(.ffprobe) else { return nil }
        return (ffmpeg, ffprobe)
    }

    var paths: ToolPaths? {
        guard let ytDlp = installedPath(.ytDlp), let mediaPaths,
              let deno = installedPath(.deno) else { return nil }
        return ToolPaths(ytDlp: ytDlp, ffmpeg: mediaPaths.ffmpeg, ffprobe: mediaPaths.ffprobe, deno: deno)
    }

    var allReady: Bool { paths != nil }
    var canManageTools: Bool { hasChecked && !isBusy && configurationError == nil }
    var hasFailures: Bool {
        rows.contains { if case .failed = $0.state { true } else { false } }
    }
    var toolsFolder: URL { manager?.root ?? ToolManager.defaultRoot }

    /// Re-reads install state and verifies every executable before publishing paths.
    func refresh() async {
        guard let manager, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let statuses = await manager.statuses(deep: true)
        for index in rows.indices {
            rows[index].state = switch statuses[rows[index].id] ?? .notInstalled {
            case .notInstalled: .missing
            case let .installed(tool): .installed(tool.executable)
            case let .invalid(reason): .invalid(reason)
            }
        }
        hasChecked = true
    }

    /// Downloads every tool that is missing, invalid or failed.
    func installMissing() async {
        guard canManageTools else { return }
        isBusy = true
        defer { isBusy = false }
        await withTaskGroup(of: Void.self) { group in
            for row in rows where !row.state.isInstalled {
                let force = if case .invalid = row.state { true } else { false }
                group.addTask { await self.install(row.id, force: force) }
            }
        }
    }

    func reinstall(_ id: ToolID) async {
        guard canManageTools else { return }
        isBusy = true
        defer { isBusy = false }
        await install(id, force: true)
    }

    // MARK: yt-dlp version

    /// The pinned yt-dlp shipped with the app.
    var bundledYtDlp: ToolSpec? { bundledManifest?[.ytDlp] }

    /// The yt-dlp in use when it isn't the bundled pin.
    var customYtDlp: ToolSpec? {
        guard let spec = manager?.manifest[.ytDlp], spec != bundledYtDlp else { return nil }
        return spec
    }

    /// Installs a yt-dlp release in place of the pinned one (spec §3): its `yt-dlp_macos` is
    /// checked against the release's `SHA2-256SUMS`, installed beside the pinned version, and
    /// used for downloads from then on. Entering the bundled version restores the default.
    func installCustomYtDlp(version input: String) async {
        let version = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canManageTools, let bundledManifest, let base = bundledManifest[.ytDlp] else { return }
        if version == base.version {
            await restoreDefaultYtDlp()
            return
        }
        guard YtDlpRelease.isValidVersion(version) else {
            customVersionState = .failed(YtDlpRelease.ResolveError.invalidVersion(version).description)
            return
        }
        isBusy = true
        defer { isBusy = false }
        customVersionState = .resolving(version)
        let spec: ToolSpec
        let encodedSpec: Data
        let candidate: ToolManager
        do {
            spec = try await YtDlpRelease.spec(version: version, basedOn: base, fetcher: fetcher)
            encodedSpec = try JSONEncoder().encode(spec)
            candidate = ToolManager(manifest: try bundledManifest.replacing(spec), root: root, fetcher: fetcher)
        } catch {
            customVersionState = .failed(Self.describe(error, version: version))
            return
        }
        customVersionState = .idle
        guard let index = rows.firstIndex(where: { $0.id == .ytDlp }) else { return }
        let previous = rows[index]
        rows[index] = Row(spec: spec, state: .installing(.downloading(bytes: 0, expected: nil)))
        do {
            let tool = try await performInstall(.ytDlp, force: false, with: candidate)
            try Task.checkCancellation()
            manager = candidate
            rows[index] = Row(spec: spec, state: .installed(tool.executable))
            defaults.set(encodedSpec, forKey: Self.ytDlpOverrideKey)
        } catch {
            // Keep using the version that was working.
            rows[index] = previous
            if !(error is CancellationError) {
                customVersionState = .failed(Self.describe(error, version: version))
            }
        }
    }

    /// Goes back to the pinned yt-dlp, installing it again if it was removed.
    func restoreDefaultYtDlp() async {
        guard canManageTools, let bundledManifest, let base = bundledManifest[.ytDlp] else { return }
        isBusy = true
        defer { isBusy = false }
        customVersionState = .idle
        let pinned = ToolManager(manifest: bundledManifest, root: root, fetcher: fetcher)
        guard let index = rows.firstIndex(where: { $0.id == .ytDlp }) else { return }
        let previous = rows[index]
        rows[index] = Row(spec: base, state: .installing(.downloading(bytes: 0, expected: nil)))
        do {
            let tool = try await performInstall(.ytDlp, force: false, with: pinned)
            try Task.checkCancellation()
            manager = pinned
            rows[index].state = .installed(tool.executable)
            defaults.removeObject(forKey: Self.ytDlpOverrideKey)
        } catch {
            rows[index] = previous
            if !(error is CancellationError) {
                customVersionState = .failed(Self.describe(error, version: base.version))
            }
        }
    }

    func dismissCustomVersionError() { customVersionState = .idle }

    private static func describe(_ error: any Error, version: String) -> String {
        if let error = error as? YtDlpRelease.ResolveError { return error.description }
        if let error = error as? FileFetcherError, case .httpStatus(404, _) = error {
            return "yt-dlp \(version) wasn’t found. Check the version on github.com/yt-dlp/yt-dlp/releases."
        }
        return error.localizedDescription
    }

    func revealToolsFolder() {
        try? FileManager.default.createDirectory(at: toolsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(toolsFolder)
    }

    private func install(_ id: ToolID, force: Bool) async {
        guard let manager, let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let previous = rows[index].state
        rows[index].state = .installing(.downloading(bytes: 0, expected: nil))
        let outcome: State
        do {
            outcome = .installed(try await performInstall(id, force: force, with: manager).executable)
        } catch is CancellationError {
            outcome = previous
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        rows[index].state = outcome
    }

    /// Installs with `manager`, showing its progress in the tool's row.
    private func performInstall(_ id: ToolID, force: Bool, with manager: ToolManager) async throws -> InstalledTool {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { throw ToolInstallError.unknownTool(id) }
        let (phases, progress) = AsyncStream.makeStream(of: InstallPhase.self)
        async let observing: Void = observe(phases, for: index)
        do {
            let tool = try await manager.install(id, force: force) { phase in
                progress.yield(phase)
            }
            progress.finish()
            await observing
            return tool
        } catch {
            progress.finish()
            await observing
            throw error
        }
    }

    private func observe(_ phases: AsyncStream<InstallPhase>, for index: Int) async {
        for await phase in phases { rows[index].state = .installing(phase) }
    }
}
