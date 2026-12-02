`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/include/AXI_L2.h  AXI_L2Config / structs
// Package for the 1 MiB 8-way 4-bank TRUE 6T 1RW Private L2 Cache (EXP-076).
/* verilator lint_off UNUSEDSIGNAL */
package l2_pkg;
  // Geometry: 1 MiB = 4 banks x 512 sets x 8 ways x 64 B (zero padding on 512x72 1RW macros)
  localparam int L2_BANKS    = 4;
  localparam int L2_BANK_W   = 2;
  localparam int L2_SETS     = 512;
  localparam int L2_SET_W    = 9;
  localparam int L2_WAYS     = 8;
  localparam int L2_WAY_W    = 3;
  localparam int L2_OFF_W    = 6;
  localparam int L2_LINE_W   = 26;
  localparam int L2_TAG_W    = 32 - L2_OFF_W - L2_BANK_W - L2_SET_W; // 15 bits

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
  localparam int L2_PF_RES       = 2;
  localparam int L2_PF_MAX_INF   = 2;
  localparam int L2_VQD_N        = 4;
  localparam int L2_VQD_W        = 2;
  localparam int L2_WAIT_N       = 8;

  // Queue depths
  localparam int L2_RDQ_N        = 8;
  localparam int L2_WRQ_N        = 4;
  localparam int L2_PFQ_N        = 8;
  localparam int L2_ROUT_N       = 16;
  localparam int L2_UP_RQ_N      = 16; // max in-flight per master <= 16 (4b ID / 16 MSHRs)
  localparam int L2_UP_BQ_N      = 16;

  // BOP & Bingo 4KB prefetcher parameters (matching Bop.h & BingoHw.h)
  localparam int L2_BOP_OFFS     = 26;
  localparam int L2_BOP_ROUNDS   = 100;
  localparam int L2_BOP_SCORE_MX = 31;
  localparam int L2_BOP_BAD      = 1;
  localparam int L2_BOP_RR_BITS  = 8;
  localparam int L2_BOP_RR_SZ    = 256;
  localparam int L2_BOP_Q        = 8;

  localparam int L2_BG_FT_N      = 32;
  localparam int L2_BG_AGT_N     = 32;
  localparam int L2_BG_CMTQ_N    = 4;
  localparam int L2_BG_PHTL_SETS = 256;
  localparam int L2_BG_PHTS_SETS = 128;
  localparam int L2_BG_PHT_WAYS  = 4;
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
    logic [1:0]  master;
    logic [31:0] addr;
    logic [7:0]  total_size;
    logic [3:0]  id;
    logic        is_bypass;
    logic [11:0] pc_hash;
  } l2_rd_req_t;

  typedef struct packed {
    logic [1:0]   master;
    logic [31:0]  addr;
    logic [7:0]   total_size;
    logic [3:0]   id;
    logic         is_bypass;
    logic [511:0] wdata;
    logic [63:0]  strb;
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

  // RAM cacheable address check (AXI_L2::is_ram_line_ok)
  function automatic logic l2_ram_line_ok(input logic [L2_LINE_W-1:0] ln);
    return ln[25] || (ln[25:22] == 4'h4);
  endfunction

  function automatic logic [L2_BANK_W-1:0] l2_bank_of(input logic [31:0] addr);
    return addr[L2_OFF_W +: L2_BANK_W];
  endfunction

  function automatic logic [L2_SET_W-1:0] l2_set_of(input logic [31:0] addr);
    return addr[L2_OFF_W + L2_BANK_W +: L2_SET_W];
  endfunction

  function automatic logic [L2_TAG_W-1:0] l2_tag_of(input logic [31:0] addr);
    return addr[31 -: L2_TAG_W];
  endfunction

  // SRRIP victim pick: first invalid way, else first way with max RRPV (early exit at 3)
  function automatic logic [L2_WAY_W-1:0] l2_srrip_victim(
    input l2_way_meta_t ways [L2_WAYS]
  );
    logic                has_inv;
    logic [L2_WAY_W-1:0] inv_w;
    logic [1:0]          max_r;
    logic [L2_WAY_W-1:0] vic;
    has_inv = 1'b0;
    inv_w   = '0;
    for (int w = L2_WAYS - 1; w >= 0; w--) begin
      if (!ways[w].v) begin
        has_inv = 1'b1;
        inv_w   = L2_WAY_W'(w);
      end
    end
    max_r = 2'd0;
    vic   = '0;
    for (int w = 0; w < L2_WAYS; w++) begin
      if (ways[w].rrpv > max_r) begin
        max_r = ways[w].rrpv;
        vic   = L2_WAY_W'(w);
      end
    end
    return has_inv ? inv_w : vic;
  endfunction

endpackage
/* verilator lint_on UNUSEDSIGNAL */
`default_nettype wire
