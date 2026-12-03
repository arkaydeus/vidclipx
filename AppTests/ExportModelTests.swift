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
            var shouldValidate = false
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
        var shouldValidate: Bool {
            get { state.withLock { $0.shouldValidate } }
            set { state.withLock { $0.shouldValidate = newValue } }
        }

        func release() { state.withLock { $0.released = true } }

        func run(_ job: ExportEngine.Job, progress: @Sendable (ExportProgress) -> Void) async throws -> URL {
            let hold = state.withLock { state in
                state.jobs.append(job)
                return state.hold
            }
            progress(ExportProgress(fraction: 0.25, speed: 2))
            var validating = false
            while hold, !state.withLock({ $0.released }) {
                if shouldValidate, !validating {
                    progress(ExportProgress(fraction: 0.9, stage: .validating))
                    validating = true
                }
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
        var onChooseDestination: (() -> Void)?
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
                    harness?.onChooseDestination?()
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

    @Test func theSheetOpensWithPassthroughAsTheDefaultForH264() async throws {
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
        #expect(harness.model.options == ExportOptions(mode: .passthrough, resolution: .source, quality: .constantQuality(65)))
        #expect(request.source.url == harness.editor.model.media?.source)
        #expect(request.source.keyframePTS == [0, 6144, 12288, 18432])
        #expect(request.edit == harness.editor.model.edit)
        #expect(request.title == "clip")
        #expect(harness.model.availability(of: .passthrough).isAvailable)
        #expect(harness.model.availability(of: .h264).isAvailable)
        #expect(harness.model.availability(of: .hevc).isAvailable)

        harness.model.dismissSheet()
        #expect(!harness.model.isSheetPresented)
    }

    /// A probed VP9 source.
    static func vp9Request(edit: EditModel) -> ExportModel.Request {
        let probe = MediaProbe(
            streams: [MediaProbe.Stream(index: 0, codecType: "video", codecName: "vp9", width: 320, height: 180, rFrameRate: "24/1", timeBase: "1/1000")],
            format: MediaProbe.Format(formatName: "matroska,webm", duration: "2.000000")
        )
        return ExportModel.Request(
            source: ExportSource(url: URL(filePath: "/Videos/clip.webm"), info: MediaInfo(probe: probe)), edit: edit, title: "clip"
        )
    }

    @Test func otherCodecsShowPassthroughDisabledAndDefaultToH264UntilAnH264SourceReturns() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.present(Self.vp9Request(edit: harness.editor.model.edit))
        #expect(harness.model.options.mode == .h264)
        let passthrough = harness.model.availability(of: .passthrough)
        #expect(!passthrough.isAvailable)
        #expect(passthrough.reason == "Passthrough needs H.264 or HEVC video. This source is VP9.")
        harness.model.dismissSheet()

        // The preference for Passthrough survives the VP9 source.
        harness.model.showSheet()
        #expect(harness.model.options.mode == .passthrough)
        // A mode the user picks is kept for the next source that can use it.
        harness.model.options.mode = .hevc
        harness.model.dismissSheet()
        harness.model.present(Self.vp9Request(edit: harness.editor.model.edit))
        #expect(harness.model.options.mode == .hevc)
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

    @Test(arguments: [false, true])
    func showingAFallbackDoesNotChangeTheAutosave(audioOnly: Bool) async throws {
        let harness = try ProjectModelTests.Harness()
        let source = try harness.editor.file("clip.mp4")
        var info = Self.vp9Request(edit: EditModel()).source.info
        if audioOnly { info.video = nil }
        harness.editor.ingest.mediaInfoOverride = info
        try await harness.open(source)
        harness.editor.model.addRange(frames: 0, through: 20)
        let fingerprint = try #require(harness.editor.model.media?.record.fingerprint)
        let store = AutosaveStore(root: harness.autosaveRoot)
        try #require(harness.projects.flushAutosave())
        #expect(store.load(for: fingerprint)?.export.mode == .passthrough)

        harness.export.showSheet()
        #expect(harness.export.options.mode == .h264)
        #expect(!harness.projects.hasPendingAutosave)
        harness.export.dismissSheet()
        try #require(harness.projects.flushAutosave())
        #expect(store.load(for: fingerprint)?.export.mode == .passthrough)

        // An unrelated choice still saves without losing the original format.
        harness.export.showSheet()
        harness.export.options.container = .mov
        harness.export.dismissSheet()
        try #require(harness.projects.flushAutosave())
        #expect(store.load(for: fingerprint)?.export == ExportOptions(mode: .passthrough, container: .mov))

        let reopened = try ProjectModelTests.Harness(autosaveRoot: harness.autosaveRoot)
        try await reopened.open(source)
        #expect(reopened.export.optionsToSave == ExportOptions(mode: .passthrough, container: .mov))
    }

    @Test(arguments: [false, true])
    func finderProjectSwitchInvalidatesTheSheetAndDestinationPanel(sameSource: Bool) async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        let store = AutosaveStore(root: harness.editor.root.appending(path: "Autosave"))
        let defaults = try #require(UserDefaults(suiteName: harness.editor.suite))
        let projects = ProjectModel(
            editor: editor, export: harness.model, library: harness.library,
            recents: RecentFilesModel(defaults: defaults, key: RecentFilesModel.projectsKey),
            autosave: store
        )
        let delegate = DownloadTerminationDelegate()
        delegate.projects = projects
        delegate.mediaToolsReady = true
        try await harness.openWithRanges()
        let first = try #require(editor.media)
        harness.model.options.container = .mov
        let second = sameSource ? first.source : try harness.editor.file("other.mp4")
        let projectURL = harness.editor.root.appending(path: "Other.vidclipx")
        let preset = ExportOptions(mode: .hevc)
        try Project(source: ProjectSource(file: second), edit: EditModel(), export: preset).write(to: projectURL)

        harness.model.showSheet()
        #expect(harness.model.isSheetPresented)
        harness.destination = harness.editor.root.appending(path: "clip.mov")
        harness.onChooseDestination = { delegate.openURL(projectURL) }
        harness.model.chooseDestinationAndExport()
        #expect(!harness.model.isSheetPresented)
        #expect(harness.model.phase == .idle)
        try await #require(harness.editor.eventually { projects.documentURL == projectURL })
        #expect(harness.model.optionsToSave == preset)
        try #require(projects.flushAutosave())
        let secondFingerprint = try #require(editor.media?.record.fingerprint)
        #expect(store.load(for: secondFingerprint)?.export == preset)
        if !sameSource { #expect(store.load(for: first.record.fingerprint)?.export.container == .mov) }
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

    @Test func aPassthroughThatNeedsAFallbackOffersSnapToKeyframes() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.run.failure = .passthroughNeedsFallback("22 frames decoded instead of 24.")
        harness.model.showSheet()
        let destination = harness.editor.root.appending(path: "out.mp4")
        harness.destination = destination
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.fallback != nil })
        let fallback = try #require(harness.model.fallback)
        #expect(fallback.reason == "22 frames decoded instead of 24.")
        #expect(fallback.canSnap)
        #expect(fallback.reencodeMode == .h264)
        #expect(harness.model.failure == nil)
        #expect(harness.model.phase == .idle)

        // Keyframes every 12 frames: 0–23 stays, 30–40 widens to 24 through the end (frame 47).
        harness.run.failure = nil
        // SwiftUI can dismiss the binding before calling the button with its presented value.
        harness.model.dismissFallback()
        harness.model.snapToKeyframes(fallback)
        #expect(harness.model.fallback == nil)
        try await #require(harness.editor.eventually { harness.model.finishedURL == destination })
        let job = try #require(harness.run.jobs.last)
        #expect(job.destination == destination)
        #expect(job.options.mode == .passthrough)
        #expect(job.edit.ranges.map(\.start) == [.zero, RationalTime(value: 1, timescale: 1)])
        #expect(job.edit.ranges.map(\.end) == [RationalTime(value: 1, timescale: 1), RationalTime(value: 2, timescale: 1)])
        // The editor's own edit is unchanged.
        #expect(harness.editor.model.edit.ranges[1].start == RationalTime(value: 30, timescale: 24))
    }

    @Test func fullReencodeRetriesTheSameDestinationWithTheSourceCodec() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()
        var request = try #require(harness.model.request)
        request.source.info.video?.codec = "hevc"
        request.source.info.video?.width = 1920
        request.source.info.video?.height = 1080
        request.source.info.video?.frameRate = FrameRate(numerator: 60, denominator: 1)
        harness.model.options = ExportOptions(
            mode: .h264, resolution: .p720, quality: .constantQuality(40),
            frameRate: .fixed(try #require(FrameRate(numerator: 30, denominator: 1))), container: .mov
        )
        harness.model.present(request)
        harness.model.options.mode = .passthrough
        harness.destination = harness.editor.root.appending(path: "out.mov")
        harness.run.failure = .passthroughNeedsFallback("Apple players can’t play HEVC that mixes copied video with video re-encoded at the cuts.")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.fallback != nil })
        let original = try #require(harness.run.jobs.first)
        #expect(original.options.resolution == .p720)

        let fallback = try #require(harness.model.fallback)
        harness.run.failure = .passthroughNeedsFallback("Snap failed.")
        harness.model.snapToKeyframes(fallback)
        try await #require(harness.editor.eventually { harness.model.fallback?.reason == "Snap failed." })
        #expect(harness.run.jobs.last?.edit != original.edit)
        let afterSnap = try #require(harness.model.fallback)
        #expect(!afterSnap.canSnap)

        harness.model.dismissFallback()
        harness.run.failure = nil
        harness.model.fullReencode(afterSnap)
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        let job = try #require(harness.run.jobs.last)
        #expect(harness.run.jobs.count == 3)
        var expected = original
        expected.options = ExportOptions(mode: .hevc, resolution: .source, quality: .constantQuality(65), frameRate: .source, container: .mov)
        #expect(job == expected)

        // Cancel leaves nothing running.
        harness.run.failure = .passthroughNeedsFallback("Check failed.")
        harness.model.start(ExportEngine.Job(
            source: job.source, edit: job.edit, options: ExportOptions(), destination: harness.editor.root.appending(path: "again.mp4")
        ))
        try await #require(harness.editor.eventually { harness.model.fallback != nil })
        harness.model.dismissFallback()
        #expect(harness.model.fallback == nil)
        #expect(harness.model.phase == .idle)
        #expect(harness.run.jobs.count == 4)
    }

    @Test func alreadyAlignedCutsCantSnap() throws {
        let probe = MediaProbe(
            streams: [MediaProbe.Stream(index: 0, codecType: "video", codecName: "h264", rFrameRate: "24/1", timeBase: "1/12288")],
            format: MediaProbe.Format(formatName: "mov,mp4,m4a,3gp,3g2,mj2", duration: "2.000000")
        )
        let source = ExportSource(url: URL(filePath: "/v.mp4"), info: MediaInfo(probe: probe), keyframePTS: [0, 6144, 12288, 18432])
        let edit = EditModel(ranges: [KeepRange(start: .zero, end: RationalTime(value: 1, timescale: 1))])
        let fallback = ExportModel.Fallback(reason: "x", job: ExportEngine.Job(source: source, edit: edit, options: .default, destination: URL(filePath: "/o.mp4")))
        #expect(!fallback.canSnap)
    }

    @Test func theToolbarShowsTheCheckingStage() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        #expect(!harness.model.isValidating)
        harness.run.hold = true
        harness.model.showSheet()
        let destination = harness.editor.root.appending(path: "out.mp4")
        harness.destination = destination
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.running?.progress.fraction == 0.25 })
        #expect(!harness.model.isValidating)
        harness.run.shouldValidate = true
        try await #require(harness.editor.eventually { harness.model.isValidating })
        #expect(harness.model.running?.progress.fraction == 0.9)
        harness.run.release()
        try await #require(harness.editor.eventually { harness.model.finishedURL == destination })
        #expect(!harness.model.isValidating)
    }

    @Test func passthroughExplanationMakesAudioCopyConditionalAndOmitsItForSilentVideo() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()
        var request = try #require(harness.model.request)
        let audio = MediaProbe.Stream(index: 1, codecType: "audio", codecName: "aac")
        let streams = request.source.info.probe.streams.filter { $0.codecType == "video" } + [audio]
        request.source.info = MediaInfo(probe: MediaProbe(streams: streams, format: request.source.info.probe.format))
        request.edit.setDefaultFade(.zero)
        #expect(ExportSheet.explanation(request, mode: .passthrough).contains("Audio is copied when packet timing allows it, or encoded to AAC."))
        request.edit.setDefaultFade(RationalTime(value: 1, timescale: 50))
        #expect(ExportSheet.explanation(request, mode: .passthrough).contains("encoded to AAC with your gains and fades"))
        request.source.info.audio = nil
        #expect(!ExportSheet.explanation(request, mode: .passthrough).localizedCaseInsensitiveContains("audio"))
        #expect(!ExportSheet.explanation(request, mode: .h264).localizedCaseInsensitiveContains("audio"))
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
