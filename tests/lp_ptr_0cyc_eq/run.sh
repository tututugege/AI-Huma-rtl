#!/usr/bin/env bash
# Cycle-exact equivalence + fault-injection test for lp_ptr.sv (rtl/wave1-0cyc vs main 5f18feb).
# Runs:
#   1. sim (--assert --x-initial unique) with all `ifndef SYNTHESIS SVA assertions active
#   2. -DSYNTHESIS (--x-initial unique)
#   3. Fault injection (if --fault-inject): mutates lp_ptr.sv in temporary copies and verifies ALL 3 fail (rc!=0).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_lp_ptr_0cyc_eq}
NVEC=${NVEC:-200000}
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
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
)

build_and_run() {
  local tag=$1; shift
  local dut_file=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" \
    "$ROOT/tests/lp_ptr_0cyc_eq/ref_lp_ptr.sv" "$dut_file" \
    "$ROOT/tests/lp_ptr_0cyc_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -30 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] lp_ptr_0cyc_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/lsu/lp_ptr.sv" --assert

echo "=== [2/2] lp_ptr_0cyc_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/lsu/lp_ptr.sv" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [LP-PTR-FAULT-1] Break wbd_pfx prefix AND (use bare wbd_win[j]) ==="
  mkdir -p "$OUT/mut1"
  m1="$OUT/mut1/lp_ptr.sv"
  cp "$ROOT/rtl/backend/lsu/lp_ptr.sv" "$m1"
  sed -i 's/assign wbd_pfx\[j\] = &wbd_win\[j:0\];/assign wbd_pfx[j] = wbd_win[j];/' "$m1"
  set +e; build_and_run fault1 "$m1" -DSYNTHESIS; rc1=$?; set -e
  echo "LP-PTR-FAULT-1 exit code: $rc1"
  [ "$rc1" -ne 0 ] || { echo "ERROR: LP-PTR-FAULT-1 NOT caught!" >&2; exit 1; }

  echo "=== [LP-PTR-FAULT-2] Break stq_free_norm 3-way parallel path (drop + n_ret) ==="
  mkdir -p "$OUT/mut2"
  m2="$OUT/mut2/lp_ptr.sv"
  cp "$ROOT/rtl/backend/lsu/lp_ptr.sv" "$m2"
  sed -i 's/assign stq_free_ret = stq_free_q + n_ret;/assign stq_free_ret = stq_free_q;/' "$m2"
  set +e; build_and_run fault2 "$m2" -DSYNTHESIS; rc2=$?; set -e
  echo "LP-PTR-FAULT-2 exit code: $rc2"
  [ "$rc2" -ne 0 ] || { echo "ERROR: LP-PTR-FAULT-2 NOT caught!" >&2; exit 1; }

  echo "=== [LP-PTR-FAULT-3] Break flush/mispred free_if_cmt_ok (drop - n_m_raw) ==="
  mkdir -p "$OUT/mut3"
  m3="$OUT/mut3/lp_ptr.sv"
  cp "$ROOT/rtl/backend/lsu/lp_ptr.sv" "$m3"
  sed -i 's/assign free_if_cmt_ok   = free_if_cmt_base - n_m_raw;/assign free_if_cmt_ok   = free_if_cmt_base;/' "$m3"
  set +e; build_and_run fault3 "$m3" -DSYNTHESIS; rc3=$?; set -e
  echo "LP-PTR-FAULT-3 exit code: $rc3"
  [ "$rc3" -ne 0 ] || { echo "ERROR: LP-PTR-FAULT-3 NOT caught!" >&2; exit 1; }

  echo "LP_PTR FAULT INJECTION PASSED: FAULT-1 rc=$rc1, FAULT-2 rc=$rc2, FAULT-3 rc=$rc3 (all 3 caught!)"
fi
