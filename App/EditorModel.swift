@preconcurrency import AVFoundation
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
    private(set) var timelineContent: TimelineContent?
    private(set) var zoomRequest: ZoomRequest?
    /// Bumped to move keyboard focus to the editor (after opening a file, or a click).
    private(set) var focusRequest = 0

    // MARK: Editing state (spec §4.5–4.6). Methods are in EditorEditing.swift.

    enum PreviewMode: String, CaseIterable, Identifiable {
        case source, edited
        var id: Self { self }
        var title: String { self == .source ? "Source" : "Edited" }
    }

    /// The edit of the open source.
    var edit = EditModel()
    var selectedRangeID: UUID?
    /// Pending in and out points (source frames) until both are set.
    var markIn: Int64?
    var markOut: Int64?
    /// The preview the user chose. The player switches once an Edited composition is built.
    var previewMode: PreviewMode = .source
    /// The Edited timeline whose composition the player has loaded; nil while it shows the source.
    var activeTimeline: EditedTimeline?
    /// Why the Edited preview couldn't be built or played, until the next switch.
    var editedPreviewError: String?
    /// Edit points snap to these frames.
    var editBounds: EditBounds?
    /// Applies gain and fades in the Edited preview and meters the output in both modes.
    let gainTap = AudioGainTap()
    let editingSettings: EditingSettingsModel
    /// The window's undo manager once the editor appears; a private one until then (and in tests).
    @ObservationIgnored var undoManager = UndoManager()
    @ObservationIgnored var continuousEditSnapshot: EditModel?
    /// The range edge being dragged on the timeline.
    @ObservationIgnored var rangeDrag: (id: UUID, edge: EditModel.Edge)?
    @ObservationIgnored var previewBuilder: EditedPreviewBuilder?
    @ObservationIgnored var previewTask: Task<Void, Never>?
    @ObservationIgnored var meterTask: Task<Void, Never>?
    @ObservationIgnored var previewGeneration = 0

    let player: PlayerController
    let recents: RecentFilesModel
    private let makeIngest: @MainActor () -> Ingest?
    private let loadWaveform: @Sendable (IngestedMedia) async throws -> WaveformPeaks?
    private var task: Task<Void, Never>?
    private var auxiliaryTask: Task<Void, Never>?
    private var openID: UUID?
    private var auxiliaryID: UUID?
    private var isTerminating = false

    init(
        player: PlayerController = PlayerController(),
        recents: RecentFilesModel = RecentFilesModel(),
        editingSettings: EditingSettingsModel = EditingSettingsModel(),
        loadWaveform: @escaping @Sendable (IngestedMedia) async throws -> WaveformPeaks? = { media in
            try await WaveformExtractor.peaks(for: media.previewURL, cachedAt: media.cache.waveformURL)
        },
        makeIngest: @escaping @MainActor () -> Ingest?
    ) {
        self.player = player
        self.recents = recents
        self.editingSettings = editingSettings
        self.loadWaveform = loadWaveform
        self.makeIngest = makeIngest
        editingSettings.onChange = { [weak self] in self?.defaultFadeChanged() }
        // Until the window's manager is attached, every edit is its own undo group.
        undoManager.groupsByEvent = false
        player.onFailure = { [weak self] message in
            guard let self, let media = self.media else { return }
            if self.activeTimeline != nil {
                self.editedPreviewFailed(message)
                return
            }
            self.close()
            if media.plan.kind != .direct, media.previewURL == media.cache.previewURL {
                try? FileManager.default.removeItem(at: media.previewURL)
            }
            self.state = .failed(Failure(url: media.source, message: message))
        }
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
    var hasPendingTask: Bool { task != nil || auxiliaryTask != nil }

    // MARK: Opening

    /// An unchanged ready source or an active open for the same file only needs focus.
    func open(_ url: URL) {
        guard !isTerminating else { return }
        let path = Self.canonicalPath(url)
        let source = URL(filePath: path)
        if case let .opening(opening) = state, !opening.isCancelling, opening.url == source {
            requestFocus()
            return
        }
        if let media, media.source.path == path, (try? SourceFingerprint.of(source)) == media.record.fingerprint {
            requestFocus()
            return
        }

        let previous = task
        let previousAuxiliary = auxiliaryTask
        previous?.cancel()
        clearPreview()
        let ingest = makeIngest()
        guard ingest != nil || previous != nil || previousAuxiliary != nil else {
            state = .failed(Self.missingTools(for: source))
            return
        }
        let id = UUID()
        openID = id
        state = .opening(Opening(url: source))
        task = Task {
            // Wait for old tool and waveform writers before ingest can remove stale cache entries.
            await previous?.value
            await previousAuxiliary?.value
            guard openID == id else { return }
            defer { finish(id) }
            guard !Task.isCancelled else {
                if case .opening = state { state = .empty }
                return
            }
            guard let ingest else {
                state = .failed(Self.missingTools(for: source))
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
            guard !Task.isCancelled else {
                if case .opening = state { state = .empty }
                return
            }
            switch outcome {
            case let .success(media):
                show(media)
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
        clearPreview()
        state = .empty
    }

    private func clearPreview() {
        auxiliaryTask?.cancel()
        resetEditing()
        player.unload()
        waveform = nil
        waveformLoaded = false
        thumbnails?.stop()
        thumbnails = nil
        timelineContent = nil
        zoomRequest = nil
    }

    /// File → Open…
    func showOpenPanel(selectFile: @MainActor () -> URL? = EditorModel.chooseFile) {
        if let url = selectFile() { open(url) }
    }

    private static func chooseFile() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audiovisualContent]
        panel.allowsOtherFileTypes = true
        panel.prompt = "Open"
        panel.message = "Choose a video or audio file to open in the editor."
        return panel.runModal() == .OK ? panel.url : nil
    }

    func openRecent(_ url: URL) {
        guard recents.urls.contains(url) else { return }
        open(url)
    }

    func openDroppedFile(in urls: [URL]) -> Bool {
        guard let file = urls.first(where: \.isFileURL) else { return false }
        open(file)
        return true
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
        case .markIn: markInAtPlayhead()
        case .markOut: markOutAtPlayhead()
        case .clearMarks: clearMarks()
        case .splitAtPlayhead: splitAtPlayhead()
        case .deleteRange: deleteSelectedRange()
        }
        return true
    }

    func beginTermination() {
        isTerminating = true
        task?.cancel()
        auxiliaryTask?.cancel()
    }

    /// Quitting waits for tool and cache writers to stop.
    func finishForTermination() async {
        beginTermination()
        await task?.value
        await auxiliaryTask?.value
    }

    // MARK: Internals

    private static func missingTools(for source: URL) -> Failure {
        Failure(
            url: source,
            message: "VidClipX needs its managed ffmpeg and ffprobe to open files. Install them in Settings → Tools."
        )
    }

    private func show(_ media: IngestedMedia) {
        state = .ready(media)
        prepareEditing(for: media)
        loadSourcePreview(startFrame: 0, rate: 0) { [weak self] in self?.recents.note(media.source) }
        timelineContent = TimelineContent(media: media, lastFrame: player.lastFrame)
        thumbnails = ThumbnailProvider(media: media)
        requestFocus()
        let loadWaveform = loadWaveform
        let id = UUID()
        auxiliaryID = id
        auxiliaryTask = Task {
            defer {
                if auxiliaryID == id {
                    auxiliaryID = nil
                    auxiliaryTask = nil
                }
            }
            let peaks = try? await loadWaveform(media)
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
    private let load: @Sendable (Int64) async throws -> CGImage
    private var images: [Int64: CGImage] = [:]
    private var order: [Int64] = []
    private var failed: Set<Int64> = []
    private var queue: [Int64] = []
    private var running: [Int64: Task<Void, Never>] = [:]
    private var stopped = false
    private let memoryLimit: Int
    private let concurrency: Int
    /// Called when an image arrives, so the timeline can redraw.
    var onUpdate: (() -> Void)?

    init(
        media: IngestedMedia, memoryLimit: Int = 600, concurrency: Int = 3,
        load: (@Sendable (Int64) async throws -> CGImage)? = nil
    ) {
        self.memoryLimit = memoryLimit
        self.concurrency = concurrency
        if let aspect = media.record.previewTiming?.videoAspectRatio {
            aspectRatio = CGFloat(aspect)
        } else if let width = media.info.video?.width, let height = media.info.video?.height, width > 0, height > 0 {
            aspectRatio = CGFloat(width) / CGFloat(height)
        } else {
            aspectRatio = 16 / 9
        }
        let cache = ThumbnailCache(media: media.previewURL, directory: media.cache.thumbnailsDirectory, grid: media.frameGrid)
        self.load = load ?? { try await cache.image(forFrame: $0) }
    }

    func stop() {
        stopped = true
        queue.removeAll()
        for task in running.values { task.cancel() }
        running.removeAll()
    }

    /// Drops queued requests that are no longer visible. Call before each drawing pass.
    func beginPass() { queue.removeAll() }

    /// The image if loaded; otherwise queues it and returns nil.
    func image(forFrame frame: Int64) -> CGImage? {
        if let image = images[frame] { return image }
        if !stopped, !failed.contains(frame), running[frame] == nil, !queue.contains(frame) {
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
            let load = load
            running[frame] = Task { [weak self] in
                let image = try? await load(frame)
                guard let self, !Task.isCancelled else { return }
                running[frame] = nil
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
