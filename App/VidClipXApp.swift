import AppKit
import SwiftUI
import VidClipXCore

@main
struct VidClipXApp: App {
    @NSApplicationDelegateAdaptor private var delegate: DownloadTerminationDelegate
    @State private var tools: ToolsModel
    @State private var settings: DownloadSettingsModel
    @State private var library: LibraryModel
    @State private var downloads: DownloadModel
    @State private var updater = AppUpdater()

    init() {
        let tools = ToolsModel()
        let settings = DownloadSettingsModel()
        let library = LibraryModel(settings: settings)
        _tools = State(initialValue: tools)
        _settings = State(initialValue: settings)
        _library = State(initialValue: library)
        _downloads = State(initialValue: DownloadModel(settings: settings, library: library) {
            guard let paths = tools.paths,
                  [paths.ytDlp, paths.ffmpeg, paths.ffprobe, paths.deno].allSatisfy({
                      FileManager.default.isExecutableFile(atPath: $0.path)
                  })
            else { return nil }
            return Downloader(tools: try YtDlpTools.managed(paths))
        })
    }

    var body: some Scene {
        Window("VidClipX", id: "main") {
            RootView()
                .environment(tools)
                .environment(settings)
                .environment(library)
                .environment(downloads)
                .onAppear { delegate.downloads = downloads }
                .task {
                    let folder = settings.libraryFolder
                    await Task.detached(priority: .utility) { Downloader.removeStaleDownloads(in: folder) }.value
                }
        }
        .defaultSize(width: 1100, height: 700)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton(updater: updater) }
        }

        Settings {
            SettingsView()
                .environment(tools)
                .environment(settings)
                .environment(updater)
        }
    }
}


@MainActor
private final class DownloadTerminationDelegate: NSObject, NSApplicationDelegate {
    weak var downloads: DownloadModel?
    private var isWaiting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isWaiting { return .terminateLater }
        guard let downloads, downloads.hasPendingTask else { return .terminateNow }
        isWaiting = true
        Task {
            await downloads.finishForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
