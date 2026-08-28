// Home page content. Terse, declarative — Swiss copy: short noun-phrase
// headings, declarative sentences, no marketing prose.

export const coreSample = `// core/api.zig — this file is the interface.
pub const CounterError = error{
    WouldGoNegative,
    PersistFailed,
};

pub const Counter = zmp.exported(struct {
    pub fn increment(self: *Self, by: i64)
        CounterError!void
    {
        return self.inner.increment(by);
    }
    pub fn value(self: *Self) i64 {
        return self.inner.value();
    }
});`;

// One C snippet — identical on every native platform, which is the point.
// Names are from the scaffolded counter_abi.h verbatim.
export const cSample = `#include "counter_abi.h"

zmp_handle h;
zmp_counter_init(&h);
zmp_counter_increment(h, 1);
printf("%lld\\n", zmp_counter_value(h)); // 1
zmp_counter_release(h);`;

export const tsSample = `import { Counter } from "./generated/counter";

const counter = await Counter.create();
await counter.increment(1n);
console.log(await counter.value()); // 1n`;

export const swiftSample = `// Generated/Counter.generated.swift — types AND
// marshaling bodies generated; run against the real core in CI.
let counter = try Counter()
try counter.increment(1)
print(try counter.value()) // 1`;

export const kotlinSample = `// Generated/Counter.generated.kt — types, bodies, and the
// JNI glue all generated; run on a desktop JVM against the real core in CI.
val counter = Counter.create()
counter.increment(1)
println(counter.value()) // 1`;

export interface PlatformTab {
  id: string;
  label: string;
  icon: string; // inline SVG path data, 24x24 viewBox
  build: string;
  code: string;
  lang: string;
  status: string;
}

export const platformTabs: PlatformTab[] = [
  {
    id: 'android',
    label: 'Android',
    icon: 'M7 9h10v8a2 2 0 0 1-2 2h-1v3h-2v-3h-2v3H8v-3H7a2 2 0 0 1-2-2V9h2zm-3 0a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2M8 4l-1.2-2m9.2 2 1.2-2M9.5 6.2h.01M14.5 6.2h.01',
    build: 'zig build matrix   # → zig-out/targets/android-aarch64/',
    code: kotlinSample,
    lang: 'Kotlin',
    status: 'Core cross-compiles. Kotlin types, bodies, and JNI glue all generated — the binding is executed on a desktop JVM against the real core in CI. AAR packaging remains open.',
  },
  {
    id: 'ios',
    label: 'iOS',
    icon: 'M13 7c.1-1.8 1.5-3.3 3.1-3.5.1 1.8-1.4 3.4-3.1 3.5zm2.4 1.5c-1.6-.1-2.4 1-3.4 1s-2-1-3.4-1C6.4 8.5 4.5 10.3 4.5 13.4c0 3.2 2.3 7.1 4.1 7.1.9 0 1.5-.6 2.9-.6s2 .6 2.9.6c1.8 0 4-3.6 4.1-5.4-1.9-.7-2.7-2.3-2.7-3.8 0-1.7 1.1-2.7 1.5-3-.7-1-1.9-1.7-2.9-1.8z',
    build: 'zig build matrix   # → zig-out/targets/ios-aarch64/',
    code: swiftSample,
    lang: 'Swift',
    status: 'Core cross-compiles. Swift types and bodies both generated — the generated binding is compiled and RUN against the native core in CI.',
  },
  {
    id: 'windows',
    label: 'Windows',
    icon: 'M4 5.5 11 4.5v7H4v-6zm0 13 7 1v-7H4v6zm8-14.2L20 3v8.5h-8V4.3zm0 15.4 8 1.3V12.5h-8v7.2z',
    build: 'zig build matrix   # → zig-out/targets/windows-x86_64/',
    code: cSample,
    lang: 'C',
    status: 'Core cross-compiles. Runtime clock, logging, CSPRNG. File I/O and sockets return NotImplementedOnThisPlatform — stated in code.',
  },
  {
    id: 'linux',
    label: 'Linux',
    icon: 'M12 2.5c-2.6 0-4.2 2-4.2 4.8 0 1.5-.6 2.6-1.4 3.9-.9 1.4-1.9 2.9-1.9 5 0 3 2.2 5.3 4.5 5.3h6c2.3 0 4.5-2.3 4.5-5.3 0-2.1-1-3.6-1.9-5-.8-1.3-1.4-2.4-1.4-3.9 0-2.8-1.6-4.8-4.2-4.8zM10.2 7h.01M13.8 7h.01M10.8 9.2h2.4L12 10.8z',
    build: 'zig build test     # native — the fully-tested row',
    code: cSample,
    lang: 'C',
    status: 'Everything tested in this repo runs here: raw syscalls (no libc), epoll reactor, async HTTP, the full 109-test suite.',
  },
  {
    id: 'macos',
    label: 'macOS',
    icon: 'M4 5a1.5 1.5 0 0 1 1.5-1.5h13A1.5 1.5 0 0 1 20 5v10a1.5 1.5 0 0 1-1.5 1.5h-13A1.5 1.5 0 0 1 4 15V5zm-1.5 13h19a2.5 2.5 0 0 1-2.5 2.5H5A2.5 2.5 0 0 1 2.5 18z',
    build: 'zig build matrix   # → zig-out/targets/macos-aarch64/',
    code: cSample,
    lang: 'C',
    status: 'Core cross-compiles (Intel + Apple Silicon). Runtime uses libc here. Not exercised on real hardware in this repo.',
  },
  {
    id: 'web',
    label: 'Web',
    icon: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zm0 0c-2.5 2.4-3.8 5.6-3.8 9s1.3 6.6 3.8 9m0-18c2.5 2.4 3.8 5.6 3.8 9s-1.3 6.6-3.8 9M3.5 9h17M3.5 15h17',
    build: 'zmp wasm && zmp gen ts   # compile + generate the binding',
    code: tsSample,
    lang: 'TypeScript',
    status: 'The most complete target. Generated TS binding tested end-to-end against the compiled wasm, shipped as a real npm package.',
  },
];

export const howItWorks = [
  { n: '01', text: 'Write ordinary Zig. A pub struct with methods is an object; a pub struct with only fields is a record. No annotations, no schema file.' },
  { n: '02', text: 'genabi reflects api.zig at compile time via @typeInfo into one wire manifest — run twice, natively and under wasm, because pointer sizes differ and the manifest must tell the truth for each.' },
  { n: '03', text: 'The same core compiles to a static library for every target: 10 platform/arch rows in one build matrix, from one machine, no per-platform SDKs for the core itself.' },
  { n: '04', text: 'Generators turn the manifest into typed bindings. An ABI hash is baked into both the library and every binding; a mismatch is a loud error at load time, not a wrong field offset at 2 a.m.' },
];

export const works = [
  'Runtime core — generation-checked handles, event loop, futures. 109 tests across runtime, zmp-std, and the example core.',
  'Cross-compilation to all 10 targets, verified in one command: zmp ci.',
  'Generated TypeScript binding, tested against the real compiled wasm.',
  'Standard library — time, log, serde, store, task, crypto, http (incl. non-blocking async on Linux).',
  'Multi-threaded C ABI conformance — 8 threads, 40,000 contended ops, zero lost updates.',
  'Benchmarked, not projected — handle resolve ~0.8 ns, async HTTP ~30k req/s on loopback.',
];

export const notYet = [
  'Swift and Kotlin generated method bodies — types generate today; calls are hand-wired C ABI.',
  'TLS — http is plaintext-only.',
  'Async I/O beyond Linux/Android — kqueue and IOCP reactors.',
  'XCFramework / AAR packaging.',
  'A 1.0 stability promise.',
];
