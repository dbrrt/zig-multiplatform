// Home page samples. Names match the scaffolded counter bindings.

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

export const swiftSample = `// Generated/Counter.generated.swift
let counter = try Counter()
try counter.increment(1)
print(try counter.value()) // 1`;

export const kotlinSample = `// Generated/Counter.generated.kt
val counter = Counter.create()
counter.increment(1)
println(counter.value()) // 1`;

export interface PlatformTab {
  id: string;
  label: string;
  icon: string;
  build: string;
  code: string;
  lang: string;
}

export const platformTabs: PlatformTab[] = [
  {
    id: 'android',
    label: 'Android',
    icon: 'M7 9h10v8a2 2 0 0 1-2 2h-1v3h-2v-3h-2v3H8v-3H7a2 2 0 0 1-2-2V9h2zm-3 0a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2M8 4l-1.2-2m9.2 2 1.2-2M9.5 6.2h.01M14.5 6.2h.01',
    build: 'zig build matrix   # → zig-out/targets/android-aarch64/',
    code: kotlinSample,
    lang: 'Kotlin',
  },
  {
    id: 'ios',
    label: 'iOS',
    icon: 'M13 7c.1-1.8 1.5-3.3 3.1-3.5.1 1.8-1.4 3.4-3.1 3.5zm2.4 1.5c-1.6-.1-2.4 1-3.4 1s-2-1-3.4-1C6.4 8.5 4.5 10.3 4.5 13.4c0 3.2 2.3 7.1 4.1 7.1.9 0 1.5-.6 2.9-.6s2 .6 2.9.6c1.8 0 4-3.6 4.1-5.4-1.9-.7-2.7-2.3-2.7-3.8 0-1.7 1.1-2.7 1.5-3-.7-1-1.9-1.7-2.9-1.8z',
    build: 'zig build matrix   # → zig-out/targets/ios-aarch64/',
    code: swiftSample,
    lang: 'Swift',
  },
  {
    id: 'windows',
    label: 'Windows',
    icon: 'M4 5.5 11 4.5v7H4v-6zm0 13 7 1v-7H4v6zm8-14.2L20 3v8.5h-8V4.3zm0 15.4 8 1.3V12.5h-8v7.2z',
    build: 'zig build matrix   # → zig-out/targets/windows-x86_64/',
    code: cSample,
    lang: 'C',
  },
  {
    id: 'linux',
    label: 'Linux',
    icon: 'M12 2.5c-2.6 0-4.2 2-4.2 4.8 0 1.5-.6 2.6-1.4 3.9-.9 1.4-1.9 2.9-1.9 5 0 3 2.2 5.3 4.5 5.3h6c2.3 0 4.5-2.3 4.5-5.3 0-2.1-1-3.6-1.9-5-.8-1.3-1.4-2.4-1.4-3.9 0-2.8-1.6-4.8-4.2-4.8zM10.2 7h.01M13.8 7h.01M10.8 9.2h2.4L12 10.8z',
    build: 'zig build test     # native — the fully-tested row',
    code: cSample,
    lang: 'C',
  },
  {
    id: 'macos',
    label: 'macOS',
    icon: 'M4 5a1.5 1.5 0 0 1 1.5-1.5h13A1.5 1.5 0 0 1 20 5v10a1.5 1.5 0 0 1-1.5 1.5h-13A1.5 1.5 0 0 1 4 15V5zm-1.5 13h19a2.5 2.5 0 0 1-2.5 2.5H5A2.5 2.5 0 0 1 2.5 18z',
    build: 'zig build matrix   # → zig-out/targets/macos-aarch64/',
    code: cSample,
    lang: 'C',
  },
  {
    id: 'web',
    label: 'Web',
    icon: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zm0 0c-2.5 2.4-3.8 5.6-3.8 9s1.3 6.6 3.8 9m0-18c2.5 2.4 3.8 5.6 3.8 9s-1.3 6.6-3.8 9M3.5 9h17M3.5 15h17',
    build: 'zmp wasm && zmp gen ts',
    code: tsSample,
    lang: 'TypeScript',
  },
];
