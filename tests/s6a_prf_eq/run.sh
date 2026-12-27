#!/usr/bin/env bash
# Standalone equivalence + stress + fault-injection test for S6a Hybrid Bit-Partitioned INT PRF
# (prf_wb_pipe pre-registered wb_is_wide + prf_regfile 256x40b Lo + 4B x 20 Local + 12 Shared = 92x24b Hi).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT:-$ROOT/build/test_s6a_prf_eq}"
NVEC="${NVEC:-100000}"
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
    --top-module s6a_prf_eq_top -GNVEC="$NVEC" -Mdir "$d/obj" "$@" \
    "$ROOT/rtl/common/ttg_cfg_pkg.sv" "$ROOT/rtl/common/ttg_util_pkg.sv" \
    "$ROOT/rtl/common/ttg_onehot_mux.sv" "$ROOT/rtl/common/ttg_pick_k.sv" \
    "$ROOT/rtl/common/ttg_first_set.sv" \
    "$ROOT/rtl/common/ttg_onehot_to_idx.sv" "$ROOT/rtl/common/ttg_popcount.sv" \
    "$pdir/prf_wb_pipe.sv" "$pdir/prf_regfile.sv" \
    "$ROOT/tests/s6a_prf_eq/s6a_prf_eq_top.sv" \
    > "$d/build.log" 2>&1 || { tail -40 "$d/build.log"; return 1; }
  "$d/obj/Vs6a_prf_eq_top"
}

echo "=== [1/2] s6a_prf_eq: sim + --assert (SVA conservation & bijection, NVEC=$NVEC) ==="
run_cfg sim "$ROOT/rtl/backend/prf" --assert

echo "=== [2/2] s6a_prf_eq: -DSYNTHESIS (NVEC=$NVEC) ==="
run_cfg synth "$ROOT/rtl/backend/prf" -DSYNTHESIS

if [ "$DO_FAULT" = 1 ]; then
  NVEC=5000
  # FI-1: break 40b sign-ext width detection in prf_wb_pipe (miss bit 39)
  mut="$OUT/mut1"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/res_d\[XLEN_BITS-1:PRF_LO_BITS\] != {HI_W{res_d\[PRF_LO_BITS-1\]}}/res_d[XLEN_BITS-1:PRF_LO_BITS] != '\''0/' "$mut/prf_wb_pipe.sv"
  if run_cfg fi_wide_sext "$mut" --assert > "$OUT/fi1.log" 2>&1; then
    echo "ERROR: fi_wide_sext not caught!" >&2; exit 1
  fi
  echo "[fi_wide_sext] caught (rc!=0)"

  # FI-2: break misprediction squash of local Hi slots in prf_regfile
  mut="$OUT/mut2"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/else if (dec_bcast_mispred &&/else if (1'\''b0 \&\&/' "$mut/prf_regfile.sv"
  if run_cfg fi_mispred_squash "$mut" --assert > "$OUT/fi2.log" 2>&1; then
    echo "ERROR: fi_mispred_squash not caught!" >&2; exit 1
  fi
  echo "[fi_mispred_squash] caught (rc!=0)"

  # FI-3: break rob_flush_keep_head_q preservation in prf_regfile
  mut="$OUT/mut3"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/if (rob_flush_keep_head_q &&/if (1'\''b0 \&\&/' "$mut/prf_regfile.sv"
  if run_cfg fi_keep_head "$mut" --assert > "$OUT/fi3.log" 2>&1; then
    echo "ERROR: fi_keep_head not caught!" >&2; exit 1
  fi
  echo "[fi_keep_head] caught (rc!=0)"

  # FI-4: break architectural reclaim in prf_regfile
  mut="$OUT/mut4"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/free_d = (loc_free_q\[b\] & ~amask) | smask | recl_loc\[b\];/free_d = (loc_free_q[b] \& ~amask) | smask;/' "$mut/prf_regfile.sv"
  if run_cfg fi_reclaim "$mut" --assert > "$OUT/fi4.log" 2>&1; then
    echo "ERROR: fi_reclaim not caught!" >&2; exit 1
  fi
  echo "[fi_reclaim] caught (rc!=0)"

  # FI-5: break PRE_HI_SEL pre-decoded h1_oh8 in prf_regfile
  mut="$OUT/mut5"; rm -rf "$mut" && mkdir -p "$mut"
  cp "$ROOT/rtl/backend/prf"/*.sv "$mut/"
  sed -i 's/assign rm_h1_8\[i\] = rm_v && (rm\[4:2\] == 3'\''(i));/assign rm_h1_8[i] = rm_v \&\& (rm[4:2] == 3'\''(i ^ 1));/' "$mut/prf_regfile.sv"
  if run_cfg fi_pre_hi_sel "$mut" --assert > "$OUT/fi5.log" 2>&1; then
    echo "ERROR: fi_pre_hi_sel not caught!" >&2; exit 1
  fi
  echo "[fi_pre_hi_sel] caught (rc!=0)"

  echo "ALL 5 S6A_PRF_EQ FAULT INJECTIONS PASSED!"
fi
