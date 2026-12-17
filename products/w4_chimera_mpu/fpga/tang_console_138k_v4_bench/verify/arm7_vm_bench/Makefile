# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# verify/arm7_vm_bench/Makefile -- Build & Run Bare-Metal ARMv7-M / Thumb-2
# Software Interpreter VM (-O3, computed-goto) executing Exact Frozen Thumb-2
# CoreMark 1.0 & Dhrystone 2.2 on Frozen W1.5 v5.5 RTL (3c8a630a, 1024-UOC).
#
# Invoke from `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`:
#   make -f verify/arm7_vm_bench/Makefile all
# ============================================================================

BENCH_DIR       := $(abspath .)
VM_DIR          := $(BENCH_DIR)/verify/arm7_vm_bench
REPO_ROOT       := $(abspath ../../../..)
CORE_RTL_DIR    := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR    := $(REPO_ROOT)/rtl/common

OUT_DIR         ?= /tmp/w15_arm7_vm_build

VERILATOR       ?= verilator
RISCV_GCC       ?= riscv64-elf-gcc
RISCV_OBJCPY    ?= riscv64-elf-objcopy
RISCV_OBJDUMP   ?= riscv64-elf-objdump
RISCV_SIZE      ?= riscv64-elf-size
HOST_CC         ?= clang
PYTHON          ?= python3
BUILD_JOBS      ?= 8

# STRICT ISA RULE: W1.5 RV64IMACBF+Zicond (NO FP64 D extension -> strict lp64 soft-float!)
ARCH_FLAGS    := -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax
COMMON_CFLAGS := $(ARCH_FLAGS) -O3 -ffunction-sections -fdata-sections -ffreestanding -fno-builtin \
                 -DNDEBUG -Wall -Wextra -Werror \
                 -I$(VM_DIR) -I$(BENCH_DIR)/fw/rtos -I$(BENCH_DIR)/fw/rtos/bare_include \
                 -I$(BENCH_DIR)/fw/thumb2

LIBGCC := $(shell $(RISCV_GCC) $(ARCH_FLAGS) -print-libgcc-file-name)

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

.PHONY: all host-test firmware audit-isa sim-build sim-run archive clean

all: host-test sim-run archive

host-test:
	@mkdir -p $(OUT_DIR)
	$(HOST_CC) -O3 -Wall -Wextra -Werror -DHOST_STANDALONE \
	  $(VM_DIR)/thumb2_sw_vm.c -o $(OUT_DIR)/thumb2_vm_host
	$(OUT_DIR)/thumb2_vm_host \
	  $(BENCH_DIR)/fw/thumb2/t2_coremark.bin \
	  $(BENCH_DIR)/fw/thumb2/t2_dhrystone.bin

firmware:
	@mkdir -p $(OUT_DIR)/obj $(OUT_DIR)/bootrom
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -nostdlib -nostartfiles -Ttext=0x80000000 verify/fw_v55_bootrom.S -o $(OUT_DIR)/bootrom/bootrom_v55.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/bootrom/bootrom_v55.elf $(OUT_DIR)/bootrom/bootrom_v55.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py $(OUT_DIR)/bootrom/bootrom_v55.bin $(OUT_DIR)/bootrom/bootrom_v55.hex 2048
	$(RISCV_GCC) $(COMMON_CFLAGS) -c $(VM_DIR)/fw_v55_arm7_vm_bench.S -o $(OUT_DIR)/obj/start.o
	$(RISCV_GCC) $(COMMON_CFLAGS) -c $(VM_DIR)/thumb2_sw_vm.c -o $(OUT_DIR)/obj/thumb2_sw_vm.o
	$(RISCV_GCC) $(COMMON_CFLAGS) -c $(VM_DIR)/fw_v55_arm7_vm_bench.c -o $(OUT_DIR)/obj/fw_v55_arm7_vm_bench.o
	$(RISCV_GCC) $(ARCH_FLAGS) -O3 -ffunction-sections -fdata-sections -ffreestanding -fno-builtin \
	  -I$(BENCH_DIR)/fw/rtos -I$(BENCH_DIR)/fw/rtos/bare_include \
	  -c $(BENCH_DIR)/fw/rtos/bare_libc.c -o $(OUT_DIR)/obj/bare_libc.o
	$(RISCV_GCC) $(ARCH_FLAGS) -nostdlib -nostartfiles -Wl,--gc-sections \
	  -T $(VM_DIR)/fw_v55_arm7_vm_bench.ld \
	  $(OUT_DIR)/obj/start.o $(OUT_DIR)/obj/thumb2_sw_vm.o \
	  $(OUT_DIR)/obj/fw_v55_arm7_vm_bench.o $(OUT_DIR)/obj/bare_libc.o $(LIBGCC) \
	  -Wl,-Map=$(OUT_DIR)/fw_v55_arm7_vm_bench.map -o $(OUT_DIR)/fw_v55_arm7_vm_bench.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/fw_v55_arm7_vm_bench.elf $(OUT_DIR)/fw_v55_arm7_vm_bench.bin
	$(RISCV_SIZE) -A $(OUT_DIR)/fw_v55_arm7_vm_bench.elf
	$(RISCV_SIZE) $(OUT_DIR)/fw_v55_arm7_vm_bench.elf

audit-isa: firmware
	@echo "=== ISA AUDIT: Checking ZERO FP64 (D extension) instructions in fw_v55_arm7_vm_bench.elf ==="
	@FP64_HITS="$$($(RISCV_OBJDUMP) -d $(OUT_DIR)/fw_v55_arm7_vm_bench.elf | grep -E '\b(fld|fsd|c\.fld|c\.fsd|c\.fldsp|c\.fsdsp|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fsgnj.*\.d|fmin\.d|fmax\.d|feq\.d|flt\.d|fle\.d|fclass\.d|fcvt\.d\.|fcvt\..*\.d|fmv\.x\.d|fmv\.d\.x)\b' || true)"; \
	if [ -n "$$FP64_HITS" ]; then \
	  echo "FAIL: FP64 instructions detected!"; echo "$$FP64_HITS" | head -n 20; exit 1; \
	fi
	@echo "PASS: ZERO FP64 instructions in fw_v55_arm7_vm_bench.elf!"

sim-build: audit-isa
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module tang_console_138k_soc_top $(SOC_INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=524288 \
	  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
	  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
	  '-GINIT_HEX="$(OUT_DIR)/bootrom/bootrom_v55.hex"' \
	  $(SOC_CANON_RTL) -f rtl/rtl_sources.f $(VM_DIR)/tb_v55_arm7_vm_bench.cpp \
	  --Mdir $(OUT_DIR)/sim -o sim_v55_arm7_vm_bench \
	  -CFLAGS "-O3 -std=c++17 -DSIM_UART_BAUD_DIV=16"

sim-run: sim-build
	$(OUT_DIR)/sim/sim_v55_arm7_vm_bench $(OUT_DIR)/fw_v55_arm7_vm_bench.bin | tee $(OUT_DIR)/sim_v55_arm7_vm_bench.log

archive:
	$(PYTHON) -B $(VM_DIR)/parse_arm7_vm_results.py \
	  $(OUT_DIR)/sim_v55_arm7_vm_bench.log \
	  $(OUT_DIR)/fw_v55_arm7_vm_bench.elf \
	  $(OUT_DIR)/obj/thumb2_sw_vm.o \
	  $(VM_DIR)/v55_arm7_vm_results.json

clean:
	rm -rf $(OUT_DIR)
