#!/usr/bin/env node
// The Swift generator (§5.1): reads zmp.abi.json and emits a complete
// Swift binding — records as structs, error sets as `Error` enums, the
// object as a final class wrapping one handle, and REAL marshaling
// bodies: withZmpBytes/withZmpValue borrowed-scope nesting, an inline
// @convention(c) completion trampoline for async methods, a ListenerBox
// trampoline for callback registration. The emitted binding is compiled
// AND RUN on this Linux host by `zig build swift-generated-test`
// (Sample/Console/VerifyGenerated.swift — the same assertion sequence
// the hand-written binding passes under `swift-test`), so unlike this
// generator's stub-bodied v0, the marshaling is verified by execution,
// not read-and-hoped.
//
// It emits three files, mirroring the hand-written binding's own split:
//   Marshal.generated.swift  per-record/enum/union wire marshaling
//   Runtime.generated.swift  the event-loop pump (object-agnostic template)
//   <Obj>.generated.swift    the class: init/deinit/methods/boxes
//
// The generated binding coexists with the hand-written one (the gen-ts
// precedent: ledger.ts next to ledger.generated.ts) rather than replacing
// it. Parameter LABELS are no longer the gap — genabi source-scans the
// api module for real names, so this emits addExpense(paidBy:amount:
// splitAmong:) — the residual is hand-tuned ergonomics the manifest
// cannot express: Receipt.settledAt as a Date, and argument labels
// re-worded away from the parameter name (`balance(of: person)`).
//
// Everything with a `wire` block in the manifest (offsets, enum values,
// list element sizes) is data-driven. What rests on genabi's C-emission
// conventions instead is ASSERTED here and documented at the use site:
//   - C names: zmp_<snake(bare)> for records/enums, ZMP_<SNAKE>_<CASE>
//     for enum constants, ZMP_<SNAKE-minus-Error>_OK/_ERR_<CASE> for
//     error codes, zmp_<obj>_<snake(method)> for exports;
//   - string fields cross as <name>_ptr/<name>_len; records by const
//     pointer; lists as (ptr, len); record returns as a trailing out
//     pointer; the one callback registration maps to _set_listener.
//
// It uses the HOST-derived manifest (zig build bindings), which is
// correct here because every Apple target ZMP supports is 64-bit — the
// same pointer width as the Linux host genabi runs on. If that stops
// being true (a 32-bit Apple target), this generator needs the same
// wasm32-style per-target manifest gen-ts required.
//
// Usage: node tools/gen-swift/generate.mjs <manifest.json> <out-dir>
import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { loadManifest, isPrimitive } from "../gen-common/model.mjs";

function swiftPrimitive(typeRef) {
  switch (typeRef) {
    case "void": return "Void";
    case "bool": return "Bool";
    case "string": return "String";
    case "i8": return "Int8"; case "u8": return "UInt8";
    case "i16": return "Int16"; case "u16": return "UInt16";
    case "i32": return "Int32"; case "u32": return "UInt32";
    case "i64": return "Int64"; case "u64": return "UInt64";
    case "f64": return "Double";
    default: return "Int32";
  }
}

function pascalToCamel(name) {
  return name.charAt(0).toLowerCase() + name.slice(1);
}
function snakeToCamel(name) {
  return name.replace(/_([a-z])/g, (_, c) => c.toUpperCase());
}

// Manifest param names are raw snake_case Zig identifiers (source-scanned
// by genabi — the extraction gen-swift's old header said labeled params
// were blocked on). Camelize, then defuse Swift keywords with backticks
// and generator-emitted locals with a trailing underscore (a backticked
// name can't safely grow the `_ptr`/`_len` scope-variable suffixes, so
// locals-collisions rename instead of escape).
const SWIFT_KEYWORDS = new Set([
  "default", "in", "for", "repeat", "where", "as", "is", "init", "self",
  "class", "enum", "func", "var", "let", "return", "switch", "case",
  "break", "continue", "defer", "guard", "if", "else", "while", "do",
  "try", "catch", "throw", "throws", "static", "struct", "protocol",
  "extension", "import", "operator", "nil", "true", "false",
]);
const SWIFT_LOCALS = new Set(["handle", "out", "code", "box", "completion", "continuation"]);
// The bare (unescaped) camel name — the stem `_ptr`/`_len` locals derive from.
function swiftParamStem(p) {
  const camel = snakeToCamel(p.name);
  return SWIFT_LOCALS.has(camel) ? `${camel}_` : camel;
}
// The surface spelling: the stem, backticked when it collides with a keyword.
function swiftParamName(p) {
  const stem = swiftParamStem(p);
  return SWIFT_KEYWORDS.has(stem) ? `\`${stem}\`` : stem;
}
function toSnake(camelOrPascal) {
  return camelOrPascal.replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase();
}

/** C type name convention: zmp_<snake(bare)> — asserted against genabi's
 * emitted zmp_abi.h by the compile of the generated output itself. */
function cTypeName(bare) {
  return `zmp_${toSnake(bare)}`;
}
/** C enum constant convention: ZMP_<SNAKE(bare)>_<CASE>. */
function cEnumConst(bare, valueName) {
  return `ZMP_${toSnake(bare).toUpperCase()}_${valueName.toUpperCase()}`;
}
/** C error-code constant convention: the error set drops its trailing
 * "Error" (zmp_ledger_error's constants are ZMP_LEDGER_*, not
 * ZMP_LEDGER_ERROR_*), then ok -> _OK and everything else -> _ERR_<CASE>. */
function cErrorConst(errBare, valueName) {
  const stem = toSnake(errBare.replace(/Error$/, "")).toUpperCase();
  return valueName === "ok" ? `ZMP_${stem}_OK` : `ZMP_${stem}_ERR_${valueName.toUpperCase()}`;
}

function swiftParamType(m, field) {
  const t = isPrimitive(field.type_ref) ? swiftPrimitive(field.type_ref) : m.bareName(field.type_ref);
  return field.is_list ? `[${t}]` : t;
}

export async function generate(manifestPath, outDir) {
  const m = await loadManifest(manifestPath);
  await mkdir(outDir, { recursive: true });

  const obj = m.object();
  const objBare = m.bareName(obj.name);
  const objSnake = toSnake(objBare);
  const moduleName = `${objBare}Core`;

  // The C-checkable error set is the one with wire values (LedgerError);
  // constructor-only error sets (LedgerInitError) have wire: null because
  // the C init returns the object's main error enum. Assert exactly one.
  const wireErrors = m.errorSets().filter((e) => e.wire);
  if (wireErrors.length !== 1) {
    throw new Error(`expected exactly one error set with wire values, found ${wireErrors.length}`);
  }
  const errSet = wireErrors[0];
  const errBare = m.bareName(errSet.name);
  const errC = cTypeName(errBare);
  const errOk = cErrorConst(errBare, "ok");
  // wire.values[0] is "ok"; values[1..] pair with cases[0..] in order.
  const errValues = errSet.wire.values.filter((v) => v.name !== "ok");
  if (errValues.length !== errSet.cases.length) {
    throw new Error(`error set ${errBare}: ${errValues.length} wire values vs ${errSet.cases.length} cases`);
  }

  const callbackMethods = obj.methods.filter((mm) => mm.is_callback_registration);
  if (callbackMethods.length > 1) {
    // The _set_listener symbol convention only holds for one; genabi
    // itself emits exactly one listener slot per object today.
    throw new Error(`expected at most one callback-registration method, found ${callbackMethods.length}`);
  }
  const cbMethod = callbackMethods[0] ?? null;

  // Which records cross as list parameters (each needs an array builder).
  const listRecordBares = new Set();
  const allCalls = [obj.constructor, ...obj.methods].filter(Boolean);
  for (const call of allCalls) {
    for (const p of call.params ?? []) {
      if (p.is_list && !isPrimitive(p.type_ref)) listRecordBares.add(m.bareName(p.type_ref));
    }
  }

  const header = (what) => [
    `// GENERATED by tools/gen-swift/generate.mjs from ${m.source} (via zmp.abi.json).`,
    `// Do not edit by hand — re-run \`./tools/zmp gen swift\` and diff instead.`,
    `// ${what}`,
    `import ${moduleName}`,
    `import Foundation`,
    ``,
  ];

  // ---- Marshal.generated.swift -------------------------------------------

  const mar = [];
  mar.push(...header("Wire marshaling: borrowed (ptr, len) strings, record scopes, enum/union decode."));

  mar.push(
    `/// Decodes a borrowed (pointer, length) pair into an owned String —`,
    `/// every string arriving in a callback points into memory the core owns`,
    `/// for that callback only, so copy-on-decode is the rule. Also the one`,
    `/// place the null-pointer case is handled (a zero-length error-path id).`,
    `@inline(__always)`,
    `func zmpString(_ ptr: UnsafePointer<UInt8>?, _ len: Int) -> String {`,
    `    guard let ptr, len > 0 else { return "" }`,
    `    return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)`,
    `}`,
    ``,
    `extension String {`,
    `    /// Non-optional pointer on purpose: the Zig side slices ptr[0..len],`,
    `    /// so nil is never valid — and withUTF8 yields a nil baseAddress for`,
    `    /// the empty string, handled here once with a dummy one-byte buffer.`,
    `    func withZmpBytes<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {`,
    `        var copy = self`,
    `        return copy.withUTF8 { buf in`,
    `            if let base = buf.baseAddress {`,
    `                return body(base, buf.count)`,
    `            }`,
    `            var zero: UInt8 = 0`,
    `            return withUnsafePointer(to: &zero) { body($0, 0) }`,
    `        }`,
    `    }`,
    `}`,
    ``,
  );

  for (const e of m.enums()) {
    const bare = m.bareName(e.name);
    const cName = cTypeName(bare);
    mar.push(`extension ${bare} {`);
    mar.push(`    var zmpValue: ${cName} {`);
    mar.push(`        switch self {`);
    for (const v of e.wire.values) {
      mar.push(`        case .${snakeToCamel(v.name)}: return ${cEnumConst(bare, v.name)}`);
    }
    mar.push(`        }`);
    mar.push(`    }`);
    mar.push(`    init(from raw: ${cName}) {`);
    mar.push(`        switch raw {`);
    // All but the first value get explicit cases; the first is the default
    // arm (an imported C enum is a RawRepresentable struct, so Swift
    // requires a default even over a closed value set).
    for (const v of e.wire.values.slice(1)) {
      mar.push(`        case ${cEnumConst(bare, v.name)}: self = .${snakeToCamel(v.name)}`);
    }
    mar.push(`        default: self = .${snakeToCamel(e.wire.values[0].name)}`);
    mar.push(`        }`);
    mar.push(`    }`);
    mar.push(`}`);
    mar.push(``);
  }

  // Per-record: withZmpValue (Swift value -> borrowed C struct pointer,
  // string/record fields via nested scopes so every borrow stays open
  // across the body) and init(from raw:) (C struct -> owned Swift value).
  for (const rec of m.records()) {
    const bare = m.bareName(rec.name);
    const cName = cTypeName(bare);
    const wireByName = new Map(rec.wire.fields.map((f) => [f.name, f]));

    mar.push(`extension ${bare} {`);
    mar.push(`    /// Borrowed pointer, valid only for the duration of the call —`);
    mar.push(`    /// records cross by const pointer, never by value (struct-by-value`);
    mar.push(`    /// lowering differs across C ABIs; see zmp_handle's comment in the`);
    mar.push(`    /// generated header).`);
    mar.push(`    func withZmpValue<R>(_ body: (UnsafePointer<${cName}>) -> R) -> R {`);

    // Open one scope per string/record field, then build the raw struct
    // with every wire field in declaration order.
    const scopes = []; // lines opening scopes
    const initArgs = []; // "label: expr" per wire field, in wire order
    let indent = "        ";
    for (const f of rec.fields) {
      const fieldCamel = snakeToCamel(f.name);
      if (f.type_ref === "string") {
        if (!wireByName.has(`${f.name}_ptr`) || !wireByName.has(`${f.name}_len`)) {
          throw new Error(`record ${bare}: expected wire fields ${f.name}_ptr/${f.name}_len`);
        }
        scopes.push(`${indent}${fieldCamel}.withZmpBytes { ${f.name}_ptr, ${f.name}_len in`);
        indent += "    ";
        initArgs.push(`${f.name}_ptr: ${f.name}_ptr`, `${f.name}_len: ${f.name}_len`);
      } else if (isPrimitive(f.type_ref)) {
        initArgs.push(`${f.name}: ${fieldCamel}`);
      } else if (m.enums().some((e) => m.bareName(e.name) === m.bareName(f.type_ref))) {
        initArgs.push(`${f.name}: ${fieldCamel}.zmpValue`);
      } else {
        // nested record: open its own scope and copy the pointee — the
        // nested record's borrows stay live because this scope is open.
        scopes.push(`${indent}${fieldCamel}.withZmpValue { ${f.name}_raw in`);
        indent += "    ";
        initArgs.push(`${f.name}: ${f.name}_raw.pointee`);
      }
    }
    mar.push(...scopes);
    mar.push(`${indent}var raw = ${cName}(${initArgs.join(", ")})`);
    mar.push(`${indent}return withUnsafePointer(to: &raw) { body($0) }`);
    for (let i = scopes.length - 1; i >= 0; i--) {
      indent = indent.slice(0, -4);
      mar.push(`${indent}}`);
    }
    mar.push(`    }`);

    // init(from raw:)
    const decodeArgs = rec.fields.map((f) => {
      const fieldCamel = snakeToCamel(f.name);
      if (f.type_ref === "string") return `${fieldCamel}: zmpString(raw.${f.name}_ptr, raw.${f.name}_len)`;
      if (isPrimitive(f.type_ref)) return `${fieldCamel}: raw.${f.name}`;
      const nb = m.bareName(f.type_ref);
      return `${fieldCamel}: ${nb}(from: raw.${f.name})`;
    });
    mar.push(`    init(from raw: ${cName}) {`);
    mar.push(`        self.init(${decodeArgs.join(", ")})`);
    mar.push(`    }`);
    mar.push(`}`);
    mar.push(``);
  }

  // Tagged unions: decode-only (they only cross core -> host). Same
  // variant->wire matching rule as gen-ts's readSyncEvent: a variant whose
  // fields exactly match some record's own fields was flattened by genabi
  // and lives in ONE nested wire field (found by size); otherwise each
  // variant field reads its own top-level wire field by name.
  for (const tu of m.taggedUnions()) {
    const bare = m.bareName(tu.name);
    const cName = cTypeName(bare);
    const wireByName = new Map(tu.wire.fields.map((f) => [f.name, f]));

    mar.push(`extension ${bare} {`);
    mar.push(`    /// Decoded eagerly, everything copied: raw and every pointer inside`);
    mar.push(`    /// it are stack-lived in the core's callback bridge.`);
    mar.push(`    init(from raw: ${cName}) {`);
    mar.push(`        switch raw.tag {`);
    tu.variants.forEach((variant, i) => {
      const caseName = snakeToCamel(variant.name);
      const asNestedRecord = m.records().find((r) =>
        r.fields.length === variant.fields.length &&
        r.fields.every((rf, idx) => rf.name === variant.fields[idx].name));
      const isLast = i === tu.variants.length - 1;
      // The tag TYPE is zmp_<union>_tag but its constants carry the bare
      // union prefix: ZMP_SYNC_EVENT_EXPENSE_ADDED, no _TAG_ infix.
      const tagConst = cEnumConst(bare, variant.name);
      const arm = isLast ? `        default:` : `        case ${tagConst}:`;
      if (asNestedRecord && !variant.fields.every((vf) => wireByName.has(vf.name))) {
        const recBare = m.bareName(asNestedRecord.name);
        const nestedWireField = tu.wire.fields.find((f) => f.size === asNestedRecord.wire.total_size);
        if (!nestedWireField) throw new Error(`tagged union ${bare}: no wire field nests ${recBare}`);
        const assigns = variant.fields.map((vf) => `${snakeToCamel(vf.name)}: r.${snakeToCamel(vf.name)}`).join(", ");
        mar.push(arm);
        mar.push(`            let r = ${recBare}(from: raw.${nestedWireField.name})`);
        mar.push(`            self = .${caseName}(${assigns})`);
      } else {
        const assigns = variant.fields.map((vf) => {
          const wf = wireByName.get(vf.name);
          if (!wf) throw new Error(`tagged union ${bare}: no wire field for variant field ${vf.name}`);
          if (vf.type_ref === "string") return `${snakeToCamel(vf.name)}: zmpString(raw.${vf.name}_ptr, raw.${vf.name}_len)`;
          if (isPrimitive(vf.type_ref)) return `${snakeToCamel(vf.name)}: raw.${vf.name}`;
          return `${snakeToCamel(vf.name)}: ${m.bareName(vf.type_ref)}(from: raw.${vf.name})`;
        }).join(", ");
        mar.push(arm);
        mar.push(`            self = .${caseName}(${assigns})`);
      }
    });
    mar.push(`        }`);
    mar.push(`    }`);
    mar.push(`}`);
    mar.push(``);
  }

  // Array builders for list-of-record parameters. The recursion is
  // load-bearing: each element's borrows are only valid inside its own
  // withZmpValue scope, so all N scopes must still be open when the
  // assembled array crosses the boundary.
  for (const recBare of listRecordBares) {
    const cName = cTypeName(recBare);
    mar.push(
      `func withZmp${recBare}Array<R>(_ items: [${recBare}], _ body: (UnsafePointer<${cName}>, Int) -> R) -> R {`,
      `    var raw: [${cName}] = []`,
      `    raw.reserveCapacity(items.count)`,
      `    func fill(_ index: Int) -> R {`,
      `        if index == items.count {`,
      `            return raw.withUnsafeBufferPointer { buf in`,
      `                if let base = buf.baseAddress {`,
      `                    return body(base, buf.count)`,
      `                }`,
      `                // empty list: same non-null rule as withZmpBytes`,
      `                var empty = ${cName}()`,
      `                return withUnsafePointer(to: &empty) { body($0, 0) }`,
      `            }`,
      `        }`,
      `        return items[index].withZmpValue { valuePtr in`,
      `            raw.append(valuePtr.pointee)`,
      `            return fill(index + 1)`,
      `        }`,
      `    }`,
      `    return fill(0)`,
      `}`,
      ``,
    );
  }

  // Error-code bridge.
  mar.push(`extension ${errBare} {`);
  mar.push(`    static func check(_ code: ${errC}) throws {`);
  mar.push(`        if code != ${errOk} { throw from(code) }`);
  mar.push(`    }`);
  mar.push(`    static func from(_ code: ${errC}) -> ${errBare} {`);
  mar.push(`        switch code {`);
  errValues.forEach((v, i) => {
    mar.push(`        case ${cErrorConst(errBare, v.name)}: return .${pascalToCamel(errSet.cases[i].name)}`);
  });
  mar.push(`        // truncatingIfNeeded: Clang imports a C enum's rawValue as`);
  mar.push(`        // UInt32 on some platforms and Int32 on others.`);
  mar.push(`        default: return .unexpected(code: Int32(truncatingIfNeeded: code.rawValue))`);
  mar.push(`        }`);
  mar.push(`    }`);
  mar.push(`}`);

  await writeFile(path.join(outDir, "Marshal.generated.swift"), mar.join("\n") + "\n", "utf8");

  // ---- Runtime.generated.swift --------------------------------------------
  // A static template modulo the class name: the pump is object-agnostic
  // (zmp_run_event_loop is one process-global export). Semantics copied
  // from the hand-written Runtime.swift, comments included — see that file
  // for the full why (app-owned lifecycle, main-queue default, pumpOnce
  // for deterministic tests).

  const rt = [];
  rt.push(...header("The event-loop pump. App-owned lifecycle; see the hand-written Runtime.swift for the full rationale."));
  rt.push(`import Dispatch`);
  rt.push(``);
  rt.push(
    `public final class ${objBare}Runtime {`,
    `    public static let shared = ${objBare}Runtime()`,
    ``,
    `    private let lock = NSLock()`,
    `    private var timer: DispatchSourceTimer?`,
    ``,
    `    private init() {}`,
    ``,
    `    public var isRunning: Bool {`,
    `        lock.lock()`,
    `        defer { lock.unlock() }`,
    `        return timer != nil`,
    `    }`,
    ``,
    `    /// Starts draining the zmp event loop on \`queue\` (default: main, so`,
    `    /// completions arrive where UI code can act on them directly).`,
    `    public func start(on queue: DispatchQueue = .main,`,
    `                      every interval: DispatchTimeInterval = .milliseconds(50)) {`,
    `        lock.lock()`,
    `        defer { lock.unlock() }`,
    `        guard timer == nil else { return }`,
    `        let source = DispatchSource.makeTimerSource(queue: queue)`,
    `        source.schedule(deadline: .now() + interval, repeating: interval)`,
    `        source.setEventHandler { zmp_run_event_loop() }`,
    `        source.resume()`,
    `        timer = source`,
    `    }`,
    ``,
    `    public func stop() {`,
    `        lock.lock()`,
    `        defer { lock.unlock() }`,
    `        timer?.cancel()`,
    `        timer = nil`,
    `    }`,
    ``,
    `    /// One explicit drain — what a test uses instead of a timer so`,
    `    /// completion timing is observable rather than racy.`,
    `    public static func pumpOnce() {`,
    `        zmp_run_event_loop()`,
    `    }`,
    ``,
    `    static func warnIfNotPumping() {`,
    `        guard !shared.isRunning else { return }`,
    `        warnOnce`,
    `    }`,
    ``,
    `    private static let warnOnce: Void = {`,
    `        FileHandle.standardError.write(Data("""`,
    `            zmp warning: an async completion was awaited with no pump running. \\`,
    `            It only fires from inside zmp_run_event_loop(); call \\`,
    `            ${objBare}Runtime.shared.start() (app) or ${objBare}Runtime.pumpOnce() \\`,
    `            (test) or this will never resume.`,
    ``,
    `            """.utf8))`,
    `    }()`,
    `}`,
  );
  await writeFile(path.join(outDir, "Runtime.generated.swift"), rt.join("\n") + "\n", "utf8");

  // ---- <Obj>.generated.swift ------------------------------------------------

  const lines = [];
  lines.push(...header("Types + the object class, with real generated marshaling bodies."));
  const push = (...items) => { if (items.length === 0) { lines.push(""); return; } lines.push(...items); };

  for (const rec of m.records()) {
    const bare = m.bareName(rec.name);
    push(`public struct ${bare}: Sendable, Equatable {`);
    for (const f of rec.fields) {
      push(`  public var ${snakeToCamel(f.name)}: ${swiftParamType(m, f)}`);
    }
    const initParams = rec.fields.map((f) => `${snakeToCamel(f.name)}: ${swiftParamType(m, f)}`).join(", ");
    push(`  public init(${initParams}) {`);
    for (const f of rec.fields) push(`    self.${snakeToCamel(f.name)} = ${snakeToCamel(f.name)}`);
    push(`  }`);
    push(`}`);
    push();
  }

  for (const e of m.enums()) {
    const bare = m.bareName(e.name);
    push(`public enum ${bare}: Sendable {`);
    for (const c of e.cases) push(`  case ${pascalToCamel(c.name)}`);
    push(`}`);
    push();
  }

  for (const es of m.errorSets()) {
    const bare = m.bareName(es.name);
    push(`/// Exhaustive by construction — regenerated the moment ${bare} changes in api.zig.`);
    push(`public enum ${bare}: Error, Sendable {`);
    for (const c of es.cases) push(`  case ${pascalToCamel(c.name)}`);
    push(`  case unexpected(code: Int32)`);
    push(`}`);
    push();
  }

  for (const tu of m.taggedUnions()) {
    const bare = m.bareName(tu.name);
    push(`public enum ${bare}: Sendable {`);
    for (const v of tu.variants) {
      const params = v.fields.map((f) => `${snakeToCamel(f.name)}: ${swiftParamType(m, f)}`).join(", ");
      push(`  case ${snakeToCamel(v.name)}(${params})`);
    }
    push(`}`);
    push();
  }

  // Emits one method/constructor body: nested borrow scopes for every
  // string/record/list param, error code carried OUT of the scopes (they
  // are non-throwing closures), then checked; record returns via a
  // trailing out pointer.
  function emitCall(call, cFnName, extraTrailingArgs, indent, resultVar, leadingArgs = ["handle"]) {
    const bodyLines = [];
    const argExprs = [...leadingArgs];
    const scopes = [];
    let ind = indent;
    call.params.forEach((p, i) => {
      // Scope locals (`_ptr`/`_len`) derive from the unescaped stem so
      // they stay valid identifiers even when the surface name needed a
      // keyword backtick.
      const argName = swiftParamStem(p);
      if (p.is_list) {
        const recBare = m.bareName(p.type_ref);
        scopes.push(`${ind}withZmp${recBare}Array(${argName}) { ${argName}_ptr, ${argName}_len in`);
        ind += "    ";
        argExprs.push(`${argName}_ptr`, `${argName}_len`);
      } else if (p.type_ref === "string") {
        scopes.push(`${ind}${argName}.withZmpBytes { ${argName}_ptr, ${argName}_len in`);
        ind += "    ";
        argExprs.push(`${argName}_ptr`, `${argName}_len`);
      } else if (isPrimitive(p.type_ref)) {
        argExprs.push(argName);
      } else if (m.enums().some((e) => m.bareName(e.name) === m.bareName(p.type_ref))) {
        argExprs.push(`${argName}.zmpValue`);
      } else {
        scopes.push(`${ind}${argName}.withZmpValue { ${argName}_ptr in`);
        ind += "    ";
        argExprs.push(`${argName}_ptr`);
      }
    });
    argExprs.push(...extraTrailingArgs);
    const callExpr = `${cFnName}(${argExprs.join(", ")})`;
    if (scopes.length === 0) {
      bodyLines.push(`${indent}let ${resultVar} = ${callExpr}`);
    } else {
      // The outermost scope opener carries the `let code =` assignment;
      // the error code travels OUT of the (non-throwing) closures.
      bodyLines.push(`${indent}let ${resultVar} = ` + scopes[0].trim());
      for (const s of scopes.slice(1)) bodyLines.push(s);
      bodyLines.push(`${ind}${callExpr}`);
      for (let i = scopes.length - 1; i >= 0; i--) {
        ind = ind.slice(0, -4);
        bodyLines.push(`${ind}}`);
      }
    }
    return bodyLines;
  }

  const bare = objBare;
  push(`/// \`${bare}\` wraps one zmp_handle. Calls are serialized per-object by`);
  push(`/// the runtime, so this type is safely Sendable without app locking.`);
  push(`public final class ${bare}: @unchecked Sendable {`);
  push(`  private var handle: zmp_handle`);
  if (cbMethod) push(`  private let box: ListenerBox`);
  push();

  if (obj.constructor) {
    const c = obj.constructor;
    const params = c.params.map((p) => `${swiftParamName(p)}: ${swiftParamType(m, p)}`).join(", ");
    push(`  /// The C init returns the object's main error enum (${errC}) even`);
    push(`  /// though the Zig constructor's own error set is narrower — checked`);
    push(`  /// against ${errBare} accordingly.`);
    push(`  public init(${params}) throws {`);
    push(`    var out = zmp_handle()`);
    // the constructor creates the handle: no leading handle argument
    push(...emitCall(c, `zmp_${objSnake}_init`, ["&out"], "    ", "code", []));
    push(`    try ${errBare}.check(code)`);
    push(`    self.handle = out`);
    if (cbMethod) push(`    self.box = ListenerBox()`);
    push(`  }`);
    push();
  }
  push(`  deinit { zmp_${objSnake}_release(handle) }`);
  push();

  for (const method of obj.methods) {
    const swiftName = pascalToCamel(method.name);
    const cFnName = method.is_callback_registration
      ? `zmp_${objSnake}_set_listener`
      : `zmp_${objSnake}_${toSnake(method.name)}`;

    if (method.is_callback_registration) {
      const eventBare = m.bareName(method.callback_event_type);
      push(`  /// The listener fires synchronously, inside the call that caused the`);
      push(`  /// event, while the core holds this handle's lock — record/publish`);
      push(`  /// only; calling back into this handle from inside it deadlocks.`);
      push(`  public func ${swiftName}(_ listener: @escaping (${eventBare}) -> Void) {`);
      push(`    box.listener = listener`);
      push(`    // No-capture closure literal: Swift converts it to the imported C`);
      push(`    // function-pointer type without naming the typedef.`);
      push(`    ${cFnName}(handle, { eventPtr, ctxPtr in`);
      push(`      let box = Unmanaged<ListenerBox>.fromOpaque(ctxPtr!).takeUnretainedValue()`);
      push(`      box.listener?(${eventBare}(from: eventPtr!.pointee))`);
      push(`    }, Unmanaged.passUnretained(box).toOpaque())`);
      push(`  }`);
      push();
      continue;
    }

    const returnsRecord = method.return_type !== "void" && !isPrimitive(method.return_type);
    const retBare = returnsRecord ? m.bareName(method.return_type) : null;
    const paramList = method.params.map((p) => `${swiftParamName(p)}: ${swiftParamType(m, p)}`).join(", ");

    if (method.is_async) {
      // Callback form first: the raw 1:1 mapping of the C export, with a
      // retained box round-tripped through ctx.
      push(`  /// Returns immediately; \`completion\` fires later from inside`);
      push(`  /// zmp_run_event_loop() — something must be pumping (see`);
      push(`  /// ${objBare}Runtime), and it runs while the core still holds this`);
      push(`  /// handle's lock: resume or publish only.`);
      push(`  public func ${swiftName}(${paramList ? paramList + ", " : ""}completion: @escaping (Result<${retBare}, Error>) -> Void) {`);
      push(`    let box = CompletionBox<${retBare}>(completion)`);
      // Async C exports take (handle, params..., on_done, ctx) and return
      // void; today's only async method has no params beyond the handle.
      const preArgs = method.params.map((pp) => swiftParamStem(pp));
      if (method.params.some((p) => !isPrimitive(p.type_ref) || p.type_ref === "string" || p.is_list)) {
        throw new Error(`async method ${method.name}: non-primitive params not yet supported by gen-swift (nothing in the manifest exercises this)`);
      }
      push(`    ${cFnName}(${["handle", ...preArgs].join(", ")}, { errCode, outPtr, ctxPtr in`);
      push(`      let box = Unmanaged<CompletionBox<${retBare}>>.fromOpaque(ctxPtr!).takeRetainedValue()`);
      push(`      if errCode == ${errOk}, let outPtr {`);
      push(`        box.completion(.success(${retBare}(from: outPtr.pointee)))`);
      push(`      } else {`);
      push(`        box.completion(.failure(${errBare}.from(errCode)))`);
      push(`      }`);
      push(`    }, Unmanaged.passRetained(box).toOpaque())`);
      push(`  }`);
      push();
      // async/await form over the callback form.
      push(`  /// REQUIRES a running pump (${objBare}Runtime.shared.start()).`);
      push(`  public func ${swiftName}(${paramList}) async throws -> ${retBare} {`);
      push(`    ${objBare}Runtime.warnIfNotPumping()`);
      const passthrough = method.params.length
        ? `${swiftName}(${method.params.map((pp) => `${swiftParamName(pp)}: ${swiftParamStem(pp)}`).join(", ")}) { continuation.resume(with: $0) }`
        : `${swiftName} { continuation.resume(with: $0) }`;
      push(`    return try await withCheckedThrowingContinuation { continuation in`);
      push(`      ${passthrough}`);
      push(`    }`);
      push(`  }`);
      push();
      continue;
    }

    const sig = [`  public func ${swiftName}(${paramList})`];
    if (method.throws) sig.push("throws");
    if (returnsRecord) sig.push(`-> ${retBare}`);
    push(sig.join(" ") + " {");
    if (returnsRecord) push(`    var out = ${cTypeName(retBare)}()`);
    push(...emitCall(method, cFnName, returnsRecord ? ["&out"] : [], "    ", "code"));
    if (method.throws) push(`    try ${errBare}.check(code)`);
    else push(`    _ = code`);
    if (returnsRecord) push(`    return ${retBare}(from: out)`);
    push(`  }`);
    push();
  }
  push(`}`);
  push();

  // The boxes: plain closures, not continuations, so the callback form is
  // directly usable (and testable without a pump).
  if (cbMethod) {
    const eventBare = m.bareName(cbMethod.callback_event_type);
    push(`private final class ListenerBox {`);
    push(`  var listener: ((${eventBare}) -> Void)?`);
    push(`}`);
    push();
  }
  if (obj.methods.some((mm) => mm.is_async)) {
    push(`private final class CompletionBox<T> {`);
    push(`  let completion: (Result<T, Error>) -> Void`);
    push(`  init(_ completion: @escaping (Result<T, Error>) -> Void) { self.completion = completion }`);
    push(`}`);
  }

  const outPath = path.join(outDir, `${objBare}.generated.swift`);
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
