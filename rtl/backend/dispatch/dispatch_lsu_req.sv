// Ref: back-end/Dispatch.cpp  Dispatch::comb_fire (steps 3 and 4: STQ / LDQ allocation requests)
`default_nettype none

// OPT-D1b: decouples fire and lsu_ok/granted from all LSU request data muxes (mdp, pc, rob_idx, rob_flag)
// and prunes dead high ports (4 active ST ports, 6 active LD ports; unused high ports tied to 0).
// ld_idx[0..LDQ_ACTIVE-1] passes directly from ldq_alloc_idx (0-mux pass-through).
module dispatch_lsu_req
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]           fire,
  input  logic [STQ_ACTIVE*NUM_SLOTS-1:0] st_owner_raw,
  input  logic [LDQ_ACTIVE*NUM_SLOTS-1:0] ld_owner_raw,
  input  logic [LDQ_IDX_WIDTH-1:0]       ldq_alloc_idx [LDQ_ACTIVE],
  /* verilator lint_off UNUSEDSIGNAL */  // only rob_idx / rob_flag are read from res here
  input  dis_res_t                       res         [NUM_SLOTS],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [LSU_MDP_BITS-1:0]        mdp         [NUM_SLOTS],
  input  logic [31:0]                    pc          [NUM_SLOTS],
  output logic [STQ_PORTS-1:0]           st_req,
  output logic [ROB_IDX_WIDTH-1:0]       st_rob_idx  [STQ_PORTS],
  output logic [STQ_PORTS-1:0]           st_rob_flag,
  output logic [LSU_MDP_BITS-1:0]        st_mdp      [STQ_PORTS],
  output logic [LDQ_PORTS-1:0]           ld_req,
  output logic [LDQ_IDX_WIDTH-1:0]       ld_idx      [LDQ_PORTS],
  output logic [ROB_IDX_WIDTH-1:0]       ld_rob_idx  [LDQ_PORTS],
  output logic [LDQ_PORTS-1:0]           ld_rob_flag,
  output logic [LSU_MDP_BITS-1:0]        ld_mdp      [LDQ_PORTS],
  output logic [31:0]                    ld_pc       [LDQ_PORTS]
);

  localparam int ST_META_W = ROB_IDX_WIDTH + 1 + LSU_MDP_BITS;
  localparam int LD_META_W = ROB_IDX_WIDTH + 1 + LSU_MDP_BITS + 32;

  logic [ST_META_W-1:0] st_sel_meta [NUM_SLOTS];
  logic [LD_META_W-1:0] ld_sel_meta [NUM_SLOTS];
  always_comb begin
    for (int i = 0; i < NUM_SLOTS; i++) begin
      st_sel_meta[i] = {res[i].rob_idx, res[i].rob_flag, mdp[i]};
      ld_sel_meta[i] = {res[i].rob_idx, res[i].rob_flag, mdp[i], pc[i]};
    end
  end

  for (genvar k = 0; k < STQ_PORTS; k++) begin : g_stq_port
    if (k < STQ_ACTIVE) begin : g_act
      logic [NUM_SLOTS-1:0] owner_raw;
      logic [ST_META_W-1:0] meta;
      assign owner_raw = st_owner_raw[k * NUM_SLOTS +: NUM_SLOTS];
      assign st_req[k] = |(owner_raw & fire);
      ttg_onehot_mux #(.N(NUM_SLOTS), .W(ST_META_W)) u_meta (
        .sel(owner_raw), .data(st_sel_meta), .out(meta)
      );
      assign {st_rob_idx[k], st_rob_flag[k], st_mdp[k]} = meta;
    end else begin : g_unused
      assign st_req[k]      = 1'b0;
      assign st_rob_idx[k]  = '0;
      assign st_rob_flag[k] = 1'b0;
      assign st_mdp[k]      = '0;
    end
  end

  for (genvar k = 0; k < LDQ_PORTS; k++) begin : g_ldq_port
    if (k < LDQ_ACTIVE) begin : g_act
      logic [NUM_SLOTS-1:0] owner_raw;
      logic [LD_META_W-1:0] meta;
      assign owner_raw = ld_owner_raw[k * NUM_SLOTS +: NUM_SLOTS];
      assign ld_req[k] = |(owner_raw & fire);
      assign ld_idx[k] = ldq_alloc_idx[k];
      ttg_onehot_mux #(.N(NUM_SLOTS), .W(LD_META_W)) u_meta (
        .sel(owner_raw), .data(ld_sel_meta), .out(meta)
      );
      assign {ld_rob_idx[k], ld_rob_flag[k], ld_mdp[k], ld_pc[k]} = meta;
    end else begin : g_unused
      assign ld_req[k]      = 1'b0;
      assign ld_idx[k]      = '0;
      assign ld_rob_idx[k]  = '0;
      assign ld_rob_flag[k] = 1'b0;
      assign ld_mdp[k]      = '0;
      assign ld_pc[k]       = '0;
    end
  end

endmodule

`default_nettype wire
