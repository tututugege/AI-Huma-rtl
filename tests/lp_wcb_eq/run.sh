#!/usr/bin/env bash
# Standalone RTL-vs-C++ equivalence test for lp_wcb (Opt-4B 4x64B VIPT-safe Micro-WCB):
#   - 100k x 2 = 200,000 random & stress cycles in sim (--assert) and synth (-DSYNTHESIS) modes
#   - 3 fault-injection checks verifying non-zero rc on broken vcolor check, age order, or byte rotate
# Usage: run.sh [--with-faults]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/lp_wcb_eq"
OUT=${OUT:-/tmp/test_lp_wcb_eq_$$}
JOBS=${JOBS:-8}
WITH_FAULTS="0"
for arg in "$@"; do
  [ "$arg" = "--with-faults" ] && WITH_FAULTS="1"
done
trap 'rm -rf "$OUT"' EXIT

ROB_W=$(grep -E 'localparam int ROB_IDX_WIDTH =' "$ROOT/rtl/common/ttg_cfg_pkg.sv" | awk '{print $5}' | tr -d ';')
PRF_W=$(grep -E 'localparam int PRF_IDX_WIDTH =' "$ROOT/rtl/common/ttg_cfg_pkg.sv" | awk '{print $5}' | tr -d ';')
PA_W=$(grep -E 'localparam int PA_BITS =' "$ROOT/rtl/common/ttg_cfg_pkg.sv" | awk '{print $5}' | tr -d ';')

run_one() {
  local mode="$1" wcb_sv="$2" tag="$3"
  local d="$OUT/${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --cc --exe --build -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module lp_wcb -Mdir "$d/obj" \
    -CFLAGS "-O2 -std=c++17 -DROB_W=${ROB_W} -DPRF_W=${PRF_W} -DPA_W=${PA_W}" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/backend/lsu/lp_pkg.sv" \
    "$wcb_sv" \
    "$TDIR/lp_wcb_eq_tb.cpp" \
    -o lp_wcb_eq > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/lp_wcb_eq"
}

WCB="$ROOT/rtl/backend/lsu/lp_wcb.sv"

echo "=== [1/2] lp_wcb_eq sim mode (--assert --x-initial unique, 100k x 2) ==="
run_one sim "$WCB" good

echo "=== [2/2] lp_wcb_eq synth mode (-DSYNTHESIS --x-initial unique, 100k x 2) ==="
run_one synth "$WCB" good

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== Fault-Injection 1: disable VIPT vcolor isolation check (expect rc!=0) ==="
  cp "$WCB" "$OUT/wcb_f1.sv"
  sed -i 's/(vcolor_q\[k\] == bk_vcolor\[b\])/1'\''b1/' "$OUT/wcb_f1.sv"
  if run_one sim "$OUT/wcb_f1.sv" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: Fault-Injection 1 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 1 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== Fault-Injection 2: disable age_lt oldest-first drain arbitration (expect rc!=0) ==="
  cp "$WCB" "$OUT/wcb_f2.sv"
  sed -i 's/if ((m != k) && rdy\[m\] && age_lt_q\[m\]\[k\]) older_rdy = 1'\''b1;/if ((m != k) \&\& rdy[m] \&\& (m < k)) older_rdy = 1'\''b1;/' "$OUT/wcb_f2.sv"
  if run_one sim "$OUT/wcb_f2.sv" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: Fault-Injection 2 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 2 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== Fault-Injection 3: corrupt byte-rotate offset in enqueue data overlay (expect rc!=0) ==="
  cp "$WCB" "$OUT/wcb_f3.sv"
  sed -i 's/src_b = 3'\''(b) - rk_off\[r\]\[2:0\];/src_b = 3'\''(b);/' "$OUT/wcb_f3.sv"
  if run_one sim "$OUT/wcb_f3.sv" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: Fault-Injection 3 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 3 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi
fi

echo "ALL LP_WCB_EQ TESTS PASSED"
