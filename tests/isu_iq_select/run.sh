#!/usr/bin/env bash
# Equivalence + fault-injection test of split IQ_LD0(20)/IQ_LD1(20)/IQ_STA(24) O||(O==L?H:L),
# IQ_STD(24) dual-ended select + AMO src1_en mutex, and dispatch O(1) LD steering.
#   usage: run.sh [vectors=200000]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/build/test_isu_iq_select}
NVEC=${1:-200000}
rm -rf "$OUT" && mkdir -p "$OUT"
PKGS=(); while IFS= read -r f; do PKGS+=("$f"); done < <(bash "$ROOT/scripts/rtl_files.sh" "$ROOT" | grep '_pkg\.sv$' | sed "s|^\./|$ROOT/|; s|^rtl/|$ROOT/rtl/|")
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
[ "$JOBS" -gt 4 ] && JOBS=4

run_case() {
  local name="$1"; shift
  local expect_fail="$1"; shift
  local dir="$OUT/$name"
  mkdir -p "$dir"
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style --top-module eq_top \
    -GNVEC="$NVEC" -Mdir "$dir/obj" "$@" \
    "${PKGS[@]}" "$ROOT/rtl/common/ttg_first_set.sv" "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/backend/isu/isu_iq_select.sv" "$ROOT/tests/isu_iq_select/isu_iq_select_ref.sv" \
    "$ROOT/tests/isu_iq_select/eq_top.sv" \
    > "$dir/build.log" 2>&1 || { echo "[$name] BUILD FAIL"; tail -30 "$dir/build.log"; exit 1; }
  set +e
  "$dir/obj/Veq_top" > "$dir/run.log" 2>&1
  local rc=$?
  set -e
  cat "$dir/run.log"
  if [ "$expect_fail" = "0" ]; then
    if [ "$rc" -ne 0 ]; then
      echo "[$name] FAIL (rc=$rc)"
      exit 1
    fi
    echo "[$name] PASS (rc=0)"
  else
    if [ "$rc" -eq 0 ]; then
      echo "[$name] FAULT INJECTION MISSED (expected rc!=0, got 0)"
      exit 1
    fi
    echo "[$name] FAULT CAUGHT PASS (rc=$rc)"
  fi
}

echo "=== [1/4] SIM (--assert --x-initial unique, NVEC=$NVEC) ==="
run_case sim 0 --assert --x-initial unique
echo "=== [2/4] SYNTHESIS (-DSYNTHESIS --x-initial unique, NVEC=$NVEC) ==="
run_case synth 0 -DSYNTHESIS --x-initial unique
echo "=== [3/4] FAULT_INJ_O_EQ_L (must fail, NVEC=5000) ==="
NVEC=5000 run_case fault_oeql 1 --assert --x-initial unique -DFAULT_INJ_O_EQ_L
echo "=== [4/4] FAULT_INJ_STD_AMO (must fail, NVEC=5000) ==="
NVEC=5000 run_case fault_std_amo 1 --assert --x-initial unique -DFAULT_INJ_STD_AMO
echo "ALL_ISU_IQ_SELECT_EQ_TESTS_PASS"
