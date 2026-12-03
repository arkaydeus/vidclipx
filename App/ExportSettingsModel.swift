import Foundation
import Observation
import VidClipXCore

/// Settings → Export: the preset a source's Export sheet starts with until it has its own saved
/// choices (spec §7, §12). The default is Passthrough, which falls back to H.264 for sources
/// that can't use it.
@MainActor
@Observable
final class ExportSettingsModel {
    static let modeKey = "DefaultExportMode"
    static let containerKey = "DefaultExportContainer"

    var defaultMode: ExportMode {
        didSet { defaults.set(defaultMode.rawValue, forKey: Self.modeKey) }
    }

    var defaultContainer: ExportContainer {
        didSet { defaults.set(defaultContainer.rawValue, forKey: Self.containerKey) }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaultMode = defaults.string(forKey: Self.modeKey).flatMap(ExportMode.init(rawValue:)) ?? ExportOptions.default.mode
        defaultContainer = defaults.string(forKey: Self.containerKey).flatMap(ExportContainer.init(rawValue:))
            ?? ExportOptions.default.container
    }

    /// The preset: the chosen format and container, at the source's resolution and frame rate
    /// with the default constant quality.
    var defaultOptions: ExportOptions {
        ExportOptions(mode: defaultMode, container: defaultContainer)
    }

    var isDefault: Bool { defaultOptions == .default }

    func useDefault() {
        defaultMode = ExportOptions.default.mode
        defaultContainer = ExportOptions.default.container
    }

    /// How each format is described in Settings.
    static func title(of mode: ExportMode) -> String {
        switch mode {
        case .passthrough: "Passthrough when available, otherwise H.264"
        case .h264, .hevc: mode.title
        }
    }
}
