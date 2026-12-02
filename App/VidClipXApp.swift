import SwiftUI

@main
struct VidClipXApp: App {
    @State private var tools = ToolsModel()

    var body: some Scene {
        Window("VidClipX", id: "main") {
            RootView()
                .environment(tools)
        }
        .defaultSize(width: 1100, height: 700)

        Settings {
            SettingsView()
                .environment(tools)
        }
    }
}
