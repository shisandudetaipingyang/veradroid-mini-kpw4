/*
 * src/v62/kernel/vda_epdc_fastpath.c
 * VeraDroid-Mini-KPW4 v6.2 Kernel EPDC Fastpath Module (Linux 4.1.15-lab126).
 *
 * Production safety fixes (post-audit):
 *   1. ZERO atomic-context sleep: input_event only snapshots slot & schedules work_struct
 *      on a dedicated high-priority workqueue; mxc_epdc_fb_send_update runs in process context.
 *   2. ZERO untrusted user phys_addr: kernel allocates 2 coherent DMA buffers via
 *      dma_alloc_coherent() and exposes them via mmap(/dev/vda_fastpath).
 *   3. Safe symbol resolution: uses symbol_get(mxc_epdc_fb_send_update) + registered_fb[0]
 *      so insmod fails cleanly if symbol is absent rather than breaking kernel link.
 *   4. Heartbeat watchdog timer + single-shot slot consumption + passive input_handler.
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
#include <linux/workqueue.h>
#include <linux/dma-mapping.h>
#include <linux/fb.h>
#include <linux/mxcfb.h>

#include "../include/vda/vda_fastpath_ioctl.h"

#define VDA_FP_DEFAULT_TTL_MS 5000u
#define VDA_FP_DMA_TOTAL_SZ   PAGE_ALIGN(VDA_FP_SLOT_COUNT * VDA_FP_SLOT_SIZE)

extern int mxc_epdc_fb_send_update(struct mxcfb_update_data *, struct fb_info *);
extern int mxc_epdc_fb_wait_update_complete(struct mxcfb_update_marker_data *,
                                            struct fb_info *);

static DEFINE_SPINLOCK(fp_lock);
static struct vda_fp_config  fp_cfg;
static struct vda_fp_stats   fp_stats;
static struct timer_list     fp_watchdog;
static struct workqueue_struct *fp_wq;
static struct work_struct    fp_work;
static int cur_x, cur_y;

/* Kernel-owned DMA buffers (never trust user-provided physical addresses) */
static void      *fp_dma_cpu;
static dma_addr_t fp_dma_phys;
static u32        fp_pending_slot;
static u32        fp_pending_wfm;
static bool       fp_work_pending;
static typeof(&mxc_epdc_fb_send_update) fp_send_update_fn;
static typeof(&mxc_epdc_fb_wait_update_complete) fp_wait_update_fn;
/* Single worker owns these until the queue is drained. Avoid bridge markers. */
static u32 fp_next_marker = 0x80000000u;
static u32 fp_last_marker;

static inline bool vda_in_box(int x, int y, const struct vda_fp_hitbox *b) {
    return (x >= b->x_min && x <= b->x_max && y >= b->y_min && y <= b->y_max);
}

static void vda_fp_watchdog_cb(unsigned long data) {
    unsigned long flags;
    (void)data;
    spin_lock_irqsave(&fp_lock, flags);
    /* A racing heartbeat may have rearmed the timer before we took fp_lock. */
    if (fp_cfg.enabled && !timer_pending(&fp_watchdog)) {
        fp_work_pending = false;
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

/* Process-context worker: safely calls mxc_epdc_fb_send_update without sleeping in IRQ */
static void vda_fp_work_fn(struct work_struct *w) {
    unsigned long flags;
    u32 slot, wfm;
    bool run = false;
    struct mxcfb_update_data upd;
    struct fb_info *info = registered_fb[0];
    int rc;
    (void)w;

    spin_lock_irqsave(&fp_lock, flags);
    if (fp_work_pending) {
        slot = fp_pending_slot;
        wfm  = fp_pending_wfm;
        fp_work_pending = false;
        run = true;
    }
    spin_unlock_irqrestore(&fp_lock, flags);

    if (!run || !fp_dma_phys || !fp_send_update_fn || !info)
        return;

    memset(&upd, 0, sizeof(upd));
    upd.update_region.left   = 0;
    upd.update_region.top    = 0;
    upd.update_region.width  = 1072;
    upd.update_region.height = 1448;
    upd.waveform_mode        = wfm;
    upd.update_mode          = UPDATE_MODE_PARTIAL;
    upd.temp                 = TEMP_USE_AMBIENT;
    upd.flags                = EPDC_FLAG_USE_ALT_BUFFER;
    upd.alt_buffer_data.phys_addr         = (u32)(fp_dma_phys + (slot * VDA_FP_SLOT_SIZE));
    upd.alt_buffer_data.width             = 1072;
    upd.alt_buffer_data.height            = 1448;
    upd.alt_buffer_data.alt_update_region = upd.update_region;

    if (++fp_next_marker == 0)
        fp_next_marker = 0x80000001u;
    upd.update_marker = fp_next_marker;
    rc = fp_send_update_fn(&upd, info);
    if (rc == 0) {
        fp_last_marker = upd.update_marker;
    } else {
        spin_lock_irqsave(&fp_lock, flags);
        fp_stats.last_err = (u32)rc;
        spin_unlock_irqrestore(&fp_lock, flags);
    }
}

/* Atomic-context passive touch hook: NEVER sleeps, only queues work_struct */
static void vda_fp_input_event(struct input_handle *handle,
                               unsigned int type, unsigned int code, int value) {
    unsigned long flags;
    bool schedule = false;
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
        if (fp_cfg.enabled && !fp_work_pending) {
            if (fp_cfg.next_slot_valid && vda_in_box(cur_x, cur_y, &fp_cfg.next_box)) {
                fp_pending_slot = 0u;
                fp_pending_wfm  = fp_cfg.waveform_mode;
                fp_cfg.next_slot_valid = 0;
                fp_work_pending = true;
                fp_stats.hits_next++;
                fp_stats.last_hit_ns = ktime_get_ns();
                schedule = true;
            } else if (fp_cfg.prev_slot_valid && vda_in_box(cur_x, cur_y, &fp_cfg.prev_box)) {
                fp_pending_slot = 1u;
                fp_pending_wfm  = fp_cfg.waveform_mode;
                fp_cfg.prev_slot_valid = 0;
                fp_work_pending = true;
                fp_stats.hits_prev++;
                fp_stats.last_hit_ns = ktime_get_ns();
                schedule = true;
            } else {
                fp_stats.misses++;
            }
        }
        spin_unlock_irqrestore(&fp_lock, flags);

        if (schedule && fp_wq)
            queue_work(fp_wq, &fp_work);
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

static int vda_fp_mmap(struct file *file, struct vm_area_struct *vma) {
    size_t sz = vma->vm_end - vma->vm_start;
    (void)file;
    if (!fp_dma_cpu || sz > VDA_FP_DMA_TOTAL_SZ)
        return -EINVAL;
    return dma_mmap_coherent(NULL, vma, fp_dma_cpu, fp_dma_phys, sz);
}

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
        fp_work_pending = false;
        del_timer(&fp_watchdog);
        spin_unlock_irqrestore(&fp_lock, flags);
        return 0;

    case VDA_FP_IOC_SET_CONFIG:
        if (copy_from_user(&tmp, (void __user *)arg, sizeof(tmp)))
            return -EFAULT;
        spin_lock_irqsave(&fp_lock, flags);
        fp_cfg = tmp;
        fp_stats.active = tmp.enabled ? 1u : 0u;
        if (tmp.enabled) vda_fp_arm_watchdog_locked();
        else {
            fp_work_pending = false;
            del_timer(&fp_watchdog);
        }
        spin_unlock_irqrestore(&fp_lock, flags);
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
    .mmap           = vda_fp_mmap,
};

static struct miscdevice vda_fp_misc = {
    .minor = MISC_DYNAMIC_MINOR,
    .name  = "vda_fastpath",
    .fops  = &vda_fp_fops,
};

static int __init vda_fp_init(void) {
    int err;

    fp_send_update_fn = symbol_get(mxc_epdc_fb_send_update);
    if (!fp_send_update_fn) {
        pr_err("vda_epdc_fastpath: mxc_epdc_fb_send_update not exported\n");
        return -ENOENT;
    }

    fp_dma_cpu = dma_alloc_coherent(NULL, VDA_FP_DMA_TOTAL_SZ, &fp_dma_phys, GFP_KERNEL);
    if (!fp_dma_cpu) {
        symbol_put(mxc_epdc_fb_send_update);
        return -ENOMEM;
    }

    fp_wq = alloc_workqueue("vda_epdc_fp", WQ_HIGHPRI | WQ_UNBOUND, 1);
    if (!fp_wq) {
        dma_free_coherent(NULL, VDA_FP_DMA_TOTAL_SZ, fp_dma_cpu, fp_dma_phys);
        symbol_put(mxc_epdc_fb_send_update);
        return -ENOMEM;
    }
    INIT_WORK(&fp_work, vda_fp_work_fn);
    setup_timer(&fp_watchdog, vda_fp_watchdog_cb, 0);

    fp_wait_update_fn = symbol_get(mxc_epdc_fb_wait_update_complete);
    err = misc_register(&vda_fp_misc);
    if (err) goto err_wq;

    err = input_register_handler(&vda_fp_handler);
    if (err) goto err_misc;

    pr_info("vda_epdc_fastpath: loaded (DMA=%pad, safe wq+mmap)\n", &fp_dma_phys);
    return 0;

err_misc:
    misc_deregister(&vda_fp_misc);
err_wq:
    del_timer_sync(&fp_watchdog);
    destroy_workqueue(fp_wq);
    if (fp_wait_update_fn)
        symbol_put(mxc_epdc_fb_wait_update_complete);
    dma_free_coherent(NULL, VDA_FP_DMA_TOTAL_SZ, fp_dma_cpu, fp_dma_phys);
    symbol_put(mxc_epdc_fb_send_update);
    return err;
}

static void __exit vda_fp_exit(void) {
    unsigned long flags;
    int rc = 0;
    spin_lock_irqsave(&fp_lock, flags);
    fp_cfg.enabled = 0;
    fp_work_pending = false;
    fp_stats.active = 0;
    spin_unlock_irqrestore(&fp_lock, flags);

    del_timer_sync(&fp_watchdog);
    input_unregister_handler(&vda_fp_handler);
    flush_workqueue(fp_wq);
    destroy_workqueue(fp_wq);
    misc_deregister(&vda_fp_misc);
    if (fp_last_marker) {
        struct mxcfb_update_marker_data md = { .update_marker = fp_last_marker };
        struct fb_info *info = registered_fb[0];

        rc = fp_wait_update_fn && info ? fp_wait_update_fn(&md, info) : -ENODEV;
    }
    if (fp_wait_update_fn)
        symbol_put(mxc_epdc_fb_wait_update_complete);
    if (rc < 0)
        pr_err("vda_epdc_fastpath: marker %u unconfirmed (%d), retaining DMA buffer\n",
               fp_last_marker, rc);
    else
        dma_free_coherent(NULL, VDA_FP_DMA_TOTAL_SZ, fp_dma_cpu, fp_dma_phys);
    symbol_put(mxc_epdc_fb_send_update);
    pr_info("vda_epdc_fastpath: unloaded\n");
}

module_init(vda_fp_init);
module_exit(vda_fp_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("VeraDroid-Mini-KPW4");
MODULE_DESCRIPTION("VeraDroid-Mini-KPW4 v6.2 EPDC Kernel Fastpath (DMA-safe + WQ)");
