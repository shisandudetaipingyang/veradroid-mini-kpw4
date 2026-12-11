/*
 * src/v62/neon/vda_neon_row_diff.S
 * Hand-written ARMv7-A + NEON single-pass RGB_565 -> Y8 + 128-bit row hash.
 * Strictly AAPCS-VFP compliant (preserves d8-d15) and IDIV_COUNT=0.
 */
    .syntax unified
    .arch armv7-a
    .fpu neon
    .text
    .align 4

/*
 * void vda_neon_rgb565_to_y8_hash_row(
 *     const uint16_t* src_rgb565,  // r0: row RGB_565 pointer (1072 px = 67 * 16)
 *     uint8_t*        dst_y8,      // r1: Cacheable RAM shadow row buffer
 *     uint32_t        width_px,    // r2: multiple of 16
 *     uint32_t        out_hash[4]  // r3: output 128-bit row fingerprint
 * );
 *
 * Register allocation (zero overlap, AAPCS-safe):
 *   q0, q1        : 16 loaded RGB_565 pixels
 *   q2 (d4, d5)   : R[0..15] u8
 *   q3 (d6, d7)   : G[0..15] u8
 *   q4 (d8, d9)   : B[0..15] u8          (callee-saved via vpush {d8-d15})
 *   q5, q6        : extraction scratch   (callee-saved via vpush {d8-d15})
 *   q7 (d14, d15) : d14 = #77, d15 = #150(callee-saved via vpush {d8-d15})
 *   q8, q9        : u16 multiply-accumulate
 *   q10 (d20,d21) : output Y8[0..15]
 *   q11           : hash shift temp
 *   q12           : #0x001F (B5 mask)
 *   q13           : #0x003F (G6 mask)
 *   q14 (d28,d29) : d28 = #29
 *   q15 (d30,d31) : 128-bit row hash accumulator
 */
    .global vda_neon_rgb565_to_y8_hash_row
    .type   vda_neon_rgb565_to_y8_hash_row, %function
vda_neon_rgb565_to_y8_hash_row:
    push        {r4, lr}
    vpush       {d8-d15}

    vmov.u8     q15, #0                 @ 128-bit hash accumulator = 0
    lsrs        r2, r2, #4              @ r2 = width_px >> 4 (IDIV_COUNT=0)
    beq         .Lstore_hash

    vmov.u16    q12, #0x001F            @ B5 mask
    vmov.u16    q13, #0x003F            @ G6 mask
    vmov.u8     d14, #77                @ R weight
    vmov.u8     d15, #150               @ G weight
    vmov.u8     d28, #29                @ B weight

.Lloop16:
    pld         [r0, #128]              @ Prefetch next RGB_565 cachelines

    /* Load 16 RGB_565 pixels */
    vld1.16     {q0, q1}, [r0]!

    /* R5 -> R8 (r5 << 3): d4 = R[0..7], d5 = R[8..15] */
    vshr.u16    q5, q0, #11
    vshr.u16    q6, q1, #11
    vshl.u16    q5, q5, #3
    vshl.u16    q6, q6, #3
    vmovn.u16   d4, q5
    vmovn.u16   d5, q6

    /* G6 -> G8 (g6 << 2): d6 = G[0..7], d7 = G[8..15] */
    vshr.u16    q5, q0, #5
    vshr.u16    q6, q1, #5
    vand        q5, q5, q13
    vand        q6, q6, q13
    vshl.u16    q5, q5, #2
    vshl.u16    q6, q6, #2
    vmovn.u16   d6, q5
    vmovn.u16   d7, q6

    /* B5 -> B8 (b5 << 3): d8 = B[0..7], d9 = B[8..15] */
    vand        q5, q0, q12
    vand        q6, q1, q12
    vshl.u16    q5, q5, #3
    vshl.u16    q6, q6, #3
    vmovn.u16   d8, q5
    vmovn.u16   d9, q6

    /* Y = (77*R + 150*G + 29*B) >> 8 */
    vmull.u8    q8, d4, d14             @ 77 * R[0..7]
    vmlal.u8    q8, d6, d15             @ + 150 * G[0..7]
    vmlal.u8    q8, d8, d28             @ + 29 * B[0..7]
    vshrn.u16   d20, q8, #8             @ d20 = Y8[0..7]

    vmull.u8    q9, d5, d14             @ 77 * R[8..15]
    vmlal.u8    q9, d7, d15             @ + 150 * G[8..15]
    vmlal.u8    q9, d9, d28             @ + 29 * B[8..15]
    vshrn.u16   d21, q9, #8             @ d21 = Y8[8..15]

    /* Sequential burst store to Cacheable RAM shadow buffer */
    vst1.8      {q10}, [r1]!

    /* 128-bit order-sensitive row fingerprint: q15 = ((q15 << 1) ^ q10) + q10 */
    vshl.u32    q11, q15, #1
    veor        q15, q11, q10
    vadd.u32    q15, q15, q10

    subs        r2, r2, #1
    bne         .Lloop16

.Lstore_hash:
    vst1.32     {q15}, [r3]

    vpop        {d8-d15}
    pop         {r4, pc}
    .size   vda_neon_rgb565_to_y8_hash_row, .-vda_neon_rgb565_to_y8_hash_row
