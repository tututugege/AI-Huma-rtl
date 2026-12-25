#!/usr/bin/env bash
# Wave 8 W8-A unit equivalence + fault-injection suite:
#   1) dcache_pf_eq (100k x 2 seeds x sim+synth + built-in FI): Timely-Berti vs C++ DataPrefetcher.h
#   2) tb_w8a_ptw_route_eq (50k cyc sim+synth): coupled ptw_walk + mem_route vs frozen 08793d7 ref
#   3) 4 targeted simulation fault injections on dcache_pf_berti_tab, mem_route_state, ptw_walk_l2tlb, ptw_walk_engine
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/w8a_dcache_ptw_eq"
TM_DIR=${TM_DIR:-$(cd "$ROOT/../trace-model" 2>/dev/null && pwd || true)}
if [ -z "$TM_DIR" ] || [ ! -f "$TM_DIR/MemSubSystem/include/DataPrefetcher.h" ]; then
  echo "ERROR: Set TM_DIR to trace-model checkout containing DataPrefetcher.h" >&2
  exit 1
fi
OUT=${OUT:-/tmp/test_w8a_eq_$$}
JOBS=${JOBS:-4}
WITH_FAULTS="1"
for arg in "$@"; do
  [ "$arg" = "--no-faults" ] && WITH_FAULTS="0"
done
trap 'rm -rf "$OUT"' EXIT

run_ptw_route() {
  local mode="$1" eng_sv="$2" l2_sv="$3" st_sv="$4" tag="$5"
  local d="$OUT/pr_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_w8a_ptw_route_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_pkg.sv" \
    "$ROOT/rtl/common/sram/ttg_sram_1rw.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_pte.sv" \
    "$l2_sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk_client.sv" \
    "$eng_sv" \
    "$ROOT/rtl/memsys/ptw_walk/ptw_walk.sv" \
    "$st_sv" \
    "$ROOT/rtl/memsys/mem_route/mem_route_req.sv" \
    "$ROOT/rtl/memsys/mem_route/mem_route_resp.sv" \
    "$ROOT/rtl/memsys/mem_route/mem_route.sv" \
    "$TDIR/ref/ptw_walk_l2tlb_ref.sv" \
    "$TDIR/ref/ptw_walk_engine_ref.sv" \
    "$TDIR/ref/ptw_walk_ref.sv" \
    "$TDIR/ref/mem_route_state_ref.sv" \
    "$TDIR/ref/mem_route_ref.sv" \
    "$TDIR/tb_w8a_ptw_route_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_w8a_ptw_route_eq"
}

ENG="$ROOT/rtl/memsys/ptw_walk/ptw_walk_engine.sv"
L2="$ROOT/rtl/memsys/ptw_walk/ptw_walk_l2tlb.sv"
ST="$ROOT/rtl/memsys/mem_route/mem_route_state.sv"

echo "=== [1/3] dcache_pf_eq (100k x 2 seeds x sim+synth + built-in FI) ==="
TM_DIR="$TM_DIR" bash "$ROOT/tests/dcache_pf_eq/run.sh" 100000 "sim synth"

echo "=== [2/3] tb_w8a_ptw_route_eq (50k cyc sim+synth) ==="
for mode in sim synth; do
  run_ptw_route "$mode" "$ENG" "$L2" "$ST" good
done

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== [3/3] 4 Targeted Simulation Fault Injections ==="
  echo "--- FI-1: break ic_pend_valid_q mux in mem_route_state ---"
  cp "$ST" "$OUT/st_f1.sv"
  sed -i 's/ic_pend_valid_q ? ic_pend_addr_q\[PA_BITS-1:6\] : icache_req_addr\[PA_BITS-1:6\];/icache_req_addr[PA_BITS-1:6];/' "$OUT/st_f1.sv"
  if run_ptw_route sim "$ENG" "$L2" "$OUT/st_f1.sv" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: FI-1 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-1 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "--- FI-2: break PWC L1/L2 priority in ptw_walk_l2tlb ---"
  cp "$L2" "$OUT/l2_f2.sv"
  sed -i 's/pwc_l1_any ? pwc_l1_ppn : pwc_l2_ppn/pwc_l2_any ? pwc_l2_ppn : pwc_l1_ppn/' "$OUT/l2_f2.sv"
  if run_ptw_route sim "$ENG" "$OUT/l2_f2.sv" "$ST" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: FI-2 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-2 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "--- FI-3: break dtlb_cand_vpn idle mux in ptw_walk_engine ---"
  cp "$ENG" "$OUT/eng_f3.sv"
  sed -i 's/wire \[PT_VPN_W-1:0\]  pwc_lk_vpn  = idle ? dtlb_cand_vpn  : cur_vpn_q;/wire [PT_VPN_W-1:0]  pwc_lk_vpn  = cur_vpn_q;/' "$OUT/eng_f3.sv"
  if run_ptw_route sim "$OUT/eng_f3.sv" "$L2" "$ST" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: FI-3 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-3 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi

  echo "--- FI-4: disable Stage T2 insertion (do_ins0) in dcache_pf_berti_tab ---"
  TAB="$ROOT/rtl/memsys/dcache/dcache_pf_berti_tab.sv"
  cp "$TAB" "$OUT/tab_f4.sv"
  sed -i 's/do_ins0 = t1_unm0_any_q && s0_v;/do_ins0 = 1'\''b0;/' "$OUT/tab_f4.sv"
  d="$OUT/tab_f4_sim"; rm -rf "$d"; mkdir -p "$d"
  verilator --cc --exe --build -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style --x-initial unique --assert \
    --top-module dcache_pf -Mdir "$d/obj" \
    -CFLAGS "-std=c++2a -O2 -DXLEN=64 -DRVC=1 -I$TM_DIR/include -I$TM_DIR/back-end/include -I$TM_DIR/MemSubSystem/include" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_hist.sv" "$OUT/tab_f4.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf_berti_gen.sv" "$ROOT/rtl/memsys/dcache/dcache_pf_tstride.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pf.sv" "$TM_DIR/MemSubSystem/DataPrefetcher.cpp" \
    "$ROOT/tests/dcache_pf_eq/tb_dcache_pf_eq.cpp" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; exit 2; }
  if "$d/obj/Vdcache_pf" 100000 0x123456789abcdef0 > "$OUT/f4.log" 2>&1; then
    echo "FAIL: FI-4 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-4 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f4.log" || tail -n 1 "$OUT/f4.log")"
  fi
fi

echo "ALL W8-A SIMULATION EQ + 4/4 FAULT INJECTIONS PASSED!"
