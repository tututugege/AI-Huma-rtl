// Ref: front-end/BPU/BpuFtb.h FtbTab + FarHiPool (4-Bank 1RW Main FTB u_ftb1: 2048x4, 108b/way -> 24x 512x72)
`default_nettype none

module bpu_ftb_tab import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*;
  import ttg_sram_pkg::*; #(
  parameter int    SETS   = FTB_S1_SETS,
  parameter int    WAYS   = FTB_S1_WAYS,
  parameter int    NB     = BPU_FTB1_BANKS,
  parameter int    TAG_W  = FTB_S1_TAG_W,
  parameter [255:0] TAG   = "BPU_FTB1"
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // Predict read port 0 (1RW sync launch with rd_en/rd_base)
  input  logic                    rd_en,
  input  logic [XLEN_BITS-1:0]    rd_base,
  input  logic [XLEN_BITS-1:0]    rd_cmp_base,
  output logic                    rd_hit,
  output logic [$clog2(WAYS)-1:0] rd_way,
  output ftb_ent_t                rd_ent,
  // Shared FarHi-16 FF pool state (read in S0, S2, and T1 rescue)
  output far_hi_state_t           far_hi_o,
  // Single-cycle pure commit update (Meta + WRBypass + PLRU + FarHi-16; ZERO T0 read)
  input  logic                    upd_en,
  input  logic [XLEN_BITS-1:0]    upd_base,
  input  ftb_br_upd_t             upd_br,
  input  ftb_upd_pre_t            upd_pre,
  input  logic                    upd_meta_hit,
  input  logic [$clog2(WAYS)-1:0] upd_meta_way,
  input  ftb_ent_t                upd_meta_ent,
  input  logic [NB-1:0]           rd_bank_mask,
  output logic                    upd_slot_valid,
  output logic [FTB_SLOT_W-1:0]   upd_slot_idx,
  output logic [1:0]              upd_slot_ctr,
  output logic                    upd_any_v,
  output ftb_ent_t                upd_new_ent_o,
  // Registered FtbWrBuf status exported for EXP-118 win64_wbp same-bank check (pure FF!)
  output logic                    wb_v_o,
  output logic [(NB>1?$clog2(NB):1)-1:0] wb_bk_o,
  // Rare predecode false-branch slot clear (2-cycle idle-bank read -> single-way write)
  input  logic                    clr_en,
  input  logic [XLEN_BITS-1:0]    clr_base,
  input  logic [XLEN_BITS-1:0]    clr_pc
);

  localparam int SET_W      = $clog2(SETS);
  localparam int WAY_W      = $clog2(WAYS);
  localparam int BK_W       = (NB > 1) ? $clog2(NB) : 1;
  localparam int STORED_W   = $bits(ftb_ent_t); // 108b (exact 4x108 = 432b = 6x72b -> 24x sm12_hsrf_512x72_wm)
  localparam int SET_BITS   = WAYS * STORED_W;
  localparam int WRB_KEY_W  = SET_W + TAG_W;
  localparam int WRB_DATA_W = WAY_W + STORED_W;

  typedef ftb_ent_t [WAYS-1:0] set_t;

  // EXP-118 bk54: 0-gate wire permutation moving set[5:4] -> [1:0] (bank = set[5:4] for NB=4, SET_W>=6)
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [BK_W-1:0] bk_of_set(input logic [SET_W-1:0] s);
    if ((NB == 4) && (SET_W >= 6)) return s[5:4];
    else if (NB > 1)               return s[BK_W-1:0];
    else                           return BK_W'(0);
  endfunction

  function automatic logic [SET_W-1:0] remap_set(input logic [SET_W-1:0] s);
    if ((NB == 4) && (SET_W >= 6)) return {s[SET_W-1:6], s[3:0], s[5:4]};
    else                           return s;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic set_t unpack_set(input logic [SET_BITS-1:0] raw);
    set_t s;
    for (int w = 0; w < WAYS; w++) s[w] = ftb_ent_t'(raw[w * STORED_W +: STORED_W]);
    return s;
  endfunction

  // ---- Shared FarHi-16 FF pool (16 x 18b upper VA target[38:21] + 16 x 3b pre-folded fold3_hi12 + 4b RR) ----
  logic [FTB_FAR_N-1:0]       far_hi_v_q;
  logic [FTB_FAR_N-1:0][17:0] far_hi_q;
  logic [FTB_FAR_N-1:0][2:0]  far_hi_fold_q;
  logic [FTB_FAR_W-1:0]       far_rr_q;

  far_hi_state_t        far_hi_st;
  logic [17:0]          upd_tgt_hi18;
  logic [FTB_FAR_W-1:0] far_sel_idx;
  logic                 far_hit_any, far_inv_any;

  assign far_hi_st = '{valid: far_hi_v_q, hi18: far_hi_q, fold: far_hi_fold_q};
  assign far_hi_o  = far_hi_st;

  always_comb begin
    logic [FTB_FAR_W-1:0] hit_i, inv_i;
    upd_tgt_hi18 = upd_br.target[FTB_VA_BITS:21];
    far_hit_any  = 1'b0; hit_i = '0;
    far_inv_any  = 1'b0; inv_i = '0;
    for (int i = 0; i < FTB_FAR_N; i++) begin
      if (!far_hit_any && far_hi_v_q[i] && (far_hi_q[i] == upd_tgt_hi18)) begin
        far_hit_any = 1'b1; hit_i = FTB_FAR_W'(i);
      end
      if (!far_inv_any && !far_hi_v_q[i]) begin
        far_inv_any = 1'b1; inv_i = FTB_FAR_W'(i);
      end
    end
    far_sel_idx = far_hit_any ? hit_i : (far_inv_any ? inv_i : far_rr_q);
  end

  logic [SET_W-1:0]         rd_set0, upd_s;
  logic [TAG_W-1:0]         upd_tg;
  logic [WAY_W-1:0]         plru_vic, sel_way;
  logic                     wrb_hit, new_ftb_wr;
  logic [WRB_DATA_W-1:0]    wrb_rd_data;
  logic [WRB_KEY_W-1:0]     wrb_rd_key;
  ftb_far_eq_t              upd_far_eq;

  assign rd_set0    = SET_W'(ftb_set_hash(rd_base, SET_W));
  assign upd_s      = SET_W'(upd_pre.set_idx);
  assign upd_tg     = TAG_W'(upd_pre.tag);
  assign upd_far_eq = ftb_make_far_eq(sv39_pack(upd_base), far_hi_st);

  bpu_plru #(.SETS(SETS), .WAYS(WAYS)) u_plru (
    .clk, .rst_n, .rst_sw_addr,
    .rd_set(upd_s), .victim_way(plru_vic),
    .touch_en(new_ftb_wr), .touch_set(upd_s), .touch_way(sel_way)
  );

  logic [WAY_W-1:0] wrb_way;
  ftb_ent_t         wrb_ent, old_ent, cur_ent, new_ent;
  ftb_upsert_res_t  up_res;
  logic             had_hit, any_slot_v, far_do_alloc, far_evict;
  logic             clr_wrb_ins;
  logic [SET_W-1:0] clr_wr_set;
  logic [TAG_W-1:0] clr_wrb_tg;
  logic [WAY_W-1:0] clr_wr_way;
  ftb_ent_t         clr_wr_ent;

  assign wrb_rd_key = {upd_s, upd_tg};
  bpu_wrbypass #(.PARALLEL_READ(TAG == "BPU_FTB1"), .N(BPU_WRB_N), .KEY_W(WRB_KEY_W), .DATA_W(WRB_DATA_W)) u_wrb (
    .clk, .rst_n,
    .rd_key(wrb_rd_key), .rd_hit(wrb_hit), .rd_data(wrb_rd_data),
    .wr0_en(new_ftb_wr), .wr0_data({sel_way, new_ent}),
    .wr1_en(clr_wrb_ins), .wr1_key({clr_wr_set, clr_wrb_tg}), .wr1_data({clr_wr_way, clr_wr_ent})
  );

  assign {wrb_way, wrb_ent} = wrb_rd_data;
  assign upd_new_ent_o      = new_ent;

  always_comb begin
    had_hit = 1'b0; old_ent = '0; sel_way = plru_vic;
    if (wrb_hit) begin
      had_hit = wrb_ent.valid;
      old_ent = wrb_ent;
      sel_way = wrb_way;
    end else if (upd_meta_hit) begin
      had_hit = 1'b1;
      old_ent = upd_meta_ent;
      sel_way = upd_meta_way;
    end
    cur_ent        = had_hit ? old_ent : '{valid: 1'b1, tag: upd_tg, pay: '0};
    up_res         = ftb_upsert_branch(upd_base, cur_ent, upd_br, upd_pre, far_hi_v_q, upd_far_eq, far_sel_idx);
    new_ent        = up_res.ent;
    any_slot_v     = 1'b1; // Proven invariant: ftb_upsert_branch always leaves >=1 valid slot (asserted below)
    new_ftb_wr     = upd_en && (!had_hit || up_res.ent_changed);
    far_do_alloc   = upd_en && up_res.used_far_tail && !far_hit_any;
    far_evict      = far_do_alloc && !far_inv_any;
    upd_slot_valid = upd_en && up_res.slot_found;
    upd_slot_idx   = up_res.slot_idx;
    upd_slot_ctr   = up_res.slot_ctr;
    upd_any_v      = any_slot_v;
  end

  // 1-entry FtbWrBuf (Predict ALWAYS wins 1RW FTB banks)
  logic             wb_v_q, wb_v_d, do_ftb_wr;
  logic [SET_W-1:0] wb_s_q, wb_s_d, wr_set;
  logic [WAY_W-1:0] wb_w_q, wb_w_d, wr_way;
  ftb_ent_t         wb_e_q, wb_e_d, wr_ent;
  logic [NB-1:0]    busy_after_wr;

  assign wb_v_o  = wb_v_q;
  assign wb_bk_o = bk_of_set(wb_s_q);

  always_comb begin
    logic [BK_W-1:0] obk;
    obk = bk_of_set(wb_s_q);
    do_ftb_wr = wb_v_q && !rd_bank_mask[obk];
    wr_set = wb_s_q;
    wr_way = wb_w_q;
    wr_ent = wb_e_q;
    busy_after_wr = rd_bank_mask;
    if (do_ftb_wr) busy_after_wr[obk] = 1'b1;

    // Train the bypass immediately and let only the registered write
    // request arbitrate for the SRAM. A new write replaces a blocked one.
    wb_v_d = (wb_v_q && !do_ftb_wr) || new_ftb_wr;
    wb_s_d = new_ftb_wr ? upd_s : wb_s_q;
    wb_w_d = new_ftb_wr ? sel_way : wb_w_q;
    wb_e_d = new_ftb_wr ? new_ent : wb_e_q;
  end

  // 2-cycle predecode false-branch slot clear FSM (block-level carried cleared when off==0 or !s_any)
  // Track 5B: Sv39 38b FTB_VA_BITS for internal false-branch clear regs (-104 FFs, never reaches mtval/stval)
  logic                   clr_rd_fire, clr_wr_fire, clr_hit_c;
  logic [SET_W-1:0]       clr_rd_set;
  logic [BK_W-1:0]        clr_t1_bk;
  logic [SET_BITS-1:0]    raw_clr_rd;
  logic                   clr_pend_v_q, clr_pend_v_d, clr_t1_v_q, clr_t1_v_d;
  logic [FTB_VA_BITS-1:0] clr_pend_base_q, clr_pend_base_d, clr_pend_pc_q, clr_pend_pc_d;
  logic [FTB_VA_BITS-1:0] clr_t1_base_q, clr_t1_pc_q;
  logic                   clr_rd_fire_q;
  set_t                   clr_hold_set_q;

  always_comb begin
    set_t                 clr_set_eff;
    logic                 s_any;
    ftb_clr_pos_t         cp;
    logic [TAG_W-1:0]     t1_tg;
    ftb_ent_t             c_ent;
    logic [XLEN_BITS-1:0] clr_t1_base_64, clr_t1_pc_64;

    clr_t1_base_64 = sv39_unpack(clr_t1_base_q);
    clr_t1_pc_64   = sv39_unpack(clr_t1_pc_q);
    clr_set_eff = clr_rd_fire_q ? unpack_set(raw_clr_rd) : clr_hold_set_q;
    t1_tg       = TAG_W'(ftb_tag_hash(clr_t1_base_64, SET_W, TAG_W));
    clr_wr_set  = SET_W'(ftb_set_hash(clr_t1_base_64, SET_W));
    clr_t1_bk   = bk_of_set(clr_wr_set);
    cp          = ftb_clr_pos(clr_t1_pc_64, clr_t1_base_64);
    clr_hit_c   = 1'b0; s_any = 1'b0; clr_wr_way = '0; clr_wr_ent = '0; c_ent = '0;
    if (clr_t1_v_q && cp.vok) begin
      for (int w = 0; w < WAYS; w++) begin
        if (!clr_hit_c && clr_set_eff[w].valid && (clr_set_eff[w].tag == t1_tg)) begin
          clr_hit_c  = 1'b1; clr_wr_way = WAY_W'(w); c_ent = clr_set_eff[w]; s_any = 1'b0;
          for (int k = 0; k < 3; k++) begin
            if (c_ent.pay.cs[k].valid && (c_ent.pay.cs[k].offset == cp.off)) begin
              c_ent.pay.cs[k] = '0;
              if (cp.off == 4'd0) c_ent.pay.carried = 1'b0;
            end else if (c_ent.pay.cs[k].valid) begin
              s_any = 1'b1;
            end
          end
          if (c_ent.pay.ts.valid && (c_ent.pay.ts.offset == cp.off)) begin
            c_ent.pay.ts = '0;
            if (cp.off == 4'd0) c_ent.pay.carried = 1'b0;
          end else if (c_ent.pay.ts.valid) begin
            s_any = 1'b1;
          end
          if (!s_any) begin
            c_ent.valid       = 1'b0;
            c_ent.pay.carried = 1'b0;
          end
          clr_wr_ent = c_ent;
        end
      end
    end
    clr_wrb_tg = t1_tg;
  end

  always_comb begin
    logic [XLEN_BITS-1:0] cbase;
    logic [SET_W-1:0]     cset;
    logic [BK_W-1:0]      cbk;
    logic                 clr_consumed;

    clr_wr_fire  = clr_t1_v_q && !do_ftb_wr && !new_ftb_wr && !busy_after_wr[clr_t1_bk] && clr_hit_c;
    clr_wrb_ins  = clr_wr_fire;
    clr_t1_v_d   = clr_t1_v_q && clr_hit_c && !clr_wr_fire;
    clr_rd_fire  = 1'b0;
    clr_consumed = 1'b0;
    cbase        = clr_pend_v_q ? sv39_unpack(clr_pend_base_q) : clr_base;
    cset         = SET_W'(ftb_set_hash(cbase, SET_W));
    cbk          = bk_of_set(cset);
    clr_rd_set   = cset;
    if (!clr_t1_v_d && (clr_pend_v_q || clr_en)) begin
      if (!busy_after_wr[cbk] && !(clr_wr_fire && (cbk == clr_t1_bk))) begin
        clr_rd_fire  = 1'b1; clr_t1_v_d = 1'b1; clr_consumed = 1'b1;
      end
    end
    clr_pend_v_d = 1'b0; clr_pend_base_d = clr_pend_base_q; clr_pend_pc_d = clr_pend_pc_q;
    if (clr_en && !(clr_consumed && !clr_pend_v_q)) begin
      clr_pend_v_d = 1'b1; clr_pend_base_d = sv39_pack(clr_base); clr_pend_pc_d = sv39_pack(clr_pc);
    end else if (clr_pend_v_q && !clr_consumed) begin
      clr_pend_v_d = 1'b1;
    end
  end

  logic                sram_wr_en;
  logic [SET_W-1:0]    sram_wr_addr;
  logic [WAYS-1:0]     sram_wr_wmask;
  logic [STORED_W-1:0] wr_packed;
  logic [SET_BITS-1:0] sram_wr_data, raw_rd0;

  assign sram_wr_en    = do_ftb_wr || clr_wr_fire;
  assign sram_wr_addr  = do_ftb_wr ? wr_set : clr_wr_set;
  assign sram_wr_wmask = WAYS'(1) << (do_ftb_wr ? wr_way : clr_wr_way);
  assign wr_packed     = STORED_W'(do_ftb_wr ? wr_ent : clr_wr_ent);
  assign sram_wr_data  = {WAYS{wr_packed}};

  bpu_sram_1rw_banked #(
    .W(SET_BITS), .DEPTH(SETS), .NB(NB), .MASK_W(WAYS),
    .HAS_RST(1'b0), .HAS_CLR_RD(1'b1), .HOLD_RD0(1'b0), .TAG(TAG)
  ) u_mem (
    .bank_ce('0), .bank_read('0),
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr), .sram_cfg(sram_cfg),
    .rd0_en(rd_en), .rd0_addr(remap_set(rd_set0)), .rd0_data(raw_rd0),
    .clr_rd_en(clr_rd_fire), .clr_rd_addr(remap_set(clr_rd_set)), .clr_rd_data(raw_clr_rd),
    .wr_en(sram_wr_en), .wr_addr(remap_set(sram_wr_addr)), .wr_data(sram_wr_data), .wr_wmask(sram_wr_wmask),
    .rst_wr_en(1'b0), .rst_wr_addr('0), .rst_wr_data('0), .rst_wr_wmask('0)
  );

  always_comb begin
    set_t             rd_ways_c;
    logic [TAG_W-1:0] rd_tag_v;
    rd_ways_c = unpack_set(raw_rd0);
    rd_tag_v  = TAG_W'(ftb_tag_hash(rd_cmp_base, SET_W, TAG_W));
    rd_hit    = 1'b0; rd_way = '0; rd_ent = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (!rd_hit && rd_ways_c[w].valid && (rd_ways_c[w].tag == rd_tag_v)) begin
        rd_hit = 1'b1; rd_way = WAY_W'(w); rd_ent = rd_ways_c[w];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      far_hi_v_q      <= '0;
      far_hi_q        <= '0;
      far_hi_fold_q   <= '0;
      far_rr_q        <= '0;
      wb_v_q          <= 1'b0; wb_s_q <= '0; wb_w_q <= '0; wb_e_q <= '0;
      clr_pend_v_q    <= 1'b0; clr_pend_base_q <= '0; clr_pend_pc_q <= '0;
      clr_t1_v_q      <= 1'b0; clr_t1_base_q <= '0; clr_t1_pc_q <= '0;
      clr_rd_fire_q   <= 1'b0; clr_hold_set_q <= '0;
    end else begin
      if (far_do_alloc) begin
        far_hi_v_q[far_sel_idx]    <= 1'b1;
        far_hi_q[far_sel_idx]      <= upd_tgt_hi18;
        far_hi_fold_q[far_sel_idx] <= fold3_hi12(upd_tgt_hi18[11:0]);
        if (far_evict) far_rr_q    <= far_rr_q + FTB_FAR_W'(1);
      end
      wb_v_q <= wb_v_d; wb_s_q <= wb_s_d; wb_w_q <= wb_w_d; wb_e_q <= wb_e_d;
      clr_pend_v_q <= clr_pend_v_d; clr_pend_base_q <= clr_pend_base_d; clr_pend_pc_q <= clr_pend_pc_d;
      clr_t1_v_q <= clr_t1_v_d; clr_rd_fire_q <= clr_rd_fire;
      if (clr_rd_fire) begin
        clr_t1_base_q <= clr_pend_v_q ? clr_pend_base_q : sv39_pack(clr_base);
        clr_t1_pc_q   <= clr_pend_v_q ? clr_pend_pc_q   : sv39_pack(clr_pc);
      end
      if (clr_rd_fire_q) clr_hold_set_q <= unpack_set(raw_clr_rd);
    end
  end

`ifndef SYNTHESIS
  logic [FTB_VA_BITS-1:0] dbg_base_va, dbg_bpc_va, dbg_tgt_va;
  ftb_upd_pre_t           dbg_ref_pre;
  logic                   dbg_ref_any_v;
  always_comb begin
    dbg_base_va   = sv39_pack(upd_base);
    dbg_tgt_va    = sv39_pack(upd_br.target);
    dbg_bpc_va    = (upd_br.offset == 4'd0 && upd_br.carried) ? (dbg_base_va - FTB_VA_BITS'(1))
                                                              : (dbg_base_va + FTB_VA_BITS'(upd_br.offset));
    dbg_ref_pre   = ftb_make_upd_pre(dbg_base_va, dbg_bpc_va, dbg_tgt_va, upd_br.br_type, upd_br.actual_dir);
    dbg_ref_any_v = new_ent.pay.ts.valid || new_ent.pay.cs[0].valid ||
                    new_ent.pay.cs[1].valid || new_ent.pay.cs[2].valid;
  end
  always_ff @(posedge clk) begin
    if (rst_n && upd_en) begin
      if (upd_pre !== dbg_ref_pre)
        $error("bpu_ftb_tab: upd_pre mismatch got=%0h ref=%0h", upd_pre, dbg_ref_pre);
      if (!dbg_ref_any_v)
        $error("bpu_ftb_tab: any_slot_v invariant violated!");
      if (up_res.ent_changed !== !ftb_ent_payload_eq(new_ent, cur_ent))
        $error("bpu_ftb_tab: ent_changed mismatch fast=%0b ref=%0b",
               up_res.ent_changed, !ftb_ent_payload_eq(new_ent, cur_ent));
    end
  end
`endif

  logic unused_sram;
  assign unused_sram = upd_br.pred_dir;

endmodule
`default_nettype wire
