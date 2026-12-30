#!/usr/bin/env bash
# lint_soc.sh [out.txt]: whole-chip Verilator -Wall lint with chip_top as the top (both normal and -DSYNTHESIS).
set -uo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-build/lint_soc.txt}; mkdir -p "$(dirname "$OUT")"
OUT_SYN="${OUT%.txt}_synth.txt"
FILES=$(bash scripts/rtl_files.sh .) || { echo "ERROR: lint_soc: rtl_files.sh failed" >&2; exit 1; }
PK=$(printf '%s\n' "$FILES" | grep '_pkg\.sv$' | sed "s|^rtl/common/ttg_cfg_pkg.sv$|${CFG:-rtl/common/ttg_cfg_pkg.sv}|")
PR=$(find rtl/common -name 'ttg_*.sv' ! -name '*_pkg.sv' | sort)
ALL=$(printf '%s\n' "$FILES" | grep -v '_pkg\.sv$' | grep -v '^rtl/common/')
[ -n "$PK" ] && [ -n "$ALL" ] || { echo "ERROR: lint_soc: empty file list from rtl_files.sh" >&2; exit 1; }
verilator --lint-only -Wall ${VLINT_EXTRA:-} --top-module chip_top -Irtl/common $PK $PR $ALL > "$OUT" 2>&1 &
p1=$!
verilator --lint-only -Wall -DSYNTHESIS ${VLINT_EXTRA:-} --top-module chip_top -Irtl/common $PK $PR $ALL > "$OUT_SYN" 2>&1 &
p2=$!
rc1=0; wait "$p1" || rc1=$?
rc2=0; wait "$p2" || rc2=$?
if [ -n "${CFG:-}" ]; then
  n1=$(grep -E '^%(Warning|Error)' "$OUT" | grep -v 'DECLFILENAME' | grep -vc 'Exiting due' || true)
  d1=$(grep -cE '^%(Warning|Error)-DECLFILENAME' "$OUT" || true)
  if [ "$rc1" -eq 1 ] && [ "$n1" = 0 ] && [ "$d1" -gt 0 ]; then rc1=0; fi
  n2=$(grep -E '^%(Warning|Error)' "$OUT_SYN" | grep -v 'DECLFILENAME' | grep -vc 'Exiting due' || true)
  d2=$(grep -cE '^%(Warning|Error)-DECLFILENAME' "$OUT_SYN" || true)
  if [ "$rc2" -eq 1 ] && [ "$n2" = 0 ] && [ "$d2" -gt 0 ]; then rc2=0; fi
else
  n1=$(grep -E '^%(Warning|Error)' "$OUT" | grep -vc 'Exiting due' || true)
  n2=$(grep -E '^%(Warning|Error)' "$OUT_SYN" | grep -vc 'Exiting due' || true)
fi
echo "lint_soc: normal=$n1 (rc=$rc1, $OUT), -DSYNTHESIS=$n2 (rc=$rc2, $OUT_SYN)"
[ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$n1" = 0 ] && [ "$n2" = 0 ]
