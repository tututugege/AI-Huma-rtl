`default_nettype none
// Ref: AXI_Interconnect.cpp  AXI_Interconnect::seq  (llc_core_req_stage_ / llc_upstream_req /
//   llc_upstream_write_req handling)
// Capture slots (one per master), the single core stage that is presented to the LLC, the 6-port round-robin
//   dispatcher and the
// stalled-read preemption by a write.  Next state follows the C++ order inside one seq():
//   pop (LLC took the stage entry) -> preempt -> dispatch (stage empty) -> capture new requests into free slots.
module axi_ic_stage
  import axi_ic_pkg::*;
(
  input  logic          clk,
  input  logic          rst_n,
  input  logic          phase0,
  // accepted this tick (axi_ic_rd / axi_ic_wr) with the request fields
  input  logic          rd_acc  [NR],
  input  logic [31:0]   rd_addr [NR],
  input  logic [7:0]    rd_size [NR],
  input  logic [3:0]    rd_id   [NR],
  input  logic          rd_byp  [NR],
  input  logic [11:0]   rd_dcache_pch,
  input  logic          wr_acc  [NW],
  input  logic [31:0]   wr_addr [NW],
  input  logic [7:0]    wr_size [NW],
  input  logic [3:0]    wr_id   [NW],
  input  logic          wr_byp  [NW],
  input  logic [511:0]  wr_data [NW],
  input  logic [63:0]   wr_strb [NW],
  // LLC readiness (final comb of the tick)
  input  logic          lo_rd_ready [NR],
  input  logic          lo_wr_ready [NW],
  // state visible to the rest of the interconnect
  output logic          up_v    [NR],
  output logic [31:0]   up_addr [NR],
  output logic [3:0]    up_id   [NR],
  output logic          stg_rd_v [NR],        // stage holds a read of master m
  output logic [3:0]    stg_rd_id,
  output logic          stg_rd_any,
  output logic [31:0]   stg_rd_addr,
  output logic          stg_wr_v [NW],
  output logic          up_wr_any,
  // what the LLC sees
  output logic [31:0]   li_addr, output logic [7:0] li_size, output logic [3:0] li_id, output logic li_byp,
  output logic [11:0]   li_pch,
  output logic [511:0]  li_wdata, output logic [63:0] li_wstrb,
  // accepted flags for the master ports (comb_outputs of the NEXT tick)
  output logic          acc_o1_rd [NR],
  output logic [3:0]    acc_o1_id [NR],
  output logic          acc_o1_wr [NW],
  // accepted-this-tick (the interconnect's accepted STATE after this tick's seq, before the CPU-boundary restore)
  output logic          acc_new_rd [NR],
  output logic [3:0]    acc_new_id [NR],
  output logic          acc_new_wr [NW]
);
  typedef struct packed {
    logic v;
    logic [31:0] addr;
    logic [7:0] size;
    logic [3:0] id;
    logic byp;
    logic [11:0] pch;
  } rd_slot_t;
  typedef struct packed {
    logic v;
    logic [31:0] addr;
    logic [7:0] size;
    logic [3:0] id;
    logic byp;
    logic [511:0] data;
    logic [63:0] strb;
  } wr_slot_t;
  typedef struct packed {
    logic v, is_wr;
    logic [1:0] master;
    logic [31:0] addr;
    logic [7:0] size;
    logic [3:0] id;
    logic byp;
    logic [11:0] pch;
    logic [511:0] data;
    logic [63:0] strb;
  } stage_t;

  rd_slot_t up_rd_q [NR];
  wr_slot_t up_wr_q [NW];
  stage_t   stg_q;
  logic [2:0] rr_q;               // llc_core_dispatch_rr_ (0..5)

  rd_slot_t up_rd_d [NR];
  wr_slot_t up_wr_d [NW];
  stage_t   stg_d;
  logic [2:0] rr_d;

  // ---------------- views ----------------
  for (genvar m = 0; m < NR; m++) begin : g_v
    assign up_v[m]    = up_rd_q[m].v;
    assign up_addr[m] = up_rd_q[m].addr;
    assign up_id[m]   = up_rd_q[m].id;
    assign stg_rd_v[m] = stg_q.v && !stg_q.is_wr && stg_q.master == 2'(m);
  end
  for (genvar w = 0; w < NW; w++) begin : g_w
    assign stg_wr_v[w] = stg_q.v && stg_q.is_wr && stg_q.master == 2'(w);
  end
  assign stg_rd_id   = stg_q.id;
  assign stg_rd_any  = stg_q.v && !stg_q.is_wr;
  assign up_wr_any   = up_wr_q[0].v || up_wr_q[1].v;
  assign stg_rd_addr = stg_q.addr;
  assign li_addr  = stg_q.addr;
  assign li_size  = stg_q.size;
  assign li_id    = stg_q.id;
  assign li_byp   = stg_q.byp;
  assign li_pch   = stg_q.pch;
  assign li_wdata = stg_q.data;
  assign li_wstrb = stg_q.strb;

  // ---------------- pop / preempt / dispatch (preempt & dispatch candidates precomputed from FFs) ----------------
  stage_t stg_pre_cand, stg_dis_cand;
  rd_slot_t dis_rd [NR];
  wr_slot_t dis_wr [NW];
  logic [2:0] rr_pre_cand, rr_dis_cand;
  logic       pop, pre_cond, pre_en, pre_pick, dis_any, dis_go;
  logic [NW-1:0] elig_w;

  // Register-only preempt candidate & condition (independent of lo_rd_ready / lo_wr_ready)
  always_comb begin
    for (int w = 0; w < NW; w++) elig_w[w] = up_wr_q[w].v && (line64(up_wr_q[w].addr) != line64(stg_q.addr));
    pre_cond = stg_q.v && !stg_q.is_wr && !up_rd_q[stg_q.master].v && (|elig_w);
    // write master tried first = rr % 2
    pre_pick = rr_q[0] ? (elig_w[1] ? 1'b1 : 1'b0) : (elig_w[0] ? 1'b0 : 1'b1);
    stg_pre_cand = '{v: 1'b1, is_wr: 1'b1, master: {1'b0, pre_pick}, addr: up_wr_q[pre_pick].addr,
                     size: up_wr_q[pre_pick].size, id: up_wr_q[pre_pick].id, byp: up_wr_q[pre_pick].byp, pch: 12'd0,
                     data: up_wr_q[pre_pick].data, strb: up_wr_q[pre_pick].strb};
    rr_pre_cand  = 3'((NR + int'(pre_pick) + 1) % (NR + NW));
  end

  // Register-only dispatch candidate (dispatch only runs when !stg_q.v || pop, where pre_en == 0)
  logic [NR+NW-1:0] port_v, port_hi, port_sel;
  logic [NR+NW-1:0] hi_sel, lo_sel;
  logic hi_any, lo_any;

  always_comb begin
    for (int m = 0; m < NR; m++) port_v[m] = up_rd_q[m].v;
    for (int w = 0; w < NW; w++) port_v[NR + w] = up_wr_q[w].v;
    for (int p = 0; p < NR + NW; p++) port_hi[p] = (3'(p) >= rr_q);
  end
  ttg_first_set #(.N(NR+NW)) u_hi (.req(port_v & port_hi), .onehot(hi_sel), .any(hi_any));
  ttg_first_set #(.N(NR+NW)) u_lo (.req(port_v), .onehot(lo_sel), .any(lo_any));
  assign port_sel = hi_any ? hi_sel : lo_sel;
  assign dis_any  = hi_any || lo_any;

  always_comb begin
    stg_dis_cand = '0;
    rr_dis_cand  = rr_q;
    for (int m = 0; m < NR; m++) if (port_sel[m]) begin
      stg_dis_cand = '{v: 1'b1, is_wr: 1'b0, master: 2'(m), addr: up_rd_q[m].addr, size: up_rd_q[m].size,
                       id: up_rd_q[m].id, byp: up_rd_q[m].byp, pch: up_rd_q[m].pch, data: '0, strb: '0};
      rr_dis_cand  = 3'((m + 1) % (NR + NW));
    end
    for (int w = 0; w < NW; w++) if (port_sel[NR + w]) begin
      stg_dis_cand = '{v: 1'b1, is_wr: 1'b1, master: 2'(w), addr: up_wr_q[w].addr, size: up_wr_q[w].size,
                       id: up_wr_q[w].id, byp: up_wr_q[w].byp, pch: 12'd0,
                       data: up_wr_q[w].data, strb: up_wr_q[w].strb};
      rr_dis_cand  = 3'((NR + w + 1) % (NR + NW));
    end
  end

  // Late select on lo_rd_ready / lo_wr_ready (2-gate mux after LLC ready)
  always_comb begin
    pop    = stg_q.v && (stg_q.is_wr ? lo_wr_ready[stg_q.master[0]] : lo_rd_ready[stg_q.master]);
    pre_en = pre_cond && !lo_rd_ready[stg_q.master];
    dis_go = (!stg_q.v || pop) && dis_any;
    stg_d  = dis_go ? stg_dis_cand : (pop ? '0 : (pre_en ? stg_pre_cand : stg_q));
    rr_d   = dis_go ? rr_dis_cand  : (pre_en ? rr_pre_cand : rr_q);
    for (int m = 0; m < NR; m++) begin
      if (pre_en && (stg_q.master == 2'(m)))
        dis_rd[m] = '{v: 1'b1, addr: stg_q.addr, size: stg_q.size, id: stg_q.id, byp: stg_q.byp, pch: stg_q.pch};
      else if (dis_go && port_sel[m])
        dis_rd[m] = '0;
      else
        dis_rd[m] = up_rd_q[m];
      up_rd_d[m] = dis_rd[m];
      if (rd_acc[m])
        up_rd_d[m] = '{v: 1'b1, addr: rd_addr[m], size: rd_size[m], id: rd_id[m], byp: rd_byp[m],
                       pch: (m == MASTER_DCACHE_R) ? rd_dcache_pch : 12'd0};
    end
    for (int w = 0; w < NW; w++) begin
      if ((pre_en && (pre_pick == 1'(w))) || (dis_go && port_sel[NR + w]))
        dis_wr[w] = '0;
      else
        dis_wr[w] = up_wr_q[w];
      up_wr_d[w] = dis_wr[w];
      if (!dis_wr[w].v && wr_acc[w])
        up_wr_d[w] = '{v: 1'b1, addr: wr_addr[w], size: wr_size[w], id: wr_id[w], byp: wr_byp[w],
                       data: wr_data[w], strb: wr_strb[w]};
    end
  end

  // ---------------- accepted flags ----------------
  // axi_ic_rd guarantees !up_v[m] && !stage_rd_v[m] whenever rd_acc[m] == 1, so dis_rd[m].v is always 0 when rd_acc[m];
  // using rd_acc[m] directly breaks the false path from LLC lo_rd_ready through dis_rd into u_adapt.
  logic          rd_new [NR];
  logic          nat_rd_q [NR], stk_rd_q [NR], stk_rd_d [NR];
  logic [3:0]    nat_id_q [NR], stk_id_q [NR], stk_id_d [NR];
  logic          nat_wr_q [NW], stk_wr_q [NW], stk_wr_d [NW];
  always_comb begin
    for (int m = 0; m < NR; m++) begin
      rd_new[m]   = rd_acc[m];
      stk_rd_d[m] = (phase0 ? 1'b0 : stk_rd_q[m]) || rd_new[m];
      stk_id_d[m] = rd_new[m] ? rd_id[m] : (phase0 ? 4'd0 : stk_id_q[m]);
    end
    for (int w = 0; w < NW; w++) stk_wr_d[w] = (phase0 ? 1'b0 : stk_wr_q[w]) || wr_acc[w];
  end
  for (genvar m = 0; m < NR; m++) begin : g_o1r
    assign acc_new_rd[m] = rd_new[m];
    assign acc_new_id[m] = rd_id[m];
    assign acc_o1_rd[m] = (m != MASTER_DCACHE_R && phase0) ? stk_rd_q[m] : nat_rd_q[m];
    assign acc_o1_id[m] = (m != MASTER_DCACHE_R && phase0) ? stk_id_q[m] : nat_id_q[m];
  end
  for (genvar w = 0; w < NW; w++) begin : g_o1w
    assign acc_new_wr[w] = wr_acc[w];
    assign acc_o1_wr[w] = (w != MASTER_DCACHE_W && phase0) ? stk_wr_q[w] : nat_wr_q[w];
  end

  // ---------------- registers ----------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int m = 0; m < NR; m++) up_rd_q[m] <= '0;
      for (int w = 0; w < NW; w++) up_wr_q[w] <= '0;
      stg_q <= '0;
      rr_q  <= '0;
      for (int m = 0; m < NR; m++) begin
        nat_rd_q[m] <= 1'b0; nat_id_q[m] <= 4'd0; stk_rd_q[m] <= 1'b0; stk_id_q[m] <= 4'd0;
      end
      for (int w = 0; w < NW; w++) begin nat_wr_q[w] <= 1'b0; stk_wr_q[w] <= 1'b0; end
    end else begin
      for (int m = 0; m < NR; m++) up_rd_q[m] <= up_rd_d[m];
      for (int w = 0; w < NW; w++) up_wr_q[w] <= up_wr_d[w];
      stg_q <= stg_d;
      rr_q  <= rr_d;
      for (int m = 0; m < NR; m++) begin
        nat_rd_q[m] <= rd_new[m];
        nat_id_q[m] <= rd_new[m] ? rd_id[m] : 4'd0;
        stk_rd_q[m] <= stk_rd_d[m];
        stk_id_q[m] <= stk_id_d[m];
      end
      for (int w = 0; w < NW; w++) begin nat_wr_q[w] <= wr_acc[w]; stk_wr_q[w] <= stk_wr_d[w]; end
    end
  end

`ifndef SYNTHESIS
  // axi_ic_rd guarantees !up_v[m] && !stage_rd_v[m] whenever rd_acc[m] == 1, so dis_rd[m].v is always 0.
  for (genvar m = 0; m < NR; m++) begin : g_asr
    assert property (@(posedge clk) disable iff (!rst_n) !(rd_acc[m] && dis_rd[m].v))
      else $error("axi_ic_stage: read accepted into an occupied capture slot of master %0d", m);
  end
  // C++ pushes a second write into llc_upstream_write_q (never executed on the live path): not implemented.
  for (genvar w = 0; w < NW; w++) begin : g_as
    assert property (@(posedge clk) disable iff (!rst_n) !(wr_acc[w] && dis_wr[w].v))
      else $error("axi_ic_stage: write accepted into an occupied capture slot of master %0d (llc_upstream_write_q)", w);
  end
`endif
endmodule

`default_nettype wire
