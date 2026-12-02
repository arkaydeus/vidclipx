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
    private(set) var paths: ToolPaths?
    private(set) var hasChecked = false
    private(set) var isBusy = false
    private(set) var configurationError: String?

    private let manager: ToolManager?

    init(root: URL = ToolManager.defaultRoot) {
        do {
            let manifest = try ToolManifest.bundled()
            manager = ToolManager(manifest: manifest, root: root)
            rows = manifest.tools.map { Row(spec: $0, state: .checking) }
        } catch {
            manager = nil
            configurationError = "The bundled tool manifest could not be read: \(error)"
        }
    }

    var allReady: Bool { paths != nil }
    var hasFailures: Bool {
        rows.contains { if case .failed = $0.state { true } else { false } }
    }
    var toolsFolder: URL { manager?.root ?? ToolManager.defaultRoot }

    /// Re-reads install state from disk. `deep` re-hashes every executable.
    func refresh(deep: Bool = false) async {
        guard let manager else { return }
        if deep { isBusy = true }
        defer { if deep { isBusy = false } }
        let statuses = await manager.statuses(deep: deep)
        for index in rows.indices {
            rows[index].state = switch statuses[rows[index].id] ?? .notInstalled {
            case .notInstalled: .missing
            case let .installed(tool): .installed(tool.executable)
            case let .invalid(reason): .invalid(reason)
            }
        }
        // A failed deep check must also take the app out of the "ready" state.
        paths = rows.allSatisfy(\.state.isInstalled) ? await manager.installedPaths() : nil
        hasChecked = true
    }

    /// Downloads every tool that is missing, invalid or failed.
    func installMissing() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        await withTaskGroup(of: Void.self) { group in
            for row in rows where !row.state.isInstalled {
                let force = if case .invalid = row.state { true } else { false }
                group.addTask { await self.install(row.id, force: force) }
            }
        }
        paths = await manager?.installedPaths()
    }

    func reinstall(_ id: ToolID) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        await install(id, force: true)
        paths = await manager?.installedPaths()
    }

    func revealToolsFolder() {
        try? FileManager.default.createDirectory(at: toolsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(toolsFolder)
    }

    private func install(_ id: ToolID, force: Bool) async {
        guard let manager else { return }
        setState(id, .installing(.downloading(bytes: 0, expected: nil)))
        do {
            let tool = try await manager.install(id, force: force) { [weak self] phase in
                Task { @MainActor in self?.updatePhase(id, phase) }
            }
            setState(id, .installed(tool.executable))
        } catch is CancellationError {
            setState(id, .missing)
        } catch {
            setState(id, .failed(error.localizedDescription))
        }
    }

    private func updatePhase(_ id: ToolID, _ phase: InstallPhase) {
        // Progress callbacks can land after the install finished; ignore those.
        guard let index = rows.firstIndex(where: { $0.id == id }),
              case .installing = rows[index].state, phase != .finished else { return }
        rows[index].state = .installing(phase)
    }

    private func setState(_ id: ToolID, _ state: State) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].state = state
    }
}
