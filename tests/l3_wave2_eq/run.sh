#!/usr/bin/env bash
# Directed + randomized verification for L3 Wave-2 (P0-3a + P0-3b + P0-3c + HotTagSkip + .LS):
# runs sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique) modes,
# plus 3 fault-injection checks verifying non-zero rc when 4-quadrant capture, Dirty RMW, or .LS wakeup is broken.
#   usage: run.sh [rand_ops=2500] [--with-faults]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/l3_wave2_eq"
OUT=${OUT:-/tmp/test_l3_wave2_eq_$$}
RAND_OPS=${1:-2500}
WITH_FAULTS="0"
for arg in "$@"; do
  [ "$arg" = "--with-faults" ] && WITH_FAULTS="1"
done
JOBS=${JOBS:-4}
trap 'rm -rf "$OUT"' EXIT

run_one() {
  local mode="$1" slice_sv="$2" tag="$3" ops="$4"
  local d="$OUT/${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module l3_wave2_tb -GRAND_OPS="$ops" -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/memsys/l3_cache/l3_pkg.sv" \
    "$ROOT/rtl/memsys/l3_cache/l3_data_sram.sv" \
    "$ROOT/rtl/memsys/l3_cache/l3_stream_pf.sv" \
    "$slice_sv" \
    "$ROOT/rtl/memsys/l3_cache/l3_cache.sv" \
    "$TDIR/l3_wave2_tb.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vl3_wave2_tb"
}

echo "=== [1/2] l3_wave2_tb sim mode (--assert --x-initial unique, RAND_OPS=$RAND_OPS) ==="
run_one sim "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" good "$RAND_OPS"

echo "=== [2/2] l3_wave2_tb synth mode (-DSYNTHESIS --x-initial unique, RAND_OPS=$RAND_OPS) ==="
run_one synth "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" good "$RAND_OPS"

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== Fault-Injection 1: corrupt 4-quadrant dp3_qdata_q capture (expect rc!=0) ==="
  cp "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" "$OUT/slice_f1.sv"
  sed -i 's/qcap_data\[q\] = data_rdata\[{2'\''(q), qcap_way\[1:0\]}\];/qcap_data[q] = data_rdata[{2'\''(q), qcap_way[1:0]}] ^ 512'\''d1;/' "$OUT/slice_f1.sv"
  if run_one sim "$OUT/slice_f1.sv" f1 200 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: Fault-Injection 1 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 1 caught (rc=1): $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== Fault-Injection 2: break Dirty BYPASS_WR RMW byte merge (expect rc!=0) ==="
  cp "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" "$OUT/slice_f2.sv"
  sed -i 's/rmw_merged\[b \* 8 +: 8\] = ev_wstrb_q\[b\] ? ev_wdata_q\[b \* 8 +: 8\] : rmw_old_data\[b \* 8 +: 8\];/rmw_merged[b * 8 +: 8] = rmw_old_data[b * 8 +: 8];/' "$OUT/slice_f2.sv"
  if run_one sim "$OUT/slice_f2.sv" f2 200 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: Fault-Injection 2 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 2 caught (rc=1): $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== Fault-Injection 3: delay .LS wakeup (remove rd_push_v from data_active -> expect SVA rc!=0) ==="
  cp "$ROOT/rtl/memsys/l3_cache/l3_slice.sv" "$OUT/slice_f3.sv"
  sed -i 's/data_active = rd_push_v || wr_push_v || pf_push_v || dn_r_hs ||/data_active = wr_push_v || pf_push_v || dn_r_hs ||/' "$OUT/slice_f3.sv"
  if run_one sim "$OUT/slice_f3.sv" f3 200 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: Fault-Injection 3 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 3 caught (rc=1): $(grep -m1 -E 'FAIL|Assertion|assert' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi
fi

echo "ALL L3 WAVE-2 TESTS PASSED"
