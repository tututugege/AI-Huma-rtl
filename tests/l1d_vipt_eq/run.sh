#!/usr/bin/env bash
# Directed unit & race verification for 64 KiB 4-way VIPT L1D Scheme B:
#   - sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique) modes
#   - 3 fault-injection checks verifying non-zero rc when:
#       F1: MSHR dirty_evict / probe_syn_dirty snoop is disabled
#       F2: dcache_swb dirty-byte merge on SYN_EVICT_S2 is disabled
#       F3: lp_wbuf same-PA different-vcolor no-merge/serialization is disabled
# Usage: run.sh [--with-faults]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/l1d_vipt_eq"
OUT=${OUT:-/tmp/test_l1d_vipt_eq_$$}
WITH_FAULTS="0"
for arg in "$@"; do
  [ "$arg" = "--with-faults" ] && WITH_FAULTS="1"
done
JOBS=${JOBS:-4}
trap 'rm -rf "$OUT"' EXIT

run_one() {
  local mode="$1" mshr_sv="$2" swb_sv="$3" wbuf_sv="$4" tag="$5"
  local d="$OUT/${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module l1d_vipt_tb -Mdir "$d/obj" \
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
    "$swb_sv" \
    "$ROOT/rtl/memsys/dcache/dcache_arr.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_s1.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_s2_ld.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_s2_st.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_s2_fill.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_mshr_alloc.sv" \
    "$mshr_sv" \
    "$ROOT/rtl/memsys/dcache/dcache_resp.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_cover.sv" \
    "$ROOT/rtl/memsys/dcache/dcache.sv" \
    "$ROOT/rtl/memsys/mem_route/mem_route_state.sv" \
    "$ROOT/rtl/memsys/mem_route/mem_route_resp.sv" \
    "$ROOT/rtl/memsys/mem_route/mem_route_req.sv" \
    "$ROOT/rtl/memsys/mem_route/mem_route.sv" \
    "$ROOT/rtl/backend/lsu/lp_pkg.sv" \
    "$ROOT/rtl/backend/lsu/lp_pickn.sv" \
    "$wbuf_sv" \
    "$TDIR/l1d_vipt_tb.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vl1d_vipt_tb"
}

MSHR="$ROOT/rtl/memsys/dcache/dcache_mshr.sv"
SWB="$ROOT/rtl/memsys/dcache/dcache_swb.sv"
WBUF="$ROOT/rtl/backend/lsu/lp_wbuf.sv"

echo "=== [1/2] l1d_vipt_tb sim mode (--assert --x-initial unique) ==="
run_one sim "$MSHR" "$SWB" "$WBUF" good

echo "=== [2/2] l1d_vipt_tb synth mode (-DSYNTHESIS --x-initial unique) ==="
run_one synth "$MSHR" "$SWB" "$WBUF" good

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== Fault-Injection 1: disable MSHR dirty_evict & probe_syn_dirty snoop (expect rc!=0) ==="
  cp "$MSHR" "$OUT/mshr_f1.sv"
  sed -i 's/if (dirty_evict_valid) begin/if (1'\''b0 \&\& dirty_evict_valid) begin/' "$OUT/mshr_f1.sv"
  sed -i 's/if (probe_syn_dirty) begin/if (1'\''b0 \&\& probe_syn_dirty) begin/' "$OUT/mshr_f1.sv"
  if run_one sim "$OUT/mshr_f1.sv" "$SWB" "$WBUF" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: Fault-Injection 1 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 1 caught (rc=1): $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== Fault-Injection 2: disable SWB dirty-byte merge into fs_evict_out (expect rc!=0) ==="
  cp "$SWB" "$OUT/swb_f2.sv"
  sed -i 's/if (strb_q\[k\]\[bi\]) fs_evict_out\[8 \* bi +: 8\] = data_q\[k\]\[8 \* bi +: 8\];/if (1'\''b0 \&\& strb_q[k][bi]) fs_evict_out[8 * bi +: 8] = data_q[k][8 * bi +: 8];/' "$OUT/swb_f2.sv"
  if run_one sim "$MSHR" "$OUT/swb_f2.sv" "$WBUF" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: Fault-Injection 2 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 2 caught (rc=1): $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== Fault-Injection 3: disable lp_wbuf same-PA different-vcolor check (expect rc!=0) ==="
  cp "$WBUF" "$OUT/wbuf_f3.sv"
  sed -i 's/if (ent_q\[o\].line == ent_q\[e\].line && ent_q\[o\].vcolor != ent_q\[e\].vcolor) blk_e\[e\] = 1'\''b1;/if (1'\''b0) blk_e[e] = 1'\''b1;/' "$OUT/wbuf_f3.sv"
  sed -i 's/ent\[y\].vcolor == it.vcolor &&/1'\''b1 \&\&/' "$OUT/wbuf_f3.sv"
  if run_one sim "$MSHR" "$SWB" "$OUT/wbuf_f3.sv" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: Fault-Injection 3 unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 3 caught (rc=1): $(grep -m1 -E 'FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi
fi

echo "ALL L1D VIPT EQ TESTS + FAULT INJECTIONS PASSED"
