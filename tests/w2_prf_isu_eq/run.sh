#!/usr/bin/env bash
# Module-level equivalence & directed boundary test for P0-3 (Wall B):
#   1. prf_bank_arb (200k random vectors vs golden)
#   2. isu_wb_gate  (100k random cycles w/ LSU cancel vs golden)
#   3. isu_fp_gate  (100k random cycles w/ LSU cancel vs golden)
#   4. isu directed (div_busy_eff/div_keep rf_cancel vs LSU cancel, wb_gate rf_cancel cut)
# Runs both sim and -DSYNTHESIS modes, plus 4 fault-injection checks (each verified rc!=0), in parallel.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_w2_prf_isu_eq}"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
[ "$JOBS" -gt 16 ] && JOBS=16
BJOBS=$(( JOBS / 2 )); [ "$BJOBS" -lt 4 ] && BJOBS=4

FILES=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_util_pkg.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_pick_k.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/isu/isu_pkg.sv"
  "$ROOT/rtl/backend/isu/isu_age_matrix.sv"
  "$ROOT/rtl/backend/isu/isu_alloc_chain.sv"
  "$ROOT/rtl/backend/isu/isu_fp_gate.sv"
  "$ROOT/rtl/backend/isu/isu_iq_select.sv"
  "$ROOT/rtl/backend/isu/isu_iq_store.sv"
  "$ROOT/rtl/backend/isu/isu_iq.sv"
  "$ROOT/rtl/backend/isu/isu_wake_bus.sv"
  "$ROOT/rtl/backend/isu/isu_wake_compact.sv"
  "$ROOT/rtl/backend/isu/isu_wake_iter.sv"
  "$ROOT/rtl/backend/isu/isu_wake_mul.sv"
  "$ROOT/rtl/backend/isu/isu_wake_src.sv"
  "$ROOT/rtl/backend/isu/isu_wb_gate.sv"
  "$ROOT/rtl/backend/isu/isu.sv"
  "$ROOT/rtl/backend/prf/prf_bank_arb.sv"
  "$ROOT/tests/w2_prf_isu_eq/eq_top.sv"
)

build_and_run() {
  local tag="$1"
  local expect_rc="$2"
  shift 2
  local d="$OUT/$tag"
  rm -rf "$d" && mkdir -p "$d"
  verilator --binary -j "$BJOBS" --x-initial unique --assert -Wno-fatal -Wno-lint -Wno-style \
    "$@" --top-module eq_top -Mdir "$d/obj" "${FILES[@]}" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 1; }
  set +e
  "$d/obj/Veq_top" > "$d/run.log" 2>&1
  local rc=$?
  set -e
  {
    echo "[$tag] rc=$rc (expected=$expect_rc)"
    cat "$d/run.log"
  } > "$d/summary.log"
  if [ "$expect_rc" = "0" ]; then
    [ "$rc" -eq 0 ]
  else
    [ "$rc" -ne 0 ]
  fi
}

echo "=== w2_prf_isu_eq: launching sim, synth, and fi_1..4 in parallel ==="
PIDS=()
TAGS=(sim synth fi_1 fi_2 fi_3 fi_4)
build_and_run sim   0 & PIDS+=($!)
build_and_run synth 0 -DSYNTHESIS & PIDS+=($!)
for fi in 1 2 3 4; do
  build_and_run "fi_${fi}" 1 -DFAULT_INJECT="${fi}" -GNVEC_ARB=200 -GNCYC_WB=600 -GNCYC_FP=600 & PIDS+=($!)
done

FAIL=0
for i in "${!PIDS[@]}"; do
  if ! wait "${PIDS[$i]}"; then
    echo "FAILED_JOB: ${TAGS[$i]}"
    FAIL=1
  fi
done
for tag in "${TAGS[@]}"; do
  [ -f "$OUT/$tag/summary.log" ] && cat "$OUT/$tag/summary.log"
done
[ "$FAIL" -eq 0 ]
echo "ALL_W2_PRF_ISU_EQ_PASS"
