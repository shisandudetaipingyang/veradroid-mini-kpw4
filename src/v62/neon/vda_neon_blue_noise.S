/*
 * src/v62/neon/vda_neon_blue_noise.S
 * Hand-written ARMv7-A + NEON in-place 64x64 Blue-Noise ordered dithering
 * for 16-level (4-bit) Carta e-ink panels.
 * Strictly AAPCS-VFP compliant (uses only caller-saved q0-q3, q8-q15) and IDIV_COUNT=0.
 *
 * Math per pixel (matches 16-level Carta quantization):
 *   noise = bn_row64[x & 63] >> 4    (0..15 uniform blue-noise threshold)
 *   q     = min(255, y + noise) & 0xF0
 *   out   = q | (q >> 4)             (maps 16 levels evenly to 0x00, 0x11, ..., 0xFF)
 */
    .syntax unified
    .arch armv7-a
    .fpu neon
    .text
    .align 4

/*
 * void vda_neon_blue_noise_dither_row(
 *     uint8_t*       y8_row,    // r0: in-place Y8 row pointer
 *     const uint8_t* bn_row64,  // r1: 64-byte row from 64x64 blue-noise table
 *     uint32_t       width_px   // r2: multiple of 16
 * );
 */
    .global vda_neon_blue_noise_dither_row
    .type   vda_neon_blue_noise_dither_row, %function
vda_neon_blue_noise_dither_row:
    lsrs        r2, r2, #4              @ r2 = width_px >> 4 (IDIV_COUNT=0)
    beq         .Lbn_done

    /* Preload entire 64-byte blue-noise row into q8, q9, q10, q11 and >> 4 */
    vld1.8      {q8, q9}, [r1]!
    vld1.8      {q10, q11}, [r1]
    vshr.u8     q8, q8, #4
    vshr.u8     q9, q9, #4
    vshr.u8     q10, q10, #4
    vshr.u8     q11, q11, #4

    lsrs        r3, r2, #2
    beq         .Lbn_tail

.Lbn_loop64:
    pld         [r0, #128]
    mov         r1, r0
    vld1.8      {q0, q1}, [r1]!
    vld1.8      {q2, q3}, [r1]
    vqadd.u8    q0, q0, q8
    vqadd.u8    q1, q1, q9
    vqadd.u8    q2, q2, q10
    vqadd.u8    q3, q3, q11
    vsri.8      q0, q0, #4              @ copy high nibble into low nibble
    vsri.8      q1, q1, #4
    vsri.8      q2, q2, #4
    vsri.8      q3, q3, #4
    vst1.8      {q0, q1}, [r0]!
    vst1.8      {q2, q3}, [r0]!
    subs        r3, r3, #1
    bne         .Lbn_loop64

.Lbn_tail:
    ands        r2, r2, #3
    beq         .Lbn_done
.Lbn_loop16:
    vld1.8      {q0}, [r0]
    vqadd.u8    q0, q0, q8
    vmov        q8, q9
    vmov        q9, q10
    vsri.8      q0, q0, #4
    vst1.8      {q0}, [r0]!
    subs        r2, r2, #1
    bne         .Lbn_loop16

.Lbn_done:
    bx          lr
    .size   vda_neon_blue_noise_dither_row, .-vda_neon_blue_noise_dither_row
