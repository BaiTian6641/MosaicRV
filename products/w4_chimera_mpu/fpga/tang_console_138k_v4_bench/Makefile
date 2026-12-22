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

INC_FLAGS    := -Iconfig -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) -Irtl -Irtl/chimera_v32 -Irtl/mcu_core -Irtl/mem -Irtl/soc -Irtl/periph/hyperpio -Irtl/linux_soc

CHIMERA_V32_RTL := rtl/chimera_v32/mosaic_chimera_v32_pkg.sv \
                   rtl/chimera_v32/mosaic_slot0_hook_cam_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_ucode_patch_ctrl_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_bndry_predec_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_d0_slicer_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_d1_d2_pipe_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_microstate_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_dyn_engine_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_elastic_q_v32.sv \
                   rtl/chimera_v32/mosaic_chimera_d3_fuser.sv \
                   rtl/chimera_v32/mosaic_chimera_v32_fe_top.sv

CANON_RTL    := $(CORE_RTL_DIR)/mosaic_pkg.sv \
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
                fw/rtos/bench_showdown.c \
                fw/rtos/bench_mmu.c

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

.PHONY: help wasm fw lint sim sim-ddr3-cdc sim-v51-redteam sim-mbist58 sim-v55-core-mmu formal-w15-a0 synth oss-bitstream flash-sram flash-spi flash-img r01 verify clean

help:
	@echo "Tang Console 138K v4 Benchmark & Stress Suite:"
	@echo "  make wasm            Build Wasm/v128, CoreMark/Dhrystone, Thumb-2, & GBA Wasm headers"
	@echo "  make fw              Compile RV64IMAC + FreeRTOS-Kernel + wasm3 + 4-way benchmark firmware"
	@echo "  make lint            Verilator -Wall zero-warning lint across all modular RTL"
	@echo "  make sim             Run cycle-accurate Verilator full-SoC co-simulation"
	@echo "  make sim-ddr3-cdc    Run real-EMIF dual-clock CDC Verilator verification"
	@echo "  make sim-v51-redteam Run W1.5-v5.2 directed red-team verification (base + wrap4 + noopt3 + ASIC)"
	@echo "  make formal-w15-a0   Run 5-suite SymbiYosys (sby + z3 + abc) A0 formal proofs + cover + mutant kills"
	@echo "  make synth           Run Yosys (read_slang + synth_gowin -family gw5a) synthesis check"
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
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -DSIM_EXT_USB_CLK -DTANG_DUAL_CS_PSRAM \
	  -GUSE_ONCHIP_MAIN_SRAM=1 -GMAIN_SRAM_KB=64 -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 \
	  $(INC_FLAGS) --top-module tang_console_138k_soc_top $(CANON_RTL) $(DEMO_RTL)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -DSIM_EXT_USB_CLK -DTANG138K_ENABLE_DDR3_PINS \
	  -GUSE_ONCHIP_MAIN_SRAM=0 -GFPGA_PSRAM_ON_OCSRAM=1 -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 \
	  $(INC_FLAGS) --top-module tang_console_138k_soc_top $(CANON_RTL) $(DEMO_RTL)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -DSIM_EXT_USB_CLK \
	  -GMMU_EN=0 -GPMP_EN=0 -GL1D_CACHE_EN=0 \
	  $(INC_FLAGS) --top-module tang_console_138k_soc_top $(CANON_RTL) $(DEMO_RTL)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -DGOWIN_FPGA_FIT -DSIM_EXT_USB_CLK \
	  -GUSE_ONCHIP_MAIN_SRAM=0 -GFPGA_PSRAM_ON_OCSRAM=1 -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 \
	  $(INC_FLAGS) --top-module tang_console_138k_soc_top $(CANON_RTL) $(DEMO_RTL)
	@echo "PASS: Verilator -Wall lint clean across all 6 v5.8 SoC configs (0 warnings, 0 errors)."

sim-build: fw
	@mkdir -p $(BUILD_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME --pins-inout-enables -DSIM_EXT_USB_CLK \
	  -GUART_BAUD_DIV=$(SIM_BAUD_DIV) -GDDR_SIM_WORDS=524288 \
	  -GFPGA_PSRAM_ON_OCSRAM=1 \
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

CORE_ONLY_RTL := $(CANON_RTL) \
                 $(CHIMERA_V32_RTL) \
                 rtl/mcu_core/mcu_core_pkg.sv \
                 rtl/mcu_core/mcu_amo_alu.sv \
                 rtl/mcu_core/mcu_muldiv_dsp.sv \
                 rtl/mcu_core/mcu_bpu.sv \
                 rtl/mcu_core/mcu_fp_lane.sv \
                 rtl/mcu_core/mcu_fp_divsqrt.sv \
                 rtl/mcu_core/mcu_fpr_rf.sv \
                 rtl/mcu_core/mcu_vpu_128.sv \
                 rtl/mcu_core/mcu_icache_32k.sv \
                 rtl/mcu_core/mcu_if_stage.sv \
                 rtl/mcu_core/mcu_id_rf_stage.sv \
                 rtl/mcu_core/mcu_ex_stage.sv \
                 rtl/mem/w4_tile_l0_data_gw5a.sv \
                 rtl/mcu_core/mcu_lsu_1p5.sv \
                 rtl/mcu_core/mcu_l1d_cache_16k.sv \
                 rtl/mcu_core/mcu_mmu_wrap.sv \
                 rtl/mcu_core/mcu_csr_pmu_trap.sv \
                 rtl/mcu_core/mcu_chimera_v32_nano_wrap.sv \
                 rtl/mcu_core/mcu_chimera_fe.sv \
                 rtl/mcu_core/mcu_core_top.sv

ASIC_OVR_DIR   := pnr/icsprout55_v5_asic/rtl_asic_overrides
ASIC_CANON_RTL := $(CORE_RTL_DIR)/mosaic_pkg.sv \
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
                  $(ASIC_OVR_DIR)/mosaic_tile_l0_bank.sv \
                  $(ASIC_OVR_DIR)/mosaic_tile_l0.sv
ASIC_CORE_RTL  := $(ASIC_CANON_RTL) \
                  $(CHIMERA_V32_RTL) \
                  $(ASIC_OVR_DIR)/ics55_sram_sim_models.sv \
                  $(ASIC_OVR_DIR)/ics55_sram_1r1w_helpers.sv \
                  rtl/mcu_core/mcu_core_pkg.sv \
                  rtl/mcu_core/mcu_amo_alu.sv \
                  rtl/mcu_core/mcu_muldiv_dsp.sv \
                  $(ASIC_OVR_DIR)/mcu_bpu.sv \
                  rtl/mcu_core/mcu_fp_lane.sv \
                  rtl/mcu_core/mcu_fp_divsqrt.sv \
                  $(ASIC_OVR_DIR)/mcu_fpr_rf.sv \
                  $(ASIC_OVR_DIR)/mcu_vpu_128.sv \
                  $(ASIC_OVR_DIR)/mcu_icache_32k.sv \
                  $(ASIC_OVR_DIR)/mcu_if_stage.sv \
                  rtl/mcu_core/mcu_id_rf_stage.sv \
                  rtl/mcu_core/mcu_ex_stage.sv \
                  $(ASIC_OVR_DIR)/w4_tile_l0_data_ics55.sv \
                  $(ASIC_OVR_DIR)/mcu_lsu_1p5.sv \
                  $(ASIC_OVR_DIR)/mcu_l1d_cache_16k.sv \
                  rtl/mcu_core/mcu_mmu_wrap.sv \
                  rtl/mcu_core/mcu_csr_pmu_trap.sv \
                  rtl/mcu_core/mcu_chimera_v32_nano_wrap.sv \
                  rtl/mcu_core/mcu_chimera_fe.sv \
                  rtl/mcu_core/mcu_core_top.sv

V51_RT_DIR := $(BUILD_DIR)/v51_redteam

$(V51_RT_DIR)/fw_v51_redteam.bin: verify/fw_v51_redteam.S verify/fw_v51_redteam.c verify/fw_v51_redteam.ld
	@mkdir -p $(V51_RT_DIR)
	$(RISCV_GCC) -march=rv64imaf_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax \
	  -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles -Wall -Wextra \
	  -T verify/fw_v51_redteam.ld -o $(V51_RT_DIR)/fw_v51_redteam.elf \
	  verify/fw_v51_redteam.S verify/fw_v51_redteam.c
	$(RISCV_OBJCPY) -O binary $(V51_RT_DIR)/fw_v51_redteam.elf $@
	$(RISCV_SIZE) $(V51_RT_DIR)/fw_v51_redteam.elf

sim-v51-redteam-build: $(V51_RT_DIR)/fw_v51_redteam.bin
	@mkdir -p $(V51_RT_DIR)/l2 $(V51_RT_DIR)/asic_rf_poison $(V51_RT_DIR)/asic_rf_x0 $(V51_RT_DIR)/asic_rf_x1 \
	          $(V51_RT_DIR)/base_rf_wrap $(V51_RT_DIR)/core_base $(V51_RT_DIR)/core_wrap \
	          $(V51_RT_DIR)/core_noopt3 $(V51_RT_DIR)/core_asic
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME $(INC_FLAGS) \
	  --Mdir $(V51_RT_DIR)/l2 -o sim_v51_l2 \
	  --top-module tang_l2_cache_64k -CFLAGS "-O2 -std=c++17" \
	  rtl/mem/tang_l2_cache_64k.sv verify/tb_v51_l2_redteam.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -DICS55_POISON_INIT $(INC_FLAGS) -I$(ASIC_OVR_DIR) \
	  --Mdir $(V51_RT_DIR)/asic_rf_poison -o sim_v51_asic_rf_poison \
	  --top-module tb_v51_asic_rf_wrap -CFLAGS "-O2 -std=c++17" \
	  $(ASIC_CANON_RTL) $(ASIC_OVR_DIR)/ics55_sram_sim_models.sv $(ASIC_OVR_DIR)/ics55_sram_1r1w_helpers.sv \
	  rtl/mcu_core/mcu_core_pkg.sv $(ASIC_OVR_DIR)/mcu_id_rf_stage.sv \
	  verify/tb_v51_asic_rf_wrap.sv verify/tb_v51_asic_rf_redteam.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -DICS55_X_INIT --x-initial 0 --x-assign 0 $(INC_FLAGS) -I$(ASIC_OVR_DIR) \
	  --Mdir $(V51_RT_DIR)/asic_rf_x0 -o sim_v51_asic_rf_x0 \
	  --top-module tb_v51_asic_rf_wrap -CFLAGS "-O2 -std=c++17" \
	  $(ASIC_CANON_RTL) $(ASIC_OVR_DIR)/ics55_sram_sim_models.sv $(ASIC_OVR_DIR)/ics55_sram_1r1w_helpers.sv \
	  rtl/mcu_core/mcu_core_pkg.sv $(ASIC_OVR_DIR)/mcu_id_rf_stage.sv \
	  verify/tb_v51_asic_rf_wrap.sv verify/tb_v51_asic_rf_redteam.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -DICS55_X_INIT --x-initial unique --x-assign 1 $(INC_FLAGS) -I$(ASIC_OVR_DIR) \
	  --Mdir $(V51_RT_DIR)/asic_rf_x1 -o sim_v51_asic_rf_x1 \
	  --top-module tb_v51_asic_rf_wrap -CFLAGS "-O2 -std=c++17" \
	  $(ASIC_CANON_RTL) $(ASIC_OVR_DIR)/ics55_sram_sim_models.sv $(ASIC_OVR_DIR)/ics55_sram_1r1w_helpers.sv \
	  rtl/mcu_core/mcu_core_pkg.sv $(ASIC_OVR_DIR)/mcu_id_rf_stage.sv \
	  verify/tb_v51_asic_rf_wrap.sv verify/tb_v51_asic_rf_redteam.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -GEPOCH_WRAP_MAX=4 $(INC_FLAGS) \
	  --Mdir $(V51_RT_DIR)/base_rf_wrap -o sim_v52_base_rf_wrap \
	  --top-module tb_v52_base_rf_wrap -CFLAGS "-O2 -std=c++17" \
	  $(CANON_RTL) rtl/mcu_core/mcu_core_pkg.sv rtl/mcu_core/mcu_id_rf_stage.sv \
	  verify/tb_v52_base_rf_wrap.sv verify/tb_v52_base_rf_wrap.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -GRESET_PC=64\'h40000000 $(INC_FLAGS) \
	  --Mdir $(V51_RT_DIR)/core_base -o sim_v51_core_base \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(CORE_ONLY_RTL) verify/tb_v51_core_redteam.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -GRESET_PC=64\'h40000000 -GEPOCH_WRAP_MAX=4 $(INC_FLAGS) \
	  --Mdir $(V51_RT_DIR)/core_wrap -o sim_v52_core_wrap \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(CORE_ONLY_RTL) verify/tb_v51_core_redteam.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -GRESET_PC=64\'h40000000 -GOPT3_RESCHED_EN=0 $(INC_FLAGS) \
	  --Mdir $(V51_RT_DIR)/core_noopt3 -o sim_v51_core_noopt3 \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(CORE_ONLY_RTL) verify/tb_v51_core_redteam.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -GRESET_PC=64\'h40000000 -DICS55_POISON_INIT $(INC_FLAGS) -I$(ASIC_OVR_DIR) \
	  --Mdir $(V51_RT_DIR)/core_asic -o sim_v51_core_asic \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17 -DIS_ASIC_BUILD" \
	  $(ASIC_CORE_RTL) verify/tb_v51_core_redteam.cpp

sim-v51-redteam: sim-v51-redteam-build
	@echo "=== [1/9] Test 3 (P0-3): tang_l2_cache_64k flush under LCD DMA & mid-prefetch disable ==="
	$(V51_RT_DIR)/l2/sim_v51_l2
	@echo "=== [2/9] Test 5B (P1-2/P1-3): ASIC RF -DICS55_POISON_INIT ==="
	$(V51_RT_DIR)/asic_rf_poison/sim_v51_asic_rf_poison
	@echo "=== [3/9] Test 5B (P1-2/P1-3): ASIC RF -DICS55_X_INIT --x-initial 0 ==="
	$(V51_RT_DIR)/asic_rf_x0/sim_v51_asic_rf_x0
	@echo "=== [4/9] Test 5B (P1-2/P1-3): ASIC RF -DICS55_X_INIT --x-initial 1 ==="
	$(V51_RT_DIR)/asic_rf_x1/sim_v51_asic_rf_x1
	@echo "=== [5/9] Test 7 (P3-NEW-1): Base FPGA RF 32-bit Epoch Wraparound Scrub (-GEPOCH_WRAP_MAX=4) ==="
	$(V51_RT_DIR)/base_rf_wrap/sim_v52_base_rf_wrap
	@echo "=== [6/9] Tests 1,2,4,5A,6: Base FPGA RTL (OPT3_RESCHED_EN=1) ==="
	$(V51_RT_DIR)/core_base/sim_v51_core_base $(V51_RT_DIR)/fw_v51_redteam.bin BASE_OPT3_1 > $(V51_RT_DIR)/log_base.txt && cat $(V51_RT_DIR)/log_base.txt
	@echo "=== [7/9] Tests 1,2,4,5A,6: Base FPGA RTL w/ Epoch Wraparound (-GEPOCH_WRAP_MAX=4) ==="
	$(V51_RT_DIR)/core_wrap/sim_v52_core_wrap $(V51_RT_DIR)/fw_v51_redteam.bin BASE_WRAP4 > $(V51_RT_DIR)/log_wrap.txt && cat $(V51_RT_DIR)/log_wrap.txt
	@echo "=== [8/9] Tests 1,2,4,5A,6: Base FPGA RTL Golden Reference (OPT3_RESCHED_EN=0) ==="
	$(V51_RT_DIR)/core_noopt3/sim_v51_core_noopt3 $(V51_RT_DIR)/fw_v51_redteam.bin BASE_OPT3_0 > $(V51_RT_DIR)/log_noopt3.txt && cat $(V51_RT_DIR)/log_noopt3.txt
	@echo "=== [8b] Verifying bit-exact Test 1 & Test 6 (P2-NEW-1) resume parity (OPT3=1 & WRAP4 vs OPT3=0) ==="
	grep -E '\[INFO\] (P0-1|P2-NEW-1)' $(V51_RT_DIR)/log_base.txt > $(V51_RT_DIR)/t1_base.txt
	grep -E '\[INFO\] (P0-1|P2-NEW-1)' $(V51_RT_DIR)/log_wrap.txt > $(V51_RT_DIR)/t1_wrap.txt
	grep -E '\[INFO\] (P0-1|P2-NEW-1)' $(V51_RT_DIR)/log_noopt3.txt > $(V51_RT_DIR)/t1_noopt3.txt
	diff -u $(V51_RT_DIR)/t1_noopt3.txt $(V51_RT_DIR)/t1_base.txt
	diff -u $(V51_RT_DIR)/t1_noopt3.txt $(V51_RT_DIR)/t1_wrap.txt
	@echo "=== [9/9] Tests 1,2,4,5A,6: 55nm ASIC Overrides (-DICS55_POISON_INIT) ==="
	$(V51_RT_DIR)/core_asic/sim_v51_core_asic $(V51_RT_DIR)/fw_v51_redteam.bin ASIC_POISON > $(V51_RT_DIR)/log_asic.txt && cat $(V51_RT_DIR)/log_asic.txt
	grep -E '\[INFO\] (P0-1|P2-NEW-1)' $(V51_RT_DIR)/log_asic.txt > $(V51_RT_DIR)/t1_asic.txt
	diff -u $(V51_RT_DIR)/t1_noopt3.txt $(V51_RT_DIR)/t1_asic.txt
	@echo "PASS: ALL W1.5-v5.2 directed red-team tests (incl. P2-NEW-1 & P3-NEW-1) PASSED across Base, WRAP4, OPT3=0, and ASIC Overrides!"

sim-mbist58:
	@mkdir -p $(V51_RT_DIR)/mbist58
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -DICS55_POISON_INIT -GBSRAM_UOC_ENTRIES=4096 $(INC_FLAGS) -I$(ASIC_OVR_DIR) \
	  --Mdir $(V51_RT_DIR)/mbist58 -o sim_v54_mbist58 \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(ASIC_CORE_RTL) verify/tb_v54_mbist58.cpp
	$(V51_RT_DIR)/mbist58/sim_v54_mbist58

V55_MMU_DIR := $(BUILD_DIR)/v55_core_mmu

sim-v55-core-mmu:
	@mkdir -p $(V55_MMU_DIR)/fpga_byp $(V55_MMU_DIR)/fpga_full $(V55_MMU_DIR)/asic_full $(V55_MMU_DIR)/rt_byp \
	          $(V55_MMU_DIR)/if_fpga $(V55_MMU_DIR)/if_asic
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM $(INC_FLAGS) \
	  --Mdir $(V55_MMU_DIR)/if_fpga -o sim_v55_if_fpga \
	  --top-module mcu_if_stage -CFLAGS "-O2 -std=c++17" \
	  $(CORE_RTL_DIR)/mosaic_pkg.sv rtl/mcu_core/mcu_core_pkg.sv \
	  rtl/mcu_core/mcu_icache_32k.sv rtl/mcu_core/mcu_if_stage.sv \
	  verify/tb_v55_if_p1new1.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM -DICS55_POISON_INIT -GASIC_PIPE_OPT=1 $(INC_FLAGS) -I$(ASIC_OVR_DIR) \
	  --Mdir $(V55_MMU_DIR)/if_asic -o sim_v55_if_asic \
	  --top-module mcu_if_stage -CFLAGS "-O2 -std=c++17 -DIS_ASIC_BUILD" \
	  $(CORE_RTL_DIR)/mosaic_pkg.sv $(ASIC_OVR_DIR)/ics55_sram_sim_models.sv \
	  $(ASIC_OVR_DIR)/ics55_sram_1r1w_helpers.sv rtl/mcu_core/mcu_core_pkg.sv \
	  $(ASIC_OVR_DIR)/mcu_icache_32k.sv $(ASIC_OVR_DIR)/mcu_if_stage.sv \
	  verify/tb_v55_if_p1new1.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -GMMU_EN=0 -GPMP_EN=0 -GL1D_CACHE_EN=0 $(INC_FLAGS) \
	  --Mdir $(V55_MMU_DIR)/fpga_byp -o sim_v55_fpga_byp \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(CORE_ONLY_RTL) verify/tb_v55_core_mmu_l1d.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 $(INC_FLAGS) \
	  --Mdir $(V55_MMU_DIR)/fpga_full -o sim_v55_fpga_full \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(CORE_ONLY_RTL) verify/tb_v55_core_mmu_l1d.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -DICS55_POISON_INIT -GASIC_PIPE_OPT=1 -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 $(INC_FLAGS) -I$(ASIC_OVR_DIR) \
	  --Mdir $(V55_MMU_DIR)/asic_full -o sim_v55_asic_full \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(ASIC_CORE_RTL) verify/tb_v55_core_mmu_l1d.cpp
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME -GRESET_PC=64\'h40000000 -GMMU_EN=0 -GPMP_EN=0 -GL1D_CACHE_EN=0 $(INC_FLAGS) \
	  --Mdir $(V55_MMU_DIR)/rt_byp -o sim_v55_rt_byp \
	  --top-module mcu_core_top -CFLAGS "-O2 -std=c++17" \
	  $(CORE_ONLY_RTL) verify/tb_v51_core_redteam.cpp
	@echo "=== [v5.5 1/6] MMU_EN=0, L1D=0 Bare Latency Baseline ==="
	$(V55_MMU_DIR)/fpga_byp/sim_v55_fpga_byp --mode=bare-latency --bypass > $(V55_MMU_DIR)/bare_byp.txt && cat $(V55_MMU_DIR)/bare_byp.txt
	@echo "=== [v5.5 2/6] MMU_EN=1, L1D=1 Bare Latency Parity & 12 KiB L1D Hit ==="
	$(V55_MMU_DIR)/fpga_full/sim_v55_fpga_full --mode=bare-latency > $(V55_MMU_DIR)/bare_full.txt && cat $(V55_MMU_DIR)/bare_full.txt
	@python3 -B -c 'import re,sys; a=open("$(V55_MMU_DIR)/bare_byp.txt").read(); b=open("$(V55_MMU_DIR)/bare_full.txt").read(); ma=re.search(r"BARE_HOT_L0_CYC=(\d+) BARE_ALU_CYC=(\d+)",a); mb=re.search(r"BARE_HOT_L0_CYC=(\d+) BARE_ALU_CYC=(\d+)",b); print(f"BARE_PARITY: bypass=({ma.group(1)},{ma.group(2)}) full=({mb.group(1)},{mb.group(2)})"); sys.exit(0 if (ma and mb and ma.groups()==mb.groups()) else 1)'
	@echo "=== [v5.5 3/6] FPGA Core Full MMU/Sv39/Svade/Svpbmt/PMP/L1D/Chimera Security Suite ==="
	$(V55_MMU_DIR)/fpga_full/sim_v55_fpga_full --mode=mmu-full
	@echo "=== [v5.5 4/6] 55nm ASIC Core (ASIC_PIPE_OPT=1, POISON_INIT) 45/45 MBIST (1K UOC) + Full MMU/L1D Suite ==="
	$(V55_MMU_DIR)/asic_full/sim_v55_asic_full --mode=mbist63
	$(V55_MMU_DIR)/asic_full/sim_v55_asic_full --mode=mmu-full
	@echo "=== [v5.5 5/6] MMU_EN=0, L1D=0 Exact v5.4 Red-Team Regression ==="
	$(V55_MMU_DIR)/rt_byp/sim_v55_rt_byp $(V51_RT_DIR)/fw_v51_redteam.bin V54_BYPASS_PARITY
	@echo "=== [v5.5 6/6] Direct mcu_if_stage [P1-NEW-1] Unit Regression (FPGA + ASIC) ==="
	$(V55_MMU_DIR)/if_fpga/sim_v55_if_fpga FPGA
	$(V55_MMU_DIR)/if_asic/sim_v55_if_asic ASIC
	@echo "PASS: ALL W1.5-v5.5 Track A Core Micro-MMU + 16 KiB L1D + 45/45 ASIC MBIST (1K UOC) + P1-NEW-1/P2-NEW-1 tests PASSED!"

SBY          ?= sby
FORMAL_A0_DIR := $(BUILD_DIR)/formal_w15_a0
FORMAL_A0_SUITES := mcu_amo_alu_a0 \
                    mcu_muldiv_karatsuba_a0 \
                    tang_l2_flush_a0 \
                    asic_hybrid_rf_a0 \
                    i08_sandbox_agu_a0

formal-w15-a0:
	@mkdir -p $(FORMAL_A0_DIR)
	@SBY_PY_BIN="$$(ls -d /opt/homebrew/Cellar/sby/*/libexec/bin 2>/dev/null | head -n 1)"; \
	if [ -n "$$SBY_PY_BIN" ]; then export PATH="$$SBY_PY_BIN:$$PATH"; fi; \
	for suite in $(FORMAL_A0_SUITES); do \
	  echo "=== [FORMAL A0] Running $$suite (prove/bmc + cover + mutant kill) ==="; \
	  $(SBY) -f --prefix $(FORMAL_A0_DIR)/$$suite verify/formal_w15_a0/$$suite.sby || exit 1; \
	done
	@echo "PASS: ALL 5/5 W1.5 A0 Formal Proof Suites PASSED (5/5 proofs + 5/5 covers + 9/9 mutants KILLED)!"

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
	$(PYTHON) -B -c 'import glob,re,sys; pat=re.compile(r"\b(wasm|webassembly|thumb-?2|cortex-?m|x86|arm7|arm64|aarch64|dalvik|jvm|ebpf)\b|8\x27h[Bb][Ff]",re.I); files=sorted(glob.glob("rtl/**/*.sv",recursive=True))+sorted(glob.glob("pnr/**/rtl_*_overrides/*.sv",recursive=True)); hits=[(p,i,l.strip()) for p in files for i,l in enumerate(open(p),1) if pat.search(l)]; print(f"R01_LOCAL_RTL_HITS={len(hits)} (scanned {len(files)} files)"); [print(f"  {p}:{i}: {t}") for p,i,t in hits]; sys.exit(1 if hits else 0)'

verify: wasm fw lint sim sim-ddr3-cdc synth flash-img r01
	@echo "PASS: Tang Console 138K v4 Benchmark Suite full verification PASSED!"

clean:
	rm -rf $(BUILD_DIR)

# ============================================================================
# W1.5 v5.6 Upgrade 2: Hardware External Write-DMA Cache Coherence Gates
# ============================================================================
FORMAL_V56_SNOOP_DIR := $(BUILD_DIR)/formal_v56_snoop
V56_DMA_DIR          := $(BUILD_DIR)/v56_dma
V56_DMA_FW_DIR       := verify/v56_uoc_snoop/snoop

.PHONY: formal-v56-snoop sim-v56-dma-coherence

formal-v56-snoop:
	@mkdir -p $(FORMAL_V56_SNOOP_DIR)
	@SBY_PY_BIN="$$(ls -d /opt/homebrew/Cellar/sby/*/libexec/bin 2>/dev/null | head -n 1)"; \
	if [ -n "$$SBY_PY_BIN" ]; then export PATH="$$SBY_PY_BIN:$$PATH"; fi; \
	echo "=== [FORMAL v5.6 SNOOP 1/2] Running v56_l1d_snoop (L1D exact snoop + fill/store race + cover + 3/3 mutants) ==="; \
	$(SBY) -f --prefix $(FORMAL_V56_SNOOP_DIR)/l1d verify/formal_v56_snoop/v56_l1d_snoop.sby || exit 1; \
	echo "=== [FORMAL v5.6 SNOOP 2/2] Running v56_l0_snoop (Tile-L0 + fill guard + store-upd race + cover + 3/3 mutants) ==="; \
	$(SBY) -f --prefix $(FORMAL_V56_SNOOP_DIR)/l0 verify/formal_v56_snoop/v56_l0_snoop.sby || exit 1
	@echo "PASS: W1.5 v5.6 Snoop Formal Suite PASSED (2/2 proofs + 2/2 covers + 6/6 mutants KILLED)!"

sim-v56-dma-coherence:
	@mkdir -p $(V56_DMA_DIR) $(V56_DMA_FW_DIR)
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -nostdlib -nostartfiles -Ttext=0x80000000 verify/fw_v55_bootrom.S -o $(V56_DMA_DIR)/bootrom_v56.elf
	$(RISCV_OBJCPY) -O binary $(V56_DMA_DIR)/bootrom_v56.elf $(V56_DMA_DIR)/bootrom_v56.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py $(V56_DMA_DIR)/bootrom_v56.bin $(V56_DMA_DIR)/bootrom_v56.hex 2048
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -O2 \
	  -ffunction-sections -fdata-sections -ffreestanding -fno-builtin -nostdlib -nostartfiles \
	  -Wall -Wextra -T $(V56_DMA_FW_DIR)/fw_v56_dma_coherence.ld \
	  $(V56_DMA_FW_DIR)/fw_v56_dma_coherence.S $(V56_DMA_FW_DIR)/fw_v56_dma_coherence.c \
	  -Wl,--gc-sections -o $(V56_DMA_DIR)/fw_v56_dma_coherence.elf
	$(RISCV_OBJCPY) -O binary $(V56_DMA_DIR)/fw_v56_dma_coherence.elf $(V56_DMA_DIR)/fw_v56_dma_coherence.bin
	@for l1d in 1 0; do \
	  $(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	    --top-module tang_console_138k_soc_top $(INC_FLAGS) \
	    -DSIM_EXT_USB_CLK -DSIM_FAST_TIMING -DFORCE_DDR_BOOT_INIT=0 \
	    -GUSE_ONCHIP_MAIN_SRAM=1 -GMAIN_SRAM_KB=64 -GMMU_EN=1 -GPMP_EN=1 \
	    -GL1D_CACHE_EN=$$l1d -GEXT_DMA_EN=1 \
	    -GUART_BAUD_DIV=16 -GPOR_CYCLES=16 '-GINIT_HEX="$(V56_DMA_DIR)/bootrom_v56.hex"' \
	    $(CANON_RTL) $(DEMO_RTL) verify/v56_uoc_snoop/tb_v56_dma_coherence.cpp \
	    --Mdir $(V56_DMA_DIR)/sim_l1d$$l1d -o sim_v56_dma_l1d$$l1d \
	    -CFLAGS "-O2 -std=c++17 -DSIM_UART_BAUD_DIV=16 -DV56_L1D=$$l1d" || exit 1; \
	done
	$(V56_DMA_DIR)/sim_l1d1/sim_v56_dma_l1d1 $(V56_DMA_DIR)/fw_v56_dma_coherence.bin V56_DMA_L1D1 1200 300
	$(V56_DMA_DIR)/sim_l1d0/sim_v56_dma_l1d0 $(V56_DMA_DIR)/fw_v56_dma_coherence.bin V56_DMA_L1D0 1200 300
	@echo "PASS: W1.5 v5.6 External Write-DMA Cache Coherence Verilator Suite PASSED (L1D=1 & L1D=0, >=1200 randomized M3 bursts each, 0 stale reads)!"
