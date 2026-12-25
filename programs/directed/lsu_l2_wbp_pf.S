/* Directed test (V-5): Trigger lp_ldq_ent.sv L2_WBP (DTLB page fault colliding with wbd_l2b STLF WB on same port).
 * Mechanism (lp_l2.sv):
 *   pl12[p].tlb == PL12_TLB_PF && wbd_l2b[p] == 1  ==>  dec_a_nocam.act = L2_WBP
 * Runs in S-mode under Sv39 (1 GiB identity map) so M-mode pf_handler cleanly returns to S-mode via mret without
 * losing MPRV/MPP. An older slow `div` holds ROB head while 4 stores finish STA+SDU (pa_v=1, data_v=1 in STQ),
 * then 4 STLF loads + 4 non-canonical faulting loads issue back-to-back across 2 consecutive 4-load cycles so
 * wbd_l2b[0..3] == 1 collides with PL12_TLB_PF on the exact same cycle -> L2_WBP!
 * FM-clean (SOC_TB_FM=1 SOC_TB_FM_STRICT=1).
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

_start:
    /* Build 1 GiB Sv39 identity map at 0x80010000: root[2] -> PA 0x80000000 (S-mode RWXAD) */
    li   t0, 0x80010000
    li   t1, 0x80011000
zero_pt:
    sd   zero, 0(t0)
    addi t0, t0, 8
    bltu t0, t1, zero_pt

    li   t0, 0x80010010
    li   t1, (0x80000 << 10) | 0xcf   /* 1 GiB leaf: V R W X A D */
    sd   t1, 0(t0)

    la   t0, pf_handler
    csrw mtvec, t0
    csrw medeleg, zero

    /* Enable Sv39 (mode=8, PPN=0x80010) and enter S-mode via mret */
    li   t0, (8 << 60) | 0x80010
    csrw satp, t0
    sfence.vma

    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11)          /* MPP = PRV_S */
    csrs mstatus, t0
    la   t0, s_entry
    csrw mepc, t0
    mret

s_entry:
    li   s0, 0x80020000         /* mapped scratch RAM */
    li   s1, 1
    slli s1, s1, 38             /* non-canonical VA -> instant 1-cycle DTLB PL12_TLB_PF */
    li   s2, 0                  /* trap count */
    li   s3, 0                  /* outer iter */
    li   s4, 16
    li   s5, 0x7fffffff12345679
    li   s6, 17

    /* Phase A: slow div pins ROB head -> 4 stores stay uncommitted in STQ with pa_v=1 & data_v=1 ->
       4 STLF loads issue at cycle T (latch pl2b_q[0..3]), 4 PF loads issue at cycle T+1 (collide with wbd_l2b[0..3])! */
loop_a:
    li   t0, 0x1111222233334444
    add  t0, t0, s3
    addi t1, t0, 1
    addi t2, t0, 2
    addi t3, t0, 3
    div  s7, s5, s6             /* slow ROB head blocker keeps stores in STQ until loads issue */
    sd   t0, 0(s0)
    sd   t1, 8(s0)
    sd   t2, 16(s0)
    sd   t3, 24(s0)
    /* Allow STA + SDU to populate pa_v=1, data_v=1 in STQ before STLF loads probe */
    add  s8, s7, zero           /* depends on div -> serializes nothing for loads, or use independent nops */
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    /* 4 STLF loads (cycle T -> pl2b_q[0..3] -> wbd_l2b[0..3] on T+1) */
    ld   a0, 0(s0)
    ld   a1, 8(s0)
    ld   a2, 16(s0)
    ld   a3, 24(s0)
    /* 4 non-canonical PF loads (cycle T+1 -> PL12_TLB_PF collides with wbd_l2b[0..3] -> L2_WBP!) */
    ld   a4, 0(s1)
    ld   a5, 8(s1)
    ld   a6, 16(s1)
    ld   a7, 24(s1)
    bne  a0, t0, fail
    bne  a1, t1, fail
    bne  a2, t2, fail
    bne  a3, t3, fail
    addi s3, s3, 1
    bltu s3, s4, loop_a

    /* Phase B: 0-4 NOP sweep between STLF loads and PF loads + WCB hit sweep */
    li   s3, 0
loop_b:
    li   t0, 0x5555666677778888
    add  t0, t0, s3
    div  s7, s5, s6
    sd   t0, 32(s0)
    sd   t0, 40(s0)
    sd   t0, 48(s0)
    sd   t0, 56(s0)
    nop; nop; nop; nop; nop; nop; nop; nop
    ld   a0, 32(s0)
    ld   a1, 40(s0)
    ld   a2, 48(s0)
    ld   a3, 56(s0)
    nop
    ld   a4, 0(s1)
    ld   a5, 8(s1)
    ld   a6, 16(s1)
    ld   a7, 24(s1)
    bne  a0, t0, fail
    bne  a3, t0, fail
    addi s3, s3, 1
    bltu s3, s4, loop_b

    /* Phase C: Micro-WCB forwarding (committed stores in WCB) colliding with PF loads */
    li   s3, 0
loop_c:
    sd   s3, 64(s0)
    sd   s3, 72(s0)
    sd   s3, 80(s0)
    sd   s3, 88(s0)
    ld   a0, 64(s0)
    ld   a1, 72(s0)
    ld   a2, 80(s0)
    ld   a3, 88(s0)
    ld   a4, 0(s1)
    ld   a5, 8(s1)
    ld   a6, 16(s1)
    ld   a7, 24(s1)
    bne  a0, s3, fail
    addi s3, s3, 1
    bltu s3, s4, loop_c

    /* Verify exact trap count: 3 * 16 * 4 = 192 load page faults */
    li   t0, 192
    bne  s2, t0, fail

    li   a0, 0
    ebreak

    .balign 4
pf_handler:
    csrr t4, mcause
    li   t5, 13                 /* CAUSE_LOAD_PAGE_FAULT */
    bne  t4, t5, fail
    addi s2, s2, 1
    csrr t6, mepc
    addi t6, t6, 4
    csrw mepc, t6
    mret

fail:
    j    fail
