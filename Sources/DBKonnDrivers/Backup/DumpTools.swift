import DBKonnCore
import Foundation

/// A database's own command-line tool, found on this Mac.
///
/// Backups use `pg_dump`/`pg_restore`/`psql`, `mysqldump`/`mysql` and
/// Microsoft's `sqlpackage`, as
/// TablePlus, DbGate and DBeaver do: only they reproduce sequences, routines,
/// triggers, ownership and engine quirks exactly, and their dumps restore
/// anywhere.
public struct DumpTool: Sendable, Equatable, Identifiable {
    public let url: URL
    /// `--version`'s first line, for showing.
    public let versionLine: String
    public let major: Int
    public let minor: Int
    public let isMariaDB: Bool

    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
    public var version: String { "\(major).\(minor)" }
}

public enum DumpToolKind: String, Sendable, CaseIterable {
    case pgDump, pgRestore, psql, mysqlDump, mysqlClient, sqlPackage

    /// Executable names, preferred first.
    var executables: [String] {
        switch self {
        case .pgDump: ["pg_dump"]
        case .pgRestore: ["pg_restore"]
        case .psql: ["psql"]
        case .mysqlDump: ["mysqldump", "mariadb-dump"]
        case .mysqlClient: ["mysql", "mariadb"]
        case .sqlPackage: ["sqlpackage"]
        }
    }

    public var displayName: String { executables[0] }

    /// What to tell someone who has none.
    public var installHint: String {
        switch self {
        case .pgDump, .pgRestore, .psql:
            "Install the PostgreSQL client tools with `brew install libpq`, or install Postgres.app."
        case .mysqlDump, .mysqlClient:
            "Install the MySQL client tools with `brew install mysql-client` (or `brew install mariadb` for MariaDB)."
        case .sqlPackage:
            "Install Microsoft's SqlPackage with `dotnet tool install -g microsoft.sqlpackage` (it needs the .NET SDK)."
        }
    }

    /// The UserDefaults key holding a binary the user picked by hand.
    public var overrideKey: String { "dbkonn.tool.\(rawValue)" }
}

public enum DumpToolLocator {
    /// Every copy of the tool on this Mac, newest first.
    ///
    /// GUI apps do not inherit the shell's `PATH`, so the usual install
    /// locations are searched as well: Homebrew (both prefixes, keg-only
    /// formulae included), Postgres.app, and DBngin.
    public static func all(_ kind: DumpToolKind) -> [DumpTool] {
        var seen = Set<String>()
        var tools: [DumpTool] = []
        for directory in searchDirectories() {
            for name in kind.executables {
                let url = directory.appendingPathComponent(name)
                let resolved = url.resolvingSymlinksInPath().path
                guard FileManager.default.isExecutableFile(atPath: url.path), seen.insert(resolved).inserted,
                      let tool = probe(url)
                else { continue }
                tools.append(tool)
            }
        }
        return tools.sorted { ($0.major, $0.minor) > ($1.major, $1.minor) }
    }

    /// The tool to use: the user's pick if it still works, else the newest
    /// found. For `pg_dump` the newest matters: it refuses servers newer than
    /// itself, and reads older ones fine.
    public static func best(_ kind: DumpToolKind, defaults: UserDefaults = .standard) -> DumpTool? {
        if let path = defaults.string(forKey: kind.overrideKey), let tool = probe(URL(fileURLWithPath: path)) {
            return tool
        }
        return all(kind).first
    }

    static func searchDirectories() -> [URL] {
        var paths: [String] = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        paths += [
            "/opt/homebrew/bin", "/usr/local/bin",
            "/opt/homebrew/opt/libpq/bin", "/usr/local/opt/libpq/bin",
            "/opt/homebrew/opt/mysql-client/bin", "/usr/local/opt/mysql-client/bin",
            "/opt/homebrew/opt/mariadb/bin", "/usr/local/opt/mariadb/bin",
        ]
        // sqlpackage as a .NET tool, or unzipped where Microsoft's guide says.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        paths += ["\(home)/.dotnet/tools", "\(home)/sqlpackage"]
        // Versioned keg-only formulae: libpq@17, postgresql@16, mysql-client@8.4…
        for prefix in ["/opt/homebrew/opt", "/usr/local/opt"] {
            for entry in (try? FileManager.default.contentsOfDirectory(atPath: prefix)) ?? []
            where ["libpq@", "postgresql@", "mysql-client@", "mysql@", "mariadb@"].contains(where: entry.hasPrefix) {
                paths.append("\(prefix)/\(entry)/bin")
            }
        }
        for (root, suffix) in [
            ("/Applications/Postgres.app/Contents/Versions", "bin"),
            ("/Users/Shared/DBngin/postgresql", "bin"),
            ("/Users/Shared/DBngin/mysql", "bin"),
            ("/Users/Shared/DBngin/mariadb", "bin"),
        ] {
            for entry in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
                paths.append("\(root)/\(entry)/\(suffix)")
            }
        }
        var unique: [URL] = []
        for path in paths where !path.isEmpty && !unique.contains(where: { $0.path == path }) {
            unique.append(URL(fileURLWithPath: path))
        }
        return unique
    }

    /// A .NET tool finds its runtime through `DOTNET_ROOT`, which a shell
    /// profile sets and a GUI app never sees.
    static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        if environment["DOTNET_ROOT"] == nil {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            environment["DOTNET_ROOT"] = [
                "/usr/local/share/dotnet", "\(home)/.dotnet",
                "/opt/homebrew/opt/dotnet/libexec", "/usr/local/opt/dotnet/libexec",
            ].first { FileManager.default.isExecutableFile(atPath: "\($0)/dotnet") }
        }
        environment["DACFX_TELEMETRY_OPTOUT"] = "1"
        return environment
    }

    /// Run `--version` and parse it. `nil` for anything that does not answer
    /// like the tool it claims to be.
    public static func probe(_ url: URL) -> DumpTool? {
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        let process = Process()
        process.executableURL = url
        // .NET takes a while to start the first time.
        let isSqlPackage = url.lastPathComponent == "sqlpackage"
        process.arguments = [isSqlPackage ? "/Version" : "--version"]
        process.environment = environment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(isSqlPackage ? 15 : 3)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        if process.isRunning { process.terminate(); return nil }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return parse(versionOutput: output, url: url)
    }

    /// `pg_dump (PostgreSQL) 18.1`, `mysqldump  Ver 9.7.1 for macos15.7`,
    /// `mariadb-dump from 11.4.2-MariaDB, client 10.19`,
    /// `mysqldump  Ver 10.19 Distrib 10.6.16-MariaDB`.
    static func parse(versionOutput output: String, url: URL) -> DumpTool? {
        let line = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let isMariaDB = line.localizedCaseInsensitiveContains("mariadb")
        // MariaDB reports its client protocol version first; the server
        // version is the one before "-MariaDB".
        let source: Substring = {
            if isMariaDB, let range = line.range(of: #"(\d+)\.(\d+)[.\d]*-MariaDB"#, options: [.regularExpression, .caseInsensitive]) {
                return line[range]
            }
            if let range = line.range(of: #"\d+\.\d+"#, options: .regularExpression) { return line[range.lowerBound...] }
            return ""
        }()
        let numbers = source.split(whereSeparator: { !$0.isNumber }).prefix(2).compactMap { Int($0) }
        guard let major = numbers.first else { return nil }
        return DumpTool(url: url, versionLine: line, major: major, minor: numbers.dropFirst().first ?? 0, isMariaDB: isMariaDB)
    }
}
