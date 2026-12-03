@preconcurrency import AVFoundation
import Observation
import VidClipXCore

/// The AVPlayer behind the editor (spec §4.4): frame-accurate seeks on the preview timeline,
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

    typealias Seek = @MainActor (AVPlayer, CMTime, @escaping @Sendable (Bool) -> Void) -> Void

    @ObservationIgnored var onFailure: ((String) -> Void)?
    @ObservationIgnored private var onReady: (() -> Void)?
    @ObservationIgnored private let seekPlayer: Seek
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var itemStatus: NSKeyValueObservation?
    @ObservationIgnored private var pendingPlaybackRate: Float?
    @ObservationIgnored private var shuttle = Shuttle()
    /// The latest frame asked for while a seek was in flight. Only the newest one is kept.
    @ObservationIgnored private var pendingFrame: Int64?
    @ObservationIgnored private var activeSeek: UUID?
    private var isSeeking: Bool { activeSeek != nil }
    @ObservationIgnored private var resumeRateAfterScrub: Float?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    init(seekPlayer: @escaping Seek = { player, time, completion in
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: completion)
    }) {
        self.seekPlayer = seekPlayer
        player.actionAtItemEnd = .pause
        // Preview is for judging edits; never let the system pause or dim for other apps.
        player.preventsDisplaySleepDuringVideoPlayback = true
    }

    var currentTime: RationalTime { grid.time(ofFrame: currentFrame) }
    var isPlaying: Bool { rate != 0 }

    // MARK: Loading

    func load(_ media: IngestedMedia, onReady: (() -> Void)? = nil) {
        load(
            AVPlayerItem(asset: AVURLAsset(url: media.previewURL)), grid: media.frameGrid,
            duration: media.duration, onReady: onReady
        )
    }

    /// Loads any item whose frames `grid` describes: the preview file (Source) or the
    /// composition of kept ranges (Edited), starting paused on `startFrame`.
    func load(
        _ item: AVPlayerItem, grid: FrameGrid, duration: RationalTime?, startFrame: Int64 = 0,
        onReady: (() -> Void)? = nil
    ) {
        unload()
        self.grid = grid
        self.duration = duration ?? .zero
        lastFrame = grid.lastFrame(duration: duration)
        currentFrame = 0
        player.replaceCurrentItem(with: item)
        isLoaded = true
        self.onReady = onReady
        installObservers(for: item)
        seek(toFrame: startFrame)
    }

    /// Starts playing forward at `rate` (used to keep playing across a preview switch).
    func play(rate: Float = 1) {
        apply(rate)
    }

    func unload() {
        generation += 1
        onReady = nil
        itemStatus = nil
        removeObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        shuttle.stop()
        rate = 0
        pendingFrame = nil
        pendingPlaybackRate = nil
        activeSeek = nil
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
        let maximum = player.currentItem?.canPlayFastForward == true ? Shuttle.maximumRate : 2
        shuttle.forward(upTo: maximum)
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
        apply(resume, restartAtEndpoint: false)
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
            activeSeek = nil
            if let playbackRate = pendingPlaybackRate {
                pendingPlaybackRate = nil
                player.rate = playbackRate
            }
            return
        }
        pendingFrame = nil
        let seek = UUID()
        activeSeek = seek
        let time = grid.seekTime(forFrame: frame, before: duration).cmTime
        seekPlayer(player, time) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.activeSeek == seek else { return }
                self.performPendingSeek()
            }
        }
    }

    // MARK: Rate

    private func apply(_ newRate: Float, restartAtEndpoint: Bool = true) {
        guard isLoaded, let item = player.currentItem else { return }
        var target = newRate
        if target < 0, !item.canPlayReverse {
            target = 0
        } else if target < -1, !item.canPlayFastReverse {
            target = -1
        }
        shuttle.sync(to: target)
        if target == 0 {
            pauseOnCurrentFrame()
            return
        }
        let atEndpoint = target > 0 ? currentFrame >= lastFrame : currentFrame <= 0
        if atEndpoint {
            guard restartAtEndpoint else { return }
            seek(toFrame: target > 0 ? 0 : lastFrame)
        }
        rate = target
        if isSeeking {
            pendingPlaybackRate = target
        } else {
            player.rate = target
        }
    }

    /// Pauses and settles on the frame on screen, so stepping starts from an exact grid frame.
    private func pauseOnCurrentFrame() {
        let wasPlaying = rate != 0 || player.rate != 0
        pendingPlaybackRate = nil
        player.pause()
        rate = 0
        shuttle.stop()
        guard wasPlaying, isLoaded, !isSeeking else { return }
        seek(toFrame: grid.frame(at: player.currentTime()))
    }

    // MARK: Observers

    private func installObservers(for item: AVPlayerItem) {
        let generation = generation
        itemStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.playerItemStatusChanged()
            }
        }
        let interval = CMTime(value: 1, timescale: 60)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                self.playerTimeChanged(time)
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                self.playerRateChanged()
            }
        })
        observers.append(center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                self.playerReachedEnd()
            }
        })
        observers.append(center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] note in
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                self.previewFailed(message)
            }
        })
    }

    private func playerItemStatusChanged() {
        guard let item = player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            let ready = onReady
            onReady = nil
            ready?()
        case .failed:
            previewFailed(item.error?.localizedDescription)
        default:
            break
        }
    }

    private func previewFailed(_ message: String?) {
        unload()
        let detail = message.map { "\n\n\($0)" } ?? ""
        onFailure?("VidClipX couldn’t play the preview. Check that the file is available, then try again." + detail)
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
        guard player.rate == 0, rate != 0, pendingPlaybackRate == nil else { return }
        rate = 0
        shuttle.stop()
        seek(toFrame: grid.frame(at: player.currentTime()))
    }

    private func playerReachedEnd() {
        pendingPlaybackRate = nil
        rate = 0
        shuttle.stop()
        seek(toFrame: lastFrame)
    }
}
