#ifndef VDA_NEON_OPS_H
#define VDA_NEON_OPS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Single-pass RGB_565 -> Y8 conversion + 128-bit row fingerprint.
 * width_px MUST be a multiple of 16 (KPW4 1072 = 67 * 16).
 * IDIV_COUNT=0 guaranteed.
 */
void vda_neon_rgb565_to_y8_hash_row(
    const uint16_t *src_rgb565,
    uint8_t        *dst_y8,
    uint32_t        width_px,
    uint32_t        out_hash[4]);

/*
 * In-place 64x64 Blue-Noise ordered dithering on a Y8 row (width_px multiple of 16)
 * into 16-level (4-bit quantized, 0..240 in steps of 16 -> 0x00..0xFF) Carta grayscale.
 * bn_row64 points to the 64-byte row (y & 63) of the 4KB 64x64 blue-noise table.
 * IDIV_COUNT=0 guaranteed.
 */
void vda_neon_blue_noise_dither_row(
    uint8_t       *y8_row,
    const uint8_t *bn_row64,
    uint32_t       width_px);

/*
 * Apply 256-byte piecewise Gamma LUT in-place on a Y8 row.
 */
void vda_apply_gamma_lut_row(
    uint8_t       *y8_row,
    const uint8_t  lut256[256],
    uint32_t       width_px);

/*
 * Precomputed 4KB 64x64 blue-noise threshold table and 256B piecewise Gamma LUT.
 */
extern const uint8_t vda_blue_noise_64x64[4096];
extern const uint8_t vda_gamma_lut_day[256];

#ifdef __cplusplus
}
#endif

#endif /* VDA_NEON_OPS_H */
