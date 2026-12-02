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
    case unknownTool(ToolID)
    case checksumMismatch(ToolID, expected: String, actual: String)
    case missingInArchive(ToolID, path: String)
    case smokeTestFailed(ToolID, message: String)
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
    private var inFlight: [ToolID: Task<InstalledTool, any Error>] = [:]

    public init(manifest: ToolManifest, root: URL, fetcher: any FileFetcher = URLSessionFileFetcher()) {
        self.manifest = manifest
        self.root = root
        self.fetcher = fetcher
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
        if let existing = inFlight[id] { return try await existing.value }
        if !force, case let .installed(tool) = status(of: id) {
            progress(.finished)
            return tool
        }
        guard let spec = manifest[id] else { throw ToolInstallError.unknownTool(id) }

        let task = Task { try await performInstall(spec, progress: progress) }
        inFlight[id] = task
        defer { inFlight[id] = nil }
        let tool = try await task.value
        removeOtherVersions(of: spec)
        return tool
    }

    /// Installs every missing tool concurrently and returns their paths.
    public func installAll(
        progress: @escaping @Sendable (ToolID, InstallPhase) -> Void = { _, _ in }
    ) async throws -> ToolPaths {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for spec in manifest.tools {
                group.addTask { _ = try await self.install(spec.id) { progress(spec.id, $0) } }
            }
            try await group.waitForAll()
        }
        guard let paths = installedPaths() else { throw ToolInstallError.incompleteManifest }
        return paths
    }

    private nonisolated func installDirectory(for spec: ToolSpec) -> URL {
        root.appending(path: spec.id.rawValue, directoryHint: .isDirectory)
            .appending(path: spec.version, directoryHint: .isDirectory)
    }

    private nonisolated func performInstall(
        _ spec: ToolSpec,
        progress: @escaping @Sendable (InstallPhase) -> Void
    ) async throws -> InstalledTool {
        let fm = FileManager.default
        let staging = root.appending(path: ".staging", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        // 1. Download.
        let download = staging.appending(path: "download")
        progress(.downloading(bytes: 0, expected: nil))
        let lastReported = Mutex<Int64>(0)
        try await fetcher.download(from: spec.url, to: download) { bytes, expected in
            // Report roughly every 0.5% (min 256 KiB) rather than on every chunk.
            let step = max((expected ?? 0) / 200, 256 * 1024)
            let due = lastReported.withLock { last in
                guard bytes - last >= step || bytes == expected else { return false }
                last = bytes
                return true
            }
            if due { progress(.downloading(bytes: bytes, expected: expected)) }
        }
        try Task.checkCancellation()

        // 2. Verify the pinned checksum before touching the contents.
        progress(.verifying)
        let actual = try Checksum.sha256(of: download)
        guard actual == spec.sha256 else {
            throw ToolInstallError.checksumMismatch(spec.id, expected: spec.sha256, actual: actual)
        }

        // 3. Extract.
        let source: URL
        switch spec.archive {
        case .none:
            source = download
        case .zip:
            progress(.extracting)
            let extracted = staging.appending(path: "extracted", directoryHint: .isDirectory)
            _ = try await ProcessRunner.run(
                Command(URL(filePath: "/usr/bin/ditto"), ["-x", "-k", download.path, extracted.path])
            )
            source = extracted.appending(path: spec.pathInArchive)
            guard source.standardizedFileURL.path.hasPrefix(extracted.standardizedFileURL.path),
                  fm.fileExists(atPath: source.path) else {
                throw ToolInstallError.missingInArchive(spec.id, path: spec.pathInArchive)
            }
        }

        let payload = staging.appending(path: "payload", directoryHint: .isDirectory)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        let executable = payload.appending(path: spec.executable)
        try fm.moveItem(at: source, to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        removexattr(executable.path, "com.apple.quarantine", 0)

        // 4. Smoke test: the binary must launch and exit cleanly.
        progress(.testing)
        do {
            _ = try await ProcessRunner.run(Command(executable, spec.versionArguments), timeout: .seconds(60))
        } catch let error as ProcessRunnerError {
            throw ToolInstallError.smokeTestFailed(spec.id, message: error.description)
        }

        // 5. Record and move into place.
        let marker = InstallMarker(
            toolID: spec.id, version: spec.version, sourceURL: spec.url,
            sourceSHA256: spec.sha256, executableSHA256: try Checksum.sha256(of: executable),
            installedAt: .now
        )
        try marker.write(to: payload)

        let destination = installDirectory(for: spec)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: payload, to: destination)
        progress(.finished)
        return InstalledTool(spec: spec, executable: destination.appending(path: spec.executable))
    }

    /// Deletes installed versions of a tool other than the pinned one.
    private func removeOtherVersions(of spec: ToolSpec) {
        let toolDirectory = root.appending(path: spec.id.rawValue, directoryHint: .isDirectory)
        let fm = FileManager.default
        guard let versions = try? fm.contentsOfDirectory(atPath: toolDirectory.path) else { return }
        for version in versions where version != spec.version {
            try? fm.removeItem(at: toolDirectory.appending(path: version))
        }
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
