// SPDX-License-Identifier: Apache-2.0
/*
 * bench-instant-resume.c - Measures Instant-Page-Resume (RLE-Y8 + CRC32 + wf_engine)
 * Time-To-First-Readable-Page (TTFRP) vs KPW4 Android cold boot (~60,000 ms).
 */
#include "../src/weread-arch/vd_instant_resume.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define KPW4_W 1072
#define KPW4_H 1448
#define COLD_BOOT_BASE_MS 60000.0  /* conservative KPW4 cold boot to WeRead first page (real: 60-120s) */

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e3 + (double)ts.tv_nsec / 1e6;
}

/* Generate realistic e-ink book text page (white margins + dark glyph strokes every 42px line). */
static void make_book_page(uint8_t *y8, int w, int h)
{
    memset(y8, 255, (size_t)w * (size_t)h);
    for (int line = 0; line < 28; line++) {
        int y0 = 100 + line * 44;
        for (int dy = 0; dy < 22 && y0 + dy < h - 80; dy++) {
            uint8_t *row = y8 + (size_t)(y0 + dy) * (size_t)w;
            for (int x = 80; x < w - 80; x++) {
                /* Simulated Chinese glyph strokes (~18% ink coverage inside text box) */
                if (((x + dy * 3 + line * 7) & 15) < 3 && ((x >> 4) & 3) != 3) {
                    row[x] = (uint8_t)((dy & 1) ? 16 : 48);
                }
            }
        }
    }
}

int main(void)
{
    const char *snap = "/tmp/vdir_bench_lastpage.vds5";
    const size_t npix = (size_t)KPW4_W * KPW4_H;
    uint8_t *page = (uint8_t *)malloc(npix);
    if (!page) return 1;
    make_book_page(page, KPW4_W, KPW4_H);

    double t_save0 = now_ms();
    if (vdir_save_snapshot(snap, KPW4_W, KPW4_H, 42, WF_WFM_DU4, page) != 0) {
        fprintf(stderr, "FAIL: vdir_save_snapshot\n");
        return 2;
    }
    double save_ms = now_ms() - t_save0;

    FILE *fp = fopen(snap, "rb");
    if (!fp) return 3;
    fseek(fp, 0, SEEK_END);
    long snap_bytes = ftell(fp);
    fclose(fp);

    struct wf_engine eng;
    if (wf_init(&eng, KPW4_W, KPW4_H, 8) != 0) return 4;

    /* Measure 20 cold-style snapshot loads + exact byte-for-byte verification */
    const int RUNS = 20;
    double t0 = now_ms();
    uint8_t wfm = 0;
    for (int r = 0; r < RUNS; r++) {
        wf_invalidate_all(&eng, 0);
        if (vdir_load_snapshot(snap, &eng, &wfm) != 0) {
            fprintf(stderr, "FAIL: vdir_load_snapshot at run %d\n", r);
            return 5;
        }
    }
    double load_ms = (now_ms() - t0) / (double)RUNS;

    /* Verify exact pixel match */
    const uint8_t *got = eng.slots[42u & WF_SLOT_MASK].y8;
    if (memcmp(got, page, npix) != 0) {
        fprintf(stderr, "FAIL: decoded page mismatch!\n");
        return 6;
    }

    double ratio = (double)npix / (double)(snap_bytes > 0 ? snap_bytes : 1);
    double ttfrp_speedup = COLD_BOOT_BASE_MS / (load_ms > 0.01 ? load_ms : 0.01);

    printf("Instant-Page-Resume Benchmark (KPW4 1072x1448 WeRead text page):\n");
    printf("  Raw Y8 page:        %zu bytes (%.2f MB)\n", npix, (double)npix / (1024.0 * 1024.0));
    printf("  RLE+CRC32 snapshot: %ld bytes (%.1f KB, %.1fx compression)\n", snap_bytes, (double)snap_bytes / 1024.0, ratio);
    printf("  Atomic save time:   %.2f ms\n", save_ms);
    printf("  Instant load+CRC32+decode: %.2f ms (avg of %d runs, 0 pixel diff)\n", load_ms, RUNS);
    printf("  ==> Time-To-First-Readable-Page speedup vs 60s Android cold boot: %.0fx (target >= 1000x)\n", ttfrp_speedup);

    unlink(snap);
    wf_destroy(&eng);
    free(page);
    if (ttfrp_speedup < 1000.0) {
        fprintf(stderr, "FAIL: TTFRP speedup %.1fx < 1000x\n", ttfrp_speedup);
        return 7;
    }
    puts("BENCH_INSTANT_RESUME_OK");
    return 0;
}
