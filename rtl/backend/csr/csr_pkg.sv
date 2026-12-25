// Ref: back-end/Exu/include/Csr.h  enum_number_csr_code / enum_csr
`default_nettype none
/* verilator lint_off UNUSEDPARAM */  // package constants are used by other files
package csr_pkg;

  // ---- stored registers (sstatus / sie / sip are views of mstatus / mie / mip and are not stored) ----
  // Keep indices 0..17 unchanged for soc_tb and proof state layout compatibility; append counters at 18..21.
  localparam int NREG = 22;
  localparam int R_MTVEC     = 0;
  localparam int R_MEPC      = 1;
  localparam int R_MCAUSE    = 2;
  localparam int R_MIE       = 3;
  localparam int R_MIP       = 4;
  localparam int R_MTVAL     = 5;
  localparam int R_MSCRATCH  = 6;
  localparam int R_MSTATUS   = 7;
  localparam int R_MIDELEG   = 8;
  localparam int R_MEDELEG   = 9;
  localparam int R_SEPC      = 10;
  localparam int R_STVEC     = 11;
  localparam int R_SCAUSE    = 12;
  localparam int R_SSCRATCH  = 13;
  localparam int R_STVAL     = 14;
  localparam int R_SATP      = 15;
  localparam int R_MHARTID   = 16;
  localparam int R_MISA      = 17;
  localparam int R_MCYCLE    = 18;
  localparam int R_MCYCLEH   = 19;
  localparam int R_MINSTRET  = 20;
  localparam int R_MINSTRETH = 21;

  // Width of per-cycle retired-instruction count from ROB (COMMIT_WIDTH = 8 -> 0..8 requires 4 bits)
  localparam int RETIRE_CNT_W = 4;

  localparam logic [31:0] MISA_RESET = 32'h40141103;  // U/S/M RV32IAMB

  // ---- CSR address table: address, backing register, write mask, read mask ----
  // Includes read-only-zero standard CSRs: mvendorid(f11), marchid(f12), mimpid(f13), mconfigptr(f15),
  // mstatush(310), menvcfg(30a), menvcfgh(31a), senvcfg(10a), mcounteren(306), scounteren(106),
  // and 64-bit machine counters: mcycle(b00), mcycleh(b80), minstret(b02), minstreth(b82).
  localparam int NENT = 35;
  localparam int E_MCYCLE    = 31;
  localparam int E_MCYCLEH   = 32;
  localparam int E_MINSTRET  = 33;
  localparam int E_MINSTRETH = 34;

  localparam logic [11:0] ENT_ADDR [NENT] = '{
    12'h305, 12'h341, 12'h342, 12'h304, 12'h344, 12'h343, 12'h340, 12'h300, 12'h303, 12'h302,
    12'h141, 12'h105, 12'h142, 12'h140, 12'h143, 12'h180, 12'hf14, 12'h301,
    12'h100, 12'h104, 12'h144,
    12'hf11, 12'hf12, 12'hf13, 12'hf15, 12'h310, 12'h30a, 12'h31a, 12'h10a, 12'h306, 12'h106,
    12'hb00, 12'hb80, 12'hb02, 12'hb82
  };
  localparam int ENT_REG [NENT] = '{
    R_MTVEC, R_MEPC, R_MCAUSE, R_MIE, R_MIP, R_MTVAL, R_MSCRATCH, R_MSTATUS, R_MIDELEG, R_MEDELEG,
    R_SEPC, R_STVEC, R_SCAUSE, R_SSCRATCH, R_STVAL, R_SATP, R_MHARTID, R_MISA,
    R_MSTATUS, R_MIE, R_MIP,
    R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID,
    R_MCYCLE, R_MCYCLEH, R_MINSTRET, R_MINSTRETH
  };
  // D13.1/D13.2 + Zfinx: WPRI bits 0/4 (legacy N-ext UIE/UPIE), hardwired-0 FS (bits 14:13, per Zfinx spec with
  // MISA.F=0), RO-0 XS (bits 16:15), RO-0 VS (bits 10:9), and RO summary SD (bit 31, always 0 since FS/XS/VS=0)
  // are excluded from write masks; SSTATUS_MASK exposes only implemented non-zero S-visible bits.
  localparam logic [31:0] MSTATUS_WMASK = 32'h007E19AA;  // TSR/TW/TVM/MXR/SUM/MPRV/MPP/SPP/MPIE/SPIE/MIE/SIE
  localparam logic [31:0] SSTATUS_WMASK = 32'h000C0122;  // MXR/SUM/SPP/SPIE/SIE
  localparam logic [31:0] SSTATUS_MASK  = 32'h000C0122;  // sstatus read mask (FS/XS/VS=0 under Zfinx -> SD bit 31 is 0)
  // Interrupt CSRs per the privileged spec (no N extension; same as the function model):
  //   mie / mip hold SSI/MSI/STI/MTI/SEI/MEI (0xAAA), mideleg holds SSI/STI/SEI (0x222),
  //   the supervisor views sie / sip show only the bits delegated by mideleg (ENT_DELEG), and sip can only write SSIP.
  localparam logic [31:0] MIE_WMASK     = 32'h00000AAA;  // mie
  localparam logic [31:0] MIP_WMASK     = 32'h00000222;  // mip software-writable bits (SSIP/STIP/SEIP)
  localparam logic [31:0] DELEG_MASK    = 32'h00000222;  // mideleg, and the sie view
  localparam logic [31:0] MEDELEG_WMASK = 32'h0000B3FF;  // medeleg (excludes reserved bit 10, M-ecall bit 11, bit 14)
  localparam logic [31:0] SIP_WMASK     = 32'h00000002;  // SSIP
  localparam logic [31:0] EPC_WMASK     = 32'hFFFFFFFC;  // mepc / sepc (IALIGN=32: bits [1:0] hardwired 0)
  localparam logic [31:0] ZERO_MASK     = 32'h00000000;  // read-only / RO-0 CSRs
  localparam logic [31:0] ALL_ONES      = 32'hFFFFFFFF;
  localparam logic [31:0] ENT_WMASK [NENT] = '{
    ALL_ONES, EPC_WMASK, ALL_ONES, MIE_WMASK, MIP_WMASK, ALL_ONES, ALL_ONES, MSTATUS_WMASK, DELEG_MASK, MEDELEG_WMASK,
    EPC_WMASK, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ZERO_MASK, ZERO_MASK,
    SSTATUS_WMASK, DELEG_MASK, SIP_WMASK,
    ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK,
    ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES
  };
  localparam logic [31:0] ENT_RMASK [NENT] = '{
    ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES,
    ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES,
    SSTATUS_MASK, DELEG_MASK, DELEG_MASK,
    ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK,
    ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES
  };
  // entries that are additionally masked by mideleg (sie, sip)
  localparam logic ENT_DELEG [NENT] = '{
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b1, 1'b1,
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0, 1'b0
  };

  // ---- privilege levels ----
  localparam logic [1:0] PRV_U = 2'd0;
  localparam logic [1:0] PRV_S = 2'd1;
  localparam logic [1:0] PRV_M = 2'd3;

  // ---- write command (func3[1:0]) ----
  localparam logic [1:0] WCMD_S = 2'b10;
  localparam logic [1:0] WCMD_C = 2'b11;

  // ---- mstatus bits ----
  localparam int MSTATUS_SIE  = 1;
  localparam int MSTATUS_MIE  = 3;
  localparam int MSTATUS_SPIE = 5;
  localparam int MSTATUS_MPIE = 7;
  localparam int MSTATUS_SPP  = 8;
  localparam int MSTATUS_MPP  = 11;  // [12:11]
  localparam int MSTATUS_FS   = 13;  // [14:13]
  localparam int MSTATUS_MPRV = 17;
  localparam int MSTATUS_SD   = 31;

  // ---- interrupt kinds: bit positions in mip/mie, index 0=software 1=timer 2=external ----
  localparam int NIRQ = 3;
  localparam int IRQ_M_BIT [NIRQ] = '{3, 7, 11};  // MSIP MTIP MEIP
  localparam int IRQ_S_BIT [NIRQ] = '{1, 5, 9};   // SSIP STIP SEIP
  localparam int MIP_MTIP = 7;
  localparam int MIP_SEIP = 9;
  localparam int MIP_MEIP = 11;

  // ---- medeleg bits ----
  localparam int MEDELEG_MA_INST = 0;
  localparam int MEDELEG_ILLEGAL = 2;
  localparam int MEDELEG_BREAKPOINT = 3;
  localparam int MEDELEG_MA_LOAD = 4;
  localparam int MEDELEG_MA_STORE = 6;
  localparam int MEDELEG_U_ECALL = 8;
  localparam int MEDELEG_S_ECALL = 9;
  localparam int MEDELEG_PF_INST = 12;
  localparam int MEDELEG_PF_LOAD = 13;
  localparam int MEDELEG_PF_STORE = 15;

endpackage
/* verilator lint_on UNUSEDPARAM */
`default_nettype wire
