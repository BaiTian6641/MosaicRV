# SPDX-License-Identifier: Apache-2.0
# Standalone Reproducible Makefile for W1.5 v5.5 200-Tick WCET & GC Pause
# Benchmark Suite on Frozen 3c8a630a RTL (1024-UOC 24 KiB, L2_LAT=5, RTL_EDITS=0).
#
# Invoke from `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/`:
#   make -f verify/wcet_gc_bench/Makefile all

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
EMBED_PACK   ?= /tmp/w15_py_src/embed_pack/micropython_embed
MPY_CACHED_O ?= /tmp/w15_py_src/build_v55/obj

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

ARCH_FLAGS    := -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax
RV64_O3_FLAGS := -O3 $(ARCH_FLAGS) -ffunction-sections -fdata-sections -ffreestanding -fno-builtin
LIBGCC        := $(shell $(RISCV_GCC) $(ARCH_FLAGS) -print-libgcc-file-name)

WASM3_DIR    := fw/third_party/wasm3
WASM3_SRCS   := m3_core m3_env m3_module m3_parse m3_compile m3_code m3_exec m3_function m3_bind m3_info
WASM3_DEFS   := -Dd_m3HasFloat=0 -Dd_m3CodePageAlignSize=4096 \
                -Dd_m3MaxFunctionStackHeight=512 -Dd_m3VerboseErrorMessages=0 \
                -Dd_m3HasRefTypes=0 -Dd_m3HasMultiMemory=0 -Dd_m3HasMemory64=0 \
                -Dd_m3HasWideArithmetic=0 -Dd_m3HasAtomics=0 -Dd_m3HasExceptionHandling=0 \
                -Dd_m3HasTypedRefs=0 -Dd_m3HasGasMetering=0 -Dd_m3EnableValidation=0 \
                -Dd_m3MaxNativeStack=0

BENCH_DIR := verify/wcet_gc_bench
BUILD_DIR := build/v55_wcet_gc

FP64_GREP := '\b(fld|fsd|c\.fld|c\.fsd|c\.fldsp|c\.fsdsp|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fcvt\..*\.d|fcvt\.d\.|feq\.d|flt\.d|fle\.d|fsgnj.*\.d|fmv\.x\.d|fmv\.d\.x|fmin\.d|fmax\.d|fclass\.d)\b'

.PHONY: all payloads sim fws audit-isa run archive clean

all: run archive

payloads: $(BENCH_DIR)/wcet_chimera_payloads.h $(BENCH_DIR)/wcet_js_payloads.h $(BENCH_DIR)/wcet_py_payloads.h

$(BENCH_DIR)/wcet_chimera_payloads.h $(BENCH_DIR)/wcet_js_payloads.h $(BENCH_DIR)/wcet_py_payloads.h: \
    $(BENCH_DIR)/ctrl_tick_kernel.h $(BENCH_DIR)/ctrl_tick_c.c $(BENCH_DIR)/ctrl_tick_as.ts \
    $(BENCH_DIR)/ctrl_tick_typed.py $(BENCH_DIR)/ctrl_tick_js_alloc_disciplined.js \
    $(BENCH_DIR)/ctrl_tick_js_idiomatic_acyclic.js $(BENCH_DIR)/ctrl_tick_js_idiomatic_cyclic.js \
    $(BENCH_DIR)/ctrl_tick_py_alloc_disciplined.py $(BENCH_DIR)/ctrl_tick_py_idiomatic_telemetry.py \
    $(BENCH_DIR)/build_payloads.py
	$(PYTHON) -B $(BENCH_DIR)/build_payloads.py

build/v55_soc/bootrom_v55.hex: verify/fw_v55_bootrom.S
	@mkdir -p build/v55_soc
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -nostdlib -nostartfiles -Ttext=0x80000000 verify/fw_v55_bootrom.S -o build/v55_soc/bootrom_v55.elf
	$(RISCV_OBJCPY) -O binary build/v55_soc/bootrom_v55.elf build/v55_soc/bootrom_v55.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py build/v55_soc/bootrom_v55.bin $@ 2048

$(BUILD_DIR)/sim/sim_v55_wcet_gc: build/v55_soc/bootrom_v55.hex $(BENCH_DIR)/tb_v55_wcet_gc.cpp
	@mkdir -p $(BUILD_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module tang_console_138k_soc_top $(SOC_INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=2097152 \
	  -GSIM_DDR_LATENCY=1 -GBSRAM_UOC_EN=1 -GBSRAM_UOC_ENTRIES=1024 \
	  -GOPT1_AGU_EN=1 -GOPT2_FILLOPT_EN=1 -GOPT3_RESCHED_EN=1 -GOPT4_FRAME_EN=1 -GOPT5_TRACE_UOC_EN=1 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 \
	  '-GINIT_HEX="build/v55_soc/bootrom_v55.hex"' \
	  $(SOC_CANON_RTL) -f rtl/rtl_sources.f $(BENCH_DIR)/tb_v55_wcet_gc.cpp \
	  --Mdir $(BUILD_DIR)/sim -o sim_v55_wcet_gc \
	  -CFLAGS "-O3 -std=c++17 -DSIM_UART_BAUD_DIV=16"

sim: $(BUILD_DIR)/sim/sim_v55_wcet_gc

# 1. Group 1 (Zero-GC Native + 5 Chimera-Nano HW) + Group 3 (I16 WDT)
$(BUILD_DIR)/fw_v55_wcet_chimera.bin: payloads $(BENCH_DIR)/fw_v55_wcet_chimera.c $(BENCH_DIR)/fw_v55_wcet_chimera.S $(BENCH_DIR)/fw_v55_wcet_chimera.ld
	@mkdir -p $(BUILD_DIR)
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra \
	  -Ifw/rtos -Ifw/rtos/bare_include -Ifw/wasm_3d -I$(BENCH_DIR) \
	  -T $(BENCH_DIR)/fw_v55_wcet_chimera.ld \
	  $(BENCH_DIR)/fw_v55_wcet_chimera.S $(BENCH_DIR)/fw_v55_wcet_chimera.c fw/rtos/bare_libc.c \
	  -Wl,--gc-sections -o $(BUILD_DIR)/fw_v55_wcet_chimera.elf
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw_v55_wcet_chimera.elf $@

# 2. Group 2: SW wasm3 (-O3)
$(BUILD_DIR)/fw_v55_wcet_wasm3.bin: payloads $(BENCH_DIR)/fw_v55_wcet_wasm3.c
	@mkdir -p $(BUILD_DIR)/wasm3_objs
	@for s in $(WASM3_SRCS); do \
	  if [ ! -f $(BUILD_DIR)/wasm3_objs/$$s.o ]; then \
	    $(RISCV_GCC) $(RV64_O3_FLAGS) $(WASM3_DEFS) -Ifw/rtos/bare_include -I$(WASM3_DIR) \
	      -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	      -c $(WASM3_DIR)/$$s.c -o $(BUILD_DIR)/wasm3_objs/$$s.o || exit 1; \
	  fi; \
	done
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -Ifw/rtos/bare_include -I$(WASM3_DIR) -I$(BENCH_DIR) \
	  -T verify/js_bench/fw_v55_js_bench.ld verify/fw_v55_sv39_bench.S \
	  $(BENCH_DIR)/fw_v55_wcet_wasm3.c fw/rtos/bare_libc.c $(BUILD_DIR)/wasm3_objs/*.o \
	  $(LIBGCC) -Wl,--gc-sections -o $(BUILD_DIR)/fw_v55_wcet_wasm3.elf
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw_v55_wcet_wasm3.elf $@

# 3. Group 2: SW MicroPython 1.30 (ports/embed, 32 KiB GC heap, --wrap=gc_collect)
$(BUILD_DIR)/fw_v55_wcet_mpy.bin: payloads $(BENCH_DIR)/fw_v55_wcet_mpy.c
	@mkdir -p $(BUILD_DIR)/mpy_objs
	@MP_CFLAGS="$(RV64_O3_FLAGS) -DNDEBUG -Iverify/py_bench -Iverify/py_bench/bare_compat -Ifw/rtos -Ifw/rtos/bare_include -I$(EMBED_PACK) -I$(EMBED_PACK)/port -I$(BENCH_DIR)"; \
	$(RISCV_GCC) $$MP_CFLAGS -c verify/py_bench/fw_v55_py_bench.S -o $(BUILD_DIR)/mpy_objs/start.o; \
	$(RISCV_GCC) $$MP_CFLAGS -Wall -Wextra -c $(BENCH_DIR)/fw_v55_wcet_mpy.c -o $(BUILD_DIR)/mpy_objs/fw_v55_wcet_mpy.o; \
	$(RISCV_GCC) $$MP_CFLAGS -Wall -Wextra -c verify/py_bench/mphalport_w15.c -o $(BUILD_DIR)/mpy_objs/mphalport_w15.o; \
	$(RISCV_GCC) $$MP_CFLAGS -c fw/rtos/bare_libc.c -o $(BUILD_DIR)/mpy_objs/bare_libc.o; \
	MP_OBJS=$$(ls $(MPY_CACHED_O)/_tmp_w15_py_src_embed_pack_*.o 2>/dev/null); \
	if [ -z "$$MP_OBJS" ]; then \
	  MP_SRCS="$$(find $(EMBED_PACK)/py $(EMBED_PACK)/shared -name '*.c' | sort) $(EMBED_PACK)/port/embed_util.c"; \
	  for src in $$MP_SRCS; do \
	    obj="$(BUILD_DIR)/mpy_objs/$$(echo "$$src" | sed 's|/|_|g').o"; \
	    MP_OBJS="$$MP_OBJS $$obj"; \
	    if [ ! -f "$$obj" ]; then \
	      $(RISCV_GCC) $$MP_CFLAGS -Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers -c "$$src" -o "$$obj" & \
	      while [ $$(jobs -r | wc -l) -ge $(BUILD_JOBS) ]; do sleep 0.05; done; \
	    fi; \
	  done; wait; \
	fi; \
	$(RISCV_GCC) $(ARCH_FLAGS) -nostdlib -nostartfiles -Wl,--gc-sections -Wl,--wrap=gc_collect \
	  -T verify/py_bench/fw_v55_py_bench.ld \
	  $(BUILD_DIR)/mpy_objs/start.o $(BUILD_DIR)/mpy_objs/fw_v55_wcet_mpy.o \
	  $(BUILD_DIR)/mpy_objs/mphalport_w15.o $(BUILD_DIR)/mpy_objs/bare_libc.o \
	  $$MP_OBJS $(LIBGCC) -o $(BUILD_DIR)/fw_v55_wcet_mpy.elf
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw_v55_wcet_mpy.elf $@

# 4. Group 2: SW JerryScript (-O3, 32 KiB heap)
$(BUILD_DIR)/fw_v55_wcet_jerry.bin: payloads $(BENCH_DIR)/fw_v55_wcet_jerry.c
	@mkdir -p $(BUILD_DIR)/js_objs
	@if [ ! -f $(BUILD_DIR)/js_objs/jerryscript_32k.o ]; then \
	  $(RISCV_GCC) $(RV64_O3_FLAGS) -DJERRY_GLOBAL_HEAP_SIZE=32 -DJERRY_MEM_STATS=1 \
	    -DJERRY_ERROR_MESSAGES=0 -DJERRY_LOGGING=0 -DJERRY_LINE_INFO=0 -DNDEBUG \
	    -I$(JERRY_AMALG) -Iverify/js_bench/bare_compat -Ifw/rtos/bare_include \
	    -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	    -Wno-implicit-fallthrough -Wno-attributes \
	    -c $(JERRY_AMALG)/jerryscript.c -o $(BUILD_DIR)/js_objs/jerryscript_32k.o; \
	fi
	@if [ ! -f $(BUILD_DIR)/js_objs/jerryscript-math.o ]; then \
	  $(RISCV_GCC) $(RV64_O3_FLAGS) -DNDEBUG -I$(JERRY_AMALG) -Iverify/js_bench/bare_compat \
	    -Ifw/rtos/bare_include -Wno-unused-parameter -Wno-sign-compare \
	    -c $(JERRY_AMALG)/jerryscript-math.c -o $(BUILD_DIR)/js_objs/jerryscript-math.o; \
	fi
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -Iverify/js_bench/bare_compat -Ifw/rtos/bare_include -I$(JERRY_AMALG) -I$(BENCH_DIR) \
	  -T verify/js_bench/fw_v55_js_bench.ld verify/fw_v55_sv39_bench.S verify/js_bench/setjmp_rv64.S \
	  $(BENCH_DIR)/fw_v55_wcet_jerry.c fw/rtos/bare_libc.c \
	  $(BUILD_DIR)/js_objs/jerryscript_32k.o $(BUILD_DIR)/js_objs/jerryscript-math.o \
	  $(LIBGCC) -Wl,--gc-sections -o $(BUILD_DIR)/fw_v55_wcet_jerry.elf
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw_v55_wcet_jerry.elf $@

# 5. Group 2: SW QuickJS (-O3, JS_SetGCThreshold(rt, 32768))
$(BUILD_DIR)/fw_v55_wcet_qjs.bin: payloads $(BENCH_DIR)/fw_v55_wcet_qjs.c $(BUILD_DIR)/fw_v55_wcet_jerry.bin
	@mkdir -p $(BUILD_DIR)/qjs_objs
	@for s in cutils libunicode libregexp dtoa quickjs; do \
	  if [ ! -f $(BUILD_DIR)/qjs_objs/$$s.o ]; then \
	    $(RISCV_GCC) $(RV64_O3_FLAGS) -DCONFIG_VERSION=\"2026-06-04\" -D_GNU_SOURCE -DNDEBUG \
	      -Iverify/js_bench/bare_compat -I$(QJS_SRC) -I$(JERRY_AMALG) -Ifw/rtos/bare_include \
	      -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
	      -Wno-implicit-fallthrough -Wno-format -Wno-missing-field-initializers -Wno-unused-but-set-variable \
	      -c $(QJS_SRC)/$$s.c -o $(BUILD_DIR)/qjs_objs/$$s.o || exit 1; \
	  fi; \
	done
	$(RISCV_GCC) $(RV64_O3_FLAGS) -nostdlib -nostartfiles -Wall -Wextra -Wno-unused-parameter \
	  -Ifw/rtos -Iverify/js_bench/bare_compat -I$(QJS_SRC) -I$(JERRY_AMALG) -Ifw/rtos/bare_include -I$(BENCH_DIR) \
	  -T verify/js_bench/fw_v55_js_bench.ld verify/fw_v55_sv39_bench.S verify/js_bench/setjmp_rv64.S \
	  verify/js_bench/qjs_bare_shims.c $(BENCH_DIR)/fw_v55_wcet_qjs.c \
	  $(BUILD_DIR)/qjs_objs/*.o $(BUILD_DIR)/js_objs/jerryscript-math.o \
	  $(LIBGCC) -Wl,--gc-sections -o $(BUILD_DIR)/fw_v55_wcet_qjs.elf
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw_v55_wcet_qjs.elf $@

fws: $(BUILD_DIR)/fw_v55_wcet_chimera.bin $(BUILD_DIR)/fw_v55_wcet_wasm3.bin \
     $(BUILD_DIR)/fw_v55_wcet_mpy.bin $(BUILD_DIR)/fw_v55_wcet_jerry.bin $(BUILD_DIR)/fw_v55_wcet_qjs.bin

audit-isa: fws
	@set -e; \
	for elf in fw_v55_wcet_chimera.elf fw_v55_wcet_wasm3.elf fw_v55_wcet_mpy.elf fw_v55_wcet_jerry.elf fw_v55_wcet_qjs.elf; do \
	  fp64=$$($(RISCV_OBJDMP) -d $(BUILD_DIR)/$$elf | grep -E $(FP64_GREP) | wc -l | tr -d ' '); \
	  echo "[ISA AUDIT] $$elf FP64_INSNS=$$fp64"; \
	  test "$$fp64" = "0"; \
	done

run: sim audit-isa
	$(BUILD_DIR)/sim/sim_v55_wcet_gc $(BUILD_DIR)/fw_v55_wcet_chimera.bin "[WCET_DONE]" 200000000 50000000 | tee $(BUILD_DIR)/uart_chimera.log
	$(BUILD_DIR)/sim/sim_v55_wcet_gc $(BUILD_DIR)/fw_v55_wcet_wasm3.bin   "[WCET_DONE]" 200000000 50000000 | tee $(BUILD_DIR)/uart_wasm3.log
	$(BUILD_DIR)/sim/sim_v55_wcet_gc $(BUILD_DIR)/fw_v55_wcet_mpy.bin     "[WCET_DONE]" 400000000 80000000 | tee $(BUILD_DIR)/uart_mpy.log
	$(BUILD_DIR)/sim/sim_v55_wcet_gc $(BUILD_DIR)/fw_v55_wcet_jerry.bin   "[WCET_DONE]" 1000000000 200000000 | tee $(BUILD_DIR)/uart_jerry.log
	$(BUILD_DIR)/sim/sim_v55_wcet_gc $(BUILD_DIR)/fw_v55_wcet_qjs.bin     "[WCET_DONE]" 400000000 100000000 | tee $(BUILD_DIR)/uart_qjs.log

archive: $(BENCH_DIR)/parse_and_archive.py
	$(PYTHON) -B $(BENCH_DIR)/parse_and_archive.py $(BUILD_DIR)

clean:
	rm -rf $(BUILD_DIR)
