#!/usr/bin/env bash
set -euo pipefail
export PATH="$HOME/rv64spec/verilator_src/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

MDIR="build/formal_fixes"
rm -rf "$MDIR"
mkdir -p "$MDIR"

verilator --binary --timing -j 4 -Wno-fatal \
  -Irtl/common -Irtl/backend/lsu -Irtl/backend/csr -Irtl/backend/tlb_mmu -Irtl/backend/idu \
  rtl/common/ttg_cfg_pkg.sv \
  rtl/backend/lsu/lsu_pkg.sv \
  rtl/backend/lsu/lsu_lrsc.sv \
  rtl/backend/csr/csr_pkg.sv \
  rtl/backend/csr/csr_irq.sv \
  rtl/backend/csr/csr_cause_sel.sv \
  rtl/backend/csr/csr_trap_class.sv \
  rtl/backend/csr/csr_trap_target.sv \
  rtl/backend/csr/csr_trap.sv \
  rtl/backend/csr/csr_read.sv \
  rtl/backend/csr/csr_wbuf.sv \
  rtl/backend/csr/csr_regfile.sv \
  rtl/backend/tlb_mmu/tlb_mmu_pkg.sv \
  rtl/backend/idu/idu_ctrl_decode.sv \
  tests/formal_fixes/formal_fixes_tb.sv \
  --top-module formal_fixes_tb \
  -Mdir "$MDIR"

"$MDIR/Vformal_fixes_tb"
