import Foundation

/// The external tools VidClipX manages. Raw values match the ids in `tools.json`.
public enum ToolID: String, Codable, Sendable, CaseIterable, Identifiable {
    case ytDlp = "yt-dlp"
    case ffmpeg
    case ffprobe
    case deno

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ytDlp: "yt-dlp"
        case .ffmpeg: "FFmpeg"
        case .ffprobe: "FFprobe"
        case .deno: "Deno"
        }
    }
}

public enum ArchiveKind: String, Codable, Sendable {
    /// The download is the executable itself.
    case none
    /// A zip archive containing the executable at `pathInArchive`.
    case zip
}

/// A pinned, checksum-verified tool download.
public struct ToolSpec: Codable, Sendable, Hashable, Identifiable {
    public var id: ToolID
    public var version: String
    public var url: URL
    /// Lowercase hex SHA-256 of the downloaded file (the archive, for zips).
    public var sha256: String
    public var archive: ArchiveKind
    /// Path of the executable inside the archive (or the download's file name).
    public var pathInArchive: String
    /// File name of the installed executable.
    public var executable: String
    /// Arguments for a quick smoke test after install, e.g. `--version`.
    public var versionArguments: [String]

    public init(
        id: ToolID, version: String, url: URL, sha256: String, archive: ArchiveKind,
        pathInArchive: String, executable: String, versionArguments: [String]
    ) {
        self.id = id
        self.version = version
        self.url = url
        self.sha256 = sha256.lowercased()
        self.archive = archive
        self.pathInArchive = pathInArchive
        self.executable = executable
        self.versionArguments = versionArguments
    }
}

public struct ToolManifest: Codable, Sendable, Hashable {
    public var tools: [ToolSpec]

    public init(tools: [ToolSpec]) {
        self.tools = tools
    }

    public subscript(id: ToolID) -> ToolSpec? {
        tools.first { $0.id == id }
    }

    /// Returns a copy with `spec` replacing the entry for the same tool.
    public func replacing(_ spec: ToolSpec) -> ToolManifest {
        ToolManifest(tools: tools.map { $0.id == spec.id ? spec : $0 })
    }

    /// The manifest shipped inside the app.
    public static func bundled() throws -> ToolManifest {
        guard let url = Bundle.module.url(forResource: "tools", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try decode(Data(contentsOf: url))
    }

    public static func decode(_ data: Data) throws -> ToolManifest {
        let manifest = try JSONDecoder().decode(ToolManifest.self, from: data)
        try manifest.validate()
        return manifest
    }

    func validate() throws {
        for tool in tools {
            guard tool.sha256.count == 64, tool.sha256.allSatisfy(\.isHexDigit) else {
                throw ToolManifestError.invalidChecksum(tool.id)
            }
            guard tool.url.scheme == "https" || tool.url.isFileURL else {
                throw ToolManifestError.insecureURL(tool.id)
            }
            // These become path components on disk, so keep them simple.
            for component in [tool.version, tool.executable] where !Self.isSafePathComponent(component) {
                throw ToolManifestError.unsafePathComponent(tool.id, component)
            }
        }
        let ids = tools.map(\.id)
        guard Set(ids).count == ids.count else { throw ToolManifestError.duplicateTool }
    }

    static func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) }
    }
}

public enum ToolManifestError: Error, Sendable, Hashable {
    case invalidChecksum(ToolID)
    case insecureURL(ToolID)
    case unsafePathComponent(ToolID, String)
    case duplicateTool
}
