#!/usr/bin/env bash
# Standalone golden-model equivalence + fault injection test for pipelined l2_bop & S4c PMP l2_bingo.
# Runs BOTH normal (--assert --x-initial unique) and -DSYNTHESIS (--x-initial unique) builds for >= 150k cycles,
# plus 3 genuine RTL fault injections (1 BOP + 2 PMP) proving mismatches are caught immediately.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
NCYC="${1:-150000}"
TM_ROOT="${TRACE_MODEL_ROOT:-$ROOT/../trace-model}"
TM_INC="${TRACE_MODEL_INC:-$TM_ROOT/MemSubSystem/include}"
TM_CFLAGS="-O2 -std=c++20 -I$TM_INC -I$TM_ROOT/include -I$TM_ROOT/back-end/include -I$TM_ROOT/front-end/include"
[ -f "$TM_INC/BopHw.h" ] || { echo "ERROR: BopHw.h not found under $TM_INC (pass TRACE_MODEL_ROOT=<path>)" >&2; exit 1; }
[ -f "$TM_INC/PmpHw.h" ] || { echo "ERROR: PmpHw.h not found under $TM_INC (pass TRACE_MODEL_ROOT=<path>)" >&2; exit 1; }

BUILD="${BUILD_DIR:-/tmp/l2_pf_pipe_eq_$$}"
trap 'rm -rf "$BUILD"' EXIT
mkdir -p "$BUILD"

BOP_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_bop.sv"
)
PMP_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_bingo.sv"
)

run_bop() {
  local mode="$1"; shift
  local obj="$BUILD/bop_$mode"
  verilator --cc --exe --build -j 4 -O2 --x-assign unique --x-initial unique \
    --top-module l2_bop -Mdir "$obj" -Wno-DECLFILENAME \
    -CFLAGS "$TM_CFLAGS" \
    "$@" "$DIR/tb_bop_eq.cpp" >/dev/null
  "$obj/Vl2_bop" "$NCYC"
}

run_pmp() {
  local mode="$1"; shift
  local obj="$BUILD/pmp_$mode"
  verilator --cc --exe --build -j 4 -O2 --x-assign unique --x-initial unique \
    --top-module l2_bingo -Mdir "$obj" -Wno-DECLFILENAME \
    -CFLAGS "$TM_CFLAGS" \
    "$@" "$DIR/tb_bingo_eq.cpp" >/dev/null
  "$obj/Vl2_bingo" "$NCYC"
}

echo "=== [1/4] l2_bop normal (--assert --x-initial unique, $NCYC cyc) ==="
run_bop sim --assert "${BOP_SRCS[@]}"

echo "=== [2/4] l2_bop -DSYNTHESIS (--x-initial unique, $NCYC cyc) ==="
run_bop synth -DSYNTHESIS "${BOP_SRCS[@]}"

echo "=== [3/4] l2_bingo (PMP-6.75K-Tagged) normal (--assert --x-initial unique, $NCYC cyc) ==="
run_pmp sim --assert "${PMP_SRCS[@]}"

echo "=== [4/4] l2_bingo (PMP-6.75K-Tagged) -DSYNTHESIS (--x-initial unique, $NCYC cyc) ==="
run_pmp synth -DSYNTHESIS "${PMP_SRCS[@]}"

echo "=== [FAULT INJECT 1] l2_bop: break off_sum[6] page check ==="
sed 's/!off_sum\[6\]/1'\''b1/' "$ROOT/rtl/memsys/l2_cache/l2_bop.sv" > "$BUILD/l2_bop_bug.sv"
set +e
run_bop fi --assert \
  "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv" \
  "$BUILD/l2_bop_bug.sv"
rc_bop_fi=$?
set -e
if [ "$rc_bop_fi" -eq 0 ]; then
  echo "ERROR: l2_bop fault injection was NOT caught!" >&2
  exit 1
fi
echo "OK: l2_bop fault injection caught (rc=$rc_bop_fi)"

echo "=== [FAULT INJECT 2] l2_bingo (PMP): break pout_base_q (+1 -> +2) ==="
sed 's/pout_base_q     <= pred_cur_off_q + 6'\''d1;/pout_base_q     <= pred_cur_off_q + 6'\''d2;/' \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv" > "$BUILD/l2_pmp_bug1.sv"
set +e
run_pmp fi1 --assert \
  "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
  "$ROOT/rtl/common/ttg_util_pkg.sv" \
  "$ROOT/rtl/common/ttg_first_set.sv" \
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
  "$ROOT/rtl/common/ttg_onehot_mux.sv" \
  "$ROOT/rtl/common/ttg_popcount.sv" \
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" \
  "$BUILD/l2_pmp_bug1.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo.sv"
rc_pmp_fi1=$?
set -e
if [ "$rc_pmp_fi1" -eq 0 ]; then
  echo "ERROR: l2_bingo PMP fault injection 1 was NOT caught!" >&2
  exit 1
fi
echo "OK: l2_bingo PMP fault injection 1 caught (rc=$rc_pmp_fi1)"

echo "=== [FAULT INJECT 3] l2_bingo (PMP): break PPT halving on saturation (opt_halve / ppt_halve -> 0) ==="
sed 's/ppt_halve    = (cmt_p_eq\[0\] && w0_halve) || (cmt_p_eq\[1\] && w1_halve);/ppt_halve    = 1'\''b0;/' \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv" > "$BUILD/l2_pmp_bug2.sv"
set +e
run_pmp fi2 --assert \
  "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
  "$ROOT/rtl/common/ttg_util_pkg.sv" \
  "$ROOT/rtl/common/ttg_first_set.sv" \
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
  "$ROOT/rtl/common/ttg_onehot_mux.sv" \
  "$ROOT/rtl/common/ttg_popcount.sv" \
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" \
  "$BUILD/l2_pmp_bug2.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo.sv"
rc_pmp_fi2=$?
set -e
if [ "$rc_pmp_fi2" -eq 0 ]; then
  echo "ERROR: l2_bingo PMP fault injection 2 was NOT caught!" >&2
  exit 1
fi
echo "OK: l2_bingo PMP fault injection 2 caught (rc=$rc_pmp_fi2)"

echo "=== [FAULT INJECT 4] l2_bingo (PMP): inject 1RW conflict (opt_rd_en & opt_wr_en) -> SVA catch ==="
sed 's/opt_wr_en            = 1'\''b1;/opt_wr_en = 1'\''b1; opt_rd_en = 1'\''b1;/' \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv" > "$BUILD/l2_pmp_bug3.sv"
set +e
run_pmp fi3 --assert \
  "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
  "$ROOT/rtl/common/ttg_util_pkg.sv" \
  "$ROOT/rtl/common/ttg_first_set.sv" \
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
  "$ROOT/rtl/common/ttg_onehot_mux.sv" \
  "$ROOT/rtl/common/ttg_popcount.sv" \
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
  "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" \
  "$BUILD/l2_pmp_bug3.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo.sv"
rc_pmp_fi3=$?
set -e
if [ "$rc_pmp_fi3" -eq 0 ]; then
  echo "ERROR: l2_bingo PMP 1RW SVA fault injection 3 was NOT caught!" >&2
  exit 1
fi
echo "OK: l2_bingo PMP 1RW SVA fault injection 3 caught (rc=$rc_pmp_fi3)"

echo "ALL l2_pf_pipe_eq TESTS & 4 FAULT INJECTIONS PASSED!"
