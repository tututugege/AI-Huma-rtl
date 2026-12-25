#!/usr/bin/env bash
# Wave 7.5 W7.5-C equivalence & fault-injection test for ftq_ibuf + idu dual-wall:
#   1) 200k cycles sim mode (--assert --x-initial unique)
#   2) 200k cycles -DSYNTHESIS mode (--x-initial unique)
#   3) FI #1: break head_ftq_idx_q push-forwarding (m_pushed) in ibuf.sv -> must fail
#   4) FI #2: break head_line_oh_q idu_fire7 advance (adv_7_en) in ibuf.sv -> must fail
#   5) FI #3: break idu.sv ftq_in_window base_hi_p1 wrap -> must fail
#   6) FI #4: break ftq_pc.sv bpu_ptr_oh wire rotation (oh_bpu_m[2]) -> must fail
#   7) FI #5: break ftq_ptr.sv late pd_flush factoring (clr_pd_mask) -> must fail
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
VERILATOR=${VERILATOR:-verilator}
NVEC=${1:-200000}
BUILD=${BUILD:-"$ROOT/build/test_w75c_ftq_ibuf_eq"}
mkdir -p "$BUILD"

COMMON_SRCS=(
  "$ROOT/rtl/common/ttg_cfg_pkg.sv"
  "$ROOT/rtl/common/ttg_popcount.sv"
  "$ROOT/rtl/common/ttg_onehot_mux.sv"
  "$ROOT/rtl/common/ttg_first_set.sv"
  "$ROOT/rtl/frontend/bpu/bpu_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_stage_pkg.sv"
  "$ROOT/rtl/frontend/bpu/bpu_types_pkg.sv"
  "$ROOT/rtl/frontend/front_pkg.sv"
  "$ROOT/rtl/backend/dispatch/dis_pkg.sv"
  "$ROOT/rtl/backend/ren/ren_pkg.sv"
)

run_case() {
  local tag="$1" nvec="$2" extra_flags="$3" ftq_dir="$4" idu_dir="$5" expect_fail="$6"
  local obj="$BUILD/obj_$tag"
  rm -rf "$obj"
  # shellcheck disable=SC2086
  "$VERILATOR" --binary --timing --top-module eq_top -Mdir "$obj" -j 4 \
    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
    -DEQ_NVEC="$nvec" $extra_flags \
    "${COMMON_SRCS[@]}" \
    "$ftq_dir/ftq_ibuf_pkg.sv" \
    "$ftq_dir/ftq_ibuf_ctrl.sv" \
    "$ftq_dir/ibuf.sv" \
    "$ftq_dir/ftq_ptr.sv" \
    "$ftq_dir/ftq_pc.sv" \
    "$ftq_dir/ftq_bpu.sv" \
    "$ftq_dir/ftq_ibuf.sv" \
    "$idu_dir/idu_ctrl_decode.sv" \
    "$idu_dir/idu_imm_gen.sv" \
    "$idu_dir/idu_decoder.sv" \
    "$idu_dir/idu.sv" \
    "$HERE/eq_top.sv" >/dev/null
  set +e
  "$obj/Veq_top"
  local rc=$?
  set -e
  if [ "$expect_fail" = "1" ]; then
    if [ "$rc" -eq 0 ]; then
      echo "[$tag] ERROR: fault injection was NOT caught (rc=0)!"
      exit 1
    fi
    echo "[$tag] FAULT CAUGHT PASS (rc=$rc)"
  else
    if [ "$rc" -ne 0 ]; then
      echo "[$tag] FAIL (rc=$rc)"
      exit "$rc"
    fi
    echo "[$tag] PASS (rc=0)"
  fi
}

FTQ="$ROOT/rtl/backend/ftq_ibuf"
IDU="$ROOT/rtl/backend/idu"

echo "=== [1/8] W7.5-C SIM (--assert --x-initial unique, NVEC=$NVEC) ==="
run_case sim "$NVEC" "--assert --x-initial unique" "$FTQ" "$IDU" 0

echo "=== [2/8] W7.5-C SYNTHESIS (-DSYNTHESIS --x-initial unique, NVEC=$NVEC) ==="
run_case synth "$NVEC" "-DSYNTHESIS --x-initial unique" "$FTQ" "$IDU" 0

echo "=== [3/8] FI #1: break ibuf.sv 8-bank bank_wrap line increment (-DSYNTHESIS, golden must catch!) ==="
M1="$BUILD/mut1"; rm -rf "$M1" && cp -a "$FTQ" "$M1"
python3 - "$M1/ibuf.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "assign bank_line_oh[b] = bank_wrap[b] ? head_line_p1_oh : head_line_oh_q;"
new = "assign bank_line_oh[b] = head_line_oh_q; // FI1"
assert old in s; open(p, "w").write(s.replace(old, new, 1))
PY
run_case fi1 5000 "-DSYNTHESIS --x-initial unique" "$M1" "$IDU" 1

echo "=== [4/8] FI #2: break ibuf.sv idu_fire[7] head_line_oh_nxt advance (-DSYNTHESIS, golden must catch!) ==="
M2="$BUILD/mut2"; rm -rf "$M2" && cp -a "$FTQ" "$M2"
python3 - "$M2/ibuf.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "assign head_line_oh_nxt = idu_fire[7] ? head_line_p1_oh : head_line_0;"
new = "assign head_line_oh_nxt = head_line_0; // FI2"
assert old in s; open(p, "w").write(s.replace(old, new, 1))
PY
run_case fi2 5000 "-DSYNTHESIS --x-initial unique" "$M2" "$IDU" 1

echo "=== [5/8] FI #3: break idu.sv ftq_in_window base_hi_p1 wrap ==="
M3="$BUILD/mut3"; rm -rf "$M3" && cp -a "$IDU" "$M3"
python3 - "$M3/idu.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "assign base_hi_p1 = base_hi + FTQ_HI_W'(1);"
new = "assign base_hi_p1 = base_hi; // FI3"
assert old in s; open(p, "w").write(s.replace(old, new, 1))
PY
run_case fi3 5000 "--x-initial unique" "$FTQ" "$M3" 1

echo "=== [6/8] FI #4: break ftq_pc.sv bpu_ptr_oh wire rotation oh_bpu_m[2] (-DSYNTHESIS, golden must catch!) ==="
M4="$BUILD/mut4"; rm -rf "$M4" && cp -a "$FTQ" "$M4"
python3 - "$M4/ftq_pc.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "assign oh_bpu_m[2] = {bpu_ptr_oh[1:0], bpu_ptr_oh[FTQ_SIZE-1:2]};"
new = "assign oh_bpu_m[2] = oh_bpu_m[1]; // FI4"
assert old in s; open(p, "w").write(s.replace(old, new, 1))
PY
run_case fi4 10000 "-DSYNTHESIS --x-initial unique" "$M4" "$IDU" 1

echo "=== [7/8] FI #5: break ftq_ptr.sv late pd_flush factoring on bpu_ptr_oh_d (-DSYNTHESIS, golden must catch!) ==="
M5="$BUILD/mut5"; rm -rf "$M5" && cp -a "$FTQ" "$M5"
python3 - "$M5/ftq_ptr.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "assign bpu_ptr_oh_d = pd_flush ? (pd_flush_act ? oh_pd_p1 : bpu_oh_no_pdfl)  : bpu_oh_no_pdfl;"
new = "assign bpu_ptr_oh_d = bpu_oh_no_pdfl; // FI5"
assert old in s; open(p, "w").write(s.replace(old, new, 1))
PY
run_case fi5 10000 "-DSYNTHESIS --x-initial unique" "$M5" "$IDU" 1

echo "=== [8/8] FI #6: break ftq_bpu.sv late pd_flush OR factoring (-DSYNTHESIS, golden must catch!) ==="
M6="$BUILD/mut6"; rm -rf "$M6" && cp -a "$FTQ" "$M6"
python3 - "$M6/ftq_bpu.sv" << 'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "assign ntm_d[j]    = ntm_no_pdfl | ({BACKEND_FETCH_WIDTH{~pd_flush_n}} & pd_set_j);"
new = "assign ntm_d[j]    = ntm_no_pdfl; // FI6"
assert old in s; open(p, "w").write(s.replace(old, new, 1))
PY
run_case fi6 10000 "-DSYNTHESIS --x-initial unique" "$M6" "$IDU" 1

echo "ALL_8_8_W75C_FTQ_IBUF_EQ_TESTS_PASS"
