/* Directed test: 36-bit Physical Address Space (PA_BITS=36, 64 GiB, PPN=24b)
 * Exercises FM <-> TM <-> RTL on:
 *   1. Bare M-mode high-PA load/store at 6 GiB (0x1_8000_0000), 32 GiB (0x8_0000_0000),
 *      and top page of 64 GiB (0xF_FFFF_F000), verifying no 32-bit wrap aliasing with 0x8004_0000.
 *   2. Sv39 with high-PA page tables:
 *      - satp.PPN = 0x180010 (root L2 at PA 0x1_8001_0000, uses satp[20])
 *      - L1 at PA 0x8_0001_1000 (PPN 0x800011, uses MSB bit 35)
 *      - L0 at PA 0xF_8001_2000 (PPN 0xF80012, top nibble 4'hF)
 *   3. S-mode loads/stores (byte/half/word/dword), STLF, lr.d/sc.d, amoadd.d at 6 GiB & 64 GiB-8K.
 *   4. VIPT cross-color aliasing at high PA (VA 0x0000 & VA 0x3000 -> PA 0x1_8002_0000).
 *   5. S-mode instruction fetch & execution at PA 0x8_0002_1000 (32 GiB: ICache+FDIP+ITLB+L2+L3+DDR).
 *   6. 2 MiB megapage at PA 0x4_0020_0000 (16 GiB) & 1 GiB gigapage at PA 0xC_0000_0000 (48 GiB).
 *   7. PA >= 64 GiB (PPN bit 24 / pte[34] = 1) faults cleanly:
 *      - leaf Load Page Fault (cause 13), Store Page Fault (cause 15), Fetch Page Fault (cause 12)
 *      - non-leaf PTE PA >= 64 GiB Load Page Fault (cause 13).
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

_start:
    /* ---- Phase 1: Bare M-mode high-PA non-aliasing check ---- */
    li   t0, 0x080040000
    li   t1, 0x180000000
    li   t2, 0x800000000
    li   t3, 0xFFFFFF000

    li   t4, 0x1111222233330001
    li   t5, 0x1111222233330002
    li   t6, 0x1111222233330003
    li   a1, 0x1111222233330004
    sd   t4, 0(t0)
    sd   t5, 0(t1)
    sd   t6, 0(t2)
    sd   a1, 0(t3)

    ld   a2, 0(t0)
    bne  a2, t4, fail
    ld   a2, 0(t1)
    bne  a2, t5, fail
    ld   a2, 0(t2)
    bne  a2, t6, fail
    ld   a2, 0(t3)
    bne  a2, a1, fail

    /* ---- Phase 2: Build Sv39 page tables in high PA (>4 GiB) ---- */
    /* Zero L2 (0x1_8001_0000), L1 (0x8_0001_1000), L0 (0xF_8001_2000) */
    li   a0, 0x180010000
    jal  ra, zero_page
    li   a0, 0x800011000
    jal  ra, zero_page
    li   a0, 0xF80012000
    jal  ra, zero_page

    /* L2[2] (VA 0x8000_0000, 1 GiB identity leaf) -> PA 0x0_8000_0000 (V|R|W|X|A|D = 0xCF) */
    li   t0, 0x180010010
    li   t1, (0x080000 << 10) | 0xCF
    sd   t1, 0(t0)

    /* L2[1] (VA 0x4000_0000, 1 GiB gigapage leaf) -> PA 0xC_0000_0000 (48 GiB) */
    li   t0, 0x180010008
    li   t1, (0xC00000 << 10) | 0xCF
    sd   t1, 0(t0)

    /* L2[0] -> L1 at PA 0x8_0001_1000 (PPN = 0x800011, non-leaf V=1) */
    li   t0, 0x180010000
    li   t1, (0x800011 << 10) | 0x01
    sd   t1, 0(t0)

    /* L1[0] -> L0 at PA 0xF_8001_2000 (PPN = 0xF80012, non-leaf V=1) */
    li   t0, 0x800011000
    li   t1, (0xF80012 << 10) | 0x01
    sd   t1, 0(t0)

    /* L1[1] (VA 0x0020_0000, 2 MiB megapage leaf) -> PA 0x4_0020_0000 (16 GiB + 2 MiB) */
    li   t0, 0x800011008
    li   t1, (0x400200 << 10) | 0xCF
    sd   t1, 0(t0)

    /* L1[2] (VA 0x0040_0000, illegal non-leaf PA = 64 GiB, pte[34] = 1) */
    li   t0, 0x800011010
    li   t1, (1 << 34) | 0x01
    sd   t1, 0(t0)

    /* L0[0] (VA 0x0000) -> PA 0x1_8002_0000 (6 GiB data page) */
    li   t0, 0xF80012000
    li   t1, (0x180020 << 10) | 0xCF
    sd   t1, 0(t0)

    /* L0[1] (VA 0x1000) -> PA 0x8_0002_1000 (32 GiB code page) */
    li   t0, 0xF80012008
    li   t1, (0x800021 << 10) | 0xCF
    sd   t1, 0(t0)

    /* L0[2] (VA 0x2000) -> PA 0xF_FFFF_E000 (64 GiB - 8 KiB data page) */
    li   t0, 0xF80012010
    li   t1, (0xFFFFFE << 10) | 0xCF
    sd   t1, 0(t0)

    /* L0[3] (VA 0x3000) -> PA 0x1_8002_0000 (VIPT cross-color alias to L0[0]) */
    li   t0, 0xF80012018
    li   t1, (0x180020 << 10) | 0xCF
    sd   t1, 0(t0)

    /* L0[4] (VA 0x4000) -> PA 0x10_0000_0000 (64 GiB OOB leaf, pte[34] = 1) */
    li   t0, 0xF80012020
    li   t1, (1 << 34) | 0xCF
    sd   t1, 0(t0)

    /* Populate S-mode code stub at PA 0x8_0002_1000:
     *   addi a0, x0, 0x36a
     *   jalr x0, 0(ra)
     */
    li   t0, 0x800021000
    li   t1, 0x36a00513
    sw   t1, 0(t0)
    li   t1, 0x00008067
    sw   t1, 4(t0)

    /* Pre-seed superpage targets via bare M-mode so S-mode reads verify translation */
    li   t0, 0x400200080
    li   t1, 0x2222AAAA40020080
    sd   t1, 0(t0)
    li   t0, 0xC00000100
    li   t1, 0x1111BBBB0C000100
    sd   t1, 0(t0)

    fence.i

    /* Install M-mode trap handler, keep medeleg=0 */
    la   t0, m_trap
    csrw mtvec, t0
    csrw medeleg, zero

    /* Enable Sv39 with high-PA root table satp.PPN = 0x180010 */
    li   t0, (8 << 60) | 0x180010
    csrw satp, t0
    sfence.vma

    /* Drop to S-mode at s_entry (MPP = 1) */
    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11)
    csrs mstatus, t0
    la   t0, s_entry
    csrw mepc, t0
    li   s1, 0                  /* fault counter */
    mret

zero_page:
    addi t0, a0, 0
    li   t1, 4096
    add  t1, t0, t1
1:
    sd   zero, 0(t0)
    addi t0, t0, 8
    bltu t0, t1, 1b
    ret

s_entry:
    /* ---- Phase 3: High-PA data ops (sb/sh/sw/sd, lb/lh/lw/ld, STLF, LR/SC, AMO) ---- */
    li   s4, 0x0000             /* VA -> PA 0x1_8002_0000 */
    li   t0, 0xA5A55A5AF00DCAFE
    sd   t0, 0(s4)
    ld   t1, 0(s4)              /* immediate STLF */
    bne  t1, t0, fail

    li   t2, 0x77
    sb   t2, 0(s4)
    lbu  t3, 0(s4)
    bne  t3, t2, fail
    li   t2, 0x3456
    sh   t2, 2(s4)
    lhu  t3, 2(s4)
    bne  t3, t2, fail
    li   t2, 0x12345678
    sw   t2, 4(s4)
    lwu  t3, 4(s4)
    bne  t3, t2, fail

    /* LR.D / SC.D and AMOADD.D at PA 0x1_8002_0040 */
    li   t0, 100
    sd   t0, 0x40(s4)
    addi s5, s4, 0x40
    lr.d t1, (s5)
    bne  t1, t0, fail
    li   t2, 150
    sc.d t3, t2, (s5)
    bnez t3, fail
    li   t4, 25
    amoadd.d t5, t4, (s5)
    bne  t5, t2, fail
    ld   t6, 0(s5)
    li   t0, 175
    bne  t6, t0, fail

    /* Top-of-64GiB page: VA 0x2000 -> PA 0xF_FFFF_E000 */
    li   s5, 0x2000
    li   t0, 0xCAFEBABE36B17500
    sd   t0, 0x100(s5)
    ld   t1, 0x100(s5)
    bne  t1, t0, fail

    /* ---- Phase 4: VIPT cross-color aliasing at high PA ---- */
    /* Write via VA 0x0080 (color 0) -> PA 0x1_8002_0080, read via VA 0x3080 (color 3) */
    li   s6, 0x3000
    li   t0, 0x55AA33CC77EE1199
    sd   t0, 0x80(s4)
    ld   t1, 0x80(s6)
    bne  t1, t0, fail
    /* Reverse direction: write via VA 0x3088, read via VA 0x0088 */
    li   t0, 0x9988776655443322
    sd   t0, 0x88(s6)
    ld   t1, 0x88(s4)
    bne  t1, t0, fail

    /* ---- Phase 5: High-PA 2 MiB megapage & 1 GiB gigapage ---- */
    li   s5, 0x00200080         /* VA -> PA 0x4_0020_0080 (16 GiB + 2 MiB) */
    ld   t0, 0(s5)
    li   t1, 0x2222AAAA40020080
    bne  t0, t1, fail
    li   t2, 0x3333CCCC40020080
    sd   t2, 8(s5)
    ld   t3, 8(s5)
    bne  t3, t2, fail

    li   s5, 0x40000100         /* VA -> PA 0xC_0000_0100 (48 GiB) */
    ld   t0, 0(s5)
    li   t1, 0x1111BBBB0C000100
    bne  t0, t1, fail
    li   t2, 0x4444DDDD0C000100
    sd   t2, 8(s5)
    ld   t3, 8(s5)
    bne  t3, t2, fail

    /* ---- Phase 6: High-PA S-mode instruction fetch (PA 0x8_0002_1000, 32 GiB) ---- */
    li   s5, 0x1000
    jalr ra, 0(s5)
    li   t0, 0x36a
    bne  a0, t0, fail
    /* Second call hits ITLB + ICache at 32 GiB PA */
    jalr ra, 0(s5)
    li   t0, 0x36a
    bne  a0, t0, fail

    /* ---- Phase 7: PA >= 64 GiB (pte[34] = 1) must fault ---- */
    /* 7a: Leaf Load Page Fault (cause 13, mtval = 0x4000) */
    li   s2, 13
    li   s3, 0x4000
    ld   t0, 0(s3)
    li   t1, 1
    bne  s1, t1, fail

    /* 7b: Leaf Store Page Fault (cause 15, mtval = 0x4000) */
    li   s2, 15
    li   s3, 0x4000
    sd   zero, 0(s3)
    li   t1, 2
    bne  s1, t1, fail

    /* 7c: Leaf Instruction Page Fault (cause 12, mtval = 0x4000) */
    li   s2, 12
    li   s3, 0x4000
    jalr ra, 0(s3)
    li   t1, 3
    bne  s1, t1, fail

    /* 7d: Non-leaf PTE with PA >= 64 GiB (VA 0x0040_0000) -> Load Page Fault (cause 13) */
    li   s2, 13
    li   s3, 0x00400000
    ld   t0, 0(s3)
    li   t1, 4
    bne  s1, t1, fail

    /* ---- Phase 8: Return to M-mode via S-mode ecall (cause 9) ---- */
    li   s2, 9
    ecall
    j    fail

m_trap:
    csrr t4, mcause
    bne  t4, s2, fail
    li   t5, 9
    beq  t4, t5, done_ok
    csrr t5, mtval
    bne  t5, s3, fail
    addi s1, s1, 1
    /* Instruction page fault (12): return to caller's ra; otherwise skip 4B instruction */
    li   t5, 12
    beq  t4, t5, 1f
    csrr t6, mepc
    addi t6, t6, 4
    csrw mepc, t6
    mret
1:
    csrw mepc, ra
    mret

done_ok:
    csrw satp, zero
    sfence.vma
    /* Final bare M-mode check that S-mode writes landed at true high PAs */
    li   t0, 0x400200088
    ld   t1, 0(t0)
    li   t2, 0x3333CCCC40020080
    bne  t1, t2, fail
    li   t0, 0xC00000108
    ld   t1, 0(t0)
    li   t2, 0x4444DDDD0C000100
    bne  t1, t2, fail
    li   t0, 0xFFFFFE100
    ld   t1, 0(t0)
    li   t2, 0xCAFEBABE36B17500
    bne  t1, t2, fail

    li   a0, 0
    ebreak

fail:
    li   a0, 1
    ebreak
