package dev.zmp.compoze;

import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * The Java decode layer, exercised for real against the compoze counter
 * app — the Android counterpart of compoze/adapters/uikit/Verify.swift,
 * and to CompozeCore.java what core/runtime.zig's headless counter test
 * is to the Zig core itself: mount, click three times, drain, assert
 * {@code "count: 3"} — driven through CompozeCore + the real JNI bridge
 * (../jni/compoze_jni.c) instead of the raw C exports.
 */
public final class Verify {
    private static int failures = 0;

    private static void check(boolean condition, String message) {
        if (condition) {
            System.out.println("PASS: " + message);
        } else {
            System.out.println("FAIL: " + message);
            failures++;
        }
    }

    /** The smallest possible op-application oracle — same role as
     * MiniTree in Verify.swift and MockTree in core/model.zig: an
     * independent re-implementation of "apply an op", so a decode bug
     * here cannot hide behind a matching bug in the thing being tested. */
    static final class MiniTree {
        private final Map<Integer, String> labelText = new HashMap<>();
        private Integer buttonNode;
        private Integer root;

        void apply(List<CompozeCore.Op> ops) {
            for (CompozeCore.Op op : ops) {
                switch (op.opcode) {
                    case CREATE_NODE:
                        if (op.key == CompozeCore.NodeKind.BUTTON.wire) buttonNode = op.node;
                        break;
                    case SET_PROP_STR:
                        if (op.key == CompozeCore.PropKey.VALUE.wire) labelText.put(op.node, op.str);
                        break;
                    case SET_ROOT:
                        root = op.node;
                        break;
                    default:
                        break;
                }
            }
        }

        String textOf(int node) { return labelText.get(node); }
        Integer button() { return buttonNode; }
        Integer root() { return root; }
    }

    public static void main(String[] args) {
        System.out.println("compoze_abi_version / op_record_size checked by CompozeCore's constructor");

        CompozeCore core = new CompozeCore();
        MiniTree tree = new MiniTree();

        check(core.mount(), "mount() reports ops pending on the first frame");
        List<CompozeCore.Op> mountOps = core.drain();
        check(!mountOps.isEmpty(), "drain() decoded a non-empty op list");
        tree.apply(mountOps);

        check(tree.root() != null, "the mounted tree has a root");
        Integer button = tree.button();
        if (button == null) {
            check(false, "the mounted tree contains a button node");
            System.out.println("SOME CHECKS FAILED.");
            System.exit(1);
            return;
        }

        check(findText(tree, "count: 0"), "initial render reads \"count: 0\"");

        for (int i = 1; i <= 3; i++) {
            boolean pending = core.dispatch(button, CompozeCore.EventKind.CLICK, "", 0);
            check(pending, "dispatch(CLICK) #" + i + " reports ops pending");
            tree.apply(core.drain());
        }
        check(findText(tree, "count: 3"), "three clicks later the label reads \"count: 3\"");

        // A stale event (unknown node id) must be a no-op, not a crash —
        // the same property core/runtime.zig's stale-event test asserts
        // natively.
        check(!core.dispatch(999_999, CompozeCore.EventKind.CLICK), "dispatch on an unknown node id is a no-op");

        core.close();

        System.out.println();
        System.out.println(failures == 0 ? "All compoze Java/JNI binding checks passed." : "SOME CHECKS FAILED.");
        System.exit(failures == 0 ? 0 : 1);
    }

    private static boolean findText(MiniTree tree, String needle) {
        for (int node = 0; node < 64; node++) {
            if (needle.equals(tree.textOf(node))) return true;
        }
        return false;
    }
}
