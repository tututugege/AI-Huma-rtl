#!/usr/bin/env bash
# Run all Direct-RTL SymbiYosys (sby + yosys-slang + smtbmc/bitwuzla) unbounded proofs
# plus Direct-RTL Fault-Injection counterexample checks (on temporary copies only; never mutates repo RTL).
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-/tmp/worker_i_sby_out}
rm -rf "$OUT" && mkdir -p "$OUT"

export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin:$PATH"
# Prefer bitwuzla 0.11.1 if present
if [ -x ${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1/bitwuzla ]; then
  export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1:$PATH"
fi

SBY_TIMEOUT=${SBY_TIMEOUT:-120}

run_one() {
  local name="$1"; shift
  local sby_file="$1"; shift
  local extra=("$@")
  local t0 t1 dt rc
  t0=$(date +%s%3N)
  set +e
  (cd "$DIR" && timeout "$SBY_TIMEOUT" sby -f -d "$OUT/$name" "$sby_file" "${extra[@]}") > "$OUT/${name}.log" 2>&1
  rc=$?
  set -e
  t1=$(date +%s%3N)
  dt=$((t1 - t0))
  if [ "$rc" -eq 0 ]; then
    local summary
    summary=$(grep -E "DONE \((PASS|FAIL)" "$OUT/${name}.log" | tail -n 1 || echo "OK")
    printf "  [PASS] %-30s | %6dms | %s\n" "$name" "$dt" "$summary"
  elif [ "$rc" -eq 124 ]; then
    printf "  [TIMEOUT] %-27s | %6dms | exceeded %ss\n" "$name" "$dt" "$SBY_TIMEOUT"
    tail -n 20 "$OUT/${name}.log"
    return 1
  else
    printf "  [FAIL] %-30s | %6dms | rc=%d\n" "$name" "$dt" "$rc"
    tail -n 30 "$OUT/${name}.log"
    return 1
  fi
}

echo "=== Direct RTL SymbiYosys (sby + yosys-slang + bitwuzla, timeout=${SBY_TIMEOUT}s) ==="
FAIL=0
# Run SBY jobs in parallel batches (up to 4 concurrent) for fast wall-clock execution
pids=()
run_bg() {
  run_one "$@" &
  pids+=($!)
  if [ "${#pids[@]}" -ge 4 ]; then
    for pid in "${pids[@]}"; do wait "$pid" || FAIL=1; done
    pids=()
  fi
}
wait_all() {
  for pid in "${pids[@]}"; do wait "$pid" || FAIL=1; done
  pids=()
}

run_bg "lp_cam_64_prove"        lp_cam.sby
run_bg "lsu_lrsc_prove"         lsu_lrsc.sby prove
run_bg "lsu_lrsc_gap_check"     lsu_lrsc.sby gap_check
run_bg "ren_free_list_int_pow2"     ren_free_list.sby prove_int_pow2
run_bg "ren_free_list_fp_mod12"     ren_free_list.sby prove_fp_mod12
run_bg "ren_free_list_fp_wrap_pow2" ren_free_list.sby prove_fp_wrap_pow2
run_bg "ren_rat_dep_prove"      ren_rat_dep.sby
run_bg "lp_wcb_prove"           lp_wcb.sby
run_bg "lp_wk_w7b2_prove"       lp_wk_w7b2.sby
wait_all

echo "=== Direct RTL Fault-Injection (Must produce counterexample FAIL!) ==="
FI_DIR="$OUT/fi_work"
mkdir -p "$FI_DIR"

# FI-RTL-1: Mutate copy of lp_cam.sv -> drop W7-B use_unk merge
cp "$DIR/../../../rtl/backend/lsu/lp_cam.sv" "$FI_DIR/lp_cam_bug.sv"
sed -i 's/use_unk   = !spec_ok && root1.u;/use_unk   = 1'\''b0;/' "$FI_DIR/lp_cam_bug.sv"
cat > "$FI_DIR/fi_lp_cam.sby" <<EOF
[options]
mode bmc
depth 1
expect fail
[engines]
smtbmc bitwuzla
[script]
plugin -i slang
read_slang --top lp_cam_formal -DFORMAL -DSYNTHESIS ttg_cfg_pkg.sv ttg_util_pkg.sv memcpu_pkg.sv dis_pkg.sv lp_pkg.sv ttg_first_set.sv ttg_onehot_to_idx.sv lp_cam_bug.sv lp_cam_formal.sv
prep -top lp_cam_formal
[files]
$DIR/../../../rtl/common/ttg_cfg_pkg.sv
$DIR/../../../rtl/common/ttg_util_pkg.sv
$DIR/../../../rtl/memsys/memcpu_pkg/memcpu_pkg.sv
$DIR/../../../rtl/backend/dispatch/dis_pkg.sv
$DIR/../../../rtl/backend/lsu/lp_pkg.sv
$DIR/../../../rtl/common/ttg_first_set.sv
$DIR/../../../rtl/common/ttg_onehot_to_idx.sv
$FI_DIR/lp_cam_bug.sv
$DIR/lp_cam_formal.sv
EOF
run_one "fi_rtl_lp_cam_no_specok" "$FI_DIR/fi_lp_cam.sby" || FAIL=1

# FI-RTL-2: Mutate copy of lsu_lrsc.sv -> drop !exc_clear
cp "$DIR/../../../rtl/backend/lsu/lsu_lrsc.sv" "$FI_DIR/lsu_lrsc_bug.sv"
sed -i 's/&& !exc_clear //' "$FI_DIR/lsu_lrsc_bug.sv"
cat > "$FI_DIR/fi_lsu_lrsc.sby" <<EOF
[options]
mode bmc
depth 4
expect fail
[engines]
smtbmc bitwuzla
[script]
plugin -i slang
read_slang --top lsu_lrsc_formal -DFORMAL -DSYNTHESIS ttg_cfg_pkg.sv ttg_util_pkg.sv memcpu_pkg.sv dis_pkg.sv lp_pkg.sv lsu_lrsc_bug.sv lp_rsv.sv lsu_lrsc_formal.sv
prep -top lsu_lrsc_formal
[files]
$DIR/../../../rtl/common/ttg_cfg_pkg.sv
$DIR/../../../rtl/common/ttg_util_pkg.sv
$DIR/../../../rtl/memsys/memcpu_pkg/memcpu_pkg.sv
$DIR/../../../rtl/backend/dispatch/dis_pkg.sv
$DIR/../../../rtl/backend/lsu/lp_pkg.sv
$FI_DIR/lsu_lrsc_bug.sv
$DIR/../../../rtl/backend/lsu/lp_rsv.sv
$DIR/lsu_lrsc_formal.sv
EOF
run_one "fi_rtl_lrsc_no_exc" "$FI_DIR/fi_lsu_lrsc.sby" || FAIL=1

# FI-RTL-3: Mutate copy of ren_free_list.sv -> off-by-one flush rec_head
cp "$DIR/../../../rtl/backend/ren/ren_free_list.sv" "$FI_DIR/ren_free_list_bug.sv"
sed -i 's/rec_head       = flush ? head_commit_d :/rec_head       = flush ? (head_commit_d + ptr_t'\''(1)) :/' "$FI_DIR/ren_free_list_bug.sv"
cat > "$FI_DIR/fi_ren_fl.sby" <<EOF
[options]
mode bmc
depth 5
expect fail
[engines]
smtbmc bitwuzla
[script]
plugin -i slang
read_slang --top ren_free_list_formal -G N=4 -G C=4 -G NUM=16 -G RESV=4 -DFORMAL -DSYNTHESIS ttg_cfg_pkg.sv dis_pkg.sv ren_pkg.sv ttg_onehot_mux.sv ttg_popcount.sv ren_rank.sv ren_free_list_bug.sv ren_free_list_formal.sv
prep -top ren_free_list_formal
[files]
$DIR/../../../rtl/common/ttg_cfg_pkg.sv
$DIR/../../../rtl/backend/dispatch/dis_pkg.sv
$DIR/../../../rtl/backend/ren/ren_pkg.sv
$DIR/../../../rtl/common/ttg_onehot_mux.sv
$DIR/../../../rtl/common/ttg_popcount.sv
$DIR/../../../rtl/backend/ren/ren_rank.sv
$FI_DIR/ren_free_list_bug.sv
$DIR/ren_free_list_formal.sv
EOF
run_one "fi_rtl_ren_fl_flush_off1" "$FI_DIR/fi_ren_fl.sby" || FAIL=1

exit "$FAIL"
