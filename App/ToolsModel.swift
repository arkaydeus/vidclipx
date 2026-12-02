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

    private(set) var rows: [Row] = []
    private(set) var hasChecked = false
    private(set) var isBusy = false
    private(set) var configurationError: String?

    private let manager: ToolManager?

    init(
        root: URL = ToolManager.defaultRoot, fetcher: any FileFetcher = URLSessionFileFetcher(),
        loadManifest: () throws -> ToolManifest = ToolManifest.bundled
    ) {
        do {
            let manifest = try loadManifest()
            guard ToolID.allCases.allSatisfy({ manifest[$0] != nil }) else {
                throw ToolInstallError.incompleteManifest
            }
            manager = ToolManager(manifest: manifest, root: root, fetcher: fetcher)
            rows = manifest.tools.map { Row(spec: $0, state: .checking) }
        } catch {
            manager = nil
            configurationError = "The bundled tool manifest could not be read: \(error)"
            hasChecked = true
        }
    }

    var paths: ToolPaths? {
        func path(_ id: ToolID) -> URL? {
            if case let .installed(url) = rows.first(where: { $0.id == id })?.state { url } else { nil }
        }
        guard let ytDlp = path(.ytDlp), let ffmpeg = path(.ffmpeg),
              let ffprobe = path(.ffprobe), let deno = path(.deno) else { return nil }
        return ToolPaths(ytDlp: ytDlp, ffmpeg: ffmpeg, ffprobe: ffprobe, deno: deno)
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

    func revealToolsFolder() {
        try? FileManager.default.createDirectory(at: toolsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(toolsFolder)
    }

    private func install(_ id: ToolID, force: Bool) async {
        guard let manager, let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let previous = rows[index].state
        rows[index].state = .installing(.downloading(bytes: 0, expected: nil))
        let (phases, progress) = AsyncStream.makeStream(of: InstallPhase.self)
        async let observing: Void = observe(phases, for: index)
        let outcome: State
        do {
            let tool = try await manager.install(id, force: force) { phase in
                progress.yield(phase)
            }
            outcome = .installed(tool.executable)
        } catch is CancellationError {
            outcome = previous
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        progress.finish()
        await observing
        rows[index].state = outcome
    }

    private func observe(_ phases: AsyncStream<InstallPhase>, for index: Int) async {
        for await phase in phases { rows[index].state = .installing(phase) }
    }
}
