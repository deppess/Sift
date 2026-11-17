import Foundation
import XCTest
@testable import SiftCore

final class ChangelogTests: XCTestCase {
    private var url: URL!

    override func setUp() { url = temporaryDatabaseURL() }
    override func tearDown() {
        MetadataURLProtocol.handler = nil
        removeDatabase(at: url)
    }

    // MARK: Parsing

    func testMarkdownChangelogSplitsAtVersionHeadingsAndKeepsSubsections() {
        let document = """
            # Changelog
            All notable changes.

            ## [Unreleased]
            - Work in progress

            ## [1.2.0](https://example.com/compare) - 2026-10-21
            ### Added
            - Snapshots
            ### Fixed
            - A crash

            ## v1.1.0 Christmas release
            - Presents

            ## 1.0.0
            - First
            """
        let entries = ChangelogDocument.entries(fromMarkdown: document, sourceURL: nil)
        XCTAssertEqual(entries.map(\.version), ["1.2.0", "1.1.0", "1.0.0"])
        XCTAssertEqual(entries[0].content, "### Added\n- Snapshots\n### Fixed\n- A crash")
        XCTAssertEqual(entries[0].date, ChangelogDocument.utcDate(year: 2026, month: 10, day: 21))
        XCTAssertEqual(entries[1].title, "Christmas release")
    }

    func testSetextHeadingsFromReStructuredTextAreVersionHeadings() {
        let entries = ChangelogDocument.entries(
            fromMarkdown: "Changelog\n=========\n\n0.39.1 [2026-10-02]\n-------------------\n- Fix\n\n0.39.0 [2026-09-01]\n-------------------\n- New\n",
            sourceURL: nil)
        XCTAssertEqual(entries.map(\.version), ["0.39.1", "0.39.0"])
        XCTAssertEqual(entries.first?.content, "- Fix")
    }

    func testWebPageChangelogIsConvertedAndSplit() {
        let html = """
            <html><head><title>x</title><script>var a = "<h2>9.9</h2>";</script></head><body>
            <header><ul><li><a href=/apps/>Apps</a></li></ul></header>
            <main><h1>iStat Menus version history</h1><h3>7.5</h3><p>14 September 2026<ul><li class=added>Super cores.</li></ul></p>
            <h3>7.3</h3><p>14 May 2026<ul><li>Cloud cover &amp; more.</li></ul></p></main><footer>© Bjango</footer></body></html>
            """
        let entries = ChangelogResolver.pageEntries(html, url: URL(string: "https://bjango.com/mac/istatmenus/versionhistory/")!)
        XCTAssertEqual(entries.map(\.version), ["7.5", "7.3"])
        XCTAssertEqual(entries[1].content, "- Cloud cover & more.")
        XCTAssertEqual(entries[1].date, ChangelogDocument.utcDate(year: 2026, month: 5, day: 14))
    }

    func testMonorepoReleasesKeepTheItemsOwnTags() {
        func release(_ tag: String) -> ChangelogEntry {
            ChangelogEntry(version: ChangelogVersion.token(in: tag)!, content: "- \(tag)", sourceURL: "https://github.com/o/r/releases/tag/\(tag)")
        }
        let taplo = ["release-taplo-cli-0.10.0", "release-taplo-0.14.0", "release-taplo-cli-0.9.3", "release-even-better-toml-0.21.0"].map(release)
        XCTAssertEqual(ChangelogResolver.ownProductReleases(taplo, name: "taplo", preferCLI: true).map(\.version), ["0.10.0", "0.9.3"])
        let iperf = ["3.19", "3.18", "iperf-3.17"].map(release)
        XCTAssertEqual(ChangelogResolver.ownProductReleases(iperf, name: "iperf3").map(\.version), ["3.19", "3.18", "3.17"])
        let codex = ["rust-v0.166.0", "rust-v0.165.1"].map(release)
        XCTAssertEqual(ChangelogResolver.ownProductReleases(codex, name: "codex").map(\.version), ["0.166.0", "0.165.1"])
        let clients = ["desktop-v2026.10.1", "cli-v2026.10.0", "desktop-v2026.9.0", "browser-v2026.10.0"].map(release)
        XCTAssertEqual(
            ChangelogResolver.ownProductReleases(clients, name: "bitwarden").map(\.version), ["2026.10.1", "2026.9.0"],
            "the desktop app's releases, not the CLI's")
        XCTAssertEqual(ChangelogResolver.ownProductReleases(clients, name: "bitwarden", preferCLI: true).map(\.version), ["2026.10.0"])
        let tools = ["gopls/v0.17.0", "gopls/v0.16.2"].map(release)
        XCTAssertEqual(ChangelogResolver.ownProductReleases(tools, name: "goimports").map(\.version), [], "another product's releases aren't goimports'")
        XCTAssertTrue(ChangelogVersion.looselyMatches("26.1.5", "26.1.5.5384"))
        let bash = ["5.3", "5.2", "5.1"].map { ChangelogEntry(version: $0, content: "- x") }
        XCTAssertEqual(ChangelogVersion.installedIndex(in: bash, installed: "5.3.20"), 0, "a patch level of a release documented as a whole")
        let semver = ["1.3.0", "1.2.5", "1.2"].map { ChangelogEntry(version: $0, content: "- x") }
        XCTAssertNil(ChangelogVersion.installedIndex(in: semver, installed: "1.2.4"), "a project that documents patches doesn't get one guessed")
    }

    func testPointReleasesWrittenAsParagraphsAreEntries() {
        let entries = ChangelogDocument.entries(
            fromMarkdown:
                "## go1.27.0 (released 2026-08-19)\n\nMajor.\n\ngo1.27.2 (released 2026-10-07) includes security fixes.\n\ngo1.27.1 (released 2026-09-01) includes fixes.\n",
            sourceURL: nil)
        XCTAssertEqual(entries.map(\.version), ["1.27.2", "1.27.1", "1.27.0"])
        XCTAssertEqual(entries[0].date, ChangelogDocument.utcDate(year: 2026, month: 10, day: 7))
    }

    func testDatesWrittenAboveTheirVersionsBelongToThem() {
        let page =
            "<h1>Changelog</h1><p>26 October, 2026</p><p>5.0.2</p><ul><li>OCR fix</li></ul><p>18 September, 2026</p><p>5.0.1</p><ul><li>Minor fixes</li></ul>"
        let entries = ChangelogResolver.pageEntries(page, url: URL(string: "https://cleanshot.com/changelog")!)
        XCTAssertEqual(entries.map(\.version), ["5.0.2", "5.0.1"])
        XCTAssertEqual(entries[0].content, "- OCR fix")
        XCTAssertEqual(entries[1].date, ChangelogDocument.utcDate(year: 2026, month: 9, day: 18))
    }

    func testChangelogLinksStayInTheProductsOwnSection() {
        let html = #"<a href="/products/littlesnitch/releasenotes.html">Release Notes</a> <a href="/products/microsnitch/releasenotes.html">Release Notes</a>"#
        XCTAssertEqual(
            ChangelogResolver.changelogLinks(in: html, base: URL(string: "https://www.obdev.at/products/microsnitch/index.html")!).first?.path,
            "/products/microsnitch/releasenotes.html")
    }

    func testGitLabAndForgejoRepositoriesAreRecognized() {
        XCTAssertEqual(
            ChangelogResolver.Hints.forgeRepository(URL(string: "https://gitlab.gnome.org/GNOME/librsvg.git")!).map { "\($0.host)/\($0.path)" },
            "gitlab.gnome.org/GNOME/librsvg")
        XCTAssertEqual(
            ChangelogResolver.Hints.forgeRepository(URL(string: "https://gitlab.com/group/sub/project/-/releases")!).map(\.path), "group/sub/project")
        XCTAssertEqual(ChangelogResolver.Hints.forgeRepository(URL(string: "https://codeberg.org/deppes/Sift/src/branch/main")!).map(\.path), "deppes/Sift")
        XCTAssertNil(ChangelogResolver.Hints.forgeRepository(URL(string: "https://example.com/a/b")!))
    }

    func testAFeedChannelNamedStableIsTheDefaultChannel() {
        func item(_ channel: String?) -> SparkleAppcastItem {
            SparkleAppcastItem(
                version: "2", shortVersion: "2.0", channel: channel, minimumSystemVersion: nil, maximumSystemVersion: nil, releaseNotesHTML: nil,
                releaseNotesURL: nil)
        }
        XCTAssertTrue(item(nil).isDefaultChannel)
        XCTAssertTrue(item("stable").isDefaultChannel)
        XCTAssertFalse(item("beta").isDefaultChannel)
        XCTAssertEqual(SparkleAppcastParser.bestItem([item("stable")], systemVersion: "15.0")?.version, "2", "OrbStack labels every release stable")
    }

    func testHomebrewLivecheckBlocksNameTheUpdateEndpoint() {
        let cask =
            "cask \"docker-desktop\" do\n  arch arm: \"arm64\", intel: \"amd64\"\n\n  version \"4.97.0,244584\"\n  url \"https://desktop.docker.com/mac/main/#{arch}/#{version.csv.second}/Docker.dmg\"\n\n  livecheck do\n    url \"https://desktop.docker.com/mac/main/#{arch}/appcast.xml\"\n    strategy :sparkle\n  end\nend\n"
        let livecheck = HomebrewLivecheck(source: cask, version: "4.97.0,244584", downloadURL: nil, homepage: nil)
        XCTAssertEqual(livecheck?.url.absoluteString, "https://desktop.docker.com/mac/main/arm64/appcast.xml")
        XCTAssertEqual(livecheck?.strategy, .sparkle)
        XCTAssertNil(
            HomebrewLivecheck(
                source: "  livecheck do\n    url \"https://x.com/#{livecheck_arch}.xml\"\n  end\n", version: nil, downloadURL: nil, homepage: nil),
            "an unknown interpolation isn't guessed")
        let feed = UpdateFeedJSON.read(Data(#"{"version":"12.34.0","notes":"- Faster collections","pub_date":"2026-10-20T00:00:00Z"}"#.utf8))
        XCTAssertEqual(feed.entries.map(\.version), ["12.34.0"])
        XCTAssertEqual(
            UpdateFeedJSON.read(Data(#"{"productVersion":"1.144.0","notes":"https://code.visualstudio.com/updates/v1_144"}"#.utf8)).links.map(\.absoluteString),
            ["https://code.visualstudio.com/updates/v1_144"])
    }

    func testDiscoveredPagesRankTheProductsOwnReleaseNotesFirst() {
        let urls = [
            "https://docs.docker.com/engine/release-notes/", "https://docs.docker.com/desktop/release-notes/",
            "https://www.docker.com/blog/whats-new-in-docker-1-13/", "https://www.docker.com/ja-jp/blog/whats-new-in-docker-1-13/"
        ].map { URL(string: $0)! }
        let ranked = urls.map { ($0.absoluteString, ChangelogResolver.discoveryScore($0, name: "docker-desktop")) }.sorted { $0.1 > $1.1 }
        XCTAssertEqual(ranked.first?.0, "https://docs.docker.com/desktop/release-notes/")
        XCTAssertTrue(ranked.filter { $0.0.contains("blog") }.allSatisfy { $0.1 <= 0 })
        XCTAssertGreaterThan(
            ChangelogResolver.discoveryScore(URL(string: "https://slack.com/release-notes/mac")!, name: "slack"),
            ChangelogResolver.discoveryScore(URL(string: "https://slack.com/release-notes/windows")!, name: "slack"))
    }

    func testCodeBlocksOnAPageDontSwallowTheHeadingsAfterThem() {
        let html = "<h2>go1.27.0 (released 2026-08-19)</h2><p>Major release.</p><pre>go install x</pre><h2>go1.26.0 (released 2026-02-10)</h2><p>Older.</p>"
        let entries = ChangelogResolver.pageEntries(html, url: URL(string: "https://go.dev/doc/devel/release")!)
        XCTAssertEqual(entries.map(\.version), ["1.27.0", "1.26.0"])
        XCTAssertEqual(entries[0].date, ChangelogDocument.utcDate(year: 2026, month: 8, day: 19))
    }

    func testChangelogLinksPreferTheSameSiteAndReadUnquotedAttributes() {
        let html =
            #"<a href=/mac/istatmenus/versionhistory/>Version history</a> <a href="https://news.example.org/news/review">Review</a> <a href='/buy/'>Buy</a>"#
        XCTAssertEqual(
            ChangelogResolver.changelogLinks(in: html, base: URL(string: "https://bjango.com/mac/istatmenus/")!).map(\.absoluteString),
            ["https://bjango.com/mac/istatmenus/versionhistory/"])
    }

    func testPlaceholdersDontCountAsChangelogs() {
        XCTAssertTrue(ChangelogDocument.isPlaceholder("Please visit the Help Centre for the latest [release notes](https://affin.co/ReleaseNotesAffinity)."))
        XCTAssertTrue(ChangelogDocument.isPlaceholder("See https://example.com/changelog"))
        XCTAssertTrue(ChangelogDocument.isPlaceholder(""))
        XCTAssertFalse(ChangelogDocument.isPlaceholder("- Fixed a crash when opening large files.\n- Added dark mode."))
        XCTAssertFalse(ChangelogDocument.isPlaceholder("Bug fixes and performance improvements."))
    }

    func testPlainTextNewsFilesAreSplitAtTheirReleaseLines() {
        let gnu =
            "GNU coreutils NEWS\n\n* Noteworthy changes in release ?.? (????-??-??) [?]\n\n* Noteworthy changes in release 9.5 (2024-03-28) [stable]\n\n** Bug fixes\n\n  chmod -R now avoids a race.\n\n* Noteworthy changes in release 9.4 (2023-08-29) [stable]\n\n  Fixes.\n"
        let entries = ChangelogDocument.entries(fromMarkdown: gnu, sourceURL: nil)
        XCTAssertEqual(entries.map(\.version), ["9.5", "9.4"])
        XCTAssertEqual(entries[0].content, "### Bug fixes\n\nchmod -R now avoids a race.")
        XCTAssertEqual(
            ChangelogDocument.entries(fromMarkdown: "version <next>:\n- wip\n\nversion 7.1:\n- VVC decoder\n\nversion 7.0:\n- Old\n", sourceURL: nil).map(
                \.version), ["7.1", "7.0"])
        XCTAssertEqual(
            ChangelogDocument.entries(fromMarkdown: "CHANGES FROM 3.5a TO 3.6\n\n* New\n\nCHANGES FROM 3.5 TO 3.5a\n\n* Fix\n", sourceURL: nil).map(\.version),
            ["3.6", "3.5a"])
        XCTAssertEqual(ChangelogVersion.token(in: "go1.25.0 (released 2025-08-12)"), "1.25.0")
        XCTAssertTrue(ChangelogVersion.looselyMatches("7.3", "7.30"))
        XCTAssertFalse(ChangelogVersion.matches("7.3", "7.30"))
    }

    func testBBCodeBecomesMarkdown() {
        let bbcode =
            "[h2]Balance[/h2][list][*][p]Sniper damage up[/p][/*][*]Ninja [b]faster[/b][/list][img]{STEAM_CLAN_IMAGE}/x.png[/img][url=https://x]Read[/url]"
        XCTAssertEqual(ChangelogDocument.markdown(fromBBCode: bbcode), "## Balance\n\n- Sniper damage up\n\n- Ninja **faster**\nRead")
    }

    // MARK: Versions

    func testInstalledVersionsAreMatchedLikeTheirPackageManagersWriteThem() {
        XCTAssertEqual(ChangelogVersion.normalized("9.12_1"), "9.12")
        XCTAssertEqual(ChangelogVersion.normalized("158.0.1,2"), "158.0.1")
        XCTAssertEqual(ChangelogVersion.normalized("57.4 (12224)"), "57.4")
        XCTAssertEqual(ChangelogVersion.token(in: "Release v2.103.2 (2026-10-21)"), "2.103.2")
        XCTAssertEqual(ChangelogVersion.token(in: "Version 8"), "8")
        XCTAssertNil(ChangelogVersion.token(in: "2026-10-21"))
        XCTAssertTrue(ChangelogVersion.matches("v1.0", "1.0.0"))
    }

    func testNewEntriesAreThoseAboveTheInstalledVersion() {
        let entries = ["2.103.2", "2.103.1", "2.103.0", "2.102.0", "2.101.0"].map { ChangelogEntry(version: $0, content: "- change") }
        let changelog = Changelog(
            selector: "formula:gh", name: "gh", installedVersion: "2.102.0", availableVersion: "2.103.2", source: "GitHub releases (cli/cli)", sourceURL: nil,
            entries: entries, fetchedAt: .now)
        XCTAssertEqual(changelog.newEntries.map(\.version), ["2.103.2", "2.103.1", "2.103.0"])
        XCTAssertEqual(changelog.installedEntry?.version, "2.102.0")
        // A rebuild has no entry of its own; newer entries still compare newer.
        let rebuilt = Changelog(
            selector: "formula:gh", name: "gh", installedVersion: "2.102.5_1", availableVersion: nil, source: "", sourceURL: nil, entries: entries,
            fetchedAt: .now)
        XCTAssertEqual(rebuilt.newEntries.map(\.version), ["2.103.2", "2.103.1", "2.103.0"])
        let rendered = ChangelogRenderer.humanReadable(changelog)
        XCTAssertTrue(rendered.hasPrefix("gh  2.102.0 -> 2.103.2  ·  3 new versions"))
        XCTAssertTrue(rendered.contains("2.102.0  installed"))
        XCTAssertTrue(rendered.contains("1 older version · sift changelog formula:gh --all"))
        XCTAssertFalse(rendered.contains("2.101.0"))
    }

    func testPlaceholderNotesAreNeverShown() {
        let changelog = Changelog(
            selector: "app:com.example.app", name: "Example", installedVersion: "3.2.3", availableVersion: "3.3.3", source: "the app's update feed",
            sourceURL: nil, entries: [ChangelogEntry(version: "3.3.3", content: "Please visit the Help Centre for the latest release notes.")],
            fetchedAt: .now)
        let rendered = ChangelogRenderer.humanReadable(changelog)
        XCTAssertFalse(rendered.contains("Help Centre"))
        XCTAssertTrue(rendered.contains("(no details given)"))
    }

    func testBuildNumberedPagesAreReadAndPlaceTheInstalledBuild() {
        // VirtualDJ's log: bold "BUILD n" lines with a date, no headings; the app's version is 8.5.<build>.
        let html = """
            <html><body><b>BUILD 9729</b> (2026-10-22)<br><br><b> <br>(now with Apple Music)<br><br></b>- add Apple Music integration<br><br><hr><br>\
            <b>BUILD 9644</b> (2026-09-21)<br><br>-Shoutout AI<br>-Spotify support<br><br><hr><br>\
            <b>BUILD 9307</b> (2026-04-28)<br><br>-fix stems on older Macs<br><br><hr><br>\
            <b>BUILD 9295</b> (2026-04-19)<br><br>-BPM editor changes<br></body></html>
            """
        let entries = ChangelogResolver.pageEntries(html, url: URL(string: "https://virtualdj.com/products/virtualdj/changelog.html")!)
        XCTAssertEqual(entries.map(\.version), ["9729", "9644", "9307", "9295"])
        XCTAssertEqual(entries[1].date, ChangelogDocument.utcDate(year: 2026, month: 9, day: 21))
        XCTAssertTrue(entries[1].content.contains("Spotify support"))
        XCTAssertEqual(ChangelogVersion.installedIndex(in: entries, installed: "8.5.9307"), 2, "the build is the version's last part")
    }

    func testAccordionReleasesHeadedByVersionAndDateAreRead() {
        // Avior's changelog: each release a <details> whose <summary> holds only its version and date.
        func release(_ version: String, _ date: String, _ note: String) -> String {
            "<details class=\"release\"><summary class=\"release__summary\"><div class=\"release__header-content\"><span class=\"release__version\">v\(version)</span> "
                + "<span class=\"release__date\">\(date)</span></div><div class=\"release__toggle-icon\"><svg><path d=\"M1\"/></svg></div></summary>"
                + "<div class=\"release__notes\"><ul><li>\(note)</li></ul></div></details>"
        }
        let html =
            "<html><body><h2>Changelog</h2>" + release("1.52.0", "2026-10-22", "Faster sync") + release("1.47.0", "2026-06-11", "New widgets")
            + release("1.46.0", "2026-05-02", "Bug fixes") + "</body></html>"
        let entries = ChangelogResolver.pageEntries(html, url: URL(string: "https://aviorapp.com/changelog")!)
        XCTAssertEqual(entries.map(\.version), ["1.52.0", "1.47.0", "1.46.0"])
        XCTAssertEqual(entries[0].content, "- Faster sync")
        XCTAssertEqual(entries[1].date, ChangelogDocument.utcDate(year: 2026, month: 6, day: 11))
    }

    func testAHomepageWithoutTheInstalledVersionGivesWayToItsLinkedChangelog() throws {
        let database = try Database(url: url)
        MetadataURLProtocol.handler = { request in
            switch request.url!.absoluteString {
            case "https://example.com/onyx.html":
                // The newest version for each macOS, and a link to the release history.
                let page =
                    "<html><body><h2>macOS 26: 5.1.2</h2><p>x</p><h2>macOS 15: 5.0.6</h2><p>x</p><h2>macOS 14: 4.8.5</h2><p>x</p>"
                    + "<a href=\"onyx_release.html\">Release notes</a></body></html>"
                return (200, Data(page.utf8), [:])
            case "https://example.com/onyx_release.html":
                return (
                    200,
                    Data(
                        "<html><body><h3>5.1.2</h3><ul><li>Fix</li></ul><h3>5.1.1</h3><ul><li>Icons</li></ul><h3>5.1.0</h3><ul><li>New</li></ul></body></html>"
                            .utf8), [:]
                )
            default:
                return (404, nil, [:])
            }
        }
        let entries = try ChangelogResolver(client: mockedClient(database), environment: [:]).page(
            URL(string: "https://example.com/onyx.html")!, name: "OnyX", installed: "5.1.1")
        XCTAssertEqual(entries.map(\.version), ["5.1.2", "5.1.1", "5.1.0"])
    }

    func testTagsPrefixedWithTheRepositorysOwnNameAreItsReleases() {
        let tagged = ["23.1.4", "23.1.3"].map {
            ChangelogEntry(version: $0, content: "- change", sourceURL: "https://github.com/llvm/llvm-project/releases/tag/llvmorg-\($0)")
        }
        XCTAssertEqual(ChangelogResolver.ownProductReleases(tagged, name: "clang-format", repository: "llvm/llvm-project").count, 2)
        XCTAssertEqual(ChangelogResolver.ownProductReleases(tagged, name: "clang-format").count, 0, "without the repository, another product's prefix")
    }

    func testABuildNumberIsAVersionOnlyWhenItLeads() {
        XCTAssertEqual(ChangelogVersion.token(in: "BUILD 9644 (2026-09-21)"), "9644")
        XCTAssertEqual(ChangelogVersion.token(in: "9644"), "9644")
        XCTAssertEqual(ChangelogVersion.token(in: "Version 8"), "8")
        XCTAssertNil(ChangelogVersion.token(in: "GIMP on MS Store now requires Windows Build 20348"), "another product's build")
        XCTAssertNil(ChangelogVersion.token(in: "2026"), "a year heading")
        XCTAssertEqual(ChangelogVersion.token(in: "usbutils 020"), "020", "a zero-padded release number")
        XCTAssertNil(ChangelogVersion.token(in: "SPDX-License-Identifier: GPL-2.0-only"), "a license's version")
        XCTAssertEqual(ChangelogVersion.token(in: "Release 3.1 (GPL-2.0)"), "3.1")
    }

    func testABetaOfTheNextMajorAcceptsThePreviousMajorsNotes() {
        let notes = ["6.5", "6.4.1", "6.4"].map { ChangelogEntry(version: $0, content: "- change") }
        XCTAssertTrue(ChangelogVersion.sameLine(notes, installed: "7.0 beta"))
        XCTAssertFalse(ChangelogVersion.sameLine(notes, installed: "7.0"), "a release of 7 isn't documented by 6's notes")
        XCTAssertFalse(ChangelogVersion.sameLine(notes, installed: "8.0 beta"), "only the major just before")
    }

    func testCopyrightHolderIsReadAsAGitHubAccount() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "sift-copyright-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func holder(_ line: String) throws -> String? {
            let app = root.appending(path: "\(UUID().uuidString).app")
            try makeApplication(at: app, metadata: ["CFBundleIdentifier": "com.example.app", "NSHumanReadableCopyright": line])
            return ChangelogResolver.copyrightHolder(bundlePath: app.path)
        }
        XCTAssertEqual(try holder("Copyright © 2024 Lennard Kittner. All rights reserved."), "LennardKittner")
        XCTAssertEqual(try holder("© 2019-2026 Acme"), "Acme")
        XCTAssertNil(try holder("Made with love by the whole team at a small studio"), "a sentence, not a name")
    }

    func testKnownReleaseNotesPagesMatchACaskOrAnApp() {
        func item(_ kind: CatalogKind, _ name: String, bundle: String? = nil) -> CatalogItem {
            CatalogItem(
                selector: "\(kind):\(name)", aliases: [], kind: kind, name: name, fullName: name, installedVersion: "1.0", availableVersion: nil, active: true,
                bundleIdentifier: bundle, path: nil, prefix: nil, tap: nil, ownership: nil, autoUpdates: false, observedAt: .now, updateSource: nil)
        }
        let office = ChangelogResolver.Source.releaseNotes(URL(string: "https://learn.microsoft.com/en-us/officeupdates/release-notes-office-for-mac")!)
        XCTAssertEqual(ChangelogResolver.knownSources(for: item(.homebrewCask, "microsoft-word")), [office])
        XCTAssertEqual(ChangelogResolver.knownSources(for: item(.nativeApp, "Microsoft Word", bundle: "com.microsoft.Word")), [office])
        XCTAssertEqual(ChangelogResolver.knownSources(for: item(.homebrewFormula, "microsoft-word")), [], "only casks and apps")
    }

    func testResultsFromAnotherReleaseLineAndThinOnesAreCombined() {
        let other = ["0.1.71", "0.1.70"].map { ChangelogEntry(version: $0, content: "- x") }
        XCTAssertFalse(ChangelogVersion.sameLine(other, installed: "4.4212.0"), "0.1.x is another product's line")
        XCTAssertTrue(ChangelogVersion.sameLine(other + [ChangelogEntry(version: "4.4000.0", content: "- y")], installed: "4.4212.0"))
        XCTAssertTrue(ChangelogVersion.sameLine([ChangelogEntry(version: "2026.10.22", content: "- x")], installed: "3.27.22"), "dated releases")
        let feed = ChangelogResolver.Candidate(
            source: .sparkle(URL(string: "https://example.com/appcast.xml")!, padding: false), entries: [ChangelogEntry(version: "2.9.0", content: "- New")],
            covers: true, sameLine: true, thin: true)
        let releases = ChangelogResolver.Candidate(
            source: .githubReleases(GitHubRepository(owner: "o", name: "r")),
            entries: ["2.8.0", "2.7.0", "2.6.0"].map { ChangelogEntry(version: $0, content: "- Release \($0)") }, covers: true, sameLine: true, thin: false)
        guard case let .resolved(source, _, _, entries) = ChangelogResolver.combine(feed, releases) else { return XCTFail("expected a changelog") }
        XCTAssertEqual(source, "GitHub releases (o/r) and the app's update feed")
        XCTAssertEqual(entries.map(\.version), ["2.9.0", "2.8.0", "2.7.0", "2.6.0"])
        let wrong = ChangelogResolver.Candidate(
            source: .page(URL(string: "https://example.com/changelog")!), entries: other, covers: false, sameLine: false, thin: false)
        guard case let .resolved(_, _, _, kept) = ChangelogResolver.combine(wrong, feed) else { return XCTFail("expected a changelog") }
        XCTAssertEqual(kept.map(\.version), ["2.9.0"], "another product's versions aren't merged in")
    }

    func testAFeedOfUnversionedPostsReadsAsADatedLog() {
        let day = { (d: Int) in ChangelogDocument.utcDate(year: 2026, month: 10, day: d)!.addingTimeInterval(3600) }
        let posts = [
            ChangelogEntry(version: "Agents, rebuilt", date: day(29), content: "- Faster agents"),
            ChangelogEntry(version: "Model controls", date: day(29), content: "- Pick models"),
            ChangelogEntry(version: "Suggest edits", date: day(20), content: "- Edits"),
            ChangelogEntry(version: "Developer Portal", date: day(12), content: "- Sidebar")
        ]
        let log = ChangelogFeeds.datedEntries(posts)
        XCTAssertEqual(log.map(\.version), ["2026-10-29", "2026-10-20", "2026-10-12"])
        XCTAssertEqual(log[0].content, "### Agents, rebuilt\n\n- Faster agents\n\n### Model controls\n\n- Pick models")
        XCTAssertEqual(log[1].title, "Suggest edits")
        XCTAssertEqual(
            ChangelogFeeds.datedEntries(posts.map { ChangelogEntry(version: $0.version, content: $0.content) }).count, 0, "undated posts aren't a log")
    }

    func testDatedBoldAndBuildStampedReleaseNotes() {
        let claude =
            "# Release notes\n\n## October 2026\n\n### October 21, 2026\n\n- Faster startup\n\n### October 7, 2026\n\n- Projects\n\n### September 28, 2026\n\n- Fixes"
        XCTAssertEqual(ChangelogDocument.entries(fromMarkdown: claude, sourceURL: nil).map(\.version), ["2026-10-21", "2026-10-07", "2026-09-28"])
        let cyberduck = HTMLMarkdown.convert(
            "<p><a href=\"x\"><strong>Version 9.5.4</strong></a></p><ul><li>Feature A</li></ul><p><strong>Version 9.5.3</strong></p><ul><li>Bugfix B</li></ul>")
        XCTAssertEqual(ChangelogDocument.entries(fromMarkdown: cyberduck, sourceURL: nil).map(\.version), ["9.5.4", "9.5.3"])
        let keka = HTMLMarkdown.convert(
            "<h4><a href=\"#v1.6.8\">Changes in version 1.6.8</a><time datetime=\"2026-09-24\">2026-09-24</time></h4><ul><li>Fix</li></ul>")
        XCTAssertEqual(ChangelogDocument.entries(fromMarkdown: keka, sourceURL: nil).map(\.version), ["1.6.8"])
        let office = [
            ChangelogEntry(version: "16.114.3", title: "Build 26102720", content: "- Fix"),
            ChangelogEntry(version: "16.114.2", title: "Build 26102345", content: "- Fix")
        ]
        XCTAssertEqual(ChangelogVersion.installedIndex(in: office, installed: "16.114.26102345"), 1)
        XCTAssertEqual(ChangelogVersion.normalized("py314_26.9.4-0"), "26.9.4")
        XCTAssertEqual(ChangelogVersion.normalized("0.2026.10.21.08.25.stable_02"), "0.2026.10.21.08.25")
        XCTAssertEqual(ChangelogVersion.installedIndex(in: ["2.10", "2.9"].map { ChangelogEntry(version: $0, content: "- x") }, installed: "2.10.1.0"), 0)
        XCTAssertTrue(ChangelogVersion.looselyMatches("1.24", "1.24b"))
        let gemini = ["2026.10.13", "2026.09.30"].map { ChangelogEntry(version: $0, content: "- x") }
        XCTAssertTrue(ChangelogVersion.isCalendarDated(gemini, installed: "1.135.1"))
        XCTAssertFalse(ChangelogVersion.isCalendarDated(gemini, installed: "2026.09.30"), "a calendar-versioned project's own versions")
        XCTAssertEqual(
            ChangelogDocument.entries(fromMarkdown: "# Ansible 14 Release Notes\n\n## v14\\.5\\.0\n\n- a\n\n## v14\\.4\\.0\n\n- b", sourceURL: nil).map(
                \.version), ["14.5.0", "14.4.0"])
        XCTAssertEqual(
            ChangelogDocument.entries(
                fromMarkdown: "# Docker Engine version 29 release notes\n\n## 29.9.2\n\n- a\n\n## 29.9.1\n\n- b\n\n## 29.9.0\n\n- c", sourceURL: nil
            ).map(\.version), ["29.9.2", "29.9.1", "29.9.0"], "the page title isn't an entry")
        XCTAssertEqual(
            ChangelogResolver.withoutDayEntries([ChangelogEntry(version: "2026-10-28", content: "- news"), ChangelogEntry(version: "17.11", content: "- fix")])
                .map(\.version), ["17.11"])
        let hub = #"<a href="/changelog/bionic-v1.1.10">Bionic</a><a href="/changelog/lmstudio">LM Studio</a>"#
        XCTAssertEqual(
            ChangelogResolver.productSection(in: hub, base: URL(string: "https://lmstudio.ai/changelog")!, name: "lm-studio")?.absoluteString,
            "https://lmstudio.ai/changelog/lmstudio")
    }

    func testADatedLogCountsWhatCameAfterTheInstall() {
        let day = { (d: Int) in ChangelogDocument.utcDate(year: 2026, month: 10, day: d)! }
        let entries =
            [21, 7].map { ChangelogEntry(version: "2026-10-\(String(format: "%02d", $0))", date: day($0), content: "- x") } + [
                ChangelogEntry(version: "2026-09-28", date: ChangelogDocument.utcDate(year: 2026, month: 9, day: 28), content: "- y")
            ]
        var changelog = Changelog(
            selector: "cask:claude", name: "Claude", installedVersion: "4.4212.0", availableVersion: nil, source: "support.claude.com", sourceURL: nil,
            entries: entries, fetchedAt: .now)
        XCTAssertTrue(changelog.isDatedLog)
        XCTAssertEqual(changelog.newEntries.count, 0, "no install date, nothing to compare")
        changelog.installedAt = day(5)
        XCTAssertEqual(changelog.newEntries.map(\.version), ["2026-10-21", "2026-10-07"])
        XCTAssertNil(changelog.installedEntry)
    }

    // MARK: Resolving

    func testGitHubReleasesAreTheChangelogAndPagesFollowUntilShort() throws {
        let database = try Database(url: url)
        var requested: [String] = []
        MetadataURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            requested.append(url)
            if url.hasPrefix("https://api.github.com/repos/cli/cli/releases") {
                let releases: [[String: Any]] = [
                    [
                        "tag_name": "v2.103.2", "name": "GitHub CLI 2.103.2",
                        "body": "## What's Changed\n- Fix attach\n\n**Full Changelog**: https://github.com/cli/cli/compare/v2.103.1...v2.103.2",
                        "published_at": "2026-10-23T10:00:00Z", "html_url": "https://github.com/cli/cli/releases/tag/v2.103.2"
                    ],
                    ["tag_name": "v2.104.0-rc1", "prerelease": true, "body": "- Preview"],
                    ["tag_name": "v2.103.1", "name": "Christmas", "body": "- Hints", "published_at": "2026-10-20T10:00:00Z"]
                ]
                return (200, try! JSONSerialization.data(withJSONObject: releases), [:])
            }
            return (404, nil, [:])
        }
        let resolver = ChangelogResolver(client: mockedClient(database), environment: [:])
        let item = homebrewItem("gh", installed: "2.103.1")
        guard
            case let .resolved(source, sourceURL, _, entries) = resolver.resolve(
                ChangelogSubject(item: item, homebrewSourceURL: "https://github.com/cli/cli/archive/refs/tags/v2.103.1.tar.gz"))
        else { return XCTFail("expected a changelog") }
        XCTAssertEqual(source, "GitHub releases (cli/cli)")
        XCTAssertEqual(sourceURL, "https://github.com/cli/cli/releases")
        XCTAssertEqual(entries.map(\.version), ["2.103.2", "2.103.1"])
        XCTAssertEqual(entries[0].content, "## What's Changed\n- Fix attach")
        XCTAssertNil(entries[0].title)
        XCTAssertEqual(entries[1].title, "Christmas")
        XCTAssertEqual(requested.filter { $0.contains("api.github.com/repos/cli/cli/releases") }.count, 1, "a short page is the last one")
    }

    func testWithATokenReleasesComeFromGraphQL() throws {
        let database = try Database(url: url)
        var requested: [String] = []
        MetadataURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            requested.append("\(request.httpMethod ?? "GET") \(url)")
            guard url == "https://api.github.com/graphql" else { return (404, nil, [:]) }
            let nodes: [[String: Any]] = [
                [
                    "tagName": "v2.103.2", "name": "GitHub CLI 2.103.2", "description": "- Fix attach", "publishedAt": "2026-10-23T10:00:00Z",
                    "url": "https://github.com/cli/cli/releases/tag/v2.103.2", "isDraft": false, "isPrerelease": false
                ],
                [
                    "tagName": "v2.104.0-rc1", "name": NSNull(), "description": "- Preview", "publishedAt": NSNull(), "url": "https://x", "isDraft": false,
                    "isPrerelease": true
                ],
                [
                    "tagName": "v2.103.1", "name": "Christmas", "description": "- Hints", "publishedAt": "2026-10-20T10:00:00Z",
                    "url": "https://github.com/cli/cli/releases/tag/v2.103.1", "isDraft": false, "isPrerelease": false
                ]
            ]
            let page: [String: Any] = ["data": ["repository": ["releases": ["pageInfo": ["hasNextPage": false], "nodes": nodes]]]]
            return (200, try! JSONSerialization.data(withJSONObject: page), [:])
        }
        let client = MetadataHTTPClient(database: database, configuration: mockedConfiguration(), environment: ["GITHUB_TOKEN": "test-token"])
        guard
            case let .resolved(_, _, _, entries) = ChangelogResolver(client: client, environment: [:]).resolve(
                ChangelogSubject(
                    item: homebrewItem("gh", installed: "2.103.1"), homebrewSourceURL: "https://github.com/cli/cli/archive/refs/tags/v2.103.1.tar.gz"))
        else { return XCTFail("expected a changelog") }
        XCTAssertEqual(entries.map(\.version), ["2.103.2", "2.103.1"])
        XCTAssertEqual(entries[1].title, "Christmas")
        XCTAssertEqual(entries[0].sourceURL, "https://github.com/cli/cli/releases/tag/v2.103.2")
        XCTAssertEqual(requested.filter { $0.contains("/releases?") }, [], "no REST list with all its assets")
        XCTAssertTrue(requested.contains("POST https://api.github.com/graphql"))
    }

    func testAPlaceholderFeedFollowsTheLinkInsideItsDescription() throws {
        let database = try Database(url: url)
        MetadataURLProtocol.handler = { request in
            switch request.url!.absoluteString {
            case "https://updates.example.com/appcast.xml":
                let feed = """
                    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
                    <item><pubDate>Tue, 20 Oct 2026 10:00:00 +0000</pubDate><description><![CDATA[Please visit the Help Centre for the latest <a href="https://help.example.com/notes">release notes</a>.]]></description><enclosure sparkle:version="40" sparkle:shortVersionString="3.3.1" url="https://x/a.zip"/></item>
                    </channel></rss>
                    """
                return (200, Data(feed.utf8), [:])
            case "https://help.example.com/notes":
                return (200, Data("<html><body><h2>3.3.1</h2><ul><li>Faster export</li></ul><h2>3.3.0</h2><ul><li>Layers</li></ul></body></html>".utf8), [:])
            default:
                return (404, nil, [:])
            }
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "sift-changelog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: "Example.app")
        try makeApplication(
            at: app,
            metadata: [
                "CFBundleIdentifier": "com.example.app", "CFBundleName": "Example", "CFBundleShortVersionString": "3.3.0", "CFBundleVersion": "39",
                "SUFeedURL": "https://updates.example.com/appcast.xml"
            ])
        let item = CatalogItem(
            selector: "app:com.example.app", aliases: ["Example"], kind: .nativeApp, name: "Example", fullName: nil, installedVersion: "3.3.0",
            availableVersion: "3.3.1", active: true, bundleIdentifier: "com.example.app", path: app.path, prefix: nil, tap: nil, ownership: nil,
            autoUpdates: false, observedAt: .now, updateSource: "sparkle")
        let resolution = ChangelogResolver(client: mockedClient(database), homeDirectory: root.path, environment: [:]).resolve(ChangelogSubject(item: item))
        guard case let .resolved(source, _, _, entries) = resolution else { return XCTFail("expected a changelog, got \(resolution)") }
        XCTAssertEqual(source, "the app's update feed")
        XCTAssertEqual(entries.map(\.version), ["3.3.1", "3.3.0"], "the linked page's older sections fill in the history")
        XCTAssertEqual(entries.first?.content, "- Faster export")
        XCTAssertEqual(entries.first?.sourceURL, "https://help.example.com/notes")
    }

    func testFeedItemsLinkingAPageEachKeepTheirOwnNotes() throws {
        let database = try Database(url: url)
        let versions = ["3.4.0", "3.3.1", "3.3.0", "3.2.0"]
        MetadataURLProtocol.handler = { request in
            let address = request.url!.absoluteString
            if address == "https://updates.example.com/appcast.xml" {
                let items = versions.enumerated().map { index, version in
                    """
                    <item><pubDate>Tue, 20 Oct 2026 10:00:00 +0000</pubDate><sparkle:releaseNotesLink>https://updates.example.com/notes-\(version).html</sparkle:releaseNotesLink><enclosure sparkle:version="\(40 - index)" sparkle:shortVersionString="\(version)" url="https://x/a.zip"/></item>
                    """
                }
                let feed = "<rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel>\(items.joined())</channel></rss>"
                return (200, Data(feed.utf8), [:])
            }
            if let version = versions.first(where: { address == "https://updates.example.com/notes-\($0).html" }) {
                return (200, Data("<html><body><h2>\(version)</h2><ul><li>Changes in \(version)</li></ul></body></html>".utf8), [:])
            }
            return (404, nil, [:])
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "sift-changelog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: "Example.app")
        try makeApplication(
            at: app,
            metadata: [
                "CFBundleIdentifier": "com.example.app", "CFBundleName": "Example", "CFBundleShortVersionString": "3.3.0", "CFBundleVersion": "38",
                "SUFeedURL": "https://updates.example.com/appcast.xml"
            ])
        let item = CatalogItem(
            selector: "app:com.example.app", aliases: ["Example"], kind: .nativeApp, name: "Example", fullName: nil, installedVersion: "3.3.0",
            availableVersion: "3.4.0", active: true, bundleIdentifier: "com.example.app", path: app.path, prefix: nil, tap: nil, ownership: nil,
            autoUpdates: false, observedAt: .now, updateSource: "sparkle")
        let resolution = ChangelogResolver(client: mockedClient(database), homeDirectory: root.path, environment: [:]).resolve(ChangelogSubject(item: item))
        guard case let .resolved(_, _, _, entries) = resolution else { return XCTFail("expected a changelog, got \(resolution)") }
        XCTAssertEqual(entries.map(\.version), versions)
        XCTAssertEqual(entries.map(\.content), versions.map { "- Changes in \($0)" }, "each item reads its own page, read ahead or not")
        XCTAssertEqual(entries.map(\.sourceURL), versions.map { "https://updates.example.com/notes-\($0).html" })
    }

    func testGenericWordsDoNotMakeALinkAChangelog() {
        let html = """
            <a href="https://news.ycombinator.com/item?id=1">Hacker News</a>
            <a href="https://docs.example.com/clipboard">Browse clipboard history with previews</a>
            <a href="https://example.com/history">Version history</a>
            <a href="https://help.vendor.net/notes">Release notes</a>
            <a href="https://example.com/releases/Example.zip">Download</a>
            """
        let links = ChangelogResolver.changelogLinks(in: html, base: URL(string: "https://example.com/")!).map(\.absoluteString)
        XCTAssertEqual(links, ["https://example.com/history", "https://help.vendor.net/notes"])
    }

    func testDiscoveryDropsGuessedAddressesThatAnswerWithTheHomepage() throws {
        let database = try Database(url: url)
        let homepage = Data("<html><body><h1>Example</h1><p>The best app.</p></body></html>".utf8)
        MetadataURLProtocol.handler = { request in
            let url = request.url!
            guard url.host == "example.com", !url.path.hasSuffix(".txt"), !url.path.hasSuffix(".xml") else { return (404, nil, [:]) }
            if url.path == "/releases" { return (200, Data("<html><body><h2>2.0</h2><p>New</p></body></html>".utf8), [:]) }
            return (200, homepage, [:])
        }
        let resolver = ChangelogResolver(client: mockedClient(database), environment: [:])
        let pages = resolver.discoverChangelogPages(near: URL(string: "https://example.com/")!, name: "Example")
        XCTAssertEqual(pages.map(\.absoluteString), ["https://example.com/releases"], "every other address is the homepage again")
    }

    func testDiscoveryResolvesRelativeSitemapsAndKeepsPagesOnVendorSite() throws {
        let database = try Database(url: url)
        MetadataURLProtocol.handler = { request in
            switch request.url?.absoluteString {
            case "https://example.com/robots.txt":
                return (200, Data("Sitemap: /maps/index.xml\n".utf8), [:])
            case "https://example.com/maps/index.xml":
                return (200, Data("<sitemapindex><loc>pages.xml</loc></sitemapindex>".utf8), [:])
            case "https://example.com/maps/pages.xml":
                return (
                    200,
                    Data(
                        """
                        <urlset>
                        <loc>../notes/release-notes</loc>
                        <loc>https://unrelated.example.net/release-notes</loc>
                        </urlset>
                        """.utf8), [:]
                )
            default:
                return (404, nil, [:])
            }
        }
        let resolver = ChangelogResolver(client: mockedClient(database), environment: [:])
        let pages = resolver.discoverChangelogPages(near: URL(string: "https://example.com/")!, name: "Example")
        XCTAssertEqual(pages.map(\.absoluteString), ["https://example.com/notes/release-notes"])
    }

    func testDiscoveryBoundsGuessedWebPageRequests() throws {
        let database = try Database(url: url)
        let lock = NSLock()
        var guesses = Set<String>()
        MetadataURLProtocol.handler = { request in
            let url = request.url!
            if url.path != "/", !url.path.hasSuffix(".txt"), !url.path.hasSuffix(".xml") {
                lock.withLock { _ = guesses.insert(url.absoluteString) }
            }
            return (404, nil, [:])
        }
        let resolver = ChangelogResolver(client: mockedClient(database), environment: [:])
        _ = resolver.discoverChangelogPages(near: URL(string: "https://example.com/")!, name: "Example")
        XCTAssertLessThanOrEqual(lock.withLock { guesses.count }, ChangelogResolver.maximumDiscoveryProbes)
    }

    func testServiceCachesAndFallsBackToTheLastGoodCopy() throws {
        let database = try Database(url: url)
        let package = HomebrewPackage(
            prefix: "/nonexistent-prefix", kind: .formula, name: "gh", fullName: "gh", tap: "homebrew/core", ownership: .explicitlyRequested,
            installedVersion: "2.0.0", sourceURL: "https://github.com/cli/cli/archive/refs/tags/v2.0.0.tar.gz", artifactPaths: [], autoUpdates: false)
        _ = try database.applyRefresh(
            refreshInput(
                at: Date(timeIntervalSince1970: 1_000),
                homebrewInventory: HomebrewInventory(prefixes: [
                    HomebrewPrefixInventory(prefix: package.prefix, packages: [package], complete: true, warnings: [])
                ]), targetResults: [HomebrewPackageKey(package): .unsupported("none")]))
        var fail = false
        var githubRequests = 0
        MetadataURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("github") { githubRequests += 1 }
            if fail { return (503, nil, [:]) }
            guard url.hasPrefix("https://api.github.com/repos/cli/cli/releases") else { return (404, nil, [:]) }
            return (200, try! JSONSerialization.data(withJSONObject: [["tag_name": "v2.0.0", "body": "- Big"]]), [:])
        }
        let clock = Date(timeIntervalSince1970: 1_000_000)
        var current = clock
        let service = ChangelogService(
            database: database,
            resolver: ChangelogResolver(
                client: MetadataHTTPClient(database: database, configuration: mockedConfiguration(), environment: [:], now: { current }), environment: [:]))
        let item = try XCTUnwrap(database.catalogItems().first { $0.name == "gh" })

        guard case let .changelog(fetched) = try service.changelog(for: item, now: clock) else { return XCTFail("expected a changelog") }
        XCTAssertEqual(fetched.entries.map(\.version), ["2.0.0"])
        let afterFirst = githubRequests

        guard case .changelog = try service.changelog(for: item, now: clock.addingTimeInterval(60)) else { return XCTFail() }
        XCTAssertEqual(githubRequests, afterFirst, "a fresh copy is reused")

        fail = true
        current = clock.addingTimeInterval(7 * 60 * 60)
        guard case let .changelog(stale) = try service.changelog(for: item, refetch: true, now: clock.addingTimeInterval(7 * 60 * 60)) else {
            return XCTFail("the last good copy should be shown")
        }
        XCTAssertEqual(stale.entries.map(\.version), ["2.0.0"])
        XCTAssertNotNil(stale.staleReason)
        XCTAssertEqual(try ChangelogService.cached(for: item, database: database)?.source, "GitHub releases (cli/cli)")
        XCTAssertEqual(try database.changelogState(selector: item.selector)?.sourceKind, "github-releases")
    }

    func testPrefetchReusesFreshPartialChangelogUntilTheTargetChanges() throws {
        let database = try Database(url: url)
        let package = HomebrewPackage(
            prefix: "/nonexistent-prefix", kind: .formula, name: "gh", fullName: "gh", tap: "homebrew/core", ownership: .explicitlyRequested,
            installedVersion: "1.0", sourceURL: "https://github.com/cli/cli/archive/refs/tags/v1.0.tar.gz", artifactPaths: [], autoUpdates: false)
        func refresh(target: String, at time: TimeInterval) throws {
            _ = try database.applyRefresh(
                refreshInput(
                    at: Date(timeIntervalSince1970: time),
                    homebrewInventory: HomebrewInventory(prefixes: [
                        HomebrewPrefixInventory(prefix: package.prefix, packages: [package], complete: true, warnings: [])
                    ]), targetResults: [HomebrewPackageKey(package): .resolved(HomebrewTarget(version: target, sourceURL: package.sourceURL))]))
        }
        try refresh(target: "2.0", at: 1_000)
        let item = try XCTUnwrap(database.catalogItems().first { $0.name == "gh" })
        let checked = ChangelogService.checkedVersions(for: item)
        try database.storeChangelog(
            selector: item.selector, source: "GitHub releases (cli/cli)", sourceURL: "https://github.com/cli/cli/releases",
            sourceKind: "github-releases", entries: [ChangelogEntry(version: "2.0", content: "- New, but no 1.0 history")],
            fetchedAt: Date(timeIntervalSince1970: 1_010), checkedVersions: checked)
        let state = try XCTUnwrap(database.changelogState(selector: item.selector))
        XCTAssertEqual(state.checkedVersions, checked)
        var requests = 0
        MetadataURLProtocol.handler = { request in
            requests += 1
            guard request.url?.absoluteString.hasPrefix("https://api.github.com/repos/cli/cli/releases") == true else { return (404, nil, [:]) }
            let releases = [
                ["tag_name": "v3.0", "body": "- Third"], ["tag_name": "v2.0", "body": "- Second"],
                ["tag_name": "v1.0", "body": "- First"]
            ]
            return (200, try! JSONSerialization.data(withJSONObject: releases), [:])
        }
        let service = ChangelogService(
            database: database, resolver: ChangelogResolver(client: mockedClient(database), environment: [:]))
        XCTAssertEqual(try service.prefetch(now: Date(timeIntervalSince1970: 1_020)), 0)
        XCTAssertEqual(requests, 0, "an uncovered version was already checked recently")

        try refresh(target: "3.0", at: 1_030)
        XCTAssertEqual(try service.prefetch(now: Date(timeIntervalSince1970: 1_040)), 1)
        XCTAssertGreaterThan(requests, 0, "a new target must not be hidden by the prior cache decision")
        let updated = try XCTUnwrap(database.catalogItems().first { $0.name == "gh" })
        XCTAssertEqual(try database.changelogState(selector: item.selector)?.checkedVersions, ChangelogService.checkedVersions(for: updated))
    }

    func testCancelledPrefetchDoesNotStartLookupsOrChangeTheCache() throws {
        let database = try Database(url: url)
        let package = HomebrewPackage(
            prefix: "/nonexistent-prefix", kind: .formula, name: "gh", fullName: "gh", tap: "homebrew/core", ownership: .explicitlyRequested,
            installedVersion: "1.0", sourceURL: "https://github.com/cli/cli", artifactPaths: [], autoUpdates: false)
        _ = try database.applyRefresh(
            refreshInput(
                at: Date(timeIntervalSince1970: 1_000),
                homebrewInventory: HomebrewInventory(prefixes: [
                    HomebrewPrefixInventory(prefix: package.prefix, packages: [package], complete: true, warnings: [])
                ]), targetResults: [HomebrewPackageKey(package): .resolved(HomebrewTarget(version: "2.0", sourceURL: package.sourceURL))]))
        let item = try XCTUnwrap(database.catalogItems().first { $0.name == "gh" })
        let service = ChangelogService(database: database, resolver: ChangelogResolver(client: mockedClient(database), environment: [:]))
        XCTAssertEqual(try service.prefetch(now: Date(timeIntervalSince1970: 1_010), cancelled: { true }), 0)
        XCTAssertNil(try database.changelogState(selector: item.selector))
    }

    func testHistoryAccumulatesAcrossFetchesAndKeepsRealTextOverPlaceholders() throws {
        let database = try Database(url: url)
        let selector = "app:com.example"
        try database.storeChangelog(
            selector: selector, source: "feed", sourceURL: nil,
            entries: [ChangelogEntry(version: "2.0", content: "- Two"), ChangelogEntry(version: "1.0", content: "- One")],
            fetchedAt: Date(timeIntervalSince1970: 1_000))
        // A one-item feed later: older versions stay, and a placeholder doesn't replace real text.
        try database.storeChangelog(
            selector: selector, source: "feed", sourceURL: nil,
            entries: [ChangelogEntry(version: "3.0", content: "- Three"), ChangelogEntry(version: "2.0", content: "See our website for release notes.")],
            fetchedAt: Date(timeIntervalSince1970: 2_000))
        let entries = try database.changelogEntries(selector: selector)
        XCTAssertEqual(entries.map(\.version), ["3.0", "2.0", "1.0"])
        XCTAssertEqual(entries[1].content, "- Two")
    }

    func testFeedsAreReadAsChangelogs() {
        let atom = """
            <?xml version="1.0"?><feed xmlns="http://www.w3.org/2005/Atom">
            <entry><title>v1.4.0</title><updated>2026-10-20T00:00:00Z</updated><link rel="alternate" href="https://github.com/o/r/releases/tag/v1.4.0"/><content type="html">&lt;ul&gt;&lt;li&gt;Faster&lt;/li&gt;&lt;/ul&gt;</content></entry>
            <entry><title>Release 1.3.0: Spooky</title><updated>2026-10-01T00:00:00Z</updated><content type="html">&lt;p&gt;Ghosts&lt;/p&gt;</content></entry>
            </feed>
            """
        let entries = ChangelogFeeds.entries(fromFeed: Data(atom.utf8))
        XCTAssertEqual(entries.map(\.version), ["1.4.0", "1.3.0"])
        XCTAssertEqual(entries[0].content, "- Faster")
        XCTAssertEqual(entries[0].sourceURL, "https://github.com/o/r/releases/tag/v1.4.0")
        let page = #"<head><link rel="alternate" type="application/rss+xml" href="/changelog/rss.xml"></head>"#
        XCTAssertEqual(
            ChangelogFeeds.advertisedFeeds(in: page, base: URL(string: "https://example.com/")!).map(\.absoluteString),
            ["https://example.com/changelog/rss.xml"])
    }

    func testHTMLBaseResolvesChangelogLinksAndAdvertisedFeeds() {
        let page = """
            <head><base href="/docs/releases/">
            <link rel="alternate" type="application/rss+xml" href="../rss.xml"></head>
            <a href="history">Release notes</a>
            <a data-href="https://unrelated.example.net/fake">Not a link</a>
            """
        let url = URL(string: "https://example.com/products/app")!
        XCTAssertEqual(HTMLMarkdown.links(in: page, base: url).map(\.url.absoluteString), ["https://example.com/docs/releases/history"])
        XCTAssertEqual(ChangelogFeeds.advertisedFeeds(in: page, base: url).map(\.absoluteString), ["https://example.com/docs/rss.xml"])

        let untrusted = page.replacingOccurrences(of: "/docs/releases/", with: "https://unrelated.example.net/")
        XCTAssertEqual(HTMLMarkdown.links(in: untrusted, base: url).map(\.url.absoluteString), ["https://example.com/products/history"])
        XCTAssertEqual(ChangelogFeeds.advertisedFeeds(in: untrusted, base: url).map(\.absoluteString), ["https://example.com/rss.xml"])

        let commented = page.replacingOccurrences(of: "<base href=\"/docs/releases/\">", with: "<!-- <base href=\"/docs/releases/\"> -->")
        XCTAssertEqual(HTMLMarkdown.links(in: commented, base: url).map(\.url.absoluteString), ["https://example.com/products/history"])
    }

    func testRedirectedHomepageResolvesLinksFromFinalURLIncludingCachedResponses() throws {
        let database = try Database(url: url)
        let original = URL(string: "https://example.com/old")!
        let destination = URL(string: "https://docs.example.com/app/")!
        MetadataURLProtocol.handler = { request in
            switch request.url?.absoluteString {
            case original.absoluteString:
                return (302, nil, ["Location": destination.absoluteString])
            case destination.absoluteString:
                return (200, Data("<html><body><a href=\"changelog\">Release notes</a></body></html>".utf8), [:])
            case "https://docs.example.com/app/changelog":
                return (200, Data("<html><body><h2>3.0</h2><p>Three</p><h2>2.0</h2><p>Two</p><h2>1.0</h2><p>One</p></body></html>".utf8), [:])
            default:
                return (404, nil, [:])
            }
        }
        let resolver = ChangelogResolver(client: mockedClient(database), environment: [:])
        XCTAssertEqual(try resolver.page(original, name: "Example").map(\.version), ["3.0", "2.0", "1.0"])
        XCTAssertEqual(
            try database.cachedMetadataResponse(url: original.absoluteString, resourceKind: "changelog-page-v1")?.finalURL,
            destination.absoluteString)
        // A fresh cache returns the body without following the redirect again.
        MetadataURLProtocol.handler = { _ in
            XCTFail("Expected a cache hit"); return (404, nil, [:])
        }
        let cached = ChangelogResolver(client: mockedClient(database), environment: [:])
        XCTAssertEqual(try cached.page(original, name: "Example").map(\.version), ["3.0", "2.0", "1.0"])
    }

    func testRedirectedChangelogLinkResolvesAdvertisedFeedFromFinalURL() throws {
        let database = try Database(url: url)
        MetadataURLProtocol.handler = { request in
            switch request.url?.absoluteString {
            case "https://example.com/":
                return (200, Data("<html><body><a href=\"go\">Release notes</a></body></html>".utf8), [:])
            case "https://example.com/go":
                return (302, nil, ["Location": "https://docs.example.com/app/"])
            case "https://docs.example.com/app/":
                return (
                    200,
                    Data(
                        "<html><head><link rel=\"alternate\" type=\"application/rss+xml\" href=\"notes.xml\"></head><body></body></html>".utf8
                    ), [:]
                )
            case "https://docs.example.com/app/notes.xml":
                return (
                    200,
                    Data(
                        "<rss><channel><item><title>3.0</title><description>Three</description></item><item><title>2.0</title><description>Two</description></item><item><title>1.0</title><description>One</description></item></channel></rss>"
                            .utf8
                    ), [:]
                )
            default:
                return (404, nil, [:])
            }
        }
        let resolver = ChangelogResolver(client: mockedClient(database), environment: [:])
        XCTAssertEqual(try resolver.page(URL(string: "https://example.com/")!, name: "Example").map(\.version), ["3.0", "2.0", "1.0"])
    }

    func testReleasesEmbeddedForScriptsAreRead() {
        let html = """
            <div id="__next"></div><script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"releases":[
            {"version":"5.2.0","date":"2026-10-02","changes":["New editor","Bug fixes"]},
            {"version":"5.1.0","date":"2026-09-01","body":"<ul><li>Sync</li></ul>"},
            {"name":"Pricing","description":"Plans start at $5"}]}}}</script>
            """
        let entries = ChangelogFeeds.embeddedEntries(in: html)
        XCTAssertEqual(entries.map(\.version), ["5.2.0", "5.1.0"])
        XCTAssertEqual(entries[0].content, "- New editor\n- Bug fixes")
        XCTAssertEqual(entries[1].content, "- Sync")
        XCTAssertTrue(ChangelogFeeds.looksScriptBuilt(html))
        XCTAssertFalse(ChangelogFeeds.looksScriptBuilt("<html><body>" + String(repeating: "<p>Real changelog text here.</p>", count: 100) + "</body></html>"))
    }

    func testAScriptBuiltPageIsRenderedWhenItsHTMLHasNoVersions() throws {
        let database = try Database(url: url)
        MetadataURLProtocol.handler = { request in
            request.url!.path == "/changelog"
                ? (
                    200,
                    Data(
                        "<html><body><div id=\"root\"></div><script src=a.js></script><script src=b.js></script><script src=c.js></script></body></html>".utf8),
                    [:]
                ) : (404, nil, [:])
        }
        let rendered = "<html><body><h2>2.1.0</h2><ul><li>Rendered by script</li></ul><h2>2.0.0</h2><ul><li>Older</li></ul></body></html>"
        let resolver = ChangelogResolver(client: mockedClient(database), environment: [:], renderer: { _ in rendered })
        XCTAssertEqual(try resolver.page(URL(string: "https://app.example.com/changelog")!).map(\.version), ["2.1.0", "2.0.0"])
    }

    // MARK: Helpers

    private func mockedConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataURLProtocol.self]
        return configuration
    }

    private func mockedClient(_ database: Database) -> MetadataHTTPClient {
        MetadataHTTPClient(database: database, configuration: mockedConfiguration(), environment: [:])
    }

    private func homebrewItem(_ name: String, installed: String) -> CatalogItem {
        CatalogItem(
            selector: "formula:\(name)", aliases: [name], kind: .homebrewFormula, name: name, fullName: name, installedVersion: installed,
            availableVersion: nil, active: true, bundleIdentifier: nil, path: nil, prefix: "/nonexistent-prefix", tap: "homebrew/core",
            ownership: "explicitlyRequested", autoUpdates: false, observedAt: .now, updateSource: "homebrew")
    }
}
