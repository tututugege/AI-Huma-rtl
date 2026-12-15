#!/usr/bin/env bash
# lint_soc.sh [out.txt]: whole-chip Verilator -Wall lint with chip_top as the top (both normal and -DSYNTHESIS).
set -uo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-build/lint_soc.txt}; mkdir -p "$(dirname "$OUT")"
OUT_SYN="${OUT%.txt}_synth.txt"
PK=$(bash scripts/rtl_files.sh . | grep '_pkg\.sv$' | sed "s|^rtl/common/ttg_cfg_pkg.sv$|${CFG:-rtl/common/ttg_cfg_pkg.sv}|")
PR=$(find rtl/common -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)
ALL=$(bash scripts/rtl_files.sh . | grep -v '_pkg\.sv$' | grep -v '^rtl/common/')
verilator --lint-only -Wall ${VLINT_EXTRA:-} --top-module chip_top -Irtl/common $PK $PR $ALL > "$OUT" 2>&1 &
p1=$!
verilator --lint-only -Wall -DSYNTHESIS ${VLINT_EXTRA:-} --top-module chip_top -Irtl/common $PK $PR $ALL > "$OUT_SYN" 2>&1 &
p2=$!
wait $p1; wait $p2
n1=$(grep -E '^%(Warning|Error)' "$OUT" | grep -v DECLFILENAME | grep -vc 'Exiting due')
n2=$(grep -E '^%(Warning|Error)' "$OUT_SYN" | grep -v DECLFILENAME | grep -vc 'Exiting due')
echo "lint_soc: normal=$n1 ($OUT), -DSYNTHESIS=$n2 ($OUT_SYN)"
[ "$n1" = 0 ] && [ "$n2" = 0 ]
