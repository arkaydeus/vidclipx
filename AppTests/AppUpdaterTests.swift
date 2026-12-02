import AppKit
import Foundation
import SwiftUI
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

    @Test func bothUpdateButtonsReflectAvailabilityAndStartChecks() async throws {
        let controller = RecordingController(
            startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
        )
        let updater = AppUpdater(controller: controller)
        let menu = ButtonProbe()
        let settings = ButtonProbe()
        let content = NSHostingView(rootView: VStack {
            CheckForUpdatesButton(updater: updater)
                .buttonStyle(ProbeButtonStyle(probe: menu))
            UpdatesSettingsView()
                .environment(updater)
                .buttonStyle(ProbeButtonStyle(probe: settings))
        }.frame(width: 420, height: 280))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 280),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = content
        defer { window.orderOut(nil) }
        window.orderBack(nil)

        try await assertButtons([menu, settings], enabled: false)

        controller.updater.setValue(true, forKey: "canCheckForUpdates")
        try await assertButtons([menu, settings], enabled: true)
        let menuAction = try #require(menu.trigger)
        menuAction()
        #expect(controller.checks == 1)
        let settingsAction = try #require(settings.trigger)
        settingsAction()
        #expect(controller.checks == 2)
    }

    private func assertButtons(_ probes: [ButtonProbe], enabled: Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while !probes.allSatisfy({ $0.enabled == enabled }) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(probes.allSatisfy { $0.enabled == enabled })
    }

    private final class ButtonProbe {
        var enabled: Bool?
        var trigger: (() -> Void)?
    }

    // PrimitiveButtonStyle exposes the actual SwiftUI action without an Accessibility
    // permission prompt or a running updater.
    private struct ProbeButtonStyle: PrimitiveButtonStyle {
        let probe: ButtonProbe

        func makeBody(configuration: Configuration) -> some View {
            ObservedButton(configuration: configuration, probe: probe)
        }

        private struct ObservedButton: View {
            @Environment(\.isEnabled) private var enabled
            let configuration: Configuration
            let probe: ButtonProbe

            var body: some View {
                configuration.label.onChange(of: enabled, initial: true) { _, enabled in
                    probe.enabled = enabled
                    probe.trigger = configuration.trigger
                }
            }
        }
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
