import DBKonnCore
import Foundation

/// Where DBKonn keeps its files: `~/Library/Application Support/DBKonn`, the
/// same directory the Rust app used, so existing data is picked up as-is.
public enum AppSupport {
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DBKonn", isDirectory: true)
    }
}

/// A JSON array persisted to one file.
///
/// Two reliability rules carried over from the Rust app:
///
/// * **Writes are atomic** — temp file plus rename — so a crash mid-write
///   leaves the previous good file rather than a truncated one.
/// * **A parse failure is surfaced, never swallowed.** Treating a corrupt file
///   as empty once made every saved connection silently vanish; now the error
///   names the file and it is left untouched.
///
/// Access is serialized by the actor, replacing the Rust `WRITE_LOCK`.
public actor JSONFileStore<Element: Codable & Sendable> {
    public let url: URL
    private let what: String

    public init(url: URL, describing what: String) {
        self.url = url
        self.what = what
    }

    public func load() throws -> [Element] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DBKonnError.storage("Reading \(url.path): \(error.localizedDescription)")
        }
        do {
            return try JSONDecoder().decode([Element].self, from: data)
        } catch {
            throw DBKonnError.storage(
                "\(url.path) is corrupt (\(error)). It has not been modified; fix or remove it to recover your \(what).")
        }
    }

    public func save(_ elements: [Element]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let data = try encoder.encode(elements)
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // `.atomic` writes a temporary file and renames it over the target.
            try data.write(to: url, options: [.atomic])
        } catch {
            throw DBKonnError.storage("Writing \(url.path): \(error.localizedDescription)")
        }
    }

    /// Load, apply `change`, save — one serialized read-modify-write, so two
    /// concurrent edits cannot clobber each other.
    public func update(_ change: @Sendable (inout [Element]) throws -> Void) throws {
        var elements = try load()
        try change(&elements)
        try save(elements)
    }
}

extension JSONFileStore where Element == ConnectionConfig {
    /// `connections.json`.
    public static var connections: JSONFileStore<ConnectionConfig> {
        JSONFileStore(url: AppSupport.directory.appendingPathComponent("connections.json"), describing: "connections")
    }
}

extension JSONFileStore where Element == SavedQuery {
    /// `saved_queries.json`.
    public static var savedQueries: JSONFileStore<SavedQuery> {
        JSONFileStore(url: AppSupport.directory.appendingPathComponent("saved_queries.json"), describing: "saved queries")
    }
}
