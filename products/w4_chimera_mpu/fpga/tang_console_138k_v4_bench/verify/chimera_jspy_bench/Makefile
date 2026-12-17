# SPDX-License-Identifier: Apache-2.0
# Reproducible Standalone Makefile for W1.5 v5.5 Chimera-Nano HW JS/TS & Python
# 4-Engine Benchmark Suite on Frozen 3c8a630a RTL (1024-UOC 24 KiB, Bare + Sv39).
#
# Invoke from `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`:
#   make -f verify/chimera_jspy_bench/Makefile all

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

BENCH_DIR := verify/chimera_jspy_bench
BUILD_DIR := build/v55_chimera_jspy

.PHONY: all payloads fw sim run archive clean

all: run archive

payloads: $(BENCH_DIR)/chimera_jspy_payloads.h

$(BENCH_DIR)/coremark_as.wasm $(BENCH_DIR)/dhrystone_as.wasm $(BENCH_DIR)/as_wasm_meta.json: \
    $(BENCH_DIR)/coremark_as.ts $(BENCH_DIR)/dhrystone_as.ts $(BENCH_DIR)/build_as_wasm.py
	$(PYTHON) -B $(BENCH_DIR)/build_as_wasm.py

$(BENCH_DIR)/coremark_py.wasm $(BENCH_DIR)/dhrystone_py.wasm $(BENCH_DIR)/coremark_mpy.mpyn $(BENCH_DIR)/dhrystone_mpy.mpyn $(BENCH_DIR)/py_chimera_meta.json: \
    $(BENCH_DIR)/coremark_typed.py $(BENCH_DIR)/dhrystone_typed.py $(BENCH_DIR)/py2chimera.py $(BENCH_DIR)/chimera_isa_specs.py
	$(PYTHON) -B $(BENCH_DIR)/py2chimera.py

$(BENCH_DIR)/chimera_jspy_payloads.h $(BENCH_DIR)/packs_meta.json: \
    $(BENCH_DIR)/coremark_as.wasm $(BENCH_DIR)/dhrystone_as.wasm \
    $(BENCH_DIR)/coremark_py.wasm $(BENCH_DIR)/dhrystone_py.wasm \
    $(BENCH_DIR)/coremark_mpy.mpyn $(BENCH_DIR)/dhrystone_mpy.mpyn \
    $(BENCH_DIR)/gen_chimera_packs.py $(BENCH_DIR)/chimera_isa_specs.py
	$(PYTHON) -B $(BENCH_DIR)/gen_chimera_packs.py

build/v55_soc/bootrom_v55.hex: verify/fw_v55_bootrom.S
	@mkdir -p build/v55_soc
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -nostdlib -nostartfiles -Ttext=0x80000000 verify/fw_v55_bootrom.S -o build/v55_soc/bootrom_v55.elf
	$(RISCV_OBJCPY) -O binary build/v55_soc/bootrom_v55.elf build/v55_soc/bootrom_v55.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py build/v55_soc/bootrom_v55.bin $@ 2048

$(BUILD_DIR)/sim/sim_v55_chimera_jspy: build/v55_soc/bootrom_v55.hex $(BENCH_DIR)/tb_v55_chimera_jspy.cpp
	@mkdir -p $(BUILD_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module tang_console_138k_soc_top $(SOC_INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=2097152 \
	  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
	  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
	  '-GINIT_HEX="build/v55_soc/bootrom_v55.hex"' \
	  $(SOC_CANON_RTL) -f rtl/rtl_sources.f $(BENCH_DIR)/tb_v55_chimera_jspy.cpp \
	  --Mdir $(BUILD_DIR)/sim -o sim_v55_chimera_jspy \
	  -CFLAGS "-O2 -std=c++17 -DSIM_UART_BAUD_DIV=16"

$(BUILD_DIR)/fw_v55_chimera_jspy.bin: $(BENCH_DIR)/chimera_jspy_payloads.h $(BENCH_DIR)/fw_v55_chimera_jspy.c $(BENCH_DIR)/fw_v55_chimera_jspy.S $(BENCH_DIR)/fw_v55_chimera_jspy.ld
	@mkdir -p $(BUILD_DIR)
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra \
	  -Ifw/rtos -Ifw/rtos/bare_include -Ifw/wasm_3d -Ifw/thumb2 -I$(BENCH_DIR) \
	  -T $(BENCH_DIR)/fw_v55_chimera_jspy.ld \
	  $(BENCH_DIR)/fw_v55_chimera_jspy.S $(BENCH_DIR)/fw_v55_chimera_jspy.c fw/rtos/bare_libc.c \
	  -Wl,--gc-sections -o $(BUILD_DIR)/fw_v55_chimera_jspy.elf
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw_v55_chimera_jspy.elf $@
	$(RISCV_SIZE) $(BUILD_DIR)/fw_v55_chimera_jspy.elf
	@fp64=$$($(RISCV_OBJDMP) -d $(BUILD_DIR)/fw_v55_chimera_jspy.elf | grep -E '\b(fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fcvt\..*\.d|fcvt\.d\.|feq\.d|flt\.d|fle\.d|fsgnj.*\.d|fmv\.x\.d|fmv\.d\.x|fmin\.d|fmax\.d|fclass\.d)\b' | wc -l | tr -d ' '); \
	echo "[ISA AUDIT] fw_v55_chimera_jspy.elf FP64_INSNS=$$fp64"; \
	test "$$fp64" = "0"

fw: $(BUILD_DIR)/fw_v55_chimera_jspy.bin

sim: $(BUILD_DIR)/sim/sim_v55_chimera_jspy

run: $(BUILD_DIR)/sim/sim_v55_chimera_jspy $(BUILD_DIR)/fw_v55_chimera_jspy.bin
	$(BUILD_DIR)/sim/sim_v55_chimera_jspy $(BUILD_DIR)/fw_v55_chimera_jspy.bin "[V55_JSPY_DONE]" 300000000 | tee $(BUILD_DIR)/uart_chimera_jspy.log

archive: $(BUILD_DIR)/uart_chimera_jspy.log $(BENCH_DIR)/parse_and_archive.py
	$(PYTHON) -B $(BENCH_DIR)/parse_and_archive.py $(BUILD_DIR)/uart_chimera_jspy.log $(BUILD_DIR)/fw_v55_chimera_jspy.elf

clean:
	rm -rf $(BUILD_DIR)
