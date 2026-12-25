/* Directed test (V-5 / A-4): Exercise L3_OP_BYPASS_WR (partial-line write miss) & L3_OP_BYPASS_RD across all 4 slices.
 * Targets unmodeled uncached address 0x60000000:
 *   peripheral_axi (env_modeled==0) -> l2_cache (OP_BYPASS_WR/RD) -> l3_cache (L3_OP_BYPASS_WR/RD) -> SimDDR -> PhysMemory.
 * Covers:
 *   - All 4 L3 slices (addr[7:6] = 0, 1, 2, 3 -> +0x00, +0x40, +0x80, +0xC0)
 *   - Both low 32B half (addr[5]=0, +0x00) and high 32B half (addr[5]=1, +0x20 -> is_byp_hi=1)
 *   - Partial-line sub-word bypass writes & reads (sw/sh/sb + lwu/lhu/lbu) + 8-write VQD burst.
 * Note: Run with SOC_TB_FM=0 SOC_SVA=1 SOC_COV=all (function-model rejects 0x60000000 as OOB).
 *       Read-back data comparison verifies the A-5 fix in core_tile_mem.sv (pa_rd_resp_data_q 1-cycle latch aligned
 *       with ad_resp_valid[1]); L3 bypass data integrity is also verified by tests/l3_wave2_eq/run.sh.
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

_start:
    li   s0, 0x60000000         /* unmodeled uncached bypass region -> routes through L2/L3 bypass to SimDDR */
    li   s1, 0                  /* slice index 0..3 */
    li   s2, 4

slice_loop:
    slli t0, s1, 6              /* slice stride = 64B */
    add  s3, s0, t0             /* low 32B half of slice s1 */
    addi s4, s3, 32             /* high 32B half of slice s1 (addr[5]=1 -> is_byp_hi=1) */

    /* 1) Low 32B beat: 32/16/8-bit partial-line bypass write misses + bypass read misses + readback check */
    li   t1, 0x13579bd0
    or   t1, t1, s1
    sw   t1, 0(s3)
    lwu  t2, 0(s3)
    bne  t2, t1, fail

    li   t3, 0xbeef
    sh   t3, 4(s3)
    lhu  t4, 4(s3)
    bne  t4, t3, fail

    li   t5, 0x5a
    sb   t5, 6(s3)
    lbu  t6, 6(s3)
    bne  t6, t5, fail

    /* 2) High 32B beat (addr[5]=1): 32/16/8-bit partial-line bypass write misses + bypass read misses + readback check */
    li   t1, 0x2468ace0
    or   t1, t1, s1
    sw   t1, 0(s4)
    lwu  t2, 0(s4)
    bne  t2, t1, fail

    li   t3, 0xcafe
    sh   t3, 4(s4)
    lhu  t4, 4(s4)
    bne  t4, t3, fail

    li   t5, 0xa5
    sb   t5, 7(s4)
    lbu  t6, 7(s4)
    bne  t6, t5, fail

    addi s1, s1, 1
    bltu s1, s2, slice_loop

    /* 3) Burst of 8 consecutive bypass writes across all 4 slices & both 32B beats to stress L3 wr_q/vqd */
    li   s5, 0x60001000
    li   t0, 0xdead0001
    sw   t0, 0(s5)
    addi t0, t0, 1
    sw   t0, 64(s5)
    addi t0, t0, 1
    sw   t0, 128(s5)
    addi t0, t0, 1
    sw   t0, 192(s5)
    addi t0, t0, 1
    sw   t0, 32(s5)
    addi t0, t0, 1
    sw   t0, 96(s5)
    addi t0, t0, 1
    sw   t0, 160(s5)
    addi t0, t0, 1
    sw   t0, 224(s5)

    lwu  t1, 0(s5)
    li   t3, 0xdead0001
    bne  t1, t3, fail
    lwu  t2, 224(s5)
    li   t4, 0xdead0008
    bne  t2, t4, fail

    li   a0, 0
    ebreak

fail:
    j    fail
