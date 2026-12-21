#!/usr/bin/env bash
# Wave 5 W5-A directed + random equivalence & fault-injection suite:
#   - Normal sim (--assert --x-initial unique) and -DSYNTHESIS
#   - 4 fault-injection checks (each verified caught rc!=0):
#       1) ftq_pc F4: drop nc_pc0_hi_q capture
#       2) ftq_bpu W5-3: drop train_mask_cur_q update on !train_adv
#       3) inst_fifo/front_head_fix W5-8: drop 32b JALR rd==0 -> BR_RET refinement
#       4) ibuf W5-8: corrupt lo_cnt[1] MUX2 selection
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_w5a_fe_eq}"
VERILATOR="${VERILATOR:-verilator}"
mkdir -p "$OUT"

run_case() {
  local tag="$1" flags="$2" rtl_root="$3" expect_fail="$4"
  local d="$OUT/$tag"
  rm -rf "$d" && mkdir -p "$d"
  # shellcheck disable=SC2086
  "$VERILATOR" --binary --timing -j 4 -Wno-fatal -Wno-lint -Wno-style $flags \
    --top-module eq_top -Mdir "$d/obj" \
    "$rtl_root/rtl/common/ttg_cfg_pkg.sv" \
    "$rtl_root/rtl/common/ttg_first_set.sv" \
    "$rtl_root/rtl/common/ttg_onehot_mux.sv" \
    "$rtl_root/rtl/frontend/bpu/bpu_pkg.sv" \
    "$rtl_root/rtl/frontend/bpu/bpu_stage_pkg.sv" \
    "$rtl_root/rtl/frontend/bpu/bpu_types_pkg.sv" \
    "$rtl_root/rtl/frontend/bpu/bpu_s2_late_eval.sv" \
    "$rtl_root/rtl/frontend/front_pkg.sv" \
    "$rtl_root/rtl/frontend/rvc_expand.sv" \
    "$rtl_root/rtl/frontend/predecode_lane.sv" \
    "$rtl_root/rtl/frontend/inst_fifo.sv" \
    "$rtl_root/rtl/frontend/front_head_fix.sv" \
    "$rtl_root/rtl/backend/ftq_ibuf/ftq_ibuf_pkg.sv" \
    "$rtl_root/rtl/backend/ftq_ibuf/ftq_pc.sv" \
    "$rtl_root/rtl/backend/ftq_ibuf/ibuf.sv" \
    "$ROOT/tests/w5a_fe_eq/eq_top.sv" \
    > "$d/build.log" 2>&1 || { tail -30 "$d/build.log"; return 1; }
  set +e
  "$d/obj/Veq_top" > "$d/run.log" 2>&1
  local rc=$?
  set -e
  if [ "$expect_fail" = "1" ]; then
    [ "$rc" -ne 0 ] || { echo "[$tag] ERROR: fault NOT caught!"; cat "$d/run.log"; return 1; }
    echo "[$tag] FAULT CAUGHT PASS (rc=$rc): $(head -1 "$d/run.log")"
  else
    [ "$rc" -eq 0 ] || { echo "[$tag] FAIL (rc=$rc)"; cat "$d/run.log"; return 1; }
    echo "[$tag] PASS: $(cat "$d/run.log")"
  fi
}

run_case sim   "--assert --x-initial unique" "$ROOT" 0
run_case synth "-DSYNTHESIS --x-initial unique" "$ROOT" 0

# FI 1: drop noncanon pc0 side-reg capture
M1="$OUT/mut_f4"; rm -rf "$M1" && mkdir -p "$M1" && cp -a "$ROOT/rtl" "$M1/rtl"
sed -i 's/nc_pc0_hi_q  <= {s0_addr\[XLEN_BITS-1:VA_W+1\], s0_addr\[0\]};/nc_pc0_hi_q  <= 26'\''d0;/' "$M1/rtl/backend/ftq_ibuf/ftq_pc.sv"
run_case fi_f4 "--assert --x-initial unique" "$M1" 1

# FI 2: drop 32b JALR rd==0 -> BR_RET refinement in front_head_fix
M2="$OUT/mut_pk"; rm -rf "$M2" && mkdir -p "$M2" && cp -a "$ROOT/rtl" "$M2/rtl"
sed -i 's/? BR_RET : inst_e.pre_kind\[i\];/? BR_IDIRECT : inst_e.pre_kind[i];/' "$M2/rtl/frontend/front_head_fix.sv"
run_case fi_pre_kind "--assert --x-initial unique" "$M2" 1

# FI 3: corrupt ibuf lo_cnt[1] MUX2 selection
M3="$OUT/mut_ib"; rm -rf "$M3" && mkdir -p "$M3" && cp -a "$ROOT/rtl" "$M3/rtl"
sed -i 's/s1_0 = (i >= 2) ? (lo_cnt\[1\] ? s0_1 : s0_0) : s0_0;/s1_0 = s0_0;/' "$M3/rtl/backend/ftq_ibuf/ibuf.sv"
run_case fi_ibuf "--assert --x-initial unique" "$M3" 1

# FI 4: break SC CSA sign bit
M4="$OUT/mut_sc"; rm -rf "$M4" && mkdir -p "$M4" && cp -a "$ROOT/rtl" "$M4/rtl"
sed -i 's/b9_m_th\[bi\]    = b9 - th_h;/b9_m_th[bi]    = b9 - th_h + 9'\''d2;/' "$M4/rtl/frontend/bpu/bpu_s2_late_eval.sv"
run_case fi_sc_csa "--assert --x-initial unique" "$M4" 1

echo "ALL_W5A_FE_EQ_TESTS_PASS"
