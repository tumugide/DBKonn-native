# DBKonn Native

A pure-Swift, native macOS rewrite of [DBKonn](../DBKonn), the database client
for PostgreSQL, MySQL/MariaDB, SQLite, and SQL Server. No webview, no Rust, no
JavaScript, no C database libraries.

> **Status:** all four drivers — SQLite, PostgreSQL, MySQL/MariaDB, SQL
> Server — plus SSH tunnels (with host-key verification) and TLS are built.
> SQLite is fully tested; the Postgres suite has an open crash to diagnose;
> the MySQL, SQL Server, and SSH suites are written but not yet run. The app
> (connection rail, schema sidebar, grid with record editor and filters, SQL
> editor, structure editing, 7 themes, export in 7 formats, CSV import,
> workspace restore) is awaiting manual testing. See [`PLAN.md`](PLAN.md) for
> the roadmap and progress log.

## Requirements

- macOS 14+
- Swift 6.2+ — the **Command Line Tools alone are enough** to build and test
  everything. Signed releases need full Xcode.

## Build and test

```sh
swift build                       # all targets, including the app executable
swift test                        # every unit test
swift test --filter SQLValidator  # one suite
swift run DBKonnApp               # launch the app
xcodegen generate                 # refresh DBKonn.xcodeproj after adding files
```

`swift test` works under the Command Line Tools because `Package.swift`
points the test targets at the CLT's Swift Testing macro plugin, which SwiftPM
does not find on its own. Under Xcode that workaround switches itself off.

## Layout

| Path | What |
|---|---|
| `Sources/DBKonnCore` | Models, SQL engine, errors. No dependencies, no UI. |
| `Sources/DBKonnDrivers` | Wire-protocol drivers: PostgresNIO, MySQLNIO, TDSNIO, system SQLite, NIOSSH tunnels. |
| `Sources/DBKonnUIModel` | App logic with no view code, so it is unit-testable. Never imports AppKit/SwiftUI. |
| `Sources/DBKonnApp` | SwiftUI/AppKit macOS shell. |
| `Tests/` | Swift Testing suites. Each Rust port names its original test. |
| `Vendor/tds-nio` | Patched copy of the SQL Server driver — see its [`VENDORED.md`](Vendor/tds-nio/VENDORED.md). |
| `project.yml` | XcodeGen spec for the signed `.app` (needs Xcode). |

## Compatibility with the Rust app

DBKonn Native reads the same data the Rust app wrote:

- `~/Library/Application Support/DBKonn/connections.json`, byte-compatible in
  both directions.
- Keychain service `DBKonn`, accounts `<id>`, `<id>:ssh`, `<id>:ssh-key`.
  Secrets are never written to the JSON file.
- SSH host keys: `~/.ssh/known_hosts` is read but never written; keys you
  trust in DBKonn go to `~/Library/Application Support/DBKonn/known_hosts`.
  The Rust app did not verify host keys at all, so the first connection to
  each SSH server asks you to confirm its fingerprint.
- Bundle identifier `com.tumugide.dbkonn`.

DBKonn Native also writes `workspace.json` there: the connections and tabs
open at quit, reopened at the next launch. The Rust app kept the equivalent
in the webview's `localStorage`, which cannot be read, so the first launch
starts with nothing open.

## SQL safety model

Every value-bearing query is parameterized. SQL is built from strings in
exactly two places where a user deliberately authors it: the SQL editor, and
the filter bar's `WHERE` fragment. The fragment passes
`SQLValidator.validateWhereClause`, which rejects comments, terminators,
subqueries, and unterminated literals. What remains must parse as exactly one
boolean expression. Identifiers and literals that cannot be bound go through
`SQLQuoting`, and DDL names through the restrictive charset guards in
`AlterBuilder`.
