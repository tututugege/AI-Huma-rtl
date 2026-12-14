#!/usr/bin/env bash
# Directed + randomized equivalence & boundary suite for standalone BTB-X (btbx_8k_u256_opt):
#   tb_btbx (sim + SYNTHESIS + FAULT_INJ proof)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_bpu_btbx_eq}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}

SV_LIST=$(python3 "$ROOT/scripts/list_sv_files.py" "$ROOT")

run_tb() {
  local mode=$1 fault=$2
  local dir="$OUT/tb_btbx_${mode}_f${fault}"
  rm -rf "$dir" && mkdir -p "$dir"
  local flags=(-Wno-fatal -Wno-lint -Wno-style --binary -j "$JOBS" --top-module tb_btbx "-GFAULT_INJ=${fault}")
  [ "$mode" = "synth" ] && flags+=(-DSYNTHESIS)
  verilator "${flags[@]}" -Mdir "$dir/obj" \
    $SV_LIST "$ROOT/tests/bpu_btbx_eq/tb_btbx.sv" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 1; }
  if [ "$fault" = "1" ]; then
    if "$dir/obj/Vtb_btbx" > "$dir/run.log" 2>&1; then
      echo "ERROR: tb_btbx ($mode) FAULT_INJ=1 unexpectedly PASSED!"
      cat "$dir/run.log"
      return 1
    else
      echo "[tb_btbx/$mode/FAULT_INJ=1] CAUGHT as expected: $(grep -m1 FAIL "$dir/run.log" || tail -1 "$dir/run.log")"
    fi
  else
    echo "[tb_btbx/$mode]"
    "$dir/obj/Vtb_btbx"
  fi
}

run_tb sim   0
run_tb synth 0
run_tb sim   1
echo "ALL bpu_btbx_eq TESTS PASSED"
