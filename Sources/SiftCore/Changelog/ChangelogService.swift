import Foundation
import Synchronization

public enum ChangelogOutcome: Sendable {
    case changelog(Changelog)
    /// Nothing was found; `tried` says where Sift looked and why each place gave nothing.
    case unavailable(name: String, tried: [String])
}

/// A catalog item's changelog: the cached copy while it's fresh, otherwise fetched again and
/// cached. A failed fetch falls back to the last copy that worked.
public struct ChangelogService: Sendable {
    /// How long a fetched changelog is reused before asking its source again.
    public static let maxAge: TimeInterval = 6 * 60 * 60
    /// How long it is reused while the installed and available versions it was fetched for are
    /// still the ones on the system: the notes for them are already there, and a new version
    /// changes them and fetches again.
    public static let unchangedMaxAge: TimeInterval = 7 * 24 * 60 * 60
    /// How long "nothing found" stands before looking again.
    public static let missMaxAge: TimeInterval = 24 * 60 * 60
    /// Changelog resolution can render pages and write the shared SQLite cache. Keep fetch
    /// bounded instead of starting one worker per installed update.
    private static let prefetchParallelism = 4
    /// Warming changelogs must not turn a large first fetch into an unbounded sequence of
    /// vendor-page renders.
    public static let prefetchTimeLimit: TimeInterval = 45

    private let database: Database
    private let resolver: ChangelogResolver

    public init(database: Database, resolver: ChangelogResolver) {
        self.database = database
        self.resolver = resolver
    }

    public init(database: Database, renderer: (@Sendable (URL) -> String?)? = nil) {
        self.init(database: database, resolver: ChangelogResolver(client: MetadataHTTPClient(database: database), renderer: renderer))
    }

    public func cancel() { resolver.cancel() }

    /// The cached changelog only; never fetches. Used by `sift show`.
    public static func cached(for item: CatalogItem, database: Database) throws -> Changelog? {
        try cached(for: item, state: database.changelogState(selector: item.selector), database: database)
    }

    /// Builds a cache-only result using state the caller already loaded, avoiding an extra SQLite
    /// lookup in prefetch and stale-resolution paths.
    private static func cached(for item: CatalogItem, state: Database.ChangelogState?, database: Database) throws -> Changelog? {
        guard let state, let source = state.source else { return nil }
        let entries = try database.changelogEntries(selector: item.selector)
        guard !entries.isEmpty else { return nil }
        let versions = try parentApplication(of: item, database: database) ?? item
        var changelog = Changelog(
            selector: item.selector, name: item.name, installedVersion: versions.installedVersion, availableVersion: versions.availableVersion, source: source,
            sourceURL: state.sourceURL, entries: entries, fetchedAt: state.fetchedAt)
        changelog.installedAt = installDate(of: versions)
        return changelog
    }

    public func changelog(for item: CatalogItem, refetch: Bool = false, now: Date = .now) throws -> ChangelogOutcome {
        let state = try database.changelogState(selector: item.selector)
        let cached = try Self.cached(for: item, state: state, database: database)
        if !refetch, let state {
            let age = now.timeIntervalSince(state.fetchedAt)
            if let cached, age >= 0, age < Self.maxAge, covers(cached, item) || age < 60 * 60 { return .changelog(cached) }
            if let cached, isCurrent(state, cached, item, now: now) { return .changelog(cached) }
            if state.status == "unavailable", cached == nil, age >= 0, age < Self.missMaxAge {
                return .unavailable(name: item.name, tried: Self.tried(state.detail))
            }
        }
        // A helper installed and updated with another app ("Installed and updated with DaVinci
        // Resolve.") has that app's changelog.
        let parent = try Self.parentApplication(of: item, database: database)
        let target = parent ?? item
        let homebrewSource: String? =
            switch target.kind {
            case .homebrewFormula, .homebrewCask:
                try target.prefix.flatMap { prefix in
                    try database.homebrewSourceURL(
                        prefix: prefix, kind: target.kind == .homebrewCask ? .cask : .formula, fullName: target.fullName ?? target.name)
                }
            default: nil
            }
        let resolution = resolver.resolve(
            ChangelogSubject(item: target, homebrewSourceURL: homebrewSource), preferredSourceKind: state?.sourceKind,
            preferredSourceURL: state?.sourceURL)
        // A canceled lookup is not a miss: keep any prior successful state unchanged.
        if resolver.isCancelled { return .unavailable(name: item.name, tried: ["Interrupted."]) }
        switch resolution {
        case let .resolved(resolvedSource, sourceURL, sourceKind, entries):
            let source = parent.map { "\(resolvedSource), for \($0.name)" } ?? resolvedSource
            try database.storeChangelog(
                selector: item.selector, source: source, sourceURL: sourceURL, sourceKind: sourceKind, entries: entries, fetchedAt: now,
                checkedVersions: Self.checkedVersions(for: item))
            // The whole stored history, in version order, not just this fetch.
            let history = try database.changelogEntries(selector: item.selector)
            var changelog = Changelog(
                selector: item.selector, name: item.name, installedVersion: target.installedVersion, availableVersion: target.availableVersion, source: source,
                sourceURL: sourceURL, entries: history.isEmpty ? entries : history, fetchedAt: now)
            changelog.installedAt = Self.installDate(of: target)
            return .changelog(changelog)
        case let .unavailable(tried):
            try database.storeChangelogMiss(selector: item.selector, status: "unavailable", detail: tried.joined(separator: "\n"), fetchedAt: now)
            if var cached {
                cached.staleReason = "No source has a changelog now; showing the copy from \(cached.fetchedAt.formatted(date: .abbreviated, time: .omitted))."
                return .changelog(cached)
            }
            return .unavailable(name: item.name, tried: tried)
        case let .failure(message):
            try database.storeChangelogMiss(selector: item.selector, status: "failure", detail: message, fetchedAt: now)
            if var cached {
                cached.staleReason =
                    "Couldn't fetch a fresh copy (\(message)); showing the one from \(cached.fetchedAt.formatted(date: .abbreviated, time: .omitted))."
                return .changelog(cached)
            }
            return .unavailable(name: item.name, tried: [message])
        }
    }

    /// Use both sides: changing an installed version or a pending target should get new notes.
    /// A length prefix avoids ambiguity even when version strings contain punctuation.
    static func checkedVersions(for item: CatalogItem) -> String {
        let installed = item.installedVersion ?? ""
        return "\(installed.utf8.count):\(installed)\(item.availableVersion ?? "")"
    }

    /// Fetches the changelogs `fetch` makes instant: everything with a pending update and
    /// everything that changed in the last week, skipping copies that are still fresh. It launches
    /// no additional work after `timeLimit` or cancellation; in-flight lookups stop cooperatively
    /// before returning, so SQLite writes can commit or roll back normally. Anything left is fetched
    /// on demand or by the next `fetch`. Returns the number of lookups launched.
    @discardableResult
    public func prefetch(
        now: Date = .now, timeLimit: TimeInterval = Self.prefetchTimeLimit, cancelled: @escaping @Sendable () -> Bool = { false },
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) throws -> Int {
        let items = try database.catalogItems()
        let recent = Set(try database.updateLog(since: now.addingTimeInterval(-7 * 24 * 60 * 60)).map(\.selector))
        var due: [CatalogItem] = []
        for item in items where item.updateAvailable || recent.contains(String(item.selector.prefix { $0 != "@" })) {
            if cancelled() { break }
            if let state = try database.changelogState(selector: item.selector) {
                let age = now.timeIntervalSince(state.fetchedAt)
                if age >= 0, age < (state.status == "unavailable" ? Self.missMaxAge : Self.maxAge) {
                    guard state.status == "resolved" else { continue }
                    if state.checkedVersions == Self.checkedVersions(for: item) { continue }
                    if let cached = try Self.cached(for: item, state: state, database: database), covers(cached, item) { continue }
                } else if let cached = try Self.cached(for: item, state: state, database: database), isCurrent(state, cached, item, now: now) {
                    continue
                }
            }
            due.append(item)
        }
        // Freeze the work list before giving it to concurrently executing closures. Apart from
        // satisfying Swift 6's sendability rules, this ensures progress totals cannot change
        // underneath an in-flight prefetch.
        let dueItems = due
        let counter = Mutex(0)
        let deadline = Date().addingTimeInterval(max(timeLimit, 0))
        // Each worker takes the next item as soon as it is free: a slow changelog (a vendor page
        // rendered in WebKit) holds up only its own worker, not a whole batch.
        let next = Mutex(0)
        DispatchQueue.concurrentPerform(iterations: min(Self.prefetchParallelism, dueItems.count)) { _ in
            while let index = next.withLock({ value -> Int? in
                guard !cancelled(), value < dueItems.count, Date() < deadline else { return nil }
                value += 1
                return value - 1
            }) {
                // Each worker runs every item it takes inside one concurrentPerform iteration, so
                // Foundation's autoreleased objects would otherwise pile up until the whole run ends.
                let started = Date()
                autoreleasepool { _ = try? changelog(for: dueItems[index], refetch: true, now: now) }
                // The allocator keeps freed pages for reuse, and they count toward the process's
                // memory until handed back; one large changelog shouldn't set the level for the rest.
                malloc_zone_pressure_relief(nil, 0)
                if resolver.client.debug, let memory = MemoryUsage.footprint() {
                    MetadataHTTPClient.trace(
                        "\(dueItems[index].selector) took \(String(format: "%.1f", Date().timeIntervalSince(started))) s; memory \(MemoryUsage.megabytes(memory.current)), peak \(MemoryUsage.megabytes(memory.peak))"
                    )
                }
                let done = counter.withLock { value -> Int in
                    value += 1; return value
                }
                progress?(done, dueItems.count)
            }
        }
        return next.withLock { $0 }
    }

    /// When the installed copy arrived: the app bundle's Info.plist (rewritten by every install
    /// and update), or the Homebrew keg or Caskroom folder for its version.
    static func installDate(of item: CatalogItem) -> Date? {
        var candidates: [String] = []
        if let path = item.path { candidates += [path + "/Contents/Info.plist", path] }
        if let prefix = item.prefix, let version = item.installedVersion {
            let name = item.fullName ?? item.name
            candidates.append(prefix + (item.kind == .homebrewCask ? "/Caskroom/" : "/Cellar/") + name + "/" + version)
        }
        return candidates.lazy.compactMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }.first
    }

    static func parentApplication(of item: CatalogItem, database: Database) throws -> CatalogItem? {
        guard item.updateSource == NativeUpdateAuthority.bundled.rawValue, let detail = item.updateDetail,
            let match = detail.firstMatch(of: #/updated with (.+?)\./#)
        else { return nil }
        let name = String(match.1)
        return try database.catalogItems(includeAll: true).first { $0.kind == .nativeApp && $0.name == name && $0.selector != item.selector }
    }

    /// Whether a successful lookup is still good past `maxAge`: it was made for the versions
    /// installed and available now, has the newest of them, and is under `unchangedMaxAge` old.
    private func isCurrent(_ state: Database.ChangelogState, _ cached: Changelog, _ item: CatalogItem, now: Date) -> Bool {
        let age = now.timeIntervalSince(state.fetchedAt)
        return state.status == "resolved" && age >= 0 && age < Self.unchangedMaxAge && state.checkedVersions == Self.checkedVersions(for: item)
            && covers(cached, item)
    }

    /// Whether a cached changelog already has an entry for the newest version known.
    private func covers(_ changelog: Changelog, _ item: CatalogItem) -> Bool {
        guard let newest = item.availableVersion ?? item.installedVersion else { return true }
        let normalized = ChangelogVersion.normalized(newest)
        return changelog.entries.contains { ChangelogVersion.matches($0.version, normalized) }
            || changelog.entries.first.flatMap { ChangelogVersion.token(in: $0.version) }.map { SparkleVersion.compare($0, normalized) != .orderedAscending }
                ?? true
    }

    private static func tried(_ detail: String?) -> [String] {
        detail?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? []
    }
}
