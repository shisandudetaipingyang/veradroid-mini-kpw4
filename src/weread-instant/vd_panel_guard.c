/*
 * vd_panel_guard.c — Non-Stuck Top Swipe-Down Panel State Machine implementation.
 * Zero hardware integer division (Cortex-A9 IDIV_COUNT == 0), zero heap allocation.
 */
#include "vd_panel_guard.h"
#include <string.h>

void vdp_init(vd_panel_guard_t *g)
{
    if (!g) return;
    memset(g, 0, sizeof(*g));
    g->state = VDP_ST_CLOSED;
    g->last_trigger_ms = -100000;
}

uint32_t vdp_on_swipe_down(vd_panel_guard_t *g, int64_t now_ms)
{
    if (!g) return VDP_ACT_NONE;
    uint32_t act = VDP_ACT_NONE;

    /* Always cancel any leaked touch contact and unfreeze EPD immediately */
    if (g->touch_active) {
        g->touch_active = 0;
        act |= VDP_ACT_CANCEL_TOUCH;
    }
    if (g->scroll_on || g->frozen) {
        g->scroll_on = 0;
        g->frozen = 0;
        g->unfreezes++;
    }
    act |= VDP_ACT_EPD_UNFREEZE;

    /* Debounce rapid double-swipes so two action.sh panel processes never race */
    if (now_ms - g->last_trigger_ms < VDP_DEBOUNCE_MS) {
        g->debounced++;
        return act;
    }
    g->last_trigger_ms = now_ms;
    g->triggers++;

    if (g->state == VDP_ST_OPEN) {
        g->state = VDP_ST_CLOSING;
    } else {
        g->state = VDP_ST_OPENING;
    }
    g->state_since_ms = now_ms;
    act |= VDP_ACT_SEND_PANEL;
    return act;
}

void vdp_on_ack(vd_panel_guard_t *g, int panel_is_open, int64_t now_ms)
{
    if (!g) return;
    g->state = panel_is_open ? VDP_ST_OPEN : VDP_ST_CLOSED;
    g->state_since_ms = now_ms;
}

uint32_t vdp_tick(vd_panel_guard_t *g, int64_t now_ms)
{
    if (!g) return VDP_ACT_NONE;
    int64_t elapsed = now_ms - g->state_since_ms;

    if ((g->state == VDP_ST_OPENING || g->state == VDP_ST_CLOSING) &&
        elapsed >= VDP_STUCK_MS) {
        /* HostService LMK-killed or wedged: self-heal instead of staying stuck! */
        g->state = VDP_ST_RECOVERING;
        g->state_since_ms = now_ms;
        g->scroll_on = 0;
        g->frozen = 0;
        g->recoveries++;
        return VDP_ACT_EPD_UNFREEZE | VDP_ACT_SELF_HEAL;
    }
    if (g->state == VDP_ST_RECOVERING && elapsed >= VDP_RECOVER_MAX_MS) {
        /* Bounded convergence: never stay in RECOVERING forever */
        g->state = VDP_ST_CLOSED;
        g->state_since_ms = now_ms;
        return VDP_ACT_EPD_UNFREEZE;
    }
    return VDP_ACT_NONE;
}
