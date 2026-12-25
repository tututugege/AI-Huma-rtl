#!/usr/bin/env bash
# Wave 8 W8-C equivalence + fault-injection test:
#   - C3a/C3b: lp_rawq + lp_ms vs 08793d7 ref
#   - C3c/C3e: lp_ptr + lp_wk vs 08793d7 ref
#   - C5b:     lp_wb vs 08793d7 ref
#   - C3d:     tlb_mmu resp_pa_ovf + lp_ldq_ent + lp_stq_ent
# Usage: bash tests/w8c_lsu_eq/run.sh [--fault-inject] [NVEC]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-/tmp/test_w8c_lsu_eq_$$}
NVEC=50000
JOBS=${JOBS:-4}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done
trap 'rm -rf "$OUT"' EXIT

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_pkg.sv"
  "$ROOT/rtl/backend/lsu/lp_pkg.sv"
)
PRIMS=(
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/ttg_pick_k.sv"
  "$ROOT/rtl/backend/lsu/lp_pickn.sv"
  "$ROOT/rtl/backend/lsu/lp_mdp.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_store.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_early.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_lookup.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_lane.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_core.sv"
  "$ROOT/rtl/backend/tlb_mmu/tlb_mmu.sv"
)
REFS=(
  "$ROOT/tests/w8c_lsu_eq/ref/ref_lp_rawq.sv"
  "$ROOT/tests/w8c_lsu_eq/ref/ref_lp_ms.sv"
  "$ROOT/tests/w8c_lsu_eq/ref/ref_lp_ptr.sv"
  "$ROOT/tests/w8c_lsu_eq/ref/ref_lp_wk.sv"
  "$ROOT/tests/w8c_lsu_eq/ref/ref_lp_wb.sv"
)

build_and_run() {
  local tag=$1; shift
  local lsu_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" "${REFS[@]}" \
    "$lsu_dir/lp_rawq.sv" "$lsu_dir/lp_ms.sv" "$lsu_dir/lp_ptr.sv" \
    "$lsu_dir/lp_wk.sv" "$lsu_dir/lp_wb.sv" \
    "$lsu_dir/lp_ldq_ent.sv" "$lsu_dir/lp_stq_ent.sv" \
    "$ROOT/tests/w8c_lsu_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] w8c_lsu_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/lsu" --assert

echo "=== [2/2] w8c_lsu_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/lsu" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=5000
  copy_lsu() {
    local d=$1
    rm -rf "$d" && mkdir -p "$d"
    cp "$ROOT/rtl/backend/lsu"/{lp_rawq,lp_ms,lp_ptr,lp_wk,lp_wb,lp_ldq_ent,lp_stq_ent}.sv "$d/"
  }

  echo "=== [FAULT-1] C3a lp_rawq: flip le01 polarity in grp_beaten_by ==="
  copy_lsu "$OUT/mut1"
  sed -i 's/grp_beaten_by\[i\]\[1\] = {!le13, !le12,  1'\''b0,  le01};/grp_beaten_by[i][1] = {!le13, !le12,  1'\''b0, !le01};/' "$OUT/mut1/lp_rawq.sv"
  ! cmp -s "$ROOT/rtl/backend/lsu/lp_rawq.sv" "$OUT/mut1/lp_rawq.sv" || { echo "ERROR: FAULT-1 sed did not match!"; exit 1; }
  if build_and_run fi1 "$OUT/mut1" --assert; then echo "ERROR: FAULT-1 NOT caught!"; exit 1; else echo "FAULT-1 CAUGHT OK"; fi

  echo "=== [FAULT-2] C3b lp_ms: drop sq_qual qualification in sc_v ==="
  copy_lsu "$OUT/mut2"
  sed -i 's/sta_chk_q\[k\]\.v && (|(sta_chk_q\[k\]\.stq_oh & sq_qual)) &&/sta_chk_q[k].v \&\&/' "$OUT/mut2/lp_ms.sv"
  ! cmp -s "$ROOT/rtl/backend/lsu/lp_ms.sv" "$OUT/mut2/lp_ms.sv" || { echo "ERROR: FAULT-2 sed did not match!"; exit 1; }
  if build_and_run fi2 "$OUT/mut2" --assert; then echo "ERROR: FAULT-2 NOT caught!"; exit 1; else echo "FAULT-2 CAUGHT OK"; fi

  echo "=== [FAULT-3] C3c lp_wk: mask off bit 3 of ret_pfx ==="
  copy_lsu "$OUT/mut3"
  sed -i 's/b_ret     = |(blk_ret_oh & ret_pfx);/b_ret     = |(blk_ret_oh[2:0] \& ret_pfx[2:0]);/' "$OUT/mut3/lp_wk.sv"
  ! cmp -s "$ROOT/rtl/backend/lsu/lp_wk.sv" "$OUT/mut3/lp_wk.sv" || { echo "ERROR: FAULT-3 sed did not match!"; exit 1; }
  if build_and_run fi3 "$OUT/mut3" --assert; then echo "ERROR: FAULT-3 NOT caught!"; exit 1; else echo "FAULT-3 CAUGHT OK"; fi

  echo "=== [FAULT-4] C5b lp_wb: drop !sc_d_fault gate on sc_dest_en_q ==="
  copy_lsu "$OUT/mut4"
  sed -i 's/sc_dest_en_q  <= !sc_d_fault && (sc_d_ent.dest_preg != '\''0);/sc_dest_en_q  <= (sc_d_ent.dest_preg != '\''0);/' "$OUT/mut4/lp_wb.sv"
  ! cmp -s "$ROOT/rtl/backend/lsu/lp_wb.sv" "$OUT/mut4/lp_wb.sv" || { echo "ERROR: FAULT-4 sed did not match!"; exit 1; }
  if build_and_run fi4 "$OUT/mut4" --assert; then echo "ERROR: FAULT-4 NOT caught!"; exit 1; else echo "FAULT-4 CAUGHT OK"; fi

  echo "=== [FAULT-5] C3e lp_ptr: invert first_ok polarity on stq_free_exc ==="
  copy_lsu "$OUT/mut5"
  sed -i 's/assign stq_free_exc = first_ok ? free_exc_1 : free_exc_0;/assign stq_free_exc = first_ok ? free_exc_0 : free_exc_1;/' "$OUT/mut5/lp_ptr.sv"
  ! cmp -s "$ROOT/rtl/backend/lsu/lp_ptr.sv" "$OUT/mut5/lp_ptr.sv" || { echo "ERROR: FAULT-5 sed did not match!"; exit 1; }
  if build_and_run fi5 "$OUT/mut5" --assert; then echo "ERROR: FAULT-5 NOT caught!"; exit 1; else echo "FAULT-5 CAUGHT OK"; fi

  echo "ALL 5 W8-C FAULT INJECTIONS CAUGHT!"
fi
