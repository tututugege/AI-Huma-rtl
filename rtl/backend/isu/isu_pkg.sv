// Ref: back-end/Isu.cpp  class Isu; back-end/include/IssueQueue.h  class IssueQueue (types and static configuration)
`default_nettype none
package isu_pkg;
  import ttg_cfg_pkg::*;

  // ---- operation classes: UopType encoding, width and set type are dis_pkg's (uop_op_e, UOP_TYPE_W, uop_set_t)
  // The FP write-port limit of the reference model (EXP-032 / EXP-121 4B x 2W_sh_2fpu): FP-unit writes per cycle
  localparam int FP_WB_PORTS = FPRF_FPU_WR_PORTS;
  localparam int FP_COUNT_MAX = FP_FSQRT_D_LAT;              // longest FP latency (the countdown starts at latency - 1)
  localparam int FP_COUNT_W = $clog2(FP_COUNT_MAX);
  localparam int FP_PORT_SLOTS = FP_FMA_LAT + 1;             // private countdown slots per FP/I2F port
  typedef dis_pkg::uop_set_t op_set_t;                      // one bit per UopType (capability / ready masks)
  typedef logic [dis_pkg::UOP_TYPE_W-1:0] op_t;

  localparam op_set_t MASK_ALU = op_set_t'(OP_MASK_ALU);
  localparam op_set_t MASK_BR  = op_set_t'(OP_MASK_BR);
  localparam op_set_t MASK_MUL = op_set_t'(OP_MASK_MUL);
  localparam op_set_t MASK_DIV = op_set_t'(OP_MASK_DIV);
  localparam op_set_t MASK_FMA = op_set_t'(OP_MASK_FMA);
  localparam op_set_t MASK_FMISC = op_set_t'(OP_MASK_FMISC);
  localparam op_set_t MASK_FDIV = op_set_t'(OP_MASK_FDIV);
  localparam op_set_t MASK_I2F = op_set_t'(OP_MASK_I2F);
  // op classes with a multi-cycle FP latency (delayed wake-up, FP register write reservation)
  localparam op_set_t MASK_FPD = MASK_FMA | MASK_FMISC | MASK_FDIV | MASK_I2F;
  // ---- issue queues and issue ports (config.h GLOBAL_IQ_CONFIG / GLOBAL_ISSUE_PORT_CONFIG) ----------
  localparam int IQ_NUM  = dis_pkg::IQ_NUM;                 // 7: INT0, LD0, LD1, STA, STD, FP, INT1
  localparam int IQ_INT0 = dis_pkg::IQ_INT;                 // first integer + branch queue (ports 0, 1, 4)
  localparam int IQ_LD0  = dis_pkg::IQ_LD0;                 // load bank 0 (20 slots -> AGU 0, shared AGU 2)
  localparam int IQ_LD1  = dis_pkg::IQ_LD1;                 // load bank 1 (20 slots -> AGU 1, shared AGU 3)
  localparam int IQ_STA  = dis_pkg::IQ_STA;                 // store-address queue (24 slots -> AGU 4, shared AGU 3/2)
  localparam int IQ_STD  = dis_pkg::IQ_STD;                 // store-data queue (24 slots -> STD 0, 1)
  localparam int IQ_FP   = dis_pkg::IQ_FP;                  // FP queue (32 slots -> FP 0, 1, 2)
  localparam int IQ_INT1 = dis_pkg::IQ_INT1;                // second integer + branch queue (ports 2, 3, 5)
  localparam int IQ_DISPATCH_WIDTH = dis_pkg::IQ_PORTS;     // active enqueue lanes per physical IQ (4)

  localparam int WAKE_NUM = MAX_WAKEUP_PORTS;               // iss_awake channels
  localparam int READY_NUM_W = IQ_READY_NUM_WIDTH;          // iss2dis.ready_num width

  // Unified per-IQ structural & feature configuration table (single source of truth for isu / isu_iq / isu_iq_store)
  typedef struct packed {
    int size;
    int enq_w;
    int port_num;
    bit age_en;
    bit cap_ready;
    bit has_dest;
    bit has_src1;
    bit has_src2;
    bit has_src3;
    int src1_dom;    // 0 = INT, 1 = FP
    int src2_dom;    // 0 = INT, 1 = FP, 2 = BOTH
    bit has_ftq;
    bit has_stq;
    bit has_ldq;
    bit has_csr;
    bit has_atomic;
    bit has_func7;
    bit has_alu_fl;
    bit has_fp_fl;
    int imm_w;
    bit imm_sext;
  } iq_cfg_t;

  function automatic iq_cfg_t iq_cfg(int q);
    iq_cfg_t c;
    c = '0;
    c.enq_w = dis_pkg::dis_iq_enq_w(q);
    case (q)
      IQ_INT0: begin
        c.size = IQ_INT_SIZE; c.port_num = 3;
        c.age_en = 1'b1; c.cap_ready = 1'b1;
        c.has_dest = 1'b1; c.has_src1 = 1'b1; c.has_src2 = 1'b1;
        c.has_ftq = 1'b1; c.has_csr = 1'b1; c.has_func7 = 1'b1; c.has_alu_fl = 1'b1;
        c.imm_w = 32;
      end
      IQ_LD0, IQ_LD1: begin
        c.size = IQ_LD_SIZE; c.port_num = 2;
        c.age_en = 1'b1; c.cap_ready = 1'b0;
        c.has_dest = 1'b1; c.has_src1 = 1'b1;
        c.has_stq = 1'b1; c.has_ldq = 1'b1; c.has_atomic = 1'b1; c.has_fp_fl = 1'b1;
        c.imm_w = 12; c.imm_sext = 1'b1;
      end
      IQ_STA: begin
        c.size = IQ_STA_SIZE; c.port_num = 2;
        c.age_en = 1'b1; c.cap_ready = 1'b0;
        c.has_dest = 1'b1; c.has_src1 = 1'b1;
        c.has_stq = 1'b1; c.has_atomic = 1'b1; c.has_func7 = 1'b1; c.has_fp_fl = 1'b1;
        c.imm_w = 12; c.imm_sext = 1'b1;
      end
      IQ_STD: begin
        c.size = IQ_STD_SIZE; c.port_num = LSU_SDU_COUNT;
        c.cap_ready = 1'b1;
        c.has_src2 = 1'b1; c.src2_dom = 2;
        c.has_stq = 1'b1; c.has_fp_fl = 1'b1;
      end
      IQ_FP: begin
        c.size = FP_IQ_SIZE; c.port_num = ISSUE_WIDTH - IQ_FP_PORT_BASE;
        c.cap_ready = 1'b1;
        c.has_dest = 1'b1; c.has_src1 = 1'b1; c.has_src2 = 1'b1; c.has_src3 = 1'b1;
        c.src1_dom = 1; c.src2_dom = 1;
        c.has_func7 = 1'b1; c.has_fp_fl = 1'b1;
        c.imm_w = 17;
      end
      default: begin // IQ_INT1
        c.size = IQ_INT_SIZE; c.port_num = 3;
        c.age_en = 1'b1; c.cap_ready = 1'b1;
        c.has_dest = 1'b1; c.has_src1 = 1'b1; c.has_src2 = 1'b1;
        c.has_ftq = 1'b1; c.has_func7 = 1'b1; c.has_alu_fl = 1'b1; c.has_fp_fl = 1'b1;
        c.imm_w = 32;
      end
    endcase
    return c;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */  // accessors intentionally extract single fields from iq_cfg_t
  function automatic int iq_size(int q);
    iq_cfg_t c = iq_cfg(q);
    return c.size;
  endfunction

  // enqueue lanes of queue q (config.h IQ_*_ENQ_WIDTH); dispatch fills lanes 0.. in order
  function automatic int iq_enq_width(int q);
    iq_cfg_t c = iq_cfg(q);
    return c.enq_w;
  endfunction

  function automatic int iq_port_num(int q);
    iq_cfg_t c = iq_cfg(q);
    return c.port_num;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Wave 11 v4a_2p2_lsu2 INT PRF bank half-binding for ALU fast-wakeup channels 0..5:
  //   k in {0, 1, 4} -> IQ_INT0 (banks 0/1 -> preg[1] == 0)
  //   k in {2, 3, 5} -> IQ_INT1 (banks 2/3 -> preg[1] == 1)
  function automatic bit fast_wake_half(int k);
    return (k == 2) || (k == 3) || (k == 5);
  endfunction

  // physical issue port of port p of queue q (for IQ_STA p=1, returns AGU 3; AGU 2/3 have identical shared cap)
  function automatic int iq_port(int q, int p);
    case (q)
      IQ_INT0: return (p == 0) ? 0 : (p == 1) ? 1 : 4;
      IQ_INT1: return (p == 0) ? 2 : (p == 1) ? 3 : 5;
      IQ_LD0:  return (p == 0) ? (IQ_AGU_PORT_BASE + 0) : (IQ_AGU_PORT_BASE + 2);
      IQ_LD1:  return (p == 0) ? (IQ_AGU_PORT_BASE + 1) : (IQ_AGU_PORT_BASE + 3);
      IQ_STA:  return (p == 0) ? (IQ_AGU_PORT_BASE + 4) : (IQ_AGU_PORT_BASE + 3);
      IQ_STD:  return IQ_STD_PORT_BASE + p;
      default: return IQ_FP_PORT_BASE + p;
    endcase
  endfunction

  // capability mask of physical issue port p (the table is dis_pkg::issue_port_cap)
  function automatic op_set_t port_cap(int p);
    return dis_pkg::issue_port_cap(p);
  endfunction

  // number of issue ports whose capability intersects `mask` / how many such ports come before port p
  function automatic int port_count(op_set_t mask);
    int n = 0;
    for (int p = 0; p < ISSUE_WIDTH; p++) n += int'((port_cap(p) & mask) != '0);
    return n;
  endfunction

  function automatic int port_rank(op_set_t mask, int p);
    int n = 0;
    for (int q = 0; q < p; q++) n += int'((port_cap(q) & mask) != '0);
    return n;
  endfunction

  function automatic bit port_has(op_set_t mask, int p);
    return (port_cap(p) & mask) != '0;
  endfunction

  // F/D model latency (Isu::get_latency, in cycles; the countdown of a delayed wake-up starts at latency - 1)
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: funct7[1] (fmt high bit) is not part of the class
  function automatic logic [FP_COUNT_W:0] fp_latency(input op_t op, input logic [6:0] func7);
    logic d, sq;
    d  = func7[0];                         // funct7[1:0] = fmt (1 = D)
    sq = (func7[6:2] == 5'h0b);            // fsqrt
    if (op == op_t'(dis_pkg::UOP_FMA))        return (FP_COUNT_W+1)'(FP_FMA_LAT);
    else if (op == op_t'(dis_pkg::UOP_FMISC)) return (FP_COUNT_W+1)'(FP_MISC_LAT);
    else if (op == op_t'(dis_pkg::UOP_I2F))   return (FP_COUNT_W+1)'(FP_I2F_LAT);
    else if (sq)                     return d ? (FP_COUNT_W+1)'(FP_FSQRT_D_LAT) : (FP_COUNT_W+1)'(FP_FSQRT_S_LAT);
    else                             return d ? (FP_COUNT_W+1)'(FP_FDIV_D_LAT) : (FP_COUNT_W+1)'(FP_FDIV_S_LAT);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- completion classes: the write-back and FP write-port gates look the state up per class (the offset is a
  // constant of the
  // class) before the pick is known, instead of decoding the picked uop first ----
  localparam int WB_NCLS  = 11;
  localparam int WB_CLS_W = $clog2(WB_NCLS);
  // 0: one cycle, 1: MUL, 2 / 3: DIV word / double, 4 .. 7: FDIV S / D, FSQRT S / D, 8: FMA, 9: FMISC, 10: I2F
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: only func7[6:2] / func7[0] of the FDIV class are read
  function automatic logic [WB_CLS_W-1:0] wb_class(input op_t op, input logic [6:0] func7, input logic is_word);
    if (op == op_t'(dis_pkg::UOP_MUL)) return WB_CLS_W'(1);
    else if (op == op_t'(dis_pkg::UOP_DIV)) return is_word ? WB_CLS_W'(2) : WB_CLS_W'(3);
    else if (op == op_t'(dis_pkg::UOP_FDIV)) return WB_CLS_W'(4) + WB_CLS_W'({(func7[6:2] == 5'h0b), func7[0]});
    else if (op == op_t'(dis_pkg::UOP_FMA)) return WB_CLS_W'(8);
    else if (op == op_t'(dis_pkg::UOP_FMISC)) return WB_CLS_W'(9);
    else if (op == op_t'(dis_pkg::UOP_I2F)) return WB_CLS_W'(10);
    else return '0;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  // completion offset of a class: cycles from the issue cycle to the completion in the unit (Isu::comb_issue gate), the
  // wake-up latency except for the iterative units (DIV, FDIV), which finish one cycle later
  function automatic int wb_cls_off(input int c);
    case (c)
      1: return (MUL_MAX_LATENCY <= 0) ? 1 : MUL_MAX_LATENCY;
      2: return DIV_MAX_LATENCY / 2 + 1;
      3: return DIV_MAX_LATENCY + 1;
      4: return FP_FDIV_S_LAT + 1;
      5: return FP_FDIV_D_LAT + 1;
      6: return FP_FSQRT_S_LAT + 1;
      7: return FP_FSQRT_D_LAT + 1;
      8: return FP_FMA_LAT;
      9: return FP_MISC_LAT;
      10: return FP_I2F_LAT;
      default: return 1;
    endcase
  endfunction
  // FP register-file write latency of a class (= completion offset wb_cls_off(c)); 0 for a class that does not write FP
  function automatic int fp_cls_lat(input int c);
    if (c < 4) return 0;
    else return wb_cls_off(c);
  endfunction
  // can issue port p complete a uop of class c (its capability includes the class's unit)
  function automatic bit port_serves_cls(input int p, input int c);
    case (c)
      0: return 1'b1;
      1: return (port_cap(p) & MASK_MUL) != '0;
      2, 3: return 1'b0;   // variable-latency DIV: div_busy / exe2iss_div_wb_in2 instead of a reservation
      4, 5, 6, 7: return (port_cap(p) & MASK_FDIV) != '0;
      8: return (port_cap(p) & MASK_FMA) != '0;
      9: return (port_cap(p) & MASK_FMISC) != '0;
      10: return (port_cap(p) & MASK_I2F) != '0;
      default: return 1'b0;
    endcase
  endfunction
  // longest completion offset of the classes port p serves (its reservation table holds offsets 1 .. this - 1)
  function automatic int port_max_off(input int p);
    int m = 1;
    for (int c = 0; c < WB_NCLS; c++) if (port_serves_cls(p, c) && wb_cls_off(c) > m) m = wb_cls_off(c);
    return m;
  endfunction
  // can the completion cycle of class c on port p be taken in isu_wb_gate: only by a uop of a longer-offset class
  // issued earlier on the same port
  function automatic bit cls_wb_blockable(input int p, input int c);
    bit b = 1'b0;
    if (!port_serves_cls(p, c)) return 1'b0;
    for (int k = 0; k < WB_NCLS; k++) if (port_serves_cls(p, k) && wb_cls_off(k) > wb_cls_off(c)) b = 1'b1;
    return b;
  endfunction
  // can class c on port p be blocked before select: wb_busy conflict, port 1 DIV / div_wb_in2, or last-port FDIV
  function automatic bit cls_blockable(input int p, input int c);
    if (cls_wb_blockable(p, c)) return 1'b1;
    if (p == 1 && (c == 0 || c == 2 || c == 3)) return 1'b1;
    if ((p == ISSUE_WIDTH - 1) && (c >= 4 && c <= 7)) return 1'b1;
    return 1'b0;
  endfunction
  // op classes that complete later than one cycle (completion classes 1 .. 10)
  localparam op_set_t MASK_MULTI_CYC = MASK_MUL | MASK_DIV | MASK_FDIV | MASK_FMA | MASK_FMISC | MASK_I2F;
  // the uop (one-hot op class, is_word, func7) belongs to completion class c (the one-hot form of wb_class)
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: only func7[6:2] / func7[0] are read
  function automatic logic cls_hit(input op_set_t op1h, input logic is_word, input logic [6:0] func7, input int c);
    case (c)
      0: return (op1h & MASK_MULTI_CYC) == '0;
      1: return (op1h & MASK_MUL) != '0;
      2: return (op1h & MASK_DIV) != '0 && is_word;
      3: return (op1h & MASK_DIV) != '0 && !is_word;
      4, 5, 6, 7: return (op1h & MASK_FDIV) != '0 && ({(func7[6:2] == 5'h0b), func7[0]} == 2'(c - 4));
      8: return (op1h & MASK_FMA) != '0;
      9: return (op1h & MASK_FMISC) != '0;
      10: return (op1h & MASK_I2F) != '0;
      default: return 1'b0;
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- uop as stored in an issue queue and as sent to the PRF (IqStoredUop minus dbg, minus src busy) ----
  typedef struct packed {
    logic [PRF_IDX_WIDTH-1:0]    dest_preg;
    logic [PRF_IDX_WIDTH-1:0]    src1_preg;
    logic [PRF_IDX_WIDTH-1:0]    src2_preg;
    logic [PRF_IDX_WIDTH-1:0]    src3_preg;
    logic [FTQ_IDX_WIDTH-1:0]    ftq_idx;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                        is_atomic;
    logic                        dest_en;
    logic                        src1_en;
    logic                        src2_en;
    logic                        src3_en;
    logic                        dest_fp;      // F/D domain bits (read by the PRF / LSU / FP gate)
    logic                        src1_fp;
    logic                        src2_fp;
    logic                        src1_is_pc;
    logic                        src2_is_imm;
    logic                        is_word;
    logic [2:0]                  func3;
    logic [6:0]                  func7;
    logic [31:0]                 imm;
    logic [CSR_IDX_WIDTH-1:0]    csr_idx;
    logic [ROB_IDX_WIDTH-1:0]    rob_idx;
    logic [STQ_IDX_WIDTH-1:0]    stq_idx;
    logic                        stq_flag;
    logic [LDQ_IDX_WIDTH-1:0]    ldq_idx;
    logic                        rob_flag;
    op_t                         op;
  } isu_uop_t;

  // dispatch request: the uop plus the two source "still busy" flags (consumed at enqueue)
  typedef struct packed {
    isu_uop_t uop;
    logic     src1_busy;
    logic     src2_busy;
    logic     src3_busy;
  } isu_enq_t;

  function automatic op_set_t op_onehot(op_t op);
    op_set_t r = '0;
    for (int i = 0; i < dis_pkg::UOP_TYPE_NUM; i++) r[i] = (op == op_t'(i));
    return r;
  endfunction

  // ---- delayed wake-up (Isu::get_latency): MUL fixed pipe, DIV countdown slots --------------
  localparam int MUL_DELAYED = (MUL_MAX_LATENCY > 1) ? 1 : 0;
  localparam int MUL_DEPTH = (MUL_MAX_LATENCY > 1) ? (MUL_MAX_LATENCY - 1) : 1;
  localparam int COUNT_MAX = DIV_MAX_LATENCY;
  localparam int COUNT_W = $clog2(COUNT_MAX);               // countdown starts at latency-1 <= COUNT_MAX-1

  // wake-up channel layout of iss_awake (Isu::comb_awake)
  localparam int LD_WAKE_BASE = 0;
  localparam int MUL_UNITS = port_count(MASK_MUL);
  localparam int DIV_UNITS = port_count(MASK_DIV);
  // issue ports that can have a wake-up consequence (ALU/MUL/DIV capable); they are ports 0..WAKE_PORTS-1
  /* verilator lint_off UNUSEDPARAM */  // waiver: read only by isu's config check (`ifndef SYNTHESIS)
  localparam int WAKE_PORTS = port_count(MASK_ALU | MASK_MUL | MASK_DIV);
  /* verilator lint_on UNUSEDPARAM */
  localparam int FAST_UNITS = port_count(MASK_ALU);
  localparam int MUL_WAKE_BASE = LD_WAKE_BASE + LSU_LOAD_WB_WIDTH;
  localparam int DIV_WAKE_BASE = MUL_WAKE_BASE + MUL_UNITS;
  localparam int FAST_WAKE_BASE = DIV_WAKE_BASE + DIV_UNITS;
  // F/D: delayed FP wake-ups on FPW_CH channels after the fast ones; the issue ports that can start a multi-cycle FP op
  localparam int FP_WAKE_BASE = FAST_WAKE_BASE + FAST_UNITS;
  localparam int FP_REQ_UNITS = port_count(MASK_FPD);

endpackage
`default_nettype wire
