# Vendored: tds-nio

| | |
|---|---|
| Upstream | https://github.com/aaronjedwards/tds-nio |
| Revision | `2c92ba09ade4c97b07e38dd58a3cdc58ef05efa2` (`main`, 2026-06-05; one commit past tag `0.1.0-alpha.1`) |
| License | Apache-2.0 — see `LICENSE` and `NOTICE.txt` |
| Local changes | `patches/0001-lease-api.patch` |

## Why it is vendored

tds-nio is the only pure-Swift SQL Server driver. Upstream pins
`postgres-nio` 1.21.x in its `Package.resolved`, and builds fine in isolation.
But it compiles against `postgres-nio`'s `_ConnectionPoolModule`, whose
`leaseConnection()` now returns a `ConnectionLease<Connection>` rather than a
bare connection. Resolved together with the `postgres-nio` 1.33 that DBKonn
needs, `Pool/TDSClient.swift` fails to compile:

```
error: cannot convert return expression of type 'ConnectionLease<TDSConnection>' to return type 'TDSConnection'
```

The patch adopts the lease API exactly as `PostgresClient` does (hold the
lease, release it in `defer`). It touches only `TDSClient`, the pooled entry
point, which DBKonn does not use — DBKonn talks to `TDSConnection` directly.

## What was removed

Tests, snippets, scripts, and DocC were dropped, and the test targets were
removed from `Package.swift`. `Sources/` is otherwise byte-identical upstream.

## Updating

1. Check out the new upstream revision.
2. Copy `Sources/` over, minus `Documentation.docc`.
3. `git apply patches/*.patch` — if upstream has adopted the lease API, drop
   the patch.
4. If upstream both fixes this *and* ships a release, delete this directory
   and depend on the release instead.
