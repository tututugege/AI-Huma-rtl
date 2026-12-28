// Ref: back-end/Dispatch.cpp  class Dispatch (types shared by the dispatch_* modules)
`default_nettype none
package dis_pkg;
  import ttg_cfg_pkg::*;

  // ---- geometry (all derived from ttg_cfg_pkg / reference config.h) -----------------------------
  localparam int NUM_SLOTS = DECODE_WIDTH;                  // dispatch lanes == decode lanes
  // issue queues (the numbering of dis2iss / iss2dis): IQ_MEM is physically split into IQ_LD0 + IQ_LD1 + IQ_STA
  localparam int IQ_NUM  = 7;
  localparam int IQ_INT  = 0;
  localparam int IQ_LD0  = 1;
  localparam int IQ_LD1  = 2;
  localparam int IQ_STA  = 3;
  localparam int IQ_STD  = 4;
  localparam int IQ_FP   = 5;
  localparam int IQ_INT1 = 6;                               // the second integer queue
  // kinds of uop an instruction is split into (dispatch_decompose): at most one uop of each kind per instruction;
  // LD steers to IQ_LD0/IQ_LD1, STA goes to IQ_STA (so even AMO.RMW sends <=1 uop per physical IQ)
  localparam int K_NUM = 6;
  localparam int K_INT = 0;
  localparam int K_LD  = 1;
  localparam int K_STA = 2;
  localparam int K_STD = 3;
  localparam int K_BR  = 4;
  localparam int K_FP  = 5;
  function automatic int dis_iq_enq_w(int q);
    case (q)
      IQ_INT:  return IQ_INT_ENQ_WIDTH;
      IQ_LD0:  return IQ_LD_ENQ_WIDTH;
      IQ_LD1:  return IQ_LD_ENQ_WIDTH;
      IQ_STA:  return IQ_STA_ENQ_WIDTH;
      IQ_STD:  return IQ_STD_ENQ_WIDTH;
      IQ_FP:   return FP_IQ_ENQ_WIDTH;
      default: return IQ_INT_ENQ_WIDTH;
    endcase
  endfunction
  function automatic int dis_max_iq_enq_w();
    int m = 0;
    for (int q = 0; q < IQ_NUM; q++) begin
      if (dis_iq_enq_w(q) > m) m = dis_iq_enq_w(q);
    end
    return m;
  endfunction
  localparam int IQ_PORTS = dis_max_iq_enq_w();             // active request ports per physical IQ (4)
  localparam int IQ_POS_W = $clog2(NUM_SLOTS);              // 1-bit per-IQ pre-fire rank (0..7)
  localparam int STQ_PORTS = MAX_STQ_DISPATCH_WIDTH;
  localparam int LDQ_PORTS = MAX_LDQ_DISPATCH_WIDTH;
  localparam int STQ_ACTIVE = (IQ_STD_ENQ_WIDTH < STQ_PORTS) ? IQ_STD_ENQ_WIDTH : STQ_PORTS;
  localparam int LDQ_ACTIVE = (IQ_MEM_ENQ_WIDTH < LDQ_PORTS) ? IQ_MEM_ENQ_WIDTH : LDQ_PORTS;
  localparam int STQ_FREE_W = $clog2(STQ_SIZE + 1);         // bit_width_for_count(STQ_SIZE + 1)
  localparam int LDQ_FREE_W = $clog2(LDQ_SIZE + 1);
  localparam int STQ_POS_W = STQ_IDX_WIDTH + 1;             // STQ ring position incl. wrap carry
  localparam int INT_IDX_W = $clog2(PRF_NUM);               // 8-bit INT preg index (0..255)
  localparam int FP_IDX_W  = $clog2(FPRF_NUM);              // 7-bit FP preg offset (0..95)
  // iss_awake already includes the LSU_LOAD_WB_WIDTH prf_awake channels at [0..LSU_LOAD_WB_WIDTH-1];
  // LSU drives 14 wake channels: [0..3] L1 spec, [4..7] L3, [8..11] L2b STLF / L2a fallback, [12..13] WBP.
  localparam int NUM_LSU_WAKE  = 3 * LSU_LDU_COUNT + 2;
  localparam int NUM_WAKE      = MAX_WAKEUP_PORTS + NUM_LSU_WAKE;
  localparam int NUM_WAKE_FP   = LSU_LOAD_WB_WIDTH + FPW_CH + NUM_LSU_WAKE; // drops INT-only MUL/DIV/ALU wake channels
  // the one definition of the InstType / UopType encodings and widths (rob_pkg, ren_pkg, isu_pkg, exu_ctrl_pkg,
  // exu_fu_pkg and prf refer to these; values are those of types.h / base_types.h)
  localparam int INST_TYPE_W = 5;                           // bit_width_for_count(20 InstType values)
  localparam int UOP_TYPE_W = 5;                            // bit_width_for_count(21 UopType values)
  localparam int CPLT_MASK_W = 3;                           // ROB_CPLT_MASK_WIDTH

  localparam logic [CPLT_MASK_W-1:0] CPLT_G0 = 3'b001;      // INT / LD completions
  localparam logic [CPLT_MASK_W-1:0] CPLT_G1 = 3'b010;      // BR / STA completions
  localparam logic [CPLT_MASK_W-1:0] CPLT_G2 = 3'b100;      // STD completions

  localparam logic [4:0] AMO_ADD  = 5'b00000;               // amo_op = funct7[6:2] (types.h AmoOp)
  localparam logic [4:0] AMO_SWAP = 5'b00001;
  localparam logic [4:0] AMO_LR   = 5'b00010;
  localparam logic [4:0] AMO_SC   = 5'b00011;
  localparam logic [4:0] AMO_XOR  = 5'b00100;
  localparam logic [4:0] AMO_OR   = 5'b01000;
  localparam logic [4:0] AMO_AND  = 5'b01100;
  localparam logic [4:0] AMO_MIN  = 5'b10000;
  localparam logic [4:0] AMO_MAX  = 5'b10100;
  localparam logic [4:0] AMO_MINU = 5'b11000;
  localparam logic [4:0] AMO_MAXU = 5'b11100;

  typedef enum logic [INST_TYPE_W-1:0] {
    INST_NOP = 5'd0, INST_JAL, INST_JALR, INST_ADD, INST_BR, INST_LOAD, INST_STORE, INST_CSR,
    INST_FENCE, INST_ECALL, INST_EBREAK, INST_WFI, INST_SFENCE_VMA, INST_FENCE_I, INST_MRET,
    INST_SRET, INST_MUL, INST_DIV, INST_AMO, INST_FPOP, INST_WRS_NTO, INST_SFENCE_INVAL
  } inst_type_e;

  typedef enum logic [UOP_TYPE_W-1:0] {
    UOP_JUMP = 5'd0, UOP_ADD, UOP_BR, UOP_LOAD, UOP_STA, UOP_STD, UOP_CSR, UOP_FENCE, UOP_ECALL,
    UOP_EBREAK, UOP_SFENCE_VMA, UOP_FENCE_I, UOP_MRET, UOP_SRET, UOP_MUL, UOP_DIV, UOP_WFI,
    UOP_FMA, UOP_FMISC, UOP_FDIV, UOP_I2F
  } uop_op_e;
  localparam int UOP_TYPE_NUM = int'(UOP_I2F) + 1;          // MAX_UOP_TYPE = 21 (F/D is always built)
  typedef logic [UOP_TYPE_NUM-1:0] uop_set_t;                // one bit per UopType (capability / ready masks)

  // capability mask of physical issue port p (config.h GLOBAL_ISSUE_PORT_CONFIG; ports 0..5 are the INT cluster, CSR
  // is hard-bound to port 0). The one copy of this table: isu_pkg::port_cap and exu_ctrl_pkg read it.
  function automatic uop_set_t issue_port_cap(int p);
    case (p)
      0: return uop_set_t'(OP_MASK_ALU | OP_MASK_MUL | OP_MASK_CSR);
      1: return uop_set_t'(OP_MASK_ALU | OP_MASK_DIV);
      2: return uop_set_t'(OP_MASK_ALU | OP_MASK_MUL | OP_MASK_I2F);
      3: return uop_set_t'(OP_MASK_ALU | OP_MASK_I2F);
      4, 5: return uop_set_t'(OP_MASK_ALU | OP_MASK_BR);
      default: begin
        // F/D ports (last): two FMA + MISC pipes, then a divide / square-root unit that also takes MISC
        if (p >= IQ_FP_PORT_BASE)
          return (p == ISSUE_WIDTH - 1) ? uop_set_t'(OP_MASK_FDIV | OP_MASK_FMISC)
                                        : uop_set_t'(OP_MASK_FMA | OP_MASK_FMISC);
        else if (p >= IQ_STD_PORT_BASE) return uop_set_t'(OP_MASK_STD);
        else if (p >= IQ_AGU_PORT_BASE + LSU_LDU_COUNT) return uop_set_t'(OP_MASK_STA);
        else if (p >= IQ_AGU_PORT_BASE + LSU_LDU_COUNT - LSU_AGU_SHARED) return uop_set_t'(OP_MASK_LD | OP_MASK_STA);
        else return uop_set_t'(OP_MASK_LD);
      end
    endcase
  endfunction

  // FpCls (Ref: base_types.h): which unit class an OP-FP / fused instruction needs
  localparam logic [2:0] FPC_NONE = 3'd0, FPC_FMA = 3'd1, FPC_FDIV = 3'd2, FPC_MISC = 3'd3, FPC_I2F = 3'd4;

  // Static instruction classification (is_load/is_store/is_CSR/decompose routing in the C++).
  typedef struct packed {
    logic is_load;     // LOAD or AMO.LR: needs an LDQ entry (AMO.RMW runs post-STQ in LSU lp_amo)
    logic is_store;    // STORE or any AMO except LR: needs an STQ entry (and an STA + STD uop)
    logic is_amo;
    logic is_amo_sc;
    logic to_int;      // has a uop for IQ_INT / IQ_INT1
    logic to_fp;       // has a uop for IQ_FP (FMA / FDIV / MISC)
    logic to_br;       // has a uop for K_BR (BR / JAL / JALR -> IQ_INT / IQ_INT1)
  } dis_class_t;

  // Pre-decoded static attributes registered in dispatch_inst_stage (computed from 0.05ns early ren2dis fields)
  typedef struct packed {
    dis_class_t             cls;
    logic                   is_csr_like;
    logic                   is_wfi;
    logic                   is_amo_rmw;
    logic                   is_amo_lr;
    logic                   is_plain_st;
    logic                   has_int;
    logic                   is_int_steer;
    logic                   int_fixed_q0;
    logic                   int_fixed_q1;
    logic                   br_src1_en;
    logic                   br_src2_en;
    logic                   dest_written;
    logic                   busy_set_en;
    logic                   fs_need;
    uop_op_e                int_op;
    uop_op_e                br_op;
    uop_op_e                fp_op;
    logic [CPLT_MASK_W-1:0] expect_mask;
  } dis_dec_t;

  // One renamed instruction as held in the dispatch register stage (RenDisIO::RenDisInst minus
  // perf/debug sidebands, dead is_rvc, dead diag_val[63:32], and pre-decoded fp_cls/me_elim).
  typedef struct packed {
    logic [31:0]               diag_val;
    logic [AREG_IDX_WIDTH-1:0] dest_areg;
    logic [AREG_IDX_WIDTH-1:0] src1_areg;
    logic [PRF_IDX_WIDTH-1:0]  dest_preg;
    logic [PRF_IDX_WIDTH-1:0]  src1_preg;
    logic [PRF_IDX_WIDTH-1:0]  src2_preg;
    logic [PRF_IDX_WIDTH-1:0]  src3_preg;     // F/D: third source of a fused multiply-add (valid while src3_en)
    logic                      dest_fp;       // F/D: the registers above are FP tags (FP_TAG_BASE+)
    logic                      src1_fp;
    logic                      src2_fp;
    logic                      src3_en;
    logic [FTQ_IDX_WIDTH-1:0]  ftq_idx;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                      ftq_is_last;
    inst_type_e                itype;
    logic                      dest_en;
    logic                      src1_en;
    logic                      src2_en;
    logic                      is_atomic;
    logic                      src1_is_pc;
    logic                      src2_is_imm;
    logic                      is_word;
    logic [2:0]                func3;
    logic [6:0]                func7;
    logic [31:0]               imm;
    logic [CSR_IDX_WIDTH-1:0]  csr_idx;
    logic                      page_fault_inst;
    logic                      pf_inst_hi;
    logic                      illegal_inst;
    logic [LSU_MDP_BITS-1:0]   mdp;
    logic [31:0]               pc;           // wait-table index of the PC (loads only use it)
    dis_dec_t                  dec;          // pre-decoded static control/op attributes
  } dis_inst_t;

  // Resources assigned to a slot in the allocation stage (ROB line slot, STQ/LDQ entries).
  typedef struct packed {
    logic [ROB_IDX_WIDTH-1:0]  rob_idx;
    logic                      rob_flag;
    logic [STQ_IDX_WIDTH-1:0]  stq_idx;
    logic                      stq_flag;
    logic [LDQ_IDX_WIDTH-1:0]  ldq_idx;
  } dis_res_t;

  // One micro-op as sent to an issue queue (DisIssIO::DisIssUop).
  typedef struct packed {
    logic [PRF_IDX_WIDTH-1:0]  dest_preg;
    logic [PRF_IDX_WIDTH-1:0]  src1_preg;
    logic [PRF_IDX_WIDTH-1:0]  src2_preg;
    logic [PRF_IDX_WIDTH-1:0]  src3_preg;
    logic [FTQ_IDX_WIDTH-1:0]  ftq_idx;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                      is_atomic;
    logic                      dest_en;
    logic                      src1_en;
    logic                      src2_en;
    logic                      src3_en;
    logic                      src1_busy;
    logic                      src2_busy;
    logic                      src3_busy;
    logic                      dest_fp;       // F/D domain bits: the register is in the FP file
    logic                      src1_fp;
    logic                      src2_fp;
    logic                      src1_is_pc;
    logic                      src2_is_imm;
    logic                      is_word;
    logic [2:0]                func3;
    logic [6:0]                func7;
    logic [31:0]               imm;
    logic [CSR_IDX_WIDTH-1:0]  csr_idx;
    logic [ROB_IDX_WIDTH-1:0]  rob_idx;
    logic [STQ_IDX_WIDTH-1:0]  stq_idx;
    logic                      stq_flag;
    logic [LDQ_IDX_WIDTH-1:0]  ldq_idx;
    logic                      rob_flag;
    uop_op_e                   op;
  } dis_iss_uop_t;

  localparam int DIS_ISS_UOP_W = $bits(dis_iss_uop_t);

  // One dispatched instruction as sent to the ROB (DisRobIO::DisRobUop, fields ROB actually consumes).
  typedef struct packed {
    logic [XLEN_BITS-1:0]        diag_val;
    logic [AREG_IDX_WIDTH-1:0]   dest_areg;
    logic [AREG_IDX_WIDTH-1:0]   src1_areg;
    logic                        dest_fp;
    logic                        fs_need;
    logic [FTQ_IDX_WIDTH-1:0]    ftq_idx;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                        ftq_is_last;
    logic [INST_TYPE_W-1:0]      itype;
    logic                        dest_en;
    logic                        is_amo_lr;
    logic [31:0]                 imm;
    logic [ROB_IDX_WIDTH-1:0]    rob_idx;
    logic [STQ_IDX_WIDTH-1:0]    stq_idx;
    logic                        stq_flag;
    logic [CPLT_MASK_W-1:0]      expect_mask;
    logic                        rob_flag;
    logic                        page_fault_inst;
    logic                        pf_inst_hi;
    logic                        illegal_inst;
  } dis_rob_uop_t;

  function automatic dis_class_t dis_classify(input inst_type_e t, input logic [4:0] amo_op,
                                              input logic [2:0] fp_cls);
    dis_class_t c;
    logic fpop;
    c.is_amo    = (t == INST_AMO);
    c.is_amo_sc = c.is_amo && (amo_op == AMO_SC);
    c.is_load   = (t == INST_LOAD) || (c.is_amo && (amo_op == AMO_LR));
    c.is_store  = (t == INST_STORE) || (c.is_amo && (amo_op != AMO_LR));
    c.to_br     = (t == INST_BR) || (t == INST_JAL) || (t == INST_JALR);
    fpop        = (t == INST_FPOP);
    c.to_fp     = fpop && (fp_cls != FPC_I2F);
    // integer -> FP moves / conversions are integer-queue uops (UOP_I2F); JAL/JALR are single-uop K_BR
    c.to_int    = (t != INST_BR) && (t != INST_JAL) && (t != INST_JALR) &&
                  (t != INST_LOAD) && (t != INST_STORE) && !c.is_amo && !c.to_fp;
    return c;
  endfunction

  // is_CSR(): CSR / MRET / ECALL / EBREAK dispatch only into an empty ROB and alone-first in the group
  function automatic logic dis_is_csr_like(input inst_type_e t);
    return (t == INST_CSR) || (t == INST_MRET) || (t == INST_ECALL) || (t == INST_EBREAK);
  endfunction

  // Packed 8-prefix monotone threshold matrix: ge[m][k] = ($countones(v[m:0]) >= k) for m=0..7, k=1..7.
  // Pure monotone (XOR-free) tree shared across all 8 prefixes in dispatch_lsu_alloc & dispatch_iq_alloc.
  typedef logic [7:0][7:1] dis_mono_ge8_t;

  function automatic dis_mono_ge8_t dis_mono_pfx_ge8(input logic [7:0] v);
    logic [2:1]    g01, g23, g45, g67;
    logic [3:1]    g012, g456;
    logic [4:1]    g0123, g4567;
    dis_mono_ge8_t r;
    g01[1]   = v[0] | v[1];
    g01[2]   = v[0] & v[1];
    g23[1]   = v[2] | v[3];
    g23[2]   = v[2] & v[3];
    g45[1]   = v[4] | v[5];
    g45[2]   = v[4] & v[5];
    g67[1]   = v[6] | v[7];
    g67[2]   = v[6] & v[7];

    g012[1]  = g01[1] | v[2];
    g012[2]  = g01[2] | (g01[1] & v[2]);
    g012[3]  = g01[2] & v[2];

    g0123[1] = g01[1] | g23[1];
    g0123[2] = g01[2] | g23[2] | (g01[1] & g23[1]);
    g0123[3] = (g01[2] & g23[1]) | (g01[1] & g23[2]);
    g0123[4] = g01[2] & g23[2];

    g456[1]  = g45[1] | v[6];
    g456[2]  = g45[2] | (g45[1] & v[6]);
    g456[3]  = g45[2] & v[6];

    g4567[1] = g45[1] | g67[1];
    g4567[2] = g45[2] | g67[2] | (g45[1] & g67[1]);
    g4567[3] = (g45[2] & g67[1]) | (g45[1] & g67[2]);
    g4567[4] = g45[2] & g67[2];

    r        = '0;
    r[0][1]  = v[0];
    r[1][2:1] = g01;
    r[2][3:1] = g012;
    r[3][4:1] = g0123;

    r[4][1]  = g0123[1] | v[4];
    r[4][2]  = g0123[2] | (g0123[1] & v[4]);
    r[4][3]  = g0123[3] | (g0123[2] & v[4]);
    r[4][4]  = g0123[4] | (g0123[3] & v[4]);
    r[4][5]  = g0123[4] & v[4];

    r[5][1]  = g0123[1] | g45[1];
    r[5][2]  = g0123[2] | (g0123[1] & g45[1]) | g45[2];
    r[5][3]  = g0123[3] | (g0123[2] & g45[1]) | (g0123[1] & g45[2]);
    r[5][4]  = g0123[4] | (g0123[3] & g45[1]) | (g0123[2] & g45[2]);
    r[5][5]  = (g0123[4] & g45[1]) | (g0123[3] & g45[2]);
    r[5][6]  = g0123[4] & g45[2];

    r[6][1]  = g0123[1] | g456[1];
    r[6][2]  = g0123[2] | (g0123[1] & g456[1]) | g456[2];
    r[6][3]  = g0123[3] | (g0123[2] & g456[1]) | (g0123[1] & g456[2]) | g456[3];
    r[6][4]  = g0123[4] | (g0123[3] & g456[1]) | (g0123[2] & g456[2]) | (g0123[1] & g456[3]);
    r[6][5]  = (g0123[4] & g456[1]) | (g0123[3] & g456[2]) | (g0123[2] & g456[3]);
    r[6][6]  = (g0123[4] & g456[2]) | (g0123[3] & g456[3]);
    r[6][7]  = g0123[4] & g456[3];

    r[7][1]  = g0123[1] | g4567[1];
    r[7][2]  = g0123[2] | (g0123[1] & g4567[1]) | g4567[2];
    r[7][3]  = g0123[3] | (g0123[2] & g4567[1]) | (g0123[1] & g4567[2]) | g4567[3];
    r[7][4]  = g0123[4] | (g0123[3] & g4567[1]) | (g0123[2] & g4567[2]) | (g0123[1] & g4567[3]) | g4567[4];
    r[7][5]  = (g0123[4] & g4567[1]) | (g0123[3] & g4567[2]) | (g0123[2] & g4567[3]) | (g0123[1] & g4567[4]);
    r[7][6]  = (g0123[4] & g4567[2]) | (g0123[3] & g4567[3]) | (g0123[2] & g4567[4]);
    r[7][7]  = (g0123[4] & g4567[3]) | (g0123[3] & g4567[4]);
    return r;
  endfunction

  // Pre-decode all static control/op bits from early ren2dis fields before dispatch_disbuf FFs.
  // H5c: flatten int_fixed_q0 / int_fixed_q1 / is_int_steer / is_csr_like directly from 5-bit itype
  // in parallel with int_op (no serial read-back through the 15-way int_op case).
  function automatic dis_dec_t dis_predecode(
    input inst_type_e               t,
    input logic [4:0]               amo_op,
    input logic [2:0]               fp_cls,
    input logic                     me_elim,
    input logic                     dest_en,
    input logic [AREG_IDX_WIDTH-1:0] dest_areg,
    input logic                     dest_fp,
    input logic                     src1_en,
    input logic                     src2_en,
    input logic                     src2_fp,
    input logic [CSR_IDX_WIDTH-1:0] csr_idx
  );
    dis_dec_t d;
    logic     is_jump;
    logic     t_is_steer;
    d.cls          = dis_classify(t, amo_op, fp_cls);
    d.is_csr_like  = dis_is_csr_like(t);
    d.is_wfi       = (t == INST_WFI);
    d.is_amo_lr    = (amo_op == AMO_LR);
    d.is_amo_rmw   = d.cls.is_amo && !d.is_amo_lr && !d.cls.is_amo_sc;
    d.is_plain_st  = (t == INST_STORE);
    d.has_int      = d.cls.to_int && !me_elim;
    case (t)
      INST_MUL:          d.int_op = UOP_MUL;
      INST_DIV:          d.int_op = UOP_DIV;
      INST_CSR:          d.int_op = UOP_CSR;
      INST_FENCE:        d.int_op = UOP_FENCE;
      INST_ECALL:        d.int_op = UOP_ECALL;
      INST_MRET:         d.int_op = UOP_MRET;
      INST_SRET:         d.int_op = UOP_SRET;
      INST_SFENCE_VMA:   d.int_op = UOP_SFENCE_VMA;
      INST_FENCE_I:      d.int_op = UOP_FENCE_I;
      INST_EBREAK:       d.int_op = UOP_EBREAK;
      INST_WFI:          d.int_op = UOP_WFI;
      INST_WRS_NTO:      d.int_op = UOP_ADD;
      INST_SFENCE_INVAL: d.int_op = UOP_FENCE;
      INST_FPOP:         d.int_op = UOP_I2F;
      default:           d.int_op = UOP_ADD;
    endcase
    d.int_fixed_q0 = (t == INST_CSR) || (t == INST_DIV);
    d.int_fixed_q1 = (t == INST_FPOP);
    t_is_steer     = (t != INST_BR) && (t != INST_JAL) && (t != INST_JALR) &&
                     (t != INST_LOAD) && (t != INST_STORE) && (t != INST_AMO) &&
                     (t != INST_CSR) && (t != INST_DIV) && (t != INST_FPOP);
    d.is_int_steer = !me_elim && t_is_steer;
    is_jump        = (t == INST_JAL) || (t == INST_JALR);
    d.br_op        = is_jump ? UOP_JUMP : UOP_BR;
    d.br_src1_en   = is_jump ? (t == INST_JALR) : src1_en;
    d.br_src2_en   = is_jump ? 1'b0 : src2_en;
    case (fp_cls)
      FPC_FDIV: d.fp_op = UOP_FDIV;
      FPC_MISC: d.fp_op = UOP_FMISC;
      default:  d.fp_op = UOP_FMA;
    endcase
    d.dest_written = dest_en && ((dest_areg != '0) || dest_fp) && !me_elim;
    d.busy_set_en  = dest_en && !me_elim;
    d.fs_need      = (t == INST_FPOP) ||
                     (t == INST_LOAD && dest_fp) ||
                     (t == INST_STORE && src2_fp) ||
                     (t == INST_CSR && csr_idx >= CSR_IDX_WIDTH'(1) && csr_idx <= CSR_IDX_WIDTH'(3));
    d.expect_mask  = '0;
    if (d.has_int || d.cls.to_br || d.cls.is_load || d.cls.to_fp) d.expect_mask = d.expect_mask | CPLT_G0;
    if (d.cls.is_store) d.expect_mask = d.expect_mask | CPLT_G1;
    if (d.cls.is_store) d.expect_mask = d.expect_mask | CPLT_G2;
    if (d.cls.is_amo && !d.is_amo_lr) d.expect_mask = CPLT_G0 | CPLT_G2;
    return d;
  endfunction

  // Wake-up channel layout of iss_awake (matches isu_pkg): LD(4) | MUL(2) | DIV(1) | FAST_ALU(6) | FPW(8)
  function automatic int dis_port_count(uop_set_t mask);
    int n = 0;
    for (int p = 0; p < ISSUE_WIDTH; p++) n += int'((issue_port_cap(p) & mask) != '0);
    return n;
  endfunction
  localparam int WAKE_MUL_BASE  = LSU_LOAD_WB_WIDTH;
  localparam int WAKE_DIV_BASE  = WAKE_MUL_BASE + dis_port_count(uop_set_t'(OP_MASK_MUL));
  localparam int WAKE_FAST_BASE = WAKE_DIV_BASE + dis_port_count(uop_set_t'(OP_MASK_DIV));
  localparam int WAKE_FP_BASE   = WAKE_FAST_BASE + dis_port_count(uop_set_t'(OP_MASK_ALU));

endpackage

`default_nettype wire
