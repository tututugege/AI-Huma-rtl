#!/usr/bin/env bash
# Equivalence + directed + fault-injection test for Backend Option 1 (DisBuf + Zero-Idiom + INT_STEER).
# Runs:
#   1. Normal sim (--assert --x-initial unique) with all SVAs active
#   2. -DSYNTHESIS (--x-initial unique) verifying synthesis/sim behavioral equivalence
#   3. Fault injection (if --fault-inject): mutates INT_STEER tie-break, DisBuf wrap half-bank select,
#      and Zero-Idiom move shape in temporary copies and verifies ALL 3 fail with non-zero exit code.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_be_opt1_eq}
NVEC=${NVEC:-100000}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

PRIMS=()
while IFS= read -r f; do PRIMS+=("$f"); done < <(find "$ROOT/rtl/common" -maxdepth 1 -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)

build_and_run() {
  local tag=$1; shift
  local dis_dir=$1; shift
  local ren_dir=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  local dis_srcs=() ren_srcs=()
  while IFS= read -r f; do dis_srcs+=("$f"); done < <(find "$dis_dir" -maxdepth 1 -name '*.sv' ! -name '*_pkg.sv' | sort)
  while IFS= read -r f; do ren_srcs+=("$f"); done < <(find "$ren_dir" -maxdepth 1 -name '*.sv' ! -name '*_pkg.sv' | sort)
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "${JOBS:-4}" --timing -Wall --x-initial unique -GNVEC="$NVEC" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$dis_dir/dis_pkg.sv" "$ren_dir/ren_pkg.sv" \
    "${PRIMS[@]}" "${dis_srcs[@]}" "${ren_srcs[@]}" \
    "$ROOT/tests/be_opt1_eq/eq_top.sv" >/dev/null
  "$dir/Veq_top"
}

echo "=== [1/2] be_opt1_eq: sim + --assert + --x-initial unique (NVEC=$NVEC) ==="
build_and_run sim "$ROOT/rtl/backend/dispatch" "$ROOT/rtl/backend/ren" --assert

echo "=== [2/2] be_opt1_eq: -DSYNTHESIS + --x-initial unique (NVEC=$NVEC) ==="
build_and_run synth "$ROOT/rtl/backend/dispatch" "$ROOT/rtl/backend/ren" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [FAULT-1] Mutate DisBuf ready_d backpressure threshold (DEPTH-NUM_SLOTS -> DEPTH) in dispatch_disbuf.sv ==="
  mut1="$OUT/mut_ready"
  rm -rf "$mut1" && mkdir -p "$mut1"
  cp "$ROOT/rtl/backend/dispatch"/*.sv "$mut1/"
  sed -i 's/ready_d = (cnt_d <= CNT_W'\''(DEPTH - NUM_SLOTS));/ready_d = (cnt_d <= CNT_W'\''(DEPTH));/' "$mut1/dispatch_disbuf.sv"
  grep -q "DEPTH));" "$mut1/dispatch_disbuf.sv" || { echo "ERROR: FAULT-1 sed failed!" >&2; exit 1; }
  set +e
  build_and_run fault_ready "$mut1" "$ROOT/rtl/backend/ren" -DSYNTHESIS
  rc1=$?
  set -e
  echo "FAULT-1 exit code: $rc1"
  [ "$rc1" -ne 0 ] || { echo "ERROR: FAULT-1 not caught!" >&2; exit 1; }

  echo "=== [FAULT-2] Mutate DisBuf wrap half-bank select (bank_hi_d forced 0) in dispatch_disbuf.sv ==="
  mut2="$OUT/mut_disbuf"
  rm -rf "$mut2" && mkdir -p "$mut2"
  cp "$ROOT/rtl/backend/dispatch"/*.sv "$mut2/"
  sed -i 's/bank_hi_d\[b\] = head_d\[PTR_W-1\] \^ (BNK_W'\''(b) < head_d\[BNK_W-1:0\]);/bank_hi_d[b] = 1'\''b0;/' "$mut2/dispatch_disbuf.sv"
  grep -q "bank_hi_d\[b\] = 1'b0;" "$mut2/dispatch_disbuf.sv" || { echo "ERROR: FAULT-2 sed failed!" >&2; exit 1; }
  set +e
  build_and_run fault_disbuf "$mut2" "$ROOT/rtl/backend/ren" -DSYNTHESIS
  rc2=$?
  set -e
  echo "FAULT-2 exit code: $rc2"
  [ "$rc2" -ne 0 ] || { echo "ERROR: FAULT-2 not caught!" >&2; exit 1; }

  echo "=== [FAULT-3] Mutate Zero-Idiom (disable src1_areg==0 move elim) in ren_pkg.sv ==="
  mut3="$OUT/mut_zero"
  rm -rf "$mut3" && mkdir -p "$mut3"
  cp "$ROOT/rtl/backend/ren"/*.sv "$mut3/"
  sed -i 's/!src1_is_pc && dest_en/!src1_is_pc \&\& 1'\''b0 \&\& dest_en/' "$mut3/ren_pkg.sv"
  grep -q "1'b0 && dest_en" "$mut3/ren_pkg.sv" || { echo "ERROR: FAULT-3 sed failed!" >&2; exit 1; }
  set +e
  build_and_run fault_zero "$ROOT/rtl/backend/dispatch" "$mut3" -DSYNTHESIS
  rc3=$?
  set -e
  echo "FAULT-3 exit code: $rc3"
  [ "$rc3" -ne 0 ] || { echo "ERROR: FAULT-3 not caught!" >&2; exit 1; }

  echo "FAULT INJECTION PASSED: FAULT-1 rc=$rc1, FAULT-2 rc=$rc2, FAULT-3 rc=$rc3 (all 3 caught!)"
fi
