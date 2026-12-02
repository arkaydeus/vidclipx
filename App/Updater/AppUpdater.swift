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
    var automaticallyChecksForUpdates: Bool {
        didSet {
            if controller.updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates {
                controller.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            }
        }
    }

    init() {
        // Unit tests use the app as their host; don't start network checks or show the
        // "check automatically?" prompt there.
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        controller = SPUStandardUpdaterController(
            startingUpdater: !isTesting, updaterDelegate: nil, userDriverDelegate: nil
        )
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
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    if self?.automaticallyChecksForUpdates != value {
                        self?.automaticallyChecksForUpdates = value
                    }
                }
            }
            .store(in: &cancellables)
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}
