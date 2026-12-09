# Vendored: mysql-nio

| | |
|---|---|
| Upstream | https://github.com/vapor/mysql-nio |
| Revision | `7fa853040169b604a16b963f23b481772f4ac181` (tag `1.9.1`) |
| License | MIT — see `LICENSE` |
| Local changes | `patches/0001-dbkonn.patch` |

## Why it is vendored

`caching_sha2_password`, the only login method MySQL 9 still has and the
default since 8.0, was broken in two ways:

1. **The scramble was 21 bytes.** `HandshakeV10` reads the 20-byte nonce plus
   its NUL terminator, and the plugin hashed all 21. The server's fast path
   (a cached password) therefore never matched, so *every* login fell through
   to full authentication. Over TLS that still works, because the password is
   then sent as-is. Without TLS the password is XORed with the nonce and
   RSA-encrypted, and the off-by-one nonce garbles every password of 20 bytes
   or more: `Access denied (using password: YES)`, while DataGrip and the
   `mysql` CLI log in fine with the same credentials.
2. **An empty password got a non-empty response**, which libmysqlclient never
   sends.

Also: the pipeline's last `ErrorHandler` called `assertionFailure` on any
error nobody handled. MySQL 8.0.24+ sends an error packet before closing a
session idle past `wait_timeout`, so an idle connection crashed debug builds.
The patch closes the channel instead.

The login bugs reproduce with `Tests/DBKonnDriversTests/MySQLAuthMatrixTests.swift`.

## What was removed

Tests and DocC were dropped, and the test target was removed from
`Package.swift`. `Sources/` is otherwise byte-identical upstream.

## Updating

1. Check out the new upstream revision.
2. Copy `Sources/` over, minus `Docs.docc`.
3. `patch -p1 < patches/0001-dbkonn.patch` — drop any hunk upstream has
   fixed.
4. If upstream fixes this *and* ships a release, delete this directory and
   depend on the release instead.
