#!/usr/bin/env bash
# Wave 9 A9 ren_arch_cnt verification:
#   1) 100k-cycle randomized eq (sim + -DSYNTHESIS + xinit + fault_inj) checking BOTH free[0..7] & cnt_q[1..255]
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
OUT="${1:-$ROOT/build/w9_ren_a9_eq}"
NCYC="${NCYC:-100000}"
mkdir -p "$OUT"

SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/ren/ren_pkg.sv"
  "$ROOT/rtl/backend/ren/ren_arch_cnt.sv"
  "$DIR/eq_top.sv"
)

echo "[1/4] w9_ren_a9_eq (sim + SVA, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_sim" -GNCYC="$NCYC" "${SRCS[@]}"
"$OUT/obj_sim/Veq_top"

echo "[2/4] w9_ren_a9_eq (-DSYNTHESIS, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert -DSYNTHESIS -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_synth" -GNCYC="$NCYC" "${SRCS[@]}"
"$OUT/obj_synth/Veq_top"

echo "[3/4] w9_ren_a9_eq (--x-initial unique, NCYC=$NCYC)..."
verilator --binary --sv --timing --assert --x-initial unique -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_xinit" -GNCYC="$NCYC" "${SRCS[@]}"
"$OUT/obj_xinit/Veq_top"

echo "[4/4] w9_ren_a9_eq fault-injection (must fail)..."
verilator --binary --sv --timing --assert -Wno-fatal -j 4 \
  --top-module eq_top --Mdir "$OUT/obj_fi" -GNCYC=5000 -GFAULT_INJ=1 "${SRCS[@]}"
if "$OUT/obj_fi/Veq_top" > "$OUT/fi.log" 2>&1; then
  echo "FAIL: FAULT_INJ did not trigger!" >&2
  exit 1
fi
grep -q "FAULT_INJ CAUGHT" "$OUT/fi.log"
echo "ALL w9_ren_a9_eq CHECKS PASSED (4/4)!"
