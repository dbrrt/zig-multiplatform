// ILLUSTRATIVE — not compiled by any step in this repo (needs the Apple
// SDK; parse-checked only, `zig build compoze-swift-sample`). Screen-for-
// screen the same demo as the Linux GTK4 counter host
// (compoze/examples/counter/host_gtk/main.c) and the wasm/DOM counter
// (compoze/adapters/web/index.html): one label, one button, same core,
// same op stream — only the widget layer differs.
//
// A SwiftUI `App` wrapping a UIKit view controller, not a SwiftUI view
// tree: compoze's adapter model is "apply ops to real retained widgets"
// (compoze/README.md's first architectural choice), and UIKit is where
// that widget layer lives on iOS. SwiftUI's job here starts and ends at
// hosting the UIViewController — see ../../README.md for why
// CompozeUIKit.swift is UIKit, not SwiftUI.

import SwiftUI

struct CompozeCounterView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> CompozeViewController {
        CompozeViewController()
    }

    func updateUIViewController(_ uiViewController: CompozeViewController, context: Context) {
        // Nothing to push from SwiftUI: the view controller's own pump
        // drives every update from the compoze side.
    }
}

@main
struct CompozeCounterApp: App {
    var body: some Scene {
        WindowGroup {
            CompozeCounterView()
                .ignoresSafeArea(.keyboard)
        }
    }
}
