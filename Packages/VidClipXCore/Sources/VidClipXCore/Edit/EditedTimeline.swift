import CoreMedia
import Foundation

/// The Edited preview's timeline (spec §4.4): the keep-ranges joined in order. Maps between
/// source (preview file) and composition times and frames, and describes the composition's
/// frames so the player can step through them exactly.
public struct EditedTimeline: Sendable, Hashable {
    public struct Segment: Sendable, Hashable {
        public var rangeID: UUID
        public var sourceStart: RationalTime
        public var sourceEnd: RationalTime
        public var compositionStart: RationalTime
        public var firstSourceFrame: Int64
        public var firstCompositionFrame: Int64
        public var frameCount: Int64

        public var duration: RationalTime { sourceEnd - sourceStart }
        public var compositionEnd: RationalTime { compositionStart + duration }
    }

    public let segments: [Segment]
    /// The kept duration.
    public let duration: RationalTime
    /// The composition's frames: each kept source frame, shifted to its place in the join.
    public let grid: FrameGrid
    public var frameCount: Int64 { segments.reduce(0) { $0 + $1.frameCount } }
    public var lastFrame: Int64 { max(0, frameCount - 1) }
    public var isEmpty: Bool { segments.isEmpty }

    public init(edit: EditModel, bounds: EditBounds) {
        var segments: [Segment] = []
        var times: [RationalTime] = []
        var cursor = RationalTime.zero
        var compositionFrame: Int64 = 0
        for range in edit.ranges where range.end > range.start {
            let first = bounds.frame(atOrAfter: range.start)
            let endFrame = max(first, bounds.frame(atOrAfter: range.end))
            let segment = Segment(
                rangeID: range.id, sourceStart: range.start, sourceEnd: range.end, compositionStart: cursor,
                firstSourceFrame: first, firstCompositionFrame: compositionFrame, frameCount: endFrame - first
            )
            for frame in first..<endFrame {
                times.append(cursor + (bounds.grid.time(ofFrame: frame) - range.start))
            }
            segments.append(segment)
            cursor = segment.compositionEnd
            compositionFrame += segment.frameCount
        }
        self.segments = segments
        duration = cursor
        grid = FrameGrid(rate: bounds.grid.rate, frameCount: compositionFrame, presentationTimes: times, videoEnd: cursor)
    }

    // MARK: Frames

    /// The source frame shown at a composition frame.
    public func sourceFrame(forCompositionFrame frame: Int64) -> Int64 {
        guard let segment = segment(containingCompositionFrame: frame) else { return 0 }
        let offset = min(max(0, frame - segment.firstCompositionFrame), max(0, segment.frameCount - 1))
        return segment.firstSourceFrame + offset
    }

    /// The composition frame for a source frame. A frame in a gap maps to the start of the
    /// next range, and a frame after the last range to the final frame.
    public func compositionFrame(forSourceFrame frame: Int64) -> Int64 {
        for segment in segments {
            if frame < segment.firstSourceFrame { return segment.firstCompositionFrame }
            if frame < segment.firstSourceFrame + segment.frameCount {
                return segment.firstCompositionFrame + (frame - segment.firstSourceFrame)
            }
        }
        return lastFrame
    }

    /// Whether the source frame is kept.
    public func isKept(sourceFrame frame: Int64) -> Bool {
        segments.contains { frame >= $0.firstSourceFrame && frame < $0.firstSourceFrame + $0.frameCount }
    }

    private func segment(containingCompositionFrame frame: Int64) -> Segment? {
        guard !segments.isEmpty else { return nil }
        var low = 0, high = segments.count
        while low < high {
            let mid = (low + high) / 2
            if segments[mid].firstCompositionFrame <= frame { low = mid + 1 } else { high = mid }
        }
        return segments[max(0, low - 1)]
    }

    // MARK: Times

    /// The composition time of a kept source time, or nil when it falls in a gap.
    public func compositionTime(forSourceTime time: RationalTime) -> RationalTime? {
        guard let segment = segments.first(where: { $0.sourceStart <= time && time < $0.sourceEnd }) else { return nil }
        return segment.compositionStart + (time - segment.sourceStart)
    }

    /// The source time playing at a composition time.
    public func sourceTime(forCompositionTime time: RationalTime) -> RationalTime? {
        guard let segment = segments.last(where: { $0.compositionStart <= time }), time < duration || time == duration
        else { return nil }
        return segment.sourceStart + (min(time, segment.compositionEnd) - segment.compositionStart)
    }

    // MARK: Audio

    /// The gain envelope the Edited preview applies: master × range gain × edge fades.
    public func envelope(for edit: EditModel) -> AudioEnvelope {
        let master = edit.masterGain.linear
        let parts = segments.compactMap { segment -> AudioEnvelope.Segment? in
            guard let range = edit.range(id: segment.rangeID) else { return nil }
            return AudioEnvelope.Segment(
                start: segment.compositionStart.seconds, end: segment.compositionEnd.seconds,
                gain: range.gain.linear * master,
                fadeIn: edit.effectiveFadeIn(of: range).seconds, fadeOut: edit.effectiveFadeOut(of: range).seconds
            )
        }
        return AudioEnvelope(segments: parts)
    }
}
