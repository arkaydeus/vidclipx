import SwiftUI

@main
struct VidClipXApp: App {
    @State private var tools = ToolsModel()
    @State private var updater = AppUpdater()

    var body: some Scene {
        Window("VidClipX", id: "main") {
            RootView()
                .environment(tools)
        }
        .defaultSize(width: 1100, height: 700)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton(updater: updater) }
        }

        Settings {
            SettingsView()
                .environment(tools)
                .environment(updater)
        }
    }
}
