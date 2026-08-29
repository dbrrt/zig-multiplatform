# vendor/sqlite — the SQLite amalgamation

This repo's FIRST vendored external source, and the first thing in
`zmp-std` to require libc — both deliberate exceptions the design doc
already scoped: `zmp.db` "needs a real external library (SQLite) this
codebase doesn't yet link against on any target" (zmp-std/std.zig's old
header), and re-implementing an SQL engine to preserve the zero-deps
boast would be the wrong kind of purity.

## Provenance

- **Version**: 3.50.4 (SQLITE_VERSION in sqlite3.h)
- **Source**: https://sqlite.org/2025/sqlite-amalgamation-3500400.zip
- **sha256 (zip)**: `1d3049dd0f830a025a53105fc79fd2ab9431aea99e137809d064d8ee8356b032`
- **sha256 (sqlite3.c)**: `e3f5d6901e7492af4a1fc8c4d745cae84c264942524c3fbfc02b82a5ca8818c8`
- **License**: public domain (https://sqlite.org/copyright.html)
- Committed in full (~8.9 MB) — standard amalgamation practice: CI and
  consumers need no network, and the bytes that were reviewed are the
  bytes that build. `sqlite3.h` is committed for reference/provenance
  only; `zmp-std/db/db.zig` hand-declares the ~15 externs it uses
  (the repo's no-cImport house style) and never compiles against it.

## Compile flags (build.zig's `attachSqlite`)

- `-DSQLITE_OMIT_LOAD_EXTENSION` — no dlopen dependency and no
  extension-loading attack surface; nothing in zmp.db exposes it anyway.
- `-DSQLITE_THREADSAFE=1` (serialized) — zmp handles carry their own
  locks, but =1 keeps a raw `Db` safe to hand across threads without
  documenting a footgun; the mutex cost is irrelevant at zmp.db v0's
  scale (noted, not measured).

## Where it links

Exactly the targets whose `zmp.platform.caps.has_db` is true — linux,
android, apple families (see `attachSqlite`'s why-comment in build.zig
for how the pairing is kept honest). wasm (no libc, no VFS) and windows
(this repo can't run a Windows binary to verify the win32 VFS) stay
`has_db = false` and `zmp.db` returns `error.NotImplementedOnThisPlatform`
there.

## Updating

Download the new amalgamation zip from sqlite.org, verify its sha256
against the release page, replace `sqlite3.c`/`sqlite3.h`, update this
file's version/URL/hashes, and run `zig build test && zig build matrix`.
