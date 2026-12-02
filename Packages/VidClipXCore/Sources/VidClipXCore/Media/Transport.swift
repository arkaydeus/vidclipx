import Foundation

/// J/K/L shuttle (spec §4.4): L plays forward and each further press doubles the speed,
/// J does the same in reverse, K stops. Pressing the opposite direction starts again at 1×.
public struct Shuttle: Sendable, Hashable {
    public static let maximumRate: Float = 8

    public private(set) var rate: Float = 0

    public init(rate: Float = 0) {
        self.rate = rate
    }

    public mutating func forward() {
        rate = rate > 0 ? min(rate * 2, Self.maximumRate) : 1
    }

    public mutating func reverse() {
        rate = rate < 0 ? max(rate * 2, -Self.maximumRate) : -1
    }

    public mutating func stop() { rate = 0 }

    /// Space: play at 1× when stopped, otherwise stop.
    public mutating func toggle() { rate = rate == 0 ? 1 : 0 }

    /// The player reported a rate change it made itself (e.g. playback reached the end).
    public mutating func sync(to playerRate: Float) { rate = playerRate }
}

extension MediaFormatting {
    /// `HH:MM:SS:FF` (non-drop-frame) for a frame on the grid.
    public static func timecode(frame: Int64, rate: FrameRate) -> String {
        let nominal = max(1, Int64(rate.framesPerSecond.rounded()))
        let frame = max(0, frame)
        let totalSeconds = Int64((Double(frame) / rate.framesPerSecond).rounded(.down))
        // Frame within the second, from the exact start of that second on the grid.
        let secondStart = Int64((Double(totalSeconds) * rate.framesPerSecond).rounded(.up))
        let frames = min(nominal - 1, max(0, frame - secondStart))
        return String(
            format: "%02lld:%02lld:%02lld:%02lld",
            totalSeconds / 3600, totalSeconds / 60 % 60, totalSeconds % 60, frames
        )
    }

    /// A ruler label: `0:05`, `1:02:03`, or `0:05.12` when the step is under a second.
    public static func rulerLabel(seconds: Double, showsFraction: Bool) -> String {
        let clamped = max(0, seconds)
        let whole = Int64(clamped.rounded(.down))
        let (hours, minutes, secs) = (whole / 3600, whole / 60 % 60, whole % 60)
        var text = hours > 0
            ? String(format: "%lld:%02lld:%02lld", hours, minutes, secs)
            : String(format: "%lld:%02lld", minutes, secs)
        if showsFraction {
            let hundredths = Int64(((clamped - Double(whole)) * 100).rounded(.down))
            text += String(format: ".%02lld", min(99, hundredths))
        }
        return text
    }
}
