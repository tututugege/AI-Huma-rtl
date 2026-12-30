#!/usr/bin/env bash
set -euo pipefail
if [[ -z "${VERILATOR:-}" ]]; then
  VERILATOR=verilator
  if ! command -v "$VERILATOR" >/dev/null 2>&1; then
    for tool_dir in \
      "${HOME:-}/rv64spec/verilator_src/bin" \
      "/workspace/miniforge3/envs/eda/bin"
    do
      if [[ -x "$tool_dir/verilator" ]]; then
        case ":${PATH:-}:" in
          *":$tool_dir:"*) ;;
          *) export PATH="${PATH:+$PATH:}$tool_dir" ;;
        esac
        break
      fi
    done
  fi
fi

if ! command -v "$VERILATOR" >/dev/null 2>&1; then
  printf 'Verilator executable not found: %s\n' "$VERILATOR" >&2
  exit 127
fi
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

MDIR="build/formal_fixes"
rm -rf "$MDIR"
mkdir -p "$MDIR"

"$VERILATOR" --binary --timing -j 4 -Wno-fatal \
  -Irtl/common -Irtl/backend/lsu -Irtl/backend/csr -Irtl/backend/tlb_mmu -Irtl/backend/idu \
  -Irtl/backend/exu_fu -Irtl/backend/rob -Irtl/backend/rob/pkg -Irtl/backend/ren \
  -Irtl/memsys/dcache -Irtl/memsys/axi_interconnect \
  rtl/common/ttg_cfg_pkg.sv \
  rtl/common/ttg_first_set.sv \
  rtl/common/ttg_onehot_mux.sv \
  rtl/common/ttg_onehot_to_idx.sv \
  rtl/common/ttg_popcount.sv \
  rtl/backend/lsu/lsu_pkg.sv \
  rtl/backend/lsu/lsu_lrsc.sv \
  rtl/backend/lsu/lsu_ldq_ent.sv \
  rtl/backend/lsu/lsu_stq_ent.sv \
  rtl/backend/csr/csr_pkg.sv \
  rtl/backend/csr/csr_irq.sv \
  rtl/backend/csr/csr_cause_sel.sv \
  rtl/backend/csr/csr_trap_class.sv \
  rtl/backend/csr/csr_trap_target.sv \
  rtl/backend/csr/csr_trap.sv \
  rtl/backend/csr/csr_read.sv \
  rtl/backend/csr/csr_wbuf.sv \
  rtl/backend/csr/csr_regfile.sv \
  rtl/backend/csr/csr.sv \
  rtl/backend/tlb_mmu/tlb_mmu_pkg.sv \
  rtl/backend/idu/idu_ctrl_decode.sv \
  rtl/backend/exu_fu/exu_fu_pkg.sv \
  rtl/backend/exu_fu/exu_fu_sc_ctl.sv \
  rtl/backend/exu_fu/bru.sv \
  rtl/backend/rob/pkg/rob_pkg.sv \
  rtl/backend/rob/rob_trap_ctrl.sv \
  rtl/backend/ren/ren_pkg.sv \
  rtl/backend/ren/ren_commit_filter.sv \
  rtl/memsys/dcache/dcache_pkg.sv \
  rtl/memsys/dcache/dcache_s1.sv \
  rtl/memsys/axi_interconnect/axi_ic_pkg.sv \
  rtl/memsys/axi_interconnect/axi_ic_haz.sv \
  rtl/memsys/axi_interconnect/axi_ic_stage.sv \
  rtl/memsys/axi_interconnect/axi_ic_rd.sv \
  rtl/memsys/axi_interconnect/axi_ic_wr.sv \
  rtl/memsys/axi_interconnect/axi_ic_ar.sv \
  rtl/memsys/axi_interconnect/axi_ic_aw.sv \
  rtl/memsys/axi_interconnect/axi_ic_resp.sv \
  rtl/memsys/axi_interconnect/axi_interconnect.sv \
  tests/formal_fixes/formal_fixes_tb.sv \
  --top-module formal_fixes_tb \
  -Mdir "$MDIR"

"$MDIR/Vformal_fixes_tb"
