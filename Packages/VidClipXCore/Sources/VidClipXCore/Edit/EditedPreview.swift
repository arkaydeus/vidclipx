@preconcurrency import AVFoundation
import CoreMedia

/// Builds the Edited preview (spec §4.4): an `AVMutableComposition` holding only the kept
/// ranges of the preview file, joined in timeline order, with the gain tap on its audio.
@MainActor
public final class EditedPreviewBuilder {
    public let asset: AVURLAsset
    private var tracks: (video: AVAssetTrack?, audio: AVAssetTrack?)?

    public init(asset: AVURLAsset) {
        self.asset = asset
    }

    public struct Preview {
        public let composition: AVMutableComposition
        /// The composition's audio track, for the audio mix.
        public let audioTrackID: CMPersistentTrackID?
    }

    /// The preview file's first video and audio tracks, loaded once.
    public func sourceTracks() async throws -> (video: AVAssetTrack?, audio: AVAssetTrack?) {
        if let tracks { return tracks }
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        tracks = (video, audio)
        return (video, audio)
    }

    public func makePreview(for timeline: EditedTimeline) async throws -> Preview {
        let (video, audio) = try await sourceTracks()
        let composition = AVMutableComposition()
        var videoTrack: (source: AVAssetTrack, range: CMTimeRange, target: AVMutableCompositionTrack)?
        var audioTrack: (source: AVAssetTrack, range: CMTimeRange, target: AVMutableCompositionTrack)?
        if let video, let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let (range, transform) = try await video.load(.timeRange, .preferredTransform)
            target.preferredTransform = transform
            videoTrack = (video, range, target)
        }
        if let audio, let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            audioTrack = (audio, try await audio.load(.timeRange), target)
        }
        for segment in timeline.segments {
            let range = CMTimeRange(start: segment.sourceStart.cmTime, end: segment.sourceEnd.cmTime)
            for track in [videoTrack, audioTrack].compactMap({ $0 }) {
                // Only the part the track covers (audio and video may start or end at different times).
                let covered = CMTimeRangeGetIntersection(range, otherRange: track.range)
                guard covered.duration > .zero else { continue }
                let at = CMTimeAdd(segment.compositionStart.cmTime, CMTimeSubtract(covered.start, range.start))
                try track.target.insertTimeRange(covered, of: track.source, at: at)
            }
        }
        return Preview(composition: composition, audioTrackID: audioTrack?.target.trackID)
    }
}
