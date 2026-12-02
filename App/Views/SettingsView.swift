import SwiftUI
import VidClipXCore

struct SettingsView: View {
    enum Tab: String {
        case downloads, tools, updates
    }

    /// Lets other windows open Settings on a particular tab (e.g. the yt-dlp update hint).
    static let tabKey = "settingsTab"
    @AppStorage(tabKey) private var tab = Tab.downloads

    var body: some View {
        TabView(selection: $tab) {
            DownloadSettingsView()
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                .tag(Tab.downloads)
            ToolsSettingsView()
                .tabItem { Label("Tools", systemImage: "wrench.and.screwdriver") }
                .tag(Tab.tools)
            UpdatesSettingsView()
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
                .tag(Tab.updates)
        }
        .frame(width: 560)
    }
}

private struct DownloadSettingsView: View {
    @Environment(DownloadSettingsModel.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        Form {
            LabeledContent("Library folder") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(settings.libraryFolder.path(percentEncoded: false))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    HStack {
                        Button("Choose…") { settings.chooseLibraryFolder() }
                        Button("Show in Finder") {
                            try? FileManager.default.createDirectory(at: settings.libraryFolder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(settings.libraryFolder)
                        }
                        if !settings.isDefaultLibraryFolder {
                            Button("Use Default") { settings.useDefaultLibraryFolder() }
                        }
                    }
                }
            }
            Picker("Default quality", selection: $settings.defaultQuality) {
                ForEach(DownloadQuality.settingsChoices, id: \.self) { quality in
                    Text(quality.displayName).tag(quality)
                }
            }
            Text("""
                The Download sheet starts on this quality, or the closest one below it that the \
                video has. New downloads are saved to the library folder.
                """)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }
}

private struct ToolsSettingsView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 0) {
                ForEach(tools.rows) { row in
                    ToolRowView(row: row) {
                        Task { await tools.reinstall(row.id) }
                    }
                    .disabled(!tools.canManageTools)
                    .padding(.vertical, 8)
                    if row.id != tools.rows.last?.id { Divider() }
                }
            }

            HStack {
                Button("Show Folder") { tools.revealToolsFolder() }
                Spacer()
                if tools.isBusy { ProgressView().controlSize(.small) }
                Button("Verify Checksums") {
                    Task { await tools.refresh() }
                }
                .disabled(!tools.canManageTools)
                if !tools.allReady {
                    Button("Download Missing") {
                        Task { await tools.installMissing() }
                    }
                    .disabled(!tools.canManageTools)
                }
            }
        }
        .padding(20)
        .task { await tools.refresh() }
    }
}
