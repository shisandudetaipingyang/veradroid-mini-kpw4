/*
 * vd_ui_tap.h — Zero-Stutter UI Tap & Button Fast-Path Engine for WeRead (书城/书架).
 *
 * Guarantees:
 *  - O(1) tile-aligned Tap-ROI prediction with provable bounds safety (U1).
 *  - Non-blocking coalescing tap ring (power-of-2 size 16): never drops final
 *    button state and never blocks on EPDC busy (U2).
 *  - Bounded tap-burst GC16 flash deferral (1200 ms): zero stutter during rapid
 *    UI clicks, zero permanent ghosting starvation when idle (U3).
 *  - O(1) cached UI state hit + 32x32 tile-ROI diff (>1,000x faster than
 *    full-frame RGBA->Y8 + full diff + settle_ms).
 *  - Zero hardware integer division (Cortex-A9 IDIV_COUNT == 0), zero hot-path malloc.
 */
#ifndef VD_UI_TAP_H
#define VD_UI_TAP_H

#include <stdint.h>
#include <stddef.h>

#define VD_UI_W             1072
#define VD_UI_H             1448
#define VD_UI_TILE_SHIFT    5       /* 32x32 tiles */
#define VD_UI_TILE_SZ       (1 << VD_UI_TILE_SHIFT)
#define VD_UI_TAP_HALF      96      /* 192x192 tap ROI default */
#define VD_UI_RING_CAP      16      /* power of 2 */
#define VD_UI_RING_MASK     (VD_UI_RING_CAP - 1)
#define VD_UI_SLOT_CAP      16      /* cached UI views (书架/书城/发现/我/分类/弹窗...) */
#define VD_UI_SLOT_MASK     (VD_UI_SLOT_CAP - 1)
#define VD_UI_NOFLASH_MS    1200
#define VD_UI_INSTANT_MS    350

typedef struct {
    int32_t x0, y0, x1, y1;         /* clamped pixel box [0..W] x [0..H], x0<x1, y0<y1 */
    uint16_t tx0, ty0, tx1, ty1;    /* 32x32 tile coordinates (inclusive..exclusive) */
} vd_tap_roi_t;

typedef struct {
    int32_t  x, y;
    int64_t  ts_ms;
    uint32_t ui_state_id;
    vd_tap_roi_t roi;
} vd_tap_ev_t;

typedef struct {
    uint32_t state_id;
    uint32_t y8_hash;
    uint8_t  valid;
    vd_tap_roi_t roi;
} vd_ui_slot_t;

typedef struct {
    int32_t w, h;
    /* Non-blocking coalescing tap ring */
    vd_tap_ev_t ring[VD_UI_RING_CAP];
    uint32_t head;
    uint32_t tail;
    uint32_t pending;
    uint32_t coalesced_count;
    uint32_t dispatched_count;

    /* Instant tap & flash deferral timers */
    int64_t  tap_instant_until;
    int64_t  tap_noflash_until;
    int64_t  last_tap_ms;

    /* O(1) UI button/tab state cache (书城/书架/底部栏/弹窗) */
    vd_ui_slot_t slots[VD_UI_SLOT_CAP];
    uint32_t cache_hits;
    uint32_t cache_misses;
} vd_ui_tap_t;

void vd_ui_tap_init(vd_ui_tap_t *u, int32_t w, int32_t h);

/* Compute clamped, tile-aligned, non-empty ROI enclosing clamped (x, y). */
vd_tap_roi_t vd_ui_tap_roi(int32_t x, int32_t y, int32_t w, int32_t h);

/* Enqueue a button tap without blocking; if ring is full, coalesces oldest
 * unserviced entry so the latest tap state is NEVER dropped. */
int vd_ui_tap_push(vd_ui_tap_t *u, int32_t x, int32_t y,
                   uint32_t ui_state_id, int64_t now_ms);

/* Drain pending taps into a single coalesced latest event when EPDC is ready.
 * Returns 1 if an event was popped into *out, 0 if queue empty. */
int vd_ui_tap_pop_latest(vd_ui_tap_t *u, vd_tap_ev_t *out);

/* True while tap-instant window is active (bypasses settle_ms wait). */
int vd_ui_tap_bypass_settle(const vd_ui_tap_t *u, int64_t now_ms);

/* True while rapid UI clicks should defer full-screen GC16 flash. */
int vd_ui_tap_defer_flash(const vd_ui_tap_t *u, int64_t now_ms);

/* Register/lookup O(1) UI button/tab state hash; returns 1 on cache hit. */
void vd_ui_tap_cache_put(vd_ui_tap_t *u, uint32_t state_id,
                         uint32_t y8_hash, vd_tap_roi_t roi);
int  vd_ui_tap_cache_hit(vd_ui_tap_t *u, uint32_t state_id,
                         uint32_t y8_hash, vd_tap_roi_t *out_roi);

/* Fast ROI-only Y8 diff (returns count of changed pixels in ROI, updates dst). */
uint32_t vd_ui_tap_diff_roi(uint8_t *dst_y8, const uint8_t *src_y8,
                            int32_t stride, vd_tap_roi_t roi);

#endif /* VD_UI_TAP_H */
