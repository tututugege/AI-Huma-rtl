`default_nettype none
// Wave 7 W7-A unit equivalence test for dcache_arr S2 rd_valid/rd_pf parity
// Compares dcache_arr (direct S2 valid_q/pf_q read) against golden S1-registered valid/pf model
// (including same-cycle pfc_en -> s1_rd_set forwarding, fw_en fills, and syn_inval_en invalidations).
module tb_arr_pf_eq;
  import dcache_pkg::*;
  import ttg_sram_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                 rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;
  logic [NSLOT-1:0]     s1_rd_en;
  logic [SET_W-1:0]     s1_rd_set     [NSLOT];
  logic [NLD-1:0]       s1_ld_data_re;
  logic [WBANK_W-1:0]   s1_rd_wbank   [NLD];
  logic                 s1_fs_en;
  logic [SET_W-1:0]     s1_fs_set;
  logic [PROBE_PORTS-1:0] probe_rd_en;
  logic [SET_W-1:0]       probe_rd_set   [PROBE_PORTS];
  logic [SETS-1:0]        set_any_valid;
  logic [PROBE_PORTS-1:0] probe_snap_valid;
  logic [SET_W-1:0]       probe_snap_set [PROBE_PORTS];
  logic [WAYS-1:0]        probe_snap_way_valid [PROBE_PORTS];
  logic [WAYS*TAG_W-1:0]  probe_snap_tag [PROBE_PORTS];
  logic [SET_W-1:0]     rd_set        [NSLOT];
  logic [WBANK_W-1:0]   ld_rd_wbank   [NLD];
  logic [WAYS-1:0]      rd_valid      [NSLOT];
  logic [WAYS-1:0]      rd_pf         [NSLOT];
  logic [NSLOT*WAYS*TAG_W-1:0] rd_tag;
  logic [NLD*WAYS*DW-1:0]      rd_data;
  logic [SET_W-1:0]     fs_set;
  logic [WAYS-1:0]      fs_valid, fs_dirty;
  logic [2:0]           fs_plru;
  logic [TAG_W-1:0]     fs_tag        [WAYS];
  logic [LINE_BITS-1:0] fs_line       [WAYS];
  logic [NLD-1:0]       pfc_en;
  logic [1:0]           pfc_way       [NLD];
  logic [NST-1:0]       st_dirty_en;
  logic [SET_W-1:0]     st_dirty_set  [NST];
  logic [1:0]           st_dirty_way  [NST];
  logic [NSLOT-1:0]     lu_en;
  logic [1:0]           lu_way        [NSLOT];
  logic [WBANKS-1:0]    swb_wr_en;
  logic [SET_W-1:0]     swb_wr_set    [WBANKS];
  logic [1:0]           swb_wr_way    [WBANKS];
  logic [DW-1:0]        swb_wr_data   [WBANKS];
  logic [SBW-1:0]       swb_wr_strb   [WBANKS];
  logic                 syn_inval_en;
  logic [SET_W-1:0]     syn_inval_set;
  logic [1:0]           syn_inval_way;
  logic                 fw_en;
  logic [SET_W-1:0]     fw_set;
  logic [1:0]           fw_way;
  logic [WAYS-1:0]      fw_way_oh;
  logic [TAG_W-1:0]     fw_tag;
  logic                 fw_dirty, fw_pf;
  logic [LINE_BITS-1:0] fw_data;

  dcache_arr dut (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .s1_rd_en, .s1_rd_set, .s1_ld_data_re, .s1_rd_wbank,
    .s1_fs_en, .s1_fs_set,
    .probe_rd_en, .probe_rd_set,
    .set_any_valid, .probe_snap_valid, .probe_snap_set, .probe_snap_way_valid, .probe_snap_tag,
    .rd_set, .ld_rd_wbank, .rd_valid, .rd_pf, .rd_tag, .rd_data,
    .fs_set, .fs_valid, .fs_dirty, .fs_plru, .fs_tag, .fs_line,
    .pfc_en, .pfc_way, .st_dirty_en, .st_dirty_set, .st_dirty_way,
    .lu_en, .lu_way,
    .swb_wr_en, .swb_wr_set, .swb_wr_way, .swb_wr_data, .swb_wr_strb,
    .syn_inval_en, .syn_inval_set, .syn_inval_way,
    .fw_en, .fw_set, .fw_way, .fw_way_oh, .fw_tag, .fw_dirty, .fw_pf, .fw_data
  );

  // Golden reference: legacy S1-registered valid_q/pf_q with pfc_clr forwarding
  logic [SETS-1:0][WAYS-1:0] ref_valid_q;
  logic [SETS-1:0][WAYS-1:0] ref_pf_q;
  logic [WAYS-1:0]           ref_rd_valid_q [NSLOT];
  logic [WAYS-1:0]           ref_rd_pf_q    [NSLOT];
  logic [NSLOT-1:0]          s1_rd_en_d1;

  logic [63:0] rng = 64'h1a2b_3c4d_5e6f_7788;
  function automatic logic [31:0] next_rand();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x[31:0];
  endfunction

  // Small hot-set pool (16 sets across all 4 colors) + occasional random sets to maximize same-set collisions
  function automatic logic [SET_W-1:0] pick_set(input logic [31:0] r);
    if (r[3:0] < 4'd13) return {r[5:4], 4'd0, r[7:6]};
    else                return r[15:8];
  endfunction

  int cyc_cnt = 0;
  int chk_cnt = 0;
  int fwd_hit_cnt = 0;
  int fill_cnt = 0;
  int inval_cnt = 0;

  initial begin
    rst_n         = 1'b0;
    rst_sw_addr   = '0;
    s1_rd_en      = '0;
    s1_ld_data_re = '0;
    s1_fs_en      = 1'b0;
    s1_fs_set     = '0;
    probe_rd_en   = '0;
    fs_set        = '0;
    pfc_en        = '0;
    st_dirty_en   = '0;
    lu_en         = '0;
    swb_wr_en     = '0;
    syn_inval_en  = 1'b0;
    syn_inval_set = '0;
    syn_inval_way = '0;
    fw_en         = 1'b0;
    fw_set        = '0;
    fw_way        = '0;
    fw_way_oh     = '0;
    fw_tag        = '0;
    fw_dirty      = 1'b0;
    fw_pf         = 1'b0;
    fw_data       = '0;
    for (int k = 0; k < NSLOT; k++) begin
      s1_rd_set[k] = '0; rd_set[k] = '0; lu_way[k] = '0;
      ref_rd_valid_q[k] = '0; ref_rd_pf_q[k] = '0;
    end
    for (int i = 0; i < NLD; i++) begin
      s1_rd_wbank[i] = '0; ld_rd_wbank[i] = '0; pfc_way[i] = '0;
    end
    for (int p = 0; p < PROBE_PORTS; p++) probe_rd_set[p] = '0;
    for (int p = 0; p < NST; p++) begin st_dirty_set[p] = '0; st_dirty_way[p] = '0; end
    for (int b = 0; b < WBANKS; b++) begin
      swb_wr_set[b] = '0; swb_wr_way[b] = '0; swb_wr_data[b] = '0; swb_wr_strb[b] = '0;
    end
    ref_valid_q = '0;
    ref_pf_q    = '0;
    s1_rd_en_d1 = '0;

    repeat (6) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < 50000; cyc++) begin
      logic [31:0] r0, r1;
      logic [WBANKS-1:0] used_wb;
      logic [NSLOT-1:0]  next_s1_en;
      logic [SET_W-1:0]  next_s1_set [NSLOT];
      logic [NLD-1:0]    next_pfc_en;
      logic [1:0]        next_pfc_way [NLD];
      logic              do_fw, do_inval;
      logic [SET_W-1:0]  fset;
      logic [1:0]        fway;
      logic              fpf;

      // 1. Check outputs on current cycle (after posedge updates)
      #1;
      for (int k = 0; k < NSLOT; k++) begin
        if (s1_rd_en_d1[k]) begin
          chk_cnt++;
          if (rd_valid[k] !== ref_rd_valid_q[k]) begin
            $fatal(1, "FAIL cyc=%0d slot=%0d rd_valid mismatch: dut=%b ref=%b set=%0h",
                   cyc, k, rd_valid[k], ref_rd_valid_q[k], rd_set[k]);
          end
          if (k < NLD) begin
            if (rd_pf[k] !== ref_rd_pf_q[k]) begin
              $fatal(1, "FAIL cyc=%0d slot=%0d rd_pf mismatch: dut=%b ref=%b set=%0h",
                     cyc, k, rd_pf[k], ref_rd_pf_q[k], rd_set[k]);
            end
          end
        end
      end

      // 2. Drive next cycle inputs at negedge clk (obeying true-1RW architectural invariants)
      @(negedge clk);
      r0 = next_rand();
      r1 = next_rand();

      do_fw    = (r0[3:0] < 4'd3);
      do_inval = !do_fw && (r0[3:0] == 4'd3);
      fset     = pick_set(next_rand());
      fway     = r0[5:4];
      fpf      = r0[6];

      fw_en         = do_fw;
      fw_set        = fset;
      fw_way        = fway;
      fw_way_oh     = WAYS'(1) << fway;
      // Use unique tag per (color, set, way) to satisfy VIPT single-color residency SVA on fills
      fw_tag        = {fset, fway, r1[9:0]};
      fw_dirty      = r0[7];
      fw_pf         = fpf;
      fw_data       = '0;

      syn_inval_en  = do_inval;
      syn_inval_set = fset;
      syn_inval_way = fway;

      // S2 pfc_en clears on currently-active S2 load slots (can collide with S1 reads on the SAME set!)
      next_pfc_en = '0;
      for (int i = 0; i < NLD; i++) begin
        logic [31:0] rp;
        rp = next_rand();
        next_pfc_way[i] = rp[1:0];
        if (s1_rd_en_d1[i] && (rp[3:2] != 2'd0)) begin
          next_pfc_en[i] = 1'b1;
        end
      end
      pfc_en  = next_pfc_en;
      pfc_way = next_pfc_way;

      // S1 read launch: strictly mutually exclusive with fw_en & syn_inval_en (fill_occupies_bank invariant)
      next_s1_en    = '0;
      s1_ld_data_re = '0;
      used_wb       = '0;
      for (int k = 0; k < NSLOT; k++) begin
        logic [31:0] rk;
        rk = next_rand();
        next_s1_set[k] = pick_set(rk);
        // Frequently force S1 read to hit same set as an active S2 pfc_en clear!
        if ((rk[19:16] < 4'd6) && (|next_pfc_en)) begin
          for (int j = 0; j < NLD; j++) begin
            if (next_pfc_en[j]) next_s1_set[k] = rd_set[j];
          end
        end
        if (!do_fw && !do_inval && rk[20]) begin
          if (k < NLD) begin
            logic [WBANK_W-1:0] wb;
            wb = rk[23:21];
            s1_rd_wbank[k] = wb;
            if (!used_wb[wb]) begin
              used_wb[wb]      = 1'b1;
              next_s1_en[k]    = 1'b1;
              s1_ld_data_re[k] = rk[24];
            end
          end else begin
            next_s1_en[k] = 1'b1;
          end
        end
      end
      s1_rd_en  = next_s1_en;
      s1_rd_set = next_s1_set;

      // 3. Advance clock and update golden reference model identically to old S1-registered dcache_arr
      @(posedge clk);
      begin
        logic [SETS-1:0][WAYS-1:0] n_valid, n_pf;
        n_valid = ref_valid_q;
        n_pf    = ref_pf_q;
        for (int i = 0; i < NLD; i++) begin
          if (pfc_en[i]) n_pf[rd_set[i]][pfc_way[i]] = 1'b0;
        end
        if (fw_en) begin
          n_valid[fw_set][fw_way] = 1'b1;
          n_pf[fw_set][fw_way]    = fw_pf;
          fill_cnt++;
        end
        if (syn_inval_en) begin
          n_valid[syn_inval_set][syn_inval_way] = 1'b0;
          n_pf[syn_inval_set][syn_inval_way]    = 1'b0;
          inval_cnt++;
        end
        for (int k = 0; k < NSLOT; k++) begin
          if (s1_rd_en[k]) begin
            logic [WAYS-1:0] pfc_clr;
            pfc_clr = '0;
            for (int j = 0; j < NLD; j++) begin
              if (pfc_en[j] && (rd_set[j] == s1_rd_set[k])) begin
                pfc_clr[pfc_way[j]] = 1'b1;
                if (ref_pf_q[s1_rd_set[k]][pfc_way[j]]) fwd_hit_cnt++;
              end
            end
            ref_rd_valid_q[k] <= ref_valid_q[s1_rd_set[k]];
            ref_rd_pf_q[k]    <= ref_pf_q[s1_rd_set[k]] & ~pfc_clr;
            rd_set[k]         <= s1_rd_set[k];
          end
        end
        ref_valid_q <= n_valid;
        ref_pf_q    <= n_pf;
        s1_rd_en_d1 <= s1_rd_en;
        cyc_cnt++;
      end
    end

    if (chk_cnt < 10000 || fwd_hit_cnt < 100) begin
      $fatal(1, "FAIL tb_arr_pf_eq: insufficient coverage (chk_cnt=%0d fwd_hit_cnt=%0d)", chk_cnt, fwd_hit_cnt);
    end
    $display("PASS tb_arr_pf_eq: %0d cycles, %0d checks, 0 mismatches (fills=%0d invals=%0d pfc_same_set_fwd_hits=%0d)",
             cyc_cnt, chk_cnt, fill_cnt, inval_cnt, fwd_hit_cnt);
    $finish;
  end
endmodule
`default_nettype wire
