#!/usr/bin/env bash
# Full-module cycle-exact equivalence + fault-injection test for rtl/backend/dispatch (rtl/dis-0cyc vs main 2f1a3a2).
# Runs three checks:
#   1. Normal sim (--assert --x-initial unique) with all `ifndef SYNTHESIS SVA assertions active
#   2. -DSYNTHESIS (--x-initial unique) verifying synthesis/sim behavioral equivalence
#   3. Fault injection (if --fault-inject): mutates AMO.RMW Port 1 mux in dispatch_iq_req and FP src3 busy
#      lookup in dispatch_src_busy in temporary copies and verifies BOTH fail with non-zero exit code.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_dis_0cyc_eq}
NVEC=${NVEC:-200000}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/ren/ren_pkg.sv"
  "$ROOT/tests/dis_0cyc_eq/ref/ref_dis_pkg.sv"
)
PRIMS=()
while IFS= read -r f; do PRIMS+=("$f"); done < <(find "$ROOT/rtl/common" -maxdepth 1 -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)
REF_SRCS=()
while IFS= read -r f; do REF_SRCS+=("$f"); done < <(find "$ROOT/tests/dis_0cyc_eq/ref" -name 'ref_*.sv' ! -name 'ref_dis_pkg.sv' | sort)

build_and_run() {
  local tag=$1; shift
  local dis_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  local new_srcs=()
  while IFS= read -r f; do new_srcs+=("$f"); done < <(find "$dis_dir" -maxdepth 1 -name '*.sv' ! -name '*_pkg.sv' | sort)
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs 16 --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" "${new_srcs[@]}" "${REF_SRCS[@]}" \
    "$ROOT/tests/dis_0cyc_eq/eq_top.sv" >/dev/null
  "$dir/Veq_top"
}

echo "=== [1/2] dis_0cyc_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/dispatch" --assert

echo "=== [2/2] dis_0cyc_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/dispatch" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [FAULT-1] Inject AMO.RMW Port 1 mux bug in dispatch_iq_req (first_is_amo_rmw forced 0) ==="
  mut1="$OUT/mut_amo"
  rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/dispatch"/*.sv "$mut1/"
  sed -i 's/first_is_amo_rmw = |(first_oh & is_amo_rmw);/first_is_amo_rmw = 1'\''b0;/' "$mut1/dispatch_iq_req.sv"
  set +e
  build_and_run fault_amo "$mut1" -DSYNTHESIS
  rc1=$?
  set -e
  echo "FAULT-1 exit code: $rc1"
  if [ "$rc1" = 0 ]; then
    echo "ERROR: FAULT-1 was NOT caught!" >&2
    exit 1
  fi

  echo "=== [FAULT-2] Inject FP src3 busy lookup bug in dispatch_src_busy (tbl_b3 forced 0) ==="
  mut2="$OUT/mut_fpbusy"
  rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/dispatch"/*.sv "$mut2/"
  sed -i 's/tbl_b3   = busy_fp_pad\[inst\[i\].src3_preg\[FP_IDX_W-1:0\]\];/tbl_b3   = 1'\''b0;/' "$mut2/dispatch_src_busy.sv"
  set +e
  build_and_run fault_fpbusy "$mut2" -DSYNTHESIS
  rc2=$?
  set -e
  echo "FAULT-2 exit code: $rc2"
  if [ "$rc2" = 0 ]; then
    echo "ERROR: FAULT-2 was NOT caught!" >&2
    exit 1
  fi
  echo "FAULT INJECTION PASSED: FAULT-1 rc=$rc1, FAULT-2 rc=$rc2 (both caught!)"
fi
