// Ref: back-end/Lsu/TlbMmu.cpp  TlbMmu::top_comb / translate_lsu_ports / flush / cancel_pending_walk / seq
`default_nettype none

// N-port translation core shared by the DTLB (one port per physical AGU, the type of a request comes with it)
// and the ITLB (FETCH=1, one fetch port).
// Per cycle exactly one of three modes: fence (SFENCE.VMA: flush the TLB and the walk), cancel (pipeline flush /
// mispredict: drop the
// walk, tell the PTW), translate (serve the ports).
module tlb_mmu_core import tlb_mmu_pkg::*; import ttg_cfg_pkg::*; #(
  parameter int LANES = 8,
  parameter bit FETCH = 1'b0,
  parameter int ENTRIES = 64,
  parameter int NPEEK = 0,
  parameter bit FWD_REQ_IS_PF = 1'b0
) (
  input  logic clk,
  input  logic rst_n,
  input  logic fence,
  input  logic cancel,
  input  logic [XLEN_BITS-1:0] satp,
  input  logic [1:0]  privilege,
  input  logic        mxr,
  input  logic        sum,
  input  logic        mprv,
  input  logic [1:0]  mpp,
  input  logic        req_valid [LANES],
  input  logic [XLEN_BITS-1:0] req_vaddr [LANES],
  input  logic        req_is_store [LANES],   // request is a store address (the port type is per request)
  input  logic        ptw_req_ready,
  input  logic        ptw_resp_valid,
  input  tlb_mmu_ptw_resp_t ptw_resp,
  input  logic pf_page_set,
  input  logic [VPN_W-1:0] pf_page_vpn,
  input  logic [XLEN_BITS-1:0] peek_vaddr [(NPEEK > 0) ? NPEEK : 1],
  output logic                 peek_ok    [(NPEEK > 0) ? NPEEK : 1],
  output logic [PA_BITS-1:0]   peek_paddr [(NPEEK > 0) ? NPEEK : 1],
  output logic                 resp_valid [LANES],
  output logic [1:0]           resp_result [LANES],
  output logic [PA_BITS-1:0]   resp_paddr [LANES],
  output logic [PA_ADJ_W-1:0]  resp_paddr_p1 [LANES],
  output logic [PA_ADJ_W-1:0]  resp_paddr_m1 [LANES],
  output logic                 resp_mmio [LANES],
  output logic                 ptw_req_valid,
  output logic [VPN_W-1:0]     ptw_req_vpn,
  output logic [PPN_W-1:0]     ptw_req_root_ppn,
  output logic        ptw_resp_consumed,
  output logic        ptw_flush,
  output logic        walk_next_v,
  output logic [VPN_W-1:0] walk_next_vpn
);


  logic translate;
  assign translate = !fence && !cancel;

  // ---- shared translation context (decoded once for all lanes) ----
  logic [1:0]        core_eff_priv;
  logic              core_bare;
  logic [ASID_W-1:0] cur_asid;
  assign core_eff_priv = effective_priv(FETCH ? ACC_FETCH : ACC_LOAD, privilege, mprv, mpp);
  assign core_bare     = (core_eff_priv == 2'd3) || !satp_on(satp);
  assign cur_asid      = satp_asid(satp);

  // ---- TLB array ----
  logic [ENTRIES-1:0] entry_valid, entry_asid_ok;
  tlb_mmu_entry_t     entry [ENTRIES];
  logic [LVL_W-1:0]   entry_level [ENTRIES];
  logic [VPN_W-1:0]   entry_vpn   [ENTRIES];
  tlb_mmu_xlat_t      entry_xlat  [ENTRIES];
  logic               refill_valid_end;
  tlb_mmu_entry_t     refill_end;

  tlb_mmu_store #(.ENTRIES(ENTRIES), .STORE_ADJ(!FETCH)) u_store (
    .clk, .rst_n, .fence, .refill_valid(refill_valid_end), .refill(refill_end), .entry_valid, .entry
  );

  // Shared ASID/global/valid filter (64 comparators once instead of 64 * LANES)
  always_comb begin
    for (int i = 0; i < ENTRIES; i++) begin
      entry_asid_ok[i] = entry_valid[i] && (entry[i].tag.global_page || (entry[i].tag.asid == cur_asid));
      entry_level[i]   = entry[i].tag.level;
      entry_vpn[i]     = entry[i].tag.vpn;
      entry_xlat[i]    = entry[i].xlat;
    end
  end

  if (FETCH) begin : g_single_walk
    // ---- ITLB single-slot walk (unchanged from Wave 3D W3a) ----
    tlb_mmu_walk_t walk_q, walk_d;

    logic           early_done, early_refill_ok, early_consume;
    tlb_mmu_entry_t early_refill;

    tlb_mmu_early u_early (
      .walk(walk_q), .resp_valid(ptw_resp_valid), .resp(ptw_resp), .done(early_done), .refill_ok(early_refill_ok),
      .refill(early_refill)
    );

    logic             walk0_active, refill0_valid, walk_satp_match, early_asid_ok;
    assign early_consume   = fence ? 1'b0 : (cancel ? early_done : 1'b0);
    assign walk0_active    = walk_q.active && !early_consume;
    assign refill0_valid   = early_refill_ok && cancel;
    assign walk_satp_match = (walk_q.satp == satp);
    assign early_asid_ok   = ptw_resp.perm[PERM_G] || (satp_asid(walk_q.satp) == cur_asid);

    logic [LANES-1:0] lane_live, walk_vpn_match, miss0, miss1, resp_perm_ok, use_refill1, retire;

    for (genvar l = 0; l < LANES; l++) begin : g_lane
      logic            table_hit;
      tlb_mmu_xlat_t   table_xlat;
      tlb_mmu_lookup #(.ENTRIES(ENTRIES), .HAS_ADJ(1'b0)) u_lookup (
        .entry_asid_ok, .entry_level, .entry_vpn, .entry_xlat,
        .vpn(req_vaddr[l][12 +: VPN_W]), .hit(table_hit), .xlat(table_xlat)
      );
      tlb_mmu_lane #(.HAS_ADJ(1'b0)) u_lane (
        .valid(req_valid[l] && translate), .access_type(ACC_FETCH),
        .vaddr(req_vaddr[l]), .eff_priv(core_eff_priv), .bare(core_bare), .mxr, .sum,
        .table_hit, .table_xlat, .refill0_valid, .refill_asid_ok(early_asid_ok), .refill(early_refill),
        .walk_vpn(walk_q.vpn), .ptw_resp_fault(ptw_resp.fault),
        .live(lane_live[l]), .walk_vpn_match(walk_vpn_match[l]),
        .miss0(miss0[l]), .miss1(miss1[l]), .resp_perm_ok(resp_perm_ok[l]),
        .use_refill1(use_refill1[l]), .retire(retire[l]), .result(resp_result[l]),
        .paddr(resp_paddr[l]), .paddr_p1(resp_paddr_p1[l]), .paddr_m1(resp_paddr_m1[l]), .mmio(resp_mmio[l])
      );
      assign resp_valid[l] = req_valid[l] && translate;
      logic unused_is_st;
      assign unused_is_st = req_is_store[l];
    end

    logic [LANES-1:0] a_req_raw, a_oh_raw, after_a_raw;
    logic             a_any_raw, a_perm_ok, a_any, a_consume, a_retire, a_ok, walk_issue;
    ttg_first_set #(.N(LANES)) u_first_a (.req(a_req_raw), .onehot(a_oh_raw), .any(a_any_raw));
    always_comb begin
      a_req_raw   = (walk_q.active && walk_satp_match) ? (lane_live & walk_vpn_match) : '0;
      for (int l = 0; l < LANES; l++) after_a_raw[l] = |(a_req_raw & ((LANES'(1) << l) - LANES'(1)));
      a_perm_ok   = |(a_oh_raw & resp_perm_ok);
      a_any       = a_any_raw && !early_consume;
      walk_issue  = translate && walk_q.active && !walk_q.req_sent && ptw_req_ready;
      a_consume   = a_any && walk_q.req_sent && ptw_resp_valid;
      a_retire    = a_any && early_done;
      a_ok        = a_retire && !ptw_resp.fault && a_perm_ok;
      retire      = a_retire ? a_oh_raw : '0;
      use_refill1 = a_ok ? after_a_raw : '0;
    end

    logic [LANES-1:0] b_oh_idle, b_oh_ok, b_oh_fault, b_oh;
    logic             b_any_idle, b_any_ok, b_any_fault, b_any;
    logic [VPN_W-1:0] b_vpn;
    tlb_mmu_walk_t    walk_b;
    ttg_first_set #(.N(LANES)) u_first_b_idle  (.req(miss0),               .onehot(b_oh_idle),  .any(b_any_idle));
    ttg_first_set #(.N(LANES)) u_first_b_ok    (.req(after_a_raw & miss1), .onehot(b_oh_ok),    .any(b_any_ok));
    ttg_first_set #(.N(LANES)) u_first_b_fault (.req(after_a_raw & miss0), .onehot(b_oh_fault), .any(b_any_fault));
    always_comb begin
      if (!walk0_active) begin
        b_oh  = b_oh_idle;
        b_any = b_any_idle;
      end else if (a_ok) begin
        b_oh  = b_oh_ok;
        b_any = b_any_ok;
      end else begin
        b_oh  = a_retire ? b_oh_fault : '0;
        b_any = a_retire && b_any_fault;
      end
      b_vpn = '0;
      for (int l = 0; l < LANES; l++) begin
        if (b_oh[l]) b_vpn = b_vpn | req_vaddr[l][12 +: VPN_W];
      end
      walk_b = '{
        active:        1'b1,
        req_sent:      1'b0,
        fault_pending: 1'b0,
        vpn:           b_vpn,
        access_type:   ACC_FETCH,
        satp:          satp,
        eff_priv:      core_eff_priv,
        mxr:           mxr,
        sum:           sum
      };
    end

    tlb_mmu_walk_t walk_end;
    always_comb begin
      if (b_any)                          walk_end = walk_b;
      else if (early_consume || a_retire) walk_end = '0;
      else begin
        walk_end = walk_q;
        if (walk_issue) walk_end.req_sent = 1'b1;
      end
      walk_d            = (fence || cancel) ? '0 : walk_end;
      refill_valid_end  = a_ok || refill0_valid;
      refill_end        = early_refill;
      ptw_req_valid     = walk_issue;
      ptw_req_vpn       = walk_q.vpn;
      ptw_req_root_ppn  = walk_q.satp[PPN_W-1:0];
      ptw_resp_consumed = early_consume || a_consume;
      ptw_flush         = fence || cancel;
    end

    assign walk_next_v   = walk_d.active;
    assign walk_next_vpn = walk_d.vpn;

    logic unused_pf;
    assign unused_pf = pf_page_set ^ (^pf_page_vpn);

    always_ff @(posedge clk) begin
      if (!rst_n) walk_q <= '0;
      else        walk_q <= walk_d;
    end
  end else begin : g_multi_walk
    // ---- DTLB multi-slot walk (DTLB_WALK_SLOTS=4, HoL-deadlock-free unconditional consume, W3a pure-FF issue) ----
    localparam int NSLOTS  = DTLB_WALK_SLOTS;
    localparam int SLOT_W  = $clog2(NSLOTS);

    tlb_mmu_walk_t      walks_q [NSLOTS];
    tlb_mmu_walk_t      walks_d [NSLOTS];
    logic [NSLOTS-1:0]  fault_hard_q, fault_hard_d;
    logic [NSLOTS-1:0]  slot_is_pf_q;
    logic [5:0]         fp_age_q [NSLOTS];
    logic [5:0]         fp_age_d [NSLOTS];
    logic [NSLOTS-1:0]  pre_fp_evict;
    logic [SLOT_W-1:0]  rr_issue_q, rr_issue_d;
    logic               pf_page_v_q, pf_page_drop;
    logic [VPN_W-1:0]   pf_page_q;

    // Pure-FF aged fault_pending eviction eligibility (63-cycle grace window covers RQ=24 & STQ=48 replay rotation)
    always_comb begin
      for (int i = 0; i < NSLOTS; i++) begin
        pre_fp_evict[i] = walks_q[i].active && walks_q[i].fault_pending && (&fp_age_q[i]);
      end
    end

    // 1. Unconditionally drain incoming PTW response into matching slot (or drop orphan)
    //    Precompute per-slot ASID match from pure-FF walks_q so 1-bit drain_asid_ok avoids a 16-bit
    //    ASID mux + 5x 16-bit ASID comparators on the ptw_resp -> u_lane critical path.
    logic               drain_en;
    logic               drain_refill_v, drain_asid_ok;
    tlb_mmu_entry_t     drain_refill;
    logic [NSLOTS-1:0]  drain_cand, drain_hit_oh, drain_slot_ok, drain_slot_pfm, drain_slot_ispf, slot_asid_ok;
    logic               drain_hit_any;
    logic [NSLOTS-1:0]  drain_clear;
    logic [NSLOTS-1:0]  drain_set_fault;

    always_comb begin
      for (int i = 0; i < NSLOTS; i++) begin
        slot_asid_ok[i]    = (satp_asid(walks_q[i].satp) == cur_asid);
        drain_cand[i]      = walks_q[i].active && walks_q[i].req_sent && !walks_q[i].fault_pending &&
                             (ptw_resp.vpn == walks_q[i].vpn);
        drain_slot_ok[i]   = !ptw_resp.fault &&
                             perm_ok(ptw_resp.perm, walks_q[i].access_type,
                                     walks_q[i].eff_priv, walks_q[i].sum, walks_q[i].mxr);
        drain_slot_pfm[i]  = pf_page_v_q && (walks_q[i].vpn == pf_page_q);
        drain_slot_ispf[i] = slot_is_pf_q[i] || drain_slot_pfm[i];
      end
    end

    ttg_first_set #(.N(NSLOTS)) u_first_drain (.req(drain_cand), .onehot(drain_hit_oh), .any(drain_hit_any));

    always_comb begin
      logic [ASID_W-1:0] drain_asid;
      drain_en        = !fence && ptw_resp_valid;
      drain_asid      = '0;
      drain_clear     = '0;
      drain_set_fault = '0;
      pf_page_drop    = 1'b0;

      for (int i = 0; i < NSLOTS; i++) begin
        if (drain_hit_oh[i]) drain_asid = drain_asid | satp_asid(walks_q[i].satp);
        if (drain_en && drain_hit_oh[i]) begin
          if (drain_slot_ok[i]) begin
            drain_clear[i] = 1'b1;
          end else if (cancel || drain_slot_ispf[i]) begin
            drain_clear[i] = 1'b1;
            if (drain_slot_pfm[i]) pf_page_drop = 1'b1;
          end else begin
            drain_set_fault[i] = 1'b1;
          end
        end
      end

      drain_asid_ok  = ptw_resp.perm[PERM_G] || |(drain_hit_oh & slot_asid_ok);
      drain_refill_v = drain_en && |(drain_hit_oh & drain_slot_ok);
      drain_refill   = '{
        tag:  '{global_page: ptw_resp.perm[PERM_G], asid: drain_asid,
                level: ptw_resp.level, vpn: ptw_resp.vpn},
        xlat: mk_xlat(ptw_resp.level, ptw_resp.ppn, ptw_resp.perm)
      };
    end
    logic unused_drain_any;
    assign unused_drain_any = drain_hit_any;

    // 2. W3a pure-FF round-robin walk issue (strictly disjoint from drain: req_sent==0 vs req_sent==1)
    logic               issue_en;
    logic [SLOT_W-1:0]  issue_slot;
    logic [VPN_W-1:0]   issue_vpn;
    logic [PPN_W-1:0]   issue_root;
    always_comb begin
      logic [SLOT_W-1:0] s;
      issue_en   = 1'b0;
      issue_slot = '0;
      issue_vpn  = '0;
      issue_root = '0;
      s          = '0;
      if (translate && ptw_req_ready) begin
        for (int k = 0; k < NSLOTS; k++) begin
          s = SLOT_W'(rr_issue_q + SLOT_W'(k));
          if (!issue_en && walks_q[s].active && !walks_q[s].req_sent && !walks_q[s].fault_pending) begin
            issue_en   = 1'b1;
            issue_slot = s;
            issue_vpn  = walks_q[s].vpn;
            issue_root = walks_q[s].satp[PPN_W-1:0];
          end
        end
      end
    end

    // 3. Parallel CAM + refill0 lookup per lane
    logic [LANES-1:0] lane_live, lane_miss0;
    logic [1:0]       lane_res [LANES];

    for (genvar l = 0; l < LANES; l++) begin : g_lane
      logic            table_hit;
      tlb_mmu_xlat_t   table_xlat;
      logic            unused_wvm, unused_miss1, unused_rpok;
      tlb_mmu_lookup #(.ENTRIES(ENTRIES), .HAS_ADJ(1'b1)) u_lookup (
        .entry_asid_ok, .entry_level, .entry_vpn, .entry_xlat,
        .vpn(req_vaddr[l][12 +: VPN_W]), .hit(table_hit), .xlat(table_xlat)
      );
      tlb_mmu_lane #(.HAS_ADJ(1'b1)) u_lane (
        .valid(req_valid[l] && translate),
        .access_type(req_is_store[l] ? ACC_STORE : ACC_LOAD),
        .vaddr(req_vaddr[l]), .eff_priv(core_eff_priv), .bare(core_bare), .mxr, .sum,
        .table_hit, .table_xlat, .refill0_valid(drain_refill_v), .refill_asid_ok(drain_asid_ok), .refill(drain_refill),
        .walk_vpn('0), .ptw_resp_fault(1'b0),
        .live(lane_live[l]), .walk_vpn_match(unused_wvm),
        .miss0(lane_miss0[l]), .miss1(unused_miss1), .resp_perm_ok(unused_rpok),
        .use_refill1(1'b0), .retire(1'b0), .result(lane_res[l]),
        .paddr(resp_paddr[l]), .paddr_p1(resp_paddr_p1[l]), .paddr_m1(resp_paddr_m1[l]), .mmio(resp_mmio[l])
      );
      assign resp_valid[l] = req_valid[l] && translate;
      logic unused_l;
      assign unused_l = lane_live[l] ^ unused_wvm ^ unused_miss1 ^ unused_rpok;
    end

    // 4. Parallel slot matching + single new-walk allocation
    //    Compute 64-bit SATP, 27-bit VPN, and permission-context comparisons directly from pure-FF walks_q
    //    in parallel with drain_en, gating with 1-bit drain_clear / drain_set_fault at the end.
    tlb_mmu_walk_t     slot_pre [NSLOTS];
    logic [NSLOTS-1:0] raw_satp_ok, slot_fp_pre, slot_fhard_pre;
    always_comb begin
      for (int i = 0; i < NSLOTS; i++) begin
        slot_pre[i] = walks_q[i];
        if (drain_clear[i])          slot_pre[i] = '0;
        else if (drain_set_fault[i]) slot_pre[i].fault_pending = 1'b1;
        if (issue_en && (SLOT_W'(i) == issue_slot)) slot_pre[i].req_sent = 1'b1;
        raw_satp_ok[i]    = walks_q[i].active && (walks_q[i].satp == satp);
        slot_fp_pre[i]    = (walks_q[i].fault_pending || drain_set_fault[i]) && !drain_clear[i];
        slot_fhard_pre[i] = walks_q[i].fault_pending ? fault_hard_q[i] : ptw_resp.fault;
      end
    end

    // Per-lane parallel match against walks_q[0..NSLOTS-1] (completely parallel with 64-entry CAM!)
    // Precompute fp_hit[l][NSLOTS-1:0] directly from pure-FF walks_q + req_vaddr + slot_fp_pre so
    // fault_pending matching and Shannon-expanded slot consumption tables finish BEFORE lane_miss0 arrives.
    function automatic logic [NSLOTS-1:0] first_set_slot(input logic [NSLOTS-1:0] v);
      logic [NSLOTS-1:0] oh;
      oh = '0;
      for (int i = 0; i < NSLOTS; i++) begin
        oh[i] = v[i] && !(|(v & ((NSLOTS'(1) << i) - NSLOTS'(1))));
      end
      return oh;
    endfunction

    function automatic logic [SLOT_W-1:0] oh_to_idx_slot(input logic [NSLOTS-1:0] oh);
      logic [SLOT_W-1:0] idx;
      idx = '0;
      for (int i = 0; i < NSLOTS; i++) begin
        if (oh[i]) idx = idx | SLOT_W'(i);
      end
      return idx;
    endfunction

    logic [LANES-1:0][NSLOTS-1:0] lane_slot_hit, fp_hit;
    logic [LANES-1:0]             lane_any_match, lane_alloc_cand, miss_en;
    always_comb begin
      logic [1:0] l_acc;
      logic       raw_vpn_eq, raw_perm_ok;
      l_acc       = '0;
      raw_vpn_eq  = 1'b0;
      raw_perm_ok = 1'b0;
      for (int l = 0; l < LANES; l++) begin
        l_acc             = req_is_store[l] ? ACC_STORE : ACC_LOAD;
        lane_any_match[l] = 1'b0;
        for (int i = 0; i < NSLOTS; i++) begin
          raw_vpn_eq  = (walks_q[i].vpn == req_vaddr[l][12 +: VPN_W]);
          raw_perm_ok = (walks_q[i].eff_priv == core_eff_priv) &&
                        (walks_q[i].sum == sum) && (walks_q[i].mxr == mxr) &&
                        ((walks_q[i].access_type == l_acc) ||
                         ((walks_q[i].access_type == ACC_LOAD) && (l_acc == ACC_STORE)));
          lane_slot_hit[l][i] = raw_satp_ok[i] && !drain_clear[i] && raw_vpn_eq &&
                                (!slot_fp_pre[i] || slot_fhard_pre[i] || raw_perm_ok);
          fp_hit[l][i]        = lane_slot_hit[l][i] && slot_fp_pre[i];
          if (lane_slot_hit[l][i]) lane_any_match[l] = 1'b1;
        end
        miss_en[l]         = translate && lane_miss0[l];
        lane_alloc_cand[l] = miss_en[l] && !lane_any_match[l];
      end
    end

    // Pick at most 1 new miss lane to allocate into a free (or fault_pending) slot
    logic [LANES-1:0] alloc_oh;
    logic             alloc_any;
    ttg_first_set #(.N(LANES)) u_first_alloc (.req(lane_alloc_cand), .onehot(alloc_oh), .any(alloc_any));

    // Flattened fault_pending consumption: precompute per-lane fire & slot-consume LUTs over all
    // 2^LANES patterns of miss_en IN PARALLEL with the 64-entry CAM, replacing the 5x4 serial seen_fp ripple!
    localparam int FP_MASKS = 1 << LANES;
    logic [LANES-1:0]  fp_fire_lut [FP_MASKS];
    logic [NSLOTS-1:0] fp_cons_lut [FP_MASKS];
    logic [NSLOTS-1:0] fp_consumed_slot;
    logic [LANES-1:0]  lane_fp_fire;
    always_comb begin
      for (int m = 0; m < FP_MASKS; m++) begin
        logic [NSLOTS-1:0] s_seen, s_pick;
        logic [LANES-1:0]  s_fire;
        s_seen = '0;
        s_fire = '0;
        for (int l = 0; l < LANES; l++) begin
          s_pick = first_set_slot(fp_hit[l] & ~s_seen);
          if (m[l]) begin
            s_fire[l] = |s_pick;
            s_seen    = s_seen | s_pick;
          end
        end
        fp_fire_lut[m] = s_fire;
        fp_cons_lut[m] = s_seen;
      end
      lane_fp_fire     = fp_fire_lut[miss_en];
      fp_consumed_slot = fp_cons_lut[miss_en];
    end

    // Speculatively precompute no-fp-consume free & evictable slots from pure slot_pre (parallel with CAM)
    logic [NSLOTS-1:0] slot_free_nofp, slot_fpe_nofp, f_oh_nofp, fp_oh_nofp;
    logic              f_v_nofp, fp_v_nofp;
    logic [SLOT_W-1:0] f_idx_nofp, fp_idx_nofp, dst_nofp;
    always_comb begin
      for (int i = 0; i < NSLOTS; i++) begin
        slot_free_nofp[i] = !slot_pre[i].active;
        slot_fpe_nofp[i]  = slot_pre[i].active && pre_fp_evict[i];
      end
      f_v_nofp    = |slot_free_nofp;
      f_oh_nofp   = first_set_slot(slot_free_nofp);
      f_idx_nofp  = oh_to_idx_slot(f_oh_nofp);
      fp_v_nofp   = |slot_fpe_nofp;
      fp_oh_nofp  = first_set_slot(slot_fpe_nofp);
      fp_idx_nofp = oh_to_idx_slot(fp_oh_nofp);
      dst_nofp    = f_v_nofp ? f_idx_nofp : fp_idx_nofp;
    end

    logic              new_alloc_v;
    logic [VPN_W-1:0]  new_alloc_vpn;
    logic [SLOT_W-1:0] alloc_dst;
    always_comb begin
      logic              fp_cons_any, alloc_is_st;
      logic [SLOT_W-1:0] f_idx_withfp, dst;
      logic [VPN_W-1:0]  alloc_vpn;
      tlb_mmu_walk_t     cur [NSLOTS];

      for (int l = 0; l < LANES; l++) begin
        resp_result[l] = lane_fp_fire[l] ? RES_FAULT : lane_res[l];
      end

      for (int i = 0; i < NSLOTS; i++) begin
        cur[i] = fp_consumed_slot[i] ? '0 : slot_pre[i];
      end

      fp_cons_any  = |fp_consumed_slot;
      f_idx_withfp = oh_to_idx_slot(first_set_slot(slot_free_nofp | fp_consumed_slot));

      alloc_vpn   = '0;
      alloc_is_st = 1'b0;
      for (int l = 0; l < LANES; l++) begin
        if (alloc_oh[l]) begin
          alloc_vpn   = alloc_vpn   | req_vaddr[l][12 +: VPN_W];
          alloc_is_st = alloc_is_st | req_is_store[l];
        end
      end

      new_alloc_v   = alloc_any && (fp_cons_any || f_v_nofp || fp_v_nofp);
      new_alloc_vpn = alloc_vpn;
      dst           = fp_cons_any ? f_idx_withfp : dst_nofp;
      alloc_dst     = dst;
      if (new_alloc_v) begin
        cur[dst] = '{
          active:        1'b1,
          req_sent:      1'b0,
          fault_pending: 1'b0,
          vpn:           alloc_vpn,
          access_type:   alloc_is_st ? ACC_STORE : ACC_LOAD,
          satp:          satp,
          eff_priv:      core_eff_priv,
          mxr:           mxr,
          sum:           sum
        };
      end

      for (int i = 0; i < NSLOTS; i++) begin
        walks_d[i] = (fence || cancel) ? '0 : cur[i];
        if (fence || cancel) begin
          fault_hard_d[i] = 1'b0;
          fp_age_d[i]     = 6'd0;
        end else if (new_alloc_v && (SLOT_W'(i) == dst)) begin
          fault_hard_d[i] = 1'b0;
          fp_age_d[i]     = 6'd0;
        end else if (fp_consumed_slot[i] || drain_clear[i]) begin
          fault_hard_d[i] = 1'b0;
          fp_age_d[i]     = 6'd0;
        end else if (drain_set_fault[i]) begin
          fault_hard_d[i] = ptw_resp.fault;
          fp_age_d[i]     = 6'd0;
        end else begin
          fault_hard_d[i] = fault_hard_q[i];
          fp_age_d[i]     = (walks_q[i].active && walks_q[i].fault_pending && !(&fp_age_q[i]))
                            ? (fp_age_q[i] + 6'd1) : fp_age_q[i];
        end
      end
      rr_issue_d        = fence ? '0 : (issue_en ? SLOT_W'(issue_slot + SLOT_W'(1)) : rr_issue_q);
      refill_valid_end  = drain_refill_v;
      refill_end        = drain_refill;
      ptw_req_valid     = issue_en;
      ptw_req_vpn       = issue_vpn;
      ptw_req_root_ppn  = issue_root;
      ptw_resp_consumed = drain_en;
      ptw_flush         = fence || cancel;
    end

    // Wave 9 T3: when FWD_REQ_IS_PF=1, pf_page_vpn[LANES-1:0] carries forward req_is_pf[0..LANES-1] from lp_l1.
    // Pre-compute same-VPN prefetch tag per lane at t=0 in parallel with 64-entry CAM (10 tiny 27b comparators),
    // eliminating the 58-level dtlb -> lp_l1 -> dtlb combinational boomerang into slot_is_pf_q!
    logic [LANES-1:0] fwd_is_pf, lane_pf_tag;
    logic             alloc_is_pf, eff_pf_set;
    logic [VPN_W-1:0] eff_pf_vpn;

    if (FWD_REQ_IS_PF) begin : g_fwd_pf
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_pf_legacy;
      assign unused_pf_legacy = pf_page_set ^ (^pf_page_vpn[VPN_W-1:LANES]);
      /* verilator lint_on UNUSEDSIGNAL */
      assign fwd_is_pf = pf_page_vpn[LANES-1:0];
      always_comb begin
        for (int l = 0; l < LANES; l++) begin
          lane_pf_tag[l] = fwd_is_pf[l];
          for (int q = 0; q < LANES; q++) begin
            if ((q != l) && fwd_is_pf[q] && (req_vaddr[q][12 +: VPN_W] == req_vaddr[l][12 +: VPN_W]))
              lane_pf_tag[l] = 1'b1;
          end
        end
      end
      assign alloc_is_pf = new_alloc_v && |(alloc_oh & lane_pf_tag);
      assign eff_pf_set  = alloc_is_pf;
      assign eff_pf_vpn  = new_alloc_vpn;
    end else begin : g_leg_pf
      assign fwd_is_pf   = '0;
      assign lane_pf_tag = '0;
      assign alloc_is_pf = pf_page_set && (pf_page_vpn == new_alloc_vpn);
      assign eff_pf_set  = pf_page_set;
      assign eff_pf_vpn  = pf_page_vpn;
    end

    assign walk_next_v   = new_alloc_v;
    assign walk_next_vpn = new_alloc_vpn;

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        for (int i = 0; i < NSLOTS; i++) begin
          walks_q[i]  <= '0;
          fp_age_q[i] <= 6'd0;
        end
        fault_hard_q <= '0;
        slot_is_pf_q <= '0;
        rr_issue_q   <= '0;
        pf_page_v_q  <= 1'b0;
        pf_page_q    <= '0;
      end else begin
        for (int i = 0; i < NSLOTS; i++) begin
          walks_q[i]  <= walks_d[i];
          fp_age_q[i] <= fp_age_d[i];
        end
        fault_hard_q <= fault_hard_d;
        if (fence || cancel) begin
          slot_is_pf_q <= '0;
        end else begin
          for (int i = 0; i < NSLOTS; i++) begin
            if (new_alloc_v && (SLOT_W'(i) == alloc_dst))
              slot_is_pf_q[i] <= alloc_is_pf;
            else if (drain_clear[i] || fp_consumed_slot[i])
              slot_is_pf_q[i] <= 1'b0;
          end
        end
        rr_issue_q <= rr_issue_d;
        if (eff_pf_set) begin
          pf_page_v_q <= 1'b1;
          pf_page_q   <= eff_pf_vpn;
        end else if (pf_page_drop) begin
          pf_page_v_q <= 1'b0;
        end
      end
    end
  end

  // ---- Optional read-only CAM peek ports (TlbMmu::peek_translate for ACC_FETCH, zero PTW / side effects) ----
  if (NPEEK > 0) begin : g_peek
    logic [1:0]        pk_eff_priv;
    logic              pk_pass;
    assign pk_eff_priv = effective_priv(ACC_FETCH, privilege, mprv, mpp);
    assign pk_pass     = (pk_eff_priv == 2'd3) || !satp_on(satp);

    for (genvar p = 0; p < NPEEK; p++) begin : g_p
      logic          pk_tbl_hit, pk_rf_hit, pk_hit;
      /* verilator lint_off UNUSEDSIGNAL */  // peek only reads level, ppn, perm (not ppn_p1 / ppn_m1)
      tlb_mmu_xlat_t pk_tbl_xlat, pk_xlat;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [PA_BITS-1:0] pk_id_pa;

      tlb_mmu_lookup #(.ENTRIES(ENTRIES), .HAS_ADJ(1'b0)) u_pk_lookup (
        .entry_asid_ok, .entry_level, .entry_vpn, .entry_xlat,
        .vpn(peek_vaddr[p][12 +: VPN_W]),
        .hit(pk_tbl_hit), .xlat(pk_tbl_xlat)
      );

      always_comb begin
        pk_id_pa   = (RV64 && (peek_vaddr[p][XLEN_BITS-1:PA_BITS] != '0))
                     ? PA_BITS'(32'h7fff_ffff) : peek_vaddr[p][PA_BITS-1:0];
        pk_rf_hit  = refill_valid_end && !fence && tag_match(refill_end.tag, peek_vaddr[p][12 +: VPN_W], cur_asid);
        pk_hit     = pk_rf_hit || pk_tbl_hit;
        pk_xlat    = pk_rf_hit ? refill_end.xlat : pk_tbl_xlat;
        if (pk_pass) begin
          peek_ok[p]    = 1'b1;
          peek_paddr[p] = pk_id_pa;
        end else if (va_canonical(peek_vaddr[p]) && pk_hit &&
                     perm_ok(pk_xlat.perm, ACC_FETCH, pk_eff_priv, sum, mxr)) begin
          peek_ok[p]    = 1'b1;
          peek_paddr[p] = compose_paddr(peek_vaddr[p][VLOW_W-1:0], pk_xlat.level, pk_xlat.ppn);
        end else begin
          peek_ok[p]    = 1'b0;
          peek_paddr[p] = '0;
        end
      end
    end
  end else begin : g_nopeek
    assign peek_ok[0]    = 1'b0;
    assign peek_paddr[0] = '0;
    logic unused_pk;
    assign unused_pk = ^peek_vaddr[0];
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (!FETCH && rst_n) begin
      for (int l = 0; l < LANES; l++) begin
        if (resp_valid[l] && (resp_result[l] == RES_HIT) && (resp_mmio[l] != is_mmio_paddr(resp_paddr[l])))
          $error("tlb_mmu_core: lane %0d resp_mmio=%b != is_mmio_paddr(%h)", l, resp_mmio[l], resp_paddr[l]);
      end
    end
  end
`endif

endmodule

`default_nettype wire
