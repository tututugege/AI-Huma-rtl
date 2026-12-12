// Ref: front-end/BPU/BpuFtb.h  FtbTab / mirror_ent_to_ftb0 (uFTB: 64x4=256 compact FF, FastFill)
`default_nettype none

module bpu_uftb import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::SRAM_SWEEP_AW; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  // 0-cycle combinational S0 lookup
  input  logic [XLEN_BITS-1:0] rd_base,
  output logic                 rd_hit,
  output ftb_ent_t             rd_ent,
  // Single muxed write port (Priority: commit mirror > S2 FastFill)
  input  logic                 wr_en,
  input  logic [XLEN_BITS-1:0] wr_base,
  input  ftb_ent_t             wr_ent,
  input  logic                 wr_has_taken,
  // Predecode false-branch slot clear
  input  logic                 clr_en,
  input  logic [XLEN_BITS-1:0] clr_base,
  input  logic [XLEN_BITS-1:0] clr_pc
);

  localparam int SETS  = FTB_S0_SETS;
  localparam int WAYS  = FTB_S0_WAYS;
  localparam int SET_W = $clog2(SETS);
  localparam int WAY_W = $clog2(WAYS);

  typedef uftb_ent_t [WAYS-1:0] uset_t;

  uset_t                      ff_mem_q [SETS];
  logic [SETS-1:0][WAYS-1:0]  valid_q;
  logic [SET_W-1:0]           rd_s, wr_s, clr_s;
  logic [FTB_S0_TAG_W-1:0]    rd_tg, wr_tg, clr_tg;
  logic                       hit_found, inv_found, any_slot_v, do_wr, do_touch, do_clr;
  logic [WAY_W-1:0]           hit_w, inv_w, sel_w, plru_vic;
  uftb_ent_t                  cand_ent;
  uset_t                      wr_set_next, clr_set_next;
  logic [WAYS-1:0]            wr_v_next, clr_v_next;

  assign rd_s   = SET_W'(ftb_set_hash(rd_base, SET_W));
  assign wr_s   = SET_W'(ftb_set_hash(wr_base, SET_W));
  assign clr_s  = SET_W'(ftb_set_hash(clr_base, SET_W));
  assign rd_tg  = FTB_S0_TAG_W'(ftb_tag_hash(rd_base, SET_W, FTB_S0_TAG_W));
  assign wr_tg  = FTB_S0_TAG_W'(ftb_tag_hash(wr_base, SET_W, FTB_S0_TAG_W));
  assign clr_tg = FTB_S0_TAG_W'(ftb_tag_hash(clr_base, SET_W, FTB_S0_TAG_W));

  bpu_plru #(.SETS(SETS), .WAYS(WAYS)) u_plru (
    .clk, .rst_n, .rst_sw_addr,
    .rd_set    (wr_s),
    .victim_way(plru_vic),
    .touch_en  (do_touch),
    .touch_set (wr_s),
    .touch_way (sel_w)
  );

  // Ref: BpuFtb::mirror_ent_to_ftb0 (commit mirror or S2 FastFill)
  always_comb begin
    uset_t           s_cur;
    logic [WAYS-1:0] v_cur;
    s_cur          = ff_mem_q[wr_s];
    v_cur          = valid_q[wr_s];
    cand_ent       = '0;
    cand_ent.valid = 1'b1;
    cand_ent.tag   = wr_tg;
    any_slot_v     = 1'b0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      if (wr_ent.s[k].valid &&
          ((wr_ent.s[k].br_type == BR_RET) || ftb_s0_tgt_fits(wr_base, sv39_unpack(wr_ent.s[k].target)))) begin
        cand_ent.s[k] = '{
          valid:   1'b1,
          offset:  wr_ent.s[k].offset,
          carried: wr_ent.s[k].carried,
          is_rvc:  wr_ent.s[k].is_rvc,
          br_type: wr_ent.s[k].br_type,
          ctr:     wr_ent.s[k].ctr,
          tgt20:   wr_ent.s[k].target[FTB_S0_TGT_B-1:0]
        };
        any_slot_v = 1'b1;
      end
    end

    hit_found = 1'b0; hit_w = '0;
    inv_found = 1'b0; inv_w = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (!hit_found && v_cur[w] && (s_cur[w].tag == wr_tg)) begin
        hit_found = 1'b1; hit_w = WAY_W'(w);
      end
      if (!inv_found && !v_cur[w]) begin
        inv_found = 1'b1; inv_w = WAY_W'(w);
      end
    end

    sel_w       = hit_found ? hit_w : (inv_found ? inv_w : plru_vic);
    wr_set_next = s_cur;
    wr_v_next   = v_cur;
    do_wr       = 1'b0;
    do_touch    = 1'b0;
    if (wr_en) begin
      if (hit_found) begin
        do_wr = 1'b1;
        if (any_slot_v) begin
          wr_set_next[hit_w] = cand_ent;
          wr_v_next[hit_w]   = 1'b1;
          do_touch           = 1'b1;
        end else begin
          wr_set_next[hit_w].valid = 1'b0;
          wr_v_next[hit_w]         = 1'b0;
        end
      end else if (wr_has_taken && any_slot_v) begin
        do_wr              = 1'b1;
        do_touch           = 1'b1;
        wr_set_next[sel_w] = cand_ent;
        wr_v_next[sel_w]   = 1'b1;
      end
    end
  end

  // Ref: BpuFtb::clear_false_branch_ftb0 (applied after commit/FastFill write on set match)
  always_comb begin
    logic         c_hit, s_any;
    ftb_clr_pos_t cp;
    clr_set_next = (do_wr && (clr_s == wr_s)) ? wr_set_next : ff_mem_q[clr_s];
    clr_v_next   = (do_wr && (clr_s == wr_s)) ? wr_v_next   : valid_q[clr_s];
    cp           = ftb_clr_pos(clr_pc, clr_base);
    c_hit        = 1'b0;
    s_any        = 1'b0;
    if (clr_en && cp.vok) begin
      for (int w = 0; w < WAYS; w++) begin
        if (!c_hit && clr_v_next[w] && (clr_set_next[w].tag == clr_tg)) begin
          c_hit = 1'b1;
          s_any = 1'b0;
          for (int k = 0; k < FTB_SLOTS; k++) begin
            if (clr_set_next[w].s[k].valid && (clr_set_next[w].s[k].offset == cp.off))
              clr_set_next[w].s[k] = '0;
            else if (clr_set_next[w].s[k].valid)
              s_any = 1'b1;
          end
          if (!s_any) begin
            clr_set_next[w].valid = 1'b0;
            clr_v_next[w]         = 1'b0;
          end
        end
      end
    end
    do_clr = clr_en && c_hit;
  end

  // Packed 256-bit valid_q resets in 1 cycle; 36,096-bit ff_mem_q payload has no reset (guarded by valid_q)
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q <= '0;
    end else begin
      if (do_wr)  valid_q[wr_s]  <= wr_v_next;
      if (do_clr) valid_q[clr_s] <= clr_v_next;
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (do_wr)  ff_mem_q[wr_s]  <= wr_set_next;
      if (do_clr) ff_mem_q[clr_s] <= clr_set_next;
    end
  end

  // Combinational S0 lookup & 38b Sv39 packed target reconstruction (parallel 4-way hit + onehot mux)
  uset_t                   rd_s0_set;
  logic [WAYS-1:0]         rd_s0_valid, rd_w_match, rd_w_oh;
  logic                    rd_w_any;
  /* verilator lint_off UNUSEDSIGNAL */
  uftb_ent_t               rd_m;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [$bits(uftb_ent_t)-1:0] rd_way_bits [WAYS];
  logic [$bits(uftb_ent_t)-1:0] rd_m_bits;

  assign rd_s0_set   = ff_mem_q[rd_s];
  assign rd_s0_valid = valid_q[rd_s];
  for (genvar w = 0; w < WAYS; w++) begin : g_rd_way
    assign rd_w_match[w]  = rd_s0_valid[w] && (rd_s0_set[w].tag == rd_tg);
    assign rd_way_bits[w] = rd_s0_set[w];
  end
  ttg_first_set #(.N(WAYS)) u_rd_hit_fs (
    .req(rd_w_match), .any(rd_w_any), .onehot(rd_w_oh)
  );
  ttg_onehot_mux #(.N(WAYS), .W($bits(uftb_ent_t))) u_rd_way_mux (
    .sel(rd_w_oh), .data(rd_way_bits), .out(rd_m_bits)
  );
  assign rd_m = uftb_ent_t'(rd_m_bits);

  always_comb begin
    logic [FTB_VA_BITS-FTB_S0_TGT_B-1:0] base_hi;
    base_hi      = rd_base[FTB_VA_BITS : FTB_S0_TGT_B + SLOT_SHIFT];
    rd_hit       = rd_w_any;
    rd_ent       = '0;
    rd_ent.valid = rd_hit;
    rd_ent.tag   = FTB_MAX_TAG_W'(rd_m.tag);
    for (int k = 0; k < FTB_SLOTS; k++) begin
      rd_ent.s[k] = '{
        valid:   rd_m.s[k].valid,
        offset:  rd_m.s[k].offset,
        carried: rd_m.s[k].carried,
        is_rvc:  rd_m.s[k].is_rvc,
        br_type: rd_m.s[k].br_type,
        ctr:     rd_m.s[k].ctr,
        target:  {base_hi, rd_m.s[k].tgt20}
      };
    end
  end

  logic unused_ok;
  assign unused_ok = ^{wr_ent.valid, wr_ent.tag, rd_base[XLEN_BITS-1:FTB_VA_BITS+1],
                       rd_base[FTB_S0_TGT_B:0]};

endmodule
`default_nettype wire
