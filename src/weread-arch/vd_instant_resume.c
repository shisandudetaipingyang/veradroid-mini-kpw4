// SPDX-License-Identifier: Apache-2.0
/*
 * vd_instant_resume.c - Instant-Page-Resume RLE-Y8 + CRC32 atomic snapshot engine.
 * Strictly zero sdiv/udiv (Cortex-A9 safe), bounds-checked decoder, atomic tmp+rename save.
 */
#include "vd_instant_resume.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static uint32_t crc_table[256];
static int crc_ready = 0;

static void crc_init(void)
{
    if (crc_ready) return;
    for (uint32_t i = 0; i < 256u; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) {
            c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        }
        crc_table[i] = c;
    }
    crc_ready = 1;
}

uint32_t vdir_crc32(const uint8_t *data, size_t len)
{
    crc_init();
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < len; i++) {
        c = crc_table[(c ^ data[i]) & 0xFFu] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFFu;
}

size_t vdir_rle_encode(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap)
{
    if (!src || !dst || src_len == 0) return 0;
    size_t i = 0, o = 0;
    while (i < src_len) {
        /* Detect run of >= 3 identical bytes (max run = 131: ctrl 128..255 => 2..129? Use 128..255 => 3..130) */
        size_t run = 1;
        uint8_t v = src[i];
        while (i + run < src_len && src[i + run] == v && run < 130u) {
            run++;
        }
        if (run >= 3u) {
            if (o + 2u > dst_cap) return 0;
            dst[o++] = (uint8_t)(125u + run); /* 3 -> 128, 130 -> 255 */
            dst[o++] = v;
            i += run;
        } else {
            /* Literal run: 1..128 bytes (ctrl 0..127 => len - 1) */
            size_t lit_start = i;
            size_t lit = 0;
            while (i < src_len && lit < 128u) {
                if (i + 2u < src_len && src[i] == src[i + 1u] && src[i] == src[i + 2u]) break;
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

size_t vdir_rle_decode(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap)
{
    if (!src || !dst) return 0;
    size_t i = 0, o = 0;
    while (i < src_len) {
        uint8_t ctrl = src[i++];
        if (ctrl < 128u) {
            size_t lit = (size_t)ctrl + 1u;
            if (i + lit > src_len || o + lit > dst_cap) return 0;
            memcpy(dst + o, src + i, lit);
            i += lit;
            o += lit;
        } else {
            size_t run = (size_t)ctrl - 125u; /* 128 -> 3, 255 -> 130 */
            if (i >= src_len || o + run > dst_cap) return 0;
            uint8_t v = src[i++];
            memset(dst + o, v, run);
            o += run;
        }
    }
    return o;
}

int vdir_save_snapshot(const char *path, uint16_t w, uint16_t h, uint32_t page_id, uint8_t wfm_hint, const uint8_t *y8)
{
    if (!path || !y8 || w == 0 || h == 0 || w > 1600 || h > 1920) return -1;
    size_t raw_len = (size_t)w * (size_t)h;
    /* Worst-case RLE expansion: 1 header byte per 128 literal bytes + 16 margin */
    size_t cap = raw_len + (raw_len >> 7) + 64u;
    uint8_t *enc = (uint8_t *)malloc(cap);
    if (!enc) return -2;

    size_t enc_len = vdir_rle_encode(y8, raw_len, enc, cap);
    if (enc_len == 0 || enc_len > 0x0FFFFFFFu) { free(enc); return -3; }

    struct vdir_header hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic = VDIR_MAGIC;
    hdr.version = VDIR_VERSION;
    hdr.w = w;
    hdr.h = h;
    hdr.wfm_hint = wfm_hint ? wfm_hint : WF_WFM_DU4;
    hdr.page_id = page_id;
    hdr.payload_len = (uint32_t)enc_len;
    hdr.payload_crc32 = vdir_crc32(enc, enc_len);
    hdr.header_crc32 = vdir_crc32((const uint8_t *)&hdr, sizeof(hdr) - sizeof(hdr.header_crc32));

    char tmp_path[512];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", path);
    if (n <= 0 || (size_t)n >= sizeof(tmp_path)) { free(enc); return -4; }

    FILE *fp = fopen(tmp_path, "wb");
    if (!fp) { free(enc); return -5; }
    int ok = (fwrite(&hdr, 1, sizeof(hdr), fp) == sizeof(hdr)) &&
             (fwrite(enc, 1, enc_len, fp) == enc_len) &&
             (fflush(fp) == 0);
    if (ok) (void)fsync(fileno(fp));
    if (fclose(fp) != 0) ok = 0;
    free(enc);

    if (!ok) { (void)unlink(tmp_path); return -6; }
    if (rename(tmp_path, path) != 0) { (void)unlink(tmp_path); return -7; }
    return 0;
}

int vdir_load_snapshot(const char *path, struct wf_engine *eng, uint8_t *out_wfm)
{
    if (!path || !eng || !eng->arena) return -1;
    FILE *fp = fopen(path, "rb");
    if (!fp) return -2;

    struct vdir_header hdr;
    if (fread(&hdr, 1, sizeof(hdr), fp) != sizeof(hdr)) { fclose(fp); return -3; }
    if (hdr.magic != VDIR_MAGIC || hdr.version != VDIR_VERSION) { fclose(fp); return -4; }
    uint32_t hcrc = vdir_crc32((const uint8_t *)&hdr, sizeof(hdr) - sizeof(hdr.header_crc32));
    if (hcrc != hdr.header_crc32) { fclose(fp); return -5; }
    if (hdr.w != eng->w || hdr.h != eng->h) { fclose(fp); return -6; }
    size_t max_enc = (size_t)eng->page_bytes + ((size_t)eng->page_bytes >> 7) + 64u;
    if (hdr.payload_len == 0 || hdr.payload_len > max_enc) { fclose(fp); return -7; }

    uint8_t *enc = (uint8_t *)malloc(hdr.payload_len);
    uint8_t *raw = (uint8_t *)malloc(eng->page_bytes);
    if (!enc || !raw) { free(enc); free(raw); fclose(fp); return -8; }

    size_t nr = fread(enc, 1, hdr.payload_len, fp);
    fclose(fp);
    if (nr != hdr.payload_len) { free(enc); free(raw); return -9; }
    if (vdir_crc32(enc, hdr.payload_len) != hdr.payload_crc32) { free(enc); free(raw); return -10; }

    size_t dec = vdir_rle_decode(enc, hdr.payload_len, raw, eng->page_bytes);
    free(enc);
    if (dec != eng->page_bytes) { free(raw); return -11; }

    int put_rc = wf_prefetch_put(eng, hdr.page_id, raw, hdr.wfm_hint);
    free(raw);
    if (put_rc < 0) return -12;
    if (!wf_jump_page(eng, hdr.page_id, out_wfm)) return -13;
    return 0;
}
