import SwiftUI

struct RootView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        Group {
            if !tools.hasChecked {
                ProgressView("Checking tools…")
            } else if tools.allReady {
                EditorPlaceholderView()
            } else {
                ToolsSetupView()
            }
        }
        .frame(minWidth: 820, minHeight: 520)
        .task { await tools.refresh() }
    }
}

/// Stand-in for the editor until M1/M2 (download, preview and timeline).
struct EditorPlaceholderView: View {
    var body: some View {
        ContentUnavailableView {
            Label("No Video Open", systemImage: "film")
        } description: {
            Text("Downloading, preview and editing arrive in the next milestones.")
        } actions: {
            SettingsLink { Text("Tool Settings…") }
        }
    }
}
