#!/usr/bin/env bash
# Cycle-by-cycle equivalence test of rtl/memsys/l2_cache/l2_bank.sv vs baseline main (8bd7caf).
# Runs both sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique).
#   usage: run.sh [cycles=50000]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-/tmp/test_l2bank_0cyc_eq_$$}
NCYC=${1:-50000}
MODES=${2:-"sim synth"}
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
[ "$JOBS" -gt 16 ] && JOBS=16
trap 'rm -rf "$OUT"' EXIT

for mode in $MODES; do
  rm -rf "$OUT/$mode"
  mkdir -p "$OUT/$mode"
  EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then
    EXTRA+=(--assert)
  else
    EXTRA+=(-DSYNTHESIS)
  fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module eq_top -GNCYC="$NCYC" -Mdir "$OUT/$mode/obj" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
    "$ROOT/tests/l2bank_0cyc_eq/l2_bank_ref.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bank.sv" \
    "$ROOT/tests/l2bank_0cyc_eq/eq_top.sv" \
    > "$OUT/$mode/build.log" 2>&1 || { tail -40 "$OUT/$mode/build.log"; exit 1; }
  echo "[$mode]"
  "$OUT/$mode/obj/Veq_top"
done
