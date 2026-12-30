// Ref: back-end/Lsu/RealLsuPipe.cpp  lp:: (RealLsuPipe.h types, stq_cam / stlf_confirm, MemUtils.h helpers)
`default_nettype none
package lp_pkg;
  import ttg_cfg_pkg::*;

  localparam int NLD  = LSU_LDU_COUNT;      // load pipelines (L1/L2) = DCache load ports = load write-back ports
  localparam int NWBP = 2;                  // V2 WBP load write-back wake/pick bandwidth (64 -> 2)
  // wakeup channels: [0..NLD-1] L1 spec, [NLD..2*NLD-1] L3, [2*NLD..3*NLD-1] L2b/L2a, [3*NLD..NWK-1] WBP
  localparam int NWK  = 3 * NLD + NWBP;
  localparam int NST  = LSU_STA_COUNT;      // STA ports (AGU + DTLB)
  localparam int NSD  = LSU_SDU_COUNT;      // STD ports
  localparam int MDPW = LSU_MDP_BITS;       // Store Set index width (PC hash)
  localparam int SSIDW = LSU_MDP_SSID_BITS; // Store Set ID width
  localparam int CONFW = LSU_MDP_CONF_BITS; // Store Set load confidence counter width
  localparam int NRP  = 4;                  // load replay registers (model CFG_LSU_PIPE_RP)
  localparam int NST_DC = DCACHE_STORE_PORTS; // DCache store ports (1 from Micro-WCB)
  localparam int NWCB = LSU_WCB_ENTRIES;    // post-commit 4x64B Micro-WCB entries
  localparam int WCBW = $clog2(NWCB);       // WCB slot index width (2)
  localparam int WCB_ENQ_W = LSU_WCB_ENQ_W; // max STQ head stores enqueued into WCB per cycle (4)
  localparam int NRET = 4;                  // STQ head entries freed per cycle
  localparam int NDIS = MAX_LDQ_DISPATCH_WIDTH;
  localparam int NDIS_LD = (IQ_MEM_ENQ_WIDTH < NDIS) ? IQ_MEM_ENQ_WIDTH : NDIS; // max 6 loads dispatched/cycle
  localparam int NDIS_ST = (IQ_STD_ENQ_WIDTH < NDIS) ? IQ_STD_ENQ_WIDTH : NDIS; // max 4 stores dispatched/cycle
  localparam int NCM  = COMMIT_WIDTH;
  localparam int LQ   = LSU_RQ_SIZE;        // ReplayQueue size (24): L1 AGU -> first WB
  localparam int LM   = LDQ_SIZE;           // Dispatch-to-AGU metadata array size (64)
  localparam int RAWQ = LSU_RAWQ_SIZE;      // Sidecar RAW violation check queue size (64)
  localparam int SQ   = STQ_SIZE;
  localparam int LQW  = LSU_RQ_IDX_WIDTH;   // 5 bits (0..23)
  localparam int LMW  = LDQ_IDX_WIDTH;      // 6 bits (0..63, dispatch ldq_idx / dcl_req_id low bits)
  localparam int RAWQW = LSU_RAWQ_IDX_WIDTH; // 6 bits (0..63)
  localparam int SQW  = STQ_IDX_WIDTH;
  localparam int RQCW = LQW + 1;            // ReplayQueue active counter (0..24)
  localparam int CNTW = SQW + 1;            // STQ / ldmeta counters (0..64)
  localparam int EPW  = 4;                  // per-LDQ-entry request epoch
  localparam int RWW  = LSU_REPLAY_WAIT_CYCLES_WIDTH;   // replay countdown (memcpu_pkg::replay_wait)
  localparam int ROBW = ROB_IDX_WIDTH;
  localparam int PRFW = PRF_IDX_WIDTH;
  localparam int PA_ADJ_W = PA_BITS - 3;
  localparam int LINEW    = PA_BITS - DCACHE_OFFSET_BITS;
  localparam int S3A_PPN_HW  = 6;  // S3a: lp_cam Stage-1 XOR-folded PPN/VA hash width (9b VA[11:3] + 6b = 15b)
  localparam int S3A_PPN_H5W = 5;  // A1-v2: 5-bit PPN hash -> 32-bit Sv39 synonym guard mask
  localparam int S3B_RAWQ_HW = 18; // S3b: lp_rawq compressed PA hash width (9b PA[11:3] + 9b rotated XOR-PPN)
  localparam int UTAGW       = DCACHE_UTAG_BITS; // A1-v2: 15-bit ASID-mixed linear-address micro-tag

  // A1-v2: 15-bit ASID-mixed micro-tag hash (bit-exact with dcache_pkg::dcache_utag_hash & PfStats.h)
  function automatic logic [UTAGW-1:0] lp_utag_hash(
    input logic [38:14] vpn_hi,
    input logic [15:0]  eff_asid
  );
    return vpn_hi[28:14] ^ {5'b0, vpn_hi[38:29]} ^ eff_asid[14:0] ^ {eff_asid[15], 14'b0};
  endfunction

  // ReplayQueue entry state (allocated at L1 AGU, freed on first write-back)
  typedef enum logic [3:0] {
    LS_EMPTY = 4'd0,
    LS_PIPE,      // inside L1 / L2 (or in a replay register)
    LS_DCW,       // DCache request sent, waiting for the response
    LS_RPW,       // parked: cause in rcause, wake condition in rwait / blk
    LS_RDY,       // ready for a replay port
    LS_WBP,       // result ready, waiting for a load write-back port
    LS_MMW,       // MMIO load waiting to be the oldest instruction
    LS_MMR,       // MMIO load on the bus
    LS_WB3        // decided at L2, in the L3 register, written back next cycle
  } lp_ld_st_t;

  typedef enum logic [2:0] {
    RC_TLB = 3'd0, RC_ADDR, RC_HOLD, RC_DATA, RC_DC, RC_SBUF
  } lp_rc_t;

  typedef enum logic [2:0] {
    L2_NONE = 3'd0, L2_WBD, L2_PARK, L2_MMW, L2_DCW, L2_RDY, L2_WBP
  } lp_l2act_t;

  // DTLB outcome stored in PL12.tlb.  Its own encoding (hit = 0), NOT the DTLB response code
  // (tlb_mmu_pkg::RES_MISS / RES_HIT / RES_FAULT = 0 / 1 / 2): lp_l1 builds it from booleans, the two never mix.
  // Replay type: memcpu_pkg::REPLAY_*; AMO funct7[6:2]: dis_pkg::AMO_LR / AMO_SC.
  localparam logic [1:0] PL12_TLB_HIT = 2'd0, PL12_TLB_MISS = 2'd1, PL12_TLB_PF = 2'd2;

  // decision of one L2 port (what happens to the load of PL12[p])
  typedef struct packed {
    lp_l2act_t       act;
    lp_rc_t          cause;
    logic [SQW-1:0]  blk;
    logic [RWW-1:0]  wait_c;
    logic            fb_false;     // S3a: L2b confirm returned CF_REPLAY (false wait for MDP confidence feedback)
    logic            fb_skip;      // A1-v2: L2b aborted on C2 DTLB pf/miss/mmio (skip MDP feedback)
  } lp_l2dec_t;

  // A1-v2 + W12: Cycle 2 -> Cycle 3 sidecar for non-L3 loads (utag miss / bank conflict / dcblk).
  // Latch-killed on !l2a_kill (internal epoch pruned) and pre-registers 5b l_h5 for 0-gate C3 synonym check.
  typedef struct packed {
    logic                   v;
    logic [LQW-1:0]         ldq;
    logic [LQ-1:0]          ldq_oh;
    logic                   from_dcblk;
    logic                   pf;
    logic                   pa_v;
    logic                   mmio;
    logic [PA_BITS-1:0]     paddr;
    logic [S3A_PPN_H5W-1:0] l_h5;
    logic [7:0]             bmask8;
    logic                   syn_nopa;
    logic [31:0]            syn_ppnh5_mask;
  } lp_s3pend_t;

  // A1-v2: 1-entry shadow of WCB line drained at C2->C3 (guards C3 WCB lookup vs C2 drain race)
  typedef struct packed {
    logic                  v;
    logic [LINEW-1:0]      line;
    logic [DST_STRB_W-1:0] bmask;
  } lp_wcb_prev_t;

  // A1-v2: Cycle-3 pure-FF override action for one ReplayQueue entry (from lp_l3 / s3_pend / dcache_s3_ld)
  typedef struct packed {
    logic                  en;
    lp_ld_st_t             st;
    logic                  set_park;
    lp_rc_t                rcause;
    logic [SQW-1:0]        blk;
    logic [RWW-1:0]        rwait;
    logic                  set_rtype;
    logic [1:0]            rtype;
    logic                  set_utag_rep;
    logic                  set_no_l1_spec;
    logic                  set_res;
    logic [XLEN_BITS-1:0]  res;
  } lp_c3_act_t;

  // outcome of the wake-up of a parked load (RC_ADDR / RC_HOLD / RC_DATA), see lp_wk
  typedef struct packed {
    logic            rdy;          // -> RDY
    logic            sta_rdy;      // -> RDY specifically from RC_ADDR + b_sta (decoupled from late ret_pfx for lp_mdp)
    logic            wbp;          // -> WBP (forwarded result in res)
    logic            rc_set;       // park cause changes to rc
    logic [2:0]      rc;
    logic            wt_set;       // wait field (store byte offset for RC_DATA) changes to wt
    logic [RWW-1:0]  wt;
    logic            res_set;
    logic [XLEN_BITS-1:0] res;
  } lp_wk_t;

  // L1/L2 pipeline register (one per load port; latch-killed on !l1_kill so internal epoch is pruned)
  typedef struct packed {
    logic            v;
    logic [LQW-1:0]  ldq;
    logic            need_tlb;     // 1 = needs Cycle-2 DTLB translation on port `phys`
    logic [2:0]      phys;         // pre-assigned physical DTLB port [0..LSU_AGU_COUNT-1]
    logic [XLEN_BITS-1:0] vaddr;   // full VA for pure-FF Cycle-2 DTLB & L2a CAM
    logic            pa_v;         // 1 = replay load already had PA at C1 (enables S3a PPN-hash in L2a CAM)
    logic [PA_BITS-1:0] paddr_reg; // registered PA when pa_v == 1
    logic            mmio_reg;     // registered MMIO bit when pa_v == 1
    logic [S3A_PPN_HW-1:0] l_ppn_h;// precomputed s3a_ppn_h6(paddr_reg[35:12]) for 0-gate lp_cam
    logic [S3A_PPN_HW-1:0] l_va_h6;// precomputed s3a_ppn_h6(vaddr[35:12]) for 0-gate lp_cam
    logic [8:0]      voff_m1;      // precomputed vaddr[11:3] - 1 for 0-gate lp_cam
    logic            ma;           // misaligned load (traps cause=4 in C2 without DTLB)
    logic            dcblk;
    logic [2:0]      func3;
    logic [SQW-1:0]  snap_idx;     // carried for L2a STQ CAM
    logic            snap_flag;
    logic            lrsc;         // LR (disables memory speculation in L2a CAM)
    logic            ss_v;         // Store Set valid & confident (blocks matching unknown-address stores)
    logic [SSIDW-1:0] ssid;
    logic            replay;
    logic            spec_w;
    logic [PRFW-1:0] spec_preg;
    logic [7:0]      pc8;
    logic [ROBW-1:0] rob_idx;      // carried so lp_rawq avoids 24:1 ldq_q mux on can_spec / port_kill / port_din
    logic            rob_flag;
    logic [MDPW-1:0] mdp;
    logic            rawq_v;
    logic [RAWQW-1:0] rawq_idx;
  } lp_pl12_t;

  // A1 Scheme A + W12: STA L1 -> L2 pipeline register (dead vaddr[63:0] & replay pruned; VA lives in c2_lsu_va_q)
  typedef struct packed {
    logic            v;
    logic [SQW-1:0]  stq;
    logic [2:0]      phys;
    logic            ma;
    logic [2:0]      func3;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
  } lp_ps12_t;

  // L2a -> L2b pipeline register (STLF confirm; latch-killed on !l2a_kill, dead epoch/wcb_fwd/wcb_slot pruned)
  typedef struct packed {
    logic            v;
    logic [LQW-1:0]  ldq;
    logic [SQW-1:0]  cand;
    logic [PA_BITS-1:0]  paddr;
    logic [PA_ADJ_W-1:0] paddr_p1;
    logic [PA_ADJ_W-1:0] paddr_m1;
    logic [11:0]     voff;
    logic [2:0]      func3;
  } lp_pl2b_t;

  // one L1 slot of this cycle
  typedef struct packed {
    logic            v;
    logic            replay;
    logic            need_tlb;
    logic [2:0]      phys;         // A1 Scheme A: pre-assigned physical DTLB port for Cycle-2 lookup
    logic            ma;           // A1 Scheme A: misaligned load detected at C1 AGU
    logic            utag_replayed;// A1 Scheme A: 1 after utag way-mispredict replay -> bypass utag on retry
    logic [LQW-1:0]  ldq;
    logic [XLEN_BITS-1:0] vaddr;
    logic [2:0]      func3;
    logic [SQW-1:0]  snap_idx;
    logic            snap_flag;
    logic            pa_v;         // replay with a known physical address
    logic [PA_BITS-1:0] paddr_reg;
    logic            mmio_reg;
    logic            lrsc;         // LR (new load: from the AGU, replay: from the entry)
    logic [EPW-1:0]  epoch;        // pre-launch RQ epoch (avoids 24:1 mux on epoch_nx)
    logic            ss_v;         // Store Set valid & confident
    logic [SSIDW-1:0] ssid;
    logic [PRFW-1:0] dest;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic            no_l1_spec;
    logic [7:0]      pc8;
    logic [MDPW-1:0] mdp;
    logic            rawq_v;
    logic [RAWQW-1:0] rawq_idx;
  } lp_l1in_t;

  // pre-registered immutable RQ payload stored in each replay register
  typedef struct packed {
    logic [XLEN_BITS-1:0] vaddr;
    logic [2:0]      func3;
    logic [SQW-1:0]  snap_idx;
    logic            snap_flag;
    logic            pa_v;
    logic [PA_BITS-1:0] paddr;
    logic            mmio;
    logic            lrsc;
    logic [EPW-1:0]  epoch;
    logic            ss_v;
    logic [SSIDW-1:0] ssid;
    logic [PRFW-1:0] dest_preg;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic            no_l1_spec;
    logic            utag_replayed;
    logic [MDPW-1:0] mdp;
    logic            rawq_v;
    logic [RAWQW-1:0] rawq_idx;
  } lp_rp_ent_t;

  // DTLB result of one L1 slot
  typedef struct packed {
    logic            hit;
    logic            pf;
    logic               ma;
    logic [PA_BITS-1:0] paddr;
    logic            mmio;
    logic            pa_ovf;
  } lp_tl_t;

  typedef struct packed {   // load AGU arrival (port i); ldq indexes lp_ldmeta[64]
    logic            v;
    // the AGU holds a uop (killed by a flush / mispredict or not): the replay allocation looks at this
    logic            occ;
    logic [LMW-1:0]  ldq;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [XLEN_BITS-1:0] vaddr;
    logic [PRFW-1:0] dest;
    logic [2:0]      func3;
    logic [SQW-1:0]  snap_idx;
    logic            snap_flag;
    logic            lr;
  } lp_agu_ld_t;

  typedef struct packed {   // STA AGU arrival (port i)
    logic            v;
    logic            occ;           // (as lp_agu_ld_t)
    logic [SQW-1:0]  stq;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [XLEN_BITS-1:0] vaddr;
    logic [PRFW-1:0] dest;
    logic [2:0]      func3;
    logic            sc;
  } lp_agu_st_t;

  typedef struct packed {   // STD write
    logic            v;
    logic [SQW-1:0]  stq;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [XLEN_BITS-1:0] data;
  } lp_std_t;

  // dispatch allocation (one slot); ldq indexes lp_ldmeta[64]
  typedef struct packed {
    logic            v;
    logic [LMW-1:0]  ldq;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [MDPW-1:0] mdp;          // Store Set index of the load PC
    logic [31:0]     pc;
    logic            ss_v;         // Store Set active (v && conf >= 8) read at dispatch
    logic [SSIDW-1:0] ssid;
  } lp_dis_ld_t;

  // Dispatch-to-AGU load metadata entry (lp_ldmeta[64]: allocated at dispatch, freed at L1 AGU)
  typedef struct packed {
    logic            v;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [31:0]     pc;
    logic [MDPW-1:0] mdp;
    logic            ss_v;
    logic [SSIDW-1:0] ssid;
  } lp_ldmeta_t;

  // Sidecar RAW violation check entry (lp_rawq[64]: allocated at L2a on speculative load, S3b 18b PA hash + 8b mask)
  typedef struct packed {
    logic            v;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [S3B_RAWQ_HW-1:0] pa_h;
    logic [7:0]      bmask;
    logic [SQW-1:0]  snap_idx;
    logic            snap_flag;
    logic [SQW:0]    spec_lo_tag;
    logic [MDPW-1:0] mdp;
    logic            vio;
    logic [MDPW-1:0] vio_smdp;
  } lp_rawq_t;

  // RAW violation flush_self request per STA port (to exu_ctrl -> ROB)
  typedef struct packed {
    logic            valid;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
  } lp_vio_req_t;

  typedef struct packed {
    logic            v;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [2:0]      func3;
    logic [MDPW-1:0] mdp;          // Store Set index of the store PC
    logic            ss_v;         // Store Set valid read at dispatch
    logic [SSIDW-1:0] ssid;
  } lp_dis_st_t;

  // 1-cycle registered post-DTLB hashed-PA violation check entry (one per STA port, S3b compressed)
  typedef struct packed {
    logic            v;
    logic [SQW-1:0]  stq;
    logic [SQ-1:0]   stq_oh;       // pre-decoded 1 << stq (cuts 6->64 decode in lp_ms sc_v)
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [S3B_RAWQ_HW-1:0] pa_h;  // S3b: {s3b_ppn_h9_rot(PA[35:12]), PA[11:3]}
    logic [7:0]      bmask;        // S3b: pre-decoded 8-bit byte mask inside 8B doubleword
    logic [MDPW-1:0] mdp;          // store PC hash index (for Store Set training on violation)
  } lp_sta_chk_t;

  // Slim STQ entry view exported by lp_stq_ent -> lp_core (C2 STA event broadcast; drops unused C1/adj fields)
  typedef struct packed {
    logic                 va_v;
    logic [11:0]          voff;
    logic [1:0]           f3_lo;
    logic                 pa_v;
    logic [PA_BITS-1:0]   paddr;
    logic                 data_v;
    logic                 hold_sc;      // lrsc && !sc_pass
    logic                 suppress;
    logic [XLEN_BITS-1:0] data;
  } lp_stq_vw_t;

  // W12: Compact C1 VA-arrival STA broadcast view (~41b vs 208b; pa_v==0 -> never carries PA/data)
  typedef struct packed {
    logic            v;
    logic [SQW-1:0]  stq;
    logic            va_v;
    logic [11:0]     voff;
    logic [8:0]      voff_p1;
    logic [8:0]      voff_m1;
    logic [1:0]      f3_lo;
    logic            suppress;
  } lp_sta_c1_t;

  // C2 PA-resolution STA broadcast view (full PA/data payload for STLF confirm)
  typedef struct packed {
    logic                v;
    logic [SQW-1:0]      stq;
    logic                va_v;
    logic [11:0]         voff;
    logic [8:0]          voff_p1;      // precomputed voff[11:3] + 1 before sta_c2_q FF (cuts 48x 9b adders in lp_wk)
    logic [8:0]          voff_m1;      // precomputed voff[11:3] - 1 before sta_c2_q FF
    logic [1:0]          f3_lo;
    logic                pa_v;
    logic [PA_BITS-1:0]  paddr;
    logic [PA_ADJ_W-1:0] paddr_p1;     // precomputed paddr[PA_BITS-1:3] + 1 before sta_c2_q FF
    logic [PA_ADJ_W-1:0] paddr_m1;     // precomputed paddr[PA_BITS-1:3] - 1 before sta_c2_q FF
    logic                data_v;
    logic                hold_sc;      // lrsc && !sc_pass
    logic                suppress;
    logic [XLEN_BITS-1:0] data;
  } lp_sta_c2_t;

  // Shared WBP bank/class counts & payload slices (lp_ldq <-> lp_wb <-> lp_wb_wbp)
  localparam int WBP_NBANK = FPRF_WR_BANK_NUM + PRF_BANK_NUM;
  localparam int WBP_NCLS  = WBP_NBANK + 1;

  typedef struct packed {
    logic [PRFW-1:0] dest;
    logic            de;
  } lp_wb_dst_t;

  typedef struct packed {
    logic [XLEN_BITS-1:0] res;
    logic [2:0]           func3;
    logic [2:0]           raw_off;
    logic                 res_raw;
  } lp_wb_res_t;

  typedef struct packed {
    logic                 lr_ok;
    logic [PA_BITS-1:0]   paddr;
    logic [ROBW-1:0]      rob_idx;
    logic                 rob_flag;
  } lp_wb_lr_t;

  // Track 5B: 1-entry oldest-wins non-canonical Sv39 VA sidecar for STQ[64] (replaces 64x25b va_ext_q = 1,600 FFs
  // with 64x2b flags + 1x32b sidecar = 160 FFs, net -1,440 FFs; 100% lossless mtval/stval + BARE va_hi_nz:
  // any non-canonical store in STQ is guaranteed to trap in both Sv39 and PA36-Bare if it reaches ROB head).
  typedef struct packed {
    logic                  v;
    logic [SQW-1:0]        idx;
    logic [XLEN_BITS-1:39] ext;
  } lp_stq_nc_t;

  function automatic logic [XLEN_BITS-1:0] stq_unpack_va(
    input logic [40:0]    va41,
    input logic [SQW-1:0] stq_idx,
    input lp_stq_nc_t     nc
  );
    logic [38:0]           va39;
    logic                  va_nc, va_hi_nz, hit;
    logic [XLEN_BITS-1:39] ext;
    va39     = va41[38:0];
    va_nc    = va41[39];
    va_hi_nz = va41[40];
    hit      = nc.v && (nc.idx == stq_idx);
    ext      = !va_nc ? {25{va39[38]}} : (hit ? nc.ext : {24'd0, va_hi_nz});
    return {ext, va39};
  endfunction

  // STQ entry registers (read ports: CAM, L2 confirm, write-back, Micro-WCB enqueue)
  // NOTE: core_tb.cpp unpacks va_v..rob_flag from LSB; keep new fields at the MSB (above va_v).
  typedef struct packed {
    logic            ma;           // address-misaligned fault (cause=6; above va_v so core_tb bit offsets stay fixed)
    logic            ss_v;         // Store Set valid read at dispatch
    logic [SSIDW-1:0] ssid;
    logic [MDPW-1:0] mdp;          // Store Set index of the store PC
    logic            va_v, pa_v, data_v, pf, mmio, lrsc, sc_pass, suppress;
    logic            trp, wbp, wbd, cmt, mmw, done;
    logic [XLEN_BITS-1:0] vaddr;
    logic [PA_BITS-1:0]   paddr;
    logic [XLEN_BITS-1:0] data;
    logic [2:0]      func3;
    logic [PRFW-1:0] dest_preg;
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
  } lp_stq_t;

  // Post-commit Micro-WCB entry state (Opt-4B)
  typedef enum logic [1:0] {
    WCB_INVALID  = 2'd0,
    WCB_VALID    = 2'd1,
    WCB_INFLIGHT = 2'd2
  } lp_wcb_st_t;

  // ReplayQueue[24] entry registers visible to the glue (write-back, MMIO, wake, L2a)
  typedef struct packed {
    logic [ROBW-1:0] rob_idx;
    logic            rob_flag;
    logic [PRFW-1:0] dest_preg;
    logic [2:0]      func3;
    logic [XLEN_BITS-1:0] vaddr;
    logic            pa_v;
    logic [PA_BITS-1:0] paddr;
    logic               mmio, pf, ma, lrsc;
    logic [XLEN_BITS-1:0] result;
    logic [SQW-1:0]  snap_idx;
    logic            snap_flag;
    logic [2:0]      rcause;
    logic [SQW-1:0]  blk;
    logic [RWW-1:0]  rwait;
    logic [1:0]      rtype;
    logic [EPW-1:0]  epoch;
    logic            ss_v;         // Store Set valid & confident read at dispatch
    logic [SSIDW-1:0] ssid;
    logic            mdp_blk;      // blocked on an unknown-address store by Store Set (awaiting confirm feedback)
    logic            rawq_v;       // owns a sidecar RawQueue entry from an earlier L2a pass
    logic [RAWQW-1:0] rawq_idx;    // sidecar RawQueue index
    logic [MDPW-1:0] mdp;          // Store Set index of the load PC
    logic [31:0]     pc;
    // parked on doomed polling replay (RC_TLB / MSHR miss): skip L1 spec wake until filled
    logic            no_l1_spec;
    // A1 Scheme A: 1 after a utag way-mispredict replay -> bypass utag on retry (zero livelock)
    logic            utag_replayed;
    // 1 = result holds unextracted raw 64b data (offset in rwait[OW-1:0], extracted in lp_wb)
    logic            res_raw;
  } lp_ldq_t;

  // ---- helpers ----
  // number of older stores of a load: distance (snapshot tag, head tag) on the 2N tag ring, clipped to the STQ count
  function automatic logic [CNTW-1:0] older_cnt(input logic snap_flag, input logic [SQW-1:0] snap_idx,
                                                input logic head_flag, input logic [SQW-1:0] head,
                                                input logic [CNTW-1:0] count);
    logic [SQW:0] d;
    d = {snap_flag, snap_idx} - {head_flag, head};
    return (CNTW'(d) > count) ? count : CNTW'(d);
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */  // func3[2] (sign) does not change the size
  function automatic logic [12:0] ld_width13(input logic [2:0] func3);   // access size in bytes (1, 2, 4, 8)
    case (func3[1:0])
      2'b00:   return 13'd1;
      2'b01:   return 13'd2;
      2'b10:   return 13'd4;
      default: return 13'd8;
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off UNUSEDSIGNAL */  // f3[2] (sign) does not change access width
  function automatic logic [7:0] byte_mask8(input logic [2:0] off3, input logic [2:0] f3);
    logic [7:0] wmask;
    case (f3[1:0])
      2'b00:   wmask = 8'h01;
      2'b01:   wmask = 8'h03;
      2'b10:   wmask = 8'h0F;
      default: wmask = 8'hFF;
    endcase
    return wmask << off3;
  endfunction

  function automatic logic [14:0] byte_mask15(input logic [2:0] off3, input logic [2:0] f3);
    logic [7:0] wmask;
    case (f3[1:0])
      2'b00:   wmask = 8'h01;
      2'b01:   wmask = 8'h03;
      2'b10:   wmask = 8'h0F;
      default: wmask = 8'hFF;
    endcase
    return 15'(wmask) << off3;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // relation of load [lo, lo+lw) and store [so, so+sw) on W address bits (W=12 or 32, no wrap):
  //   0 = disjoint, 1 = store covers load, 2 = partial overlap.
  // Uses 8-byte block split + 3 parallel upper equality checks + 15-bit byte-mask bit logic (zero signed adders).
  /* verilator lint_off UNUSEDSIGNAL */  // func3[2] (sign) does not change the size
  function automatic logic rel_ovl(input logic eq0, input logic s_is_l1, input logic l_is_s1,
                                   input logic [2:0] lo3, input logic [2:0] lf, input logic [2:0] so3,
                                   input logic [2:0] sf);   // the ranges overlap (rel != 0)
    logic [14:0] lm, sm;
    logic        c0, c1, cm;
    lm = byte_mask15(lo3, lf);
    sm = byte_mask15(so3, sf);
    c0 = |(lm & sm);                     // same 8-byte block
    c1 = |(lm[14:8] & sm[6:0]);          // store block one higher
    cm = |(lm[6:0]  & sm[14:8]);         // store block one lower
    return (eq0 && c0) || (s_is_l1 && c1) || (l_is_s1 && cm);
  endfunction

  function automatic logic [1:0] rel_tail(input logic eq0, input logic s_is_l1, input logic l_is_s1,
                                          input logic [2:0] lo3, input logic [2:0] lf, input logic [2:0] so3,
                                          input logic [2:0] sf);
    logic [14:0] lm, sm;
    logic        cov0, covm, cov, c0, c1, cm, ovl;
    lm   = byte_mask15(lo3, lf);
    sm   = byte_mask15(so3, sf);
    cov0 = !(|(lm & ~sm));
    covm = !(|(lm & ~{8'd0, sm[14:8]}));
    cov  = (eq0 && cov0) || (l_is_s1 && covm);
    c0   = |(lm & sm);
    c1   = |(lm[14:8] & sm[6:0]);
    cm   = |(lm[6:0]  & sm[14:8]);
    ovl  = (eq0 && c0) || (s_is_l1 && c1) || (l_is_s1 && cm);
    if (cov)       return 2'd1;
    else if (!ovl) return 2'd0;
    else           return 2'd2;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [1:0] rel12(input logic [11:0] lo, input logic [2:0] lf, input logic [11:0] so,
                                       input logic [2:0] sf);
    logic [8:0] ul, us, us_p, us_m;
    logic       eq0, s_is_l1, l_is_s1;
    ul      = lo[11:3];
    us      = so[11:3];
    us_p    = us + 9'd1;
    us_m    = us - 9'd1;
    eq0     = (ul == us);
    s_is_l1 = (ul == us_m) && (us != 9'd0);
    l_is_s1 = (ul == us_p) && !(&us);
    return rel_tail(eq0, s_is_l1, l_is_s1, lo[2:0], lf, so[2:0], sf);
  endfunction

  // Zero-adder 12-bit overlap-only checks using precomputed voff[11:3] +/- 1 (store-side or load-side)
  function automatic logic rel12_ovl_pre_s(input logic [11:0] lo, input logic [2:0] lf,
                                           input logic [11:0] so, input logic [8:0] so_p1,
                                           input logic [8:0] so_m1, input logic [2:0] sf);
    logic [8:0] ul, us;
    logic       eq0, s_is_l1, l_is_s1;
    ul      = lo[11:3];
    us      = so[11:3];
    eq0     = (ul == us);
    s_is_l1 = (ul == so_m1) && (us != 9'd0);
    l_is_s1 = (ul == so_p1) && !(&us);
    return rel_ovl(eq0, s_is_l1, l_is_s1, lo[2:0], lf, so[2:0], sf);
  endfunction

  function automatic logic rel12_ovl_pre_l(input logic [11:0] lo, input logic [8:0] lo_p1,
                                           input logic [8:0] lo_m1, input logic [2:0] lf,
                                           input logic [11:0] so, input logic [2:0] sf);
    logic [8:0] ul, us;
    logic       eq0, s_is_l1, l_is_s1;
    ul      = lo[11:3];
    us      = so[11:3];
    eq0     = (ul == us);
    s_is_l1 = (us == lo_p1) && !(&ul);
    l_is_s1 = (us == lo_m1) && (ul != 9'd0);
    return rel_ovl(eq0, s_is_l1, l_is_s1, lo[2:0], lf, so[2:0], sf);
  endfunction

  // STLF confirm result: 0 no address yet (stay), 1 replay, 2 hold, 3 data missing, 4 forward
  typedef enum logic [2:0] {CF_NOADDR = 3'd0, CF_REPLAY, CF_HOLD, CF_DATA, CF_FWD} lp_conf_t;

  // Zero-adder PA range-compare variants using pre-registered paddr[PA_BITS-1:3] +/- 1
  // (from store side in lp_wk or load side in lp_l2)
  function automatic logic [1:0] rel32_pre_s(input logic [PA_BITS-1:0] lo, input logic [2:0] lf,
                                             input logic [PA_BITS-1:0] so, input logic [PA_ADJ_W-1:0] so_p1,
                                             input logic [PA_ADJ_W-1:0] so_m1, input logic [2:0] sf);
    logic [PA_ADJ_W-1:0] ul, us;
    logic                eq0, s_is_l1, l_is_s1;
    ul      = lo[PA_BITS-1:3];
    us      = so[PA_BITS-1:3];
    eq0     = (ul == us);
    s_is_l1 = (ul == so_m1) && (us != '0);
    l_is_s1 = (ul == so_p1) && !(&us);
    return rel_tail(eq0, s_is_l1, l_is_s1, lo[2:0], lf, so[2:0], sf);
  endfunction

  // Overlap-only fast variant of rel32_pre_s (equivalent to rel32_pre_s(...) != 2'd0, skips unused cov logic)
  function automatic logic rel32_ovl_pre_s(input logic [PA_BITS-1:0] lo, input logic [2:0] lf,
                                           input logic [PA_BITS-1:0] so, input logic [PA_ADJ_W-1:0] so_p1,
                                           input logic [PA_ADJ_W-1:0] so_m1, input logic [2:0] sf);
    logic [PA_ADJ_W-1:0] ul, us;
    logic                eq0, s_is_l1, l_is_s1;
    ul      = lo[PA_BITS-1:3];
    us      = so[PA_BITS-1:3];
    eq0     = (ul == us);
    s_is_l1 = (ul == so_m1) && (us != '0);
    l_is_s1 = (ul == so_p1) && !(&us);
    return rel_ovl(eq0, s_is_l1, l_is_s1, lo[2:0], lf, so[2:0], sf);
  endfunction

  function automatic logic [1:0] rel32_pre_l(input logic [PA_BITS-1:0] lo, input logic [PA_ADJ_W-1:0] lo_p1,
                                             input logic [PA_ADJ_W-1:0] lo_m1, input logic [2:0] lf,
                                             input logic [PA_BITS-1:0] so, input logic [2:0] sf);
    logic [PA_ADJ_W-1:0] ul, us;
    logic                eq0, s_is_l1, l_is_s1;
    ul      = lo[PA_BITS-1:3];
    us      = so[PA_BITS-1:3];
    eq0     = (ul == us);
    s_is_l1 = (us == lo_p1) && !(&ul);
    l_is_s1 = (us == lo_m1) && (ul != '0);
    return rel_tail(eq0, s_is_l1, l_is_s1, lo[2:0], lf, so[2:0], sf);
  endfunction

  function automatic lp_conf_t stlf_confirm_pre_s(input logic [11:0] lvoff, input logic [PA_BITS-1:0] lpaddr,
                                                  input logic [2:0] lf, input logic alive, input logic s_suppress,
                                                  input logic s_va_v, input logic [11:0] s_voff, input logic s_pa_v,
                                                  input logic [PA_BITS-1:0] s_paddr,
                                                  input logic [PA_ADJ_W-1:0] s_paddr_p1,
                                                  input logic [PA_ADJ_W-1:0] s_paddr_m1,
                                                  input logic [2:0] sf, input logic s_data_v, input logic s_hold_sc);
    logic [1:0] r;
    if (!alive || s_suppress) return CF_REPLAY;
    if (!s_va_v) return CF_NOADDR;
    if (!s_pa_v) begin
      if (rel12(lvoff, lf, s_voff, sf) == 2'd0) return CF_REPLAY;
      return CF_NOADDR;
    end
    r = rel32_pre_s(lpaddr, lf, s_paddr, s_paddr_p1, s_paddr_m1, sf);
    if (r == 2'd0) return CF_REPLAY;
    if (r == 2'd2) return CF_HOLD;
    if (!s_data_v) return CF_DATA;
    if (s_hold_sc) return CF_HOLD;
    return CF_FWD;
  endfunction

  function automatic lp_conf_t stlf_confirm_pre_s_voff(input logic [11:0] lvoff, input logic [PA_BITS-1:0] lpaddr,
                                                       input logic [2:0] lf, input logic alive, input logic s_suppress,
                                                       input logic s_va_v, input logic [11:0] s_voff,
                                                       input logic [8:0] s_voff_p1, input logic [8:0] s_voff_m1,
                                                       input logic s_pa_v, input logic [PA_BITS-1:0] s_paddr,
                                                       input logic [PA_ADJ_W-1:0] s_paddr_p1,
                                                       input logic [PA_ADJ_W-1:0] s_paddr_m1,
                                                       input logic [2:0] sf, input logic s_data_v,
                                                       input logic s_hold_sc);
    logic [1:0] r;
    if (!alive || s_suppress) return CF_REPLAY;
    if (!s_va_v) return CF_NOADDR;
    if (!s_pa_v) begin
      if (!rel12_ovl_pre_s(lvoff, lf, s_voff, s_voff_p1, s_voff_m1, sf)) return CF_REPLAY;
      return CF_NOADDR;
    end
    r = rel32_pre_s(lpaddr, lf, s_paddr, s_paddr_p1, s_paddr_m1, sf);
    if (r == 2'd0) return CF_REPLAY;
    if (r == 2'd2) return CF_HOLD;
    if (!s_data_v) return CF_DATA;
    if (s_hold_sc) return CF_HOLD;
    return CF_FWD;
  endfunction

  function automatic lp_conf_t stlf_confirm_pre_l(input logic [11:0] lvoff, input logic [PA_BITS-1:0] lpaddr,
                                                  input logic [PA_ADJ_W-1:0] lpaddr_p1,
                                                  input logic [PA_ADJ_W-1:0] lpaddr_m1,
                                                  input logic [2:0] lf, input logic alive, input logic s_suppress,
                                                  input logic s_va_v, input logic [11:0] s_voff, input logic s_pa_v,
                                                  input logic [PA_BITS-1:0] s_paddr, input logic [2:0] sf,
                                                  input logic s_data_v, input logic s_hold_sc);
    logic [1:0] r;
    if (!alive || s_suppress) return CF_REPLAY;
    if (!s_va_v) return CF_NOADDR;
    if (!s_pa_v) begin
      if (!rel12_ovl_pre_l(lvoff, lpaddr_p1[8:0], lpaddr_m1[8:0], lf, s_voff, sf)) return CF_REPLAY;
      return CF_NOADDR;
    end
    r = rel32_pre_l(lpaddr, lpaddr_p1, lpaddr_m1, lf, s_paddr, sf);
    if (r == 2'd0) return CF_REPLAY;
    if (r == 2'd2) return CF_HOLD;
    if (!s_data_v) return CF_DATA;
    if (s_hold_sc) return CF_HOLD;
    return CF_FWD;
  endfunction

  // ---- MemUtils.h ----
  // data word of the LSU: XLEN bits.  Offsets inside it are OW bits, a store strobe has SW + 1 bits (the last one:
  // the first byte of the next data word, for a half-word at the last offset: conflict checks only).
  localparam int XW = XLEN_BITS;
  localparam int HW = XLEN_BITS / 2;
  localparam int SW = XLEN_BITS / 8;
  localparam int OW = $clog2(SW);

  function automatic logic [XW-1:0] extract_data(input logic [XW-1:0] raw, input logic [OW-1:0] off,
                                                 input logic [2:0] f3);
    logic [XW-1:0] sh, r;
    sh = raw >> {off, 3'b000};
    case (f3[1:0])
      2'b00:   r = f3[2] ? XW'(sh[7:0]) : XW'($signed(sh[7:0]));
      2'b01:   r = f3[2] ? XW'(sh[15:0]) : XW'($signed(sh[15:0]));
      2'b10:   r = (XW == 32) ? sh : f3[2] ? XW'(sh[HW-1:0]) : XW'($signed(sh[HW-1:0]));   // rv64: lw sign / lwu zero
      default: r = sh;                                                    // ld (rv64)
    endcase
    return r;
  endfunction

  function automatic logic [SW:0] store_strb(input logic [OW-1:0] off, input logic [1:0] f3);
    case (f3)
      2'b00:   return (SW + 1)'(1) << off;
      2'b01:   return (SW + 1)'(3) << off;
      2'b10:   return (SW + 1)'(15) << (XW == 64 ? off : OW'(0));
      default: return (XW == 64) ? (SW + 1)'(8'hFF) : (SW + 1)'(0);   // sd (rv64)
    endcase
  endfunction

  function automatic logic [XW-1:0] align_store_data(input logic [XW-1:0] data, input logic [OW-1:0] off,
                                                     input logic [1:0] f3);
    logic [XW-1:0] b, h, w;
    b = XW'(data[7:0]) << {off, 3'b000};
    h = XW'(data[15:0]) << {off, 3'b000};
    w = XW'(data[HW-1:0]) << {off, 3'b000};
    case (f3)
      2'b00:   return b;
      2'b01:   return h;
      2'b10:   return (XW == 64) ? w : data;
      default: return (XW == 64) ? data : '0;
    endcase
  endfunction

  // S3a: 6-bit XOR fold of 24-bit PPN (matches trace-model s3a_ppn_h6)
  function automatic logic [S3A_PPN_HW-1:0] s3a_ppn_h6(input logic [PPN_BITS-1:0] ppn);
    return ppn[5:0] ^ ppn[11:6] ^ ppn[17:12] ^ ppn[23:18];
  endfunction

  // A1-v2: 5-bit XOR fold of 24-bit PPN for 32-bit Sv39 synonym guard mask (matches trace-model s3a_ppn_h5)
  function automatic logic [S3A_PPN_H5W-1:0] s3a_ppn_h5(input logic [PPN_BITS-1:0] ppn);
    return ppn[4:0] ^ ppn[9:5] ^ ppn[14:10] ^ ppn[19:15] ^ {1'b0, ppn[23:20]};
  endfunction

  // S3b: 9-bit rotated XOR fold of 24-bit PPN (breaks 2^9+1 stride collisions; matches trace-model s3b_ppn_h9_rot)
  function automatic logic [8:0] s3b_ppn_h9_rot(input logic [PPN_BITS-1:0] ppn);
    logic [8:0] c0, c1, c2;
    c0 = ppn[8:0];
    c1 = {ppn[14:9], ppn[17:15]};
    c2 = {ppn[20:18], 3'b000, ppn[23:21]};
    return c0 ^ c1 ^ c2;
  endfunction

  // S3b: 18-bit compressed PA hash = {9b rotated XOR-PPN, 9b PA[11:3]} (matches trace-model s3b_rawq_hash18)
  /* verilator lint_off UNUSEDSIGNAL */  // paddr[2:0] handled separately by byte_mask8
  function automatic logic [S3B_RAWQ_HW-1:0] s3b_rawq_hash18(input logic [PA_BITS-1:0] paddr);
    return {s3b_ppn_h9_rot(paddr[PA_BITS-1:12]), paddr[11:3]};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Natural alignment check for loads/stores/AMOs (func3[1:0]: 0=1B, 1=2B, 2=4B, 3=8B)
  function automatic logic is_addr_misaligned(input logic [2:0] va_lo, input logic [1:0] f3_lo);
    case (f3_lo)
      2'b01:   return va_lo[0];
      2'b10:   return |va_lo[1:0];
      2'b11:   return |va_lo[2:0];
      default: return 1'b0;
    endcase
  endfunction

  // MMIO = every address outside the cacheable windows (mmio_address_map.h simulator_is_mmio_addr)
  function automatic logic is_mmio_addr(input logic [PA_BITS-1:0] a);
    logic cacheable;
    cacheable = (a >= PA_BITS'(SIM_CACHE_ADDR_1_MIN) && a < PA_BITS'(SIM_CACHE_ADDR_1_MAX)) ||
                (a >= PA_BITS'(SIM_CACHE_ADDR_2_MIN));   // DDR up to the end of the PA_BITS space
    return !cacheable;
  endfunction

  // ring helpers: rotate a slot-ordered vector so that bit 0 is slot `sh` / and back
  function automatic logic [63:0] rotr64(input logic [63:0] v, input logic [5:0] sh);
    return 64'({v, v} >> sh);
  endfunction
  function automatic logic [63:0] rotl64(input logic [63:0] v, input logic [5:0] sh);
    return rotr64(v, 6'(-sh));
  endfunction

endpackage
`default_nettype wire
