#!/usr/bin/env bash
# lint_chip.sh [out.txt]: whole-chip Verilator -Wall lint with soc_top as the top (lint.sh lints module directories one by one).
#   Unused package constants are not reported here (scripts/lint_pkg.vlt): soc_top leaves out the chip-level peripherals that
#   use some soc_pkg / soc_axi_pkg constants; lint_soc.sh (top chip_top) judges them.
#   env CFG=<pkg.sv>: lint against another configuration package instead of rtl/common/ttg_cfg_pkg.sv (e.g. one written by
#   harness/tools/gen_cfg_pkg.py with -D overrides) without installing it; a DECLFILENAME warning about that file is expected.
#   Prints the warning count (0 = clean); full output in out.txt (default build/lint_chip.txt).
set -uo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-build/lint_chip.txt}; mkdir -p "$(dirname "$OUT")"
FILES=$(bash scripts/rtl_files.sh .) || { echo "ERROR: lint_chip: rtl_files.sh failed" >&2; exit 1; }
PK=$(printf '%s\n' "$FILES" | grep '_pkg\.sv$' | sed "s|^rtl/common/ttg_cfg_pkg.sv$|${CFG:-rtl/common/ttg_cfg_pkg.sv}|")
PR=$(find rtl/common -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)
ALL=$(printf '%s\n' "$FILES" | grep -v '_pkg\.sv$' | grep -v '^rtl/common/')
[ -n "$PK" ] && [ -n "$ALL" ] || { echo "ERROR: lint_chip: empty file list from rtl_files.sh" >&2; exit 1; }
rc=0
verilator --lint-only -Wall ${VLINT_EXTRA:-} --top-module soc_top -Irtl/common scripts/lint_pkg.vlt $PK $PR $ALL > "$OUT" 2>&1 || rc=$?
if [ -n "${CFG:-}" ]; then
  n=$(grep -E '^%(Warning|Error)' "$OUT" | grep -v 'DECLFILENAME' | grep -vc 'Exiting due' || true)
  decl_n=$(grep -cE '^%(Warning|Error)-DECLFILENAME' "$OUT" || true)
  if [ "$rc" -eq 1 ] && [ "$n" = 0 ] && [ "$decl_n" -gt 0 ]; then
    rc=0
  fi
else
  n=$(grep -E '^%(Warning|Error)' "$OUT" | grep -vc 'Exiting due' || true)
fi
echo "lint_chip: $n warnings/errors (rc=$rc, $OUT)"
[ "$rc" -eq 0 ] && [ "$n" = 0 ]
