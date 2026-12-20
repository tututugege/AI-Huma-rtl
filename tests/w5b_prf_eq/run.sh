#!/usr/bin/env bash
# Equivalence + fault-injection test for W5-B prf_bypass (4x4:1 + rf_k_sel + flat fu/lsu OR trees)
# and prf_wb_pipe (F14b/c HAS_INT_RES / HAS_LD_ROB / exe_use_fres / wb_int_wen_q).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_w5b_prf_eq}"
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
    "$ROOT/rtl/common/ttg_onehot_mux.sv" \
    "$pdir/prf_bypass.sv" "$pdir/prf_wb_pipe.sv" \
    "$ROOT/tests/w5b_prf_eq/eq_top.sv" \
    > "$d/build.log" 2>&1 || { tail -30 "$d/build.log"; return 1; }
  "$d/obj/Veq_top"
}

echo "=== [1/2] w5b_prf_eq: sim + --assert (NVEC=$NVEC) ==="
run_cfg sim "$ROOT/rtl/backend/prf" --assert

echo "=== [2/2] w5b_prf_eq: -DSYNTHESIS (NVEC=$NVEC) ==="
run_cfg synth "$ROOT/rtl/backend/prf" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=2000
  mut="$OUT/mut1"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign lsu_en   = (src_ok && !use_fu) ? lsu_hits : '\''0;/assign lsu_en   = '\''0;/' "$mut/prf_bypass.sv"
  if run_cfg fi_lsu "$mut" -DSYNTHESIS > "$OUT/fi1.log" 2>&1; then
    echo "ERROR: fi_lsu not caught!" >&2; exit 1
  fi
  echo "[fi_lsu] caught (rc!=0)"

  mut="$OUT/mut1b"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign fu_en    = src_ok ? fu_sel : '\''0;/assign fu_en    = '\''0;/' "$mut/prf_bypass.sv"
  if run_cfg fi_fu "$mut" -DSYNTHESIS > "$OUT/fi1b.log" 2>&1; then
    echo "ERROR: fi_fu not caught!" >&2; exit 1
  fi
  echo "[fi_fu] caught (rc!=0)"

  mut="$OUT/mut2"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign rf_k_sel\[k\] = |k_b_sel;/assign rf_k_sel[k] = 1'\''b0;/' "$mut/prf_bypass.sv"
  if run_cfg fi_rfsel "$mut" -DSYNTHESIS > "$OUT/fi2.log" 2>&1; then
    echo "ERROR: fi_rfsel not caught!" >&2; exit 1
  fi
  echo "[fi_rfsel] caught (rc!=0)"

  mut="$OUT/mut3"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/exe_use_fres\[i\] ? exe_fresult\[i\] : exe_result\[i\]/exe_result[i]/' "$mut/prf_wb_pipe.sv"
  if run_cfg fi_fres "$mut" -DSYNTHESIS > "$OUT/fi3.log" 2>&1; then
    echo "ERROR: fi_fres not caught!" >&2; exit 1
  fi
  echo "[fi_fres] caught (rc!=0)"

  mut="$OUT/mut4"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/wb_int_wen_d\[i\] = wb_wen_d\[i\] && (exe_dest_preg\[i\] < PRF_IDX_WIDTH'\''(PRF_NUM));/wb_int_wen_d[i] = wb_wen_d[i];/' "$mut/prf_wb_pipe.sv"
  if run_cfg fi_iwen "$mut" -DSYNTHESIS > "$OUT/fi4.log" 2>&1; then
    echo "ERROR: fi_iwen not caught!" >&2; exit 1
  fi
  echo "[fi_iwen] caught (rc!=0)"
  echo "ALL 5 W5B_PRF_EQ FAULT INJECTIONS PASSED!"
fi
