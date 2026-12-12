#!/usr/bin/env bash
# Equivalence test of rtl/backend/tlb_mmu/ (sim, SYNTHESIS, and x-initial unique modes).
#   usage: run.sh [nvec=200000]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_tlb_mmu_eq}
NVEC=${1:-200000}
JOBS=${JOBS:-4}

SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_pkg.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_store.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_early.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_lookup.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_lane.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_core.sv"
  "$ROOT/tests/tlb_mmu_eq/eq_top.sv"
)

for mode in sim synth xinit; do
  rm -rf "$OUT/$mode"
  mkdir -p "$OUT/$mode"
  EXTRA=(--assert)
  case "$mode" in
    sim)   EXTRA+=(--x-assign 0 --x-initial 0) ;;
    synth) EXTRA+=(-DSYNTHESIS --x-assign 0 --x-initial 0) ;;
    xinit) EXTRA+=(--x-assign unique --x-initial unique) ;;
  esac
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module eq_top -GNVEC="$NVEC" -Mdir "$OUT/$mode/obj" \
    "${SRCS[@]}" \
    > "$OUT/$mode/build.log" 2>&1 || { tail -40 "$OUT/$mode/build.log"; exit 1; }
  echo "[$mode]"
  "$OUT/$mode/obj/Veq_top"
done
