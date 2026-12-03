import Darwin
import Foundation

/// A saved edit of one source (spec §4.8): a versioned JSON document holding a reference to the
/// source file, the edit (ranges, gains, fades) and the export settings.
///
/// Explicit `.vidclipx` saves and the hidden per-source autosave use the same format.
public struct Project: Sendable, Hashable, Codable {
    /// Bump when the format changes in a way older apps can't read.
    public static let currentSchemaVersion = 1
    public static let fileExtension = "vidclipx"
    /// The exported type declared in the app's Info.plist.
    public static let typeIdentifier = "com.arktech.vidclipx.project"

    public var schemaVersion: Int
    public var source: ProjectSource
    public var edit: EditModel
    public var export: ExportOptions

    public init(source: ProjectSource, edit: EditModel, export: ExportOptions) {
        schemaVersion = Self.currentSchemaVersion
        self.source = source
        self.edit = edit
        self.export = export
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, source, edit, export
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion <= Self.currentSchemaVersion else {
            throw ProjectError.newerVersion(schemaVersion)
        }
        guard schemaVersion >= 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion, in: container, debugDescription: "Unknown project version \(schemaVersion)"
            )
        }
        source = try container.decode(ProjectSource.self, forKey: .source)
        edit = try container.decode(EditModel.self, forKey: .edit)
        export = try container.decode(ExportOptions.self, forKey: .export)
    }

    // MARK: Files

    /// Pretty-printed JSON with sorted keys, so saved projects diff cleanly.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> Project {
        do {
            return try JSONDecoder().decode(Project.self, from: data)
        } catch let error as ProjectError {
            throw error
        } catch {
            throw ProjectError.unreadable(Self.describe(error))
        }
    }

    public static func read(from url: URL) throws -> Project {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ProjectError.unreadable(error.localizedDescription)
        }
        return try decode(data)
    }

    /// Writes atomically: a crash never leaves a half-written project.
    public func write(to url: URL) throws {
        try encoded().write(to: url, options: .atomic)
    }

    private static func describe(_ error: any Error) -> String {
        switch error {
        case let DecodingError.dataCorrupted(context),
             let DecodingError.keyNotFound(_, context),
             let DecodingError.typeMismatch(_, context),
             let DecodingError.valueNotFound(_, context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "\(context.debugDescription) (\(path))"
        default:
            return error.localizedDescription
        }
    }
}

public enum ProjectError: Error, Sendable, Hashable, LocalizedError {
    /// Written by a newer VidClipX.
    case newerVersion(Int)
    /// Not a VidClipX project, or damaged.
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case let .newerVersion(version):
            "This project was saved by a newer version of VidClipX (project format \(version)). Update VidClipX to open it."
        case let .unreadable(reason):
            "The file isn’t a VidClipX project or is damaged. \(reason)"
        }
    }
}

/// A file's modification time, to the nanosecond.
public struct FileTimestamp: Sendable, Hashable, Codable {
    public var seconds: Int64
    public var nanoseconds: Int64

    public init(seconds: Int64, nanoseconds: Int64) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }
}

/// Where a project's source is: bookmark data (no security scope; the app isn't sandboxed) that
/// follows moves and renames on the same volume, plus the absolute path, and the size and
/// modification time the edit was made against.
public struct ProjectSource: Sendable, Hashable, Codable {
    public var path: String
    public var bookmark: Data?
    public var size: Int64?
    public var modified: FileTimestamp?

    public init(path: String, bookmark: Data? = nil, size: Int64? = nil, modified: FileTimestamp? = nil) {
        self.path = path
        self.bookmark = bookmark
        self.size = size
        self.modified = modified
    }

    /// References `file` as it is now, with a bookmark.
    public init(file: URL) throws {
        self.init(fingerprint: try SourceFingerprint.of(file), includingBookmark: true)
    }

    /// References the file a fingerprint describes. Autosave needs only the path and timestamps.
    public init(fingerprint: SourceFingerprint, includingBookmark: Bool = false) {
        self.init(
            path: fingerprint.path, size: fingerprint.size,
            modified: FileTimestamp(seconds: fingerprint.modifiedSeconds, nanoseconds: fingerprint.modifiedNanoseconds)
        )
        if includingBookmark {
            bookmark = try? URL(filePath: path).bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil
            )
        }
    }

    public var fileName: String { URL(filePath: path).lastPathComponent }

    /// Whether `fingerprint` has the recorded size and modification time.
    public func matches(_ fingerprint: SourceFingerprint) -> Bool {
        if let size, size != fingerprint.size { return false }
        if let modified,
           modified != FileTimestamp(seconds: fingerprint.modifiedSeconds, nanoseconds: fingerprint.modifiedNanoseconds) {
            return false
        }
        return true
    }

    /// Finds the source: the bookmark's target first (it follows moves), then the saved path.
    /// A candidate counts only when it is a regular file, outside the Trash, with the recorded
    /// size and modification time. Otherwise the user has to relink it.
    public func resolve() -> ProjectSourceResolution {
        var candidates: [(url: URL, stale: Bool)] = []
        if let bookmark {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale
            ) {
                candidates.append((url, stale))
            }
        }
        candidates.append((URL(filePath: path), false))

        var sawChangedFile = false
        for candidate in candidates {
            guard let fingerprint = try? SourceFingerprint.of(candidate.url),
                  !Self.isInTrash(fingerprint.path) else { continue }
            guard matches(fingerprint) else {
                sawChangedFile = true
                continue
            }
            let url = URL(filePath: fingerprint.path)
            return .found(url, needsUpdate: candidate.stale || fingerprint.path != path)
        }
        return .needsRelink(sawChangedFile ? .changed : .missing)
    }

    static func isInTrash(_ path: String) -> Bool {
        path.contains("/.Trash/") || path.contains("/.Trashes/")
    }
}

public enum ProjectSourceResolution: Sendable, Hashable {
    /// The source, and whether the saved reference should be rewritten (it moved, or the
    /// bookmark is stale).
    case found(URL, needsUpdate: Bool)
    case needsRelink(RelinkReason)
}

public enum RelinkReason: Sendable, Hashable {
    /// Neither the bookmark nor the path leads to a file.
    case missing
    /// A file is there, but its size or modification time differ from when the edit was saved.
    case changed
}

/// Default project file names.
public enum ProjectNaming {
    /// `<library>/Projects`.
    public static func projectsFolder(in library: URL) -> URL {
        library.appending(path: "Projects", directoryHint: .isDirectory)
    }

    /// `<title>.vidclipx`, with path separators replaced and the title shortened to fit.
    public static func suggestedFileName(title: String) -> String {
        let clip = ExportNaming.suggestedFileName(title: title, container: .mp4)
        let name = String(clip.dropLast(" (clip).mp4".count))
        return "\(name).\(Project.fileExtension)"
    }
}
