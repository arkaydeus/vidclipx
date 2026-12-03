import SwiftUI
import VidClipXCore

struct SettingsView: View {
    enum Tab: String {
        case downloads, editing, export, tools, updates
    }

    /// Lets other windows open Settings on a particular tab (e.g. the yt-dlp update hint).
    static let tabKey = "settingsTab"
    @AppStorage(tabKey) private var tab = Tab.downloads

    var body: some View {
        TabView(selection: $tab) {
            DownloadSettingsView()
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                .tag(Tab.downloads)
            EditingSettingsView()
                .tabItem { Label("Editing", systemImage: "scissors") }
                .tag(Tab.editing)
            ExportSettingsView()
                .tabItem { Label("Export", systemImage: "square.and.arrow.up") }
                .tag(Tab.export)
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

private struct EditingSettingsView: View {
    @Environment(EditingSettingsModel.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        Form {
            LabeledContent("Fade length") {
                HStack(spacing: 6) {
                    TextField("Fade length", value: $settings.defaultFadeMilliseconds, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 60)
                    Stepper(
                        "Fade length", value: $settings.defaultFadeMilliseconds,
                        in: EditingSettingsModel.fadeRange, step: 5
                    )
                    .labelsHidden()
                    Text("ms")
                    if settings.defaultFadeMilliseconds != EditingSettingsModel.defaultFadeMilliseconds {
                        Button("Use Default") { settings.defaultFadeMilliseconds = EditingSettingsModel.defaultFadeMilliseconds }
                    }
                }
            }
            Text("""
                Every keep-range fades in at its start and out at its end by this much, so joins \
                don't click. A range can set its own fades in the inspector. A fade never uses more \
                than half its range.
                """)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }
}

private struct ExportSettingsView: View {
    @Environment(ExportSettingsModel.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        Form {
            Picker("Default format", selection: $settings.defaultMode) {
                ForEach(ExportMode.allCases) { mode in
                    Text(ExportSettingsModel.title(of: mode)).tag(mode)
                }
            }
            Picker("Container", selection: $settings.defaultContainer) {
                ForEach(ExportContainer.allCases) { container in
                    Text(container.title).tag(container)
                }
            }
            if !settings.isDefault {
                LabeledContent("") {
                    Button("Use Default") { settings.useDefault() }
                }
            }
            Text("""
                The Export sheet starts with this preset for a source you haven’t exported before. \
                Passthrough copies H.264 and HEVC video and re-encodes only near the cuts; other \
                sources use H.264. Re-encodes start at the source’s resolution and frame rate with \
                constant quality. Each source remembers the choices you make in its Export sheet.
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

            Divider()
            YtDlpVersionView()
            Divider()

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

/// Settings → Tools: use another yt-dlp release (spec §3), checked against that release's
/// `SHA2-256SUMS`, or go back to the bundled pin.
private struct YtDlpVersionView: View {
    @Environment(ToolsModel.self) private var tools
    @State private var version = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("yt-dlp version").font(.headline)
            Text(summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Version", text: $version, prompt: Text("e.g. \(tools.bundledYtDlp?.version ?? "2026.11.23")"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .onSubmit(install)
                Button("Install", action: install)
                    .disabled(!tools.canManageTools || version.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                if tools.customYtDlp != nil {
                    Button("Restore Default") {
                        Task { await tools.restoreDefaultYtDlp() }
                    }
                    .disabled(!tools.canManageTools)
                    .help("Use the bundled yt-dlp \(tools.bundledYtDlp?.version ?? "") again")
                }
            }
            switch tools.customVersionState {
            case .idle:
                EmptyView()
            case let .resolving(version):
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Checking yt-dlp \(version)’s SHA2-256SUMS…").foregroundStyle(.secondary)
                }
                .font(.callout)
            case let .failed(message):
                Label(message, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("""
                Sites like YouTube change often and can break older yt-dlp releases. Enter a release \
                from github.com/yt-dlp/yt-dlp/releases. Its download is checked against the release’s \
                SHA2-256SUMS before it’s used for downloads.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var summary: String {
        let bundled = tools.bundledYtDlp?.version ?? "unknown"
        if let custom = tools.customYtDlp {
            return "Using yt-dlp \(custom.version) instead of the bundled \(bundled)."
        }
        return "Using the bundled yt-dlp \(bundled)."
    }

    private func install() {
        let requested = version
        guard !requested.trimmingCharacters(in: .whitespaces).isEmpty, tools.canManageTools else { return }
        Task {
            await tools.installCustomYtDlp(version: requested)
            if tools.customVersionState == .idle { version = "" }
        }
    }
}
