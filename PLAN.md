# DBKonn Native — Rewrite Plan

> **This is a living document.** Check off phases as they land, append to the
> [Progress Log](#progress-log) as work completes, and record any decision that
> changes mid-flight directly in the relevant section rather than rewriting
> history.

|                  |                                                   |
| ---------------- | ------------------------------------------------- |
| **Status**       | Phases 1–7 built; awaiting manual UI testing      |
| **Started**      | 2026-09-29                                        |
| **Last updated** | 2026-09-30                                        |
| **Predecessor**  | [`DBKonn`](../DBKonn) — Rust + Tauri + TypeScript |
| **Toolchain**    | Swift 6.4, Command Line Tools, macOS SDK 27.0     |

---

## Objective

Rewrite DBKonn as a pure-Swift, pure-native macOS application. No webview, no
Rust, no TypeScript, no JavaScript, and no C database libraries.

The app is **macOS only**; no iOS or iPadOS version is planned. The engine and
app-logic layers are still kept UI-free, because that is what lets
`swift test` cover everything below the views without launching an app.

The source application has ~1,600 lines of Rust engine and ~1,900 lines of
TypeScript UI. The goal is full feature parity with the GUI, except `dbctl`,
which is dropped.

---

## Locked decisions

| Decision              | Choice                                                                                        |
| --------------------- | --------------------------------------------------------------------------------------------- |
| Platform              | macOS only, deployment target **14.0**                                                        |
| Architecture          | SwiftPM `DBKonnCore` + `DBKonnUIModel` + SwiftUI `DBKonnApp`                                  |
| Postgres              | `postgres-nio` → `PostgresConnection`                                                         |
| MySQL / MariaDB       | `mysql-nio` → `MySQLConnection`                                                               |
| SQL Server            | `tds-nio` → `TDSConnection`, **vendored with a one-function patch** (`Vendor/tds-nio`)        |
| SQLite                | system `libsqlite3`                                                                           |
| SSH tunnels           | `swift-nio-ssh` direct-tcpip                                                                  |
| SQL editor            | `NSTextView` + own tokenizer (replaces CodeMirror 6)                                          |
| Write-statement guard | **Real Swift SQL parser** (replaces Rust `sqlparser`)                                         |
| XLSX export           | ~~`TheAcharya/XLKit`~~ own `XLSXWriter` + `ZIPFoundation` (Phase 6, see Risk 4)               |
| Distribution          | Sparkle + GitHub releases (`tumugide/DBKonn-native`) + **ad-hoc** signed `.dmg`               |
| `dbctl` CLI           | Dropped                                                                                       |
| Existing user data    | Reused: `~/Library/Application Support/DBKonn/connections.json` + Keychain service `"DBKonn"` |

---

## Verified dependency stack

Versions and platform floors confirmed against each package's own docs, not
assumed. All three NIO drivers use `Network.framework` on Apple platforms.

| Package                 | Version                                | Floor                             | Note                                                                                                                                                 |
| ----------------------- | -------------------------------------- | --------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `vapor/postgres-nio`    | ≥ 1.33.1                               | Swift 6.2+, macOS 10.15+          | SSWG Graduated. Also ships `PostgresClient` — **unused**, see below                                                                                  |
| `vapor/mysql-nio`       | ≥ 1.9.1                                | Swift 6.0+, macOS 10.15+          | Pooling deliberately excluded by the package                                                                                                         |
| `aaronjedwards/tds-nio` | vendored, `main` @ `2c92ba0` + 1 patch | Swift 6.1+                        | **Pre-release.** CI tests SQL Server 2019/2022/2025 + Azure SQL. Vendored because upstream does not compile against postgres-nio ≥ 1.2x — see Risk 1 |
| `apple/swift-nio-ssh`   | latest                                 | —                                 | Direct port forwarding                                                                                                                               |
| `apple/swift-nio-ssl`   | latest                                 | —                                 | Via the DB clients                                                                                                                                   |
| `weichsel/ZIPFoundation` | ≥ 0.9.19                              | Swift 5+, macOS 10.11+            | Zips the XLSX export. Replaced `TheAcharya/XLKit` in Phase 6 — see Risk 4                                                                           |

Local Swift is 6.4, which satisfies every floor above. All of the above —
including the vendored `tds-nio` — resolve, compile, and link under the
Command Line Tools; `DBKonnDriversTests` is the standing proof.

### Why single connections, not pools

`PostgresClient` and `TDSClient` are the pooled entry points; we use the
connection-oriented types instead. Pooling is the wrong abstraction for a GUI
database browser:

- It makes transaction semantics incoherent — a `BEGIN` could land on a
  different pooled connection than the matching `COMMIT`.
- It hides connection state the user expects to control explicitly.
- It drags in `ServiceLifecycle` for a long-lived app task we do not otherwise
  need.

`PostgresConnection`, `MySQLConnection`, and `TDSConnection` map 1:1 onto
DBKonn's `DatabaseConnection` protocol.

### Parameterization is available on all four engines

| Engine     | Bind idiom                                                   |
| ---------- | ------------------------------------------------------------ |
| Postgres   | `PostgresQuery` string interpolation (compile-time enforced) |
| MySQL      | `?` placeholders + `[MySQLData]`                             |
| SQL Server | `TDSQuery` string interpolation via `sp_executesql`          |
| SQLite     | `sqlite3_bind_*`                                             |

The Rust original built all SQL by string concatenation. This confines the
raw-string path to exactly two places where a user is deliberately authoring
SQL — the **filter `WHERE` fragment** and the **SQL editor** — which is exactly
where the parser-based validator is required.

---

## Repo layout

```
DBKonn-native/
├── Package.swift              # builds + tests with Command Line Tools alone
├── project.yml                # XcodeGen → committed DBKonn.xcodeproj
├── DBKonn.xcodeproj/          # generated once Xcode + XcodeGen are installed
├── docker-compose.yml         # pg17 + mysql8 + mssql 2022 (Phase 1)
├── Vendor/
│   └── tds-nio/               # patched SQL Server driver, see VENDORED.md
├── Sources/
│   ├── DBKonnCore/            # no dependencies, no UI, no AppKit
│   │   ├── Model/             # ConnectionConfig, DbEngine, SslMode, TlsConfig, SshConfig
│   │   ├── Query/             # RowValue, ColumnInfo, IndexInfo, ForeignKeyInfo,
│   │   │                      #   TableInfo, SchemaInfo, QueryResult, PageRequest, Keyset
│   │   ├── SQL/               # Tokenizer, Parser, ExpressionParser, StatementSplitter,
│   │   │                      #   dialect quoting, ALTER builder, WHERE validator
│   │   ├── Errors/            # DBKonnError
│   │   └── Storage/           # ConnectionStore, SavedQueryStore, Keychain, AtomicFile
│   ├── DBKonnDrivers/         # `DatabaseConnection` protocol + 4 impls, SSHTunnel.
│   │                          #   Separate target so the NIO/BoringSSL build stays
│   │                          #   out of the DBKonnCore test loop
│   ├── DBKonnUIModel/         # app logic with no AppKit/SwiftUI, unit-testable
│   │   ├── AppModel/          # ConnectionSession, TabStore, TableState
│   │   ├── Filter/            # filter grammar → WHERE compiler
│   │   ├── Export/            # 7 formats + formula-injection guard
│   │   └── Import/            # CSV state machine + batched INSERT builder
│   └── DBKonnApp/             # SwiftUI/AppKit UI
└── Tests/
    ├── DBKonnCoreTests/
    ├── DBKonnDriversTests/
    └── DBKonnUIModelTests/     # from Phase 3
```

`DBKonnCore` and `DBKonnUIModel` are UI-free, so `swift test` covers the entire
engine with only Command Line Tools installed — no Xcode required. (That needs
one workaround: SwiftPM does not find the CLT's Swift Testing macro plugin, so
`Package.swift` adds `-plugin-path` for it when, and only when, the active
developer directory is the CLT.)

---

## The core abstraction

One `actor` per open connection. This is the natural analogue of the Rust
`DbConnection` + `TokioMutex<Option<Transaction>>`, except serialization is
enforced by the compiler rather than by convention:

```swift
public protocol DatabaseConnection: Actor {
    func testConnection() async throws
    func listDatabases() async throws -> [String]
    func createDatabase(_ name: String) async throws
    func listSchemas() async throws -> [SchemaInfo]
    func listTables(schema: String?) async throws -> [TableInfo]
    func describeTable(schema: String?, table: String) async throws -> TableDetails
    func listForeignKeys(schema: String?, table: String) async throws -> [ForeignKeyInfo]
    func execute(sql: String) async throws -> QueryResult
    func execute(sql: String, _ binds: [RowValue]) async throws -> QueryResult   // parameterized
    func alterTable(schema: String?, table: String, _ r: AlterRequest) async throws -> String
    func fetchRows(schema: String?, table: String, page: PageRequest) async throws -> QueryResult
    func countRows(schema: String?, table: String) async throws -> Int64
    func objectDDL(schema: String?, name: String, kind: ObjectKind) async throws -> String
    func beginTransaction() async throws
    func commitTransaction() async throws
    func rollbackTransaction() async throws
    func close() async throws
}
```

An `actor ConnectionRegistry` replaces the Rust
`Arc<RwLock<HashMap<String, Arc<dyn DbConnection>>>>`.

---

## What genuinely improves over the original

- **No IPC boundary.** Tauri's 29 `invoke` commands were thin adapters over the
  driver trait; here they are direct `async` calls. The duplicated
  hand-mirrored types collapse into one definition each, and `quoteIdent` /
  `quoteLiteral` — which had to stay byte-identical across Rust _and_
  TypeScript — now has **one** implementation.
- **Native `RowValue`.** `Int64` integers and `Data` binaries. The "serialize
  big integers as strings to dodge JavaScript precision loss" hack disappears,
  and the pre-truncated 256-character hex binary strings go away; truncation
  moves to the view layer.
- **Actor isolation enforces the locking discipline** that `CLAUDE.md` demands
  ("clone the driver out under a brief read lock, drop it before the
  round-trip") — it becomes unrepresentable to get wrong.
- **Every value-bearing query is parameterized.** See above.
- **SSH host-key verification is enabled.** The original used
  `ServerCheckMethod::NoCheck`, so tunnels had no host verification at all.
- **The menus will actually work.** The current Tauri menus emit
  `menu:set-theme` / `menu:new-query` / `menu:switch-query-tab` events that
  nothing subscribes to (`rg "listen\("` → zero hits); `syncThemeMenu` and
  `syncQueryMenu` are exported but never called. SwiftUI `Commands` fixes this
  by construction.
- **Two latent bugs fixed.** `count_rows` bypassed the active transaction on 3
  of 4 engines, and `max_length` was read at the wrong integer width so it was
  always `nil` on Postgres and MSSQL.

---

## Feature mapping

| Original (TypeScript)                          | Native (Swift)                             | Notes                                                          |
| ---------------------------------------------- | ------------------------------------------ | -------------------------------------------------------------- |
| `main.ts` shell, `store.ts` `Signal<T>`        | `@Observable @MainActor AppModel`          | Swift observation replaces the hand-rolled signal graph        |
| `DataGrid.ts` virtual scroll                   | `NSTableView` in `NSViewRepresentable`     | Not `LazyVStack` — `PAGE_SIZE_ALL` permits 50,000 rows         |
| `RecordPanel.ts`                               | `RecordEditorView`                         | Enum pickers, date/time, `NOW()`, JSON, binary, tri-state bool |
| `FilterBar.ts` + `compileWhereClause`          | `FilterBar` + `WhereCompiler`              | 14 operators, AND/OR chains                                    |
| `SqlEditor.ts` (CodeMirror)                    | `SQLEditorView` (`NSTextView` + tokenizer) | Biggest UI item                                                |
| `StructureModal.ts`                            | `StructureSheet`                           | Add/rename/drop column, create/drop index                      |
| `ContextMenu.ts`                               | `NSMenu`                                   | Rail, tabs, grid rows                                          |
| `export.ts` / `import.ts`                      | `DBKonnUIModel/Export` + `/Import`         | 7 formats, formula-injection guard, 10k row cap                |
| `session.ts`, `queryHistory.ts` (localStorage) | JSON in Application Support                | Same `dbkonn-session` shape so restore is faithful             |
| Tauri menu + `menu:*` events                   | SwiftUI `Commands`                         | Fixes the dead menu wiring                                     |
| `tauri-plugin-updater`                         | Sparkle                                    |                                                                |
| `dbctl` CLI                                    | **dropped**                                |                                                                |

### Reliability invariants carried over verbatim

- 60s `withTimeout` on all browse/metadata calls
- Monotonic request id — only the latest in-flight fetch may paint the grid
- 30s background schema refresh must not apply to a connection the user
  switched away from
- 60s loading-ceiling backstop in the grid
- `affected_rows == 0` on an UPDATE = optimistic-concurrency conflict, surfaced
  to the user
- 50,000-row page size requires a confirm
- Keychain 15s timeout (a native Allow/Deny dialog otherwise looks like an
  infinite spinner)
- `connections.json` written atomically via temp+rename; **parse failures
  surface loudly and are never swallowed**
- `validate_db_name` charset guard (`[A-Za-z0-9_]`, no leading digit, ≤63) —
  DDL identifiers cannot be bound, so the charset _is_ the guard

---

## Phases

- [x] **Phase 0 — Foundations** _(completed 2026-09-29)_
  - [x] Confirm all four drivers resolve and compile under Swift 6.4
        — `tds-nio` only after vendoring + patching, see Risk 1
  - [x] Confirm `import SQLite3` works with CLT only
  - [x] Scaffold `Package.swift`, `project.yml`, `.gitignore`, `README.md`
        — `DBKonn.xcodeproj` itself is deferred until Xcode + XcodeGen exist
  - [x] Port the model types to `DBKonnCore/Model` + `Query`
  - [x] Build the SQL tokenizer + parser + statement splitter
  - [x] Build dialect quoting + ALTER builder + WHERE validator
  - [x] Port all ~~47~~ **38** Rust unit tests (the original inventory
        miscounted), plus 53 new tests

- [ ] **Phase 1 — Engine: SQLite + Postgres** _(built; Postgres suite has an open crash)_
  - [x] `DatabaseConnection` protocol (in `DBKonnCore/Engine`, so the UI
        model needs no NIO) + shared `TableQueryBuilder` for paging/counts
  - [x] SQLite driver — dedicated serial executor, `sqlite3_interrupt` cancel
  - [x] Postgres driver — binary decoder for every common type, untyped
        text binds, `pg_cancel_backend` cancel via a side connection
  - [x] `ConnectionRegistry` actor
  - [x] 14 SQLite integration tests ported and passing (+7 new)
  - [ ] 9 Postgres integration tests ported (+6 new); first run against
        Docker passed 2 then **crashed the test process** (signal 5) in
        `listSchemas` or the bind test — not yet diagnosed
  - [x] SELECT clause grammar for editor validation (needed by the ported
        `SELECT * FRM users` test), lenient on unknown dialect clauses

- [ ] **Phase 2 — Engine: MySQL + MSSQL** _(built 2026-09-29; integration suites written, not yet run)_
  - [x] MySQL driver — own COM_QUERY and prepared-statement commands over
        MySQLNIO's pipeline (see progress log), `KILL QUERY` cancel,
        transaction state from server status flags
  - [x] SQL Server driver — one `TDSConnection`, `sp_executesql` with
        `@p1…`, attention-packet cancel, transaction state from ENVCHANGE
  - [x] SSH tunnels — swift-nio-ssh `direct-tcpip`, password and Ed25519 /
        ECDSA keys (plain or passphrase-protected), **host-key verification**
        against `known_hosts` with a confirm prompt for new servers
  - [x] TLS: CA pin, client cert, hostname verification — shared
        `TLSContextFactory`; `require` is enforced on MySQL, where MySQLNIO
        would otherwise fall back to plaintext
  - [ ] MySQL and SQL Server integration suites run against Docker
        (`MySQLIntegrationTests`, `MSSQLIntegrationTests`)
  - [ ] SSH key tests run (`SSHTests`, against real `ssh-keygen` output)
  - [ ] RSA SSH keys — swift-nio-ssh cannot sign with them; see Risk 7

> Phases 3–5 were built together on 2026-09-29 and are **awaiting manual
> testing** by the user; items are checked off only once confirmed.

- [ ] **Phase 3 — Shell, storage, app skeleton** _(built, untested)_
  - [ ] `JSONFileStore` (atomic, loud parse failures) for `connections.json`,
        `saved_queries.json`, `query_history.json`; `Keychain` reading the
        **existing** accounts (`<id>`, `<id>:ssh`, `<id>:ssh-key`) with a 15s
        timeout
  - [ ] `AppModel` / `ConnectionSession` / `TableTab` / `QueryTab`
        (`@Observable`, in `DBKonnUIModel`)
  - [ ] SwiftUI shell: rail, sidebar, tab strip, status bar
  - [ ] Native `Commands` (File, Query, Database, Theme; ⌘W closes the tab)
  - [ ] All 7 retro themes
  - [ ] Connection editor: URL paste, TLS, SSH fields, colour tags, Test

- [ ] **Phase 4 — Grid, record editor, filters, structure** _(built, untested)_
  - [ ] `NSTableView` grid: sort, multi-select, FK click-through both ways,
        context menu, ⌘C as TSV
  - [ ] Pagination with keyset stepping; 50k page behind a confirm
  - [ ] Type-aware `RecordEditor`: enum picker, tri-state bool, JSON,
        NOW(), read-only binary, NULL toggles, insert with defaults
  - [ ] Filter bar, 14 operators — **values are bound, not quoted**
  - [ ] Structure sheet
  - [ ] `affectedRows == 0` on UPDATE/DELETE reported as a conflict

- [ ] **Phase 5 — SQL editor** _(built, untested)_
  - [ ] `NSTextView` + tokenizer highlighting
  - [ ] Statement-at-caret run (⌘⏎), selection run, Run All (⇧⌘⏎)
  - [ ] Completion (⌥⎋): keywords + table names — columns not yet
  - [ ] Multi-statement result tabs, Stop (⌘.)
  - [ ] History sheet (⌘Y) + saved queries
  - [ ] Advisory error markers from the parser

- [ ] **Phase 6 — Export/import + polish** _(built 2026-09-29, untested)_
  - [x] 7 export formats, formula-injection guard, 10k row cap — from a
        query result or a whole table (filter and sort applied)
  - [x] CSV import, state-machine parser — values **bound**, one
        transaction, all or nothing; `.sql` files open in a query tab (⌘O)
  - [x] Session restore (`workspace.json`), 30s schema refresh
  - [x] Empty/error states, theme sweep
  - [x] `DBKonnUIModelTests` (export, XLSX, CSV, workspace) — compiled, not run
  - [ ] Manual testing

- [ ] **Phase 7 — Distribution** _(built 2026-09-30; first CI release not yet run)_
  - [x] Sparkle 2.10 in the Xcode app only, "Check for Updates…" menu item,
        EdDSA key pair (keychain account `dbkonn`), signed archive **and**
        signed feed required
  - [x] `scripts/release.sh`: universal build, ad-hoc signing (Developer ID
        + notarization when configured), `.dmg`, Sparkle zip, appcast
  - [x] GitHub Actions release on every push to `main`, gated on
        `swift test`
  - [x] README: install, updates, releasing, keys
  - [ ] `SPARKLE_PRIVATE_KEY` secret set; repo made public (see log)
  - [ ] First release published and an update installed through Sparkle

---

## Risks

1. **`tds-nio` is pre-release.** The package warns "public APIs may change
   substantially". _Mitigation:_ its API surface maps near-1:1 onto what the
   MSSQL driver needs, and its CI runs against real SQL Server 2019/2022/2025.
   If it fails, the fallback is writing a minimal TDS client, not deferring
   MSSQL.
   _Update, Phase 0:_ the spike found it **does not compile** alongside
   postgres-nio 1.33. Its pool code targets an older `_ConnectionPoolModule`
   whose `leaseConnection()` returned a bare connection, and it is broken the
   same way at its tag and at `main`. The fix is three lines in `TDSClient`,
   which DBKonn never uses. It is vendored at `Vendor/tds-nio` with the patch
   recorded, so the pin is now a git revision under our control. Revisit if
   upstream fixes it and tags a release.
2. **Xcode is installed but not the active developer directory.**
   `xcode-select -p` still reports the Command Line Tools, so plain `swift`
   commands use the CLT (which `Package.swift` supports). `xcodebuild`,
   signing, and notarization work by prefixing
   `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`, or globally
   after `sudo xcode-select -s /Applications/Xcode.app`. No longer a blocker
   for Phase 7.
3. **SQL parser scope creep.** The easiest thing to let balloon. The contract
   is deliberately narrow: "exactly one statement" plus accurate line/column.
   Not full-fidelity SQL grammar.
4. **XLSX package maturity.** Mitigated by the `XLSXWriter` protocol and a
   hand-rolled ZIPFoundation writer as fallback.
   _Update, Phase 6:_ **the fallback was taken.** XLKit prints every export's
   path to stdout and appends it to a log file in the temporary directory.
   It also writes cell text without `xml:space="preserve"`, so leading and
   trailing spaces are lost, and it pulled in `swift-textfile`. An export
   needs six small XML parts, so `XLSXWriter` writes them itself: typed
   cells, a bold frozen header, integers beyond 2^53 kept as text, and XML-illegal
   control characters dropped. ZIPFoundation zips them.
5. **`NSTableView` in SwiftUI** at 50,000 rows with two-way selection sync is
   the most likely source of UI performance bugs.
6. **Feature parity is genuinely large.** Phasing is the only defence.
7. **RSA SSH keys are unsupported.** swift-nio-ssh 0.15 signs only with
   Ed25519 and ECDSA keys, and the Rust app (russh) accepted RSA. Loading
   one fails with a message suggesting `ssh-keygen -t ed25519` or password
   authentication. _Fix if users need it:_ vendor swift-nio-ssh and add
   `rsa-sha2-256`/`-512` signing via swift-crypto's `_CryptoExtras`.
8. **MySQLNIO's query helpers are bypassed.** They drop column metadata for
   empty results and the OK packet's status flags, and decode the OK
   packet's info string with the server's capabilities rather than the
   negotiated ones. DBKonn sends its own COM_QUERY and
   COM_STMT_PREPARE/EXECUTE commands (`MySQLWire.swift`) through MySQLNIO's
   public `MySQLCommand` pipeline, so it still reuses the handshake, TLS,
   and auth plugins. A MySQLNIO major release could change that protocol.

---

## Verification

- `swift test` for the core libraries — 38 ported Rust unit tests plus new
  tokenizer/parser/quoting/filter/export tests. Runs today with CLT.
- `swift build` and launch the app binary to exercise the UI against real
  databases.
- Integration tests gated on env vars (mirroring the Rust `TEST_*` convention)
  against Docker Compose: Postgres 17, MySQL 8, SQL Server 2022.
- Build + test after every phase, with a report.

---

## Needed from you

- [x] Start Docker Desktop for Phase 1+ integration tests (Phase 0 needs none)
- [x] Install full Xcode before Phase 7
- [x] Install XcodeGen (`brew install xcodegen`) alongside Xcode, to generate
      the committed `DBKonn.xcodeproj` from `project.yml`

---

## Progress log

### 2026-09-29 — Plan finalized, Phase 0 started

- Researched the original: Rust workspace with Tauri + TypeScript frontend,
  ~7,350 lines across `core/src` and ~1,900 lines of TS UI.
- Verified the toolchain: Swift 6.4, CLT only, macOS SDK 27.0, `SQLite3`
  module map present. No Xcode, so no iOS SDK or simulator.
- **Corrected two assumptions in the original plan.** All three NIO drivers
  expose connection-oriented APIs (`PostgresConnection`, `MySQLConnection`,
  `TDSConnection`), not just pools — so the "Vapor client APIs are
  server-shaped, needs an adapter" risk dissolved entirely. And the test
  inventory is 70 tests (47 unit + 23 integration), not the ~20 originally
  estimated.
- **Downgraded the `tds-nio` risk.** It provides `rowsAffected` (needed for
  the optimistic-concurrency invariant), TLS `.prefer`/`.require` (maps onto
  `ssl_mode`), and is CI-tested against real SQL Server versions.
- **Found a blocker:** Docker daemon was not running and no local Postgres or
  MySQL was installed. Resolved — user will start Docker Desktop.
- Chose `XLKit` for XLSX after rejecting `WorkbookKit` (1 star, 13 commits).
- Wrote this plan.

### 2026-09-29 — Phase 0 audited, corrected, and completed

An audit against this plan found Phase 0 incomplete, and parts of what existed
were wrong:

- **`swift test` did not run with CLT alone.** The Testing macro plugin was not
  found, so no test had ever run. Fixed in `Package.swift` (see Repo layout).
  Once running, one test crashed: the statement splitter indexed past the end
  of the script after a trailing `;`.
- **The filter guard rejected real filter-bar output.** Every `LIKE`/`ILIKE`
  filter carries `ESCAPE '\'`, and every `NOT IN` / `NOT LIKE` was refused.
  The guard also missed comments glued to an operator (`1=1--x`, `1=1/*x*/`)
  and MySQL `#` comments mid-line. The tokenizer closed `"…"` only at a `'`.
  Rewritten: a UTF-16 tokenizer whose offsets map straight onto `NSRange`, a
  token-based splitter, and a real recursive-descent expression parser
  (`SQLExpressionParser`) for the guard. Script validation stays narrow per
  Risk 3.
- **SQL Server had been silently dropped** from `Package.swift`, contradicting
  the locked decision. The root cause was diagnosed and the driver vendored
  with a 3-line patch — see Risk 1.
- **Model bugs fixed:** execution time reported 0 ms for any sub-second
  query, and microseconds for the fraction. Booleans bound as integers, which
  Postgres rejects. `SshConfig` could serialize the SSH password and
  passphrase to `connections.json`. A missing URL scheme gave a confusing
  error. SQLite paths were not percent-decoded. JSON keyset bounds had
  unsorted keys.
- **Test inventory corrected:** the Rust app has **38** unit tests (alter 6,
  schema 2, ident 7, validator 6, query 3, connection 14) and 23 integration
  tests (sqlite 14, pg 9) — 61 in all, not 70. All 38 are ported; each Swift
  port names its Rust original. The four `connection_url()` tests now assert
  the same TLS decisions via `resolvedTLS`, and round-trip the exact URLs the
  Rust builder emitted. `big_integers_serialize_as_strings` became a
  full-precision test, since the JavaScript limit it guarded is gone.
- **Scaffold completed:** `.gitignore`, `README.md`, `project.yml` (bundle id
  kept as `com.tumugide.dbkonn`; hardened runtime; deliberately unsandboxed so
  the existing Application Support data stays reachable).
- **Result:** `swift build` clean with no warnings in project sources.
  `swift test` → 91 tests passing (89 core, 2 driver/toolchain) with CLT only.
  The `DBKonnApp` binary launches.

### 2026-09-29 — Phase 1 engine, then the UI (Phases 3–5) for manual testing

- **Scope change:** iOS/iPadOS removed from the plan (user decision). The
  UI-free layering stays, for testability.
- **`.gitignore`** rewritten: build output at any depth, Xcode user state,
  release artifacts, signing secrets, scratch SQLite files. The generated
  `DBKonn.xcodeproj` and `Package.resolved` stay committed.
- **Engine:** `DatabaseConnection` moved into `DBKonnCore` so the UI model
  has no NIO dependency. Paging/count SQL is built once
  (`TableQueryBuilder`); the keyset bound is now a **bind parameter**, not a
  quoted literal. SQLite and Postgres drivers, `ConnectionRegistry`,
  `DriverFactory`, a TLS context factory shared with Phase 2, and a
  `docker-compose.yml` (pg 17, MySQL 8.4, SQL Server 2022 on offset ports)
  with `scripts/integration-env.sh`.
- **Postgres specifics:** PostgresNIO always returns binary results, so a
  full binary decoder was written (exact numerics, all date/time types,
  intervals, inet/cidr, ranges, bit strings, n-dimensional arrays of any
  element type). Values bind as *untyped text* so the server infers types —
  `uuid_col > $1` works. Cancellation uses `pg_cancel_backend` from a side
  connection because PostgresNIO has no public CancelRequest.
- **Validator:** porting `test_sql_validator_sqlite` required rejecting
  `SELECT * FRM users`, so script mode gained a lenient SELECT grammar
  (select list, FROM/joins, WHERE, GROUP BY, HAVING, ORDER BY, LIMIT/OFFSET,
  set operations, CTEs, subqueries). Unknown dialect clauses end validation
  quietly rather than mark valid SQL; 29 real-world dialect queries are
  pinned as must-not-flag tests.
- **Tests run:** all 14 SQLite integration ports pass. The Postgres suite
  crashed the test process (signal 5) after 2 passing tests; per the user,
  test runs then stopped in favour of manual UI testing. **Open item.**
- **UI (Phases 3–5):** built in full per the phase lists above. Filter
  values are bound, row edits identify rows by primary key (else every
  comparable column) with binds, and zero affected rows is surfaced as a
  conflict. SSH-configured connections are *refused* until Phase 2 rather
  than silently connecting directly to the host. MySQL and SQL Server show a
  "Phase 2" error on connect.
- **Toolchain finding:** in the macOS 27 SDK, the attribute `@State`
  resolves to a SwiftUI *macro* whose plugin ships only with Xcode, so every
  view failed to build under the CLT. Views use `@ViewState`
  (`Sources/DBKonnApp/Views/ViewState.swift`), a thin wrapper holding a
  `State` as a stored property, which behaves identically under both
  toolchains. Do not reintroduce `@State` in the app target.
- **Result:** `swift build` clean (no errors or warnings in project
  sources); the app launches and stays up. UI behaviour is untested pending
  the user's manual pass. New app source files were added after
  `DBKonn.xcodeproj` was generated, so re-run `xcodegen generate` before
  building in Xcode.

### 2026-09-29 — Phase 2: MySQL, SQL Server, SSH tunnels, TLS

- **MySQL.** MySQLNIO's `query`/`simpleQuery` lose what a database browser
  needs (Risk 8), so `MySQLWire.swift` implements the two commands on its
  public `MySQLCommand` protocol: text protocol when there are no binds
  (runs anything, including statements that cannot be prepared), a
  server-side prepared statement when there are. Both keep column metadata
  for empty results, read affected rows and status flags from OK packets,
  drain extra result sets so the connection stays in sync, and close the
  statement on every path. Values decode from both protocols to the same
  `RowValue`s: `TINYINT(1)` as a boolean while it holds 0/1, `BIGINT
  UNSIGNED` above `Int64.max` and `DECIMAL` as exact text, `TIME` beyond
  24h and negative, `BIT` as an integer, binary-collation strings as
  `Data`. Transaction state comes from `SERVER_STATUS_IN_TRANS`, so a
  `BEGIN` typed in the editor is tracked. Cancel is `KILL QUERY` from a
  side connection. A `nil` schema resolves on the server with
  `COALESCE(?, DATABASE())`, so a `USE` in the editor is honoured. Foreign
  keys are grouped client-side from one ordered query (the Rust driver ran
  one extra query per constraint and filtered incoming keys by the wrong
  schema). `SHOW CREATE TABLE` is offered as table DDL.
- **SQL Server.** One `TDSConnection` replaces the Rust driver's hand-rolled
  pool of ten tiberius clients plus a transaction client and per-checkout
  health checks. Binds go through `sp_executesql` as `@p1…`, matching
  `TableQueryBuilder`. Transaction state follows the server's ENVCHANGE
  tokens. Cancel is an in-band attention packet. Objects come from
  `sys.objects` with a row estimate from `sys.partitions`; fixed-role
  schemas (`db_owner`, …) are hidden. `require` keeps the Rust driver's
  behaviour of verifying the certificate (rustls had no "encrypt only"
  mode), and the editor says so.
- **SSH tunnels.** `SSHTunnel` logs in with swift-nio-ssh and forwards an
  ephemeral `127.0.0.1` port through `direct-tcpip` channels; the driver
  owns the tunnel and closes it on disconnect, and TLS through a tunnel
  still verifies against the real host name. The Rust app accepted any host
  key (`NoCheck`); now keys are checked against `~/.ssh/known_hosts` (read
  only, hashed entries and wildcards supported) and DBKonn's own
  `Application Support/DBKonn/known_hosts`. A new server shows its SHA256
  fingerprint for confirmation; a *changed* key is refused, as `ssh`
  refuses it. A 20s login watchdog, paused while the prompt is open,
  catches servers that stall mid-handshake. Private keys load from the
  OpenSSH format, including passphrase-protected ones: `bcrypt_pbkdf` is
  implemented (its Blowfish tables generated from π and checked against
  the published anchor values), with `aes*-ctr`, `aes*-cbc`, and
  `aes256-gcm@openssh.com`. RSA keys are not supported (Risk 7).
- **App.** `DriverFactory.connector(hostKeyApprover:)` replaces the plain
  `connect`; the app passes an `NSAlert` prompt. A connection *test* over
  SSH allows 300s instead of 30s, since it may wait on that prompt. MySQL
  sessions now open in the configured database rather than the first
  alphabetically. The "Phase 2" connect refusals are gone.
- **Tests written, not run** (per the current build-then-test-by-hand
  workflow): MySQL (6) and SQL Server (6) integration suites gated on
  `TEST_MYSQL_*` / `TEST_MSSQL_*`, and SSH tests that load keys generated by
  the system `ssh-keygen` in every supported type and cipher and check
  `known_hosts` matching. `swift build --build-tests` is clean.
- **Regenerate the Xcode project** (`xcodegen generate`): Phase 2 added
  files under `Sources/DBKonnDrivers/{MySQL,MSSQL,SSH,Common}`.

### 2026-09-29 — Phase 6: export, import, workspace restore, polish

- **Export** (`DBKonnUIModel/Export`) ports `export.ts`'s seven formats.
  It is offered from the query toolbar, the table footer and File ▸ Export.
  - A table export reads every row the grid's filter and sort select, not
    just the page on screen.
  - The 10,000-row cap, which `export.ts` defined but never applied, is now
    enforced. When it cuts rows, an alert says so.
  - Changes from `export.ts`:
    - The formula guard applies to text only, so the number `-5` stays a
      number.
    - JSON keeps column order and gives repeated column names a `_2`
      suffix, instead of silently merging them.
    - SQL INSERT writes binary as real byte literals (`decode(…, 'hex')`,
      `X'…'`, `0x…`), not as quoted hex text.
  - XLSX is DBKonn's own writer (Risk 4).
- **Import** (`DBKonnUIModel/Import`).
  - The CSV parser is a state machine over Unicode scalars. Swift treats
    `"\r\n"` as one `Character`, so a `Character` loop would mishandle CRLF.
    It also strips Excel's byte-order mark.
  - Headers match table columns case-insensitively, as in `import.ts`.
  - Changes from `import.ts`:
    - Values are bound, not quoted in. Batches are 100 rows, fewer for wide
      tables, so a statement never exceeds 999 bound values.
    - The whole import runs in one transaction and is rolled back on any
      error. `import.ts` committed batch by batch, so a bad row left the
      table half-loaded. Inside a transaction the user opened, the batches
      join it instead.
  - A `.sql` file opens in a new query tab (⌘O).
- **Workspace restore.**
  - `workspace.json` records each connected session's database, schema and
    tabs, including query text and each table's sort, page size and filter.
    It is saved on connect, disconnect and tab changes, every 30s, and at
    quit.
  - At launch those sessions reconnect. One alert lists any that fail.
  - `session.ts` defined this, but nothing called it.
  - The 50,000-row page size is not restored, because it needs a confirm
    each time.
- **30s schema refresh.**
  - Only the active session is refreshed.
  - It is skipped while that session is busy (a query, a page load, a schema
    load), so it never queues behind a long query.
  - It is silent on failure.
  - Its results are dropped if the user switched database or schema
    meanwhile.
  - The sidebar only redraws when the table list actually changed.
- **Empty and error states.**
  - Sidebar: an empty schema, a search with no matches, and Retry on a
    schema error.
  - Zero-row query results.
  - An empty history.
  - Theme sweep: views use theme colours throughout. The sheets
    deliberately keep native system styling, which follows the theme's
    light or dark scheme.
- **Dependencies:** XLKit and its `swift-textfile` dependency are gone.
  ZIPFoundation is now a direct dependency, and its deprecation warning
  (`.watchOS(.v4)`) remains.
- **Tests written, not run:** the new `DBKonnUIModelTests` target covers
  every export format, the XLSX package, the CSV parser and import plan,
  and the workspace file. `swift build --build-tests` is clean.
- **Regenerate the Xcode project** (`xcodegen generate`). Phase 6 added
  `Sheets/ImportExport.swift` and a test target to `project.yml`.

### 2026-09-30 — Phase 7: distribution

- **Decisions (user).** Releases publish from `tumugide/DBKonn-native`, a
  separate repo, so Tauri installs are not moved over automatically. Builds
  are **ad-hoc signed**, as the Tauri app was. Developer ID signing and
  notarization are wired in but switched off until their secrets exist.
- **Sparkle 2.10.0**, pinned exactly. Xcode writes no `Package.resolved`
  for this project, so a version range would float between builds.
  - Only the Xcode app target links Sparkle. `Updater.swift` sits behind
    `canImport(Sparkle)`, so `swift build` and `swift run` are unchanged.
  - **DBKonn ▸ Check for Updates…** is greyed out while a check is running.
    The Tauri app only checked from its menu. Sparkle also asks on the
    second launch whether to check automatically.
  - `App/Info.plist` carries the keys Xcode cannot generate: the icon (the
    Tauri app's `icon.icns`), `SUFeedURL`, and `SUPublicEDKey`. The last two
    are filled from `DBKONN_RELEASES_REPO` and `SPARKLE_PUBLIC_KEY` in
    `project.yml`, which `release.sh` also reads.
  - `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` are on. An
    unsigned or tampered feed or archive is refused before it is extracted.
  - The EdDSA key pair is in the login keychain, account `dbkonn`.
- **The appcast is a release asset**, the same approach as the Tauri app's
  `latest.json`. `releases/latest/download/appcast.xml` always resolves to
  the newest release, and nothing is committed back to `main`.
- **`scripts/release.sh <version>`** does the whole release, locally or in CI:
  1. Regenerates the Xcode project.
  2. Archives a universal build with signing off.
  3. Signs Sparkle's helpers, then the framework, then the app, inside out.
     It does not use `--deep`, which strips `Downloader.xpc`'s
     entitlements.
  4. Builds `DBKonn.dmg` with an Applications link.
  5. Builds `DBKonn-<v>.zip` and the signed appcast.
  6. Checks the archive signature against the built app's `SUPublicEDKey`
     with CryptoKit (`verify-update-signature.swift`). A mismatched
     `SPARKLE_PRIVATE_KEY` would otherwise ship an update that no installed
     copy accepts.
- **`.github/workflows/release.yml`** runs on every push to `main`, like the
  Tauri workflow, and can also be started by hand. It computes the next
  patch version from `v*` tags. The first release is `MARKETING_VERSION`
  itself, now **0.2.0**, which follows the Tauri app's 0.1.x. It then runs
  `swift test` on `macos-26` with the latest stable Xcode, runs
  `release.sh`, and creates the GitHub release with its commit list as
  notes, which also go into the appcast.
- **Verified locally:** all 162 unit tests pass. `release.sh 0.2.0` produced
  a universal, ad-hoc-signed app that passes `codesign --verify --strict`,
  with every Info.plist key expanded. The archive and appcast signatures
  were checked against the app's key, and the built app launches.
- **Not yet verified:**
  - The workflow has never run. CI's Xcode 26.x ships an older Swift than
    the local 6.4, which could expose compile differences.
  - No update has been installed end to end through Sparkle with ad-hoc
    signing.
- **Blockers before the first release:**
  1. `tumugide/DBKonn-native` is **private**. Sparkle and the README's
     download link cannot fetch a private repo's release assets, so the
     repo must be public or releases must move to a public repo; the latter
     means changing `DBKONN_RELEASES_REPO`.
  2. The `SPARKLE_PRIVATE_KEY` secret must be set (README ▸ Signing keys).
  3. This clone has no `origin` remote, and the GitHub repo has one extra
     commit, `c231742`, which adds `PLAN.md` to `.gitignore`. Nothing here
     has been pushed.
- **Known cost of ad-hoc signing:** each update has a new code hash. macOS
  may therefore ask again for Keychain access to saved passwords after every
  update. The Tauri app had the same behaviour. Developer ID signing fixes
  it.
