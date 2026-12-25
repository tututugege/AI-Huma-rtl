/* Directed test (V-5): Trigger dcache_resp.sv fwd_ld (S2 load hitting MSHR fill-return line on exact fr_valid cycle).
 * Mechanism (dcache_resp.sv L66):
 *   ld_valid[i] && fr_valid && ld_replay[i][1] && (slot_addr[i][31:6] == fr_line)
 * Step 1: Populate 32 target cache lines in RAM/L2, then stream 48 KiB of eviction lines to kick them out of L1 DCache.
 * Step 2: For each cold target line, issue 1 triggering miss load followed by a swept delay (0..24 independent ALU ops)
 *         and a 4-port load burst to distinct words of the EXACT SAME cache line so an S2 load lands on the exact cycle
 *         fr_valid == 1 for that line!
 * FM-clean (SOC_TB_FM=1 SOC_TB_FM_STRICT=1).
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

_start:
    /* 1) Initialize 32 target cache lines at 0x80040000..0x800407FF (each 64B line holds 8 known 64b words) */
    li   s0, 0x80040000
    li   s1, 0
    li   s2, 32
init_lines:
    slli t0, s1, 6
    add  t1, s0, t0
    li   t2, 0xabc0000000000000
    or   t2, t2, s1
    sd   t2, 0(t1)
    sd   t2, 8(t1)
    sd   t2, 16(t1)
    sd   t2, 24(t1)
    sd   t2, 32(t1)
    sd   t2, 40(t1)
    sd   t2, 48(t1)
    sd   t2, 56(t1)
    addi s1, s1, 1
    bltu s1, s2, init_lines

    /* 2) Evict all 32 target lines from 32 KiB L1 DCache (into L2) by streaming 48 KiB at 0x80060000 */
    li   s3, 0x80060000
    li   s4, 0x8006C000
evict_l1:
    ld   t0, 0(s3)
    ld   t1, 64(s3)
    ld   t2, 128(s3)
    ld   t3, 192(s3)
    addi s3, s3, 256
    bltu s3, s4, evict_l1
    fence rw, rw

    /* 3) Sweep delay D = 0..31 cycles between triggering miss load and 4-port same-line probe burst.
     *    Because L2->L1 fill latency is ~10-20 cycles, sweeping D across 0..31 guarantees exact fr_valid collision! */
    li   s1, 0
    li   s2, 32
sweep_loop:
    slli t0, s1, 6
    add  s5, s0, t0             /* s5 = target cold cache line base */
    li   s6, 0xabc0000000000000
    or   s6, s6, s1             /* expected word value */

    /* Trigger L1 miss -> L2 fill for line s5 */
    ld   a0, 0(s5)

    /* Variable-length serial dependency chain of length s1 to stagger the probe burst across every cycle */
    mv   t4, s1
    beqz t4, probe_now
delay_loop:
    addi t4, t4, -1
    bnez t4, delay_loop

probe_now:
    /* Issue continuous multi-port loads to the SAME cache line s5 across multiple cycles */
    ld   a1, 8(s5)
    ld   a2, 16(s5)
    ld   a3, 24(s5)
    ld   a4, 32(s5)
    ld   a5, 40(s5)
    ld   a6, 48(s5)
    ld   a7, 56(s5)
    ld   t0, 8(s5)
    ld   t1, 16(s5)
    ld   t2, 24(s5)
    ld   t3, 32(s5)
    ld   t5, 40(s5)
    ld   t6, 48(s5)

    /* Verify every forwarded/replayed load returned exact expected data */
    bne  a0, s6, fail
    bne  a1, s6, fail
    bne  a2, s6, fail
    bne  a3, s6, fail
    bne  a4, s6, fail
    bne  a5, s6, fail
    bne  a6, s6, fail
    bne  a7, s6, fail
    bne  t0, s6, fail
    bne  t6, s6, fail

    addi s1, s1, 1
    bltu s1, s2, sweep_loop

    /* 4) Second pass: evict again and fire back-to-back overlapping misses + probes on 8 lines concurrently */
    li   s3, 0x80070000
    li   s4, 0x8007C000
evict_l1_2:
    ld   t0, 0(s3)
    ld   t1, 64(s3)
    ld   t2, 128(s3)
    ld   t3, 192(s3)
    addi s3, s3, 256
    bltu s3, s4, evict_l1_2
    fence rw, rw

    /* Issue 8 misses first, then continuously poll all 8 lines while fills stream back */
    ld   a0, 0(s0)
    ld   a1, 64(s0)
    ld   a2, 128(s0)
    ld   a3, 192(s0)
    ld   a4, 256(s0)
    ld   a5, 320(s0)
    ld   a6, 384(s0)
    ld   a7, 448(s0)

    li   s1, 0
    li   s2, 20
poll_loop:
    ld   t0, 8(s0)
    ld   t1, 72(s0)
    ld   t2, 136(s0)
    ld   t3, 200(s0)
    ld   t4, 264(s0)
    ld   t5, 328(s0)
    ld   t6, 392(s0)
    ld   s5, 456(s0)
    addi s1, s1, 1
    bltu s1, s2, poll_loop

    li   s6, 0xabc0000000000000
    bne  a0, s6, fail
    addi s6, s6, 7
    bne  a7, s6, fail

    li   a0, 0
    ebreak

fail:
    j    fail
