#!/usr/bin/env bash
# Combinational equivalence + strict one-hot exclusivity + fault-injection test for alu_decode_fn + alu.sv.
# Runs:
#   1. sim (--assert --x-initial unique)
#   2. -DSYNTHESIS (--x-initial unique)
#   3. Fault injection (--fault-inject): mutates alu.sv / exu_fu_pkg.sv in temp copies and verifies ALL 3 fail (rc!=0).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_alu_zicond_eq}
NOPS=${NOPS:-200000}
JOBS=${JOBS:-4}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NOPS="$arg" ;;
  esac
done

COMMON_SV=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/exu_fu/alu_shift.sv"
  "$ROOT/rtl/backend/exu_fu/alu_bitcnt.sv"
)

build_and_run() {
  local tag=$1; shift
  local pkg_file=$1; shift
  local alu_file=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique -GNOPS="$NOPS" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${COMMON_SV[@]}" \
    "$pkg_file" "$alu_file" \
    "$ROOT/tests/alu_zicond_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -30 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] alu_zicond_eq: sim + --assert + --x-initial unique (NOPS=$NOPS) ==="
build_and_run sim "$ROOT/rtl/backend/exu_fu/exu_fu_pkg.sv" "$ROOT/rtl/backend/exu_fu/alu.sv" --assert

echo "=== [2/2] alu_zicond_eq: -DSYNTHESIS + --x-initial unique (NOPS=$NOPS) ==="
build_and_run synth "$ROOT/rtl/backend/exu_fu/exu_fu_pkg.sv" "$ROOT/rtl/backend/exu_fu/alu.sv" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [ALU-ZICOND-FAULT-1] Invert czero_zero condition in alu.sv ==="
  mkdir -p "$OUT/mut1"
  m1="$OUT/mut1/alu.sv"
  cp "$ROOT/rtl/backend/exu_fu/alu.sv" "$m1"
  sed -i 's/czero_zero = ctl\.czero_nez ? !opb_zero : opb_zero;/czero_zero = ctl.czero_nez ? opb_zero : !opb_zero;/' "$m1"
  set +e; build_and_run fault1 "$ROOT/rtl/backend/exu_fu/exu_fu_pkg.sv" "$m1" --assert; rc1=$?; set -e
  echo "ALU-ZICOND-FAULT-1 exit code: $rc1"
  [ "$rc1" -ne 0 ] || { echo "ERROR: ALU-ZICOND-FAULT-1 NOT caught!" >&2; exit 1; }

  echo "=== [ALU-ZICOND-FAULT-2] Drop czero_r exclusion from ctl.lg_and in exu_fu_pkg.sv ==="
  mkdir -p "$OUT/mut2"
  m2="$OUT/mut2/exu_fu_pkg.sv"
  cp "$ROOT/rtl/backend/exu_fu/exu_fu_pkg.sv" "$m2"
  sed -i 's/!(mm_r || pack_r || czero_r)/!(mm_r || pack_r)/' "$m2"
  set +e; build_and_run fault2 "$m2" "$ROOT/rtl/backend/exu_fu/alu.sv" --assert; rc2=$?; set -e
  echo "ALU-ZICOND-FAULT-2 exit code: $rc2"
  [ "$rc2" -ne 0 ] || { echo "ERROR: ALU-ZICOND-FAULT-2 NOT caught!" >&2; exit 1; }

  echo "=== [ALU-ZICOND-FAULT-3] Drop czero_r exclusion from srl_other in exu_fu_pkg.sv ==="
  mkdir -p "$OUT/mut3"
  m3="$OUT/mut3/exu_fu_pkg.sv"
  cp "$ROOT/rtl/backend/exu_fu/exu_fu_pkg.sv" "$m3"
  sed -i 's/|| mm_r || czero_r;/|| mm_r;/' "$m3"
  set +e; build_and_run fault3 "$m3" "$ROOT/rtl/backend/exu_fu/alu.sv" --assert; rc3=$?; set -e
  echo "ALU-ZICOND-FAULT-3 exit code: $rc3"
  [ "$rc3" -ne 0 ] || { echo "ERROR: ALU-ZICOND-FAULT-3 NOT caught!" >&2; exit 1; }

  echo "ALU_ZICOND FAULT INJECTION PASSED: FAULT-1 rc=$rc1, FAULT-2 rc=$rc2, FAULT-3 rc=$rc3 (all 3 caught!)"
fi
