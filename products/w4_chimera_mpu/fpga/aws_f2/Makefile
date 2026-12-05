# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# AWS EC2 F2 (VU47P / UltraScale+ xcup) Custom Logic Shell (`cl_mosaicrv`)
# Local Build, Lint, RV64 ELF Firmware & Verilator Co-Simulation Makefile
#
# GNU Make 3.81 compatible (no .ONESHELL, no !=).
# Uses cross-worktree ccache + split Verilator compilation (`BUILD_JOBS=2`).
# ============================================================================

REPO_ROOT    := $(abspath ../../../..)
PROD_ROOT    := $(abspath ../..)
SKU          ?= W4_STD_PROD
SKU_OUT_DIR  := $(PROD_ROOT)/build/sku_$(SKU)
GEN_RTL_DIR  := $(SKU_OUT_DIR)/rtl
CORE_RTL_DIR := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR := $(REPO_ROOT)/rtl/common
BUILD_DIR    := build

VERILATOR    ?= verilator
SLANG_TIDY   ?= slang-tidy
PYTHON       ?= python3
RV64_GCC     ?= riscv64-elf-gcc
BUILD_JOBS   ?= 2
SIM_OPT      ?= -O1
VFAST_SPLIT  ?= --output-split 15000 --output-split-cfuncs 500
VFAST_MFLAGS ?= OPT_FAST=$(SIM_OPT) OPT_SLOW=-O0

# Transparent cross-worktree ccache acceleration
CCACHE_LIBEXEC := $(wildcard /opt/homebrew/opt/ccache/libexec)
ifneq ($(CCACHE_LIBEXEC),)
  export PATH := $(CCACHE_LIBEXEC):$(PATH)
  export CCACHE_DIR ?= /Users/flare/MosaicRV/build/.ccache
  export CCACHE_BASEDIR ?= /Users/flare
  export CCACHE_NOHASHDIR ?= 1
  export CCACHE_SLOPPINESS ?= time_macros,include_file_mtime
endif

SKU_DEFS     := -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD
INC_FLAGS    := $(SKU_DEFS) -I$(GEN_RTL_DIR) -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) \
                -I$(PROD_ROOT)/rtl -I$(PROD_ROOT)/bus -I.
VLIB_FLAGS   := -y $(CORE_RTL_DIR) -y $(COMM_RTL_DIR)

CORE_PKGS    := $(CORE_RTL_DIR)/mosaic_pkg.sv $(CORE_RTL_DIR)/mosaic_uop_pkg.sv
PROD_PKG     := $(PROD_ROOT)/rtl/w4_chimera_mpu_pkg.sv
PROD_TOP     := $(PROD_ROOT)/rtl/w4_chimera_mpu_top.sv
AXI4_BRIDGE  := $(PROD_ROOT)/bus/w4_chimera_mpu_axi4_bridge.sv
AXI4_TOP     := $(PROD_ROOT)/bus/w4_chimera_mpu_axi4_top.sv
CORE_VLT     := $(PROD_ROOT)/verify/mosaic_core_lint.vlt
CORE_VENTRY  := $(CORE_RTL_DIR)/mosaic_ztso_snoop.sv \
                $(CORE_RTL_DIR)/mosaic_core.sv

F2_CL_RTL    := cl_mosaicrv_ocl_regs.sv \
                cl_mosaicrv_axi_bridge.sv \
                cl_mosaicrv.sv

# Full core RTL closure for slang-tidy --single-unit
CORE_SLANG   := $(CORE_RTL_DIR)/mosaic_ztso_snoop.sv \
                $(CORE_RTL_DIR)/mosaic_alu.sv \
                $(CORE_RTL_DIR)/mosaic_amo_alu.sv \
                $(CORE_RTL_DIR)/mosaic_amo_unit.sv \
                $(CORE_RTL_DIR)/mosaic_arbiter.sv \
                $(CORE_RTL_DIR)/mosaic_aux6_rename.sv \
                $(CORE_RTL_DIR)/mosaic_bottleneck_ctrl.sv \
                $(CORE_RTL_DIR)/mosaic_branch_cmp.sv \
                $(CORE_RTL_DIR)/mosaic_branch_target.sv \
                $(CORE_RTL_DIR)/mosaic_cache.sv \
                $(CORE_RTL_DIR)/mosaic_cache_bank.sv \
                $(CORE_RTL_DIR)/mosaic_cache_line_bridge.sv \
                $(CORE_RTL_DIR)/mosaic_cfi_unit.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_cbc.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_ctrl.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_emitter.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_parsevm.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_uop_bridge.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_uop_cache.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_v2_fe.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_v25_fe.sv \
                $(CORE_RTL_DIR)/mosaic_chimera_vm_fetch.sv \
                $(CORE_RTL_DIR)/mosaic_cluster.sv \
                $(CORE_RTL_DIR)/mosaic_cluster_bypass.sv \
                $(CORE_RTL_DIR)/mosaic_csr.sv \
                $(CORE_RTL_DIR)/mosaic_dataflow_fusion.sv \
                $(CORE_RTL_DIR)/mosaic_decoder.sv \
                $(CORE_RTL_DIR)/mosaic_dispatch.sv \
                $(CORE_RTL_DIR)/mosaic_fetch.sv \
                $(CORE_RTL_DIR)/mosaic_fp_unit.sv \
                $(CORE_RTL_DIR)/mosaic_fpu.sv \
                $(CORE_RTL_DIR)/mosaic_h_exec.sv \
                $(CORE_RTL_DIR)/mosaic_icache.sv \
                $(CORE_RTL_DIR)/mosaic_idec_queue.sv \
                $(CORE_RTL_DIR)/mosaic_imc.sv \
                $(CORE_RTL_DIR)/mosaic_interrupt.sv \
                $(CORE_RTL_DIR)/mosaic_iq.sv \
                $(CORE_RTL_DIR)/mosaic_l1_cache_path.sv \
                $(CORE_RTL_DIR)/mosaic_lane_broker.sv \
                $(CORE_RTL_DIR)/mosaic_llb.sv \
                $(CORE_RTL_DIR)/mosaic_load_queue.sv \
                $(CORE_RTL_DIR)/mosaic_locality_path.sv \
                $(CORE_RTL_DIR)/mosaic_lsu_endpoint.sv \
                $(CORE_RTL_DIR)/mosaic_lsu_pool.sv \
                $(CORE_RTL_DIR)/mosaic_lt_classifier.sv \
                $(CORE_RTL_DIR)/mosaic_macro_desc.sv \
                $(CORE_RTL_DIR)/mosaic_md_unit.sv \
                $(CORE_RTL_DIR)/mosaic_mpp_gate.sv \
                $(CORE_RTL_DIR)/mosaic_mshr.sv \
                $(CORE_RTL_DIR)/mosaic_muldiv.sv \
                $(CORE_RTL_DIR)/mosaic_owner_fsm.sv \
                $(CORE_RTL_DIR)/mosaic_pmp.sv \
                $(CORE_RTL_DIR)/mosaic_predictor.sv \
                $(CORE_RTL_DIR)/mosaic_prefetch.sv \
                $(CORE_RTL_DIR)/mosaic_preview_token.sv \
                $(CORE_RTL_DIR)/mosaic_prf.sv \
                $(CORE_RTL_DIR)/mosaic_ptw.sv \
                $(CORE_RTL_DIR)/mosaic_ptw2.sv \
                $(CORE_RTL_DIR)/mosaic_redirect_arb.sv \
                $(CORE_RTL_DIR)/mosaic_rename.sv \
                $(CORE_RTL_DIR)/mosaic_reservation.sv \
                $(CORE_RTL_DIR)/mosaic_result_fifo.sv \
                $(CORE_RTL_DIR)/mosaic_retire.sv \
                $(CORE_RTL_DIR)/mosaic_rob.sv \
                $(CORE_RTL_DIR)/mosaic_rva23_opt_unit.sv \
                $(CORE_RTL_DIR)/mosaic_shadow_dvr.sv \
                $(CORE_RTL_DIR)/mosaic_smt_shared_ctrl.sv \
                $(CORE_RTL_DIR)/mosaic_steering.sv \
                $(CORE_RTL_DIR)/mosaic_store_queue.sv \
                $(CORE_RTL_DIR)/mosaic_tile_l0.sv \
                $(CORE_RTL_DIR)/mosaic_tile_l0_bank.sv \
                $(CORE_RTL_DIR)/mosaic_tile_rc.sv \
                $(CORE_RTL_DIR)/mosaic_tlb.sv \
                $(CORE_RTL_DIR)/mosaic_vec_alu.sv \
                $(CORE_RTL_DIR)/mosaic_vec_cfg.sv \
                $(CORE_RTL_DIR)/mosaic_vec_chain.sv \
                $(CORE_RTL_DIR)/mosaic_vec_crypto.sv \
                $(CORE_RTL_DIR)/mosaic_vec_desc.sv \
                $(CORE_RTL_DIR)/mosaic_vec_exec_pool.sv \
                $(CORE_RTL_DIR)/mosaic_vec_fp.sv \
                $(CORE_RTL_DIR)/mosaic_vec_lsu.sv \
                $(CORE_RTL_DIR)/mosaic_vec_rep.sv \
                $(CORE_RTL_DIR)/mosaic_vec_restart.sv \
                $(CORE_RTL_DIR)/mosaic_vpu_pipe128.sv \
                $(CORE_RTL_DIR)/mosaic_vrf.sv \
                $(CORE_RTL_DIR)/mosaic_wb_arbiter.sv \
                $(CORE_RTL_DIR)/mosaic_core.sv

VLINT_FLAGS  := --lint-only -Wall -Wno-DECLFILENAME

BENCH_DIR    := $(REPO_ROOT)/tests/benchmarks/elf

.PHONY: help ensure-manifest fw lint sim bench verify clean

help:
	@echo "AWS EC2 F2 (VU47P) Custom Logic Shell (cl_mosaicrv, SKU=$(SKU)):"
	@echo "  make fw      Build bare-metal RV64IMAC ELF self-test (build/fw/f2_boot_selftest.elf)"
	@echo "  make lint    Verilator -Wall + slang-tidy on cl_mosaicrv + sub-blocks"
	@echo "  make sim     Build & run live Verilator co-sim (ELF boot + OCL <8us WDG neg-control + 0 LOCK)"
	@echo "  make bench   Run CoreMark, Dhrystone, FP-Vec, and Wasm ELFs through cl_mosaicrv vs Spike golden signatures"
	@echo "  make verify  Run fw + lint + sim + bench"
	@echo "  make clean   Remove local build/ directory"

ensure-manifest:
	@$(PYTHON) $(PROD_ROOT)/scripts/gen_product_manifest.py --sku $(SKU) --out $(SKU_OUT_DIR)

fw: $(BUILD_DIR)/fw/f2_boot_selftest.elf

$(BUILD_DIR)/fw/f2_boot_selftest.elf: fw/f2_boot_selftest.S fw/f2_boot.ld
	@mkdir -p $(BUILD_DIR)/fw
	$(RV64_GCC) -march=rv64imac_zifencei -mabi=lp64 -nostdlib -nostartfiles -ffreestanding \
	  -T fw/f2_boot.ld -o $@ fw/f2_boot_selftest.S

lint: ensure-manifest
	@echo "=== Verilator -Wall lint: cl_mosaicrv_ocl_regs & cl_mosaicrv_axi_bridge ==="
	$(VERILATOR) $(VLINT_FLAGS) --top-module cl_mosaicrv_ocl_regs cl_mosaicrv_ocl_regs.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module cl_mosaicrv_axi_bridge cl_mosaicrv_axi_bridge.sv
	@echo "=== Verilator -Wall lint: full cl_mosaicrv (SKU=$(SKU)) ==="
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  --top-module cl_mosaicrv \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(AXI4_BRIDGE) $(AXI4_TOP) \
	  $(F2_CL_RTL)
	@echo "=== slang-tidy AST & RTL hygiene check ==="
	$(SLANG_TIDY) --std 1800-2017 --single-unit $(INC_FLAGS) \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_SLANG) $(PROD_TOP) $(AXI4_BRIDGE) $(AXI4_TOP) \
	  $(F2_CL_RTL)
	@echo "PASS: cl_mosaicrv Verilator -Wall + slang-tidy clean (0 warnings, 0 errors)."

$(BUILD_DIR)/sim/sim_aws_f2_cl: ensure-manifest $(F2_CL_RTL) tb_aws_f2_cl_cosim.cpp
	@mkdir -p $(BUILD_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(BUILD_DIR)/sim \
	  -o sim_aws_f2_cl \
	  --top-module cl_mosaicrv \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "$(SIM_OPT) -std=c++17" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(AXI4_BRIDGE) $(AXI4_TOP) \
	  $(F2_CL_RTL) \
	  tb_aws_f2_cl_cosim.cpp

sim: fw $(BUILD_DIR)/sim/sim_aws_f2_cl
	./$(BUILD_DIR)/sim/sim_aws_f2_cl

bench: $(BUILD_DIR)/sim/sim_aws_f2_cl
	@echo "=== AWS EC2 F2 cl_mosaicrv Canonical Benchmark Suite (vs Spike Golden Signatures) ==="
	./$(BUILD_DIR)/sim/sim_aws_f2_cl --bench coremark_perf_rv64gc  $(BENCH_DIR)/coremark_perf_rv64gc.elf  0x434f524500000000 0xe9f5e7141fd78e3a 0x0000e71400000001 0x434f52454d41524b --max-cycles 2500000
	./$(BUILD_DIR)/sim/sim_aws_f2_cl --bench dhrystone_rv64gc      $(BENCH_DIR)/dhrystone_rv64gc.elf      0x4448525900170000 0x6b705f33111484ff 0x000000c800000017 0x4448525953544f4e --max-cycles 1500000
	./$(BUILD_DIR)/sim/sim_aws_f2_cl --bench fp_vec_bench_rv64gcv  $(BENCH_DIR)/fp_vec_bench_rv64gcv.elf  0x4650564300050000 0x79706656cbb33240 0x000000050000001f 0x46505645434f4b31 --max-cycles 1500000
	./$(BUILD_DIR)/sim/sim_aws_f2_cl --bench wasm_sw_interp_rv64gc $(BENCH_DIR)/wasm_sw_interp_rv64gc.elf 0x5741534d00050000 0x1281add7e479930f 0x000000050000001f 0x5741534d53573031 --max-cycles 2500000
	@echo "PASS: ALL 4 canonical benchmark ELFs (CoreMark, Dhrystone, FP-Vec, Wasm) matched Spike golden signatures through cl_mosaicrv!"

verify: fw lint sim bench

clean:
	rm -rf $(BUILD_DIR)
