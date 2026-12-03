@preconcurrency import AVFoundation
import CoreMedia
import MediaToolbox
import Synchronization

/// Applies an `AudioEnvelope` to a player item's audio and feeds a `LevelMeter`, through an
/// `MTAudioProcessingTap` (spec §4.6). `AVAudioMix` volume stops at 1.0, so boosts above 0 dB
/// (master up to +12 dB and per-range gains) need sample-level processing like this.
///
/// The envelope can change while audio plays; the next buffer uses it.
public final class AudioGainTap: Sendable {
    public let meter: LevelMeter
    private let envelope: Mutex<AudioEnvelope>

    public init(envelope: AudioEnvelope = .passThrough, meter: LevelMeter = LevelMeter()) {
        self.envelope = Mutex(envelope)
        self.meter = meter
    }

    public var currentEnvelope: AudioEnvelope { envelope.withLock { $0 } }

    public func update(_ envelope: AudioEnvelope) {
        self.envelope.withLock { $0 = envelope }
    }

    /// An audio mix that runs this tap on `track` (the item's audio track).
    public func audioMix(for track: AVAssetTrack) -> AVAudioMix? {
        audioMix(trackID: track.trackID)
    }

    public func audioMix(trackID: CMPersistentTrackID) -> AVAudioMix? {
        guard let tap = makeTap() else { return nil }
        let parameters = AVMutableAudioMixInputParameters()
        parameters.trackID = trackID
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    /// A new tap; each player item needs its own.
    public func makeTap() -> MTAudioProcessingTap? {
        let context = TapContext(owner: self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, storageOut in
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                TapContext.from(tap).prepare(format.pointee)
            },
            unprepare: { tap in
                TapContext.from(tap).unprepare()
            },
            process: { tap, frameCount, _, bufferList, frameCountOut, flagsOut in
                var timeRange = CMTimeRange.invalid
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, frameCount, bufferList, flagsOut, &timeRange, frameCountOut
                )
                guard status == noErr else {
                    frameCountOut.pointee = 0
                    return
                }
                TapContext.from(tap).process(bufferList, frameCount: Int(frameCountOut.pointee), timeRange: timeRange)
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap
        )
        guard status == noErr, let tap else {
            // The init callback never ran, so the context reference is still ours to release.
            if status != noErr { Unmanaged.passUnretained(context).release() }
            return nil
        }
        return tap
    }

    /// Applies the current envelope to one buffer list (called on the audio thread).
    func process(
        _ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int, timeRange: CMTimeRange,
        format: AudioStreamBasicDescription?
    ) {
        guard frameCount > 0, let format, format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32
        else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var channels: [UnsafeMutablePointer<Float>] = []
        var stride = 1
        if nonInterleaved {
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                channels.append(data.assumingMemoryBound(to: Float.self))
            }
        } else if let buffer = buffers.first, let data = buffer.mData {
            stride = max(1, Int(buffer.mNumberChannels))
            let base = data.assumingMemoryBound(to: Float.self)
            channels = (0..<stride).map { base + $0 }
        }
        let start = timeRange.isValid && timeRange.start.isNumeric ? timeRange.start.seconds : nil
        let peaks = currentEnvelope.apply(
            channels: channels, stride: stride, frameCount: frameCount, startTime: start, sampleRate: format.mSampleRate
        )
        meter.record(peaks: peaks)
    }
}

/// Per-tap state: the processing format, which `prepare` supplies.
private final class TapContext: Sendable {
    let owner: AudioGainTap
    private let format = Mutex<AudioStreamBasicDescription?>(nil)

    init(owner: AudioGainTap) {
        self.owner = owner
    }

    static func from(_ tap: MTAudioProcessingTap) -> TapContext {
        Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    func prepare(_ format: AudioStreamBasicDescription) {
        self.format.withLock { $0 = format }
    }

    func unprepare() {
        format.withLock { $0 = nil }
    }

    func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int, timeRange: CMTimeRange) {
        owner.process(bufferList, frameCount: frameCount, timeRange: timeRange, format: format.withLock { $0 })
    }
}
