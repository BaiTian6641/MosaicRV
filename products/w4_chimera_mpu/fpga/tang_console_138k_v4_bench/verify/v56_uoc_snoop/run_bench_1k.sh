#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# W1.5 v5.6 1024-UOC Bare + Sv39 CoreMark/Dhrystone ladder runner.
# Usage (from tang_console_138k_v4_bench/):
#   verify/v56_uoc_snoop/run_bench_1k.sh <tag> [extra verilator args...]
# Builds an isolated Verilator model under build/v56_exp/<tag>/ and runs the
# unmodified fw_v55_sv39_bench firmware (12 rows: bare + sv39).
set -euo pipefail
TAG=${1:?tag}
shift || true
J=${BUILD_JOBS:-12}
REPO_ROOT=$(cd ../../../.. && pwd)
CORE=$REPO_ROOT/rtl/core
COMM=$REPO_ROOT/rtl/common
OUT=build/v56_exp/$TAG
mkdir -p "$OUT"
make -s -f verify/js_bench/Makefile build/v55_soc/bootrom_v55.hex >/dev/null
make -s build/fw/cm_o3_bundle.o build/fw/dhry_o3_bundle.o >/dev/null
if [ ! -f build/v56_exp/fw_v55_sv39_bench.bin ]; then
  riscv64-elf-gcc -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
    -ffunction-sections -fdata-sections -ffreestanding -fno-builtin -nostdlib -nostartfiles \
    -Wall -Wextra -Ifw/rtos -Ifw/rtos/bare_include -Ifw/thumb2 -Ifw/benchmarks \
    -T verify/fw_v55_sv39_bench.ld verify/fw_v55_sv39_bench.S verify/fw_v55_sv39_bench.c \
    fw/rtos/bare_libc.c build/fw/cm_o3_bundle.o build/fw/dhry_o3_bundle.o \
    -Wl,--gc-sections -o build/v56_exp/fw_v55_sv39_bench.elf
  riscv64-elf-objcopy -O binary build/v56_exp/fw_v55_sv39_bench.elf build/v56_exp/fw_v55_sv39_bench.bin
fi
verilator --cc --exe --build -j "$J" -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
  --top-module tang_console_138k_soc_top -Iconfig -I"$COMM" -I"$CORE" -Irtl -Irtl/mcu_core -Irtl/mem -Irtl/soc \
  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=524288 \
  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
  '-GINIT_HEX="build/v55_soc/bootrom_v55.hex"' "$@" \
  "$CORE/mosaic_pkg.sv" "$COMM/mosaic_icg.sv" "$CORE/mosaic_decoder.sv" "$CORE/mosaic_alu.sv" \
  "$CORE/mosaic_branch_cmp.sv" "$CORE/mosaic_branch_target.sv" "$CORE/mosaic_muldiv.sv" \
  "$CORE/mosaic_amo_alu.sv" "$CORE/mosaic_ptw.sv" "$CORE/mosaic_ptw2.sv" "$CORE/mosaic_tlb.sv" \
  "$CORE/mosaic_pmp.sv" "$CORE/mosaic_chimera_nano_mcu_fe.sv" "$CORE/mosaic_tile_l0_bank.sv" \
  "$CORE/mosaic_tile_l0.sv" -f rtl/rtl_sources.f verify/tb_v55_sv39_bench.cpp \
  --Mdir "$OUT/sim" -o sim -CFLAGS "-O2 -std=c++17 -DSIM_UART_BAUD_DIV=16" >"$OUT/build.log" 2>&1 \
  || { tail -n 40 "$OUT/build.log"; exit 1; }
"./$OUT/sim/sim" build/v56_exp/fw_v55_sv39_bench.bin >"$OUT/run.log" 2>&1 || true
grep '\[V55_BENCH_ROW\]' "$OUT/run.log" | grep -v native | \
  sed -E 's/.*mode=([a-z0-9]+) bench=([a-z]+) engine=([a-z0-9_]+) .*cyc=([0-9]+) instret=([0-9]+).*score_x1000=([0-9]+).*uoc_h=([0-9]+) uoc_m=([0-9]+).*status=([A-Z]+).*/\1 \2 \3 cyc=\4 inst=\5 score=\6 uoc_h=\7 uoc_m=\8 \9/'
grep -c 'status=PASS' "$OUT/run.log" | sed 's/^/PASS_ROWS=/'
