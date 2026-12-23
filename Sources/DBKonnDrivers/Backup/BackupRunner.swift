import DBKonnCore
import Foundation

public enum BackupFormat: String, Sendable, CaseIterable, Identifiable {
    /// `pg_dump -Fc`: compressed, restores selectively and in parallel.
    case postgresCustom
    /// `pg_dump -Fp`: a SQL script anything can read.
    case postgresPlain
    case mysqlSQL
    /// A consistent copy of the database file (`VACUUM INTO`).
    case sqliteFile
    /// `sqlpackage /Action:Export`: structure and data, on this Mac.
    case mssqlBacpac
    /// `BACKUP DATABASE`: a full backup the server writes to its own disk.
    case mssqlServerFile

    public var id: String { rawValue }

    public static func available(for engine: DbEngine) -> [BackupFormat] {
        switch engine {
        case .postgres: [.postgresCustom, .postgresPlain]
        case .mysql: [.mysqlSQL]
        case .sqlite: [.sqliteFile]
        case .mssql: [.mssqlBacpac, .mssqlServerFile]
        }
    }

    public var label: String {
        switch self {
        case .postgresCustom: "Custom archive (.dump) — compressed, recommended"
        case .postgresPlain: "Plain SQL (.sql)"
        case .mysqlSQL: "SQL (.sql)"
        case .sqliteFile: "Database file (.sqlite)"
        case .mssqlBacpac: "Export to this Mac (.bacpac)"
        case .mssqlServerFile: "Full backup on the server (.bak)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .postgresCustom: "dump"
        case .postgresPlain, .mysqlSQL: "sql"
        case .sqliteFile: "sqlite"
        case .mssqlBacpac: "bacpac"
        case .mssqlServerFile: "bak"
        }
    }

    public var tool: DumpToolKind? {
        switch self {
        case .postgresCustom, .postgresPlain: .pgDump
        case .mysqlSQL: .mysqlDump
        case .mssqlBacpac: .sqlPackage
        case .sqliteFile, .mssqlServerFile: nil
        }
    }
}

public struct BackupOptions: Sendable, Equatable {
    public enum Contents: String, Sendable, CaseIterable, Identifiable {
        case schemaAndData, schemaOnly, dataOnly
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .schemaAndData: "Structure and data"
            case .schemaOnly: "Structure only"
            case .dataOnly: "Data only"
            }
        }
    }

    public var format: BackupFormat
    public var contents: Contents = .schemaAndData
    /// Postgres: leave out `OWNER TO` and `GRANT`, so the dump restores
    /// under any role. On by default; the usual reason a restore fails.
    public var skipOwnership = true
    /// Start the script by dropping what it is about to create.
    public var includeDrop = false
    /// MySQL: stored procedures and functions (triggers are always kept).
    public var includeRoutines = true

    public init(format: BackupFormat) { self.format = format }
}

/// What a file to restore turned out to be.
public enum RestoreSource: Sendable, Equatable {
    case postgresArchive
    case sqlScript
    case sqliteFile
    case bacpac

    /// Sniffed from the first bytes, never the extension.
    public static func detect(_ url: URL) -> RestoreSource {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .sqlScript }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        if head.starts(with: Array("PGDMP".utf8)) { return .postgresArchive }
        if head.starts(with: Array("SQLite format 3".utf8)) { return .sqliteFile }
        // A .bacpac is a zip; the names in it are listed at the end.
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]), let size = try? handle.seekToEnd() {
            try? handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
            if (try? handle.readToEnd())?.range(of: Data("model.xml".utf8)) != nil { return .bacpac }
        }
        return .sqlScript
    }

    public var label: String {
        switch self {
        case .postgresArchive: "PostgreSQL custom archive"
        case .sqlScript: "SQL script"
        case .sqliteFile: "SQLite database file"
        case .bacpac: "SQL Server .bacpac"
        }
    }
}

public struct RestoreOptions: Sendable, Equatable {
    /// Drop each object before recreating it (`pg_restore --clean`).
    public var clean = false
    /// Stop at the first failing statement instead of carrying on.
    public var stopOnError = true
    /// Postgres archives: skip `OWNER TO` and `GRANT`.
    public var skipOwnership = true
    public init() {}
}

public enum BackupEvent: Sendable {
    /// A line the tool printed (pg_dump's "dumping contents of table…").
    case log(String)
    /// How much of the input has been fed, 0…1, when that is knowable.
    case fraction(Double)
}

/// Runs backups and restores with the engine's own tools.
///
/// Passwords reach the tools through their environment or a private
/// options file, not the command line, where `ps` would show them;
/// `sqlpackage` is the one exception, having no other way. An SSH
/// connection opens its own tunnel for the tool, so a backup works wherever
/// browsing does.
public enum BackupRunner {
    public typealias Progress = @Sendable (BackupEvent) -> Void

    // MARK: - Backup

    /// Back up into `destination`, which is replaced only once the whole
    /// backup has been written: a failed or stopped one leaves an earlier
    /// backup of that name alone.
    ///
    /// - Parameter config: with secrets filled in.
    public static func backup(
        _ config: ConnectionConfig, database: String, options: BackupOptions, to destination: URL,
        tool: DumpTool?, hostKeyApprover: HostKeyApprover?, progress: @escaping Progress
    ) async throws {
        if config.engine == .sqlite { try refuseLiveFile(config, destination) }
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.deletingPathExtension().lastPathComponent).\(UUID().uuidString.prefix(8)).partial")
            .appendingPathExtension(options.format.fileExtension)
        defer { try? FileManager.default.removeItem(at: partial) }
        try await write(
            config, database: database, options: options, to: partial, tool: tool,
            hostKeyApprover: hostKeyApprover, progress: progress)
        try Task.checkCancellation()
        // One atomic step, also when a file is already there.
        guard rename(partial.path, destination.path) == 0 else {
            throw DBKonnError.storage("Could not save \(destination.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    /// Replacing the database, or its journal, with its own backup would
    /// pull the file out from under everything that has it open.
    private static func refuseLiveFile(_ config: ConnectionConfig, _ destination: URL) throws {
        func identity(_ path: String) -> [AnyHashable] {
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            guard let inode = attributes?[.systemFileNumber] as? Int, let volume = attributes?[.systemNumber] as? Int
            else { return [] }
            return [inode, volume]
        }
        let target = identity(destination.resolvingSymlinksInPath().path)
        guard !target.isEmpty else { return }
        let live = URL(fileURLWithPath: expand(config.resolvedSQLitePath)).resolvingSymlinksInPath().path
        guard !["", "-wal", "-shm", "-journal"].contains(where: { identity(live + $0) == target }) else {
            throw DBKonnError.unsupported("That is the open database itself. Choose another name for the backup.")
        }
    }

    private static func write(
        _ config: ConnectionConfig, database: String, options: BackupOptions, to destination: URL,
        tool: DumpTool?, hostKeyApprover: HostKeyApprover?, progress: @escaping Progress
    ) async throws {
        if options.format == .sqliteFile {
            try await sqliteCopy(config, to: destination)
            return
        }
        guard let tool, let kind = options.format.tool else {
            throw DBKonnError.unsupported("No \(options.format.tool?.displayName ?? "backup tool") was found. \(options.format.tool?.installHint ?? "")")
        }
        try await withEndpoint(config, approver: hostKeyApprover) { endpoint in
            switch kind {
            case .pgDump:
                var args = endpoint.postgresArguments(config) + [
                    "--dbname=\(database)", "--no-password", "--verbose",
                    "--format=\(options.format == .postgresCustom ? "c" : "p")",
                    "--file=\(destination.path)",
                ]
                if options.skipOwnership { args += ["--no-owner", "--no-privileges"] }
                switch options.contents {
                case .schemaAndData: break
                case .schemaOnly: args.append("--schema-only")
                case .dataOnly: args.append("--data-only")
                }
                if options.includeDrop, options.format == .postgresPlain { args += ["--clean", "--if-exists"] }
                try await run(tool, args, environment: endpoint.postgresEnvironment(config), progress: progress)
            case .mysqlDump:
                let credentials = try MySQLCredentials(config: config, tool: tool)
                defer { credentials.remove() }
                var args = credentials.arguments + endpoint.mysqlArguments(config) + [
                    "--single-transaction", "--quick", "--hex-blob", "--default-character-set=utf8mb4",
                    // Without it, mysqldump 8 needs the global PROCESS privilege.
                    "--no-tablespaces",
                    "--triggers", "--result-file=\(destination.path)", "--verbose",
                ]
                if options.includeRoutines { args.append("--routines") }
                if !tool.isMariaDB { args.append("--set-gtid-purged=OFF") }
                switch options.contents {
                case .schemaAndData: break
                case .schemaOnly: args.append("--no-data")
                case .dataOnly: args.append("--no-create-info")
                }
                if !options.includeDrop { args.append("--skip-add-drop-table") }
                args.append(database)
                try await run(tool, args, environment: [:], progress: progress)
            case .sqlPackage:
                let args = ["/Action:Export", "/TargetFile:\(destination.path)"]
                    + endpoint.sqlPackageArguments(config, side: "Source", database: database)
                try await run(tool, args, environment: [:], mergesOutput: true, progress: progress)
            default:
                throw DBKonnError.unsupported("\(kind.displayName) cannot make backups")
            }
        }
    }

    private static func sqliteCopy(_ config: ConnectionConfig, to destination: URL) async throws {
        let db = try SQLiteDriver(config: config)
        defer { Task { await db.close() } }
        // VACUUM INTO writes a consistent, compacted copy even while the
        // database is in use.
        _ = try await db.execute(sql: "VACUUM INTO ?", binds: [.text(destination.path)])
    }

    // MARK: - Restore

    /// - Returns: how many errors the tool reported and carried on past; only
    ///   ever more than 0 without `stopOnError`.
    @discardableResult
    public static func restore(
        _ config: ConnectionConfig, database: String, from source: URL, kind: RestoreSource,
        options: RestoreOptions, tool: DumpTool?, hostKeyApprover: HostKeyApprover?, progress: @escaping Progress
    ) async throws -> Int {
        guard let tool else {
            throw DBKonnError.unsupported("No restore tool was found for this file.")
        }
        return try await withEndpoint(config, approver: hostKeyApprover) { endpoint in
            switch (config.engine, kind) {
            case (.postgres, .postgresArchive):
                var args = endpoint.postgresArguments(config) + [
                    "--dbname=\(database)", "--no-password", "--verbose",
                ]
                if options.clean { args += ["--clean", "--if-exists"] }
                if options.skipOwnership { args += ["--no-owner", "--no-privileges"] }
                if options.stopOnError { args.append("--exit-on-error") }
                args.append(source.path)
                return try await run(
                    tool, args, environment: endpoint.postgresEnvironment(config),
                    toleratesErrors: !options.stopOnError, progress: progress)
            case (.postgres, .sqlScript):
                var args = endpoint.postgresArguments(config) + ["--dbname=\(database)", "--no-password", "--quiet", "--no-psqlrc"]
                if options.stopOnError { args += ["--set", "ON_ERROR_STOP=1"] }
                return try await run(
                    tool, args, environment: endpoint.postgresEnvironment(config), input: source,
                    toleratesErrors: !options.stopOnError, progress: progress)
            case (.mysql, .sqlScript):
                let credentials = try MySQLCredentials(config: config, tool: tool)
                defer { credentials.remove() }
                var args = credentials.arguments + endpoint.mysqlArguments(config) + ["--default-character-set=utf8mb4"]
                if !options.stopOnError { args.append("--force") }
                args.append(database)
                return try await run(
                    tool, args, environment: [:], input: source,
                    toleratesErrors: !options.stopOnError, progress: progress)
            case (.mssql, .bacpac):
                let args = ["/Action:Import", "/SourceFile:\(source.path)"]
                    + endpoint.sqlPackageArguments(config, side: "Target", database: database)
                return try await run(tool, args, environment: [:], mergesOutput: true, progress: progress)
            default:
                throw DBKonnError.unsupported("A \(kind.label) cannot be restored into \(config.engine.uiName).")
            }
        }
    }

    /// The tool that restores `kind` into `engine`.
    public static func restoreTool(for engine: DbEngine, kind: RestoreSource) -> DumpToolKind? {
        switch (engine, kind) {
        case (.postgres, .postgresArchive): .pgRestore
        case (.postgres, .sqlScript): .psql
        case (.mysql, .sqlScript): .mysqlClient
        case (.mssql, .bacpac): .sqlPackage
        default: nil
        }
    }

    // MARK: - Where the tool connects

    struct ToolEndpoint {
        /// What the tool dials.
        let host: String
        let port: Int
        /// The real server name, for TLS verification through a tunnel.
        let serverName: String
        let tunneled: Bool

        func postgresArguments(_ config: ConnectionConfig) -> [String] {
            // Through a tunnel, `--host` keeps the real name (libpq verifies
            // the certificate against it) and PGHOSTADDR does the dialling.
            ["--host=\(tunneled ? serverName : host)", "--port=\(port)", "--username=\(config.username ?? "postgres")"]
        }

        func postgresEnvironment(_ config: ConnectionConfig) -> [String: String] {
            var environment = ["PGAPPNAME": "DBKonn", "PGCONNECT_TIMEOUT": "20"]
            if tunneled { environment["PGHOSTADDR"] = host }
            if let password = config.password, !password.isEmpty { environment["PGPASSWORD"] = password }
            switch config.resolvedTLS {
            case .disabled: environment["PGSSLMODE"] = "disable"
            case .prefer: environment["PGSSLMODE"] = "prefer"
            case .require: environment["PGSSLMODE"] = "require"
            case .verifyCA: environment["PGSSLMODE"] = "verify-ca"
            case .verifyFull: environment["PGSSLMODE"] = "verify-full"
            }
            if let ca = config.tls?.caCertPath, !ca.isEmpty { environment["PGSSLROOTCERT"] = expand(ca) }
            if let identity = config.resolvedClientIdentity {
                environment["PGSSLCERT"] = expand(identity.certificatePath)
                environment["PGSSLKEY"] = expand(identity.keyPath)
            }
            return environment
        }

        func mysqlArguments(_ config: ConnectionConfig) -> [String] {
            ["--host=\(host)", "--port=\(port)", "--user=\(config.username ?? "root")", "--protocol=TCP"]
        }

        /// - Parameter side: `Source` for an export, `Target` for an import.
        func sqlPackageArguments(_ config: ConnectionConfig, side: String, database: String) -> [String] {
            var args = [
                "/\(side)ServerName:tcp:\(host),\(port)", "/\(side)DatabaseName:\(database)",
                "/\(side)User:\(config.username ?? "sa")",
            ]
            // The one tool that takes a password no other way: no variable,
            // file or prompt is documented. The backup sheet says so.
            if let password = config.password, !password.isEmpty { args.append("/\(side)Password:\(password)") }
            switch config.resolvedTLS {
            case .disabled:
                args.append("/\(side)EncryptConnection:False")
            case .prefer, .require:
                args += ["/\(side)EncryptConnection:True", "/\(side)TrustServerCertificate:True"]
            case .verifyCA, .verifyFull:
                args += ["/\(side)EncryptConnection:True", "/\(side)TrustServerCertificate:False"]
                if tunneled { args.append("/\(side)HostNameInCertificate:\(serverName)") }
            }
            return args
        }
    }

    private static func withEndpoint<T: Sendable>(
        _ config: ConnectionConfig, approver: HostKeyApprover?, _ body: (ToolEndpoint) async throws -> T
    ) async throws -> T {
        let config = try await MSSQLAddress.normalize(config, tunneled: config.ssh != nil)
        let realHost = Endpoint.unbracketed(config.resolvedHost)
        guard let ssh = config.ssh else {
            return try await body(ToolEndpoint(host: realHost, port: Int(config.resolvedPort), serverName: realHost, tunneled: false))
        }
        let tunnel = try await SSHTunnel.open(ssh, targetHost: realHost, targetPort: Int(config.resolvedPort), approver: approver)
        do {
            let result = try await body(ToolEndpoint(host: "127.0.0.1", port: tunnel.localPort, serverName: realHost, tunneled: true))
            await tunnel.close()
            return result
        } catch {
            await tunnel.close()
            throw error
        }
    }

    static func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }

    // MARK: - Running a tool

    /// Run `tool`, streaming its stderr as progress and, with `input`,
    /// feeding that file to its stdin with a running fraction. Cancelling the
    /// task terminates the tool.
    ///
    /// - Parameter mergesOutput: the tool reports on stdout.
    /// - Parameter toleratesErrors: failed statements were asked to be skipped,
    ///   so they are counted and returned rather than thrown.
    @discardableResult
    static func run(
        _ tool: DumpTool, _ arguments: [String], environment: [String: String], input: URL? = nil,
        mergesOutput: Bool = false, toleratesErrors: Bool = false, progress: @escaping Progress
    ) async throws -> Int {
        // A tool that exits early closes its stdin; writing to it must
        // report an error, not kill DBKonn with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)

        let process = Process()
        process.executableURL = tool.url
        process.arguments = arguments
        var env = DumpToolLocator.environment()
        env.merge(environment) { $1 }
        env["LC_ALL"] = env["LC_ALL"] ?? "en_US.UTF-8"
        process.environment = env

        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = mergesOutput ? errors : FileHandle.nullDevice
        let log = ToolLog()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            for line in log.append(data) { progress(.log(line)) }
        }

        var feeder: Thread?
        if let input {
            let stdin = Pipe()
            process.standardInput = stdin
            let total = (try? FileManager.default.attributesOfItem(atPath: input.path)[.size] as? Int64) ?? 0
            guard let reader = try? FileHandle(forReadingFrom: input) else {
                throw DBKonnError.storage("Could not read \(input.lastPathComponent)")
            }
            feeder = Thread {
                defer {
                    try? reader.close()
                    try? stdin.fileHandleForWriting.close()
                }
                var sent: Int64 = 0
                var lastReported = -1
                while let chunk = try? reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    guard (try? stdin.fileHandleForWriting.write(contentsOf: chunk)) != nil else { return }
                    sent += Int64(chunk.count)
                    let percent = total > 0 ? Int(sent * 100 / total) : 0
                    if percent != lastReported {
                        lastReported = percent
                        progress(.fraction(Double(percent) / 100))
                    }
                }
            }
        }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { process in continuation.resume(returning: process.terminationStatus) }
                do {
                    try process.run()
                    feeder?.start()
                    // Cancelled before it was running: `onCancel` missed it.
                    if Task.isCancelled { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: DBKonnError.driver("Could not start \(tool.name): \(error.localizedDescription)"))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        errors.fileHandleForReading.readabilityHandler = nil
        if let rest = try? errors.fileHandleForReading.readToEnd() {
            for line in log.append(rest) { progress(.log(line)) }
        }
        try Task.checkCancellation()
        // pg_restore exits 1 both when it skipped errors, which it then sums
        // up, and when it could not start at all.
        let skipped = toleratesErrors ? log.errorCount : 0
        let finished = status == 0
            || (status == 1 && log.tail.contains { $0.contains("errors ignored on restore") })
        guard finished else { throw failure(tool, status: status, log: log.tail) }
        return skipped
    }

    private static func failure(_ tool: DumpTool, status: Int32, log: [String]) -> DBKonnError {
        let errors = log.filter { $0.localizedCaseInsensitiveContains("error") || $0.contains("FATAL") }
        let shown = (errors.isEmpty ? log : errors).suffix(8).joined(separator: "\n")
        var message = "\(tool.name) failed (exit \(status))\(shown.isEmpty ? "" : ":\n\(shown)")"
        if shown.contains("server version mismatch") {
            message += "\n\nThis \(tool.name) (\(tool.version)) is older than the server. Install a newer one with `brew install libpq`, or choose one in the backup sheet."
        } else if shown.contains("COLUMN_STATISTICS") {
            message += "\n\nThis mysqldump is newer than the server. Use the server's own version, or MariaDB's mariadb-dump."
        }
        return .driver(message)
    }
}

/// Collects a tool's stderr into lines, keeping the last few for the error.
private final class ToolLog: @unchecked Sendable {
    private let lock = NSLock()
    private var partial = Data()
    private var lines: [String] = []
    private var errors = 0

    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        partial.append(data)
        var complete: [String] = []
        while let newline = partial.firstIndex(of: 0x0A) {
            let line = String(decoding: partial[partial.startIndex..<newline], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            partial.removeSubrange(partial.startIndex...newline)
            guard !line.isEmpty else { continue }
            complete.append(line)
        }
        lines += complete
        // `psql:<stdin>:3: ERROR:`, `ERROR 1146 (42S02) at line 3`,
        // `pg_restore: error:`.
        errors += complete.count { $0.contains("ERROR:") || $0.hasPrefix("ERROR ") || $0.hasPrefix("pg_restore: error: could not execute") }
        if lines.count > 60 { lines.removeFirst(lines.count - 60) }
        return complete
    }

    var errorCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return errors
    }

    var tail: [String] {
        lock.lock()
        defer { lock.unlock() }
        let rest = String(decoding: partial, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? lines : lines + [rest]
    }
}

/// The MySQL password and TLS settings, in a private options file the tool
/// reads with `--defaults-extra-file` (which must be its first argument).
/// `MYSQL_PWD` is deprecated, and `--password=` shows up in `ps`.
private struct MySQLCredentials {
    let file: URL

    init(config: ConnectionConfig, tool: DumpTool) throws {
        var lines = ["[client]"]
        if let password = config.password, !password.isEmpty {
            // Quoted, with the option-file escapes for `\` and `"`.
            let escaped = password.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            lines.append("password=\"\(escaped)\"")
        }
        let policy = config.resolvedTLS
        if tool.isMariaDB {
            // MariaDB 11.4+ clients verify certificates by default, which a
            // self-signed server fails under Prefer/Require.
            switch policy {
            case .disabled: lines.append("skip-ssl")
            case .prefer, .require: lines += ["ssl", "disable-ssl-verify-server-cert"]
            case .verifyCA, .verifyFull: lines += ["ssl", "ssl-verify-server-cert"]
            }
        } else {
            let mode = switch policy {
            case .disabled: "DISABLED"
            case .prefer: "PREFERRED"
            case .require: "REQUIRED"
            case .verifyCA: "VERIFY_CA"
            case .verifyFull: "VERIFY_IDENTITY"
            }
            lines.append("ssl-mode=\(mode)")
            // caching_sha2_password without TLS needs the server's key; the
            // app's own driver asks for it too. `loose` for older clients.
            if policy == .disabled || policy == .prefer { lines.append("loose-get-server-public-key") }
        }
        if let ca = config.tls?.caCertPath, !ca.isEmpty { lines.append("ssl-ca=\(BackupRunner.expand(ca))") }
        if let identity = config.resolvedClientIdentity {
            lines.append("ssl-cert=\(BackupRunner.expand(identity.certificatePath))")
            lines.append("ssl-key=\(BackupRunner.expand(identity.keyPath))")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dbkonn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        file = directory.appendingPathComponent("client.cnf")
        guard FileManager.default.createFile(
            atPath: file.path, contents: Data((lines.joined(separator: "\n") + "\n").utf8),
            attributes: [.posixPermissions: 0o600])
        else { throw DBKonnError.storage("Could not write the MySQL options file") }
    }

    var arguments: [String] { ["--defaults-extra-file=\(file.path)"] }

    func remove() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
}
