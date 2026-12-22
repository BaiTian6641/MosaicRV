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
BUILD_ROOT   ?= /tmp/v32_w2_w15_verif/v32_nano

# Shared v3.2 testbench headers & generated CP32 pack bundle (override if needed)
V32_TB_INC   ?= $(abspath $(BENCH_DIR)/../../../../../wt_chimera_v32/sim/tb/w4_v32)
PACK_INC_DIR ?= $(abspath $(BENCH_DIR)/../../../../../wt_chimera_v32/sw/packs_v32/generated)

VERILATOR    ?= verilator
RISCV_GCC    ?= riscv64-elf-gcc
RISCV_OBJDUMP?= riscv64-elf-objdump
JOBS         ?= 8

CORE_DIR     := $(WT_ROOT)/rtl/core
COMM_DIR     := $(WT_ROOT)/rtl/common

NANO_V32_RTL := \
	$(COMM_DIR)/mosaic_icg.sv \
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

FULL_CORE_RTL := \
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
	$(CORE_DIR)/mosaic_tile_l0.sv \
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
	$(RTL_DIR)/mcu_core/mcu_core_pkg.sv \
	$(RTL_DIR)/mcu_core/mcu_amo_alu.sv \
	$(RTL_DIR)/mcu_core/mcu_muldiv_dsp.sv \
	$(RTL_DIR)/mcu_core/mcu_bpu.sv \
	$(RTL_DIR)/mcu_core/mcu_fp_lane.sv \
	$(RTL_DIR)/mcu_core/mcu_fp_divsqrt.sv \
	$(RTL_DIR)/mcu_core/mcu_fpr_rf.sv \
	$(RTL_DIR)/mcu_core/mcu_vpu_128.sv \
	$(RTL_DIR)/mcu_core/mcu_icache_32k.sv \
	$(RTL_DIR)/mcu_core/mcu_if_stage.sv \
	$(RTL_DIR)/mcu_core/mcu_id_rf_stage.sv \
	$(RTL_DIR)/mcu_core/mcu_ex_stage.sv \
	$(RTL_DIR)/mem/w4_tile_l0_data_gw5a.sv \
	$(RTL_DIR)/mcu_core/mcu_lsu_1p5.sv \
	$(RTL_DIR)/mcu_core/mcu_l1d_cache_16k.sv \
	$(RTL_DIR)/mcu_core/mcu_mmu_wrap.sv \
	$(RTL_DIR)/mcu_core/mcu_csr_pmu_trap.sv \
	$(RTL_DIR)/mcu_core/mcu_chimera_v32_nano_wrap.sv \
	$(RTL_DIR)/mcu_core/mcu_chimera_fe.sv \
	$(RTL_DIR)/mcu_core/mcu_core_top.sv

VFLAGS := --cc --exe --build -Wall -Wno-DECLFILENAME -j $(JOBS) \
	-I$(RTL_DIR)/chimera_v32 -I$(RTL_DIR)/mcu_core
FULL_VFLAGS := --cc --exe --build -Wall -Wno-DECLFILENAME -j $(JOBS) \
	-I$(BENCH_DIR)/config -I$(COMM_DIR) -I$(CORE_DIR) \
	-I$(RTL_DIR) -I$(RTL_DIR)/chimera_v32 -I$(RTL_DIR)/mcu_core -I$(RTL_DIR)/mem -I$(RTL_DIR)/soc
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra -I$(V32_TB_INC) -I$(PACK_INC_DIR)

.PHONY: all signoff full_core clean check_fw_fp64 run_uoc0k run_uoc8k run_uoc16k \
        run_full_uoc0k run_full_uoc8k run_full_uoc16k

all: signoff full_core

signoff: check_fw_fp64 run_uoc0k run_uoc8k run_uoc16k
	python3 -B $(V32_TB_INC)/merge_v32_signoff.py \
		--out $(VERIFY_DIR)/w15_nano_v32_signoff.json \
		--single w15_nano_v32_uoc0k=$(BUILD_ROOT)/w15_nano_v32_uoc0k.json \
		--single w15_nano_v32_uoc8k=$(BUILD_ROOT)/w15_nano_v32_uoc8k.json \
		--single w15_nano_v32_uoc16k=$(BUILD_ROOT)/w15_nano_v32_uoc16k.json

full_core: check_fw_fp64 run_full_uoc0k run_full_uoc8k run_full_uoc16k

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

define BUILD_FULL_CORE_SKU
$(BUILD_ROOT)/full_core_uoc$(1)k/Vtb_w15_full_core: $(FULL_CORE_RTL) $(VERIFY_DIR)/tb_w15_v57_full_core.cpp
	@mkdir -p $(BUILD_ROOT)/full_core_uoc$(1)k
	$(VERILATOR) $(FULL_VFLAGS) --Mdir $(BUILD_ROOT)/full_core_uoc$(1)k \
		--top-module mcu_core_top \
		-GCHIMERA_V32_NANO_EN=1 -GUOC_KB=$(1) -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 \
		-CFLAGS "$(CXXFLAGS) -DW15_CORE_UOC_KB=$(1)" \
		$(FULL_CORE_RTL) $(VERIFY_DIR)/tb_w15_v57_full_core.cpp -o Vtb_w15_full_core

run_full_uoc$(1)k: $(BUILD_ROOT)/full_core_uoc$(1)k/Vtb_w15_full_core
	$(BUILD_ROOT)/full_core_uoc$(1)k/Vtb_w15_full_core --json-out $(BUILD_ROOT)/w15_v57_full_core_uoc$(1)k.json
endef

$(eval $(call BUILD_FULL_CORE_SKU,0))
$(eval $(call BUILD_FULL_CORE_SKU,8))
$(eval $(call BUILD_FULL_CORE_SKU,16))

clean:
	rm -rf $(BUILD_ROOT)
