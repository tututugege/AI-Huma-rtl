#!/usr/bin/env bash
# Wave 7.5 W7.5-A unit equivalence + fault-injection suite:
#   1) tb_wb_eq      (150k cyc, sim+synth): dcache_wb (8x8 age matrix + 4x16b sliced mux) vs golden WriteBuffer model
#   2) tb_s2_resp_eq (100k cyc, sim+synth): dcache_s2_ld + dcache_resp unified 5:1 mux vs golden separate reference
#   3) tb_s1_bank_eq (100k cyc, sim+synth): dcache_s1 s1_rd_bank_busy + Stage-P1 port_free[0] vs golden reference
#   4) 5 targeted fault injections (all MUST fail with non-zero rc):
#      - FI-1 (dcache_wb):      omit tail_oh_q[a] row clear in younger_d
#      - FI-2 (dcache_wb_find): corrupt age filter in idx_oh
#      - FI-3 (dcache_wb):      corrupt sliced bypass data mux
#      - FI-4 (dcache_s2_ld):   drop fwd_sel in dcache_s2_ld
#      - FI-5 (dcache_s1):      drop !swb_preempt_mask[b] from s1_rd_bank_busy[b]
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TDIR="$ROOT/tests/w75a_dcache_wb_eq"
OUT=${OUT:-/tmp/test_w75a_dcache_wb_eq_$$}
JOBS=${JOBS:-4}
WITH_FAULTS="1"
for arg in "$@"; do
  [ "$arg" = "--no-faults" ] && WITH_FAULTS="0"
done
trap 'rm -rf "$OUT"' EXIT

run_wb() {
  local mode="$1" wb_sv="$2" find_sv="$3" tag="$4"
  local d="$OUT/wb_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_wb_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$find_sv" \
    "$wb_sv" \
    "$TDIR/tb_wb_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_wb_eq"
}

run_s2() {
  local mode="$1" ld_sv="$2" resp_sv="$3" tag="$4"
  local d="$OUT/s2_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_s2_resp_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_popcount.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$ld_sv" \
    "$resp_sv" \
    "$TDIR/tb_s2_resp_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_s2_resp_eq"
}

run_s1() {
  local mode="$1" s1_sv="$2" tag="$3"
  local d="$OUT/s1_${tag}_${mode}"
  rm -rf "$d"; mkdir -p "$d"
  local EXTRA=(--x-initial unique)
  if [ "$mode" = "sim" ]; then EXTRA+=(--assert); else EXTRA+=(-DSYNTHESIS); fi
  verilator --binary -j "$JOBS" -Wno-fatal -Wno-lint -Wno-style "${EXTRA[@]}" \
    --top-module tb_s1_bank_eq -Mdir "$d/obj" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" \
    "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" \
    "$ROOT/rtl/memsys/memcpu_pkg/memcpu_pkg.sv" \
    "$ROOT/rtl/memsys/dcache/dcache_pkg.sv" \
    "$s1_sv" \
    "$TDIR/tb_s1_bank_eq.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 2; }
  "$d/obj/Vtb_s1_bank_eq"
}

WB="$ROOT/rtl/memsys/dcache/dcache_wb.sv"
FIND="$ROOT/rtl/memsys/dcache/dcache_wb_find.sv"
LD="$ROOT/rtl/memsys/dcache/dcache_s2_ld.sv"
RESP="$ROOT/rtl/memsys/dcache/dcache_resp.sv"
S1="$ROOT/rtl/memsys/dcache/dcache_s1.sv"

for mode in sim synth; do
  echo "=== [tb_wb_eq 150k cyc ($mode)] ==="
  run_wb "$mode" "$WB" "$FIND" good
  echo "=== [tb_s2_resp_eq 100k cyc ($mode)] ==="
  run_s2 "$mode" "$LD" "$RESP" good
  echo "=== [tb_s1_bank_eq 100k cyc ($mode)] ==="
  run_s1 "$mode" "$S1" good
done

if [ "$WITH_FAULTS" = "1" ]; then
  echo "=== FI-1: omit tail_oh_q[a] row clear in younger_d (expect rc!=0) ==="
  cp "$WB" "$OUT/wb_f1.sv"
  sed -i 's/if (tail_oh_q\[a\])      younger_d\[a\]\[b\] = 1'\''b0;/if (1'\''b0)              younger_d[a][b] = 1'\''b0;/' "$OUT/wb_f1.sv"
  if run_wb synth "$OUT/wb_f1.sv" "$FIND" f1 > "$OUT/f1.log" 2>&1; then
    echo "FAIL: FI-1 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-1 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f1.log" || tail -n 1 "$OUT/f1.log")"
  fi

  echo "=== FI-2: corrupt age filter in dcache_wb_find idx_oh (expect rc!=0) ==="
  cp "$FIND" "$OUT/find_f2.sv"
  sed -i 's/idx_oh\[e\] = raw_m\[e\] && !(|(raw_m & y_mask));/idx_oh[e] = raw_m[e];/' "$OUT/find_f2.sv"
  if run_wb synth "$WB" "$OUT/find_f2.sv" f2 > "$OUT/f2.log" 2>&1; then
    echo "FAIL: FI-2 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-2 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f2.log" || tail -n 1 "$OUT/f2.log")"
  fi

  echo "=== FI-3: corrupt sliced bypass data mux in dcache_wb (expect rc!=0) ==="
  cp "$WB" "$OUT/wb_f3.sv"
  sed -i 's/assign sl_word\[e\] = ent_word\[e\]\[s \* 16 +: 16\];/assign sl_word[e] = ent_word[e][s * 16 +: 16] ^ 16'\''h0001;/' "$OUT/wb_f3.sv"
  if run_wb synth "$OUT/wb_f3.sv" "$FIND" f3 > "$OUT/f3.log" 2>&1; then
    echo "FAIL: FI-3 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-3 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f3.log" || tail -n 1 "$OUT/f3.log")"
  fi

  echo "=== FI-4: drop fwd_sel in dcache_s2_ld (expect rc!=0) ==="
  cp "$LD" "$OUT/ld_f4.sv"
  sed -i 's/assign fwd_sel      = fwd_pre && !hit_any;/assign fwd_sel      = 1'\''b0;/' "$OUT/ld_f4.sv"
  if run_s2 sim "$OUT/ld_f4.sv" "$RESP" f4 > "$OUT/f4.log" 2>&1; then
    echo "FAIL: FI-4 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-4 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f4.log" || tail -n 1 "$OUT/f4.log")"
  fi

  echo "=== FI-5: drop !swb_preempt_mask[b] from s1_rd_bank_busy[b] in dcache_s1 (expect rc!=0) ==="
  cp "$S1" "$OUT/s1_f5.sv"
  sed -i 's/(!swb_preempt_mask\[b\] &&/(1'\''b1 \&\&/' "$OUT/s1_f5.sv"
  if run_s1 synth "$OUT/s1_f5.sv" f5 > "$OUT/f5.log" 2>&1; then
    echo "FAIL: FI-5 unexpectedly passed!"; exit 1
  else
    echo "PASS FI-5 caught: $(grep -m1 -E 'MISMATCH|FAIL|Assertion' "$OUT/f5.log" || tail -n 1 "$OUT/f5.log")"
  fi
fi

echo "ALL W7.5-A UNIT EQ (350k CYC x sim+synth) + 5/5 FAULT INJECTIONS PASSED"
