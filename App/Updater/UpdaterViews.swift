import SwiftUI

/// "Check for Updates…" for the app menu.
struct CheckForUpdatesButton: View {
    let updater: AppUpdater
    var title: LocalizedStringKey = "Check for Updates…"

    var body: some View {
        Button(title) { updater.checkForUpdates() }
            .disabled(!updater.canCheckForUpdates)
    }
}

/// The Updates tab in Settings.
struct UpdatesSettingsView: View {
    @Environment(AppUpdater.self) private var updater

    var body: some View {
        Form {
            Toggle("Automatically check for updates", isOn: Binding(
                get: { updater.automaticallyChecksForUpdates },
                set: { updater.setAutomaticallyChecksForUpdates($0) }
            ))
            HStack {
                CheckForUpdatesButton(updater: updater, title: "Check Now")
                Spacer()
                Text("Version \(Self.versionString)")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding(20)
    }

    private static var versionString: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
