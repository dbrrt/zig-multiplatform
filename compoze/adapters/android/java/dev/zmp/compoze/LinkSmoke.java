package dev.zmp.compoze;

import java.util.List;

/**
 * A generic, app-agnostic link smoke test — the Android counterpart of
 * compoze/adapters/uikit/LinkSmoke.swift. CompozeCore.java never
 * references anything app-specific (fixed native symbol names, no
 * per-app types), so this file links and runs against WHICHEVER app's
 * {@code compoze_<name>_jni} shared library it is pointed at via the
 * {@code compoze.jni.lib} system property. build.zig runs this once per
 * app (counter, ledger-ui, explorer) — the Android-side counterpart of
 * the GTK4 adapter's three demos and the wasm/DOM adapter's three pages.
 */
public final class LinkSmoke {
    private static int failures = 0;

    private static void check(boolean condition, String message) {
        if (condition) {
            System.out.println("PASS: " + message);
        } else {
            System.out.println("FAIL: " + message);
            failures++;
        }
    }

    public static void main(String[] args) {
        CompozeCore core = new CompozeCore();
        check(core.mount(), "mount() reports ops pending on the first frame");

        List<CompozeCore.Op> ops = core.drain();
        check(!ops.isEmpty(), "drain() decoded a non-empty op list (" + ops.size() + " ops)");
        boolean hasRoot = ops.stream().anyMatch(op -> op.opcode == CompozeCore.Opcode.SET_ROOT);
        check(hasRoot, "the mounted frame sets a root");

        // Same zero-ops-on-unchanged-frame property core/runtime.zig
        // tests natively, exercised here through the real JNI link.
        check(!core.tick(), "tick() on an unchanged frame reports nothing pending");

        core.close();

        System.out.println();
        System.out.println(failures == 0 ? "Link smoke test passed." : "SOME CHECKS FAILED.");
        System.exit(failures == 0 ? 0 : 1);
    }
}
