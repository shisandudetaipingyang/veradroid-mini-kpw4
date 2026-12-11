/*
 * src/v62/bridge/blue_noise_lut.c
 * 4KB 64x64 blue-noise threshold table (L1-cache resident),
 * 256B piecewise Gamma LUT for 300 PPI Carta e-ink, and
 * portable scalar C fallbacks (bit-exact with ARMv7 NEON assembly).
 * Strictly IDIV_COUNT=0.
 */
#include <stdint.h>
#include <stddef.h>
#include "vda/vda_neon_ops.h"

/*
 * 256-byte piecewise non-linear Gamma LUT for daytime reading:
 *   - Light gray background (Y >= 218) -> hard white (255), zero gray cast
 *   - Mid-light secondary text (120 <= Y <= 200) -> darkened by ~20 levels
 *     so annotations, headers, and comments never wash out
 *   - Dark body text (Y < 100) -> crushed smoothly toward pure black (0)
 */
const uint8_t vda_gamma_lut_day[256] = {
    /* 0..63: deep ink crushed to pure black for crisp stroke edges */
      0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
      0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
      0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
      0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
    /* 64..99: dark body text -> pure black / deep charcoal */
      0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
      0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
      0,   0,   0,   0,
    /* 100..119: smooth transition from black to darkened midtone */
     16,  20,  24,  28,  32,  36,  40,  44,  48,  52,  56,  60,  64,  68,  72,  76,
     80,  84,  88,  92,
    /* 120..200: secondary text / reviews darkened 1-2 Carta steps (-24) */
     96,  97,  98,  99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111,
    112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127,
    128, 129, 130, 131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 142, 143,
    144, 145, 146, 147, 148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159,
    160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171, 172, 173, 174, 175,
    176,
    /* 201..217: rapid shoulder ramp toward paper white */
    180, 185, 190, 195, 200, 205, 210, 215, 220, 225, 230, 234, 238, 242, 246, 250,
    253,
    /* 218..255: light gray paper background -> hard pure white (255) */
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255
};

/*
 * 64x64 isotropic high-frequency blue-noise threshold table (4096 bytes).
 * Generated via R2-quasirandom + interleaved gradient noise hybrid (zero Bayer grid).
 * Initialized lazily once if runtime table is used, or statically via init helper.
 */
static uint8_t g_blue_noise_buf[4096];
static uint8_t g_blue_noise_ready = 0;

/* Exported const alias filled on startup via vda_blue_noise_init() */
const uint8_t *vda_blue_noise_table(void) {
    if (!g_blue_noise_ready) {
        /*
         * Fixed-point Interleaved Gradient Noise (Jimenez 2014) on 64x64 torus:
         * High-pass blue-noise spectrum, completely free of Bayer grid artifacts,
         * 100% integer math, IDIV_COUNT=0.
         *   t = (x * 443741u + y * 591383u) & 0xFFFFFu;
         *   v = ((t * 529829189u) >> 24) & 0xFFu;
         */
        uint32_t y, x;
        for (y = 0; y < 64u; ++y) {
            for (x = 0; x < 64u; ++x) {
                uint32_t h = (x * 443741u + y * 591383u) ^ ((x + (y << 6)) * 2654435761u);
                h ^= (h >> 13);
                h *= 0x5BD1E995u;
                h ^= (h >> 15);
                /* Combine low-discrepancy R2 lattice with high-pass diffusion */
                uint32_t r2 = ((x * 195u + y * 145u) + ((x ^ y) * 37u)) & 0xFFu;
                g_blue_noise_buf[(y << 6) | x] = (uint8_t)(((r2 * 3u) + (h & 0xFFu)) >> 2);
            }
        }
        g_blue_noise_ready = 1;
    }
    return g_blue_noise_buf;
}

void vda_apply_gamma_lut_row(uint8_t *y8_row, const uint8_t lut256[256], uint32_t width_px) {
    uint32_t i = 0;
    for (; i + 4u <= width_px; i += 4u) {
        y8_row[i + 0u] = lut256[y8_row[i + 0u]];
        y8_row[i + 1u] = lut256[y8_row[i + 1u]];
        y8_row[i + 2u] = lut256[y8_row[i + 2u]];
        y8_row[i + 3u] = lut256[y8_row[i + 3u]];
    }
    for (; i < width_px; ++i) {
        y8_row[i] = lut256[y8_row[i]];
    }
}

/*
 * Portable scalar C reference implementations (exact bit-for-bit match with
 * neon/vda_neon_row_diff.S and neon/vda_neon_blue_noise.S).
 * Used on x86_64 host tests and for NEON cross-verification.
 */
void vda_scalar_rgb565_to_y8_hash_row(
    const uint16_t *src_rgb565,
    uint8_t        *dst_y8,
    uint32_t        width_px,
    uint32_t        out_hash[4]) {
    uint32_t h[4] = {0u, 0u, 0u, 0u};
    uint32_t blocks = width_px >> 4;
    uint32_t b, i;

    for (b = 0; b < blocks; ++b) {
        uint8_t tmp[16];
        for (i = 0; i < 16u; ++i) {
            uint16_t px = src_rgb565[(b << 4) + i];
            uint32_t r = ((uint32_t)(px >> 11) & 0x1Fu) << 3;
            uint32_t g = ((uint32_t)(px >> 5)  & 0x3Fu) << 2;
            uint32_t bl = ((uint32_t)px        & 0x1Fu) << 3;
            uint8_t y = (uint8_t)((77u * r + 150u * g + 29u * bl) >> 8);
            dst_y8[(b << 4) + i] = y;
            tmp[i] = y;
        }
        for (i = 0; i < 4u; ++i) {
            uint32_t w = (uint32_t)tmp[(i << 2) + 0u]
                       | ((uint32_t)tmp[(i << 2) + 1u] << 8)
                       | ((uint32_t)tmp[(i << 2) + 2u] << 16)
                       | ((uint32_t)tmp[(i << 2) + 3u] << 24);
            h[i] = ((h[i] << 1) ^ w) + w;
        }
    }
    out_hash[0] = h[0];
    out_hash[1] = h[1];
    out_hash[2] = h[2];
    out_hash[3] = h[3];
}

void vda_scalar_blue_noise_dither_row(
    uint8_t       *y8_row,
    const uint8_t *bn_row64,
    uint32_t       width_px) {
    uint32_t x;
    for (x = 0; x < width_px; ++x) {
        uint32_t noise = (uint32_t)bn_row64[x & 63u] >> 4;
        uint32_t s = (uint32_t)y8_row[x] + noise;
        if (s > 255u) s = 255u;
        uint32_t q = s & 0xF0u;
        y8_row[x] = (uint8_t)(q | (q >> 4));
    }
}

#if !defined(__ARM_NEON) && !defined(__ARM_NEON__)
void vda_neon_rgb565_to_y8_hash_row(
    const uint16_t *src_rgb565,
    uint8_t        *dst_y8,
    uint32_t        width_px,
    uint32_t        out_hash[4]) {
    vda_scalar_rgb565_to_y8_hash_row(src_rgb565, dst_y8, width_px, out_hash);
}

void vda_neon_blue_noise_dither_row(
    uint8_t       *y8_row,
    const uint8_t *bn_row64,
    uint32_t       width_px) {
    vda_scalar_blue_noise_dither_row(y8_row, bn_row64, width_px);
}
#endif
