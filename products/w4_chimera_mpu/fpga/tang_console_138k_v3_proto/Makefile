# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) Flagship Hardware
# Showcase Demo Makefile: RV64IMA + Canonical Chimera-Nano + Preemptive RTOS +
# W3C 3D WebAssembly + ST7735S SPI DMA + USB CDC-ACM + WS2812 + SPI Flash.
# ============================================================================

REPO_ROOT    := $(abspath ../../../..)
CORE_RTL_DIR := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR := $(REPO_ROOT)/rtl/common
BUILD_DIR    := build

VERILATOR    ?= verilator
PYTHON       ?= python3
RISCV_GCC    ?= riscv64-elf-gcc
RISCV_OBJCPY ?= riscv64-elf-objcopy
RISCV_SIZE   ?= riscv64-elf-size
BUILD_JOBS   ?= 8
SIM_BAUD_DIV ?= 16

INC_FLAGS    := -Iconfig -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) -Irtl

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

DEMO_RTL     := rtl/tang_bram_bootrom.sv \
                rtl/tang_l2_cache_64k.sv \
                rtl/tang_ddr3_subsys.sv \
                rtl/tang_tile_l0_wb_bridge.sv \
                rtl/tang_st7735s_spi_dma.sv \
                rtl/tang_ws2812_ctrl.sv \
                rtl/tang_gpio_btn_led.sv \
                rtl/tang_spi_flash.sv \
                rtl/tang_usb_cdc_soft.sv \
                rtl/tang_uart_console.sv \
                rtl/tang_nano_bsram_uoc.sv \
                rtl/tang_rv64i_alu.sv \
                rtl/tang_amo_alu.sv \
                rtl/tang_muldiv_dsp.sv \
                rtl/tang_vpu_128_fpga.sv \
                rtl/rv64imacv_chimera_nano_core.sv \
                rtl/tang_console_138k_demo_top.sv

FW_SRCS      := fw/rtos/start.S \
                fw/rtos/main.c \
                fw/rtos/rtos.c \
                fw/rtos/chimera_pack.c \
                fw/rtos/st7735s_hud.c \
                fw/rtos/renderer_native_sw.c \
                fw/rtos/bare_libc.c \
                fw/rtos/wasm3_runner.c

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

FW_CFLAGS    := -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax \
                -Os -ffunction-sections -fdata-sections -Wl,--gc-sections \
                -Wall -Wextra -ffreestanding -nostdlib -nostartfiles -fno-builtin \
                -Ifw/rtos/bare_include -I$(WASM3_DIR)

FW_HOT_CFLAGS := -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax \
                -O2 -ffunction-sections -fdata-sections -Wall -Wextra \
                -ffreestanding -fno-builtin -Ifw/rtos/bare_include -I$(WASM3_DIR)

WASM3_CFLAGS := -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax \
                -Os -ffunction-sections -fdata-sections -ffreestanding -fno-builtin \
                -Dd_m3HasFloat=0 -Dd_m3CodePageAlignSize=4096 \
                -Dd_m3MaxFunctionStackHeight=512 -Dd_m3VerboseErrorMessages=0 \
                -Dd_m3HasRefTypes=0 -Dd_m3HasMultiMemory=0 -Dd_m3HasMemory64=0 \
                -Dd_m3HasWideArithmetic=0 -Dd_m3HasAtomics=0 -Dd_m3HasExceptionHandling=0 \
                -Dd_m3HasTypedRefs=0 -Dd_m3HasGasMetering=0 -Dd_m3EnableValidation=0 \
                -Dd_m3MaxNativeStack=0 \
                -Wno-unused-parameter -Wno-unused-function -Wno-sign-compare -Wno-type-limits \
                -Ifw/rtos/bare_include -I$(WASM3_DIR)

WASM3_OBJS   := $(patsubst $(WASM3_DIR)/%.c,$(BUILD_DIR)/fw/wasm3_%.o,$(WASM3_SRCS))

.PHONY: help wasm fw lint sim synth oss-bitstream flash-sram flash-spi flash-img r01 verify clean

help:
	@echo "Tang Console 138K RV64IMA + Chimera-Nano 3D Wasm RTOS Showcase:"
	@echo "  make wasm          Build real W3C .wasm 3D binaries & verify bit-exact in Node.js V8"
	@echo "  make fw            Compile RV64IMA Preemptive RTOS firmware (HW + Sim hex)"
	@echo "  make lint          Verilator -Wall zero-warning lint across all SoC RTL"
	@echo "  make sim           Run live cycle-accurate Verilator full-SoC co-simulation"
	@echo "  make synth         Run real Yosys (read_slang + synth_gowin -family gw5a) synthesis"
	@echo "  make oss-bitstream Run full open-source yosys -> nextpnr-himbaechel -> gowin_pack .fs"
	@echo "  make flash-sram    Load open-source .fs into Tang Console 138K volatile SRAM"
	@echo "  make flash-spi     Burn & verify open-source .fs into Tang Console W25Q64 SPI Flash"
	@echo "  make flash-img     Pack signed SPI Flash Wasm container payload"
	@echo "  make r01           Run canonical Project Chimera R01 governance check"
	@echo "  make verify        Run full end-to-end suite (wasm + fw + lint + sim + synth + flash-img + r01)"
	@echo "  make clean         Remove build/ and temporary sim artifacts"

wasm: fw/wasm_3d/wasm_payloads.h fw/thumb2/thumb2_payloads.h

fw/wasm_3d/wasm_payloads.h: fw/wasm_3d/gen_wasm_3d.py fw/wasm_3d/wasm_3d_golden.js
	$(PYTHON) -B fw/wasm_3d/gen_wasm_3d.py

fw/thumb2/thumb2_payloads.h: fw/thumb2/gen_thumb2_pack.py
	$(PYTHON) -B fw/thumb2/gen_thumb2_pack.py

$(BUILD_DIR)/fw/wasm3_%.o: $(WASM3_DIR)/%.c
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(WASM3_CFLAGS) -c -o $@ $<

fw: wasm fw/rtos/firmware.hex $(BUILD_DIR)/fw/firmware_sim.hex

fw/rtos/firmware.hex: $(FW_SRCS) $(WASM3_OBJS) fw/rtos/soc_regs.h fw/rtos/rtos.h fw/rtos/linker.ld fw/wasm_3d/wasm_payloads.h fw/thumb2/thumb2_payloads.h
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FW_CFLAGS) -T fw/rtos/linker.ld -o $(BUILD_DIR)/fw/firmware.elf $(FW_SRCS) $(WASM3_OBJS)
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw/firmware.elf $(BUILD_DIR)/fw/firmware.bin
	$(RISCV_SIZE) $(BUILD_DIR)/fw/firmware.elf
	$(PYTHON) -B fw/rtos/elf2hex64.py $(BUILD_DIR)/fw/firmware.bin fw/rtos/firmware.hex 16384

$(BUILD_DIR)/fw/firmware_sim.hex: $(FW_SRCS) $(WASM3_OBJS) fw/rtos/soc_regs.h fw/rtos/rtos.h fw/rtos/linker.ld fw/wasm_3d/wasm_payloads.h fw/thumb2/thumb2_payloads.h
	@mkdir -p $(BUILD_DIR)/fw
	$(RISCV_GCC) $(FW_CFLAGS) -DSIM_FAST_TIMING -T fw/rtos/linker.ld -o $(BUILD_DIR)/fw/firmware_sim.elf $(FW_SRCS) $(WASM3_OBJS)
	$(RISCV_OBJCPY) -O binary $(BUILD_DIR)/fw/firmware_sim.elf $(BUILD_DIR)/fw/firmware_sim.bin
	$(PYTHON) -B fw/rtos/elf2hex64.py $(BUILD_DIR)/fw/firmware_sim.bin $(BUILD_DIR)/fw/firmware_sim.hex 16384

lint: fw
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME $(INC_FLAGS) \
	  --top-module tang_console_138k_demo_top $(CANON_RTL) $(DEMO_RTL)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -DSIM_EXT_USB_CLK -DTANG138K_ENABLE_DDR3_PINS \
	  $(INC_FLAGS) --top-module tang_console_138k_demo_top $(CANON_RTL) $(DEMO_RTL)
	@echo "PASS: Verilator -Wall lint clean (0 warnings, 0 errors)."

sim: fw
	@mkdir -p $(BUILD_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME --pins-inout-enables -DSIM_EXT_USB_CLK \
	  -GUART_BAUD_DIV=$(SIM_BAUD_DIV) \
	  -GPOR_CYCLES=16 -GBTN_DEBOUNCE_CYC=8 -GBTN_SOFTRST_CYC=500000 \
	  '-GINIT_HEX="$(BUILD_DIR)/fw/firmware_sim.hex"' \
	  --Mdir $(BUILD_DIR)/sim -o sim_tang_console_demo \
	  --top-module tang_console_138k_demo_top $(INC_FLAGS) \
	  -CFLAGS "-O3 -std=c++17 -DSIM_UART_BAUD_DIV=$(SIM_BAUD_DIV)" \
	  $(CANON_RTL) $(DEMO_RTL) verify/tb_tang_console_demo.cpp
	./$(BUILD_DIR)/sim/sim_tang_console_demo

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

verify: wasm fw lint sim synth flash-img r01
	@echo "PASS: Tang Console 138K Chimera-Nano Flagship Demo full verification PASSED!"

clean:
	rm -rf $(BUILD_DIR) fw/rtos/firmware_sim.hex
