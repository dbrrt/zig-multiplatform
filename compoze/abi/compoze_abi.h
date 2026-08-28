/*
 * compoze C ABI — HAND-WRITTEN, unlike zmp_abi.h beside it in spirit:
 * genabi cannot express this surface (a UI tree is recursive; the
 * manifest's `is_list` is a boolean, not a type constructor), and the op
 * protocol is a byte format, not an object surface. See compoze/README.md.
 *
 * The one load-bearing property: THE OP RECORD CONTAINS NO POINTERS —
 * only fixed-width little-endian integers — so its layout is identical on
 * wasm32 and on every 64-bit target, and this header's offsets, the JS
 * DataView decoder's, and the Zig encoder's are one table. Assert
 * compoze_op_record_size() == 32 at startup and you are protected against
 * drift. (The repo shipped a real bug from a pointer-bearing wire struct
 * whose wasm32 layout differed — see zmp_abi.h's comment on zmp_handle.)
 *
 * Consumption contract:
 *   1. compoze_init(&h); compoze_mount(h);
 *   2. drain: len = compoze_ops_len(h); buf = compoze_ops_ptr(h);
 *      decode + apply all ops; compoze_ops_consume(h).
 *      The pointer is valid only until the NEXT compoze call on this
 *      handle — apply-then-consume before calling back in. On wasm, any
 *      call may grow memory and detach cached array views.
 *   3. user input -> compoze_dispatch_event(...) -> if it returns true,
 *      drain again. A periodic compoze_tick(h) (the ledger hosts use
 *      50 ms) drives app-side async work; unchanged frames emit no ops.
 *
 * Op-application rules a host must follow (the Zig test oracle enforces
 * these literally, so the stream is guaranteed well-formed):
 *   - create_node arrives before any op that references the node;
 *   - insert_child's index is into the host's child list AS OF THAT POINT
 *     in the stream;
 *   - destroy_node is RECURSIVE (drop the whole subtree) and arrives only
 *     after the node was removed from its parent (or re-rooted away);
 *   - move_child is SAME-PARENT only, its index is against the child list
 *     AFTER the node's own removal, and the host must keep the same
 *     native widget instance (state preservation is the op's contract);
 *   - strings are NOT NUL-terminated: (str_off, str_len) from the start
 *     of the drained buffer. g_strndup / "%.*s" / TextDecoder.decode.
 */
#ifndef COMPOZE_ABI_H
#define COMPOZE_ABI_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- protocol identity -------------------------------------------------- */

uint32_t compoze_abi_version(void);    /* 2 (v2: move_child is emitted) */
uint32_t compoze_op_record_size(void); /* 32 — assert at startup */

#define COMPOZE_MAGIC 0x315A5043u /* "CPZ1" little-endian */

/* ---- the three wire tables ----------------------------------------------
 * Values mirror the Zig enums and are append-only: never reused, never
 * reordered. */

typedef enum compoze_node_kind {
    COMPOZE_KIND_COLUMN = 0,
    COMPOZE_KIND_ROW = 1,
    COMPOZE_KIND_SCROLL = 2,
    COMPOZE_KIND_SECTION = 3,
    COMPOZE_KIND_TEXT = 4,
    COMPOZE_KIND_BUTTON = 5,
    COMPOZE_KIND_TEXT_FIELD = 6,
    COMPOZE_KIND_TOGGLE = 7,
    COMPOZE_KIND_SELECT = 8,
    COMPOZE_KIND_OPTION = 9,
} compoze_node_kind;

typedef enum compoze_prop_key {
    COMPOZE_PROP_LABEL = 1,       /* str: button, toggle, option */
    COMPOZE_PROP_VALUE = 2,       /* str: text, text_field */
    COMPOZE_PROP_PLACEHOLDER = 3, /* str: text_field */
    COMPOZE_PROP_TITLE = 4,       /* str: section */
    COMPOZE_PROP_CHECKED = 5,     /* bool: toggle */
    COMPOZE_PROP_ENABLED = 6,     /* bool: button, text_field, toggle, select */
    COMPOZE_PROP_SELECTED_ID = 7, /* str: select — a stable option_id, never an index */
    COMPOZE_PROP_OPTION_ID = 8,   /* str: option */
    COMPOZE_PROP_SPACING = 9,     /* int: column, row */
    COMPOZE_PROP_KEYBOARD = 10,   /* int: text_field; 0=text 1=decimal 2=integer */
    COMPOZE_PROP_STYLE = 11,      /* int: text; 0=body 1=heading 2=mono 3=err 4=muted */
    COMPOZE_PROP_PADDING = 12,    /* int: column, row — inset around the stack (default 0) */
    COMPOZE_PROP_TONE = 13,       /* int: button; 0=normal 1=primary 2=destructive */
} compoze_prop_key;

typedef enum compoze_opcode {
    COMPOZE_OP_CREATE_NODE = 1,  /* node; key = compoze_node_kind */
    COMPOZE_OP_DESTROY_NODE = 2, /* node; recursive */
    COMPOZE_OP_INSERT_CHILD = 3, /* parent, node, index */
    COMPOZE_OP_REMOVE_CHILD = 4, /* parent, node */
    COMPOZE_OP_SET_PROP_STR = 5, /* node, key, str_off/str_len */
    COMPOZE_OP_SET_PROP_INT = 6, /* node, key, ival */
    COMPOZE_OP_SET_PROP_BOOL = 7,/* node, key, ival in {0,1} */
    COMPOZE_OP_SET_ROOT = 8,     /* node: attach to the window/root container */
    /* abi v2: detach `node` from its current position in `parent`'s child
     * list and re-insert it at `index`, where `index` is interpreted
     * against the list AFTER the removal. Same-parent only. The host MUST
     * keep the same native widget instance — preserving its state (focus,
     * caret, scroll) is this op's entire contract vs remove+insert. */
    COMPOZE_OP_MOVE_CHILD = 11,  /* parent, node, index (post-removal) */
} compoze_opcode;

typedef enum compoze_event_kind {
    COMPOZE_EVENT_CLICK = 0,             /* button */
    COMPOZE_EVENT_TEXT_CHANGED = 1,      /* text_field; text = new value */
    COMPOZE_EVENT_SUBMIT = 2,            /* text_field; Enter/activate */
    COMPOZE_EVENT_TOGGLED = 3,           /* toggle; ival = 0|1 */
    COMPOZE_EVENT_SELECTION_CHANGED = 4, /* select; text = chosen option_id */
} compoze_event_kind;

/* ---- the buffer layout --------------------------------------------------- */

typedef struct compoze_header { /* 16 bytes */
    uint32_t magic;             /* COMPOZE_MAGIC */
    uint32_t op_count;
    uint32_t ops_off;  /* always 16 */
    uint32_t blob_off; /* 16 + op_count*32 */
} compoze_header;

typedef struct compoze_op { /* 32 bytes, no pointers, all little-endian */
    uint16_t opcode;        /*  0 */
    uint16_t key;           /*  2  prop key; node kind for create_node */
    uint32_t node;          /*  4 */
    uint32_t parent;        /*  8 */
    uint32_t index;         /* 12 */
    int64_t ival;           /* 16 */
    uint32_t str_off;       /* 24  from buffer start */
    uint32_t str_len;       /* 28 */
} compoze_op;

/* The drained buffer has no alignment guarantee: memcpy, don't cast. */
static inline compoze_op compoze_op_at(const uint8_t *buf, uint32_t i) {
    compoze_op op;
    memcpy(&op, buf + 16 + (size_t)i * 32, 32);
    return op;
}

/* ---- lifetime -------------------------------------------------------------
 * Handle: bare u64, generation-counted (index low 32, generation high 32),
 * exactly like zmp_handle. */

typedef uint64_t compoze_handle;

typedef enum compoze_error {
    COMPOZE_OK = 0,
    COMPOZE_ERR_OUT_OF_MEMORY = 1,
    COMPOZE_ERR_STALE_HANDLE = 2,
} compoze_error;

compoze_error compoze_init(compoze_handle *out_handle);
void compoze_retain(compoze_handle h);
void compoze_release(compoze_handle h);

/* ---- the frame cycle ------------------------------------------------------
 * Every bool below means "ops are pending — drain me". */

bool compoze_mount(compoze_handle h);
bool compoze_dispatch_event(compoze_handle h, uint32_t node, uint32_t kind,
                            const uint8_t *text_ptr, size_t text_len,
                            int64_t ival);
bool compoze_tick(compoze_handle h);

uint32_t compoze_ops_len(compoze_handle h);
const uint8_t *compoze_ops_ptr(compoze_handle h);
void compoze_ops_consume(compoze_handle h);

/* ---- host staging (a JS host stages event text through these) ------------ */

uint8_t *compoze_alloc(size_t len);
void compoze_free(uint8_t *ptr, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* COMPOZE_ABI_H */
