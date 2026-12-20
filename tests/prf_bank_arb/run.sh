#!/usr/bin/env bash
# Equivalence test of rtl/backend/prf/prf_bank_arb.sv (sim, -DSYNTHESIS, --x-initial unique, and 3 fault injections).
#   usage: run.sh [vectors=200000]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_prf_bank_arb}
NVEC=${1:-200000}
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
[ "$JOBS" -gt 4 ] && JOBS=4

for mode in sim synth xinit; do
  rm -rf "$OUT/$mode"
  mkdir -p "$OUT/$mode"
  EXTRA=()
  [ "$mode" = "synth" ] && EXTRA+=(-DSYNTHESIS)
  [ "$mode" = "xinit" ] && EXTRA+=(--x-initial unique)
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module eq_top -GNVEC="$NVEC" -Mdir "$OUT/$mode/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_pick_k.sv" "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/backend/prf/prf_bank_arb.sv" "$ROOT/tests/prf_bank_arb/eq_top.sv" \
    > "$OUT/$mode/build.log" 2>&1 || { tail -30 "$OUT/$mode/build.log"; exit 1; }
  echo "[$mode]"
  "$OUT/$mode/obj/Veq_top"
done

for fi in 1 2 3; do
  rm -rf "$OUT/fi$fi"
  mkdir -p "$OUT/fi$fi"
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style -DFAULT_INJ="$fi" \
    --top-module eq_top -GNVEC=1000 -Mdir "$OUT/fi$fi/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_pick_k.sv" "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/backend/prf/prf_bank_arb.sv" "$ROOT/tests/prf_bank_arb/eq_top.sv" \
    > "$OUT/fi$fi/build.log" 2>&1 || { tail -30 "$OUT/fi$fi/build.log"; exit 1; }
  if "$OUT/fi$fi/obj/Veq_top" > "$OUT/fi$fi/run.log" 2>&1; then
    echo "ERROR: FAULT_INJ=$fi was NOT caught!" >&2
    exit 1
  else
    echo "[fi$fi] caught mutation (rc!=0) as expected"
  fi
done
