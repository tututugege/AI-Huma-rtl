#!/usr/bin/env bash
# Master runner for Formal-Protocol-Pilot:
#   - On EDA node: runs SMT (Bitwuzla + Boolector), Direct-RTL SBY (yosys-slang + smtbmc), and Verilator RTL/SVA.
#   - On dev-host (no /nfs_global): runs Verilator RTL/SVA locally (JOBS=4) and prints EDA dispatch command.
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
if [ -d ${CLUSTER_TOOLS_DIR:-/opt/eda-tools}/oss-cad-suite/bin ]; then
  echo "=== [1/3] SMT-LIB2 Unbounded Inductive Proofs (Pilot 1 + Pilot 2) ==="
  bash "$DIR/smt/run_smt_suite.sh"
  echo "=== [2/3] Direct-RTL SymbiYosys Proofs & Fault Injections ==="
  bash "$DIR/sby/run_sby_suite.sh"
  echo "=== [3/3] Verilator RTL + Derived SVA Validation ==="
  bash "$DIR/rtl_val/run_verilator_val.sh"
else
  echo "=== Local dev-host: running Verilator RTL + Derived SVA Validation (JOBS=4) ==="
  JOBS=4 bash "$DIR/rtl_val/run_verilator_val.sh"
  echo "NOTE: For SMT (Bitwuzla/Boolector/Z3) and SBY (yosys-slang), run smt/run_smt_suite.sh and sby/run_sby_suite.sh on a locked EDA sim node."
fi
