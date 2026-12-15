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

        /// `startsEmpty`: sources open with no sections, for tests that add their own.
        init(toolsReady: Bool = true, startsEmpty: Bool = true, runExport: ExportModel.Run? = nil) throws {
            editor = try EditorFixture(startsEmpty: startsEmpty)
            settings = DownloadSettingsModel(defaults: UserDefaults(suiteName: editor.suite)!)
            settings.libraryFolder = editor.root.appending(path: "Library", directoryHint: .isDirectory)
            library = LibraryModel(settings: settings)
            let run = run
            weak var harness: Harness?
            model = ExportModel(
                editor: editor.model, library: library,
                makeRun: {
                    guard toolsReady else { return nil }
                    return runExport ?? { @Sendable job, progress in try await run.run(job, progress: progress) }
                },
                chooseDestination: { folder, name, container in
                    harness?.chosen = (folder, name, container)
                    harness?.onChooseDestination?()
                    return harness?.destination.map(ExportEngine.Destination.init)
                },
                reveal: { url in harness?.revealed.append(url) }
            )
            harness = self
        }

        /// Exports to `out.mp4` and waits for the runner's sourceChanged failure.
        func failWithChangedSource() async throws -> ExportModel.Failure {
            run.failure = .sourceChanged
            model.showSheet()
            destination = editor.root.appending(path: "out.mp4")
            model.chooseDestinationAndExport()
            try await #require(editor.eventually { self.model.failure != nil })
            return try #require(model.failure)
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
        let harness = try Harness(startsEmpty: false)
        #expect(!harness.model.canExport)
        harness.model.showSheet()
        #expect(!harness.model.isSheetPresented)

        harness.editor.model.open(try harness.editor.file("clip.mp4"))
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        // A newly opened source is one section covering all of it: Export works straight away.
        #expect(harness.editor.model.edit.ranges.count == 1)
        #expect(harness.model.canExport)
        // With every section deleted there is nothing to export, until Undo.
        harness.editor.model.deleteRange(id: harness.editor.model.edit.ranges[0].id)
        #expect(!harness.model.canExport)
        harness.editor.model.undoManager.undo()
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

    @Test func reopeningAfterASourceChangeKeepsTheLiveEditAndRefreshesAutosave() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        let autosave = AutosaveStore(root: harness.editor.root.appending(path: "autosave"))
        let projects = ProjectModel(editor: editor, export: harness.model, library: harness.library, autosave: autosave)
        try await harness.openWithRanges()
        let source = try #require(editor.media?.source)
        harness.run.failure = .sourceChanged
        harness.model.showSheet()
        harness.model.options.mode = .h264
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        editor.setMasterGain(Decibels(-4))
        let edit = editor.edit
        try Data("updated media".utf8).write(to: source)
        try await #require(harness.editor.eventually { harness.model.failure != nil })
        let failure = try #require(harness.model.failure)
        #expect(failure.message.contains("modified on disk"))
        #expect(failure.message.contains("Reopen"))
        #expect(harness.model.canReopen(failure))
        harness.model.reopen(failure)
        try await #require(harness.editor.eventually { editor.isReady && harness.editor.ingest.calls == 2 })
        let current = try SourceFingerprint.of(source)
        #expect(editor.media?.record.fingerprint == current)
        #expect(editor.edit == edit)
        #expect(harness.model.optionsToSave.mode == .h264)
        #expect(projects.flushAutosave())
        #expect(autosave.load(for: current)?.edit == edit)
        #expect(!harness.model.canReopen(failure))
    }

    /// Stands in for the project model, declining to replace the source when asked.
    @MainActor
    final class DecliningSession: EditorSessionDelegate {
        var declines = true
        func editorCanReplaceSource(_ editor: EditorModel) -> Bool { !declines }
        func editor(_ editor: EditorModel, validate project: ProjectModel.OpenRequest, for media: IngestedMedia) throws {}
        func editor(_ editor: EditorModel, restoredEditFor media: IngestedMedia, project: ProjectModel.OpenRequest?) -> EditModel? {
            nil
        }
        func editorDidOpenSource(_ editor: EditorModel) {}
        func editorEditDidChange(_ editor: EditorModel) {}
    }

    @Test func reopeningAShorterVersionKeepsTheEditAndItsAutosave() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        let autosave = AutosaveStore(root: harness.editor.root.appending(path: "autosave"))
        let projects = ProjectModel(editor: editor, export: harness.model, library: harness.library, autosave: autosave)
        try await harness.openWithRanges()
        let source = try #require(editor.media?.source)
        let opened = try #require(editor.media?.record.fingerprint)
        let edit = editor.edit
        #expect(projects.flushAutosave())
        let failure = try await harness.failWithChangedSource()
        // The replacement is 1 s long; the second section starts after it.
        try Data("shorter media".utf8).write(to: source)
        harness.editor.ingest.seconds = 1
        harness.model.reopen(failure)
        #expect(harness.model.failure == nil)
        try await #require(harness.editor.eventually { editor.isReady && harness.editor.ingest.calls == 2 })
        #expect(editor.media?.record.fingerprint == opened)
        #expect(editor.edit == edit)
        #expect(editor.replacementFailure?.message.contains("shorter") == true)
        #expect(projects.flushAutosave())
        #expect(autosave.load(for: opened)?.edit == edit)
        #expect(autosave.load(for: try SourceFingerprint.of(source)) == nil)
    }

    @Test func reopeningAPathThatNowLeadsToAnotherFileLeavesBothEditsAlone() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        let autosave = AutosaveStore(root: harness.editor.root.appending(path: "autosave"))
        let projects = ProjectModel(editor: editor, export: harness.model, library: harness.library, autosave: autosave)
        let other = try harness.editor.file("other.mp4")
        let otherFingerprint = try SourceFingerprint.of(other)
        let otherEdit = EditModel(ranges: [KeepRange(start: .zero, end: RationalTime(value: 1, timescale: 2))])
        try autosave.save(edit: otherEdit, export: .default, for: otherFingerprint)
        let otherAutosave = try Data(contentsOf: autosave.url(for: otherFingerprint))
        try await harness.openWithRanges()
        let source = try #require(editor.media?.source)
        let opened = try #require(editor.media?.record.fingerprint)
        let edit = editor.edit
        let failure = try await harness.failWithChangedSource()
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: other)
        #expect(harness.model.canReopen(failure))
        harness.model.reopen(failure)
        try await #require(harness.editor.eventually { editor.isReady && harness.editor.ingest.calls == 2 })
        #expect(editor.media?.source == source)
        #expect(editor.media?.record.fingerprint == opened)
        #expect(editor.edit == edit)
        #expect(editor.replacementFailure?.message.contains("another file") == true)
        #expect(projects.flushAutosave())
        #expect(try Data(contentsOf: autosave.url(for: otherFingerprint)) == otherAutosave)
        #expect(autosave.load(for: otherFingerprint)?.edit == otherEdit)
        #expect(autosave.load(for: opened)?.edit == edit)
    }

    @Test func reopeningAtAnotherFrameRateKeepsThePlayheadAndMarksAtTheSameTimes() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        try await harness.openWithRanges()
        let source = try #require(editor.media?.source)
        editor.seek(toSourceFrame: 30)
        try await #require(harness.editor.eventually { editor.playheadSourceFrame == 30 })
        editor.markIn = 36
        let edit = editor.edit
        let failure = try await harness.failWithChangedSource()
        try Data("updated media".utf8).write(to: source)
        harness.editor.ingest.frameRate = 48
        harness.model.reopen(failure)
        try await #require(harness.editor.eventually { editor.isReady && harness.editor.ingest.calls == 2 })
        #expect(editor.media?.frameGrid.rate == FrameRate("48"))
        #expect(editor.edit.ranges.map(\.start) == edit.ranges.map(\.start))
        #expect(editor.edit.ranges.map(\.end) == edit.ranges.map(\.end))
        // 1.5 s and 1.25 s on the 48 fps grid.
        #expect(editor.markIn == 72)
        try await #require(harness.editor.eventually { editor.playheadSourceFrame == 60 })
    }

    @Test func aDeclinedReopenKeepsTheFailureUntilTheEditorReopens() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        try await harness.openWithRanges()
        let session = DecliningSession()
        editor.session = session
        let source = try #require(editor.media?.source)
        let failure = try await harness.failWithChangedSource()
        try Data("updated media".utf8).write(to: source)
        harness.model.reopen(failure)
        #expect(harness.model.failure == failure)
        #expect(harness.editor.ingest.calls == 1)
        session.declines = false
        harness.model.reopen(failure)
        #expect(harness.model.failure == nil)
        try await #require(harness.editor.eventually { editor.isReady && harness.editor.ingest.calls == 2 })
        #expect(editor.media?.record.fingerprint == (try SourceFingerprint.of(source)))
    }

    @Test func reopenIsWithheldAfterSwitchingSourcesDuringTheExport() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        try await harness.openWithRanges()
        harness.run.hold = true
        harness.run.failure = .sourceChanged
        harness.model.showSheet()
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.running != nil })
        let other = try harness.editor.file("other.mp4")
        editor.open(other)
        try await #require(harness.editor.eventually { editor.isReady && harness.editor.ingest.calls == 2 })
        let edit = editor.edit
        harness.run.release()
        try await #require(harness.editor.eventually { harness.model.failure != nil })
        let failure = try #require(harness.model.failure)
        #expect(!harness.model.canReopen(failure))
        harness.model.reopen(failure)
        #expect(harness.editor.ingest.calls == 2)
        #expect(editor.media?.source.path == EditorModel.canonicalPath(other))
        #expect(editor.edit == edit)
    }

    @Test func aMissingSourceIsNotReportedAsModifiedAndOffersNoReopen() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        let source = try #require(harness.editor.model.media?.source)
        harness.run.failure = .sourceUnavailable(path: source.path)
        harness.model.showSheet()
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.failure != nil })
        let failure = try #require(harness.model.failure)
        #expect(failure.changedSource == nil)
        #expect(!failure.message.contains("modified"))
        #expect(failure.message.contains("can’t find or read"))
        #expect(!harness.model.canReopen(failure))
    }

    @Test func aReopenWhoseIngestFailsKeepsTheCurrentEdit() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        try await harness.openWithRanges()
        let source = try #require(editor.media?.source)
        let opened = try #require(editor.media?.record.fingerprint)
        let edit = editor.edit
        let failure = try await harness.failWithChangedSource()
        try FileManager.default.removeItem(at: source)
        harness.model.reopen(failure)
        try await #require(harness.editor.eventually { editor.isReady && editor.replacementFailure != nil })
        #expect(harness.editor.ingest.calls == 2)
        #expect(editor.media?.record.fingerprint == opened)
        #expect(editor.edit == edit)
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
        var request = try #require(harness.model.request)
        request.source.framePTS = (0..<48).map { Int64($0) * 512 }
        harness.model.present(request)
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

    /// The fixture as an HEVC Main source: keyframes every 12 frames, so 30–40 is cut off a keyframe.
    func presentHEVC(_ harness: Harness, profile: String = "Main") throws -> ExportModel.Request {
        harness.model.showSheet()
        var request = try #require(harness.model.request)
        request.source.info.video?.codec = "hevc"
        request.source.info.video?.profile = profile
        request.source.info.video?.width = 1920
        request.source.info.video?.height = 1080
        request.source.info.video?.frameRate = FrameRate(numerator: 60, denominator: 1)
        // A real ingest knows every frame's timestamp (48 frames at 24 fps), so the end of the
        // stream is a copy boundary.
        request.source.framePTS = (0..<48).map { Int64($0) * 512 }
        harness.model.present(request)
        return request
    }

    @Test func aFailedSnapStillOffersAFullReencodeToTheSameDestination() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.options = ExportOptions(
            mode: .h264, resolution: .p720, quality: .constantQuality(40),
            frameRate: .fixed(try #require(FrameRate(numerator: 30, denominator: 1))), container: .mov
        )
        let request = try presentHEVC(harness)
        harness.model.options.mode = .passthrough
        #expect(harness.model.effectiveBlockedStrategy == .snapToKeyframes)
        harness.destination = harness.editor.root.appending(path: "out.mov")
        // The snapped export fails its checks afterwards (for example an open-GOP source).
        harness.run.failure = .passthroughNeedsFallback("Snap failed.")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.fallback?.reason == "Snap failed." })
        let snappedJob = try #require(harness.run.jobs.first)
        #expect(snappedJob.edit != request.edit)
        #expect(snappedJob.options.resolution == .p720)
        let afterSnap = try #require(harness.model.fallback)
        #expect(!afterSnap.canSnap)
        #expect(afterSnap.reencodeMode == .hevc)

        harness.model.dismissFallback()
        harness.run.failure = nil
        harness.model.fullReencode(afterSnap)
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        let job = try #require(harness.run.jobs.last)
        #expect(harness.run.jobs.count == 2)
        var expected = snappedJob
        expected.edit = request.edit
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
        #expect(harness.run.jobs.count == 3)
    }

    // MARK: Blocked passthrough in the sheet

    @Test func hevcCutsOffKeyframesShowANoticeAndSnapWithoutADialog() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        let request = try presentHEVC(harness)
        #expect(harness.model.options.mode == .passthrough)
        let blocked = try #require(harness.model.blockedPassthrough)
        #expect(blocked.blocker.kind == .hevcCutsOffKeyframes)
        #expect(blocked.blocker.message.hasPrefix("HEVC cuts must be on keyframes to export without re-encoding"))
        #expect(blocked.canSnap)
        #expect(blocked.reencodeMode == .hevc)
        // 30–40 widens to 24–47: the start moves 6 frames (0.25 s), the end 7 (0.29 s).
        #expect(blocked.largestSnapShift == RationalTime(value: 7, timescale: 24))
        let title = ExportSheet.title(of: .snapToKeyframes, blocked: blocked, locale: Locale(identifier: "en_US"))
        #expect(title.contains("cuts move by up to 0.3 s"))
        #expect(ExportSheet.title(of: .fullReencode, blocked: blocked).contains("HEVC"))
        #expect(harness.model.blockedStrategy == .snapToKeyframes)

        let destination = harness.editor.root.appending(path: "out.mp4")
        harness.destination = destination
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL == destination })
        #expect(harness.model.fallback == nil)
        let job = try #require(harness.run.jobs.last)
        #expect(harness.run.jobs.count == 1)
        #expect(job.options.mode == .passthrough)
        #expect(job.edit == blocked.snappedEdit)
        #expect(job.edit.ranges.map(\.start) == [.zero, RationalTime(value: 1, timescale: 1)])
        #expect(job.edit.ranges.map(\.end) == [RationalTime(value: 1, timescale: 1), RationalTime(value: 2, timescale: 1)])
        // The snapped plan is the one the engine accepts.
        #expect(try SmartRenderPlanner.plan(source: request.source, edit: job.edit).blocker == nil)
        // The editor's own edit is unchanged.
        #expect(harness.editor.model.edit.ranges[1].start == RationalTime(value: 30, timescale: 24))
    }

    @Test(arguments: [ExportModel.BlockedStrategy.snapToKeyframes, .fullReencode])
    func aSingleGOPHEVCCutDispatchesTheChosenStrategy(strategy: ExportModel.BlockedStrategy) async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        var request = try presentHEVC(harness)
        request.edit = EditModel(ranges: [KeepRange(
            start: RationalTime(value: 13, timescale: 24), end: RationalTime(value: 23, timescale: 24)
        )])
        harness.model.present(request)
        let blocked = try #require(harness.model.blockedPassthrough)
        #expect(blocked.blocker.kind == .hevcCutsOffKeyframes)
        #expect(harness.model.effectiveBlockedStrategy == .snapToKeyframes)
        #expect(ExportSheet.snapUnavailableMessage(blocked) == nil)

        harness.model.blockedStrategy = strategy
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        #expect(harness.model.fallback == nil)
        let job = try #require(harness.run.jobs.first)
        switch strategy {
        case .snapToKeyframes:
            #expect(job.options.mode == .passthrough)
            let plan = try SmartRenderPlanner.plan(source: request.source, edit: job.edit)
            #expect(plan.blocker == nil)
            #expect(plan.segments.map(\.kind) == [.copy])
            let segment = try #require(plan.segments.first)
            #expect(segment.firstPTS == 6_144)
            #expect(segment.limitPTS == 12_288)
            #expect(segment.frameCount == 12)
        case .fullReencode:
            #expect(job.options.mode == .hevc)
            #expect(job.edit == request.edit)
        }
    }

    @Test func theSnapLabelRoundsUpInEnglishAndGerman() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        _ = try presentHEVC(harness)
        var blocked = try #require(harness.model.blockedPassthrough)
        for (identifier, separator) in [("en_US", "."), ("de_DE", ",")] {
            let locale = Locale(identifier: identifier)
            blocked.largestSnapShift = RationalTime(value: 3, timescale: 24)
            #expect(ExportSheet.title(of: .snapToKeyframes, blocked: blocked, locale: locale).contains("up to 0\(separator)2 s"))
            blocked.largestSnapShift = RationalTime(value: 1, timescale: 240)
            #expect(ExportSheet.title(of: .snapToKeyframes, blocked: blocked, locale: locale).contains("up to 0\(separator)01 s"))
        }
    }

    @Test func choosingFullReencodeExportsTheSourceCodecWithTheOriginalCuts() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.options.container = .mov
        let request = try presentHEVC(harness)
        harness.model.blockedStrategy = .fullReencode
        #expect(ExportSheet.explanation(
            request, mode: .passthrough, blocked: harness.model.blockedPassthrough, strategy: harness.model.effectiveBlockedStrategy
        ).contains("Re-encodes the whole clip in HEVC"))
        let destination = harness.editor.root.appending(path: "out.mov")
        harness.destination = destination
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL == destination })
        #expect(harness.model.fallback == nil)
        let job = try #require(harness.run.jobs.last)
        #expect(harness.run.jobs.count == 1)
        #expect(job.edit == request.edit)
        #expect(job.options == ExportOptions(mode: .hevc, container: .mov))
    }

    @Test(arguments: ["High 10", "High 4:2:2", "High 4:4:4 Predictive"])
    func profilesVideoToolboxCantEncodeShowTheSameNotice(profile: String) async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()
        var request = try #require(harness.model.request)
        request.source.info.video?.profile = profile
        request.source.framePTS = (0..<48).map { Int64($0) * 512 }
        harness.model.present(request)
        let blocked = try #require(harness.model.blockedPassthrough)
        #expect(blocked.blocker.kind == .unsupportedEncoder)
        #expect(blocked.blocker.message.contains(profile))
        #expect(blocked.canSnap)
        #expect(blocked.reencodeMode == .h264)
        harness.model.blockedStrategy = .fullReencode
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        #expect(harness.model.fallback == nil)
        #expect(harness.run.jobs.last?.options.mode == .h264)
        #expect(harness.run.jobs.last?.edit == request.edit)
    }

    @Test(.enabled(if: AppMediaTools.paths != nil, "Managed ffmpeg/ffprobe are not installed"))
    func fullReencodeFromTheSheetPreservesTheCutsAndCodecOfAHigh10File() async throws {
        let tools = try #require(AppMediaTools.paths)
        let engine = ExportEngine(ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe)
        let harness = try Harness(runExport: { job, progress in try await engine.run(job, progress: progress) })
        let root = harness.editor.root
        let sourceURL = root.appending(path: "high10.mp4")
        let rawInput = root.appending(path: "source.gray")
        let rawOutput = root.appending(path: "export.gray")
        let destination = root.appending(path: "out.mp4")
        let stripeWidth = 32
        let width = 6 * stripeWidth
        let height = 96
        let frameSize = width * height

        // Six black or white stripes store the frame number and survive lossy encoding.
        var frames = Data()
        for index in 0..<48 {
            let row: [UInt8] = (0..<width).map { index & (1 << ($0 / stripeWidth)) == 0 ? 0 : 255 }
            for _ in 0..<height { frames.append(contentsOf: row) }
        }
        try frames.write(to: rawInput)
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-f", "rawvideo", "-pixel_format", "gray",
            "-video_size", "\(width)x\(height)", "-framerate", "24", "-i", rawInput.path,
            "-c:v", "libx264", "-profile:v", "high10", "-pix_fmt", "yuv420p10le",
            "-g", "12", "-sc_threshold", "0", sourceURL.path,
        ]))
        let probe = try await ProcessRunner.run(Command(tools.ffprobe, MediaProbe.arguments(for: sourceURL)))
        let info = MediaInfo(probe: try MediaProbe.decode(Data(probe.stdout.utf8)))
        let video = try #require(info.video)
        #expect(video.codec == "h264")
        #expect(video.profile == "High 10")
        let timeBase = try #require(video.timeBase)
        let packets = try await ProcessRunner.run(Command(tools.ffprobe, KeyframeIndex.arguments(for: sourceURL, streamIndex: video.streamIndex)))
        var indexBuilder = KeyframeIndex.Builder()
        for line in packets.stdout.split(separator: "\n") { indexBuilder.add(line: String(line)) }
        let index = indexBuilder.build(streamIndex: video.streamIndex, timeBase: timeBase)
        let source = ExportSource(
            url: sourceURL, info: info, keyframePTS: index.keyframePTS, framePTS: index.presentationPTS,
            videoEnd: RationalTime(value: 2, timescale: 1)
        )
        let edit = EditModel(ranges: [
            KeepRange(start: RationalTime(value: 5, timescale: 24), end: RationalTime(value: 19, timescale: 24)),
            KeepRange(start: RationalTime(value: 29, timescale: 24), end: RationalTime(value: 42, timescale: 24)),
        ])
        harness.model.present(ExportModel.Request(source: source, edit: edit, title: "High 10"))
        let blocked = try #require(harness.model.blockedPassthrough)
        #expect(blocked.blocker.kind == .unsupportedEncoder)
        #expect(blocked.canSnap)
        harness.model.blockedStrategy = .fullReencode
        harness.destination = destination
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil || harness.model.failure != nil })
        try #require(harness.model.finishedURL == destination, "\(harness.model.failure?.details ?? harness.model.failure?.message ?? "")")
        #expect(harness.model.fallback == nil)

        let outputProbe = try await ProcessRunner.run(Command(tools.ffprobe, MediaProbe.arguments(for: destination)))
        let outputInfo = MediaInfo(probe: try MediaProbe.decode(Data(outputProbe.stdout.utf8)))
        #expect(outputInfo.video?.codec == video.codec)
        _ = try await ProcessRunner.run(Command(tools.ffmpeg, [
            "-nostdin", "-v", "error", "-i", destination.path, "-map", "0:v:0",
            "-fps_mode", "passthrough", "-pix_fmt", "gray", "-f", "rawvideo", rawOutput.path,
        ]))
        let decoded = try Data(contentsOf: rawOutput)
        let expectedFrames = Array(5...18) + Array(29...41)
        try #require(decoded.count == expectedFrames.count * frameSize)
        let indexes = stride(from: 0, to: decoded.count, by: frameSize).map { offset in
            (0..<6).reduce(0) { index, bit in
                let sample = offset + (height / 2) * width + bit * stripeWidth + stripeWidth / 2
                return index | (decoded[sample] > 128 ? 1 << bit : 0)
            }
        }
        #expect(indexes == expectedFrames)
    }

    @Test func theSheetKeepsBothOriginalRangesWhenSnappingWouldDropLeadingFrames() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()
        var request = try #require(harness.model.request)
        request.source.info.video?.profile = "High 10"
        request.source.keyframePTS.removeFirst()
        request.source.framePTS = (0..<48).map { Int64($0) * 512 }
        request.edit = EditModel(ranges: [
            KeepRange(start: RationalTime(value: 5, timescale: 24), end: RationalTime(value: 11, timescale: 24)),
            KeepRange(start: RationalTime(value: 24, timescale: 24), end: RationalTime(value: 36, timescale: 24)),
        ])
        harness.model.present(request)
        let blocked = try #require(harness.model.blockedPassthrough)
        #expect(blocked.blocker.kind == .unsupportedEncoder)
        #expect(!blocked.canSnap)
        #expect(harness.model.effectiveBlockedStrategy == .fullReencode)

        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        #expect(harness.run.jobs.first?.options.mode == .h264)
        #expect(harness.run.jobs.first?.edit == request.edit)
        let passthroughJob = ExportEngine.Job(
            source: request.source, edit: request.edit, options: .default,
            destination: try #require(harness.destination)
        )
        let fallback = ExportModel.Fallback(reason: "Check failed.", job: passthroughJob)
        #expect(!fallback.canSnap)
    }

    @Test func plansThatArentBlockedShowNoNotice() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()
        // H.264 High with cuts off keyframes: smart-rendered as before.
        #expect(harness.model.passthroughCheck?.blocker == nil)
        #expect(harness.model.blockedPassthrough == nil)
        #expect(harness.model.effectiveBlockedStrategy == nil)
        let request = try #require(harness.model.request)
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        #expect(harness.run.jobs.last?.edit == request.edit)
        #expect(harness.run.jobs.last?.options.mode == .passthrough)

        // HEVC with every cut on a keyframe: no notice either.
        for range in harness.editor.model.edit.ranges { harness.editor.model.deleteRange(id: range.id) }
        harness.editor.model.addRange(frames: 12, through: 35)
        _ = try presentHEVC(harness)
        #expect(harness.model.blockedPassthrough == nil)

        // A blocked HEVC plan shows nothing while a re-encode format is selected.
        for range in harness.editor.model.edit.ranges { harness.editor.model.deleteRange(id: range.id) }
        harness.editor.model.addRange(frames: 5, through: 30)
        _ = try presentHEVC(harness)
        #expect(harness.model.blockedPassthrough != nil)
        harness.model.options.mode = .hevc
        #expect(harness.model.blockedPassthrough == nil)
        #expect(harness.model.effectiveBlockedStrategy == nil)
    }

    @Test(arguments: [false, true])
    func whenSnappingStillRequiresAnEncodeOnlyFullReencodeIsOffered(cutsWouldMove: Bool) async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()
        var request = try #require(harness.model.request)
        // No frame index: a range to the end keeps a re-encoded tail that snapping can't remove.
        request.source.info.video?.codec = "hevc"
        request.source.info.video?.profile = "Main"
        request.source.framePTS = nil
        request.edit = EditModel(ranges: [KeepRange(
            start: RationalTime(value: cutsWouldMove ? 13 : 12, timescale: 24),
            end: RationalTime(value: cutsWouldMove ? 43 : 48, timescale: 24)
        )])
        #expect((SmartRenderPlanner.snappedToKeyframes(request.edit, source: request.source) != request.edit) == cutsWouldMove)
        harness.model.present(request)
        let blocked = try #require(harness.model.blockedPassthrough)
        #expect(!blocked.canSnap)
        #expect(ExportSheet.snapUnavailableMessage(blocked) == "Snapping to keyframes can’t copy all kept video losslessly.")
        #expect(harness.model.blockedStrategy == .fullReencode)
        harness.model.blockedStrategy = .snapToKeyframes
        #expect(harness.model.effectiveBlockedStrategy == .fullReencode)
        harness.destination = harness.editor.root.appending(path: "out.mp4")
        harness.model.chooseDestinationAndExport()
        try await #require(harness.editor.eventually { harness.model.finishedURL != nil })
        #expect(harness.run.jobs.last?.options.mode == .hevc)
        #expect(harness.run.jobs.last?.edit == request.edit)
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

    @Test func passthroughExplanationSaysWhichAudioCaseAppliesAndOmitsItForSilentVideo() async throws {
        let harness = try Harness()
        try await harness.openWithRanges()
        harness.model.showSheet()
        var request = try #require(harness.model.request)
        let audio = MediaProbe.Stream(index: 1, codecType: "audio", codecName: "aac")
        let streams = request.source.info.probe.streams.filter { $0.codecType == "video" } + [audio]
        request.source.info = MediaInfo(probe: MediaProbe(streams: streams, format: request.source.info.probe.format))
        // Metadata alone establishes copy eligibility. The packet timing is still unverified.
        #expect(request.edit.defaultFade > .zero)
        #expect(SmartRenderPlanner.canCopyAudio(request.source.info, edit: request.edit))
        let eligibleNote = ExportSheet.explanation(request, mode: .passthrough)
        #expect(eligibleNote.contains("Audio is copied unchanged when packet timing allows."))
        #expect(eligibleNote.contains("Passthrough skips default fades."))
        // Re-encodes keep the default fades.
        #expect(ExportSheet.explanation(request, mode: .h264).contains("encoded to AAC with your gains and fades"))
        var gained = request
        gained.edit.setGain(Decibels(-3), ofRange: gained.edit.ranges[0].id)
        #expect(ExportSheet.explanation(gained, mode: .passthrough).contains("Audio encoded to AAC: gain/fade adjustments."))
        var faded = request
        faded.edit.setFade(.start, ofRange: faded.edit.ranges[1].id, to: RationalTime(value: 1, timescale: 10))
        #expect(ExportSheet.explanation(faded, mode: .passthrough).contains("Audio encoded to AAC: gain/fade adjustments."))
        var opus = request
        opus.source.info.audio?.codec = "opus"
        #expect(ExportSheet.explanation(opus, mode: .passthrough).contains("Audio encoded to AAC: Opus can’t be copied."))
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
