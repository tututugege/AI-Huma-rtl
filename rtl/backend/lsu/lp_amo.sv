// Ref: back-end/Lsu/LsuPipeRequests.cpp (amo_step / dis2lsu / lsu2dcache_ldq), LsuPipeWriteback.cpp (lp_amo)
`default_nettype none

// 1-entry Post-STQ AMO.RMW engine (Candidate 2):
//   Decouples AMO.RMW (amoadd..amomaxu) completely from LDQ, IQ_STD src1, PRF borrow, and SDU.
//   Executes only at STQ head with empty Micro-WCB: reuses idle DCache load port 0 (RAM, VIPT va preserved)
//   or lp_unc (MMIO), runs a dedicated 1-cycle registered 64-bit AMO ALU, writes post-ALU new_val into
//   sq[amo_stq].data, and returns old_val via lp_wb's lowest-priority SC load WB slot without disturbing lp_rsv.
//   Memory is NEVER modified until ROB commits the AMO and normal post-commit lp_wcb / lp_unc drains it.
module lp_amo
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import dis_pkg::AMO_ADD, dis_pkg::AMO_SWAP, dis_pkg::AMO_XOR, dis_pkg::AMO_OR, dis_pkg::AMO_AND,
         dis_pkg::AMO_MIN, dis_pkg::AMO_MAX, dis_pkg::AMO_MINU, dis_pkg::AMO_MAXU;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL, memcpu_pkg::replay_wait;
#(
  parameter bit USE_EXT_SIDECAR = 1'b0
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  rb_flush,
  input  logic                  rb_head_valid,
  input  logic [ROBW-1:0]       rb_head_rob_idx,
  // Dispatch lane-0 AMO.RMW allocation
  input  logic                  dis_amo_rmw,
  input  logic [4:0]            dis_amo_op,
  input  logic                  dis_st0_v,
  input  logic [ROBW-1:0]       dis_st0_rob_idx,
  input  logic                  dis_st0_rob_flag,
  input  logic [SQW-1:0]        stq_tail,
  // Registered STQ & Micro-WCB state (cycle-start views)
  /* verilator lint_off UNUSEDSIGNAL */  // only pa_v / pf / ma / paddr / vaddr / mmio / func3 / dest_preg are read
  input  lp_stq_t               sq [SQ],
  /* verilator lint_on UNUSEDSIGNAL */
  input  lp_stq_nc_t            sq_nc,
  input  logic [SQW-1:0]        head_q,
  input  logic                  wcb_any_valid,
  // SDU operand capture (raw rs2)
  input  lp_std_t               sdw [NSD],
  // DCache load port 0 launch / response + MSHR fill wake
  input  logic                  agl0_occ,
  input  logic                  ld_retry_busy0,
  input  logic                  dcl_valid0,
  input  logic                  dcl_req_id0_is_pf,
  input  logic [LMW-1:0]        dcl_req_id0_idx,
  input  logic [EPW-1:0]        dcl_req_id0_ep,
  input  logic [XLEN_BITS-1:0]  dcl_data0,
  input  logic [1:0]            dcl_replay0,
  // A1-v2: Cycle-3 pure-FF PA verification sideband on port 0
  input  logic                  dcl_s3_valid0,
  input  logic                  dcl_s3_id0_is_pf,
  input  logic [LMW-1:0]        dcl_s3_id0_idx,
  input  logic [EPW-1:0]        dcl_s3_id0_ep,
  input  logic [1:0]            dcl_s3_replay0,
  input  logic                  dcl_s3_verify_fail0,
  input  logic                  dcl_s3_wb_fwd0,
  // A1-v2: Cycle-4 registered WriteBuffer / fr_word forwarding sideband on port 0
  input  logic                  dcl_wbf_valid0,
  input  logic                  dcl_wbf_id0_is_pf,
  input  logic [LMW-1:0]        dcl_wbf_id0_idx,
  input  logic [EPW-1:0]        dcl_wbf_id0_ep,
  input  logic [XLEN_BITS-1:0]  dcl_wbf_data0,
  input  logic                  fill_valid,
  input  logic [LINEW-1:0]      fill_line,
  // Uncached MMIO unit handshake
  input  logic                  unc_valid_post_resp,
  input  logic                  mmio_amo_resp,
  input  logic [XLEN_BITS-1:0]  periph_rdata,
  // lp_wb lowest-priority load WB handshake
  input  logic                  amo_wb_fire,
  // STQ masking & post-ALU store-data writeback
  output logic [SQ-1:0]         amo_stq_mask,
  output logic                  amo_stq_wr_v,
  output logic [XLEN_BITS-1:0]  amo_stq_wr_data,
  // DCache load port 0 reservation & request
  output logic                  amo_want_dcl0,
  output logic                  amo_dc_fire,
  output logic [PA_BITS-1:0]    amo_dc_addr,
  output logic [38:0]           amo_dc_va,
  output logic [30:0]           amo_dc_id,
  // MMIO read claim into lp_unc
  output logic                  amo_mmio_set,
  output logic [PA_BITS-1:0]    amo_mmio_addr,
  output logic [2:0]            amo_mmio_func3,
  output logic [SQW-1:0]        amo_mmio_idx,
  // lp_wb payload
  output logic                  amo_wb_v,
  output logic [SQW-1:0]        amo_wb_stq,
  output logic                  amo_wb_pf,
  output logic                  amo_wb_ma,
  output logic                  amo_wb_dest_en,
  output logic [PRFW-1:0]       amo_wb_dest,
  output logic [ROBW-1:0]       amo_wb_rob,
  output logic                  amo_wb_rob_flag,
  output logic [XLEN_BITS-1:0]  amo_wb_vaddr,
  output logic [XLEN_BITS-1:0]  amo_wb_old
);

  typedef enum logic [2:0] {
    AMO_IDLE    = 3'd0,
    AMO_WAIT    = 3'd1,
    AMO_RD      = 3'd2,
    AMO_RD_WAIT = 3'd3,
    AMO_COMP    = 3'd4,
    AMO_WB      = 3'd5
  } lp_amo_st_t;

  lp_amo_st_t           amo_st_q;
  logic [SQW-1:0]       amo_stq_q;
  logic [ROBW-1:0]      amo_rob_q;
  logic                 amo_rob_flag_q;
  logic [4:0]           amo_op_q;
  logic                 amo_is_w_q;
  logic                 amo_mmio_q;
  logic                 amo_pf_q;
  logic                 amo_ma_q;
  logic [PRFW-1:0]      amo_dest_q;
  logic [PA_BITS-1:0]   amo_paddr_q;
  logic [XLEN_BITS-1:0] amo_vaddr_q;
  logic                 amo_rs2_v_q;
  logic [XLEN_BITS-1:0] amo_rs2_q;
  logic [XLEN_BITS-1:0] amo_old_q;
  logic [XLEN_BITS-1:0] amo_c2_data_q;
  logic [EPW-1:0]       amo_ep_q;
  logic [RWW-1:0]       amo_rwait_q;
  logic [1:0]           amo_rtype_q;

  // ---- Registered STQ view for active AMO entry ----
  /* verilator lint_off UNUSEDSIGNAL */  // only pa_v/pf/ma/paddr/vaddr/mmio/func3/dest_preg (+ SVA) read
  lp_stq_t sq_a;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [XLEN_BITS-1:0] sq_a_vaddr;
  assign sq_a       = sq[amo_stq_q];
  assign sq_a_vaddr = USE_EXT_SIDECAR ? stq_unpack_va(sq_a.vaddr[40:0], amo_stq_q, sq_nc) : sq_a.vaddr;

  // ---- SDU raw rs2 capture during AMO_WAIT ----
  logic                 sdu_hit;
  logic [XLEN_BITS-1:0] sdu_data;
  always_comb begin
    sdu_hit  = 1'b0;
    sdu_data = '0;
    if (amo_st_q == AMO_WAIT) begin
      for (int k = 0; k < NSD; k++) begin
        if (sdw[k].v && (sdw[k].stq == amo_stq_q) &&
            (sdw[k].rob_idx == amo_rob_q) && (sdw[k].rob_flag == amo_rob_flag_q)) begin
          sdu_hit  = 1'b1;
          sdu_data = sdw[k].data;
        end
      end
    end
  end

  // ---- DCache load port 0 launch & response matching ----
  logic [EPW-1:0]       amo_ep_next;
  logic                 dcl_resp_hit, dcl_resp_ok, dcl_resp_rep, dcl_s3_hit, dcl_wbf_hit;
  logic [XLEN_BITS-1:0] dcl_s3_old_val, dcl_wbf_old_val, mmio_old_val;
  logic                 fill_hit_w, fill_full_w;

  assign amo_want_dcl0 = (amo_st_q == AMO_RD) && !amo_mmio_q && (amo_rwait_q == '0);
  assign amo_dc_fire   = amo_want_dcl0 && !agl0_occ && !ld_retry_busy0 && !rb_flush;
  assign amo_ep_next   = amo_ep_q + EPW'(1);
  assign amo_dc_addr   = amo_paddr_q;
  assign amo_dc_va     = amo_vaddr_q[38:0];
  assign amo_dc_id     = 31'({amo_ep_next, LMW'(63)});

  assign dcl_resp_hit    = (amo_st_q == AMO_RD_WAIT) && !amo_mmio_q && dcl_valid0 && !dcl_req_id0_is_pf &&
                           (dcl_req_id0_idx == LMW'(63)) && (dcl_req_id0_ep == amo_ep_q);
  assign dcl_resp_ok     = dcl_resp_hit && (dcl_replay0 == REPLAY_HIT);
  assign dcl_resp_rep    = dcl_resp_hit && (dcl_replay0 != REPLAY_HIT);
  assign dcl_s3_hit      = (amo_st_q == AMO_RD_WAIT) && !amo_mmio_q && dcl_s3_valid0 && !dcl_s3_id0_is_pf &&
                           (dcl_s3_id0_idx == LMW'(63)) && (dcl_s3_id0_ep == amo_ep_q);
  assign dcl_wbf_hit     = (amo_st_q == AMO_RD_WAIT) && !amo_mmio_q && dcl_wbf_valid0 && !dcl_wbf_id0_is_pf &&
                           (dcl_wbf_id0_idx == LMW'(63)) && (dcl_wbf_id0_ep == amo_ep_q);
  assign dcl_s3_old_val  = extract_data(amo_c2_data_q, amo_paddr_q[OW-1:0], amo_is_w_q ? 3'd2 : 3'd3);
  assign dcl_wbf_old_val = extract_data(dcl_wbf_data0, amo_paddr_q[OW-1:0], amo_is_w_q ? 3'd2 : 3'd3);
  assign mmio_old_val    = amo_is_w_q ? {{32{periph_rdata[31]}}, periph_rdata[31:0]} : periph_rdata;

  assign fill_hit_w    = fill_valid && (amo_rtype_q == REPLAY_MSHR_HIT) &&
                         (amo_paddr_q[PA_BITS-1:DCACHE_OFFSET_BITS] == fill_line);
  assign fill_full_w   = fill_valid && (amo_rtype_q == REPLAY_MSHR_FULL);

  // ---- MMIO read launch through lp_unc ----
  assign amo_mmio_set   = (amo_st_q == AMO_RD) && amo_mmio_q && !unc_valid_post_resp &&
                          rb_head_valid && (rb_head_rob_idx == amo_rob_q) && !rb_flush;
  assign amo_mmio_addr  = amo_paddr_q;
  assign amo_mmio_func3 = amo_is_w_q ? 3'd2 : 3'd3;
  assign amo_mmio_idx   = amo_stq_q;

  // ---- Dedicated 64-bit AMO read-modify-write ALU (runs only in AMO_COMP, pure FF -> STQ) ----
  logic                 lt_s, lt_u;
  logic [XLEN_BITS-1:0] amo_new_val;
  always_comb begin
    lt_s = amo_is_w_q ? ($signed(amo_old_q[31:0]) < $signed(amo_rs2_q[31:0]))
                      : ($signed(amo_old_q)       < $signed(amo_rs2_q));
    lt_u = amo_is_w_q ? (amo_old_q[31:0] < amo_rs2_q[31:0])
                      : (amo_old_q       < amo_rs2_q);
    case (amo_op_q)
      AMO_ADD:  amo_new_val = amo_old_q + amo_rs2_q;
      AMO_SWAP: amo_new_val = amo_rs2_q;
      AMO_XOR:  amo_new_val = amo_old_q ^ amo_rs2_q;
      AMO_OR:   amo_new_val = amo_old_q | amo_rs2_q;
      AMO_AND:  amo_new_val = amo_old_q & amo_rs2_q;
      AMO_MIN:  amo_new_val = lt_s ? amo_old_q : amo_rs2_q;
      AMO_MAX:  amo_new_val = lt_s ? amo_rs2_q : amo_old_q;
      AMO_MINU: amo_new_val = lt_u ? amo_old_q : amo_rs2_q;
      AMO_MAXU: amo_new_val = lt_u ? amo_rs2_q : amo_old_q;
      default:  amo_new_val = amo_rs2_q;
    endcase
  end

  // ---- STQ masking & AMO_COMP store-data write ----
  always_comb begin
    amo_stq_mask = '0;
    if (amo_st_q != AMO_IDLE) amo_stq_mask[amo_stq_q] = 1'b1;
  end
  assign amo_stq_wr_v    = (amo_st_q == AMO_COMP) && !rb_flush;
  assign amo_stq_wr_data = amo_new_val;

  // ---- lp_wb payload outputs (pure FF) ----
  assign amo_wb_v        = (amo_st_q == AMO_WB);
  assign amo_wb_stq      = amo_stq_q;
  assign amo_wb_pf       = amo_pf_q;
  assign amo_wb_ma       = amo_ma_q;
  assign amo_wb_dest_en  = !(amo_pf_q || amo_ma_q) && (amo_dest_q != '0);
  assign amo_wb_dest     = (amo_pf_q || amo_ma_q) ? PRFW'(0) : amo_dest_q;
  assign amo_wb_rob      = amo_rob_q;
  assign amo_wb_rob_flag = amo_rob_flag_q;
  assign amo_wb_vaddr    = amo_vaddr_q;
  assign amo_wb_old      = amo_old_q;

  // ---- Sequential FSM (matches RealLsu::dis2lsu / exe2lsu / amo_step / mmio_in / dcache_load_responses) ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      amo_st_q       <= AMO_IDLE;
      amo_stq_q      <= '0;
      amo_rob_q      <= '0;
      amo_rob_flag_q <= 1'b0;
      amo_op_q       <= '0;
      amo_is_w_q     <= 1'b0;
      amo_mmio_q     <= 1'b0;
      amo_pf_q       <= 1'b0;
      amo_ma_q       <= 1'b0;
      amo_dest_q     <= '0;
      amo_paddr_q    <= '0;
      amo_vaddr_q    <= '0;
      amo_rs2_v_q    <= 1'b0;
      amo_rs2_q      <= '0;
      amo_old_q      <= '0;
      amo_c2_data_q  <= '0;
      amo_ep_q       <= '0;
      amo_rwait_q    <= '0;
      amo_rtype_q    <= 2'd0;
    end else if (rb_flush) begin
      // Flush kills any speculative/uncommitted AMO cleanly; amo_ep_q never resets so stale DCache hits miss epoch
      amo_st_q    <= AMO_IDLE;
      amo_rs2_v_q <= 1'b0;
    end else begin
      if (sdu_hit) begin
        amo_rs2_q   <= sdu_data;
        amo_rs2_v_q <= 1'b1;
      end

      case (amo_st_q)
        AMO_IDLE: begin
          if (dis_amo_rmw && dis_st0_v) begin
            amo_st_q       <= AMO_WAIT;
            amo_stq_q      <= stq_tail;
            amo_rob_q      <= dis_st0_rob_idx;
            amo_rob_flag_q <= dis_st0_rob_flag;
            amo_op_q       <= dis_amo_op;
            amo_rs2_v_q    <= 1'b0;
            amo_rs2_q      <= '0;
            amo_rwait_q    <= '0;
            amo_rtype_q    <= 2'd0;
          end
        end

        AMO_WAIT: begin
          if (sq_a.pf || sq_a.ma) begin
            amo_st_q    <= AMO_WB;
            amo_pf_q    <= sq_a.pf;
            amo_ma_q    <= sq_a.ma;
            amo_vaddr_q <= sq_a_vaddr;
            amo_dest_q  <= '0;
            amo_is_w_q  <= (sq_a.func3[1:0] == 2'd2);
            amo_mmio_q  <= 1'b0;
            amo_old_q   <= '0;
          end else if (sq_a.pa_v && amo_rs2_v_q && (head_q == amo_stq_q) && !wcb_any_valid) begin
            amo_st_q    <= AMO_RD;
            amo_pf_q    <= 1'b0;
            amo_ma_q    <= 1'b0;
            amo_paddr_q <= sq_a.paddr;
            amo_vaddr_q <= sq_a_vaddr;
            amo_mmio_q  <= sq_a.mmio;
            amo_is_w_q  <= (sq_a.func3[1:0] == 2'd2);
            amo_dest_q  <= sq_a.dest_preg;
            amo_rwait_q <= '0;
            amo_rtype_q <= 2'd0;
          end
        end

        AMO_RD: begin
          if (!amo_mmio_q) begin
            if (amo_rwait_q != '0) begin
              amo_rwait_q <= (fill_hit_w || fill_full_w) ? RWW'(0) : (amo_rwait_q - RWW'(1));
            end else if (amo_dc_fire) begin
              amo_ep_q <= amo_ep_next;
              amo_st_q <= AMO_RD_WAIT;
            end
          end else if (amo_mmio_set) begin
            amo_st_q <= AMO_RD_WAIT;
          end
        end

        AMO_RD_WAIT: begin
          if (!amo_mmio_q) begin
            if (dcl_resp_ok) begin
              // A1-v2: latch raw Cycle-2 word; Cycle-3 dcl_s3_hit confirms PA hit before AMO_COMP
              amo_c2_data_q <= dcl_data0;
            end else if (dcl_resp_rep) begin
              amo_rtype_q <= dcl_replay0;
              amo_rwait_q <= replay_wait(dcl_replay0);
              amo_st_q    <= AMO_RD;
            end
            if (dcl_s3_hit) begin
              if (!dcl_s3_verify_fail0) begin
                amo_old_q <= dcl_s3_old_val;
                amo_st_q  <= AMO_COMP;
              end else if (!dcl_s3_wb_fwd0) begin
                amo_rtype_q <= dcl_s3_replay0;
                amo_rwait_q <= replay_wait(dcl_s3_replay0);
                amo_st_q    <= AMO_RD;
              end
            end else if (dcl_wbf_hit) begin
              amo_old_q <= dcl_wbf_old_val;
              amo_st_q  <= AMO_COMP;
            end
          end else if (mmio_amo_resp) begin
            amo_old_q <= mmio_old_val;
            amo_st_q  <= AMO_COMP;
          end
        end

        AMO_COMP: begin
          amo_st_q <= AMO_WB;
        end

        AMO_WB: begin
          if (amo_wb_fire) begin
            amo_st_q    <= AMO_IDLE;
            amo_rs2_v_q <= 1'b0;
          end
        end

        default: begin
          amo_st_q    <= AMO_IDLE;
          amo_rs2_v_q <= 1'b0;
        end
      endcase
    end
  end

`ifndef SYNTHESIS
  // 1-entry exclusivity: dispatch never issues a second AMO.RMW while lp_amo is busy
  assert property (@(posedge clk) disable iff (!rst_n)
    (dis_amo_rmw && dis_st0_v && !rb_flush) |-> (amo_st_q == AMO_IDLE))
    else $error("[lp_amo] AMO.RMW dispatched while lp_amo busy (state=%0d)", amo_st_q);

  // AMO_RD only launches once all older stores and Micro-WCB entries have drained
  assert property (@(posedge clk) disable iff (!rst_n)
    (amo_dc_fire || amo_mmio_set) |-> ((head_q == amo_stq_q) && !wcb_any_valid && !sq_a.cmt))
    else $error("[lp_amo] AMO read launched without STQ head/WCB drain or already committed");

  // Flush never leaves lp_amo active or writes STQ data
  assert property (@(posedge clk) disable iff (!rst_n)
    rb_flush |-> (!amo_dc_fire && !amo_mmio_set && !amo_stq_wr_v))
    else $error("[lp_amo] side effect active during rb_flush");

  // AMO_COMP writes post-ALU data strictly to uncommitted STQ entry
  assert property (@(posedge clk) disable iff (!rst_n)
    amo_stq_wr_v |-> (!sq_a.cmt && !sq_a.data_v && !sq_a.wbp && !sq_a.wbd))
    else $error("[lp_amo] AMO_COMP wrote to unexpected STQ[%0d] state", amo_stq_q);
`endif

endmodule

`default_nettype wire
