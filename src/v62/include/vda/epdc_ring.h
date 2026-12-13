#ifndef VDA_EPDC_RING_H
#define VDA_EPDC_RING_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
#include <atomic>
#define VDA_ATOMIC(T) std::atomic<T>
#define VDA_STATIC_ASSERT(cond, msg) static_assert(cond, msg)
#else
#include <stdatomic.h>
#define VDA_ATOMIC(T) _Atomic(T)
#define VDA_STATIC_ASSERT(cond, msg) _Static_assert(cond, msg)
#endif

#define VDA_RING_MAGIC        0x56444152u /* "VDAR" */
#define VDA_RING_VERSION      2u          /* v6.2: epdc_busy_until_ns + cache_active_slots + T0-T4 */
#define VDA_RING_CAPACITY     64u         /* Power of 2: index uses & MASK (IDIV_COUNT=0) */
#define VDA_RING_MASK         (VDA_RING_CAPACITY - 1u)

#define VDA_SHM_RING_PATH     "/dev/vda_shm/epdc_ring"
#define VDA_SHM_CANVAS_PATH   "/dev/vda_shm/fb_canvas"

#define VDA_PANEL_WIDTH       1072u
#define VDA_PANEL_HEIGHT      1448u
#define VDA_CANVAS_BPP        2u          /* RGB_565 */
#define VDA_CANVAS_FRAME_SZ   (VDA_PANEL_WIDTH * VDA_PANEL_HEIGHT * VDA_CANVAS_BPP)
#define VDA_Y8_FRAME_SZ       (VDA_PANEL_WIDTH * VDA_PANEL_HEIGHT)

#define VDA_HOST_READING_NONE 0xFFFFFFFFu

/* Click-opt and probe feature flags in eink_opt_flags */
#define VDA_OPT_CLICK_RELIEF  (1u << 0)
#define VDA_OPT_T0_T4_PROBE   (1u << 1)
#define VDA_OPT_BLUE_NOISE    (1u << 2)
#define VDA_OPT_TWO_STAGE_PG  (1u << 3)

/* Event types */
enum VdaEventType {
    VDA_EV_NONE         = 0,
    VDA_EV_FRAME_COMMIT = 1, /* SurfaceFlinger pixel-ready barrier */
    VDA_EV_TOUCH_DOWN   = 2, /* Touch press */
    VDA_EV_TOUCH_UP     = 3, /* Touch release (arms click_boost_until_ns) */
    VDA_EV_FORCE_FULL   = 4, /* Force full-screen GC16 clear */
    VDA_EV_SUSPEND_REQ  = 5  /* Host suspend / switch-out handshake */
};

/* Event semantic flags */
#define VDA_EV_FLAG_HAS_IMAGE      (1u << 0) /* Skia drew bitmap >= 96px */
#define VDA_EV_FLAG_BYPASS_SETTLE  (1u << 1) /* Bypass settle timer straight to EPDC */
#define VDA_EV_FLAG_SMALL_WIDGET   (1u << 2) /* Dirty region < 25% panel -> prefer DU */
#define VDA_EV_FLAG_CACHE_HIT_SKIP (1u << 3) /* Kernel fastpath already pushed Y8 page */

/* Single ring slot: strictly 32 bytes (64 * 32 = 2048 bytes) */
struct VdaRingSlot {
    VDA_ATOMIC(uint32_t) seq;       /* Vyukov sequence stamp */
    uint16_t type;                  /* enum VdaEventType */
    uint16_t flags;                 /* VDA_EV_FLAG_* */
    uint16_t x;                     /* Dirty bbox (px) */
    uint16_t y;
    uint16_t w;
    uint16_t h;
    uint32_t frame_id;              /* Matching fb_canvas frame sequence */
    uint32_t buf_idx;               /* 0 or 1 (Ping-Pong) */
    uint64_t ts_ns;                 /* CLOCK_MONOTONIC nanoseconds */
};
VDA_STATIC_ASSERT(sizeof(struct VdaRingSlot) == 32, "VdaRingSlot must be 32 bytes");

/* T0-T4 click-to-display microsecond probe: 64-byte isolated cacheline */
struct VdaClickProbe {
    VDA_ATOMIC(uint64_t) t0_up_ns;     /* vinput / InputDispatcher ACTION_UP */
    VDA_ATOMIC(uint64_t) t1_click_ns;  /* View.performClick() entry */
    VDA_ATOMIC(uint64_t) t2_sf_ns;     /* SurfaceFlinger postFramebuffer commit */
    VDA_ATOMIC(uint64_t) t3_ioctl_ns;  /* epdc_bridge / .ko MXCFB_SEND_UPDATE */
    VDA_ATOMIC(uint64_t) t4_done_ns;   /* MXCFB_WAIT_FOR_UPDATE_COMPLETE return */
    VDA_ATOMIC(uint32_t) click_seq;    /* Monotonic click counter */
    VDA_ATOMIC(uint32_t) last_waveform;/* Waveform mode submitted */
    uint64_t reserved[2];
};
VDA_STATIC_ASSERT(sizeof(struct VdaClickProbe) == 64, "VdaClickProbe must be 64 bytes");

/* 3-tier EMA telemetry exposed in reserved header region (64 bytes) */
struct VdaEmaTelemetry {
    VDA_ATOMIC(uint32_t) ema_du_us;     /* EMA duration of DU in microseconds */
    VDA_ATOMIC(uint32_t) ema_du4_us;    /* EMA duration of DU4 in microseconds */
    VDA_ATOMIC(uint32_t) ema_gc16_us;   /* EMA duration of GC16/GL16 in microseconds */
    VDA_ATOMIC(uint32_t) frames_pushed; /* Total EPDC frames submitted */
    VDA_ATOMIC(uint32_t) frames_skipped;/* Empty or cache-hit skipped frames */
    VDA_ATOMIC(uint32_t) lut_coalesced; /* Intermediate frames coalesced during busy LUT */
    VDA_ATOMIC(uint32_t) refine_pushed; /* Silent GL16/GLR16 second-stage refinements */
    VDA_ATOMIC(uint32_t) fastpath_hits; /* Kernel .ko cache hit count */
    uint32_t reserved[8];
};
VDA_STATIC_ASSERT(sizeof(struct VdaEmaTelemetry) == 64, "VdaEmaTelemetry must be 64 bytes");

/* 4096-byte single physical page lock-free ring (64B cacheline aligned) */
struct VdaEpdcRingPage {
    /* Cacheline 0 (0..63): global control, ART click boost & interstitial GC window */
    uint32_t magic;
    uint32_t version;
    VDA_ATOMIC(uint64_t) click_boost_until_ns; /* ART GC defer deadline */
    VDA_ATOMIC(uint64_t) epdc_busy_until_ns;   /* EPDC hardware busy deadline (interstitial GC) */
    VDA_ATOMIC(uint32_t) front_idx;            /* Active readable fb_canvas slot (0/1) */
    VDA_ATOMIC(uint32_t) host_reading_idx;     /* Host-locked slot (0/1/VDA_HOST_READING_NONE) */
    VDA_ATOMIC(uint32_t) suspended;            /* 1=request bridge suspend */
    VDA_ATOMIC(uint32_t) suspended_ack;        /* 1=bridge drained DMA and paused */
    VDA_ATOMIC(uint32_t) eink_opt_flags;       /* VDA_OPT_* bitmask */
    VDA_ATOMIC(uint32_t) cache_active_slots;   /* v5.0 active cache slots (8/2/0) */
    uint32_t reserved0[4];

    /* Cacheline 1 (64..127): producer tail pointer */
    VDA_ATOMIC(uint32_t) enqueue_pos;
    uint32_t reserved1[15];

    /* Cacheline 2 (128..191): consumer head pointer & cross-container futex */
    VDA_ATOMIC(uint32_t) dequeue_pos;
    VDA_ATOMIC(uint32_t) futex_word;           /* Shared futex (NO FUTEX_PRIVATE_FLAG) */
    uint32_t reserved2[14];

    /* Cacheline 3 (192..255): T0-T4 click latency probe */
    struct VdaClickProbe probe;

    /* Cacheline 4 (256..319): EMA and bridge telemetry */
    struct VdaEmaTelemetry telemetry;

    /* Reserved pad (320..2047) */
    uint8_t reserved_pad[1728];

    /* Event slots (2048..4095): 64 * 32 = 2048 bytes */
    struct VdaRingSlot slots[VDA_RING_CAPACITY];
};
VDA_STATIC_ASSERT(sizeof(struct VdaEpdcRingPage) == 4096, "VdaEpdcRingPage must be 4096 bytes");
/* Fixed byte offsets read by veradroidd. */
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, cache_active_slots) == 44, "cache_active_slots offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, probe.t0_up_ns) == 192, "probe.t0_up_ns offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, probe.t1_click_ns) == 200, "probe.t1_click_ns offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, probe.t2_sf_ns) == 208, "probe.t2_sf_ns offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, probe.t3_ioctl_ns) == 216, "probe.t3_ioctl_ns offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, probe.t4_done_ns) == 224, "probe.t4_done_ns offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, probe.last_waveform) == 236, "probe.last_waveform offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, telemetry.ema_du_us) == 256, "telemetry.ema_du_us offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, telemetry.ema_du4_us) == 260, "telemetry.ema_du4_us offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, telemetry.ema_gc16_us) == 264, "telemetry.ema_gc16_us offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, telemetry.frames_pushed) == 268, "telemetry.frames_pushed offset");
VDA_STATIC_ASSERT(offsetof(struct VdaEpdcRingPage, telemetry.lut_coalesced) == 276, "telemetry.lut_coalesced offset");

#ifndef __cplusplus
/* Inline lock-free MPSC ring helpers (C11 atomics, IDIV_COUNT=0) */
static inline void vda_ring_init(struct VdaEpdcRingPage *page) {
    uint32_t i;
    page->magic = VDA_RING_MAGIC;
    page->version = VDA_RING_VERSION;
    atomic_store_explicit(&page->click_boost_until_ns, 0u, memory_order_relaxed);
    atomic_store_explicit(&page->epdc_busy_until_ns, 0u, memory_order_relaxed);
    atomic_store_explicit(&page->front_idx, 0u, memory_order_relaxed);
    atomic_store_explicit(&page->host_reading_idx, VDA_HOST_READING_NONE, memory_order_relaxed);
    atomic_store_explicit(&page->suspended, 0u, memory_order_relaxed);
    atomic_store_explicit(&page->suspended_ack, 0u, memory_order_relaxed);
    atomic_store_explicit(&page->eink_opt_flags,
                          VDA_OPT_CLICK_RELIEF | VDA_OPT_T0_T4_PROBE |
                          VDA_OPT_BLUE_NOISE | VDA_OPT_TWO_STAGE_PG,
                          memory_order_relaxed);
    atomic_store_explicit(&page->cache_active_slots, 8u, memory_order_relaxed);
    atomic_store_explicit(&page->enqueue_pos, 0u, memory_order_relaxed);
    atomic_store_explicit(&page->dequeue_pos, 0u, memory_order_relaxed);
    atomic_store_explicit(&page->futex_word, 0u, memory_order_relaxed);
    for (i = 0; i < VDA_RING_CAPACITY; ++i) {
        atomic_store_explicit(&page->slots[i].seq, i, memory_order_relaxed);
    }
    atomic_thread_fence(memory_order_release);
}

/* Returns 1 on enqueue success, 0 if ring is full */
static inline int vda_ring_enqueue(struct VdaEpdcRingPage *page,
                                   const struct VdaRingSlot *in) {
    uint32_t pos = atomic_load_explicit(&page->enqueue_pos, memory_order_relaxed);
    for (;;) {
        struct VdaRingSlot *slot = &page->slots[pos & VDA_RING_MASK];
        uint32_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
        int32_t diff = (int32_t)(seq - pos);
        if (diff == 0) {
            if (atomic_compare_exchange_weak_explicit(
                    &page->enqueue_pos, &pos, pos + 1u,
                    memory_order_relaxed, memory_order_relaxed)) {
                slot->type     = in->type;
                slot->flags    = in->flags;
                slot->x        = in->x;
                slot->y        = in->y;
                slot->w        = in->w;
                slot->h        = in->h;
                slot->frame_id = in->frame_id;
                slot->buf_idx  = in->buf_idx;
                slot->ts_ns    = in->ts_ns;
                atomic_store_explicit(&slot->seq, pos + 1u, memory_order_release);
                atomic_fetch_add_explicit(&page->futex_word, 1u, memory_order_release);
                return 1;
            }
        } else if (diff < 0) {
            return 0; /* Full */
        } else {
            pos = atomic_load_explicit(&page->enqueue_pos, memory_order_relaxed);
        }
    }
}

/* Single consumer dequeue: returns 1 if an event was popped, 0 if empty */
static inline int vda_ring_dequeue(struct VdaEpdcRingPage *page,
                                   struct VdaRingSlot *out) {
    uint32_t pos = atomic_load_explicit(&page->dequeue_pos, memory_order_relaxed);
    struct VdaRingSlot *slot = &page->slots[pos & VDA_RING_MASK];
    uint32_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
    int32_t diff = (int32_t)(seq - (pos + 1u));
    if (diff != 0) {
        return 0;
    }
    out->type     = slot->type;
    out->flags    = slot->flags;
    out->x        = slot->x;
    out->y        = slot->y;
    out->w        = slot->w;
    out->h        = slot->h;
    out->frame_id = slot->frame_id;
    out->buf_idx  = slot->buf_idx;
    out->ts_ns    = slot->ts_ns;
    atomic_store_explicit(&slot->seq, pos + VDA_RING_CAPACITY, memory_order_release);
    atomic_store_explicit(&page->dequeue_pos, pos + 1u, memory_order_relaxed);
    return 1;
}
#endif /* !__cplusplus */

#endif /* VDA_EPDC_RING_H */
