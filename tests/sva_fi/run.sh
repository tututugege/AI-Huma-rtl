#!/usr/bin/env bash
# Controlled Fault-Injection Self-Check for all 6 new SVA modules:
#   - Verifies clean stimulus exits 0 with 0 SVA errors
#   - Verifies each injected fault ACTUALLY triggers the expected [SVA_*] error AND exits non-zero
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
FI_DIR="$ROOT/tests/sva_fi"
OUT="${FI_OUT:-$ROOT/build/sva_fi}"
JOBS="${JOBS:-4}"
rm -rf "$OUT"
mkdir -p "$OUT"

ALL_PKGS=()
while IFS= read -r f; do
  ALL_PKGS+=("$ROOT/$f")
done < <(bash "$ROOT/scripts/rtl_files.sh" "$ROOT" | grep '_pkg\.sv$')

build_fi() {
  local name="$1"; shift
  local mdir="$OUT/$name"
  mkdir -p "$mdir"
  verilator --cc --exe --build -j "$JOBS" --assert -Wno-fatal -Wno-lint -Wno-style \
    --x-assign 0 --x-initial 0 --top-module fi_tb -Mdir "$mdir" \
    "$FI_DIR/fi_main.cpp" "${ALL_PKGS[@]}" "$@" -o "fi_${name}" > "$mdir/build.log" 2>&1 || {
      echo "FAIL build $name (see $mdir/build.log)"
      grep -E "error:|%Error" "$mdir/build.log" | head -20
      exit 1
    }
}

PASS_CNT=0
FAIL_CNT=0

run_clean() {
  local name="$1"
  local bin="$OUT/$name/fi_${name}"
  local log="$OUT/$name/clean.log"
  rm -f "$log"
  set +e
  "$bin" +FAULT=0 > "$log" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -eq 0 ] && ! grep -q '\[SVA_' "$log"; then
    echo "PASS [CLEAN] $name (rc=0, 0 SVA errors)"
    PASS_CNT=$((PASS_CNT + 1))
  else
    echo "FAIL [CLEAN] $name (rc=$rc)"
    cat "$log"
    FAIL_CNT=$((FAIL_CNT + 1))
  fi
}

run_fault() {
  local name="$1" fid="$2" expect_pat="$3" desc="$4"
  local bin="$OUT/$name/fi_${name}"
  local log="$OUT/$name/fault_${fid}.log"
  rm -f "$log"
  set +e
  "$bin" "+FAULT=${fid}" > "$log" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ] && grep -qF "$expect_pat" "$log"; then
    echo "PASS [FI]    $name FAULT=$fid -> rc=$rc matched '$expect_pat' ($desc)"
    PASS_CNT=$((PASS_CNT + 1))
  else
    echo "FAIL [FI]    $name FAULT=$fid -> rc=$rc expected '$expect_pat' ($desc)"
    cat "$log"
    FAIL_CNT=$((FAIL_CNT + 1))
  fi
}

echo "=== Building 6 SVA Fault-Injection Harnesses ==="
build_fi dcache_vipt "$ROOT/sva/sva_dcache_vipt.sv" "$FI_DIR/tb_fi_dcache_vipt.sv"
build_fi l2_l3_coh   "$ROOT/sva/sva_l2_l3_coh.sv"   "$FI_DIR/tb_fi_l2_l3_coh.sv"
build_fi bpu_ftq     "$ROOT/sva/sva_bpu_ftq.sv"     "$FI_DIR/tb_fi_bpu_ftq.sv"
build_fi isu_prf     "$ROOT/sva/sva_isu_prf.sv"     "$FI_DIR/tb_fi_isu_prf.sv"
build_fi tlb_ptw     "$ROOT/sva/sva_tlb_ptw.sv"     "$FI_DIR/tb_fi_tlb_ptw.sv"
build_fi axi_soc     "$ROOT/sva/sva_axi_soc.sv"     "$FI_DIR/tb_fi_axi_soc.sv"

echo "=== Running SVA Fault-Injection Self-Checks (6 clean + 21 fault injections) ==="
run_clean dcache_vipt
run_fault dcache_vipt 1 "[SVA_DCACHE] load slot 0 duplicate tag way hit" "VIPT load tag way-hit not onehot0"
run_fault dcache_vipt 2 "[SVA_DCACHE] duplicate cache line across active MSHR" "MSHR duplicate active cache line"
run_fault dcache_vipt 3 "[SVA_DCACHE] dirty synonym eviction protocol mismatch" "SYN_EVICT_S2 lost dirty writeback"

run_clean l2_l3_coh
run_fault l2_l3_coh 1 "[SVA_L2] bank=0 duplicate tag way hit" "L2 bank tag way-hit not onehot0"
run_fault l2_l3_coh 2 "[SVA_L3] slice=0 duplicate active MSHR line" "L3 slice duplicate active MSHR line"
run_fault l2_l3_coh 3 "[SVA_L2L3] orphan/unmatched L3->L2 R beat" "L2<->L3 orphan R response"
run_fault l2_l3_coh 4 "[SVA_L2] bank=0 MSHR[0] stuck" "L2 MSHR liveness watchdog"

run_clean bpu_ftq
run_fault bpu_ftq 1 "[SVA_FTQ] 6-ptr cyclic order violated" "FTQ 6-pointer cyclic ordering violation"
run_fault bpu_ftq 2 "[SVA_FTQ] ibuf push overflow" "IBuf push overflow"
run_fault bpu_ftq 3 "[SVA_BPU] s2_wr_req and sc_patch_en simultaneously asserted" "BPU S2/S3 write mutex violation"

run_clean isu_prf
run_fault isu_prf 1 "[SVA_ISU] IQ[0] slot leak/count mismatch" "IQ valid-mask vs used_q mismatch"
run_fault isu_prf 2 "[SVA_ISU] isu_fp_gate offset 1 reservation collision" "FP WB reservation > 2/cycle"
run_fault isu_prf 3 "[SVA_PRF] bank=0 grant violation" "PRF 4Bx4R bank port preg clash"
run_fault isu_prf 4 "[SVA_PRF] INT writeback port conflict on non-zero preg=7" "PRF INT WB same preg conflict"

run_clean tlb_ptw
run_fault tlb_ptw 1 "[SVA_TLB] (FETCH=0) stale TLB entry survived sfence.vma" "Stale TLB entry after sfence.vma"
run_fault tlb_ptw 2 "[SVA_TLB] (FETCH=0) lane 0 multi-way TLB hit" "DTLB duplicate way hit"
run_fault tlb_ptw 3 "[SVA_PTW] Sv39 PTE with PA>=4GiB" "Sv39 leaf PA>=4GiB without fault"

run_clean axi_soc
run_fault axi_soc 1 "[SVA_AXI4][fi_axi4] AW channel unstable while !awready" "AXI4 AW payload unstable"
run_fault axi_soc 2 "[SVA_AXI4][fi_axi4] WLAST beat count != AWLEN+1" "AXI4 WLAST beat count mismatch"
run_fault axi_soc 3 "[SVA_AXI4][fi_axi4] RLAST=1 beat count != ARLEN+1" "AXI4 RLAST beat count mismatch"
run_fault axi_soc 4 "[SVA_AXI4][fi_axi4] orphan BVALID with 0 outstanding writes" "AXI4 orphan BVALID"

echo "=== SVA_FI_SUMMARY pass=$PASS_CNT fail=$FAIL_CNT ==="
[ "$FAIL_CNT" -eq 0 ]
