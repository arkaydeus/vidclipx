import Darwin
import Foundation
import Synchronization

/// Paths to the installed, verified tools. Pass these to every invocation; never use PATH.
public struct ToolPaths: Sendable, Hashable {
    public var ytDlp: URL
    public var ffmpeg: URL
    public var ffprobe: URL
    public var deno: URL

    public init(ytDlp: URL, ffmpeg: URL, ffprobe: URL, deno: URL) {
        self.ytDlp = ytDlp
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.deno = deno
    }
}

public struct InstalledTool: Sendable, Hashable {
    public var spec: ToolSpec
    public var executable: URL
}

public enum ToolStatus: Sendable, Hashable {
    case notInstalled
    case installed(InstalledTool)
    /// Present on disk but failed verification (and needs reinstalling).
    case invalid(reason: String)
}

public enum InstallPhase: Sendable, Hashable {
    case downloading(bytes: Int64, expected: Int64?)
    case verifying
    case extracting
    case testing
    case finished
}

public enum ToolInstallError: Error, Sendable, Hashable, CustomStringConvertible {
    public enum Stage: String, Sendable {
        case preparing, downloading, verifying, extracting, materializing, publishing
    }

    case unknownTool(ToolID)
    case checksumMismatch(ToolID, expected: String, actual: String)
    case missingInArchive(ToolID, path: String)
    case smokeTestFailed(ToolID, message: String)
    case ioFailed(ToolID, stage: Stage, message: String)
    case incompleteManifest

    public var description: String {
        switch self {
        case let .unknownTool(id):
            "\(id.displayName) is not in the tool manifest."
        case let .checksumMismatch(id, expected, actual):
            "\(id.displayName) download failed verification (expected SHA-256 \(expected), got \(actual))."
        case let .missingInArchive(id, path):
            "\(id.displayName) archive did not contain \(path)."
        case let .smokeTestFailed(id, message):
            "\(id.displayName) was downloaded but would not run: \(message)"
        case let .ioFailed(id, stage, message):
            "\(id.displayName) install failed during \(stage.rawValue): \(message)"
        case .incompleteManifest:
            "The tool manifest does not list every required tool."
        }
    }
}

/// Installs and locates the pinned external tools.
///
/// Layout: `<root>/<tool-id>/<version>/<executable>` plus a `.install.json` marker.
/// Installs are staged in `<root>/.staging` and moved into place only after the
/// checksum and a smoke test pass, so a half-finished install is never visible.
public actor ToolManager {
    public nonisolated let manifest: ToolManifest
    public nonisolated let root: URL
    private let fetcher: any FileFetcher
    private let publish: @Sendable (URL, URL) throws -> Void
    private var inFlight: [ToolID: InstallFlight] = [:]

    public init(manifest: ToolManifest, root: URL, fetcher: any FileFetcher = URLSessionFileFetcher()) {
        self.init(manifest: manifest, root: root, fetcher: fetcher, publish: Self.publishAtomically)
    }

    init(
        manifest: ToolManifest, root: URL, fetcher: any FileFetcher,
        publish: @escaping @Sendable (URL, URL) throws -> Void
    ) {
        self.manifest = manifest
        self.root = root
        self.fetcher = fetcher
        self.publish = publish
    }

    /// `~/Library/Application Support/VidClipX/tools`
    public static var defaultRoot: URL {
        URL.applicationSupportDirectory
            .appending(path: "VidClipX", directoryHint: .isDirectory)
            .appending(path: "tools", directoryHint: .isDirectory)
    }

    // MARK: Status

    /// Quick check: marker matches the pinned checksum and the executable exists.
    /// With `deep`, also re-hashes the executable against the hash recorded at install.
    public func status(of id: ToolID, deep: Bool = false) -> ToolStatus {
        guard let spec = manifest[id] else { return .invalid(reason: "Not in manifest") }
        let directory = installDirectory(for: spec)
        let executable = directory.appending(path: spec.executable)
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return .notInstalled }
        guard let marker = try? InstallMarker.read(from: directory) else {
            return .invalid(reason: "Install record is missing")
        }
        guard marker.sourceSHA256 == spec.sha256 else {
            return .invalid(reason: "Installed build does not match the pinned checksum")
        }
        guard fm.isExecutableFile(atPath: executable.path) else {
            return .invalid(reason: "Executable is missing")
        }
        if deep {
            guard let actual = try? Checksum.sha256(of: executable), actual == marker.executableSHA256 else {
                return .invalid(reason: "Executable was modified after install")
            }
        }
        return .installed(InstalledTool(spec: spec, executable: executable))
    }

    public func statuses(deep: Bool = false) -> [ToolID: ToolStatus] {
        Dictionary(uniqueKeysWithValues: manifest.tools.map { ($0.id, status(of: $0.id, deep: deep)) })
    }

    /// All tool paths, or `nil` if any tool is not installed.
    public func installedPaths() -> ToolPaths? {
        func path(_ id: ToolID) -> URL? {
            if case let .installed(tool) = status(of: id) { tool.executable } else { nil }
        }
        guard let ytDlp = path(.ytDlp), let ffmpeg = path(.ffmpeg),
              let ffprobe = path(.ffprobe), let deno = path(.deno) else { return nil }
        return ToolPaths(ytDlp: ytDlp, ffmpeg: ffmpeg, ffprobe: ffprobe, deno: deno)
    }

    // MARK: Install

    /// Installs a tool unless the pinned version is already installed (pass `force` to
    /// reinstall). Concurrent calls for the same tool share one install.
    public func install(
        _ id: ToolID,
        force: Bool = false,
        progress: @escaping @Sendable (InstallPhase) -> Void = { _ in }
    ) async throws -> InstalledTool {
        guard let spec = manifest[id] else { throw ToolInstallError.unknownTool(id) }
        while true {
            try Task.checkCancellation()
            let flight: InstallFlight
            if let existing = inFlight[id], !existing.isClosed {
                flight = existing
            } else {
                if !force, case let .installed(tool) = status(of: id, deep: true) {
                    try Task.checkCancellation()
                    progress(.finished)
                    return tool
                }
                flight = InstallFlight()
                inFlight[id] = flight
            }
            let waiter = UUID()
            let installed: InstalledTool? = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    flight.join(waiter, continuation: continuation, progress: progress) {
                        Task {
                            let result: Result<InstalledTool, any Error>
                            do {
                                result = .success(try await performInstall(spec, flight: flight))
                            } catch {
                                result = .failure(error)
                            }
                            if inFlight[id] === flight { inFlight[id] = nil }
                            flight.finish(result)
                        }
                    }
                }
            } onCancel: {
                flight.cancel(waiter)
            }
            try Task.checkCancellation()
            if let installed {
                progress(.finished)
                return installed
            }
        }
    }

    /// Installs every missing tool concurrently and returns their paths.
    public func installAll(
        progress: @escaping @Sendable (ToolID, InstallPhase) -> Void = { _, _ in }
    ) async throws -> ToolPaths {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for spec in manifest.tools {
                group.addTask { _ = try await self.install(spec.id) { progress(spec.id, $0) } }
            }
            for try await _ in group {}
        }
        try Task.checkCancellation()
        guard let paths = installedPaths() else { throw ToolInstallError.incompleteManifest }
        return paths
    }

    private nonisolated func installDirectory(for spec: ToolSpec) -> URL {
        root.appending(path: spec.id.rawValue, directoryHint: .isDirectory)
            .appending(path: spec.version, directoryHint: .isDirectory)
    }

    private nonisolated func performInstall(_ spec: ToolSpec, flight: InstallFlight) async throws -> InstalledTool {
        let fm = FileManager.default
        let staging = root.appending(path: ".staging", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var stage: ToolInstallError.Stage = .preparing
        do {
            try Task.checkCancellation()
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staging) }

            stage = .downloading
            let download = staging.appending(path: "download")
            flight.report(.downloading(bytes: 0, expected: nil))
            let lastReported = Mutex<Int64>(0)
            try await fetcher.download(from: spec.url, to: download) { bytes, expected in
                // Report roughly every 0.5% (min 256 KiB) rather than on every chunk.
                let step = max((expected ?? 0) / 200, 256 * 1024)
                let due = lastReported.withLock { last in
                    guard bytes - last >= step || bytes == expected else { return false }
                    last = bytes
                    return true
                }
                if due { flight.report(.downloading(bytes: bytes, expected: expected)) }
            }
            try Task.checkCancellation()

            stage = .verifying
            flight.report(.verifying)
            let actual = try Checksum.sha256(of: download)
            guard actual == spec.sha256 else {
                throw ToolInstallError.checksumMismatch(spec.id, expected: spec.sha256, actual: actual)
            }
            try Task.checkCancellation()

            stage = .extracting
            let source: URL
            switch spec.archive {
            case .none:
                source = download
            case .zip:
                flight.report(.extracting)
                let extracted = staging.appending(path: "extracted", directoryHint: .isDirectory)
                _ = try await ProcessRunner.run(
                    Command(URL(filePath: "/usr/bin/ditto"), ["-x", "-k", download.path, extracted.path])
                )
                source = try Self.archiveExecutable(for: spec, in: extracted)
            }
            try Task.checkCancellation()

            stage = .materializing
            let payload = staging.appending(path: "payload", directoryHint: .isDirectory)
            try fm.createDirectory(at: payload, withIntermediateDirectories: true)
            let executable = payload.appending(path: spec.executable)
            try fm.moveItem(at: source, to: executable)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            removexattr(executable.path, "com.apple.quarantine", 0)

            flight.report(.testing)
            try Task.checkCancellation()
            do {
                _ = try await ProcessRunner.run(Command(executable, spec.versionArguments), timeout: .seconds(60))
            } catch let error as ProcessRunnerError {
                throw ToolInstallError.smokeTestFailed(spec.id, message: error.description)
            }

            let marker = InstallMarker(
                toolID: spec.id, version: spec.version, sourceURL: spec.url,
                sourceSHA256: spec.sha256, executableSHA256: try Checksum.sha256(of: executable),
                installedAt: .now
            )
            try marker.write(to: payload)

            stage = .publishing
            let destination = installDirectory(for: spec)
            try flight.commit {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try publish(payload, destination)
            }
            return InstalledTool(spec: spec, executable: destination.appending(path: spec.executable))
        } catch let error as ToolInstallError {
            throw error
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            throw ToolInstallError.ioFailed(spec.id, stage: stage, message: error.localizedDescription)
        }
    }

    private static func archiveExecutable(for spec: ToolSpec, in root: URL) throws -> URL {
        let missing = ToolInstallError.missingInArchive(spec.id, path: spec.pathInArchive)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let rootValues = try? root.resourceValues(forKeys: keys),
              rootValues.isDirectory == true, rootValues.isSymbolicLink == false else { throw missing }

        var candidate = root
        let components = spec.pathInArchive.split(separator: "/")
        for (index, component) in components.enumerated() {
            let isLeaf = index == components.count - 1
            candidate = candidate.appending(path: String(component), directoryHint: isLeaf ? .notDirectory : .isDirectory)
            guard let values = try? candidate.resourceValues(forKeys: keys),
                  values.isSymbolicLink == false,
                  (isLeaf ? values.isRegularFile : values.isDirectory) == true else { throw missing }
        }
        let rootComponents = root.resolvingSymlinksInPath().pathComponents
        let resolved = candidate.resolvingSymlinksInPath().pathComponents
        guard resolved.count > rootComponents.count, resolved.starts(with: rootComponents) else { throw missing }
        return candidate
    }

    private static func publishAtomically(_ payload: URL, _ destination: URL) throws {
        // Both directories are under root. A swap leaves the old payload in staging for cleanup.
        if renamex_np(payload.path, destination.path, UInt32(RENAME_SWAP)) == 0 { return }
        var code = errno
        if code == ENOENT {
            if renamex_np(payload.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
            code = errno
            if code == EEXIST {
                // Another manager won the first-install race.
                if renamex_np(payload.path, destination.path, UInt32(RENAME_SWAP)) == 0 { return }
                code = errno
            }
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: destination.path])
    }
}

/// Shares installation work while giving each caller independent cancellation.
private final class InstallFlight: Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<InstalledTool?, any Error>
        let progress: @Sendable (InstallPhase) -> Void
    }

    private struct State {
        var waiters: [UUID: Waiter] = [:]
        var worker: Task<Void, Never>?
        var closed = false
    }

    private let state = Mutex(State())

    var isClosed: Bool { state.withLock { $0.closed } }

    func join(
        _ id: UUID, continuation: CheckedContinuation<InstalledTool?, any Error>,
        progress: @escaping @Sendable (InstallPhase) -> Void, start: () -> Task<Void, Never>
    ) {
        state.withLock { state in
            // The cancellation handler may have run before the waiter registered.
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else if state.closed {
                continuation.resume(returning: nil)
            } else {
                state.waiters[id] = Waiter(continuation: continuation, progress: progress)
                if state.worker == nil { state.worker = start() }
            }
        }
    }

    func cancel(_ id: UUID) {
        let (waiter, worker) = state.withLock { state -> (Waiter?, Task<Void, Never>?) in
            guard let waiter = state.waiters.removeValue(forKey: id) else { return (nil, nil) }
            if state.waiters.isEmpty {
                state.closed = true
                defer { state.worker = nil }
                return (waiter, state.worker)
            }
            return (waiter, nil)
        }
        worker?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }

    func report(_ phase: InstallPhase) {
        let observers = state.withLock { $0.waiters.values.map(\.progress) }
        for observer in observers { observer(phase) }
    }

    func commit(_ publish: () throws -> Void) throws {
        // Serialize the commit with losing the last waiter.
        try state.withLock { state in
            guard !state.closed else { throw CancellationError() }
            try Task.checkCancellation()
            try publish()
        }
    }

    func finish(_ result: Result<InstalledTool, any Error>) {
        let waiters = state.withLock { state in
            defer { state.waiters.removeAll() }
            state.closed = true
            state.worker = nil
            return state.waiters.values.map(\.continuation)
        }
        for waiter in waiters { waiter.resume(with: result.map(Optional.some)) }
    }
}

/// Written next to each installed executable.
struct InstallMarker: Codable, Hashable {
    static let fileName = ".install.json"

    var toolID: ToolID
    var version: String
    var sourceURL: URL
    var sourceSHA256: String
    var executableSHA256: String
    var installedAt: Date

    static func read(from directory: URL) throws -> InstallMarker {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(InstallMarker.self, from: Data(contentsOf: directory.appending(path: fileName)))
    }

    func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: directory.appending(path: Self.fileName), options: .atomic)
    }
}
