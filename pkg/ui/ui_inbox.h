// Shared 256-slot desktop shell inbox eviction policy for macOS, Linux, and Windows:
// - EV_QUIT latches in quit_pending without evicting any queued event.
// - EV_UP, UI_EV_KEY_UP, UI_EV_COMMIT, and UI_EV_REOPEN make room when saturated by evicting the
//   oldest lowest-priority non-protected event (Rank 1 ephemeral/scroll: ephemeral first, then
//   EV_SCROLL Began, then EV_SCROLL Ended/Cancelled; Rank 2 ordinary discrete; Rank 3 stateful),
//   preserving exact FIFO order of survivors.
// - Incoming terminal EV_SCROLL boundaries (UI_WHEEL_PHASE_ENDED/CANCELLED on phase or
//   momentumPhase) merge identical consecutive entries at the tail and, when saturated, may only
//   evict ephemeral slots or EV_SCROLL(Began) — never discrete input (EV_KEY/EV_TEXT/EV_DOWN/
//   UI_EV_HOTKEY/UI_EV_A11Y_ACTION) or stateful input (EV_MENU/EV_BLUR/EV_FOCUS/EV_MODS).
// - Protected (Rank 0): EV_UP, UI_EV_KEY_UP, UI_EV_COMMIT, EV_QUIT, EV_RESIZE, UI_EV_REOPEN,
//   UI_EV_SELECT, UI_EV_PREEDIT with mods == 0 (a clear boundary paired with UI_EV_COMMIT) or
//   UI_PREEDIT_GUARDED (paired with UI_EV_SELECT), and every
//   unknown/custom event kind (fail-closed: never evicted, including one-shot FD watch wakes
//   such as ui.app.FD_WAKE_EVENT_KIND). No EV_SCROLL is ever Rank 0, so never-drop events can
//   always evict queued scroll events. If all cap - 1 slots are already protected,
//   ui_inbox_evict_one returns false without dropping any protected event (so
//   UiImeCommitQueue can never desync); EV_QUIT still latches via quit_pending.
#pragma once
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include "ui_host_abi.h"

#define UI_INBOX_EV_TICK   1u
#define UI_INBOX_EV_RESIZE 2u
#define UI_INBOX_EV_MOVE   3u
#define UI_INBOX_EV_DOWN   4u
#define UI_INBOX_EV_UP     5u
#define UI_INBOX_EV_SCROLL 6u
#define UI_INBOX_EV_KEY    7u
#define UI_INBOX_EV_TEXT   8u
#define UI_INBOX_EV_MENU   9u
#define UI_INBOX_EV_QUIT   10u

// Fine-grained eviction priorities (0 = protected, lower non-zero values evict first).
#define UI_INBOX_PRIO_PROTECTED       0u
#define UI_INBOX_PRIO_EPHEMERAL       10u
#define UI_INBOX_PRIO_SCROLL_BEGAN    15u
#define UI_INBOX_PRIO_SCROLL_TERMINAL 18u
#define UI_INBOX_PRIO_DISCRETE        20u
#define UI_INBOX_PRIO_STATEFUL        30u

// Events that may evict a droppable queued slot when the inbox is saturated.
// UI_INBOX_EV_QUIT latches in quit_pending without evicting; UI_INBOX_EV_UP,
// UI_EV_KEY_UP, UI_EV_COMMIT, and UI_EV_REOPEN evict a droppable queued slot when saturated.
static inline bool ui_inbox_is_never_drop(uint32_t kind) {
    switch (kind) {
        case UI_INBOX_EV_UP:
        case UI_EV_KEY_UP:
        case UI_EV_COMMIT:
        case UI_EV_REOPEN:
        case UI_EV_SELECT:
        case UI_INBOX_EV_QUIT:
            return true;
        default:
            return false;
    }
}

// True when an EV_SCROLL event marks the end or cancellation of a direct-touch or momentum
// scroll gesture.
static inline bool ui_inbox_is_scroll_terminal(HostEvent ev) {
    if (ev.kind != UI_INBOX_EV_SCROLL) return false;
    uint32_t phase = (ev.mods & UI_WHEEL_PHASE_MASK) >> UI_WHEEL_PHASE_SHIFT;
    uint32_t mom = (ev.mods & UI_WHEEL_MOMENTUM_MASK) >> UI_WHEEL_MOMENTUM_SHIFT;
    return phase == UI_WHEEL_PHASE_ENDED || phase == UI_WHEEL_PHASE_CANCELLED
        || mom == UI_WHEEL_PHASE_ENDED || mom == UI_WHEEL_PHASE_CANCELLED;
}

static inline int32_t ui_inbox_sat_add_i32(int32_t x, int32_t y) {
    int64_t sum = (int64_t)x + (int64_t)y;
    if (sum > INT32_MAX) return INT32_MAX;
    if (sum < INT32_MIN) return INT32_MIN;
    return (int32_t)sum;
}

// Merges consecutive identical terminal EV_SCROLL entries at the ring tail without ever merging
// across distinct phase or modifier transitions.
static inline bool ui_inbox_coalesce_scroll_terminal(HostEvent *prev, HostEvent ev) {
    if (!prev || !ui_inbox_is_scroll_terminal(ev) || !ui_inbox_is_scroll_terminal(*prev)) {
        return false;
    }
    if (prev->mods != ev.mods) return false;
    prev->a = ui_inbox_sat_add_i32(prev->a, ev.a);
    prev->b = ui_inbox_sat_add_i32(prev->b, ev.b);
    prev->t_ns = ev.t_ns;
    return true;
}

// Fine-grained eviction priority (0 = protected, 10..18 = ephemeral/scroll, 20 = discrete,
// 30 = stateful). No EV_SCROLL is ever protected (0), and every EV_SCROLL evicts strictly before
// discrete keys/buttons and stateful focus/menu events.
static inline uint32_t ui_inbox_evict_priority(HostEvent ev) {
    switch (ev.kind) {
        case UI_INBOX_EV_UP:
        case UI_EV_KEY_UP:
        case UI_EV_COMMIT:
        case UI_INBOX_EV_QUIT:
        case UI_INBOX_EV_RESIZE:
        case UI_EV_REOPEN:
        case UI_EV_SELECT:
            return UI_INBOX_PRIO_PROTECTED;
        case UI_EV_PREEDIT:
            return ((ev.mods & UI_PREEDIT_LEN_MASK) == 0u || (ev.mods & UI_PREEDIT_GUARDED) != 0u)
                ? UI_INBOX_PRIO_PROTECTED : UI_INBOX_PRIO_EPHEMERAL;
        case UI_INBOX_EV_TICK:
        case UI_INBOX_EV_MOVE:
            return UI_INBOX_PRIO_EPHEMERAL;
        case UI_INBOX_EV_SCROLL: {
            if (ui_inbox_is_scroll_terminal(ev)) return UI_INBOX_PRIO_SCROLL_TERMINAL;
            uint32_t phase = (ev.mods & UI_WHEEL_PHASE_MASK) >> UI_WHEEL_PHASE_SHIFT;
            uint32_t mom = (ev.mods & UI_WHEEL_MOMENTUM_MASK) >> UI_WHEEL_MOMENTUM_SHIFT;
            if (phase == UI_WHEEL_PHASE_BEGAN || mom == UI_WHEEL_PHASE_BEGAN) {
                return UI_INBOX_PRIO_SCROLL_BEGAN;
            }
            return UI_INBOX_PRIO_EPHEMERAL;
        }
        case UI_INBOX_EV_KEY:
        case UI_INBOX_EV_TEXT:
        case UI_INBOX_EV_DOWN:
        case UI_EV_HOTKEY:
        case UI_EV_A11Y_ACTION:
            return UI_INBOX_PRIO_DISCRETE;
        case UI_INBOX_EV_MENU:
        case UI_EV_BLUR:
        case UI_EV_FOCUS:
        case UI_EV_MODS:
            return UI_INBOX_PRIO_STATEFUL;
        default:
            return UI_INBOX_PRIO_PROTECTED;
    }
}

// Coarse eviction rank: 0 = protected (never evicted, fail-closed for unknown/custom kinds
// including one-shot FD watch wakes), 1 = ephemeral/scroll, 2 = ordinary discrete, 3 = stateful.
static inline uint32_t ui_inbox_evict_rank(HostEvent ev) {
    uint32_t prio = ui_inbox_evict_priority(ev);
    if (prio == UI_INBOX_PRIO_PROTECTED) return 0u;
    if (prio < UI_INBOX_PRIO_DISCRETE) return 1u;
    if (prio < UI_INBOX_PRIO_STATEFUL) return 2u;
    return 3u;
}

// Evicts one slot from a saturated ring [head, *tail_io) whose non-zero eviction priority is
// <= max_prio, choosing the oldest event with the lowest priority and shifting remaining entries
// left by one modulo cap to preserve exact FIFO order.
static inline bool ui_inbox_evict_one_up_to(
    HostEvent *ring, uint32_t cap, uint32_t head, uint32_t *tail_io, uint32_t max_prio
) {
    if (!ring || !tail_io || cap < 2u || head >= cap || *tail_io >= cap || head == *tail_io) return false;
    uint32_t tail_slot = *tail_io;
    uint32_t scan = head;
    uint32_t victim = cap;
    uint32_t best_prio = 0u;
    while (scan != tail_slot) {
        uint32_t prio = ui_inbox_evict_priority(ring[scan]);
        if (prio != UI_INBOX_PRIO_PROTECTED && prio <= max_prio && (best_prio == 0u || prio < best_prio)) {
            best_prio = prio;
            victim = scan;
            if (prio == UI_INBOX_PRIO_EPHEMERAL) break;
        }
        scan = (scan + 1u) % cap;
    }
    if (victim == cap) return false;
    uint32_t dst = victim;
    uint32_t src = (victim + 1u) % cap;
    while (src != tail_slot) {
        ring[dst] = ring[src];
        dst = src;
        src = (src + 1u) % cap;
    }
    *tail_io = tail_slot == 0u ? cap - 1u : tail_slot - 1u;
    return true;
}

// Evicts one slot from a saturated ring [head, *tail_io): the oldest event with the lowest
// non-zero priority (ephemeral < scroll Began < scroll terminal < discrete < stateful), then
// shifts the remaining entries left by one modulo cap to preserve exact FIFO order.
static inline bool ui_inbox_evict_one(HostEvent *ring, uint32_t cap, uint32_t head, uint32_t *tail_io) {
    return ui_inbox_evict_one_up_to(ring, cap, head, tail_io, UI_INBOX_PRIO_STATEFUL);
}

// Latches a quit request without touching the event ring, OR-ing mods so window-close (0u) never
// clears UI_QUIT_APP and keeping the greatest timestamp.
static inline void ui_inbox_latch_quit(
    bool *pending, uint32_t *pending_mods, uint64_t *pending_ns,
    uint32_t mods, uint64_t ts
) {
    if (!pending || !pending_mods || !pending_ns) return;
    if (!*pending) {
        *pending_mods = mods;
        *pending_ns = ts;
        *pending = true;
    } else {
        *pending_mods |= mods;
        if (ts > *pending_ns) *pending_ns = ts;
    }
}

// After draining the last queued slot, emits one latched EV_QUIT directly if the buffer has room.
static inline uint64_t ui_inbox_finish_drain_quit(
    bool *pending, uint32_t *pending_mods, uint64_t *pending_ns,
    uint32_t head, uint32_t tail,
    HostEvent *ev_buf, uint64_t written, uint64_t ev_cap
) {
    if (pending && pending_mods && pending_ns && *pending && ev_buf && written < ev_cap && head == tail) {
        ev_buf[written] = (HostEvent){
            .kind = UI_INBOX_EV_QUIT, .mods = *pending_mods, .t_ns = *pending_ns
        };
        *pending = false;
        *pending_mods = 0u;
        *pending_ns = 0uLL;
        return written + 1uLL;
    }
    return written;
}
