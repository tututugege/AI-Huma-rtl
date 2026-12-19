#!/usr/bin/env bash
# Dedicated unit equivalence & fault-injection test for Wave 4 Track W4-A (W4-1, W4-2, W4-9, W4-10):
#   - W4-1 : ftq_ptr (50k random FTQ ring cycles vs serial golden)
#   - W4-2 : bpu_sc_hist (50k random cycles vs golden)
#   - W4-9 : inst_fifo (write-side pre-decode) + front_head_fix (50k random cycles vs raw golden)
#   - W4-10: ftq_pc (1-entry ifu_head_pc_q cache, 50k random cycles vs golden mem_q[ifu_ptr].pc0)
# Runs normal sim, -DSYNTHESIS, and 4 fault-injection checks (each verified rc!=0).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_w4a_fe_eq}"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
[ "$JOBS" -gt 16 ] && JOBS=16
BJOBS=$(( JOBS / 2 )); [ "$BJOBS" -lt 4 ] && BJOBS=4

FILES=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/frontend/bpu/bpu_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_stage_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_types_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_sc_hist.sv"
  "$ROOT/rtl/frontend/front_pkg.sv"
  "$ROOT/rtl/frontend/rvc_expand.sv"
  "$ROOT/rtl/frontend/predecode_lane.sv"
  "$ROOT/rtl/frontend/inst_fifo.sv"
  "$ROOT/rtl/frontend/front_head_fix.sv"
  "$ROOT/rtl/backend/ftq_ibuf/ftq_ibuf_pkg.sv"
  "$ROOT/rtl/backend/ftq_ibuf/ftq_ptr.sv"
  "$ROOT/rtl/backend/ftq_ibuf/ftq_pc.sv"
  "$ROOT/tests/w4a_fe_eq/eq_top.sv"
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

rm -rf "$OUT" && mkdir -p "$OUT"
pids=()
build_and_run sim        0 & pids+=($!)
build_and_run synthesis  0 -DSYNTHESIS & pids+=($!)
build_and_run fi_w4_1    1 -DFAULT_W4_1 & pids+=($!)
build_and_run fi_w4_2    1 -DFAULT_W4_2 & pids+=($!)
build_and_run fi_w4_9    1 -DFAULT_W4_9 & pids+=($!)
build_and_run fi_w4_10   1 -DFAULT_W4_10 & pids+=($!)

rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
for t in sim synthesis fi_w4_1 fi_w4_2 fi_w4_9 fi_w4_10; do
  cat "$OUT/$t/summary.log"
done
exit "$rc"
