# SPDX-License-Identifier: Apache-2.0
# Standalone reproducible Makefile for W1.5 v5.5 (3c8a630a, 1024-UOC 24 KiB)
# Bare/Sv39 1024-UOC re-measurement, unmodified wasm3 (-O3), unmodified
# JerryScript (Apache-2.0, -O3), and unmodified QuickJS (MIT, -O3).
#
# Invoke from `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`:
#   make -f verify/js_bench/Makefile all

VERILATOR    ?= verilator
RISCV_GCC    ?= riscv64-elf-gcc
RISCV_OBJCPY ?= riscv64-elf-objcopy
RISCV_OBJDMP ?= riscv64-elf-objdump
RISCV_SIZE   ?= riscv64-elf-size
PYTHON       ?= python3
BUILD_JOBS   ?= 8

REPO_ROOT    := $(abspath ../../../..)
CORE_RTL_DIR := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR := $(REPO_ROOT)/rtl/common

JERRY_SRC    ?= /tmp/w15_js_src/jerryscript
JERRY_AMALG  ?= /tmp/w15_js_src/jerry_amalgam
QJS_SRC      ?= /tmp/w15_js_src/quickjs

SOC_INC_FLAGS := -Iconfig -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) -Irtl -Irtl/mcu_core -Irtl/mem -Irtl/soc
SOC_CANON_RTL := $(CORE_RTL_DIR)/mosaic_pkg.sv \
                 $(COMM_RTL_DIR)/mosaic_icg.sv \
                 $(CORE_RTL_DIR)/mosaic_decoder.sv \
                 $(CORE_RTL_DIR)/mosaic_alu.sv \
                 $(CORE_RTL_DIR)/mosaic_branch_cmp.sv \
                 $(CORE_RTL_DIR)/mosaic_branch_target.sv \
                 $(CORE_RTL_DIR)/mosaic_muldiv.sv \
                 $(CORE_RTL_DIR)/mosaic_amo_alu.sv \
                 $(CORE_RTL_DIR)/mosaic_ptw.sv \
                 $(CORE_RTL_DIR)/mosaic_ptw2.sv \
                 $(CORE_RTL_DIR)/mosaic_tlb.sv \
                 $(CORE_RTL_DIR)/mosaic_pmp.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_nano_mcu_fe.sv \
                 $(CORE_RTL_DIR)/mosaic_tile_l0_bank.sv \
                 $(CORE_RTL_DIR)/mosaic_tile_l0.sv

RV64_O3_FLAGS := -O3 -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64 \
                 -mcmodel=medany -mno-relax -ffunction-sections -fdata-sections \
                 -ffreestanding -fno-builtin

WASM3_DIR    := fw/third_party/wasm3
WASM3_SRCS   := m3_core m3_env m3_module m3_parse m3_compile m3_code m3_exec m3_function m3_bind m3_info
WASM3_DEFS   := -Dd_m3HasFloat=0 -Dd_m3CodePageAlignSize=4096 \
                -Dd_m3MaxFunctionStackHeight=512 -Dd_m3VerboseErrorMessages=0 \
                -Dd_m3HasRefTypes=0 -Dd_m3HasMultiMemory=0 -Dd_m3HasMemory64=0 \
                -Dd_m3HasWideArithmetic=0 -Dd_m3HasAtomics=0 -Dd_m3HasExceptionHandling=0 \
                -Dd_m3HasTypedRefs=0 -Dd_m3HasGasMetering=0 -Dd_m3EnableValidation=0 \
                -Dd_m3MaxNativeStack=0

.PHONY: all payloads sim-1k-uoc sim-wasm3 sim-jerry sim-quickjs archive

all: sim-1k-uoc sim-wasm3 sim-jerry sim-quickjs archive

payloads: verify/js_bench/js_payloads.h

verify/js_bench/js_payloads.h: verify/js_bench/coremark.js verify/js_bench/dhrystone.js verify/js_bench/gen_js_payloads_h.py
	$(PYTHON) -B verify/js_bench/gen_js_payloads_h.py

build/v55_soc/bootrom_v55.hex: verify/fw_v55_bootrom.S
	@mkdir -p build/v55_soc
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -nostdlib -nostartfiles -Ttext=0x80000000 verify/fw_v55_bootrom.S -o build/v55_soc/bootrom_v55.elf
	$(RISCV_OBJCPY) -O binary build/v55_soc/bootrom_v55.elf build/v55_soc/bootrom_v55.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py build/v55_soc/bootrom_v55.bin $@ 2048

build/v55_js_bench/sim/sim_v55_1k_16m: build/v55_soc/bootrom_v55.hex verify/js_bench/tb_v55_js_bench.cpp
	@mkdir -p build/v55_js_bench/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module tang_console_138k_soc_top $(SOC_INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=2097152 \
	  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
	  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
	  '-GINIT_HEX="build/v55_soc/bootrom_v55.hex"' \
	  $(SOC_CANON_RTL) -f rtl/rtl_sources.f verify/js_bench/tb_v55_js_bench.cpp \
	  --Mdir build/v55_js_bench/sim -o sim_v55_1k_16m \
	  -CFLAGS "-O2 -std=c++17 -DSIM_UART_BAUD_DIV=16"

sim-1k-uoc: build/v55_soc/bootrom_v55.hex
	@mkdir -p build/v55_bench_1k
	$(MAKE) build/fw/cm_o3_bundle.o build/fw/dhry_o3_bundle.o
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -ffunction-sections -fdata-sections -ffreestanding -fno-builtin -nostdlib -nostartfiles \
	  -Wall -Wextra -Ifw/rtos -Ifw/rtos/bare_include -Ifw/thumb2 -Ifw/benchmarks \
	  -T verify/fw_v55_sv39_bench.ld verify/fw_v55_sv39_bench.S verify/fw_v55_sv39_bench.c \
	  fw/rtos/bare_libc.c build/fw/cm_o3_bundle.o build/fw/dhry_o3_bundle.o \
	  -Wl,--gc-sections -o build/v55_bench_1k/fw_v55_sv39_bench.elf
	$(RISCV_OBJCPY) -O binary build/v55_bench_1k/fw_v55_sv39_bench.elf build/v55_bench_1k/fw_v55_sv39_bench.bin
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module tang_console_138k_soc_top $(SOC_INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=524288 \
	  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
	  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
	  '-GINIT_HEX="build/v55_soc/bootrom_v55.hex"' \
	  $(SOC_CANON_RTL) -f rtl/rtl_sources.f verify/tb_v55_sv39_bench.cpp \
	  --Mdir build/v55_bench_1k/sim -o sim_v55_sv39_1k \
	  -CFLAGS "-O2 -std=c++17 -DSIM_UART_BAUD_DIV=16"
	./build/v55_bench_1k/sim/sim_v55_sv39_1k build/v55_bench_1k/fw_v55_sv39_bench.bin | tee build/v55_bench_1k/sv39_1k_uoc.log

sim-wasm3: build/v55_js_bench/sim/sim_v55_1k_16m
	@mkdir -p build/v55_js_bench/wasm3_objs
	@for s in $(WASM3_SRCS); do \
	  $(RISCV_GCC) $(RV64_O3_FLAGS) $(WASM3_DEFS) -Ifw/rtos/bare_include -I$(WASM3_DIR) \
	    -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	    -c $(WASM3_DIR)/$$s.c -o build/v55_js_bench/wasm3_objs/$$s.o || exit 1; \
	done
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -Ifw/rtos/bare_include -I$(WASM3_DIR) -Ifw/benchmarks \
	  -T verify/js_bench/fw_v55_js_bench.ld verify/fw_v55_sv39_bench.S \
	  verify/js_bench/fw_v55_wasm3_bench.c fw/rtos/bare_libc.c build/v55_js_bench/wasm3_objs/*.o \
	  -lgcc -Wl,--gc-sections -o build/v55_js_bench/fw_v55_wasm3_bench.elf
	$(RISCV_OBJCPY) -O binary build/v55_js_bench/fw_v55_wasm3_bench.elf build/v55_js_bench/fw_v55_wasm3_bench.bin
	./build/v55_js_bench/sim/sim_v55_1k_16m build/v55_js_bench/fw_v55_wasm3_bench.bin "[V55_WASM3_DONE]" 200000000 | tee build/v55_js_bench/wasm3_1k_uoc.log

sim-jerry: payloads build/v55_js_bench/sim/sim_v55_1k_16m
	$(PYTHON) $(JERRY_SRC)/tools/amalgam.py --jerry-core --jerry-math --output-dir $(JERRY_AMALG)
	$(RISCV_GCC) $(RV64_O3_FLAGS) -DJERRY_GLOBAL_HEAP_SIZE=128 -DJERRY_MEM_STATS=1 \
	  -DJERRY_ERROR_MESSAGES=0 -DJERRY_LOGGING=0 -DJERRY_LINE_INFO=0 -DNDEBUG \
	  -I$(JERRY_AMALG) -Iverify/js_bench/bare_compat -Ifw/rtos/bare_include \
	  -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	  -Wno-implicit-fallthrough -Wno-attributes \
	  -c $(JERRY_AMALG)/jerryscript.c -o build/v55_js_bench/jerryscript.o
	$(RISCV_GCC) $(RV64_O3_FLAGS) -DNDEBUG -I$(JERRY_AMALG) -Iverify/js_bench/bare_compat \
	  -Ifw/rtos/bare_include -Wno-unused-parameter -Wno-sign-compare \
	  -c $(JERRY_AMALG)/jerryscript-math.c -o build/v55_js_bench/jerryscript-math.o
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -Iverify/js_bench/bare_compat -Ifw/rtos/bare_include -I$(JERRY_AMALG) -Iverify/js_bench \
	  -T verify/js_bench/fw_v55_js_bench.ld verify/fw_v55_sv39_bench.S verify/js_bench/setjmp_rv64.S \
	  verify/js_bench/fw_v55_jerry_bench.c fw/rtos/bare_libc.c \
	  build/v55_js_bench/jerryscript.o build/v55_js_bench/jerryscript-math.o \
	  -lgcc -Wl,--gc-sections -o build/v55_js_bench/fw_v55_jerry_bench.elf
	$(RISCV_OBJCPY) -O binary build/v55_js_bench/fw_v55_jerry_bench.elf build/v55_js_bench/fw_v55_jerry_bench.bin
	./build/v55_js_bench/sim/sim_v55_1k_16m build/v55_js_bench/fw_v55_jerry_bench.bin "[V55_JS_BENCH_DONE]" 1500000000 400000000 | tee build/v55_js_bench/jerry_1k_uoc.log

sim-quickjs: payloads build/v55_js_bench/sim/sim_v55_1k_16m
	@mkdir -p build/v55_js_bench/qjs_objs
	@for s in cutils libunicode libregexp dtoa quickjs; do \
	  $(RISCV_GCC) $(RV64_O3_FLAGS) -DCONFIG_VERSION=\"2026-06-04\" -D_GNU_SOURCE -DNDEBUG \
	    -Iverify/js_bench/bare_compat -I$(QJS_SRC) -I$(JERRY_AMALG) -Ifw/rtos/bare_include \
	    -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	    -Wno-implicit-fallthrough -Wno-format -Wno-missing-field-initializers -Wno-unused-but-set-variable \
	    -c $(QJS_SRC)/$$s.c -o build/v55_js_bench/qjs_objs/$$s.o || exit 1; \
	done
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -Iverify/js_bench/bare_compat -I$(QJS_SRC) -I$(JERRY_AMALG) -Ifw/rtos/bare_include -Iverify/js_bench \
	  -T verify/js_bench/fw_v55_js_bench.ld verify/fw_v55_sv39_bench.S verify/js_bench/setjmp_rv64.S \
	  verify/js_bench/qjs_bare_shims.c verify/js_bench/fw_v55_qjs_bench.c \
	  build/v55_js_bench/qjs_objs/*.o build/v55_js_bench/jerryscript-math.o \
	  -lgcc -Wl,--gc-sections -o build/v55_js_bench/fw_v55_qjs_bench.elf
	$(RISCV_OBJCPY) -O binary build/v55_js_bench/fw_v55_qjs_bench.elf build/v55_js_bench/fw_v55_qjs_bench.bin
	./build/v55_js_bench/sim/sim_v55_1k_16m build/v55_js_bench/fw_v55_qjs_bench.bin "[V55_JS_BENCH_DONE]" 1500000000 400000000 | tee build/v55_js_bench/qjs_1k_uoc.log

archive:
	$(PYTHON) -B verify/js_bench/parse_and_archive.py
