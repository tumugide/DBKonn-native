import DBKonnCore
import Foundation
import Testing

@testable import DBKonnUIModel

@Suite("Query limits")
struct QueryLimitsTests {
    static func result(_ n: Int) -> QueryResult {
        QueryResult(
            columns: [ColumnInfo(name: "id", dataType: "integer", nullable: false, isPrimaryKey: true)],
            rows: (0..<n).map { [.integer(Int64($0))] }, rowCount: n)
    }

    @Test("cap truncates and reports the original total")
    func caps() {
        let (r, total) = QueryLimits.capped(Self.result(50), cap: 10)
        #expect(r.rows.count == 10 && r.rowCount == 10 && total == 50)
    }

    @Test("a result the driver already truncated is reported as capped")
    func driverTruncated() {
        var driverResult = Self.result(10)
        driverResult.truncated = true
        let (r, total) = QueryLimits.capped(driverResult, cap: 10)
        #expect(r.rows.count == 10 && total == 10)
        #expect(QueryLimits.capped(Self.result(50), cap: 10).result.truncated)
    }

    @Test("under the cap, or cap 0, leaves the result alone")
    func untouched() {
        #expect(QueryLimits.capped(Self.result(5), cap: 10).total == nil)
        #expect(QueryLimits.capped(Self.result(50), cap: 0).result.rows.count == 50)
    }

    @Test("a statement past the deadline is cancelled with a clear message")
    func timeout() async {
        do {
            _ = try await Deadline.run(.milliseconds(50), onTimeout: QueryTimedOut(seconds: 1)) {
                try await Task.sleep(for: .seconds(10))
                return 1
            }
            Issue.record("expected timeout")
        } catch let error as QueryTimedOut {
            #expect(QueryLimits.timeoutMessage(seconds: error.seconds).contains("timed out after 1s"))
        } catch {
            Issue.record("wrong error \(error)")
        }
    }
}
