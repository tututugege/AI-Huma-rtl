/* Directed test: Post-STQ lp_amo comprehensive corner-case suite (Candidate 2).
 * Covers:
 *   1. All 9 AMO.W ops at word offset +0 and +4 (sign extension, upper-32b preservation & rs2 garbage).
 *   2. All 9 AMO.D ops with signed/unsigned 64-bit extremes.
 *   3. Register hazards: rd==x0 (.w/.d), rd==rs1, rd==rs2, rd==rs1==rs2.
 *   4. STQ + Micro-WCB drain ordering before AMO.RMW (sd/sw/sb immediately followed by AMO to same line).
 *   5. LR/SC reservation preservation across non-faulting AMO.RMW.
 *   6. Misaligned AMO.W / AMO.D / rd==x0 AMO (cause=6; rd & memory untouched).
 *   7. Sv39 S-mode VIPT cross-color AMO alias + RO page fault + unmapped page fault (cause=15; memory untouched).
 *   8. Async M-mode timer IRQ racing tight AMO.RMW + rd==x0 loop (exact atomic count; zero corruption).
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

_start:
    /* Install M-mode trap handler */
    la   t0, m_trap
    csrw mtvec, t0
    csrw medeleg, zero

    /* Scratch RAM base */
    li   s0, 0x80020000
    li   s1, 0x80020100

    /* ===================================================================== */
    /* 1. All 9 AMO.W ops at offset +0 and +4 (upper-32b garbage + sign ext) */
    /* ===================================================================== */
    li   t0, 0xCAFEBABE80000010
    sd   t0, 0(s0)

    /* amoswap.w at +0: old = sext32(0x80000010), new_lo = 0x7FFFFFF0, upper 32b unchanged */
    li   t1, 0xDEAD00007FFFFFF0
    amoswap.w t2, t1, (s0)
    li   t3, 0xFFFFFFFF80000010
    bne  t2, t3, fail
    ld   t4, 0(s0)
    li   t3, 0xCAFEBABE7FFFFFF0
    bne  t4, t3, fail

    /* amoadd.w at +0: 0x7FFFFFF0 + 0x20 = 0x80000010 */
    li   t1, 0x1234567800000020
    amoadd.w t2, t1, (s0)
    li   t3, 0x000000007FFFFFF0
    bne  t2, t3, fail
    ld   t4, 0(s0)
    li   t3, 0xCAFEBABE80000010
    bne  t4, t3, fail

    /* amoxor.w / amoor.w / amoand.w at +4 */
    addi s2, s0, 4
    li   t1, 0xFFFF000000FF00FF
    amoxor.w t2, t1, (s2)
    li   t3, 0xFFFFFFFFCAFEBABE
    bne  t2, t3, fail
    lw   t4, 0(s2)
    li   t3, 0xFFFFFFFFCA01BA41
    bne  t4, t3, fail

    li   t1, 0x00000000000F0F00
    amoor.w t2, t1, (s2)
    li   t3, 0xFFFFFFFFCA01BA41
    bne  t2, t3, fail

    li   t1, 0x00000000FFFF00FF
    amoand.w t2, t1, (s2)
    li   t3, 0xFFFFFFFFCA0FBF41
    bne  t2, t3, fail
    lw   t4, 0(s2)
    li   t3, 0xFFFFFFFFCA0F0041
    bne  t4, t3, fail

    /* amomin.w / amomax.w / amominu.w / amomaxu.w at +4 (signed neg vs pos) */
    li   t1, 0x0000000000000005
    amomin.w t2, t1, (s2)       /* signed: 0xCA0F0041 (<0) < 5 -> keep 0xCA0F0041 */
    li   t3, 0xFFFFFFFFCA0F0041
    bne  t2, t3, fail
    lw   t4, 0(s2)
    bne  t4, t3, fail

    amomax.w t2, t1, (s2)       /* signed: max(0xCA0F0041, 5) -> 5 */
    bne  t2, t3, fail
    lw   t4, 0(s2)
    li   t3, 5
    bne  t4, t3, fail

    li   t1, 0x11111111FFFFFFF0
    amominu.w t2, t1, (s2)      /* unsigned: min(5, 0xFFFFFFF0) -> 5 */
    bne  t2, t3, fail
    lw   t4, 0(s2)
    bne  t4, t3, fail

    amomaxu.w t2, t1, (s2)      /* unsigned: max(5, 0xFFFFFFF0) -> 0xFFFFFFF0 */
    bne  t2, t3, fail
    lw   t4, 0(s2)
    li   t3, 0xFFFFFFFFFFFFFFF0
    bne  t4, t3, fail
    /* Verify lower word at +0 was untouched during all +4 word AMOs */
    lw   t4, 0(s0)
    li   t3, 0xFFFFFFFF80000010
    bne  t4, t3, fail

    /* ===================================================================== */
    /* 2. All 9 AMO.D ops with 64-bit signed/unsigned extremes               */
    /* ===================================================================== */
    li   t0, 0x8000000000000000
    sd   t0, 8(s0)
    addi s2, s0, 8

    li   t1, 0x7FFFFFFFFFFFFFFF
    amomin.d t2, t1, (s2)       /* signed: min(-2^63, 2^63-1) = -2^63 */
    bne  t2, t0, fail
    ld   t4, 0(s2)
    bne  t4, t0, fail

    amomax.d t2, t1, (s2)       /* signed: max(-2^63, 2^63-1) = 2^63-1 */
    bne  t2, t0, fail
    ld   t4, 0(s2)
    bne  t4, t1, fail

    amominu.d t2, t0, (s2)      /* unsigned: min(2^63-1, 2^63) = 2^63-1 */
    bne  t2, t1, fail
    ld   t4, 0(s2)
    bne  t4, t1, fail

    amomaxu.d t2, t0, (s2)      /* unsigned: max(2^63-1, 2^63) = 2^63 */
    bne  t2, t1, fail
    ld   t4, 0(s2)
    bne  t4, t0, fail

    li   t1, 0x0000000000000055
    amoadd.d t2, t1, (s2)
    bne  t2, t0, fail
    li   t3, 0x8000000000000055
    ld   t4, 0(s2)
    bne  t4, t3, fail

    li   t1, 0x00000000000000AA
    amoor.d  t2, t1, (s2)
    bne  t2, t3, fail
    li   t3, 0x80000000000000FF
    ld   t4, 0(s2)
    bne  t4, t3, fail

    li   t1, 0x000000000000000F
    amoand.d t2, t1, (s2)
    bne  t2, t3, fail
    ld   t4, 0(s2)
    bne  t4, t1, fail

    li   t1, 0x123456789ABCDEF0
    amoxor.d t2, t1, (s2)
    li   t3, 0x000000000000000F
    bne  t2, t3, fail
    li   t3, 0x123456789ABCDEFF
    ld   t4, 0(s2)
    bne  t4, t3, fail

    li   t1, 0xA5A5A5A55A5A5A5A
    amoswap.d t2, t1, (s2)
    bne  t2, t3, fail
    ld   t4, 0(s2)
    bne  t4, t1, fail

    /* ===================================================================== */
    /* 3. Register hazards: rd==x0, rd==rs1, rd==rs2, rd==rs1==rs2           */
    /* ===================================================================== */
    li   t0, 100
    sd   t0, 16(s0)
    addi s2, s0, 16

    /* rd == x0 (.d and .w) */
    li   t1, 23
    amoadd.d zero, t1, (s2)
    bne  zero, zero, fail
    ld   t4, 0(s2)
    li   t3, 123
    bne  t4, t3, fail

    li   t1, 7
    amoadd.w zero, t1, (s2)
    ld   t4, 0(s2)
    li   t3, 130
    bne  t4, t3, fail

    /* rd == rs1 */
    mv   t0, s2
    li   t1, 15
    amoadd.d t0, t1, (t0)
    li   t3, 130
    bne  t0, t3, fail
    ld   t4, 0(s2)
    li   t3, 145
    bne  t4, t3, fail

    /* rd == rs2 */
    li   t1, 55
    amoadd.d t1, t1, (s2)
    li   t3, 145
    bne  t1, t3, fail
    ld   t4, 0(s2)
    li   t3, 200
    bne  t4, t3, fail

    /* rd == rs1 == rs2 */
    mv   t0, s2
    amoswap.d t0, t0, (t0)
    li   t3, 200
    bne  t0, t3, fail
    ld   t4, 0(s2)
    bne  t4, s2, fail

    /* ===================================================================== */
    /* 4. STQ + Micro-WCB drain ordering before AMO.RMW                      */
    /* ===================================================================== */
    li   t0, 0x1122334455667788
    li   t1, 0x0000000000000010
    sd   t0, 24(s0)
    sb   t1, 24(s0)             /* low byte becomes 0x10 inside WCB / STQ */
    addi s2, s0, 24
    li   t2, 0x0000000000000005
    amoadd.d t3, t2, (s2)       /* must see 0x1122334455667710! */
    li   t4, 0x1122334455667710
    bne  t3, t4, fail
    ld   t5, 0(s2)
    li   t4, 0x1122334455667715
    bne  t5, t4, fail

    /* ===================================================================== */
    /* 5. LR/SC reservation preserved across non-faulting AMO.RMW            */
    /* ===================================================================== */
    li   t0, 0x42
    sd   t0, 0(s1)
    li   t0, 0x100
    sd   t0, 8(s1)
    addi s2, s1, 8
    lr.d t1, (s1)
    li   t2, 0x42
    bne  t1, t2, fail
    li   t2, 0x20
    amoadd.d t3, t2, (s2)       /* non-faulting AMO to different address */
    li   t4, 0x100
    bne  t3, t4, fail
    li   t5, 0x99
    sc.d t6, t5, (s1)           /* MUST succeed (t6 == 0) */
    bnez t6, fail
    ld   t1, 0(s1)
    bne  t1, t5, fail
    ld   t1, 8(s1)
    li   t4, 0x120
    bne  t1, t4, fail

    /* ===================================================================== */
    /* 6. Misaligned AMO (cause=6): rd & memory untouched                    */
    /* ===================================================================== */
    li   t0, 0x1111222233334444
    sd   t0, 32(s0)
    li   s9, 0                  /* trap count */

    /* 6a: misaligned amoadd.w (+2) */
    addi a5, s0, 34
    li   a6, 6                  /* expected mcause */
    mv   a7, a5                 /* expected mtval */
    li   t2, 0xABCDEF01
    li   t1, 1
    amoadd.w t2, t1, (a5)
    li   t3, 0xABCDEF01
    bne  t2, t3, fail           /* rd must be untouched */
    li   t3, 1
    bne  s9, t3, fail           /* must have trapped once */
    ld   t4, 32(s0)
    bne  t4, t0, fail           /* memory must be untouched */

    /* 6b: misaligned amoadd.d (+4) */
    addi a5, s0, 36
    mv   a7, a5
    amoadd.d t2, t1, (a5)
    li   t3, 0xABCDEF01
    bne  t2, t3, fail
    li   t3, 2
    bne  s9, t3, fail
    ld   t4, 32(s0)
    bne  t4, t0, fail

    /* 6c: misaligned rd==x0 amoadd.w (+1) */
    addi a5, s0, 33
    mv   a7, a5
    amoadd.w zero, t1, (a5)
    li   t3, 3
    bne  s9, t3, fail
    ld   t4, 32(s0)
    bne  t4, t0, fail

    /* ===================================================================== */
    /* 7. Sv39 S-mode: VIPT cross-color AMO + RO/unmapped page fault (15)    */
    /* ===================================================================== */
    /* Zero page tables at 0x8003_0000 (L2), 0x8003_1000 (L1), 0x8003_2000 (L0) */
    li   a0, 0x80030000
    jal  ra, zero_page
    li   a0, 0x80031000
    jal  ra, zero_page
    li   a0, 0x80032000
    jal  ra, zero_page

    /* L2[2] -> 1 GiB identity leaf for 0x8000_0000 (V|R|W|X|A|D = 0xCF) */
    li   t0, 0x80030010
    li   t1, (0x80000 << 10) | 0xCF
    sd   t1, 0(t0)
    /* L2[0] -> L1 at 0x8003_1000 */
    li   t0, 0x80030000
    li   t1, (0x80031 << 10) | 0x01
    sd   t1, 0(t0)
    /* L1[0] -> L0 at 0x8003_2000 */
    li   t0, 0x80031000
    li   t1, (0x80032 << 10) | 0x01
    sd   t1, 0(t0)
    /* L0[0] (VA 0x0000) -> PA 0x8003_3000 RW (0xCF) */
    li   t0, 0x80032000
    li   t1, (0x80033 << 10) | 0xCF
    sd   t1, 0(t0)
    /* L0[1] (VA 0x1000) -> PA 0x8003_4000 RO (V|R|A = 0x43, W=0!) */
    li   t0, 0x80032008
    li   t1, (0x80034 << 10) | 0x43
    sd   t1, 0(t0)
    /* L0[2] (VA 0x2000) -> UNMAPPED (0) */
    /* L0[3] (VA 0x3000) -> PA 0x8003_3000 RW (VIPT cross-color alias, vcolor=3 vs 0!) */
    li   t0, 0x80032018
    li   t1, (0x80033 << 10) | 0xCF
    sd   t1, 0(t0)

    /* Seed data pages */
    li   t0, 0x80033000
    li   t1, 0x1000
    sd   t1, 0(t0)
    li   t0, 0x80034000
    li   s8, 0x5555AAAA12345678
    sd   s8, 0(t0)

    /* Enable Sv39 satp = (8 << 60) | 0x80030 */
    li   t0, (8 << 60) | 0x80030
    csrw satp, t0
    sfence.vma

    /* Drop to S-mode (MPP = 1) */
    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11)
    csrs mstatus, t0
    la   t0, s_mode_entry
    csrw mepc, t0
    mret

s_mode_entry:
    /* 7a: VIPT cross-color AMO coherence (VA 0x0000 and VA 0x3000 -> PA 0x8003_3000) */
    li   t0, 0x0000
    li   t1, 0x3000
    li   t2, 0x100
    amoadd.d t3, t2, (t0)       /* 0x1000 -> 0x1100 */
    li   t4, 0x1000
    bne  t3, t4, fail
    amoadd.d t3, t2, (t1)       /* 0x1100 -> 0x1200 via vcolor=3 */
    li   t4, 0x1100
    bne  t3, t4, fail
    ld   t5, 0(t0)
    li   t4, 0x1200
    bne  t5, t4, fail

    /* 7b: RO page fault AMO (cause=15, VA 0x1000) */
    li   a6, 15
    li   a7, 0x1000
    li   t2, 0xDEADBEEF
    li   t1, 1
    amoadd.d t2, t1, (a7)
    li   t3, 0xDEADBEEF
    bne  t2, t3, fail           /* rd untouched */
    li   t3, 4
    bne  s9, t3, fail
    ld   t4, 0(a7)
    bne  t4, s8, fail           /* RO memory untouched */

    /* 7c: RO page fault rd==x0 AMO.W (cause=15, VA 0x1000) */
    amoadd.w zero, t1, (a7)
    li   t3, 5
    bne  s9, t3, fail
    ld   t4, 0(a7)
    bne  t4, s8, fail

    /* 7d: Unmapped page fault AMO (cause=15, VA 0x2000) */
    li   a7, 0x2000
    amoadd.d t2, t1, (a7)
    li   t3, 6
    bne  s9, t3, fail

    /* Return to M-mode via ecall (mcause = 9) */
    li   a6, 9
    ecall

m_mode_back:
    /* Disable Sv39 back to BARE */
    csrw satp, zero
    sfence.vma

    /* ===================================================================== */
    /* 8. Async M-mode timer IRQ racing tight AMO.RMW + rd==x0 loop          */
    /* ===================================================================== */
    li   s3, 0x1fd0e000         /* TIMER_LOW */
    li   s4, 0x1fd0e008         /* TIMER_CMP */
    li   s5, 0x80020200         /* atomic counter in RAM */
    sd   zero, 0(s5)
    li   s10, 20                /* target IRQ count */
    li   s11, 0                 /* actual IRQ count */
    li   s6, 0                  /* expected software sum */
    li   a6, (1 << 63) | 7      /* expected mcause = M-timer IRQ */

    /* Arm timer + enable MTIE & MIE */
    ld   t0, 0(s3)
    addi t0, t0, 40
    sd   t0, 0(s4)
    li   t0, (1 << 7)
    csrs mie, t0
    li   t0, (1 << 3)
    csrs mstatus, t0

irq_amo_loop:
    li   t1, 3
    amoadd.d t2, t1, (s5)
    bne  t2, s6, fail
    addi s6, s6, 3
    li   t1, 5
    amoadd.d zero, t1, (s5)
    addi s6, s6, 5
    ld   t3, 0(s5)
    bne  t3, s6, fail
    bltu s11, s10, irq_amo_loop

    /* Disable interrupts and park timer */
    li   t0, (1 << 3)
    csrc mstatus, t0
    li   t0, -1
    sd   t0, 0(s4)

    /* Final exact sum & IRQ count check */
    ld   t3, 0(s5)
    bne  t3, s6, fail
    bltu s11, s10, fail

    li   a0, 0
    ebreak

zero_page:
    li   t0, 4096
1:  sd   zero, 0(a0)
    addi a0, a0, 8
    addi t0, t0, -8
    bnez t0, 1b
    ret

m_trap:
    csrr t5, mcause
    bne  t5, a6, fail
    /* Branch on interrupt vs synchronous exception */
    bltz t5, handle_irq
    li   t6, 9
    beq  t5, t6, handle_ecall
    /* Misalign (6) or Store/AMO PF (15): verify mtval == a7, advance mepc + 4 */
    csrr t6, mtval
    bne  t6, a7, fail
    addi s9, s9, 1
    csrr t6, mepc
    addi t6, t6, 4
    csrw mepc, t6
    mret

handle_ecall:
    /* Promote back to M-mode (MPP = 3) and resume at m_mode_back */
    li   t6, (3 << 11)
    csrs mstatus, t6
    la   t6, m_mode_back
    csrw mepc, t6
    mret

handle_irq:
    addi s11, s11, 1
    bgeu s11, s10, park_irq
    ld   t6, 0(s3)
    addi t6, t6, 40
    sd   t6, 0(s4)
    mret
park_irq:
    li   t6, -1
    sd   t6, 0(s4)
    mret

fail:
    j    fail
