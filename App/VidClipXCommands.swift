import SwiftUI

/// File → Open / Open Recent / Save / Save As / Export, the View menu's timeline zoom and the
/// Clip menu (spec §4.5, §4.8). Edit → Undo/Redo come from the window's undo manager, which the
/// editor records its edits on.
struct VidClipXCommands: Commands {
    let editor: EditorModel
    let export: ExportModel
    let projects: ProjectModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") { projects.showOpenPanel() }
                .keyboardShortcut("o")
            OpenRecentMenu(editor: editor, recents: editor.recents, projects: projects, recentProjects: projects.recents)
        }
        // After Close (⌘W), which the save group also holds.
        CommandGroup(after: .saveItem) {
            Button("Save") { projects.save() }
                .keyboardShortcut("s")
                .disabled(!projects.canSave)
            Button("Save As…") { projects.saveAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!projects.canSave)
            Divider()
            Button("Export…") { export.showSheet() }
                .keyboardShortcut("e")
                .disabled(!export.canExport)
        }
        CommandGroup(after: .toolbar) {
            Section {
                Button("Zoom In") { editor.zoom(.zoomIn) }
                    .keyboardShortcut("+")
                    .disabled(!editor.isReady)
                Button("Zoom Out") { editor.zoom(.zoomOut) }
                    .keyboardShortcut("-")
                    .disabled(!editor.isReady)
                Button("Zoom to Fit") { editor.zoom(.fit) }
                    .disabled(!editor.isReady)
            }
        }
        CommandMenu("Clip") {
            // I, O, Escape and Delete work while the editor has focus; they have no menu
            // equivalents so typing in text fields isn't affected.
            Button("Mark In (I)") { editor.markInAtPlayhead() }
                .disabled(!editor.isReady)
            Button("Mark Out (O)") { editor.markOutAtPlayhead() }
                .disabled(!editor.isReady)
            Button("Clear In and Out (Esc)") { editor.clearMarks() }
                .disabled(editor.markIn == nil && editor.markOut == nil)
            Divider()
            Button("Split at Playhead") { editor.splitAtPlayhead() }
                .keyboardShortcut("b")
                .disabled(!editor.canSplitAtPlayhead)
            // No ⌘⌫ equivalent: in the URL field it means "delete to the start of the line".
            Button("Delete Range (Delete)") { editor.deleteSelectedRange() }
                .disabled(!editor.canDeleteRange)
            Divider()
            Picker("Preview", selection: Binding(get: { editor.previewMode }, set: { editor.setPreviewMode($0) })) {
                Text("Source").tag(EditorModel.PreviewMode.source)
                Text("Edited").tag(EditorModel.PreviewMode.edited)
                    .disabled(!editor.canPreviewEdited)
            }
            .pickerStyle(.inline)
            .disabled(!editor.isReady)
            Button("Toggle Source/Edited Preview") { editor.togglePreviewMode() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!editor.canPreviewEdited && editor.previewMode == .source)
        }
    }
}

/// Recent projects, then recent media files.
private struct OpenRecentMenu: View {
    let editor: EditorModel
    let recents: RecentFilesModel
    let projects: ProjectModel
    let recentProjects: RecentFilesModel

    var body: some View {
        Menu("Open Recent") {
            if !recentProjects.urls.isEmpty {
                Section("Projects") {
                    ForEach(recentProjects.urls, id: \.self) { url in
                        Button(url.deletingPathExtension().lastPathComponent) { projects.openRecentProject(url) }
                    }
                }
            }
            if !recents.urls.isEmpty {
                Section("Files") {
                    ForEach(recents.urls, id: \.self) { url in
                        Button(url.lastPathComponent) { editor.openRecent(url) }
                    }
                }
            }
            if !recents.urls.isEmpty || !recentProjects.urls.isEmpty { Divider() }
            Button("Clear Menu") {
                recents.clear()
                recentProjects.clear()
            }
            .disabled(recents.urls.isEmpty && recentProjects.urls.isEmpty)
        }
    }
}
