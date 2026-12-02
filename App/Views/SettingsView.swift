import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            ToolsSettingsView()
                .tabItem { Label("Tools", systemImage: "wrench.and.screwdriver") }
            UpdatesSettingsView()
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
        }
        .frame(width: 560)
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
