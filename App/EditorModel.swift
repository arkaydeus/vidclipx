import AppKit
import Observation
import UniformTypeIdentifiers
import VidClipXCore

/// File → Open Recent. Paths persist in user defaults, newest first.
@MainActor
@Observable
final class RecentFilesModel {
    static let defaultsKey = "RecentFiles"
    static let limit = 10

    private(set) var urls: [URL]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        urls = (defaults.stringArray(forKey: Self.defaultsKey) ?? []).map { URL(filePath: $0) }
    }

    func note(_ url: URL) {
        let path = EditorModel.canonicalPath(url)
        urls.removeAll { EditorModel.canonicalPath($0) == path }
        urls.insert(URL(filePath: path), at: 0)
        if urls.count > Self.limit { urls.removeLast(urls.count - Self.limit) }
        save()
    }

    func remove(_ url: URL) {
        let path = EditorModel.canonicalPath(url)
        urls.removeAll { EditorModel.canonicalPath($0) == path }
        save()
    }

    func clear() {
        urls.removeAll()
        save()
    }

    private func save() {
        defaults.set(urls.map(\.path), forKey: Self.defaultsKey)
    }
}

/// The editor's open source (spec §4.2–4.4). One source is open at a time: opening another
/// cancels any ingest in progress and replaces what the player shows.
@MainActor
@Observable
final class EditorModel {
    enum State: Equatable {
        case empty
        case opening(Opening)
        case ready(IngestedMedia)
        case failed(Failure)
    }

    struct Opening: Equatable {
        var url: URL
        var progress: IngestProgress?
        var isCancelling = false
    }

    struct Failure: Equatable {
        var url: URL
        var message: String
    }

    enum ZoomAction: Equatable {
        case zoomIn, zoomOut, fit
    }

    /// A zoom request from the View menu. The timeline applies each new id once.
    struct ZoomRequest: Equatable {
        var id: Int
        var action: ZoomAction
    }

    typealias Ingest = @Sendable (URL, @escaping @Sendable (IngestProgress) -> Void) async throws -> IngestedMedia

    private(set) var state: State = .empty
    private(set) var waveform: WaveformPeaks?
    /// Waveform extraction finished (with or without peaks).
    private(set) var waveformLoaded = false
    private(set) var thumbnails: ThumbnailProvider?
    private(set) var zoomRequest: ZoomRequest?
    /// Bumped to move keyboard focus to the editor (after opening a file, or a click).
    private(set) var focusRequest = 0

    let player: PlayerController
    let recents: RecentFilesModel
    private let makeIngest: @MainActor () -> Ingest?
    private let loadWaveform: @Sendable (IngestedMedia) async throws -> WaveformPeaks?
    private var task: Task<Void, Never>?
    private var auxiliaryTask: Task<Void, Never>?
    private var openID: UUID?

    init(
        player: PlayerController = PlayerController(),
        recents: RecentFilesModel = RecentFilesModel(),
        loadWaveform: @escaping @Sendable (IngestedMedia) async throws -> WaveformPeaks? = { media in
            try await WaveformExtractor.peaks(for: media.previewURL, cachedAt: media.cache.waveformURL)
        },
        makeIngest: @escaping @MainActor () -> Ingest?
    ) {
        self.player = player
        self.recents = recents
        self.loadWaveform = loadWaveform
        self.makeIngest = makeIngest
    }

    /// Ingest with the managed ffmpeg/ffprobe, once tools are ready.
    static func managedIngest(_ tools: ToolsModel) -> @MainActor () -> Ingest? {
        { [weak tools] in
            guard let paths = tools?.paths else { return nil }
            let ingestor = MediaIngestor(ffmpeg: paths.ffmpeg, ffprobe: paths.ffprobe)
            return { url, progress in try await ingestor.ingest(url, progress: progress) }
        }
    }

    // MARK: State

    var media: IngestedMedia? {
        if case let .ready(media) = state { media } else { nil }
    }

    /// The original file being opened, open, or that failed to open.
    var sourceURL: URL? {
        switch state {
        case .empty: nil
        case let .opening(opening): opening.url
        case let .ready(media): media.source
        case let .failed(failure): failure.url
        }
    }

    var isReady: Bool { media != nil }
    var hasPendingTask: Bool { task != nil }

    // MARK: Opening

    /// Opens a file in the editor. Opening the file that is already open (or opening) does nothing.
    func open(_ url: URL) {
        let path = Self.canonicalPath(url)
        if let current = sourceURL, Self.canonicalPath(current) == path, !isFailed {
            requestFocus()
            return
        }
        let previous = task
        previous?.cancel()
        auxiliaryTask?.cancel()
        auxiliaryTask = nil
        player.unload()
        waveform = nil
        waveformLoaded = false
        thumbnails = nil

        guard let ingest = makeIngest() else {
            task = nil
            openID = nil
            state = .failed(Failure(
                url: url,
                message: "VidClipX needs its managed ffmpeg and ffprobe to open files. Install them in Settings → Tools."
            ))
            return
        }

        let id = UUID()
        openID = id
        let source = URL(filePath: path)
        state = .opening(Opening(url: source))
        task = Task {
            // A replacement waits for the cancelled ffmpeg/ffprobe to be stopped.
            await previous?.value
            guard openID == id, !Task.isCancelled else {
                if openID == id { finish(id) }
                return
            }
            let (updates, continuation) = AsyncStream.makeStream(of: IngestProgress.self, bufferingPolicy: .bufferingNewest(1))
            async let observing: Void = observe(updates, id: id)
            let outcome: Result<IngestedMedia, any Error>
            do {
                outcome = .success(try await ingest(source) { continuation.yield($0) })
            } catch {
                outcome = .failure(error)
            }
            continuation.finish()
            await observing
            guard openID == id else { return }
            defer { finish(id) }
            switch outcome {
            case let .success(media):
                show(media)
            case .failure where Task.isCancelled:
                state = .empty
            case .failure(is CancellationError):
                state = .empty
            case let .failure(error):
                state = .failed(Failure(url: source, message: error.localizedDescription))
            }
        }
    }

    /// Stops a remux or proxy in progress. ffmpeg is stopped and partial files removed.
    func cancelOpening() {
        guard case var .opening(opening) = state, !opening.isCancelling else { return }
        opening.isCancelling = true
        state = .opening(opening)
        task?.cancel()
    }

    /// Opens the failed file again.
    func retry() {
        guard case let .failed(failure) = state else { return }
        state = .empty
        open(failure.url)
    }

    func close() {
        task?.cancel()
        openID = nil
        task = nil
        auxiliaryTask?.cancel()
        auxiliaryTask = nil
        player.unload()
        waveform = nil
        waveformLoaded = false
        thumbnails = nil
        state = .empty
    }

    /// File → Open…
    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audiovisualContent]
        panel.allowsOtherFileTypes = true
        panel.prompt = "Open"
        panel.message = "Choose a video or audio file to open in the editor."
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func zoom(_ action: ZoomAction) {
        guard isReady else { return }
        zoomRequest = ZoomRequest(id: (zoomRequest?.id ?? 0) + 1, action: action)
    }

    func requestFocus() { focusRequest += 1 }

    /// Runs an editor keyboard command. Returns false when no source is open.
    @discardableResult
    func perform(_ command: TransportCommand) -> Bool {
        guard isReady else { return false }
        switch command {
        case .togglePlayback: player.togglePlayPause()
        case .shuttleReverse: player.shuttleReverse()
        case .stop: player.stop()
        case .shuttleForward: player.shuttleForward()
        case let .stepFrames(count): player.step(frames: count)
        case let .stepSeconds(count): player.step(seconds: count)
        case .goToStart: player.goToStart()
        case .goToEnd: player.goToEnd()
        case .zoomIn: zoom(.zoomIn)
        case .zoomOut: zoom(.zoomOut)
        }
        return true
    }

    /// Quitting stops any ffmpeg/ffprobe run and waits for its partial files to be removed.
    func finishForTermination() async {
        let pending = task
        pending?.cancel()
        auxiliaryTask?.cancel()
        await pending?.value
    }

    // MARK: Internals

    private var isFailed: Bool {
        if case .failed = state { true } else { false }
    }

    private func show(_ media: IngestedMedia) {
        state = .ready(media)
        recents.note(media.source)
        player.load(media)
        thumbnails = ThumbnailProvider(media: media)
        requestFocus()
        let loadWaveform = loadWaveform
        auxiliaryTask = Task {
            let peaks = await Task.detached(priority: .userInitiated) { try? await loadWaveform(media) }.value
            guard !Task.isCancelled, self.media == media else { return }
            waveform = peaks
            waveformLoaded = true
        }
    }

    private func finish(_ id: UUID) {
        guard openID == id else { return }
        openID = nil
        task = nil
    }

    private func observe(_ updates: AsyncStream<IngestProgress>, id: UUID) async {
        for await update in updates {
            guard openID == id, case var .opening(opening) = state else { continue }
            opening.progress = update
            state = .opening(opening)
        }
    }

    nonisolated static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// Filmstrip thumbnails for the timeline: kept in memory, loaded from the disk cache or
/// generated a few at a time, newest request first.
@MainActor
final class ThumbnailProvider {
    let aspectRatio: CGFloat
    let grid: FrameGrid
    private let cache: ThumbnailCache
    private var images: [Int64: CGImage] = [:]
    private var order: [Int64] = []
    private var failed: Set<Int64> = []
    private var queue: [Int64] = []
    private var running: Set<Int64> = []
    private let memoryLimit = 600
    private let concurrency = 3
    /// Called when an image arrives, so the timeline can redraw.
    var onUpdate: (() -> Void)?

    init(media: IngestedMedia) {
        grid = media.frameGrid
        if let width = media.info.video?.width, let height = media.info.video?.height, width > 0, height > 0 {
            aspectRatio = CGFloat(width) / CGFloat(height)
        } else {
            aspectRatio = 16 / 9
        }
        cache = ThumbnailCache(media: media.previewURL, directory: media.cache.thumbnailsDirectory, grid: media.frameGrid)
    }

    /// Drops queued requests that are no longer visible. Call before each drawing pass.
    func beginPass() { queue.removeAll() }

    /// The image if loaded; otherwise queues it and returns nil.
    func image(forFrame frame: Int64) -> CGImage? {
        if let image = images[frame] { return image }
        if !failed.contains(frame), !running.contains(frame), !queue.contains(frame) {
            queue.append(frame)
            pump()
        }
        return nil
    }

    /// The nearest loaded image at or before `frame`, shown while the exact one loads.
    func placeholder(forFrame frame: Int64) -> CGImage? {
        images.keys.filter { $0 <= frame }.max().flatMap { images[$0] }
    }

    private func pump() {
        while running.count < concurrency, let frame = queue.popLast() {
            running.insert(frame)
            let cache = cache
            Task {
                let image = try? await cache.image(forFrame: frame)
                running.remove(frame)
                if let image {
                    store(image, for: frame)
                } else {
                    failed.insert(frame)
                }
                onUpdate?()
                pump()
            }
        }
    }

    private func store(_ image: CGImage, for frame: Int64) {
        images[frame] = image
        order.append(frame)
        if order.count > memoryLimit {
            let evicted = order.removeFirst()
            images[evicted] = nil
        }
    }
}
