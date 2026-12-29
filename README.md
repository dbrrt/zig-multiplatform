<p align="center"><img src="docs/logo.png" alt="" width="160" height="160" /></p>

<h1 align="center">ZMP</h1>

<p align="center">
<b>One Zig core. Every platform.</b>
</p>

<p align="center">
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
  <a href="https://github.com/dbrrt/zig-multiplatform/actions/workflows/ci.yml"><img alt="tests" src="https://img.shields.io/github/actions/workflow/status/dbrrt/zig-multiplatform/ci.yml?branch=main&label=tests" /></a>
</p>

<p align="center">
<a href="https://dbrrt.github.io/zig-multiplatform/docs/">Documentation</a> ·
<a href="#install">Install</a> ·
<a href="#features">Features</a> ·
<a href="#quick-start">Quick start</a> ·
<a href="#usage">Usage</a> ·
<a href="#build-from-source">Build from source</a>
</p>

```zig
const zmp = @import("zmp");

pub const Counter = zmp.exported(struct {
    const Self = @This();
    value: i64 = 0,

    pub fn increment(self: *Self, by: i64) void {
        self.value += by;
    }
});
```

## Install

Zig 0.16.0.

```bash
zig fetch --save git+https://github.com/dbrrt/zig-multiplatform.git
```

```zig
const zmp_dep = b.dependency("zmp", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zmp", zmp_dep.module("zmp"));
```

A checkout can use `.zmp = .{ .path = "../zig-multiplatform" }` instead of a fetch.

## Features

- A struct with methods is an object. A struct with only fields is a record.
- The core is one static library per target. A handle is a `u64`.
- Swift, Kotlin, and TypeScript bindings are generated from that core.
- The library and the manifest carry the same API fingerprint, so a test can catch a stale binding.

## Quick start

From a checkout, scaffold a counter and run its tests.

Create

```bash
./tools/zmp init hello ./hello
```

Test

```bash
cd hello && zig build test
```

## Usage

Import `zmp_std` for time, log, store, crypto, http, and db.

Import `compoze` for a view function diffed onto native widgets.

`./tools/zmp init hello ./hello --dep` scaffolds a project that depends on this package.

`./tools/zmp gen ts` writes the TypeScript binding. `gen swift` and `gen kotlin` write the other two.

## Documentation

The documentation is in [`docs/`](docs) and is built with [OpenMint](https://github.com/dbrrt/openmint). Run `omint dev docs` to read it locally. The product page is in `site/`, built with Astro. Both are published together, with the docs at `/docs/`.

## Build from source

Clone the repo. Tasks use Zig 0.16.0.

| Task | Description |
| --- | --- |
| `zig build` | Build the host static library |
| `zig build test` | Run the unit tests |
| `zig build matrix` | Cross-compile the core for every platform |
| `./tools/zmp ci` | Run the full verification sweep |
| `zig build bench` | Measure handles, the event loop, and HTTP. ReleaseFast, Linux only |
