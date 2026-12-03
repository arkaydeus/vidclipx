import Foundation

/// Every keyframe of the source's video stream, from ffprobe's packet flags (no decoding).
///
/// Times are kept as raw presentation timestamps in the stream's timebase, so later export
/// work (smart render, spec §6) can address the exact packets. `times` converts the source
/// timestamps to rational seconds. IngestedMedia maps these to preview coordinates for display.
public struct KeyframeIndex: Sendable, Hashable, Codable {
    public var streamIndex: Int
    public var timeBase: RationalTime
    /// Ascending, without duplicates.
    public var keyframePTS: [Int64]
    /// Video packets seen, which is the frame count for ordinary streams.
    public var packetCount: Int64
    /// The earliest presented packet, used to align source and preview video origins.
    public var firstPresentationPTS: Int64?
    /// Ascending, unique presentation timestamps of the non-discarded video packets.
    public var presentationPTS: [Int64]?

    public init(streamIndex: Int, timeBase: RationalTime, keyframePTS: [Int64], packetCount: Int64,
                firstPresentationPTS: Int64? = nil, presentationPTS: [Int64]? = nil) {
        self.streamIndex = streamIndex
        self.timeBase = timeBase
        self.keyframePTS = keyframePTS
        self.packetCount = packetCount
        self.firstPresentationPTS = firstPresentationPTS
        self.presentationPTS = presentationPTS
    }

    /// An index for sources without video.
    public static let empty = KeyframeIndex(
        streamIndex: -1, timeBase: RationalTime(value: 1, timescale: 1), keyframePTS: [], packetCount: 0
    )

    public var times: [RationalTime] { keyframePTS.map(time(ofPTS:)) }

    public func time(ofPTS pts: Int64) -> RationalTime {
        let (value, overflow) = pts.multipliedReportingOverflow(by: timeBase.value)
        return RationalTime(value: overflow ? .max : value, timescale: timeBase.timescale)
    }

    /// The last keyframe at or before `time`.
    public func keyframe(atOrBefore time: RationalTime) -> RationalTime? {
        let all = times
        var low = 0, high = all.count
        while low < high {
            let mid = (low + high) / 2
            if all[mid] <= time { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? all[low - 1] : nil
    }

    /// The first keyframe at or after `time`.
    public func keyframe(atOrAfter time: RationalTime) -> RationalTime? {
        let all = times
        var low = 0, high = all.count
        while low < high {
            let mid = (low + high) / 2
            if all[mid] < time { low = mid + 1 } else { high = mid }
        }
        return low < all.count ? all[low] : nil
    }

    /// `ffprobe` arguments listing each video packet's timestamps and flags, one per line
    /// (`pts=0|dts=-1024|flags=K__`).
    public static func arguments(for source: URL, streamIndex: Int) -> [String] {
        [
            "-v", "error", "-select_streams", "\(streamIndex)",
            "-show_entries", "packet=pts,dts,flags", "-of", "compact=p=0",
        ] + MediaProbe.localInputOptions + ["--", source.path]
    }

    /// Accumulates ffprobe packet lines into an index.
    public struct Builder: Sendable {
        public private(set) var keyframes: [Int64] = []
        public private(set) var packetCount: Int64 = 0
        /// The highest timestamp seen, for progress.
        public private(set) var latestPTS: Int64?
        private var isSorted = true
        private var presentationPTS: [Int64] = []

        public init() {}

        public mutating func add(line: String) {
            var pts: Int64?
            var dts: Int64?
            var isKey = false
            var sawField = false
            var discard = false
            for field in line.split(separator: "|") {
                guard let equals = field.firstIndex(of: "=") else { continue }
                let key = field[..<equals]
                let value = field[field.index(after: equals)...]
                switch key {
                case "pts":
                    sawField = true
                    pts = Int64(value)
                case "dts":
                    sawField = true
                    dts = Int64(value)
                case "flags":
                    sawField = true
                    isKey = value.first == "K"
                    discard = value.contains("D")
                default:
                    break
                }
            }
            guard sawField else { return }
            packetCount += 1
            guard let time = pts ?? dts else { return }
            latestPTS = Swift.max(latestPTS ?? time, time)
            if let pts, !discard {
                presentationPTS.append(pts)
            }
            if isKey, time != keyframes.last {
                if let last = keyframes.last, time < last { isSorted = false }
                keyframes.append(time)
            }
        }

        public func build(streamIndex: Int, timeBase: RationalTime) -> KeyframeIndex {
            var pts = keyframes
            if !isSorted { pts = Array(Set(pts)).sorted() }
            var presented = presentationPTS.sorted()
            if !presented.isEmpty {
                var uniqueCount = 1
                for index in presented.indices.dropFirst() where presented[index] != presented[uniqueCount - 1] {
                    presented[uniqueCount] = presented[index]
                    uniqueCount += 1
                }
                presented.removeLast(presented.count - uniqueCount)
            }
            return KeyframeIndex(
                streamIndex: streamIndex, timeBase: timeBase, keyframePTS: pts, packetCount: packetCount,
                firstPresentationPTS: presented.first, presentationPTS: presented
            )
        }
    }
}
