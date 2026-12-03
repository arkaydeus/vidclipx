import SwiftUI

/// File → Open / Open Recent and the View menu's timeline zoom.
struct VidClipXCommands: Commands {
    let editor: EditorModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") { editor.showOpenPanel() }
                .keyboardShortcut("o")
            OpenRecentMenu(editor: editor, recents: editor.recents)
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
    }
}

private struct OpenRecentMenu: View {
    let editor: EditorModel
    let recents: RecentFilesModel

    var body: some View {
        Menu("Open Recent") {
            ForEach(recents.urls, id: \.self) { url in
                Button(url.lastPathComponent) { editor.openRecent(url) }
            }
            if !recents.urls.isEmpty { Divider() }
            Button("Clear Menu") { recents.clear() }
                .disabled(recents.urls.isEmpty)
        }
    }
}
