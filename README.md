# ZMP — Zig Multiplatform

A working v0 slice of the framework laid out in the design doc: one Zig
core, shared across platforms through a generated-C-ABI boundary, with a
comptime-reflection manifest generator standing in for a separate IDL.

This README says plainly what's real, what's illustrative, and what's
still roadmap — so nothing here reads as more finished than it is.

## What's real (compiles and runs in this repo, today)

Run it yourself:

```
./tools/zmp test               # 109 unit tests + the native conformance test below, all in one step
./tools/zmp ci                  # the FULL verification sweep, one command — see the bullet below
./tools/zmp build             # host-native static lib: zig-out/lib/libledger_core.a
./tools/zmp matrix            # cross-compiles the core for EVERY platform/arch row:
                              #   ios-aarch64, ios-sim-aarch64, macos-{aarch64,x86_64},
                              #   android-{aarch64,x86_64}, windows-x86_64,
                              #   linux-{aarch64,x86_64} -> zig-out/targets/<row>/
./tools/zmp wasm              # wasm32-freestanding: examples/ledger/platforms/web/ledger_core.wasm
./tools/zmp conformance        # a real C program exercising the native static lib through the
                              # actual C ABI — the same operations generated.test.mjs runs against
                              # wasm, proving §1's "one binary semantics everywhere" for real
./tools/zmp desktop           # Linux GTK4 desktop shell over the SAME native static lib, through
                              # zmp_abi.h — the native callback path driven from a real GUI event
                              # loop (needs libgtk-4-dev; `--run` to launch it)
./tools/zmp compoze-test      # compoze (the UI library): differ op-sequence tables, the fuzz
                              # invariant apply(diff(A,B))==B against an independent oracle, the
                              # counter + ledger demos driven headlessly, and the DOM adapter
                              # exercised over the REAL wasm in Node — no GUI, no toolchain
./tools/zmp compoze-desktop   # the same demos as real GTK4 windows (needs libgtk-4-dev);
                              # --run-ledger launches the five-pane ledger UI
./tools/zmp compoze-web-serve # the same demos in a browser: zig-out/compoze-web on :8731
just compoze-explorer         # the component explorer (Storybook-lite): browse the kit's 11
                              # components + stories with a live actions log — one Zig view,
                              # rendered native (GTK4) and in a browser (responsive = mobile)
./tools/zmp swift-test        # compiles the hand-written Swift binding with swiftc and runs a
                              # console sample against the SAME native static lib — the operation
                              # sequence conformance.c runs, driven from Swift (needs a Swift toolchain)
./tools/zmp bindings          # comptime-reflects api.zig -> zmp.abi.json (host wire layout)
./tools/zmp bindings-wasm32   # the SAME reflection, but run as wasm32-wasi (Node WASI) so the
                              # wire offsets are correct for the actual wasm32 target — see §3.1a
./tools/zmp web-test          # loads the real .wasm into Node and exercises it end-to-end (hand-written)
./tools/zmp gen ts            # generates examples/ledger/platforms/web/src/generated/ledger.generated.ts
./tools/zmp gen swift         # generates .../ios/Sources/Ledger/Generated/Ledger.generated.swift
./tools/zmp gen kotlin        # generates .../android/.../Generated/Ledger.generated.kt
./tools/zmp gen all           # all three
./tools/zmp init <name> <dir> # scaffold a standalone project (vendored copy) — see the bullet below
./tools/zmp init <name> <dir> --dep # same, but as a real build.zig.zon dependency instead
./tools/zmp package web       # assemble + pack + install + verify a real npm package
./tools/zmp store-test        # proves zmp.store's wasm host-import backend works
./tools/zmp wasi-store-test    # proves zmp.store's WASI file-I/O backend works (real preopened dir)
./tools/zmp log-test           # proves zmp.log's wasm host-import backend works
./tools/zmp random-test        # proves zmp.crypto.randomBytes's wasm host-import backend works
```

Then to prove the *generated* (not hand-written) TS binding actually works
against the compiled binary:

```
node examples/ledger/platforms/web/test/generated.test.mjs
```

* **`runtime/core/`** — the platform-INDEPENDENT machinery: the handle
  table (generation-counted, refcounted, calls `deinit` at zero),
  `Callback`, a callback-driven `Future`, and the `EventLoop` work queue.
  These files compile identically for every row in the matrix and are
  forbidden from importing `runtime/platform/*`.
* **`runtime/platform/`** — one file per platform family (`apple.zig`,
  `android.zig`, `linux.zig`, `windows.zig`, `wasm.zig`, plus a fallback
  `other.zig`) behind a comptime dispatcher (`platform.zig`) — ZMP's
  expect/actual as files. Each file honors a contract (`name`, `caps`,
  `nowMs`, `sharedLibFileName`) enforced by a `comptime` block, so a
  platform file missing a declaration fails at compile time on exactly
  the target it broke. The clocks are genuinely per-platform: a raw
  `clock_gettime` syscall on Linux/Android (no libc), `ntdll.
  RtlGetSystemTimePrecise` on Windows, libSystem on Apple, and — the case
  that justifies the whole directory — a `Date.now` host import on
  wasm-freestanding, which has no clock at all. The compiled wasm binary
  visibly declares `env.zmp_host_now_ms` as a required import, and the
  web harness asserts that instantiation *without* it is rejected.
* **`examples/ledger/core/{api,ledger}.zig`** — a real expense-splitting engine
  (the same domain the design doc's Phase 0 names) with its own test
  suite, including a test that asserts `settle()` does *not* resolve
  until the event loop is drained — the actual proof that the async
  boundary decouples "call returns" from "result ready".
* **`tools/genabi/main.zig`** — walks `api.zig` via `@typeInfo` (no
  parser, no IDL) and emits `zmp.abi.json`: every record, object, error
  set, and method signature, with async methods and callback-registration
  methods flagged. This is the concrete proof of the design doc's central
  claim in §3.1.
* **`examples/ledger/core/lib.zig`** — the C ABI implementation
  (`zmp_abi.h`) backing the native static library, all nine matrix rows,
  and the wasm build, from one source file.
* **`zig build matrix`** — cross-compiles that core as a static library
  for iOS (device + simulator), macOS (both arches), Android
  (arm64 + x86_64), Windows, and Linux (both arches), from a Linux host
  with no platform SDK installed, each into its own
  `zig-out/targets/<platform-arch>/` directory. Compilation is the part
  Zig owns (§1); linking against Apple system libs, AAR packaging, and
  signing remain platform-side steps, as the design doc scopes them.
* **`examples/ledger/platforms/web/test/run.mjs`** — loads the actual compiled
  `ledger_core.wasm` into Node and drives it through the raw C ABI:
  init → add person → add expense → balance query → release, asserting a
  released handle is provably unusable afterward. This script is also
  what caught a real bug: an earlier draft of the ABI passed small
  records *by value*, which Zig's wasm32 C ABI lowers differently than
  its native-target ABIs (register-splitting vs. indirect-by-pointer,
  chosen by struct size) — silently reading garbage on one target. The
  fix (§4.1 restated precisely): **records cross by const pointer, and
  the handle is a bare `u64`**, never a struct passed by value. See the
  comment on `zmp_handle` in `zmp_abi.h`.
* **`compoze/`** — a dead-simple multiplatform UI library: one Zig
  `view(state)` function, rebuilt per frame and diffed against a retained
  tree, the difference crossing to each host as a flat buffer of
  pointer-free 32-byte mutation ops (byte-identical on wasm32 and native —
  the layout-divergence bug class from this file's `zmp_handle` story,
  closed by construction). The protocol is pull-only: compoze never
  invokes a host callback, so the fires-under-a-lock deadlock documented
  two bullets down cannot exist, and the wasm host — which cannot take C
  function pointers — needs nothing special. Ten node kinds (exactly the
  vocabulary the hand-written GTK4 and SwiftUI shells share), two real
  adapters: GTK4 (`compoze/adapters/gtk4`, ~590 lines of C) and the DOM
  (`compoze/adapters/web`, dependency-free JS). The five-pane ledger
  screen is expressed once (`compoze/examples/ledger-ui/view.zig`, ~70
  lines) and was verified rendering and settling on BOTH — a real GTK4
  window on a nested X server and real Chrome — with identical +50/−50
  balances and `settlement-1` receipts. Trust is headless: the differ's
  exact-op tables, a seeded fuzz invariant (`apply(diff(A,B)) == B`)
  checked against `MockTree` — an op applier written before and
  independently of the differ, which found a real protocol bug on seed 0
  (root replacement destroyed the still-attached old root) — and both
  demos driven through the full runtime with no GUI, all in
  `zig build test`. See `compoze/README.md` for the wire format and the
  blunt list of what v0 does not do.
* **`examples/ledger/platforms/ios/Sources/Ledger/{Ledger,Marshal,Runtime}.swift`**
  — the hand-written Swift binding, now compiled by `swiftc` and executed
  against the real native static library on the host
  (`./tools/zmp swift-test`), with `Sample/Console/Verify.swift` asserting
  the same sequence and the same numbers `conformance.c` does. This
  section's whole style is claims tied to a step that runs, so: a
  compiler had never seen this file before, and it did not compile. What
  the compiler and the sample caught, all of it real:
  `Marshal.swift` decoded a `zmp_sync_event.data` member that does not
  exist (the struct is deliberately flat) and fabricated an empty
  `Person` instead of decoding one; `withZmpPersonArray` appended an
  `UnsafePointer` into a `[zmp_person]` and wrapped its result in
  `Result<R, Never>`; `addExpense` called a throwing function without
  `try` inside a non-throwing closure; `settle()`'s `if let error = try?`
  bound `Void` and inverted its own success test; `Marshal.swift` used
  `Date` without importing Foundation; `Package.swift` compiled
  `Generated/`, which redefines every type in the module; and **nothing
  pumped the event loop**, so `await settle()` could never resume.
  The deepest one was in the **core**, not the binding, and no previous
  host could hit it: `ledger.zig`'s `addPerson` stored the record's slices
  without duping them (unlike `init`, which dupes `group_name`), so a
  Swift `withUTF8` buffer — valid only inside its closure — left the core
  holding dangling pointers and the person silently unfindable one call
  later. `conformance.c` passes string literals and the GTK shell keeps
  its own heap roster, so both were accidentally safe, which is precisely
  why it survived this long: it takes a host whose natural string idiom is
  a *scoped* buffer to expose it. `addPerson` now copies, like `init`
  always did, and `ledger.zig` carries a test that reuses the caller's
  buffer immediately after the call — verified to fail against the old
  borrowing version. Verifying this on
  linux-x86_64 is meaningful for iOS-arm64 because the host wire layout
  *is* the 64-bit layout (a `Person` is 32 bytes on both; only wasm32
  differs) — see the matrix comment in `build.zig`.
* **`examples/ledger/platforms/linux-gtk/main.c`** — the GTK4 desktop
  shell, and the second host to catch a real ABI-level bug. Being the
  first host whose event listener wants to *query* the core (refresh the
  balances a sync event just changed), it deadlocked instantly: lib.zig
  holds the handle's non-recursive lock across the whole exported call,
  and fires listeners inside that critical section, so a
  `zmp_ledger_balance_of()` from inside a listener blocks on the lock
  its own caller holds. **A sync-event listener must not call back into
  the same handle**; the shell defers its refresh with `g_idle_add` so
  it runs after the call returns. Neither prior host could hit this —
  `conformance.c`'s listener only prints, and the web host polls the
  event queue instead of using callbacks — and any future Swift/Kotlin
  binding whose listener updates a view from core state will hit it
  first thing.
* **`zmp-std/{time/,serde/,store/,log/,task/,crypto/,http/}`** — seven of
  the eight §6 modules, one directory per module so per-platform backends
  stay inside the module that needs them. `time` reads its clock through
  `zmp.platform.nowMs()` — no file in zmp-std switches on the target
  directly; that's the layering rule the platform directory enforces.
  `serde/json.zig` is the concrete proof that `toJson`/`fromJson` need no
  annotation or registration step — the
  kotlinx.serialization-without-a-compiler-plugin claim from §6.
* **`zmp.crypto`** — the design doc's own §6 wording says "delegate to
  platform (CryptoKit/BoringSSL/WebCrypto); never hand-roll," written
  with TLS/AEAD/key-management operations in mind — but hashing and HMAC
  turned out to be a genuinely different case: Zig's own standard
  library ships real, actively-maintained SHA-256/HMAC-SHA256
  implementations in pure Zig, so using them isn't "hand-rolling
  crypto", it's using the same trusted library every other Zig program
  already does — and it needs **zero external linking on any target,
  including wasm**, unlike `zmp.db` (see below for why `zmp.http` turned
  out to have its own zero-external-linking path too, on native
  platforms at least). Verified against actual published
  test vectors, not just "doesn't crash": SHA-256("abc") and SHA-256("")
  both match their NIST test vectors exactly, and HMAC-SHA256 matches a
  standard, independently-checkable reference vector. **Secure random
  generation is real too now**, despite needing actual platform trust
  rather than pure computation: `zmp.crypto.randomBytes` delegates to a
  new `zmp.platform.randomBytes`, and it turns out every platform family
  needs only a single OS entropy syscall, not a full CSPRNG library —
  `getrandom` (raw syscall) on Linux/Android, `getentropy` (chunked at
  its 256-byte-per-call limit) via libc on Apple/`other.zig`,
  `RtlGenRandom`/`SystemFunction036` from advapi32 on Windows (simple
  enough to implement despite being unverifiable here, the same
  reasoning that already covered `sleepMs`'s `Sleep` call), WASI's own
  `random_get` syscall, and a `crypto.getRandomValues`-backed host import
  on wasm-freestanding — a browser tab has no OS entropy syscall to call
  directly any more than it has a filesystem or a blocking wait. Proven
  at two levels: `platform.zig`'s own test draws two buffers and asserts
  they differ (and aren't all-zero, ruling out the degenerate stub), and
  — since nothing in the ledger example calls `randomBytes` yet —
  `zmp-std/crypto/wasm_random_probe.zig`, compiled to real
  `wasm32-freestanding` and run under a genuine `crypto.getRandomValues`
  shim (`./tools/zmp random-test`), proves the browser host-import path
  specifically, the same "standalone probe proves what the ledger
  example doesn't exercise" pattern as `zmp.store`/`zmp.log`'s probes.
  **Key derivation is real now too**: HKDF-SHA256
  (`hkdfSha256Extract`/`hkdfSha256Expand`, RFC 5869) and PBKDF2-HMAC-SHA256
  (`pbkdf2Sha256`, RFC 2898/NIST SP 800-132) are, like hashing/HMAC, pure
  computation built entirely on top of HMAC — no OS keystore or secret
  storage involved — so `std.crypto.kdf.hkdf`/`std.crypto.pwhash.pbkdf2`
  are exactly as trustworthy to lean on here as `std.crypto`'s
  SHA-256/HMAC already are. Verified against real published vectors, not
  just "doesn't crash": HKDF-SHA256 matches RFC 5869's Test Case 1
  exactly (both the extracted PRK and the expanded 42-byte OKM), and
  `pbkdf2Sha256` matches the standard published PBKDF2-HMAC-SHA256
  vectors for `password`/`salt` at both 1 round and 4,096 rounds. Only
  what genuinely needs an OS-backed secret store (a keychain/keystore to
  *hold* a derived key at rest) or is TLS-shaped stays Phase 3/4 — pure
  computation, however standards-compliant, can't provide that trust on
  its own.
* **`zmp.http` — a real, seventh §6 module, not roadmap anymore** —
  a deliberately minimal HTTP/1.1 client (`get`, plain text, no TLS,
  IPv4-address-in rather than hostname-in) built on a new
  `zmp.platform` primitive: `tcpConnect`/`tcpSend`/`tcpRecv`/`tcpClose`,
  real raw-syscall sockets on Linux/Android (`socket`/`connect`, then
  the same `read`/`write` file I/O already uses — a connected TCP fd
  behaves exactly like a file descriptor once `connect` succeeds, so no
  separate `send`/`recv` syscalls were even needed) and real POSIX
  sockets via libc on Apple/`other.zig`. `caps.has_raw_sockets` is
  honestly `false` on Windows (Winsock's `WSAStartup` lifecycle,
  unverifiable here, same reasoning as its file I/O) and on both sides
  of wasm (no raw sockets in a browser sandbox; WASI preview1 has no
  general outbound `connect`) — `zmp.http` surfaces that as
  `error.NotImplementedOnThisPlatform` rather than guessing at a
  `fetch`-shaped API it doesn't have yet. The protocol logic itself
  stays pure, testable computation on top: `parseResponse` is unit-tested
  against canned bytes with no network at all (status line, header/body
  split, a body-less 204, a 404, and two malformed-input rejections).
  Proven end to end, not just at the parsing layer: a real test spawns a
  raw-socket listener on a worker thread — the same self-hosted-peer
  approach `runtime/platform/platform.zig`'s own new TCP test uses — and
  `get()` drives an actual request over an actual loopback socket against
  it, asserting the server saw the right request line and `Host` header
  before it will even respond, and that the client parsed the real
  201-with-a-JSON-body response back correctly. Confirmed rigorous the
  same way as this session's other concurrency/timing fixes: deliberately
  corrupting the `Host` header sent by `get()` made the test fail with
  `error.MalformedResponse` (the hand-rolled test server refuses to
  respond to a request it doesn't recognize), before the corruption was
  reverted. **DNS resolution is real too now, via `getByHostname`** —
  the "caller supplies a resolved IPv4 address" gap turned out to have
  the same shape as the rest of this module: DNS (RFC 1035) is just
  another wire protocol over a socket, this time UDP, so
  `zmp-std/http/dns.zig`'s `resolveA` is a hand-rolled stub resolver
  (one query type — `A` records only, one round trip, no
  `/etc/resolv.conf` reading — a caller passes the resolver's address
  explicitly) built on two new `zmp.platform` primitives,
  `udpConnect`/`udpSend`/`udpRecv`/`udpClose`, implemented the same
  raw-syscall-on-Linux/Android-and-libc-elsewhere way as the TCP ones
  above (a `connect`ed UDP socket's `read`/`write` work exactly like a
  TCP one's do). `udpRecv` takes an explicit timeout — UDP has no
  connection to notice has died, so a non-responding resolver needs a
  real bound, proven by its own test (a self-hosted UDP peer that
  receives a datagram and silently never replies, confirmed to time out
  rather than hang) and by a second test proving Linux's real behavior
  is *different* from a naive assumption: sending to a closed UDP port
  gets an almost-instant `ECONNREFUSED` from the kernel's ICMP handling,
  not a timeout — checked by hand against this exact sandbox with a
  Python probe before the test was written, so the test asserts the
  real failure mode instead of a wrong guess. The DNS wire parsing
  itself is bounds-checked, network-input-is-untrusted code (a
  `skipName` walker handles both literal labels and compression
  pointers; `parseAAnswer` rejects a truncated message rather than
  reading out of bounds) with six unit tests against hand-built
  messages — including one that genuinely caught a bug in the test
  fixture itself (a wrong length prefix on a hand-encoded label),
  caught precisely *because* the bounds-checking code refused to read
  past it rather than silently misparsing. And then proven against the
  real internet, not just canned bytes: `resolveA("example.com",
  google_dns, ...)` does an actual UDP round trip to `8.8.8.8` and gets
  back a real, current answer.
  **`Content-Length` is honored now, in both `get` and `getAsync`** —
  previously completion was decided solely by read-until-EOF (the
  `Connection: close` contract), which meant a server that honors
  `Content-Length` but holds the connection open stalled both clients
  until the server's own idle timeout, and a body truncated below its
  declared length came back as a silently short 200. Three pure,
  unit-tested helpers (`contentLength` — case-insensitive per RFC 9110,
  whitespace-tolerant; `isResponseComplete`; `isTruncated`) now drive
  both read loops: a fully-arrived declared body completes the response
  immediately (no waiting on close), EOF remains the honest terminator
  for responses with no declared length, early-close below the declared
  length is a real `MalformedResponse`, and `parseResponse` bounds the
  returned body to the declared length so trailing bytes can't leak in.
  Proven at the socket level with three new tests: `get` and
  `getAsync` each complete promptly against a real server that responds
  with a `Content-Length` and then deliberately never closes (the async
  one resolves inside its own 1.5s deadline while the server still
  holds the socket for 3s), and a server that promises 100 bytes,
  sends 5, and closes gets `MalformedResponse`, not a short body.
  Rigor-checked by neutralizing `isResponseComplete`: both its unit
  test and the real-socket async test failed (the latter at its
  deadline with the future unresolved — exactly the old stall), before
  being restored.
  **`Transfer-Encoding: chunked` is real now too** — and closing it
  fixed a genuine silent-corruption case, not just a missing feature:
  the old code returned a chunked response's body with the chunk
  framing (size lines, CRLFs, trailers) leaked into it verbatim.
  `isChunked` (case-insensitive header + comma-list token match, and —
  per RFC 9112 §6.3 — taking precedence over any bogus `Content-Length`
  sent alongside), `scanChunked` (a pure framing walker whose unit test
  asserts EVERY strict prefix of a valid message scans `incomplete`,
  never `invalid` or `complete` — the property the read loops rely on
  when a response splits at an arbitrary byte boundary), and
  `decodeChunked` (framing stripped to just the payload; broken framing
  is `MalformedResponse`) now drive completeness, truncation, and body
  decode in both clients. Chunk extensions tolerated, trailer fields
  skipped (nothing reads them — same no-untested-surface rule as the
  header map). Proven over a real socket: a server that responds
  chunked and never closes — `get` completes via the framing and
  returns the decoded payload. Rigor-checked by neutralizing
  `isChunked`: four tests failed at once, including the real-socket
  one, before being restored.
* **`zmp.log`** — the Kermit/Napier analogue, leveled/tagged/`fmt`-style
  logging through `zmp.platform.logLine`: real stderr output on
  Linux/Android (raw syscall)/Apple/`other.zig` (libc), a
  `console.debug`/`info`/`warn`/`error`-shaped host import
  (`zmp_host_log`) on the browser, a genuine WASI `fd_write`, and a
  documented no-op on Windows (logging has no error channel at all —
  see its doc comment — so there's no honest way to surface "not
  implemented" the way file I/O does; still unverifiable without a way
  to run a compiled Windows binary here). Proven at both the pure-
  formatting level (`shared.formatLogLine`'s own tests) and the
  wasm-host-import level: `zmp-std/log/wasm_log_probe.zig`, compiled to
  real `wasm32-freestanding` and run under a JS shim
  (`./tools/zmp log-test`), asserts all four levels arrive with the
  right tag and correctly `fmt`-formatted message — the same "nothing
  in the ledger example calls this yet, so a standalone probe is what
  actually proves the host-import path" reasoning as `zmp.store`'s probe.
  The two native smoke tests that call the real stderr write path
  (here, and `runtime/platform/platform.zig`'s own `logLine` test) run
  it through a `silenceRealStderr` helper that `dup2`s fd 2 to
  `/dev/null` for the call and restores it after — the write(2) syscall
  still genuinely happens, only its destination changes. Without that,
  zig 0.16's build runner unconditionally re-dumps a passing test's
  captured stderr and a stale, always-set "failed command: ..." string
  whenever `result_stderr.len > 0` — reading exactly like a failure in
  `zig build test`/`just test` output even though the step, and the
  overall build, both exit 0.
* **`zmp.task`** — the kotlinx.coroutines analogue §6 itself calls
  "partial", built directly on `EventLoop`/`Callback`/`Future` rather
  than a coroutine runtime of its own: `CancelToken` (cooperative, not
  preemptive — this v0 event loop has no threads to interrupt mid-task,
  so only a still-*queued* task can be skipped) and `Scope`, which owns
  a set of child tokens and cancels all of them together — §7's "scopes
  that cancel children" line made real, where cancelling the *scope*
  cascades to every child without touching each one individually (a
  child's `isCancelled` walks its `parent` link rather than the parent
  reaching into its children). Platform-independent by construction —
  no wasm probe needed, since it never touches `zmp.platform` at all.
  Five tests cover the real behaviors: doesn't run inline, a
  pre-cancelled task is skipped, scope-level cancellation cascades to
  two independently-spawned children, an uncancelled scope's tasks run
  normally, and creating/freeing a scope's children is *not* itself a
  cancellation (a real, deliberate design decision, not an oversight —
  see the test's own comment on why).
* **`zmp.platform.sleepMs`** — the "timers" half of §7's "small event
  loop plus a structured task API" line (`zmp.task` stays platform-
  independent by design, so this lives in the platform layer itself, for
  any composing code to call): one real syscall per platform family —
  `nanosleep` on Linux/Android/Apple/`other.zig`, kernel32 `Sleep` on
  Windows (simple enough, unlike the file-I/O/ntdll gap, that it gets a
  real implementation despite being just as unverifiable here), WASI's
  genuine blocking `poll_oneoff` with a clock subscription, and — the
  one case with no real blocking-wait syscall to call at all — a
  busy-spin against the host clock on wasm-freestanding, technically
  correct but exactly what `caps.blocking_forbidden` warns a caller away
  from there. Proven by actually measuring wall-clock time elapse around
  a real call, then confirmed rigorous the same way as the concurrency
  fixes above: deliberately breaking the ms→ns unit conversion
  (introducing exactly the class of bug a timespec conversion invites)
  made the test fail, before the fix was reverted.
* **`zmp.store`, with real persistence** — `save`/`load` round-trip a
  Store's entries through `zmp.platform`'s new file-I/O contract
  (`readFileAlloc`/`writeFileAll`/`deleteFile`, added to the same
  per-platform dispatcher §6 above describes): Linux and Android via raw
  syscalls (no libc dependency — the same reasoning `nowMs` already
  used), Apple and the `other.zig` fallback via plain libc, and
  **wasm-freestanding via a host import** (`zmp_host_store_get`/`_set`/
  `_delete`) matching `zmp_host_now_ms`'s exact pattern, since a browser
  has no filesystem at all. Windows honestly returns
  `error.NotImplementedOnThisPlatform` — a correct implementation needs
  ntdll's object-attributes dance, and this codebase has no way to run a
  compiled Windows binary to verify one, so a stub that admits the gap
  beats a guess that might be silently wrong. Every real backend is
  proven, not just declared: `runtime/platform/platform.zig`'s own test
  round-trips a real file where `caps.has_file_io` is true; `zmp.store`'s
  own tests save from one `Store` instance and load into a **separate**
  one to prove actual file persistence, not just that one in-memory map
  survived; and `zmp-std/store/wasm_store_probe.zig` — compiled to real
  wasm32-freestanding and run under a JS `Map`-backed host-import shim in
  `zmp-std/store/test/wasm_store_probe.test.mjs` (`./tools/zmp
  store-test`) — proves the browser path specifically, since nothing in
  the ledger example currently calls `Store`. Along the way this also
  found and fixed a real *latent* bug: `wasm.zig`'s WASI clock branch
  still called `std.time.milliTimestamp()`, an API this Zig release
  removed, and it had compiled cleanly as unreachable dead code (nothing
  calls `Instant.now()` while targeting `wasm32-wasi`) ever since.
* **`zmp.store`'s WASI backend, too** — `wasm.zig`'s `wasi_fs` implements
  the same `readFileAlloc`/`writeFileAll`/`deleteFile` contract for real
  against WASI's `path_open`/`fd_read`/`fd_write`/`path_unlink_file`,
  including the longest-prefix `fd_prestat_get`/`fd_prestat_dir_name`
  matching WASI's sandboxed "preopened directories" model requires
  before any path can be opened at all. Proven the same way as the
  freestanding backend: `zmp-std/store/wasi_store_probe.zig`, compiled to
  real `wasm32-wasi`, run under Node's WASI implementation with a
  genuine `--preopens`-style directory mapping (`./tools/zmp
  wasi-store-test`) — the test doesn't just trust the probe's own
  "success" return, it independently checks the real host filesystem to
  confirm the file was actually written and then actually deleted, not
  merely that WASI's view of it says so.
* **Per-object locking, making §4.3's threading contract real** —
  `runtime/core/handle.zig`'s `HandleTable` gained a `lock`/`unlock`
  pair (one `std.atomic.Mutex` per slot; `std.Thread.Mutex` doesn't
  exist in this Zig release, moved behind the same `std.Io`
  runtime-instance abstraction that blocked plain file I/O — see
  `zmp.store`'s note above), and `lib.zig` brackets every call into an
  exported object with it. This is proven at two levels, not just
  declared: `handle.zig`'s own test spawns 8 real `std.Thread`s doing
  40,000 increments total on one handle and asserts the exact count —
  and, to make the point unmissable, first confirmed the test can
  actually fail: running the identical test with the lock calls removed
  produced 7,996 instead of 40,000 (a genuine lost-update race, not a
  hypothetical one). `conformance.c` then proves the same thing through
  the real C ABI with actual POSIX threads — 8 pthreads × 2,000 calls
  each of `zmp_ledger_add_expense` on one handle, landing on the exact
  expected balance. The honest gap that's left: `zmp_ledger_settle`'s
  completion callback runs later, from inside `zmp_run_event_loop`,
  decoupled from any handle-locked call — stated plainly in `lib.zig`
  and the roadmap below rather than papered over. Fixing the lock
  itself also surfaced a real bug: the naive `std.Thread.yield()`-based
  spin-wait broke the `wasm32-freestanding` build outright
  (`std.Thread.yield` needs `std.posix.errno`, which doesn't exist with
  no OS underneath at all) — replaced with the portable
  `std.atomic.spinLoopHint()`, which needs none.
* **The shared `EventLoop` itself is now thread-safe too** — a deeper
  gap the per-object lock above didn't touch: `EventLoop` is a
  *singleton*, one instance shared by every `Ledger` in a process (not
  one per object, unlike `HandleTable`), and it had no synchronization
  of its own at all until now. `post`/`run` each lock a single mutex per
  queue operation rather than across a whole drain — holding it for the
  full loop would deadlock the exact case
  `runtime/core/event_loop.zig`'s own reentrant-post test exercises (a
  task calling `post` again while the loop that's about to run it is
  still draining). Proven the same rigorous way as the object lock: a
  new test spawns 8 threads posting 2,000 tasks each straight at the
  same `EventLoop` and asserts all 16,000 ran exactly once (via an
  atomic counter, isolating "did the queue itself survive concurrent
  posts" from "did the increment race") — and running that identical
  test with the lock removed didn't just produce a wrong count, it
  **crashed with a memory-corruption abort** inside the allocator,
  confirming just how real the unsynchronized shared queue's race
  actually was.
* **`zmp.Guard` closes §4.3's last documented gap: the async-completion
  path is locked too, not just synchronous calls.** `settle()`'s
  completion task runs later, from inside `zmp_run_event_loop`, entirely
  decoupled from the call that originally posted it — without something
  extra, it would mutate the `Ledger`'s own state with no lock held at
  all, racing a concurrent `addExpense`/`balanceOf` on the same object.
  The fix keeps `examples/ledger/core/ledger.zig` pure domain logic, with
  no `Handle`/`HandleTable` of its own: `runtime/core/guard.zig` adds
  `Guard`, a type-erased `ctx` + lock/unlock function-pointer pair — the
  same `ctx`-plus-function-pointer shape `Callback` already uses for the
  reverse direction, applied here to Zig calling into Zig across an async
  boundary. `lib.zig` builds one closing over its own `HandleTable` +
  `Handle` and threads it through `api.Ledger.settle` into
  `ledger.Ledger.settleAsync`'s posted task, which locks/unlocks around
  its *entire* body — both the normal-completion branch and the
  already-settled early-return branch, proven separately by a test that
  counts lock/unlock calls through both paths. (The since-deleted
  `zmp_ledger_settle_sync` passed `null` instead — it held the same
  handle's lock across its own synchronous drain, and a second
  guard-driven lock attempt on that same non-reentrant mutex would have
  deadlocked; the self-deadlock lesson outlived the export.)
  `tools/genabi` was extended to recognize and hide `?Guard`
  parameters from the generated manifest, the same way it already hides
  `Allocator` and `*EventLoop` — confirmed by a bindings-drift check
  showing zero change to `zmp.abi.json` despite `settle`'s Zig signature
  gaining a parameter.
* **`examples/ledger/core/wire.zig`** — the C ABI's wire types
  (`ZmpMoney`, `ZmpPerson`, …) split into their own file so
  **`tools/genabi` reflects on them directly**, via `@offsetOf`/`@sizeOf`,
  and attaches real field offsets, sizes, and enum wire-codes to
  `zmp.abi.json` under each type's `wire` key — computed by Zig's own
  compiler, not hand-copied into a generator. `lib.zig` imports from the
  same file, so the implementation and what the generators see can never
  drift apart.
* **§3.1a — wire layout is target-dependent, and genabi now runs per
  target.** A `Person` is 32 bytes with 8-byte pointers (every 64-bit
  platform: Swift/iOS, Kotlin/Android, native) but 16 bytes with wasm32's
  4-byte pointers. The first version of this reflection only ran genabi
  compiled for the (64-bit) host, so `zmp.abi.json` told the TypeScript
  generator that `Person` was 32 bytes — silently wrong for the actual
  wasm32 binary, and it corrupted memory the moment the generated
  binding was actually run. The fix: **`zig build bindings-wasm32`**
  compiles `genabi` itself for `wasm32-wasi`, and
  **`tools/genabi/run-wasm32.mjs`** runs that binary under Node's
  built-in WASI implementation to capture a wasm32-*correct* manifest.
  `tools/gen-ts` consumes that one; `tools/gen-swift`/`gen-kotlin` use
  the host manifest, correctly, because every Apple/Android target here
  is 64-bit too.
* **`tools/gen-ts/generate.mjs`** — a real code generator, not a
  template dump: it derives every marshaling offset from the manifest's
  `wire` data, generates records, enums (with wire-code tables), an
  exhaustive error class per error set, a real decoder for the
  `SyncEvent` tagged union (reading its flat, inline-tagged wire struct
  at the right nested offsets), and a full `Ledger` class with real
  `zmp_alloc`-based string/record/list marshaling. Its output
  (`ledger.generated.ts`) is proven correct by
  `examples/ledger/platforms/web/test/generated.test.mjs`, which runs it
  — under Node's built-in TypeScript type-stripping, no `tsc`, no build
  step — against the actual compiled `.wasm` binary: construct, add a
  person, add an expense (nested record + list-of-records marshaling),
  query a balance, decode a typed `LedgerError`, **settle the ledger and
  get back a real receipt**, and **receive real `onSync` events** (an
  `expense-added` then a `settled` event, both with correct payload
  data) after adding an expense and settling. Getting this generator's
  first draft *right* took three real, caught-by-running-it bugs: a
  `push()` helper that silently dropped every array element past the
  first (so records showed only their first field), a `core()` that
  re-instantiated the wasm module on every call (destroying the handle
  table between method calls), and the wasm32-wire-layout bug above.
* **The web target drives the SAME `zmp_ledger_settle` /
  `zmp_ledger_set_listener` C-ABI path as every native platform** — the
  wasm callback bridge closed the gap the old `_sync`/event-queue
  workarounds papered over (deleted, not deprecated: their own doc
  comments demanded it). JS cannot mint a C function pointer, but it
  doesn't need to: on wasm32 a function pointer IS an index into the
  module's indirect function table, so `lib.zig` ships two in-module
  trampolines and exports their table indices
  (`zmp_wasm_settle_on_done` / `zmp_wasm_sync_listener`); a JS host
  passes the index where the C ABI wants a pointer plus an integer ctx
  id, and the trampolines forward into two mandatory `env` imports
  (`zmp_host_settle_done` / `zmp_host_sync_event`) that route ctx back
  through a JS-side registry. Honesty note: the bridge removed the
  *callback* workaround, not the need to pump — the generated binding
  still calls `zmp_run_event_loop()` explicitly after starting async
  work, because the v0 loop is a synchronous FIFO; a Phase-3 loop
  changes the pump, not this path.
* **`zmp.platform.Reactor` — Phase 3's foundation primitive, a real
  first step, deliberately not the whole thing** — a genuine
  readiness-polling backend (`epoll` on Linux/Android via raw syscalls,
  the same no-libc-dependency reasoning `nowMs`/file I/O/sockets already
  use): `reactorCreate`/`reactorAdd`/`reactorRemove`/`reactorWait`/
  `reactorClose`, answering "is this fd ready for I/O yet" — the piece
  the current synchronous-FIFO `EventLoop` doesn't have at all. Not
  wired into `EventLoop` itself yet, and said so plainly rather than
  implied: "a reactor that can tell you a fd is readable" and "the event
  loop dispatches from real I/O readiness" are two different, separably
  verifiable claims, and this is only the first. Proven with real
  sockets, not a mock of readiness: one test registers a real loopback
  TCP client fd, confirms an immediate poll reports zero events while a
  worker thread is still mid-`sleep` (genuinely not ready yet, not just
  "returned false"), then confirms a blocking wait reports the fd ready
  only once that thread's delayed write actually lands — and that the
  data the reactor said was there is actually readable afterward, not
  just a flag. A second test proves a `0`ms poll on a real fd that
  genuinely never becomes ready returns promptly (checked against
  elapsed wall-clock time, not just "didn't hang forever") rather than
  silently blocking despite the timeout. Confirmed rigorous the same way
  as this session's other concurrency/timing fixes: deliberately
  swapping the `EPOLLIN`/`EPOLLOUT` interest flag made both new tests
  fail for real (a write-interest registration falsely reporting a
  freshly-connected, always-writable socket as "ready" under a
  read-interest test), before the swap was reverted. Apple's kqueue
  backend followed later (see the roadmap bullet below); a real Windows
  async backend (IOCP — completion-based, not readiness-based, so not a
  drop-in implementation of this same contract) remains open.
* **`zmp.platform.tcpSetNonBlocking`, `Reactor`'s other necessary
  half** — a reactor alone doesn't fully deliver "never block a thread
  on I/O": pairing a still-*blocking* socket with `reactorWait` still
  risks a rare block on the read/send call itself, only a non-blocking
  one genuinely can't. `O_NONBLOCK` via the standard `F_GETFL`/`F_SETFL`
  `fcntl` dance (raw syscall on Linux/Android, libc's variadic `fcntl`
  on Apple/`other.zig`), plus a new `error.WouldBlock` that `tcpRecv`/
  `tcpSend` now report for a real `EAGAIN` — distinguished from every
  other failure the same way `udpRecv`'s `Timeout` already is, not
  folded into the generic `RecvFailed`/`SendFailed`. Proven together
  with `Reactor`, not each in isolation: a real non-blocking client
  connects to a real server that deliberately delays its response,
  confirms `tcpRecv` returns `WouldBlock` immediately (checked against
  elapsed time, not just "didn't error") while nothing has arrived yet,
  confirms `reactorWait` blocks until the delayed data actually lands,
  and confirms a second `tcpRecv` then succeeds for real — the full
  never-blocks-a-thread read path `Reactor` exists to enable. Confirmed
  rigorous the same way: deliberately disabling the `EAGAIN` detection
  made the test fail with the generic `RecvFailed` instead of
  `WouldBlock`, before the fix was restored. What this still doesn't do:
  wire either primitive into `EventLoop`/`Future` for a real async
  `zmp.http` call — that remains the honestly-disclosed next step, not
  implied as done by these two primitives existing.
* **`zmp.ReactorPump` — the actual "event loop dispatches from real I/O
  readiness" step, `runtime/reactor_pump.zig`** — closes the gap the two
  bullets above deliberately left open: a background OS thread loops
  calling `reactorWait` and, for each ready fd, *posts* the registered
  callback to the `EventLoop` — never calls it directly from the pump
  thread — so reactor-driven completion goes through the exact same
  queue-drain point `settle()`'s own completion task already does. Lives
  outside both `runtime/core/` (which must stay platform-independent and
  can never import `platform/*`) and any single `runtime/platform/<os>.zig`
  file (this is generic glue over the platform dispatcher's uniform
  `Reactor` interface, not a per-OS raw implementation) — real
  cross-platform application code belongs at exactly this level, the
  same place `zmp.exported` itself already sits. Proven with a real
  loopback socket and a real thread, not a simulated readiness signal:
  the *test's own thread* never calls `reactorWait` or a blocking
  `tcpRecv` at all — it only touches the socket from inside the callback
  the pump posted, after `loop.run()` actually drained it — which is the
  literal property this file exists to deliver. Confirmed rigorous the
  same way as every other primitive this session: temporarily making the
  pump thread swallow a ready event instead of posting it made the test
  fail for real (a timeout waiting for data that had, in fact, already
  arrived on the wire — proving the test genuinely depends on the
  posting behavior, not just on the socket eventually being readable),
  before the fix was restored. Also has its own regression test for a
  real bug the section below caught: `registerRead can re-arm the same
  fd after it fires once` proves a fired fd is actually usable a second
  time, not just registerable once — see that bullet for the story.
* **`zmp_std.http.getAsync` — a real async, `Future`-returning HTTP GET,
  the consumable API `ReactorPump` existed to make possible** — closes
  the loop the two bullets above left open. `getAsync` returns a
  `*zmp.Future(AsyncError!Response)` immediately; the response is read
  to completion, and the future resolved, entirely from inside
  `ReactorPump`-posted callbacks, never blocking the calling thread.
  Originally deliberately half-async (blocking connect + send, with
  the disclosure right here) — now fully non-blocking across all three
  phases; see the dedicated bullet further down for the connect/send
  work. Building and testing the first version found **two genuine
  bugs in the primitives the last two turns had already called
  "proven"** — both caught only by actually running an end-to-end async
  request, not by inspection, and both fixed before this bullet was
  written:
  1. A **use-after-free** in `getAsync`'s own completion path: a
     `defer self.allocator.free(bytes)` read `self.allocator` off of
     `self` — but `self.finish()`, called earlier in the same scope,
     had already `allocator.destroy(self)`d it. Segfaulted immediately
     and reliably (not a rare race) the moment a real response actually
     completed. Fixed by capturing the allocator into a local before any
     `finish()` call could run.
  2. A real bug in `ReactorPump` itself, found only because this test
     forces a real multi-chunk response (a single-write response never
     re-registers at all, so a first version of this test — one
     immediate write — never exercised the bug): `pumpLoop` dropped a
     fired fd from its own bookkeeping map but never called
     `reactorRemove` on the actual epoll instance, so a caller
     re-`registerRead`ing the same fd after a `WouldBlock` (exactly what
     `getAsync` does for a response that arrives in more than one
     read) hit a real `EEXIST` from `EPOLL_CTL_ADD` on an already-registered
     fd — silently resolving the future with a `RegisterFailed` error
     instead of ever delivering the real data. Fixed by having
     `pumpLoop` actually call `reactorRemove` when a fd fires, matching
     what `registerRead`'s own doc comment already (incorrectly) claimed
     it did. Both fixes reconfirmed rigorous the same way as everything
     else this session: temporarily reintroducing each bug made its
     test fail with the exact expected symptom, before being reverted —
     the `ReactorPump` bug specifically got its own direct regression
     test (two real UDP datagrams to the same registered fd, not
     routed through HTTP at all) in addition to the one that found it.
* **A 40-agent adversarial multi-angle review of the Reactor/ReactorPump/
  tcpSetNonBlocking/getAsync code, and four more real bugs it found and
  fixed** — after two turns of primitives each individually "proven" by
  a real test still turned up two real bugs the moment they were
  combined into `getAsync`, this session ran an actual multi-agent
  review workflow (four independent reviewers, each given a different
  lens — thread-safety, memory lifecycle, non-blocking syscall
  plumbing, reactor semantics — then every finding adversarially
  verified by three independent skeptics before being trusted) over the
  same code, rather than assuming two bugs found was two bugs total.
  It converged on the same handful of root causes from multiple angles
  and found genuinely more, all fixed and reconfirmed the same rigorous
  way as everything else in this README — reverting each fix and
  watching its test fail before restoring it:
  1. **A real TOCTOU race in `ReactorPump.registerRead`**: it called
     `platform.reactorAdd` (arming a fd in the live epoll set) BEFORE
     taking its own lock and inserting the bookkeeping row — a window
     where `pumpLoop` could wake for an already-readable fd (real,
     common: a socket with data already buffered right after connect),
     find no bookkeeping row yet, and — believing that a genuine "not
     registered" case — deregister the fd and silently drop the event.
     The caller's own registration would land moments later believing
     the fd was watched, with no future event for it ever arriving
     again — a `getAsync` `Future` could hang forever with no error.
     Fixed by holding the lock across BOTH `reactorAdd` and the
     bookkeeping insert, and across `pumpLoop`'s own capture-and-post,
     so the two sides can never observe an inconsistent state.
  2. **The same fix closed a second, related race**: `unregisterRead`
     could return believing it had cancelled a callback that `pumpLoop`
     had, in fact, already captured and was about to post — a caller
     freeing `ctx` on that false-positive "cancelled" signal would free
     memory a still-pending post was about to run against.
     `unregisterRead` now returns `bool` (true only for a genuine,
     guaranteed-before-it-could-fire cancellation) instead of `void`,
     so a caller can tell the two outcomes apart instead of guessing.
  3. **`registerRead` had no rollback on its own OOM**: if the
     allocator-fallible bookkeeping insert failed after `reactorAdd`
     had already succeeded, the fd stayed armed in the live reactor
     forever with no bookkeeping row to ever deregister it — fixed by
     rolling the `reactorAdd` back on that failure.
  4. **`tcpSend` silently discarded how many bytes it had already sent**
     on a real partial-write-then-`WouldBlock`: an earlier version
     mapped that straight to a bare `error.WouldBlock`, and a caller
     following the documented retry pattern would resend the FULL
     buffer again, duplicating already-sent bytes and corrupting the
     stream. `tcpSend` now returns the real byte count actually
     written (which can be less than the input, with no error at all)
     instead of an opaque `WouldBlock` — the same partial-write contract
     a raw POSIX `write()` already has; the one existing caller
     (`zmp.http`'s blocking request send) now asserts the full count
     was sent, since a still-blocking connection can never return less.
  Two more real gaps were confirmed but deliberately not code-fixed,
  disclosed instead — a genuinely large, separate redesign, not a
  same-pass patch: `EINTR` handling (fixed — `tcpSend`/`tcpRecv`/
  `reactorWait` now retry transparently on a signal interrupting the
  syscall, the same way `sleepMs`/`randomBytes` already did, instead of
  surfacing a spurious hard failure) and a zero-length `reactorWait`
  call now returning a clean `0` instead of hitting a real `EINVAL`
  from `epoll_wait(maxevents=0)` (also fixed — both small, mechanical,
  low-risk).
* **`ReactorPump.registerRead` gained an optional `on_cancel` callback,
  closing the second of the two gaps above** — `deinit` used to just
  drop any still-pending registration, leaking its `ctx` and (for
  `zmp_std.http.getAsync` specifically) hanging the caller's `Future`
  forever with no result. `registerRead` now takes a fourth,
  optional `on_cancel` parameter; `deinit` calls it (with the
  registration's `ctx`, never its real `callback`) for every row still
  outstanding when it runs. `getAsync` wires this up to the exact same
  `finish()` every other exit path already routes through, just with a
  new `AsyncError.Cancelled` instead of a real result. Proven two ways,
  both new tests: `runtime/reactor_pump.zig`'s own test registers a real,
  never-readable UDP socket and asserts `on_cancel` (not the real
  callback) fires on `deinit`; `zmp_std/http/http.zig`'s test drives a
  real `getAsync` request against a server that accepts and then goes
  silent, tears the pump down mid-request, and asserts the `Future`
  resolves with `error.Cancelled` rather than hanging. A caller passing
  `null` still gets the old silent-drop behavior for that one
  registration — this is opt-in, not a new obligation on every existing
  `registerRead` call.
  (The other gap named here at the time — the teardown/re-registration
  race — is now closed too; see the close-protocol bullet below.)
* **`getAsync` is now fully non-blocking across all three phases —
  connect, send, and read — closing the "deliberately half-async" scope
  line its own doc comment used to carry.** The pieces, each real and
  individually tested:
  1. **`zmp.platform.tcpConnectNonBlocking` + `tcpConnectCheck`** — the
     standard POSIX non-blocking-connect dance, in both the raw-syscall
     (Linux/Android) and libc (Apple/`other`) backends: `O_NONBLOCK` set
     *before* `connect`, `EINPROGRESS` treated as "pending, not failed,"
     then — once the socket reports WRITABLE — a `getsockopt(SO_ERROR)`
     read for the kernel's actual verdict. The second half matters
     because of the classic non-blocking-connect bug: a REFUSED
     connection also reports writable, so writability alone only ever
     proves the connect *finished*, never that it *succeeded*. Two
     platform tests: the full dance against a real listener (including a
     real byte through the accepted socket afterward), and a
     connection to a port nothing listens on asserting `tcpConnectCheck`
     reports a real `ConnectFailed` on a socket epoll just called
     "ready" — rigor-checked by temporarily skipping the `SO_ERROR` read
     and watching exactly that test fail. Honest
     `NotImplementedOnThisPlatform` stubs on Windows/wasm, enforced
     as part of the platform contract's comptime check.
  2. **`ReactorPump.registerWrite`** — the WRITABLE-readiness
     counterpart to `registerRead` (same one-shot contract, same
     `on_cancel`-on-teardown guarantee, same whole-body-under-the-lock
     atomicity), both now thin wrappers over one shared
     `registerInterest`.
  3. **`getAsync` rewired as a three-phase callback pipeline**: initiate
     the connect (never parking a thread in `connect(2)`), register for
     WRITABLE → `onConnectReady` checks `SO_ERROR` and starts sending →
     the send resumes from `tcpSend`'s real partial-write count across
     as many WRITABLE rounds as it takes → once fully drained, register
     for READABLE and the existing response path takes over. A
     connect-refused request now resolves the caller's `Future` with a
     real `ConnectFailed` *through the pipeline* (new test) instead of
     failing synchronously inside `getAsync`. Tested/untested boundary
     stated in the doc comment: the send-resume branch can't be forced
     by a test (a GET request always fits a fresh socket's send buffer,
     and the socket is created inside `getAsync`, so nothing can shrink
     `SO_SNDBUF` first) — the partial-count primitive it's built on is
     directly tested at the platform layer; the wiring follows that
     proven pattern but hasn't itself been driven through a real
     partial send.
  Fixing the teardown test for the new shape also surfaced — and
  documented, in `ReactorPump.deinit`'s doc comment — a precise
  boundary of `on_cancel`'s coverage: a callback `pumpLoop` has already
  captured and POSTED to the `EventLoop` but which hasn't run yet has
  left the pump's bookkeeping, so `deinit` can't see it to cancel it.
  Found for real: an early version of the cancellation test slept
  without driving `loop.run()` and hung a server thread forever on a
  request whose send callback never got to execute. (Both this
  orphaned-post case and the wider quiescing race are addressed by the
  close protocol in the next bullet.)
* **`ReactorPump` now has a real close protocol, closing the last
  disclosed teardown race** — the one `deinit`'s doc comment used to
  state plainly as unfixed: a callback re-registering (exactly what
  `getAsync`'s re-arm does) concurrently with `deinit`'s
  `entries.deinit()`/`reactorClose()` was a genuine
  use-after-free/closed-fd hazard. The protocol, in execution order:
  (1) `stop()` joins the pump thread; (2) under the pump mutex, set a
  `closed` flag, move the pending map out, and — with the lock released,
  since cancel handlers are arbitrary caller code and the mutex is a
  non-reentrant spinlock — fire the `on_cancel`s; (3) only then
  `reactorClose`. Every registration checks `closed` under the same
  mutex first and fails with a new, named `error.PumpClosed` instead of
  touching the torn-down map or the closed reactor fd. The
  orphaned-post case composes with this cleanly: a callback already
  queued on the `EventLoop` at `deinit` time runs whenever the caller
  drains the loop, its re-registration gets `PumpClosed`, and its own
  error path (`getAsync`'s `finish`) resolves the `Future` and frees
  everything — the exact scenario that once hung a server thread
  forever now ends in a real, named error. Two new tests: a direct
  register-after-`deinit` → `PumpClosed` check, and a full recreation of
  the orphaned-post hang (getAsync fired, readiness captured and
  posted, loop never driven, `deinit`, then drain) asserting the
  `Future` resolves with `PumpClosed` and the testing allocator's leak
  detection confirming nothing leaks. Rigor-checked by removing the
  `closed` guard: both tests failed with exactly
  `expected error.PumpClosed, found error.RegisterFailed` — the lucky
  EBADF-from-a-closed-epoll-fd path that would otherwise mask the real
  put-into-a-torn-down-map UB hazard. What genuinely remains the
  caller's (documented) responsibility: the `ReactorPump` struct's own
  memory must outlive any callback that might still call into it — the
  protocol serializes access, it cannot resurrect a freed struct.
* **`zmp bench` (`tools/bench/main.zig`, `zig build bench`, `just
  bench`) — Phase 6's "measured, not projected," started for real** — a
  ReleaseFast benchmark harness (deliberately NOT gated in CI: a number
  that fails on a slow machine is noise, not protection; regressions
  are caught by comparing runs) covering the five paths every ZMP app
  actually sits on. Real numbers from this sandbox (x86_64-linux,
  ReleaseFast — indicative, not portable):
  `HandleTable.get` (the per-C-ABI-call handle resolve) ~0.8ns/op;
  `create`+`release` through the free-list steady state ~10ns/op;
  `lock`+mutate+`unlock` with 8 real threads contending on ONE handle
  ~320ns/op (~3.1M ops/s — the spin-lock's no-futex-wait cost under
  contention, exactly the gap `Slot.mutex`'s doc comment discloses,
  now visible as a number); `EventLoop` post+drain in batches of 100
  ~45ns/op; a full `http.get` round trip over real loopback TCP
  ~38µs/op (~26k req/s); a full `http.getAsync` round trip through the
  real epoll `ReactorPump` pipeline ~33µs/op (~31k req/s) — the async
  pipeline's bookkeeping costs less than a blocking connect per
  request even sequentially. Two real bugs found by running it, both
  the harness's own: LLVM fully hoisted the first `get` loop (a
  loop-invariant handle made `get` provably pure → an absurd
  0.2ns/op; fixed by cycling 16 live handles and feeding every
  resolved pointer to `doNotOptimizeAway` inside the loop), and the
  benchmark servers' shutdown path hung the whole process in
  `Thread.join` — closing a listening fd does NOT wake a thread
  already blocked in `accept(2)` on Linux; fixed by waking the
  acceptor with one throwaway connection before joining, documented in
  the code where it bit. The self-checks that keep the numbers honest:
  the contended-lock bench verifies the final counter (a benchmark of
  a broken lock measures garbage), and the EventLoop bench verifies no
  task was dropped.
* **`examples/ledger/core/conformance.c`** — a real C program, compiled
  by `zig cc` and linked against the native static library, that runs
  the exact same operation sequence as `generated.test.mjs` (construct,
  add a person, add an expense, query a balance, hit the unknown-person
  error, settle, settle again and get `AlreadySettled`, release and
  confirm the handle is dead) through the actual `zmp_abi.h` C ABI —
  the concrete test of §1's "one binary semantics everywhere" claim,
  and the first test of any kind to call `lib.zig`'s exported C
  functions natively at all (`zig build test` exercises `ledger.zig`'s
  domain logic directly; the wasm harness exercises the C ABI, but only
  on wasm). It uses the real callback-based `zmp_ledger_settle` and
  `zmp_ledger_set_listener` — genuine C function pointers, no bridge
  needed on a native target; the wasm binding now drives the same two
  exports through the trampoline bridge. Writing it immediately found a real, standing bug:
  `zmp_abi.h` declared `zmp_sync_event` as an actual C `union`, but the
  Zig implementation (`wire.ZmpSyncEvent`) had always been the flat,
  every-field-present struct described in its own comment — the header
  was simply never updated to match. The same pass also found three
  functions (`zmp_run_event_loop`, `zmp_alloc`, `zmp_free`) that existed
  in `lib.zig` but were never declared in the header at all, and one
  (`zmp_receipt_free`) declared but never implemented. All four are
  fixed now. Run it: `./tools/zmp conformance` (also part of
  `./tools/zmp test`).
* **`zmp init <name> <dir>`** — scaffolds a genuinely standalone ZMP
  project: `tools/init/scaffold.sh` copies a small "Counter" starter
  domain (`tools/init/template/`, deliberately smaller than the ledger
  example — a plain record-free object with one error case, so there's
  the least possible amount to read before replacing it) alongside a
  vendored copy of the *current* `runtime/`, `zmp-std/`, and
  `tools/genabi/main.zig`, plus a standalone `build.zig`. The result has
  no dependency on this repo at all — verified by actually running it:
  scaffold a project into `/tmp`, `cd` there, and `zig build test`
  passes (80/80), `zig build` produces a native static library, and
  `zig build bindings` correctly reflects the *second, independent*
  `api.zig` into a real manifest — the concrete proof that genabi and
  the runtime generalize beyond the one example this README otherwise
  only ever shows. The Counter domain now demonstrates real `zmp-std`
  usage, not just the runtime's object model: `saveTo`/`loadInto` persist
  the counter's value through `zmp_std.store.Store` — the same key-value
  settings store §6 describes — a real file round-trip, proven at every
  level this session's other features are: `counter.zig`'s own tests
  save from one `Counter` and load into a *separate* one (proving actual
  file persistence, not one surviving in-memory value), and a C-ABI-level
  check calls the real exported `zmp_counter_save_to`/`zmp_counter_load_into`
  against a compiled `libcounter_core.a` and confirms the value survives
  the round trip through the real C ABI, not just Zig-internally. The
  allocator both methods take is a plain parameter, never hardcoded —
  genabi already excludes `std.mem.Allocator` from the generated
  manifest (confirmed: `saveTo`/`loadInto` show up with the right name
  and no stray parameter), so a generated binding never sees it. Both
  scaffold modes (default vendoring and `--dep`, below) pick this feature
  up identically — same test count, same `abi_hash` for the same
  `api.zig`, confirmed by running the round-trip in both. Re-running
  this round-trip after every zmp-std change
  this session caught a real bug: the template's `build.zig` created and
  imported a `zmp_std` module but never wired its own tests into the
  `test` step, so a scaffolded project silently ran zero of zmp-std's
  tests despite vendoring and depending on all its modules — fixed by
  adding an `addTest` over `zmp_std` alongside the counter/runtime ones,
  confirmed by the scaffolded test count actually rising to include
  zmp-std's suite.
* **`zmp init <name> <dir> --dep` — Phase 2's first real step: a project
  can depend on ZMP by version instead of owning a frozen copy.** The
  ZMP repo root now has a real `build.zig.zon` (`.name = .zmp`, a real
  semver, the fingerprint `zig build` itself computed and required),
  and its own `build.zig` publishes `zmp`/`zmp_std` via `b.addModule`
  (not the `b.createModule` every *other* internal use in this same
  file uses — the difference is exactly what makes a module visible to
  a consumer's `b.dependency("zmp", ...).module(...)` at all). Verified
  the mechanism directly before building anything else on top of it: a
  standalone throwaway project with its own `build.zig.zon` `path`
  dependency on this checkout, calling a real `zmp.HandleTable` round
  trip and a real `zmp_std.crypto.sha256` — both worked against the
  actual dependency graph, not a mock of one. `zmp init --dep` then
  scaffolds the same "Counter" domain the default mode does, but with a
  `build.zig`/`build.zig.zon` overlay (`tools/init/template-dep-overlay/`)
  using `b.dependency("zmp", ...)` in place of `vendor/` — including
  `zmp_abi_hash()`, reached via `zmp_dep.path("tools/genabi/abihash.zig")`
  into the dependency's own tree, and genabi itself the same way.
  Verified the same way as the vendored mode: scaffold, `zig build test`
  passes (80/80, the identical count vendor mode gets, since it's the
  same Counter domain), `zig build bindings` produces the exact same
  `abi_hash` vendor mode's scaffold does for the same `api.zig`. Getting
  the scaffolding script right took two real, caught-by-actually-running-it
  bugs: the project name was substituted into `build.zig.zon`'s
  `.name = .X` (a Zig enum literal, so a hyphenated name like
  `counter-test` produced invalid syntax) by the *same* generic
  `{{PROJECT_NAME}}` substitution pass every other template file uses,
  before a dedicated, identifier-sanitized substitution for that one
  field ran — reordered so the sanitized value lands first; and the
  auto-detected fingerprint replacement silently no-opped as a
  consequence of that first bug (the build failed on the invalid enum
  literal before ever reaching the fingerprint check), only visibly
  fixed once both were. A real, stated limitation, not hidden: the
  `.path` dependency is relative to wherever `zmp init --dep` was run
  from, computed once at scaffold time — moving either project breaks
  it, same as any local Zig `path` dependency, until a real
  versioned/URL release exists (still roadmap — see below).
* **`VERSIONING.md`** — a real semver compatibility contract, written
  now, before this dependency mode has any outside consumers to burn
  with an unannounced break: what a patch/minor/major bump of
  `build.zig.zon`'s `.version` is and isn't allowed to change across the
  three things actually versioned together (the runtime/zmp-std API,
  the manifest schema version, and the `zmp_abi_hash()` contract). Its
  strictest rule — `zmp_abi_hash()`'s own semantics never changing
  silently for an unchanged `api.zig` — is written the way it is
  *because* that exact thing happened once already, internally, while
  building the feature (see `abihash.zig`'s own doc comment for the full
  account of catching and fixing it before anything shipped); the
  contract exists so the same class of change gets a version bump and a
  changelog line once there's something downstream of it to break.
* **`zmp package web`** — assembles a real, installable npm package for
  the ledger web binding, and *proves* it installs and works rather than
  just asserting it: it runs `npm pack` to produce a real tarball,
  `npm install`s that tarball into a disposable scratch project (no
  reference back to this repo's source tree), and imports from the
  installed copy to exercise the same construct/add-person/add-expense/
  balance/settle sequence the other tests use. Assembling the package
  surfaced a real constraint: shipping the raw generated `.ts` as `main`
  fails immediately on install with
  `ERR_UNSUPPORTED_NODE_MODULES_TYPE_STRIPPING` — Node's built-in type
  stripping explicitly refuses to run on files under `node_modules`,
  unlike a project's own local source. The fix uses Node's own public
  `node:module` `stripTypeScriptTypes()` API to strip the `.ts` to plain
  `.js` at pack time (no external `tsc`) for `main`, shipping the
  original `.ts` alongside for `types` and for bundler/source consumers.
  `zmp package ios`/`android` now assemble a real XCFramework and AAR
  too — structurally verified (plist parsed and cross-checked against
  disk, ELF/Mach-O machine + `zmp_ledger_*` symbol tables asserted),
  with the honest degradation stated by each script: Xcode and Gradle,
  the consumers, don't exist here, so the install-and-RUN half of this
  doctrine stops at the web package.
* **ABI versioning: `zmp.abi.json`'s `abi_hash` + the real
  `zmp_abi_hash()` export** — closes a real gap the manifest never
  guarded against: nothing stopped `api.zig` from changing without
  anyone regenerating bindings, silently leaving a binding trusting
  stale field offsets against a rebuilt library. `tools/genabi/abihash.zig`
  computes a structural fingerprint of the API surface entirely at
  comptime (no allocator — the same function is called both by genabi,
  a host tool, when it writes the manifest's `abi_hash` field, and by
  the compiled library itself via a real exported `zmp_abi_hash()`), so
  a generated binding can compare its own baked-in hash against the
  actual library's at load time and fail loudly on a mismatch instead of
  reading a wrong offset three calls later. Getting there took three
  real, sequentially-discovered bugs — each one found only by building
  the *actual* library, calling the *actual* export, and comparing
  against an actual fresh manifest, not by trusting unit tests in
  isolation (documented in full in `abihash.zig`'s own doc comment):
  (1) an early version hashed only each declaration's own `@typeName`
  without recursing into it — since every top-level declaration on an
  API module *is* a type, this was blind to almost every real change;
  (2) fixed that, then found genabi's computed hash and the library's
  still didn't match for an *unmodified* `api.zig` — traced to
  `SyncEvent`'s inline anonymous struct payload, whose `@typeName`
  turned out to embed a compiler-internal disambiguating counter that
  differs across two separately-compiled binaries (confirmed directly
  with a standalone two-module probe outside this codebase); (3) fixed
  *that* by never hashing `@typeName` on composite types at all, only
  walking structure — which then hung outright on the real `api.zig` the
  moment pointer/optional child-type recursion was added (needed so
  `[]const Person`-style list parameters weren't invisible to the hash):
  `Ledger.settle`'s own `self: *Self` parameter sent the walk back into
  the very object it was already expanding, and a first fix (a growing
  "currently visiting" list threaded through every call) traded that bug
  for a *second* hang, since Zig monomorphizes a comptime function per
  distinct parameter *value*, not just per shape — a minimal two-method
  repro (`init` alone: fast; `deinit` alone: fast; both together: hangs)
  isolated it to the growing-slice parameter itself. Fixed for good by
  tracking only the single innermost enclosing object type, not an
  accumulating list, bounding the parameter's distinct values to the
  number of real object types in the domain instead of the number of
  paths through it. Reconfirmed against the real library the same way
  every time: `zmp bindings`'s `abi_hash` and the compiled library's
  `zmp_abi_hash()` agree for a clean `api.zig`, and a rigor check —
  adding a method to the real `Ledger`, rebuilding only the library
  without regenerating bindings, and calling the real export — confirmed
  the hash actually changes. Wired into `zmp init`'s scaffold too, not
  just this repo's own example.
* **`zmp ci`** — the entire manual verification sweep this session has
  run by hand after every change, as one command: `test`, `matrix`,
  `bindings --check`, `web-test`, all four wasm host-import probes,
  `gen all` plus the generated-TypeScript-binding test, `package web`,
  and a full `init` round-trip (scaffold → build → test, cleaned up
  after itself) — in that order, failing fast at the first red step so
  CI reports exactly which real capability broke. Verified both ways:
  a clean run passes end to end, and a deliberately introduced manifest
  drift (an unregenerated field added to `Money`) makes it stop
  immediately at `bindings --check` with a real nonzero exit code and
  the actual diff, rather than a silent pass or a vague failure further
  downstream.

## What's illustrative (generated or hand-written, not built/tested in this sandbox)

* **`examples/ledger/platforms/ios/Sources/Ledger/Generated/`** and
  **`.../android/.../Generated/`** — real output of `tools/gen-swift`
  and `tools/gen-kotlin`, mechanically derived from the manifest (record
  structs/data classes, exhaustive error enums/sealed classes, the
  object's method surface with correct list/array types and the real
  callback event type). Held to a deliberately lower bar than `gen-ts`:
  method *bodies* that need marshaling are `fatalError`/`TODO`-stubbed
  with a pointer to the hand-authored file's working implementation of
  the same call, rather than guessed at and left silently wrong the way
  gen-ts's first draft briefly was. Completing the marshaling bodies for
  real is Phase 2+ scope. Note that there *is* now a Swift compiler in
  play for the **hand-written** binding (`./tools/zmp swift-test`, which
  found seven real bugs in it) — so the gap here is genuinely the
  generator's stubbed bodies, not a missing toolchain. Kotlin/JNI still
  has neither. `Generated/` is also `exclude:`d from the Swift package:
  it redefines every type the hand-written binding defines, so compiling
  both together fails on duplicate definitions.
* **`examples/ledger/platforms/android/.../Ledger.kt` + `ledger_jni.c`** —
  the hand-written files gen-kotlin is matched against; what a completed
  generator needs to reproduce mechanically. Updated to match the
  corrected pointer-passing ABI, but never compiled: there's no Android
  SDK/NDK here. (The *core* it binds against does cross-compile for
  Android — see `zig build matrix`; it's the Kotlin/JNI shell that can't
  be exercised.) Its Swift counterpart used to sit in this bullet and has
  moved to "What's real" above, since `zmp swift-test` now compiles and
  runs it.
* **`examples/ledger/platforms/ios/Sample/App/{LedgerApp,ContentView,LedgerViewModel}.swift`**
  — the SwiftUI sample app: the same five panes as the GTK4 desktop shell
  (people, add-expense form, balances, settle, activity log), including
  the deferred-refresh pattern that keeps the sync-event listener from
  re-entering the handle under its own lock. `import SwiftUI` needs the
  Apple SDK, so unlike the binding underneath it this is never compiled —
  `zig build swift-sample` does run `swiftc -parse` over it, which catches
  syntax rot and proves nothing else (no type checking, no SDK). Also
  illustrative for the same reason: `Package.swift`'s
  `LedgerCore.xcframework` `binaryTarget` (nothing here produces an
  XCFramework — `xcodebuild` is a Mac step) and running on a device or
  simulator. `examples/ledger/platforms/ios/README.md` says exactly which
  is which.
* **`examples/ledger/platforms/web/src/ledger.ts`** (the original,
  hand-written file, distinct from `src/generated/ledger.generated.ts`)
  — kept as a second illustrative reference; its marshaling internals
  are `declare`d rather than implemented, since `run.mjs` and the
  generated binding's own test already implement and *run* the same
  logic concretely.

## What's still roadmap (not attempted here)

* ~~Finishing `tools/gen-swift`/`gen-kotlin`'s method bodies~~ — done,
  and both generated bindings are now EXECUTED against the real native
  core: Swift via `zig build swift-generated-test` (the same assertion
  sequence the hand-written binding passes), Kotlin via
  `zig build kotlin-generated-test` — gen-kotlin now also emits its own
  JNI glue (`LedgerJni.generated.c`, a primitives-only surface that
  never constructs a JVM object in C), which plus a PIC core becomes a
  real host `.so` that a desktop JVM runs the generated binding against
  (kotlinc-guarded; hosted CI installs one). What the hand-written
  `ledger_jni.c` only sketched (4 of its 7 functions elided), the
  generated glue does in full. Parameter names are now real:
  genabi source-scans the api module (`@embedFile`d beside the
  `target_api` import; a scanner miss falls back to the historical
  `arg{d}`, so generation can never break) and the manifest carries
  `paid_by`/`split_among`, which the generators turn into
  `addExpense(paidBy:amount:splitAmong:)` in Swift and real names in
  Kotlin/TS. The remaining gap to replacing the hand-written surfaces
  is ergonomics the manifest can't express (`settledAt: Date`,
  `balance(of:)` label rewording), not names.
* ~~Real platform builds~~ — all three artifact shapes are now
  assembled for real: the npm package (installed + RUN), the AAR and
  the XCFramework (structurally + symbol-verified; consuming them needs
  Gradle/Xcode — see the next struck bullet for the split).
* ~~The wasm function-pointer-table bridge~~ — done, and it deleted the
  three workaround exports (`settle_sync`, `enable_event_queue`,
  `drain_event`) whose own docs demanded removal: the module exports its
  trampolines' table indices and JS supplies two host imports (see the
  bullet above and zmp_abi.h's wasm-only section). This is also the
  prerequisite the Phase-2/3 async event loop needed — completion no
  longer has to be assumed synchronous for the web binding to work.
* ~~`zmp package ios`/`android`~~ — done as far as a Linux host
  honestly can: `zmp package android` builds a shared C-ABI core per
  ABI (pure-Zig dynamic, no NDK needed) and zips a real AAR (manifest,
  kotlinc-guarded classes.jar of the generated binding, the
  NDK-compilable JNI glue source shipped inside so the artifact is
  self-describing); `zmp package ios` assembles LedgerCore.xcframework
  (both slices, headers + modulemap, the exact binaryTarget
  Package.swift names). Residuals, stated by the scripts themselves:
  never consumed by Gradle or Xcode, never run on a device; the glue
  .so needs an NDK compile consumer-side (bionic headers ship with the
  NDK, not zig).
* Windows's file I/O, logging, and raw sockets specifically (native,
  wasm-freestanding, and WASI all have real file-I/O backends now, and
  native has real sockets too — see above; Windows needs ntdll's
  object-attributes dance for files and Winsock's `WSAStartup` lifecycle
  for sockets, both unverifiable without a way to run a compiled Windows
  binary here).
* `zmp.http`'s remaining gaps (DNS resolution is done now — see above):
  TLS/HTTPS (needs a real certificate-validating stack this codebase
  doesn't link anywhere yet), CNAME-chasing / AAAA / `/etc/resolv.conf`-
  reading in the DNS resolver (a caller passes an explicit resolver
  address and gets the first `A` record only, by design — see above),
  and a browser (`fetch`-shaped host import) / Windows (Winsock-backed)
  implementation of the underlying TCP/UDP primitives.
* `zmp.crypto`'s remaining platform-trust gap — an OS-backed
  keychain/keystore for *holding* a derived key at rest, and anything
  TLS-shaped (secure random generation and key derivation via
  HKDF/PBKDF2 are both done now — see above).
* ~~`zmp.db`~~ — real: embedded SQL over the vendored SQLite
  amalgamation (vendor/sqlite/, the repo's first external C source and
  zmp-std's first libc dependency — provenance, flags, and the
  caps.has_db↔attachSqlite pairing rule documented there and in
  build.zig). open/exec/prepared statements with bound params and typed
  int64/text columns, run-verified on linux against the real library
  (the first test literally checks sqlite3_libversion()); macos
  matrix-proven to build. Honest residuals: android/ios need the
  NDK/Apple-SDK libc headers zig doesn't bundle, windows can't be
  run-verified here, wasm has no VFS — all NotImplementedOnThisPlatform;
  blob/f64 columns and a typed row-mapper are stated v0 gaps.
* ~~A real kqueue backend for Apple~~ — done: `runtime/platform/
  shared.zig`'s `apple_kqueue` implements the same `Reactor` contract
  the Linux/Android epoll backend does, hand-declared against Darwin's
  plain `kqueue`/`kevent` (Zig's own C bindings expose only `kevent64`)
  — including the one real shape difference from epoll, that kqueue
  reports readable/writable as separate per-filter records even for the
  same fd, coalesced in `reactorWait` so callers see the same
  one-record-per-fd contract everywhere. Matrix-proven to cross-compile
  for every Apple target (macOS, iOS, iOS-sim) from this host, and — one
  step further than a bare compile — a throwaway program that actually
  CALLS every reactor function type-checks and emits real `_kqueue`/
  `_kevent` references. NOT run-verified: there is no Mac in this
  sandbox, the same honesty gap `zmp.db`'s android/ios split states for
  a different capability. `caps.has_reactor` is now `true` for Apple.
  A real (completion-based, not readiness-based) async backend for
  Windows via IOCP remains open. (`getAsync`'s former connect/send
  blocking gap is closed — see the fully-non-blocking bullet above.)
* `runtime/reactor_pump.zig`'s teardown gaps are all closed now (the
  `on_cancel` callback and the `closed`/`PumpClosed` protocol — see
  above); what remains there is a lifetime rule, not a race: the
  struct's own memory must outlive any callback that might still call
  into it, documented in `deinit`'s doc comment.
* The 1.0 stability commitment (per `VERSIONING.md`) — the other half
  of Phase 6; its benchmark half exists now (`zmp bench`, see above),
  the semver promise deliberately doesn't yet.
* A real versioned/URL package release for `zmp init --dep` to point at
  — today's `build.zig.zon` dependency is a `path` (see above), which
  works and is genuinely verified, but is inherently tied to where the
  ZMP checkout happens to sit on disk; a tagged release with a `url` +
  `hash` (what `zig fetch --save` expects) needs somewhere to actually
  publish one from, which this sandbox has no way to set up.

## Repo layout

The organizing rule: **platform-specific code lives in a directory named
for its platform, and nothing outside such a directory may switch on the
target.** Shared code is shared by construction, not by convention.

```
runtime/
  zmp.zig                root module: re-exports core/*, platform/, and reactor_pump.zig
  core/                  platform-INDEPENDENT: handle.zig, callback.zig,
                         future.zig, event_loop.zig, guard.zig (never import platform/*)
  reactor_pump.zig       bridges platform.Reactor into EventLoop (a real background thread
                         posting ready-fd callbacks) — lives here, not in core/ or platform/,
                         since it's cross-platform glue over both, not either one alone
  platform/              one file per platform family behind a comptime dispatcher:
    platform.zig         the dispatcher + the Capabilities contract ("expect"): clock,
                         shared-lib naming, readFileAlloc/writeFileAll/deleteFile, randomBytes,
                         tcpConnect/tcpSend/tcpRecv/tcpClose, tcpSetNonBlocking, and now reactorCreate/Add/Remove/Wait/Close
    apple.zig            macOS/iOS/tvOS/watchOS/visionOS: libSystem clock + file I/O + getentropy randomBytes + libc sockets, .dylib; kqueue reactor (matrix-proven cross-compile, not run-verified — no Mac in this sandbox)
    android.zig          bionic world: raw syscall clock + file I/O + getrandom randomBytes + raw syscall sockets + epoll reactor, JNI capability
    linux.zig            desktop/server posix baseline: raw syscall clock + file I/O + getrandom randomBytes + raw syscall sockets + epoll reactor
    windows.zig          ntdll clock; kernel32 Sleep; advapi32 RtlGenRandom randomBytes; file I/O + sockets + reactor honestly NotImplementedOnThisPlatform (unverifiable here; IOCP would need its own completion-based design anyway)
    wasm.zig             browser: Date.now / zmp_host_store_* / zmp_host_log / zmp_host_random_bytes HOST IMPORTS
                         (no filesystem at all on freestanding), blocking forbidden, no raw sockets or reactor either side; WASI:
                         real path_open/fd_read/fd_write file I/O (`wasi_fs`) + fd_write logging + random_get randomBytes
    other.zig            fallback for targets without a dedicated file yet
    shared.zig           posix file-I/O + logLine + sleepMs + randomBytes + tcpConnect/Send/Recv/Close + tcpSetNonBlocking + udpConnect/Send/Recv/Close + epoll-backed Reactor (Linux/Android only) helpers, shared across platform files
zmp-std/
  std.zig                module index
  time/time.zig          Instant/Duration; clock via zmp.platform (never switches on target itself)
  serde/json.zig         comptime-derived JSON, no annotations
  store/store.zig        key-value settings store, with real save/load persistence via zmp.platform
  store/wasm_store_probe.zig + test/*.mjs   proves the wasm host-import backend works end to end
  store/wasi_store_probe.zig + test/*.mjs   proves the WASI file-I/O backend works end to end
  log/log.zig            leveled/tagged/fmt-style logging via zmp.platform.logLine
  log/wasm_log_probe.zig + test/*.mjs       proves the wasm host-import backend works end to end
  task/task.zig          CancelToken + Scope: cooperative cancellation over EventLoop, platform-independent
  crypto/crypto.zig      SHA-256 + HMAC-SHA256 + HKDF-SHA256 + PBKDF2-HMAC-SHA256 via std.crypto (zero external linking) + randomBytes via zmp.platform, verified against real RFC/NIST test vectors
  crypto/wasm_random_probe.zig + test/*.mjs proves the wasm host-import backend works end to end
  http/http.zig          plain HTTP/1.1 GET (+ getByHostname, + async getAsync via zmp.ReactorPump) via zmp.platform.tcpConnect/Send/Recv (native only; real self-hosted-loopback + real-internet tests)
  http/dns.zig           hand-rolled stub DNS resolver (A records) via zmp.platform.udpConnect/Send/Recv; tested against a real public resolver
examples/ledger/
  core/                  the shared core: api.zig (IDL-as-Zig), ledger.zig (logic),
                         lib.zig (C ABI impl), wire.zig (C ABI wire types, genabi reflects
                         these for real byte layout), zmp_abi.h (C header),
                         module.modulemap (hand-written; makes `import LedgerCore`
                         resolve for Swift, here and in an XCFramework),
                         conformance.c (native C ABI conformance test)
  platforms/
    ios/                 REAL: the hand-written Swift binding (Sources/Ledger/{Ledger,Marshal,
                         Runtime}.swift) compiled with swiftc and run against the host static lib
                         (`zmp swift-test`) via Sample/Console/Verify.swift, the Swift counterpart
                         of conformance.c + Sample/App/ (illustrative SwiftUI, GTK-shell parity)
                         + Generated/ (gen-swift output, excluded from the build) — see its README
    android/              hand-written Ledger.kt/ledger_jni.c + Generated/ (gen-kotlin output)
    web/                 hand-written ledger.ts + src/generated/ (gen-ts output, REAL + tested) +
                         ledger_core.wasm + test/run.mjs (hand-written harness) +
                         test/generated.test.mjs (tests the GENERATED binding)
    linux-gtk/           REAL: a GTK4 desktop app (main.c) over the host static lib through
                         zmp_abi.h — the native function-pointer callback path from a real GUI
                         event loop (`zmp desktop`; needs libgtk-4-dev, see its README)
compoze/
  compoze.zig            the UI library's module root (b.addModule("compoze"); imports nothing)
  core/                  node model (10 kinds), pointer-free 32-byte op protocol, the differ,
                         MockTree (the independent test oracle), Runtime (frame engine)
  abi/                   compoze_abi.h (hand-written — genabi can't express a recursive tree)
                         + root.zig (the compoze_* exports; binds an app at compile time)
  adapters/gtk4/         the app-agnostic GTK4 adapter (C) — REAL, runs
  adapters/web/          the DOM adapter (dependency-free JS) + fake-DOM Node test — REAL, runs
  examples/counter/      the two-widget first-milestone demo, both hosts
  examples/ledger-ui/    the five-pane ledger screen as ONE view function, both hosts
  components/            the kit: 11 reusable components as pure functions over the
                         primitives (consistent across adapters by construction) + the
                         story catalog — see its README
  explorer/              the component explorer (Storybook-lite): nav, stacked stories,
                         a live actions log; itself a compoze app, REAL on both hosts
tools/
  genabi/main.zig        comptime-reflects an api + wire module into zmp.abi.json
  genabi/abihash.zig     comptime structural fingerprint shared by genabi (abi_hash) and lib.zig (zmp_abi_hash())
  genabi/run-wasm32.mjs  runs genabi-for-wasm32 under Node WASI for the wasm32-correct manifest
  zmp (CLI)              zmp ci runs the entire verification sweep above as one command, failing fast
  bench/main.zig         `zmp bench`: the ReleaseFast benchmark harness (HandleTable, EventLoop,
                         both http clients over real loopback) — measured numbers, never CI-gated
  gen-common/model.mjs   shared manifest-loading model every generator below uses
  gen-ts/generate.mjs    manifest -> real, tested TypeScript binding
  gen-swift/generate.mjs manifest -> Swift types + stubbed method bodies
  gen-kotlin/generate.mjs manifest -> Kotlin types + stubbed method bodies
  init/template/         the "Counter" starter domain `zmp init` scaffolds
  init/template-dep-overlay/  build.zig/build.zig.zon/README overlay for `zmp init --dep` (b.dependency, not vendor/)
  init/scaffold.sh       copies the template (+ vendors runtime/zmp-std/genabi, or applies the --dep overlay) into a new project
  package/web.sh         assembles, packs, installs, and verifies a real npm package
  zmp                    the CLI (a thin wrapper over `zig build` steps + the generators)
build.zig                wires it all: `test` (includes conformance) / `matrix` / `wasm` /
                         `bindings` / `bindings-wasm32` / `conformance` / `gtk` (+ `gtk-run`) /
                         `swift-sample` (+ `swift-test`) / `store-probe-wasm` /
                         `wasi-store-probe` / `log-probe-wasm`; also publishes the `zmp`/`zmp_std`
                         modules via b.addModule for `zmp init --dep` consumers
build.zig.zon            makes this repo a real, fetchable Zig package (name .zmp, a real semver,
                         a real fingerprint) — Phase 2's first step; see the `zmp init --dep` bullet
VERSIONING.md            the real semver compatibility contract for that version — see its own bullet
site/                    Astro presentation site, styled and worded after
                         kotlinlang.org/multiplatform (light theme, plain-language landing,
                         tabbed adoption/platform sections, honest FAQ) —
                         index/architecture/modules/roadmap/get-started, `just site-dev` /
                         `just site-build`; every concrete claim on it (test counts, module
                         status, platform matrix) is checked against this repo, not aspirational
                         (including the FAQ's own "Is it production-ready? Not yet.")
```

Adding a platform is mechanical: one new file in `runtime/platform/`
honoring the contract (the `comptime` block in `platform.zig` rejects
partial implementations), one row in `build.zig`'s `matrix_targets`, and —
when it has a host language — one directory under `examples/*/platforms/`.
