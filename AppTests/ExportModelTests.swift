import Foundation
import Synchronization
import Testing
import VidClipXCore
@testable import VidClipX

/// The Export sheet and background export in `ExportModel` (spec §4.7), with a stand-in runner.
@MainActor
@Suite struct ExportModelTests {
    final class FakeRun: Sendable {
        private struct State {
            var jobs: [ExportEngine.Job] = []
            var hold = false
            var released = false
            var sawCancellation = false
            var failure: ExportError?
        }

        private let state = Mutex(State())

        var jobs: [ExportEngine.Job] { state.withLock { $0.jobs } }
        var sawCancellation: Bool { state.withLock { $0.sawCancellation } }
        var hold: Bool {
            get { state.withLock { $0.hold } }
            set { state.withLock { $0.hold = newValue } }
        }
        var failure: ExportError? {
            get { state.withLock { $0.failure } }
            set { state.withLock { $0.failure = newValue } }
        }

        func release() { state.withLock { $0.released = true } }

        func run(_ job: ExportEngine.Job, progress: @Sendable (ExportProgress) -> Void) async throws -> URL {
            let hold = state.withLock { state in
                state.jobs.append(job)
                return state.hold
            }
            progress(ExportProgress(fraction: 0.25, speed: 2))
            while hold, !state.withLock({ $0.released }) {
                do {
                    try await Task.sleep(for: .milliseconds(5))
                } catch {
                    state.withLock { $0.sawCancellation = true }
                    throw error
                }
            }
            if let failure { throw failure }
            return job.destination
        }
    }

    @MainActor
    final class Harness {
        let editor: EditorFixture
        let settings: DownloadSettingsModel
        let library: LibraryModel
        let run = FakeRun()
        let model: ExportModel
        var chosen: (folder: URL, name: String, container: ExportContainer)?
        var destination: URL?
        var revealed: [URL] = []

        init(toolsReady: Bool = true) throws {
            editor = try EditorFixture()
            settings = DownloadSettingsModel(defaults: UserDefaults(suiteName: editor.suite)!)
            settings.libraryFolder = editor.root.appending(path: "Library", directoryHint: .isDirectory)
            library = LibraryModel(settings: settings)
            let run = run
            weak var harness: Harness?
            model = ExportModel(
                editor: editor.model, library: library,
                makeRun: { toolsReady ? { @Sendable job, progress in try await run.run(job, progress: progress) } : nil },
                chooseDestination: { folder, name, container in
                    harness?.chosen = (folder, name, container)
                    return harness?.destination.map(ExportEngine.Destination.init)
                },
                reveal: { url in harness?.revealed.append(url) }
            )
            harness = self
        }

        /// Opens the fixture's 2 s source and keeps frames 0–23 and 30–40.
        func openWithRanges() async throws {
            editor.model.open(try editor.file("clip.mp4"))
            try await #require(editor.eventually { self.editor.model.isReady })
            editor.model.addRange(frames: 0, through: 23)
            editor.model.addRange(frames: 30, through: 40)
        }
    }

    @Test func targetBitrateClampsBeforeIntegerConversion() throws {
        let model = try Harness().model
        model.setTargetBitrate(megabits: 10_000_000_000_000_000)
        #expect(model.options.quality == .bitrate(kilobits: ExportQuality.bitrateRange.upperBound))
        model.setTargetBitrate(megabits: -.infinity)
        #expect(model.options.quality == .bitrate(kilobits: ExportQuality.bitrateRange.lowerBound))
        model.setTargetBitrate(megabits: 8.125)
        #expect(model.options.quality == .bitrate(kilobits: 8_125))
        model.setTargetBitrate(megabits: .nan)
        #expect(model.options.quality == .bitrate(kilobits: 8_125))
        model.setTargetBitrate(megabits: .infinity)
        #expect(model.options.quality == .bitrate(kilobits: ExportQuality.bitrateRange.upperBound))
    }

    @Test func theSheetOpensWithTheDefaultPresetAndPassthroughDisabled() async throws {
        let harness = try Harness()
        #expect(!harness.model.canExport)
        harness.model.showSheet()
        #expect(!harness.model.isSheetPresented)

        harness.editor.model.open(try harness.editor.file("clip.mp4"))
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        // A source without ranges has nothing to export.
        #expect(!harness.model.canExport)
        harness.editor.model.addRange(frames: 0, through: 23)
        #expect(harness.model.canExport)

        harness.model.showSheet()
        let request = try #require(harness.model.request)
        #expect(harness.model.isSheetPresented)
        #expect(harness.model.options == ExportOptions(mode: .h264, resolution: .source, quality: .constantQuality(65)))
        #expect(request.source.url == harness.editor.model.media?.source)
        #expect(request.edit == harness.editor.model.edit)
        #expect(request.title == "clip")
        let passthrough = harness.model.availability(of: .passthrough)
        #expect(!passthrough.isAvailable)
        #expect(passthrough.reason?.isEmpty == false)
        #expect(harness.model.availability(of: .h264).isAvailable)
        #expect(harness.model.availability(of: .hevc).isAvailable)

        harness.model.dismissSheet()
        #expect(!harness.model.isSheetPresented)
    }

    @Test func optionsTheSourceCantUseFallBackWhenTheSheetOpens() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        // The fixture is 320×180 at 24 fps.
        harness.model.options = ExportOptions(
            mode: .hevc, resolution: .p1080, frameRate: .fixed(FrameRate(numerator: 60, denominator: 1)!), container: .mov
        )
        harness.model.showSheet()
        #expect(harness.model.options == ExportOptions(mode: .hevc, resolution: .source, frameRate: .source, container: .mov))
    }

    @Test func theSavePanelDefaultsToTheTitleInLibraryExports() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()

        // Cancelling the save panel returns to the sheet.
        harness.model.chooseDestinationAndExport()
        let chosen = try #require(harness.chosen)
        let exports = harness.settings.libraryFolder.appending(path: "Exports", directoryHint: .isDirectory)
        #expect(chosen.folder == exports)
        #expect(chosen.name == "clip (clip).mp4")
        #expect(chosen.container == .mp4)
        #expect(FileManager.default.fileExists(atPath: exports.path))
        #expect(harness.model.isSheetPresented)
        #expect(harness.run.jobs.isEmpty)

        harness.model.options.container = .mov
        harness.model.options.mode = .hevc
        let destination = exports.appending(path: "Picked.mov")
        harness.destination = destination
        harness.model.chooseDestinationAndExport()
        #expect(harness.chosen?.name == "clip (clip).mov")
        #expect(!harness.model.isSheetPresented)
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        let job = try #require(harness.run.jobs.first)
        #expect(job.destination == destination)
        #expect(job.options.mode == .hevc)
        #expect(job.options.container == .mov)
        #expect(job.edit.ranges.count == 2)
        // Export reads the original, never the preview.
        #expect(job.source.url == harness.editor.model.media?.source)
        #expect(job.source.url != harness.editor.model.media?.previewURL)
    }

    @Test func progressShowsWhileRunningAndRevealShowsTheFinishedFile() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.run.hold = true
        let destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.showSheet()
        harness.destination = destination
        harness.model.chooseDestinationAndExport()

        try await #require(harness.editor.eventually { harness.model.running?.progress.fraction == 0.25 })
        #expect(harness.model.isExporting)
        #expect(!harness.model.canExport)
        #expect(harness.model.running?.destination == destination)
        // The editor stays usable during an export.
        harness.editor.model.addRange(frames: 44, through: 46)
        #expect(harness.editor.model.edit.ranges.count == 3)
        #expect(harness.run.jobs.first?.edit.ranges.count == 2)

        harness.run.release()
        try await #require(harness.editor.eventually { harness.model.finishedURL == destination })
        #expect(!harness.model.isExporting)
        #expect(harness.model.canExport)
        harness.model.revealInFinder()
        #expect(harness.revealed == [destination])
        harness.model.clearFinished()
        #expect(harness.model.phase == .idle)
    }

    @Test func cancellingStopsTheRunner() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.run.hold = true
        harness.model.start(ExportEngine.Job(
            source: ExportSource(media: try #require(harness.editor.model.media)), edit: harness.editor.model.edit,
            options: .default, destination: harness.editor.root.appending(path: "out.mp4")
        ))
        try await #require(harness.editor.eventually { harness.model.running?.progress.fraction != nil })
        harness.model.cancel()
        #expect(harness.model.isCancelling)
        try await #require(harness.editor.eventually { harness.model.phase == .idle })
        #expect(harness.run.sawCancellation)
        #expect(harness.model.failure == nil)
        #expect(!harness.model.hasPendingTask)
    }

    @Test func failuresAreShownWithFFmpegsOutput() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.run.failure = .ffmpegFailed("Error while opening encoder")
        harness.model.showSheet()
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.failure != nil })
        #expect(harness.model.failure?.details == "Error while opening encoder")
        #expect(harness.model.phase == .idle)
    }

    @Test func missingToolsAreReported() async throws {
        let harness = try Harness(toolsReady: false)
        try await harness.openWithRanges()
        harness.model.showSheet()
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        #expect(harness.model.failure?.message.contains("Settings → Tools") == true)
        #expect(harness.run.jobs.isEmpty)
    }

    @Test func quittingWaitsForTheExportToStop() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.run.hold = true
        harness.model.showSheet()
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.isExporting })
        await harness.model.finishForTermination()
        #expect(harness.run.sawCancellation)
        #expect(!harness.model.hasPendingTask)
        #expect(!harness.model.canExport)
    }
}
