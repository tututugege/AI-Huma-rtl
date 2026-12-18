#!/usr/bin/env bash
# Standalone golden-model equivalence + fault injection test for Wave 3B pipelined l2_bop & l2_bingo.
# Runs BOTH normal (--assert --x-initial unique) and -DSYNTHESIS (--x-initial unique) builds for >= 120k cycles,
# plus genuine RTL fault injection proving mismatches are caught immediately.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
NCYC="${1:-120000}"
TM_INC="${TRACE_MODEL_INC:-$ROOT/../trace-model/MemSubSystem/include}"
[ -f "$TM_INC/BopHw.h" ] || { echo "ERROR: BopHw.h not found under $TM_INC (pass TRACE_MODEL_INC=<path>)" >&2; exit 1; }

BUILD="${BUILD_DIR:-/tmp/l2_pf_pipe_eq_$$}"
trap 'rm -rf "$BUILD"' EXIT
mkdir -p "$BUILD"

BOP_SRCS=(
  "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv"
  "$ROOT/rtl/memsys/l2_cache/l2_bop.sv"
)
BINGO_SRCS=(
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
    -CFLAGS "-O2 -std=c++17 -I$TM_INC" \
    "$@" "$DIR/tb_bop_eq.cpp" >/dev/null
  "$obj/Vl2_bop" "$NCYC"
}

run_bingo() {
  local mode="$1"; shift
  local obj="$BUILD/bingo_$mode"
  verilator --cc --exe --build -j 4 -O2 --x-assign unique --x-initial unique \
    --top-module l2_bingo -Mdir "$obj" -Wno-DECLFILENAME \
    -CFLAGS "-O2 -std=c++17 -I$TM_INC" \
    "$@" "$DIR/tb_bingo_eq.cpp" >/dev/null
  "$obj/Vl2_bingo" "$NCYC"
}

echo "=== [1/4] l2_bop normal (--assert --x-initial unique, $NCYC cyc) ==="
run_bop sim --assert "${BOP_SRCS[@]}"

echo "=== [2/4] l2_bop -DSYNTHESIS (--x-initial unique, $NCYC cyc) ==="
run_bop synth -DSYNTHESIS "${BOP_SRCS[@]}"

echo "=== [3/4] l2_bingo normal (--assert --x-initial unique, $NCYC cyc) ==="
run_bingo sim --assert "${BINGO_SRCS[@]}"

echo "=== [4/4] l2_bingo -DSYNTHESIS (--x-initial unique, $NCYC cyc) ==="
run_bingo synth -DSYNTHESIS "${BINGO_SRCS[@]}"

echo "=== [FAULT INJECT 1] l2_bop: break off_sum[6] page check ==="
sed 's/!off_sum\[6\]/1'\''b1/' "$ROOT/rtl/memsys/l2_cache/l2_bop.sv" > "$BUILD/l2_bop_bug.sv"
set +e
run_bop fi --assert \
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

echo "=== [FAULT INJECT 2] l2_bingo: break pre-rotation base (+1 -> +2) ==="
sed 's/pout_base     = pout_off_q + 6'\''d1;/pout_base     = pout_off_q + 6'\''d2;/' \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv" > "$BUILD/l2_bingo_pht_bug.sv"
set +e
run_bingo fi --assert \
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
  "$BUILD/l2_bingo_pht_bug.sv" \
  "$ROOT/rtl/memsys/l2_cache/l2_bingo.sv"
rc_bg_fi=$?
set -e
if [ "$rc_bg_fi" -eq 0 ]; then
  echo "ERROR: l2_bingo fault injection was NOT caught!" >&2
  exit 1
fi
echo "OK: l2_bingo fault injection caught (rc=$rc_bg_fi)"
echo "ALL l2_pf_pipe_eq TESTS & FAULT INJECTIONS PASSED!"
