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
    public var sha256: String {
        didSet { sha256 = sha256.lowercased() }
    }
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

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(ToolID.self, forKey: .id),
            version: try values.decode(String.self, forKey: .version),
            url: try values.decode(URL.self, forKey: .url),
            sha256: try values.decode(String.self, forKey: .sha256),
            archive: try values.decode(ArchiveKind.self, forKey: .archive),
            pathInArchive: try values.decode(String.self, forKey: .pathInArchive),
            executable: try values.decode(String.self, forKey: .executable),
            versionArguments: try values.decode([String].self, forKey: .versionArguments)
        )
    }
}

public struct ToolManifest: Codable, Sendable, Hashable {
    public let tools: [ToolSpec]

    public init(tools: [ToolSpec]) throws {
        try Self.validate(tools)
        self.tools = tools
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(tools: values.decode([ToolSpec].self, forKey: .tools))
    }

    public subscript(id: ToolID) -> ToolSpec? {
        tools.first { $0.id == id }
    }

    /// Returns a copy with `spec` replacing the entry for the same tool.
    public func replacing(_ spec: ToolSpec) throws -> ToolManifest {
        try ToolManifest(tools: tools.map { $0.id == spec.id ? spec : $0 })
    }

    /// The manifest shipped inside the app.
    public static func bundled() throws -> ToolManifest {
        guard let url = Bundle.module.url(forResource: "tools", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try decode(Data(contentsOf: url))
    }

    public static func decode(_ data: Data) throws -> ToolManifest {
        try JSONDecoder().decode(ToolManifest.self, from: data)
    }

    private static func validate(_ tools: [ToolSpec]) throws {
        var ids: Set<ToolID> = []
        for tool in tools {
            guard ids.insert(tool.id).inserted else { throw ToolManifestError.duplicateTool }
            guard tool.sha256.utf8.count == 64,
                  tool.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw ToolManifestError.invalidChecksum(tool.id)
            }
            guard tool.url.scheme == "https" || tool.url.isFileURL else {
                throw ToolManifestError.insecureURL(tool.id)
            }
            // These become path components on disk, so keep them simple.
            for component in [tool.version, tool.executable] where !Self.isSafePathComponent(component) {
                throw ToolManifestError.unsafePathComponent(tool.id, component)
            }
            guard tool.executable.lowercased() != InstallMarker.fileName else {
                throw ToolManifestError.unsafePathComponent(tool.id, tool.executable)
            }
            if tool.archive == .zip {
                let components = tool.pathInArchive.split(separator: "/", omittingEmptySubsequences: false)
                guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                      !tool.pathInArchive.contains("\\"),
                      !tool.pathInArchive.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw ToolManifestError.unsafePathComponent(tool.id, tool.pathInArchive)
                }
            }
        }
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
