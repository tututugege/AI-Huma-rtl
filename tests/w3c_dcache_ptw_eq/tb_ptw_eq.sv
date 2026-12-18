`default_nettype none
// Standalone randomized RTL-vs-golden equivalence test for ptw_walk (Wave 3C W3b).
// Verifies cur_vpn_q/cur_root_q/cur_stlb_idx_q, stlb_rd_valid_q/stlb_rd_plru_q, decoupled STLB SRAM ADR,
// 4KB STLB / 2MB SP / PWC L1/L2, client_flush, wakeup, and mid-walk sfence_flush over 25,000 stress cycles.
module tb_ptw_eq;
  import memcpu_pkg::*;
  import ttg_cfg_pkg::*;
  import ttg_sram_pkg::*;
  import ttg_util_pkg::ttg_plru4_touch, ttg_util_pkg::ttg_plru4_victim;

  localparam int NCYC = 25000;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;
  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG;
  logic [PT_NCLIENT-1:0]    client_req_valid;
  logic [PT_VPN_W-1:0]      client_req_vpn       [PT_NCLIENT];
  logic [PT_PPN_IN_W-1:0]   client_req_root_ppn  [PT_NCLIENT];
  logic                     client_resp_consumed [PT_NCLIENT];
  logic                     client_flush         [PT_NCLIENT];
  logic                     sfence_flush;
  logic                     grant_valid;
  logic [PT_ID_W-1:0]       grant_req_id;
  logic                     event_valid;
  logic [XLEN_BITS-1:0]     event_data;
  logic [PT_ID_W-1:0]       event_req_id;
  logic                     wakeup_walk;
  logic                     client_req_ready       [PT_NCLIENT];
  logic                     client_resp_valid      [PT_NCLIENT];
  logic                     client_resp_fault      [PT_NCLIENT];
  logic [PT_VPN_W-1:0]      client_resp_vpn        [PT_NCLIENT];
  logic [PT_PPN_W-1:0]      client_resp_leaf_ppn   [PT_NCLIENT];
  logic [PT_PERM_W-1:0]     client_resp_leaf_perm  [PT_NCLIENT];
  logic [PT_LVL_W-1:0]      client_resp_leaf_level [PT_NCLIENT];
  logic                     issue_walk_read;
  logic [31:0]              walk_read_addr;

  ptw_walk u_dut (.*);

  // ---- Independent behavioral golden PTW + L2TLB/SP/PWC model ----
  logic                 gc_pend [PT_NCLIENT], gc_infl [PT_NCLIENT], gc_rv [PT_NCLIENT], gc_fault [PT_NCLIENT];
  logic [PT_VPN_W-1:0]  gc_vpn  [PT_NCLIENT];
  logic [PT_PPN_W-1:0]  gc_root [PT_NCLIENT], gc_ppn [PT_NCLIENT];
  logic [PT_PERM_W-1:0] gc_perm [PT_NCLIENT];
  logic [PT_LVL_W-1:0]  gc_lvl  [PT_NCLIENT];

  ptw_state_e           ge_state;
  logic                 ge_owner, ge_rr;
  logic [PT_PPN_W-1:0]  ge_next_ppn;
  logic [PT_ID_W-1:0]   ge_req_id;
  logic [PT_LVL_W-1:0]  ge_level;

  typedef struct {
    logic valid, glob;
    logic [PT_PPN_W-1:0] root, ppn;
    logic [PT_VPN_W-1:0] vpn;
    logic [PT_PERM_W-1:0] perm;
  } gs_e_t;
  gs_e_t g_stlb [PT_STLB_SETS][PT_STLB_WAYS];
  logic [2:0] g_plru [PT_STLB_SETS];

  typedef struct {
    logic valid, glob;
    logic [PT_LVL_W-1:0] lvl;
    logic [PT_PPN_W-1:0] root, ppn;
    logic [PT_VPN_PART_W-1:0] vpn2, vpn1;
    logic [PT_PERM_W-1:0] perm;
  } gsp_e_t;
  gsp_e_t g_sp [PT_SP_N];
  logic [PT_SP_IDX_W-1:0] g_sp_rr;

  typedef struct {
    logic valid, isl1;
    logic [PT_PPN_W-1:0] root, ppn;
    logic [PT_VPN_PART_W-1:0] vpn2, vpn1;
  } gpwc_e_t;
  gpwc_e_t g_pwc [PT_PWC_N];
  logic [PT_PWC_IDX_W-1:0] g_pwc_rr;

  logic [63:0] rng = 64'hdead_beef_cafe_1234;
  function automatic logic [31:0] next_rand();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng[31:0];
  endfunction

  function automatic logic [PT_STLB_IDX_W-1:0] stlb_idx(input logic [PT_VPN_W-1:0] v);
    return v[PT_STLB_IDX_W-1:0] ^ v[PT_VPN_PART_W +: PT_STLB_IDX_W];
  endfunction

  logic        ref_issue;
  logic [31:0] ref_addr;
  int cnt_stlb_hit = 0, cnt_sp_hit = 0, cnt_pwc_hit = 0, cnt_walks = 0, cnt_sfence = 0, cnt_flush = 0;

  task automatic compute_golden_out();
    logic [PT_VPN_W-1:0] cv;
    logic [PT_PPN_W-1:0] cr;
    logic [PT_VPN_PART_W-1:0] vp;
    cv = gc_vpn[ge_owner];
    cr = gc_root[ge_owner];
    ref_issue = 1'b0;
    ref_addr  = 32'd0;
    if (ge_state == PW_FIRST_REQ) begin
      ref_issue = 1'b1;
      ref_addr  = {cr, cv[2 * PT_VPN_PART_W +: PT_VPN_PART_W], 3'b0};
    end else if (ge_state == PW_NEXT_REQ) begin
      vp = (ge_level == 0) ? cv[0 +: 9] : (ge_level == 1) ? cv[9 +: 9] : cv[18 +: 9];
      ref_issue = 1'b1;
      ref_addr  = {ge_next_ppn, vp, 3'b0};
    end
  endtask

  task automatic step_golden_seq();
    logic [PT_NCLIENT-1:0] pend_a, sel_v, pub_v;
    logic [PT_VPN_W-1:0]   vpn_a [PT_NCLIENT];
    logic [PT_PPN_W-1:0]   root_a [PT_NCLIENT];
    logic sel_any, sel_c;
    ptw_state_e sb, sc, se, sw, sd;
    logic ob;
    logic [PT_ID_W-1:0] rid_c;
    logic in_fw, in_nw, ev_hit;
    logic p_flt, p_ptr, p_leaf;
    logic [PT_LVL_W-1:0] p_lvl;
    logic [PT_PPN_W-1:0] p_ppn;
    logic [PT_PERM_W-1:0] p_perm;
    logic h_stlb, h_sp, h_p1, h_p2, h_leaf, h_pwc;
    logic [PT_STLB_WAY_W-1:0] h_way;
    logic [PT_PPN_W-1:0] h_ppn, pwc_ppn;
    logic [PT_PERM_W-1:0] h_perm;
    logic [PT_LVL_W-1:0] h_lvl, pwc_nlvl;
    logic pub_any, pub_flt, go_next;
    logic [PT_PPN_W-1:0] pub_p;
    logic [PT_PERM_W-1:0] pub_pm;
    logic [PT_LVL_W-1:0] pub_l;
    logic [PT_VPN_W-1:0] cv;
    logic [PT_PPN_W-1:0] cr;
    logic [PT_STLB_IDX_W-1:0] cidx;

    for (int c = 0; c < PT_NCLIENT; c++) begin
      logic l = client_req_valid[c] && !(gc_pend[c] || gc_infl[c]);
      pend_a[c] = gc_pend[c] || l;
      vpn_a[c]  = l ? client_req_vpn[c] : gc_vpn[c];
      root_a[c] = l ? client_req_root_ppn[c][PT_PPN_W-1:0] : gc_root[c];
    end
    sel_any = 1'b0; sel_c = 1'b0; sel_v = '0;
    if (ge_state == PW_IDLE) begin
      if (pend_a[ge_rr])       begin sel_any = 1'b1; sel_c = ge_rr;  end
      else if (pend_a[!ge_rr]) begin sel_any = 1'b1; sel_c = !ge_rr; end
    end
    if (sel_any) sel_v[sel_c] = 1'b1;
    sb = sel_any ? PW_STLB_LK : ge_state;
    ob = sel_any ? sel_c : ge_owner;

    sc = sb; rid_c = ge_req_id;
    if (grant_valid) begin
      rid_c = grant_req_id;
      if (ge_state == PW_FIRST_REQ)     sc = PW_FIRST_WAIT;
      else if (ge_state == PW_NEXT_REQ) sc = PW_NEXT_WAIT;
    end
    in_fw  = (ge_state == PW_FIRST_WAIT) || (grant_valid && ge_state == PW_FIRST_REQ);
    in_nw  = (ge_state == PW_NEXT_WAIT)  || (grant_valid && ge_state == PW_NEXT_REQ);
    ev_hit = event_valid && (in_fw || in_nw) && (event_req_id == rid_c);
    p_lvl  = in_fw ? 2'd2 : ge_level;
    p_ppn  = event_data[29:10];
    p_perm = event_data[7:0];
    begin
      logic pv = event_data[0], pr = event_data[1], pw = event_data[2], px = event_data[3];
      logic resv = |event_data[63:54];
      logic mis = (p_lvl == 2'd1 && |event_data[18:10]) || (p_lvl == 2'd2 && |event_data[27:10]);
      p_flt = 1'b0; p_ptr = 1'b0; p_leaf = 1'b0;
      if (!pv || (!pr && pw) || resv) p_flt = 1'b1;
      else if (pr || px) begin if (mis) p_flt = 1'b1; else p_leaf = 1'b1; end
      else if (p_lvl == 2'd0) p_flt = 1'b1;
      else p_ptr = 1'b1;
    end

    cv = vpn_a[ge_owner];
    cr = root_a[ge_owner];
    cidx = stlb_idx(cv);
    h_stlb = 1'b0; h_way = '0; h_ppn = '0; h_perm = '0;
    h_sp = 1'b0; h_lvl = '0; h_p1 = 1'b0; h_p2 = 1'b0; pwc_ppn = '0; pwc_nlvl = '0;
    if (ge_state == PW_STLB_LK) begin
      for (int w = PT_STLB_WAYS - 1; w >= 0; w--) begin
        if (g_stlb[cidx][w].valid && g_stlb[cidx][w].vpn == cv &&
            (g_stlb[cidx][w].glob || g_stlb[cidx][w].root == cr)) begin
          h_stlb = 1'b1; h_way = 2'(w); h_ppn = g_stlb[cidx][w].ppn; h_perm = g_stlb[cidx][w].perm;
        end
      end
      for (int i = PT_SP_N - 1; i >= 0; i--) begin
        if (g_sp[i].valid && (g_sp[i].glob || g_sp[i].root == cr) &&
            g_sp[i].vpn2 == cv[26:18] && (g_sp[i].lvl == 2'd2 || g_sp[i].vpn1 == cv[17:9])) begin
          h_sp = 1'b1;
          if (!h_stlb) begin h_ppn = g_sp[i].ppn; h_perm = g_sp[i].perm; h_lvl = g_sp[i].lvl; end
        end
      end
      for (int i = PT_PWC_N - 1; i >= 0; i--) begin
        if (g_pwc[i].valid && g_pwc[i].isl1 && g_pwc[i].root == cr &&
            g_pwc[i].vpn2 == cv[26:18] && g_pwc[i].vpn1 == cv[17:9]) begin
          h_p1 = 1'b1; pwc_ppn = g_pwc[i].ppn; pwc_nlvl = 2'd0;
        end
        if (g_pwc[i].valid && !g_pwc[i].isl1 && g_pwc[i].root == cr && g_pwc[i].vpn2 == cv[26:18]) begin
          h_p2 = 1'b1;
          if (!h_p1) begin pwc_ppn = g_pwc[i].ppn; pwc_nlvl = 2'd1; end
        end
      end
    end
    h_leaf = h_stlb || h_sp;
    h_pwc  = !h_leaf && (h_p1 || h_p2);
    if (h_stlb) cnt_stlb_hit++;
    else if (h_sp) cnt_sp_hit++;
    else if (h_pwc) cnt_pwc_hit++;

    pub_any = h_leaf || (ev_hit && (p_flt || p_leaf));
    go_next = ev_hit && p_ptr;
    pub_flt = h_leaf ? 1'b0 : p_flt;
    pub_p   = h_leaf ? h_ppn : p_ppn;
    pub_pm  = h_leaf ? h_perm : p_perm;
    pub_l   = h_leaf ? (h_stlb ? 2'd0 : h_lvl) : p_lvl;
    pub_v   = '0;
    if (pub_any) pub_v[ge_owner] = 1'b1;

    se = sc;
    if (pub_any) se = PW_IDLE;
    else if (h_pwc || go_next) se = PW_NEXT_REQ;
    else if (ge_state == PW_STLB_LK && !h_leaf && !h_pwc) se = PW_FIRST_REQ;

    sw = se;
    if (wakeup_walk) begin
      if (se == PW_FIRST_WAIT)     sw = PW_FIRST_REQ;
      else if (se == PW_NEXT_WAIT) sw = PW_NEXT_REQ;
    end
    sd = ((sw != PW_IDLE) && client_flush[ob]) ? PW_IDLE : sw;

    // Update L2TLB / SP / PWC
    if (sfence_flush) begin
      cnt_sfence++;
      for (int s = 0; s < PT_STLB_SETS; s++) begin
        g_plru[s] = '0;
        for (int w = 0; w < PT_STLB_WAYS; w++) g_stlb[s][w].valid = 1'b0;
      end
      for (int i = 0; i < PT_SP_N; i++) g_sp[i].valid = 1'b0;
      g_sp_rr = '0;
      for (int i = 0; i < PT_PWC_N; i++) g_pwc[i].valid = 1'b0;
      g_pwc_rr = '0;
    end else begin
      if (h_stlb) g_plru[cidx] = ttg_plru4_touch(g_plru[cidx], h_way);
      if (ev_hit && p_leaf && p_lvl == 2'd0) begin
        int vw = -1;
        for (int w = 0; w < PT_STLB_WAYS; w++) if (!g_stlb[cidx][w].valid && vw == -1) vw = w;
        if (vw == -1) vw = int'(ttg_plru4_victim(g_plru[cidx]));
        g_stlb[cidx][vw] = '{valid: 1'b1, glob: p_perm[5], root: cr, vpn: cv, ppn: p_ppn, perm: p_perm};
        g_plru[cidx] = ttg_plru4_touch(g_plru[cidx], 2'(vw));
      end
      if (ev_hit && p_leaf && p_lvl != 2'd0) begin
        int sl = -1;
        for (int i = 0; i < PT_SP_N; i++) begin
          if (sl == -1 && g_sp[i].valid && g_sp[i].lvl == p_lvl && (g_sp[i].glob || g_sp[i].root == cr) &&
              g_sp[i].vpn2 == cv[26:18] && (p_lvl == 2'd2 || g_sp[i].vpn1 == cv[17:9])) sl = i;
        end
        if (sl == -1) for (int i = 0; i < PT_SP_N; i++) if (!g_sp[i].valid && sl == -1) sl = i;
        if (sl == -1) begin sl = int'(g_sp_rr); g_sp_rr = g_sp_rr + 1'b1; end
        g_sp[sl] = '{valid: 1'b1, glob: p_perm[5], lvl: p_lvl, root: cr,
                     vpn2: cv[26:18], vpn1: cv[17:9], ppn: p_ppn, perm: p_perm};
      end
      if (ev_hit && p_ptr) begin
        int sl = -1;
        logic isl1 = (p_lvl == 2'd1);
        for (int i = 0; i < PT_PWC_N; i++) begin
          if (sl == -1 && g_pwc[i].valid && g_pwc[i].isl1 == isl1 && g_pwc[i].root == cr &&
              g_pwc[i].vpn2 == cv[26:18] && (!isl1 || g_pwc[i].vpn1 == cv[17:9])) sl = i;
        end
        if (sl == -1) for (int i = 0; i < PT_PWC_N; i++) if (!g_pwc[i].valid && sl == -1) sl = i;
        if (sl == -1) begin sl = int'(g_pwc_rr); g_pwc_rr = g_pwc_rr + 1'b1; end
        g_pwc[sl] = '{valid: 1'b1, isl1: isl1, root: cr, vpn2: cv[26:18], vpn1: isl1 ? cv[17:9] : 9'd0, ppn: p_ppn};
      end
    end

    // Update clients
    for (int c = 0; c < PT_NCLIENT; c++) begin
      logic l = client_req_valid[c] && !(gc_pend[c] || gc_infl[c]);
      logic rva = gc_rv[c] && !client_resp_consumed[c] && !client_req_valid[c];
      gc_pend[c] = client_flush[c] ? 1'b0 : (pend_a[c] && !sel_v[c]);
      gc_infl[c] = client_flush[c] ? 1'b0 : ((gc_infl[c] || sel_v[c]) && !pub_v[c]);
      gc_rv[c]   = client_flush[c] ? 1'b0 : (pub_v[c] || rva);
      if (l) begin gc_vpn[c] = client_req_vpn[c]; gc_root[c] = client_req_root_ppn[c][PT_PPN_W-1:0]; end
      if (pub_v[c]) begin
        cnt_walks++;
        gc_fault[c] = pub_flt;
        gc_ppn[c]   = pub_flt ? '0 : pub_p;
        gc_perm[c]  = pub_flt ? '0 : pub_pm;
        gc_lvl[c]   = pub_flt ? '0 : pub_l;
      end
    end

    ge_state  = sd;
    ge_owner  = ob;
    ge_req_id = rid_c;
    if (sel_any) ge_rr = !sel_c;
    if (h_pwc) begin ge_next_ppn = pwc_ppn; ge_level = pwc_nlvl; end
    else if (ge_state == PW_FIRST_REQ && !sel_any && !h_pwc && !go_next && ge_state == PW_FIRST_REQ) begin end
    if (ge_state == PW_FIRST_REQ && sb == PW_STLB_LK) ge_level = 2'd2;
    if (go_next) begin ge_next_ppn = p_ppn; ge_level = p_lvl - 2'd1; end
  endtask

  logic [PT_ID_W-1:0] next_rid = '0;
  logic               pend_mem_v = 1'b0;
  logic [PT_ID_W-1:0] pend_mem_id = '0;
  int                 pend_mem_cnt = 0;

  initial begin
    client_req_valid = '0; sfence_flush = 1'b0;
    grant_valid = 1'b0; grant_req_id = '0;
    event_valid = 1'b0; event_data = '0; event_req_id = '0; wakeup_walk = 1'b0;
    for (int c = 0; c < PT_NCLIENT; c++) begin
      client_req_vpn[c] = '0; client_req_root_ppn[c] = '0;
      client_resp_consumed[c] = 1'b0; client_flush[c] = 1'b0;
      gc_pend[c] = 1'b0; gc_infl[c] = 1'b0; gc_rv[c] = 1'b0; gc_fault[c] = 1'b0;
      gc_vpn[c] = '0; gc_root[c] = '0; gc_ppn[c] = '0; gc_perm[c] = '0; gc_lvl[c] = '0;
    end
    ge_state = PW_IDLE; ge_owner = 1'b0; ge_rr = 1'b0; ge_next_ppn = '0; ge_req_id = '0; ge_level = '0;
    for (int s = 0; s < PT_STLB_SETS; s++) begin
      g_plru[s] = '0;
      for (int w = 0; w < PT_STLB_WAYS; w++) g_stlb[s][w] = '{default: '0};
    end
    for (int i = 0; i < PT_SP_N; i++) g_sp[i] = '{default: '0};
    g_sp_rr = '0;
    for (int i = 0; i < PT_PWC_N; i++) g_pwc[i] = '{default: '0};
    g_pwc_rr = '0;

    // Sweep reset for 256-depth STLB SRAM
    rst_n = 1'b0;
    for (int s = 0; s < PT_STLB_SETS + 4; s++) begin
      @(negedge clk);
      rst_sw_addr = SRAM_SWEEP_AW'(s);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [2:0] vpn2, vpn1, vpn0;
      logic [31:0] r;
      logic [1:0] kind;
      @(negedge clk);
      // Random TLB requests across small VPN working set (8 sets x 6 VPNs -> heavy STLB/SP/PWC/PLRU reuse!)
      for (int c = 0; c < PT_NCLIENT; c++) begin
        client_resp_consumed[c] = gc_rv[c] && (next_rand() % 10 < 8);
        client_flush[c]         = (next_rand() % 40 == 0);
        if (client_flush[c]) cnt_flush++;
        if (!gc_pend[c] && !gc_infl[c] && (next_rand() % 10 < 5)) begin
          vpn2 = 3'(next_rand() % 3);
          vpn1 = 3'(next_rand() % 4);
          vpn0 = 3'(next_rand() % 6);
          client_req_valid[c]    = 1'b1;
          client_req_vpn[c]      = {6'd0, vpn2, 6'd0, vpn1, 6'd0, vpn0};
          client_req_root_ppn[c] = PT_PPN_IN_W'(20'h80000 + (next_rand() % 2));
        end else begin
          client_req_valid[c]    = 1'b0;
        end
      end
      sfence_flush = (next_rand() % 250 == 0);

      // Drive grant / event / wakeup from simulated mem_route
      grant_valid = 1'b0; grant_req_id = '0;
      event_valid = 1'b0; event_data = '0; event_req_id = '0;
      wakeup_walk = 1'b0;

      #1;
      compute_golden_out();
      if (issue_walk_read !== ref_issue || (ref_issue && walk_read_addr !== ref_addr)) begin
        $display("FAIL cyc=%0d walk_read mismatch issue=%b/%b addr=%h/%h",
                 cyc, issue_walk_read, ref_issue, walk_read_addr, ref_addr);
        $fatal(1);
      end
      for (int c = 0; c < PT_NCLIENT; c++) begin
        if (client_req_ready[c] !== !(gc_pend[c] || gc_infl[c]) ||
            client_resp_valid[c] !== gc_rv[c]) begin
          $display("FAIL cyc=%0d c=%0d ready/rv mismatch", cyc, c); $fatal(1);
        end
        if (gc_rv[c] && (client_resp_fault[c] !== gc_fault[c] || client_resp_vpn[c] !== gc_vpn[c] ||
                         client_resp_leaf_ppn[c] !== gc_ppn[c] || client_resp_leaf_perm[c] !== gc_perm[c] ||
                         client_resp_leaf_level[c] !== gc_lvl[c])) begin
          $display("FAIL cyc=%0d c=%0d resp payload mismatch", cyc, c); $fatal(1);
        end
      end

      // Route response / grant for this cycle
      if (pend_mem_v) begin
        if (pend_mem_cnt == 0) begin
          r = next_rand();
          if (r[3:0] == 4'd0) begin
            wakeup_walk = 1'b1;
          end else begin
            kind = r[5:4];
            event_valid  = 1'b1;
            event_req_id = pend_mem_id;
            if (kind == 2'd0) begin
              // Pointer PTE
              event_data = {34'd0, 20'(20'h81000 + r[11:6]), 2'b00, 8'h01};
            end else if (kind == 2'd1) begin
              // Valid leaf PTE (aligned for superpage too!)
              event_data = {34'd0, 2'b10, 18'd0, 2'b00, 2'b00, r[12], 1'b0, 4'h7};
            end else if (kind == 2'd2) begin
              // Valid 4KB leaf PTE
              event_data = {34'd0, 20'(20'h90000 + r[15:6]), 2'b00, 2'b00, r[16], 1'b0, 4'hF};
            end else begin
              // Fault PTE
              event_data = 64'd0;
            end
          end
          pend_mem_v = 1'b0;
        end else begin
          pend_mem_cnt--;
        end
      end else if (ref_issue && (next_rand() % 10 < 7)) begin
        grant_valid  = 1'b1;
        grant_req_id = next_rid;
        pend_mem_v   = 1'b1;
        pend_mem_id  = next_rid;
        pend_mem_cnt = int'(next_rand() % 3);
        next_rid     = next_rid + 1'b1;
      end

      #1;
      @(posedge clk);
      step_golden_seq();
    end

    $display("PASS tb_ptw_eq: %0d cyc 0 mismatches (walks=%0d stlb_hit=%0d sp_hit=%0d pwc_hit=%0d sfence=%0d flush=%0d)",
             NCYC, cnt_walks, cnt_stlb_hit, cnt_sp_hit, cnt_pwc_hit, cnt_sfence, cnt_flush);
    if (cnt_stlb_hit < 50 || cnt_pwc_hit < 20 || cnt_sfence < 20) begin
      $display("FAIL tb_ptw_eq: insufficient stress coverage!");
      $fatal(1);
    end
    $finish;
  end
endmodule
`default_nettype wire
