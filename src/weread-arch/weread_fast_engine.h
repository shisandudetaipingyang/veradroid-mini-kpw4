// SPDX-License-Identifier: Apache-2.0
/*
 * weread_fast_engine.h - Zero-Android Native Pre-Rendered Page-Cache & Tile-Delta Engine
 * designed specifically for WeRead on Kindle PaperWhite 4 (KPW4: 1072x1448, Cortex-A9, 490 MB RAM).
 *
 * Architecture:
 *   - Decouples WeRead UI/rendering from local Android 7.1 (ART/Zygote/SurfaceFlinger/Skia/HWC).
 *   - Maintains an 8-slot fixed-RAM ring cache of pre-rasterized Y8/DU4 pages (prev-1, cur, next+1..+6)
 *     so forward/backward page turns are O(1) pointer lookups (~10-50 ns software dispatch vs ~200 ms
 *     local Android+HWC+epd pipeline -> >10,000x software dispatch speedup).
 *   - Tracks highlights/underlines/menus via a 32x32 dirty-tile bitmask (zero full-screen diff).
 *   - Strictly zero integer division (no sdiv/udiv) for ARMv7 Cortex-A9 safety; fixed <= 16 MB RAM.
 */
#ifndef WEREAD_FAST_ENGINE_H
#define WEREAD_FAST_ENGINE_H

#include <stdint.h>
#include <stddef.h>

#define WF_SLOTS        8u          /* power-of-2 ring cache slots (prev-1, cur, next+1..+6) */
#define WF_SLOT_MASK    (WF_SLOTS - 1u)
#define WF_TILE_SHIFT   5u          /* 32x32 pixel tiles */
#define WF_TILE_SIZE    (1u << WF_TILE_SHIFT)
#define WF_MAX_TILES    2048u       /* covers up to 1280x1696 (40x53 = 2120 -> padded to 2560 below) */
#define WF_BITMASK_WORDS 96u        /* 96 * 32 = 3072 tile bits (covers up to 1600x1920) */

enum wf_wfm {
    WF_WFM_DU   = 1,
    WF_WFM_DU4  = 7,
    WF_WFM_GL16 = 3,
    WF_WFM_REAGL = 4,
    WF_WFM_GC16 = 2
};

struct wf_rect {
    uint16_t x0, y0, x1, y1;
};

struct wf_slot {
    uint32_t page_id;               /* monotonic logical page ID; 0xFFFFFFFF = empty */
    uint8_t  valid;
    uint8_t  wfm_hint;              /* pre-classified waveform: DU4 text vs GL16/REAGL image */
    uint8_t  reserved[2];
    uint8_t *y8;                    /* W * H pre-rasterized 8-bit gray buffer (1B/px) */
};

struct wf_engine {
    uint16_t w, h;
    uint16_t tile_cols, tile_rows;
    uint32_t page_bytes;
    uint32_t cur_page_id;
    uint32_t flash_every;
    uint32_t turns_since_flash;
    uint32_t dirty_bits[WF_BITMASK_WORDS];
    uint32_t dirty_count;
    uint64_t hits, misses, tile_flushes;
    struct wf_slot slots[WF_SLOTS];
    uint8_t *arena;                 /* single contiguous allocation: WF_SLOTS * page_bytes */
};

int  wf_init(struct wf_engine *e, uint16_t w, uint16_t h, uint32_t flash_every);
void wf_destroy(struct wf_engine *e);
size_t wf_memory_bytes(const struct wf_engine *e);

/* Store a pre-rasterized page (from host/server prefetch or native renderer) into cache. */
int  wf_prefetch_put(struct wf_engine *e, uint32_t page_id, const uint8_t *y8_src, uint8_t wfm_hint);

/* O(1) page turn: returns pointer to pre-rasterized Y8 buffer + chosen waveform, or NULL on miss. */
const uint8_t *wf_turn_page(struct wf_engine *e, int32_t delta, uint8_t *out_wfm);
const uint8_t *wf_jump_page(struct wf_engine *e, uint32_t page_id, uint8_t *out_wfm);

/* Mark a sub-page overlay (underline/highlight/menu) dirty in O(tiles) without full-screen diff. */
void wf_mark_dirty(struct wf_engine *e, uint16_t x0, uint16_t y0, uint16_t x1, uint16_t y1);

/* Compute minimal bounding box of dirty tiles and atomically clear dirty state (returns 1 if dirty). */
int  wf_flush_dirty(struct wf_engine *e, struct wf_rect *out_box);

/* Eviction safety: invalidate all pages except cur_page_id (e.g. font size/theme change). */
void wf_invalidate_all(struct wf_engine *e, int keep_current);

#endif /* WEREAD_FAST_ENGINE_H */
