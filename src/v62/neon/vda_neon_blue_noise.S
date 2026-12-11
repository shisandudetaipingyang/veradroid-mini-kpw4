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
    push        {r4, lr}
    lsrs        r2, r2, #4              @ r2 = width_px >> 4 (IDIV_COUNT=0)
    beq         .Lbn_done

    /* Preload entire 64-byte blue-noise row into q8, q9, q10, q11 and >> 4 */
    vld1.8      {q8, q9}, [r1]!
    vld1.8      {q10, q11}, [r1]
    vshr.u8     q8, q8, #4
    vshr.u8     q9, q9, #4
    vshr.u8     q10, q10, #4
    vshr.u8     q11, q11, #4
    vmov.u8     q12, #0xF0              @ 4-bit quantization mask

    mov         r3, #0                  @ tile selector 0..3 (x >> 4) & 3

.Lbn_loop16:
    pld         [r0, #64]
    vld1.8      {q0}, [r0]              @ Load 16 Y8 pixels

    /* Select matching 16-byte blue-noise slice (q8..q11) via branchless-friendly table */
    and         r4, r3, #3
    cmp         r4, #0
    beq         .Lsel0
    cmp         r4, #1
    beq         .Lsel1
    cmp         r4, #2
    beq         .Lsel2
    vmov        q1, q11
    b           .Ldither
.Lsel0:
    vmov        q1, q8
    b           .Ldither
.Lsel1:
    vmov        q1, q9
    b           .Ldither
.Lsel2:
    vmov        q1, q10

.Ldither:
    vqadd.u8    q2, q0, q1              @ Saturating add: min(255, y + (bn >> 4))
    vand        q2, q2, q12             @ Quantize to top 4 bits (0x00, 0x10, ..., 0xF0)
    vshr.u8     q3, q2, #4              @ Replicate nibble: 0x00, 0x11, ..., 0xFF
    vorr        q2, q2, q3
    vst1.8      {q2}, [r0]!

    add         r3, r3, #1
    subs        r2, r2, #1
    bne         .Lbn_loop16

.Lbn_done:
    pop         {r4, pc}
    .size   vda_neon_blue_noise_dither_row, .-vda_neon_blue_noise_dither_row
