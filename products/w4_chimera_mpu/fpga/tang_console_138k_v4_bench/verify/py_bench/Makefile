# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# verify/py_bench/Makefile -- Build & Run Unmodified Upstream MicroPython
# (official ports/embed) executing Bit-Exact CoreMark 1.0 & Dhrystone 2.2
# on Frozen W1.5 (Lake Wingra) v5.5 RTL (3c8a630a, 1024-entry 24 KiB UOC).
#
# Invoke from `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`:
#   make -f verify/py_bench/Makefile all
# ============================================================================

BENCH_DIR       := $(abspath .)
PY_DIR          := $(BENCH_DIR)/verify/py_bench
REPO_ROOT       := $(abspath ../../../..)
CORE_RTL_DIR    := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR    := $(REPO_ROOT)/rtl/common

MICROPYTHON_TOP ?= /tmp/w15_py_src/micropython
EMBED_BUILD     ?= /tmp/w15_py_src/embed_build
EMBED_PACK      ?= /tmp/w15_py_src/embed_pack/micropython_embed
OUT_DIR         ?= /tmp/w15_py_src/build_v55

VERILATOR       ?= verilator
RISCV_GCC       ?= riscv64-elf-gcc
RISCV_OBJCPY    ?= riscv64-elf-objcopy
RISCV_OBJDUMP   ?= riscv64-elf-objdump
RISCV_SIZE      ?= riscv64-elf-size
PYTHON          ?= /opt/homebrew/bin/python3
BUILD_JOBS      ?= 8

# CRITICAL ISA RULE: W1.5 RV64IMACBF+Zicond (NO FP64 D extension -> strict lp64 soft-float!)
ARCH_FLAGS := -march=rv64imac_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax
COMMON_CFLAGS := $(ARCH_FLAGS) -O3 -ffunction-sections -fdata-sections -ffreestanding -fno-builtin \
                 -DNDEBUG -I$(PY_DIR) -I$(PY_DIR)/bare_compat -I$(BENCH_DIR)/fw/rtos \
                 -I$(BENCH_DIR)/fw/rtos/bare_include -I$(EMBED_PACK) -I$(EMBED_PACK)/port \
                 -I$(OUT_DIR)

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

.PHONY: all embed-pack payloads firmware audit-isa sim-build sim-run clean

all: sim-run

embed-pack:
	@if [ ! -f $(EMBED_PACK)/genhdr/qstrdefs.generated.h ]; then \
	  $(MAKE) -C $(PY_DIR) -f micropython_embed.mk \
	    MICROPYTHON_TOP=$(MICROPYTHON_TOP) BUILD=$(EMBED_BUILD) \
	    PACKAGE_DIR=$(EMBED_PACK) CC=$(RISCV_GCC); \
	fi

payloads:
	@mkdir -p $(OUT_DIR)
	$(PYTHON) -B $(PY_DIR)/gen_py_payloads.py $(OUT_DIR)/py_payloads.h

firmware: embed-pack payloads
	@mkdir -p $(OUT_DIR)/obj $(OUT_DIR)/bootrom
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -nostdlib -nostartfiles -Ttext=0x80000000 verify/fw_v55_bootrom.S -o $(OUT_DIR)/bootrom/bootrom_v55.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/bootrom/bootrom_v55.elf $(OUT_DIR)/bootrom/bootrom_v55.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py $(OUT_DIR)/bootrom/bootrom_v55.bin $(OUT_DIR)/bootrom/bootrom_v55.hex 2048
	@set -e; \
	MP_SRCS="$$(find $(EMBED_PACK)/py $(EMBED_PACK)/shared -name '*.c' | sort) $(EMBED_PACK)/port/embed_util.c"; \
	OBJS=""; \
	for src in $$MP_SRCS; do \
	  obj="$(OUT_DIR)/obj/$$(echo "$$src" | sed 's|/|_|g').o"; \
	  OBJS="$$OBJS $$obj"; \
	  if [ ! -f "$$obj" ] || [ "$$src" -nt "$$obj" ]; then \
	    $(RISCV_GCC) $(COMMON_CFLAGS) -Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers -c "$$src" -o "$$obj" & \
	    while [ $$(jobs -r | wc -l) -ge $(BUILD_JOBS) ]; do sleep 0.05; done; \
	  fi; \
	done; \
	wait; \
	$(RISCV_GCC) $(COMMON_CFLAGS) -c $(PY_DIR)/fw_v55_py_bench.S -o $(OUT_DIR)/obj/start.o; \
	$(RISCV_GCC) $(COMMON_CFLAGS) -Wall -Wextra -c $(PY_DIR)/fw_v55_py_bench.c -o $(OUT_DIR)/obj/fw_v55_py_bench.o; \
	$(RISCV_GCC) $(COMMON_CFLAGS) -Wall -Wextra -c $(PY_DIR)/mphalport_w15.c -o $(OUT_DIR)/obj/mphalport_w15.o; \
	$(RISCV_GCC) $(COMMON_CFLAGS) -c $(BENCH_DIR)/fw/rtos/bare_libc.c -o $(OUT_DIR)/obj/bare_libc.o; \
	$(RISCV_GCC) $(ARCH_FLAGS) -nostdlib -nostartfiles -Wl,--gc-sections \
	  -T $(PY_DIR)/fw_v55_py_bench.ld \
	  $(OUT_DIR)/obj/start.o $(OUT_DIR)/obj/fw_v55_py_bench.o $(OUT_DIR)/obj/mphalport_w15.o \
	  $(OUT_DIR)/obj/bare_libc.o $$OBJS $(LIBGCC) \
	  -Wl,-Map=$(OUT_DIR)/fw_v55_py_bench.map -o $(OUT_DIR)/fw_v55_py_bench.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/fw_v55_py_bench.elf $(OUT_DIR)/fw_v55_py_bench.bin
	$(RISCV_SIZE) -A $(OUT_DIR)/fw_v55_py_bench.elf
	$(RISCV_SIZE) $(OUT_DIR)/fw_v55_py_bench.elf

audit-isa: firmware
	@echo "=== ISA AUDIT: Checking ZERO FP64 (D extension) instructions in fw_v55_py_bench.elf ==="
	@FP64_HITS="$$($(RISCV_OBJDUMP) -d $(OUT_DIR)/fw_v55_py_bench.elf | grep -E '\b(fld|fsd|c\.fld|c\.fsd|c\.fldsp|c\.fsdsp|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fsgnj.*\.d|fmin\.d|fmax\.d|feq\.d|flt\.d|fle\.d|fclass\.d|fcvt\.d\.|fcvt\..*\.d|fmv\.x\.d|fmv\.d\.x)\b' || true)"; \
	if [ -n "$$FP64_HITS" ]; then \
	  echo "FAIL: FP64 instructions detected!"; echo "$$FP64_HITS" | head -n 20; exit 1; \
	fi
	@echo "PASS: ZERO FP64 instructions in fw_v55_py_bench.elf!"

sim-build: audit-isa
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module tang_console_138k_soc_top $(SOC_INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=524288 \
	  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
	  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
	  '-GINIT_HEX="$(OUT_DIR)/bootrom/bootrom_v55.hex"' \
	  $(SOC_CANON_RTL) -f rtl/rtl_sources.f $(PY_DIR)/tb_v55_py_bench.cpp \
	  --Mdir $(OUT_DIR)/sim -o sim_v55_py_bench \
	  -CFLAGS "-O3 -std=c++17 -DSIM_UART_BAUD_DIV=16"

sim-run: sim-build
	$(OUT_DIR)/sim/sim_v55_py_bench $(OUT_DIR)/fw_v55_py_bench.bin | tee $(OUT_DIR)/sim_v55_py_bench.log

clean:
	rm -rf $(OUT_DIR)
