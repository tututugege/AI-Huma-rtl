#!/usr/bin/env bash
# Wave 10 Hidden-Wall Group B (H3 + H4a + H4b) equivalence + fault-injection runner.
# Runs tb_l2_pfq_eq (100k cyc x 3 configs) & tb_l2_cache_h_eq (50k cyc) in both sim & -DSYNTHESIS,
# plus 3 fault-injection checks (isolated copies only; never mutates repo RTL).
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
RTL_ROOT=$(cd "$DIR/../.." && pwd)
OUT="${OUT:-$RTL_ROOT/build/w10_h_l2_eq}"
NCYC_PFQ="${NCYC_PFQ:-100000}"
NCYC_L2="${NCYC_L2:-50000}"
JOBS="${JOBS:-8}"

rm -rf "$OUT" && mkdir -p "$OUT/fi_src"

VCOMMON=(
  --binary --sv --timing --assert --x-initial unique
  -j "$JOBS"
  -Wno-DECLFILENAME -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM
  -I"$RTL_ROOT/rtl/common"
)

PFQ_SRCS=(
  "$RTL_ROOT/rtl/common/ttg_onehot_mux.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_pfq.sv"
  "$DIR/ref_l2_pfq.sv"
  "$DIR/tb_l2_pfq_eq.sv"
)

L2_SRCS=(
  "$RTL_ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$RTL_ROOT/rtl/common/ttg_util_pkg.sv"
  "$RTL_ROOT/rtl/common/sram/ttg_sram_pkg.sv"
  "$RTL_ROOT/rtl/common/sram/ttg_sram_1rw.sv"
  "$RTL_ROOT/rtl/common/ttg_first_set.sv"
  "$RTL_ROOT/rtl/common/ttg_onehot_to_idx.sv"
  "$RTL_ROOT/rtl/common/ttg_onehot_mux.sv"
  "$RTL_ROOT/rtl/common/ttg_popcount.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_pkg.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_pfq.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_bop.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_bingo_agt.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_bingo_pht.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_bingo.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_bank.sv"
  "$RTL_ROOT/rtl/memsys/l2_cache/l2_cache.sv"
  "$DIR/ref_l2_cache.sv"
  "$DIR/tb_l2_cache_h_eq.sv"
)

echo "=== 1) tb_l2_pfq_eq (sim & -DSYNTHESIS, NCYC=$NCYC_PFQ) ==="
verilator "${VCOMMON[@]}" --top-module tb_l2_pfq_eq -GNCYC="$NCYC_PFQ" \
  --Mdir "$OUT/pfq_sim" -o sim "${PFQ_SRCS[@]}" > "$OUT/pfq_sim.build.log" 2>&1
"$OUT/pfq_sim/sim"

verilator "${VCOMMON[@]}" -DSYNTHESIS --top-module tb_l2_pfq_eq -GNCYC="$NCYC_PFQ" \
  --Mdir "$OUT/pfq_syn" -o sim "${PFQ_SRCS[@]}" > "$OUT/pfq_syn.build.log" 2>&1
"$OUT/pfq_syn/sim"

echo "=== 2) tb_l2_cache_h_eq (sim & -DSYNTHESIS, NCYC=$NCYC_L2) ==="
verilator "${VCOMMON[@]}" --top-module tb_l2_cache_h_eq -GNCYC="$NCYC_L2" \
  --Mdir "$OUT/l2_sim" -o sim "${L2_SRCS[@]}" > "$OUT/l2_sim.build.log" 2>&1
"$OUT/l2_sim/sim"

verilator "${VCOMMON[@]}" -DSYNTHESIS --top-module tb_l2_cache_h_eq -GNCYC="$NCYC_L2" \
  --Mdir "$OUT/l2_syn" -o sim "${L2_SRCS[@]}" > "$OUT/l2_syn.build.log" 2>&1
"$OUT/l2_syn/sim"

echo "=== 3) Fault-Injection Checks (must FAIL!) ==="
# FI-1: Drop ~head_oh_q mask in l2_pfq dup_pop
python3 -c '
p = "'"$RTL_ROOT"'/rtl/memsys/l2_cache/l2_pfq.sv"
s = open(p).read()
old = "dup_pop[c]    = |(eq_raw & ~head_oh_q);"
new = "dup_pop[c]    = |eq_raw;"
assert old in s
open("'"$OUT"'/fi_src/l2_pfq_fi1.sv", "w").write(s.replace(old, new, 1))
'
verilator "${VCOMMON[@]}" --top-module tb_l2_pfq_eq -GNCYC=5000 \
  --Mdir "$OUT/fi1" -o sim \
  "$RTL_ROOT/rtl/common/ttg_onehot_mux.sv" "$OUT/fi_src/l2_pfq_fi1.sv" \
  "$DIR/ref_l2_pfq.sv" "$DIR/tb_l2_pfq_eq.sv" > "$OUT/fi1.build.log" 2>&1
if "$OUT/fi1/sim" > "$OUT/fi1.run.log" 2>&1; then
  echo "ERROR: FI-1 (l2_pfq dup_pop) escaped!" >&2; exit 1
fi
echo "  [CAUGHT] FI-1 (l2_pfq drop ~head_oh_q): $(grep -m1 'MISMATCH\|Assertion' "$OUT/fi1.run.log" || true)"

# FI-2: Corrupt head_val_d0 on full drop-oldest in l2_pfq
python3 -c '
p = "'"$RTL_ROOT"'/rtl/memsys/l2_cache/l2_pfq.sv"
s = open(p).read()
old = "(q_push_no_pop && is_full) ? head_p1_val   : head_val_q;"
new = "(q_push_no_pop && is_full) ? head_val_q    : head_val_q;"
assert old in s
open("'"$OUT"'/fi_src/l2_pfq_fi2.sv", "w").write(s.replace(old, new, 1))
'
verilator "${VCOMMON[@]}" --top-module tb_l2_pfq_eq -GNCYC=5000 \
  --Mdir "$OUT/fi2" -o sim \
  "$RTL_ROOT/rtl/common/ttg_onehot_mux.sv" "$OUT/fi_src/l2_pfq_fi2.sv" \
  "$DIR/ref_l2_pfq.sv" "$DIR/tb_l2_pfq_eq.sv" > "$OUT/fi2.build.log" 2>&1
if "$OUT/fi2/sim" > "$OUT/fi2.run.log" 2>&1; then
  echo "ERROR: FI-2 (l2_pfq head_val_d0) escaped!" >&2; exit 1
fi
echo "  [CAUGHT] FI-2 (l2_pfq drop-oldest head_val_q): $(grep -m1 'MISMATCH\|Assertion' "$OUT/fi2.run.log" || true)"

# FI-3: Corrupt Step 6.2 parallel prefix in l2_cache.sv (drop free_ge1 on k=1)
python3 -c '
p = "'"$RTL_ROOT"'/rtl/memsys/l2_cache/l2_cache.sv"
s = open(p).read()
old = "bk_rd_push_v[b][1] = w1 && (w0 ? free_ge2 : free_ge1);"
new = "bk_rd_push_v[b][1] = w1 && free_ge2;"
assert old in s
open("'"$OUT"'/fi_src/l2_cache_fi3.sv", "w").write(s.replace(old, new, 1))
'
L2_FI3_SRCS=("${L2_SRCS[@]}")
for idx in "${!L2_FI3_SRCS[@]}"; do
  if [ "${L2_FI3_SRCS[$idx]}" = "$RTL_ROOT/rtl/memsys/l2_cache/l2_cache.sv" ]; then
    L2_FI3_SRCS[$idx]="$OUT/fi_src/l2_cache_fi3.sv"
  fi
done
verilator "${VCOMMON[@]}" --top-module tb_l2_cache_h_eq -GNCYC=5000 \
  --Mdir "$OUT/fi3" -o sim "${L2_FI3_SRCS[@]}" > "$OUT/fi3.build.log" 2>&1
if "$OUT/fi3/sim" > "$OUT/fi3.run.log" 2>&1; then
  echo "ERROR: FI-3 (l2_cache Step 6.2 prefix) escaped!" >&2; exit 1
fi
echo "  [CAUGHT] FI-3 (l2_cache Step 6.2 prefix): $(grep -m1 'MISMATCH\|Assertion' "$OUT/fi3.run.log" || true)"

echo "=== ALL w10_h_l2_eq + 3/3 FI PASSED ==="
