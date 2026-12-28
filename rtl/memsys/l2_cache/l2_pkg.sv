`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/include/AXI_L2.h  AXI_L2Config / structs
// Package for the 1 MiB 8-way 4-bank TRUE 6T 1RW Private L2 Cache (EXP-076).
/* verilator lint_off UNUSEDSIGNAL */
package l2_pkg;
  import ttg_cfg_pkg::PA_BITS, ttg_cfg_pkg::PA_LINE_BITS, ttg_cfg_pkg::PPN_BITS,
         ttg_cfg_pkg::L2_EXT_PF_Q_DEPTH, ttg_cfg_pkg::L2_EXT_PF_BP_THR,
         ttg_cfg_pkg::L2_UP_DC_RQ_DEPTH, ttg_cfg_pkg::L2_UP_IC_RQ_DEPTH;

  // Geometry: 1 MiB = 4 banks x 512 sets x 8 ways x 64 B
  localparam int L2_PA_W     = PA_BITS;
  localparam int L2_BANKS    = 4;
  localparam int L2_BANK_W   = 2;
  localparam int L2_SETS     = 512;
  localparam int L2_SET_W    = 9;
  localparam int L2_WAYS     = 8;
  localparam int L2_WAY_W    = 3;
  localparam int L2_OFF_W    = 6;
  localparam int L2_LINE_W   = PA_LINE_BITS;
  localparam int L2_TAG_W    = PA_BITS - L2_OFF_W - L2_BANK_W - L2_SET_W; // 19 bits under PA36

  // Upstream master counts & IDs
  localparam int L2_NR           = 4;
  localparam int L2_NW           = 2;
  localparam int L2_M_ICACHE     = 0;
  localparam int L2_M_DCACHE_R   = 1;
  localparam int L2_M_PTW_R      = 2;
  localparam int L2_M_DCACHE_W   = 0;

  // Per-bank capacities & reservation budgets
  localparam int L2_MSHR_N       = 6;
  localparam int L2_MSHR_W       = 3;
  localparam int L2_PTW_RES      = 1;
  localparam int L2_PF_RES       = 1;
  localparam int L2_PF_MAX_INF   = 4;
  localparam int L2_VQD_N        = 4;
  localparam int L2_VQD_W        = 2;
  localparam int L2_WAIT_N       = 8;

  // Queue depths
  localparam int L2_RDQ_N        = 8;
  localparam int L2_WRQ_N        = 4;
  localparam int L2_PFQ_N        = 8;
  localparam int L2_ROUT_N       = 16;
  localparam int L2_UP_RQ_N      = L2_UP_DC_RQ_DEPTH; // A3b: DCache (m=1) 4-entry 516b read response FIFO
  localparam int L2_IC_RQ_N      = L2_UP_IC_RQ_DEPTH; // A3b: ICache (m=0) 4-entry demand + 4-entry pf FIFOs
  localparam int L2_UP_PTW_RQ_N  = 2;  // PTW (m=2): max 1 outstanding AXI read
  localparam int L2_UP_EXT_RQ_N  = 2;  // Peripheral MMIO (m=3): max 1 outstanding AXI read
  localparam int L2_UP_EXT_DW    = 32; // Peripheral MMIO (m=3): 32-bit word response (core_tile_mem [31:0])
  localparam int L2_UP_BQ_N      = 16;

  // BOP & MICRO'22 PMP-6.75K-Tagged 4KB spatial prefetcher parameters (matching BopHw.h & PmpHw.h)
  localparam int L2_BOP_OFFS     = 26;
  localparam int L2_BOP_ROUNDS   = 100;
  localparam int L2_BOP_SCORE_MX = 31;
  localparam int L2_BOP_BAD      = 1;
  localparam int L2_BOP_RR_BITS  = 8;
  localparam int L2_BOP_RR_SZ    = 256;
  localparam int L2_BOP_Q        = 8;
  localparam int L2_EXT_PF_Q     = L2_EXT_PF_Q_DEPTH;
  localparam int L2_EXT_PF_BP    = L2_EXT_PF_BP_THR;

  localparam int L2_BG_FT_N      = 32;
  localparam int L2_BG_AGT_N     = 32;
  localparam int L2_BG_CMTQ_N    = 4;
  localparam int L2_PMP_OPT_N    = ttg_cfg_pkg::L2_PMP_OPT_N;
  localparam int L2_PMP_OPT_CBITS = ttg_cfg_pkg::L2_PMP_OPT_CBITS;
  localparam int L2_PMP_PPT_SETS = ttg_cfg_pkg::L2_PMP_PPT_SETS;
  localparam int L2_PMP_PPT_WAYS = ttg_cfg_pkg::L2_PMP_PPT_WAYS;
  localparam int L2_PMP_PPT_TAGB = ttg_cfg_pkg::L2_PMP_PPT_TAGB;
  localparam int L2_PMP_PPT_BLKS = ttg_cfg_pkg::L2_PMP_PPT_BLKS;
  localparam int L2_PMP_PPT_CBITS = ttg_cfg_pkg::L2_PMP_PPT_CBITS;
  localparam int L2_BG_Q         = 16;
  localparam int L2_BG_DEG       = 16;
  localparam int L2_BG_THR_DEG   = 2;
  localparam int L2_BG_TWIN      = 256;
  localparam int L2_BG_TMIN      = 26;
  localparam int L2_BG_MAXDENSE  = 48;

  // Tag+Meta SRAM packing: 21 bits per way x 8 ways = 168 bits/set (3 x 512x72 1RW macros/bank)
  typedef struct packed {
    logic                v;
    logic                d;
    logic                pf;
    logic                pf_bingo;
    logic [L2_TAG_W-1:0] tag;
    logic [1:0]          rrpv;
  } l2_way_meta_t;

  localparam int L2_WAY_META_W = $bits(l2_way_meta_t); // 21
  localparam int L2_SET_META_W = L2_WAYS * L2_WAY_META_W; // 168
  localparam l2_way_meta_t L2_WAY_META_INIT = '{
    v: 1'b0, d: 1'b0, pf: 1'b0, pf_bingo: 1'b0, tag: '0, rrpv: 2'd3
  };
  localparam logic [L2_SET_META_W-1:0] L2_SET_META_INIT = {L2_WAYS{L2_WAY_META_INIT}};

  typedef enum logic [2:0] {
    OP_NONE      = 3'd0,
    OP_PTW_RD    = 3'd1,
    OP_DEMAND_RD = 3'd2,
    OP_BYPASS_RD = 3'd3,
    OP_CACHE_WR  = 3'd4,
    OP_BYPASS_WR = 3'd5,
    OP_PREFETCH  = 3'd6,
    OP_REFILL    = 3'd7
  } l2_op_e;

  typedef enum logic [1:0] {
    MS_FREE        = 2'd0,
    MS_WAIT_AR     = 2'd1,
    MS_WAIT_R      = 2'd2,
    MS_WAIT_REFILL = 2'd3
  } l2_mshr_st_e;

  typedef enum logic [1:0] {
    VQ_FREE      = 2'd0,
    VQ_WAIT_AW   = 2'd1,
    VQ_WAIT_B    = 2'd2,
    VQ_WAIT_DATA = 2'd3
  } l2_vqd_st_e;

  typedef enum logic [1:0] {
    L2_EV_IDLE    = 2'd0,
    L2_EV_WAIT_RD = 2'd1,
    L2_EV_DO_WR   = 2'd2
  } l2_ev_st_e;

  typedef struct packed {
    logic [1:0]          master;
    logic [PA_BITS-1:0]  addr;
    logic [7:0]          total_size;
    logic [3:0]          id;
    logic                is_bypass;
    logic [11:0]         pc_hash;
  } l2_rd_req_t;

  typedef struct packed {
    logic [1:0]          master;
    logic [PA_BITS-1:0]  addr;
    logic [7:0]          total_size;
    logic [3:0]          id;
    logic                is_bypass;
    logic [511:0]        wdata;
    logic [63:0]         strb;
  } l2_wr_req_t;

  typedef struct packed {
    logic [L2_LINE_W-1:0] line;
    logic                 from_bingo;
  } l2_pf_req_t;

  typedef struct packed {
    logic [1:0]   master;
    logic [3:0]   id;
    logic [511:0] data;
  } l2_rout_t;

  // RAM cacheable address check (AXI_L2::is_ram_line_ok): [0x4000_0000,0x5000_0000) or >= 0x8000_0000
  function automatic logic l2_ram_line_ok(input logic [L2_LINE_W-1:0] ln);
    return (|ln[L2_LINE_W-1:25]) || (ln[L2_LINE_W-1:22] == (L2_LINE_W - 22)'(4));
  endfunction

  function automatic logic [L2_BANK_W-1:0] l2_bank_of(input logic [PA_BITS-1:0] addr);
    return addr[L2_OFF_W +: L2_BANK_W];
  endfunction

  function automatic logic [L2_SET_W-1:0] l2_set_of(input logic [PA_BITS-1:0] addr);
    return addr[L2_OFF_W + L2_BANK_W +: L2_SET_W];
  endfunction

  function automatic logic [L2_TAG_W-1:0] l2_tag_of(input logic [PA_BITS-1:0] addr);
    return addr[PA_BITS-1 -: L2_TAG_W];
  endfunction

endpackage
/* verilator lint_on UNUSEDSIGNAL */
`default_nettype wire
