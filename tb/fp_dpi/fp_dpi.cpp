// F/D arithmetic of the RTL's FP units for simulation (DPI-C): Berkeley softfloat, same semantics as Ref_cpu::RVFD() of the
// function model (the per-commit reference).  The instruction fields come from the uop: op5 = inst[6:2], f3 = rm / funct3,
// f7rs2 = inst[31:20] (funct7 | rs2), operands a / b / c = FP registers rs1 / rs2 / rs3, xi = integer rs1.
// Replaced by a synthesizable datapath in S7.  Reserved encodings and reserved rounding modes (the illegal-instruction
// traps) return 0 with no flags and fp_dpi_bad = 1.
#include <cstdint>
#include <cstdlib>
#include <mutex>

extern "C" {
#include "softfloat.h"
}

namespace {
constexpr uint16_t kCanonNaN16 = 0x7e00u;
constexpr uint32_t kCanonNaN32 = 0x7fc00000u;
constexpr uint64_t kCanonNaN64 = 0x7ff8000000000000ull;
constexpr uint32_t S32 = 0x80000000u;
constexpr uint64_t S64 = 0x8000000000000000ull;

inline uint64_t nanbox16(uint16_t v) { return 0xFFFFFFFFFFFF0000ull | v; }
inline uint16_t unbox16(uint64_t v) { return (v >> 16) == 0xFFFFFFFFFFFFull ? static_cast<uint16_t>(v) : kCanonNaN16; }
inline uint64_t nanbox32(uint32_t v) { return 0xFFFFFFFF00000000ull | v; }
inline uint32_t unbox32(uint64_t v) { return (v >> 32) == 0xFFFFFFFFu ? static_cast<uint32_t>(v) : kCanonNaN32; }
inline float16_t to_f16(uint16_t v) { float16_t f; f.v = v; return f; }
inline float32_t to_f32(uint32_t v) { float32_t f; f.v = v; return f; }
inline float64_t to_f64(uint64_t v) { float64_t f; f.v = v; return f; }

constexpr uint32_t kFliS[32] = {
  0xbf800000u, 0x00800000u, 0x37800000u, 0x38000000u, 0x3b800000u, 0x3c000000u, 0x3d800000u, 0x3e000000u,
  0x3e800000u, 0x3ea00000u, 0x3ec00000u, 0x3ee00000u, 0x3f000000u, 0x3f200000u, 0x3f400000u, 0x3f600000u,
  0x3f800000u, 0x3fa00000u, 0x3fc00000u, 0x3fe00000u, 0x40000000u, 0x40200000u, 0x40400000u, 0x40800000u,
  0x41000000u, 0x41800000u, 0x43000000u, 0x43800000u, 0x47000000u, 0x47800000u, 0x7f800000u, 0x7fc00000u
};
constexpr uint64_t kFliD[32] = {
  0xbff0000000000000ull, 0x0010000000000000ull, 0x3ef0000000000000ull, 0x3f00000000000000ull,
  0x3f70000000000000ull, 0x3f80000000000000ull, 0x3fb0000000000000ull, 0x3fc0000000000000ull,
  0x3fd0000000000000ull, 0x3fd4000000000000ull, 0x3fd8000000000000ull, 0x3fdc000000000000ull,
  0x3fe0000000000000ull, 0x3fe4000000000000ull, 0x3fe8000000000000ull, 0x3fec000000000000ull,
  0x3ff0000000000000ull, 0x3ff4000000000000ull, 0x3ff8000000000000ull, 0x3ffc000000000000ull,
  0x4000000000000000ull, 0x4004000000000000ull, 0x4008000000000000ull, 0x4010000000000000ull,
  0x4020000000000000ull, 0x4030000000000000ull, 0x4060000000000000ull, 0x4070000000000000ull,
  0x40e0000000000000ull, 0x40f0000000000000ull, 0x7ff0000000000000ull, 0x7ff8000000000000ull
};

inline bool is_nan32(uint32_t v) { return ((v & 0x7F800000u) == 0x7F800000u) && ((v & 0x007FFFFFu) != 0); }
inline bool is_snan32(uint32_t v) { return is_nan32(v) && (((v >> 22) & 1u) == 0); }
inline bool is_nan64(uint64_t v) { return ((v >> 52) & 0x7FFu) == 0x7FFu && (v & 0x000FFFFFFFFFFFFFull) != 0; }
inline bool is_snan64(uint64_t v) { return is_nan64(v) && ((v >> 51) & 1u) == 0; }

template <typename UInt, int EXPW, int MANTW>
uint32_t fclass_generic(UInt bits) {
  const UInt sign = (bits >> (EXPW + MANTW)) & 1u;
  const UInt exp = (bits >> MANTW) & ((UInt(1) << EXPW) - 1);
  const UInt mant = bits & ((UInt(1) << MANTW) - 1);
  const bool expmax = exp == ((UInt(1) << EXPW) - 1);
  const bool zero = exp == 0 && mant == 0, sub = exp == 0 && mant != 0, inf = expmax && mant == 0, nan = expmax && mant != 0;
  if (nan) return ((mant >> (MANTW - 1)) & 1u) ? (1u << 9) : (1u << 8);
  if (inf) return sign ? (1u << 0) : (1u << 7);
  if (zero) return sign ? (1u << 3) : (1u << 4);
  if (sub) return sign ? (1u << 2) : (1u << 5);
  return sign ? (1u << 1) : (1u << 6);
}

uint32_t f32_min_riscv(uint32_t a, uint32_t b) {
  if (is_snan32(a) || is_snan32(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  const bool an = is_nan32(a), bn = is_nan32(b);
  if (an && bn) return kCanonNaN32;
  if (an) return b;
  if (bn) return a;
  if (f32_lt(to_f32(a), to_f32(b))) return a;
  if (f32_lt(to_f32(b), to_f32(a))) return b;
  return a | b;   // -0.0 wins on ties
}
uint32_t f32_max_riscv(uint32_t a, uint32_t b) {
  if (is_snan32(a) || is_snan32(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  const bool an = is_nan32(a), bn = is_nan32(b);
  if (an && bn) return kCanonNaN32;
  if (an) return b;
  if (bn) return a;
  if (f32_lt(to_f32(a), to_f32(b))) return b;
  if (f32_lt(to_f32(b), to_f32(a))) return a;
  return a & b;   // +0.0 wins on ties
}
uint64_t f64_min_riscv(uint64_t a, uint64_t b) {
  if (is_snan64(a) || is_snan64(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  const bool an = is_nan64(a), bn = is_nan64(b);
  if (an && bn) return kCanonNaN64;
  if (an) return b;
  if (bn) return a;
  if (f64_lt(to_f64(a), to_f64(b))) return a;
  if (f64_lt(to_f64(b), to_f64(a))) return b;
  return a | b;
}
uint64_t f64_max_riscv(uint64_t a, uint64_t b) {
  if (is_snan64(a) || is_snan64(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  const bool an = is_nan64(a), bn = is_nan64(b);
  if (an && bn) return kCanonNaN64;
  if (an) return b;
  if (bn) return a;
  if (f64_lt(to_f64(a), to_f64(b))) return b;
  if (f64_lt(to_f64(b), to_f64(a))) return a;
  return a & b;
}
uint32_t f32_minm_riscv(uint32_t a, uint32_t b) {
  if (is_snan32(a) || is_snan32(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  if (is_nan32(a) || is_nan32(b)) return kCanonNaN32;
  if (f32_lt(to_f32(a), to_f32(b))) return a;
  if (f32_lt(to_f32(b), to_f32(a))) return b;
  return a | b;
}
uint32_t f32_maxm_riscv(uint32_t a, uint32_t b) {
  if (is_snan32(a) || is_snan32(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  if (is_nan32(a) || is_nan32(b)) return kCanonNaN32;
  if (f32_lt(to_f32(a), to_f32(b))) return b;
  if (f32_lt(to_f32(b), to_f32(a))) return a;
  return a & b;
}
uint64_t f64_minm_riscv(uint64_t a, uint64_t b) {
  if (is_snan64(a) || is_snan64(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  if (is_nan64(a) || is_nan64(b)) return kCanonNaN64;
  if (f64_lt(to_f64(a), to_f64(b))) return a;
  if (f64_lt(to_f64(b), to_f64(a))) return b;
  return a | b;
}
uint64_t f64_maxm_riscv(uint64_t a, uint64_t b) {
  if (is_snan64(a) || is_snan64(b)) softfloat_exceptionFlags |= softfloat_flag_invalid;
  if (is_nan64(a) || is_nan64(b)) return kCanonNaN64;
  if (f64_lt(to_f64(a), to_f64(b))) return b;
  if (f64_lt(to_f64(b), to_f64(a))) return a;
  return a & b;
}
uint64_t f64_cvtmod_w_d_riscv(uint64_t a) {
  const bool sign = (a >> 63) != 0;
  const uint32_t exp = (a >> 52) & 0x7FFu;
  const uint64_t mant = a & 0x000FFFFFFFFFFFFFull;
  if (exp == 0x7FFu) {
    softfloat_exceptionFlags |= softfloat_flag_invalid;
    return 0;
  }
  if (exp == 0 && mant == 0) return 0;
  if (exp < 1023u) {
    softfloat_exceptionFlags |= softfloat_flag_inexact;
    return 0;
  }
  const int32_t e_unb = static_cast<int32_t>(exp) - 1023;
  const uint64_t sig = (1ull << 52) | mant;
  uint32_t low32 = 0;
  bool out_of_range = false;
  bool has_frac = false;
  if (e_unb < 52) {
    const uint32_t rsh = static_cast<uint32_t>(52 - e_unb);
    const uint64_t mag = sig >> rsh;
    has_frac = (sig & ((1ull << rsh) - 1ull)) != 0;
    out_of_range = sign ? (mag > 0x80000000ull) : (mag > 0x7FFFFFFFull);
    low32 = static_cast<uint32_t>(mag);
  } else if (e_unb < 84) {
    out_of_range = true;
    low32 = static_cast<uint32_t>(sig) << static_cast<uint32_t>(e_unb - 52);
  } else {
    out_of_range = true;
    low32 = 0;
  }
  if (out_of_range) softfloat_exceptionFlags |= softfloat_flag_invalid;
  else if (has_frac) softfloat_exceptionFlags |= softfloat_flag_inexact;
  const uint32_t res32 = sign ? (0u - low32) : low32;
  return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(res32)));
}

struct Out { uint64_t res = 0; uint32_t flags = 0; bool bad = false; };

Out compute(uint32_t op5, uint32_t funct3, uint32_t f7rs2, uint64_t a64, uint64_t b64, uint64_t c64, uint64_t xi,
            uint32_t frm, uint32_t xlen) {
  // Berkeley softfloat uses global (non-thread-local) softfloat_roundingMode / softfloat_exceptionFlags;
  // serialize DPI calls so Verilator --threads N worker threads cannot race on rounding mode.
  static std::mutex g_sf_mtx;
  std::lock_guard<std::mutex> lk(g_sf_mtx);
  Out o;
  const uint32_t opcode = (op5 << 2) | 3u;
  const uint32_t rs1 = (f7rs2 >> 12) & 0x1Fu;
  const uint32_t funct7 = (f7rs2 >> 5) & 0x7Fu, rs2 = f7rs2 & 0x1Fu, fmt = funct7 & 3u, funct5 = funct7 >> 2;
  if (fmt > 2) { o.bad = true; return o; }
  const bool D = fmt == 1;
  const bool H = fmt == 2;
  auto set_rm = [&]() -> bool {
    const uint32_t rm = funct3 == 7 ? (frm & 7u) : funct3;
    switch (rm) {
    case 0: softfloat_roundingMode = softfloat_round_near_even; return true;
    case 1: softfloat_roundingMode = softfloat_round_minMag; return true;
    case 2: softfloat_roundingMode = softfloat_round_min; return true;
    case 3: softfloat_roundingMode = softfloat_round_max; return true;
    case 4: softfloat_roundingMode = softfloat_round_near_maxMag; return true;
    default: return false;
    }
  };
  softfloat_exceptionFlags = 0;
  const uint16_t a16 = unbox16(a64);
  const uint32_t a32 = unbox32(a64), b32 = unbox32(b64), c32 = unbox32(c64);
  auto done = [&]() { o.flags = softfloat_exceptionFlags & 0x1Fu; return o; };
  auto bad = [&]() { Out z; z.bad = true; return z; };
  auto wrfH = [&](uint16_t v) { o.res = nanbox16(v); };
  auto wrfS = [&](uint32_t v) { o.res = nanbox32(v); };
  auto wrfD = [&](uint64_t v) { o.res = v; };
  auto wrx = [&](uint64_t v) { o.res = xlen == 64 ? v : (v & 0xFFFFFFFFull); };

  if (op5 != 0x14) {   // fmadd / fmsub / fnmsub / fnmadd
    if (H || !set_rm()) return bad();
    const bool neg_a = (op5 == 0x12 || op5 == 0x13), neg_c = (op5 == 0x11 || op5 == 0x13);
    if (D) {
      uint64_t x = a64, z = c64;
      if (neg_a) x ^= S64;
      if (neg_c) z ^= S64;
      wrfD(f64_mulAdd(to_f64(x), to_f64(b64), to_f64(z)).v);
    } else {
      uint32_t x = a32, z = c32;
      if (neg_a) x ^= S32;
      if (neg_c) z ^= S32;
      wrfS(f32_mulAdd(to_f32(x), to_f32(b32), to_f32(z)).v);
    }
    (void)opcode;
    return done();
  }
  switch (funct5) {
  case 0x00: case 0x01: case 0x02: case 0x03:
    if (H || !set_rm()) return bad();
    if (D) {
      const float64_t x = to_f64(a64), y = to_f64(b64);
      wrfD((funct5 == 0 ? f64_add(x, y) : funct5 == 1 ? f64_sub(x, y) : funct5 == 2 ? f64_mul(x, y) : f64_div(x, y)).v);
    } else {
      const float32_t x = to_f32(a32), y = to_f32(b32);
      wrfS((funct5 == 0 ? f32_add(x, y) : funct5 == 1 ? f32_sub(x, y) : funct5 == 2 ? f32_mul(x, y) : f32_div(x, y)).v);
    }
    break;
  case 0x0B:
    if (H || rs2 != 0 || !set_rm()) return bad();
    if (D) wrfD(f64_sqrt(to_f64(a64)).v); else wrfS(f32_sqrt(to_f32(a32)).v);
    break;
  case 0x04:
    if (H || funct3 > 2) return bad();
    if (D) {
      const uint64_t sgn = funct3 == 0 ? (b64 & S64) : funct3 == 1 ? (~b64 & S64) : ((a64 ^ b64) & S64);
      wrfD((a64 & ~S64) | sgn);
    } else {
      const uint32_t sgn = funct3 == 0 ? (b32 & S32) : funct3 == 1 ? (~b32 & S32) : ((a32 ^ b32) & S32);
      wrfS((a32 & ~S32) | sgn);
    }
    break;
  case 0x05:
    if (H || funct3 > 3) return bad();
    if (D) wrfD(funct3 == 0 ? f64_min_riscv(a64, b64) : funct3 == 1 ? f64_max_riscv(a64, b64)
              : funct3 == 2 ? f64_minm_riscv(a64, b64) : f64_maxm_riscv(a64, b64));
    else wrfS(funct3 == 0 ? f32_min_riscv(a32, b32) : funct3 == 1 ? f32_max_riscv(a32, b32)
            : funct3 == 2 ? f32_minm_riscv(a32, b32) : f32_maxm_riscv(a32, b32));
    break;
  case 0x08:
    if (H) {
      if ((rs2 != 0 && rs2 != 1) || !set_rm()) return bad();
      wrfH((rs2 == 0 ? f32_to_f16(to_f32(a32)) : f64_to_f16(to_f64(a64))).v);
    } else if (D) {
      if (!set_rm()) return bad();
      if (rs2 == 0) wrfD(f32_to_f64(to_f32(a32)).v);
      else if (rs2 == 2) wrfD(f16_to_f64(to_f16(a16)).v);
      else if (rs2 == 4) wrfD(f64_roundToInt(to_f64(a64), softfloat_roundingMode, false).v);
      else if (rs2 == 5) wrfD(f64_roundToInt(to_f64(a64), softfloat_roundingMode, true).v);
      else return bad();
    } else {
      if (!set_rm()) return bad();
      if (rs2 == 1) wrfS(f64_to_f32(to_f64(a64)).v);
      else if (rs2 == 2) wrfS(f16_to_f32(to_f16(a16)).v);
      else if (rs2 == 4) wrfS(f32_roundToInt(to_f32(a32), softfloat_roundingMode, false).v);
      else if (rs2 == 5) wrfS(f32_roundToInt(to_f32(a32), softfloat_roundingMode, true).v);
      else return bad();
    }
    break;
  case 0x14: {
    if (H || (funct3 != 0 && funct3 != 1 && funct3 != 2 && funct3 != 4 && funct3 != 5)) return bad();
    bool r;
    if (D) {
      const float64_t x = to_f64(a64), y = to_f64(b64);
      r = funct3 == 2 ? f64_eq(x, y) : funct3 == 1 ? f64_lt(x, y) : funct3 == 0 ? f64_le(x, y)
        : funct3 == 5 ? f64_lt_quiet(x, y) : f64_le_quiet(x, y);
    } else {
      const float32_t x = to_f32(a32), y = to_f32(b32);
      r = funct3 == 2 ? f32_eq(x, y) : funct3 == 1 ? f32_lt(x, y) : funct3 == 0 ? f32_le(x, y)
        : funct3 == 5 ? f32_lt_quiet(x, y) : f32_le_quiet(x, y);
    }
    wrx(r ? 1 : 0);
    break;
  }
  case 0x18: {
    if (H) return bad();
    if (D && rs2 == 8) {
      if (funct3 != 1) return bad();
      wrx(f64_cvtmod_w_d_riscv(a64));
      break;
    }
    if (rs2 > (xlen == 64 ? 3u : 1u) || !set_rm()) return bad();
    const uint_fast8_t rm = softfloat_roundingMode;
    uint64_t r;
    if (D) {
      const float64_t x = to_f64(a64);
      r = rs2 == 0 ? static_cast<uint64_t>(static_cast<int64_t>(f64_to_i32(x, rm, true)))
        : rs2 == 1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(f64_to_ui32(x, rm, true))))
        : rs2 == 2 ? static_cast<uint64_t>(f64_to_i64(x, rm, true)) : static_cast<uint64_t>(f64_to_ui64(x, rm, true));
    } else {
      const float32_t x = to_f32(a32);
      r = rs2 == 0 ? static_cast<uint64_t>(static_cast<int64_t>(f32_to_i32(x, rm, true)))
        : rs2 == 1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(f32_to_ui32(x, rm, true))))
        : rs2 == 2 ? static_cast<uint64_t>(f32_to_i64(x, rm, true)) : static_cast<uint64_t>(f32_to_ui64(x, rm, true));
    }
    wrx(r);
    break;
  }
  case 0x1A: {
    if (H || rs2 > (xlen == 64 ? 3u : 1u) || !set_rm()) return bad();
    const uint64_t x = xlen == 64 ? xi : (xi & 0xFFFFFFFFull);
    if (D) {
      wrfD((rs2 == 0 ? i32_to_f64(static_cast<int32_t>(x)) : rs2 == 1 ? ui32_to_f64(static_cast<uint32_t>(x))
            : rs2 == 2 ? i64_to_f64(static_cast<int64_t>(x)) : ui64_to_f64(x)).v);
    } else {
      wrfS((rs2 == 0 ? i32_to_f32(static_cast<int32_t>(x)) : rs2 == 1 ? ui32_to_f32(static_cast<uint32_t>(x))
            : rs2 == 2 ? i64_to_f32(static_cast<int64_t>(x)) : ui64_to_f32(x)).v);
    }
    break;
  }
  case 0x1C:
    if (H) {
      if (rs2 != 0 || funct3 != 0) return bad();
      wrx(static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(a64))));
    } else {
      if (rs2 != 0 || funct3 > 1 || (xlen == 32 && D && funct3 == 0)) return bad();
      if (funct3 == 0) wrx(D ? a64 : static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a64))));
      else wrx(D ? fclass_generic<uint64_t, 11, 52>(a64) : fclass_generic<uint32_t, 8, 23>(a32));
    }
    break;
  case 0x1E:
    if (funct3 != 0) return bad();
    if (rs2 == 0) {
      if (xlen == 32 && D) return bad();
      if (H) wrfH(static_cast<uint16_t>(xi));
      else if (D) wrfD(xi);
      else wrfS(static_cast<uint32_t>(xi));
    } else if (rs2 == 1 && !H) {
      if (D) wrfD(kFliD[rs1]);
      else wrfS(kFliS[rs1]);
    } else {
      return bad();
    }
    break;
  default:
    return bad();
  }
  return done();
}
}  // namespace

extern "C" {
uint32_t fp_dpi_bad(uint32_t op5, uint32_t f3, uint32_t f7rs2, uint64_t a, uint64_t b, uint64_t c, uint64_t xi, uint32_t frm,
                    uint32_t xlen) {
  return compute(op5, f3, f7rs2, a, b, c, xi, frm, xlen).bad;
}
uint64_t fp_dpi_res(uint32_t op5, uint32_t f3, uint32_t f7rs2, uint64_t a, uint64_t b, uint64_t c, uint64_t xi, uint32_t frm,
                    uint32_t xlen) {
  return compute(op5, f3, f7rs2, a, b, c, xi, frm, xlen).res;
}
uint32_t fp_dpi_flags(uint32_t op5, uint32_t f3, uint32_t f7rs2, uint64_t a, uint64_t b, uint64_t c, uint64_t xi, uint32_t frm,
                      uint32_t xlen) {
  return compute(op5, f3, f7rs2, a, b, c, xi, frm, xlen).flags;
}
}
