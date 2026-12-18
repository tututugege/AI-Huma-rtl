#!/usr/bin/env bash
# Directed + randomized equivalence & boundary suite for standalone BTB-X (Compact 2-Slot uFTB):
#   tb_btbx (sim + SYNTHESIS + FAULT_INJ=1 + mutation FI c0_nobyp proof)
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
  if [ "$fault" != "0" ]; then
    if "$dir/obj/Vtb_btbx" > "$dir/run.log" 2>&1; then
      echo "ERROR: tb_btbx ($mode) FAULT_INJ=$fault unexpectedly PASSED!"
      cat "$dir/run.log"
      return 1
    else
      echo "[tb_btbx/$mode/FAULT_INJ=$fault] CAUGHT as expected: $(grep -m1 FAIL "$dir/run.log" || tail -1 "$dir/run.log")"
    fi
  else
    echo "[tb_btbx/$mode]"
    "$dir/obj/Vtb_btbx"
  fi
}

run_fi_c0_nobyp() {
  local dir="$OUT/tb_btbx_sim_fi_c0_nobyp"
  rm -rf "$dir" && mkdir -p "$dir"
  # Mutate a temp copy of bpu_uftb.sv to inject the exact pre-fix C0-no-W1-bypass bug!
  sed -e 's/c_w1_hw  = w1_fire_q && (w1_set_q == clr_s) && w1_woh_q\[w\];/c_w1_hw  = 1'\''b0;/' \
      -e 's/c_w1_sel = w1_fire_q && (w1_set_q == clr_s) && (w1_way_q == clr_w);/c_w1_sel = 1'\''b0;/' \
      "$ROOT/rtl/frontend/bpu/bpu_uftb.sv" > "$dir/bpu_uftb.sv"
  if cmp -s "$ROOT/rtl/frontend/bpu/bpu_uftb.sv" "$dir/bpu_uftb.sv"; then
    echo "ERROR: mutation FI failed to alter bpu_uftb.sv!"
    return 1
  fi
  local sv_mut
  sv_mut=$(echo "$SV_LIST" | sed "s|$ROOT/rtl/frontend/bpu/bpu_uftb.sv|$dir/bpu_uftb.sv|")
  verilator -Wno-fatal -Wno-lint -Wno-style --binary -j "$JOBS" --top-module tb_btbx -GFAULT_INJ=0 \
    -Mdir "$dir/obj" $sv_mut "$ROOT/tests/bpu_btbx_eq/tb_btbx.sv" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; return 1; }
  if "$dir/obj/Vtb_btbx" > "$dir/run.log" 2>&1; then
    echo "ERROR: tb_btbx (sim) FI_C0_NOBYP unexpectedly PASSED!"
    cat "$dir/run.log"
    return 1
  else
    echo "[tb_btbx/sim/FI_C0_NOBYP] CAUGHT as expected: $(grep -m1 FAIL "$dir/run.log" || tail -1 "$dir/run.log")"
  fi
}

run_tb sim   0
run_tb synth 0
run_tb sim   1
run_fi_c0_nobyp
echo "ALL bpu_btbx_eq TESTS PASSED"
