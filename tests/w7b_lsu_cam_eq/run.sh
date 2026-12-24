#!/usr/bin/env bash
# Equivalence + fault-injection test for Wave 7 W7-B:
#   - lp_cam  (spec_ok factored to root + parallel youngest-unk finder vs 0d3fc5e ref_lp_cam)
#   - lp_out  (8x8 6-bit unary thermometer Kogge-Stone 64->6 picker vs 0d3fc5e ref_lp_out)
#   - lp_l2   (precomputed dec_a_nocam + late cand_v mask vs 0d3fc5e ref_lp_l2)
# Usage: bash tests/w7b_lsu_cam_eq/run.sh [--fault-inject] [NVEC]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_w7b_lsu_cam_eq}
NVEC=100000
JOBS=${JOBS:-4}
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
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/ttg_pick_k.sv"
  "$ROOT/rtl/backend/lsu/lp_pickn.sv"
)
REFS=(
  "$ROOT/tests/w7b_lsu_cam_eq/ref/ref_lp_cam.sv"
  "$ROOT/tests/w7b_lsu_cam_eq/ref/ref_lp_out.sv"
  "$ROOT/tests/w7b_lsu_cam_eq/ref/ref_lp_l2.sv"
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
    "$lsu_dir/lp_cam.sv" "$lsu_dir/lp_out.sv" "$lsu_dir/lp_l2.sv" \
    "$ROOT/tests/w7b_lsu_cam_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] w7b_lsu_cam_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/lsu" --assert

echo "=== [2/2] w7b_lsu_cam_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/lsu" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=2000
  echo "=== [FAULT-1] lp_cam: break root use_unk merge ==="
  mut1="$OUT/mut1"; rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_out,lp_l2}.sv "$mut1/"
  sed -i 's/use_unk   = !spec_ok && root1.u;/use_unk   = 1'\''b0;/' "$mut1/lp_cam.sv"
  if build_and_run fi1 "$mut1" --assert; then echo "ERROR: FAULT-1 NOT caught!"; exit 1; else echo "FAULT-1 CAUGHT OK"; fi

  echo "=== [FAULT-2] lp_cam: corrupt unk_tag wrap polarity ==="
  mut2="$OUT/mut2"; rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_out,lp_l2}.sv "$mut2/"
  sed -i 's/unk_lo_any ? !head_flag : head_flag/head_flag/' "$mut2/lp_cam.sv"
  if build_and_run fi2 "$mut2" --assert; then echo "ERROR: FAULT-2 NOT caught!"; exit 1; else echo "FAULT-2 CAUGHT OK"; fi

  echo "=== [FAULT-3] lp_out: corrupt unary_add6 c[5] carry term ==="
  mut3="$OUT/mut3"; rm -rf "$mut3" && mkdir -p "$mut3"
  cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_out,lp_l2}.sv "$mut3/"
  sed -i 's/| (a\[2\] & b\[2\]) //' "$mut3/lp_out.sv"
  if build_and_run fi3 "$mut3" --assert; then echo "ERROR: FAULT-3 NOT caught!"; exit 1; else echo "FAULT-3 CAUGHT OK"; fi

  echo "=== [FAULT-4] lp_l2: omit cand_v mask on dec_a ==="
  mut4="$OUT/mut4"; rm -rf "$mut4" && mkdir -p "$mut4"
  cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_out,lp_l2}.sv "$mut4/"
  sed -i 's/dec_a\[p\] = cand_v ? '\''0 : dec_a_nocam;/dec_a[p] = dec_a_nocam;/' "$mut4/lp_l2.sv"
  if build_and_run fi4 "$mut4" --assert; then echo "ERROR: FAULT-4 NOT caught!"; exit 1; else echo "FAULT-4 CAUGHT OK"; fi

  echo "ALL 4 FAULT INJECTIONS CAUGHT!"
fi
