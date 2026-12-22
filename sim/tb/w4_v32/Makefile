# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/tb/w4_v32/Makefile -- Chimera v3.2 & Programmable Microcode Verilator
# Verification Suite (`-Wall`, `H0 == H1 --timing`, all obj dirs in /tmp).
# ============================================================================

ROOT_DIR     := $(abspath ../../..)
BUILD_ROOT   ?= /tmp/v32_build_sim
SIGNOFF_DIR  := $(ROOT_DIR)/results/signoff/v32
TB_DIR       := $(ROOT_DIR)/sim/tb/w4_v32
PACK_INC_DIR := $(ROOT_DIR)/sw/packs_v32/generated

# Official ICsprout55 55nm Hard SRAM Behavioral Models (override via SRAM_DIR env)
SRAM_DIR     ?= $(HOME)/mosaic-ref/pdk/ics55_ecos_sram/macros
SRAM_256x128 := $(SRAM_DIR)/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/verilog/ics55_ecos_sram_256x128_m4.v
SRAM_512x64  := $(SRAM_DIR)/ics55_ecos_sram_512x64_m4/ics55_ecos_sram_512x64_m4/verilog/ics55_ecos_sram_512x64_m4.v

VERILATOR    ?= verilator
JOBS         ?= 8

V32_RTL_SRCS := \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_v32_pkg.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_bndry_predec_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_d0_slicer_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_d1_d2_pipe_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_microstate_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_dyn_engine_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_d3_fuser.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_elastic_q_v32.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_v32_fe_top.sv \
	$(ROOT_DIR)/rtl/core/chimera/mosaic_chimera_uop_cache.sv \
	$(TB_DIR)/tb_v32_fe_unified_top.sv

V32_INC_FLAGS := \
	-I$(ROOT_DIR)/rtl/core/chimera \
	-I$(ROOT_DIR)/rtl/common \
	-I$(ROOT_DIR)/rtl/core/sram \
	-I$(ROOT_DIR)/products/w4_chimera_mpu/nodes/icsprout55

V32_H1_SRCS := \
	$(ROOT_DIR)/products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \
	$(ROOT_DIR)/products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \
	$(SRAM_256x128) \
	$(SRAM_512x64)

V32_COMMON_VFLAGS := --cc --exe --build --timing -Wall -Wno-DECLFILENAME -j $(JOBS) $(V32_INC_FLAGS)
# Official vendor SRAM .v behavioral models waived strictly via v32_ics55_lint.vlt
V32_H1_VFLAGS := $(TB_DIR)/v32_ics55_lint.vlt -Wno-SPECIFYIGN -Wno-TIMESCALEMOD -DUSE_ICS55_SRAM_MACROS

CXXFLAGS_BASE := -std=c++17 -O2 -Wall -Wextra -I$(TB_DIR) -I$(PACK_INC_DIR)

.PHONY: all signoff clean \
	run_errata_h0 run_errata_h1 \
	run_fe_omni4w_h0 run_fe_omni4w_h1 \
	run_fe_pod8w_h0 run_fe_pod8w_h1 \
	run_fe_nano0k_h0 run_fe_nano8k_h0 run_fe_nano8k_h1 run_fe_nano16k_h0 \
	run_ebpf_omni4w_h0 run_ebpf_omni4w_h1 \
	run_ebpf_pod8w_h0 run_ebpf_pod8w_h1 \
	run_ebpf_nano0k_h0 run_ebpf_nano8k_h0 run_ebpf_nano8k_h1 \
	run_ebpf_extreme_omni4w_h0 run_ebpf_extreme_omni4w_h1 \
	run_ebpf_extreme_pod8w_h0 run_ebpf_extreme_pod8w_h1 \
	run_ebpf_extreme_nano0k_h0 run_ebpf_extreme_nano8k_h0 run_ebpf_extreme_nano8k_h1

all: signoff

V32_TB_DEPS := \
	$(TB_DIR)/v32_test_vectors.hpp \
	$(TB_DIR)/v32_ebpf_vectors.hpp \
	$(TB_DIR)/v32_pkg_mirror.hpp \
	$(TB_DIR)/v32_mini_exec.hpp \
	$(TB_DIR)/v32_signoff_report.hpp \
	$(PACK_INC_DIR)/packs_v32_bundle.h

# ----------------------------------------------------------------------------
# 1. Programmable Microcode & Post-Silicon Errata Patching (H0 & H1 --timing)
# ----------------------------------------------------------------------------
$(BUILD_ROOT)/errata_h0/Vtb_v32_errata: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ucode_errata_patch.cpp
	@mkdir -p $(BUILD_ROOT)/errata_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/errata_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ucode_errata_patch.cpp -o Vtb_v32_errata

$(BUILD_ROOT)/errata_h1/Vtb_v32_errata: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ucode_errata_patch.cpp
	@mkdir -p $(BUILD_ROOT)/errata_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/errata_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ucode_errata_patch.cpp -o Vtb_v32_errata

run_errata_h0: $(BUILD_ROOT)/errata_h0/Vtb_v32_errata
	$(BUILD_ROOT)/errata_h0/Vtb_v32_errata --json-out $(BUILD_ROOT)/errata_h0.json

run_errata_h1: $(BUILD_ROOT)/errata_h1/Vtb_v32_errata
	$(BUILD_ROOT)/errata_h1/Vtb_v32_errata --json-out $(BUILD_ROOT)/errata_h1.json

# ----------------------------------------------------------------------------
# 2. Unified Frontend: Omni 4W (H0 & H1 --timing)
# ----------------------------------------------------------------------------
$(BUILD_ROOT)/fe_omni4w_h0/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_omni4w_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/fe_omni4w_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=4 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

$(BUILD_ROOT)/fe_omni4w_h1/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_omni4w_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/fe_omni4w_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=4 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

run_fe_omni4w_h0: $(BUILD_ROOT)/fe_omni4w_h0/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_omni4w_h0/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_omni4w_h0.json

run_fe_omni4w_h1: $(BUILD_ROOT)/fe_omni4w_h1/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_omni4w_h1/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_omni4w_h1.json

# ----------------------------------------------------------------------------
# 3. Unified Frontend: W8 Pod 8W (H0 & H1 --timing)
# ----------------------------------------------------------------------------
$(BUILD_ROOT)/fe_pod8w_h0/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_pod8w_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/fe_pod8w_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=8 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=8 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

$(BUILD_ROOT)/fe_pod8w_h1/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_pod8w_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/fe_pod8w_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=8 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=8 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

run_fe_pod8w_h0: $(BUILD_ROOT)/fe_pod8w_h0/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_pod8w_h0/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_pod8w_h0.json

run_fe_pod8w_h1: $(BUILD_ROOT)/fe_pod8w_h1/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_pod8w_h1/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_pod8w_h1.json

# ----------------------------------------------------------------------------
# 4. Unified Frontend: Profile A Nano (0 KB, 8 KB H0/H1, 16 KB UOC SKUs)
# ----------------------------------------------------------------------------
$(BUILD_ROOT)/fe_nano0k_h0/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_nano0k_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/fe_nano0k_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

$(BUILD_ROOT)/fe_nano8k_h0/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_nano8k_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/fe_nano8k_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=8 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=8 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

$(BUILD_ROOT)/fe_nano8k_h1/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_nano8k_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/fe_nano8k_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=8 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=8 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

$(BUILD_ROOT)/fe_nano16k_h0/Vtb_v32_fe: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_fe_unified.cpp
	@mkdir -p $(BUILD_ROOT)/fe_nano16k_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/fe_nano16k_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=16 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=16 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_fe_unified.cpp -o Vtb_v32_fe

run_fe_nano0k_h0: $(BUILD_ROOT)/fe_nano0k_h0/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_nano0k_h0/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_nano0k_h0.json

run_fe_nano8k_h0: $(BUILD_ROOT)/fe_nano8k_h0/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_nano8k_h0/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_nano8k_h0.json

run_fe_nano8k_h1: $(BUILD_ROOT)/fe_nano8k_h1/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_nano8k_h1/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_nano8k_h1.json

run_fe_nano16k_h0: $(BUILD_ROOT)/fe_nano16k_h0/Vtb_v32_fe
	cd $(ROOT_DIR) && $(BUILD_ROOT)/fe_nano16k_h0/Vtb_v32_fe --json-out $(BUILD_ROOT)/fe_nano16k_h0.json

# ----------------------------------------------------------------------------
# 5. RFC 9669 eBPF Functional + High-Intensity Stress + Sandbox (H0 & H1)
# ----------------------------------------------------------------------------
$(BUILD_ROOT)/ebpf_omni4w_h0/Vtb_v32_ebpf: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_stress.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_omni4w_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_omni4w_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=4 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_stress.cpp -o Vtb_v32_ebpf

$(BUILD_ROOT)/ebpf_omni4w_h1/Vtb_v32_ebpf: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_stress.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_omni4w_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_omni4w_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=4 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_stress.cpp -o Vtb_v32_ebpf

$(BUILD_ROOT)/ebpf_pod8w_h0/Vtb_v32_ebpf: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_stress.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_pod8w_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_pod8w_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=8 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=8 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_stress.cpp -o Vtb_v32_ebpf

$(BUILD_ROOT)/ebpf_pod8w_h1/Vtb_v32_ebpf: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_stress.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_pod8w_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_pod8w_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=8 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=8 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_stress.cpp -o Vtb_v32_ebpf

$(BUILD_ROOT)/ebpf_nano0k_h0/Vtb_v32_ebpf: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_stress.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_nano0k_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_nano0k_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_stress.cpp -o Vtb_v32_ebpf

$(BUILD_ROOT)/ebpf_nano8k_h0/Vtb_v32_ebpf: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_stress.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_nano8k_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_nano8k_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=8 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=8 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_stress.cpp -o Vtb_v32_ebpf

$(BUILD_ROOT)/ebpf_nano8k_h1/Vtb_v32_ebpf: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_stress.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_nano8k_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_nano8k_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=8 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=8 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_stress.cpp -o Vtb_v32_ebpf

run_ebpf_omni4w_h0: $(BUILD_ROOT)/ebpf_omni4w_h0/Vtb_v32_ebpf
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_omni4w_h0/Vtb_v32_ebpf --json-out $(BUILD_ROOT)/ebpf_omni4w_h0.json

run_ebpf_omni4w_h1: $(BUILD_ROOT)/ebpf_omni4w_h1/Vtb_v32_ebpf
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_omni4w_h1/Vtb_v32_ebpf --json-out $(BUILD_ROOT)/ebpf_omni4w_h1.json

run_ebpf_pod8w_h0: $(BUILD_ROOT)/ebpf_pod8w_h0/Vtb_v32_ebpf
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_pod8w_h0/Vtb_v32_ebpf --json-out $(BUILD_ROOT)/ebpf_pod8w_h0.json

run_ebpf_pod8w_h1: $(BUILD_ROOT)/ebpf_pod8w_h1/Vtb_v32_ebpf
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_pod8w_h1/Vtb_v32_ebpf --json-out $(BUILD_ROOT)/ebpf_pod8w_h1.json

run_ebpf_nano0k_h0: $(BUILD_ROOT)/ebpf_nano0k_h0/Vtb_v32_ebpf
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_nano0k_h0/Vtb_v32_ebpf --json-out $(BUILD_ROOT)/ebpf_nano0k_h0.json

run_ebpf_nano8k_h0: $(BUILD_ROOT)/ebpf_nano8k_h0/Vtb_v32_ebpf
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_nano8k_h0/Vtb_v32_ebpf --json-out $(BUILD_ROOT)/ebpf_nano8k_h0.json

run_ebpf_nano8k_h1: $(BUILD_ROOT)/ebpf_nano8k_h1/Vtb_v32_ebpf
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_nano8k_h1/Vtb_v32_ebpf --json-out $(BUILD_ROOT)/ebpf_nano8k_h1.json

# ----------------------------------------------------------------------------
# 6. Extreme High-Difficulty RFC 9669 eBPF Fuzz, Straddle, 2048-Pkt XDP,
#    Hot-Reload/Aliasing & Adversarial Sandbox/IRQ Storm (H0 & H1 --timing)
# ----------------------------------------------------------------------------
$(BUILD_ROOT)/ebpf_extreme_omni4w_h0/Vtb_v32_ebpf_extreme: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_extreme_omni4w_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_extreme_omni4w_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=4 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp -o Vtb_v32_ebpf_extreme

$(BUILD_ROOT)/ebpf_extreme_omni4w_h1/Vtb_v32_ebpf_extreme: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_extreme_omni4w_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_extreme_omni4w_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=4 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=4 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp -o Vtb_v32_ebpf_extreme

$(BUILD_ROOT)/ebpf_extreme_pod8w_h0/Vtb_v32_ebpf_extreme: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_extreme_pod8w_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_extreme_pod8w_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=8 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=8 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp -o Vtb_v32_ebpf_extreme

$(BUILD_ROOT)/ebpf_extreme_pod8w_h1/Vtb_v32_ebpf_extreme: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_extreme_pod8w_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_extreme_pod8w_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=0 -GOUT_W=8 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=0 -DV32_OUT_W=8 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp -o Vtb_v32_ebpf_extreme

$(BUILD_ROOT)/ebpf_extreme_nano0k_h0/Vtb_v32_ebpf_extreme: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_extreme_nano0k_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_extreme_nano0k_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=0 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=0 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp -o Vtb_v32_ebpf_extreme

$(BUILD_ROOT)/ebpf_extreme_nano8k_h0/Vtb_v32_ebpf_extreme: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_extreme_nano8k_h0
	$(VERILATOR) $(V32_COMMON_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_extreme_nano8k_h0 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=8 -GUSE_HARD_SRAM=0 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=8 -DV32_BUILD_MODE_STR=\\\"H0\\\"" \
		$(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp -o Vtb_v32_ebpf_extreme

$(BUILD_ROOT)/ebpf_extreme_nano8k_h1/Vtb_v32_ebpf_extreme: $(V32_RTL_SRCS) $(V32_TB_DEPS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp
	@mkdir -p $(BUILD_ROOT)/ebpf_extreme_nano8k_h1
	$(VERILATOR) $(V32_COMMON_VFLAGS) $(V32_H1_VFLAGS) --Mdir $(BUILD_ROOT)/ebpf_extreme_nano8k_h1 \
		--top-module tb_v32_fe_unified_top \
		-GPROFILE_NANO=1 -GOUT_W=2 -GNANO_UOC_KB=8 -GUSE_HARD_SRAM=1 \
		-CFLAGS "$(CXXFLAGS_BASE) -DV32_PROFILE_NANO=1 -DV32_OUT_W=2 -DV32_NANO_UOC_KB=8 -DV32_BUILD_MODE_STR=\\\"H1_TIMING\\\"" \
		$(V32_H1_SRCS) $(V32_RTL_SRCS) $(TB_DIR)/tb_v32_ebpf_extreme.cpp -o Vtb_v32_ebpf_extreme

run_ebpf_extreme_omni4w_h0: $(BUILD_ROOT)/ebpf_extreme_omni4w_h0/Vtb_v32_ebpf_extreme
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_extreme_omni4w_h0/Vtb_v32_ebpf_extreme --json-out $(BUILD_ROOT)/ebpf_extreme_omni4w_h0.json

run_ebpf_extreme_omni4w_h1: $(BUILD_ROOT)/ebpf_extreme_omni4w_h1/Vtb_v32_ebpf_extreme
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_extreme_omni4w_h1/Vtb_v32_ebpf_extreme --json-out $(BUILD_ROOT)/ebpf_extreme_omni4w_h1.json

run_ebpf_extreme_pod8w_h0: $(BUILD_ROOT)/ebpf_extreme_pod8w_h0/Vtb_v32_ebpf_extreme
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_extreme_pod8w_h0/Vtb_v32_ebpf_extreme --json-out $(BUILD_ROOT)/ebpf_extreme_pod8w_h0.json

run_ebpf_extreme_pod8w_h1: $(BUILD_ROOT)/ebpf_extreme_pod8w_h1/Vtb_v32_ebpf_extreme
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_extreme_pod8w_h1/Vtb_v32_ebpf_extreme --json-out $(BUILD_ROOT)/ebpf_extreme_pod8w_h1.json

run_ebpf_extreme_nano0k_h0: $(BUILD_ROOT)/ebpf_extreme_nano0k_h0/Vtb_v32_ebpf_extreme
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_extreme_nano0k_h0/Vtb_v32_ebpf_extreme --json-out $(BUILD_ROOT)/ebpf_extreme_nano0k_h0.json

run_ebpf_extreme_nano8k_h0: $(BUILD_ROOT)/ebpf_extreme_nano8k_h0/Vtb_v32_ebpf_extreme
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_extreme_nano8k_h0/Vtb_v32_ebpf_extreme --json-out $(BUILD_ROOT)/ebpf_extreme_nano8k_h0.json

run_ebpf_extreme_nano8k_h1: $(BUILD_ROOT)/ebpf_extreme_nano8k_h1/Vtb_v32_ebpf_extreme
	cd $(ROOT_DIR) && $(BUILD_ROOT)/ebpf_extreme_nano8k_h1/Vtb_v32_ebpf_extreme --json-out $(BUILD_ROOT)/ebpf_extreme_nano8k_h1.json

signoff: run_errata_h0 run_errata_h1 run_fe_omni4w_h0 run_fe_omni4w_h1 run_fe_pod8w_h0 run_fe_pod8w_h1 run_fe_nano0k_h0 run_fe_nano8k_h0 run_fe_nano8k_h1 run_fe_nano16k_h0 run_ebpf_omni4w_h0 run_ebpf_omni4w_h1 run_ebpf_pod8w_h0 run_ebpf_pod8w_h1 run_ebpf_nano0k_h0 run_ebpf_nano8k_h0 run_ebpf_nano8k_h1 run_ebpf_extreme_omni4w_h0 run_ebpf_extreme_omni4w_h1 run_ebpf_extreme_pod8w_h0 run_ebpf_extreme_pod8w_h1 run_ebpf_extreme_nano0k_h0 run_ebpf_extreme_nano8k_h0 run_ebpf_extreme_nano8k_h1
	@mkdir -p $(SIGNOFF_DIR)
	python3 -B $(TB_DIR)/merge_v32_signoff.py \
		--out $(SIGNOFF_DIR)/chimera_v32_sim_signoff.json \
		--preserve-from $(SIGNOFF_DIR)/chimera_v32_sim_signoff.json \
		--pair ucode_errata_patch=$(BUILD_ROOT)/errata_h0.json:$(BUILD_ROOT)/errata_h1.json \
		--pair fe_unified_omni_4w=$(BUILD_ROOT)/fe_omni4w_h0.json:$(BUILD_ROOT)/fe_omni4w_h1.json \
		--pair fe_unified_pod_8w=$(BUILD_ROOT)/fe_pod8w_h0.json:$(BUILD_ROOT)/fe_pod8w_h1.json \
		--pair fe_unified_nano_8k=$(BUILD_ROOT)/fe_nano8k_h0.json:$(BUILD_ROOT)/fe_nano8k_h1.json \
		--single fe_unified_nano_0k=$(BUILD_ROOT)/fe_nano0k_h0.json \
		--single fe_unified_nano_16k=$(BUILD_ROOT)/fe_nano16k_h0.json \
		--pair ebpf_stress_omni_4w=$(BUILD_ROOT)/ebpf_omni4w_h0.json:$(BUILD_ROOT)/ebpf_omni4w_h1.json \
		--pair ebpf_stress_pod_8w=$(BUILD_ROOT)/ebpf_pod8w_h0.json:$(BUILD_ROOT)/ebpf_pod8w_h1.json \
		--pair ebpf_stress_nano_8k=$(BUILD_ROOT)/ebpf_nano8k_h0.json:$(BUILD_ROOT)/ebpf_nano8k_h1.json \
		--single ebpf_stress_nano_0k=$(BUILD_ROOT)/ebpf_nano0k_h0.json \
		--pair ebpf_extreme_omni_4w=$(BUILD_ROOT)/ebpf_extreme_omni4w_h0.json:$(BUILD_ROOT)/ebpf_extreme_omni4w_h1.json \
		--pair ebpf_extreme_pod_8w=$(BUILD_ROOT)/ebpf_extreme_pod8w_h0.json:$(BUILD_ROOT)/ebpf_extreme_pod8w_h1.json \
		--pair ebpf_extreme_nano_8k=$(BUILD_ROOT)/ebpf_extreme_nano8k_h0.json:$(BUILD_ROOT)/ebpf_extreme_nano8k_h1.json \
		--single ebpf_extreme_nano_0k=$(BUILD_ROOT)/ebpf_extreme_nano0k_h0.json

clean:
	rm -rf $(BUILD_ROOT)
