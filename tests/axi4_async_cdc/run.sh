#!/usr/bin/env bash
# Dual-clock CDC stress test + fault injection + optional L3_ASYNC_EN=1 full-core dual-clock FM test.
# Usage:
#   bash tests/axi4_async_cdc/run.sh [--per-ratio N] [--with-core <prog.bin>] [--out <dir>]
set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$DIR/../.." && pwd)
OUT=""
PER_RATIO=30000
CORE_PROG=""
JOBS=${JOBS:-8}

while [ $# -gt 0 ]; do
  case "$1" in
    --per-ratio) PER_RATIO="$2"; shift 2 ;;
    --with-core) CORE_PROG="$2"; shift 2 ;;
    --out)       OUT="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

OUT=${OUT:-$ROOT/build/axi4_async_cdc}
rm -rf "$OUT"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

echo "=== [1/3] Build & run axi4_async_bridge dual-clock CDC stress (4 ratios x ${PER_RATIO} txns = $((PER_RATIO*4)) txns) ==="
verilator --cc --exe --build -j "$JOBS" --assert -Wall \
  --x-assign unique --x-initial unique \
  --top-module axi4_async_bridge \
  -Mdir "$OUT/obj_cdc" \
  -CFLAGS "-O2 -std=c++17" \
  "$ROOT/rtl/common/ttg_async_fifo.sv" \
  "$ROOT/rtl/memsys/l3_subsys/axi4_async_bridge.sv" \
  "$DIR/tb_axi4_async_cdc.cpp" \
  -o "$OUT/axi4_async_cdc_tb" > "$OUT/build_cdc.log" 2>&1

"$OUT/axi4_async_cdc_tb" "$PER_RATIO"

echo "=== [2/3] Fault Injection Verification (must catch bugs with rc != 0) ==="
# Fault A: Break Gray-code pointer encoding (replace Gray XOR with raw binary pointer)
mkdir -p "$OUT/fi_gray"
sed 's/(wptr_bin_d >> 1) \^ wptr_bin_d/wptr_bin_d/' \
  "$ROOT/rtl/common/ttg_async_fifo.sv" > "$OUT/fi_gray/ttg_async_fifo.sv"
verilator --cc --exe --build -j "$JOBS" -Wno-fatal -Wno-lint \
  --top-module axi4_async_bridge \
  -Mdir "$OUT/fi_gray/obj" \
  -CFLAGS "-O2 -std=c++17" \
  "$OUT/fi_gray/ttg_async_fifo.sv" \
  "$ROOT/rtl/memsys/l3_subsys/axi4_async_bridge.sv" \
  "$DIR/tb_axi4_async_cdc.cpp" \
  -o "$OUT/fi_gray/tb" > "$OUT/fi_gray/build.log" 2>&1

set +e
"$OUT/fi_gray/tb" 2000 > "$OUT/fi_gray/run.log" 2>&1
rc_fi_gray=$?
set -e
if [ "$rc_fi_gray" -eq 0 ]; then
  echo "ERROR: Fault injection A (broken Gray code) unexpectedly PASSED!" >&2
  exit 1
fi
echo "PASS fault_inject_broken_gray: rc=$rc_fi_gray (caught: $(head -n 1 "$OUT/fi_gray/run.log"))"

# Fault B: Break peer-reset interlock + full guard (FIFO overflows under backpressure/skewed reset)
mkdir -p "$OUT/fi_sync"
sed 's/full_d      = (!wq_rd_rst_ok) || (wptr_gray_d == (wq_rptr_gray \^ FULL_XOR_MASK));/full_d      = 1'\''b0;/' \
  "$ROOT/rtl/common/ttg_async_fifo.sv" > "$OUT/fi_sync/ttg_async_fifo.sv"
verilator --cc --exe --build -j "$JOBS" -Wno-fatal -Wno-lint \
  --top-module axi4_async_bridge \
  -Mdir "$OUT/fi_sync/obj" \
  -CFLAGS "-O2 -std=c++17" \
  "$OUT/fi_sync/ttg_async_fifo.sv" \
  "$ROOT/rtl/memsys/l3_subsys/axi4_async_bridge.sv" \
  "$DIR/tb_axi4_async_cdc.cpp" \
  -o "$OUT/fi_sync/tb" > "$OUT/fi_sync/build.log" 2>&1

set +e
"$OUT/fi_sync/tb" 2000 > "$OUT/fi_sync/run.log" 2>&1
rc_fi_sync=$?
set -e
if [ "$rc_fi_sync" -eq 0 ]; then
  echo "ERROR: Fault injection B (broken full/sync guard) unexpectedly PASSED!" >&2
  exit 1
fi
echo "PASS fault_inject_broken_full_sync: rc=$rc_fi_sync (caught: $(head -n 1 "$OUT/fi_sync/run.log"))"

# Fault C: Break symmetric write-active interlock on read side (rd_valid ignores wr_active_q -> stale replay on skewed reset)
mkdir -p "$OUT/fi_wract"
sed 's/assign rq_wr_rst_ok = rq_wr_active_sync_q\[SYNC_STAGES-1\];/assign rq_wr_rst_ok = 1'\''b1;/' \
  "$ROOT/rtl/common/ttg_async_fifo.sv" > "$OUT/fi_wract/ttg_async_fifo.sv"
verilator --cc --exe --build -j "$JOBS" -Wno-fatal -Wno-lint \
  --top-module axi4_async_bridge \
  -Mdir "$OUT/fi_wract/obj" \
  -CFLAGS "-O2 -std=c++17" \
  "$OUT/fi_wract/ttg_async_fifo.sv" \
  "$ROOT/rtl/memsys/l3_subsys/axi4_async_bridge.sv" \
  "$DIR/tb_axi4_async_cdc.cpp" \
  -o "$OUT/fi_wract/tb" > "$OUT/fi_wract/build.log" 2>&1

set +e
"$OUT/fi_wract/tb" 2000 > "$OUT/fi_wract/run.log" 2>&1
rc_fi_wract=$?
set -e
if [ "$rc_fi_wract" -eq 0 ]; then
  echo "ERROR: Fault injection C (broken wr_active read interlock) unexpectedly PASSED!" >&2
  exit 1
fi
echo "PASS fault_inject_broken_wr_active_interlock: rc=$rc_fi_wract (caught: $(grep -m1 FAIL "$OUT/fi_wract/run.log"))"

if [ -n "$CORE_PROG" ]; then
  echo "=== [3/3] Full-core L3_ASYNC_EN=1 dual-clock FM test (clk_uncore = 1/2 clk_core, prog=$CORE_PROG) ==="
  . "$ROOT/scripts/env.sh"
  REF="$ROOT/tb/core/platform"
  FMDIR=$(bash "$ROOT/scripts/fm_lib.sh")
  INC=""
  for d in include libs/include back-end back-end/include axi-interconnect-kit/include axi-interconnect-kit/sim_ddr/include \
           axi-interconnect-kit/axi_interconnect/include axi-interconnect-kit/mmio/include MemSubSystem/include diff/include \
           front-end back-end/Exu/include back-end/Lsu/include back-end/tools/include function-model/include/api legacy/mmu/include; do
    INC="$INC -I$REF/$d"
  done
  DS3FLAGS="-DSIM_DDR_DATA"
  clang++ -std=c++2a -O2 -w $INC $DS3FLAGS -c "$REF/axi-interconnect-kit/sim_ddr/SimDDR.cpp" -o "$OUT/SimDDR.o"
  clang++ -std=c++2a -O2 -w $INC $DS3FLAGS -c "$REF/back-end/PhysMemory.cpp" -o "$OUT/PhysMemory.o"
  FILES=(); while IFS= read -r f; do FILES+=("$ROOT/$f"); done < <(bash "$ROOT/scripts/rtl_files.sh" "$ROOT")
  verilator --cc --exe --build -j "$JOBS" --output-split 5000 --output-split-cfuncs 5000 \
    --threads 8 --verilate-jobs 16 --assert -Wno-fatal -Wno-lint -Wno-style \
    --x-assign unique --x-initial unique \
    --top-module soc_top_async_l3 \
    -Mdir "$OUT/obj_core_async" \
    -CFLAGS "-O2 -march=x86-64-v3 -mtune=generic $DS3FLAGS -DXLEN=64 -DSOC_TB_FM -DSOC_FP -I$FMDIR/include/api -I$FMDIR/lib/softfloat/include -std=c++2a -w $INC -I$ROOT/harness/include -I$ROOT/tb/core" \
    -LDFLAGS "$OUT/SimDDR.o $OUT/PhysMemory.o $FMDIR/librefcpu.a $FMDIR/lib/softfloat/softfloat.a -lz" \
    "$DIR/async_core_public.vlt" "$DIR/tb_core_async_l3.cpp" "$ROOT/tb/fp_dpi/fp_dpi.cpp" \
    "${FILES[@]}" "$DIR/soc_top_async_l3.sv" \
    -o "$OUT/core_async_l3_tb" > "$OUT/build_core_async.log" 2>&1 || { tail -n 30 "$OUT/build_core_async.log"; exit 1; }

  for prog in $CORE_PROG; do
    echo "--- Running async L3 core test: $prog (clk_uncore = 1/2 clk_core) ---"
    "$OUT/core_async_l3_tb" "$prog" 2000000 2
  done
fi
echo "ALL AXI4_ASYNC_CDC TESTS PASSED"
