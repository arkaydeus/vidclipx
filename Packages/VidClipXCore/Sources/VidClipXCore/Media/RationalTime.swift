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
        let divisor = Self.gcd(Swift.abs(value % timescale), timescale)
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
        let (total, sumOverflow) = product.addingReportingOverflow(fractionValue)
        guard !sumOverflow else { return nil }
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

/// Frame positions on the preview timeline. Video uses the actual presentation times;
/// audio-only and unindexed assets use a uniform grid at the nominal frame rate.
public struct FrameGrid: Sendable, Hashable, Codable {
    public var rate: FrameRate
    public var frameCount: Int64?
    public private(set) var presentationTimes: [RationalTime]?
    public private(set) var videoEnd: RationalTime?

    public init(
        rate: FrameRate, frameCount: Int64? = nil,
        presentationTimes: [RationalTime]? = nil, videoEnd: RationalTime? = nil
    ) {
        self.rate = rate
        self.presentationTimes = presentationTimes.flatMap { $0.isEmpty ? nil : $0 }
        self.frameCount = self.presentationTimes.map { Int64($0.count) } ?? frameCount.map { Swift.max(0, $0) }
        self.videoEnd = videoEnd
    }

    public var frameDuration: RationalTime { rate.frameDuration }

    /// The start of frame `n`. The frame after the final video frame starts at end of video.
    public func time(ofFrame frame: Int64) -> RationalTime {
        if let times = presentationTimes, frame >= 0 {
            if frame < times.count { return times[Int(frame)] }
            if let videoEnd { return videoEnd }
            return RationalTime(CMTimeAdd(times[times.count - 1].cmTime, frameDuration.cmTime)) ?? times[times.count - 1]
        }
        let value = Int128(frame) * Int128(rate.denominator)
        return RationalTime(value: Int64(clamping: value), timescale: rate.numerator)
    }

    /// A position within the frame interval, including a short final interval.
    public func seekTime(forFrame frame: Int64, before duration: RationalTime? = nil) -> RationalTime {
        let start = time(ofFrame: frame)
        var end = time(ofFrame: frame == .max ? frame : frame + 1)
        if let duration, duration > .zero { end = min(end, duration) }
        guard end > start else {
            return duration.map { $0 > .zero && $0 <= start ? .zero : start } ?? start
        }
        let offset = CMTimeMultiplyByRatio(CMTimeSubtract(end.cmTime, start.cmTime), multiplier: 1, divisor: 2)
        let middle = RationalTime(CMTimeAdd(start.cmTime, offset))
        return middle.flatMap { $0 >= start && $0 < end ? $0 : nil } ?? start
    }

    /// The frame whose presentation interval contains `time`.
    public func frame(at time: RationalTime) -> Int64 {
        if let times = presentationTimes {
            var low = 0, high = times.count
            while low < high {
                let mid = (low + high) / 2
                if times[mid] <= time { low = mid + 1 } else { high = mid }
            }
            return Int64(max(0, low - 1))
        }
        guard time.value > 0 else { return 0 }
        let numerator = Int128(time.value) * Int128(rate.numerator)
        let denominator = Int128(time.timescale) * Int128(rate.denominator)
        return Int64(clamping: numerator / denominator)
    }

    public func frame(at time: CMTime) -> Int64 {
        RationalTime(time).map(frame(at:)) ?? 0
    }

    /// The last frame, from the frame count or the half-open duration interval.
    public func lastFrame(duration: RationalTime?) -> Int64 {
        if let frameCount, frameCount > 0 { return frameCount - 1 }
        guard let duration else { return 0 }
        let frames = frame(at: duration)
        return max(0, time(ofFrame: frames) == duration ? frames - 1 : frames)
    }

    /// The start of the frame containing `time`.
    public func snap(_ time: RationalTime) -> RationalTime { self.time(ofFrame: frame(at: time)) }

    /// The frame containing the time `seconds` away from the start of `frame`.
    public func frame(_ frame: Int64, offsetBySeconds seconds: Int64) -> Int64 {
        let start = time(ofFrame: frame)
        let value = Int128(start.value) + Int128(seconds) * Int128(start.timescale)
        return self.frame(at: RationalTime(value: Int64(clamping: value), timescale: start.timescale))
    }
}
