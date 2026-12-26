#!/usr/bin/env bash
# Standalone equivalence + fault-injection suite for EXP-118 (bk54 + win64_wbp) + EXP-122 (AAT-Lite).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_bpu_118_122_eq}
JOBS=${JOBS:-4}

SV_LIST=$(python3 "$ROOT/scripts/list_sv_files.py" "$ROOT")

run_tb() {
  local mode=$1 fault=$2
  local dir="$OUT/tb_118_122_${mode}_f${fault}"
  rm -rf "$dir" && mkdir -p "$dir"
  local flags=(-Wno-fatal -Wno-lint -Wno-style --binary -O2 -CFLAGS "-O2" -j "$JOBS" --top-module tb_bpu_118_122 "-GFAULT_INJ=${fault}")
  [ "$mode" = "synth" ] && flags+=(-DSYNTHESIS)
  verilator "${flags[@]}" -Mdir "$dir/obj" \
    $SV_LIST "$ROOT/tests/bpu_118_122_eq/tb_bpu_118_122.sv" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 1; }
  if [ "$fault" != "0" ]; then
    if "$dir/obj/Vtb_bpu_118_122" > "$dir/run.log" 2>&1; then
      echo "ERROR: tb_bpu_118_122 ($mode) FAULT_INJ=$fault unexpectedly PASSED!"
      cat "$dir/run.log"
      return 1
    else
      echo "[tb_bpu_118_122/$mode/FAULT_INJ=$fault] CAUGHT as expected: $(grep -m1 FAIL "$dir/run.log" || tail -1 "$dir/run.log")"
    fi
  else
    echo "[tb_bpu_118_122/$mode]"
    "$dir/obj/Vtb_bpu_118_122"
  fi
}

run_tb sim   0
run_tb synth 0
for fi in 1 2 3 4 5; do
  run_tb sim "$fi"
done
echo "ALL bpu_118_122_eq TESTS PASSED"
