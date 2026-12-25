// Ref: back-end/Exu/Exu.cpp  class Exu (non-stalling per-port pipeline registers port_slot_valid / port_slot)
`default_nettype none

module exu_ctrl_slot
  import ttg_cfg_pkg::*;
  import exu_ctrl_pkg::*;
  import exu_fu_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     flush,
  input  logic                     mispred,
  input  logic [ROB_IDX_WIDTH-1:0] kill_rob_idx,
  input  logic                     kill_rob_flag,
  input  logic [ISSUE_WIDTH-1:0]   iss_valid,
  input  xc_inst_t                 iss_inst [ISSUE_WIDTH],
  input  logic [CSR_IDX_WIDTH-1:0] iss_csr_idx,
  output logic [N_FU-1:0]          fu_en,
  output logic [N_FU-1:0]          fu_occ,
  output xc_inst_t                 fu_inst [N_FU],
  output alu_ctl_t                 alu_ctl [ALU_NUM],
  output logic [CSR_IDX_WIDTH-1:0] csr_idx
);

  localparam logic [31:0] ALU_OPS = 32'(xc_kind_mask(XC_K_ALU));

  logic [ISSUE_WIDTH-1:0]   port_load, port_unkilled;
  xc_inst_t                 slot_q [ISSUE_WIDTH];
  xc_inst_t                 slot_d [ISSUE_WIDTH];
  alu_ctl_t                 alu_ctl_q [ALU_NUM];
  alu_ctl_t                 alu_ctl_d [ALU_NUM];
  logic [CSR_IDX_WIDTH-1:0] csr_idx_q, csr_idx_d;

  for (genvar p = 0; p < ISSUE_WIDTH; p++) begin : g_port
    logic     slot_killed;
    xc_inst_t inst_in;
    always_comb begin
      slot_killed      = xc_killed(mispred, slot_q[p].rob_idx, slot_q[p].rob_flag, kill_rob_idx, kill_rob_flag);
      port_unkilled[p] = !flush && !slot_killed;
      port_load[p]     = !flush && iss_valid[p] &&
                         !xc_killed(mispred, iss_inst[p].rob_idx, iss_inst[p].rob_flag, kill_rob_idx, kill_rob_flag);
      // RR-stage operand pre-selection for ALU ops: resolve src1_is_pc (Port 4/5 only per ISU) and
      // src2_is_imm before slot_q; omit the dead hold-mux when !port_load since fu_occ_q clears to 0
      // on the next cycle (0-gate direct D-pin capture for Port 0..3 src1_rdata and Port 6..12 operands).
      inst_in = iss_inst[p];
      if ((p < ALU_NUM) && ALU_OPS[iss_inst[p].op]) begin
        if (p >= IQ_BR_PORT_BASE) begin
          inst_in.src1_rdata = iss_inst[p].src1_is_pc ? iss_inst[p].pc : iss_inst[p].src1_rdata;
        end
        inst_in.src2_rdata = iss_inst[p].src2_is_imm ? XLEN_BITS'($signed(iss_inst[p].imm)) : iss_inst[p].src2_rdata;
      end
      slot_d[p] = inst_in;
    end

    always_ff @(posedge clk) begin
      if (!rst_n) slot_q[p] <= '0;
      else        slot_q[p] <= slot_d[p];
    end

`ifndef SYNTHESIS
    if (p < IQ_BR_PORT_BASE) begin : g_chk_nopc
      always_ff @(posedge clk) if (rst_n && port_load[p] && ALU_OPS[iss_inst[p].op]) begin
        assert (!iss_inst[p].src1_is_pc)
          else $error("exu_ctrl_slot: port %0d received src1_is_pc=1 (only Port 4/5 allow PC-ALU)", p);
      end
    end
`endif
  end

  // RR-stage ALU control pre-decode registered alongside slot_q
  for (genvar i = 0; i < ALU_NUM; i++) begin : g_alu_ctl
    localparam int PORT = xc_fu_port(xc_kind_fu(XC_K_ALU, i));
    always_comb begin
      alu_ctl_d[i] = port_load[PORT]
                   ? alu_decode_fn(iss_inst[PORT].op, iss_inst[PORT].func3, iss_inst[PORT].func7,
                                   iss_inst[PORT].src2_is_imm, iss_inst[PORT].is_word, iss_inst[PORT].imm[4:0])
                   : alu_ctl_q[i];
      alu_ctl[i]   = alu_ctl_q[i];
    end
    always_ff @(posedge clk) begin
      if (!rst_n) alu_ctl_q[i] <= '0;
      else        alu_ctl_q[i] <= alu_ctl_d[i];
    end
  end

  // fu_occ_q[f] = registered (port_load[PORT] && in_match), strictly equivalent to (valid_q[PORT] && fu_match_q[f])
  logic [N_FU-1:0] fu_occ_q, fu_occ_d;
  for (genvar f = 0; f < N_FU; f++) begin : g_fu
    localparam int PORT = xc_fu_port(f);
    localparam logic [31:0] KIND_OPS = 32'(xc_kind_mask(xc_fu_kind(f)));
    logic in_match;
    always_comb begin
      in_match    = KIND_OPS[iss_inst[PORT].op];
      fu_occ_d[f] = port_load[PORT] && in_match;
      fu_en[f]    = fu_occ_q[f] && port_unkilled[PORT];
      fu_occ[f]   = fu_occ_q[f];
      fu_inst[f]  = slot_q[PORT];
    end
    always_ff @(posedge clk) begin
      if (!rst_n) fu_occ_q[f] <= 1'b0;
      else        fu_occ_q[f] <= fu_occ_d[f];
    end
  end

  localparam logic [31:0] CSR_OPS = 32'(xc_kind_mask(XC_K_CSR));
  always_comb begin
    csr_idx_d = (port_load[CSR_PORT] && CSR_OPS[iss_inst[CSR_PORT].op]) ? iss_csr_idx : csr_idx_q;
    csr_idx   = csr_idx_q;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) csr_idx_q <= '0;
    else        csr_idx_q <= csr_idx_d;
  end

endmodule

`default_nettype wire
