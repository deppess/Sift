import Foundation
import SiftCore
import Darwin
import Synchronization

public enum SiftCLI {
    public static func run(arguments: [String]) -> Int32 {
        // The page renderer's child process; see PageRenderer.
        if arguments.count == 2, arguments[0] == "__render", let url = URL(string: arguments[1]), url.scheme?.lowercased() == "https" {
            return PageRenderer.main(url: url, timeout: 25)
        }
        // Changelog accuracy benchmark over Homebrew's most-installed packages; see Benchmark.
        if arguments.first == "__benchmark", arguments.count >= 2 {
            let databaseIndex = arguments.firstIndex(of: "--database")
            let url =
                databaseIndex.flatMap { $0 + 1 < arguments.count ? URL(filePath: arguments[$0 + 1]) : nil } ?? SiftApplication.existingDefaultDatabaseURL()
            guard let url else { return EXIT_FAILURE }
            // A count ("60"), or a comma-separated list of names to check instead ("iterm2,orbstack").
            let third = arguments.count > 2 && !arguments[2].hasPrefix("-") ? arguments[2] : "50"
            let only = Int(third) == nil ? third.split(separator: ",").map(String.init) : []
            do { return try Benchmark.run(kind: arguments[1], count: Int(third) ?? 50, only: only, databaseURL: url) } catch {
                writeError(error.localizedDescription); return EXIT_FAILURE
            }
        }
        do {
            let invocation = try Invocation(arguments: arguments)
            if invocation.help {
                print(Invocation.helpText)
                return EXIT_SUCCESS
            }
            if invocation.version {
                print(invocation.json ? try JSONOutput.encode(["version": SiftVersion.current]) : "sift \(SiftVersion.current)")
                return EXIT_SUCCESS
            }
            if case let .completions(shell) = invocation.command {
                print(CompletionRenderer.script(for: shell), terminator: "\n")
                return EXIT_SUCCESS
            }
            if case let .complete(target, prefix) = invocation.command {
                // `log` and `changelog` take the same names as `show`.
                guard ["apps", "show", "log", "changelog"].contains(target) else { return EXIT_SUCCESS }
                let databaseURL = invocation.databaseURL ?? SiftApplication.existingDefaultDatabaseURL()
                guard let databaseURL, FileManager.default.fileExists(atPath: databaseURL.path) else { return EXIT_SUCCESS }
                let database = try Database.readOnly(url: databaseURL)
                let items =
                    try target == "apps"
                    ? database.nativeApplicationItems(includeAll: invocation.includeAll) : database.catalogItems(includeAll: invocation.includeAll)
                let matches = items.filter { item in
                    ([item.selector, item.name] + item.aliases).contains { $0.localizedCaseInsensitiveHasPrefix(prefix) }
                }
                var nameSelectors: [String: Set<String>] = [:]
                for item in items {
                    for alias in [item.name] + item.aliases { nameSelectors[alias.lowercased(), default: []].insert(item.selector) }
                }
                for item in matches.prefix(200) {
                    // The name people know it by ("Balatro", not its Steam app ID), or the selector
                    // when another item shares it.
                    let friendly = ([item.name] + item.aliases).first {
                        $0.localizedCaseInsensitiveHasPrefix(prefix) && nameSelectors[$0.lowercased()]?.count == 1
                    }
                    print("\((friendly ?? item.selector).terminalInline)\t\(CompletionRenderer.describe(item))")
                }
                return EXIT_SUCCESS
            }
            if case let .sweep(filter) = invocation.command {
                // Changelog coverage report: every catalog item, its source, and how many entries.
                let databaseURL = invocation.databaseURL ?? SiftApplication.existingDefaultDatabaseURL()
                guard let databaseURL else { return EXIT_FAILURE }
                let database = try Database.writer(url: databaseURL)
                let service = ChangelogService(database: database, renderer: renderPage)
                // A provider or kind, or a comma list of selectors and names to check just those.
                let wanted = Set((filter ?? "").split(separator: ",").map { $0.lowercased() })
                let items = try database.catalogItems(includeAll: invocation.includeAll).filter { item in
                    filter == nil || item.updateSource == filter || item.kind.rawValue == filter || wanted.contains(item.selector.lowercased())
                        || wanted.contains(item.name.lowercased())
                }
                let results = Mutex([(Int, String)]())
                DispatchQueue.concurrentPerform(iterations: items.count) { index in
                    let item = items[index]
                    let started = Date()
                    let line: String
                    switch Result(catching: { try service.changelog(for: item, refetch: invocation.fetch) }) {
                    case let .success(.changelog(changelog)):
                        let flags = ChangelogAudit.flags(changelog, item: item)
                        line = [
                            flags.isEmpty ? "ok" : "warn", item.selector, item.updateSource ?? item.kind.rawValue, changelog.source,
                            "\(changelog.entries.count)", "\(changelog.newEntries.count)", flags.joined(separator: " "),
                            String(format: "%.1fs", Date().timeIntervalSince(started))
                        ].map(\.terminalInline).joined(separator: "\t")
                    case let .success(.unavailable(_, tried)):
                        line = [
                            "MISS", item.selector, item.updateSource ?? item.kind.rawValue, "", "0", "0", tried.joined(separator: " | "),
                            String(format: "%.1fs", Date().timeIntervalSince(started))
                        ].map(\.terminalInline).joined(separator: "\t")
                    case let .failure(error):
                        line = ["ERROR", item.selector, item.updateSource ?? item.kind.rawValue, "", "0", "0", error.localizedDescription, ""].map(
                            \.terminalInline
                        ).joined(separator: "\t")
                    }
                    results.withLock { $0.append((index, line)) }
                    FileHandle.standardError.write(Data("\r\u{1B}[2K\(results.withLock { $0.count })/\(items.count) \(item.name.terminalInline)".utf8))
                }
                FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8))
                let lines = results.withLock { $0.sorted { $0.0 < $1.0 }.map(\.1) }
                print("status\tselector\tprovider\tsource\tentries\tnew\tdetail\ttime")
                lines.forEach { print($0) }
                let clean = lines.filter { $0.hasPrefix("ok\t") }.count
                let flagged = lines.filter { $0.hasPrefix("warn\t") }.count
                FileHandle.standardError.write(Data("changelogs found: \(clean + flagged)/\(lines.count), \(clean) with no audit flags\n".utf8))
                return EXIT_SUCCESS
            }
            if case let .schedule(action) = invocation.command {
                switch action {
                case .on:
                    try RefreshSchedule.install(
                        interval: invocation.every ?? RefreshSchedule.defaultInterval,
                        databasePath: invocation.databaseURL.map { $0.absoluteURL.standardizedFileURL.path })
                case .off: try RefreshSchedule.remove()
                case .status: break
                }
                print(try renderSchedule(RefreshSchedule.status(), action: action, invocation: invocation))
                return EXIT_SUCCESS
            }
            if case .scheduledRefresh = invocation.command {
                // Low Power Mode asks for background work to wait; the next run catches up.
                if ProcessInfo.processInfo.isLowPowerModeEnabled { return EXIT_SUCCESS }
                let database = try Database(url: invocation.databaseURL ?? SiftApplication.defaultDatabaseURL())
                let summary = try RefreshCoordinator(database: database).refresh(homebrewUpdate: .automatic(maximumAge: 24 * 60 * 60), progress: nil)
                // Nobody waits on it, so it isn't held to fetch's time limit.
                let interrupted = try handlingInterrupts(progress: nil) { control in
                    _ = try prefetch(database, control: control, progress: nil, timeLimit: scheduledFetchLimit)
                    return control.isInterrupted
                }
                if interrupted { return 128 + SIGINT }
                return summary.status == .success ? EXIT_SUCCESS : EXIT_FAILURE
            }
            if case .refresh = invocation.command {
                let databaseURL = try invocation.databaseURL ?? SiftApplication.defaultDatabaseURL()
                let database = try Database(url: databaseURL)
                let homebrewUpdate: HomebrewUpdatePolicy =
                    switch invocation.updateHomebrew {
                    case true?: .always
                    case false?: .never
                    case nil: .automatic()
                    }
                let progress = refreshProgress(invocation)
                progress?("Refreshing…")
                var summary = try RefreshCoordinator(database: database).refresh(homebrewUpdate: homebrewUpdate, progress: progress)
                progress?("")
                // Changelogs for what's pending or just changed, from the inventory just written.
                var interrupted = false
                if !invocation.noFetch {
                    (summary.changelogLookups, interrupted) = try handlingInterrupts(progress: progress) { control in
                        (try prefetch(database, control: control, progress: progress), control.isInterrupted)
                    }
                }
                print(
                    invocation.json
                        ? try RefreshRenderer.json(summary)
                        : RefreshRenderer.humanReadable(summary, style: TerminalStyle(enabled: colorEnabled(invocation))))
                if interrupted {
                    FileHandle.standardError.write(Data("sift: Changelog fetch interrupted; completed cache entries were kept.\n".utf8))
                    return 128 + SIGINT
                }
                return summary.status == .success ? EXIT_SUCCESS : EXIT_FAILURE
            }
            if case .fetch = invocation.command {
                let progress = refreshProgress(invocation)
                // The handler is in place before the database opens: Ctrl+C during startup must
                // not cut off a SQLite transaction either.
                return try handlingInterrupts(progress: progress) { control in
                    let databaseURL = invocation.databaseURL ?? SiftApplication.existingDefaultDatabaseURL()
                    guard let databaseURL, FileManager.default.fileExists(atPath: databaseURL.path) else {
                        throw FetchError.missingCache
                    }
                    let database = try Database.writer(url: databaseURL)
                    if control.isInterrupted { return 128 + SIGINT }
                    let count = try prefetch(database, control: control, progress: progress)
                    if control.isInterrupted {
                        FileHandle.standardError.write(Data("sift: Changelog fetch interrupted; completed cache entries were kept.\n".utf8))
                        return 128 + SIGINT
                    }
                    let style = TerminalStyle(enabled: colorEnabled(invocation))
                    print(
                        invocation.json
                            ? try JSONOutput.encode(["lookups": count])
                            : "\(style.enabled ? style.brand("Sift fetch") + "\n" : "")Changelog lookups: \(style.accent(String(count)))")
                    return EXIT_SUCCESS
                }
            }
            let databaseURL = invocation.databaseURL ?? SiftApplication.existingDefaultDatabaseURL()
            guard let databaseURL, FileManager.default.fileExists(atPath: databaseURL.path) else {
                return try renderMissingCache(invocation)
            }
            let database = try Database.readOnly(url: databaseURL)
            switch invocation.command {
            case .dashboard:
                let dashboard = try database.dashboard()
                print(
                    invocation.json
                        ? try DashboardRenderer.json(dashboard)
                        : DashboardRenderer.humanReadable(dashboard, style: TerminalStyle(enabled: colorEnabled(invocation))))
                return EXIT_SUCCESS
            case let .apps(selector):
                let items = try database.nativeApplicationItems(includeAll: invocation.includeAll)
                if let selector {
                    switch items.resolveCatalogItem(selector) {
                    case let .item(item):
                        let notes = try releaseNotes(for: item, database: database)
                        print(
                            invocation.json
                                ? try CatalogRenderer.json(item)
                                : CatalogRenderer.detail(item, notes: notes, style: TerminalStyle(enabled: colorEnabled(invocation))))
                    case .missing: throw InvocationError.missingCatalogItem(selector)
                    case let .ambiguous(matches): throw InvocationError.ambiguousSelector(selector, matches.map(\.selector))
                    }
                } else {
                    print(
                        invocation.json
                            ? try CatalogRenderer.json(items) : CatalogRenderer.list(items, style: TerminalStyle(enabled: colorEnabled(invocation))))
                }
                return EXIT_SUCCESS
            case .updates:
                let updates = try database.updates(includeAll: invocation.includeAll)
                print(
                    invocation.json
                        ? try UpdatesRenderer.json(updates) : UpdatesRenderer.humanReadable(updates, style: TerminalStyle(enabled: colorEnabled(invocation))))
                return EXIT_SUCCESS
            case let .log(selector):
                var entries = try database.updateLog(since: invocation.since, includeAll: invocation.includeAll || selector != nil)
                if let selector {
                    let item: CatalogItem? =
                        switch try database.resolveCatalogItem(selector, includeAll: true) {
                        case let .item(item): item
                        case .missing: nil
                        case let .ambiguous(matches): throw InvocationError.ambiguousSelector(selector, matches.map(\.selector))
                        }
                    // A removed item has no catalog record left, so its log entries match by name.
                    let base = item.map { String($0.selector.prefix { $0 != "@" }) }
                    entries = entries.filter { entry in
                        if let base { return entry.selector == base }
                        return entry.selector.caseInsensitiveCompare(selector) == .orderedSame || entry.name.caseInsensitiveCompare(selector) == .orderedSame
                    }
                }
                print(
                    invocation.json
                        ? try LogRenderer.json(entries) : LogRenderer.humanReadable(entries, style: TerminalStyle(enabled: colorEnabled(invocation))))
                return EXIT_SUCCESS
            case let .changelog(name):
                let item: CatalogItem
                switch try database.resolveCatalogItem(name, includeAll: true) {
                case let .item(resolved): item = resolved
                case .missing: throw InvocationError.missingCatalogItem(name)
                case let .ambiguous(matches): throw InvocationError.ambiguousSelector(name, matches.map(\.selector))
                }
                let style = TerminalStyle(enabled: colorEnabled(invocation))
                let progress = refreshProgress(invocation)
                progress?("Fetching the changelog for \(item.name.terminalInline)…")
                let outcome = try ChangelogService(database: Database.writer(url: databaseURL), renderer: renderPage).changelog(
                    for: item, refetch: invocation.fetch)
                progress?("")
                switch outcome {
                case let .changelog(changelog):
                    print(
                        invocation.json
                            ? try ChangelogRenderer.json(changelog)
                            : ChangelogRenderer.humanReadable(changelog, all: invocation.includeAll, full: invocation.full, style: style))
                    return EXIT_SUCCESS
                case let .unavailable(itemName, tried):
                    print(
                        invocation.json
                            ? try JSONOutput.encode(["name": itemName, "changelog": nil as String?, "tried": tried.joined(separator: "\n")])
                            : ChangelogRenderer.unavailable(name: itemName, tried: tried, style: style))
                    return EXIT_FAILURE
                }
            case let .show(name):
                switch try database.resolveCatalogItem(name, includeAll: invocation.includeAll) {
                case let .item(item):
                    let notes = try releaseNotes(for: item, database: database)
                    if !invocation.json, let changelog = try ChangelogService.cached(for: item, database: database) {
                        print(CatalogRenderer.detail(item, changelog: changelog, style: TerminalStyle(enabled: colorEnabled(invocation))))
                    } else if let notes {
                        print(
                            invocation.json
                                ? try CatalogRenderer.json(notes)
                                : HomebrewRenderer.show(notes, full: invocation.full, style: TerminalStyle(enabled: colorEnabled(invocation))))
                    } else {
                        let nativeNotes: NativeReleaseNotes?
                        if item.kind == .nativeApp, item.updateAvailable, let path = item.path, let target = item.availableVersion {
                            nativeNotes = try database.nativeReleaseNotes(path: path, targetVersion: target)
                        } else {
                            nativeNotes = nil
                        }
                        print(
                            invocation.json
                                ? try CatalogRenderer.json(item)
                                : CatalogRenderer.detail(
                                    item, notes: nil, nativeNotes: nativeNotes, full: invocation.full,
                                    style: TerminalStyle(enabled: colorEnabled(invocation))))
                    }
                case .missing: throw InvocationError.missingCatalogItem(name)
                case let .ambiguous(matches): throw InvocationError.ambiguousSelector(name, matches.map(\.selector))
                }
                return EXIT_SUCCESS
            case .refresh, .fetch, .schedule, .scheduledRefresh:
                return EXIT_FAILURE
            case .completions:
                return EXIT_FAILURE
            case .complete, .sweep:
                return EXIT_FAILURE
            }
        } catch let error as InvocationError {
            writeError(error.localizedDescription, usage: true)
            return 2
        } catch {
            writeError(error.localizedDescription)
            return EXIT_FAILURE
        }
    }

    private static func renderMissingCache(_ invocation: Invocation) throws -> Int32 {
        switch invocation.command {
        case .dashboard:
            let dashboard = Dashboard(
                generatedAt: .now,
                lastAttemptAt: nil,
                dataAsOf: nil,
                freshness: .unknown,
                latestRefreshStatus: .never,
                data: DashboardData(availableUpdateCount: 0, recentTransitionCount: 0, failedProviderCount: 0)
            )
            print(
                invocation.json
                    ? try DashboardRenderer.json(dashboard)
                    : DashboardRenderer.humanReadable(dashboard, style: TerminalStyle(enabled: colorEnabled(invocation))))
            return EXIT_SUCCESS
        case .apps(nil):
            let items: [CatalogItem] = []
            print(
                invocation.json
                    ? try CatalogRenderer.json(items) : CatalogRenderer.list(items, style: TerminalStyle(enabled: colorEnabled(invocation))))
            return EXIT_SUCCESS
        case .updates:
            let updates: [UnifiedUpdate] = []
            print(
                invocation.json
                    ? try UpdatesRenderer.json(updates) : UpdatesRenderer.humanReadable(updates, style: TerminalStyle(enabled: colorEnabled(invocation))))
            return EXIT_SUCCESS
        case .log:
            let entries: [UpdateLogEntry] = []
            print(invocation.json ? try LogRenderer.json(entries) : LogRenderer.humanReadable(entries))
            return EXIT_SUCCESS
        case let .apps(.some(selector)), let .show(selector), let .changelog(selector):
            throw InvocationError.missingCatalogItem(selector)
        case .refresh, .fetch, .completions, .complete, .sweep, .schedule, .scheduledRefresh:
            return EXIT_FAILURE
        }
    }

    /// How long a scheduled run may spend on changelogs: a first one can have hundreds due.
    private static let scheduledFetchLimit: TimeInterval = 15 * 60

    /// Ctrl+C, or launchd's SIGTERM, while changelogs are fetched: no new lookup starts, active
    /// requests and page renders are cancelled, and writes in flight finish.
    private final class FetchControl: Sendable {
        private let interrupted = Mutex(false)
        let service = Mutex<ChangelogService?>(nil)
        var isInterrupted: Bool { interrupted.withLock { $0 } }

        /// Whether this is the first interruption.
        func interrupt() -> Bool {
            interrupted.withLock { value in
                defer { value = true }
                return !value
            }
        }
    }

    private static func handlingInterrupts<T>(progress: (@Sendable (String) -> Void)?, _ body: (FetchControl) throws -> T) throws -> T {
        let control = FetchControl()
        var restore: [(Int32, sig_t?)] = []
        var sources: [DispatchSourceSignal] = []
        for signal in [SIGINT, SIGTERM] {
            restore.append((signal, Darwin.signal(signal, SIG_IGN)))
            let source = DispatchSource.makeSignalSource(signal: signal, queue: .global())
            source.setEventHandler {
                guard control.interrupt() else { return }
                control.service.withLock { $0 }?.cancel()
                progress?("")
                FileHandle.standardError.write(Data("sift: Stopping changelog fetch safely…\n".utf8))
            }
            source.resume()
            sources.append(source)
        }
        defer {
            sources.forEach { $0.cancel() }
            restore.forEach { _ = Darwin.signal($0.0, $0.1) }
        }
        return try body(control)
    }

    /// Changelogs of pending updates and recent changes; returns how many were looked up.
    private static func prefetch(
        _ database: Database, control: FetchControl, progress: (@Sendable (String) -> Void)?, timeLimit: TimeInterval = ChangelogService.prefetchTimeLimit
    ) throws -> Int {
        let service = ChangelogService(database: database, renderer: { url in renderPage(url, cancelled: { control.isInterrupted }) })
        control.service.withLock { $0 = service }
        if control.isInterrupted {
            service.cancel()
            return 0
        }
        progress?("Fetching changelogs…")
        defer { progress?("") }
        return try service.prefetch(
            timeLimit: timeLimit, cancelled: { control.isInterrupted },
            progress: { done, total in
                if !control.isInterrupted { progress?("Fetching changelogs \(done)/\(total)…") }
            })
    }

    private static func renderSchedule(_ status: RefreshSchedule.Status, action: Invocation.ScheduleAction, invocation: Invocation) throws -> String {
        if invocation.json {
            struct Schedule: Encodable {
                let scheduled: Bool
                let loaded: Bool
                let intervalSeconds: Int?
                let executable: String?
            }
            return try JSONOutput.encode(
                Schedule(scheduled: status.installed, loaded: status.loaded, intervalSeconds: status.interval.map(Int.init), executable: status.executable))
        }
        guard status.installed, let interval = status.interval else {
            return action == .off ? "The background refresh is off." : "No background refresh. Turn it on with 'sift schedule on'."
        }
        var lines = ["Sift refreshes in the background every \(RefreshSchedule.describe(interval)), changelogs included."]
        if action == .on { lines.append("Runs wait while Low Power Mode is on. Turn it off with 'sift schedule off'.") }
        if let executable = status.executable { lines.append("Runs \(executable.terminalInline)") }
        if !status.loaded { lines.append("launchd hasn't loaded it; run 'sift schedule on' again.") }
        return lines.joined(separator: "\n")
    }

    /// A status line on a terminal while the refresh runs; each message replaces the last, and an
    /// empty one clears it.
    private static func refreshProgress(_ invocation: Invocation) -> (@Sendable (String) -> Void)? {
        guard !invocation.json, isatty(STDERR_FILENO) == 1 else { return nil }
        return { message in FileHandle.standardError.write(Data("\r\u{1B}[2K\(message)".utf8)) }
    }

    private static func colorEnabled(_ invocation: Invocation) -> Bool {
        !invocation.noColor && isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    }

    private static func releaseNotes(for item: CatalogItem, database: Database) throws -> HomebrewReleaseNotes? {
        let kind: HomebrewPackageKind
        switch item.kind {
        case .homebrewFormula: kind = .formula
        case .homebrewCask: kind = .cask
        case .nativeApp, .package: return nil
        }
        guard let prefix = item.prefix, let fullName = item.fullName, let installedVersion = item.installedVersion, let availableVersion = item.availableVersion
        else { return nil }
        return try database.homebrewReleaseNotes(
            prefix: prefix, kind: kind, fullName: fullName, installedVersion: installedVersion, availableVersion: availableVersion)
    }

    /// Commands that download and parse (refresh, fetch, changelog, a page render) run with the
    /// allocator's large-block cache off. With it on, every freed block of more than a few hundred
    /// kilobytes (a downloaded page, its text, each rewrite of it) stays counted in the process's
    /// memory, and a fetch reached several hundred megabytes; with it off, the same work stays
    /// under a hundred and takes no longer. The setting is read when the process starts, so
    /// Sift starts again once with it. A value the user set is kept, and commands that only
    /// read the cache start as they are.
    public static func relaunchWithLeanAllocatorIfNeeded() {
        let variable = "MallocLargeCache"
        let heavy: Set<String> = ["refresh", "fetch", "changelog", "__render", "__benchmark", "__sweep", "__scheduled-refresh"]
        guard getenv(variable) == nil, CommandLine.arguments.dropFirst().contains(where: heavy.contains) else { return }
        var size = UInt32(PATH_MAX)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { return }
        setenv(variable, "0", 1)
        execv(path, CommandLine.unsafeArgv)
        // Only reached when the relaunch failed: carry on in this process.
        unsetenv(variable)
    }

    /// With `SIFT_DEBUG` set, the process's peak memory (as Activity Monitor counts it) and the
    /// largest any of its child processes reached.
    public static func tracePeakMemory() {
        guard let debug = ProcessInfo.processInfo.environment["SIFT_DEBUG"], !debug.isEmpty, debug != "0" else { return }
        var children = rusage()
        getrusage(RUSAGE_CHILDREN, &children)
        let footprint = MemoryUsage.footprint().map { MemoryUsage.megabytes($0.peak) } ?? "unknown"
        let childPeak = MemoryUsage.megabytes(UInt64(children.ru_maxrss))
        FileHandle.standardError.write(Data("sift: peak memory \(footprint), child processes \(childPeak)\n".utf8))
    }

    private static func writeError(_ message: String, usage: Bool = false) {
        let suffix = usage ? "\nTry 'sift --help' for usage." : ""
        FileHandle.standardError.write(Data("sift: \(message.terminalInline)\(suffix)\n".utf8))
    }
}

extension String {
    func localizedCaseInsensitiveHasPrefix(_ prefix: String) -> Bool {
        prefix.isEmpty || range(of: prefix, options: [.caseInsensitive, .anchored]) != nil
    }
}

struct Invocation {
    enum Command {
        case dashboard, refresh, fetch, apps(String?), updates, log(String?), show(String), changelog(String), sweep(String?), completions(CompletionShell),
            complete(String, String), schedule(ScheduleAction), scheduledRefresh
    }

    enum ScheduleAction { case status, on, off }

    static let helpText = """
        Sift tracks installed apps, packages, updates, and release notes.

        Usage: sift [command] [options]

        Commands:
          (none)                 Show the dashboard
          refresh                Update the inventory and fetch changelogs
          fetch                  Fetch changelogs without refreshing
          schedule [on|off]      Refresh automatically in the background
          apps [name]            List apps or show a matching app
          updates                List available updates
          log [name]             Show update history
          show <name>            Show details for an app or package
          changelog <name>       Show release notes for an app or package
          completions <shell>    Generate fish, bash, or zsh completions

        Options:
          --json                 Output JSON
          --all                  Include hidden or secondary items
          --full                 Show complete details or release notes
          --fetch                Refresh release notes for changelog
          --no-fetch             Skip changelogs during refresh
          --every <interval>     How often schedule on refreshes (4h, 1d)
          --since <value>        Filter log by 30d, 2w, 12h, or YYYY-MM-DD
          --update-homebrew      Update Homebrew during refresh
          --no-update-homebrew   Skip Homebrew update during refresh
          --database <path>      Use a different cache database
          --no-color             Disable terminal colors
          -h, --help             Show this help
          --version              Show the version

        Examples:
          sift refresh
          sift updates
          sift log --since 2w
          sift changelog "Firefox" --fetch
          sift schedule on --every 6h
        """

    let command: Command
    let json: Bool
    let databaseURL: URL?
    let help: Bool
    let version: Bool
    let includeAll: Bool
    let full: Bool
    let noColor: Bool
    let updateHomebrew: Bool?
    let since: Date?
    let fetch: Bool
    let noFetch: Bool
    let every: TimeInterval?

    init(arguments: [String], now: Date = .now) throws {
        var command: Command = .dashboard
        var hasCommand = false
        var json = false
        var databaseURL: URL?
        var help = false
        var version = false
        var includeAll = false
        var full = false
        var noColor = false
        var updateHomebrew: Bool?
        var since: Date?
        var fetch = false
        var noFetch = false
        var every: TimeInterval?
        var index = 0

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--help", "-h":
                help = true
            case "--version":
                guard !version else { throw InvocationError.duplicateOption("--version") }
                version = true
            case "--json":
                guard !json else { throw InvocationError.duplicateOption("--json") }
                json = true
            case "--no-color":
                guard !noColor else { throw InvocationError.duplicateOption("--no-color") }
                noColor = true
            case "--full":
                guard !full else { throw InvocationError.duplicateOption("--full") }
                full = true
            case "--all":
                guard !includeAll else { throw InvocationError.duplicateOption("--all") }
                includeAll = true
            case "--update-homebrew":
                guard updateHomebrew == nil else { throw InvocationError.duplicateOption(argument) }
                updateHomebrew = true
            case "--no-update-homebrew":
                guard updateHomebrew == nil else { throw InvocationError.duplicateOption(argument) }
                updateHomebrew = false
            case "--fetch":
                guard !fetch else { throw InvocationError.duplicateOption("--fetch") }
                fetch = true
            case "--no-fetch":
                guard !noFetch else { throw InvocationError.duplicateOption("--no-fetch") }
                noFetch = true
            case "--every":
                guard every == nil else { throw InvocationError.duplicateOption("--every") }
                index += 1
                guard index < arguments.count, let interval = RefreshSchedule.parseInterval(arguments[index]) else { throw InvocationError.invalidEvery }
                every = interval
            case "--since":
                guard since == nil else { throw InvocationError.duplicateOption("--since") }
                index += 1
                guard index < arguments.count, let date = Self.parseSince(arguments[index], now: now) else { throw InvocationError.invalidSince }
                since = date
            case "--database":
                guard databaseURL == nil else { throw InvocationError.duplicateOption("--database") }
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("-") else { throw InvocationError.missingDatabasePath }
                databaseURL = URL(filePath: arguments[index])
            case "refresh":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                command = .refresh
                hasCommand = true
            case "fetch":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                command = .fetch
                hasCommand = true
            case "apps":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
                    index += 1
                    command = .apps(arguments[index])
                } else {
                    command = .apps(nil)
                }
                hasCommand = true
            case "updates":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                command = .updates
                hasCommand = true
            case "log", "changes":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
                    index += 1
                    command = .log(arguments[index])
                } else {
                    command = .log(nil)
                }
                hasCommand = true
            case "changelog":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("-") else { throw InvocationError.missingChangelogName }
                command = .changelog(arguments[index])
                hasCommand = true
            case "show":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("-") else { throw InvocationError.missingShowPackage }
                command = .show(arguments[index])
                hasCommand = true
            case "__sweep":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
                    index += 1
                    command = .sweep(arguments[index])
                } else {
                    command = .sweep(nil)
                }
                hasCommand = true
            case "schedule":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                switch index + 1 < arguments.count ? arguments[index + 1] : nil {
                case "on": command = .schedule(.on); index += 1
                case "off": command = .schedule(.off); index += 1
                default: command = .schedule(.status)
                }
                hasCommand = true
            case "__scheduled-refresh":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                command = .scheduledRefresh
                hasCommand = true
            case "__complete":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("-") else { throw InvocationError.invalidCompletionRequest }
                let target = arguments[index]
                index += 1
                let prefix = index < arguments.count && !arguments[index].hasPrefix("-") ? arguments[index] : ""
                command = .complete(target, prefix)
                hasCommand = true
            case "completions":
                guard !hasCommand else { throw InvocationError.duplicateCommand }
                index += 1
                guard index < arguments.count, let shell = CompletionShell(rawValue: arguments[index]) else { throw InvocationError.invalidCompletionShell }
                command = .completions(shell)
                hasCommand = true
            default:
                throw InvocationError.unrecognizedArgument(argument)
            }
            index += 1
        }
        if includeAll, !command.supportsIncludeAll { throw InvocationError.optionNotSupported("--all", command: command) }
        if full, !command.supportsFull { throw InvocationError.optionNotSupported("--full", command: command) }
        if fetch, !command.supportsFetch { throw InvocationError.optionNotSupported("--fetch", command: command) }
        if since != nil, !command.supportsSince { throw InvocationError.optionNotSupported("--since", command: command) }
        if noFetch, !command.supportsNoFetch { throw InvocationError.optionNotSupported("--no-fetch", command: command) }
        if every != nil, !command.supportsEvery { throw InvocationError.optionNotSupported("--every", command: command) }
        if let updateHomebrew, !command.supportsUpdateHomebrew {
            throw InvocationError.optionNotSupported(updateHomebrew ? "--update-homebrew" : "--no-update-homebrew", command: command)
        }
        self.command = command
        self.json = json
        self.databaseURL = databaseURL
        self.help = help
        self.version = version
        self.includeAll = includeAll
        self.full = full
        self.noColor = noColor
        self.updateHomebrew = updateHomebrew
        self.since = since
        self.fetch = fetch
        self.noFetch = noFetch
        self.every = every
    }

    /// `30d`, `2w`, `12h`, or a calendar date (`2026-10-01`, local midnight).
    static func parseSince(_ value: String, now: Date) -> Date? {
        if let unit = value.last, let amount = Int(value.dropLast()), amount >= 0 {
            let hours: Int? =
                switch unit {
                case "h": amount
                case "d": amount * 24
                case "w": amount * 24 * 7
                default: nil
                }
            if let hours { return now.addingTimeInterval(-TimeInterval(hours) * 60 * 60) }
        }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, value.split(separator: "-").count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

enum InvocationError: LocalizedError {
    case missingDatabasePath
    case duplicateOption(String)
    case duplicateCommand
    case unrecognizedArgument(String)
    case invalidCompletionShell
    case missingShowPackage
    case invalidSince
    case invalidEvery
    case missingChangelogName
    case missingCatalogItem(String)
    case ambiguousSelector(String, [String])
    case invalidCompletionRequest
    case optionNotSupported(String, command: Invocation.Command)

    var errorDescription: String? {
        switch self {
        case .missingDatabasePath: "--database requires a path."
        case let .duplicateOption(option): "\(option) may only be specified once."
        case .duplicateCommand: "Only one command may be specified."
        case let .unrecognizedArgument(argument): "Unrecognized argument: \(argument)."
        case .invalidCompletionShell: "completions requires one of: fish, bash, zsh."
        case .missingShowPackage: "show requires a package name."
        case .missingChangelogName: "changelog requires the name of an app, game, or package."
        case .invalidSince: "--since requires a duration (30d, 2w, 12h) or a date (YYYY-MM-DD)."
        case .invalidEvery: "--every requires hours or days from 1h to 7d (4h, 1d)."
        case let .missingCatalogItem(selector): "No cached software matches \(selector). Run 'sift refresh' to update the catalog."
        case let .ambiguousSelector(selector, matches): "\(selector) matches multiple records: \(matches.joined(separator: ", "))."
        case .invalidCompletionRequest: "__complete requires a target command."
        case let .optionNotSupported(option, command): "\(option) is not supported with \(command.description)."
        }
    }
}

private enum FetchError: LocalizedError {
    case missingCache

    var errorDescription: String? { "No cached inventory to fetch changelogs for. Run 'sift refresh' first." }
}

private extension Invocation.Command {
    var description: String {
        switch self {
        case .dashboard: "the dashboard"
        case .refresh: "refresh"
        case .fetch: "fetch"
        case .apps: "apps"
        case .updates: "updates"
        case .log: "log"
        case .show: "show"
        case .changelog: "changelog"
        case .completions: "completions"
        case .complete: "completion lookup"
        case .sweep: "changelog sweep"
        case .schedule: "schedule"
        case .scheduledRefresh: "the scheduled refresh"
        }
    }

    var supportsIncludeAll: Bool {
        switch self {
        case .apps, .log, .show, .changelog, .complete, .updates, .sweep: true
        case .dashboard, .refresh, .fetch, .completions, .schedule, .scheduledRefresh: false
        }
    }

    var supportsFull: Bool {
        switch self {
        case .show, .changelog, .sweep: true
        case .dashboard, .refresh, .fetch, .apps, .updates, .log, .completions, .complete, .schedule, .scheduledRefresh: false
        }
    }

    var supportsFetch: Bool {
        switch self {
        case .changelog, .sweep: true
        default: false
        }
    }

    var supportsSince: Bool {
        if case .log = self { return true }
        return false
    }

    var supportsUpdateHomebrew: Bool {
        switch self {
        case .refresh: true
        case .dashboard, .fetch, .apps, .updates, .log, .show, .changelog, .sweep, .completions, .complete, .schedule, .scheduledRefresh: false
        }
    }

    var supportsNoFetch: Bool {
        if case .refresh = self { return true }
        return false
    }

    var supportsEvery: Bool {
        if case .schedule(.on) = self { return true }
        return false
    }
}
