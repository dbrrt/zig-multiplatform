// ILLUSTRATIVE — not compiled by any step in this repo (needs the Apple
// SDK; parse-checked only, `zig build compoze-swift-sample`). Screen-for-
// screen the same demo as the Linux GTK4 counter host
// (compoze/examples/counter/host_gtk/main.c) and the wasm/DOM counter
// (compoze/adapters/web/index.html): one label, one button, same core,
// same op stream — only the widget layer differs. Which app runs is a
// link-time decision (which PIC static lib the Xcode target links), not
// a source difference — CompozeHostView (CompozeViewController.swift) is
// shared verbatim by every Sample/Compoze*App.swift entry.

import SwiftUI

@main
struct CompozeCounterApp: App {
    var body: some Scene {
        WindowGroup {
            CompozeHostView()
                .ignoresSafeArea(.keyboard)
        }
    }
}
