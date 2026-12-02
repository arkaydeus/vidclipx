import Foundation

/// Builds a `ToolSpec` for a user-chosen yt-dlp version, using the checksum list
/// published with that GitHub release (`SHA2-256SUMS`).
public enum YtDlpRelease {
    public static let assetName = "yt-dlp_macos"

    public enum ResolveError: Error, Sendable, Hashable, CustomStringConvertible {
        case invalidVersion(String)
        case assetNotListed(version: String)

        public var description: String {
            switch self {
            case let .invalidVersion(version):
                "“\(version)” is not a yt-dlp version (expected e.g. 2026.11.23)."
            case let .assetNotListed(version):
                "yt-dlp \(version) has no \(YtDlpRelease.assetName) checksum in its release."
            }
        }
    }

    /// yt-dlp versions are dates, optionally with a patch number: `2026.11.23` or `2026.11.23.1`.
    public static func isValidVersion(_ version: String) -> Bool {
        version.wholeMatch(of: /\d{4}\.\d{2}\.\d{2}(\.\d+)?/) != nil
    }

    public static func releaseURL(version: String, file: String) -> URL {
        URL(string: "https://github.com/yt-dlp/yt-dlp/releases/download/\(version)/\(file)")!
    }

    public static func spec(
        version: String,
        basedOn base: ToolSpec,
        fetcher: any FileFetcher
    ) async throws -> ToolSpec {
        guard isValidVersion(version) else { throw ResolveError.invalidVersion(version) }
        let sums = try await fetcher.data(from: releaseURL(version: version, file: "SHA2-256SUMS"))
        guard let sha256 = checksum(for: assetName, in: String(decoding: sums, as: UTF8.self)) else {
            throw ResolveError.assetNotListed(version: version)
        }
        var spec = base
        spec.version = version
        spec.url = releaseURL(version: version, file: assetName)
        spec.sha256 = sha256
        return spec
    }

    /// Parses `sha256sum`-style output (`<hex>  <name>` or `<hex> *<name>`).
    public static func checksum(for name: String, in sums: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let file = parts[1].trimmingCharacters(in: .whitespaces).trimmingPrefix("*")
            let hash = parts[0].lowercased()
            if file == name, hash.count == 64, hash.allSatisfy(\.isHexDigit) {
                return hash
            }
        }
        return nil
    }
}
