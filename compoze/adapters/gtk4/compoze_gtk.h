/*
 * compoze GTK4 adapter — public surface.
 *
 * App-agnostic: the adapter knows the 10 compoze node kinds and nothing
 * about any particular app. A host does:
 *
 *   compoze_handle h;
 *   compoze_init(&h);
 *   compoze_mount(h);
 *   CompozeGtk *ad = compoze_gtk_attach(h, window);  // applies pending
 *                                                    // (mount) ops
 *   g_timeout_add(50, ..., call compoze_gtk_pump(ad));
 *
 * compoze_gtk_attach asserts the wire protocol identity
 * (compoze_op_record_size() == 32, compoze_abi_version() == 1) and, if
 * ops are already pending on the handle (the usual mount-before-attach
 * order), applies them immediately — so the host never touches the op
 * buffer itself.
 *
 * compoze_gtk_pump drives app-side async work: it calls compoze_tick and
 * applies any resulting ops. Input events are handled internally — the
 * adapter connects the GTK signals itself and feeds
 * compoze_dispatch_event, applying the resulting ops synchronously.
 *
 * compoze_gtk_detach frees every adapter-side node record and the
 * adapter itself. It does not release the compoze handle and does not
 * destroy the window — both belong to the host.
 */
#ifndef COMPOZE_GTK_H
#define COMPOZE_GTK_H

#include "../../abi/compoze_abi.h"

#include <gtk/gtk.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CompozeGtk CompozeGtk;

CompozeGtk *compoze_gtk_attach(compoze_handle h, GtkWindow *win);
void compoze_gtk_pump(CompozeGtk *ad);
void compoze_gtk_detach(CompozeGtk *ad);

/* Debug/e2e aid: prints an indented text tree (kind names + key props)
 * of the adapter's registry, walking from the current root. */
void compoze_gtk_dump_tree(CompozeGtk *ad, FILE *out);

#ifdef __cplusplus
}
#endif

#endif /* COMPOZE_GTK_H */
