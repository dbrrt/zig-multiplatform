// ILLUSTRATIVE — not compiled by any step in this repo (needs the Apple
// SDK; parse-checked only, `zig build compoze-swift-sample`). Same
// CompozeHostView as CompozeCounterApp.swift, linked instead against
// libcompoze_ledger_pic.a (compoze/examples/ledger-ui/app.zig) —
// screen-for-screen the same demo as the GTK4 ledger-ui host
// (compoze/examples/ledger-ui/host_gtk/main.c) and the wasm ledger.html
// page. See CompozeCounterApp.swift's comment: which app runs is a
// link-time decision, not a source difference.

import SwiftUI

@main
struct CompozeLedgerApp: App {
    var body: some Scene {
        WindowGroup {
            CompozeHostView()
                .ignoresSafeArea(.keyboard)
        }
    }
}
