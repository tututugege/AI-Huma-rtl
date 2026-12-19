// Ref: back-end/include/FTQ.h  FTQTrainMetaEntry; back-end/include/InstructionBuffer.h  InstructionBufferEntry
`default_nettype none

// waiver (reviewed): a package is linted standalone, where its constants and types look unused; they are used by the
// ftq_ibuf_* modules.
package ftq_ibuf_pkg;
  import ttg_cfg_pkg::*;

  // ---- derived sizes ----
  localparam int IB_IDX_W = $clog2(IDU_INST_BUFFER_SIZE);
  localparam int IB_COUNT_W = $clog2(IDU_INST_BUFFER_SIZE + 1);
  localparam int LANE_CNT_W = $clog2(BACKEND_FETCH_WIDTH + 1);
  localparam int HALF_W = BACKEND_FETCH_WIDTH / 2;
  localparam int HALF_RANK_W = $clog2(HALF_W);
  localparam int HALF_CNT_W = $clog2(HALF_W + 1);
  // the FTQ PC storage is FTQ_PC_BANKS banks wide: one read window covers that many consecutive FTQ entries
  localparam int FTQ_PC_BANKS = 8;

  // FTQ entry idx lies in the window of FTQ_PC_BANKS consecutive entries starting at base (ring distance; used by
  // the decode lanes (idu) and the commit group (rob_core) so that one window read serves the whole group)
  function automatic logic ftq_in_window(input logic [FTQ_IDX_WIDTH-1:0] idx, input logic [FTQ_IDX_WIDTH-1:0] base);
    /* verilator lint_off UNUSEDSIGNAL */   // waiver: only the bits above the window offset are tested
    logic [FTQ_IDX_WIDTH-1:0] d;
    /* verilator lint_on UNUSEDSIGNAL */
    d = idx - base;
    return d[FTQ_IDX_WIDTH-1:$clog2(FTQ_PC_BANKS)] == '0;
  endfunction

  // One InstructionBuffer slot (valid is implied by the occupancy count; pc is dropped, only Idu dbg reads it).
  typedef struct packed {
    logic [31:0]                inst;
    logic                       page_fault_inst;
    logic                       pf_inst_hi;
    logic [FTQ_IDX_WIDTH-1:0]   ftq_idx;
    logic [FTQ_OFFSET_WIDTH-1:0] ftq_offset;
    logic                       ftq_is_last;
  } ib_entry_t;
endpackage

`default_nettype wire
