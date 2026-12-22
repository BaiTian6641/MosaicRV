# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# verify/v58_linux_rt/Makefile -- Lake Wingra v5.8 Suite C: Real Sv39
# OpenSBI M-Mode + High-Half S-Mode Linux/RT-Linux (`PREEMPT_RT`) Suite.
# ============================================================================

BENCH_DIR     := $(abspath ../..)
WT_ROOT       := $(abspath $(BENCH_DIR)/../../../..)
RTL_DIR       := $(BENCH_DIR)/rtl
CORE_DIR      := $(WT_ROOT)/rtl/core
COMM_DIR      := $(WT_ROOT)/rtl/common
VERIFY_DIR    := $(abspath .)
BUILD_ROOT    ?= /tmp/v58_verif_sys/v58_linux_rt
PACK_INC_DIR  ?= $(abspath $(BENCH_DIR)/../../../../../wt_chimera_v32/sw/packs_v32/generated)

VERILATOR     ?= verilator
PYTHON        ?= python3
RISCV_GCC     ?= riscv64-elf-gcc
RISCV_OBJCPY  ?= riscv64-elf-objcopy
RISCV_OBJDUMP ?= riscv64-elf-objdump
JOBS          ?= 8

CANON_RTL := \
	$(CORE_DIR)/mosaic_pkg.sv \
	$(COMM_DIR)/mosaic_icg.sv \
	$(CORE_DIR)/mosaic_decoder.sv \
	$(CORE_DIR)/mosaic_alu.sv \
	$(CORE_DIR)/mosaic_branch_cmp.sv \
	$(CORE_DIR)/mosaic_branch_target.sv \
	$(CORE_DIR)/mosaic_muldiv.sv \
	$(CORE_DIR)/mosaic_amo_alu.sv \
	$(CORE_DIR)/mosaic_ptw.sv \
	$(CORE_DIR)/mosaic_ptw2.sv \
	$(CORE_DIR)/mosaic_tlb.sv \
	$(CORE_DIR)/mosaic_pmp.sv \
	$(CORE_DIR)/mosaic_tile_l0_bank.sv \
	$(CORE_DIR)/mosaic_tile_l0.sv

SOC_RTL := $(addprefix $(BENCH_DIR)/,$(shell grep -v '^\#' $(RTL_DIR)/rtl_sources.f | grep -v '^[[:space:]]*$$'))

INC_FLAGS := \
	-I$(BENCH_DIR)/config -I$(COMM_DIR) -I$(CORE_DIR) \
	-I$(RTL_DIR) -I$(RTL_DIR)/chimera_v32 -I$(RTL_DIR)/mcu_core \
	-I$(RTL_DIR)/mem -I$(RTL_DIR)/soc -I$(RTL_DIR)/periph/hyperpio -I$(RTL_DIR)/linux_soc

FW_ARCH := -march=rv64imac_zicsr_zifencei_zba_zbb_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax

PACKS_HDR   := $(BUILD_ROOT)/v58_rt_packs.h
BOOTROM_HEX := $(BUILD_ROOT)/bootrom_v58_rt.hex
SBI_ELF     := $(BUILD_ROOT)/opensbi_m.elf
SBI_BIN     := $(BUILD_ROOT)/opensbi_m.bin
KERN_ELF    := $(BUILD_ROOT)/linux_rt_s.elf
KERN_BIN    := $(BUILD_ROOT)/linux_rt_s.bin
SIM_BIN     := $(BUILD_ROOT)/obj_rt/Vtb_w15_v58_linux_rt
JSON_OUT    := $(BUILD_ROOT)/v58_suite_c_linux_rt.json

.PHONY: all fw check_fp64 sim run clean

all: run

$(PACKS_HDR): $(VERIFY_DIR)/gen_rt_packs.py $(PACK_INC_DIR)/ebpf_v32.cp32 $(PACK_INC_DIR)/wasm2_v32.cp32
	@mkdir -p $(BUILD_ROOT)
	$(PYTHON) -B $(VERIFY_DIR)/gen_rt_packs.py \
	  --ebpf-cp32 $(PACK_INC_DIR)/ebpf_v32.cp32 \
	  --wasm-cp32 $(PACK_INC_DIR)/wasm2_v32.cp32 \
	  --out       $@

$(BOOTROM_HEX): $(BENCH_DIR)/verify/fw_v55_bootrom.S $(BENCH_DIR)/fw/rtos/elf2hex64.py
	@mkdir -p $(BUILD_ROOT)
	$(RISCV_GCC) $(FW_ARCH) -Os -nostdlib -nostartfiles -Ttext=0x80000000 \
	  $(BENCH_DIR)/verify/fw_v55_bootrom.S -o $(BUILD_ROOT)/bootrom_v58_rt.elf
	$(RISCV_OBJCPY) -O binary $(BUILD_ROOT)/bootrom_v58_rt.elf $(BUILD_ROOT)/bootrom_v58_rt.bin
	$(PYTHON) -B $(BENCH_DIR)/fw/rtos/elf2hex64.py $(BUILD_ROOT)/bootrom_v58_rt.bin $@ 2048

$(SBI_BIN): $(VERIFY_DIR)/fw_v58_opensbi_m.S $(VERIFY_DIR)/fw_v58_opensbi_m.c \
            $(VERIFY_DIR)/opensbi_m.ld $(PACKS_HDR)
	@mkdir -p $(BUILD_ROOT)
	$(RISCV_GCC) $(FW_ARCH) -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles \
	  -Wall -Wextra -I$(BUILD_ROOT) -T $(VERIFY_DIR)/opensbi_m.ld \
	  $(VERIFY_DIR)/fw_v58_opensbi_m.S $(VERIFY_DIR)/fw_v58_opensbi_m.c -o $(SBI_ELF)
	$(RISCV_OBJCPY) -O binary $(SBI_ELF) $@

$(KERN_BIN): $(VERIFY_DIR)/fw_v58_linux_rt_s.S $(VERIFY_DIR)/fw_v58_linux_rt_s.c \
             $(VERIFY_DIR)/linux_rt_s.ld
	@mkdir -p $(BUILD_ROOT)
	$(RISCV_GCC) $(FW_ARCH) -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles \
	  -Wall -Wextra -T $(VERIFY_DIR)/linux_rt_s.ld \
	  $(VERIFY_DIR)/fw_v58_linux_rt_s.S $(VERIFY_DIR)/fw_v58_linux_rt_s.c -o $(KERN_ELF)
	$(RISCV_OBJCPY) -O binary $(KERN_ELF) $@

fw: $(BOOTROM_HEX) $(SBI_BIN) $(KERN_BIN)

check_fp64: fw
	@c1="$$($(RISCV_OBJDUMP) -d $(SBI_ELF)  | grep -E '\b(fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fcvt\.[a-z0-9]+\.d|fcvt\.d\.[a-z0-9]+|feq\.d|flt\.d|fle\.d|fmv\.x\.d|fmv\.d\.x|fsgnj[nx]?\.d|fclass\.d)\b' | wc -l | tr -d ' ')"; \
	 c2="$$($(RISCV_OBJDUMP) -d $(KERN_ELF) | grep -E '\b(fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fcvt\.[a-z0-9]+\.d|fcvt\.d\.[a-z0-9]+|feq\.d|flt\.d|fle\.d|fmv\.x\.d|fmv\.d\.x|fsgnj[nx]?\.d|fclass\.d)\b' | wc -l | tr -d ' ')"; \
	 echo "SUITE_C_OPENSBI_FP64_INSNS=$$c1 SUITE_C_LINUX_RT_FP64_INSNS=$$c2"; \
	 test "$$c1" = "0" && test "$$c2" = "0"

$(SIM_BIN): $(CANON_RTL) $(SOC_RTL) $(VERIFY_DIR)/tb_w15_v58_linux_rt.cpp $(BOOTROM_HEX)
	@mkdir -p $(BUILD_ROOT)/obj_rt
	$(VERILATOR) --cc --exe --build -Wall -Wno-DECLFILENAME -j $(JOBS) \
	  $(INC_FLAGS) \
	  -DSIM_EXT_USB_CLK -DTANG_DUAL_CS_PSRAM \
	  -GCLK_HZ=12500000 -GUART_BAUD_DIV=16 -GWS2812_RST_CYC=400 \
	  -GPOR_CYCLES=16 -GBTN_DEBOUNCE_CYC=8 \
	  -GUSE_ONCHIP_MAIN_SRAM=0 -GDDR_SIM_WORDS=524288 -GSIM_DDR_LATENCY=0 \
	  -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 -GCHIMERA_V32_NANO_EN=1 -GUOC_KB=8 -GEXT_DMA_EN=1 \
	  -GINIT_HEX='"$(BOOTROM_HEX)"' \
	  --Mdir $(BUILD_ROOT)/obj_rt --top-module tang_console_138k_soc_top \
	  -CFLAGS "-std=c++17 -O2 -Wall -Wextra -DSIM_UART_BAUD_DIV=16" \
	  $(CANON_RTL) $(SOC_RTL) $(VERIFY_DIR)/tb_w15_v58_linux_rt.cpp \
	  -o Vtb_w15_v58_linux_rt

sim: $(SIM_BIN)

run: check_fp64 $(SIM_BIN)
	$(SIM_BIN) $(SBI_BIN) $(KERN_BIN) $(JSON_OUT)

clean:
	rm -rf $(BUILD_ROOT)
