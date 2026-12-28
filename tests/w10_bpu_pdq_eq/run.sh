#!/usr/bin/env bash
# Wave 10 T4 bpu_pdq verification: directed + 100k-cycle eq (sim + -DSYNTHESIS + xinit + fault_inj)
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
OUT="${1:-$ROOT/build/w10_bpu_pdq_eq}"
NCYC="${NCYC:-100000}"
mkdir -p "$OUT"

SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1r1w.sv"
  "$ROOT/rtl/frontend/bpu/bpu_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_stage_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_pdq.sv"
  "$DIR/eq_top.sv"
)

echo "[1/4] w10_bpu_pdq_eq (sim + SVA, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_sim" -GNCYC="$NCYC" "${SRCS[@]}"
"$OUT/obj_sim/Veq_top"

echo "[2/4] w10_bpu_pdq_eq (-DSYNTHESIS, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert -DSYNTHESIS -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_synth" -GNCYC="$NCYC" "${SRCS[@]}"
"$OUT/obj_synth/Veq_top"

echo "[3/4] w10_bpu_pdq_eq (--x-initial unique, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert --x-initial unique -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_xinit" -GNCYC="$NCYC" "${SRCS[@]}"
"$OUT/obj_xinit/Veq_top"

echo "[4/4] w10_bpu_pdq_eq fault-injection (must fail)..."
verilator --binary --sv --timing --assert -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_fi" -GNCYC=5000 -GFAULT_INJ=1 "${SRCS[@]}"
if "$OUT/obj_fi/Veq_top" > "$OUT/fi.log" 2>&1; then
  echo "FAIL: FAULT_INJ did not trigger!" >&2
  exit 1
fi
grep -q "FAULT_INJ CAUGHT" "$OUT/fi.log"
echo "ALL w10_bpu_pdq_eq CHECKS PASSED (4/4)!"
