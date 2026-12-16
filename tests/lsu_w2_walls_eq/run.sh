#!/usr/bin/env bash
# Equivalence + fault-injection test for Wave2-B LSU walls:
#   - lp_cam  (0-cycle vs main@19498a2 ref_lp_cam)
#   - lp_rawq (0-cycle vs main@19498a2 ref_lp_rawq)
#   - lp_stq + lp_stq_ent (P1-1 spec vs ref_lp_stq)
# Usage: bash tests/lsu_w2_walls_eq/run.sh [--fault-inject] [NVEC]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_lsu_w2_walls_eq}
NVEC=100000
JOBS=${JOBS:-8}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/lsu/lp_pkg.sv"
)
PRIMS=(
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_pick_k.sv"
  "$ROOT/rtl/backend/lsu/lp_pickn.sv"
)
REFS=(
  "$ROOT/tests/lsu_w2_walls_eq/ref/ref_lp_ovl.sv"
  "$ROOT/tests/lsu_w2_walls_eq/ref/ref_lp_ffs_p.sv"
  "$ROOT/tests/lsu_w2_walls_eq/ref/ref_lp_cam.sv"
  "$ROOT/tests/lsu_w2_walls_eq/ref/ref_lp_rawq.sv"
  "$ROOT/tests/lsu_w2_walls_eq/ref/ref_lp_stq_ent.sv"
  "$ROOT/tests/lsu_w2_walls_eq/ref/ref_lp_stq.sv"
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
    "$lsu_dir/lp_cam.sv" "$lsu_dir/lp_rawq.sv" "$lsu_dir/lp_stq_ent.sv" "$lsu_dir/lp_stq.sv" \
    "$ROOT/tests/lsu_w2_walls_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -30 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] lsu_w2_walls_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/lsu" --assert

echo "=== [2/2] lsu_w2_walls_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/lsu" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=5000
  echo "=== [FAULT-1] lp_cam: break cam_merge u propagation (omit !y.h guard) ==="
  mut1="$OUT/mut1"; rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_rawq,lp_stq_ent,lp_stq}.sv "$mut1/"
  sed -i 's/r.u      = y.u || (!y.h && o.u);/r.u      = y.u || o.u;/' "$mut1/lp_cam.sv"
  if build_and_run fi1 "$mut1" --assert; then echo "ERROR: FAULT-1 was NOT caught!"; exit 1; else echo "FAULT-1 CAUGHT (rc!=0) OK"; fi

  echo "=== [FAULT-2] lp_rawq: break decoupled cam_unk gating (force next_v_r = pre_wr_r) ==="
  mut2="$OUT/mut2"; rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_rawq,lp_stq_ent,lp_stq}.sv "$mut2/"
  sed -i 's/next_v_r    = pre_wr_r ? |(pre_wr_oh & cam_unk) : keep_base_r;/next_v_r    = pre_wr_r ? 1'\''b1 : keep_base_r;/' "$mut2/lp_rawq.sv"
  if build_and_run fi2 "$mut2" --assert; then echo "ERROR: FAULT-2 was NOT caught!"; exit 1; else echo "FAULT-2 CAUGHT (rc!=0) OK"; fi

  echo "=== [FAULT-3] lp_stq_ent: re-introduce same-cycle rsp_ok wake on fill_v ==="
  mut3="$OUT/mut3"; rm -rf "$mut3" && mkdir -p "$mut3"
  cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_rawq,lp_stq_ent,lp_stq}.sv "$mut3/"
  sed -i 's/rw13       = rsp_ok ? rsp_rw : rw13_reg;/rw13       = (rsp_ok \&\& !fill_v) ? rsp_rw : rw13_reg;/' "$mut3/lp_stq_ent.sv"
  if build_and_run fi3 "$mut3" --assert; then echo "ERROR: FAULT-3 was NOT caught!"; exit 1; else echo "FAULT-3 CAUGHT (rc!=0) OK"; fi
  echo "ALL 3 FAULT INJECTIONS CAUGHT!"
fi
