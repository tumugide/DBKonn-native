import Foundation

/// The outcome of executing a statement.
///
/// Note that a statement which *fails* is represented by ``error`` being set
/// rather than by a thrown error, because the SQL editor renders a failed
/// statement as an inline result tab rather than an alert. Errors thrown out of
/// the engine are reserved for failures that prevent a result from existing at
/// all (connection lost, unsupported operation).
public struct QueryResult: Sendable, Equatable {
    public var columns: [ColumnInfo]
    public var rows: [[RowValue]]
    public var rowCount: Int
    public var executionTimeMs: UInt64
    public var error: String?
    /// Rows affected by an `INSERT` / `UPDATE` / `DELETE`.
    ///
    /// `0` after an `UPDATE` means no row matched — that is an
    /// optimistic-concurrency conflict, not an error, and the UI must say so.
    public var affectedRows: UInt64?
    /// `true` when the driver stopped reading at a row cap, so more rows
    /// existed than ``rows`` holds.
    public var truncated: Bool

    public init(
        columns: [ColumnInfo] = [],
        rows: [[RowValue]] = [],
        rowCount: Int = 0,
        executionTimeMs: UInt64 = 0,
        error: String? = nil,
        affectedRows: UInt64? = nil,
        truncated: Bool = false
    ) {
        self.columns = columns
        self.rows = rows
        self.rowCount = rowCount
        self.executionTimeMs = executionTimeMs
        self.error = error
        self.affectedRows = affectedRows
        self.truncated = truncated
    }

    public static func empty() -> QueryResult { QueryResult() }

    public static func withError(_ message: String, elapsed: Duration = .zero) -> QueryResult {
        QueryResult(executionTimeMs: elapsed.millisecondsUInt64, error: message)
    }

    public static func fromDuration(_ elapsed: Duration) -> QueryResult {
        QueryResult(executionTimeMs: elapsed.millisecondsUInt64)
    }

    public var succeeded: Bool { error == nil }

    /// Rows that produced no result set, e.g. a DDL statement or a write.
    public var isEmptyResult: Bool { succeeded && columns.isEmpty }

    /// This result, or a thrown error if one is present.
    public func throwingIfFailed() throws -> QueryResult {
        if let error {
            throw DBKonnError.query(error)
        }
        return self
    }
}

extension Duration {
    /// Milliseconds as a `UInt64`, clamping negatives to zero and saturating
    /// on overflow rather than trapping.
    public var millisecondsUInt64: UInt64 {
        let (seconds, attoseconds) = components
        // A negative duration has a negative `seconds` component. Sub-second
        // durations have `seconds == 0` and must still report their
        // milliseconds — most queries finish in under a second.
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let sub = UInt64(attoseconds / 1_000_000_000_000_000)
        let ms = UInt64(seconds).multipliedReportingOverflow(by: 1_000)
        guard !ms.overflow else { return .max }
        let total = ms.partialValue.addingReportingOverflow(sub)
        return total.overflow ? .max : total.partialValue
    }
}
