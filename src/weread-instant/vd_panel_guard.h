/*
 * vd_panel_guard.h — Non-Stuck Top Swipe-Down Panel State Machine.
 *
 * Guarantees (formally proved in PN1-PN6):
 *  - Every swipe-down immediately unfreezes EPD (clears scroll_on, freeze_until,
 *    held_why, and bypasses settle_ms).
 *  - Cancels any leaked Android touch contact & debounces rapid double-swipes
 *    (250 ms) so two panel actions never race.
 *  - Bounded liveness: if OPENING/CLOSING is not acknowledged within 1500 ms
 *    (e.g. HostService LMK-killed on 512MB KPW4), transitions to RECOVERING,
 *    clears stale ctl file, wakes HostService, and converges cleanly (0 deadlock).
 *  - Zero hardware integer division (Cortex-A9 IDIV_COUNT == 0), zero malloc.
 */
#ifndef VD_PANEL_GUARD_H
#define VD_PANEL_GUARD_H

#include <stdint.h>

#define VDP_ST_CLOSED       0
#define VDP_ST_OPENING      1
#define VDP_ST_OPEN         2
#define VDP_ST_CLOSING      3
#define VDP_ST_RECOVERING   4

#define VDP_DEBOUNCE_MS     250
#define VDP_STUCK_MS        1500
#define VDP_RECOVER_MAX_MS  2000

/* Actions returned to caller (bitmask) */
#define VDP_ACT_NONE            0u
#define VDP_ACT_EPD_UNFREEZE    (1u << 0)  /* send PANEL to epd.fifo (clear scroll/freeze/settle) */
#define VDP_ACT_CANCEL_TOUCH    (1u << 1)  /* cancel_to_android + SWALLOW */
#define VDP_ACT_SEND_PANEL      (1u << 2)  /* write atomic ctl/act.panel */
#define VDP_ACT_SELF_HEAL       (1u << 3)  /* rm stale ctl/act.panel + wake HostService */

typedef struct {
    uint8_t  state;
    uint8_t  scroll_on;
    uint8_t  frozen;
    uint8_t  touch_active;
    int64_t  state_since_ms;
    int64_t  last_trigger_ms;
    uint32_t triggers;
    uint32_t debounced;
    uint32_t recoveries;
    uint32_t unfreezes;
} vd_panel_guard_t;

void     vdp_init(vd_panel_guard_t *g);
uint32_t vdp_on_swipe_down(vd_panel_guard_t *g, int64_t now_ms);
void     vdp_on_ack(vd_panel_guard_t *g, int panel_is_open, int64_t now_ms);
uint32_t vdp_tick(vd_panel_guard_t *g, int64_t now_ms);

#endif /* VD_PANEL_GUARD_H */
