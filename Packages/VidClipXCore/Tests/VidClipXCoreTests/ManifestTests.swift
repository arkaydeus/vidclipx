import Foundation
import Testing
@testable import VidClipXCore

@Suite struct ManifestTests {
    @Test func bundledManifestListsEveryToolWithHTTPSAndChecksums() throws {
        let manifest = try ToolManifest.bundled()
        #expect(Set(manifest.tools.map(\.id)) == Set(ToolID.allCases))
        for tool in manifest.tools {
            #expect(tool.url.scheme == "https")
            #expect(tool.sha256.count == 64)
        }
        #expect(manifest[.ytDlp]?.archive == ArchiveKind.none)
        #expect(manifest[.ffmpeg]?.archive == .zip)
    }

    @Test(arguments: [
        #"{"tools":[{"id":"deno","version":"1","url":"https://x/y","sha256":"abc","archive":"zip","pathInArchive":"deno","executable":"deno","versionArguments":[]}]}"#,
        #"{"tools":[{"id":"deno","version":"../1","url":"https://x/y","sha256":"\#(String(repeating: "a", count: 64))","archive":"zip","pathInArchive":"deno","executable":"deno","versionArguments":[]}]}"#,
        #"{"tools":[{"id":"deno","version":"1","url":"http://x/y","sha256":"\#(String(repeating: "a", count: 64))","archive":"zip","pathInArchive":"deno","executable":"deno","versionArguments":[]}]}"#,
    ])
    func rejectsInvalidManifests(json: String) {
        #expect(throws: ToolManifestError.self) { try ToolManifest.decode(Data(json.utf8)) }
    }

    @Test func checksumOfKnownData() {
        #expect(Checksum.sha256(of: Data("hello".utf8)) == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }
}

@Suite struct YtDlpReleaseTests {
    let sums = """
    0f3c0e0f8d5c0d1f6a7f4f1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e  yt-dlp
    57654854886D0398A798895AADF5173E2749FBB5E249B9F3728022AB376E11FB  yt-dlp_macos
    1111111111111111111111111111111111111111111111111111111111111111 *yt-dlp_macos.zip
    """

    @Test func parsesChecksumForExactAssetName() {
        #expect(YtDlpRelease.checksum(for: "yt-dlp_macos", in: sums) == "57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb")
        #expect(YtDlpRelease.checksum(for: "yt-dlp_macos.zip", in: sums) == String(repeating: "1", count: 64))
        #expect(YtDlpRelease.checksum(for: "yt-dlp_linux", in: sums) == nil)
    }

    @Test(arguments: [("2026.11.23", true), ("2026.11.23.1", true), ("latest", false), ("2026.11.23/../x", false), ("", false)])
    func validatesVersions(version: String, valid: Bool) {
        #expect(YtDlpRelease.isValidVersion(version) == valid)
    }

    @Test func resolvesSpecFromReleaseChecksums() async throws {
        let base = try #require(try ToolManifest.bundled()[.ytDlp])
        let fetcher = LocalFetcher(data: [
            YtDlpRelease.releaseURL(version: "2025.01.02", file: "SHA2-256SUMS"): Data(sums.utf8),
        ])
        let spec = try await YtDlpRelease.spec(version: "2025.01.02", basedOn: base, fetcher: fetcher)
        #expect(spec.version == "2025.01.02")
        #expect(spec.url.absoluteString == "https://github.com/yt-dlp/yt-dlp/releases/download/2025.01.02/yt-dlp_macos")
        #expect(spec.sha256 == "57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb")

        await #expect(throws: YtDlpRelease.ResolveError.invalidVersion("nightly")) {
            try await YtDlpRelease.spec(version: "nightly", basedOn: base, fetcher: fetcher)
        }
    }
}
