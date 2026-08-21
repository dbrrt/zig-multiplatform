# ZMP versioning contract

What changing `build.zig.zon`'s `.version` (currently `0.1.0`) is allowed
to mean, so a consumer depending on ZMP via `zmp init --dep` (or a
future `url`+`hash` release — see the README's roadmap) knows what a
version bump can and can't break, before that dependency mode has any
real users to burn.

This is a real policy, written down now precisely because there's
nothing forcing anyone to honor an unwritten one later — the point of
writing it before this project has outside consumers is that it can
still be revised freely; the point of writing it *at all* is that a
0.1.0 → 0.2.0 bump should mean something specific, not just "some things
changed."

## Where "the ZMP surface" actually lives

Three things are versioned together under one `.version`, but they
change for different reasons and a consumer cares about them
differently:

1. **The runtime/zmp-std API** — `runtime/zmp.zig` and `zmp-std/std.zig`'s
   public declarations: `Handle`, `HandleTable`, `Callback`, `Future`,
   `EventLoop`, `Guard`, `zmp.platform.*`, and every `zmp-std` module
   (`time`, `serde_json`, `store`, `log`, `task`, `crypto`, `http`).
   This is what a consumer's own Zig code calls directly.
2. **The manifest schema** — `zmp.abi.json`'s own shape (`version` field
   inside the manifest itself, currently `"1"` — a *separate* number
   from the package's own semver, tracking the JSON structure genabi
   emits, not the package release). This is what a language generator
   (`gen-ts`/`gen-swift`/`gen-kotlin`) depends on.
3. **The ABI-hash contract** — `zmp_abi_hash()`'s existence and
   semantics (a structural fingerprint of *a consuming project's own*
   `api.zig`, not of ZMP itself — see `tools/genabi/abihash.zig`). ZMP
   guarantees the function exists and that genabi computes the same
   value a compiled library reports; it does not, and cannot, promise
   anything about what a specific consumer's own hash value will be.

A version bump can move any of these independently in principle; this
document states what's allowed to move at each semver position.

## Patch releases (0.1.x)

Bug fixes and internal-only changes only. Concretely, allowed:

- Fixing a wrong result, a crash, a race, or a leak in existing behavior
  (this session's own history is full of these: the `HandleTable`/
  `EventLoop` locking fixes, the `abihash.zig` recursion/hang fixes).
- Adding a *new* test, probe, or verification step.
- Adding a *new*, additive capability that nothing existing depends on
  (a new `zmp-std` module, a new `zmp.platform` function) — additive
  because nothing breaks by its mere existence, the same reasoning a
  patch release gets to use it under.
- Documentation, comments, README changes.
- Editing `tools/init/template*`'s generated starter code, as long as
  the resulting scaffold still builds and its manifest's `abi_hash`
  contract still holds.

Never allowed in a patch: removing or renaming a public declaration,
changing a function's signature (parameter types, return type, error
set) in a way existing calling code wouldn't compile against unchanged,
or changing the manifest schema version.

## Minor releases (0.x.0)

Everything a patch allows, plus real additions that could require a
consumer to update calling code, but not delete it:

- Adding a new parameter with a default is not possible in Zig the way
  it is in some languages — so "adding a parameter" to an existing
  public function is treated as a minor-release-worthy break requiring
  a changelog entry, not a patch.
- Adding a new error case to an existing named error set (`zmp.platform.FileError`,
  `zmp.platform.TcpError`, etc.) — existing `catch` blocks that don't
  exhaustively switch on every case keep compiling; those that do
  (a `switch` over the error set with no `else`) will not, and that's
  a real, disclosed break a minor bump is allowed to make.
- Bumping the manifest schema version (`Manifest.version` in
  `tools/genabi/main.zig`) — a generator built against the old schema
  should fail clearly (an unrecognized field, a missing one) rather than
  silently misreading the new shape; "fails clearly" is the bar, not
  "never changes."
- Changing a platform capability from `false` to `true` (e.g., the day
  Windows file I/O stops being `NotImplementedOnThisPlatform` for real)
  — this can change what code compiles under `if (caps.has_x)` branches
  in ways a strict patch shouldn't.

## Major releases (x.0.0) — none yet; this project hasn't reached 1.0

Reserved for the changes a minor release explicitly can't make:

- Removing or renaming a public declaration outright.
- Changing an existing function's signature in a way that breaks
  currently-compiling calling code (not just adding a case to a
  `switch`, but changing a parameter's type, removing a parameter,
  changing a return type).
- Changing what `zmp_abi_hash()` is computed from in a way that changes
  its value for an *unchanged* `api.zig` — this is the one thing that
  would silently break every consumer's stale-binding detection at once
  if it moved without warning, so it gets the strictest bar of anything
  in this document. (This already happened once, internally, while
  building the feature — see `abihash.zig`'s own doc comment for the
  full account — which is exactly why this rule exists: that kind of
  change is allowed during active development *before* a version is
  actually shipped to a consumer, and not after.)
- Dropping the minimum supported Zig version stated in `build.zig.zon`.

Given this project is still pre-1.0, a major bump hasn't happened yet
and 0.x's own convention (any 0.x bump may in principle break anything)
formally still applies — the tiers above are this project's *chosen*,
stricter-than-required policy for what it actually intends to do at
each position, not a claim that strict semver's pre-1.0 escape hatch
doesn't exist.

## What this document does not promise

- **Nothing about generated bindings.** `tools/gen-swift`/`gen-kotlin`'s
  method bodies are still stubbed (see the README); this contract
  covers the manifest schema they'd consume, not their own
  completeness.
- **Nothing about platforms with no real backend.** A capability that's
  honestly `NotImplementedOnThisPlatform` today isn't "part of the
  contract" to keep unimplemented — it's an acknowledged gap, and
  filling it in is exactly the kind of change the minor-release rule
  above describes.
- **No timeline.** This document is about what a version number is
  *allowed* to mean, not a release schedule.

## Where this contract itself lives

This file is source, not generated — update it by hand alongside any
change that needs one of the tiers above, the same turn the change
lands, not as a follow-up. If a change doesn't obviously fit a tier,
that's worth a comment in the PR/commit explaining the call made, not a
reason to skip updating `.version`.
