// Shared manifest model: every generator (gen-swift, gen-kotlin, gen-ts)
// loads zmp.abi.json through this one file, so a manifest schema change
// (tools/genabi/main.zig) only needs handling once, not three times.
//
// This is deliberately a thin normalization layer, not a templating
// engine — each generator still owns its own type-name mapping and code
// shape, because "what a Swift consumer expects" and "what a TypeScript
// consumer expects" are genuinely different design decisions, not a
// find-and-replace of syntax.

import { readFile } from "node:fs/promises";

export async function loadManifest(path) {
  const text = await readFile(path, "utf8");
  const raw = JSON.parse(text);
  const byName = new Map(raw.types.map((t) => [t.name, t]));
  return {
    version: raw.version,
    source: raw.source,
    handle_repr: raw.handle_repr,
    types: raw.types,
    byName,
    /** Strips a manifest name's module qualifier: "api.Ledger" -> "Ledger". */
    bareName(qualified) {
      const i = qualified.lastIndexOf(".");
      return i === -1 ? qualified : qualified.slice(i + 1);
    },
    /** The single object type in the manifest — every generator here
     * targets exactly one exported object per package, matching how
     * examples/ledger/core/api.zig declares just `Ledger`. A manifest
     * with more than one object type needs a generator update to loop
     * over `objects()` instead of assuming one; this getter throws
     * loudly rather than silently picking the first. */
    object() {
      const objects = raw.types.filter((t) => t.kind === "object");
      if (objects.length !== 1) {
        throw new Error(`expected exactly one object type in the manifest, found ${objects.length}`);
      }
      return objects[0];
    },
    records() {
      return raw.types.filter((t) => t.kind === "record");
    },
    enums() {
      return raw.types.filter((t) => t.kind === "enum");
    },
    errorSets() {
      return raw.types.filter((t) => t.kind === "error_set");
    },
    taggedUnions() {
      return raw.types.filter((t) => t.kind === "tagged_union");
    },
  };
}

/** snake_case -> camelCase — shared because all three generators now
 * convert manifest names (fields AND, since param-name extraction,
 * parameters, which arrive raw snake_case: the manifest stays
 * language-neutral and each generator owns its casing). */
export function snakeToCamel(name) {
  return name.replace(/_([a-z])/g, (_, c) => c.toUpperCase());
}

const PRIMITIVES = new Set([
  "void", "bool", "string",
  "i8", "i16", "i32", "i64",
  "u8", "u16", "u32", "u64",
  "f64",
]);

export function isPrimitive(typeRef) {
  return PRIMITIVES.has(typeRef);
}
