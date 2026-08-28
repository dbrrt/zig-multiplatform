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
        private final Map<Integer, java.util.List<Integer>> children = new HashMap<>();
        private Integer buttonNode;
        private Integer root;

        void apply(List<CompozeCore.Op> ops) {
            for (CompozeCore.Op op : ops) {
                switch (op.opcode) {
                    case CREATE_NODE:
                        if (op.key == CompozeCore.NodeKind.BUTTON.wire) buttonNode = op.node;
                        children.put(op.node, new java.util.ArrayList<>());
                        break;
                    case SET_PROP_STR:
                        if (op.key == CompozeCore.PropKey.VALUE.wire) labelText.put(op.node, op.str);
                        break;
                    case INSERT_CHILD:
                        children.get(op.parent).add(op.index, op.node);
                        break;
                    case REMOVE_CHILD:
                        children.get(op.parent).remove(Integer.valueOf(op.node));
                        break;
                    case MOVE_CHILD:
                        // Same splice a real adapter does: remove, then
                        // re-insert at the wire index (post-removal by
                        // contract).
                        children.get(op.parent).remove(Integer.valueOf(op.node));
                        children.get(op.parent).add(op.index, op.node);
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
        java.util.List<Integer> childrenOf(int node) { return children.get(node); }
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

        // move_child (abi v2): the counter app never reorders, so the
        // decode/apply arm is exercised with a hand-constructed op list —
        // identical in shape to what a real drain would feed an adapter.
        check(CompozeCore.Opcode.fromWire(11) == CompozeCore.Opcode.MOVE_CHILD, "opcode 11 decodes as MOVE_CHILD");
        MiniTree moveTree = new MiniTree();
        int col = CompozeCore.NodeKind.COLUMN.wire;
        int txt = CompozeCore.NodeKind.TEXT.wire;
        moveTree.apply(List.of(
            new CompozeCore.Op(CompozeCore.Opcode.CREATE_NODE, col, 1, 0, 0, 0, ""),
            new CompozeCore.Op(CompozeCore.Opcode.CREATE_NODE, txt, 2, 0, 0, 0, ""),
            new CompozeCore.Op(CompozeCore.Opcode.CREATE_NODE, txt, 3, 0, 0, 0, ""),
            new CompozeCore.Op(CompozeCore.Opcode.CREATE_NODE, txt, 4, 0, 0, 0, ""),
            new CompozeCore.Op(CompozeCore.Opcode.INSERT_CHILD, 0, 2, 1, 0, 0, ""),
            new CompozeCore.Op(CompozeCore.Opcode.INSERT_CHILD, 0, 3, 1, 1, 0, ""),
            new CompozeCore.Op(CompozeCore.Opcode.INSERT_CHILD, 0, 4, 1, 2, 0, ""),
            new CompozeCore.Op(CompozeCore.Opcode.MOVE_CHILD, 0, 4, 1, 0, 0, "") // [2,3,4] -> [4,2,3]
        ));
        check(List.of(4, 2, 3).equals(moveTree.childrenOf(1)),
              "move_child reorders the child vector (got " + moveTree.childrenOf(1) + ")");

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
