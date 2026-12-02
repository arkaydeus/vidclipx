import Foundation
import UniformTypeIdentifiers

/// A downloaded (or otherwise present) media file in the library folder.
public struct LibraryVideo: Sendable, Hashable, Identifiable {
    public var mediaURL: URL
    public var videoID: String?
    public var title: String
    /// Seconds, from the info JSON yt-dlp saved next to the file.
    public var duration: Double?
    public var thumbnailURL: URL?
    public var infoJSONURL: URL?
    public var webpageURL: URL?
    public var uploader: String?
    public var fileSize: Int64?
    public var addedAt: Date

    public var id: URL { mediaURL }

    public init(
        mediaURL: URL, videoID: String? = nil, title: String, duration: Double? = nil, thumbnailURL: URL? = nil,
        infoJSONURL: URL? = nil, webpageURL: URL? = nil, uploader: String? = nil, fileSize: Int64? = nil,
        addedAt: Date = .distantPast
    ) {
        self.mediaURL = mediaURL
        self.videoID = videoID
        self.title = title
        self.duration = duration
        self.thumbnailURL = thumbnailURL
        self.infoJSONURL = infoJSONURL
        self.webpageURL = webpageURL
        self.uploader = uploader
        self.fileSize = fileSize
        self.addedAt = addedAt
    }
}

/// Lists the library by scanning its folder: every media file at the top level, with the
/// title, duration and thumbnail from the `<name>.info.json` and `<name>.jpg` yt-dlp
/// wrote beside it. Files without sidecars still appear, titled from their file name.
public enum LibraryScanner {
    public static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "m4a", "mp3", "opus", "ogg", "oga", "flac", "wav", "aac",
        "ts", "m2ts", "mts", "mpg", "mpeg", "vob", "3gp", "3g2", "asf", "wmv", "wma", "mka", "alac", "aiff", "weba",
    ]
    static let thumbnailExtensions = ["jpg", "jpeg", "webp", "png"]

    /// Newest first. Returns an empty list if the folder doesn't exist yet.
    public static func scan(_ folder: URL) -> [LibraryVideo] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: []
        ) else { return [] }
        let names = Set(urls.map(\.lastPathComponent))

        return urls.compactMap { url -> LibraryVideo? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true
            else { return nil }
            let ext = url.pathExtension.lowercased()
            guard !ext.isEmpty, ext != "json", !thumbnailExtensions.contains(ext) else { return nil }
            let base = url.deletingPathExtension().lastPathComponent
            let infoName = base + ".info.json"
            let info = names.contains(infoName) ? folder.appending(path: infoName) : nil
            let thumbnail = thumbnailExtensions.lazy
                .map { base + "." + $0 }
                .first(where: names.contains)
                .map { folder.appending(path: $0) }
            let sidecar = info.flatMap(InfoSidecar.read)
            let type = UTType(filenameExtension: ext)
            let isMedia = mediaExtensions.contains(ext) || type?.conforms(to: .audiovisualContent) == true
            // A sidecar identifies downloaded media with an uncommon extension (or a legacy dot title).
            let matchesSidecar = sidecar?.ext?.lowercased() == ext
            guard (isMedia || matchesSidecar),
                  (!url.lastPathComponent.hasPrefix(".") || sidecar != nil)
            else { return nil }
            let fromName = parse(baseName: base)
            return LibraryVideo(
                mediaURL: url,
                videoID: sidecar?.id ?? fromName.id,
                title: sidecar?.title ?? fromName.title,
                duration: sidecar?.duration,
                thumbnailURL: thumbnail,
                infoJSONURL: info,
                webpageURL: sidecar?.webpageURL.flatMap(DownloadURL.absoluteWebURL),
                uploader: sidecar?.uploader,
                fileSize: values.fileSize.map(Int64.init),
                addedAt: values.creationDate ?? values.contentModificationDate ?? .distantPast
            )
        }
        .sorted {
            ($0.addedAt, $0.title, $0.mediaURL.lastPathComponent)
                > ($1.addedAt, $1.title, $1.mediaURL.lastPathComponent)
        }
    }

    /// Splits `Title [id]` into its parts.
    static func parse(baseName: String) -> (title: String, id: String?) {
        guard let match = baseName.wholeMatch(of: /(.+) \[([^\[\]]+)\]/) else { return (baseName, nil) }
        return (String(match.1), String(match.2))
    }

    private struct InfoSidecar: Decodable {
        var ext: String?
        var id: String?
        var title: String?
        var duration: Double?
        var webpageURL: String?
        var uploader: String?

        enum CodingKeys: String, CodingKey {
            case ext, id, title, duration, uploader
            case webpageURL = "webpage_url"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ext = try? c.decodeIfPresent(String.self, forKey: .ext)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            title = try? c.decodeIfPresent(String.self, forKey: .title)
            duration = try? c.decodeIfPresent(Double.self, forKey: .duration)
            webpageURL = try? c.decodeIfPresent(String.self, forKey: .webpageURL)
            uploader = try? c.decodeIfPresent(String.self, forKey: .uploader)
        }

        static func read(_ url: URL) -> InfoSidecar? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(InfoSidecar.self, from: data)
        }
    }
}

/// Download preferences from Settings, persisted in `UserDefaults`.
public struct DownloadSettings: Sendable, Hashable {
    public static let libraryFolderKey = "libraryFolderPath"
    public static let defaultQualityKey = "defaultDownloadQuality"

    /// `~/Movies/VidClipX`
    public static var defaultLibraryFolder: URL {
        URL.moviesDirectory.appending(path: "VidClipX", directoryHint: .isDirectory)
    }

    public var libraryFolder: URL
    public var defaultQuality: DownloadQuality

    public init(libraryFolder: URL = defaultLibraryFolder, defaultQuality: DownloadQuality = .defaultQuality) {
        self.libraryFolder = libraryFolder
        self.defaultQuality = defaultQuality
    }

    public static func load(from defaults: UserDefaults) -> DownloadSettings {
        let path = defaults.string(forKey: libraryFolderKey).flatMap { $0.isEmpty ? nil : $0 }
        let quality = defaults.string(forKey: defaultQualityKey).flatMap(DownloadQuality.init(rawValue:))
        return DownloadSettings(
            libraryFolder: path.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? defaultLibraryFolder,
            defaultQuality: quality ?? .defaultQuality
        )
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(libraryFolder.path, forKey: Self.libraryFolderKey)
        defaults.set(defaultQuality.rawValue, forKey: Self.defaultQualityKey)
    }
}
