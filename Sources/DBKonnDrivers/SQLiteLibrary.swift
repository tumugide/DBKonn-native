import SQLite3

/// The system SQLite library, linked through the SDK's `SQLite3` module. No
/// C package or bundled amalgamation is involved, so this builds with the
/// Command Line Tools alone.
public enum SQLiteLibrary {
    /// The linked library's version, e.g. `3.51.0`. Shown in the About panel
    /// and recorded in bug reports, since SQLite behaviour varies by version.
    public static var version: String { String(cString: sqlite3_libversion()) }

    /// Whether the library was built thread-safe. The driver relies on this:
    /// each connection actor runs on the cooperative pool, not one thread.
    public static var isThreadSafe: Bool { sqlite3_threadsafe() != 0 }
}
