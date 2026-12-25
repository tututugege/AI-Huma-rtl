#!/usr/bin/env bash
# Wave 8 W8-B (bpu) Equivalence & Fault-Injection Verification Suite:
#   - 50,000 cycles in sim (--assert --x-initial unique)
#   - 50,000 cycles in -DSYNTHESIS
#   - 4 fault injections (FAULT_INJ=1..4: C2a rf_head, C2c s3_can_skip_mask, C2b bpu_spec u_q1, #100 bpu_sc_hist)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_w8b_bpu_eq}
NCYC=${1:-50000}
JOBS=${JOBS:-4}

SV_LIST=$(python3 "$ROOT/scripts/list_sv_files.py" "$ROOT")

run_tb() {
  local mode=$1 fault=$2 cyc=$3
  local dir="$OUT/${mode}_f${fault}"
  rm -rf "$dir" && mkdir -p "$dir"
  local flags=(-Wno-fatal -Wno-lint -Wno-style --binary --assert --x-initial unique -j "$JOBS" \
               --top-module tb_w8b_bpu_eq "-GNCYC=${cyc}" "-GFAULT_INJ=${fault}")
  [ "$mode" = "synth" ] && flags+=(-DSYNTHESIS)
  verilator "${flags[@]}" -Mdir "$dir/obj" \
    $SV_LIST "$ROOT/tests/w8b_bpu_eq/tb_w8b_bpu_eq.sv" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 1; }
  if [ "$fault" != "0" ]; then
    if "$dir/obj/Vtb_w8b_bpu_eq" > "$dir/run.log" 2>&1; then
      echo "ERROR: tb_w8b_bpu_eq ($mode) FAULT_INJ=${fault} unexpectedly PASSED!"
      cat "$dir/run.log"
      return 1
    else
      echo "[tb_w8b_bpu_eq/${mode}/FAULT_INJ=${fault}] CAUGHT (rc=1): $(grep -m1 FAIL "$dir/run.log" || tail -1 "$dir/run.log")"
    fi
  else
    echo "[tb_w8b_bpu_eq/${mode}]"
    "$dir/obj/Vtb_w8b_bpu_eq"
  fi
}

run_tb sim   0 "$NCYC"
run_tb synth 0 "$NCYC"
run_tb sim   1 2000
run_tb sim   2 2000
run_tb sim   3 2000
run_tb sim   4 2000
echo "ALL w8b_bpu_eq TESTS PASSED (NCYC=$NCYC, 4/4 fault injections caught)"
