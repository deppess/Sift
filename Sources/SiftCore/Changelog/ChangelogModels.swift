import Foundation

/// One release in a changelog, newest first within a `Changelog`.
public struct ChangelogEntry: Codable, Equatable, Sendable {
    /// The version the entry describes, as the source writes it ("0.39.1", "v2.103.2"); for a
    /// source without versions (Steam announcements) the entry's title.
    public let version: String
    public let title: String?
    public let date: Date?
    /// Markdown.
    public let content: String
    public let sourceURL: String?

    public init(version: String, title: String? = nil, date: Date? = nil, content: String, sourceURL: String? = nil) {
        self.version = version
        self.title = title
        self.date = date
        self.content = content
        self.sourceURL = sourceURL
    }
}

/// Everything Sift found about what changed in one app, game, or package, from a single source.
public struct Changelog: Codable, Equatable, Sendable {
    public let selector: String
    public let name: String
    public let installedVersion: String?
    public let availableVersion: String?
    /// The source in a user's words: "GitHub releases (cli/cli)", "sw.kovidgoyal.net", "Steam news".
    public let source: String
    public let sourceURL: String?
    public let entries: [ChangelogEntry]
    public let fetchedAt: Date
    /// Why a cached copy is shown instead of a fresh one, when fetching failed.
    public var staleReason: String?
    /// When the installed copy was installed or last updated, which places it in a changelog
    /// written by date instead of version (Claude's, Figma's release notes).
    public var installedAt: Date?

    public init(
        selector: String, name: String, installedVersion: String?, availableVersion: String?, source: String, sourceURL: String?, entries: [ChangelogEntry],
        fetchedAt: Date, staleReason: String? = nil
    ) {
        self.selector = selector
        self.name = name
        self.installedVersion = installedVersion
        self.availableVersion = availableVersion
        self.source = source
        self.sourceURL = sourceURL
        self.entries = entries
        self.fetchedAt = fetchedAt
        self.staleReason = staleReason
    }

    /// Entries newer than the installed version, newest first; empty when it is current or
    /// can't be placed.
    public var newEntries: [ChangelogEntry] {
        // A log by date: what was released after the installed copy arrived, give or take a day.
        if isDatedLog {
            guard let installedAt else { return [] }
            return entries.filter { $0.date.map { $0 > installedAt.addingTimeInterval(24 * 60 * 60) } ?? false }
        }
        guard let installedVersion else { return [] }
        let installed = ChangelogVersion.comparable(ChangelogVersion.normalized(installedVersion), in: entries)
        if let index = ChangelogVersion.installedIndex(in: entries, installed: installed) { return Array(entries[..<index]) }
        // The installed version has no entry of its own (a rebuild, or a source that skips
        // versions): keep the entries that compare newer.
        guard entries.contains(where: { ChangelogVersion.token(in: $0.version) != nil }), !ChangelogVersion.isCalendarDated(entries, installed: installed)
        else { return [] }
        return Array(
            entries.prefix { entry in
                guard let token = ChangelogVersion.token(in: entry.version) else { return false }
                return SparkleVersion.compare(token, installed) == .orderedDescending
            })
    }

    /// Entries by date rather than version: day-numbered, or calendar numbers for an app with
    /// ordinary versions.
    public var isDatedLog: Bool {
        let dated = entries.filter { $0.date != nil }.count
        guard dated * 2 >= entries.count, !entries.isEmpty else { return false }
        let versioned = entries.filter { ChangelogVersion.token(in: $0.version) == $0.version }.count
        return versioned == 0 || ChangelogVersion.isCalendarDated(entries, installed: installedVersion.map(ChangelogVersion.normalized))
    }

    /// The entry for the installed version itself, when the source has one.
    public var installedEntry: ChangelogEntry? {
        guard let installedVersion else { return nil }
        return ChangelogVersion.installedIndex(in: entries, installed: ChangelogVersion.normalized(installedVersion)).map { entries[$0] }
    }
}

/// Version strings as changelogs and package managers write them.
enum ChangelogVersion {
    // Swift compiles a regex literal again every time it is evaluated (about 0.1 ms), which
    // dominated reading a long changelog: patterns used per line or per entry are compiled once.
    // Regex isn't Sendable, but its compiled program is set up atomically, so sharing is safe.
    nonisolated(unsafe) private static let rangeTarget = #/(?i)\bto\s+v?(\d+(?:\.\d+)+[a-z]?)\s*$/#
    nonisolated(unsafe) private static let namedVersion = #/(?i)\b(?:release|version)\s+v?(\d+(?:\.\d+)+(?:-?(?:alpha|beta|rc|preview|pre|dev)\.?\d*)?)/#
    nonisolated(unsafe) private static let anyVersion = #/(?i)(?:^|[^\w.])(?:[a-z]{1,12}[-_]?)?v?(\d+(?:\.\d+)+(?:-?(?:alpha|beta|rc|preview|pre|dev)\.?\d*)?)/#
    // "Version 8" anywhere; "Build 9644" only leading ("requires Windows Build 20348" is another product's).
    nonisolated(unsafe) private static let wholeNumberVersion = #/(?i)\bversion\s+(\d+)\b|^\W*build\s+(\d+)\b/#
    /// A name and a zero-padded release number alone ("usbutils 020").
    nonisolated(unsafe) private static let paddedRelease = #/(?i)^[a-z][\w.+-]*\s+v?(0\d{2})\s*$/#
    nonisolated(unsafe) private static let channelSuffix = #/^(\d+(?:\.\d+)+)[a-z]+\d*$/#
    nonisolated(unsafe) private static let calendarVersion = #/^(19|20)\d\d\.\d{1,2}\.\d{1,2}$/#
    nonisolated(unsafe) private static let javaUpdate = #/^(\d+),(\d+),\d+$/#
    nonisolated(unsafe) private static let revisionSuffix = #/^(.+)_\d+$/#
    nonisolated(unsafe) private static let buildPrefixed = #/^[a-z]+\d*_(\d+(?:\.\d+)+)(?:-\d+)?$/#
    nonisolated(unsafe) private static let channelNamed = #/^(\d+(?:\.\d+)+)[._-](?:stable|release)(?:[._-]?\d+)?$/#

    /// The first version-looking token: "v2.103.2" in "Release v2.103.2 (2026-10-21)" is
    /// "2.103.2"; "Version 8" is "8".
    static func token(in text: String) -> String? {
        // Every pattern needs a digit; most body lines and headings tested have none.
        guard text.contains(where: \.isNumber) else { return nil }
        // Most entries' versions are just that ("1.4.2", "v2.0"): no pattern needs to run.
        if let plain = plainVersion(text) { return plain }
        // The patterns are tried only where the words or numbers each one needs appear: a long
        // plain-text changelog asks this of every line with a digit in it.
        let lower = text.lowercased()
        if hasDottedNumber(text) {
            // A short word may be attached: "go1.25.0", "bash-5.3-release", "v2.1".
            if lower.containsBytes("from"), lower.containsBytes("to"), let match = text.firstMatch(of: rangeTarget) { return String(match.1) }
            // The number after "release" or "version" wins over others ("POSIX 1003.1" in a heading).
            if lower.containsBytes("release") || lower.containsBytes("version"), let match = text.firstMatch(of: namedVersion) { return String(match.1) }
            // A license's version isn't the item's ("SPDX-License-Identifier: GPL-2.0-only").
            if lower.containsBytes("gpl") {
                if let match = text.matches(of: anyVersion).first(where: { !$0.0.lowercased().contains("gpl") }) { return String(match.1) }
            } else if let match = text.firstMatch(of: anyVersion) {
                return String(match.1)
            }
        }
        if lower.containsBytes("version") || lower.containsBytes("build"), let match = text.firstMatch(of: wholeNumberVersion),
            let number = match.1 ?? match.2
        {
            return String(number)
        }
        if lower.containsBytes("0"), let match = text.firstMatch(of: paddedRelease) { return String(match.1) }
        // A bare build number standing for the version (VirtualDJ's "9729"), though not a year
        // heading ("2026") over a year's releases.
        if isBuild(text) { return text }
        return nil
    }

    /// "1.4.2" or "v2.0" alone: what the patterns would find, without running them.
    private static func plainVersion(_ text: String) -> String? {
        var digits = text.utf8[...]
        if digits.first == UInt8(ascii: "v") || digits.first == UInt8(ascii: "V") { digits = digits.dropFirst() }
        var sawDot = false
        var previousWasDigit = false
        for byte in digits {
            if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) {
                previousWasDigit = true
            } else if byte == UInt8(ascii: "."), previousWasDigit {
                sawDot = true
                previousWasDigit = false
            } else {
                return nil
            }
        }
        guard sawDot, previousWasDigit else { return nil }
        return String(Substring(digits))
    }

    /// A decimal digit, a dot, and a digit: what every dotted-version pattern needs (`\d` is any
    /// Unicode decimal digit, as here).
    private static func hasDottedNumber(_ text: String) -> Bool {
        var previous: (Unicode.Scalar?, Unicode.Scalar?) = (nil, nil)
        for scalar in text.unicodeScalars {
            if previous.1 == ".", let first = previous.0, first.properties.numericType == .decimal, scalar.properties.numericType == .decimal { return true }
            previous = (previous.1, scalar)
        }
        return false
    }

    /// Whether `left` is a newer version than `right`; an entry without a version orders as equal.
    static func isNewer(_ left: ChangelogEntry, _ right: ChangelogEntry) -> Bool {
        guard let a = token(in: left.version), let b = token(in: right.version) else { return false }
        return SparkleVersion.compare(a, b) == .orderedDescending
    }

    /// A bare build number (VirtualDJ's "9729"), not a year heading ("2026") over a year's releases.
    static func isBuild(_ text: String) -> Bool {
        (4...7).contains(text.count) && text.allSatisfy { $0.isASCII && $0.isNumber } && !(1990...2100).contains(Int(text) ?? 0)
    }

    /// The installed version as entries numbered by build alone compare it: 8.5.9307 is build 9307.
    static func comparable(_ installed: String, in entries: [ChangelogEntry]) -> String {
        let parts = installed.split(separator: ".")
        guard parts.count >= 3, let build = parts.last.map(String.init), isBuild(build),
            entries.first(where: { token(in: $0.version) != nil }).map({ isBuild($0.version) }) == true
        else { return installed }
        return build
    }

    /// What an installed version is compared as: Homebrew's `_1` revision and a cask's `,build`
    /// suffix, and an app's "(build)", are dropped.
    static func normalized(_ installed: String) -> String {
        var value = installed.trimmingCharacters(in: .whitespaces)
        if let paren = value.firstIndex(of: "(") { value = String(value[..<paren]).trimmingCharacters(in: .whitespaces) }
        // Java 8's 8,504,01 is 8.0.504 (update 504).
        if let match = value.firstMatch(of: javaUpdate) { value = "\(match.1).0.\(match.2)" }
        if let comma = value.firstIndex(of: ",") { value = String(value[..<comma]) }
        if let match = value.firstMatch(of: revisionSuffix) { value = String(match.1) }
        // Miniconda's py314_26.9.4-0: the Python build prefix and package revision go.
        if let match = value.firstMatch(of: buildPrefixed) { value = String(match.1) }
        // Warp's 0.2026.10.21.08.25.stable_02: the channel goes.
        if let match = value.firstMatch(of: channelNamed) { value = String(match.1) }
        if value.lowercased().hasPrefix("v"), value.dropFirst().first?.isNumber == true { value.removeFirst() }
        return value
    }

    static func matches(_ entryVersion: String, _ installed: String) -> Bool {
        guard !installed.isEmpty else { return false }
        return entryVersion == installed || matches(entryVersion, token: token(in: entryVersion), installed)
    }

    /// `matches` with the entry's token already found, for comparing many entries.
    static func matches(_ entryVersion: String, token: String?, _ installed: String) -> Bool {
        guard !installed.isEmpty else { return false }
        if entryVersion == installed { return true }
        guard let token else { return false }
        return token == installed || SparkleVersion.compare(token, installed) == .orderedSame
    }

    /// "7.30" and "7.3", or "7.50.1" and "7.5.1": the same version written with and without a
    /// trailing zero in a minor part. Only used when nothing matches exactly, since "1.10" and
    /// "1.1" are different versions for most projects.
    static func looselyMatches(_ entryVersion: String, _ installed: String) -> Bool {
        guard let token = token(in: entryVersion) else { return false }
        func key(_ value: String) -> [String] {
            value.split(separator: ".").enumerated().map { index, part in
                guard index > 0, part.count > 1, part.allSatisfy(\.isNumber) else { return String(part) }
                let trimmed = part.drop { _ in false }.reversed().drop { $0 == "0" }.reversed()
                return trimmed.isEmpty ? "0" : String(trimmed)
            }
        }
        if key(token) == key(installed) { return true }
        // A channel letter or build on the installed version (Zen's 1.24b, Xcodes' 4.1.1b41).
        if let match = installed.firstMatch(of: channelSuffix), String(match.1) == token { return true }
        // Leading zeros ("019" and "19") and a build number after the release ("26.1.5.5384"
        // installed, "26.1.5" listed).
        let numbers = { (value: String) in value.split(separator: ".").map { part in Int(part).map(String.init) ?? String(part) } }
        let (a, b) = (numbers(token), numbers(installed))
        if a == b { return true }
        return a.count >= 3 && b.count == a.count + 1 && Array(b.prefix(a.count)) == a
    }

    /// Entries numbered by date (Gemini's 2026.10.13) for an app with ordinary versions (1.135):
    /// a dated log, whose numbers can't be compared with the installed version.
    static func isCalendarDated(_ entries: [ChangelogEntry], installed: String?) -> Bool {
        guard let installed, let major = Int(installed.prefix { $0.isNumber }), major < 1990 else { return false }
        let tokens = entries.compactMap { token(in: $0.version) }
        let dated = tokens.filter { $0.firstMatch(of: calendarVersion) != nil }
        return !tokens.isEmpty && dated.count * 2 >= tokens.count
    }

    /// Whether entries are versions of what's installed: one shares its major version, or they
    /// are dated releases. Entries all from another line (0.1.x for an app at 4.4212, a server's
    /// 8.x for its client at 1.53) are another product's.
    static func sameLine(_ entries: [ChangelogEntry], installed: String?) -> Bool {
        guard let installed = installed.map({ comparable($0, in: entries) }), let major = Int(installed.prefix { $0.isNumber }) else { return true }
        if isBuild(installed) { return entries.contains { token(in: $0.version).map(isBuild) ?? false } }
        let majors = entries.compactMap { token(in: $0.version).flatMap { Int($0.prefix { $0.isNumber }) } }
        guard !majors.isEmpty else { return true }
        // A beta of the next major (Little Snitch 7.0 beta) has no notes yet; its previous major's
        // are the closest changelog there is.
        let prerelease = installed.range(of: #"(?i)(alpha|beta|rc|preview)"#, options: .regularExpression) != nil
        return majors.contains { $0 == major || prerelease && $0 == major - 1 || $0 >= 1990 && $0 <= 2100 }
    }

    /// The index of the installed version's entry: an exact match, or else a loose one.
    static func installedIndex(in entries: [ChangelogEntry], installed: String) -> Int? {
        let installed = comparable(installed, in: entries)
        if let index = entries.firstIndex(where: { matches($0.version, installed) }) ?? entries.firstIndex(where: { looselyMatches($0.version, installed) }) {
            return index
        }
        // A build number as the last part (Word's 16.114.26102720 is "16.114.3 (Build 26102720)").
        if let build = installed.split(separator: ".").last, build.count >= 6, build.allSatisfy(\.isNumber),
            let index = entries.firstIndex(where: { ($0.title ?? "").contains(build) || $0.content.prefix(200).contains(build) })
        {
            return index
        }
        // A patch level of a release line the project documents only as a whole (Bash 5.3.20 is
        // patch 20 of 5.3, and CHANGES has one entry for 5.3).
        // Likewise Raycast's 2.10.1.0 under its 2.10 entry: the longest release line listed with
        // no entries for its own point releases.
        let parts = installed.split(separator: ".")
        guard parts.count >= 3 else { return nil }
        let tokens = entries.map { token(in: $0.version) }
        for length in stride(from: parts.count - 1, through: 2, by: -1) {
            let line = parts.prefix(length).joined(separator: ".")
            if tokens.contains(where: { $0?.hasPrefix(line + ".") == true }) { return nil }
            if let index = tokens.firstIndex(where: { $0 == line }) { return index }
        }
        return nil
    }
}
