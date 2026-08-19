/*
 * GENERATED JNI glue — `zmp bindings --target kotlin` emits this alongside
 * Ledger.kt. It is the only file that knows both JNI and the ZMP C ABI;
 * everything above it (Ledger.kt) and below it (zmp_abi.h / libledger_core.so)
 * is oblivious to the other's existence.
 *
 * One registered native method per exported function, primitives passed
 * directly, no per-field reflection — see §5.2. `zmp_handle` is a bare
 * uint64_t (see zmp_abi.h), so a JNI `jlong` *is* a handle — no packing
 * layer needed here at all, unlike an earlier draft of this file that
 * (incorrectly) re-derived its own index/generation bit layout instead of
 * treating the value as opaque.
 */
#include <jni.h>
#include <string.h>
#include "zmp_abi.h"

static zmp_person read_person(JNIEnv *env, jstring id, jstring name, const char **id_buf, const char **name_buf) {
    *id_buf = (*env)->GetStringUTFChars(env, id, NULL);
    *name_buf = (*env)->GetStringUTFChars(env, name, NULL);
    zmp_person p;
    p.id_ptr = (const uint8_t *)*id_buf;
    p.id_len = strlen(*id_buf);
    p.display_name_ptr = (const uint8_t *)*name_buf;
    p.display_name_len = strlen(*name_buf);
    return p;
}

static jobject make_ledger_error(JNIEnv *env, zmp_ledger_error code) {
    if (code == ZMP_LEDGER_OK) return NULL;
    jclass cls = (*env)->FindClass(env, "com/example/ledger/LedgerError$Companion");
    jmethodID from = (*env)->GetStaticMethodID(env, cls, "from", "(I)Lcom/example/ledger/LedgerError;");
    /* Companion instance lookup elided for brevity in this example. */
    return (*env)->CallStaticObjectMethod(env, cls, from, (jint)code);
}

JNIEXPORT jlong JNICALL
Java_com_example_ledger_LedgerNative_init(JNIEnv *env, jobject thiz, jstring groupName) {
    const char *name = (*env)->GetStringUTFChars(env, groupName, NULL);
    zmp_handle h;
    zmp_ledger_error err = zmp_ledger_init((const uint8_t *)name, strlen(name), &h);
    (*env)->ReleaseStringUTFChars(env, groupName, name);
    if (err != ZMP_LEDGER_OK) return -1;
    return (jlong)h; /* zmp_handle is a plain uint64_t: no repacking needed. */
}

JNIEXPORT void JNICALL
Java_com_example_ledger_LedgerNative_release(JNIEnv *env, jobject thiz, jlong handle) {
    zmp_ledger_release((zmp_handle)handle);
}

JNIEXPORT jobject JNICALL
Java_com_example_ledger_LedgerNative_addPerson(JNIEnv *env, jobject thiz, jlong handle, jstring id, jstring name) {
    const char *idBuf, *nameBuf;
    zmp_person p = read_person(env, id, name, &idBuf, &nameBuf);
    zmp_ledger_error err = zmp_ledger_add_person((zmp_handle)handle, &p); /* records cross by pointer, not by value */
    (*env)->ReleaseStringUTFChars(env, id, idBuf);
    (*env)->ReleaseStringUTFChars(env, name, nameBuf);
    return make_ledger_error(env, err);
}

/* addExpense / balanceOf / settle / setListener follow the same shape —
 * elided here since this file exists to show the pattern, not the full
 * generated surface (see api.zig for the complete method list). Each one
 * builds its zmp_person/zmp_money/zmp_receipt values as a local, then
 * passes `&local`, the same way addPerson does above. */
