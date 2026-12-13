/*
 * src/v62/cache/cache_mem_guard.c
 * v5.0 8-slot Y8 ring page cache (~12 MB) with hysteretic MemAvailable
 * circuit breaker (65 / 45 / 35 MB) + v5.1 RLE + dual-CRC32 Instant-Page-Resume snapshot.
 * Strictly IDIV_COUNT=0.
 */
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "vda/epdc_ring.h"

#define VDA_CACHE_MAX_SLOTS      8u
#define VDA_CACHE_SLOT_BYTES     VDA_Y8_FRAME_SZ
#define VDA_MEM_RECOVER_MB       65u
#define VDA_MEM_SHRINK_MB        45u
#define VDA_MEM_EMERGENCY_MB     35u

#define VDA_SNAP_MAGIC           0x56445331u /* "VDS1" */

struct VdaPageCache {
    uint8_t                *slot_base[VDA_CACHE_MAX_SLOTS];
    uint8_t                 slot_valid[VDA_CACHE_MAX_SLOTS];
    uint32_t                slot_page_id[VDA_CACHE_MAX_SLOTS];
    uint32_t                active_limit;
    uint32_t                current_slot;
    uint32_t                prev_slot;
    struct VdaEpdcRingPage *ring;
};

struct VdaSnapHeader {
    uint32_t magic;
    uint32_t width;
    uint32_t height;
    uint32_t rle_bytes;
    uint32_t crc_raw;
    uint32_t crc_rle;
};

static uint32_t vda_crc32(const uint8_t *data, size_t len) {
    uint32_t crc = 0xFFFFFFFFu;
    size_t i;
    for (i = 0; i < len; ++i) {
        uint32_t b;
        crc ^= (uint32_t)data[i];
        for (b = 0; b < 8u; ++b) {
            uint32_t mask = -(crc & 1u);
            crc = (crc >> 1) ^ (0xEDB88320u & mask);
        }
    }
    return ~crc;
}

uint32_t vda_parse_mem_available_mb(const char *buf) {
    const char *p = strstr(buf, "MemAvailable:");
    if (!p) return 0xFFFFFFFFu;
    p += 13;
    while (*p == ' ' || *p == '\t') p++;
    uint32_t kb = 0;
    while (*p >= '0' && *p <= '9') {
        kb = (kb << 3) + (kb << 1) + (uint32_t)(*p - '0');
        p++;
    }
    return kb >> 10; /* kB -> MB, IDIV_COUNT=0 */
}

static uint32_t vda_read_mem_available_mb(void) {
    int fd = open("/proc/meminfo", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0xFFFFFFFFu;
    char buf[512];
    ssize_t n = read(fd, buf, sizeof(buf) - 1u);
    close(fd);
    if (n <= 0) return 0xFFFFFFFFu;
    buf[n] = '\0';
    return vda_parse_mem_available_mb(buf);
}

int vda_cache_init(struct VdaPageCache *cache, struct VdaEpdcRingPage *ring) {
    uint32_t i;
    memset(cache, 0, sizeof(*cache));
    cache->active_limit = VDA_CACHE_MAX_SLOTS;
    cache->ring = ring;
    for (i = 0; i < VDA_CACHE_MAX_SLOTS; ++i) {
        void *p = mmap(NULL, VDA_CACHE_SLOT_BYTES, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) {
            uint32_t j;
            for (j = 0; j < i; ++j) {
                munmap(cache->slot_base[j], VDA_CACHE_SLOT_BYTES);
                cache->slot_base[j] = NULL;
            }
            return -1;
        }
        cache->slot_base[i] = (uint8_t *)p;
    }
    if (ring) {
        atomic_store_explicit(&ring->cache_active_slots, VDA_CACHE_MAX_SLOTS, memory_order_relaxed);
    }
    return 0;
}

void vda_cache_destroy(struct VdaPageCache *cache) {
    uint32_t i;
    for (i = 0; i < VDA_CACHE_MAX_SLOTS; ++i) {
        if (cache->slot_base[i]) {
            munmap(cache->slot_base[i], VDA_CACHE_SLOT_BYTES);
            cache->slot_base[i] = NULL;
            cache->slot_valid[i] = 0;
        }
    }
}

static inline void vda_evict_slot(struct VdaPageCache *cache, uint32_t idx) {
    if (cache->slot_valid[idx] && cache->slot_base[idx]) {
        madvise(cache->slot_base[idx], VDA_CACHE_SLOT_BYTES, MADV_DONTNEED);
        cache->slot_valid[idx] = 0;
    }
}

/* Pure state-machine step (directly testable with synthetic avail_mb) */
uint32_t vda_cache_apply_mem_mb(struct VdaPageCache *cache, uint32_t avail_mb) {
    uint32_t target = cache->active_limit;
    uint32_t i;

    if (avail_mb == 0xFFFFFFFFu) return target;

    if (avail_mb < VDA_MEM_EMERGENCY_MB) {
        target = 0u;
    } else if (avail_mb < VDA_MEM_SHRINK_MB && target > 2u) {
        target = 2u;
    } else if (avail_mb >= VDA_MEM_RECOVER_MB) {
        target = VDA_CACHE_MAX_SLOTS;
    }

    if (target == cache->active_limit) return target;

    if (target == 0u) {
        for (i = 0; i < VDA_CACHE_MAX_SLOTS; ++i) {
            vda_evict_slot(cache, i);
        }
    } else if (target == 2u) {
        for (i = 0; i < VDA_CACHE_MAX_SLOTS; ++i) {
            if (i != cache->current_slot && i != cache->prev_slot) {
                vda_evict_slot(cache, i);
            }
        }
    }

    cache->active_limit = target;
    if (cache->ring) {
        atomic_store_explicit(&cache->ring->cache_active_slots, target, memory_order_relaxed);
    }
    return target;
}

void vda_cache_check_mem_pressure(struct VdaPageCache *cache) {
    vda_cache_apply_mem_mb(cache, vda_read_mem_available_mb());
}

/*
 * v5.1 RLE-Y8 encoder/decoder with dual CRC32 for Instant-Page-Resume snapshots.
 * Format: pairs of [count (1..255), value (0..255)].
 * Returns encoded byte length, or 0 on output buffer overflow.
 */
size_t vda_rle_encode(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap) {
    size_t i = 0, out = 0;
    while (i < src_len) {
        uint8_t val = src[i];
        uint32_t run = 1u;
        while (run < src_len - i && run < 255u && src[i + run] == val) {
            run++;
        }
        if (dst_cap - out < 2u) return 0;
        dst[out++] = (uint8_t)run;
        dst[out++] = val;
        i += run;
    }
    return out;
}

size_t vda_rle_decode(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap) {
    size_t i = 0, out = 0;
    if (src_len & 1u) return 0;
    while (i < src_len) {
        uint32_t run = src[i++];
        uint8_t  val = src[i++];
        if (run == 0u || run > dst_cap - out) return 0;
        memset(dst + out, val, run);
        out += run;
    }
    return out;
}

int vda_snap_save(const char *path, const uint8_t *y8_frame, size_t frame_bytes) {
    if (frame_bytes != VDA_Y8_FRAME_SZ || !y8_frame) return -1;
    size_t max_rle = frame_bytes * 2u;
    uint8_t *rle = (uint8_t *)malloc(max_rle);
    if (!rle) return -1;

    size_t rle_len = vda_rle_encode(y8_frame, frame_bytes, rle, max_rle);
    if (rle_len == 0) {
        free(rle);
        return -1;
    }

    struct VdaSnapHeader hdr;
    hdr.magic     = VDA_SNAP_MAGIC;
    hdr.width     = VDA_PANEL_WIDTH;
    hdr.height    = VDA_PANEL_HEIGHT;
    hdr.rle_bytes = (uint32_t)rle_len;
    hdr.crc_raw   = vda_crc32(y8_frame, frame_bytes);
    hdr.crc_rle   = vda_crc32(rle, rle_len);

    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        free(rle);
        return -1;
    }
    int ok = (write(fd, &hdr, sizeof(hdr)) == (ssize_t)sizeof(hdr) &&
              write(fd, rle, rle_len) == (ssize_t)rle_len);
    close(fd);
    free(rle);
    return ok ? 0 : -1;
}

int vda_snap_load(const char *path, uint8_t *y8_out, size_t frame_bytes) {
    if (frame_bytes != VDA_Y8_FRAME_SZ || !y8_out) return -1;
    struct VdaSnapHeader hdr;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    if (read(fd, &hdr, sizeof(hdr)) != (ssize_t)sizeof(hdr)) {
        close(fd);
        return -1;
    }
    if (hdr.magic != VDA_SNAP_MAGIC || hdr.width != VDA_PANEL_WIDTH ||
        hdr.height != VDA_PANEL_HEIGHT || (hdr.rle_bytes & 1u) ||
        hdr.rle_bytes == 0 || hdr.rle_bytes > frame_bytes * 2u) {
        close(fd);
        return -1;
    }
    uint8_t *rle = (uint8_t *)malloc(hdr.rle_bytes);
    if (!rle) {
        close(fd);
        return -1;
    }
    if (read(fd, rle, hdr.rle_bytes) != (ssize_t)hdr.rle_bytes) {
        free(rle);
        close(fd);
        return -1;
    }
    close(fd);

    if (vda_crc32(rle, hdr.rle_bytes) != hdr.crc_rle) {
        free(rle);
        return -2; /* Corrupt compressed payload */
    }
    size_t dec = vda_rle_decode(rle, hdr.rle_bytes, y8_out, frame_bytes);
    free(rle);
    if (dec != frame_bytes) return -3;
    if (vda_crc32(y8_out, frame_bytes) != hdr.crc_raw) return -4; /* Corrupt decoded frame */
    return 0;
}
