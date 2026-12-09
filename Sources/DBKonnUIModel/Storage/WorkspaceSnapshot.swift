import DBKonnCore
import Foundation

/// What was open when DBKonn quit: each connected session's database,
/// schema, and tabs, restored at the next launch.
///
/// The same shape as the frontend's `dbkonn-session` (`session.ts`), minus
/// what cannot or should not survive a restart: result sets, in-progress row
/// edits, and secrets. A connection the user disconnected is not in it.
public struct WorkspaceSnapshot: Codable, Sendable, Equatable {
    public var activeConnectionID: String?
    public var sessions: [Session]

    public struct Session: Codable, Sendable, Equatable {
        public var connectionID: String
        public var database: String?
        public var schema: String?
        public var activeTabIndex: Int?
        public var tabs: [Tab]
    }

    public enum Tab: Codable, Sendable, Equatable {
        case table(TableState)
        case query(title: String, sql: String)
    }

    public struct TableState: Codable, Sendable, Equatable {
        public var schema: String?
        public var name: String
        public var kind: ObjectKind
        public var orderBy: String?
        public var orderDesc: Bool
        public var pageSize: Int
        public var filterRules: [FilterRule]
        /// Absent in workspaces saved before the search field existed.
        public var quickSearch: QuickSearch?
    }

    /// `workspace.json` in Application Support.
    public static var fileURL: URL { AppSupport.directory.appendingPathComponent("workspace.json") }

    /// Restoring is best-effort, as it was in `session.ts`: a missing or
    /// unreadable file just means starting with nothing open.
    public static func load(from url: URL = fileURL) -> WorkspaceSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WorkspaceSnapshot.self, from: data)
    }

    public func save(to url: URL = Self.fileURL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}
