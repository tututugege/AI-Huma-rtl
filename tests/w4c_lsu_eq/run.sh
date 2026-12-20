#!/usr/bin/env bash
# Wave 4C equivalence + fault-injection test for lp_stq/lp_stq_ent, lp_rawq, lp_wake
# Usage: bash tests/w4c_lsu_eq/run.sh [--fault-inject] [NVEC]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-/tmp/test_w4c_lsu_eq_$$}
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
  "$ROOT/tests/w4c_lsu_eq/ref/ref_lp_stq_ent.sv"
  "$ROOT/tests/w4c_lsu_eq/ref/ref_lp_stq.sv"
  "$ROOT/tests/w4c_lsu_eq/ref/ref_lp_rawq.sv"
  "$ROOT/tests/w4c_lsu_eq/ref/ref_lp_wake.sv"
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
    "$lsu_dir/lp_stq_ent.sv" "$lsu_dir/lp_stq.sv" "$lsu_dir/lp_rawq.sv" "$lsu_dir/lp_wake.sv" \
    "$ROOT/tests/w4c_lsu_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -40 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] w4c_lsu_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/lsu" --assert

echo "=== [2/2] w4c_lsu_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/lsu" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=5000
  echo "=== [FAULT-1] lp_stq_ent: drop pf contribution to wbp8 ==="
  mut1="$OUT/mut1"; rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/lsu"/{lp_stq_ent,lp_stq,lp_rawq,lp_wake}.sv "$mut1/"
  sed -i 's/wbp8    = wbp6 | (|(en_wbp_hit & tl_hit_v)) | (|(en_wbp_pf & tl_pf_v));/wbp8    = wbp6 | (|(en_wbp_hit \& tl_hit_v));/' "$mut1/lp_stq_ent.sv"
  if build_and_run fi1 "$mut1" --assert; then echo "ERROR: FAULT-1 was NOT caught!"; exit 1; else echo "FAULT-1 CAUGHT (rc!=0) OK"; fi

  echo "=== [FAULT-2] lp_rawq: drop s2_kill gating on s2_q ==="
  mut2="$OUT/mut2"; rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/lsu"/{lp_stq_ent,lp_stq,lp_rawq,lp_wake}.sv "$mut2/"
  sed -i 's/s2_q\[i\]\.v <= s2\[i\]\.v && !s2_kill\[i\];/s2_q[i].v <= s2[i].v;/' "$mut2/lp_rawq.sv"
  if build_and_run fi2 "$mut2" --assert; then echo "ERROR: FAULT-2 was NOT caught!"; exit 1; else echo "FAULT-2 CAUGHT (rc!=0) OK"; fi

  echo "=== [FAULT-3] lp_wake: flip wk_preg[2*NLD+p] mux polarity ==="
  mut3="$OUT/mut3"; rm -rf "$mut3" && mkdir -p "$mut3"
  cp "$ROOT/rtl/backend/lsu"/{lp_stq_ent,lp_stq,lp_rawq,lp_wake}.sv "$mut3/"
  sed -i 's/wk_preg\[2\*NLD + p\]  = l2_sw_base ? l2a_preg : l2b_preg;/wk_preg[2*NLD + p]  = l2_sw_base ? l2b_preg : l2a_preg;/' "$mut3/lp_wake.sv"
  if build_and_run fi3 "$mut3" --assert; then echo "ERROR: FAULT-3 was NOT caught!"; exit 1; else echo "FAULT-3 CAUGHT (rc!=0) OK"; fi
  echo "ALL 3 FAULT INJECTIONS CAUGHT!"
fi
