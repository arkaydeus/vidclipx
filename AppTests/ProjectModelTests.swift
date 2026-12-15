import AppKit
import Foundation
import Testing
import VidClipXCore
@testable import VidClipX

private func t(_ value: Int64, _ timescale: Int32) -> RationalTime { RationalTime(value: value, timescale: timescale) }

/// Projects, relinking and autosave in `ProjectModel` (spec §4.8, §12). The fake source is 2 s at
/// 24 fps (frames 0…47).
@MainActor
@Suite struct ProjectModelTests {
    @MainActor
    final class Harness {
        let editor: EditorFixture
        let settings: DownloadSettingsModel
        let library: LibraryModel
        let exportSettings: ExportSettingsModel
        let export: ExportModel
        let projects: ProjectModel
        let autosaveRoot: URL
        var saveLocation: URL?
        var savePanel: (folder: URL, name: String)?
        var openPanelChoice: URL?
        var relinkChoice: URL?
        var relinkPrompts: [ProjectSource] = []
        var autosaveRecovery: ProjectModel.AutosaveRecovery = .cancel
        var autosaveFailures: [String] = []

        /// `startsEmpty`: a source with no saved edit opens with no sections (most tests add their own).
        init(
            autosaveRoot: URL? = nil, autosaveDelay: Duration = .milliseconds(20), startsEmpty: Bool = true,
            canIngest: @escaping @MainActor () -> Bool = { true }
        ) throws {
            editor = try EditorFixture(startsEmpty: startsEmpty, canIngest: canIngest)
            let defaults = UserDefaults(suiteName: editor.suite)!
            settings = DownloadSettingsModel(defaults: defaults)
            settings.libraryFolder = editor.root.appending(path: "Library", directoryHint: .isDirectory)
            library = LibraryModel(settings: settings)
            exportSettings = ExportSettingsModel(defaults: defaults)
            let exportSettings = exportSettings
            export = ExportModel(
                editor: editor.model, library: library, makeRun: { nil },
                defaultOptions: { exportSettings.defaultOptions }
            )
            self.autosaveRoot = autosaveRoot ?? editor.root.appending(path: "Autosave", directoryHint: .isDirectory)
            weak var harness: Harness?
            projects = ProjectModel(
                editor: editor.model, export: export, library: library,
                recents: RecentFilesModel(defaults: defaults, key: RecentFilesModel.projectsKey),
                autosave: AutosaveStore(root: self.autosaveRoot), autosaveDelay: autosaveDelay,
                chooseFile: { harness?.openPanelChoice },
                chooseSaveLocation: { folder, name in
                    harness?.savePanel = (folder, name)
                    return harness?.saveLocation
                },
                chooseSource: { missing in
                    harness?.relinkPrompts.append(missing)
                    return harness?.relinkChoice
                },
                recoverAutosave: { error in
                    harness?.autosaveFailures.append(error)
                    return harness?.autosaveRecovery ?? .cancel
                }
            )
            harness = self
        }

        func open(_ file: URL) async throws {
            editor.model.open(file)
            try await #require(editor.eventually {
                self.editor.model.media?.source.lastPathComponent == file.lastPathComponent
            })
        }

        func writeProject(
            _ name: String, source: URL, edit: EditModel, export: ExportOptions = .default
        ) throws -> URL {
            let url = editor.root.appending(path: "\(name).vidclipx")
            try Project(source: ProjectSource(file: source), edit: edit, export: export).write(to: url)
            return url
        }

        /// Ranges with gains and fades, a master gain and a non-default fade, and export choices.
        func makeEdits() {
            let model = editor.model
            editor.editingSettings.defaultFadeMilliseconds = 40
            model.addRange(frames: 2, through: 20)
            model.addRange(frames: 30, through: 44)
            let first = model.edit.ranges[0].id
            let second = model.edit.ranges[1].id
            model.setGain(Decibels(-4.5), ofRange: first)
            model.setGain(.silence, ofRange: second)
            model.setFade(.start, ofRange: first, to: t(1, 4))
            model.setFade(.end, ofRange: second, to: .zero)
            model.setMasterGain(Decibels(2))
            export.options = ExportOptions(
                mode: .hevc, resolution: .source, quality: .bitrate(kilobits: 6000), frameRate: .source, container: .mov
            )
        }
    }

    @Test func savingAndReopeningAProjectRestoresTheEditorExactly() async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        #expect(harness.projects.canSave)
        harness.makeEdits()
        let edit = harness.editor.model.edit
        let options = harness.export.options

        let file = harness.editor.root.appending(path: "My Clip.vidclipx")
        harness.saveLocation = file
        harness.projects.save()  // No project yet: Save asks where, like Save As.
        let panel = try #require(harness.savePanel)
        #expect(panel.name == "clip.vidclipx")
        #expect(panel.folder == ProjectNaming.projectsFolder(in: harness.settings.libraryFolder))
        #expect(FileManager.default.fileExists(atPath: panel.folder.path))
        #expect(harness.projects.documentURL == file)
        #expect(harness.projects.windowTitle == "My Clip")
        #expect(harness.projects.recents.urls == [URL(filePath: EditorModel.canonicalPath(file))])

        // The file holds the schema version, the source reference, the edit and the export settings.
        let saved = try Project.read(from: file)
        #expect(saved.schemaVersion == Project.currentSchemaVersion)
        #expect(saved.source.path == EditorModel.canonicalPath(source))
        #expect(saved.source.bookmark != nil)
        #expect(saved.edit == edit)
        #expect(saved.export == options)

        // Another source replaces it, with a fresh edit and the default preset.
        try await harness.open(try harness.editor.file("other.mp4"))
        #expect(harness.editor.model.edit.isEmpty)
        #expect(harness.export.options == .default)
        #expect(harness.projects.documentURL == nil)
        #expect(harness.projects.windowTitle == "other.mp4")

        harness.projects.openProject(at: file)
        try await #require(harness.editor.eventually { harness.editor.model.media?.source.lastPathComponent == "clip.mp4" })
        #expect(harness.editor.model.edit == edit)
        #expect(harness.export.options == options)
        #expect(harness.projects.documentURL == file)

        // Save writes back to the same project without asking.
        harness.savePanel = nil
        harness.editor.model.setMasterGain(Decibels(-3))
        harness.projects.save()
        #expect(harness.savePanel == nil)
        #expect(try Project.read(from: file).edit.masterGain == Decibels(-3))
    }

    @Test func openingAProjectForTheOpenSourceRestoresInheritedFadesOnUndoAndRedo() async throws {
        let harness = try Harness()
        let editor = harness.editor.model
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        editor.addRange(frames: 0, through: 20)
        var first = editor.edit
        first.setDefaultFade(t(1, 10))
        editor.addRange(frames: 25, through: 44)
        var second = editor.edit
        second.setDefaultFade(t(1, 5))
        let fileA = try harness.writeProject("A", source: source, edit: first)
        let fileB = try harness.writeProject("B", source: source, edit: second, export: ExportOptions(mode: .hevc))

        harness.projects.openProject(at: fileA)
        harness.projects.openProject(at: fileB)
        #expect(editor.edit == second)
        #expect(harness.export.options.mode == .hevc)
        #expect(editor.undoManager.undoActionName == "Open Project")
        editor.undoManager.undo()
        #expect(editor.edit == first)
        #expect(editor.edit.effectiveFadeIn(of: try #require(editor.edit.ranges.first)) == t(1, 10))
        editor.undoManager.redo()
        #expect(editor.edit == second)
        #expect(editor.edit.effectiveFadeOut(of: try #require(editor.edit.ranges.first)) == t(1, 5))
    }

    @Test func aMovedSourceAsksToRelinkAndTheProjectIsUpdated() async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        harness.makeEdits()
        let edit = harness.editor.model.edit
        let file = harness.editor.root.appending(path: "clip.vidclipx")
        harness.saveLocation = file
        harness.projects.saveAs()
        harness.editor.model.close()

        // A copy on "another disk" is a different file: the bookmark can't follow it.
        let moved = harness.editor.root.appending(path: "Elsewhere/clip copy.mp4")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: moved)
        try FileManager.default.removeItem(at: source)

        // Cancelling the prompt leaves everything as it was.
        harness.projects.openProject(at: file)
        let request = try #require(harness.projects.relinkRequest)
        #expect(request.reason == .missing)
        #expect(request.message.contains(EditorModel.canonicalPath(source)))
        harness.projects.cancelRelink()
        #expect(harness.projects.relinkRequest == nil)
        #expect(harness.editor.model.state == .empty)

        // Locate… with the new file restores the edit and updates the project.
        harness.projects.openProject(at: file)
        harness.relinkChoice = moved
        harness.projects.locateSource()
        #expect(harness.relinkPrompts.map(\.fileName) == ["clip.mp4"])
        try await #require(harness.editor.eventually { harness.editor.model.media?.source.lastPathComponent == "clip copy.mp4" })
        #expect(harness.editor.model.edit == edit)
        #expect(harness.export.options.mode == .hevc)
        #expect(harness.projects.documentURL == file)
        let updated = try Project.read(from: file)
        #expect(updated.source.path == EditorModel.canonicalPath(moved))
        #expect(updated.edit == edit)

        // The next open finds it without asking.
        harness.editor.model.close()
        harness.projects.openProject(at: file)
        #expect(harness.projects.relinkRequest == nil)
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        #expect(harness.relinkPrompts.count == 1)
    }

    @Test func editsAutosaveAndComeBackWhenTheSourceReopensAfterARelaunch() async throws {
        let first = try Harness()
        let source = try first.editor.file("clip.mp4")
        try await first.open(source)
        // Opening a source doesn't write anything by itself.
        #expect(!FileManager.default.fileExists(atPath: first.autosaveRoot.path))
        first.makeEdits()
        let edit = first.editor.model.edit
        let options = first.export.options
        let fingerprint = try #require(first.editor.model.media?.record.fingerprint)
        let store = AutosaveStore(root: first.autosaveRoot)
        try await #require(first.editor.eventually { store.load(for: fingerprint)?.edit == edit })
        #expect(store.load(for: fingerprint)?.export == options)

        // Reopening in the same session (Open Recent, Open or the Library) restores it.
        try await first.open(try first.editor.file("other.mp4"))
        #expect(first.editor.model.edit.isEmpty)
        try await #require(first.editor.eventually { first.editor.recents.urls.contains { $0.lastPathComponent == "clip.mp4" } })
        first.editor.model.openRecent(try #require(first.editor.recents.urls.first { $0.lastPathComponent == "clip.mp4" }))
        try await #require(first.editor.eventually { first.editor.model.media?.source.lastPathComponent == "clip.mp4" })
        #expect(first.editor.model.edit == edit)
        #expect(first.export.options == options)

        // "Relaunch": a new editor and project model with the same Application Support folder.
        let second = try Harness(autosaveRoot: first.autosaveRoot)
        try await second.open(source)
        #expect(second.editor.model.edit == edit)
        #expect(second.export.options == options)
        #expect(second.projects.documentURL == nil)
        // Restoring is not an edit: there's nothing to undo.
        #expect(!second.editor.model.undoManager.canUndo)
    }

    @Test func aSourceWithoutASavedEditStartsWholeAndSavedEditsComeBackExactly() async throws {
        let first = try Harness(startsEmpty: false)
        let source = try first.editor.file("clip.mp4")
        try await first.open(source)
        // One section covering the source; opening writes nothing and isn't an undo step.
        #expect(first.editor.model.edit.ranges.map(\.end) == [t(2, 1)])
        #expect(first.export.canExport)
        #expect(!first.editor.model.undoManager.canUndo)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: first.autosaveRoot.path))

        // Cut it into sections and delete one: the autosave holds exactly that.
        let model = first.editor.model
        try await #require(first.editor.eventually { model.activeTimeline != nil })
        model.seek(toEditedFrame: 10)
        model.markInAtPlayhead()
        model.seek(toEditedFrame: 19)
        model.markOutAtPlayhead()
        model.deleteSelectedRange()
        let edit = model.edit
        #expect(edit.ranges.count == 2)
        let fingerprint = try #require(model.media?.record.fingerprint)
        let store = AutosaveStore(root: first.autosaveRoot)
        try await #require(first.editor.eventually { store.load(for: fingerprint)?.edit == edit })

        let second = try Harness(autosaveRoot: first.autosaveRoot, startsEmpty: false)
        try await second.open(source)
        #expect(second.editor.model.edit == edit)

        // An edit with every section deleted stays empty.
        let empty = EditModel(defaultFade: t(1, 10))
        let file = try second.writeProject("Empty", source: source, edit: empty)
        second.projects.openProject(at: file)
        try await #require(second.editor.eventually { second.projects.documentURL == file })
        #expect(second.editor.model.edit == empty)
        #expect(!second.export.canExport)
    }

    @Test(arguments: [false, true])
    func freshlyOpenedEmptyEditsCanRestoreTheWholeVideoAndUndo(fromProject: Bool) async throws {
        let first = try Harness(startsEmpty: false)
        let source = try first.editor.file("empty.mp4")
        try await first.open(source)
        let model = first.editor.model
        model.setMasterGain(Decibels(3))
        let fingerprint = try #require(model.media?.record.fingerprint)
        model.deleteSelectedRange()
        let empty = model.edit
        try #require(empty.isEmpty)
        let store = AutosaveStore(root: first.autosaveRoot)
        try await #require(first.editor.eventually { store.load(for: fingerprint)?.edit == empty })

        let second = try Harness(autosaveRoot: first.autosaveRoot, startsEmpty: false)
        let reopened = second.editor.model
        if fromProject {
            let file = try first.writeProject("Empty", source: source, edit: empty)
            second.projects.openProject(at: file)
            try await #require(second.editor.eventually { second.projects.documentURL == file })
        } else {
            try await second.open(source)
        }
        #expect(reopened.edit == empty)
        #expect(!reopened.undoManager.canUndo)
        #expect(reopened.player.player.currentItem == nil)
        #expect(!second.export.canExport)

        reopened.restoreWholeVideo()
        #expect(reopened.edit.ranges.map(\.start) == [.zero])
        #expect(reopened.edit.ranges.map(\.end) == [t(2, 1)])
        #expect(reopened.edit.masterGain == empty.masterGain)
        #expect(reopened.edit.defaultFade == empty.defaultFade)
        #expect(second.export.canExport)
        #expect(reopened.undoManager.undoActionName == "Restore Whole Video")
        try await #require(second.editor.eventually { reopened.canUseTransport })

        reopened.undoManager.undo()
        #expect(reopened.edit == empty)
        #expect(reopened.player.player.currentItem == nil)
        #expect(!second.export.canExport)
    }

    @Test(arguments: [false, true])
    func finderDeliveryWaitsForTheEditorAndMediaTools(useSwiftUI: Bool) async throws {
        let delegate = DownloadTerminationDelegate()
        let harness = try Harness(canIngest: { delegate.mediaToolsReady })
        let source = try harness.editor.file("clip.mp4")
        let edit = EditModel(defaultFade: t(1, 10))
        let file = try harness.writeProject("Finder", source: source, edit: edit)
        if useSwiftUI {
            delegate.projects = harness.projects
            delegate.openURL(file)
        } else {
            delegate.application(NSApplication.shared, open: [file])
        }
        #expect(harness.editor.model.state == .empty)
        #expect(harness.editor.ingest.calls == 0)
        delegate.mediaToolsReady = true
        if !useSwiftUI {
            #expect(harness.editor.model.state == .empty)
            delegate.projects = harness.projects
        }
        // Both delivery paths may receive the same file while ingest is in progress.
        delegate.openURL(file)
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        #expect(harness.editor.ingest.calls == 1)
        #expect(harness.projects.documentURL == file)
        #expect(harness.editor.model.edit == edit)
    }

    @Test(arguments: [false, true])
    func abandonedProjectOpenDoesNotRestoreIntoPlainMedia(cancel: Bool) async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        let editor = harness.editor.model
        editor.addRange(frames: 2, through: 8)
        let autosaved = editor.edit
        let file = try harness.writeProject("Abandoned", source: source, edit: EditModel(defaultFade: t(1, 10)))
        editor.close()
        if cancel {
            harness.editor.ingest.hold = true
        } else {
            harness.editor.ingest.failure = .noPlayableStreams
        }
        harness.projects.openProject(at: file)
        if cancel {
            try await #require(harness.editor.eventually { harness.editor.ingest.calls == 2 })
            editor.cancelOpening()
        }
        try await #require(harness.editor.eventually { !editor.hasPendingTask })
        harness.editor.ingest.hold = false
        harness.editor.ingest.failure = nil
        try await harness.open(source)
        #expect(editor.edit == autosaved)
        #expect(harness.projects.documentURL == nil)
        harness.projects.save()
        #expect(harness.savePanel?.name == "clip.vidclipx")
    }

    @Test func retryKeepsProjectIntentAndAnExplicitProjectOpenWinsOverPlaybackRecovery() async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        let editor = harness.editor.model
        editor.addRange(frames: 2, through: 8)
        let previous = editor.edit
        let edit = EditModel(defaultFade: t(1, 10))
        let preset = ExportOptions(mode: .hevc, container: .mov)
        let file = try harness.writeProject("New Edit", source: source, edit: edit, export: preset)
        editor.player.onFailure?("Playback failed", 5)
        #expect(editor.edit == previous)

        harness.editor.ingest.failure = .noPlayableStreams
        harness.projects.openProject(at: file)
        try await #require(harness.editor.eventually { !editor.hasPendingTask })
        #expect(editor.edit == previous)
        harness.editor.ingest.failure = nil
        editor.retry()
        try await #require(harness.editor.eventually { editor.isReady })
        #expect(harness.projects.documentURL == file)
        #expect(editor.edit == edit)
        #expect(harness.export.optionsToSave == preset)
    }

    @Test func metadataChangesAllowSavingAndReusingTheOpenSource() async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        harness.makeEdits()
        let edit = harness.editor.model.edit
        let file = harness.editor.root.appending(path: "Edited.vidclipx")
        harness.saveLocation = file
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: source.path)
        harness.projects.save()
        #expect(harness.projects.failure == nil)
        #expect(try Project.read(from: file).edit == edit)
        harness.projects.open(source)
        harness.projects.openProject(at: file)
        #expect(harness.editor.model.isReady)
        #expect(harness.editor.ingest.calls == 1)
        #expect(harness.editor.model.edit == edit)
    }

    @Test func saveRejectsAChangedSourceAndOpeningTheProjectPromptsToRelink() async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        let savedEdit = EditModel(defaultFade: t(1, 10))
        let file = try harness.writeProject("Original", source: source, edit: savedEdit)
        harness.projects.openProject(at: file)
        let original = try Data(contentsOf: file)
        try Data("Changed source contents".utf8).write(to: source)
        harness.editor.model.addRange(frames: 0, through: 8)
        harness.projects.save()
        #expect(harness.projects.failure?.message.contains("source changed on disk") == true)
        #expect(try Data(contentsOf: file) == original)
        harness.editor.model.close()

        harness.projects.openProject(at: file)
        #expect(harness.projects.relinkRequest?.reason == .changed)
        #expect(harness.projects.relinkRequest?.message.contains("has changed") == true)
        harness.relinkChoice = source
        harness.projects.locateSource()
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        let updated = try Project.read(from: file)
        #expect(updated.source.matches(try SourceFingerprint.of(source)))
        #expect(updated.edit == savedEdit)
        #expect(harness.editor.model.edit == savedEdit)
    }

    @Test func automaticBookmarkRefreshWritesOnlyAfterSuccessfulIngest() async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        let edit = EditModel(defaultFade: t(1, 10))
        let file = try harness.writeProject("Moved", source: source, edit: edit)
        let original = try Data(contentsOf: file)
        let moved = harness.editor.root.appending(path: "renamed.mp4")
        try FileManager.default.moveItem(at: source, to: moved)

        harness.editor.ingest.failure = .noPlayableStreams
        harness.projects.openProject(at: file)
        try await #require(harness.editor.eventually { !harness.editor.model.hasPendingTask })
        #expect(harness.projects.relinkRequest == nil)
        #expect(try Data(contentsOf: file) == original)

        harness.editor.ingest.failure = nil
        harness.editor.model.retry()
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        #expect(try Project.read(from: file).source.resolve() == .found(
            URL(filePath: EditorModel.canonicalPath(moved)), needsUpdate: false
        ))
        #expect(harness.projects.documentURL == file)
        #expect(harness.editor.model.edit == edit)
    }

    @Test(arguments: [false, true])
    func badRelinkLeavesTheProjectUnchangedAndCanBeLocatedAgain(cancel: Bool) async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        let edit = EditModel(defaultFade: t(1, 10))
        let file = try harness.writeProject("Relink", source: source, edit: edit)
        let original = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: source)
        harness.projects.openProject(at: file)
        harness.relinkChoice = try harness.editor.file("bad.mp4")
        if cancel {
            harness.editor.ingest.hold = true
        } else {
            // Ingest returned a record, but the preview can't play.
            harness.editor.ingest.previewOverride = harness.editor.root.appending(path: "invalid.wav")
        }
        harness.projects.locateSource()
        if cancel {
            try await #require(harness.editor.eventually { harness.editor.ingest.calls == 1 })
            harness.editor.model.cancelOpening()
        }
        try await #require(harness.editor.eventually { !harness.editor.model.hasPendingTask })
        #expect(!harness.editor.model.isReady)
        #expect(try Data(contentsOf: file) == original)
        harness.projects.openProject(at: file)
        #expect(harness.projects.relinkRequest?.reason == .missing)

        harness.editor.ingest.previewOverride = nil
        harness.editor.ingest.hold = false
        let good = try harness.editor.file("good.mp4")
        harness.relinkChoice = good
        harness.projects.locateSource()
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        #expect(try Project.read(from: file).source.path == EditorModel.canonicalPath(good))
    }

    @Test func replacingTheSourceWritesItsPendingAutosaveFirst() async throws {
        let harness = try Harness(autosaveDelay: .seconds(60))
        try await harness.open(try harness.editor.file("clip.mp4"))
        harness.editor.model.addRange(frames: 0, through: 10)
        let edit = harness.editor.model.edit
        let fingerprint = try #require(harness.editor.model.media?.record.fingerprint)
        let store = AutosaveStore(root: harness.autosaveRoot)
        #expect(store.load(for: fingerprint) == nil)
        #expect(harness.projects.hasPendingAutosave)

        harness.editor.model.open(try harness.editor.file("other.mp4"))
        #expect(store.load(for: fingerprint)?.edit == edit)
        #expect(!harness.projects.hasPendingAutosave)

        // Quitting flushes too.
        try await #require(harness.editor.eventually { harness.editor.model.media?.source.lastPathComponent == "other.mp4" })
        harness.editor.model.addRange(frames: 5, through: 6)
        let other = try #require(harness.editor.model.media?.record.fingerprint)
        harness.projects.flushAutosave()
        #expect(store.load(for: other)?.edit.ranges.count == 1)
    }

    @Test func failedDebouncedAutosaveBlocksLeavingUntilTheWriteSucceeds() async throws {
        let harness = try Harness()
        let delegate = DownloadTerminationDelegate()
        delegate.projects = harness.projects
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        try Data().write(to: harness.autosaveRoot) // A regular file blocks creation of the autosave directory.
        let editor = harness.editor.model
        editor.addRange(frames: 3, through: 10)
        let edit = editor.edit
        let fingerprint = try #require(editor.media?.record.fingerprint)
        try await #require(harness.editor.eventually { harness.projects.autosaveError != nil })
        #expect(harness.projects.hasPendingAutosave)

        let replacement = try harness.editor.file("other.mp4")
        editor.open(replacement)
        editor.close()
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
        #expect(harness.autosaveFailures.count == 3)
        #expect(editor.edit == edit)
        #expect(editor.media?.record.fingerprint == fingerprint)
        #expect(harness.projects.hasPendingAutosave)

        harness.autosaveRecovery = .retry
        editor.open(replacement)
        #expect(harness.projects.failure?.title == "Couldn’t autosave the edit")
        #expect(harness.projects.hasPendingAutosave)

        try FileManager.default.removeItem(at: harness.autosaveRoot)
        try await harness.open(replacement)
        #expect(!harness.projects.hasPendingAutosave)
        #expect(AutosaveStore(root: harness.autosaveRoot).load(for: fingerprint)?.edit == edit)
    }

    @Test(arguments: [false, true])
    func quitAfterAFailedAutosaveRequiresExplicitDiscardOrSuccessfulSaveAs(saveAs: Bool) async throws {
        let harness = try Harness()
        let delegate = DownloadTerminationDelegate()
        delegate.projects = harness.projects
        let source = try harness.editor.file("clip.mp4")
        try await harness.open(source)
        try Data().write(to: harness.autosaveRoot)
        let editor = harness.editor.model
        editor.addRange(frames: 3, through: 10)
        let edit = editor.edit
        harness.autosaveRecovery = saveAs ? .saveAs : .discard
        if saveAs {
            #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
            #expect(harness.projects.hasPendingAutosave)
            harness.saveLocation = harness.editor.root.appending(path: "Recovered.vidclipx")
        }
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
        #expect(!harness.projects.hasPendingAutosave)
        if let url = harness.saveLocation {
            #expect(try Project.read(from: url).edit == edit)
        }
    }

    @Test func emptyEditorOpenButtonRoutesItsPanelSelectionToProjects() async throws {
        let harness = try Harness()
        let source = try harness.editor.file("clip.mp4")
        let edit = EditModel(defaultFade: t(1, 10))
        let file = try harness.writeProject("From Empty Editor", source: source, edit: edit)
        harness.openPanelChoice = file

        EmptyEditorView(projects: harness.projects).open()
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        #expect(harness.projects.documentURL == file)
        #expect(harness.editor.model.edit == edit)
    }

    @Test func newSourcesStartWithTheDefaultPresetFromSettings() async throws {
        let harness = try Harness()
        harness.exportSettings.defaultMode = .hevc
        harness.exportSettings.defaultContainer = .mov
        try await harness.open(try harness.editor.file("clip.mp4"))
        #expect(harness.export.options == ExportOptions(mode: .hevc, container: .mov))

        // The settings persist across launches.
        let relaunched = ExportSettingsModel(defaults: UserDefaults(suiteName: harness.editor.suite)!)
        #expect(relaunched.defaultOptions == ExportOptions(mode: .hevc, container: .mov))
        relaunched.useDefault()
        #expect(relaunched.isDefault)
        #expect(ExportSettingsModel(defaults: UserDefaults(suiteName: harness.editor.suite)!).defaultOptions == .default)
    }

    @Test func fileOpenDropAndRecentProjectsRouteByType() async throws {
        let harness = try Harness()
        let media = try harness.editor.file("clip.mp4")
        try await harness.open(media)
        harness.makeEdits()
        let file = harness.editor.root.appending(path: "clip.vidclipx")
        harness.saveLocation = file
        harness.projects.saveAs()
        harness.editor.model.close()

        // File → Open… with a project.
        harness.openPanelChoice = file
        harness.projects.showOpenPanel()
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        #expect(harness.projects.documentURL == file)
        harness.editor.model.close()

        // A drop (or Finder) with a project.
        #expect(harness.projects.open([URL(string: "https://example.invalid/")!, file]))
        try await #require(harness.editor.eventually { harness.editor.model.isReady })
        #expect(harness.projects.documentURL == file)

        // A media file opens as a source.
        let other = try harness.editor.file("other.mov")
        #expect(harness.projects.open([other]))
        try await #require(harness.editor.eventually { harness.editor.model.media?.source.lastPathComponent == "other.mov" })
        #expect(harness.projects.documentURL == nil)

        // The Library's recent projects.
        harness.projects.openRecentProject(try #require(harness.projects.recents.urls.first))
        try await #require(harness.editor.eventually { harness.editor.model.media?.source.lastPathComponent == "clip.mp4" })
        #expect(harness.projects.documentURL.map(EditorModel.canonicalPath) == EditorModel.canonicalPath(file))
    }

    @Test func unreadableOrMissingProjectsShowWhyAndMissingOnesLeaveTheRecents() async throws {
        let harness = try Harness()
        let damaged = harness.editor.root.appending(path: "damaged.vidclipx")
        try Data("{\"schemaVersion\": 99}".utf8).write(to: damaged)
        harness.projects.openProject(at: damaged)
        let newer = try #require(harness.projects.failure)
        #expect(newer.title == "Couldn’t open “damaged.vidclipx”")
        #expect(newer.message.contains("newer version of VidClipX"))
        harness.projects.failure = nil

        try await harness.open(try harness.editor.file("clip.mp4"))
        let file = harness.editor.root.appending(path: "gone.vidclipx")
        harness.saveLocation = file
        harness.projects.saveAs()
        #expect(harness.projects.recents.urls.count == 1)
        try FileManager.default.removeItem(at: file)
        harness.projects.openRecentProject(try #require(harness.projects.recents.urls.first))
        #expect(harness.projects.failure != nil)
        #expect(harness.projects.recents.urls.isEmpty)
    }
}
