import CoreMedia
import Foundation

/// An exact media time, `value / timescale` seconds, always stored in lowest terms.
///
/// Edit points, keyframes and the playhead use this (or `CMTime`) so positions never drift
/// through floating-point seconds (spec §5). `seconds` is for display and drawing only.
public struct RationalTime: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public private(set) var value: Int64
    /// Always positive.
    public private(set) var timescale: Int32

    public init(value: Int64, timescale: Int32) {
        precondition(timescale != 0, "RationalTime timescale must not be zero")
        var value = value
        var timescale = Int64(timescale)
        if timescale < 0 {
            value = -value
            timescale = -timescale
        }
        let divisor = Self.gcd(Swift.abs(value), timescale)
        self.value = divisor > 1 ? value / divisor : value
        self.timescale = Int32(divisor > 1 ? timescale / divisor : timescale)
    }

    /// `nil` for invalid, indefinite or infinite times.
    public init?(_ time: CMTime) {
        guard time.isNumeric, time.timescale > 0 else { return nil }
        self.init(value: time.value, timescale: time.timescale)
    }

    public static let zero = RationalTime(value: 0, timescale: 1)

    public var cmTime: CMTime { CMTime(value: value, timescale: timescale) }
    public var seconds: Double { Double(value) / Double(timescale) }
    public var description: String { "\(value)/\(timescale)" }

    public static func < (lhs: RationalTime, rhs: RationalTime) -> Bool {
        Int128(lhs.value) * Int128(rhs.timescale) < Int128(rhs.value) * Int128(lhs.timescale)
    }

    /// Parses a decimal seconds string exactly, as ffprobe prints them (`"12.345000"`).
    /// Keeps up to nine fractional digits.
    public init?(decimalSeconds text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var digits = Substring(trimmed)
        var negative = false
        if digits.first == "-" {
            negative = true
            digits = digits.dropFirst()
        }
        let parts = digits.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = parts.first, !whole.isEmpty || parts.count == 2,
              whole.allSatisfy(\.isASCII), whole.allSatisfy(\.isNumber)
        else { return nil }
        var fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.allSatisfy({ $0.isASCII && $0.isNumber }), !(whole.isEmpty && fraction.isEmpty) else { return nil }
        fraction = fraction.prefix(9)
        var scale: Int64 = 1
        for _ in fraction { scale *= 10 }
        guard let wholeValue = whole.isEmpty ? 0 : Int64(whole),
              let fractionValue = fraction.isEmpty ? 0 : Int64(fraction)
        else { return nil }
        let (product, overflow) = wholeValue.multipliedReportingOverflow(by: scale)
        guard !overflow else { return nil }
        let total = product + fractionValue
        self.init(value: negative ? -total : total, timescale: Int32(scale))
    }

    static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var (a, b) = (a, b)
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }
}

/// A rational frame rate such as `30000/1001`, as ffprobe reports it.
public struct FrameRate: Sendable, Hashable, Codable, CustomStringConvertible {
    public var numerator: Int32
    public var denominator: Int32

    public init?(numerator: Int32, denominator: Int32) {
        guard numerator > 0, denominator > 0 else { return nil }
        let divisor = Int32(RationalTime.gcd(Int64(numerator), Int64(denominator)))
        self.numerator = numerator / divisor
        self.denominator = denominator / divisor
    }

    /// Parses `"30000/1001"` or `"25"`. `nil` for `0/0` and other invalid rates.
    public init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let numerator = Int32(parts[0]) else { return nil }
        let denominator = parts.count == 2 ? Int32(parts[1]) : 1
        guard let denominator else { return nil }
        self.init(numerator: numerator, denominator: denominator)
    }

    public var framesPerSecond: Double { Double(numerator) / Double(denominator) }
    /// The duration of one frame, exactly.
    public var frameDuration: RationalTime { RationalTime(value: Int64(denominator), timescale: numerator) }
    public var description: String { "\(numerator)/\(denominator)" }

    /// The value shown to people, e.g. `29.97 fps`, `24 fps`.
    public var displayString: String {
        let fps = framesPerSecond
        if denominator == 1 { return "\(numerator) fps" }
        return fps.formatted(.number.precision(.fractionLength(0...3))) + " fps"
    }
}

/// The source frame grid: frame `n` starts at exactly `n × frameDuration`.
///
/// Seeks target the middle of a frame (`seekTime(forFrame:)`), so a seek lands on the
/// intended frame even when a container stores frame times rounded to its own timebase
/// (Matroska uses milliseconds, so frame 1 at 24 fps is stored at 42 ms, not 41.67 ms).
public struct FrameGrid: Sendable, Hashable, Codable {
    public var rate: FrameRate
    /// The number of frames in the source, when known.
    public var frameCount: Int64?

    public init(rate: FrameRate, frameCount: Int64? = nil) {
        self.rate = rate
        self.frameCount = frameCount.map { Swift.max(0, $0) }
    }

    public var frameDuration: RationalTime { rate.frameDuration }

    /// The start of frame `n`.
    public func time(ofFrame frame: Int64) -> RationalTime {
        RationalTime(value: frame * Int64(rate.denominator), timescale: rate.numerator)
    }

    /// The middle of frame `n`, used as the seek target.
    public func seekTime(forFrame frame: Int64) -> RationalTime {
        let (numerator, overflow) = rate.numerator.multipliedReportingOverflow(by: 2)
        if overflow {
            return time(ofFrame: frame)
        }
        return RationalTime(value: (2 * frame + 1) * Int64(rate.denominator), timescale: numerator)
    }

    /// The frame on screen at `time`. A time up to a quarter frame before a frame's start
    /// counts as that frame, because containers store frame times rounded to their timebase
    /// (frame 2 at 24 fps is 83 ms in Matroska, a little before 83.33 ms). Seek targets in the
    /// middle of a frame are unaffected. Negative times map to frame 0.
    public func frame(at time: RationalTime) -> Int64 {
        guard time.value > 0 else { return 0 }
        // floor(time × rate + 1/4) = floor((4·value·num + timescale·den) / (4·timescale·den))
        let numerator = 4 * Int128(time.value) * Int128(rate.numerator) + Int128(time.timescale) * Int128(rate.denominator)
        let denominator = 4 * Int128(time.timescale) * Int128(rate.denominator)
        return Int64(clamping: numerator / denominator)
    }

    public func frame(at time: CMTime) -> Int64 {
        RationalTime(time).map(frame(at:)) ?? 0
    }

    /// The last frame, from the frame count or (failing that) the duration.
    public func lastFrame(duration: RationalTime?) -> Int64 {
        if let frameCount, frameCount > 0 { return frameCount - 1 }
        guard let duration else { return 0 }
        let frames = frame(at: duration)
        // A duration that ends exactly on a frame boundary doesn't include that frame.
        return Swift.max(0, time(ofFrame: frames) == duration ? frames - 1 : frames)
    }

    /// The start of the frame containing `time`.
    public func snap(_ time: RationalTime) -> RationalTime { self.time(ofFrame: frame(at: time)) }

    /// The frame exactly `seconds` away from the start of `frame` (one second at 29.97 fps is
    /// 29 or 30 frames, depending on where it starts).
    public func frame(_ frame: Int64, offsetBySeconds seconds: Int64) -> Int64 {
        let start = time(ofFrame: frame)
        let (shift, overflow) = seconds.multipliedReportingOverflow(by: Int64(start.timescale))
        guard !overflow else { return seconds < 0 ? 0 : .max }
        return self.frame(at: RationalTime(value: start.value + shift, timescale: start.timescale))
    }
}
