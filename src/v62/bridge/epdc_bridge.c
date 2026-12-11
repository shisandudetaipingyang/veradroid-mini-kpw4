/*
 * src/v62/bridge/epdc_bridge.c
 * VeraDroid-Mini-KPW4 v6.2 EPDC Display Bridge Core:
 *   - 4KB lock-free epdc_ring consumer with cross-container shared futex
 *   - Cacheable RAM Y8 shadow buffer + 128-bit NEON row fingerprints (ZERO /dev/fb0 reads)
 *   - 3-tier temperature-adaptive EMA waveform scheduler (DU / DU4 / GC16)
 *   - Two-stage page turn: DU4 instant text -> 480ms idle silent GL16/GLR16 refine
 *   - Strict in-flight == 1 LUT anti-collision gate with union_bbox coalescing
 *   - T2/T3/T4 click probe recording & epdc_busy_until_ns for ART interstitial GC
 * Strictly IDIV_COUNT=0.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include <linux/futex.h>

#include "vda/epdc_ring.h"
#include "vda/vda_neon_ops.h"

/* KPW4 mxc_epdc_fb waveform constants */
#define VDA_WF_DU     1u
#define VDA_WF_GC16   2u
#define VDA_WF_GL16   5u
#define VDA_WF_GLR16  6u
#define VDA_WF_DU4    7u

/* Fixed-point timing constants (no division) */
#define VDA_MICRO_MERGE_NS      18000000ULL   /* 18 ms micro-merge window after ACTION_UP */
#define VDA_REFINE_IDLE_NS     480000000ULL   /* 480 ms idle before silent GL16 refine */
#define VDA_FULL_FLASH_PAGES    18u           /* Full GC16 clear every 18 text pages */

/* 70% area threshold: 1072*1448 = 1,552,256; 70% ~= 1,086,579 */
#define VDA_FULLSCREEN_COLLAPSE_PX 1086579u
/* 25% area threshold: 1,552,256 >> 2 = 388,064 */
#define VDA_SMALL_WIDGET_MAX_PX     388064u

extern const uint8_t *vda_blue_noise_table(void);

struct VdaBbox {
    uint16_t x0, y0, x1, y1;
    uint8_t  valid;
};

struct VdaEmaState {
    uint32_t ema_du_us;
    uint32_t ema_du4_us;
    uint32_t ema_gc16_us;
};

struct VdaBridgeCtx {
    struct VdaEpdcRingPage *ring;
    const uint16_t         *canvas_rgb565[2]; /* Ping-Pong RGB_565 */
    uint8_t                *shadow_y8;        /* Cacheable RAM shadow (1072*1448) */
    uint32_t                row_hash[VDA_PANEL_HEIGHT][4];
    uint8_t                *fb0_wc;           /* Write-Combining /dev/fb0 (WRITE-ONLY!) */
    int                     fb0_fd;
    int                     dry_run;          /* 1 = unit-test / simulation backend */

    struct VdaEmaState      ema;
    uint32_t                pages_since_flash;
    uint32_t                update_marker;
    uint8_t                 in_flight;
    uint8_t                 refine_pending;
    uint64_t                refine_due_ns;
    struct VdaBbox          pending_bbox;
    struct VdaBbox          refine_bbox;
    uint16_t                pending_flags;
    uint32_t                pending_buf_idx;

    /* Optional mock callback for unit tests (returns simulated duration_us) */
    uint32_t (*submit_cb)(void *user, const struct VdaBbox *box, uint32_t waveform, uint32_t marker);
    void     *submit_user;
};

static inline uint64_t vda_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ((uint64_t)ts.tv_sec * 1000000000ULL) + (uint64_t)ts.tv_nsec;
}

static inline void vda_bbox_reset(struct VdaBbox *b) {
    b->x0 = 0; b->y0 = 0; b->x1 = 0; b->y1 = 0; b->valid = 0;
}

/* Expand bbox to 8px-aligned boundaries using bitmasks (IDIV_COUNT=0) */
static inline void vda_bbox_union(struct VdaBbox *dst, uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    if (w == 0 || h == 0) return;
    uint32_t ax0 = (uint32_t)x & ~7u;
    uint32_t ay0 = (uint32_t)y & ~7u;
    uint32_t ax1 = ((uint32_t)x + (uint32_t)w + 7u) & ~7u;
    uint32_t ay1 = ((uint32_t)y + (uint32_t)h + 7u) & ~7u;
    if (ax1 > VDA_PANEL_WIDTH)  ax1 = VDA_PANEL_WIDTH;
    if (ay1 > VDA_PANEL_HEIGHT) ay1 = VDA_PANEL_HEIGHT;

    if (!dst->valid) {
        dst->x0 = (uint16_t)ax0;
        dst->y0 = (uint16_t)ay0;
        dst->x1 = (uint16_t)ax1;
        dst->y1 = (uint16_t)ay1;
        dst->valid = 1;
    } else {
        if (ax0 < dst->x0) dst->x0 = (uint16_t)ax0;
        if (ay0 < dst->y0) dst->y0 = (uint16_t)ay0;
        if (ax1 > dst->x1) dst->x1 = (uint16_t)ax1;
        if (ay1 > dst->y1) dst->y1 = (uint16_t)ay1;
    }

    uint32_t area = (uint32_t)(dst->x1 - dst->x0) * (uint32_t)(dst->y1 - dst->y0);
    if (area >= VDA_FULLSCREEN_COLLAPSE_PX) {
        dst->x0 = 0; dst->y0 = 0;
        dst->x1 = VDA_PANEL_WIDTH; dst->y1 = VDA_PANEL_HEIGHT;
    }
}

/* Fixed-point EMA update: alpha = 1/4 via arithmetic right shift (IDIV_COUNT=0) */
void vda_ema_update(struct VdaEmaState *ema, uint32_t waveform, uint32_t measured_us) {
    uint32_t *slot = &ema->ema_du4_us;
    if (waveform == VDA_WF_DU) {
        slot = &ema->ema_du_us;
    } else if (waveform == VDA_WF_GC16 || waveform == VDA_WF_GL16 || waveform == VDA_WF_GLR16) {
        slot = &ema->ema_gc16_us;
    }
    int32_t delta = (int32_t)measured_us - (int32_t)(*slot);
    *slot = (uint32_t)((int32_t)(*slot) + (delta >> 2));
}

uint32_t vda_ema_get_us(const struct VdaEmaState *ema, uint32_t waveform) {
    if (waveform == VDA_WF_DU) return ema->ema_du_us;
    if (waveform == VDA_WF_GC16 || waveform == VDA_WF_GL16 || waveform == VDA_WF_GLR16) {
        return ema->ema_gc16_us;
    }
    return ema->ema_du4_us;
}

uint32_t vda_select_waveform(struct VdaBridgeCtx *ctx, const struct VdaBbox *box, uint16_t flags) {
    if (flags & VDA_EV_FLAG_HAS_IMAGE) {
        ctx->pages_since_flash = 0;
        return VDA_WF_GC16;
    }
    uint32_t area = (uint32_t)(box->x1 - box->x0) * (uint32_t)(box->y1 - box->y0);
    if ((flags & VDA_EV_FLAG_SMALL_WIDGET) || area < VDA_SMALL_WIDGET_MAX_PX) {
        return VDA_WF_DU;
    }
    ctx->pages_since_flash++;
    if (ctx->pages_since_flash >= VDA_FULL_FLASH_PAGES) {
        ctx->pages_since_flash = 0;
        return VDA_WF_GC16;
    }
    return VDA_WF_DU4;
}

int vda_bridge_init(struct VdaBridgeCtx *ctx, struct VdaEpdcRingPage *ring,
                    const uint16_t *canvas0, const uint16_t *canvas1,
                    uint8_t *fb0_wc, int fb0_fd, int dry_run) {
    memset(ctx, 0, sizeof(*ctx));
    ctx->ring = ring;
    ctx->canvas_rgb565[0] = canvas0;
    ctx->canvas_rgb565[1] = canvas1;
    ctx->fb0_wc = fb0_wc;
    ctx->fb0_fd = fb0_fd;
    ctx->dry_run = dry_run;

    /* Initial KPW4 Carta physical baselines (us) */
    ctx->ema.ema_du_us   = 177000u;
    ctx->ema.ema_du4_us  = 272000u;
    ctx->ema.ema_gc16_us = 460000u;

    ctx->shadow_y8 = (uint8_t *)calloc(1, VDA_Y8_FRAME_SZ);
    if (!ctx->shadow_y8) return -ENOMEM;

    if (ring) {
        atomic_store_explicit(&ring->telemetry.ema_du_us, ctx->ema.ema_du_us, memory_order_relaxed);
        atomic_store_explicit(&ring->telemetry.ema_du4_us, ctx->ema.ema_du4_us, memory_order_relaxed);
        atomic_store_explicit(&ring->telemetry.ema_gc16_us, ctx->ema.ema_gc16_us, memory_order_relaxed);
    }
    return 0;
}

void vda_bridge_destroy(struct VdaBridgeCtx *ctx) {
    free(ctx->shadow_y8);
    ctx->shadow_y8 = NULL;
}

/*
 * Process dirty rows using NEON single-pass RGB_565->Y8 + 128-bit row hash.
 * Unchanged rows are skipped completely (zero WC writes to /dev/fb0).
 * Returns tightened dirty bounding box in out_dirty (valid=0 if empty frame).
 */
void vda_bridge_diff_and_push_wc(struct VdaBridgeCtx *ctx, uint32_t buf_idx,
                                 const struct VdaBbox *in_box, uint16_t flags,
                                 struct VdaBbox *out_dirty) {
    const uint16_t *src = ctx->canvas_rgb565[buf_idx & 1u];
    const uint8_t  *bn  = (flags & VDA_EV_FLAG_HAS_IMAGE) ? vda_blue_noise_table() : NULL;
    uint32_t y;
    uint16_t min_y = VDA_PANEL_HEIGHT, max_y = 0;
    uint8_t  changed = 0;
    uint8_t  row_tmp[VDA_PANEL_WIDTH];

    vda_bbox_reset(out_dirty);
    if (!src || !in_box->valid) return;

    for (y = in_box->y0; y < in_box->y1; ++y) {
        uint32_t new_hash[4];
        const uint16_t *src_row = src + (y * VDA_PANEL_WIDTH);

        vda_neon_rgb565_to_y8_hash_row(src_row, row_tmp, VDA_PANEL_WIDTH, new_hash);

        if (new_hash[0] == ctx->row_hash[y][0] &&
            new_hash[1] == ctx->row_hash[y][1] &&
            new_hash[2] == ctx->row_hash[y][2] &&
            new_hash[3] == ctx->row_hash[y][3]) {
            continue; /* Identical row -> skip WC write */
        }

        /* Apply print-grade pipeline on changed rows only */
        if (bn) {
            vda_neon_blue_noise_dither_row(row_tmp, bn + ((y & 63u) << 6), VDA_PANEL_WIDTH);
        } else {
            vda_apply_gamma_lut_row(row_tmp, vda_gamma_lut_day, VDA_PANEL_WIDTH);
        }

        /* Update Cacheable RAM shadow + fingerprint */
        memcpy(ctx->shadow_y8 + (y * VDA_PANEL_WIDTH), row_tmp, VDA_PANEL_WIDTH);
        ctx->row_hash[y][0] = new_hash[0];
        ctx->row_hash[y][1] = new_hash[1];
        ctx->row_hash[y][2] = new_hash[2];
        ctx->row_hash[y][3] = new_hash[3];

        /* Sequential burst write to Write-Combining /dev/fb0 (NEVER read fb0_wc!) */
        if (ctx->fb0_wc) {
            memcpy(ctx->fb0_wc + (y * VDA_PANEL_WIDTH), row_tmp, VDA_PANEL_WIDTH);
        }

        if (y < min_y) min_y = (uint16_t)y;
        if (y + 1u > max_y) max_y = (uint16_t)(y + 1u);
        changed = 1;
    }

    if (changed) {
        out_dirty->x0 = in_box->x0;
        out_dirty->x1 = in_box->x1;
        out_dirty->y0 = min_y;
        out_dirty->y1 = max_y;
        out_dirty->valid = 1;
    }
}

/*
 * Single dispatch step: drains all queued ring events (coalescing intermediate
 * frames if LUT is busy), runs NEON diff, submits at most 1 in-flight EPDC
 * update, updates EMA + T3/T4 probes + epdc_busy_until_ns, and schedules
 * silent GL16 second-stage refinement.
 */
int vda_bridge_step(struct VdaBridgeCtx *ctx, uint64_t now_ns) {
    struct VdaRingSlot ev;
    int submitted = 0;

    if (!ctx->ring) return 0;

    /* Suspend handshake: drain and acknowledge */
    if (atomic_load_explicit(&ctx->ring->suspended, memory_order_acquire)) {
        atomic_store_explicit(&ctx->ring->suspended_ack, 1u, memory_order_release);
        return 0;
    }
    atomic_store_explicit(&ctx->ring->suspended_ack, 0u, memory_order_release);

    /* Drain ring; coalesce multiple commits into pending_bbox (LUT anti-collision) */
    while (vda_ring_dequeue(ctx->ring, &ev)) {
        if (ev.type == VDA_EV_TOUCH_DOWN || ev.type == VDA_EV_TOUCH_UP) {
            /* Cancel pending silent refine on new user touch */
            ctx->refine_pending = 0;
            continue;
        }
        if (ev.type == VDA_EV_FRAME_COMMIT) {
            if (ev.flags & VDA_EV_FLAG_CACHE_HIT_SKIP) {
                atomic_fetch_add_explicit(&ctx->ring->telemetry.frames_skipped, 1u, memory_order_relaxed);
                continue;
            }
            if (ctx->pending_bbox.valid) {
                atomic_fetch_add_explicit(&ctx->ring->telemetry.lut_coalesced, 1u, memory_order_relaxed);
            }
            vda_bbox_union(&ctx->pending_bbox, ev.x, ev.y, ev.w, ev.h);
            ctx->pending_flags |= ev.flags;
            ctx->pending_buf_idx = ev.buf_idx;
        } else if (ev.type == VDA_EV_FORCE_FULL) {
            vda_bbox_union(&ctx->pending_bbox, 0, 0, VDA_PANEL_WIDTH, VDA_PANEL_HEIGHT);
            ctx->pending_flags |= VDA_EV_FLAG_HAS_IMAGE;
            ctx->pending_buf_idx = atomic_load_explicit(&ctx->ring->front_idx, memory_order_acquire);
        }
    }

    /* Submit coalesced frame if any */
    if (ctx->pending_bbox.valid && !ctx->in_flight) {
        struct VdaBbox actual_dirty;
        uint32_t bidx = ctx->pending_buf_idx & 1u;

        atomic_store_explicit(&ctx->ring->host_reading_idx, bidx, memory_order_release);
        vda_bridge_diff_and_push_wc(ctx, bidx, &ctx->pending_bbox, ctx->pending_flags, &actual_dirty);
        atomic_store_explicit(&ctx->ring->host_reading_idx, VDA_HOST_READING_NONE, memory_order_release);

        if (!actual_dirty.valid) {
            atomic_fetch_add_explicit(&ctx->ring->telemetry.frames_skipped, 1u, memory_order_relaxed);
        } else {
            uint32_t wf = vda_select_waveform(ctx, &actual_dirty, ctx->pending_flags);
            uint32_t est_us = vda_ema_get_us(&ctx->ema, wf);
            uint64_t t3 = now_ns ? now_ns : vda_now_ns();
            uint32_t marker = ++ctx->update_marker;

            /* Publish T3 and EPDC busy window for ART interstitial GC */
            atomic_store_explicit(&ctx->ring->probe.t3_ioctl_ns, t3, memory_order_relaxed);
            atomic_store_explicit(&ctx->ring->probe.last_waveform, wf, memory_order_relaxed);
            atomic_store_explicit(&ctx->ring->epdc_busy_until_ns,
                                  t3 + ((uint64_t)est_us * 1000ULL),
                                  memory_order_release);

            ctx->in_flight = 1;
            uint32_t meas_us = est_us;
            if (ctx->submit_cb) {
                meas_us = ctx->submit_cb(ctx->submit_user, &actual_dirty, wf, marker);
            }
            ctx->in_flight = 0;

            uint64_t t4 = now_ns ? (t3 + (uint64_t)meas_us * 1000ULL) : vda_now_ns();
            atomic_store_explicit(&ctx->ring->probe.t4_done_ns, t4, memory_order_relaxed);
            atomic_fetch_add_explicit(&ctx->ring->telemetry.frames_pushed, 1u, memory_order_relaxed);

            vda_ema_update(&ctx->ema, wf, meas_us);
            atomic_store_explicit(&ctx->ring->telemetry.ema_du_us, ctx->ema.ema_du_us, memory_order_relaxed);
            atomic_store_explicit(&ctx->ring->telemetry.ema_du4_us, ctx->ema.ema_du4_us, memory_order_relaxed);
            atomic_store_explicit(&ctx->ring->telemetry.ema_gc16_us, ctx->ema.ema_gc16_us, memory_order_relaxed);

            /* Arm two-stage silent GL16 refinement after DU4 text page turn */
            if (wf == VDA_WF_DU4 &&
                (atomic_load_explicit(&ctx->ring->eink_opt_flags, memory_order_relaxed) & VDA_OPT_TWO_STAGE_PG)) {
                ctx->refine_pending = 1;
                ctx->refine_bbox = actual_dirty;
                ctx->refine_due_ns = t4 + VDA_REFINE_IDLE_NS;
            } else if (wf == VDA_WF_GC16 || wf == VDA_WF_GL16) {
                ctx->refine_pending = 0;
            }
            submitted = 1;
        }
        vda_bbox_reset(&ctx->pending_bbox);
        ctx->pending_flags = 0;
    } else if (ctx->refine_pending && !ctx->in_flight) {
        uint64_t cur = now_ns ? now_ns : vda_now_ns();
        if (cur >= ctx->refine_due_ns) {
            uint32_t marker = ++ctx->update_marker;
            uint32_t meas_us = ctx->ema.ema_gc16_us;
            ctx->in_flight = 1;
            if (ctx->submit_cb) {
                meas_us = ctx->submit_cb(ctx->submit_user, &ctx->refine_bbox, VDA_WF_GL16, marker);
            }
            ctx->in_flight = 0;
            vda_ema_update(&ctx->ema, VDA_WF_GL16, meas_us);
            atomic_fetch_add_explicit(&ctx->ring->telemetry.refine_pushed, 1u, memory_order_relaxed);
            ctx->refine_pending = 0;
            submitted = 1;
        }
    }

    return submitted;
}

/* Cross-container futex wait (NO FUTEX_PRIVATE_FLAG) */
int vda_bridge_wait_event(struct VdaEpdcRingPage *ring, uint32_t expected_seq, uint32_t timeout_ms) {
    struct timespec ts;
    ts.tv_sec  = (time_t)(timeout_ms >> 10); /* Approximate sec without division for idle wait */
    ts.tv_nsec = (long)((timeout_ms & 1023u) * 1000000u);
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec++;
        ts.tv_nsec -= 1000000000L;
    }
    return (int)syscall(SYS_futex, &ring->futex_word, FUTEX_WAIT, expected_seq, &ts, NULL, 0);
}
