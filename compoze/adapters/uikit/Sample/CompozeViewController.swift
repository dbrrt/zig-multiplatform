// A reusable UIKit host: owns nothing but a compoze handle, the adapter,
// and a 50 ms pump — all UI structure comes from the app's view() through
// the op stream, applied by the app-agnostic CompozeUIKit. Same shape as
// the GTK counter host's Host/activate() (../../examples/counter/
// host_gtk/main.c) and the SwiftUI ledger sample's LedgerRuntime pairing:
// the pump starts/stops with the view's visibility rather than running
// unconditionally, so a backgrounded screen spends nothing.
//
// "Reusable" within this file's own limit: CompozeHandle binds to whatever
// app the linked libcompoze_*_pic.a was built from (one binary = one app,
// per compoze/abi/root.zig) — this class doesn't know or care which, same
// as CompozeUIKit itself.
//
// NEEDS THE APPLE SDK — parse-checked only (`zig build
// compoze-swift-sample`), same status as CompozeUIKit.swift.

import UIKit
import CompozeABI

open class CompozeViewController: UIViewController {
    private let handle = CompozeHandle()
    private var adapter: CompozeUIKit?
    private var timer: Timer?

    open override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // Usual order: mount, THEN attach, so the adapter's init applies
        // the already-pending first frame (see CompozeUIKit.init).
        handle.mount()
        adapter = CompozeUIKit(handle: handle, container: view)
    }

    open override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startPump()
    }

    open override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopPump()
    }

    private func startPump() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.adapter?.pump()
        }
    }

    private func stopPump() {
        timer?.invalidate()
        timer = nil
    }

    deinit {
        stopPump()
        adapter?.detach()
    }
}
