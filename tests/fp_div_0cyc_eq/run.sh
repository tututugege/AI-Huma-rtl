#!/usr/bin/env bash
# Cycle-exact & bit-exact equivalence + fault-injection test for fp_div_core.sv (rtl/wave1-0cyc vs main 5f18feb).
# Runs:
#   1. sim (--assert --x-initial unique)
#   2. -DSYNTHESIS (--x-initial unique)
#   3. Fault injection (if --fault-inject): mutates fp_div_core.sv in temporary copies and verifies ALL 3 fail (rc!=0).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_fp_div_0cyc_eq}
NOPS=${NOPS:-40000}
JOBS=${JOBS:-4}
DO_FAULT=0

for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NOPS="$arg" ;;
  esac
done

PKGS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/backend/exu_fu/fp_arith_pkg.sv"
)

build_and_run() {
  local tag=$1; shift
  local dut_file=$1; shift
  local extra_flags=("$@")
  local dir="$OUT/$tag"
  rm -rf "$dir" && mkdir -p "$dir"
  verilator --binary --build-jobs "$JOBS" --timing -Wall --x-initial unique -GNOPS="$NOPS" \
    --top-module eq_top --Mdir "$dir" -I"$ROOT/rtl/common" \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    "${extra_flags[@]}" \
    "${PKGS[@]}" \
    "$ROOT/tests/fp_div_0cyc_eq/ref_fp_div_core.sv" "$dut_file" \
    "$ROOT/tests/fp_div_0cyc_eq/eq_top.sv" > "$dir/build.log" 2>&1 || { tail -30 "$dir/build.log"; exit 1; }
  "$dir/Veq_top"
}

echo "=== [1/2] fp_div_0cyc_eq: sim + --assert + --x-initial unique (NOPS=$NOPS) ==="
build_and_run sim "$ROOT/rtl/backend/exu_fu/fp_div_core.sv" --assert

echo "=== [2/2] fp_div_0cyc_eq: -DSYNTHESIS + --x-initial unique (NOPS=$NOPS) ==="
build_and_run synth "$ROOT/rtl/backend/exu_fu/fp_div_core.sv" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  echo "=== [FP-DIV-FAULT-1] Break S1 Radix-4 q12 digit (q12 = 2'b11 -> 2'b10) ==="
  mkdir -p "$OUT/mut1"
  m1="$OUT/mut1/fp_div_core.sv"
  cp "$ROOT/rtl/backend/exu_fu/fp_div_core.sv" "$m1"
  sed -i "s/q12  = 2'b11;/q12  = 2'b10;/" "$m1"
  set +e; build_and_run fault1 "$m1" -DSYNTHESIS; rc1=$?; set -e
  echo "FP-DIV-FAULT-1 exit code: $rc1"
  [ "$rc1" -ne 0 ] || { echo "ERROR: FP-DIV-FAULT-1 NOT caught!" >&2; exit 1; }

  echo "=== [FP-DIV-FAULT-2] Break D-div exact sticky bit (drop rem_nz) ==="
  mkdir -p "$OUT/mut2"
  m2="$OUT/mut2/fp_div_core.sv"
  cp "$ROOT/rtl/backend/exu_fu/fp_div_core.sv" "$m2"
  sed -i "s/sig55 = {quo_q\[53:0\], rem_nz};/sig55 = {quo_q[53:0], 1'b0};/" "$m2"
  set +e; build_and_run fault2 "$m2" -DSYNTHESIS; rc2=$?; set -e
  echo "FP-DIV-FAULT-2 exit code: $rc2"
  [ "$rc2" -ne 0 ] || { echo "ERROR: FP-DIV-FAULT-2 NOT caught!" >&2; exit 1; }

  echo "=== [FP-DIV-FAULT-3] Break S1 subnormal shift (ignore eza_s1) ==="
  mkdir -p "$OUT/mut3"
  m3="$OUT/mut3/fp_div_core.sv"
  cp "$ROOT/rtl/backend/exu_fu/fp_div_core.sv" "$m3"
  sed -i 's/ma     = eza_s1 ? norm_a\[63:11\] : {1'\''b1, ma_raw_s1};/ma     = {1'\''b1, ma_raw_s1};/' "$m3"
  set +e; build_and_run fault3 "$m3" -DSYNTHESIS; rc3=$?; set -e
  echo "FP-DIV-FAULT-3 exit code: $rc3"
  [ "$rc3" -ne 0 ] || { echo "ERROR: FP-DIV-FAULT-3 NOT caught!" >&2; exit 1; }

  echo "FP_DIV FAULT INJECTION PASSED: FAULT-1 rc=$rc1, FAULT-2 rc=$rc2, FAULT-3 rc=$rc3 (all 3 caught!)"
fi
