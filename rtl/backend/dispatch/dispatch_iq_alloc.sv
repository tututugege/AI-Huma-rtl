// Ref: back-end/Dispatch.cpp  Dispatch::comb_dispatch (IQ capacity check and 1-bit parallel rank assignment)
`default_nettype none

// Issue-queue port allocation (7 physical IQs: INT0, LD0, LD1, STA, STD, FP, INT1):
//   - Every instruction sends <= 1 uop per physical IQ.
//   - Wave 10 H5b: IQ_LD0/IQ_LD1 and IQ_STA/IQ_STD capacity checks are fused into dispatch_lsu_alloc's
//     ld_pfx_ok / st_pfx_ok, so fit_pfx only tracks IQ_INT, IQ_INT1, and IQ_FP via monotone XOR-free
//     threshold trees (dis_mono_pfx_ge8), producing a monotone decreasing prefix fit_pfx[0..7] and
//     direct one-hot port selectors iq_owner_raw[7][4][8] (zero ttg_popcount, zero 3-bit comparators).
module dispatch_iq_alloc
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic [NUM_SLOTS-1:0]                      has_iq_int,
  input  logic [NUM_SLOTS-1:0]                      has_iq_int1,
  input  logic [NUM_SLOTS-1:0]                      has_iq_fp,
  input  logic [IQ_PORTS*NUM_SLOTS-1:0]             ld0_owner_raw,
  input  logic [IQ_PORTS*NUM_SLOTS-1:0]             ld1_owner_raw,
  input  logic [STQ_ACTIVE*NUM_SLOTS-1:0]           st_owner_raw,
  input  logic [IQ_READY_NUM_WIDTH-1:0]             rdy_int0,
  input  logic [IQ_READY_NUM_WIDTH-1:0]             rdy_int1,
  input  logic [IQ_READY_NUM_WIDTH-1:0]             rdy_fp,
  output logic [IQ_NUM*IQ_PORTS*NUM_SLOTS-1:0]      iq_owner_raw, // [((q*IQ_PORTS)+s)*NUM_SLOTS+i]
  output logic [NUM_SLOTS-1:0]                      fit_pfx       // INT0/INT1/FP fit for all lanes 0..i
);

`ifndef SYNTHESIS
  if (NUM_SLOTS != 8 || IQ_PORTS != 4 || STQ_ACTIVE != IQ_PORTS) begin : g_geom_chk
    $error("dispatch_iq_alloc: expects NUM_SLOTS==8, IQ_PORTS==4, STQ_ACTIVE==4");
  end
`endif

  // Helper: monotone XOR-free prefix fit and 4-port one-hot owner selectors for an EW=4 IQ
  logic [NUM_SLOTS-1:0]            pfx_ok_int0, pfx_ok_int1, pfx_ok_fp;
  logic [IQ_PORTS*NUM_SLOTS-1:0]   owner_int0, owner_int1, owner_fp;

  // ---- IQ_INT (INT0) ----
  dis_mono_ge8_t       int0_ge_pfx;
  logic [IQ_PORTS:1]   int0_rdy_ge;
  assign int0_ge_pfx = dis_mono_pfx_ge8(has_iq_int);
  always_comb begin
    for (int k = 1; k <= IQ_PORTS; k++) int0_rdy_ge[k] = (rdy_int0 >= IQ_READY_NUM_WIDTH'(k));
    for (int i = 0; i < NUM_SLOTS; i++) begin
      pfx_ok_int0[i] = !(|(int0_ge_pfx[i][IQ_PORTS+1:1] & {1'b1, ~int0_rdy_ge[IQ_PORTS:1]}));
    end
    for (int s = 0; s < IQ_PORTS; s++) begin
      owner_int0[s * NUM_SLOTS + 0] = has_iq_int[0] && (s == 0);
      for (int i = 1; i < NUM_SLOTS; i++) begin
        if (s == 0)
          owner_int0[s * NUM_SLOTS + i] = has_iq_int[i] && !int0_ge_pfx[i-1][1];
        else
          owner_int0[s * NUM_SLOTS + i] = has_iq_int[i] && int0_ge_pfx[i-1][s] && !int0_ge_pfx[i-1][s+1];
      end
    end
  end

  // ---- IQ_INT1 ----
  dis_mono_ge8_t       int1_ge_pfx;
  logic [IQ_PORTS:1]   int1_rdy_ge;
  assign int1_ge_pfx = dis_mono_pfx_ge8(has_iq_int1);
  always_comb begin
    for (int k = 1; k <= IQ_PORTS; k++) int1_rdy_ge[k] = (rdy_int1 >= IQ_READY_NUM_WIDTH'(k));
    for (int i = 0; i < NUM_SLOTS; i++) begin
      pfx_ok_int1[i] = !(|(int1_ge_pfx[i][IQ_PORTS+1:1] & {1'b1, ~int1_rdy_ge[IQ_PORTS:1]}));
    end
    for (int s = 0; s < IQ_PORTS; s++) begin
      owner_int1[s * NUM_SLOTS + 0] = has_iq_int1[0] && (s == 0);
      for (int i = 1; i < NUM_SLOTS; i++) begin
        if (s == 0)
          owner_int1[s * NUM_SLOTS + i] = has_iq_int1[i] && !int1_ge_pfx[i-1][1];
        else
          owner_int1[s * NUM_SLOTS + i] = has_iq_int1[i] && int1_ge_pfx[i-1][s] && !int1_ge_pfx[i-1][s+1];
      end
    end
  end

  // ---- IQ_FP ----
  dis_mono_ge8_t       fp_ge_pfx;
  logic [IQ_PORTS:1]   fp_rdy_ge;
  assign fp_ge_pfx = dis_mono_pfx_ge8(has_iq_fp);
  always_comb begin
    for (int k = 1; k <= IQ_PORTS; k++) fp_rdy_ge[k] = (rdy_fp >= IQ_READY_NUM_WIDTH'(k));
    for (int i = 0; i < NUM_SLOTS; i++) begin
      pfx_ok_fp[i] = !(|(fp_ge_pfx[i][IQ_PORTS+1:1] & {1'b1, ~fp_rdy_ge[IQ_PORTS:1]}));
    end
    for (int s = 0; s < IQ_PORTS; s++) begin
      owner_fp[s * NUM_SLOTS + 0] = has_iq_fp[0] && (s == 0);
      for (int i = 1; i < NUM_SLOTS; i++) begin
        if (s == 0)
          owner_fp[s * NUM_SLOTS + i] = has_iq_fp[i] && !fp_ge_pfx[i-1][1];
        else
          owner_fp[s * NUM_SLOTS + i] = has_iq_fp[i] && fp_ge_pfx[i-1][s] && !fp_ge_pfx[i-1][s+1];
      end
    end
  end

  assign fit_pfx = pfx_ok_int0 & pfx_ok_int1 & pfx_ok_fp;

  always_comb begin
    iq_owner_raw = '0;
    iq_owner_raw[IQ_INT  * IQ_PORTS * NUM_SLOTS +: IQ_PORTS * NUM_SLOTS] = owner_int0;
    iq_owner_raw[IQ_LD0  * IQ_PORTS * NUM_SLOTS +: IQ_PORTS * NUM_SLOTS] = ld0_owner_raw;
    iq_owner_raw[IQ_LD1  * IQ_PORTS * NUM_SLOTS +: IQ_PORTS * NUM_SLOTS] = ld1_owner_raw;
    iq_owner_raw[IQ_STA  * IQ_PORTS * NUM_SLOTS +: IQ_PORTS * NUM_SLOTS] = st_owner_raw;
    iq_owner_raw[IQ_STD  * IQ_PORTS * NUM_SLOTS +: IQ_PORTS * NUM_SLOTS] = st_owner_raw;
    iq_owner_raw[IQ_FP   * IQ_PORTS * NUM_SLOTS +: IQ_PORTS * NUM_SLOTS] = owner_fp;
    iq_owner_raw[IQ_INT1 * IQ_PORTS * NUM_SLOTS +: IQ_PORTS * NUM_SLOTS] = owner_int1;
  end

endmodule

`default_nettype wire
