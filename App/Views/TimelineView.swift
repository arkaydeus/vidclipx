import AppKit
import CoreMedia
import SwiftUI
import VidClipXCore

/// Moving the playhead on the timeline. Frames are frames of the edited clip.
enum TimelineScrub: Equatable {
    case began
    case moved(toFrame: Int64)
    case ended
}

/// Dragging a section edge in the section lane. `moved` is the pointer's movement along the
/// edited timeline since the drag began, unsnapped; the editor snaps it.
enum TimelineRangeDrag: Equatable {
    case began(UUID, EditModel.Edge)
    case moved(by: RationalTime)
    case ended
}

/// What the timeline shows of the edit (spec §4.4–4.5): the kept sections end to end.
struct TimelineEditState: Equatable {
    var layout: EditedLayout?
    var selectedRangeIDs: Set<UUID> = []
    /// Pending in point: the first frame of the section, in the edited clip.
    var markIn: Int64?
    /// Pending out point: the last frame of the section, in the edited clip.
    var markOut: Int64?

    var duration: Double { layout?.duration.seconds ?? 0 }
    var isEmpty: Bool { layout?.isEmpty ?? true }
}

/// What the timeline draws from one source: its frames, keyframes and tracks. The caches
/// (filmstrip, waveform, keyframes) are in source time and mapped through the edit's layout.
final class TimelineContent {
    let duration: Double
    let grid: FrameGrid
    var rate: FrameRate { grid.rate }
    let lastFrame: Int64
    let editBounds: EditBounds
    /// Keyframe times in seconds (drawing positions only).
    let keyframes: [Double]
    let hasVideo: Bool
    let hasAudio: Bool

    init(media: IngestedMedia, lastFrame: Int64) {
        grid = media.frameGrid
        editBounds = EditBounds(grid: grid, duration: media.duration)
        duration = max(media.duration?.seconds ?? editBounds.end.seconds, 0.001)
        self.lastFrame = lastFrame
        keyframes = media.previewKeyframeTimes.map(\.seconds)
        hasVideo = media.info.video != nil
        hasAudio = media.info.audio != nil
    }
}

/// The ripple timeline (spec §4.4): ruler, keyframe ticks, sections, filmstrip and waveform of
/// the edited clip, with pinch, ⌘+/⌘− zoom and horizontal scrolling. Clicking or dragging moves
/// the playhead; clicking a section selects it; dragging an edge in the section lane trims it.
struct TimelineView: NSViewRepresentable {
    let content: TimelineContent
    let thumbnails: ThumbnailProvider?
    let waveform: WaveformPeaks?
    let waveformLoaded: Bool
    let playheadFrame: Int64
    let isPlaying: Bool
    let zoomRequest: EditorModel.ZoomRequest?
    var editState = TimelineEditState()
    let onCommand: (TransportCommand) -> Bool
    var onSelectRange: (UUID?) -> Void = { _ in }
    var onShowRange: (UUID) -> Void = { _ in }
    var onRangeDrag: (TimelineRangeDrag) -> Void = { _ in }
    let onScrub: (TimelineScrub) -> Void

    func makeNSView(context: Context) -> TimelineScrollView {
        TimelineScrollView()
    }

    func updateNSView(_ view: TimelineScrollView, context: Context) {
        view.canvas.onScrub = onScrub
        view.canvas.onCommand = onCommand
        view.canvas.onSelectRange = onSelectRange
        view.canvas.onShowRange = onShowRange
        view.canvas.onRangeDrag = onRangeDrag
        view.configure(content: content, thumbnails: thumbnails)
        view.update(editState)
        view.canvas.setWaveform(waveform, loaded: waveformLoaded)
        view.movePlayhead(to: playheadFrame, isPlaying: isPlaying)
        if let zoomRequest { view.apply(zoomRequest) }
    }
}

final class TimelineScrollView: NSScrollView {
    let canvas = TimelineCanvas()
    /// 1 shows the whole edited clip; larger values zoom in.
    private var zoomScale: CGFloat = 1
    private var appliedZoomRequestID: Int?
    private var isLayingOut = false
    private var lastPlayheadFrame: Int64?
    private var pendingRefit = false

    /// The closest zoom: this many points per frame.
    static let maximumPointsPerFrame: CGFloat = 48

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        hasHorizontalScroller = true
        hasVerticalScroller = false
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .none
        scrollerStyle = .overlay
        documentView = canvas
        setAccessibilityLabel("Timeline")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var visibleWidth: CGFloat { max(1, contentView.bounds.width) }
    private var fitPointsPerSecond: CGFloat {
        visibleWidth / CGFloat(max(canvas.editState.isEmpty ? 1 : canvas.editState.duration, 0.001))
    }
    private var maximumScale: CGFloat {
        guard let content = canvas.content else { return 1 }
        let maximum = CGFloat(content.rate.framesPerSecond) * Self.maximumPointsPerFrame
        return max(1, maximum / fitPointsPerSecond)
    }

    func configure(content: TimelineContent, thumbnails: ThumbnailProvider?) {
        if canvas.content !== content {
            zoomScale = 1
            lastPlayheadFrame = nil
            appliedZoomRequestID = nil
            canvas.content = content
            canvas.thumbnails = thumbnails
            thumbnails?.onUpdate = { [weak canvas] in
                guard let canvas else { return }
                canvas.setNeedsDisplay(canvas.visibleRect)
            }
            layoutCanvas(anchor: nil)
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }
    }

    /// New sections: the clip's length may have changed, so the canvas is sized again. Zoomed
    /// in, the scale stays put; at Fit, the clip fits again. While an edge is being trimmed only
    /// the width changes, so the edge stays under the pointer; the scale catches up afterwards.
    func update(_ state: TimelineEditState) {
        let oldDuration = canvas.editState.duration
        canvas.editState = state
        guard state.duration != oldDuration else { return }
        if canvas.isTrimming {
            let width = max(visibleWidth, (CGFloat(state.duration) * canvas.pointsPerSecond).rounded(.up))
            if canvas.frame.width != width { canvas.setFrameSize(NSSize(width: width, height: contentView.bounds.height)) }
            pendingRefit = true
        } else {
            relayoutKeepingScale()
        }
    }

    /// The edge drag ended.
    func finishTrim() {
        guard pendingRefit else { return }
        pendingRefit = false
        relayoutKeepingScale()
    }

    private func relayoutKeepingScale() {
        if zoomScale > 1, canvas.editState.duration > 0 { zoomScale = canvas.pointsPerSecond / fitPointsPerSecond }
        layoutCanvas(anchor: nil)
    }

    override func tile() {
        super.tile()
        if !canvas.isTrimming { layoutCanvas(anchor: nil) }
    }

    /// Sizes the canvas for the zoom. `anchor` keeps a time at the same on-screen position.
    private func layoutCanvas(anchor: (time: Double, viewX: CGFloat)?) {
        guard !isLayingOut, canvas.content != nil else { return }
        isLayingOut = true
        defer { isLayingOut = false }
        zoomScale = min(max(1, zoomScale), maximumScale)
        let pointsPerSecond = fitPointsPerSecond * zoomScale
        let width = max(visibleWidth, (CGFloat(canvas.editState.duration) * pointsPerSecond).rounded(.up))
        let size = NSSize(width: width, height: contentView.bounds.height)
        let changed = canvas.pointsPerSecond != pointsPerSecond || canvas.frame.size != size
        canvas.pointsPerSecond = pointsPerSecond
        if canvas.frame.size != size { canvas.setFrameSize(size) }
        if changed { window?.invalidateCursorRects(for: canvas) }
        if let anchor {
            let maxX = max(0, width - visibleWidth)
            let x = min(max(0, CGFloat(anchor.time) * pointsPerSecond - anchor.viewX), maxX)
            contentView.scroll(to: NSPoint(x: x, y: 0))
            reflectScrolledClipView(contentView)
        }
        if changed { canvas.needsDisplay = true }
    }

    private func zoom(by factor: CGFloat, anchorViewX: CGFloat) {
        guard canvas.content != nil, factor.isFinite, factor > 0 else { return }
        let time = Double((contentView.bounds.minX + anchorViewX) / canvas.pointsPerSecond)
        zoomScale = min(max(1, zoomScale * factor), maximumScale)
        layoutCanvas(anchor: (time, anchorViewX))
    }

    func apply(_ request: EditorModel.ZoomRequest) {
        guard request.id != appliedZoomRequestID else { return }
        appliedZoomRequestID = request.id
        // Zoom around the playhead when it's on screen, otherwise around the middle.
        let playheadX = canvas.playheadX - contentView.bounds.minX
        let anchor = (0...visibleWidth).contains(playheadX) ? playheadX : visibleWidth / 2
        switch request.action {
        case .zoomIn: zoom(by: 2, anchorViewX: anchor)
        case .zoomOut: zoom(by: 0.5, anchorViewX: anchor)
        case .fit: zoom(by: 1 / zoomScale, anchorViewX: 0)
        }
    }

    override func magnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        zoom(by: 1 + event.magnification, anchorViewX: point.x - contentView.frame.minX)
    }

    /// Vertical wheel or trackpad motion scrolls the timeline sideways.
    override func scrollWheel(with event: NSEvent) {
        let (dx, dy) = (event.scrollingDeltaX, event.scrollingDeltaY)
        guard abs(dy) > abs(dx) else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? dy : dy * 12
        let maxX = max(0, canvas.frame.width - visibleWidth)
        let x = min(max(0, contentView.bounds.minX - delta), maxX)
        contentView.scroll(to: NSPoint(x: x, y: 0))
        reflectScrolledClipView(contentView)
    }

    /// Moves the playhead, scrolling to keep it in view when it moves off screen.
    func movePlayhead(to frame: Int64, isPlaying: Bool) {
        guard frame != lastPlayheadFrame else { return }
        lastPlayheadFrame = frame
        canvas.playheadFrame = frame
        guard !canvas.isScrubbing, !canvas.isTrimming else { return }
        let x = canvas.playheadX
        let visible = contentView.bounds
        guard x < visible.minX || x > visible.maxX - 2 else { return }
        let maxX = max(0, canvas.frame.width - visible.width)
        // While playing, page forward with a little lead; otherwise centre the playhead.
        let target = isPlaying ? x - visible.width * 0.1 : x - visible.width / 2
        contentView.scroll(to: NSPoint(x: min(max(0, target), maxX), y: 0))
        reflectScrolledClipView(contentView)
    }
}

/// Draws the timeline rows and handles playhead dragging.
final class TimelineCanvas: NSView {
    var content: TimelineContent? {
        didSet { needsDisplay = true }
    }
    var thumbnails: ThumbnailProvider?
    var pointsPerSecond: CGFloat = 100
    var onScrub: (TimelineScrub) -> Void = { _ in }
    var onCommand: (TransportCommand) -> Bool = { _ in false }
    var onSelectRange: (UUID?) -> Void = { _ in }
    var onShowRange: (UUID) -> Void = { _ in }
    var onRangeDrag: (TimelineRangeDrag) -> Void = { _ in }
    var editState = TimelineEditState() {
        didSet {
            guard editState != oldValue else { return }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
            if editState.layout != oldValue.layout, let accessibilitySections {
                self.accessibilitySections = makeAccessibilitySections(reusing: accessibilitySections)
                NSAccessibility.post(element: self, notification: .layoutChanged)
            }
            if editState.selectedRangeIDs != oldValue.selectedRangeIDs, accessibilitySections != nil {
                NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
            }
        }
    }
    private(set) var isScrubbing = false
    var isTrimming: Bool { edgeGrab?.started == true }
    private struct EdgeGrab {
        let id: UUID
        let edge: EditModel.Edge
        let windowX: CGFloat
        let pointsPerSecond: CGFloat
        var scrolledX: CGFloat = 0
        var started = false

        func delta(to x: CGFloat) -> RationalTime {
            RationalTime(seconds: Double((x - windowX + scrolledX) / pointsPerSecond), timescale: 1_000_000_000)
        }
    }
    private var edgeGrab: EdgeGrab?
    private var waveform: WaveformPeaks?
    private var waveformLoaded = false
    private var accessibilitySections: [TimelineSectionAccessibilityElement]?

    /// The playhead, as a frame of the edited clip.
    var playheadFrame: Int64 = 0 {
        didSet {
            guard playheadFrame != oldValue else { return }
            setNeedsDisplay(playheadRect(for: oldValue))
            setNeedsDisplay(playheadRect(for: playheadFrame))
        }
    }

    enum Layout {
        static let ruler: CGFloat = 20
        static let keyframes: CGFloat = 8
        static let rangeLane: CGFloat = 16
        static let filmstrip: CGFloat = 54
        static let gap: CGFloat = 2
        static var rangeTop: CGFloat { ruler + keyframes }
        static var filmstripTop: CGFloat { rangeTop + rangeLane }
        static var waveformTop: CGFloat { filmstripTop + filmstrip + gap }
        /// Pointer distance from a section edge that grabs it.
        static let edgeGrab: CGFloat = 5
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    func setWaveform(_ peaks: WaveformPeaks?, loaded: Bool) {
        guard peaks != waveform || loaded != waveformLoaded else { return }
        waveform = peaks
        waveformLoaded = loaded
        needsDisplay = true
    }

    private var frameDuration: Double { content.map { 1 / $0.rate.framesPerSecond } ?? 1 / 30 }

    var playheadX: CGFloat { x(ofFrame: playheadFrame) }

    /// Where an edited frame starts.
    private func x(ofFrame frame: Int64) -> CGFloat {
        x(of: editState.layout?.editedTime(ofFrame: frame) ?? .zero)
    }

    private func playheadRect(for frame: Int64) -> NSRect {
        let width = max(1, x(ofFrame: frame + 1) - x(ofFrame: frame))
        return NSRect(x: x(ofFrame: frame) - 8, y: 0, width: width + 16, height: bounds.height)
    }

    func x(of time: RationalTime) -> CGFloat { CGFloat(time.seconds) * pointsPerSecond }

    private func x(seconds: Double) -> CGFloat { CGFloat(seconds) * pointsPerSecond }

    private func seconds(atX x: CGFloat) -> Double { Double(x / pointsPerSecond) }

    private func frame(atX x: CGFloat, in layout: EditedLayout) -> Int64 {
        layout.editedFrame(atPosition: Double(x), unitsPerSecond: Double(pointsPerSecond))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard let content else { return }
        guard let layout = editState.layout, !layout.isEmpty else {
            drawEmptyState(in: dirtyRect)
            return
        }
        let endX = x(of: layout.duration)

        drawRuler(in: dirtyRect, endX: endX)
        drawKeyframes(in: dirtyRect, layout: layout)
        if content.hasVideo { drawFilmstrip(in: dirtyRect, content: content, layout: layout, endX: endX) }
        drawWaveform(in: dirtyRect, content: content, layout: layout, endX: endX)
        drawSections(in: dirtyRect, layout: layout, endX: endX)
        drawMarks()
        drawPlayhead()
    }

    private func drawEmptyState(in dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSRect(x: dirtyRect.minX, y: 0, width: dirtyRect.width, height: Layout.filmstripTop).fill()
        let text = "All sections deleted." as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = text.size(withAttributes: attributes)
        let visible = visibleRect
        text.draw(
            at: NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2), withAttributes: attributes
        )
    }

    private func drawRuler(in dirtyRect: NSRect, endX: CGFloat) {
        NSColor.windowBackgroundColor.setFill()
        NSRect(x: dirtyRect.minX, y: 0, width: dirtyRect.width, height: Layout.filmstripTop).fill()
        let step = Self.rulerStep(pointsPerSecond: pointsPerSecond, frameDuration: frameDuration)
        let minorCount = step.minorDivisions
        let minorWidth = CGFloat(step.seconds / Double(minorCount)) * pointsPerSecond
        let firstMajor = Int64((Double(dirtyRect.minX - 80) / Double(pointsPerSecond) / step.seconds).rounded(.down))
        let lastMajor = Int64((Double(min(dirtyRect.maxX, endX)) / Double(pointsPerSecond) / step.seconds).rounded(.up))
        let ticks = NSBezierPath()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        for major in max(0, firstMajor)...max(0, lastMajor) {
            let seconds = Double(major) * step.seconds
            let x = CGFloat(seconds) * pointsPerSecond
            guard x <= endX else { break }
            ticks.move(to: NSPoint(x: x + 0.5, y: 8))
            ticks.line(to: NSPoint(x: x + 0.5, y: Layout.ruler))
            let label = MediaFormatting.rulerLabel(seconds: seconds, showsFraction: step.seconds < 1)
            (label as NSString).draw(at: NSPoint(x: x + 3, y: 2), withAttributes: attributes)
            if minorWidth >= 6 {
                for minor in 1..<minorCount {
                    let minorX = x + CGFloat(minor) * minorWidth
                    guard minorX <= endX else { break }
                    ticks.move(to: NSPoint(x: minorX + 0.5, y: Layout.ruler - 4))
                    ticks.line(to: NSPoint(x: minorX + 0.5, y: Layout.ruler))
                }
            }
        }
        NSColor.tertiaryLabelColor.setStroke()
        ticks.lineWidth = 1
        ticks.stroke()
        NSColor.separatorColor.setFill()
        NSRect(x: dirtyRect.minX, y: Layout.filmstripTop - 1, width: dirtyRect.width, height: 1).fill()
    }

    struct RulerStep: Equatable {
        var seconds: Double
        var minorDivisions: Int
    }

    /// The smallest "nice" interval that leaves room for a label (at least 80 points).
    static func rulerStep(pointsPerSecond: CGFloat, frameDuration: Double) -> RulerStep {
        let frameSteps = [1.0, 2, 5, 10].map { RulerStep(seconds: $0 * frameDuration, minorDivisions: $0 == 1 ? 1 : Int($0)) }
        let secondSteps: [RulerStep] = [
            (0.5, 5), (1, 5), (2, 4), (5, 5), (10, 5), (15, 3), (30, 6), (60, 6), (120, 4), (300, 5),
            (600, 5), (900, 3), (1800, 6), (3600, 6), (7200, 4),
        ].map { RulerStep(seconds: $0.0, minorDivisions: $0.1) }
        let candidates = frameSteps.filter { $0.seconds < 0.5 } + secondSteps
        return candidates.first { CGFloat($0.seconds) * pointsPerSecond >= 80 } ?? secondSteps[secondSteps.count - 1]
    }

    /// Keyframe ticks in the dirty rect, mapped into the edited clip section by section.
    func keyframePositions(in dirtyRect: NSRect) -> [CGFloat] {
        guard let keyframes = content?.keyframes, !keyframes.isEmpty, let layout = editState.layout else { return [] }
        let times = layout.editedSeconds(
            ofSortedSourceSeconds: keyframes, fromSeconds: seconds(atX: dirtyRect.minX - 2), toSeconds: seconds(atX: dirtyRect.maxX + 2)
        )
        var positions: [CGFloat] = []
        for time in times {
            let x = (CGFloat(time) * pointsPerSecond).rounded() + 0.5
            // Dense keyframes collapse into one mark per two points.
            if positions.last.map({ x - $0 >= 2 }) ?? true { positions.append(x) }
        }
        return positions
    }

    private func drawKeyframes(in dirtyRect: NSRect, layout: EditedLayout) {
        let path = NSBezierPath()
        for x in keyframePositions(in: dirtyRect) {
            path.move(to: NSPoint(x: x, y: Layout.ruler + 1))
            path.line(to: NSPoint(x: x, y: Layout.rangeTop - 1))
        }
        NSColor.systemOrange.setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }

    /// Thumbnails tile each section from its own start, so a tile never mixes two sections.
    private func drawFilmstrip(in dirtyRect: NSRect, content: TimelineContent, layout: EditedLayout, endX: CGFloat) {
        let rowRect = NSRect(x: dirtyRect.minX, y: Layout.filmstripTop, width: dirtyRect.width, height: Layout.filmstrip)
        NSColor.quaternaryLabelColor.setFill()
        rowRect.intersection(NSRect(x: 0, y: 0, width: endX, height: bounds.height)).fill()
        guard let thumbnails else { return }
        thumbnails.beginPass()
        let tileWidth = max(24, Layout.filmstrip * thumbnails.aspectRatio)
        let step = Filmstrip.frameStep(tileSeconds: Double(tileWidth / pointsPerSecond), rate: content.rate)
        // Request every visible tile (newest last, so it loads first), but draw only the dirty ones.
        let visible = visibleRect.intersection(bounds)
        for piece in layout.pieces(fromSeconds: seconds(atX: visible.minX), toSeconds: seconds(atX: min(visible.maxX, endX))) {
            let section = layout.sections[piece.index]
            let (startX, stopX) = (x(seconds: piece.editedStart), x(seconds: piece.editedEnd))
            let first = Int((max(0, visible.minX - startX) / tileWidth).rounded(.down))
            let end = Int(((min(visible.maxX, stopX) - startX) / tileWidth).rounded(.up))
            guard first < end else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: startX, y: Layout.filmstripTop, width: stopX - startX, height: Layout.filmstrip).clip()
            for tile in first..<end {
                let tileX = startX + CGFloat(tile) * tileWidth
                guard tileX < stopX else { break }
                let rect = NSRect(x: tileX, y: Layout.filmstripTop, width: min(tileWidth, stopX - tileX), height: Layout.filmstrip)
                let snapped = Filmstrip.frame(
                    forTileAt: piece.sourceSeconds(atEditedSeconds: seconds(atX: tileX)), step: step, grid: content.grid,
                    lastFrame: content.lastFrame
                )
                let frame = min(max(snapped, section.firstSourceFrame), section.firstSourceFrame + max(0, section.frameCount - 1))
                let image = thumbnails.image(forFrame: frame)
                    ?? thumbnails.placeholder(forFrame: frame, startingAt: section.firstSourceFrame)
                guard rect.intersects(dirtyRect), let image else { continue }
                let scale = min(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
                let size = NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                let fitted = NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                    width: size.width, height: size.height)
                NSImage(cgImage: image, size: size).draw(
                    in: fitted, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil
                )
                NSColor.black.withAlphaComponent(0.25).setFill()
                NSRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawWaveform(in dirtyRect: NSRect, content: TimelineContent, layout: EditedLayout, endX: CGFloat) {
        let top = content.hasVideo ? Layout.waveformTop : Layout.filmstripTop
        let height = max(10, bounds.height - top - 2)
        let rowRect = NSRect(x: 0, y: top, width: endX, height: height)
        NSColor.controlBackgroundColor.setFill()
        rowRect.intersection(dirtyRect).fill()
        let mid = top + height / 2
        guard content.hasAudio else {
            drawCaption("No audio", in: rowRect)
            return
        }
        guard let waveform else {
            drawCaption(waveformLoaded ? "Waveform unavailable" : "Loading waveform…", in: rowRect)
            return
        }
        let path = NSBezierPath()
        let first = max(0, Int(dirtyRect.minX.rounded(.down)))
        let last = Int(min(dirtyRect.maxX, endX).rounded(.up))
        let halfHeight = height / 2 - 2
        let pieces = layout.pieces(fromSeconds: seconds(atX: CGFloat(first)), toSeconds: seconds(atX: CGFloat(last)))
        var index = 0
        if first < last, !pieces.isEmpty {
            for x in first..<last {
                let start = seconds(atX: CGFloat(x))
                while index < pieces.count - 1, pieces[index].editedEnd <= start { index += 1 }
                let piece = pieces[index]
                let end = min(seconds(atX: CGFloat(x + 1)), piece.editedEnd)
                guard end > start else { continue }
                let peak = CGFloat(waveform.maxPeak(
                    from: piece.sourceSeconds(atEditedSeconds: max(start, piece.editedStart)),
                    to: piece.sourceSeconds(atEditedSeconds: end)
                ))
                let h = max(0.5, peak * halfHeight)
                path.appendRect(NSRect(x: CGFloat(x), y: mid - h, width: 1, height: h * 2))
            }
        }
        NSColor.controlAccentColor.withAlphaComponent(0.8).setFill()
        path.fill()
    }

    private func drawCaption(_ text: String, in rect: NSRect, size: CGFloat = 11) {
        let visible = rect.intersection(visibleRect)
        guard !visible.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: NSPoint(x: visible.minX + 8, y: visible.midY - size.height / 2), withAttributes: attributes
        )
    }

    /// The sections as numbered bars end to end, the selected ones highlighted through every
    /// row, and a divider at each cut.
    private func drawSections(in dirtyRect: NSRect, layout: EditedLayout, endX: CGFloat) {
        let laneRect = NSRect(x: 0, y: Layout.rangeTop, width: endX, height: Layout.rangeLane)
        NSColor.controlBackgroundColor.setFill()
        laneRect.intersection(dirtyRect).fill()
        let below = NSRect(x: 0, y: Layout.filmstripTop, width: endX, height: bounds.height - Layout.filmstripTop)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.white,
        ]
        for piece in layout.pieces {
            let (startX, stopX) = (x(seconds: piece.editedStart), x(seconds: piece.editedEnd))
            guard NSRect(x: startX - 4, y: 0, width: stopX - startX + 8, height: bounds.height).intersects(dirtyRect)
            else { continue }
            let bar = NSRect(x: startX + 1, y: Layout.rangeTop + 2, width: max(1, stopX - startX - 2), height: Layout.rangeLane - 4)
            let selected = editState.selectedRangeIDs.contains(piece.rangeID)
            if selected {
                NSColor.controlAccentColor.withAlphaComponent(0.22).setFill()
                NSRect(x: startX, y: below.minY, width: stopX - startX, height: below.height).intersection(dirtyRect)
                    .fill(using: .sourceOver)
            }
            NSColor.controlAccentColor.withAlphaComponent(selected ? 0.95 : 0.5).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
            if selected {
                NSColor.labelColor.setStroke()
                let outline = NSBezierPath(roundedRect: bar.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
                outline.lineWidth = 1
                outline.stroke()
                NSColor.controlAccentColor.setStroke()
                let frame = NSBezierPath(rect: NSRect(x: startX + 1, y: below.minY + 1, width: max(1, stopX - startX - 2), height: below.height - 2))
                frame.lineWidth = 2
                frame.stroke()
            }
            // Edge handles.
            NSColor.white.withAlphaComponent(0.9).setFill()
            if bar.width >= 8 {
                NSRect(x: bar.minX + 1, y: bar.minY + 3, width: 2, height: bar.height - 6).fill()
                NSRect(x: bar.maxX - 3, y: bar.minY + 3, width: 2, height: bar.height - 6).fill()
            }
            let label = "\(piece.index + 1)" as NSString
            let size = label.size(withAttributes: attributes)
            if bar.width > size.width + 10 {
                label.draw(at: NSPoint(x: bar.minX + 5, y: bar.midY - size.height / 2), withAttributes: attributes)
            }
            // A divider at each cut, carried down through the rows.
            if piece.index > 0 {
                NSColor.textBackgroundColor.setFill()
                NSRect(x: startX - 1, y: Layout.rangeTop, width: 2, height: bounds.height - Layout.rangeTop).fill()
                NSColor.labelColor.withAlphaComponent(0.7).setFill()
                NSRect(x: startX - 0.5, y: Layout.rangeTop, width: 1, height: bounds.height - Layout.rangeTop).fill()
            }
        }
    }

    /// A pending in or out point: a yellow line with a bracket in the section lane.
    private func drawMarks() {
        let marks: [(frame: Int64, isIn: Bool)] = [
            editState.markIn.map { ($0, true) }, editState.markOut.map { ($0 + 1, false) },
        ].compactMap { $0 }
        for mark in marks {
            let markX = x(ofFrame: mark.frame)
            NSColor.systemYellow.setFill()
            NSRect(x: markX - 0.5, y: Layout.rangeTop, width: 1.5, height: bounds.height - Layout.rangeTop).fill()
            let bracket = NSBezierPath()
            let direction: CGFloat = mark.isIn ? 1 : -1
            bracket.move(to: NSPoint(x: markX + 6 * direction, y: Layout.rangeTop + 1))
            bracket.line(to: NSPoint(x: markX, y: Layout.rangeTop + 1))
            bracket.line(to: NSPoint(x: markX, y: Layout.filmstripTop - 1))
            bracket.line(to: NSPoint(x: markX + 6 * direction, y: Layout.filmstripTop - 1))
            NSColor.systemYellow.setStroke()
            bracket.lineWidth = 2
            bracket.stroke()
        }
    }

    private func drawPlayhead() {
        let x = playheadX
        let frameWidth = self.x(ofFrame: playheadFrame + 1) - x
        if frameWidth >= 4 {
            NSColor.systemRed.withAlphaComponent(0.15).setFill()
            NSRect(x: x, y: Layout.ruler, width: frameWidth, height: bounds.height - Layout.ruler).fill()
        }
        NSColor.systemRed.setFill()
        NSRect(x: x - 0.75, y: 0, width: 1.5, height: bounds.height).fill()
        let handle = NSBezierPath()
        handle.move(to: NSPoint(x: x - 6, y: 0))
        handle.line(to: NSPoint(x: x + 6, y: 0))
        handle.line(to: NSPoint(x: x, y: 8))
        handle.close()
        handle.fill()
    }

    // MARK: Scrubbing

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Editor keys work while the timeline has focus (after a click).
    override func keyDown(with event: NSEvent) {
        guard let command = TransportCommand.command(for: event), onCommand(command) else {
            super.keyDown(with: event)
            return
        }
    }

    /// What a click in the section lane at `point` grabs: an edge (nearest within reach) or a section.
    func rangeHit(at point: NSPoint) -> EditedLayout.Hit? {
        guard point.y >= Layout.rangeTop, point.y < Layout.filmstripTop, let layout = editState.layout else { return nil }
        return layout.hit(atSeconds: seconds(atX: point.x), tolerance: Double(Layout.edgeGrab / pointsPerSecond))
    }

    override func resetCursorRects() {
        guard let layout = editState.layout else { return }
        for piece in layout.pieces {
            for edgeX in [x(seconds: piece.editedStart), x(seconds: piece.editedEnd)] {
                let rect = NSRect(
                    x: edgeX - Layout.edgeGrab, y: Layout.rangeTop, width: Layout.edgeGrab * 2, height: Layout.rangeLane
                )
                addCursorRect(rect.intersection(visibleRect), cursor: .resizeLeftRight)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let layout = editState.layout, !layout.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        if case let .edge(id, edge) = rangeHit(at: point) {
            edgeGrab = EdgeGrab(id: id, edge: edge, windowX: event.locationInWindow.x, pointsPerSecond: pointsPerSecond)
            onSelectRange(id)
            return
        }
        // Below the ruler, a click selects the section under it (or nothing past the end).
        let frame = frame(atX: point.x, in: layout)
        if point.y >= Layout.rangeTop {
            let index = point.x >= 0 && point.x < x(of: layout.duration) ? layout.sectionIndex(containingEditedFrame: frame) : nil
            onSelectRange(index.map { layout.sections[$0].rangeID })
        }
        isScrubbing = true
        onScrub(.began)
        onScrub(.moved(toFrame: frame))
    }

    override func mouseDragged(with event: NSEvent) {
        if var grab = edgeGrab {
            let clipView = enclosingScrollView?.contentView
            let before = clipView?.bounds.minX ?? 0
            autoscroll(with: event)
            // Only include scroll caused by this drag, independent of viewport relayout.
            grab.scrolledX += (clipView?.bounds.minX ?? 0) - before
            let delta = grab.delta(to: event.locationInWindow.x)
            let began = !grab.started
            guard !began || delta != .zero else { return }
            grab.started = true
            edgeGrab = grab
            if began { onRangeDrag(.began(grab.id, grab.edge)) }
            onRangeDrag(.moved(by: delta))
            return
        }
        guard isScrubbing else { return }
        autoscroll(with: event)
        scrub(to: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let grab = edgeGrab {
            if grab.started {
                onRangeDrag(.moved(by: grab.delta(to: event.locationInWindow.x)))
            }
            edgeGrab = nil
            if grab.started {
                onRangeDrag(.ended)
                (enclosingScrollView as? TimelineScrollView)?.finishTrim()
            }
            return
        }
        guard isScrubbing else { return }
        scrub(to: event)
        isScrubbing = false
        onScrub(.ended)
    }

    private func scrub(to event: NSEvent) {
        guard let layout = editState.layout, !layout.isEmpty else { return }
        let x = convert(event.locationInWindow, from: nil).x
        onScrub(.moved(toFrame: frame(atX: x, in: layout)))
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Timeline" }
    override func accessibilityChildren() -> [Any]? {
        if accessibilitySections == nil { accessibilitySections = makeAccessibilitySections(reusing: []) }
        return accessibilitySections
    }

    override func accessibilitySelectedChildren() -> [Any]? {
        accessibilityChildren()?.compactMap { child in
            guard let section = child as? TimelineSectionAccessibilityElement, section.isAccessibilitySelected() else { return nil }
            return section
        }
    }

    private func makeAccessibilitySections(
        reusing previous: [TimelineSectionAccessibilityElement]
    ) -> [TimelineSectionAccessibilityElement] {
        guard let layout = editState.layout else { return [] }
        let existing = Dictionary(uniqueKeysWithValues: previous.map { ($0.section.rangeID, $0) })
        return layout.sections.enumerated().map { index, section in
            let element = existing[section.rangeID] ?? TimelineSectionAccessibilityElement(canvas: self, section: section)
            element.section = section
            element.setAccessibilityLabel("Section \(index + 1)")
            let rate = layout.bounds.grid.rate
            let first = section.firstSourceFrame
            let last = first + max(0, section.frameCount - 1)
            let start = MediaFormatting.timecode(frame: first, rate: rate)
            let end = MediaFormatting.timecode(frame: last, rate: rate)
            element.setAccessibilityHelp("Source \(start) to \(end). Selects the section and moves the playhead to its start.")
            return element
        }
    }

    override func accessibilityValue() -> Any? {
        guard let layout = editState.layout, !layout.isEmpty else { return "All sections deleted" }
        let count = layout.sections.count
        return "\(count) \(count == 1 ? "section" : "sections")"
    }
}

/// A button for a section drawn by the timeline canvas, so VoiceOver can find and select each
/// section (the edit bar then shows its gain and fades).
final class TimelineSectionAccessibilityElement: NSAccessibilityElement {
    // Only touched on the main thread: by the canvas, and by AppKit's accessibility calls.
    nonisolated(unsafe) private weak var canvas: TimelineCanvas?
    nonisolated(unsafe) var section: EditedLayout.Section

    init(canvas: TimelineCanvas, section: EditedLayout.Section) {
        self.canvas = canvas
        self.section = section
        super.init()
        setAccessibilityParent(canvas)
        setAccessibilityRole(.button)
    }

    override func accessibilityFrame() -> NSRect {
        guard let canvas else { return .zero }
        let section = section
        return MainActor.assumeIsolated {
            guard let window = canvas.window else { return .zero }
            let start = canvas.x(of: section.compositionStart)
            let end = canvas.x(of: section.compositionEnd)
            let rect = NSRect(
                x: start, y: TimelineCanvas.Layout.rangeTop,
                width: end - start, height: TimelineCanvas.Layout.rangeLane
            )
            return window.convertToScreen(canvas.convert(rect, to: nil))
        }
    }

    override func isAccessibilitySelected() -> Bool {
        guard let canvas else { return false }
        let id = section.rangeID
        return MainActor.assumeIsolated { canvas.editState.selectedRangeIDs.contains(id) }
    }

    /// Selects the section and moves the playhead to its first frame, like clicking it.
    override func accessibilityPerformPress() -> Bool {
        guard let canvas else { return false }
        let id = section.rangeID
        return MainActor.assumeIsolated {
            guard canvas.editState.layout?.sections.contains(where: { $0.rangeID == id }) == true else { return false }
            canvas.onShowRange(id)
            return true
        }
    }
}
