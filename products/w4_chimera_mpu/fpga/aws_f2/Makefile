# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# AWS EC2 F2 (VU47P / UltraScale+ xcup) Custom Logic Shell (`cl_mosaicrv`)
# Local Build, Lint, RV64 ELF Firmware, HDK CLI & Verilator Co-Sim Makefile
#
# GNU Make 3.81 compatible (no .ONESHELL, no !=).
# Supports:
#   CL_PROFILE=W4_STD_PROD   (default primary full-width target)
#   CL_PROFILE=W4_F2_BRINGUP (explicit distinct-identity VU47P bring-up fallback)
# ============================================================================

REPO_ROOT    := $(abspath ../../../..)
PROD_ROOT    := $(abspath ../..)
CL_PROFILE   ?= W4_STD_PROD
SKU          ?= W4_STD_PROD
SYNC_PRED_SRAM ?= 1
BUILD_DIR    := build

VERILATOR    ?= verilator
SLANG_TIDY   ?= slang-tidy
PYTHON       ?= python3
RV64_GCC     ?= riscv64-elf-gcc
BUILD_JOBS   ?= 3
SIM_OPT      ?= -O1
VFAST_SPLIT  ?= --output-split 15000 --output-split-cfuncs 500
VFAST_MFLAGS ?= OPT_FAST=$(SIM_OPT) OPT_SLOW=-O0

# Live build-time 32-bit Git SHA (NEVER a hardcoded stale SHA!)
CL_GIT_SHA   := $(shell git -C $(REPO_ROOT) rev-parse --short=8 HEAD 2>/dev/null || echo 00000000)

# Transparent cross-worktree ccache acceleration
CCACHE_LIBEXEC := $(wildcard /opt/homebrew/opt/ccache/libexec)
ifneq ($(CCACHE_LIBEXEC),)
  export PATH := $(CCACHE_LIBEXEC):$(PATH)
  export CCACHE_DIR ?= /Users/flare/MosaicRV/build/.ccache
  export CCACHE_BASEDIR ?= /Users/flare
  export CCACHE_NOHASHDIR ?= 1
  export CCACHE_SLOPPINESS ?= time_macros,include_file_mtime
endif

ifeq ($(CL_PROFILE),W4_F2_BRINGUP)
  CL_PROFILE_ID  := 1
  CL_PROFILE_TAG := 0x46324255
  SKU_OUT_DIR    := $(CURDIR)/$(BUILD_DIR)/profile_W4_F2_BRINGUP
  SKU_DEFS       := -DW4_DEFAULT_SKU_130NM
  CL_EXTRA_G     := -GPMM_PMLEN16_EN=1 -GENABLE_PG16K=1 -GENABLE_CHIMERA_VM_FETCH=1
  SIM_SUBDIR     := sim_bringup
else ifeq ($(CL_PROFILE),W4_POD_F2)
  CL_PROFILE_ID  := 2
  CL_PROFILE_TAG := 0x57345044
  SKU_OUT_DIR    := $(CURDIR)/$(BUILD_DIR)/profile_W4_POD_F2
  SKU_DEFS       := -DW4_DEFAULT_SKU_130NM
  CL_EXTRA_G     := -GPMM_PMLEN16_EN=0 -GENABLE_PG16K=0 -GENABLE_CHIMERA_VM_FETCH=0 -GPOD_VEC_ENABLE=0 -GPOD_BR_CKPTS=4 -GPOD_TLB_SETS=2 -GPOD_TLB_WAYS=2
  SIM_SUBDIR     := sim_w4pd
else ifeq ($(CL_PROFILE),W8_POD_F2)
  CL_PROFILE_ID  := 3
  CL_PROFILE_TAG := 0x57385044
  SKU_OUT_DIR    := $(CURDIR)/$(BUILD_DIR)/profile_W8_POD_F2
  SKU_DEFS       := -DW4_DEFAULT_SKU_130NM
  CL_EXTRA_G     := -GPMM_PMLEN16_EN=0 -GENABLE_PG16K=0 -GENABLE_CHIMERA_VM_FETCH=0 -GPOD_VEC_ENABLE=0 -GPOD_BR_CKPTS=4 -GPOD_TLB_SETS=4 -GPOD_TLB_WAYS=2
  SIM_SUBDIR     := sim_w8pd
else ifeq ($(CL_PROFILE),W4_STD_PROD)
  CL_PROFILE_ID  := 0
  CL_PROFILE_TAG := 0x50524F44
  SKU_OUT_DIR    := $(PROD_ROOT)/build/sku_$(SKU)
  SKU_DEFS       := -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD
  CL_EXTRA_G     :=
  SIM_SUBDIR     := sim
else
  $(error Unsupported CL_PROFILE "$(CL_PROFILE)")
endif

FW_DIR       := $(BUILD_DIR)/fw$(if $(filter-out W4_STD_PROD,$(CL_PROFILE)),/$(CL_PROFILE))
FW_ELF       := $(FW_DIR)/f2_boot_selftest.elf
GEN_RTL_DIR  := $(SKU_OUT_DIR)/rtl
GEN_SIM_DIR  := $(SKU_OUT_DIR)/sim
CORE_RTL_DIR := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR := $(REPO_ROOT)/rtl/common

INC_FLAGS    := $(SKU_DEFS) -I$(GEN_RTL_DIR) -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) \
                -I$(PROD_ROOT)/rtl -I$(PROD_ROOT)/bus -I.
VLIB_FLAGS   := -y $(CORE_RTL_DIR) -y $(COMM_RTL_DIR)

CORE_PKGS    := $(REPO_ROOT)/rtl/common/mosaic_pkg.sv $(REPO_ROOT)/rtl/common/mosaic_uop_pkg.sv $(REPO_ROOT)/rtl/common/mosaic_htlb_pkg.sv
PROD_PKG     := $(PROD_ROOT)/rtl/w4_chimera_mpu_pkg.sv
PROD_TOP     := $(PROD_ROOT)/rtl/w4_chimera_mpu_top.sv
POD_TOP      := $(PROD_ROOT)/rtl/w4_pod_top.sv
AXI4_BRIDGE  := $(PROD_ROOT)/bus/w4_chimera_mpu_axi4_bridge.sv
AXI4_TOP     := $(PROD_ROOT)/bus/w4_chimera_mpu_axi4_top.sv
CORE_VLT     := $(PROD_ROOT)/verify/mosaic_core_lint.vlt
CORE_VENTRY  := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core.sv

F2_CL_RTL    := cl_mosaicrv_ocl_regs.sv \
                cl_mosaicrv_axi_bridge.sv \
                cl_mosaicrv_ddr_arb.sv \
                cl_mosaicrv.sv

# Full core RTL closure for slang-tidy --single-unit
CORE_SLANG   := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_alu.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_amo_alu.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_amo_unit.sv \
                $(REPO_ROOT)/rtl/common/mosaic_arbiter.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_aux6_rename.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_bottleneck_ctrl.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_cmp.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_target.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_cache.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_cache_bank.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_cache_line_bridge.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_cfi_unit.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_cbc.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_l2_uoc.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_peephole.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_uop_bridge.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_uop_cache.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_v2_fe.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_v25_fe.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_vm_fetch.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_slot0_hook_cam.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_bndry_predec.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d0_slicer.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_microstate.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d3_fuser.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_v31_fe_top.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_dual_fe_arb.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_cluster.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_cluster_bypass.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_csr.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_dataflow_fusion.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_decoder.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_dispatch.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_fetch.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_fp_unit.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_fpu.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_h_exec.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_hier_mmu.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_icache.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_idec_queue.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_imc.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_interrupt.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_iq.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_l1_cache_path.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_l1_tlb.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_l2_stlb.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_lane_broker.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_llb.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_load_queue.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_locality_path.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_lsu_endpoint.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_lsu_pool.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_lt_classifier.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_macro_desc.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_md_unit.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_mmu_v31.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_dual_flags_rename.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_csa_agu.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_mpp_gate.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_postdec_mpp.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_mshr.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_muldiv.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_owner_fsm.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_pmask.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_pmp.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_predictor.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_prefetch.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_preview_token.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_prf.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_ptw.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_ptw2.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_redirect_arb.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_rename.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_reservation.sv \
                $(REPO_ROOT)/rtl/common/mosaic_result_fifo.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_retire.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_rob.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_rva23_opt_unit.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_shadow_dvr.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_smt_shared_ctrl.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_steering.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_store_queue.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_l0.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_l0_bank.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_rc.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_tlb.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_alu.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_cfg.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_chain.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_crypto.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_desc.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_fp.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_lsu.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_rep.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vec_restart.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vpu_pipe128.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_uvrf.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vrf.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_wb_arbiter.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core_fusion.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_distributed_rob.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_dualcore_coh_xbar.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_l0_pod_coh.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_trimode_dcls_ctrl.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_fused_dualcore.sv

VLINT_FLAGS  := --lint-only -Wall -Wno-DECLFILENAME
BENCH_DIR    := $(REPO_ROOT)/tests/benchmarks/elf
SIM_BIN      := $(BUILD_DIR)/$(SIM_SUBDIR)/sim_aws_f2_cl

.PHONY: help ensure-manifest fw test-hdk lint sim sim-neg sim-syncpred0 bench verify clean

help:
	@echo "AWS EC2 F2 (VU47P) Custom Logic Shell (cl_mosaicrv, CL_PROFILE=$(CL_PROFILE), GIT_SHA=0x$(CL_GIT_SHA)):"
	@echo "  make fw             Build bare-metal RV64IMAC ELF self-test (build/fw/f2_boot_selftest.elf)"
	@echo "  make test-hdk       Run AWS F2 HDK build script, 250 MHz Recipe A1 XDC & TCL unit tests"
	@echo "  make lint           Verilator -Wall + slang-tidy on cl_mosaicrv + sub-blocks"
	@echo "  make sim            Build & run live Verilator co-sim (identity, in-flight FLR, WDG range, PCIS ELF boot)"
	@echo "  make sim-neg        Verify negative identity controls (--neg-bad-git-sha/hw-hash/sync-pred/sku) FAIL loudly"
	@echo "  make sim-syncpred0  Verify SYNC_PRED_SRAM=0 override changes elaborated OCL identity & fails prod lock"
	@echo "  make bench          Run 4/4 canonical Spike-golden benchmark ELFs via PCIS DMA through cl_mosaicrv"
	@echo "  make verify         Run fw + test-hdk + lint + sim + sim-neg + sim-syncpred0 + bench"
	@echo "  make clean          Remove local build/ directory"

ensure-manifest:
ifeq ($(CL_PROFILE),W4_F2_BRINGUP)
	@$(PYTHON) scripts/gen_f2_bringup_manifest.py --out $(SKU_OUT_DIR) --sync-pred-sram $(SYNC_PRED_SRAM)
else ifeq ($(CL_PROFILE),W4_POD_F2)
	@$(PYTHON) scripts/gen_f2_pod_manifest.py --profile W4_POD_F2 --out $(SKU_OUT_DIR) --sync-pred-sram $(SYNC_PRED_SRAM)
else ifeq ($(CL_PROFILE),W8_POD_F2)
	@$(PYTHON) scripts/gen_f2_pod_manifest.py --profile W8_POD_F2 --out $(SKU_OUT_DIR) --sync-pred-sram $(SYNC_PRED_SRAM)
else
	@$(PYTHON) $(PROD_ROOT)/scripts/gen_product_manifest.py --sku $(SKU) --out $(SKU_OUT_DIR)
endif

fw: $(FW_ELF)

$(FW_ELF): fw/f2_boot_selftest.S fw/f2_boot.ld
	@mkdir -p $(FW_DIR)
	$(RV64_GCC) -march=rv64imac_zifencei -mabi=lp64 -nostdlib -nostartfiles -ffreestanding \
	  -DF2_PROFILE_NAME='"$(CL_PROFILE)"' -T fw/f2_boot.ld -o $@ fw/f2_boot_selftest.S

test-hdk: ensure-manifest
	@echo "=== AWS F2 HDK Build Entrypoint, 250 MHz Recipe A1 XDC & Vivado TCL Unit Test ==="
	$(PYTHON) hdk/test_hdk_entrypoint.py

lint: ensure-manifest
	@echo "=== Verilator -Wall lint: cl_mosaicrv_ocl_regs, cl_mosaicrv_axi_bridge & cl_mosaicrv_ddr_arb ==="
	$(VERILATOR) $(VLINT_FLAGS) --top-module cl_mosaicrv_ocl_regs cl_mosaicrv_ocl_regs.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module cl_mosaicrv_axi_bridge cl_mosaicrv_axi_bridge.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module cl_mosaicrv_ddr_arb cl_mosaicrv_ddr_arb.sv
	@echo "=== Verilator -Wall lint: full cl_mosaicrv (CL_PROFILE=$(CL_PROFILE), GIT_SHA=0x$(CL_GIT_SHA)) ==="
	EXP_HASH=$$($(PYTHON) -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["hw_cfg_hash64_hex"].removeprefix("0x"))' $(SKU_OUT_DIR)/sku_identity.json) && \
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -GCL_GIT_SHA=32\'h$(CL_GIT_SHA) \
	  -GEXPECTED_CFG_HASH=64\'h$$EXP_HASH \
	  -GCL_PROFILE_ID=$(CL_PROFILE_ID) \
	  -GSYNC_PRED_SRAM=$(SYNC_PRED_SRAM) \
	  $(CL_EXTRA_G) \
	  --top-module cl_mosaicrv \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(POD_TOP) $(AXI4_BRIDGE) $(AXI4_TOP) \
	  $(F2_CL_RTL)
	@echo "=== slang-tidy AST & RTL hygiene check ==="
	$(SLANG_TIDY) --std 1800-2017 --single-unit $(INC_FLAGS) \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_SLANG) $(PROD_TOP) $(POD_TOP) $(AXI4_BRIDGE) $(AXI4_TOP) \
	  $(F2_CL_RTL)
	@echo "PASS: cl_mosaicrv Verilator -Wall + slang-tidy clean (0 warnings, 0 errors)."

$(SIM_BIN): ensure-manifest $(F2_CL_RTL) tb_aws_f2_cl_cosim.cpp
	@mkdir -p $(BUILD_DIR)/$(SIM_SUBDIR)
	EXP_HASH=$$($(PYTHON) -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["hw_cfg_hash64_hex"].removeprefix("0x"))' $(SKU_OUT_DIR)/sku_identity.json) && \
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(BUILD_DIR)/$(SIM_SUBDIR) \
	  -o sim_aws_f2_cl \
	  --top-module cl_mosaicrv \
	  -GCL_GIT_SHA=32\'h$(CL_GIT_SHA) \
	  -GEXPECTED_CFG_HASH=64\'h$$EXP_HASH \
	  -GCL_PROFILE_ID=$(CL_PROFILE_ID) \
	  -GSYNC_PRED_SRAM=$(SYNC_PRED_SRAM) \
	  $(CL_EXTRA_G) \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "$(SIM_OPT) -std=c++17 -I$(GEN_SIM_DIR) -DEXPECTED_CL_GIT_SHA=0x$(CL_GIT_SHA)u -DEXPECTED_SYNC_PRED_SRAM=$(SYNC_PRED_SRAM)u -DEXPECTED_CL_PROFILE_ID=$(CL_PROFILE_ID)u -DEXPECTED_CL_PROFILE_TAG=$(CL_PROFILE_TAG)u" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(POD_TOP) $(AXI4_BRIDGE) $(AXI4_TOP) \
	  $(F2_CL_RTL) \
	  tb_aws_f2_cl_cosim.cpp

sim: fw $(SIM_BIN)
	./$(SIM_BIN)

sim-neg: $(SIM_BIN)
	@echo "=== Negative Identity Controls ==="
	@set -eu; for pair in git-sha:REG_CL_GIT_SHA hw-hash:HW_CFG_HASH64 \
	    sync-pred:REG_FEATURE_FLAGS sku:REG_SKU_ID; do \
	  name=$${pair%:*}; field=$${pair#*:}; rc=0; \
	  msg=$$(./$(SIM_BIN) --neg-bad-$$name 2>&1) || rc=$$?; \
	  if [ "$$rc" -ne 1 ] || ! echo "$$msg" | grep -Fq "FAIL [IDENTITY]: $$field="; then \
	    echo "Unexpected result for --neg-bad-$$name (exit $$rc)"; echo "$$msg"; exit 1; \
	  fi; \
	  echo "  [KILLED] --neg-bad-$$name rejected at $$field"; \
	done
	@echo "PASS: all four OCL identity controls rejected the selected field."

sim-syncpred0: ensure-manifest $(F2_CL_RTL) tb_aws_f2_cl_cosim.cpp
	@echo "=== Elaborated SYNC_PRED_SRAM=0 Identity A/B Differential Verification ==="
	@mkdir -p $(BUILD_DIR)/sim_syncpred0
	SP0_HASH=$$($(PYTHON) -c 'import json,sys; \
	  MASK=(1<<64)-1; rot=lambda v,k:((v<<k)|(v>>(64-k)))&MASK; \
	  mix=lambda h,x:(lambda v:(lambda v2:(lambda v3:(v3^rot(v3,35))&MASK)((v2+rot(v2,13))&MASK))((v^rot(v,27))&MASK))((h^((x+0x9E3779B97F4A7C15)&MASK))&MASK); \
	  base=int(json.load(open(sys.argv[1]))["hw_cfg_hash64_hex"],16); \
	  print(f"{mix(base, (0x4632434C<<32)|0):016x}")' $(PROD_ROOT)/build/sku_W4_STD_PROD/sku_identity.json) && \
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(BUILD_DIR)/sim_syncpred0 \
	  -o sim_aws_f2_cl_sp0 \
	  --top-module cl_mosaicrv \
	  -GCL_GIT_SHA=32\'h$(CL_GIT_SHA) \
	  -GEXPECTED_CFG_HASH=64\'h$$SP0_HASH \
	  -GCL_PROFILE_ID=0 \
	  -GSYNC_PRED_SRAM=0 \
	  -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \
	  -I$(PROD_ROOT)/build/sku_W4_STD_PROD/rtl -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) -I$(PROD_ROOT)/rtl -I$(PROD_ROOT)/bus -I. \
	  $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "$(SIM_OPT) -std=c++17 -I$(PROD_ROOT)/build/sku_W4_STD_PROD/sim -DEXPECTED_CL_GIT_SHA=0x$(CL_GIT_SHA)u -DEXPECTED_SYNC_PRED_SRAM=0u -DEXPECTED_CL_PROFILE_ID=0u -DEXPECTED_CL_PROFILE_TAG=0x50524F44u -DEXPECTED_HW_CFG_HASH64_OVERRIDE=0x$${SP0_HASH}ULL" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(AXI4_BRIDGE) $(AXI4_TOP) \
	  $(F2_CL_RTL) \
	  tb_aws_f2_cl_cosim.cpp && \
	./$(BUILD_DIR)/sim_syncpred0/sim_aws_f2_cl_sp0 --identity-only && \
	(! ./$(BUILD_DIR)/sim_syncpred0/sim_aws_f2_cl_sp0 --expect-prod-hash >/dev/null 2>&1 || (echo "ERROR: SYNC_PRED_SRAM=0 accepted as W4_STD_PROD!"; exit 1)) && \
	echo "PASS: SYNC_PRED_SRAM=0 deterministically changed OCL FEATURE_FLAGS[0]=0 & HW_CFG_HASH64=0x$$SP0_HASH (rejected under prod lock)!"

bench: $(SIM_BIN)
	@echo "=== AWS EC2 F2 cl_mosaicrv ($(CL_PROFILE)) Canonical Benchmark Suite (PCIS ELF Load + Spike Golden Signatures) ==="
	./$(SIM_BIN) --bench coremark_perf_rv64gc  $(BENCH_DIR)/coremark_perf_rv64gc.elf  0x434f524500000000 0xe9f5e7141fd78e3a 0x0000e71400000001 0x434f52454d41524b --max-cycles 3500000
	./$(SIM_BIN) --bench dhrystone_rv64gc      $(BENCH_DIR)/dhrystone_rv64gc.elf      0x4448525900170000 0x6b705f33111484ff 0x000000c800000017 0x4448525953544f4e --max-cycles 2500000
	./$(SIM_BIN) --bench fp_vec_bench_rv64gcv  $(BENCH_DIR)/fp_vec_bench_rv64gcv.elf  0x4650564300050000 0x79706656cbb33240 0x000000050000001f 0x46505645434f4b31 --max-cycles 2500000
	./$(SIM_BIN) --bench wasm_sw_interp_rv64gc $(BENCH_DIR)/wasm_sw_interp_rv64gc.elf 0x5741534d00050000 0x1281add7e479930f 0x000000050000001f 0x5741534d53573031 --max-cycles 3500000
	@echo "PASS: ALL 4 canonical benchmark ELFs (CoreMark, Dhrystone, FP-Vec, Wasm) matched Spike golden signatures through cl_mosaicrv!"

verify: fw test-hdk lint sim sim-neg sim-syncpred0 bench

clean:
	rm -rf $(BUILD_DIR)
