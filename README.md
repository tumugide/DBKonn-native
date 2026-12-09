# DBKonn Native

A pure-Swift, native macOS rewrite of [DBKonn](../DBKonn), the database client
for PostgreSQL, MySQL/MariaDB, SQLite, and SQL Server. No webview, no Rust, no
JavaScript, no C database libraries.

> **Status:** all four drivers — SQLite, PostgreSQL, MySQL/MariaDB, SQL
> Server — plus SSH tunnels (with host-key verification) and TLS are built.
> SQLite and MySQL are tested (MySQL against 9.x, across every auth and TLS
> combination); the Postgres suite has an open failure (`untypedBinds`) that
> then crashes the test process; the SQL Server and SSH suites are written but
> not yet run. The app
> (connection rail, schema sidebar, grid with record editor and filters, SQL
> editor, structure editing, 7 themes, export in 7 formats, CSV import,
> workspace restore) is awaiting manual testing. See [`PLAN.md`](PLAN.md) for
> the roadmap and progress log.

## Install

Download `DBKonn.dmg` from the
[latest release](https://github.com/tumugide/DBKonn-native/releases/latest)
and drag DBKonn to Applications. It replaces the Tauri DBKonn and keeps its
connections.

Releases are ad-hoc signed, not notarized, so macOS blocks the first launch.
Clear the quarantine flag once:

```sh
xattr -dr com.apple.quarantine /Applications/DBKonn.app
```

After that, DBKonn updates itself. **DBKonn ▸ Check for Updates…** checks on
demand, and from the second launch Sparkle asks whether to check
automatically. Every update and the update feed are EdDSA-signed, and the app
refuses any that are not.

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
| `project.yml` | XcodeGen spec for the signed `.app` (needs Xcode). Adds Sparkle, which only the Xcode build links. |
| `App/` | Bundle-only files: the icon and the Sparkle keys of `Info.plist`. |
| `scripts/release.sh` | Builds, signs, and packages a release. |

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

## Releasing

Every push to `main` publishes a release
(`.github/workflows/release.yml`). The version is the latest `v*` tag with
the patch number bumped, or `MARKETING_VERSION` in `project.yml` when there is
no tag yet. The workflow runs `swift test`, then `scripts/release.sh`, and
attaches three files to a GitHub release:

| File | Use |
|---|---|
| `DBKonn.dmg` | First installs |
| `DBKonn-<version>.zip` | The archive Sparkle downloads |
| `appcast.xml` | Sparkle's feed. The app reads it from `releases/latest/download/appcast.xml` |

To build the same files locally, with Xcode installed, run
`scripts/release.sh 0.2.0`. They land in `dist/`.

### Signing keys

Sparkle's EdDSA key pair is in the login keychain under account `dbkonn`. Its
public half is `SPARKLE_PUBLIC_KEY` in `project.yml`. CI needs the private
half as the `SPARKLE_PRIVATE_KEY` repository secret:

```sh
BIN=.build/xcode-packages/artifacts/sparkle/Sparkle/bin   # after one release.sh run
$BIN/generate_keys --account dbkonn -x "$TMPDIR/dbkonn.key"
gh secret set SPARKLE_PRIVATE_KEY --repo tumugide/DBKonn-native < "$TMPDIR/dbkonn.key"
rm "$TMPDIR/dbkonn.key"
```

**Losing this key means installed copies can never update again.** Keep a
backup of it somewhere safe, outside the repo.

Developer ID signing and notarization are off. To turn them on, add these
repository secrets. The workflow then signs with the hardened runtime,
notarizes, and staples:

| Secret | Value |
|---|---|
| `DEVELOPER_ID_P12` | The Developer ID Application certificate and key, exported as `.p12`, base64-encoded |
| `DEVELOPER_ID_P12_PASSWORD` | That export's password |
| `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`, `NOTARY_PASSWORD` | Apple ID, team ID, and an app-specific password for `notarytool` |
