import DBKonnCore
import Foundation

/// The SQL editor's safety limits: how long a statement may run and how many
/// rows of a result are kept. Changed in the Settings window, stored in
/// UserDefaults, and read at the start of each run; `0` means no limit.
public enum QueryLimits {
    public static let timeoutKey = "dbkonn.queryTimeoutSeconds"
    public static let rowCapKey = "dbkonn.queryRowCap"
    public static let defaultTimeoutSeconds = 60
    public static let defaultRowCap = 10_000
    public static let timeoutChoices = [15, 30, 60, 300, 900, 0]
    public static let rowCapChoices = [1_000, 10_000, 100_000, 1_000_000, 0]

    public static var timeoutSeconds: Int {
        get { read(timeoutKey, defaultTimeoutSeconds) }
        set { UserDefaults.standard.set(max(0, newValue), forKey: timeoutKey) }
    }

    public static var rowCap: Int {
        get { read(rowCapKey, defaultRowCap) }
        set { UserDefaults.standard.set(max(0, newValue), forKey: rowCapKey) }
    }

    private static func read(_ key: String, _ fallback: Int) -> Int {
        guard let value = UserDefaults.standard.object(forKey: key) as? Int, value >= 0 else { return fallback }
        return value
    }

    /// `choices` for a picker, with `current` added when it is not one of them
    /// (set with `defaults write`, say) so the picker can still show it. No
    /// limit stays last.
    public static func options(_ choices: [Int], including current: Int) -> [Int] {
        guard !choices.contains(current) else { return choices }
        return (choices + [current]).sorted { ($0 == 0 ? Int.max : $0) < ($1 == 0 ? Int.max : $1) }
    }

    public static func timeoutMessage(seconds: Int) -> String {
        "Query timed out after \(seconds)s and was cancelled. Raise the timeout in Settings (⌘,) if it needs longer."
    }

    public static func label(seconds: Int) -> String {
        seconds == 0 ? "No timeout" : seconds >= 60 && seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds) s"
    }

    public static func label(rows: Int) -> String {
        rows == 0 ? "No row cap" : "\(rows.formatted()) rows"
    }

    /// Keeps at most `cap` rows (`0` = all). `total` is non-nil only when rows
    /// were dropped: the row count before truncation, or, when the driver
    /// already stopped at the cap (``QueryResult/truncated``), the rows kept.
    public static func capped(_ result: QueryResult, cap: Int) -> (result: QueryResult, total: Int?) {
        if result.truncated { return (result, result.rows.count) }
        guard cap > 0, result.rows.count > cap else { return (result, nil) }
        var out = result
        out.rows = Array(result.rows.prefix(cap))
        out.rowCount = cap
        out.truncated = true
        return (out, result.rows.count)
    }
}
