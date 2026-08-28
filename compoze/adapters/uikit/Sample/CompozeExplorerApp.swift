// ILLUSTRATIVE — not compiled by any step in this repo (needs the Apple
// SDK; parse-checked only, `zig build compoze-swift-sample`). Same
// CompozeHostView as CompozeCounterApp.swift, linked instead against
// libcompoze_explorer_pic.a (compoze/explorer/app.zig) — screen-for-
// screen the same demo as the GTK4 explorer host
// (compoze/explorer/host_gtk/main.c) and the wasm explorer.html page.
// See CompozeCounterApp.swift's comment: which app runs is a link-time
// decision, not a source difference.

import SwiftUI

@main
struct CompozeExplorerApp: App {
    var body: some Scene {
        WindowGroup {
            CompozeHostView()
                .ignoresSafeArea(.keyboard)
        }
    }
}
