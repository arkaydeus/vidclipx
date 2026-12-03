import Foundation
import Testing
@testable import VidClipXCore

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }

/// `.vidclipx` projects (spec §4.8): encoding, schema versioning and finding the source.
@Suite struct ProjectTests {
    /// Two ranges with gains and fade overrides, a muted range, master gain and a non-default fade.
    static let edit: EditModel = {
        let rate = FrameRate(numerator: 30000, denominator: 1001)!
        let bounds = EditBounds(grid: FrameGrid(rate: rate, frameCount: 300), duration: t(10, 1))
        var edit = EditModel(defaultFade: t(1, 40))
        let first = edit.addRange(frames: 12, through: 90, in: bounds)!
        let second = edit.addRange(frames: 150, through: 299, in: bounds)!
        let third = edit.addRange(frames: 100, through: 120, in: bounds)!
        edit.setGain(Decibels(-6.5), ofRange: first)
        edit.setGain(.silence, ofRange: third)
        edit.setFade(.start, ofRange: first, to: t(1, 4))
        edit.setFade(.end, ofRange: second, to: .zero)
        edit.setMasterGain(Decibels(3))
        return edit
    }()

    static let export = ExportOptions(
        mode: .hevc, resolution: .p720, quality: .bitrate(kilobits: 5000),
        frameRate: .fixed(FrameRate(numerator: 24000, denominator: 1001)!), container: .mov
    )

    @Test func roundTripsExactlyThroughJSON() throws {
        let source = ProjectSource(
            path: "/Users/me/Movies/VidClipX/clip [abc].mp4", bookmark: Data([1, 2, 3]), size: 1234,
            modified: FileTimestamp(seconds: 1_790_000_000, nanoseconds: 123_456_789)
        )
        let project = Project(source: source, edit: Self.edit, export: Self.export)
        let data = try project.encoded()
        let decoded = try Project.decode(data)
        #expect(decoded == project)
        #expect(decoded.edit.ranges.map(\.id) == Self.edit.ranges.map(\.id))
        #expect(decoded.edit.ranges[1].gain == .silence)
        #expect(decoded.edit.defaultFade == t(1, 40))
        // Encoding is stable, so saving an unchanged project rewrites the same bytes.
        #expect(try decoded.encoded() == data)

        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["schemaVersion"] as? Int == Project.currentSchemaVersion)
        let sourceJSON = try #require(json["source"] as? [String: Any])
        #expect(sourceJSON["path"] as? String == source.path)
        #expect(sourceJSON["bookmark"] as? String == Data([1, 2, 3]).base64EncodedString())
        #expect(json["edit"] is [String: Any])
        #expect(json["export"] is [String: Any])
    }

    @Test func roundTripsEveryExportOption() throws {
        let source = ProjectSource(path: "/a.mp4")
        for mode in ExportMode.allCases {
            for quality in [ExportQuality.default, .bitrate(kilobits: 250)] {
                for frameRate in [ExportFrameRate.source, .fixed(ExportFrameRate.standard[6])] {
                    let options = ExportOptions(mode: mode, resolution: .p1440, quality: quality, frameRate: frameRate, container: .mp4)
                    let project = Project(source: source, edit: EditModel(), export: options)
                    #expect(try Project.decode(project.encoded()).export == options)
                }
            }
        }
    }

    @Test func refusesNewerAndDamagedProjects() throws {
        var json = try #require(JSONSerialization.jsonObject(with: Project(
            source: ProjectSource(path: "/a.mp4"), edit: EditModel(), export: .default
        ).encoded()) as? [String: Any])
        json["schemaVersion"] = Project.currentSchemaVersion + 1
        #expect(throws: ProjectError.newerVersion(Project.currentSchemaVersion + 1)) {
            try Project.decode(JSONSerialization.data(withJSONObject: json))
        }
        json["schemaVersion"] = nil
        #expect(throws: ProjectError.self) { try Project.decode(JSONSerialization.data(withJSONObject: json)) }
        #expect(throws: ProjectError.self) { try Project.decode(Data("not json".utf8)) }
        #expect(throws: ProjectError.self) { try Project.read(from: URL(filePath: "/nonexistent/x.vidclipx")) }

        // Overlapping ranges are rejected by the edit model, not silently merged.
        json["schemaVersion"] = 1
        var edit = try #require(json["edit"] as? [String: Any])
        let range: [String: Any] = [
            "id": UUID().uuidString, "start": ["value": 0, "timescale": 1], "end": ["value": 2, "timescale": 1],
            "gain": 0,
        ]
        var overlapping = range
        overlapping["id"] = UUID().uuidString
        edit["ranges"] = [range, overlapping]
        json["edit"] = edit
        #expect(throws: ProjectError.self) { try Project.decode(JSONSerialization.data(withJSONObject: json)) }
    }

    @Test func writesAndReadsFiles() throws {
        let directory = try TemporaryDirectory()
        let media = directory.url.appending(path: "clip.mp4")
        try Data("media".utf8).write(to: media)
        let project = Project(source: try ProjectSource(file: media), edit: Self.edit, export: Self.export)
        let file = directory.url.appending(path: "clip.vidclipx")
        try project.write(to: file)
        #expect(try Project.read(from: file) == project)
        #expect(project.source.bookmark != nil)
        #expect(project.source.size == 5)
        #expect(project.source.fileName == "clip.mp4")
    }

    @Test func suggestsAFileName() {
        #expect(ProjectNaming.suggestedFileName(title: "Cats: the movie / part 1") == "Cats- the movie - part 1.vidclipx")
        #expect(ProjectNaming.suggestedFileName(title: "  ") == "Untitled.vidclipx")
        #expect(ProjectNaming.projectsFolder(in: URL(filePath: "/Movies/VidClipX")).path == "/Movies/VidClipX/Projects")
    }
}

@Suite struct ProjectSourceResolutionTests {
    @Test func findsTheFileAtItsPath() throws {
        let directory = try TemporaryDirectory()
        let media = directory.url.appending(path: "clip.mp4")
        try Data("media".utf8).write(to: media)
        let source = try ProjectSource(file: media)
        #expect(source.resolve() == .found(URL(filePath: EditModelPath.canonical(media)), needsUpdate: false))

        // Without a bookmark the path alone is enough.
        var pathOnly = source
        pathOnly.bookmark = nil
        #expect(pathOnly.resolve() == .found(URL(filePath: EditModelPath.canonical(media)), needsUpdate: false))
    }

    @Test func followsAMoveThroughTheBookmark() throws {
        let directory = try TemporaryDirectory()
        let media = directory.url.appending(path: "clip.mp4")
        try Data("media".utf8).write(to: media)
        let source = try ProjectSource(file: media)
        let moved = directory.url.appending(path: "Moved", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let destination = moved.appending(path: "renamed.mp4")
        try FileManager.default.moveItem(at: media, to: destination)

        #expect(source.resolve() == .found(URL(filePath: EditModelPath.canonical(destination)), needsUpdate: true))
    }

    @Test func asksToRelinkWhenTheFileIsGone() throws {
        let directory = try TemporaryDirectory()
        let media = directory.url.appending(path: "clip.mp4")
        try Data("media".utf8).write(to: media)
        let source = try ProjectSource(file: media)
        // A copy elsewhere is a different file: the bookmark doesn't lead to it.
        try FileManager.default.copyItem(at: media, to: directory.url.appending(path: "copy.mp4"))
        try FileManager.default.removeItem(at: media)
        #expect(source.resolve() == .needsRelink(.missing))
    }

    @Test func asksToRelinkWhenTheFileChanged() throws {
        let directory = try TemporaryDirectory()
        let media = directory.url.appending(path: "clip.mp4")
        try Data("media".utf8).write(to: media)
        let source = try ProjectSource(file: media)
        try Data("different media".utf8).write(to: media)
        #expect(source.resolve() == .needsRelink(.changed))

        // Same size, different modification time.
        try Data("media".utf8).write(to: media)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: media.path)
        #expect(source.resolve() == .needsRelink(.changed))

        // A relinked reference describes the file as it is now.
        let relinked = try ProjectSource(file: media)
        #expect(relinked.resolve() == .found(URL(filePath: EditModelPath.canonical(media)), needsUpdate: false))
    }

    @Test func ignoresFilesInTheTrash() {
        #expect(ProjectSource.isInTrash("/Users/me/.Trash/clip.mp4"))
        #expect(ProjectSource.isInTrash("/Volumes/Media/.Trashes/501/clip.mp4"))
        #expect(!ProjectSource.isInTrash("/Users/me/Movies/clip.mp4"))
    }
}

@Suite struct AutosaveStoreTests {
    @Test func savesAndRestoresPerSourceAndIgnoresOtherVersions() throws {
        let directory = try TemporaryDirectory()
        let store = AutosaveStore(root: directory.url.appending(path: "Autosave", directoryHint: .isDirectory))
        let media = directory.url.appending(path: "clip.mp4")
        try Data("media".utf8).write(to: media)
        let fingerprint = try SourceFingerprint.of(media)
        #expect(store.load(for: fingerprint) == nil)

        try store.save(edit: ProjectTests.edit, export: ProjectTests.export, for: fingerprint)
        let file = store.url(for: fingerprint)
        #expect(file.lastPathComponent == "\(fingerprint.cacheKey.prefix(16)).vidclipx")
        let restored = try #require(store.load(for: fingerprint))
        #expect(restored.edit == ProjectTests.edit)
        #expect(restored.export == ProjectTests.export)
        #expect(restored.source.path == fingerprint.path)

        // Another source has its own autosave.
        let other = directory.url.appending(path: "other.mp4")
        try Data("other".utf8).write(to: other)
        #expect(store.load(for: try SourceFingerprint.of(other)) == nil)

        // A changed file doesn't get the old edit.
        try Data("changed media".utf8).write(to: media)
        let changed = try SourceFingerprint.of(media)
        #expect(store.url(for: changed) == file)
        #expect(store.load(for: changed) == nil)

        store.remove(for: changed)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func survivesMetadataOnlyChanges() throws {
        let directory = try TemporaryDirectory()
        let store = AutosaveStore(root: directory.url)
        let media = directory.url.appending(path: "clip.mp4")
        try Data("media".utf8).write(to: media)
        try store.save(edit: ProjectTests.edit, export: .default, for: SourceFingerprint.of(media))
        // Changing permissions changes the inode change time (and the cache key), not the content.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: media.path)
        #expect(store.load(for: try SourceFingerprint.of(media))?.edit == ProjectTests.edit)
    }
}

private enum EditModelPath {
    static func canonical(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
}
