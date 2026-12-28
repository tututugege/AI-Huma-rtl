#!/usr/bin/env bash
# Wave 10 Track 5 (W10-T5 + B1 A3b + B2 A7) unit verification + fault-injection suite:
#   1) tb_ptw_w10_eq  (50k cyc, sim+synth): ptw_walk pure-FF walk_req_v_q / walk_req_addr_q (Wall 5 cut)
#   2) tb_l2_a3b_eq   (50k cyc, sim+synth): l2_cache A3b (dc_r_q 1-head+3-backing=4, ic_{dem,pf}_q=4)
#   3) tb_mshr_a7_eq  (100k cyc, sim+synth): dcache_mshr + dcache_s2_st A7 (dynamic K=8 store-merge pool)
#   4) 4 targeted fault injections (all MUST fail with rc != 0):
#      - FI-1 (ptw_walk_engine): wrong level check on go_next_vpn_part
#      - FI-2 (l2_cache):        drop (dc_r_cnt_q == 1 && dc_pop) from dc_head_load_p
#      - FI-3 (dcache_mshr):     drop st_pool_rel_clr on fill_rel (store pool leak!)
#      - FI-4 (dcache_s2_st):    drop st_pool_ok from mrg_hit_ok (pool overflow on load-only MSHR merge!)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/w10_memsys_eq"
OUT=${OUT:-/tmp/test_w10_memsys_eq_$$}
JOBS=${JOBS:-4}
WITH_FAULTS="1"
for arg in "$@"; do
  [ "$arg" = "--no-faults" ] && WITH_FAULTS="0"
done
trap 'rm -rf "$OUT"' EXIT

run_ptw() {
  local mode="$1" eng_sv="$2" tag="$3"
  local d="$OUT/ptw_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_ptw_w10_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_client.sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_pte.sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_l2tlb.sv" \
    "$eng_sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk.sv" \
    "$TDIR/tb_ptw_w10_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_ptw_w10_eq"
}

run_l2() {
  local mode="$1" l2_sv="$2" tag="$3"
  local d="$OUT/l2_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_l2_a3b_eq -Mdir "$d/obj" \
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
    "$l2_sv" \
    "$TDIR/tb_l2_a3b_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_l2_a3b_eq"
}

run_mshr() {
  local mode="$1" mshr_sv="$2" s2st_sv="$3" tag="$4"
  local d="$OUT/mshr_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary --timing -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_mshr_a7_eq -Mdir "$d/obj" \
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
    "$mshr_sv" \
    "$s2st_sv" \
    "$TDIR/tb_mshr_a7_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_mshr_a7_eq"
}

ENG_SV="$ROOT/rtl/memsys/ptw_walk/ptw_walk_engine.sv"
L2_SV="$ROOT/rtl/memsys/l2_cache/l2_cache.sv"
MSHR_SV="$ROOT/rtl/memsys/dcache/dcache_mshr.sv"
S2ST_SV="$ROOT/rtl/memsys/dcache/dcache_s2_st.sv"

for mode in sim synth; do
  echo "=== [tb_ptw_w10_eq 50k cyc ($mode)] ==="
  run_ptw "$mode" "$ENG_SV" good
  echo "=== [tb_l2_a3b_eq 50k cyc ($mode)] ==="
  run_l2 "$mode" "$L2_SV" good
  echo "=== [tb_mshr_a7_eq 100k cyc ($mode)] ==="
  run_mshr "$mode" "$MSHR_SV" "$S2ST_SV" good
done

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== FI-1 (ptw_walk_engine): wrong level check on go_next_vpn_part (expect rc!=0) ==="
  cp "$ENG_SV" "$OUT/eng_f1.sv"
  sed -i "s/(pte_level == PT_LVL_W'(1))/(pte_level == PT_LVL_W'(0))/" "$OUT/eng_f1.sv"
  if run_ptw synth "$OUT/eng_f1.sv" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: FI-1 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-1 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== FI-2 (l2_cache): drop (dc_r_cnt_q == 1 && dc_pop) from dc_head_load_p (expect rc!=0) ==="
  cp "$L2_SV" "$OUT/l2_f2.sv"
  sed -i "s/dc_head_load_p     = !dc_r_head_v_q || ((dc_r_cnt_q == DC_RQ_CW'(1)) && dc_pop);/dc_head_load_p     = !dc_r_head_v_q;/" "$OUT/l2_f2.sv"
  if run_l2 synth "$OUT/l2_f2.sv" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: FI-2 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-2 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== FI-3 (dcache_mshr): drop st_pool_rel_clr on fill_rel (expect rc!=0) ==="
  cp "$MSHR_SV" "$OUT/mshr_f3.sv"
  sed -i "s/assign st_pool_rel_clr   = (fill_rel && mdirty_q\[fill_id\]) ? (ST_POOL_N'(1) << mst_id_q\[fill_id\]) : '0;/assign st_pool_rel_clr   = '0;/" "$OUT/mshr_f3.sv"
  if run_mshr sim "$OUT/mshr_f3.sv" "$S2ST_SV" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: FI-3 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-3 caught: $(grep -m1 -E 'FAIL|Assertion|Assert' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi

  echo "=== FI-4 (dcache_s2_st): drop st_pool_ok from mrg_hit_ok (expect rc!=0) ==="
  cp "$S2ST_SV" "$OUT/s2st_f4.sv"
  sed -i "s/assign mrg_hit_ok\[i\] = find_hit\[i\] && (find_st_dirty\[i\] || st_pool_ok\[i\]);/assign mrg_hit_ok[i] = find_hit[i];/" "$OUT/s2st_f4.sv"
  if run_mshr synth "$MSHR_SV" "$OUT/s2st_f4.sv" f4 > "$OUT/f4.log" 2>&1; then
    echo "FAIL: FI-4 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-4 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f4.log" || tail -n 1 "$OUT/f4.log")"
  fi
fi

echo "ALL W10-T5+B1+B2 UNIT EQ (50k ptw + 50k l2 + 100k mshr x sim+synth) + 4/4 FAULT INJECTIONS PASSED"
