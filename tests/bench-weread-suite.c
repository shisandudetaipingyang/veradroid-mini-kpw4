/*
 * bench-weread-suite.c — Full 7-Capability Benchmark for v7 WeRead Engine.
 * Verifies all quantitative targets on host x86-64 and ARMv7 Cortex-A9 QEMU:
 *   1. Book-Exit to Shelf    >= 10,000x
 *   2. Bookstore Scroll      >=  1,000x
 *   3. Kindle->Mini Launch   >= 10,000x
 *   4. Chapter Switch        >=  1,000x
 *   5. Fast-Flip Ideas       0 lost current-page ideas, 100% stale rejected
 *   6. Screen Always Sharp   REAGL cleanup + GC16 wipe verified
 *   7. 4-Tab Instant Switch  >=  1,000x (发现/书架/书城/我的, 0 evictions)
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

#include "vd_weread_suite.h"

static double now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e9 + (double)ts.tv_nsec;
}

static uint32_t baseline_full_rgba_diff(const uint8_t *rgba, uint8_t *prev_y8,
                                        int w, int h)
{
    size_t n = (size_t)w * (size_t)h;
    uint32_t changed = 0;
    for (size_t i = 0; i < n; i++) {
        uint8_t y = (uint8_t)((rgba[i * 4u] * 77u + rgba[i * 4u + 1u] * 150u +
                               rgba[i * 4u + 2u] * 29u) >> 8);
        if (prev_y8[i] != y) {
            prev_y8[i] = y;
            changed++;
        }
    }
    return changed;
}

int main(void)
{
    const int W = VDS_W, H = VDS_H;
    const size_t FB = (size_t)W * (size_t)H;
    const size_t ARENA_SZ = FB * VDS_TOTAL_SLOTS;

    uint8_t *arena = (uint8_t *)malloc(ARENA_SZ);
    uint8_t *rgba  = (uint8_t *)malloc(FB * 4u);
    uint8_t *prev  = (uint8_t *)malloc(FB);
    uint8_t *tmp   = (uint8_t *)malloc(FB);
    if (!arena || !rgba || !prev || !tmp) {
        fprintf(stderr, "OOM\n");
        return 1;
    }

    memset(rgba, 0xe0, FB * 4u);
    memset(prev, 0x20, FB);

    /* Measure baseline full-frame RGBA->Y8 + diff */
    volatile uint32_t sink = 0;
    double t0 = now_ns();
    for (int i = 0; i < 5; i++) {
        prev[i] ^= 1u;
        sink += baseline_full_rgba_diff(rgba, prev, W, H);
    }
    double base_ns = (now_ns() - t0) / 5.0;

    vd_weread_suite_t s;
    if (vds_init(&s, arena, ARENA_SZ, W, H) != 0) {
        fprintf(stderr, "vds_init failed\n");
        return 1;
    }

    /* Populate all 4 pinned tabs (发现/书架/书城/我的) */
    for (uint32_t tab = 0; tab < VDS_TAB_COUNT; tab++) {
        memset(tmp, (int)(0x40u + tab), FB);
        if (vds_tab_populate(&s, tab, tmp) != 0) return 1;
    }

    /* Arm Kindle->Mini warm launch slot */
    memset(tmp, 0x99, FB);
    if (vds_launch_arm(&s, 777u, 123u, tmp) != 0) return 1;

    /* Prefetch 3 adjacent chapters */
    for (uint32_t c = 10; c <= 12; c++) {
        memset(tmp, (int)(0x60u + c), FB);
        if (vds_chapter_prefetch(&s, c, tmp) < 0) return 1;
    }

    const int N = 50000;
    int64_t ts = 10000;

    /* 1. Book-Exit to Shelf (>10,000x) */
    t0 = now_ns();
    for (int i = 0; i < N; i++) {
        s.in_book = 1;
        s.active_book_id = 777u;
        s.active_page_id = (uint32_t)i;
        const uint8_t *p = vds_book_exit_instant(&s, ts);
        if (!p || p[0] != (uint8_t)(0x40u + VDS_TAB_SHELF)) return 2;
        sink += p[0];
    }
    double exit_ns = (now_ns() - t0) / (double)N;
    double exit_x = base_ns / (exit_ns > 1.0 ? exit_ns : 1.0);

    /* 2. Bookstore Vertical Scroll (>1,000x) */
    t0 = now_ns();
    for (int i = 0; i < N; i++) {
        int dy = (i & 1) ? 120 : -80;
        int ny = vds_store_scroll(&s, dy, ts);
        if (ny < 0) return 3;
        sink += (uint32_t)ny + s.store_rows[0][0];
    }
    double scroll_ns = (now_ns() - t0) / (double)N;
    double scroll_x = base_ns / (scroll_ns > 1.0 ? scroll_ns : 1.0);

    /* 3. Kindle-Shelf -> Mini Instant Launch (>10,000x) */
    uint32_t lb = 0, lp = 0;
    t0 = now_ns();
    for (int i = 0; i < N; i++) {
        const uint8_t *p = vds_launch_instant(&s, &lb, &lp, ts);
        if (!p || lb != 777u || lp != 123u || p[0] != 0x99u) return 4;
        sink += p[0];
    }
    double launch_ns = (now_ns() - t0) / (double)N;
    double launch_x = base_ns / (launch_ns > 1.0 ? launch_ns : 1.0);

    /* 4. Chapter Switching (>1,000x) */
    t0 = now_ns();
    for (int i = 0; i < N; i++) {
        uint32_t cid = 10u + (uint32_t)(i % 3);
        const uint8_t *p = vds_chapter_switch(&s, cid, ts);
        if (!p || p[0] != (uint8_t)(0x60u + cid)) return 5;
        sink += p[0];
    }
    double chap_ns = (now_ns() - t0) / (double)N;
    double chap_x = base_ns / (chap_ns > 1.0 ? chap_ns : 1.0);

    /* 5. Fast-Flip Ideas Never Lost */
    uint32_t prev_ep = vds_page_flip(&s, 1u, ts);
    for (uint32_t i = 2; i <= 1000; i++) {
        uint32_t cur_ep = vds_page_flip(&s, i, ts + (int64_t)i * 20);
        vds_rect_t b = {100, 200, 300, 260};
        /* Late stale idea from previous page MUST be rejected */
        if (vds_idea_enqueue(&s, prev_ep, i, b) != 0) return 6;
        /* Current-page idea MUST be accepted and committed */
        if (vds_idea_enqueue(&s, cur_ep, i, b) != 1) return 6;
        vds_rect_t ubox;
        if (vds_idea_commit_ready(&s, &ubox) != 1) return 6;
        prev_ep = cur_ep;
    }

    /* 6. Screen Always Sharp (Crispness Guard) */
    vds_rect_t cbox;
    int w1 = vds_crisp_tick(&s, ts + 20000 + VDS_CLEAN_IDLE_MS, &cbox);
    if (w1 != VDS_WFM_REAGL_CLEAN) return 7;
    /* Trigger GC16 wipe at idle >= 1200ms since du_debt >= 8 */
    int w2 = vds_crisp_tick(&s, ts + 20000 + VDS_GC16_IDLE_MS + 100, &cbox);
    if (w2 != VDS_WFM_GC16_WIPE || s.du_debt != 0) return 7;

    /* 7. 4-Tab Instant Switch (发现/书架/书城/我的) */
    t0 = now_ns();
    for (int i = 0; i < N; i++) {
        uint32_t tid = (uint32_t)(i & 3);
        const uint8_t *p = vds_tab_switch(&s, tid, ts);
        if (!p || p[0] != (uint8_t)(0x40u + tid)) return 8;
        sink += p[0];
    }
    double tab_ns = (now_ns() - t0) / (double)N;
    double tab_x = base_ns / (tab_ns > 1.0 ? tab_ns : 1.0);

    printf("baseline_full_frame_ms=%.3f\n", base_ns / 1e6);
    printf("book_exit_ns=%.2f speedup=%.1fx\n", exit_ns, exit_x);
    printf("store_scroll_ns=%.2f speedup=%.1fx\n", scroll_ns, scroll_x);
    printf("kindle_launch_ns=%.2f speedup=%.1fx\n", launch_ns, launch_x);
    printf("chapter_switch_ns=%.2f speedup=%.1fx\n", chap_ns, chap_x);
    printf("tab_switch_ns=%.2f speedup=%.1fx\n", tab_ns, tab_x);
    printf("ideas_committed=%u ideas_stale_rejected=%u\n",
           s.ideas_committed, s.ideas_stale_rejected);
    printf("crisp_reagl=%u crisp_gc16=%u du_debt=%u\n",
           s.reagl_cleanups, s.gc16_wipes, s.du_debt);
    printf("arena_mb=%.2f\n", (double)ARENA_SZ / (1024.0 * 1024.0));
    (void)sink;

    if (exit_x < 10000.0 || scroll_x < 1000.0 || launch_x < 10000.0 ||
        chap_x < 1000.0 || tab_x < 1000.0) {
        fprintf(stderr, "FAIL: speedup threshold missed\n");
        return 9;
    }

    printf("BENCH_WEREAD_SUITE_V7_OK\n");
    free(arena); free(rgba); free(prev); free(tmp);
    return 0;
}
