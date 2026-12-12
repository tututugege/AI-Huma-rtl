#!/usr/bin/env bash
# Side-by-side random equivalence test of rtl/backend/rob against golden 8bd7caf rob_ref.sv.
# Runs normal sim, -DSYNTHESIS, and --x-initial unique.
#   usage: run.sh [cycles=50000]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_rob_0cyc_eq}
NCYC="${1:-50000}"
JOBS="${JOBS:-4}"

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_pkg.sv"
  "$ROOT/rtl/backend/ftq_ibuf/ftq_ibuf_pkg.sv"
  "$ROOT/rtl/backend/rob/pkg/rob_pkg.sv"
)
PRIMS=(
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/sram/ttg_sram_1r1w.sv"
)
DUT=(
  "$ROOT/rtl/backend/rob/rob_wb_decode.sv"
  "$ROOT/rtl/backend/rob/rob_entry.sv"
  "$ROOT/rtl/backend/rob/rob_bank.sv"
  "$ROOT/rtl/backend/rob/rob_trap_ctrl.sv"
  "$ROOT/rtl/backend/rob/rob_core.sv"
  "$ROOT/rtl/backend/rob/rob.sv"
)

run_mode() {
  local tag=$1; shift
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  echo "=== rob_0cyc_eq [$tag] (NCYC=$NCYC, JOBS=$JOBS) ==="
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style --assert \
    --top-module eq_top -GNCYC="$NCYC" "$@" -Mdir "$dir/obj" -I"$ROOT/rtl/common" \
    "${PKGS[@]}" "${PRIMS[@]}" "${DUT[@]}" \
    "$ROOT/tests/rob_0cyc_eq/rob_ref.sv" "$ROOT/tests/rob_0cyc_eq/eq_top.sv" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; exit 1; }
  "$dir/obj/Veq_top"
}

run_mode sim
run_mode synth -DSYNTHESIS
run_mode xinit --x-initial unique --x-assign unique
