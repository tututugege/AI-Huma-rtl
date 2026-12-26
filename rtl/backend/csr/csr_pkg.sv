// Ref: back-end/Exu/include/Csr.h  enum_number_csr_code / enum_csr
`default_nettype none
package csr_pkg;
  import ttg_cfg_pkg::*;

  // ---- stored registers (sstatus / sie / sip are views of mstatus / mie / mip and are not stored) ----
  localparam int NREG = 28;
  localparam int R_MTVEC         = 0;
  localparam int R_MEPC          = 1;
  localparam int R_MCAUSE        = 2;
  localparam int R_MIE           = 3;
  localparam int R_MIP           = 4;
  localparam int R_MTVAL         = 5;
  localparam int R_MSCRATCH      = 6;
  localparam int R_MSTATUS       = 7;
  localparam int R_MIDELEG       = 8;
  localparam int R_MEDELEG       = 9;
  localparam int R_SEPC          = 10;
  localparam int R_STVEC         = 11;
  localparam int R_SCAUSE        = 12;
  localparam int R_SSCRATCH      = 13;
  localparam int R_STVAL         = 14;
  localparam int R_SATP          = 15;
  localparam int R_MHARTID       = 16;
  localparam int R_MISA          = 17;
  localparam int R_FCSR          = 18;   // {frm[2:0], fflags[4:0]} (F/D)
  localparam int R_MENVCFG       = 19;   // 0x30A: STCE (bit 63) | FIOM (bit 0)
  localparam int R_SENVCFG       = 20;   // 0x10A: FIOM (bit 0)
  localparam int R_STIMECMP      = 21;   // 0x14D: Sstc supervisor timer compare (64b)
  localparam int R_MCOUNTEREN    = 22;   // 0x306: IR|TM|CY ([2:0])
  localparam int R_SCOUNTEREN    = 23;   // 0x106: IR|TM|CY ([2:0])
  localparam int R_MCOUNTINHIBIT = 24;   // 0x320: IR (bit 2) | CY (bit 0)
  localparam int R_MCYCLE        = 25;   // 0xB00 (RO alias 0xC00 cycle)
  localparam int R_MINSTRET      = 26;   // 0xB02 (RO alias 0xC02 instret)
  localparam int R_MTIME         = 27;   // 1-cycle registered CLINT mtime mirror (RO 0xC01 time)

  // misa: MXL = 2 (rv64) in the top two bits; extensions A(0) B(1) I(8) M(12) S(18) U(20)
  // (F/D adds F(5) and D(3); RVC=1 adds C(2))
  localparam logic [63:0] MISA_C = (RVC_ENABLE != 0) ? 64'h4 : 64'h0;
  localparam logic [XLEN_BITS-1:0] MISA_RESET =
      XLEN_BITS'(64'h8000000000141103 | 64'h28 | MISA_C);

  // mstatus reset: rv64 UXL = SXL = 2

  localparam logic [XLEN_BITS-1:0] MSTATUS_RESET = XLEN_BITS'(64'hA00000000);

  // ---- CSR address table: address, backing register, write mask, read mask ----
  localparam int NENT = 39;   // 21 base + 3 FP + 4 RO-0 Machine Info + 11 RVA22/23 (envcfg/sstc/zicntr)
  localparam logic [11:0] ENT_ADDR [NENT] = '{
    12'h305, 12'h341, 12'h342, 12'h304, 12'h344, 12'h343, 12'h340, 12'h300, 12'h303, 12'h302,
    12'h141, 12'h105, 12'h142, 12'h140, 12'h143, 12'h180, 12'hf14, 12'h301,
    12'h100, 12'h104, 12'h144,
    12'h001, 12'h002, 12'h003,
    12'hf11, 12'hf12, 12'hf13, 12'hf15,
    12'h30a, 12'h10a, 12'h14d, 12'h306, 12'h106, 12'h320, 12'hb00, 12'hb02,
    12'hc00, 12'hc01, 12'hc02
  };
  localparam int ENT_REG [NENT] = '{
    R_MTVEC, R_MEPC, R_MCAUSE, R_MIE, R_MIP, R_MTVAL, R_MSCRATCH, R_MSTATUS, R_MIDELEG, R_MEDELEG,
    R_SEPC, R_STVEC, R_SCAUSE, R_SSCRATCH, R_STVAL, R_SATP, R_MHARTID, R_MISA,
    R_MSTATUS, R_MIE, R_MIP,
    R_FCSR, R_FCSR, R_FCSR,
    R_MHARTID, R_MHARTID, R_MHARTID, R_MHARTID,
    R_MENVCFG, R_SENVCFG, R_STIMECMP, R_MCOUNTEREN, R_SCOUNTEREN, R_MCOUNTINHIBIT, R_MCYCLE, R_MINSTRET,
    R_MCYCLE, R_MTIME, R_MINSTRET
  };
  // with F/D the SD bit (bit XLEN-1) is read-only and derived from FS (csr_read), not stored.
  // Masks aligned with native Spike RV64GC+Sv39+Zicntr+Sstc (D02/D03/D04/D10/D11/D13/D15):
  //   MSTATUS_WMASK: TSR|TW|TVM|MXR|SUM|MPRV|FS|MPP|SPP|MPIE|SPIE|MIE|SIE (no XS/UPIE/UIE)
  //   SSTATUS_WMASK: MXR|SUM|FS|SPP|SPIE|SIE (UXL read-only)
  localparam logic [XLEN_BITS-1:0] MSTATUS_WMASK       = XLEN_BITS'(64'h00000000007E79AA);
  localparam logic [XLEN_BITS-1:0] SSTATUS_MASK        = XLEN_BITS'(64'h00000003000C6122);  // sstatus read (SD derived)
  localparam logic [XLEN_BITS-1:0] SSTATUS_WMASK       = XLEN_BITS'(64'h00000000000C6122);  // UXL read-only
  // Interrupt CSRs per the privileged spec + Sscofpmf (no N extension):
  //   mie holds SSI/MSI/STI/MTI/SEI/MEI/LCOFI (0x2AAA), mip SW-writable bits are SSI/STI/SEI/LCOFI (0x2222, D11),
  //   mideleg holds SSI/STI/SEI/LCOFI (0x2222), sie/sip masked by mideleg (ENT_DELEG), sip writes SSIP|LCOFIP (0x2002).
  localparam logic [XLEN_BITS-1:0] MIE_WMASK           = XLEN_BITS'(32'h00002AAA);
  localparam logic [XLEN_BITS-1:0] MIP_WMASK           = XLEN_BITS'(32'h00002222);  // D11 + Sscofpmf LCOFIP(13)
  localparam logic [XLEN_BITS-1:0] DELEG_MASK          = XLEN_BITS'(32'h00002222);  // mideleg, and the sie view
  localparam logic [XLEN_BITS-1:0] SIP_WMASK           = XLEN_BITS'(32'h00002002);  // SSIP(1) | LCOFIP(13)
  localparam logic [XLEN_BITS-1:0] MEDELEG_WMASK       = XLEN_BITS'(64'h000000000000B3FE);  // D10: Spike WARL mask
  localparam logic [XLEN_BITS-1:0] MENVCFG_WMASK       = XLEN_BITS'(64'h8000000000000001);  // Sstc STCE(63) | FIOM(0)
  localparam logic [XLEN_BITS-1:0] SENVCFG_WMASK       = XLEN_BITS'(64'h0000000000000001);  // FIOM(0)
  localparam logic [XLEN_BITS-1:0] COUNTEREN_WMASK     = XLEN_BITS'(64'h00000000000007FF);  // Zicntr+8 HPM [10:0]
  localparam logic [XLEN_BITS-1:0] MCOUNTINHIBIT_WMASK = XLEN_BITS'(64'h00000000000007FD);  // bit 1 RO-0
  // Sscofpmf: OF(63)|MINH(62)|SINH(61)|UINH(60)|EV_SEL[7:0]
  localparam logic [XLEN_BITS-1:0] MHPMEVENT_WMASK     = XLEN_BITS'(64'hF0000000000000FF);
  localparam logic [XLEN_BITS-1:0] TVEC_WMASK          = ~XLEN_BITS'(2);                    // D15: MODE 2->0, 3->1
  localparam logic [XLEN_BITS-1:0] EPC_WMASK           = (RVC_ENABLE != 0) ? ~XLEN_BITS'(1) : ~XLEN_BITS'(3);  // D04
  localparam logic [XLEN_BITS-1:0] ZERO_MASK           = '0;                                // D02/D03: RO CSRs
  localparam logic [XLEN_BITS-1:0] ALL_ONES            = '1;
  // view masks (CSR-visible bits, before the shift into the stored register)
  localparam logic [XLEN_BITS-1:0] ENT_WMASK [NENT] = '{
    TVEC_WMASK, EPC_WMASK, ALL_ONES, MIE_WMASK, MIP_WMASK, ALL_ONES, ALL_ONES, MSTATUS_WMASK, DELEG_MASK, MEDELEG_WMASK,
    EPC_WMASK, TVEC_WMASK, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ZERO_MASK, ZERO_MASK,
    SSTATUS_WMASK, DELEG_MASK, SIP_WMASK,
    XLEN_BITS'(32'h1F), XLEN_BITS'(32'h7), XLEN_BITS'(32'hFF),
    ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK,
    MENVCFG_WMASK, SENVCFG_WMASK, ALL_ONES, COUNTEREN_WMASK, COUNTEREN_WMASK, MCOUNTINHIBIT_WMASK, ALL_ONES, ALL_ONES,
    ZERO_MASK, ZERO_MASK, ZERO_MASK
  };
  localparam logic [XLEN_BITS-1:0] ENT_RMASK [NENT] = '{
    ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES,
    ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES,
    SSTATUS_MASK, DELEG_MASK, DELEG_MASK,
    XLEN_BITS'(32'h1F), XLEN_BITS'(32'h7), XLEN_BITS'(32'hFF),
    ZERO_MASK, ZERO_MASK, ZERO_MASK, ZERO_MASK,
    ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES, ALL_ONES,
    ALL_ONES, ALL_ONES, ALL_ONES
  };
  // bit position of the CSR's bit 0 inside the stored register (frm sits above fflags in fcsr)
  localparam int ENT_SHIFT [NENT] = '{
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 5, 0,
    0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0
  };
  // views of mstatus that show the derived SD bit (mstatus, sstatus)
  localparam logic ENT_SD [NENT] = '{
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b1, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0
  };
  localparam int MSTATUS_FS   = 13;   // [14:13]
  localparam int MENVCFG_STCE = 63;   // Sstc enable bit in menvcfg

  // ---- Zihpm / Sscofpmf CSR addresses & 20-event hardware HPM bus ----
  localparam logic [11:0] CSR_SCOUNTOVF = 12'hda0;
  localparam int HPM_EV_NUM = 20;
  localparam logic [7:0] HPM_EV_SEL [HPM_EV_NUM] = '{
    8'd1,  8'd2,  8'd3,  8'd4,  8'd5,  8'd6,
    8'd11, 8'd12, 8'd13, 8'd14, 8'd15, 8'd16, 8'd17, 8'd21,
    8'd32, 8'd33, 8'd34, 8'd35, 8'd42, 8'd43
  };
  // entries that are additionally masked by mideleg (sie, sip)
  localparam logic ENT_DELEG [NENT] = '{
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b1, 1'b1,
    1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
    1'b0, 1'b0, 1'b0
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
  localparam int MSTATUS_MPRV = 17;  // D06
  localparam int MSTATUS_TVM  = 20;  // D01/D07
  localparam int MSTATUS_TW   = 21;  // WFI timeout wait
  localparam int MSTATUS_TSR  = 22;  // D05

  // ---- interrupt kinds: bit positions in mip/mie; D16/D17 + Sscofpmf priority MEI>MSI>MTI>SEI>SSI>STI>LCOFI ----
  localparam int NIRQ_M = 7;  // M-mode: MEI(11), MSI(3), MTI(7), undelegated SEI(9), SSI(1), STI(5), LCOFI(13)
  localparam int NIRQ_S = 4;  // S-mode: delegated SEI(9), SSI(1), STI(5), LCOFI(13)
  localparam int MIP_SSIP   = 1;
  localparam int MIP_MSIP   = 3;
  localparam int MIP_STIP   = 5;
  localparam int MIP_MTIP   = 7;
  localparam int MIP_SEIP   = 9;
  localparam int MIP_MEIP   = 11;
  localparam int MIP_LCOFIP = 13;

  // ---- medeleg bits ----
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
`default_nettype wire
