#!/usr/bin/env bash
# Full-module cycle-exact equivalence + fault-injection test for rtl/backend/ren (rtl/ren-0cyc vs main 8bd7caf).
# Runs three checks:
#   1. Normal sim (--assert --x-initial unique) with all `ifndef SYNTHESIS SVA assertions active
#   2. -DSYNTHESIS (--x-initial unique) verifying synthesis/sim behavioral equivalence
#   3. Fault injection (if --fault-inject): mutates ren_free_list write-bypass and ren_inst_pipe suffix-mux in
#      temporary copies and verifies BOTH fail with non-zero exit code.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_ren_0cyc_eq}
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
)
PRIMS=()
while IFS= read -r f; do PRIMS+=("$f"); done < <(find "$ROOT/rtl/common" -maxdepth 1 -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)
REF_SRCS=()
while IFS= read -r f; do REF_SRCS+=("$f"); done < <(find "$ROOT/tests/ren_0cyc_eq/ref" -name 'ref_*.sv' | sort)

build_and_run() {
  local tag=$1; shift
  local ren_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  local new_srcs=()
  while IFS= read -r f; do new_srcs+=("$f"); done < <(find "$ren_dir" -maxdepth 1 -name '*.sv' ! -name '*_pkg.sv' | sort)
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs 16 --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" "${PRIMS[@]}" "${new_srcs[@]}" "${REF_SRCS[@]}" \
    "$ROOT/tests/ren_0cyc_eq/eq_top.sv" >/dev/null
  "$dir/Veq_top"
}

echo "=== [1/2] ren_0cyc_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/ren" --assert

echo "=== [2/2] ren_0cyc_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/ren" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [FAULT-1] Inject write-bypass bug in ren_free_list (byp_t & byp_h forced 0) ==="
  mut1="$OUT/mut_fl"
  rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/ren"/*.sv "$mut1/"
  sed -i 's/assign byp_t     = bank_we\[b_t\] & (bank_wline\[b_t\] == line_t);/assign byp_t     = 1'\''b0;/' "$mut1/ren_free_list.sv"
  sed -i 's/assign byp_h        = bank_we\[b_h\] & (bank_wline\[b_h\] == line_h);/assign byp_h        = 1'\''b0;/' "$mut1/ren_free_list.sv"
  set +e
  build_and_run fault_fl "$mut1" -DSYNTHESIS
  rc1=$?
  set -e
  echo "FAULT-1 exit code: $rc1"
  if [ "$rc1" = 0 ]; then
    echo "ERROR: FAULT-1 was NOT caught!" >&2
    exit 1
  fi

  echo "=== [FAULT-2] Inject suffix-elim bug in ren_inst_pipe (hold_elim forced elim_q) ==="
  mut2="$OUT/mut_pipe"
  rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/ren"/*.sv "$mut2/"
  sed -i 's/assign hold_elim = (!dis_ready || walk_active || first_blocked\[0\]) ? elim_q : suf_mux_elim;/assign hold_elim = elim_q;/' "$mut2/ren_inst_pipe.sv"
  set +e
  build_and_run fault_pipe "$mut2" -DSYNTHESIS
  rc2=$?
  set -e
  echo "FAULT-2 exit code: $rc2"
  if [ "$rc2" = 0 ]; then
    echo "ERROR: FAULT-2 was NOT caught!" >&2
    exit 1
  fi
  echo "FAULT INJECTION PASSED: FAULT-1 rc=$rc1, FAULT-2 rc=$rc2 (both caught!)"
fi
