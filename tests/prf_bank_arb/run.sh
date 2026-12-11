#!/usr/bin/env bash
# Equivalence test of rtl/backend/prf/prf_bank_arb.sv (both sim and SYNTHESIS Kogge-Stone ttg_pick_k paths).
#   usage: run.sh [vectors=200000]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_prf_bank_arb}
NVEC=${1:-200000}
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
for mode in sim synth; do
  rm -rf "$OUT/$mode"
  mkdir -p "$OUT/$mode"
  EXTRA=()
  [ "$mode" = "synth" ] && EXTRA+=(-DSYNTHESIS)
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module eq_top -GNVEC="$NVEC" -Mdir "$OUT/$mode/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_pick_k.sv" "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/backend/prf/prf_bank_arb.sv" "$ROOT/tests/prf_bank_arb/eq_top.sv" \
    > "$OUT/$mode/build.log" 2>&1 || { tail -30 "$OUT/$mode/build.log"; exit 1; }
  echo "[$mode]"
  "$OUT/$mode/obj/Veq_top"
done
