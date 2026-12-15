@preconcurrency import AVFoundation
import AppKit
import Observation
import UniformTypeIdentifiers
import VidClipXCore

/// File → Open Recent (media files) and the Library's recent projects. Paths persist in user
/// defaults, newest first.
@MainActor
@Observable
final class RecentFilesModel {
    static let defaultsKey = "RecentFiles"
    static let projectsKey = "RecentProjects"
    static let limit = 10

    private(set) var urls: [URL]
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = RecentFilesModel.defaultsKey) {
        self.defaults = defaults
        self.key = key
        urls = (defaults.stringArray(forKey: key) ?? []).map { URL(filePath: $0) }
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
        defaults.set(urls.map(\.path), forKey: key)
    }
}

/// Restores and autosaves the edit of each source (spec §4.8, §12): the project model.
@MainActor
protocol EditorSessionDelegate: AnyObject {
    /// The open source is about to be replaced or closed; save anything pending for it.
    func editorCanReplaceSource(_ editor: EditorModel) -> Bool
    /// Checks that a project still describes the candidate before replacing the current session.
    func editor(_ editor: EditorModel, validate project: ProjectModel.OpenRequest, for media: IngestedMedia) throws
    /// The saved edit for a source that just opened, or nil to start a new edit.
    func editor(_ editor: EditorModel, restoredEditFor media: IngestedMedia, project: ProjectModel.OpenRequest?) -> EditModel?
    /// A source finished opening, with its restored (or new) edit in place.
    func editorDidOpenSource(_ editor: EditorModel)
    /// The edit changed.
    func editorEditDidChange(_ editor: EditorModel)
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

    private struct OpenRequest: Equatable {
        let source: URL
        var project: ProjectModel.OpenRequest?
        var recoversPlayback = false
        var reopening: Reopening?
    }

    /// Export recovery: the version the edit was made on, and the playhead and pending marks
    /// as source times, so they land on the same moments if the frame rate changed.
    private struct Reopening: Equatable {
        var original: SourceFingerprint
        var playhead: RationalTime
        var markIn: RationalTime?
        var markOut: RationalTime?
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
    private(set) var replacementFailure: Failure?
    // Keep the current session alive while ingest prepares another source.
    private var retainedState: State?
    private var playbackRecovery: (source: URL, frame: Int64)?
    private(set) var waveform: WaveformPeaks?
    /// Waveform extraction finished (with or without peaks).
    private(set) var waveformLoaded = false
    private(set) var thumbnails: ThumbnailProvider?
    private(set) var timelineContent: TimelineContent?
    private(set) var zoomRequest: ZoomRequest?
    /// Bumped to move keyboard focus to the editor (after opening a file, or a click).
    private(set) var focusRequest = 0

    // MARK: Editing state (spec §4.4–4.6). Methods are in EditorEditing.swift.

    /// The edit of the open source.
    var edit = EditModel()
    /// The selected sections: one after a click or split, several after marking across a cut.
    var selectedRangeIDs: Set<UUID> = []
    /// Pending in and out points (source frames) until both are set.
    var markIn: Int64?
    var markOut: Int64?
    /// The timeline of the composition the player has loaded; nil while it shows the source
    /// (opening, trimming an edge, or after the composition failed) or nothing while unavailable.
    var activeTimeline: EditedTimeline?
    /// Why the edited clip couldn't be built or played, until it next loads.
    var editedPreviewError: String?
    /// Edit points snap to these frames.
    var editBounds: EditBounds?
    /// Applies gain and fades to the edited clip and meters the output (the source runs at unity).
    let gainTap = AudioGainTap()
    let editingSettings: EditingSettingsModel
    /// The window's undo manager once the editor appears; a private one until then (and in tests).
    @ObservationIgnored var undoManager = UndoManager()
    @ObservationIgnored var continuousEditSnapshot: EditModel?
    /// The section edge being dragged on the timeline, and where it was when the drag began.
    var rangeDrag: (id: UUID, edge: EditModel.Edge, origin: RationalTime)?
    /// The edit of a source opened with no saved edit: one section covering all of it.
    @ObservationIgnored var makeInitialEdit: (EditBounds, RationalTime) -> EditModel = {
        EditModel.wholeSource(in: $0, defaultFade: $1)
    }
    /// The playhead position and playback intent while the edited item is unloaded.
    var parkedSourceFrame: Int64?
    @ObservationIgnored var suspendedPreviewRate: Float = 0
    /// Runs once when the first preview of a newly opened source is ready to play.
    @ObservationIgnored var onFirstPreviewReady: (() -> Void)?
    @ObservationIgnored var hasEditHistory = false
    @ObservationIgnored var previewBuilder: EditedPreviewBuilder?
    @ObservationIgnored var buildEditedPreview: (EditedPreviewBuilder, EditedTimeline) async throws -> EditedPreviewBuilder.Preview = {
        try await $0.makePreview(for: $1)
    }
    @ObservationIgnored var previewTask: Task<Void, Never>?
    @ObservationIgnored var previewGeneration = 0

    let player: PlayerController
    let recents: RecentFilesModel
    /// Restores saved edits when a source opens and autosaves changes.
    @ObservationIgnored weak var session: (any EditorSessionDelegate)?
    private let makeIngest: @MainActor () -> Ingest?
    private let loadWaveform: @Sendable (IngestedMedia) async throws -> WaveformPeaks?
    private var task: Task<Void, Never>?
    private var auxiliaryTask: Task<Void, Never>?
    private var openID: UUID?
    private var openingRequest: OpenRequest?
    private var failedRequest: OpenRequest?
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
        player.player.appliesMediaSelectionCriteriaAutomatically = false
        player.onFailure = { [weak self] message, frame in
            self?.playbackFailed(message, at: frame)
        }
    }

    /// Ingest with the managed ffmpeg/ffprobe, once tools are ready.
    static func managedIngest(_ tools: ToolsModel) -> @MainActor () -> Ingest? {
        { [weak tools] in
            guard let paths = tools?.mediaPaths else { return nil }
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

    var blocksDownloadAutoOpen: Bool {
        if case .opening = state { return true }
        return hasEditHistory || markIn != nil || markOut != nil
            || continuousEditSnapshot.map { $0 != edit } == true
    }

    var hasPendingTask: Bool { task != nil || auxiliaryTask != nil }

    // MARK: Opening

    /// An unchanged ready source or an active open for the same file only needs focus.
    func open(_ url: URL) {
        open(OpenRequest(source: URL(filePath: Self.canonicalPath(url))))
    }

    func openProjectSource(_ url: URL, project: ProjectModel.OpenRequest) {
        open(OpenRequest(source: URL(filePath: Self.canonicalPath(url)), project: project))
    }

    /// Explicit recovery after an export failed. A changed size or mtime prevents normal
    /// autosave restoration, so carry the live edit across a successful replacement. The
    /// current session stays open when the path now leads to another file or the new version
    /// is too short for the edit. Returns false when the editor declined to reopen.
    @discardableResult
    func reopenKeepingEdit() -> Bool {
        guard let media, let editBounds else { return false }
        let grid = editBounds.grid
        let reopening = Reopening(
            original: media.record.fingerprint, playhead: grid.time(ofFrame: playheadSourceFrame),
            markIn: markIn.map(grid.time(ofFrame:)), markOut: markOut.map(grid.time(ofFrame:))
        )
        return open(OpenRequest(source: media.source, reopening: reopening))
    }

    /// Returns false when nothing was opened or focused (terminating, or the session declined).
    @discardableResult
    private func open(_ request: OpenRequest) -> Bool {
        guard !isTerminating else { return false }
        let source = request.source
        if case let .opening(opening) = state, !opening.isCancelling, openingRequest == request {
            requestFocus()
            return true
        }
        if request.project == nil, let media, media.source == source,
           media.record.fingerprint.matchesFile(at: source) {
            dismissReplacementFailure()
            requestFocus()
            return true
        }

        guard session?.editorCanReplaceSource(self) != false else { return false }
        replacementFailure = nil
        failedRequest = nil
        openingRequest = request
        if case .ready = state {
            retainedState = state
        } else if case .failed = state, playbackRecovery != nil {
            retainedState = state
        }
        let previous = task
        let previousAuxiliary = auxiliaryTask
        previous?.cancel()
        previousAuxiliary?.cancel()
        let ingest = makeIngest()
        guard ingest != nil || previous != nil || previousAuxiliary != nil else {
            openingRequest = nil
            failedRequest = request
            finishOpening(failure: Self.missingTools(for: source))
            return true
        }
        if retainedState != nil {
            player.stop()
            suspendedPreviewRate = 0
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
                if case .opening = state { finishOpening() }
                return
            }
            guard let ingest else {
                finishOpening(failure: Self.missingTools(for: source))
                return
            }
            let (updates, continuation) = AsyncStream.makeStream(of: IngestProgress.self, bufferingPolicy: .bufferingNewest(1))
            async let observing: Void = observe(updates, id: id)
            let outcome: Result<(IngestedMedia, EditedPreviewBuilder), any Error>
            do {
                let media = try await ingest(source) { continuation.yield($0) }
                let builder = EditedPreviewBuilder(asset: AVURLAsset(url: media.previewURL))
                if retainedState != nil || request.project?.updatesSource == true {
                    _ = try await builder.sourceTracks()
                    try await Self.prepareReplacement(builder.asset)
                } else {
                    _ = try? await builder.sourceTracks()
                }
                outcome = .success((media, builder))
            } catch {
                outcome = .failure(error)
            }
            continuation.finish()
            await observing
            guard openID == id else { return }
            guard !Task.isCancelled else {
                if case .opening = state { finishOpening() }
                return
            }
            switch outcome {
            case let .success((media, builder)):
                if let project = request.project {
                    do {
                        try session?.editor(self, validate: project, for: media)
                    } catch {
                        failedRequest = request
                        finishOpening(failure: Failure(url: source, message: error.localizedDescription))
                        return
                    }
                }
                var recovery = request.recoversPlayback
                    ? playbackRecovery.flatMap { $0.source == source ? $0.frame : nil }
                    : nil
                if let reopening = request.reopening {
                    let bounds = EditBounds(grid: media.frameGrid, duration: media.duration)
                    if let problem = reopenProblem(reopening, media: media, bounds: bounds) {
                        // Keep the current session, its edit and its autosave untouched.
                        finishOpening(failure: Failure(url: source, message: problem))
                        return
                    }
                    func frame(_ time: RationalTime) -> Int64 { min(bounds.grid.frame(at: time), bounds.lastFrame) }
                    recovery = frame(reopening.playhead)
                    markIn = reopening.markIn.map(frame)
                    markOut = reopening.markOut.map(frame)
                }
                retainedState = nil
                playbackRecovery = nil
                clearPreview(preservingEdit: recovery != nil)
                show(media, builder: builder, recoveringAt: recovery, project: request.project)
                if request.reopening != nil { session?.editorEditDidChange(self) }
            case .failure(is CancellationError):
                finishOpening()
            case let .failure(error):
                failedRequest = request
                finishOpening(failure: Failure(url: source, message: error.localizedDescription))
            }
        }
        return true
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
        if let failedRequest {
            open(failedRequest)
        } else if case let .failed(failure) = state {
            open(OpenRequest(source: failure.url, recoversPlayback: playbackRecovery?.source == failure.url))
        }
    }

    func dismissReplacementFailure() {
        if replacementFailure != nil { failedRequest = nil }
        replacementFailure = nil
    }

    func close() {
        guard session?.editorCanReplaceSource(self) != false else { return }
        task?.cancel()
        failedRequest = nil
        retainedState = nil
        replacementFailure = nil
        playbackRecovery = nil
        clearPreview()
        state = .empty
    }

    private func clearPreview(preservingEdit: Bool = false) {
        auxiliaryTask?.cancel()
        player.unload()
        if preservingEdit { clearPreviewPlayback() } else { resetEditing() }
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
        if command.usesPlayback, !canUseTransport {
            if command == .stop { suspendedPreviewRate = 0 }
            return true
        }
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

    /// Why Reopen can't carry the edit to `media`: the path now resolves to another file, whose
    /// autosave the edit would replace, or the new version ends before some kept sections, which
    /// would be removed or shortened.
    private func reopenProblem(_ reopening: Reopening, media: IngestedMedia, bounds: EditBounds) -> String? {
        let name = URL(filePath: reopening.original.path).lastPathComponent
        if media.record.fingerprint.path != reopening.original.path {
            return "\(name) now leads to another file (\(media.source.lastPathComponent)), so your edit stays on the "
                + "version that’s open. Open the other file separately to edit it."
        }
        // Allow one frame for a different frame grid at the end.
        let limit = bounds.end + bounds.grid.frameDuration
        if edit.ranges.contains(where: { $0.end > limit || $0.start >= bounds.end }) {
            return "The current version of \(name) is shorter than your edit, so reopening it would remove or "
                + "shorten sections. Your edit stays open. Open the file again to start a new edit from the current version."
        }
        return nil
    }

    private static func missingTools(for source: URL) -> Failure {
        Failure(
            url: source,
            message: "VidClipX needs its managed ffmpeg and ffprobe to open files. Install them in Settings → Tools."
        )
    }

    /// Let the candidate reach ready-to-play without replacing the current player's item.
    private static func prepareReplacement(_ asset: AVAsset) async throws {
        let item = AVPlayerItem(asset: asset)
        let stagingPlayer = AVPlayer()
        let (statuses, continuation) = AsyncStream.makeStream(
            of: AVPlayerItem.Status.self, bufferingPolicy: .bufferingNewest(1)
        )
        let observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
            continuation.yield(item.status)
        }
        stagingPlayer.replaceCurrentItem(with: item)
        defer {
            observation.invalidate()
            stagingPlayer.replaceCurrentItem(with: nil)
            continuation.finish()
        }
        for await status in statuses {
            try Task.checkCancellation()
            if status == .readyToPlay { return }
            if status == .failed {
                throw IngestError.previewUnavailable(item.error?.localizedDescription ?? "The preview could not be played.")
            }
        }
        throw CancellationError()
    }

    private func finishOpening(failure: Failure? = nil) {
        if let retainedState {
            self.retainedState = nil
            if case let .failed(previous) = retainedState, previous.url == failure?.url, let failure {
                state = .failed(failure)
            } else {
                replacementFailure = failure
                state = retainedState
            }
            if let media, !isTerminating {
                if !waveformLoaded { startWaveform(for: media) }
                editDidChange()
            }
            requestFocus()
        } else {
            state = failure.map(State.failed) ?? .empty
        }
    }

    private func playbackFailed(_ message: String, at frame: Int64) {
        guard let media = playbackMedia else { return }
        if let activeTimeline {
            editedPreviewFailed(message, at: activeTimeline.sourceFrame(forCompositionFrame: frame))
            return
        }
        playbackRecovery = (media.source, frame)
        clearPreview(preservingEdit: true)
        if media.plan.kind != .direct, media.previewURL == media.cache.previewURL {
            try? FileManager.default.removeItem(at: media.previewURL)
        }
        let failed = State.failed(Failure(url: media.source, message: message))
        if case .opening = state {
            retainedState = failed
        } else {
            dismissReplacementFailure()
            state = failed
        }
    }

    var playbackMedia: IngestedMedia? {
        if case let .ready(previous) = retainedState { return previous }
        return media
    }

    private func show(
        _ media: IngestedMedia, builder: EditedPreviewBuilder, recoveringAt frame: Int64?, project: ProjectModel.OpenRequest?
    ) {
        state = .ready(media)
        prepareEditing(for: media, builder: builder, preservingEdit: frame != nil)
        // A playback or export recovery keeps the edit in memory; otherwise restore the saved one, or
        // start with one section covering the whole source.
        if frame == nil, let editBounds {
            if let restored = session?.editor(self, restoredEditFor: media, project: project) {
                edit = restored.normalized(in: editBounds)
            } else {
                edit = makeInitialEdit(editBounds, editingSettings.defaultFade).normalized(in: editBounds)
            }
        }
        if frame == nil { session?.editorDidOpenSource(self) }
        let source = media.source
        if edit.isEmpty {
            recents.note(source)
        } else {
            onFirstPreviewReady = { [weak self] in self?.recents.note(source) }
            if editKeepsWholeSource {
                loadSourcePreview(startFrame: frame)
            } else {
                parkedSourceFrame = frame ?? 0
            }
            reloadPreview()
        }
        timelineContent = TimelineContent(media: media, lastFrame: editBounds?.lastFrame ?? player.lastFrame)
        thumbnails = ThumbnailProvider(media: media)
        requestFocus()
        startWaveform(for: media)
    }

    private func startWaveform(for media: IngestedMedia) {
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
            guard !Task.isCancelled, playbackMedia == media else { return }
            waveform = peaks
            waveformLoaded = true
        }
    }

    private func finish(_ id: UUID) {
        guard openID == id else { return }
        openID = nil
        openingRequest = nil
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
    var onUpdate: (@MainActor () -> Void)?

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
        if let image = images[frame] {
            if let index = order.firstIndex(of: frame), index != order.indices.last {
                order.remove(at: index)
                order.append(frame)
            }
            return image
        }
        if !stopped, !failed.contains(frame), running[frame] == nil, !queue.contains(frame) {
            queue.append(frame)
            pump()
        }
        return nil
    }

    /// The nearest loaded image between the section start and the requested frame.
    func placeholder(forFrame frame: Int64, startingAt firstFrame: Int64) -> CGImage? {
        images.keys.filter { $0 >= firstFrame && $0 <= frame }.max().flatMap { images[$0] }
    }

    private func pump() {
        while running.count < concurrency, let frame = queue.popLast() {
            let load = load
            running[frame] = Task { @MainActor [weak self] in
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
