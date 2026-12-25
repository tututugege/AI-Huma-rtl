#!/usr/bin/env bash
# Verilator RTL validation of SMT-synthesized adversarial corner vectors + derived SVA monitors
# on ACTUAL production RTL modules (Rename/FreeList/RAT/Dep/Elim/ArchCnt + LSU CAM/WCB/STQ/LR-SC).
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$DIR/../../.." && pwd)
OUT=${OUT:-$ROOT/build/test_formal_pilot_rtl}
JOBS=${JOBS:-4}

# Ensure Verilator 5.052 on dev-host
if [ -x "$HOME/rv64spec/verilator_src/bin/verilator" ]; then
  export PATH="$HOME/rv64spec/verilator_src/bin:$PATH"
fi

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/ren/ren_pkg.sv"
  "$ROOT/rtl/backend/lsu/lp_pkg.sv"
)
PRIMS=(
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
)

run_tb() {
  local name="$1"; shift
  local top="$1"; shift
  local dir="$OUT/$name"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --assert --x-initial unique \
    --top-module "$top" --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-VARHIDDEN -Wno-DECLFILENAME \
    "${PKGS[@]}" "${PRIMS[@]}" "$@" \
    > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; exit 1; }
  "$dir/V$top"
}

echo "=== [1/2] Pilot 1 Rename/FreeList/RAT/Dep/Elim/ArchCnt RTL + SVA Validation ==="
run_tb pilot1_ren tb_pilot1_rename_rtl \
  "$ROOT/rtl/backend/ren/ren_rank.sv" \
  "$ROOT/rtl/backend/ren/ren_last_write.sv" \
  "$ROOT/rtl/backend/ren/ren_elim_sel.sv" \
  "$ROOT/rtl/backend/ren/ren_alloc_sel.sv" \
  "$ROOT/rtl/backend/ren/ren_arch_cnt.sv" \
  "$ROOT/rtl/backend/ren/ren_free_list.sv" \
  "$ROOT/rtl/backend/ren/ren_rat.sv" \
  "$ROOT/rtl/backend/ren/ren_dep_check.sv" \
  "$DIR/sva_formal_pilot.sv" \
  "$DIR/tb_pilot1_rename_rtl.sv"

echo "=== [2/2] Pilot 2 LSU CAM/WCB/STQ/LR-SC RTL + SVA Validation ==="
run_tb pilot2_lsu tb_pilot2_lsu_rtl \
  "$ROOT/rtl/backend/lsu/lp_cam.sv" \
  "$ROOT/rtl/backend/lsu/lp_wcb.sv" \
  "$ROOT/rtl/backend/lsu/lp_stq_ent.sv" \
  "$ROOT/rtl/backend/lsu/lsu_lrsc.sv" \
  "$ROOT/rtl/backend/lsu/lp_rsv.sv" \
  "$DIR/sva_formal_pilot.sv" \
  "$DIR/tb_pilot2_lsu_rtl.sv"
