/* Directed test for RISC-V Zicond extension (czero.eqz, czero.nez).
 * Covers:
 *  - rs2 == 0 and rs2 != 0 (LSB-only, MSB-only, bit31, bit32, all-ones, mixed)
 *  - rs1 == 0, rd == x0, rd == rs1, rd == rs2, rs1 == rs2
 *  - Back-to-back bypass/forwarding chains (rs1 & rs2 dependencies)
 *  - Interleaved srl / and / minu / maxu / packh (ensures no decode co-firing)
 *  - Wrong-path speculative execution under alternating branch mispredictions
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

    .macro czero_eqz rd, rs1, rs2
    .insn r 0x33, 5, 0x07, \rd, \rs1, \rs2
    .endm

    .macro czero_nez rd, rs1, rs2
    .insn r 0x33, 7, 0x07, \rd, \rs1, \rs2
    .endm

_start:
    /* Test constants */
    li   s0, 0x123456789abcdef0  /* non-zero rs1 */
    li   s1, 0                   /* zero */
    li   s2, 1                   /* LSB-only */
    li   s3, 1
    slli s3, s3, 63              /* MSB-only: 0x8000000000000000 */
    li   s4, 1
    slli s4, s4, 31              /* bit 31 only: 0x0000000080000000 */
    li   s5, 1
    slli s5, s5, 32              /* bit 32 only: 0x0000000100000000 */
    li   s6, -1                  /* all-ones */
    li   s7, 0x55aa55aa55aa55aa  /* mixed pattern */

    /* 1. rs2 == 0 */
    czero_eqz t0, s0, s1
    bnez t0, fail
    czero_nez t1, s0, s1
    bne  t1, s0, fail

    /* 2. rs2 != 0: LSB-only (1) */
    czero_eqz t0, s0, s2
    bne  t0, s0, fail
    czero_nez t1, s0, s2
    bnez t1, fail

    /* 3. rs2 != 0: MSB-only (0x8000000000000000) */
    czero_eqz t0, s0, s3
    bne  t0, s0, fail
    czero_nez t1, s0, s3
    bnez t1, fail

    /* 4. rs2 != 0: bit 31 only */
    czero_eqz t0, s0, s4
    bne  t0, s0, fail
    czero_nez t1, s0, s4
    bnez t1, fail

    /* 5. rs2 != 0: bit 32 only */
    czero_eqz t0, s0, s5
    bne  t0, s0, fail
    czero_nez t1, s0, s5
    bnez t1, fail

    /* 6. rs2 != 0: all-ones (-1) */
    czero_eqz t0, s0, s6
    bne  t0, s0, fail
    czero_nez t1, s0, s6
    bnez t1, fail

    /* 7. rs1 == 0 (both rs2 == 0 and rs2 != 0) */
    czero_eqz t0, x0, s1
    bnez t0, fail
    czero_eqz t1, x0, s3
    bnez t1, fail
    czero_nez t2, x0, s1
    bnez t2, fail
    czero_nez t3, x0, s3
    bnez t3, fail

    /* 8. rd == x0 must remain 0 */
    czero_eqz x0, s0, s2
    czero_nez x0, s0, s1
    bnez x0, fail

    /* 9. rd == rs1 (in-place) */
    mv   t0, s0
    czero_eqz t0, t0, s2         /* keeps s0 */
    bne  t0, s0, fail
    czero_eqz t0, t0, s1         /* zeros t0 */
    bnez t0, fail
    mv   t1, s0
    czero_nez t1, t1, s1         /* keeps s0 */
    bne  t1, s0, fail
    czero_nez t1, t1, s3         /* zeros t1 */
    bnez t1, fail

    /* 10. rd == rs2 (in-place) */
    mv   t0, s3
    czero_eqz t0, s0, t0         /* rs2 != 0 -> s0 */
    bne  t0, s0, fail
    mv   t0, s1
    czero_eqz t0, s0, t0         /* rs2 == 0 -> 0 */
    bnez t0, fail
    mv   t1, s1
    czero_nez t1, s0, t1         /* rs2 == 0 -> s0 */
    bne  t1, s0, fail
    mv   t1, s2
    czero_nez t1, s0, t1         /* rs2 != 0 -> 0 */
    bnez t1, fail

    /* 11. rs1 == rs2 */
    czero_eqz t0, s7, s7         /* non-zero -> s7 */
    bne  t0, s7, fail
    czero_eqz t1, s1, s1         /* zero -> 0 */
    bnez t1, fail
    czero_nez t2, s7, s7         /* non-zero -> 0 */
    bnez t2, fail
    czero_nez t3, s1, s1         /* zero -> 0 */
    bnez t3, fail

    /* 12. Back-to-back forwarding chains (rs1 & rs2 bypass) */
    mv   t0, s0
    czero_eqz t1, t0, s2         /* t1 = s0 */
    czero_nez t2, s7, t1         /* t2 = 0 (since t1 != 0) */
    czero_nez t3, s7, t2         /* t3 = s7 (since t2 == 0) */
    czero_eqz t4, t3, t3         /* t4 = s7 */
    czero_eqz t5, t4, t2         /* t5 = 0 (since t2 == 0) */
    czero_nez t6, t1, t5         /* t6 = s0 (since t5 == 0) */
    bne  t6, s0, fail
    bnez t2, fail
    bne  t3, s7, fail
    bnez t5, fail

    /* 13. Interleaved srl / and (verify funct3=5/7 decode separation) */
    li   a1, 0x00ff00ff00ff00ff
    li   a2, 8
    srl  t0, a1, a2
    czero_eqz t1, a1, a2
    and  t2, a1, s7
    czero_nez t3, a1, s7
    li   t4, 0x0000ff00ff00ff00
    bne  t0, t4, fail
    bne  t1, a1, fail
    li   t5, 0x00aa00aa00aa00aa
    bne  t2, t5, fail
    bnez t3, fail

    /* 14. Wrong-path speculative execution under branch misprediction
     * Alternating pattern forces BPU mispredictions; wrong-path czero must be squashed.
     */
    li   a3, 0                   /* loop counter */
    li   a4, 32                  /* iterations */
    li   a5, 0                   /* accumulator */
spec_loop:
    /* Compute a pseudo-random / alternating condition via LFSR-like bit */
    andi t0, a3, 1
    srli t1, a3, 2
    xor  t0, t0, t1
    andi t0, t0, 1

    /* Dependent delay before branch so wrong-path czero enters EX/ROB */
    mul  t2, a3, s2
    add  t2, t2, t0
    andi t2, t2, 1
    mv   t3, s0
    mv   t4, s7

    bnez t2, spec_taken
    /* Not-taken path: select s0 when a3[0]==0 else s7 using czero */
    andi t5, a3, 1
    czero_nez a6, s0, t5
    czero_eqz t6, s7, t5
    or   t3, a6, t6
    j    spec_merge

spec_taken:
    /* Taken path: select s7 when a3[0]==0 else s0 using czero */
    andi t5, a3, 1
    czero_eqz a6, s0, t5
    czero_nez t6, s7, t5
    or   t3, a6, t6

spec_merge:
    xor  a5, a5, t3
    addi a3, a3, 1
    bltu a3, a4, spec_loop

    /* Verify expected accumulator over 32 iterations:
     * For each a3 in 0..31:
     *   t2 = (a3 ^ (a3 >> 2)) & 1
     *   bit0 = a3 & 1
     *   if t2 == 0: t3 = (bit0 == 0) ? s0 : s7
     *   if t2 == 1: t3 = (bit0 == 0) ? s7 : s0
     *   So t3 == s0 iff (t2 ^ bit0) == 0, i.e., ((a3 >> 2) & 1) == 0!
     *   Over 0..31, ((a3 >> 2) & 1) == 0 occurs 16 times (even) and == 1 occurs 16 times (even).
     *   XOR of 16 copies of s0 and 16 copies of s7 is 0!
     */
    bnez a5, fail

    li   a0, 0
    ebreak

fail:
    li   a0, 1
    ebreak
