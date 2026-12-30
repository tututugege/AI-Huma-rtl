#!/usr/bin/env bash
# Push-button Formal Combinational Equivalence Checking (Yosys + slang + Bitwuzla / ABC)
# Closes V-6: mathematically proves 100% exhaustive equivalence across ALL input states for:
#   - Group 1 (g1): `ifdef SYNTHESIS` / STRUCT dual-path arithmetic & core structural primitives
#   - Group 2 (g2): Wave 1-7 aggressive low-depth combinational rewrites vs frozen golden references
#   - Group 3 (--fi): Mandatory 1-bit production RTL fault-injection self-verification (10/10 SAT CEX)
#
# Usage:
#   bash scripts/cec_check.sh [--group g1|g2|all] [--case c1,c2,...] [--fi] [--all]
#                             [--jobs N] [--out DIR] [--timeout SEC] [--list] [--allow-local]
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
RTL_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
AI_HUMA_ROOT=$(cd "$RTL_ROOT/.." && pwd)

# Load local cluster environment if present
if [ -f "$AI_HUMA_ROOT/local.env" ]; then
  # shellcheck disable=SC1091
  source "$AI_HUMA_ROOT/local.env"
fi

# Auto-locate formal tools (NFS / local.env / PATH)
if [ -d "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1" ]; then
  export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/bitwuzla-0.11.1:$PATH"
fi
if [ -n "${OSS_CAD_BIN:-}" ] && [ -d "$OSS_CAD_BIN" ]; then
  export PATH="$OSS_CAD_BIN:$PATH"
elif [ -d "${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin" ]; then
  export PATH="${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin:$PATH"
fi

YOSYS_BIN="${YOSYS_BIN:-$(command -v yosys 2>/dev/null || true)}"
ABC_BIN="${ABC_BIN:-$(command -v yosys-abc 2>/dev/null || true)}"
BITWUZLA_BIN="${BITWUZLA_BIN:-$(command -v bitwuzla 2>/dev/null || true)}"
SLANG_SO="${SLANG:-${YOSYS_SLANG_SO:-${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/share/yosys/plugins/slang.so}}"

# Parse CLI flags
GROUP="all"
CASES_FILTER=""
RUN_PROOFS=1
RUN_FI=0
OUT_DIR=""
JOBS=""
TIMEOUT_SEC=420
LIST_ONLY=0
ALLOW_LOCAL=0

while [ $# -gt 0 ]; do
  case "$1" in
    --group)       GROUP="$2"; shift 2 ;;
    --case)        CASES_FILTER="$2"; shift 2 ;;
    --fi)          RUN_PROOFS=0; RUN_FI=1; shift ;;
    --all)         RUN_PROOFS=1; RUN_FI=1; shift ;;
    --jobs|-j)     JOBS="$2"; shift 2 ;;
    --out)         OUT_DIR="$2"; shift 2 ;;
    --timeout)     TIMEOUT_SEC="$2"; shift 2 ;;
    --list)        LIST_ONLY=1; shift ;;
    --allow-local) ALLOW_LOCAL=1; shift ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *) echo "ERROR: unknown option '$1'" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------
# Case registry:
#   NAME | GROUP | ENGINE | TOP | EVERT_DFF | PARAMS | SV_FILES (packages auto-resolved!)
# Engines:
#   smt     : Yosys write_smt2 + Bitwuzla (checks assume_ok=SAT and trigger=UNSAT)
#   abc     : Yosys write_aiger + ABC iprove (plus Bitwuzla anti-vacuity assume_ok=SAT)
#   abc_bdd : Yosys write_aiger + ABC BDD collapse;sat (plus Bitwuzla anti-vacuity assume_ok=SAT)
# ---------------------------------------------------------------------------
read -r -d '' PROOF_CASES <<'EOF' || true
ttg_first_set_4|g1|smt|cec_ttg_first_set|0|N=4|rtl/common/ttg_first_set.sv tests/cec/cec_ttg_first_set.sv
ttg_first_set_16|g1|smt|cec_ttg_first_set|0|N=16|rtl/common/ttg_first_set.sv tests/cec/cec_ttg_first_set.sv
ttg_first_set_64|g1|smt|cec_ttg_first_set|0|N=64|rtl/common/ttg_first_set.sv tests/cec/cec_ttg_first_set.sv
ttg_onehot_mux_16x64|g1|smt|cec_ttg_onehot_mux|0|N=16,W=64|rtl/common/ttg_onehot_mux.sv tests/cec/cec_ttg_onehot_mux.sv
ttg_onehot_mux_64x64|g1|smt|cec_ttg_onehot_mux|0|N=64,W=64|rtl/common/ttg_onehot_mux.sv tests/cec/cec_ttg_onehot_mux.sv
ttg_onehot_to_idx_64|g1|smt|cec_ttg_onehot_to_idx|0|N=64|rtl/common/ttg_onehot_to_idx.sv tests/cec/cec_ttg_onehot_to_idx.sv
ttg_popcount_8|g1|smt|cec_ttg_popcount|0|N=8|rtl/common/ttg_popcount.sv tests/cec/cec_ttg_popcount.sv
ttg_popcount_16|g1|smt|cec_ttg_popcount|0|N=16|rtl/common/ttg_popcount.sv tests/cec/cec_ttg_popcount.sv
ttg_popcount_24|g1|smt|cec_ttg_popcount|0|N=24|rtl/common/ttg_popcount.sv tests/cec/cec_ttg_popcount.sv
ttg_popcount_64|g1|abc_bdd|cec_ttg_popcount|0|N=64|rtl/common/ttg_popcount.sv tests/cec/cec_ttg_popcount.sv
ttg_pick_k_24_4|g1|smt|cec_ttg_pick_k|0|N=24,K=4|rtl/common/ttg_pick_k.sv tests/cec/cec_ttg_pick_k.sv
ttg_pick_k_64_8|g1|smt|cec_ttg_pick_k|0|N=64,K=8|rtl/common/ttg_pick_k.sv tests/cec/cec_ttg_pick_k.sv
bpu_hist_vec|g1|abc|cec_bpu_hist_vec|0|-|rtl/frontend/bpu/bpu_hist_vec.sv tests/cec/cec_bpu_hist_vec.sv
mul_core_struct|g1|smt|cec_mul_core_struct|1|-|rtl/backend/exu_fu/mul_core.sv tests/cec/cec_mul_core_struct.sv
fp_fma_booth_csa|g1|smt|cec_fp_fma_core_struct|1|-|rtl/backend/exu_fu/fp_fma_core.sv tests/cec/cec_fp_fma_core_struct.sv
fp_fma_cpa_lza|g1|smt|cec_fp_fma_cpa_lza|1|-|rtl/backend/exu_fu/fp_fma_core.sv tests/cec/cec_fp_fma_cpa_lza.sv
div_core_arith|g1|smt|cec_div_core_arith|1|-|rtl/backend/exu_fu/div_core.sv tests/cec/cec_div_core_arith.sv
front_head_fix|g2|abc|cec_front_head_fix|0|-|rtl/common/ttg_onehot_mux.sv rtl/frontend/predecode_lane.sv rtl/frontend/front_head_fix.sv tests/w7d_headfix_eq/ref/front_head_fix_ref.sv tests/cec/cec_front_head_fix.sv
predecode_checker|g2|smt|cec_predecode_checker|0|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_mux.sv rtl/frontend/predecode_checker.sv tests/w7d_headfix_eq/ref/predecode_checker_ref.sv tests/cec/cec_predecode_checker.sv
lp_cam|g2|abc|cec_lp_cam|0|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_to_idx.sv rtl/backend/lsu/lp_cam.sv tests/w7b_lsu_cam_eq/ref/ref_lp_cam.sv tests/cec/cec_lp_cam.sv
lp_out|g2|abc|cec_lp_out|0|-|rtl/common/ttg_pick_k.sv rtl/common/ttg_onehot_to_idx.sv rtl/common/ttg_popcount.sv rtl/backend/lsu/lp_pickn.sv rtl/backend/lsu/lp_out.sv tests/w7b_lsu_cam_eq/ref/ref_lp_out.sv tests/cec/cec_lp_out.sv
lp_l2|g2|smt|cec_lp_l2|1|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_to_idx.sv rtl/backend/lsu/lp_cam.sv rtl/backend/lsu/lp_l2.sv tests/w7b_lsu_cam_eq/ref/ref_lp_cam.sv tests/w7b_lsu_cam_eq/ref/ref_lp_l2.sv tests/cec/cec_lp_l2.sv
lp_wb_sta_picker|g2|abc|cec_lp_wb_sta_picker|1|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_to_idx.sv rtl/common/ttg_onehot_mux.sv rtl/common/ttg_popcount.sv rtl/common/ttg_pick_k.sv rtl/backend/lsu/lp_pickn.sv rtl/backend/lsu/lp_wb_sta.sv rtl/backend/lsu/lp_wb_wbp.sv rtl/backend/lsu/lp_wb.sv tests/cec/cec_lp_wb_sta_picker.sv
lp_ldq_unary_picker|g2|smt|cec_lp_ldq_unary_picker|1|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_to_idx.sv rtl/common/ttg_onehot_mux.sv rtl/common/ttg_pick_k.sv rtl/backend/lsu/lp_pickn.sv rtl/backend/lsu/lp_wk.sv rtl/backend/lsu/lp_ldq_ent.sv rtl/backend/lsu/lp_ldq.sv tests/cec/cec_lp_ldq_unary_picker.sv
prf_bank_arb|g2|abc|cec_prf_bank_arb|0|-|rtl/common/ttg_onehot_mux.sv rtl/common/ttg_pick_k.sv rtl/backend/prf/prf_bank_arb.sv tests/cec/cec_prf_bank_arb.sv
w10_prf_comb|g2|smt|cec_w10_prf|0|-|rtl/common/fp_pkg.sv rtl/common/ttg_onehot_mux.sv rtl/backend/prf/prf_bypass.sv tests/cec/cec_w10_prf.sv
isu_iq_select_ld0|g2|smt|cec_isu_iq_select|0|QID=1|rtl/common/ttg_first_set.sv rtl/backend/isu/isu_iq_select.sv tests/isu_iq_select/isu_iq_select_ref.sv tests/cec/cec_isu_iq_select.sv
isu_iq_select_sta|g2|smt|cec_isu_iq_select|0|QID=3|rtl/common/ttg_first_set.sv rtl/backend/isu/isu_iq_select.sv tests/isu_iq_select/isu_iq_select_ref.sv tests/cec/cec_isu_iq_select.sv
isu_iq_select_std|g2|smt|cec_isu_iq_select|0|QID=4|rtl/common/ttg_first_set.sv rtl/backend/isu/isu_iq_select.sv tests/isu_iq_select/isu_iq_select_ref.sv tests/cec/cec_isu_iq_select.sv
isu_iq_select_int0|g2|smt|cec_isu_iq_select|0|QID=0|rtl/common/ttg_first_set.sv rtl/backend/isu/isu_iq_select.sv tests/isu_iq_select/isu_iq_select_ref.sv tests/cec/cec_isu_iq_select.sv
alu|g2|smt|cec_alu|0|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_to_idx.sv rtl/common/ttg_popcount.sv rtl/common/ttg_onehot_mux.sv rtl/backend/exu_fu/alu_shift.sv rtl/backend/exu_fu/alu_bitcnt.sv rtl/backend/exu_fu/alu.sv tests/cec/cec_alu.sv
fp_i2f_core|g2|smt|cec_fp_i2f_core|1|-|rtl/backend/exu_fu/fp_i2f_core.sv tests/cec/cec_fp_i2f_core.sv
rob_w7e_comb|g2|smt|cec_rob_w7e_comb|1|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_mux.sv rtl/backend/rob/rob_wb_decode.sv rtl/backend/rob/rob_entry.sv rtl/backend/rob/rob_trap_ctrl.sv tests/cec/cec_rob_w7e_comb.sv
ren_comb|g2|smt|cec_ren_comb|0|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_to_idx.sv rtl/common/ttg_onehot_mux.sv rtl/backend/ren/ren_last_write.sv rtl/backend/ren/ren_elim_sel.sv rtl/backend/ren/ren_dep_check.sv rtl/backend/ren/ren_handshake.sv tests/cec/cec_ren_comb.sv
w8d_busy_table|g2|smt|cec_w8d_busy_table|1|-|rtl/backend/dispatch/dispatch_busy_table.sv tests/cec/cec_w8d_busy_table.sv
w8d_wake_bus|g2|smt|cec_w8d_wake_bus|0|-|rtl/backend/isu/isu_wake_bus.sv tests/cec/cec_w8d_wake_bus.sv
w8d_ftq_ptr|g2|smt|cec_w8d_ftq_ptr|1|-|rtl/common/ttg_onehot_mux.sv rtl/backend/ftq_ibuf/ftq_ptr.sv tests/cec/cec_w8d_ftq_ptr.sv
w10_h5a_dis_read|g2|smt|cec_w10_h5a_dis_read|1|-|rtl/common/ttg_onehot_mux.sv rtl/common/ttg_popcount.sv rtl/backend/dispatch/dispatch_disbuf.sv rtl/backend/dispatch/dispatch_src_busy.sv tests/cec/cec_w10_h5a_dis_read.sv
w10_h5b_dis_alloc|g2|smt|cec_w10_h5b_dis_alloc|0|-|rtl/common/ttg_onehot_mux.sv rtl/backend/dispatch/dispatch_lsu_alloc.sv rtl/backend/dispatch/dispatch_iq_alloc.sv rtl/backend/dispatch/dispatch_fire_ctl.sv tests/cec/cec_w10_h5b_dis_alloc.sv
w10_h5c_predecode|g2|smt|cec_w10_h5c_predecode|0|-|rtl/backend/dispatch/dis_pkg.sv tests/cec/cec_w10_h5c_predecode.sv
w10_h5b_rob_a6|g2|smt|cec_w10_h5b_rob_a6|0|-|rtl/common/ttg_first_set.sv rtl/common/ttg_onehot_mux.sv tests/cec/cec_w10_h5b_rob_a6.sv
w10_icache_fdip|g2|smt|cec_w10_icache_fdip|1|-|rtl/frontend/icache/icache_fdip.sv tests/cec/cec_w10_icache_fdip.sv
w10_idu_decoder|g2|smt|cec_w10_idu_decoder|0|-|rtl/common/ttg_onehot_mux.sv rtl/backend/idu/idu_ctrl_decode.sv rtl/backend/idu/idu_imm_gen.sv rtl/backend/idu/idu_decoder.sv tests/cec/cec_w10_idu_decoder.sv
w10_ftq_bpu|g2|smt|cec_w10_ftq_bpu|1|-|rtl/common/ttg_first_set.sv rtl/backend/ftq_ibuf/ftq_bpu.sv tests/cec/cec_w10_ftq_bpu.sv
w10_l2_pfq_8|g2|smt|cec_w10_l2_pfq|1|N=8,NCAND=1,W=30|rtl/common/ttg_onehot_mux.sv rtl/memsys/l2_cache/l2_pfq.sv tests/cec/cec_w10_l2_pfq.sv
w10_l2_pfq_16|g2|smt|cec_w10_l2_pfq|1|N=16,NCAND=1,W=30|rtl/common/ttg_onehot_mux.sv rtl/memsys/l2_cache/l2_pfq.sv tests/cec/cec_w10_l2_pfq.sv
w10_l2_h4a_step62|g2|smt|cec_w10_l2_h4a_step62|1|-|rtl/memsys/l2_cache/l2_cache.sv tests/cec/cec_w10_l2_h4a_step62.sv
EOF

# ---------------------------------------------------------------------------
# Mandatory Fault-Injection Registry (--fi):
#   Fields delimited by '@@@':
#   FI_NAME @@@ BASE_CASE @@@ TARGET_FILE @@@ FIND_STR @@@ REPLACE_STR @@@ DESCRIPTION
# Mutations are applied ONLY to isolated copies in $OUT_DIR/fi_src/<FI_NAME>/.
# Production RTL under $RTL_ROOT/rtl/ is NEVER modified!
# ---------------------------------------------------------------------------
read -r -d '' FI_CASES <<'EOF' || true
fi_alu_carry@@@alu@@@rtl/backend/exu_fu/alu.sv@@@assign {add_cout, add_res} = {1'b0, add_a} + {1'b0, add_b} + (XLEN_BITS + 1)'(ctl.sub);@@@assign {add_cout, add_res} = {1'b0, add_a} + {1'b0, add_b};@@@Drop ALU sub carry-in bit 0
fi_lp_cam_spec@@@lp_cam@@@rtl/backend/lsu/lp_cam.sv@@@use_unk   = !spec_ok && root1.u;@@@use_unk   = !spec_ok && root1.h;@@@Corrupt spec_ok root-merge predicate
fi_front_head_fix@@@front_head_fix@@@rtl/frontend/front_head_fix.sv@@@hi_sel    = sum22[21] ? hi_m1 : (sum22[20] ? hi_p1 : hi0);@@@hi_sel    = sum22[20] ? hi_p1 : hi0;@@@Drop negative 2MiB carry wrap (hi_m1)
fi_ttg_popcount@@@ttg_popcount_24@@@rtl/common/ttg_popcount.sv@@@(a & b) | (a & c) | (b & c)@@@(a & b) | (a & c)@@@Drop 1 carry minterm (b & c) in Wallace 3:2 CSA
fi_lp_out_unary@@@lp_out@@@rtl/backend/lsu/lp_out.sv@@@c[5] = a[5] | b[5] | (a[4] & b[0]) | (a[3] & b[1]) | (a[2] & b[2]) | (a[1] & b[3]) | (a[0] & b[4]);@@@c[5] = a[5] | b[5] | (a[4] & b[0]) | (a[3] & b[1]) | (a[2] & b[2]) | (a[1] & b[3]);@@@Drop (a[0] & b[4]) term in unary_add6
fi_prf_bank_arb@@@prf_bank_arb@@@rtl/backend/prf/prf_bank_arb.sv@@@| (a2_tot & tp2[TAIL_ST][r])@@@/* FI: dropped a2_tot & tp2 */@@@Drop split-prefix carry term in p4_fin
fi_w10_prf_bypass@@@w10_prf_comb@@@rtl/backend/prf/prf_bypass.sv@@@assign any_byp       = use_fu  | lsu_any  | wb_any;@@@assign any_byp       = use_fu  | lsu_any;@@@Drop wb_any from parallel any_byp root select
fi_isu_iq_select@@@isu_iq_select_ld0@@@rtl/backend/isu/isu_iq_select.sv@@@assign p1_oh   = o_eq_l ? h_oh_g : l_oh_g;@@@assign p1_oh   = l_oh_g;@@@Break O==L fallback collision avoidance
fi_mul_core_cpa@@@mul_core_struct@@@rtl/backend/exu_fu/mul_core.sv@@@assign s1_d[b - 1] = pp[0] ^ {(gg[LV_CS][BW_CS-2:0] | pp[LV_CS][BW_CS-2:0]), 1'b1};@@@assign s1_d[b - 1] = pp[0] ^ {(gg[LV_CS][BW_CS-2:0] | pp[LV_CS][BW_CS-2:0]), 1'b0};@@@Flip Carry-Select CPA cin=1 LSB
fi_div_core_qds@@@div_core_arith@@@rtl/backend/exu_fu/div_core.sv@@@3'd7: begin mm1 = -7'sd24; m0 = -7'sd9; m1 = 7'sd7; m2 = 7'sd23; end@@@3'd7: begin mm1 = -7'sd24; m0 = -7'sd9; m1 = 7'sd7; m2 = 7'sd19; end@@@Corrupt SRT-4 QDS table m2 threshold (idx=7)
fi_fp_fma_cpa@@@fp_fma_cpa_lza@@@rtl/backend/exu_fu/fp_fma_core.sv@@@c1   = {gg[KS_LV][CW-2:0] | pp[KS_LV][CW-2:0], 1'b1};@@@c1   = {gg[KS_LV][CW-2:0] | pp[KS_LV][CW-2:0], 1'b0};@@@Flip 164-bit dual-output Kogge-Stone sum1 LSB
fi_w8d_busy_table@@@w8d_busy_table@@@rtl/backend/dispatch/dispatch_busy_table.sv@@@assign wk_alu_hi_n   = ~(wk_hit[10] | wk_hit[11] | wk_hit[12]);@@@assign wk_alu_hi_n   = ~(wk_hit[10] | wk_hit[11]);@@@Drop wk_hit[12] in dispatch_busy_table 4-ary tree
fi_w8d_wake_bus@@@w8d_wake_bus@@@rtl/backend/isu/isu_wake_bus.sv@@@assign woken[r] = |hit;@@@assign woken[r] = |hit[N-2:0];@@@Drop hit[N-1] in isu_wake_bus reduction OR
fi_w8d_ftq_ptr@@@w8d_ftq_ptr@@@rtl/backend/ftq_ibuf/ftq_ptr.sv@@@clr_fl1     = fl_wrap63 ? '0 : (clr_fl0 | oh_f0);@@@clr_fl1     = clr_fl0 | oh_f0;@@@Drop wrap-63 guard in ftq_ptr flush_now clear mask
fi_w10_h5a_src_busy@@@w10_h5a_dis_read@@@rtl/backend/dispatch/dispatch_src_busy.sv@@@oh[INT_GRPS + g] = d23_fp[g >> 2] & d01[g & 3];@@@oh[INT_GRPS + g] = 1'b0;@@@Break FP domain lookup in dispatch_src_busy 2-stage 16x16 mux
fi_w10_h5b_lsu_cap@@@w10_h5b_dis_alloc@@@rtl/backend/dispatch/dispatch_lsu_alloc.sv@@@ld_pfx_ok[i] = !(|(ld_ge_pfx[i][LDQ_ACTIVE+1:1] & {1'b1, ~ld_ge[LDQ_ACTIVE:1]}));@@@ld_pfx_ok[i] = !(|(ld_ge_pfx[i][LDQ_ACTIVE:1] & ~ld_ge[LDQ_ACTIVE:1]));@@@Drop LDQ_ACTIVE=6 cap in monotone dispatch_lsu_alloc
fi_w10_h5c_steer@@@w10_h5c_predecode@@@rtl/backend/dispatch/dis_pkg.sv@@@d.int_fixed_q0 = (t == INST_CSR) || (t == INST_DIV);@@@d.int_fixed_q0 = (t == INST_CSR);@@@Drop INST_DIV from flattened int_fixed_q0 in dis_predecode
fi_w10_icache_fdip@@@w10_icache_fdip@@@rtl/frontend/icache/icache_fdip.sv@@@eq_s2_b1[k] = (FDIP_QP_W'(k) == widx_bm) ? bm_eq_s2 : eq_s2_c[k];@@@eq_s2_b1[k] = eq_s2_c[k];@@@Drop b_miss_en overwrite of eq_s2_b1 in icache_fdip parallel dedup
fi_w10_idu_decoder@@@w10_idu_decoder@@@rtl/backend/idu/idu_decoder.sv@@@(|entry_inst[24:20])              &@@@1'b1                              &@@@Drop rs2 != x0 guard in idu_decoder raw c_mv_canon
fi_w10_ftq_bpu@@@w10_ftq_bpu@@@rtl/backend/ftq_ibuf/ftq_bpu.sv@@@assign pdfl_v_d         = pd_ntm_en_global && !pd_flush_n;@@@assign pdfl_v_d         = 1'b0;@@@Disable deferred pd_flush patch register in ftq_bpu
fi_w10_l2_pfq_dup@@@w10_l2_pfq_16@@@rtl/memsys/l2_cache/l2_pfq.sv@@@dup_pop[c]    = |(eq_raw & ~head_oh_q);@@@dup_pop[c]    = |eq_raw;@@@Drop ~head_oh_q mask in l2_pfq dup_pop
fi_w10_l2_h4a_prefix@@@w10_l2_h4a_step62@@@rtl/memsys/l2_cache/l2_cache.sv@@@p3_le1 = (!w0 && !w1) || (!w0 && !w2) || (!w1 && !w2);@@@p3_le1 = (!w0 && !w1) || (!w0 && !w2);@@@Drop (!w1 && !w2) minterm in Step 6.2 parallel prefix
EOF

if [ "$LIST_ONLY" -eq 1 ]; then
  echo "=== Formal CEC Proof Cases ==="
  printf "%-24s %-5s %-8s %-26s %s\n" "NAME" "GROUP" "ENGINE" "TOP" "PARAMS"
  while IFS='|' read -r name grp eng top ev params files; do
    [ -n "$name" ] || continue
    printf "%-24s %-5s %-8s %-26s %s\n" "$name" "$grp" "$eng" "$top" "$params"
  done <<< "$PROOF_CASES"
  echo ""
  echo "=== Fault-Injection Self-Tests (--fi) ==="
  printf "%-20s %-20s %-34s %s\n" "FI_NAME" "BASE_CASE" "MUTATED_FILE" "FAULT"
  python3 - "$FI_CASES" <<'PY'
import sys
for line in sys.argv[1].splitlines():
    if not line.strip():
        continue
    finame, base, target, _, _, desc = line.split("@@@")
    print(f"{finame:<20} {base:<20} {target:<34} {desc}")
PY
  exit 0
fi

# Host safety guard (never run heavy SAT/Yosys on login-node; guard dev-host unless --allow-local)
HOST_SHORT=$(hostname -s 2>/dev/null || hostname)
if [ "$HOST_SHORT" = "login-node" ] || [ "$HOST_SHORT" = "Login-Node2" ]; then
  echo "ERROR: refusing to run heavy formal CEC on login node ($HOST_SHORT). Dispatch to an idle eda-* node via eda_lock.sh." >&2
  exit 2
fi
if [ "$HOST_SHORT" = "dev-host" ] && [ "$ALLOW_LOCAL" -eq 0 ]; then
  echo "ERROR: refusing to run heavy formal CEC on dev host ($HOST_SHORT). Dispatch to an idle eda-* node (or pass --allow-local for single tiny checks)." >&2
  exit 2
fi

# Verify required binaries
for req_var in YOSYS_BIN ABC_BIN BITWUZLA_BIN; do
  if [ -z "${!req_var}" ] || [ ! -x "${!req_var}" ]; then
    echo "ERROR: missing required formal tool ($req_var='${!req_var}'). Check OSS_CAD_BIN / PATH." >&2
    exit 2
  fi
done
if [ ! -f "$SLANG_SO" ]; then
  echo "ERROR: missing yosys-slang plugin at SLANG_SO='$SLANG_SO'." >&2
  exit 2
fi

# Auto-scale JOBS and prepare clean output directory (delete stale results first!)
NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)
if [ -z "$JOBS" ]; then
  JOBS=$(( NCPU / 2 ))
  [ "$JOBS" -lt 4 ] && JOBS=4
  [ "$JOBS" -gt 16 ] && JOBS=16
fi
OUT_DIR="${OUT_DIR:-$RTL_ROOT/build/cec}"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/logs" "$OUT_DIR/res" "$OUT_DIR/fi_src"

export RTL_ROOT YOSYS_BIN ABC_BIN BITWUZLA_BIN SLANG_SO OUT_DIR TIMEOUT_SEC

# Helper worker function: runs one proof case (normal or fault-injected)
run_cec_case() {
  local mode=$1       # "proof" or "fi"
  local name=$2
  local grp=$3
  local eng=$4
  local top=$5
  local ev=$6
  local params=$7
  local raw_files=$8
  local fi_target=${9:-}
  local fi_find=${10:-}
  local fi_repl=${11:-}
  local fi_desc=${12:-}

  local t0 t1 elapsed
  t0=$(date +%s%3N)
  local work="$OUT_DIR/logs/${name}"
  mkdir -p "$work"

  # Build source file list, applying isolated FI mutation copy if mode == fi
  local src_list=()
  local f
  for f in $raw_files; do
    if [ "$mode" = "fi" ] && [ "$f" = "$fi_target" ]; then
      local mut_file="$OUT_DIR/fi_src/${name}_$(basename "$f")"
      python3 - "$RTL_ROOT/$f" "$mut_file" "$fi_find" "$fi_repl" <<'PY'
import sys
src, dst, needle, repl = sys.argv[1:5]
with open(src, "r", encoding="utf-8") as fh:
    txt = fh.read()
cnt = txt.count(needle)
if cnt == 0:
    sys.stderr.write(f"FI_MUTATION_ERROR: pattern not found in {src}: {needle!r}\n")
    sys.exit(1)
with open(dst, "w", encoding="utf-8") as fh:
    fh.write(txt.replace(needle, repl, 1))
PY
      if [ $? -ne 0 ]; then
        t1=$(date +%s%3N)
        echo "FAIL|${mode}|${grp}|${eng}|$((t1 - t0))|FI_MUTATION_FAILED" > "$OUT_DIR/res/${name}.res"
        return 1
      fi
      src_list+=("$mut_file")
    else
      src_list+=("$RTL_ROOT/$f")
    fi
  done

  # Auto-resolve transitive SV packages in topological order (skip packages explicitly listed in raw_files)
  local pkg_out pkg_rc=0
  pkg_out=$(python3 "$RTL_ROOT/scripts/list_sv_files.py" --pkgs "$RTL_ROOT" "${src_list[@]}" 2>&1) || pkg_rc=$?
  if [ "$pkg_rc" -ne 0 ]; then
    t1=$(date +%s%3N)
    printf '%s\n' "$pkg_out" > "$work/pkg.err"
    echo "FAIL|${mode}|${grp}|${eng}|$((t1 - t0))|PKG_RESOLVE_ERROR" > "$OUT_DIR/res/${name}.res"
    return 1
  fi
  local pkg_list=()
  if [ -n "$pkg_out" ]; then
    while IFS= read -r pf; do
      [ -n "$pf" ] || continue
      case " $raw_files " in
        *" $pf "*) continue ;;
      esac
      pkg_list+=("$RTL_ROOT/$pf")
    done <<< "$pkg_out"
  fi

  local all_files=()
  for f in "${pkg_list[@]+"${pkg_list[@]}"}" "${src_list[@]}"; do
    all_files+=("$f")
  done

  local pflags=""
  if [ "$params" != "-" ]; then
    local kv
    for kv in ${params//,/ }; do
      pflags="$pflags -G $kv"
    done
  fi

  local ev_cmd=""
  if [ "$ev" = "1" ]; then
    ev_cmd="dffunmap; delete t:\$dff; setundef -undriven -expose; opt_clean"
  fi

  local status="ERR"
  local detail=""

  if [ "$eng" = "smt" ]; then
    # Yosys -> SMT2 -> Bitwuzla (anti-vacuity assume_ok=SAT + equivalence trigger=UNSAT)
    if ! timeout "$TIMEOUT_SEC" "$YOSYS_BIN" -m "$SLANG_SO" -q -l "$work/yosys.log" -p "
      read_slang --top $top --std 1800-2017 --unroll-limit=100000 -I $RTL_ROOT/rtl/common $pflags ${all_files[*]}
      hierarchy -check -top $top
      proc -norom; flatten; opt_expr; opt_clean; memory_map; opt -fast
      $ev_cmd
      setundef -zero; opt_clean
      write_smt2 -wires $work/miter.smt2
    " > "$work/yosys.err" 2>&1; then
      t1=$(date +%s%3N)
      echo "FAIL|${mode}|${grp}|${eng}|$((t1 - t0))|YOSYS_ERROR" > "$OUT_DIR/res/${name}.res"
      return 1
    fi

    cat >> "$work/miter.smt2" <<EOF
(declare-const s0 |${top}_s|)
(assert (|${top}_h| s0))
(assert (|${top}_n assume_ok| s0))
(check-sat)
(push 1)
(assert (|${top}_n trigger| s0))
(check-sat)
(pop 1)
EOF
    local raw_out
    raw_out=$(timeout "$TIMEOUT_SEC" "$BITWUZLA_BIN" "$work/miter.smt2" 2>"$work/solver.err")
    local rc=$?
    echo "$raw_out" > "$work/solver.out"
    local r1 r2
    r1=$(echo "$raw_out" | sed -n '1p' | tr -d '\r ')
    r2=$(echo "$raw_out" | sed -n '2p' | tr -d '\r ')

    if [ "$rc" -eq 124 ]; then
      status="FAIL"; detail="TIMEOUT"
    elif [ "$rc" -ne 0 ]; then
      status="FAIL"; detail="SOLVER_RC_${rc}"
    elif [ "$r1" != "sat" ]; then
      status="FAIL"; detail="VACUOUS_ASSUME(${r1})"
    elif [ "$r2" = "unsat" ]; then
      if [ "$mode" = "proof" ]; then status="PASS"; detail="PROVED_UNSAT"
      else status="FAIL"; detail="FI_ESCAPED_UNSAT"
      fi
    elif [ "$r2" = "sat" ]; then
      if [ "$mode" = "fi" ]; then status="PASS"; detail="FI_CAUGHT_SAT_CEX"
      else status="FAIL"; detail="COUNTEREXAMPLE_SAT"
      fi
    else
      status="FAIL"; detail="UNEXPECTED(${r1}/${r2})"
    fi
  else
    # ABC engine (abc = iprove, abc_bdd = BDD collapse + sat) + Bitwuzla anti-vacuity check on assume_ok
    if ! timeout "$TIMEOUT_SEC" "$YOSYS_BIN" -m "$SLANG_SO" -q -l "$work/yosys.log" -p "
      read_slang --top $top --std 1800-2017 --unroll-limit=100000 -I $RTL_ROOT/rtl/common $pflags ${all_files[*]}
      hierarchy -check -top $top
      proc -norom; flatten; opt_expr; opt_clean; memory_map; opt -fast
      $ev_cmd
      setundef -zero; opt_clean
      write_smt2 -wires $work/assume.smt2
      techmap; setundef -zero; opt -fast
      aigmap; opt_clean
      write_aiger -zinit $work/miter.aig
    " > "$work/yosys.err" 2>&1; then
      t1=$(date +%s%3N)
      echo "FAIL|${mode}|${grp}|${eng}|$((t1 - t0))|YOSYS_ERROR" > "$OUT_DIR/res/${name}.res"
      return 1
    fi

    # Anti-vacuity check: assume_ok MUST be satisfiable!
    cat >> "$work/assume.smt2" <<EOF
(declare-const s0 |${top}_s|)
(assert (|${top}_h| s0))
(assert (|${top}_n assume_ok| s0))
(check-sat)
EOF
    local av_res
    av_res=$(timeout 30 "$BITWUZLA_BIN" "$work/assume.smt2" 2>"$work/assume.err" | head -n 1 | tr -d '\r ')
    if [ "$av_res" != "sat" ]; then
      t1=$(date +%s%3N)
      echo "FAIL|${mode}|${grp}|${eng}|$((t1 - t0))|VACUOUS_ASSUME(${av_res})" > "$OUT_DIR/res/${name}.res"
      return 1
    fi

    local abc_cmd="read_aiger $work/miter.aig; strash; iprove"
    if [ "$eng" = "abc_bdd" ]; then
      abc_cmd="read_aiger $work/miter.aig; strash; collapse; strash; sat -v"
    fi

    timeout "$TIMEOUT_SEC" "$ABC_BIN" -c "$abc_cmd" > "$work/solver.out" 2> "$work/solver.err"
    local rc=$?
    if [ "$rc" -eq 124 ]; then
      status="FAIL"; detail="TIMEOUT"
    elif [ "$rc" -ne 0 ]; then
      status="FAIL"; detail="ABC_RC_${rc}"
    elif grep -q "UNSATISFIABLE" "$work/solver.out"; then
      if [ "$mode" = "proof" ]; then status="PASS"; detail="PROVED_UNSAT"
      else status="FAIL"; detail="FI_ESCAPED_UNSAT"
      fi
    elif grep -q "SATISFIABLE" "$work/solver.out"; then
      if [ "$mode" = "fi" ]; then status="PASS"; detail="FI_CAUGHT_SAT_CEX"
      else status="FAIL"; detail="COUNTEREXAMPLE_SAT"
      fi
    else
      status="FAIL"; detail="UNDECIDED_OR_ERR"
    fi
  fi

  t1=$(date +%s%3N)
  elapsed=$((t1 - t0))
  echo "${status}|${mode}|${grp}|${eng}|${elapsed}|${detail}|${fi_desc}" > "$OUT_DIR/res/${name}.res"
  [ "$status" = "PASS" ]
}
export -f run_cec_case

# Build job queue file using '@@@' delimiter (safe against '|' in SystemVerilog expressions)
JOB_FILE="$OUT_DIR/jobs.txt"
: > "$JOB_FILE"

python3 - "$PROOF_CASES" "$FI_CASES" "$RUN_PROOFS" "$RUN_FI" "$GROUP" "$CASES_FILTER" "$JOB_FILE" <<'PY'
import sys

proof_raw, fi_raw, run_p, run_fi, grp_filter, case_filter, out_path = sys.argv[1:8]
run_p = int(run_p)
run_fi = int(run_fi)
allowed = set(x for x in case_filter.split(",") if x) if case_filter else None

proofs = {}
proof_order = []
for line in proof_raw.splitlines():
    if not line.strip():
        continue
    parts = line.split("|")
    name = parts[0]
    proofs[name] = parts
    proof_order.append(name)

# LPT ordering: put heaviest cases first so parallel pool finishes in minimum wall-clock time
HEAVY = {
    "fp_fma_cpa_lza": 0, "fp_fma_booth_csa": 1, "bpu_hist_vec": 2, "lp_l2": 3,
    "isu_iq_select_sta": 4, "alu": 5, "lp_wb_sta_picker": 6, "front_head_fix": 7,
    "isu_iq_select_ld0": 8, "mul_core_struct": 9, "ttg_pick_k_64_8": 10, "prf_bank_arb": 11,
}

jobs = []
if run_p:
    for name in proof_order:
        name, grp, eng, top, ev, params, files = proofs[name]
        if grp_filter != "all" and grp != grp_filter:
            continue
        if allowed is not None and name not in allowed:
            continue
        jobs.append((HEAVY.get(name, 50), ["proof", name, grp, eng, top, ev, params, files, "", "", "", ""]))

if run_fi:
    for line in fi_raw.splitlines():
        if not line.strip():
            continue
        finame, base, target, find_s, repl_s, desc = line.split("@@@")
        if allowed is not None and finame not in allowed:
            continue
        if base not in proofs:
            sys.stderr.write(f"ERROR: FI base case '{base}' not found\n")
            sys.exit(2)
        _, _, eng, top, ev, params, files = proofs[base]
        jobs.append((HEAVY.get(base, 50) + 1, ["fi", finame, "fi", eng, top, ev, params, files, target, find_s, repl_s, desc]))

jobs.sort(key=lambda x: x[0])
with open(out_path, "w", encoding="utf-8") as fh:
    for _, fields in jobs:
        fh.write("@@@".join(fields) + "\n")
PY
JOB_GEN_RC=$?
if [ "$JOB_GEN_RC" -ne 0 ]; then
  echo "ERROR: failed to build CEC job list (rc=$JOB_GEN_RC)." >&2
  exit "$JOB_GEN_RC"
fi

N_JOBS=$(wc -l < "$JOB_FILE")
if [ "$N_JOBS" -eq 0 ]; then
  echo "ERROR: no matching CEC cases selected (group='$GROUP' case='$CASES_FILTER')." >&2
  exit 2
fi

WALL_T0=$(date +%s)
echo "=== AI-Huma Formal CEC (Yosys + slang + Bitwuzla/ABC) ==="
echo "Host: $HOST_SHORT | Jobs: $N_JOBS (parallel=$JOBS) | Timeout: ${TIMEOUT_SEC}s | Out: $OUT_DIR"

python3 - "$JOB_FILE" "$JOBS" <<'PY'
import concurrent.futures, subprocess, sys

job_file, max_workers = sys.argv[1], int(sys.argv[2])
jobs = []
with open(job_file, "r", encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if line:
            jobs.append(line.split("@@@"))

def run_one(fields):
    cmd = ["bash", "-c", 'run_cec_case "$@"', "_"] + fields
    subprocess.run(cmd, check=False)

with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as ex:
    list(ex.map(run_one, jobs))
PY
EXEC_RC=$?
if [ "$EXEC_RC" -ne 0 ]; then
  echo "ERROR: CEC parallel executor failed (rc=$EXEC_RC)." >&2
  exit "$EXEC_RC"
fi

WALL_T1=$(date +%s)
WALL_S=$((WALL_T1 - WALL_T0))

# Summarize results in deterministic order
SUMMARY="$OUT_DIR/summary.txt"
python3 - "$JOB_FILE" "$OUT_DIR/res" "$WALL_S" "$SUMMARY" <<'PY'
import os, sys

job_file, res_dir, wall_s, summary_path = sys.argv[1:5]
rows = []
with open(job_file, "r", encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        fields = line.split("@@@")
        rows.append(fields)

# Display in clean logical order: g1 proofs, g2 proofs, then fi
order_key = {"g1": 0, "g2": 1, "fi": 2}
rows.sort(key=lambda r: (order_key.get(r[2], 9), r[1]))

pass_p = tot_p = pass_fi = tot_fi = 0
fails = []
lines = []
lines.append(f"{'CASE':<24} {'MODE':<6} {'GROUP':<6} {'ENGINE':<8} {'TIME_MS':>9}  STATUS")
lines.append(f"{'-'*24} {'-'*6} {'-'*6} {'-'*8} {'-'*9}  {'-'*24}")

for fields in rows:
    mode, name, grp, eng = fields[0], fields[1], fields[2], fields[3]
    desc = fields[11] if len(fields) > 11 else ""
    rpath = os.path.join(res_dir, f"{name}.res")
    if os.path.isfile(rpath):
        with open(rpath, "r", encoding="utf-8") as rf:
            rparts = rf.read().strip().split("|")
        st, ms, detail = rparts[0], rparts[4], rparts[5]
    else:
        st, ms, detail = "FAIL", "0", "NO_RESULT_FILE"
    if mode == "proof":
        tot_p += 1
        if st == "PASS":
            pass_p += 1
    else:
        tot_fi += 1
        if st == "PASS":
            pass_fi += 1
    if st != "PASS":
        fails.append(f"{name}:{detail}")
    extra = f"  ({desc})" if desc else ""
    lines.append(f"{name:<24} {mode:<6} {grp:<6} {eng:<8} {ms:>7}ms  {st:<4} {detail}{extra}")

lines.append("")
lines.append(f"=== SUMMARY (wall={wall_s}s) ===")
if tot_p > 0:
    lines.append(f"Formal Proofs  : {pass_p}/{tot_p} PASS")
if tot_fi > 0:
    lines.append(f"Fault Injection: {pass_fi}/{tot_fi} CAUGHT (100% SAT CEX required)")

out_txt = "\n".join(lines) + "\n"
with open(summary_path, "w", encoding="utf-8") as sf:
    sf.write(out_txt)
sys.stdout.write(out_txt)

if fails:
    sys.stderr.write(f"CEC FAILED ({len(fails)} failures):\n")
    for fl in fails:
        sys.stderr.write(f"  {fl}\n")
    sys.exit(1)
PY
exit $?
