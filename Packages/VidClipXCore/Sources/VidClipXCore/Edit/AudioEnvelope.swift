import Foundation
import Synchronization

/// A gain curve over composition time (seconds): per segment, a constant gain with linear
/// fade-in and fade-out ramps, and silence between segments. Floating-point seconds are
/// fine here; edit points stay rational in `EditModel`.
///
/// Linear ramps match ffmpeg's default `afade` curve (`tri`), which export uses (M4).
public struct AudioEnvelope: Sendable, Hashable {
    public struct Segment: Sendable, Hashable {
        public var start: Double
        public var end: Double
        /// Linear amplitude factor, master gain included.
        public var gain: Double
        public var fadeIn: Double
        public var fadeOut: Double

        public init(start: Double, end: Double, gain: Double, fadeIn: Double, fadeOut: Double) {
            self.start = start
            self.end = end
            self.gain = gain
            self.fadeIn = fadeIn
            self.fadeOut = fadeOut
        }

        func gain(at time: Double) -> Double {
            var factor = gain
            if fadeIn > 0, time - start < fadeIn { factor *= max(0, (time - start) / fadeIn) }
            if fadeOut > 0, end - time < fadeOut { factor *= max(0, (end - time) / fadeOut) }
            return factor
        }
    }

    /// Sorted, non-overlapping. Empty means pass audio through unchanged (Source preview).
    public var segments: [Segment]

    public init(segments: [Segment]) {
        self.segments = segments
    }

    /// Unity gain everywhere: metering only.
    public static let passThrough = AudioEnvelope(segments: [])

    public var isPassThrough: Bool { segments.isEmpty }

    /// The amplitude factor at `time` (seconds on the composition timeline).
    public func gain(at time: Double) -> Double {
        guard !segments.isEmpty else { return 1 }
        var index = 0
        return gain(at: time, hint: &index)
    }

    /// `hint` remembers the last segment so a buffer's samples are found in constant time.
    func gain(at time: Double, hint index: inout Int) -> Double {
        if index >= segments.count || time < segments[index].start { index = 0 }
        while index < segments.count, time >= segments[index].end { index += 1 }
        guard index < segments.count, time >= segments[index].start else { return 0 }
        return segments[index].gain(at: time)
    }

    /// Applies the envelope to 32-bit float samples in place and returns the peak magnitude per
    /// channel after gain. `startTime` is the first sample's time; each sample is evaluated at its
    /// centre. `channels` holds one pointer per channel with `stride` floats between samples.
    public func apply(
        channels: [UnsafeMutablePointer<Float>], stride: Int, frameCount: Int,
        startTime: Double?, sampleRate: Double
    ) -> [Float] {
        var peaks = [Float](repeating: 0, count: channels.count)
        guard frameCount > 0, !channels.isEmpty else { return peaks }
        let passThrough = segments.isEmpty || startTime == nil || !(sampleRate > 0)
        var hint = 0
        for frame in 0..<frameCount {
            var factor: Float = 1
            if !passThrough, let startTime {
                let time = startTime + (Double(frame) + 0.5) / sampleRate
                factor = Float(gain(at: time, hint: &hint))
            }
            for (channel, samples) in channels.enumerated() {
                let index = frame * stride
                let value = samples[index] * factor
                if factor != 1 { samples[index] = value }
                let magnitude = Swift.abs(value)
                if magnitude > peaks[channel] { peaks[channel] = magnitude }
            }
        }
        return peaks
    }
}

/// Output level for the meter (spec §4.6). The audio thread records each buffer's peaks; the
/// UI reads a level that falls 24 dB per second after the last peak, without consuming it, so
/// several meters can show the same signal.
public final class LevelMeter: Sendable {
    public struct Reading: Sendable, Hashable {
        /// Linear peak per side (left, right). Mono shows the same value on both.
        public var left: Float
        public var right: Float

        public static let silent = Reading(left: 0, right: 0)
    }

    /// dB per second.
    public static let fallRate: Double = 24

    private struct State {
        var left: Float = 0
        var right: Float = 0
        var time: Double = 0
    }

    private let state = Mutex(State())

    public init() {}

    public static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    /// Folds channels onto two sides: even channels left, odd channels right.
    public func record(peaks: [Float], at time: Double = LevelMeter.now()) {
        guard !peaks.isEmpty else { return }
        var left: Float = 0, right: Float = 0
        for (index, peak) in peaks.enumerated() {
            if index % 2 == 0 { left = max(left, peak) } else { right = max(right, peak) }
        }
        if peaks.count == 1 { right = left }
        state.withLock { state in
            let decay = Self.decay(over: time - state.time)
            state.left = max(left, state.left * decay)
            state.right = max(right, state.right * decay)
            state.time = time
        }
    }

    public func reading(at time: Double = LevelMeter.now()) -> Reading {
        state.withLock { state in
            let decay = Self.decay(over: time - state.time)
            return Reading(left: state.left * decay, right: state.right * decay)
        }
    }

    public func reset() {
        state.withLock { $0 = State() }
    }

    static func decay(over seconds: Double) -> Float {
        guard seconds > 0 else { return 1 }
        return Float(Foundation.pow(10, -fallRate * seconds / 20))
    }
}
