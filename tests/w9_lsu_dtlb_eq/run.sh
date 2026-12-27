#!/usr/bin/env bash
# Wave 9 Track 1 (T1/T2/T3/T4/T5) bit-exact equivalence + 4/4 fault-injection test runner
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
OUT="${OUT:-/tmp/w9_lsu_dtlb_eq_$$}"
trap 'rm -rf "$OUT"' EXIT
mkdir -p "$OUT"

VERILATOR="${VERILATOR:-verilator}"

build_and_run() {
  local tag="$1"
  local extra_def="$2"
  local rtl_dir="$3"
  local tb_file="$4"
  local obj="$OUT/obj_$tag"
  if ! "$VERILATOR" --binary --timing -Wall -Wno-DECLFILENAME -Wno-UNUSED \
    --x-initial unique --assert -j 8 $extra_def \
    --top-module eq_top --Mdir "$obj" \
    "$rtl_dir/rtl/common/ttg_cfg_pkg.sv" \
    "$rtl_dir/rtl/common/ttg_util_pkg.sv" \
    "$rtl_dir/rtl/common/ttg_first_set.sv" \
    "$rtl_dir/rtl/common/ttg_onehot_to_idx.sv" \
    "$rtl_dir/rtl/common/ttg_onehot_mux.sv" \
    "$rtl_dir/rtl/common/ttg_popcount.sv" \
    "$rtl_dir/rtl/common/ttg_pick_k.sv" \
    "$rtl_dir/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$rtl_dir/rtl/backend/dispatch/dis_pkg.sv" \
    "$rtl_dir/rtl/backend/tlb_mmu/tlb_mmu_pkg.sv" \
    "$rtl_dir/rtl/backend/tlb_mmu/tlb_mmu_store.sv" \
    "$rtl_dir/rtl/backend/tlb_mmu/tlb_mmu_lookup.sv" \
    "$rtl_dir/rtl/backend/tlb_mmu/tlb_mmu_lane.sv" \
    "$rtl_dir/rtl/backend/tlb_mmu/tlb_mmu_early.sv" \
    "$rtl_dir/rtl/backend/tlb_mmu/tlb_mmu_core.sv" \
    "$rtl_dir/rtl/backend/tlb_mmu/tlb_mmu.sv" \
    "$rtl_dir/rtl/backend/lsu/lp_pkg.sv" \
    "$rtl_dir/rtl/backend/lsu/lp_pickn.sv" \
    "$rtl_dir/rtl/backend/lsu/lp_l1.sv" \
    "$rtl_dir/rtl/backend/lsu/lp_wb.sv" \
    "$DIR/ref/ref_lp_l1.sv" \
    "$DIR/ref/ref_lp_wb.sv" \
    "$tb_file" \
    > "$OUT/build_${tag}.log" 2>&1; then
    cat "$OUT/build_${tag}.log"
    return 1
  fi
  "$obj/Veq_top"
}

echo "=== [1/2] Sim mode (100k T1/T2 + 50k T3/T4 + SVA + XINIT) ==="
build_and_run sim "" "$ROOT" "$DIR/eq_top.sv"

echo "=== [2/2] -DSYNTHESIS mode (100k T1/T2 + 50k T3/T4) ==="
build_and_run syn "-DSYNTHESIS" "$ROOT" "$DIR/eq_top.sv"

echo "=== [FI 1/4] T1 lp_wb: corrupt rem_ge2 ==="
FI1="$OUT/fi1"
mkdir -p "$FI1"
cp -a "$ROOT/rtl" "$FI1/rtl"
python3 -c '
p = "'"$FI1"'/rtl/backend/lsu/lp_wb.sv"
s = open(p).read()
t = "rem_ge2[b] = (fpu_due_now_bank[b] == 2'\''d0) && l3_zero;"
assert t in s, "FI1 target not found"
open(p, "w").write(s.replace(t, "rem_ge2[b] = 1'\''b1;"))
'
if build_and_run fi1 "-GNVEC=2000" "$FI1" "$DIR/eq_top.sv" > "$OUT/fi1.out" 2>&1; then
  echo "ERROR: FI1 unexpectedly passed!" >&2; exit 1
fi
echo "FI1 caught as expected: $(grep -m1 'FAIL\|Error' "$OUT/fi1.out" || true)"

echo "=== [FI 2/4] T2 unary_cap2_allow4: corrupt al[3] ==="
FI2_TB="$OUT/eq_top_fi2.sv"
python3 -c '
s = open("'"$DIR"'/eq_top.sv").read()
t = "al[3] = (ge2 && le1_3) || (ge1 && none3);"
assert t in s, "FI2 target not found"
open("'"$FI2_TB"'", "w").write(s.replace(t, "al[3] = (ge2 && none3) || (ge1 && none3);"))
'
if build_and_run fi2 "-GNVEC=2000" "$ROOT" "$FI2_TB" > "$OUT/fi2.out" 2>&1; then
  echo "ERROR: FI2 unexpectedly passed!" >&2; exit 1
fi
echo "FI2 caught as expected: $(grep -m1 'FAIL\|Error' "$OUT/fi2.out" || true)"

echo "=== [FI 3/4] T3 tlb_mmu_core: drop cross-lane same-VPN prefetch tag ==="
FI3="$OUT/fi3"
mkdir -p "$FI3"
cp -a "$ROOT/rtl" "$FI3/rtl"
python3 -c '
p = "'"$FI3"'/rtl/backend/tlb_mmu/tlb_mmu_core.sv"
s = open(p).read()
t = "if ((q != l) && fwd_is_pf[q] && (req_vaddr[q][12 +: VPN_W] == req_vaddr[l][12 +: VPN_W]))"
assert t in s, "FI3 target not found"
open(p, "w").write(s.replace(t, "if (1'\''b0)"))
'
if build_and_run fi3 "-GNVEC=2000" "$FI3" "$DIR/eq_top.sv" > "$OUT/fi3.out" 2>&1; then
  echo "ERROR: FI3 unexpectedly passed!" >&2; exit 1
fi
echo "FI3 caught as expected: $(grep -m1 'FAIL\|Error' "$OUT/fi3.out" || true)"

echo "=== [FI 4/4] T4 lp_l1: corrupt pf_oh[3] ==="
FI4="$OUT/fi4"
mkdir -p "$FI4"
cp -a "$ROOT/rtl" "$FI4/rtl"
python3 -c '
p = "'"$FI4"'/rtl/backend/lsu/lp_l1.sv"
s = open(p).read()
t = "pf_free[3] & !pf_free[0] & !pf_free[1] & !pf_free[2] & xq_ok[0]"
assert t in s, "FI4 target not found"
open(p, "w").write(s.replace(t, "1'\''b0"))
'
if build_and_run fi4 "-GNVEC=2000" "$FI4" "$DIR/eq_top.sv" > "$OUT/fi4.out" 2>&1; then
  echo "ERROR: FI4 unexpectedly passed!" >&2; exit 1
fi
echo "FI4 caught as expected: $(grep -m1 'FAIL\|Error' "$OUT/fi4.out" || true)"

echo "PASS: w9_lsu_dtlb_eq (sim + -DSYNTHESIS + 4/4 FI)"
