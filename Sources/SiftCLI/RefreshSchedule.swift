import Foundation
import SiftCore

/// `sift schedule`: an opt-in launchd job that runs `sift __scheduled-refresh` every few hours,
/// so the cache is current without a `sift refresh` by hand. Nothing stays running between runs:
/// launchd starts Sift, it refreshes and fetches changelogs at background priority, and exits.
enum RefreshSchedule {
    static let label = "org.deppes.sift.refresh"
    static let defaultInterval: TimeInterval = 4 * 60 * 60
    static let intervals: ClosedRange<TimeInterval> = (60 * 60)...(7 * 24 * 60 * 60)

    struct Status: Equatable {
        var installed: Bool
        var loaded: Bool
        var interval: TimeInterval?
        var executable: String?
    }

    static func plistURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appending(path: "Library/LaunchAgents/\(label).plist")
    }

    /// The job's definition. launchd starts jobs with a bare PATH, so the one Sift was scheduled
    /// from is kept for the package managers it runs (npm's scripts find `node` through it).
    /// Tokens and other settings are not copied into the file.
    static func plist(executable: String, interval: TimeInterval, databasePath: String?, path: String?) throws -> Data {
        var environment = ["MallocLargeCache": "0"]
        if let path, !path.isEmpty { environment["PATH"] = path }
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "__scheduled-refresh"] + (databasePath.map { ["--database", $0] } ?? []),
            "StartInterval": Int(interval),
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "LowPriorityBackgroundIO": true,
            "Nice": 10,
            "EnvironmentVariables": environment,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null"
        ]
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    /// Writes the job and (re)loads it; replaces an earlier schedule.
    static func install(interval: TimeInterval, databasePath: String?) throws {
        guard let executable = currentExecutable() else { throw ScheduleError.noExecutable }
        let url = plistURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try plist(
            executable: executable, interval: interval, databasePath: databasePath, path: ProcessInfo.processInfo.environment["PATH"])
        _ = try? launchctl(["bootout", "\(domain)/\(label)"])
        try data.write(to: url, options: .atomic)
        let result = try launchctl(["bootstrap", domain, url.path])
        guard result.status == 0 else { throw ScheduleError.launchctl(String(decoding: result.stderr, as: UTF8.self)) }
    }

    /// Unloads the job and removes its file. Removing a schedule that isn't there is not an error.
    static func remove() throws {
        _ = try? launchctl(["bootout", "\(domain)/\(label)"])
        let url = plistURL()
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    static func status() -> Status {
        let url = plistURL()
        let job = (try? Data(contentsOf: url)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let loaded = (try? launchctl(["print", "\(domain)/\(label)"]))?.status == 0
        return Status(
            installed: job != nil, loaded: loaded, interval: (job?["StartInterval"] as? Int).map(TimeInterval.init),
            executable: (job?["ProgramArguments"] as? [String])?.first)
    }

    /// "4h", "1d": hours or days, from an hour to a week.
    static func parseInterval(_ value: String) -> TimeInterval? {
        guard let unit = value.last, let amount = Int(value.dropLast()), amount > 0 else { return nil }
        let interval: TimeInterval? =
            switch unit {
            case "h": TimeInterval(amount) * 60 * 60
            case "d": TimeInterval(amount) * 24 * 60 * 60
            default: nil
            }
        return interval.flatMap { intervals.contains($0) ? $0 : nil }
    }

    static func describe(_ interval: TimeInterval) -> String {
        let hours = Int(interval / 3_600)
        return hours % 24 == 0 ? "\(hours / 24) day\(hours == 24 ? "" : "s")" : "\(hours) hour\(hours == 1 ? "" : "s")"
    }

    private static var domain: String { "gui/\(getuid())" }

    private static func launchctl(_ arguments: [String]) throws -> CommandResult {
        try CommandRunner().run(executable: URL(filePath: "/bin/launchctl"), arguments: arguments, environment: [:], timeout: 15)
    }

    /// The path this Sift was started from, so the job runs the same installation.
    private static func currentExecutable() -> String? {
        var size = UInt32(PATH_MAX)
        var path = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
        let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return URL(filePath: String(decoding: bytes, as: UTF8.self)).standardizedFileURL.path
    }
}

enum ScheduleError: LocalizedError {
    case noExecutable
    case launchctl(String)

    var errorDescription: String? {
        switch self {
        case .noExecutable: "Couldn't find Sift's own executable to schedule."
        case let .launchctl(message): "launchctl couldn't load the schedule: \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }
}
