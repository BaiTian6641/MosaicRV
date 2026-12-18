#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# W1.5 v5.6 200-tick WCET (Native + 5 Chimera-Nano HW engines incl. ctrl_tick_c.wasm) runner.
# Usage (from tang_console_138k_v4_bench/):
#   verify/v56_uoc_snoop/run_wcet_1k.sh <tag> [extra verilator args...]
set -euo pipefail
TAG=${1:?tag}
shift || true
J=${BUILD_JOBS:-12}
REPO_ROOT=$(cd ../../../.. && pwd)
CORE=$REPO_ROOT/rtl/core
COMM=$REPO_ROOT/rtl/common
OUT=build/v56_wcet/$TAG
B=verify/wcet_gc_bench
mkdir -p "$OUT"
make -s -f verify/js_bench/Makefile build/v55_soc/bootrom_v55.hex >/dev/null
ARCH="-march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax"
FWN=fw_v55_wcet_chimera${RETAIN:+_retain}
FWDEF=${RETAIN:+-DV56_UOC_RETAIN}
if [ ! -f build/v56_wcet/$FWN.bin ] || [ $B/fw_v55_wcet_chimera.c -nt build/v56_wcet/$FWN.bin ]; then
  riscv64-elf-gcc -O3 $ARCH $FWDEF -ffunction-sections -fdata-sections -ffreestanding -fno-builtin \
    -nostdlib -nostartfiles -Wall -Wextra -Ifw/rtos -Ifw/rtos/bare_include -Ifw/wasm_3d -I$B \
    -T $B/fw_v55_wcet_chimera.ld $B/fw_v55_wcet_chimera.S $B/fw_v55_wcet_chimera.c fw/rtos/bare_libc.c \
    -Wl,--gc-sections -o build/v56_wcet/$FWN.elf
  riscv64-elf-objcopy -O binary build/v56_wcet/$FWN.elf build/v56_wcet/$FWN.bin
fi
verilator --cc --exe --build -j "$J" -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
  --top-module tang_console_138k_soc_top -Iconfig -I"$COMM" -I"$CORE" -Irtl -Irtl/mcu_core -Irtl/mem -Irtl/soc \
  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=2097152 \
  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
  '-GINIT_HEX="build/v55_soc/bootrom_v55.hex"' "$@" \
  "$CORE/mosaic_pkg.sv" "$COMM/mosaic_icg.sv" "$CORE/mosaic_decoder.sv" "$CORE/mosaic_alu.sv" \
  "$CORE/mosaic_branch_cmp.sv" "$CORE/mosaic_branch_target.sv" "$CORE/mosaic_muldiv.sv" \
  "$CORE/mosaic_amo_alu.sv" "$CORE/mosaic_ptw.sv" "$CORE/mosaic_ptw2.sv" "$CORE/mosaic_tlb.sv" \
  "$CORE/mosaic_pmp.sv" "$CORE/mosaic_chimera_nano_mcu_fe.sv" "$CORE/mosaic_tile_l0_bank.sv" \
  "$CORE/mosaic_tile_l0.sv" -f rtl/rtl_sources.f $B/tb_v55_wcet_gc.cpp \
  --Mdir "$OUT/sim" -o sim -CFLAGS "-O3 -std=c++17 -DSIM_UART_BAUD_DIV=16" >"$OUT/build.log" 2>&1 \
  || { tail -n 40 "$OUT/build.log"; exit 1; }
"./$OUT/sim/sim" build/v56_wcet/$FWN.bin "[WCET_DONE]" 200000000 50000000 >"$OUT/uart_chimera${RETAIN:+_retain}.log" 2>&1 || true
grep -a 'WCET_RUN\|WCET_DONE\|CHIM_ERR' "$OUT/uart_chimera${RETAIN:+_retain}.log" | grep -av '^U[LFSPXDQC] ' | \
  sed -E 's/.*engine=([a-z0-9_]+) mode=([a-z0-9]+).*sig=(0x[0-9A-F]+) exp=(0x[0-9A-F]+) tick0_cyc=([0-9]+) tot_cyc=([0-9]+) uoc_h=([0-9]+) uoc_m=([0-9]+).*status=([A-Z]+).*/\1 \2 sig_ok=\3==\4 tick0=\5 tot200=\6 uoc_h=\7 uoc_m=\8 \9/'
