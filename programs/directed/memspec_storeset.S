/* Directed test for EXP-077 (LSU Store Sets + 1-cycle post-DTLB 32-bit PA violation check + 4-bit confidence decay):
 *   Part A: 4KB false-alias PA check (late store to 0x80002010, load from 0x80003010 -- same 12-bit offset 0x010,
 *           different 4KB page). Old 12-bit VA check suffers false violations; new 32-bit PA check has 0 violations.
 *   Part B: Store Set selective blocking (late store S1 -> T1, independent late store S2 -> U1, load L1 <- T1,
 *           independent load L2 <- U2). After training (L1, S1), L1 waits only for S1 and bypasses S2; L2 bypasses both.
 *   Part C: Dynamic confidence false-wait decay (S3/L3 conflict once -> conf=8, then run disjoint accesses so false-wait
 *           feedback decrements conf below threshold 8 and restores speculation).
 * No branch depends on a speculatively loaded value; FM checks every committed load and accumulation in s5/s6.
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

    .macro CHAIN n
    mv   t1, s0
    .rept \n
#ifdef RV64
    lwu  t1, 0(t1)
#else
    lw   t1, 0(t1)
#endif
    .endr
    .endm

_start:
    li   s0, 0x80001000         /* P: pointer chain root holding 0x80001000 */
    li   a0, 0x80002010         /* T1 (page 2, offset 0x010) */
    li   a1, 0x80003010         /* T2 (page 3, offset 0x010 -- 4KB alias of T1!) */
    li   a2, 0x80002040         /* U1 */
    li   a3, 0x80002080         /* U2 */
    li   a4, 0x80002020         /* T3 */
    li   a5, 0x80002060         /* U3 */

    /* Initialize memory words */
    li   t0, 0x11110001
    sw   t0, 0(a0)
    li   t0, 0x22220002
    sw   t0, 0(a1)
    li   t0, 0x33330003
    sw   t0, 0(a2)
    li   t0, 0x44440004
    sw   t0, 0(a3)
    li   t0, 0x55550005
    sw   t0, 0(a4)
    li   t0, 0x66660006
    sw   t0, 0(a5)

    li   s1, 1
    li   s5, 0
    li   s6, 0

    /* ---- Part A: 16 iterations of 4KB false-alias store/load (same 12b offset 0x010, diff page) ---- */
    li   s3, 16
loop_a:
    CHAIN 5
    li   t2, 0x1010
    add  t1, t1, t2             /* t1 = 0x80002010 (late) */
    addi s1, s1, 1
    sw   s1, 0(t1)              /* late store to 0x80002010 */
    lw   t3, 0(a1)              /* early load from 0x80003010 (4KB alias, disjoint PA!) */
    add  s5, s5, t3
    addi s6, s6, 1
    addi s3, s3, -1
    bnez s3, loop_a

    /* ---- Part B: 12 iterations of Store Set selective blocking (L1 pairs with S1, bypasses S2) ---- */
    li   s3, 12
loop_b:
    CHAIN 4
    li   t2, 0x1010
    add  t4, t1, t2             /* t4 = 0x80002010 (S1 late addr) */
    CHAIN 6
    li   t2, 0x1040
    add  t5, t1, t2             /* t5 = 0x80002040 (S2 even later addr, independent!) */
    addi s1, s1, 3
    sw   s1, 0(t4)              /* S1 -> T1 */
    addi t6, s1, 7
    sw   t6, 0(t5)              /* S2 -> U1 */
    lw   t3, 0(a0)              /* L1 <- T1 (depends on S1, independent of S2) */
    lw   t0, 0(a3)              /* L2 <- U2 (independent of both S1 and S2) */
    add  s5, s5, t3
    add  s5, s5, t0
    addi s6, s6, 1
    addi s3, s3, -1
    bnez s3, loop_b

    /* ---- Part C: 14 iterations of confidence false-wait decay ---- */
    /* Iter 0: load ptr = T3 (0x80002020) conflicts with late store S3 -> T3 (trains conf=8).
     * Iters 1..13: load ptr = U3 (0x80002060) disjoint from S3 -> false waits decay conf below 8. */
    li   s3, 14
    mv   s2, a4                 /* iter 0 reads T3 */
loop_c:
    CHAIN 5
    li   t2, 0x1020
    add  t4, t1, t2             /* t4 = 0x80002020 (late store addr -> T3) */
    addi s1, s1, 5
    sw   s1, 0(t4)              /* S3 -> T3 */
    lw   t3, 0(s2)              /* L3 <- T3 (iter 0), then U3 (iters 1..13) */
    add  s5, s5, t3
    mv   s2, a5                 /* switch subsequent iterations to disjoint U3 */
    addi s6, s6, 1
    addi s3, s3, -1
    bnez s3, loop_c

    li   a0, 0
    ebreak

    .org 0x1000
    .word 0x80001000
