`default_nettype none
// Independent golden-model RTL equivalence testbench for lp_l2 (L2a STQ CAM + 4-entry Micro-WCB lookup
// + L2b registered STLF confirm & 4-entry WCB forwarding):
//   - Directed suite covering:
//       D1: STQ priority over WCB (both older STQ and WCB match -> STQ wins, wcb_fwd=0)
//       D2: Full-cover WCB L2b data forwarding across all 7 RISC-V load func3 (LB/LH/LW/LD/LBU/LHU/LWU) & offsets
//       D3: Partial within-line overlap -> L2_PARK / RC_SBUF / blk=wcb_slot_idx
//       D4: Cross-line overlap (lower line only, upper line line+1 only, both, neither) -> RC_SBUF / blk=NWCB
//       D5: Same-cycle WCB slot-free (wcb_valid[k]: 1->0) + L2b forwarding with unreset wcb_data[k]
//       D6: Invalid request filtering (!v, TLB_PF w/ & w/o wbd_l2b collision, TLB_MISS, mmio, stale epoch/!pipe_st)
//   - 100,000 random stress cycles comparing EVERY output (dec_a, dec_b, pl2b_q, wbd_l2b, fwd_data, cam_*)
//     against an independent byte-interval golden model.
module lp_l2_eq_tb;
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::replay_wait;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                 rst_n = 1'b0;
  lp_pl12_t             pl12 [NLD];
  logic [LQ-1:0]        pipe_st;
  logic [EPW-1:0]       ldq_ep [LQ];
  lp_stq_t              sq [SQ];
  logic [SQW-1:0]       head_q;
  logic [SQ-1:0]        head_ge_q;
  logic                 head_flag_q;
  logic [SQ-1:0]        alive_w;
  logic [NLD-1:0]       can_spec;
  logic [NWCB-1:0]      wcb_valid;
  logic [LINEW-1:0]     wcb_line  [NWCB];
  logic [DST_STRB_W-1:0] wcb_bmask [NWCB];
  logic [DST_DATA_W-1:0] wcb_data  [NWCB];

  lp_pl2b_t             dut_pl2b_q [NLD];
  logic [NLD-1:0]       dut_cam_en, dut_cam_unk, dut_cam_mdp_blk, dut_wbd_l2b;
  logic [SQW:0]         dut_cam_lo_tag [NLD];
  lp_l2dec_t            dut_dec_a [NLD], dut_dec_b [NLD];
  logic [XLEN_BITS-1:0] dut_fwd_data [NLD];

  lp_l2 u_dut (
    .clk(clk), .rst_n(rst_n),
    .pl12(pl12), .pipe_st(pipe_st), .ldq_ep(ldq_ep), .sq(sq),
    .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q),
    .alive_w(alive_w), .can_spec(can_spec),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line), .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
    .pl2b_q(dut_pl2b_q), .cam_en(dut_cam_en), .cam_unk(dut_cam_unk),
    .cam_mdp_blk(dut_cam_mdp_blk), .cam_lo_tag(dut_cam_lo_tag),
    .dec_a(dut_dec_a), .dec_b(dut_dec_b), .wbd_l2b(dut_wbd_l2b), .fwd_data(dut_fwd_data)
  );

  // =========================================================================
  // Independent Golden Reference Model (byte-interval arithmetic, no RTL code shared)
  // =========================================================================
  lp_pl2b_t ref_pl2b_q [NLD];

  function automatic int f3_width(input logic [2:0] f3);
    case (f3[1:0])
      2'b00:   return 1;
      2'b01:   return 2;
      2'b10:   return 4;
      default: return 8;
    endcase
  endfunction

  function automatic logic [63:0] ref_extract_bytes(
    input logic [63:0] raw64,
    input int          byte_off,
    input logic [2:0]  f3
  );
    logic [63:0] sh;
    sh = raw64 >> (byte_off * 8);
    case (f3)
      3'b000: return {{56{sh[7]}},  sh[7:0]};    // LB
      3'b001: return {{48{sh[15]}}, sh[15:0]};   // LH
      3'b010: return {{32{sh[31]}}, sh[31:0]};   // LW
      3'b011: return sh;                         // LD
      3'b100: return {56'd0, sh[7:0]};           // LBU
      3'b101: return {48'd0, sh[15:0]};          // LHU
      3'b110: return {32'd0, sh[31:0]};          // LWU
      default: return sh;
    endcase
  endfunction

  function automatic logic ref_interval_overlap(
    input logic [32:0] a0, input int wa,
    input logic [32:0] b0, input int wb
  );
    logic [32:0] a1, b1;
    a1 = a0 + 33'(wa);
    b1 = b0 + 33'(wb);
    return (a0 < b1) && (b0 < a1);
  endfunction

  // Golden L2b + L2a check for all NLD ports at current cycle
  int total_checks = 0;
  int cnt_stq_prio = 0, cnt_wcb_fwd = 0, cnt_wcb_part = 0, cnt_wcb_cross = 0;
  int cnt_slot_free_fwd = 0, cnt_inv_filt = 0;
  logic [NWCB-1:0] prev_wcb_valid = '0;

  task automatic check_and_step(input string tag);
    lp_pl2b_t             exp_pl2b_d [NLD];
    lp_l2dec_t            exp_dec_a  [NLD];
    lp_l2dec_t            exp_dec_b  [NLD];
    logic [NLD-1:0]       exp_wbd_l2b;
    logic [XLEN_BITS-1:0] exp_fwd    [NLD];
    logic [NLD-1:0]       exp_cam_en, exp_cam_unk, exp_cam_mdp_blk;
    logic [SQW:0]         exp_cam_lo_tag [NLD];

    #1;
    for (int p = 0; p < NLD; p++) begin
      // ---- 1. Verify pl2b_q matches golden pipeline reg ----
      if (dut_pl2b_q[p] !== ref_pl2b_q[p]) begin
        $display("FAIL [%s] port %0d pl2b_q mismatch! dut=%h exp=%h", tag, p, dut_pl2b_q[p], ref_pl2b_q[p]);
        $fatal(1);
      end

      // ---- 2. Golden L2b ----
      exp_dec_b[p]     = '0;
      exp_dec_b[p].act = L2_NONE;
      exp_fwd[p]       = '0;
      if (ref_pl2b_q[p].v) begin
        if (ref_pl2b_q[p].wcb_fwd) begin
          int dw_idx;
          logic [63:0] dw_val;
          exp_dec_b[p].act = L2_WBD;
          dw_idx = int'(ref_pl2b_q[p].paddr[5:3]);
          dw_val = wcb_data[ref_pl2b_q[p].wcb_slot][dw_idx*64 +: 64];
          exp_fwd[p] = ref_extract_bytes(dw_val, int'(ref_pl2b_q[p].paddr[2:0]), ref_pl2b_q[p].func3);
          cnt_wcb_fwd++;
          if (!wcb_valid[ref_pl2b_q[p].wcb_slot] && prev_wcb_valid[ref_pl2b_q[p].wcb_slot]) begin
            cnt_slot_free_fwd++;
          end
        end else begin
          int cj, lw, sw;
          logic [32:0] l_pa, s_pa, l_vo, s_vo;
          logic hold, alive_s, ov_pa, ov_vo, cov_pa;
          cj      = int'(ref_pl2b_q[p].cand);
          lw      = f3_width(ref_pl2b_q[p].func3);
          sw      = f3_width(sq[cj].func3);
          alive_s = alive_w[cj];
          hold    = sq[cj].lrsc && !sq[cj].sc_pass;
          l_pa    = {1'b0, ref_pl2b_q[p].paddr};
          s_pa    = {1'b0, sq[cj].paddr};
          l_vo    = {21'd0, ref_pl2b_q[p].voff};
          s_vo    = {21'd0, sq[cj].vaddr[11:0]};
          ov_pa   = ref_interval_overlap(l_pa, lw, s_pa, sw);
          ov_vo   = ref_interval_overlap(l_vo, lw, s_vo, sw);
          cov_pa  = (l_pa >= s_pa) && ((l_pa + 33'(lw)) <= (s_pa + 33'(sw)));
          if (!alive_s || sq[cj].suppress) begin
            exp_dec_b[p].act = L2_RDY;
          end else if (!sq[cj].va_v) begin
            exp_dec_b[p].act   = L2_PARK;
            exp_dec_b[p].cause = RC_ADDR;
            exp_dec_b[p].blk   = SQW'(cj);
          end else if (sq[cj].pa_v) begin
            if (!ov_pa) begin
              exp_dec_b[p].act = L2_RDY;
            end else if (hold) begin
              exp_dec_b[p].act   = L2_PARK;
              exp_dec_b[p].cause = RC_HOLD;
              exp_dec_b[p].blk   = SQW'(cj);
            end else if (!cov_pa) begin
              exp_dec_b[p].act   = L2_PARK;
              exp_dec_b[p].cause = RC_HOLD;
              exp_dec_b[p].blk   = SQW'(cj);
            end else if (!sq[cj].data_v) begin
              exp_dec_b[p].act    = L2_PARK;
              exp_dec_b[p].cause  = RC_DATA;
              exp_dec_b[p].blk    = SQW'(cj);
              exp_dec_b[p].wait_c = RWW'(ref_pl2b_q[p].paddr[OW-1:0] - sq[cj].paddr[OW-1:0]);
            end else begin
              exp_dec_b[p].act = L2_WBD;
              exp_fwd[p] = ref_extract_bytes(
                sq[cj].data,
                int'(3'(ref_pl2b_q[p].paddr[OW-1:0] - sq[cj].paddr[OW-1:0])),
                ref_pl2b_q[p].func3
              );
            end
          end else begin
            // va_v && !pa_v: virtual-offset partial check
            if (!ov_vo) begin
              exp_dec_b[p].act = L2_RDY;
            end else begin
              exp_dec_b[p].act   = L2_PARK;
              exp_dec_b[p].cause = RC_ADDR;
              exp_dec_b[p].blk   = SQW'(cj);
            end
          end
        end
      end
      exp_wbd_l2b[p] = (exp_dec_b[p].act == L2_WBD) && pipe_st[ref_pl2b_q[p].ldq] &&
                       (ref_pl2b_q[p].epoch == ldq_ep[ref_pl2b_q[p].ldq]);

      if (dut_dec_b[p] !== exp_dec_b[p]) begin
        $display("FAIL [%s] port %0d dec_b mismatch! dut=%p exp=%p pl2b=%p",
                 tag, p, dut_dec_b[p], exp_dec_b[p], ref_pl2b_q[p]);
        $fatal(1);
      end
      if (dut_wbd_l2b[p] !== exp_wbd_l2b[p]) begin
        $display("FAIL [%s] port %0d wbd_l2b mismatch! dut=%0d exp=%0d", tag, p, dut_wbd_l2b[p], exp_wbd_l2b[p]);
        $fatal(1);
      end
      if (exp_wbd_l2b[p] && (dut_fwd_data[p] !== exp_fwd[p])) begin
        $display("FAIL [%s] port %0d fwd_data mismatch! wcb_fwd=%0d slot=%0d pa=%h f3=%0d dut=%h exp=%h",
                 tag, p, ref_pl2b_q[p].wcb_fwd, ref_pl2b_q[p].wcb_slot, ref_pl2b_q[p].paddr,
                 ref_pl2b_q[p].func3, dut_fwd_data[p], exp_fwd[p]);
        $fatal(1);
      end

      // ---- 3. Golden L2a (independent STQ walk + byte-by-byte WCB check) ----
      exp_cam_en[p] = pl12[p].v && (pl12[p].tlb == PL12_TLB_HIT) && !pl12[p].mmio;
      begin
        int older_cnt;
        logic cand_found, unk_younger, cand_is_unk;
        logic [SQW-1:0] cand_idx;
        logic [SQW:0]   lo_t;
        int lw;
        lw = f3_width(pl12[p].func3);
        if (pl12[p].snap_flag == head_flag_q) begin
          older_cnt = (pl12[p].snap_idx >= head_q) ? (int'(pl12[p].snap_idx) - int'(head_q)) : SQ;
        end else begin
          older_cnt = (pl12[p].snap_idx >= head_q) ? SQ : (SQ - int'(head_q) + int'(pl12[p].snap_idx));
        end
        cand_found  = 1'b0;
        unk_younger = 1'b0;
        cand_is_unk = 1'b0;
        cand_idx    = '0;
        lo_t        = {head_flag_q, head_q};
        for (int d = 0; d < older_cnt; d++) begin
          int j;
          logic j_flag;
          logic raw_u, raw_h, ov;
          j      = (int'(head_q) + d) % SQ;
          j_flag = ((int'(head_q) + d) >= SQ) ? !head_flag_q : head_flag_q;
          if (alive_w[j] && !sq[j].suppress) begin
            raw_u = !sq[j].va_v;
            if (!sq[j].va_v) begin
              raw_h = !can_spec[p] || (pl12[p].ss_v && sq[j].ss_v && (pl12[p].ssid == sq[j].ssid));
            end else if (sq[j].pa_v) begin
              ov    = ref_interval_overlap({1'b0, pl12[p].paddr}, lw, {1'b0, sq[j].paddr}, f3_width(sq[j].func3));
              raw_h = ov;
            end else begin
              ov    = ref_interval_overlap({21'd0, pl12[p].voff}, lw, {21'd0, sq[j].vaddr[11:0]}, f3_width(sq[j].func3));
              raw_h = ov;
            end
            if (raw_h) begin
              cand_found  = 1'b1;
              cand_idx    = SQW'(j);
              cand_is_unk = raw_u;
              unk_younger = 1'b0;
              lo_t        = {j_flag, SQW'(j)} + (SQW+1)'(1);
            end else if (raw_u) begin
              unk_younger = 1'b1;
            end
          end
        end
        exp_cam_unk[p]     = unk_younger;
        exp_cam_mdp_blk[p] = cand_found && cand_is_unk && can_spec[p];
        exp_cam_lo_tag[p]  = lo_t;

        if (dut_cam_en[p] !== exp_cam_en[p]) begin
          $display("FAIL [%s] port %0d cam_en mismatch! dut=%0d exp=%0d", tag, p, dut_cam_en[p], exp_cam_en[p]);
          $fatal(1);
        end
        if (exp_cam_en[p]) begin
          if (dut_cam_unk[p] !== exp_cam_unk[p] ||
              dut_cam_mdp_blk[p] !== exp_cam_mdp_blk[p] ||
              dut_cam_lo_tag[p] !== exp_cam_lo_tag[p]) begin
            $display("FAIL [%s] port %0d cam mismatch! unk=%0d/%0d mdp=%0d/%0d lo=%h/%h",
                     tag, p, dut_cam_unk[p], exp_cam_unk[p], dut_cam_mdp_blk[p], exp_cam_mdp_blk[p],
                     dut_cam_lo_tag[p], exp_cam_lo_tag[p]);
            $fatal(1);
          end
        end

        // Independent byte-by-byte WCB coverage/overlap calculation
        begin
          logic cross_l, any_ov, full_cov;
          int   hit_slot;
          int   off6;
          off6     = int'(pl12[p].paddr[5:0]);
          cross_l  = ((off6 + lw) > 64);
          any_ov   = 1'b0;
          full_cov = 1'b0;
          hit_slot = 0;

          if (!cross_l) begin
            for (int k = 0; k < NWCB; k++) begin
              if (wcb_valid[k] && (wcb_line[k] == pl12[p].paddr[31:6])) begin
                int matched_bytes;
                matched_bytes = 0;
                for (int b = 0; b < lw; b++) begin
                  if (wcb_bmask[k][off6 + b]) matched_bytes++;
                end
                if (matched_bytes > 0) begin
                  any_ov   = 1'b1;
                  hit_slot = k;
                  if (matched_bytes == lw) full_cov = 1'b1;
                end
              end
            end
          end else begin
            for (int b = 0; b < lw; b++) begin
              logic [31:0] bpa;
              bpa = pl12[p].paddr + 32'(b);
              for (int k = 0; k < NWCB; k++) begin
                if (wcb_valid[k] && (wcb_line[k] == bpa[31:6]) && wcb_bmask[k][bpa[5:0]]) begin
                  any_ov = 1'b1;
                end
              end
            end
          end

          exp_dec_a[p]     = '0;
          exp_dec_a[p].act = L2_NONE;
          exp_pl2b_d[p]    = '0;
          if (!pl12[p].v) begin
            cnt_inv_filt++;
          end else if (pl12[p].tlb == PL12_TLB_PF) begin
            exp_dec_a[p].act = exp_wbd_l2b[p] ? L2_WBP : L2_WBD;
            cnt_inv_filt++;
          end else if (pl12[p].tlb == PL12_TLB_MISS) begin
            exp_dec_a[p].act   = L2_RDY;
            exp_dec_a[p].cause = RC_TLB;
            cnt_inv_filt++;
          end else if (pl12[p].mmio) begin
            exp_dec_a[p].act = L2_MMW;
            cnt_inv_filt++;
          end else if (cand_found) begin
            // STQ takes priority over WCB!
            if (any_ov) cnt_stq_prio++;
            exp_pl2b_d[p].v        = pipe_st[pl12[p].ldq] && (pl12[p].epoch == ldq_ep[pl12[p].ldq]);
            exp_pl2b_d[p].ldq      = pl12[p].ldq;
            exp_pl2b_d[p].epoch    = pl12[p].epoch;
            exp_pl2b_d[p].cand     = cand_idx;
            exp_pl2b_d[p].paddr    = pl12[p].paddr;
            exp_pl2b_d[p].paddr_p1 = pl12[p].paddr_p1;
            exp_pl2b_d[p].paddr_m1 = pl12[p].paddr_m1;
            exp_pl2b_d[p].voff     = pl12[p].voff;
            exp_pl2b_d[p].func3    = pl12[p].func3;
            if (!exp_pl2b_d[p].v) cnt_inv_filt++;
          end else if (any_ov && !full_cov) begin
            exp_dec_a[p].act   = L2_PARK;
            exp_dec_a[p].cause = RC_SBUF;
            exp_dec_a[p].blk   = cross_l ? SQW'(NWCB) : SQW'(hit_slot);
            if (cross_l) cnt_wcb_cross++;
            else         cnt_wcb_part++;
          end else if (full_cov) begin
            exp_pl2b_d[p].v        = pipe_st[pl12[p].ldq] && (pl12[p].epoch == ldq_ep[pl12[p].ldq]);
            exp_pl2b_d[p].ldq      = pl12[p].ldq;
            exp_pl2b_d[p].epoch    = pl12[p].epoch;
            exp_pl2b_d[p].wcb_fwd  = 1'b1;
            exp_pl2b_d[p].wcb_slot = WCBW'(hit_slot);
            exp_pl2b_d[p].paddr    = pl12[p].paddr;
            exp_pl2b_d[p].func3    = pl12[p].func3;
            if (!exp_pl2b_d[p].v) cnt_inv_filt++;
          end else if (pl12[p].dcblk) begin
            exp_dec_a[p].act    = L2_PARK;
            exp_dec_a[p].cause  = RC_DC;
            exp_dec_a[p].wait_c = replay_wait(REPLAY_CONFLICT);
          end else if (pl12[p].bloom) begin
            exp_dec_a[p].act   = L2_RDY;
            exp_dec_a[p].cause = RC_DC;
          end else begin
            exp_dec_a[p].act = L2_DCW;
          end

          if (dut_dec_a[p] !== exp_dec_a[p]) begin
            $display("FAIL [%s] port %0d dec_a mismatch! dut=%p exp=%p pa=%h f3=%0d cross=%0d ov=%0d cov=%0d",
                     tag, p, dut_dec_a[p], exp_dec_a[p], pl12[p].paddr, pl12[p].func3, cross_l, any_ov, full_cov);
            $fatal(1);
          end
        end
      end
    end

    prev_wcb_valid = wcb_valid;
    @(posedge clk);
    @(negedge clk);
    for (int p = 0; p < NLD; p++) ref_pl2b_q[p] = rst_n ? exp_pl2b_d[p] : '0;
    total_checks++;
  endtask

  // Helper: build valid pl12 request with exact voff/paddr_p1/paddr_m1 invariants
  function automatic lp_pl12_t mk_req(
    input logic [LQW-1:0] ldq,
    input logic [EPW-1:0] ep,
    input logic [31:0]    pa,
    input logic [2:0]     f3,
    input logic [SQW-1:0] snap_i,
    input logic           snap_f,
    input logic [1:0]     tlb_st = PL12_TLB_HIT,
    input logic           mmio   = 1'b0,
    input logic           dcblk  = 1'b0,
    input logic           bloom  = 1'b0
  );
    lp_pl12_t r;
    r          = '0;
    r.v        = 1'b1;
    r.ldq      = ldq;
    r.epoch    = ep;
    r.paddr    = pa;
    r.paddr_p1 = pa[31:3] + 29'd1;
    r.paddr_m1 = pa[31:3] - 29'd1;
    r.voff     = pa[11:0];
    r.func3    = f3;
    r.snap_idx = snap_i;
    r.snap_flag = snap_f;
    r.tlb      = tlb_st;
    r.mmio     = mmio;
    r.dcblk    = dcblk;
    r.bloom    = bloom;
    return r;
  endfunction

  task automatic clear_all();
    for (int p = 0; p < NLD; p++) pl12[p] = '0;
    pipe_st     = '1;
    for (int e = 0; e < LQ; e++) ldq_ep[e] = EPW'(1);
    for (int j = 0; j < SQ; j++) sq[j] = '0;
    head_q      = '0;
    head_ge_q   = '1;
    head_flag_q = 1'b0;
    alive_w     = '0;
    can_spec    = '1;
    wcb_valid   = '0;
    for (int k = 0; k < NWCB; k++) begin
      wcb_line[k]  = '0;
      wcb_bmask[k] = '0;
      wcb_data[k]  = '0;
    end
  endtask

  // Simple deterministic 64-bit PRNG (xorshift64*)
  logic [63:0] rng = 64'h1234_5678_9ABC_DEF1;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x = x ^ (x >> 12);
    x = x ^ (x << 25);
    x = x ^ (x >> 27);
    rng = x;
    return x * 64'h2545_F491_4F6C_DD1D;
  endfunction

  initial begin
    clear_all();
    for (int p = 0; p < NLD; p++) ref_pl2b_q[p] = '0;
    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // -----------------------------------------------------------------------
    // D1: STQ priority over WCB (both STQ[2] and WCB[1] cover PA=0x1008)
    // -----------------------------------------------------------------------
    clear_all();
    alive_w[2]     = 1'b1;
    sq[2].va_v     = 1'b1;
    sq[2].pa_v     = 1'b1;
    sq[2].data_v   = 1'b1;
    sq[2].vaddr    = 64'h0000_0000_0000_1008;
    sq[2].paddr    = 32'h0000_1008;
    sq[2].func3    = 3'd3; // SD
    sq[2].data     = 64'h1122_3344_5566_7788;
    wcb_valid[1]   = 1'b1;
    wcb_line[1]    = 26'(32'h1000 >> 6);
    wcb_bmask[1]   = 64'hFFFF_FFFF_FFFF_FFFF;
    wcb_data[1]    = {8{64'hAAAA_BBBB_CCCC_DDDD}};
    pl12[0]        = mk_req(LQW'(3), EPW'(1), 32'h0000_1008, 3'd3, SQW'(5), 1'b0);
    check_and_step("D1_a");
    pl12[0]        = '0;
    #1;
    if (!dut_wbd_l2b[0] || dut_pl2b_q[0].wcb_fwd || dut_fwd_data[0] !== 64'h1122_3344_5566_7788) begin
      $display("FAIL D1: STQ did not win over WCB! wbd=%0d wcb_fwd=%0d got=%h",
               dut_wbd_l2b[0], dut_pl2b_q[0].wcb_fwd, dut_fwd_data[0]); $fatal(1);
    end
    check_and_step("D1_b");
    $display("PASS D1: STQ priority over WCB");

    // -----------------------------------------------------------------------
    // D2: Full-cover WCB L2b data forwarding across all 7 load func3 & slots
    // -----------------------------------------------------------------------
    clear_all();
    for (int k = 0; k < NWCB; k++) begin
      wcb_valid[k] = 1'b1;
      wcb_line[k]  = 26'h100 + 26'(k * 4);
      wcb_bmask[k] = 64'hFFFF_FFFF_FFFF_FFFF;
      for (int w = 0; w < 8; w++) begin
        wcb_data[k][w*64 +: 64] = 64'h8001_FE02_7F03_C504 ^ (64'(k) << 56) ^ (64'(w) << 40);
      end
    end
    for (int k = 0; k < NWCB; k++) begin
      for (int f3 = 0; f3 <= 6; f3++) begin
        int lw, off;
        lw  = f3_width(3'(f3));
        off = ((k * 13 + f3 * 7) % 64) & ~(lw - 1); // naturally aligned within-line
        pl12[k % NLD] = mk_req(LQW'(k + 1), EPW'(1), {wcb_line[k], 6'(off)}, 3'(f3), SQW'(0), 1'b0);
        check_and_step("D2_a");
        pl12[k % NLD] = '0;
        check_and_step("D2_b");
      end
    end
    $display("PASS D2: Full-cover WCB L2b forwarding across all 7 func3 & 4 slots");

    // -----------------------------------------------------------------------
    // D3 & D4: Partial within-line overlap + Cross-line overlap (lo, hi, both, none)
    // -----------------------------------------------------------------------
    clear_all();
    wcb_valid[2] = 1'b1;
    wcb_line[2]  = 26'h200;
    wcb_bmask[2] = 64'h8000_0000_0000_000F; // bytes 0..3 and byte 63
    wcb_valid[3] = 1'b1;
    wcb_line[3]  = 26'h201;                 // line + 1
    wcb_bmask[3] = 64'h0000_0000_0000_0001; // byte 0 of line+1
    // Partial within-line: LD at off=0 (bytes 0..7, only 0..3 present) -> RC_SBUF blk=2
    pl12[0] = mk_req(LQW'(1), EPW'(1), {26'h200, 6'd0},  3'd3, SQW'(0), 1'b0);
    // Cross-line hitting lower line byte 63 (off=60, LD 8B -> bytes 60..63 & hi 0..3) -> RC_SBUF blk=4
    pl12[1] = mk_req(LQW'(2), EPW'(1), {26'h200, 6'd60}, 3'd3, SQW'(0), 1'b0);
    // Cross-line hitting ONLY upper line byte 0 (clear byte 63 on slot 2 -> test below)
    pl12[2] = mk_req(LQW'(3), EPW'(1), {26'h200, 6'd62}, 3'd2, SQW'(0), 1'b0); // LW off=62 -> 62,63 + hi 0,1
    check_and_step("D3_D4_a");
    wcb_bmask[2] = 64'h0000_0000_0000_0000; // lower line empty, upper line byte 0 hit ONLY!
    pl12[0] = mk_req(LQW'(4), EPW'(1), {26'h200, 6'd62}, 3'd2, SQW'(0), 1'b0); // LW off=62 -> hi 0,1 hits slot 3!
    pl12[1] = mk_req(LQW'(5), EPW'(1), {26'h200, 6'd62}, 3'd1, SQW'(0), 1'b0); // LH off=62 -> 62,63 only, misses!
    pl12[2] = '0;
    check_and_step("D3_D4_b");
    $display("PASS D3/D4: Partial & Cross-Line (lo/hi/both/miss) RC_SBUF Replay");

    // -----------------------------------------------------------------------
    // D5: Same-cycle WCB slot-free (wcb_valid: 1->0) + L2b forwarding
    // -----------------------------------------------------------------------
    clear_all();
    wcb_valid[0] = 1'b1;
    wcb_line[0]  = 26'h300;
    wcb_bmask[0] = 64'h0000_0000_0000_FF00; // bytes 8..15
    wcb_data[0][127:64] = 64'hDEAD_BEEF_CAFE_BABE;
    pl12[0] = mk_req(LQW'(6), EPW'(1), {26'h300, 6'd8}, 3'd3, SQW'(0), 1'b0);
    check_and_step("D5_a");
    // Free WCB slot 0 on the exact cycle L2b forwards (wcb_data[0] stays unreset!)
    wcb_valid[0] = 1'b0;
    wcb_bmask[0] = '0;
    pl12[0]      = '0;
    check_and_step("D5_b");
    $display("PASS D5: Same-cycle WCB slot-free + L2b forwarding");

    // -----------------------------------------------------------------------
    // D6: Invalid request filtering (!v, TLB_PF w/ & w/o wbd_l2b, TLB_MISS, mmio, stale epoch/!pipe_st)
    // -----------------------------------------------------------------------
    clear_all();
    wcb_valid[0] = 1'b1;
    wcb_line[0]  = 26'h400;
    wcb_bmask[0] = 64'hFFFF_FFFF_FFFF_FFFF;
    wcb_data[0]  = {8{64'h0123_4567_89AB_CDEF}};
    // Launch a WCB fwd on port 0 so next cycle wbd_l2b[0] == 1, then send TLB_PF on port 0!
    pl12[0] = mk_req(LQW'(7), EPW'(1), {26'h400, 6'd0}, 3'd3, SQW'(0), 1'b0);
    // Stale epoch on port 1 -> must NOT latch pl2b_d.v
    ldq_ep[8] = EPW'(2);
    pl12[1] = mk_req(LQW'(8), EPW'(1), {26'h400, 6'd8}, 3'd3, SQW'(0), 1'b0);
    // !pipe_st on port 2 -> must NOT latch pl2b_d.v
    pipe_st[9] = 1'b0;
    pl12[2] = mk_req(LQW'(9), EPW'(1), {26'h400, 6'd16}, 3'd3, SQW'(0), 1'b0);
    // TLB_MISS on port 3
    pl12[3] = mk_req(LQW'(10), EPW'(1), {26'h400, 6'd24}, 3'd3, SQW'(0), 1'b0, PL12_TLB_MISS);
    check_and_step("D6_a");
    // Now port 0 has wbd_l2b[0]=1 while L2a sees TLB_PF -> L2_WBP; port 1 sees TLB_PF w/o wbd_l2b -> L2_WBD; port 2 mmio -> L2_MMW
    pl12[0] = mk_req(LQW'(11), EPW'(1), {26'h400, 6'd0}, 3'd3, SQW'(0), 1'b0, PL12_TLB_PF);
    pl12[1] = mk_req(LQW'(12), EPW'(1), {26'h400, 6'd0}, 3'd3, SQW'(0), 1'b0, PL12_TLB_PF);
    pl12[2] = mk_req(LQW'(13), EPW'(1), {26'h400, 6'd0}, 3'd3, SQW'(0), 1'b0, PL12_TLB_HIT, 1'b1);
    pl12[3] = '0;
    check_and_step("D6_b");
    $display("PASS D6: Invalid request filtering & TLB_PF/wbd_l2b collision");

    // -----------------------------------------------------------------------
    // 100,000-cycle Random Stress Suite (hot 8-line address space + full STQ/WCB churn)
    // -----------------------------------------------------------------------
    clear_all();
    for (int cyc = 0; cyc < 100000; cyc++) begin
      logic [63:0] r0, r1;
      int cnt_stq;
      r0 = next_rng();
      head_q      = r0[5:0];
      head_flag_q = r0[6];
      cnt_stq     = int'(r0[11:7]) % 16; // 0..15 alive stores
      for (int j = 0; j < SQ; j++) begin
        head_ge_q[j] = (SQW'(j) >= head_q);
        alive_w[j]   = 1'b0;
      end
      // Populate alive STQ window with hot lines 0x500..0x507
      for (int d = 0; d < cnt_stq; d++) begin
        int j;
        logic [63:0] rs;
        logic [2:0]  sf3;
        int          sw, soff;
        logic [25:0] sline;
        j  = (int'(head_q) + d) % SQ;
        rs = next_rng();
        alive_w[j]     = 1'b1;
        sq[j]          = '0;
        sq[j].suppress = (rs[2:0] == 3'd0);
        sq[j].va_v     = (rs[5:3] != 3'd0);
        sq[j].pa_v     = sq[j].va_v && (rs[7:6] != 2'd0);
        sq[j].data_v   = (rs[9:8] != 2'd0);
        sq[j].lrsc     = (rs[13:10] == 4'd0);
        sq[j].sc_pass  = rs[14];
        sq[j].ss_v     = rs[15];
        sq[j].ssid     = rs[16 +: SSIDW];
        sf3            = {1'b0, rs[25:24]};
        sw             = f3_width(sf3);
        soff           = int'(rs[31:26]) & ~(sw - 1);
        sline          = 26'h500 + {23'd0, rs[34:32]};
        sq[j].func3    = sf3;
        sq[j].paddr    = {sline, 6'(soff)};
        sq[j].vaddr    = {52'd0, sline[5:0], 6'(soff)};
        sq[j].data     = next_rng();
      end

      // Populate 4 WCB slots with unique lines from 0x500..0x507 (respecting NO_DUP_LINE invariant!)
      // Preserve unreset wcb_data[k] when a slot is freed so same-cycle L2b forwarding works!
      begin
        logic [7:0]      used_l;
        logic [NWCB-1:0] keep_l2b;
        used_l   = '0;
        keep_l2b = '0;
        for (int k = 0; k < NWCB; k++) begin
          keep_l2b[k] = (ref_pl2b_q[0].v && ref_pl2b_q[0].wcb_fwd && ref_pl2b_q[0].wcb_slot == WCBW'(k)) ||
                        (ref_pl2b_q[1].v && ref_pl2b_q[1].wcb_fwd && ref_pl2b_q[1].wcb_slot == WCBW'(k)) ||
                        (ref_pl2b_q[2].v && ref_pl2b_q[2].wcb_fwd && ref_pl2b_q[2].wcb_slot == WCBW'(k)) ||
                        (ref_pl2b_q[3].v && ref_pl2b_q[3].wcb_fwd && ref_pl2b_q[3].wcb_slot == WCBW'(k));
          if (keep_l2b[k]) begin
            logic [63:0] rkeep;
            rkeep = next_rng();
            // 50% chance to free slot while preserving unreset data_q (tests same-cycle slot-free + L2b fwd!)
            if (rkeep[0]) begin
              wcb_valid[k] = 1'b0;
              wcb_bmask[k] = '0;
            end else if (wcb_valid[k]) begin
              used_l[wcb_line[k][2:0]] = 1'b1;
            end
          end
        end
        for (int k = 0; k < NWCB; k++) begin
          if (!keep_l2b[k]) begin
            logic [63:0] rw;
            logic [2:0]  li;
            rw = next_rng();
            if (rw[1]) begin
              li = rw[4:2];
              if (!used_l[li]) begin
                used_l[li]   = 1'b1;
                wcb_valid[k] = 1'b1;
                wcb_line[k]  = 26'h500 + {23'd0, li};
                case (rw[6:5])
                  2'd0: wcb_bmask[k] = 64'hFFFF_FFFF_FFFF_FFFF;
                  2'd1: wcb_bmask[k] = {8{rw[14:7]}};
                  2'd2: wcb_bmask[k] = 64'h0000_0000_0000_00FF << {rw[10:8], 3'b000};
                  default: wcb_bmask[k] = next_rng();
                endcase
                for (int w = 0; w < 8; w++) wcb_data[k][w*64 +: 64] = next_rng();
              end else begin
                wcb_valid[k] = 1'b0;
                wcb_bmask[k] = '0;
              end
            end else begin
              wcb_valid[k] = 1'b0;
              wcb_bmask[k] = '0;
            end
          end
        end
      end

      // Random pipe_st / ldq_ep / can_spec
      r1 = next_rng();
      pipe_st  = r1[LQ-1:0] | {LQ{r1[63]}};
      can_spec = r1[35:32];
      for (int e = 0; e < LQ; e++) ldq_ep[e] = EPW'((cyc + e) & 1) ? EPW'(1) : EPW'(2);

      // Generate NLD random load requests (mix of aligned, cross-line, PF, MISS, MMIO, invalid)
      for (int p = 0; p < NLD; p++) begin
        logic [63:0] rp;
        rp = next_rng();
        if (rp[2:0] == 3'd0) begin
          pl12[p] = '0;
        end else begin
          logic [2:0]  f3;
          int          lw, off;
          logic [25:0] lline;
          logic [1:0]  tlb_s;
          logic        mm, dcb, blm;
          logic [SQW:0] stag;
          int          sdist;
          f3    = (rp[5:3] == 3'd7) ? 3'd3 : rp[5:3]; // 0..6 valid RISC-V load func3
          lw    = f3_width(f3);
          // 12.5% chance of cross-line misaligned load (when lw >= 2), else naturally aligned within-line
          if (lw >= 2 && rp[8:6] == 3'd0) begin
            off = 64 - (1 + (int'(rp[11:9]) % (lw - 1)));
          end else begin
            off = int'(rp[14:9]) & ~(lw - 1);
          end
          lline = 26'h500 + {23'd0, rp[17:15]};
          tlb_s = (rp[21:18] == 4'd0) ? PL12_TLB_PF : ((rp[21:18] == 4'd1) ? PL12_TLB_MISS : PL12_TLB_HIT);
          mm    = (rp[25:22] == 4'd0);
          dcb   = (rp[28:26] == 3'd0);
          blm   = (rp[31:29] == 3'd0);
          sdist = (cnt_stq > 0) ? (int'(rp[36:32]) % (cnt_stq + 1)) : 0;
          stag  = {head_flag_q, head_q} + (SQW+1)'(sdist);
          pl12[p] = mk_req(
            LQW'(int'(rp[44:40]) % LQ),
            rp[45] ? EPW'(1) : EPW'(2),
            {lline, 6'(off)}, f3, stag[SQW-1:0], stag[SQW],
            tlb_s, mm, dcb, blm
          );
          pl12[p].ss_v = rp[46];
          pl12[p].ssid = rp[47 +: SSIDW];
        end
      end
      check_and_step("RAND");
    end

    if (cnt_stq_prio == 0 || cnt_wcb_fwd == 0 || cnt_wcb_part == 0 ||
        cnt_wcb_cross == 0 || cnt_slot_free_fwd == 0 || cnt_inv_filt == 0) begin
      $display("FAIL: insufficient coverage! stq_prio=%0d wcb_fwd=%0d wcb_part=%0d wcb_cross=%0d slot_free=%0d inv=%0d",
               cnt_stq_prio, cnt_wcb_fwd, cnt_wcb_part, cnt_wcb_cross, cnt_slot_free_fwd, cnt_inv_filt);
      $fatal(1);
    end
    $display("PASS lp_l2_eq: %0d cycles checked (0 diffs) | cov: stq_prio=%0d wcb_fwd=%0d wcb_part=%0d wcb_cross=%0d slot_free_fwd=%0d inv_filt=%0d",
             total_checks, cnt_stq_prio, cnt_wcb_fwd, cnt_wcb_part, cnt_wcb_cross, cnt_slot_free_fwd, cnt_inv_filt);
    $finish;
  end
endmodule
`default_nettype wire
