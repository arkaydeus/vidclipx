@preconcurrency import AVFoundation
import Observation
import VidClipXCore

/// The AVPlayer behind the editor (spec §4.4): frame-accurate seeks on the source frame grid,
/// coalesced seeks while scrubbing, and the transport (play/pause, J/K/L, frame and second steps).
@MainActor
@Observable
final class PlayerController {
    let player = AVPlayer()

    private(set) var grid = FrameGrid(rate: FrameRate(numerator: 30, denominator: 1)!)
    private(set) var duration: RationalTime = .zero
    private(set) var lastFrame: Int64 = 0
    /// The frame on screen (or being sought to). Paused positions are always exact grid frames.
    private(set) var currentFrame: Int64 = 0
    /// The playback rate VidClipX asked for: 0 when paused, negative when shuttling backwards.
    private(set) var rate: Float = 0
    private(set) var isLoaded = false

    @ObservationIgnored private var shuttle = Shuttle()
    /// The latest frame asked for while a seek was in flight. Only the newest one is kept.
    @ObservationIgnored private var pendingFrame: Int64?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var resumeRateAfterScrub: Float?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    init() {
        player.actionAtItemEnd = .pause
        // Preview is for judging edits; never let the system pause or dim for other apps.
        player.preventsDisplaySleepDuringVideoPlayback = true
    }

    var currentTime: RationalTime { grid.time(ofFrame: currentFrame) }
    var isPlaying: Bool { rate != 0 }

    // MARK: Loading

    func load(_ media: IngestedMedia) {
        unload()
        grid = media.frameGrid
        duration = media.duration ?? .zero
        lastFrame = grid.lastFrame(duration: media.duration)
        currentFrame = 0
        player.replaceCurrentItem(with: AVPlayerItem(asset: AVURLAsset(url: media.previewURL)))
        isLoaded = true
        installObservers()
        seek(toFrame: 0)
    }

    func unload() {
        removeObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        shuttle.stop()
        rate = 0
        pendingFrame = nil
        isSeeking = false
        resumeRateAfterScrub = nil
        currentFrame = 0
        isLoaded = false
    }

    // MARK: Transport

    func togglePlayPause() {
        shuttle.sync(to: rate)
        shuttle.toggle()
        apply(shuttle.rate)
    }

    /// L: forward, faster with each press.
    func shuttleForward() {
        shuttle.sync(to: rate)
        shuttle.forward()
        apply(shuttle.rate)
    }

    /// J: reverse, faster with each press.
    func shuttleReverse() {
        shuttle.sync(to: rate)
        shuttle.reverse()
        apply(shuttle.rate)
    }

    /// K: stop.
    func stop() {
        shuttle.stop()
        apply(0)
    }

    func step(frames: Int64) {
        pauseOnCurrentFrame()
        seek(toFrame: currentFrame + frames)
    }

    func step(seconds: Int64) {
        pauseOnCurrentFrame()
        seek(toFrame: grid.frame(currentFrame, offsetBySeconds: seconds))
    }

    func goToStart() {
        pauseOnCurrentFrame()
        seek(toFrame: 0)
    }

    func goToEnd() {
        pauseOnCurrentFrame()
        seek(toFrame: lastFrame)
    }

    // MARK: Scrubbing

    func beginScrubbing() {
        guard isLoaded else { return }
        if resumeRateAfterScrub == nil { resumeRateAfterScrub = rate }
        pauseOnCurrentFrame()
    }

    /// Seeks are coalesced: while one is in flight only the newest target is kept, so the
    /// player always works towards where the pointer is now.
    func scrub(toFrame frame: Int64) {
        guard isLoaded else { return }
        if rate != 0 { pauseOnCurrentFrame() }
        seek(toFrame: frame)
    }

    func endScrubbing() {
        guard let resume = resumeRateAfterScrub else { return }
        resumeRateAfterScrub = nil
        if resume != 0 {
            shuttle.sync(to: resume)
            apply(resume)
        }
    }

    /// A frame-accurate seek (zero tolerance) to the middle of `frame`.
    func seek(toFrame frame: Int64) {
        guard isLoaded else { return }
        let target = min(max(0, frame), lastFrame)
        currentFrame = target
        pendingFrame = target
        if !isSeeking { performPendingSeek() }
    }

    private func performPendingSeek() {
        guard let frame = pendingFrame else {
            isSeeking = false
            return
        }
        pendingFrame = nil
        isSeeking = true
        let time = grid.seekTime(forFrame: frame).cmTime
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.performPendingSeek() }
        }
    }

    // MARK: Rate

    private func apply(_ newRate: Float) {
        guard isLoaded, let item = player.currentItem else { return }
        var target = newRate
        if target < 0, !item.canPlayReverse {
            target = 0
        } else if target < -1, !item.canPlayFastReverse {
            target = -1
        } else if target > 2, !item.canPlayFastForward {
            target = 2
        }
        shuttle.sync(to: target)
        if target == 0 {
            pauseOnCurrentFrame()
            return
        }
        // Playing forward from the last frame (or backwards from the first) starts over.
        if target > 0, currentFrame >= lastFrame {
            seek(toFrame: 0)
        } else if target < 0, currentFrame <= 0 {
            seek(toFrame: lastFrame)
        }
        rate = target
        player.rate = target
    }

    /// Pauses and settles on the frame on screen, so stepping starts from an exact grid frame.
    private func pauseOnCurrentFrame() {
        let wasPlaying = rate != 0 || player.rate != 0
        player.pause()
        rate = 0
        shuttle.stop()
        guard wasPlaying, isLoaded else { return }
        seek(toFrame: grid.frame(at: player.currentTime()))
    }

    // MARK: Observers

    private func installObservers() {
        let interval = CMTime(value: 1, timescale: 60)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.playerTimeChanged(time) }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.playerRateChanged() }
        })
        observers.append(center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.playerReachedEnd() }
        })
    }

    private func removeObservers() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func playerTimeChanged(_ time: CMTime) {
        // Paused positions come from seeks; only follow the clock while playing.
        guard rate != 0, !isSeeking, pendingFrame == nil else { return }
        currentFrame = min(max(0, grid.frame(at: time)), lastFrame)
    }

    private func playerRateChanged() {
        // Playback stopped by itself (reached either end, or the item stalled).
        guard player.rate == 0, rate != 0 else { return }
        rate = 0
        shuttle.stop()
        seek(toFrame: grid.frame(at: player.currentTime()))
    }

    private func playerReachedEnd() {
        rate = 0
        shuttle.stop()
        seek(toFrame: lastFrame)
    }
}
