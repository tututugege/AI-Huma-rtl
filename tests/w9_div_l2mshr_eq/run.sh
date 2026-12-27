#!/usr/bin/env bash
# Wave 9 T6 + T7 equivalence + fault-injection suite:
#   1) tb_div_eq      (500k+ ops, sim+synth): div_core T6 (parallel CSA+CPA + pre-negation) vs frozen 8add1a7 + RV64M golden
#   2) tb_mshr_eq     (100k cyc, sim+synth):  dcache_mshr T7 (decoupled send_base_q + best1/best2) vs frozen 8add1a7
#   3) tb_l2_dc_r_eq  (50k cyc, sim+synth):   l2_cache T7 (dc_r_head_v_q / dc_r_head_id_q / dc_r_head_data_q) vs frozen 8add1a7
#   4) 4 targeted fault injections (all MUST fail with non-zero rc):
#      - FI-1 (div_core):    drop +2 constant (k2) in w_plus_signed
#      - FI-2 (div_core):    use logical >> instead of arithmetic >>> on w_sel
#      - FI-3 (dcache_mshr): drop acc_hits_best1 mux
#      - FI-4 (l2_cache):    drop (dc_r_cnt_q == 5'd1 && dc_pop) from dc_head_load_p
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/w9_div_l2mshr_eq"
OUT=${OUT:-/tmp/test_w9_div_l2mshr_eq_$$}
JOBS=${JOBS:-8}
NRAND=${NRAND:-500000}
WITH_FAULTS="1"
for arg in "$@"; do
  [ "$arg" = "--no-faults" ] && WITH_FAULTS="0"
done
trap 'rm -rf "$OUT"' EXIT

run_div() {
  local mode="$1" dut_sv="$2" tag="$3" nrand="$4"
  local d="$OUT/div_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique -GNRAND="$nrand")
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_div_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/backend/exu_fu/fp_arith_pkg.sv" \
    "$TDIR/ref_div_core.sv" \
    "$dut_sv" \
    "$TDIR/tb_div_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_div_eq"
}

run_mshr() {
  local mode="$1" dut_sv="$2" tag="$3"
  local d="$OUT/mshr_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_mshr_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_mshr_alloc.sv" \
    "$TDIR/ref_dcache_mshr.sv" \
    "$dut_sv" \
    "$TDIR/tb_mshr_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_mshr_eq"
}

run_l2() {
  local mode="$1" dut_sv="$2" tag="$3"
  local d="$OUT/l2_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_l2_dc_r_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_pkg.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_pfq.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bop.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bingo.sv" \
    "$ROOT/rtl/memsys/l2_cache/l2_bank.sv" \
    "$TDIR/ref_l2_cache.sv" \
    "$dut_sv" \
    "$TDIR/tb_l2_dc_r_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_l2_dc_r_eq"
}

DIV_SV="$ROOT/rtl/backend/exu_fu/div_core.sv"
MSHR_SV="$ROOT/rtl/memsys/dcache/dcache_mshr.sv"
L2_SV="$ROOT/rtl/memsys/l2_cache/l2_cache.sv"

for mode in sim synth; do
  echo "=== [tb_div_eq ${NRAND}+ ops ($mode)] ==="
  run_div "$mode" "$DIV_SV" good "$NRAND"
  echo "=== [tb_mshr_eq 100k cyc ($mode)] ==="
  run_mshr "$mode" "$MSHR_SV" good
  echo "=== [tb_l2_dc_r_eq 50k cyc ($mode)] ==="
  run_l2 "$mode" "$L2_SV" good
done

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== FI-1 (div_core): drop +2 constant k2 in w_plus_signed (expect rc!=0) ==="
  cp "$DIV_SV" "$OUT/div_f1.sv"
  sed -i "s/k2      = neg_r_q ? RW'(2) : '0;/k2      = '0;/" "$OUT/div_f1.sv"
  if run_div synth "$OUT/div_f1.sv" f1 5000 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: FI-1 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-1 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== FI-2 (div_core): logical >> instead of arithmetic >>> on w_sel (expect rc!=0) ==="
  cp "$DIV_SV" "$OUT/div_f2.sv"
  sed -i 's/rem_fin      = W'\''(\$signed(w_sel) >>> lz_b_q);/rem_fin      = W'\''(w_sel >> lz_b_q);/' "$OUT/div_f2.sv"
  if run_div synth "$OUT/div_f2.sv" f2 5000 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: FI-2 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-2 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== FI-3 (dcache_mshr): drop acc_hits_best1 mux (expect rc!=0) ==="
  cp "$MSHR_SV" "$OUT/mshr_f3.sv"
  sed -i 's/assign ax_req_valid   = acc_hits_best1 ? best2_v    : best1_v;/assign ax_req_valid   = best1_v;/' "$OUT/mshr_f3.sv"
  if run_mshr synth "$OUT/mshr_f3.sv" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: FI-3 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-3 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi

  echo "=== FI-4 (l2_cache): drop (dc_r_cnt_q == 5'd1 && dc_pop) from dc_head_load_p (expect rc!=0) ==="
  cp "$L2_SV" "$OUT/l2_f4.sv"
  sed -i "s/dc_head_load_p     = !dc_r_head_v_q || ((dc_r_cnt_q == 5'd1) && dc_pop);/dc_head_load_p     = !dc_r_head_v_q;/" "$OUT/l2_f4.sv"
  if run_l2 synth "$OUT/l2_f4.sv" f4 > "$OUT/f4.log" 2>&1; then
    echo "FAIL: FI-4 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-4 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f4.log" || tail -n 1 "$OUT/f4.log")"
  fi
fi

echo "ALL W9 T6+T7 UNIT EQ (500k+ div ops + 100k mshr cyc + 50k l2 cyc x sim+synth) + 4/4 FAULT INJECTIONS PASSED"
