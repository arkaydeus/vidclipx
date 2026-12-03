import CryptoKit
import Foundation
import Network
import Sparkle
import Testing

@MainActor
@Suite(.serialized) struct SignedAppcastTests {
    @Test func sparkleAcceptsSignedFeedAndRejectsModifiedContent() async throws {
        // Disposable key and an isolated bundle. The probe fetches metadata only.
        let key = Curve25519.Signing.PrivateKey()
        let content = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel><title>Fixture</title><item><title>Version 2.0</title>
                <sparkle:version>2</sparkle:version>
                <sparkle:shortVersionString>2.0</sparkle:shortVersionString>
                <enclosure url="https://example.invalid/update.zip" length="10" type="application/octet-stream"/>
              </item></channel>
            </rss>

            """.utf8)
        let signature = try key.signature(for: content).base64EncodedString()
        let footer = Data("<!-- sparkle-signatures:\nedSignature: \(signature)\nlength: \(content.count)\n-->\n".utf8)
        let changed = Data(String(decoding: content, as: UTF8.self)
            .replacingOccurrences(of: "Version 2.0", with: "Version 9.0").utf8)

        let server = try await AppcastFixtureServer(feeds: [content + footer, changed + footer])
        defer { server.cancel() }

        let accepted = try await probe(feedURL: server.url(for: 0), publicKey: key.publicKey)
        #expect(accepted.version == "2")
        #expect(accepted.error == nil)

        let rejected = try await probe(feedURL: server.url(for: 1), publicKey: key.publicKey)
        #expect(rejected.version == nil)
        #expect(rejected.error?.domain == SUSparkleErrorDomain)
        #expect(rejected.error?.code == Int(SUError.appcastParseError.rawValue))
    }

    private func probe(feedURL: URL, publicKey: Curve25519.Signing.PublicKey) async throws -> Probe {
        let id = "com.arktech.vidclipx.appcast-test.\(UUID())"
        let folder = FileManager.default.temporaryDirectory.appending(path: "\(id).app")
        let contents = folder.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        let plist: [String: Any] = [
            "CFBundleIdentifier": id,
            "CFBundleName": "Appcast Fixture",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "SUFeedURL": feedURL.absoluteString,
            "SUPublicEDKey": publicKey.rawRepresentation.base64EncodedString(),
            "SUEnableAutomaticChecks": false,
            "SURequireSignedFeed": true,
            "SUVerifyUpdateBeforeExtraction": true,
            "SUSignedFeedFailureExpirationInterval": 0,
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))

        let bundle = try #require(Bundle(url: folder))
        let delegate = Probe()
        let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: .main, userDriver: driver, delegate: delegate)
        try updater.start()
        updater.checkForUpdateInformation()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !delegate.finished && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(delegate.finished, "Sparkle probe did not finish")
        return delegate
    }

    private final class Probe: NSObject, SPUUpdaterDelegate {
        var finished = false
        var version: String?
        var error: NSError?

        func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
            version = item.versionString
        }

        func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
            self.error = error.map { $0 as NSError }
            finished = true
        }
    }
}

private struct AppcastFixtureServer {
    private let listener: NWListener
    private let port: NWEndpoint.Port

    init(feeds: [Data]) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "Local appcast fixture")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 32, maximumLength: 4096) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let path = request.split(separator: " ").dropFirst().first
                guard let path, let index = Int(path.dropFirst()), feeds.indices.contains(index) else {
                    connection.cancel()
                    return
                }
                let feed = feeds[index]
                let headers = "HTTP/1.1 200 OK\r\nContent-Length: \(feed.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(headers.utf8) + feed, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener.start(queue: queue)
        do {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(3)
            while (listener.port?.rawValue ?? 0) == 0 && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            port = try #require(listener.port)
            try #require(port.rawValue > 0)
            self.listener = listener
        } catch {
            listener.cancel()
            throw error
        }
    }

    func url(for index: Int) -> URL {
        URL(string: "http://127.0.0.1:\(port.rawValue)/\(index)")!
    }

    func cancel() { listener.cancel() }
}
