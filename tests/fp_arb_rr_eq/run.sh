#!/usr/bin/env bash
# Cross-cycle side-by-side equivalence + fault-injection test for migrating EXP-121 u_fp_bank_arb
# and FP WB/FDIV bypass-exclusion from ISS (iss_rr_reg) to RR (prf).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_fp_arb_rr_eq}"
NVEC="${NVEC:-200000}"
DO_FAULT=0
for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

run_cfg() {
  local tag="$1"; local rr_dir="$2"; local prf_dir="$3"; shift 3
  local d="$OUT/$tag"
  rm -rf "$d" && mkdir -p "$d"
  verilator --binary --timing -j 8 -Wno-fatal -Wno-lint -Wno-style --x-initial unique \
    --top-module eq_top -GNVEC="$NVEC" -Mdir "$d/obj" "$@" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/fp_pkg.sv" \
    "$ROOT/rtl/backend/dispatch/dis_pkg.sv" "$ROOT/rtl/backend/isu/isu_pkg.sv" \
    "$ROOT/rtl/backend/exu_ctrl/exu_ctrl_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_pick_k.sv" "$ROOT/rtl/common/ttg_popcount.sv" \
    "$rr_dir/iss_rr_reg.sv" \
    "$prf_dir/prf_awake.sv" "$prf_dir/prf_wb_pipe.sv" "$prf_dir/prf_bypass.sv" \
    "$prf_dir/prf_bank_arb.sv" "$prf_dir/prf_regfile.sv" \
    "$prf_dir/prf_fp_bank_arb.sv" "$prf_dir/prf_fp.sv" "$prf_dir/prf.sv" \
    "$ROOT/tests/fp_arb_rr_eq/eq_top.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 1; }
  "$d/obj/Veq_top"
}

echo "=== [1/2] fp_arb_rr_eq: sim + --assert (NVEC=$NVEC) ==="
run_cfg sim "$ROOT/rtl/backend/back_top" "$ROOT/rtl/backend/prf" --assert

echo "=== [2/2] fp_arb_rr_eq: -DSYNTHESIS (NVEC=$NVEC) ==="
run_cfg synth "$ROOT/rtl/backend/back_top" "$ROOT/rtl/backend/prf" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=5000

  # FI-1: drop exu2prf_fdiv_byp_next_v exclusion in prf.sv fp_byp_mask_d
  mut="$OUT/mut1"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign fp_byp_d_en\[FP_WB_D_N\]   = !rob_bcast_flush && exu2prf_fdiv_byp_next_v;/assign fp_byp_d_en[FP_WB_D_N] = 1'\''b0;/' "$mut/prf.sv"
  if run_cfg fi_drop_fdiv "$ROOT/rtl/backend/back_top" "$mut" -DSYNTHESIS > "$OUT/fi1.log" 2>&1; then
    echo "ERROR: fi_drop_fdiv not caught!" >&2; exit 1
  fi
  echo "[fi_drop_fdiv] caught (rc!=0)"

  # FI-2: drop exe2prf[L].dest_preg[PRF_IDX_WIDTH-1] FP-domain guard in prf.sv fp_byp_mask_d
  mut="$OUT/mut2"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/exe2prf\[L\]\.dest_preg\[PRF_IDX_WIDTH-1\];/1'\''b1;/' "$mut/prf.sv"
  if run_cfg fi_wb_domain "$ROOT/rtl/backend/back_top" "$mut" -DSYNTHESIS > "$OUT/fi2.log" 2>&1; then
    echo "ERROR: fi_wb_domain not caught!" >&2; exit 1
  fi
  echo "[fi_wb_domain] caught (rc!=0)"

  # FI-3: break fp_lsubyp[5] (FP1 src3_lsubyp mapping) in prf.sv
  mut="$OUT/mut3"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign fp_lsubyp\[5\] = iss2prf_src3_lsubyp\[IQ_FP_PORT_BASE + 1\];/assign fp_lsubyp[5] = 1'\''b0;/' "$mut/prf.sv"
  if run_cfg fi_fp1_lsubyp3 "$ROOT/rtl/backend/back_top" "$mut" -DSYNTHESIS > "$OUT/fi3.log" 2>&1; then
    echo "ERROR: fi_fp1_lsubyp3 not caught!" >&2; exit 1
  fi
  echo "[fi_fp1_lsubyp3] caught (rc!=0)"

  # FI-4: drop !fp_byp_hit[r] bitmap lookup in prf.sv fp_rf_req_valid
  mut="$OUT/mut4"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign fp_rf_req_valid\[r\] = fp_base_valid\[r\] && !fp_byp_hit\[r\];/assign fp_rf_req_valid[r] = fp_base_valid[r];/' "$mut/prf.sv"
  if run_cfg fi_drop_bmask "$ROOT/rtl/backend/back_top" "$mut" -DSYNTHESIS > "$OUT/fi4.log" 2>&1; then
    echo "ERROR: fi_drop_bmask not caught!" >&2; exit 1
  fi
  echo "[fi_drop_bmask] caught (rc!=0)"

  # FI-5: drop lsu_byp_is_w[k] from ld_box_w_d in prf.sv (#21)
  mut="$OUT/mut5"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign ld_box_w_d = lsu_byp_is_w\[k\] | lsu_byp_is_h\[k\];/assign ld_box_w_d = lsu_byp_is_h[k];/' "$mut/prf.sv"
  if run_cfg fi_ld_box_w "$ROOT/rtl/backend/back_top" "$mut" -DSYNTHESIS > "$OUT/fi5.log" 2>&1; then
    echo "ERROR: fi_ld_box_w not caught!" >&2; exit 1
  fi
  echo "[fi_ld_box_w] caught (rc!=0)"

  echo "ALL 5 FP_ARB_RR_EQ FAULT INJECTIONS PASSED!"
fi
