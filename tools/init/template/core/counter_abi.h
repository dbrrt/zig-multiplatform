/*
 * The C ABI for the counter project. Every platform binding (Swift, JNI,
 * WASM glue) is built on this — see lib.zig for the implementation and
 * wire.zig for the wire types this header mirrors.
 */
#ifndef COUNTER_ABI_H
#define COUNTER_ABI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum zmp_counter_error {
    ZMP_COUNTER_OK = 0,
    ZMP_COUNTER_ERR_WOULD_GO_NEGATIVE = 1,
    ZMP_COUNTER_ERR_PERSIST_FAILED = 2,
} zmp_counter_error;

/* A bare uint64_t, not a struct — see the ZMP repo's design doc §4.1 and
 * the comment on `zmp_handle` in its zmp_abi.h for why every object
 * handle takes this shape rather than an aggregate passed by value. */
typedef uint64_t zmp_handle;

/* Lifetime: retain/release drive the runtime's refcount. Generated
 * wrappers call these from Swift `deinit`, Kotlin `Cleaner`, and JS
 * `FinalizationRegistry` — application code never calls them directly. */
void zmp_counter_retain(zmp_handle h);
void zmp_counter_release(zmp_handle h);

zmp_counter_error zmp_counter_init(zmp_handle *out_handle);
zmp_counter_error zmp_counter_increment(zmp_handle h, int64_t by);
void zmp_counter_reset(zmp_handle h);
int64_t zmp_counter_value(zmp_handle h);

/* Real persistence via zmp.store — path_ptr/path_len is a plain
 * (pointer, length) string, not null-terminated, matching every other
 * string parameter convention in the ZMP repo's own zmp_abi.h. */
zmp_counter_error zmp_counter_save_to(zmp_handle h, const uint8_t *path_ptr, size_t path_len);
zmp_counter_error zmp_counter_load_into(zmp_handle h, const uint8_t *path_ptr, size_t path_len);

#ifdef __cplusplus
}
#endif

#endif /* COUNTER_ABI_H */
