import Foundation
import Observation
import VidClipXCore

/// Settings → Editing: the default fade length at range edges (spec §4.6, §7).
@MainActor
@Observable
final class EditingSettingsModel {
    static let fadeKey = "DefaultFadeMilliseconds"
    static let defaultFadeMilliseconds = 20
    static let fadeRange = 0...1000

    /// Whole milliseconds, 0…1000.
    var defaultFadeMilliseconds: Int {
        didSet {
            let clamped = min(max(defaultFadeMilliseconds, Self.fadeRange.lowerBound), Self.fadeRange.upperBound)
            if clamped != defaultFadeMilliseconds {
                defaultFadeMilliseconds = clamped
                return
            }
            guard defaultFadeMilliseconds != oldValue else { return }
            defaults.set(defaultFadeMilliseconds, forKey: Self.fadeKey)
            onChange?()
        }
    }

    /// Called after the default fade changes, so the open edit follows it.
    @ObservationIgnored var onChange: (() -> Void)?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.object(forKey: Self.fadeKey) as? Int ?? Self.defaultFadeMilliseconds
        defaultFadeMilliseconds = min(max(stored, Self.fadeRange.lowerBound), Self.fadeRange.upperBound)
    }

    var defaultFade: RationalTime { RationalTime(value: Int64(defaultFadeMilliseconds), timescale: 1000) }
}
