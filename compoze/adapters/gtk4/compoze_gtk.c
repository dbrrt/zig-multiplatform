/*
 * compoze GTK4 adapter — maps the 10-kind compoze node vocabulary onto
 * real GTK4 widgets and pumps user input back through
 * compoze_dispatch_event. App-agnostic by construction: nothing in this
 * file knows what app is on the other side of the handle.
 *
 * Widget mapping (see README.md next to this file):
 *   column/row  -> GtkBox (vertical/horizontal, spacing prop)
 *   scroll      -> GtkScrolledWindow{vexpand} wrapping GtkListBox(SELECTION_NONE)
 *   section     -> GtkFrame(title) wrapping GtkBox(vertical, 6) w/ 6px margins
 *                  (the proven titled_frame() shape from the hand-written
 *                  ledger GTK shell)
 *   text        -> GtkLabel (xalign 0, wrap); style -> CSS class
 *   button      -> GtkButton
 *   text_field  -> GtkEntry (placeholder, hexpand)
 *   toggle      -> GtkCheckButton
 *   select      -> GtkDropDown over a GtkStringList
 *   option      -> NO widget: pure data routed into the parent select's model
 *
 * The two load-bearing guards (both mandatory, both commented at their
 * use sites):
 *   (a) every programmatic set_active / set_selected / set_text / splice
 *       happens with the node's signal handlers blocked — these all
 *       re-fire their change signal, and an unguarded write is an
 *       infinite host->core->host feedback loop;
 *   (b) a GtkEntry value write first compares against the current text
 *       and is skipped when equal (else save/restore the cursor) — a
 *       controlled input otherwise loses its caret on every keystroke.
 */
#include "compoze_gtk.h"

#include <string.h>

/* ---- adapter-side node record -------------------------------------------- */

typedef struct CzNode {
    uint32_t node_id;
    uint16_t kind; /* compoze_node_kind */

    /* outer: the widget the parent sees. inner: the children container
     * (== outer for boxes; the GtkListBox for scroll; the inner GtkBox
     * for section). slot: the GtkListBoxRow WE create when the parent is
     * a scroll — never rely on GtkListBox's implicit row wrapping, or
     * remove_child can't find the row again. NULL for option nodes. */
    GtkWidget *outer;
    GtkWidget *inner;
    GtkWidget *slot;

    /* The adapter's OWN child vector (node ids as GUINT_TO_POINTER):
     * insert_child indices are into the host's list as of that point in
     * the stream, so the adapter must keep its own ordered view rather
     * than asking GTK. */
    GPtrArray *children;

    /* select only: the dropdown's model plus a parallel array of owned
     * option_id strings translating stable option_id <-> GtkDropDown
     * index (the wire never carries an index; indexes break on reorder). */
    GtkStringList *model;
    GPtrArray *option_ids; /* char*, owned (free func g_free) */
    char *selected_id;     /* owned; the app's desired selection */

    /* option only (data-only node): owned copies of its two props. */
    char *opt_label;
    char *opt_id;

    /* Signal handler ids, all connected on `outer`, for block/unblock
     * and disconnect. */
    gulong handlers[4];
    guint n_handlers;

    uint32_t parent_id; /* 0 = detached; set by insert_child */
} CzNode;

struct CompozeGtk {
    compoze_handle handle;
    GtkWindow *win;
    GHashTable *nodes; /* GUINT_TO_POINTER(node_id) -> CzNode* */
    uint32_t root_id;
    gboolean applying; /* re-entrancy guard: no dispatch while applying */
};

typedef struct SigCtx {
    CompozeGtk *ad;
    uint32_t node_id;
} SigCtx;

static void apply_pending(CompozeGtk *ad);

/* ---- registry helpers ----------------------------------------------------- */

static CzNode *cz_lookup(CompozeGtk *ad, uint32_t id) {
    return g_hash_table_lookup(ad->nodes, GUINT_TO_POINTER(id));
}

static void cz_node_free(gpointer data) {
    CzNode *n = data;
    /* Disconnect before dropping our ref: after remove_child the parent's
     * ref is gone and ours is the last one keeping the instance (and its
     * connected closures) alive. */
    for (guint i = 0; i < n->n_handlers; i++)
        g_signal_handler_disconnect(n->outer, n->handlers[i]);
    if (n->outer != NULL)
        g_object_unref(n->outer); /* the ref_sink taken at create */
    if (n->model != NULL)
        g_object_unref(n->model);
    if (n->option_ids != NULL)
        g_ptr_array_unref(n->option_ids); /* frees the strings */
    if (n->children != NULL)
        g_ptr_array_unref(n->children);
    g_free(n->selected_id);
    g_free(n->opt_label);
    g_free(n->opt_id);
    g_free(n);
}

static void block_handlers(CzNode *n) {
    for (guint i = 0; i < n->n_handlers; i++)
        g_signal_handler_block(n->outer, n->handlers[i]);
}

static void unblock_handlers(CzNode *n) {
    for (guint i = 0; i < n->n_handlers; i++)
        g_signal_handler_unblock(n->outer, n->handlers[i]);
}

/* ---- select/option model routing ------------------------------------------
 * An option node has no widget. Its create/insert/remove/set_prop are
 * routed to the PARENT select: whenever an option child changes, the
 * select's GtkStringList and parallel option_ids array are rebuilt from
 * the adapter's child vector, with signals blocked, and the desired
 * selected_id is re-asserted afterwards. */

static void reassert_selection(CompozeGtk *ad, CzNode *sel) {
    (void)ad;
    guint found = GTK_INVALID_LIST_POSITION;
    if (sel->selected_id != NULL && sel->selected_id[0] != '\0') {
        for (guint i = 0; i < sel->option_ids->len; i++) {
            if (strcmp(g_ptr_array_index(sel->option_ids, i), sel->selected_id) == 0) {
                found = i;
                break;
            }
        }
    }
    gtk_drop_down_set_selected(GTK_DROP_DOWN(sel->outer), found);
}

static void rebuild_select(CompozeGtk *ad, CzNode *sel) {
    guint old_n = g_list_model_get_n_items(G_LIST_MODEL(sel->model));
    const char **labels = g_new0(const char *, sel->children->len + 1);
    guint n = 0;

    g_ptr_array_set_size(sel->option_ids, 0);
    for (guint i = 0; i < sel->children->len; i++) {
        uint32_t child_id = GPOINTER_TO_UINT(g_ptr_array_index(sel->children, i));
        CzNode *opt = cz_lookup(ad, child_id);
        if (opt == NULL || opt->kind != COMPOZE_KIND_OPTION)
            continue;
        labels[n++] = opt->opt_label != NULL ? opt->opt_label : "";
        g_ptr_array_add(sel->option_ids, g_strdup(opt->opt_id != NULL ? opt->opt_id : ""));
    }

    /* GUARD (a): splice and set_selected both re-fire notify::selected;
     * an unblocked programmatic write here would dispatch a phantom
     * SELECTION_CHANGED back into the core — an infinite feedback loop
     * on the first frame that also sets selected_id. */
    block_handlers(sel);
    gtk_string_list_splice(sel->model, 0, old_n, labels);
    reassert_selection(ad, sel);
    unblock_handlers(sel);

    g_free(labels);
}

/* ---- signal handlers -> compoze_dispatch_event ----------------------------- */

static void sig_ctx_free(gpointer data, GClosure *closure) {
    (void)closure;
    g_free(data);
}

static void cz_dispatch(CompozeGtk *ad, uint32_t node_id, uint32_t kind,
                        const char *text, int64_t ival) {
    /* Re-entrancy guard: a signal that manages to fire while we are
     * mid-apply (despite the blocking) must not recurse into the core —
     * the ops pointer is invalid after any other compoze call. */
    if (ad->applying)
        return;
    size_t len = text != NULL ? strlen(text) : 0;
    if (compoze_dispatch_event(ad->handle, node_id, kind,
                               (const uint8_t *)text, len, ival))
        apply_pending(ad);
}

static void on_clicked(GtkButton *button, gpointer user_data) {
    (void)button;
    SigCtx *c = user_data;
    cz_dispatch(c->ad, c->node_id, COMPOZE_EVENT_CLICK, NULL, 0);
}

static void on_entry_changed(GtkEditable *editable, gpointer user_data) {
    SigCtx *c = user_data;
    cz_dispatch(c->ad, c->node_id, COMPOZE_EVENT_TEXT_CHANGED,
                gtk_editable_get_text(editable), 0);
}

static void on_entry_activate(GtkEntry *entry, gpointer user_data) {
    SigCtx *c = user_data;
    cz_dispatch(c->ad, c->node_id, COMPOZE_EVENT_SUBMIT,
                gtk_editable_get_text(GTK_EDITABLE(entry)), 0);
}

static void on_toggled(GtkCheckButton *check, gpointer user_data) {
    SigCtx *c = user_data;
    cz_dispatch(c->ad, c->node_id, COMPOZE_EVENT_TOGGLED, NULL,
                gtk_check_button_get_active(check) ? 1 : 0);
}

static void on_selected_notify(GObject *obj, GParamSpec *pspec, gpointer user_data) {
    (void)pspec;
    SigCtx *c = user_data;
    CzNode *n = cz_lookup(c->ad, c->node_id);
    if (n == NULL)
        return;
    guint idx = gtk_drop_down_get_selected(GTK_DROP_DOWN(obj));
    if (idx == GTK_INVALID_LIST_POSITION || idx >= n->option_ids->len)
        return; /* no selection / model mid-rebuild: nothing to report */
    cz_dispatch(c->ad, c->node_id, COMPOZE_EVENT_SELECTION_CHANGED,
                g_ptr_array_index(n->option_ids, idx), 0);
}

static SigCtx *sig_ctx_new(CompozeGtk *ad, uint32_t node_id) {
    SigCtx *c = g_new0(SigCtx, 1);
    c->ad = ad;
    c->node_id = node_id;
    return c;
}

/* ---- op: create_node -------------------------------------------------------
 * Defaults matter: a prop at its default is NOT sent on create, so every
 * widget below is constructed at the compoze defaults (enabled=true,
 * spacing=6, style=body, checked=false, empty strings). */

static GtkWidget *make_section(void) {
    /* The ledger shell's titled_frame(): frame + inner vertical box with
     * 6px spacing and 6px margins on every side. */
    GtkWidget *frame = gtk_frame_new(NULL);
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_widget_set_margin_top(box, 6);
    gtk_widget_set_margin_bottom(box, 6);
    gtk_widget_set_margin_start(box, 6);
    gtk_widget_set_margin_end(box, 6);
    gtk_frame_set_child(GTK_FRAME(frame), box);
    return frame;
}

static void op_create_node(CompozeGtk *ad, uint32_t node_id, uint16_t kind) {
    CzNode *n = g_new0(CzNode, 1);
    n->node_id = node_id;
    n->kind = kind;
    n->children = g_ptr_array_new();

    switch ((compoze_node_kind)kind) {
    case COMPOZE_KIND_COLUMN:
        n->outer = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
        n->inner = n->outer;
        break;
    case COMPOZE_KIND_ROW:
        n->outer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
        n->inner = n->outer;
        break;
    case COMPOZE_KIND_SCROLL: {
        n->outer = gtk_scrolled_window_new();
        gtk_widget_set_vexpand(n->outer, TRUE);
        n->inner = gtk_list_box_new();
        gtk_list_box_set_selection_mode(GTK_LIST_BOX(n->inner), GTK_SELECTION_NONE);
        gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(n->outer), n->inner);
        break;
    }
    case COMPOZE_KIND_SECTION:
        n->outer = make_section();
        n->inner = gtk_frame_get_child(GTK_FRAME(n->outer));
        break;
    case COMPOZE_KIND_TEXT:
        n->outer = gtk_label_new("");
        gtk_label_set_xalign(GTK_LABEL(n->outer), 0.0f);
        gtk_label_set_wrap(GTK_LABEL(n->outer), TRUE);
        break;
    case COMPOZE_KIND_BUTTON:
        n->outer = gtk_button_new_with_label("");
        n->handlers[n->n_handlers++] = g_signal_connect_data(
            n->outer, "clicked", G_CALLBACK(on_clicked),
            sig_ctx_new(ad, node_id), sig_ctx_free, 0);
        break;
    case COMPOZE_KIND_TEXT_FIELD:
        n->outer = gtk_entry_new();
        gtk_widget_set_hexpand(n->outer, TRUE);
        n->handlers[n->n_handlers++] = g_signal_connect_data(
            n->outer, "changed", G_CALLBACK(on_entry_changed),
            sig_ctx_new(ad, node_id), sig_ctx_free, 0);
        n->handlers[n->n_handlers++] = g_signal_connect_data(
            n->outer, "activate", G_CALLBACK(on_entry_activate),
            sig_ctx_new(ad, node_id), sig_ctx_free, 0);
        break;
    case COMPOZE_KIND_TOGGLE:
        n->outer = gtk_check_button_new_with_label("");
        n->handlers[n->n_handlers++] = g_signal_connect_data(
            n->outer, "toggled", G_CALLBACK(on_toggled),
            sig_ctx_new(ad, node_id), sig_ctx_free, 0);
        break;
    case COMPOZE_KIND_SELECT: {
        n->model = gtk_string_list_new(NULL);
        n->option_ids = g_ptr_array_new_with_free_func(g_free);
        n->selected_id = g_strdup("");
        /* gtk_drop_down_new takes ownership of the passed model ref;
         * keep our own so `model` stays valid for splicing. */
        n->outer = gtk_drop_down_new(G_LIST_MODEL(g_object_ref(n->model)), NULL);
        n->handlers[n->n_handlers++] = g_signal_connect_data(
            n->outer, "notify::selected", G_CALLBACK(on_selected_notify),
            sig_ctx_new(ad, node_id), sig_ctx_free, 0);
        break;
    }
    case COMPOZE_KIND_OPTION:
        /* Data-only: no widget. Props live on the record; the parent
         * select's model is rebuilt whenever they change. */
        n->opt_label = g_strdup("");
        n->opt_id = g_strdup("");
        break;
    default:
        g_error("compoze_gtk: unknown node kind %u (protocol drift?)", kind);
    }

    if (n->outer != NULL)
        g_object_ref_sink(n->outer); /* our own strong ref; released in cz_node_free */

    g_hash_table_insert(ad->nodes, GUINT_TO_POINTER(node_id), n);
}

/* ---- op: insert_child / remove_child --------------------------------------- */

static void op_insert_child(CompozeGtk *ad, uint32_t parent_id, uint32_t child_id,
                            uint32_t index) {
    CzNode *p = cz_lookup(ad, parent_id);
    CzNode *c = cz_lookup(ad, child_id);
    g_return_if_fail(p != NULL && c != NULL);
    g_return_if_fail(index <= p->children->len);

    if (p->kind == COMPOZE_KIND_SELECT || c->kind == COMPOZE_KIND_OPTION) {
        /* option -> select: no GTK insertion, only the model rebuild. */
        g_ptr_array_insert(p->children, (gint)index, GUINT_TO_POINTER(child_id));
        c->parent_id = parent_id;
        rebuild_select(ad, p);
        return;
    }

    if (GTK_IS_LIST_BOX(p->inner)) {
        /* scroll: wrap in a row WE create (activatable off) — never rely
         * on GtkListBox's implicit wrapping, or remove can't find it. */
        GtkWidget *row = gtk_list_box_row_new();
        gtk_list_box_row_set_activatable(GTK_LIST_BOX_ROW(row), FALSE);
        gtk_list_box_row_set_child(GTK_LIST_BOX_ROW(row), c->outer);
        gtk_list_box_insert(GTK_LIST_BOX(p->inner), row, (int)index);
        c->slot = row;
    } else {
        /* GtkBox has NO insert-at-index: use insert_child_after with the
         * sibling resolved from the adapter's own child vector. NULL
         * sibling = prepend. The vector is updated AFTER the GTK insert,
         * so children[index-1] is the true predecessor, not the node
         * being inserted. */
        GtkWidget *sibling = NULL;
        if (index > 0) {
            uint32_t prev_id = GPOINTER_TO_UINT(g_ptr_array_index(p->children, index - 1));
            CzNode *prev = cz_lookup(ad, prev_id);
            g_return_if_fail(prev != NULL);
            sibling = prev->slot != NULL ? prev->slot : prev->outer;
        }
        gtk_box_insert_child_after(GTK_BOX(p->inner), c->outer, sibling);
    }

    g_ptr_array_insert(p->children, (gint)index, GUINT_TO_POINTER(child_id));
    c->parent_id = parent_id;
}

/* move_child: same-parent reorder that MUST keep the widget instance —
 * that state preservation (focus, caret, scroll) is the op's contract.
 * The wire index is against the child list AFTER the node's own removal. */
static void op_move_child(CompozeGtk *ad, uint32_t parent_id, uint32_t child_id,
                          uint32_t index) {
    CzNode *p = cz_lookup(ad, parent_id);
    CzNode *c = cz_lookup(ad, child_id);
    g_return_if_fail(p != NULL && c != NULL);

    /* Splice the id out of the adapter's own vector FIRST, so the
     * sibling resolved below is the true post-removal predecessor. */
    for (guint k = 0; k < p->children->len; k++) {
        if (GPOINTER_TO_UINT(g_ptr_array_index(p->children, k)) == child_id) {
            g_ptr_array_remove_index(p->children, k);
            break;
        }
    }
    g_return_if_fail(index <= p->children->len);
    g_ptr_array_insert(p->children, (gint)index, GUINT_TO_POINTER(child_id));

    if (p->kind == COMPOZE_KIND_SELECT || c->kind == COMPOZE_KIND_OPTION) {
        /* option -> select: data-only, the model rebuild IS the move. */
        rebuild_select(ad, p);
        return;
    }

    if (GTK_IS_LIST_BOX(p->inner)) {
        /* GtkListBox has no reorder API: re-insert the row we created.
         * Our extra ref keeps the row (and the wrapped widget instance,
         * with its entry text etc.) alive across the unparent; keyboard
         * focus may still drop — a GtkListBox limitation, documented in
         * the README. */
        g_object_ref(c->slot);
        gtk_list_box_remove(GTK_LIST_BOX(p->inner), c->slot);
        gtk_list_box_insert(GTK_LIST_BOX(p->inner), c->slot, (int)index);
        g_object_unref(c->slot);
    } else {
        /* gtk_box_reorder_child_after does NOT unparent, so focus and
         * caret survive — the whole reason move_child exists. Sibling
         * from the (already spliced) child vector, like op_insert_child. */
        GtkWidget *sibling = NULL;
        if (index > 0) {
            uint32_t prev_id = GPOINTER_TO_UINT(g_ptr_array_index(p->children, index - 1));
            CzNode *prev = cz_lookup(ad, prev_id);
            g_return_if_fail(prev != NULL);
            sibling = prev->slot != NULL ? prev->slot : prev->outer;
        }
        gtk_box_reorder_child_after(GTK_BOX(p->inner), c->outer, sibling);
    }
}

static void child_vector_remove(CzNode *p, uint32_t child_id) {
    for (guint i = 0; i < p->children->len; i++) {
        if (GPOINTER_TO_UINT(g_ptr_array_index(p->children, i)) == child_id) {
            g_ptr_array_remove_index(p->children, i);
            return;
        }
    }
    g_warning("compoze_gtk: remove_child: %u not in %u's child vector",
              child_id, p->node_id);
}

static void op_remove_child(CompozeGtk *ad, uint32_t parent_id, uint32_t child_id) {
    CzNode *p = cz_lookup(ad, parent_id);
    CzNode *c = cz_lookup(ad, child_id);
    g_return_if_fail(p != NULL && c != NULL);

    if (p->kind == COMPOZE_KIND_SELECT || c->kind == COMPOZE_KIND_OPTION) {
        child_vector_remove(p, child_id);
        c->parent_id = 0;
        rebuild_select(ad, p);
        return;
    }

    if (GTK_IS_LIST_BOX(p->inner)) {
        gtk_list_box_remove(GTK_LIST_BOX(p->inner), c->slot);
        c->slot = NULL; /* the row is gone; c->outer survives on our ref */
    } else {
        gtk_box_remove(GTK_BOX(p->inner), c->outer);
    }
    child_vector_remove(p, child_id);
    c->parent_id = 0;
}

/* ---- op: destroy_node -------------------------------------------------------
 * Recursive over the adapter's OWN child vector: GTK's refcounting drops
 * the widget subtree on unparent, but every CzNode record, its handler
 * connections, option_id strings and model refs are ours to free. The
 * stream guarantees remove-before-destroy. */

static void op_destroy_node(CompozeGtk *ad, uint32_t node_id) {
    CzNode *n = cz_lookup(ad, node_id);
    if (n == NULL)
        return;
    for (guint i = 0; i < n->children->len; i++)
        op_destroy_node(ad, GPOINTER_TO_UINT(g_ptr_array_index(n->children, i)));
    if (ad->root_id == node_id)
        ad->root_id = 0;
    g_hash_table_remove(ad->nodes, GUINT_TO_POINTER(node_id)); /* -> cz_node_free */
}

/* ---- op: set_prop ----------------------------------------------------------- */

static const char *const text_style_classes[5] = {
    NULL,         /* 0 body: no class */
    "title-2",    /* 1 heading */
    "monospace",  /* 2 mono */
    "error",      /* 3 err */
    "dim-label",  /* 4 muted */
};

static void set_text_style(CzNode *n, int64_t style) {
    for (int i = 1; i < 5; i++)
        gtk_widget_remove_css_class(n->outer, text_style_classes[i]);
    if (style >= 1 && style <= 4)
        gtk_widget_add_css_class(n->outer, text_style_classes[style]);
}

/* Button tone -> GTK's stock semantic classes, swap-exclusive like
 * set_text_style: 1=primary -> suggested-action, 2=destructive ->
 * destructive-action, 0=normal -> neither. */
static const char *const tone_classes[3] = {
    NULL, "suggested-action", "destructive-action",
};

static void set_button_tone(CzNode *n, int64_t tone) {
    for (int i = 1; i < 3; i++)
        gtk_widget_remove_css_class(n->outer, tone_classes[i]);
    if (tone >= 1 && tone <= 2)
        gtk_widget_add_css_class(n->outer, tone_classes[tone]);
}

static void set_entry_value(CzNode *n, const char *value) {
    GtkEditable *ed = GTK_EDITABLE(n->outer);
    /* GUARD (b): a controlled input echoes every keystroke back through
     * the core as a value set_prop. Writing the identical text anyway
     * resets the caret to 0 on every keystroke — compare first and skip;
     * on a genuine change, save and restore the cursor position. */
    if (strcmp(gtk_editable_get_text(ed), value) == 0)
        return;
    int pos = gtk_editable_get_position(ed);
    /* GUARD (a): set_text re-fires "changed"; unblocked, that dispatches
     * TEXT_CHANGED back into the core from inside apply — an infinite
     * feedback loop. */
    block_handlers(n);
    gtk_editable_set_text(ed, value);
    gtk_editable_set_position(ed, pos);
    unblock_handlers(n);
}

static void op_set_prop_str(CompozeGtk *ad, uint32_t node_id, uint16_t key,
                            const char *s) {
    CzNode *n = cz_lookup(ad, node_id);
    g_return_if_fail(n != NULL);

    switch ((compoze_prop_key)key) {
    case COMPOZE_PROP_LABEL:
        switch (n->kind) {
        case COMPOZE_KIND_BUTTON:
            gtk_button_set_label(GTK_BUTTON(n->outer), s);
            break;
        case COMPOZE_KIND_TOGGLE:
            gtk_check_button_set_label(GTK_CHECK_BUTTON(n->outer), s);
            break;
        case COMPOZE_KIND_OPTION: {
            g_free(n->opt_label);
            n->opt_label = g_strdup(s);
            CzNode *sel = cz_lookup(ad, n->parent_id);
            if (sel != NULL)
                rebuild_select(ad, sel);
            break;
        }
        default:
            break;
        }
        break;
    case COMPOZE_PROP_VALUE:
        if (n->kind == COMPOZE_KIND_TEXT)
            gtk_label_set_text(GTK_LABEL(n->outer), s);
        else if (n->kind == COMPOZE_KIND_TEXT_FIELD)
            set_entry_value(n, s);
        break;
    case COMPOZE_PROP_PLACEHOLDER:
        gtk_entry_set_placeholder_text(GTK_ENTRY(n->outer), s);
        break;
    case COMPOZE_PROP_TITLE:
        gtk_frame_set_label(GTK_FRAME(n->outer), s);
        break;
    case COMPOZE_PROP_SELECTED_ID: {
        g_free(n->selected_id);
        n->selected_id = g_strdup(s);
        /* GUARD (a): set_selected re-fires notify::selected. */
        block_handlers(n);
        reassert_selection(ad, n);
        unblock_handlers(n);
        break;
    }
    case COMPOZE_PROP_OPTION_ID: {
        g_free(n->opt_id);
        n->opt_id = g_strdup(s);
        CzNode *sel = cz_lookup(ad, n->parent_id);
        if (sel != NULL)
            rebuild_select(ad, sel);
        break;
    }
    default:
        g_warning("compoze_gtk: str prop %u on kind %u ignored", key, n->kind);
        break;
    }
}

static void op_set_prop_int(CompozeGtk *ad, uint32_t node_id, uint16_t key,
                            int64_t ival) {
    CzNode *n = cz_lookup(ad, node_id);
    g_return_if_fail(n != NULL);

    switch ((compoze_prop_key)key) {
    case COMPOZE_PROP_CHECKED:
        /* GUARD (a): set_active re-fires "toggled" — unblocked, the echo
         * of the app's own state change loops forever. */
        block_handlers(n);
        gtk_check_button_set_active(GTK_CHECK_BUTTON(n->outer), ival != 0);
        unblock_handlers(n);
        break;
    case COMPOZE_PROP_ENABLED:
        gtk_widget_set_sensitive(n->outer, ival != 0);
        break;
    case COMPOZE_PROP_SPACING:
        gtk_box_set_spacing(GTK_BOX(n->outer), (int)ival);
        break;
    case COMPOZE_PROP_KEYBOARD:
        gtk_entry_set_input_purpose(GTK_ENTRY(n->outer),
                                    ival == 1 ? GTK_INPUT_PURPOSE_NUMBER
                                    : ival == 2 ? GTK_INPUT_PURPOSE_DIGITS
                                                : GTK_INPUT_PURPOSE_FREE_FORM);
        break;
    case COMPOZE_PROP_STYLE:
        set_text_style(n, ival);
        break;
    case COMPOZE_PROP_PADDING:
        /* GTK4 widgets have no padding API; margins on the box inset it
         * in its slot — the same trick make_section() uses for its 6px
         * chrome. Visually equivalent for a stack container. */
        gtk_widget_set_margin_top(n->outer, (int)ival);
        gtk_widget_set_margin_bottom(n->outer, (int)ival);
        gtk_widget_set_margin_start(n->outer, (int)ival);
        gtk_widget_set_margin_end(n->outer, (int)ival);
        break;
    case COMPOZE_PROP_TONE:
        set_button_tone(n, ival);
        break;
    default:
        g_warning("compoze_gtk: int prop %u on kind %u ignored", key, n->kind);
        break;
    }
}

/* ---- the drain loop ---------------------------------------------------------- */

static void apply_op(CompozeGtk *ad, const uint8_t *buf, const compoze_op *op) {
    switch ((compoze_opcode)op->opcode) {
    case COMPOZE_OP_CREATE_NODE:
        op_create_node(ad, op->node, op->key);
        break;
    case COMPOZE_OP_DESTROY_NODE:
        op_destroy_node(ad, op->node);
        break;
    case COMPOZE_OP_INSERT_CHILD:
        op_insert_child(ad, op->parent, op->node, op->index);
        break;
    case COMPOZE_OP_REMOVE_CHILD:
        op_remove_child(ad, op->parent, op->node);
        break;
    case COMPOZE_OP_MOVE_CHILD:
        op_move_child(ad, op->parent, op->node, op->index);
        break;
    case COMPOZE_OP_SET_PROP_STR: {
        /* Strings are NOT NUL-terminated: (str_off, str_len) from the
         * start of the drained buffer. Always g_strndup. */
        char *s = g_strndup((const char *)buf + op->str_off, op->str_len);
        op_set_prop_str(ad, op->node, op->key, s);
        g_free(s);
        break;
    }
    case COMPOZE_OP_SET_PROP_INT:
        op_set_prop_int(ad, op->node, op->key, op->ival);
        break;
    case COMPOZE_OP_SET_PROP_BOOL:
        op_set_prop_int(ad, op->node, op->key, op->ival);
        break;
    case COMPOZE_OP_SET_ROOT: {
        CzNode *n = cz_lookup(ad, op->node);
        g_return_if_fail(n != NULL);
        ad->root_id = op->node;
        gtk_window_set_child(ad->win, n->outer);
        break;
    }
    default:
        g_error("compoze_gtk: unknown opcode %u (protocol drift?)", op->opcode);
    }
}

static void apply_pending(CompozeGtk *ad) {
    if (ad->applying)
        return;
    ad->applying = TRUE;

    uint32_t len = compoze_ops_len(ad->handle);
    const uint8_t *buf = compoze_ops_ptr(ad->handle);
    if (buf != NULL && len >= sizeof(compoze_header)) {
        /* The drained buffer has no alignment guarantee: memcpy the
         * header and each 32-byte record into locals, never cast. */
        compoze_header hdr;
        memcpy(&hdr, buf, sizeof hdr);
        if (hdr.magic != COMPOZE_MAGIC)
            g_error("compoze_gtk: bad op buffer magic 0x%08x", hdr.magic);
        for (uint32_t i = 0; i < hdr.op_count; i++) {
            compoze_op op = compoze_op_at(buf, i);
            apply_op(ad, buf, &op);
        }
    }
    /* Apply-then-consume before any other compoze call on this handle:
     * the pointer is invalid after the next call in. */
    compoze_ops_consume(ad->handle);

    ad->applying = FALSE;
}

/* ---- public surface ------------------------------------------------------------ */

CompozeGtk *compoze_gtk_attach(compoze_handle h, GtkWindow *win) {
    /* Protocol identity: the one guard against layout drift between the
     * Zig encoder and this decoder. */
    if (compoze_op_record_size() != 32)
        g_error("compoze_gtk: op record size %u != 32 — header/encoder drift",
                compoze_op_record_size());
    if (compoze_abi_version() != 2)
        g_error("compoze_gtk: abi version %u != 2 — rebuild against the new header",
                compoze_abi_version());

    CompozeGtk *ad = g_new0(CompozeGtk, 1);
    ad->handle = h;
    ad->win = win;
    ad->nodes = g_hash_table_new_full(g_direct_hash, g_direct_equal,
                                      NULL, cz_node_free);

    /* The usual order is mount-then-attach, so the mount frame is already
     * pending: apply it now so the host never touches the op buffer. */
    if (compoze_ops_len(h) > 0)
        apply_pending(ad);
    return ad;
}

void compoze_gtk_pump(CompozeGtk *ad) {
    if (compoze_tick(ad->handle))
        apply_pending(ad);
}

void compoze_gtk_detach(CompozeGtk *ad) {
    if (ad->root_id != 0)
        op_destroy_node(ad, ad->root_id);
    g_hash_table_destroy(ad->nodes); /* frees any never-rooted stragglers */
    g_free(ad);
}

/* ---- debug tree dump ------------------------------------------------------------ */

static const char *const kind_names[10] = {
    "column", "row", "scroll", "section", "text",
    "button", "text_field", "toggle", "select", "option",
};

static void dump_node(CompozeGtk *ad, uint32_t id, int depth, FILE *out) {
    CzNode *n = cz_lookup(ad, id);
    if (n == NULL)
        return;
    fprintf(out, "%*s%s#%u", depth * 2, "",
            n->kind < 10 ? kind_names[n->kind] : "?", id);
    switch ((compoze_node_kind)n->kind) {
    case COMPOZE_KIND_COLUMN:
    case COMPOZE_KIND_ROW:
        fprintf(out, " spacing=%d", gtk_box_get_spacing(GTK_BOX(n->outer)));
        break;
    case COMPOZE_KIND_SECTION: {
        const char *t = gtk_frame_get_label(GTK_FRAME(n->outer));
        fprintf(out, " title=\"%s\"", t != NULL ? t : "");
        break;
    }
    case COMPOZE_KIND_TEXT:
        fprintf(out, " value=\"%s\"", gtk_label_get_text(GTK_LABEL(n->outer)));
        break;
    case COMPOZE_KIND_BUTTON: {
        const char *l = gtk_button_get_label(GTK_BUTTON(n->outer));
        fprintf(out, " label=\"%s\"%s", l != NULL ? l : "",
                gtk_widget_get_sensitive(n->outer) ? "" : " disabled");
        break;
    }
    case COMPOZE_KIND_TEXT_FIELD:
        fprintf(out, " value=\"%s\"",
                gtk_editable_get_text(GTK_EDITABLE(n->outer)));
        break;
    case COMPOZE_KIND_TOGGLE: {
        const char *l = gtk_check_button_get_label(GTK_CHECK_BUTTON(n->outer));
        fprintf(out, " label=\"%s\" checked=%d", l != NULL ? l : "",
                gtk_check_button_get_active(GTK_CHECK_BUTTON(n->outer)) ? 1 : 0);
        break;
    }
    case COMPOZE_KIND_SELECT:
        fprintf(out, " selected_id=\"%s\" options=%u",
                n->selected_id != NULL ? n->selected_id : "",
                n->option_ids->len);
        break;
    case COMPOZE_KIND_OPTION:
        fprintf(out, " option_id=\"%s\" label=\"%s\"",
                n->opt_id != NULL ? n->opt_id : "",
                n->opt_label != NULL ? n->opt_label : "");
        break;
    default:
        break;
    }
    fputc('\n', out);
    for (guint i = 0; i < n->children->len; i++)
        dump_node(ad, GPOINTER_TO_UINT(g_ptr_array_index(n->children, i)),
                  depth + 1, out);
}

void compoze_gtk_dump_tree(CompozeGtk *ad, FILE *out) {
    if (ad->root_id == 0) {
        fprintf(out, "(no root)\n");
        return;
    }
    dump_node(ad, ad->root_id, 0, out);
}
