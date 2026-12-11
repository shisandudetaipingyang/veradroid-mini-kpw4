/*
 * src/v62/kernel/vda_epdc_fastpath.c
 * VeraDroid-Mini-KPW4 v6.2 Kernel EPDC Fastpath Module (Linux 4.1.15-lab126).
 *
 * Safety guarantees (anti-brick redlines):
 *   1. Passive input_handler listener: NEVER swallows or blocks touch events.
 *   2. Heartbeat watchdog timer: if userspace stops pinging within heartbeat_ttl_ms,
 *      fastpath automatically disables itself and falls back to normal SurfaceFlinger.
 *   3. Single-shot consumption per slot prevents double-fire on rapid taps.
 *   4. Clean unload removes input_handler and miscdevice with zero dangling state.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/init.h>
#include <linux/input.h>
#include <linux/miscdevice.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/spinlock.h>
#include <linux/ktime.h>
#include <linux/timer.h>
#include <linux/jiffies.h>
#include <linux/fb.h>
#include <linux/mxcfb.h>

#include "../include/vda/vda_fastpath_ioctl.h"

#define VDA_FP_DEFAULT_TTL_MS 5000u

extern int mxc_epdc_fb_send_update(struct mxcfb_update_data *upd_data,
                                   struct fb_info *info);

static DEFINE_SPINLOCK(fp_lock);
static struct vda_fp_config fp_cfg;
static struct vda_fp_stats  fp_stats;
static struct timer_list    fp_watchdog;
static int cur_x, cur_y;

static inline bool vda_in_box(int x, int y, const struct vda_fp_hitbox *b) {
    return (x >= b->x_min && x <= b->x_max && y >= b->y_min && y <= b->y_max);
}

static void vda_fp_watchdog_cb(unsigned long data) {
    unsigned long flags;
    (void)data;
    spin_lock_irqsave(&fp_lock, flags);
    if (fp_cfg.enabled) {
        fp_cfg.enabled = 0;
        fp_stats.active = 0;
        fp_stats.watchdog_trips++;
    }
    spin_unlock_irqrestore(&fp_lock, flags);
}

static void vda_fp_arm_watchdog_locked(void) {
    u32 ttl = fp_cfg.heartbeat_ttl_ms ? fp_cfg.heartbeat_ttl_ms : VDA_FP_DEFAULT_TTL_MS;
    mod_timer(&fp_watchdog, jiffies + msecs_to_jiffies(ttl));
}

/* Passive touch event hook: triggers EPDC DMA on cache hit while passing touch through */
static void vda_fp_input_event(struct input_handle *handle,
                               unsigned int type, unsigned int code, int value) {
    unsigned long flags;
    u32 target_phys = 0;
    u32 wf_mode = WAVEFORM_MODE_AUTO;
    struct mxcfb_update_data upd;
    int rc;
    (void)handle;

    if (type == EV_ABS) {
        if (code == ABS_MT_POSITION_X || code == ABS_X)
            cur_x = value;
        else if (code == ABS_MT_POSITION_Y || code == ABS_Y)
            cur_y = value;
        return;
    }

    if (type == EV_KEY && code == BTN_TOUCH && value == 0) {
        spin_lock_irqsave(&fp_lock, flags);
        if (fp_cfg.enabled) {
            if (fp_cfg.next_slot_valid && vda_in_box(cur_x, cur_y, &fp_cfg.next_box)) {
                target_phys = fp_cfg.next_phys_addr;
                wf_mode = fp_cfg.waveform_mode;
                fp_cfg.next_slot_valid = 0;
                fp_stats.hits_next++;
                fp_stats.last_hit_ns = ktime_get_ns();
            } else if (fp_cfg.prev_slot_valid && vda_in_box(cur_x, cur_y, &fp_cfg.prev_box)) {
                target_phys = fp_cfg.prev_phys_addr;
                wf_mode = fp_cfg.waveform_mode;
                fp_cfg.prev_slot_valid = 0;
                fp_stats.hits_prev++;
                fp_stats.last_hit_ns = ktime_get_ns();
            } else {
                fp_stats.misses++;
            }
        }
        spin_unlock_irqrestore(&fp_lock, flags);

        if (target_phys != 0) {
            memset(&upd, 0, sizeof(upd));
            upd.update_region.left   = 0;
            upd.update_region.top    = 0;
            upd.update_region.width  = 1072;
            upd.update_region.height = 1448;
            upd.waveform_mode        = wf_mode;
            upd.update_mode          = UPDATE_MODE_PARTIAL;
            upd.temp                 = TEMP_USE_AMBIENT;
            upd.flags                = EPDC_FLAG_USE_ALT_BUFFER;
            upd.alt_buffer_data.phys_addr         = target_phys;
            upd.alt_buffer_data.width             = 1072;
            upd.alt_buffer_data.height            = 1448;
            upd.alt_buffer_data.alt_update_region = upd.update_region;

            rc = mxc_epdc_fb_send_update(&upd, NULL);
            if (rc != 0) {
                spin_lock_irqsave(&fp_lock, flags);
                fp_stats.last_err = (u32)rc;
                spin_unlock_irqrestore(&fp_lock, flags);
            }
        }
    }
}

static int vda_fp_input_connect(struct input_handler *handler,
                                struct input_dev *dev,
                                const struct input_device_id *id) {
    struct input_handle *handle;
    int err;
    (void)id;

    handle = kzalloc(sizeof(*handle), GFP_KERNEL);
    if (!handle) return -ENOMEM;

    handle->dev = dev;
    handle->handler = handler;
    handle->name = "vda_epdc_fastpath";

    err = input_register_handle(handle);
    if (err) goto err_free;

    err = input_open_device(handle);
    if (err) goto err_unreg;

    return 0;

err_unreg:
    input_unregister_handle(handle);
err_free:
    kfree(handle);
    return err;
}

static void vda_fp_input_disconnect(struct input_handle *handle) {
    input_close_device(handle);
    input_unregister_handle(handle);
    kfree(handle);
}

static const struct input_device_id vda_fp_ids[] = {
    {
        .flags = INPUT_DEVICE_ID_MATCH_EVBIT | INPUT_DEVICE_ID_MATCH_KEYBIT,
        .evbit = { BIT_MASK(EV_KEY) | BIT_MASK(EV_ABS) },
        .keybit = { [BIT_WORD(BTN_TOUCH)] = BIT_MASK(BTN_TOUCH) },
    },
    { }
};
MODULE_DEVICE_TABLE(input, vda_fp_ids);

static struct input_handler vda_fp_handler = {
    .event      = vda_fp_input_event,
    .connect    = vda_fp_input_connect,
    .disconnect = vda_fp_input_disconnect,
    .name       = "vda_epdc_fastpath",
    .id_table   = vda_fp_ids,
};

static long vda_fp_ioctl(struct file *file, unsigned int cmd, unsigned long arg) {
    unsigned long flags;
    struct vda_fp_config tmp;
    struct vda_fp_stats  st;
    (void)file;

    switch (cmd) {
    case VDA_FP_IOC_DISABLE:
        spin_lock_irqsave(&fp_lock, flags);
        fp_cfg.enabled = 0;
        fp_stats.active = 0;
        spin_unlock_irqrestore(&fp_lock, flags);
        del_timer(&fp_watchdog);
        return 0;

    case VDA_FP_IOC_SET_CONFIG:
        if (copy_from_user(&tmp, (void __user *)arg, sizeof(tmp)))
            return -EFAULT;
        spin_lock_irqsave(&fp_lock, flags);
        fp_cfg = tmp;
        fp_stats.active = tmp.enabled ? 1u : 0u;
        if (tmp.enabled) vda_fp_arm_watchdog_locked();
        spin_unlock_irqrestore(&fp_lock, flags);
        if (!tmp.enabled) del_timer(&fp_watchdog);
        return 0;

    case VDA_FP_IOC_HEARTBEAT:
        spin_lock_irqsave(&fp_lock, flags);
        if (fp_cfg.enabled) vda_fp_arm_watchdog_locked();
        spin_unlock_irqrestore(&fp_lock, flags);
        return 0;

    case VDA_FP_IOC_GET_STATS:
        spin_lock_irqsave(&fp_lock, flags);
        st = fp_stats;
        spin_unlock_irqrestore(&fp_lock, flags);
        if (copy_to_user((void __user *)arg, &st, sizeof(st)))
            return -EFAULT;
        return 0;

    default:
        return -ENOTTY;
    }
}

static const struct file_operations vda_fp_fops = {
    .owner          = THIS_MODULE,
    .unlocked_ioctl = vda_fp_ioctl,
};

static struct miscdevice vda_fp_misc = {
    .minor = MISC_DYNAMIC_MINOR,
    .name  = "vda_fastpath",
    .fops  = &vda_fp_fops,
};

static int __init vda_fp_init(void) {
    int err;
    setup_timer(&fp_watchdog, vda_fp_watchdog_cb, 0);

    err = misc_register(&vda_fp_misc);
    if (err) return err;

    err = input_register_handler(&vda_fp_handler);
    if (err) {
        misc_deregister(&vda_fp_misc);
        return err;
    }
    pr_info("vda_epdc_fastpath: loaded (KPW4 4.1.15-lab126)\n");
    return 0;
}

static void __exit vda_fp_exit(void) {
    unsigned long flags;
    spin_lock_irqsave(&fp_lock, flags);
    fp_cfg.enabled = 0;
    fp_stats.active = 0;
    spin_unlock_irqrestore(&fp_lock, flags);
    del_timer_sync(&fp_watchdog);
    input_unregister_handler(&vda_fp_handler);
    misc_deregister(&vda_fp_misc);
    pr_info("vda_epdc_fastpath: unloaded\n");
}

module_init(vda_fp_init);
module_exit(vda_fp_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("VeraDroid-Mini-KPW4");
MODULE_DESCRIPTION("VeraDroid-Mini-KPW4 v6.2 EPDC Kernel Fastpath");
