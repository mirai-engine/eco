// SDL's AppIndicator backend has no primary activation callback. Plasma dispatches
// Activate here and consumes the separate com.canonical.dbusmenu tree on right click.
#include <gio/gio.h>
#include <libdbusmenu-glib/server.h>
#include <libdbusmenu-glib/menuitem.h>
#include <string.h>

#define ITEM "org.kde.StatusNotifierItem"
#define WATCHER "org.kde.StatusNotifierWatcher"
#define PATH "/StatusNotifierItem"

typedef struct {
    GDBusConnection *bus;
    guint registration, watch;
    DbusmenuServer *menu;
    DbusmenuMenuitem *toggle, *server, *desktop;
    guint8 pixels[32*32*4];
    gint action;
    gboolean present;
} Indicator;

static const char xml[] =
    "<node><interface name='" ITEM "'>"
    "<property name='Category' type='s' access='read'/>"
    "<property name='Id' type='s' access='read'/>"
    "<property name='Title' type='s' access='read'/>"
    "<property name='Status' type='s' access='read'/>"
    "<property name='IconName' type='s' access='read'/>"
    "<property name='IconPixmap' type='a(iiay)' access='read'/>"
    "<property name='ItemIsMenu' type='b' access='read'/>"
    "<property name='Menu' type='o' access='read'/>"
    "<method name='Activate'><arg type='i'/><arg type='i'/></method>"
    "<method name='SecondaryActivate'><arg type='i'/><arg type='i'/></method>"
    "<method name='ContextMenu'><arg type='i'/><arg type='i'/></method>"
    "<signal name='NewIcon'/></interface></node>";

static GVariant *property(GDBusConnection *bus, const char *sender, const char *path,
                          const char *iface, const char *key, GError **error, gpointer data) {
    Indicator *s = data;
    if (!strcmp(key, "Category")) return g_variant_new_string("ApplicationStatus");
    if (!strcmp(key, "Id")) return g_variant_new_string("eco-tray");
    if (!strcmp(key, "Title")) return g_variant_new_string("Eco");
    if (!strcmp(key, "Status")) return g_variant_new_string("Active");
    if (!strcmp(key, "ItemIsMenu")) return g_variant_new_boolean(FALSE);
    if (!strcmp(key, "Menu")) return g_variant_new_object_path("/Menu");
    if (!strcmp(key, "IconPixmap")) {
        GVariant *bytes = g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, s->pixels, sizeof(s->pixels), 1);
        GVariant *icon = g_variant_new("(ii@ay)", 32, 32, bytes);
        return g_variant_new_array(NULL, &icon, 1);
    }
    return g_variant_new_string("");
}

static void activate(GDBusConnection *bus, const char *sender, const char *path,
                     const char *iface, const char *method, GVariant *args,
                     GDBusMethodInvocation *call, gpointer data) {
    ((Indicator *)data)->action = 1;
    g_dbus_method_invocation_return_value(call, NULL);
}

static void appeared(GDBusConnection *bus, const char *name, const char *owner, gpointer data) {
    ((Indicator *)data)->present = TRUE;
    g_dbus_connection_call(bus, owner, "/StatusNotifierWatcher", WATCHER,
        "RegisterStatusNotifierItem", g_variant_new("(s)", PATH), NULL,
        G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL, NULL);
}

static void vanished(GDBusConnection *bus, const char *name, gpointer data) {
    ((Indicator *)data)->present = FALSE;
}

Indicator *eco_sni_open(void) {
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (!bus) return NULL;
    Indicator *s = g_new0(Indicator, 1);
    s->bus = bus;
    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(xml, NULL);
    static const GDBusInterfaceVTable ops = {.method_call = activate, .get_property = property};
    s->registration = g_dbus_connection_register_object(bus, PATH, node->interfaces[0],
                                                       &ops, s, NULL, NULL);
    g_dbus_node_info_unref(node);
    if (!s->registration) { g_object_unref(bus); g_free(s); return NULL; }
    s->menu = dbusmenu_server_new("/Menu");
    s->watch = g_bus_watch_name_on_connection(bus, WATCHER, G_BUS_NAME_WATCHER_FLAGS_NONE,
                                              appeared, vanished, s, NULL);
    return s;
}

static void clicked(DbusmenuMenuitem *item, guint timestamp, gpointer data) {
    ((Indicator *)data)->action = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(item), "action"));
}

static DbusmenuMenuitem *add(Indicator *s, DbusmenuMenuitem *parent, const char *label, int action) {
    DbusmenuMenuitem *item = dbusmenu_menuitem_new();
    dbusmenu_menuitem_property_set(item, DBUSMENU_MENUITEM_PROP_LABEL, label);
    if (action) {
        g_object_set_data(G_OBJECT(item), "action", GINT_TO_POINTER(action));
        g_signal_connect(item, DBUSMENU_MENUITEM_SIGNAL_ITEM_ACTIVATED, G_CALLBACK(clicked), s);
    }
    dbusmenu_menuitem_child_append(parent, item);
    g_object_unref(item);
    return item;
}

void eco_sni_update(Indicator *s, const guint32 *pixels, const char *toggle, const char *server,
                    const char **hosts, int count, int hosts_changed) {
    if (!s) return;
    for (int i = 0; i < 1024; i++) {
        guint32 argb = GUINT32_TO_BE(pixels[i]);
        memcpy(s->pixels + 4*i, &argb, 4);
    }
    g_dbus_connection_emit_signal(s->bus, NULL, PATH, ITEM, "NewIcon", NULL, NULL);
    // Plasma can send a click using the ID it received before a status change.
    if (!s->desktop) {
        DbusmenuMenuitem *root = dbusmenu_menuitem_new();
        s->toggle = add(s, root, toggle, 1);
        s->server = add(s, root, server, 2);
        s->desktop = add(s, root, "Control Desktop", 0);
        add(s, root, "Quit", 3);
        dbusmenu_server_set_root(s->menu, root);
        g_object_unref(root);
    } else {
        dbusmenu_menuitem_property_set(s->toggle, DBUSMENU_MENUITEM_PROP_LABEL, toggle);
        dbusmenu_menuitem_property_set(s->server, DBUSMENU_MENUITEM_PROP_LABEL, server);
        if (!hosts_changed) return;
        g_list_free_full(dbusmenu_menuitem_take_children(s->desktop), g_object_unref);
    }
    dbusmenu_menuitem_property_set_bool(s->desktop, DBUSMENU_MENUITEM_PROP_ENABLED, count > 0);
    for (int i = 0; i < count; i++) add(s, s->desktop, hosts[i], 4+i);
}

int eco_sni_poll(Indicator *s) {
    if (!s) return -1;
    for (int i = 0; i < 32 && g_main_context_iteration(NULL, FALSE); ++i) {}
    int action = s->action;
    s->action = 0;
    return action ? action : s->present ? 0 : -1;
}

void eco_sni_close(Indicator *s) {
    if (!s) return;
    g_bus_unwatch_name(s->watch);
    g_dbus_connection_unregister_object(s->bus, s->registration);
    g_object_unref(s->menu);
    g_object_unref(s->bus);
    g_free(s);
}
