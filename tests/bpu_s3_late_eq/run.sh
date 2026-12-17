#!/usr/bin/env bash
# Randomized + directed equivalence & fault-injection suite for Unified S3 Late-Override BPU:
#   - 100,000 cycles in sim (--assert --x-initial unique)
#   - 100,000 cycles in -DSYNTHESIS
#   - 4 fault injections (FAULT_INJ=1..4) covering SC, BackTAGE, LoopPredHw, and 1024b HistVec (all verified caught rc=1)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_bpu_s3_late_eq}
NCYC=${1:-100000}
JOBS=${JOBS:-4}

SV_LIST=$(python3 "$ROOT/scripts/list_sv_files.py" "$ROOT")

run_tb() {
  local mode=$1 fault=$2 cyc=$3
  local dir="$OUT/${mode}_f${fault}"
  rm -rf "$dir" && mkdir -p "$dir"
  local flags=(-Wno-fatal -Wno-lint -Wno-style --binary --assert --x-initial unique -j "$JOBS" \
               --top-module tb_bpu_s3_late "-GNCYC=${cyc}" "-GFAULT_INJ=${fault}")
  [ "$mode" = "synth" ] && flags+=(-DSYNTHESIS)
  verilator "${flags[@]}" -Mdir "$dir/obj" \
    $SV_LIST "$ROOT/tests/bpu_s3_late_eq/tb_bpu_s3_late.sv" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 1; }
  if [ "$fault" != "0" ]; then
    if "$dir/obj/Vtb_bpu_s3_late" > "$dir/run.log" 2>&1; then
      echo "ERROR: tb_bpu_s3_late ($mode) FAULT_INJ=${fault} unexpectedly PASSED!"
      cat "$dir/run.log"
      return 1
    else
      echo "[tb_bpu_s3_late/${mode}/FAULT_INJ=${fault}] CAUGHT (rc=1): $(grep -m1 FAIL "$dir/run.log" || tail -1 "$dir/run.log")"
    fi
  else
    echo "[tb_bpu_s3_late/${mode}]"
    "$dir/obj/Vtb_bpu_s3_late"
  fi
}

run_tb sim   0 "$NCYC"
run_tb synth 0 "$NCYC"
run_tb sim   1 2000
run_tb sim   2 2000
run_tb sim   3 2000
run_tb sim   4 2000
echo "ALL bpu_s3_late_eq TESTS PASSED (NCYC=$NCYC, 4/4 fault injections caught)"
