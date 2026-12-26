#!/usr/bin/env python3
"""Cross-repo CSR single-source consistency checker (function-model / trace-model / rtl).

Parses CSR write masks, read masks, reset values, and read-only properties across:
  - function-model: include/xlen.h, exec.cpp
  - trace-model:    Csr.cpp
  - rtl:            rtl/backend/csr/csr_pkg.sv

Exits 0 iff all 3 repositories agree on every checked CSR property.
"""

import argparse
import os
import re
import sys
from pathlib import Path

MASK64 = (1 << 64) - 1


def parse_int(tok: str) -> int:
    s = tok.strip().replace("_", "")
    s = re.sub(r"(?i)(ull|ul|ll|u)$", "", s)
    m = re.match(r"^(?:\d+)'([hbd])([0-9a-fA-F]+)$", s)
    if m:
        base = {"h": 16, "b": 2, "d": 10}[m.group(1).lower()]
        return int(m.group(2), base)
    return int(s, 0)


def extract_one(text: str, pattern: str, label: str) -> str:
    m = re.search(pattern, text, re.MULTILINE | re.DOTALL)
    if not m:
        raise ValueError(f"failed to parse {label}")
    return m.group(1).strip()


def parse_fm(fm_dir: Path) -> dict:
    xlen_h = (fm_dir / "include/xlen.h").read_text()
    exec_cpp = (fm_dir / "exec.cpp").read_text()
    out = {}
    out["MSTATUS_WMASK"] = parse_int(extract_one(xlen_h, r"kMstatusWmask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kMstatusWmask"))
    out["SSTATUS_WMASK"] = parse_int(extract_one(xlen_h, r"kSstatusWmask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kSstatusWmask"))
    out["SSTATUS_RMASK"] = parse_int(extract_one(xlen_h, r"kSstatusMask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kSstatusMask")) & ~(1 << 63)
    out["MSTATUS_RESET"] = parse_int(extract_one(xlen_h, r"kMstatusReset\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kMstatusReset"))
    out["MIE_WMASK"] = parse_int(extract_one(exec_cpp, r"kMieBits\s*=\s*([0-9a-fA-Fx]+u?)", "FM kMieBits"))
    out["MIDELEG_WMASK"] = parse_int(extract_one(exec_cpp, r"kSBits\s*=\s*([0-9a-fA-Fx]+u?)", "FM kSBits"))
    out["MIP_WMASK"] = parse_int(extract_one(exec_cpp, r"kMipWriteMask\s*=\s*([0-9a-fA-Fx]+u?)", "FM kMipWriteMask"))
    out["SIP_WMASK"] = 0x2002 if re.search(r"kSipWriteMask\s*=\s*static_cast<uint32_t>\(MIP_SSIP\s*\|\s*MIP_LCOFIP\)", exec_cpp) else -1
    out["MEDELEG_WMASK"] = parse_int(extract_one(exec_cpp, r"kMedelegMask\s*=\s*([0-9a-fA-Fx]+u?l*)", "FM kMedelegMask"))
    out["MENVCFG_WMASK"] = parse_int(extract_one(xlen_h, r"kMenvcfgWmask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kMenvcfgWmask"))
    out["SENVCFG_WMASK"] = parse_int(extract_one(xlen_h, r"kSenvcfgWmask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kSenvcfgWmask"))
    out["MCOUNTEREN_WMASK"] = parse_int(extract_one(xlen_h, r"kCounterenWmask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kCounterenWmask"))
    out["SCOUNTEREN_WMASK"] = out["MCOUNTEREN_WMASK"]
    out["MCOUNTINHIBIT_WMASK"] = parse_int(extract_one(xlen_h, r"kMcountinhibitWmask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kMcountinhibitWmask"))
    out["HPM_NUM"] = parse_int(extract_one(xlen_h, r"kHpmNum\s*=\s*(\d+)\s*;", "FM kHpmNum"))
    out["MHPMEVENT_WMASK"] = parse_int(extract_one(xlen_h, r"kMhpmeventWmask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "FM kMhpmeventWmask"))
    out["SCOUNTOVF_RO"] = bool(re.search(r"\(\(csr_addr\s*>>\s*10\)\s*&\s*3u?\)\s*==\s*3u?", exec_cpp)) and bool(re.search(r"csr_addr\s*==\s*number_scountovf", exec_cpp))
    out["STIMECMP_RW"] = bool(re.search(r"csr_addr\s*==\s*number_stimecmp", exec_cpp))
    out["MCYCLE_RW"] = bool(re.search(r"csr_addr\s*==\s*number_mcycle", exec_cpp))
    out["MINSTRET_RW"] = bool(re.search(r"csr_addr\s*==\s*number_minstret", exec_cpp))
    out["MISA_RO"] = bool(re.search(r"csr_idx\s*==\s*csr_misa\s*\)\s*\{[^}]*read-only", exec_cpp, re.IGNORECASE))
    out["MHARTID_RO"] = bool(re.search(r"\(\(csr_addr\s*>>\s*10\)\s*&\s*3u?\)\s*==\s*3u?", exec_cpp))
    for name in ("mvendorid", "marchid", "mimpid", "mconfigptr", "cycle", "time", "instret"):
        out[f"{name.upper()}_RO"] = out["MHARTID_RO"] and bool(re.search(rf"csr_addr\s*!=\s*number_{name}\b", exec_cpp))
    out["EPC_RVC1_WMASK"] = MASK64 ^ 1 if re.search(r"csr_idx\s*==\s*csr_mepc\s*\|\|\s*csr_idx\s*==\s*csr_sepc\)\s*\{[^}]*~\(RVC\s*\?\s*xlen_t\(1\)\s*:\s*xlen_t\(3\)\)", exec_cpp) else -1
    out["TVEC_WMASK"] = MASK64 ^ 2 if re.search(r"csr_idx\s*==\s*csr_mtvec\s*\|\|\s*csr_idx\s*==\s*csr_stvec\)\s*\{[^}]*&\s*~xlen_t\(2\)", exec_cpp) else -1
    out["MISA_RESET_C1"] = (2 << 62) | (parse_int(extract_one(exec_cpp, r"state\.csr\[csr_misa\]\s*=\s*\(xlen_t\(2\)\s*<<\s*62\)\s*\|\s*\(([0-9a-fA-Fx]+)", "FM misa")) | 4)
    return out


def parse_tm(tm_dir: Path) -> dict:
    csr_cpp = (tm_dir / "Csr.cpp").read_text()
    rob_cpp = (tm_dir / "back-end/Rob.cpp").read_text()
    out = {}
    out["MSTATUS_WMASK"] = parse_int(extract_one(csr_cpp, r"kMstatusWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "TM kMstatusWriteMask"))
    out["SSTATUS_WMASK"] = parse_int(extract_one(csr_cpp, r"kSstatusWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "TM kSstatusWriteMask"))
    out["SSTATUS_RMASK"] = parse_int(extract_one(csr_cpp, r"kSstatusMask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "TM kSstatusMask")) & ~(1 << 63)
    out["MSTATUS_RESET"] = parse_int(extract_one(csr_cpp, r"kMstatusReset\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "TM kMstatusReset"))
    out["MIE_WMASK"] = parse_int(extract_one(csr_cpp, r"kMieMask\s*=\s*([0-9a-fA-Fx]+u?)", "TM kMieMask"))
    out["MIDELEG_WMASK"] = parse_int(extract_one(csr_cpp, r"kDelegBits\s*=\s*([0-9a-fA-Fx]+u?)", "TM kDelegBits"))
    out["MIP_WMASK"] = parse_int(extract_one(csr_cpp, r"kMipWriteMask\s*=\s*([0-9a-fA-Fx]+u?)", "TM kMipWriteMask"))
    out["SIP_WMASK"] = parse_int(extract_one(csr_cpp, r"kSipWriteMask\s*=\s*([0-9a-fA-Fx]+u?)", "TM kSipWriteMask"))
    out["MEDELEG_WMASK"] = parse_int(extract_one(csr_cpp, r"kMedelegWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)", "TM kMedelegWriteMask"))
    out["MENVCFG_WMASK"] = parse_int(extract_one(csr_cpp, r"kMenvcfgWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)", "TM kMenvcfgWriteMask"))
    out["SENVCFG_WMASK"] = parse_int(extract_one(csr_cpp, r"kSenvcfgWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)", "TM kSenvcfgWriteMask"))
    out["MCOUNTEREN_WMASK"] = parse_int(extract_one(csr_cpp, r"kCounterenWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)", "TM kCounterenWriteMask"))
    out["SCOUNTEREN_WMASK"] = out["MCOUNTEREN_WMASK"]
    out["MCOUNTINHIBIT_WMASK"] = parse_int(extract_one(csr_cpp, r"kMcountinhibitWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)", "TM kMcountinhibitWriteMask"))
    cfg_h = (tm_dir / "include/config.h").read_text()
    out["HPM_NUM"] = parse_int(extract_one(cfg_h, r"constexpr\s+int\s+HPM_NUM\s*=\s*(\d+)\s*;", "TM HPM_NUM"))
    out["MHPMEVENT_WMASK"] = parse_int(extract_one(csr_cpp, r"kMhpmeventWriteMask\s*=\s*([0-9a-fA-Fx]+u?l*)\s*;", "TM kMhpmeventWriteMask"))
    inst_dec = (tm_dir / "bridge/InstDecode.cpp").read_text()
    csr_h = (tm_dir / "include/Csr.h").read_text()
    out["STIMECMP_RW"] = bool(re.search(r"case\s+number_stimecmp\s*:", inst_dec)) and bool(re.search(r"case\s+number_stimecmp\s*:", csr_h))
    out["MCYCLE_RW"] = bool(re.search(r"case\s+number_mcycle\s*:", inst_dec)) and bool(re.search(r"case\s+number_mcycle\s*:", csr_h))
    out["MINSTRET_RW"] = bool(re.search(r"case\s+number_minstret\s*:", inst_dec)) and bool(re.search(r"case\s+number_minstret\s*:", csr_h))
    out["MISA_RO"] = bool(re.search(r"csr_idx\s*==\s*number_mhartid\s*\|\|\s*csr_idx\s*==\s*number_misa\)\s*return;", csr_cpp))
    out["MHARTID_RO"] = out["MISA_RO"] and bool(re.search(r"\(\(csr_addr\s*>>\s*10\)\s*&\s*3u?\)\s*==\s*3u?", rob_cpp))
    out["SCOUNTOVF_RO"] = out["MHARTID_RO"] and bool(re.search(r"csr_idx\s*==\s*number_scountovf\b", csr_cpp)) and bool(re.search(r"case\s+number_scountovf\s*:", inst_dec))
    for name in ("mvendorid", "marchid", "mimpid", "mconfigptr", "cycle", "time", "instret"):
        out[f"{name.upper()}_RO"] = (
            out["MHARTID_RO"]
            and bool(re.search(rf"case\s+number_{name}\s*:", inst_dec))
            and bool(re.search(rf"csr_idx\s*==\s*number_{name}\b", csr_cpp))
        )
    out["EPC_RVC1_WMASK"] = MASK64 ^ 1 if re.search(r"csr_idx\s*==\s*number_mepc\s*\|\|\s*csr_idx\s*==\s*number_sepc\)\s*\{[^}]*~\(kRvc\s*\?\s*xlen_t\(1\)\s*:\s*xlen_t\(3\)\)", csr_cpp) else -1
    out["TVEC_WMASK"] = MASK64 ^ 2 if re.search(r"csr_idx\s*==\s*number_mtvec\s*\|\|\s*csr_idx\s*==\s*number_stvec\)\s*\{[^}]*&\s*~xlen_t\(2\)", csr_cpp) else -1
    out["MISA_RESET_C1"] = (2 << 62) | (parse_int(extract_one(csr_cpp, r"CSR_RegFile\[csr_misa\]\s*=\s*\(xlen_t\(2\)\s*<<\s*62\)\s*\|\s*\(([0-9a-fA-Fx]+)", "TM misa")) | 4)
    return out


def parse_rtl(rtl_dir: Path) -> dict:
    pkg = (rtl_dir / "rtl/backend/csr/csr_pkg.sv").read_text()
    out = {}
    out["MSTATUS_WMASK"] = parse_int(extract_one(pkg, r"MSTATUS_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MSTATUS_WMASK"))
    out["SSTATUS_WMASK"] = parse_int(extract_one(pkg, r"SSTATUS_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL SSTATUS_WMASK"))
    out["SSTATUS_RMASK"] = parse_int(extract_one(pkg, r"SSTATUS_MASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL SSTATUS_MASK"))
    out["MSTATUS_RESET"] = parse_int(extract_one(pkg, r"MSTATUS_RESET\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MSTATUS_RESET"))
    out["MIE_WMASK"] = parse_int(extract_one(pkg, r"MIE_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MIE_WMASK"))
    out["MIDELEG_WMASK"] = parse_int(extract_one(pkg, r"DELEG_MASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL DELEG_MASK"))
    out["MIP_WMASK"] = parse_int(extract_one(pkg, r"MIP_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MIP_WMASK"))
    out["SIP_WMASK"] = parse_int(extract_one(pkg, r"SIP_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL SIP_WMASK"))
    out["MEDELEG_WMASK"] = parse_int(extract_one(pkg, r"MEDELEG_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MEDELEG_WMASK"))
    out["MENVCFG_WMASK"] = parse_int(extract_one(pkg, r"MENVCFG_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MENVCFG_WMASK"))
    out["SENVCFG_WMASK"] = parse_int(extract_one(pkg, r"SENVCFG_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL SENVCFG_WMASK"))
    out["MCOUNTEREN_WMASK"] = parse_int(extract_one(pkg, r"COUNTEREN_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL COUNTEREN_WMASK"))
    out["SCOUNTEREN_WMASK"] = out["MCOUNTEREN_WMASK"]
    out["MCOUNTINHIBIT_WMASK"] = parse_int(extract_one(pkg, r"MCOUNTINHIBIT_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MCOUNTINHIBIT_WMASK"))
    cfg_sv = (rtl_dir / "rtl/common/ttg_cfg_pkg.sv").read_text()
    hpm_sv = (rtl_dir / "rtl/backend/csr/csr_hpm.sv").read_text()
    rob_pkg_sv = (rtl_dir / "rtl/backend/rob/pkg/rob_pkg.sv").read_text()
    out["HPM_NUM"] = parse_int(extract_one(cfg_sv, r"localparam\s+int\s+HPM_NUM\s*=\s*(\d+)\s*;", "RTL HPM_NUM"))
    out["MHPMEVENT_WMASK"] = parse_int(extract_one(pkg, r"MHPMEVENT_WMASK\s*=\s*XLEN_BITS'\(([^)]+)\)", "RTL MHPMEVENT_WMASK"))
    out["SCOUNTOVF_RO"] = bool(re.search(r"CSR_SCOUNTOVF", hpm_sv)) and bool(re.search(r"12'hda0", pkg, re.IGNORECASE)) and bool(re.search(r"inst_word\[31:30\]\s*==\s*2'b11", rob_pkg_sv))

    addrs = [t.strip() for t in extract_one(pkg, r"ENT_ADDR\s*\[NENT\]\s*=\s*'\{([^}]+)\}", "RTL ENT_ADDR").split(",")]
    wmasks = [t.strip() for t in extract_one(pkg, r"ENT_WMASK\s*\[NENT\]\s*=\s*'\{([^}]+)\}", "RTL ENT_WMASK").split(",")]
    addr_to_wm = dict(zip(addrs, wmasks))
    out["STIMECMP_RW"] = addr_to_wm.get("12'h14d") == "ALL_ONES"
    out["MCYCLE_RW"] = addr_to_wm.get("12'hb00") == "ALL_ONES"
    out["MINSTRET_RW"] = addr_to_wm.get("12'hb02") == "ALL_ONES"
    out["MISA_RO"] = addr_to_wm.get("12'h301") == "ZERO_MASK"
    out["MHARTID_RO"] = addr_to_wm.get("12'hf14") == "ZERO_MASK"
    rmasks = [t.strip() for t in extract_one(pkg, r"ENT_RMASK\s*\[NENT\]\s*=\s*'\{([^}]+)\}", "RTL ENT_RMASK").split(",")]
    addr_to_rm = dict(zip(addrs, rmasks))
    for name, addr in (("MVENDORID", "12'hf11"), ("MARCHID", "12'hf12"), ("MIMPID", "12'hf13"), ("MCONFIGPTR", "12'hf15")):
        out[f"{name}_RO"] = addr_to_wm.get(addr) == "ZERO_MASK" and addr_to_rm.get(addr) == "ZERO_MASK"
    for name, addr in (("CYCLE", "12'hc00"), ("TIME", "12'hc01"), ("INSTRET", "12'hc02")):
        out[f"{name}_RO"] = addr_to_wm.get(addr) == "ZERO_MASK" and addr_to_rm.get(addr) == "ALL_ONES"
    epc_ok = (addr_to_wm.get("12'h341") == "EPC_WMASK" and addr_to_wm.get("12'h141") == "EPC_WMASK"
              and bool(re.search(r"EPC_WMASK\s*=\s*\(RVC_ENABLE\s*!=\s*0\)\s*\?\s*~XLEN_BITS'\(1\)\s*:\s*~XLEN_BITS'\(3\)", pkg)))
    out["EPC_RVC1_WMASK"] = MASK64 ^ 1 if epc_ok else -1
    tvec_ok = (addr_to_wm.get("12'h305") == "TVEC_WMASK" and addr_to_wm.get("12'h105") == "TVEC_WMASK"
               and bool(re.search(r"TVEC_WMASK\s*=\s*~XLEN_BITS'\(2\)", pkg)))
    out["TVEC_WMASK"] = MASK64 ^ 2 if tvec_ok else -1
    misa_base = parse_int(extract_one(pkg, r"MISA_RESET\s*=\s*XLEN_BITS'\((64'h[0-9a-fA-F]+)", "RTL MISA_RESET"))
    out["MISA_RESET_C1"] = misa_base | 0x28 | 0x4
    return out


def fmt(v) -> str:
    return hex(v) if isinstance(v, int) and not isinstance(v, bool) else str(v)


def main() -> int:
    rtl_default = Path(__file__).resolve().parent.parent
    ws_root = rtl_default.parent
    ap = argparse.ArgumentParser(description="Verify CSR mask/RO consistency across FM, TM, and RTL.")
    ap.add_argument("--fm-dir", type=Path, default=Path(os.environ.get("FM_DIR", ws_root / "function-model")))
    ap.add_argument("--tm-dir", type=Path, default=Path(os.environ.get("TM_DIR", ws_root / "trace-model")))
    ap.add_argument("--rtl-dir", type=Path, default=rtl_default)
    args = ap.parse_args()

    fm = parse_fm(args.fm_dir)
    tm = parse_tm(args.tm_dir)
    rtl = parse_rtl(args.rtl_dir)

    errors = 0
    for key in sorted(rtl.keys()):
        fv, tv, rv = fm[key], tm[key], rtl[key]
        ok = (fv == tv == rv) and (fv != -1) and (fv is not False)
        status = "OK  " if ok else "FAIL"
        print(f"[{status}] {key:16s}  FM={fmt(fv):20s}  TM={fmt(tv):20s}  RTL={fmt(rv)}")
        if not ok:
            errors += 1

    if errors:
        print(f"\nCSR consistency check FAILED ({errors} mismatch(es))", file=sys.stderr)
        return 1
    print(f"\nCSR consistency check PASSED ({len(rtl)}/{len(rtl)} properties aligned across FM/TM/RTL)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
