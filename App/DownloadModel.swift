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
    private(set) var error: PresentedError?
    var conflict: Conflict?
    /// Starts once the running download ends ("Wait" in the conflict alert).
    private(set) var queuedURL: URL?

    private let settings: DownloadSettingsModel
    private let library: LibraryModel
    private let makeDownloader: @MainActor () throws -> Downloader?
    private var task: Task<Void, Never>?

    init(
        settings: DownloadSettingsModel, library: LibraryModel,
        makeDownloader: @escaping @MainActor () throws -> Downloader?
    ) {
        self.settings = settings
        self.library = library
        self.makeDownloader = makeDownloader
    }

    var activeDownload: ActiveDownload? {
        switch phase {
        case let .downloading(download), let .cancelling(download): download
        default: nil
        }
    }

    var isCancelling: Bool {
        if case .cancelling = phase { true } else { false }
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
            error = nil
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
        switch phase {
        case .idle:
            fetchMetadata(url)
        case .fetchingMetadata, .choosing:
            task?.cancel()
            fetchMetadata(url)
        case let .downloading(current), let .cancelling(current):
            conflict = Conflict(url: url, currentTitle: current.title)
        }
    }

    /// Answers the conflict alert.
    func resolveConflict(cancelCurrent: Bool) {
        guard let conflict else { return }
        self.conflict = nil
        guard activeDownload != nil else {
            fetchMetadata(conflict.url)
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
            task = nil
            phase = .idle
        default:
            break
        }
    }

    // MARK: Metadata

    private func fetchMetadata(_ url: URL) {
        let downloader: Downloader
        do {
            guard let made = try makeDownloader() else {
                present(PresentedError(
                    title: "Tools aren’t ready",
                    message: "VidClipX needs its managed tools before it can download. Install them in Settings → Tools."
                ))
                return
            }
            downloader = made
        } catch {
            present(PresentedError(title: "Couldn’t prepare yt-dlp", message: error.localizedDescription))
            return
        }
        phase = .fetchingMetadata(url)
        task = Task {
            do {
                let metadata = try await downloader.fetchMetadata(for: url)
                guard phase == .fetchingMetadata(url) else { return }
                let options = QualityPlanner.options(for: metadata)
                let selected = QualityPlanner.defaultOption(in: options, preferred: settings.defaultQuality)
                phase = .choosing(Choice(url: url, metadata: metadata, options: options, selectedID: selected?.id))
            } catch {
                guard phase == .fetchingMetadata(url), !(error is CancellationError) else { return }
                phase = .idle
                present(Self.presentable(error, title: "Couldn’t get video info"))
            }
        }
    }

    // MARK: Downloading

    func startDownload() {
        guard case let .choosing(choice) = phase, let option = choice.selectedOption else { return }
        let downloader: Downloader
        do {
            guard let made = try makeDownloader() else { return }
            downloader = made
        } catch {
            phase = .idle
            present(PresentedError(title: "Couldn’t prepare yt-dlp", message: error.localizedDescription))
            return
        }
        let request = DownloadRequest(
            url: choice.url, videoID: choice.metadata.id,
            formatSelector: option.formatSelector, libraryFolder: settings.libraryFolder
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

    private func run(_ downloader: Downloader, _ request: DownloadRequest) async {
        let (updates, continuation) = AsyncStream.makeStream(
            of: DownloadProgress.self, bufferingPolicy: .bufferingNewest(1)
        )
        async let observing: Void = observe(updates)
        let outcome: Result<URL, any Error>
        do {
            outcome = .success(try await downloader.download(request) { @Sendable update in
                continuation.yield(update)
            })
        } catch {
            outcome = .failure(error)
        }
        continuation.finish()
        await observing

        phase = .idle
        task = nil
        switch outcome {
        case let .success(file):
            await library.refresh()
            library.select(fileNamed: file.lastPathComponent)
        case .failure(is CancellationError):
            break
        case let .failure(error):
            present(Self.presentable(error, title: "Download failed"))
        }
        if let next = queuedURL {
            queuedURL = nil
            fetchMetadata(next)
        }
    }

    private func observe(_ updates: AsyncStream<DownloadProgress>) async {
        for await update in updates {
            guard case var .downloading(download) = phase else { continue }
            download.progress = update
            phase = .downloading(download)
        }
    }

    // MARK: Errors

    private func present(_ error: PresentedError) { self.error = error }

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
