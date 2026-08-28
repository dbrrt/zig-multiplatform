/*
 * compoze JNI bridge — the Android counterpart of the Swift binding's
 * direct `import CompozeABI` (compoze/adapters/uikit/CompozeCore.swift):
 * Kotlin/Java cannot call a C header directly, so this file is the thin
 * glue a JVM needs instead. It knows nothing about node kinds, widgets,
 * or the op table's field layout — it only copies the drained op buffer
 * into a jbyteArray and marshals the handful of scalar arguments/returns
 * every compoze_abi.h call takes. Decoding the buffer is
 * dev.zmp.compoze.CompozeCore's job, in Java, exactly the same
 * responsibility split as CompozeCore.swift/CompozeUIKit.swift.
 *
 * Hand-written against <jni.h> rather than a `javac -h`-generated header:
 * standard JNI name mangling (Java_<pkg>_<Class>_<method>, `_` in an
 * identifier becomes `_1`) is simple enough that a generated header adds
 * a build-ordering dependency for no safety this repo's build.zig
 * wiring doesn't already get by compiling both sides from the one
 * CompozeCore.java source of truth.
 *
 * Compiled into ONE shared library per app (Zig's coreModules/
 * compozeAbiModuleImpl bound to that app.zig, linked in) — same "one
 * binary = one app" rule compoze/abi/root.zig documents, now once more
 * per JNI .so as it already is per Swift PIC lib and per GTK/wasm host.
 */
#include <jni.h>
#include <string.h>

#include "compoze_abi.h"

#define CZ(name) Java_dev_zmp_compoze_CompozeCore_##name

JNIEXPORT jint JNICALL CZ(abiVersion)(JNIEnv *env, jclass clazz) {
    (void)env; (void)clazz;
    return (jint)compoze_abi_version();
}

JNIEXPORT jint JNICALL CZ(opRecordSize)(JNIEnv *env, jclass clazz) {
    (void)env; (void)clazz;
    return (jint)compoze_op_record_size();
}

/* The wire handle is a bare uint64_t; jlong is a signed 64-bit integer
 * of the same width, so the bit pattern round-trips through Java
 * unchanged (Java code only ever hands it back to us, never inspects
 * it) — the same "opaque bits" convention every JNI native-handle
 * wrapper uses. */
JNIEXPORT jlong JNICALL CZ(nativeInit)(JNIEnv *env, jclass clazz) {
    (void)env; (void)clazz;
    compoze_handle h = 0;
    if (compoze_init(&h) != COMPOZE_OK)
        return -1;
    return (jlong)h;
}

JNIEXPORT void JNICALL CZ(nativeRelease)(JNIEnv *env, jclass clazz, jlong handle) {
    (void)env; (void)clazz;
    compoze_release((compoze_handle)handle);
}

JNIEXPORT jboolean JNICALL CZ(nativeMount)(JNIEnv *env, jclass clazz, jlong handle) {
    (void)env; (void)clazz;
    return compoze_mount((compoze_handle)handle) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL CZ(nativeTick)(JNIEnv *env, jclass clazz, jlong handle) {
    (void)env; (void)clazz;
    return compoze_tick((compoze_handle)handle) ? JNI_TRUE : JNI_FALSE;
}

/* `text` may be null (CompozeCore.java passes an empty array, never
 * null, but guard anyway — the C ABI's text_ptr is non-optional
 * `[*]const u8`, so an empty-but-non-null buffer is the only valid
 * empty-string encoding, same rule String.withZmpBytes documents on the
 * Swift side). */
JNIEXPORT jboolean JNICALL CZ(nativeDispatch)(JNIEnv *env, jclass clazz, jlong handle,
                                              jint node, jint kind, jbyteArray text, jlong ival) {
    (void)clazz;
    jsize len = text != NULL ? (*env)->GetArrayLength(env, text) : 0;
    jbyte stack_buf[1]; /* the zero-length case still needs a non-null pointer */
    jbyte *bytes = len > 0 ? (*env)->GetByteArrayElements(env, text, NULL) : stack_buf;
    jboolean pending = compoze_dispatch_event((compoze_handle)handle, (uint32_t)node,
                                              (uint32_t)kind, (const uint8_t *)bytes,
                                              (size_t)len, (int64_t)ival) ? JNI_TRUE : JNI_FALSE;
    if (len > 0)
        (*env)->ReleaseByteArrayElements(env, text, bytes, JNI_ABORT); /* read-only borrow */
    return pending;
}

/* Returns null when nothing is pending (matches compoze_ops_len()==0's
 * contract) — CompozeCore.drain() treats null as "no ops this frame".
 * Copies THEN consumes: the drained pointer is dead after any other
 * compoze call, and compoze_ops_consume() is one. */
JNIEXPORT jbyteArray JNICALL CZ(nativeDrain)(JNIEnv *env, jclass clazz, jlong handle) {
    (void)clazz;
    compoze_handle h = (compoze_handle)handle;
    uint32_t len = compoze_ops_len(h);
    if (len == 0)
        return NULL;
    const uint8_t *buf = compoze_ops_ptr(h);
    jbyteArray out = (*env)->NewByteArray(env, (jsize)len);
    if (out != NULL)
        (*env)->SetByteArrayRegion(env, out, 0, (jsize)len, (const jbyte *)buf);
    compoze_ops_consume(h);
    return out;
}
