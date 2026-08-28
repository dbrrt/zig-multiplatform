package dev.zmp.compoze;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/**
 * The Java decode layer over compoze_abi.h — the Android counterpart of
 * CompozeCore.swift, wired to the same op table through
 * ../jni/compoze_jni.c instead of a Clang module map. Unlike Swift, the
 * JVM ships {@link ByteBuffer}'s little-endian order support, so decode
 * here is a `ByteBuffer.order(LITTLE_ENDIAN)` walk rather than
 * CompozeCore.swift's hand-rolled byte-at-a-time LE reads (the drained
 * buffer still carries no alignment guarantee, but ByteBuffer's `getInt`
 * etc. never assume one).
 *
 * NO Android SDK types appear anywhere in this file — it is plain JDK
 * (java.nio, java.util) plus the four {@code native} declarations below,
 * which is what makes it compile AND RUN on this Linux host against a
 * host-built JNI shared library: {@code javac}/{@code java}, no NDK, no
 * emulator. See Verify.java and LinkSmoke.java.
 *
 * One binary = one app (compoze/abi/root.zig's own comment): the native
 * symbol names are fixed, not per-app, so exactly one compoze app can be
 * linked into a given {@code compoze_<name>_jni} shared library — which
 * app is a link-time choice, same as the Swift PIC libs.
 */
public final class CompozeCore implements AutoCloseable {

    // ---- native surface (implemented by ../jni/compoze_jni.c) ---------

    private static native int abiVersion();
    private static native int opRecordSize();
    private static native long nativeInit();
    private static native void nativeRelease(long handle);
    private static native boolean nativeMount(long handle);
    private static native boolean nativeTick(long handle);
    private static native boolean nativeDispatch(long handle, int node, int kind, byte[] text, long ival);
    /** Null when nothing is pending; otherwise the raw drained buffer
     * (header + 32-byte op records + UTF-8 string blob), already past
     * the "valid only until the next compoze call" pointer lifetime —
     * the JNI glue copies before it returns. */
    private static native byte[] nativeDrain(long handle);

    /**
     * Loads the native library. A real Android app just needs the .so
     * packaged normally ({@code System.loadLibrary("compoze_<app>_jni")}
     * from a JNI-libs directory); this host build instead passes an
     * absolute path via the {@code compoze.jni.lib} system property
     * (build.zig's `-Dcompoze.jni.lib=<path>`), since there is no
     * standard java.library.path entry for a freshly built .so here.
     */
    static {
        String explicit = System.getProperty("compoze.jni.lib");
        if (explicit != null) {
            // System.load() requires an absolute path; build.zig hands
            // us one relative to the build's working directory.
            System.load(new java.io.File(explicit).getAbsolutePath());
        } else {
            System.loadLibrary("compoze_jni");
        }
    }

    // ---- the op table, decoded -----------------------------------------

    public enum Opcode {
        CREATE_NODE(1), DESTROY_NODE(2), INSERT_CHILD(3), REMOVE_CHILD(4),
        SET_PROP_STR(5), SET_PROP_INT(6), SET_PROP_BOOL(7), SET_ROOT(8),
        /** abi v2: same-parent reorder — detach {@code node} from
         * {@code parent}'s child list and re-insert at {@code index}
         * (interpreted AFTER the removal), keeping the same View instance. */
        MOVE_CHILD(11);

        public final int wire;
        Opcode(int wire) { this.wire = wire; }
        static Opcode fromWire(int w) {
            for (Opcode o : values()) if (o.wire == w) return o;
            return null;
        }
    }

    public enum NodeKind {
        COLUMN(0), ROW(1), SCROLL(2), SECTION(3), TEXT(4),
        BUTTON(5), TEXT_FIELD(6), TOGGLE(7), SELECT(8), OPTION(9);

        public final int wire;
        NodeKind(int wire) { this.wire = wire; }
        public static NodeKind fromWire(int w) {
            for (NodeKind k : values()) if (k.wire == w) return k;
            return null;
        }
    }

    public enum PropKey {
        LABEL(1), VALUE(2), PLACEHOLDER(3), TITLE(4), CHECKED(5),
        ENABLED(6), SELECTED_ID(7), OPTION_ID(8), SPACING(9), KEYBOARD(10), STYLE(11),
        /** int: column, row — inset around the stack (default 0). */
        PADDING(12),
        /** int: button; 0=normal 1=primary 2=destructive. */
        TONE(13);

        public final int wire;
        PropKey(int wire) { this.wire = wire; }
        public static PropKey fromWire(int w) {
            for (PropKey k : values()) if (k.wire == w) return k;
            return null;
        }
    }

    public enum EventKind {
        CLICK(0), TEXT_CHANGED(1), SUBMIT(2), TOGGLED(3), SELECTION_CHANGED(4);
        public final int wire;
        EventKind(int wire) { this.wire = wire; }
    }

    /** One decoded op. {@code str} is always non-null (empty when the op
     * carries no string) — decoded eagerly here in Java heap memory, so
     * it stays valid long after the native buffer that produced it is
     * gone. */
    public static final class Op {
        public final Opcode opcode;
        /** prop key ({@link PropKey}) for a set_prop op; the node KIND
         * ({@link NodeKind}) for create_node. */
        public final int key;
        public final int node;
        public final int parent;
        public final int index;
        public final long ival;
        public final String str;

        Op(Opcode opcode, int key, int node, int parent, int index, long ival, String str) {
            this.opcode = opcode;
            this.key = key;
            this.node = node;
            this.parent = parent;
            this.index = index;
            this.ival = ival;
            this.str = str;
        }
    }

    // ---- lifecycle --------------------------------------------------------

    private final long handle;

    public CompozeCore() {
        if (opRecordSize() != 32)
            throw new IllegalStateException("compoze_op_record_size() " + opRecordSize() + " != 32 — header/decoder drift");
        if (abiVersion() != 2)
            throw new IllegalStateException("compoze_abi_version() " + abiVersion() + " != 2 — rebuild against the new header");
        long h = nativeInit();
        if (h == -1) throw new OutOfMemoryError("compoze_init failed");
        this.handle = h;
    }

    /** First frame, from empty. Call once, then {@link #drain()}. */
    public boolean mount() { return nativeMount(handle); }

    public boolean tick() { return nativeTick(handle); }

    public boolean dispatch(int node, EventKind kind, String text, long ival) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        return nativeDispatch(handle, node, kind.wire, bytes, ival);
    }

    public boolean dispatch(int node, EventKind kind) {
        return dispatch(node, kind, "", 0);
    }

    /** Decodes every pending op, then consumes — see nativeDrain's doc:
     * the JNI glue has already copied the buffer, so there is no
     * pointer-lifetime rule left to honor on this side; decode order
     * only matters for reading the string blob at the right offsets. */
    public List<Op> drain() {
        byte[] raw = nativeDrain(handle);
        if (raw == null) return List.of();

        ByteBuffer buf = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN);
        int magic = buf.getInt(0);
        if (magic != 0x315A5043) // "CPZ1" LE
            throw new IllegalStateException(String.format("bad op buffer magic 0x%08x", magic));
        int opCount = buf.getInt(4);
        int opsOff = buf.getInt(8);

        List<Op> ops = new ArrayList<>(opCount);
        for (int i = 0; i < opCount; i++) {
            int base = opsOff + i * 32;
            int opcodeRaw = buf.getShort(base) & 0xFFFF;
            Opcode opcode = Opcode.fromWire(opcodeRaw);
            if (opcode == null) continue; // unknown opcode: protocol drift, skip rather than crash
            int key = buf.getShort(base + 2) & 0xFFFF;
            int node = buf.getInt(base + 4);
            int parent = buf.getInt(base + 8);
            int index = buf.getInt(base + 12);
            long ival = buf.getLong(base + 16);
            int strOff = buf.getInt(base + 24);
            int strLen = buf.getInt(base + 28);
            String str = strLen > 0
                ? new String(raw, strOff, strLen, StandardCharsets.UTF_8)
                : "";
            ops.add(new Op(opcode, key, node, parent, index, ival, str));
        }
        return ops;
    }

    @Override
    public void close() {
        nativeRelease(handle);
    }
}
