#!/usr/bin/env bash
# Build (or reuse) RVFI=1 core_tb and run standard 8-wide RVFI retire-stream protocol checks
# across smoke + directed programs (RVC, privilege traps, async IRQs, Sv39, atomics, FP).
#   usage: tests/rvfi_smoke/run.sh [core_tb_rvfi] [outdir]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
. "$ROOT/scripts/env.sh"

TB=${1:-}
OUT=${2:-$ROOT/build/rvfi_smoke}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

if [ -z "$TB" ]; then
  RVFI=1 SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 CORE_OUT="$OUT/build_rvfi" bash "$ROOT/tb/core/build.sh"
  TB="$OUT/build_rvfi/obj/core_tb"
fi
[ -x "$TB" ] || { echo "ERROR: core_tb not found at $TB"; exit 1; }

# Programs covering integer, RVC cross-page, priv traps, CSR bursts, async IRQs, Sv39, atomics, FP, and V-5 corners
PROGS=(
  "add:$TTG_PROGS/tests/add/add.bin:50000"
  "rvc_cross_page:$ROOT/programs/directed/rvc_cross_page.bin:50000"
  "sv39_priv_itlb:$ROOT/programs/directed/sv39_priv_itlb.bin:50000"
  "priv_csr_trap:$ROOT/programs/directed/priv_csr_trap.bin:100000"
  "priv_d09_wbuf_race:$ROOT/programs/directed/priv_d09_wbuf_race.bin:100000"
  "priv_irq_platform:$ROOT/programs/directed/priv_irq_platform.bin:50000"
  "irq_flush_race:$ROOT/programs/directed/irq_flush_race.bin:50000"
  "sv39_edge:$ROOT/programs/directed/sv39_edge.bin:100000"
  "lsu_l2_wbp_pf:$ROOT/programs/directed/lsu_l2_wbp_pf.bin:100000"
  "dcache_fwd_ld:$ROOT/programs/directed/dcache_fwd_ld.bin:100000"
  "atomic-boundary:$TTG_PROGS/tests/atomic-boundary/atomic-boundary.bin:100000"
  "fd-basic:$TTG_PROGS/tests/fd-basic/fd-basic.bin:100000"
  "dhrystone:$TTG_BIG/dhrystone.bin:300000"
)

PASS_N=0
FAIL_N=0
TOT_INST=0
TOT_TRAP=0
TOT_INTR=0
TOT_MEM=0

for item in "${PROGS[@]}"; do
  IFS=':' read -r name bin maxc <<< "$item"
  if [ ! -f "$bin" ]; then
    echo "SKIP $name (missing $bin)"; continue
  fi
  log="$OUT/$name.log"
  rc=0
  SOC_TB_FM=1 SOC_TB_FM_STRICT=1 SOC_TB_RVFI=1 "$TB" "$bin" "$maxc" > "$log" 2>&1 || rc=$?
  rvfi_line=$(grep -a '^\[RVFI\]' "$log" | tail -1 || true)
  fm_err=$(grep -acE '^\[FM\].*(rtl=|rejects|\*\* MISMATCH)' "$log" || true)
  sva_err=$(grep -acE '%Error|Assertion failed|\[SVA_' "$log" || true)
  if [ "$rc" = 0 ] && [ "$fm_err" = 0 ] && [ "$sva_err" = 0 ] && echo "$rvfi_line" | grep -q "0 protocol errors"; then
    echo "PASS $name: $rvfi_line"
    PASS_N=$((PASS_N + 1))
    read -r ni nt nir nm < <(echo "$rvfi_line" | sed -n 's/^\[RVFI\] \([0-9]*\) instructions checked (\([0-9]*\) traps, \([0-9]*\) intrs, \([0-9]*\) mem ops.*/\1 \2 \3 \4/p')
    TOT_INST=$((TOT_INST + ${ni:-0}))
    TOT_TRAP=$((TOT_TRAP + ${nt:-0}))
    TOT_INTR=$((TOT_INTR + ${nir:-0}))
    TOT_MEM=$((TOT_MEM + ${nm:-0}))
  else
    echo "FAIL $name (rc=$rc fm_err=$fm_err sva_err=$sva_err): $rvfi_line"
    tail -n 20 "$log"
    FAIL_N=$((FAIL_N + 1))
  fi
done

echo "== RVFI SMOKE SUMMARY: PASS=$PASS_N FAIL=$FAIL_N | checked=$TOT_INST traps=$TOT_TRAP intrs=$TOT_INTR mem_ops=$TOT_MEM =="
[ "$FAIL_N" = 0 ] && [ "$PASS_N" -gt 0 ]
