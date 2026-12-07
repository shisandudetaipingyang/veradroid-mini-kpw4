// SPDX-License-Identifier: Apache-2.0
/*
 * vd_instant_resume.h - Instant-Page-Resume (RLE-Y8 + CRC32 atomic snapshot) for KPW4 WeRead.
 *
 * Cuts Time-To-First-Readable-Page (TTFRP) from ~60-90s Android cold boot to < 50ms (>1000x):
 *   - On exit/checkpoint: RLE-compresses the current 1072x1448 Y8 WeRead page (~1.55 MB -> ~60-150 KB)
 *     with magic + W/H + CRC32 header, written atomically (tmp + rename).
 *   - On Kindle launch (t=0 ms, before Android init): verifies CRC32, decodes RLE into
 *     weread_fast_engine slot 0 in ~1-3 ms, and immediately displays the user's exact last page
 *     while Android + WeRead boots silently underneath.
 *   - Zero integer division (IDIV_COUNT=0 for Cortex-A9); fail-safe on corrupt/missing file.
 */
#ifndef VD_INSTANT_RESUME_H
#define VD_INSTANT_RESUME_H

#include <stdint.h>
#include <stddef.h>
#include "weread_fast_engine.h"

#define VDIR_MAGIC   0x35534456u  /* "VDS5" little-endian */
#define VDIR_VERSION 1u

struct vdir_header {
    uint32_t magic;
    uint16_t version;
    uint16_t w;
    uint16_t h;
    uint8_t  wfm_hint;
    uint8_t  reserved;
    uint32_t page_id;
    uint32_t payload_len;
    uint32_t payload_crc32;
    uint32_t header_crc32;
};

/* Table-free / shift-only IEEE 802.3 CRC32 (zero sdiv/udiv). */
uint32_t vdir_crc32(const uint8_t *data, size_t len);

/* PackBits-style byte-safe RLE (1B control: 0..127 => literal len+1; 128..255 => repeat (val-126) of next byte).
 * Returns encoded byte length, or 0 if out_cap is too small. */
size_t vdir_rle_encode(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap);

/* Bounds-checked RLE decoder: returns decoded bytes (must == expected_len), or 0 on malformed/truncated input. */
size_t vdir_rle_decode(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap);

/* Atomically save current Y8 page snapshot to `path` (writes `path.tmp` + rename). Returns 0 on success. */
int vdir_save_snapshot(const char *path, uint16_t w, uint16_t h, uint32_t page_id, uint8_t wfm_hint, const uint8_t *y8);

/* Verify magic + header CRC32 + payload CRC32 + dimensions, decode into `eng` slot 0, and activate page.
 * Returns 0 on success, <0 on missing/corrupt snapshot (caller safely falls back to normal boot splash). */
int vdir_load_snapshot(const char *path, struct wf_engine *eng, uint8_t *out_wfm);

#endif /* VD_INSTANT_RESUME_H */
