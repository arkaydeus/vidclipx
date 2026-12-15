import AppKit
import Observation
import UniformTypeIdentifiers
import VidClipXCore

/// The Export sheet and the export running in the background (spec §4.7, §7).
///
/// One export runs at a time. It works on a snapshot of the open source and its edit, so the
/// editor stays usable (and can even open another file) while ffmpeg runs. Progress shows in
/// the toolbar; cancelling stops ffmpeg and removes the partial file. When a passthrough can't be
/// smart-rendered as planned (HEVC cuts off keyframes, or a profile VideoToolbox can't encode),
/// the sheet says so and asks for Snap to keyframes or a full re-encode before Export is pressed.
/// When a passthrough export fails its checks afterwards, the same two choices are offered (§6).
@MainActor
@Observable
final class ExportModel {
    enum Phase: Equatable {
        case idle
        case running(Running)
        /// Cancel was requested; waiting for ffmpeg to exit and the partial file to be removed.
        case cancelling(Running)
        /// The last export succeeded; the toolbar offers Reveal in Finder.
        case finished(URL)
    }

    struct Running: Equatable {
        var destination: URL
        var progress: ExportProgress
    }

    struct Failure: Identifiable, Equatable {
        let id = UUID()
        var message: String
        /// ffmpeg's error output.
        var details: String?
        var changedSource: SourceFingerprint?
    }

    /// A passthrough export that needs a fallback: why, and the job to retry.
    struct Fallback: Identifiable, Equatable {
        let id = UUID()
        let reason: String
        let job: ExportEngine.Job
        var triedSnap = false

        var canSnap: Bool { snappedEdit != nil }

        var snappedEdit: EditModel? {
            guard !triedSnap else { return nil }
            return SmartRenderPlanner.losslessSnap(job.edit, source: job.source)
        }

        /// The full re-encode keeps the source's codec: HEVC for HEVC, H.264 otherwise.
        var reencodeMode: ExportMode { ExportModel.reencodeMode(for: job.source) }
    }

    /// How a blocked passthrough exports, chosen in the sheet before Export is pressed.
    enum BlockedStrategy: Hashable, CaseIterable {
        /// Lossless: every cut moves to a keyframe, for the export only.
        case snapToKeyframes
        /// The source's codec (H.264 or HEVC) re-encoded with the original cut points.
        case fullReencode
    }

    /// A passthrough the planner can't smart-render as planned, as the sheet shows it.
    struct BlockedPassthrough: Equatable {
        var blocker: SmartRenderBlocker
        /// The export's edit with its cuts on keyframes, when all kept video can be copied.
        var snappedEdit: EditModel?
        /// How far the furthest cut moves when snapping.
        var largestSnapShift: RationalTime
        var reencodeMode: ExportMode

        var canSnap: Bool { snappedEdit != nil }
    }

    /// What the sheet describes: the open source, its edit and a title for the file name.
    struct Request: Equatable {
        let id = UUID()
        var source: ExportSource
        var edit: EditModel
        var title: String
    }

    typealias Run = @Sendable (ExportEngine.Job, @escaping @Sendable (ExportProgress) -> Void) async throws -> URL
    /// Asks where to save: the suggested folder and name. Nil when the user cancels.
    typealias ChooseDestination = @MainActor (
        _ folder: URL, _ name: String, _ container: ExportContainer
    ) -> ExportEngine.Destination?

    private(set) var phase: Phase = .idle
    /// The sheet's choices for the open source. A source starts at the default preset from
    /// Settings (Passthrough, or H.264 for sources that can't use it) or at its saved choices.
    var options: ExportOptions {
        didSet {
            guard !isAdjustingOptions, options != oldValue else { return }
            if options.mode != oldValue.mode { optionsToSave.mode = options.mode }
            if options.resolution != oldValue.resolution { optionsToSave.resolution = options.resolution }
            if options.quality != oldValue.quality { optionsToSave.quality = options.quality }
            if options.frameRate != oldValue.frameRate { optionsToSave.frameRate = options.frameRate }
            if options.container != oldValue.container { optionsToSave.container = options.container }
            onOptionsChange?()
        }
    }
    /// User choices before the sheet adapts them to the current source.
    private(set) var optionsToSave: ExportOptions
    private var isAdjustingOptions = false
    /// Called when the choices change, so they are autosaved with the source's edit.
    @ObservationIgnored var onOptionsChange: (() -> Void)?
    private(set) var request: Request?
    var failure: Failure?
    /// Shown when a passthrough export fails its checks after encoding.
    private(set) var fallback: Fallback?
    /// The smart-render planner's verdict on the open request's passthrough, run when the sheet
    /// opens. The engine runs the same check, so they agree.
    private(set) var passthroughCheck: SmartRenderCheck?
    /// The sheet's choice for a blocked passthrough. Snap to keyframes unless snapping can't help.
    var blockedStrategy: BlockedStrategy = .snapToKeyframes

    private let editor: EditorModel
    private let library: LibraryModel
    private let makeRun: @MainActor () -> Run?
    private let chooseDestination: ChooseDestination
    private let reveal: @MainActor (URL) -> Void
    /// The default preset from Settings → Export.
    private let defaultOptions: @MainActor () -> ExportOptions
    private var task: Task<Void, Never>?
    private var isTerminating = false

    init(
        editor: EditorModel, library: LibraryModel, makeRun: @escaping @MainActor () -> Run?,
        defaultOptions: @escaping @MainActor () -> ExportOptions = { .default },
        chooseDestination: @escaping ChooseDestination = ExportModel.runSavePanel,
        reveal: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    ) {
        let initial = defaultOptions()
        options = initial
        optionsToSave = initial
        self.defaultOptions = defaultOptions
        self.editor = editor
        self.library = library
        self.makeRun = makeRun
        self.chooseDestination = chooseDestination
        self.reveal = reveal
    }

    /// Export with the managed ffmpeg, once tools are ready.
    static func managedRun(_ tools: ToolsModel) -> @MainActor () -> Run? {
        { [weak tools] in
            guard let paths = tools?.mediaPaths else { return nil }
            let engine = ExportEngine(ffmpeg: paths.ffmpeg, ffprobe: paths.ffprobe)
            return { job, progress in try await engine.run(job, progress: progress) }
        }
    }

    // MARK: State

    var isSheetPresented: Bool { request != nil }

    var isExporting: Bool {
        switch phase {
        case .running, .cancelling: true
        case .idle, .finished: false
        }
    }

    var isCancelling: Bool {
        if case .cancelling = phase { true } else { false }
    }

    var hasPendingTask: Bool { task != nil }

    /// An open source with at least one keep-range, and no export already running.
    var canExport: Bool { editor.media != nil && !editor.edit.isEmpty && !isExporting && !isTerminating }

    /// The running passthrough export is decoding its result to check it.
    var isValidating: Bool { running?.progress.stage == .validating }

    var running: Running? {
        switch phase {
        case let .running(running), let .cancelling(running): running
        case .idle, .finished: nil
        }
    }

    var finishedURL: URL? {
        if case let .finished(url) = phase { url } else { nil }
    }

    // MARK: Sheet

    /// File → Export… and the toolbar's Export button.
    func showSheet() {
        guard canExport, let media = editor.media else { return }
        let title = library.item(for: media.source)?.title ?? media.source.deletingPathExtension().lastPathComponent
        present(Request(source: ExportSource(media: media), edit: editor.edit, title: title))
    }

    /// Opens the sheet for `request` with the last chosen mode, or the default (H.264) when the
    /// source can't use it. The choice is remembered for the next source that can.
    func present(_ request: Request) {
        displayOptions(optionsToSave.adjusted(for: request.source.info))
        fallback = nil
        // The request is a snapshot: its edit doesn't change while the sheet is open.
        passthroughCheck = ExportMode.passthrough.availability(for: request.source.info).isAvailable
            ? SmartRenderPlanner.check(source: request.source, edit: request.edit)
            : nil
        blockedStrategy = passthroughCheck?.snappedEdit == nil && passthroughCheck?.blocker != nil
            ? .fullReencode
            : .snapToKeyframes
        self.request = request
    }

    /// With Passthrough selected, why the plan can't be smart-rendered and what can be done
    /// instead; nil when Passthrough isn't selected or can go ahead (the sheet looks as usual).
    var blockedPassthrough: BlockedPassthrough? {
        guard options.mode == .passthrough, let request, let check = passthroughCheck, let blocker = check.blocker else { return nil }
        return BlockedPassthrough(
            blocker: blocker, snappedEdit: check.snappedEdit, largestSnapShift: check.largestSnapShift,
            reencodeMode: Self.reencodeMode(for: request.source)
        )
    }

    /// The strategy Export will run for a blocked passthrough: the choice, or Full re-encode when
    /// snapping can't help. Nil when nothing is blocked.
    var effectiveBlockedStrategy: BlockedStrategy? {
        guard let blocked = blockedPassthrough else { return nil }
        return blocked.canSnap ? blockedStrategy : .fullReencode
    }

    /// A full re-encode keeps the source's codec: HEVC for HEVC, H.264 otherwise.
    nonisolated static func reencodeMode(for source: ExportSource) -> ExportMode {
        source.info.video?.codec == "hevc" ? .hevc : .h264
    }

    /// The re-encode preset in the source's codec, at the source's size and frame rate.
    private static func fullReencodeOptions(for source: ExportSource, container: ExportContainer) -> ExportOptions {
        ExportOptions(mode: reencodeMode(for: source), container: container)
    }

    func dismissSheet() { request = nil }

    /// A source opened: its saved choices, or the default preset from Settings.
    func restoreOptions(_ saved: ExportOptions?) {
        dismissSheet()
        optionsToSave = saved ?? defaultOptions()
        displayOptions(optionsToSave)
    }

    private func displayOptions(_ displayed: ExportOptions) {
        isAdjustingOptions = true
        options = displayed
        isAdjustingOptions = false
    }

    func setTargetBitrate(megabits: Double) {
        guard !megabits.isNaN else { return }
        let range = ExportQuality.bitrateRange
        let clamped = min(max(megabits, Double(range.lowerBound) / 1000), Double(range.upperBound) / 1000)
        options.quality = .bitrate(kilobits: Int((clamped * 1000).rounded()))
    }

    func availability(of mode: ExportMode) -> ExportAvailability {
        guard let request else { return .unavailable("Open a source first.") }
        return mode.availability(for: request.source.info)
    }

    /// Asks for a destination (prefilled `<title> (clip).mp4` in `<library>/Exports`) and starts
    /// the export. Cancelling the save panel returns to the sheet.
    func chooseDestinationAndExport() {
        guard let request, !isExporting, !isTerminating else { return }
        let options = options
        let blocked = blockedPassthrough
        let strategy = effectiveBlockedStrategy
        let folder = ExportNaming.exportsFolder(in: library.folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = ExportNaming.suggestedFileName(title: request.title, container: options.container)
        guard let approval = chooseDestination(folder, name, options.container),
              self.request?.id == request.id else { return }
        self.request = nil
        var job = ExportEngine.Job(source: request.source, edit: request.edit, options: options, approval: approval)
        // A blocked passthrough runs the strategy chosen in the sheet, so no dialog follows.
        if let blocked {
            if strategy == .snapToKeyframes, let snapped = blocked.snappedEdit {
                start(job, snappedEdit: snapped)
                return
            }
            job.options = Self.fullReencodeOptions(for: request.source, container: options.container)
        }
        start(job)
    }

    // MARK: Running

    func start(_ job: ExportEngine.Job) {
        start(job, snappedEdit: nil)
    }

    private func start(_ originalJob: ExportEngine.Job, snappedEdit: EditModel?) {
        guard !isExporting, !isTerminating else { return }
        fallback = nil
        guard let run = makeRun() else {
            failure = Failure(message: "VidClipX needs its managed ffmpeg to export. Install it in Settings → Tools.")
            return
        }
        failure = nil
        var job = originalJob
        if let snappedEdit { job.edit = snappedEdit }
        phase = .running(Running(destination: job.destination, progress: .starting))
        task = Task { await perform(run, job, originalJob: originalJob, triedSnap: snappedEdit != nil) }
    }

    /// SIGTERM, then SIGKILL after the grace period; back to idle once the partial file is gone.
    func cancel() {
        guard case let .running(running) = phase else { return }
        phase = .cancelling(running)
        task?.cancel()
    }

    // MARK: Passthrough fallbacks

    /// Exports again with every cut moved to a keyframe, so the whole clip is copied losslessly.
    func snapToKeyframes(_ fallback: Fallback) {
        guard let snapped = fallback.snappedEdit else { return }
        start(fallback.job, snappedEdit: snapped)
    }

    /// Exports again as a full re-encode (the H.264 or HEVC preset) to the same destination.
    func fullReencode(_ fallback: Fallback) {
        var job = fallback.job
        job.options = Self.fullReencodeOptions(for: job.source, container: job.options.container)
        start(job)
    }

    func dismissFallback() { fallback = nil }

    /// The editor can switch sources while a background export is running.
    func canReopen(_ failure: Failure) -> Bool {
        guard let original = failure.changedSource, let media = editor.media else { return false }
        return original.isSameContent(as: media.record.fingerprint)
    }

    /// Clears the failure only once the editor takes up the reopen. When it declines (for
    /// example the user cancels saving the current edit), the alert and its Reopen stay.
    func reopen(_ failure: Failure) {
        guard canReopen(failure) else { return }
        if editor.reopenKeepingEdit() {
            if self.failure?.id == failure.id { self.failure = nil }
        } else {
            self.failure = failure
        }
    }

    func revealInFinder() {
        if let finishedURL { reveal(finishedURL) }
    }

    /// Hides the finished export's status.
    func clearFinished() {
        if case .finished = phase { phase = .idle }
    }

    private func perform(_ run: Run, _ job: ExportEngine.Job, originalJob: ExportEngine.Job, triedSnap: Bool) async {
        let (updates, continuation) = AsyncStream.makeStream(of: ExportProgress.self, bufferingPolicy: .bufferingNewest(1))
        async let observing: Void = observe(updates)
        let outcome: Result<URL, any Error>
        do {
            outcome = .success(try await run(job) { continuation.yield($0) })
        } catch {
            outcome = .failure(error)
        }
        continuation.finish()
        await observing
        task = nil
        switch outcome {
        case let .success(url):
            phase = isTerminating ? .idle : .finished(url)
        case .failure(is CancellationError):
            phase = .idle
        case let .failure(ExportError.passthroughNeedsFallback(reason)):
            phase = .idle
            if !isTerminating { fallback = Fallback(reason: reason, job: originalJob, triedSnap: triedSnap) }
        case .failure(ExportError.sourceChanged):
            phase = .idle
            if !isTerminating {
                failure = Failure(message: ExportError.sourceChanged.localizedDescription, changedSource: job.source.fingerprint)
            }
        case let .failure(error):
            phase = .idle
            if !isTerminating { failure = Self.failure(for: error) }
        }
    }

    private func observe(_ updates: AsyncStream<ExportProgress>) async {
        for await update in updates {
            guard case var .running(running) = phase else { continue }
            running.progress = update
            phase = .running(running)
        }
    }

    static func failure(for error: any Error) -> Failure {
        if case let .ffmpegFailed(details) = error as? ExportError {
            return Failure(message: "ffmpeg couldn’t export the clip.", details: details.isEmpty ? nil : details)
        }
        return Failure(message: error.localizedDescription)
    }

    // MARK: Termination

    func beginTermination() {
        isTerminating = true
        request = nil
        fallback = nil
        cancel()
        task?.cancel()
    }

    /// Quitting waits for ffmpeg to stop and the partial file to be removed.
    func finishForTermination() async {
        beginTermination()
        await task?.value
    }

    // MARK: Save panel

    private final class SavePanelDelegate: NSObject, NSOpenSavePanelDelegate {
        var destination: ExportEngine.Destination?

        func panel(_ sender: Any, validate url: URL) throws {
            destination = ExportEngine.Destination(url)
        }
    }

    static func runSavePanel(folder: URL, name: String, container: ExportContainer) -> ExportEngine.Destination? {
        let panel = NSSavePanel()
        let delegate = SavePanelDelegate()
        panel.delegate = delegate
        panel.directoryURL = folder
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [container == .mp4 ? .mpeg4Movie : .quickTimeMovie]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.prompt = "Export"
        panel.message = "Choose where to save the exported clip."
        guard panel.runModal() == .OK, let url = panel.url, let destination = delegate.destination,
              destination.url == url.standardizedFileURL else { return nil }
        return destination
    }
}
