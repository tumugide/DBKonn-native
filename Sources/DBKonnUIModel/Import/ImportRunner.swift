import DBKonnCore
import Foundation

// MARK: - Job

/// Everything the import runner needs to load one file.
public struct ImportJob: Sendable {
    public struct ExistingTarget: Sendable {
        public var schema: String?
        public var table: String
        public var columns: [ColumnInfo]
        public var mapping: ImportMapping
        public var mode: ImportConflictMode
        public var keyColumns: [String]

        public init(
            schema: String?, table: String, columns: [ColumnInfo], mapping: ImportMapping,
            mode: ImportConflictMode = .insert, keyColumns: [String] = []
        ) {
            self.schema = schema
            self.table = table
            self.columns = columns
            self.mapping = mapping
            self.mode = mode
            self.keyColumns = keyColumns
        }
    }

    public enum Target: Sendable {
        case existing(ExistingTarget)
        case newTable(NewTableSpec)
    }

    public enum ErrorPolicy: String, Sendable, CaseIterable, Identifiable {
        /// The first error ends the import.
        case abort
        /// Rows that fail are skipped and listed; the rest load.
        case skipBadRows

        public var id: String { rawValue }
    }

    public var url: URL
    public var format: ImportFormat
    public var parse: ImportParseOptions
    public var target: Target
    public var batchSize: Int
    /// Wrap the load in one transaction, rolled back if it fails.
    public var useTransaction: Bool
    public var onError: ErrorPolicy
    /// Stop after this many rows; `nil` for all (up to ``ImportLimits/maxRows``).
    public var rowLimit: Int?

    public init(
        url: URL, format: ImportFormat, parse: ImportParseOptions, target: Target, batchSize: Int = 500,
        useTransaction: Bool = true, onError: ErrorPolicy = .abort, rowLimit: Int? = nil
    ) {
        self.url = url
        self.format = format
        self.parse = parse
        self.target = target
        self.batchSize = batchSize
        self.useTransaction = useTransaction
        self.onError = onError
        self.rowLimit = rowLimit
    }

    /// The table the rows end up in.
    public var tableName: String {
        switch target {
        case .existing(let t): t.table
        case .newTable(let spec): spec.name
        }
    }

    public var schemaName: String? {
        switch target {
        case .existing(let t): t.schema
        case .newTable(let spec): spec.schema
        }
    }
}

// MARK: - Progress and result

public struct ImportProgress: Sendable, Equatable {
    public var rowsRead = 0
    public var rowsWritten = 0
    public var rowsFailed = 0
    /// How much of the file has been read, 0...1.
    public var fraction = 0.0

    public init(rowsRead: Int = 0, rowsWritten: Int = 0, rowsFailed: Int = 0, fraction: Double = 0) {
        self.rowsRead = rowsRead
        self.rowsWritten = rowsWritten
        self.rowsFailed = rowsFailed
        self.fraction = fraction
    }
}

/// A row, a range of rows, or a script statement that did not load.
public struct ImportFailure: Sendable, Equatable {
    /// 1-based data row, when the failure is tied to one.
    public var row: Int?
    public var message: String

    public init(row: Int?, message: String) {
        self.row = row
        self.message = message
    }

    public var line: String { row.map { "Row \($0): \(message)" } ?? message }
}

public struct ImportResult: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case completed
        case cancelled
        case failed(String)
    }

    public var outcome: Outcome = .completed
    public var rowsRead = 0
    /// Rows the database reports as written.
    public var rowsWritten = 0
    /// Rows that failed and were skipped (or, with abort, the one that stopped it).
    public var rowsFailed = 0
    /// Rows the database left alone because their key already existed.
    public var duplicatesSkipped = 0
    public var failures: [ImportFailure] = []
    /// Failures beyond the ones kept in ``failures``.
    public var failuresNotListed = 0
    public var createdTable: String?
    /// The load was undone: nothing it wrote remains.
    public var rolledBack = false
    public var stoppedAtLimit = false
    /// Fields past the last column, dropped.
    public var droppedFields = 0
    public var scriptBatches = 0
    public var elapsed: TimeInterval = 0

    public init() {}

    static let maxListedFailures = 1000

    mutating func record(_ failure: ImportFailure) {
        if failures.count < Self.maxListedFailures { failures.append(failure) } else { failuresNotListed += 1 }
    }

    public var isSuccess: Bool { outcome == .completed }

    /// One line for the status bar.
    public var headline: String {
        switch outcome {
        case .completed:
            if scriptBatches > 0 { return "Ran \(scriptBatches.formatted()) statement(s)" + (failures.isEmpty ? "" : ", \(failures.count) failed") }
            return "Imported \(rowsWritten.formatted()) row(s)" + (rowsFailed > 0 ? ", \(rowsFailed.formatted()) skipped" : "")
        case .cancelled:
            return rolledBack ? "Cancelled; nothing was imported" : "Cancelled after \(rowsWritten.formatted()) row(s)"
        case .failed:
            return rolledBack ? "Import failed; nothing was imported" : "Import failed after \(rowsWritten.formatted()) row(s)"
        }
    }

    /// Text for the clipboard: the summary and every listed failure.
    public func report(table: String, file: String) -> String {
        var lines = ["\(headline) — \(file) → \(table)"]
        if case .failed(let message) = outcome { lines.append(message) }
        if let createdTable { lines.append("Created table \(createdTable).") }
        if scriptBatches == 0 {
            lines.append("Rows read: \(rowsRead.formatted()); written: \(rowsWritten.formatted()); failed: \(rowsFailed.formatted()).")
        }
        if duplicatesSkipped > 0 { lines.append("Skipped as duplicates: \(duplicatesSkipped.formatted()).") }
        if droppedFields > 0 { lines.append("Fields beyond the known columns were dropped in \(droppedFields.formatted()) record(s).") }
        if stoppedAtLimit { lines.append("Stopped at the row limit; later rows were not read.") }
        if !failures.isEmpty {
            lines.append("")
            lines.append(contentsOf: failures.map(\.line))
            if failuresNotListed > 0 { lines.append("… and \(failuresNotListed.formatted()) more.") }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Runner

public enum ImportRunner {
    /// Load the file into the target.
    ///
    /// The file streams: rows are read, checked, and written a batch at a
    /// time. Failures in the data come back in the result; this throws only
    /// when the import could not start (unreadable file, an invalid mapping,
    /// `CREATE TABLE` refused).
    public static func run(
        _ job: ImportJob, on connection: any DatabaseConnection,
        progress: @Sendable (ImportProgress) -> Void = { _ in }
    ) async throws -> ImportResult {
        let started = Date()
        let engine = connection.engine
        let reader = try ImportReader(url: job.url, format: job.format, options: job.parse)

        // Resolve what is written, and how cells are checked.
        let sourceIndexes: [Int]
        let targets: [ImportTarget]
        let builder: ImportStatementBuilder
        var createSQL: String?
        switch job.target {
        case .existing(let existing):
            if let problem = existing.mapping.problem { throw DBKonnError.query(problem) }
            var indexes: [Int] = []
            var resolved: [ImportTarget] = []
            for pair in existing.mapping.pairs {
                guard let column = existing.columns.first(where: { $0.name.caseInsensitiveCompare(pair.target) == .orderedSame })
                else { throw DBKonnError.query("\(existing.table) has no column named \(pair.target).") }
                indexes.append(pair.source)
                resolved.append(ImportTarget(column: column))
            }
            sourceIndexes = indexes
            targets = resolved
            builder = ImportStatementBuilder(
                engine: engine, schema: existing.schema, table: existing.table, columns: resolved.map(\.name),
                mode: existing.mode, keyColumns: existing.keyColumns)
        case .newTable(let spec):
            if let problem = spec.problem { throw DBKonnError.query(problem) }
            let included = spec.included
            sourceIndexes = included.map(\.sourceIndex)
            targets = included.map(\.target)
            builder = ImportStatementBuilder(
                engine: engine, schema: spec.schema, table: spec.name, columns: included.map(\.name))
            createSQL = ImportCreateTable.sql(engine: engine, spec: spec)
        }
        if let problem = builder.problem { throw DBKonnError.query(problem) }
        let converter = ImportRowConverter(sourceIndexes: sourceIndexes, targets: targets)

        var result = ImportResult()
        if let createSQL {
            // Before the transaction: MySQL commits implicitly on DDL.
            _ = try await connection.execute(sql: createSQL)
            result.createdTable = job.tableName
        }

        let inUserTransaction = await connection.isInTransaction
        var ownTransaction = job.useTransaction && !inUserTransaction
        var cancelledAtStart = false
        if ownTransaction {
            do { try await connection.beginTransaction() } catch is CancellationError {
                ownTransaction = false
                cancelledAtStart = true
            }
        }
        let useSavepoints = job.onError == .skipBadRows && (ownTransaction || inUserTransaction)
        let perStatement = builder.rowsPerStatement(requested: job.batchSize)
        let limit = min(job.rowLimit ?? Int.max, ImportLimits.maxRows)

        var state = RunState(result: result)
        state.cancelled = cancelledAtStart
        do {
            if cancelledAtStart { throw CancellationError() }
            readLoop: while state.result.rowsRead < limit {
                try Task.checkCancellation()
                let want = min(perStatement, limit - state.result.rowsRead)
                let rows = try reader.read(max: want)
                if rows.isEmpty { break }
                let firstRow = state.result.rowsRead + 1
                state.result.rowsRead += rows.count

                var good: [(row: Int, cells: [RowValue])] = []
                for (offset, row) in rows.enumerated() {
                    switch converter.convert(row) {
                    case .converted(let cells): good.append((firstRow + offset, cells))
                    case .rejected(let errors):
                        let failure = ImportFailure(
                            row: firstRow + offset,
                            message: errors.map { "\($0.column): \($0.message)" }.joined(separator: "; "))
                        state.result.rowsFailed += 1
                        state.result.record(failure)
                        if job.onError == .abort {
                            state.abortMessage = "Row \(failure.row ?? 0): \(failure.message)"
                            break readLoop
                        }
                    }
                }
                if !good.isEmpty {
                    try await write(
                        good, builder: builder, on: connection, useSavepoints: useSavepoints, policy: job.onError,
                        state: &state)
                    if state.abortMessage != nil { break readLoop }
                }
                progress(ImportProgress(
                    rowsRead: state.result.rowsRead, rowsWritten: state.result.rowsWritten,
                    rowsFailed: state.result.rowsFailed, fraction: reader.fractionRead))
            }
            if state.abortMessage == nil, state.result.rowsRead >= limit, try !reader.read(max: 1).isEmpty {
                state.result.stoppedAtLimit = true
            }
        } catch is CancellationError {
            state.cancelled = true
        } catch {
            state.abortMessage = error.userMessage
        }

        var final = state.result
        final.droppedFields = reader.overflowRecords
        if let message = state.abortMessage {
            final.outcome = .failed(message)
        } else if state.cancelled {
            final.outcome = .cancelled
        }
        if ownTransaction {
            if final.outcome == .completed {
                do { try await connection.commitTransaction() } catch {
                    await shielded { try await connection.rollbackTransaction() }
                    final.outcome = .failed("Commit failed: \(error.userMessage)")
                    final.rolledBack = true
                }
            } else {
                await shielded { try await connection.rollbackTransaction() }
                final.rolledBack = true
            }
        }
        if final.rolledBack {
            final.rowsWritten = 0
            // A table this import created, with nothing in it, is not left behind.
            if final.createdTable != nil {
                let drop = ImportCreateTable.dropSQL(engine: engine, schema: job.schemaName, table: job.tableName)
                if await shielded({ _ = try await connection.execute(sql: drop) }) { final.createdTable = nil }
            }
        }
        final.elapsed = Date().timeIntervalSince(started)
        progress(ImportProgress(
            rowsRead: final.rowsRead, rowsWritten: final.rowsWritten, rowsFailed: final.rowsFailed, fraction: 1))
        return final
    }

    /// Run cleanup that must happen even when the import was cancelled: a
    /// cancelled task would otherwise have the rollback refused. `true` if it succeeded.
    @discardableResult
    private static func shielded(_ work: @escaping @Sendable () async throws -> Void) async -> Bool {
        await Task { (try? await work()) != nil }.value
    }

    private struct RunState {
        var result: ImportResult
        var abortMessage: String?
        var cancelled = false
    }

    /// Write `rows` as one statement. If it fails and bad rows are being
    /// skipped, halve the batch until the failing rows are found.
    private static func write(
        _ rows: [(row: Int, cells: [RowValue])], builder: ImportStatementBuilder,
        on connection: any DatabaseConnection, useSavepoints: Bool, policy: ImportJob.ErrorPolicy,
        state: inout RunState
    ) async throws {
        let engine = builder.engine
        let statement = builder.statement(rows: rows.map(\.cells))
        do {
            if useSavepoints { _ = try await connection.execute(sql: ImportSavepoint.create(engine)) }
            let outcome = try await connection.execute(sql: statement.sql, binds: statement.binds)
            if useSavepoints, let release = ImportSavepoint.release(engine) {
                _ = try await connection.execute(sql: release)
            }
            let affected = Int(outcome.affectedRows ?? UInt64(rows.count))
            state.result.rowsWritten += affected
            if builder.mode == .ignoreDuplicates { state.result.duplicatesSkipped += max(0, rows.count - affected) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if useSavepoints {
                let rollback = ImportSavepoint.rollback(engine)
                await shielded { _ = try await connection.execute(sql: rollback) }
            }
            if policy == .abort {
                let range = rows.count == 1
                    ? "Row \(rows[0].row)" : "Rows \(rows[0].row)–\(rows[rows.count - 1].row)"
                state.result.rowsFailed += rows.count
                state.result.record(ImportFailure(row: nil, message: "\(range): \(error.userMessage)"))
                state.abortMessage = "\(range): \(error.userMessage)"
                return
            }
            if rows.count == 1 {
                state.result.rowsFailed += 1
                state.result.record(ImportFailure(row: rows[0].row, message: error.userMessage))
                return
            }
            let middle = rows.count / 2
            try await write(
                Array(rows[..<middle]), builder: builder, on: connection, useSavepoints: useSavepoints,
                policy: policy, state: &state)
            try await write(
                Array(rows[middle...]), builder: builder, on: connection, useSavepoints: useSavepoints,
                policy: policy, state: &state)
        }
    }

    // MARK: Scripts

    /// Run a `.sql` file statement by statement through ``SQLScriptRunner``.
    /// The script is held in memory (so it is capped at ``ImportLimits/maxScriptBytes``);
    /// it is not wrapped in a transaction, since it may manage its own.
    public static func runScript(
        url: URL, encoding: ImportEncoding, stopOnError: Bool, on connection: any DatabaseConnection,
        progress: @Sendable @escaping (ImportProgress) -> Void = { _ in }
    ) async throws -> ImportResult {
        let started = Date()
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= ImportLimits.maxScriptBytes else {
            throw DBKonnError.query(
                "\(url.lastPathComponent) is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)); "
                    + "scripts over \(ImportLimits.maxScriptBytes / 1_048_576) MB should be run with the database's own client "
                    + "(psql, mysql, sqlcmd, sqlite3).")
        }
        let data = try Data(contentsOf: url)
        let text: String
        switch encoding {
        case .utf8: text = String(decoding: data, as: UTF8.self)
        case .utf16: text = String(data: data, encoding: .utf16) ?? String(decoding: data, as: UTF8.self)
        case .windows1252: text = String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? ""
        }
        let batches = SQLScriptRunner.batches(text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text, engine: connection.engine)
        var result = ImportResult()
        result.scriptBatches = batches.count
        do {
            let failures = try await SQLScriptRunner.run(batches, on: connection, stopOnError: stopOnError) { done, total in
                progress(ImportProgress(rowsRead: done, fraction: Double(done) / Double(max(total, 1))))
            }
            for failure in failures { result.record(ImportFailure(row: nil, message: failure)) }
            result.rowsFailed = failures.count
        } catch is CancellationError {
            result.outcome = .cancelled
        } catch {
            result.outcome = .failed(error.userMessage)
            result.rowsFailed = 1
        }
        result.elapsed = Date().timeIntervalSince(started)
        return result
    }
}
