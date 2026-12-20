#!/usr/bin/env bash
# Directed regression test for Wave 4E DTLB multi-slot fault_pending livelock fixes.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_tlb_mmu_dtlb_livelock}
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
  "$ROOT/tests/tlb_mmu_dtlb_livelock/tb.sv"
)

rm -rf "$OUT"
mkdir -p "$OUT"
verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style --assert --x-assign unique --x-initial unique \
  --top-module tb -Mdir "$OUT/obj" "${SRCS[@]}" \
  > "$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }
"$OUT/obj/Vtb"
