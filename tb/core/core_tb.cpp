// Closed-loop testbench for rtl/core/soc_top (core + memory subsystem, RTL) with the reference's behavioural platform models:
// SimDDR (DDR timing) and PhysMemory (RAM image).  DDR / PhysMemory are the unmodified reference sources, so the DDR timing
// (latencies, write queue, turnaround) is the reference's by construction.
// One CPU cycle = kTicks fast ticks (CONFIG_AXI_SUBSYSTEM_FREQ_DIV, 1 since EXP-006; 16 in the original divided arrangement).  The core is clocked by clk_cpu, pulsed together with the fast clock edge that ends tick 0.
//   usage: core_tb <program.bin> [max_cycles]      prints "RTL sim-time(cycle)= N, committed= M" when an ebreak commits.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <string>
#include <fstream>
#include <vector>

#include "Vsoc_top.h"
#include "Vsoc_top___024root.h"
#ifdef SOC_TB_TRACE
#include "verilated_vcd_c.h"
#endif
#include "verilated.h"

#include "trace_format.h"
#include "core_cfg_widths.inc"
#ifdef SOC_TB_PROBE
#include "core_probe.inc"
#endif

#include "PhysMemory.h"
#include <deque>
#include <queue>
#include <vector>
#define private public   // idle probe reads SimDDR queues/cooldowns (test-bench only)
#include "SimDDR.h"
#undef private
#include "config.h"
#include "mmio_address_map.h"
#include "IO.h"
#include "PeripheralModel.h"
#ifdef SOC_TB_FM
#include "fm_check.h"
#endif

#ifndef XLEN
#define XLEN 32   // register width of the RTL under test (build.sh passes -DXLEN=64 with a 64-bit ttg_cfg_pkg)
#endif
typedef uint64_t tb_xlen_t;   // wide enough for either width
constexpr int kXlen = XLEN;
long long sim_time = 0;
tb_xlen_t last_commit_pc = 0;   // the reference's global cycle counter (PeripheralModel's timer reads it)

namespace {
constexpr int kTicks = CONFIG_AXI_SUBSYSTEM_FREQ_DIV;   // fast ticks per CPU cycle (platform config.h = trace-model config.h = rtl ttg_cfg_pkg)
static_assert(kTicks == 1, "core_tile requires AXI_SUBSYSTEM_FREQ_DIV == 1");
constexpr int kInstStore = 6;   // InstType::STORE
constexpr int kInstAmo   = 18;  // InstType::AMO
#include "fpr.h"   // alignment fingerprints (tb/soc/fpr.h, same hash as the trace-model): FPR=<bin cycles>, FPR_DUMP=<from>:<to>
#include "pmu_ev_cfg.inc"            // kPmuEv / kPmuIncW generated from pmu_events.def (gen_pmu_pkg.py)
static uint64_t pmu_total[kPmuEv];
constexpr int kUopEbreak = 10;  // the commit entry's `type` is the instruction type (rob_pkg ITYPE_EBREAK)
constexpr int kUopMret   = 14;  // rob_pkg ITYPE_MRET (end of front-door checkpoint restore stub)

size_t load_image(const char *path, std::vector<uint64_t> *nonzero_page_offs = nullptr) {
  std::ifstream f(path, std::ios::binary);
  if (!f) { std::fprintf(stderr, "cannot open %s\n", path); std::exit(2); }
  f.seekg(0, std::ios::end);
  std::streamsize size = f.tellg();
  f.seekg(0, std::ios::beg);
  if (size < 0 || static_cast<uint64_t>(size) > RAM_SIZE) { std::fprintf(stderr, "image size %lld out of RAM_SIZE\n", (long long)size); std::exit(2); }
  // Sparse load into mmap(MAP_NORESERVE) guest RAM: read in 1 MiB chunks and write ONLY non-zero 4 KiB pages
  // so multi-GiB flat checkpoint images keep all-zero pages untouched/unmapped in host RSS.
  constexpr size_t kPage = 4096;
  constexpr size_t kChunk = 1u << 20;
  std::vector<uint8_t> buf(kChunk);
  auto *dst = reinterpret_cast<uint8_t *>(pmem_ram_ptr());
  if (nonzero_page_offs) nonzero_page_offs->clear();
  uint64_t off = 0;
  uint64_t rem = static_cast<uint64_t>(size);
  while (rem > 0) {
    const size_t want = rem < kChunk ? static_cast<size_t>(rem) : kChunk;
    if (!f.read(reinterpret_cast<char *>(buf.data()), static_cast<std::streamsize>(want))) {
      std::fprintf(stderr, "read failed\n");
      std::exit(2);
    }
    for (size_t p = 0; p < want; p += kPage) {
      const size_t n = (want - p < kPage) ? (want - p) : kPage;
      bool nz = false;
      size_t i = 0;
      for (; i + 8 <= n; i += 8) {
        uint64_t w;
        std::memcpy(&w, buf.data() + p + i, 8);
        if (w != 0) { nz = true; break; }
      }
      if (!nz) {
        for (; i < n; ++i) {
          if (buf[p + i] != 0) { nz = true; break; }
        }
      }
      if (nz) {
        std::memcpy(dst + off + p, buf.data() + p, n);
        if (nonzero_page_offs) nonzero_page_offs->push_back(off + p);
      }
    }
    off += want;
    rem -= want;
  }
  // BackTop::load_image boot stub
  if (kXlen == 64) {   // BackTop::write_boot_stub: lui would sign-extend, so a1 = 0x83e00000 and t0 = 0x80000000 are built with addi + slli
    pmem_write(0x00, 0xf1402573);   // csrrs a0, mhartid, zero
    pmem_write(0x04, (0x41fu << 20) | (11 << 7) | 0x13);                          // addi a1, zero, 0x41f
    pmem_write(0x08, (21u << 20) | (11 << 15) | (1u << 12) | (11 << 7) | 0x13);   // slli a1, a1, 21   -> 0x83e00000
    pmem_write(0x0c, 0x00100293);   // li t0, 1        (the same words as the function model's boot ROM: the per-commit check sees them)
    pmem_write(0x10, 0x01f29293);   // slli t0, t0, 31  -> 0x80000000
    pmem_write(0x14, 0x00028067);   // jalr zero, 0(t0)
  } else {
    pmem_write(0x0, 0xf1402573);
    pmem_write(0x4, 0x83e005b7);
    pmem_write(0x8, 0x800002b7);
    pmem_write(0xc, 0x00028067);
  }
  // BackTop::seed_uart_io_words: UART status registers as seen by MMIO reads
  constexpr uint32_t kLsr = 0x20u | 0x40u, kMsr = 0x10u | 0x20u | 0x80u;
  pmem_write(UART_ADDR_BASE + 0x00u, (0x01u | 0xc0u) << 16);
  pmem_write(UART_ADDR_BASE + 0x04u, 0x00000003u | (kLsr << 8) | (kMsr << 16));
  pmem_write(UART_ADDR_BASE + 0x08u, 0);
  return (static_cast<size_t>(size) + 3u) & ~size_t(3);
}

#ifdef SOC_TB_PROBE
// ---- optional per-cycle comparison with a core_top trace recorded from the reference (scripts/record.sh core_top prog) ----
struct RefTrace {
  FILE *f = nullptr;
  std::vector<uint8_t> rec;      // in + out of the current record
  bool open(const char *path) {
    f = std::fopen(path, "rb");
    if (!f) return false;
    char magic[8]; uint32_t inb, outb; uint64_t hash; uint16_t nl;
    if (std::fread(magic, 1, 8, f) != 8 || std::fread(&inb, 4, 1, f) != 1 || std::fread(&outb, 4, 1, f) != 1 ||
        std::fread(&hash, 8, 1, f) != 1 || std::fread(&nl, 2, 1, f) != 1) return false;
    std::fseek(f, nl, SEEK_CUR);
    if (inb != kInBytesProbe || outb != kOutBytesProbe) { std::fprintf(stderr, "trace layout mismatch\n"); return false; }
    rec.assign(kInBytesProbe + kOutBytesProbe, 0);
    return true;
  }
  bool next(uint8_t &flags) {   // returns false at EOF
    uint64_t cyc;
    if (std::fread(&cyc, 8, 1, f) != 1 || std::fread(&flags, 1, 1, f) != 1) return false;
    return std::fread(rec.data(), 1, rec.size(), f) == rec.size();
  }
};

// returns the number of mismatching fields (prints them)
// mem->core input fields the core only consumes when the paired valid/accepted bit is set (core_top.io has no `when` on inputs)
const char *input_gate(const char *name) {
  static const char *kGate[][2] = {
      {"mem_req_accepted_id", "mem_req_accepted"}, {"mem_resp_id", "mem_resp_valid"}, {"mem_resp_data", "mem_resp_valid"},
      {"dc_resp_data", "dc_resp_valid"}, {"dc_resp_retry", "dc_resp_valid"}, {"dc_resp_miss", "dc_resp_valid"},
      {"itlb_walk_resp_fault", "itlb_walk_resp_valid"}, {"itlb_walk_resp_vpn", "itlb_walk_resp_valid"},
      {"itlb_walk_resp_leaf_ppn", "itlb_walk_resp_valid"}, {"itlb_walk_resp_leaf_perm", "itlb_walk_resp_valid"},
      {"itlb_walk_resp_leaf_level", "itlb_walk_resp_valid"},
      {"dtlb_walk_resp_fault", "dtlb_walk_resp_valid"}, {"dtlb_walk_resp_vpn", "dtlb_walk_resp_valid"},
      {"dtlb_walk_resp_leaf_ppn", "dtlb_walk_resp_valid"}, {"dtlb_walk_resp_leaf_perm", "dtlb_walk_resp_valid"},
      {"dtlb_walk_resp_leaf_level", "dtlb_walk_resp_valid"},
      {"dcache2lsu_load_resps_data", "dcache2lsu_load_resps_valid"}, {"dcache2lsu_load_resps_replay", "dcache2lsu_load_resps_valid"},
      {"dcache2lsu_load_resps_req_id", "dcache2lsu_load_resps_valid"},
      {"dcache2lsu_store_resps_replay", "dcache2lsu_store_resps_valid"}, {"dcache2lsu_store_resps_req_id", "dcache2lsu_store_resps_valid"},
      {"dcache2lsu_mshr_fill_line", "dcache2lsu_mshr_fill"}, {"peripheral_resp_mmio_rdata", "peripheral_resp_is_mmio"}};
  for (auto &g : kGate) if (!std::strcmp(g[0], name)) return g[1];
  return nullptr;
}

int compare_boundary(const uint8_t *got_in, const uint8_t *got_out, const uint8_t *exp_in, const uint8_t *exp_out, uint64_t cyc) {
  int bad = 0;
  for (const auto &f : kProbe) {
    const uint8_t *g = (f.is_out ? got_out : got_in) + f.off;
    const uint8_t *e = (f.is_out ? exp_out : exp_in) + f.off;
    for (int i = 0; i < f.nelem; ++i) {
      bool skip = false;
      if (!f.is_out) {
        if (const char *gname = input_gate(f.name)) {
          for (const auto &w : kProbe)
            if (!std::strcmp(w.name, gname)) {
              const uint8_t *we = (w.is_out ? exp_out : exp_in) + w.off + (w.nelem == f.nelem ? i : 0) * w.ebytes;
              if (!(ttg::get_elem(we, w.ebytes) & 1)) skip = true;
            }
        }
      }
      if (skip) continue;
      if (f.when >= 0) {   // gate: 1-bit field of the same record (same element if it has the same dimensions)
        const auto &w = kProbe[f.when];
        const uint8_t *we = (w.is_out ? exp_out : exp_in) + w.off + (w.nelem == f.nelem ? i : 0) * w.ebytes;
        if (!(ttg::get_elem(we, w.ebytes) & 1)) continue;
      }
      uint64_t gv = ttg::get_elem(g + i * f.ebytes, f.ebytes), ev = ttg::get_elem(e + i * f.ebytes, f.ebytes);
      if (f.width < 64) { gv &= (1ull << f.width) - 1; ev &= (1ull << f.width) - 1; }
      if (gv != ev) {
        if (bad < 16) std::fprintf(stderr, "  MISMATCH cycle=%llu %s[%d] (%s): ref=0x%llx rtl=0x%llx\n", (unsigned long long)cyc, f.name, i,
                                   f.is_out ? "core out" : "mem->core in", (unsigned long long)ev, (unsigned long long)gv);
        ++bad;
      }
    }
  }
  return bad;
}

#endif  // SOC_TB_PROBE

// value of a load of `func3` from the little-endian bytes `raw`, extended to the register width (rv32: the low 32 bits)
uint64_t extend_load(uint64_t raw, uint8_t func3) {
  uint64_t v;
  switch (func3) {
    case 0: v = uint64_t(int64_t(int8_t(raw))); break;
    case 1: v = uint64_t(int64_t(int16_t(raw))); break;
    case 2: v = uint64_t(int64_t(int32_t(raw))); break;
    case 4: v = raw & 0xFFu; break;
    case 5: v = raw & 0xFFFFu; break;
    case 6: v = raw & 0xFFFFFFFFu; break;
    default: v = raw; break;   // ld (rv64)
  }
  return kXlen == 64 ? v : (v & 0xFFFFFFFFu);
}
// a load from the modeled MMIO (the platform's PeripheralModel is word based): ld = two word reads, as the trace-model does
uint64_t g_mmio_reads = 0;   // device reads served (FmCheck: every committed device load needs one)
uint64_t read_mmio(PeripheralModel &periph, uint64_t addr, uint8_t func3) {
  ++g_mmio_reads;
  if (func3 == 3 && kXlen == 64) return uint64_t(uint32_t(periph.read_load(addr, 2))) | (uint64_t(uint32_t(periph.read_load(addr + 4, 2))) << 32);
  if (func3 == 6) return uint64_t(uint32_t(periph.read_load(addr, 2)));
  return extend_load(uint64_t(uint32_t(periph.read_load(addr, uint8_t(func3)))), func3 == 3 ? 2 : func3);   // the model already extended lb/lh/lw to 32 bits
}
}  // namespace

int main(int argc, char **argv) {
  setvbuf(stdout, nullptr, _IOLBF, 0);   // line buffered: a log redirected to a file shows the console output while a long run is still going
  if (argc < 2) { std::fprintf(stderr, "usage: core_tb prog.bin [max_cycles]\n"); return 2; }
  const uint64_t max_cycles = argc > 2 ? std::strtoull(argv[2], nullptr, 0) : 2000000;
#ifdef SOC_TB_PROBE
  const char *trace_path = std::getenv("SOC_TB_TRACE");   // reference trace of the core_top boundary (per-cycle compare)
  RefTrace trace;
  if (trace_path && !trace.open(trace_path)) { std::fprintf(stderr, "cannot read trace %s\n", trace_path); return 2; }
#else
  if (const char *tp = std::getenv("SOC_TB_TRACE"); tp && tp[0] != '\0') {
    std::fprintf(stderr, "ERROR: SOC_TB_TRACE=%s requested, but core_tb was built with SOC_PROBE=0 (missing SOC_TB_PROBE). Rebuild with SOC_PROBE=1.\n", tp);
    return 2;
  }
  if (const char *dg = std::getenv("SOC_TB_DBG"); dg && dg[0] != '\0') {
    std::fprintf(stderr, "ERROR: SOC_TB_DBG=%s requested, but core_tb was built with SOC_PROBE=0 (missing SOC_TB_PROBE). Rebuild with SOC_PROBE=1.\n", dg);
    return 2;
  }
#endif
#ifdef SOC_TB_NO_PMU
  if (const char *fp = std::getenv("FPR"); fp && fp[0] != '\0') {
    std::fprintf(stderr, "ERROR: FPR=%s requested, but core_tb was built with SOC_PMU=0 (SOC_TB_NO_PMU). Rebuild with SOC_PMU=1.\n", fp);
    return 2;
  }
  if (const char *pm = std::getenv("SOC_TB_PMU"); pm && pm[0] != '\0') {
    std::fprintf(stderr, "ERROR: SOC_TB_PMU=%s requested, but core_tb was built with SOC_PMU=0 (SOC_TB_NO_PMU). Rebuild with SOC_PMU=1.\n", pm);
    return 2;
  }
  if (const char *pw = std::getenv("SOC_TB_PTW"); pw && pw[0] != '\0') {
    std::fprintf(stderr, "ERROR: SOC_TB_PTW=%s requested, but core_tb was built with SOC_PMU=0 (SOC_TB_NO_PMU). Rebuild with SOC_PMU=1.\n", pw);
    return 2;
  }
#endif
  int compare_fail = 0;
  Verilated::commandArgs(argc, argv);
  // SOC_TB_RAND_INIT=<seed>: random power-on values of every register / memory without a reset (needs a testbench built with
  // SOC_XINIT_UNIQUE=1); the same as +verilator+rand+reset+2 +verilator+seed+<seed>. 0 = all zero (the default).
  if (const char *ri = std::getenv("SOC_TB_RAND_INIT")) {
    const int seed = std::atoi(ri);
    if (seed != 0) { Verilated::randReset(2); Verilated::randSeed(seed); }
  }
  if (!pmem_init()) { std::fprintf(stderr, "pmem_init failed\n"); return 2; }
  std::vector<uint32_t> stub_words;   // restore program, also handed to the function model (its boot window is not RAM)
  std::vector<uint64_t> nonzero_page_offs;
  const size_t image_bytes = load_image(argv[1], &nonzero_page_offs);
  if (const char *stub = std::getenv("SOC_TB_STUB")) {   // checkpoint start: the restore program (function-model/tools/ckpt2stub.py) replaces the boot stub at 0x0
    std::ifstream sf(stub, std::ios::binary);
    std::vector<char> sb((std::istreambuf_iterator<char>(sf)), std::istreambuf_iterator<char>());
    if (sb.empty()) { std::fprintf(stderr, "cannot read %s\n", stub); return 2; }
    for (uint32_t a = 0; a < 0x100; a += 4) pmem_write(a, 0);
    for (size_t k = 0; k + 4 <= sb.size(); k += 4) { uint32_t w; std::memcpy(&w, &sb[k], 4); pmem_write(uint32_t(k), w); stub_words.push_back(w); }
  }

  sim_ddr::SimDDR ddr;
  ddr.init();
  CsrInterruptInjectIO irq{};
  PeripheralModel periph;
  periph.bind(&irq, p_memory);
#ifdef SOC_TB_TRACE   // SOC_TB_VCD=<from>:<to>:<file>: waveform of every signal for the cycles from..to (Verilator --trace)
  VerilatedVcdC *tfp = nullptr; bool tr_on = false; uint64_t tr_time = 0; long long tr_from = -1, tr_to = -1;
  if (const char *tv = std::getenv("SOC_TB_VCD")) { char f[512]; if (std::sscanf(tv, "%lld:%lld:%511s", &tr_from, &tr_to, f) == 3) Verilated::traceEverOn(true); }
#endif
  auto *top = new Vsoc_top;
#ifdef SOC_TB_TRACE
  if (tr_from >= 0) { char f[512]; std::sscanf(std::getenv("SOC_TB_VCD"), "%*d:%*d:%511s", f); tfp = new VerilatedVcdC; top->trace(tfp, 99); tfp->open(f); }
#endif

  uint64_t ticks = 0, cycles = 0, committed = 0;
  bool done = false;
  // Optional checkpoint warmup + ROI measurement (matches trace-model Rob.cpp): off unless SOC_TB_ROI_INSTS > 0
  const uint64_t roi_warmup = std::getenv("SOC_TB_WARMUP_INSTS") ? std::strtoull(std::getenv("SOC_TB_WARMUP_INSTS"), nullptr, 0) : 0;
  const uint64_t roi_target = std::getenv("SOC_TB_ROI_INSTS") ? std::strtoull(std::getenv("SOC_TB_ROI_INSTS"), nullptr, 0) : 0;
  const bool has_stub = (std::getenv("SOC_TB_STUB") != nullptr);
  bool roi_front_door = (roi_target > 0) && has_stub;
  bool roi_started = (roi_target > 0) && !roi_front_door && (roi_warmup == 0);
  bool roi_done = false;
  uint64_t roi_insts = 0, roi_cyc_base = 0;
  // Checkpoint PMU interval alignment (matches trace-model Rob.cpp + PmuSample.cpp):
  // when running with SOC_TB_STUB, defer PMU accumulation until the restore stub's MRET commits
  // (plus SOC_TB_WARMUP_INSTS post-stub instructions if > 0). The MRET (or final warmup) commit cycle
  // itself is counted as PMU cycle #1, matching trace-model's Rob::comb_redirect()->count_commit()
  // running before BackTop::pmu_sample().
  bool pmu_front_door = has_stub;
  bool pmu_started = !has_stub && (roi_warmup == 0);
  uint64_t pmu_warmup_insts = 0;
  long long prof_ns[16] = {0}, prof_n[16] = {0};
  const bool semihost = std::getenv("SOC_TB_SEMIHOST") != nullptr;
  const bool ebreak_trap = std::getenv("SOC_TB_EBREAK_TRAP") != nullptr;
#ifdef SOC_TB_FM
  FmCheck fm;   // SOC_TB_FM=1: every committed instruction is also executed by the function model and compared
  const bool fm_on = std::getenv("SOC_TB_FM") != nullptr;
  struct FmPend { tb_xlen_t pc; unsigned rd; unsigned preg; bool irq; bool fp = false; unsigned frd = 0; unsigned fpreg = 0; int pf = -1; StoreChk st; };
  std::vector<FmPend> fm_pend;
  auto fm_flush = [&](uint64_t cyc) {
    for (const auto &c : fm_pend) {
      if (c.irq) {   // the trap was taken on the edge of the interrupt slot: cause / privilege are in the CSR file now
        auto &R = *top->rootp;
        const uint8_t priv = R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__privilege;
        const auto &regs = R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__regs;
        const tb_xlen_t msb = tb_xlen_t(1) << (kXlen - 1);
        const uint32_t cause = uint32_t((priv == 3 ? regs[2] : regs[12]) & ~msb);   // R_MCAUSE / R_SCAUSE
        if (!fm.interrupt(cyc, tb_xlen_t(cause) | msb, priv, uint32_t(regs[4]) | (1u << cause))) { compare_fail = 1; done = true; break; }   // R_MIP
        continue;
      }
      auto read_int_prf = [&](unsigned preg) -> tb_xlen_t {
        if (!preg) return 0u;
        auto &R = *top->rootp;
        const uint64_t lo = uint64_t(R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__reg_file_q[preg]) & ((1ULL << 40) - 1ULL);
        const uint8_t meta = uint8_t(R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_meta_q[preg]);
        uint64_t hi = (lo & (1ULL << 39)) ? ((1ULL << 24) - 1ULL) : 0ULL;
        if (meta & 0x20u) {
          const unsigned idx = meta & 0x1Fu;
          const unsigned nloc = sizeof(R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_loc_q[0])
                              / sizeof(R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_loc_q[0][0]);
          if (idx < nloc)
            hi = uint64_t(R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_loc_q[preg & 3u][idx]) & ((1ULL << 24) - 1ULL);
          else
            hi = uint64_t(R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__hi_sh_q[idx - nloc]) & ((1ULL << 24) - 1ULL);
        }
        return tb_xlen_t((hi << 40) | lo);
      };
      const tb_xlen_t val = c.rd ? read_int_prf(c.preg) : 0u;
      uint64_t fval = 0;
#ifdef SOC_FP
      const unsigned fp_tag_base = sizeof(top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__reg_file_q)
                                 / sizeof(top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_regfile__DOT__reg_file_q[0]);
      if (c.fp) fval = top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_prf__DOT__u_fp__DOT__reg_file_q[c.fpreg - fp_tag_base];   // FP_TAG_BASE
#endif
      if (!fm.commit(cyc, c.pc, c.rd, val, c.fp, c.frd, fval, c.pf, &c.st)) {
        auto &R = *top->rootp; const auto &g = R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__regs;
        std::fprintf(stderr, "[DBGCSR] priv=%u sepc=%llx scause=%llx stval=%llx mepc=%llx mcause=%llx mip=%llx\n", (unsigned)R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__privilege, (unsigned long long)g[10], (unsigned long long)g[12], (unsigned long long)g[14], (unsigned long long)g[0], (unsigned long long)g[2], (unsigned long long)g[4]);
        compare_fail = 1; done = true; break; }
    }
    if (!compare_fail && !fm_pend.empty() && fm.strict) {
      auto &R = *top->rootp;
      uint64_t csr_snap[27];
      for (int k = 0; k < 27; ++k) csr_snap[k] = uint64_t(R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__regs[k]);
      if (!fm.check_csr_state(cyc, R.soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_csr__DOT__privilege, csr_snap)) {
        compare_fail = 1; done = true;
      }
    }
    fm_pend.clear();
  };
  if (fm_on) fm.strict = std::getenv("SOC_TB_FM_STRICT") != nullptr;
  if (fm_on) fm.init(RAM_SIZE, pmem_ram_ptr(), image_bytes, PMEM_SDRAM_SIZE, pmem_sdram_ptr(), &nonzero_page_offs);
  if (fm_on) fm.dut_mem = [](uint64_t a) { return pmem_read(a); };
  if (fm_on) fm.mmio_reads = &g_mmio_reads;
  if (fm_on) for (size_t k = 0; k < stub_words.size(); ++k) refcpu_set_io_word(fm.ctx, uint32_t(4 * k), stub_words[k]);
#endif
  { std::vector<uint64_t>().swap(nonzero_page_offs); }
#ifdef SOC_TB_RVFI
  // Standard 8-wide RVFI retire-stream protocol checker (active whenever built with RVFI=1)
  struct RvfiChecker {
    uint64_t expected_order = 0;
    uint64_t prev_pc_wdata = 0;
    uint64_t traps = 0, intrs = 0, mem_ops = 0, errors = 0;
    bool has_prev = false;

    static inline uint64_t lane_u64(const VlWide<16> &w, int k) {
      return (uint64_t(w[2 * k + 1]) << 32) | uint64_t(w[2 * k]);
    }

    bool check(Vsoc_top *t, uint64_t cyc) {
      const uint8_t valid = uint8_t(t->rvfi_valid);
      if (!valid) return true;
      bool seen_zero = false;
      for (int k = 0; k < 8; ++k) {
        const bool v = (valid >> k) & 1u;
        if (!v) { seen_zero = true; continue; }
        if (seen_zero) {
          std::fprintf(stderr, "[RVFI] ERROR cyc=%llu lane=%d non-contiguous rvfi_valid=0x%02x\n",
                       (unsigned long long)cyc, k, unsigned(valid));
          ++errors; return false;
        }
        const uint64_t order     = lane_u64(t->rvfi_order, k);
        const uint32_t insn      = t->rvfi_insn[k];
        const bool     trap      = (t->rvfi_trap >> k) & 1u;
        const bool     halt      = (t->rvfi_halt >> k) & 1u;
        const bool     intr      = (t->rvfi_intr >> k) & 1u;
        const uint8_t  mode      = (t->rvfi_mode >> (2 * k)) & 3u;
        const uint8_t  ixl       = (t->rvfi_ixl >> (2 * k)) & 3u;
        const uint8_t  rs1_addr  = (t->rvfi_rs1_addr >> (5 * k)) & 0x1fu;
        const uint8_t  rs2_addr  = (t->rvfi_rs2_addr >> (5 * k)) & 0x1fu;
        const uint64_t rs1_rdata = lane_u64(t->rvfi_rs1_rdata, k);
        const uint64_t rs2_rdata = lane_u64(t->rvfi_rs2_rdata, k);
        const uint8_t  rd_addr   = (t->rvfi_rd_addr >> (5 * k)) & 0x1fu;
        const uint64_t rd_wdata  = lane_u64(t->rvfi_rd_wdata, k);
        const uint64_t pc_rdata  = lane_u64(t->rvfi_pc_rdata, k);
        const uint64_t pc_wdata  = lane_u64(t->rvfi_pc_wdata, k);
        const uint64_t mem_addr  = lane_u64(t->rvfi_mem_addr, k);
        const uint8_t  mem_rmask = (t->rvfi_mem_rmask >> (8 * k)) & 0xffu;
        const uint8_t  mem_wmask = (t->rvfi_mem_wmask >> (8 * k)) & 0xffu;
        const uint64_t misa_w    = lane_u64(t->rvfi_csr_misa_wdata, k);
        const uint64_t mcause_r  = lane_u64(t->rvfi_csr_mcause_rdata, k);
        const uint64_t scause_r  = lane_u64(t->rvfi_csr_scause_rdata, k);

        auto fail = [&](const char *msg) {
          std::fprintf(stderr,
                       "[RVFI] ERROR cyc=%llu order=%llu lane=%d pc=%016llx->%016llx insn=%08x trap=%d intr=%d mode=%u: %s\n",
                       (unsigned long long)cyc, (unsigned long long)order, k,
                       (unsigned long long)pc_rdata, (unsigned long long)pc_wdata, insn,
                       int(trap), int(intr), unsigned(mode), msg);
          ++errors;
          return false;
        };

        if (order != expected_order) return fail("rvfi_order non-monotonic");
        if (halt)                    return fail("rvfi_halt asserted");
        if (ixl != 2u)               return fail("rvfi_ixl != 2 (RV64)");
        if (mode == 2u)              return fail("rvfi_mode == 2 (reserved)");
        if ((misa_w >> 62) != 2ull)  return fail("rvfi_csr_misa MXL != 2");
        if (rs1_addr == 0 && rs1_rdata != 0) return fail("rs1_addr==0 && rs1_rdata!=0");
        if (rs2_addr == 0 && rs2_rdata != 0) return fail("rs2_addr==0 && rs2_rdata!=0");
        if (rd_addr  == 0 && rd_wdata  != 0) return fail("rd_addr==0 && rd_wdata!=0");
        if (trap && (rd_addr != 0 || rd_wdata != 0 || mem_rmask != 0 || mem_wmask != 0))
          return fail("trapping insn has non-zero rd or mem mask");
        if ((mem_rmask | mem_wmask) && (mem_addr & 7ull))
          return fail("rvfi_mem_addr not 8-byte aligned");
        if (has_prev && !intr && pc_rdata != prev_pc_wdata) {
          std::fprintf(stderr, "[RVFI] pc discontinuity: prev_pc_wdata=%016llx != pc_rdata=%016llx\n",
                       (unsigned long long)prev_pc_wdata, (unsigned long long)pc_rdata);
          return fail("pc_wdata != next pc_rdata");
        }
        if (intr && !(mcause_r >> 63) && !(scause_r >> 63))
          return fail("rvfi_intr asserted without interrupt MSB in mcause/scause");

        if (trap) ++traps;
        if (intr) ++intrs;
        if (mem_rmask | mem_wmask) ++mem_ops;
        prev_pc_wdata = pc_wdata;
        has_prev = true;
        ++expected_order;
      }
      return true;
    }
  } rvfi;
  const bool rvfi_on = (std::getenv("SOC_TB_RVFI") == nullptr) || (std::strcmp(std::getenv("SOC_TB_RVFI"), "0") != 0);
#endif
  const bool prof_on = std::getenv("SOC_TB_PROF") != nullptr;
  const bool dbg_on = std::getenv("SOC_TB_DBG") != nullptr;
  const char *ptw_env = std::getenv("SOC_TB_PTW");
  const uint64_t ptw_t0 = ptw_env ? std::strtoull(ptw_env, nullptr, 0) : 0;
  const bool commit_log = std::getenv("SOC_TB_COMMIT") != nullptr;
  const char *stlog_env = std::getenv("SOC_TB_STLOG");
  const uint64_t stlog_want = stlog_env ? (uint64_t(std::strtoull(stlog_env, nullptr, 16)) & ~7ull) : 0;
  const bool noop_on = std::getenv("SOC_TB_NOOP") != nullptr;
  const bool pmu_print = std::getenv("SOC_TB_PMU") != nullptr;
  const uint64_t pmu_iv = std::getenv("SOC_TB_PMU_IV") ? std::strtoull(std::getenv("SOC_TB_PMU_IV"), nullptr, 0) : 0;
  const bool fpr_active = fpr::on();
  const bool pmu_active = pmu_print || (pmu_iv != 0);
  uint64_t pmu_last[kPmuEv] = {0}, pmu_next = pmu_iv;
  (void)dbg_on; (void)ptw_env; (void)ptw_t0; (void)pmu_active; (void)pmu_last; (void)pmu_next; (void)fpr_active; (void)pmu_front_door; (void)pmu_started; (void)pmu_warmup_insts;
  unsigned long long skipped_cycles = 0;
long long eval_ns = 0, eval_n = 0, ev_ns[4] = {0}, ev_k = 0;
#ifdef SOC_TB_TRACE
#define TDUMP() do { if (tfp && tr_on) tfp->dump(tr_time++); } while (0)
#else
#define TDUMP() do {} while (0)
#endif
#define EVAL() do { if (__builtin_expect(prof_on, 0)) { auto e0 = std::chrono::steady_clock::now(); top->eval(); auto dt = std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - e0).count(); eval_ns += dt; ev_ns[ev_k++ & 3] += dt; ++eval_n; } else { top->eval(); } TDUMP(); } while (0)
  uint32_t env_modeled_prev = 0; uint64_t env_rdata_prev = 0;
    // false during reset and the SRAM sweep that follows it (soc_top init_done): the testbench models (DDR, peripherals, monitors)
  // start with the first cycle after init_done, like the trace-model's first cycle
  bool running = false;
auto tick = [&](int phase) {
    // DDR slave outputs -> RTL
    ddr.comb_outputs();
    top->d_arready = ddr.io.ar.arready;
    top->d_rvalid = ddr.io.r.rvalid;
    top->d_rid = ddr.io.r.rid;
    for (int w = 0; w < 8; ++w) top->d_rdata[w] = axi_compat::get_u32(ddr.io.r.rdata, w);
    top->d_awready = ddr.io.aw.awready;
    top->d_wready = ddr.io.w.wready;
    top->d_bvalid = ddr.io.b.bvalid;
    top->d_bid = ddr.io.b.bid;
    top->d_bresp = ddr.io.b.bresp;
    EVAL();
    {   // peripheral environment: region decode + same-cycle read data (combinational inputs of peripheral_axi)
      auto *Rt = top->rootp;
      const uint64_t pa = uint64_t(Rt->soc_top__DOT__u_core_tile__DOT__peripheral_req_mmio_addr);
      top->env_modeled = PeripheralModel::is_modeled_mmio(pa) ? 1 : 0;
      if (top->env_modeled != env_modeled_prev) EVAL();   // env_rd_en depends on env_modeled: let it settle before reading it (a stale rd_en returned 0 for a read whose address and request arrived in the same cycle)
      top->env_rdata = top->env_rd_en ? read_mmio(periph, uint64_t(top->env_rd_addr), top->env_rd_func3) : 0;
      if (top->env_rdata != env_rdata_prev) EVAL();   // an eval with unchanged inputs is a no-op
      env_modeled_prev = top->env_modeled; env_rdata_prev = top->env_rdata;
    }
    // RTL master outputs -> DDR
    ddr.io.ar.arvalid = top->d_arvalid;
    ddr.io.ar.arid = top->d_arid;
    ddr.io.ar.araddr = top->d_araddr;
    ddr.io.ar.arlen = top->d_arlen;
    ddr.io.ar.arsize = sim_ddr::AXI_SIZE_CODE;
    ddr.io.ar.arburst = sim_ddr::AXI_BURST_INCR;
    ddr.io.r.rready = top->d_rready;
    ddr.io.aw.awvalid = top->d_awvalid;
    ddr.io.aw.awid = top->d_awid;
    ddr.io.aw.awaddr = top->d_awaddr;
    ddr.io.aw.awlen = top->d_awlen;
    ddr.io.aw.awsize = sim_ddr::AXI_SIZE_CODE;
    ddr.io.aw.awburst = sim_ddr::AXI_BURST_INCR;
    ddr.io.w.wvalid = top->d_wvalid;
    for (int w = 0; w < 8; ++w) axi_compat::set_u32(ddr.io.w.wdata, w, top->d_wdata[w]);
    ddr.io.w.wstrb = top->d_wstrb;
    ddr.io.w.wlast = top->d_wlast;
    ddr.io.b.bready = top->d_bready;
    ddr.comb_inputs();
#ifdef SOC_TB_PROBE
    if (phase == 0 && running && __builtin_expect(dbg_on, 0)) {
      auto *R = top->rootp;
      std::fprintf(stderr, "[cyc %llu] mem_req v=%d a=%08x acc=%d resp_v=%d | dc_req v=%d a=%08x resp v=%d r=%d m=%d | ld v=%d%d%d%d a3=%08x | ldresp v=%d%d%d%d | st v=%d\n",
                   (unsigned long long)cycles + 1, R->soc_top__DOT__u_core_tile__DOT__mem_req_valid, R->soc_top__DOT__u_core_tile__DOT__mem_req_addr, R->soc_top__DOT__u_core_tile__DOT__mem_req_accepted, R->soc_top__DOT__u_core_tile__DOT__mem_resp_valid,
                   R->soc_top__DOT__u_core_tile__DOT__dc_req_valid, R->soc_top__DOT__u_core_tile__DOT__dc_req_addr, R->soc_top__DOT__u_core_tile__DOT__dc_resp_valid, R->soc_top__DOT__u_core_tile__DOT__dc_resp_retry, R->soc_top__DOT__u_core_tile__DOT__dc_resp_miss,
                   R->soc_top__DOT__u_core_tile__DOT__lsu2dcache_load_ports_valid[0], R->soc_top__DOT__u_core_tile__DOT__lsu2dcache_load_ports_valid[1], R->soc_top__DOT__u_core_tile__DOT__lsu2dcache_load_ports_valid[2], R->soc_top__DOT__u_core_tile__DOT__lsu2dcache_load_ports_valid[3],
                   R->soc_top__DOT__u_core_tile__DOT__lsu2dcache_load_ports_addr[3],
                   R->soc_top__DOT__u_core_tile__DOT__dcache2lsu_load_resps_valid[0], R->soc_top__DOT__u_core_tile__DOT__dcache2lsu_load_resps_valid[1], R->soc_top__DOT__u_core_tile__DOT__dcache2lsu_load_resps_valid[2], R->soc_top__DOT__u_core_tile__DOT__dcache2lsu_load_resps_valid[3],
                   R->soc_top__DOT__u_core_tile__DOT__lsu2dcache_store_ports_valid[0]);
    }
    if (phase == 0 && running && trace_path && !compare_fail) {
      static std::vector<uint8_t> gi(kInBytesProbe), go(kOutBytesProbe);
      static bool skipped_reset = false;
      uint8_t flags;
      if (!skipped_reset) { for (int k = 0; k < 3; ++k) trace.next(flags); skipped_reset = true; }
      if (trace.next(flags)) {
        soc_probe(top, gi.data(), go.data());
        if (const char *show = std::getenv("SOC_TB_SHOW")) {   // comma list of field names: print ref/rtl element 0 every cycle
          std::string list = std::string(",") + show + ",";
          std::fprintf(stderr, "[cyc %llu]", (unsigned long long)cycles + 1);
          for (const auto &f : kProbe) {
            if (list.find(std::string(",") + f.name + ",") == std::string::npos) continue;
            const uint8_t *g = (f.is_out ? go.data() : gi.data()) + f.off;
            const uint8_t *e = (f.is_out ? trace.rec.data() + kInBytesProbe : trace.rec.data()) + f.off;
            unsigned long long gv = ttg::get_elem(g, f.ebytes), ev = ttg::get_elem(e, f.ebytes);
            std::fprintf(stderr, " %s=%llx%s", f.name, ev, gv == ev ? "" : (std::string("(rtl ") + std::to_string(gv) + ")").c_str());
          }
          std::fprintf(stderr, "\n");
        }
        if (compare_boundary(gi.data(), go.data(), trace.rec.data(), trace.rec.data() + kInBytesProbe, cycles + 1)) {
          compare_fail = 1; done = true;
        }
      }
    }
#endif  // SOC_TB_PROBE
#if defined(SOC_TB_DEBUG) && defined(SOC_LSU_PIPE)
    if (phase == 0 && running && std::getenv("SOC_TB_LSUEVT")) {   // per-cycle LSU boundary events (same format as the model's LSU_PIPE_EVT)
      auto *R = top->rootp;
#define LSUP(n) R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_lsu__DOT__##n
      std::fprintf(stderr, "E t=%llu wb:", (unsigned long long)cycles + 1);
      for (int p = 0; p < LSU_LDU_COUNT; ++p) if (LSUP(lsu2exe_wb_valid) >> p & 1) std::fprintf(stderr, " %d=r%d/p%d/e%d/f%d", p, (int)LSUP(lsu2exe_wb_uop_rob_idx)[p], (int)LSUP(lsu2exe_wb_uop_dest_preg)[p], (int)(LSUP(lsu2exe_wb_uop_dest_en) >> p & 1), (int)(LSUP(lsu2exe_wb_uop_rob_flag) >> p & 1)),
        std::fprintf(stderr, "/v%x/d%x/f%d%d", (unsigned)LSUP(lsu2exe_wb_uop_result)[p], (unsigned)LSUP(lsu2exe_wb_uop_diag_val)[p],
                     (int)(LSUP(lsu2exe_wb_uop_page_fault_load) >> p & 1), (int)(LSUP(lsu2exe_wb_uop_page_fault_store) >> p & 1));
      std::fprintf(stderr, " sta:");
      for (int p = 0; p < LSU_STA_COUNT; ++p) if (LSUP(lsu2exe_sta_wb_valid) >> p & 1) std::fprintf(stderr, " %d=r%d/f%d", p, (int)LSUP(lsu2exe_sta_wb_uop_rob_idx)[p], (int)(LSUP(lsu2exe_sta_wb_uop_rob_flag) >> p & 1)),
        std::fprintf(stderr, "/v%x/d%x/f%d", (unsigned)LSUP(lsu2exe_sta_wb_uop_result)[p], (unsigned)LSUP(lsu2exe_sta_wb_uop_diag_val)[p],
                     (int)(LSUP(lsu2exe_sta_wb_uop_page_fault_store) >> p & 1));
      std::fprintf(stderr, " dl:");
      for (int p = 0; p < LSU_LDU_COUNT; ++p) if (LSUP(lsu2dcache_load_ports_valid)[p]) std::fprintf(stderr, " %d=%x/%x", p, (unsigned)LSUP(lsu2dcache_load_ports_addr)[p], (unsigned)LSUP(lsu2dcache_load_ports_req_id)[p]);
      std::fprintf(stderr, " ds:");
      for (int p = 0; p < (int)std::size(LSUP(lsu2dcache_store_ports_valid).m_storage); ++p) if (LSUP(lsu2dcache_store_ports_valid)[p]) std::fprintf(stderr, " %d=%x/%d", p, (unsigned)LSUP(lsu2dcache_store_ports_addr)[p], (int)LSUP(lsu2dcache_store_ports_req_id)[p]);
      std::fprintf(stderr, " mmu:");
      for (int p = 0; p < LSU_AGU_COUNT; ++p) if (LSUP(lsu2mmu_req_valid) >> p & 1) std::fprintf(stderr, " %c%d=%d", (LSUP(lsu2mmu_req_is_store) >> p & 1) ? 'S' : 'L', p, (int)LSUP(lsu2mmu_req_entry_idx)[p]);   // DTLB ports (one per physical AGU)
      std::fprintf(stderr, " d: sf=%d lf=%d tl=%d/%d cp=%d", (int)LSUP(lsu2dis_stq_free), (int)LSUP(lsu2dis_ldq_free), (int)LSUP(lsu2dis_stq_tail),
                   (int)LSUP(lsu2dis_stq_tail_flag), (int)LSUP(lsu2rob_committed_store_pending));
      {
        unsigned dsa = 0, dla = 0;
        for (int i = 0; i < 8; i++) { dsa |= (unsigned)(LSUP(dis2lsu_alloc_req) >> i & 1) << i; dla |= (unsigned)(LSUP(dis2lsu_ldq_alloc_req) >> i & 1) << i; }
        std::fprintf(stderr, " b: mp=%d fl=%d cl=%llx dsa=%x dla=%x cm=%x", (int)LSUP(dec_bcast_mispred), (int)LSUP(rob_bcast_flush),
                     (unsigned long long)LSUP(dec_bcast_clear_mask), dsa, dla, (unsigned)LSUP(rob_commit_valid));
      }
      std::fprintf(stderr, " in:");
      for (int p = 0; p < LSU_AGU_COUNT; ++p) if (LSUP(mmu2lsu_resp_valid) >> p & 1) std::fprintf(stderr, " m%d=%d/%x", p, (int)LSUP(mmu2lsu_resp_result)[p], (unsigned)LSUP(mmu2lsu_resp_paddr)[p]);
      for (int p = 0; p < LSU_LDU_COUNT; ++p) if (LSUP(dcache2lsu_load_resps_valid)[p]) std::fprintf(stderr, " dr%d=%x/%d", p, (unsigned)(LSUP(dcache2lsu_load_resps_req_id)[p] & 0x7fffffffu), (int)LSUP(dcache2lsu_load_resps_replay)[p]);
      for (int p = 0; p < (int)std::size(LSUP(dcache2lsu_store_resps_valid).m_storage); ++p) if (LSUP(dcache2lsu_store_resps_valid)[p]) std::fprintf(stderr, " sr%d=%d/%d", p, (int)LSUP(dcache2lsu_store_resps_req_id)[p], (int)LSUP(dcache2lsu_store_resps_replay)[p]);
      if (LSUP(dcache2lsu_mshr_fill)) std::fprintf(stderr, " fill=%x", (unsigned)LSUP(dcache2lsu_mshr_fill_line));
      for (int p = 0; p < LSU_LDU_COUNT; ++p) if (LSUP(dcache2lsu_load_retry_busy)[p]) std::fprintf(stderr, " rb%d", p);
      for (int p = 0; p < (int)std::size(LSUP(dcache2lsu_store_retry_busy).m_storage); ++p) if (LSUP(dcache2lsu_store_retry_busy)[p]) std::fprintf(stderr, " sb%d", p);
      std::fprintf(stderr, " ai:");
      for (int p = 0; p < 8; ++p) if (LSUP(lsu2dis_ldq_alloc_valid) >> p & 1) std::fprintf(stderr, " %d", (int)LSUP(lsu2dis_ldq_alloc_idx)[p]);
      std::fprintf(stderr, " x:");
      for (int p = 0; p < LSU_SDU_COUNT; ++p) if (top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_lsu__DOT__exe2lsu_sdu_req_valid >> p & 1)
        std::fprintf(stderr, " D%d=%d", p, (int)LSUP(exe2lsu_sdu_req_uop_stq_idx)[p]);
      if (const char *si = std::getenv("SOC_TB_STQ")) {
        const auto &fld = R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_lsu__DOT__u_core__DOT__sq[std::atoi(si)];
        auto bit = [&](int k) { return (int)((fld[k / 32] >> (k % 32)) & 1u); };
        constexpr int kBase = 1 + kCfg_ROB_IDX_WIDTH + kCfg_PRF_IDX_WIDTH + 3 + kXlen + kCfg_PA_BITS + kXlen;  // = done bit (LSB first: rob_flag rob_idx dest func3 data paddr vaddr)
        std::fprintf(stderr, " Q[%s]: va=%d pa=%d dv=%d pf=%d wbp=%d wbd=%d cmt=%d mmw=%d done=%d", si, bit(kBase + 13), bit(kBase + 12), bit(kBase + 11), bit(kBase + 10), bit(kBase + 4), bit(kBase + 3), bit(kBase + 2), bit(kBase + 1), bit(kBase));
      }
      std::fprintf(stderr, "\n");
    }
#endif
    if (phase == 0 && running) {   // the CPU acts in tick 0: look at the retirement stream before the edge
#ifdef SOC_TB_FM
#ifndef SOC_TB_NO_PMU
      if (__builtin_expect(ptw_env != nullptr, 0)) { if (cycles + 1 >= ptw_t0 && cycles + 1 <= ptw_t0 + 200) { auto &R = *top->rootp; const char *E = "soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine"; (void)E;
        if (R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__issue_walk_read || R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__event_hit)
          std::fprintf(stderr, "[PTW cyc %llu] issue=%d addr=%x event_hit=%d data=%llx fault=%d state=%d\n", (unsigned long long)cycles + 1, (int)R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__issue_walk_read, (unsigned)R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__walk_read_addr, (int)R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__event_hit, (unsigned long long)R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__event_data, (int)R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__pub_fault, (int)R.soc_top__DOT__u_core_tile__DOT__u_ptw__DOT__u_engine__DOT__state_q); } }
#endif
      if (fm_on && !fm_pend.empty()) fm_flush(cycles);   // commits of the previous cycle: their register values are visible now
#endif
#ifdef SOC_TB_RVFI
      if (rvfi_on && !compare_fail && !rvfi.check(top, cycles)) { compare_fail = 1; done = true; }
#endif
#ifndef SOC_TB_NO_PMU
      if (__builtin_expect(fpr_active, 0)) {   // alignment fingerprints: S2 FTQ writes and predictor-table updates of this cycle (raw cycles from reset, matching trace-model ctx->perf.cycle - 1)
        auto *R = top->rootp;
        fpr::set_raw_cycle(cycles);
        if (R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__s2_wr_en)   // the S2 write into the FTQ (by name, not by struct bit position)
          fpr::pt(R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__bpu_s2_base_pc,
                  R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__bpu_predict_next_fetch_address,
                  R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__bpu_pred_dir);
        if (R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__u_bpu__DOT__u_brq__DOT__upd_en) {
          const auto &w = R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__u_bpu__DOT__u_brq__DOT__upd_br;
          auto bits = [&](int lo, int n) { uint64_t v = 0; for (int b = 0; b < n; ++b) { const int k = lo + b; v |= uint64_t((w[k / 32] >> (k % 32)) & 1u) << b; } return uint32_t(v); };
          // ftb_br_upd_t, LSB first: target[kXlen] pred_dir[1] actual_dir[1] br_type[3] is_rvc[1] carried[1] offset[4]
          const uint32_t pc32    = uint32_t(R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__u_bpu__DOT__u_brq__DOT__upd_pc);
          const uint32_t start32 = uint32_t(R->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_front__DOT__u_front__DOT__u_pred_path__DOT__u_bpu__DOT__u_brq__DOT__upd_start);
          fpr::up(pc32, bits(kXlen + 1, 1), bits(kXlen + 2, 3), bits(0, 32), bits(kXlen, 1), 4u,
                  bits(kXlen + 5, 1), uint64_t(start32), (bits(kXlen + 6, 1) << 4) | bits(kXlen + 7, 4));
        }
      }
#endif  // SOC_TB_NO_PMU
      for (int i = 0; i < 8; ++i)
        if (ttg_getbit(top->rob_commit_valid, i)) {
          const bool is_flush_self = top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__rob_bcast_flush_self;
          if (!top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__rob_bcast_interrupt && !is_flush_self) {
            ++committed;   // reference: commit_num skips interrupt / flush_self slots
            if (pmu_front_door) {
              if (top->rob_commit_uop_type[i] == kUopMret) {
                pmu_front_door = false; pmu_warmup_insts = 0;
                if (roi_warmup == 0) pmu_started = true;
              }
            } else if (!pmu_started) {
              if (++pmu_warmup_insts >= roi_warmup) pmu_started = true;
            }
            if (roi_target && !done) {
              if (roi_front_door) {
                if (top->rob_commit_uop_type[i] == kUopMret) {
                  roi_front_door = false; roi_insts = 0; roi_cyc_base = cycles;
                  if (roi_warmup == 0) roi_started = true;
                }
              } else {
                ++roi_insts;
                if (!roi_started && roi_insts >= roi_warmup) {
                  roi_insts = 0; roi_cyc_base = cycles; roi_started = true;
                }
                if (roi_started && roi_insts >= roi_target) {
                  roi_done = true; done = true;
                }
              }
            }
          }
#ifdef SOC_TB_FM
          if (is_flush_self) { /* RAW violator refetched from own pc without committing */ }
          else if (fm_on && !done && top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__rob_bcast_interrupt) fm_pend.push_back({0, 0, 0, true});
          else if (fm_on && !done && (top->rob_commit_uop_type[i] != kUopEbreak ||
                                      (semihost && pmem_read(uint32_t(top->ftq_commit_info_resp_pc[i]) - 4) == 0x01f01013u && pmem_read(uint32_t(top->ftq_commit_info_resp_pc[i]) + 4) == 0x40705013u) ||
                                      (ebreak_trap && pmem_read(uint32_t(top->ftq_commit_info_resp_pc[i]) - 4) != 0x01e01013u))) {   // semihost marker or SOC_TB_EBREAK_TRAP non-exit ebreak: real breakpoint exception
            const bool de = ttg_getbit(top->rob_commit_uop_dest_en, i);
            fm_pend.push_back({top->ftq_commit_info_resp_pc[i], de ? top->rob_commit_uop_dest_areg[i] : 0u,
                               
                               top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_ren__DOT__ren_commit_dest_preg[i], false});
            {   // a page fault the RTL takes (its TLB / walker may still see a stale PTE until sfence.vma): the model takes the same one
              const bool pfs = ttg_getbit(top->rob_commit_uop_page_fault_store, i), pfl = ttg_getbit(top->rob_commit_uop_page_fault_load, i);
              if (pfs || pfl) fm_pend.back().pf = pfs ? 2 : 1;
            }
#ifdef SOC_FP
            if (de && ((top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_rob__DOT__rob_commit_uop_dest_fp >> i) & 1)) {
              auto &p = fm_pend.back();
              p.fp = true; p.rd = 0; p.frd = top->rob_commit_uop_dest_areg[i] & 31; p.fpreg = p.preg;
            }
#endif
          }
#endif
          last_commit_pc = tb_xlen_t(top->ftq_commit_info_resp_pc[i]);
          if (__builtin_expect(commit_log, 0)) std::fprintf(stderr, "[cyc %llu] commit[%d] type=%d pc=%llx\n", (unsigned long long)cycles + 1, i,
                                                         top->rob_commit_uop_type[i], (unsigned long long)top->ftq_commit_info_resp_pc[i]);
          if (top->rob_commit_uop_type[i] == kUopEbreak) {
            // SOC_TB_SEMIHOST: semihosting marker sequence; SOC_TB_EBREAK_TRAP: normal ebreak traps, only `slli x0,x0,0x1e; ebreak` exits.
            const uint32_t epc = uint32_t(top->ftq_commit_info_resp_pc[i]);
            const bool marker = (semihost && pmem_read(epc - 4) == 0x01f01013u && pmem_read(epc + 4) == 0x40705013u) ||
                                (ebreak_trap && pmem_read(epc - 4) != 0x01e01013u);
            if (!marker) done = true;
          }
          // SimCpu::commit_sync: a committing store (or non-LR AMO) applies its device effect and feeds FM store compare
          const bool is_plain_store = (top->rob_commit_uop_type[i] == kInstStore);
          const bool is_amo_store   = (top->rob_commit_uop_type[i] == kInstAmo) &&
                                      ((top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_rob__DOT__rob_commit_uop_func7[i] >> 2) != 2);
          const bool is_exc_commit  = top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__rob_bcast_exception;
          if ((is_plain_store || is_amo_store) && !is_exc_commit && !ttg_getbit(top->rob_commit_uop_page_fault_store, i)) {
            // lp_pkg::lp_stq_t (packed, first field = MSB): ma ss_v ssid mdp va_v pa_v data_v pf mmio lrsc sc_pass suppress trp wbp wbd cmt mmw done
            // vaddr paddr data func3 dest_preg rob_idx rob_flag
            const auto &fld = top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__u_back__DOT__u_lsu__DOT__u_core__DOT__sq[top->rob_commit_uop_stq_idx[i]];
            auto bits = [&](int lo, int w) { uint64_t v = 0; for (int b = 0; b < w; ++b) { int k = lo + b; v |= uint64_t((fld[k / 32] >> (k % 32)) & 1u) << b; } return v; };
            constexpr int kRobFlag = 0, kRobIdx = kRobFlag + 1, kDest = kRobIdx + kCfg_ROB_IDX_WIDTH,
                          kFunc3 = kDest + kCfg_PRF_IDX_WIDTH, kData = kFunc3 + 3, kPaddr = kData + kXlen, kVaddr = kPaddr + kCfg_PA_BITS, kDone = kVaddr + kXlen;
            // flags above done (LSB first): done mmw cmt wbd wbp trp suppress sc_pass lrsc mmio pf data_v pa_v va_v
            constexpr int kSuppress = kDone + 6, kDataV = kDone + 11, kPaV = kDone + 12;
            const bool st_valid = !bits(kSuppress, 1) && bits(kPaV, 1) && bits(kDataV, 1);
            const uint64_t pa_ = bits(kPaddr, kCfg_PA_BITS);
            const uint64_t d_  = bits(kData, kXlen);
            const uint8_t  f3_ = uint8_t(bits(kFunc3, 3));
            const uint8_t  strb_ = (kXlen == 64 && (f3_ & 3) == 3) ? 0xFFu : uint8_t((1u << (1u << (f3_ & 3))) - 1u);
            if (__builtin_expect(stlog_env != nullptr, 0)) {   // debug: every committed store into the 8-byte word of this physical address
              if ((pa_ & ~7ull) == stlog_want && !bits(kSuppress, 1))
                std::fprintf(stderr, "[STLOG] cyc %llu pc=%llx pa=%09llx f3=%u data=%llx%s\n", (unsigned long long)cycles + 1, (unsigned long long)top->ftq_commit_info_resp_pc[i], (unsigned long long)pa_, unsigned(f3_), (unsigned long long)d_, is_amo_store ? " AMO" : "");
            }
            if (st_valid) {
              if (kXlen == 64 && (f3_ & 3) == 3) { periph.on_commit_store(pa_, uint32_t(d_), 2); periph.on_commit_store(pa_ + 4, uint32_t(d_ >> 32), 2); }   // sd / amo*.d = two word stores (as the model)
              else periph.on_commit_store(pa_, uint32_t(d_), f3_);
            }
#ifdef SOC_TB_FM
            if (fm_on && !done && !fm_pend.empty() && !fm_pend.back().irq && (st_valid || is_amo_store)) {
              auto &q = fm_pend.back().st;
              q.is_amo = is_amo_store;
              q.v      = st_valid;
              q.pa     = pa_;
              q.data   = d_;
              q.f3     = f3_;
              q.strb   = strb_;
              q.kind   = (pa_ >= PMEM_RAM_BASE && pa_ < PMEM_RAM_BASE + RAM_SIZE) ? 0 : 2;
            }
#endif
          }
        }
#ifndef SOC_TB_NO_PMU
      if (__builtin_expect(pmu_active && pmu_started, 0)) {  // PMU event bus (EXP-013 tier 1): sum every lane; printed at the end, compared with the trace-model's PMU=1 totals
        const auto &bus = top->rootp->soc_top__DOT__u_core_tile__DOT__u_core__DOT__pmu_ev_inc;
        static_assert(sizeof(bus.m_storage) / sizeof(bus.m_storage[0]) == (kPmuEv * kPmuIncW + 31) / 32,
                      "kPmuEv out of sync with pmu_ev_pkg::PMU_NUM_EV");
        for (int e = 0; e < kPmuEv; ++e) pmu_total[e] += (bus[e >> 2] >> ((e & 3) * 8)) & 0xFFu;
        if (pmu_iv && pmu_total[0] >= pmu_next) {
          std::printf("PMU_IV %llu", (unsigned long long)pmu_total[0]);
          for (int e = 0; e < kPmuEv; ++e) { std::printf(" %llu", (unsigned long long)(pmu_total[e] - pmu_last[e])); pmu_last[e] = pmu_total[e]; }
          std::printf("\n");
          pmu_next += pmu_iv;
        }
      }
#endif  // SOC_TB_NO_PMU
    }
#ifdef SOC_TB_DEBUG
    if (std::getenv("SOC_TB_TICK") && cycles + 1 >= std::strtoull(std::getenv("SOC_TB_TICK"), nullptr, 0)) {
      auto *R = top->rootp;
      std::fprintf(stderr, "  t%02d dcin_ld_v3=%d icache_req=%d | dc_ld_resp_v3=%d retry3=%d | route: ic_resp_v=%d miss=%d\n", phase,
        R->soc_top__DOT__u_core_tile__DOT__rt_dc_ld_valid[3], R->soc_top__DOT__u_core_tile__DOT__dc_icache_req,
        R->soc_top__DOT__u_core_tile__DOT__dc_ld_resp_valid[3], R->soc_top__DOT__u_core_tile__DOT__dc_ld_resp_retry[3],
        R->soc_top__DOT__u_core_tile__DOT__dc_resp_valid, R->soc_top__DOT__u_core_tile__DOT__dc_resp_miss);
    }
#endif
    if (running) ddr.seq();   // the DDR model (and DRAMsim3's clock) starts with the first cycle after reset, like the trace-model
    top->clk = 1;
    if (phase == 0) top->clk_cpu = 1;
    EVAL();
    top->clk = 0;
    top->clk_cpu = 0;
    if (phase == 0 && running) {   // MemSubsystem::seq -> peripheral_model_.tick(); interrupts for the next cycle
      periph.tick();
      top->interrupt_inject_external_irq_pending = irq.external_irq_pending;
      top->interrupt_inject_external_irq_pending_valid = irq.external_irq_pending_valid;
      top->interrupt_inject_supervisor_external_irq_pending = irq.supervisor_external_irq_pending;
      top->interrupt_inject_supervisor_external_irq_pending_valid = irq.supervisor_external_irq_pending_valid;
      top->interrupt_inject_timer_irq_pending = irq.timer_irq_pending;
      top->interrupt_inject_timer_irq_pending_valid = irq.timer_irq_pending_valid;
      top->clint_mtime = periph.timer_value();
    }
    if (__builtin_expect(noop_on, 0) && phase == 5 && cycles == 1000) {   // probe: cost of eval() with nothing changed
      for (int k = 0; k < 3; ++k) {
        auto e0 = std::chrono::steady_clock::now(); top->eval();
        std::fprintf(stderr, "noop eval after edge, #%d: %.1f us\n", k, std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - e0).count() / 1000.0);
      }
    }
    // no eval here: the falling clock edge and the new inputs are evaluated together by the next tick's first eval
    ++ticks;
  };

  // reset: 3 CPU cycles
  top->rst_n = 0; top->clk = 0; top->clk_cpu = 0;
  top->interrupt_inject_external_irq_pending = 0; top->interrupt_inject_external_irq_pending_valid = 1;
  top->interrupt_inject_supervisor_external_irq_pending = 0; top->interrupt_inject_supervisor_external_irq_pending_valid = 1;
  top->interrupt_inject_timer_irq_pending = 0; top->interrupt_inject_timer_irq_pending_valid = 1;
  top->env_modeled = 0; top->env_rdata = 0;
  top->interrupt_inject_external_irq_pending = irq.external_irq_pending; top->interrupt_inject_external_irq_pending_valid = irq.external_irq_pending_valid;
  top->interrupt_inject_supervisor_external_irq_pending = irq.supervisor_external_irq_pending; top->interrupt_inject_supervisor_external_irq_pending_valid = irq.supervisor_external_irq_pending_valid;
  top->interrupt_inject_timer_irq_pending = irq.timer_irq_pending; top->interrupt_inject_timer_irq_pending_valid = irq.timer_irq_pending_valid;
  top->clint_mtime = periph.timer_value();
  for (int c = 0; c < 3; ++c)
    for (int p = 0; p < kTicks; ++p) tick(p);
  top->rst_n = 1;
  // SRAM sweep (docs/modules/common.md 4.1): soc_top keeps the design in reset until init_done; these cycles are not counted
  uint64_t sweep_cycles = 0;
  while (!top->init_done) {
    for (int p = 0; p < kTicks; ++p) tick(p);
    if (++sweep_cycles > 100000) { std::fprintf(stderr, "init_done never came\n"); return 2; }
  }
  running = true;
  const bool trace_cyc = std::getenv("SOC_TB_CYC") != nullptr;
  // SOC_TB_LOG=<n>: every n cycles print the cycle, the committed instructions, the last committed pc, the speed and (with a cycle cap) the time left
  const uint64_t log_every = std::getenv("SOC_TB_LOG") ? std::strtoull(std::getenv("SOC_TB_LOG"), nullptr, 0) : 0;
  const uint64_t max_insts = std::getenv("SOC_TB_MAX_INSTS") ? std::strtoull(std::getenv("SOC_TB_MAX_INSTS"), nullptr, 0) : 0;
  const auto t_start = std::chrono::steady_clock::now();
  auto t_last = t_start; uint64_t cyc_last = 0;
  while (!done && cycles < max_cycles && (!max_insts || committed < max_insts)) {
    sim_time = static_cast<long long>(cycles);
#ifdef SOC_TB_TRACE
    tr_on = tfp && sim_time >= tr_from && sim_time <= tr_to;
#endif
    if (trace_cyc) std::fprintf(stderr, "cyc %llu\n", (unsigned long long)cycles + 1);
    for (int p = 0; p < kTicks; ++p) {
      if (__builtin_expect(prof_on, 0)) {
        auto t0 = std::chrono::steady_clock::now();
        tick(p);
        prof_ns[p] += std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - t0).count(); ++prof_n[p];
      } else {
        tick(p);
      }
      if (p == 0 && done) break;
    }
    ++cycles;
    if (log_every && cycles % log_every == 0) {
      const auto now = std::chrono::steady_clock::now();
      const double el = std::chrono::duration<double>(now - t_start).count(), dt = std::chrono::duration<double>(now - t_last).count();
      const double rate = double(cycles - cyc_last) / (dt > 0 ? dt : 1), avg = double(cycles) / (el > 0 ? el : 1);
      std::fprintf(stderr, "[LOG] cyc=%llu commit=%llu pc=%llx elapsed=%.0fs speed=%.0f cyc/s (avg %.0f)", (unsigned long long)cycles, (unsigned long long)committed,
                   (unsigned long long)last_commit_pc, el, rate, avg);
      if (max_cycles > cycles) std::fprintf(stderr, " eta=%.0fs (to cap %llu)", double(max_cycles - cycles) / avg, (unsigned long long)max_cycles);
      std::fprintf(stderr, "\n");
      t_last = now; cyc_last = cycles;
    }
  }
  if (compare_fail) std::printf("FIRST MISMATCH at cycle %llu (see above)\n", (unsigned long long)cycles + 1);
  if (pmu_print) for (int e = 0; e < kPmuEv; ++e) std::printf("PMU_EV %d %llu\n", e, (unsigned long long)pmu_total[e]);
  std::printf("RTL sim-time(cycle)= %llu, committed= %llu%s\n", (unsigned long long)cycles, (unsigned long long)committed,
              done ? "" : "  (NO EBREAK within the cycle cap)");
  if (roi_target) {
    const uint64_t roi_cyc = (cycles > roi_cyc_base) ? (cycles - 1 - roi_cyc_base) : 0;
    std::printf("RTL ROI: cycle_num= %llu, inst_num= %llu, status= %s\n",
                (unsigned long long)roi_cyc, (unsigned long long)roi_insts, roi_done ? "Success" : "Incomplete");
  }
  if (prof_on) std::fprintf(stderr, "eval: n=%lld total=%.2f s  by-index(ns/eval): %.0f %.0f %.0f %.0f\n", eval_n, eval_ns / 1e9, ev_ns[0]*4.0/eval_n, ev_ns[1]*4.0/eval_n, ev_ns[2]*4.0/eval_n, ev_ns[3]*4.0/eval_n);
  if (prof_on) for (int i = 0; i < 16; ++i) if (prof_n[i]) std::fprintf(stderr, "tick %2d: n=%lld avg=%.1f us\n", i, prof_n[i], prof_ns[i] / 1000.0 / prof_n[i]);
#ifdef SOC_TB_FM
  if (fm_on) { fm_flush(cycles); std::fprintf(stderr, "[FM] %llu instructions checked against the function model (%llu device/counter values adopted, %llu interrupts, %llu stores [%llu MMIO, %llu AMO] and %llu device loads checked%s)%s\n", (unsigned long long)fm.steps, (unsigned long long)fm.synced_io, (unsigned long long)fm.irqs, (unsigned long long)fm.stores_checked, (unsigned long long)fm.mmio_stores_checked, (unsigned long long)fm.amo_stores_checked, (unsigned long long)fm.io_loads, fm.strict ? ", strict CSR on" : "", fm.failed ? "  ** MISMATCH **" : ""); }
#endif
#ifdef SOC_TB_RVFI
  if (rvfi_on) {
    top->eval();
    if (!compare_fail && !rvfi.check(top, cycles)) compare_fail = 1;
    if (!compare_fail && rvfi.expected_order != committed) {
      std::fprintf(stderr, "[RVFI] ERROR retire count mismatch: rvfi=%llu != committed=%llu\n",
                   (unsigned long long)rvfi.expected_order, (unsigned long long)committed);
      ++rvfi.errors; compare_fail = 1;
    }
    std::fprintf(stderr, "[RVFI] %llu instructions checked (%llu traps, %llu intrs, %llu mem ops, %llu protocol errors)%s\n",
                 (unsigned long long)rvfi.expected_order, (unsigned long long)rvfi.traps,
                 (unsigned long long)rvfi.intrs, (unsigned long long)rvfi.mem_ops,
                 (unsigned long long)rvfi.errors, rvfi.errors ? "  ** FAIL **" : "");
  }
#endif
  if (std::getenv("SOC_TB_NOSKIP") == nullptr) std::fprintf(stderr, "idle-skipped cycles: %llu of %llu\n", skipped_cycles, (unsigned long long)cycles);
#ifdef SOC_TB_COV
  {
    const char *cov_out = std::getenv("SOC_TB_COV_OUT") ? std::getenv("SOC_TB_COV_OUT") : "coverage.dat";
    Verilated::threadContextp()->coveragep()->write(cov_out);
  }
#endif
#ifdef SOC_TB_TRACE
  if (tfp) { tfp->close(); delete tfp; }
#endif
  delete top;
  return compare_fail ? 3 : (done ? 0 : 1);
}
