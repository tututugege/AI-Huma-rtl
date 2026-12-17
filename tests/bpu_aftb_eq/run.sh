#!/usr/bin/env bash
# Standalone 100k x 2 equivalence + fault-injection suite for Ahead-FTB (bpu_aftb + bpu_eval S0 split-path)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_bpu_aftb_eq}
JOBS=${JOBS:-4}

SV_LIST=$(python3 "$ROOT/scripts/list_sv_files.py" "$ROOT")

run_tb() {
  local mode=$1 fault=$2
  local dir="$OUT/tb_aftb_${mode}_f${fault}"
  rm -rf "$dir" && mkdir -p "$dir"
  local flags=(-Wno-fatal -Wno-lint -Wno-style --binary -j "$JOBS" --top-module tb_aftb "-GFAULT_INJ=${fault}")
  [ "$mode" = "synth" ] && flags+=(-DSYNTHESIS)
  verilator "${flags[@]}" -Mdir "$dir/obj" \
    $SV_LIST "$ROOT/tests/bpu_aftb_eq/tb_aftb.sv" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 1; }
  if [ "$fault" != "0" ]; then
    if "$dir/obj/Vtb_aftb" > "$dir/run.log" 2>&1; then
      echo "ERROR: tb_aftb ($mode) FAULT_INJ=$fault unexpectedly PASSED!"
      cat "$dir/run.log"
      return 1
    else
      echo "[tb_aftb/$mode/FAULT_INJ=$fault] CAUGHT as expected: $(grep -m1 FAIL "$dir/run.log" || tail -1 "$dir/run.log")"
    fi
  else
    echo "[tb_aftb/$mode]"
    "$dir/obj/Vtb_aftb"
  fi
}

run_tb sim   0
run_tb synth 0
run_tb sim   1
run_tb sim   2
echo "ALL bpu_aftb_eq TESTS PASSED"
