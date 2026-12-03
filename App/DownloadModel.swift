import Foundation
import Observation
import VidClipXCore

/// Drives one download at a time: metadata fetch → Download sheet → download → library.
@MainActor
@Observable
final class DownloadModel {
    enum Phase: Equatable {
        case idle
        case fetchingMetadata(URL)
        case choosing(Choice)
        case downloading(ActiveDownload)
        case finalizing(ActiveDownload)
        /// Cancel was requested; waiting for yt-dlp to exit and partial files to be removed.
        case cancelling(ActiveDownload)
    }

    struct Choice: Equatable {
        var url: URL
        var metadata: VideoMetadata
        var options: [QualityOption]
        var selectedID: QualityOption.ID?

        var selectedOption: QualityOption? { options.first { $0.id == selectedID } }
    }

    struct ActiveDownload: Equatable {
        var url: URL
        var title: String
        var thumbnail: URL?
        var qualityLabel: String
        var progress: DownloadProgress
    }

    /// Another URL arrived while a download was running.
    struct Conflict: Equatable {
        var url: URL
        var currentTitle: String
    }

    struct PresentedError: Identifiable, Equatable {
        let id = UUID()
        var title: String
        var message: String
        /// yt-dlp's stderr, verbatim.
        var details: String?
        /// The failure looks like a site change that a newer yt-dlp fixes.
        var suggestsUpdatingYtDlp = false
    }

    /// The one sheet the main window shows at a time.
    enum Sheet: Identifiable, Equatable {
        case download
        case error(PresentedError)

        var id: String {
            switch self {
            case .download: "download"
            case let .error(error): error.id.uuidString
            }
        }
    }

    private(set) var phase: Phase = .idle
    private var errors: [PresentedError] = []
    var error: PresentedError? { errors.first }
    var conflict: Conflict?
    /// Starts once the running download ends ("Wait" in the conflict alert).
    private(set) var queuedURL: URL?

    private let settings: DownloadSettingsModel
    private let library: LibraryModel
    private let fetch: @Sendable (Downloader, URL) async throws -> VideoMetadata
    private let makeDownloader: @MainActor () throws -> Downloader?
    private var task: Task<Void, Never>?
    private var fetchID: UUID?
    private var isTerminating = false

    var hasPendingTask: Bool { task != nil }
    /// Called with the published file when a download finishes.
    var onFinished: ((URL) -> Void)?
    private weak var finishedDownloadEditor: EditorModel?

    init(
        settings: DownloadSettingsModel, library: LibraryModel,
        fetch: @escaping @Sendable (Downloader, URL) async throws -> VideoMetadata = {
            try await $0.fetchMetadata(for: $1)
        },
        makeDownloader: @escaping @MainActor () throws -> Downloader?
    ) {
        self.settings = settings
        self.library = library
        self.makeDownloader = makeDownloader
        self.fetch = fetch
    }

    var activeDownload: ActiveDownload? {
        switch phase {
        case let .downloading(download), let .finalizing(download), let .cancelling(download): download
        default: nil
        }
    }

    var isCancelling: Bool {
        if case .cancelling = phase { true } else { false }
    }

    var canCancelDownload: Bool {
        if case .downloading = phase { true } else { false }
    }

    var sheet: Sheet? {
        if let error { return .error(error) }
        switch phase {
        case .fetchingMetadata, .choosing: return .download
        default: return nil
        }
    }

    /// Clears an error, or backs out of the Download sheet.
    func dismissSheet() {
        if error != nil {
            errors.removeFirst()
        } else {
            cancelChoice()
        }
    }

    // MARK: Starting

    /// Handles text from the URL field. Returns false (and shows why) when it isn't a web URL.
    @discardableResult
    func submit(_ text: String) -> Bool {
        guard let url = DownloadURL.parse(text) else {
            present(PresentedError(
                title: "That isn’t a video address",
                message: "Paste the web address (http:// or https://) of a video page, such as a YouTube link."
            ))
            return false
        }
        request(url)
        return true
    }

    /// A URL was pasted or dropped. Never runs two downloads at once: while one is running,
    /// the user is asked whether to cancel it or wait.
    func request(_ url: URL) {
        guard !isTerminating else { return }
        switch phase {
        case .idle, .fetchingMetadata, .choosing:
            fetchMetadata(url)
        case let .downloading(current), let .finalizing(current), let .cancelling(current):
            conflict = Conflict(url: url, currentTitle: current.title)
        }
    }

    /// Answers the conflict alert.
    func resolveConflict(cancelCurrent: Bool) {
        guard let conflict else { return }
        self.conflict = nil
        guard activeDownload != nil else {
            request(conflict.url)
            return
        }
        queuedURL = conflict.url
        if cancelCurrent { cancelDownload() }
    }

    func select(_ option: QualityOption.ID?) {
        guard case var .choosing(choice) = phase else { return }
        choice.selectedID = option
        phase = .choosing(choice)
    }

    func cancelChoice() {
        switch phase {
        case .fetchingMetadata, .choosing:
            task?.cancel()
            phase = .idle
        default:
            break
        }
    }

    // MARK: Metadata

    private func fetchMetadata(_ url: URL) {
        let previous = task
        previous?.cancel()
        let downloader: Downloader
        do {
            guard let made = try makeDownloader() else {
                phase = .idle
                present(Self.toolsNotReady)
                return
            }
            downloader = made
        } catch {
            phase = .idle
            present(PresentedError(title: "Couldn’t prepare yt-dlp", message: error.localizedDescription))
            return
        }

        let id = UUID()
        fetchID = id
        phase = .fetchingMetadata(url)
        task = Task {
            // A replacement waits for the cancelled subprocess to be reaped.
            await previous?.value
            guard fetchID == id, !Task.isCancelled else {
                if fetchID == id { finishFetch() }
                return
            }
            defer { if fetchID == id { finishFetch() } }

            do {
                let metadata = try await fetch(downloader, url)
                guard fetchID == id, !Task.isCancelled else { return }
                let options = QualityPlanner.options(for: metadata)
                let selected = QualityPlanner.defaultOption(in: options, preferred: settings.defaultQuality)
                phase = .choosing(Choice(url: url, metadata: metadata, options: options, selectedID: selected?.id))
            } catch {
                guard fetchID == id, !Task.isCancelled, !(error is CancellationError) else { return }
                phase = .idle
                present(Self.presentable(error, title: "Couldn’t get video info"))
            }
        }
    }

    private func finishFetch() {
        fetchID = nil
        task = nil
    }

    // MARK: Downloading

    func startDownload() {
        guard !isTerminating, case let .choosing(choice) = phase, let option = choice.selectedOption else { return }
        let downloader: Downloader
        do {
            guard let made = try makeDownloader() else {
                present(Self.toolsNotReady)
                return
            }
            downloader = made
        } catch {
            phase = .idle
            present(PresentedError(title: "Couldn’t prepare yt-dlp", message: error.localizedDescription))
            return
        }
        let request = DownloadRequest(
            url: choice.url, videoID: choice.metadata.id, title: choice.metadata.title,
            formatSelector: option.formatSelector, extractAudio: option.extractAudio, libraryFolder: settings.libraryFolder
        )
        phase = .downloading(ActiveDownload(
            url: choice.url, title: choice.metadata.title, thumbnail: choice.metadata.thumbnail,
            qualityLabel: option.label, progress: .starting
        ))
        task = Task { await run(downloader, request) }
    }

    /// SIGTERM, then SIGKILL after the grace period; returns to idle once partial files are gone.
    func cancelDownload() {
        guard case let .downloading(download) = phase else { return }
        phase = .cancelling(download)
        task?.cancel()
    }

    func openFinishedDownloads(in editor: EditorModel) {
        finishedDownloadEditor = editor
    }

    private func run(_ downloader: Downloader, _ downloadRequest: DownloadRequest) async {
        let (updates, continuation) = AsyncStream.makeStream(
            of: DownloadProgress.self, bufferingPolicy: .bufferingNewest(1)
        )
        async let observing: Void = observe(updates)
        let outcome: Result<URL, any Error>
        do {
            outcome = .success(try await downloader.download(downloadRequest) { @Sendable update in
                continuation.yield(update)
            })
        } catch {
            outcome = .failure(error)
        }
        continuation.finish()
        await observing

        switch outcome {
        case let .success(file):
            if let download = activeDownload { phase = .finalizing(download) }
            if !isTerminating { await library.refresh() }
            if !isTerminating {
                if finishedDownloadEditor?.blocksDownloadAutoOpen != true {
                    if library.folder == downloadRequest.libraryFolder {
                        library.select(fileNamed: file.lastPathComponent)
                    }
                    finishedDownloadEditor?.open(file)
                }
                onFinished?(file)
            }
        case .failure(is CancellationError):
            break
        case let .failure(error):
            present(Self.presentable(error, title: "Download failed"))
        }
        phase = .idle
        task = nil
        if let next = queuedURL {
            queuedURL = nil
            request(next)
        }
    }

    func beginTermination() {
        isTerminating = true
        queuedURL = nil
        conflict = nil
        cancelDownload()
        task?.cancel()
    }

    /// Quitting waits for the downloader to reap its process and remove its staging files.
    func finishForTermination() async {
        beginTermination()
        await task?.value
    }

    private func observe(_ updates: AsyncStream<DownloadProgress>) async {
        for await update in updates {
            guard case var .downloading(download) = phase else { continue }
            download.progress = update
            phase = .downloading(download)
        }
    }

    // MARK: Errors

    private static var toolsNotReady: PresentedError { PresentedError(
        title: "Tools aren’t ready",
        message: "VidClipX needs its managed tools before it can download. Install them in Settings → Tools."
    ) }

    private func present(_ error: PresentedError) { errors.append(error) }

    static func presentable(_ error: any Error, title: String) -> PresentedError {
        if case let .ytDlpFailed(failure) = error as? DownloadError {
            return PresentedError(
                title: title,
                message: failure.exitDescription,
                details: failure.stderr.isEmpty ? nil : failure.stderr,
                suggestsUpdatingYtDlp: failure.looksLikeExtractorBreakage
            )
        }
        return PresentedError(title: title, message: error.localizedDescription)
    }
}
