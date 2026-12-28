// One entry per selectable declaration of examples/ledger/core/api.zig.
// The calls are the ones the repository runs against the compiled core:
//   Swift       examples/ledger/platforms/ios/Sample/Console/VerifyGenerated.swift
//   Kotlin      examples/ledger/platforms/android/verify/VerifyGenerated.kt
//   TypeScript  examples/ledger/platforms/web/test/generated.test.mjs
//   C           examples/ledger/core/conformance.c
export const languages = [
  { id: 'swift', label: 'Swift', from: 'generated' },
  { id: 'kotlin', label: 'Kotlin', from: 'generated' },
  { id: 'typescript', label: 'TypeScript', from: 'generated' },
  { id: 'c', label: 'C', from: 'written by hand' },
] as const;

type Language = (typeof languages)[number]['id'];

export interface Declaration {
  id: string;
  /** The Zig source, exactly as it is highlighted in the panel. */
  zig: string;
  note: string;
  calls: Record<Language, string>;
}

export const declarations: Declaration[] = [
  {
    id: 'errors',
    zig: 'pub const LedgerError = error{\n    UnknownPerson,\n    CurrencyMismatch,\n    InsufficientFunds,\n    AlreadySettled,\n};',
    note: 'An error set becomes the error type each language already has. Every case keeps its name.',
    calls: {
      swift: 'catch LedgerError.unknownPerson { … }',
      kotlin: 'catch (e: LedgerError.UnknownPerson) { … }',
      typescript: 'if (err.code === "unknown-person") { … }',
      c: 'if (err == ZMP_LEDGER_ERR_UNKNOWN_PERSON) { … }',
    },
  },
  {
    id: 'expense',
    zig: '    pub fn addExpense(self: *Self, paid_by: Person,\n        amount: Money, split_among: []const Person,\n    ) LedgerError!void',
    note: 'Structs with only fields are copied across. A slice becomes the array type of the language.',
    calls: {
      swift: 'try ledger.addExpense(\n  paidBy: alice,\n  amount: Money(cents: 100, currency: .usd),\n  splitAmong: [alice, bob])',
      kotlin: 'ledger.addExpense(\n  alice, Money(100, Currency.USD),\n  listOf(alice, bob))',
      typescript: 'await ledger.addExpense(\n  alice, { cents: 100n, currency: "usd" },\n  [alice, bob]);',
      c: 'err = zmp_ledger_add_expense(\n  handle, &alice, &amount, split, 2);',
    },
  },
  {
    id: 'balance',
    zig: '    pub fn balanceOf(self: *Self, person: Person,\n    ) LedgerError!Money',
    note: 'A returned struct arrives as a native value. The error half of the return type is thrown.',
    calls: {
      swift: 'let balance = try ledger.balanceOf(person: alice)',
      kotlin: 'val balance = ledger.balanceOf(alice)',
      typescript: 'const balance = await ledger.balanceOf(alice);',
      c: 'err = zmp_ledger_balance_of(\n  handle, &alice, &balance);',
    },
  },
  {
    id: 'settle',
    zig: '    pub fn settle(self: *Self, loop: *zmp.EventLoop,\n        guard: ?zmp.Guard,\n    ) *zmp.Future(LedgerError!Receipt)',
    note: 'A Future is awaited the way each language awaits. The loop and the guard stay on the Zig side.',
    calls: {
      swift: 'let receipt = try await ledger.settle()',
      kotlin: 'val receipt = ledger.settle()  // suspend fun',
      typescript: 'const receipt = await ledger.settle();',
      c: 'zmp_ledger_settle(handle, on_settle_done, NULL);',
    },
  },
  {
    id: 'sync',
    zig: '    pub fn onSync(self: *Self,\n        listener: zmp.Callback(SyncEvent),\n    ) void',
    note: 'A Callback takes a closure. The binding turns it into a C function pointer and a context.',
    calls: {
      swift: 'ledger.onSync { event in … }',
      kotlin: 'ledger.onSync { event -> … }',
      typescript: 'await ledger.onSync((event) => { … });',
      c: 'zmp_ledger_set_listener(\n  handle, on_sync_event, NULL);',
    },
  },
];
