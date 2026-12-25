#!/usr/bin/env bash
# Build the closed-loop Core+Memsys testbench (core_tb): Verilated soc_top + SimDDR / PhysMemory (lockstep with trace-model).
#   usage: tb/core/build.sh       env: REFSRC (platform source tree), CORE_OUT (or SOC_OUT), JOBS (default: all cores)
# Performance & compiler knobs (all preserve 100% bit-exact, cycle-exact RTL semantics):
#   CORE_CXX=auto|clang++|g++    C++ compiler (default: auto -> prefers clang++ when available, else g++)
#   CORE_LTO=auto|thin|0         ThinLTO + ld.lld when using clang++ on Linux (default: auto; disabled for -static)
#   CORE_OPT_FAST=-O3            Optimization flag for hot Verilated fast C++ files (default: -O3)
#   CORE_OPT_SLOW=-Os            Optimization flag for cold init/ctor Slow.cpp files (default: -Os, keeps .text compact)
#   CORE_OPT_GLOBAL=-O2          Optimization flag for Verilator runtime files (default: -O2)
#   CORE_VOPT_OPT=-O3            Verilator optimization level (default: -O3; set "" to disable)
#   CORE_SPLIT=5000              --output-split / --output-split-cfuncs threshold (default: 5000)
#   CORE_PGO_VLT=<path>          Optional Verilator --prof-pgo profile.vlt file for balanced MTask partitioning
#   SOC_PMU=1|0                  Include pmu_public.vlt for PMU/FPR parity (default: 1; set 0 for fm_gate-only speedup)
#   SOC_PROBE=0|1                Include core_probe_public.vlt for SOC_TB_TRACE / SOC_TB_DBG (default: 0; auto 1 if DEBUG=1)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
. "$ROOT/scripts/env.sh"
REF=${REFSRC:-$ROOT/tb/core/platform}   # frozen platform models (SimDDR, PhysMemory, PeripheralModel); no reference simulator needed
OUT=${CORE_OUT:-${SOC_OUT:-$ROOT/build/core}}; mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)   # CORE_OUT (alias SOC_OUT): build a variant next to the default one
VOPT=${CORE_VOPT:-${SOC_VOPT:-}}   # extra verilator options, e.g. --threads 8 --verilate-jobs 16
COPT_RAW=${CORE_COPT:-${SOC_COPT:-}}   # extra C++ flags (e.g. -march=x86-64-v3 -mtune=generic)
LD_EXTRA_USER=${CORE_LDFLAGS:-${SOC_LDFLAGS:-}}

# Separate any -O* token in CORE_COPT from other flags so OPT_SLOW=-Os is never silently overwritten by USER_CPPFLAGS.
COPT=""
ARCH_FLAGS=""
COPT_OPT=""
for tok in $COPT_RAW; do
  case "$tok" in
    -O0|-O1|-O2|-O3|-Os|-Oz|-Ofast) COPT_OPT="$tok" ;;
    -march=*|-mtune=*) ARCH_FLAGS="$ARCH_FLAGS $tok"; COPT="$COPT $tok" ;;
    *) COPT="$COPT $tok" ;;
  esac
done

# Compiler selection: default prefers clang++ when available (faster compile + ~25% fewer host instructions & smaller .text)
CXX_SEL=${CORE_CXX:-auto}
if [ "$CXX_SEL" = "auto" ]; then
  if command -v clang++ >/dev/null 2>&1; then CXX_SEL=clang++; else CXX_SEL=g++; fi
fi

OPT_FAST=${CORE_OPT_FAST:-}
if [ -z "$OPT_FAST" ]; then
  case "$COPT_OPT" in
    -O0|-O1|-Os|-Oz) OPT_FAST="$COPT_OPT" ;;
    *) OPT_FAST="-O3" ;;
  esac
fi
OPT_SLOW=${CORE_OPT_SLOW:--Os}
OPT_GLOBAL=${CORE_OPT_GLOBAL:--O2}
VOPT_OPT=${CORE_VOPT_OPT--O3}
SPLIT=${CORE_SPLIT:-5000}
SPLIT_CFUNCS=${CORE_SPLIT_CFUNCS:-$SPLIT}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 6)}

# ThinLTO + ld.lld: huge cross-TU inlining win across split Verilator files (~1.4x sim speedup) at low link cost
LTO_SEL=${CORE_LTO:-auto}
IS_STATIC=0
case " $LD_EXTRA_USER " in *" -static "*) IS_STATIC=1 ;; esac
if [ "$LTO_SEL" = "auto" ]; then
  if [ "$CXX_SEL" = "clang++" ] && [ "$IS_STATIC" = 0 ] && [ "$(uname -s)" = "Linux" ] && command -v ld.lld >/dev/null 2>&1; then
    LTO_SEL=thin
  else
    LTO_SEL=0
  fi
fi

# Optional verification & instrumentation switches
VERIF_VOPT=()
VERIF_CFLAGS=""
SVA_FILES=()
if [ "${SOC_SVA:-0}" = 1 ]; then
  SOC_ASSERT=1
  while IFS= read -r f; do SVA_FILES+=("$f"); done < <(find "$ROOT/sva" -name '*.sv' | sort)
fi
[ "${SOC_ASSERT:-0}" = 1 ] && VERIF_VOPT+=(--assert)
if [ "${SOC_XINIT_UNIQUE:-0}" = 1 ]; then
  VERIF_VOPT+=(--x-assign unique --x-initial unique)
else
  VERIF_VOPT+=(--x-assign 0 --x-initial 0)
fi
if [ "${SOC_COV:-0}" = "all" ]; then
  VERIF_VOPT+=(--coverage-line --coverage-toggle --coverage-user)
  VERIF_CFLAGS="$VERIF_CFLAGS -DSOC_TB_COV"
elif [ "${SOC_COV:-0}" = 1 ]; then
  VERIF_VOPT+=(--coverage-line --coverage-user)
  VERIF_CFLAGS="$VERIF_CFLAGS -DSOC_TB_COV"
fi
if [ "${RVFI:-${SOC_RVFI:-0}}" = 1 ]; then
  VERIF_VOPT+=(-DRVFI)
  VERIF_CFLAGS="$VERIF_CFLAGS -DSOC_TB_RVFI"
fi

SOC_PROBE=${SOC_PROBE:-0}
if [ -n "${DEBUG:-}" ] || [[ " $COPT " == *" -DSOC_TB_PROBE "* ]]; then
  SOC_PROBE=1
fi
SOC_PMU=${SOC_PMU:-1}

VLT_FILES=("$ROOT/tb/core/core_public.vlt")
if [ "$SOC_PROBE" = 1 ]; then
  VLT_FILES+=("$ROOT/tb/core/core_probe_public.vlt")
  VERIF_CFLAGS="$VERIF_CFLAGS -DSOC_TB_PROBE"
fi
if [ "$SOC_PMU" = 1 ]; then
  VLT_FILES+=("$ROOT/tb/core/pmu_public.vlt")
else
  VERIF_CFLAGS="$VERIF_CFLAGS -DSOC_TB_NO_PMU"
fi
if [ -n "${CORE_PGO_VLT:-}" ] && [ -f "$CORE_PGO_VLT" ]; then
  VLT_FILES+=("$CORE_PGO_VLT")
fi

FMOPT=(); FMLD=""
# the function model (pinned revision, XLEN=64 FP=1 RVC=1): scripts/fm_lib.sh builds it once into build/fm-<rev>-x64c1; FMLIB overrides
FMDIR=$(bash "$ROOT/scripts/fm_lib.sh")
if [ -n "${SOC_FM:-}" ]; then   # per-commit check against the function model (librefcpu)
  FMOPT=(-DSOC_TB_FM -I"$FMDIR/include/api"); FMLD="${FMLIB:-$FMDIR/librefcpu.a} $FMDIR/lib/softfloat/softfloat.a -lz"
fi
# DRAMsim3 behind SimDDR (EXP-006), on by default; DS3=0 builds the fixed-latency SimDDR.
DS3FLAGS="-DSIM_DDR_DATA"; DS3LD=""   # SIM_DDR_DATA: SimDDR serves read data from / writes data to PhysMemory
if [ "${DS3:-1}" != 0 ]; then
  TM_DIR=${TM_DIR:-$AI_HUMA_ROOT/trace-model}
  DS3_DIR=$(cd "${DS3_DIR:-$TM_DIR/third_party/DRAMsim3}" 2>/dev/null && pwd) || { echo "DRAMsim3 not found (run 'git submodule update --init third_party/DRAMsim3' in $TM_DIR, or DS3=0)"; exit 1; }
  DS3_LIB=${DS3_LIB:-$TM_DIR/build_dramsim3/libdramsim3.a}
  [ -f "$DS3_LIB" ] || { (cd "$TM_DIR" && { command -v gmake >/dev/null && gmake dramsim3 || make dramsim3; }) || exit 1; }
  DS3FLAGS="$DS3FLAGS -DSIM_DDR_DS3 -I$DS3_DIR/src -DDS3_CFG_PATH=$DS3_DIR/configs/DDR4_8Gb_x8_3200.ini"
  DS3LD="$DS3_LIB"
fi
# F/D (FPRF_NUM > 0 in the config): the FP units compute through DPI-C (tb/fp_dpi/fp_dpi.cpp, Berkeley softfloat of the function model)
FPDPI=(); FPINC=""; FPLD=""
FP_ON=1; grep -q "FPRF_NUM = 0;" "$ROOT/rtl/common/ttg_cfg_pkg.sv" && FP_ON=0
if [ "$FP_ON" = 1 ]; then
  FPDPI=("$ROOT/tb/fp_dpi/fp_dpi.cpp"); FPINC="-DSOC_FP -I$FMDIR/lib/softfloat/include"
  FPLD="$FMDIR/lib/softfloat/softfloat.a"
fi
INC=""
for d in include libs/include back-end back-end/include axi-interconnect-kit/include axi-interconnect-kit/sim_ddr/include \
         axi-interconnect-kit/axi_interconnect/include axi-interconnect-kit/mmio/include MemSubSystem/include diff/include front-end back-end/Exu/include back-end/Lsu/include back-end/tools/include function-model/include/api legacy/mmu/include; do INC="$INC -I$REF/$d"; done
FILES=(); while IFS= read -r f; do FILES+=("$ROOT/$f"); done < <(bash "$ROOT/scripts/rtl_files.sh" "$ROOT")
XLENFLAG="-DXLEN=64"
python3 "$ROOT/tools/gen_soc_probe.py" >/dev/null   # generates core_cfg_widths.inc and core_probe.inc
cd "$OUT"

# Reference platform models (not RTL): compile with matching compiler, -O3, and portable arch flags
for s in axi-interconnect-kit/sim_ddr/SimDDR.cpp back-end/PhysMemory.cpp; do
  "$CXX_SEL" -std=c++2a -O3 $ARCH_FLAGS -w $INC $DS3FLAGS -c "$REF/$s" -o "$(basename "$s" .cpp).o" &
done
wait

# Compiler & linker flags for Verilator + Vsoc_top.mk
VI=$(verilator --getenv VERILATOR_ROOT)/include
COMP_VOPT=()
MK_EXTRA=()
LTO_LDFLAGS=""
if [ "$CXX_SEL" = "clang++" ]; then
  COMP_VOPT=(--compiler clang)
  MK_EXTRA+=(CXX=clang++ LINK=clang++)
  # If Verilator was configured with GCC, verilated.mk has empty CFG_GCH_IF_CLANG and GCC-only PCH/warning flags
  if grep -qE '^CFG_GCH_IF_CLANG[[:space:]]*=[[:space:]]*$' "$VI/verilated.mk" 2>/dev/null; then
    MK_EXTRA+=(CFG_CXXFLAGS_PCH_I=-include-pch CFG_GCH_IF_CLANG=.gch CFG_CXXFLAGS_WEXTRA="-Wextra -Wfloat-conversion")
  fi
  if [ "$LTO_SEL" = "thin" ]; then
    LTO_JOBS=$JOBS; [ "$LTO_JOBS" -gt 32 ] && LTO_JOBS=32
    OPT_FAST="$OPT_FAST -flto=thin"
    OPT_GLOBAL="$OPT_GLOBAL -flto=thin"
    LTO_LDFLAGS="-fuse-ld=lld -flto=thin -Wl,--thinlto-jobs=$LTO_JOBS"
    # ld.lld ignores LD_RUN_PATH, so explicitly embed rpath entries to keep binaries self-locating
    if [ -n "${LD_RUN_PATH:-}" ]; then
      IFS=':' read -ra _rp_arr <<< "$LD_RUN_PATH"
      for _rp in "${_rp_arr[@]}"; do [ -n "$_rp" ] && LTO_LDFLAGS="$LTO_LDFLAGS -Wl,-rpath,$_rp"; done
    fi
  fi
else
  MK_EXTRA+=(CXX="$CXX_SEL" LINK="$CXX_SEL")
fi

# 1) Verilate (--cc --exe)
verilator --cc --exe --output-split "$SPLIT" --output-split-cfuncs "$SPLIT_CFUNCS" \
  -Wno-fatal -Wno-lint -Wno-style ${DEBUG:+--public-flat-rw} $VOPT_OPT $VOPT "${COMP_VOPT[@]}" "${VERIF_VOPT[@]}" \
  --top-module soc_top -Mdir obj \
  -CFLAGS "$COPT $DS3FLAGS $XLENFLAG ${FMOPT[*]:-} ${DEBUG:+-DSOC_TB_DEBUG} $VERIF_CFLAGS -std=c++2a -w $INC $FPINC -I$ROOT/harness/include -I$ROOT/tb/core" \
  -LDFLAGS "$LTO_LDFLAGS $OUT/SimDDR.o $OUT/PhysMemory.o $FMLD $DS3LD $FPLD $LD_EXTRA_USER" \
  "${VLT_FILES[@]}" "$ROOT/tb/core/core_tb.cpp" ${FPDPI[@]+"${FPDPI[@]}"} "${FILES[@]}" ${SVA_FILES[@]+"${SVA_FILES[@]}"} \
  -o core_tb > build.log 2>&1 || { grep -E "error:|%Error" build.log | grep -v "Command Failed" | head -12 | cut -c1-200; echo "VERILATE FAILED, see $OUT/build.log"; exit 1; }

# 2) Compile & link C++ with split OPT_FAST / OPT_SLOW
make -C obj -f Vsoc_top.mk -j "$JOBS" \
  OPT_FAST="$OPT_FAST" OPT_SLOW="$OPT_SLOW" OPT_GLOBAL="$OPT_GLOBAL" \
  "${MK_EXTRA[@]}" core_tb >> build.log 2>&1 || { grep -E "error:|%Error" build.log | grep -v "Command Failed" | head -12 | cut -c1-200; echo "CXX BUILD FAILED, see $OUT/build.log"; exit 1; }

# idle-tick skip: byte ranges of Verilator scratch temporaries (ignored by the fixed-point compare)
echo '#include "Vsoc_top___024root.h"' > obj/lay.cpp
clang++ -std=c++2a -w -Iobj -I"$VI" -I"$VI/vltstd" -Xclang -fdump-record-layouts -fsyntax-only obj/lay.cpp > obj/layout.txt 2>&1 || true
python3 "$ROOT/tools/gen_skipmask.py" obj/layout.txt "$OUT/skipmask.txt"
ls -la "$OUT/obj/core_tb" | awk '{print "built", $9}'
