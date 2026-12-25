// Ref: back-end/Idu.cpp  class Idu  (comb_branch / comb_decode / comb_fire / seq)
`default_nettype none

// Idu top: pure combinational 8-wide decoder (with 8-bank FTQ dispatch window guard; back_br_redirect lives in
// back_top).
module idu
  import ttg_cfg_pkg::*;
  import ftq_ibuf_pkg::ib_entry_t, ftq_ibuf_pkg::FTQ_PC_BANKS;
  import ren_pkg::ren_inst_t;
(
  // ftq_ibuf issue group
  input  logic [DECODE_WIDTH-1:0] ibuf2idu_valid,
  input  ib_entry_t               ibuf2idu_entry [DECODE_WIDTH],
  // rename ready, ROB flush, mispredict broadcast (from back_top u_br_redirect)
  input  logic                    ren2dec_ready,
  input  logic                    rob_bcast_flush,
  input  logic                    dec_bcast_mispred,
  // dec2ren
  output logic [DECODE_WIDTH-1:0] dec2ren_valid,
  output ren_inst_t               dec2ren_uop [DECODE_WIDTH],
  // idu_consume
  output logic [DECODE_WIDTH-1:0] idu_consume_fire
);

  // 8-bank FTQ dispatch window guard (Idu.cpp): stop the prefix at the first lane whose ftq_idx is outside the
  // FTQ_PC_BANKS-entry window that starts at lane 0 (Wave 7.5 W7.5-C: split 3b+3b parallel compare + shared base_hi+1
  // + explicit 3-level balanced prefix AND tree; bit-exact with ftq_in_window).
  localparam int FTQ_BANK_W = $clog2(FTQ_PC_BANKS);
  localparam int FTQ_HI_W   = FTQ_IDX_WIDTH - FTQ_BANK_W;

  logic [FTQ_BANK_W-1:0]   base_lo;
  logic [FTQ_HI_W-1:0]     base_hi, base_hi_p1;
  logic [DECODE_WIDTH-1:1] raw_ok;
  logic [DECODE_WIDTH-1:0] p_ok, lane_valid;
  logic                    fire_gate;

  assign base_lo    = ibuf2idu_entry[0].ftq_idx[FTQ_BANK_W-1:0];
  assign base_hi    = ibuf2idu_entry[0].ftq_idx[FTQ_IDX_WIDTH-1:FTQ_BANK_W];
  assign base_hi_p1 = base_hi + FTQ_HI_W'(1);
  assign fire_gate  = ren2dec_ready && !rob_bcast_flush && !dec_bcast_mispred;

  always_comb begin
    for (int i = 1; i < DECODE_WIDTH; i++) begin
      logic [FTQ_BANK_W-1:0] lo_i;
      logic [FTQ_HI_W-1:0]   hi_i;
      logic                  eq_hi, eq_hp1, lt_lo, win_ok;
      lo_i      = ibuf2idu_entry[i].ftq_idx[FTQ_BANK_W-1:0];
      hi_i      = ibuf2idu_entry[i].ftq_idx[FTQ_IDX_WIDTH-1:FTQ_BANK_W];
      eq_hi     = (hi_i == base_hi);
      eq_hp1    = (hi_i == base_hi_p1);
      lt_lo     = (lo_i < base_lo);
      win_ok    = lt_lo ? eq_hp1 : eq_hi;
      raw_ok[i] = !ibuf2idu_valid[i] || win_ok;
    end
  end

  logic g12, g34, g56, p4, g35, g36, g57;
  assign g12 = raw_ok[1] && raw_ok[2];
  assign g34 = raw_ok[3] && raw_ok[4];
  assign g56 = raw_ok[5] && raw_ok[6];
  assign p4  = g12 && g34;
  assign g35 = g34 && raw_ok[5];
  assign g36 = g34 && g56;
  assign g57 = g56 && raw_ok[7];

  assign p_ok[0] = 1'b1;
  assign p_ok[1] = raw_ok[1];
  assign p_ok[2] = g12;
  assign p_ok[3] = g12 && raw_ok[3];
  assign p_ok[4] = p4;
  assign p_ok[5] = g12 && g35;
  assign p_ok[6] = g12 && g36;
  assign p_ok[7] = p4  && g57;

  // ---- decode lanes ----
  for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_lane
    assign lane_valid[i]       = ibuf2idu_valid[i] && p_ok[i];
    assign dec2ren_valid[i]    = lane_valid[i];
    assign idu_consume_fire[i] = lane_valid[i] && fire_gate;

    idu_decoder u_dec (
      .entry_inst(ibuf2idu_entry[i].inst),
      .entry_page_fault_inst(ibuf2idu_entry[i].page_fault_inst),
      .entry_pf_inst_hi(ibuf2idu_entry[i].pf_inst_hi),
      .entry_ftq_idx(ibuf2idu_entry[i].ftq_idx),
      .entry_ftq_offset(ibuf2idu_entry[i].ftq_offset),
      .entry_ftq_is_last(ibuf2idu_entry[i].ftq_is_last),
      .uop_diag_val(dec2ren_uop[i].diag_val),
      .uop_dest_areg(dec2ren_uop[i].dest_areg),
      .uop_src1_areg(dec2ren_uop[i].src1_areg),
      .uop_src2_areg(dec2ren_uop[i].src2_areg),
      .uop_ftq_idx(dec2ren_uop[i].ftq_idx),
      .uop_ftq_offset(dec2ren_uop[i].ftq_offset),
      .uop_ftq_is_last(dec2ren_uop[i].ftq_is_last),
      .uop_type(dec2ren_uop[i].inst_type),
      .uop_dest_en(dec2ren_uop[i].dest_en),
      .uop_src1_en(dec2ren_uop[i].src1_en),
      .uop_src2_en(dec2ren_uop[i].src2_en),
      .uop_is_atomic(dec2ren_uop[i].is_atomic),
      .uop_src1_is_pc(dec2ren_uop[i].src1_is_pc),
      .uop_src2_is_imm(dec2ren_uop[i].src2_is_imm),
      .uop_is_word(dec2ren_uop[i].is_word),
      .uop_func3(dec2ren_uop[i].func3),
      .uop_func7(dec2ren_uop[i].func7),
      .uop_imm(dec2ren_uop[i].imm),
      .uop_csr_idx(dec2ren_uop[i].csr_idx),
      .uop_page_fault_inst(dec2ren_uop[i].page_fault_inst),
      .uop_pf_inst_hi(dec2ren_uop[i].pf_inst_hi),
      .uop_illegal_inst(dec2ren_uop[i].illegal_inst),
      .uop_dest_fp(dec2ren_uop[i].dest_fp),
      .uop_src1_fp(dec2ren_uop[i].src1_fp),
      .uop_src2_fp(dec2ren_uop[i].src2_fp),
      .uop_src3_en(dec2ren_uop[i].src3_en),
      .uop_src3_areg(dec2ren_uop[i].src3_areg),
      .uop_fp_cls(dec2ren_uop[i].fp_cls)
    );
  end

`ifndef SYNTHESIS
  if (DECODE_WIDTH != 8) begin : g_dw_check
    $error("idu balanced 3-level prefix AND tree expects DECODE_WIDTH == 8");
  end
`endif

endmodule

`default_nettype wire
