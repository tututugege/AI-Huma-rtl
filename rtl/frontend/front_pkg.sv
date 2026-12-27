// Ref: front-end/config/frontend_feature_config.h, front-end/wire_types.h, front-end/predecode.h
`default_nettype none
// Front-end constants, instruction_FIFO entry, and Unified FTQ-64 interface bundles.
package front_pkg;
  import ttg_cfg_pkg::*;

  // Instruction FIFO depth (frontend_feature_config.h: INSTRUCTION_FIFO_SIZE)
  localparam int INST_FIFO_DEPTH = INSTRUCTION_FIFO_SIZE;

  // prediction metadata (BPU_configs.h, wire_types.h)
  localparam int BLK_ID_W      = 10;   // FTB block ID (matches bpu_types_pkg::FTB_BLK_ID_W)
  localparam int KIND_W        = 3;

  // predecode_type_t (predecode.h)
  localparam logic [1:0] PREDECODE_NON_BRANCH           = 2'd0;
  localparam logic [1:0] PREDECODE_BRANCH               = 2'd1;
  localparam logic [1:0] PREDECODE_JALR                 = 2'd2;
  localparam logic [1:0] PREDECODE_JAL                  = 2'd3;

  // predecode type of a control-flow kind (bpu_pkg BR_*, from predecode_lane): the checker only needs
  // conditional (direction from the prediction) / direct jump (jal target) / indirect jump (predicted target)
  function automatic logic [1:0] ptype_of_kind(input logic [KIND_W-1:0] k);
    case (k)
      bpu_pkg::BR_DIRECT:                                   return PREDECODE_BRANCH;
      bpu_pkg::BR_CALL, bpu_pkg::BR_JAL:                    return PREDECODE_JAL;
      bpu_pkg::BR_RET, bpu_pkg::BR_ICALL, bpu_pkg::BR_IDIRECT: return PREDECODE_JALR;
      default:                                              return PREDECODE_NON_BRANCH;
    endcase
  endfunction

  // RISC-V major opcodes used by predecode (RISCV.h)
  localparam logic [6:0] OPCODE_JAL    = 7'b1101111;
  localparam logic [6:0] OPCODE_JALR   = 7'b1100111;
  localparam logic [6:0] OPCODE_BRANCH = 7'b1100011;

  // instruction_FIFO entry: one halfword window of FETCH_WIDTH slots, already merged at the write side
  // (front_fetch_buf: Block A, and for a same-page line straddle the next line B behind A's a_len slots).
  // Wave 4 W4-9: inst_fifo pre-decodes the pure-input fields (32b expanded inst, rvc, start_a/b, branch kind,
  // last_oh, up_ok, seq, comp_word/kind) on its write side so head_q feeds front_head_fix from pure FFs.
  typedef struct packed {
    logic                               is_straddle;   // B merged behind A (the sequential pc does not wrap to A's line)
    logic                               single_word;   // uncached answer (one 32-bit word = 2 slots)
    logic                               tail_ok;       // pc[5:0] == 32 and B hit: the halfword above slot 15 is real
    logic [XLEN_BITS-1:0]               base;          // pc of slot 0
    logic [FETCH_WIDTH-1:0]             valid;         // a prefix of the slots
    logic [FETCH_WIDTH-1:0]             pf;            // page fault (Block A only)
    logic [FETCH_WIDTH-1:0][15:0]       half;          // slot halfword (low half of a NOP on invalid / faulting slots)
    logic [15:0]                        up16;          // halfword above the last valid slot (0 on a fault)
    // Pre-decoded fields populated by inst_fifo on write side
    logic [FETCH_WIDTH-1:0][31:0]       pre_inst;      // RVC-expanded 32-bit instruction per slot
    logic [FETCH_WIDTH-1:0]             pre_rvc;       // RVC_ENABLE && valid[i] && (half[i][1:0] != 2'b11)
    logic [FETCH_WIDTH-1:0]             pre_sa;        // start_a (no carry) from 4-round Kogge-Stone scan
    logic [FETCH_WIDTH-1:0]             pre_sb;        // start_b (carry) from 4-round Kogge-Stone scan
    logic [FETCH_WIDTH-1:0][KIND_W-1:0] pre_kind;      // branch kind (BR_*) of pre_inst[i]
    logic [FETCH_WIDTH-1:0]             pre_last_oh;   // one-hot last valid slot
    logic                               pre_up_ok;     // valid[0] && !single_word && (last_pc_p2[5:0]!=0 || tail_ok)
    logic                               pre_seq_carry; // 1 iff sequential next PC[63:6] == base[63:6] + 1
    logic [5:0]                         pre_seq_lo;    // sequential next PC[5:0] (ICACHE_OFFSET_BITS = 6)
    logic [31:0]                        pre_comp_word; // {up16, half[last]}
    logic [KIND_W-1:0]                  pre_comp_kind; // branch kind of pre_comp_word
  } inst_fifo_entry_t;

  // ---- Unified FTQ-64 frontend <-> backend interface (zero combinational loop) ----
  // Pure registered feedback from ftq_ibuf (back_top) to front_top
  typedef struct packed {
    logic                     ftq_full;        // (bpu-comm)>=63 || (bpu-ifu)>=15
    logic                     ifu_empty;       // ifu_ptr == bpu_ptr
    logic [1:0]               ifu_cnt_sat;     // min(bpu_ptr - ifu_ptr, 3) for S3 hold_n check
    logic                     s2_empty;        // pd_ptr == s2_ptr
    logic                     pd_at_s2_m1;     // pd_ptr == (s2_ptr - 1) for S3 patch hazard block
    logic [XLEN_BITS-1:0]     ifu_addr;        // entry[ifu_ptr].pc0
    logic [8:0]               ifu_next_pc_lo;  // entry[ifu_ptr+1].pc0[13:5] (L1I Tag SRAM pre-launch)
    logic [FTQ_IDX_WIDTH-1:0] s2_idx;          // s2_ptr (6b ftq_idx for BPU A2 64-ent u_rec / u_rf_rec)
    logic [FTQ_IDX_WIDTH-1:0] pd_idx;          // pd_ptr
    logic [XLEN_BITS-1:0]     pd_base_pc;      // entry[pd_ptr].pc0
    logic [FETCH_WIDTH-1:0]   pd_pred_dir;     // entry[pd_ptr].pred_taken
    logic [XLEN_BITS-1:0]     pd_next_pc;      // entry[pd_ptr].next_pc
  } ftq_fe_view_t;

  // Frontend S0 allocate / S3-override drop_tail_n (0..2) / ICache issue pop -> ftq_ibuf
  typedef struct packed {
    logic                 wr_en;
    logic [XLEN_BITS-1:0] addr;
    logic [1:0]           drop_tail_n;
    logic                 ifu_pop;
  } fe_ftq_s0_t;

  // Frontend BPU S2 fill (at s2_ptr) or mutually-exclusive S3 in-place patch / can_skip_mask (at s2_ptr-1) -> ftq_ibuf
  typedef struct packed {
    logic                   wr_en;
    logic                   sc_patch_en;
    logic [XLEN_BITS-1:0]   base_pc;
    logic [FETCH_WIDTH-1:0] pred_dir;
    logic [XLEN_BITS-1:0]   next_pc;
    logic [BLK_ID_W-1:0]    blk_id;
    logic                   s3_valid;
    logic [FETCH_WIDTH-1:0] s3_can_skip_mask;
  } fe_ftq_s2_t;

  // Frontend Predecode in-place update at pd_ptr (+ frontend-only rollback on flush) -> ftq_ibuf
  typedef struct packed {
    logic                               fire;
    logic                               flush;
    logic                               empty_blk;
    logic                               carry;
    logic [XLEN_BITS-1:0]               pc0;
    logic [FETCH_WIDTH-1:0]             pred_dir;
    logic [FETCH_WIDTH-1:0]             is_rvc;
    logic [XLEN_BITS-1:0]               next_pc;
    logic [FETCH_WIDTH-1:0][KIND_W-1:0] slot_kind;
    logic [FETCH_WIDTH-1:0]             br_mask;
    logic [FTQ_OFFSET_WIDTH-1:0]        end_off;
    logic                               end_taken;
  } fe_ftq_pd_t;

  // Single-branch/cycle FTQ train_ptr drain packet + single-block/cycle arch history/RAS update (EXP-109)
  typedef struct packed {
    logic                   valid;
    logic [XLEN_BITS-1:0]   base_pc;
    logic                   is_rvc;
    logic                   pred_dir;
    logic                   actual_dir;
    logic [KIND_W-1:0]      br_type;
    logic [XLEN_BITS-1:0]   target;
    logic [BLK_ID_W-1:0]    blk_id;
  } ftq_train_pkt_t;

  typedef struct packed {
    logic                   taken_valid;
    logic [2:0]             hsym;
    logic [1:0]             ras_op;
    logic [XLEN_BITS-1:0]   ras_val;
  } ftq_arch_blk_t;
endpackage

`default_nettype wire
