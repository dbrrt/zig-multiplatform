#!/usr/bin/env node
// The Kotlin generator (§5.2): reads zmp.abi.json and emits TWO files —
// the Kotlin binding (data classes, sealed error set, the object class
// over a packed Long handle, real method bodies) AND the JNI glue C file
// that makes it executable, something the hand-written ledger_jni.c never
// was (it elides 4 of its 7 functions as "the same shape").
//
// The one design rule both files are built around: a PRIMITIVES-ONLY JNI
// surface. External funs return error codes as Int (never construct a
// LedgerError in C), record returns come back through a LongArray out
// parameter, list params cross as parallel arrays (one per leaf field),
// and callbacks are flattened to primitive/String parameters. Every JVM
// object is constructed in Kotlin, so the C glue does string copies and
// two boxing helpers — no FindClass-per-record, no constructor-signature
// reflection to drift. (The hand-written glue's make_ledger_error
// admitted this problem by eliding its own Companion lookup.)
//
// Verification: `zig build kotlin-generated-test` (kotlinc-guarded via
// `zmp kotlin-generated-test`) compiles the glue + a PIC core into a real
// host shared library, kotlinc-compiles the generated binding + the
// VerifyGenerated.kt harness, and RUNS the result on a desktop JVM — the
// same execution bar the generated Swift binding meets, one notch harder
// to reach because this host has no kotlinc by default (CI installs one;
// locally the step skips without it).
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
function jniCType(kotlinType) {
  switch (kotlinType) {
    case "Long": return "jlong";
    case "Int": return "jint";
    case "String": return "jstring";
    default: throw new Error(`no JNI C type mapping for Kotlin ${kotlinType}`);
  }
}

function snakeToCamel(name) { return name.replace(/_([a-z])/g, (_, c) => c.toUpperCase()); }

// Manifest param names are raw snake_case Zig identifiers (source-scanned
// by genabi). Camelize for the Kotlin surface; Kotlin hard keywords and
// this generator's own locals rename with a trailing underscore rather
// than backtick-escape — the same stem also seeds the flattened native
// leaf names (`paidById`) and the JNI C parameter names, and neither
// C identifiers nor `${stem}${Leaf}` suffixing survive backticks.
const KOTLIN_HAZARDS = new Set([
  "object", "fun", "in", "val", "var", "when", "is", "as", "class",
  "return", "this", "if", "else", "for", "while", "do", "try", "throw",
  "null", "true", "false", "package", "import", "interface", "typeof",
  // generator locals + C keywords the shared name reaches
  "handle", "out", "outErr", "listener", "cont", "err", "register", "int", "long",
]);
function ktParamName(name) {
  const camel = snakeToCamel(name);
  return KOTLIN_HAZARDS.has(camel) ? `${camel}_` : camel;
}
function snakeToPascal(name) {
  const c = snakeToCamel(name);
  return c.charAt(0).toUpperCase() + c.slice(1);
}
function toSnake(camelOrPascal) {
  return camelOrPascal.replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase();
}
function lowerFirst(s) { return s.charAt(0).toLowerCase() + s.slice(1); }

function kotlinFieldType(m, field) {
  const t = isPrimitive(field.type_ref) ? kotlinPrimitive(field.type_ref) : m.bareName(field.type_ref);
  return field.is_list ? `List<${t}>` : t;
}

export async function generate(manifestPath, outDir) {
  const m = await loadManifest(manifestPath);
  await mkdir(outDir, { recursive: true });

  const obj = m.object();
  const objBare = m.bareName(obj.name);
  const objSnake = toSnake(objBare);
  // JNI symbol prefix for the GENERATED package's native object.
  const pkg = `com.example.${objSnake}.generated`;
  const jniPrefix = `Java_com_example_${objSnake}_generated_${objBare}Native_`;

  const isEnum = (typeRef) => m.enums().some((e) => m.bareName(e.name) === m.bareName(typeRef));
  const recordOf = (typeRef) => m.records().find((r) => m.bareName(r.name) === m.bareName(typeRef));

  // Enum ordinals stand in for wire values across the JNI surface, which
  // is only sound when the wire values ARE 0..n-1 in declaration order —
  // assert it rather than assume it.
  for (const e of m.enums()) {
    e.wire.values.forEach((v, i) => {
      if (v.value !== i) throw new Error(`enum ${m.bareName(e.name)}: wire value ${v.name}=${v.value} != ordinal ${i}; ordinals can't stand in for wire values`);
    });
  }

  // Flattens one record type into leaves. Each leaf: { name (PascalCase
  // suffix), kotlinType, ktExpr(base) — Kotlin accessor, cPath — the C
  // field path relative to a struct lvalue }.
  function flattenRecord(rec, prefix, cPrefix) {
    const leaves = [];
    for (const f of rec.fields) {
      const leafName = prefix + snakeToPascal(f.name);
      const cPath = cPrefix ? `${cPrefix}.${f.name}` : f.name;
      if (f.type_ref === "string") {
        leaves.push({ name: leafName, kotlinType: "String", field: f, cPath });
      } else if (isPrimitive(f.type_ref)) {
        leaves.push({ name: leafName, kotlinType: kotlinPrimitive(f.type_ref), field: f, cPath });
      } else if (isEnum(f.type_ref)) {
        leaves.push({ name: leafName, kotlinType: "Int", field: f, cPath, enumBare: m.bareName(f.type_ref) });
      } else {
        leaves.push(...flattenRecord(recordOf(f.type_ref), leafName, cPath));
      }
    }
    return leaves;
  }
  // Kotlin accessor for a leaf, from a value expression of the record type.
  function ktLeafExpr(rec, leaf, base) {
    // Rebuild the access chain from the leaf's cPath (dot-separated wire
    // field names map 1:1 onto camelCased Kotlin properties).
    const chain = leaf.cPath.split(".").map(snakeToCamel).join(".");
    const expr = `${base}.${chain}`;
    return leaf.enumBare ? `${expr}.ordinal` : expr;
  }
  // Kotlin reconstruction of a record from a queue of leaf variable names.
  function rebuildRecord(rec, leafNames, nullable) {
    const args = [];
    for (const f of rec.fields) {
      if (f.type_ref === "string") {
        const leaf = leafNames.shift();
        args.push(nullable ? `${leaf}!!` : leaf);
      } else if (isPrimitive(f.type_ref)) {
        args.push(leafNames.shift());
      } else if (isEnum(f.type_ref)) {
        args.push(`${m.bareName(f.type_ref)}.entries[${leafNames.shift()}]`);
      } else {
        args.push(rebuildRecord(recordOf(f.type_ref), leafNames, nullable));
      }
    }
    return `${m.bareName(rec.name)}(${args.join(", ")})`;
  }

  const errSet = m.errorSets().find((e) => e.wire);
  const errBare = m.bareName(errSet.name);
  const errC = `zmp_${toSnake(errBare.replace(/Error$/, ""))}_error`;
  const tu = m.taggedUnions()[0] ?? null;

  // ==========================================================================
  // File 1: the Kotlin binding
  // ==========================================================================

  const kt = [];
  const push = (...items) => { if (items.length === 0) { kt.push(""); return; } kt.push(...items); };

  push(`// GENERATED by tools/gen-kotlin/generate.mjs from ${m.source} (via zmp.abi.json).`);
  push(`// Do not edit by hand — re-run \`./tools/zmp gen kotlin\` and diff instead.`);
  push(`//`);
  push(`// Pairs with ${objBare}Jni.generated.c (emitted alongside): a primitives-only`);
  push(`// JNI surface — error codes as Int, record returns via LongArray out`);
  push(`// params, callbacks flattened — so every JVM object is constructed`);
  push(`// HERE and the C glue never reflects over a class.`);
  push(`package ${pkg}`);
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

  for (const u of m.taggedUnions()) {
    const bare = m.bareName(u.name);
    push(`sealed class ${bare} {`);
    for (const v of u.variants) {
      const fields = v.fields.map((f) => `val ${snakeToCamel(f.name)}: ${kotlinFieldType(m, f)}`).join(", ");
      push(`  data class ${snakeToPascal(v.name)}(${fields}) : ${bare}()`);
    }
    push(`}`);
    push();
  }

  // The flattened listener callback shape: tag + every variant's leaves in
  // variant order (strings nullable — only one variant is ever populated).
  let listenerLeaves = [];
  if (tu) {
    for (const v of tu.variants) {
      for (const leaf of flattenRecordVariant(v)) listenerLeaves.push(leaf);
    }
  }
  function flattenRecordVariant(variant) {
    const leaves = [];
    for (const f of variant.fields) {
      const leafName = snakeToPascal(variant.name) + snakeToPascal(f.name);
      if (f.type_ref === "string") leaves.push({ name: leafName, kotlinType: "String", field: f });
      else if (isPrimitive(f.type_ref)) leaves.push({ name: leafName, kotlinType: kotlinPrimitive(f.type_ref), field: f });
      else if (isEnum(f.type_ref)) leaves.push({ name: leafName, kotlinType: "Int", field: f, enumBare: m.bareName(f.type_ref) });
      else leaves.push(...flattenRecord(recordOf(f.type_ref), leafName, "").map((l) => ({ ...l })));
    }
    return leaves;
  }
  const listenerKtTypes = listenerLeaves.map((l) => (l.kotlinType === "String" ? "String?" : l.kotlinType));
  const listenerKtNames = listenerLeaves.map((l) => lowerFirst(l.name));

  // ---- the class -----------------------------------------------------------

  push(`/**`);
  push(` * Wraps one native handle (an (index, generation) pair packed into a Long).`);
  push(` * Lifetime via [Cleaner] — GC-driven release without the deprecated`);
  push(` * finalizer path, the JVM half of the retain/release contract.`);
  push(` */`);
  push(`class ${objBare} private constructor(private val handle: Long) {`);
  push(`  private val cleanable = CLEANER.register(this) { ${objBare}Native.release(handle) }`);
  if (tu) push(`  // held so the listener outlives JNI's local reference to it`);
  if (tu) push(`  private var listener: ((${m.bareName(tu.name)}) -> Unit)? = null`);
  push();
  push(`  companion object {`);
  push(`    private val CLEANER: Cleaner = Cleaner.create()`);
  push();
  push(`    init {`);
  push(`      // A test harness points zmp.native.lib at a freshly built .so;`);
  push(`      // a real app packages lib${objSnake}_core.so and takes the`);
  push(`      // loadLibrary path (the same convention compoze's Java decode`);
  push(`      // layer established).`);
  push(`      val explicit = System.getProperty("zmp.native.lib")`);
  push(`      if (explicit != null) System.load(java.io.File(explicit).absolutePath)`);
  push(`      else System.loadLibrary("${objSnake}_core")`);
  push(`    }`);

  const nativeDecls = [];
  const jniFns = []; // collected specs for the C emission

  // Flattened leaves for one call's parameter list.
  function callArgs(call) {
    const kotlinParams = [];
    const nativeArgs = [];
    const nativeParams = []; // {name, kotlinType, list?, leaf?}
    call.params.forEach((p, i) => {
      const argName = ktParamName(p.name);
      if (p.is_list) {
        const rec = recordOf(p.type_ref);
        kotlinParams.push(`${argName}: List<${m.bareName(p.type_ref)}>`);
        for (const leaf of flattenRecord(rec, "", "")) {
          if (leaf.kotlinType !== "String") {
            throw new Error(`list-of-record param with non-string leaf ${leaf.name}: not yet supported by the JNI glue emission (nothing in the manifest exercises it)`);
          }
          nativeArgs.push(`${argName}.map { ${ktLeafExpr(rec, leaf, "it")} }.toTypedArray()`);
          nativeParams.push({ name: `${argName}${leaf.name}s`, kotlinType: "Array<String>", list: true, leaf });
        }
      } else if (p.type_ref === "string") {
        kotlinParams.push(`${argName}: String`);
        nativeArgs.push(argName);
        nativeParams.push({ name: argName, kotlinType: "String" });
      } else if (isPrimitive(p.type_ref)) {
        kotlinParams.push(`${argName}: ${kotlinPrimitive(p.type_ref)}`);
        nativeArgs.push(argName);
        nativeParams.push({ name: argName, kotlinType: kotlinPrimitive(p.type_ref) });
      } else if (isEnum(p.type_ref)) {
        kotlinParams.push(`${argName}: ${m.bareName(p.type_ref)}`);
        nativeArgs.push(`${argName}.ordinal`);
        nativeParams.push({ name: argName, kotlinType: "Int", enumBare: m.bareName(p.type_ref) });
      } else {
        const rec = recordOf(p.type_ref);
        kotlinParams.push(`${argName}: ${m.bareName(p.type_ref)}`);
        for (const leaf of flattenRecord(rec, "", "")) {
          nativeArgs.push(ktLeafExpr(rec, leaf, argName));
          nativeParams.push({ name: `${argName}${leaf.name}`, kotlinType: leaf.kotlinType, leaf, recordBare: m.bareName(rec.name) });
        }
      }
    });
    return { kotlinParams, nativeArgs, nativeParams };
  }

  if (obj.constructor) {
    const { kotlinParams, nativeArgs, nativeParams } = callArgs(obj.constructor);
    push(`    fun create(${kotlinParams.join(", ")}): ${objBare} {`);
    push(`      val outErr = IntArray(1)`);
    push(`      val handle = ${objBare}Native.init(${[...nativeArgs, "outErr"].join(", ")})`);
    push(`      ${errBare}.from(outErr[0])?.let { throw it }`);
    push(`      return ${objBare}(handle)`);
    push(`    }`);
    nativeDecls.push(`  external fun init(${[...nativeParams.map((p) => `${p.name}: ${p.kotlinType}`), "outErr: IntArray"].join(", ")}): Long`);
    jniFns.push({ kind: "init", call: obj.constructor, nativeParams });
  }
  push(`  }`);
  push();
  nativeDecls.push(`  external fun release(handle: Long)`);
  jniFns.push({ kind: "release" });

  for (const method of obj.methods) {
    if (method.is_callback_registration) {
      const eventBare = m.bareName(method.callback_event_type);
      // Reconstruct the event from the flattened callback, one when-arm
      // per variant (tag values are variant indices, same rule as every
      // other decoder in this repo).
      push(`  /** The listener fires synchronously, inside the call that caused the`);
      push(`   * event, while the core holds this handle's lock — record/publish`);
      push(`   * only; calling back into this handle from inside it deadlocks. */`);
      push(`  fun ${method.name}(listener: (${eventBare}) -> Unit) {`);
      push(`    this.listener = listener`);
      push(`    ${objBare}Native.setListener(handle) { tag, ${listenerKtNames.join(", ")} ->`);
      push(`      listener(when (tag) {`);
      let leafCursor = 0;
      tu.variants.forEach((v, vi) => {
        const count = flattenRecordVariant(v).length;
        const names = listenerKtNames.slice(leafCursor, leafCursor + count);
        leafCursor += count;
        // rebuild this variant's payload from its own leaves
        const queue = [...names];
        const args = v.fields.map((f) => {
          if (f.type_ref === "string") return `${queue.shift()}!!`;
          if (isPrimitive(f.type_ref)) return queue.shift();
          if (isEnum(f.type_ref)) return `${m.bareName(f.type_ref)}.entries[${queue.shift()}]`;
          return rebuildRecord(recordOf(f.type_ref), queue, true);
        });
        const arm = vi === tu.variants.length - 1 ? "else" : String(vi);
        push(`        ${arm} -> ${eventBare}.${snakeToPascal(v.name)}(${args.join(", ")})`);
      });
      push(`      })`);
      push(`    }`);
      push(`  }`);
      push();
      nativeDecls.push(`  external fun setListener(handle: Long, listener: (Int, ${listenerKtTypes.join(", ")}) -> Unit)`);
      jniFns.push({ kind: "set_listener", method });
      continue;
    }

    const { kotlinParams, nativeArgs, nativeParams } = callArgs(method);
    const returnsRecord = method.return_type !== "void" && !isPrimitive(method.return_type);
    const retBare = returnsRecord ? m.bareName(method.return_type) : null;

    if (method.is_async) {
      const retRec = recordOf(method.return_type);
      const leaves = flattenRecord(retRec, "", "");
      const cbTypes = leaves.map((l) => (l.kotlinType === "String" ? "String?" : l.kotlinType));
      const cbNames = leaves.map((l) => lowerFirst(l.name));
      const rebuilt = rebuildRecord(retRec, [...cbNames], true);
      push(`  /** One \`zmp.Future\` in Zig, one \`suspend fun\` here. Something must`);
      push(`   * pump ${objBare}Runtime for the completion to ever fire. */`);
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
      nativeDecls.push(`  external fun ${method.name}(${["handle: Long", ...nativeParams.map((p) => `${p.name}: ${p.kotlinType}`)].join(", ")}, onDone: (Int, ${cbTypes.join(", ")}) -> Unit)`);
      jniFns.push({ kind: "async", method, nativeParams, retRec, leaves });
      continue;
    }

    if (returnsRecord) {
      // The record return crosses as a LongArray out param (strings would
      // need an Array<String> companion; nothing in the manifest returns
      // one — assert so a future case fails loudly instead of silently).
      const retRec = recordOf(method.return_type);
      const leaves = flattenRecord(retRec, "", "");
      if (leaves.some((l) => l.kotlinType === "String")) {
        throw new Error(`record return with string leaves: not yet supported by the JNI glue emission`);
      }
      const outNames = leaves.map((l, i) => `out[${i}]${l.enumBare || l.kotlinType === "Int" ? ".toInt()" : ""}`);
      const rebuilt = rebuildRecord(retRec, [...outNames], false);
      push(`  fun ${method.name}(${kotlinParams.join(", ")}): ${retBare} {`);
      push(`    val out = LongArray(${leaves.length})`);
      push(`    ${errBare}.from(${objBare}Native.${method.name}(${["handle", ...nativeArgs, "out"].join(", ")}))?.let { throw it }`);
      push(`    return ${rebuilt}`);
      push(`  }`);
      push();
      nativeDecls.push(`  external fun ${method.name}(${["handle: Long", ...nativeParams.map((p) => `${p.name}: ${p.kotlinType}`), "out: LongArray"].join(", ")}): Int`);
      jniFns.push({ kind: "sync_record", method, nativeParams, retRec, leaves });
    } else {
      push(`  fun ${method.name}(${kotlinParams.join(", ")}) {`);
      push(`    ${errBare}.from(${objBare}Native.${method.name}(${["handle", ...nativeArgs].join(", ")}))?.let { throw it }`);
      push(`  }`);
      push();
      nativeDecls.push(`  external fun ${method.name}(${["handle: Long", ...nativeParams.map((p) => `${p.name}: ${p.kotlinType}`)].join(", ")}): Int`);
      jniFns.push({ kind: "sync_void", method, nativeParams });
    }
  }
  push(`}`);
  push();
  push(`/** The event-loop pump — the JVM counterpart of the Swift binding's`);
  push(` * ${objBare}Runtime: a test calls pumpOnce() for deterministic completion`);
  push(` * timing; an app drives it from its own scheduler. */`);
  push(`object ${objBare}Runtime {`);
  push(`  fun pumpOnce() = ${objBare}Native.runEventLoop()`);
  push(`}`);
  push();
  push(`/**`);
  push(` * The raw \`external fun\` surface — primitives only: error codes as Int,`);
  push(` * record returns via LongArray, lists as parallel arrays, callbacks`);
  push(` * flattened. (\`external\` lives on each fun, not the object:`);
  push(` * \`external object\` is not valid Kotlin.)`);
  push(` */`);
  push(`internal object ${objBare}Native {`);
  push(...nativeDecls);
  push(`  external fun runEventLoop()`);
  push(`}`);
  jniFns.push({ kind: "run_event_loop" });

  const ktPath = path.join(outDir, `${objBare}.generated.kt`);
  await writeFile(ktPath, kt.join("\n") + "\n", "utf8");

  // ==========================================================================
  // File 2: the JNI glue
  // ==========================================================================

  const c = [];
  const cp = (...items) => { if (items.length === 0) { c.push(""); return; } c.push(...items); };

  const cRecName = (bare) => `zmp_${toSnake(bare)}`;

  cp(`/*`);
  cp(` * GENERATED by tools/gen-kotlin/generate.mjs from ${m.source} — the JNI`);
  cp(` * glue for ${objBare}.generated.kt (package ${pkg}).`);
  cp(` * Do not edit by hand — re-run \`./tools/zmp gen kotlin\` and diff instead.`);
  cp(` *`);
  cp(` * Primitives-only surface (see the .kt header): this file copies`);
  cp(` * strings, fills long arrays, and boxes callback arguments — it never`);
  cp(` * constructs a domain object or reflects over a class shape, so there`);
  cp(` * is no constructor signature here to drift out of sync with Kotlin.`);
  cp(` *`);
  cp(` * Callback threading: both trampolines below fire on a thread that is`);
  cp(` * ALREADY attached to the JVM — the listener fires synchronously inside`);
  cp(` * the JNI call that caused the event, and the settle completion fires`);
  cp(` * inside runEventLoop(), itself a JNI call — so GetEnv always succeeds`);
  cp(` * and no AttachCurrentThread dance is needed. A completion that fired`);
  cp(` * from a non-JVM thread would need one; the current core has no such`);
  cp(` * thread.`);
  cp(` */`);
  cp(`#include <jni.h>`);
  cp(`#include <stdlib.h>`);
  cp(`#include <string.h>`);
  cp(`#include "zmp_abi.h"`);
  cp(``);
  cp(`/* Owned NUL-terminated copy of a borrowed (ptr, len) core string, as a`);
  cp(` * jstring. NewStringUTF wants modified UTF-8; the core's strings are`);
  cp(` * plain UTF-8 — fine for the BMP-only content this API carries, and the`);
  cp(` * documented caveat if it ever isn't. */`);
  cp(`static jstring make_string(JNIEnv *env, const uint8_t *ptr, size_t len) {`);
  cp(`    char *buf = malloc(len + 1);`);
  cp(`    if (buf == NULL) return NULL;`);
  cp(`    memcpy(buf, ptr, len);`);
  cp(`    buf[len] = '\\0';`);
  cp(`    jstring s = (*env)->NewStringUTF(env, buf);`);
  cp(`    free(buf);`);
  cp(`    return s;`);
  cp(`}`);
  cp(``);
  cp(`static jobject box_int(JNIEnv *env, jint v) {`);
  cp(`    jclass cls = (*env)->FindClass(env, "java/lang/Integer");`);
  cp(`    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "valueOf", "(I)Ljava/lang/Integer;");`);
  cp(`    return (*env)->CallStaticObjectMethod(env, cls, mid, v);`);
  cp(`}`);
  cp(`static jobject box_long(JNIEnv *env, jlong v) {`);
  cp(`    jclass cls = (*env)->FindClass(env, "java/lang/Long");`);
  cp(`    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "valueOf", "(J)Ljava/lang/Long;");`);
  cp(`    return (*env)->CallStaticObjectMethod(env, cls, mid, v);`);
  cp(`}`);
  cp(``);
  cp(`/* ctx for both trampolines: the VM (to recover the env on the firing`);
  cp(` * thread) plus a global ref to the Kotlin FunctionN object. */`);
  cp(`typedef struct CallbackCtx {`);
  cp(`    JavaVM *vm;`);
  cp(`    jobject fn; /* global ref */`);
  cp(`} CallbackCtx;`);
  cp(``);
  cp(`static CallbackCtx *ctx_new(JNIEnv *env, jobject fn) {`);
  cp(`    CallbackCtx *ctx = malloc(sizeof(CallbackCtx));`);
  cp(`    (*env)->GetJavaVM(env, &ctx->vm);`);
  cp(`    ctx->fn = (*env)->NewGlobalRef(env, fn);`);
  cp(`    return ctx;`);
  cp(`}`);
  cp(``);

  // Helpers to emit per-record marshaling for IN params.
  // Emits code building a `zmp_<rec>` local named `<var>` from flattened
  // jstring/primitive parameters; returns cleanup lines.
  function emitRecordIn(rec, varName, paramFor, out, cleanup) {
    const cn = cRecName(m.bareName(rec.name));
    out.push(`    ${cn} ${varName};`);
    emitRecordFieldsIn(rec, varName, paramFor, "", out, cleanup);
  }
  function emitRecordFieldsIn(rec, lvalue, paramFor, leafPrefix, out, cleanup) {
    for (const f of rec.fields) {
      const leafName = leafPrefix + snakeToPascal(f.name);
      if (f.type_ref === "string") {
        const p = paramFor(leafName);
        const buf = `${p}_buf`;
        out.push(`    const char *${buf} = (*env)->GetStringUTFChars(env, ${p}, NULL);`);
        out.push(`    ${lvalue}.${f.name}_ptr = (const uint8_t *)${buf};`);
        out.push(`    ${lvalue}.${f.name}_len = strlen(${buf});`);
        cleanup.push(`    (*env)->ReleaseStringUTFChars(env, ${p}, ${buf});`);
      } else if (isPrimitive(f.type_ref)) {
        out.push(`    ${lvalue}.${f.name} = ${paramFor(leafName)};`);
      } else if (isEnum(f.type_ref)) {
        out.push(`    ${lvalue}.${f.name} = (${cRecName(m.bareName(f.type_ref))})${paramFor(leafName)};`);
      } else {
        emitRecordFieldsIn(recordOf(f.type_ref), `${lvalue}.${f.name}`, paramFor, leafName, out, cleanup);
      }
    }
  }

  // C parameter list for one jniFns entry's flattened params.
  function cParams(nativeParams) {
    return nativeParams.map((p) => {
      if (p.list) return `jobjectArray ${p.name}`;
      return `${jniCType(p.kotlinType)} ${p.name}`;
    });
  }

  const errStem = toSnake(errBare.replace(/Error$/, "")).toUpperCase();

  for (const fn of jniFns) {
    if (fn.kind === "release") {
      cp(`JNIEXPORT void JNICALL`);
      cp(`${jniPrefix}release(JNIEnv *env, jobject thiz, jlong handle) {`);
      cp(`    (void)env; (void)thiz;`);
      cp(`    zmp_${objSnake}_release((zmp_handle)handle);`);
      cp(`}`);
      cp(``);
      continue;
    }
    if (fn.kind === "run_event_loop") {
      cp(`JNIEXPORT void JNICALL`);
      cp(`${jniPrefix}runEventLoop(JNIEnv *env, jobject thiz) {`);
      cp(`    (void)env; (void)thiz;`);
      cp(`    zmp_run_event_loop();`);
      cp(`}`);
      cp(``);
      continue;
    }
    if (fn.kind === "init") {
      const params = cParams(fn.nativeParams);
      cp(`JNIEXPORT jlong JNICALL`);
      cp(`${jniPrefix}init(JNIEnv *env, jobject thiz, ${[...params, "jintArray outErr"].join(", ")}) {`);
      cp(`    (void)thiz;`);
      const body = [];
      const cleanup = [];
      const args = [];
      // constructor params are flattened; rebuild call args per original param
      let cursor = 0;
      fn.call.params.forEach((p, i) => {
        if (p.type_ref === "string") {
          const pn = fn.nativeParams[cursor++].name;
          body.push(`    const char *${pn}_buf = (*env)->GetStringUTFChars(env, ${pn}, NULL);`);
          cleanup.push(`    (*env)->ReleaseStringUTFChars(env, ${pn}, ${pn}_buf);`);
          args.push(`(const uint8_t *)${pn}_buf, strlen(${pn}_buf)`);
        } else if (isPrimitive(p.type_ref) || isEnum(p.type_ref)) {
          args.push(fn.nativeParams[cursor++].name);
        } else {
          const rec = recordOf(p.type_ref);
          const leaves = flattenRecord(rec, "", "");
          const base = cursor;
          emitRecordIn(rec, `arg${i}_v`, (leafName) => fn.nativeParams[base + leaves.findIndex((l) => l.name === leafName)].name, body, cleanup);
          cursor += leaves.length;
          args.push(`&arg${i}_v`);
        }
      });
      cp(...body);
      cp(`    zmp_handle h = 0;`);
      cp(`    ${errC} err = zmp_${objSnake}_init(${args.join(", ")}, &h);`);
      cp(...cleanup);
      cp(`    jint code = (jint)err;`);
      cp(`    (*env)->SetIntArrayRegion(env, outErr, 0, 1, &code);`);
      cp(`    return (jlong)h; /* zmp_handle is a plain uint64_t: no repacking */`);
      cp(`}`);
      cp(``);
      continue;
    }
    if (fn.kind === "sync_void" || fn.kind === "sync_record") {
      const method = fn.method;
      const cFn = `zmp_${objSnake}_${toSnake(method.name)}`;
      const params = cParams(fn.nativeParams);
      const extra = fn.kind === "sync_record" ? [", jlongArray out"] : [""];
      cp(`JNIEXPORT jint JNICALL`);
      cp(`${jniPrefix}${method.name}(JNIEnv *env, jobject thiz, jlong handle${params.length ? ", " + params.join(", ") : ""}${extra[0]}) {`);
      cp(`    (void)thiz;`);
      const body = [];
      const cleanup = [];
      const args = [`(zmp_handle)handle`];
      let cursor = 0;
      method.params.forEach((p, i) => {
        if (p.is_list) {
          const rec = recordOf(p.type_ref);
          const leaves = flattenRecord(rec, "", "");
          const arrParams = fn.nativeParams.slice(cursor, cursor + leaves.length).map((np) => np.name);
          cursor += leaves.length;
          const n = `arg${i}_n`;
          body.push(`    jsize ${n} = (*env)->GetArrayLength(env, ${arrParams[0]});`);
          body.push(`    ${cRecName(m.bareName(rec.name))} *arg${i}_v = malloc(sizeof(${cRecName(m.bareName(rec.name))}) * (size_t)(${n} > 0 ? ${n} : 1));`);
          // parallel per-leaf jstring + buf arrays to release afterwards
          leaves.forEach((leaf, li) => {
            body.push(`    jstring *arg${i}_s${li} = malloc(sizeof(jstring) * (size_t)(${n} > 0 ? ${n} : 1));`);
            body.push(`    const char **arg${i}_b${li} = malloc(sizeof(char *) * (size_t)(${n} > 0 ? ${n} : 1));`);
          });
          body.push(`    for (jsize k = 0; k < ${n}; k++) {`);
          leaves.forEach((leaf, li) => {
            body.push(`        arg${i}_s${li}[k] = (jstring)(*env)->GetObjectArrayElement(env, ${arrParams[li]}, k);`);
            body.push(`        arg${i}_b${li}[k] = (*env)->GetStringUTFChars(env, arg${i}_s${li}[k], NULL);`);
            body.push(`        arg${i}_v[k].${leaf.cPath}_ptr = (const uint8_t *)arg${i}_b${li}[k];`);
            body.push(`        arg${i}_v[k].${leaf.cPath}_len = strlen(arg${i}_b${li}[k]);`);
          });
          body.push(`    }`);
          cleanup.push(`    for (jsize k = 0; k < ${n}; k++) {`);
          leaves.forEach((leaf, li) => {
            cleanup.push(`        (*env)->ReleaseStringUTFChars(env, arg${i}_s${li}[k], arg${i}_b${li}[k]);`);
            cleanup.push(`        (*env)->DeleteLocalRef(env, arg${i}_s${li}[k]);`);
          });
          cleanup.push(`    }`);
          leaves.forEach((_, li) => {
            cleanup.push(`    free(arg${i}_s${li});`);
            cleanup.push(`    free(arg${i}_b${li});`);
          });
          cleanup.push(`    free(arg${i}_v);`);
          args.push(`arg${i}_v, (size_t)${n}`);
        } else if (p.type_ref === "string") {
          const pn = fn.nativeParams[cursor++].name;
          body.push(`    const char *${pn}_buf = (*env)->GetStringUTFChars(env, ${pn}, NULL);`);
          cleanup.push(`    (*env)->ReleaseStringUTFChars(env, ${pn}, ${pn}_buf);`);
          args.push(`(const uint8_t *)${pn}_buf, strlen(${pn}_buf)`);
        } else if (isPrimitive(p.type_ref)) {
          args.push(fn.nativeParams[cursor++].name);
        } else if (isEnum(p.type_ref)) {
          args.push(`(${cRecName(m.bareName(p.type_ref))})${fn.nativeParams[cursor++].name}`);
        } else {
          const rec = recordOf(p.type_ref);
          const leaves = flattenRecord(rec, "", "");
          const base = cursor;
          emitRecordIn(rec, `arg${i}_v`, (leafName) => fn.nativeParams[base + leaves.findIndex((l) => l.name === leafName)].name, body, cleanup);
          cursor += leaves.length;
          args.push(`&arg${i}_v`);
        }
      });
      cp(...body);
      if (fn.kind === "sync_record") {
        const outC = cRecName(m.bareName(fn.retRec.name));
        cp(`    ${outC} out_v;`);
        cp(`    memset(&out_v, 0, sizeof out_v);`);
        cp(`    ${errC} err = ${cFn}(${args.join(", ")}, &out_v);`);
        cp(...cleanup);
        cp(`    jlong out_leaves[${fn.leaves.length}];`);
        fn.leaves.forEach((leaf, li) => {
          cp(`    out_leaves[${li}] = (jlong)out_v.${leaf.cPath};`);
        });
        cp(`    (*env)->SetLongArrayRegion(env, out, 0, ${fn.leaves.length}, out_leaves);`);
        cp(`    return (jint)err;`);
      } else {
        cp(`    ${errC} err = ${cFn}(${args.join(", ")});`);
        cp(...cleanup);
        cp(`    return (jint)err;`);
      }
      cp(`}`);
      cp(``);
      continue;
    }
    if (fn.kind === "async") {
      const method = fn.method;
      const cFn = `zmp_${objSnake}_${toSnake(method.name)}`;
      if (fn.nativeParams.length > 0) {
        throw new Error(`async method ${method.name} with params: JNI glue emission not yet needed by any manifest`);
      }
      // Function<1 + leaves> invoke signature: all-Object.
      const nArgs = 1 + fn.leaves.length;
      const invokeSig = `(${"Ljava/lang/Object;".repeat(nArgs)})Ljava/lang/Object;`;
      const retC = cRecName(m.bareName(fn.retRec.name));
      cp(`static void ${method.name}_completion(${errC} err, const ${retC} *value, void *raw) {`);
      cp(`    CallbackCtx *ctx = raw;`);
      cp(`    JNIEnv *env = NULL;`);
      cp(`    (*ctx->vm)->GetEnv(ctx->vm, (void **)&env, JNI_VERSION_1_6);`);
      cp(`    jclass cls = (*env)->GetObjectClass(env, ctx->fn);`);
      cp(`    jmethodID invoke = (*env)->GetMethodID(env, cls, "invoke", "${invokeSig}");`);
      const cbArgs = [`box_int(env, (jint)err)`];
      fn.leaves.forEach((leaf) => {
        if (leaf.kotlinType === "String") {
          cbArgs.push(`value != NULL ? (jobject)make_string(env, value->${leaf.cPath}_ptr, value->${leaf.cPath}_len) : NULL`);
        } else if (leaf.kotlinType === "Long") {
          cbArgs.push(`box_long(env, value != NULL ? (jlong)value->${leaf.cPath} : 0)`);
        } else {
          cbArgs.push(`box_int(env, value != NULL ? (jint)value->${leaf.cPath} : 0)`);
        }
      });
      cp(`    (*env)->CallObjectMethod(env, ctx->fn, invoke,`);
      cp(`        ${cbArgs.join(",\n        ")});`);
      cp(`    (*env)->DeleteGlobalRef(env, ctx->fn);`);
      cp(`    free(ctx);`);
      cp(`}`);
      cp(``);
      cp(`JNIEXPORT void JNICALL`);
      cp(`${jniPrefix}${method.name}(JNIEnv *env, jobject thiz, jlong handle, jobject onDone) {`);
      cp(`    (void)thiz;`);
      cp(`    ${cFn}((zmp_handle)handle, ${method.name}_completion, ctx_new(env, onDone));`);
      cp(`}`);
      cp(``);
      continue;
    }
    if (fn.kind === "set_listener") {
      const method = fn.method;
      const eventC = cRecName(m.bareName(tu.name));
      const nArgs = 1 + listenerLeaves.length;
      const invokeSig = `(${"Ljava/lang/Object;".repeat(nArgs)})Ljava/lang/Object;`;
      const wireByName = new Map(tu.wire.fields.map((f) => [f.name, f]));
      cp(`/* The flattened listener trampoline: tag + every variant's leaves in`);
      cp(` * variant order; only the fired variant's slots carry values, the`);
      cp(` * rest are NULL/0 — Kotlin's when(tag) reads only its own. Re-`);
      cp(` * registering leaks the previous ctx's global ref (one listener slot`);
      cp(` * per handle in the core; a v0 note, matching the Kotlin side which`);
      cp(` * also only keeps the latest). */`);
      cp(`static void listener_trampoline(const ${eventC} *event, void *raw) {`);
      cp(`    CallbackCtx *ctx = raw;`);
      cp(`    JNIEnv *env = NULL;`);
      cp(`    (*ctx->vm)->GetEnv(ctx->vm, (void **)&env, JNI_VERSION_1_6);`);
      cp(`    jclass cls = (*env)->GetObjectClass(env, ctx->fn);`);
      cp(`    jmethodID invoke = (*env)->GetMethodID(env, cls, "invoke", "${invokeSig}");`);
      const cbArgs = [`box_int(env, (jint)event->tag)`];
      tu.variants.forEach((v, vi) => {
        // Resolve the wire base for this variant (same matching rule as
        // gen-swift / gen-ts: direct top-level fields, or one nested
        // record field found by size).
        const asNestedRecord = m.records().find((r) =>
          r.fields.length === v.fields.length &&
          r.fields.every((rf, idx) => rf.name === v.fields[idx].name));
        let baseFor; // (fieldName) => C lvalue base for that variant field
        if (asNestedRecord && !v.fields.every((vf) => wireByName.has(vf.name))) {
          const nested = tu.wire.fields.find((f) => f.size === asNestedRecord.wire.total_size);
          baseFor = () => `event->${nested.name}`;
          // leaves come from the nested record's own fields
          const leaves = flattenRecord(asNestedRecord, "", "");
          leaves.forEach((leaf) => {
            const guard = `event->tag == ${vi}`;
            if (leaf.kotlinType === "String") {
              cbArgs.push(`${guard} ? (jobject)make_string(env, event->${nested.name}.${leaf.cPath}_ptr, event->${nested.name}.${leaf.cPath}_len) : NULL`);
            } else if (leaf.kotlinType === "Long") {
              cbArgs.push(`box_long(env, ${guard} ? (jlong)event->${nested.name}.${leaf.cPath} : 0)`);
            } else {
              cbArgs.push(`box_int(env, ${guard} ? (jint)event->${nested.name}.${leaf.cPath} : 0)`);
            }
          });
        } else {
          for (const vf of v.fields) {
            const leaves = isPrimitive(vf.type_ref) || vf.type_ref === "string" || isEnum(vf.type_ref)
              ? [{ kotlinType: vf.type_ref === "string" ? "String" : isEnum(vf.type_ref) ? "Int" : kotlinPrimitive(vf.type_ref), cPath: vf.name }]
              : flattenRecord(recordOf(vf.type_ref), "", vf.name);
            leaves.forEach((leaf) => {
              const guard = `event->tag == ${vi}`;
              if (leaf.kotlinType === "String") {
                cbArgs.push(`${guard} ? (jobject)make_string(env, event->${leaf.cPath}_ptr, event->${leaf.cPath}_len) : NULL`);
              } else if (leaf.kotlinType === "Long") {
                cbArgs.push(`box_long(env, ${guard} ? (jlong)event->${leaf.cPath} : 0)`);
              } else {
                cbArgs.push(`box_int(env, ${guard} ? (jint)event->${leaf.cPath} : 0)`);
              }
            });
          }
        }
      });
      cp(`    (*env)->CallObjectMethod(env, ctx->fn, invoke,`);
      cp(`        ${cbArgs.join(",\n        ")});`);
      cp(`}`);
      cp(``);
      cp(`JNIEXPORT void JNICALL`);
      cp(`${jniPrefix}setListener(JNIEnv *env, jobject thiz, jlong handle, jobject listener) {`);
      cp(`    (void)thiz;`);
      cp(`    zmp_${objSnake}_set_listener((zmp_handle)handle, listener_trampoline, ctx_new(env, listener));`);
      cp(`}`);
      cp(``);
      continue;
    }
  }

  const cPath = path.join(outDir, `${objBare}Jni.generated.c`);
  await writeFile(cPath, c.join("\n") + "\n", "utf8");

  return ktPath;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const [, , manifestPath, outDir] = process.argv;
  if (!manifestPath || !outDir) {
    console.error("usage: node generate.mjs <manifest.json> <out-dir>");
    process.exit(1);
  }
  console.log(`wrote ${await generate(manifestPath, outDir)}`);
}
