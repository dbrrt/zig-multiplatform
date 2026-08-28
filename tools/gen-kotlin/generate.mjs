#!/usr/bin/env node
// The Kotlin generator (§5.2): reads zmp.abi.json and emits a Kotlin file
// matching the shape of examples/ledger/platforms/android's hand-written
// Ledger.kt — data classes for records, a sealed class for the error set,
// the object as a class over a packed Long handle, and REAL method
// bodies: flattened-primitive `external fun`s (record params cross as one
// argument per leaf field, lists as parallel arrays — the splitIds/
// splitNames pattern — enums as ordinals), `?.let { throw it }` error
// delegation, `suspendCoroutine` over the async boundary, and a
// Cleaner-registered release.
//
// Verification, stated honestly (this host has no kotlinc and no Android
// SDK/NDK): the output contains no TODOs and is drift-checked against the
// checked-in copy by tools/gen-kotlin/test/generate.test.mjs (plain node,
// runs in `zmp ci`); a kotlinc compile-to-.class runs in hosted CI where
// a Kotlin compiler is installed; EXECUTION against the native library is
// verified nowhere — that needs a JNI glue emission for this package (see
// next paragraph) plus a Kotlin runtime, a documented follow-up.
//
// The JNI-glue gap, documented rather than silently claimed: the
// hand-written ledger_jni.c binds Java_com_example_ledger_LedgerNative_*
// — the HAND-WRITTEN package. This generated file deliberately lives in
// com.example.ledger.generated, so linking it needs its own glue whose
// exported symbols carry the .generated package name. Emitting that C
// file from this generator is the follow-up that would make the Kotlin
// story executable end to end (the compoze adapter's compoze_jni.c +
// desktop-JVM harness is the proven template).
//
// Usage: node tools/gen-kotlin/generate.mjs <manifest.json> <out-dir>
import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { loadManifest, isPrimitive } from "../gen-common/model.mjs";

function kotlinPrimitive(typeRef) {
  switch (typeRef) {
    case "void": return "Unit";
    case "bool": return "Boolean";
    case "string": return "String";
    case "i8": case "u8": return "Byte";
    case "i16": case "u16": return "Short";
    case "i32": case "u32": return "Int";
    case "i64": case "u64": return "Long";
    case "f64": return "Double";
    default: return "Int";
  }
}

function snakeToCamel(name) { return name.replace(/_([a-z])/g, (_, c) => c.toUpperCase()); }
function snakeToPascal(name) {
  const c = snakeToCamel(name);
  return c.charAt(0).toUpperCase() + c.slice(1);
}
function toSnake(camelOrPascal) {
  return camelOrPascal.replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase();
}

function kotlinFieldType(m, field) {
  const t = isPrimitive(field.type_ref) ? kotlinPrimitive(field.type_ref) : m.bareName(field.type_ref);
  return field.is_list ? `List<${t}>` : t;
}

export async function generate(manifestPath, outDir) {
  const m = await loadManifest(manifestPath);
  await mkdir(outDir, { recursive: true });

  const obj = m.object();
  const objBare = m.bareName(obj.name);

  const isEnum = (typeRef) => m.enums().some((e) => m.bareName(e.name) === m.bareName(typeRef));
  const recordOf = (typeRef) => m.records().find((r) => m.bareName(r.name) === m.bareName(typeRef));

  // Enum ordinals stand in for wire values in the flattened JNI surface,
  // which is only sound when the wire values ARE 0..n-1 in declaration
  // order — assert it rather than assume it.
  for (const e of m.enums()) {
    e.wire.values.forEach((v, i) => {
      if (v.value !== i) throw new Error(`enum ${m.bareName(e.name)}: wire value ${v.name}=${v.value} != ordinal ${i}; ordinals can't stand in for wire values`);
    });
  }

  // Flattens one record type into JNI leaf parameters: string -> String,
  // primitive -> its Kotlin type, enum -> ordinal Int, nested record ->
  // recurse. Returns [{name, kotlinType, fromExpr(valueExpr)}].
  function flattenRecord(rec, prefix, valueExpr) {
    const leaves = [];
    for (const f of rec.fields) {
      const leafName = prefix + snakeToPascal(f.name);
      const access = `${valueExpr}.${snakeToCamel(f.name)}`;
      if (f.type_ref === "string") {
        leaves.push({ name: leafName, kotlinType: "String", expr: access });
      } else if (isPrimitive(f.type_ref)) {
        leaves.push({ name: leafName, kotlinType: kotlinPrimitive(f.type_ref), expr: access });
      } else if (isEnum(f.type_ref)) {
        leaves.push({ name: leafName, kotlinType: "Int", expr: `${access}.ordinal` });
      } else {
        leaves.push(...flattenRecord(recordOf(f.type_ref), leafName, access));
      }
    }
    return leaves;
  }

  // Reconstructs a record value from flattened callback parameters (the
  // settle completion's shape). Strings arrive nullable from JNI.
  function rebuildRecord(rec, leafNames) {
    const args = [];
    for (const f of rec.fields) {
      const leaf = leafNames.shift();
      if (f.type_ref === "string") args.push(`${leaf}!!`);
      else if (isPrimitive(f.type_ref)) args.push(leaf);
      else if (isEnum(f.type_ref)) args.push(`${m.bareName(f.type_ref)}.entries[${leaf}]`);
      else {
        // nested record: it consumed its own leaves — recurse with the
        // shared queue so consumption order matches flattening order.
        leafNames.unshift(leaf);
        args.push(rebuildRecord(recordOf(f.type_ref), leafNames));
      }
    }
    return `${m.bareName(rec.name)}(${args.join(", ")})`;
  }

  const lines = [];
  const push = (...items) => { if (items.length === 0) { lines.push(""); return; } lines.push(...items); };

  push(`// GENERATED by tools/gen-kotlin/generate.mjs from ${m.source} (via zmp.abi.json).`);
  push(`// Do not edit by hand — re-run \`./tools/zmp gen kotlin\` and diff instead.`);
  push(`//`);
  push(`// NOT YET LINKABLE: the hand-written ledger_jni.c binds the hand-written`);
  push(`// package's LedgerNative; this package needs its own JNI glue emission`);
  push(`// (a documented follow-up) before an APK can load it. The Kotlin here is`);
  push(`// complete and kotlinc-checkable; execution is the missing half.`);
  push(`package com.example.ledger.generated`);
  push();
  push(`import java.lang.ref.Cleaner`);
  push(`import kotlin.coroutines.resume`);
  push(`import kotlin.coroutines.suspendCoroutine`);
  push();

  for (const rec of m.records()) {
    const bare = m.bareName(rec.name);
    const fields = rec.fields.map((f) => `val ${snakeToCamel(f.name)}: ${kotlinFieldType(m, f)}`).join(", ");
    push(`data class ${bare}(${fields})`);
    push();
  }

  for (const e of m.enums()) {
    const bare = m.bareName(e.name);
    push(`/** Ordinals match the wire values (asserted at generate time). */`);
    push(`enum class ${bare} { ${e.cases.map((c) => c.name.toUpperCase()).join(", ")} }`);
    push();
  }

  for (const es of m.errorSets()) {
    const bare = m.bareName(es.name);
    push(`/** Exhaustive by construction — mirrors ${bare} in api.zig. */`);
    push(`sealed class ${bare} : Exception() {`);
    for (const c of es.cases) push(`  object ${c.name} : ${bare}()`);
    push(`  data class Unexpected(val code: Int) : ${bare}()`);
    if (es.wire) {
      // wire.values[0] is "ok"; values[1..] pair with cases[0..] in order
      // (the same rule gen-swift asserts) — no name-matching heuristics.
      const errValues = es.wire.values.filter((v) => v.name !== "ok");
      if (errValues.length !== es.cases.length) {
        throw new Error(`error set ${bare}: ${errValues.length} wire values vs ${es.cases.length} cases`);
      }
      push(`  companion object {`);
      push(`    fun from(code: Int): ${bare}? = when (code) {`);
      push(`      0 -> null`);
      errValues.forEach((v, i) => {
        push(`      ${v.value} -> ${es.cases[i].name}`);
      });
      push(`      else -> Unexpected(code)`);
      push(`    }`);
      push(`  }`);
    }
    push(`}`);
    push();
  }

  for (const tu of m.taggedUnions()) {
    const bare = m.bareName(tu.name);
    push(`sealed class ${bare} {`);
    for (const v of tu.variants) {
      const fields = v.fields.map((f) => `val ${snakeToCamel(f.name)}: ${kotlinFieldType(m, f)}`).join(", ");
      push(`  data class ${snakeToPascal(v.name)}(${fields}) : ${bare}()`);
    }
    push(`}`);
    push();
  }

  const errSet = m.errorSets().find((e) => e.wire);
  const errBare = m.bareName(errSet.name);

  // ---- the class -----------------------------------------------------------

  push(`/**`);
  push(` * Wraps one native handle (an (index, generation) pair packed into a Long).`);
  push(` * Lifetime via [Cleaner] — GC-driven release without the deprecated`);
  push(` * finalizer path, the JVM half of the retain/release contract.`);
  push(` */`);
  push(`class ${objBare} private constructor(private val handle: Long) {`);
  push(`  private val cleanable = CLEANER.register(this) { ${objBare}Native.release(handle) }`);
  push(`  // held so the listener outlives JNI's local reference to it`);
  push(`  private var listener: ((${m.taggedUnions().length > 0 ? m.bareName(m.taggedUnions()[0].name) : "Any"}) -> Unit)? = null`);
  push();
  push(`  companion object {`);
  push(`    private val CLEANER: Cleaner = Cleaner.create()`);
  push();
  push(`    init {`);
  push(`      System.loadLibrary("${toSnake(objBare)}_core")`);
  push(`    }`);

  // Flattened leaves for one call's parameter list, plus the argument
  // expressions handed to the external fun.
  function callArgs(call) {
    const kotlinParams = [];
    const nativeArgs = [];
    const nativeParams = [];
    call.params.forEach((p, i) => {
      const argName = `arg${i}`;
      if (p.is_list) {
        const rec = recordOf(p.type_ref);
        // parallel arrays, one per leaf field — the splitIds/splitNames
        // pattern generalized
        kotlinParams.push(`${argName}: List<${m.bareName(p.type_ref)}>`);
        for (const leaf of flattenRecord(rec, "", "it")) {
          nativeArgs.push(`${argName}.map { ${leaf.expr} }.toTypedArray()`);
          nativeParams.push(`${argName}${leaf.name}s: Array<${leaf.kotlinType}>`);
        }
      } else if (p.type_ref === "string") {
        kotlinParams.push(`${argName}: String`);
        nativeArgs.push(argName);
        nativeParams.push(`${argName}: String`);
      } else if (isPrimitive(p.type_ref)) {
        kotlinParams.push(`${argName}: ${kotlinPrimitive(p.type_ref)}`);
        nativeArgs.push(argName);
        nativeParams.push(`${argName}: ${kotlinPrimitive(p.type_ref)}`);
      } else if (isEnum(p.type_ref)) {
        kotlinParams.push(`${argName}: ${m.bareName(p.type_ref)}`);
        nativeArgs.push(`${argName}.ordinal`);
        nativeParams.push(`${argName}: Int`);
      } else {
        const rec = recordOf(p.type_ref);
        kotlinParams.push(`${argName}: ${m.bareName(p.type_ref)}`);
        for (const leaf of flattenRecord(rec, "", argName)) {
          nativeArgs.push(leaf.expr);
          nativeParams.push(`${argName}${leaf.name}: ${leaf.kotlinType}`);
        }
      }
    });
    return { kotlinParams, nativeArgs, nativeParams };
  }

  const nativeDecls = [];
  if (obj.constructor) {
    const { kotlinParams, nativeArgs, nativeParams } = callArgs(obj.constructor);
    push(`    fun create(${kotlinParams.join(", ")}): ${objBare} {`);
    push(`      val handle = ${objBare}Native.init(${nativeArgs.join(", ")})`);
    push(`      return ${objBare}(handle)`);
    push(`    }`);
    nativeDecls.push(`  external fun init(${nativeParams.join(", ")}): Long`);
  }
  push(`  }`);
  push();
  nativeDecls.push(`  external fun release(handle: Long)`);

  for (const method of obj.methods) {
    if (method.is_callback_registration) {
      const eventBare = m.bareName(method.callback_event_type);
      push(`  /** The listener fires synchronously, inside the call that caused the`);
      push(`   * event, while the core holds this handle's lock — record/publish`);
      push(`   * only; calling back into this handle from inside it deadlocks. */`);
      push(`  fun ${method.name}(listener: (${eventBare}) -> Unit) {`);
      push(`    this.listener = listener`);
      push(`    ${objBare}Native.setListener(handle, listener)`);
      push(`  }`);
      push();
      nativeDecls.push(`  external fun setListener(handle: Long, listener: (${eventBare}) -> Unit)`);
      continue;
    }

    const { kotlinParams, nativeArgs, nativeParams } = callArgs(method);
    const returnsRecord = method.return_type !== "void" && !isPrimitive(method.return_type);
    const retBare = returnsRecord ? m.bareName(method.return_type) : null;

    if (method.is_async) {
      // The completion crosses JNI flattened like everything else:
      // (errCode, then one parameter per leaf of the returned record,
      // strings nullable because the error path carries none).
      const retRec = recordOf(method.return_type);
      const leaves = flattenRecord(retRec, "", "r");
      const cbParams = leaves.map((l) => l.kotlinType === "String" ? "String?" : l.kotlinType);
      const cbNames = leaves.map((l) => l.name.charAt(0).toLowerCase() + l.name.slice(1));
      const rebuilt = rebuildRecord(retRec, [...cbNames]);
      push(`  /** One \`zmp.Future\` in Zig, one \`suspend fun\` here. */`);
      push(`  suspend fun ${method.name}(${kotlinParams.join(", ")}): ${retBare} = suspendCoroutine { cont ->`);
      push(`    ${objBare}Native.${method.name}(${["handle", ...nativeArgs].join(", ")}) { errCode, ${cbNames.join(", ")} ->`);
      push(`      val err = ${errBare}.from(errCode)`);
      push(`      if (err != null) {`);
      push(`        cont.resumeWith(Result.failure(err))`);
      push(`      } else {`);
      push(`        cont.resume(${rebuilt})`);
      push(`      }`);
      push(`    }`);
      push(`  }`);
      push();
      nativeDecls.push(`  external fun ${method.name}(${["handle: Long", ...nativeParams].join(", ")}, onDone: (Int, ${cbParams.join(", ")}) -> Unit)`);
      continue;
    }

    if (returnsRecord) {
      // JNI glue constructs the data class directly (a JNI NewObject on
      // the Kotlin side's constructor) — the hand-written balanceOf shape.
      push(`  fun ${method.name}(${kotlinParams.join(", ")}): ${retBare} =`);
      push(`    ${objBare}Native.${method.name}(${["handle", ...nativeArgs].join(", ")})`);
      push();
      nativeDecls.push(`  external fun ${method.name}(${["handle: Long", ...nativeParams].join(", ")}): ${retBare}`);
    } else if (method.throws) {
      push(`  fun ${method.name}(${kotlinParams.join(", ")}) {`);
      push(`    ${objBare}Native.${method.name}(${["handle", ...nativeArgs].join(", ")})`);
      push(`      ?.let { throw it }`);
      push(`  }`);
      push();
      nativeDecls.push(`  external fun ${method.name}(${["handle: Long", ...nativeParams].join(", ")}): ${errBare}?`);
    } else {
      push(`  fun ${method.name}(${kotlinParams.join(", ")}) {`);
      push(`    ${objBare}Native.${method.name}(${["handle", ...nativeArgs].join(", ")})`);
      push(`  }`);
      push();
      nativeDecls.push(`  external fun ${method.name}(${["handle: Long", ...nativeParams].join(", ")})`);
    }
  }
  push(`}`);
  push();
  push(`/**`);
  push(` * The raw \`external fun\` surface — records cross as flattened primitive`);
  push(` * arguments (lists as parallel arrays, enums as ordinals), which keeps`);
  push(` * JNI overhead close to a plain C call. (\`external\` lives on each fun,`);
  push(` * not the object: \`external object\` is not valid Kotlin.)`);
  push(` */`);
  push(`private object ${objBare}Native {`);
  push(...nativeDecls);
  push(`}`);

  const outPath = path.join(outDir, `${objBare}.generated.kt`);
  await writeFile(outPath, lines.join("\n") + "\n", "utf8");
  return outPath;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const [, , manifestPath, outDir] = process.argv;
  if (!manifestPath || !outDir) {
    console.error("usage: node generate.mjs <manifest.json> <out-dir>");
    process.exit(1);
  }
  console.log(`wrote ${await generate(manifestPath, outDir)}`);
}
