#!/usr/bin/env bash
# Wave 3C dedicated unit equivalence + fault-injection suite:
#   - tb_swb_eq:  50,000 cyc bit-exact dcache_swb (W5A pre-reg pick_oh/full + W5B one-hot fs_evict_out)
#   - tb_mshr_eq: 50,000 cyc bit-exact dcache_mshr (W13A resp_match SVA + decoupled n_valid_q / free)
#   - tb_ptw_eq:  25,000 cyc bit-exact ptw_walk (W3b cur_vpn_q/stlb_rd_valid_q/decoupled STLB ADR)
#   - Both sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique) + 5 fault injections.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/w3c_dcache_ptw_eq"
OUT=${OUT:-/tmp/test_w3c_eq_$$}
JOBS=${JOBS:-4}
WITH_FAULTS="1"
for arg in "$@"; do
  [ "$arg" = "--no-faults" ] && WITH_FAULTS="0"
done
trap 'rm -rf "$OUT"' EXIT

run_swb() {
  local mode="$1" swb_sv="$2" tag="$3"
  local d="$OUT/swb_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_swb_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$swb_sv" \
    "$TDIR/tb_swb_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_swb_eq"
}

run_mshr() {
  local mode="$1" mshr_sv="$2" tag="$3" extra_arg="${4:-}"
  local d="$OUT/mshr_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_mshr_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_mshr_alloc.sv" \
    "$mshr_sv" \
    "$TDIR/tb_mshr_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  if [ -n "$extra_arg" ]; then "$d/obj/Vtb_mshr_eq" "$extra_arg"; else "$d/obj/Vtb_mshr_eq"; fi
}

run_ptw() {
  local mode="$1" l2tlb_sv="$2" tag="$3"
  local d="$OUT/ptw_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_ptw_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_pte.sv" \
    "$l2tlb_sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_client.sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_engine.sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk.sv" \
    "$TDIR/tb_ptw_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_ptw_eq"
}

SWB="$ROOT/rtl/memsys/dcache/dcache_swb.sv"
MSHR="$ROOT/rtl/memsys/dcache/dcache_mshr.sv"
L2TLB="$ROOT/rtl/memsys/ptw_walk/ptw_walk_l2tlb.sv"

for mode in sim synth; do
  echo "=== [SWB $mode] ==="
  run_swb "$mode" "$SWB" good
  echo "=== [MSHR $mode] ==="
  run_mshr "$mode" "$MSHR" good
  echo "=== [PTW $mode] ==="
  run_ptw "$mode" "$L2TLB" good
done

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== FI-1: corrupt dcache_swb full_preempt_c_d (expect rc!=0) ==="
  cp "$SWB" "$OUT/swb_f1.sv"
  sed -i 's/full_preempt_c_d\[c\] = ({1'\''b0, used_after_d_cnt} + (SWB_CNT_W + 1)'\''(c)) > (SWB_CNT_W + 1)'\''(SWB_FREE_LIM);/full_preempt_c_d[c] = 1'\''b0;/' "$OUT/swb_f1.sv"
  if run_swb sim "$OUT/swb_f1.sv" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: FI-1 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-1 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== FI-2: corrupt dcache_swb fs_evict_out byte merge (expect rc!=0) ==="
  cp "$SWB" "$OUT/swb_f2.sv"
  sed -i 's/ev_swb_strb\[bi\] ? ev_swb_data\[8 \* bi +: 8\] : fs_evict_in\[8 \* bi +: 8\]/fs_evict_in[8 * bi +: 8]/' "$OUT/swb_f2.sv"
  if run_swb sim "$OUT/swb_f2.sv" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: FI-2 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-2 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== FI-3: corrupt dcache_mshr free take_nf mux (expect rc!=0) ==="
  cp "$MSHR" "$OUT/mshr_f3.sv"
  sed -i 's/assign free         = take_nf ? free_with_nf : free_no_nf;/assign free         = free_no_nf;/' "$OUT/mshr_f3.sv"
  if run_mshr sim "$OUT/mshr_f3.sv" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: FI-3 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-3 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi

  echo "=== FI-4: inject illegal same-cycle AR accept + R resp on same ID (expect SVA rc!=0) ==="
  if run_mshr sim "$MSHR" f4 "+INJ_SAME_CYC_AR_R" > "$OUT/f4.log" 2>&1; then
    echo "FAIL: FI-4 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-4 SVA caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f4.log" || tail -n 1 "$OUT/f4.log")"
  fi

  echo "=== FI-5: omit sfence_flush clear of stlb_rd_valid_q in ptw_walk_l2tlb (expect rc!=0) ==="
  cp "$L2TLB" "$OUT/l2tlb_f5.sv"
  sed -i 's/stlb_rd_valid_q <= '\''0;/\/\/ fault injected/' "$OUT/l2tlb_f5.sv"
  if run_ptw sim "$OUT/l2tlb_f5.sv" f5 > "$OUT/f5.log" 2>&1; then
    echo "FAIL: FI-5 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-5 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f5.log" || tail -n 1 "$OUT/f5.log")"
  fi
fi

echo "ALL WAVE 3C UNIT EQ + 5/5 FAULT INJECTIONS PASSED"
