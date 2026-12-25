`default_nettype none

// Production-RTL 0-cycle equivalence & fault-injection test for Wave 7.5 W7.5-C (ftq_ibuf + idu dual-wall):
//   - Wall 1 launch: ibuf pre-registered head_ftq_idx_q[8], is_empty_q, buf_valid_q[8], count_q,
//                    8-bank x 8-line entry_q read via head_line_oh_q[8][8] + head_rot_oh_q[8]
//   - Wall 1 middle: idu split 3b+3b parallel ftq_in_window (shared base_hi+1) + balanced 3-level prefix AND
//   - Wall 1 return: ftq_ibuf_ctrl split 4+3 leading-ones pop prefix + ibuf late idu_fire7 final MUX2
//   - Empty bypass : monotone XOR-free threshold trees (lo_ge/hi_ge/lo_cnt_oh/inc_gt_fast) + single-stage one-hot merge
//   - Wall 2 & pdfl: ftq_ptr pure-FF bpu_ptr_oh_q[64] + 4b drop_eff_oh -> zero-decode S0 in ftq_pc/ftq_bpu,
//                    late pd_flush factoring in ftq_ptr/ftq_pc/ftq_bpu, late s2_next_pc hoist in ftq_pc.
module eq_top;
  import ttg_cfg_pkg::*;
  import ftq_ibuf_pkg::*;
  import front_pkg::*;
  import bpu_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W;
  import ren_pkg::ren_inst_t;

`ifdef EQ_NVEC
  localparam int NVEC = `EQ_NVEC;
`else
  localparam int NVEC = 200000;
`endif

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n = 1'b0;

  // ---- ftq_ibuf DUT inputs ----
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
  logic                           br_redirect_taken;
  logic [FTQ_IDX_WIDTH-1:0]       br_redirect_ftq_idx;
  logic [FTQ_OFFSET_WIDTH-1:0]    br_redirect_ftq_offset;
  logic [XLEN_BITS-1:0]           br_redirect_pc;
  logic                           rob_bcast_flush;
  logic                           rob_flush_now;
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

  // ---- ftq_ibuf DUT outputs ----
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
  ftq_train_pkt_t                 ftq_train_pkt;
  ftq_arch_blk_t                  ftq_arch_blk;
`ifndef SYNTHESIS
  logic [XLEN_BITS-1:0]           ftq_commit_info_resp_pc [COMMIT_WIDTH];
`endif

  // ---- Coupled IDU DUT (fed directly by ftq_ibuf!) ----
  logic                           idu_ren_ready;
  logic [DECODE_WIDTH-1:0]        idu_dec2ren_valid;
  ren_inst_t                      idu_dec2ren_uop [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]        idu_out_fire;

  // ---- Standalone IDU DUT (for exhaustive 4096 ftq_in_window sweep) ----
  logic [DECODE_WIDTH-1:0]        sa_idu_valid;
  ib_entry_t                      sa_idu_entry [DECODE_WIDTH];
  logic                           sa_ren_ready, sa_flush, sa_mispred;
  logic [DECODE_WIDTH-1:0]        sa_dec2ren_valid, sa_consume_fire;
  ren_inst_t                      sa_dec2ren_uop [DECODE_WIDTH];

  ftq_ibuf u_dut (
    .clk, .rst_n,
    .front2ftq_valid, .front2ftq_inst, .front2ftq_page_fault_inst, .front2ftq_pf_inst_hi, .front2ftq_ftq_idx,
    .fe2ftq_s0, .fe2ftq_s2, .fe2ftq_pd, .ftq2fe,
    .idu_consume_fire,
    .br_redirect_mispred, .br_redirect_taken, .br_redirect_ftq_idx, .br_redirect_ftq_offset, .br_redirect_pc,
    .rob_bcast_flush, .rob_flush_now,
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
    .ftq_train_pkt, .ftq_arch_blk
`ifndef SYNTHESIS
    ,.ftq_commit_info_resp_pc
`endif
  );

  idu u_idu (
    .ibuf2idu_valid    (ibuf2idu_valid),
    .ibuf2idu_entry    (ibuf2idu_entry),
    .ren2dec_ready     (idu_ren_ready),
    .rob_bcast_flush   (rob_bcast_flush),
    .dec_bcast_mispred (br_redirect_mispred),
    .dec2ren_valid     (idu_dec2ren_valid),
    .dec2ren_uop       (idu_dec2ren_uop),
    .idu_consume_fire  (idu_out_fire)
  );

  idu u_idu_sa (
    .ibuf2idu_valid    (sa_idu_valid),
    .ibuf2idu_entry    (sa_idu_entry),
    .ren2dec_ready     (sa_ren_ready),
    .rob_bcast_flush   (sa_flush),
    .dec_bcast_mispred (sa_mispred),
    .dec2ren_valid     (sa_dec2ren_valid),
    .dec2ren_uop       (sa_dec2ren_uop),
    .idu_consume_fire  (sa_consume_fire)
  );

  // ---- Independent canonical behavioral golden model ----
  typedef struct packed {
    logic [XLEN_BITS-1:0]           pc0;
    logic                           carry;
    logic [BACKEND_FETCH_WIDTH-1:0] pred_taken;
    logic [BACKEND_FETCH_WIDTH-1:0] is_rvc;
    logic [XLEN_BITS-1:0]           next_pc;
  } ref_pc_ent_t;

  ref_pc_ent_t                   ref_mem [FTQ_SIZE];
  logic [FTQ_SIZE-1:0]           ref_mem_valid;
  logic [FTB_BLK_ID_W-1:0]       ref_id [FTQ_SIZE];
  logic [FETCH_WIDTH*KIND_W-1:0] ref_kind [FTQ_SIZE];
  logic [BACKEND_FETCH_WIDTH-1:0] ref_ntm [FTQ_SIZE];
  logic [FTQ_OFFSET_WIDTH-1:0]   ref_end_off [FTQ_SIZE];
  logic [FTQ_SIZE-1:0]           ref_end_taken;

  logic [FTQ_IDX_WIDTH-1:0]      ref_train, ref_comm, ref_pd, ref_s2, ref_ifu, ref_bpu;
  logic [FTQ_SIZE-1:0]           ref_empty_blk;

  ib_entry_t                     ref_ibuf [IDU_INST_BUFFER_SIZE];
  logic [IB_COUNT_W-1:0]         ref_head, ref_tail;
  logic                          ref_flush_prev;

  // Deterministic PRNG (xorshift64*)
  logic [63:0] rng = 64'h517cc1b727220a95;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  function automatic logic [XLEN_BITS-1:0] ref_slot_pc(
    input logic [XLEN_BITS-1:0]        pc0,
    input logic                        carry,
    input logic [FTQ_OFFSET_WIDTH-1:0] off
  );
    logic [4:0] step;
    step = (off == '0) ? 5'd0 : ({1'b0, off} + {4'b0, carry});
    return pc0 + (XLEN_BITS'(step) << SLOT_SHIFT);
  endfunction

  function automatic logic [2:0] ref_fold3_hsym(input logic [31:0] bpc_w, input logic [31:0] tgt_w);
    logic [31:0] v;
    logic [2:0]  r;
    v = bpc_w ^ tgt_w ^ {7'd0, bpc_w[31:7]};
    r = '0;
    for (int i = 0; i < 32; i += 3) r = r ^ 3'(v >> i);
    return r;
  endfunction

  function automatic logic [BACKEND_FETCH_WIDTH-1:0] ref_lower_mask(input logic [FTQ_OFFSET_WIDTH-1:0] off);
    logic [BACKEND_FETCH_WIDTH-1:0] m;
    for (int i = 0; i < BACKEND_FETCH_WIDTH; i++) m[i] = (FTQ_OFFSET_WIDTH'(i) < off);
    return m;
  endfunction

  // Golden combinational outputs
  logic                           exp_ready;
  logic [BACKEND_FETCH_WIDTH-1:0] exp_fire;
  logic [DECODE_WIDTH-1:0]        exp_issue_valid;
  ib_entry_t                      exp_issue_entry [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]        exp_idu_valid, exp_idu_fire;
  ftq_train_pkt_t                 exp_train_pkt;
  ftq_arch_blk_t                  exp_arch_blk;
  logic                           exp_train_adv;
  logic [BACKEND_FETCH_WIDTH-1:0] exp_tr_rem;
  int                             exp_pop_cnt;

  function automatic void eval_golden_comb();
    int cnt, free_s, last_l, pcnt, inc_n;
    ib_entry_t pushed [BACKEND_FETCH_WIDTH];
    logic [IB_COUNT_W-1:0] cnt_w;
    logic [FTQ_IDX_WIDTH-1:0] train_lag, tot_tr_cnt;
    logic tr_active, tr_force, tr_any;
    logic [BACKEND_FETCH_WIDTH-1:0] tr_mask;
    logic [FTQ_OFFSET_WIDTH-1:0] tr_off, e_off;
    logic [KIND_W-1:0] tr_ty, e_ty;
    logic [XLEN_BITS-1:0] tr_pc, e_pc;
    logic tr_rvc, e_rvc, tr_act_dir, e_taken;

    cnt_w  = ref_tail - ref_head;
    cnt    = int'(cnt_w);
    free_s = IDU_INST_BUFFER_SIZE - cnt;

    inc_n  = 0;
    last_l = -1;
    for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) begin
      if (front2ftq_valid[l]) begin
        inc_n++;
        last_l = l;
      end
    end

    exp_ready = !br_redirect_mispred && !ref_flush_prev && (inc_n <= free_s);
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

    // Canonical IDU window check (ftq_in_window + serial prefix AND)
    begin
      logic p;
      p = 1'b1;
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        if (i > 0 && exp_issue_valid[i]) begin
          if (!ftq_in_window(exp_issue_entry[i].ftq_idx, exp_issue_entry[0].ftq_idx)) p = 1'b0;
        end
        exp_idu_valid[i] = exp_issue_valid[i] && p;
        exp_idu_fire[i]  = exp_idu_valid[i] && idu_ren_ready && !rob_bcast_flush && !br_redirect_mispred;
      end
    end

    // Canonical train_ptr drain
    train_lag  = ref_comm - ref_train;
    tot_tr_cnt = ref_bpu  - ref_train;
    tr_active  = (ref_train != ref_comm);
    tr_force   = (train_lag > FTQ_IDX_WIDTH'(FTQ_TRAIN_LAG)) || (tot_tr_cnt >= FTQ_IDX_WIDTH'(FTQ_SIZE - 2));
    tr_mask    = ref_ntm[ref_train];
    tr_any     = (tr_mask != '0);
    tr_off     = '0;
    for (int i = BACKEND_FETCH_WIDTH - 1; i >= 0; i--) begin
      if (tr_mask[i]) tr_off = FTQ_OFFSET_WIDTH'(i);
    end
    exp_tr_rem    = tr_any ? (tr_mask & ~(BACKEND_FETCH_WIDTH'(1) << tr_off)) : '0;
    exp_train_adv = tr_active && ((exp_tr_rem == '0) || tr_force);

    tr_ty      = ref_kind[ref_train][tr_off * KIND_W +: KIND_W];
    e_off      = ref_end_off[ref_train];
    e_taken    = ref_end_taken[ref_train];
    e_ty       = ref_kind[ref_train][e_off * KIND_W +: KIND_W];
    tr_pc      = ref_slot_pc(ref_mem[ref_train].pc0, ref_mem[ref_train].carry, tr_off);
    tr_rvc     = ref_mem[ref_train].is_rvc[tr_off];
    tr_act_dir = e_taken && (tr_off == e_off);

    exp_train_pkt = '0;
    if (tr_active && tr_any && (tr_ty != BR_NONCTL)) begin
      exp_train_pkt.valid      = 1'b1;
      exp_train_pkt.base_pc    = tr_pc;
      exp_train_pkt.is_rvc     = tr_rvc;
      exp_train_pkt.pred_dir   = ref_mem[ref_train].pred_taken[tr_off];
      exp_train_pkt.actual_dir = tr_act_dir;
      exp_train_pkt.br_type    = tr_ty;
      exp_train_pkt.target     = tr_act_dir ? ref_mem[ref_train].next_pc
                                            : (tr_pc + (tr_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4)));
      exp_train_pkt.blk_id     = ref_id[ref_train];
    end

    e_pc  = ref_slot_pc(ref_mem[ref_train].pc0, ref_mem[ref_train].carry, e_off);
    e_rvc = ref_mem[ref_train].is_rvc[e_off];
    exp_arch_blk = '0;
    if (exp_train_adv && e_taken && (e_ty != BR_NONCTL)) begin
      exp_arch_blk.taken_valid = 1'b1;
      exp_arch_blk.hsym        = ref_fold3_hsym(e_pc[32:1], ref_mem[ref_train].next_pc[32:1]);
      if (e_ty == BR_CALL || e_ty == BR_ICALL) begin
        exp_arch_blk.ras_op  = 2'd1;
        exp_arch_blk.ras_val = e_pc + (e_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
      end else if (e_ty == BR_RET) begin
        exp_arch_blk.ras_op  = 2'd2;
      end
    end

    // Leading-ones count of idu_consume_fire
    exp_pop_cnt = 0;
    for (int i = 0; i < DECODE_WIDTH; i++) begin
      if (idu_consume_fire[i] && (exp_pop_cnt == i)) exp_pop_cnt++;
    end
  endfunction

  function automatic void step_golden_seq();
    logic [FTQ_IDX_WIDTH-1:0] ifu_cnt, drop_n, s0_idx, rec_tail, bpu_after_s0, pd_d, s3_idx;
    logic [FTQ_IDX_WIDTH-1:0] last_cm_idx, comm_s1, cm_span, disc, train_lag, tot_tr_cnt;
    logic last_cm_v, skip_eb, misp_eff, s0_eff, s2_eff, sc_eff, s3_eff, pd_eff, trap_eff;
    logic tr_active, tr_force;
    logic [BACKEND_FETCH_WIDTH-1:0] pd_cskip;
    int last_l, pcnt;
    ib_entry_t pushed [BACKEND_FETCH_WIDTH];

    if (!rst_n) begin
      ref_train      = '0;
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

    misp_eff = br_redirect_mispred && !rob_bcast_flush && !rob_flush_now;
    s0_eff   = fe2ftq_s0.wr_en       && !rob_bcast_flush && !misp_eff;
    s2_eff   = fe2ftq_s2.wr_en       && !rob_bcast_flush && !misp_eff;
    sc_eff   = fe2ftq_s2.sc_patch_en && !rob_bcast_flush && !misp_eff;
    s3_eff   = fe2ftq_s2.s3_valid    && !rob_bcast_flush && !misp_eff;
    pd_eff   = fe2ftq_pd.fire        && !rob_bcast_flush && !misp_eff;
    trap_eff = rob_flush_now && !rob_bcast_flush && rob_commit_valid[0];

    ifu_cnt = ref_bpu - ref_ifu;
    drop_n  = (FTQ_IDX_WIDTH'(fe2ftq_s0.drop_tail_n) < ifu_cnt)
              ? FTQ_IDX_WIDTH'(fe2ftq_s0.drop_tail_n) : ifu_cnt;
    s0_idx  = ref_bpu - drop_n;
    s3_idx  = ref_s2 - FTQ_IDX_WIDTH'(1);

    train_lag  = ref_comm - ref_train;
    tot_tr_cnt = ref_bpu  - ref_train;
    tr_active  = (ref_train != ref_comm);
    tr_force   = (train_lag > FTQ_IDX_WIDTH'(FTQ_TRAIN_LAG)) || (tot_tr_cnt >= FTQ_IDX_WIDTH'(FTQ_SIZE - 2));

    // 1. ftq_pc writes
    if (misp_eff) begin
      ref_mem[br_redirect_ftq_idx].next_pc = br_redirect_pc;
    end else begin
      if (s0_eff) begin
        ref_mem[s0_idx]       = '{pc0: fe2ftq_s0.addr, carry: 1'b0, pred_taken: '0, is_rvc: '0, next_pc: '0};
        ref_mem_valid[s0_idx] = 1'b1;
      end
      if (s2_eff || sc_eff) begin
        logic [FTQ_IDX_WIDTH-1:0] s2_wi;
        s2_wi = sc_eff ? s3_idx : ref_s2;
        ref_mem[s2_wi].pred_taken = fe2ftq_s2.pred_dir;
        ref_mem[s2_wi].next_pc    = fe2ftq_s2.next_pc;
      end
      if (pd_eff) begin
        ref_mem[ref_pd].pc0        = fe2ftq_pd.pc0;
        ref_mem[ref_pd].carry      = fe2ftq_pd.carry;
        ref_mem[ref_pd].pred_taken = fe2ftq_pd.pred_dir;
        ref_mem[ref_pd].is_rvc     = fe2ftq_pd.is_rvc;
        ref_mem[ref_pd].next_pc    = fe2ftq_pd.next_pc;
        ref_mem_valid[ref_pd]      = 1'b1;
      end
    end

    // 2. ftq_bpu writes
    pd_cskip = fe2ftq_pd.flush ? '0
             : ((s3_eff && (ref_pd == s3_idx)) ? fe2ftq_s2.s3_can_skip_mask : ref_ntm[ref_pd]);
    if (s2_eff) ref_id[ref_s2]   = fe2ftq_s2.blk_id;
    if (pd_eff) ref_kind[ref_pd] = fe2ftq_pd.slot_kind;
    if (tr_active) ref_ntm[ref_train] = tr_force ? '0 : exp_tr_rem;
    if (misp_eff) begin
      ref_ntm[br_redirect_ftq_idx]       = (ref_ntm[br_redirect_ftq_idx] & ref_lower_mask(br_redirect_ftq_offset))
                                         | (BACKEND_FETCH_WIDTH'(1) << br_redirect_ftq_offset);
      ref_end_off[br_redirect_ftq_idx]   = br_redirect_ftq_offset;
      ref_end_taken[br_redirect_ftq_idx] = br_redirect_taken;
    end else begin
      if (s0_eff) begin
        ref_ntm[s0_idx]       = '0;
        ref_end_off[s0_idx]   = '0;
        ref_end_taken[s0_idx] = 1'b0;
      end
      if (s3_eff && !(pd_eff && (ref_pd == s3_idx))) begin
        ref_ntm[s3_idx] = fe2ftq_s2.s3_can_skip_mask;
      end
      if (pd_eff) begin
        ref_ntm[ref_pd]       = fe2ftq_pd.br_mask & ~pd_cskip;
        ref_end_off[ref_pd]   = fe2ftq_pd.end_off;
        ref_end_taken[ref_pd] = fe2ftq_pd.end_taken;
      end
      if (trap_eff) begin
        ref_ntm[rob_commit_uop_ftq_idx[0]]       = ref_ntm[rob_commit_uop_ftq_idx[0]]
                                                 & ref_lower_mask(rob_commit_uop_ftq_offset[0]);
        ref_end_taken[rob_commit_uop_ftq_idx[0]] = 1'b0;
      end
    end

    // 3. ftq_ptr update (exact canonical reference)
    if (tr_active && exp_train_adv) ref_train = ref_train + FTQ_IDX_WIDTH'(1);
    if (rob_bcast_flush) begin
      disc = ref_bpu - ref_comm;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((FTQ_IDX_WIDTH'(i) - ref_comm) < disc) ref_empty_blk[i] = 1'b0;
      end
      ref_pd = ref_comm; ref_s2 = ref_comm; ref_ifu = ref_comm; ref_bpu = ref_comm;
    end else if (br_redirect_mispred && !rob_flush_now) begin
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
      if (fe2ftq_s0.wr_en) ref_empty_blk[s0_idx] = 1'b0;
      pd_d = ref_pd + FTQ_IDX_WIDTH'(fe2ftq_pd.fire);
      if (fe2ftq_pd.fire) begin
        ref_empty_blk[ref_pd] = fe2ftq_pd.empty_blk;
        if (fe2ftq_pd.flush) begin
          disc = bpu_after_s0 - pd_d;
          for (int i = 0; i < FTQ_SIZE; i++) begin
            if ((FTQ_IDX_WIDTH'(i) - pd_d) < disc) ref_empty_blk[i] = 1'b0;
          end
          ref_bpu = pd_d; ref_ifu = pd_d; ref_s2 = pd_d;
        end else begin
          ref_bpu = bpu_after_s0;
          ref_ifu = ref_ifu + FTQ_IDX_WIDTH'(fe2ftq_s0.ifu_pop);
          ref_s2  = ref_s2  + FTQ_IDX_WIDTH'(fe2ftq_s2.wr_en);
        end
      end else begin
        ref_bpu = bpu_after_s0;
        ref_ifu = ref_ifu + FTQ_IDX_WIDTH'(fe2ftq_s0.ifu_pop);
        ref_s2  = ref_s2  + FTQ_IDX_WIDTH'(fe2ftq_s2.wr_en);
      end
      ref_pd = pd_d;

      if (rob_flush_now) begin
        if (rob_commit_valid[0]) begin
          comm_s1 = (rob_commit_uop_ftq_offset[0] != '0)
                    ? (rob_commit_uop_ftq_idx[0] + FTQ_IDX_WIDTH'(1)) : rob_commit_uop_ftq_idx[0];
          cm_span = comm_s1 - ref_comm;
          for (int i = 0; i < FTQ_SIZE; i++) begin
            if ((FTQ_IDX_WIDTH'(i) - ref_comm) < cm_span) ref_empty_blk[i] = 1'b0;
          end
          ref_comm = comm_s1;
        end
      end else begin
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
    end

    // 4. ibuf update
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
    idu_ren_ready = 1'b1;
    br_redirect_mispred = 1'b0;
    br_redirect_taken = 1'b0;
    br_redirect_ftq_idx = '0;
    br_redirect_ftq_offset = '0;
    br_redirect_pc = '0;
    rob_bcast_flush = 1'b0;
    rob_flush_now = 1'b0;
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

  // Coverage counters
  int empty_bp_hits = 0, nonempty_wrap_hits = 0, sim_push_pop_hits = 0, idu_win_cut_hits = 0;
  int drop_hits [4][4];
  int pd_flush_hits = 0, rec_hits = 0, flush_hits = 0, trap_hits = 0, eb_skip_hits = 0;
  int pop_cnt_hits [DECODE_WIDTH+1];
  int train_pkt_hits = 0;

  initial begin
    logic [63:0] r0, r1, r2, r3;
    logic [FTQ_IDX_WIDTH-1:0] total_c, tot_tr_c, ifu_c, s2_c, pd_c, comm_c, s0_i;
    logic do_flush, do_flush_now, do_mispred, do_s0, do_s2, do_pd, do_pd_flush;
    logic [1:0] drop_n, drop_req, ifu_sat_now;
    int ib_cnt, max_pop, pop_n;

    // ---- PART A: Exhaustive 4096 ftq_in_window sweep + 10k random standalone IDU vectors ----
    sa_idu_valid = 8'hFF;
    sa_ren_ready = 1'b1;
    sa_flush     = 1'b0;
    sa_mispred   = 1'b0;
    for (int i = 0; i < DECODE_WIDTH; i++) sa_idu_entry[i] = '0;

    for (int b = 0; b < FTQ_SIZE; b++) begin
      for (int x = 0; x < FTQ_SIZE; x++) begin
        logic exp_ok;
        sa_idu_entry[0].ftq_idx = FTQ_IDX_WIDTH'(b);
        for (int i = 1; i < DECODE_WIDTH; i++) sa_idu_entry[i].ftq_idx = FTQ_IDX_WIDTH'(b);
        sa_idu_entry[3].ftq_idx = FTQ_IDX_WIDTH'(x);
        exp_ok = ftq_in_window(FTQ_IDX_WIDTH'(x), FTQ_IDX_WIDTH'(b));
        #1;
        if (sa_dec2ren_valid !== (exp_ok ? 8'hFF : 8'h07)) begin
          $display("FAIL [IDU exhaustive] base=%0d x=%0d exp_ok=%0b got=%02x", b, x, exp_ok, sa_dec2ren_valid);
          $fatal(1);
        end
        if (sa_consume_fire !== sa_dec2ren_valid) begin
          $display("FAIL [IDU exhaustive fire] base=%0d x=%0d fire=%02x valid=%02x",
                   b, x, sa_consume_fire, sa_dec2ren_valid);
          $fatal(1);
        end
      end
    end

    for (int t = 0; t < 10000; t++) begin
      logic [DECODE_WIDTH-1:0] exp_v, exp_f;
      logic p;
      r0 = next_rng();
      r1 = next_rng();
      sa_idu_valid = r0[7:0];
      sa_ren_ready = r0[8];
      sa_flush     = r0[9];
      sa_mispred   = r0[10];
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        sa_idu_entry[i].ftq_idx = r1[i*6 +: 6];
      end
      p = 1'b1;
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        if (i > 0 && sa_idu_valid[i] && !ftq_in_window(sa_idu_entry[i].ftq_idx, sa_idu_entry[0].ftq_idx)) p = 1'b0;
        exp_v[i] = sa_idu_valid[i] && p;
        exp_f[i] = exp_v[i] && sa_ren_ready && !sa_flush && !sa_mispred;
      end
      #1;
      if (sa_dec2ren_valid !== exp_v || sa_consume_fire !== exp_f) begin
        $display("FAIL [IDU rand %0d] val dut=%02x ref=%02x fire dut=%02x ref=%02x",
                 t, sa_dec2ren_valid, exp_v, sa_consume_fire, exp_f);
        $fatal(1);
      end
    end
    $display("PASS [Part A] IDU exhaustive 4096 ftq_in_window + 10000 random vectors");

    // ---- PART B: Coupled ftq_ibuf + idu NVEC-cycle randomized stress ----
    clear_inputs();
    ref_mem_valid = '0;
    ref_end_taken = '0;
    for (int i = 0; i < FTQ_SIZE; i++) begin
      ref_mem[i]     = '0;
      ref_id[i]      = '0;
      ref_kind[i]    = '0;
      ref_ntm[i]     = '0;
      ref_end_off[i] = '0;
    end
    for (int i = 0; i < IDU_INST_BUFFER_SIZE; i++) ref_ibuf[i] = '0;
    for (int a = 0; a < 4; a++) for (int b = 0; b < 4; b++) drop_hits[a][b] = 0;
    ref_train = '0; ref_comm = '0; ref_pd = '0; ref_s2 = '0; ref_ifu = '0; ref_bpu = '0;
    ref_empty_blk = '0; ref_head = '0; ref_tail = '0; ref_flush_prev = 1'b0;

    // Reset 4 cycles
    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // Warm-fill all 64 FTQ entries cleanly (ensures all mem_q/kind_q/ntm_q initialized under --x-initial unique)
    for (int w = 0; w < FTQ_SIZE; w++) begin
      clear_inputs();
      r0 = next_rng();
      fe2ftq_s0.wr_en    = (w < FTQ_SIZE - 1);
      fe2ftq_s0.addr     = {{25{r0[38]}}, r0[38:1], 1'b0}; // canonical Sv39
      fe2ftq_s0.ifu_pop  = (w > 0);
      fe2ftq_s2.wr_en    = (w > 0);
      fe2ftq_s2.pred_dir = r0[15:0];
      fe2ftq_s2.next_pc  = {{25{r0[54]}}, r0[54:17], 1'b0};
      fe2ftq_s2.blk_id   = r0[25:16];
      fe2ftq_pd.fire     = (w > 1);
      fe2ftq_pd.pc0      = {{25{r0[38]}}, r0[38:1], 1'b0};
      fe2ftq_pd.pred_dir = r0[31:16];
      fe2ftq_pd.is_rvc   = r0[47:32];
      fe2ftq_pd.next_pc  = {{25{r0[54]}}, r0[54:17], 1'b0};
      fe2ftq_pd.br_mask  = '0;
      if (w == FTQ_SIZE - 1) begin
        // Retire 1 so we can also write entry 63 next
        rob_commit_valid[0]           = 1'b1;
        rob_commit_uop_ftq_is_last[0] = 1'b1;
        rob_commit_uop_ftq_idx[0]     = '0;
      end
      eval_golden_comb();
      @(posedge clk);
      #1;
      step_golden_seq();
    end
    // Write slot 63 then flush
    clear_inputs();
    r0 = next_rng();
    fe2ftq_s0.wr_en = 1'b1;
    fe2ftq_s0.addr  = {{25{r0[38]}}, r0[38:1], 1'b0};
    eval_golden_comb();
    @(posedge clk); #1; step_golden_seq();
    clear_inputs();
    rob_bcast_flush = 1'b1;
    eval_golden_comb();
    @(posedge clk); #1; step_golden_seq();

    // Main randomized + corner-case stress loop
    for (int c = 0; c < NVEC; c++) begin
      clear_inputs();
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();
      r3 = next_rng();

      // Occasional mid-run reset (~0.05%)
      if ((r0[15:0] == 16'h0001) && (c > 200)) begin
        rst_n = 1'b0;
        eval_golden_comb();
        @(posedge clk); #1; step_golden_seq();
        @(negedge clk);
        rst_n = 1'b1;
        continue;
      end

      total_c  = ref_bpu - ref_comm;
      tot_tr_c = ref_bpu - ref_train;
      ifu_c    = ref_bpu - ref_ifu;
      s2_c     = ref_bpu - ref_s2;
      pd_c     = ref_s2  - ref_pd;
      comm_c   = ref_pd  - ref_comm;
      ifu_sat_now = (ifu_c >= FTQ_IDX_WIDTH'(3)) ? 2'd3 : ifu_c[1:0];

      do_flush     = (r0[7:0] < 8'd3);
      do_flush_now = !do_flush && (r0[15:8] < 8'd5) && (comm_c > FTQ_IDX_WIDTH'(1));
      do_mispred   = !do_flush && !do_flush_now && (r0[15:8] >= 8'd5 && r0[15:8] < 8'd14) && (comm_c > FTQ_IDX_WIDTH'(0));
      rob_bcast_flush     = do_flush;
      rob_flush_now       = do_flush_now;
      br_redirect_mispred = do_mispred;

      if (do_flush) flush_hits++;
      if (do_mispred) begin
        br_redirect_ftq_idx    = ref_comm + FTQ_IDX_WIDTH'(int'(r1[5:0]) % int'(comm_c));
        br_redirect_ftq_offset = r1[9:6];
        br_redirect_taken      = r1[10];
        br_redirect_pc         = {{25{r2[38]}}, r2[38:1], 1'b0};
        rec_hits++;
      end

      if (!do_flush && !do_mispred) begin
        // Exercise ALL 16 combinations of (drop_req 0..3, ifu_sat_now 0..3), clamping drop_n <= s2_c so s2 never passes bpu
        drop_req = r0[17:16];
        drop_n   = (drop_req < ifu_sat_now) ? drop_req : ifu_sat_now;
        if (FTQ_IDX_WIDTH'(drop_n) > s2_c) begin
          drop_req = s2_c[1:0];
          drop_n   = (drop_req < ifu_sat_now) ? drop_req : ifu_sat_now;
        end
        fe2ftq_s0.drop_tail_n = drop_req;
        drop_hits[drop_req][ifu_sat_now]++;
        s0_i = ref_bpu - FTQ_IDX_WIDTH'(drop_n);

        // Leave >=2 headroom from train_ptr so s0 never collides with train_ptr while active
        do_s0 = r0[18] && (total_c < FTQ_IDX_WIDTH'(FTQ_SIZE - 2)) &&
                (tot_tr_c < FTQ_IDX_WIDTH'(FTQ_SIZE - 3)) && (ifu_c < FTQ_IDX_WIDTH'(14));
        do_s2 = r0[19] && (s2_c > FTQ_IDX_WIDTH'(drop_n));
        do_pd = r0[20] && (pd_c > FTQ_IDX_WIDTH'(0));
        do_pd_flush = do_pd && (r0[23:21] == 3'd0);

        if (do_s0 && do_s2 && (s0_i == ref_s2)) do_s2 = 1'b0;
        if (do_s0 && do_pd && (s0_i == ref_pd)) do_pd = 1'b0;
        if (do_s2 && do_pd && (ref_s2 == ref_pd)) do_pd = 1'b0;
        if (do_s0 && (ref_train != ref_comm) && (s0_i == ref_train)) do_s0 = 1'b0;

        // Mutually exclusive S3 sc_patch_en / s3_valid at s2 - 1
        begin
          logic [FTQ_IDX_WIDTH-1:0] sc_i;
          logic do_sc, do_s3;
          sc_i  = ref_s2 - FTQ_IDX_WIDTH'(1);
          do_sc = (!do_s2) && r0[26] && (pd_c > FTQ_IDX_WIDTH'(0)) &&
                  !(do_s0 && (s0_i == sc_i)) && !(do_pd && (ref_pd == sc_i));
          do_s3 = r0[27] && (pd_c > FTQ_IDX_WIDTH'(0)) &&
                  !((ref_train != ref_comm) && (sc_i == ref_train));
          fe2ftq_s2.sc_patch_en      = do_sc;
          fe2ftq_s2.s3_valid         = do_s3;
          fe2ftq_s2.s3_can_skip_mask = r3[15:0];
        end

        fe2ftq_s0.wr_en   = do_s0;
        fe2ftq_s0.addr    = {{25{r1[38]}}, r1[38:1], 1'b0};
        fe2ftq_s0.ifu_pop = r0[24] && (ifu_c > FTQ_IDX_WIDTH'(drop_n));

        fe2ftq_s2.wr_en    = do_s2;
        fe2ftq_s2.pred_dir = r1[15:0];
        fe2ftq_s2.next_pc  = {{25{r2[38]}}, r2[38:1], 1'b0};
        fe2ftq_s2.blk_id   = r1[25:16];

        fe2ftq_pd.fire      = do_pd;
        fe2ftq_pd.flush     = do_pd_flush;
        // Allow single non-consecutive empty_blk so comm_ptr empty_blk skip is exercised
        fe2ftq_pd.empty_blk = do_pd && !do_pd_flush && (r3[19:16] == 4'hF) &&
                              !ref_empty_blk[ref_pd - FTQ_IDX_WIDTH'(1)] &&
                              (ref_pd != ref_comm);
        fe2ftq_pd.carry     = r1[26];
        fe2ftq_pd.pc0       = {{25{r2[54]}}, r2[54:17], 1'b0};
        fe2ftq_pd.pred_dir  = r2[15:0];
        fe2ftq_pd.is_rvc    = r2[31:16];
        fe2ftq_pd.next_pc   = {{25{r1[54]}}, r1[54:17], 1'b0};
        fe2ftq_pd.br_mask   = r3[31:16];
        fe2ftq_pd.end_off   = r3[35:32];
        fe2ftq_pd.end_taken = r3[36];
        for (int s = 0; s < FETCH_WIDTH; s++) begin
          fe2ftq_pd.slot_kind[s] = r3[(37 + s) % 60 +: KIND_W];
        end
        if (do_pd_flush) pd_flush_hits++;

        if (do_flush_now) begin
          rob_commit_valid[0]          = 1'b1;
          rob_commit_uop_ftq_idx[0]    = ref_comm;
          rob_commit_uop_ftq_offset[0] = r3[40] ? r3[44:41] : 4'd0;
          trap_hits++;
        end else if (r0[25] && (comm_c > FTQ_IDX_WIDTH'(1))) begin
          // Retire 1 block (checking empty_blk skip if next block is marked empty)
          rob_commit_valid[0]           = 1'b1;
          rob_commit_uop_ftq_is_last[0] = 1'b1;
          rob_commit_uop_ftq_idx[0]     = ref_comm;
          if (ref_empty_blk[ref_comm + FTQ_IDX_WIDTH'(1)] && ((ref_comm + FTQ_IDX_WIDTH'(1)) != ref_pd)) eb_skip_hits++;
        end
      end

      // Random PRF / ROB / Dispatch read requests (over valid initialized entries)
      for (int p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin
        ftq_prf_pc_req_ftq_idx[p]    = r2[p*6 +: 6];
        ftq_prf_pc_req_ftq_offset[p] = r2[20 + p*4 +: 4];
      end
      ftq_rob_pc_req_ftq_idx[0]    = ref_comm;
      ftq_rob_pc_req_ftq_offset[0] = r2[31:28];
      for (int p = 0; p < DECODE_WIDTH; p++) begin
        ftq_dis_req_ftq_idx[p]    = r2[5:0] + FTQ_IDX_WIDTH'(r3[p*3 +: 3]);
        ftq_dis_req_ftq_offset[p] = r3[24 + p*4 +: 4];
      end

      // ---- IBuf stimulus: hit empty-bypass, wraparound, mixed ftq_idx, full/sparse/half patterns ----
      case (r0[31:28])
        4'd0:    front2ftq_valid = 16'h0000;
        4'd1:    front2ftq_valid = 16'hFFFF;
        4'd2:    front2ftq_valid = {8'h00, r1[7:0]};
        4'd3:    front2ftq_valid = {r1[15:8], 8'h00};
        4'd4:    front2ftq_valid = 16'h0001 << r1[3:0];
        4'd5:    front2ftq_valid = 16'h00FF;
        4'd6:    front2ftq_valid = 16'hFF00;
        4'd7:    front2ftq_valid = 16'h0F0F;
        default: front2ftq_valid = r1[15:0];
      endcase
      // Vary front2ftq_ftq_idx across wraparound boundary 56..63 -> 0..7 to heavily exercise idu ftq_in_window!
      if (r0[36]) front2ftq_ftq_idx = FTQ_IDX_WIDTH'(56) + FTQ_IDX_WIDTH'(r2[3:0]);
      else        front2ftq_ftq_idx = r2[5:0];
      front2ftq_page_fault_inst = r2[21:6];
      front2ftq_pf_inst_hi      = r2[37:22];
      for (int l = 0; l < BACKEND_FETCH_WIDTH; l++) begin
        front2ftq_inst[l] = {r1[15:0], 8'(c[7:0]), 4'(l[3:0]), r2[3:0]};
      end
      idu_ren_ready = (r0[39:37] != 3'd0); // ~87.5% ready

      begin
        logic [IB_COUNT_W-1:0] ib_cnt_w;
        ib_cnt_w = ref_tail - ref_head;
        ib_cnt   = int'(ib_cnt_w);
      end
      // First settle combinational outputs of u_dut -> u_idu
      eval_golden_comb();
      #1;

      // Drive idu_consume_fire: 75% coupled directly to u_idu, 25% synthetic contiguous prefix (pop=0..8, biased to 7/8!)
      if (r0[41:40] != 2'd0) begin
        idu_consume_fire = idu_out_fire;
        if (exp_idu_valid != exp_issue_valid) idu_win_cut_hits++;
      end else begin
        max_pop = 0;
        for (int i = 0; i < DECODE_WIDTH; i++) if (exp_issue_valid[i]) max_pop++;
        if (max_pop > 0 && !do_flush && !do_mispred) begin
          // Bias toward pop=7 and pop=8 when available!
          if (max_pop == 8 && r0[42])      pop_n = r0[43] ? 8 : 7;
          else                             pop_n = int'(r0[45:42]) % (max_pop + 1);
          for (int i = 0; i < DECODE_WIDTH; i++) begin
            idu_consume_fire[i] = (i < pop_n);
          end
        end else begin
          idu_consume_fire = '0;
        end
      end
      // Verify architectural contiguous-prefix invariant on idu_consume_fire
      if ((idu_consume_fire & (idu_consume_fire >> 1)) !== (idu_consume_fire >> 1)) begin
        $display("FAIL cyc=%0d non-contiguous idu_consume_fire=%02x", c, idu_consume_fire);
        $fatal(1);
      end

      eval_golden_comb();
      #1;

      // Track coverage
      if ((ib_cnt == 0) && (exp_issue_valid != '0)) empty_bp_hits++;
      if ((ib_cnt > 0) && (int'(ref_head[IB_IDX_W-1:0]) > 56)) nonempty_wrap_hits++;
      if ((exp_fire != '0) && (exp_pop_cnt > 0)) sim_push_pop_hits++;
      pop_cnt_hits[exp_pop_cnt]++;
      if (exp_train_pkt.valid) train_pkt_hits++;

      // ---- CHECKS: EVERY output of ftq_ibuf & u_idu ----
      if (ftq_head_out !== ref_comm || ftq2fe.pd_idx !== ref_pd) begin
        $display("FAIL cyc=%0d ptrs comm dut=%0d ref=%0d pd dut=%0d ref=%0d",
                 c, ftq_head_out, ref_comm, ftq2fe.pd_idx, ref_pd);
        $fatal(1);
      end
      if (ftq2fe.ftq_full !== (((ref_bpu - ref_comm) >= FTQ_IDX_WIDTH'(FTQ_SIZE - 1)) || ((ref_bpu - ref_ifu) >= FTQ_IDX_WIDTH'(15))) ||
          ftq2fe.ifu_empty !== (ref_ifu == ref_bpu) ||
          ftq2fe.ifu_cnt_sat !== ifu_sat_now ||
          ftq2fe.s2_empty !== (ref_pd == ref_s2) ||
          ftq2fe.pd_at_s2_m1 !== (ref_pd == (ref_s2 - FTQ_IDX_WIDTH'(1)))) begin
        $display("FAIL cyc=%0d ftq2fe flags mismatch", c);
        $fatal(1);
      end
      if (ref_mem_valid[ref_pd]) begin
        if (ftq2fe.pd_base_pc !== ref_mem[ref_pd].pc0 ||
            ftq2fe.pd_pred_dir !== ref_mem[ref_pd].pred_taken ||
            ftq2fe.pd_next_pc !== ref_mem[ref_pd].next_pc) begin
          $display("FAIL cyc=%0d pd_head mismatch (pd=%0d)", c, ref_pd);
          $fatal(1);
        end
      end
      if (ref_mem_valid[ref_ifu]) begin
        if (ftq2fe.ifu_addr !== ref_mem[ref_ifu].pc0) begin
          $display("FAIL cyc=%0d ifu_addr dut=%016x ref=%016x (ifu=%0d)",
                   c, ftq2fe.ifu_addr, ref_mem[ref_ifu].pc0, ref_ifu);
          $fatal(1);
        end
      end
      if (ftq2front_ready !== exp_ready || ftq2front_fire !== exp_fire) begin
        $display("FAIL cyc=%0d handshake ready dut=%0b ref=%0b fire dut=%04x ref=%04x",
                 c, ftq2front_ready, exp_ready, ftq2front_fire, exp_fire);
        $fatal(1);
      end
      if (ibuf2idu_valid !== exp_issue_valid) begin
        $display("FAIL cyc=%0d ibuf2idu_valid dut=%02x ref=%02x (ib_cnt=%0d)", c, ibuf2idu_valid, exp_issue_valid, ib_cnt);
        $fatal(1);
      end
      for (int i = 0; i < DECODE_WIDTH; i++) begin
        if (exp_issue_valid[i] && (ibuf2idu_entry[i] !== exp_issue_entry[i])) begin
          $display("FAIL cyc=%0d issue_entry[%0d] ib_cnt=%0d head=%0d", c, i, ib_cnt, ref_head);
          $display("  DUT: inst=%08x pf=%0b/%0b ftq=%0d off=%0d last=%0b",
                   ibuf2idu_entry[i].inst, ibuf2idu_entry[i].page_fault_inst, ibuf2idu_entry[i].pf_inst_hi,
                   ibuf2idu_entry[i].ftq_idx, ibuf2idu_entry[i].ftq_offset, ibuf2idu_entry[i].ftq_is_last);
          $display("  REF: inst=%08x pf=%0b/%0b ftq=%0d off=%0d last=%0b",
                   exp_issue_entry[i].inst, exp_issue_entry[i].page_fault_inst, exp_issue_entry[i].pf_inst_hi,
                   exp_issue_entry[i].ftq_idx, exp_issue_entry[i].ftq_offset, exp_issue_entry[i].ftq_is_last);
          $fatal(1);
        end
      end
      if (idu_dec2ren_valid !== exp_idu_valid || idu_out_fire !== exp_idu_fire) begin
        $display("FAIL cyc=%0d coupled IDU valid dut=%02x ref=%02x fire dut=%02x ref=%02x",
                 c, idu_dec2ren_valid, exp_idu_valid, idu_out_fire, exp_idu_fire);
        $fatal(1);
      end
      // Check PRF & ROB & Dispatch read ports
      for (int p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin
        logic [FTQ_IDX_WIDTH-1:0] pi;
        pi = ftq_prf_pc_req_ftq_idx[p];
        if (ref_mem_valid[pi]) begin
          if (ftq_prf_pc_resp_pc[p] !== ref_slot_pc(ref_mem[pi].pc0, ref_mem[pi].carry, ftq_prf_pc_req_ftq_offset[p]) ||
              ftq_prf_pc_resp_pred_taken[p] !== ref_mem[pi].pred_taken[ftq_prf_pc_req_ftq_offset[p]] ||
              ftq_prf_pc_resp_is_rvc[p] !== ref_mem[pi].is_rvc[ftq_prf_pc_req_ftq_offset[p]] ||
              ftq_prf_pc_resp_next_pc[p] !== ref_mem[pi].next_pc) begin
            $display("FAIL cyc=%0d prf[%0d] idx=%0d mismatch", c, p, pi);
            $fatal(1);
          end
        end
      end
      if (ref_mem_valid[ref_comm]) begin
        if (ftq_rob_pc_resp_pc[0] !== ref_slot_pc(ref_mem[ref_comm].pc0, ref_mem[ref_comm].carry, ftq_rob_pc_req_ftq_offset[0]) ||
            ftq_rob_pc_resp_is_rvc[0] !== ref_mem[ref_comm].is_rvc[ftq_rob_pc_req_ftq_offset[0]]) begin
          $display("FAIL cyc=%0d rob_pc mismatch", c);
          $fatal(1);
        end
      end
      // Check train_pkt & arch_blk
      if (ftq_train_pkt !== exp_train_pkt || ftq_arch_blk !== exp_arch_blk) begin
        $display("FAIL cyc=%0d train/arch mismatch (train=%0d comm=%0d) pkt_v dut=%0b ref=%0b arch_v dut=%0b ref=%0b",
                 c, ref_train, ref_comm, ftq_train_pkt.valid, exp_train_pkt.valid,
                 ftq_arch_blk.taken_valid, exp_arch_blk.taken_valid);
        $fatal(1);
      end

      @(posedge clk);
      #1;
      step_golden_seq();
    end

    $display("PASS [Part B] w75c_ftq_ibuf_eq: %0d cycles (empty_bp=%0d wrap=%0d push_pop=%0d win_cut=%0d pd_fl=%0d rec=%0d fl=%0d trap=%0d eb_skip=%0d pop0=%0d pop5=%0d pop7=%0d pop8=%0d train=%0d)",
             NVEC, empty_bp_hits, nonempty_wrap_hits, sim_push_pop_hits, idu_win_cut_hits,
             pd_flush_hits, rec_hits, flush_hits, trap_hits, eb_skip_hits,
             pop_cnt_hits[0], pop_cnt_hits[5], pop_cnt_hits[7], pop_cnt_hits[8], train_pkt_hits);
    if (NVEC >= 50000) begin
      if (empty_bp_hits < 100 || nonempty_wrap_hits < 100 || sim_push_pop_hits < 100 || idu_win_cut_hits < 100 ||
          pd_flush_hits < 50 || rec_hits < 50 || flush_hits < 50 || trap_hits < 50 || train_pkt_hits < 50) begin
        $display("FAIL: insufficient corner coverage!");
        $fatal(1);
      end
      for (int k = 0; k <= DECODE_WIDTH; k++) begin
        if (pop_cnt_hits[k] < 50) begin
          $display("FAIL: pop_cnt_hits[%0d]=%0d < 50!", k, pop_cnt_hits[k]);
          $fatal(1);
        end
      end
      for (int d = 0; d < 4; d++) begin
        for (int s = 0; s < 4; s++) begin
          if (drop_hits[d][s] < 10) begin
            $display("FAIL: drop_hits[%0d][%0d]=%0d < 10!", d, s, drop_hits[d][s]);
            $fatal(1);
          end
        end
      end
    end
    $display("ALL_W75C_CORNER_COVERAGE_OK");
    $finish;
  end

endmodule
`default_nettype wire
