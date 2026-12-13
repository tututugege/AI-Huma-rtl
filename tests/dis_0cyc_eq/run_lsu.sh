#!/usr/bin/env bash
# Cycle-exact equivalence + fault-injection test for modified LSU submodules
# (lp_ldmeta, lp_ptr, lp_stq, lp_stq_ent, lp_out: rtl/dis-0cyc vs main 2f1a3a2).
# Runs:
#   1. Normal sim (--assert --x-initial unique) with all `ifndef SYNTHESIS SVA assertions active
#   2. -DSYNTHESIS (--x-initial unique) verifying synthesis/sim behavioral equivalence
#   3. Fault injection (if --fault-inject): mutates lp_ldmeta, lp_ptr, and lp_stq_ent in temporary
#      copies and verifies ALL THREE fail with non-zero exit code.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_lsu_0cyc_eq}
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
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/lsu/lp_pkg.sv"
  "$ROOT/tests/dis_0cyc_eq/ref_lsu/ref_lp_pkg.sv"
)
PRIMS=()
while IFS= read -r f; do PRIMS+=("$f"); done < <(find "$ROOT/rtl/common" -maxdepth 1 -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)
PRIMS+=("$ROOT/rtl/backend/lsu/lp_pickn.sv")

REF_SRCS=(
  "$ROOT/tests/dis_0cyc_eq/ref_lsu/ref_lp_ldmeta.sv"
  "$ROOT/tests/dis_0cyc_eq/ref_lsu/ref_lp_ptr.sv"
  "$ROOT/tests/dis_0cyc_eq/ref_lsu/ref_lp_stq_ent.sv"
  "$ROOT/tests/dis_0cyc_eq/ref_lsu/ref_lp_stq.sv"
  "$ROOT/tests/dis_0cyc_eq/ref_lsu/ref_lp_out.sv"
)

build_and_run() {
  local tag=$1; shift
  local lsu_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  local new_srcs=(
    "$lsu_dir/lp_ldmeta.sv"
    "$lsu_dir/lp_ptr.sv"
    "$lsu_dir/lp_stq_ent.sv"
    "$lsu_dir/lp_stq.sv"
    "$lsu_dir/lp_out.sv"
  )
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs 16 --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module lsu_eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" "${new_srcs[@]}" "${REF_SRCS[@]}" \
    "$ROOT/tests/dis_0cyc_eq/lsu_eq_top.sv" >/dev/null
  "$dir/Vlsu_eq_top"
}

echo "=== [1/2] lsu_0cyc_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/lsu" --assert

echo "=== [2/2] lsu_0cyc_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/lsu" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [LSU-FAULT-1] Inject mispred+AGU free_cnt bug in lp_ldmeta (drop + mp_ag_cnt) ==="
  mut1="$OUT/mut_ldmeta"
  rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/lsu"/{lp_ldmeta,lp_ptr,lp_stq_ent,lp_stq,lp_out}.sv "$mut1/"
  sed -i 's/meta_free_cnt_d = mp_empty_cnt + mp_ag_cnt;/meta_free_cnt_d = mp_empty_cnt;/' "$mut1/lp_ldmeta.sv"
  set +e
  build_and_run fault_ldmeta "$mut1" -DSYNTHESIS
  rc1=$?
  set -e
  echo "LSU-FAULT-1 exit code: $rc1"
  if [ "$rc1" = 0 ]; then
    echo "ERROR: LSU-FAULT-1 was NOT caught!" >&2
    exit 1
  fi

  echo "=== [LSU-FAULT-2] Inject multi-store offset bug in lp_ptr (tail_tag_q + i -> + 0) ==="
  mut2="$OUT/mut_ptr"
  rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/lsu"/{lp_ldmeta,lp_ptr,lp_stq_ent,lp_stq,lp_out}.sv "$mut2/"
  sed -i "s/tail_tag_q\[SQW-1:0\] + SQW'(i)/tail_tag_q[SQW-1:0] + SQW'(0)/" "$mut2/lp_ptr.sv"
  set +e
  build_and_run fault_ptr "$mut2" -DSYNTHESIS
  rc2=$?
  set -e
  echo "LSU-FAULT-2 exit code: $rc2"
  if [ "$rc2" = 0 ]; then
    echo "ERROR: LSU-FAULT-2 was NOT caught!" >&2
    exit 1
  fi

  echo "=== [LSU-FAULT-3] Inject trp_v bug in lp_stq_ent (trp_v forced 0) ==="
  mut3="$OUT/mut_stqent"
  rm -rf "$mut3" && mkdir -p "$mut3"
  cp "$ROOT/rtl/backend/lsu"/{lp_ldmeta,lp_ptr,lp_stq_ent,lp_stq,lp_out}.sv "$mut3/"
  sed -i "s/trp_v = ent_q.trp && !sa_any;/trp_v = 1'b0;/" "$mut3/lp_stq_ent.sv"
  set +e
  build_and_run fault_stqent "$mut3" -DSYNTHESIS
  rc3=$?
  set -e
  echo "LSU-FAULT-3 exit code: $rc3"
  if [ "$rc3" = 0 ]; then
    echo "ERROR: LSU-FAULT-3 was NOT caught!" >&2
    exit 1
  fi

  echo "LSU FAULT INJECTION PASSED: FAULT-1 rc=$rc1, FAULT-2 rc=$rc2, FAULT-3 rc=$rc3 (all 3 caught!)"
fi
