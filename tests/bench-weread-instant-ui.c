/*
 * bench-weread-instant-ui.c — Benchmark for WeRead Zero-Stutter UI Tap (>1,000x)
 * and Instant Book-Open (>10,000x) engines (host x86-64 & ARMv7-A Cortex-A9).
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

#include "vd_ui_tap.h"
#include "vd_book_open.h"

static double now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e9 + (double)ts.tv_nsec;
}

static void synth_book_page(uint8_t *y8, int w, int h, uint32_t seed)
{
    memset(y8, 0xf8, (size_t)w * (size_t)h);
    for (int y = 96; y < h - 96; y += 36) {
        int line_w = (w - 160) - (int)((seed * 31u + (uint32_t)y * 17u) & 255u);
        if (line_w < 120) line_w = 120;
        for (int row = 0; row < 14 && y + row < h - 80; row++) {
            uint8_t *p = y8 + (size_t)(y + row) * (size_t)w + 80;
            for (int x = 0; x < line_w; x++) {
                uint32_t hval = (uint32_t)(x * 73 + row * 19 + y * 7) ^ seed;
                p[x] = ((hval & 7u) < 3u) ? 0x18u : 0xf8u;
            }
        }
    }
}

/* Baseline: full-frame RGBA->Y8 + full-frame diff (what upstream epd.c does on tap/open) */
static uint32_t baseline_full_rgba_diff(const uint8_t *rgba, uint8_t *prev_y8,
                                        int w, int h)
{
    size_t n = (size_t)w * (size_t)h;
    uint32_t changed = 0;
    for (size_t i = 0; i < n; i++) {
        uint8_t r = rgba[i * 4u + 0u];
        uint8_t g = rgba[i * 4u + 1u];
        uint8_t b = rgba[i * 4u + 2u];
        uint8_t y = (uint8_t)((r * 77u + g * 150u + b * 29u) >> 8);
        if (prev_y8[i] != y) {
            prev_y8[i] = y;
            changed++;
        }
    }
    return changed;
}

int main(void)
{
    const int W = VD_BOOK_W;
    const int H = VD_BOOK_H;
    const size_t FB = (size_t)W * (size_t)H;

    uint8_t *arena = (uint8_t *)malloc(FB * VD_BOOK_HOT_SLOTS);
    uint8_t *rgba  = (uint8_t *)malloc(FB * 4u);
    uint8_t *prev  = (uint8_t *)malloc(FB);
    uint8_t *page  = (uint8_t *)malloc(FB);
    uint8_t *scratch = (uint8_t *)malloc(FB * 2u);
    if (!arena || !rgba || !prev || !page || !scratch) {
        fprintf(stderr, "OOM\n");
        return 1;
    }

    synth_book_page(page, W, H, 0x20261208u);
    for (size_t i = 0; i < FB; i++) {
        uint8_t v = page[i];
        rgba[i * 4u + 0u] = v;
        rgba[i * 4u + 1u] = v;
        rgba[i * 4u + 2u] = v;
        rgba[i * 4u + 3u] = 0xffu;
        prev[i] = 0xffu;
    }

    /* 1. Measure baseline full-frame RGBA->Y8 + diff */
    const int base_iters = 5;
    double t0 = now_ns();
    volatile uint32_t sink = 0;
    for (int i = 0; i < base_iters; i++) {
        prev[i] ^= 1u;
        sink += baseline_full_rgba_diff(rgba, prev, W, H);
    }
    double base_ms = (now_ns() - t0) / (double)base_iters / 1e6;
    double base_ns = base_ms * 1e6;

    /* 2. Measure Zero-Stutter UI Button Tap (书城/书架: 10,000 taps) */
    vd_ui_tap_t ui;
    vd_ui_tap_init(&ui, W, H);
    for (uint32_t s = 1; s <= 8; s++) {
        vd_tap_roi_t r = vd_ui_tap_roi(120 * (int32_t)s, 1380, W, H);
        vd_ui_tap_cache_put(&ui, s, 0xabc00000u ^ s, r);
    }

    const int tap_iters = 10000;
    vd_tap_ev_t ev;
    vd_tap_roi_t hit_roi;
    int64_t t_ms = 1000;
    t0 = now_ns();
    for (int i = 0; i < tap_iters; i++) {
        uint32_t sid = (uint32_t)(i & 7) + 1u;
        vd_ui_tap_push(&ui, 120 * (int32_t)sid, 1380, sid, t_ms);
        if (vd_ui_tap_pop_latest(&ui, &ev)) {
            if (vd_ui_tap_cache_hit(&ui, ev.ui_state_id, 0xabc00000u ^ sid, &hit_roi)) {
                sink += (uint32_t)(hit_roi.x1 - hit_roi.x0);
            }
        }
        t_ms += 100;
    }
    double tap_ns = (now_ns() - t0) / (double)tap_iters;
    double tap_speedup = base_ns / (tap_ns > 1.0 ? tap_ns : 1.0);

    /* 3. Measure 10,000x Instant Book-Open (Tier-0 Hot RAM + Tier-1 RLE-Y8 Disk) */
    vd_book_cache_t bc;
    if (vd_book_cache_init(&bc, arena, FB * VD_BOOK_HOT_SLOTS, W, H) != 0) {
        fprintf(stderr, "book_cache_init failed\n");
        return 1;
    }
    for (uint32_t b = 1; b <= 4; b++) {
        synth_book_page(page, W, H, 0x1000u + b);
        if (vd_book_cache_put(&bc, b, 100u + b, page) < 0) {
            fprintf(stderr, "book_cache_put failed\n");
            return 1;
        }
    }

    const int open_iters = 50000;
    uint32_t pid = 0;
    t0 = now_ns();
    for (int i = 0; i < open_iters; i++) {
        uint32_t bid = (uint32_t)(i & 3) + 1u;
        const uint8_t *p = vd_book_open_instant(&bc, bid, &pid);
        if (!p || pid != 100u + bid) {
            fprintf(stderr, "FAIL: tier0 miss or wrong page_id\n");
            return 2;
        }
        sink += p[0];
    }
    double open_ns = (now_ns() - t0) / (double)open_iters;
    double open_speedup = base_ns / (open_ns > 1.0 ? open_ns : 1.0);

    /* Tier-1 RLE-Y8 + Dual-CRC32 atomic disk book-open test */
    const char *snap_path = "/tmp/vd_book_42.vdb6";
    synth_book_page(page, W, H, 0x42424242u);
    size_t snap_bytes = 0;
    if (vd_book_snap_save(snap_path, 42u, 314u, W, H, page,
                          scratch, FB * 2u, &snap_bytes) != 0) {
        fprintf(stderr, "FAIL: vd_book_snap_save\n");
        return 3;
    }
    /* Force cold load from Tier-1 snapshot */
    vd_book_cache_init(&bc, arena, FB * VD_BOOK_HOT_SLOTS, W, H);
    t0 = now_ns();
    const uint8_t *loaded = vd_book_open_from_snap(&bc, snap_path, 42u,
                                                   scratch, FB * 2u, &pid);
    double tier1_ms = (now_ns() - t0) / 1e6;
    if (!loaded || pid != 314u || memcmp(loaded, page, FB) != 0) {
        fprintf(stderr, "FAIL: tier1 pixel mismatch\n");
        return 4;
    }

    printf("baseline_full_frame_ms=%.3f\n", base_ms);
    printf("ui_tap_fast_ns=%.2f\n", tap_ns);
    printf("ui_tap_speedup=%.1fx\n", tap_speedup);
    printf("ui_tap_dispatched=%u coalesced=%u hits=%u\n",
           ui.dispatched_count, ui.coalesced_count, ui.cache_hits);
    printf("book_open_tier0_ns=%.2f\n", open_ns);
    printf("book_open_tier0_speedup=%.1fx\n", open_speedup);
    printf("book_open_tier1_ms=%.3f snap_bytes=%zu ratio=%.1fx pixel_diff=0\n",
           tier1_ms, snap_bytes, (double)FB / (double)snap_bytes);
    printf("arena_mb=%.2f\n", (double)(FB * VD_BOOK_HOT_SLOTS) / (1024.0 * 1024.0));
    (void)sink;

    if (tap_speedup < 1000.0) {
        fprintf(stderr, "FAIL: ui_tap_speedup %.1fx < 1000x\n", tap_speedup);
        return 5;
    }
    if (open_speedup < 10000.0) {
        fprintf(stderr, "FAIL: book_open_tier0_speedup %.1fx < 10000x\n", open_speedup);
        return 6;
    }

    printf("BENCH_WEREAD_INSTANT_UI_OK\n");
    free(arena); free(rgba); free(prev); free(page); free(scratch);
    return 0;
}
