/*
 * src/v62/bridge/epdc_bridge.c
 * VeraDroid-Mini-KPW4 v6.2 EPDC Display Bridge Core (Production-Hardened):
 *   - Real Linux i.MX6 mxc_epdc_fb ioctl submission (MXCFB_SEND_UPDATE + MXCFB_WAIT_FOR_UPDATE_COMPLETE)
 *   - Real /dev/fb0 geometry probe via FBIOGET_FSCREENINFO (line_length stride) & FBIOGET_VSCREENINFO
 *   - Asynchronous completion thread so in_flight == 1 genuinely coalesces arriving frames during 272ms LUT
 *   - Cacheable RAM Y8 shadow buffer + 128-bit NEON row fingerprints (ZERO /dev/fb0 reads)
 *   - 3-tier temperature-adaptive EMA (updated ONLY from real measured hardware/callback durations)
 *   - Two-stage page turn: DU4 instant text -> 480ms idle silent GL16 refine
 * Strictly IDIV_COUNT=0.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/futex.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#include "vda/epdc_ring.h"
#include "vda/vda_neon_ops.h"

/* KPW4 i.MX6 Linux 4.1.15-lab126 mxcfb ABI (exact kernel struct sizes) */
#define VDA_WF_DU     1u
#define VDA_WF_GC16   2u
#define VDA_WF_GL16   5u
#define VDA_WF_GLR16  6u
#define VDA_WF_DU4    7u

#define VDA_UPDATE_MODE_PARTIAL 0u
#define VDA_UPDATE_MODE_FULL    1u
#define VDA_TEMP_USE_AMBIENT    0x1000

struct vda_mxcfb_rect {
    uint32_t top;
    uint32_t left;
    uint32_t width;
    uint32_t height;
};

struct vda_mxcfb_alt_buffer_data {
    uint32_t phys_addr;
    uint32_t width;
    uint32_t height;
    struct vda_mxcfb_rect alt_update_region;
};

struct vda_mxcfb_update_data {
    struct vda_mxcfb_rect update_region;
    uint32_t waveform_mode;
    uint32_t update_mode;
    uint32_t update_marker;
    int32_t  temp;
    uint32_t flags;
    int32_t  dither_mode;
    int32_t  quant_bit;
    struct vda_mxcfb_alt_buffer_data alt_buffer_data;
};

struct vda_mxcfb_marker_data {
    uint32_t update_marker;
    uint32_t collision_test;
};

#define VDA_MXCFB_SEND_UPDATE              _IOW('F', 0x2E, struct vda_mxcfb_update_data)
#define VDA_MXCFB_WAIT_FOR_UPDATE_COMPLETE _IOWR('F', 0x2F, struct vda_mxcfb_marker_data)

#define VDA_REFINE_IDLE_NS          480000000ULL /* 480 ms idle before silent GL16 refine */
#define VDA_FULL_FLASH_PAGES        18u          /* Full GC16 clear every 18 text pages */
#define VDA_FULLSCREEN_COLLAPSE_PX  1086579u     /* ~70% of 1072*1448 */
#define VDA_SMALL_WIDGET_MAX_PX      388064u     /* 25% of 1072*1448 */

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
    const uint16_t         *canvas_rgb565[2];
    uint8_t                *shadow_y8;
    uint32_t                row_hash[VDA_PANEL_HEIGHT][4];
    uint16_t                hash_x0[VDA_PANEL_HEIGHT], hash_x1[VDA_PANEL_HEIGHT];
    uint8_t                 hash_image[VDA_PANEL_HEIGHT];
    uint32_t                staged_hash[VDA_PANEL_HEIGHT][4];
    uint8_t                *fb0_wc;           /* Write-Combining /dev/fb0 (WRITE-ONLY!) */
    int                     fb0_fd;
    uint32_t                fb_stride;        /* Real finfo.line_length (defaults to 1072) */
    uint32_t                fb_bpp;           /* Real vinfo.bits_per_pixel (8/16/32) */
    int                     dry_run;

    struct VdaEmaState      ema;
    uint32_t                pages_since_flash;
    uint32_t                update_marker;
    VDA_ATOMIC(uint32_t)    in_flight;        /* True async in-flight gate (0 or 1) */
    uint8_t                 refine_pending;
    uint64_t                refine_due_ns;
    struct VdaBbox          pending_bbox;
    struct VdaBbox          refine_bbox;
    uint16_t                pending_flags;
    uint32_t                pending_buf_idx;

    /* Async completion worker for real MXCFB_WAIT_FOR_UPDATE_COMPLETE */
    pthread_t               wait_tid;
    pthread_mutex_t         wait_mu;
    pthread_cond_t          wait_cv;
    uint8_t                 wait_thread_started;
    uint8_t                 wait_shutdown;
    uint8_t                 wait_has_job;
    uint32_t                wait_marker;
    uint32_t                wait_wfm;
    uint64_t                wait_t3_ns;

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

static inline void vda_bbox_union(struct VdaBbox *dst, uint16_t x, uint16_t y, uint16_t w, uint16_t h) {
    if (!w || !h || x >= VDA_PANEL_WIDTH || y >= VDA_PANEL_HEIGHT) return;
    uint32_t ax0 = (uint32_t)x & ~7u;
    uint32_t ay0 = (uint32_t)y & ~7u;
    uint32_t ax1 = ((uint32_t)x + (uint32_t)w + 7u) & ~7u;
    uint32_t ay1 = ((uint32_t)y + (uint32_t)h + 7u) & ~7u;
    if (ax1 > VDA_PANEL_WIDTH)  ax1 = VDA_PANEL_WIDTH;
    if (ay1 > VDA_PANEL_HEIGHT) ay1 = VDA_PANEL_HEIGHT;

    if (!dst->valid) {
        dst->x0 = (uint16_t)ax0; dst->y0 = (uint16_t)ay0;
        dst->x1 = (uint16_t)ax1; dst->y1 = (uint16_t)ay1;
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

void vda_ema_update(struct VdaEmaState *ema, uint32_t waveform, uint32_t measured_us) {
    uint32_t *slot = &ema->ema_du4_us;
    if (waveform == VDA_WF_DU) {
        slot = &ema->ema_du_us;
    } else if (waveform == VDA_WF_GC16 || waveform == VDA_WF_GL16 || waveform == VDA_WF_GLR16) {
        slot = &ema->ema_gc16_us;
    }
    uint32_t cur = __atomic_load_n(slot, __ATOMIC_RELAXED);
    int32_t delta = (int32_t)measured_us - (int32_t)cur;
    uint32_t next = (uint32_t)((int32_t)cur + (delta >> 2));
    __atomic_store_n(slot, next, __ATOMIC_RELAXED);
}

uint32_t vda_ema_get_us(const struct VdaEmaState *ema, uint32_t waveform) {
    if (waveform == VDA_WF_DU) return __atomic_load_n(&ema->ema_du_us, __ATOMIC_RELAXED);
    if (waveform == VDA_WF_GC16 || waveform == VDA_WF_GL16 || waveform == VDA_WF_GLR16) {
        return __atomic_load_n(&ema->ema_gc16_us, __ATOMIC_RELAXED);
    }
    return __atomic_load_n(&ema->ema_du4_us, __ATOMIC_RELAXED);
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

/* Async EPDC wait thread: blocks on MXCFB_WAIT_FOR_UPDATE_COMPLETE while main thread coalesces */
static void *vda_wait_thread_fn(void *arg) {
    struct VdaBridgeCtx *ctx = (struct VdaBridgeCtx *)arg;
    for (;;) {
        pthread_mutex_lock(&ctx->wait_mu);
        while (!ctx->wait_has_job && !ctx->wait_shutdown) {
            pthread_cond_wait(&ctx->wait_cv, &ctx->wait_mu);
        }
        if (ctx->wait_shutdown) {
            pthread_mutex_unlock(&ctx->wait_mu);
            break;
        }
        uint32_t marker = ctx->wait_marker;
        uint32_t wfm    = ctx->wait_wfm;
        uint64_t t3     = ctx->wait_t3_ns;
        ctx->wait_has_job = 0;
        pthread_mutex_unlock(&ctx->wait_mu);

        struct vda_mxcfb_marker_data md;
        md.update_marker = marker;
        md.collision_test = 0;
        int rc = ioctl(ctx->fb0_fd, VDA_MXCFB_WAIT_FOR_UPDATE_COMPLETE, &md);
        uint64_t t4 = vda_now_ns();

        if (rc == 0 && ctx->ring) {
            atomic_store_explicit(&ctx->ring->probe.t4_done_ns, t4, memory_order_relaxed);
        }
        if (rc == 0 && t4 > t3) {
            /* Fixed-point ns -> us without division: (ns * 4294967ULL) >> 32 ~= ns / 1000 */
            uint32_t meas_us = (uint32_t)(((t4 - t3) * 4294967ULL) >> 32);
            if (meas_us >= 10000u && meas_us <= 3000000u) {
                vda_ema_update(&ctx->ema, wfm, meas_us);
                if (ctx->ring) {
                    atomic_store_explicit(&ctx->ring->telemetry.ema_du_us, ctx->ema.ema_du_us, memory_order_relaxed);
                    atomic_store_explicit(&ctx->ring->telemetry.ema_du4_us, ctx->ema.ema_du4_us, memory_order_relaxed);
                    atomic_store_explicit(&ctx->ring->telemetry.ema_gc16_us, ctx->ema.ema_gc16_us, memory_order_relaxed);
                }
            }
        }
        atomic_store_explicit(&ctx->in_flight, 0u, memory_order_release);
    }
    return NULL;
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
    ctx->fb_stride = VDA_PANEL_WIDTH;
    ctx->fb_bpp = 8u;
    ctx->dry_run = dry_run;

    /* Probe real /dev/fb0 line_length and bpp when fb0_fd is open */
    if (fb0_fd >= 0) {
        struct fb_fix_screeninfo finfo;
        struct fb_var_screeninfo vinfo;
        if (ioctl(fb0_fd, FBIOGET_FSCREENINFO, &finfo) < 0) return -errno;
        if (finfo.line_length < VDA_PANEL_WIDTH ||
            (uint64_t)finfo.line_length * VDA_PANEL_HEIGHT > finfo.smem_len)
            return -ENOTSUP;
        ctx->fb_stride = finfo.line_length;
        if (ioctl(fb0_fd, FBIOGET_VSCREENINFO, &vinfo) < 0)
            return -errno;
        ctx->fb_bpp = vinfo.bits_per_pixel;
        /* The WC writer emits exactly one grayscale byte per pixel. */
        if (ctx->fb_bpp != 8u || vinfo.xoffset || vinfo.yoffset ||
            vinfo.xres < VDA_PANEL_WIDTH || vinfo.yres < VDA_PANEL_HEIGHT) return -ENOTSUP;
    }

    ctx->ema.ema_du_us   = 177000u;
    ctx->ema.ema_du4_us  = 272000u;
    ctx->ema.ema_gc16_us = 460000u;
    atomic_store_explicit(&ctx->in_flight, 0u, memory_order_relaxed);

    ctx->shadow_y8 = (uint8_t *)calloc(1, VDA_Y8_FRAME_SZ);
    if (!ctx->shadow_y8) return -ENOMEM;

    if (!dry_run && fb0_fd >= 0) {
        pthread_mutex_init(&ctx->wait_mu, NULL);
        pthread_cond_init(&ctx->wait_cv, NULL);
        int rc = pthread_create(&ctx->wait_tid, NULL, vda_wait_thread_fn, ctx);
        if (rc != 0) {
            pthread_cond_destroy(&ctx->wait_cv);
            pthread_mutex_destroy(&ctx->wait_mu);
            free(ctx->shadow_y8);
            ctx->shadow_y8 = NULL;
            return -rc;
        }
        ctx->wait_thread_started = 1;
    }

    if (ring) {
        atomic_store_explicit(&ring->telemetry.ema_du_us, ctx->ema.ema_du_us, memory_order_relaxed);
        atomic_store_explicit(&ring->telemetry.ema_du4_us, ctx->ema.ema_du4_us, memory_order_relaxed);
        atomic_store_explicit(&ring->telemetry.ema_gc16_us, ctx->ema.ema_gc16_us, memory_order_relaxed);
    }
    return 0;
}

void vda_bridge_destroy(struct VdaBridgeCtx *ctx) {
    if (ctx->wait_thread_started) {
        pthread_mutex_lock(&ctx->wait_mu);
        ctx->wait_shutdown = 1;
        pthread_cond_signal(&ctx->wait_cv);
        pthread_mutex_unlock(&ctx->wait_mu);
        pthread_join(ctx->wait_tid, NULL);
        pthread_cond_destroy(&ctx->wait_cv);
        pthread_mutex_destroy(&ctx->wait_mu);
        ctx->wait_thread_started = 0;
    }
    free(ctx->shadow_y8);
    ctx->shadow_y8 = NULL;
}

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
    if (!src || !in_box->valid || in_box->x0 >= in_box->x1 ||
        in_box->x1 > VDA_PANEL_WIDTH || in_box->y1 > VDA_PANEL_HEIGHT) return;
    const uint32_t x = in_box->x0, width = in_box->x1 - x;

    for (y = in_box->y0; y < in_box->y1; ++y) {
        uint32_t *new_hash = ctx->staged_hash[y];
        const uint16_t *src_row = src + (y * VDA_PANEL_WIDTH);

        vda_neon_rgb565_to_y8_hash_row(src_row, row_tmp, VDA_PANEL_WIDTH, new_hash);

        /* A matching source hash only covers columns actually submitted. */
        if (ctx->hash_x0[y] <= x && ctx->hash_x1[y] >= in_box->x1 &&
            ctx->hash_image[y] == (bn != NULL) &&
            new_hash[0] == ctx->row_hash[y][0] &&
            new_hash[1] == ctx->row_hash[y][1] &&
            new_hash[2] == ctx->row_hash[y][2] &&
            new_hash[3] == ctx->row_hash[y][3]) {
            continue;
        }

        if (bn) {
            vda_neon_blue_noise_dither_row(row_tmp, bn + ((y & 63u) << 6), VDA_PANEL_WIDTH);
        } else {
            vda_apply_gamma_lut_row(row_tmp, vda_gamma_lut_day, VDA_PANEL_WIDTH);
        }

        ctx->hash_x1[y] = 0; /* invalidate until submission succeeds */
        memcpy(ctx->shadow_y8 + (y * VDA_PANEL_WIDTH) + x, row_tmp + x, width);

        /* Write to WC /dev/fb0 respecting real finfo.line_length stride (NEVER read fb0_wc!) */
        if (ctx->fb0_wc) {
            memcpy(ctx->fb0_wc + (y * ctx->fb_stride) + x, row_tmp + x, width);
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

static int vda_submit_real_mxcfb(struct VdaBridgeCtx *ctx, const struct VdaBbox *box,
                                 uint32_t wf, uint32_t marker, uint64_t t3) {
    struct vda_mxcfb_update_data upd;
    memset(&upd, 0, sizeof(upd));
    upd.update_region.left   = box->x0;
    upd.update_region.top    = box->y0;
    upd.update_region.width  = (uint32_t)(box->x1 - box->x0);
    upd.update_region.height = (uint32_t)(box->y1 - box->y0);
    upd.waveform_mode        = wf;
    upd.update_mode          = (wf == VDA_WF_GC16) ? VDA_UPDATE_MODE_FULL : VDA_UPDATE_MODE_PARTIAL;
    upd.update_marker        = marker;
    upd.temp                 = VDA_TEMP_USE_AMBIENT;

    if (ioctl(ctx->fb0_fd, VDA_MXCFB_SEND_UPDATE, &upd) < 0) {
        return -errno;
    }
    if (ctx->wait_thread_started) {
        atomic_store_explicit(&ctx->in_flight, 1u, memory_order_release);
        pthread_mutex_lock(&ctx->wait_mu);
        ctx->wait_marker  = marker;
        ctx->wait_wfm     = wf;
        ctx->wait_t3_ns   = t3;
        ctx->wait_has_job = 1;
        pthread_cond_signal(&ctx->wait_cv);
        pthread_mutex_unlock(&ctx->wait_mu);
    }
    return 0;
}

int vda_bridge_step(struct VdaBridgeCtx *ctx, uint64_t now_ns) {
    struct VdaRingSlot ev;
    int submitted = 0;

    if (!ctx->ring) return 0;

    if (atomic_load_explicit(&ctx->ring->suspended, memory_order_acquire)) {
        uint32_t drained = atomic_load_explicit(&ctx->in_flight, memory_order_acquire) == 0u;
        atomic_store_explicit(&ctx->ring->suspended_ack, drained, memory_order_release);
        return 0;
    }
    atomic_store_explicit(&ctx->ring->suspended_ack, 0u, memory_order_release);

    while (vda_ring_dequeue(ctx->ring, &ev)) {
        if (ev.type == VDA_EV_TOUCH_DOWN || ev.type == VDA_EV_TOUCH_UP) {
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
            /* Explicit cleans must reach the panel even for identical pixels. */
            memset(ctx->hash_x1, 0, sizeof(ctx->hash_x1));
            vda_bbox_union(&ctx->pending_bbox, 0, 0, VDA_PANEL_WIDTH, VDA_PANEL_HEIGHT);
            ctx->pending_flags |= VDA_EV_FLAG_HAS_IMAGE;
            ctx->pending_buf_idx = atomic_load_explicit(&ctx->ring->front_idx, memory_order_acquire);
        }
    }

    if (ctx->pending_bbox.valid && !atomic_load_explicit(&ctx->in_flight, memory_order_acquire)) {
        struct VdaBbox actual_dirty;
        uint32_t bidx = ctx->pending_buf_idx & 1u;

        atomic_store_explicit(&ctx->ring->host_reading_idx, bidx, memory_order_release);
        vda_bridge_diff_and_push_wc(ctx, bidx, &ctx->pending_bbox, ctx->pending_flags, &actual_dirty);
        atomic_store_explicit(&ctx->ring->host_reading_idx, VDA_HOST_READING_NONE, memory_order_release);

        if (!actual_dirty.valid) {
            atomic_fetch_add_explicit(&ctx->ring->telemetry.frames_skipped, 1u, memory_order_relaxed);
        } else {
            uint32_t previous_pages = ctx->pages_since_flash;
            uint32_t wf = vda_select_waveform(ctx, &actual_dirty, ctx->pending_flags);
            uint32_t est_us = vda_ema_get_us(&ctx->ema, wf);
            uint64_t t3 = now_ns ? now_ns : vda_now_ns();
            uint32_t marker = ++ctx->update_marker;

            atomic_store_explicit(&ctx->ring->probe.t3_ioctl_ns, t3, memory_order_relaxed);
            atomic_store_explicit(&ctx->ring->probe.last_waveform, wf, memory_order_relaxed);
            atomic_store_explicit(&ctx->ring->epdc_busy_until_ns,
                                  t3 + ((uint64_t)est_us * 1000ULL),
                                  memory_order_release);

            if (ctx->submit_cb) {
                atomic_store_explicit(&ctx->in_flight, 1u, memory_order_release);
                uint32_t meas_us = ctx->submit_cb(ctx->submit_user, &actual_dirty, wf, marker);
                atomic_store_explicit(&ctx->in_flight, 0u, memory_order_release);
                uint64_t t4 = now_ns ? (t3 + (uint64_t)meas_us * 1000ULL) : vda_now_ns();
                atomic_store_explicit(&ctx->ring->probe.t4_done_ns, t4, memory_order_relaxed);
                vda_ema_update(&ctx->ema, wf, meas_us);
                atomic_store_explicit(&ctx->ring->telemetry.ema_du_us, ctx->ema.ema_du_us, memory_order_relaxed);
                atomic_store_explicit(&ctx->ring->telemetry.ema_du4_us, ctx->ema.ema_du4_us, memory_order_relaxed);
                atomic_store_explicit(&ctx->ring->telemetry.ema_gc16_us, ctx->ema.ema_gc16_us, memory_order_relaxed);
            } else if (!ctx->dry_run && ctx->fb0_fd >= 0) {
                if (vda_submit_real_mxcfb(ctx, &actual_dirty, wf, marker, t3) != 0) {
                    ctx->pages_since_flash = previous_pages;
                    atomic_store_explicit(&ctx->ring->epdc_busy_until_ns, 0u, memory_order_release);
                    return 0; /* Keep pending damage and committed hashes for retry. */
                }
            }

            for (uint32_t y = actual_dirty.y0; y < actual_dirty.y1; ++y) {
                if (ctx->hash_x1[y]) continue; /* skipped row retains its coverage */
                ctx->hash_x0[y] = actual_dirty.x0;
                ctx->hash_x1[y] = actual_dirty.x1;
                ctx->hash_image[y] = !!(ctx->pending_flags & VDA_EV_FLAG_HAS_IMAGE);
            }
            memcpy(&ctx->row_hash[actual_dirty.y0], &ctx->staged_hash[actual_dirty.y0],
                   (actual_dirty.y1 - actual_dirty.y0) * sizeof(ctx->row_hash[0]));
            atomic_fetch_add_explicit(&ctx->ring->telemetry.frames_pushed, 1u, memory_order_relaxed);

            if (wf == VDA_WF_DU4 &&
                (atomic_load_explicit(&ctx->ring->eink_opt_flags, memory_order_relaxed) & VDA_OPT_TWO_STAGE_PG)) {
                ctx->refine_pending = 1;
                ctx->refine_bbox = actual_dirty;
                ctx->refine_due_ns = t3 + ((uint64_t)est_us * 1000ULL) + VDA_REFINE_IDLE_NS;
            } else if (wf == VDA_WF_GC16 || wf == VDA_WF_GL16) {
                ctx->refine_pending = 0;
            }
            submitted = 1;
        }
        vda_bbox_reset(&ctx->pending_bbox);
        ctx->pending_flags = 0;
    } else if (ctx->refine_pending && !atomic_load_explicit(&ctx->in_flight, memory_order_acquire)) {
        uint64_t cur = now_ns ? now_ns : vda_now_ns();
        if (cur >= ctx->refine_due_ns) {
            uint32_t marker = ++ctx->update_marker;
            if (ctx->submit_cb) {
                atomic_store_explicit(&ctx->in_flight, 1u, memory_order_release);
                uint32_t meas_us = ctx->submit_cb(ctx->submit_user, &ctx->refine_bbox, VDA_WF_GL16, marker);
                atomic_store_explicit(&ctx->in_flight, 0u, memory_order_release);
                vda_ema_update(&ctx->ema, VDA_WF_GL16, meas_us);
            } else if (!ctx->dry_run && ctx->fb0_fd >= 0) {
                if (vda_submit_real_mxcfb(ctx, &ctx->refine_bbox, VDA_WF_GL16, marker, cur) != 0)
                    return 0;
            }
            atomic_fetch_add_explicit(&ctx->ring->telemetry.refine_pushed, 1u, memory_order_relaxed);
            ctx->refine_pending = 0;
            submitted = 1;
        }
    }

    return submitted;
}

int vda_bridge_wait_event(struct VdaEpdcRingPage *ring, uint32_t expected_seq, uint32_t timeout_ms) {
    struct timespec ts;
    ts.tv_sec = (time_t)(timeout_ms / 1000u);
    ts.tv_nsec = (long)((timeout_ms % 1000u) * 1000000u);
    return (int)syscall(SYS_futex, &ring->futex_word, FUTEX_WAIT, expected_seq, &ts, NULL, 0);
}
