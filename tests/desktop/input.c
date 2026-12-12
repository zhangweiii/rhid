// Virtual pointer and physical keyboard for the private headless fixtures.
#include <xkbcommon/xkbcommon.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wayland-client.h>

static const struct wl_message events[] = {
    {"motion", "uff", NULL}, {"motion_absolute", "uuuuu", NULL},
    {"button", "uuu", NULL}, {"axis", "uuf", NULL}, {"frame", "", NULL},
};
static const struct wl_interface pointer = {"zwlr_virtual_pointer_v1", 1, 5, events, 0, NULL};
static const struct wl_interface *types[] = {&wl_seat_interface, &pointer};
static const struct wl_message create[] = {{"create_virtual_pointer", "?on", types}};
static const struct wl_interface manager = {"zwlr_virtual_pointer_manager_v1", 1, 1, create, 0, NULL};
static struct wl_proxy *device;

static const struct wl_message keys[] = {
    {"keymap", "uhu", NULL}, {"key", "uuu", NULL}, {"modifiers", "uuuu", NULL},
};
static const struct wl_interface keyboard = {"zwp_virtual_keyboard_v1", 1, 3, keys, 0, NULL};
static const struct wl_interface *key_types[] = {&wl_seat_interface, &keyboard};
static const struct wl_message new_keyboard[] = {{"create_virtual_keyboard", "on", key_types}};
static const struct wl_interface keyboards = {"zwp_virtual_keyboard_manager_v1", 1, 1, new_keyboard, 0, NULL};
static struct wl_proxy *keyboard_manager, *kbd;
static struct wl_seat *seat;

static int configure_keyboard(void) {
    kbd = wl_proxy_marshal_constructor(keyboard_manager, 0, &keyboard, seat, NULL);
    struct xkb_context *context = xkb_context_new(0);
    struct xkb_rule_names names = {.layout = "us"};
    struct xkb_keymap *map = xkb_keymap_new_from_names(context, &names, 0);
    if (!map) return 0;
    char *text = xkb_keymap_get_as_string(map, XKB_KEYMAP_FORMAT_TEXT_V1);
    unsigned size = strlen(text) + 1;
    FILE *file = tmpfile();
    if (!file || fwrite(text, 1, size, file) != size || fflush(file)) return 0;
    wl_proxy_marshal(kbd, 0, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fileno(file), size);
    fclose(file);
    free(text);
    xkb_keymap_unref(map);
    xkb_context_unref(context);
    return 1;
}

static void add(void *data, struct wl_registry *registry, uint32_t id, const char *name, uint32_t version) {
    if (!strcmp(name, "wl_seat")) seat = wl_registry_bind(registry, id, &wl_seat_interface, 1);
    if (!strcmp(name, keyboards.name)) keyboard_manager = wl_registry_bind(registry, id, &keyboards, 1);
    if (strcmp(name, manager.name) == 0) {
        struct wl_proxy *proxy = wl_registry_bind(registry, id, &manager, 1);
        device = wl_proxy_marshal_constructor(proxy, 0, &pointer, NULL, NULL);
    }
}
static void remove_global(void *data, struct wl_registry *registry, uint32_t id) {}

int main(void) {
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    const char *display = getenv("WAYLAND_DISPLAY");
    if (!runtime || (strncmp(runtime, "/tmp/rhid-headless.", 19) && strncmp(runtime, "/tmp/rhid-hl.", 13)) ||
        !display || strncmp(display, "wayland-", 8) || strchr(display, '/')) return 1;
    struct wl_display *conn = wl_display_connect(NULL);
    if (!conn) return 2;
    struct wl_registry *registry = wl_display_get_registry(conn);
    struct wl_registry_listener listener = {add, remove_global};
    wl_registry_add_listener(registry, &listener, NULL);
    wl_display_roundtrip(conn);
    if (!device || !seat || !keyboard_manager || !configure_keyboard()) return 3;

    int key;
    unsigned time = 100;
    while ((key = getchar()) != EOF) {
        time += 10;
        switch (key) {
            case 'k': {
                unsigned code, down, mods;
                if (scanf("%u,%u,%u;", &code, &down, &mods) != 3) return 5;
                wl_proxy_marshal(kbd, 1, time, code, down);
                wl_proxy_marshal(kbd, 2, mods, 0, 0, 0);
                break;
            }
            case 'p': {
                unsigned x, y;
                if (scanf("%u,%u", &x, &y) != 2 || x >= 1000 || y >= 720) return 5;
                wl_proxy_marshal(device, 1, time, x, y, 1000, 720);
                break;
            }
            case 'a': wl_proxy_marshal(device, 1, time, 850, 200, 1000, 720); break;
            case 'm': wl_proxy_marshal(device, 0, time, wl_fixed_from_int(20), wl_fixed_from_int(-15)); break;
            case 'd': case 'u': wl_proxy_marshal(device, 2, time, 272, key == 'd'); break;
            default: return 4;
        }
        wl_proxy_marshal(device, 4);
        if (wl_display_roundtrip(conn) < 0) return 5;
    }
    wl_display_disconnect(conn);
    return 0;
}
