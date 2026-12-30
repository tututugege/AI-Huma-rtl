// Ref: back-end/Rob.cpp  class Rob  (comb_complete: factored producer-subset write-back payload extraction)
`default_nettype none

module rob_wb_decode
  import ttg_cfg_pkg::*;
  import rob_pkg::*;
(
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: non-producer channels' fault/fflags/op fields are unused by design
  input  rob_wb_t    wb [ROB_WB_WIDTH],
  /* verilator lint_on UNUSEDSIGNAL */
  output rob_wb_ev_t wb_ev
);

  for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_ld
    assign wb_ev.ld_pf_load[k]  = wb[ROB_WB_LD_BASE + k].pf_load;
    assign wb_ev.ld_pf_store[k] = wb[ROB_WB_LD_BASE + k].pf_store;
    assign wb_ev.ld_ma_load[k]  = wb[ROB_WB_LD_BASE + k].ma_load;
    assign wb_ev.ld_ma_store[k] = wb[ROB_WB_LD_BASE + k].ma_store;
  end

  for (genvar k = 0; k < LSU_STA_COUNT; k++) begin : g_sta
    assign wb_ev.sta_pf_store[k] = wb[ROB_WB_STA_BASE + k].pf_store;
    assign wb_ev.sta_ma_store[k] = wb[ROB_WB_STA_BASE + k].ma_store;
  end

  for (genvar k = 0; k < ROB_FP_EV_NUM; k++) begin : g_fp
    localparam int P = rob_fp_ev_port(k);
    assign wb_ev.fp_illegal[k] = wb[P].illegal;
    assign wb_ev.fp_fflags[k]  = wb[P].fflags;
  end

endmodule

`default_nettype wire
