#!/usr/bin/env bash
# Wave 9 A6 ROB dual-sidecar verification:
#   1) Exhaustive 163,840-encoding + 512 live FPU core check of rob_is_fp_word_{static_illegal,dyn_rm}
#   2) 50,000-cycle randomized ROB equivalence (sim + -DSYNTHESIS + xinit + fault_inj)
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
OUT="${1:-$ROOT/build/w9_rob_a6_eq}"
NCYC="${NCYC:-50000}"
mkdir -p "$OUT"

COMMON_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/backend/ftq_ibuf/ftq_ibuf_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_pkg.sv"
  "$ROOT/rtl/common/fp_pkg.sv"
  "$ROOT/rtl/backend/rob/pkg/rob_pkg.sv"
)

FPU_SRCS=(
  "$ROOT/rtl/backend/csr/csr_pkg.sv"
  "$ROOT/rtl/backend/exu_fu/fp_arith_pkg.sv"
  "$ROOT/rtl/backend/idu/idu_ctrl_decode.sv"
  "$ROOT/rtl/backend/idu/idu_imm_gen.sv"
  "$ROOT/rtl/backend/exu_fu/fp_fma_core.sv"
  "$ROOT/rtl/backend/exu_fu/fp_misc_core.sv"
  "$ROOT/rtl/backend/exu_fu/fp_fcvt_core.sv"
  "$ROOT/rtl/backend/exu_fu/fp_i2f_core.sv"
  "$ROOT/rtl/backend/exu_fu/fp_div_core.sv"
)

ROB_SRCS=(
  "$ROOT/rtl/backend/rob/rob_wb_decode.sv"
  "$ROOT/rtl/backend/rob/rob_entry.sv"
  "$ROOT/rtl/backend/rob/rob_bank.sv"
  "$ROOT/rtl/backend/rob/rob_trap_ctrl.sv"
  "$ROOT/rtl/backend/rob/rob_core.sv"
  "$ROOT/rtl/backend/rob/rob.sv"
)

echo "[1/5] Exhaustive FP illegal classifier check vs idu_ctrl_decode + 5 FPU cores..."
verilator --binary --sv --timing -Wno-fatal -j 4 \
  --top-module fp_exhaustive_tb --Mdir "$OUT/obj_fp" \
  "${COMMON_SRCS[@]}" "${FPU_SRCS[@]}" "$DIR/fp_exhaustive_tb.sv"
"$OUT/obj_fp/Vfp_exhaustive_tb"

echo "[2/5] ROB A6 randomized eq (sim + SVA shadow, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_sim" -GNCYC="$NCYC" \
  "${COMMON_SRCS[@]}" "${ROB_SRCS[@]}" "$DIR/eq_top.sv"
"$OUT/obj_sim/Veq_top"

echo "[3/5] ROB A6 randomized eq (-DSYNTHESIS, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert -DSYNTHESIS -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_synth" -GNCYC="$NCYC" \
  "${COMMON_SRCS[@]}" "${ROB_SRCS[@]}" "$DIR/eq_top.sv"
"$OUT/obj_synth/Veq_top"

echo "[4/5] ROB A6 randomized eq (--x-initial unique, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert --x-initial unique -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_xinit" -GNCYC="$NCYC" \
  "${COMMON_SRCS[@]}" "${ROB_SRCS[@]}" "$DIR/eq_top.sv"
"$OUT/obj_xinit/Veq_top"

echo "[5/5] ROB A6 fault-injection check (must fail)..."
verilator --binary --sv --timing --assert -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_fi" -GNCYC=5000 -GFAULT_INJ=1 \
  "${COMMON_SRCS[@]}" "${ROB_SRCS[@]}" "$DIR/eq_top.sv"
if "$OUT/obj_fi/Veq_top" > "$OUT/fi.log" 2>&1; then
  echo "FAIL: FAULT_INJ did not trigger!" >&2
  exit 1
fi
grep -q "FAULT_INJ CAUGHT" "$OUT/fi.log"
echo "ALL w9_rob_a6_eq CHECKS PASSED (5/5)!"
