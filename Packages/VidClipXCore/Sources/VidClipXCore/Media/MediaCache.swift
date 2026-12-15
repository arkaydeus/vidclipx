import CryptoKit
import Darwin
import Foundation

/// Identifies one version of a source file using its resolved path, file identity, size and
/// modification time. A change to any of these produces a different cache key, so derived files
/// are regenerated. ctime is recorded but ignored: it also changes for permissions and extended
/// attributes, which leave the content alone.
public struct SourceFingerprint: Sendable, Hashable, Codable {
    public var path: String
    public var size: Int64
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: Int64
    public var device: Int32?
    public var inode: UInt64?
    public var changedSeconds: Int64?
    public var changedNanoseconds: Int64?

    public init(path: String, size: Int64, modifiedSeconds: Int64, modifiedNanoseconds: Int64) {
        self.path = path
        self.size = size
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
    }

    /// Reads the file's current size and mtime. Symlinks in the path are resolved.
    public static func of(_ url: URL) throws -> SourceFingerprint {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        var info = stat()
        guard stat(path, &info) == 0 else {
            throw IngestError.sourceUnreadable(path: path, reason: String(cString: strerror(errno)))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw IngestError.sourceUnreadable(path: path, reason: "It isn’t a regular file.")
        }
        var fingerprint = SourceFingerprint(
            path: path, size: Int64(info.st_size),
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec)
        )
        fingerprint.device = info.st_dev
        fingerprint.inode = info.st_ino
        fingerprint.changedSeconds = Int64(info.st_ctimespec.tv_sec)
        fingerprint.changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        return fingerprint
    }

    /// Source checks and cache lookups ignore ctime, which also changes for permissions and
    /// extended attributes.
    public func isSameContent(as other: SourceFingerprint) -> Bool {
        path == other.path && device == other.device && inode == other.inode && size == other.size
            && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }

    /// A missing or unreadable source also fails the check.
    public func matchesFile(at url: URL) -> Bool {
        guard let current = try? Self.of(url) else { return false }
        return isSameContent(as: current)
    }

    /// `<path hash>-<version hash>`. The path part groups every cached version of one file,
    /// so older versions can be removed when the file changes.
    public var cacheKey: String {
        let version = "\(MediaCache.formatVersion)\0\(path)\0\(size)\0\(modifiedSeconds).\(modifiedNanoseconds)"
        let identity = "\(device ?? 0):\(inode ?? 0)"
        return "\(Self.hash(path))-\(Self.hash(version + "\0" + identity))"
    }

    var pathKey: String { Self.hash(path) }

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Derived files for sources: previews (remux or proxy), the ingest record (probe and
/// keyframe index), waveform peaks and filmstrip thumbnails, in `~/Library/Caches/VidClipX/media`.
public struct MediaCache: Sendable, Hashable {
    /// Bump when the layout, contents or input policy for cached files changes.
    /// 5: the cache key no longer includes ctime.
    public static let formatVersion = 5

    public var root: URL

    public init(root: URL = MediaCache.defaultRoot) {
        self.root = root
    }

    /// `~/Library/Caches/VidClipX/media`
    public static var defaultRoot: URL {
        URL.cachesDirectory
            .appending(path: "VidClipX", directoryHint: .isDirectory)
            .appending(path: "media", directoryHint: .isDirectory)
    }

    public func entry(for fingerprint: SourceFingerprint) -> MediaCacheEntry {
        MediaCacheEntry(directory: root.appending(path: fingerprint.cacheKey, directoryHint: .isDirectory))
    }

    /// Removes cached versions of the same path whose key no longer matches (the file changed).
    /// `keeping` names entries another ingest is still writing.
    public func removeStaleVersions(of fingerprint: SourceFingerprint, keeping: Set<String> = []) {
        let current = fingerprint.cacheKey
        let prefix = fingerprint.pathKey + "-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(prefix) && name != current && !keeping.contains(name) {
            try? FileManager.default.removeItem(at: root.appending(path: name, directoryHint: .isDirectory))
        }
    }
}

/// The cache directory for one version of one source.
public struct MediaCacheEntry: Sendable, Hashable {
    public var directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The ingest record: fingerprint, probe, plan and keyframe index.
    public var recordURL: URL { directory.appending(path: "ingest.json") }
    /// The remuxed MP4 or H.264 proxy, when the plan needs one.
    public var previewURL: URL { directory.appending(path: "preview.mp4") }
    public var waveformURL: URL { directory.appending(path: "waveform.peaks") }
    public var thumbnailsDirectory: URL { directory.appending(path: "thumbnails", directoryHint: .isDirectory) }

    public func create() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func createForIngest() throws {
        do { try create() } catch {
            throw IngestError.cacheWriteFailed(path: directory.path, reason: error.localizedDescription)
        }
    }

    /// A unique file beside `final`, renamed over it once complete.
    func partialURL(for final: URL) -> URL {
        final.deletingLastPathComponent()
            .appending(path: ".\(final.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).partial.\(final.pathExtension)")
    }
}

/// The ingest record saved in the cache, so reopening an unchanged source skips ffprobe.
public struct IngestRecord: Sendable, Hashable, Codable {
    public var formatVersion: Int
    public var fingerprint: SourceFingerprint
    public var info: MediaInfo
    public var plan: IngestPlan
    public var keyframes: KeyframeIndex
    public var previewTiming: PreviewTiming?

    public init(
        fingerprint: SourceFingerprint, info: MediaInfo, plan: IngestPlan, keyframes: KeyframeIndex,
        previewTiming: PreviewTiming? = nil
    ) {
        formatVersion = MediaCache.formatVersion
        self.fingerprint = fingerprint
        self.info = info
        self.plan = plan
        self.keyframes = keyframes
        self.previewTiming = previewTiming
    }

    static func read(from url: URL) -> IngestRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(IngestRecord.self, from: data)
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Moves `source` over `destination`, replacing it atomically.
func replaceAtomically(_ destination: URL, with source: URL) throws {
    guard rename(source.path, destination.path) == 0 else {
        let reason = String(cString: strerror(errno))
        try? FileManager.default.removeItem(at: source)
        throw IngestError.cacheWriteFailed(path: destination.path, reason: reason)
    }
}
