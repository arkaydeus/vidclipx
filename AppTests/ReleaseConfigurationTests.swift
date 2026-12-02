import Foundation
import Testing

/// Checks the release configuration baked into the app bundle (the test host).
@Suite struct ReleaseConfigurationTests {
    private let info = Bundle.main.infoDictionary ?? [:]

    @Test func bundleIdentifier() {
        #expect(Bundle.main.bundleIdentifier == "com.arktech.vidclipx")
    }

    @Test func appIconIsCompiledIntoTheBundle() throws {
        #expect(info["CFBundleIconName"] as? String == "AppIcon")
        let icns = try #require(Bundle.main.url(forResource: "AppIcon", withExtension: "icns"))
        #expect(FileManager.default.fileExists(atPath: icns.path))
    }

    @Test func sparkleFeedPointsAtGitHubReleases() {
        #expect(info["SUFeedURL"] as? String
            == "https://github.com/arkaydeus/vidclipx/releases/latest/download/appcast.xml")
    }

    @Test func sparklePublicKeyIsAnEd25519Key() throws {
        let key = try #require(info["SUPublicEDKey"] as? String)
        let data = try #require(Data(base64Encoded: key))
        #expect(data.count == 32)
    }

    @Test func sparkleRequiresSignedFeedAndVerifiesBeforeExtraction() {
        #expect(info["SURequireSignedFeed"] as? Bool == true)
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
    }

    @Test func versionsAreSet() throws {
        let build = try #require(info["CFBundleVersion"] as? String)
        #expect(Int(build) != nil)
        #expect(info["CFBundleShortVersionString"] as? String != nil)
    }
}
