/* Directed test: S3 LSU Partial-Address CAM (lp_cam) & Hashed RAWQ (lp_rawq) Alias Safety
 * Tests every critical aliasing and memory-speculation corner case (FM <-> TM <-> RTL bit-exact):
 *   P0 = 0x8002_0000 (base page, PPN = 0x080020)
 *   P1 = 0x8002_1000 (4KB VA[11:3] alias, diff = 0x001)
 *   P2 = 0x8006_1000 (exact 6b XOR-PPN collision with P0: diff = 0x041, (1<<0)|(1<<6))
 *   P3 = 0x800A_2000 (2nd exact 6b XOR-PPN collision with P0: diff = 0x082, (1<<1)|(1<<7))
 *   P5 = 0x8022_1000 (unrotated 9b XOR-PPN stride diff=0x201; broken by rotated 9b hash!)
 *   P6 = 0x800A_1000 (exact 7b XOR-PPN collision with P0: diff = 0x081, (1<<0)|(1<<7))
 *   P7 = 0x8022_8000 (exact ROTATED 9b XOR-PPN collision with P0: diff = 0x208, c0^8 == rotl3(c1^1))
 *
 * Parts:
 *   1. Hidden older true match (P0) behind 1 or 2 younger colliding false aliases (P2, P3) at identical VA[11:3],
 *      across ld/lw/lh/lb and partial sub-word overlaps (must NEVER forward stale memory or wrong page!).
 *   2. Micro-WCB backpressure + colliding false-alias RC_HOLD wake (verifies zero ROB deadlock / livelock).
 *   3. Delayed unknown-address older store (P0) behind younger resolved colliding alias (P2) + speculative load (P0).
 *   4. Deliberate lp_rawq rotated-9b (P7) & non-colliding stride (P5/P6) hash checks (false-positive safety).
 *   5. Same-8B doubleword disjoint byte lanes & partial sub-word RAW violations (byte-mask verification).
 */
    .option norvc
    .option norelax
    .section .text.start,"ax",@progbits
    .globl _start

    .macro CHAIN n
    mv   t1, s0
    .rept \n
    lwu  t1, 0(t1)
    .endr
    .endm

_start:
    li   s0, 0x80001000         /* pointer-chain self-pointing word */
    li   s1, 0x80020000         /* P0 */
    li   s2, 0x80021000         /* P1: 4KB VA[11:3] alias */
    li   s3, 0x80061000         /* P2: 6b XOR-PPN collision with P0 */
    li   s4, 0x800A2000         /* P3: 2nd 6b XOR-PPN collision with P0 */
    li   s7, 0x80221000         /* P5: unrotated-9b stride diff=0x201 (non-colliding under rot9) */
    li   s8, 0x800A1000         /* P6: 7b XOR-PPN diff=0x081 (non-colliding under rot9) */
    li   s10, 0x80228000        /* P7: exact ROTATED-9b XOR-PPN collision with P0 (diff=0x208!) */
    li   s5, 0                  /* checksum accumulator (verified by FM per-commit & final check) */

    /* Initialize distinct sentinel values at offset +0x100 on every page */
    li   t0, 0xAAAA0000AAAA0000
    sd   t0, 0x100(s1)
    li   t0, 0xBBBB0000BBBB0001
    sd   t0, 0x100(s2)
    li   t0, 0xCCCC0000CCCC0002
    sd   t0, 0x100(s3)
    li   t0, 0xDDDD0000DDDD0003
    sd   t0, 0x100(s4)
    li   t0, 0xEEEE0000EEEE0005
    sd   t0, 0x100(s7)
    li   t0, 0xFFFF0000FFFF0006
    sd   t0, 0x100(s8)
    li   t0, 0x7777000077770007
    sd   t0, 0x100(s10)
    fence rw, rw

    /* ---- Part 1: Hidden older true STQ match behind younger colliding false aliases ---- */
    li   s6, 0
    li   s9, 16
p1_loop:
    li   t0, 0x1111222233330000
    add  t0, t0, s6
    li   t2, 0x4444555566660000
    add  t2, t2, s6
    li   t3, 0x7777888899990000
    add  t3, t3, s6
    li   t4, 0x9999888877770000
    add  t4, t4, s6

    /* 1a: P0 true match hidden behind P2 (6b hash collision) and P3 (2nd 6b hash collision) */
    sd   t0, 0x100(s1)          /* older true match in STQ */
    sd   t2, 0x100(s3)          /* younger false alias (same VA[11:3] + same 6b PPN hash!) */
    sd   t3, 0x100(s4)          /* youngest false alias (same VA[11:3] + same 6b PPN hash!) */
    ld   a1, 0x100(s1)          /* MUST return t0 (from P0), NEVER stale or t2/t3! */
    bne  a1, t0, fail
    ld   a2, 0x100(s3)          /* MUST return t2 */
    bne  a2, t2, fail
    ld   a3, 0x100(s4)          /* MUST return t3 */
    bne  a3, t3, fail

    /* 1b: 4KB-only alias P1 hiding P0 */
    sd   t4, 0x108(s1)
    sd   t2, 0x108(s2)
    ld   a1, 0x108(s1)
    bne  a1, t4, fail
    ld   a2, 0x108(s2)
    bne  a2, t2, fail

    /* 1c: Sub-word partial overlap on P0 hidden behind full 8B store on colliding P2 */
    sd   t0, 0x110(s1)
    li   t5, 0x5A
    sb   t5, 0x111(s1)          /* partial byte 1 on P0 */
    sd   t2, 0x110(s3)          /* colliding 8B store on P2 */
    lbu  a1, 0x111(s1)
    bne  a1, t5, fail
    ld   a2, 0x110(s1)
    li   t6, ~0xFF00
    and  a3, t0, t6
    slli t5, t5, 8
    or   a3, a3, t5
    bne  a2, a3, fail

    add  s5, s5, a2
    addi s6, s6, 1
    bltu s6, s9, p1_loop

    /* ---- Part 2: Micro-WCB backpressure + colliding false-alias RC_HOLD deadlock stress ---- */
    li   s6, 0
    li   s9, 12
p2_loop:
    li   t0, 0x2020303040400000
    add  t0, t0, s6
    li   t2, 0x5050606070700000
    add  t2, t2, s6
    /* Fill 8 distinct cache lines to saturate 4-entry Micro-WCB while colliding P0/P2/P3 live in STQ */
    sd   t0, 0x000(s1)
    sd   t0, 0x040(s1)
    sd   t0, 0x080(s1)
    sd   t0, 0x0C0(s1)
    sd   t0, 0x140(s1)
    sd   t0, 0x180(s1)
    sd   t0, 0x1C0(s1)
    sd   t2, 0x140(s3)          /* collides with P0+0x140 */
    sd   t2, 0x180(s4)          /* collides with P0+0x180 */
    ld   a1, 0x140(s1)          /* hits P2 alias -> RC_HOLD -> wakes when P2 retires -> gets P0 */
    bne  a1, t0, fail
    ld   a2, 0x180(s1)          /* hits P3 alias -> RC_HOLD -> wakes when P3 retires -> gets P0 */
    bne  a2, t0, fail
    ld   a3, 0x140(s3)
    bne  a3, t2, fail
    add  s5, s5, a1
    addi s6, s6, 1
    bltu s6, s9, p2_loop

    /* ---- Part 3: Delayed unknown-address older store (P0) behind younger colliding alias (P2) ---- */
    /* No branches on speculatively loaded values (keeps FM/TM/RTL cycle-identical on flush_self!). */
    li   s6, 0
    li   s9, 8
p3_loop:
    CHAIN 3
    sub  t1, t1, s0             /* t1 == 0 after pointer chain */
    add  t1, t1, s1             /* late base = P0 */
    li   t0, 0x3333444455550000
    add  t0, t0, s6
    li   t2, 0x6666777788880000
    add  t2, t2, s6
    sd   t0, 0x200(t1)          /* older UNKNOWN-address store to P0+0x200 */
    sd   t2, 0x200(s3)          /* younger RESOLVED colliding false alias to P2+0x200 */
    ld   a1, 0x200(s1)          /* speculative load from P0+0x200 -> MUST see t0 (no missed RAW!) */
    add  s5, s5, a1
    addi s6, s6, 1
    bltu s6, s9, p3_loop

    /* ---- Part 4: Deliberate lp_rawq rotated-9b collision (P7) & non-colliding strides (P5/P6) ---- */
    li   s6, 0
    li   s9, 8
p4_loop:
    CHAIN 3
    sub  t1, t1, s0
    add  t1, t1, s1             /* late base = P0 */
    li   t0, 0x123456789ABC0000
    add  t0, t0, s6
    sd   t0, 0x100(t1)          /* late store to P0+0x100 */
    ld   a1, 0x100(s7)          /* speculative load to P5+0x100 (unrotated stride 0x201) */
    ld   a2, 0x100(s8)          /* speculative load to P6+0x100 (7b stride 0x081) */
    ld   a3, 0x100(s10)         /* speculative load to P7+0x100 (EXACT rotated-9b RAWQ collision!) */
    add  s5, s5, a1
    add  s5, s5, a2
    add  s5, s5, a3
    addi s6, s6, 1
    bltu s6, s9, p4_loop

    /* ---- Part 5: Same-8B doubleword disjoint byte lanes & partial sub-word RAW violations ---- */
    li   t0, 0x0102030405060708
    sd   t0, 0x240(s1)
    fence rw, rw
    li   s6, 0
    li   s9, 6
p5_loop:
    CHAIN 2
    sub  t1, t1, s0
    add  t1, t1, s1
    addi t2, s6, 0x31
    sb   t2, 0x240(t1)          /* late store to byte 0 of P0+0x240 */
    lbu  a1, 0x241(s1)          /* speculative load from byte 1 (disjoint byte in same 8B!) */
    lhu  a2, 0x240(s1)          /* speculative halfword load overlapping byte 0 (true RAW!) */
    add  s5, s5, a1
    add  s5, s5, a2
    addi s6, s6, 1
    bltu s6, s9, p5_loop

    /* Verify P5, P6, and P7 were never corrupted by Part 4 false-positive replays */
    fence rw, rw
    ld   a1, 0x100(s7)
    li   t0, 0xEEEE0000EEEE0005
    bne  a1, t0, fail
    ld   a2, 0x100(s8)
    li   t0, 0xFFFF0000FFFF0006
    bne  a2, t0, fail
    ld   a3, 0x100(s10)
    li   t0, 0x7777000077770007
    bne  a3, t0, fail

    li   a0, 0
    ebreak

fail:
    j    fail

    .org 0x1000
    .word 0x80001000
