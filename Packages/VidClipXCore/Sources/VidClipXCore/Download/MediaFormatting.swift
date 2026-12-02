import Foundation

/// Text for durations, speeds and remaining time shown in the library and download UI.
public enum MediaFormatting {
    /// `3:07`, `1:02:03`; `nil` for missing or invalid durations.
    public static func clock(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        let total = Int(seconds.rounded())
        let (hours, minutes, secs) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    /// e.g. `42% · 3.1 MB/s · 0:12 left`, leaving out whatever yt-dlp didn't report.
    public static func progressLine(_ progress: DownloadProgress) -> String {
        var parts: [String] = []
        if let fraction = progress.fraction { parts.append("\(Int((fraction * 100).rounded(.down)))%") }
        if let speed = progress.speed {
            parts.append(Int64(speed.rounded()).formatted(.byteCount(style: .file)) + "/s")
        }
        if let eta = progress.eta, eta > 0, let text = clock(Double(eta)) { parts.append("\(text) left") }
        return parts.joined(separator: " · ")
    }
}
