// Ref: back-end/Exu/include/Fu.h  SduUnit
`default_nettype none

// Store-data unit: pure pass-through of src2_rdata (AMO.RMW ALU runs post-STQ in LSU lp_amo).
module sdu
  import ttg_cfg_pkg::*;
(
  input  logic [XLEN_BITS-1:0] src2_rdata,
  output logic [XLEN_BITS-1:0] result
);

  assign result = src2_rdata;

endmodule

`default_nettype wire
