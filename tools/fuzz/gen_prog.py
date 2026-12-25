#!/usr/bin/env python3
"""Lightweight microarchitecture-aware RV64GC baremetal fuzzer generator.

Generates guaranteed-terminating RV64GC assembly programs targeting OoO CPU corners:
  - alu_fp           : ALU/Zba/Zbb, move-elimination chains, MUL/DIV/W-forms, F/D writeback storms
  - lsu_stlf         : narrow-window multi-width STLF overlaps, WBP/STQ pressure, AMOs, DCache conflicts
  - fe_rvc           : 16b/32b RVC mix, dense forward branches, bounded short loops, JAL/JALR/RAS, fence.i
  - priv_trap        : CSR r/w, controlled ecall / illegal-inst traps, sfence.vma, precise flush recovery
  - priv_adversarial : rapid M/S/U transitions, random medeleg/mideleg/mstatus/mie RMW, sfence.vma,
                       lr/sc, wfi, illegal encodings, and cycle-by-cycle swept async timer/ext/SW IRQs
  - mixed            : weighted combination of all profiles (default)
"""
import argparse
import random

# Active register pools (avoid x0, sp/gp/tp, s0/s1 sandbox bases, s10/s11 loop/trap guards)
INT_REGS = ["t0", "t1", "t2", "t3", "t4", "t5", "t6", "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "s2", "s3", "s4", "s5"]
FP_REGS  = [f"f{i}" for i in range(16)]
# Sandbox bases: s0 = 0x80020000, s1 = 0x80024000 (16 KiB apart -> same DCache set!)
MEM_BASES = ["s0", "s1"]

ALU_RR = ["add", "sub", "xor", "or", "and", "sll", "srl", "sra", "slt", "sltu",
          "addw", "subw", "sllw", "srlw", "sraw"]
ALU_RI = ["addi", "xori", "ori", "andi", "slti", "sltiu", "addiw"]
ZBB_RR = ["sh1add", "sh2add", "sh3add", "min", "max", "minu", "maxu", "rol", "ror", "rolw", "rorw"]
ZBB_R1 = ["clz", "ctz", "cpop", "clzw", "ctzw", "cpopw", "sext.b", "sext.h", "rev8"]
MUL_RR = ["mul", "mulh", "mulhu", "mulhsu", "mulw"]
DIV_RR = ["div", "divu", "rem", "remu", "divw", "divuw", "remw", "remuw"]

FP_S_BIN = ["fadd.s", "fsub.s", "fmul.s", "fmin.s", "fmax.s", "fsgnj.s", "fsgnjn.s", "fsgnjx.s"]
FP_D_BIN = ["fadd.d", "fsub.d", "fmul.d", "fmin.d", "fmax.d", "fsgnj.d", "fsgnjn.d", "fsgnjx.d"]
FP_S_FMA = ["fmadd.s", "fmsub.s", "fnmadd.s", "fnmsub.s"]
FP_D_FMA = ["fmadd.d", "fmsub.d", "fnmadd.d", "fnmsub.d"]
FP_CMP   = ["feq.s", "flt.s", "fle.s", "feq.d", "flt.d", "fle.d"]


def rint(rng): return rng.choice(INT_REGS)
def rfp(rng):  return rng.choice(FP_REGS)


def gen_alu_step(rng):
    k = rng.random()
    rd, rs1, rs2 = rint(rng), rint(rng), rint(rng)
    if k < 0.28:
        return [f"{rng.choice(ALU_RR)} {rd}, {rs1}, {rs2}"]
    elif k < 0.45:
        imm = rng.randint(-1024, 1023)
        return [f"{rng.choice(ALU_RI)} {rd}, {rs1}, {imm}"]
    elif k < 0.60:
        # Move-elimination chain (2-4 hops)
        chain = []
        cur = rs1
        for _ in range(rng.randint(2, 4)):
            nxt = rint(rng)
            chain.append(f"mv {nxt}, {cur}")
            cur = nxt
        return chain
    elif k < 0.72:
        return [f"{rng.choice(ZBB_RR)} {rd}, {rs1}, {rs2}"]
    elif k < 0.80:
        return [f"{rng.choice(ZBB_R1)} {rd}, {rs1}"]
    elif k < 0.90:
        return [f"{rng.choice(MUL_RR)} {rd}, {rs1}, {rs2}"]
    else:
        return [f"{rng.choice(DIV_RR)} {rd}, {rs1}, {rs2}"]


def gen_fp_step(rng):
    k = rng.random()
    fd, fs1, fs2, fs3 = rfp(rng), rfp(rng), rfp(rng), rfp(rng)
    rd, rs1 = rint(rng), rint(rng)
    if k < 0.22:
        # Deliberate writeback burst: 2x I2F + FMISC + FMA in same window
        return [
            f"fmv.w.x {rfp(rng)}, {rint(rng)}",
            f"fmv.d.x {rfp(rng)}, {rint(rng)}",
            f"{rng.choice(['fsgnj.s', 'fsgnjn.s', 'fsgnj.d', 'fsgnjx.d'])} {rfp(rng)}, {rfp(rng)}, {rfp(rng)}",
            f"{rng.choice(FP_S_FMA)} {rfp(rng)}, {rfp(rng)}, {rfp(rng)}, {rfp(rng)}",
        ]
    elif k < 0.42:
        return [f"{rng.choice(FP_S_BIN)} {fd}, {fs1}, {fs2}"]
    elif k < 0.60:
        return [f"{rng.choice(FP_D_BIN)} {fd}, {fs1}, {fs2}"]
    elif k < 0.72:
        return [f"{rng.choice(FP_S_FMA + FP_D_FMA)} {fd}, {fs1}, {fs2}, {fs3}"]
    elif k < 0.82:
        return [f"{rng.choice(FP_CMP)} {rd}, {fs1}, {fs2}"]
    elif k < 0.90:
        op = rng.choice(["fmv.x.w", "fmv.x.d", "fclass.s", "fclass.d", "fcvt.w.s", "fcvt.l.d"])
        return [f"{op} {rd}, {fs1}"]
    elif k < 0.96:
        op = rng.choice(["fmv.w.x", "fmv.d.x", "fcvt.s.w", "fcvt.d.l"])
        return [f"{op} {fd}, {rs1}"]
    else:
        op = rng.choice(["fdiv.s", "fdiv.d", "fsqrt.s", "fsqrt.d"])
        if "sqrt" in op:
            return [f"{op} {fd}, {fs1}"]
        return [f"{op} {fd}, {fs1}, {fs2}"]


def gen_lsu_step(rng):
    # Narrow 64-byte window (offsets 0..56) to maximize STLF & cross-word overlap collisions!
    base = rng.choice(MEM_BASES)
    k = rng.random()
    if k < 0.35:
        # Store-then-load overlap burst at same or adjacent bytes
        off8 = rng.randrange(0, 56, 8)
        sub_off = off8 + rng.choice([0, 1, 2, 4])
        lines = []
        st_kind = rng.choice(["sd", "sw", "sh", "sb"])
        if st_kind == "sd":
            lines.append(f"sd {rint(rng)}, {off8}({base})")
        elif st_kind == "sw":
            lines.append(f"sw {rint(rng)}, {off8 + rng.choice([0, 4])}({base})")
        elif st_kind == "sh":
            lines.append(f"sh {rint(rng)}, {off8 + rng.choice([0, 2, 4, 6])}({base})")
        else:
            lines.append(f"sb {rint(rng)}, {sub_off}({base})")
        ld_kind = rng.choice(["ld", "lw", "lwu", "lh", "lhu", "lb", "lbu"])
        if ld_kind == "ld":
            lines.append(f"ld {rint(rng)}, {off8}({base})")
        elif ld_kind in ("lw", "lwu"):
            lines.append(f"{ld_kind} {rint(rng)}, {off8 + rng.choice([0, 4])}({base})")
        elif ld_kind in ("lh", "lhu"):
            lines.append(f"{ld_kind} {rint(rng)}, {off8 + rng.choice([0, 2, 4, 6])}({base})")
        else:
            lines.append(f"{ld_kind} {rint(rng)}, {sub_off}({base})")
        return lines
    elif k < 0.60:
        # Store burst (WBP / STQ pressure)
        off8 = rng.randrange(0, 48, 8)
        return [
            f"sd {rint(rng)}, {off8}({base})",
            f"sw {rint(rng)}, {off8 + 8}({base})",
            f"sh {rint(rng)}, {off8 + 12}({base})",
            f"sb {rint(rng)}, {off8 + 14}({base})",
        ]
    elif k < 0.78:
        # FP load/store
        off8 = rng.randrange(0, 56, 8)
        op = rng.choice(["fld", "fsd", "flw", "fsw"])
        return [f"{op} {rfp(rng)}, {off8}({base})"]
    elif k < 0.92:
        # Atomic AMO on aligned address in sandbox
        off8 = rng.randrange(0, 56, 8)
        amo = rng.choice(["amoadd.d", "amoswap.d", "amoxor.d", "amoand.d", "amoor.d",
                          "amoadd.w", "amoswap.w", "amoxor.w", "amomin.w", "amomaxu.w"])
        return [
            f"addi s9, {base}, {off8}",
            f"{amo} {rint(rng)}, {rint(rng)}, (s9)",
        ]
    else:
        # LR/SC pair (no IRQ in this block)
        off8 = rng.randrange(0, 56, 8)
        return [
            f"addi s9, {base}, {off8}",
            f"lr.d {rint(rng)}, (s9)",
            f"sc.d {rint(rng)}, {rint(rng)}, (s9)",
        ]


def gen_fe_step(rng, step_id):
    k = rng.random()
    if k < 0.50:
        # Short forward conditional branch skipping 1-3 instructions
        br = rng.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"])
        lbl = f"L_fwd_{step_id}"
        lines = [f"{br} {rint(rng)}, {rint(rng)}, {lbl}"]
        for _ in range(rng.randint(1, 3)):
            lines.extend(gen_alu_step(rng))
        lines.append(f"{lbl}:")
        return lines
    elif k < 0.78:
        # Bounded short backward loop (2-4 iterations using s9, never clobbering trap budget s11)
        lbl = f"L_lp_{step_id}"
        iters = rng.randint(2, 4)
        lines = [f"li s9, {iters}", f"{lbl}:"]
        lines.extend(gen_alu_step(rng))
        if rng.random() < 0.5:
            # Avoid AMO/LRSC inside loop so s9 stays intact
            lines.append(f"sd {rint(rng)}, {rng.randrange(0, 48, 8)}({rng.choice(MEM_BASES)})")
            lines.append(f"ld {rint(rng)}, {rng.randrange(0, 48, 8)}({rng.choice(MEM_BASES)})")
        lines.append(f"addi s9, s9, -1")
        lines.append(f"bgtz s9, {lbl}")
        return lines
    elif k < 0.94:
        # Local JAL call + return stub (tests RAS / BPU)
        lbl_fn = f"L_fn_{step_id}"
        lbl_end = f"L_end_{step_id}"
        return [
            f"jal ra, {lbl_fn}",
            f"j {lbl_end}",
            f"{lbl_fn}:",
            f"addi {rint(rng)}, {rint(rng)}, {rng.randint(-16, 15)}",
            f"ret",
            f"{lbl_end}:",
        ]
    else:
        return ["fence.i"]


def gen_priv_step(rng):
    k = rng.random()
    rd, rs1 = rint(rng), rint(rng)
    if k < 0.45:
        csr = rng.choice(["mscratch", "sscratch", "fflags", "frm"])
        op = rng.choice(["csrrw", "csrrs", "csrrc"])
        return [f"{op} {rd}, {csr}, {rs1}"]
    elif k < 0.75:
        # Controlled ecall (M-mode trap handler skips 4B and returns via mret)
        return [".option push", ".option norvc", "ecall", ".option pop"]
    elif k < 0.90:
        # Controlled illegal instruction (4B, M-mode trap handler skips 4B)
        return [".option push", ".option norvc", ".word 0xffffffff", ".option pop"]
    else:
        return ["sfence.vma"]


def gen_priv_adversarial_step(rng, seed, sid):
    """Adversarial M/S/U privilege transitions, CSR RMW bursts, illegal/priv hazards, and swept async IRQs."""
    k = rng.random()
    rd, rs1 = rint(rng), rint(rng)
    delta = 1 + ((seed * 13 + sid * 7) % 64)

    if k < 0.18:
        # Cycle-by-cycle swept async TIMER IRQ injection racing ALU/LSU/LRSC/branch
        tvec_mode = rng.choice([0, 1])
        mideleg_val = rng.choice([0, 0x2, 0x20, 0x200, 0x222])
        lines = [
            f"la   t0, m_vec_table",
            f"ori  t0, t0, {tvec_mode}",
            f"csrw mtvec, t0",
            f"li   t0, {mideleg_val}",
            f"csrw mideleg, t0",
            f"ld   t0, 0(s6)",
            f"addi t0, t0, {delta}",
            f"sd   t0, 8(s6)",
            f"li   t0, 0x2aa",
            f"csrw mie, t0",
            f"csrsi mstatus, 0x8",
        ]
        # Workload racing the timer IRQ (LR/SC + STLF + branches + FP)
        off8 = rng.randrange(0, 48, 8)
        lines.extend([
            f"addi s9, s0, {off8}",
            f"lr.d {rint(rng)}, (s9)",
            f"addi {rint(rng)}, {rint(rng)}, {rng.randint(-8, 7)}",
            f"sc.d {rint(rng)}, {rint(rng)}, (s9)",
            f"sd   {rint(rng)}, {off8}(s1)",
            f"ld   {rint(rng)}, {off8}(s1)",
        ])
        lines.extend(gen_alu_step(rng))
        lines.append("csrci mstatus, 0x8")
        return lines

    elif k < 0.30:
        # Async External IRQ (XPS_INTC + UART THRE -> SEIP_EXT) + Software MIP injection
        mideleg_seip = rng.choice([0, 0x200, 0x222])
        sw_mask = rng.choice([0x0, 0x2, 0x20, 0x200, 0x222])
        lines = [
            f"li   t0, {mideleg_seip}",
            f"csrw mideleg, t0",
            f"li   t0, 0x2a2",
            f"csrw mie, t0",
            # Arm XPS_INTC IRQ #2 (UART) + UART THRE interrupt
            f"li   t0, 0x4",
            f"sw   t0, 8(s7)",
            f"li   t0, 0x3",
            f"sw   t0, 28(s7)",
            f"li   t0, 0x2",
            f"sb   t0, 1(s8)",
        ]
        if sw_mask:
            lines.extend([f"li   t0, {sw_mask}", f"csrs mip, t0"])
        lines.append("csrsi mstatus, 0x8")
        lines.extend(gen_lsu_step(rng))
        lines.extend(gen_alu_step(rng))
        lines.extend([
            "csrci mstatus, 0x8",
            "sb   zero, 1(s8)",
            "sw   zero, 8(s7)",
            "li   t0, -1",
            "sw   t0, 12(s7)",
            "li   t0, 0x222",
            "csrc mip, t0",
        ])
        return lines

    elif k < 0.56:
        # Rapid M -> S -> (optional U) -> S/M privilege transition with random medeleg/mideleg/TVM/TW/TSR + async IRQ
        lbl_s = f"L_smode_{sid}"
        lbl_u = f"L_umode_{sid}"
        lbl_done = f"L_priv_done_{sid}"
        # Keep medeleg[9]=0 so S-mode return ecall always escalates cleanly to M-mode
        medeleg_val = rng.choice([0x0, 0x4, 0x100, 0x104, 0x10c, 0xb10c])
        mideleg_val = rng.choice([0x0, 0x2, 0x22, 0x222])
        tvm = rng.choice([0, 1])
        tw  = rng.choice([0, 1])
        tsr = rng.choice([0, 1])
        s_tvec_mode = rng.choice([0, 1])
        go_u = rng.random() < 0.65
        arm_irq = rng.random() < 0.60
        mstat_bits = (tvm << 20) | (tw << 21) | (tsr << 22) | (1 << 11)  # MPP=S
        if rng.random() < 0.5:
            mstat_bits |= (1 << 1) | (1 << 5)  # SIE/SPIE
        lines = [
            f"la   t0, s_vec_table",
            f"ori  t0, t0, {s_tvec_mode}",
            f"csrw stvec, t0",
            f"li   t0, {medeleg_val}",
            f"csrw medeleg, t0",
            f"li   t0, {mideleg_val}",
            f"csrw mideleg, t0",
            f"li   t0, 0x2aa",
            f"csrw mie, t0",
        ]
        if arm_irq:
            lines.extend([
                f"ld   t0, 0(s6)",
                f"addi t0, t0, {delta}",
                f"sd   t0, 8(s6)",
            ])
        lines.extend([
            # Clear MPP/TVM/TW/TSR/SIE then apply chosen bits + MPIE (so MIE turns on upon mret)
            f"li   t0, (3<<11)|(1<<20)|(1<<21)|(1<<22)|(1<<7)|(1<<3)|(1<<1)",
            f"csrc mstatus, t0",
            f"li   t0, {mstat_bits | (1 << 7)}",
            f"csrs mstatus, t0",
            f"la   t0, {lbl_s}",
            f"csrw mepc, t0",
            f"mret",
            f"{lbl_s}:",
            # Inside S-mode: exercise sscratch, sstatus, sfence.vma (TVM hazard), satp read (TVM), wfi (TW), illegal M-CSR
            f"csrrw {rd}, sscratch, {rs1}",
            f"sfence.vma",
            f"csrr {rd}, satp",
            f"wfi",
            f".option push",
            f".option norvc",
            f"csrr {rd}, mstatus",  # illegal in S-mode -> traps to M (or S if medeleg[2]=1)
            f".option pop",
        ])
        if go_u:
            lines.extend([
                # Drop S -> U via sret (if TSR=1, sret traps and skips into U-block still safely in S-mode!)
                f"li   t0, (1<<8)",
                f"csrc sstatus, t0",
                f"li   t0, (1<<5)",
                f"csrs sstatus, t0",
                f"la   t0, {lbl_u}",
                f"csrw sepc, t0",
                f"sret",
                f"{lbl_u}:",
                # Inside U-mode: ALU + LR/SC + illegal wfi + illegal sstatus read + ecall
                f"addi s9, s0, {rng.randrange(0, 48, 8)}",
                f"lr.w {rint(rng)}, (s9)",
                f"sc.w {rint(rng)}, {rint(rng)}, (s9)",
                f"wfi",
                f".option push",
                f".option norvc",
                f"csrr {rd}, sstatus",
                f"li a7, 0",
                f"ecall",
                f".option pop",
            ])
        lines.extend([
            # Escalate cleanly back to M-mode from whatever privilege we are currently in
            f"jal  ra, back_to_m",
            f"{lbl_done}:",
            f"li   t0, (1<<20)|(1<<21)|(1<<22)|(1<<3)",
            f"csrc mstatus, t0",
            f"li   t0, 0x2000",
            f"csrs mstatus, t0",
        ])
        return lines

    elif k < 0.74:
        # Random CSR RMW bursts on medeleg / mideleg / mstatus / mie / mtvec / stvec / satp(Bare) / fcsr (D09 stress)
        mstat_toggle = rng.choice([0x00002, 0x00020, 0x00080, 0x00100, 0x01800, 0x20000, 0x40000, 0x80000, 0x100000, 0x200000, 0x400000])
        lines = [
            f"li   t0, {rng.getrandbits(16) & 0xfdff}",
            f"csrrw {rd}, medeleg, t0",
            f"li   t0, {rng.getrandbits(12)}",
            f"csrrw {rint(rng)}, mideleg, t0",
            f"li   t0, {rng.getrandbits(12)}",
            f"csrrw {rint(rng)}, mie, t0",
            f"li   t0, {mstat_toggle}",
            f"{rng.choice(['csrrs', 'csrrc'])} {rint(rng)}, mstatus, t0",
            # Back-to-back csrrwi burst (D09 CSR write-buffer hazard)
            f"csrrwi {rint(rng)}, mscratch, {rng.randint(0, 31)}",
            f"csrrwi {rint(rng)}, sscratch, {rng.randint(0, 31)}",
            f"csrrwi {rint(rng)}, fflags, {rng.randint(0, 31)}",
            f"csrrwi {rint(rng)}, mscratch, {rng.randint(0, 31)}",
            # Bare-mode satp write (MODE=0) + sfence.vma
            f"li   t0, {rng.getrandbits(20)}",
            f"csrw satp, t0",
            f"sfence.vma",
            f"csrw satp, zero",
            # Restore FS=Initial and clear TVM/TW/TSR/MPRV
            f"li   t0, (1<<17)|(1<<20)|(1<<21)|(1<<22)",
            f"csrc mstatus, t0",
            f"li   t0, 0x2000",
            f"csrs mstatus, t0",
        ]
        return lines

    elif k < 0.88:
        # Illegal encodings (4B + 2B RVC illegal), RO CSR writes (D02/D03), non-existent CSR, wfi, ecall
        choice = rng.randint(0, 5)
        if choice == 0:
            return [".option push", ".option norvc", ".word 0xffffffff", ".option pop"]
        elif choice == 1:
            return [".option push", ".option rvc", ".hword 0x0000", ".option pop"]
        elif choice == 2:
            return [".option push", ".option norvc", f"csrrw {rd}, mhartid, {rs1}", ".option pop"]
        elif choice == 3:
            return [".option push", ".option norvc", f"csrrs {rd}, 0xfff, {rs1}", ".option pop"]
        elif choice == 4:
            return ["wfi", "sfence.vma"]
        else:
            return [".option push", ".option norvc", "ecall", ".option pop"]

    else:
        # Interleave standard OoO stress (ALU / FP / LSU / FE branches) under active IRQ/CSR context
        sub = rng.choice([0, 1, 2, 3])
        if sub == 0:
            return gen_alu_step(rng)
        elif sub == 1:
            return gen_fp_step(rng)
        elif sub == 2:
            return gen_lsu_step(rng)
        else:
            return gen_fe_step(rng, sid)


def generate(seed, profile, n_steps):
    rng = random.Random(seed)
    use_rvc = profile in ("fe_rvc", "mixed", "priv_adversarial")
    is_adv = (profile == "priv_adversarial")
    lines = [
        f"/* Auto-generated RV64GC fuzz program: seed={seed} profile={profile} steps={n_steps} */",
        "    .option norelax",
        "    .option rvc" if use_rvc else "    .option norvc",
        '    .section .text.start,"ax",@progbits',
        "    .globl _start",
        "_start:",
    ]
    if is_adv:
        lines.extend([
            "    /* Install M-mode & S-mode vectored/direct trap tables */",
            "    la   t0, m_vec_table",
            "    csrw mtvec, t0",
            "    la   t0, s_vec_table",
            "    csrw stvec, t0",
            "    /* Enable mstatus.FS = Initial (0x2000) */",
            "    li   t0, 0x2000",
            "    csrs mstatus, t0",
            "    /* Sandbox RAM + MMIO bases + bounded trap budget (s11) */",
            "    li   s0, 0x80020000",
            "    li   s1, 0x80024000",
            "    li   s6, 0x1fd0e000",
            "    li   s7, 0x1fb00000",
            "    li   s8, 0x10000000",
            "    li   s11, 200",
            "    /* Park timer & silence external IRQ initially */",
            "    li   t0, -1",
            "    sd   t0, 8(s6)",
            "    sb   zero, 1(s8)",
            "    sw   zero, 8(s7)",
            "    sw   t0, 12(s7)",
        ])
    else:
        lines.extend([
            "    /* Install M-mode trap handler for controlled ecall / illegal-inst */",
            "    la   t0, fuzz_trap_handler",
            "    csrw mtvec, t0",
            "    /* Enable mstatus.FS = Initial (0x2000) */",
            "    li   t0, 0x2000",
            "    csrs mstatus, t0",
            "    /* Sandbox bases (s0, s1 are 16 KiB apart -> same DCache set) */",
            "    li   s0, 0x80020000",
            "    li   s1, 0x80024000",
        ])
    lines.append("    /* Pre-fill 64B sandbox windows with deterministic data */")
    for off in range(0, 64, 8):
        v = rng.getrandbits(64)
        lines.append(f"    li   t0, 0x{v:016x}")
        lines.append(f"    sd   t0, {off}(s0)")
        lines.append(f"    sd   t0, {off}(s1)")
    lines.append("    /* Initialize integer and FP registers */")
    edge_ints = [0, 1, -1, 0x7fffffff, -0x80000000, 0x123456789abcdef0, 0x3f800000, 0xbf800000, 0x40000000]
    for r in INT_REGS:
        v = rng.choice(edge_ints) if rng.random() < 0.4 else rng.getrandbits(64)
        lines.append(f"    li   {r}, {v if v < 0 else hex(v)}")
    fp_inits = [0x3ff0000000000000, 0xbff0000000000000, 0x4000000000000000,
                0x0000000000000000, 0xffffffff3f800000, 0xffffffffbf800000, 0xffffffff40400000]
    for fr in FP_REGS:
        v = rng.choice(fp_inits)
        lines.append(f"    li   t0, 0x{v:016x}")
        lines.append(f"    fmv.d.x {fr}, t0")

    weights_map = {
        "alu_fp":    (0.45, 0.45, 0.05, 0.05, 0.00),
        "lsu_stlf":  (0.15, 0.05, 0.70, 0.10, 0.00),
        "fe_rvc":    (0.25, 0.10, 0.15, 0.50, 0.00),
        "priv_trap": (0.25, 0.15, 0.20, 0.10, 0.30),
        "mixed":     (0.28, 0.22, 0.26, 0.18, 0.06),
    }

    for sid in range(n_steps):
        lines.append(f"# STEP_BEGIN {sid}")
        if is_adv:
            body = gen_priv_adversarial_step(rng, seed, sid)
        else:
            w_alu, w_fp, w_lsu, w_fe, w_priv = weights_map[profile]
            r = rng.random()
            if r < w_alu:
                body = gen_alu_step(rng)
            elif r < w_alu + w_fp:
                body = gen_fp_step(rng)
            elif r < w_alu + w_fp + w_lsu:
                body = gen_lsu_step(rng)
            elif r < w_alu + w_fp + w_lsu + w_fe:
                body = gen_fe_step(rng, sid)
            else:
                body = gen_priv_step(rng)
        for inst in body:
            lines.append(inst if inst.endswith(":") or inst.startswith(".") else f"    {inst}")
        lines.append(f"# STEP_END {sid}")

    if is_adv:
        lines.extend([
            "priv_exit:",
            "    /* Clean shutdown: silence all IRQs before ebreak */",
            "    li   gp, -1",
            "    sd   gp, 8(s6)",
            "    sb   zero, 1(s8)",
            "    sw   zero, 8(s7)",
            "    li   a0, 0",
            "    ebreak",
            "",
            "    .option push",
            "    .option norvc",
            "back_to_m:",
            "    /* Keep a7 != 8 so S-mode ecall never triggers librefcpu legacy SBI_SHUTDOWN exit hook */",
            "    li   a7, 0",
            "back_to_m_ecall:",
            "    ecall",
            "    ret",
            "",
            "    /* 64B-aligned M-mode trap vector table (supports Direct MODE=0 and Vectored MODE=1) */",
            "    .balign 64",
            "m_vec_table:",
            "    j    m_sync_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "    j    m_irq_trap",
            "",
            "m_sync_trap:",
            "    csrr gp, mcause",
            "    bltz gp, m_irq_trap",
            "    addi s11, s11, -1",
            "    blez s11, m_budget_exit",
            "    csrr s10, mepc",
            "    /* Check controlled privilege escalation helper back_to_m */",
            "    la   tp, back_to_m_ecall",
            "    beq  s10, tp, m_promote_ret",
            "    la   tp, s_to_m_ecall_insn",
            "    beq  s10, tp, m_promote_ret",
            "    /* Advance mepc past trapping 2B or 4B instruction */",
            "    lhu  tp, 0(s10)",
            "    andi tp, tp, 3",
            "    li   gp, 3",
            "    beq  tp, gp, m_adv4",
            "    addi s10, s10, 2",
            "    j    m_done_adv",
            "m_adv4:",
            "    addi s10, s10, 4",
            "m_done_adv:",
            "    csrw mepc, s10",
            "    mret",
            "",
            "m_promote_ret:",
            "    /* Return directly to caller ra in M-mode with MIE=0 */",
            "    li   tp, (3 << 11)",
            "    csrs mstatus, tp",
            "    li   tp, (1 << 7)",
            "    csrc mstatus, tp",
            "    csrw mepc, ra",
            "    mret",
            "",
            "m_irq_trap:",
            "    addi s11, s11, -1",
            "    /* Silence ALL pending async IRQ sources so handler never livelocks */",
            "    li   tp, -1",
            "    sd   tp, 8(s6)",
            "    sb   zero, 1(s8)",
            "    sw   zero, 8(s7)",
            "    sw   tp, 12(s7)",
            "    li   tp, 0x222",
            "    csrc mip, tp",
            "    blez s11, m_budget_exit",
            "    mret",
            "",
            "m_budget_exit:",
            "    csrw mie, zero",
            "    li   tp, (1 << 3) | (1 << 1)",
            "    csrc mstatus, tp",
            "    j    priv_exit",
            "",
            "    /* 64B-aligned S-mode trap vector table (Direct & Vectored) */",
            "    .balign 64",
            "s_vec_table:",
            "    j    s_sync_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "    j    s_irq_trap",
            "",
            "s_sync_trap:",
            "    csrr gp, scause",
            "    bltz gp, s_irq_trap",
            "    addi s11, s11, -1",
            "    blez s11, priv_exit",
            "    csrr s10, sepc",
            "    la   tp, back_to_m_ecall",
            "    beq  s10, tp, s_to_m_ecall",
            "    lhu  tp, 0(s10)",
            "    andi tp, tp, 3",
            "    li   gp, 3",
            "    beq  tp, gp, s_adv4",
            "    addi s10, s10, 2",
            "    j    s_done_adv",
            "s_adv4:",
            "    addi s10, s10, 4",
            "s_done_adv:",
            "    csrw sepc, s10",
            "    sret",
            "",
            "s_to_m_ecall:",
            "    li   a7, 0",
            "s_to_m_ecall_insn:",
            "    ecall",
            "",
            "s_irq_trap:",
            "    addi s11, s11, -1",
            "    li   tp, -1",
            "    sd   tp, 8(s6)",
            "    sb   zero, 1(s8)",
            "    sw   zero, 8(s7)",
            "    sw   tp, 12(s7)",
            "    li   tp, 0x2",
            "    csrc sip, tp",
            "    csrw sie, zero",
            "    blez s11, priv_exit",
            "    sret",
            "    .option pop",
        ])
    else:
        lines.extend([
            "    li   a0, 0",
            "    ebreak",
            "",
            "    .balign 4",
            "fuzz_trap_handler:",
            "    /* Advance mepc past trapping 4B instruction (ecall / illegal .word) */",
            "    csrr s10, mepc",
            "    addi s10, s10, 4",
            "    csrw mepc, s10",
            "    mret",
        ])
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--profile", choices=["mixed", "alu_fp", "lsu_stlf", "fe_rvc", "priv_trap", "priv_adversarial"], default="mixed")
    ap.add_argument("--steps", type=int, default=120)
    ap.add_argument("-o", "--out", required=True)
    args = ap.parse_args()
    with open(args.out, "w") as fp:
        fp.write(generate(args.seed, args.profile, args.steps))


if __name__ == "__main__":
    main()
