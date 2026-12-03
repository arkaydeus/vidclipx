import Foundation

/// The frame boundaries edit points may sit on: the start of each frame on the preview
/// timeline, and the end of the source.
public struct EditBounds: Sendable, Hashable {
    public let grid: FrameGrid
    public let lastFrame: Int64
    /// The end of the source: the end of the last frame, or the duration when it is shorter.
    public let end: RationalTime

    public init(grid: FrameGrid, duration: RationalTime?) {
        self.grid = grid
        lastFrame = min(grid.lastFrame(duration: duration), .max - 1)
        let frameEnd = grid.time(ofFrame: lastFrame + 1)
        if let duration, duration > .zero {
            end = min(frameEnd, duration)
        } else {
            end = frameEnd
        }
    }

    /// The start of `frame`; `lastFrame + 1` (or later) is the end of the source.
    public func boundary(ofFrame frame: Int64) -> RationalTime {
        if frame > lastFrame { return end }
        return min(max(.zero, grid.time(ofFrame: max(0, frame))), end)
    }

    /// The index of the first frame starting at or after `time` (`lastFrame + 1` at the end).
    public func frame(atOrAfter time: RationalTime) -> Int64 {
        if time <= boundary(ofFrame: 0) { return 0 }
        if time >= end { return lastFrame + 1 }
        let frame = grid.frame(at: time)
        return grid.time(ofFrame: frame) < time ? frame + 1 : frame
    }

    /// The boundary nearest `time` (the earlier one on a tie), within the source.
    public func nearestBoundary(to time: RationalTime) -> RationalTime {
        let first = boundary(ofFrame: 0)
        if time <= first { return first }
        if time >= end { return end }
        let frame = min(grid.frame(at: time), lastFrame)
        let before = boundary(ofFrame: frame)
        let after = boundary(ofFrame: frame + 1)
        return (time - before) <= (after - time) ? before : after
    }
}

/// One kept part of the source (spec §4.5), half-open: `start` is the first kept frame's start
/// and `end` the start of the frame after the last kept one (or the end of the source).
public struct KeepRange: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var start: RationalTime
    public var end: RationalTime
    /// Gain for this range on top of the master gain.
    public var gain: Decibels
    /// Overrides the edit's default fade length at the range's start. `nil` uses the default.
    public var fadeIn: RationalTime?
    /// Overrides the edit's default fade length at the range's end. `nil` uses the default.
    public var fadeOut: RationalTime?

    public init(
        id: UUID = UUID(), start: RationalTime, end: RationalTime, gain: Decibels = .unity,
        fadeIn: RationalTime? = nil, fadeOut: RationalTime? = nil
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.gain = gain
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
    }

    public var duration: RationalTime { end - start }

    public func contains(_ time: RationalTime) -> Bool { start <= time && time < end }
}

/// The edit for one source (spec §4.5–4.6): normalized keep-ranges with per-range gain and
/// fade overrides, the master gain and the default fade length.
///
/// Codable and stable so projects and autosave (M6) can store it. Times are exact rationals.
public struct EditModel: Sendable, Hashable, Codable {
    public static let currentVersion = 1
    /// 20 ms (spec §4.6).
    public static let standardFade = RationalTime(value: 1, timescale: 50)
    /// The longest fade the editor accepts.
    public static let maximumFade = RationalTime(value: 10, timescale: 1)

    public enum Edge: String, Sendable, Hashable, Codable {
        case start, end
    }

    public var version: Int
    /// Sorted by start; never overlapping (adjacent ranges stay separate).
    public private(set) var ranges: [KeepRange]
    /// −∞…+12 dB.
    public private(set) var masterGain: Decibels
    /// Applied at every range edge without its own override.
    public private(set) var defaultFade: RationalTime

    public init(ranges: [KeepRange] = [], masterGain: Decibels = .unity, defaultFade: RationalTime = EditModel.standardFade) {
        version = Self.currentVersion
        self.ranges = ranges
        self.masterGain = masterGain.clampedToEditorRange
        self.defaultFade = Self.clampFade(defaultFade)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container, debugDescription: "Edit version \(version) is newer than this app"
            )
        }
        let decodedRanges = try container.decode([KeepRange].self, forKey: .ranges)
        var previousEnd = RationalTime.zero
        var ids: Set<UUID> = []
        for range in decodedRanges {
            guard range.start >= previousEnd, range.end > range.start, ids.insert(range.id).inserted else {
                throw DecodingError.dataCorruptedError(
                    forKey: .ranges, in: container, debugDescription: "Keep-ranges must be ordered, disjoint and non-empty with unique IDs"
                )
            }
            previousEnd = range.end
        }
        ranges = decodedRanges.map(Self.clampAudio)
        masterGain = try container.decode(Decibels.self, forKey: .masterGain).clampedToEditorRange
        defaultFade = try Self.clampFade(container.decode(RationalTime.self, forKey: .defaultFade))
    }

    public var isEmpty: Bool { ranges.isEmpty }

    public func range(id: UUID) -> KeepRange? { ranges.first { $0.id == id } }

    public func range(containing time: RationalTime) -> KeepRange? { ranges.first { $0.contains(time) } }

    /// The kept duration: every range joined.
    public var duration: RationalTime { ranges.reduce(.zero) { $0 + $1.duration } }

    // MARK: Normalization

    /// Snaps every edge to the nearest frame boundary inside the source, drops empty ranges,
    /// sorts by start and merges overlapping ranges. A merged range keeps the earlier range's
    /// identity, gain and fade-in, and takes the fade-out of whichever range ends last.
    /// For equal starts, the first range in the edit keeps its settings. Adjacent ranges
    /// (one ends where the next starts) stay separate.
    public mutating func normalize(in bounds: EditBounds) {
        var snapped: [KeepRange] = []
        for var range in ranges {
            range.start = bounds.nearestBoundary(to: range.start)
            range.end = bounds.nearestBoundary(to: range.end)
            if range.end > range.start { snapped.append(Self.clampAudio(range)) }
        }
        snapped.sort { $0.start < $1.start }
        var merged: [KeepRange] = []
        for range in snapped {
            if var last = merged.last, range.start < last.end {
                if range.end > last.end {
                    last.end = range.end
                    last.fadeOut = range.fadeOut
                }
                merged[merged.count - 1] = last
            } else {
                merged.append(range)
            }
        }
        ranges = merged
    }

    private static func clampAudio(_ range: KeepRange) -> KeepRange {
        var range = range
        range.gain = range.gain.clampedToEditorRange
        range.fadeIn = range.fadeIn.map(Self.clampFade)
        range.fadeOut = range.fadeOut.map(Self.clampFade)
        return range
    }

    public func normalized(in bounds: EditBounds) -> EditModel {
        var copy = self
        copy.normalize(in: bounds)
        return copy
    }

    // MARK: Edits

    /// Adds a range between two times (in either order). Overlapping ranges merge.
    /// Returns the id of the range now covering `start`, or nil when the range was empty.
    @discardableResult
    public mutating func addRange(from a: RationalTime, to b: RationalTime, in bounds: EditBounds) -> UUID? {
        let range = KeepRange(start: min(a, b), end: max(a, b))
        ranges.append(range)
        normalize(in: bounds)
        let start = bounds.nearestBoundary(to: range.start)
        return self.range(containing: start)?.id
    }

    /// Adds the frames `first...last` (inclusive, either order).
    @discardableResult
    public mutating func addRange(frames first: Int64, through last: Int64, in bounds: EditBounds) -> UUID? {
        let (low, high) = (min(first, last), max(first, last))
        return addRange(
            from: bounds.boundary(ofFrame: low),
            to: bounds.boundary(ofFrame: min(high, bounds.lastFrame) + 1), in: bounds
        )
    }

    /// Splits the range containing `time` at the frame boundary nearest it. The left part keeps
    /// the range's identity and fade-in; the right part gets a new id and keeps the fade-out.
    /// Both keep the gain. Returns the new right part's id, or nil when nothing was split.
    @discardableResult
    public mutating func split(at time: RationalTime, in bounds: EditBounds) -> UUID? {
        let point = bounds.nearestBoundary(to: time)
        guard let index = ranges.firstIndex(where: { $0.start < point && point < $0.end }) else { return nil }
        let original = ranges[index]
        var left = original
        left.end = point
        left.fadeOut = nil
        let right = KeepRange(start: point, end: original.end, gain: original.gain, fadeIn: nil, fadeOut: original.fadeOut)
        ranges[index] = left
        ranges.insert(right, at: index + 1)
        return right.id
    }

    @discardableResult
    public mutating func removeRange(id: UUID) -> Bool {
        guard let index = ranges.firstIndex(where: { $0.id == id }) else { return false }
        ranges.remove(at: index)
        return true
    }

    public mutating func removeAllRanges() { ranges.removeAll() }

    /// Moves one edge of a range to the frame boundary nearest `time`. The edge stops at the
    /// neighbouring ranges and keeps the range at least one frame long.
    public mutating func moveEdge(_ edge: Edge, ofRange id: UUID, to time: RationalTime, in bounds: EditBounds) {
        guard let index = ranges.firstIndex(where: { $0.id == id }) else { return }
        var range = ranges[index]
        let target = bounds.nearestBoundary(to: time)
        switch edge {
        case .start:
            let lower = index > 0 ? ranges[index - 1].end : .zero
            let upper = bounds.boundary(ofFrame: bounds.frame(atOrAfter: range.end) - 1)
            range.start = max(lower, min(target, upper))
        case .end:
            let lower = bounds.boundary(ofFrame: bounds.frame(atOrAfter: range.start) + 1)
            let upper = index + 1 < ranges.count ? ranges[index + 1].start : bounds.end
            range.end = min(upper, max(target, lower))
        }
        guard range.end > range.start else { return }
        ranges[index] = range
    }

    public mutating func setGain(_ gain: Decibels, ofRange id: UUID) {
        guard let index = ranges.firstIndex(where: { $0.id == id }) else { return }
        ranges[index].gain = gain.clampedToEditorRange
    }

    /// `nil` returns the edge to the default fade length.
    public mutating func setFade(_ edge: Edge, ofRange id: UUID, to length: RationalTime?) {
        guard let index = ranges.firstIndex(where: { $0.id == id }) else { return }
        let length = length.map(Self.clampFade)
        switch edge {
        case .start: ranges[index].fadeIn = length
        case .end: ranges[index].fadeOut = length
        }
    }

    public mutating func setMasterGain(_ gain: Decibels) {
        masterGain = gain.clampedToEditorRange
    }

    public mutating func setDefaultFade(_ length: RationalTime) {
        defaultFade = Self.clampFade(length)
    }

    // MARK: Fades

    /// The fade-in length used for a range: its override or the default, at most half the range.
    public func effectiveFadeIn(of range: KeepRange) -> RationalTime {
        Self.limit(range.fadeIn ?? defaultFade, to: range)
    }

    /// The fade-out length used for a range: its override or the default, at most half the range.
    public func effectiveFadeOut(of range: KeepRange) -> RationalTime {
        Self.limit(range.fadeOut ?? defaultFade, to: range)
    }

    private static func limit(_ fade: RationalTime, to range: KeepRange) -> RationalTime {
        max(.zero, min(fade, range.duration.halved))
    }

    static func clampFade(_ length: RationalTime) -> RationalTime {
        max(.zero, min(length, maximumFade))
    }
}

extension RationalTime {
    /// Exactly half, when the doubled timescale still fits; otherwise rounded down.
    var halved: RationalTime {
        if value % 2 == 0 { return RationalTime(value: value / 2, timescale: timescale) }
        if let doubled = Int32(exactly: Int64(timescale) * 2) { return RationalTime(value: value, timescale: doubled) }
        return RationalTime(value: value / 2, timescale: timescale)
    }
}
