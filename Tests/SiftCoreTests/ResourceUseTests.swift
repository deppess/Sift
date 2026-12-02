import Foundation
import Synchronization
import XCTest
@testable import SiftCore

/// The shortcuts that keep Sift's memory and time down must answer exactly as the slow paths did.
final class ResourceUseTests: XCTestCase {
    private var url: URL!

    override func setUp() { url = temporaryDatabaseURL() }
    override func tearDown() {
        MetadataURLProtocol.handler = nil
        removeDatabase(at: url)
    }

    func testVersionTokensAreFoundWithAndWithoutTheirPatterns() {
        let expected: [(String, String?)] = [
            ("1.4.2", "1.4.2"), ("v2.0", "2.0"), ("V10.1.3", "10.1.3"), ("Release v2.103.2 (2026-10-21)", "2.103.2"),
            ("go1.25.0", "1.25.0"), ("Version 8", "8"), ("BUILD 9644 (2026-09-21)", "9644"), ("usbutils 020", "020"), ("9729", "9729"),
            ("Changes from 1.2 to 1.3", "1.3"), ("SPDX-License-Identifier: GPL-2.0-only, release 3.1.4", "3.1.4"),
            ("GPL-3.0 notes for 4.2.1", "4.2.1"), ("2026", nil), ("Fixed 3 bugs", nil), ("1.", nil), (".5", nil), ("", nil)
        ]
        for (text, token) in expected { XCTAssertEqual(ChangelogVersion.token(in: text), token, text) }
    }

    func testArrayElementsAreReadOneObjectAtATime() throws {
        let json = #" [ {"token": "a", "note": "brace } and \" quote ]"}, 7, {"token": "b", "nested": [{"x": [1, 2]}]} ] "#
        var tokens: [String] = []
        try JSONArrayElements.forEachObject(in: Data(json.utf8)) { tokens.append($0["token"] as? String ?? "") }
        XCTAssertEqual(tokens, ["a", "b"])
        XCTAssertThrowsError(try JSONArrayElements.forEachObject(in: Data(#"{"token": "a"}"#.utf8)) { _ in })
        XCTAssertThrowsError(try JSONArrayElements.forEachObject(in: Data(#"[{"token": "a"}"#.utf8)) { _ in })
    }

    func testMappedCompressionRoundTripsAndReadsFoundationsOwn() throws {
        let body = Data(String(repeating: "release notes line\n", count: 20_000).utf8)
        let compressed = try XCTUnwrap(MappedData.lzfseCompressed(body))
        XCTAssertLessThan(compressed.count, body.count / 5)
        XCTAssertEqual(MappedData.lzfseDecompressed(compressed, limit: body.count), body)
        XCTAssertNil(MappedData.lzfseDecompressed(compressed, limit: body.count - 1), "a body over its limit is refused")
        // Caches written before mapped buffers used Foundation's compression.
        let legacy = try (body as NSData).compressed(using: .lzfse) as Data
        XCTAssertEqual(MappedData.lzfseDecompressed(legacy, limit: body.count), body)
        XCTAssertNil(MappedData.lzfseCompressed(Data("tiny".utf8)), "compression that saves nothing isn't used")
        let large = Data(repeating: 7, count: MappedData.threshold + 1)
        XCTAssertEqual(large.withUnsafeBytes { MappedData.copy($0) }, large)
    }

    func testSitemapLocationsAreScannedFromBytes() {
        let sitemap = """
            <urlset><url><loc>https://example.com/changelog</loc></url>
            <url><loc>
              https://example.com/docs/
            </loc></url><url><loc>https://example.com/a b</loc></url><url><loc></loc></url>
            <url><loc>https://example.com/caf\u{E9}</loc></url></urlset>
            """
        var locations: [String] = []
        ChangelogResolver.forEachSitemapLocation(in: Data(sitemap.utf8)) { locations.append($0) }
        XCTAssertEqual(locations, ["https://example.com/changelog", "https://example.com/docs/", "https://example.com/caf\u{E9}"])
    }

    func testByteSearchAgreesWithContains() {
        for (text, word) in [("/release-notes/mac", "release-notes"), ("/news", "changelog"), ("what’s new", "what’s new"), ("abc", "")] {
            XCTAssertEqual(text.containsBytes(word), text.contains(word), "\(text) / \(word)")
            XCTAssertEqual(text.dropFirst().containsBytes(word), text.dropFirst().contains(word))
        }
    }

    func testAChangelogStaysCurrentWhileItsVersionsDoNot() throws {
        let database = try Database(url: url)
        let package = HomebrewPackage(
            prefix: "/nonexistent-prefix", kind: .formula, name: "gh", fullName: "gh", tap: "homebrew/core", ownership: .explicitlyRequested,
            installedVersion: "2.0.0", sourceURL: "https://github.com/cli/cli/archive/refs/tags/v2.0.0.tar.gz", artifactPaths: [], autoUpdates: false)
        func refresh(target: String?, at time: TimeInterval) throws {
            _ = try database.applyRefresh(
                refreshInput(
                    at: Date(timeIntervalSince1970: time),
                    homebrewInventory: HomebrewInventory(prefixes: [
                        HomebrewPrefixInventory(prefix: package.prefix, packages: [package], complete: true, warnings: [])
                    ]),
                    targetResults: [
                        HomebrewPackageKey(package): target.map { .resolved(HomebrewTarget(version: $0, sourceURL: package.sourceURL)) } ?? .unsupported("none")
                    ]))
        }
        try refresh(target: nil, at: 1_000)
        let requests = Mutex(0)
        MetadataURLProtocol.handler = { request in
            guard request.url!.absoluteString.hasPrefix("https://api.github.com/repos/cli/cli/releases") else { return (404, nil, [:]) }
            requests.withLock { $0 += 1 }
            let releases = [["tag_name": "v2.1.0", "body": "- Next"], ["tag_name": "v2.0.0", "body": "- Big"]]
            return (200, try! JSONSerialization.data(withJSONObject: releases), [:])
        }
        let clock = Date(timeIntervalSince1970: 1_000_000)
        let current = Mutex(clock)
        let service = ChangelogService(
            database: database,
            resolver: ChangelogResolver(
                client: MetadataHTTPClient(
                    database: database, configuration: mockedConfiguration(), environment: [:], now: { current.withLock { $0 } }), environment: [:]))
        func lookUp(after hours: Double) throws -> Int {
            current.withLock { $0 = clock.addingTimeInterval(hours * 60 * 60) }
            let item = try XCTUnwrap(database.catalogItems().first { $0.name == "gh" })
            guard case .changelog = try service.changelog(for: item, now: current.withLock { $0 }) else { XCTFail("expected a changelog"); return -1 }
            return requests.withLock { $0 }
        }

        let first = try lookUp(after: 0)
        XCTAssertGreaterThan(first, 0)
        XCTAssertEqual(try lookUp(after: 8), first, "past six hours, the same versions keep their changelog")
        XCTAssertGreaterThan(try lookUp(after: 8 * 24), first, "a week on, it is asked again")
        let second = requests.withLock { $0 }
        try refresh(target: "2.1.0", at: 2_000)
        XCTAssertGreaterThan(try lookUp(after: 8 * 24 + 7), second, "a new available version is looked up")
    }

    func testARenderIsReusedAndAFailedOneIsTriedAgain() throws {
        let database = try Database(url: url)
        let current = Mutex(Date(timeIntervalSince1970: 1_000_000))
        let client = MetadataHTTPClient(database: database, configuration: mockedConfiguration(), environment: [:], now: { current.withLock { $0 } })
        let page = try XCTUnwrap(URL(string: "https://example.com/changelog"))
        let renders = Mutex(0)
        let succeed = Mutex(false)
        func render() -> String? {
            client.rendered(page) {
                renders.withLock { $0 += 1 }
                return succeed.withLock { $0 } ? "<html><body><h2>1.0</h2></body></html>" : nil
            }
        }
        XCTAssertNil(render())
        succeed.withLock { $0 = true }
        XCTAssertEqual(render(), "<html><body><h2>1.0</h2></body></html>")
        XCTAssertEqual(render(), "<html><body><h2>1.0</h2></body></html>")
        XCTAssertEqual(renders.withLock { $0 }, 2, "a failure isn't kept; a success is")
        current.withLock { $0 = $0.addingTimeInterval(7 * 60 * 60) }
        _ = render()
        XCTAssertEqual(renders.withLock { $0 }, 3, "after six hours the page is rendered again")
    }

    func testANewCacheGivesFreedSpaceBack() throws {
        let database = try Database(url: url)
        XCTAssertEqual(try database.scalarInt("PRAGMA auto_vacuum;"), 2)
        XCTAssertEqual(try database.scalarInt("PRAGMA journal_size_limit;"), 4_194_304)
    }

    func testRefreshReportsItsChangelogLookupsOnlyWhenItFetched() throws {
        var summary = RefreshSummary(
            startedAt: Date(timeIntervalSince1970: 0), finishedAt: Date(timeIntervalSince1970: 1), status: .success, discoveredCount: 1, addedCount: 0,
            changedCount: 0, unchangedCount: 1, inactiveCount: 0, warningCount: 0)
        XCTAssertFalse(RefreshRenderer.humanReadable(summary).contains("Changelog lookups"))
        XCTAssertFalse(try RefreshRenderer.json(summary).contains("changelogLookups"))
        summary.changelogLookups = 3
        XCTAssertTrue(RefreshRenderer.humanReadable(summary).contains("Changelog lookups: 3"))
        XCTAssertTrue(try RefreshRenderer.json(summary).contains(#""changelogLookups" : 3"#))
    }

    private func mockedConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataURLProtocol.self]
        return configuration
    }
}
