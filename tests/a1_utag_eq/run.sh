#!/usr/bin/env bash
# Directed unit & race verification for A1 L1D 10-bit utag Way-Prediction (Scheme A):
#   - sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique) modes
#   - 5 fault-injection checks verifying non-zero rc when:
#       F1: utag_install_unique duplicate clearing on fill is disabled in dcache_arr.sv
#       F2: utag_verify_ok way check is bypassed in dcache_s2_ld.sv
#       F3: utag_byp (anti-ping-pong) path is disabled in dcache_s2_ld.sv
#       F4: wb_fwd_en 1-cycle WB forwarding is disabled in dcache_s2_ld.sv
#       F5: !eff_tlb_ok gating on MSHR/response is broken in dcache_s2_ld.sv
# Usage: run.sh [--with-faults]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/a1_utag_eq"
OUT=${OUT:-/tmp/test_a1_utag_eq_$$}
WITH_FAULTS="0"
for arg in "$@"; do
  [ "$arg" = "--with-faults" ] && WITH_FAULTS="1"
done
JOBS=${JOBS:-4}
trap 'rm -rf "$OUT"' EXIT

run_one() {
  local mode="$1" arr_sv="$2" s2ld_sv="$3" s3ld_sv="$4" tag="$5"
  local d="$OUT/${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_a1_utag_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_hist.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_tab.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_gen.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_tstride.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_wb_find.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_wb.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_swb.sv" \
    "$arr_sv" \
    "$ROOT/rtl/memsys/dcache/dcache_s1.sv" \
    "$s2ld_sv" \
    "$s3ld_sv" \
    "$ROOT/rtl/memsys/dcache/dcache_s2_st.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_s2_fill.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_mshr_alloc.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_mshr.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_resp.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_cover.sv" \
    "$ROOT/rtl/memsys/dcache/dcache.sv" \
    "$TDIR/tb_a1_utag_eq.sv" > "$d/build.log" 2>&1 || {
      [ "$tag" = "clean" ] && tail -n 60 "$d/build.log" >&2
      return 1
    }
  "$d/obj/Vtb_a1_utag_eq" > "$d/sim.log" 2>&1 || {
    [ "$tag" = "clean" ] && cat "$d/sim.log" >&2
    return 1
  }
}

ARR="$ROOT/rtl/memsys/dcache/dcache_arr.sv"
S2LD="$ROOT/rtl/memsys/dcache/dcache_s2_ld.sv"
S3LD="$ROOT/rtl/memsys/dcache/dcache_s3_ld.sv"

echo "=== a1_utag_eq: sim (--assert --x-initial unique) ==="
run_one sim "$ARR" "$S2LD" "$S3LD" clean
cat "$OUT/clean_sim/sim.log"

echo "=== a1_utag_eq: synth (-DSYNTHESIS --x-initial unique) ==="
run_one synth "$ARR" "$S2LD" "$S3LD" clean
cat "$OUT/clean_synth/sim.log"

if [ "$WITH_FAULTS" = "1" ]; then
  mkdir -p "$OUT/fi"
  # F1: Disable utag_install_unique duplicate clearing on fill in dcache_arr.sv
  sed 's/ut_wmask = fw_way_oh | fw_utag_dup;/ut_wmask = fw_way_oh;/' "$ARR" > "$OUT/fi/arr_f1.sv"
  ! diff -q "$ARR" "$OUT/fi/arr_f1.sv" >/dev/null || { echo "FI-1 sed did not match!" >&2; exit 1; }
  if run_one sim "$OUT/fi/arr_f1.sv" "$S2LD" "$S3LD" fi1; then
    echo "FAIL: F1 (broken utag_install_unique) was NOT caught!" >&2; exit 1
  else
    echo "[PASS] FI-1 caught: broken utag_install_unique duplicate clear"
  fi

  # F2: Bypass utag_match way verification in dcache_s3_ld.sv
  sed 's/assign utag_match     = utag_byp_q\[i\] || (utag_v_q\[i\] && (utag_hit_oh_q\[i\] == pa_hit_oh));/assign utag_match     = 1'\''b1;/' "$S3LD" > "$OUT/fi/s3ld_f2.sv"
  ! diff -q "$S3LD" "$OUT/fi/s3ld_f2.sv" >/dev/null || { echo "FI-2 sed did not match!" >&2; exit 1; }
  if run_one synth "$ARR" "$S2LD" "$OUT/fi/s3ld_f2.sv" fi2; then
    echo "FAIL: F2 (bypassed C3 utag_match) was NOT caught!" >&2; exit 1
  else
    echo "[PASS] FI-2 caught: bypassed C3 utag_match way verify"
  fi

  # F3: Disable utag_byp anti-ping-pong path in dcache_s2_ld.sv
  sed 's/assign data_sel_oh      = slot_utag_byp\[i\] ? pa_hit_ff_oh : utag_hit_oh;/assign data_sel_oh      = utag_hit_oh;/' "$S2LD" > "$OUT/fi/s2ld_f3.sv"
  ! diff -q "$S2LD" "$OUT/fi/s2ld_f3.sv" >/dev/null || { echo "FI-3 sed did not match!" >&2; exit 1; }
  if run_one synth "$ARR" "$OUT/fi/s2ld_f3.sv" "$S3LD" fi3; then
    echo "FAIL: F3 (disabled utag_byp) was NOT caught!" >&2; exit 1
  else
    echo "[PASS] FI-3 caught: disabled utag_byp anti-ping-pong"
  fi

  # F4: Disable wb_fwd_en Cycle-3 WB forwarding in dcache_s3_ld.sv
  sed 's/assign wb_fwd_en\[i\]      = normal && !pa_hit_any && (wb_byp || (!prev_fill_same && fr_hit));/assign wb_fwd_en[i]      = 1'\''b0;/' "$S3LD" > "$OUT/fi/s3ld_f4.sv"
  ! diff -q "$S3LD" "$OUT/fi/s3ld_f4.sv" >/dev/null || { echo "FI-4 sed did not match!" >&2; exit 1; }
  if run_one synth "$ARR" "$S2LD" "$OUT/fi/s3ld_f4.sv" fi4; then
    echo "FAIL: F4 (disabled C3 wb_fwd_en) was NOT caught!" >&2; exit 1
  else
    echo "[PASS] FI-4 caught: disabled C3 wb_fwd_en WB forward"
  fi

  # F5: Drop dtlb_ok_q gating in normal in dcache_s3_ld.sv
  sed 's/assign normal         = v_q\[i\] && dtlb_ok_q\[i\] && !rep_q\[i\] && !pf_q\[i\];/assign normal         = v_q[i] && !rep_q[i] && !pf_q[i];/' "$S3LD" > "$OUT/fi/s3ld_f5.sv"
  ! diff -q "$S3LD" "$OUT/fi/s3ld_f5.sv" >/dev/null || { echo "FI-5 sed did not match!" >&2; exit 1; }
  if run_one synth "$ARR" "$S2LD" "$OUT/fi/s3ld_f5.sv" fi5; then
    echo "FAIL: F5 (dropped C3 dtlb_ok_q gating) was NOT caught!" >&2; exit 1
  else
    echo "[PASS] FI-5 caught: dropped C3 dtlb_ok_q gating"
  fi

  echo "ALL 5/5 FAULT INJECTIONS CAUGHT!"
fi
