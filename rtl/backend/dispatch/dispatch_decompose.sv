// Ref: back-end/Dispatch.cpp  Dispatch::decompose_inst / make_dis_iss_uop
`default_nettype none

// Splits one instruction into its micro-ops using pre-decoded static attributes (dis_dec_t).
// Every instruction yields at most one uop of each kind (INT, LD, STA, STD, BR, FP):
//   STORE -> STA+STD     JAL/JALR -> single-uop BR(jump)     AMO.LR -> LD     AMO.SC -> STA+STD
//   AMO.rmw -> LD+STA+STD     BR -> BR     LOAD -> LD     everything else -> one INT uop
module dispatch_decompose
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  dis_iss_uop_t               base,        // make_dis_iss_uop(): the instruction as one uop
  /* verilator lint_off UNUSEDSIGNAL */  // only decompose-relevant fields of pre-decoded dis_dec_t are read
  input  dis_dec_t                   dec,         // pre-decoded static attributes from dispatch_inst_stage
  /* verilator lint_on UNUSEDSIGNAL */
  output dis_iss_uop_t               uop_k [K_NUM]
);

  // ---- K_INT: ALU-class ops, CSR/system ops, I2F ----
  always_comb begin
    uop_k[K_INT]    = base;
    uop_k[K_INT].op = dec.int_op;
  end

  // ---- K_LD: LOAD, AMO.LR, load half of AMO.rmw ----
  always_comb begin
    uop_k[K_LD]    = base;
    uop_k[K_LD].op = UOP_LOAD;
    if (dec.cls.is_amo) uop_k[K_LD].src2_en = 1'b0;
  end

  // ---- K_STA: address half of STORE / AMO.SC / AMO.rmw ----
  always_comb begin
    uop_k[K_STA]         = base;
    uop_k[K_STA].op      = UOP_STA;
    uop_k[K_STA].src2_en = 1'b0;                           // address uses src1 only
    if (dec.cls.is_amo) uop_k[K_STA].dest_en = dec.cls.is_amo_sc;  // SC returns its 0/1 on the STA writeback
  end

  // ---- K_STD: data half of STORE / AMO.SC / AMO.rmw ----
  always_comb begin
    uop_k[K_STD]    = base;
    uop_k[K_STD].op = UOP_STD;
    if (dec.cls.is_amo) begin
      uop_k[K_STD].is_atomic = 1'b1;
      uop_k[K_STD].dest_en   = 1'b0;
    end
    if (dec.std_clr_src1) uop_k[K_STD].src1_en = 1'b0;
    if (dec.is_plain_st)  uop_k[K_STD].src2_en = 1'b1;
    if (dec.is_amo_rmw) begin   // data uop waits for the loaded old value (not for SWAP)
      uop_k[K_STD].src1_preg = base.dest_preg;
      uop_k[K_STD].src1_busy = !dec.is_amo_swap;
    end
  end

  // ---- K_BR: conditional branch or single-uop JAL/JALR (keeps dest_en for link value pc + ilen) ----
  always_comb begin
    uop_k[K_BR]         = base;
    uop_k[K_BR].op      = dec.br_op;
    uop_k[K_BR].src1_en = dec.br_src1_en;
    uop_k[K_BR].src2_en = dec.br_src2_en;
  end

  // ---- K_FP: FMA / FDIV / MISC units (F/D) ----
  always_comb begin
    uop_k[K_FP]    = base;
    uop_k[K_FP].op = dec.fp_op;
  end

endmodule

`default_nettype wire
