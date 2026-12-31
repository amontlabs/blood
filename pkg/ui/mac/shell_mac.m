// In-process native macOS Shell for ui (pkg/ui/mac/shell_mac.m):
// - Real NSWindow (fullSizeContentView, unified transparent titlebar, native traffic lights, native
//   full screen) titled with the caller's title, or a borderless non-activating floating NSPanel
// - Carbon system-wide hotkeys, delivered as UI_EV_HOTKEY events
// - Real NSVisualEffectView behind the leading `sidebar_w` points the host presents with (none at 0)
// - Native glass behind the whole window (blood_ui_set_glass): NSGlassEffectView on macOS 26 and
//   later, found at run time so any SDK builds it, a behind-window NSVisualEffectView before, and a
//   frosted NSVisualEffectView under it
// - External texture slots an app binds live textures to (blood_mac_set_external_texture)
// - Real NSMenu named for the app: App (Quit), Edit (Undo/Redo/Cut/Copy/Paste/Select All),
//   View (Enter Full Screen), and Window (Minimize/Zoom/Close)
// - inLiveResize synchronous presentsWithTransaction = YES (steady state async)
// - CADisplayLink paused automatically when any_active == false (0 wakeups idle!)
// - Headless offscreen Metal mode (--headless-render <png> [--frames N]); silent/inbox-only by
//   default, or driven by a fixed smoke script when BLOOD_UI_HEADLESS_SCRIPT=1 (never wakes displays!)
//
// G5 landed, but an @export takes scalars only and cannot reach the Blood host it steps (ui.md G9),
// so the Blood-owned poll loop drains this inbox; NSWindow/NSView callbacks will call
// blood_ui_step(host) once G9 lands. HostEvent, QuadInst, ImageInst and TextRun keep the layouts
// ui_types.h derives from pkg/ui/gpu_abi.blood.
#if !__has_feature(objc_arc)
#error "pkg/ui/mac requires -fobjc-arc"
#endif
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CATransaction.h>
#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "ui_abi.h"
#include "../ui_host_table.h"
#include "../ui_shell_core.h"
#include "../ui_ime.h"
#include "../ui_inbox.h"

#define INBOX_CAP 256
#define BENCH_MAX 512
#define MAX_HOTKEYS 32
#define UI_OVERLAY_INLINE_CAP 32u
#define UI_TEXT_CTX_MAX_BYTES 1048576u
#define UI_TEXT_CTX_KEEP_CAP  4096u
#define UI_HEADLESS_CLIP_MAX  (16uLL * 1024uLL * 1024uLL)
#define UI_EMBED_WEBVIEW_CAP  16u
#define UI_EMBED_URL_MAX      65536uLL
// Max lead accepted from CADisplayLink.targetTimestamp ahead of mach_absolute_time (covers 24-120 Hz
// displays with triple buffering while rejecting stale or bogus post-sleep/mock timestamps).
#define UI_DISPLAY_LINK_MAX_LEAD_NS 100000000uLL

typedef struct {
    float x;
    float y;
    float w;
    float h;
} UiOverlayRect;
// 'BlUI': base signature for the per-shell/per-generation Carbon hotkey tags below.
#define HOTKEY_SIGNATURE 0x426C5549u

// Process-wide sequence so every shell and every adopt generation owns a distinct non-zero OSType
// signature: stale deliveries from a prior generation never match, and never fall through into a
// sibling shell that registered the same hotkey id.
static _Atomic uint32_t g_hotkey_sig_seq = 0u;
static OSType mac_next_hotkey_signature(void) {
    uint32_t sig = 0u;
    do {
        uint32_t seq = atomic_fetch_add_explicit(&g_hotkey_sig_seq, 1u, memory_order_relaxed);
        sig = (uint32_t)HOTKEY_SIGNATURE + seq;
    } while (sig == 0u);
    return (OSType)sig;
}

@class UiAppDelegate;
@class UiWinDelegate;

// One registered hotkey; a headless host keeps the id with no Carbon ref.
typedef struct HotkeySlot {
    bool           used;
    uint32_t       id;
    EventHotKeyRef ref;
} HotkeySlot;

// The WKNavigationAction and WKWebView methods the shell calls. WebKit is loaded at runtime, so
// apps that never embed a web view do not link it.
@protocol UiWkNavActionLike <NSObject>
@property (nonatomic, readonly, copy) NSURLRequest *request;
@end

@protocol UiWkWebViewLike <NSObject>
- (id)initWithFrame:(NSRect)frame configuration:(id)configuration;
- (id)loadRequest:(NSURLRequest *)request;
- (BOOL)canGoBack;
- (BOOL)canGoForward;
- (id)goBack;
- (id)goForward;
- (id)reload;
- (void)stopLoading;
@property (nonatomic, readonly, copy) NSURL *URL;
@property (nonatomic, weak) id navigationDelegate;
@end

// One hosted web view: free when id is 0. url is the last URL the app asked for, NULL before one.
typedef struct UiEmbedWebViewSlot {
    uint64_t  id;
    NSView   *view;
    char     *url;
    uint64_t  url_len;
} UiEmbedWebViewSlot;

typedef struct MacShell {
    bool               headless;
    bool               custom_headless;
    const char        *png_path;
    int                script_step;
    // How many events the headless script runs before it quits.
    int                script_len;
    // Finite poll limit from --frames N in silent headless mode (0 = unlimited).
    int                max_frames;
    bool               headless_daemon;

    uint64_t           handle;
    bool               is_panel;
    bool               is_overlay;
    bool               no_key;
    bool               ignores_mouse;
    bool               activating;
    bool               tabbed;
    // Guarded by s->mu: last [NSApp isFullKeyboardAccessEnabled] emitted in UI_EV_FOCUS bit 0.
    bool               last_fka;
    bool               fka_synced;
    int32_t            launch_prev_pid;
    bool               changing_policy;
    bool               screen_share_private;
    bool               dock_icon_visible;
    bool               has_origin;
    float              win_x;
    float              win_y;
    // NSWindow.delegate does not own it: this field does, until blood_ui_close.
    UiWinDelegate     *delegate;
    NSWindow          *window;
    NSVisualEffectView *vibrancy;
    NSView            *content_bg;
    NSView            *metal_view;
    // Lazily created transparent CAMetalLayer above hosted sibling NSViews. Once
    // overlay_hits_explicit is set via blood_ui_set_overlay_hits, only overlay_hits_* capture
    // input while decorative blocks_input: false overlays keep painting on top.
    NSView            *overlay_metal_view;
    // Guarded by s->mu: logical-point overlay hit rects (inline up to UI_OVERLAY_INLINE_CAP).
    UiOverlayRect      overlay_hits_inline[UI_OVERLAY_INLINE_CAP];
    UiOverlayRect     *overlay_hits_heap;
    uint32_t           overlay_hits_len;
    uint32_t           overlay_hits_blocking;
    bool               overlay_hits_explicit;
    // Main-thread-only: true while pointer hover last routed to a hosted sibling (latches one leave event).
    bool               pointer_on_sibling;
    // Left-button drag owner latched at LeftMouseDown (main thread only): 0 none, 1 Blood, 2 hosted sibling, 3 context menu.
    uint8_t            left_drag_owner;
    NSView            *left_drag_sibling;
    // Right-button owner latched at RightMouseDown (main thread only): 0 none, 1 Blood, 2 hosted sibling, 3 context menu.
    uint8_t            right_mouse_owner;
    // Middle-button drag owner latched at OtherMouseDown (buttonNumber == 2, main thread only): 0 none, 1 Blood, 2 hosted sibling.
    uint8_t            middle_drag_owner;
    // Pre-sendEvent inactive state latched for standard-window -[UiMetalView mouseDown:] so
    // AppKit activating the window inside sendEvent: cannot hide an inactive first click.
    bool               has_pending_mouse_down_inactive;
    bool               pending_mouse_down_inactive;
    // Native glass and frost behind the whole window, made the first time blood_ui_set_glass asks
    // for them; glass_native says glass_view is an NSGlassEffectView rather than its fallback.
    NSView            *glass_view;
    NSVisualEffectView *frost_view;
    bool               glass_native;
    bool               theme_light;
    bool               glass_was_active;
    GlassKnobs         glass;
    UiMetal         *metal;
    bool               metal_trace;
    // CADisplayLink instance on macOS 14.0+ (typed as id for pre-14 deployment-target safety).
    id                 display_link;
    bool               link_running;
    bool               in_live_resize;
    bool               in_set_frame_size;
    atomic_bool        sync_next_present;
    bool               shadow_dirty;
    bool               resizing_programmatic;
    float              scale;
    float              ui_scale;
    float              min_w_pt;
    float              min_h_pt;
    uint32_t           w_pt;
    uint32_t           h_pt;
    // The leading width the vibrancy view covers, as the last present asked.
    float              side_w;

    pthread_mutex_t    mu;
    // Serializes a11y readers/update/announce against adopt; lock order is always a11y_mu -> s->mu.
    pthread_mutex_t    a11y_mu;
    pthread_cond_t     cv;
    UiShellCore        core;
    bool               wake_pending;
    bool               fd_overflow;
    bool               quit_pending;
    uint32_t           quit_pending_mods;
    uint64_t           quit_pending_ns;
    int32_t            ev_w_16;
    int32_t            ev_h_16;
    // Latched only by live shells (!s->headless): on_icon_ready returns early on headless shells.
    bool               repaint_pending;
    bool               queued_resize_synthetic;
    HostEvent      inbox[INBOX_CAP];
    uint32_t           inbox_head;
    uint32_t           inbox_tail;
    // Guarded by s->mu: highest timestamp emitted on EV_TICK/EV_RESIZE so frame clocks stay monotonic.
    uint64_t           last_tick_ns;

    EventHandlerRef    hotkey_handler;
    // Carbon EventHotKeyID.signature for this shell/generation; atomic for cross-thread headless adopt.
    _Atomic uint32_t   hotkey_sig;
    HotkeySlot         hotkeys[MAX_HOTKEYS];

    _Atomic uint32_t   cursor_kind;
    UiMacA11y         *a11y;
    UiImeCursor        ime_cursor;
    UiTextContext      text_ctx;
    bool               text_ctx_valid;
    uint8_t           *text_ctx_buf;
    uint32_t           text_ctx_len;
    uint32_t           text_ctx_cap;
    // Last engine-published selection via blood_ui_set_text_context (kept separate from
    // optimistic host mutations so AXSelectedTextChanged still fires when the engine echoes).
    bool               a11y_sel_valid;
    uint64_t           a11y_sel_id;
    uint32_t           a11y_sel_start;
    uint32_t           a11y_sel_end;
    char               ime_preedit[UI_IME_BUF_CAP];
    uint32_t           ime_preedit_len;
    uint32_t           ime_preedit_sel_start;
    uint32_t           ime_preedit_sel_end;
    bool               ime_saved_sel_valid;
    uint32_t           ime_saved_sel_start;
    uint32_t           ime_saved_sel_end;
    UiImeCommitQueue   ime_commits;
    bool               ime_handled_key;
    bool               ime_in_key;
    bool               ime_had_preedit;
    bool               ime_key_repeat;
    // Guarded by s->mu: a headless shell's own UTF-8 clipboard, NULL when empty.
    uint8_t           *headless_clip;
    uint64_t           headless_clip_len;
    // Main thread only: web views mounted between metal_view and overlay_metal_view.
    UiEmbedWebViewSlot embed_webviews[UI_EMBED_WEBVIEW_CAP];

    // Headless telemetry: frames by kind, and Metal submit samples (microseconds).
    uint32_t           paint_n;
    uint32_t           relayout_n;
    uint32_t           rebuild_n;
    uint64_t           metal_us[BENCH_MAX];
    uint32_t           metal_n;
    uint32_t           last_quads;
    uint32_t           last_tris;
    uint32_t           last_icons;
    uint32_t           last_runs;
    uint32_t           last_strokes;
    uint32_t           last_images;
} MacShell;

static UiHostTable     g_shells = UI_HOST_TABLE_INIT;
static UiAppDelegate  *g_app_delegate = nil;
static NSMenu         *g_edit_menu = nil;
static NSMenuItem     *g_close_menu_item = nil;
static bool            g_close_menu_tabbed = false;
static bool            g_close_menu_desired = false;
static bool            g_close_menu_syncing = false;
static void sync_close_menu_item(bool tabbed);
static void sync_close_menu_for_key_window(NSWindow *ignoring);
static bool            g_app_inited = false;
static int32_t         g_launch_prev_pid = 0;
static UiShellWake     g_wake_pending = UI_SHELL_WAKE_INIT;

_Static_assert((UI_COMMIT_COMPOSED & UI_MOD_REPEAT) == 0u, "UI_COMMIT_COMPOSED/UI_MOD_REPEAT overlap");
_Static_assert(((UI_BUTTON_MASK | UI_MOD_INACTIVE | UI_MOD_CLICK_COUNT_MASK)
    & (UI_MOD_CMD | UI_MOD_SHIFT | UI_MOD_OPT | UI_MOD_CTRL | UI_MOD_REPEAT)) == 0u, "pointer-down/mod overlap");
_Static_assert((UI_BUTTON_MASK & UI_MOD_INACTIVE) == 0u && (UI_BUTTON_MASK & UI_MOD_CLICK_COUNT_MASK) == 0u
    && (UI_MOD_INACTIVE & UI_MOD_CLICK_COUNT_MASK) == 0u, "pointer-down bitfield overlap");

static void finish_close_shell(MacShell *s);

static void finish_close_shell_cb(void *ptr) {
    finish_close_shell((MacShell *)ptr);
}

static void wake_shell_for_close(void *ptr) {
    MacShell *s = (MacShell *)ptr;
    if (!s) return;
    // Wake any headless thread blocked inside blood_ui_poll on this shell before draining.
    pthread_mutex_lock(&s->mu);
    (void)ui_shell_core_begin_close(&s->core);
    pthread_cond_broadcast(&s->cv);
    pthread_mutex_unlock(&s->mu);
}

typedef struct LivePollScope {
    UiLiveEventFn fn;
    uint64_t      ctx;
    bool          active;
    bool          in_appkit_send;
    bool          in_callback;
} LivePollScope;

static _Thread_local LivePollScope tl_live_poll = { 0 };

static uint64_t alloc_shell_slot(MacShell *s) {
    uint64_t handle = ui_host_table_alloc(&g_shells, s);
    if (handle != 0uLL) s->handle = handle;
    return handle;
}

// Acquires a scoped borrow on slot `host`, preventing blood_ui_close from destroying `s`
// while cross-thread callers (post_event, reload_shaders, shader_reload_status, etc.) run.
static MacShell *borrow_shell(uint64_t host) {
    return (MacShell *)ui_host_table_borrow(&g_shells, host);
}

static void end_shell_borrow(MacShell *s) {
    if (!s) return;
    ui_host_table_end_borrow(&g_shells, s->handle);
}

static inline void shell_borrow_cleanup(MacShell **sp) {
    if (sp && *sp) {
        end_shell_borrow(*sp);
        *sp = NULL;
    }
}

#define BORROW_SHELL(var, host) \
    MacShell *var __attribute__((cleanup(shell_borrow_cleanup))) = borrow_shell(host)

static bool mac_live_enter(uint64_t host) {
    BORROW_SHELL(s, host);
    return s && ui_shell_core_live_enter(&s->core);
}

static void mac_live_leave(uint64_t host) {
    BORROW_SHELL(s, host);
    if (s) (void)ui_shell_core_live_leave(&s->core);
}

static bool match_live_inbox_pending(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    if (cand->headless) return false;
    pthread_mutex_lock(&cand->mu);
    bool pending = (cand->inbox_head != cand->inbox_tail) || cand->wake_pending || cand->fd_overflow || cand->quit_pending ||
                   (cand->repaint_pending && !ui_shell_core_is_closing(&cand->core) &&
                    ui_shell_core_is_visible(&cand->core) &&
                    cand->ev_w_16 > 0 && cand->ev_h_16 > 0);
    pthread_mutex_unlock(&cand->mu);
    return pending;
}

static bool any_live_inbox_pending(void) {
    return ui_host_table_for_each(&g_shells, match_live_inbox_pending, NULL);
}

static bool match_live_windowed_shell(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    return !cand->headless;
}

static bool any_live_windowed_shell(void) {
    return ui_host_table_for_each(&g_shells, match_live_windowed_shell, NULL);
}

static bool match_headless_inbox_pending(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    pthread_mutex_lock(&cand->mu);
    bool pending = cand->headless && cand->custom_headless &&
                   ((cand->inbox_head != cand->inbox_tail) || cand->wake_pending || cand->fd_overflow || cand->quit_pending);
    pthread_mutex_unlock(&cand->mu);
    return pending;
}

static bool any_headless_inbox_pending(void) {
    return ui_host_table_for_each(&g_shells, match_headless_inbox_pending, NULL);
}

static bool match_scripted_headless(void *ptr, void *ctx) {
    (void)ctx;
    MacShell *cand = (MacShell *)ptr;
    if (!cand->headless) return false;
    pthread_mutex_lock(&cand->mu);
    bool scripted = !cand->custom_headless;
    pthread_mutex_unlock(&cand->mu);
    return scripted;
}

static bool any_scripted_headless(void) {
    return ui_host_table_for_each(&g_shells, match_scripted_headless, NULL);
}

static bool match_shell_nswindow(void *ptr, void *ctx) {
    MacShell *cand = (MacShell *)ptr;
    return !cand->headless && (__bridge void *)cand->window == ctx;
}

// Acquires an active borrow on the live shell owning win and outputs its generation handle.
// Callers must drop the borrow before re-entrant AppKit dispatch and re-borrow by handle afterward.
static MacShell *borrow_shell_for_nswindow(NSWindow *win, uint64_t *handle_out) {
    if (handle_out) *handle_out = 0uLL;
    if (!win) return NULL;
    return (MacShell *)ui_host_table_borrow_matching(
        &g_shells, match_shell_nswindow, (__bridge void *)win, handle_out
    );
}

static uint64_t mac_mono_ns(void) {
    static uint64_t s_numer = 1u;
    static uint64_t s_denom = 1u;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        mach_timebase_info_data_t tb = { 0, 0 };
        if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.numer != 0u && tb.denom != 0u) {
            s_numer = (uint64_t)tb.numer;
            s_denom = (uint64_t)tb.denom;
        }
    });
    uint64_t t = mach_absolute_time();
    return (uint64_t)(((__uint128_t)t * s_numer) / s_denom);
}

static inline uint64_t shell_now_ns(const MacShell *s) {
    (void)s;
    return mac_mono_ns();
}

// Converts a CADisplayLink targetTimestamp (seconds in the mach_absolute_time / CACurrentMediaTime
// domain) to monotonic nanoseconds, falling back to now_ns when non-finite, non-positive, behind
// now_ns, or more than UI_DISPLAY_LINK_MAX_LEAD_NS ahead, and clamping against last_ns.
static inline uint64_t shell_display_link_ns(double target_s, uint64_t now_ns, uint64_t last_ns) {
    uint64_t ts = now_ns;
    if (isfinite(target_s) && target_s > 0.0) {
        double target_ns_d = target_s * 1e9;
        // 0x1p63 is INT64_MAX + 1; every smaller double is <= 2^63 - 1024 and fits in llround.
        if (isfinite(target_ns_d) && target_ns_d > 0.0 && target_ns_d < 0x1p63) {
            uint64_t target_ns = (uint64_t)llround(target_ns_d);
            if (target_ns >= now_ns && (target_ns - now_ns) <= UI_DISPLAY_LINK_MAX_LEAD_NS) {
                ts = target_ns;
            }
        }
    }
    return ts < last_ns ? last_ns : ts;
}

static bool inbox_push_core_locked(MacShell *s, HostEvent ev) {
    // Keep EV_TICK and EV_RESIZE non-decreasing against a prior CADisplayLink targetTimestamp so
    // async wake frames (on_icon_ready same-size EV_RESIZE / on_shader_ready EV_TICK) neither
    // overwrite a newer tick nor get dropped by route_start_dispatch, and modal EV_RESIZE never
    // rewinds live_relayout_apply.
    // Pointer/key events stay on shell_now_ns so rapid input intervals remain distinct.
    bool is_frame_ev = (ev.kind == 1u || ev.kind == 2u);
    if (is_frame_ev && ev.t_ns < s->last_tick_ns) {
        ev.t_ns = s->last_tick_ns;
    }
    if (s->inbox_head != s->inbox_tail) {
        if (ev.kind == 2u) {
            for (uint32_t idx = s->inbox_head; idx != s->inbox_tail; idx = (idx + 1u) % INBOX_CAP) {
                if (s->inbox[idx].kind == 2u && s->inbox[idx].mods == ev.mods) {
                    s->inbox[idx].a = ev.a;
                    s->inbox[idx].b = ev.b;
                    s->inbox[idx].t_ns = ev.t_ns;
                    if (ev.mods == 0u) s->queued_resize_synthetic = false;
                    // Keep queued frame events after the coalesced slot non-decreasing.
                    for (uint32_t j = (idx + 1u) % INBOX_CAP; j != s->inbox_tail; j = (j + 1u) % INBOX_CAP) {
                        if ((s->inbox[j].kind == 1u || s->inbox[j].kind == 2u) && s->inbox[j].t_ns < ev.t_ns) {
                            s->inbox[j].t_ns = ev.t_ns;
                        }
                    }
                    s->last_tick_ns = ev.t_ns;
                    pthread_cond_signal(&s->cv);
                    return true;
                }
            }
        } else if (ev.kind == 1u) {
            uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
            HostEvent *prev = &s->inbox[last];
            if (prev->kind == 1u && prev->mods == ev.mods && prev->a == ev.a && prev->b == ev.b) {
                prev->t_ns = ev.t_ns;
                s->last_tick_ns = ev.t_ns;
                pthread_cond_signal(&s->cv);
                return true;
            }
        } else if (ev.kind == 3u) {
            uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
            HostEvent *prev = &s->inbox[last];
            if (prev->kind == 3u && prev->mods == ev.mods) {
                prev->a = ev.a;
                prev->b = ev.b;
                prev->t_ns = ev.t_ns;
                pthread_cond_signal(&s->cv);
                return true;
            }
        } else if (ev.kind == UI_INBOX_EV_SCROLL) {
            uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
            if (ui_inbox_coalesce_scroll_terminal(&s->inbox[last], ev)) {
                pthread_cond_signal(&s->cv);
                return true;
            }
        }
    }
    uint32_t next = (s->inbox_tail + 1u) % INBOX_CAP;
    if (next == s->inbox_head) {
        if (ev.kind == UI_INBOX_EV_QUIT) return false;
        bool evicted = false;
        if (ui_inbox_is_never_drop(ev.kind)) {
            evicted = ui_inbox_evict_one(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail);
        } else if (ui_inbox_is_scroll_terminal(ev)) {
            evicted = ui_inbox_evict_one_up_to(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail, UI_INBOX_PRIO_SCROLL_BEGAN);
        }
        if (!evicted) return false;
        next = (s->inbox_tail + 1u) % INBOX_CAP;
    }
    if (is_frame_ev) s->last_tick_ns = ev.t_ns;
    if (ev.kind == 2u && ev.mods == 0u) s->queued_resize_synthetic = false;
    s->inbox[s->inbox_tail] = ev;
    s->inbox_tail = next;
    pthread_cond_signal(&s->cv);
    return true;
}

static bool inbox_push_locked(MacShell *s, HostEvent ev) {
    if (ev.kind == UI_INBOX_EV_QUIT) {
        if (!s->quit_pending && inbox_push_core_locked(s, ev)) return true;
        ui_inbox_latch_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, ev.mods, ev.t_ns);
        pthread_cond_signal(&s->cv);
        return true;
    }
    return inbox_push_core_locked(s, ev);
}

static void inbox_drop_resize_locked(MacShell *s) {
    uint32_t dst = s->inbox_head;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        if (s->inbox[src].kind != 2u) {
            if (dst != src) s->inbox[dst] = s->inbox[src];
            dst = (dst + 1u) % INBOX_CAP;
        } else if (s->inbox[src].mods == 0u) {
            s->queued_resize_synthetic = false;
        }
    }
    s->inbox_tail = dst;
}

static uint32_t inbox_free_locked(const MacShell *s) {
    uint32_t used = (s->inbox_tail + INBOX_CAP - s->inbox_head) % INBOX_CAP;
    return (INBOX_CAP - 1u) - used;
}

static bool inbox_tail_is_preedit_clear_locked(const MacShell *s) {
    if (s->inbox_head == s->inbox_tail) return false;
    uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
    return s->inbox[last].kind == UI_EV_PREEDIT && s->inbox[last].mods == 0u;
}

static bool inbox_tail_is_select_locked(const MacShell *s) {
    if (s->inbox_head == s->inbox_tail) return false;
    uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
    return s->inbox[last].kind == UI_EV_SELECT;
}

// Drops every stale non-zero UI_EV_PREEDIT (mods != 0) from s->inbox[head..tail); `mods == 0`
// clear boundaries stay intact. When a dropped preedit was guarded (UI_PREEDIT_GUARDED) and
// immediately preceded by a UI_EV_SELECT (even if unrelated events such as EV_MOVE arrived after
// it), extracts and removes that paired UI_EV_SELECT as well, returning true and storing it in
// *saved_select_out.
static bool inbox_drop_stale_preedit_locked(MacShell *s, HostEvent *saved_select_out) {
    bool has_saved = false;
    HostEvent saved = { 0 };
    uint32_t dst = s->inbox_head;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        HostEvent ev = s->inbox[src];
        if (ev.kind == UI_EV_PREEDIT && ev.mods != 0u) {
            if ((ev.mods & UI_PREEDIT_GUARDED) != 0u && dst != s->inbox_head) {
                uint32_t prev = (dst + INBOX_CAP - 1u) % INBOX_CAP;
                if (s->inbox[prev].kind == UI_EV_SELECT) {
                    saved = s->inbox[prev];
                    has_saved = true;
                    dst = prev;
                }
            }
            continue;
        }
        if (dst != src) s->inbox[dst] = ev;
        dst = (dst + 1u) % INBOX_CAP;
    }
    s->inbox_tail = dst;
    if (has_saved && saved_select_out) *saved_select_out = saved;
    return has_saved;
}

// Purges every queued UI_EV_SELECT and its paired guarded UI_EV_PREEDIT / UI_EV_COMMIT events
// (removing matching entries from s->ime_commits to keep the commit FIFO 1:1, offsetting past any
// already-polled commits still awaiting blood_ui_ime_commit) when focus switches field id or clears.
static void inbox_drop_queued_selects_locked(MacShell *s) {
    uint32_t queued_commits = 0u;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        if (s->inbox[src].kind == UI_EV_COMMIT && s->inbox[src].a > 0) {
            queued_commits++;
        }
    }
    uint32_t commit_idx = (s->ime_commits.count > queued_commits)
        ? (s->ime_commits.count - queued_commits)
        : 0u;
    uint32_t dst = s->inbox_head;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        HostEvent ev = s->inbox[src];
        if (ev.kind == UI_EV_SELECT) {
            continue;
        }
        if (ev.kind == UI_EV_PREEDIT && (ev.mods & UI_PREEDIT_GUARDED) != 0u) {
            continue;
        }
        if (ev.kind == UI_EV_COMMIT && (ev.mods & UI_COMMIT_GUARDED) != 0u) {
            if (ev.a > 0) {
                ui_ime_commit_queue_drop_at(&s->ime_commits, commit_idx);
            }
            continue;
        }
        if (ev.kind == UI_EV_COMMIT && ev.a > 0) {
            commit_idx++;
        }
        if (dst != src) s->inbox[dst] = ev;
        dst = (dst + 1u) % INBOX_CAP;
    }
    s->inbox_tail = dst;
}

static bool inbox_flush_quit_locked(MacShell *s);

// Drops every queued event while folding any EV_QUIT into the latch, then clears
// synthetic-resize/fd-overflow/repaint latches and requeues the latched quit so a new generation
// starts from a clean inbox with quit preserved ahead of the fresh size/focus events.
static void inbox_drop_non_quit_locked(MacShell *s) {
    bool had_pending = s->quit_pending;
    uint32_t saved_mods = s->quit_pending_mods;
    uint64_t saved_ns = s->quit_pending_ns;
    s->quit_pending = false;
    s->quit_pending_mods = 0u;
    s->quit_pending_ns = 0uLL;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        if (s->inbox[src].kind == UI_INBOX_EV_QUIT) {
            ui_inbox_latch_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, s->inbox[src].mods, s->inbox[src].t_ns);
        }
    }
    if (had_pending) {
        ui_inbox_latch_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, saved_mods, saved_ns);
    }
    s->inbox_tail = s->inbox_head;
    s->queued_resize_synthetic = false;
    s->fd_overflow = false;
    s->repaint_pending = false;
    (void)inbox_flush_quit_locked(s);
}

static uint32_t inbox_atomic_group_len_locked(const MacShell *s, uint32_t head) {
    if (head == s->inbox_tail) return 0u;
    HostEvent e0 = s->inbox[head];
    if (e0.kind == UI_EV_PREEDIT && e0.mods == 0u) {
        uint32_t nxt = (head + 1u) % INBOX_CAP;
        if (nxt != s->inbox_tail) {
            HostEvent e1 = s->inbox[nxt];
            if (e1.kind == UI_EV_COMMIT && (e1.mods & UI_COMMIT_COMPOSED) != 0u) {
                uint32_t n = 2u;
                uint32_t cur = (nxt + 1u) % INBOX_CAP;
                while (cur != s->inbox_tail && s->inbox[cur].kind == UI_EV_COMMIT &&
                       (s->inbox[cur].mods & UI_COMMIT_GUARDED) != 0u) {
                    n++;
                    cur = (cur + 1u) % INBOX_CAP;
                }
                return n;
            }
            if (e1.kind == UI_EV_SELECT) {
                uint32_t n = 2u;
                uint32_t cur = (nxt + 1u) % INBOX_CAP;
                if (cur != s->inbox_tail && s->inbox[cur].kind == UI_EV_PREEDIT &&
                    (s->inbox[cur].mods & UI_PREEDIT_GUARDED) != 0u) {
                    return n + 1u;
                }
                while (cur != s->inbox_tail && s->inbox[cur].kind == UI_EV_COMMIT &&
                       (s->inbox[cur].mods & UI_COMMIT_GUARDED) != 0u) {
                    n++;
                    cur = (cur + 1u) % INBOX_CAP;
                }
                return n;
            }
        }
        return 1u;
    }
    if (e0.kind == UI_EV_SELECT) {
        uint32_t n = 1u;
        uint32_t cur = (head + 1u) % INBOX_CAP;
        if (cur != s->inbox_tail && s->inbox[cur].kind == UI_EV_PREEDIT &&
            (s->inbox[cur].mods & UI_PREEDIT_GUARDED) != 0u) {
            return 2u;
        }
        while (cur != s->inbox_tail && s->inbox[cur].kind == UI_EV_COMMIT &&
               (s->inbox[cur].mods & UI_COMMIT_GUARDED) != 0u) {
            n++;
            cur = (cur + 1u) % INBOX_CAP;
        }
        return n;
    }
    return 1u;
}

static uint32_t inbox_pop_paired_locked(MacShell *s, uint64_t written, uint64_t ev_cap, uint32_t slot_budget, bool allow_resize, HostEvent *out) {
    if (slot_budget == 0u || s->inbox_head == s->inbox_tail) return 0u;
    uint32_t head = s->inbox_head;
    if (written >= ev_cap && !(allow_resize && s->inbox[head].kind == 2u)) return 0u;
    uint32_t next = (head + 1u) % INBOX_CAP;
    uint32_t consumed = 1u;
    uint32_t group = inbox_atomic_group_len_locked(s, head);
    if (group > 1u) {
        if (group == 2u &&
            s->inbox[head].kind == UI_EV_PREEDIT && s->inbox[head].mods == 0u &&
            next != s->inbox_tail &&
            s->inbox[next].kind == UI_EV_COMMIT &&
            (s->inbox[next].mods & UI_COMMIT_COMPOSED) != 0u &&
            ev_cap == 1u) {
            if (slot_budget < 2u) return 0u;
            // A 1-event poll buffer cannot return both; COMMIT_COMPOSED clears preedit atomically.
            head = next;
            next = (head + 1u) % INBOX_CAP;
            consumed = 2u;
        } else if (group == 3u && written == 0u && ev_cap == 2u &&
                   s->inbox[head].kind == UI_EV_PREEDIT && s->inbox[head].mods == 0u &&
                   next != s->inbox_tail && s->inbox[next].kind == UI_EV_SELECT) {
            uint32_t third = (next + 1u) % INBOX_CAP;
            if (third != s->inbox_tail && s->inbox[third].kind == UI_EV_COMMIT &&
                (s->inbox[third].mods & UI_COMMIT_COMPOSED) != 0u) {
                if (slot_budget < 3u) return 0u;
                // A 2-event poll buffer drops PREEDIT(0) so [SELECT, COMMIT(COMPOSED)] stays paired.
                head = next;
                next = (head + 1u) % INBOX_CAP;
                consumed = 2u;
            }
        } else if (slot_budget < group) {
            // Leave the atomic IME/select group intact when fewer than `group` slots remain in budget.
            return 0u;
        } else if (written > 0u && (uint64_t)group <= ev_cap && written + (uint64_t)group > ev_cap) {
            // Do not split an atomic group across poll boundaries when it fits in a fresh poll.
            return 0u;
        }
    }
    if (s->inbox[head].kind == 2u && s->inbox[head].mods == 0u) s->queued_resize_synthetic = false;
    *out = s->inbox[head];
    s->inbox_head = next;
    return consumed;
}

static bool inbox_flush_quit_locked(MacShell *s) {
    if (!s->quit_pending) return false;
    if (inbox_push_core_locked(s, (HostEvent){ .kind = UI_INBOX_EV_QUIT, .mods = s->quit_pending_mods, .t_ns = s->quit_pending_ns })) {
        s->quit_pending = false;
        s->quit_pending_mods = 0u;
        s->quit_pending_ns = 0uLL;
        return true;
    }
    return false;
}

static void shell_record_ev_size_locked(MacShell *s, int32_t w16, int32_t h16) {
    if (w16 > 0 && h16 > 0) {
        s->ev_w_16 = w16;
        s->ev_h_16 = h16;
        if (s->queued_resize_synthetic) {
            for (uint32_t idx = s->inbox_head; idx != s->inbox_tail; idx = (idx + 1u) % INBOX_CAP) {
                if (s->inbox[idx].kind == 2u && s->inbox[idx].mods == 0u) {
                    s->inbox[idx].a = w16;
                    s->inbox[idx].b = h16;
                    break;
                }
            }
        }
    }
}

static void shell_record_ev_size(MacShell *s, int32_t w16, int32_t h16) {
    if (!s) return;
    pthread_mutex_lock(&s->mu);
    shell_record_ev_size_locked(s, w16, h16);
    pthread_mutex_unlock(&s->mu);
}

static bool inbox_has_resize_locked(const MacShell *s) {
    for (uint32_t idx = s->inbox_head; idx != s->inbox_tail; idx = (idx + 1u) % INBOX_CAP) {
        if (s->inbox[idx].kind == 2u && s->inbox[idx].mods == 0u) return true;
    }
    return false;
}

static bool shell_queue_repaint_locked(MacShell *s) {
    if (inbox_has_resize_locked(s)) return true;
    if (s->ev_w_16 <= 0 || s->ev_h_16 <= 0) return false;
    if (!inbox_push_locked(s, (HostEvent){ .kind = 2u, .mods = 0u, .a = s->ev_w_16, .b = s->ev_h_16, .t_ns = shell_now_ns(s) })) {
        return false;
    }
    s->queued_resize_synthetic = true;
    return true;
}

static bool inbox_flush_repaint_locked(MacShell *s) {
    if (!s->repaint_pending || ui_shell_core_is_closing(&s->core) || !ui_shell_core_is_visible(&s->core)) return false;
    if (shell_queue_repaint_locked(s)) {
        s->repaint_pending = false;
        return true;
    }
    return false;
}

static uint64_t inbox_drain_locked(MacShell *s, HostEvent *ev_buf, uint64_t ev_cap) {
    (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    uint64_t written = 0u;
    HostEvent ev;
    while (inbox_pop_paired_locked(s, written, ev_cap, INBOX_CAP, false, &ev) > 0u) {
        ev_buf[written++] = ev;
    }
    written = ui_inbox_finish_drain_quit(&s->quit_pending, &s->quit_pending_mods, &s->quit_pending_ns, s->inbox_head, s->inbox_tail, ev_buf, written, ev_cap);
    if (s->quit_pending) (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    return written;
}

static bool inbox_push(MacShell *s, HostEvent ev) {
    if (!s) return false;
    pthread_mutex_lock(&s->mu);
    bool pushed = inbox_push_locked(s, ev);
    pthread_mutex_unlock(&s->mu);
    return pushed;
}

static void inbox_push_quit_mods(MacShell *s, uint32_t mods) {
    pthread_mutex_lock(&s->mu);
    uint64_t ts = shell_now_ns(s);
    // Inbox saturated (or an earlier quit is already latched): inbox_push_locked keeps a single
    // latched EV_QUIT so close/quit requests are never silently dropped while preserving mods.
    (void)inbox_push_locked(s, (HostEvent){ .kind = UI_INBOX_EV_QUIT, .mods = mods, .t_ns = ts });
    pthread_mutex_unlock(&s->mu);
}

static void inbox_push_quit(MacShell *s) {
    inbox_push_quit_mods(s, 0u);
}

static bool dispatch_live_modal_event(MacShell **sp, HostEvent ev) {
    MacShell *s = sp ? *sp : NULL;
    if (!s) return false;
    if (tl_live_poll.active && tl_live_poll.fn && !tl_live_poll.in_callback &&
        (s->in_live_resize || tl_live_poll.in_appkit_send)) {
        uint64_t target_handle = s->handle;
        UiLiveEventFn cb = tl_live_poll.fn;
        uint64_t cb_ctx = tl_live_poll.ctx;
        if (ev.kind == 1u || ev.kind == 2u) {
            pthread_mutex_lock(&s->mu);
            if (ev.t_ns < s->last_tick_ns) ev.t_ns = s->last_tick_ns;
            else s->last_tick_ns = ev.t_ns;
            if (ev.kind == 2u) inbox_drop_resize_locked(s);
            pthread_mutex_unlock(&s->mu);
        }
        bool entered_live = ui_shell_core_live_enter(&s->core);
        end_shell_borrow(s);
        *sp = NULL;
        tl_live_poll.in_callback = true;
        uint64_t handled = cb(target_handle, &ev, cb_ctx);
        tl_live_poll.in_callback = false;
        BORROW_SHELL(after_s, target_handle);
        if (!after_s) return false;
        if (entered_live) (void)ui_shell_core_live_leave(&after_s->core);
        if (handled != 0u) return false;
        return inbox_push(after_s, ev);
    }
    return inbox_push(s, ev);
}

static void post_wakeup_event(void) {
    if (!ui_shell_wake_claim(&g_wake_pending)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ui_shell_wake_clear(&g_wake_pending);
        if (!NSApp) return;
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                           location:NSZeroPoint
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                            subtype:0
                                              data1:0
                                              data2:0];
        if (wake) [NSApp postEvent:wake atStart:NO];
    });
}

static void sync_metal_view_layer(const MacShell *s, NSView *view) {
    if (!s || s->headless || !view) return;
    CALayer *ml = view.layer;
    if ([ml isKindOfClass:[CAMetalLayer class]]) {
        NSSize bsz = view.bounds.size;
        CGFloat pw = round(bsz.width * (CGFloat)s->scale);
        CGFloat ph = round(bsz.height * (CGFloat)s->scale);
        if (pw >= 1.0 && ph >= 1.0) {
            ((CAMetalLayer *)ml).drawableSize = CGSizeMake(pw, ph);
        }
        ml.contentsScale = (CGFloat)s->scale;
    }
}

static void sync_metal_scale(MacShell *s) {
    if (!s || !s->metal) return;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    float eff_scale = s->scale * ui_sc;
    ui_metal_resize(s->metal, s->w_pt, s->h_pt, eff_scale);
    sync_metal_view_layer(s, s->metal_view);
    sync_metal_view_layer(s, s->overlay_metal_view);
}

// The vibrancy view covers the leading side_w points and the opaque backing the rest.
static void layout_backdrop(MacShell *s, NSSize size) {
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    CGFloat side = (CGFloat)(s->side_w * ui_sc);
    if (side > size.width) side = size.width;
    if (side < 0.0) side = 0.0;
    if (s->vibrancy) {
        s->vibrancy.frame = NSMakeRect(0, 0, side, size.height);
        s->vibrancy.hidden = side <= 0.0;
    }
    if (s->content_bg) s->content_bg.frame = NSMakeRect(side, 0, size.width - side, size.height);
}

static CGFloat clamp01(float v) { return !(v > 0.0f) ? 0.0 : (v >= 1.0f ? 1.0 : (CGFloat)v); }

// The glass view: NSGlassEffectView where the running macOS has it (looked up by name, so an
// older SDK still compiles this), else a behind-window NSVisualEffectView in its place.
static void set_glass_kvc_safe(NSView *gv, id value, NSString *key, NSString *setter_name) {
    if (!gv || !key || !setter_name) return;
    SEL setter = NSSelectorFromString(setter_name);
    if (!setter || ![gv respondsToSelector:setter]) return;
    @try {
        [gv setValue:value forKey:key];
    } @catch (NSException *ex) {
        (void)ex;
    }
}

static NSView *make_glass_view(NSRect frame, bool *native) {
    if (@available(macOS 26.0, *)) {
        Class cls = NSClassFromString(@"NSGlassEffectView");
        if (cls && [cls isSubclassOfClass:[NSView class]]) {
            @try {
                NSView *gv = (NSView *)[[cls alloc] initWithFrame:frame];
                if (gv) {
                    *native = true;
                    return gv;
                }
            } @catch (NSException *ex) {
                (void)ex;
            }
        }
    }
    *native = false;
    NSVisualEffectView *v = [[NSVisualEffectView alloc] initWithFrame:frame];
    v.material = NSVisualEffectMaterialPopover;
    v.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    v.state = NSVisualEffectStateActive;
    return v;
}

static void set_content_bg_color(NSView *cbg, bool light) {
    if (!cbg) return;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!srgb) return;
    CGFloat dark_rgba[4]  = {  22.0 / 255.0,  22.0 / 255.0,  24.0 / 255.0, 1.0 };
    CGFloat light_rgba[4] = { 236.0 / 255.0, 236.0 / 255.0, 236.0 / 255.0, 1.0 };
    CGColorRef bg_col = CGColorCreate(srgb, light ? light_rgba : dark_rgba);
    cbg.layer.backgroundColor = bg_col;
    CGColorRelease(bg_col);
    CGColorSpaceRelease(srgb);
}

// Syncs NSWindow chrome (Aqua/DarkAqua), backdrop vibrancy views (VibrantLight/VibrantDark),
// and the opaque content backing to light. Returns true when the window appearance changed.
static bool apply_appearance(MacShell *s, bool light) {
    if (!s || s->headless || !s->window) return false;
    NSAppearanceName win_name = light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua;
    NSAppearanceName vib_name = light ? NSAppearanceNameVibrantLight : NSAppearanceNameVibrantDark;
    NSAppearance *win_ap = [NSAppearance appearanceNamed:win_name];
    NSAppearance *vib_ap = [NSAppearance appearanceNamed:vib_name];
    bool changed = ![s->window.appearance.name isEqualToString:win_name];
    if (changed) s->window.appearance = win_ap;
    if (s->vibrancy && ![s->vibrancy.appearance.name isEqualToString:vib_name]) s->vibrancy.appearance = vib_ap;
    if (s->frost_view && ![s->frost_view.appearance.name isEqualToString:vib_name]) s->frost_view.appearance = vib_ap;
    if (s->glass_view && ![s->glass_view.appearance.name isEqualToString:vib_name]) s->glass_view.appearance = vib_ap;
    if (s->content_bg && (changed || !s->content_bg.layer.backgroundColor)) {
        set_content_bg_color(s->content_bg, light);
    }
    return changed;
}

// Lays s->glass onto the window: glass and frost behind the Metal view at their opacities, tinted
// and rounded, and the opaque backing hidden while either shows.
static void apply_glass(MacShell *s) {
    if (!s || s->headless || !s->window || !s->metal_view) return;
    const GlassKnobs *k = &s->glass;
    CGFloat gop = clamp01(k->glass_opacity);
    CGFloat fop = clamp01(k->frost_opacity);
    bool want_frost = fop > 0.002;
    bool want_glass = gop > 0.002;
    bool want = want_glass || want_frost;
    NSView *root = s->window.contentView;
    if (!root || (!want && !s->glass_view && !s->frost_view)) return;
    NSRect full = root.bounds;
    if (!s->frost_view && want_frost) {
        NSVisualEffectView *fv = [[NSVisualEffectView alloc] initWithFrame:full];
        fv.material = NSVisualEffectMaterialHUDWindow;
        fv.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        fv.state = NSVisualEffectStateActive;
        fv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:fv positioned:NSWindowBelow relativeTo:(s->glass_view ? s->glass_view : s->metal_view)];
        s->frost_view = fv;
    }
    if (!s->glass_view && want_glass) {
        bool native = false;
        NSView *gv = make_glass_view(full, &native);
        gv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:gv positioned:NSWindowBelow relativeTo:s->metal_view];
        s->glass_view = gv;
        s->glass_native = native;
    }
    // Only sync appearance while glass/frost is active; turning glass/frost off restores the window's own theme.
    bool ap_changed = want && apply_appearance(s, k->appearance == GlassAppearance_Light);
    if (!want && s->glass_was_active) {
        ap_changed = apply_appearance(s, s->theme_light);
    }
    s->glass_was_active = want;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    CGFloat radius = (isfinite(k->corner_radius) && k->corner_radius > 0.0f) ? (CGFloat)(k->corner_radius * ui_sc) : 0.0;
    root.wantsLayer = YES;
    root.layer.cornerRadius = radius;
    root.layer.cornerCurve = kCACornerCurveContinuous;
    root.layer.masksToBounds = radius > 0.0;

    if (s->frost_view) {
        s->frost_view.alphaValue = fop;
        s->frost_view.hidden = !want_frost;
    }
    NSView *gv = s->glass_view;
    if (gv) {
        gv.alphaValue = gop;
        gv.hidden = !want_glass;
        NSColor *tint = nil;
        if (k->tint_alpha > 0.002f) {
            uint32_t rgb = k->tint_rgb;
            tint = [NSColor colorWithSRGBRed:(CGFloat)((rgb >> 16) & 0xFFu) / 255.0
                                       green:(CGFloat)((rgb >> 8) & 0xFFu) / 255.0
                                        blue:(CGFloat)(rgb & 0xFFu) / 255.0
                                       alpha:clamp01(k->tint_alpha)];
        }
        if (s->glass_native) {
            // NSGlassEffectView's own properties, set via guarded KVC so no SDK has to declare them
            // and a renamed property never throws an uncaught NSUnknownKeyException.
            Class glass_cls = NSClassFromString(@"NSGlassEffectView");
            if (glass_cls && [gv isKindOfClass:glass_cls]) {
                set_glass_kvc_safe(gv, @(k->style == GlassStyle_Clear ? 1 : 0), @"style", @"setStyle:");
                set_glass_kvc_safe(gv, @(radius), @"cornerRadius", @"setCornerRadius:");
                set_glass_kvc_safe(gv, tint, @"tintColor", @"setTintColor:");
            }
        } else {
            gv.wantsLayer = YES;
            gv.layer.backgroundColor = tint ? tint.CGColor : NULL;
        }
    }
    if (s->vibrancy) s->vibrancy.hidden = want || s->side_w <= 0.0f;
    if (s->content_bg) s->content_bg.hidden = want;
    if (s->is_panel || ap_changed) [s->window invalidateShadow];
}

static void on_icon_ready(void *ctx) {
    MacShell *s = (MacShell *)ctx;
    if (!s || s->headless) return;
    bool wake = false;
    pthread_mutex_lock(&s->mu);
    if (!ui_shell_core_is_closing(&s->core)) {
        if (!ui_shell_core_is_visible(&s->core)) {
            s->repaint_pending = true;
        } else {
            wake = shell_queue_repaint_locked(s);
            if (!wake && s->ev_w_16 > 0 && s->ev_h_16 > 0) s->repaint_pending = true;
        }
    }
    pthread_mutex_unlock(&s->mu);
    if (wake && !tl_live_poll.in_appkit_send) post_wakeup_event();
}

static void on_shader_ready(void *ctx) {
    MacShell *s = (MacShell *)ctx;
    if (!s) return;
    pthread_mutex_lock(&s->mu);
    s->custom_headless = true;
    (void)inbox_push_locked(s, (HostEvent){ .kind = 1u, .mods = 0, .a = 0, .b = 0, .t_ns = shell_now_ns(s) });
    pthread_mutex_unlock(&s->mu);
    if (!s->headless) post_wakeup_event();
}

static void set_display_link_active(MacShell *s, bool active) {
    if (!s || s->headless || !s->display_link) return;
    if (@available(macOS 14.0, *)) {
        CADisplayLink *dl = (CADisplayLink *)s->display_link;
        if (active && !s->link_running) {
            s->link_running = true;
            dl.paused = NO;
        } else if (!active && s->link_running) {
            s->link_running = false;
            dl.paused = YES;
        }
    }
}

// A borderless panel takes key when allowsKey is YES (default), or stays non-key when NO
// (UI_WINDOW_NO_KEY / OverlayHud); it never becomes the app's main window.
@interface UiPanel : NSPanel
@property (nonatomic, assign) BOOL allowsKey;
@end

@implementation UiPanel
- (instancetype)initWithContentRect:(NSRect)contentRect
                          styleMask:(NSWindowStyleMask)style
                            backing:(NSBackingStoreType)backingStoreType
                              defer:(BOOL)flag {
    self = [super initWithContentRect:contentRect styleMask:style backing:backingStoreType defer:flag];
    if (self) _allowsKey = YES;
    return self;
}
- (BOOL)canBecomeKeyWindow { return self.allowsKey; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

static int hotkey_slot(const MacShell *s, uint32_t id) {
    for (int i = 0; i < MAX_HOTKEYS; i++) if (s->hotkeys[i].used && s->hotkeys[i].id == id) return i;
    return -1;
}

static OSStatus on_hotkey(EventHandlerCallRef next, EventRef ev, void *user_data) {
    (void)next;
    MacShell *s = (MacShell *)user_data;
    EventHotKeyID hk;
    memset(&hk, 0, sizeof(hk));
    if (!s || GetEventParameter(ev, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hk), NULL, &hk) != noErr) return eventNotHandledErr;
    // Every shell installs a handler on the one application target: a hotkey another shell (or
    // anything else in the process) registered passes on to the next handler untouched. Each
    // shell/generation owns a distinct signature, so stale events from an earlier generation drop.
    OSType cur_sig = (OSType)atomic_load_explicit(&s->hotkey_sig, memory_order_acquire);
    if (hk.signature != cur_sig || hotkey_slot(s, hk.id) < 0) return eventNotHandledErr;
    inbox_push(s, (HostEvent){ .kind = UI_EV_HOTKEY, .a = (int32_t)hk.id, .t_ns = shell_now_ns(s) });
    post_wakeup_event();
    return noErr;
}

static uint32_t first_scalar(NSString *str);

static void on_a11y_action(void *ctx, uint32_t action, uint64_t node_id) {
    MacShell *s = (MacShell *)ctx;
    if (!s || node_id == 0uLL) return;
    if (action == UI_A11Y_ACT_CANCEL) {
        HostEvent esc = {
            .kind = 7u,
            .mods = 0u,
            .a = UI_KEY_ESCAPE,
            .b = 53,
            .t_ns = shell_now_ns(s),
        };
        inbox_push(s, esc);
        if (!s->headless) post_wakeup_event();
        return;
    }
    HostEvent ev = {
        .kind = UI_EV_A11Y_ACTION,
        .mods = action,
        .a = (int32_t)(uint32_t)(node_id & 0xFFFFFFFFuLL),
        .b = (int32_t)(uint32_t)(node_id >> 32),
        .t_ns = shell_now_ns(s),
    };
    inbox_push(s, ev);
    if (!s->headless) post_wakeup_event();
}

// Encodes an NSString into valid RFC-3629 UTF-8 inside out[0..cap], preserving embedded NULs,
// replacing unpaired UTF-16 surrogates with U+FFFD (1 UTF-16 code unit -> 1 UTF-16 code unit),
// and stopping cleanly before exceeding cap without splitting a multi-byte scalar.
static size_t nsstring_to_utf8(NSString *str, uint8_t *out, size_t cap) {
    if (!str || !out || cap == 0u) return 0u;
    NSUInteger n = str.length;
    size_t pos = 0u;
    for (NSUInteger i = 0; i < n; i++) {
        unichar u = [str characterAtIndex:i];
        uint32_t cp = (uint32_t)u;
        if (u >= 0xD800u && u <= 0xDBFFu) {
            if (i + 1u < n) {
                unichar lo = [str characterAtIndex:i + 1u];
                if (lo >= 0xDC00u && lo <= 0xDFFFu) {
                    cp = 0x10000u + (((uint32_t)u - 0xD800u) << 10) + ((uint32_t)lo - 0xDC00u);
                    i++;
                } else {
                    cp = 0xFFFDu;
                }
            } else {
                cp = 0xFFFDu;
            }
        } else if (u >= 0xDC00u && u <= 0xDFFFu) {
            cp = 0xFFFDu;
        }
        if (cp < 0x80u) {
            if (pos + 1u > cap) break;
            out[pos++] = (uint8_t)cp;
        } else if (cp < 0x800u) {
            if (pos + 2u > cap) break;
            out[pos++] = (uint8_t)(0xC0u | (cp >> 6));
            out[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            if (pos + 3u > cap) break;
            out[pos++] = (uint8_t)(0xE0u | (cp >> 12));
            out[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            out[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else {
            if (pos + 4u > cap) break;
            out[pos++] = (uint8_t)(0xF0u | (cp >> 18));
            out[pos++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
            out[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            out[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        }
    }
    return ui_utf8_clamp(out, pos, cap);
}

// Decodes one RFC-3629 UTF-8 scalar at bytes[i..limit); returns byte length (0 if invalid/incomplete)
// and sets *u16_out to 1 (BMP) or 2 (supplementary surrogate pair).
static uint32_t utf8_scalar_step(const uint8_t *bytes, uint32_t limit, uint32_t i, NSUInteger *u16_out) {
    uint8_t b0 = bytes[i];
    if (b0 < 0x80u) { *u16_out = 1u; return 1u; }
    if (b0 >= 0xC2u && b0 <= 0xDFu) {
        if (i + 2u <= limit && (bytes[i + 1u] & 0xC0u) == 0x80u) { *u16_out = 1u; return 2u; }
        return 0u;
    }
    if (b0 >= 0xE0u && b0 <= 0xEFu) {
        if (i + 3u <= limit) {
            uint8_t b1 = bytes[i + 1u], b2 = bytes[i + 2u];
            if ((b1 & 0xC0u) == 0x80u && (b2 & 0xC0u) == 0x80u &&
                !((b0 == 0xE0u && b1 < 0xA0u) || (b0 == 0xEDu && b1 >= 0xA0u))) {
                *u16_out = 1u; return 3u;
            }
        }
        return 0u;
    }
    if (b0 >= 0xF0u && b0 <= 0xF4u && i + 4u <= limit) {
        uint8_t b1 = bytes[i + 1u], b2 = bytes[i + 2u], b3 = bytes[i + 3u];
        if ((b1 & 0xC0u) == 0x80u && (b2 & 0xC0u) == 0x80u && (b3 & 0xC0u) == 0x80u &&
            !((b0 == 0xF0u && b1 < 0x90u) || (b0 == 0xF4u && b1 >= 0x90u))) {
            *u16_out = 2u; return 4u;
        }
    }
    return 0u;
}

static NSUInteger utf8_byte_offset_to_utf16(const uint8_t *bytes, uint32_t len, uint32_t byte_off) {
    if (!bytes || len == 0u || byte_off == 0u) return 0u;
    uint32_t limit = byte_off < len ? byte_off : len;
    NSUInteger u16 = 0u, step_u16 = 0u;
    for (uint32_t i = 0u; i < limit; ) {
        uint32_t step_b = utf8_scalar_step(bytes, limit, i, &step_u16);
        if (step_b == 0u) break;
        i += step_b;
        u16 += step_u16;
    }
    return u16;
}

static uint32_t utf16_offset_to_utf8(const uint8_t *bytes, uint32_t len, NSUInteger u16_off) {
    if (!bytes || len == 0u || u16_off == 0u) return 0u;
    NSUInteger u16 = 0u, step_u16 = 0u;
    uint32_t i = 0u;
    while (i < len && u16 < u16_off) {
        uint32_t step_b = utf8_scalar_step(bytes, len, i, &step_u16);
        if (step_b == 0u || u16 + step_u16 > u16_off) break;
        i += step_b;
        u16 += step_u16;
    }
    return i;
}

static uint32_t utf16_offset_to_utf8_ceil(const uint8_t *bytes, uint32_t len, NSUInteger u16_off) {
    if (!bytes || len == 0u || u16_off == 0u) return 0u;
    NSUInteger u16 = 0u, step_u16 = 0u;
    uint32_t i = 0u;
    while (i < len && u16 < u16_off) {
        uint32_t step_b = utf8_scalar_step(bytes, len, i, &step_u16);
        if (step_b == 0u) break;
        i += step_b;
        u16 += step_u16;
    }
    return i;
}

static uint32_t utf8_snap_scalar_down(const uint8_t *bytes, uint32_t len, uint32_t off) {
    if (!bytes || len == 0u || off == 0u) return 0u;
    if (off >= len) return len;
    while (off > 0u && (bytes[off] & 0xC0u) == 0x80u) off--;
    return off;
}

static uint32_t utf8_snap_scalar_up(const uint8_t *bytes, uint32_t len, uint32_t off) {
    if (!bytes || len == 0u || off == 0u) return 0u;
    if (off >= len) return len;
    while (off < len && (bytes[off] & 0xC0u) == 0x80u) off++;
    return off;
}

// UAX #29 helpers aligning host grapheme expansion with Blood's std.text.next_grapheme_bytes
// where CoreFoundation splits clusters (Thai sara am U+0E33, Lao am U+0EB3, ZWNJ U+200C,
// UAX #29 Prepend signs, and SpacingMark/Extend combining marks).
static bool uax29_scalar_is_control(uint32_t cp) {
    if (cp < 0x20u || (cp >= 0x7Fu && cp <= 0x9Fu)) return true;
    return cp == 0x00ADu || cp == 0x061Cu || cp == 0x180Eu || cp == 0x200Bu
        || cp == 0x200Eu || cp == 0x200Fu || cp == 0x2028u || cp == 0x2029u
        || (cp >= 0x202Au && cp <= 0x202Eu) || (cp >= 0x2060u && cp <= 0x206Fu)
        || cp == 0xFEFFu || (cp >= 0xFFF9u && cp <= 0xFFFBu);
}

static bool uax29_scalar_is_prepend(uint32_t cp) {
    return (cp >= 0x0600u && cp <= 0x0605u) || cp == 0x06DDu || cp == 0x070Fu
        || cp == 0x0890u || cp == 0x0891u || cp == 0x08E2u || cp == 0x0D4Eu
        || cp == 0x110BDu || cp == 0x110CDu || cp == 0x111C2u || cp == 0x111C3u
        || cp == 0x1193Fu || cp == 0x11941u || cp == 0x11A3Au
        || (cp >= 0x11A84u && cp <= 0x11A89u) || cp == 0x11D46u || cp == 0x11F02u;
}

static bool uax29_nonbase_excluded_spacing_mark(uint32_t cp) {
    return cp == 0x102Bu || cp == 0x102Cu || cp == 0x1038u
        || (cp >= 0x1062u && cp <= 0x1064u) || (cp >= 0x1067u && cp <= 0x106Du)
        || cp == 0x1083u || (cp >= 0x1087u && cp <= 0x108Cu) || cp == 0x108Fu
        || (cp >= 0x109Au && cp <= 0x109Cu) || (cp >= 0x19B0u && cp <= 0x19C0u)
        || cp == 0x19C8u || cp == 0x19C9u || cp == 0x1A61u
        || cp == 0x1A63u || cp == 0x1A64u || cp == 0xAA7Bu || cp == 0xAA7Du
        || cp == 0x11720u || cp == 0x11721u;
}

static bool uax29_scalar_joins_prev(uint32_t cp) {
    if (cp < 0x80u) return false;
    if (cp == 0x0E33u || cp == 0x0EB3u || cp == 0x200Cu || cp == 0x200Du) return true;
    if (cp == 0xFF9Eu || cp == 0xFF9Fu
        || (cp >= 0x1F3FBu && cp <= 0x1F3FFu)
        || (cp >= 0xE0020u && cp <= 0xE007Fu)
        || (cp >= 0xE0100u && cp <= 0xE01EFu)) {
        return true;
    }
    if (uax29_nonbase_excluded_spacing_mark(cp)) return false;
    CFCharacterSetRef nonbase = CFCharacterSetGetPredefined(kCFCharacterSetNonBase);
    return nonbase != NULL && CFCharacterSetIsLongCharacterMember(nonbase, (UTF32Char)cp);
}

static bool utf8_prev_scalar_at(const uint8_t *buf, uint32_t pos, uint32_t *start_out, uint32_t *cp_out) {
    if (!buf || pos == 0u) return false;
    uint32_t prev = pos - 1u;
    while (prev > 0u && (buf[prev] & 0xC0u) == 0x80u) prev--;
    NSUInteger u16_step = 0u;
    uint32_t sb = utf8_scalar_step(buf, pos, prev, &u16_step);
    if (sb == 0u || prev + sb != pos) return false;
    *start_out = prev;
    *cp_out = ui_utf8_first_scalar(buf + prev, sb);
    return true;
}

// Finds the extended grapheme cluster [lo_out, hi_out) containing UTF-8 scalar boundary `pos`.
// Uses an O(1) ASCII fast path, CoreFoundation's composed-character sequence on a bounded
// non-ASCII window, and UAX #29 Extend/SpacingMark/Prepend/ZWJ alignment matching Blood.
static void grapheme_bounds_at_utf8(
    const uint8_t *buf, uint32_t len, uint32_t pos,
    uint32_t *lo_out, uint32_t *hi_out
) {
    if (!buf || pos == 0u || pos >= len) {
        uint32_t p = pos < len ? pos : len;
        *lo_out = p;
        *hi_out = p;
        return;
    }
    if (buf[pos - 1u] < 0x80u && buf[pos] < 0x80u && !(buf[pos - 1u] == '\r' && buf[pos] == '\n')) {
        *lo_out = pos;
        *hi_out = pos;
        return;
    }
    uint32_t w_lo = pos;
    uint32_t min_lo = pos > 4096u ? (pos - 4096u) : 0u;
    while (w_lo > min_lo) {
        if (buf[w_lo - 1u] < 0x80u && buf[w_lo] < 0x80u && !(buf[w_lo - 1u] == '\r' && buf[w_lo] == '\n')) break;
        w_lo--;
    }
    while (w_lo < pos && (buf[w_lo] & 0xC0u) == 0x80u) w_lo++;
    uint32_t w_hi = pos;
    uint32_t max_hi = (len - pos > 4096u) ? (pos + 4096u) : len;
    while (w_hi < max_hi) {
        if (w_hi > pos && buf[w_hi - 1u] < 0x80u && buf[w_hi] < 0x80u && !(buf[w_hi - 1u] == '\r' && buf[w_hi] == '\n')) break;
        w_hi++;
    }
    uint32_t slice_len = (uint32_t)ui_utf8_clamp(buf + w_lo, (size_t)(w_hi - w_lo), (size_t)(w_hi - w_lo));
    if (slice_len == 0u || pos < w_lo || pos - w_lo >= slice_len) {
        *lo_out = pos;
        *hi_out = pos;
        return;
    }
    const uint8_t *slice = buf + w_lo;
    CFStringRef cf = CFStringCreateWithBytesNoCopy(
        kCFAllocatorDefault, slice, (CFIndex)slice_len,
        kCFStringEncodingUTF8, false, kCFAllocatorNull
    );
    if (!cf) {
        *lo_out = pos;
        *hi_out = pos;
        return;
    }
    CFIndex total_u16 = CFStringGetLength(cf);
    NSUInteger u16_pos = utf8_byte_offset_to_utf16(slice, slice_len, pos - w_lo);
    if ((CFIndex)u16_pos >= total_u16) {
        CFRelease(cf);
        *lo_out = pos;
        *hi_out = pos;
        return;
    }
    CFRange cr = CFStringGetRangeOfComposedCharactersAtIndex(cf, (CFIndex)u16_pos);
    uint32_t g_lo = w_lo + utf16_offset_to_utf8(slice, slice_len, (NSUInteger)cr.location);
    uint32_t g_hi = w_lo + utf16_offset_to_utf8_ceil(slice, slice_len, (NSUInteger)(cr.location + cr.length));
    // Align leftward/rightward across UAX #29 GB9/GB9a/GB9b joins where CF splits clusters.
    while (g_lo > w_lo) {
        NSUInteger cur_u16_step = 0u;
        uint32_t cur_sb = utf8_scalar_step(buf, len, g_lo, &cur_u16_step);
        uint32_t prev_off = 0u, prev_cp = 0u;
        if (cur_sb == 0u || !utf8_prev_scalar_at(buf, g_lo, &prev_off, &prev_cp)) break;
        uint32_t cur_cp = ui_utf8_first_scalar(buf + g_lo, cur_sb);
        if (uax29_scalar_is_control(prev_cp) || uax29_scalar_is_control(cur_cp)) break;
        if (!uax29_scalar_joins_prev(cur_cp) && !uax29_scalar_is_prepend(prev_cp)) break;
        g_lo = prev_off;
        if (g_lo >= w_lo) {
            NSUInteger pu16 = utf8_byte_offset_to_utf16(slice, slice_len, g_lo - w_lo);
            if ((CFIndex)pu16 < total_u16) {
                CFRange pcr = CFStringGetRangeOfComposedCharactersAtIndex(cf, (CFIndex)pu16);
                uint32_t p_lo = w_lo + utf16_offset_to_utf8(slice, slice_len, (NSUInteger)pcr.location);
                if (p_lo < g_lo) g_lo = p_lo;
            }
        }
    }
    while (g_hi < w_lo + slice_len) {
        NSUInteger nxt_u16_step = 0u;
        uint32_t nxt_sb = utf8_scalar_step(buf, len, g_hi, &nxt_u16_step);
        uint32_t prev_off = 0u, prev_cp = 0u;
        if (nxt_sb == 0u || !utf8_prev_scalar_at(buf, g_hi, &prev_off, &prev_cp)) break;
        uint32_t nxt_cp = ui_utf8_first_scalar(buf + g_hi, nxt_sb);
        if (uax29_scalar_is_control(prev_cp) || uax29_scalar_is_control(nxt_cp)) break;
        if (!uax29_scalar_joins_prev(nxt_cp) && !uax29_scalar_is_prepend(prev_cp)) break;
        g_hi += nxt_sb;
        if (g_hi > w_lo && g_hi - 1u < w_lo + slice_len) {
            NSUInteger nu16 = utf8_byte_offset_to_utf16(slice, slice_len, (g_hi - nxt_sb) - w_lo);
            if ((CFIndex)nu16 < total_u16) {
                CFRange ncr = CFStringGetRangeOfComposedCharactersAtIndex(cf, (CFIndex)nu16);
                uint32_t n_hi = w_lo + utf16_offset_to_utf8_ceil(slice, slice_len, (NSUInteger)(ncr.location + ncr.length));
                if (n_hi > g_hi) g_hi = n_hi;
            }
        }
    }
    CFRelease(cf);
    *lo_out = g_lo;
    *hi_out = g_hi;
}

// Expands scalar-aligned UTF-8 span [raw_s, raw_e) outward to extended grapheme boundaries so
// mid-grapheme replacementRange updates never split combining marks or Indic clusters.
static void expand_grapheme_range_utf8(
    const uint8_t *buf, uint32_t len, uint32_t raw_s, uint32_t raw_e,
    uint32_t *exp_s_out, uint32_t *exp_e_out
) {
    uint32_t s_lo = raw_s, s_hi = raw_s;
    grapheme_bounds_at_utf8(buf, len, raw_s, &s_lo, &s_hi);
    uint32_t exp_s = s_lo;
    uint32_t exp_e = raw_e;
    if (raw_e == raw_s) {
        exp_e = (raw_s > s_lo) ? s_hi : raw_s;
    } else {
        uint32_t e_lo = raw_e, e_hi = raw_e;
        grapheme_bounds_at_utf8(buf, len, raw_e, &e_lo, &e_hi);
        exp_e = (raw_e > e_lo) ? e_hi : raw_e;
    }
    if (exp_e < exp_s) exp_e = exp_s;
    if (exp_e > len) exp_e = len;
    *exp_s_out = exp_s;
    *exp_e_out = exp_e;
}

// Mirrors ui.field_single_line (pkg/ui/field/field.blood) so optimistic host TextContext splices
// match Blood's committed bytes and revision counter exactly.
static size_t ui_single_line_normalize(const uint8_t *in, size_t in_len, uint8_t *out, size_t out_cap) {
    if (!in || !out || in_len == 0u || out_cap == 0u) return 0u;
    size_t at = 0u;
    size_t pos = 0u;
    bool cr = false;
    while (at < in_len) {
        NSUInteger u16_step = 0u;
        uint32_t sb = utf8_scalar_step(in, (uint32_t)in_len, (uint32_t)at, &u16_step);
        if (sb == 0u) { at++; cr = false; continue; }
        uint32_t cp = ui_utf8_first_scalar(in + at, sb);
        if (cp == '\n' && cr) {
            at += sb;
            cr = false;
            continue;
        }
        cr = (cp == '\r');
        if (cr || cp == '\n' || cp == '\t' || cp == 0x2028u || cp == 0x2029u || cp == 0x85u) {
            if (pos + 1u > out_cap) break;
            out[pos++] = (uint8_t)' ';
        } else if (cp >= 32u && (cp < 127u || cp >= 160u)) {
            if (pos + sb > out_cap) break;
            memcpy(out + pos, in + at, sb);
            pos += sb;
        }
        at += sb;
    }
    return pos;
}

static bool text_ctx_splice_locked(MacShell *s, uint32_t spl_s, uint32_t spl_e, const uint8_t *ins, uint32_t ins_len) {
    if (!s || !s->text_ctx_valid) return false;
    uint32_t old_len = s->text_ctx_len;
    if (spl_s > old_len) spl_s = old_len;
    if (spl_e > old_len) spl_e = old_len;
    if (spl_s > spl_e) spl_s = spl_e;
    uint32_t del_len = spl_e - spl_s;
    uint64_t new_len64 = (uint64_t)old_len - (uint64_t)del_len + (uint64_t)ins_len;
    if (new_len64 > (uint64_t)UI_TEXT_CTX_MAX_BYTES) {
        s->text_ctx = (UiTextContext){ 0 };
        s->text_ctx_valid = false;
        s->text_ctx_len = 0u;
        return false;
    }
    uint32_t new_len = (uint32_t)new_len64;
    if (new_len + 1u > s->text_ctx_cap) {
        uint32_t new_cap = s->text_ctx_cap > 0u ? s->text_ctx_cap : 64u;
        while (new_cap < new_len + 1u) {
            if (new_cap >= UI_TEXT_CTX_MAX_BYTES + 1u) { new_cap = new_len + 1u; break; }
            new_cap = new_cap > ((UI_TEXT_CTX_MAX_BYTES + 1u) / 2u) ? (new_len + 1u) : (new_cap * 2u);
        }
        uint8_t *grown = (uint8_t *)realloc(s->text_ctx_buf, (size_t)new_cap);
        if (!grown) {
            s->text_ctx = (UiTextContext){ 0 };
            s->text_ctx_valid = false;
            s->text_ctx_len = 0u;
            return false;
        }
        s->text_ctx_buf = grown;
        s->text_ctx_cap = new_cap;
    }
    uint32_t tail_len = old_len - spl_e;
    if (tail_len > 0u && s->text_ctx_buf) {
        memmove(s->text_ctx_buf + spl_s + ins_len, s->text_ctx_buf + spl_e, (size_t)tail_len);
    }
    if (ins_len > 0u && ins && s->text_ctx_buf) {
        memcpy(s->text_ctx_buf + spl_s, ins, (size_t)ins_len);
    }
    if (s->text_ctx_buf) s->text_ctx_buf[new_len] = 0u;
    s->text_ctx_len = new_len;
    return true;
}

typedef struct TextChunkSpan {
    size_t off;
    size_t len;
} TextChunkSpan;

// Optimistically applies accepted insertText chunks (or a 0-byte range deletion) to s->text_ctx_buf,
// selection, and rev so back-to-back edits in one tick (e.g. "e" + "é" {0,1}) resolve accurately.
static void text_ctx_apply_optimistic_locked(
    MacShell *s, bool has_rep, uint32_t rep_s, uint32_t rep_e,
    const uint8_t *payload, const TextChunkSpan *chunks, uint32_t num_chunks, bool is_range_delete
) {
    if (!s || !s->text_ctx_valid) return;
    uint32_t spl_s = 0u, spl_e = 0u;
    if (has_rep) {
        spl_s = rep_s <= s->text_ctx_len ? rep_s : s->text_ctx_len;
        spl_e = rep_e <= s->text_ctx_len ? rep_e : s->text_ctx_len;
    } else {
        spl_s = s->text_ctx.sel_start <= s->text_ctx_len ? s->text_ctx.sel_start : s->text_ctx_len;
        spl_e = s->text_ctx.sel_end <= s->text_ctx_len ? s->text_ctx.sel_end : s->text_ctx_len;
    }
    if (spl_s > spl_e) { uint32_t tmp = spl_s; spl_s = spl_e; spl_e = tmp; }
    if (is_range_delete) {
        if (spl_e > spl_s && text_ctx_splice_locked(s, spl_s, spl_e, NULL, 0u)) {
            s->text_ctx.sel_start = spl_s;
            s->text_ctx.sel_end = spl_s;
            s->text_ctx.rev += 1uLL;
        }
        return;
    }
    uint8_t norm[UI_IME_BUF_CAP];
    uint32_t cur = spl_s;
    for (uint32_t c = 0u; c < num_chunks; c++) {
        uint32_t nlen = (uint32_t)ui_single_line_normalize(payload + chunks[c].off, chunks[c].len, norm, UI_IME_BUF_CAP - 1u);
        if (c == 0u) {
            if (nlen == 0u) {
                cur = spl_e;
                continue;
            }
            bool same = (spl_e - spl_s == nlen) && s->text_ctx_buf &&
                        memcmp(s->text_ctx_buf + spl_s, norm, (size_t)nlen) == 0;
            if (same) {
                cur = spl_e;
                s->text_ctx.sel_start = cur;
                s->text_ctx.sel_end = cur;
            } else if (text_ctx_splice_locked(s, spl_s, spl_e, norm, nlen)) {
                cur = spl_s + nlen;
                s->text_ctx.sel_start = cur;
                s->text_ctx.sel_end = cur;
                s->text_ctx.rev += 1uLL;
            } else {
                return;
            }
        } else {
            if (nlen == 0u) continue;
            if (text_ctx_splice_locked(s, cur, cur, norm, nlen)) {
                cur += nlen;
                s->text_ctx.sel_start = cur;
                s->text_ctx.sel_end = cur;
                s->text_ctx.rev += 1uLL;
            } else {
                return;
            }
        }
    }
}

typedef struct TextContextSnap {
    bool           valid;
    UiTextContext  ctx;
    uint8_t        inline_bytes[UI_IME_BUF_CAP];
    uint8_t       *heap_bytes;
    const uint8_t *bytes;
    uint32_t       len;
    UiImeCursor    ime_cursor;
    uint8_t        preedit[UI_IME_BUF_CAP];
    uint32_t       preedit_len;
    uint32_t       preedit_sel_start;
    uint32_t       preedit_sel_end;
    float          ui_scale;
} TextContextSnap;

static void snapshot_text_context(MacShell *s, TextContextSnap *out) {
    memset(out, 0, sizeof(*out));
    pthread_mutex_lock(&s->mu);
    out->valid = s->text_ctx_valid;
    out->ctx = s->text_ctx;
    out->ime_cursor = s->ime_cursor;
    out->ui_scale = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    uint32_t plen = s->ime_preedit_len;
    if (plen >= UI_IME_BUF_CAP) plen = UI_IME_BUF_CAP - 1u;
    out->preedit_len = plen;
    if (plen > 0u) memcpy(out->preedit, s->ime_preedit, plen);
    out->preedit_sel_start = s->ime_preedit_sel_start <= plen ? s->ime_preedit_sel_start : plen;
    out->preedit_sel_end = s->ime_preedit_sel_end <= plen ? s->ime_preedit_sel_end : plen;
    if (out->preedit_sel_end < out->preedit_sel_start) out->preedit_sel_end = out->preedit_sel_start;
    if (s->text_ctx_valid && s->text_ctx_buf && s->text_ctx_len > 0u) {
        uint32_t len = s->text_ctx_len;
        if (len <= UI_IME_BUF_CAP) {
            memcpy(out->inline_bytes, s->text_ctx_buf, len);
            out->bytes = out->inline_bytes;
            out->len = len;
        } else {
            uint8_t *copy = (uint8_t *)malloc((size_t)len);
            if (copy) {
                memcpy(copy, s->text_ctx_buf, (size_t)len);
                out->heap_bytes = copy;
                out->bytes = copy;
                out->len = len;
            } else {
                out->valid = false;
            }
        }
    }
    pthread_mutex_unlock(&s->mu);
}

static void text_context_snap_free(TextContextSnap *snap) {
    free(snap->heap_bytes);
    snap->heap_bytes = NULL;
    snap->bytes = NULL;
}

typedef struct TextContextEffective {
    uint8_t        inline_buf[UI_IME_BUF_CAP * 2u];
    uint8_t       *heap_buf;
    const uint8_t *bytes;
    uint32_t       len;
} TextContextEffective;

static bool text_context_build_effective(const TextContextSnap *snap, TextContextEffective *out) {
    memset(out, 0, sizeof(*out));
    if (!snap->valid) return false;
    if (snap->preedit_len == 0u) {
        out->bytes = snap->bytes;
        out->len = snap->len;
        return true;
    }
    uint32_t sel_lo = snap->ctx.sel_start <= snap->len ? snap->ctx.sel_start : snap->len;
    uint32_t sel_hi = snap->ctx.sel_end <= snap->len ? snap->ctx.sel_end : snap->len;
    if (sel_lo > sel_hi) { uint32_t tmp = sel_lo; sel_lo = sel_hi; sel_hi = tmp; }
    uint32_t suf_len = snap->len - sel_hi;
    uint64_t total64 = (uint64_t)sel_lo + (uint64_t)snap->preedit_len + (uint64_t)suf_len;
    if (total64 > (uint64_t)UI_TEXT_CTX_MAX_BYTES + (uint64_t)UI_IME_BUF_CAP) return false;
    uint32_t total = (uint32_t)total64;
    uint8_t *dst = out->inline_buf;
    if (total > sizeof(out->inline_buf)) {
        dst = (uint8_t *)malloc((size_t)total);
        if (!dst) return false;
        out->heap_buf = dst;
    }
    if (sel_lo > 0u && snap->bytes) memcpy(dst, snap->bytes, sel_lo);
    memcpy(dst + sel_lo, snap->preedit, snap->preedit_len);
    if (suf_len > 0u && snap->bytes) memcpy(dst + sel_lo + snap->preedit_len, snap->bytes + sel_hi, suf_len);
    out->bytes = dst;
    out->len = total;
    return true;
}

static void text_context_effective_free(TextContextEffective *eff) {
    free(eff->heap_buf);
    eff->heap_buf = NULL;
    eff->bytes = NULL;
}

static bool replacement_range_to_utf8_locked(
    const MacShell *s,
    NSRange replacementRange,
    bool had_preedit,
    uint32_t prev_preedit_len,
    const uint8_t *prev_preedit,
    uint32_t *start_out,
    uint32_t *end_out,
    uint32_t *rev_lo_out
) {
    if (!s || !s->text_ctx_valid || replacementRange.location == NSNotFound) return false;
    const uint8_t *buf = s->text_ctx_buf;
    uint32_t len = s->text_ctx_len;
    uint32_t sel_lo = s->text_ctx.sel_start <= len ? s->text_ctx.sel_start : len;
    uint32_t sel_hi = s->text_ctx.sel_end <= len ? s->text_ctx.sel_end : len;
    if (sel_lo > sel_hi) { uint32_t tmp = sel_lo; sel_lo = sel_hi; sel_hi = tmp; }

    uint32_t b0 = 0u, b1 = 0u;
    if (!had_preedit || prev_preedit_len == 0u || !prev_preedit) {
        NSUInteger total_u16 = utf8_byte_offset_to_utf16(buf, len, len);
        if (replacementRange.location > total_u16) return false;
        NSUInteger avail = total_u16 - replacementRange.location;
        NSUInteger rlen = replacementRange.length < avail ? replacementRange.length : avail;
        b0 = utf16_offset_to_utf8(buf, len, replacementRange.location);
        b1 = (rlen > 0u) ? utf16_offset_to_utf8_ceil(buf, len, replacementRange.location + rlen) : b0;
    } else {
        NSUInteger anchor_u16 = utf8_byte_offset_to_utf16(buf, len, sel_lo);
        NSUInteger pre_u16 = utf8_byte_offset_to_utf16(prev_preedit, prev_preedit_len, prev_preedit_len);
        uint32_t suf_len = len - sel_hi;
        NSUInteger suf_u16 = (suf_len > 0u && buf) ? utf8_byte_offset_to_utf16(buf + sel_hi, suf_len, suf_len) : 0u;
        NSUInteger total_u16 = anchor_u16 + pre_u16 + suf_u16;
        if (replacementRange.location > total_u16) return false;
        NSUInteger avail = total_u16 - replacementRange.location;
        NSUInteger rlen = replacementRange.length < avail ? replacementRange.length : avail;
        NSUInteger u16_s = replacementRange.location;
        NSUInteger u16_e = u16_s + rlen;
        if (u16_s <= anchor_u16) {
            b0 = utf16_offset_to_utf8(buf, sel_lo, u16_s);
        } else if (u16_s >= anchor_u16 + pre_u16) {
            b0 = sel_hi + utf16_offset_to_utf8(buf ? (buf + sel_hi) : NULL, suf_len, u16_s - (anchor_u16 + pre_u16));
        } else {
            b0 = sel_lo;
        }
        if (rlen == 0u) {
            b1 = b0;
        } else if (u16_e <= anchor_u16) {
            b1 = utf16_offset_to_utf8_ceil(buf, sel_lo, u16_e);
        } else if (u16_e >= anchor_u16 + pre_u16) {
            b1 = sel_hi + utf16_offset_to_utf8_ceil(buf ? (buf + sel_hi) : NULL, suf_len, u16_e - (anchor_u16 + pre_u16));
        } else {
            b1 = sel_hi;
        }
    }
    if (b0 > b1) { uint32_t tmp = b0; b0 = b1; b1 = tmp; }
    *start_out = b0;
    *end_out = b1;
    *rev_lo_out = (uint32_t)(s->text_ctx.rev & 0xFFFFFFFFuLL);
    return true;
}

static NSString *plain_string_from_ime(id string) {
    if ([string isKindOfClass:[NSAttributedString class]]) {
        return [(NSAttributedString *)string string] ?: @"";
    }
    if ([string isKindOfClass:[NSString class]]) {
        return (NSString *)string;
    }
    return @"";
}

// Read-only pre-flight count of inbox slots available after optional stale-preedit drop
// (including any UI_EV_SELECT paired with a dropped guarded preedit), optional trailing
// UI_EV_SELECT drop, and rank > 0 evictions. Lets callers fail closed before mutating `s->inbox`
// or `s->ime_preedit*` when the inbox is saturated with protected events.
static uint32_t inbox_reclaimable_slots_locked(
    const MacShell *s,
    bool drop_stale_preedit,
    bool drop_tail_select,
    bool *has_saved_select_out,
    bool *tail_is_clear_after_out
) {
    uint16_t kept[INBOX_CAP];
    uint32_t kept_n = 0u;
    bool has_saved = false;
    for (uint32_t src = s->inbox_head; src != s->inbox_tail; src = (src + 1u) % INBOX_CAP) {
        HostEvent ev = s->inbox[src];
        if (drop_stale_preedit && ev.kind == UI_EV_PREEDIT && ev.mods != 0u) {
            if ((ev.mods & UI_PREEDIT_GUARDED) != 0u && kept_n > 0u &&
                s->inbox[kept[kept_n - 1u]].kind == UI_EV_SELECT) {
                kept_n--;
                has_saved = true;
            }
            continue;
        }
        kept[kept_n++] = (uint16_t)src;
    }
    if (drop_tail_select && kept_n > 0u && s->inbox[kept[kept_n - 1u]].kind == UI_EV_SELECT) {
        kept_n--;
    }
    uint32_t evictable = 0u;
    for (uint32_t i = 0u; i < kept_n; i++) {
        if (ui_inbox_evict_rank(s->inbox[kept[i]]) != 0u) evictable++;
    }
    if (has_saved_select_out) *has_saved_select_out = has_saved;
    if (tail_is_clear_after_out) {
        *tail_is_clear_after_out = kept_n > 0u
            && s->inbox[kept[kept_n - 1u]].kind == UI_EV_PREEDIT
            && s->inbox[kept[kept_n - 1u]].mods == 0u;
    }
    return ((INBOX_CAP - 1u) - kept_n) + evictable;
}

// Atomically commits UTF-8 `raw_buf[0..raw_len]` (or deletes a non-empty replacement range when
// `raw_len == 0`) with grapheme outward expansion, UTF-8 scalar-safe chunking, fail-closed >16 KiB
// validation, and optimistic host TextContext sync. Shared by NSTextInputClient insertText: and
// macOS Accessibility writable text setters. Caller holds `s->mu`.
static bool shell_commit_text_locked(
    MacShell *s,
    const uint8_t *raw_buf,
    size_t raw_len,
    bool had_preedit,
    bool composed,
    bool repeat,
    bool has_rep,
    uint32_t raw_rep_s,
    uint32_t raw_rep_e,
    uint32_t rep_rev_lo,
    uint64_t ts,
    bool *out_cleared_preedit
) {
    if (out_cleared_preedit) *out_cleared_preedit = false;
    uint32_t rep_s = raw_rep_s;
    uint32_t rep_e = raw_rep_e;
    const uint8_t *payload = raw_buf;
    size_t payload_len = raw_len;
    uint8_t comb_stack[UI_IME_BUF_CAP];
    uint8_t *comb_heap = NULL;
    bool need_select = false;
    bool is_range_delete = false;
    if (has_rep && (raw_len > 0u || raw_rep_e > raw_rep_s)) {
        need_select = true;
        expand_grapheme_range_utf8(s->text_ctx_buf, s->text_ctx_len, raw_rep_s, raw_rep_e, &rep_s, &rep_e);
        uint32_t pref_len = raw_rep_s - rep_s;
        uint32_t suf_len = rep_e - raw_rep_e;
        if ((pref_len > 0u || suf_len > 0u) && s->text_ctx_buf) {
            size_t total_len = (size_t)pref_len + raw_len + (size_t)suf_len;
            uint8_t *dst = comb_stack;
            if (total_len > UI_IME_BUF_CAP - 1u) {
                comb_heap = (uint8_t *)malloc(total_len + 1u);
                dst = comb_heap;
            }
            if (!dst) return false;
            if (pref_len > 0u) memcpy(dst, s->text_ctx_buf + rep_s, (size_t)pref_len);
            if (raw_len > 0u) memcpy(dst + pref_len, raw_buf, raw_len);
            if (suf_len > 0u) memcpy(dst + pref_len + raw_len, s->text_ctx_buf + raw_rep_e, (size_t)suf_len);
            dst[total_len] = 0u;
            payload = dst;
            payload_len = total_len;
        }
        if (payload_len == 0u && rep_e > rep_s) {
            is_range_delete = true;
        }
    }

    TextChunkSpan chunks[UI_IME_COMMIT_MAX];
    uint32_t num_chunks = 0u;
    bool fit_chunks = true;
    if (payload_len > 0u) {
        size_t off = 0u;
        while (off < payload_len) {
            if (num_chunks >= UI_IME_COMMIT_MAX) { fit_chunks = false; break; }
            size_t clen = ui_utf8_clamp(payload + off, payload_len - off, UI_IME_BUF_CAP - 1u);
            if (clen == 0u) { fit_chunks = false; break; }
            chunks[num_chunks++] = (TextChunkSpan){ .off = off, .len = clen };
            off += clen;
        }
        if (fit_chunks && (UI_IME_COMMIT_MAX - s->ime_commits.count) < num_chunks) {
            fit_chunks = false;
        }
    } else if (is_range_delete) {
        num_chunks = 1u;
    }

    if (!fit_chunks) {
        // Fail closed before queuing UI_EV_SELECT or clearing preedit so existing text is never lost.
        free(comb_heap);
        return false;
    }

    bool pushed = false;
    if (num_chunks > 0u) {
        bool will_have_saved_select = false;
        uint32_t reclaimable = inbox_reclaimable_slots_locked(s, true, need_select, &will_have_saved_select, NULL);
        bool will_emit_select = need_select || will_have_saved_select;
        uint32_t min_slots = (will_emit_select ? 1u : 0u) + num_chunks;
        if (reclaimable < min_slots) {
            free(comb_heap);
            return false;
        }
        HostEvent saved_sel = { 0 };
        bool had_saved_select = inbox_drop_stale_preedit_locked(s, &saved_sel);
        if (need_select && inbox_tail_is_select_locked(s)) {
            s->inbox_tail = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
        }
        bool emit_select = need_select || had_saved_select;
        bool need_clear = had_preedit && !inbox_tail_is_preedit_clear_locked(s);
        if (!emit_select && need_clear && inbox_tail_is_select_locked(s)) {
            uint32_t last = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
            saved_sel = s->inbox[last];
            s->inbox_tail = last;
            emit_select = true;
            need_clear = !inbox_tail_is_preedit_clear_locked(s);
        }
        HostEvent sel_ev = need_select
            ? (HostEvent){ .kind = UI_EV_SELECT, .mods = rep_rev_lo, .a = (int32_t)rep_s, .b = (int32_t)rep_e, .t_ns = ts }
            : (HostEvent){ .kind = UI_EV_SELECT, .mods = saved_sel.mods, .a = saved_sel.a, .b = saved_sel.b, .t_ns = ts };
        bool guarded = emit_select || inbox_tail_is_select_locked(s);
        min_slots = (emit_select ? 1u : 0u) + num_chunks;
        uint32_t want = min_slots + (need_clear ? 1u : 0u);
        while (inbox_free_locked(s) < want) {
            if (!ui_inbox_evict_one(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail)) break;
        }
        uint32_t free_slots = inbox_free_locked(s);
        if (free_slots >= min_slots) {
            uint32_t saved_tail = s->inbox_tail;
            uint32_t pushed_commits = 0u;
            bool ok_push = true;
            // Always emit UI_EV_PREEDIT(0) BEFORE UI_EV_SELECT so [SELECT, COMMIT(GUARDED)] stays contiguous.
            if (need_clear && free_slots >= (min_slots + 1u)) {
                if (inbox_push_locked(s, (HostEvent){ .kind = UI_EV_PREEDIT, .mods = 0u, .a = 0, .b = 0, .t_ns = ts })) {
                    need_clear = false;
                }
            }
            if (emit_select) {
                ok_push = inbox_push_locked(s, sel_ev);
            }
            if (ok_push && is_range_delete) {
                ok_push = inbox_push_locked(s, (HostEvent){
                    .kind = UI_EV_COMMIT,
                    .mods = (composed ? UI_COMMIT_COMPOSED : 0u) | UI_COMMIT_GUARDED,
                    .a = 0,
                    .b = 0,
                    .t_ns = ts,
                });
            } else if (ok_push) {
                for (uint32_t c = 0u; c < num_chunks; c++) {
                    uint32_t queued = ui_ime_commit_queue_push(&s->ime_commits, payload + chunks[c].off, chunks[c].len);
                    if (queued == 0u) { ok_push = false; break; }
                    pushed_commits++;
                    uint32_t cmods = (guarded ? UI_COMMIT_GUARDED : 0u)
                        | ((c == 0u && composed) ? UI_COMMIT_COMPOSED : 0u)
                        | ((c == 0u && num_chunks == 1u && repeat) ? UI_MOD_REPEAT : 0u);
                    uint32_t cscalar = ui_utf8_first_scalar(payload + chunks[c].off, chunks[c].len);
                    if (!inbox_push_locked(s, (HostEvent){
                        .kind = UI_EV_COMMIT,
                        .mods = cmods,
                        .a = (int32_t)queued,
                        .b = (int32_t)cscalar,
                        .t_ns = ts,
                    })) {
                        ok_push = false;
                        break;
                    }
                }
            }
            if (ok_push) {
                pushed = true;
                if (had_preedit) {
                    s->ime_preedit_len = 0u;
                    s->ime_preedit_sel_start = 0u;
                    s->ime_preedit_sel_end = 0u;
                    s->ime_preedit[0] = '\0';
                    if (out_cleared_preedit) *out_cleared_preedit = true;
                }
                s->ime_saved_sel_valid = false;
                text_ctx_apply_optimistic_locked(
                    s, need_select, rep_s, rep_e, payload, chunks, num_chunks, is_range_delete
                );
            } else {
                s->inbox_tail = saved_tail;
                while (pushed_commits > 0u) {
                    ui_ime_commit_queue_unpush(&s->ime_commits);
                    pushed_commits--;
                }
            }
        }
    } else if (had_preedit) {
        bool tail_is_clear_after = false;
        uint32_t reclaimable = inbox_reclaimable_slots_locked(s, true, false, NULL, &tail_is_clear_after);
        uint32_t want = tail_is_clear_after ? 0u : 1u;
        if (reclaimable >= want) {
            (void)inbox_drop_stale_preedit_locked(s, NULL);
            bool cleared = false;
            if (inbox_tail_is_preedit_clear_locked(s)) {
                cleared = true;
            } else {
                while (inbox_free_locked(s) < 1u) {
                    if (!ui_inbox_evict_one(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail)) break;
                }
                if (inbox_free_locked(s) >= 1u &&
                    inbox_push_locked(s, (HostEvent){ .kind = UI_EV_PREEDIT, .mods = 0u, .a = 0, .b = 0, .t_ns = ts })) {
                    pushed = true;
                    cleared = true;
                }
            }
            if (cleared) {
                if (s->ime_saved_sel_valid && s->text_ctx_valid) {
                    s->text_ctx.sel_start = s->ime_saved_sel_start <= s->text_ctx_len ? s->ime_saved_sel_start : s->text_ctx_len;
                    s->text_ctx.sel_end = s->ime_saved_sel_end <= s->text_ctx_len ? s->ime_saved_sel_end : s->text_ctx_len;
                }
                s->ime_saved_sel_valid = false;
                s->ime_preedit_len = 0u;
                s->ime_preedit_sel_start = 0u;
                s->ime_preedit_sel_end = 0u;
                s->ime_preedit[0] = '\0';
                if (out_cleared_preedit) *out_cleared_preedit = true;
            }
        }
    }
    free(comb_heap);
    return pushed;
}

// Computes screen-space CoreText rect for a UTF-16 range on a valid TextContext snapshot.
// Shared by -[UiMetalView firstRectForCharacterRange:actualRange:] and a11y accessibilityFrameForRange:.
// Caller holds BORROW_SHELL(s) and MUST NOT hold s->mu.
static NSRect shell_text_ctx_rect_for_range(
    MacShell *s,
    NSView *view,
    const TextContextSnap *snap,
    NSRange range,
    NSRangePointer actualRange,
    bool has_field_clip,
    NSRect field_view_clip
) {
    if (has_field_clip && range.location == NSNotFound) return NSZeroRect;
    TextContextEffective eff;
    double lo_x = 0.0;
    double hi_x = 0.0;
    bool has_span = false;
    float size_pt = (isfinite(snap->ctx.size_pt) && snap->ctx.size_pt > 0.0f) ? snap->ctx.size_pt : 13.0f;
    uint64_t face = (uint64_t)snap->ctx.face;
    if (text_context_build_effective(snap, &eff)) {
        NSUInteger total_u16 = utf8_byte_offset_to_utf16(eff.bytes, eff.len, eff.len);
        if (has_field_clip && range.location > total_u16) {
            text_context_effective_free(&eff);
            return NSZeroRect;
        }
        NSUInteger loc = (range.location == NSNotFound || range.location > total_u16) ? total_u16 : range.location;
        NSUInteger avail = total_u16 - loc;
        NSUInteger rlen = (range.location == NSNotFound) ? 0u : (range.length < avail ? range.length : avail);
        uint32_t b0 = utf16_offset_to_utf8(eff.bytes, eff.len, loc);
        uint32_t b1 = (rlen > 0u) ? utf16_offset_to_utf8_ceil(eff.bytes, eff.len, loc + rlen) : b0;
        if (actualRange) {
            NSUInteger a0 = utf8_byte_offset_to_utf16(eff.bytes, eff.len, b0);
            NSUInteger a1 = (b1 > b0) ? utf8_byte_offset_to_utf16(eff.bytes, eff.len, b1) : a0;
            *actualRange = NSMakeRange(a0, a1 >= a0 ? (a1 - a0) : 0u);
        }
        if (eff.len > 0u && eff.bytes && s->metal) {
            if (b0 == b1) {
                uint64_t b = (uint64_t)b0;
                float x = 0.0f;
                if (ui_metal_field_offsets(s->metal, eff.bytes, eff.len, size_pt, face, &b, 1u, &x, 1u) == 1u && isfinite(x)) {
                    lo_x = (double)x;
                    hi_x = lo_x;
                }
            } else {
                uint64_t bs[2] = { (uint64_t)b0, (uint64_t)b1 };
                float xs[2] = { 0.0f, 0.0f };
                if (ui_metal_field_offsets(s->metal, eff.bytes, eff.len, size_pt, face, bs, 2u, xs, 2u) == 2u &&
                    isfinite(xs[0]) && isfinite(xs[1])) {
                    lo_x = xs[0] <= xs[1] ? (double)xs[0] : (double)xs[1];
                    hi_x = xs[0] <= xs[1] ? (double)xs[1] : (double)xs[0];
                    has_span = hi_x > lo_x;
                }
            }
        }
        text_context_effective_free(&eff);
    }
    double base_x = isfinite(snap->ctx.x) ? (double)snap->ctx.x : 0.0;
    double base_y = isfinite(snap->ctx.y) ? (double)snap->ctx.y : 0.0;
    double h = (isfinite(snap->ctx.h) && snap->ctx.h > 0.0f) ? (double)snap->ctx.h : (double)size_pt;
    double w = has_span ? (hi_x - lo_x) : 1.0;
    double ui_sc = (double)snap->ui_scale;
    NSRect vr = NSMakeRect((base_x + lo_x) * ui_sc, base_y * ui_sc, w * ui_sc, h * ui_sc);
    NSRect clip = view ? view.bounds : NSZeroRect;
    if (has_field_clip) {
        if (!isfinite(field_view_clip.origin.x) || !isfinite(field_view_clip.origin.y) ||
            !isfinite(field_view_clip.size.width) || !isfinite(field_view_clip.size.height) ||
            !(field_view_clip.size.width > 0.0 && field_view_clip.size.height > 0.0)) {
            return NSZeroRect;
        }
        if (!NSIsEmptyRect(clip)) {
            NSRect inter = NSIntersectionRect(clip, field_view_clip);
            if (NSIsEmptyRect(inter) || !(inter.size.width > 0.0 && inter.size.height > 0.0)) {
                return NSZeroRect;
            }
            clip = inter;
        } else {
            clip = field_view_clip;
        }
    }
    if (!NSIsEmptyRect(clip)) {
        CGFloat bx0 = NSMinX(clip), by0 = NSMinY(clip);
        CGFloat bx1 = NSMaxX(clip), by1 = NSMaxY(clip);
        CGFloat x0 = vr.origin.x < bx0 ? bx0 : (vr.origin.x > bx1 ? bx1 : vr.origin.x);
        CGFloat raw_x1 = vr.origin.x + vr.size.width;
        CGFloat x1 = raw_x1 < x0 ? x0 : (raw_x1 > bx1 ? bx1 : raw_x1);
        CGFloat y0 = vr.origin.y < by0 ? by0 : (vr.origin.y > by1 ? by1 : vr.origin.y);
        CGFloat raw_y1 = vr.origin.y + vr.size.height;
        CGFloat y1 = raw_y1 < y0 ? y0 : (raw_y1 > by1 ? by1 : raw_y1);
        if (has_field_clip) {
            CGFloat cw = fmin((CGFloat)1.0, bx1 - bx0);
            if (x1 <= x0) {
                if (x0 + cw > bx1) x0 = bx1 - cw;
                x1 = x0 + cw;
            }
            CGFloat ch = (y1 > y0) ? (y1 - y0) : fmin(vr.size.height, by1 - by0);
            if (y0 + ch > by1) y0 = by1 - ch;
            vr = NSMakeRect(x0, y0, x1 - x0, ch);
        } else {
            vr = NSMakeRect(x0, y0, (x1 > x0) ? (x1 - x0) : 1.0, (y1 > y0) ? (y1 - y0) : vr.size.height);
        }
    }
    if (!view || !view.window) return vr;
    NSRect wr = [view convertRect:vr toView:nil];
    return [view.window convertRectToScreen:wr];
}

// AppKit has no public wait cursor, so this draws a small clock face.
static NSCursor *ns_wait_cursor(void) {
    static NSCursor *s_wait_cursor = nil;
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        NSSize sz = NSMakeSize(16.0, 16.0);
        NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect dst) {
            (void)dst;
            NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(2.0, 2.0, 12.0, 12.0)];
            [[NSColor colorWithWhite:1.0 alpha:0.95] setFill];
            [ring fill];
            [[NSColor colorWithWhite:0.1 alpha:0.95] setStroke];
            ring.lineWidth = 1.5;
            [ring stroke];
            NSBezierPath *hands = [NSBezierPath bezierPath];
            [hands moveToPoint:NSMakePoint(8.0, 8.0)];
            [hands lineToPoint:NSMakePoint(8.0, 11.5)];
            [hands moveToPoint:NSMakePoint(8.0, 8.0)];
            [hands lineToPoint:NSMakePoint(10.8, 8.0)];
            hands.lineWidth = 1.5;
            [hands stroke];
            return YES;
        }];
        s_wait_cursor = [[NSCursor alloc] initWithImage:img hotSpot:NSMakePoint(8.0, 8.0)];
    });
    return s_wait_cursor;
}

static NSCursor *ns_cursor_for(uint32_t kind) {
    switch (kind) {
        case UI_CURSOR_POINTER:     return [NSCursor pointingHandCursor];
        case UI_CURSOR_TEXT:        return [NSCursor IBeamCursor];
        case UI_CURSOR_RESIZE_EW:   return [NSCursor resizeLeftRightCursor];
        case UI_CURSOR_RESIZE_NS:   return [NSCursor resizeUpDownCursor];
        case UI_CURSOR_CROSSHAIR:   return [NSCursor crosshairCursor];
        case UI_CURSOR_MOVE:        return [NSCursor openHandCursor];
        case UI_CURSOR_GRAB:        return [NSCursor openHandCursor];
        case UI_CURSOR_GRABBING:    return [NSCursor closedHandCursor];
        case UI_CURSOR_NOT_ALLOWED: return [NSCursor operationNotAllowedCursor];
        case UI_CURSOR_WAIT:        return ns_wait_cursor();
        case UI_CURSOR_RESIZE_NESW:
#if defined(__MAC_15_0)
            if (@available(macOS 15.0, *)) {
                return [NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopRight
                                                  inDirections:NSCursorFrameResizeDirectionsAll];
            }
#endif
            return [NSCursor crosshairCursor];
        case UI_CURSOR_RESIZE_NWSE:
#if defined(__MAC_15_0)
            if (@available(macOS 15.0, *)) {
                return [NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopLeft
                                                  inDirections:NSCursorFrameResizeDirectionsAll];
            }
#endif
            return [NSCursor crosshairCursor];
        case UI_CURSOR_CELL:        return [NSCursor crosshairCursor];
        default:                    return [NSCursor arrowCursor];
    }
}

static void apply_view_cursor_rects(NSView *view, uint64_t handle, bool include_a11y) {
    BORROW_SHELL(s, handle);
    if (!s) return;
    uint32_t kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
    if (kind != UI_CURSOR_DEFAULT) {
        NSRect bounds = view.bounds;
        if (!NSIsEmptyRect(bounds)) [view addCursorRect:bounds cursor:ns_cursor_for(kind)];
        return;
    }
    if (include_a11y && s->a11y) ui_mac_a11y_reset_cursor_rects(s->a11y);
}

static bool apply_view_cursor_update(uint64_t handle) {
    uint32_t kind = UI_CURSOR_DEFAULT;
    {
        BORROW_SHELL(s, handle);
        if (s) kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
    }
    if (kind != UI_CURSOR_DEFAULT) {
        [ns_cursor_for(kind) set];
        return true;
    }
    return false;
}

@interface UiOverlayMetalView : NSView
@property (nonatomic, assign) uint64_t shellHandle;
@end

static inline const UiOverlayRect *shell_overlay_rects_locked(const MacShell *s) {
    return (s->overlay_hits_len <= UI_OVERLAY_INLINE_CAP) ? s->overlay_hits_inline : s->overlay_hits_heap;
}

static bool shell_overlay_has_hits(MacShell *s) {
    if (!s) return false;
    pthread_mutex_lock(&s->mu);
    bool has = s->overlay_hits_explicit && s->overlay_hits_len > 0u;
    pthread_mutex_unlock(&s->mu);
    return has;
}

// Logical-point tolerance covering integer-point round() sizing (0.5 / ui_scale), EV_RESIZE
// 1/16 pt quantization, and float-to-double rounding at non-unit UI scales.
static inline double shell_overlay_edge_eps(double ui_sc) {
    return 0.5 / ui_sc + 0.0625;
}

static inline void shell_clear_pointer_latch(MacShell *s) {
    s->left_drag_owner = 0u;
    s->left_drag_sibling = nil;
    s->right_mouse_owner = 0u;
    s->middle_drag_owner = 0u;
    s->pointer_on_sibling = false;
    s->has_pending_mouse_down_inactive = false;
    s->pending_mouse_down_inactive = false;
}

// True when a visible overlay blocks keyboard/drag delivery to `view` (legacy callers without
// blood_ui_set_overlay_hits block everything while visible; explicit callers block only when a
// `blocks_input: true` rect in `0..overlay_hits_blocking` covers `view`'s visible bounds in metal_view).
static bool shell_overlay_blocks_view(MacShell *s, bool overlay_active, NSView *view) {
    if (!s || !overlay_active) return false;
    NSView *mv = s->metal_view;
    if (!view || !mv || view.window != mv.window) return false;
    NSRect sr = NSIntersectionRect([mv convertRect:view.bounds fromView:view], mv.bounds);
    double ui_sc = (s->ui_scale > 0.0f) ? (double)s->ui_scale : 1.0;
    pthread_mutex_lock(&s->mu);
    if (!s->overlay_hits_explicit) {
        pthread_mutex_unlock(&s->mu);
        return true;
    }
    bool blocked = false;
    if (s->overlay_hits_blocking > 0u && !NSIsEmptyRect(sr)) {
        double sx0 = sr.origin.x / ui_sc;
        double sy0 = sr.origin.y / ui_sc;
        double sx1 = (sr.origin.x + sr.size.width) / ui_sc;
        double sy1 = (sr.origin.y + sr.size.height) / ui_sc;
        double eps = shell_overlay_edge_eps(ui_sc);
        const UiOverlayRect *rects = shell_overlay_rects_locked(s);
        for (uint32_t i = 0u; i < s->overlay_hits_blocking; i++) {
            UiOverlayRect r = rects[i];
            if ((double)r.x <= sx0 + eps && (double)r.y <= sy0 + eps
                && (double)r.x + (double)r.w >= sx1 - eps
                && (double)r.y + (double)r.h >= sy1 - eps) {
                blocked = true;
                break;
            }
        }
    }
    pthread_mutex_unlock(&s->mu);
    return blocked;
}

static bool shell_overlay_hits_point(uint64_t handle, NSPoint local_pt, bool has_pt, bool inclusive_bottom, NSRect bounds) {
    BORROW_SHELL(s, handle);
    if (!s) return false;
    double ui_sc = (s->ui_scale > 0.0f) ? (double)s->ui_scale : 1.0;
    double lx = local_pt.x / ui_sc;
    double ly = local_pt.y / ui_sc;
    bool has_bounds = !NSIsEmptyRect(bounds);
    double max_pt_x = (double)NSMaxX(bounds);
    double max_pt_y = (double)NSMaxY(bounds);
    double max_x = max_pt_x / ui_sc;
    double max_y = max_pt_y / ui_sc;
    pthread_mutex_lock(&s->mu);
    if (!s->overlay_hits_explicit) {
        pthread_mutex_unlock(&s->mu);
        return true;
    }
    bool hit = false;
    if (has_pt && isfinite(lx) && isfinite(ly)) {
        double eps = shell_overlay_edge_eps(ui_sc);
        const UiOverlayRect *rects = shell_overlay_rects_locked(s);
        for (uint32_t i = 0u; i < s->overlay_hits_len; i++) {
            UiOverlayRect r = rects[i];
            double rx2 = (double)r.x + (double)r.w;
            double ry2 = (double)r.y + (double)r.h;
            // Extend only rect edges already flush with the view's right/bottom bounds so the
            // sub-pixel quantized/rounded-up strip never leaks past a modal (matching
            // shell_overlay_blocks_view's eps). Compare flush edges in unscaled bounds coords
            // so a 1-ULP division rounding near NSMaxX/NSMaxY cannot miss the edge.
            bool flush_r = has_bounds && rx2 >= max_x - eps;
            bool flush_b = has_bounds && ry2 >= max_y - eps;
            bool hit_x = lx >= (double)r.x && (lx < rx2 || (flush_r && (double)local_pt.x < max_pt_x));
            bool hit_y = ly >= (double)r.y && (ly < ry2 || (flush_b && ((double)local_pt.y < max_pt_y || (inclusive_bottom && (double)local_pt.y <= max_pt_y))));
            if (hit_x && hit_y) {
                hit = true;
                break;
            }
        }
    }
    pthread_mutex_unlock(&s->mu);
    return hit;
}

static void apply_overlay_cursor_rects(NSView *view, uint64_t handle) {
    uint32_t kind = UI_CURSOR_DEFAULT;
    float ui_sc = 1.0f;
    bool is_explicit = false;
    uint32_t n = 0u;
    UiOverlayRect stack[UI_OVERLAY_INLINE_CAP];
    UiOverlayRect *buf = NULL;
    {
        BORROW_SHELL(s, handle);
        if (!s) return;
        kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
        if (kind == UI_CURSOR_DEFAULT) return;
        ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
        pthread_mutex_lock(&s->mu);
        is_explicit = s->overlay_hits_explicit;
        n = is_explicit ? s->overlay_hits_len : 0u;
        if (n > 0u) {
            const UiOverlayRect *src = shell_overlay_rects_locked(s);
            if (n <= UI_OVERLAY_INLINE_CAP) {
                memcpy(stack, src, (size_t)n * sizeof(UiOverlayRect));
                buf = stack;
            } else {
                buf = (UiOverlayRect *)malloc((size_t)n * sizeof(UiOverlayRect));
                if (buf) memcpy(buf, src, (size_t)n * sizeof(UiOverlayRect));
                else n = 0u;
            }
        }
        pthread_mutex_unlock(&s->mu);
    }
    NSCursor *cur = ns_cursor_for(kind);
    NSRect bounds = view.bounds;
    if (!NSIsEmptyRect(bounds)) {
        if (!is_explicit) {
            [view addCursorRect:bounds cursor:cur];
        } else {
            double max_pt_x = (double)NSMaxX(bounds);
            double max_pt_y = (double)NSMaxY(bounds);
            double max_x = max_pt_x / ui_sc;
            double max_y = max_pt_y / ui_sc;
            double eps = shell_overlay_edge_eps(ui_sc);
            for (uint32_t i = 0u; i < n; i++) {
                UiOverlayRect r = buf[i];
                double x0 = (double)r.x * ui_sc;
                double y0 = (double)r.y * ui_sc;
                double rx2 = (double)r.x + (double)r.w;
                double ry2 = (double)r.y + (double)r.h;
                double x1 = (rx2 >= max_x - eps) ? max_pt_x : rx2 * ui_sc;
                double y1 = (ry2 >= max_y - eps) ? max_pt_y : ry2 * ui_sc;
                if (x1 > x0 && y1 > y0) {
                    NSRect cr = NSIntersectionRect(bounds, NSMakeRect((CGFloat)x0, (CGFloat)y0, (CGFloat)(x1 - x0), (CGFloat)(y1 - y0)));
                    if (!NSIsEmptyRect(cr)) [view addCursorRect:cr cursor:cur];
                }
            }
        }
    }
    if (buf && buf != stack) free(buf);
}

@implementation UiOverlayMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)isFlipped { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (NSView *)hitTest:(NSPoint)point {
    if (self.isHidden || !NSPointInRect(point, self.frame)) return nil;
    NSPoint local = self.superview ? [self convertPoint:point fromView:self.superview] : point;
    bool inclusive_bottom = (self.superview != nil && !self.superview.isFlipped
        && local.y == self.bounds.origin.y + self.bounds.size.height);
    return shell_overlay_hits_point(self.shellHandle, local, true, inclusive_bottom, self.bounds) ? self : nil;
}
- (void)resetCursorRects {
    [super resetCursorRects];
    if (!self.isHidden) apply_overlay_cursor_rects(self, self.shellHandle);
}
- (void)cursorUpdate:(NSEvent *)event {
    if (!self.isHidden) {
        bool has_pt = (event != nil);
        NSPoint local = has_pt ? [self convertPoint:event.locationInWindow fromView:nil] : NSZeroPoint;
        bool inclusive_bottom = (has_pt && local.y == NSMaxY(self.bounds));
        if (shell_overlay_hits_point(self.shellHandle, local, has_pt, inclusive_bottom, self.bounds)
            && apply_view_cursor_update(self.shellHandle)) return;
    }
    [super cursorUpdate:event];
}
@end

#ifdef UI_METAL_TEST
static _Thread_local bool tl_test_ime_skip_interpret = false;
static _Thread_local uint64_t tl_test_ime_skip_host = 0uLL;
static _Thread_local int      tl_test_ime_skip_hits = 0;
static _Thread_local bool     tl_test_ime_skip_saw_repeat = false;
static _Thread_local bool     tl_test_panel_fire_become_key_on_mouse_down = false;
#endif

@interface UiContentView : NSView
@property (nonatomic, assign) uint64_t shellHandle;
@end

@implementation UiContentView
// Hosted NSViews claimed by an inline UI_A11Y_ROLE_EMBED element are vended directly inside
// that Embed element's accessibilityChildren; filter them out of self.subviews before
// NSAccessibilityUnignoredChildren so both NSControl cells (e.g. NSSecureTextFieldCell) and
// NSView containers (e.g. NSScrollView) are visited once in logical reading order.
- (NSArray *)accessibilityChildren {
    NSArray<NSView *> *subs = self.subviews;
    if (subs.count == 0) return [super accessibilityChildren];
    NSMutableArray<NSView *> *unclaimed = nil;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            pthread_mutex_lock(&s->a11y_mu);
            if (s->a11y) {
                for (NSUInteger i = 0; i < subs.count; i++) {
                    NSView *sub = subs[i];
                    if (ui_mac_a11y_claims_view(s->a11y, (__bridge void *)sub)) {
                        if (!unclaimed) {
                            unclaimed = [NSMutableArray arrayWithCapacity:subs.count - 1];
                            for (NSUInteger j = 0; j < i; j++) [unclaimed addObject:subs[j]];
                        }
                    } else if (unclaimed) {
                        [unclaimed addObject:sub];
                    }
                }
            }
            pthread_mutex_unlock(&s->a11y_mu);
        }
    }
    if (!unclaimed) return [super accessibilityChildren];
    return NSAccessibilityUnignoredChildren(unclaimed);
}

// AppKit retains explicit setAccessibilityParent: overrides even after a view leaves its prior
// window, so refresh any unclaimed subview whose cached parent no longer matches this window.
- (void)didAddSubview:(NSView *)subview {
    [super didAddSubview:subview];
    if (!subview || !self.window) return;
    id expected = NSAccessibilityUnignoredAncestor(self);
    if (!expected) return;
    bool claimed = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            pthread_mutex_lock(&s->a11y_mu);
            if (s->a11y) claimed = ui_mac_a11y_claims_view(s->a11y, (__bridge void *)subview);
            pthread_mutex_unlock(&s->a11y_mu);
        }
    }
    if (!claimed && [subview accessibilityParent] != expected) {
        [subview setAccessibilityParent:expected];
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (!self.window) return;
    id expected = NSAccessibilityUnignoredAncestor(self);
    if (!expected) return;
    NSArray<NSView *> *subs = self.subviews;
    if (subs.count == 0) return;
    NSMutableArray<NSView *> *toRefresh = nil;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            pthread_mutex_lock(&s->a11y_mu);
            for (NSView *sub in subs) {
                if (!s->a11y || !ui_mac_a11y_claims_view(s->a11y, (__bridge void *)sub)) {
                    if (!toRefresh) toRefresh = [NSMutableArray arrayWithCapacity:subs.count];
                    [toRefresh addObject:sub];
                }
            }
            pthread_mutex_unlock(&s->a11y_mu);
        } else {
            toRefresh = [subs mutableCopy];
        }
    }
    for (NSView *sub in toRefresh) {
        if ([sub accessibilityParent] != expected) {
            [sub setAccessibilityParent:expected];
        }
    }
}
@end

@interface UiMetalView : NSView <NSTextInputClient> {
    NSTrackingArea *_trackingArea;
}
@property (nonatomic, assign) uint64_t shellHandle;
@end

@interface UiMetalView () <NSUserInterfaceValidations, NSMenuItemValidation, NSServicesMenuRequestor>
@end

static uint32_t translate_mods(NSEventModifierFlags flags);
static uint32_t pack_down_mods(NSEventModifierFlags flags, uint32_t button, bool was_inactive, NSInteger click_count);
static bool shell_window_inactive_for_click(const MacShell *s);

static bool is_edit_responder_action(SEL action) {
    return action == @selector(copy:)
        || action == @selector(undo:)
        || action == @selector(redo:)
        || action == @selector(cut:)
        || action == @selector(paste:)
        || action == @selector(selectAll:)
        || action == @selector(delete:);
}

static bool shell_can_delete_selection_locked(const MacShell *s) {
    if (s->ime_preedit_len != 0u) return false;
    if (s->text_ctx_valid) {
        uint32_t s0 = s->text_ctx.sel_start <= s->text_ctx_len ? s->text_ctx.sel_start : s->text_ctx_len;
        uint32_t s1 = s->text_ctx.sel_end <= s->text_ctx_len ? s->text_ctx.sel_end : s->text_ctx_len;
        return (s->text_ctx.flags & UI_TEXT_CTX_EDITABLE) != 0u && s1 > s0;
    }
    return s->ime_cursor.active != 0u
        && s->ime_cursor.sel_start != s->ime_cursor.sel_end;
}

static void ui_metal_view_push_edit_key(uint64_t handle, uint32_t mods, int32_t key, int32_t hw_kc) {
    bool wake = false;
    {
        BORROW_SHELL(s, handle);
        if (!s) return;
        bool pushed = inbox_push(s, (HostEvent){
            .kind = 7u,
            .mods = mods,
            .a = key,
            .b = hw_kc,
            .t_ns = shell_now_ns(s),
        });
        wake = pushed && !s->headless && !tl_live_poll.in_appkit_send;
    }
    if (wake) post_wakeup_event();
}

// Enablement of the secondary-click menu. `selectable` marks read-only View.selectable_text,
// whose menu holds only Copy and Select All.
typedef struct UiFieldContextState {
    bool selectable;
    bool has_text;
    bool active;
    bool editable;
    bool has_selection;
    bool composing;
    bool has_pasteboard;
} UiFieldContextState;

@interface UiFieldContextMenuTarget : NSObject <NSMenuItemValidation>
@property (nonatomic, assign) uint64_t shellHandle;
- (void)fieldMenuCut:(id)sender;
- (void)fieldMenuCopy:(id)sender;
- (void)fieldMenuPaste:(id)sender;
- (void)fieldMenuDelete:(id)sender;
- (void)fieldMenuSelectAll:(id)sender;
@end

@implementation UiFieldContextMenuTarget
- (void)pushKey:(int32_t)key mods:(uint32_t)mods hwCode:(int32_t)hwCode {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    HostEvent ev = {
        .kind = 7u,
        .mods = mods,
        .a = key,
        .b = hwCode,
        .t_ns = shell_now_ns(s),
    };
    (void)inbox_push(s, ev);
    if (!s->headless) post_wakeup_event();
}
- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    return menuItem.enabled;
}
- (void)fieldMenuCut:(id)sender       { (void)sender; [self pushKey:'x' mods:UI_MOD_CMD hwCode:0]; }
- (void)fieldMenuCopy:(id)sender      { (void)sender; [self pushKey:'c' mods:UI_MOD_CMD hwCode:0]; }
- (void)fieldMenuPaste:(id)sender     { (void)sender; [self pushKey:'v' mods:UI_MOD_CMD hwCode:0]; }
- (void)fieldMenuDelete:(id)sender    { (void)sender; [self pushKey:UI_KEY_BACKSPACE mods:0u hwCode:kVK_Delete]; }
- (void)fieldMenuSelectAll:(id)sender { (void)sender; [self pushKey:'a' mods:UI_MOD_CMD hwCode:0]; }
@end

// Subclass holds a strong ARC reference to its target for the menu's exact lifetime
// because NSMenuItem.target is weak/unretained.
@interface UiFieldContextMenu : NSMenu
@property (nonatomic, strong) UiFieldContextMenuTarget *menuTarget;
@end

@implementation UiFieldContextMenu
@end

#ifdef UI_METAL_TEST
static _Thread_local bool          tl_test_capture_context_menu = false;
static _Thread_local uint32_t      tl_test_context_menu_count = 0u;
static NSMenu                     *g_test_captured_context_menu = nil;
static id                          g_test_context_pasteboard = nil;
#endif

// Query type availability rather than reading clipboard contents on right-click so macOS
// never triggers a pasteboard-access consent prompt just to open a context menu.
static bool mac_pasteboard_has_string(void) {
    id pb = nil;
#ifdef UI_METAL_TEST
    if (g_test_context_pasteboard) pb = g_test_context_pasteboard;
#endif
    if (!pb) pb = [NSPasteboard generalPasteboard];
    if (!pb) return false;
    return [(NSPasteboard *)pb availableTypeFromArray:@[NSPasteboardTypeString]] != nil;
}

static NSMenu *ui_mac_build_field_context_menu(uint64_t handle, UiFieldContextState st) {
    UiFieldContextMenu *menu = [[UiFieldContextMenu alloc] initWithTitle:@"Edit"];
    menu.autoenablesItems = NO;
    menu.allowsContextMenuPlugIns = NO;
#if defined(__MAC_15_2) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 150200
    if (@available(macOS 15.2, *)) {
        if ([menu respondsToSelector:@selector(setAutomaticallyInsertsWritingToolsItems:)]) {
            menu.automaticallyInsertsWritingToolsItems = NO;
        }
    }
#endif
    UiFieldContextMenuTarget *target = [[UiFieldContextMenuTarget alloc] init];
    target.shellHandle = handle;
    menu.menuTarget = target;

    if (st.selectable) {
        NSMenuItem *copyText = [menu addItemWithTitle:@"Copy" action:@selector(fieldMenuCopy:) keyEquivalent:@""];
        copyText.target = target;
        copyText.enabled = (st.active && st.has_selection) ? YES : NO;

        NSMenuItem *selectAllText = [menu addItemWithTitle:@"Select All" action:@selector(fieldMenuSelectAll:) keyEquivalent:@""];
        selectAllText.target = target;
        selectAllText.enabled = (st.active && st.has_text) ? YES : NO;
        return menu;
    }

    NSMenuItem *cutItem = [menu addItemWithTitle:@"Cut" action:@selector(fieldMenuCut:) keyEquivalent:@""];
    cutItem.target = target;
    cutItem.enabled = (st.active && st.editable && !st.composing && st.has_selection) ? YES : NO;

    NSMenuItem *copyItem = [menu addItemWithTitle:@"Copy" action:@selector(fieldMenuCopy:) keyEquivalent:@""];
    copyItem.target = target;
    copyItem.enabled = (st.active && !st.composing && st.has_selection) ? YES : NO;

    NSMenuItem *pasteItem = [menu addItemWithTitle:@"Paste" action:@selector(fieldMenuPaste:) keyEquivalent:@""];
    pasteItem.target = target;
    pasteItem.enabled = (st.active && st.editable && st.has_pasteboard) ? YES : NO;

    NSMenuItem *deleteItem = [menu addItemWithTitle:@"Delete" action:@selector(fieldMenuDelete:) keyEquivalent:@""];
    deleteItem.target = target;
    deleteItem.enabled = (st.active && st.editable && !st.composing && st.has_selection) ? YES : NO;

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *selectAllItem = [menu addItemWithTitle:@"Select All" action:@selector(fieldMenuSelectAll:) keyEquivalent:@""];
    selectAllItem.target = target;
    selectAllItem.enabled = (st.active && st.editable) ? YES : NO;

    return menu;
}

static void present_field_context_menu(NSMenu *menu, NSEvent *e, NSView *mv, uint64_t handle) {
    if (!menu || !e || !mv) return;
#ifdef UI_METAL_TEST
    if (tl_test_capture_context_menu) {
        g_test_captured_context_menu = menu;
        tl_test_context_menu_count++;
        return;
    }
#endif
    tl_live_poll.in_appkit_send = true;
    [NSMenu popUpContextMenu:menu withEvent:e forView:mv];
    tl_live_poll.in_appkit_send = false;
    // AppKit's modal menu loop may consume the mouse-up internally, so clear context-menu
    // pointer latches whenever the corresponding button is no longer held.
    if (handle != 0uLL) {
        MacShell *after_s = borrow_shell(handle);
        if (after_s) {
            NSUInteger pressed = [NSEvent pressedMouseButtons];
            if ((pressed & 1u) == 0u && after_s->left_drag_owner == 3u) {
                after_s->left_drag_owner = 0u;
                after_s->left_drag_sibling = nil;
            }
            if ((pressed & 2u) == 0u && after_s->right_mouse_owner == 3u) {
                after_s->right_mouse_owner = 0u;
            }
            end_shell_borrow(after_s);
        }
    }
}

// Queries whether view-local `view_pt` lies over an unoccluded, enabled Blood text field or
// View.selectable_text node and builds its context-menu enablement state. `out_focus_node_id` is
// the node the menu's key chords need focused first, or 0 when it already is. Reads overlay/IME
// state under `s->mu` first, releases `s->mu`, and then queries `s->a11y` under `s->a11y_mu`
// (never holding both locks).
static bool shell_query_field_context(
    MacShell *s, NSPoint view_pt, UiFieldContextState *out_state, uint64_t *out_focus_node_id
) {
    if (!s || !out_state || !out_focus_node_id) return false;
    *out_state = (UiFieldContextState){ 0 };
    *out_focus_node_id = 0uLL;

    double ui_sc = (s->ui_scale > 0.0f) ? (double)s->ui_scale : 1.0;
    double eps = 0.5 + 0.0625 * ui_sc;
    bool has_covering_ov = false;
    float covering_ov[4] = { 0.0f, 0.0f, 0.0f, 0.0f };

    pthread_mutex_lock(&s->mu);
    UiImeCursor cur = s->ime_cursor;
    uint32_t preedit_len = s->ime_preedit_len;
    if (s->overlay_hits_explicit && s->overlay_hits_blocking > 0u) {
        double px = (double)view_pt.x;
        double py = (double)view_pt.y;
        const UiOverlayRect *rects = shell_overlay_rects_locked(s);
        // Blocking overlays are stored in paint order, so the last matching rect is topmost.
        for (uint32_t i = s->overlay_hits_blocking; i > 0u; i--) {
            UiOverlayRect r = rects[i - 1u];
            double rx0 = (double)r.x * ui_sc;
            double ry0 = (double)r.y * ui_sc;
            double rx1 = rx0 + (double)r.w * ui_sc;
            double ry1 = ry0 + (double)r.h * ui_sc;
            if (px >= rx0 && px < rx1 && py >= ry0 && py < ry1) {
                has_covering_ov = true;
                covering_ov[0] = (float)(rx0 - eps);
                covering_ov[1] = (float)(ry0 - eps);
                covering_ov[2] = (float)((rx1 - rx0) + 2.0 * eps);
                covering_ov[3] = (float)((ry1 - ry0) + 2.0 * eps);
                break;
            }
        }
    }
    pthread_mutex_unlock(&s->mu);

    uint64_t a11y_nodes = 0uLL;
    UiMacTextHit hit = { 0 };
    bool hit_text = false;

    pthread_mutex_lock(&s->a11y_mu);
    if (s->a11y) {
        a11y_nodes = ui_mac_a11y_node_count(s->a11y);
        hit_text = ui_mac_a11y_text_at(
            s->a11y, (float)view_pt.x, (float)view_pt.y,
            has_covering_ov ? covering_ov : NULL, &hit);
    }
    pthread_mutex_unlock(&s->a11y_mu);

    if (!hit_text && a11y_nodes == 0uLL && cur.active != 0u) {
        double cw = (cur.w > 0.0f) ? (double)cur.w : 1.5;
        double ch = (cur.h > 0.0f) ? (double)cur.h : 0.0;
        NSRect caret_r = NSMakeRect((CGFloat)((double)cur.x * ui_sc),
                                    (CGFloat)((double)cur.y * ui_sc),
                                    (CGFloat)(cw * ui_sc),
                                    (CGFloat)(ch * ui_sc));
        NSRect ov_r = has_covering_ov
            ? NSMakeRect((CGFloat)covering_ov[0], (CGFloat)covering_ov[1],
                         (CGFloat)covering_ov[2], (CGFloat)covering_ov[3])
            : NSZeroRect;
        if (NSPointInRect(view_pt, caret_r) && (!has_covering_ov || NSContainsRect(ov_r, caret_r))) {
            hit_text = true;
            hit = (UiMacTextHit){ .focused = true };
        }
    }
    if (!hit_text) return false;

    *out_focus_node_id = hit.focused ? 0uLL : hit.node_id;
    if (hit.selectable) {
        // `text_range` describes the focused node, so an unfocused one has nothing to copy yet.
        *out_state = (UiFieldContextState){
            .selectable = true,
            .has_text = hit.has_text,
            .active = true,
            .has_selection = hit.focused && cur.text_range != 0u,
        };
        return true;
    }

    bool has_pb = mac_pasteboard_has_string();
    if (hit.focused) {
        bool ime_active = (cur.active != 0u);
        bool editable = !hit.read_only;
        bool composing = ime_active && (preedit_len > 0u);
        bool has_sel = ime_active && !composing && (cur.sel_start != cur.sel_end);
        *out_state = (UiFieldContextState){
            .active = true,
            .editable = editable,
            .has_selection = has_sel,
            .composing = composing,
            .has_pasteboard = has_pb,
        };
    } else {
        *out_state = (UiFieldContextState){
            .active = true,
            .editable = !hit.read_only,
            .has_selection = false,
            .composing = false,
            .has_pasteboard = has_pb,
        };
    }
    return true;
}

static bool event_is_ctrl_secondary_click(NSEvent *e) {
    if (!e || e.type != NSEventTypeLeftMouseDown) return false;
    NSEventModifierFlags mask = NSEventModifierFlagControl
        | NSEventModifierFlagCommand
        | NSEventModifierFlagOption
        | NSEventModifierFlagShift;
    return (e.modifierFlags & mask) == NSEventModifierFlagControl;
}

static bool shell_hit_is_window_chrome(const MacShell *s, NSView *hit_v) {
    if (!s || s->is_panel || !hit_v || !s->metal_view) return false;
    return hit_v != s->metal_view && ![hit_v isDescendantOf:s->metal_view];
}

@implementation UiMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)isFlipped { return YES; }
- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
#ifdef UI_METAL_TEST
- (void)interpretKeyEvents:(NSArray<NSEvent *> *)eventArray {
    if (tl_test_ime_skip_interpret) {
        tl_test_ime_skip_hits++;
        if (tl_test_ime_skip_host != 0uLL) {
            BORROW_SHELL(ms, tl_test_ime_skip_host);
            if (ms) {
                pthread_mutex_lock(&ms->mu);
                tl_test_ime_skip_saw_repeat = ms->ime_key_repeat;
                pthread_mutex_unlock(&ms->mu);
            }
        }
        return;
    }
    [super interpretKeyEvents:eventArray];
}
#endif

- (void)mouseDown:(NSEvent *)e {
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s && !s->is_panel) {
            bool was_inactive = s->has_pending_mouse_down_inactive
                ? s->pending_mouse_down_inactive
                : shell_window_inactive_for_click(s);
            s->has_pending_mouse_down_inactive = false;
            s->pending_mouse_down_inactive = false;
            s->pointer_on_sibling = false;
            double inv_ui = (s->ui_scale > 0.0f) ? (1.0 / (double)s->ui_scale) : 1.0;
            NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
            inbox_push(s, (HostEvent){
                .kind = 4u,
                .mods = pack_down_mods(e.modifierFlags, 0u, was_inactive, e.clickCount),
                .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                .t_ns = shell_now_ns(s),
            });
        }
    }
#ifdef UI_METAL_TEST
    if (tl_test_panel_fire_become_key_on_mouse_down) {
        id<NSWindowDelegate> pdel = nil;
        NSWindow *pwin = nil;
        {
            BORROW_SHELL(ps, self.shellHandle);
            if (ps && ps->is_panel) {
                pdel = (id<NSWindowDelegate>)ps->delegate;
                pwin = ps->window;
            }
        }
        if (pdel && pwin && [pdel respondsToSelector:@selector(windowDidBecomeKey:)]) {
            [pdel windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:pwin]];
        }
    }
#endif
    [super mouseDown:e];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea) {
        [self removeTrackingArea:_trackingArea];
        _trackingArea = nil;
    }
    NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited |
                                 NSTrackingMouseMoved |
                                 NSTrackingActiveAlways |
                                 NSTrackingInVisibleRect;
    _trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:opts owner:self userInfo:nil];
    [self addTrackingArea:_trackingArea];
}

- (void)mouseExited:(NSEvent *)e {
    (void)e;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    if (s->left_drag_owner != 0u || s->right_mouse_owner != 0u || s->middle_drag_owner != 0u
        || ([NSEvent pressedMouseButtons] & 7u) != 0u) return;
    inbox_push(s, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = shell_now_ns(s) });
    post_wakeup_event();
}

- (void)viewWillStartLiveResize {
    [super viewWillStartLiveResize];
    BORROW_SHELL(s, self.shellHandle);
    if (s) s->in_live_resize = true;
}

- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    NSWindow *shadow_win = nil;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (!s) return;
        s->in_live_resize = false;
        s->sync_next_present = false;
        if (s->shadow_dirty && s->window) {
            s->shadow_dirty = false;
            shadow_win = s->window;
        }
    }
    if (shadow_win) [shadow_win invalidateShadow];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->metal) return;
    // Dragging the window between a 1x and a 2x display keeps its point size but doubles its
    // pixel count: hand the renderer the new backing scale so its rasters and glyph atlas match
    // the screen the window is on now.
    float prev_scale = s->scale;
    float scale = s->window ? (float)s->window.backingScaleFactor : s->scale;
    if (scale < 1.0f) scale = 2.0f;
    s->scale = scale;
    sync_metal_scale(s);
    if (fabsf(scale - prev_scale) > 0.001f) {
        s->sync_next_present = true;
        float ui_sc = (s->ui_scale > 0.0f) ? s->ui_scale : 1.0f;
        NSSize sz = self.bounds.size;
        bool use_bounds = !s->is_panel && sz.width >= 10.0 && sz.height >= 10.0;
        float ev_w = use_bounds ? ((float)sz.width / ui_sc) : (float)s->w_pt;
        float ev_h = use_bounds ? ((float)sz.height / ui_sc) : (float)s->h_pt;
        HostEvent ev = {
            .kind = 2u, .mods = 0,
            .a = (int32_t)roundf(ev_w * 16.0f),
            .b = (int32_t)roundf(ev_h * 16.0f),
            .t_ns = shell_now_ns(s),
        };
        shell_record_ev_size(s, ev.a, ev.b);
        uint64_t target_handle = s->handle;
        bool queued = dispatch_live_modal_event(&s, ev);
        if (!s) s = borrow_shell(target_handle);
        if (s && queued && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
    }
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->metal || newSize.width < 10 || newSize.height < 10) return;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    if (s->window) {
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
    }
    if (s->resizing_programmatic) {
        s->sync_next_present = true;
        s->shadow_dirty = true;
        layout_backdrop(s, newSize);
        sync_metal_scale(s);
        float ev_w = s->is_panel ? (float)s->w_pt : ((float)newSize.width / ui_sc);
        float ev_h = s->is_panel ? (float)s->h_pt : ((float)newSize.height / ui_sc);
        shell_record_ev_size(s, (int32_t)roundf(ev_w * 16.0f), (int32_t)roundf(ev_h * 16.0f));
        return;
    }
    uint32_t nw = (uint32_t)lround(newSize.width / (double)ui_sc);
    uint32_t nh = (uint32_t)lround(newSize.height / (double)ui_sc);
    if (s->is_panel && fabs(newSize.width - round((double)s->w_pt * (double)ui_sc)) <= 1.0) {
        nw = s->w_pt;
    }
    if (s->is_panel && fabs(newSize.height - round((double)s->h_pt * (double)ui_sc)) <= 1.0) {
        nh = s->h_pt;
    }
    if (nw != s->w_pt || nh != s->h_pt) {
        s->sync_next_present = true;
        s->shadow_dirty = true;
    }
    s->w_pt = nw;
    s->h_pt = nh;
    layout_backdrop(s, newSize);
    sync_metal_scale(s);
    float ev_w = s->is_panel ? (float)s->w_pt : ((float)newSize.width / ui_sc);
    float ev_h = s->is_panel ? (float)s->h_pt : ((float)newSize.height / ui_sc);
    HostEvent ev = {
        .kind = 2u, .mods = 0,
        .a = (int32_t)roundf(ev_w * 16.0f),
        .b = (int32_t)roundf(ev_h * 16.0f),
        .t_ns = shell_now_ns(s),
    };
    shell_record_ev_size(s, ev.a, ev.b);
    uint64_t target_handle = s->handle;
    bool prev_in_set = s->in_set_frame_size;
    s->in_set_frame_size = true;
    bool queued = dispatch_live_modal_event(&s, ev);
    if (!s) s = borrow_shell(target_handle);
    if (s) {
        s->in_set_frame_size = prev_in_set;
        if (queued && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
    }
}

// --- Accessibility container forwarding (reads cached UiMacA11y, never touches mut App) ---
- (BOOL)isAccessibilityElement { return NO; }

- (void)resetCursorRects {
    [super resetCursorRects];
    apply_view_cursor_rects(self, self.shellHandle, true);
}

- (void)cursorUpdate:(NSEvent *)event {
    if (apply_view_cursor_update(self.shellHandle)) return;
    [super cursorUpdate:event];
}

- (NSArray *)accessibilityChildren {
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->a11y) return @[];
    NSArray *kids = (__bridge NSArray *)ui_mac_a11y_root_children(s->a11y);
    return kids ? [kids copy] : @[];
}

- (id)accessibilityFocusedUIElement {
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s && s->a11y) {
            id el = (__bridge id)ui_mac_a11y_focused_element(s->a11y);
            if (el) return el;
        }
    }
    return [super accessibilityFocusedUIElement];
}

- (id)accessibilityHitTest:(NSPoint)point {
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s && s->a11y) {
            id hit = (__bridge id)ui_mac_a11y_hit_test(s->a11y, (float)point.x, (float)point.y);
            if (hit) return hit;
        }
    }
    return [super accessibilityHitTest:point];
}

// --- NSTextInputClient (CJK / dead-key / accent / dictation IME; reads committed text_ctx/ime_cursor) ---
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    NSString *str = plain_string_from_ime(string);
    NSUInteger u16_len = str.length;
    if (u16_len > (NSUInteger)UI_TEXT_CTX_MAX_BYTES) {
        pthread_mutex_lock(&s->mu);
        s->ime_key_repeat = false;
        s->ime_handled_key = true;
        pthread_mutex_unlock(&s->mu);
        return;
    }
    uint8_t stack_utf8[UI_IME_BUF_CAP];
    uint8_t *heap_utf8 = NULL;
    uint8_t *raw_buf = stack_utf8;
    size_t raw_cap = UI_IME_BUF_CAP - 1u;
    size_t worst_utf8 = (size_t)u16_len * 3u;
    if (worst_utf8 > raw_cap) {
        size_t alloc_cap = worst_utf8 > (size_t)UI_TEXT_CTX_MAX_BYTES ? (size_t)UI_TEXT_CTX_MAX_BYTES : worst_utf8;
        heap_utf8 = (uint8_t *)malloc(alloc_cap + 1u);
        if (!heap_utf8) {
            pthread_mutex_lock(&s->mu);
            s->ime_key_repeat = false;
            s->ime_handled_key = true;
            pthread_mutex_unlock(&s->mu);
            return;
        }
        raw_buf = heap_utf8;
        raw_cap = alloc_cap;
    }
    size_t raw_len = nsstring_to_utf8(str, raw_buf, raw_cap);
    uint64_t ts = shell_now_ns(s);
    bool wake = false;
    pthread_mutex_lock(&s->mu);
    if (s->text_ctx_valid && (s->text_ctx.flags & UI_TEXT_CTX_EDITABLE) == 0u) {
        s->ime_had_preedit = false;
        s->ime_key_repeat = false;
        s->ime_handled_key = true;
        pthread_mutex_unlock(&s->mu);
        free(heap_utf8);
        return;
    }
    bool composed = s->ime_preedit_len > 0u || s->ime_had_preedit;
    bool repeat = s->ime_in_key && s->ime_key_repeat && !composed;
    s->ime_had_preedit = false;
    s->ime_key_repeat = false;
    bool had_preedit = s->ime_preedit_len > 0u;
    uint32_t raw_rep_s = 0u, raw_rep_e = 0u, rep_rev_lo = 0u;
    bool has_rep = replacement_range_to_utf8_locked(
        s, replacementRange, had_preedit, s->ime_preedit_len,
        (const uint8_t *)s->ime_preedit, &raw_rep_s, &raw_rep_e, &rep_rev_lo
    );
    bool pushed = shell_commit_text_locked(
        s, raw_buf, raw_len, had_preedit, composed, repeat,
        has_rep, raw_rep_s, raw_rep_e, rep_rev_lo, ts, NULL
    );
    wake = pushed && !s->headless && !s->ime_in_key && !tl_live_poll.in_appkit_send;
    s->ime_handled_key = true;
    pthread_mutex_unlock(&s->mu);
    free(heap_utf8);
    if (wake) post_wakeup_event();
}

- (void)doCommandBySelector:(SEL)selector {
    (void)selector;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    pthread_mutex_lock(&s->mu);
    s->ime_handled_key = false;
    s->ime_key_repeat = false;
    pthread_mutex_unlock(&s->mu);
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    NSString *str = plain_string_from_ime(string);
    uint8_t utf8[UI_IME_BUF_CAP];
    uint32_t copy_len = (uint32_t)nsstring_to_utf8(str, utf8, UI_IME_BUF_CAP - 1u);
    uint32_t sel_s = 0u;
    uint32_t sel_e = 0u;
    if (selectedRange.location != NSNotFound && copy_len > 0u) {
        NSUInteger end_u16 = selectedRange.length > (NSUIntegerMax - selectedRange.location)
            ? NSUIntegerMax
            : selectedRange.location + selectedRange.length;
        sel_s = utf16_offset_to_utf8(utf8, copy_len, selectedRange.location);
        sel_e = utf16_offset_to_utf8(utf8, copy_len, end_u16);
        if (sel_s > sel_e) { uint32_t tmp = sel_s; sel_s = sel_e; sel_e = tmp; }
    }
    uint64_t ts = shell_now_ns(s);
    pthread_mutex_lock(&s->mu);
    if (s->text_ctx_valid && (s->text_ctx.flags & UI_TEXT_CTX_EDITABLE) == 0u) {
        s->ime_key_repeat = false;
        s->ime_handled_key = true;
        pthread_mutex_unlock(&s->mu);
        return;
    }
    uint32_t raw_rep_s = 0u, raw_rep_e = 0u, rep_rev_lo = 0u;
    bool had_preedit = s->ime_preedit_len > 0u;
    bool need_select = (copy_len > 0u) && replacement_range_to_utf8_locked(
        s, replacementRange, had_preedit, s->ime_preedit_len,
        (const uint8_t *)s->ime_preedit, &raw_rep_s, &raw_rep_e, &rep_rev_lo
    );
    uint32_t rep_s = raw_rep_s;
    uint32_t rep_e = raw_rep_e;
    uint8_t pre_buf[UI_IME_BUF_CAP];
    const uint8_t *pre_src = utf8;
    uint32_t pre_len = copy_len;
    if (need_select) {
        expand_grapheme_range_utf8(s->text_ctx_buf, s->text_ctx_len, raw_rep_s, raw_rep_e, &rep_s, &rep_e);
        uint32_t pref_len = raw_rep_s - rep_s;
        uint32_t suf_len = rep_e - raw_rep_e;
        if ((pref_len > 0u || suf_len > 0u) && s->text_ctx_buf) {
            if ((uint64_t)pref_len + (uint64_t)copy_len + (uint64_t)suf_len > (uint64_t)(UI_IME_BUF_CAP - 1u)) {
                s->ime_key_repeat = false;
                s->ime_handled_key = true;
                pthread_mutex_unlock(&s->mu);
                return;
            }
            if (pref_len > 0u) memcpy(pre_buf, s->text_ctx_buf + rep_s, (size_t)pref_len);
            memcpy(pre_buf + pref_len, utf8, (size_t)copy_len);
            if (suf_len > 0u) memcpy(pre_buf + pref_len + copy_len, s->text_ctx_buf + raw_rep_e, (size_t)suf_len);
            pre_src = pre_buf;
            pre_len = pref_len + copy_len + suf_len;
            sel_s += pref_len;
            sel_e += pref_len;
        }
    }
    s->ime_key_repeat = false;
    HostEvent saved_sel = { 0 };
    bool had_saved_select = inbox_drop_stale_preedit_locked(s, &saved_sel);
    if (inbox_tail_is_preedit_clear_locked(s)) {
        s->inbox_tail = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
    }
    bool pushed = false;
    bool emit_select = (pre_len > 0u) && (need_select || had_saved_select);
    if (emit_select) {
        HostEvent sel_ev = need_select
            ? (HostEvent){ .kind = UI_EV_SELECT, .mods = rep_rev_lo, .a = (int32_t)rep_s, .b = (int32_t)rep_e, .t_ns = ts }
            : (HostEvent){ .kind = UI_EV_SELECT, .mods = saved_sel.mods, .a = saved_sel.a, .b = saved_sel.b, .t_ns = ts };
        while (inbox_free_locked(s) < 2u) {
            if (!ui_inbox_evict_one(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail)) break;
        }
        if (inbox_free_locked(s) >= 2u && inbox_push_locked(s, sel_ev)) {
            pushed = inbox_push_locked(s, (HostEvent){
                .kind = UI_EV_PREEDIT,
                .mods = pre_len | UI_PREEDIT_GUARDED,
                .a = (int32_t)sel_s,
                .b = (int32_t)sel_e,
                .t_ns = ts,
            });
            if (!pushed && s->inbox_head != s->inbox_tail) {
                s->inbox_tail = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
            } else if (pushed && need_select) {
                if (!s->ime_saved_sel_valid && s->text_ctx_valid) {
                    s->ime_saved_sel_start = s->text_ctx.sel_start;
                    s->ime_saved_sel_end = s->text_ctx.sel_end;
                    s->ime_saved_sel_valid = true;
                }
                s->text_ctx.sel_start = rep_s;
                s->text_ctx.sel_end = rep_e;
            }
        }
    } else {
        if (pre_len == 0u) {
            if (s->ime_saved_sel_valid && s->text_ctx_valid) {
                s->text_ctx.sel_start = s->ime_saved_sel_start <= s->text_ctx_len ? s->ime_saved_sel_start : s->text_ctx_len;
                s->text_ctx.sel_end = s->ime_saved_sel_end <= s->text_ctx_len ? s->ime_saved_sel_end : s->text_ctx_len;
            }
            s->ime_saved_sel_valid = false;
        }
        pushed = inbox_push_locked(s, (HostEvent){
            .kind = UI_EV_PREEDIT,
            .mods = pre_len,
            .a = (int32_t)sel_s,
            .b = (int32_t)sel_e,
            .t_ns = ts,
        });
    }
    if (pushed || pre_len == 0u) {
        if (pre_len > 0u) memcpy(s->ime_preedit, pre_src, (size_t)pre_len);
        s->ime_preedit[pre_len] = '\0';
        s->ime_preedit_len = pre_len;
        if (s->ime_in_key && pre_len > 0u) s->ime_had_preedit = true;
        s->ime_preedit_sel_start = sel_s;
        s->ime_preedit_sel_end = sel_e;
    }
    bool wake = pushed && !s->headless && !s->ime_in_key && !tl_live_poll.in_appkit_send;
    s->ime_handled_key = true;
    pthread_mutex_unlock(&s->mu);
    if (wake) post_wakeup_event();
}

- (void)unmarkText {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return;
    uint64_t ts = shell_now_ns(s);
    pthread_mutex_lock(&s->mu);
    bool pushed = false;
    bool had = s->ime_preedit_len > 0u;
    (void)inbox_drop_stale_preedit_locked(s, NULL);
    if (s->ime_saved_sel_valid && s->text_ctx_valid) {
        s->text_ctx.sel_start = s->ime_saved_sel_start <= s->text_ctx_len ? s->ime_saved_sel_start : s->text_ctx_len;
        s->text_ctx.sel_end = s->ime_saved_sel_end <= s->text_ctx_len ? s->ime_saved_sel_end : s->text_ctx_len;
    }
    s->ime_saved_sel_valid = false;
    s->ime_preedit_len = 0u;
    s->ime_key_repeat = false;
    s->ime_preedit_sel_start = 0u;
    s->ime_preedit_sel_end = 0u;
    s->ime_preedit[0] = '\0';
    if (had && !inbox_tail_is_preedit_clear_locked(s)) {
        pushed = inbox_push_locked(s, (HostEvent){ .kind = UI_EV_PREEDIT, .mods = 0u, .a = 0, .b = 0, .t_ns = ts });
    }
    bool wake = pushed && !s->headless && !s->ime_in_key && !tl_live_poll.in_appkit_send;
    s->ime_handled_key = true;
    pthread_mutex_unlock(&s->mu);
    if (wake) post_wakeup_event();
}

- (NSRange)selectedRange {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NSMakeRange(NSNotFound, 0);
    TextContextSnap snap;
    snapshot_text_context(s, &snap);
    NSRange res = NSMakeRange(NSNotFound, 0);
    if (snap.valid) {
        uint32_t sel_lo = snap.ctx.sel_start <= snap.len ? snap.ctx.sel_start : snap.len;
        uint32_t sel_hi = snap.ctx.sel_end <= snap.len ? snap.ctx.sel_end : snap.len;
        if (sel_lo > sel_hi) { uint32_t tmp = sel_lo; sel_lo = sel_hi; sel_hi = tmp; }
        NSUInteger anchor = utf8_byte_offset_to_utf16(snap.bytes, snap.len, sel_lo);
        if (snap.preedit_len > 0u) {
            NSUInteger s16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_start);
            NSUInteger e16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_end);
            res = NSMakeRange(anchor + s16, e16 >= s16 ? (e16 - s16) : 0u);
        } else {
            NSUInteger end16 = utf8_byte_offset_to_utf16(snap.bytes, snap.len, sel_hi);
            res = NSMakeRange(anchor, end16 >= anchor ? (end16 - anchor) : 0u);
        }
    } else if (snap.ime_cursor.active || snap.preedit_len > 0u) {
        NSUInteger anchor = snap.ime_cursor.active ? (NSUInteger)snap.ime_cursor.sel_start : 0u;
        if (snap.preedit_len > 0u) {
            NSUInteger s16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_start);
            NSUInteger e16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_end);
            res = NSMakeRange(anchor + s16, e16 >= s16 ? (e16 - s16) : 0u);
        } else {
            uint32_t end = snap.ime_cursor.sel_end >= snap.ime_cursor.sel_start
                ? snap.ime_cursor.sel_end : snap.ime_cursor.sel_start;
            res = NSMakeRange(anchor, (NSUInteger)(end - snap.ime_cursor.sel_start));
        }
    }
    text_context_snap_free(&snap);
    return res;
}

- (NSRange)markedRange {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NSMakeRange(NSNotFound, 0);
    TextContextSnap snap;
    snapshot_text_context(s, &snap);
    NSRange res = NSMakeRange(NSNotFound, 0);
    if (snap.preedit_len > 0u) {
        NSUInteger anchor = 0u;
        if (snap.valid) {
            uint32_t sel_lo = snap.ctx.sel_start <= snap.len ? snap.ctx.sel_start : snap.len;
            anchor = utf8_byte_offset_to_utf16(snap.bytes, snap.len, sel_lo);
        } else if (snap.ime_cursor.active) {
            anchor = (NSUInteger)snap.ime_cursor.sel_start;
        }
        res = NSMakeRange(anchor, utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_len));
    }
    text_context_snap_free(&snap);
    return res;
}

- (BOOL)hasMarkedText {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NO;
    pthread_mutex_lock(&s->mu);
    bool has = s->ime_preedit_len > 0u;
    pthread_mutex_unlock(&s->mu);
    return has ? YES : NO;
}

- (nullable NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange {
    if (actualRange) *actualRange = NSMakeRange(NSNotFound, 0);
    BORROW_SHELL(s, self.shellHandle);
    if (!s || range.location == NSNotFound) return nil;
    TextContextSnap snap;
    snapshot_text_context(s, &snap);
    NSAttributedString *result = nil;
    if (snap.valid) {
        TextContextEffective eff;
        if (text_context_build_effective(&snap, &eff)) {
            NSUInteger total_u16 = utf8_byte_offset_to_utf16(eff.bytes, eff.len, eff.len);
            if (range.location <= total_u16) {
                NSUInteger avail = total_u16 - range.location;
                NSUInteger rlen = range.length < avail ? range.length : avail;
                if (rlen == 0u) {
                    if (range.length == 0u) {
                        uint32_t b0 = utf16_offset_to_utf8(eff.bytes, eff.len, range.location);
                        NSUInteger a0 = utf8_byte_offset_to_utf16(eff.bytes, eff.len, b0);
                        if (actualRange) *actualRange = NSMakeRange(a0, 0u);
                        result = [[NSAttributedString alloc] initWithString:@""];
                    }
                } else {
                    uint32_t b0 = utf16_offset_to_utf8(eff.bytes, eff.len, range.location);
                    uint32_t b1 = utf16_offset_to_utf8_ceil(eff.bytes, eff.len, range.location + rlen);
                    if (b1 > b0 && eff.bytes) {
                        NSString *sub = [[NSString alloc] initWithBytes:eff.bytes + b0
                                                                 length:(NSUInteger)(b1 - b0)
                                                               encoding:NSUTF8StringEncoding];
                        if (sub) {
                            if (actualRange) {
                                NSUInteger a0 = utf8_byte_offset_to_utf16(eff.bytes, eff.len, b0);
                                NSUInteger a1 = utf8_byte_offset_to_utf16(eff.bytes, eff.len, b1);
                                *actualRange = NSMakeRange(a0, a1 >= a0 ? (a1 - a0) : 0u);
                            }
                            result = [[NSAttributedString alloc] initWithString:sub];
                        }
                    }
                }
            }
            text_context_effective_free(&eff);
        }
    } else if (snap.preedit_len > 0u) {
        NSUInteger anchor = snap.ime_cursor.active ? (NSUInteger)snap.ime_cursor.sel_start : 0u;
        NSRange inter = NSIntersectionRange(
            range,
            NSMakeRange(anchor, utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_len))
        );
        if (inter.length > 0u) {
            uint32_t b0 = utf16_offset_to_utf8(snap.preedit, snap.preedit_len, inter.location - anchor);
            uint32_t b1 = utf16_offset_to_utf8_ceil(snap.preedit, snap.preedit_len, (inter.location - anchor) + inter.length);
            if (b1 > b0) {
                NSString *sub = [[NSString alloc] initWithBytes:snap.preedit + b0
                                                         length:(NSUInteger)(b1 - b0)
                                                       encoding:NSUTF8StringEncoding];
                if (sub) {
                    if (actualRange) {
                        NSUInteger a0 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, b0);
                        NSUInteger a1 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, b1);
                        *actualRange = NSMakeRange(anchor + a0, a1 >= a0 ? (a1 - a0) : 0u);
                    }
                    result = [[NSAttributedString alloc] initWithString:sub];
                }
            }
        }
    }
    text_context_snap_free(&snap);
    return result;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
    return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange {
    if (actualRange) *actualRange = range;
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NSZeroRect;
    TextContextSnap snap;
    snapshot_text_context(s, &snap);
    NSRect result = NSZeroRect;
    if (snap.valid) {
        result = shell_text_ctx_rect_for_range(s, self, &snap, range, actualRange, false, NSZeroRect);
    } else {
        UiImeCursor c = snap.ime_cursor;
        double ui_sc = (double)snap.ui_scale;
        double x = isfinite(c.x) ? (double)c.x : 0.0;
        double y = isfinite(c.y) ? (double)c.y : 0.0;
        double w = (isfinite(c.w) && c.w > 0.0f) ? (double)c.w : 1.0;
        double h = (isfinite(c.h) && c.h > 0.0f) ? (double)c.h : 16.0;
        NSRect vr = NSMakeRect(x * ui_sc, y * ui_sc, w * ui_sc, h * ui_sc);
        if (!self.window) {
            result = vr;
        } else {
            NSRect wr = [self convertRect:vr toView:nil];
            result = [self.window convertRectToScreen:wr];
        }
    }
    text_context_snap_free(&snap);
    return result;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NSNotFound;
    TextContextSnap snap;
    snapshot_text_context(s, &snap);
    if (!snap.valid) {
        text_context_snap_free(&snap);
        return NSNotFound;
    }
    NSPoint vp = point;
    if (self.window) {
        NSRect sr = NSMakeRect(point.x, point.y, 0.0, 0.0);
        NSRect wr = [self.window convertRectFromScreen:sr];
        vp = [self convertPoint:wr.origin fromView:nil];
    }
    NSRect bounds = self.bounds;
    if (!NSIsEmptyRect(bounds) && !NSPointInRect(vp, NSInsetRect(bounds, -1.0, -1.0))) {
        text_context_snap_free(&snap);
        return NSNotFound;
    }
    double ui_sc = (double)snap.ui_scale;
    double lx = vp.x / ui_sc;
    double ly = vp.y / ui_sc;
    double base_x = isfinite(snap.ctx.x) ? (double)snap.ctx.x : 0.0;
    double base_y = isfinite(snap.ctx.y) ? (double)snap.ctx.y : 0.0;
    float size_pt = (isfinite(snap.ctx.size_pt) && snap.ctx.size_pt > 0.0f) ? snap.ctx.size_pt : 13.0f;
    double h = (isfinite(snap.ctx.h) && snap.ctx.h > 0.0f) ? (double)snap.ctx.h : (double)size_pt;
    if (!isfinite(lx) || !isfinite(ly) || ly < base_y - 1.0 || ly > base_y + h + 1.0) {
        text_context_snap_free(&snap);
        return NSNotFound;
    }
    NSUInteger result = NSNotFound;
    TextContextEffective eff;
    if (text_context_build_effective(&snap, &eff)) {
        if (eff.len == 0u || !eff.bytes) {
            result = NSNotFound;
        } else if (s->metal) {
            uint32_t scalar_count = 0u;
            for (uint32_t i = 0u; i < eff.len; ) {
                NSUInteger su16 = 0u;
                uint32_t sb = utf8_scalar_step(eff.bytes, eff.len, i, &su16);
                if (sb == 0u) break;
                i += sb;
                scalar_count++;
            }
            uint32_t stops = scalar_count + 1u;
            enum { STACK_STOPS = 256 };
            uint64_t stack_bytes[STACK_STOPS];
            NSUInteger stack_u16[STACK_STOPS];
            float stack_xs[STACK_STOPS];
            uint64_t *bytes_arr = stack_bytes;
            NSUInteger *u16_arr = stack_u16;
            float *xs_arr = stack_xs;
            bool heap_alloc = stops > STACK_STOPS;
            if (heap_alloc) {
                bytes_arr = (uint64_t *)malloc((size_t)stops * sizeof(uint64_t));
                u16_arr = (NSUInteger *)malloc((size_t)stops * sizeof(NSUInteger));
                xs_arr = (float *)malloc((size_t)stops * sizeof(float));
            }
            if (bytes_arr && u16_arr && xs_arr) {
                uint32_t k = 0u;
                NSUInteger u16_pos = 0u;
                bytes_arr[0] = 0uLL;
                u16_arr[0] = 0u;
                for (uint32_t i = 0u; i < eff.len && k < scalar_count; ) {
                    NSUInteger su16 = 0u;
                    uint32_t sb = utf8_scalar_step(eff.bytes, eff.len, i, &su16);
                    if (sb == 0u) break;
                    i += sb;
                    u16_pos += su16;
                    k++;
                    bytes_arr[k] = (uint64_t)i;
                    u16_arr[k] = u16_pos;
                }
                uint32_t actual_stops = k + 1u;
                uint64_t got = ui_metal_field_offsets(
                    s->metal, eff.bytes, eff.len, size_pt, (uint64_t)snap.ctx.face,
                    bytes_arr, (uint64_t)actual_stops, xs_arr, (uint64_t)actual_stops
                );
                if (got == (uint64_t)actual_stops && actual_stops >= 2u) {
                    double local_x = lx - base_x;
                    double min_x = (double)xs_arr[0];
                    double max_x = (double)xs_arr[0];
                    for (uint32_t j = 1u; j < actual_stops; j++) {
                        if ((double)xs_arr[j] < min_x) min_x = (double)xs_arr[j];
                        if ((double)xs_arr[j] > max_x) max_x = (double)xs_arr[j];
                    }
                    if (local_x < min_x - 1.0 || local_x > max_x + 1.0) {
                        result = NSNotFound;
                    } else if (local_x < min_x) {
                        result = ((double)xs_arr[0] <= (double)xs_arr[actual_stops - 1u])
                            ? u16_arr[0] : u16_arr[actual_stops - 1u];
                    } else if (local_x >= max_x) {
                        result = ((double)xs_arr[0] <= (double)xs_arr[actual_stops - 1u])
                            ? u16_arr[actual_stops - 1u] : u16_arr[0];
                    } else {
                        for (uint32_t j = 0u; j + 1u < actual_stops; j++) {
                            double a = (double)xs_arr[j];
                            double b = (double)xs_arr[j + 1u];
                            double lo = a <= b ? a : b;
                            double hi = a <= b ? b : a;
                            if (hi > lo && local_x >= lo && local_x < hi) {
                                result = u16_arr[j];
                                break;
                            }
                        }
                        if (result == NSNotFound) {
                            double best_d = fabs(local_x - (double)xs_arr[0]);
                            NSUInteger best_u16 = u16_arr[0];
                            for (uint32_t j = 1u; j < actual_stops; j++) {
                                double d = fabs(local_x - (double)xs_arr[j]);
                                if (d < best_d) { best_d = d; best_u16 = u16_arr[j]; }
                            }
                            result = best_u16;
                        }
                    }
                }
            }
            if (heap_alloc) {
                free(bytes_arr);
                free(u16_arr);
                free(xs_arr);
            }
        }
        text_context_effective_free(&eff);
    }
    text_context_snap_free(&snap);
    return result;
}

// --- macOS Services (NSServicesMenuRequestor) ---
- (nullable id)validRequestorForSendType:(nullable NSPasteboardType)sendType
                              returnType:(nullable NSPasteboardType)returnType {
    if (sendType && !returnType && [sendType isEqualToString:NSPasteboardTypeString]) {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            bool is_first_responder = (s->headless && !self.window)
                ? true
                : (self.window != nil && self.window.firstResponder == self);
            if (is_first_responder) {
                pthread_mutex_lock(&s->mu);
                bool has_sel = false;
                if (s->ime_preedit_len == 0u && s->text_ctx_valid && s->text_ctx_buf && s->text_ctx_len > 0u) {
                    uint32_t s0 = s->text_ctx.sel_start <= s->text_ctx_len ? s->text_ctx.sel_start : s->text_ctx_len;
                    uint32_t s1 = s->text_ctx.sel_end <= s->text_ctx_len ? s->text_ctx.sel_end : s->text_ctx_len;
                    has_sel = (s1 > s0);
                }
                pthread_mutex_unlock(&s->mu);
                if (has_sel) return self;
            }
        }
    }
    return [super validRequestorForSendType:sendType returnType:returnType];
}

- (BOOL)writeSelectionToPasteboard:(NSPasteboard *)pboard
                             types:(NSArray<NSPasteboardType> *)types {
    if (!pboard || ![types containsObject:NSPasteboardTypeString]) return NO;
    uint8_t stack_buf[UI_IME_BUF_CAP];
    uint8_t *heap_buf = NULL;
    const uint8_t *copy_src = NULL;
    uint32_t copy_len = 0u;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (!s) return NO;
        bool is_first_responder = (s->headless && !self.window)
            ? true
            : (self.window != nil && self.window.firstResponder == self);
        if (!is_first_responder) return NO;
        pthread_mutex_lock(&s->mu);
        if (s->ime_preedit_len == 0u && s->text_ctx_valid && s->text_ctx_buf && s->text_ctx_len > 0u) {
            uint32_t s0 = s->text_ctx.sel_start <= s->text_ctx_len ? s->text_ctx.sel_start : s->text_ctx_len;
            uint32_t s1 = s->text_ctx.sel_end <= s->text_ctx_len ? s->text_ctx.sel_end : s->text_ctx_len;
            if (s1 > s0) {
                uint32_t n = s1 - s0;
                if (n <= sizeof(stack_buf)) {
                    memcpy(stack_buf, s->text_ctx_buf + s0, (size_t)n);
                    copy_src = stack_buf;
                    copy_len = n;
                } else {
                    heap_buf = (uint8_t *)malloc((size_t)n);
                    if (heap_buf) {
                        memcpy(heap_buf, s->text_ctx_buf + s0, (size_t)n);
                        copy_src = heap_buf;
                        copy_len = n;
                    }
                }
            }
        }
        pthread_mutex_unlock(&s->mu);
    }
    if (!copy_src || copy_len == 0u) {
        free(heap_buf);
        return NO;
    }
    NSString *selected = [[NSString alloc] initWithBytes:copy_src
                                                  length:(NSUInteger)copy_len
                                                encoding:NSUTF8StringEncoding];
    free(heap_buf);
    if (!selected || selected.length == 0u) return NO;
    [pboard clearContents];
    return [pboard setString:selected forType:NSPasteboardTypeString];
}

// --- Standard Cocoa Edit responder actions & validation (menu bar -> synthetic EV_KEY) ---
- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item {
    if (!item) return NO;
    SEL action = item.action;
    if (!action) return NO;
    if (!is_edit_responder_action(action)) return [self respondsToSelector:action];
    BORROW_SHELL(s, self.shellHandle);
    if (!s) return NO;
    bool is_first_responder = (s->headless && !self.window)
        ? true
        : (self.window != nil && self.window.firstResponder == self);
    if (!is_first_responder) return NO;
    pthread_mutex_lock(&s->mu);
    bool has_ctx = s->text_ctx_valid;
    UiTextContext tc = s->text_ctx;
    uint32_t tc_len = s->text_ctx_len;
    bool composing = s->ime_preedit_len > 0u;
    bool can_delete = shell_can_delete_selection_locked(s);
    bool ime_focused = (s->ime_cursor.active != 0u) || composing;
    pthread_mutex_unlock(&s->mu);
    if (has_ctx) {
        uint32_t s0 = tc.sel_start <= tc_len ? tc.sel_start : tc_len;
        uint32_t s1 = tc.sel_end <= tc_len ? tc.sel_end : tc_len;
        bool has_sel = !composing && (s1 > s0);
        bool editable = (tc.flags & UI_TEXT_CTX_EDITABLE) != 0u;
        bool can_undo = editable && ((tc.flags & UI_TEXT_CTX_CAN_UNDO) != 0u);
        bool can_redo = editable && ((tc.flags & UI_TEXT_CTX_CAN_REDO) != 0u);
        if (action == @selector(undo:))      return can_undo ? YES : NO;
        if (action == @selector(redo:))      return can_redo ? YES : NO;
        if (action == @selector(cut:))       return (editable && has_sel) ? YES : NO;
        if (action == @selector(copy:))      return has_sel ? YES : NO;
        if (action == @selector(paste:))     return editable ? YES : NO;
        if (action == @selector(selectAll:)) return editable ? YES : NO;
        if (action == @selector(delete:))    return can_delete ? YES : NO;
        return NO;
    }
    if (action == @selector(copy:)) return YES;
    if (action == @selector(delete:)) return can_delete ? YES : NO;
    return ime_focused ? YES : NO;
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    return [self validateUserInterfaceItem:menuItem];
}

- (void)undo:(id)sender {
    (void)sender;
    ui_metal_view_push_edit_key(self.shellHandle, UI_MOD_CMD, 'z', 0);
}

- (void)redo:(id)sender {
    (void)sender;
    ui_metal_view_push_edit_key(self.shellHandle, UI_MOD_CMD | UI_MOD_SHIFT, 'z', 0);
}

- (void)cut:(id)sender {
    (void)sender;
    ui_metal_view_push_edit_key(self.shellHandle, UI_MOD_CMD, 'x', 0);
}

- (void)copy:(id)sender {
    (void)sender;
    ui_metal_view_push_edit_key(self.shellHandle, UI_MOD_CMD, 'c', 0);
}

- (void)paste:(id)sender {
    (void)sender;
    ui_metal_view_push_edit_key(self.shellHandle, UI_MOD_CMD, 'v', 0);
}

- (void)selectAll:(id)sender {
    (void)sender;
    ui_metal_view_push_edit_key(self.shellHandle, UI_MOD_CMD, 'a', 0);
}

- (void)delete:(id)sender {
    (void)sender;
    bool wake = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (!s) return;
        uint64_t ts = shell_now_ns(s);
        pthread_mutex_lock(&s->mu);
        bool pushed = false;
        if (shell_can_delete_selection_locked(s)) {
            pushed = inbox_push_locked(s, (HostEvent){
                .kind = 7u,
                .mods = 0u,
                .a = UI_KEY_BACKSPACE,
                .b = (int32_t)kVK_Delete,
                .t_ns = ts,
            });
            if (pushed) {
                if (s->text_ctx_valid) s->text_ctx.sel_end = s->text_ctx.sel_start;
                s->ime_cursor.sel_end = s->ime_cursor.sel_start;
            }
        }
        pthread_mutex_unlock(&s->mu);
        wake = pushed && !s->headless && !tl_live_poll.in_appkit_send;
    }
    if (wake) post_wakeup_event();
}
@end

// --- Accessibility text-context bridge (a11y_mac.m -> shell_mac.m; BORROW_SHELL + s->mu only) ---
uint64_t ui_mac_shell_handle_for_view(void *ns_view) {
    if (!ns_view) return 0uLL;
    NSView *v = (__bridge NSView *)ns_view;
    if ([v isKindOfClass:[UiMetalView class]]) {
        return ((UiMetalView *)v).shellHandle;
    }
    return 0uLL;
}

bool ui_mac_shell_a11y_can_edit_node(uint64_t host, uint64_t node_id) {
    if (host == 0uLL || node_id == 0uLL) return false;
    BORROW_SHELL(s, host);
    if (!s) return false;
    pthread_mutex_lock(&s->mu);
    bool can_edit = s->text_ctx_valid &&
                    s->text_ctx.id == node_id &&
                    (s->text_ctx.flags & UI_TEXT_CTX_EDITABLE) != 0u;
    pthread_mutex_unlock(&s->mu);
    return can_edit;
}

void *ui_mac_shell_a11y_copy_text(uint64_t host, uint64_t node_id) {
    if (host == 0uLL || node_id == 0uLL) return NULL;
    TextContextSnap snap;
    bool matched = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return NULL;
        snapshot_text_context(s, &snap);
        matched = snap.valid && snap.ctx.id == node_id;
    }
    if (!matched) {
        text_context_snap_free(&snap);
        return NULL;
    }
    NSString *result = nil;
    TextContextEffective eff;
    if (text_context_build_effective(&snap, &eff)) {
        if (eff.len == 0u || !eff.bytes) {
            result = @"";
        } else {
            result = [[NSString alloc] initWithBytes:eff.bytes
                                              length:(NSUInteger)eff.len
                                            encoding:NSUTF8StringEncoding];
            if (!result) result = @"";
        }
        text_context_effective_free(&eff);
    }
    text_context_snap_free(&snap);
    return result ? (void *)CFBridgingRetain(result) : NULL;
}

bool ui_mac_shell_a11y_get_selection(
    uint64_t host, uint64_t node_id, bool is_focused,
    size_t *loc_u16_out, size_t *len_u16_out,
    void **selected_cfstr_out, bool *from_ime_cursor_out
) {
    if (loc_u16_out) *loc_u16_out = 0u;
    if (len_u16_out) *len_u16_out = 0u;
    if (selected_cfstr_out) *selected_cfstr_out = NULL;
    if (from_ime_cursor_out) *from_ime_cursor_out = false;
    if (host == 0uLL || node_id == 0uLL) return false;
    TextContextSnap snap;
    bool has_snap = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return false;
        snapshot_text_context(s, &snap);
        has_snap = true;
    }
    if (!has_snap) return false;
    bool ok = false;
    if (snap.valid && snap.ctx.id == node_id) {
        uint32_t sel_lo = snap.ctx.sel_start <= snap.len ? snap.ctx.sel_start : snap.len;
        uint32_t sel_hi = snap.ctx.sel_end <= snap.len ? snap.ctx.sel_end : snap.len;
        if (sel_lo > sel_hi) { uint32_t tmp = sel_lo; sel_lo = sel_hi; sel_hi = tmp; }
        NSUInteger anchor = utf8_byte_offset_to_utf16(snap.bytes, snap.len, sel_lo);
        if (snap.preedit_len > 0u) {
            NSUInteger s16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_start);
            NSUInteger e16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_end);
            if (loc_u16_out) *loc_u16_out = (size_t)(anchor + s16);
            if (len_u16_out) *len_u16_out = (size_t)(e16 >= s16 ? (e16 - s16) : 0u);
            if (selected_cfstr_out) {
                NSString *sub = @"";
                if (snap.preedit_sel_end > snap.preedit_sel_start) {
                    NSString *built = [[NSString alloc] initWithBytes:snap.preedit + snap.preedit_sel_start
                                                               length:(NSUInteger)(snap.preedit_sel_end - snap.preedit_sel_start)
                                                             encoding:NSUTF8StringEncoding];
                    if (built) sub = built;
                }
                *selected_cfstr_out = (void *)CFBridgingRetain(sub);
            }
        } else {
            NSUInteger end16 = utf8_byte_offset_to_utf16(snap.bytes, snap.len, sel_hi);
            if (loc_u16_out) *loc_u16_out = (size_t)anchor;
            if (len_u16_out) *len_u16_out = (size_t)(end16 >= anchor ? (end16 - anchor) : 0u);
            if (selected_cfstr_out) {
                NSString *sub = @"";
                if (sel_hi > sel_lo && snap.bytes) {
                    NSString *built = [[NSString alloc] initWithBytes:snap.bytes + sel_lo
                                                               length:(NSUInteger)(sel_hi - sel_lo)
                                                             encoding:NSUTF8StringEncoding];
                    if (built) sub = built;
                }
                *selected_cfstr_out = (void *)CFBridgingRetain(sub);
            }
        }
        ok = true;
    } else if (is_focused && !snap.valid && (snap.ime_cursor.active || snap.preedit_len > 0u)) {
        NSUInteger anchor = snap.ime_cursor.active ? (NSUInteger)snap.ime_cursor.sel_start : 0u;
        if (snap.preedit_len > 0u) {
            NSUInteger s16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_start);
            NSUInteger e16 = utf8_byte_offset_to_utf16(snap.preedit, snap.preedit_len, snap.preedit_sel_end);
            if (loc_u16_out) *loc_u16_out = (size_t)(anchor + s16);
            if (len_u16_out) *len_u16_out = (size_t)(e16 >= s16 ? (e16 - s16) : 0u);
            if (selected_cfstr_out) {
                NSString *sub = @"";
                if (snap.preedit_sel_end > snap.preedit_sel_start) {
                    NSString *built = [[NSString alloc] initWithBytes:snap.preedit + snap.preedit_sel_start
                                                               length:(NSUInteger)(snap.preedit_sel_end - snap.preedit_sel_start)
                                                             encoding:NSUTF8StringEncoding];
                    if (built) sub = built;
                }
                *selected_cfstr_out = (void *)CFBridgingRetain(sub);
            }
        } else {
            uint32_t end = snap.ime_cursor.sel_end >= snap.ime_cursor.sel_start
                ? snap.ime_cursor.sel_end : snap.ime_cursor.sel_start;
            if (loc_u16_out) *loc_u16_out = (size_t)anchor;
            if (len_u16_out) *len_u16_out = (size_t)(end - snap.ime_cursor.sel_start);
            if (from_ime_cursor_out) *from_ime_cursor_out = true;
        }
        ok = true;
    }
    text_context_snap_free(&snap);
    return ok;
}

bool ui_mac_shell_a11y_frame_for_range(
    uint64_t host, uint64_t node_id,
    size_t loc_u16, size_t len_u16,
    double clip_x, double clip_y, double clip_w, double clip_h,
    double out_rect[4]
) {
    if (!out_rect || host == 0uLL || node_id == 0uLL) return false;
    out_rect[0] = out_rect[1] = out_rect[2] = out_rect[3] = 0.0;
    BORROW_SHELL(s, host);
    if (!s) return false;
    TextContextSnap snap;
    snapshot_text_context(s, &snap);
    if (!snap.valid || snap.ctx.id != node_id) {
        text_context_snap_free(&snap);
        return false;
    }
    NSRect field_clip = NSMakeRect((CGFloat)clip_x, (CGFloat)clip_y, (CGFloat)clip_w, (CGFloat)clip_h);
    NSRect r = shell_text_ctx_rect_for_range(
        s, s->metal_view, &snap, NSMakeRange((NSUInteger)loc_u16, (NSUInteger)len_u16),
        NULL, true, field_clip
    );
    text_context_snap_free(&snap);
    out_rect[0] = (double)r.origin.x;
    out_rect[1] = (double)r.origin.y;
    out_rect[2] = (double)r.size.width;
    out_rect[3] = (double)r.size.height;
    return true;
}

bool ui_mac_shell_a11y_set_selected_range(
    uint64_t host, uint64_t node_id,
    size_t loc_u16, size_t len_u16
) {
    if (host == 0uLL || node_id == 0uLL || loc_u16 == (size_t)NSNotFound) return false;
    bool pushed = false;
    bool wake = false;
    NSView *discard_mv = nil;
    {
        BORROW_SHELL(s, host);
        if (!s) return false;
        uint64_t ts = shell_now_ns(s);
        pthread_mutex_lock(&s->mu);
        if (s->text_ctx_valid && s->text_ctx.id == node_id &&
            (s->text_ctx.flags & UI_TEXT_CTX_EDITABLE) != 0u) {
            bool had_preedit = s->ime_preedit_len > 0u;
            uint32_t b0 = 0u, b1 = 0u, rev_lo = 0u;
            if (replacement_range_to_utf8_locked(
                s, NSMakeRange((NSUInteger)loc_u16, (NSUInteger)len_u16),
                had_preedit, s->ime_preedit_len, (const uint8_t *)s->ime_preedit,
                &b0, &b1, &rev_lo
            )) {
                const uint8_t *buf = s->text_ctx_buf;
                uint32_t len = s->text_ctx_len;
                uint32_t s_lo = b0, s_hi = b0;
                grapheme_bounds_at_utf8(buf, len, b0, &s_lo, &s_hi);
                uint32_t exp_s = s_lo;
                uint32_t exp_e = exp_s;
                if (b1 > b0) {
                    uint32_t e_lo = b1, e_hi = b1;
                    grapheme_bounds_at_utf8(buf, len, b1, &e_lo, &e_hi);
                    exp_e = (b1 > e_lo) ? e_hi : b1;
                    if (exp_e < exp_s) exp_e = exp_s;
                    if (exp_e > len) exp_e = len;
                }
                bool tail_is_clear_after = false;
                uint32_t reclaimable = inbox_reclaimable_slots_locked(s, had_preedit, true, NULL, &tail_is_clear_after);
                bool need_clear = had_preedit && !tail_is_clear_after;
                uint32_t want = need_clear ? 2u : 1u;
                if (reclaimable >= want) {
                    if (had_preedit) (void)inbox_drop_stale_preedit_locked(s, NULL);
                    if (inbox_tail_is_select_locked(s)) {
                        s->inbox_tail = (s->inbox_tail + INBOX_CAP - 1u) % INBOX_CAP;
                    }
                    need_clear = had_preedit && !inbox_tail_is_preedit_clear_locked(s);
                    want = need_clear ? 2u : 1u;
                    while (inbox_free_locked(s) < want) {
                        if (!ui_inbox_evict_one(s->inbox, INBOX_CAP, s->inbox_head, &s->inbox_tail)) break;
                    }
                    if (inbox_free_locked(s) >= want) {
                        uint32_t saved_tail = s->inbox_tail;
                        bool ok_push = true;
                        if (need_clear) {
                            ok_push = inbox_push_locked(s, (HostEvent){
                                .kind = UI_EV_PREEDIT, .mods = 0u, .a = 0, .b = 0, .t_ns = ts,
                            });
                        }
                        if (ok_push) {
                            ok_push = inbox_push_locked(s, (HostEvent){
                                .kind = UI_EV_SELECT,
                                .mods = rev_lo,
                                .a = (int32_t)exp_s,
                                .b = (int32_t)exp_e,
                                .t_ns = ts,
                            });
                        }
                        if (ok_push) {
                            pushed = true;
                            if (had_preedit) {
                                s->ime_preedit_len = 0u;
                                s->ime_preedit_sel_start = 0u;
                                s->ime_preedit_sel_end = 0u;
                                s->ime_preedit[0] = '\0';
                                s->ime_had_preedit = false;
                                if (!s->headless) discard_mv = s->metal_view;
                            }
                            s->ime_saved_sel_valid = false;
                            s->text_ctx.sel_start = exp_s;
                            s->text_ctx.sel_end = exp_e;
                        } else {
                            s->inbox_tail = saved_tail;
                        }
                    }
                }
            }
        }
        wake = pushed && !s->headless && !tl_live_poll.in_appkit_send;
        pthread_mutex_unlock(&s->mu);
    }
    if (discard_mv && [NSThread isMainThread]) {
        [discard_mv.inputContext discardMarkedText];
    }
    if (wake) post_wakeup_event();
    return pushed;
}

bool ui_mac_shell_a11y_replace_text(
    uint64_t host, uint64_t node_id,
    void *cf_str, bool replace_all
) {
    if (host == 0uLL || node_id == 0uLL || !cf_str) return false;
    NSString *str = (__bridge NSString *)cf_str;
    if (![str isKindOfClass:[NSString class]]) return false;
    const size_t max_bytes = (size_t)UI_IME_COMMIT_MAX * (size_t)(UI_IME_BUF_CAP - 1u);
    NSUInteger u16_len = str.length;
    if (u16_len > (NSUInteger)max_bytes) return false;
    uint8_t stack_utf8[UI_IME_BUF_CAP];
    uint8_t *heap_utf8 = NULL;
    uint8_t *raw_buf = stack_utf8;
    size_t raw_cap = UI_IME_BUF_CAP - 1u;
    size_t worst_utf8 = (size_t)u16_len * 3u;
    if (worst_utf8 > raw_cap) {
        heap_utf8 = (uint8_t *)malloc(worst_utf8 + 1u);
        if (!heap_utf8) return false;
        raw_buf = heap_utf8;
        raw_cap = worst_utf8;
    }
    size_t raw_len = nsstring_to_utf8(str, raw_buf, raw_cap);
    if (raw_len > max_bytes) {
        free(heap_utf8);
        return false;
    }
    bool pushed = false;
    bool cleared_preedit = false;
    bool wake = false;
    NSView *discard_mv = nil;
    {
        BORROW_SHELL(s, host);
        if (!s) {
            free(heap_utf8);
            return false;
        }
        uint64_t ts = shell_now_ns(s);
        pthread_mutex_lock(&s->mu);
        if (s->text_ctx_valid && s->text_ctx.id == node_id &&
            (s->text_ctx.flags & UI_TEXT_CTX_EDITABLE) != 0u) {
            bool had_preedit = s->ime_preedit_len > 0u;
            uint32_t rep_s = 0u, rep_e = 0u;
            if (replace_all) {
                rep_s = 0u;
                rep_e = s->text_ctx_len;
            } else {
                rep_s = s->text_ctx.sel_start <= s->text_ctx_len ? s->text_ctx.sel_start : s->text_ctx_len;
                rep_e = s->text_ctx.sel_end <= s->text_ctx_len ? s->text_ctx.sel_end : s->text_ctx_len;
                if (rep_s > rep_e) { uint32_t tmp = rep_s; rep_s = rep_e; rep_e = tmp; }
            }
            uint32_t rev_lo = (uint32_t)(s->text_ctx.rev & 0xFFFFFFFFuLL);
            pushed = shell_commit_text_locked(
                s, raw_buf, raw_len, had_preedit, had_preedit, false,
                true, rep_s, rep_e, rev_lo, ts, &cleared_preedit
            );
            if (pushed || cleared_preedit) {
                s->ime_had_preedit = false;
            }
            if (cleared_preedit && !s->headless) {
                discard_mv = s->metal_view;
            }
        }
        wake = pushed && !s->headless && !tl_live_poll.in_appkit_send;
        pthread_mutex_unlock(&s->mu);
    }
    free(heap_utf8);
    if (discard_mv && [NSThread isMainThread]) {
        [discard_mv.inputContext discardMarkedText];
    }
    if (wake) post_wakeup_event();
    return pushed || cleared_preedit;
}

typedef struct {
    uint32_t mods;
    uint32_t live_delivered;
} FanOutQuitCtx;

static bool visit_fan_out_quit(void *ptr, void *ctx_ptr) {
    MacShell *cand = (MacShell *)ptr;
    FanOutQuitCtx *ctx = (FanOutQuitCtx *)ctx_ptr;
    inbox_push_quit_mods(cand, ctx->mods);
    if (!cand->headless) ctx->live_delivered++;
    return false;
}

static uint32_t fan_out_quit_app(void) {
    FanOutQuitCtx ctx = { .mods = UI_QUIT_APP, .live_delivered = 0u };
    (void)ui_host_table_for_each(&g_shells, visit_fan_out_quit, &ctx);
    if (ctx.live_delivered > 0u) post_wakeup_event();
    return ctx.live_delivered;
}

typedef struct {
    uint64_t handle;
    uint8_t  prio;
} PickReopenCtx;

static bool visit_pick_reopen_shell(void *ptr, void *ctx_ptr) {
    MacShell *cand = (MacShell *)ptr;
    PickReopenCtx *ctx = (PickReopenCtx *)ctx_ptr;
    if (cand->headless || cand->handle == 0uLL) return false;
    pthread_mutex_lock(&cand->mu);
    bool closing = ui_shell_core_is_closing(&cand->core);
    bool visible = ui_shell_core_is_visible(&cand->core);
    pthread_mutex_unlock(&cand->mu);
    if (closing) return false;
    uint8_t prio;
    if (!cand->is_panel && !cand->is_overlay) {
        prio = visible ? 5u : 4u;
    } else if (!cand->is_overlay) {
        prio = visible ? 3u : 2u;
    } else {
        prio = 1u;
    }
    if (prio > ctx->prio) {
        ctx->handle = cand->handle;
        ctx->prio = prio;
    }
    return prio == 5u;
}

// Returns UI_FOCUS_FULL_KEYBOARD_ACCESS (bit 0) matching AppKit's Full Keyboard Access
// setting ([NSApp isFullKeyboardAccessEnabled]); headless shells default to enabled.
static uint32_t mac_focus_mods(const MacShell *s) {
    if (!s || s->headless || !NSApp) return UI_FOCUS_FULL_KEYBOARD_ACCESS;
    return [NSApp isFullKeyboardAccessEnabled] ? UI_FOCUS_FULL_KEYBOARD_ACCESS : 0u;
}

// Records the current Full Keyboard Access state under s->mu and pushes UI_EV_FOCUS when forced
// (key-window focus) or when the OS setting changed since the last focus event. Only latches
// last_fka/fka_synced once the event is actually accepted into the inbox (or no push is needed)
// so a dropped push retries on the next focus/Tab check.
static bool mac_sync_fka_locked(MacShell *s, uint32_t fmods, bool force_push, uint64_t ts) {
    bool fka = (fmods & UI_FOCUS_FULL_KEYBOARD_ACCESS) != 0u;
    bool changed = !s->fka_synced || s->last_fka != fka;
    if (!force_push && !changed) {
        s->last_fka = fka;
        s->fka_synced = true;
        return false;
    }
    if (!inbox_push_locked(s, (HostEvent){ .kind = UI_EV_FOCUS, .mods = fmods, .t_ns = ts })) {
        return false;
    }
    s->last_fka = fka;
    s->fka_synced = true;
    return true;
}

// Process-wide application delegate initialized once across all open shells.
@interface UiAppDelegate : NSObject <NSApplicationDelegate>
- (void)cmdQuit:(id)sender;
@end

@implementation UiAppDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    // shell_mac.m pumps AppKit with nextEventMatchingMask: rather than [NSApp run], so returning
    // NSTerminateLater would block inside AppKit's nested NSModalPanelRunLoopMode loop; returning
    // NSTerminateCancel returns immediately so Blood receives EV_QUIT(UI_QUIT_APP).
    uint32_t live = fan_out_quit_app();
    return live > 0u ? NSTerminateCancel : NSTerminateNow;
}
- (void)cmdQuit:(id)sender {
    (void)sender;
    (void)fan_out_quit_app();
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    PickReopenCtx ctx = { .handle = 0uLL, .prio = 0u };
    (void)ui_host_table_for_each(&g_shells, visit_pick_reopen_shell, &ctx);
    if (ctx.handle != 0uLL) {
        bool woke = false;
        {
            BORROW_SHELL(s, ctx.handle);
            if (s && !s->headless) {
                HostEvent ev = {
                    .kind = UI_EV_REOPEN,
                    .mods = flag ? 1u : 0u,
                    .a = flag ? 1 : 0,
                    .b = 0,
                    .t_ns = shell_now_ns(s),
                };
                woke = inbox_push(s, ev);
            }
        }
        if (woke) post_wakeup_event();
    }
    return YES;
}
- (void)applicationDidBecomeActive:(NSNotification *)n {
    (void)n;
    NSWindow *kw = [NSApp keyWindow];
    if (!kw) return;
    bool woke = false;
    {
        uint64_t kh = 0uLL;
        MacShell *ks __attribute__((cleanup(shell_borrow_cleanup))) = borrow_shell_for_nswindow(kw, &kh);
        if (ks && !ks->headless) {
            uint32_t fmods = mac_focus_mods(ks);
            uint64_t ts = shell_now_ns(ks);
            pthread_mutex_lock(&ks->mu);
            woke = mac_sync_fka_locked(ks, fmods, false, ts);
            pthread_mutex_unlock(&ks->mu);
        }
    }
    if (woke) post_wakeup_event();
}
@end

static void notify_fullscreen_transition_failed(uint64_t handle, NSWindow *window, NSNotificationName name) {
    NSWindow *target = window;
    if (!target || !name) return;
    bool should_wake = false;
    {
        BORROW_SHELL(s, handle);
        if (!s) return;
        if (s->window && s->window != target) return;
        shell_clear_pointer_latch(s);
        if (s->in_live_resize && !target.inLiveResize) {
            s->in_live_resize = false;
        }
        s->sync_next_present = true;
        if ((target.styleMask & NSWindowStyleMaskFullScreen) == 0) {
            s->shadow_dirty = true;
        }
        should_wake = !s->headless;
    }
    // Post after dropping BORROW_SHELL so observers may inspect or close the shell without
    // deferring teardown or re-entering while a borrow is held.
    [[NSNotificationCenter defaultCenter] postNotificationName:name object:target];
    if (should_wake) post_wakeup_event();
}

// Per-window delegate routing focus, close, failed full-screen transitions, and display-link
// ticks strictly to its own shell.
@interface UiWinDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) uint64_t shellHandle;
- (void)onDisplayLink:(id)link;
@end

@implementation UiWinDelegate
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
    notify_fullscreen_transition_failed(
        self.shellHandle, window, @UI_MAC_WINDOW_DID_FAIL_TO_ENTER_FULLSCREEN_NOTIFICATION
    );
}
- (void)windowDidFailToExitFullScreen:(NSWindow *)window {
    notify_fullscreen_transition_failed(
        self.shellHandle, window, @UI_MAC_WINDOW_DID_FAIL_TO_EXIT_FULLSCREEN_NOTIFICATION
    );
}
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    NSWindow *win = nil;
    bool resync = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            shell_clear_pointer_latch(s);
            win = s->window;
            resync = s->tabbed || g_close_menu_tabbed || g_close_menu_desired;
            inbox_push(s, (HostEvent){ .kind = UI_EV_BLUR, .t_ns = shell_now_ns(s) });
            post_wakeup_event();
        }
    }
    if (resync) sync_close_menu_for_key_window(win);
}
- (void)windowDidBecomeKey:(NSNotification *)n {
    (void)n;
    bool have = false;
    bool tabbed = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            have = true;
            tabbed = s->tabbed;
            uint32_t fmods = mac_focus_mods(s);
            uint64_t ts = shell_now_ns(s);
            pthread_mutex_lock(&s->mu);
            (void)mac_sync_fka_locked(s, fmods, true, ts);
            pthread_mutex_unlock(&s->mu);
            post_wakeup_event();
        }
    }
    if (have) sync_close_menu_item(tabbed);
}
- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    bool live = false;
    bool wake = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            live = true;
            wake = !s->headless;
            inbox_push_quit(s);
        }
    }
    if (!live) return YES;
    if (wake) post_wakeup_event();
    return NO;
}
// Fallback if AppKit closes a window without consulting windowShouldClose: (e.g. direct close).
- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    NSWindow *win = nil;
    bool resync = false;
    {
        BORROW_SHELL(s, self.shellHandle);
        if (s) {
            win = s->window;
            resync = s->tabbed || g_close_menu_tabbed || g_close_menu_desired;
            inbox_push_quit(s);
            post_wakeup_event();
        }
    }
    if (resync) sync_close_menu_for_key_window(win);
}
- (void)onDisplayLink:(id)link {
    BORROW_SHELL(s, self.shellHandle);
    if (!s || !s->link_running) return;
    double target_s = 0.0;
    if (@available(macOS 14.0, *)) {
        CADisplayLink *dl = (CADisplayLink *)link;
        if (dl) target_s = dl.targetTimestamp;
    }
    uint64_t now_ns = shell_now_ns(s);
    bool live_modal = tl_live_poll.active && tl_live_poll.fn && !tl_live_poll.in_callback &&
        (s->in_live_resize || tl_live_poll.in_appkit_send);
    pthread_mutex_lock(&s->mu);
    uint64_t ts = shell_display_link_ns(target_s, now_ns, s->last_tick_ns);
    HostEvent ev = { .kind = 1u, .mods = 0, .a = 0, .b = 0, .t_ns = ts };
    if (live_modal) {
        s->last_tick_ns = ts;
    } else {
        (void)inbox_push_locked(s, ev);
    }
    pthread_mutex_unlock(&s->mu);
    if (live_modal) {
        uint64_t target_handle = s->handle;
        bool queued = dispatch_live_modal_event(&s, ev);
        if (!s) s = borrow_shell(target_handle);
        if (s && queued && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
        return;
    }
    post_wakeup_event();
}
@end

static void close_all_embed_webviews(MacShell *s);

// Unhooks every AppKit callback that names s and drops s's strong fields: ARC releases a field
// only when it is assigned, and free(s) assigns nothing, so each one goes to nil here first.
// Leaves the singleton NSApp delegate intact for any other open or future windows.
static void detach_appkit(MacShell *s) {
    close_all_embed_webviews(s);
    if (s->display_link) {
        if (@available(macOS 14.0, *)) {
            CADisplayLink *dl = (CADisplayLink *)s->display_link;
            dl.paused = YES;
            [dl invalidate];
        }
    }
    pthread_mutex_lock(&s->a11y_mu);
    if (s->a11y) ui_mac_a11y_detach(s->a11y);
    pthread_mutex_unlock(&s->a11y_mu);
    if (s->delegate) s->delegate.shellHandle = 0uLL;
    if (s->window && [s->window.contentView isKindOfClass:[UiContentView class]]) {
        ((UiContentView *)s->window.contentView).shellHandle = 0uLL;
    }
    if ([s->metal_view isKindOfClass:[UiMetalView class]]) ((UiMetalView *)s->metal_view).shellHandle = 0uLL;
    if ([s->overlay_metal_view isKindOfClass:[UiOverlayMetalView class]]) ((UiOverlayMetalView *)s->overlay_metal_view).shellHandle = 0uLL;
    if (s->window) {
        if (s->tabbed || g_close_menu_tabbed || g_close_menu_desired) sync_close_menu_for_key_window(s->window);
        s->window.delegate = nil;
        [s->window orderOut:nil];
        [s->window close];
    }
    s->display_link = nil;
    s->delegate = nil;
    s->window = nil;
    if (s->metal) ui_metal_set_overlay_layer(s->metal, NULL);
    s->overlay_metal_view = nil;
    shell_clear_pointer_latch(s);
    s->metal_view = nil;
    s->vibrancy = nil;
    s->content_bg = nil;
    s->glass_view = nil;
    s->frost_view = nil;
}

// Installs standard macOS App, Edit, View, and Window menus. Edit items target the first responder
// (target = nil) so UiMetalView, embedded native subviews (e.g. WKWebView, NSTextView), and
// auxiliary NSWindows validate and handle Undo/Redo/Cut/Copy/Paste/Select All through AppKit.
static void build_native_menus(UiAppDelegate *del, NSString *title) {
    NSMenu *menubar = [[NSMenu alloc] init];
    [NSApp setMainMenu:menubar];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [menubar addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:title];
    [appMenu addItemWithTitle:[@"Hide " stringByAppendingString:title] action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:[@"Quit " stringByAppendingString:title] action:@selector(cmdQuit:) keyEquivalent:@"q"].target = del;
    [appItem setSubmenu:appMenu];

    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    [menubar addItem:editItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"z"];
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editItem setSubmenu:editMenu];
    g_edit_menu = editMenu;

    NSMenuItem *viewItem = [[NSMenuItem alloc] init];
    [menubar addItem:viewItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    NSMenuItem *full = [viewMenu addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    full.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    [viewItem setSubmenu:viewMenu];

    NSMenuItem *winItem = [[NSMenuItem alloc] init];
    [menubar addItem:winItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [winMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    g_close_menu_item = [winMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    g_close_menu_tabbed = false;
    g_close_menu_desired = false;
    [winItem setSubmenu:winMenu];
    [NSApp setWindowsMenu:winMenu];
}

// Keeps Window -> Close in sync with the key window's `tabbed` flag: when true, moves it to
// Close Window (Cmd+Shift+W) so Cmd+W reaches the app as EV_KEY to close a tab. Only writes on
// transitions so apps without `tabbed` windows that customize the menu item keep their binding.
// Loops under `g_close_menu_syncing` so synchronous NSMenuDidChangeItemNotification observers
// that re-enter `sync_close_menu_item` converge on the latest requested state.
static void sync_close_menu_item(bool tabbed) {
    if (!g_close_menu_item) return;
    g_close_menu_desired = tabbed;
    if (g_close_menu_syncing || g_close_menu_tabbed == g_close_menu_desired) return;
    g_close_menu_syncing = true;
    while (g_close_menu_tabbed != g_close_menu_desired) {
        bool want = g_close_menu_desired;
        g_close_menu_tabbed = want;
        g_close_menu_item.title = want ? @"Close Window" : @"Close";
        // Uppercase @"W" with Command|Shift matches both CGEvent-backed and synthetic
        // [NSEvent keyEventWithType:] events; lowercase @"w" + Command|Shift inverts synthetic matching.
        g_close_menu_item.keyEquivalent = want ? @"W" : @"w";
        g_close_menu_item.keyEquivalentModifierMask = want
            ? (NSEventModifierFlagCommand | NSEventModifierFlagShift)
            : NSEventModifierFlagCommand;
    }
    g_close_menu_syncing = false;
}

static void sync_close_menu_for_key_window(NSWindow *ignoring) {
    NSWindow *kw = [NSApp keyWindow];
    if (!kw || kw == ignoring) {
        sync_close_menu_item(false);
        return;
    }
    bool tabbed = false;
    {
        uint64_t kh = 0uLL;
        MacShell *ks __attribute__((cleanup(shell_borrow_cleanup))) = borrow_shell_for_nswindow(kw, &kh);
        tabbed = (ks != NULL && ks->tabbed);
    }
    sync_close_menu_item(tabbed);
}

static bool event_is_close_key(NSEvent *e) {
    NSString *ign = e.charactersIgnoringModifiers;
    if (ign.length > 0) {
        unichar c = [ign characterAtIndex:0];
        if (c == 'w' || c == 'W') return true;
    }
    NSString *base = [e charactersByApplyingModifiers:0];
    if (base.length > 0) {
        unichar c = [base characterAtIndex:0];
        if (c == 'w' || c == 'W') return true;
    }
    return e.keyCode == 13; // kVK_ANSI_W: covers non-Latin layouts where AppKit falls back to ANSI keyCode.
}

static bool event_is_repeating_edit_chord(NSEvent *e) {
    if (!e || e.type != NSEventTypeKeyDown) return false;
    NSEventModifierFlags mods = e.modifierFlags;
    if ((mods & (NSEventModifierFlagOption | NSEventModifierFlagControl)) != 0) return false;
    if (e.keyCode == 51 || e.keyCode == 117) return true; // Backspace / Forward Delete
    // Prefer e.characters (which AppKit maps to Latin under Command on non-Latin and
    // Dvorak-QWERTY-Cmd layouts), falling back to charactersIgnoringModifiers when empty.
    NSString *chars = [e.characters lowercaseString];
    NSString *ign = [e.charactersIgnoringModifiers lowercaseString];
    NSString *key = chars.length > 0 ? chars : ign;
    if ([key isEqualToString:@"z"]) return true;
    if ([key isEqualToString:@"v"] && (mods & NSEventModifierFlagShift) == 0) return true;
    return false;
}

static bool responder_is_editing_field(NSResponder *fr) {
    if (!fr || [fr isKindOfClass:[UiMetalView class]]) return false;
    if ([fr isKindOfClass:[NSTextView class]]) {
        NSTextView *tv = (NSTextView *)fr;
        return tv.isFieldEditor || tv.isEditable;
    }
    if ([fr isKindOfClass:[NSTextField class]]) {
        return ((NSTextField *)fr).isEditable;
    }
    if ([fr isKindOfClass:[NSText class]]) return true;
    if ([fr conformsToProtocol:@protocol(NSTextInputClient)]) return true;
    return false;
}

static bool menu_matches_key_equivalent(NSMenu *menu, NSEvent *e, NSMenu *skip_edit) {
    if (!menu || !e || e.type != NSEventTypeKeyDown) return false;
    NSString *chars = [e.characters lowercaseString];
    NSString *unmod = [e.charactersIgnoringModifiers lowercaseString];
    NSString *base = [[e charactersByApplyingModifiers:0] lowercaseString];
    NSString *cmd_base = [[e charactersByApplyingModifiers:NSEventModifierFlagCommand] lowercaseString];
    NSEventModifierFlags ev_mods = e.modifierFlags;
    for (NSMenuItem *item in menu.itemArray) {
        if (item.isHidden) continue;
        if (item.hasSubmenu && item.submenu) {
            if (item.submenu == skip_edit) continue;
            if (menu_matches_key_equivalent(item.submenu, e, skip_edit)) return true;
            continue;
        }
        if (item.isSeparatorItem) continue;
        NSString *ke = item.keyEquivalent;
        if (!ke || ke.length == 0) continue;
        NSString *lower = [ke lowercaseString];
        bool key_hit = (chars.length > 0 && [lower isEqualToString:chars])
            || (unmod.length > 0 && [lower isEqualToString:unmod])
            || (base.length > 0 && [lower isEqualToString:base])
            || (cmd_base.length > 0 && [lower isEqualToString:cmd_base]);
        if (!key_hit) continue;
        bool is_letter = ![lower isEqualToString:[ke uppercaseString]];
        NSEventModifierFlags asked = item.keyEquivalentModifierMask;
        if (is_letter && ![ke isEqualToString:lower]) asked |= NSEventModifierFlagShift;
        NSEventModifierFlags mask = NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl
            | (is_letter ? NSEventModifierFlagShift : (NSEventModifierFlags)0);
        if ((ev_mods & mask) == (asked & mask)) return true;
    }
    return false;
}

// Dispatches a Cmd key equivalent through the main menu bar, skipping the Edit submenu when a
// Blood view (or an active Blood overlay) owns the key so Cmd+Z/X/C/V/A stay routed to Blood
// fields rather than being swallowed by AppKit or an obscured hosted sibling view. When
// `skip_close_key` is true (a Cmd chord addressed to a non-key tabbed window), skips the Window
// submenu on W/keyCode 13 without mutating `g_close_menu_item` or closing the key window.
// Auto-repeated Cmd chords matching a non-Edit menu item are swallowed without firing so holding
// Cmd+Q, Cmd+W, Cmd+N, etc. never repeats its menu action.
static bool menu_bar_perform_key(NSEvent *e, bool skip_close_key) {
    NSMenu *bar = [NSApp mainMenu];
    if (!bar || !e || e.type != NSEventTypeKeyDown) return false;
    NSMenu *skip_menu = (skip_close_key && g_close_menu_item && event_is_close_key(e))
        ? g_close_menu_item.menu : nil;
    if (e.isARepeat) {
        for (NSMenuItem *top in bar.itemArray) {
            if (top.isHidden) continue;
            NSMenu *sub = top.submenu;
            if (!sub || sub == g_edit_menu || sub == skip_menu) continue;
            if (menu_matches_key_equivalent(sub, e, g_edit_menu)) return true;
        }
        return false;
    }
    for (NSMenuItem *top in bar.itemArray) {
        if (top.isHidden) continue;
        NSMenu *sub = top.submenu;
        if (!sub || sub == g_edit_menu || sub == skip_menu) continue;
        if ([sub performKeyEquivalent:e]) return true;
    }
    return false;
}

// Returns true when an auto-repeated Cmd keyDown routed to AppKit (hosted sibling view or
// auxiliary NSWindow) matches a non-repeating menu key equivalent and should be swallowed.
static bool should_swallow_appkit_repeat_key(NSEvent *e, bool skip_close_key, NSResponder *fr) {
    if (!e || e.type != NSEventTypeKeyDown || !e.isARepeat) return false;
    if ((e.modifierFlags & NSEventModifierFlagCommand) == 0) return false;
    if (menu_bar_perform_key(e, skip_close_key)) return true;
    if (g_edit_menu && menu_matches_key_equivalent(g_edit_menu, e, nil)) {
        return !(responder_is_editing_field(fr) && event_is_repeating_edit_chord(e));
    }
    return false;
}

static void ensure_app_initialized(NSString *title) {
    if (g_app_inited) return;
    [NSApplication sharedApplication];
    NSWindow.allowsAutomaticWindowTabbing = NO;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    g_app_delegate = [[UiAppDelegate alloc] init];
    [NSApp setDelegate:g_app_delegate];
    build_native_menus(g_app_delegate, title);
    [NSApp registerServicesMenuSendTypes:@[NSPasteboardTypeString] returnTypes:@[]];
    [NSApp finishLaunching];
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    pid_t self_pid = getpid();
    if (front && front.processIdentifier > 0 && front.processIdentifier != self_pid &&
        ![front.bundleIdentifier isEqualToString:@"com.apple.loginwindow"]) {
        g_launch_prev_pid = (int32_t)front.processIdentifier;
    }
    g_app_inited = true;
}

static NSWindowLevel ns_window_level(uint64_t level) {
    switch (level) {
        case UI_WINDOW_LEVEL_FLOATING:     return NSFloatingWindowLevel;
        case UI_WINDOW_LEVEL_STATUS:       return NSStatusWindowLevel;
        case UI_WINDOW_LEVEL_POPUP:        return NSPopUpMenuWindowLevel;
        case UI_WINDOW_LEVEL_SCREEN_SAVER: return NSScreenSaverWindowLevel;
        default:                           return NSNormalWindowLevel;
    }
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static void print_percentiles(const char *label, uint64_t *arr, uint32_t n) {
    if (n == 0) { printf("%s: 0 samples\n", label); return; }
    qsort(arr, n, sizeof(uint64_t), cmp_u64);
    uint64_t p50 = arr[(n * 50) / 100];
    uint64_t p99 = arr[(n * 99) / 100];
    uint64_t mn  = arr[0];
    uint64_t mx  = arr[n - 1];
    printf("%s: n=%u min=%llu us p50=%llu us p99=%llu us max=%llu us\n", label, n, mn, p50, p99, mx);
}

uint64_t blood_ui_open(uint64_t w, uint64_t h, const uint8_t *title, uint64_t title_len, uint64_t kind) {
    MacShell *s = calloc(1, sizeof(MacShell));
    if (!s) return 0;
    if (pthread_mutex_init(&s->mu, NULL) != 0) { free(s); return 0; }
    pthread_mutexattr_t a11y_attr;
    if (pthread_mutexattr_init(&a11y_attr) != 0) { pthread_mutex_destroy(&s->mu); free(s); return 0; }
    pthread_mutexattr_settype(&a11y_attr, PTHREAD_MUTEX_RECURSIVE);
    int a11y_rc = pthread_mutex_init(&s->a11y_mu, &a11y_attr);
    pthread_mutexattr_destroy(&a11y_attr);
    if (a11y_rc != 0) { pthread_mutex_destroy(&s->mu); free(s); return 0; }
    if (pthread_cond_init(&s->cv, NULL) != 0) { pthread_mutex_destroy(&s->a11y_mu); pthread_mutex_destroy(&s->mu); free(s); return 0; }
    ui_shell_core_init(&s->core, false);
    bool start_hidden = (kind & UI_WINDOW_START_HIDDEN) != 0;
    bool headless_daemon = (kind & UI_WINDOW_HEADLESS_DAEMON) != 0;
    bool unified_toolbar = (kind & UI_WINDOW_UNIFIED_TOOLBAR) != 0;
    bool start_light = (kind & UI_WINDOW_LIGHT) != 0;
    s->theme_light = start_light;
    uint64_t base_kind = kind & UI_WINDOW_KIND_MASK;
    s->w_pt = w > 16384uLL ? 16384u : (uint32_t)w;
    s->h_pt = h > 16384uLL ? 16384u : (uint32_t)h;
    s->ev_w_16 = (int32_t)(s->w_pt * 16u);
    s->ev_h_16 = (int32_t)(s->h_pt * 16u);
    s->scale = (kind & UI_WINDOW_SCALE_1X) != 0 ? 1.0f : 2.0f;
    s->ui_scale = 1.0f;
    s->script_len = 240;
    atomic_init(&s->hotkey_sig, (uint32_t)mac_next_hotkey_signature());
    s->is_overlay = base_kind == UI_WINDOW_OVERLAY_HUD;
    s->is_panel = base_kind == UI_WINDOW_FLOATING_PANEL || s->is_overlay;
    s->no_key = (kind & UI_WINDOW_NO_KEY) != 0 || s->is_overlay;
    s->ignores_mouse = (kind & UI_WINDOW_IGNORES_MOUSE) != 0;
    s->activating = (kind & UI_WINDOW_ACTIVATING) != 0 && !s->no_key;
    s->dock_icon_visible = true;
    if (headless_daemon) {
        s->headless = true;
        s->custom_headless = true;
        s->headless_daemon = true;
    }

    // Inspect process CLI flags via _NSGetArgc/_NSGetArgv (supports --headless-render on headless macOS without waking displays).
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--headless-render") == 0 && i + 1 < argc) {
            s->headless = true;
            s->png_path = argv[++i];
        } else if (strcmp(argv[i], "--headless-daemon") == 0) {
            s->headless = true;
            s->custom_headless = true;
            s->headless_daemon = true;
        } else if (strcmp(argv[i], "--frames") == 0 && i + 1 < argc) {
            int n = atoi(argv[++i]);
            s->script_len = n < 16 ? 16 : (n > 100000 ? 100000 : n);
            s->max_frames = n < 1 ? 1 : (n > 100000 ? 100000 : n);
        }
    }
    s->tabbed = base_kind == UI_WINDOW_STANDARD && (kind & UI_WINDOW_TABBED) != 0 && !s->headless;
    if (s->headless_daemon) {
        s->max_frames = 0;
    } else if (s->headless && !s->custom_headless) {
        const char *script_env = getenv("BLOOD_UI_HEADLESS_SCRIPT");
        if (script_env && strcmp(script_env, "1") == 0) {
            s->max_frames = 0;
        } else {
            s->custom_headless = true;
        }
    }

    uint64_t handle = alloc_shell_slot(s);
    if (handle == 0) {
        pthread_cond_destroy(&s->cv);
        pthread_mutex_destroy(&s->a11y_mu);
        pthread_mutex_destroy(&s->mu);
        free(s);
        return 0;
    }

    if (s->headless) {
        @autoreleasepool {
            ui_shell_core_set_visible(&s->core, !start_hidden);
            s->metal = ui_metal_create(NULL, s->w_pt, s->h_pt, s->scale, true);
            if (!s->metal) {
                (void)ui_host_table_release(&g_shells, handle, wake_shell_for_close);
                pthread_cond_destroy(&s->cv);
                pthread_mutex_destroy(&s->a11y_mu);
                pthread_mutex_destroy(&s->mu);
                free(s);
                return 0;
            }
            s->metal_trace = ui_metal_trace_enabled(s->metal);
            s->a11y = ui_mac_a11y_create(NULL, on_a11y_action, s);
            if (s->a11y) ui_mac_a11y_set_shell_handle(s->a11y, handle);
            ui_metal_set_shader_ready_cb(s->metal, on_shader_ready, s);
            return handle;
        }
    }

    @autoreleasepool {
        NSString *tstr = title && title_len > 0
            ? [[NSString alloc] initWithBytes:title length:(NSUInteger)title_len encoding:NSUTF8StringEncoding]
            : nil;
        // A title that is not UTF-8 still names the window: the process's own name stands in.
        if (!tstr || tstr.length == 0) tstr = [[NSProcessInfo processInfo] processName];
        ensure_app_initialized(tstr);
        s->launch_prev_pid = g_launch_prev_pid;

        UiWinDelegate *del = [[UiWinDelegate alloc] init];
        del.shellHandle = handle;
        s->delegate = del;

        NSRect rect = NSMakeRect(0, 0, (CGFloat)s->w_pt, (CGFloat)s->h_pt);
        NSWindow *win;
        if (s->is_panel) {
            // Floats above other apps on every Space (full-screen ones too), stays put while
            // another app is active, and takes key without activating unless UI_WINDOW_ACTIVATING
            // or UI_WINDOW_NO_KEY / OverlayHud is set.
            NSWindowStyleMask mask = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel |
                                     NSWindowStyleMaskFullSizeContentView;
            if (s->activating) mask &= ~NSWindowStyleMaskNonactivatingPanel;
            UiPanel *panel = [[UiPanel alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
            panel.floatingPanel = YES;
            panel.allowsKey = !s->no_key;
            panel.level = NSFloatingWindowLevel;
            panel.hidesOnDeactivate = NO;
            panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                       NSWindowCollectionBehaviorFullScreenAuxiliary |
                                       NSWindowCollectionBehaviorStationary;
            if (s->is_overlay) {
                panel.level = NSStatusWindowLevel;
                panel.collectionBehavior |= NSWindowCollectionBehaviorIgnoresCycle;
                panel.canHide = NO;
                panel.hasShadow = NO;
                panel.animationBehavior = NSWindowAnimationBehaviorNone;
            }
            win = panel;
        } else {
            NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                     NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                     NSWindowStyleMaskFullSizeContentView;
            win = [[NSWindow alloc] initWithContentRect:rect styleMask:mask backing:NSBackingStoreBuffered defer:NO];
            win.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
            win.titlebarAppearsTransparent = YES;
            win.titleVisibility = NSWindowTitleHidden;
            if (unified_toolbar) {
                NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"blood.unified"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                toolbar.showsBaselineSeparator = NO;
#pragma clang diagnostic pop
                toolbar.displayMode = NSToolbarDisplayModeIconOnly;
                if (@available(macOS 11.0, *)) {
                    win.toolbarStyle = NSWindowToolbarStyleUnified;
                }
                win.toolbar = toolbar;
                [win setContentSize:rect.size];
            }
        }
        // Enable mouse-moved hover events for both standard windows and floating panels.
        win.acceptsMouseMovedEvents = YES;
        // ARC owns the window through s->window; a close that also released it would free it twice.
        win.releasedWhenClosed = NO;
        win.title = tstr;
        if (s->is_panel) {
            // Borderless floating panels and overlay HUDs stay clear so rounded pills clip cleanly.
            win.opaque = NO;
            win.backgroundColor = [NSColor clearColor];
        } else {
            // Standard titled windows keep default opaque window backing so NSThemeFrame preserves
            // its native frame rim and shadow; behind-window vibrancy still punches through.
            win.opaque = YES;
            win.backgroundColor = [NSColor windowBackgroundColor];
        }
        win.appearance = [NSAppearance appearanceNamed:start_light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
        win.ignoresMouseEvents = s->ignores_mouse ? YES : NO;
        win.delegate = del;
        [win center];

        UiContentView *root = [[UiContentView alloc] initWithFrame:rect];
        root.shellHandle = handle;
        root.wantsLayer = YES;
        win.contentView = root;

        // Real NSVisualEffectView behind the leading sidebar_w points the host presents with
        // (hidden until a present asks for one).
        NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 0.0, (CGFloat)s->h_pt)];
        vev.hidden = YES;
        vev.material = NSVisualEffectMaterialSidebar;
        vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        vev.state = NSVisualEffectStateFollowsWindowActiveState;
        vev.appearance = [NSAppearance appearanceNamed:start_light ? NSAppearanceNameVibrantLight : NSAppearanceNameVibrantDark];
        vev.autoresizingMask = NSViewHeightSizable;
        [root addSubview:vev];

        // Strictly opaque backing behind non-overlay content panes, so the desktop cannot bleed
        // through; OverlayHud windows stay transparent so rounded Metal pills clip cleanly.
        NSView *cbg = nil;
        if (!s->is_overlay) {
            cbg = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, (CGFloat)s->w_pt, (CGFloat)s->h_pt)];
            cbg.wantsLayer = YES;
            cbg.layer.opaque = YES;
            set_content_bg_color(cbg, start_light);
            cbg.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [root addSubview:cbg];
        }

        // Transparent CAMetalLayer view above the sidebar vibrancy + opaque content backing.
        // Set layerContentsPlacement before wantsLayer so AppKit initializes CAMetalLayer's
        // contentsGravity to top-left instead of kCAGravityResize (preventing frame stretch).
        UiMetalView *mv = [[UiMetalView alloc] initWithFrame:rect];
        mv.shellHandle = handle;
        mv.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;
        mv.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        mv.wantsLayer = YES;
        mv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:mv];

        s->window = win;
        s->vibrancy = vev;
        s->content_bg = cbg;
        s->metal_view = mv;
        s->scale = (float)win.backingScaleFactor;
        if (s->scale < 1.0f) s->scale = 2.0f;
        s->metal = ui_metal_create((__bridge void *)mv.layer, s->w_pt, s->h_pt, s->scale, false);
        if (!s->metal) {
            // No GPU pipeline means no frame can ever be drawn: put the window back and answer
            // failure, rather than hand the host a shell whose every present returns 0.
            detach_appkit(s);
            (void)ui_host_table_release(&g_shells, handle, wake_shell_for_close);
            pthread_cond_destroy(&s->cv);
            pthread_mutex_destroy(&s->a11y_mu);
            pthread_mutex_destroy(&s->mu);
            free(s);
            return 0;
        }

        s->metal_trace = ui_metal_trace_enabled(s->metal);
        s->a11y = ui_mac_a11y_create((__bridge void *)mv, on_a11y_action, s);
        if (s->a11y) ui_mac_a11y_set_shell_handle(s->a11y, handle);
        ui_metal_set_icon_ready_cb(s->metal, on_icon_ready, s);
        ui_metal_set_shader_ready_cb(s->metal, on_shader_ready, s);

        if (@available(macOS 14.0, *)) {
            if ([win respondsToSelector:@selector(displayLinkWithTarget:selector:)]) {
                CADisplayLink *dl = [win displayLinkWithTarget:del selector:@selector(onDisplayLink:)];
                if (dl) {
                    dl.paused = YES;
                    // 120 Hz on a ProMotion display: 80 as the floor keeps a slow frame from settling the
                    // whole window into 60, and 120 as the ceiling and the preferred rate.
                    if ([dl respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
                        dl.preferredFrameRateRange = CAFrameRateRangeMake(80.0f, 120.0f, 120.0f);
                    }
                    [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
                    s->display_link = dl;
                }
            }
        }
    }
    if (!start_hidden) blood_ui_set_visible(handle, 1);
    return handle;
}

uint64_t blood_ui_set_visible(uint64_t host, uint64_t visible) {
    BORROW_SHELL(s, host);
    if (!s) return 0;
    bool wake = false;
    if (visible) {
        pthread_mutex_lock(&s->mu);
        ui_shell_core_set_visible(&s->core, true);
        wake = inbox_flush_repaint_locked(s);
        pthread_mutex_unlock(&s->mu);
    } else {
        ui_shell_core_set_visible(&s->core, false);
    }
    if (wake && !s->headless && !tl_live_poll.in_appkit_send) post_wakeup_event();
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        if (!visible) {
            shell_clear_pointer_latch(s);
            set_display_link_active(s, false);
            [s->window orderOut:nil];
        } else if (s->no_key) {
            [s->window orderFrontRegardless];
        } else if (s->is_panel && !s->activating) {
            [s->window orderFrontRegardless];
            [s->window makeKeyWindow];
        } else {
            [s->window makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];
        }
        if (visible && !s->no_key && s->metal_view) [s->window makeFirstResponder:s->metal_view];
        if (visible && !s->no_key && s->window.isKeyWindow) {
            uint32_t fmods = mac_focus_mods(s);
            uint64_t ts = shell_now_ns(s);
            pthread_mutex_lock(&s->mu);
            bool pushed = mac_sync_fka_locked(s, fmods, false, ts);
            pthread_mutex_unlock(&s->mu);
            if (pushed && !tl_live_poll.in_appkit_send) post_wakeup_event();
        }
    }
    return 1;
}

uint64_t blood_ui_set_title(uint64_t host, const uint8_t *title, uint64_t title_len) {
    BORROW_SHELL(s, host);
    if (!s || (title_len > 0uLL && !title)) return 0;
    char buf[256];
    size_t tl = 0u;
    if (title && title_len > 0uLL) {
        size_t max_t = title_len < 255uLL ? (size_t)title_len : 255u;
        const uint8_t *nul = memchr(title, 0, max_t);
        if (nul) max_t = (size_t)(nul - title);
        tl = ui_utf8_clamp(title, max_t, max_t);
        if (tl > 0u) memcpy(buf, title, tl);
    }
    buf[tl] = '\0';
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        NSString *ns = [[NSString alloc] initWithBytes:buf length:tl encoding:NSUTF8StringEncoding];
        s->window.title = ns ? ns : @"";
    }
    return 1;
}

uint64_t blood_ui_set_theme(uint64_t host, uint64_t light) {
    BORROW_SHELL(s, host);
    if (!s || light > 1uLL) return 0;
    s->theme_light = (light != 0uLL);
    s->glass.appearance = s->theme_light ? GlassAppearance_Light : GlassAppearance_Dark;
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        if (apply_appearance(s, s->theme_light)) [s->window invalidateShadow];
    }
    return 1;
}

uint64_t blood_ui_set_window_level(uint64_t host, uint64_t level) {
    BORROW_SHELL(s, host);
    if (!s || level > UI_WINDOW_LEVEL_SCREEN_SAVER) return 0;
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        s->window.level = ns_window_level(level);
    }
    return 1;
}

#ifdef UI_METAL_TEST
static _Thread_local bool     tl_test_capture_overlay_activate = false;
static _Thread_local uint32_t tl_test_overlay_make_key_front = 0u;
static _Thread_local uint32_t tl_test_overlay_activate_app = 0u;
static _Thread_local uint32_t tl_test_overlay_make_key_win = 0u;
#endif

static void shell_activate_overlay_window(NSWindow *win, bool need_panel_key, bool need_win_key, bool need_activate) {
    if (!win) return;
#ifdef UI_METAL_TEST
    if (tl_test_capture_overlay_activate) {
        if (need_panel_key) {
            tl_test_overlay_make_key_win++;
        } else {
            if (need_win_key) tl_test_overlay_make_key_front++;
            if (need_activate) tl_test_overlay_activate_app++;
        }
        return;
    }
#endif
    if (need_panel_key) {
        [win makeKeyWindow];
    } else {
        if (need_win_key) [win makeKeyAndOrderFront:nil];
        if (need_activate) [NSApp activateIgnoringOtherApps:YES];
    }
}

static uint32_t translate_mods(NSEventModifierFlags flags) {
    uint32_t m = 0;
    if (flags & NSEventModifierFlagCommand) m |= 1u;
    if (flags & NSEventModifierFlagShift)   m |= 2u;
    if (flags & NSEventModifierFlagOption)  m |= 4u;
    if (flags & NSEventModifierFlagControl) m |= 8u;
    return m;
}

static bool shell_window_inactive_for_click(const MacShell *s) {
    if (!s || s->headless || !s->window || !NSApp) return false;
    if (s->no_key) return false;
    if (s->is_panel && !s->activating) return ![s->window isKeyWindow];
    return ![NSApp isActive] || ![s->window isKeyWindow];
}

static uint32_t pack_down_mods(NSEventModifierFlags flags, uint32_t button, bool was_inactive, NSInteger click_count) {
    uint32_t cc = (click_count <= 0) ? 0u : ((click_count > 15) ? 15u : (uint32_t)click_count);
    return translate_mods(flags)
        | ((button & 0x3u) << UI_BUTTON_SHIFT)
        | (was_inactive ? UI_MOD_INACTIVE : 0u)
        | ((cc << UI_MOD_CLICK_COUNT_SHIFT) & UI_MOD_CLICK_COUNT_MASK);
}

static uint32_t encode_scroll_phase(NSEventPhase phase) {
    if (phase == NSEventPhaseNone)      return UI_WHEEL_PHASE_NONE;
    if (phase & NSEventPhaseCancelled)  return UI_WHEEL_PHASE_CANCELLED;
    if (phase & NSEventPhaseEnded)      return UI_WHEEL_PHASE_ENDED;
    if (phase & NSEventPhaseBegan)      return UI_WHEEL_PHASE_BEGAN;
    if (phase & NSEventPhaseChanged)    return UI_WHEEL_PHASE_CHANGED;
    if (phase & NSEventPhaseStationary) return UI_WHEEL_PHASE_STATIONARY;
    if (phase & NSEventPhaseMayBegin)   return UI_WHEEL_PHASE_MAY_BEGIN;
    return UI_WHEEL_PHASE_NONE;
}

static uint32_t pack_wheel_mods(
    NSEventModifierFlags flags,
    NSEventPhase phase,
    NSEventPhase momentum_phase,
    bool precise
) {
    uint32_t p = encode_scroll_phase(phase);
    uint32_t m = encode_scroll_phase(momentum_phase);
    return translate_mods(flags)
        | (p << UI_WHEEL_PHASE_SHIFT)
        | (m << UI_WHEEL_MOMENTUM_SHIFT)
        | (precise ? UI_WHEEL_PRECISE : 0u);
}

// The HostEvent key code of a named key (pkg/ui/shell_core.blood's mac_key reads the same table):
// Tab 9, Enter 13, Escape 27, Backspace 127, Space 32, arrows 0xF700..0xF703, function keys F1..F12
// 0xF704..0xF70F, and navigation/edit keys 0xF728..0xF72D; 0 for any other key (arrives as text).
static int32_t named_key_code(unsigned short kc) {
    switch (kc) {
        case 48: return 9;
        case 36: case 76: return 13;
        case 53: return 27;
        case 51: return 127;
        case 49: return 32;
        case 126: return 0xF700;
        case 125: return 0xF701;
        case 123: return 0xF702;
        case 124: return 0xF703;
        case kVK_F1:  return UI_KEY_F1;
        case kVK_F2:  return UI_KEY_F2;
        case kVK_F3:  return UI_KEY_F3;
        case kVK_F4:  return UI_KEY_F4;
        case kVK_F5:  return UI_KEY_F5;
        case kVK_F6:  return UI_KEY_F6;
        case kVK_F7:  return UI_KEY_F7;
        case kVK_F8:  return UI_KEY_F8;
        case kVK_F9:  return UI_KEY_F9;
        case kVK_F10: return UI_KEY_F10;
        case kVK_F11: return UI_KEY_F11;
        case kVK_F12: return UI_KEY_F12;
        case 117: return 0xF728;
        case 115: return 0xF729;
        case 119: return 0xF72B;
        case 116: return 0xF72C;
        case 121: return 0xF72D;
        default: return 0;
    }
}

// The first Unicode scalar of `str`, joining a UTF-16 surrogate pair; 0 for none.
static uint32_t first_scalar(NSString *str) {
    if (!str || str.length == 0) return 0;
    unichar hi = [str characterAtIndex:0];
    if (hi >= 0xD800 && hi <= 0xDBFF && str.length > 1) {
        unichar lo = [str characterAtIndex:1];
        if (lo >= 0xDC00 && lo <= 0xDFFF) return 0x10000u + (((uint32_t)hi - 0xD800u) << 10) + ((uint32_t)lo - 0xDC00u);
    }
    if (hi >= 0xD800 && hi <= 0xDFFF) return 0;
    return hi;
}

// Opt-in headless smoke script (enabled only when BLOOD_UI_HEADLESS_SCRIPT=1 without
// --headless-daemon / UI_WINDOW_HEADLESS_DAEMON): a move to the centre, Tab, Space, Right, Down,
// a typed 'a' and Ctrl+Cmd+F, then 120 Hz ticks until script_len events have run, and a quit.
static uint64_t headless_next_event(MacShell *s, HostEvent *ev_buf) {
    HostEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.t_ns = 1000000000uLL + (uint64_t)s->script_step * 8333333uLL;
    int step = s->script_step++;
    switch (step) {
        case 0: ev.kind = 3u; ev.a = (int32_t)(s->w_pt * 8u); ev.b = (int32_t)(s->h_pt * 8u); break;
        case 1: ev.kind = 7u; ev.a = 9; break;
        case 2: ev.kind = 7u; ev.a = 32; break;
        case 3: ev.kind = 7u; ev.a = 0xF703; break;
        case 4: ev.kind = 7u; ev.a = 0xF701; break;
        case 5: ev.kind = 8u; ev.b = 'a'; break;
        case 6: ev.kind = 7u; ev.mods = 1u | 8u; ev.a = 'f'; break;
        case 7: ev.kind = 1u;
            // The first registered hotkey fires once, as Carbon would deliver it.
            for (int i = 0; i < MAX_HOTKEYS; i++) {
                if (s->hotkeys[i].used) { ev.kind = UI_EV_HOTKEY; ev.a = (int32_t)s->hotkeys[i].id; break; }
            }
            break;
        default: ev.kind = step < s->script_len ? 1u : 10u; break;
    }
    ev_buf[0] = ev;
    return 1;
}

uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    BORROW_SHELL(s, host);
    if (!s) return 0;
    HostEvent ev = { .kind = (uint32_t)kind, .mods = (uint32_t)mods, .a = (int32_t)a, .b = (int32_t)b, .t_ns = shell_now_ns(s) };
    pthread_mutex_lock(&s->mu);
    s->custom_headless = true;
    s->max_frames = 0;
    bool ok = inbox_push_locked(s, ev);
    pthread_mutex_unlock(&s->mu);
    if (ok && !s->headless) post_wakeup_event();
    return ok ? 1u : 0u;
}

static void flush_fd_overflow(uint64_t host, MacShell *s);

static uint64_t poll_headless_shell(
    uint64_t host, MacShell *s, uint64_t wait_ms,
    HostEvent *ev_buf, uint64_t ev_cap,
    UiLiveEventFn on_live, uint64_t ctx
) {
    pthread_mutex_lock(&s->mu);
    if (!s->custom_headless) {
        s->wake_pending = false;
        pthread_mutex_unlock(&s->mu);
        uint64_t n = headless_next_event(s, ev_buf);
        end_shell_borrow(s);
        return n;
    }
    if (s->fd_overflow) {
        pthread_mutex_unlock(&s->mu);
        flush_fd_overflow(host, s);
        pthread_mutex_lock(&s->mu);
    }
    bool waited = false;
    if (!ui_shell_core_is_closing(&s->core) && s->inbox_head == s->inbox_tail && !s->fd_overflow && !s->quit_pending) {
        if (s->max_frames > 0) {
            bool done = s->script_step >= s->max_frames;
            if (!done) s->script_step++;
            uint64_t quit_ts = done ? shell_now_ns(s) : 0uLL;
            s->wake_pending = false;
            pthread_mutex_unlock(&s->mu);
            end_shell_borrow(s);
            if (!done) return 0u;
            ev_buf[0] = (HostEvent){ .kind = 10u, .t_ns = quit_ts };
            return 1u;
        }
        if (wait_ms > 0 && !s->wake_pending) {
            uint64_t cap_ms = wait_ms > 2000u ? 2000u : wait_ms;
            struct timespec rel = { .tv_sec = (time_t)(cap_ms / 1000u), .tv_nsec = (long)((cap_ms % 1000u) * 1000000u) };
            (void)pthread_cond_timedwait_relative_np(&s->cv, &s->mu, &rel);
            waited = true;
        }
    }
    if (waited && s->fd_overflow) {
        pthread_mutex_unlock(&s->mu);
        flush_fd_overflow(host, s);
        pthread_mutex_lock(&s->mu);
    }
    s->wake_pending = false;
    if (!on_live) {
        uint64_t written = inbox_drain_locked(s, ev_buf, ev_cap);
        bool more_fd = s->fd_overflow && written > 0u;
        pthread_mutex_unlock(&s->mu);
        if (more_fd) flush_fd_overflow(host, s);
        end_shell_borrow(s);
        return written;
    }
    (void)inbox_flush_quit_locked(s);
    bool had_quit = s->quit_pending;
    uint32_t remaining = (s->inbox_tail + INBOX_CAP - s->inbox_head) % INBOX_CAP;
    pthread_mutex_unlock(&s->mu);
    end_shell_borrow(s);

    uint64_t written = 0;
    while (remaining > 0u) {
        HostEvent ev = { 0 };
        uint32_t consumed = 0u;
        bool flushed_quit = false;
        {
            BORROW_SHELL(cur, host);
            if (!cur) break;
            pthread_mutex_lock(&cur->mu);
            consumed = inbox_pop_paired_locked(cur, written, ev_cap, remaining, true, &ev);
            if (consumed > 0u) flushed_quit = inbox_flush_quit_locked(cur);
            pthread_mutex_unlock(&cur->mu);
            if (consumed > 0u && ev.kind == 2u) {
                float rw = (float)ev.a / 16.0f;
                float rh = (float)ev.b / 16.0f;
                if (rw < 10.0f) rw = 10.0f;
                if (rh < 10.0f) rh = 10.0f;
                if (cur->min_w_pt > rw) rw = cur->min_w_pt;
                if (cur->min_h_pt > rh) rh = cur->min_h_pt;
                if (rw > 16384.0f) rw = 16384.0f;
                if (rh > 16384.0f) rh = 16384.0f;
                cur->w_pt = (uint32_t)lroundf(rw);
                cur->h_pt = (uint32_t)lroundf(rh);
                float ui_sc = cur->ui_scale > 0.0f ? cur->ui_scale : 1.0f;
                if (cur->metal) ui_metal_resize(cur->metal, cur->w_pt, cur->h_pt, cur->scale * ui_sc);
                ev.a = (int32_t)lroundf(rw * 16.0f);
                ev.b = (int32_t)lroundf(rh * 16.0f);
            }
        }
        if (consumed == 0u) break;
        remaining -= consumed;
        if (flushed_quit && had_quit) { remaining++; had_quit = false; }
        if (ev.kind == 2u) {
            LivePollScope prev = tl_live_poll;
            bool entered_live = mac_live_enter(host);
            tl_live_poll = (LivePollScope){ .fn = on_live, .ctx = ctx, .active = true, .in_appkit_send = false, .in_callback = true };
            uint64_t handled = on_live(host, &ev, ctx);
            tl_live_poll = prev;
            if (entered_live) mac_live_leave(host);
            if (handled != 0u) continue;
            if (written >= ev_cap) {
                BORROW_SHELL(cur, host);
                if (cur) inbox_push(cur, ev);
                break;
            }
        }
        ev_buf[written++] = ev;
    }
    {
        BORROW_SHELL(cur, host);
        if (cur) {
            pthread_mutex_lock(&cur->mu);
            written = ui_inbox_finish_drain_quit(&cur->quit_pending, &cur->quit_pending_mods, &cur->quit_pending_ns, cur->inbox_head, cur->inbox_tail, ev_buf, written, ev_cap);
            if (cur->quit_pending) (void)inbox_flush_quit_locked(cur);
            bool more_fd = cur->fd_overflow;
            pthread_mutex_unlock(&cur->mu);
            if (more_fd) flush_fd_overflow(host, cur);
        }
    }
    return written;
}

static bool shell_has_sibling_above_metal(const MacShell *s) {
    if (!s || s->headless || !s->window || !s->metal_view) return false;
    NSArray<NSView *> *subs = s->window.contentView.subviews;
    NSUInteger metal_ix = [subs indexOfObjectIdenticalTo:s->metal_view];
    if (metal_ix == NSNotFound) return false;
    for (NSUInteger i = metal_ix + 1; i < subs.count; i++) {
        NSView *sub = subs[i];
        if (sub == s->overlay_metal_view || sub.isHidden) continue;
        return true;
    }
    return false;
}

static NSView *hosted_sibling_root(const MacShell *s, NSView *v) {
    if (!s || !v || s->headless || !s->window || !s->metal_view) return nil;
    NSArray<NSView *> *subs = s->window.contentView.subviews;
    NSUInteger metal_ix = [subs indexOfObjectIdenticalTo:s->metal_view];
    if (metal_ix == NSNotFound) return nil;
    for (NSUInteger i = metal_ix + 1; i < subs.count; i++) {
        NSView *sub = subs[i];
        if (sub == s->overlay_metal_view || sub.isHidden) continue;
        if (v == sub || [v isDescendantOf:sub]) return sub;
    }
    return nil;
}

static bool hosted_sibling_for_view(const MacShell *s, NSView *v) {
    return hosted_sibling_root(s, v) != nil;
}

static bool shell_key_goes_to_sibling(MacShell *s, bool has_sibling, bool overlay_active) {
    if (!has_sibling || !s || !s->window || ![s->window.firstResponder isKindOfClass:[NSView class]]) return false;
    NSView *fr_sib = hosted_sibling_root(s, (NSView *)s->window.firstResponder);
    return fr_sib != nil && !shell_overlay_blocks_view(s, overlay_active, fr_sib);
}

// Hit-tests window-coordinate `win_pt` starting from the theme frame (so window chrome such as
// traffic lights stays outside overlay_metal_view) while passing coordinates in `root`'s superview.
static NSView *shell_hit_view(const MacShell *s, NSPoint win_pt) {
    if (!s || !s->window) return nil;
    NSView *cv = s->window.contentView;
    if (!cv) return nil;
    NSView *root = cv.superview ? cv.superview : cv;
    NSPoint local_pt = root.superview ? [root.superview convertPoint:win_pt fromView:nil] : win_pt;
    return [root hitTest:local_pt];
}

static uint64_t blood_ui_poll_impl(
    uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap,
    UiLiveEventFn on_live, uint64_t ctx
) {
    if (!ev_buf || ev_cap == 0 || tl_live_poll.in_callback) return 0u;
    MacShell *s = borrow_shell(host);
    if (!s) return 0u;
    if (s->headless) {
        return poll_headless_shell(host, s, wait_ms, ev_buf, ev_cap, on_live, ctx);
    }

    flush_fd_overflow(host, s);
    pthread_mutex_lock(&s->mu);
    (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    bool wake_pending = s->wake_pending || s->fd_overflow || s->quit_pending;
    s->wake_pending = false;
    pthread_mutex_unlock(&s->mu);
    // Check all live shell inboxes before blocking on NSApp; wait_ms == 0 is strictly non-blocking.
    bool has_pending = any_live_inbox_pending();
    if (wake_pending) has_pending = true;
    // Release the slot borrow before pumping NSApp so modal callbacks can present or close
    // any shell cleanly without deferring teardown on UiHostTable's in-flight drain.
    end_shell_borrow(s);
    s = NULL;

    LivePollScope prev_scope = tl_live_poll;
    tl_live_poll = (LivePollScope){
        .fn = on_live,
        .ctx = ctx,
        .active = (on_live != NULL),
        .in_appkit_send = false,
        .in_callback = false,
    };

    @autoreleasepool {
        NSDate *until = (has_pending || wait_ms == 0uLL)
            ? [NSDate distantPast]
            : [NSDate dateWithTimeIntervalSinceNow:(double)wait_ms / 1000.0];

        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        while (e) {
            NSEventType t = e.type;
            if (t != NSEventTypeApplicationDefined) {
                uint64_t dst_handle = 0uLL;
                MacShell *dst __attribute__((cleanup(shell_borrow_cleanup))) =
                    borrow_shell_for_nswindow(e.window, &dst_handle);
                if (!dst && e.window == nil && t == NSEventTypeFlagsChanged) {
                    dst = borrow_shell_for_nswindow([NSApp keyWindow], &dst_handle);
                }
                if (!dst) {
                    NSResponder *aux_fr = e.window ? e.window.firstResponder : [NSApp keyWindow].firstResponder;
                    if (!should_swallow_appkit_repeat_key(e, false, aux_fr)) {
                        tl_live_poll.in_appkit_send = true;
                        [NSApp sendEvent:e];
                        tl_live_poll.in_appkit_send = false;
                    }
                } else {
                    uint64_t ts = shell_now_ns(dst);
                    double inv_ui = (dst->ui_scale > 0.0f) ? (1.0 / (double)dst->ui_scale) : 1.0;
                    bool has_sibling = shell_has_sibling_above_metal(dst);
                    bool overlay_active = dst->overlay_metal_view && !dst->overlay_metal_view.isHidden;
                    if (t == NSEventTypeMouseMoved || t == NSEventTypeLeftMouseDragged) {
                        if (t == NSEventTypeMouseMoved) {
                            dst->left_drag_owner = 0u;
                            dst->left_drag_sibling = nil;
                            dst->right_mouse_owner = 0u;
                            dst->middle_drag_owner = 0u;
                        }
                        if (t == NSEventTypeLeftMouseDragged && dst->left_drag_owner == 3u) {
                            // Swallowed Ctrl+left-click context menu gesture on a Blood text field.
                        } else {
                        bool send_to_sibling = false;
                        bool hit_checked = false;
                        NSView *hit_v = nil;
                        if (t == NSEventTypeLeftMouseDragged && dst->left_drag_owner != 0u) {
                            // Route drags by the owner latched at LeftMouseDown so drags crossing the
                            // Blood / hosted-NSView boundary never stall or get hijacked mid-gesture.
                            NSView *drag_sib = (dst->left_drag_owner == 2u && has_sibling)
                                ? hosted_sibling_root(dst, dst->left_drag_sibling) : nil;
                            if (dst->left_drag_owner == 2u && drag_sib == nil) dst->left_drag_sibling = nil;
                            send_to_sibling = (drag_sib != nil)
                                && !shell_overlay_blocks_view(dst, overlay_active, drag_sib);
                        } else if (overlay_active || has_sibling) {
                            hit_v = shell_hit_view(dst, e.locationInWindow);
                            hit_checked = true;
                            send_to_sibling = has_sibling && hosted_sibling_for_view(dst, hit_v);
                        }
                        if (send_to_sibling) {
                            if (t == NSEventTypeMouseMoved && !dst->pointer_on_sibling) {
                                dst->pointer_on_sibling = true;
                                inbox_push(dst, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = ts });
                            }
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            bool sibling_drag = (t == NSEventTypeLeftMouseDragged && dst->left_drag_owner == 2u);
                            if (!hit_checked && overlay_active) hit_v = shell_hit_view(dst, e.locationInWindow);
                            bool over_overlay = overlay_active && hit_v == dst->overlay_metal_view;
                            if (dst->metal_view && !sibling_drag) {
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 3u, .mods = translate_mods(e.modifierFlags), .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                            }
                            // Forward standard-window motion to AppKit (matching LeftMouseDown/Up and
                            // RightMouse*) so native resize-edge tracking, titlebar hover, and cursor
                            // rects stay live without leaking through an active overlay.
                            if (!dst->is_panel && !over_overlay && !sibling_drag) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            }
                        }
                        }
                    } else if (t == NSEventTypeLeftMouseDown) {
                        bool was_inactive = shell_window_inactive_for_click(dst);
                        NSView *hit_v = (overlay_active || has_sibling || !dst->is_panel)
                            ? shell_hit_view(dst, e.locationInWindow) : nil;
                        bool over_overlay = overlay_active && hit_v == dst->overlay_metal_view;
                        NSView *sib_root = (!over_overlay && has_sibling) ? hosted_sibling_root(dst, hit_v) : nil;
                        bool hit_sibling = sib_root != nil;
                        bool hit_chrome = !over_overlay && !hit_sibling && shell_hit_is_window_chrome(dst, hit_v);
                        bool handled_field_menu = false;
                        if (!hit_sibling && !hit_chrome && dst->metal_view && event_is_ctrl_secondary_click(e)) {
                            NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                            UiFieldContextState ctx_state = { 0 };
                            uint64_t focus_node_id = 0uLL;
                            if (shell_query_field_context(dst, pt, &ctx_state, &focus_node_id)) {
                                handled_field_menu = true;
                                dst->left_drag_owner = 3u;
                                dst->left_drag_sibling = nil;
                                dst->pointer_on_sibling = false;
                                if (focus_node_id != 0uLL) {
                                    (void)inbox_push(dst, (HostEvent){
                                        .kind = UI_EV_A11Y_ACTION,
                                        .mods = UI_A11Y_ACT_FOCUS,
                                        .a = (int32_t)(uint32_t)(focus_node_id & 0xFFFFFFFFuLL),
                                        .b = (int32_t)(uint32_t)(focus_node_id >> 32),
                                        .t_ns = ts,
                                    });
                                }
                                NSWindow *win = dst->window;
                                NSView *mv = dst->metal_view;
                                bool need_resign = win && mv && win.firstResponder != mv
                                    && [win.firstResponder isKindOfClass:[NSView class]]
                                    && hosted_sibling_for_view(dst, (NSView *)win.firstResponder);
                                NSMenu *menu = ui_mac_build_field_context_menu(dst_handle, ctx_state);
                                end_shell_borrow(dst);
                                dst = NULL;
                                if (need_resign) {
                                    tl_live_poll.in_appkit_send = true;
                                    [win makeFirstResponder:mv];
                                    tl_live_poll.in_appkit_send = false;
                                }
                                present_field_context_menu(menu, e, mv, dst_handle);
                            }
                        }
                        if (handled_field_menu) {
                            // Context menu already shown for Ctrl+left-click on Blood text.
                        } else if (over_overlay) {
                            // Route clicks on an active Blood overlay straight to Blood without
                            // forwarding to AppKit so they never leak through to occluded sibling NSViews.
                            // Activate/take key before pushing EV_DOWN so EV_FOCUS precedes EV_DOWN
                            // (matching standard windows and ensuring EV_FOCUS never clears a fresh
                            // swallowed-press latch).
                            bool have_pt = (dst->metal_view != nil);
                            int32_t ev_a = 0, ev_b = 0;
                            uint32_t down_mods = pack_down_mods(e.modifierFlags, 0u, was_inactive, e.clickCount);
                            if (have_pt) {
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                ev_a = (int32_t)lround(pt.x * inv_ui * 16.0);
                                ev_b = (int32_t)lround(pt.y * inv_ui * 16.0);
                            }
                            NSWindow *win = dst->window;
                            NSView *mv = dst->metal_view;
                            bool is_nonact_panel = dst->is_panel && !dst->activating;
                            bool need_panel_key = !dst->no_key && is_nonact_panel && win && !win.isKeyWindow;
                            bool need_win_key = !dst->no_key && !is_nonact_panel && win && !win.isKeyWindow;
                            bool need_activate = !dst->no_key && !is_nonact_panel && win && ![NSApp isActive];
                            bool need_resign = win && mv && win.firstResponder != mv
                                && [win.firstResponder isKindOfClass:[NSView class]]
                                && hosted_sibling_for_view(dst, (NSView *)win.firstResponder);
                            if (need_panel_key || need_win_key || need_activate || need_resign) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                shell_activate_overlay_window(win, need_panel_key, need_win_key, need_activate);
                                if (need_resign) [win makeFirstResponder:mv];
                                tl_live_poll.in_appkit_send = false;
                                dst = borrow_shell(dst_handle);
                            }
                            if (dst) {
                                dst->left_drag_owner = 1u;
                                dst->left_drag_sibling = nil;
                                dst->pointer_on_sibling = false;
                                if (have_pt) {
                                    inbox_push(dst, (HostEvent){ .kind = 4u, .mods = down_mods, .a = ev_a, .b = ev_b, .t_ns = ts });
                                }
                            }
                        } else {
                            dst->left_drag_owner = hit_sibling ? 2u : 1u;
                            dst->left_drag_sibling = sib_root;
                            // Standard windows push EV_DOWN inside -[UiMetalView mouseDown:] so resize-edge
                            // drags and traffic-light clicks (which AppKit tracks modally without calling
                            // mouseDown:) never leave an unmatched phantom EV_DOWN in the inbox. Panels
                            // capture pre-sendEvent coords/mods here and push EV_DOWN after [NSApp sendEvent:e]
                            // so any windowDidBecomeKey: EV_FOCUS arrives before EV_DOWN (matching standard
                            // windows and over_overlay).
                            bool panel_down = (dst->is_panel && !hit_sibling && dst->metal_view != nil);
                            int32_t panel_a = 0, panel_b = 0;
                            uint32_t panel_mods = 0u;
                            if (panel_down) {
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                panel_a = (int32_t)lround(pt.x * inv_ui * 16.0);
                                panel_b = (int32_t)lround(pt.y * inv_ui * 16.0);
                                panel_mods = pack_down_mods(e.modifierFlags, 0u, was_inactive, e.clickCount);
                            }
                            // Capture pre-sendEvent inactive state before AppKit activates the window
                            // inside [NSApp sendEvent:e] and invokes -[UiMetalView mouseDown:].
                            bool latched_inactive = (!dst->is_panel && !hit_sibling && !hit_chrome);
                            if (latched_inactive) {
                                dst->has_pending_mouse_down_inactive = true;
                                dst->pending_mouse_down_inactive = was_inactive;
                            }
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                            if (panel_down || latched_inactive) {
                                MacShell *after_s = borrow_shell(dst_handle);
                                if (after_s) {
                                    if (latched_inactive) {
                                        after_s->has_pending_mouse_down_inactive = false;
                                        after_s->pending_mouse_down_inactive = false;
                                    }
                                    if (panel_down) {
                                        inbox_push(after_s, (HostEvent){
                                            .kind = 4u, .mods = panel_mods,
                                            .a = panel_a, .b = panel_b, .t_ns = ts,
                                        });
                                    }
                                    end_shell_borrow(after_s);
                                }
                            }
                        }
                    } else if (t == NSEventTypeLeftMouseUp) {
                        uint8_t drag_owner = dst->left_drag_owner;
                        dst->left_drag_owner = 0u;
                        dst->left_drag_sibling = nil;
                        if (drag_owner == 3u) {
                            // Swallowed Ctrl+left-click context menu release.
                        } else if (drag_owner == 2u) {
                            // Always finish a hosted-sibling drag in AppKit so the sibling never stays stuck pressed.
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            bool over_overlay = overlay_active && shell_hit_view(dst, e.locationInWindow) == dst->overlay_metal_view;
                            // A release carries the point it happened at, so the host can tell a click from a
                            // drag that ended somewhere else.
                            if (dst->metal_view) {
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 5u, .mods = translate_mods(e.modifierFlags), .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                                if (!NSPointInRect(pt, dst->metal_view.bounds)) {
                                    inbox_push(dst, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = ts });
                                } else {
                                    dst->pointer_on_sibling = false;
                                }
                            }
                            if (!over_overlay) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            }
                        }
                    } else if (t == NSEventTypeScrollWheel) {
                        if (has_sibling && hosted_sibling_for_view(dst, shell_hit_view(dst, e.locationInWindow))) {
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            // A wheel may be the first event over this window, or the first
                            // after a zoom. Route it at the event's actual logical position.
                            if (dst->metal_view) {
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){ .kind = 3u, .mods = translate_mods(e.modifierFlags), .a = (int32_t)lround(pt.x * inv_ui * 16.0), .b = (int32_t)lround(pt.y * inv_ui * 16.0), .t_ns = ts });
                            }
                            bool precise = e.hasPreciseScrollingDeltas;
                            // 640.0 (40 pt * 16) for discrete wheel steps (40 pt per notch at 1/16 pt fixed-point).
                            // Deltas are window points, so a zoomed UI needs inv_ui to track the fingers.
                            double unit = (precise ? 16.0 : 640.0) * inv_ui;
                            inbox_push(dst, (HostEvent){
                                .kind = 6u,
                                .mods = pack_wheel_mods(e.modifierFlags, e.phase, e.momentumPhase, precise),
                                .a = (int32_t)lround(e.scrollingDeltaX * unit),
                                .b = (int32_t)lround(e.scrollingDeltaY * unit),
                                .t_ns = ts,
                            });
                        }
                    } else if (t == NSEventTypeRightMouseDown) {
                        NSView *hit_v = (overlay_active || has_sibling || !dst->is_panel)
                            ? shell_hit_view(dst, e.locationInWindow) : nil;
                        bool over_overlay = overlay_active && hit_v == dst->overlay_metal_view;
                        bool hit_sibling = !over_overlay && has_sibling && hosted_sibling_for_view(dst, hit_v);
                        bool hit_chrome = !over_overlay && !hit_sibling && shell_hit_is_window_chrome(dst, hit_v);
                        if (hit_sibling || hit_chrome) {
                            dst->right_mouse_owner = 2u;
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else if (dst->metal_view) {
                            NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                            UiFieldContextState ctx_state = { 0 };
                            uint64_t focus_node_id = 0uLL;
                            if (shell_query_field_context(dst, pt, &ctx_state, &focus_node_id)) {
                                dst->right_mouse_owner = 3u;
                                dst->pointer_on_sibling = false;
                                if (focus_node_id != 0uLL) {
                                    (void)inbox_push(dst, (HostEvent){
                                        .kind = UI_EV_A11Y_ACTION,
                                        .mods = UI_A11Y_ACT_FOCUS,
                                        .a = (int32_t)(uint32_t)(focus_node_id & 0xFFFFFFFFuLL),
                                        .b = (int32_t)(uint32_t)(focus_node_id >> 32),
                                        .t_ns = ts,
                                    });
                                }
                                NSWindow *win = dst->window;
                                NSView *mv = dst->metal_view;
                                bool need_resign = win && mv && win.firstResponder != mv
                                    && [win.firstResponder isKindOfClass:[NSView class]]
                                    && hosted_sibling_for_view(dst, (NSView *)win.firstResponder);
                                NSMenu *menu = ui_mac_build_field_context_menu(dst_handle, ctx_state);
                                end_shell_borrow(dst);
                                dst = NULL;
                                if (need_resign) {
                                    tl_live_poll.in_appkit_send = true;
                                    [win makeFirstResponder:mv];
                                    tl_live_poll.in_appkit_send = false;
                                }
                                present_field_context_menu(menu, e, mv, dst_handle);
                            } else {
                                dst->right_mouse_owner = 1u;
                                dst->pointer_on_sibling = false;
                                // Secondary clicks do not activate the window, so never set UI_MOD_INACTIVE.
                                inbox_push(dst, (HostEvent){
                                    .kind = 4u,
                                    .mods = pack_down_mods(e.modifierFlags, UI_BUTTON_RIGHT, false, e.clickCount),
                                    .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                                    .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                                    .t_ns = ts,
                                });
                            }
                        }
                    } else if (t == NSEventTypeRightMouseDragged) {
                        if (dst->right_mouse_owner == 2u) {
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else if (dst->right_mouse_owner == 1u && dst->metal_view) {
                            dst->pointer_on_sibling = false;
                            NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                            inbox_push(dst, (HostEvent){
                                .kind = 3u,
                                .mods = translate_mods(e.modifierFlags),
                                .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                                .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                                .t_ns = ts,
                            });
                        }
                    } else if (t == NSEventTypeRightMouseUp) {
                        uint8_t owner = dst->right_mouse_owner;
                        dst->right_mouse_owner = 0u;
                        if (owner == 2u) {
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else if (owner == 1u && dst->metal_view) {
                            NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                            inbox_push(dst, (HostEvent){
                                .kind = 5u,
                                .mods = translate_mods(e.modifierFlags) | (UI_BUTTON_RIGHT << UI_BUTTON_SHIFT),
                                .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                                .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                                .t_ns = ts,
                            });
                            if (!NSPointInRect(pt, dst->metal_view.bounds)) {
                                inbox_push(dst, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = ts });
                            } else {
                                dst->pointer_on_sibling = false;
                            }
                        }
                    } else if (t == NSEventTypeOtherMouseDown || t == NSEventTypeOtherMouseUp || t == NSEventTypeOtherMouseDragged) {
                        if (e.buttonNumber != 2) {
                            bool over_overlay = overlay_active && shell_hit_view(dst, e.locationInWindow) == dst->overlay_metal_view;
                            if (!over_overlay) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            }
                        } else if (t == NSEventTypeOtherMouseDown) {
                            NSView *hit_v = (overlay_active || has_sibling || !dst->is_panel)
                                ? shell_hit_view(dst, e.locationInWindow) : nil;
                            bool over_overlay = overlay_active && hit_v == dst->overlay_metal_view;
                            bool hit_sibling = !over_overlay && has_sibling && hosted_sibling_for_view(dst, hit_v);
                            bool hit_chrome = !over_overlay && !hit_sibling && shell_hit_is_window_chrome(dst, hit_v);
                            if (hit_sibling || hit_chrome) {
                                dst->middle_drag_owner = 2u;
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            } else if (dst->metal_view) {
                                dst->middle_drag_owner = 1u;
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){
                                    .kind = 4u,
                                    .mods = pack_down_mods(e.modifierFlags, UI_BUTTON_MIDDLE, false, e.clickCount),
                                    .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                                    .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                                    .t_ns = ts,
                                });
                            }
                        } else if (t == NSEventTypeOtherMouseDragged) {
                            if (dst->middle_drag_owner == 2u) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            } else if (dst->middle_drag_owner == 1u && dst->metal_view) {
                                dst->pointer_on_sibling = false;
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){
                                    .kind = 3u,
                                    .mods = translate_mods(e.modifierFlags),
                                    .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                                    .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                                    .t_ns = ts,
                                });
                            }
                        } else {
                            uint8_t owner = dst->middle_drag_owner;
                            dst->middle_drag_owner = 0u;
                            if (owner == 2u) {
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [NSApp sendEvent:e];
                                tl_live_poll.in_appkit_send = false;
                            } else if (owner == 1u && dst->metal_view) {
                                NSPoint pt = [dst->metal_view convertPoint:e.locationInWindow fromView:nil];
                                inbox_push(dst, (HostEvent){
                                    .kind = 5u,
                                    .mods = translate_mods(e.modifierFlags) | (UI_BUTTON_MIDDLE << UI_BUTTON_SHIFT),
                                    .a = (int32_t)lround(pt.x * inv_ui * 16.0),
                                    .b = (int32_t)lround(pt.y * inv_ui * 16.0),
                                    .t_ns = ts,
                                });
                                if (!NSPointInRect(pt, dst->metal_view.bounds)) {
                                    inbox_push(dst, (HostEvent){ .kind = 3u, .a = -16, .b = -16, .t_ns = ts });
                                } else {
                                    dst->pointer_on_sibling = false;
                                }
                            }
                        }
                    } else if (t == NSEventTypeKeyDown && shell_key_goes_to_sibling(dst, has_sibling, overlay_active)) {
                        bool pass_close = dst->tabbed;
                        bool is_key = (e.window == [NSApp keyWindow]);
                        bool cmd_down = (translate_mods(e.modifierFlags) & 1u) != 0;
                        bool suppress_nonkey_close = !is_key && pass_close
                            && cmd_down && event_is_close_key(e);
                        NSResponder *sibling_fr = dst->window.firstResponder;
                        end_shell_borrow(dst);
                        dst = NULL;
                        if (is_key) sync_close_menu_item(pass_close);
                        bool swallow_repeat_menu = !suppress_nonkey_close
                            && should_swallow_appkit_repeat_key(e, !is_key && pass_close, sibling_fr);
                        if (!suppress_nonkey_close && !swallow_repeat_menu) {
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        }
                    } else if (t == NSEventTypeKeyDown) {
                        uint32_t mods = translate_mods(e.modifierFlags);
                        uint32_t key_mods = mods | (e.isARepeat ? UI_MOD_REPEAT : 0u);
                        int32_t named = named_key_code(e.keyCode);
                        int32_t hw_kc = (int32_t)e.keyCode;
                        // A Cmd chord the menu bar owns (Quit, Enter Full Screen, Minimize, Close) runs there
                        // and nowhere else; Edit chords stay with Blood fields when no hosted sibling owns focus.
                        // Release borrow before menu dispatch and re-borrow afterward in case the window closed.
                        bool by_menu = false;
                        if ((mods & 1u) != 0) {
                            bool pass_close = dst->tabbed;
                            bool is_key = (e.window == [NSApp keyWindow]);
                            end_shell_borrow(dst);
                            dst = NULL;
                            if (is_key) sync_close_menu_item(pass_close);
                            tl_live_poll.in_appkit_send = true;
                            by_menu = menu_bar_perform_key(e, !is_key && pass_close);
                            tl_live_poll.in_appkit_send = false;
                            if (!by_menu) dst = borrow_shell(dst_handle);
                        }
                        bool by_ime = false;
                        if (dst && !by_menu && (mods & (1u | 8u)) == 0 && dst->metal_view) {
                            pthread_mutex_lock(&dst->mu);
                            bool ime_on = dst->ime_cursor.active != 0u && (named == 0 || dst->ime_preedit_len > 0u);
                            // Default to true so candidate-panel navigation keys consumed silently by
                            // the IME without calling insertText:/setMarkedText:/doCommandBySelector:
                            // never leak through to the app; doCommandBySelector: clears it to false.
                            if (ime_on) {
                                dst->ime_handled_key = true;
                                dst->ime_in_key = true;
                                dst->ime_had_preedit = dst->ime_preedit_len > 0u;
                                dst->ime_key_repeat = (e.isARepeat == YES);
                            }
                            pthread_mutex_unlock(&dst->mu);
                            if (ime_on) {
                                NSView *mv = dst->metal_view;
                                end_shell_borrow(dst);
                                dst = NULL;
                                tl_live_poll.in_appkit_send = true;
                                [mv interpretKeyEvents:@[e]];
                                tl_live_poll.in_appkit_send = false;
                                dst = borrow_shell(dst_handle);
                                if (dst) {
                                    pthread_mutex_lock(&dst->mu);
                                    by_ime = dst->ime_handled_key;
                                    dst->ime_in_key = false;
                                    dst->ime_had_preedit = false;
                                    dst->ime_key_repeat = false;
                                    pthread_mutex_unlock(&dst->mu);
                                }
                            }
                        }
                        if (!dst || by_menu || by_ime) {
                            // closed during dispatch, or handled by its menu item or NSTextInputClient IME
                        } else if (named != 0) {
                            if (named == UI_KEY_TAB && !dst->headless && dst->window) {
                                uint32_t fmods = mac_focus_mods(dst);
                                pthread_mutex_lock(&dst->mu);
                                (void)mac_sync_fka_locked(dst, fmods, false, ts);
                                pthread_mutex_unlock(&dst->mu);
                            }
                            inbox_push(dst, (HostEvent){ .kind = 7u, .mods = key_mods, .a = named, .b = hw_kc, .t_ns = ts });
                        } else if ((mods & (1u | 4u | 8u)) != 0) {
                            // Cmd, Option, or Ctrl chords name the unshifted base key, lowercase, so
                            // Cmd+Shift+] is ']' and Option+E is 'e' (active IME Option input ran above).
                            NSString *base = [e charactersByApplyingModifiers:0];
                            uint32_t ch = first_scalar(base.length ? base : e.charactersIgnoringModifiers);
                            if (ch >= 'A' && ch <= 'Z') ch += 32u;
                            if (ch >= 32u && ch < 0xF700u) inbox_push(dst, (HostEvent){ .kind = 7u, .mods = key_mods, .a = (int32_t)ch, .b = hw_kc, .t_ns = ts });
                        } else {
                            // Typed text: the character with Shift and Option applied; AppKit's private-use
                            // function keys (F1, Home, ...) are not text.
                            uint32_t ch = first_scalar(e.characters);
                            if (ch >= 32u && ch != 127u && (ch < 0xF700u || ch > 0xF8FFu)) {
                                inbox_push(dst, (HostEvent){ .kind = 8u, .mods = key_mods, .b = (int32_t)ch, .t_ns = ts });
                            }
                        }
                    } else if (t == NSEventTypeKeyUp) {
                        if (shell_key_goes_to_sibling(dst, has_sibling, overlay_active)) {
                            end_shell_borrow(dst);
                            dst = NULL;
                            tl_live_poll.in_appkit_send = true;
                            [NSApp sendEvent:e];
                            tl_live_poll.in_appkit_send = false;
                        } else {
                            uint32_t mods = translate_mods(e.modifierFlags);
                            int32_t named = named_key_code(e.keyCode);
                            int32_t hw_kc = (int32_t)e.keyCode;
                            int32_t a = named;
                            if (a == 0) {
                                NSString *base = [e charactersByApplyingModifiers:0];
                                uint32_t ch = first_scalar(base.length ? base : e.charactersIgnoringModifiers);
                                if (ch >= 'A' && ch <= 'Z') ch += 32u;
                                if (ch >= 32u && ch != 127u && (ch < 0xF700u || ch > 0xF8FFu)) a = (int32_t)ch;
                            }
                            inbox_push(dst, (HostEvent){ .kind = UI_EV_KEY_UP, .mods = mods, .a = a, .b = hw_kc, .t_ns = ts });
                        }
                    } else if (t == NSEventTypeFlagsChanged) {
                        uint32_t mods = translate_mods(e.modifierFlags);
                        inbox_push(dst, (HostEvent){ .kind = UI_EV_MODS, .mods = mods, .a = 0, .b = 0, .t_ns = ts });
                    } else {
                        end_shell_borrow(dst);
                        dst = NULL;
                        tl_live_poll.in_appkit_send = true;
                        [NSApp sendEvent:e];
                        tl_live_poll.in_appkit_send = false;
                    }
                }
            }
            e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast] inMode:NSDefaultRunLoopMode dequeue:YES];
        }
        [NSApp updateWindows];
    }

    tl_live_poll = prev_scope;

    BORROW_SHELL(s_out, host);
    if (!s_out) return 0u;
    flush_fd_overflow(host, s_out);
    pthread_mutex_lock(&s_out->mu);
    uint64_t written = inbox_drain_locked(s_out, ev_buf, ev_cap);
    bool more_fd = s_out->fd_overflow && written > 0u;
    pthread_mutex_unlock(&s_out->mu);
    if (more_fd) flush_fd_overflow(host, s_out);
    return written;
}

uint64_t blood_ui_poll(uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap) {
    return blood_ui_poll_impl(host, wait_ms, ev_buf, ev_cap, NULL, 0u);
}

uint64_t blood_ui_poll_live(
    uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap,
    UiLiveEventFn on_live, uint64_t ctx
) {
    if (!on_live) return blood_ui_poll_impl(host, wait_ms, ev_buf, ev_cap, NULL, 0u);
    bool entered_live = mac_live_enter(host);
    uint64_t n = blood_ui_poll_impl(host, wait_ms, ev_buf, ev_cap, on_live, ctx);
    if (entered_live) mac_live_leave(host);
    return n;
}

void blood_ui_wait(uint64_t wait_ms) {
    if (wait_ms == 0uLL || tl_live_poll.in_callback || any_scripted_headless() || any_live_inbox_pending() ||
        any_headless_inbox_pending()) {
        return;
    }
    uint64_t capped = wait_ms > 2000uLL ? 2000uLL : wait_ms;
    if ([NSThread isMainThread] && NSApp != nil && !tl_live_poll.in_appkit_send && !any_live_windowed_shell()) {
        @autoreleasepool {
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:(double)capped / 1000.0];
            for (uint32_t i = 0u; i < 64u; i++) {
                NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                untilDate:(i == 0u ? until : [NSDate distantPast])
                                                   inMode:NSDefaultRunLoopMode
                                                  dequeue:YES];
                if (!e) break;
                if (e.type == NSEventTypeApplicationDefined) {
                    // Wakeup sentinel posted by post_wakeup_event(); do not forward as an app event.
                } else {
                    tl_live_poll.in_appkit_send = true;
                    [NSApp sendEvent:e];
                    tl_live_poll.in_appkit_send = false;
                }
                if (tl_live_poll.in_callback || any_live_windowed_shell() || any_live_inbox_pending() || any_scripted_headless() ||
                    any_headless_inbox_pending()) {
                    break;
                }
            }
        }
        return;
    }
    (void)poll(NULL, 0, (int)capped);
}

uint64_t blood_ui_gpu_fence(uint64_t host, uint64_t token) {
    BORROW_SHELL(s, host);
    return s ? ui_metal_gpu_fence(s->metal, token) : 0;
}

static bool frame_has_overlay(
    const QuadInst *quads, uint32_t qn,
    const TriInst *tris, uint32_t tn,
    const IconRun *icons, uint32_t ic_n,
    const TextRun *runs, uint32_t rn,
    const StrokeInst *strokes, uint32_t sn,
    const ImageInst *images, uint32_t img_n
) {
    for (uint32_t i = 0; i < qn; i++) if ((quads[i].flags & 4u) != 0u) return true;
    for (uint32_t i = 0; i < tn; i++) if ((tris[i].meta[1] & 4u) != 0u) return true;
    for (uint32_t i = 0; i < ic_n; i++) if ((icons[i].kind & 128u) != 0u) return true;
    for (uint32_t i = 0; i < rn; i++) if ((runs[i].align & 128u) != 0u) return true;
    for (uint32_t i = 0; i < sn; i++) if ((strokes[i].meta[2] & 4u) != 0u) return true;
    for (uint32_t i = 0; i < img_n; i++) if ((images[i].flags & 4u) != 0u) return true;
    return false;
}

// Ensures overlay_metal_view is mounted above all sibling subviews iff want_ov is true.
// Tears down the view on dismiss so CoreAnimation releases the last presented front IOSurface
// without assigning CAMetalLayer.contents = nil (which detaches CAImageQueue) and reopen starts
// with a fresh layer even if the first frame drops or has no painted overlay primitives.
// Returns true when visibility transitioned so the caller commits synchronously without flicker.
static bool sync_overlay_metal_view_in(MacShell *s, NSView *root, bool want_ov) {
    if (!want_ov) {
        NSView *ov = s->overlay_metal_view;
        if (!ov) return false;
        bool was_vis = !ov.isHidden;
        if ([ov isKindOfClass:[UiOverlayMetalView class]]) ((UiOverlayMetalView *)ov).shellHandle = 0uLL;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [ov removeFromSuperview];
        [CATransaction commit];
        ui_metal_set_overlay_layer(s->metal, NULL);
        s->overlay_metal_view = nil;
        return was_vis;
    }
    if (!root) return false;
    bool toggled = false;
    NSView *ov = s->overlay_metal_view;
    if (!ov) {
        UiOverlayMetalView *fresh = [[UiOverlayMetalView alloc] initWithFrame:s->metal_view.frame];
        fresh.shellHandle = s->handle;
        fresh.layerContentsPlacement = NSViewLayerContentsPlacementTopLeft;
        fresh.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        fresh.wantsLayer = YES;
        fresh.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:fresh positioned:NSWindowAbove relativeTo:root.subviews.lastObject];
        s->overlay_metal_view = fresh;
        ov = fresh;
        toggled = true;
    } else {
        if (!NSEqualRects(ov.frame, s->metal_view.frame)) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            ov.frame = s->metal_view.frame;
            [CATransaction commit];
        }
        if (root.subviews.lastObject != ov) {
            [root addSubview:ov positioned:NSWindowAbove relativeTo:root.subviews.lastObject];
        }
    }
    if (ov.layer) {
        ui_metal_set_overlay_layer(s->metal, (__bridge void *)ov.layer);
        sync_metal_view_layer(s, ov);
    }
    return toggled;
}

static bool sync_overlay_metal_view(MacShell *s, bool want_ov) {
    if (!s || s->headless || !s->window || !s->metal_view) return false;
    return sync_overlay_metal_view_in(s, s->window.contentView, want_ov);
}
#ifdef UI_METAL_TEST
static _Thread_local uint32_t tl_test_last_present_flags = 0u;
static _Thread_local bool tl_test_last_present_sync_tx = false;
static _Thread_local uint32_t tl_test_present_seq = 0u;
#endif

// Every slice is lent for this call only: ui_metal_render_frame copies them, and keeps no pointer.
uint64_t blood_ui_present_frame(
    uint64_t host,
    const QuadInst *quads, uint64_t quad_count,
    const TriInst *tris, uint64_t tri_count,
    const IconRun *icons, uint64_t icon_count,
    const TextRun *runs, uint64_t run_count,
    const uint8_t *text_bytes, uint64_t text_len,
    const StrokeInst *strokes, uint64_t stroke_count,
    const ImageInst *images, uint64_t image_count,
    const ClipRect *clips, uint64_t clip_count,
    uint64_t flags,
    uint64_t sidebar_w_milli
) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0;

    bool any_active = (flags & 1uLL) != 0;
    uint64_t kind_bits = (flags & 6uLL);
    bool offscreen_only = (flags & UI_PRESENT_OFFSCREEN) != 0;
    bool on_main = [NSThread isMainThread];
    bool caller_sync_tx = ((flags & UI_PRESENT_SYNC_TX) != 0) && on_main;

    if (!offscreen_only) set_display_link_active(s, any_active);

    uint32_t qn = (uint32_t)(quad_count < UINT32_MAX ? quad_count : UINT32_MAX);
    uint32_t tn = (uint32_t)(tri_count < UINT32_MAX ? tri_count : UINT32_MAX);
    uint32_t ic_n = (uint32_t)(icon_count < UINT32_MAX ? icon_count : UINT32_MAX);
    uint32_t rn = (uint32_t)(run_count < UINT32_MAX ? run_count : UINT32_MAX);
    uint32_t sn = (uint32_t)(stroke_count < UINT32_MAX ? stroke_count : UINT32_MAX);
    uint32_t img_n = (uint32_t)(image_count < UINT32_MAX ? image_count : UINT32_MAX);
    uint32_t clip_n = (uint32_t)(clip_count < UINT32_MAX ? clip_count : UINT32_MAX);
    float side_w = (float)sidebar_w_milli / 256.0f;
    if (side_w != s->side_w && on_main) {
        s->side_w = side_w;
        if (s->metal_view) layout_backdrop(s, s->metal_view.frame.size);
    }

    bool ov_toggled = false;
    if (!offscreen_only && !s->headless) {
        if (on_main) {
            @autoreleasepool {
                bool has_sib = shell_has_sibling_above_metal(s);
                bool want_ov = has_sib && (shell_overlay_has_hits(s)
                    || frame_has_overlay(quads, qn, tris, tn, icons, ic_n, runs, rn, strokes, sn, images, img_n));
                ov_toggled = sync_overlay_metal_view(s, want_ov);
                if (ov_toggled && want_ov && s->window && s->overlay_metal_view
                    && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT) {
                    [s->window invalidateCursorRectsForView:s->overlay_metal_view];
                }
            }
        } else {
            s->sync_next_present = true;
        }
    }

    const bool trace_on = __builtin_expect(s->metal_trace, 0);
    bool programmatic_sync = false;
    bool sync_tx = false;
    bool modal_cb = false;
    uint32_t sync_reason = 0u;
    if (!offscreen_only && on_main) {
        bool pre_show_sync = !s->headless && !ui_shell_core_is_visible(&s->core);
        bool appkit_resize_tx = s->in_live_resize || s->in_set_frame_size;
        bool next_sync = s->sync_next_present;
        // on_icon_ready suppresses post_wakeup_event() during in_appkit_send, so modal live callbacks
        // suppress cold-glyph deferral without forcing a sync CATransaction.
        modal_cb = tl_live_poll.in_appkit_send && tl_live_poll.in_callback;
        bool want_sync = next_sync || pre_show_sync || caller_sync_tx || ov_toggled;
        programmatic_sync = !appkit_resize_tx && want_sync;
        sync_tx = appkit_resize_tx || want_sync;
        if (trace_on && sync_tx) {
            sync_reason = (appkit_resize_tx ? 1u : 0u) | (next_sync ? 2u : 0u) |
                          (pre_show_sync ? 4u : 0u) | (caller_sync_tx ? 8u : 0u) |
                          (ov_toggled ? 16u : 0u);
        }
        s->sync_next_present = false;
    }

    uint32_t frame_flags = (sync_tx ? UI_METAL_FRAME_SYNC : 0u) |
                           (offscreen_only ? UI_METAL_FRAME_OFFSCREEN : 0u) |
                           (modal_cb ? UI_METAL_FRAME_NO_GLYPH_BUDGET : 0u);
#ifdef UI_METAL_TEST
    tl_test_last_present_flags = frame_flags;
    tl_test_last_present_sync_tx = sync_tx;
    tl_test_present_seq++;
#endif
    uint64_t mus = ui_metal_render_frame(
        s->metal,
        quads, qn,
        tris, tn,
        icons, ic_n,
        runs, rn,
        text_bytes, text_len,
        strokes, sn,
        images, img_n,
        clips, clip_n,
        side_w,
        frame_flags
    );

    uint64_t sync_flush_ns = 0uLL;
    bool sync_flushed = false;
    if (!offscreen_only && !s->headless && on_main) {
        @autoreleasepool {
            if (programmatic_sync) {
                uint64_t ft0 = trace_on ? shell_now_ns(s) : 0uLL;
                // Flush the implicit CATransaction containing both the programmatic window/layer
                // resize (disableActions = YES) and the presentsWithTransaction Metal drawable so
                // WindowServer composites both atomically on the exact same vsync.
                [CATransaction flush];
                if (trace_on) {
                    uint64_t ft1 = shell_now_ns(s);
                    sync_flush_ns = ft1 >= ft0 ? (ft1 - ft0) : 0uLL;
                }
                sync_flushed = true;
            }
            if (s->shadow_dirty && !any_active && !s->in_live_resize && s->window) {
                s->shadow_dirty = false;
                [s->window invalidateShadow];
            }
        }
    }
    if (trace_on && sync_tx) {
        ui_metal_trace_sync_tx(s->metal, sync_reason, sync_flushed, sync_flush_ns);
    }

    if (s->headless) {
        s->last_quads = qn;
        s->last_tris = tn;
        s->last_icons = ic_n;
        s->last_runs = rn;
        s->last_strokes = sn;
        s->last_images = img_n;
        if (kind_bits == 2uLL) s->paint_n++;
        if (kind_bits == 4uLL) s->relayout_n++;
        if (kind_bits == 6uLL) s->rebuild_n++;
        if (s->metal_n < BENCH_MAX) s->metal_us[s->metal_n++] = mus;
    }
    return mus;
}

uint64_t blood_ui_toggle_fullscreen(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->window || s->is_panel) return 0;
    @autoreleasepool {
        [s->window toggleFullScreen:nil];
    }
    return 1;
}

static uint64_t unregister_hotkey_shell(MacShell *s, uint32_t id) {
    int i = hotkey_slot(s, id);
    if (i < 0) return 0;
    if (s->hotkeys[i].ref) UnregisterEventHotKey(s->hotkeys[i].ref);
    s->hotkeys[i] = (HotkeySlot){ 0 };
    return 1;
}

uint64_t blood_ui_unregister_hotkey(uint64_t host, uint64_t id) {
    BORROW_SHELL(s, host);
    if (!s || id > UINT32_MAX) return 0;
    return unregister_hotkey_shell(s, (uint32_t)id);
}

uint64_t blood_ui_register_hotkey(uint64_t host, uint64_t id, uint64_t key_code, uint64_t mods) {
    BORROW_SHELL(s, host);
    if (!s || id > UINT32_MAX || key_code > UINT32_MAX) return 0;
    (void)unregister_hotkey_shell(s, (uint32_t)id);
    int free_i = -1;
    for (int i = 0; i < MAX_HOTKEYS && free_i < 0; i++) if (!s->hotkeys[i].used) free_i = i;
    if (free_i < 0) return 0;
    EventHotKeyRef ref = NULL;
    if (!s->headless) {
        if (!s->hotkey_handler) {
            EventTypeSpec spec = { .eventClass = kEventClassKeyboard, .eventKind = kEventHotKeyPressed };
            if (InstallApplicationEventHandler(on_hotkey, 1, &spec, s, &s->hotkey_handler) != noErr) return 0;
        }
        UInt32 carbon = 0;
        if (mods & UI_MOD_CMD) carbon |= cmdKey;
        if (mods & UI_MOD_SHIFT) carbon |= shiftKey;
        if (mods & UI_MOD_OPT) carbon |= optionKey;
        if (mods & UI_MOD_CTRL) carbon |= controlKey;
        OSType sig = (OSType)atomic_load_explicit(&s->hotkey_sig, memory_order_acquire);
        EventHotKeyID hk = { .signature = sig, .id = (UInt32)id };
        if (RegisterEventHotKey((UInt32)key_code, carbon, hk, GetApplicationEventTarget(), 0, &ref) != noErr || !ref) return 0;
    }
    s->hotkeys[free_i] = (HotkeySlot){ .used = true, .id = (uint32_t)id, .ref = ref };
    return 1;
}

uint64_t blood_ui_font(uint64_t host, uint64_t face, const uint8_t *spec, uint64_t spec_len, uint64_t weight) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || face > 255u) return 0;
    bool ok;
    @autoreleasepool {
        ok = ui_metal_register_face(s->metal, (uint32_t)face, spec, spec_len, (uint32_t)(weight > 3u ? 3u : weight));
    }
    return ok ? 1u : 0u;
}

uint64_t blood_ui_image(uint64_t host, uint64_t image, const uint8_t *rgba, uint64_t rgba_len, uint64_t w, uint64_t h) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || image > UINT32_MAX || w > UINT32_MAX || h > UINT32_MAX) return 0;
    uint32_t got;
    @autoreleasepool {
        got = ui_metal_upload_image(s->metal, (uint32_t)image, rgba, rgba_len, (uint32_t)w, (uint32_t)h);
    }
    return got;
}

uint64_t blood_ui_image_release(uint64_t host, uint64_t image) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || image == 0 || image > UINT32_MAX) return 0;
    ui_metal_release_image(s->metal, (uint32_t)image);
    return 1;
}

uint64_t blood_ui_set_glass(uint64_t host, const GlassKnobs *knobs, uint64_t count) {
    BORROW_SHELL(s, host);
    if (!s || !knobs || count < 1) return 0;
    s->glass = knobs[0];
    if (s->headless) return 1;
    @autoreleasepool {
        apply_glass(s);
    }
    return 1;
}

uint64_t blood_mac_set_external_texture(uint64_t host, uint64_t slot, uint64_t kind, uint64_t object, uint64_t flags) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || slot == 0 || slot > UI_MAX_EXTERNAL || kind > UINT32_MAX || flags > UINT32_MAX || object == 0) return 0;
    bool ok;
    @autoreleasepool {
        ok = ui_metal_set_external(s->metal, (uint32_t)slot, (uint32_t)kind, (void *)(uintptr_t)object, (uint32_t)flags);
    }
    return ok ? 1u : 0u;
}

uint64_t blood_ui_upload_external_pixels(uint64_t host, uint64_t slot, const uint8_t *pixels, uint64_t pixels_len, uint64_t w, uint64_t h, uint64_t row_bytes, uint64_t order) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || slot == 0 || slot > UI_MAX_EXTERNAL || w > UINT32_MAX || h > UINT32_MAX || order > UINT32_MAX) return 0;
    bool ok;
    @autoreleasepool {
        ok = ui_metal_upload_external(s->metal, (uint32_t)slot, pixels, pixels_len, (uint32_t)w, (uint32_t)h, row_bytes, (uint32_t)order);
    }
    return ok ? 1u : 0u;
}

uint64_t blood_ui_clear_external_texture(uint64_t host, uint64_t slot) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || slot == 0 || slot > UI_MAX_EXTERNAL) return 0;
    return ui_metal_clear_external(s->metal, (uint32_t)slot) ? 1u : 0u;
}

uint64_t blood_ui_field_offsets(uint64_t host, const uint8_t *text, uint64_t len, float size,
                                uint64_t face, const uint64_t *bytes, uint64_t count,
                                float *out, uint64_t cap) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0;
    @autoreleasepool {
        return ui_metal_field_offsets(s->metal, text, len, size, face, bytes, count, out, cap);
    }
}

// Takes ownership of text (NULL to clear). Caller holds s->mu, or s has no other user left.
static void set_headless_clip_locked(MacShell *s, uint8_t *text, uint64_t len) {
    free(s->headless_clip);
    s->headless_clip = text;
    s->headless_clip_len = len;
}

uint64_t blood_ui_clipboard_read(uint64_t host, uint8_t *out, uint64_t cap) {
    BORROW_SHELL(s, host);
    if (!s) return 0;
    if (s->headless) {
        pthread_mutex_lock(&s->mu);
        uint64_t n = s->headless_clip_len;
        if (out && cap) {
            if (n > cap) n = 0uLL;
            if (n) memcpy(out, s->headless_clip, (size_t)n);
        }
        pthread_mutex_unlock(&s->mu);
        return n;
    }
    if (!s->window) return 0;
    @autoreleasepool {
        NSString *str = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        NSUInteger n = [str lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (!cap || !out) return n;
        if (!n || n > cap) return 0;
        return [str getBytes:out maxLength:cap usedLength:NULL encoding:NSUTF8StringEncoding
                     options:0 range:NSMakeRange(0, str.length) remainingRange:NULL] ? n : 0;
    }
}

uint64_t blood_ui_clipboard_write(uint64_t host, const uint8_t *text, uint64_t len) {
    BORROW_SHELL(s, host);
    if (!s || (len > 0uLL && !text)) return 0;
    if (s->headless) {
        // Headless windows never touch the user's pasteboard, so parallel runs stay isolated.
        if (len > UI_HEADLESS_CLIP_MAX) return 0;
        uint8_t *copy = len ? (uint8_t *)malloc((size_t)len) : NULL;
        if (len && !copy) return 0;
        if (copy) memcpy(copy, text, (size_t)len);
        pthread_mutex_lock(&s->mu);
        set_headless_clip_locked(s, copy, len);
        pthread_mutex_unlock(&s->mu);
        return 1;
    }
    if (!s->window) return 0;
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        if (len == 0uLL) {
            [pb clearContents];
            return 1;
        }
        NSString *str = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!str) return 0;
        [pb clearContents];
        return [pb setString:str forType:NSPasteboardTypeString] ? 1 : 0;
    }
}

float blood_ui_measure_text(
    uint64_t host,
    const uint8_t *text, uint64_t text_len,
    float size_pt,
    uint64_t weight,
    const uint8_t *family, uint64_t family_len
) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || weight > UINT32_MAX) return 0.0f;
    float w = 0.0f;
    if (!family_len && ui_metal_measure_text_cached(s->metal, text, text_len, size_pt, (uint32_t)weight, &w)) return w;
    @autoreleasepool {
        w = ui_metal_measure_text(s->metal, text, text_len, size_pt, (uint32_t)weight, family, family_len);
    }
    return w;
}

uint64_t blood_ui_wrap_text(
    uint64_t host,
    const uint8_t *text, uint64_t text_len,
    float size_pt,
    uint64_t face,
    float width,
    uint64_t limit,
    WrappedSpan *lines, uint64_t cap,
    float *widest, uint64_t widest_cap
) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0;
    @autoreleasepool {
        return ui_metal_wrap_text(s->metal, text, text_len, size_pt, face, width, limit, lines, cap, widest, widest_cap);
    }
}

uint64_t blood_ui_font_metrics(uint64_t host, float size_pt, uint64_t face, float *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || !out || out_cap < 4u || face > UINT32_MAX) return 0;
    float m[4] = { 0 };
    if (!ui_metal_font_metrics(s->metal, size_pt, (uint32_t)face, m)) return 0;
    memcpy(out, m, sizeof m);
    return 4;
}

uint64_t blood_ui_haptic(uint64_t host, uint64_t kind) {
    BORROW_SHELL(s, host);
    if (!s || kind > UI_HAPTIC_GENERIC) return 0;
    if (s->headless) return 1;
    @autoreleasepool {
        NSHapticFeedbackPattern pat = NSHapticFeedbackPatternAlignment;
        if (kind == UI_HAPTIC_LEVEL_CHANGE) pat = NSHapticFeedbackPatternLevelChange;
        else if (kind == UI_HAPTIC_GENERIC) pat = NSHapticFeedbackPatternGeneric;
        [[NSHapticFeedbackManager defaultPerformer] performFeedbackPattern:pat performanceTime:NSHapticFeedbackPerformanceTimeNow];
    }
    return 1;
}

uint64_t blood_ui_set_screen_share_private(uint64_t host, uint64_t hidden) {
    BORROW_SHELL(s, host);
    if (!s || hidden > 1u) return 0;
    s->screen_share_private = hidden != 0;
    if (s->headless || !s->window) return 1;
    @autoreleasepool {
        [s->window setSharingType:s->screen_share_private ? NSWindowSharingNone : NSWindowSharingReadOnly];
    }
    return 1;
}

uint64_t blood_ui_set_dock_icon_visible(uint64_t host, uint64_t visible) {
    BORROW_SHELL(s, host);
    if (!s || visible > 1u) return 0;
    s->dock_icon_visible = visible != 0;
    if (s->headless) return 1;
    bool ok = false;
    @autoreleasepool {
        NSApplicationActivationPolicy policy = s->dock_icon_visible
            ? NSApplicationActivationPolicyRegular
            : NSApplicationActivationPolicyAccessory;
        s->changing_policy = true;
        ok = [NSApp setActivationPolicy:policy];
        s->changing_policy = false;
    }
    return ok ? 1u : 0u;
}

uint64_t blood_ui_evict_icon(uint64_t host, const uint8_t *key, uint64_t key_len) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0;
    uint64_t n = 0;
    @autoreleasepool {
        n = ui_metal_evict_icon(s->metal, key, key_len);
    }
    return n;
}

uint64_t blood_ui_screenshot(uint64_t host, const uint8_t *path, uint64_t path_len) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || !path || path_len == 0 || path_len >= 4096u) return 0;
    if (memchr(path, 0, (size_t)path_len) != NULL) return 0;
    char cpath[4096];
    memcpy(cpath, path, (size_t)path_len);
    cpath[path_len] = '\0';
    bool ok = false;
    @autoreleasepool {
        ok = ui_metal_screenshot(s->metal, cpath);
    }
    return ok ? 1u : 0u;
}

uint64_t blood_ui_read_pixels(uint64_t host, uint8_t *dst, uint64_t dst_cap) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0uLL;
    return ui_metal_read_pixels(s->metal, dst, dst_cap);
}

static void fill_display_metrics(NSScreen *scr, UiDisplayMetrics *out) {
    memset(out, 0, sizeof(*out));
    if (!scr) return;
    NSRect fr = scr.frame;
    NSRect vf = scr.visibleFrame;
    out->frame = (blood_f32x4){ (float)fr.origin.x, (float)fr.origin.y, (float)fr.size.width, (float)fr.size.height };
    out->visible = (blood_f32x4){ (float)vf.origin.x, (float)vf.origin.y, (float)vf.size.width, (float)vf.size.height };
    float sc = (float)scr.backingScaleFactor;
    out->scale = sc > 0.0f ? sc : 1.0f;
    uint32_t flags = 0u;
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count > 0 && screens[0] == scr) flags |= UI_DISPLAY_IS_PRIMARY;
    if (@available(macOS 12.0, *)) {
        NSEdgeInsets si = scr.safeAreaInsets;
        out->safe_insets = (blood_f32x4){ (float)si.left, (float)si.top, (float)si.right, (float)si.bottom };
        out->aux_top_left_w = (float)scr.auxiliaryTopLeftArea.size.width;
        out->aux_top_right_w = (float)scr.auxiliaryTopRightArea.size.width;
        if (si.top > 0.0) flags |= UI_DISPLAY_HAS_NOTCH;
    }
    out->flags = flags;
}

uint64_t blood_ui_display_at_pointer(uint64_t host, UiDisplayMetrics *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap < 1u || s->headless) return 0u;
    @autoreleasepool {
        NSPoint mouse = [NSEvent mouseLocation];
        NSScreen *target = nil;
        NSArray<NSScreen *> *screens = [NSScreen screens];
        for (NSScreen *scr in screens) {
            if (NSPointInRect(mouse, scr.frame)) {
                target = scr;
                break;
            }
        }
        if (!target) target = s->window ? s->window.screen : nil;
        if (!target) target = [NSScreen mainScreen] ?: screens.firstObject;
        if (!target) return 0u;
        fill_display_metrics(target, out);
    }
    return 1u;
}

uint64_t blood_ui_window_display(uint64_t host, UiDisplayMetrics *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap < 1u || s->headless || !s->window) return 0u;
    @autoreleasepool {
        NSScreen *target = s->window.screen ?: [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
        if (!target) return 0u;
        fill_display_metrics(target, out);
        // The scale this window renders and rounds text at. A window on no screen keeps its own,
        // whichever screen stands in for it here.
        if (s->scale > 0.0f) out->scale = s->scale;
    }
    return 1u;
}

uint64_t blood_ui_panel_has_key_focus(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->is_panel || !ui_shell_core_is_visible(&s->core) || s->changing_policy) return 1u;
    bool focused = true;
    @autoreleasepool {
        if (s->window && s->window.isVisible) {
            focused = s->activating
                ? (NSApp.isActive && (s->window.isKeyWindow || NSApp.keyWindow != nil))
                : (s->window.isKeyWindow || (NSApp.isActive && NSApp.keyWindow != nil));
        }
    }
    return focused ? 1u : 0u;
}

uint64_t blood_ui_panel_origin(uint64_t host, float *xy_out, uint64_t xy_cap) {
    BORROW_SHELL(s, host);
    if (!s || !xy_out || xy_cap < 2u) return 0u;
    if (!s->headless && s->window) {
        @autoreleasepool {
            NSRect f = s->window.frame;
            xy_out[0] = (float)f.origin.x;
            xy_out[1] = (float)f.origin.y;
        }
        return 1u;
    }
    if (s->has_origin) {
        xy_out[0] = s->win_x;
        xy_out[1] = s->win_y;
        return 1u;
    }
    return 0u;
}

static bool mac_frame_intersects_visible_screens(NSRect want, const NSRect *visible_frames, size_t count) {
    if (!visible_frames || count == 0u) return false;
    CGFloat min_w = want.size.width < 32.0 ? want.size.width : 32.0;
    CGFloat min_h = want.size.height < 24.0 ? want.size.height : 24.0;
    if (!(min_w > 0.0 && min_h > 0.0)) return false;
    for (size_t i = 0u; i < count; i++) {
        NSRect inter = NSIntersectionRect(want, visible_frames[i]);
        if (inter.size.width >= min_w && inter.size.height >= min_h) {
            return true;
        }
    }
    return false;
}

static bool mac_frame_on_any_screen(NSRect want) {
    for (NSScreen *scr in [NSScreen screens]) {
        NSRect vf = scr.visibleFrame;
        if (mac_frame_intersects_visible_screens(want, &vf, 1u)) {
            return true;
        }
    }
    return false;
}

uint64_t blood_ui_set_panel_origin(uint64_t host, float x, float y) {
    BORROW_SHELL(s, host);
    if (!s || !isfinite(x) || !isfinite(y)) return 0u;
    if (s->headless || !s->window) {
        s->has_origin = true;
        s->win_x = x;
        s->win_y = y;
        return 1u;
    }
    bool moved = false;
    @autoreleasepool {
        NSRect cur = s->window.frame;
        NSRect want = NSMakeRect((CGFloat)x, (CGFloat)y, cur.size.width, cur.size.height);
        if (mac_frame_on_any_screen(want)) {
            [s->window setFrameOrigin:NSMakePoint((CGFloat)x, (CGFloat)y)];
            NSPoint actual = s->window.frame.origin;
            s->has_origin = true;
            s->win_x = (float)actual.x;
            s->win_y = (float)actual.y;
            moved = true;
        }
    }
    return moved ? 1u : 0u;
}

static float clamp_min_dim_pt(float v) {
    if (!(v > 0.0f)) return 0.0f;
    return v > 16384.0f ? 16384.0f : v;
}

static void apply_min_size(MacShell *s) {
    if (!s || s->headless || !s->window) return;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    CGFloat mw = s->min_w_pt > 0.0f ? round((CGFloat)s->min_w_pt * (CGFloat)ui_sc) : 0.0;
    CGFloat mh = s->min_h_pt > 0.0f ? round((CGFloat)s->min_h_pt * (CGFloat)ui_sc) : 0.0;
    [s->window setContentMinSize:NSMakeSize(mw, mh)];
    NSRect cur_content = [s->window contentRectForFrameRect:s->window.frame];
    CGFloat target_w = cur_content.size.width < mw ? mw : cur_content.size.width;
    CGFloat target_h = cur_content.size.height < mh ? mh : cur_content.size.height;
    if (target_w > cur_content.size.width + 0.5 || target_h > cur_content.size.height + 0.5) {
        NSRect cur_frame = s->window.frame;
        NSRect next_frame = [s->window frameRectForContentRect:NSMakeRect(cur_frame.origin.x, cur_frame.origin.y, target_w, target_h)];
        next_frame.origin.x = cur_frame.origin.x;
        next_frame.origin.y = (cur_frame.origin.y + cur_frame.size.height) - next_frame.size.height;
        if (s->has_origin) s->win_y = (float)next_frame.origin.y;
        [CATransaction setDisableActions:YES];
        s->resizing_programmatic = true;
        s->sync_next_present = true;
        s->shadow_dirty = true;
        [s->window setFrame:next_frame display:NO];
        s->resizing_programmatic = false;
        s->w_pt = (uint32_t)lround(target_w / (double)ui_sc);
        s->h_pt = (uint32_t)lround(target_h / (double)ui_sc);
        NSSize msz = s->metal_view ? s->metal_view.bounds.size : NSZeroSize;
        bool use_bounds = !s->is_panel && msz.width >= 10.0 && msz.height >= 10.0;
        float ev_w = use_bounds ? ((float)msz.width / ui_sc) : ((float)target_w / ui_sc);
        float ev_h = use_bounds ? ((float)msz.height / ui_sc) : ((float)target_h / ui_sc);
        if (s->is_panel) { ev_w = (float)s->w_pt; ev_h = (float)s->h_pt; }
        shell_record_ev_size(s, (int32_t)roundf(ev_w * 16.0f), (int32_t)roundf(ev_h * 16.0f));
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
        if (s->metal_view) layout_backdrop(s, s->metal_view.bounds.size);
        sync_metal_scale(s);
        apply_glass(s);
    }
}

uint64_t blood_ui_set_min_size(uint64_t host, float min_w_pt, float min_h_pt) {
    BORROW_SHELL(s, host);
    if (!s || !isfinite(min_w_pt) || !isfinite(min_h_pt)) return 0u;
    s->min_w_pt = clamp_min_dim_pt(min_w_pt);
    s->min_h_pt = clamp_min_dim_pt(min_h_pt);
    if (s->headless) {
        uint32_t min_w_u = s->min_w_pt > 0.0f ? (uint32_t)ceilf(s->min_w_pt) : 0u;
        uint32_t min_h_u = s->min_h_pt > 0.0f ? (uint32_t)ceilf(s->min_h_pt) : 0u;
        if (min_w_u > s->w_pt || min_h_u > s->h_pt) {
            if (min_w_u > s->w_pt) s->w_pt = min_w_u;
            if (min_h_u > s->h_pt) s->h_pt = min_h_u;
            float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
            if (s->metal) ui_metal_resize(s->metal, s->w_pt, s->h_pt, s->scale * ui_sc);
            shell_record_ev_size(s, (int32_t)(s->w_pt * 16u), (int32_t)(s->h_pt * 16u));
        }
        return 1u;
    }
    if (!s->window) return 1u;
    @autoreleasepool {
        apply_min_size(s);
    }
    return 1u;
}

static void apply_cursor_invalidation(uint64_t host) {
    NSWindow *win = nil;
    NSView *mv = nil;
    NSView *ov = nil;
    bool wake = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return;
        uint32_t kind = atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
        if (kind == UI_CURSOR_DEFAULT) {
            pthread_mutex_lock(&s->a11y_mu);
            if (s->a11y) ui_mac_a11y_sync_cursor_rects(s->a11y);
            pthread_mutex_unlock(&s->a11y_mu);
        }
        win = s->window;
        mv = s->metal_view;
        if (s->overlay_metal_view && !s->overlay_metal_view.isHidden) ov = s->overlay_metal_view;
        wake = !s->headless && win != nil;
    }
    if (win) {
        if (mv) [win invalidateCursorRectsForView:mv];
        if (ov) [win invalidateCursorRectsForView:ov];
    }
    if (wake) post_wakeup_event();
}

uint64_t blood_ui_set_cursor(uint64_t host, uint32_t kind) {
    if (kind > UI_CURSOR_MAX) return 0u;
    bool has_win = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return 0u;
        pthread_mutex_lock(&s->mu);
        uint32_t prev = atomic_load_explicit(&s->cursor_kind, memory_order_relaxed);
        bool changed = (prev != kind);
        if (changed) {
            atomic_store_explicit(&s->cursor_kind, kind, memory_order_release);
            if (s->a11y) ui_mac_a11y_set_cursor_override(s->a11y, kind != UI_CURSOR_DEFAULT);
        }
        pthread_mutex_unlock(&s->mu);
        if (!changed) return 1u;
        has_win = (s->window != nil && s->metal_view != nil);
    }
    if (!has_win) return 1u;
    @autoreleasepool {
        if ([NSThread isMainThread]) {
            apply_cursor_invalidation(host);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    apply_cursor_invalidation(host);
                }
            });
        }
    }
    return 1u;
}

static void apply_overlay_cursor_invalidation(uint64_t host) {
    NSWindow *win = nil;
    NSView *ov = nil;
    bool wake = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return;
        if (atomic_load_explicit(&s->cursor_kind, memory_order_acquire) == UI_CURSOR_DEFAULT) return;
        win = s->window;
        if (s->overlay_metal_view && !s->overlay_metal_view.isHidden) ov = s->overlay_metal_view;
        wake = !s->headless && win != nil && ov != nil;
    }
    if (win && ov) [win invalidateCursorRectsForView:ov];
    if (wake) post_wakeup_event();
}

uint64_t blood_ui_set_overlay_hits(uint64_t host, const ClipRect *rects, uint64_t rects_len, uint64_t blocking_len) {
    if (blocking_len > rects_len) return 0uLL;
    if (rects_len > (uint64_t)UI_OVERLAY_HIT_CAP || (rects_len > 0uLL && !rects)) return 0uLL;
    UiOverlayRect stack[UI_OVERLAY_INLINE_CAP];
    UiOverlayRect *tmp = (rects_len <= (uint64_t)UI_OVERLAY_INLINE_CAP)
        ? stack
        : (UiOverlayRect *)malloc((size_t)rects_len * sizeof(UiOverlayRect));
    if (!tmp) return 0uLL;
    uint32_t valid_n = 0u;
    uint32_t valid_blocking_n = 0u;
    for (uint64_t i = 0uLL; i < rects_len; i++) {
        float x = rects[i].rect[0];
        float y = rects[i].rect[1];
        float w = rects[i].rect[2];
        float h = rects[i].rect[3];
        if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) || !(w > 0.0f) || !(h > 0.0f)) continue;
        tmp[valid_n++] = (UiOverlayRect){ .x = x, .y = y, .w = w, .h = h };
        if (i < blocking_len) valid_blocking_n++;
    }
    UiOverlayRect *old_heap = NULL;
    bool need_inv = false;
    bool ok = false;
    {
        BORROW_SHELL(s, host);
        if (s) {
            ok = true;
            pthread_mutex_lock(&s->mu);
            bool was_explicit = s->overlay_hits_explicit;
            bool rects_same = (s->overlay_hits_len == valid_n);
            if (rects_same && valid_n > 0u) {
                const UiOverlayRect *cur = shell_overlay_rects_locked(s);
                for (uint32_t i = 0u; i < valid_n; i++) {
                    if (cur[i].x != tmp[i].x || cur[i].y != tmp[i].y
                        || cur[i].w != tmp[i].w || cur[i].h != tmp[i].h) {
                        rects_same = false;
                        break;
                    }
                }
            }
            bool blocking_same = (s->overlay_hits_blocking == valid_blocking_n);
            if (!was_explicit || !rects_same || !blocking_same) {
                if (!rects_same) {
                    if (valid_n <= UI_OVERLAY_INLINE_CAP) {
                        if (valid_n > 0u) memcpy(s->overlay_hits_inline, tmp, (size_t)valid_n * sizeof(UiOverlayRect));
                        old_heap = s->overlay_hits_heap;
                        s->overlay_hits_heap = NULL;
                    } else {
                        old_heap = s->overlay_hits_heap;
                        s->overlay_hits_heap = tmp;
                        tmp = NULL;
                    }
                    s->overlay_hits_len = valid_n;
                }
                s->overlay_hits_explicit = true;
                s->overlay_hits_blocking = valid_blocking_n;
                need_inv = (!was_explicit || !rects_same)
                    && s->window != nil
                    && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT;
            }
            pthread_mutex_unlock(&s->mu);
        }
    }
    free(old_heap);
    if (tmp && tmp != stack) free(tmp);
    if (!ok) return 0uLL;
    if (need_inv) {
        @autoreleasepool {
            if ([NSThread isMainThread]) {
                apply_overlay_cursor_invalidation(host);
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    @autoreleasepool {
                        apply_overlay_cursor_invalidation(host);
                    }
                });
            }
        }
    }
    return 1uLL;
}

uint64_t blood_ui_set_ui_scale(uint64_t host, uint64_t scale_milli) {
    BORROW_SHELL(s, host);
    if (!s || scale_milli == 0uLL) return 0u;
    if (scale_milli < 750uLL) scale_milli = 750uLL;
    // Panels resize to their logical content. Document windows zoom in place.
    if (s->is_panel) {
        if (scale_milli > 1600uLL) scale_milli = 1600uLL;
    } else if (scale_milli > 2000uLL) scale_milli = 2000uLL;
    float next_ui = (float)scale_milli / 1000.0f;
    if (fabsf(next_ui - s->ui_scale) < 0.0005f) return 1u;
    s->ui_scale = next_ui;
    pthread_mutex_lock(&s->a11y_mu);
    if (s->a11y) ui_mac_a11y_set_ui_scale(s->a11y, next_ui);
    pthread_mutex_unlock(&s->a11y_mu);
    if (s->headless) {
        if (s->metal) ui_metal_resize(s->metal, s->w_pt, s->h_pt, s->scale * s->ui_scale);
        return 1u;
    }
    if (!s->window) return 1u;
    @autoreleasepool {
        if (!s->is_panel && s->metal_view) {
            // Reuse the live resize path for logical bounds, hit testing and
            // Metal scale. The physical frame and minimum stay in screen points.
            [s->metal_view setFrameSize:s->metal_view.frame.size];
            if (s->overlay_metal_view && !s->overlay_metal_view.isHidden
                && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT) {
                [s->window invalidateCursorRectsForView:s->overlay_metal_view];
            }
            apply_glass(s);
            return 1u;
        }
        if (s->min_w_pt > 0.0f || s->min_h_pt > 0.0f) {
            CGFloat mw = s->min_w_pt > 0.0f ? round((CGFloat)s->min_w_pt * (CGFloat)s->ui_scale) : 0.0;
            CGFloat mh = s->min_h_pt > 0.0f ? round((CGFloat)s->min_h_pt * (CGFloat)s->ui_scale) : 0.0;
            [s->window setContentMinSize:NSMakeSize(mw, mh)];
        }
        NSRect old_f = s->window.frame;
        CGFloat phys_w = round((CGFloat)s->w_pt * (CGFloat)s->ui_scale);
        CGFloat phys_h = round((CGFloat)s->h_pt * (CGFloat)s->ui_scale);
        if (phys_w < 16.0) phys_w = 16.0;
        if (phys_h < 16.0) phys_h = 16.0;
        CGFloat top_y = old_f.origin.y + old_f.size.height;
        CGFloat next_x = round(old_f.origin.x + (old_f.size.width - phys_w) * 0.5);
        if (s->is_panel && !s->has_origin) {
            NSPoint mouse = [NSEvent mouseLocation];
            NSScreen *target = s->window.screen ?: [NSScreen mainScreen];
            for (NSScreen *scr in [NSScreen screens]) {
                if (NSPointInRect(mouse, scr.frame)) {
                    target = scr;
                    break;
                }
            }
            if (target) {
                NSRect vf = target.visibleFrame;
                next_x = vf.origin.x + round((vf.size.width - phys_w) * 0.5);
                if (top_y > vf.origin.y + vf.size.height) {
                    top_y = vf.origin.y + vf.size.height;
                }
            }
        }
        CGFloat next_y = top_y - phys_h;
        if (s->has_origin) {
            s->win_x = (float)next_x;
            s->win_y = (float)next_y;
        }
        // Keep the resize inside the thread's open implicit CATransaction (no premature commit)
        // so the following sync_next_present Metal drawable commits atomically on one vsync.
        [CATransaction setDisableActions:YES];
        s->resizing_programmatic = true;
        s->sync_next_present = true;
        s->shadow_dirty = true;
        [s->window setFrame:NSMakeRect(next_x, next_y, phys_w, phys_h) display:NO];
        s->resizing_programmatic = false;
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
        if (s->metal_view) layout_backdrop(s, s->metal_view.bounds.size);
        sync_metal_scale(s);
        if (s->overlay_metal_view && !s->overlay_metal_view.isHidden
            && atomic_load_explicit(&s->cursor_kind, memory_order_acquire) != UI_CURSOR_DEFAULT) {
            [s->window invalidateCursorRectsForView:s->overlay_metal_view];
        }
        apply_glass(s);
    }
    return 1u;
}

float blood_ui_ui_scale(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->ui_scale <= 0.0f) return 1.0f;
    return s->ui_scale;
}

void blood_ui_set_logical_size(uint64_t host, uint32_t w_pt, uint32_t h_pt) {
    BORROW_SHELL(s, host);
    if (!s || w_pt < 10u || h_pt < 10u) return;
    uint32_t min_w_u = s->min_w_pt > 0.0f ? (uint32_t)ceilf(s->min_w_pt) : 0u;
    uint32_t min_h_u = s->min_h_pt > 0.0f ? (uint32_t)ceilf(s->min_h_pt) : 0u;
    if (w_pt < min_w_u) w_pt = min_w_u;
    if (h_pt < min_h_u) h_pt = min_h_u;
    if (w_pt > 16384u) w_pt = 16384u;
    if (h_pt > 16384u) h_pt = 16384u;
    float ui_sc = s->ui_scale > 0.0f ? s->ui_scale : 1.0f;
    if (s->w_pt != w_pt || s->h_pt != h_pt) {
        s->w_pt = w_pt;
        s->h_pt = h_pt;
        shell_record_ev_size(s, (int32_t)lroundf((float)s->w_pt * 16.0f), (int32_t)lroundf((float)s->h_pt * 16.0f));
        s->sync_next_present = true;
        s->shadow_dirty = true;
    }
    if (s->headless) {
        if (s->metal) ui_metal_resize(s->metal, s->w_pt, s->h_pt, s->scale * ui_sc);
        return;
    }
    if (!s->window) return;
    @autoreleasepool {
        NSRect old_f = s->window.frame;
        CGFloat phys_w = round((CGFloat)s->w_pt * (CGFloat)ui_sc);
        CGFloat phys_h = round((CGFloat)s->h_pt * (CGFloat)ui_sc);
        if (phys_w < 16.0) phys_w = 16.0;
        if (phys_h < 16.0) phys_h = 16.0;
        if (fabs(old_f.size.width - phys_w) < 0.5 && fabs(old_f.size.height - phys_h) < 0.5) {
            return;
        }
        CGFloat top_y = old_f.origin.y + old_f.size.height;
        CGFloat next_y = top_y - phys_h;
        if (s->has_origin) s->win_y = (float)next_y;
        // Keep the resize inside the thread's open implicit CATransaction (no premature commit)
        // so the following sync_next_present Metal drawable commits atomically on one vsync.
        [CATransaction setDisableActions:YES];
        s->resizing_programmatic = true;
        s->sync_next_present = true;
        s->shadow_dirty = true;
        [s->window setFrame:NSMakeRect(old_f.origin.x, next_y, phys_w, phys_h) display:NO];
        s->resizing_programmatic = false;
        float bs = (float)s->window.backingScaleFactor;
        if (bs >= 1.0f) s->scale = bs;
        if (s->metal_view) layout_backdrop(s, s->metal_view.bounds.size);
        sync_metal_scale(s);
    }
}

uint64_t blood_ui_reload_shaders(uint64_t host, const uint8_t *msl_src, uint64_t msl_len) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || !msl_src || msl_len == 0) return 0u;
    bool ok = false;
    @autoreleasepool {
        ok = ui_metal_reload_shaders_async(s->metal, msl_src, msl_len);
    }
    return ok ? 1u : 0u;
}

uint64_t blood_ui_shader_reload_status(uint64_t host, uint8_t *msg_out, uint64_t msg_cap) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0u;
    return ui_metal_shader_reload_status(s->metal, msg_out, msg_cap);
}

int32_t blood_ui_launch_prev_pid(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless) return 0;
    return s->launch_prev_pid;
}

uint64_t blood_ui_hide_to_app(uint64_t host, int32_t target_pid) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    ui_shell_core_set_visible(&s->core, false);
    if (s->headless || !s->window) return 1u;
    @autoreleasepool {
        shell_clear_pointer_latch(s);
        set_display_link_active(s, false);
        [s->window orderOut:nil];
        NSRunningApplication *target = target_pid > 0
            ? [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)target_pid]
            : nil;
        if (target && !target.terminated && !target.isActive) {
            if (NSApp.isActive) {
                if (@available(macOS 14.0, *)) {
                    if ([NSApp respondsToSelector:@selector(yieldActivationToApplication:)]) {
                        [NSApp yieldActivationToApplication:target];
                    }
                }
            }
            (void)[target activateWithOptions:0];
        } else if (s->is_panel && NSApp.isActive) {
            [NSApp hide:nil];
        }
    }
    return 1u;
}

uint64_t blood_ui_a11y_update(
    uint64_t host,
    const UiA11yNode *nodes, uint64_t node_count,
    const uint64_t *removed, uint64_t removed_count,
    const uint8_t *text_bytes, uint64_t text_len,
    uint64_t focus_id, uint64_t focus_changed
) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    pthread_mutex_lock(&s->a11y_mu);
    UiMacA11y *a = s->a11y;
    uint64_t ok = 0u;
    if (a) {
        ok = ui_mac_a11y_update(
            a, nodes, node_count, removed, removed_count, text_bytes, text_len,
            focus_id, focus_changed != 0uLL
        ) ? 1u : 0u;
    }
    pthread_mutex_unlock(&s->a11y_mu);
    return ok;
}

uint64_t blood_ui_a11y_announce(uint64_t host, const uint8_t *text, uint64_t text_len, uint64_t polite) {
    BORROW_SHELL(s, host);
    if (!s || !text || text_len == 0u) return 0u;
    pthread_mutex_lock(&s->a11y_mu);
    UiMacA11y *a = s->a11y;
    uint64_t ok = (a && ui_mac_a11y_announce(a, text, text_len, polite != 0uLL)) ? 1u : 0u;
    pthread_mutex_unlock(&s->a11y_mu);
    return ok;
}

uint64_t blood_ui_set_ime_cursor(uint64_t host, const UiImeCursor *cursor, uint64_t count) {
    BORROW_SHELL(s, host);
    if (!s || !cursor || count == 0u) return 0u;
    UiImeCursor next = cursor[0];
    bool deactivated = false;
    pthread_mutex_lock(&s->mu);
    deactivated = (s->ime_cursor.active != 0u && next.active == 0u);
    s->ime_cursor = next;
    if (next.active == 0u) {
        s->ime_preedit_len = 0u;
        s->ime_preedit_sel_start = 0u;
        s->ime_preedit_sel_end = 0u;
        s->ime_preedit[0] = '\0';
        s->ime_saved_sel_valid = false;
        s->ime_had_preedit = false;
        s->ime_key_repeat = false;
    }
    pthread_mutex_unlock(&s->mu);
    if (deactivated && !s->headless && s->metal_view) {
        @autoreleasepool {
            [s->metal_view.inputContext discardMarkedText];
        }
    }
    return 1u;
}

uint64_t blood_ui_set_text_context(uint64_t host, const UiTextContext *ctx, uint64_t ctx_len,
                                   const uint8_t *text, uint64_t text_len) {
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    if (ctx_len == 0uLL) {
        pthread_mutex_lock(&s->mu);
        if (s->text_ctx_valid) inbox_drop_queued_selects_locked(s);
        s->text_ctx = (UiTextContext){ 0 };
        s->text_ctx_valid = false;
        s->text_ctx_len = 0u;
        s->ime_saved_sel_valid = false;
        s->a11y_sel_valid = false;
        s->a11y_sel_id = 0uLL;
        s->a11y_sel_start = 0u;
        s->a11y_sel_end = 0u;
        if (s->text_ctx_cap > UI_TEXT_CTX_KEEP_CAP) {
            free(s->text_ctx_buf);
            s->text_ctx_buf = NULL;
            s->text_ctx_cap = 0u;
        } else if (s->text_ctx_buf) {
            s->text_ctx_buf[0] = 0u;
        }
        pthread_mutex_unlock(&s->mu);
        return 1uLL;
    }
    if (!ctx || (text_len > 0uLL && !text)) return 0uLL;
    if (text_len > (uint64_t)UI_TEXT_CTX_MAX_BYTES) {
        // Reject oversized (>1 MiB) text rather than clamping offsets to mismatched positions.
        pthread_mutex_lock(&s->mu);
        if (s->text_ctx_valid) inbox_drop_queued_selects_locked(s);
        s->text_ctx = (UiTextContext){ 0 };
        s->text_ctx_valid = false;
        s->text_ctx_len = 0u;
        s->ime_saved_sel_valid = false;
        s->a11y_sel_valid = false;
        s->a11y_sel_id = 0uLL;
        s->a11y_sel_start = 0u;
        s->a11y_sel_end = 0u;
        if (s->text_ctx_cap > UI_TEXT_CTX_KEEP_CAP) {
            free(s->text_ctx_buf);
            s->text_ctx_buf = NULL;
            s->text_ctx_cap = 0u;
        } else if (s->text_ctx_buf) {
            s->text_ctx_buf[0] = 0u;
        }
        pthread_mutex_unlock(&s->mu);
        return 0uLL;
    }
    UiTextContext next = ctx[0];
    uint32_t copy_len = 0u;
    if (text_len > 0uLL) {
        copy_len = (uint32_t)ui_utf8_clamp(text, (size_t)text_len, (size_t)text_len);
    }
    if (next.sel_start > copy_len) next.sel_start = copy_len;
    if (next.sel_end > copy_len) next.sel_end = copy_len;
    if (next.sel_start > next.sel_end) {
        uint32_t tmp = next.sel_start;
        next.sel_start = next.sel_end;
        next.sel_end = tmp;
    }
    if (copy_len > 0u) {
        uint32_t raw_s = next.sel_start;
        uint32_t raw_e = next.sel_end;
        next.sel_start = utf8_snap_scalar_down(text, copy_len, raw_s);
        next.sel_end = (raw_e > raw_s)
            ? utf8_snap_scalar_up(text, copy_len, raw_e)
            : next.sel_start;
    }
    pthread_mutex_lock(&s->mu);
    bool sel_changed = s->a11y_sel_valid && s->a11y_sel_id == next.id &&
                       (s->a11y_sel_start != next.sel_start || s->a11y_sel_end != next.sel_end);
    if (s->text_ctx_valid && next.id != s->text_ctx.id) {
        inbox_drop_queued_selects_locked(s);
        s->ime_preedit_len = 0u;
        s->ime_preedit_sel_start = 0u;
        s->ime_preedit_sel_end = 0u;
        s->ime_preedit[0] = '\0';
    }
    if (copy_len + 1u > s->text_ctx_cap) {
        uint32_t new_cap = s->text_ctx_cap > 0u ? s->text_ctx_cap : 64u;
        while (new_cap < copy_len + 1u) {
            if (new_cap >= UI_TEXT_CTX_MAX_BYTES + 1u) { new_cap = copy_len + 1u; break; }
            new_cap = new_cap > ((UI_TEXT_CTX_MAX_BYTES + 1u) / 2u) ? (copy_len + 1u) : (new_cap * 2u);
        }
        uint8_t *grown = (uint8_t *)realloc(s->text_ctx_buf, (size_t)new_cap);
        if (!grown) {
            pthread_mutex_unlock(&s->mu);
            return 0uLL;
        }
        s->text_ctx_buf = grown;
        s->text_ctx_cap = new_cap;
    }
    if (copy_len > 0u) memcpy(s->text_ctx_buf, text, (size_t)copy_len);
    s->text_ctx_buf[copy_len] = 0u;
    s->text_ctx = next;
    s->text_ctx_len = copy_len;
    s->text_ctx_valid = true;
    s->ime_saved_sel_valid = false;
    s->a11y_sel_valid = true;
    s->a11y_sel_id = next.id;
    s->a11y_sel_start = next.sel_start;
    s->a11y_sel_end = next.sel_end;
    bool notify_sel = sel_changed && !s->headless;
    pthread_mutex_unlock(&s->mu);
    if (notify_sel && [NSThread isMainThread]) {
        @autoreleasepool {
            pthread_mutex_lock(&s->a11y_mu);
            if (s->a11y) ui_mac_a11y_notify_selected_text_changed(s->a11y, next.id);
            pthread_mutex_unlock(&s->a11y_mu);
        }
    }
    return 1uLL;
}

uint64_t blood_ui_ime_preedit(uint64_t host, uint8_t *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap == 0u) return 0u;
    size_t cap = out_cap > (uint64_t)UI_IME_BUF_CAP ? (size_t)UI_IME_BUF_CAP : (size_t)out_cap;
    uint64_t n = 0u;
    pthread_mutex_lock(&s->mu);
    if (s->ime_preedit_len > 0u) {
        n = (uint64_t)ui_utf8_clamp((const uint8_t *)s->ime_preedit, s->ime_preedit_len, cap);
        if (n > 0u) memcpy(out, s->ime_preedit, (size_t)n);
        if (n < cap) out[n] = 0u;
    }
    pthread_mutex_unlock(&s->mu);
    return n;
}

uint64_t blood_ui_ime_commit(uint64_t host, uint8_t *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap == 0u) return 0u;
    size_t cap = out_cap > (uint64_t)UI_IME_BUF_CAP ? (size_t)UI_IME_BUF_CAP : (size_t)out_cap;
    uint64_t n = 0u;
    pthread_mutex_lock(&s->mu);
    n = (uint64_t)ui_ime_commit_queue_pop(&s->ime_commits, out, cap);
    pthread_mutex_unlock(&s->mu);
    return n;
}

#define UI_FD_WATCH_CAP 256u

@interface UiFdWatch : NSObject
@property (nonatomic, strong) dispatch_source_t src;
@property (nonatomic, strong) dispatch_semaphore_t done;
@property (nonatomic, assign) uint64_t host;
@property (nonatomic, assign) uint32_t event_kind;
@property (nonatomic, assign) int32_t orig_fd;
@property (nonatomic, assign) bool published;
@property (nonatomic, assign) bool armed;
@property (nonatomic, assign) bool canceled;
@property (nonatomic, assign) bool event_pending;
@property (nonatomic, assign) uint64_t epoch;
@end

@implementation UiFdWatch
@end

typedef struct {
    uint32_t idx;
    uint32_t gen;
    uint64_t epoch;
    uint32_t event_kind;
    int32_t orig_fd;
} PendingFdEvent;

static pthread_mutex_t g_fd_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_fd_flush_cv = PTHREAD_COND_INITIALIZER;
static __strong UiFdWatch *g_fd_slots[UI_FD_WATCH_CAP];
static uint32_t g_fd_gen[UI_FD_WATCH_CAP];
static uint32_t g_fd_slot_flushing[UI_FD_WATCH_CAP];

static dispatch_queue_t fd_watch_queue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t q = nil;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("ui.fd_wake", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static UiFdWatch *fd_watch_lookup_locked(uint64_t watch, uint32_t *idx_out) {
    uint64_t slot1 = watch & 0xFFFFuLL;
    uint64_t gen = watch >> 16u;
    if (slot1 == 0uLL || slot1 > (uint64_t)UI_FD_WATCH_CAP || gen == 0uLL || gen > 0xFFFFFFFFuLL) {
        return nil;
    }
    uint32_t idx = (uint32_t)(slot1 - 1uLL);
    UiFdWatch *w = g_fd_slots[idx];
    if (!w || !w.published || (uint64_t)g_fd_gen[idx] != gen) return nil;
    if (idx_out) *idx_out = idx;
    return w;
}

// Drains any one-shot event_kind != 0 FD watches that overflowed s->inbox into freed slots.
// Caller holds a borrow on s and MUST NOT hold s->mu, g_shells.mu, or g_fd_mu.
static void flush_fd_overflow(uint64_t host, MacShell *s) {
    if (!s) return;
    pthread_mutex_lock(&s->mu);
    (void)inbox_flush_quit_locked(s);
    (void)inbox_flush_repaint_locked(s);
    if (!s->fd_overflow) {
        pthread_mutex_unlock(&s->mu);
        return;
    }
    s->fd_overflow = false;
    pthread_mutex_unlock(&s->mu);

    PendingFdEvent batch[UI_FD_WATCH_CAP];
    uint32_t count = 0u;
    pthread_mutex_lock(&g_fd_mu);
    for (uint32_t i = 0u; i < UI_FD_WATCH_CAP; i++) {
        UiFdWatch *w = g_fd_slots[i];
        if (w && !w.canceled && !w.armed && w.event_pending && w.host == host) {
            w.event_pending = false;
            g_fd_slot_flushing[i] += 1u;
            batch[count++] = (PendingFdEvent){
                .idx = i,
                .gen = g_fd_gen[i],
                .epoch = w.epoch,
                .event_kind = w.event_kind,
                .orig_fd = w.orig_fd,
            };
        }
    }
    pthread_mutex_unlock(&g_fd_mu);
    if (count == 0u) return;

    uint64_t ts = shell_now_ns(s);
    uint32_t first_failed = count;
    pthread_mutex_lock(&s->mu);
    for (uint32_t i = 0u; i < count; i++) {
        HostEvent ev = {
            .kind = batch[i].event_kind,
            .mods = 0u,
            .a = batch[i].orig_fd,
            .b = 0,
            .t_ns = ts,
        };
        if (!inbox_push_locked(s, ev)) {
            first_failed = i;
            break;
        }
    }
    pthread_mutex_unlock(&s->mu);

    bool any_requeued = false;
    pthread_mutex_lock(&g_fd_mu);
    for (uint32_t i = 0u; i < count; i++) {
        uint32_t idx = batch[i].idx;
        if (i >= first_failed) {
            UiFdWatch *w = g_fd_slots[idx];
            if (w && g_fd_gen[idx] == batch[i].gen && !w.canceled && !w.armed && w.epoch == batch[i].epoch) {
                w.event_pending = true;
                any_requeued = true;
            }
        }
        g_fd_slot_flushing[idx] -= 1u;
    }
    pthread_cond_broadcast(&g_fd_flush_cv);
    pthread_mutex_unlock(&g_fd_mu);
    if (any_requeued) {
        bool should_post = false;
        pthread_mutex_lock(&s->mu);
        s->fd_overflow = true;
        should_post = !s->headless;
        pthread_cond_signal(&s->cv);
        pthread_mutex_unlock(&s->mu);
        if (should_post) post_wakeup_event();
    }
}

static void wake_host_from_fd(UiFdWatch *w, uint64_t host, uint32_t event_kind, int32_t orig_fd, uint64_t epoch) {
    if (event_kind != 0u) {
        bool alive = false;
        bool pushed = false;
        bool should_post = false;
        {
            BORROW_SHELL(s, host);
            if (s) {
                alive = true;
                HostEvent ev = { .kind = event_kind, .mods = 0u, .a = orig_fd, .b = 0, .t_ns = shell_now_ns(s) };
                pthread_mutex_lock(&s->mu);
                pushed = inbox_push_locked(s, ev);
                should_post = !s->headless;
                pthread_mutex_unlock(&s->mu);
            }
        }
        if (!alive) return;
        if (pushed) {
            if (should_post) post_wakeup_event();
            return;
        }
        bool marked = false;
        pthread_mutex_lock(&g_fd_mu);
        if (!w.canceled && !w.armed && w.epoch == epoch) {
            w.event_pending = true;
            marked = true;
        }
        pthread_mutex_unlock(&g_fd_mu);
        if (!marked) return;
        should_post = false;
        {
            BORROW_SHELL(s, host);
            if (s) {
                pthread_mutex_lock(&s->mu);
                s->fd_overflow = true;
                should_post = !s->headless;
                pthread_cond_signal(&s->cv);
                pthread_mutex_unlock(&s->mu);
            }
        }
        if (should_post) post_wakeup_event();
        return;
    }
    bool should_post = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return;
        pthread_mutex_lock(&s->mu);
        s->wake_pending = true;
        should_post = !s->headless;
        pthread_cond_signal(&s->cv);
        pthread_mutex_unlock(&s->mu);
    }
    if (should_post) post_wakeup_event();
}

// Caller holds g_fd_mu with g_fd_slots[idx] != nil. Detaches, cancels/resumes the
// dispatch source, optionally waits for an in-flight flush, unlocks g_fd_mu, drains
// the cancellation semaphore, and clears w.src = nil.
static void fd_watch_cancel_and_drain_locked(uint32_t idx, bool wait_flush) {
    UiFdWatch *w = g_fd_slots[idx];
    if (!w) {
        pthread_mutex_unlock(&g_fd_mu);
        return;
    }
    g_fd_slots[idx] = nil;
    uint32_t next_gen = g_fd_gen[idx] + 1u;
    g_fd_gen[idx] = next_gen == 0u ? 1u : next_gen;
    w.canceled = true;
    w.event_pending = false;
    dispatch_source_cancel(w.src);
    if (!w.armed) {
        w.armed = true;
        dispatch_resume(w.src);
    }
    if (wait_flush) {
        while (g_fd_slot_flushing[idx] > 0u) {
            pthread_cond_wait(&g_fd_flush_cv, &g_fd_mu);
        }
    }
    dispatch_semaphore_t done = w.done;
    pthread_mutex_unlock(&g_fd_mu);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    w.src = nil;
}

uint64_t blood_ui_watch_fd(uint64_t host, int32_t fd, uint32_t event_kind) {
    if (host == 0uLL || fd < 0) return 0uLL;
    {
        BORROW_SHELL(s, host);
        if (!s) return 0uLL;
    }
    int dup_fd = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (dup_fd < 0) return 0uLL;

    dispatch_queue_t q = fd_watch_queue();
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    UiFdWatch *w = [[UiFdWatch alloc] init];
    if (!q || !sem || !w) {
        close(dup_fd);
        return 0uLL;
    }
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)dup_fd, 0uLL, q);
    if (!src) {
        close(dup_fd);
        return 0uLL;
    }
    w.src = src;
    w.done = sem;
    w.host = host;
    w.event_kind = event_kind;
    w.orig_fd = fd;
    w.published = false;
    w.armed = false;
    w.canceled = false;
    w.event_pending = false;
    w.epoch = 0uLL;

    __weak UiFdWatch *ww = w;
    dispatch_source_set_event_handler(src, ^{
        UiFdWatch *sw = ww;
        if (!sw) return;
        pthread_mutex_lock(&g_fd_mu);
        if (sw.canceled || !sw.armed) {
            pthread_mutex_unlock(&g_fd_mu);
            return;
        }
        sw.armed = false;
        dispatch_suspend(sw.src);
        uint64_t whost = sw.host;
        uint32_t wkind = sw.event_kind;
        int32_t wfd = sw.orig_fd;
        uint64_t wepoch = sw.epoch;
        pthread_mutex_unlock(&g_fd_mu);
        wake_host_from_fd(sw, whost, wkind, wfd, wepoch);
    });

    int cfd = dup_fd;
    dispatch_semaphore_t done = sem;
    dispatch_source_set_cancel_handler(src, ^{
        if (cfd >= 0) close(cfd);
        dispatch_semaphore_signal(done);
    });

    pthread_mutex_lock(&g_fd_mu);
    uint32_t idx = UI_FD_WATCH_CAP;
    for (uint32_t i = 0u; i < UI_FD_WATCH_CAP; i++) {
        if (g_fd_slots[i] == nil && g_fd_slot_flushing[i] == 0u) {
            idx = i;
            break;
        }
    }
    if (idx == UI_FD_WATCH_CAP) {
        pthread_mutex_unlock(&g_fd_mu);
        dispatch_source_cancel(src);
        dispatch_resume(src);
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        w.src = nil;
        return 0uLL;
    }
    if (g_fd_gen[idx] == 0u) g_fd_gen[idx] = 1u;
    uint32_t gen = g_fd_gen[idx];
    uint64_t handle = ((uint64_t)gen << 16u) | (uint64_t)(idx + 1u);
    g_fd_slots[idx] = w;
    pthread_mutex_unlock(&g_fd_mu);

    bool alive = false;
    {
        BORROW_SHELL(s, host);
        alive = (s != NULL);
    }
    pthread_mutex_lock(&g_fd_mu);
    if (!alive || g_fd_slots[idx] != w || w.canceled) {
        if (g_fd_slots[idx] != w) {
            pthread_mutex_unlock(&g_fd_mu);
            return 0uLL;
        }
        fd_watch_cancel_and_drain_locked(idx, false);
        return 0uLL;
    }
    w.published = true;
    if (!w.armed) {
        w.armed = true;
        dispatch_resume(src);
    }
    pthread_mutex_unlock(&g_fd_mu);
    return handle;
}

uint64_t blood_ui_rearm_fd(uint64_t watch) {
    pthread_mutex_lock(&g_fd_mu);
    UiFdWatch *w = fd_watch_lookup_locked(watch, NULL);
    if (!w || w.canceled) {
        pthread_mutex_unlock(&g_fd_mu);
        return 0uLL;
    }
    if (!w.armed) {
        w.event_pending = false;
        w.epoch += 1uLL;
        w.armed = true;
        dispatch_resume(w.src);
    }
    pthread_mutex_unlock(&g_fd_mu);
    return 1uLL;
}

uint64_t blood_ui_unwatch_fd(uint64_t watch) {
    pthread_mutex_lock(&g_fd_mu);
    uint32_t idx = 0u;
    UiFdWatch *w = fd_watch_lookup_locked(watch, &idx);
    if (!w) {
        pthread_mutex_unlock(&g_fd_mu);
        return 0uLL;
    }
    fd_watch_cancel_and_drain_locked(idx, true);
    return 1uLL;
}

uint64_t blood_ui_font_features(uint64_t host, uint64_t face, const uint8_t *features, uint64_t features_len) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal || face > 255uLL) return 0uLL;
    if (features_len > 0uLL && !features) return 0uLL;
    bool ok;
    @autoreleasepool {
        ok = ui_metal_set_face_features(s->metal, (uint32_t)face, features, features_len);
    }
    return ok ? 1uLL : 0uLL;
}

uint64_t blood_ui_system_dark(void) {
    @autoreleasepool {
        // NSApp follows the OS until something gives it an appearance of its own.
        if ([NSThread isMainThread] && NSApp && !NSApp.appearance) {
            NSAppearanceName best = [NSApp.effectiveAppearance
                bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
            if (best) return [best isEqualToString:NSAppearanceNameDarkAqua] ? 2uLL : 1uLL;
        }
        // The key is absent in light mode.
        NSString *style = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"];
        return style && [style caseInsensitiveCompare:@"Dark"] == NSOrderedSame ? 2uLL : 1uLL;
    }
}

// Pages come from the web or are blank; file:, javascript:, data: and app schemes stay out.
static bool embed_url_scheme_allowed(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) return url.host.length > 0u;
    return [scheme isEqualToString:@"about"];
}

// Enforces the same scheme allowlist on page-driven navigations and redirects so untrusted pages
// cannot hand custom app schemes, file:, javascript:, or data: URLs to macOS without a click.
@interface UiEmbedWebViewNavDelegate : NSObject
- (void)webView:(id)webView decidePolicyForNavigationAction:(id)navigationAction
    decisionHandler:(void (^)(NSInteger))decisionHandler;
@end

@implementation UiEmbedWebViewNavDelegate
- (void)webView:(id)webView decidePolicyForNavigationAction:(id)navigationAction
    decisionHandler:(void (^)(NSInteger))decisionHandler {
    (void)webView;
    NSURL *url = [(id<UiWkNavActionLike>)navigationAction request].URL;
    // WKNavigationActionPolicyCancel = 0, WKNavigationActionPolicyAllow = 1.
    decisionHandler(url && embed_url_scheme_allowed(url) ? 1 : 0);
}
@end

// The URL to load, or nil when the bytes are not UTF-8, do not parse, or name a refused scheme.
static NSURL *embed_url_parse(const uint8_t *url, uint64_t url_len) {
    if (memchr(url, 0, (size_t)url_len)) return nil;
    NSString *text = [[NSString alloc] initWithBytes:url length:(NSUInteger)url_len encoding:NSUTF8StringEncoding];
    NSURL *parsed = text ? [NSURL URLWithString:text] : nil;
    return parsed && embed_url_scheme_allowed(parsed) ? parsed : nil;
}

static NSView *embed_webview_create(NSRect frame) {
    static Class view_class = Nil;
    static Class config_class = Nil;
    static UiEmbedWebViewNavDelegate *nav_delegate = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!NSClassFromString(@"WKWebView")) {
            (void)dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY | RTLD_LOCAL);
        }
        view_class = NSClassFromString(@"WKWebView");
        config_class = NSClassFromString(@"WKWebViewConfiguration");
        nav_delegate = [[UiEmbedWebViewNavDelegate alloc] init];
    });
    id config = [[config_class alloc] init];
    if (!view_class || !config || !nav_delegate) return nil;
    id<UiWkWebViewLike> web = [(id<UiWkWebViewLike>)[view_class alloc] initWithFrame:frame configuration:config];
    if (!web) return nil;
    web.navigationDelegate = nav_delegate;
    return (NSView *)web;
}

static UiEmbedWebViewSlot *embed_webview_slot(MacShell *s, uint64_t view_id) {
    for (uint32_t i = 0u; i < UI_EMBED_WEBVIEW_CAP; i++) {
        if (s->embed_webviews[i].id == view_id) return &s->embed_webviews[i];
    }
    return NULL;
}

// Gives the keyboard and any drag in progress back to the shell before view hides or goes away.
static void embed_webview_release_input(MacShell *s, NSView *view) {
    NSResponder *first = s->window.firstResponder;
    if (s->metal_view && [first isKindOfClass:[NSView class]] && [(NSView *)first isDescendantOf:view]) {
        [s->window makeFirstResponder:s->metal_view];
    }
    if (s->left_drag_sibling == view) shell_clear_pointer_latch(s);
}

static void embed_webview_release(MacShell *s, UiEmbedWebViewSlot *slot) {
    if (slot->view) {
        embed_webview_release_input(s, slot->view);
        id<UiWkWebViewLike> web = (id<UiWkWebViewLike>)slot->view;
        web.navigationDelegate = nil;
        [web stopLoading];
        [slot->view removeFromSuperview];
        slot->view = nil;
    }
    free(slot->url);
    slot->url = NULL;
    slot->url_len = 0uLL;
    slot->id = 0uLL;
}

static void close_all_embed_webviews(MacShell *s) {
    for (uint32_t i = 0u; i < UI_EMBED_WEBVIEW_CAP; i++) {
        if (s->embed_webviews[i].id != 0uLL) embed_webview_release(s, &s->embed_webviews[i]);
    }
}

// Everything that can fail runs before the first change, so a 0 leaves the window as it was.
uint64_t blood_ui_embed_webview_sync(
    uint64_t host, uint64_t view_id, const uint8_t *url, uint64_t url_len,
    float x, float y, float w, float h, uint64_t visible
) {
    if (view_id == 0uLL || url_len > UI_EMBED_URL_MAX || (url_len > 0uLL && !url)) return 0uLL;
    if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h)) return 0uLL;
    if (![NSThread isMainThread]) return 0uLL;
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->window || !s->metal_view) return 0uLL;

    @autoreleasepool {
        NSView *root = s->window.contentView;
        if (!root) return 0uLL;
        UiEmbedWebViewSlot *slot = embed_webview_slot(s, view_id);
        bool mounted = slot != NULL;
        if (!slot) slot = embed_webview_slot(s, 0uLL);
        if (!slot) return 0uLL;

        NSURL *target = nil;
        char *url_copy = NULL;
        bool url_changed = url_len > 0uLL
            && (!slot->url || slot->url_len != url_len || memcmp(slot->url, url, (size_t)url_len) != 0);
        if (url_changed) {
            target = embed_url_parse(url, url_len);
            if (!target) return 0uLL;
            url_copy = (char *)malloc((size_t)url_len);
            if (!url_copy) return 0uLL;
            memcpy(url_copy, url, (size_t)url_len);
        }

        CGFloat scale = s->ui_scale > 0.0f ? (CGFloat)s->ui_scale : 1.0;
        CGFloat width = fmax((CGFloat)w, 0.0) * scale;
        CGFloat height = fmax((CGFloat)h, 0.0) * scale;
        CGFloat top = (CGFloat)y * scale;
        NSRect frame = NSMakeRect(
            (CGFloat)x * scale, root.isFlipped ? top : root.bounds.size.height - top - height, width, height);
        bool hidden = visible == 0uLL || width <= 0.0 || height <= 0.0;

        NSView *view = mounted ? slot->view : embed_webview_create(frame);
        if (!view) {
            free(url_copy);
            return 0uLL;
        }
        if (mounted && hidden && !view.isHidden) embed_webview_release_input(s, view);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (!NSEqualRects(view.frame, frame)) view.frame = frame;
        if (view.isHidden != hidden) view.hidden = hidden;
        if (!mounted) {
            // Pinned to the window's top left while it resizes, until the next sync.
            view.autoresizingMask = root.isFlipped ? NSViewMaxYMargin : NSViewMinYMargin;
            NSView *overlay = s->overlay_metal_view;
            if (overlay && overlay.superview == root) {
                [root addSubview:view positioned:NSWindowBelow relativeTo:overlay];
            } else {
                [root addSubview:view positioned:NSWindowAbove relativeTo:s->metal_view];
            }
            slot->id = view_id;
            slot->view = view;
        }
        [CATransaction commit];

        if (url_changed) {
            free(slot->url);
            slot->url = url_copy;
            slot->url_len = url_len;
            // An app that syncs back the URL the page moved to itself must not reload it.
            id<UiWkWebViewLike> web = (id<UiWkWebViewLike>)view;
            if (![web.URL.absoluteString isEqualToString:target.absoluteString]) {
                (void)[web loadRequest:[NSURLRequest requestWithURL:target]];
            }
        }
    }
    return 1uLL;
}

uint64_t blood_ui_embed_webview_nav(uint64_t host, uint64_t view_id, uint32_t op) {
    if (view_id == 0uLL || ![NSThread isMainThread]) return 0uLL;
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    @autoreleasepool {
        UiEmbedWebViewSlot *slot = embed_webview_slot(s, view_id);
        if (!slot) return 0uLL;
        id<UiWkWebViewLike> web = (id<UiWkWebViewLike>)slot->view;
        switch (op) {
            case UI_WEBVIEW_NAV_BACK:
                if (![web canGoBack]) return 0uLL;
                (void)[web goBack];
                return 1uLL;
            case UI_WEBVIEW_NAV_FORWARD:
                if (![web canGoForward]) return 0uLL;
                (void)[web goForward];
                return 1uLL;
            case UI_WEBVIEW_NAV_RELOAD:
                (void)[web reload];
                return 1uLL;
            case UI_WEBVIEW_NAV_STOP:
                [web stopLoading];
                return 1uLL;
            default:
                return 0uLL;
        }
    }
}

uint64_t blood_ui_embed_webview_close(uint64_t host, uint64_t view_id) {
    if (![NSThread isMainThread]) return 0uLL;
    BORROW_SHELL(s, host);
    if (!s || s->headless) return 0uLL;
    @autoreleasepool {
        if (view_id == 0uLL) {
            close_all_embed_webviews(s);
            return 1uLL;
        }
        UiEmbedWebViewSlot *slot = embed_webview_slot(s, view_id);
        if (!slot) return 0uLL;
        embed_webview_release(s, slot);
        return 1uLL;
    }
}

uint64_t blood_ui_embed_webview_url(uint64_t host, uint64_t view_id, uint8_t *out, uint64_t out_len) {
    if (view_id == 0uLL || ![NSThread isMainThread]) return 0uLL;
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    @autoreleasepool {
        UiEmbedWebViewSlot *slot = embed_webview_slot(s, view_id);
        if (!slot) return 0uLL;
        // WebKit has no URL until the first load starts.
        NSData *live = [((id<UiWkWebViewLike>)slot->view).URL.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        const void *text = live.length > 0u ? live.bytes : slot->url;
        uint64_t len = live.length > 0u ? (uint64_t)live.length : slot->url_len;
        if (!out || out_len == 0uLL) return len;
        if (len == 0uLL || len > out_len) return 0uLL;
        memcpy(out, text, (size_t)len);
        return len;
    }
}

// Cancels every live one-shot FD watch bound to host through fd_watch_cancel_and_drain_locked.
// Caller holds a borrow on host and MUST NOT hold s->mu or g_shells.
static void unwatch_all_fds_for_host(uint64_t host) {
    if (host == 0uLL) return;
    for (;;) {
        pthread_mutex_lock(&g_fd_mu);
        uint32_t idx = UI_FD_WATCH_CAP;
        for (uint32_t i = 0u; i < UI_FD_WATCH_CAP; i++) {
            UiFdWatch *w = g_fd_slots[i];
            if (w && !w.canceled && w.host == host) {
                idx = i;
                break;
            }
        }
        if (idx == UI_FD_WATCH_CAP) {
            pthread_mutex_unlock(&g_fd_mu);
            return;
        }
        fd_watch_cancel_and_drain_locked(idx, true);
    }
}

void *blood_mac_nswindow(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->window) return NULL;
    // Retain-autorelease while borrowed so the returned pointer stays valid for the
    // caller's enclosing autorelease pool even if host closes concurrently.
    return (void *)CFAutorelease(CFBridgingRetain(s->window));
}

void blood_mac_set_post_pass(uint64_t host, UiMetalPostPassFn fn, void *ctx) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return;
    ui_metal_set_post_pass(s->metal, fn, ctx);
}

uint32_t blood_mac_register_material(
    uint64_t host, uint32_t slot,
    const char *msl_src, uint64_t msl_len,
    const char *fn_name, uint64_t fn_len
) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0u;
    if (msl_len > (8uLL << 20) || fn_len > 1024uLL) return 0u;
    return ui_metal_register_material(
        s->metal, slot, msl_src, (size_t)msl_len, fn_name, (size_t)fn_len, NULL, 0
    ) ? slot : 0u;
}

uint32_t blood_mac_register_material_metallib(
    uint64_t host, uint32_t slot,
    const uint8_t *data, size_t len,
    const char *frag_name, size_t frag_len
) {
    BORROW_SHELL(s, host);
    if (!s || !s->metal) return 0u;
    if (len > (16u << 20) || frag_len > 1024u) return 0u;
    return ui_metal_register_material_metallib(
        s->metal, slot, data, len, frag_name, frag_len, NULL, 0
    ) ? slot : 0u;
}

static void finish_close_shell(MacShell *s) {
    if (!s) return;
    if (s->headless && !s->headless_daemon) {
        if (s->png_path) {
            @autoreleasepool {
                bool ok = ui_metal_save_png(s->metal, s->png_path);
                printf("saved PNG: %s (%s)\n", s->png_path, ok ? "ok" : "FAILED");
            }
        }
        printf("ui headless run (Blood arm64 + owned Metal + CoreText R8 + BGRA8 icon atlas):\n");
        printf("  last frame: %u quads, %u icons, %u text runs, %u strokes, %u images, viewport %ux%u@%.0fx\n",
               s->last_quads, s->last_icons, s->last_runs, s->last_strokes, s->last_images, s->w_pt, s->h_pt, s->scale);
        printf("  frames: %u paint, %u relayout, %u rebuild\n", s->paint_n, s->relayout_n, s->rebuild_n);
        print_percentiles("  Metal submit", s->metal_us, s->metal_n);
    }
    // Stop every callback that still names s before the memory it points at goes away. AppKit
    // owns these: left attached, the next setFrameSize:/windowWillClose:/display link tick would
    // lock the destroyed mutex and write through freed memory.
    ui_metal_set_icon_ready_cb(s->metal, NULL, NULL);
    ui_metal_set_shader_ready_cb(s->metal, NULL, NULL);
    ui_metal_set_post_pass(s->metal, NULL, NULL);
    ui_metal_set_overlay_layer(s->metal, NULL);
    for (int i = 0; i < MAX_HOTKEYS; i++) if (s->hotkeys[i].used) (void)unregister_hotkey_shell(s, s->hotkeys[i].id);
    if (s->hotkey_handler) {
        RemoveEventHandler(s->hotkey_handler);
        s->hotkey_handler = NULL;
    }
    if (!s->headless) {
        @autoreleasepool {
            detach_appkit(s);
        }
    }
    pthread_mutex_lock(&s->a11y_mu);
    ui_mac_a11y_destroy(s->a11y);
    s->a11y = NULL;
    pthread_mutex_unlock(&s->a11y_mu);
    ui_metal_destroy(s->metal);
    s->metal = NULL;
    free(s->overlay_hits_heap);
    s->overlay_hits_heap = NULL;
    s->overlay_hits_len = 0u;
    free(s->text_ctx_buf);
    s->text_ctx_buf = NULL;
    s->text_ctx_len = 0u;
    s->text_ctx_cap = 0u;
    s->text_ctx_valid = false;
    s->a11y_sel_valid = false;
    s->a11y_sel_id = 0uLL;
    s->a11y_sel_start = 0u;
    s->a11y_sel_end = 0u;
    set_headless_clip_locked(s, NULL, 0uLL);
    pthread_cond_destroy(&s->cv);
    pthread_mutex_destroy(&s->mu);
    pthread_mutex_destroy(&s->a11y_mu);
    free(s);
}

uint64_t blood_ui_close(uint64_t host) {
    bool wrong_thread = false;
    {
        BORROW_SHELL(s, host);
        if (!s) return 0uLL;
        wrong_thread = (!s->headless && ![NSThread isMainThread]);
    }
    if (wrong_thread) {
        // detach_appkit and Carbon hotkey teardown are main-thread-only;
        // keep headless shells closeable from any thread without dispatch_sync.
        return UI_CLOSE_WRONG_THREAD;
    }
    (void)ui_host_table_close(&g_shells, host, wake_shell_for_close, finish_close_shell_cb);
    return 0uLL;
}

uint64_t blood_ui_adopt(uint64_t host) {
    if (host == 0uLL || tl_live_poll.active || tl_live_poll.in_callback) return 0uLL;
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    if (ui_shell_core_live_active(&s->core)) return 0uLL;
    if (!s->headless && ![NSThread isMainThread]) return 0uLL;
    if (!s->headless) {
        @autoreleasepool {
            if (s->metal_view) [s->metal_view.inputContext discardMarkedText];
        }
    }
    pthread_mutex_lock(&s->mu);
    bool closing = ui_shell_core_is_closing(&s->core) || ui_shell_core_live_active(&s->core);
    pthread_mutex_unlock(&s->mu);
    if (closing) return 0uLL;

    unwatch_all_fds_for_host(host);
    if (s->metal) ui_metal_set_post_pass(s->metal, NULL, NULL);
    for (int i = 0; i < MAX_HOTKEYS; i++) if (s->hotkeys[i].used) (void)unregister_hotkey_shell(s, s->hotkeys[i].id);
    if (s->hotkey_handler) {
        RemoveEventHandler(s->hotkey_handler);
        s->hotkey_handler = NULL;
    }
    bool focused = true;
    if (!s->headless && s->window) {
        @autoreleasepool {
            focused = s->window.isKeyWindow;
        }
    }
    uint32_t focus_mods = focused ? mac_focus_mods(s) : 0u;

    UiMacA11y *old_a11y = NULL;
    pthread_mutex_lock(&s->a11y_mu);
    UiMacA11y *fresh_a11y = ui_mac_a11y_create(s->headless ? NULL : (__bridge void *)s->metal_view, on_a11y_action, s);
    if (fresh_a11y) {
        ui_mac_a11y_set_shell_handle(fresh_a11y, s->handle);
        ui_mac_a11y_set_ui_scale(fresh_a11y, s->ui_scale);
    }
    pthread_mutex_lock(&s->mu);
    if (ui_shell_core_is_closing(&s->core) || ui_shell_core_live_active(&s->core)) {
        pthread_mutex_unlock(&s->mu);
        if (fresh_a11y) ui_mac_a11y_destroy(fresh_a11y);
        pthread_mutex_unlock(&s->a11y_mu);
        return 0uLL;
    }
    old_a11y = s->a11y;
    s->a11y = fresh_a11y;
    // Rotate the Carbon hotkey signature so stale deliveries from the previous generation cannot
    // match a newly registered hotkey with the same id.
    atomic_store_explicit(&s->hotkey_sig, (uint32_t)mac_next_hotkey_signature(), memory_order_release);
    atomic_store_explicit(&s->cursor_kind, UI_CURSOR_DEFAULT, memory_order_release);
    if (s->a11y) ui_mac_a11y_set_cursor_override(s->a11y, false);
    free(s->overlay_hits_heap);
    s->overlay_hits_heap = NULL;
    s->overlay_hits_len = 0u;
    s->overlay_hits_blocking = 0u;
    s->overlay_hits_explicit = false;
    set_headless_clip_locked(s, NULL, 0uLL);
    s->left_drag_owner = 0u;
    s->right_mouse_owner = 0u;
    s->middle_drag_owner = 0u;
    s->pointer_on_sibling = false;
    s->has_pending_mouse_down_inactive = false;
    s->pending_mouse_down_inactive = false;
    s->ime_cursor = (UiImeCursor){ 0 };
    s->text_ctx = (UiTextContext){ 0 };
    s->text_ctx_valid = false;
    s->text_ctx_len = 0u;
    s->a11y_sel_valid = false;
    s->a11y_sel_id = 0uLL;
    s->a11y_sel_start = 0u;
    s->a11y_sel_end = 0u;
    if (s->text_ctx_cap > UI_TEXT_CTX_KEEP_CAP) {
        free(s->text_ctx_buf);
        s->text_ctx_buf = NULL;
        s->text_ctx_cap = 0u;
    } else if (s->text_ctx_buf) {
        s->text_ctx_buf[0] = 0u;
    }
    s->ime_preedit_len = 0u;
    s->ime_preedit_sel_start = 0u;
    s->ime_preedit_sel_end = 0u;
    s->ime_preedit[0] = '\0';
    s->ime_saved_sel_valid = false;
    s->ime_commits = (UiImeCommitQueue){ 0 };
    s->ime_handled_key = false;
    s->ime_in_key = false;
    s->ime_had_preedit = false;
    s->ime_key_repeat = false;
    inbox_drop_non_quit_locked(s);
    if (s->headless) s->custom_headless = true;
    if (s->headless || s->is_panel || s->ev_w_16 <= 0 || s->ev_h_16 <= 0) {
        s->ev_w_16 = (int32_t)(s->w_pt * 16u);
        s->ev_h_16 = (int32_t)(s->h_pt * 16u);
    }
    uint64_t ts = shell_now_ns(s);
    if (inbox_push_locked(s, (HostEvent){
        .kind = UI_INBOX_EV_RESIZE, .mods = 0u, .a = s->ev_w_16, .b = s->ev_h_16, .t_ns = ts
    })) {
        s->queued_resize_synthetic = true;
    }
    bool pushed_focus = inbox_push_locked(s, (HostEvent){
        .kind = focused ? UI_EV_FOCUS : UI_EV_BLUR, .mods = focus_mods, .a = 0, .b = 0, .t_ns = ts
    });
    if (focused && pushed_focus) {
        s->last_fka = (focus_mods & UI_FOCUS_FULL_KEYBOARD_ACCESS) != 0u;
        s->fka_synced = true;
    } else {
        s->fka_synced = false;
    }
    pthread_mutex_unlock(&s->mu);
    if (old_a11y) ui_mac_a11y_destroy(old_a11y);
    pthread_mutex_unlock(&s->a11y_mu);

    @autoreleasepool {
        if (!s->headless) {
            close_all_embed_webviews(s);
            s->left_drag_sibling = nil;
            if (s->window) {
                pthread_mutex_lock(&s->a11y_mu);
                if (s->a11y) ui_mac_a11y_reset_cursor_rects(s->a11y);
                pthread_mutex_unlock(&s->a11y_mu);
                (void)sync_overlay_metal_view(s, false);
                if (s->metal_view) [s->window invalidateCursorRectsForView:s->metal_view];
                if (s->overlay_metal_view && !s->overlay_metal_view.isHidden) [s->window invalidateCursorRectsForView:s->overlay_metal_view];
            }
        }
    }
    if (!s->headless) post_wakeup_event();
    return host;
}

#ifdef UI_METAL_TEST
#include <objc/runtime.h>
void ui_shell_test_seed_flags(uint64_t host, uint8_t drag_owner, bool in_live_resize, bool sync_next, bool shadow_dirty);
uint32_t ui_shell_test_flags(uint64_t host);
uint32_t ui_shell_test_pack_wheel_mods(uint64_t flags, uint64_t phase, uint64_t momentum_phase, bool precise);
void ui_shell_test_set_cursor_view(uint64_t host, void *window_or_null, void *view_or_null, UiMacA11y *a11y_or_null);
void ui_shell_test_set_theme_views(uint64_t host, void *window_or_null, void *vibrancy_or_null, void *content_bg_or_null, void *metal_view_or_null, bool headless);
uint32_t ui_shell_test_cursor_kind(uint64_t host);
void *ui_shell_test_nscursor(uint32_t kind);
void ui_shell_test_set_overlay_view(uint64_t host, void *overlay_or_null);
uint32_t ui_shell_test_overlay_state(uint64_t host);
bool ui_shell_test_overlay_blocks_view(uint64_t host, bool overlay_active, void *view_or_null);
bool ui_shell_test_sync_overlay(uint64_t host, void *root_or_null, void *metal_view_or_null, bool want_ov, void **out_overlay);
bool ui_shell_test_window_should_close(uint64_t host);
uint32_t ui_shell_test_app_should_terminate(void);
void ui_shell_test_cmd_quit(void);
void ui_shell_test_reopen(bool has_visible);
bool ui_shell_test_async_wakes(void);
bool ui_shell_test_icon_ready_wake(void);
bool ui_shell_test_ime_repeat(void);
bool ui_shell_test_wheel_phase(void);
bool ui_shell_test_modal_present_no_glyph_budget(void);
uint32_t ui_shell_test_hotkey_sig(uint64_t host);
bool ui_shell_test_frame_intersects_screens(NSRect want, const NSRect *visible_frames, size_t count);
bool ui_shell_test_stored_origin(uint64_t host, float *x_out, float *y_out);
bool ui_metal_test_budget_active_for_live(UiMetal *m);
void ui_metal_test_set_glyph_budget(UiMetal *m, uint32_t min_per_frame, uint64_t budget_ns, bool force);
bool ui_metal_test_glyph_budget_short(UiMetal *m);
uint32_t ui_metal_test_last_emitted_glyphs(UiMetal *m);
extern uint64_t ui_mac_a11y_test_selected_text_notifications(UiMacA11y *a);
uint64_t ui_shell_test_a11y_selected_text_notifications(uint64_t host);

uint64_t ui_shell_test_a11y_selected_text_notifications(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    pthread_mutex_lock(&s->a11y_mu);
    uint64_t n = s->a11y ? ui_mac_a11y_test_selected_text_notifications(s->a11y) : 0uLL;
    pthread_mutex_unlock(&s->a11y_mu);
    return n;
}

void ui_shell_test_seed_flags(uint64_t host, uint8_t drag_owner, bool in_live_resize, bool sync_next, bool shadow_dirty) {
    BORROW_SHELL(s, host);
    if (!s) return;
    s->left_drag_owner = drag_owner;
    s->in_live_resize = in_live_resize;
    s->sync_next_present = sync_next;
    s->shadow_dirty = shadow_dirty;
}

uint32_t ui_shell_test_flags(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    return (s->left_drag_owner != 0u ? 1u : 0u)
         | (s->in_live_resize ? 2u : 0u)
         | (s->sync_next_present ? 4u : 0u)
         | (s->shadow_dirty ? 8u : 0u);
}

uint32_t ui_shell_test_hotkey_sig(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    return atomic_load_explicit(&s->hotkey_sig, memory_order_acquire);
}

bool ui_shell_test_frame_intersects_screens(NSRect want, const NSRect *visible_frames, size_t count) {
    return mac_frame_intersects_visible_screens(want, visible_frames, count);
}

bool ui_shell_test_stored_origin(uint64_t host, float *x_out, float *y_out) {
    BORROW_SHELL(s, host);
    if (!s || !s->has_origin) return false;
    if (x_out) *x_out = s->win_x;
    if (y_out) *y_out = s->win_y;
    return true;
}

uint32_t ui_shell_test_pack_wheel_mods(uint64_t flags, uint64_t phase, uint64_t momentum_phase, bool precise) {
    return pack_wheel_mods((NSEventModifierFlags)flags, (NSEventPhase)phase, (NSEventPhase)momentum_phase, precise);
}

void ui_shell_test_set_cursor_view(uint64_t host, void *window_or_null, void *view_or_null, UiMacA11y *a11y_or_null) {
    BORROW_SHELL(s, host);
    if (!s || !s->headless) return;
    s->window = window_or_null ? (__bridge NSWindow *)window_or_null : nil;
    s->metal_view = view_or_null ? (__bridge NSView *)view_or_null : nil;
    pthread_mutex_lock(&s->a11y_mu);
    if (s->a11y) ui_mac_a11y_destroy(s->a11y);
    s->a11y = a11y_or_null;
    pthread_mutex_unlock(&s->a11y_mu);
}

void ui_shell_test_set_theme_views(uint64_t host, void *window_or_null, void *vibrancy_or_null, void *content_bg_or_null, void *metal_view_or_null, bool headless) {
    BORROW_SHELL(s, host);
    if (!s) return;
    s->window = window_or_null ? (__bridge NSWindow *)window_or_null : nil;
    s->vibrancy = vibrancy_or_null ? (__bridge NSVisualEffectView *)vibrancy_or_null : nil;
    s->content_bg = content_bg_or_null ? (__bridge NSView *)content_bg_or_null : nil;
    s->metal_view = metal_view_or_null ? (__bridge NSView *)metal_view_or_null : nil;
    s->headless = headless;
    if (!window_or_null && headless) {
        s->frost_view = nil;
        s->glass_view = nil;
    }
}

uint32_t ui_shell_test_cursor_kind(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    return atomic_load_explicit(&s->cursor_kind, memory_order_acquire);
}

void *ui_shell_test_nscursor(uint32_t kind) {
    return (__bridge void *)ns_cursor_for(kind);
}

void ui_shell_test_set_overlay_view(uint64_t host, void *overlay_or_null) {
    BORROW_SHELL(s, host);
    if (!s || !s->headless) return;
    s->overlay_metal_view = overlay_or_null ? (__bridge NSView *)overlay_or_null : nil;
}

uint32_t ui_shell_test_overlay_state(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s) return 0u;
    pthread_mutex_lock(&s->mu);
    uint32_t out = (s->overlay_hits_explicit ? 1u : 0u)
                 | (s->overlay_hits_blocking > 0u ? 2u : 0u)
                 | (s->overlay_hits_len > 0u ? 4u : 0u)
                 | ((s->overlay_hits_blocking & 0xFFu) << 8u)
                 | ((s->overlay_hits_len & 0xFFFFu) << 16u);
    pthread_mutex_unlock(&s->mu);
    return out;
}

bool ui_shell_test_overlay_blocks_view(uint64_t host, bool overlay_active, void *view_or_null) {
    BORROW_SHELL(s, host);
    if (!s) return false;
    return shell_overlay_blocks_view(s, overlay_active, view_or_null ? (__bridge NSView *)view_or_null : nil);
}

bool ui_shell_test_sync_overlay(uint64_t host, void *root_or_null, void *metal_view_or_null, bool want_ov, void **out_overlay) {
    if (out_overlay) *out_overlay = NULL;
    BORROW_SHELL(s, host);
    if (!s || !s->headless) return false;
    NSView *root = root_or_null ? (__bridge NSView *)root_or_null : nil;
    NSView *mv = metal_view_or_null ? (__bridge NSView *)metal_view_or_null : nil;
    if (want_ov && !mv) return false;
    NSView *saved_mv = s->metal_view;
    s->metal_view = mv;
    bool toggled = sync_overlay_metal_view_in(s, root, want_ov);
    s->metal_view = saved_mv;
    if (out_overlay) *out_overlay = (__bridge void *)s->overlay_metal_view;
    return toggled;
}

bool ui_shell_test_window_should_close(uint64_t host) {
    @autoreleasepool {
        UiWinDelegate *del = [[UiWinDelegate alloc] init];
        del.shellHandle = host;
        id dummy = [[NSObject alloc] init];
        return [del windowShouldClose:dummy] != NO;
    }
}

uint32_t ui_shell_test_app_should_terminate(void) {
    @autoreleasepool {
        UiAppDelegate *del = g_app_delegate ? g_app_delegate : [[UiAppDelegate alloc] init];
        return (uint32_t)[del applicationShouldTerminate:NSApp];
    }
}

void ui_shell_test_cmd_quit(void) {
    @autoreleasepool {
        UiAppDelegate *del = g_app_delegate ? g_app_delegate : [[UiAppDelegate alloc] init];
        [del cmdQuit:nil];
    }
}

void ui_shell_test_reopen(bool has_visible) {
    @autoreleasepool {
        UiAppDelegate *del = g_app_delegate ? g_app_delegate : [[UiAppDelegate alloc] init];
        (void)[del applicationShouldHandleReopen:NSApp hasVisibleWindows:(has_visible ? YES : NO)];
    }
}

static uint64_t async_wake_handled_live(uint64_t host, const HostEvent *ev, uint64_t ctx) {
    (void)host;
    (void)ev;
    (void)ctx;
    return 1u;
}

static bool async_wake_drain(void) {
    @autoreleasepool {
        for (int i = 0; i < 64; i++) {
            (void)[[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate distantPast]];
            bool saw_event = false;
            while ([NSApp nextEventMatchingMask:NSEventMaskAny
                                        untilDate:[NSDate distantPast]
                                           inMode:NSDefaultRunLoopMode
                                          dequeue:YES] != nil) {
                saw_event = true;
            }
            if (!saw_event && !ui_shell_wake_is_pending(&g_wake_pending)) break;
        }
        if (ui_shell_wake_is_pending(&g_wake_pending)) {
            for (int i = 0; i < 64; i++) {
                (void)CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
                while ([NSApp nextEventMatchingMask:NSEventMaskAny
                                            untilDate:[NSDate distantPast]
                                               inMode:NSDefaultRunLoopMode
                                              dequeue:YES] != nil) {
                }
                if (!ui_shell_wake_is_pending(&g_wake_pending)) break;
            }
        }
        bool drained = !ui_shell_wake_is_pending(&g_wake_pending);
        if (!drained) fprintf(stderr, "async_wakes failed: wakeup flag did not drain\n");
        return drained;
    }
}

static bool async_wake_reset(void) {
    return async_wake_drain();
}

static bool async_wake_clear_inbox(uint64_t host) {
    if (!async_wake_drain()) return false;
    HostEvent tmp[8] = { 0 };
    for (int i = 0; i < 64; i++) {
        if (blood_ui_poll_live(host, 0, tmp, 8, NULL, 0) == 0u) break;
    }
    return true;
}

static bool async_wake_fire_and_wait(
    uint64_t host, const char *label, void (^fire)(void), HostEvent *out
) {
    if (!async_wake_reset()) return false;
    __block bool fired = false;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        fire();
        fired = true;
    });
    HostEvent evs[8];
    memset(evs, 0, sizeof(evs));
    uint64_t t0 = mac_mono_ns();
    uint64_t budget_ns = 2500uLL * 1000000uLL;
    uint64_t n = 0u;
    uint64_t elapsed_ms = 0u;
    for (;;) {
        elapsed_ms = (mac_mono_ns() - t0) / 1000000uLL;
        if (n > 0u || fired || elapsed_ms >= 1000uLL) break;
        uint64_t elapsed_ns = mac_mono_ns() - t0;
        uint64_t wait_ns = elapsed_ns < budget_ns ? budget_ns - elapsed_ns : 0u;
        uint64_t rem_ms = (wait_ns + 999999uLL) / 1000000uLL;
        n = blood_ui_poll_live(host, rem_ms, evs, 8, NULL, 0);
    }
    if (!fired || n != 1u || elapsed_ms >= 1000u) {
        fprintf(stderr, "async_wakes failed: %s n=%llu fired=%d elapsed_ms=%llu\n",
                label, (unsigned long long)n, fired ? 1 : 0, (unsigned long long)elapsed_ms);
        return false;
    }
    *out = evs[0];
    return true;
}

bool ui_shell_test_async_wakes(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "async_wakes failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) {
            fprintf(stderr, "async_wakes failed: no NSApp\n");
            return false;
        }
        const char title[] = "async-wakes";
        uint64_t h = blood_ui_open(200, 150, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
        if (!h) {
            fprintf(stderr, "async_wakes failed: open\n");
            return false;
        }
        UiMetalView *view = [[UiMetalView alloc] initWithFrame:NSMakeRect(0, 0, 200, 150)];
        view.shellHandle = h;

        bool orig_headless = false;
        NSView *orig_view = nil;
        bool orig_in_live_resize = false;
        bool orig_ime_in_key = false;
        bool orig_in_appkit_send = tl_live_poll.in_appkit_send;
        bool state_set = false;
        {
            MacShell *ms = borrow_shell(h);
            if (ms) {
                orig_headless = ms->headless;
                orig_view = ms->metal_view;
                orig_in_live_resize = ms->in_live_resize;
                pthread_mutex_lock(&ms->mu);
                orig_ime_in_key = ms->ime_in_key;
                pthread_mutex_unlock(&ms->mu);
                ms->headless = false;
                ms->metal_view = view;
                state_set = true;
            }
            end_shell_borrow(ms);
        }
        if (!state_set) {
            fprintf(stderr, "async_wakes failed: borrow\n");
            view.shellHandle = 0uLL;
            blood_ui_close(h);
            return false;
        }

        bool ok = true;
        HostEvent ev = { 0 };

        if (async_wake_fire_and_wait(h, "setFrameSize", ^{
                [view setFrameSize:NSMakeSize(320, 240)];
            }, &ev)) {
            if (!(ev.kind == 2u && ev.a == 320 * 16 && ev.b == 240 * 16)) {
                fprintf(stderr, "async_wakes failed: setFrameSize kind=%u a=%d b=%d\n",
                        ev.kind, ev.a, ev.b);
                ok = false;
            }
        } else {
            ok = false;
        }

        if (ok && async_wake_fire_and_wait(h, "setMarkedText", ^{
                [view setMarkedText:@"ka"
                      selectedRange:NSMakeRange(2, 0)
                   replacementRange:NSMakeRange(NSNotFound, 0)];
            }, &ev)) {
            if (!(ev.kind == UI_EV_PREEDIT && ev.mods == 2u)) {
                fprintf(stderr, "async_wakes failed: setMarkedText kind=%u mods=%u\n",
                        ev.kind, ev.mods);
                ok = false;
            }
        } else {
            ok = false;
        }

        if (ok && async_wake_fire_and_wait(h, "unmarkText", ^{
                [view unmarkText];
            }, &ev)) {
            if (!(ev.kind == UI_EV_PREEDIT && ev.mods == 0u)) {
                fprintf(stderr, "async_wakes failed: unmarkText kind=%u mods=%u\n",
                        ev.kind, ev.mods);
                ok = false;
            }
        } else {
            ok = false;
        }

        if (ok && async_wake_fire_and_wait(h, "insertText", ^{
                [view insertText:@"hi" replacementRange:NSMakeRange(NSNotFound, 0)];
            }, &ev)) {
            if (!(ev.kind == UI_EV_COMMIT && ev.a == 2 && ev.b == 'h')) {
                fprintf(stderr, "async_wakes failed: insertText kind=%u a=%d b=%d\n",
                        ev.kind, ev.a, ev.b);
                ok = false;
            }
        } else {
            ok = false;
        }

        // Suppression guards: no push or suppressed wakeup must leave g_wake_pending false.
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            [view unmarkText];
            if (ui_shell_wake_is_pending(&g_wake_pending)) {
                fprintf(stderr, "async_wakes failed: idle unmarkText posted wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            [view insertText:@"" replacementRange:NSMakeRange(NSNotFound, 0)];
            if (ui_shell_wake_is_pending(&g_wake_pending)) {
                fprintf(stderr, "async_wakes failed: empty insertText posted wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }
        // Live-resize queued fallback (no active live callback) must still wake AppKit.
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            MacShell *ms = borrow_shell(h);
            if (ms) ms->in_live_resize = true;
            end_shell_borrow(ms);
            [view setFrameSize:NSMakeSize(330, 250)];
            bool woke = ui_shell_wake_is_pending(&g_wake_pending);
            MacShell *mr = borrow_shell(h);
            if (mr) mr->in_live_resize = false;
            end_shell_borrow(mr);
            if (!woke) {
                fprintf(stderr, "async_wakes failed: live-resize queued setFrameSize missed wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }
        // A live callback that consumes the resize (handled != 0) must not post a wakeup.
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            LivePollScope saved_live = tl_live_poll;
            tl_live_poll = (LivePollScope){
                .fn = async_wake_handled_live,
                .ctx = 0u,
                .active = true,
                .in_appkit_send = false,
                .in_callback = false,
            };
            MacShell *ms = borrow_shell(h);
            if (ms) ms->in_live_resize = true;
            end_shell_borrow(ms);
            [view setFrameSize:NSMakeSize(340, 260)];
            bool quiet = !ui_shell_wake_is_pending(&g_wake_pending);
            MacShell *mr = borrow_shell(h);
            if (mr) mr->in_live_resize = false;
            end_shell_borrow(mr);
            tl_live_poll = saved_live;
            if (!quiet) {
                fprintf(stderr, "async_wakes failed: handled live-resize setFrameSize posted wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            MacShell *ms = borrow_shell(h);
            if (ms) {
                pthread_mutex_lock(&ms->mu);
                ms->ime_in_key = true;
                pthread_mutex_unlock(&ms->mu);
            }
            end_shell_borrow(ms);
            [view insertText:@"x" replacementRange:NSMakeRange(NSNotFound, 0)];
            bool quiet = !ui_shell_wake_is_pending(&g_wake_pending);
            MacShell *mr = borrow_shell(h);
            if (mr) {
                pthread_mutex_lock(&mr->mu);
                mr->ime_in_key = false;
                pthread_mutex_unlock(&mr->mu);
            }
            end_shell_borrow(mr);
            if (!quiet) {
                fprintf(stderr, "async_wakes failed: ime_in_key insertText posted wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            tl_live_poll.in_appkit_send = true;
            [view insertText:@"y" replacementRange:NSMakeRange(NSNotFound, 0)];
            bool quiet = !ui_shell_wake_is_pending(&g_wake_pending);
            tl_live_poll.in_appkit_send = false;
            if (!quiet) {
                fprintf(stderr, "async_wakes failed: in_appkit_send insertText posted wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            tl_live_poll.in_appkit_send = true;
            [view setFrameSize:NSMakeSize(350, 270)];
            bool quiet = !ui_shell_wake_is_pending(&g_wake_pending);
            tl_live_poll.in_appkit_send = false;
            if (!quiet) {
                fprintf(stderr, "async_wakes failed: in_appkit_send setFrameSize posted wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }
        if (ok && !async_wake_reset()) ok = false;
        if (ok) {
            MacShell *ms = borrow_shell(h);
            if (ms) ms->headless = true;
            end_shell_borrow(ms);
            [view setFrameSize:NSMakeSize(360, 280)];
            [view insertText:@"z" replacementRange:NSMakeRange(NSNotFound, 0)];
            bool quiet = !ui_shell_wake_is_pending(&g_wake_pending);
            MacShell *mr = borrow_shell(h);
            if (mr) mr->headless = false;
            end_shell_borrow(mr);
            if (!quiet) {
                fprintf(stderr, "async_wakes failed: headless resize/insertText posted wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }

        if (!async_wake_clear_inbox(h)) ok = false;
        view.shellHandle = 0uLL;
        {
            MacShell *ms = borrow_shell(h);
            if (ms) {
                ms->headless = orig_headless;
                ms->metal_view = orig_view;
                ms->in_live_resize = orig_in_live_resize;
                pthread_mutex_lock(&ms->mu);
                ms->ime_in_key = orig_ime_in_key;
                pthread_mutex_unlock(&ms->mu);
            }
            end_shell_borrow(ms);
        }
        tl_live_poll.in_appkit_send = orig_in_appkit_send;
        blood_ui_close(h);
        return ok;
    }
}

static uint64_t icon_wake_unhandled_live(uint64_t host, const HostEvent *ev, uint64_t ctx) {
    (void)host;
    (void)ev;
    (void)ctx;
    return 0u;
}

bool ui_shell_test_icon_ready_wake(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "icon_wake failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) {
            fprintf(stderr, "icon_wake failed: no NSApp\n");
            return false;
        }
        const char title[] = "icon-wake";
        uint64_t h = blood_ui_open(300, 200, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
        if (!h) {
            fprintf(stderr, "icon_wake failed: open\n");
            return false;
        }
        UiMetalView *view = [[UiMetalView alloc] initWithFrame:NSMakeRect(0, 0, 300, 200)];
        view.shellHandle = h;

        bool orig_headless = false;
        bool orig_in_live_resize = false;
        bool orig_link_running = false;
        bool orig_in_appkit_send = tl_live_poll.in_appkit_send;
        int32_t orig_ev_w_16 = 0;
        int32_t orig_ev_h_16 = 0;
        bool orig_repaint_pending = false;
        bool orig_queued_resize_synthetic = false;
        NSView *orig_view = nil;
        bool state_set = false;
        {
            MacShell *ms = borrow_shell(h);
            if (ms) {
                orig_headless = ms->headless;
                orig_view = ms->metal_view;
                orig_in_live_resize = ms->in_live_resize;
                orig_link_running = ms->link_running;
                ms->headless = false;
                ms->metal_view = view;
                pthread_mutex_lock(&ms->mu);
                orig_ev_w_16 = ms->ev_w_16;
                orig_ev_h_16 = ms->ev_h_16;
                orig_repaint_pending = ms->repaint_pending;
                orig_queued_resize_synthetic = ms->queued_resize_synthetic;
                ui_shell_core_set_visible(&ms->core, true);
                ms->ev_w_16 = 300 * 16 + 8;
                ms->ev_h_16 = 200 * 16 + 4;
                ms->repaint_pending = false;
                ms->queued_resize_synthetic = false;
                pthread_mutex_unlock(&ms->mu);
                state_set = true;
            }
            end_shell_borrow(ms);
        }
        if (!state_set) {
            fprintf(stderr, "icon_wake failed: borrow\n");
            view.shellHandle = 0uLL;
            blood_ui_close(h);
            return false;
        }

        bool ok = true;
        HostEvent ev = { 0 };

        // 1. on_icon_ready queues EV_RESIZE at the recorded logical size, not EV_TICK.
        if (ok && async_wake_fire_and_wait(h, "on_icon_ready", ^{
                MacShell *ms = borrow_shell(h);
                if (ms) on_icon_ready(ms);
                end_shell_borrow(ms);
            }, &ev)) {
            if (!(ev.kind == 2u && ev.a == 300 * 16 + 8 && ev.b == 200 * 16 + 4)) {
                fprintf(stderr, "icon_wake failed: on_icon_ready kind=%u a=%d b=%d\n",
                        ev.kind, ev.a, ev.b);
                ok = false;
            }
        } else {
            ok = false;
        }

        // 2. An already-queued EV_RESIZE is preserved and not overwritten by on_icon_ready.
        if (ok) {
            if (!async_wake_clear_inbox(h)) ok = false;
            if (ok && !blood_ui_post_event(h, 2u, 0u, 410 * 16, 260 * 16)) ok = false;
            if (ok) {
                MacShell *ms = borrow_shell(h);
                if (ms) on_icon_ready(ms);
                end_shell_borrow(ms);
                if (!async_wake_reset()) ok = false;
            }
            HostEvent evs[4] = { 0 };
            uint64_t n = ok ? blood_ui_poll_live(h, 0, evs, 4, NULL, 0) : 0u;
            if (!(n == 1u && evs[0].kind == 2u && evs[0].a == 410 * 16 && evs[0].b == 260 * 16)) {
                fprintf(stderr, "icon_wake failed: queued resize n=%llu kind=%u a=%d b=%d\n",
                        (unsigned long long)n, evs[0].kind, evs[0].a, evs[0].b);
                ok = false;
            }
        }

        // 3. Hidden shell latches repaint_pending and queues nothing; becoming visible flushes it.
        if (ok) {
            {
                MacShell *ms = borrow_shell(h);
                if (ms) {
                    pthread_mutex_lock(&ms->mu);
                    ui_shell_core_set_visible(&ms->core, false);
                    pthread_mutex_unlock(&ms->mu);
                }
                end_shell_borrow(ms);
            }
            if (!async_wake_reset()) ok = false;
            MacShell *ms = borrow_shell(h);
            if (ms) on_icon_ready(ms);
            end_shell_borrow(ms);
            HostEvent evs[4] = { 0 };
            uint64_t n = blood_ui_poll_live(h, 0, evs, 4, NULL, 0);
            bool pending = false;
            MacShell *mp = borrow_shell(h);
            if (mp) {
                pthread_mutex_lock(&mp->mu);
                pending = mp->repaint_pending;
                pthread_mutex_unlock(&mp->mu);
            }
            end_shell_borrow(mp);
            if (!(n == 0u && pending)) {
                fprintf(stderr, "icon_wake failed: hidden shell n=%llu pending=%d\n",
                        (unsigned long long)n, pending ? 1 : 0);
                ok = false;
            }
            if (ok) {
                if (!blood_ui_set_visible(h, 1)) ok = false;
                bool pending2 = true;
                MacShell *mq = borrow_shell(h);
                if (mq) {
                    pthread_mutex_lock(&mq->mu);
                    pending2 = mq->repaint_pending;
                    pthread_mutex_unlock(&mq->mu);
                }
                end_shell_borrow(mq);
                HostEvent evs2[4] = { 0 };
                uint64_t n2 = blood_ui_poll_live(h, 0, evs2, 4, NULL, 0);
                if (!(n2 == 1u && evs2[0].kind == 2u && evs2[0].a == 300 * 16 + 8 &&
                      evs2[0].b == 200 * 16 + 4 && !pending2)) {
                    fprintf(stderr, "icon_wake failed: visible flush n=%llu kind=%u a=%d b=%d pending=%d\n",
                            (unsigned long long)n2, evs2[0].kind, evs2[0].a, evs2[0].b, pending2 ? 1 : 0);
                    ok = false;
                }
            }
        }

        // 4. onDisplayLink live-modal path posts a wakeup when the live callback leaves the tick queued.
        if (ok) {
            if (!async_wake_reset()) ok = false;
            LivePollScope saved_live = tl_live_poll;
            tl_live_poll = (LivePollScope){
                .fn = icon_wake_unhandled_live,
                .ctx = 0u,
                .active = true,
                .in_appkit_send = false,
                .in_callback = false,
            };
            {
                MacShell *ms = borrow_shell(h);
                if (ms) {
                    ms->in_live_resize = true;
                    ms->link_running = true;
                }
                end_shell_borrow(ms);
            }
            UiWinDelegate *del = [[UiWinDelegate alloc] init];
            del.shellHandle = h;
            [del onDisplayLink:nil];
            bool woke = ui_shell_wake_is_pending(&g_wake_pending);
            del.shellHandle = 0uLL;
            {
                MacShell *mr = borrow_shell(h);
                if (mr) {
                    mr->in_live_resize = false;
                    mr->link_running = false;
                }
                end_shell_borrow(mr);
            }
            tl_live_poll = saved_live;
            if (!woke) {
                fprintf(stderr, "icon_wake failed: live-modal onDisplayLink missed wakeup\n");
                ok = false;
            }
            if (!async_wake_clear_inbox(h)) ok = false;
        }

        // 5. Programmatic resize updates a queued synthetic EV_RESIZE but never rewrites a genuine one.
        if (ok) {
            if (!async_wake_reset()) ok = false;
            if (ok) {
                MacShell *ms = borrow_shell(h);
                if (ms) on_icon_ready(ms);
                end_shell_borrow(ms);
            }
            if (ok && !async_wake_reset()) ok = false;
            bool synthetic = false;
            MacShell *mu = borrow_shell(h);
            if (mu) {
                shell_record_ev_size(mu, 400 * 16, 250 * 16);
                pthread_mutex_lock(&mu->mu);
                synthetic = mu->queued_resize_synthetic;
                pthread_mutex_unlock(&mu->mu);
            }
            end_shell_borrow(mu);
            HostEvent evs[4] = { 0 };
            uint64_t n = ok ? blood_ui_poll_live(h, 0, evs, 4, NULL, 0) : 0u;
            if (!(synthetic && n == 1u && evs[0].kind == 2u &&
                  evs[0].a == 400 * 16 && evs[0].b == 250 * 16)) {
                fprintf(stderr, "icon_wake failed: synthetic resize update synthetic=%d n=%llu kind=%u a=%d b=%d\n",
                        synthetic ? 1 : 0, (unsigned long long)n, evs[0].kind, evs[0].a, evs[0].b);
                ok = false;
            }
            if (ok) {
                if (!blood_ui_post_event(h, 2u, 0u, 410 * 16, 260 * 16)) ok = false;
                bool not_synthetic = false;
                MacShell *mg = borrow_shell(h);
                if (mg) {
                    shell_record_ev_size(mg, 500 * 16, 300 * 16);
                    pthread_mutex_lock(&mg->mu);
                    not_synthetic = !mg->queued_resize_synthetic;
                    pthread_mutex_unlock(&mg->mu);
                }
                end_shell_borrow(mg);
                HostEvent evs2[4] = { 0 };
                uint64_t n2 = ok ? blood_ui_poll_live(h, 0, evs2, 4, NULL, 0) : 0u;
                if (!(not_synthetic && n2 == 1u && evs2[0].kind == 2u &&
                      evs2[0].a == 410 * 16 && evs2[0].b == 260 * 16)) {
                    fprintf(stderr, "icon_wake failed: genuine resize overwritten synthetic=%d n=%llu kind=%u a=%d b=%d\n",
                            not_synthetic ? 0 : 1, (unsigned long long)n2, evs2[0].kind, evs2[0].a, evs2[0].b);
                    ok = false;
                }
                if (!async_wake_reset()) ok = false;
            }
        }

        // 6. A full inbox latches repaint_pending; draining flushes the synthetic EV_RESIZE instead of stranding it.
        if (ok) {
            if (!async_wake_reset()) ok = false;
            if (ok) {
                MacShell *ms = borrow_shell(h);
                if (ms) {
                    pthread_mutex_lock(&ms->mu);
                    ms->inbox_head = 0u;
                    ms->inbox_tail = 0u;
                    ms->queued_resize_synthetic = false;
                    ms->repaint_pending = false;
                    ms->wake_pending = false;
                    ms->fd_overflow = false;
                    ms->quit_pending = false;
                    ms->quit_pending_mods = 0u;
                    ms->quit_pending_ns = 0uLL;
                    ms->ev_w_16 = 300 * 16 + 8;
                    ms->ev_h_16 = 200 * 16 + 4;
                    ui_shell_core_set_visible(&ms->core, true);
                    pthread_mutex_unlock(&ms->mu);
                }
                end_shell_borrow(ms);
                for (uint32_t i = 0u; i < INBOX_CAP - 1u; i++) {
                    if (!blood_ui_post_event(h, 7u, 0u, (int64_t)('a' + (i % 26u)), 0)) {
                        fprintf(stderr, "icon_wake failed: inbox saturation at %u\n", i);
                        ok = false;
                        break;
                    }
                }
            }
            if (ok) {
                MacShell *ms = borrow_shell(h);
                if (ms) on_icon_ready(ms);
                end_shell_borrow(ms);
                bool pending = false;
                bool match = false;
                MacShell *mp = borrow_shell(h);
                if (mp) {
                    pthread_mutex_lock(&mp->mu);
                    pending = mp->repaint_pending;
                    pthread_mutex_unlock(&mp->mu);
                    match = match_live_inbox_pending(mp, NULL);
                }
                end_shell_borrow(mp);
                bool any_pending = any_live_inbox_pending();
                if (!(pending && match && any_pending)) {
                    fprintf(stderr, "icon_wake failed: full inbox pending=%d match=%d any=%d\n",
                            pending ? 1 : 0, match ? 1 : 0, any_pending ? 1 : 0);
                    ok = false;
                }
            }
            if (ok) {
                HostEvent drained[INBOX_CAP];
                memset(drained, 0, sizeof(drained));
                uint64_t written = 0u;
                bool pending2 = true;
                bool has_resize = false;
                int32_t ra = 0, rb = 0;
                bool queued_synth = false;
                MacShell *md = borrow_shell(h);
                if (md) {
                    pthread_mutex_lock(&md->mu);
                    written = inbox_drain_locked(md, drained, INBOX_CAP);
                    pending2 = md->repaint_pending;
                    queued_synth = md->queued_resize_synthetic;
                    for (uint32_t idx = md->inbox_head; idx != md->inbox_tail; idx = (idx + 1u) % INBOX_CAP) {
                        if (md->inbox[idx].kind == 2u && md->inbox[idx].mods == 0u) {
                            has_resize = true;
                            ra = md->inbox[idx].a;
                            rb = md->inbox[idx].b;
                            break;
                        }
                    }
                    pthread_mutex_unlock(&md->mu);
                }
                end_shell_borrow(md);
                if (!(written == INBOX_CAP - 1u && !pending2 && has_resize && queued_synth &&
                      ra == 300 * 16 + 8 && rb == 200 * 16 + 4)) {
                    fprintf(stderr, "icon_wake failed: drain flush written=%llu pending=%d resize=%d queued_synth=%d a=%d b=%d\n",
                            (unsigned long long)written, pending2 ? 1 : 0, has_resize ? 1 : 0, queued_synth ? 1 : 0, ra, rb);
                    ok = false;
                }
            }
            if (ok) {
                MacShell *ms = borrow_shell(h);
                if (ms) {
                    pthread_mutex_lock(&ms->mu);
                    ms->inbox_head = 0u;
                    ms->inbox_tail = 0u;
                    ms->queued_resize_synthetic = false;
                    ms->wake_pending = false;
                    ms->fd_overflow = false;
                    ms->quit_pending = false;
                    ms->quit_pending_mods = 0u;
                    ms->quit_pending_ns = 0uLL;
                    ms->repaint_pending = true;
                    ms->ev_w_16 = 300 * 16 + 8;
                    ms->ev_h_16 = 200 * 16 + 4;
                    ui_shell_core_set_visible(&ms->core, true);
                    pthread_mutex_unlock(&ms->mu);
                }
                end_shell_borrow(ms);
                bool any_visible = any_live_inbox_pending();
                MacShell *mh = borrow_shell(h);
                if (mh) {
                    pthread_mutex_lock(&mh->mu);
                    ui_shell_core_set_visible(&mh->core, false);
                    pthread_mutex_unlock(&mh->mu);
                }
                end_shell_borrow(mh);
                bool any_hidden = any_live_inbox_pending();
                if (!(any_visible && !any_hidden)) {
                    fprintf(stderr, "icon_wake failed: repaint pending visible=%d hidden=%d\n",
                            any_visible ? 1 : 0, any_hidden ? 1 : 0);
                    ok = false;
                }
            }
        }

        if (!async_wake_clear_inbox(h)) ok = false;
        view.shellHandle = 0uLL;
        {
            MacShell *ms = borrow_shell(h);
            if (ms) {
                pthread_mutex_lock(&ms->mu);
                ui_shell_core_set_visible(&ms->core, false);
                ms->repaint_pending = orig_repaint_pending;
                ms->queued_resize_synthetic = orig_queued_resize_synthetic;
                ms->ev_w_16 = orig_ev_w_16;
                ms->ev_h_16 = orig_ev_h_16;
                pthread_mutex_unlock(&ms->mu);
                ms->headless = orig_headless;
                ms->metal_view = orig_view;
                ms->in_live_resize = orig_in_live_resize;
                ms->link_running = orig_link_running;
            }
            end_shell_borrow(ms);
        }
        tl_live_poll.in_appkit_send = orig_in_appkit_send;
        blood_ui_close(h);
        return ok;
    }
}

static bool ime_repeat_post_key_code(NSWindow *win, NSString *chars, BOOL is_repeat, unsigned short key_code) {
    NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                  location:NSZeroPoint
                            modifierFlags:(NSEventModifierFlags)0
                                timestamp:0.0
                             windowNumber:win.windowNumber
                                  context:nil
                               characters:chars
              charactersIgnoringModifiers:chars
                                isARepeat:is_repeat
                                  keyCode:key_code];
    if (!e) return false;
    [NSApp postEvent:e atStart:NO];
    return true;
}

static bool ime_repeat_post_key(NSWindow *win, NSString *chars, BOOL is_repeat) {
    return ime_repeat_post_key_code(win, chars, is_repeat, 38);
}

static bool ime_repeat_find_commit(uint64_t h, HostEvent *commit_out, uint8_t *bytes_out, uint64_t cap, uint64_t *len_out) {
    HostEvent evs[8];
    for (int pass = 0; pass < 4; pass++) {
        uint64_t n = blood_ui_poll(h, 0, evs, 8);
        for (uint64_t i = 0; i < n; i++) {
            if (evs[i].kind == UI_EV_COMMIT) {
                *commit_out = evs[i];
                *len_out = blood_ui_ime_commit(h, bytes_out, cap);
                return true;
            }
        }
        if (n == 0u) break;
    }
    return false;
}

static bool ime_repeat_find_kind(uint64_t h, uint32_t kind, HostEvent *out) {
    HostEvent evs[8];
    for (int pass = 0; pass < 4; pass++) {
        uint64_t n = blood_ui_poll(h, 0, evs, 8);
        for (uint64_t i = 0; i < n; i++) {
            if (evs[i].kind == kind) {
                *out = evs[i];
                return true;
            }
        }
        if (n == 0u) break;
    }
    return false;
}

static bool ime_repeat_test_latch(uint64_t h) {
    bool latched = false;
    {
        BORROW_SHELL(ms, h);
        if (ms) {
            pthread_mutex_lock(&ms->mu);
            ms->ime_key_repeat = true;
            pthread_mutex_unlock(&ms->mu);
            latched = true;
        }
    }
    return latched;
}

static bool ime_repeat_test_clear(uint64_t h) {
    bool clear = false;
    {
        BORROW_SHELL(ms, h);
        if (ms) {
            pthread_mutex_lock(&ms->mu);
            clear = !ms->ime_key_repeat;
            pthread_mutex_unlock(&ms->mu);
        }
    }
    return clear;
}

bool ui_shell_test_ime_repeat(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "ime_repeat failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) {
            fprintf(stderr, "ime_repeat failed: no NSApp\n");
            return false;
        }
        const char title[] = "ime-repeat";
        uint64_t h = blood_ui_open(200, 100, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) {
            fprintf(stderr, "ime_repeat failed: open\n");
            return false;
        }
        NSWindow *win = nil;
        UiMetalView *mv = nil;
        {
            BORROW_SHELL(ms, h);
            if (ms) {
                win = ms->window;
                mv = [ms->metal_view isKindOfClass:[UiMetalView class]] ? (UiMetalView *)ms->metal_view : nil;
            }
        }
        if (!win || !mv) {
            fprintf(stderr, "ime_repeat failed: no window or metal view\n");
            blood_ui_close(h);
            return false;
        }
        (void)[win makeFirstResponder:mv];
        UiImeCursor cur = { .x = 10.0f, .y = 10.0f, .w = 2.0f, .h = 14.0f, .active = 1u };
        bool ok = blood_ui_set_ime_cursor(h, &cur, 1u) != 0u;
        if (!ok) fprintf(stderr, "ime_repeat failed: set_ime_cursor\n");
        HostEvent initial[8];
        for (int i = 0; i < 16 && ok; i++) {
            if (blood_ui_poll(h, 0, initial, 8) == 0u) break;
        }

        uint8_t bytes[64];
        HostEvent ev = { 0 };
        uint64_t len = 0u;

        // (a) Fresh keyDown 'j' -> uncomposed press commit (mods == 0).
        if (ok && !ime_repeat_post_key(win, @"j", NO)) {
            fprintf(stderr, "ime_repeat failed: post press key\n");
            ok = false;
        }
        if (ok) {
            len = 0u;
            ev = (HostEvent){ 0 };
            if (!ime_repeat_find_commit(h, &ev, bytes, sizeof(bytes), &len) ||
                ev.mods != 0u || len != 1u || bytes[0] != 'j') {
                fprintf(stderr, "ime_repeat failed: press mods=%u len=%llu byte=%u\n",
                        ev.mods, (unsigned long long)len, len > 0u ? (unsigned)bytes[0] : 0u);
                ok = false;
            }
        }

        // (b) Repeat keyDown 'j' -> uncomposed repeat commit (mods == UI_MOD_REPEAT).
        if (ok && !ime_repeat_post_key(win, @"j", YES)) {
            fprintf(stderr, "ime_repeat failed: post repeat key\n");
            ok = false;
        }
        if (ok) {
            len = 0u;
            ev = (HostEvent){ 0 };
            if (!ime_repeat_find_commit(h, &ev, bytes, sizeof(bytes), &len) ||
                ev.mods != UI_MOD_REPEAT || len != 1u || bytes[0] != 'j') {
                fprintf(stderr, "ime_repeat failed: repeat mods=%u len=%llu byte=%u\n",
                        ev.mods, (unsigned long long)len, len > 0u ? (unsigned)bytes[0] : 0u);
                ok = false;
            }
        }
        if (ok && !ime_repeat_test_clear(h)) {
            fprintf(stderr, "ime_repeat failed: repeat key left ime_key_repeat set\n");
            ok = false;
        }

        // (b2) Skipping interpretKeyEvents skips all NSTextInputClient callbacks; the post-return
        // reset still clears the latched repeat flag.
        if (ok) {
            if (blood_ui_set_ime_cursor(h, &cur, 1u) == 0u) {
                fprintf(stderr, "ime_repeat failed: reactivate ime_cursor for skip test\n");
                ok = false;
            }
        }
        if (ok) {
            tl_test_ime_skip_host = h;
            tl_test_ime_skip_hits = 0;
            tl_test_ime_skip_saw_repeat = false;
            tl_test_ime_skip_interpret = true;
            if (!ime_repeat_post_key(win, @"j", YES)) {
                fprintf(stderr, "ime_repeat failed: post skipped repeat key\n");
                ok = false;
            }
            if (ok) {
                bool saw_commit = false;
                bool saw_preedit = false;
                HostEvent drain[8];
                for (int pass = 0; pass < 4; pass++) {
                    uint64_t n = blood_ui_poll(h, 0, drain, 8);
                    for (uint64_t i = 0; i < n; i++) {
                        if (drain[i].kind == UI_EV_COMMIT) saw_commit = true;
                        if (drain[i].kind == UI_EV_PREEDIT) saw_preedit = true;
                    }
                    if (n == 0u) break;
                }
                if (saw_commit || saw_preedit) {
                    fprintf(stderr, "ime_repeat failed: skipped interpret emitted commit=%d preedit=%d\n",
                            saw_commit ? 1 : 0, saw_preedit ? 1 : 0);
                    ok = false;
                }
            }
            tl_test_ime_skip_interpret = false;
            tl_test_ime_skip_host = 0uLL;
            if (ok && (tl_test_ime_skip_hits != 1 || !tl_test_ime_skip_saw_repeat)) {
                fprintf(stderr, "ime_repeat failed: skipped interpret hits=%d saw_repeat=%d\n",
                        tl_test_ime_skip_hits, tl_test_ime_skip_saw_repeat ? 1 : 0);
                ok = false;
            }
            if (ok && !ime_repeat_test_clear(h)) {
                fprintf(stderr, "ime_repeat failed: post-return reset left ime_key_repeat set\n");
                ok = false;
            }
        }

        // (c) A composed commit during a repeated key event carries UI_COMMIT_COMPOSED only.
        if (ok) {
            [mv setMarkedText:@"a" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            bool saw_preedit = false;
            HostEvent drain[8];
            for (int pass = 0; pass < 4 && !saw_preedit; pass++) {
                uint64_t n = blood_ui_poll(h, 0, drain, 8);
                for (uint64_t i = 0; i < n; i++) {
                    if (drain[i].kind == UI_EV_PREEDIT) saw_preedit = true;
                }
                if (n == 0u) break;
            }
            if (!saw_preedit) {
                fprintf(stderr, "ime_repeat failed: no preedit event\n");
                ok = false;
            }
            if (ok) {
                {
                    BORROW_SHELL(ms, h);
                    if (ms) {
                        pthread_mutex_lock(&ms->mu);
                        ms->ime_in_key = true;
                        ms->ime_key_repeat = true;
                        ms->ime_had_preedit = true;
                        pthread_mutex_unlock(&ms->mu);
                    }
                }
                [mv insertText:@"b" replacementRange:NSMakeRange(NSNotFound, 0)];
                len = 0u;
                ev = (HostEvent){ 0 };
                if (!ime_repeat_find_commit(h, &ev, bytes, sizeof(bytes), &len) ||
                    ev.mods != UI_COMMIT_COMPOSED || len != 1u || bytes[0] != 'b') {
                    fprintf(stderr, "ime_repeat failed: composed mods=%u len=%llu byte=%u\n",
                            ev.mods, (unsigned long long)len, len > 0u ? (unsigned)bytes[0] : 0u);
                    ok = false;
                }
                if (ok && !ime_repeat_test_clear(h)) {
                    fprintf(stderr, "ime_repeat failed: composed insertText left ime_key_repeat set\n");
                    ok = false;
                }
                {
                    BORROW_SHELL(ms, h);
                    if (ms) {
                        pthread_mutex_lock(&ms->mu);
                        ms->ime_in_key = false;
                        ms->ime_had_preedit = false;
                        pthread_mutex_unlock(&ms->mu);
                    }
                }
            }
        }

        // (d) Out-of-band insertText after the key event returns has no leaked repeat flag.
        if (ok) {
            [mv insertText:@"k" replacementRange:NSMakeRange(NSNotFound, 0)];
            len = 0u;
            ev = (HostEvent){ 0 };
            if (!ime_repeat_find_commit(h, &ev, bytes, sizeof(bytes), &len) ||
                ev.mods != 0u || len != 1u || bytes[0] != 'k') {
                fprintf(stderr, "ime_repeat failed: out-of-band mods=%u len=%llu byte=%u\n",
                        ev.mods, (unsigned long long)len, len > 0u ? (unsigned)bytes[0] : 0u);
                ok = false;
            }
        }

        // (e) With IME inactive (active == 0), keyDown emits EV_TEXT / EV_KEY directly and sets
        // UI_MOD_REPEAT only on OS auto-repeat events.
        if (ok) {
            UiImeCursor off_cur = { .x = 0.0f, .y = 0.0f, .w = 2.0f, .h = 14.0f, .active = 0u };
            if (blood_ui_set_ime_cursor(h, &off_cur, 1u) == 0u) {
                fprintf(stderr, "ime_repeat failed: deactivate ime_cursor\n");
                ok = false;
            }
        }
        if (ok && !ime_repeat_post_key_code(win, @"j", NO, 38)) {
            fprintf(stderr, "ime_repeat failed: post inactive press j\n");
            ok = false;
        }
        if (ok) {
            ev = (HostEvent){ 0 };
            if (!ime_repeat_find_kind(h, 8u, &ev) || ev.mods != 0u || ev.b != 'j') {
                fprintf(stderr, "ime_repeat failed: inactive press j kind=%u mods=%u b=%d\n",
                        ev.kind, ev.mods, ev.b);
                ok = false;
            }
        }
        if (ok && !ime_repeat_post_key_code(win, @"j", YES, 38)) {
            fprintf(stderr, "ime_repeat failed: post inactive repeat j\n");
            ok = false;
        }
        if (ok) {
            ev = (HostEvent){ 0 };
            if (!ime_repeat_find_kind(h, 8u, &ev) || ev.mods != UI_MOD_REPEAT || ev.b != 'j') {
                fprintf(stderr, "ime_repeat failed: inactive repeat j kind=%u mods=%u b=%d\n",
                        ev.kind, ev.mods, ev.b);
                ok = false;
            }
        }
        if (ok && !ime_repeat_post_key_code(win, @" ", NO, 49)) {
            fprintf(stderr, "ime_repeat failed: post inactive press space\n");
            ok = false;
        }
        if (ok) {
            ev = (HostEvent){ 0 };
            if (!ime_repeat_find_kind(h, 7u, &ev) || ev.mods != 0u || ev.a != 32) {
                fprintf(stderr, "ime_repeat failed: inactive press space kind=%u mods=%u a=%d\n",
                        ev.kind, ev.mods, ev.a);
                ok = false;
            }
        }
        if (ok && !ime_repeat_post_key_code(win, @" ", YES, 49)) {
            fprintf(stderr, "ime_repeat failed: post inactive repeat space\n");
            ok = false;
        }
        if (ok) {
            ev = (HostEvent){ 0 };
            if (!ime_repeat_find_kind(h, 7u, &ev) || ev.mods != UI_MOD_REPEAT || ev.a != 32) {
                fprintf(stderr, "ime_repeat failed: inactive repeat space kind=%u mods=%u a=%d\n",
                        ev.kind, ev.mods, ev.a);
                ok = false;
            }
        }

        // (f) doCommandBySelector: clears a latched repeat flag.
        if (ok) {
            if (!ime_repeat_test_latch(h)) {
                fprintf(stderr, "ime_repeat failed: latch before doCommandBySelector\n");
                ok = false;
            } else {
                [mv doCommandBySelector:@selector(insertNewline:)];
                if (!ime_repeat_test_clear(h)) {
                    fprintf(stderr, "ime_repeat failed: doCommandBySelector left ime_key_repeat set\n");
                    ok = false;
                }
            }
        }

        // (g) setMarkedText: clears a latched repeat flag.
        if (ok) {
            if (!ime_repeat_test_latch(h)) {
                fprintf(stderr, "ime_repeat failed: latch before setMarkedText\n");
                ok = false;
            } else {
                [mv setMarkedText:@"a" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
                if (!ime_repeat_test_clear(h)) {
                    fprintf(stderr, "ime_repeat failed: setMarkedText left ime_key_repeat set\n");
                    ok = false;
                }
            }
        }

        // (h) unmarkText clears a latched repeat flag.
        if (ok) {
            if (!ime_repeat_test_latch(h)) {
                fprintf(stderr, "ime_repeat failed: latch before unmarkText\n");
                ok = false;
            } else {
                [mv unmarkText];
                if (!ime_repeat_test_clear(h)) {
                    fprintf(stderr, "ime_repeat failed: unmarkText left ime_key_repeat set\n");
                    ok = false;
                }
            }
        }

        // (i) Deactivating ime_cursor clears a latched repeat flag.
        if (ok) {
            UiImeCursor on_cur = { .x = 0.0f, .y = 0.0f, .w = 2.0f, .h = 14.0f, .active = 1u };
            if (blood_ui_set_ime_cursor(h, &on_cur, 1u) == 0u) {
                fprintf(stderr, "ime_repeat failed: activate ime_cursor before deactivation\n");
                ok = false;
            } else if (!ime_repeat_test_latch(h)) {
                fprintf(stderr, "ime_repeat failed: latch before set_ime_cursor\n");
                ok = false;
            } else {
                UiImeCursor off_cur = { .x = 0.0f, .y = 0.0f, .w = 2.0f, .h = 14.0f, .active = 0u };
                if (blood_ui_set_ime_cursor(h, &off_cur, 1u) == 0u) {
                    fprintf(stderr, "ime_repeat failed: deactivate ime_cursor for repeat reset\n");
                    ok = false;
                } else if (!ime_repeat_test_clear(h)) {
                    fprintf(stderr, "ime_repeat failed: set_ime_cursor left ime_key_repeat set\n");
                    ok = false;
                }
            }
        }

        // (j) blood_ui_adopt clears a latched repeat flag.
        if (ok) {
            if (!ime_repeat_test_latch(h)) {
                fprintf(stderr, "ime_repeat failed: latch before adopt\n");
                ok = false;
            } else if (blood_ui_adopt(h) != h) {
                fprintf(stderr, "ime_repeat failed: adopt\n");
                ok = false;
            } else if (!ime_repeat_test_clear(h)) {
                fprintf(stderr, "ime_repeat failed: adopt left ime_key_repeat set\n");
                ok = false;
            }
        }

        {
            BORROW_SHELL(ms, h);
            if (ms) {
                pthread_mutex_lock(&ms->mu);
                ms->ime_in_key = false;
                ms->ime_had_preedit = false;
                pthread_mutex_unlock(&ms->mu);
            }
        }
        if (!async_wake_clear_inbox(h)) ok = false;
        blood_ui_close(h);
        return ok;
    }
}

bool ui_shell_test_modal_present_no_glyph_budget(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "modal_budget failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) {
            fprintf(stderr, "modal_budget failed: no NSApp\n");
            return false;
        }
        const char title[] = "modal-budget";
        uint64_t h = blood_ui_open(320, 200, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) {
            fprintf(stderr, "modal_budget failed: open\n");
            return false;
        }
        UiMetal *metal = NULL;
        bool borrowed = false;
        bool budget_active = false;
        bool orig_visible = false;
        bool orig_sync_next = false;
        bool orig_in_live_resize = false;
        bool orig_in_set_frame_size = false;
        {
            BORROW_SHELL(ms, h);
            if (ms && ms->metal && ms->window && !ms->headless) {
                metal = ms->metal;
                budget_active = ui_metal_test_budget_active_for_live(metal);
                orig_visible = ui_shell_core_is_visible(&ms->core);
                orig_sync_next = atomic_load_explicit(&ms->sync_next_present, memory_order_acquire);
                orig_in_live_resize = ms->in_live_resize;
                orig_in_set_frame_size = ms->in_set_frame_size;
                ui_shell_core_set_visible(&ms->core, true);
                atomic_store_explicit(&ms->sync_next_present, false, memory_order_release);
                ms->in_live_resize = false;
                ms->in_set_frame_size = false;
                borrowed = true;
            }
        }
        bool ok = borrowed && budget_active;
        if (!borrowed) fprintf(stderr, "modal_budget failed: no live windowed shell\n");
        else if (!budget_active) fprintf(stderr, "modal_budget failed: budget inactive on live shell\n");

        LivePollScope saved_live = tl_live_poll;
        TextRun tr;
        memset(&tr, 0, sizeof(tr));
        tr.rect = (blood_f32x4){ 2.0f, 2.0f, 300.0f, 48.0f };
        tr.size_milli = 20u * 16u;
        tr.rgba[0] = tr.rgba[1] = tr.rgba[2] = tr.rgba[3] = 255u;
        tr.byte_len = 6u;
        static const uint8_t txt1[] = "ABCDEF";
        static const uint8_t txt2[] = "KLMNOP";
        static const uint8_t txt3[] = "UVWXYZ";
        if (ok) ui_metal_test_set_glyph_budget(metal, 2u, 1uLL, false);

        if (ok) {
            // (a) in_appkit_send alone is not a modal callback: cold glyphs defer and no sync tx.
            uint32_t seq0 = tl_test_present_seq;
            tl_live_poll.in_appkit_send = true;
            tl_live_poll.in_callback = false;
            uint64_t r1 = blood_ui_present_frame(h, NULL, 0, NULL, 0, NULL, 0, &tr, 1, txt1, 6u,
                                                 NULL, 0, NULL, 0, NULL, 0, 0uLL, 0uLL);
            tl_live_poll = saved_live;
            bool a_ok = r1 > 0u && tl_test_present_seq == seq0 + 1u &&
                        (tl_test_last_present_flags & UI_METAL_FRAME_NO_GLYPH_BUDGET) == 0u &&
                        (tl_test_last_present_flags & UI_METAL_FRAME_SYNC) == 0u &&
                        !tl_test_last_present_sync_tx &&
                        ui_metal_test_glyph_budget_short(metal);
            if (!a_ok) {
                fprintf(stderr, "modal_budget failed: a r=%llu seq=%u->%u flags=0x%x sync_tx=%d short=%d\n",
                        (unsigned long long)r1, (unsigned)seq0, (unsigned)tl_test_present_seq,
                        (unsigned)tl_test_last_present_flags, tl_test_last_present_sync_tx ? 1 : 0,
                        ui_metal_test_glyph_budget_short(metal) ? 1 : 0);
                ok = false;
            }
        }

        if (ok) {
            // (b) A real modal live callback suppresses cold-glyph deferral and emits all 6 glyphs.
            uint32_t seq0 = tl_test_present_seq;
            tl_live_poll.in_appkit_send = true;
            tl_live_poll.in_callback = true;
            uint64_t r2 = blood_ui_present_frame(h, NULL, 0, NULL, 0, NULL, 0, &tr, 1, txt2, 6u,
                                                 NULL, 0, NULL, 0, NULL, 0, 0uLL, 0uLL);
            tl_live_poll = saved_live;
            bool b_ok = r2 > 0u && tl_test_present_seq == seq0 + 1u &&
                        (tl_test_last_present_flags & UI_METAL_FRAME_NO_GLYPH_BUDGET) != 0u &&
                        (tl_test_last_present_flags & UI_METAL_FRAME_SYNC) == 0u &&
                        !tl_test_last_present_sync_tx &&
                        !ui_metal_test_glyph_budget_short(metal) &&
                        ui_metal_test_last_emitted_glyphs(metal) == 6u;
            if (!b_ok) {
                fprintf(stderr, "modal_budget failed: b r=%llu seq=%u->%u flags=0x%x sync_tx=%d short=%d emitted=%u\n",
                        (unsigned long long)r2, (unsigned)seq0, (unsigned)tl_test_present_seq,
                        (unsigned)tl_test_last_present_flags, tl_test_last_present_sync_tx ? 1 : 0,
                        ui_metal_test_glyph_budget_short(metal) ? 1 : 0,
                        ui_metal_test_last_emitted_glyphs(metal));
                ok = false;
            }
        }

        if (ok) {
            // (c) in_callback alone without in_appkit_send does not set NO_GLYPH_BUDGET.
            uint32_t seq0 = tl_test_present_seq;
            tl_live_poll.in_appkit_send = false;
            tl_live_poll.in_callback = true;
            uint64_t r3 = blood_ui_present_frame(h, NULL, 0, NULL, 0, NULL, 0, &tr, 1, txt3, 6u,
                                                 NULL, 0, NULL, 0, NULL, 0, 0uLL, 0uLL);
            tl_live_poll = saved_live;
            bool c_ok = r3 > 0u && tl_test_present_seq == seq0 + 1u &&
                        (tl_test_last_present_flags & UI_METAL_FRAME_NO_GLYPH_BUDGET) == 0u &&
                        (tl_test_last_present_flags & UI_METAL_FRAME_SYNC) == 0u &&
                        !tl_test_last_present_sync_tx &&
                        ui_metal_test_glyph_budget_short(metal);
            if (!c_ok) {
                fprintf(stderr, "modal_budget failed: c r=%llu seq=%u->%u flags=0x%x sync_tx=%d short=%d\n",
                        (unsigned long long)r3, (unsigned)seq0, (unsigned)tl_test_present_seq,
                        (unsigned)tl_test_last_present_flags, tl_test_last_present_sync_tx ? 1 : 0,
                        ui_metal_test_glyph_budget_short(metal) ? 1 : 0);
                ok = false;
            }
        }

        if (metal) ui_metal_test_set_glyph_budget(metal, 0u, 0uLL, false);
        tl_live_poll = saved_live;
        if (borrowed) {
            BORROW_SHELL(ms, h);
            if (ms) {
                ui_shell_core_set_visible(&ms->core, orig_visible);
                atomic_store_explicit(&ms->sync_next_present, orig_sync_next, memory_order_release);
                ms->in_live_resize = orig_in_live_resize;
                ms->in_set_frame_size = orig_in_set_frame_size;
            }
        }
        if (!async_wake_clear_inbox(h)) ok = false;
        blood_ui_close(h);
        return ok;
    }
}

@interface UiMenuRepeatProbe : NSObject
@property (nonatomic, assign) int hits;
- (void)onNew:(id)sender;
@end

@implementation UiMenuRepeatProbe
- (void)onNew:(id)sender {
    (void)sender;
    self.hits += 1;
}
@end

@interface UiTextInputClientSibling : NSView <NSTextInputClient>
@property (nonatomic, assign) int undoHits;
@property (nonatomic, assign) int redoHits;
@property (nonatomic, assign) int pasteHits;
@property (nonatomic, assign) int copyHits;
@end

@implementation UiTextInputClientSibling
- (BOOL)acceptsFirstResponder { return YES; }
- (void)undo:(id)sender { (void)sender; self.undoHits += 1; }
- (void)redo:(id)sender { (void)sender; self.redoHits += 1; }
- (void)paste:(id)sender { (void)sender; self.pasteHits += 1; }
- (void)copy:(id)sender { (void)sender; self.copyHits += 1; }
- (void)insertText:(id)string replacementRange:(NSRange)replacementRange { (void)string; (void)replacementRange; }
- (void)doCommandBySelector:(SEL)selector { (void)selector; }
- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange { (void)string; (void)selectedRange; (void)replacementRange; }
- (void)unmarkText {}
- (NSRange)selectedRange { return NSMakeRange(0, 0); }
- (NSRange)markedRange { return NSMakeRange(NSNotFound, 0); }
- (BOOL)hasMarkedText { return NO; }
- (nullable NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange { (void)range; (void)actualRange; return nil; }
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(nullable NSRangePointer)actualRange { (void)range; (void)actualRange; return NSZeroRect; }
- (NSUInteger)characterIndexForPoint:(NSPoint)point { (void)point; return 0; }
@end

static NSEvent *menu_repeat_make_key(
    NSWindow *win, NSString *chars, NSString *unmod, NSEventModifierFlags mods,
    unsigned short key_code, BOOL is_repeat
) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:mods
                           timestamp:0.0
                        windowNumber:win ? win.windowNumber : 0
                             context:nil
                          characters:chars
         charactersIgnoringModifiers:unmod
                           isARepeat:is_repeat
                             keyCode:key_code];
}

static unsigned short menu_repeat_keycode_for(NSString *want, unsigned short fallback) {
    for (unsigned short kc = 0; kc < 128; kc++) {
        NSEvent *probe = menu_repeat_make_key(nil, want, want, NSEventModifierFlagCommand, kc, NO);
        if (!probe) continue;
        NSString *base = [[probe charactersByApplyingModifiers:0] lowercaseString];
        if (base && [base isEqualToString:want]) return kc;
    }
    return fallback;
}

static bool menu_repeat_post_cmd(NSWindow *win, NSString *chars, unsigned short key_code, BOOL is_repeat) {
    NSEvent *e = menu_repeat_make_key(win, chars, chars, NSEventModifierFlagCommand, key_code, is_repeat);
    if (!e) return false;
    [NSApp postEvent:e atStart:NO];
    return true;
}

bool ui_shell_test_menu_key_repeat(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "menu_key_repeat failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) return false;
        const char title[] = "menu-repeat";
        uint64_t h = blood_ui_open(200, 100, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) return false;
        NSWindow *win = nil;
        UiMetalView *mv = nil;
        {
            BORROW_SHELL(ms, h);
            if (ms) {
                win = ms->window;
                mv = [ms->metal_view isKindOfClass:[UiMetalView class]] ? (UiMetalView *)ms->metal_view : nil;
            }
        }
        if (!win || !mv) {
            blood_ui_close(h);
            return false;
        }
        (void)[win makeFirstResponder:mv];
        HostEvent drain[16];
        for (int i = 0; i < 8; i++) {
            if (blood_ui_poll(h, 0, drain, 16) == 0u) break;
        }

        // Add a temporary File -> New (Cmd+N) menu item and a hidden top-level menu (Cmd+K).
        UiMenuRepeatProbe *probe = [[UiMenuRepeatProbe alloc] init];
        NSMenu *bar = [NSApp mainMenu];
        NSMenuItem *file_top = [[NSMenuItem alloc] init];
        NSMenu *file_menu = [[NSMenu alloc] initWithTitle:@"File"];
        NSMenuItem *new_item = [file_menu addItemWithTitle:@"New" action:@selector(onNew:) keyEquivalent:@"n"];
        new_item.target = probe;
        [file_top setSubmenu:file_menu];

        NSMenuItem *hidden_top = [[NSMenuItem alloc] init];
        NSMenu *hidden_menu = [[NSMenu alloc] initWithTitle:@"Hidden"];
        NSMenuItem *hidden_item = [hidden_menu addItemWithTitle:@"Secret" action:@selector(onNew:) keyEquivalent:@"k"];
        hidden_item.target = probe;
        [hidden_top setSubmenu:hidden_menu];
        hidden_top.hidden = YES;

        if (bar) {
            [bar addItem:file_top];
            [bar addItem:hidden_top];
        }

        bool ok = (bar != nil);

        unsigned short kc_n = menu_repeat_keycode_for(@"n", 45);
        unsigned short kc_q = menu_repeat_keycode_for(@"q", 12);
        unsigned short kc_w = menu_repeat_keycode_for(@"w", 13);
        unsigned short kc_h = menu_repeat_keycode_for(@"h", 4);
        unsigned short kc_k = menu_repeat_keycode_for(@"k", 40);
        unsigned short kc_z = menu_repeat_keycode_for(@"z", 6);
        unsigned short kc_v = menu_repeat_keycode_for(@"v", 9);
        unsigned short kc_c = menu_repeat_keycode_for(@"c", 8);

        // (a) Fresh Cmd+N fires once; 5 auto-repeated Cmd+N events are swallowed (no extra hits, no EV_KEY).
        if (ok && !menu_repeat_post_cmd(win, @"n", kc_n, NO)) ok = false;
        for (int i = 0; i < 5 && ok; i++) {
            if (!menu_repeat_post_cmd(win, @"n", kc_n, YES)) ok = false;
        }
        if (ok) {
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool leaked = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 7u && drain[i].a == 'n') leaked = true;
            }
            if (probe.hits != 1 || leaked) {
                fprintf(stderr, "menu_key_repeat failed: Cmd+N hits=%d leaked=%d\n", probe.hits, leaked ? 1 : 0);
                ok = false;
            }
        }

        // (b) Auto-repeated Cmd+Q, Cmd+W, and non-Latin Cmd+Opt+H are swallowed; hidden top menu is skipped.
        if (ok) {
            NSEvent *opt_h = menu_repeat_make_key(
                win, @"\u02d9", @"\u0440",
                NSEventModifierFlagCommand | NSEventModifierFlagOption, kc_h, YES);
            if (!opt_h || !menu_bar_perform_key(opt_h, false)) {
                fprintf(stderr, "menu_key_repeat failed: Cmd+Opt+H non-Latin repeat not swallowed\n");
                ok = false;
            }
            NSEvent *hid_k = menu_repeat_make_key(win, @"k", @"k", NSEventModifierFlagCommand, kc_k, YES);
            if (!hid_k || menu_bar_perform_key(hid_k, false)) {
                fprintf(stderr, "menu_key_repeat failed: hidden top menu matched Cmd+K\n");
                ok = false;
            }
        }
        if (ok && (!menu_repeat_post_cmd(win, @"q", kc_q, YES) || !menu_repeat_post_cmd(win, @"w", kc_w, YES))) ok = false;
        if (ok) {
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == UI_INBOX_EV_QUIT || (drain[i].kind == 7u && (drain[i].a == 'q' || drain[i].a == 'w'))) {
                    fprintf(stderr, "menu_key_repeat failed: Cmd+Q/W repeat emitted kind=%u a=%d\n", drain[i].kind, drain[i].a);
                    ok = false;
                }
            }
        }

        // (c) Auto-repeated Cmd+Z, Cmd+Shift+Z, Cmd+V, and Cmd+Backspace still reach Blood as EV_KEY with UI_MOD_REPEAT.
        if (ok) {
            NSEvent *shift_z = menu_repeat_make_key(
                win, @"Z", @"Z", NSEventModifierFlagCommand | NSEventModifierFlagShift, kc_z, YES);
            if (!shift_z) ok = false;
            else [NSApp postEvent:shift_z atStart:NO];
        }
        if (ok && (!menu_repeat_post_cmd(win, @"z", kc_z, YES)
                || !menu_repeat_post_cmd(win, @"v", kc_v, YES)
                || !menu_repeat_post_cmd(win, @"\x7f", 51, YES))) ok = false;
        if (ok) {
            bool saw_z = false, saw_shift_z = false, saw_v = false, saw_bs = false;
            for (int pass = 0; pass < 4; pass++) {
                uint64_t n = blood_ui_poll(h, 0, drain, 16);
                for (uint64_t i = 0; i < n; i++) {
                    if (drain[i].kind == 7u) {
                        if (drain[i].mods == (UI_MOD_CMD | UI_MOD_REPEAT)) {
                            if (drain[i].a == 'z') saw_z = true;
                            if (drain[i].a == 'v') saw_v = true;
                            if (drain[i].a == UI_KEY_BACKSPACE) saw_bs = true;
                        } else if (drain[i].mods == (UI_MOD_CMD | UI_MOD_SHIFT | UI_MOD_REPEAT) && drain[i].a == 'z') {
                            saw_shift_z = true;
                        }
                    }
                }
                if (n == 0u) break;
            }
            if (!saw_z || !saw_shift_z || !saw_v || !saw_bs) {
                fprintf(stderr, "menu_key_repeat failed: edit repeats z=%d sz=%d v=%d bs=%d\n",
                        saw_z ? 1 : 0, saw_shift_z ? 1 : 0, saw_v ? 1 : 0, saw_bs ? 1 : 0);
                ok = false;
            }
        }

        // (d) Hosted sibling responders: editable NSTextView, read-only NSTextView, and
        // custom NSTextInputClient (WKWebView-like) with non-Latin mismatched characters vs unmod.
        if (ok) {
            NSTextView *ed_tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 80, 40)];
            ed_tv.editable = YES;
            NSTextView *ro_tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 80, 40)];
            ro_tv.editable = NO;
            UiTextInputClientSibling *tic = [[UiTextInputClientSibling alloc] initWithFrame:NSMakeRect(0, 0, 80, 40)];

            NSEvent *rep_n = menu_repeat_make_key(win, @"n", @"n", NSEventModifierFlagCommand, kc_n, YES);
            NSEvent *rep_c = menu_repeat_make_key(win, @"c", @"c", NSEventModifierFlagCommand, kc_c, YES);
            NSEvent *rep_z_cyr = menu_repeat_make_key(win, @"z", @"\u044f", NSEventModifierFlagCommand, kc_z, YES);
            NSEvent *rep_sz_cyr = menu_repeat_make_key(
                win, @"Z", @"\u042f", NSEventModifierFlagCommand | NSEventModifierFlagShift, kc_z, YES);
            NSEvent *rep_v_cyr = menu_repeat_make_key(win, @"v", @"\u043c", NSEventModifierFlagCommand, kc_v, YES);

            if (!responder_is_editing_field(ed_tv) || responder_is_editing_field(ro_tv)
                || !responder_is_editing_field(tic) || responder_is_editing_field(mv)) {
                fprintf(stderr, "menu_key_repeat failed: responder_is_editing_field classification\n");
                ok = false;
            }
            if (ok && (!should_swallow_appkit_repeat_key(rep_n, false, ed_tv)
                    || !should_swallow_appkit_repeat_key(rep_c, false, ed_tv)
                    || should_swallow_appkit_repeat_key(rep_z_cyr, false, ed_tv)
                    || should_swallow_appkit_repeat_key(rep_sz_cyr, false, ed_tv)
                    || should_swallow_appkit_repeat_key(rep_v_cyr, false, ed_tv))) {
                fprintf(stderr, "menu_key_repeat failed: editable NSTextView repeat policy\n");
                ok = false;
            }
            if (ok && (!should_swallow_appkit_repeat_key(rep_z_cyr, false, ro_tv)
                    || !should_swallow_appkit_repeat_key(rep_v_cyr, false, ro_tv))) {
                fprintf(stderr, "menu_key_repeat failed: read-only NSTextView did not swallow Cmd+Z/V repeat\n");
                ok = false;
            }
            if (ok && (!should_swallow_appkit_repeat_key(rep_n, false, tic)
                    || !should_swallow_appkit_repeat_key(rep_c, false, tic)
                    || should_swallow_appkit_repeat_key(rep_z_cyr, false, tic)
                    || should_swallow_appkit_repeat_key(rep_sz_cyr, false, tic)
                    || should_swallow_appkit_repeat_key(rep_v_cyr, false, tic))) {
                fprintf(stderr, "menu_key_repeat failed: NSTextInputClient sibling repeat policy\n");
                ok = false;
            }

            // Live poll through the hosted-sibling path with tic as first responder above metal_view.
            if (ok) {
                [win.contentView addSubview:tic];
                (void)[win makeFirstResponder:tic];
                int hits_before = probe.hits;
                [NSApp postEvent:rep_n atStart:NO];
                (void)blood_ui_poll(h, 0, drain, 16);
                if (probe.hits != hits_before) {
                    fprintf(stderr, "menu_key_repeat failed: hosted sibling Cmd+N repeat fired (%d -> %d)\n",
                            hits_before, probe.hits);
                    ok = false;
                }
                [tic removeFromSuperview];
                (void)[win makeFirstResponder:mv];
            }
        }

        // (e) Auxiliary non-Blood NSWindow (!dst path): fresh Cmd+N fires once, repeat is swallowed.
        if (ok) {
            NSWindow *aux = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 120, 80)
                                                        styleMask:NSWindowStyleMaskTitled
                                                          backing:NSBackingStoreBuffered
                                                            defer:NO];
            aux.releasedWhenClosed = NO;
            int hits_before = probe.hits;
            NSEvent *aux_fresh = menu_repeat_make_key(aux, @"n", @"n", NSEventModifierFlagCommand, kc_n, NO);
            NSEvent *aux_rep = menu_repeat_make_key(aux, @"n", @"n", NSEventModifierFlagCommand, kc_n, YES);
            if (!aux_fresh || !aux_rep) {
                ok = false;
            } else {
                [NSApp postEvent:aux_fresh atStart:NO];
                [NSApp postEvent:aux_rep atStart:NO];
                [NSApp postEvent:aux_rep atStart:NO];
                (void)blood_ui_poll(h, 0, drain, 16);
                if (probe.hits != hits_before + 1) {
                    fprintf(stderr, "menu_key_repeat failed: aux window Cmd+N hits=%d want=%d\n",
                            probe.hits, hits_before + 1);
                    ok = false;
                }
            }
            [aux close];
        }

        if (bar) {
            [bar removeItem:hidden_top];
            [bar removeItem:file_top];
        }
        if (!async_wake_clear_inbox(h)) ok = false;
        blood_ui_close(h);
        return ok;
    }
}

bool ui_shell_test_full_keyboard_access(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "fka failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) return false;
        bool ok = true;

        // (a) Headless adopt emits UI_EV_FOCUS with UI_FOCUS_FULL_KEYBOARD_ACCESS set (default true).
        const char htitle[] = "fka-headless";
        uint64_t hh = blood_ui_open(64, 64, (const uint8_t *)htitle, sizeof(htitle) - 1,
            UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
        if (!hh || blood_ui_adopt(hh) != hh) {
            if (hh) blood_ui_close(hh);
            return false;
        }
        HostEvent hevs[8] = { 0 };
        uint64_t hn = blood_ui_poll(hh, 0, hevs, 8);
        bool saw_headless_focus = false;
        for (uint64_t i = 0; i < hn; i++) {
            if (hevs[i].kind == UI_EV_FOCUS) {
                saw_headless_focus = (hevs[i].mods == UI_FOCUS_FULL_KEYBOARD_ACCESS);
            }
        }
        blood_ui_close(hh);
        if (!saw_headless_focus) {
            fprintf(stderr, "fka failed: headless adopt did not set UI_FOCUS_FULL_KEYBOARD_ACCESS\n");
            return false;
        }

        // (b) Windowed shell emits [NSApp isFullKeyboardAccessEnabled] in UI_EV_FOCUS bit 0 on
        // windowDidBecomeKey: and refreshes on Tab only when the OS state differs from last_fka.
        const char wtitle[] = "fka-win";
        uint64_t h = blood_ui_open(200, 100, (const uint8_t *)wtitle, sizeof(wtitle) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) return false;
        NSWindow *win = nil;
        UiWinDelegate *del = nil;
        UiMetalView *mv = nil;
        {
            BORROW_SHELL(ms, h);
            if (ms) {
                win = ms->window;
                del = ms->delegate;
                mv = [ms->metal_view isKindOfClass:[UiMetalView class]] ? (UiMetalView *)ms->metal_view : nil;
            }
        }
        if (!win || !del || !mv) {
            blood_ui_close(h);
            return false;
        }
        (void)[win makeFirstResponder:mv];
        HostEvent drain[16];
        for (int i = 0; i < 8; i++) {
            if (blood_ui_poll(h, 0, drain, 16) == 0u) break;
        }

        uint32_t want_mods = [NSApp isFullKeyboardAccessEnabled] ? UI_FOCUS_FULL_KEYBOARD_ACCESS : 0u;
        [del windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:win]];
        uint64_t n = blood_ui_poll(h, 0, drain, 16);
        bool saw_key_focus = false;
        for (uint64_t i = 0; i < n; i++) {
            if (drain[i].kind == UI_EV_FOCUS && drain[i].mods == want_mods) saw_key_focus = true;
        }
        if (!saw_key_focus) {
            fprintf(stderr, "fka failed: windowDidBecomeKey missing EV_FOCUS want_mods=%u\n", want_mods);
            ok = false;
        }

        // Unchanged FKA on Tab emits only EV_KEY(Tab), no duplicate EV_FOCUS.
        if (ok && !ime_repeat_post_key_code(win, @"\t", NO, 48)) ok = false;
        if (ok) {
            uint64_t n2 = blood_ui_poll(h, 0, drain, 16);
            bool saw_tab = false, saw_extra_focus = false;
            for (uint64_t i = 0; i < n2; i++) {
                if (drain[i].kind == UI_EV_FOCUS) saw_extra_focus = true;
                if (drain[i].kind == 7u && drain[i].a == UI_KEY_TAB) saw_tab = true;
            }
            if (!saw_tab || saw_extra_focus) {
                fprintf(stderr, "fka failed: steady Tab tab=%d extra_focus=%d\n", saw_tab ? 1 : 0, saw_extra_focus ? 1 : 0);
                ok = false;
            }
        }

        // Simulated OS toggle (flip cached last_fka): next Tab emits EV_FOCUS(want_mods) before EV_KEY(Tab).
        if (ok) {
            BORROW_SHELL(ms, h);
            if (ms) {
                pthread_mutex_lock(&ms->mu);
                ms->last_fka = (want_mods == 0u);
                ms->fka_synced = true;
                pthread_mutex_unlock(&ms->mu);
            }
        }
        if (ok && !ime_repeat_post_key_code(win, @"\t", NO, 48)) ok = false;
        if (ok) {
            uint64_t n3 = blood_ui_poll(h, 0, drain, 16);
            int focus_ix = -1, tab_ix = -1;
            for (uint64_t i = 0; i < n3; i++) {
                if (drain[i].kind == UI_EV_FOCUS && drain[i].mods == want_mods && focus_ix < 0) focus_ix = (int)i;
                if (drain[i].kind == 7u && drain[i].a == UI_KEY_TAB && tab_ix < 0) tab_ix = (int)i;
            }
            if (focus_ix < 0 || tab_ix < 0 || focus_ix >= tab_ix) {
                fprintf(stderr, "fka failed: toggled Tab order focus_ix=%d tab_ix=%d\n", focus_ix, tab_ix);
                ok = false;
            }
        }

        // Full inbox drop must NOT latch last_fka / fka_synced so the next check retries.
        if (ok) {
            BORROW_SHELL(ms, h);
            if (!ms) {
                ok = false;
            } else {
                pthread_mutex_lock(&ms->mu);
                ms->last_fka = (want_mods == 0u);
                ms->fka_synced = false;
                uint32_t pushed = 0u;
                while (pushed < INBOX_CAP + 4u
                    && inbox_push_locked(ms, (HostEvent){ .kind = UI_EV_BLUR, .mods = 0u, .a = 0, .b = 0, .t_ns = 0uLL })) {
                    pushed++;
                }
                bool dropped = mac_sync_fka_locked(ms, want_mods, false, 0uLL);
                if (dropped || ms->fka_synced || ms->last_fka != (want_mods == 0u)) {
                    fprintf(stderr, "fka failed: full inbox latched state dropped=%d synced=%d\n",
                            dropped ? 1 : 0, ms->fka_synced ? 1 : 0);
                    ok = false;
                }
                inbox_drop_non_quit_locked(ms);
                bool retried = mac_sync_fka_locked(ms, want_mods, false, 0uLL);
                if (!retried || !ms->fka_synced || ms->last_fka != (want_mods != 0u)) {
                    fprintf(stderr, "fka failed: retry after drain did not latch retried=%d synced=%d\n",
                            retried ? 1 : 0, ms->fka_synced ? 1 : 0);
                    ok = false;
                }
                pthread_mutex_unlock(&ms->mu);
            }
        }

        if (!async_wake_clear_inbox(h)) ok = false;
        blood_ui_close(h);
        return ok;
    }
}
bool ui_shell_test_pointer_down_info(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "pointer_down_info failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) return false;
        bool ok = true;

        // (a) Pure bit-packing checks: inactive bit 18, click count bits 19..22 (clamped 0..15),
        // button bits 16..17, and modifier bits 0..3 stay disjoint and unpolluted.
        uint32_t p0 = pack_down_mods(NSEventModifierFlagShift | NSEventModifierFlagCommand, 0u, true, 2);
        if ((p0 & 0xFu) != (UI_MOD_SHIFT | UI_MOD_CMD)
            || (p0 & UI_BUTTON_MASK) != 0u
            || (p0 & UI_MOD_INACTIVE) != UI_MOD_INACTIVE
            || ((p0 & UI_MOD_CLICK_COUNT_MASK) >> UI_MOD_CLICK_COUNT_SHIFT) != 2u) {
            fprintf(stderr, "pointer_down_info failed: pack p0=0x%x\n", p0);
            return false;
        }
        uint32_t p_clamp = pack_down_mods(NSEventModifierFlagOption, 1u, false, 27);
        if ((p_clamp & 0xFu) != UI_MOD_OPT
            || ((p_clamp & UI_BUTTON_MASK) >> UI_BUTTON_SHIFT) != 1u
            || (p_clamp & UI_MOD_INACTIVE) != 0u
            || ((p_clamp & UI_MOD_CLICK_COUNT_MASK) >> UI_MOD_CLICK_COUNT_SHIFT) != 15u) {
            fprintf(stderr, "pointer_down_info failed: pack p_clamp=0x%x\n", p_clamp);
            return false;
        }
        uint32_t p_zero = pack_down_mods(0, 0u, false, 0);
        if (p_zero != 0u) {
            fprintf(stderr, "pointer_down_info failed: pack p_zero=0x%x\n", p_zero);
            return false;
        }

        // (b) Real NSWindow + UiMetalView inactive LeftMouseDown through blood_ui_poll:
        // verifies pre-sendEvent inactive latch survives AppKit event dispatch and encodes
        // UI_MOD_INACTIVE + AppKit clickCount without polluting modifier bits.
        const char title[] = "ptr-down-info";
        uint64_t h = blood_ui_open(200, 120, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) return false;
        NSWindow *win = nil;
        UiMetalView *mv = nil;
        {
            BORROW_SHELL(ms, h);
            if (ms) {
                win = ms->window;
                mv = [ms->metal_view isKindOfClass:[UiMetalView class]] ? (UiMetalView *)ms->metal_view : nil;
            }
        }
        if (!win || !mv) {
            blood_ui_close(h);
            return false;
        }
        // Order offscreen and invisible so AppKit routes mouseDown: through -[NSWindow sendEvent:]
        // without flashing a window or stealing focus in headless test runs.
        win.alphaValue = 0.0;
        [win setFrameOrigin:NSMakePoint(-20000.0, -20000.0)];
        [win orderBack:nil];
        HostEvent drain[16];
        for (int i = 0; i < 8; i++) {
            if (blood_ui_poll(h, 0, drain, 16) == 0u) break;
        }

        NSEvent *e2 = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                         location:NSMakePoint(40.0, 40.0)
                                    modifierFlags:NSEventModifierFlagShift
                                        timestamp:0.0
                                     windowNumber:win.windowNumber
                                          context:nil
                                      eventNumber:1
                                       clickCount:2
                                         pressure:1.0];
        NSEvent *e3 = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                         location:NSMakePoint(40.0, 40.0)
                                    modifierFlags:NSEventModifierFlagCommand | NSEventModifierFlagOption
                                        timestamp:0.0
                                     windowNumber:win.windowNumber
                                          context:nil
                                      eventNumber:2
                                       clickCount:20
                                         pressure:1.0];
        if (!e2 || !e3) ok = false;
        if (ok) {
            [NSApp postEvent:e2 atStart:NO];
            [NSApp postEvent:e3 atStart:NO];
            HostEvent got[4] = { 0 };
            size_t got_n = 0;
            for (int pass = 0; pass < 4 && got_n < 2; pass++) {
                uint64_t n = blood_ui_poll(h, 0, drain, 16);
                for (uint64_t i = 0; i < n && got_n < 4; i++) {
                    if (drain[i].kind == 4u) got[got_n++] = drain[i];
                }
                if (n == 0u) break;
            }
            if (got_n != 2u) {
                fprintf(stderr, "pointer_down_info failed: expected 2 EV_DOWN, got %zu\n", got_n);
                ok = false;
            } else {
                uint32_t m0 = got[0].mods;
                uint32_t m1 = got[1].mods;
                if ((m0 & UI_MOD_INACTIVE) == 0u
                    || ((m0 & UI_MOD_CLICK_COUNT_MASK) >> UI_MOD_CLICK_COUNT_SHIFT) != 2u
                    || (m0 & 0xFu) != UI_MOD_SHIFT
                    || (m0 & UI_BUTTON_MASK) != 0u) {
                    fprintf(stderr, "pointer_down_info failed: first EV_DOWN mods=0x%x\n", m0);
                    ok = false;
                }
                if ((m1 & UI_MOD_INACTIVE) == 0u
                    || ((m1 & UI_MOD_CLICK_COUNT_MASK) >> UI_MOD_CLICK_COUNT_SHIFT) != 15u
                    || (m1 & 0xFu) != (UI_MOD_CMD | UI_MOD_OPT)
                    || (m1 & UI_BUTTON_MASK) != 0u) {
                    fprintf(stderr, "pointer_down_info failed: second EV_DOWN mods=0x%x\n", m1);
                    ok = false;
                }
            }
        }
        // Verify pending latch was cleared after poll, and that an active pre-sendEvent latch
        // clears UI_MOD_INACTIVE while still encoding clickCount in -[UiMetalView mouseDown:].
        if (ok) {
            BORROW_SHELL(ms, h);
            if (!ms || ms->has_pending_mouse_down_inactive) {
                fprintf(stderr, "pointer_down_info failed: stale pending inactive latch\n");
                ok = false;
            } else {
                ms->has_pending_mouse_down_inactive = true;
                ms->pending_mouse_down_inactive = false;
            }
        }
        if (ok) {
            [mv mouseDown:e2];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool saw_active = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u) {
                    uint32_t m = drain[i].mods;
                    saw_active = ((m & UI_MOD_INACTIVE) == 0u)
                        && (((m & UI_MOD_CLICK_COUNT_MASK) >> UI_MOD_CLICK_COUNT_SHIFT) == 2u)
                        && ((m & 0xFu) == UI_MOD_SHIFT);
                }
            }
            if (!saw_active) {
                fprintf(stderr, "pointer_down_info failed: active latch EV_DOWN mismatch\n");
                ok = false;
            }
        }

        // (c) windowDidResignKey: and blood_ui_adopt clear pending inactive mouseDown latches.
        if (ok) {
            UiWinDelegate *del = nil;
            {
                BORROW_SHELL(ms, h);
                if (ms) {
                    del = ms->delegate;
                    ms->has_pending_mouse_down_inactive = true;
                    ms->pending_mouse_down_inactive = true;
                }
            }
            if (del) {
                [del windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:win]];
            }
            {
                BORROW_SHELL(ms, h);
                if (!ms || ms->has_pending_mouse_down_inactive || ms->pending_mouse_down_inactive) {
                    fprintf(stderr, "pointer_down_info failed: windowDidResignKey did not clear pending latch\n");
                    ok = false;
                } else {
                    ms->has_pending_mouse_down_inactive = true;
                    ms->pending_mouse_down_inactive = true;
                }
            }
            if (ok && blood_ui_adopt(h) != h) {
                fprintf(stderr, "pointer_down_info failed: blood_ui_adopt failed\n");
                ok = false;
            }
            if (ok) {
                BORROW_SHELL(ms, h);
                if (!ms || ms->has_pending_mouse_down_inactive || ms->pending_mouse_down_inactive) {
                    fprintf(stderr, "pointer_down_info failed: blood_ui_adopt did not clear pending latch\n");
                    ok = false;
                }
            }
        }

        // (d) Inactive over_overlay left-click activates standard window + NSApp, makes
        // non-activating panel key without activating NSApp, and leaves no_key HUD alone.
        if (ok) {
            tl_test_overlay_make_key_front = 0u;
            tl_test_overlay_activate_app = 0u;
            tl_test_overlay_make_key_win = 0u;
            tl_test_capture_overlay_activate = true;

            // Standard window with active overlay covering (0,0,200,120).
            UiOverlayMetalView *ov = nil;
            {
                BORROW_SHELL(ms, h);
                if (ms) {
                    ov = [[UiOverlayMetalView alloc] initWithFrame:ms->metal_view.frame];
                    ov.shellHandle = h;
                    ov.wantsLayer = YES;
                    ov.hidden = NO;
                    [ms->window.contentView addSubview:ov positioned:NSWindowAbove relativeTo:ms->metal_view];
                    ms->overlay_metal_view = ov;
                }
            }
            ClipRect ov_rc = { .rect = { 0.0f, 0.0f, 200.0f, 120.0f } };
            (void)blood_ui_set_overlay_hits(h, &ov_rc, 1u, 1u);
            NSEvent *e_ov = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                               location:NSMakePoint(40.0, 40.0)
                                          modifierFlags:0
                                              timestamp:0.0
                                           windowNumber:win.windowNumber
                                                context:nil
                                            eventNumber:3
                                             clickCount:1
                                               pressure:1.0];
            [NSApp postEvent:e_ov atStart:NO];
            uint64_t n_ov = blood_ui_poll(h, 0, drain, 16);
            bool saw_ov_down = false;
            for (uint64_t i = 0; i < n_ov; i++) {
                if (drain[i].kind == 4u && (drain[i].mods & UI_MOD_INACTIVE) != 0u) saw_ov_down = true;
            }
            if (!saw_ov_down || tl_test_overlay_make_key_front != 1u
                || tl_test_overlay_activate_app != 1u || tl_test_overlay_make_key_win != 0u) {
                fprintf(stderr, "pointer_down_info failed: std overlay down=%d mkf=%u act=%u mkw=%u\n",
                        saw_ov_down ? 1 : 0, tl_test_overlay_make_key_front,
                        tl_test_overlay_activate_app, tl_test_overlay_make_key_win);
                ok = false;
            }
            if (ov) [ov removeFromSuperview];
            {
                BORROW_SHELL(ms, h);
                if (ms) ms->overlay_metal_view = nil;
            }

            // Non-activating key-capable FloatingPanel with active overlay: calls makeKeyWindow only.
            const char ptitle[] = "ptr-panel";
            uint64_t ph = blood_ui_open(160, 80, (const uint8_t *)ptitle, sizeof(ptitle) - 1,
                UI_WINDOW_FLOATING_PANEL | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
            if (!ph) {
                ok = false;
            } else {
                NSWindow *pwin = nil;
                UiOverlayMetalView *pov = nil;
                {
                    BORROW_SHELL(pms, ph);
                    if (pms) {
                        pwin = pms->window;
                        pwin.alphaValue = 0.0;
                        [pwin setFrameOrigin:NSMakePoint(-20000.0, -20000.0)];
                        [pwin orderBack:nil];
                        pov = [[UiOverlayMetalView alloc] initWithFrame:pms->metal_view.frame];
                        pov.shellHandle = ph;
                        pov.wantsLayer = YES;
                        pov.hidden = NO;
                        [pms->window.contentView addSubview:pov positioned:NSWindowAbove relativeTo:pms->metal_view];
                        pms->overlay_metal_view = pov;
                    }
                }
                ClipRect pov_rc = { .rect = { 0.0f, 0.0f, 160.0f, 80.0f } };
                (void)blood_ui_set_overlay_hits(ph, &pov_rc, 1u, 1u);
                for (int i = 0; i < 4; i++) { if (blood_ui_poll(ph, 0, drain, 16) == 0u) break; }
                tl_test_overlay_make_key_front = 0u;
                tl_test_overlay_activate_app = 0u;
                tl_test_overlay_make_key_win = 0u;
                NSEvent *ep = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                 location:NSMakePoint(30.0, 30.0)
                                            modifierFlags:0
                                                timestamp:0.0
                                             windowNumber:pwin.windowNumber
                                                  context:nil
                                              eventNumber:4
                                               clickCount:1
                                                 pressure:1.0];
                [NSApp postEvent:ep atStart:NO];
                uint64_t np = blood_ui_poll(ph, 0, drain, 16);
                bool saw_p_down = false;
                for (uint64_t i = 0; i < np; i++) {
                    if (drain[i].kind == 4u && (drain[i].mods & UI_MOD_INACTIVE) != 0u) saw_p_down = true;
                }
                if (!saw_p_down || tl_test_overlay_make_key_win != 1u
                    || tl_test_overlay_make_key_front != 0u || tl_test_overlay_activate_app != 0u) {
                    fprintf(stderr, "pointer_down_info failed: panel overlay down=%d mkf=%u act=%u mkw=%u\n",
                            saw_p_down ? 1 : 0, tl_test_overlay_make_key_front,
                            tl_test_overlay_activate_app, tl_test_overlay_make_key_win);
                    ok = false;
                }
                // Non-overlay click on the same inactive FloatingPanel: EV_DOWN carries UI_MOD_INACTIVE
                // + clickCount, and any EV_FOCUS from windowDidBecomeKey: arrives BEFORE EV_DOWN.
                if (ok) {
                    if (pov) [pov removeFromSuperview];
                    {
                        BORROW_SHELL(pms, ph);
                        if (pms) pms->overlay_metal_view = nil;
                    }
                    (void)blood_ui_set_overlay_hits(ph, NULL, 0u, 0u);
                    for (int i = 0; i < 4; i++) { if (blood_ui_poll(ph, 0, drain, 16) == 0u) break; }
                    NSEvent *ep_base = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                          location:NSMakePoint(30.0, 30.0)
                                                     modifierFlags:NSEventModifierFlagShift
                                                         timestamp:0.0
                                                      windowNumber:pwin.windowNumber
                                                           context:nil
                                                       eventNumber:6
                                                        clickCount:2
                                                          pressure:1.0];
                    tl_test_panel_fire_become_key_on_mouse_down = true;
                    [NSApp postEvent:ep_base atStart:NO];
                    uint64_t npb = blood_ui_poll(ph, 0, drain, 16);
                    tl_test_panel_fire_become_key_on_mouse_down = false;
                    int focus_ix = -1, down_ix = -1;
                    for (uint64_t i = 0; i < npb; i++) {
                        if (drain[i].kind == UI_EV_FOCUS && focus_ix < 0) focus_ix = (int)i;
                        if (drain[i].kind == 4u && down_ix < 0) {
                            uint32_t m = drain[i].mods;
                            if ((m & UI_MOD_INACTIVE) != 0u
                                && ((m & UI_MOD_CLICK_COUNT_MASK) >> UI_MOD_CLICK_COUNT_SHIFT) == 2u
                                && (m & 0xFu) == UI_MOD_SHIFT) {
                                down_ix = (int)i;
                            }
                        }
                    }
                    if (focus_ix < 0 || down_ix < 0 || focus_ix >= down_ix) {
                        fprintf(stderr, "pointer_down_info failed: non-overlay panel focus_ix=%d down_ix=%d\n",
                                focus_ix, down_ix);
                        ok = false;
                    }
                }
                [pwin orderOut:nil];
                (void)async_wake_clear_inbox(ph);
                blood_ui_close(ph);
            }

            // Activating FloatingPanel (UI_WINDOW_FLOATING_PANEL | UI_WINDOW_ACTIVATING) with
            // active overlay: activates app + makeKeyAndOrderFront (same as standard window).
            const char aptitle[] = "ptr-act-panel";
            uint64_t aph = blood_ui_open(160, 80, (const uint8_t *)aptitle, sizeof(aptitle) - 1,
                UI_WINDOW_FLOATING_PANEL | UI_WINDOW_ACTIVATING | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
            if (!aph) {
                ok = false;
            } else {
                NSWindow *apwin = nil;
                {
                    BORROW_SHELL(apms, aph);
                    if (apms) {
                        apwin = apms->window;
                        apwin.alphaValue = 0.0;
                        [apwin setFrameOrigin:NSMakePoint(-20000.0, -20000.0)];
                        [apwin orderBack:nil];
                        UiOverlayMetalView *apov = [[UiOverlayMetalView alloc] initWithFrame:apms->metal_view.frame];
                        apov.shellHandle = aph;
                        apov.wantsLayer = YES;
                        apov.hidden = NO;
                        [apms->window.contentView addSubview:apov positioned:NSWindowAbove relativeTo:apms->metal_view];
                        apms->overlay_metal_view = apov;
                    }
                }
                ClipRect apov_rc = { .rect = { 0.0f, 0.0f, 160.0f, 80.0f } };
                (void)blood_ui_set_overlay_hits(aph, &apov_rc, 1u, 1u);
                for (int i = 0; i < 4; i++) { if (blood_ui_poll(aph, 0, drain, 16) == 0u) break; }
                tl_test_overlay_make_key_front = 0u;
                tl_test_overlay_activate_app = 0u;
                tl_test_overlay_make_key_win = 0u;
                NSEvent *eap = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                  location:NSMakePoint(30.0, 30.0)
                                             modifierFlags:0
                                                 timestamp:0.0
                                              windowNumber:apwin.windowNumber
                                                   context:nil
                                               eventNumber:7
                                                clickCount:1
                                                  pressure:1.0];
                [NSApp postEvent:eap atStart:NO];
                uint64_t nap = blood_ui_poll(aph, 0, drain, 16);
                bool saw_ap_down = false;
                for (uint64_t i = 0; i < nap; i++) {
                    if (drain[i].kind == 4u && (drain[i].mods & UI_MOD_INACTIVE) != 0u) saw_ap_down = true;
                }
                if (!saw_ap_down || tl_test_overlay_make_key_front != 1u
                    || tl_test_overlay_activate_app != 1u || tl_test_overlay_make_key_win != 0u) {
                    fprintf(stderr, "pointer_down_info failed: activating panel overlay down=%d mkf=%u act=%u mkw=%u\n",
                            saw_ap_down ? 1 : 0, tl_test_overlay_make_key_front,
                            tl_test_overlay_activate_app, tl_test_overlay_make_key_win);
                    ok = false;
                }
                [apwin orderOut:nil];
                (void)async_wake_clear_inbox(aph);
                blood_ui_close(aph);
            }

            // UI_WINDOW_NO_KEY OverlayHud: neither activates nor sets UI_MOD_INACTIVE.
            const char htitle[] = "ptr-hud";
            uint64_t hh = blood_ui_open(160, 80, (const uint8_t *)htitle, sizeof(htitle) - 1,
                UI_WINDOW_OVERLAY_HUD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
            if (!hh) {
                ok = false;
            } else {
                NSWindow *hwin = nil;
                {
                    BORROW_SHELL(hms, hh);
                    if (hms) {
                        hwin = hms->window;
                        hwin.alphaValue = 0.0;
                        [hwin setFrameOrigin:NSMakePoint(-20000.0, -20000.0)];
                        [hwin orderBack:nil];
                        UiOverlayMetalView *hov = [[UiOverlayMetalView alloc] initWithFrame:hms->metal_view.frame];
                        hov.shellHandle = hh;
                        hov.wantsLayer = YES;
                        hov.hidden = NO;
                        [hms->window.contentView addSubview:hov positioned:NSWindowAbove relativeTo:hms->metal_view];
                        hms->overlay_metal_view = hov;
                    }
                }
                ClipRect hov_rc = { .rect = { 0.0f, 0.0f, 160.0f, 80.0f } };
                (void)blood_ui_set_overlay_hits(hh, &hov_rc, 1u, 1u);
                for (int i = 0; i < 4; i++) { if (blood_ui_poll(hh, 0, drain, 16) == 0u) break; }
                tl_test_overlay_make_key_front = 0u;
                tl_test_overlay_activate_app = 0u;
                tl_test_overlay_make_key_win = 0u;
                NSEvent *eh = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                 location:NSMakePoint(30.0, 30.0)
                                            modifierFlags:0
                                                timestamp:0.0
                                             windowNumber:hwin.windowNumber
                                                  context:nil
                                              eventNumber:5
                                               clickCount:1
                                                 pressure:1.0];
                [NSApp postEvent:eh atStart:NO];
                uint64_t nh = blood_ui_poll(hh, 0, drain, 16);
                bool saw_h_down = false;
                for (uint64_t i = 0; i < nh; i++) {
                    if (drain[i].kind == 4u && (drain[i].mods & UI_MOD_INACTIVE) == 0u) saw_h_down = true;
                }
                if (!saw_h_down || tl_test_overlay_make_key_win != 0u
                    || tl_test_overlay_make_key_front != 0u || tl_test_overlay_activate_app != 0u) {
                    fprintf(stderr, "pointer_down_info failed: hud overlay down=%d mkf=%u act=%u mkw=%u\n",
                            saw_h_down ? 1 : 0, tl_test_overlay_make_key_front,
                            tl_test_overlay_activate_app, tl_test_overlay_make_key_win);
                    ok = false;
                }
                [hwin orderOut:nil];
                (void)async_wake_clear_inbox(hh);
                blood_ui_close(hh);
            }

            tl_test_capture_overlay_activate = false;
        }
        [win orderOut:nil];

        if (!async_wake_clear_inbox(h)) ok = false;
        blood_ui_close(h);
        return ok;
    }
}
@interface UiRightClickSiblingProbe : NSTextView
@property (nonatomic, assign) int rightDowns;
@end

@implementation UiRightClickSiblingProbe
- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    self.rightDowns += 1;
}
@end

@interface UiChromeRightClickProbe : NSView
@property (nonatomic, assign) int rightDowns;
@property (nonatomic, assign) int leftDowns;
@property (nonatomic, assign) int menuQueries;
@end

@implementation UiChromeRightClickProbe
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}
- (BOOL)mouseDownCanMoveWindow {
    return NO;
}
- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    self.rightDowns += 1;
}
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    self.leftDowns += 1;
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    self.menuQueries += 1;
    return nil;
}
@end

// Verifies mac_pasteboard_has_string checks type availability without reading clipboard contents.
@interface UiPasteboardProbe : NSObject
@property (nonatomic, assign) BOOL hasString;
@property (nonatomic, assign) int availCalls;
@property (nonatomic, assign) int readCalls;
- (NSPasteboardType)availableTypeFromArray:(NSArray<NSPasteboardType> *)types;
- (NSString *)stringForType:(NSPasteboardType)dataType;
@end

@implementation UiPasteboardProbe
- (NSPasteboardType)availableTypeFromArray:(NSArray<NSPasteboardType> *)types {
    self.availCalls += 1;
    if (self.hasString && [types containsObject:NSPasteboardTypeString]) {
        return NSPasteboardTypeString;
    }
    return nil;
}
- (NSString *)stringForType:(NSPasteboardType)dataType {
    (void)dataType;
    self.readCalls += 1;
    return self.hasString ? @"forbidden-read" : nil;
}
@end

static NSMenuItem *find_menu_item_title(NSMenu *menu, NSString *title) {
    for (NSMenuItem *it in menu.itemArray) {
        if (!it.isSeparatorItem && [it.title isEqualToString:title]) return it;
    }
    return nil;
}

static bool invoke_menu_item_and_expect_key(
    uint64_t h, NSMenu *menu, NSString *title, uint32_t want_mods, int32_t want_a, int32_t want_b
) {
    NSMenuItem *it = find_menu_item_title(menu, title);
    if (!it || !it.enabled || !it.target || !it.action) {
        fprintf(stderr, "secondary_click failed: item '%s' missing or disabled\n", title.UTF8String);
        return false;
    }
    NSInteger idx = [menu indexOfItem:it];
    if (idx < 0) return false;
    [menu performActionForItemAtIndex:idx];
    HostEvent evs[8] = { 0 };
    uint64_t n = blood_ui_poll(h, 0, evs, 8);
    uint64_t key_hits = 0uLL;
    bool matched = false;
    for (uint64_t i = 0; i < n; i++) {
        if (evs[i].kind == 7u) {
            key_hits++;
            if (evs[i].mods == want_mods && evs[i].a == want_a && evs[i].b == want_b) matched = true;
        }
    }
    if (key_hits != 1uLL || !matched) {
        fprintf(stderr, "secondary_click failed: item '%s' key_hits=%llu matched=%d\n",
                title.UTF8String, (unsigned long long)key_hits, matched ? 1 : 0);
        return false;
    }
    return true;
}

bool ui_shell_test_secondary_click(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "secondary_click failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) return false;

        const char title[] = "secondary-click";
        uint64_t h = blood_ui_open(320, 260, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) return false;

        NSWindow *win = nil;
        NSView *mv = nil;
        {
            BORROW_SHELL(ms, h);
            if (ms) {
                win = ms->window;
                mv = ms->metal_view;
            }
        }
        if (!win || !mv) {
            blood_ui_close(h);
            return false;
        }
        win.alphaValue = 0.0;
        [win setFrameOrigin:NSMakePoint(-20000.0, -20000.0)];
        [win orderBack:nil];

        // Mount a hosted sibling NSTextView below the titlebar strip (contentView is unflipped,
        // UiMetalView is flipped: unflipped y=140..190 -> flipped y=70..120).
        NSRect sib_frame = NSMakeRect(200.0, 140.0, 100.0, 50.0);
        UiRightClickSiblingProbe *sib = [[UiRightClickSiblingProbe alloc] initWithFrame:sib_frame];
        [win.contentView addSubview:sib positioned:NSWindowAbove relativeTo:mv];

        // Mount a titlebar/accessory chrome probe in the theme frame (outside UiMetalView).
        UiChromeRightClickProbe *chrome_probe = nil;
        if (win.contentView.superview) {
            NSRect theme_b = win.contentView.superview.bounds;
            chrome_probe = [[UiChromeRightClickProbe alloc] initWithFrame:NSMakeRect(
                100.0, theme_b.size.height - 22.0, 80.0, 20.0)];
            [win.contentView.superview addSubview:chrome_probe];
        }

        // Populate a11y tree (all fields strictly below the 28pt titlebar strip):
        //   node 100: focused editable Blood text field at flipped (10, 36, 140, 28)
        //   node 101: unfocused editable Blood text field at flipped (10, 72, 140, 28)
        //   node 102: read-only Blood text field at flipped (10, 108, 140, 28)
        //   node 150: inline shortcut hint label overlapping node 100 at flipped (100, 40, 40, 20)
        //   node 200: plain button at flipped (10, 144, 140, 28)
        //   node 300: scroll view viewport at flipped (170, 180, 140, 60)
        //   node 301: scrolled-offscreen child text field of 300 (view y=130..158, above viewport)
        //   node 302: visible child text field of 300 (view y=188..216, inside viewport)
        UiA11yNode nodes[8] = {
            { .id = 100uLL, .parent = 0uLL, .x = 10.0f, .y = 36.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD },
            { .id = 101uLL, .parent = 0uLL, .x = 10.0f, .y = 72.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD },
            { .id = 102uLL, .parent = 0uLL, .x = 10.0f, .y = 108.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD, .flags = UI_A11Y_FLAG_READ_ONLY },
            { .id = 150uLL, .parent = 0uLL, .x = 100.0f, .y = 40.0f, .w = 40.0f, .h = 20.0f, .role = UI_A11Y_ROLE_LABEL },
            { .id = 200uLL, .parent = 0uLL, .x = 10.0f, .y = 144.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_BUTTON },
            { .id = 300uLL, .parent = 0uLL, .x = 170.0f, .y = 180.0f, .w = 140.0f, .h = 60.0f, .role = UI_A11Y_ROLE_SCROLL_VIEW },
            { .id = 301uLL, .parent = 300uLL, .x = 0.0f, .y = -50.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD },
            { .id = 302uLL, .parent = 300uLL, .x = 4.0f, .y = 8.0f, .w = 120.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD },
        };
        bool ok = blood_ui_a11y_update(h, nodes, 8u, NULL, 0u, NULL, 0u, 100uLL, 1u) != 0u;

        HostEvent drain[16];
        for (int i = 0; i < 8; i++) {
            if (blood_ui_poll(h, 0, drain, 16) == 0u) break;
        }

        UiPasteboardProbe *pb_probe = [[UiPasteboardProbe alloc] init];
        pb_probe.hasString = NO;
        NSPasteboard *test_pb = [NSPasteboard pasteboardWithUniqueName];
        [test_pb clearContents];
        g_test_context_pasteboard = pb_probe;
        g_test_captured_context_menu = nil;
        tl_test_context_menu_count = 0u;
        tl_test_capture_context_menu = true;
        uint32_t expected_menus = 0u;

        // Helper converts flipped UiMetalView point to window coordinates.
        NSPoint (^winPt)(CGFloat, CGFloat) = ^NSPoint(CGFloat vx, CGFloat vy) {
            return [mv convertPoint:NSMakePoint(vx, vy) toView:nil];
        };

        // (a) Right-click outside any text field (over button at flipped (50, 158)):
        // queues EV_DOWN button 1 (without UI_MOD_INACTIVE) and EV_UP button 1, opens 0 menus.
        if (ok) {
            NSPoint p_btn = winPt(50.0, 158.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_btn
                modifierFlags:NSEventModifierFlagShift timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:10 clickCount:1 pressure:1.0];
            NSEvent *ru = [NSEvent mouseEventWithType:NSEventTypeRightMouseUp location:p_btn
                modifierFlags:NSEventModifierFlagShift timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:11 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            [NSApp postEvent:ru atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool saw_down = false, saw_up = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u
                    && ((drain[i].mods & UI_BUTTON_MASK) >> UI_BUTTON_SHIFT) == 1u
                    && (drain[i].mods & UI_MOD_INACTIVE) == 0u
                    && (drain[i].mods & 0xFu) == UI_MOD_SHIFT) saw_down = true;
                if (drain[i].kind == 5u
                    && ((drain[i].mods & UI_BUTTON_MASK) >> UI_BUTTON_SHIFT) == 1u
                    && (drain[i].mods & 0xFu) == UI_MOD_SHIFT) saw_up = true;
            }
            if (!saw_down || !saw_up || tl_test_context_menu_count != expected_menus) {
                fprintf(stderr, "secondary_click failed: non-field down=%d up=%d menus=%u\n",
                        saw_down ? 1 : 0, saw_up ? 1 : 0, tl_test_context_menu_count);
                ok = false;
            }
        }

        // (b) Right-click inside focused Blood text field with empty selection & empty pasteboard:
        // uses availableTypeFromArray: (never stringForType:), sets allowsContextMenuPlugIns=NO,
        // intercepts without EV_DOWN/EV_UP, disables Cut/Copy/Paste/Delete, enables Select All.
        if (ok) {
            UiImeCursor cur = { .x = 20.0f, .y = 40.0f, .w = 1.5f, .h = 18.0f, .sel_start = 2u, .sel_end = 2u, .active = 1u };
            if (blood_ui_set_ime_cursor(h, &cur, 1u) == 0u) ok = false;
        }
        if (ok) {
            NSPoint p_fld = winPt(50.0, 50.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_fld
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:12 clickCount:1 pressure:1.0];
            NSEvent *ru = [NSEvent mouseEventWithType:NSEventTypeRightMouseUp location:p_fld
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:13 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            [NSApp postEvent:ru atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool leaked = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u || drain[i].kind == 5u) leaked = true;
            }
            expected_menus++;
            NSMenu *m = g_test_captured_context_menu;
            if (leaked || tl_test_context_menu_count != expected_menus || !m || m.numberOfItems != 6
                || !m.itemArray[4].isSeparatorItem || m.allowsContextMenuPlugIns
                || pb_probe.availCalls != 1 || pb_probe.readCalls != 0) {
                fprintf(stderr, "secondary_click failed: focused empty leaked=%d menus=%u plugins=%d avail=%d read=%d\n",
                        leaked ? 1 : 0, tl_test_context_menu_count, m ? (int)m.allowsContextMenuPlugIns : -1,
                        pb_probe.availCalls, pb_probe.readCalls);
                ok = false;
            } else {
#if defined(__MAC_15_2) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 150200
                if (@available(macOS 15.2, *)) {
                    if ([m respondsToSelector:@selector(automaticallyInsertsWritingToolsItems)]
                        && m.automaticallyInsertsWritingToolsItems) {
                        fprintf(stderr, "secondary_click failed: WritingTools auto-insert enabled\n");
                        ok = false;
                    }
                }
#endif
                NSMenuItem *cut = find_menu_item_title(m, @"Cut");
                NSMenuItem *copy = find_menu_item_title(m, @"Copy");
                NSMenuItem *paste = find_menu_item_title(m, @"Paste");
                NSMenuItem *del = find_menu_item_title(m, @"Delete");
                NSMenuItem *selAll = find_menu_item_title(m, @"Select All");
                if (!cut || !copy || !paste || !del || !selAll
                    || cut.enabled || copy.enabled || paste.enabled || del.enabled || !selAll.enabled) {
                    fprintf(stderr, "secondary_click failed: empty-sel states cut=%d copy=%d paste=%d del=%d all=%d\n",
                            cut.enabled, copy.enabled, paste.enabled, del.enabled, selAll.enabled);
                    ok = false;
                }
            }
        }

        // (c) Focused field with non-empty selection + real NSPasteboard string:
        // all 5 Edit items enabled and each queues exactly 1 canonical EV_KEY chord.
        if (ok) {
            [test_pb setString:@"clip" forType:NSPasteboardTypeString];
            g_test_context_pasteboard = test_pb;
            UiImeCursor cur = { .x = 20.0f, .y = 40.0f, .w = 1.5f, .h = 18.0f, .sel_start = 1u, .sel_end = 5u, .active = 1u };
            if (blood_ui_set_ime_cursor(h, &cur, 1u) == 0u) ok = false;
        }
        if (ok) {
            NSPoint p_fld = winPt(50.0, 50.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_fld
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:14 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            (void)blood_ui_poll(h, 0, drain, 16);
            expected_menus++;
            NSMenu *m = g_test_captured_context_menu;
            if (!m || tl_test_context_menu_count != expected_menus) {
                ok = false;
            } else {
                ok = invoke_menu_item_and_expect_key(h, m, @"Cut", UI_MOD_CMD, 'x', 0)
                    && invoke_menu_item_and_expect_key(h, m, @"Copy", UI_MOD_CMD, 'c', 0)
                    && invoke_menu_item_and_expect_key(h, m, @"Paste", UI_MOD_CMD, 'v', 0)
                    && invoke_menu_item_and_expect_key(h, m, @"Delete", 0u, UI_KEY_BACKSPACE, kVK_Delete)
                    && invoke_menu_item_and_expect_key(h, m, @"Select All", UI_MOD_CMD, 'a', 0);
            }
        }

        // Switch back to pb_probe (populated) for remaining tests so stringForType: is always guarded.
        pb_probe.hasString = YES;
        g_test_context_pasteboard = pb_probe;

        // (d) Focused editable field with ime_cursor.active == 0 (even with stale sel_start != sel_end):
        // ignores stale selection (Cut/Copy/Delete disabled) while keeping Paste & Select All enabled.
        if (ok) {
            UiImeCursor stale = { .x = 20.0f, .y = 40.0f, .w = 1.5f, .h = 18.0f, .sel_start = 1u, .sel_end = 5u, .active = 0u };
            if (blood_ui_set_ime_cursor(h, &stale, 1u) == 0u) ok = false;
        }
        if (ok) {
            NSPoint p_fld = winPt(50.0, 50.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_fld
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:15 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            (void)blood_ui_poll(h, 0, drain, 16);
            expected_menus++;
            NSMenu *m = g_test_captured_context_menu;
            NSMenuItem *cut = m ? find_menu_item_title(m, @"Cut") : nil;
            NSMenuItem *copy = m ? find_menu_item_title(m, @"Copy") : nil;
            NSMenuItem *paste = m ? find_menu_item_title(m, @"Paste") : nil;
            NSMenuItem *del = m ? find_menu_item_title(m, @"Delete") : nil;
            NSMenuItem *selAll = m ? find_menu_item_title(m, @"Select All") : nil;
            if (!m || tl_test_context_menu_count != expected_menus
                || cut.enabled || copy.enabled || del.enabled || !paste.enabled || !selAll.enabled) {
                fprintf(stderr, "secondary_click failed: ime_inactive cut=%d copy=%d paste=%d del=%d all=%d\n",
                        cut.enabled, copy.enabled, paste.enabled, del.enabled, selAll.enabled);
                ok = false;
            }
        }

        // (e) During active IME composition (preedit > 0), Cut/Copy/Delete are disabled even with selection.
        if (ok) {
            UiImeCursor cur = { .x = 20.0f, .y = 40.0f, .w = 1.5f, .h = 18.0f, .sel_start = 1u, .sel_end = 5u, .active = 1u };
            if (blood_ui_set_ime_cursor(h, &cur, 1u) == 0u) ok = false;
            {
                BORROW_SHELL(ms, h);
                if (ms) {
                    pthread_mutex_lock(&ms->mu);
                    ms->ime_preedit[0] = 'a';
                    ms->ime_preedit_len = 1u;
                    pthread_mutex_unlock(&ms->mu);
                }
            }
            NSPoint p_fld = winPt(50.0, 50.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_fld
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:16 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            (void)blood_ui_poll(h, 0, drain, 16);
            expected_menus++;
            NSMenu *m = g_test_captured_context_menu;
            if (!m || tl_test_context_menu_count != expected_menus) {
                ok = false;
            } else {
                NSMenuItem *cut = find_menu_item_title(m, @"Cut");
                NSMenuItem *copy = find_menu_item_title(m, @"Copy");
                NSMenuItem *del = find_menu_item_title(m, @"Delete");
                if (cut.enabled || copy.enabled || del.enabled) {
                    fprintf(stderr, "secondary_click failed: IME composing enabled cut=%d copy=%d del=%d\n",
                            cut.enabled, copy.enabled, del.enabled);
                    ok = false;
                }
            }
            {
                BORROW_SHELL(ms, h);
                if (ms) {
                    pthread_mutex_lock(&ms->mu);
                    ms->ime_preedit_len = 0u;
                    pthread_mutex_unlock(&ms->mu);
                }
            }
        }

        // (f) Read-only Blood text field (node 102): disables Cut, Copy (with !ime_active), Paste,
        // Delete, AND Select All.
        if (ok) {
            UiImeCursor inactive_cur = { .active = 0u };
            (void)blood_ui_set_ime_cursor(h, &inactive_cur, 1u);
            if (blood_ui_a11y_update(h, NULL, 0u, NULL, 0u, NULL, 0u, 102uLL, 1u) == 0u) ok = false;
        }
        if (ok) {
            NSPoint p_ro = winPt(50.0, 122.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_ro
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:17 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            (void)blood_ui_poll(h, 0, drain, 16);
            expected_menus++;
            NSMenu *m = g_test_captured_context_menu;
            NSMenuItem *cut = m ? find_menu_item_title(m, @"Cut") : nil;
            NSMenuItem *copy = m ? find_menu_item_title(m, @"Copy") : nil;
            NSMenuItem *paste = m ? find_menu_item_title(m, @"Paste") : nil;
            NSMenuItem *del = m ? find_menu_item_title(m, @"Delete") : nil;
            NSMenuItem *selAll = m ? find_menu_item_title(m, @"Select All") : nil;
            if (!m || tl_test_context_menu_count != expected_menus
                || cut.enabled || copy.enabled || paste.enabled || del.enabled || selAll.enabled) {
                fprintf(stderr, "secondary_click failed: read_only cut=%d copy=%d paste=%d del=%d all=%d\n",
                        cut.enabled, copy.enabled, paste.enabled, del.enabled, selAll.enabled);
                ok = false;
            }
            if (blood_ui_a11y_update(h, NULL, 0u, NULL, 0u, NULL, 0u, 100uLL, 1u) == 0u) ok = false;
        }

        // (g) Right-click on unfocused Blood text field (node 101) queues UI_A11Y_ACT_FOCUS for 101,
        // intercepts without raw EV_DOWN button 1, and enables Paste + Select All while disabling Cut/Copy/Delete.
        if (ok) {
            NSPoint p_unfoc = winPt(50.0, 86.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_unfoc
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:18 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool saw_focus_101 = false, leaked = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == UI_EV_A11Y_ACTION && drain[i].mods == UI_A11Y_ACT_FOCUS) {
                    uint64_t nid = ((uint64_t)(uint32_t)drain[i].a) | (((uint64_t)(uint32_t)drain[i].b) << 32);
                    if (nid == 101uLL) saw_focus_101 = true;
                }
                if (drain[i].kind == 4u || drain[i].kind == 5u) leaked = true;
            }
            expected_menus++;
            NSMenu *m = g_test_captured_context_menu;
            NSMenuItem *cut = m ? find_menu_item_title(m, @"Cut") : nil;
            NSMenuItem *paste = m ? find_menu_item_title(m, @"Paste") : nil;
            NSMenuItem *selAll = m ? find_menu_item_title(m, @"Select All") : nil;
            if (!saw_focus_101 || leaked || tl_test_context_menu_count != expected_menus
                || !cut || cut.enabled || !paste || !paste.enabled || !selAll || !selAll.enabled) {
                fprintf(stderr, "secondary_click failed: unfocused field focus=%d leaked=%d menus=%u\n",
                        saw_focus_101 ? 1 : 0, leaked ? 1 : 0, tl_test_context_menu_count);
                ok = false;
            }
        }

        // (h) Inline shortcut hint label (UI_A11Y_ROLE_LABEL node 150) drawn over field 100 falls through
        // so right-clicking inside the label still opens field 100's Edit context menu.
        if (ok) {
            NSPoint p_lbl = winPt(120.0, 50.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_lbl
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:19 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool leaked = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u || drain[i].kind == 5u) leaked = true;
            }
            expected_menus++;
            if (leaked || tl_test_context_menu_count != expected_menus) {
                fprintf(stderr, "secondary_click failed: label fallthrough leaked=%d menus=%u\n",
                        leaked ? 1 : 0, tl_test_context_menu_count);
                ok = false;
            }
        }

        // (i) Scrolled-offscreen fields inside ScrollView (300) and List (310) are NOT hit outside
        // their viewport (emit EV_DOWN button 1), whereas in-viewport field (node 302) IS hit.
        if (ok) {
            NSPoint p_off = winPt(210.0, 144.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_off
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:20 clickCount:1 pressure:1.0];
            NSEvent *ru = [NSEvent mouseEventWithType:NSEventTypeRightMouseUp location:p_off
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:21 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            [NSApp postEvent:ru atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool saw_btn1 = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u && ((drain[i].mods & UI_BUTTON_MASK) >> UI_BUTTON_SHIFT) == 1u) {
                    saw_btn1 = true;
                }
            }
            if (!saw_btn1 || tl_test_context_menu_count != expected_menus) {
                fprintf(stderr, "secondary_click failed: scrolled-offscreen field hit! btn1=%d menus=%u\n",
                        saw_btn1 ? 1 : 0, tl_test_context_menu_count);
                ok = false;
            }
        }
        if (ok) {
            UiA11yNode list_nodes[2] = {
                { .id = 310uLL, .parent = 0uLL, .x = 170.0f, .y = 180.0f, .w = 140.0f, .h = 60.0f, .role = UI_A11Y_ROLE_LIST },
                { .id = 311uLL, .parent = 310uLL, .x = 0.0f, .y = -50.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD },
            };
            if (blood_ui_a11y_update(h, list_nodes, 2u, NULL, 0u, NULL, 0u, 100uLL, 0u) == 0u) ok = false;
            if (ok) {
                NSPoint p_off = winPt(210.0, 144.0);
                NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_off
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:21 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd atStart:NO];
                uint64_t n = blood_ui_poll(h, 0, drain, 16);
                bool saw_btn1 = false;
                for (uint64_t i = 0; i < n; i++) {
                    if (drain[i].kind == 4u && ((drain[i].mods & UI_BUTTON_MASK) >> UI_BUTTON_SHIFT) == 1u) {
                        saw_btn1 = true;
                    }
                }
                if (!saw_btn1 || tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: list-offscreen field hit! btn1=%d menus=%u\n",
                            saw_btn1 ? 1 : 0, tl_test_context_menu_count);
                    ok = false;
                }
            }
            uint64_t rem_list[2] = { 310uLL, 311uLL };
            (void)blood_ui_a11y_update(h, NULL, 0u, rem_list, 2u, NULL, 0u, 100uLL, 0u);
        }
        if (ok) {
            NSPoint p_in = winPt(210.0, 202.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_in
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:22 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            (void)blood_ui_poll(h, 0, drain, 16);
            expected_menus++;
            if (tl_test_context_menu_count != expected_menus) {
                fprintf(stderr, "secondary_click failed: in-scroll field missed menus=%u\n",
                        tl_test_context_menu_count);
                ok = false;
            }
        }

        // (j) Popover-occluded base field & button are skipped DURING the a11y walk in BOTH
        // declaration orders (even when popover fields physically overlap them), uncovered base
        // halves still hit, and a half-scrolled field inside a popover ScrollView is clipped to
        // its scroll viewport so its visible half hits while its clipped-off half does not.
        if (ok) {
            ClipRect ov_rc = { .rect = { 80.0f, 36.0f, 120.0f, 100.0f } };
            if (blood_ui_set_overlay_hits(h, &ov_rc, 1u, 1u) == 0u) ok = false;
            uint64_t clear_base[8] = { 100uLL, 101uLL, 102uLL, 150uLL, 200uLL, 300uLL, 301uLL, 302uLL };
            uint64_t clear_ov[8] = { 100uLL, 200uLL, 201uLL, 400uLL, 401uLL, 402uLL, 403uLL, 404uLL };
            (void)blood_ui_a11y_update(h, NULL, 0u, clear_base, 8u, NULL, 0u, 100uLL, 1u);
            for (int order = 0; order < 2 && ok; order++) {
                // Base field 100: (10..150, 36..64); base button 200: (10..150, 72..100);
                // base list 201: (10..150, 104..132).
                // Popover 400: (80..200, 36..136):
                //   401 (90..190, 40..64) physically overlaps base field 100!
                //   402 (90..190, 74..98) physically overlaps base button 200!
                //   403 ScrollView (90..190, 104..132) overlaps base list 201 and holds
                //       half-scrolled field 404 at unclipped (94..184, 120..148), extending
                //       12pt past the popover bottom!
                UiA11yNode n_base_fld  = { .id = 100uLL, .parent = 0uLL, .x = 10.0f, .y = 36.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD };
                UiA11yNode n_base_btn  = { .id = 200uLL, .parent = 0uLL, .x = 10.0f, .y = 72.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_BUTTON };
                UiA11yNode n_base_list = { .id = 201uLL, .parent = 0uLL, .x = 10.0f, .y = 104.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_LIST };
                UiA11yNode n_pop_grp   = { .id = 400uLL, .parent = 0uLL, .x = 80.0f, .y = 36.0f, .w = 120.0f, .h = 100.0f, .role = UI_A11Y_ROLE_GROUP };
                UiA11yNode n_pop_f1    = { .id = 401uLL, .parent = 400uLL, .x = 10.0f, .y = 4.0f, .w = 100.0f, .h = 24.0f, .role = UI_A11Y_ROLE_TEXT_FIELD };
                UiA11yNode n_pop_f2    = { .id = 402uLL, .parent = 400uLL, .x = 10.0f, .y = 38.0f, .w = 100.0f, .h = 24.0f, .role = UI_A11Y_ROLE_TEXT_FIELD };
                UiA11yNode n_pop_scr   = { .id = 403uLL, .parent = 400uLL, .x = 10.0f, .y = 68.0f, .w = 100.0f, .h = 28.0f, .role = UI_A11Y_ROLE_SCROLL_VIEW };
                UiA11yNode n_pop_f3    = { .id = 404uLL, .parent = 403uLL, .x = 4.0f, .y = 16.0f, .w = 90.0f, .h = 28.0f, .role = UI_A11Y_ROLE_TEXT_FIELD };
                UiA11yNode ov_nodes[8];
                if (order == 0) {
                    ov_nodes[0] = n_base_fld; ov_nodes[1] = n_base_btn; ov_nodes[2] = n_base_list;
                    ov_nodes[3] = n_pop_grp;  ov_nodes[4] = n_pop_f1;
                    ov_nodes[5] = n_pop_f2;   ov_nodes[6] = n_pop_scr; ov_nodes[7] = n_pop_f3;
                } else {
                    ov_nodes[0] = n_pop_grp;  ov_nodes[1] = n_pop_f1;
                    ov_nodes[2] = n_pop_f2;   ov_nodes[3] = n_pop_scr; ov_nodes[4] = n_pop_f3;
                    ov_nodes[5] = n_base_fld; ov_nodes[6] = n_base_btn; ov_nodes[7] = n_base_list;
                }
                if (order > 0) {
                    (void)blood_ui_a11y_update(h, NULL, 0u, clear_ov, 8u, NULL, 0u, 100uLL, 0u);
                }
                if (blood_ui_a11y_update(h, ov_nodes, 8u, NULL, 0u, NULL, 0u, 100uLL, 1u) == 0u) {
                    ok = false;
                    break;
                }
                // 1. Popover empty margin covering base field 100 (x=84, y=50): must NOT hit.
                NSPoint p_cov = winPt(84.0, 50.0);
                NSEvent *rd_cov = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_cov
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:23 + order * 6 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_cov atStart:NO];
                uint64_t n_cov = blood_ui_poll(h, 0, drain, 16);
                bool saw_cov_btn1 = false;
                for (uint64_t i = 0; i < n_cov; i++) {
                    if (drain[i].kind == 4u && ((drain[i].mods & UI_BUTTON_MASK) >> UI_BUTTON_SHIFT) == 1u) {
                        saw_cov_btn1 = true;
                    }
                }
                if (!saw_cov_btn1 || tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: popover-occluded order=%d btn1=%d menus=%u\n",
                            order, saw_cov_btn1 ? 1 : 0, tl_test_context_menu_count);
                    ok = false;
                    break;
                }
                // 2. Uncovered left half of base field 100 (x=40, y=50): MUST hit 100 (already focused).
                NSPoint p_uncov = winPt(40.0, 50.0);
                NSEvent *rd_uncov = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_uncov
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:24 + order * 6 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_uncov atStart:NO];
                (void)blood_ui_poll(h, 0, drain, 16);
                expected_menus++;
                if (tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: uncovered half missed order=%d\n", order);
                    ok = false;
                    break;
                }
                // 3. Popover field 401 physically overlapping partially-covered base field 100 at (120, 50):
                // MUST hit 401 (queuing UI_A11Y_ACT_FOCUS for 401), never base field 100.
                NSPoint p_ov_fld = winPt(120.0, 50.0);
                NSEvent *rd_ov_fld = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_ov_fld
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:25 + order * 6 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_ov_fld atStart:NO];
                uint64_t n_ov_fld = blood_ui_poll(h, 0, drain, 16);
                bool saw_401 = false;
                for (uint64_t i = 0; i < n_ov_fld; i++) {
                    if (drain[i].kind == UI_EV_A11Y_ACTION && drain[i].mods == UI_A11Y_ACT_FOCUS) {
                        uint64_t nid = ((uint64_t)(uint32_t)drain[i].a) | (((uint64_t)(uint32_t)drain[i].b) << 32);
                        if (nid == 401uLL) saw_401 = true;
                    }
                }
                expected_menus++;
                if (!saw_401 || tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: overlap base field order=%d saw_401=%d menus=%u\n",
                            order, saw_401 ? 1 : 0, tl_test_context_menu_count);
                    ok = false;
                    break;
                }
                // 4. Popover field 402 physically overlapping partially-covered base button 200 at (120, 86):
                // MUST hit 402 (queuing UI_A11Y_ACT_FOCUS for 402), never blocked by base button 200.
                NSPoint p_ov_btn = winPt(120.0, 86.0);
                NSEvent *rd_ov_btn = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_ov_btn
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:26 + order * 6 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_ov_btn atStart:NO];
                uint64_t n_ov_btn = blood_ui_poll(h, 0, drain, 16);
                bool saw_402 = false;
                for (uint64_t i = 0; i < n_ov_btn; i++) {
                    if (drain[i].kind == UI_EV_A11Y_ACTION && drain[i].mods == UI_A11Y_ACT_FOCUS) {
                        uint64_t nid = ((uint64_t)(uint32_t)drain[i].a) | (((uint64_t)(uint32_t)drain[i].b) << 32);
                        if (nid == 402uLL) saw_402 = true;
                    }
                }
                expected_menus++;
                if (!saw_402 || tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: overlap base button order=%d saw_402=%d menus=%u\n",
                            order, saw_402 ? 1 : 0, tl_test_context_menu_count);
                    ok = false;
                    break;
                }
                // 5. Half-scrolled popover field 404 inside ScrollView 403 (y=104..132): visible upper
                // half at (120, 126) MUST hit 404 even though unclipped 404 extends past popover bottom.
                NSPoint p_hvis = winPt(120.0, 126.0);
                NSEvent *rd_hvis = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_hvis
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:27 + order * 6 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_hvis atStart:NO];
                uint64_t n_hvis = blood_ui_poll(h, 0, drain, 16);
                bool saw_404 = false;
                for (uint64_t i = 0; i < n_hvis; i++) {
                    if (drain[i].kind == UI_EV_A11Y_ACTION && drain[i].mods == UI_A11Y_ACT_FOCUS) {
                        uint64_t nid = ((uint64_t)(uint32_t)drain[i].a) | (((uint64_t)(uint32_t)drain[i].b) << 32);
                        if (nid == 404uLL) saw_404 = true;
                    }
                }
                expected_menus++;
                if (!saw_404 || tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: half-scrolled popover field order=%d saw_404=%d menus=%u\n",
                            order, saw_404 ? 1 : 0, tl_test_context_menu_count);
                    ok = false;
                    break;
                }
                // 6. Clipped-off lower half of 404 at (120, 134) (outside ScrollView 403 y=104..132):
                // MUST NOT hit (emits EV_DOWN button 1, 0 new menu).
                NSPoint p_hclip = winPt(120.0, 134.0);
                NSEvent *rd_hclip = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_hclip
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:28 + order * 6 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_hclip atStart:NO];
                uint64_t n_hclip = blood_ui_poll(h, 0, drain, 16);
                bool saw_hclip_btn1 = false;
                for (uint64_t i = 0; i < n_hclip; i++) {
                    if (drain[i].kind == 4u && ((drain[i].mods & UI_BUTTON_MASK) >> UI_BUTTON_SHIFT) == 1u) {
                        saw_hclip_btn1 = true;
                    }
                }
                if (!saw_hclip_btn1 || tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: half-scrolled clipped part order=%d btn1=%d menus=%u\n",
                            order, saw_hclip_btn1 ? 1 : 0, tl_test_context_menu_count);
                    ok = false;
                    break;
                }
            }
            // Restore base tree & clear overlay hits.
            (void)blood_ui_set_overlay_hits(h, NULL, 0u, 0u);
            if (ok && blood_ui_a11y_update(h, nodes, 8u, clear_ov, 8u, NULL, 0u, 100uLL, 1u) == 0u) ok = false;
        }

        // (k) Hosted sibling NSTextView loses firstResponder to UiMetalView on Blood-field right-click
        // AND on Ctrl+left-click (including rapid second Ctrl-click clickCount == 2).
        if (ok) {
            if (![win makeFirstResponder:sib] || win.firstResponder != sib) {
                fprintf(stderr, "secondary_click failed: could not focus sibling firstResponder\n");
                ok = false;
            }
        }
        if (ok) {
            NSPoint p_fld = winPt(50.0, 50.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_fld
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:30 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            (void)blood_ui_poll(h, 0, drain, 16);
            expected_menus++;
            if (tl_test_context_menu_count != expected_menus || win.firstResponder != mv) {
                fprintf(stderr, "secondary_click failed: right-click did not resign sibling fr=%p mv=%p\n",
                        (__bridge void *)win.firstResponder, (__bridge void *)mv);
                ok = false;
            }
        }
        if (ok) {
            if (![win makeFirstResponder:sib] || win.firstResponder != sib) ok = false;
        }
        if (ok) {
            NSPoint p_fld = winPt(50.0, 50.0);
            NSEvent *cd = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p_fld
                modifierFlags:NSEventModifierFlagControl timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:31 clickCount:2 pressure:1.0];
            NSEvent *cu = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:p_fld
                modifierFlags:NSEventModifierFlagControl timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:32 clickCount:2 pressure:1.0];
            [NSApp postEvent:cd atStart:NO];
            [NSApp postEvent:cu atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool leaked = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u || drain[i].kind == 5u) leaked = true;
            }
            expected_menus++;
            if (leaked || tl_test_context_menu_count != expected_menus || win.firstResponder != mv) {
                fprintf(stderr, "secondary_click failed: rapid ctrl-click leaked=%d menus=%u fr=%p mv=%p\n",
                        leaked ? 1 : 0, tl_test_context_menu_count,
                        (__bridge void *)win.firstResponder, (__bridge void *)mv);
                ok = false;
            }
        }

        // (l) Right-click over hosted sibling NSTextView routes to the sibling and never emits
        // EV_DOWN button 1 or Blood's field context menu.
        if (ok) {
            NSPoint p_sib = NSMakePoint(250.0, 165.0);
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_sib
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:33 clickCount:1 pressure:1.0];
            NSEvent *ru = [NSEvent mouseEventWithType:NSEventTypeRightMouseUp location:p_sib
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:34 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            [NSApp postEvent:ru atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool leaked = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u || drain[i].kind == 5u) leaked = true;
            }
            if (sib.rightDowns != 1 || leaked || tl_test_context_menu_count != expected_menus) {
                fprintf(stderr, "secondary_click failed: sibling rightDowns=%d leaked=%d menus=%u\n",
                        sib.rightDowns, leaked ? 1 : 0, tl_test_context_menu_count);
                ok = false;
            }
        }

        // (m) Right-click and Ctrl+left-click over window titlebar/accessory chrome forward to AppKit
        // without emitting Blood EV_DOWN or Blood's context menu, even if an a11y field sits behind it.
        if (ok && chrome_probe) {
            UiA11yNode under_chrome = {
                .id = 500uLL, .parent = 0uLL, .x = 100.0f, .y = 0.0f, .w = 80.0f, .h = 24.0f,
                .role = UI_A11Y_ROLE_TEXT_FIELD,
            };
            (void)blood_ui_a11y_update(h, &under_chrome, 1u, NULL, 0u, NULL, 0u, 100uLL, 0u);
            NSPoint p_chrome = [chrome_probe convertPoint:NSMakePoint(40.0, 10.0) toView:nil];
            NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_chrome
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:35 clickCount:1 pressure:1.0];
            NSEvent *ru = [NSEvent mouseEventWithType:NSEventTypeRightMouseUp location:p_chrome
                modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:36 clickCount:1 pressure:1.0];
            [NSApp postEvent:rd atStart:NO];
            [NSApp postEvent:ru atStart:NO];
            uint64_t n = blood_ui_poll(h, 0, drain, 16);
            bool leaked = false;
            for (uint64_t i = 0; i < n; i++) {
                if (drain[i].kind == 4u || drain[i].kind == 5u) leaked = true;
            }
            if (chrome_probe.rightDowns != 1 || leaked || tl_test_context_menu_count != expected_menus) {
                fprintf(stderr, "secondary_click failed: chrome rightDowns=%d leaked=%d menus=%u\n",
                        chrome_probe.rightDowns, leaked ? 1 : 0, tl_test_context_menu_count);
                ok = false;
            }
            NSEvent *cd = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p_chrome
                modifierFlags:NSEventModifierFlagControl timestamp:0.0 windowNumber:win.windowNumber
                context:nil eventNumber:37 clickCount:1 pressure:1.0];
            [NSApp postEvent:cd atStart:NO];
            uint64_t nc = blood_ui_poll(h, 0, drain, 16);
            bool leaked_c = false;
            for (uint64_t i = 0; i < nc; i++) {
                if (drain[i].kind == 4u || drain[i].kind == 5u) leaked_c = true;
            }
            if ((chrome_probe.leftDowns + chrome_probe.menuQueries) < 1
                || leaked_c || tl_test_context_menu_count != expected_menus) {
                fprintf(stderr, "secondary_click failed: chrome ctrl-click leftDowns=%d rightDowns=%d menuQ=%d leaked=%d menus=%u\n",
                        chrome_probe.leftDowns, chrome_probe.rightDowns, chrome_probe.menuQueries,
                        leaked_c ? 1 : 0, tl_test_context_menu_count);
                ok = false;
            }
            uint64_t rem_chrome = 500uLL;
            (void)blood_ui_a11y_update(h, NULL, 0u, &rem_chrome, 1u, NULL, 0u, 100uLL, 0u);
        }

        // (n) Non-unit ui_scale (1.5x): a11y field hit-testing and blocking-overlay occlusion both
        // scale into UiMetalView point coordinates.
        if (ok) {
            if (blood_ui_set_ui_scale(h, 1500uLL) == 0u) ok = false;
            ClipRect ov_rc = { .rect = { 80.0f, 36.0f, 120.0f, 100.0f } };
            if (ok && blood_ui_set_overlay_hits(h, &ov_rc, 1u, 1u) == 0u) ok = false;
            if (ok) {
                // Node 100 logical (10, 36, 140, 28) -> scaled view (15, 54, 210, 42).
                // Unscaled point (40, 42) is above scaled y=54: must NOT hit.
                NSPoint p_miss = winPt(40.0, 42.0);
                NSEvent *rd_miss = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_miss
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:38 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_miss atStart:NO];
                (void)blood_ui_poll(h, 0, drain, 16);
                if (tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: ui_scale 1.5x unscaled pt hit\n");
                    ok = false;
                }
            }
            if (ok) {
                // Scaled covered half (x=160 in ov_rc 120..300, y=70 in 54..96): must NOT hit.
                NSPoint p_scov = winPt(160.0, 70.0);
                NSEvent *rd_scov = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_scov
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:39 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_scov atStart:NO];
                (void)blood_ui_poll(h, 0, drain, 16);
                if (tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: ui_scale 1.5x overlay-covered pt hit\n");
                    ok = false;
                }
            }
            if (ok) {
                // Scaled uncovered half (x=60 in 15..120, y=70 in 54..96): MUST hit.
                NSPoint p_shit = winPt(60.0, 70.0);
                NSEvent *rd_shit = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p_shit
                    modifierFlags:0 timestamp:0.0 windowNumber:win.windowNumber
                    context:nil eventNumber:40 clickCount:1 pressure:1.0];
                [NSApp postEvent:rd_shit atStart:NO];
                (void)blood_ui_poll(h, 0, drain, 16);
                expected_menus++;
                if (tl_test_context_menu_count != expected_menus) {
                    fprintf(stderr, "secondary_click failed: ui_scale 1.5x uncovered pt missed\n");
                    ok = false;
                }
            }
            (void)blood_ui_set_overlay_hits(h, NULL, 0u, 0u);
            (void)blood_ui_set_ui_scale(h, 1000uLL);
        }

        // (o) windowDidResignKey: and blood_ui_adopt clear right_mouse_owner latch.
        if (ok) {
            UiWinDelegate *del = nil;
            {
                BORROW_SHELL(ms, h);
                if (ms) {
                    del = ms->delegate;
                    ms->right_mouse_owner = 3u;
                }
            }
            if (del) {
                [del windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:win]];
            }
            {
                BORROW_SHELL(ms, h);
                if (!ms || ms->right_mouse_owner != 0u) {
                    fprintf(stderr, "secondary_click failed: windowDidResignKey did not clear right_mouse_owner\n");
                    ok = false;
                } else {
                    ms->right_mouse_owner = 2u;
                }
            }
            if (ok && blood_ui_adopt(h) != h) {
                fprintf(stderr, "secondary_click failed: blood_ui_adopt failed\n");
                ok = false;
            }
            if (ok) {
                BORROW_SHELL(ms, h);
                if (!ms || ms->right_mouse_owner != 0u) {
                    fprintf(stderr, "secondary_click failed: blood_ui_adopt did not clear right_mouse_owner\n");
                    ok = false;
                }
            }
        }

        if (ok && pb_probe.readCalls != 0) {
            fprintf(stderr, "secondary_click failed: stringForType: was called %d times\n", pb_probe.readCalls);
            ok = false;
        }

        tl_test_capture_context_menu = false;
        g_test_captured_context_menu = nil;
        g_test_context_pasteboard = nil;
        [test_pb releaseGlobally];
        if (chrome_probe) [chrome_probe removeFromSuperview];
        [sib removeFromSuperview];
        [win orderOut:nil];
        if (!async_wake_clear_inbox(h)) ok = false;
        blood_ui_close(h);
        return ok;
    }
}

// Posts one secondary click (right button, or Ctrl+left-click) at view-local `(vx, vy)` and
// returns the events it leaves for Blood.
// Real NSEvents handed to blood_ui_poll in place of the AppKit queue. Posting them would lose a
// CGEvent-backed event's window, position and button number.
static NSMutableArray<NSEvent *> *g_test_event_feed;

@interface NSApplication (UiTestEventFeed)
@end
@implementation NSApplication (UiTestEventFeed)
- (NSEvent *)uiTest_nextEventMatchingMask:(NSEventMask)mask untilDate:(NSDate *)until
                                   inMode:(NSRunLoopMode)mode dequeue:(BOOL)dequeue {
    if (g_test_event_feed.count == 0u) {
        return [self uiTest_nextEventMatchingMask:mask untilDate:until inMode:mode dequeue:dequeue];
    }
    NSEvent *e = g_test_event_feed.firstObject;
    if (dequeue) [g_test_event_feed removeObjectAtIndex:0u];
    return e;
}
@end

static void test_swap_event_feed(void) {
    method_exchangeImplementations(
        class_getInstanceMethod([NSApplication class], @selector(nextEventMatchingMask:untilDate:inMode:dequeue:)),
        class_getInstanceMethod([NSApplication class], @selector(uiTest_nextEventMatchingMask:untilDate:inMode:dequeue:)));
}

// Polls h once over events alone and keeps what the pointer did: EV_MOVE, EV_DOWN, EV_UP, EV_SCROLL.
static size_t test_feed_pointer(uint64_t h, NSArray<NSEvent *> *events, HostEvent *out, size_t cap) {
    HostEvent got[16];
    g_test_event_feed = [events mutableCopy];
    test_swap_event_feed();
    uint64_t n = blood_ui_poll(h, 0uLL, got, 16uLL);
    test_swap_event_feed();
    bool consumed = g_test_event_feed.count == 0u;
    g_test_event_feed = nil;
    size_t kept = 0u;
    for (uint64_t i = 0uLL; consumed && i < n && kept < cap; i++) {
        if (got[i].kind >= 3u && got[i].kind <= 6u) out[kept++] = got[i];
    }
    return kept;
}

static NSEvent *test_button_event(NSWindow *win, NSEventType type, int64_t button, NSPoint at, NSEventModifierFlags flags) {
    NSEvent *e = [NSEvent mouseEventWithType:type location:at modifierFlags:flags timestamp:0.0
                                windowNumber:win.windowNumber context:nil eventNumber:1 clickCount:1 pressure:1.0];
    // Only the CGEvent can name a button past the right one.
    CGEventRef cg = e.CGEvent ? CGEventCreateCopy(e.CGEvent) : NULL;
    if (!cg) return nil;
    CGEventSetIntegerValueField(cg, kCGMouseEventButtonNumber, button);
    NSEvent *made = [NSEvent eventWithCGEvent:cg];
    CFRelease(cg);
    return (made.window == win && made.buttonNumber == button) ? made : nil;
}

static NSWindow *test_open_pointer_window(uint64_t *host, NSView **view) {
    static const char title[] = "pointer-events";
    uint64_t h = blood_ui_open(320, 200, (const uint8_t *)title, sizeof(title) - 1,
        UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
    *host = h;
    BORROW_SHELL(s, h);
    if (!s || !s->window || !s->metal_view) return nil;
    s->window.alphaValue = 0.0;
    [s->window setFrameOrigin:NSMakePoint(-20000.0, -20000.0)];
    [s->window orderBack:nil];
    *view = s->metal_view;
    return s->window;
}

@interface UiMiddleClickSiblingProbe : NSView
@property (nonatomic, assign) int seen;
@end
@implementation UiMiddleClickSiblingProbe
- (void)otherMouseDown:(NSEvent *)event { (void)event; self.seen += 1; }
- (void)otherMouseDragged:(NSEvent *)event { (void)event; self.seen += 10; }
- (void)otherMouseUp:(NSEvent *)event { (void)event; self.seen += 100; }
@end

// Presses, drags and releases each button with modifiers held, inside and outside the view.
bool ui_shell_test_pointer_buttons(void) {
    if (![NSThread isMainThread]) return false;
    @autoreleasepool {
        [NSApplication sharedApplication];
        uint64_t h = 0uLL;
        NSView *mv = nil;
        NSWindow *win = test_open_pointer_window(&h, &mv);
        bool ok = win != nil && async_wake_clear_inbox(h);
        NSPoint (^winPt)(CGFloat, CGFloat) = ^NSPoint(CGFloat vx, CGFloat vy) {
            return [mv convertPoint:NSMakePoint(vx, vy) toView:nil];
        };
        const NSEventModifierFlags held = NSEventModifierFlagShift | NSEventModifierFlagOption;
        const uint32_t held_mods = UI_MOD_SHIFT | UI_MOD_OPT;
        const struct { NSEventType down, drag, up; uint32_t button; } gestures[] = {
            { NSEventTypeRightMouseDown, NSEventTypeRightMouseDragged, NSEventTypeRightMouseUp, UI_BUTTON_RIGHT },
            { NSEventTypeOtherMouseDown, NSEventTypeOtherMouseDragged, NSEventTypeOtherMouseUp, UI_BUTTON_MIDDLE },
        };
        HostEvent got[8] = { 0 };
        for (size_t g = 0u; ok && g < 2u; g++) {
            uint32_t button = gestures[g].button;
            uint32_t button_bits = button << UI_BUTTON_SHIFT;
            NSEvent *down = test_button_event(win, gestures[g].down, button, winPt(40.0, 60.0), held);
            NSEvent *drag = test_button_event(win, gestures[g].drag, button, winPt(70.0, 90.0), held);
            NSEvent *up = test_button_event(win, gestures[g].up, button, winPt(70.0, 90.0), held);
            NSEvent *up_outside = test_button_event(win, gestures[g].up, button, winPt(-30.0, 90.0), held);
            if (!down || !drag || !up || !up_outside) { ok = false; break; }
            size_t n = test_feed_pointer(h, @[down, drag, up], got, 8u);
            ok = n == 3u
                && got[0].kind == 4u && (got[0].mods & UI_BUTTON_MASK) == button_bits && (got[0].mods & 0xFu) == held_mods
                && got[0].a == 40 * 16 && got[0].b == 60 * 16
                && got[1].kind == 3u && got[1].mods == held_mods && got[1].a == 70 * 16 && got[1].b == 90 * 16
                && got[2].kind == 5u && got[2].mods == (held_mods | button_bits) && got[2].a == 70 * 16;
            // A release outside the view also moves the pointer off everything.
            n = ok ? test_feed_pointer(h, @[down, up_outside], got, 8u) : 0u;
            ok = n == 3u && got[1].kind == 5u && got[1].mods == (held_mods | button_bits) && got[1].a == -30 * 16
                && got[2].kind == 3u && got[2].a == -16 && got[2].b == -16;
            // A drag or release with no press here belongs to someone else.
            ok = ok && test_feed_pointer(h, @[drag, up], got, 8u) == 0u;
            if (!ok) fprintf(stderr, "pointer_buttons failed: button %u n=%zu\n", button, n);
        }
        if (ok) {
            NSEvent *move = [NSEvent mouseEventWithType:NSEventTypeMouseMoved location:winPt(20.0, 70.0)
                modifierFlags:held timestamp:0.0 windowNumber:win.windowNumber context:nil eventNumber:2 clickCount:0 pressure:0.0];
            NSEvent *up = test_button_event(win, NSEventTypeLeftMouseUp, 0, winPt(20.0, 70.0), held);
            size_t n = up ? test_feed_pointer(h, @[move, up], got, 8u) : 0u;
            ok = n == 2u && got[0].kind == 3u && got[0].mods == held_mods && got[1].kind == 5u && got[1].mods == held_mods;
            if (!ok) fprintf(stderr, "pointer_buttons failed: left move/up modifiers n=%zu\n", n);
        }
        if (ok) {
            NSEvent *back = test_button_event(win, NSEventTypeOtherMouseDown, 3, winPt(40.0, 60.0), 0);
            ok = back && test_feed_pointer(h, @[back], got, 8u) == 0u;
            if (!ok) fprintf(stderr, "pointer_buttons failed: a side button reached the inbox\n");
        }
        if (ok) {
            // A hosted sibling keeps its whole middle-button gesture, even once dragged off it.
            UiMiddleClickSiblingProbe *sib = [[UiMiddleClickSiblingProbe alloc]
                initWithFrame:[win.contentView convertRect:NSMakeRect(200.0, 60.0, 80.0, 60.0) fromView:mv]];
            [win.contentView addSubview:sib positioned:NSWindowAbove relativeTo:mv];
            NSEvent *down = test_button_event(win, NSEventTypeOtherMouseDown, 2, winPt(220.0, 80.0), 0);
            NSEvent *drag = test_button_event(win, NSEventTypeOtherMouseDragged, 2, winPt(40.0, 80.0), 0);
            NSEvent *up = test_button_event(win, NSEventTypeOtherMouseUp, 2, winPt(40.0, 80.0), 0);
            size_t n = (down && drag && up) ? test_feed_pointer(h, @[down, drag, up], got, 8u) : 1u;
            [sib removeFromSuperview];
            ok = n == 0u && sib.seen == 111;
            if (!ok) fprintf(stderr, "pointer_buttons failed: sibling n=%zu seen=%d\n", n, sib.seen);
        }
        if (ok) {
            // Losing key focus or being adopted forgets a held middle button.
            NSEvent *down = test_button_event(win, NSEventTypeOtherMouseDown, 2, winPt(40.0, 60.0), 0);
            NSEvent *drag = test_button_event(win, NSEventTypeOtherMouseDragged, 2, winPt(70.0, 90.0), 0);
            (void)test_feed_pointer(h, @[down], got, 8u);
            [win.delegate windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:win]];
            bool resigned = test_feed_pointer(h, @[drag], got, 8u) == 0u;
            (void)test_feed_pointer(h, @[down], got, 8u);
            bool adopted = blood_ui_adopt(h) == h && test_feed_pointer(h, @[drag], got, 8u) == 0u;
            ok = resigned && adopted;
            if (!ok) fprintf(stderr, "pointer_buttons failed: latch resigned=%d adopted=%d\n", resigned, adopted);
        }
        [win orderOut:nil];
        if (h) {
            (void)async_wake_clear_inbox(h);
            blood_ui_close(h);
        }
        return ok;
    }
}

// A wheel event over a window: no public call gives a CGEvent-backed one its window.
static NSWindow *g_test_wheel_window;
@interface UiTestWheelEvent : NSEvent
@end
@implementation UiTestWheelEvent
- (NSWindow *)window { return g_test_wheel_window; }
@end

static NSEvent *test_wheel_event(NSWindow *win, NSPoint at, bool precise, int32_t dx, int32_t dy) {
    NSEvent *place = [NSEvent mouseEventWithType:NSEventTypeMouseMoved location:at modifierFlags:0 timestamp:0.0
                                    windowNumber:win.windowNumber context:nil eventNumber:1 clickCount:0 pressure:0.0];
    CGEventRef cg = CGEventCreateScrollWheelEvent(
        NULL, precise ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine, 2u, dy, dx);
    if (!cg || !place.CGEvent) {
        if (cg) CFRelease(cg);
        return nil;
    }
    CGEventSetLocation(cg, CGEventGetLocation(place.CGEvent));
    CGEventSetFlags(cg, kCGEventFlagMaskShift);
    NSEvent *e = [NSEvent eventWithCGEvent:cg];
    CFRelease(cg);
    if (!e || e.hasPreciseScrollingDeltas != precise || !NSEqualPoints(e.locationInWindow, at)) return nil;
    object_setClass(e, [UiTestWheelEvent class]);
    return e;
}

// Wheel and trackpad deltas reach the inbox in logical points at every UI scale.
bool ui_shell_test_wheel_scale(void) {
    if (![NSThread isMainThread]) return false;
    @autoreleasepool {
        [NSApplication sharedApplication];
        uint64_t h = 0uLL;
        NSView *mv = nil;
        NSWindow *win = test_open_pointer_window(&h, &mv);
        bool ok = win != nil;
        g_test_wheel_window = win;
        const uint64_t scales_milli[] = { 1000uLL, 1500uLL, 2000uLL };
        for (size_t i = 0u; ok && i < 6u; i++) {
            uint64_t milli = scales_milli[i / 2u];
            bool precise = (i % 2u) != 0u;
            double per_point = 16.0 * 1000.0 / (double)milli;
            double per_step = precise ? per_point : 40.0 * per_point;
            ok = blood_ui_set_ui_scale(h, milli) != 0uLL && async_wake_clear_inbox(h);
            NSEvent *e = ok ? test_wheel_event(win, [mv convertPoint:NSMakePoint(60.0, 90.0) toView:nil], precise, -2, 3) : nil;
            if (!e) { ok = false; break; }
            // AppKit may swap axes or accelerate, so the event itself says how far it moved.
            int32_t want_x = (int32_t)lround(e.scrollingDeltaX * per_step);
            int32_t want_y = (int32_t)lround(e.scrollingDeltaY * per_step);
            HostEvent got[4] = { 0 };
            size_t n = test_feed_pointer(h, @[e], got, 4u);
            ok = n == 2u && (want_x != 0 || want_y != 0)
                && got[0].kind == 3u && got[0].mods == UI_MOD_SHIFT
                && got[0].a == (int32_t)lround(60.0 * per_point) && got[0].b == (int32_t)lround(90.0 * per_point)
                && got[1].kind == 6u && got[1].a == want_x && got[1].b == want_y
                && (got[1].mods & UI_MOD_SHIFT) != 0u && ((got[1].mods & UI_WHEEL_PRECISE) != 0u) == precise;
            if (!ok) {
                fprintf(stderr, "wheel_scale failed: scale=%llu precise=%d n=%zu got=(%d,%d) want=(%d,%d)\n",
                        (unsigned long long)milli, precise, n, got[1].a, got[1].b, want_x, want_y);
            }
        }
        g_test_wheel_window = nil;
        [win orderOut:nil];
        if (h) {
            (void)async_wake_clear_inbox(h);
            blood_ui_close(h);
        }
        return ok;
    }
}

static uint64_t post_secondary_click(
    uint64_t h, NSWindow *win, NSView *mv, CGFloat vx, CGFloat vy, bool ctrl_left,
    HostEvent *out, uint64_t cap
) {
    NSPoint at = [mv convertPoint:NSMakePoint(vx, vy) toView:nil];
    NSEventModifierFlags flags = ctrl_left ? NSEventModifierFlagControl : 0;
    NSEventType types[2] = {
        ctrl_left ? NSEventTypeLeftMouseDown : NSEventTypeRightMouseDown,
        ctrl_left ? NSEventTypeLeftMouseUp : NSEventTypeRightMouseUp,
    };
    for (int i = 0; i < 2; i++) {
        [NSApp postEvent:[NSEvent mouseEventWithType:types[i] location:at modifierFlags:flags
                                           timestamp:0.0 windowNumber:win.windowNumber context:nil
                                         eventNumber:60 + i clickCount:1 pressure:1.0]
                 atStart:NO];
    }
    return blood_ui_poll(h, 0, out, cap);
}

// Secondary clicks over View.selectable_text open a menu of only Copy and Select All, focus the
// clicked block first when another node has focus, and respect overlays, clips and DISABLED.
bool ui_shell_test_selectable_context_menu(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "selectable_menu failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) return false;
        const char title[] = "selectable-menu";
        uint64_t h = blood_ui_open(320, 300, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) return false;
        NSWindow *win = nil;
        NSView *mv = nil;
        {
            BORROW_SHELL(ms, h);
            if (ms) {
                win = ms->window;
                mv = ms->metal_view;
            }
        }
        if (!win || !mv) {
            blood_ui_close(h);
            return false;
        }
        win.alphaValue = 0.0;
        [win setFrameOrigin:NSMakePoint(-20000.0, -20000.0)];
        [win orderBack:nil];

        // 28 pt rows from y=36, 36 pt apart, below the titlebar strip. 500 has focus, 503 has no
        // text, 506 is an ordinary label, 508 is scrolled above its viewport 507 and 509 is inside.
        const uint8_t words[] = "text";
        enum { ROWS = 10 };
        const UiA11yNode rows[ROWS] = {
            { .id = 500uLL, .x = 10.0f, .y = 36.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT },
            { .id = 501uLL, .x = 10.0f, .y = 72.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT },
            { .id = 502uLL, .x = 10.0f, .y = 108.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT },
            { .id = 503uLL, .x = 10.0f, .y = 144.0f, .w = 140.0f, .h = 28.0f, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT },
            { .id = 504uLL, .x = 10.0f, .y = 180.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT | UI_A11Y_FLAG_DISABLED },
            { .id = 505uLL, .x = 10.0f, .y = 216.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .pos_in_set = 2u, .role = UI_A11Y_ROLE_HEADING, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT },
            { .id = 506uLL, .x = 10.0f, .y = 252.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL },
            { .id = 507uLL, .x = 170.0f, .y = 180.0f, .w = 140.0f, .h = 60.0f, .role = UI_A11Y_ROLE_SCROLL_VIEW },
            { .id = 508uLL, .parent = 507uLL, .x = 0.0f, .y = -40.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT },
            { .id = 509uLL, .parent = 507uLL, .x = 0.0f, .y = 8.0f, .w = 140.0f, .h = 28.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT },
        };
        bool ok = blood_ui_a11y_update(h, rows, ROWS, NULL, 0u, words, 4u, 500uLL, 1u) != 0u;
        const UiImeCursor range = { .text_range = 1u };
        if (blood_ui_set_ime_cursor(h, &range, 1u) == 0u) ok = false;
        HostEvent evs[16];
        for (int i = 0; i < 8; i++) {
            if (blood_ui_poll(h, 0, evs, 16) == 0u) break;
        }

        // The menu has no Paste item, so opening it must not even query the pasteboard.
        UiPasteboardProbe *pb_probe = [[UiPasteboardProbe alloc] init];
        pb_probe.hasString = YES;
        g_test_context_pasteboard = pb_probe;
        g_test_captured_context_menu = nil;
        tl_test_context_menu_count = 0u;
        tl_test_capture_context_menu = true;

        const struct {
            const char *name;
            CGFloat x, y;
            bool ctrl_left, menu, copy, all;
            uint64_t focus;
        } clicks[] = {
            { "focused range", 50.0, 50.0, false, true, true, true, 0uLL },
            { "focused range ctrl-click", 50.0, 50.0, true, true, true, true, 0uLL },
            { "unfocused while another has a range", 50.0, 86.0, false, true, false, true, 501uLL },
            { "unfocused text", 50.0, 122.0, false, true, false, true, 502uLL },
            { "unfocused text ctrl-click", 50.0, 122.0, true, true, false, true, 502uLL },
            { "empty text", 50.0, 158.0, false, true, false, false, 503uLL },
            { "disabled text", 50.0, 194.0, false, false, false, false, 0uLL },
            { "selectable heading", 50.0, 230.0, false, true, false, true, 505uLL },
            { "ordinary label", 50.0, 266.0, false, false, false, false, 0uLL },
            { "scrolled out", 200.0, 154.0, false, false, false, false, 0uLL },
            { "inside viewport", 200.0, 202.0, false, true, false, true, 509uLL },
        };
        for (size_t c = 0; ok && c < sizeof(clicks) / sizeof(clicks[0]); c++) {
            uint32_t before = tl_test_context_menu_count;
            g_test_captured_context_menu = nil;
            uint64_t n = post_secondary_click(h, win, mv, clicks[c].x, clicks[c].y, clicks[c].ctrl_left, evs, 16);
            uint64_t focus = 0uLL;
            bool pressed = false;
            for (uint64_t i = 0; i < n; i++) {
                if (evs[i].kind == 4u || evs[i].kind == 5u) pressed = true;
                if (evs[i].kind == UI_EV_A11Y_ACTION && evs[i].mods == UI_A11Y_ACT_FOCUS) {
                    focus = (uint64_t)(uint32_t)evs[i].a | ((uint64_t)(uint32_t)evs[i].b << 32);
                }
            }
            NSMenu *m = g_test_captured_context_menu;
            NSMenuItem *copy = m ? find_menu_item_title(m, @"Copy") : nil;
            NSMenuItem *all = m ? find_menu_item_title(m, @"Select All") : nil;
            bool shape = clicks[c].menu
                ? (m && m.numberOfItems == 2 && copy && all && !m.allowsContextMenuPlugIns
                   && copy.enabled == clicks[c].copy && all.enabled == clicks[c].all)
                : m == nil;
            if (!shape || tl_test_context_menu_count - before != (clicks[c].menu ? 1u : 0u)
                || pressed == clicks[c].menu || focus != clicks[c].focus) {
                fprintf(stderr, "selectable_menu failed: %s menu=%d items=%d copy=%d all=%d pressed=%d focus=%llu\n",
                        clicks[c].name, m ? 1 : 0, m ? (int)m.numberOfItems : 0, copy.enabled, all.enabled,
                        pressed ? 1 : 0, (unsigned long long)focus);
                ok = false;
                break;
            }
            if (clicks[c].copy && !invoke_menu_item_and_expect_key(h, m, @"Copy", UI_MOD_CMD, 'c', 0)) ok = false;
            if (ok && clicks[c].all && !invoke_menu_item_and_expect_key(h, m, @"Select All", UI_MOD_CMD, 'a', 0)) ok = false;
        }

        // Without a range, the focused text can only be selected.
        const UiImeCursor caret = { 0 };
        if (ok && blood_ui_set_ime_cursor(h, &caret, 1u) == 0u) ok = false;
        if (ok) {
            g_test_captured_context_menu = nil;
            (void)post_secondary_click(h, win, mv, 50.0, 50.0, false, evs, 16);
            NSMenu *m = g_test_captured_context_menu;
            NSMenuItem *copy = m ? find_menu_item_title(m, @"Copy") : nil;
            NSMenuItem *all = m ? find_menu_item_title(m, @"Select All") : nil;
            if (!copy || !all || copy.enabled || !all.enabled) {
                fprintf(stderr, "selectable_menu failed: focused caret copy=%d all=%d\n", copy.enabled, all.enabled);
                ok = false;
            }
        }

        // A popover over the right half of 500 hides it there and serves its own selectable text,
        // whichever of the two comes first in the tree. The left half of 500 stays reachable.
        ClipRect popover = { .rect = { 80.0f, 36.0f, 120.0f, 60.0f } };
        if (ok && blood_ui_set_overlay_hits(h, &popover, 1u, 1u) == 0u) ok = false;
        const UiA11yNode base = rows[0];
        const UiA11yNode group = { .id = 600uLL, .x = 80.0f, .y = 36.0f, .w = 120.0f, .h = 60.0f, .role = UI_A11Y_ROLE_GROUP };
        const UiA11yNode text = { .id = 601uLL, .parent = 600uLL, .x = 20.0f, .y = 4.0f, .w = 90.0f, .h = 20.0f, .label_len = 4u, .role = UI_A11Y_ROLE_LABEL, .flags = UI_A11Y_FLAG_SELECTABLE_TEXT };
        const uint64_t all_ids[12] = { 500uLL, 501uLL, 502uLL, 503uLL, 504uLL, 505uLL, 506uLL, 507uLL, 508uLL, 509uLL, 600uLL, 601uLL };
        for (int order = 0; ok && order < 2; order++) {
            const UiA11yNode trees[2][3] = { { base, group, text }, { group, text, base } };
            (void)blood_ui_a11y_update(h, NULL, 0u, all_ids, 12u, NULL, 0u, 500uLL, 1u);
            if (blood_ui_a11y_update(h, trees[order], 3u, NULL, 0u, words, 4u, 500uLL, 1u) == 0u) {
                ok = false;
                break;
            }
            const struct { CGFloat x; bool menu; uint64_t focus; } at[3] = {
                { 40.0, true, 0uLL }, { 90.0, false, 0uLL }, { 130.0, true, 601uLL },
            };
            for (int k = 0; ok && k < 3; k++) {
                uint32_t before = tl_test_context_menu_count;
                uint64_t n = post_secondary_click(h, win, mv, at[k].x, 50.0, false, evs, 16);
                uint64_t focus = 0uLL;
                for (uint64_t i = 0; i < n; i++) {
                    if (evs[i].kind == UI_EV_A11Y_ACTION && evs[i].mods == UI_A11Y_ACT_FOCUS) {
                        focus = (uint64_t)(uint32_t)evs[i].a | ((uint64_t)(uint32_t)evs[i].b << 32);
                    }
                }
                if (tl_test_context_menu_count - before != (at[k].menu ? 1u : 0u) || focus != at[k].focus) {
                    fprintf(stderr, "selectable_menu failed: popover order=%d x=%.0f menus=%u focus=%llu\n",
                            order, at[k].x, tl_test_context_menu_count - before, (unsigned long long)focus);
                    ok = false;
                }
            }
        }

        if (pb_probe.availCalls != 0 || pb_probe.readCalls != 0) {
            fprintf(stderr, "selectable_menu failed: pasteboard queried avail=%d read=%d\n",
                    pb_probe.availCalls, pb_probe.readCalls);
            ok = false;
        }
        tl_test_capture_context_menu = false;
        g_test_captured_context_menu = nil;
        g_test_context_pasteboard = nil;
        [win orderOut:nil];
        if (!async_wake_clear_inbox(h)) ok = false;
        blood_ui_close(h);
        return ok;
    }
}

bool ui_shell_test_wheel_phase(void) {
    // (a) Exhaustive NSEventPhase / momentumPhase / precise / modifier packing parity.
    const NSEventPhase ns_phases[7] = {
        NSEventPhaseNone, NSEventPhaseMayBegin, NSEventPhaseBegan, NSEventPhaseChanged,
        NSEventPhaseStationary, NSEventPhaseEnded, NSEventPhaseCancelled,
    };
    const uint32_t wire_phases[7] = {
        UI_WHEEL_PHASE_NONE, UI_WHEEL_PHASE_MAY_BEGIN, UI_WHEEL_PHASE_BEGAN, UI_WHEEL_PHASE_CHANGED,
        UI_WHEEL_PHASE_STATIONARY, UI_WHEEL_PHASE_ENDED, UI_WHEEL_PHASE_CANCELLED,
    };
    for (int p_idx = 0; p_idx < 7; p_idx++) {
        for (int m_idx = 0; m_idx < 7; m_idx++) {
            uint32_t packed = pack_wheel_mods(NSEventModifierFlagShift, ns_phases[p_idx], ns_phases[m_idx], true);
            uint32_t want = UI_MOD_SHIFT
                | (wire_phases[p_idx] << UI_WHEEL_PHASE_SHIFT)
                | (wire_phases[m_idx] << UI_WHEEL_MOMENTUM_SHIFT)
                | UI_WHEEL_PRECISE;
            if (packed != want) {
                fprintf(stderr, "wheel_phase failed: pack mismatch p=%d m=%d got=0x%x want=0x%x\n",
                        p_idx, m_idx, packed, want);
                return false;
            }
        }
    }

    // (b) Phase transitions (MayBegin -> Began -> Changed -> Changed -> Ended -> momentum -> Cancelled)
    // are never coalesced away or dropped on zero deltas.
    static const char title[] = "WheelPhase";
    uint64_t h = blood_ui_open(64u, 64u, (const uint8_t *)title, sizeof(title) - 1u,
        UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
    if (!h) return false;
    const uint32_t seq_mods[9] = {
        (UI_WHEEL_PHASE_MAY_BEGIN << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_BEGAN << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_CHANGED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_CHANGED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_ENDED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_BEGAN << UI_WHEEL_MOMENTUM_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_CHANGED << UI_WHEEL_MOMENTUM_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_ENDED << UI_WHEEL_MOMENTUM_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_CANCELLED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
    };
    const int32_t seq_dy[9] = { 0, -16, -32, -48, 0, -24, -12, 0, 0 };
    bool ok = true;
    for (int i = 0; i < 9 && ok; i++) {
        ok = ok && blood_ui_post_event(h, 6u, seq_mods[i], 0, seq_dy[i]) == 1uLL;
    }
    HostEvent ev[16] = { 0 };
    uint64_t n = blood_ui_poll(h, 0, ev, 16);
    if (!ok || n != 9uLL) {
        fprintf(stderr, "wheel_phase failed: non-coalesced seq n=%llu\n", (unsigned long long)n);
        blood_ui_close(h);
        return false;
    }
    for (int i = 0; i < 9; i++) {
        if (ev[i].kind != 6u || ev[i].mods != seq_mods[i] || ev[i].b != seq_dy[i]) {
            fprintf(stderr, "wheel_phase failed: seq[%d] kind=%u mods=0x%x b=%d\n",
                    i, ev[i].kind, ev[i].mods, ev[i].b);
            blood_ui_close(h);
            return false;
        }
    }

    // (c) Saturated 256-slot inbox filled with Changed scroll events must NEVER drop terminal
    // Ended/Cancelled phases (direct or momentum) and must preserve Began over Changed on eviction.
    const uint32_t m_began = (UI_WHEEL_PHASE_BEGAN << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE;
    const uint32_t m_changed = (UI_WHEEL_PHASE_CHANGED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE;
    const uint32_t m_ended = (UI_WHEEL_PHASE_ENDED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE;
    const uint32_t m_cancelled = (UI_WHEEL_PHASE_CANCELLED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE;
    const uint32_t m_mom_ended = (UI_WHEEL_PHASE_ENDED << UI_WHEEL_MOMENTUM_SHIFT) | UI_WHEEL_PRECISE;
    const uint32_t m_mom_cancel = (UI_WHEEL_PHASE_CANCELLED << UI_WHEEL_MOMENTUM_SHIFT) | UI_WHEEL_PRECISE;

    ok = ok && blood_ui_post_event(h, 6u, m_began, 0, -16) == 1uLL;
    for (int i = 1; i < 255 && ok; i++) {
        ok = ok && blood_ui_post_event(h, 6u, m_changed, i, -16) == 1uLL;
    }
    // Ordinary Changed scroll while saturated is still droppable; terminal phases MUST succeed.
    if (ok && blood_ui_post_event(h, 6u, m_changed, 999, -16) != 0uLL) {
        fprintf(stderr, "wheel_phase failed: saturated Changed unexpectedly succeeded\n");
        ok = false;
    }
    if (ok && blood_ui_post_event(h, 6u, m_ended, 1001, 0) != 1uLL) {
        fprintf(stderr, "wheel_phase failed: saturated Ended was dropped\n");
        ok = false;
    }
    if (ok && blood_ui_post_event(h, 6u, m_cancelled, 1002, 0) != 1uLL) {
        fprintf(stderr, "wheel_phase failed: saturated Cancelled was dropped\n");
        ok = false;
    }
    if (ok && blood_ui_post_event(h, 6u, m_mom_ended, 1003, 0) != 1uLL) {
        fprintf(stderr, "wheel_phase failed: saturated momentum Ended was dropped\n");
        ok = false;
    }
    if (ok && blood_ui_post_event(h, 6u, m_mom_cancel, 1004, 0) != 1uLL) {
        fprintf(stderr, "wheel_phase failed: saturated momentum Cancelled was dropped\n");
        ok = false;
    }
    HostEvent full_ev[260] = { 0 };
    uint64_t fn = blood_ui_poll(h, 0, full_ev, 260);
    if (ok) {
        if (fn != 255uLL
            || full_ev[0].kind != 6u || full_ev[0].mods != m_began
            || full_ev[1].kind != 6u || full_ev[1].mods != m_changed || full_ev[1].a != 5
            || full_ev[251].mods != m_ended || full_ev[251].a != 1001
            || full_ev[252].mods != m_cancelled || full_ev[252].a != 1002
            || full_ev[253].mods != m_mom_ended || full_ev[253].a != 1003
            || full_ev[254].mods != m_mom_cancel || full_ev[254].a != 1004) {
            fprintf(stderr, "wheel_phase failed: saturated drain mismatch fn=%llu ev0=0x%x ev1.a=%d tail=0x%x\n",
                    (unsigned long long)fn, full_ev[0].mods, full_ev[1].a,
                    fn > 0uLL ? full_ev[fn - 1uLL].mods : 0u);
            ok = false;
        }
    }

    // (d) 255 EV_KEY / EV_MENU events must NEVER be evicted by incoming terminal EV_SCROLL.
    if (ok) {
        for (int i = 0; i < 255 && ok; i++) {
            uint64_t k = (i % 2 == 0) ? 7uLL : 9uLL;
            ok = ok && blood_ui_post_event(h, k, 0u, 3000 + i, i) == 1uLL;
        }
        if (ok && blood_ui_post_event(h, 6u, m_ended, 4001, 0) != 0uLL) {
            fprintf(stderr, "wheel_phase failed: terminal EV_SCROLL evicted EV_KEY/EV_MENU\n");
            ok = false;
        }
        if (ok && blood_ui_post_event(h, 6u, m_cancelled, 4002, 0) != 0uLL) {
            fprintf(stderr, "wheel_phase failed: Cancelled EV_SCROLL evicted EV_KEY/EV_MENU\n");
            ok = false;
        }
        uint64_t kn = blood_ui_poll(h, 0, full_ev, 260);
        if (ok && (kn != 255uLL || full_ev[0].kind != 7u || full_ev[0].a != 3000 || full_ev[254].a != 3254)) {
            fprintf(stderr, "wheel_phase failed: EV_KEY/EV_MENU drain altered kn=%llu\n", (unsigned long long)kn);
            ok = false;
        }
    }

    // (e) 255 distinct terminal EV_SCROLL events must NEVER starve EV_UP, UI_EV_KEY_UP,
    // UI_EV_COMMIT, or EV_QUIT (terminal scrolls are NOT Rank 0).
    if (ok) {
        const uint32_t term_cycle[4] = { m_ended, m_cancelled, m_mom_ended, m_mom_cancel };
        for (int i = 0; i < 255 && ok; i++) {
            ok = ok && blood_ui_post_event(h, 6u, term_cycle[i % 4], 5000 + i, 0) == 1uLL;
        }
        if (ok && blood_ui_post_event(h, 5u, 0u, 6001, 1) != 1uLL) {
            fprintf(stderr, "wheel_phase failed: 255 terminal scrolls starved EV_UP\n");
            ok = false;
        }
        if (ok && blood_ui_post_event(h, UI_EV_KEY_UP, 0u, 6002, 1) != 1uLL) {
            fprintf(stderr, "wheel_phase failed: 255 terminal scrolls starved UI_EV_KEY_UP\n");
            ok = false;
        }
        if (ok && blood_ui_post_event(h, UI_EV_COMMIT, 0u, 1, 65) != 1uLL) {
            fprintf(stderr, "wheel_phase failed: 255 terminal scrolls starved UI_EV_COMMIT\n");
            ok = false;
        }
        if (ok && blood_ui_post_event(h, 10u, 0u, 0, 0) != 1uLL) {
            fprintf(stderr, "wheel_phase failed: 255 terminal scrolls starved EV_QUIT\n");
            ok = false;
        }
        uint64_t tn = blood_ui_poll(h, 0, full_ev, 260);
        if (ok && (tn != 256uLL
            || full_ev[0].kind != 6u || full_ev[0].a != 5003
            || full_ev[252].kind != 5u || full_ev[252].a != 6001
            || full_ev[253].kind != UI_EV_KEY_UP || full_ev[253].a != 6002
            || full_ev[254].kind != UI_EV_COMMIT || full_ev[254].b != 65
            || full_ev[255].kind != 10u)) {
            fprintf(stderr, "wheel_phase failed: terminal-scroll eviction drain mismatch tn=%llu\n", (unsigned long long)tn);
            ok = false;
        }
    }

    // (f) EV_SCROLL(Began) is evicted strictly before EV_KEY when a never-drop event arrives.
    if (ok) {
        ok = ok && blood_ui_post_event(h, 7u, 0u, 7000, 0) == 1uLL;
        ok = ok && blood_ui_post_event(h, 6u, m_began, 7001, -16) == 1uLL;
        for (int i = 2; i < 255 && ok; i++) {
            ok = ok && blood_ui_post_event(h, 7u, 0u, 7000 + i, 0) == 1uLL;
        }
        if (ok && blood_ui_post_event(h, 5u, 0u, 7999, 1) != 1uLL) {
            fprintf(stderr, "wheel_phase failed: EV_UP failed over Began+Keys\n");
            ok = false;
        }
        uint64_t bn = blood_ui_poll(h, 0, full_ev, 260);
        if (ok && (bn != 255uLL
            || full_ev[0].kind != 7u || full_ev[0].a != 7000
            || full_ev[1].kind != 7u || full_ev[1].a != 7002
            || full_ev[254].kind != 5u || full_ev[254].a != 7999)) {
            fprintf(stderr, "wheel_phase failed: EV_KEY evicted before EV_SCROLL(Began) bn=%llu ev0.a=%d ev1.a=%d\n",
                    (unsigned long long)bn, full_ev[0].a, full_ev[1].a);
            ok = false;
        }
    }

    // (g) Consecutive identical terminal EV_SCROLL events merge cleanly at the tail.
    if (ok) {
        ok = ok && blood_ui_post_event(h, 6u, m_ended, -4, -8) == 1uLL;
        ok = ok && blood_ui_post_event(h, 6u, m_ended, -6, -12) == 1uLL;
        uint64_t mn = blood_ui_poll(h, 0, full_ev, 8);
        if (ok && (mn != 1uLL || full_ev[0].kind != 6u || full_ev[0].mods != m_ended
            || full_ev[0].a != -10 || full_ev[0].b != -20)) {
            fprintf(stderr, "wheel_phase failed: tail terminal scroll merge failed mn=%llu a=%d b=%d\n",
                    (unsigned long long)mn, full_ev[0].a, full_ev[0].b);
            ok = false;
        }
    }

    blood_ui_close(h);
    return ok;
}
#endif

uint64_t blood_ui_capabilities(void) { return UI_CAP_MAC_ALL; }
uint64_t blood_ui_now_ns(void) { return any_scripted_headless() ? 0uLL : mac_mono_ns(); }
