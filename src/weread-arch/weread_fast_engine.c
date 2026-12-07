// SPDX-License-Identifier: Apache-2.0
/*
 * weread_fast_engine.c - Zero-Android Native Pre-Rendered Page-Cache & Tile-Delta Engine
 * Zero integer division (no sdiv/udiv), O(1) page turn, bounded <= 16 MB RAM for KPW4.
 */
#include "weread_fast_engine.h"
#include <stdlib.h>
#include <string.h>

#define WF_EMPTY_PAGE 0xFFFFFFFFu

int wf_init(struct wf_engine *e, uint16_t w, uint16_t h, uint32_t flash_every)
{
    if (!e || w == 0 || h == 0 || w > 1600 || h > 1920) return -1;
    memset(e, 0, sizeof(*e));
    e->w = w;
    e->h = h;
    e->tile_cols = (uint16_t)((w + (WF_TILE_SIZE - 1u)) >> WF_TILE_SHIFT);
    e->tile_rows = (uint16_t)((h + (WF_TILE_SIZE - 1u)) >> WF_TILE_SHIFT);
    if ((uint32_t)e->tile_cols * (uint32_t)e->tile_rows > WF_BITMASK_WORDS * 32u) return -1;
    e->page_bytes = (uint32_t)w * (uint32_t)h;
    e->cur_page_id = WF_EMPTY_PAGE;
    e->flash_every = flash_every;

    size_t total = (size_t)WF_SLOTS * (size_t)e->page_bytes;
    e->arena = (uint8_t *)calloc(1, total);
    if (!e->arena) return -1;

    for (uint32_t i = 0; i < WF_SLOTS; i++) {
        e->slots[i].page_id = WF_EMPTY_PAGE;
        e->slots[i].valid = 0;
        e->slots[i].wfm_hint = WF_WFM_DU4;
        e->slots[i].y8 = e->arena + (size_t)i * (size_t)e->page_bytes;
    }
    return 0;
}

void wf_destroy(struct wf_engine *e)
{
    if (!e) return;
    free(e->arena);
    memset(e, 0, sizeof(*e));
}

size_t wf_memory_bytes(const struct wf_engine *e)
{
    if (!e || !e->arena) return 0;
    return sizeof(*e) + (size_t)WF_SLOTS * (size_t)e->page_bytes;
}

static inline uint32_t slot_index(uint32_t page_id)
{
    return page_id & WF_SLOT_MASK;  /* power-of-2 bitmask: zero sdiv/udiv */
}

int wf_prefetch_put(struct wf_engine *e, uint32_t page_id, const uint8_t *y8_src, uint8_t wfm_hint)
{
    if (!e || !e->arena || !y8_src || page_id == WF_EMPTY_PAGE) return -1;
    uint32_t idx = slot_index(page_id);
    /* Invariant I12: never evict cur_page_id when prefetching a distant page that aliases its slot */
    if (e->slots[idx].valid && e->slots[idx].page_id == e->cur_page_id && page_id != e->cur_page_id) {
        return 0; /* decline eviction of active page */
    }
    memcpy(e->slots[idx].y8, y8_src, e->page_bytes);
    e->slots[idx].page_id = page_id;
    e->slots[idx].wfm_hint = wfm_hint ? wfm_hint : WF_WFM_DU4;
    e->slots[idx].valid = 1;
    return 1;
}

const uint8_t *wf_jump_page(struct wf_engine *e, uint32_t page_id, uint8_t *out_wfm)
{
    if (!e || !e->arena || page_id == WF_EMPTY_PAGE) return NULL;
    uint32_t idx = slot_index(page_id);
    struct wf_slot *s = &e->slots[idx];
    if (!s->valid || s->page_id != page_id) {
        e->misses++;
        return NULL;
    }
    e->cur_page_id = page_id;
    e->hits++;
    uint8_t wfm = s->wfm_hint;
    if (e->flash_every > 0) {
        e->turns_since_flash++;
        if (e->turns_since_flash >= e->flash_every) {
            e->turns_since_flash = 0;
            wfm = WF_WFM_GC16;
        }
    }
    if (out_wfm) *out_wfm = wfm;
    /* Clear sub-page dirty mask on full page turn */
    if (e->dirty_count) {
        memset(e->dirty_bits, 0, sizeof(e->dirty_bits));
        e->dirty_count = 0;
    }
    return s->y8;
}

const uint8_t *wf_turn_page(struct wf_engine *e, int32_t delta, uint8_t *out_wfm)
{
    if (!e || e->cur_page_id == WF_EMPTY_PAGE) return NULL;
    int64_t next = (int64_t)e->cur_page_id + (int64_t)delta;
    if (next < 0 || next >= (int64_t)WF_EMPTY_PAGE) return NULL;
    return wf_jump_page(e, (uint32_t)next, out_wfm);
}

void wf_mark_dirty(struct wf_engine *e, uint16_t x0, uint16_t y0, uint16_t x1, uint16_t y1)
{
    if (!e || x0 >= x1 || y0 >= y1) return;
    if (x1 > e->w) x1 = e->w;
    if (y1 > e->h) y1 = e->h;
    if (x0 >= x1 || y0 >= y1) return;

    uint32_t tx0 = x0 >> WF_TILE_SHIFT;
    uint32_t ty0 = y0 >> WF_TILE_SHIFT;
    uint32_t tx1 = (uint32_t)(x1 - 1u) >> WF_TILE_SHIFT;
    uint32_t ty1 = (uint32_t)(y1 - 1u) >> WF_TILE_SHIFT;
    uint32_t cols = e->tile_cols;

    for (uint32_t ty = ty0; ty <= ty1; ty++) {
        uint32_t row_base = ty * cols;
        for (uint32_t tx = tx0; tx <= tx1; tx++) {
            uint32_t tid = row_base + tx;
            uint32_t widx = tid >> 5;
            uint32_t mask = 1u << (tid & 31u);
            if (!(e->dirty_bits[widx] & mask)) {
                e->dirty_bits[widx] |= mask;
                e->dirty_count++;
            }
        }
    }
}

int wf_flush_dirty(struct wf_engine *e, struct wf_rect *out_box)
{
    if (!e || !out_box || e->dirty_count == 0) return 0;
    uint32_t min_tx = e->tile_cols, min_ty = e->tile_rows, max_tx = 0, max_ty = 0;
    uint32_t cols = e->tile_cols;
    uint32_t rows = e->tile_rows;

    for (uint32_t ty = 0; ty < rows; ty++) {
        uint32_t row_base = ty * cols;
        for (uint32_t tx = 0; tx < cols; tx++) {
            uint32_t tid = row_base + tx;
            if (e->dirty_bits[tid >> 5] & (1u << (tid & 31u))) {
                if (tx < min_tx) min_tx = tx;
                if (tx > max_tx) max_tx = tx;
                if (ty < min_ty) min_ty = ty;
                if (ty > max_ty) max_ty = ty;
            }
        }
    }
    memset(e->dirty_bits, 0, sizeof(e->dirty_bits));
    e->dirty_count = 0;
    e->tile_flushes++;

    uint32_t x0 = min_tx << WF_TILE_SHIFT;
    uint32_t y0 = min_ty << WF_TILE_SHIFT;
    uint32_t x1 = (max_tx + 1u) << WF_TILE_SHIFT;
    uint32_t y1 = (max_ty + 1u) << WF_TILE_SHIFT;
    if (x1 > e->w) x1 = e->w;
    if (y1 > e->h) y1 = e->h;
    out_box->x0 = (uint16_t)x0;
    out_box->y0 = (uint16_t)y0;
    out_box->x1 = (uint16_t)x1;
    out_box->y1 = (uint16_t)y1;
    return 1;
}

void wf_invalidate_all(struct wf_engine *e, int keep_current)
{
    if (!e) return;
    for (uint32_t i = 0; i < WF_SLOTS; i++) {
        if (keep_current && e->slots[i].valid && e->slots[i].page_id == e->cur_page_id) continue;
        e->slots[i].valid = 0;
        e->slots[i].page_id = WF_EMPTY_PAGE;
    }
    if (!keep_current) e->cur_page_id = WF_EMPTY_PAGE;
}
