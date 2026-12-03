import Foundation

/// The ripple timeline (spec §4.4): the kept sections placed end to end in source order, with
/// no gaps. Maps between edited and source frames and times for the timeline's drawing, clicks
/// and edge drags, without the per-frame table the player's `EditedTimeline` needs.
///
/// "Edited" times and frames are positions in the joined clip; "source" ones are positions in
/// the preview file. A source frame in a deleted part maps to the start of the next section.
public struct EditedLayout: Sendable, Hashable {
    public typealias Section = EditedTimeline.Segment

    public let bounds: EditBounds
    public let sections: [Section]
    /// The edited clip's length: every section joined.
    public let duration: RationalTime
    public let frameCount: Int64

    public init(edit: EditModel, bounds: EditBounds) {
        self.bounds = bounds
        var sections: [Section] = []
        var cursor = RationalTime.zero
        var editedFrame: Int64 = 0
        for range in edit.ranges where range.end > range.start {
            let first = bounds.frame(atOrAfter: range.start)
            let endFrame = max(first, bounds.frame(atOrAfter: range.end))
            let section = Section(
                rangeID: range.id, sourceStart: range.start, sourceEnd: range.end, compositionStart: cursor,
                firstSourceFrame: first, firstCompositionFrame: editedFrame, frameCount: endFrame - first
            )
            sections.append(section)
            cursor = section.compositionEnd
            editedFrame += section.frameCount
        }
        self.sections = sections
        duration = cursor
        frameCount = editedFrame
    }

    public var isEmpty: Bool { sections.isEmpty }
    /// The last edited frame (0 when there are none).
    public var lastFrame: Int64 { max(0, frameCount - 1) }

    // MARK: Sections

    /// The index of the section holding an edited frame. Frames past the end belong to the last.
    public func sectionIndex(containingEditedFrame frame: Int64) -> Int? {
        guard !sections.isEmpty else { return nil }
        var low = 0, high = sections.count
        while low < high {
            let mid = (low + high) / 2
            if sections[mid].firstCompositionFrame <= frame { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    /// The index of the section playing at an edited time. The end of the clip belongs to the last.
    public func sectionIndex(atEditedTime time: RationalTime) -> Int? {
        guard !sections.isEmpty else { return nil }
        var low = 0, high = sections.count
        while low < high {
            let mid = (low + high) / 2
            if sections[mid].compositionStart <= time { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    /// The section a source frame belongs to, or nil when it was deleted.
    public func sectionIndex(containingSourceFrame frame: Int64) -> Int? {
        sections.firstIndex { frame >= $0.firstSourceFrame && frame < $0.firstSourceFrame + $0.frameCount }
    }

    // MARK: Frames

    /// The source frame shown at an edited frame (clamped to the clip).
    public func sourceFrame(forEditedFrame frame: Int64) -> Int64 {
        guard let index = sectionIndex(containingEditedFrame: frame) else { return 0 }
        let section = sections[index]
        let offset = min(max(0, frame - section.firstCompositionFrame), max(0, section.frameCount - 1))
        return section.firstSourceFrame + offset
    }

    /// The edited frame showing a source frame. A deleted frame maps to the start of the next
    /// section, and a frame after the last section to the final frame.
    public func editedFrame(forSourceFrame frame: Int64) -> Int64 {
        for section in sections {
            if frame < section.firstSourceFrame { return section.firstCompositionFrame }
            if frame < section.firstSourceFrame + section.frameCount {
                return section.firstCompositionFrame + (frame - section.firstSourceFrame)
            }
        }
        return lastFrame
    }

    /// Where an edited frame starts in the clip; `frameCount` (or later) is the end.
    public func editedTime(ofFrame frame: Int64) -> RationalTime {
        guard frame < frameCount, let index = sectionIndex(containingEditedFrame: max(0, frame)) else { return duration }
        let section = sections[index]
        let source = bounds.boundary(ofFrame: section.firstSourceFrame + (max(0, frame) - section.firstCompositionFrame))
        return section.compositionStart + (max(section.sourceStart, source) - section.sourceStart)
    }

    /// The edited frame playing at an edited time (clamped to the clip).
    public func editedFrame(at time: RationalTime) -> Int64 {
        guard let index = sectionIndex(atEditedTime: time) else { return 0 }
        let section = sections[index]
        guard section.frameCount > 0 else { return section.firstCompositionFrame }
        let source = section.sourceStart + (max(section.compositionStart, time) - section.compositionStart)
        let frame = min(max(bounds.grid.frame(at: source), section.firstSourceFrame), section.firstSourceFrame + section.frameCount - 1)
        return section.firstCompositionFrame + (frame - section.firstSourceFrame)
    }

    /// The edited frame at a drawing coordinate, using the same scale as the drawn boundaries.
    public func editedFrame(atPosition position: Double, unitsPerSecond: Double) -> Int64 {
        var low: Int64 = 0
        var high = frameCount
        while low < high {
            let mid = low + (high - low) / 2
            if editedTime(ofFrame: mid).seconds * unitsPerSecond <= position {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return max(0, low - 1)
    }

    /// The source boundary where an edited frame starts: a split or in point there.
    public func sourceBoundary(atStartOfEditedFrame frame: Int64) -> RationalTime {
        guard frame < frameCount else { return sections.last?.sourceEnd ?? .zero }
        return bounds.boundary(ofFrame: sourceFrame(forEditedFrame: frame))
    }

    /// The source boundary where an edited frame ends: an out point after it.
    public func sourceBoundary(atEndOfEditedFrame frame: Int64) -> RationalTime {
        guard frame < frameCount, let index = sectionIndex(containingEditedFrame: max(0, frame)) else {
            return sections.last?.sourceEnd ?? .zero
        }
        return min(sections[index].sourceEnd, bounds.boundary(ofFrame: sourceFrame(forEditedFrame: frame) + 1))
    }

    // MARK: Times

    /// The edited time of a kept source time, or nil when it was deleted.
    public func editedTime(forSourceTime time: RationalTime) -> RationalTime? {
        guard let section = sections.first(where: { $0.sourceStart <= time && time < $0.sourceEnd }) else { return nil }
        return section.compositionStart + (time - section.sourceStart)
    }

    /// The source time playing at an edited time (the end of the clip maps to the last section's end).
    public func sourceTime(forEditedTime time: RationalTime) -> RationalTime? {
        guard let index = sectionIndex(atEditedTime: time), time >= .zero, time <= duration else { return nil }
        let section = sections[index]
        return section.sourceStart + (min(time, section.compositionEnd) - section.compositionStart)
    }

    /// The kept source, with adjacent sections joined. Two edits with the same spans play the
    /// same composition; only their section edges (fades) differ.
    public var keptSpans: [SourceSpan] {
        var spans: [SourceSpan] = []
        for section in sections {
            if let last = spans.last, last.end == section.sourceStart {
                spans[spans.count - 1].end = section.sourceEnd
            } else {
                spans.append(SourceSpan(start: section.sourceStart, end: section.sourceEnd))
            }
        }
        return spans
    }

    public struct SourceSpan: Sendable, Hashable {
        public var start: RationalTime
        public var end: RationalTime
    }

    // MARK: Drawing positions (seconds)

    /// One section as the timeline draws it, in seconds.
    public struct Piece: Sendable, Hashable {
        public var index: Int
        public var rangeID: UUID
        public var editedStart: Double
        public var editedEnd: Double
        public var sourceStart: Double
        public var sourceEnd: Double

        /// The source position drawn at an edited position inside this piece.
        public func sourceSeconds(atEditedSeconds edited: Double) -> Double {
            sourceStart + (edited - editedStart)
        }
    }

    public var pieces: [Piece] {
        sections.enumerated().map { index, section in
            Piece(
                index: index, rangeID: section.rangeID, editedStart: section.compositionStart.seconds,
                editedEnd: section.compositionEnd.seconds, sourceStart: section.sourceStart.seconds,
                sourceEnd: section.sourceEnd.seconds
            )
        }
    }

    /// The sections overlapping the edited interval `start...end` (seconds), in order.
    public func pieces(fromSeconds start: Double, toSeconds end: Double) -> [Piece] {
        pieces.filter { $0.editedEnd > start && $0.editedStart <= end }
    }

    /// Edited positions of sorted source times (keyframes) inside `start...end`, section by
    /// section. Times in deleted parts are left out.
    public func editedSeconds(ofSortedSourceSeconds times: [Double], fromSeconds start: Double, toSeconds end: Double) -> [Double] {
        guard !times.isEmpty else { return [] }
        var positions: [Double] = []
        for piece in pieces(fromSeconds: start, toSeconds: end) {
            let sourceLow = max(piece.sourceStart, piece.sourceSeconds(atEditedSeconds: start))
            let sourceHigh = min(piece.sourceEnd, piece.sourceSeconds(atEditedSeconds: end))
            var low = 0, high = times.count
            while low < high {
                let mid = (low + high) / 2
                if times[mid] < sourceLow { low = mid + 1 } else { high = mid }
            }
            for index in low..<times.count {
                let time = times[index]
                guard time < piece.sourceEnd, time <= sourceHigh else { break }
                positions.append(piece.editedStart + (time - piece.sourceStart))
            }
        }
        return positions
    }

    // MARK: Hit testing

    /// What a pointer at an edited position touches.
    public enum Hit: Sendable, Hashable {
        case edge(UUID, EditModel.Edge)
        case section(UUID)
    }

    /// The nearest section edge within `tolerance` seconds, or the section under the pointer.
    /// On a boundary shared by two sections, the side the pointer is on wins.
    public func hit(atSeconds position: Double, tolerance: Double) -> Hit? {
        var best: (hit: Hit, score: Double)?
        for piece in pieces(fromSeconds: position - tolerance, toSeconds: position + tolerance) {
            for (edge, edgePosition) in [(EditModel.Edge.start, piece.editedStart), (.end, piece.editedEnd)] {
                let distance = abs(position - edgePosition)
                guard distance <= tolerance else { continue }
                let inside = edge == .start ? position >= edgePosition : position <= edgePosition
                let score = distance - (inside ? tolerance / 10 : 0)
                if score < (best?.score ?? .infinity) { best = (.edge(piece.rangeID, edge), score) }
            }
        }
        if let best { return best.hit }
        return section(atSeconds: position).map(Hit.section)
    }

    /// The section under an edited position, or nil outside the clip.
    public func section(atSeconds position: Double) -> UUID? {
        pieces.first { $0.editedStart <= position && position < $0.editedEnd }?.rangeID
    }
}

extension EditModel {
    /// The edit of a newly opened source: one section covering the whole of it.
    public static func wholeSource(in bounds: EditBounds, defaultFade: RationalTime = EditModel.standardFade) -> EditModel {
        let start = bounds.boundary(ofFrame: 0)
        guard bounds.end > start else { return EditModel(defaultFade: defaultFade) }
        return EditModel(ranges: [KeepRange(start: start, end: bounds.end)], defaultFade: defaultFade)
    }

    /// Cuts at the start of `first` and the end of `last` (source frames, either order) and
    /// returns the sections between, in order. Points already on a section edge or in a deleted
    /// part need no cut.
    @discardableResult
    public mutating func markSection(fromSourceFrame first: Int64, throughSourceFrame last: Int64, in bounds: EditBounds) -> [UUID] {
        let (low, high) = (min(first, last), max(first, last))
        let start = bounds.boundary(ofFrame: low)
        let end = bounds.boundary(ofFrame: min(high, bounds.lastFrame) + 1)
        split(at: start, in: bounds)
        split(at: end, in: bounds)
        return ranges.filter { $0.start >= start && $0.end <= end }.map(\.id)
    }

    /// The same, with in and out points given as frames of the edited clip.
    @discardableResult
    public mutating func markSection(fromEditedFrame first: Int64, throughEditedFrame last: Int64, in bounds: EditBounds) -> [UUID] {
        let layout = EditedLayout(edit: self, bounds: bounds)
        guard !layout.isEmpty else { return [] }
        let (low, high) = (min(first, last), max(first, last))
        return markSection(
            fromSourceFrame: layout.sourceFrame(forEditedFrame: low),
            throughSourceFrame: layout.sourceFrame(forEditedFrame: high), in: bounds
        )
    }

    /// Splits the section at an edited frame where that frame starts. Returns the new right
    /// part's id, or nil when the frame already starts a section.
    @discardableResult
    public mutating func split(atEditedFrame frame: Int64, in bounds: EditBounds) -> UUID? {
        let layout = EditedLayout(edit: self, bounds: bounds)
        guard !layout.isEmpty, frame > 0, frame < layout.frameCount else { return nil }
        return split(at: layout.sourceBoundary(atStartOfEditedFrame: frame), in: bounds)
    }

    /// A ripple trim: moves an edge from where the drag started (`origin`, source time) by the
    /// pointer's movement on the edited timeline. Outward drags recover deleted source up to the
    /// neighbouring section; inward drags keep at least one frame (`moveEdge`).
    public mutating func trimEdge(
        _ edge: Edge, ofRange id: UUID, from origin: RationalTime, by delta: RationalTime, in bounds: EditBounds
    ) {
        moveEdge(edge, ofRange: id, to: origin + delta, in: bounds)
    }
}
