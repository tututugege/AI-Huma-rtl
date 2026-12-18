#!/usr/bin/env bash
# Standalone equivalence + fault-injection test for Wave 3D LSU & EXU_FU timing optimizations:
#   - lp_l1 + lp_l1b (W2 + W9b, strict 0-cycle vs pre-W3D ref)
#   - lp_wb          (W10B, strict 0-cycle vs pre-W3D ref)
#   - div_core       (W16a, single-Radix-4 STRUCT=0 vs STRUCT=1 vs golden)
#   - mul_core       (W16d, 8x16-bit KS Carry-Select CPA STRUCT=1 vs STRUCT=0 vs golden)
# Modes: sim (--assert --x-initial unique) and synth (-DSYNTHESIS --x-initial unique)
# Usage: run.sh [--with-faults] [nvec=100000]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/w3d_lsu_exu_eq"
OUT=${OUT:-/tmp/test_w3d_lsu_exu_eq_$$}
JOBS=${JOBS:-8}
WITH_FAULTS="0"
NVEC=100000
for arg in "$@"; do
  if [ "$arg" = "--with-faults" ]; then
    WITH_FAULTS="1"
  else
    NVEC="$arg"
  fi
done
trap 'rm -rf "$OUT"' EXIT

run_one() {
  local mode="$1" l1_sv="$2" wb_sv="$3" div_sv="$4" mul_sv="$5" tag="$6" nvec_i="$7"
  local d="$OUT/${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique --x-assign unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module eq_top -GNVEC="$nvec_i" -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/backend/lsu/lp_pickn.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/backend/tlb_mmu/tlb_mmu_pkg.sv" \
    "$ROOT/rtl/backend/exu_fu/fp_arith_pkg.sv" \
    "$ROOT/rtl/backend/exu_fu/div_step.sv" \
    "$ROOT/rtl/backend/lsu/lp_pkg.sv" \
    "$l1_sv" \
    "$ROOT/rtl/backend/lsu/lp_l1b.sv" \
    "$wb_sv" \
    "$div_sv" \
    "$mul_sv" \
    "$TDIR/ref/ref_lp_l1.sv" \
    "$TDIR/ref/ref_lp_l1b.sv" \
    "$TDIR/ref/ref_lp_wb.sv" \
    "$TDIR/eq_top.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Veq_top"
}

L1SV="$ROOT/rtl/backend/lsu/lp_l1.sv"
WBSV="$ROOT/rtl/backend/lsu/lp_wb.sv"
DIVSV="$ROOT/rtl/backend/exu_fu/div_core.sv"
MULSV="$ROOT/rtl/backend/exu_fu/mul_core.sv"

echo "=== [1/2] w3d_lsu_exu_eq sim mode (--assert --x-initial unique, NVEC=$NVEC) ==="
run_one sim "$L1SV" "$WBSV" "$DIVSV" "$MULSV" good "$NVEC"

echo "=== [2/2] w3d_lsu_exu_eq synth mode (-DSYNTHESIS --x-initial unique, NVEC=$NVEC) ==="
run_one synth "$L1SV" "$WBSV" "$DIVSV" "$MULSV" good "$NVEC"

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== Fault-Injection 1: corrupt lp_l1 parallel replay table slot_r_oh (expect rc!=0) ==="
  cp "$L1SV" "$OUT/l1_f1.sv"
  sed -i "s/slot_r_oh\[k\]  = free_s\[k\] ? tbl_slot_oh\[nfs\]\[nf\]\[srank\[k\]\]    : '0;/slot_r_oh[k]  = free_s[k] ? tbl_slot_oh[nfs][nf][srank[k] ^ 2'd1] : '0;/" "$OUT/l1_f1.sv"
  if cmp -s "$L1SV" "$OUT/l1_f1.sv"; then echo "FAIL: FI1 sed did not mutate!"; exit 1; fi
  if run_one sim "$OUT/l1_f1.sv" "$WBSV" "$DIVSV" "$MULSV" f1 2000 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: Fault-Injection 1 (lp_l1) unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 1 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== Fault-Injection 2: corrupt lp_wb 4x6+4->1 WBP group mux bank 3 (expect rc!=0) ==="
  cp "$WBSV" "$OUT/wb_f2.sv"
  sed -i "s/g_sel\[i\] = wp_oh_w\[m\]\[g \* WBGW + i\];/g_sel[i] = (g == 3) ? 1'b0 : wp_oh_w[m][g * WBGW + i];/" "$OUT/wb_f2.sv"
  if cmp -s "$WBSV" "$OUT/wb_f2.sv"; then echo "FAIL: FI2 sed did not mutate!"; exit 1; fi
  if run_one sim "$L1SV" "$OUT/wb_f2.sv" "$DIVSV" "$MULSV" f2 2000 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: Fault-Injection 2 (lp_wb) unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 2 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== Fault-Injection 3: corrupt div_core STRUCT=1 Radix-4 quotient digit (expect rc!=0) ==="
  cp "$DIVSV" "$OUT/div_f3.sv"
  sed -i "s/if (sub3_a\[SW\])      begin q_dig = 2'd3;/if (sub3_a[SW])      begin q_dig = 2'd2;/" "$OUT/div_f3.sv"
  if cmp -s "$DIVSV" "$OUT/div_f3.sv"; then echo "FAIL: FI3 sed did not mutate!"; exit 1; fi
  if run_one sim "$L1SV" "$WBSV" "$OUT/div_f3.sv" "$MULSV" f3 100 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: Fault-Injection 3 (div_core) unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 3 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi

  echo "=== Fault-Injection 4: corrupt mul_core Stage-2 block-carry propagate hi_p (expect rc!=0) ==="
  cp "$MULSV" "$OUT/mul_f4.sv"
  sed -i "s/hi_p\[0\] = {bp_q, 1'b0};/hi_p[0] = '0;/" "$OUT/mul_f4.sv"
  if cmp -s "$MULSV" "$OUT/mul_f4.sv"; then echo "FAIL: FI4 sed did not mutate!"; exit 1; fi
  if run_one sim "$L1SV" "$WBSV" "$DIVSV" "$OUT/mul_f4.sv" f4 100 > "$OUT/f4.log" 2>&1; then
    echo "FAIL: Fault-Injection 4 (mul_core) unexpectedly passed!"; exit 1
  else
    echo "PASS Fault-Injection 4 caught: $(grep -m1 -E 'FAIL|Assertion' "$OUT/f4.log" || tail -n 1 "$OUT/f4.log")"
  fi
fi

echo "ALL W3D_LSU_EXU_EQ TESTS PASSED"
