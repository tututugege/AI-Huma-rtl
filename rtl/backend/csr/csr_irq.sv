// Ref: back-end/Exu/Csr.cpp  eval_interrupts / Csr::comb_interrupt
`default_nettype none

// Pending interrupts after mie masking, mideleg delegation and privilege/global-enable gating (D16/D17).
//   M-mode pending [5:0]: MEI(11), MSI(3), MTI(7), undelegated SEI(9), undelegated SSI(1), undelegated STI(5)
//   S-mode pending [2:0]: delegated SEI(9), delegated SSI(1), delegated STI(5)
module csr_irq
  import csr_pkg::*;
  import ttg_cfg_pkg::*;
(
  input  logic [XLEN_BITS-1:0] mstatus,
  input  logic [XLEN_BITS-1:0] mie,
  input  logic [XLEN_BITS-1:0] mip,
  input  logic [XLEN_BITS-1:0] mideleg,
  input  logic [1:0]           privilege,
  output logic [NIRQ_M-1:0]    m_pending,
  output logic [NIRQ_S-1:0]    s_pending,
  output logic                 interrupt_req
);

  logic m_enable, s_enable;
  assign m_enable = (privilege != PRV_M) || mstatus[MSTATUS_MIE];
  assign s_enable = (privilege == PRV_U) || ((privilege == PRV_S) && mstatus[MSTATUS_SIE]);

  // Strict RISC-V Priv §3.1.9 + Sscofpmf index order (index 0 = highest priority)
  assign m_pending[0] = mip[MIP_MEIP]   & mie[MIP_MEIP]   & m_enable;
  assign m_pending[1] = mip[MIP_MSIP]   & mie[MIP_MSIP]   & m_enable;
  assign m_pending[2] = mip[MIP_MTIP]   & mie[MIP_MTIP]   & m_enable;
  assign m_pending[3] = mip[MIP_SEIP]   & mie[MIP_SEIP]   & ~mideleg[MIP_SEIP]   & m_enable;
  assign m_pending[4] = mip[MIP_SSIP]   & mie[MIP_SSIP]   & ~mideleg[MIP_SSIP]   & m_enable;
  assign m_pending[5] = mip[MIP_STIP]   & mie[MIP_STIP]   & ~mideleg[MIP_STIP]   & m_enable;
  assign m_pending[6] = mip[MIP_LCOFIP] & mie[MIP_LCOFIP] & ~mideleg[MIP_LCOFIP] & m_enable;

  assign s_pending[0] = mip[MIP_SEIP]   & mie[MIP_SEIP]   & mideleg[MIP_SEIP]   & s_enable;
  assign s_pending[1] = mip[MIP_SSIP]   & mie[MIP_SSIP]   & mideleg[MIP_SSIP]   & s_enable;
  assign s_pending[2] = mip[MIP_STIP]   & mie[MIP_STIP]   & mideleg[MIP_STIP]   & s_enable;
  assign s_pending[3] = mip[MIP_LCOFIP] & mie[MIP_LCOFIP] & mideleg[MIP_LCOFIP] & s_enable;

  assign interrupt_req = (|m_pending) | (|s_pending);

endmodule

`default_nettype wire
