import Foundation
import Sparkle
import Testing
@testable import VidClipX

@MainActor
@Suite(.serialized) struct AppUpdaterTests {
    @Test func queuedPreferenceChangesKeepTheLatestSparkleValue() async {
        let controller = RecordingController(
            startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
        )
        let defaults = UserDefaults.standard
        let key = "SUEnableAutomaticChecks"
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }

        let updater = AppUpdater(controller: controller)
        let initial = controller.updater.automaticallyChecksForUpdates

        // A Settings edit and an opposite change from Sparkle both queue observations.
        updater.setAutomaticallyChecksForUpdates(!initial)
        #expect(controller.updater.automaticallyChecksForUpdates == !initial)
        controller.updater.automaticallyChecksForUpdates = initial
        await drainObservations()
        #expect(updater.automaticallyChecksForUpdates == initial)
        #expect(controller.updater.automaticallyChecksForUpdates == initial)
        #expect(defaults.bool(forKey: key) == initial)

        controller.updater.automaticallyChecksForUpdates = !initial
        await drainObservations()
        #expect(updater.automaticallyChecksForUpdates == !initial)

        updater.setAutomaticallyChecksForUpdates(initial)
        updater.setAutomaticallyChecksForUpdates(!initial)
        await drainObservations()
        #expect(updater.automaticallyChecksForUpdates == !initial)
        #expect(controller.updater.automaticallyChecksForUpdates == !initial)
        #expect(defaults.bool(forKey: key) == !initial)
    }

    @Test func availabilityAndManualCheckReachTheController() async {
        let controller = RecordingController(
            startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
        )
        let updater = AppUpdater(controller: controller)
        await drainObservations()
        #expect(!updater.canCheckForUpdates)

        controller.updater.setValue(true, forKey: "canCheckForUpdates")
        await drainObservations()
        #expect(updater.canCheckForUpdates)

        updater.checkForUpdates()
        #expect(controller.checks == 1)

        controller.updater.setValue(false, forKey: "canCheckForUpdates")
        await drainObservations()
        #expect(!updater.canCheckForUpdates)
    }

    private func drainObservations() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private final class RecordingController: SPUStandardUpdaterController {
        var checks = 0

        override func checkForUpdates(_ sender: Any?) {
            checks += 1
        }
    }
}
