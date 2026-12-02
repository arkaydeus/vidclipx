import SwiftUI

struct RootView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        Group {
            if !tools.hasChecked {
                ProgressView("Checking tools…")
            } else if tools.allReady {
                MainWindowView()
            } else {
                ToolsSetupView()
            }
        }
        .frame(minWidth: 820, minHeight: 520)
        .task { await tools.refresh() }
    }
}
