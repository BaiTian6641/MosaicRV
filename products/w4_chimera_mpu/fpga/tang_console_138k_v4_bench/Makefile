# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) v4 Benchmark Suite
# Modular 3-Layer RTL + FreeRTOS-Kernel (MIT) + wasm3 (MIT) + CoreMark/Dhrystone
# 4-Way Cross-ISA + Real 4-Combo Cache Stress + 6-Attack Security + GBA Wasm
# ============================================================================

REPO_ROOT    := $(abspath ../../../..)
CORE_RTL_DIR := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR := $(REPO_ROOT)/rtl/common
CM_DIR       := $(REPO_ROOT)/tests/benchmarks/vendor/coremark
DHRY_DIR     := $(REPO_ROOT)/tests/benchmarks/vendor/dhrystone
WPORT_DIR    := $(REPO_ROOT)/tests/benchmarks/wasm/port
BUILD_DIR    := build

VERILATOR    ?= verilator
PYTHON       ?= python3
RISCV_GCC    ?= riscv64-elf-gcc
RISCV_LD     ?= riscv64-elf-ld
RISCV_OBJCPY ?= riscv64-elf-objcopy
RISCV_SIZE   ?= riscv64-elf-size
BUILD_JOBS   ?= 8
SIM_BAUD_DIV ?= 16

INC_FLAGS    := -Iconfig -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) -Irtl -Irtl/mcu_core -Irtl/mem -Irtl/soc

CANON_RTL    := $(CORE_RTL_DIR)/mosaic_pkg.sv \
                $(COMM_RTL_DIR)/mosaic_icg.sv \
                $(CORE_RTL_DIR)/mosaic_decoder.sv \
                $(CORE_RTL_DIR)/mosaic_alu.sv \
                $(CORE_RTL_DIR)/mosaic_branch_cmp.sv \
                $(CORE_RTL_DIR)/mosaic_branch_target.sv \
                $(CORE_RTL_DIR)/mosaic_muldiv.sv \
                $(CORE_RTL_DIR)/mosaic_amo_alu.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_nano_mcu_fe.sv \
                $(CORE_RTL_DIR)/mosaic_tile_l0_bank.sv \
                $(CORE_RTL_DIR)/mosaic_tile_l0.sv

DEMO_RTL     := $(shell grep -v '^\#' rtl/rtl_sources.f | grep -v '^[[:space:]]*$$')

FRTOS_DIR    := fw/third_party/FreeRTOS-Kernel
FRTOS_PORT   := $(FRTOS_DIR)/portable/GCC/RISC-V
FRTOS_INC    := -Ifw/rtos -I$(FRTOS_DIR)/include -I$(FRTOS_PORT)

FRTOS_C_SRCS := $(FRTOS_DIR)/tasks.c \
                $(FRTOS_DIR)/queue.c \
                $(FRTOS_DIR)/list.c \
                $(FRTOS_DIR)/portable/MemMang/heap_4.c \
                $(FRTOS_PORT)/port.c
FRTOS_S_SRCS := $(FRTOS_PORT)/portASM.S

WASM3_DIR    := fw/third_party/wasm3
WASM3_SRCS   := $(WASM3_DIR)/m3_core.c \
                $(WASM3_DIR)/m3_env.c \
                $(WASM3_DIR)/m3_module.c \
                $(WASM3_DIR)/m3_parse.c \
                $(WASM3_DIR)/m3_compile.c \
                $(WASM3_DIR)/m3_code.c \
                $(WASM3_DIR)/m3_exec.c \
                $(WASM3_DIR)/m3_function.c \
                $(WASM3_DIR)/m3_bind.c \
                $(WASM3_DIR)/m3_info.c

CM_SRCS      := $(CM_DIR)/core_main.c \
                $(CM_DIR)/core_list_join.c \
                $(CM_DIR)/core_matrix.c \
                $(CM_DIR)/core_state.c \
                $(CM_DIR)/core_util.c

DHRY_SRCS    := $(DHRY_DIR)/dhrystone.c \
                $(DHRY_DIR)/dhrystone_main.c

FW_SRCS      := fw/rtos/start.S \
                fw/rtos/main.c \
                fw/rtos/rtos.c \
                fw/rtos/chimera_pack.c \
                fw/rtos/st7735s_hud.c \
                fw/rtos/renderer_native_sw.c \
                fw/rtos/bare_libc.c \
                fw/rtos/wasm3_runner.c \
                fw/rtos/bench_std.c \
                fw/rtos/bench_cache_rt.c \
                fw/rtos/bench_showdown.c

COMMON_ARCH  := -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax \
                -ffunction-sections -fdata-sections -ffreestanding -fno-builtin

FW_CFLAGS    := $(COMMON_ARCH) -Os -Wl,--gc-sections -nostdlib -nostartfiles \
                -Wall -Wextra $(FRTOS_INC) -Ifw/rtos/bare_include -I$(WASM3_DIR)

FRTOS_CFLAGS := $(COMMON_ARCH) -Os $(FRTOS_INC) -Ifw/rtos/bare_include \
                -Wno-unused-parameter -Wno-sign-compare

WASM3_CFLAGS := $(COMMON_ARCH) -Os \
                -Dd_m3HasFloat=0 -Dd_m3CodePageAlignSize=4096 \
                -Dd_m3MaxFunctionStackHeight=512 -Dd_m3VerboseErrorMessages=0 \
                -Dd_m3HasRefTypes=0 -Dd_m3HasMultiMemory=0 -Dd_m3HasMemory64=0 \
                -Dd_m3HasWideArithmetic=0 -Dd_m3HasAtomics=0 -Dd_m3HasExceptionHandling=0 \
                -Dd_m3HasTypedRefs=0 -Dd_m3HasGasMetering=0 -Dd_m3EnableValidation=0 \
                -Dd_m3MaxNativeStack=0 \
                -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
                -Ifw/rtos/bare_include -I$(WASM3_DIR)

CM_CFLAGS    := $(COMMON_ARCH) -O2 -I$(WPORT_DIR) -I$(CM_DIR) \
                -DITERATIONS=1 -DPERFORMANCE_RUN=1 -Dmain=native_coremark_orig_main \
                -Wno-unused-parameter -Wno-unused-variable -Wno-sign-compare

CM_O3_CFLAGS := -march=rv64imac_zicsr_zifencei_zba_zbb_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax \
                -ffunction-sections -fdata-sections -ffreestanding -fno-builtin \
                -O3 -flto -funroll-loops --param max-unroll-times=4 -finline-functions -finline-limit=250 \
                -fipa-cp-clone -fomit-frame-pointer -falign-functions=8 -falign-loops=8 -fvisibility=hidden \
                -I$(WPORT_DIR) -I$(CM_DIR) \
                -DITERATIONS=1 -DPERFORMANCE_RUN=1 \
                '-Dmain=__attribute__((externally_visible,visibility("default"))) native_coremark_o3_main' \
                -Wno-unused-parameter -Wno-unused-variable -Wno-sign-compare

DHRY_CFLAGS  := $(COMMON_ARCH) -O2 -std=gnu89 -fno-inline -I$(WPORT_DIR) -I$(DHRY_DIR) \
                -DTIME -DNOSTRUCTASSIGN=0 -Dmain=native_dhrystone_main \
                -Wno-unknown-pragmas -Wno-implicit-int -Wno-return-type -Wno-unused-parameter -Wno-unused-variable

DHRY_O3_CFLAGS := -march=rv64imac_zicsr_zifencei_zba_zbb_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax \
                -ffunction-sections -fdata-sections -ffreestanding -fno-builtin \
                -O3 -funroll-loops -std=gnu89 -fno-inline -I$(WPORT_DIR) -I$(DHRY_DIR) \
                -DTIME -DNOSTRUCTASSIGN=0 -Dmain=native_dhrystone_o3_main \
                -Wno-unknown-pragmas -Wno-implicit-int -Wno-return-type -Wno-unused-parameter -Wno-unused-variable

WASM3_OBJS   := $(patsubst $(WASM3_DIR)/%.c,$(BUILD_DIR)/fw/wasm3_%.o,$(WASM3_SRCS))
CM_OBJS      := $(patsubst $(CM_DIR)/%.c,$(BUILD_DIR)/fw/cm_%.o,$(CM_SRCS))
CM_O3_OBJS   := $(patsubst $(CM_DIR)/%.c,$(BUILD_DIR)/fw/cm_o3_%.o,$(CM_SRCS))
CM_O3_BUNDLE := $(BUILD_DIR)/fw/cm_o3_bundle.o
DHRY_OBJS    := $(patsubst $(DHRY_DIR)/%.c,$(BUILD_DIR)/fw/dhry_%.o,$(DHRY_SRCS))
DHRY_O3_OBJS := $(patsubst $(DHRY_DIR)/%.c,$(BUILD_DIR)/fw/dhry_o3_%.o,$(DHRY_SRCS))
DHRY_O3_BUNDLE := $(BUILD_DIR)/fw/dhry_o3_bundle.o

FRTOS_HW_OBJS  := $(patsubst %.c,$(BUILD_DIR)/fw/frtos_hw_%.o,$(notdir $(FRTOS_C_SRCS))) $(BUILD_DIR)/fw/frtos_hw_portASM.o
FRTOS_SIM_OBJS := $(patsubst %.c,$(BUILD_DIR)/fw/frtos_sim_%.o,$(notdir $(FRTOS_C_SRCS))) $(BUILD_DIR)/fw/frtos_sim_portASM.o

PAYLOAD_HDRS := fw/wasm_3d/wasm_payloads.h \
                fw/thumb2/thumb2_payloads.h \
                fw/benchmarks/wasm_std_payloads.h \
                fw/gba_wasm/gba_payloads.h

FW_HDRS      := fw/rtos/soc_regs.h fw/rtos/rtos.h fw/rtos/FreeRTOSConfig.h \
                fw/rtos/freertos_risc_v_chip_specific_extensions.h fw/rtos/linker.ld

.PHONY: help wasm fw lint sim sim-ddr3-cdc synth oss-bitstream flash-sram flash-spi flash-img r01 verify clean

help:
	@echo "Tang Console 138K v4 Benchmark & Stress Suite:"
	@echo "  make wasm          Build Wasm/v128, CoreMark/Dhrystone, Thumb-2, & GBA Wasm headers"
	@echo "  make fw            Compile RV64IMAC + FreeRTOS-Kernel + wasm3 + 4-way benchmark firmware"
	@echo "  make lint          Verilator -Wall zero-warning lint across all modular RTL"
	@echo "  make sim           Run cycle-accurate Verilator full-SoC co-simulation"
	@echo "  make sim-ddr3-cdc  Run real-EMIF dual-clock CDC Verilator verification"
	@echo "  make synth         Run Yosys (read_slang + synth_gowin -family gw5a) synthesis check"
	@echo "  make flash-img     Pack signed SPI Flash Wasm container payload"
	@echo "  make r01           Run canonical Project Chimera R01 governance check"
	@echo "  make verify        Run full verification suite (wasm + fw + lint + sim + sim-ddr3-cdc + synth + flash-img + r01)"

wasm: $(PAYLOAD_HDRS)

fw/wasm_3d/wasm_payloads.h: fw/wasm_3d/gen_wasm_3d.py fw/wasm_3d/wasm_3d_golden.js
	$(PYTHON) -B fw/wasm_3d/gen_wasm_3d.py

fw/thumb2/thumb2_payloads.h: fw/thumb2/gen_thumb2_pack.py fw/thumb2/thumb2_cm_port.c fw/thumb2/thumb2_dhry_port.c
	$(PYTHON) -B fw/thumb2/gen_thumb2_pack.py

fw/benchmarks/wasm_std_payloads.h: fw/benchmarks/gen_wasm_std_hdr.py
	$(PYTHON) -B fw/benchmarks/gen_wasm_std_hdr.py

fw/gba_wasm/gba_payloads.h: fw/gba_wasm/build_gba_wasm.py fw/gba_wasm/gba_emu.c
	$(PYTHON) -B fw/gba_wasm/build_gba_wasm.py

$(BUILD_DIR)/fw/wasm3_%.o: $(WASM3_DIR)/%.c
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(WASM3_CFLAGS) -c -o $@ $<

$(BUILD_DIR)/fw/cm_%.o: $(CM_DIR)/%.c
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(CM_CFLAGS) -c -o $@ $<

$(BUILD_DIR)/fw/cm_o3_%.o: $(CM_DIR)/%.c
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(CM_O3_CFLAGS) -c -o $@ $<

$(CM_O3_BUNDLE): $(CM_O3_OBJS)
	$(RISCV_GCC) $(CM_O3_CFLAGS) -fwhole-program -flto-partition=one -flinker-output=nolto-rel -r -nostdlib -o $@ $(CM_O3_OBJS)
	$(RISCV_OBJCPY) --keep-global-symbol=native_coremark_o3_main $@

$(BUILD_DIR)/fw/dhry_%.o: $(DHRY_DIR)/%.c
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(DHRY_CFLAGS) -c -o $@ $<

$(BUILD_DIR)/fw/dhry_o3_%.o: $(DHRY_DIR)/%.c
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(DHRY_O3_CFLAGS) -c -o $@ $<

$(DHRY_O3_BUNDLE): $(DHRY_O3_OBJS)
	$(RISCV_LD) -r -o $@ $(DHRY_O3_OBJS)
	$(RISCV_OBJCPY) \
	  --redefine-sym Ptr_Glob=o3_Ptr_Glob \
	  --redefine-sym Next_Ptr_Glob=o3_Next_Ptr_Glob \
	  --redefine-sym Int_Glob=o3_Int_Glob \
	  --redefine-sym Bool_Glob=o3_Bool_Glob \
	  --redefine-sym Ch_1_Glob=o3_Ch_1_Glob \
	  --redefine-sym Ch_2_Glob=o3_Ch_2_Glob \
	  --redefine-sym Arr_1_Glob=o3_Arr_1_Glob \
	  --redefine-sym Arr_2_Glob=o3_Arr_2_Glob \
	  --redefine-sym Begin_Time=o3_Begin_Time \
	  --redefine-sym End_Time=o3_End_Time \
	  --redefine-sym User_Time=o3_User_Time $@
	$(RISCV_OBJCPY) \
	  --keep-global-symbol=native_dhrystone_o3_main \
	  --keep-global-symbol=o3_Ptr_Glob \
	  --keep-global-symbol=o3_Next_Ptr_Glob \
	  --keep-global-symbol=o3_Int_Glob \
	  --keep-global-symbol=o3_Bool_Glob \
	  --keep-global-symbol=o3_Ch_1_Glob \
	  --keep-global-symbol=o3_Ch_2_Glob \
	  --keep-global-symbol=o3_Arr_1_Glob \
	  --keep-global-symbol=o3_Arr_2_Glob \
	  --keep-global-symbol=o3_Begin_Time \
	  --keep-global-symbol=o3_End_Time \
	  --keep-global-symbol=o3_User_Time $@

$(BUILD_DIR)/fw/frtos_hw_tasks.o: $(FRTOS_DIR)/tasks.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -c -o $@ $<
$(BUILD_DIR)/fw/frtos_hw_queue.o: $(FRTOS_DIR)/queue.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -c -o $@ $<
$(BUILD_DIR)/fw/frtos_hw_list.o: $(FRTOS_DIR)/list.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -c -o $@ $<
$(BUILD_DIR)/fw/frtos_hw_heap_4.o: $(FRTOS_DIR)/portable/MemMang/heap_4.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -c -o $@ $<
$(BUILD_DIR)/fw/frtos_hw_port.o: $(FRTOS_PORT)/port.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -c -o $@ $<
$(BUILD_DIR)/fw/frtos_hw_portASM.o: $(FRTOS_PORT)/portASM.S $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -c -o $@ $<

$(BUILD_DIR)/fw/frtos_sim_tasks.o: $(FRTOS_DIR)/tasks.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -DSIM_FAST_TIMING -c -o $@ $<
$(BUILD_DIR)/fw/frtos_sim_queue.o: $(FRTOS_DIR)/queue.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -DSIM_FAST_TIMING -c -o $@ $<
$(BUILD_DIR)/fw/frtos_sim_list.o: $(FRTOS_DIR)/list.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -DSIM_FAST_TIMING -c -o $@ $<
$(BUILD_DIR)/fw/frtos_sim_heap_4.o: $(FRTOS_DIR)/portable/MemMang/heap_4.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -DSIM_FAST_TIMING -c -o $@ $<
$(BUILD_DIR)/fw/frtos_sim_port.o: $(FRTOS_PORT)/port.c $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -DSIM_FAST_TIMING -c -o $@ $<
$(BUILD_DIR)/fw/frtos_sim_portASM.o: $(FRTOS_PORT)/portASM.S $(FW_HDRS)
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FRTOS_CFLAGS) -DSIM_FAST_TIMING -c -o $@ $<

fw: wasm fw/bootrom/bootrom.hex $(BUILD_DIR)/fw/firmware_flash.bin $(BUILD_DIR)/fw/firmware_sim_flash.bin

fw/bootrom/bootrom.hex: fw/bootrom/bootrom_start.S fw/bootrom/bootrom_main.c fw/bootrom/bootrom.ld
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(COMMON_ARCH) -Os -Wl,--gc-sections -nostdlib -nostartfiles \
	  -Wall -Wextra -T fw/bootrom/bootrom.ld -o $(BUILD_DIR)/fw/bootrom.elf \
	  fw/bootrom/bootrom_start.S fw/bootrom/bootrom_main.c
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw/bootrom.elf $(BUILD_DIR)/fw/bootrom.bin
	$(RISCV_SIZE) $(BUILD_DIR)/fw/bootrom.elf
	$(PYTHON) -B -c "import os,sys; sz=os.path.getsize('$(BUILD_DIR)/fw/bootrom.bin'); print(f'[bootrom] size={sz} B / 4096 B max'); sys.exit(0 if sz<=4096 else 1)"
	$(PYTHON) -B fw/rtos/elf2hex64.py $(BUILD_DIR)/fw/bootrom.bin fw/bootrom/bootrom.hex 2048

$(BUILD_DIR)/fw/firmware_flash.bin: $(FW_SRCS) $(WASM3_OBJS) $(CM_OBJS) $(CM_O3_BUNDLE) $(DHRY_OBJS) $(DHRY_O3_BUNDLE) $(FRTOS_HW_OBJS) $(FW_HDRS) $(PAYLOAD_HDRS) scripts/mk_xip_image.py
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FW_CFLAGS) -T fw/rtos/linker.ld -o $(BUILD_DIR)/fw/firmware.elf \
	  $(FW_SRCS) $(FRTOS_HW_OBJS) $(WASM3_OBJS) $(CM_OBJS) $(CM_O3_BUNDLE) $(DHRY_OBJS) $(DHRY_O3_BUNDLE)
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw/firmware.elf $(BUILD_DIR)/fw/firmware.bin
	$(RISCV_SIZE) $(BUILD_DIR)/fw/firmware.elf
	$(PYTHON) -B scripts/mk_xip_image.py $(BUILD_DIR)/fw/firmware.elf $(BUILD_DIR)/fw/firmware.bin $@

$(BUILD_DIR)/fw/firmware_sim_flash.bin: $(FW_SRCS) $(WASM3_OBJS) $(CM_OBJS) $(CM_O3_BUNDLE) $(DHRY_OBJS) $(DHRY_O3_BUNDLE) $(FRTOS_SIM_OBJS) $(FW_HDRS) $(PAYLOAD_HDRS) scripts/mk_xip_image.py
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FW_CFLAGS) -DSIM_FAST_TIMING -T fw/rtos/linker.ld -o $(BUILD_DIR)/fw/firmware_sim.elf \
	  $(FW_SRCS) $(FRTOS_SIM_OBJS) $(WASM3_OBJS) $(CM_OBJS) $(CM_O3_BUNDLE) $(DHRY_OBJS) $(DHRY_O3_BUNDLE)
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw/firmware_sim.elf $(BUILD_DIR)/fw/firmware_sim.bin
	$(PYTHON) -B scripts/mk_xip_image.py $(BUILD_DIR)/fw/firmware_sim.elf $(BUILD_DIR)/fw/firmware_sim.bin $@

lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME $(INC_FLAGS) \
	  --top-module tang_console_138k_soc_top $(CANON_RTL) $(DEMO_RTL)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -DSIM_EXT_USB_CLK -DTANG138K_ENABLE_DDR3_PINS \
	  $(INC_FLAGS) --top-module tang_console_138k_soc_top $(CANON_RTL) $(DEMO_RTL)
	@echo "PASS: Verilator -Wall lint clean (0 warnings, 0 errors)."

sim-build: fw
	@mkdir -p $(BUILD_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME --pins-inout-enables -DSIM_EXT_USB_CLK \
	  -GUART_BAUD_DIV=$(SIM_BAUD_DIV) -GDDR_SIM_WORDS=524288 \
	  -GPOR_CYCLES=16 -GBTN_DEBOUNCE_CYC=8 -GBTN_SOFTRST_CYC=500000 \
	  '-GINIT_HEX="fw/bootrom/bootrom.hex"' \
	  --Mdir $(BUILD_DIR)/sim -o sim_tang_console_demo \
	  --top-module tang_console_138k_soc_top $(INC_FLAGS) \
	  -CFLAGS "-O3 -std=c++17 -DSIM_UART_BAUD_DIV=$(SIM_BAUD_DIV)" \
	  $(CANON_RTL) $(DEMO_RTL) verify/tb_tang_console_demo.cpp

sim: sim-build
	./$(BUILD_DIR)/sim/sim_tang_console_demo

sim-fast: sim-build
	./$(BUILD_DIR)/sim/sim_tang_console_demo --fast-perf

sim-ddr3-cdc:
	@mkdir -p $(BUILD_DIR)/sim_cdc
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -DGOWIN_DDR3_EMIF -DTANG138K_ENABLE_DDR3_PINS \
	  --Mdir $(BUILD_DIR)/sim_cdc -o sim_ddr3_emif_cdc \
	  --top-module tang_ddr3_subsys $(INC_FLAGS) \
	  -CFLAGS "-O3 -std=c++17" \
	  verify/ddr3_emif_stub.sv rtl/mem/tang_ddr3_subsys.sv verify/tb_ddr3_emif_cdc.cpp
	./$(BUILD_DIR)/sim_cdc/sim_ddr3_emif_cdc

synth: fw
	$(PYTHON) -B scripts/synth_gowin_demo.py --build-dir $(BUILD_DIR)/synth --ddr-words 4096

oss-bitstream: fw
	bash scripts/build_oss_bitstream.sh

flash-sram:
	bash scripts/burn_flash.sh --sram $(BUILD_DIR)/oss/tang_console_138k_demo_top.fs

flash-spi:
	bash scripts/burn_flash.sh --flash $(BUILD_DIR)/oss/tang_console_138k_demo_top.fs

flash-img: wasm
	$(PYTHON) -B scripts/pack_flash_image.py

r01:
	$(PYTHON) -B $(REPO_ROOT)/tools/chimera/isa_oracles.py --check-r01
	$(PYTHON) -B -c 'import glob,re,sys; pat=re.compile(r"\b(wasm|webassembly|thumb-?2|cortex-?m|x86|arm7|arm64|aarch64|dalvik|jvm|ebpf)\b",re.I); hits=[(p,i,l.strip()) for p in sorted(glob.glob("rtl/**/*.sv",recursive=True)) for i,l in enumerate(open(p),1) if pat.search(l)]; print(f"R01_LOCAL_RTL_HITS={len(hits)}"); [print(f"  {p}:{i}: {t}") for p,i,t in hits]; sys.exit(1 if hits else 0)'

verify: wasm fw lint sim sim-ddr3-cdc synth flash-img r01
	@echo "PASS: Tang Console 138K v4 Benchmark Suite full verification PASSED!"

clean:
	rm -rf $(BUILD_DIR)
