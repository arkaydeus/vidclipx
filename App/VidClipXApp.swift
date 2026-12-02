import SwiftUI
import VidClipXCore

@main
struct VidClipXApp: App {
    @State private var tools: ToolsModel
    @State private var settings: DownloadSettingsModel
    @State private var library: LibraryModel
    @State private var downloads: DownloadModel

    init() {
        let tools = ToolsModel()
        let settings = DownloadSettingsModel()
        let library = LibraryModel(settings: settings)
        _tools = State(initialValue: tools)
        _settings = State(initialValue: settings)
        _library = State(initialValue: library)
        _downloads = State(initialValue: DownloadModel(settings: settings, library: library) {
            try tools.paths.map { Downloader(tools: try YtDlpTools.managed($0)) }
        })
    }

    var body: some Scene {
        Window("VidClipX", id: "main") {
            RootView()
                .environment(tools)
                .environment(settings)
                .environment(library)
                .environment(downloads)
        }
        .defaultSize(width: 1100, height: 700)

        Settings {
            SettingsView()
                .environment(tools)
                .environment(settings)
        }
    }
}
