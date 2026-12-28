// Ref: front-end/icache/icache_top.cpp  ICacheTop (64KiB 256x4 Lo/Hi 1RW Data + 2-Bank 1RW Tag SRAM + FF Valid)
`default_nettype none

module icache_arr import icache_pkg::*; import ttg_sram_pkg::*; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  input  logic                    is_idle,
  input  logic                    kill1,
  input  logic                    ppn_valid,
  input  logic                    rd_en,
  input  logic                    data_rd_en,
  input  logic [IC_IDX_W-1:0]     rd_index,
  input  logic                    rd_pc_hi,
  input  logic                    rd_b_need,
  input  logic                    cmp_valid,
  input  logic [IC_TAG_W-1:0]     cmp_tag,
  // S4a: next-cycle F0 synchronous 1RW Tag SRAM pre-launch hint (next_ifu_pc[13:5])
  input  logic                    pre_rd_valid,
  input  logic [IC_IDX_W:0]       pre_rd_pc_lo,
  output logic                    dem_tag_rdy,
  output logic                    hit,
  output logic                    b_hit,
  output logic                    has_invalid,
  output logic [IC_WAY_W-1:0]     first_invalid,
  output logic [IC_WAY_W-1:0]     repl_way,
  output logic [IC_LINE_W/2-1:0]  lo_rdata,
  output logic [IC_LINE_W/2-1:0]  hi_rdata,
  // FDIP Peek: P0 1RW bank request/grant (defer on conflict) + P1 tag compare
  input  logic                    fdip_peek_rd_req,
  input  logic [IC_IDX_W-1:0]     fdip_peek_rd_index,
  output logic                    fdip_peek_rd_gnt,
  input  logic                    fdip_peek_cmp_en,
  input  logic [IC_IDX_W-1:0]     fdip_peek_index,
  input  logic [IC_TAG_W-1:0]     fdip_peek_tag,
  output logic                    fdip_peek_hit,
  // Demand Refill write port
  input  logic                    we,
  input  logic [IC_IDX_W-1:0]     w_index,
  input  logic [IC_WAY_W-1:0]     w_way,
  input  logic [IC_TAG_W-1:0]     w_tag,
  input  logic [IC_LINE_W-1:0]    w_line,
  input  logic                    inv_all,
  // FDIP Fill Buffer: 3-stage 1RW FSM (FB_RD -> FB_CMP -> FB_WR)
  input  logic                    fdip_fb_rd_req,
  output logic                    fdip_fb_rd_gnt,
  input  logic                    fdip_fb_cmp_en,
  output logic                    fdip_fb_hit,
  input  logic                    fdip_we,
  input  logic [IC_IDX_W-1:0]     fdip_w_index,
  input  logic [IC_TAG_W-1:0]     fdip_w_tag,
  input  logic [IC_LINE_W-1:0]    fdip_w_line
);

  localparam int HALF_W     = IC_LINE_W / 2;
  localparam int BSETS      = IC_SETS / 2;
  localparam int ROW_W      = IC_IDX_W - 1;
  localparam int WAY_TAG_W  = IC_WAYS * IC_TAG_W;

  // SRRIP state (packed FF vector so single-cycle reset avoids multi-port $mem_v2)
  logic [IC_SETS-1:0][IC_RB-1:0] repl_q;

  logic [IC_IDX_W-1:0] b_idx;
  logic                a_bk, fp_bk, fp_rd_bk, fw_bk;
  logic [ROW_W-1:0]    a_row, b_row, fp_row, fp_rd_row, fw_row, eff_w_row;

  assign b_idx     = rd_index + IC_IDX_W'(1);
  assign a_bk      = rd_index[0];
  assign a_row     = rd_index[IC_IDX_W-1:1];
  assign b_row     = b_idx[IC_IDX_W-1:1];
  assign fp_bk     = fdip_peek_index[0];
  assign fp_row    = fdip_peek_index[IC_IDX_W-1:1];
  assign fp_rd_bk  = fdip_peek_rd_index[0];
  assign fp_rd_row = fdip_peek_rd_index[IC_IDX_W-1:1];
  assign fw_bk     = fdip_w_index[0];
  assign fw_row    = fdip_w_index[IC_IDX_W-1:1];

  // Even/Odd 2-bank synchronous 1RW Tag SRAM + lightweight FF valid storage
  logic [WAY_TAG_W-1:0] bk_rd_tags  [2];
  logic                 bk_rd_v     [2];
  logic [ROW_W-1:0]     bk_rd_row   [2];
  logic [IC_WAYS-1:0]   bk_ab_valid [2];
  logic [IC_WAYS-1:0]   bk_fp_valid [2];
  logic [IC_WAYS-1:0]   bk_fw_valid [2];

  logic                eff_fdip_we, eff_we;
  logic [IC_IDX_W-1:0] eff_w_index;
  logic [IC_WAY_W-1:0] eff_w_way, fdip_repl_way, fdip_w_way;
  logic [IC_TAG_W-1:0] eff_w_tag;
  logic [IC_LINE_W-1:0] eff_w_line;
  logic [IC_RB-1:0]    rrow, wrow, nrow_we, nrow_hit, fdip_rrow, nrow_fdip;

  // Per-bank 1RW Tag SRAM arbitration signals (P0 Write > P1 Demand Read > P2 FB_RD > P3 FDIP Peek)
  logic             a_tag_rdy, b_tag_rdy;
  logic             dem_cur_rd, dem_pre_rd, dem_rd_en, dem_b_need, dem_a_bk, hold_cur_tag, pre_b_need;
  logic [IC_IDX_W-1:0] pre_idx, dem_idx, dem_b_idx;
  logic [ROW_W-1:0]    dem_a_row, dem_b_row;
  logic             tag_we         [2];
  logic             cur_bk_used    [2];
  logic             pre_bk_used    [2];
  logic             fdip_blk       [2];
  logic             hold_bk        [2];
  logic             dem_rd_req     [2];
  logic [ROW_W-1:0] dem_rd_row     [2];
  logic             fb_rd_bank_req [2];
  logic             fb_rd_bank_gnt [2];
  logic             fp_rd_bank_gnt [2];
  logic             bk_re          [2];
  logic [ROW_W-1:0] bk_rrow        [2];

  assign a_tag_rdy   = bk_rd_v[a_bk]  && (bk_rd_row[a_bk]  == a_row);
  assign b_tag_rdy   = bk_rd_v[!a_bk] && (bk_rd_row[!a_bk] == b_row);
  assign dem_tag_rdy = a_tag_rdy && (!rd_b_need || b_tag_rdy);

  always_comb begin
    // Break req_valid_r self-sustaining chain: only re-read current PC when !dem_tag_rdy;
    // when req_valid_r && dem_tag_rdy, pre-read next ifu_head (or hold SRAM Q on L0 ITLB miss !ppn_valid).
    pre_idx      = pre_rd_pc_lo[IC_IDX_W:1];
    pre_b_need   = pre_rd_pc_lo[0] && (pre_rd_pc_lo[6:1] != 6'h3f);
    dem_cur_rd   = rd_en && is_idle && !kill1 && !dem_tag_rdy;
    dem_pre_rd   = !dem_cur_rd && is_idle && !kill1 && !fdip_fb_rd_req && pre_rd_valid;
    dem_rd_en    = dem_cur_rd || dem_pre_rd;
    dem_idx      = dem_cur_rd ? rd_index  : pre_idx;
    dem_b_need   = dem_cur_rd ? rd_b_need : pre_b_need;
    dem_a_bk     = dem_idx[0];
    dem_a_row    = dem_idx[IC_IDX_W-1:1];
    dem_b_idx    = dem_idx + IC_IDX_W'(1);
    dem_b_row    = dem_b_idx[IC_IDX_W-1:1];
    hold_cur_tag = rd_en && is_idle && !kill1 && dem_tag_rdy && !ppn_valid;

    for (int bk = 0; bk < 2; bk++) begin
      cur_bk_used[bk]    = rd_en && is_idle && !kill1 && ((a_bk == 1'(bk)) || rd_b_need);
      pre_bk_used[bk]    = is_idle && !kill1 && !fdip_fb_rd_req && pre_rd_valid &&
                           ((pre_idx[0] == 1'(bk)) || pre_b_need);
      // Decouple FDIP/FB bank-busy mask from 7-bit dem_tag_rdy compare (cuts ~120ps off fdip_peek_rd_gnt -> q_va_q)
      fdip_blk[bk]       = cur_bk_used[bk] || pre_bk_used[bk];
      // H1: Drive tag_we[bk] directly via 1-bit `we` mux (bypassing eff_fdip_we -> eff_we -> 8-bit eff_w_index)
      tag_we[bk]         = we ? (w_index[0] == 1'(bk))
                              : (fdip_we && !inv_all && (fdip_w_index[0] == 1'(bk)));
      dem_rd_req[bk]     = dem_rd_en && ((dem_a_bk == 1'(bk)) || dem_b_need);
      dem_rd_row[bk]     = (dem_a_bk == 1'(bk)) ? dem_a_row : dem_b_row;
      fb_rd_bank_req[bk] = fdip_fb_rd_req && (fw_bk == 1'(bk));
    end

    fdip_fb_rd_gnt   = fdip_fb_rd_req && !tag_we[fw_bk] && !fdip_blk[fw_bk];
    fdip_peek_rd_gnt = fdip_peek_rd_req && !tag_we[fp_rd_bk] && !fdip_blk[fp_rd_bk] && !fb_rd_bank_req[fp_rd_bk];

    for (int bk = 0; bk < 2; bk++) begin
      hold_bk[bk]        = hold_cur_tag && cur_bk_used[bk];
      fb_rd_bank_gnt[bk] = fdip_fb_rd_gnt && (fw_bk == 1'(bk));
      fp_rd_bank_gnt[bk] = fdip_peek_rd_gnt && (fp_rd_bk == 1'(bk));
      bk_re[bk]          = !tag_we[bk] && !hold_bk[bk] && (dem_rd_req[bk] || fb_rd_bank_gnt[bk] || fp_rd_bank_gnt[bk]);
      bk_rrow[bk]        = dem_rd_req[bk]     ? dem_rd_row[bk]
                         : fb_rd_bank_gnt[bk] ? fw_row
                                              : fp_rd_row;
    end
  end

  for (genvar bk = 0; bk < 2; bk++) begin : g_tag_bank
    icache_tag_bank #(
      .DEPTH (BSETS),
      .WAYS  (IC_WAYS),
      .TAG_W (IC_TAG_W)
    ) u_tag_bank (
      .clk         (clk),
      .rst_n       (rst_n),
      .rst_sw_addr (rst_sw_addr),
      .sram_cfg    (sram_cfg),
      .inv_all     (inv_all),
      .re          (bk_re[bk]),
      .r_row       (bk_rrow[bk]),
      .we          (tag_we[bk]),
      .w_row       (eff_w_row),
      .w_way       (eff_w_way),
      .w_tag       (eff_w_tag),
      .rd_tags     (bk_rd_tags[bk]),
      .rd_v        (bk_rd_v[bk]),
      .rd_row      (bk_rd_row[bk]),
      .ab_row      ((a_bk == 1'(bk)) ? a_row : b_row),
      .ab_valid    (bk_ab_valid[bk]),
      .fp_row      (fp_row),
      .fp_valid    (bk_fp_valid[bk]),
      .fw_row      (fw_row),
      .fw_valid    (bk_fw_valid[bk])
    );
  end

  logic [WAY_TAG_W-1:0] a_tags, b_tags, fp_tags, fw_tags;
  logic [IC_WAYS-1:0]   a_valid, b_valid, fp_valid, fw_valid;
  assign a_tags   = a_bk  ? bk_rd_tags[1]  : bk_rd_tags[0];
  assign a_valid  = a_bk  ? bk_ab_valid[1] : bk_ab_valid[0];
  assign b_tags   = a_bk  ? bk_rd_tags[0]  : bk_rd_tags[1];
  assign b_valid  = a_bk  ? bk_ab_valid[0] : bk_ab_valid[1];
  assign fp_tags  = fp_bk ? bk_rd_tags[1]  : bk_rd_tags[0];
  assign fp_valid = fp_bk ? bk_fp_valid[1] : bk_fp_valid[0];
  assign fw_tags  = fw_bk ? bk_rd_tags[1]  : bk_rd_tags[0];
  assign fw_valid = fw_bk ? bk_fw_valid[1] : bk_fw_valid[0];

  logic [IC_WAYS-1:0] way_valid, way_match, way_invalid, hit_oh, invalid_oh;
  logic [IC_WAYS-1:0] b_way_match, b_hit_oh, fp_match, ff_match, ff_inv, ff_inv_oh;
  logic               hit_any, b_hit_any, invalid_any, ff_inv_any;
  logic [IC_WAY_W-1:0] hit_idx, b_hit_idx, first_inv_idx, ff_inv_idx;

  for (genvar w = 0; w < IC_WAYS; w++) begin : g_cmp
    assign way_valid[w]   = a_valid[w];
    assign way_match[w]   = way_valid[w] && (a_tags[w * IC_TAG_W +: IC_TAG_W] == cmp_tag);
    assign b_way_match[w] = b_valid[w] && (b_tags[w * IC_TAG_W +: IC_TAG_W] == cmp_tag);
    assign fp_match[w]    = fp_valid[w] && (fp_tags[w * IC_TAG_W +: IC_TAG_W] == fdip_peek_tag);
    assign ff_match[w]    = fw_valid[w] && (fw_tags[w * IC_TAG_W +: IC_TAG_W] == fdip_w_tag);
    assign ff_inv[w]      = !fw_valid[w];
  end

  assign way_invalid = ~way_valid;
  ttg_first_set #(.N(IC_WAYS)) u_hit (.req(way_match & {IC_WAYS{cmp_valid && rd_en}}), .onehot(hit_oh), .any(hit_any));
  ttg_onehot_to_idx #(.N(IC_WAYS)) u_hit_idx (.onehot(hit_oh), .idx(hit_idx));

  ttg_first_set #(.N(IC_WAYS)) u_inv (.req(way_invalid), .onehot(invalid_oh), .any(invalid_any));
  ttg_onehot_to_idx #(.N(IC_WAYS)) u_inv_idx (.onehot(invalid_oh), .idx(first_inv_idx));

  ttg_first_set #(.N(IC_WAYS)) u_b_hit (
    .req(b_way_match & {IC_WAYS{rd_b_need && cmp_valid && rd_en}}), .onehot(b_hit_oh), .any(b_hit_any)
  );
  ttg_onehot_to_idx #(.N(IC_WAYS)) u_b_hit_idx (.onehot(b_hit_oh), .idx(b_hit_idx));

  assign fdip_peek_hit = |fp_match;
  assign fdip_fb_hit   = |ff_match;
  ttg_first_set #(.N(IC_WAYS)) u_ff_inv (.req(ff_inv), .onehot(ff_inv_oh), .any(ff_inv_any));
  ttg_onehot_to_idx #(.N(IC_WAYS)) u_ff_inv_idx (.onehot(ff_inv_oh), .idx(ff_inv_idx));

  // ---- Parallel 4-way SRRIP helpers (IC_WAYS = 4, IC_RB = 8) ----
  function automatic logic [IC_WAY_W-1:0] first_set4_idx(input logic [IC_WAYS-1:0] m);
    return m[0] ? 2'd0 : m[1] ? 2'd1 : m[2] ? 2'd2 : (m[3] ? 2'd3 : 2'd3);
  endfunction

  function automatic logic [IC_WAY_W-1:0] srrip_victim(input logic [IC_RB-1:0] row);
    logic [IC_WAYS-1:0] m3, m2, m1;
    for (int w = 0; w < IC_WAYS; w++) begin
      m3[w] = (row[2 * w +: 2] == 2'd3);
      m2[w] = (row[2 * w +: 2] == 2'd2);
      m1[w] = (row[2 * w +: 2] == 2'd1);
    end
    if (|m3)      return first_set4_idx(m3);
    else if (|m2) return first_set4_idx(m2);
    else if (|m1) return first_set4_idx(m1);
    else          return 2'd0;
  endfunction

  function automatic logic [1:0] max2(input logic [1:0] a, input logic [1:0] b);
    return (a >= b) ? a : b;
  endfunction

  function automatic logic [IC_RB-1:0] srrip_fill_row(input logic [IC_RB-1:0] row, input logic [IC_WAY_W-1:0] wy);
    logic [1:0] m01, m23, mx, delta;
    logic [IC_RB-1:0] nr;
    m01   = max2(row[1:0], row[3:2]);
    m23   = max2(row[5:4], row[7:6]);
    mx    = max2(m01, m23);
    delta = ~mx;
    for (int w = 0; w < IC_WAYS; w++) begin
      nr[2 * w +: 2] = (wy == IC_WAY_W'(w)) ? 2'd2 : (row[2 * w +: 2] + delta);
    end
    return nr;
  endfunction

  always_comb begin
    rrow          = repl_q[rd_index];
    repl_way      = srrip_victim(rrow);
    wrow          = repl_q[w_index];
    nrow_we       = srrip_fill_row(wrow, w_way);
    nrow_hit      = rrow;
    for (int w = 0; w < IC_WAYS; w++) begin
      if (hit_idx == IC_WAY_W'(w)) nrow_hit[2 * w +: 2] = 2'd0;
    end

    // FDIP 3-stage FSM already verified !fdip_fb_hit in FB_CMP before asserting fdip_we in FB_WR (pure FF!)
    eff_fdip_we   = fdip_we && !we && !inv_all;
    fdip_rrow     = repl_q[fdip_w_index];
    fdip_repl_way = srrip_victim(fdip_rrow);
    fdip_w_way    = ff_inv_any ? ff_inv_idx : fdip_repl_way;
    nrow_fdip     = srrip_fill_row(fdip_rrow, fdip_w_way);

    eff_we      = we || (fdip_we && !inv_all);
    eff_w_index = we ? w_index : fdip_w_index;
    eff_w_way   = we ? w_way   : fdip_w_way;
    eff_w_tag   = we ? w_tag   : fdip_w_tag;
    eff_w_line  = we ? w_line  : fdip_w_line;
    eff_w_row   = eff_w_index[IC_IDX_W-1:1];
  end

  // SRRIP sequential storage (tag/valid live in g_tag_bank)
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      repl_q <= '0;
    end else if (we) begin
      repl_q[w_index] <= nrow_we;
    end else if (hit_any) begin
      repl_q[rd_index] <= nrow_hit;
    end else if (eff_fdip_we) begin
      repl_q[fdip_w_index] <= nrow_fdip;
    end
  end

  // Strict single-port 1RW Data SRAMs: 4 ways x (Lo-32B + Hi-32B), each 256x256b -> 12nm-PDK 256x140 HSRF (~0.28ns Taa)
  // Drive per-way ME directly from one-hot hit_oh/b_hit_oh to save 2-3 gate levels off Tag-SRAM Q -> Data-SRAM ME.
  logic                lo_en, hi_en;
  logic [IC_WAY_W-1:0] lo_way, hi_way, lo_rway_q, hi_rway_q;
  logic [IC_IDX_W-1:0] lo_set, hi_set;
  logic [HALF_W-1:0]   lo_way_rdata [IC_WAYS], hi_way_rdata [IC_WAYS];
  always_comb begin
    lo_en  = eff_we || (data_rd_en && (!rd_pc_hi || rd_b_need));
    hi_en  = eff_we || data_rd_en;
    lo_way = eff_we ? eff_w_way   : (rd_pc_hi ? b_hit_idx : hit_idx);
    lo_set = eff_we ? eff_w_index : (rd_pc_hi ? b_idx     : rd_index);
    hi_way = eff_we ? eff_w_way   : hit_idx;
    hi_set = eff_we ? eff_w_index : rd_index;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lo_rway_q <= '0;
      hi_rway_q <= '0;
    end else begin
      if (lo_en && !eff_we) lo_rway_q <= lo_way;
      if (hi_en && !eff_we) hi_rway_q <= hi_way;
    end
  end

  for (genvar w = 0; w < IC_WAYS; w++) begin : g_data_way
    logic lo_way_en, hi_way_en;
    assign lo_way_en = eff_we ? (eff_w_way == IC_WAY_W'(w)) : (data_rd_en && (rd_pc_hi ? b_hit_oh[w] : hit_oh[w]));
    assign hi_way_en = eff_we ? (eff_w_way == IC_WAY_W'(w)) : (data_rd_en && hit_oh[w]);

    ttg_sram_1rw #(.DEPTH(IC_SETS), .WIDTH(HALF_W), .MASK_W(1), .TAG("ICACHE_DATA_LO")) u_data_lo (
      .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
      .en(lo_way_en), .we(eff_we), .addr(lo_set),
      .wdata(eff_w_line[HALF_W-1:0]), .wmask(1'b1), .rdata(lo_way_rdata[w]),
      .sram_cfg(sram_cfg)
    );
    ttg_sram_1rw #(.DEPTH(IC_SETS), .WIDTH(HALF_W), .MASK_W(1), .TAG("ICACHE_DATA_HI")) u_data_hi (
      .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
      .en(hi_way_en), .we(eff_we), .addr(hi_set),
      .wdata(eff_w_line[IC_LINE_W-1:HALF_W]), .wmask(1'b1), .rdata(hi_way_rdata[w]),
      .sram_cfg(sram_cfg)
    );
  end
  assign lo_rdata = lo_way_rdata[lo_rway_q];
  assign hi_rdata = hi_way_rdata[hi_rway_q];

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(we && eff_fdip_we));
  assert property (@(posedge clk) disable iff (!rst_n) !(we && hit_any));
  assert property (@(posedge clk) disable iff (!rst_n) !(eff_fdip_we && hit_any));
  assert property (@(posedge clk) disable iff (!rst_n) !(eff_fdip_we && data_rd_en));
  assert property (@(posedge clk) disable iff (!rst_n) !(we && data_rd_en));
  for (genvar bk = 0; bk < 2; bk++) begin : g_sva_1rw
    logic dem_gnt_bk;
    assign dem_gnt_bk = !tag_we[bk] && !hold_bk[bk] && dem_rd_req[bk];
    assert property (@(posedge clk) disable iff (!rst_n)
      $onehot0({tag_we[bk], dem_gnt_bk, fb_rd_bank_gnt[bk], fp_rd_bank_gnt[bk]}));
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    fdip_fb_cmp_en |-> (bk_rd_v[fw_bk] && (bk_rd_row[fw_bk] == fw_row)));
  assert property (@(posedge clk) disable iff (!rst_n)
    fdip_peek_cmp_en |-> (bk_rd_v[fp_bk] && (bk_rd_row[fp_bk] == fp_row)));
  assert property (@(posedge clk) disable iff (!rst_n)
    (cmp_valid && rd_en) |-> (bk_rd_v[a_bk] && (bk_rd_row[a_bk] == a_row) &&
                              (!rd_b_need || (bk_rd_v[!a_bk] && (bk_rd_row[!a_bk] == b_row)))));
`endif

  assign hit           = hit_any;
  assign b_hit         = b_hit_any;
  assign has_invalid   = rd_en && invalid_any;
  assign first_invalid = first_inv_idx;

  logic unused_arr;
  assign unused_arr = ^{fdip_fb_cmp_en, fdip_peek_cmp_en, dem_b_idx[0]};

endmodule

`default_nettype wire
