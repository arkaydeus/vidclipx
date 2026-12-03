import Foundation

/// A gain in decibels (spec §4.6). `silence` (−∞ dB) mutes.
///
/// Encodes as a JSON number, or the string `"-inf"` for silence, because JSON has no
/// infinity. Finite values round-trip exactly.
public struct Decibels: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let value: Double

    /// NaN and +∞ are not gains; they become unity and the maximum `Double` respectively.
    public init(_ value: Double) {
        if value.isNaN {
            self.value = 0
        } else if value == .infinity {
            self.value = .greatestFiniteMagnitude
        } else {
            self.value = value
        }
    }

    /// The gain for a linear amplitude factor. 0 (or less) is silence.
    public init(linear: Double) {
        self.init(linear > 0 ? 20 * Foundation.log10(linear) : -.infinity)
    }

    public static let silence = Decibels(-.infinity)
    public static let unity = Decibels(0)
    /// The loudest gain the editor allows anywhere (master and per range): +12 dB.
    public static let maximum = Decibels(12)

    public var isSilence: Bool { value == -.infinity }

    /// The amplitude factor: 0 for silence, 1 for 0 dB, about 3.98 for +12 dB.
    public var linear: Double { isSilence ? 0 : Foundation.pow(10, value / 20) }

    /// Clamped to −∞…+12 dB.
    public var clampedToEditorRange: Decibels { min(self, .maximum) }

    public static func < (lhs: Decibels, rhs: Decibels) -> Bool { lhs.value < rhs.value }

    public var description: String {
        if isSilence { return "−∞ dB" }
        let tenths = (value * 10).rounded()
        if tenths == 0 { return "0.0 dB" }
        return (tenths > 0 ? "+" : "−") + String(format: "%.1f", Swift.abs(tenths) / 10) + " dB"
    }

    private static let silenceToken = "-inf"

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            guard text == Self.silenceToken else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown gain \(text)")
            }
            self = .silence
        } else {
            let value = try container.decode(Double.self)
            guard value.isFinite else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Gain must be finite or \"-inf\"")
            }
            self.init(value)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if isSilence {
            try container.encode(Self.silenceToken)
        } else {
            try container.encode(value)
        }
    }
}
