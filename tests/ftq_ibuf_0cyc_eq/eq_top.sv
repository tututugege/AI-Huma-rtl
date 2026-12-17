`default_nettype none

// Production-RTL 0-cycle equivalence test for ftq_ibuf (Cut 1: ftq_pc 1-entry registered pd_head cache;
// Cut 2: split 8+8 half popcount/compaction empty-IBuf bypass, direct ftq_idx bypass, one-hot pop_oh head_tag).
// Compares production ftq_ibuf side-by-side against an independent canonical behavioral golden model for EQ_NVEC cycles.
module eq_top;
  import ttg_cfg_pkg::*;
  import ftq_ibuf_pkg::*;
  import front_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W;

`ifdef EQ_NVEC
  localparam int NVEC = `EQ_NVEC;
`else
  localparam int NVEC = 200000;
`endif

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n = 1'b0;

  // ---- DUT inputs ----
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_valid;
  logic [31:0]                    front2ftq_inst [BACKEND_FETCH_WIDTH];
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_page_fault_inst;
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_pf_inst_hi;
  logic [FTQ_IDX_WIDTH-1:0]       front2ftq_ftq_idx;
  fe_ftq_s0_t                     fe2ftq_s0;
  fe_ftq_s2_t                     fe2ftq_s2;
  fe_ftq_pd_t                     fe2ftq_pd;
  logic [DECODE_WIDTH-1:0]        idu_consume_fire;
  logic                           br_redirect_mispred;
  logic [FTQ_IDX_WIDTH-1:0]       br_redirect_ftq_idx;
  logic [FTQ_OFFSET_WIDTH-1:0]    br_redirect_ftq_offset;
  logic [XLEN_BITS-1:0]           br_redirect_pc;
  logic                           rob_bcast_flush;
  logic [COMMIT_WIDTH-1:0]        rob_commit_valid;
  logic [FTQ_IDX_WIDTH-1:0]       rob_commit_uop_ftq_idx [COMMIT_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]    rob_commit_uop_ftq_offset [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]        rob_commit_uop_ftq_is_last;
  logic [FTQ_IDX_WIDTH-1:0]       ftq_prf_pc_req_ftq_idx [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]    ftq_prf_pc_req_ftq_offset [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_IDX_WIDTH-1:0]       ftq_rob_pc_req_ftq_idx [FTQ_ROB_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]    ftq_rob_pc_req_ftq_offset [FTQ_ROB_PC_PORT_NUM];
  logic [FTQ_IDX_WIDTH-1:0]       ftq_dis_req_ftq_idx [DECODE_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]    ftq_dis_req_ftq_offset [DECODE_WIDTH];

  // ---- DUT outputs ----
  ftq_fe_view_t                   ftq2fe;
  logic [LSU_MDP_BITS-1:0]        ftq_dis_resp_mdp [DECODE_WIDTH];
  logic [31:0]                    ftq_dis_resp_pc [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]        ftq_dis_resp_is_rvc;
  logic [FTQ_IDX_WIDTH-1:0]       ftq_head_out;
  logic [FTB_BLK_ID_W-1:0]        out_rf_blk;
  logic [2:0]                     out_rf_type;
  logic                           ftq2front_ready;
  logic [BACKEND_FETCH_WIDTH-1:0] ftq2front_fire;
  logic [DECODE_WIDTH-1:0]        ibuf2idu_valid;
  ib_entry_t                      ibuf2idu_entry [DECODE_WIDTH];
  logic [XLEN_BITS-1:0]           ftq_prf_pc_resp_pc [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_pred_taken;
  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_is_rvc;
  logic [XLEN_BITS-1:0]           ftq_prf_pc_resp_next_pc [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]           ftq_rob_pc_resp_pc [FTQ_ROB_PC_PORT_NUM];
  logic [FTQ_ROB_PC_PORT_NUM-1:0] ftq_rob_pc_resp_is_rvc;
  logic [COMMIT_WIDTH-1:0]        ftq_commit_info_resp_valid;
  logic [XLEN_BITS-1:0]           ftq_commit_info_resp_pc [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]           ftq_commit_info_resp_next_pc [COMMIT_WIDTH];
  logic                           ftq_commit_info_resp_pred_taken [COMMIT_WIDTH];
  logic                           ftq_commit_info_resp_is_rvc [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]        ftq_commit_info_resp_alt_pred;
  logic [PCPN_W-1:0]              ftq_commit_info_resp_pcpn [COMMIT_WIDTH];
  logic [BLK_ID_W-1:0]            ftq_commit_info_resp_blk_id [COMMIT_WIDTH];

  ftq_ibuf dut (
    .clk, .rst_n,
    .front2ftq_valid, .front2ftq_inst, .front2ftq_page_fault_inst, .front2ftq_pf_inst_hi, .front2ftq_ftq_idx,
    .fe2ftq_s0, .fe2ftq_s2, .fe2ftq_pd, .ftq2fe,
    .idu_consume_fire,
    .br_redirect_mispred, .br_redirect_ftq_idx, .br_redirect_ftq_offset, .br_redirect_pc,
    .rob_bcast_flush,
    .rob_commit_valid, .rob_commit_uop_ftq_idx, .rob_commit_uop_ftq_offset, .rob_commit_uop_ftq_is_last,
    .ftq_prf_pc_req_ftq_idx, .ftq_prf_pc_req_ftq_offset,
    .ftq_rob_pc_req_ftq_idx, .ftq_rob_pc_req_ftq_offset,
    .ftq_dis_req_ftq_idx, .ftq_dis_req_ftq_offset,
    .ftq_dis_resp_mdp, .ftq_dis_resp_pc, .ftq_dis_resp_is_rvc,
    .ftq_head_out, .out_rf_blk, .out_rf_type,
    .ftq2front_ready, .ftq2front_fire,
    .ibuf2idu_valid, .ibuf2idu_entry,
    .ftq_prf_pc_resp_pc, .ftq_prf_pc_resp_pred_taken, .ftq_prf_pc_resp_is_rvc, .ftq_prf_pc_resp_next_pc,
    .ftq_rob_pc_resp_pc, .ftq_rob_pc_resp_is_rvc,
    .ftq_commit_info_resp_valid, .ftq_commit_info_resp_pc, .ftq_commit_info_resp_next_pc,
    .ftq_commit_info_resp_pred_taken, .ftq_commit_info_resp_is_rvc,
    .ftq_commit_info_resp_alt_pred, .ftq_commit_info_resp_pcpn, .ftq_commit_info_resp_blk_id
  );

  // ---- Independent canonical behavioral golden model (direct mem[pd_ptr] lookup + canonical ibuf) ----
  typedef struct packed {
    logic [XLEN_BITS-1:0]           pc0;
    logic                           carry;
    logic [BACKEND_FETCH_WIDTH-1:0] pred_taken;
    logic [BACKEND_FETCH_WIDTH-1:0] is_rvc;
    logic [XLEN_BITS-1:0]           next_pc;
  } ref_pc_ent_t;

  ref_pc_ent_t            ref_mem [FTQ_SIZE];
  logic [FTQ_SIZE-1:0]    ref_mem_valid;  // tracks entries written since start (for unreset mem_q X-init safety)
  logic [FTQ_IDX_WIDTH-1:0] ref_comm, ref_pd, ref_s2, ref_ifu, ref_bpu;
  logic [FTQ_SIZE-1:0]    ref_empty_blk;

  ib_entry_t              ref_ibuf [IDU_INST_BUFFER_SIZE];
  logic [IB_COUNT_W-1:0]  ref_head, ref_tail;
  logic                   ref_flush_prev;

  // Deterministic PRNG (xorshift64*)
  logic [63:0] rng = 64'h9e3779b97f4a7c15;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  // Golden combinational evaluation
  logic                           exp_ready;
  logic [BACKEND_FETCH_WIDTH-1:0] exp_fire;
  logic [DECODE_WIDTH-1:0]        exp_issue_valid;
  ib_entry_t                      exp_issue_entry [DECODE_WIDTH];
  int                             exp_incoming;
  int                             exp_pop_cnt;

  function automatic void eval_golden_comb();
    int cnt, free_s, last_l, rank;
    ib_entry_t pushed [BACKEND_FETCH_WIDTH];
    int pcnt;

    logic [IB_COUNT_W-1:0] cnt_w;
    cnt_w = ref_tail - ref_head;
    cnt = int'(cnt_w);
    free_s = IDU_INST_BUFFER_SIZE - cnt;

    exp_incoming = 0;
    last_l = -1;
    for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) begin
      if (front2ftq_valid[l]) begin
        exp_incoming++;
        last_l = l;
      end
    end

    exp_ready = !br_redirect_mispred && !ref_flush_prev && (exp_incoming <= free_s);
    exp_fire  = exp_ready ? front2ftq_valid : '0;

    pcnt = 0;
    for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) begin
      if (exp_fire[l]) begin
        pushed[pcnt].inst            = front2ftq_inst[l];
        pushed[pcnt].page_fault_inst = front2ftq_page_fault_inst[l];
        pushed[pcnt].pf_inst_hi      = front2ftq_pf_inst_hi[l];
        pushed[pcnt].ftq_idx         = front2ftq_ftq_idx;
        pushed[pcnt].ftq_offset      = FTQ_OFFSET_WIDTH'(l);
        pushed[pcnt].ftq_is_last     = (l == last_l);
        pcnt++;
      end
    end

    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (cnt == 0) begin
        exp_issue_valid[i] = (i < pcnt);
        exp_issue_entry[i] = (i < pcnt) ? pushed[i] : '0;
      end else begin
        exp_issue_valid[i] = (i < cnt);
        exp_issue_entry[i] = ref_ibuf[(int'(ref_head) + i) % IDU_INST_BUFFER_SIZE];
      end
    end

    // Leading-ones count of idu_consume_fire
    exp_pop_cnt = 0;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (idu_consume_fire[i] && (exp_pop_cnt == i)) exp_pop_cnt++;
    end
  endfunction

  function automatic void step_golden_seq();
    logic [FTQ_IDX_WIDTH-1:0] ifu_cnt, drop_n, s0_idx, rec_tail, bpu_after_s0, pd_d;
    logic [FTQ_IDX_WIDTH-1:0] last_cm_idx, comm_s1, cm_span, disc;
    logic last_cm_v, skip_eb;
    int last_l, pcnt;
    ib_entry_t pushed [BACKEND_FETCH_WIDTH];

    if (!rst_n) begin
      ref_comm       = '0;
      ref_pd         = '0;
      ref_s2         = '0;
      ref_ifu        = '0;
      ref_bpu        = '0;
      ref_empty_blk  = '0;
      ref_head       = '0;
      ref_tail       = '0;
      ref_flush_prev = 1'b0;
      return;
    end

    // Compute s0_idx before pointer updates
    ifu_cnt = ref_bpu - ref_ifu;
    drop_n  = (FTQ_IDX_WIDTH'(fe2ftq_s0.drop_tail_n) < ifu_cnt)
              ? FTQ_IDX_WIDTH'(fe2ftq_s0.drop_tail_n) : ifu_cnt;
    s0_idx  = ref_bpu - drop_n;

    // 1. ftq_pc memory writes (matches ftq_pc.sv)
    if (br_redirect_mispred && !rob_bcast_flush) begin
      ref_mem[br_redirect_ftq_idx].next_pc = br_redirect_pc;
    end else if (!rob_bcast_flush && !br_redirect_mispred) begin
      if (fe2ftq_s0.wr_en) begin
        ref_mem[s0_idx]       = '{pc0: fe2ftq_s0.addr, carry: 1'b0, pred_taken: '0, is_rvc: '0, next_pc: '0};
        ref_mem_valid[s0_idx] = 1'b1;
      end
      if (fe2ftq_s2.wr_en || fe2ftq_s2.sc_patch_en) begin
        logic [FTQ_IDX_WIDTH-1:0] s2_wi;
        s2_wi = fe2ftq_s2.sc_patch_en ? (ref_s2 - FTQ_IDX_WIDTH'(1)) : ref_s2;
        ref_mem[s2_wi].pred_taken = fe2ftq_s2.pred_dir;
        ref_mem[s2_wi].next_pc    = fe2ftq_s2.next_pc;
      end
      if (fe2ftq_pd.fire) begin
        ref_mem[ref_pd].pc0        = fe2ftq_pd.pc0;
        ref_mem[ref_pd].carry      = fe2ftq_pd.carry;
        ref_mem[ref_pd].pred_taken = fe2ftq_pd.pred_dir;
        ref_mem[ref_pd].is_rvc     = fe2ftq_pd.is_rvc;
        ref_mem[ref_pd].next_pc    = fe2ftq_pd.next_pc;
        ref_mem_valid[ref_pd]      = 1'b1;
      end
    end

    // 2. ftq_ptr update (matches ftq_ptr.sv)
    if (rob_bcast_flush) begin
      ref_comm = '0; ref_pd = '0; ref_s2 = '0; ref_ifu = '0; ref_bpu = '0;
      ref_empty_blk = '0;
    end else if (br_redirect_mispred) begin
      rec_tail = br_redirect_ftq_idx + FTQ_IDX_WIDTH'(1);
      disc = ref_bpu - rec_tail;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((FTQ_IDX_WIDTH'(i) - rec_tail) < disc) ref_empty_blk[i] = 1'b0;
      end
      ref_pd = rec_tail; ref_s2 = rec_tail; ref_ifu = rec_tail; ref_bpu = rec_tail;
    end else begin
      if (drop_n >= FTQ_IDX_WIDTH'(1)) ref_empty_blk[ref_bpu - FTQ_IDX_WIDTH'(1)] = 1'b0;
      if (drop_n >= FTQ_IDX_WIDTH'(2)) ref_empty_blk[ref_bpu - FTQ_IDX_WIDTH'(2)] = 1'b0;
      bpu_after_s0 = s0_idx + FTQ_IDX_WIDTH'(fe2ftq_s0.wr_en);
      ref_bpu = bpu_after_s0;
      if (fe2ftq_s0.wr_en) ref_empty_blk[s0_idx] = 1'b0;
      ref_ifu = ref_ifu + FTQ_IDX_WIDTH'(fe2ftq_s0.ifu_pop);
      ref_s2  = ref_s2  + FTQ_IDX_WIDTH'(fe2ftq_s2.wr_en);
      pd_d    = ref_pd  + FTQ_IDX_WIDTH'(fe2ftq_pd.fire);
      if (fe2ftq_pd.fire) begin
        ref_empty_blk[ref_pd] = fe2ftq_pd.empty_blk;
        if (fe2ftq_pd.flush) begin
          disc = bpu_after_s0 - pd_d;
          for (int i = 0; i < FTQ_SIZE; i++) begin
            if ((FTQ_IDX_WIDTH'(i) - pd_d) < disc) ref_empty_blk[i] = 1'b0;
          end
          ref_bpu = pd_d; ref_ifu = pd_d; ref_s2 = pd_d;
        end
      end
      ref_pd = pd_d;
      last_cm_v = 1'b0; last_cm_idx = ref_comm;
      for (int k = 0; k < COMMIT_WIDTH; k++) begin
        if (rob_commit_valid[k] && rob_commit_uop_ftq_is_last[k]) begin
          last_cm_v = 1'b1; last_cm_idx = rob_commit_uop_ftq_idx[k];
        end
      end
      comm_s1 = last_cm_v ? (last_cm_idx + FTQ_IDX_WIDTH'(1)) : ref_comm;
      cm_span = comm_s1 - ref_comm;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((FTQ_IDX_WIDTH'(i) - ref_comm) < cm_span) ref_empty_blk[i] = 1'b0;
      end
      skip_eb = (comm_s1 != ref_pd) && ref_empty_blk[comm_s1];
      if (skip_eb) ref_empty_blk[comm_s1] = 1'b0;
      ref_comm = comm_s1 + FTQ_IDX_WIDTH'(skip_eb);
    end

    // 3. ibuf update
    last_l = -1;
    for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) if (front2ftq_valid[l]) last_l = l;
    pcnt = 0;
    for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) begin
      if (exp_fire[l]) begin
        pushed[pcnt].inst            = front2ftq_inst[l];
        pushed[pcnt].page_fault_inst = front2ftq_page_fault_inst[l];
        pushed[pcnt].pf_inst_hi      = front2ftq_pf_inst_hi[l];
        pushed[pcnt].ftq_idx         = front2ftq_ftq_idx;
        pushed[pcnt].ftq_offset      = FTQ_OFFSET_WIDTH'(l);
        pushed[pcnt].ftq_is_last     = (l == last_l);
        pcnt++;
      end
    end
    for (int i = 0; i < pcnt; i++) begin
      ref_ibuf[(int'(ref_tail) + i) % IDU_INST_BUFFER_SIZE] = pushed[i];
    end
    if (rob_bcast_flush || br_redirect_mispred) begin
      ref_head = '0;
      ref_tail = '0;
    end else begin
      ref_head = ref_head + IB_COUNT_W'(exp_pop_cnt);
      ref_tail = ref_tail + IB_COUNT_W'(pcnt);
    end
    ref_flush_prev = rob_bcast_flush;
  endfunction

  task automatic clear_inputs();
    front2ftq_valid = '0;
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) front2ftq_inst[i] = 32'h0000_0013;
    front2ftq_page_fault_inst = '0;
    front2ftq_pf_inst_hi = '0;
    front2ftq_ftq_idx = '0;
    fe2ftq_s0 = '0;
    fe2ftq_s2 = '0;
    fe2ftq_pd = '0;
    idu_consume_fire = '0;
    br_redirect_mispred = 1'b0;
    br_redirect_ftq_idx = '0;
    br_redirect_ftq_offset = '0;
    br_redirect_pc = '0;
    rob_bcast_flush = 1'b0;
    rob_commit_valid = '0;
    rob_commit_uop_ftq_is_last = '0;
    for (int i = 0; i < COMMIT_WIDTH; i++) begin
      rob_commit_uop_ftq_idx[i] = '0;
      rob_commit_uop_ftq_offset[i] = '0;
    end
    for (int i = 0; i < FTQ_PRF_PC_PORT_NUM; i++) begin
      ftq_prf_pc_req_ftq_idx[i] = '0;
      ftq_prf_pc_req_ftq_offset[i] = '0;
    end
    for (int i = 0; i < FTQ_ROB_PC_PORT_NUM; i++) begin
      ftq_rob_pc_req_ftq_idx[i] = '0;
      ftq_rob_pc_req_ftq_offset[i] = '0;
    end
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      ftq_dis_req_ftq_idx[i] = '0;
      ftq_dis_req_ftq_offset[i] = '0;
    end
  endtask

  int cyc_cnt = 0;
  int empty_bp_hits = 0;
  int s0_pd_hits = 0;
  int s2_pd_hits = 0;
  int s2_pdp1_hits = 0;
  int s0_pdp1_hits = 0;
  int rec_hits = 0;
  int flush_hits = 0;

  initial begin
    logic [63:0] r0, r1, r2;
    logic [FTQ_IDX_WIDTH-1:0] total_c, ifu_c, s2_c, pd_c, comm_c, s0_i;
    logic do_flush, do_mispred, do_s0, do_s2, do_pd, do_pd_flush;
    logic [1:0] drop_n;
    int ib_cnt, max_pop, pop_n;

    clear_inputs();
    ref_mem_valid = '0;
    for (int i = 0; i < FTQ_SIZE; i++) ref_mem[i] = '0;
    for (int i = 0; i < IDU_INST_BUFFER_SIZE; i++) ref_ibuf[i] = '0;
    ref_comm = '0; ref_pd = '0; ref_s2 = '0; ref_ifu = '0; ref_bpu = '0;
    ref_empty_blk = '0; ref_head = '0; ref_tail = '0; ref_flush_prev = 1'b0;

    // Hold reset for 4 cycles
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // Warm-fill all 64 FTQ slots once via S0 so mem_q has defined values everywhere (even after flush/recover to any slot)
    for (int w = 0; w < FTQ_SIZE - 1; w++) begin
      clear_inputs();
      r0 = next_rng();
      fe2ftq_s0.wr_en = 1'b1;
      fe2ftq_s0.addr  = {r0[63:2], 2'b00};
      fe2ftq_s2.wr_en = (w > 0);
      fe2ftq_s2.pred_dir = r0[15:0];
      fe2ftq_s2.next_pc  = {r0[63:16], 16'h0040};
      fe2ftq_pd.fire  = (w > 1);
      fe2ftq_pd.pc0   = {r0[63:2], 2'b00};
      fe2ftq_pd.pred_dir = r0[31:16];
      fe2ftq_pd.next_pc  = {r0[63:16], 16'h0080};
      eval_golden_comb();
      @(posedge clk);
      #1;
      step_golden_seq();
    end
    // Global flush back to 0 to start randomized stress cleanly
    clear_inputs();
    rob_bcast_flush = 1'b1;
    eval_golden_comb();
    @(posedge clk);
    #1;
    step_golden_seq();

    // Main randomized + corner-case stress loop
    for (int c = 0; c < NVEC; c++) begin
      cyc_cnt = c;
      clear_inputs();
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();

      // Occasional mid-run reset (0.1%)
      if ((r0[15:0] == 16'h0001) && (c > 100)) begin
        rst_n = 1'b0;
        eval_golden_comb();
        @(posedge clk);
        #1;
        step_golden_seq();
        @(negedge clk);
        rst_n = 1'b1;
        continue;
      end

      total_c = ref_bpu - ref_comm;
      ifu_c   = ref_bpu - ref_ifu;
      s2_c    = ref_bpu - ref_s2;
      pd_c    = ref_s2  - ref_pd;
      comm_c  = ref_pd  - ref_comm;

      do_flush   = (r0[7:0] < 8'd4);                  // ~1.5% global flush
      do_mispred = !do_flush && (r0[15:8] < 8'd10) && (comm_c > FTQ_IDX_WIDTH'(0));  // ~4% mispred
      rob_bcast_flush     = do_flush;
      br_redirect_mispred = do_mispred;
      if (do_mispred) begin
        // Pick a valid uncommitted FTQ entry in [ref_comm .. ref_pd-1]
        br_redirect_ftq_idx    = ref_comm + FTQ_IDX_WIDTH'(int'(r1[5:0]) % int'(comm_c));
        br_redirect_ftq_offset = r1[9:6];
        br_redirect_pc         = {r2[63:1], 1'b0};
        rec_hits++;
      end
      if (do_flush) flush_hits++;

      if (!do_flush && !do_mispred) begin
        // S0 drop_tail (0..2, never drops past s2_ptr or ifu_ptr)
        drop_n = (r0[17:16] == 2'd3 && ifu_c >= FTQ_IDX_WIDTH'(2) && s2_c >= FTQ_IDX_WIDTH'(2)) ? 2'd2 :
                 (r0[17:16] == 2'd2 && ifu_c >= FTQ_IDX_WIDTH'(1) && s2_c >= FTQ_IDX_WIDTH'(1)) ? 2'd1 : 2'd0;
        fe2ftq_s0.drop_tail_n = drop_n;
        s0_i = ref_bpu - FTQ_IDX_WIDTH'(drop_n);

        // S0 write: allowed if total_c < FTQ_SIZE - 1 (and not colliding with s2 or pd)
        do_s0 = (r0[18]) && (total_c < FTQ_IDX_WIDTH'(FTQ_SIZE - 2)) && (ifu_c < FTQ_IDX_WIDTH'(14));
        // S2 write: allowed if s2_c > drop_n
        // S2 write or mutually-exclusive S3 in-place sc_patch_en at ref_s2 - 1
        do_s2 = (r0[19]) && (s2_c > FTQ_IDX_WIDTH'(drop_n));
        // PD fire: allowed if pd_c > 0
        do_pd = (r0[20]) && (pd_c > FTQ_IDX_WIDTH'(0));
        do_pd_flush = do_pd && (r0[23:21] == 3'd0);

        // Enforce ftq_pc mutual exclusion assertions
        if (do_s0 && do_s2 && (s0_i == ref_s2)) do_s2 = 1'b0;
        if (do_s0 && do_pd && (s0_i == ref_pd)) do_pd = 1'b0;
        if (do_s2 && do_pd && (ref_s2 == ref_pd)) do_pd = 1'b0;

        // Exercise S3 in-place sc_patch_en (mutually exclusive with s2_wr_en, s0 at s2-1, pd at s2-1)
        begin
          logic [FTQ_IDX_WIDTH-1:0] sc_i;
          logic do_sc;
          sc_i = ref_s2 - FTQ_IDX_WIDTH'(1);
          do_sc = (!do_s2) && r0[26] && (pd_c > FTQ_IDX_WIDTH'(0)) &&
                  !(do_s0 && (s0_i == sc_i)) && !(do_pd && (ref_pd == sc_i));
          fe2ftq_s2.sc_patch_en = do_sc;
        end

        fe2ftq_s0.wr_en   = do_s0;
        fe2ftq_s0.addr    = {r1[63:2], 2'b00};
        fe2ftq_s0.ifu_pop = (r0[24]) && (ifu_c > FTQ_IDX_WIDTH'(drop_n));

        fe2ftq_s2.wr_en    = do_s2;
        fe2ftq_s2.pred_dir = r1[15:0];
        fe2ftq_s2.next_pc  = {r2[63:1], 1'b0};
        fe2ftq_s2.blk_id   = r1[25:16];

        fe2ftq_pd.fire      = do_pd;
        fe2ftq_pd.flush     = do_pd_flush;
        fe2ftq_pd.empty_blk = 1'b0;  // keep simple so two consecutive empty_blks cannot occur
        fe2ftq_pd.carry     = r1[26];
        fe2ftq_pd.pc0       = {r2[63:2], 2'b00};
        fe2ftq_pd.pred_dir  = r2[15:0];
        fe2ftq_pd.is_rvc    = r2[31:16];
        fe2ftq_pd.next_pc   = {r1[63:1], 1'b0};

        // Track key pd_head forwarding corners
        if (do_s0 && !do_pd && (s0_i == ref_pd)) s0_pd_hits++;
        if (do_s2 && !do_pd && (ref_s2 == ref_pd)) s2_pd_hits++;
        if (do_s0 && do_pd && (s0_i == (ref_pd + FTQ_IDX_WIDTH'(1)))) s0_pdp1_hits++;
        if (do_s2 && do_pd && (ref_s2 == (ref_pd + FTQ_IDX_WIDTH'(1)))) s2_pdp1_hits++;

        // Occasional commit advancing comm_ptr by 1 when comm_c > 1
        if (r0[25] && (comm_c > FTQ_IDX_WIDTH'(1))) begin
          rob_commit_valid[0]          = 1'b1;
          rob_commit_uop_ftq_is_last[0] = 1'b1;
          rob_commit_uop_ftq_idx[0]    = ref_comm;
        end
      end

      // ---- IBuf stimulus: exercise all valid-bit patterns (lo-only, hi-only, straddle, full, empty, sparse) ----
      case (r0[31:28])
        4'd0:    front2ftq_valid = 16'h0000;
        4'd1:    front2ftq_valid = 16'hFFFF;
        4'd2:    front2ftq_valid = {8'h00, r1[7:0]};
        4'd3:    front2ftq_valid = {r1[15:8], 8'h00};
        4'd4:    front2ftq_valid = 16'h0001 << r1[3:0];
        4'd5:    front2ftq_valid = 16'h00FF;
        4'd6:    front2ftq_valid = 16'hFF00;
        default: front2ftq_valid = r1[15:0];
      endcase
      front2ftq_ftq_idx         = r2[5:0];
      front2ftq_page_fault_inst = r2[21:6];
      front2ftq_pf_inst_hi      = r2[37:22];
      for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) begin
        front2ftq_inst[l] = {r1[15:0], 8'(c[7:0]), 4'(l[3:0]), r2[3:0]};
      end

      // Compute expected issue_valid first so idu_consume_fire only consumes valid entries (plus non-monotonic bits above!)
      begin
        logic [IB_COUNT_W-1:0] ib_cnt_w;
        ib_cnt_w = ref_tail - ref_head;
        ib_cnt = int'(ib_cnt_w);
      end
      eval_golden_comb();
      if ((ib_cnt == 0) && (exp_issue_valid != '0)) empty_bp_hits++;

      // Count available valid issue slots
      max_pop = 0;
      for (int i = 0; i < DECODE_WIDTH; i++) if (exp_issue_valid[i]) max_pop++;
      if (max_pop > 0 && !do_flush && !do_mispred) begin
        pop_n = int'(r0[35:32]) % (max_pop + 1);
        for (int i = 0; i < DECODE_WIDTH; i++) begin
          if (i < pop_n) idu_consume_fire[i] = 1'b1;
          else if (i == pop_n) idu_consume_fire[i] = 1'b0;
          else idu_consume_fire[i] = r0[40 + (i % 8)];  // non-monotonic noise above first 0 (tests leading-ones pop_oh!)
        end
      end else begin
        // Also test non-monotonic vector with bit 0 == 0 (pop_cnt must be 0!)
        idu_consume_fire = {r0[46:40], 1'b0};
      end

      // Re-evaluate golden comb with final idu_consume_fire
      eval_golden_comb();
      #1;  // settle combinational logic

      // ---- CHECK 1: pd_head cache outputs == canonical ref_mem[ref_pd] ----
      if (ftq2fe.pd_idx !== ref_pd) begin
        $display("FAIL cyc=%0d pd_idx dut=%0d ref=%0d", c, ftq2fe.pd_idx, ref_pd);
        $fatal(1);
      end
      if (ref_mem_valid[ref_pd]) begin
        if (ftq2fe.pd_base_pc !== ref_mem[ref_pd].pc0) begin
          $display("FAIL cyc=%0d pd_base_pc dut=%016x ref=%016x (pd=%0d)",
                   c, ftq2fe.pd_base_pc, ref_mem[ref_pd].pc0, ref_pd);
          $fatal(1);
        end
        if (ftq2fe.pd_pred_dir !== ref_mem[ref_pd].pred_taken) begin
          $display("FAIL cyc=%0d pd_pred_dir dut=%04x ref=%04x (pd=%0d)",
                   c, ftq2fe.pd_pred_dir, ref_mem[ref_pd].pred_taken, ref_pd);
          $fatal(1);
        end
        if (ftq2fe.pd_next_pc !== ref_mem[ref_pd].next_pc) begin
          $display("FAIL cyc=%0d pd_next_pc dut=%016x ref=%016x (pd=%0d)",
                   c, ftq2fe.pd_next_pc, ref_mem[ref_pd].next_pc, ref_pd);
          $fatal(1);
        end
      end

      // ---- CHECK 2: ftq_ibuf_ctrl handshake & ibuf issue outputs ----
      if (ftq2front_ready !== exp_ready) begin
        $display("FAIL cyc=%0d ready dut=%0b ref=%0b (ib_cnt=%0d inc=%0d)",
                 c, ftq2front_ready, exp_ready, ib_cnt, exp_incoming);
        $fatal(1);
      end
      if (ftq2front_fire !== exp_fire) begin
        $display("FAIL cyc=%0d fire dut=%04x ref=%04x", c, ftq2front_fire, exp_fire);
        $fatal(1);
      end
      if (ibuf2idu_valid !== exp_issue_valid) begin
        $display("FAIL cyc=%0d issue_valid dut=%02x ref=%02x (ib_cnt=%0d fv=%04x rdy=%0b)",
                 c, ibuf2idu_valid, exp_issue_valid, ib_cnt, front2ftq_valid, exp_ready);
        $fatal(1);
      end
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        if (exp_issue_valid[i]) begin
          if (ibuf2idu_entry[i] !== exp_issue_entry[i]) begin
            $display("FAIL cyc=%0d issue_entry[%0d] ib_cnt=%0d fv=%04x", c, i, ib_cnt, front2ftq_valid);
            $display("  DUT: inst=%08x pf=%0b/%0b ftq=%0d off=%0d last=%0b",
                     ibuf2idu_entry[i].inst, ibuf2idu_entry[i].page_fault_inst, ibuf2idu_entry[i].pf_inst_hi,
                     ibuf2idu_entry[i].ftq_idx, ibuf2idu_entry[i].ftq_offset, ibuf2idu_entry[i].ftq_is_last);
            $display("  REF: inst=%08x pf=%0b/%0b ftq=%0d off=%0d last=%0b",
                     exp_issue_entry[i].inst, exp_issue_entry[i].page_fault_inst, exp_issue_entry[i].pf_inst_hi,
                     exp_issue_entry[i].ftq_idx, exp_issue_entry[i].ftq_offset, exp_issue_entry[i].ftq_is_last);
            $fatal(1);
          end
        end
      end

      // Clock edge
      @(posedge clk);
      #1;
      step_golden_seq();
    end

    $display("PASS ftq_ibuf_0cyc_eq: %0d cycles (empty_bp=%0d s0_pd=%0d s2_pd=%0d s0_pdp1=%0d s2_pdp1=%0d rec=%0d flush=%0d)",
             NVEC, empty_bp_hits, s0_pd_hits, s2_pd_hits, s0_pdp1_hits, s2_pdp1_hits, rec_hits, flush_hits);
    if (empty_bp_hits < 100 || s0_pd_hits < 10 || s2_pd_hits < 10 || s2_pdp1_hits < 10 || rec_hits < 10 || flush_hits < 10) begin
      $display("FAIL: insufficient corner coverage!");
      $fatal(1);
    end
    $finish;
  end

endmodule
`default_nettype wire
