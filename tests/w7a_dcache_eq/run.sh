#!/usr/bin/env bash
# Wave 7 W7-A unit equivalence + fault-injection suite:
#   1) tb_arr_pf_eq (50k cyc sim+synth): dcache_arr S2 rd_valid/rd_pf parity vs golden S1-registered + pfc_clr model
#   2) tb_pf_reqq_eq (50k cyc sim+synth): dcache_pf reqq dedup + late head_taken corner-case stress
#   3) dcache_pf_eq (100k cyc x 2 seeds, sim+synth): Timely-Berti dcache_pf.sv vs trace-model DataPrefetcher.h
#   4) 4 targeted fault injections:
#      - FI-1 (dcache_pf): drop ~head_oh from dup_t1
#      - FI-2 (dcache_pf): drop wr_t1 from q_wr_en
#      - FI-3 (dcache_arr): corrupt rd_pf[k] output
#      - FI-4 (dcache_arr): corrupt rd_valid[k] output
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/w7a_dcache_eq"
TM_DIR=${TM_DIR:-$(cd "$ROOT/../trace-model" 2>/dev/null && pwd || true)}
if [ -z "$TM_DIR" ] || [ ! -f "$TM_DIR/MemSubSystem/include/DataPrefetcher.h" ]; then
  echo "ERROR: Set TM_DIR to trace-model checkout containing DataPrefetcher.h" >&2
  exit 1
fi
OUT=${OUT:-/tmp/test_w7a_dcache_eq_$$}
JOBS=${JOBS:-4}
WITH_FAULTS="1"
for arg in "$@"; do
  [ "$arg" = "--no-faults" ] && WITH_FAULTS="0"
done
trap 'rm -rf "$OUT"' EXIT

run_arr() {
  local mode="$1" arr_sv="$2" tag="$3"
  local d="$OUT/arr_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_arr_pf_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$arr_sv" \
    "$TDIR/tb_arr_pf_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_arr_pf_eq"
}

run_pf_reqq() {
  local mode="$1" pf_sv="$2" tag="$3"
  local d="$OUT/reqq_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_pf_reqq_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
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
    "$pf_sv" \
    "$TDIR/tb_pf_reqq_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_pf_reqq_eq"
}

ARR="$ROOT/rtl/memsys/dcache/dcache_arr.sv"
PF="$ROOT/rtl/memsys/dcache/dcache_pf.sv"

for mode in sim synth; do
  echo "=== [dcache_arr S2 rd_valid/rd_pf eq ($mode)] ==="
  run_arr "$mode" "$ARR" good
  echo "=== [dcache_pf reqq dedup/head_taken eq ($mode)] ==="
  run_pf_reqq "$mode" "$PF" good
done

echo "=== [dcache_pf_eq (100k x 2 seeds x sim+synth + built-in FI)] ==="
TM_DIR="$TM_DIR" bash "$ROOT/tests/dcache_pf_eq/run.sh" 100000 "sim synth"

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== FI-1: drop ~head_oh from dup_t1 in dcache_pf (expect rc!=0) ==="
  cp "$PF" "$OUT/pf_f1.sv"
  sed -i 's/dup_t1     = |(occ_t0 & ~head_oh & eq_line);/dup_t1     = |(occ_t0 \& eq_line);/' "$OUT/pf_f1.sv"
  if run_pf_reqq sim "$OUT/pf_f1.sv" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: FI-1 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-1 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== FI-2: drop wr_t1 from q_wr_en in dcache_pf (expect rc!=0) ==="
  cp "$PF" "$OUT/pf_f2.sv"
  sed -i 's/q_wr_en    = wr_t0 | ({QD{head_taken}} & wr_t1);/q_wr_en    = wr_t0;/' "$OUT/pf_f2.sv"
  if run_pf_reqq sim "$OUT/pf_f2.sv" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: FI-2 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-2 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== FI-3: corrupt rd_pf[k] in dcache_arr (expect rc!=0) ==="
  cp "$ARR" "$OUT/arr_f3.sv"
  sed -i 's/rd_pf\[k\] = p_by_c\[rc\];/rd_pf[k] = p_by_c[rc] ^ 4'\''b0001;/' "$OUT/arr_f3.sv"
  if run_arr sim "$OUT/arr_f3.sv" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: FI-3 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-3 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi

  echo "=== FI-4: corrupt rd_valid[k] in dcache_arr (expect rc!=0) ==="
  cp "$ARR" "$OUT/arr_f4.sv"
  sed -i 's/rd_valid\[k\] = v_by_c\[rc\];/rd_valid[k] = v_by_c[rc] \& 4'\''b0111;/' "$OUT/arr_f4.sv"
  if run_arr sim "$OUT/arr_f4.sv" f4 > "$OUT/f4.log" 2>&1; then
    echo "FAIL: FI-4 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-4 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f4.log" || tail -n 1 "$OUT/f4.log")"
  fi

  echo "=== FI-5: drop lo_any carry-select in dcache_pf_tstride S2 (expect rc!=0) ==="
  TS="$ROOT/rtl/memsys/dcache/dcache_pf_tstride.sv"
  cp "$TS" "$OUT/ts_f5.sv"
  sed -i 's/ts      = hi_ovf ? 6'\''(MAX_LA) : (lo_any ? ts_c1 : ts_c0);/ts      = hi_ovf ? 6'\''(MAX_LA) : ts_c0;/' "$OUT/ts_f5.sv"
  d="$OUT/ts_f5_sim"; rm -rf "$d"; mkdir -p "$d"
  verilator --cc --exe --build -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style --x-initial unique --assert \
    --top-module dcache_pf -Mdir "$d/obj" \
    -CFLAGS "-std=c++2a -O2 -DXLEN=64 -DRVC=1 -I$TM_DIR/include -I$TM_DIR/back-end/include -I$TM_DIR/MemSubSystem/include" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_hist.sv" "$ROOT/rtl/memsys/dcache/dcache_pf_berti_tab.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_gen.sv" "$OUT/ts_f5.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf.sv" "$ROOT/tests/dcache_pf_eq/tb_dcache_pf_eq.cpp" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; exit 2; }
  if "$d/obj/Vdcache_pf" 100000 0x123456789abcdef0 > "$OUT/f5.log" 2>&1; then
    echo "FAIL: FI-5 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-5 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f5.log" || tail -n 1 "$OUT/f5.log")"
  fi
fi

echo "ALL W7-A UNIT EQ + 5/5 FAULT INJECTIONS PASSED"
