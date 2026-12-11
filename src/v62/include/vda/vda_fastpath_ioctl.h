#ifndef VDA_FASTPATH_IOCTL_H
#define VDA_FASTPATH_IOCTL_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define VDA_FASTPATH_DEV      "/dev/vda_fastpath"
#define VDA_FP_MAGIC          'V'
#define VDA_FP_SLOT_COUNT     2u          /* 0=next page, 1=prev page (kernel-owned DMA) */
#define VDA_FP_SLOT_SIZE      (1072u * 1448u)

struct vda_fp_hitbox {
    __u16 x_min;
    __u16 x_max;
    __u16 y_min;
    __u16 y_max;
};

/*
 * Security: userspace NEVER passes raw physical addresses.
 * Kernel allocates 2 coherent DMA buffers (VDA_FP_SLOT_COUNT * VDA_FP_SLOT_SIZE)
 * exposed to userspace via mmap(/dev/vda_fastpath). Userspace only sets valid flags.
 */
struct vda_fp_config {
    __u32 enabled;            /* 1=enable kernel fastpath, 0=fallback to SF */
    __u32 next_slot_valid;    /* Kernel DMA slot 0 (next page) populated */
    __u32 prev_slot_valid;    /* Kernel DMA slot 1 (prev page) populated */
    __u32 waveform_mode;      /* Recommended waveform (e.g. WAVEFORM_MODE_DU4 = 7) */
    __u32 ema_duration_ms;    /* Current temperature-calibrated EMA duration */
    __u32 heartbeat_ttl_ms;   /* Safety watchdog TTL (auto-disable if expired) */
    struct vda_fp_hitbox next_box; /* Right-side page-forward hitbox */
    struct vda_fp_hitbox prev_box; /* Left-side page-back hitbox */
};

struct vda_fp_stats {
    __u64 hits_next;
    __u64 hits_prev;
    __u64 misses;
    __u64 watchdog_trips;
    __u64 last_hit_ns;
    __u32 active;
    __u32 last_err;
};

#define VDA_FP_IOC_SET_CONFIG _IOW(VDA_FP_MAGIC, 1, struct vda_fp_config)
#define VDA_FP_IOC_DISABLE    _IO(VDA_FP_MAGIC, 2)
#define VDA_FP_IOC_HEARTBEAT  _IO(VDA_FP_MAGIC, 3)
#define VDA_FP_IOC_GET_STATS  _IOR(VDA_FP_MAGIC, 4, struct vda_fp_stats)

#endif /* VDA_FASTPATH_IOCTL_H */
