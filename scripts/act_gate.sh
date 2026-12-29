#!/usr/bin/env bash
# Unified FM <-> Spike <-> RTL official RISC-V compliance regression harness (riscv-tests + optional ACT).
# Runs all implemented RV64GC + Zba/Zbb/Zbc/Zbs + Zicntr/Sstc + Sv39 suites (rv64mi, rv64si, rv64ui, rv64um, rv64ua,
# rv64uf, rv64ud, rv64uc, rv64uzba, rv64uzbb, rv64uzbc, rv64uzbs) on:
#   1) RTL core_tb with lockstep Function-Model difftest (SOC_TB_FM=1 SOC_TB_FM_STRICT=1) + SVA
#   2) Native Spike ISA reference simulator (HTIF tohost ELF)
# Verifies 3-way compliance parity (FM <-> Spike <-> RTL) and emits an explicit exclusion table.
#
#   usage: scripts/act_gate.sh <core_tb> <outdir>
#   env:
#     RISCV_TESTS  path to riscv-tests checkout (default: ~/qimeng1-serial-regression/source/baremetal/riscv-tests)
#     SPIKE        path to native spike binary (default: auto-detect /nfs_global/.../spike or PATH; "none" to skip)
#     SUITES       space-separated suites (default: all 12 supported RV64 suites incl. rv64mi & rv64si)
#     JOBS         parallel workers (default: 16)
#     MAX_CYCLES   per-test RTL cycle cap (default: 300000)
#     SAVE_COV=1   save per-test Verilator coverage .cov.dat under <outdir>/logs/
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../" && pwd)
. "$ROOT/scripts/env.sh"

TB=${1:?usage: act_gate.sh <core_tb> <outdir>}
OUT=${2:?usage: act_gate.sh <core_tb> <outdir>}
[ -x "$TB" ] || { echo "ERROR: core_tb not executable: $TB" >&2; exit 2; }
RT=${RISCV_TESTS:-$HOME/qimeng1-serial-regression/source/baremetal/riscv-tests}
if [ ! -d "$RT/isa" ] && [ -d "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/riscv-tests/isa" ]; then
  RT="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/riscv-tests"
fi
[ -d "$RT/isa" ] || { echo "ERROR: riscv-tests not found at $RT/isa (set RISCV_TESTS=...)"; exit 1; }

if [ -z "${SPIKE:-}" ]; then
  if [ -x "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/spike/bin/spike" ]; then
    SPIKE="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/spike/bin/spike"
  elif command -v spike >/dev/null 2>&1; then
    SPIKE=$(command -v spike)
  else
    SPIKE="none"
  fi
fi

SUITES=${SUITES:-"rv64mi rv64si rv64ui rv64um rv64ua rv64uf rv64ud rv64uc rv64uzba rv64uzbb rv64uzbc rv64uzbs"}
JOBS=${JOBS:-16}
MAX_CYCLES=${MAX_CYCLES:-300000}
SAVE_COV=${SAVE_COV:-0}

RV_CC=${RV_CC:-$(command -v clang || command -v clang-18)}
LLD=${LLD:-$(command -v ld.lld)}
OBJCOPY=${OBJCOPY:-$(command -v llvm-objcopy || command -v llvm-objcopy-18 || command -v objcopy)}
BM="${TM_DIR:-$AI_HUMA_ROOT/trace-model}/baremetal"

mkdir -p "$OUT/env_rtl" "$OUT/env_spike" "$OUT/bins" "$OUT/logs"

# ---- Documented platform exclusion list (returns reason string if excluded, empty otherwise) ----
skip_reason() {
  case "$1" in
    rv64ui-ma_data)
      echo "No Zicclsm: requires non-trapping hardware misaligned load/store (subtest gp=1 lh 1(s0) traps CAUSE_MISALIGNED_LOAD=4 on both RTL+FM and Spike; A-1 strict trap-on-misaligned verified by rv64mi-{ma_addr,*-misaligned})" ;;
    rv64mi-pmpaddr)
      echo "A-3: PMP CSRs (pmpcfg*/pmpaddr*, n_pmp=0) not implemented (subtest gp=1 csrw pmpcfg0, zero traps CAUSE_ILLEGAL_INSTRUCTION=2 on both RTL+FM and Spike)" ;;
    rv64mi-breakpoint)
      echo "A-3: Sdtrig debug trigger CSRs (tcontrol/tselect/tdata1/tdata2) not implemented (subtests gp=2..11; tcontrol/MCONTROL_* omitted from platform)" ;;
    *)
      echo "" ;;
  esac
}
export -f skip_reason

# ---- Common RISC-V encoding macros for rv64mi / rv64si / rv64u* ----
cat > "$OUT/env_rtl/act_encoding.h" <<'ENC'
#ifndef _ACT_ENCODING_H
#define _ACT_ENCODING_H
#define DRAM_BASE                 0x80000000
#define RISCV_PGSHIFT             12
#define RISCV_PGSIZE              (1 << RISCV_PGSHIFT)
#define PRV_U                     0
#define PRV_S                     1
#define PRV_M                     3
#define MSTATUS_SIE               0x00000002
#define MSTATUS_MIE               0x00000008
#define MSTATUS_SPIE              0x00000020
#define MSTATUS_MPIE              0x00000080
#define MSTATUS_SPP               0x00000100
#define MSTATUS_MPP               0x00001800
#define MSTATUS_FS                0x00006000
#define MSTATUS_MPRV              0x00020000
#define MSTATUS_SUM               0x00040000
#define MSTATUS_MXR               0x00080000
#define MSTATUS_TVM               0x00100000
#define MSTATUS_TW                0x00200000
#define MSTATUS_TSR               0x00400000
#define MSTATUS_UXL               0x0000000300000000
#define MSTATUS_SXL               0x0000000C00000000
#define SSTATUS_SIE               MSTATUS_SIE
#define SSTATUS_SPIE              MSTATUS_SPIE
#define SSTATUS_SPP               MSTATUS_SPP
#define SSTATUS_FS                MSTATUS_FS
#define SSTATUS_SUM               MSTATUS_SUM
#define SSTATUS_MXR               MSTATUS_MXR
#define SSTATUS_UXL               MSTATUS_UXL
#define MIP_SSIP                  (1 << 1)
#define MIP_MSIP                  (1 << 3)
#define MIP_STIP                  (1 << 5)
#define MIP_MTIP                  (1 << 7)
#define MIP_SEIP                  (1 << 9)
#define MIP_MEIP                  (1 << 11)
#define SIP_SSIP                  MIP_SSIP
#define SIP_STIP                  MIP_STIP
#define SIP_SEIP                  MIP_SEIP
#define SATP_MODE                 0xF000000000000000
#define SATP_MODE_SV39            8
#define PTE_V                     0x001
#define PTE_R                     0x002
#define PTE_W                     0x004
#define PTE_X                     0x008
#define PTE_U                     0x010
#define PTE_G                     0x020
#define PTE_A                     0x040
#define PTE_D                     0x080
#define PTE_PPN_SHIFT             10
#define CAUSE_MISALIGNED_FETCH    0
#define CAUSE_ILLEGAL_INSTRUCTION 2
#define CAUSE_BREAKPOINT          3
#define CAUSE_MISALIGNED_LOAD     4
#define CAUSE_LOAD_ACCESS         5
#define CAUSE_MISALIGNED_STORE    6
#define CAUSE_STORE_ACCESS        7
#define CAUSE_USER_ECALL          8
#define CAUSE_SUPERVISOR_ECALL    9
#define CAUSE_MACHINE_ECALL       11
#define CAUSE_FETCH_PAGE_FAULT    12
#define CAUSE_LOAD_PAGE_FAULT     13
#define CAUSE_STORE_PAGE_FAULT    15
#endif
ENC
cp "$OUT/env_rtl/act_encoding.h" "$OUT/env_spike/act_encoding.h"

# ---- 1) Baremetal RTL linker script + startup + riscv_test.h ----
sed -e 's/(wxa!ri)/(wxa)/' -e 's/^\( *\)\. = __stack_size;/\1. += __stack_size;/' -e 's/\(\.stack ORIGIN[^:]*\):/\1 (NOLOAD) :/' \
  "$BM/link.lds" > "$OUT/env_rtl/link.lds.0"
python3 - "$OUT/env_rtl/link.lds.0" "$OUT/env_rtl/link.lds" <<'PY'
import sys
t = open(sys.argv[1]).read()
t = t.replace("  .data ", "  .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } >ram AT>ram\n  .data ", 1)
t = t.replace("  .dma_buffer", "  .bss (NOLOAD) : { *(.sbss .sbss.* .bss .bss.* COMMON) . = ALIGN(8); } >ram AT>ram\n\n  .dma_buffer", 1)
open(sys.argv[2], "w").write(t)
PY

cat > "$OUT/env_rtl/start_act.S" <<'ST'
  .section .init,"ax",@progbits
  .globl _start
  .type _start,@function
_start:
  la gp, __global_pointer
  la sp, _sp
  call main
  j 96f
  .balign 4
96:
  .option push
  .option norvc
  slli x0, x0, 0x1e
  ebreak
  .option pop
1: j 1b

  .section .data,"aw",@progbits
  .align 3
  .weak mtvec_handler
  .weak stvec_handler
  .globl _act_mtvec_ptr
  .globl _act_stvec_ptr
_act_mtvec_ptr: .quad mtvec_handler
_act_stvec_ptr: .quad stvec_handler
ST

cat > "$OUT/env_rtl/riscv_test.h" <<'HDR'
#ifndef _ACT_RTL_RISCV_TEST_H
#define _ACT_RTL_RISCV_TEST_H
#include "act_encoding.h"
#define TESTNUM gp
#define RVTEST_RV32U
#define RVTEST_RV32S
#define RVTEST_RV32M
#define RVTEST_RV64U
#define RVTEST_RV64UF
#define RVTEST_RV64UV
#define RVTEST_RV64M   .set _act_enter_s, 0;
#define RVTEST_RV64S   .set _act_enter_s, 1;

#define RVTEST_CODE_BEGIN                                               \
  .section .text; .globl main; main:                                    \
  .ifndef _act_enter_s; .set _act_enter_s, 0; .endif;                   \
  li t0, MSTATUS_FS; csrs mstatus, t0;                                  \
  la t0, _act_mtvec_ptr; ld t0, 0(t0); beqz t0, 91f; csrw mtvec, t0; 91:\
  la t0, _act_stvec_ptr; ld t0, 0(t0); beqz t0, 92f; csrw stvec, t0; 92:\
  .if _act_enter_s;                                                     \
    li t0, (1<<CAUSE_BREAKPOINT)|(1<<CAUSE_USER_ECALL)|(1<<12)|(1<<13)|(1<<15); \
    csrw medeleg, t0;                                                   \
    li t0, 0x222; csrw mideleg, t0;                                     \
    la t0, 93f; csrw mepc, t0;                                          \
    li t0, MSTATUS_MPP; csrc mstatus, t0;                               \
    li t0, (1 << 11); csrs mstatus, t0;                                 \
    mret;                                                               \
  93:;                                                                  \
  .endif;

#define RVTEST_CODE_END
#define RVTEST_PASS                                                     \
  j 96f; .balign 4; 96:                                                 \
  .option push; .option norvc;                                          \
  li a0, 0; slli x0, x0, 0x1e; ebreak;                                  \
  .option pop;
#define RVTEST_FAIL 99: j 99b;
#define RVTEST_DATA_BEGIN .section .data; .align 4;
#define RVTEST_DATA_END
#endif
HDR

# ---- 2) Native Spike HTIF linker script + startup + riscv_test.h ----
cat > "$OUT/env_spike/link.lds" <<'LDS'
OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS {
  . = 0x80000000;
  .text.init : { *(.text.init) }
  .text : { *(.text .text.*) }
  .rodata : { *(.rodata .rodata.* .srodata .srodata.*) }
  . = ALIGN(0x1000);
  .tohost : { KEEP(*(.tohost)) }
  . = ALIGN(0x1000);
  .data : { *(.data .data.*) }
  .bss (NOLOAD) : { *(.sbss .sbss.* .bss .bss.* COMMON) . = ALIGN(8); }
  . = ALIGN(16);
  . += 0x4000;
  _sp = .;
}
LDS

cat > "$OUT/env_spike/start.S" <<'ST'
  .section .text.init,"ax",@progbits
  .globl _start
_start:
  la sp, _sp
  /* spike_rv64.dtb sets n_pmp=0 (matching AI-Huma A-3 no-PMP platform), so S/U-mode already has full PA access */
  call main
1: j 1b

  .section .tohost,"aw",@progbits
  .align 6
  .globl tohost
tohost:   .dword 0
  .align 6
  .globl fromhost
fromhost: .dword 0

  .section .data,"aw",@progbits
  .align 3
  .weak mtvec_handler
  .weak stvec_handler
  .globl _act_mtvec_ptr
  .globl _act_stvec_ptr
_act_mtvec_ptr: .quad mtvec_handler
_act_stvec_ptr: .quad stvec_handler
ST

cat > "$OUT/env_spike/riscv_test.h" <<'HDR'
#ifndef _ACT_SPIKE_RISCV_TEST_H
#define _ACT_SPIKE_RISCV_TEST_H
#include "act_encoding.h"
#define TESTNUM gp
#define RVTEST_RV32U
#define RVTEST_RV32S
#define RVTEST_RV32M
#define RVTEST_RV64U
#define RVTEST_RV64UF
#define RVTEST_RV64UV
#define RVTEST_RV64M   .set _act_enter_s, 0;
#define RVTEST_RV64S   .set _act_enter_s, 1;

#define RVTEST_CODE_BEGIN                                               \
  .section .text; .globl main; main:                                    \
  .ifndef _act_enter_s; .set _act_enter_s, 0; .endif;                   \
  li t0, MSTATUS_FS; csrs mstatus, t0;                                  \
  la t0, _act_mtvec_ptr; ld t0, 0(t0); beqz t0, 91f; csrw mtvec, t0; 91:\
  la t0, _act_stvec_ptr; ld t0, 0(t0); beqz t0, 92f; csrw stvec, t0; 92:\
  .if _act_enter_s;                                                     \
    li t0, (1<<CAUSE_BREAKPOINT)|(1<<CAUSE_USER_ECALL)|(1<<12)|(1<<13)|(1<<15); \
    csrw medeleg, t0;                                                   \
    li t0, 0x222; csrw mideleg, t0;                                     \
    la t0, 93f; csrw mepc, t0;                                          \
    li t0, MSTATUS_MPP; csrc mstatus, t0;                               \
    li t0, (1 << 11); csrs mstatus, t0;                                 \
    mret;                                                               \
  93:;                                                                  \
  .endif;

#define RVTEST_CODE_END
#define RVTEST_PASS                                                     \
  fence; li t0, 1; la t1, tohost; sd t0, 0(t1); 98: j 98b;
#define RVTEST_FAIL                                                     \
  fence; slli t0, TESTNUM, 1; ori t0, t0, 1;                            \
  li t2, 3; bgeu t0, t2, 97f; li t0, 3;                                 \
  97: la t1, tohost; sd t0, 0(t1); 99: j 99b;
#define RVTEST_DATA_BEGIN .section .data; .align 4;
#define RVTEST_DATA_END
#endif
HDR

CT="--target=riscv64 -march=rv64imafdc_zba_zbb_zbc_zbs_zicsr_zifencei -mabi=lp64d -mcmodel=medany"
"$RV_CC" $CT -c "$OUT/env_rtl/start_act.S" -o "$OUT/env_rtl/start.o" || { echo "ERROR: act_gate: failed to compile RTL start.o" >&2; exit 1; }
"$RV_CC" $CT -c "$OUT/env_spike/start.S" -o "$OUT/env_spike/start.o" || { echo "ERROR: act_gate: failed to compile Spike start.o" >&2; exit 1; }

# Precompiled minimal Sv39 DTB for Native Spike (1022 bytes; enables sv39 + Zicntr/Sstc + 2 GiB @ 0x80000000 + CLINT + HTIF
# without requiring dtc on compute nodes, avoiding Spike's --disable-dtb Bare-MMU fallback on sfence.vma).
base64 -d > "$OUT/env_spike/spike_rv64.dtb" <<'DTB_B64'
0A3+7QAAA/4AAAA4AAADTAAAACgAAAARAAAAEAAAAAAAAACyAAADFAAAAAAAAAAAAAAAAAAAAAAA
AAABAAAAAAAAAAMAAAAEAAAAAAAAAAIAAAADAAAABAAAAA8AAAACAAAAAwAAABYAAAAbdWNiYmFy
LHNwaWtlLWJhcmUtZGV2AAAAAAAAAwAAABIAAAAmdWNiYmFyLHNwaWtlLWJhcmUAAAAAAAABY3B1
cwAAAAAAAAADAAAABAAAAAAAAAABAAAAAwAAAAQAAAAPAAAAAAAAAAMAAAAEAAAALACYloAAAAAB
Y3B1QDAAAAAAAAADAAAABAAAAD9jcHUAAAAAAwAAAAQAAABLAAAAAAAAAAMAAAAFAAAAT29rYXkA
AAAAAAAAAwAAAAYAAAAbcmlzY3YAAAAAAAADAAAAJwAAAFZydjY0aW1hZmRjX3piYV96YmJfemJj
X3pic196aWNudHJfc3N0YwAAAAAAAwAAAAsAAABgcmlzY3Ysc3YzOQAAAAAAAWludGVycnVwdC1j
b250cm9sbGVyAAAAAAAAAAMAAAAEAAAAAAAAAAIAAAADAAAABAAAAGkAAAABAAAAAwAAAAAAAAB6
AAAAAwAAAA8AAAAbcmlzY3YsY3B1LWludGMAAAAAAAMAAAAEAAAAjwAAAAEAAAACAAAAAgAAAAIA
AAABbWVtb3J5QDgwMDAwMDAwAAAAAAMAAAAHAAAAP21lbW9yeQAAAAAAAwAAABAAAABLAAAAAIAA
AAAAAAAAgAAAAAAAAAIAAAABc29jAAAAAAMAAAAEAAAAAAAAAAIAAAADAAAABAAAAA8AAAACAAAA
AwAAACEAAAAbdWNiYmFyLHNwaWtlLWJhcmUtc29jAHNpbXBsZS1idXMAAAAAAAAAAwAAAAAAAACX
AAAAAWNsaW50QDIwMDAwMDAAAAAAAAADAAAADQAAABtyaXNjdixjbGludDAAAAAAAAAAAwAAABAA
AACeAAAAAQAAAAMAAAABAAAABwAAAAMAAAAQAAAASwAAAAACAAAAAAAAAAAMAAAAAAACAAAAAgAA
AAFodGlmAAAAAAAAAAMAAAAKAAAAG3VjYixodGlmMAAAAAAAAAIAAAACAAAACSNhZGRyZXNzLWNl
bGxzACNzaXplLWNlbGxzAGNvbXBhdGlibGUAbW9kZWwAdGltZWJhc2UtZnJlcXVlbmN5AGRldmlj
ZV90eXBlAHJlZwBzdGF0dXMAcmlzY3YsaXNhAG1tdS10eXBlACNpbnRlcnJ1cHQtY2VsbHMAaW50
ZXJydXB0LWNvbnRyb2xsZXIAcGhhbmRsZQByYW5nZXMAaW50ZXJydXB0cy1leHRlbmRlZAA=
DTB_B64

# Probe Spike ISA flag support if Spike is enabled
SPIKE_ISA="rv64imafdc_zba_zbb_zbc_zbs_zicntr_sstc"
if [ "$SPIKE" != "none" ]; then
  if ! "$SPIKE" --isa="$SPIKE_ISA" --help >/dev/null 2>&1; then
    SPIKE_ISA="rv64gc_zba_zbb_zbc_zbs_zicntr_sstc"
  fi
fi

# Collect all .S tests across SUITES
LIST="$OUT/tests.list"
: > "$LIST"
for suite in $SUITES; do
  [ -d "$RT/isa/$suite" ] || continue
  for s in "$RT/isa/$suite"/*.S; do
    [ -f "$s" ] || continue
    echo "$suite $(basename "$s" .S) $s" >> "$LIST"
  done
done

run_one() {
  local suite=$1 name=$2 src=$3
  local t="${suite}-${name}"
  local why
  why=$(skip_reason "$t")
  if [ -n "$why" ]; then
    echo "SKIP $t ($why)"
    return
  fi

  local d="$OUT/bins/$t"
  mkdir -p "$d"

  # 1) Build & run baremetal RTL + FM
  if ! "$RV_CC" $CT -ffreestanding -nostdlib -I"$OUT/env_rtl" -I"$RT/isa/macros/scalar" -c "$src" -o "$d/rtl.o" 2>"$d/rtl_cc.log" || \
     ! "$LLD" -T "$OUT/env_rtl/link.lds" --gc-sections "$OUT/env_rtl/start.o" "$d/rtl.o" -o "$d/rtl.elf" 2>"$d/rtl_ld.log" || \
     ! "$OBJCOPY" -O binary "$d/rtl.elf" "$d/rtl.bin" 2>"$d/rtl_oc.log"; then
    echo "BUILD_FAIL $t (rtl)"
    return
  fi

  local eb_env=""
  case "$t" in *-sbreak) eb_env="1" ;; esac
  local cov_arg=""
  [ "$SAVE_COV" = 1 ] && cov_arg="$OUT/logs/$t.cov.dat"

  local rtl_rc=0
  local rtl_mode="rtl_fm"
  if [ -n "$eb_env" ]; then
    # librefcpu treats bare `ebreak` as simulation exit rather than CAUSE_BREAKPOINT;
    # verify sbreak tests with RTL self-checking trap handler + SVA + SOC_TB_EBREAK_TRAP=1 + Native Spike.
    rtl_mode="rtl_sva(ebreak_trap)"
    env -u SOC_TB_FM -u SOC_TB_FM_STRICT SOC_TB_EBREAK_TRAP=1 ${cov_arg:+SOC_TB_COV_OUT="$cov_arg"} \
      perl -e 'alarm 180; exec @ARGV' "$TB" "$d/rtl.bin" "$MAX_CYCLES" > "$OUT/logs/$t.rtl.log" 2>&1 || rtl_rc=$?
  else
    env SOC_TB_FM=1 SOC_TB_FM_STRICT=1 ${cov_arg:+SOC_TB_COV_OUT="$cov_arg"} \
      perl -e 'alarm 180; exec @ARGV' "$TB" "$d/rtl.bin" "$MAX_CYCLES" > "$OUT/logs/$t.rtl.log" 2>&1 || rtl_rc=$?
  fi
  local l fm sva cyc rtl_ok=0
  l=$(grep -a "sim-time" "$OUT/logs/$t.rtl.log" | head -1)
  fm=$(grep -acE "^\[FM\].*(rtl=|rejects|\*\* MISMATCH)" "$OUT/logs/$t.rtl.log" || true)
  sva=$(grep -acE "%Error|Assertion failed|\[SVA_" "$OUT/logs/$t.rtl.log" || true)
  cyc=$(echo "$l" | sed -n 's/.*= \([0-9]*\), committed= \([0-9]*\).*/\1 \2/p')
  if [ "$rtl_rc" = 0 ] && [ -n "$cyc" ] && [ "$fm" = 0 ] && [ "$sva" = 0 ] && ! echo "$l" | grep -q "NO EBREAK"; then
    rtl_ok=1
  fi

  # 2) Build & run native Spike HTIF ELF (when enabled)
  local spk_st="SKIP"
  local spk_ok=1
  if [ "$SPIKE" != "none" ]; then
    if ! "$RV_CC" $CT -ffreestanding -nostdlib -I"$OUT/env_spike" -I"$RT/isa/macros/scalar" -c "$src" -o "$d/spk.o" 2>"$d/spk_cc.log" || \
       ! "$LLD" -T "$OUT/env_spike/link.lds" --gc-sections "$OUT/env_spike/start.o" "$d/spk.o" -o "$d/spk.elf" 2>"$d/spk_ld.log"; then
      spk_st="BUILD_FAIL"; spk_ok=0
    else
      local spk_rc=0
      perl -e 'alarm 60; exec @ARGV' "$SPIKE" --dtb="$OUT/env_spike/spike_rv64.dtb" --isa="$SPIKE_ISA" --priv=msu "$d/spk.elf" > "$OUT/logs/$t.spike.log" 2>&1 || spk_rc=$?
      if [ "$spk_rc" = 0 ]; then
        spk_st="PASS"; spk_ok=1
      else
        spk_st="FAIL(rc=$spk_rc)"; spk_ok=0
      fi
    fi
  fi

  if [ "$rtl_ok" = 1 ] && [ "$spk_ok" = 1 ]; then
    echo "PASS $t ${rtl_mode}=PASS spike=$spk_st cyc_cmt=($cyc)"
  else
    echo "FAIL $t ${rtl_mode}=$([ $rtl_ok = 1 ] && echo PASS || echo "FAIL(rc=$rtl_rc,fm=$fm,sva=$sva)") spike=$spk_st $l"
  fi
}
export -f run_one
export RV_CC LLD OBJCOPY CT OUT RT TB MAX_CYCLES SPIKE SPIKE_ISA SAVE_COV

TOTAL=$(wc -l < "$LIST" | tr -d ' ')
if [ "$TOTAL" -eq 0 ]; then
  echo "ERROR: act_gate: no tests collected for SUITES='$SUITES'" >&2
  exit 1
fi
xargs_rc=0
xargs -P "$JOBS" -L1 bash -c 'run_one "$0" "$1" "$2"' < "$LIST" | sort > "$OUT/summary.txt" || xargs_rc=$?

PASS_N=$(grep -c '^PASS ' "$OUT/summary.txt" || true)
FAIL_N=$(grep -c '^FAIL ' "$OUT/summary.txt" || true)
SKIP_N=$(grep -c '^SKIP ' "$OUT/summary.txt" || true)
BFAIL_N=$(grep -c '^BUILD_FAIL ' "$OUT/summary.txt" || true)
GOT_N=$(( PASS_N + FAIL_N + SKIP_N + BFAIL_N ))

# Emit per-suite breakdown and exclusion list
{
  echo "# Official riscv-tests / ACT 3-Way Compliance Summary (FM <-> Spike <-> RTL)"
  echo "- Spike: \`$SPIKE\` (\`--isa=$SPIKE_ISA --priv=msu\`)"
  echo "- Totals: **PASS $PASS_N**, **FAIL $FAIL_N**, **SKIP $SKIP_N**, **BUILD_FAIL $BFAIL_N**"
  echo ""
  echo "| Suite | PASS | FAIL | SKIP |"
  echo "|---|---:|---:|---:|"
  for suite in $SUITES; do
    p=$(grep -c "^PASS ${suite}-" "$OUT/summary.txt" || true)
    f=$(grep -cE "^(FAIL|BUILD_FAIL) ${suite}-" "$OUT/summary.txt" || true)
    s=$(grep -c "^SKIP ${suite}-" "$OUT/summary.txt" || true)
    echo "| \`$suite\` | $p | $f | $s |"
  done
  echo ""
  echo "## Platform Exclusion & Special-Mode Notes"
  echo "- \`rv64mi-sbreak\`, \`rv64si-sbreak\`: run with \`SOC_TB_EBREAK_TRAP=1\` + SVA + official self-checking \`mtvec/stvec\` handler + Native Spike (lockstep \`librefcpu\` disabled for these 2 tests only because \`librefcpu\` intercepts bare \`ebreak\` as simulation halt rather than \`CAUSE_BREAKPOINT\`)."
  grep '^SKIP ' "$OUT/summary.txt" | sed 's/^SKIP /- /' || true
} > "$OUT/report.md"

echo "== ACT / riscv-tests 3-way ($(basename "$OUT")): PASS $PASS_N  FAIL $FAIL_N  SKIP $SKIP_N  BUILD_FAIL $BFAIL_N  TOTAL $TOTAL (spike=$SPIKE) =="
grep -v '^PASS ' "$OUT/summary.txt" || true
COMPLETE_OK=1
if [ "$GOT_N" -ne "$TOTAL" ]; then
  echo "ERROR: act_gate completeness mismatch: PASS($PASS_N)+FAIL($FAIL_N)+SKIP($SKIP_N)+BUILD_FAIL($BFAIL_N)=$GOT_N != TOTAL($TOTAL)" >&2
  COMPLETE_OK=0
fi
if [ "$xargs_rc" -ne 0 ]; then
  echo "ERROR: act_gate xargs failed (rc=$xargs_rc)" >&2
fi
[ "$xargs_rc" -eq 0 ] && [ "$COMPLETE_OK" -eq 1 ] && [ "$FAIL_N" = 0 ] && [ "$BFAIL_N" = 0 ] && [ "$PASS_N" -gt 0 ]
