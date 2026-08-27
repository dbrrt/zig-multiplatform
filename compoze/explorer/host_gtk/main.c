/*
 * The component explorer's Linux host: a GTK4 application that owns nothing
 * but a window, a compoze handle, and the 50 ms pump — all UI structure
 * comes from the app's view() through the op stream, applied by the
 * app-agnostic adapter in compoze/adapters/gtk4. Modeled on the ledger
 * GTK shell's main()/activate() shape.
 */
#include "../../adapters/gtk4/compoze_gtk.h"

typedef struct {
    compoze_handle handle;
    CompozeGtk *adapter;
    GtkWidget *window;
    guint pump_source;
} Host;

static gboolean pump(gpointer user_data) {
    Host *host = user_data;
    compoze_gtk_pump(host->adapter);
    return G_SOURCE_CONTINUE;
}

static void on_window_destroy(GtkWidget *widget, gpointer user_data) {
    (void)widget;
    Host *host = user_data;
    host->window = NULL;
    if (host->pump_source != 0) {
        g_source_remove(host->pump_source);
        host->pump_source = 0;
    }
}

static void activate(GtkApplication *app, gpointer user_data) {
    Host *host = user_data;
    if (host->window != NULL) { /* second launch: raise, don't rebuild */
        gtk_window_present(GTK_WINDOW(host->window));
        return;
    }
    GtkWidget *window = gtk_application_window_new(app);
    host->window = window;
    g_signal_connect(window, "destroy", G_CALLBACK(on_window_destroy), host);
    gtk_window_set_title(GTK_WINDOW(window), "compoze explorer");
    gtk_window_set_default_size(GTK_WINDOW(window), 960, 700);

    compoze_mount(host->handle); /* ops now pending; attach applies them */
    host->adapter = compoze_gtk_attach(host->handle, GTK_WINDOW(window));
    host->pump_source = g_timeout_add(50, pump, host);

    gtk_window_present(GTK_WINDOW(window));
}

int main(int argc, char **argv) {
    Host host = {0};
    if (compoze_init(&host.handle) != COMPOZE_OK) {
        g_printerr("compoze_init failed\n");
        return 1;
    }
    GtkApplication *app = gtk_application_new("org.zmp.CompozeExplorer",
                                              G_APPLICATION_DEFAULT_FLAGS);
    g_signal_connect(app, "activate", G_CALLBACK(activate), &host);
    int status = g_application_run(G_APPLICATION(app), argc, argv);
    g_object_unref(app);

    if (host.adapter != NULL)
        compoze_gtk_detach(host.adapter);
    compoze_release(host.handle);
    return status;
}
