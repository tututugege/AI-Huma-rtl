#!/usr/bin/env bash
# Equivalence + fault-injection test for EXP-121 flagship banked FP PRF:
#   - prf_fp_bank_arb (10R -> 2B x 4R, 7 same-uop dedup comps, zero cross-uop dedup, K=4)
#   - prf_fp (160 x 64b, 2B x 4R banked read, 4B x 2W banked write, per-bank WB bypass + 5-lane live bypass)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_fp160_banked_eq}"
NVEC="${NVEC:-200000}"
DO_FAULT=0
for arg in "$@"; do
  case "$arg" in
    --fault-inject) DO_FAULT=1 ;;
    *) NVEC="$arg" ;;
  esac
done

run_cfg() {
  local tag="$1"; local pdir="$2"; shift 2
  local d="$OUT/$tag"
  rm -rf "$d" && mkdir -p "$d"
  verilator --binary --timing -j 4 -Wno-fatal -Wno-lint -Wno-style --x-initial unique \
    --top-module eq_top -GNVEC="$NVEC" -Mdir "$d/obj" "$@" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/common/fp_pkg.sv" \
    "$pdir/prf_fp_bank_arb.sv" "$pdir/prf_fp.sv" \
    "$ROOT/tests/fp160_banked_eq/eq_top.sv" \
    > "$d/build.log" 2>&1 || { tail -30 "$d/build.log"; return 1; }
  "$d/obj/Veq_top"
}

echo "=== [1/2] fp160_banked_eq: sim + --assert (NVEC=$NVEC) ==="
run_cfg sim "$ROOT/rtl/backend/prf" --assert

echo "=== [2/2] fp160_banked_eq: -DSYNTHESIS (NVEC=$NVEC) ==="
run_cfg synth "$ROOT/rtl/backend/prf" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=2000

  mut="$OUT/mut1"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign b_sel\[b \* NREQ + r\]\[k\] = grant_oh\[k\]\[r\] | (b_req\[r\] & (|dup_grant_v));/assign b_sel[b * NREQ + r][k] = grant_oh[k][r];/' "$mut/prf_fp_bank_arb.sv"
  if run_cfg fi_arb_dedup "$mut" -DSYNTHESIS > "$OUT/fi1.log" 2>&1; then
    echo "ERROR: fi_arb_dedup not caught!" >&2; exit 1
  fi
  echo "[fi_arb_dedup] caught (rc!=0)"

  mut="$OUT/mut2"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign pfull_hi\[b\] = p4\[STAGES\]\[NP-1:K-1\];/assign pfull_hi[b] = p3[STAGES][NP-1:K-1];/' "$mut/prf_fp_bank_arb.sv"
  if run_cfg fi_arb_k4 "$mut" -DSYNTHESIS > "$OUT/fi2.log" 2>&1; then
    echo "ERROR: fi_arb_k4 not caught!" >&2; exit 1
  fi
  echo "[fi_arb_k4] caught (rc!=0)"

  mut="$OUT/mut3"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign wb_hits\[k\] = rd_in_fp && sel_wb_wen\[k\] && (sel_wb_row\[k\] == rd_wrow);/assign wb_hits[k] = 1'\''b0;/' "$mut/prf_fp.sv"
  if run_cfg fi_fp_wbbyp "$mut" -DSYNTHESIS > "$OUT/fi3.log" 2>&1; then
    echo "ERROR: fi_fp_wbbyp not caught!" >&2; exit 1
  fi
  echo "[fi_fp_wbbyp] caught (rc!=0)"

  mut="$OUT/mut4"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign wdata = lane_hits\[1\] ? bank_wdata\[1\] : bank_wdata\[0\];/assign wdata = bank_wdata[0];/' "$mut/prf_fp.sv"
  if run_cfg fi_fp_wr2 "$mut" -DSYNTHESIS > "$OUT/fi4.log" 2>&1; then
    echo "ERROR: fi_fp_wr2 not caught!" >&2; exit 1
  fi
  echo "[fi_fp_wr2] caught (rc!=0)"

  echo "ALL 4 FP160_BANKED_EQ FAULT INJECTIONS PASSED!"
fi
