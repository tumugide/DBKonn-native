import Foundation

/// A sort key for keyset (cursor) pagination: the stable ordering column and
/// the value of that column on the last row of the previous page.
public struct Keyset: Sendable, Equatable {
    /// Stable column used for the keyset comparison. Always a single-column
    /// primary key or unique index — never a nullable column.
    public var column: String
    /// Value of ``column`` on the last row of the previous page.
    public var value: RowValue
    /// Whether the comparison is `>` (ascending) or `<` (descending).
    public var ascending: Bool

    public init(column: String, value: RowValue, ascending: Bool) {
        self.column = column
        self.value = value
        self.ascending = ascending
    }

    /// The comparison operator for this cursor.
    public var comparisonOperator: String { ascending ? ">" : "<" }
}

/// Pagination parameters.
public struct PageRequest: Sendable, Equatable {
    public var limit: UInt64
    public var offset: UInt64
    public var orderBy: String?
    public var orderDesc: Bool
    /// Optional keyset cursor. When present the driver pages with
    /// `AND col OP value ORDER BY col LIMIT n` instead of `OFFSET`, avoiding the
    /// cost of re-scanning the accumulated offset rows on deep pages.
    public var keyset: Keyset?

    public init(
        limit: UInt64 = 100,
        offset: UInt64 = 0,
        orderBy: String? = nil,
        orderDesc: Bool = false,
        keyset: Keyset? = nil
    ) {
        self.limit = limit
        self.offset = offset
        self.orderBy = orderBy
        self.orderDesc = orderDesc
        self.keyset = keyset
    }

    public static let `default` = PageRequest()

    /// The 50,000-row page size the UI offers for "load everything". Requires
    /// an explicit confirm in the UI before it is ever requested.
    public static let loadAllLimit: UInt64 = 50_000
}
