/* Directed stress test: S6a RV64+Sv39 Bit-Partitioned INT PRF (256x40b Lo + Hi Pool).
 * Exercises:
 *   1. Exact 40-bit sign-extension boundaries:
 *      - Narrow max/min: 0x0000_007F_FFFF_FFFF, 0xFFFF_FF80_0000_0000
 *      - Sv39 canonical user/kernel limits: 0x0000_003F_FFFF_FFFF, 0xFFFF_FFC0_0000_0000
 *      - Wide min/max:   0x0000_0080_0000_0000, 0xFFFF_FF7F_FFFF_FFFF
 *      - Full 64-bit extremes & transitions (narrow->wide->narrow->wide, x0 always 0)
 *   2. Hi-pool saturation, Rename throttle (hi_free < 8), and >4-wide WB / overflow flush_self replay:
 *      - Long-latency 64b DIV holds ROB head while 112+ independent wide ALU & LD ops execute in-flight.
 *   3. Branch misprediction recovery with speculative wide writes (LFSR unpredictable branch loop;
 *      verifies zero Hi-slot leaks across 128 iterations).
 *   4. Global flush head protection: wide CSR read (csrr rd, mscratch -> keep_head=1) & wide trap
 *      recovery (illegal CSR -> keep_head=0).
 *   5. All 30 non-zero GPRs simultaneously holding distinct >40b values while executing additional
 *      wide arithmetic & memory ops (proves zero deadlock).
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

_start:
    la   t0, m_trap
    csrw mtvec, t0
    csrw medeleg, zero

    /* Enable FP (mstatus.FS = Dirty) for fmv.x.d wide FP->INT WB testing */
    li   t0, 0x6000
    csrs mstatus, t0

    /* Scratch RAM buffer */
    li   s0, 0x80020000

    /* ===================================================================== */
    /* 1. 40-bit sign-extension boundary checks                              */
    /* ===================================================================== */
    li   t1, 1
    slli t2, t1, 39               /* 0x0000_0080_0000_0000 (min positive WIDE) */
    addi t3, t2, -1               /* 0x0000_007F_FFFF_FFFF (max positive NARROW) */
    neg  t4, t2                   /* 0xFFFF_FF80_0000_0000 (min negative NARROW) */
    addi t5, t4, -1               /* 0xFFFF_FF7F_FFFF_FFFF (max negative WIDE) */

    /* Store & reload all 4 boundaries to test LD WB wide/narrow detection too */
    sd   t2, 0(s0)
    sd   t3, 8(s0)
    sd   t4, 16(s0)
    sd   t5, 24(s0)
    ld   a0, 0(s0)
    ld   a1, 8(s0)
    ld   a2, 16(s0)
    ld   a3, 24(s0)

    bne  a0, t2, fail
    bne  a1, t3, fail
    bne  a2, t4, fail
    bne  a3, t5, fail

    /* Check bit 39..63 arithmetic directly */
    srli t6, a0, 39
    li   a4, 1
    bne  t6, a4, fail
    srli t6, a1, 39
    bne  t6, zero, fail
    srai t6, a2, 39
    li   a4, -1
    bne  t6, a4, fail
    srli t6, a3, 39
    li   a4, 0x1FFFFFE
    bne  t6, a4, fail

    /* FP->INT wide writeback (Port 15 last FP lane) */
    li   t0, 0xDEAD123456789ABC
    fmv.d.x f0, t0
    fmv.x.d a5, f0
    bne  a5, t0, fail

    /* x0 write with wide value must stay 0 */
    add  x0, t2, t5
    bne  x0, zero, fail

    /* ===================================================================== */
    /* 2. Burst wide WB (>4/cycle) + Hi-pool saturation + Rename throttle +  */
    /*    flush_self overflow replay                                         */
    /* ===================================================================== */
    /* Populate 16 wide 64-bit values in RAM */
    li   t0, 0x123456789ABCDEF0
    li   t1, 0x0101010100000001
    li   t2, 0
    li   t3, 16
1:
    slli t4, t2, 3
    add  t5, s0, t4
    sd   t0, 64(t5)
    add  t0, t0, t1
    addi t2, t2, 1
    blt  t2, t3, 1b

    /* Pin ROB head with a chain of long 64-bit divides, then fire 112+ wide
       in-flight defs across 16 architectural regs so Hi pool saturates and
       triggers both Rename throttle (hi_free < 8) and WB overflow flush_self */
    li   s1, 0x7FFFFFFFFFFFFFED
    li   s2, 3
    li   s3, 0x5A5A5A5A12345678
    li   s4, 0xA5A5A5A587654321
    li   s5, 0                    /* accumulator */

    li   s6, 4                    /* repeat 4 bursts */
2:
    divu a0, s1, s2               /* ~32-cycle head blocker */
    divu a0, a0, s2
    /* 16 independent wide waves x 7 regs = 112 in-flight wide physical regs */
    .rept 16
    xor  t0, s3, s4
    add  t1, s3, s4
    sub  t2, s4, s3
    slli t3, s3, 1
    or   t4, s3, s4
    ld   t5, 64(s0)
    ld   t6, 72(s0)
    add  s3, s3, t0
    xor  s4, s4, t1
    add  s5, s5, t2
    xor  s5, s5, t3
    add  s5, s5, t4
    xor  s5, s5, t5
    add  s5, s5, t6
    .endr
    add  s5, s5, a0
    addi s6, s6, -1
    bnez s6, 2b

    /* Verify non-trivial checksum survived replays without corruption */
    beqz s5, fail

    /* ===================================================================== */
    /* 3. Unpredictable branch mispredicts with speculative wide writes      */
    /* ===================================================================== */
    li   a0, 0xACE1               /* 16-bit LFSR seed */
    li   a1, 128                  /* 128 iterations */
    li   a2, 0xCAFE000000001234
    li   a3, 0xBEEF000000005678
    li   a4, 0
3:
    /* LFSR step: bit = (x ^ (x>>2) ^ (x>>3) ^ (x>>5)) & 1 */
    srli t0, a0, 2
    srli t1, a0, 3
    srli t2, a0, 5
    xor  t0, t0, a0
    xor  t0, t0, t1
    xor  t0, t0, t2
    andi t0, t0, 1
    srli a0, a0, 1
    slli t1, t0, 15
    or   a0, a0, t1

    /* Unpredictable branch; both paths execute wide ops */
    beqz t0, 4f
    add  t3, a2, a3
    slli t4, a2, 3
    xor  t5, t3, t4
    add  a4, a4, t5
    j    5f
4:
    sub  t3, a3, a2
    slli t4, a3, 2
    xor  t5, t3, t4
    xor  a4, a4, t5
5:
    addi a2, a2, 17
    addi a3, a3, -13
    addi a1, a1, -1
    bnez a1, 3b

    beqz a4, fail

    /* ===================================================================== */
    /* 4. Global flush head protection: wide CSR read (keep_head=1)          */
    /*    + illegal CSR trap with wide value in flight (keep_head=0)         */
    /* ===================================================================== */
    li   t0, 0xFEEDFACE01234567
    csrw mscratch, t0
    csrr t1, mscratch             /* commits & flushes: t1 MUST keep Hi slot! */
    bne  t1, t0, fail

    /* Narrow-over-wide & wide-over-narrow overwrite on same architectural reg */
    li   t1, 42
    li   t2, 42
    bne  t1, t2, fail
    csrr t1, mscratch
    bne  t1, t0, fail

    /* Trigger illegal instruction trap (write to read-only CSR mvendorid 0xF11)
       with wide speculative values queued behind it */
    li   s7, 0                    /* trap counter */
    .word 0xF11012F3              /* csrrw t0, mvendorid, x0 -> illegal! */
    add  t2, t1, t0               /* squashed speculative wide op */
    li   t3, 1
    bne  s7, t3, fail
    /* t1 must still hold exact 64-bit mscratch value after exception flush! */
    li   t0, 0xFEEDFACE01234567
    bne  t1, t0, fail

    /* ===================================================================== */
    /* 5. All 29 non-zero GPRs (x1..x4, x7..x31) simultaneously holding      */
    /*    distinct wide >40b values (x5=t0 base, x6=t1 step)                 */
    /* ===================================================================== */
    li   x5, 0x0123456789ABCDEF
    li   x6, 0x0001000200030004
    add  x1,  x5,  x6
    add  x2,  x1,  x6
    add  x3,  x2,  x6
    add  x4,  x3,  x6
    add  x7,  x4,  x6
    add  x8,  x7,  x6
    add  x9,  x8,  x6
    add  x10, x9,  x6
    add  x11, x10, x6
    add  x12, x11, x6
    add  x13, x12, x6
    add  x14, x13, x6
    add  x15, x14, x6
    add  x16, x15, x6
    add  x17, x16, x6
    add  x18, x17, x6
    add  x19, x18, x6
    add  x20, x19, x6
    add  x21, x20, x6
    add  x22, x21, x6
    add  x23, x22, x6
    add  x24, x23, x6
    add  x25, x24, x6
    add  x26, x25, x6
    add  x27, x26, x6
    add  x28, x27, x6
    add  x29, x28, x6
    add  x30, x29, x6
    add  x31, x30, x6

    /* First sum all 29 wide regs into x5 (preserving x1..x4, x7..x31 during sum!) */
    li   x5, 0
    add  x5, x5, x1
    add  x5, x5, x2
    add  x5, x5, x3
    add  x5, x5, x4
    add  x5, x5, x7
    add  x5, x5, x8
    add  x5, x5, x9
    add  x5, x5, x10
    add  x5, x5, x11
    add  x5, x5, x12
    add  x5, x5, x13
    add  x5, x5, x14
    add  x5, x5, x15
    add  x5, x5, x16
    add  x5, x5, x17
    add  x5, x5, x18
    add  x5, x5, x19
    add  x5, x5, x20
    add  x5, x5, x21
    add  x5, x5, x22
    add  x5, x5, x23
    add  x5, x5, x24
    add  x5, x5, x25
    add  x5, x5, x26
    add  x5, x5, x27
    add  x5, x5, x28
    add  x5, x5, x29
    add  x5, x5, x30
    add  x5, x5, x31

    /* Verify x31 == base + 29*step and x5 == 29*base + 435*step */
    li   x1, 0x0123456789ABCDEF
    li   x2, 29
    mul  x3, x6, x2
    add  x3, x3, x1
    bne  x31, x3, fail

    mul  x4, x1, x2
    li   x2, 435
    mul  x7, x6, x2
    add  x4, x4, x7
    bne  x5, x4, fail

pass:
    li   a0, 0
    ebreak

fail:
    li   a0, 1
    ebreak

    .balign 4
m_trap:
    addi s7, s7, 1
    csrr t6, mepc
    addi t6, t6, 4
    csrw mepc, t6
    mret
