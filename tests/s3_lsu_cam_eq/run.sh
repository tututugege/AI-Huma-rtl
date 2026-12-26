#!/usr/bin/env bash
# Equivalence & Alias-Safety test for S3 (S3a lp_cam/lp_l2 + S3b lp_rawq).
# Usage: bash tests/s3_lsu_cam_eq/run.sh [--fault-inject] [NVEC] [NVEC_RAWQ]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-/tmp/test_s3_lsu_cam_eq_$$}
NVEC=100000
NVEC_RAWQ=40000
JOBS=${JOBS:-4}
DO_FAULT=0

args=()
for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) args+=("$arg") ;;
  esac
done
[ "${#args[@]}" -ge 1 ] && NVEC="${args[0]}"
[ "${#args[@]}" -ge 2 ] && NVEC_RAWQ="${args[1]}"
trap 'rm -rf "$OUT"' EXIT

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

build_and_run() {
  local tag=$1; shift
  local lsu_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique \
    -GNVEC="$NVEC" -GNVEC_RAWQ="$NVEC_RAWQ" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" \
    "$lsu_dir/lp_cam.sv" "$lsu_dir/lp_l2.sv" "$lsu_dir/lp_rawq.sv" \
    "$ROOT/tests/s3_lsu_cam_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] s3_lsu_cam_eq: sim + --assert + --x-initial unique (NVEC=$NVEC, NVEC_RAWQ=$NVEC_RAWQ) ==="
build_and_run sim "$ROOT/rtl/backend/lsu" --assert

echo "=== [2/2] s3_lsu_cam_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC, NVEC_RAWQ=$NVEC_RAWQ) ==="
build_and_run synth "$ROOT/rtl/backend/lsu" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=5000
  NVEC_RAWQ=5000
  copy_lsu() {
    local d=$1; rm -rf "$d" && mkdir -p "$d"
    cp "$ROOT/rtl/backend/lsu"/{lp_cam,lp_l2,lp_rawq}.sv "$d/"
  }
  echo "=== [FAULT-1] lp_l2: disable RC_HOLD alias guard on CF_REPLAY ==="
  copy_lsu "$OUT/mut1"
  sed -i 's/if (l2b_ppn_hold)/if (1'\''b0)/' "$OUT/mut1/lp_l2.sv"
  if build_and_run fi1 "$OUT/mut1" --assert; then echo "ERROR: FAULT-1 NOT caught!"; exit 1; else echo "FAULT-1 CAUGHT OK"; fi

  echo "=== [FAULT-2] lp_cam: drop !sq[J].pa_v bypass of ppn_h_eq ==="
  copy_lsu "$OUT/mut2"
  sed -i 's/(!sq\[J\].pa_v || ppn_h_eq)/ppn_h_eq/' "$OUT/mut2/lp_cam.sv"
  if build_and_run fi2 "$OUT/mut2" --assert; then echo "ERROR: FAULT-2 NOT caught!"; exit 1; else echo "FAULT-2 CAUGHT OK"; fi

  echo "=== [FAULT-3] lp_rawq: drop byte-mask compare ==="
  copy_lsu "$OUT/mut3"
  sed -i 's/&& |(q_q\[r\].bmask & sta_chk_q\[k\].bmask)//' "$OUT/mut3/lp_rawq.sv"
  if build_and_run fi3 "$OUT/mut3" --assert; then echo "ERROR: FAULT-3 NOT caught!"; exit 1; else echo "FAULT-3 CAUGHT OK"; fi

  echo "ALL 3 S3 FAULT INJECTIONS CAUGHT!"
fi
