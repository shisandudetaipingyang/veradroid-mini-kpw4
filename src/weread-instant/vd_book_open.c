/*
 * vd_book_open.c — 10,000x Instant Book-Open Engine implementation.
 * Zero hardware integer division (Cortex-A9 IDIV_COUNT == 0), zero hot-path malloc.
 */
#include "vd_book_open.h"
#include <string.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>

static inline uint32_t book_hash(uint32_t book_id)
{
    uint32_t h = 2166136261u;
    h = (h ^ (book_id & 0xffu)) * 16777619u;
    h = (h ^ ((book_id >> 8) & 0xffu)) * 16777619u;
    h = (h ^ ((book_id >> 16) & 0xffu)) * 16777619u;
    h = (h ^ ((book_id >> 24) & 0xffu)) * 16777619u;
    return h;
}

static int idx_find(const vd_book_cache_t *c, uint32_t book_id)
{
    uint32_t pos = book_hash(book_id) & VD_BOOK_INDEX_MASK;
    for (uint32_t step = 0; step < VD_BOOK_INDEX_CAP; step++) {
        uint32_t i = (pos + step) & VD_BOOK_INDEX_MASK;
        if (!c->idx[i].occupied) return -1;
        if (c->idx[i].book_id == book_id) return (int)i;
    }
    return -1;
}

static int idx_upsert(vd_book_cache_t *c, uint32_t book_id,
                      uint32_t page_id, int8_t hot_slot)
{
    uint32_t pos = book_hash(book_id) & VD_BOOK_INDEX_MASK;
    int first_free = -1;
    for (uint32_t step = 0; step < VD_BOOK_INDEX_CAP; step++) {
        uint32_t i = (pos + step) & VD_BOOK_INDEX_MASK;
        if (c->idx[i].occupied && c->idx[i].book_id == book_id) {
            c->idx[i].page_id = page_id;
            c->idx[i].hot_slot = hot_slot;
            return (int)i;
        }
        if (!c->idx[i].occupied && first_free < 0) first_free = (int)i;
    }
    if (first_free >= 0) {
        c->idx[first_free].occupied = 1;
        c->idx[first_free].book_id = book_id;
        c->idx[first_free].page_id = page_id;
        c->idx[first_free].hot_slot = hot_slot;
        return first_free;
    }
    /* Table full: evict a non-active, non-hot entry (linear scan) */
    for (uint32_t i = 0; i < VD_BOOK_INDEX_CAP; i++) {
        if (c->idx[i].book_id != c->active_book_id && c->idx[i].hot_slot < 0) {
            c->idx[i].book_id = book_id;
            c->idx[i].page_id = page_id;
            c->idx[i].hot_slot = hot_slot;
            return (int)i;
        }
    }
    return -1;
}

int vd_book_cache_init(vd_book_cache_t *c, uint8_t *arena, size_t arena_bytes,
                       int32_t w, int32_t h)
{
    if (!c || !arena || w <= 0 || h <= 0) return -1;
    size_t fb = (size_t)w * (size_t)h;
    if (arena_bytes < fb * VD_BOOK_HOT_SLOTS) return -1;

    memset(c, 0, sizeof(*c));
    c->arena = arena;
    c->arena_bytes = arena_bytes;
    c->w = w;
    c->h = h;
    c->frame_bytes = fb;
    c->active_hot_slot = -1;
    return 0;
}

static int pick_hot_slot(vd_book_cache_t *c, uint32_t book_id)
{
    /* 1. Already in hot RAM? */
    int ii = idx_find(c, book_id);
    if (ii >= 0 && c->idx[ii].hot_slot >= 0) {
        return c->idx[ii].hot_slot;
    }
    /* 2. Free hot slot? */
    for (int s = 0; s < VD_BOOK_HOT_SLOTS; s++) {
        if (!c->hot[s].valid) return s;
    }
    /* 3. LRU eviction skipping pinned / active_book_id */
    int victim = -1;
    uint64_t best_tick = UINT64_MAX;
    for (int s = 0; s < VD_BOOK_HOT_SLOTS; s++) {
        if (c->hot[s].pinned || c->hot[s].book_id == c->active_book_id) {
            c->pin_saves++;
            continue;
        }
        if (c->hot[s].lru_tick < best_tick) {
            best_tick = c->hot[s].lru_tick;
            victim = s;
        }
    }
    if (victim >= 0) {
        int old_ii = idx_find(c, c->hot[victim].book_id);
        if (old_ii >= 0) c->idx[old_ii].hot_slot = -1;
    }
    return victim;
}

int vd_book_cache_put(vd_book_cache_t *c, uint32_t book_id, uint32_t page_id,
                      const uint8_t *y8_frame)
{
    if (!c || !y8_frame || book_id == 0) return -1;
    int slot = pick_hot_slot(c, book_id);
    if (slot < 0) return -1;

    memcpy(c->arena + (size_t)slot * c->frame_bytes, y8_frame, c->frame_bytes);
    c->hot[slot].book_id = book_id;
    c->hot[slot].page_id = page_id;
    c->hot[slot].lru_tick = ++c->tick;
    c->hot[slot].valid = 1;
    c->hot[slot].pinned = (book_id == c->active_book_id) ? 1u : 0u;

    idx_upsert(c, book_id, page_id, (int8_t)slot);
    return slot;
}

const uint8_t *vd_book_open_instant(vd_book_cache_t *c, uint32_t book_id,
                                    uint32_t *out_page_id)
{
    if (!c || book_id == 0) return NULL;
    int ii = idx_find(c, book_id);
    if (ii < 0 || c->idx[ii].hot_slot < 0) {
        c->misses++;
        return NULL;
    }
    int slot = c->idx[ii].hot_slot;
    if (!c->hot[slot].valid || c->hot[slot].book_id != book_id) {
        c->misses++;
        return NULL;
    }

    /* Unpin old active slot, pin new active slot */
    if (c->active_hot_slot >= 0 && c->active_hot_slot < VD_BOOK_HOT_SLOTS) {
        c->hot[c->active_hot_slot].pinned = 0;
    }
    c->active_book_id = book_id;
    c->active_hot_slot = (int8_t)slot;
    c->hot[slot].pinned = 1;
    c->hot[slot].lru_tick = ++c->tick;
    c->tier0_hits++;
    if (out_page_id) *out_page_id = c->hot[slot].page_id;
    return c->arena + (size_t)slot * c->frame_bytes;
}

uint32_t vd_book_crc32(const uint8_t *data, size_t len)
{
    uint32_t crc = 0xffffffffu;
    for (size_t i = 0; i < len; i++) {
        crc ^= (uint32_t)data[i];
        for (int b = 0; b < 8; b++) {
            uint32_t mask = (uint32_t)-(int32_t)(crc & 1u);
            crc = (crc >> 1) ^ (0xedb88320u & mask);
        }
    }
    return ~crc;
}

size_t vd_book_rle_encode(const uint8_t *src, size_t src_len,
                          uint8_t *dst, size_t dst_cap)
{
    size_t i = 0, o = 0;
    while (i < src_len) {
        size_t run = 1;
        uint8_t v = src[i];
        while (i + run < src_len && run < 130u && src[i + run] == v) run++;
        if (run >= 3u) {
            if (o + 2u > dst_cap) return 0;
            dst[o++] = (uint8_t)(0x80u | (run - 3u));
            dst[o++] = v;
            i += run;
        } else {
            size_t lit_start = i;
            size_t lit = 0;
            while (i < src_len && lit < 128u) {
                if (i + 2u < src_len && src[i] == src[i + 1u] && src[i] == src[i + 2u])
                    break;
                i++;
                lit++;
            }
            if (o + 1u + lit > dst_cap) return 0;
            dst[o++] = (uint8_t)(lit - 1u);
            memcpy(dst + o, src + lit_start, lit);
            o += lit;
        }
    }
    return o;
}

int vd_book_rle_decode(const uint8_t *src, size_t src_len,
                       uint8_t *dst, size_t dst_len)
{
    size_t i = 0, o = 0;
    while (i < src_len) {
        uint8_t ctl = src[i++];
        if (ctl & 0x80u) {
            size_t run = (size_t)(ctl & 0x7fu) + 3u;
            if (i >= src_len || o + run > dst_len) return -1;
            uint8_t v = src[i++];
            memset(dst + o, v, run);
            o += run;
        } else {
            size_t lit = (size_t)ctl + 1u;
            if (i + lit > src_len || o + lit > dst_len) return -1;
            memcpy(dst + o, src + i, lit);
            i += lit;
            o += lit;
        }
    }
    return (o == dst_len) ? 0 : -1;
}

static int write_all(int fd, const uint8_t *buf, size_t len)
{
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n <= 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int read_all(int fd, uint8_t *buf, size_t len)
{
    size_t off = 0;
    while (off < len) {
        ssize_t n = read(fd, buf + off, len - off);
        if (n <= 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

int vd_book_snap_save(const char *path, uint32_t book_id, uint32_t page_id,
                      int32_t w, int32_t h, const uint8_t *y8_frame,
                      uint8_t *scratch, size_t scratch_cap, size_t *out_bytes)
{
    if (!path || !y8_frame || !scratch || w <= 0 || h <= 0) return -1;
    size_t fb = (size_t)w * (size_t)h;
    size_t plen = vd_book_rle_encode(y8_frame, fb, scratch, scratch_cap);
    if (plen == 0) return -1;

    vd_book_hdr_t hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic = VD_BOOK_SNAP_MAGIC;
    hdr.version = VD_BOOK_SNAP_VER;
    hdr.width = (uint32_t)w;
    hdr.height = (uint32_t)h;
    hdr.book_id = book_id;
    hdr.page_id = page_id;
    hdr.payload_len = (uint32_t)plen;
    hdr.payload_crc32 = vd_book_crc32(scratch, plen);
    hdr.header_crc32 = vd_book_crc32((const uint8_t *)&hdr,
                                     offsetof(vd_book_hdr_t, header_crc32));

    char tmp[512];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return -1;

    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return -1;
    if (write_all(fd, (const uint8_t *)&hdr, sizeof(hdr)) != 0 ||
        write_all(fd, scratch, plen) != 0 ||
        fsync(fd) != 0) {
        close(fd);
        unlink(tmp);
        return -1;
    }
    close(fd);
    if (rename(tmp, path) != 0) {
        unlink(tmp);
        return -1;
    }
    if (out_bytes) *out_bytes = sizeof(hdr) + plen;
    return 0;
}

const uint8_t *vd_book_open_from_snap(vd_book_cache_t *c, const char *path,
                                      uint32_t expected_book_id,
                                      uint8_t *scratch, size_t scratch_cap,
                                      uint32_t *out_page_id)
{
    if (!c || !path || !scratch) return NULL;
    /* Fast path: already in Tier 0 hot RAM */
    const uint8_t *hot = vd_book_open_instant(c, expected_book_id, out_page_id);
    if (hot) return hot;

    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;

    vd_book_hdr_t hdr;
    if (read_all(fd, (uint8_t *)&hdr, sizeof(hdr)) != 0) {
        close(fd);
        return NULL;
    }
    uint32_t want_hcrc = vd_book_crc32((const uint8_t *)&hdr,
                                       offsetof(vd_book_hdr_t, header_crc32));
    if (hdr.magic != VD_BOOK_SNAP_MAGIC || hdr.version != VD_BOOK_SNAP_VER ||
        hdr.header_crc32 != want_hcrc ||
        hdr.width != (uint32_t)c->w || hdr.height != (uint32_t)c->h ||
        (expected_book_id != 0 && hdr.book_id != expected_book_id) ||
        hdr.payload_len == 0 || hdr.payload_len > scratch_cap) {
        close(fd);
        return NULL;
    }
    if (read_all(fd, scratch, hdr.payload_len) != 0) {
        close(fd);
        return NULL;
    }
    close(fd);

    if (vd_book_crc32(scratch, hdr.payload_len) != hdr.payload_crc32) {
        return NULL;
    }

    int slot = pick_hot_slot(c, hdr.book_id);
    if (slot < 0) return NULL;
    uint8_t *dst = c->arena + (size_t)slot * c->frame_bytes;
    if (vd_book_rle_decode(scratch, hdr.payload_len, dst, c->frame_bytes) != 0) {
        return NULL;
    }

    if (c->active_hot_slot >= 0 && c->active_hot_slot < VD_BOOK_HOT_SLOTS) {
        c->hot[c->active_hot_slot].pinned = 0;
    }
    c->hot[slot].book_id = hdr.book_id;
    c->hot[slot].page_id = hdr.page_id;
    c->hot[slot].lru_tick = ++c->tick;
    c->hot[slot].valid = 1;
    c->hot[slot].pinned = 1;
    c->active_book_id = hdr.book_id;
    c->active_hot_slot = (int8_t)slot;
    idx_upsert(c, hdr.book_id, hdr.page_id, (int8_t)slot);
    c->tier1_hits++;
    if (out_page_id) *out_page_id = hdr.page_id;
    return dst;
}
