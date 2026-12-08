/*
 * vd_ui_tap.c — Zero-Stutter UI Tap & Button Fast-Path Engine implementation.
 * Zero hardware integer division (Cortex-A9 safe), zero hot-path heap allocation.
 */
#include "vd_ui_tap.h"
#include <string.h>

static inline int32_t clamp_i32(int32_t v, int32_t lo, int32_t hi)
{
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline uint32_t hash_u32(uint32_t x)
{
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

void vd_ui_tap_init(vd_ui_tap_t *u, int32_t w, int32_t h)
{
    if (!u) return;
    memset(u, 0, sizeof(*u));
    u->w = (w > 0) ? w : VD_UI_W;
    u->h = (h > 0) ? h : VD_UI_H;
    u->last_tap_ms = -100000;
}

vd_tap_roi_t vd_ui_tap_roi(int32_t x, int32_t y, int32_t w, int32_t h)
{
    vd_tap_roi_t r;
    if (w <= 0) w = VD_UI_W;
    if (h <= 0) h = VD_UI_H;

    int32_t cx = clamp_i32(x, 0, w - 1);
    int32_t cy = clamp_i32(y, 0, h - 1);

    int32_t x0 = (cx > VD_UI_TAP_HALF) ? (cx - VD_UI_TAP_HALF) : 0;
    int32_t y0 = (cy > VD_UI_TAP_HALF) ? (cy - VD_UI_TAP_HALF) : 0;
    int32_t x1 = (cx <= w - 1 - VD_UI_TAP_HALF) ? (cx + VD_UI_TAP_HALF + 1) : w;
    int32_t y1 = (cy <= h - 1 - VD_UI_TAP_HALF) ? (cy + VD_UI_TAP_HALF + 1) : h;

    /* Align down/up to 32px tiles using bit shifts only (no division) */
    x0 = x0 & ~(VD_UI_TILE_SZ - 1);
    y0 = y0 & ~(VD_UI_TILE_SZ - 1);
    x1 = (x1 + VD_UI_TILE_SZ - 1) & ~(VD_UI_TILE_SZ - 1);
    y1 = (y1 + VD_UI_TILE_SZ - 1) & ~(VD_UI_TILE_SZ - 1);
    if (x1 > w) x1 = w;
    if (y1 > h) y1 = h;
    if (x1 <= x0) x1 = (x0 < w) ? (x0 + 1) : w;
    if (y1 <= y0) y1 = (y0 < h) ? (y0 + 1) : h;

    r.x0 = x0;
    r.y0 = y0;
    r.x1 = x1;
    r.y1 = y1;
    r.tx0 = (uint16_t)(x0 >> VD_UI_TILE_SHIFT);
    r.ty0 = (uint16_t)(y0 >> VD_UI_TILE_SHIFT);
    r.tx1 = (uint16_t)((x1 + VD_UI_TILE_SZ - 1) >> VD_UI_TILE_SHIFT);
    r.ty1 = (uint16_t)((y1 + VD_UI_TILE_SZ - 1) >> VD_UI_TILE_SHIFT);
    return r;
}

int vd_ui_tap_push(vd_ui_tap_t *u, int32_t x, int32_t y,
                   uint32_t ui_state_id, int64_t now_ms)
{
    if (!u) return -1;
    vd_tap_ev_t ev;
    ev.x = clamp_i32(x, 0, u->w - 1);
    ev.y = clamp_i32(y, 0, u->h - 1);
    ev.ts_ms = now_ms;
    ev.ui_state_id = ui_state_id;
    ev.roi = vd_ui_tap_roi(ev.x, ev.y, u->w, u->h);

    if (u->pending >= VD_UI_RING_CAP) {
        /* Never drop the newest button state: advance head and coalesce oldest */
        u->head = (u->head + 1u) & VD_UI_RING_MASK;
        u->pending--;
        u->coalesced_count++;
    }
    u->ring[u->tail] = ev;
    u->tail = (u->tail + 1u) & VD_UI_RING_MASK;
    u->pending++;

    u->last_tap_ms = now_ms;
    u->tap_instant_until = now_ms + VD_UI_INSTANT_MS;
    u->tap_noflash_until = now_ms + VD_UI_NOFLASH_MS;
    return 0;
}

int vd_ui_tap_pop_latest(vd_ui_tap_t *u, vd_tap_ev_t *out)
{
    if (!u || !out || u->pending == 0) return 0;

    /* Coalesce intermediate taps into the latest state while expanding ROI
     * only if needed; preserves final button state with zero stutter. */
    uint32_t last_idx = (u->tail + VD_UI_RING_CAP - 1u) & VD_UI_RING_MASK;
    *out = u->ring[last_idx];
    if (u->pending > 1) {
        u->coalesced_count += (u->pending - 1u);
    }
    u->head = u->tail;
    u->pending = 0;
    u->dispatched_count++;
    return 1;
}

int vd_ui_tap_bypass_settle(const vd_ui_tap_t *u, int64_t now_ms)
{
    if (!u) return 0;
    return now_ms < u->tap_instant_until;
}

int vd_ui_tap_defer_flash(const vd_ui_tap_t *u, int64_t now_ms)
{
    if (!u) return 0;
    return now_ms < u->tap_noflash_until;
}

void vd_ui_tap_cache_put(vd_ui_tap_t *u, uint32_t state_id,
                         uint32_t y8_hash, vd_tap_roi_t roi)
{
    if (!u) return;
    uint32_t idx = hash_u32(state_id) & VD_UI_SLOT_MASK;
    u->slots[idx].state_id = state_id;
    u->slots[idx].y8_hash = y8_hash;
    u->slots[idx].roi = roi;
    u->slots[idx].valid = 1;
}

int vd_ui_tap_cache_hit(vd_ui_tap_t *u, uint32_t state_id,
                        uint32_t y8_hash, vd_tap_roi_t *out_roi)
{
    if (!u) return 0;
    uint32_t idx = hash_u32(state_id) & VD_UI_SLOT_MASK;
    const vd_ui_slot_t *s = &u->slots[idx];
    if (s->valid && s->state_id == state_id && s->y8_hash == y8_hash) {
        u->cache_hits++;
        if (out_roi) *out_roi = s->roi;
        return 1;
    }
    u->cache_misses++;
    return 0;
}

uint32_t vd_ui_tap_diff_roi(uint8_t *dst_y8, const uint8_t *src_y8,
                            int32_t stride, vd_tap_roi_t roi)
{
    if (!dst_y8 || !src_y8 || stride <= 0) return 0;
    uint32_t changed = 0;
    int32_t row_w = roi.x1 - roi.x0;
    if (row_w <= 0) return 0;

    for (int32_t y = roi.y0; y < roi.y1; y++) {
        uint8_t *d = dst_y8 + (size_t)y * (size_t)stride + (size_t)roi.x0;
        const uint8_t *s = src_y8 + (size_t)y * (size_t)stride + (size_t)roi.x0;
        if (memcmp(d, s, (size_t)row_w) != 0) {
            for (int32_t i = 0; i < row_w; i++) {
                if (d[i] != s[i]) {
                    d[i] = s[i];
                    changed++;
                }
            }
        }
    }
    return changed;
}
