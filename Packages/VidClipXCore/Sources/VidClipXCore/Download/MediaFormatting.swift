import Foundation

/// Text for durations, speeds and remaining time shown in the library and download UI.
public enum MediaFormatting {
    /// Elapsed time such as `3:07` or `1:02:03.145`. Missing or invalid durations return nil.
    public static func clock(_ seconds: Double?, includesMilliseconds: Bool = false) -> String? {
        let unitsPerSecond = includesMilliseconds ? 1_000 : 1
        guard let seconds, seconds >= 0, let units = Int(exactly: (seconds * Double(unitsPerSecond)).rounded())
        else { return nil }
        let total = units / unitsPerSecond
        let (hours, minutes, secs) = (total / 3600, total / 60 % 60, total % 60)
        let time = hours > 0
            ? String(format: "%lld:%02d:%02d", Int64(hours), minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
        return includesMilliseconds ? time + String(format: ".%03d", units % unitsPerSecond) : time
    }

    /// e.g. `42% · 3.1 MB/s · 0:12 left`, leaving out whatever yt-dlp didn't report.
    public static func progressLine(_ progress: DownloadProgress) -> String {
        var parts: [String] = []
        if let fraction = progress.fraction, (0...1).contains(fraction) {
            parts.append("\(Int((fraction * 100).rounded(.down)))%")
        }
        if let speed = progress.speed, speed >= 0, let bytes = Int64(exactly: speed.rounded()) {
            parts.append(bytes.formatted(.byteCount(style: .file)) + "/s")
        }
        if let eta = progress.eta, eta > 0, let text = clock(Double(eta)) { parts.append("\(text) left") }
        return parts.joined(separator: " · ")
    }
}
