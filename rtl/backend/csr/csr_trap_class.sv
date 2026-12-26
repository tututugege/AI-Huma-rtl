// Ref: back-end/Exu/Csr.cpp  Csr::comb_exception (MTrap / STrap / cause)
`default_nettype none

// Classifies this cycle's trap: which mode takes it (M wins over S) and the cause word of each mode.
// Note (D08): main fixes RVC_ENABLE=1 (IALIGN=16), so instruction-address-misaligned (cause=0) cannot occur.
module csr_trap_class
  import csr_pkg::*;
  import ttg_cfg_pkg::*;
(
  input  logic [1:0]        privilege,
  input  logic [XLEN_BITS-1:0] medeleg,
  input  logic [NIRQ_M-1:0] m_pending,
  input  logic [NIRQ_S-1:0] s_pending,
  input  logic              interrupt_resp,
  input  logic              ecall,
  input  logic              page_fault_inst,
  input  logic              page_fault_load,
  input  logic              page_fault_store,
  input  logic              misalign_load,
  input  logic              misalign_store,
  input  logic              illegal_inst,
  input  logic              breakpoint,    // ebreak of the semihosting marker sequence: breakpoint exception, cause 3
  output logic              m_trap,
  output logic              s_trap,        // S trap condition; only effective when m_trap is 0
  output logic              m_is_irq,      // mcause[XLEN-1]: M-mode interrupt taken this cycle
  output logic              s_is_irq,      // scause[XLEN-1]: S-mode interrupt taken this cycle
  output logic [3:0]        m_code,
  output logic [3:0]        s_code
);

  // D19: synchronous exceptions taken in M-mode are NEVER delegated to S-mode.
  logic can_deleg;
  logic ecall_u, ecall_s, ecall_m;
  logic d_u, d_s, d_pfi, d_mal, d_mas, d_pfl, d_pfs, d_ill, d_bp;
  assign can_deleg = (privilege != PRV_M);
  assign ecall_u = ecall & (privilege == PRV_U);
  assign ecall_s = ecall & (privilege == PRV_S);
  assign ecall_m = ecall & (privilege == PRV_M);
  assign d_u   = medeleg[MEDELEG_U_ECALL]    & can_deleg;
  assign d_s   = medeleg[MEDELEG_S_ECALL]    & can_deleg;
  assign d_pfi = medeleg[MEDELEG_PF_INST]    & can_deleg;
  assign d_mal = medeleg[MEDELEG_MA_LOAD]    & can_deleg;
  assign d_mas = medeleg[MEDELEG_MA_STORE]   & can_deleg;
  assign d_pfl = medeleg[MEDELEG_PF_LOAD]    & can_deleg;
  assign d_pfs = medeleg[MEDELEG_PF_STORE]   & can_deleg;
  assign d_ill = medeleg[MEDELEG_ILLEGAL]    & can_deleg;
  assign d_bp  = medeleg[MEDELEG_BREAKPOINT] & can_deleg;

  logic m_irq_any, s_irq_any;
  assign m_irq_any = |m_pending;
  assign s_irq_any = |s_pending;
  assign m_is_irq  = m_irq_any & interrupt_resp;
  assign s_is_irq  = s_irq_any & interrupt_resp;

  assign m_trap = m_is_irq | (ecall_u & ~d_u) | (ecall_s & ~d_s) | ecall_m
                | (page_fault_inst & ~d_pfi) | (misalign_load & ~d_mal) | (misalign_store & ~d_mas)
                | (page_fault_load & ~d_pfl) | (page_fault_store & ~d_pfs)
                | (illegal_inst & ~d_ill) | (breakpoint & ~d_bp);
  assign s_trap = s_is_irq | (ecall_u & d_u) | (ecall_s & d_s)
                | (page_fault_inst & d_pfi) | (misalign_load & d_mal) | (misalign_store & d_mas)
                | (page_fault_load & d_pfl) | (page_fault_store & d_pfs)
                | (illegal_inst & d_ill) | (breakpoint & d_bp);

  // D16/D17/D18 + Sscofpmf: strict RISC-V Priv §3.1.9 cause priority (index 0 = highest priority).
  // M-mode IRQs: MEI(11)>MSI(3)>MTI(7)>undelegated SEI(9)>SSI(1)>STI(5)>LCOFI(13); M-ecall is 11.
  // S-mode IRQs: delegated SEI(9) > SSI(1) > STI(5) > LCOFI(13).
  localparam int NM = 17;
  localparam int NS = 13;
  logic [NM-1:0] m_cond;
  logic [NS-1:0] s_cond;
  logic [3:0]    m_codes [NM];
  logic [3:0]    s_codes [NS];

  always_comb begin
    m_cond[0]  = m_pending[0] & interrupt_resp;  // MEI (11)
    m_cond[1]  = m_pending[1] & interrupt_resp;  // MSI (3)
    m_cond[2]  = m_pending[2] & interrupt_resp;  // MTI (7)
    m_cond[3]  = m_pending[3] & interrupt_resp;  // undelegated SEI (9)
    m_cond[4]  = m_pending[4] & interrupt_resp;  // undelegated SSI (1)
    m_cond[5]  = m_pending[5] & interrupt_resp;  // undelegated STI (5)
    m_cond[6]  = m_pending[6] & interrupt_resp;  // undelegated LCOFI (13)
    m_cond[7]  = ecall_m;                        // M-mode ECALL (11, D18)
    m_cond[8]  = ecall_u & ~d_u;                 // U-mode ECALL (8)
    m_cond[9]  = ecall_s & ~d_s;                 // S-mode ECALL (9)
    m_cond[10] = page_fault_inst  & ~d_pfi;      // Inst PF (12)
    m_cond[11] = misalign_load    & ~d_mal;      // Load misaligned (4)
    m_cond[12] = misalign_store   & ~d_mas;      // Store/AMO misaligned (6)
    m_cond[13] = page_fault_load  & ~d_pfl;      // Load PF (13)
    m_cond[14] = page_fault_store & ~d_pfs;      // Store PF (15)
    m_cond[15] = breakpoint       & ~d_bp;       // Breakpoint (3)
    m_cond[16] = illegal_inst     & ~d_ill;      // Illegal inst (2)

    s_cond[0]  = s_pending[0] & interrupt_resp;  // delegated SEI (9)
    s_cond[1]  = s_pending[1] & interrupt_resp;  // delegated SSI (1)
    s_cond[2]  = s_pending[2] & interrupt_resp;  // delegated STI (5)
    s_cond[3]  = s_pending[3] & interrupt_resp;  // delegated LCOFI (13)
    s_cond[4]  = ecall_s & d_s;                  // S-mode ECALL (9)
    s_cond[5]  = ecall_u & d_u;                  // U-mode ECALL (8)
    s_cond[6]  = page_fault_inst  & d_pfi;       // Inst PF (12)
    s_cond[7]  = misalign_load    & d_mal;       // Load misaligned (4)
    s_cond[8]  = misalign_store   & d_mas;       // Store/AMO misaligned (6)
    s_cond[9]  = page_fault_load  & d_pfl;       // Load PF (13)
    s_cond[10] = page_fault_store & d_pfs;       // Store PF (15)
    s_cond[11] = breakpoint       & d_bp;        // Breakpoint (3)
    s_cond[12] = illegal_inst     & d_ill;       // Illegal inst (2)
  end

  assign m_codes = '{4'd11, 4'd3, 4'd7, 4'd9, 4'd1, 4'd5, 4'd13, 4'd11, 4'd8,
                     4'd9, 4'd12, 4'd4, 4'd6, 4'd13, 4'd15, 4'd3, 4'd2};
  assign s_codes = '{4'd9,  4'd1, 4'd5, 4'd13, 4'd9, 4'd8, 4'd12, 4'd4, 4'd6, 4'd13, 4'd15, 4'd3, 4'd2};

  csr_cause_sel #(.N(NM)) u_m_cause (.cond(m_cond), .code(m_codes), .cause_code(m_code));
  csr_cause_sel #(.N(NS)) u_s_cause (.cond(s_cond), .code(s_codes), .cause_code(s_code));

endmodule

`default_nettype wire
