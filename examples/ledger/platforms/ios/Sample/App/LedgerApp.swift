// ILLUSTRATIVE — not compiled by any step in this repo (needs the Apple
// SDK). See ../../README.md for the Xcode drop-in steps.

import SwiftUI

@main
struct LedgerApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: LedgerViewModel

    init() {
        // If the core can't even be constructed there is nothing to show,
        // so fail loudly rather than shipping a blank screen.
        guard let model = try? LedgerViewModel() else {
            fatalError("could not initialise the ledger core")
        }
        _model = StateObject(wrappedValue: model)

        // The app owns the pump, deliberately — see Runtime.swift. This is
        // the counterpart of the GTK shell's g_timeout_add(50, ...): on the
        // main queue, so every settle completion and sync event arrives on
        // the main thread and the view model can touch @Published state
        // directly.
        LedgerRuntime.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            // iOS suspends the app: a repeating timer there accomplishes
            // nothing and spends the app's background budget, so stop
            // pumping when we go away and resume when we come back.
            switch phase {
            case .active: LedgerRuntime.shared.start()
            case .background, .inactive: LedgerRuntime.shared.stop()
            @unknown default: break
            }
        }
    }
}
