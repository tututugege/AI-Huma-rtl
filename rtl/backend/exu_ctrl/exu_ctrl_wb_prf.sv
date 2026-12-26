// Ref: back-end/Exu/Exu.cpp  Exu::comb_fu2exu_collect (INT write-back, LSU write-back to Prf)
`default_nettype none

// Write-back traffic to the Prf: WB_LANES packed entries (ALU winners, LSU load WB, F/D winners).
// On INT lanes (0..ALU_NUM-1), bypasses port_arb's flush/kill-gated ttg_onehot_mux on the 64-bit result:
// non-ALU sources (MUL/DIV/I2F mc_complete, BRU/CSR fu_occ) drive a single late 2:1 mux over fu_alu_result.
module exu_ctrl_wb_prf
  import ttg_cfg_pkg::*;
  import exu_ctrl_pkg::*;
  import fp_pkg::*;
(
  input  logic [ISSUE_WIDTH-1:0] win_valid,
  input  xc_done_t               win [ISSUE_WIDTH],
  input  logic                   csr_re_occ,
  input  logic [XLEN_BITS-1:0]   csr_rdata,
  input  logic [N_FU-1:0]        fu_occ,
  input  xc_fu_res_t             fu_res [N_FU],
  input  logic [XLEN_BITS-1:0]   fu_alu_result [ALU_NUM],
  input  xc_lsu_wb_t             ld_wb [LSU_LOAD_WB_WIDTH],
  output xc_prf_wb_t             wb    [WB_LANES]
);

  for (genvar l = 0; l < WB_LANES; l++) begin : g_lane
    localparam bit IS_LD = (l >= WB_LD_BASE) && (l < WB_FP_BASE);
    localparam bit IS_FP = l >= WB_FP_BASE;
    localparam int P = IS_FP ? IQ_FP_PORT_BASE + (l - WB_FP_BASE) : IQ_ALU_PORT_BASE + (l - WB_ALU_BASE);
    if (IS_LD) begin : g_ld
      localparam int K = l - WB_LD_BASE;
      assign wb[l] = '{
        valid:     ld_wb[K].valid,
        dest_preg: ld_wb[K].dest_preg,
        result:    ld_wb[K].result,
        fresult:   fp_load_data(ld_wb[K].result, ld_wb[K].is_w, ld_wb[K].is_h),
        rob_idx:   ld_wb[K].rob_idx,
        rob_flag:  ld_wb[K].rob_flag,
        dest_en:   ld_wb[K].dest_en,
        op:        dis_pkg::UOP_LOAD
      };
    end else if (IS_FP) begin : g_fp
      assign wb[l] = '{
        valid:     win_valid[P] && win[P].dest_en,
        dest_preg: win[P].dest_preg,
        result:    win[P].result,
        fresult:   win[P].fresult,
        rob_idx:   win[P].rob_idx,
        rob_flag:  win[P].rob_flag,
        dest_en:   win[P].dest_en,
        op:        win[P].op
      };
    end else begin : g_int
      localparam int ALU_I = l - WB_ALU_BASE;
      localparam int NFU   = xc_port_fu_count(P);
      localparam int BASE  = xc_port_fu_base(P);

      logic [NFU-1:0]       other_sel;
      logic [XLEN_BITS-1:0] other_dat [NFU];
      logic                 other_any;
      logic [XLEN_BITS-1:0] other_res, fast_res;

      for (genvar j = 0; j < NFU; j++) begin : g_oth
        localparam int F    = BASE + j;
        localparam int KIND = xc_fu_kind(F);
        localparam bit IS_MC = xc_is_mc_kind(KIND) || (xc_is_fp_kind(KIND) != 0);
        if (KIND == XC_K_ALU) begin : g_skip_alu
          assign other_sel[j] = 1'b0;
          assign other_dat[j] = '0;
        end else if (KIND == XC_K_CSR) begin : g_csr
          assign other_sel[j] = fu_occ[F];
          assign other_dat[j] = csr_re_occ ? csr_rdata : '0;
        end else if (IS_MC) begin : g_mc
          assign other_sel[j] = fu_res[F].mc_complete;
          assign other_dat[j] = fu_res[F].result;
        end else begin : g_sc_other
          assign other_sel[j] = fu_occ[F];
          assign other_dat[j] = fu_res[F].result;
        end
      end

      // Priority order follows exu_ctrl_pkg FU order (MC MUL/DIV/I2F before single-cycle CSR),
      // so a live completing MUL wins over a same-cycle killed CSR; ALU is the default late 2:1 arm.
      always_comb begin
        other_any = |other_sel;
        other_res = '0;
        for (int j = NFU - 1; j >= 0; j--) begin
          if (other_sel[j]) other_res = other_dat[j];
        end
        fast_res = other_any ? other_res : fu_alu_result[ALU_I];
      end

      assign wb[l] = '{
        valid:     win_valid[P] && win[P].dest_en,
        dest_preg: win[P].dest_preg,
        result:    fast_res,
        fresult:   win[P].fresult,
        rob_idx:   win[P].rob_idx,
        rob_flag:  win[P].rob_flag,
        dest_en:   win[P].dest_en,
        op:        win[P].op
      };
    end
  end

endmodule

`default_nettype wire
