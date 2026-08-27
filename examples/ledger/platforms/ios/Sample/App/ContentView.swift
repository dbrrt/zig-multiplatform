// ILLUSTRATIVE — not compiled by any step in this repo (needs the Apple
// SDK). Screen-for-screen the same demo as the Linux GTK4 shell in
// examples/ledger/platforms/linux-gtk/main.c, so the two hosts can be
// read side by side: same core, same ABI, same five panes.

import SwiftUI

struct ContentView: View {
    @ObservedObject var model: LedgerViewModel

    var body: some View {
        NavigationStack {
            Form {
                peopleSection
                expenseSection
                balancesSection
                settlementSection
                activitySection
            }
            .navigationTitle("ZMP Ledger")
        }
    }

    private var peopleSection: some View {
        Section("People") {
            ForEach(model.people, id: \.id) { person in
                Text(person.displayName)
            }
            HStack {
                TextField("Name", text: $model.nameDraft)
                    .onSubmit { model.addPerson() }
                Button("Add") { model.addPerson() }
            }
        }
    }

    private var expenseSection: some View {
        Section("Add expense") {
            Picker("Paid by", selection: $model.payerIndex) {
                ForEach(model.people.indices, id: \.self) { index in
                    Text(model.people[index].displayName).tag(index)
                }
            }
            HStack {
                TextField("Amount", text: $model.amountText)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                Picker("", selection: $model.currency) {
                    Text("USD").tag(Currency.usd)
                    Text("EUR").tag(Currency.eur)
                    Text("CHF").tag(Currency.chf)
                }
                .labelsHidden()
            }
            ForEach(model.people, id: \.id) { person in
                Toggle(person.displayName, isOn: Binding(
                    get: { model.splitSelection.contains(person.id) },
                    set: { isOn in
                        if isOn { model.splitSelection.insert(person.id) }
                        else { model.splitSelection.remove(person.id) }
                    }
                ))
            }
            Button("Add expense") { model.addExpense() }
            if !model.statusText.isEmpty {
                Text(model.statusText).foregroundStyle(.red)
            }
        }
    }

    private var balancesSection: some View {
        // Updated only from the sync-event listener's deferred refresh —
        // the UI reacts to what the core reports, not to its own taps.
        Section("Balances") {
            ForEach(model.balances, id: \.person.id) { entry in
                HStack {
                    Text(entry.person.displayName)
                    Spacer()
                    Text(LedgerViewModel.format(entry.money))
                        .monospacedDigit()
                        .foregroundStyle(entry.money.cents < 0 ? .red : .primary)
                }
            }
        }
    }

    private var settlementSection: some View {
        Section("Settlement") {
            Button("Settle") {
                Task { await model.settle() }
            }
            .disabled(model.isSettling)
            if !model.receiptText.isEmpty {
                Text(model.receiptText).font(.footnote)
            }
        }
    }

    private var activitySection: some View {
        Section("Activity (sync events)") {
            if model.logLines.isEmpty {
                Text("No events yet").foregroundStyle(.secondary)
            } else {
                ForEach(Array(model.logLines.enumerated()), id: \.offset) { entry in
                    Text(entry.element).font(.footnote.monospaced())
                }
            }
        }
    }
}
