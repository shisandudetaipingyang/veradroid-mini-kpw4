/*
 * src/v62/bridge/sched_prio.c
 * Single-core Cortex-A9 CFS priority gradient enforcer (Section 8.2):
 *   InputDispatcher / vinput : nice -10
 *   WeRead UI Thread         : nice -8
 *   SurfaceFlinger           : nice -6
 *   vda_epdc_bridge          : nice -4
 *   Background / :seg / net  : clamped to nice >= 0 (no +10..+19 starvation)
 * Strictly IDIV_COUNT=0.
 */
#include <sys/resource.h>
#include <sys/time.h>
#include <unistd.h>
#include <stdint.h>

enum VdaSchedRole {
    VDA_ROLE_INPUT          = 0,
    VDA_ROLE_WEREAD_UI      = 1,
    VDA_ROLE_SURFACEFLINGER = 2,
    VDA_ROLE_EPDC_BRIDGE    = 3,
    VDA_ROLE_BACKGROUND     = 4
};

int vda_apply_sched_gradient(int tid, enum VdaSchedRole role) {
    int target_nice = 0;
    switch (role) {
    case VDA_ROLE_INPUT:          target_nice = -10; break;
    case VDA_ROLE_WEREAD_UI:      target_nice = -8;  break;
    case VDA_ROLE_SURFACEFLINGER: target_nice = -6;  break;
    case VDA_ROLE_EPDC_BRIDGE:    target_nice = -4;  break;
    case VDA_ROLE_BACKGROUND:     target_nice = 0;   break;
    default:                      target_nice = 0;   break;
    }
    return setpriority(PRIO_PROCESS, (id_t)tid, target_nice);
}
