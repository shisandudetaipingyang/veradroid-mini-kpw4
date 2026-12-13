/*
 * src/v62/tests/test_v62_core.c
 * Comprehensive unit & property test suite for VeraDroid-Mini-KPW4 v6.2 core.
 */
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "vda/epdc_ring.h"
#include "vda/vda_neon_ops.h"

/* External bridge/cache symbols under test */
extern const uint8_t *vda_blue_noise_table(void);
extern void vda_scalar_rgb565_to_y8_hash_row(
    const uint16_t *src_rgb565, uint8_t *dst_y8, uint32_t width_px, uint32_t out_hash[4]);
extern void vda_scalar_blue_noise_dither_row(
    uint8_t *y8_row, const uint8_t *bn_row64, uint32_t width_px);

#define VDA_WF_DU     1u
#define VDA_WF_GC16   2u
#define VDA_WF_GL16   5u
#define VDA_WF_DU4    7u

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
    uint8_t                *fb0_wc;
    int                     fb0_fd;
    uint32_t                fb_stride;
    uint32_t                fb_bpp;
    int                     dry_run;
    struct VdaEmaState      ema;
    uint32_t                pages_since_flash;
    uint32_t                update_marker;
    VDA_ATOMIC(uint32_t)    in_flight;
    uint8_t                 refine_pending;
    uint64_t                refine_due_ns;
    struct VdaBbox          pending_bbox;
    struct VdaBbox          refine_bbox;
    uint16_t                pending_flags;
    uint32_t                pending_buf_idx;
    pthread_t               wait_tid;
    pthread_mutex_t         wait_mu;
    pthread_cond_t          wait_cv;
    uint8_t                 wait_thread_started;
    uint8_t                 wait_shutdown;
    uint8_t                 wait_has_job;
    uint32_t                wait_marker;
    uint32_t                wait_wfm;
    uint64_t                wait_t3_ns;
    uint32_t (*submit_cb)(void *user, const struct VdaBbox *box, uint32_t waveform, uint32_t marker);
    void     *submit_user;
};

extern int  vda_bridge_init(struct VdaBridgeCtx *ctx, struct VdaEpdcRingPage *ring,
                            const uint16_t *c0, const uint16_t *c1,
                            uint8_t *fb0_wc, int fb0_fd, int dry_run);
extern void vda_bridge_destroy(struct VdaBridgeCtx *ctx);
extern int  vda_bridge_step(struct VdaBridgeCtx *ctx, uint64_t now_ns);
extern void vda_ema_update(struct VdaEmaState *ema, uint32_t waveform, uint32_t measured_us);

struct VdaPageCache {
    uint8_t                *slot_base[8];
    uint8_t                 slot_valid[8];
    uint32_t                slot_page_id[8];
    uint32_t                active_limit;
    uint32_t                current_slot;
    uint32_t                prev_slot;
    struct VdaEpdcRingPage *ring;
};
extern int      vda_cache_init(struct VdaPageCache *cache, struct VdaEpdcRingPage *ring);
extern void     vda_cache_destroy(struct VdaPageCache *cache);
extern uint32_t vda_cache_apply_mem_mb(struct VdaPageCache *cache, uint32_t avail_mb);
extern uint32_t vda_parse_mem_available_mb(const char *buf);
extern int      vda_snap_save(const char *path, const uint8_t *y8_frame, size_t frame_bytes);
extern int      vda_snap_load(const char *path, uint8_t *y8_out, size_t frame_bytes);

struct MockSubmitLog {
    uint32_t count;
    uint32_t last_wf;
    uint32_t sim_dur_us;
    struct VdaBbox last_box;
};

static uint32_t mock_submit(void *user, const struct VdaBbox *box, uint32_t wf, uint32_t marker) {
    struct MockSubmitLog *log = (struct MockSubmitLog *)user;
    (void)marker;
    log->count++;
    log->last_wf = wf;
    log->last_box = *box;
    return log->sim_dur_us;
}

static void test_ring_mpsc_wraparound(void) {
    struct VdaEpdcRingPage page;
    memset(&page, 0, sizeof(page));
    vda_ring_init(&page);

    assert(sizeof(struct VdaEpdcRingPage) == 4096);
    assert(sizeof(struct VdaRingSlot) == 32);
    assert(sizeof(struct VdaClickProbe) == 64);

    for (uint32_t i = 0; i < 1000u; ++i) {
        struct VdaRingSlot in, out;
        memset(&in, 0, sizeof(in));
        in.type = VDA_EV_FRAME_COMMIT;
        in.frame_id = i;
        in.x = (uint16_t)(i & 255u);
        in.w = 100;
        in.h = 100;
        assert(vda_ring_enqueue(&page, &in) == 1);
        assert(vda_ring_dequeue(&page, &out) == 1);
        assert(out.frame_id == i);
        assert(out.x == (uint16_t)(i & 255u));
    }
    printf("[PASS] test_ring_mpsc_wraparound (1000 wraparound events)\n");
}

static void test_neon_vs_scalar_bit_exact(void) {
    uint16_t rgb[VDA_PANEL_WIDTH];
    uint8_t  y8_neon[VDA_PANEL_WIDTH], y8_ref[VDA_PANEL_WIDTH];
    uint32_t h_neon[4], h_ref[4];

    for (uint32_t i = 0; i < VDA_PANEL_WIDTH; ++i) {
        rgb[i] = (uint16_t)((i * 2654435761u) >> 16);
    }

    vda_neon_rgb565_to_y8_hash_row(rgb, y8_neon, VDA_PANEL_WIDTH, h_neon);
    vda_scalar_rgb565_to_y8_hash_row(rgb, y8_ref, VDA_PANEL_WIDTH, h_ref);

    assert(memcmp(y8_neon, y8_ref, VDA_PANEL_WIDTH) == 0);
    assert(memcmp(h_neon, h_ref, sizeof(h_ref)) == 0);

    /* Blue-noise dithering bit-exactness + 16-level quantization check */
    const uint8_t *bn = vda_blue_noise_table();
    vda_neon_blue_noise_dither_row(y8_neon, bn, VDA_PANEL_WIDTH);
    vda_scalar_blue_noise_dither_row(y8_ref, bn, VDA_PANEL_WIDTH);
    assert(memcmp(y8_neon, y8_ref, VDA_PANEL_WIDTH) == 0);
    for (uint32_t i = 0; i < VDA_PANEL_WIDTH; ++i) {
        assert((y8_neon[i] & 0x0Fu) == (y8_neon[i] >> 4));
    }

    /* Gamma LUT invariants */
    assert(vda_gamma_lut_day[218] == 255);
    assert(vda_gamma_lut_day[255] == 255);
    assert(vda_gamma_lut_day[160] < 160);
    assert(vda_gamma_lut_day[90] == 0);

    printf("[PASS] test_neon_vs_scalar_bit_exact (1072 px RGB565->Y8 + 128b hash + BlueNoise + Gamma)\n");
}

static void test_bridge_ema_twostage_and_coalesce(void) {
    struct VdaEpdcRingPage ring;
    memset(&ring, 0, sizeof(ring));
    vda_ring_init(&ring);

    uint16_t *c0 = (uint16_t *)calloc(VDA_PANEL_WIDTH * VDA_PANEL_HEIGHT, sizeof(uint16_t));
    uint16_t *c1 = (uint16_t *)calloc(VDA_PANEL_WIDTH * VDA_PANEL_HEIGHT, sizeof(uint16_t));
    uint8_t  *fb = (uint8_t  *)calloc(VDA_Y8_FRAME_SZ, 1);
    assert(c0 && c1 && fb);

    struct VdaBridgeCtx ctx;
    assert(vda_bridge_init(&ctx, &ring, c0, c1, fb, -1, 1) == 0);
    struct MockSubmitLog mlog = {0, 0, 400000u, {0, 0, 0, 0, 0}}; /* Simulate cold-temp 400ms DU4 */
    ctx.submit_cb = mock_submit;
    ctx.submit_user = &mlog;

    /* Fill page 0 with white background + text band */
    memset(c0, 0xFF, VDA_CANVAS_FRAME_SZ);
    struct VdaRingSlot ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = VDA_EV_FRAME_COMMIT;
    ev.x = 0; ev.y = 0; ev.w = VDA_PANEL_WIDTH; ev.h = VDA_PANEL_HEIGHT;
    ev.buf_idx = 0;

    /* Push 2 rapid frames -> must coalesce into 1 submit (LUT anti-collision) */
    assert(vda_ring_enqueue(&ring, &ev) == 1);
    assert(vda_ring_enqueue(&ring, &ev) == 1);
    assert(vda_bridge_step(&ctx, 1000000000ULL) == 1);
    assert(mlog.count == 1);
    assert(mlog.last_wf == VDA_WF_DU4);
    assert(atomic_load(&ring.telemetry.lut_coalesced) == 1);
    assert(atomic_load(&ring.epdc_busy_until_ns) > 1000000000ULL);
    assert(ctx.refine_pending == 1);

    /* After 480ms idle -> silent GL16 second-stage refinement fires */
    assert(vda_bridge_step(&ctx, 2000000000ULL) == 1);
    assert(mlog.count == 2);
    assert(mlog.last_wf == VDA_WF_GL16);
    assert(atomic_load(&ring.telemetry.refine_pushed) == 1);

    /* Cache-hit skip flag suppresses duplicate push */
    ev.flags = VDA_EV_FLAG_CACHE_HIT_SKIP;
    assert(vda_ring_enqueue(&ring, &ev) == 1);
    assert(vda_bridge_step(&ctx, 2100000000ULL) == 0);
    assert(mlog.count == 2);
    assert(atomic_load(&ring.telemetry.frames_skipped) == 1);

    /* EMA cold-temperature convergence check (272ms -> 400ms within 5 steps) */
    for (int i = 0; i < 5; ++i) {
        vda_ema_update(&ctx.ema, VDA_WF_DU4, 400000u);
    }
    assert(ctx.ema.ema_du4_us >= 365000u && ctx.ema.ema_du4_us <= 400000u);

    ev.type = VDA_EV_FORCE_FULL;
    for (int pass = 0; pass < 2; ++pass) {
        assert(vda_ring_enqueue(&ring, &ev));
        assert(vda_bridge_step(&ctx, 3000000000ULL) == 1);
        assert(mlog.last_wf == VDA_WF_GC16 && mlog.last_box.y0 == 0 &&
               mlog.last_box.y1 == VDA_PANEL_HEIGHT);
    }
    ev.type = VDA_EV_FRAME_COMMIT;
    ev.flags = 0;
    ev.x = UINT16_MAX;
    assert(vda_ring_enqueue(&ring, &ev));
    assert(!vda_bridge_step(&ctx, 4000000000ULL));

    /* Simulate failed submission, then retry via the mock driver. */
    ev.x = ev.y = 0;
    ctx.submit_cb = NULL;
    ctx.dry_run = 0;
    ctx.fb0_fd = 1; /* stdout is not an EPDC device */
    assert(vda_ring_enqueue(&ring, &ev));
    assert(!vda_bridge_step(&ctx, 5000000000ULL));
    assert(ctx.pending_bbox.valid && ctx.pages_since_flash == 0);
    ctx.submit_cb = mock_submit;
    ctx.dry_run = 1;
    ctx.fb0_fd = -1;
    assert(vda_bridge_step(&ctx, 6000000000ULL));
    assert(ctx.pages_since_flash == 1);
    vda_bridge_destroy(&ctx);
    free(c0); free(c1); free(fb);
    printf("[PASS] test_bridge_ema_twostage_and_coalesce (EMA=%u us, refine=1, coalesced=1)\n",
           ctx.ema.ema_du4_us);
}

static void test_cache_hysteresis_and_rle_snapshot(void) {
    struct VdaEpdcRingPage ring;
    memset(&ring, 0, sizeof(ring));
    vda_ring_init(&ring);

    struct VdaPageCache cache;
    assert(vda_cache_init(&cache, &ring) == 0);
    cache.current_slot = 3;
    cache.prev_slot = 2;
    for (uint32_t i = 0; i < 8u; ++i) cache.slot_valid[i] = 1;

    /* Parse /proc/meminfo */
    assert(vda_parse_mem_available_mb("MemTotal: 502000 kB\nMemAvailable: 73728 kB\n") == 72u);

    /* Hysteresis transitions: 80->8, 50->8 (hold), 40->2, 50->2 (hold), 30->0, 50->0 (hold), 65->8 */
    assert(vda_cache_apply_mem_mb(&cache, 80) == 8);
    assert(vda_cache_apply_mem_mb(&cache, 50) == 8);
    assert(vda_cache_apply_mem_mb(&cache, 40) == 2);
    assert(cache.slot_valid[3] == 1 && cache.slot_valid[2] == 1 && cache.slot_valid[0] == 0);
    assert(vda_cache_apply_mem_mb(&cache, 50) == 2);
    assert(vda_cache_apply_mem_mb(&cache, 30) == 0);
    assert(cache.slot_valid[3] == 0 && cache.slot_valid[2] == 0);
    assert(vda_cache_apply_mem_mb(&cache, 50) == 0);
    assert(vda_cache_apply_mem_mb(&cache, 65) == 8);
    assert(atomic_load(&ring.cache_active_slots) == 8);

    /* v5.1 RLE + dual-CRC32 snapshot save/load roundtrip */
    uint8_t *orig = (uint8_t *)malloc(VDA_Y8_FRAME_SZ);
    uint8_t *rest = (uint8_t *)malloc(VDA_Y8_FRAME_SZ);
    assert(orig && rest);
    memset(orig, 0xFF, VDA_Y8_FRAME_SZ);
    for (size_t i = 0; i < VDA_Y8_FRAME_SZ; i += 97) orig[i] = 0x00; /* Simulated text strokes */

    const char *snap_path = "/tmp/vda_test_v62_snap.bin";
    assert(vda_snap_save(snap_path, orig, VDA_Y8_FRAME_SZ) == 0);
    assert(vda_snap_load(snap_path, rest, VDA_Y8_FRAME_SZ) == 0);
    assert(memcmp(orig, rest, VDA_Y8_FRAME_SZ) == 0);
    assert(vda_snap_save(snap_path, orig, SIZE_MAX) < 0);
    assert(vda_snap_load(snap_path, rest, SIZE_MAX) < 0);
    FILE *bad = fopen(snap_path, "r+b");
    assert(bad && fseek(bad, sizeof(uint32_t), SEEK_SET) == 0);
    assert(fputc(0, bad) == 0 && fclose(bad) == 0);
    assert(vda_snap_load(snap_path, rest, VDA_Y8_FRAME_SZ) < 0);
    unlink(snap_path);

    free(orig); free(rest);
    vda_cache_destroy(&cache);
    printf("[PASS] test_cache_hysteresis_and_rle_snapshot (65/45/35 MB + dual-CRC32 RLE)\n");
}

int main(void) {
    test_ring_mpsc_wraparound();
    test_neon_vs_scalar_bit_exact();
    test_bridge_ema_twostage_and_coalesce();
    test_cache_hysteresis_and_rle_snapshot();
    printf("ALL_V62_CORE_TESTS_PASS\n");
    return 0;
}
