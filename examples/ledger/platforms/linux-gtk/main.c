/*
 * The Linux desktop shell: a GTK4 application consuming the SAME native
 * static library (libledger_core.a) that conformance.c tests, through the
 * same real C ABI (zmp_abi.h) — the "one directory under
 * examples/<domain>/platforms/ per host language" rule, instantiated for the C
 * host that a Linux desktop app actually is.
 *
 * Where conformance.c proves the ABI's semantics, this program proves its
 * ergonomics: a real GUI event loop (GLib's), real user-driven call
 * ordering, and the native callback path (`zmp_ledger_set_listener` with
 * a genuine C function pointer, `zmp_ledger_settle` with a completion
 * callback) instead of the wasm-only polling/sync workarounds.
 *
 * Threading model — why no cross-thread marshaling appears below:
 * the core spawns no threads. Listener callbacks fire synchronously on
 * whatever thread made the mutating call, and settle completions fire
 * from inside zmp_run_event_loop() on whatever thread calls it (the
 * event loop is a synchronous FIFO drain). This app makes every zmp call
 * from the GTK main thread and pumps zmp_run_event_loop() from a GLib
 * timeout — the "platform-appropriate scheduler" zmp_abi.h asks a real
 * native build to supply — so every callback lands on the GTK main
 * thread and may touch widgets directly. If the runtime ever grows a
 * threaded reactor backend, completion delivery moves off this thread
 * and these callbacks will need g_idle_add marshaling.
 */
#include "zmp_abi.h"
#include <gtk/gtk.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

/* Exported by lib.zig but (deliberately) not part of the generated
 * zmp_abi.h surface — it's the fingerprint OF that surface. A generated
 * binding compares it against its manifest's abi_hash; this hand-written
 * shell just reports it at startup. */
extern uint64_t zmp_abi_hash(void);

/* The app owns the roster because there is no "list people" ABI call and
 * the UI needs one anyway (the people list, the payer dropdown, the split
 * checkboxes, iterating balances). The core copies the strings it keeps,
 * so these heap copies are for the app's own use, not to satisfy a borrow
 * — which is why the GTK shell never noticed that ledger.zig's addPerson
 * used to store the caller's pointers instead of duping them. Swift did:
 * see examples/ledger/platforms/ios. Freed at exit. */
typedef struct {
    char *id;
    char *name;
} PersonRec;

typedef struct {
    zmp_handle handle;
    GPtrArray *people;       /* PersonRec*, owned */
    GPtrArray *split_checks; /* GtkCheckButton*, parallel to people */

    GtkWidget *window;
    guint pump_source; /* the GLib tick driving zmp_run_event_loop() */

    GtkWidget *name_entry;
    GtkStringList *payer_model;
    GtkWidget *payer_dropdown;
    GtkWidget *currency_dropdown;
    GtkWidget *amount_spin;
    GtkWidget *split_box;
    GtkWidget *people_list;
    GtkWidget *balances_list;
    GtkWidget *settle_button;
    GtkWidget *receipt_label;
    GtkWidget *status_label;
    GtkTextBuffer *log_buffer;
} App;

/* NULL-terminated for gtk_drop_down_new_from_strings; index order matches
 * the zmp_currency enum values 0/1/2. */
static const char *const currency_names[] = { "USD", "EUR", "CHF", NULL };

static const char *error_message(zmp_ledger_error err) {
    switch (err) {
        case ZMP_LEDGER_OK: return "ok";
        case ZMP_LEDGER_ERR_UNKNOWN_PERSON: return "unknown person";
        case ZMP_LEDGER_ERR_CURRENCY_MISMATCH: return "currency mismatch";
        case ZMP_LEDGER_ERR_INSUFFICIENT_FUNDS: return "insufficient funds";
        case ZMP_LEDGER_ERR_ALREADY_SETTLED: return "already settled";
    }
    return "unknown error";
}

static zmp_person person_wire(const PersonRec *rec) {
    zmp_person p;
    p.id_ptr = (const uint8_t *)rec->id;
    p.id_len = strlen(rec->id);
    p.display_name_ptr = (const uint8_t *)rec->name;
    p.display_name_len = strlen(rec->name);
    return p;
}

static char *format_money(const zmp_money *m) {
    return g_strdup_printf("%s%lld.%02lld %s",
                           m->cents < 0 ? "-" : "",
                           (long long)(llabs(m->cents) / 100),
                           (long long)(llabs(m->cents) % 100),
                           currency_names[m->currency]);
}

static void log_line(App *app, const char *line) {
    GtkTextIter end;
    gtk_text_buffer_get_end_iter(app->log_buffer, &end);
    gtk_text_buffer_insert(app->log_buffer, &end, line, -1);
    gtk_text_buffer_insert(app->log_buffer, &end, "\n", 1);
}

static void set_status(App *app, const char *msg) {
    gtk_label_set_text(GTK_LABEL(app->status_label), msg);
}

static void clear_list_box(GtkListBox *list) {
    GtkListBoxRow *row;
    while ((row = gtk_list_box_get_row_at_index(list, 0)) != NULL)
        gtk_list_box_remove(list, GTK_WIDGET(row));
}

/* Driven by the sync-event listener, never directly by a button handler:
 * the UI reacts to what the core says happened, not to its own clicks. */
static void refresh_balances(App *app) {
    clear_list_box(GTK_LIST_BOX(app->balances_list));
    for (guint i = 0; i < app->people->len; i++) {
        PersonRec *rec = g_ptr_array_index(app->people, i);
        zmp_person p = person_wire(rec);
        zmp_money balance;
        char *text;
        if (zmp_ledger_balance_of(app->handle, &p, &balance) == ZMP_LEDGER_OK) {
            char *money = format_money(&balance);
            text = g_strdup_printf("%s: %s", rec->name, money);
            g_free(money);
        } else {
            text = g_strdup_printf("%s: ?", rec->name);
        }
        gtk_list_box_append(GTK_LIST_BOX(app->balances_list), gtk_label_new(text));
        g_free(text);
    }
}

static gboolean refresh_balances_idle(gpointer user_data) {
    refresh_balances(user_data);
    return G_SOURCE_REMOVE;
}

/* Fires synchronously on the GTK main thread (see the threading comment
 * at the top). `event` and every pointer inside it are stack-lived in
 * the core's bridge — anything kept past this return must be copied,
 * which the g_strdup_printf formatting below does implicitly.
 *
 * MUST NOT call back into this handle: lib.zig holds the handle's lock
 * across the whole exported call (zmp_ledger_add_expense -> lock ->
 * addExpense -> this listener), and that lock is not recursive, so a
 * zmp_ledger_balance_of() from here self-deadlocks the UI. Hence the
 * balance refresh goes through g_idle_add: it runs on the next main-loop
 * iteration, once the call that fired this event has returned and
 * released the lock. Pure GTK work (the log line) is fine inline. */
static void on_sync_event(const zmp_sync_event *event, void *ctx) {
    App *app = ctx;
    char *line;
    if (event->tag == ZMP_SYNC_EVENT_EXPENSE_ADDED) {
        char *money = format_money(&event->amount);
        line = g_strdup_printf("expense_added: %.*s paid %s",
                               (int)event->by.display_name_len,
                               (const char *)event->by.display_name_ptr,
                               money);
        g_free(money);
    } else {
        char *net = format_money(&event->receipt.net);
        line = g_strdup_printf("settled: %.*s (net %s)",
                               (int)event->receipt.settlement_id_len,
                               (const char *)event->receipt.settlement_id_ptr,
                               net);
        g_free(net);
    }
    log_line(app, line);
    g_free(line);
    g_idle_add(refresh_balances_idle, app);
}

/* Delivered from inside zmp_run_event_loop() by the pump below — GTK
 * main thread, one tick after the Settle click at the latest.
 *
 * Also runs with the handle's lock held (ledger.zig's settle task holds
 * the guard across future.resolve, and zmp.Future.resolve fires waiters
 * inline), so the same rule as on_sync_event applies: widgets only, no
 * zmp_ledger_* call for this handle from in here. */
static void on_settle_done(zmp_ledger_error err, const zmp_receipt *receipt, void *ctx) {
    App *app = ctx;
    /* Re-enable so a second click can demonstrate the AlreadySettled path. */
    gtk_widget_set_sensitive(app->settle_button, TRUE);
    if (err != ZMP_LEDGER_OK) {
        char *msg = g_strdup_printf("settle failed: %s", error_message(err));
        gtk_label_set_text(GTK_LABEL(app->receipt_label), msg);
        g_free(msg);
        return;
    }
    char *net = format_money(&receipt->net);
    char *msg = g_strdup_printf("receipt %.*s — settled at %lld, net %s",
                                (int)receipt->settlement_id_len,
                                (const char *)receipt->settlement_id_ptr,
                                (long long)receipt->settled_at_unix_ms,
                                net);
    gtk_label_set_text(GTK_LABEL(app->receipt_label), msg);
    g_free(msg);
    g_free(net);
}

static gboolean pump_zmp(gpointer user_data) {
    (void)user_data;
    zmp_run_event_loop();
    return G_SOURCE_CONTINUE;
}

/* Shared by the button's "clicked" and the entry's "activate" (Enter),
 * hence the unused widget argument — the entry is on `app`. */
static void on_add_person(GtkWidget *source, gpointer user_data) {
    (void)source;
    App *app = user_data;
    GtkWidget *entry = app->name_entry;
    const char *name = gtk_editable_get_text(GTK_EDITABLE(entry));
    if (name[0] == '\0') {
        set_status(app, "enter a name first");
        return;
    }
    PersonRec *rec = g_new0(PersonRec, 1);
    rec->id = g_ascii_strdown(name, -1);
    rec->name = g_strdup(name);

    zmp_person p = person_wire(rec);
    zmp_ledger_error err = zmp_ledger_add_person(app->handle, &p);
    if (err != ZMP_LEDGER_OK) {
        set_status(app, error_message(err));
        g_free(rec->id);
        g_free(rec->name);
        g_free(rec);
        return;
    }
    g_ptr_array_add(app->people, rec);
    gtk_list_box_append(GTK_LIST_BOX(app->people_list), gtk_label_new(rec->name));
    gtk_string_list_append(app->payer_model, rec->name);
    if (app->people->len == 1)
        gtk_drop_down_set_selected(GTK_DROP_DOWN(app->payer_dropdown), 0);

    GtkWidget *check = gtk_check_button_new_with_label(rec->name);
    gtk_check_button_set_active(GTK_CHECK_BUTTON(check), TRUE);
    gtk_box_append(GTK_BOX(app->split_box), check);
    g_ptr_array_add(app->split_checks, check);

    gtk_editable_set_text(GTK_EDITABLE(entry), "");
    refresh_balances(app);
    set_status(app, "");
}

/* GtkWidget rather than GtkButton for symmetry with on_add_person; the
 * expense form submits from its button only (GtkSpinButton consumes
 * Enter to commit its own value). */
static void on_add_expense(GtkWidget *source, gpointer user_data) {
    (void)source;
    App *app = user_data;
    guint payer_idx = gtk_drop_down_get_selected(GTK_DROP_DOWN(app->payer_dropdown));
    if (payer_idx == GTK_INVALID_LIST_POSITION || payer_idx >= app->people->len) {
        set_status(app, "add a person first");
        return;
    }

    /* Read the text the user can actually see: gtk_spin_button_get_value()
     * returns the last *committed* value, so digits typed without
     * pressing Enter/Tab would silently submit the previous amount. */
    const char *amount_text = gtk_editable_get_text(GTK_EDITABLE(app->amount_spin));
    /* Integer cents from the start — a demo about deterministic
     * semantics shouldn't smuggle float drift across the boundary. */
    double value = g_strtod(amount_text, NULL);
    zmp_money amount;
    amount.cents = (int64_t)llround(value * 100.0);
    amount.currency = (zmp_currency)gtk_drop_down_get_selected(GTK_DROP_DOWN(app->currency_dropdown));
    if (amount.cents <= 0) {
        set_status(app, "amount must be positive");
        return;
    }

    zmp_person *split = g_new(zmp_person, app->people->len);
    size_t split_len = 0;
    for (guint i = 0; i < app->people->len; i++) {
        GtkCheckButton *check = g_ptr_array_index(app->split_checks, i);
        if (gtk_check_button_get_active(check))
            split[split_len++] = person_wire(g_ptr_array_index(app->people, i));
    }
    if (split_len == 0) {
        set_status(app, "pick at least one person to split among");
        g_free(split);
        return;
    }

    zmp_person paid_by = person_wire(g_ptr_array_index(app->people, payer_idx));
    zmp_ledger_error err = zmp_ledger_add_expense(app->handle, &paid_by, &amount, split, split_len);
    g_free(split);
    set_status(app, err == ZMP_LEDGER_OK ? "" : error_message(err));
    /* No balance refresh here: the sync-event listener already did it,
     * synchronously, before add_expense even returned. */
}

static void on_settle(GtkButton *button, gpointer user_data) {
    App *app = user_data;
    gtk_widget_set_sensitive(GTK_WIDGET(button), FALSE);
    gtk_label_set_text(GTK_LABEL(app->receipt_label), "settling…");
    /* Returns immediately; on_settle_done fires from the pump. That gap
     * is the async boundary, visible at UI level. */
    zmp_ledger_settle(app->handle, on_settle_done, app);
}

static GtkWidget *titled_frame(const char *title, GtkWidget *child) {
    GtkWidget *frame = gtk_frame_new(title);
    gtk_widget_set_margin_top(child, 6);
    gtk_widget_set_margin_bottom(child, 6);
    gtk_widget_set_margin_start(child, 6);
    gtk_widget_set_margin_end(child, 6);
    gtk_frame_set_child(GTK_FRAME(frame), child);
    return frame;
}

/* Stop pumping once the window is gone: the handle is released in main()
 * after the loop returns, and a re-activation must not leave a stale
 * tick behind. */
static void on_window_destroy(GtkWidget *widget, gpointer user_data) {
    (void)widget;
    App *app = user_data;
    app->window = NULL;
    if (app->pump_source != 0) {
        g_source_remove(app->pump_source);
        app->pump_source = 0;
    }
}

static void activate(GtkApplication *gtk_app, gpointer user_data) {
    App *app = user_data;

    /* A second launch re-signals `activate` on the primary instance;
     * one ledger handle means one window, so just raise the existing
     * one rather than building a second UI over the same state. */
    if (app->window != NULL) {
        gtk_window_present(GTK_WINDOW(app->window));
        return;
    }

    GtkWidget *window = gtk_application_window_new(gtk_app);
    app->window = window;
    g_signal_connect(window, "destroy", G_CALLBACK(on_window_destroy), app);
    gtk_window_set_title(GTK_WINDOW(window), "ZMP Ledger");
    gtk_window_set_default_size(GTK_WINDOW(window), 720, 560);

    GtkWidget *columns = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_set_margin_top(columns, 12);
    gtk_widget_set_margin_bottom(columns, 12);
    gtk_widget_set_margin_start(columns, 12);
    gtk_widget_set_margin_end(columns, 12);

    /* -- left column: people + expense form ----------------------------- */
    GtkWidget *left = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_set_hexpand(left, TRUE);

    GtkWidget *people_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    app->people_list = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(app->people_list), GTK_SELECTION_NONE);
    gtk_box_append(GTK_BOX(people_box), app->people_list);
    GtkWidget *person_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    GtkWidget *name_entry = gtk_entry_new();
    app->name_entry = name_entry;
    gtk_entry_set_placeholder_text(GTK_ENTRY(name_entry), "Name");
    gtk_widget_set_hexpand(name_entry, TRUE);
    g_signal_connect(name_entry, "activate", G_CALLBACK(on_add_person), app);
    GtkWidget *add_person_btn = gtk_button_new_with_label("Add person");
    g_signal_connect(add_person_btn, "clicked", G_CALLBACK(on_add_person), app);
    gtk_box_append(GTK_BOX(person_row), name_entry);
    gtk_box_append(GTK_BOX(person_row), add_person_btn);
    gtk_box_append(GTK_BOX(people_box), person_row);
    gtk_box_append(GTK_BOX(left), titled_frame("People", people_box));

    GtkWidget *expense_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    app->payer_model = gtk_string_list_new(NULL);
    app->payer_dropdown = gtk_drop_down_new(G_LIST_MODEL(app->payer_model), NULL);
    gtk_box_append(GTK_BOX(expense_box), gtk_label_new("Paid by:"));
    gtk_box_append(GTK_BOX(expense_box), app->payer_dropdown);
    GtkWidget *amount_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    app->amount_spin = gtk_spin_button_new_with_range(0.0, 1000000.0, 0.5);
    gtk_spin_button_set_digits(GTK_SPIN_BUTTON(app->amount_spin), 2);
    gtk_widget_set_hexpand(app->amount_spin, TRUE);
    /* No Enter-to-submit here: GtkSpinButton consumes Enter to commit
     * its value, so the button below is the expense form's only submit
     * (unlike the single-field name entry above). */
    app->currency_dropdown = gtk_drop_down_new_from_strings(currency_names);
    gtk_box_append(GTK_BOX(amount_row), app->amount_spin);
    gtk_box_append(GTK_BOX(amount_row), app->currency_dropdown);
    gtk_box_append(GTK_BOX(expense_box), gtk_label_new("Amount:"));
    gtk_box_append(GTK_BOX(expense_box), amount_row);
    gtk_box_append(GTK_BOX(expense_box), gtk_label_new("Split among:"));
    app->split_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 3);
    gtk_box_append(GTK_BOX(expense_box), app->split_box);
    GtkWidget *add_expense_btn = gtk_button_new_with_label("Add expense");
    g_signal_connect(add_expense_btn, "clicked", G_CALLBACK(on_add_expense), app);
    gtk_box_append(GTK_BOX(expense_box), add_expense_btn);
    app->status_label = gtk_label_new("");
    gtk_widget_add_css_class(app->status_label, "error");
    gtk_box_append(GTK_BOX(expense_box), app->status_label);
    gtk_box_append(GTK_BOX(left), titled_frame("Add expense", expense_box));

    /* -- right column: balances + settle + activity log ------------------ */
    GtkWidget *right = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_set_hexpand(right, TRUE);

    app->balances_list = gtk_list_box_new();
    gtk_list_box_set_selection_mode(GTK_LIST_BOX(app->balances_list), GTK_SELECTION_NONE);
    gtk_box_append(GTK_BOX(right), titled_frame("Balances", app->balances_list));

    GtkWidget *settle_box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    app->settle_button = gtk_button_new_with_label("Settle");
    g_signal_connect(app->settle_button, "clicked", G_CALLBACK(on_settle), app);
    app->receipt_label = gtk_label_new("");
    gtk_label_set_wrap(GTK_LABEL(app->receipt_label), TRUE);
    gtk_box_append(GTK_BOX(settle_box), app->settle_button);
    gtk_box_append(GTK_BOX(settle_box), app->receipt_label);
    gtk_box_append(GTK_BOX(right), titled_frame("Settlement", settle_box));

    GtkWidget *log_view = gtk_text_view_new();
    gtk_text_view_set_editable(GTK_TEXT_VIEW(log_view), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(log_view), FALSE);
    app->log_buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(log_view));
    GtkWidget *log_scroll = gtk_scrolled_window_new();
    gtk_widget_set_vexpand(log_scroll, TRUE);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(log_scroll), log_view);
    gtk_box_append(GTK_BOX(right), titled_frame("Activity (sync events)", log_scroll));

    gtk_box_append(GTK_BOX(columns), left);
    gtk_box_append(GTK_BOX(columns), right);
    gtk_window_set_child(GTK_WINDOW(window), columns);

    zmp_ledger_set_listener(app->handle, on_sync_event, app);
    app->pump_source = g_timeout_add(50, pump_zmp, app);

    gtk_window_present(GTK_WINDOW(window));
}

static void free_person(gpointer data) {
    PersonRec *rec = data;
    g_free(rec->id);
    g_free(rec->name);
    g_free(rec);
}

int main(int argc, char **argv) {
    App app = {0};
    app.people = g_ptr_array_new_with_free_func(free_person);
    app.split_checks = g_ptr_array_new();

    g_print("zmp_abi_hash: %016llx\n", (unsigned long long)zmp_abi_hash());

    zmp_ledger_error err = zmp_ledger_init((const uint8_t *)"desktop-demo", 12, &app.handle);
    if (err != ZMP_LEDGER_OK) {
        g_printerr("zmp_ledger_init failed: %s\n", error_message(err));
        return 1;
    }

    GtkApplication *gtk_app = gtk_application_new("org.zmp.LedgerDemo", G_APPLICATION_DEFAULT_FLAGS);
    g_signal_connect(gtk_app, "activate", G_CALLBACK(activate), &app);
    int status = g_application_run(G_APPLICATION(gtk_app), argc, argv);
    g_object_unref(gtk_app);

    zmp_ledger_release(app.handle);
    g_ptr_array_unref(app.split_checks);
    g_ptr_array_unref(app.people);
    return status;
}
