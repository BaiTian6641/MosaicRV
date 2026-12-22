# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# verify/v32_nano/Makefile -- W1.5 Lake Wingra Chimera-Nano v3.2 Verification
# Suite (SKU UOC_KB = 0 / 8 / 16 KiB, <8c XIP ISR preemption, 4-CSR 32B RTOS
# multi-container switch, and strict RV64IMACBF LP64 FP64_INSNS == 0 proof).
# ============================================================================

BENCH_DIR    := $(abspath ../..)
WT_ROOT      := $(abspath $(BENCH_DIR)/../../../..)
RTL_DIR      := $(BENCH_DIR)/rtl
VERIFY_DIR   := $(abspath .)
BUILD_ROOT   ?= /tmp/v32_build_sim/w15_nano_v32

# Shared v3.2 testbench headers & generated CP32 pack bundle (override if needed)
V32_TB_INC   ?= $(abspath $(BENCH_DIR)/../../../../../wt_chimera_v32/sim/tb/w4_v32)
PACK_INC_DIR ?= $(abspath $(BENCH_DIR)/../../../../../wt_chimera_v32/sw/packs_v32/generated)

VERILATOR    ?= verilator
RISCV_GCC    ?= riscv64-elf-gcc
RISCV_OBJDUMP?= riscv64-elf-objdump
JOBS         ?= 8

NANO_V32_RTL := \
	$(WT_ROOT)/rtl/common/mosaic_icg.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_v32_pkg.sv \
	$(RTL_DIR)/chimera_v32/mosaic_slot0_hook_cam_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_ucode_patch_ctrl_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_bndry_predec_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_d0_slicer_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_d1_d2_pipe_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_microstate_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_dyn_engine_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_d3_fuser.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_elastic_q_v32.sv \
	$(RTL_DIR)/chimera_v32/mosaic_chimera_v32_fe_top.sv \
	$(RTL_DIR)/mcu_core/mcu_chimera_v32_nano_wrap.sv

VFLAGS := --cc --exe --build -Wall -Wno-DECLFILENAME -j $(JOBS) \
	-I$(RTL_DIR)/chimera_v32 -I$(RTL_DIR)/mcu_core
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra -I$(V32_TB_INC) -I$(PACK_INC_DIR)

.PHONY: all signoff clean check_fw_fp64 run_uoc0k run_uoc8k run_uoc16k

all: signoff

signoff: check_fw_fp64 run_uoc0k run_uoc8k run_uoc16k
	python3 -B $(V32_TB_INC)/merge_v32_signoff.py \
		--out $(VERIFY_DIR)/w15_nano_v32_signoff.json \
		--single w15_nano_v32_uoc0k=$(BUILD_ROOT)/w15_nano_v32_uoc0k.json \
		--single w15_nano_v32_uoc8k=$(BUILD_ROOT)/w15_nano_v32_uoc8k.json \
		--single w15_nano_v32_uoc16k=$(BUILD_ROOT)/w15_nano_v32_uoc16k.json

# 1. Bare-metal RV64IMACBF LP64 firmware compile & strict FP64_INSNS == 0 gate
check_fw_fp64: $(VERIFY_DIR)/fw_v32_nano_rtos_check.c
	@mkdir -p $(BUILD_ROOT)
	$(RISCV_GCC) -ffreestanding -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64 -O2 -Wall -Wextra -Werror \
		-c $(VERIFY_DIR)/fw_v32_nano_rtos_check.c -o $(BUILD_ROOT)/fw_v32_nano_rtos_check.o
	$(RISCV_OBJDUMP) -d $(BUILD_ROOT)/fw_v32_nano_rtos_check.o > $(BUILD_ROOT)/fw_v32_nano_rtos_check.dis
	@python3 -c 'import re, sys; txt = open("$(BUILD_ROOT)/fw_v32_nano_rtos_check.dis").read(); \
		hits = re.findall(r"\b(?:fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fcvt\.[a-z]+\.d|fcvt\.d\.[a-z]+|fmv\.x\.d|fmv\.d\.x|feq\.d|flt\.d|fle\.d|fmin\.d|fmax\.d|fsgnj[nx]?\.d|fclass\.d)\b", txt); \
		print(f"FW_LP64_FP64_INSNS={len(hits)}"); sys.exit(1 if hits else 0)'

# Host-compiled integer Soft-FP64 helper object (linked into C++ Verilator TB)
$(BUILD_ROOT)/fw_soft_fp64_host.o: $(VERIFY_DIR)/fw_v32_nano_rtos_check.c
	@mkdir -p $(BUILD_ROOT)
	cc -O2 -Wall -Wextra -c $(VERIFY_DIR)/fw_v32_nano_rtos_check.c -o $@

define BUILD_NANO_SKU
$(BUILD_ROOT)/uoc$(1)k/Vtb_w15_nano: $(NANO_V32_RTL) $(VERIFY_DIR)/tb_w15_nano_v32.cpp $(BUILD_ROOT)/fw_soft_fp64_host.o
	@mkdir -p $(BUILD_ROOT)/uoc$(1)k
	$(VERILATOR) $(VFLAGS) --Mdir $(BUILD_ROOT)/uoc$(1)k \
		--top-module mcu_chimera_v32_nano_wrap \
		-GUOC_KB=$(1) -GOUT_W=2 -GIC_EN_HW=1 -GICG_EN=1 \
		-CFLAGS "$(CXXFLAGS) -DW15_NANO_UOC_KB=$(1)" \
		-LDFLAGS "$(BUILD_ROOT)/fw_soft_fp64_host.o" \
		$(NANO_V32_RTL) $(VERIFY_DIR)/tb_w15_nano_v32.cpp -o Vtb_w15_nano

run_uoc$(1)k: $(BUILD_ROOT)/uoc$(1)k/Vtb_w15_nano
	$(BUILD_ROOT)/uoc$(1)k/Vtb_w15_nano --json-out $(BUILD_ROOT)/w15_nano_v32_uoc$(1)k.json
endef

$(eval $(call BUILD_NANO_SKU,0))
$(eval $(call BUILD_NANO_SKU,8))
$(eval $(call BUILD_NANO_SKU,16))

clean:
	rm -rf $(BUILD_ROOT)
