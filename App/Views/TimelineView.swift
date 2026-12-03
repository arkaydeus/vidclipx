import AppKit
import CoreMedia
import SwiftUI
import VidClipXCore

enum TimelineScrub: Equatable {
    case began
    case moved(toFrame: Int64)
    case ended
}

/// Dragging a keep-range edge in the range lane. Times are unsnapped; the editor snaps them.
enum TimelineRangeDrag: Equatable {
    case began(UUID, EditModel.Edge)
    case moved(to: RationalTime)
    case ended
}

/// What the timeline shows of the edit (spec §4.4–4.5).
struct TimelineEditState: Equatable {
    var ranges: [EditorModel.Span] = []
    var selectedRangeID: UUID?
    /// Pending in point: the first frame to keep.
    var markIn: Int64?
    /// Pending out point: the last frame to keep.
    var markOut: Int64?
}

/// What the timeline draws for one source.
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

/// The timeline (spec §4.4): ruler, keyframe ticks, keep-ranges, filmstrip and waveform, with
/// pinch, ⌘+/⌘− zoom and horizontal scrolling. Clicking or dragging moves the playhead; in the
/// range lane, clicking selects a range and dragging an edge trims it.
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
    var onRangeDrag: (TimelineRangeDrag) -> Void = { _ in }
    let onScrub: (TimelineScrub) -> Void

    func makeNSView(context: Context) -> TimelineScrollView {
        TimelineScrollView()
    }

    func updateNSView(_ view: TimelineScrollView, context: Context) {
        view.canvas.onScrub = onScrub
        view.canvas.onCommand = onCommand
        view.canvas.onSelectRange = onSelectRange
        view.canvas.onRangeDrag = onRangeDrag
        view.canvas.editState = editState
        view.configure(content: content, thumbnails: thumbnails)
        view.canvas.setWaveform(waveform, loaded: waveformLoaded)
        view.movePlayhead(to: playheadFrame, isPlaying: isPlaying)
        if let zoomRequest { view.apply(zoomRequest) }
    }
}

final class TimelineScrollView: NSScrollView {
    let canvas = TimelineCanvas()
    /// 1 shows the whole source; larger values zoom in.
    private var zoomScale: CGFloat = 1
    private var appliedZoomRequestID: Int?
    private var isLayingOut = false
    private var lastPlayheadFrame: Int64?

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
    private var fitPointsPerSecond: CGFloat { visibleWidth / CGFloat(max(canvas.content?.duration ?? 1, 0.001)) }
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

    override func tile() {
        super.tile()
        layoutCanvas(anchor: nil)
    }

    /// Sizes the canvas for the zoom. `anchor` keeps a time at the same on-screen position.
    private func layoutCanvas(anchor: (time: Double, viewX: CGFloat)?) {
        guard !isLayingOut, let content = canvas.content else { return }
        isLayingOut = true
        defer { isLayingOut = false }
        zoomScale = min(max(1, zoomScale), maximumScale)
        let pointsPerSecond = fitPointsPerSecond * zoomScale
        let width = max(visibleWidth, (CGFloat(content.duration) * pointsPerSecond).rounded(.up))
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
        guard !canvas.isScrubbing else { return }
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
    var onRangeDrag: (TimelineRangeDrag) -> Void = { _ in }
    var editState = TimelineEditState() {
        didSet {
            guard editState != oldValue else { return }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    private(set) var isScrubbing = false
    private var edgeGrab: (id: UUID, edge: EditModel.Edge, offset: CGFloat, originalX: CGFloat, started: Bool)?
    private var waveform: WaveformPeaks?
    private var waveformLoaded = false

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
        /// Pointer distance from a range edge that grabs it.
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

    private func x(ofFrame frame: Int64) -> CGFloat {
        CGFloat(content?.grid.time(ofFrame: frame).seconds ?? 0) * pointsPerSecond
    }

    private func playheadRect(for frame: Int64) -> NSRect {
        let width = max(1, x(ofFrame: frame + 1) - x(ofFrame: frame))
        return NSRect(x: x(ofFrame: frame) - 8, y: 0, width: width + 16, height: bounds.height)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard let content else { return }
        let endX = CGFloat(content.duration) * pointsPerSecond

        drawRuler(in: dirtyRect, content: content, endX: endX)
        drawKeyframes(in: dirtyRect)
        if content.hasVideo { drawFilmstrip(in: dirtyRect, content: content, endX: endX) }
        drawWaveform(in: dirtyRect, content: content, endX: endX)
        drawRanges(in: dirtyRect, endX: endX)
        drawMarks()
        drawPlayhead()
    }

    private func drawRuler(in dirtyRect: NSRect, content: TimelineContent, endX: CGFloat) {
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

    func keyframePositions(in dirtyRect: NSRect) -> [CGFloat] {
        guard let keyframes = content?.keyframes, !keyframes.isEmpty else { return [] }
        let start = Double(dirtyRect.minX - 2) / Double(pointsPerSecond)
        let end = Double(dirtyRect.maxX + 2) / Double(pointsPerSecond)
        var low = 0, high = keyframes.count
        while low < high {
            let mid = (low + high) / 2
            if keyframes[mid] < start { low = mid + 1 } else { high = mid }
        }
        var positions: [CGFloat] = []
        for index in low..<keyframes.count {
            let time = keyframes[index]
            guard time <= end else { break }
            let x = (CGFloat(time) * pointsPerSecond).rounded() + 0.5
            // Dense keyframes collapse into one mark per two points.
            if positions.last.map({ x - $0 >= 2 }) ?? true { positions.append(x) }
        }
        return positions
    }

    private func drawKeyframes(in dirtyRect: NSRect) {
        let path = NSBezierPath()
        for x in keyframePositions(in: dirtyRect) {
            path.move(to: NSPoint(x: x, y: Layout.ruler + 1))
            path.line(to: NSPoint(x: x, y: Layout.rangeTop - 1))
        }
        NSColor.systemOrange.setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }

    private func drawFilmstrip(in dirtyRect: NSRect, content: TimelineContent, endX: CGFloat) {
        let rowRect = NSRect(x: dirtyRect.minX, y: Layout.filmstripTop, width: dirtyRect.width, height: Layout.filmstrip)
        NSColor.quaternaryLabelColor.setFill()
        rowRect.intersection(NSRect(x: 0, y: 0, width: endX, height: bounds.height)).fill()
        guard let thumbnails else { return }
        thumbnails.beginPass()
        let tileWidth = max(24, Layout.filmstrip * thumbnails.aspectRatio)
        let step = Filmstrip.frameStep(tileSeconds: Double(tileWidth / pointsPerSecond), rate: content.rate)
        // Request every visible tile (newest last, so it loads first), but draw only the dirty ones.
        let visible = visibleRect
        let first = Int((visible.minX / tileWidth).rounded(.down))
        let last = Int((min(visible.maxX, endX) / tileWidth).rounded(.up))
        guard first <= last else { return }
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: Layout.filmstripTop, width: endX, height: Layout.filmstrip).clip()
        for tile in first...last {
            let x = CGFloat(tile) * tileWidth
            guard x < endX else { break }
            let rect = NSRect(x: x, y: Layout.filmstripTop, width: tileWidth, height: Layout.filmstrip)
            let frame = Filmstrip.frame(
                forTileAt: Double(x / pointsPerSecond), step: step, grid: content.grid, lastFrame: content.lastFrame
            )
            let image = thumbnails.image(forFrame: frame) ?? thumbnails.placeholder(forFrame: frame)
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

    private func drawWaveform(in dirtyRect: NSRect, content: TimelineContent, endX: CGFloat) {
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
        if first < last {
            for x in first..<last {
                let start = Double(CGFloat(x) / pointsPerSecond)
                let end = Double(CGFloat(x + 1) / pointsPerSecond)
                let peak = CGFloat(waveform.maxPeak(from: start, to: end))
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

    func x(of time: RationalTime) -> CGFloat { CGFloat(time.seconds) * pointsPerSecond }

    private func time(atX x: CGFloat) -> RationalTime {
        RationalTime(seconds: max(0, Double(x / pointsPerSecond)), timescale: 1_000_000_000)
    }

    /// The kept ranges as bars in their lane, with the parts of the filmstrip and waveform
    /// outside every range dimmed.
    private func drawRanges(in dirtyRect: NSRect, endX: CGFloat) {
        let ranges = editState.ranges
        let laneRect = NSRect(x: 0, y: Layout.rangeTop, width: endX, height: Layout.rangeLane)
        NSColor.controlBackgroundColor.setFill()
        laneRect.intersection(dirtyRect).fill()
        if ranges.isEmpty {
            if laneRect.intersects(dirtyRect) { drawCaption("Press I and O to keep a range", in: laneRect, size: 10) }
            return
        }
        let below = NSRect(x: 0, y: Layout.filmstripTop, width: endX, height: bounds.height - Layout.filmstripTop)
        NSColor.black.withAlphaComponent(0.45).setFill()
        var cursor: CGFloat = 0
        for range in ranges {
            let startX = x(of: range.start)
            if startX > cursor {
                NSRect(x: cursor, y: below.minY, width: startX - cursor, height: below.height).intersection(dirtyRect).fill()
            }
            cursor = max(cursor, x(of: range.end))
        }
        if cursor < endX {
            NSRect(x: cursor, y: below.minY, width: endX - cursor, height: below.height).intersection(dirtyRect).fill()
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold), .foregroundColor: NSColor.white,
        ]
        for (index, range) in ranges.enumerated() {
            let (startX, stopX) = (x(of: range.start), x(of: range.end))
            let bar = NSRect(x: startX, y: Layout.rangeTop + 2, width: max(1, stopX - startX), height: Layout.rangeLane - 4)
            guard NSRect(x: startX - 4, y: 0, width: stopX - startX + 8, height: bounds.height).intersects(dirtyRect)
            else { continue }
            let selected = range.id == editState.selectedRangeID
            NSColor.controlAccentColor.withAlphaComponent(selected ? 0.95 : 0.55).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
            if selected {
                NSColor.labelColor.setStroke()
                let outline = NSBezierPath(roundedRect: bar.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
                outline.lineWidth = 1
                outline.stroke()
            }
            // Edge handles, and the edges carried down through the rows.
            NSColor.white.withAlphaComponent(0.9).setFill()
            if bar.width >= 8 {
                NSRect(x: startX + 1, y: bar.minY + 3, width: 2, height: bar.height - 6).fill()
                NSRect(x: stopX - 3, y: bar.minY + 3, width: 2, height: bar.height - 6).fill()
            }
            NSColor.controlAccentColor.setFill()
            NSRect(x: startX, y: below.minY, width: 1, height: below.height).fill()
            NSRect(x: stopX - 1, y: below.minY, width: 1, height: below.height).fill()
            let label = "\(index + 1)" as NSString
            let size = label.size(withAttributes: attributes)
            if bar.width > size.width + 10 {
                label.draw(at: NSPoint(x: bar.minX + 5, y: bar.midY - size.height / 2), withAttributes: attributes)
            }
        }
    }

    /// A pending in or out point: a yellow line with a bracket in the range lane.
    private func drawMarks() {
        guard let content else { return }
        let marks: [(frame: Int64, isIn: Bool)] = [
            editState.markIn.map { ($0, true) }, editState.markOut.map { ($0 + 1, false) },
        ].compactMap { $0 }
        for mark in marks {
            let markX = x(of: content.editBounds.boundary(ofFrame: mark.frame))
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

    /// What a click in the range lane at `point` grabs: an edge (nearest within reach) or a range.
    enum RangeHit: Equatable {
        case edge(UUID, EditModel.Edge)
        case range(UUID)
    }

    func rangeHit(at point: NSPoint) -> RangeHit? {
        guard point.y >= Layout.rangeTop, point.y < Layout.filmstripTop else { return nil }
        var best: (hit: RangeHit, distance: CGFloat)?
        for range in editState.ranges {
            for (edge, edgeX) in [(EditModel.Edge.start, x(of: range.start)), (.end, x(of: range.end))] {
                let distance = abs(point.x - edgeX)
                // On a shared boundary, the side the pointer is on wins.
                let inside = edge == .start ? point.x >= edgeX : point.x <= edgeX
                let score = distance - (inside ? 0.5 : 0)
                if distance <= Layout.edgeGrab, score < (best?.distance ?? .infinity) {
                    best = (.edge(range.id, edge), score)
                }
            }
        }
        if let best { return best.hit }
        return editState.ranges.first { x(of: $0.start) <= point.x && point.x < x(of: $0.end) }.map { .range($0.id) }
    }

    override func resetCursorRects() {
        for range in editState.ranges {
            for edgeX in [x(of: range.start), x(of: range.end)] {
                let rect = NSRect(
                    x: edgeX - Layout.edgeGrab, y: Layout.rangeTop, width: Layout.edgeGrab * 2, height: Layout.rangeLane
                )
                addCursorRect(rect.intersection(visibleRect), cursor: .resizeLeftRight)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        switch rangeHit(at: point) {
        case let .edge(id, edge):
            guard let range = editState.ranges.first(where: { $0.id == id }) else { return }
            let edgeX = x(of: edge == .start ? range.start : range.end)
            edgeGrab = (id, edge, point.x - edgeX, point.x, false)
            onSelectRange(id)
            return
        case let .range(id):
            onSelectRange(id)
            return
        case nil:
            if point.y >= Layout.rangeTop, point.y < Layout.filmstripTop { onSelectRange(nil) }
        }
        isScrubbing = true
        onScrub(.began)
        scrub(to: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if var grab = edgeGrab {
            autoscroll(with: event)
            let x = convert(event.locationInWindow, from: nil).x
            if !grab.started {
                guard x != grab.originalX else { return }
                grab.started = true
                edgeGrab = grab
                onRangeDrag(.began(grab.id, grab.edge))
            }
            onRangeDrag(.moved(to: time(atX: x - grab.offset)))
            return
        }
        guard isScrubbing else { return }
        autoscroll(with: event)
        scrub(to: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let grab = edgeGrab {
            edgeGrab = nil
            if grab.started {
                let x = convert(event.locationInWindow, from: nil).x
                onRangeDrag(.moved(to: time(atX: x - grab.offset)))
                onRangeDrag(.ended)
            }
            return
        }
        guard isScrubbing else { return }
        scrub(to: event)
        isScrubbing = false
        onScrub(.ended)
    }

    private func scrub(to event: NSEvent) {
        guard let content else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let seconds = max(0, Double(x / pointsPerSecond))
        let frame = content.grid.frame(at: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
        onScrub(.moved(toFrame: min(max(0, frame), content.lastFrame)))
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Timeline" }
}
