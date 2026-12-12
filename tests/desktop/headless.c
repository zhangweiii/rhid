// Minimal private xdg-shell v6 parent display for a nested Hyprland. No physical
// outputs, input backends, or connection to the logged-in user's compositor.
#define WLR_USE_UNSTABLE
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wlr/backend/headless.h>
#include <wlr/render/allocator.h>
#include <wlr/render/wlr_renderer.h>
#include <wlr/types/wlr_output.h>
#include <wlr/types/wlr_subcompositor.h>
#include <wlr/types/wlr_xdg_shell.h>

static struct wlr_xdg_toplevel *window;
static struct wl_event_source *timer;

static void commit(struct wl_listener *listener, void *data) {
    if (window->base->initial_commit) {
        wlr_xdg_toplevel_set_size(window, 1000, 720);
        wlr_xdg_toplevel_set_activated(window, true);
    }
}

static struct wl_listener on_commit = {.notify = commit};
static void closed(struct wl_listener *listener, void *data) {
    wl_list_remove(&on_commit.link);
    wl_list_remove(&listener->link);
    window = NULL;
}

static struct wl_listener on_close = {.notify = closed};
static void opened(struct wl_listener *listener, void *data) {
    if (window) return;
    window = data;
    wl_signal_add(&window->base->surface->events.commit, &on_commit);
    wl_signal_add(&window->events.destroy, &on_close);
}

static struct wl_listener on_open = {.notify = opened};
static int frame(void *unused) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (window) wlr_surface_send_frame_done(window->base->surface, &now);
    wl_event_source_timer_update(timer, 16);
    return 0;
}

int main(void) {
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    if (!runtime || strncmp(runtime, "/tmp/rhid-hl.", 13)) return 1;
    struct wl_display *display = wl_display_create();
    struct wl_event_loop *loop = wl_display_get_event_loop(display);
    struct wlr_backend *backend = wlr_headless_backend_create(loop);
    struct wlr_renderer *renderer = wlr_renderer_autocreate(backend);
    if (!renderer || !wlr_renderer_init_wl_display(renderer, display)) return 2;
    struct wlr_allocator *allocator = wlr_allocator_autocreate(backend, renderer);
    wlr_compositor_create(display, 6, renderer);
    wlr_subcompositor_create(display);
    struct wlr_xdg_shell *shell = wlr_xdg_shell_create(display, 6);
    wl_signal_add(&shell->events.new_toplevel, &on_open);
    struct wlr_seat *seat = wlr_seat_create(display, "seat0");
    wlr_seat_set_capabilities(seat, WL_SEAT_CAPABILITY_KEYBOARD | WL_SEAT_CAPABILITY_POINTER);
    if (!wlr_backend_start(backend)) return 3;
    struct wlr_output *output = wlr_headless_add_output(backend, 1000, 720);
    if (!allocator || !output || !wlr_output_init_render(output, allocator, renderer)) return 4;
    wlr_output_create_global(output, display);
    timer = wl_event_loop_add_timer(loop, frame, NULL);
    wl_event_source_timer_update(timer, 16);
    if (wl_display_add_socket(display, "wayland-0") != 0) return 5;
    wl_display_run(display);
}
