import Foundation

/// Hidden per-source projects in `~/Library/Application Support/VidClipX/Autosave`, so reopening
/// a source restores its edit and export settings without an explicit save (spec §12).
///
/// Each source has one file, `<path hash>.vidclipx`, named with the same hash of the resolved path
/// that groups a source's cache entries. The project inside records the source's size and
/// modification time; an autosave for a different version of the file is ignored.
public struct AutosaveStore: Sendable, Hashable {
    public var root: URL

    public init(root: URL = AutosaveStore.defaultRoot) {
        self.root = root
    }

    /// `~/Library/Application Support/VidClipX/Autosave`
    public static var defaultRoot: URL {
        URL.applicationSupportDirectory
            .appending(path: "VidClipX", directoryHint: .isDirectory)
            .appending(path: "Autosave", directoryHint: .isDirectory)
    }

    public func url(for fingerprint: SourceFingerprint) -> URL {
        root.appending(path: "\(fingerprint.pathKey).\(Project.fileExtension)")
    }

    /// The autosaved project for this version of the source, if any.
    public func load(for fingerprint: SourceFingerprint) -> Project? {
        guard let project = try? Project.read(from: url(for: fingerprint)),
              project.source.path == fingerprint.path,
              project.source.matches(fingerprint) else { return nil }
        return project
    }

    public func save(edit: EditModel, export: ExportOptions, for fingerprint: SourceFingerprint) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Project(source: ProjectSource(fingerprint: fingerprint), edit: edit, export: export)
            .write(to: url(for: fingerprint))
    }

    public func remove(for fingerprint: SourceFingerprint) {
        try? FileManager.default.removeItem(at: url(for: fingerprint))
    }
}
