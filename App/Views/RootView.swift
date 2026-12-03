import SwiftUI

struct RootView: View {
    @Environment(ToolsModel.self) private var tools
    @Environment(DownloadModel.self) private var downloads

    @State private var hasOpenedMainWindow = false

    var body: some View {
        Group {
            if !tools.hasChecked {
                ProgressView("Checking tools…")
            } else if tools.mediaPaths != nil || hasOpenedMainWindow || downloads.activeDownload != nil || downloads.sheet != nil {
                MainWindowView()
            } else {
                ToolsSetupView()
            }
        }
        .frame(minWidth: 820, minHeight: 520)
        .onChange(of: tools.mediaPaths != nil, initial: true) { _, ready in
            if ready { hasOpenedMainWindow = true }
        }
        .task { await tools.refresh() }
    }
}
