# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# verify/v58_edge_stress/Makefile -- Lake Wingra v5.8 Suite A:
# Complex Industrial Edge-IoT AI Gateway (eBPF XDP + 128-bit VPU DSP/TinyML +
# 5-ISA Co-Execution & FreeRTOS 4-CSR Preemption + Active Hook CAM + Extreme
# M3-DMA/Sv39/I08/XIP/PSRAM/IRQ Reliability Storm & Perf Profiling).
# ============================================================================

BENCH_DIR    := $(abspath ../..)
WT_ROOT      := $(abspath $(BENCH_DIR)/../../../..)
RTL_DIR      := $(BENCH_DIR)/rtl
VERIFY_DIR   := $(abspath .)
BUILD_ROOT   ?= /tmp/v58_verif_sys/v58_edge_stress

V32_TB_INC   ?= $(abspath $(BENCH_DIR)/../../../../../wt_chimera_v32/sim/tb/w4_v32)
PACK_INC_DIR ?= $(abspath $(BENCH_DIR)/../../../../../wt_chimera_v32/sw/packs_v32/generated)

VERILATOR    ?= verilator
JOBS         ?= 8
UOC_KB       ?= 8

CORE_DIR     := $(WT_ROOT)/rtl/core
COMM_DIR     := $(WT_ROOT)/rtl/common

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
	-I$(BENCH_DIR)/config -I$(COMM_DIR) -I$(CORE_DIR) \
	-I$(RTL_DIR) -I$(RTL_DIR)/chimera_v32 -I$(RTL_DIR)/mcu_core -I$(RTL_DIR)/mem -I$(RTL_DIR)/soc
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra -I$(V32_TB_INC) -I$(PACK_INC_DIR) -DW15_CORE_UOC_KB=$(UOC_KB)

BIN := $(BUILD_ROOT)/obj_uoc$(UOC_KB)k/Vtb_w15_v58_edge_gateway
JSON_OUT ?= $(BUILD_ROOT)/v58_edge_gateway_uoc$(UOC_KB)k.json

.PHONY: all build run clean

all: run

build: $(BIN)

$(BIN): $(FULL_CORE_RTL) $(VERIFY_DIR)/tb_w15_v58_edge_gateway.cpp
	@mkdir -p $(BUILD_ROOT)/obj_uoc$(UOC_KB)k
	$(VERILATOR) $(VFLAGS) --Mdir $(BUILD_ROOT)/obj_uoc$(UOC_KB)k \
		--top-module mcu_core_top \
		-GCHIMERA_V32_NANO_EN=1 -GUOC_KB=$(UOC_KB) -GMMU_EN=1 -GPMP_EN=1 -GL1D_CACHE_EN=1 \
		-CFLAGS "$(CXXFLAGS)" \
		$(FULL_CORE_RTL) $(VERIFY_DIR)/tb_w15_v58_edge_gateway.cpp -o Vtb_w15_v58_edge_gateway

run: $(BIN)
	$(BIN) --json-out $(JSON_OUT)

clean:
	rm -rf $(BUILD_ROOT)
