#!/usr/bin/env bash
# Dedicated unit equivalence & fault-injection test for Wave 3A (W1, W11, W12):
#   - icache_ctl (50k random cycles vs golden + W11 SVA + W1 dc_req decoupling)
#   - icache_fdip (50k random cycles vs golden + W12 P0/P1(pk_chk_q)/P2 pipeline)
# Runs both normal sim and -DSYNTHESIS modes, plus 4 fault-injection checks (each verified rc!=0).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_w3a_icache_eq}"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}"
[ "$JOBS" -gt 16 ] && JOBS=16
BJOBS=$(( JOBS / 2 )); [ "$BJOBS" -lt 4 ] && BJOBS=4

FILES=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$ROOT/rtl/frontend/icache/icache_pkg.sv"
  "$ROOT/rtl/frontend/icache/icache_txn.sv"
  "$ROOT/rtl/frontend/icache/icache_probe.sv"
  "$ROOT/rtl/frontend/icache/icache_idle.sv"
  "$ROOT/rtl/frontend/icache/icache_swap.sv"
  "$ROOT/rtl/frontend/icache/icache_slot.sv"
  "$ROOT/rtl/frontend/icache/icache_kill.sv"
  "$ROOT/rtl/frontend/icache/icache_ctl.sv"
  "$ROOT/rtl/frontend/icache/icache_fdip.sv"
  "$ROOT/tests/w3a_icache_eq/eq_top.sv"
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
build_and_run fi_w11_mrr   1 -DFAULT_W11_MRR & pids+=($!)
build_and_run fi_w1_dcreq  1 -DFAULT_W1_DCREQ & pids+=($!)
build_and_run fi_w12_pkchk 1 -DFAULT_W12_PKCHK & pids+=($!)
build_and_run fi_w12_arr   1 -DFAULT_W12_ARR & pids+=($!)

rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
for t in sim synthesis fi_w11_mrr fi_w1_dcreq fi_w12_pkchk fi_w12_arr; do
  cat "$OUT/$t/summary.log"
done
exit "$rc"
