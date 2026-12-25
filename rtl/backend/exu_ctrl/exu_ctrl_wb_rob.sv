// Ref: back-end/Exu/Exu.cpp  Exu::comb_fu2exu_collect (exu2rob from FU winners and from Lsu write-back)
`default_nettype none

// Completion reports to the Rob (packed xc_rob_wb_t per ROB_WB channel).
// The 7 LSU channels (LD + STA) are registered 1 cycle here to cut u_lsu/lp_wb -> rob_core/trap_val_q.
module exu_ctrl_wb_rob
  import ttg_cfg_pkg::*;
  import exu_ctrl_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     flush,
  input  logic                     mispred,
  input  logic [ROB_IDX_WIDTH-1:0] kill_rob_idx,
  input  logic                     kill_rob_flag,
  input  logic [ISSUE_WIDTH-1:0]   win_valid,
  input  xc_done_t                 win    [ISSUE_WIDTH],
  input  xc_lsu_wb_t               ld_wb   [LSU_LOAD_WB_WIDTH],
  input  xc_lsu_wb_t               sta_wb  [LSU_STA_COUNT],
  input  xc_vio_req_t              vio_in  [LSU_STA_COUNT],
  output xc_rob_wb_t               wb      [ROB_WB_WIDTH],
  output xc_vio_req_t              vio_out [LSU_STA_COUNT]
);

  for (genvar c = 0; c < ROB_WB_WIDTH; c++) begin : g_ch
    localparam bit IS_ALU = (c >= ROB_WB_ALU_BASE) && (c < ROB_WB_ALU_BASE + ALU_NUM);
    localparam bit IS_LD  = (c >= ROB_WB_LD_BASE)  && (c < ROB_WB_LD_BASE  + LSU_LOAD_WB_WIDTH);
    localparam bit IS_STA = (c >= ROB_WB_STA_BASE) && (c < ROB_WB_STA_BASE + LSU_STA_COUNT);
    localparam bit IS_STD = (c >= ROB_WB_STD_BASE) && (c < ROB_WB_STD_BASE + LSU_SDU_COUNT);
    localparam int P = IS_ALU ? (IQ_ALU_PORT_BASE + (c - ROB_WB_ALU_BASE))
                     : IS_STD ? (IQ_STD_PORT_BASE + (c - ROB_WB_STD_BASE))
                              : (IQ_FP_PORT_BASE  + (c - ROB_WB_FP_BASE));
    if (IS_LD || IS_STA) begin : g_lsu
      localparam int I = IS_LD ? (c - ROB_WB_LD_BASE) : (c - ROB_WB_STA_BASE);
      logic                     in_v, in_dropped, out_dropped;
      logic [ROB_IDX_WIDTH-1:0] in_rob_idx, rob_idx_q;
      logic                     in_rob_flag, rob_flag_q;
      logic [XLEN_BITS-1:0]     in_result, result_q;
      logic                     in_pf_load, pf_load_q;
      logic                     in_pf_store, pf_store_q;
      logic                     in_ma_load, ma_load_q;
      logic                     in_ma_store, ma_store_q;
      logic                     v_q;

      assign in_rob_idx    = IS_LD ? ld_wb[I].rob_idx          : sta_wb[I].rob_idx;
      assign in_rob_flag   = IS_LD ? ld_wb[I].rob_flag         : sta_wb[I].rob_flag;
      assign in_result     = IS_LD ? ld_wb[I].result           : sta_wb[I].result;
      assign in_pf_load    = IS_LD && ld_wb[I].page_fault_load;
      assign in_pf_store   = IS_LD ? ld_wb[I].page_fault_store : sta_wb[I].page_fault_store;
      assign in_ma_load    = IS_LD && ld_wb[I].misalign_load;
      assign in_ma_store   = IS_LD ? ld_wb[I].misalign_store   : sta_wb[I].misalign_store;
      assign in_dropped    = flush || xc_killed(mispred, in_rob_idx, in_rob_flag, kill_rob_idx, kill_rob_flag);
      assign in_v          = (IS_LD ? ld_wb[I].valid : sta_wb[I].valid) && !in_dropped;

      always_ff @(posedge clk) begin
        if (!rst_n) begin
          v_q          <= 1'b0;
          rob_idx_q    <= '0;
          rob_flag_q   <= 1'b0;
          result_q     <= '0;
          pf_load_q    <= 1'b0;
          pf_store_q   <= 1'b0;
          ma_load_q    <= 1'b0;
          ma_store_q   <= 1'b0;
        end else begin
          v_q <= in_v;
          if (in_v) begin
            rob_idx_q    <= in_rob_idx;
            rob_flag_q   <= in_rob_flag;
            result_q     <= in_result;
            pf_load_q    <= in_pf_load;
            pf_store_q   <= in_pf_store;
            ma_load_q    <= in_ma_load;
            ma_store_q   <= in_ma_store;
          end
        end
      end

      assign out_dropped = flush || xc_killed(mispred, rob_idx_q, rob_flag_q, kill_rob_idx, kill_rob_flag);
      assign wb[c] = '{
        valid:            v_q && !out_dropped,
        rob_idx:          rob_idx_q,
        op:               IS_LD ? dis_pkg::UOP_LOAD : dis_pkg::UOP_STA,
        result:           result_q,
        page_fault_load:  pf_load_q,
        page_fault_store: pf_store_q,
        misalign_load:    ma_load_q,
        misalign_store:   ma_store_q,
        fflags:           '0,
        illegal:          1'b0
      };
    end else begin : g_fu
      assign wb[c] = '{
        valid:            win_valid[P],
        rob_idx:          win[P].rob_idx,
        op:               win[P].op,
        result:           '0,
        page_fault_load:  1'b0,
        page_fault_store: 1'b0,
        misalign_load:    1'b0,
        misalign_store:   1'b0,
        fflags:           win[P].fflags,
        illegal:          win[P].illegal
      };
    end
  end

  // RawQueue violation requests (2-stage registered inside lp_rawq as 64->8 | s3_q | 8->1 | vio_req_q;
  // apply final Cycle T+3 flush/mispred kill filter here before forwarding to ROB)
  for (genvar s = 0; s < LSU_STA_COUNT; s++) begin : g_vio
    logic vout_drop;
    assign vout_drop = flush || xc_killed(mispred, vio_in[s].rob_idx, vio_in[s].rob_flag, kill_rob_idx, kill_rob_flag);
    assign vio_out[s] = '{
      valid:    vio_in[s].valid && !vout_drop,
      rob_idx:  vio_in[s].rob_idx,
      rob_flag: vio_in[s].rob_flag
    };
  end

endmodule

`default_nettype wire
