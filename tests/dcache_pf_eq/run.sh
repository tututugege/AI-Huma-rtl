#!/usr/bin/env bash
# Cycle-by-cycle RTL-vs-C++ equivalence test for Timely-Berti (dcache_pf.sv vs DataPrefetcher.h).
# Runs both sim (--assert --x-initial unique, incl. 1RW SVA) and synth (-DSYNTHESIS --x-initial unique)
# across 2 seeds (default 200k cycles x 2 = 400k+ cycles/mode) + 2 distinct fault-injection checks.
#   usage: run.sh [cycles_per_seed=200000] [modes="sim synth"]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TM_DIR=${TM_DIR:-$(cd "$ROOT/../trace-model" 2>/dev/null && pwd || true)}
if [ -z "$TM_DIR" ] || [ ! -f "$TM_DIR/MemSubSystem/include/DataPrefetcher.h" ]; then
  echo "ERROR: Set TM_DIR to trace-model checkout containing DataPrefetcher.h" >&2
  exit 1
fi
OUT=${OUT:-/tmp/test_dcache_pf_eq_$$}
NCYC=${1:-200000}
MODES=${2:-"sim synth"}
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
[ "$JOBS" -gt 16 ] && JOBS=16
trap 'rm -rf "$OUT"' EXIT

for mode in $MODES; do
  rm -rf "$OUT/$mode"
  mkdir -p "$OUT/$mode"
  EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then
    EXTRA+=(--assert)
  else
    EXTRA+=(-DSYNTHESIS)
  fi
  verilator --cc --exe --build -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module dcache_pf -Mdir "$OUT/$mode/obj" \
    -CFLAGS "-std=c++2a -O2 -DXLEN=64 -DRVC=1 -I$TM_DIR/include -I$TM_DIR/back-end/include -I$TM_DIR/MemSubSystem/include" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_hist.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_tab.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_gen.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_tstride.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf.sv" \
    "$TM_DIR/MemSubSystem/DataPrefetcher.cpp" \
    "$ROOT/tests/dcache_pf_eq/tb_dcache_pf_eq.cpp" \
    > "$OUT/$mode/build.log" 2>&1 || { tail -40 "$OUT/$mode/build.log"; exit 1; }
  echo "[$mode] run 1 (seed 0x123456789abcdef0, $NCYC cyc)"
  "$OUT/$mode/obj/Vdcache_pf" "$NCYC" 0x123456789abcdef0
  echo "[$mode] run 2 (seed 0xfedcba9876543210, $NCYC cyc)"
  "$OUT/$mode/obj/Vdcache_pf" "$NCYC" 0xfedcba9876543210
  echo "[$mode] fault injection #1: head_valid flip (must fail)"
  if EQ_FAULT_INJ=1 "$OUT/$mode/obj/Vdcache_pf" 10000 0x123456789abcdef0 >/dev/null 2>&1; then
    echo "ERROR: fault injection #1 was NOT caught in $mode!" >&2
    exit 1
  fi
  echo "[$mode] fault injection #1 caught OK"
  echo "[$mode] fault injection #2: ext_pf_near_full desync (must fail)"
  if EQ_FAULT_INJ=2 "$OUT/$mode/obj/Vdcache_pf" 20000 0x123456789abcdef0 >/dev/null 2>&1; then
    echo "ERROR: fault injection #2 was NOT caught in $mode!" >&2
    exit 1
  fi
  echo "[$mode] fault injection #2 caught OK"
done
