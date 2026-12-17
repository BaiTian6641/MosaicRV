# SPDX-License-Identifier: Apache-2.0
# Standalone Reproducible Makefile for W1.5 v5.5 IoT Architectural Limit Suite
# (Frozen 3c8a630a RTL, 1024-entry 24 KiB UOC, RTL_EDITS = 0, FP64_INSNS = 0).
#
# Invoke from `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`:
#   make -f verify/iot_limit_bench/Makefile exp1-run
#   make -f verify/iot_limit_bench/Makefile exp2-run

BENCH_DIR       := $(abspath .)
IOT_DIR         := $(BENCH_DIR)/verify/iot_limit_bench
PY_DIR          := $(BENCH_DIR)/verify/py_bench
JS_DIR          := $(BENCH_DIR)/verify/js_bench
REPO_ROOT       := $(abspath ../../../..)
CORE_RTL_DIR    := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR    := $(REPO_ROOT)/rtl/common

EMBED_PACK      ?= /tmp/w15_py_src/embed_pack/micropython_embed
JERRY_AMALG     ?= /tmp/w15_js_src/jerry_amalgam
QJS_SRC         ?= /tmp/w15_js_src/quickjs
OUT_DIR         ?= /tmp/w15_iot_limit_build

VERILATOR       ?= verilator
RISCV_GCC       ?= riscv64-elf-gcc
RISCV_OBJCPY    ?= riscv64-elf-objcopy
RISCV_OBJDUMP   ?= riscv64-elf-objdump
RISCV_SIZE      ?= riscv64-elf-size
PYTHON          ?= /opt/homebrew/bin/python3
BUILD_JOBS      ?= 8

ARCH_FLAGS := -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax
RV64_O3    := $(ARCH_FLAGS) -O3 -ffunction-sections -fdata-sections -ffreestanding -fno-builtin -DNDEBUG
LIBGCC     := $(shell $(RISCV_GCC) $(ARCH_FLAGS) -print-libgcc-file-name)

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

FP64_RE := \b(fld|fsd|c\.fld|c\.fsd|c\.fldsp|c\.fsdsp|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fsgnj.*\.d|fmin\.d|fmax\.d|feq\.d|flt\.d|fle\.d|fclass\.d|fcvt\.d\.|fcvt\..*\.d|fmv\.x\.d|fmv\.d\.x)\b

.PHONY: all payloads rt-packs sim exp1-build exp1-run exp2-build exp2-run archive clean

all: exp1-run exp2-run archive

$(OUT_DIR)/iot_payloads.h: $(IOT_DIR)/iot_agent.py $(IOT_DIR)/iot_agent.js $(IOT_DIR)/gen_iot_payloads.py
	@mkdir -p $(OUT_DIR)
	$(PYTHON) -B $(IOT_DIR)/gen_iot_payloads.py $@

$(OUT_DIR)/rt_ctrl_payloads.h: $(IOT_DIR)/rt_ctrl_tick.py $(IOT_DIR)/gen_rt_ctrl_packs.py
	@mkdir -p $(OUT_DIR)
	$(PYTHON) -B $(IOT_DIR)/gen_rt_ctrl_packs.py $@

payloads: $(OUT_DIR)/iot_payloads.h
rt-packs: $(OUT_DIR)/rt_ctrl_payloads.h

$(OUT_DIR)/bootrom/bootrom_v55.hex: verify/fw_v55_bootrom.S
	@mkdir -p $(OUT_DIR)/bootrom
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -nostdlib -nostartfiles -Ttext=0x80000000 verify/fw_v55_bootrom.S -o $(OUT_DIR)/bootrom/bootrom_v55.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/bootrom/bootrom_v55.elf $(OUT_DIR)/bootrom/bootrom_v55.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py $(OUT_DIR)/bootrom/bootrom_v55.bin $@ 2048

$(OUT_DIR)/sim/sim_v55_iot_limit: $(OUT_DIR)/bootrom/bootrom_v55.hex $(IOT_DIR)/tb_v55_iot_limit.cpp
	@mkdir -p $(OUT_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module tang_console_138k_soc_top $(SOC_INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=2097152 \
	  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
	  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
	  '-GINIT_HEX="$(OUT_DIR)/bootrom/bootrom_v55.hex"' \
	  $(SOC_CANON_RTL) -f rtl/rtl_sources.f $(IOT_DIR)/tb_v55_iot_limit.cpp \
	  --Mdir $(OUT_DIR)/sim -o sim_v55_iot_limit \
	  -CFLAGS "-O3 -std=c++17 -DSIM_UART_BAUD_DIV=16"

sim: $(OUT_DIR)/sim/sim_v55_iot_limit

# ============================================================================
# Shared MicroPython core object library (compiled READ-ONLY from /tmp/w15_py_src)
# ============================================================================
MPY_CFLAGS := $(RV64_O3) -I$(PY_DIR) -I$(PY_DIR)/bare_compat -I$(BENCH_DIR)/fw/rtos \
              -I$(BENCH_DIR)/fw/rtos/bare_include -I$(EMBED_PACK) -I$(EMBED_PACK)/port -I$(OUT_DIR)

$(OUT_DIR)/mpy_core.a:
	@mkdir -p $(OUT_DIR)/mpy_objs
	@set -e; \
	MP_SRCS="$$(find $(EMBED_PACK)/py $(EMBED_PACK)/shared -name '*.c' | sort)"; \
	OBJS=""; \
	for src in $$MP_SRCS; do \
	  obj="$(OUT_DIR)/mpy_objs/$$(echo "$$src" | sed 's|/|_|g').o"; \
	  OBJS="$$OBJS $$obj"; \
	  if [ ! -f "$$obj" ] || [ "$$src" -nt "$$obj" ]; then \
	    $(RISCV_GCC) $(MPY_CFLAGS) -Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers -c "$$src" -o "$$obj" & \
	    while [ $$(jobs -r | wc -l) -ge $(BUILD_JOBS) ]; do sleep 0.05; done; \
	  fi; \
	done; \
	wait; \
	riscv64-elf-ar rcs $@ $$OBJS

# ============================================================================
# Experiment 1A: Unmodified MicroPython (48 KiB GC Heap)
# ============================================================================
$(OUT_DIR)/fw_v55_iot_mpy.bin: $(OUT_DIR)/mpy_core.a $(OUT_DIR)/iot_payloads.h $(IOT_DIR)/fw_v55_iot_mpy.c $(IOT_DIR)/iot_mpy_port.c $(IOT_DIR)/fw_v55_iot_start.S $(IOT_DIR)/fw_v55_iot_exp1.ld
	@mkdir -p $(OUT_DIR)/exp1_objs
	$(RISCV_GCC) $(MPY_CFLAGS) -c $(IOT_DIR)/fw_v55_iot_start.S -o $(OUT_DIR)/exp1_objs/start.o
	$(RISCV_GCC) $(MPY_CFLAGS) -Wall -Wextra -c $(IOT_DIR)/fw_v55_iot_mpy.c -o $(OUT_DIR)/exp1_objs/fw_mpy.o
	$(RISCV_GCC) $(MPY_CFLAGS) -Wall -Wextra -c $(IOT_DIR)/iot_mpy_port.c -o $(OUT_DIR)/exp1_objs/mpy_port.o
	$(RISCV_GCC) $(MPY_CFLAGS) -c $(BENCH_DIR)/fw/rtos/bare_libc.c -o $(OUT_DIR)/exp1_objs/bare_libc.o
	$(RISCV_GCC) $(ARCH_FLAGS) -nostdlib -nostartfiles -Wl,--gc-sections \
	  -T $(IOT_DIR)/fw_v55_iot_exp1.ld \
	  $(OUT_DIR)/exp1_objs/start.o $(OUT_DIR)/exp1_objs/fw_mpy.o $(OUT_DIR)/exp1_objs/mpy_port.o \
	  $(OUT_DIR)/exp1_objs/bare_libc.o $(OUT_DIR)/mpy_core.a $(LIBGCC) \
	  -o $(OUT_DIR)/fw_v55_iot_mpy.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/fw_v55_iot_mpy.elf $@
	$(RISCV_SIZE) $(OUT_DIR)/fw_v55_iot_mpy.elf
	@fp64=$$($(RISCV_OBJDUMP) -d $(OUT_DIR)/fw_v55_iot_mpy.elf | grep -E '$(FP64_RE)' | wc -l | tr -d ' '); \
	echo "[ISA AUDIT] fw_v55_iot_mpy.elf FP64_INSNS=$$fp64"; test "$$fp64" = "0"

# ============================================================================
# Experiment 1B: Unmodified JerryScript (48 KiB Heap)
# ============================================================================
$(OUT_DIR)/exp1_objs/jerryscript-math.o:
	@mkdir -p $(OUT_DIR)/exp1_objs
	$(RISCV_GCC) $(RV64_O3) -I$(JERRY_AMALG) -I$(JS_DIR)/bare_compat -Ifw/rtos/bare_include \
	  -Wno-unused-parameter -Wno-sign-compare -c $(JERRY_AMALG)/jerryscript-math.c -o $@

$(OUT_DIR)/exp1_objs/jerryscript_48k.o:
	@mkdir -p $(OUT_DIR)/exp1_objs
	$(RISCV_GCC) $(RV64_O3) -DJERRY_GLOBAL_HEAP_SIZE=48 -DJERRY_MEM_STATS=1 \
	  -DJERRY_ERROR_MESSAGES=0 -DJERRY_LOGGING=0 -DJERRY_LINE_INFO=0 \
	  -I$(JERRY_AMALG) -I$(JS_DIR)/bare_compat -Ifw/rtos/bare_include \
	  -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	  -Wno-implicit-fallthrough -Wno-attributes \
	  -c $(JERRY_AMALG)/jerryscript.c -o $@

$(OUT_DIR)/fw_v55_iot_jerry.bin: $(OUT_DIR)/exp1_objs/jerryscript_48k.o $(OUT_DIR)/exp1_objs/jerryscript-math.o $(OUT_DIR)/iot_payloads.h $(IOT_DIR)/fw_v55_iot_jerry.c $(IOT_DIR)/fw_v55_iot_start.S $(IOT_DIR)/fw_v55_iot_exp1.ld
	$(RISCV_GCC) $(RV64_O3) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -I$(JS_DIR)/bare_compat -Ifw/rtos/bare_include -I$(JERRY_AMALG) -I$(OUT_DIR) \
	  -T $(IOT_DIR)/fw_v55_iot_exp1.ld $(IOT_DIR)/fw_v55_iot_start.S $(JS_DIR)/setjmp_rv64.S \
	  $(IOT_DIR)/fw_v55_iot_jerry.c fw/rtos/bare_libc.c \
	  $(OUT_DIR)/exp1_objs/jerryscript_48k.o $(OUT_DIR)/exp1_objs/jerryscript-math.o \
	  $(LIBGCC) -Wl,--gc-sections -o $(OUT_DIR)/fw_v55_iot_jerry.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/fw_v55_iot_jerry.elf $@
	$(RISCV_SIZE) $(OUT_DIR)/fw_v55_iot_jerry.elf
	@fp64=$$($(RISCV_OBJDUMP) -d $(OUT_DIR)/fw_v55_iot_jerry.elf | grep -E '$(FP64_RE)' | wc -l | tr -d ' '); \
	echo "[ISA AUDIT] fw_v55_iot_jerry.elf FP64_INSNS=$$fp64"; test "$$fp64" = "0"

# ============================================================================
# Experiment 1C: Unmodified QuickJS (JS_SetGCThreshold=49152, -DDUMP_GC)
# ============================================================================
$(OUT_DIR)/qjs_core.a:
	@mkdir -p $(OUT_DIR)/qjs_objs
	@set -e; \
	for s in cutils libunicode libregexp dtoa quickjs; do \
	  $(RISCV_GCC) $(RV64_O3) -DCONFIG_VERSION=\"2026-06-04\" -D_GNU_SOURCE -DDUMP_GC \
	    -I$(JS_DIR)/bare_compat -I$(QJS_SRC) -I$(JERRY_AMALG) -Ifw/rtos/bare_include \
	    -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	    -Wno-implicit-fallthrough -Wno-format -Wno-missing-field-initializers -Wno-unused-but-set-variable \
	    -c $(QJS_SRC)/$$s.c -o $(OUT_DIR)/qjs_objs/$$s.o & \
	done; \
	wait; \
	riscv64-elf-ar rcs $@ $(OUT_DIR)/qjs_objs/*.o

$(OUT_DIR)/fw_v55_iot_qjs.bin: $(OUT_DIR)/qjs_core.a $(OUT_DIR)/exp1_objs/jerryscript-math.o $(OUT_DIR)/iot_payloads.h $(IOT_DIR)/fw_v55_iot_qjs.c $(IOT_DIR)/iot_qjs_shims.c $(IOT_DIR)/fw_v55_iot_start.S $(IOT_DIR)/fw_v55_iot_exp1.ld
	$(RISCV_GCC) $(RV64_O3) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -I$(JS_DIR)/bare_compat -I$(QJS_SRC) -I$(JERRY_AMALG) -Ifw/rtos/bare_include -I$(OUT_DIR) \
	  -T $(IOT_DIR)/fw_v55_iot_exp1.ld $(IOT_DIR)/fw_v55_iot_start.S $(JS_DIR)/setjmp_rv64.S \
	  $(IOT_DIR)/iot_qjs_shims.c $(IOT_DIR)/fw_v55_iot_qjs.c \
	  $(OUT_DIR)/qjs_core.a $(OUT_DIR)/exp1_objs/jerryscript-math.o \
	  $(LIBGCC) -Wl,--gc-sections -o $(OUT_DIR)/fw_v55_iot_qjs.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/fw_v55_iot_qjs.elf $@
	$(RISCV_SIZE) $(OUT_DIR)/fw_v55_iot_qjs.elf
	@fp64=$$($(RISCV_OBJDUMP) -d $(OUT_DIR)/fw_v55_iot_qjs.elf | grep -E '$(FP64_RE)' | wc -l | tr -d ' '); \
	echo "[ISA AUDIT] fw_v55_iot_qjs.elf FP64_INSNS=$$fp64"; test "$$fp64" = "0"

exp1-build: $(OUT_DIR)/fw_v55_iot_mpy.bin $(OUT_DIR)/fw_v55_iot_jerry.bin $(OUT_DIR)/fw_v55_iot_qjs.bin

exp1-run: sim exp1-build
	@echo "=== Running Experiment 1A: MicroPython (48 KiB GC Heap) ==="
	$(OUT_DIR)/sim/sim_v55_iot_limit $(OUT_DIR)/fw_v55_iot_mpy.bin "[V55_IOT_DONE]" 300000000 100000000 | tee $(OUT_DIR)/exp1_mpy.log
	@echo "=== Running Experiment 1B: JerryScript (48 KiB Heap) ==="
	$(OUT_DIR)/sim/sim_v55_iot_limit $(OUT_DIR)/fw_v55_iot_jerry.bin "[V55_IOT_DONE]" 600000000 400000000 | tee $(OUT_DIR)/exp1_jerry.log
	@echo "=== Running Experiment 1C: QuickJS (48 KiB GC Threshold) ==="
	$(OUT_DIR)/sim/sim_v55_iot_limit $(OUT_DIR)/fw_v55_iot_qjs.bin "[V55_IOT_DONE]" 300000000 100000000 | tee $(OUT_DIR)/exp1_qjs.log

# ============================================================================
# Experiment 2: Mixed-Criticality Preemption Proof (CLINT mtime IRQ -> Chimera)
# ============================================================================
$(OUT_DIR)/fw_v55_iot_preempt.bin: $(OUT_DIR)/mpy_core.a $(OUT_DIR)/iot_payloads.h $(OUT_DIR)/rt_ctrl_payloads.h $(IOT_DIR)/fw_v55_iot_preempt.S $(IOT_DIR)/fw_v55_iot_preempt.c $(IOT_DIR)/iot_mpy_port.c $(IOT_DIR)/fw_v55_iot_preempt.ld
	@mkdir -p $(OUT_DIR)/exp2_objs
	$(RISCV_GCC) $(MPY_CFLAGS) -c $(IOT_DIR)/fw_v55_iot_preempt.S -o $(OUT_DIR)/exp2_objs/preempt_s.o
	$(RISCV_GCC) $(MPY_CFLAGS) -Wall -Wextra -c $(IOT_DIR)/fw_v55_iot_preempt.c -o $(OUT_DIR)/exp2_objs/preempt_c.o
	$(RISCV_GCC) $(MPY_CFLAGS) -Wall -Wextra -c $(IOT_DIR)/iot_mpy_port.c -o $(OUT_DIR)/exp2_objs/mpy_port.o
	$(RISCV_GCC) $(MPY_CFLAGS) -c $(BENCH_DIR)/fw/rtos/bare_libc.c -o $(OUT_DIR)/exp2_objs/bare_libc.o
	$(RISCV_GCC) $(ARCH_FLAGS) -nostdlib -nostartfiles -Wl,--gc-sections \
	  -T $(IOT_DIR)/fw_v55_iot_preempt.ld \
	  $(OUT_DIR)/exp2_objs/preempt_s.o $(OUT_DIR)/exp2_objs/preempt_c.o $(OUT_DIR)/exp2_objs/mpy_port.o \
	  $(OUT_DIR)/exp2_objs/bare_libc.o $(OUT_DIR)/mpy_core.a $(LIBGCC) \
	  -o $(OUT_DIR)/fw_v55_iot_preempt.elf
	$(RISCV_OBJCPY) -O binary $(OUT_DIR)/fw_v55_iot_preempt.elf $@
	$(RISCV_SIZE) $(OUT_DIR)/fw_v55_iot_preempt.elf
	@fp64=$$($(RISCV_OBJDUMP) -d $(OUT_DIR)/fw_v55_iot_preempt.elf | grep -E '$(FP64_RE)' | wc -l | tr -d ' '); \
	echo "[ISA AUDIT] fw_v55_iot_preempt.elf FP64_INSNS=$$fp64"; test "$$fp64" = "0"

exp2-build: $(OUT_DIR)/fw_v55_iot_preempt.bin

exp2-run: sim exp2-build
	@echo "=== Running Experiment 2: Mixed-Criticality CLINT mtime Preemption Proof ==="
	$(OUT_DIR)/sim/sim_v55_iot_limit $(OUT_DIR)/fw_v55_iot_preempt.bin "[V55_PREEMPT_DONE]" 400000000 100000000 | tee $(OUT_DIR)/exp2_preempt.log

archive:
	$(PYTHON) -B $(IOT_DIR)/parse_and_archive.py

clean:
	rm -rf $(OUT_DIR)
