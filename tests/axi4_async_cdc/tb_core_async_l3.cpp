// Full-core dual-clock Verilator FM testbench for peer u_core_tile + u_l2_l3_cdc + u_l3_subsys (L3_ASYNC_EN=1)
// Drives clk_core (1x) and clk_uncore (1/2 clk_core, configurable) + SimDDR on clk_uncore,
// checking every committed instruction against function-model (librefcpu) with 0 FM mismatches.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#include "Vsoc_top_async_l3.h"
#include "Vsoc_top_async_l3___024root.h"
#include "verilated.h"

#include "trace_format.h"
#include "PhysMemory.h"
#include "SimDDR.h"
#include "config.h"
#include "mmio_address_map.h"
#include "IO.h"
#include "PeripheralModel.h"
#include "fm_check.h"

#ifndef XLEN
#define XLEN 64
#endif
typedef uint64_t tb_xlen_t;
constexpr int kXlen = XLEN;
long long sim_time = 0;
tb_xlen_t last_commit_pc = 0;

namespace {
template <class T> static inline uint64_t ttg_getbit(const T &v, int i) { return (uint64_t(v) >> i) & 1; }
template <size_t N> static inline uint64_t ttg_getbit(const VlWide<N> &v, int i) { return (v.at(i / 32) >> (i % 32)) & 1; }
constexpr int kCfg_ROB_IDX_WIDTH = 8;
constexpr int kCfg_PRF_IDX_WIDTH = 9;
constexpr int kInstStore = 6;
constexpr int kUopEbreak = 10;
uint64_t g_mmio_reads = 0;

void load_image(const char *path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) { std::fprintf(stderr, "cannot open %s\n", path); std::exit(2); }
  f.seekg(0, std::ios::end);
  std::streamsize size = f.tellg();
  f.seekg(0, std::ios::beg);
  if (!f.read(reinterpret_cast<char *>(pmem_ram_ptr()), size)) { std::fprintf(stderr, "read failed\n"); std::exit(2); }
  pmem_write(0x00, 0xf1402573);
  pmem_write(0x04, (0x41fu << 20) | (11 << 7) | 0x13);
  pmem_write(0x08, (21u << 20) | (11 << 15) | (1u << 12) | (11 << 7) | 0x13);
  pmem_write(0x0c, 0x00100293);
  pmem_write(0x10, 0x01f29293);
  pmem_write(0x14, 0x00028067);
  constexpr uint32_t kLsr = 0x20u | 0x40u, kMsr = 0x10u | 0x20u | 0x80u;
  pmem_write(UART_ADDR_BASE + 0x00u, (0x01u | 0xc0u) << 16);
  pmem_write(UART_ADDR_BASE + 0x04u, 0x00000003u | (kLsr << 8) | (kMsr << 16));
  pmem_write(UART_ADDR_BASE + 0x08u, 0);
}

uint64_t extend_load(uint64_t raw, uint8_t func3) {
  uint64_t v;
  switch (func3) {
    case 0: v = uint64_t(int64_t(int8_t(raw))); break;
    case 1: v = uint64_t(int64_t(int16_t(raw))); break;
    case 2: v = uint64_t(int64_t(int32_t(raw))); break;
    case 4: v = raw & 0xFFu; break;
    case 5: v = raw & 0xFFFFu; break;
    case 6: v = raw & 0xFFFFFFFFu; break;
    default: v = raw; break;
  }
  return v;
}

uint64_t read_mmio(PeripheralModel &periph, uint32_t addr, uint8_t func3) {
  ++g_mmio_reads;
  if (func3 == 3) return uint64_t(uint32_t(periph.read_load(addr, 2))) | (uint64_t(uint32_t(periph.read_load(addr + 4, 2))) << 32);
  if (func3 == 6) return uint64_t(uint32_t(periph.read_load(addr, 2)));
  return extend_load(uint64_t(uint32_t(periph.read_load(addr, uint8_t(func3)))), func3 == 3 ? 2 : func3);
}
}  // namespace

int main(int argc, char **argv) {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  if (argc < 2) { std::fprintf(stderr, "usage: core_async_l3_tb prog.bin [max_cycles] [uncore_div]\n"); return 2; }
  const uint64_t max_cycles = argc > 2 ? std::strtoull(argv[2], nullptr, 0) : 2000000;
  const uint64_t uncore_div = argc > 3 ? std::strtoull(argv[3], nullptr, 0) : 2;  // 2 => clk_uncore = 1/2 clk_core

  Verilated::commandArgs(argc, argv);
  if (!pmem_init()) { std::fprintf(stderr, "pmem_init failed\n"); return 2; }
  load_image(argv[1]);

  sim_ddr::SimDDR ddr;
  ddr.init();
  CsrInterruptInjectIO irq{};
  PeripheralModel periph;
  periph.bind(&irq, p_memory);

  auto *top = new Vsoc_top_async_l3;
  FmCheck fm;
  fm.init(uint32_t(RAM_SIZE), pmem_ram_ptr(), uint32_t(PMEM_SDRAM_SIZE), pmem_sdram_ptr());
  fm.dut_mem = [](uint32_t a) { return pmem_read(a); };
  fm.mmio_reads = &g_mmio_reads;

  struct FmPend { tb_xlen_t pc; unsigned rd; unsigned preg; bool irq; bool fp = false; unsigned frd = 0; unsigned fpreg = 0; int pf = -1; StoreChk st; };
  std::vector<FmPend> fm_pend;
  int compare_fail = 0;
  bool done = false;

  auto fm_flush = [&](uint64_t cyc) {
    for (const auto &c : fm_pend) {
      if (c.irq) {
        auto &R = *top->rootp;
        const uint8_t priv = R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__privilege;
        const auto &regs = R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__regs;
        const tb_xlen_t msb = tb_xlen_t(1) << (kXlen - 1);
        const uint32_t cause = uint32_t((priv == 3 ? regs[2] : regs[12]) & ~msb);
        if (!fm.interrupt(cyc, tb_xlen_t(cause) | msb, priv, uint32_t(regs[4]) | (1u << cause))) { compare_fail = 1; done = true; break; }
        continue;
      }
      auto read_int_prf = [&](unsigned preg) -> tb_xlen_t {
        if (!preg) return 0u;
        auto &R = *top->rootp;
        const uint64_t lo = uint64_t(R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__reg_file_q[preg]) & ((1ULL << 40) - 1ULL);
        const uint8_t meta = uint8_t(R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_meta_q[preg]);
        uint64_t hi = (lo & (1ULL << 39)) ? ((1ULL << 24) - 1ULL) : 0ULL;
        if (meta & 0x20u) {
          const unsigned idx = meta & 0x1Fu;
          const unsigned nloc = sizeof(R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_loc_q[0])
                              / sizeof(R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_loc_q[0][0]);
          if (idx < nloc)
            hi = uint64_t(R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_loc_q[preg & 3u][idx]) & ((1ULL << 24) - 1ULL);
          else
            hi = uint64_t(R.soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_sh_q[idx - nloc]) & ((1ULL << 24) - 1ULL);
        }
        return tb_xlen_t((hi << 40) | lo);
      };
      const tb_xlen_t val = c.rd ? read_int_prf(c.preg) : 0u;
      uint64_t fval = 0;
#ifdef SOC_FP
      const unsigned fp_tag_base = sizeof(top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__reg_file_q)
                                 / sizeof(top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__reg_file_q[0]);
      if (c.fp) fval = top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_fp__DOT__reg_file_q[c.fpreg - fp_tag_base];
#endif
      if (!fm.commit(cyc, c.pc, c.rd, val, c.fp, c.frd, fval, c.pf, &c.st)) { compare_fail = 1; done = true; break; }
    }
    fm_pend.clear();
  };

  top->rst_n = 0; top->rst_uncore_n = 0;
  top->clk = 0; top->clk_cpu = 0; top->clk_uncore = 0;
  top->interrupt_inject_external_irq_pending = 0; top->interrupt_inject_external_irq_pending_valid = 1;
  top->interrupt_inject_supervisor_external_irq_pending = 0; top->interrupt_inject_supervisor_external_irq_pending_valid = 1;
  top->interrupt_inject_timer_irq_pending = 0; top->interrupt_inject_timer_irq_pending_valid = 1;
  top->env_modeled = 0; top->env_rdata = 0;

  uint64_t raw_cyc = 0, cycles = 0, committed = 0;
  uint64_t core_init_cyc = 0, l3_init_cyc = 0;
  bool running = false;
  uint32_t env_modeled_prev = 0; uint64_t env_rdata_prev = 0;

  auto step_core_cycle = [&]() {
    const bool uncore_posedge = ((raw_cyc % uncore_div) == 0);

    // DDR outputs (clk_uncore domain)
    ddr.comb_outputs();
    top->d_arready = ddr.io.ar.arready;
    top->d_rvalid  = ddr.io.r.rvalid;
    top->d_rid     = ddr.io.r.rid;
    for (int w = 0; w < 8; ++w) top->d_rdata[w] = axi_compat::get_u32(ddr.io.r.rdata, w);
    top->d_awready = ddr.io.aw.awready;
    top->d_wready  = ddr.io.w.wready;
    top->d_bvalid  = ddr.io.b.bvalid;
    top->d_bid     = ddr.io.b.bid;
    top->d_bresp   = ddr.io.b.bresp;
    top->eval();

    // Peripheral environment (clk_core domain)
    {
      auto *Rt = top->rootp;
      const uint32_t pa = Rt->soc_top_async_l3__DOT__u_core_tile__DOT__peripheral_req_mmio_addr;
      top->env_modeled = PeripheralModel::is_modeled_mmio(pa) ? 1 : 0;
      if (top->env_modeled != env_modeled_prev) top->eval();
      top->env_rdata = top->env_rd_en ? read_mmio(periph, top->env_rd_addr, top->env_rd_func3) : 0;
      if (top->env_rdata != env_rdata_prev) top->eval();
      env_modeled_prev = top->env_modeled; env_rdata_prev = top->env_rdata;
    }

    // RTL DDR master outputs -> SimDDR (sampled on clk_uncore rising edge)
    if (uncore_posedge) {
      ddr.io.ar.arvalid = top->d_arvalid;
      ddr.io.ar.arid    = top->d_arid;
      ddr.io.ar.araddr  = top->d_araddr;
      ddr.io.ar.arlen   = top->d_arlen;
      ddr.io.ar.arsize  = sim_ddr::AXI_SIZE_CODE;
      ddr.io.ar.arburst = sim_ddr::AXI_BURST_INCR;
      ddr.io.r.rready   = top->d_rready;
      ddr.io.aw.awvalid = top->d_awvalid;
      ddr.io.aw.awid    = top->d_awid;
      ddr.io.aw.awaddr  = top->d_awaddr;
      ddr.io.aw.awlen   = top->d_awlen;
      ddr.io.aw.awsize  = sim_ddr::AXI_SIZE_CODE;
      ddr.io.aw.awburst = sim_ddr::AXI_BURST_INCR;
      ddr.io.w.wvalid   = top->d_wvalid;
      for (int w = 0; w < 8; ++w) axi_compat::set_u32(ddr.io.w.wdata, w, top->d_wdata[w]);
      ddr.io.w.wstrb    = top->d_wstrb;
      ddr.io.w.wlast    = top->d_wlast;
      ddr.io.b.bready   = top->d_bready;
      ddr.comb_inputs();
    }

    if (running) {
      if (!fm_pend.empty()) fm_flush(cycles);
      for (int i = 0; i < 8; ++i) {
        if (ttg_getbit(top->rob_commit_valid, i)) {
          const bool is_flush_self = top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__rob_bcast_flush_self;
          const bool is_irq = top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__rob_bcast_interrupt;
          if (!is_irq && !is_flush_self) ++committed;
          if (is_flush_self) {
          } else if (!done && is_irq) {
            fm_pend.push_back({0, 0, 0, true});
          } else if (!done && top->rob_commit_uop_type[i] != kUopEbreak) {
            const bool de = ttg_getbit(top->rob_commit_uop_dest_en, i);
            fm_pend.push_back({top->ftq_commit_info_resp_pc[i],
                               (de && top->rob_commit_uop_dest_areg[i] < 32) ? top->rob_commit_uop_dest_areg[i] : 0u,
                               top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_ren__DOT__ren_commit_dest_preg[i], false});
            const bool pfs = ttg_getbit(top->rob_commit_uop_page_fault_store, i);
            const bool pfl = ttg_getbit(top->rob_commit_uop_page_fault_load, i);
            if (pfs || pfl) fm_pend.back().pf = pfs ? 2 : 1;
#ifdef SOC_FP
            if (de && ((top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_rob__DOT__rob_commit_uop_dest_fp >> i) & 1)) {
              auto &p = fm_pend.back();
              p.fp = true; p.rd = 0; p.frd = top->rob_commit_uop_dest_areg[i] & 31; p.fpreg = p.preg;
            }
#endif
          }
          last_commit_pc = tb_xlen_t(top->ftq_commit_info_resp_pc[i]);
          if (top->rob_commit_uop_type[i] == kUopEbreak) done = true;
          if (top->rob_commit_uop_type[i] == kInstStore && !ttg_getbit(top->rob_commit_uop_page_fault_store, i)) {
            const auto &fld = top->rootp->soc_top_async_l3__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_lsu__DOT__u_core__DOT__sq[top->rob_commit_uop_stq_idx[i]];
            auto bits = [&](int lo, int w) { uint64_t v = 0; for (int b = 0; b < w; ++b) { int k = lo + b; v |= uint64_t((fld[k / 32] >> (k % 32)) & 1u) << b; } return v; };
            constexpr int kRtype = 3, kRobFlag = kRtype + 2, kRobIdx = kRobFlag + 1, kDest = kRobIdx + kCfg_ROB_IDX_WIDTH,
                          kFunc3 = kDest + kCfg_PRF_IDX_WIDTH, kData = kFunc3 + 3, kPaddr = kData + kXlen, kVaddr = kPaddr + 32, kDone = kVaddr + kXlen;
            constexpr int kSuppress = kDone + 7, kDataV = kDone + 12, kPaV = kDone + 13;
            if (!bits(kSuppress, 1) && bits(kPaV, 1) && bits(kDataV, 1)) {
              const uint32_t pa_ = uint32_t(bits(kPaddr, 32));
              const uint64_t d_  = bits(kData, kXlen);
              const uint8_t  f3_ = uint8_t(bits(kFunc3, 3));
              if ((f3_ & 3) == 3) { periph.on_commit_store(pa_, uint32_t(d_), 2); periph.on_commit_store(pa_ + 4, uint32_t(d_ >> 32), 2); }
              else periph.on_commit_store(pa_, uint32_t(d_), f3_);
              if (!done && !fm_pend.empty() && !fm_pend.back().irq) {
                auto &q = fm_pend.back().st; q.v = true; q.pa = pa_; q.data = d_; q.f3 = f3_;
                q.kind = (pa_ >= 0x80000000u && uint64_t(pa_) < 0x80000000ull + uint64_t(RAM_SIZE)) ? 0 : 2;
              }
            }
          }
        }
      }
    }

    if (uncore_posedge && top->l3_init_done) ddr.seq();

    // Rising edge: clk_core always rises; clk_uncore rises only on uncore_posedge (1/uncore_div rate)
    top->clk = 1;
    top->clk_cpu = 1;
    if (uncore_posedge) top->clk_uncore = 1;
    top->eval();

    top->clk = 0;
    top->clk_cpu = 0;
    if (uncore_posedge) top->clk_uncore = 0;
    top->eval();

    if (running) {
      periph.tick();
      top->interrupt_inject_external_irq_pending = irq.external_irq_pending;
      top->interrupt_inject_external_irq_pending_valid = irq.external_irq_pending_valid;
      top->interrupt_inject_supervisor_external_irq_pending = irq.supervisor_external_irq_pending;
      top->interrupt_inject_supervisor_external_irq_pending_valid = irq.supervisor_external_irq_pending_valid;
      top->interrupt_inject_timer_irq_pending = irq.timer_irq_pending;
      top->interrupt_inject_timer_irq_pending_valid = irq.timer_irq_pending_valid;
    }
    ++raw_cyc;
  };

  // Hold both resets low for 10 cycles
  for (int i = 0; i < 10; ++i) step_core_cycle();
  top->rst_n = 1;
  top->rst_uncore_n = 1;

  // Wait for core SRAM sweep (init_done); intentionally let core start BEFORE l3_init_done
  // to stress the peer-reset interlock while L3 finishes its 1/2-freq 4100-cycle SRAM sweep!
  while (!top->init_done) {
    step_core_cycle();
    if (raw_cyc > 100000) { std::fprintf(stderr, "core init_done timeout\n"); return 2; }
  }
  core_init_cyc = raw_cyc;
  running = true;

  while (!done && cycles < max_cycles) {
    sim_time = static_cast<long long>(cycles);
    step_core_cycle();
    if (!l3_init_cyc && top->l3_init_done) l3_init_cyc = raw_cyc;
    ++cycles;
  }

  fm_flush(cycles);
  std::printf("ASYNC_L3_CORE: uncore_div=%llu core_init_cyc=%llu l3_init_cyc=%llu cycles=%llu committed=%llu fm_steps=%llu fm_fail=%d done=%d\n",
              (unsigned long long)uncore_div, (unsigned long long)core_init_cyc, (unsigned long long)l3_init_cyc,
              (unsigned long long)cycles, (unsigned long long)committed,
              (unsigned long long)fm.steps, fm.failed ? 1 : 0, done ? 1 : 0);

  delete top;
  if (compare_fail || fm.failed || !done || !l3_init_cyc) return 1;
  return 0;
}
