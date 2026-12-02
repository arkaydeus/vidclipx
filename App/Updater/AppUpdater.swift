import Combine
import Foundation
import Sparkle

/// Owns Sparkle's standard updater. The feed URL and EdDSA public key come from Info.plist
/// (`SUFeedURL` / `SUPublicEDKey`, set from build settings in project.yml).
@MainActor
@Observable
final class AppUpdater {
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []

    /// False while a check or update is already in progress.
    private(set) var canCheckForUpdates = false

    /// Whether Sparkle checks for updates in the background (stored by Sparkle in defaults).
    private(set) var automaticallyChecksForUpdates: Bool

    convenience init() {
        // Unit tests use the app as their host; don't start network checks or show the
        // "check automatically?" prompt there.
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.init(controller: SPUStandardUpdaterController(
            startingUpdater: !isTesting, updaterDelegate: nil, userDriverDelegate: nil
        ))
    }

    init(controller: SPUStandardUpdaterController) {
        self.controller = controller
        automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated { self?.canCheckForUpdates = value }
            }
            .store(in: &cancellables)
        // Sparkle's own "check automatically?" prompt can change this too.
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshAutomaticChecks()
                }
            }
            .store(in: &cancellables)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        if controller.updater.automaticallyChecksForUpdates != enabled {
            controller.updater.automaticallyChecksForUpdates = enabled
        }
        refreshAutomaticChecks()
    }

    private func refreshAutomaticChecks() {
        let enabled = controller.updater.automaticallyChecksForUpdates
        if automaticallyChecksForUpdates != enabled {
            automaticallyChecksForUpdates = enabled
        }
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}
