#!/usr/bin/env bash
# Official riscv-tests (RV64: rv64mi/si/ui/um/ua/uf/ud/uc/uzba/uzbb/uzbc/uzbs) compliance gate.
# Delegates to scripts/act_gate.sh (3-way FM <-> Spike <-> RTL; set SPIKE=none to run RTL+FM only).
#   usage: scripts/riscv_tests_gate.sh <core_tb> <outdir>
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
exec bash "$ROOT/scripts/act_gate.sh" "$@"
