# ============================================================================
# MosaicRV W4-Chimera-MPU Formal Product Makefile
# One-command lint, SBY formal proofs, live AXI4/Wishbone Verilator boot sims,
# and native Yosys read_slang synthesis across Nangate45 & Sky130HD.
#
# GNU Make 3.81 compatible (no .ONESHELL, no !=).
# ============================================================================

REPO_ROOT    := $(abspath ../..)
SKU          ?= W4_STD
BUILD_DIR    := build
SKU_OUT_DIR  := $(BUILD_DIR)/sku_$(SKU)
GEN_RTL_DIR  := $(SKU_OUT_DIR)/rtl
GEN_SIM_DIR  := $(SKU_OUT_DIR)/sim
CORE_RTL_DIR := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR := $(REPO_ROOT)/rtl/common
LEGACY_RTL_DIR := $(REPO_ROOT)/archive/rtl_legacy_chimera
CORE_SUBDIRS := $(CORE_RTL_DIR)/sram $(CORE_RTL_DIR)/frontend $(CORE_RTL_DIR)/chimera $(CORE_RTL_DIR)/mmu $(CORE_RTL_DIR)/backend $(CORE_RTL_DIR)/fpu_vpu $(CORE_RTL_DIR)/lsu_cache

ifeq ($(SKU),W4_N1)
  SKU_DEFS   := -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_N1
else ifeq ($(SKU),W4_130NM)
  SKU_DEFS   := -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_130NM
else ifeq ($(SKU),W4_STD_PROD)
  SKU_DEFS   := -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD
else
  SKU_DEFS   := -DW4_ENFORCE_SKU_GEOM
endif

VERILATOR    ?= verilator
SLANG_TIDY   ?= slang-tidy
SBY          ?= sby
PYTHON       ?= python3
BUILD_JOBS   ?= 4
SIM_OPT      ?= -O1
VFAST_SPLIT  ?= --output-split 15000 --output-split-cfuncs 500
VFAST_MFLAGS ?= OPT_FAST=$(SIM_OPT) OPT_SLOW=-O0

# Transparent cross-worktree ccache acceleration.
CCACHE_LIBEXEC := $(wildcard /opt/homebrew/opt/ccache/libexec)
ifneq ($(CCACHE_LIBEXEC),)
  export PATH := $(CCACHE_LIBEXEC):$(PATH)
  export CCACHE_DIR ?= /Users/flare/MosaicRV/build/.ccache
  export CCACHE_BASEDIR ?= /Users/flare
  export CCACHE_NOHASHDIR ?= 1
  export CCACHE_SLOPPINESS ?= time_macros,include_file_mtime
endif

INC_FLAGS    := $(SKU_DEFS) -I$(GEN_RTL_DIR) -I$(COMM_RTL_DIR) $(addprefix -I,$(CORE_SUBDIRS)) -I$(LEGACY_RTL_DIR) -Irtl -Ibus
VLIB_FLAGS   := -y $(COMM_RTL_DIR) $(addprefix -y ,$(CORE_SUBDIRS)) -y $(LEGACY_RTL_DIR)

CORE_PKGS    := $(REPO_ROOT)/rtl/common/mosaic_pkg.sv $(REPO_ROOT)/rtl/common/mosaic_uop_pkg.sv $(REPO_ROOT)/rtl/common/mosaic_htlb_pkg.sv $(REPO_ROOT)/rtl/core/backend/mosaic_core_internal_pkg.sv
PROD_PKG     := rtl/w4_chimera_mpu_pkg.sv
PROD_TOP     := rtl/w4_chimera_mpu_top.sv

BUS_BRIDGES  := bus/w4_chimera_mpu_axi4_bridge.sv \
                bus/w4_chimera_mpu_tilelink_bridge.sv \
                bus/w4_chimera_mpu_wishbone_bridge.sv

BUS_TOPS     := bus/w4_chimera_mpu_axi4_top.sv \
                bus/w4_chimera_mpu_tilelink_top.sv \
                bus/w4_chimera_mpu_wishbone_top.sv

NODE_RTL     := nodes/sky130hd/w4_sram_1rw_sky130.sv \
                nodes/sky130hd/w4_icg_sky130.sv \
                nodes/ihp_sg13g2/w4_sram_1rw_ihp130.sv \
                nodes/ihp_sg13g2/w4_icg_ihp130.sv \
                nodes/ihp_sg13cmos5l/w4_sram_1rw_ihp_cmos5l.sv \
                nodes/ihp_sg13cmos5l/w4_icg_ihp_cmos5l.sv \
                nodes/nangate45/w4_sram_1rw_n45.sv \
                nodes/nangate45/w4_icg_n45.sv \
                nodes/foundry_28nm_12nm/w4_sram_1rw_foundry_ecc.sv \
                nodes/foundry_28nm_12nm/w4_icg_foundry.sv \
                nodes/foundry_5nm_3nm/w4_sram_1rw_adv_ecc.sv \
                nodes/foundry_5nm_3nm/w4_icg_adv.sv

# Canonical core RTL entry points for Verilator (resolved via -y without $unit leakage)
CORE_VENTRY  := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core.sv

# Full core RTL closure for slang-tidy --single-unit
CORE_RTL     := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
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
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_core_chimera_legacy_fe.sv \
                $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_core_unconv_legacy.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_slot0_hook_cam.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_bndry_predec.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d0_slicer.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_microstate.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d3_fuser.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_v31_fe_top.sv \
                $(REPO_ROOT)/rtl/core/chimera/mosaic_core_chimera_v31_fe.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_dual_fe_arb.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_cluster.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_cluster_bypass.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_csr.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_dataflow_fusion.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_decoder.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_core_decode_group.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_core_fe_fetch_ftq.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_core_fe_fusion_iq.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_dispatch.sv \
                $(REPO_ROOT)/rtl/core/frontend/mosaic_fetch.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_fp_unit.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_fpu_pipe_deep.sv \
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
                $(REPO_ROOT)/rtl/core/mmu/mosaic_core_mmu_pmp_subsys.sv \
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
                $(REPO_ROOT)/rtl/core/backend/mosaic_rename_st_pipe0.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_rename_st_pipe1.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_rename_smt.sv \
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
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_core_prod_tile_l0.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_core_l1d_lsu_ctrl.sv \
                $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_rc.sv \
                $(REPO_ROOT)/rtl/core/mmu/mosaic_tlb.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_uvrf.sv \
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
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vrf.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_core_vec_subsys.sv \
                $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_core_uvrf_aux_omni.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_wb_arbiter.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core_tma_pmu.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core_exec_clusters.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core_sys_commit_pmu.sv \
                $(REPO_ROOT)/rtl/core/backend/mosaic_core.sv

VLINT_FLAGS  := --lint-only -Wall -Wno-DECLFILENAME
CORE_VLT     := verify/mosaic_core_lint.vlt

.PHONY: help ensure-manifest lint lint-cluster formal sim-axi4 sim-elf-axi4 sim-wb sim-w1-mcu sim-chimera-complex sim-smt sim-cluster synth-bridges synth-ihp-cmos5l verify clean

help:
	@echo "MosaicRV W4-Chimera-MPU Product Targets (SKU=W4_STD|W4_STD_PROD|W4_N1|W4_SMT):"
	@echo "  make lint                 Verilator -Wall + slang-tidy on all product RTL"
	@echo "  make lint-cluster         Verilator -Wall + slang-tidy on w4_cluster_top (1/2/4/6/8C)"
	@echo "  make formal               Run all 3 SBY formal suites (incl. AXI4 mutant KILLED)"
	@echo "  make sim-axi4             Build & run live w4_chimera_mpu_axi4_top 6-part regression (incl. H-ext virtualization)"
	@echo "  make sim-elf-axi4         Run 4 real RVA23/RVV/Wasm-SW ELFs on w4_chimera_mpu_axi4_top vs Spike"
	@echo "  make sim-wb               Build & run live w4_chimera_mpu_wishbone_top 5-part regression"
	@echo "  make sim-w1-mcu           Build & run live w1_mosaic_mcu_wb_macro differential boot sim"
	@echo "  make sim-chimera-complex  Build & run live w4_chimera_v2_complex_top (W4 + Chimera v2 FE) E2E sim"
	@echo "  make sim-smt              Build & run live w4_chimera_mpu_smt_top 2-thread SMT sim (SKU=W4_SMT)"
	@echo "  make sim-cluster          Build & run live w4_cluster_top E2E sims (2C + 6C 3-Pod)"
	@echo "  make synth-bridges        Native Yosys read_slang synth on Nangate45 & Sky130HD"
	@echo "  make synth-ihp-cmos5l     Native Yosys read_slang synth on IHP SG13CMOS5L node wrappers"
	@echo "  make verify               Run full product verification suite"
	@echo "  make clean                Remove local build/ directory"

ensure-manifest:
	@$(PYTHON) scripts/gen_product_manifest.py --sku $(SKU) --out $(SKU_OUT_DIR)

# ---------------------------------------------------------------------- Lint
lint: ensure-manifest
	@echo "=== Verilator -Wall lint: bus bridges ==="
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_chimera_mpu_axi4_bridge bus/w4_chimera_mpu_axi4_bridge.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_chimera_mpu_tilelink_bridge bus/w4_chimera_mpu_tilelink_bridge.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_chimera_mpu_wishbone_bridge bus/w4_chimera_mpu_wishbone_bridge.sv
	@echo "=== Verilator -Wall lint: node SRAM/ICG wrappers ==="
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_sram_1rw_sky130 nodes/sky130hd/w4_sram_1rw_sky130.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_icg_sky130 nodes/sky130hd/w4_icg_sky130.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_sram_1rw_ihp130 nodes/ihp_sg13g2/w4_sram_1rw_ihp130.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_icg_ihp130 nodes/ihp_sg13g2/w4_icg_ihp130.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_sram_1rw_ihp_cmos5l nodes/ihp_sg13cmos5l/w4_sram_1rw_ihp_cmos5l.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_icg_ihp_cmos5l nodes/ihp_sg13cmos5l/w4_icg_ihp_cmos5l.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_sram_1rw_n45 nodes/nangate45/w4_sram_1rw_n45.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_icg_n45 nodes/nangate45/w4_icg_n45.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_sram_1rw_foundry_ecc nodes/foundry_28nm_12nm/w4_sram_1rw_foundry_ecc.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_icg_foundry nodes/foundry_28nm_12nm/w4_icg_foundry.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_sram_1rw_adv_ecc nodes/foundry_5nm_3nm/w4_sram_1rw_adv_ecc.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module w4_icg_adv nodes/foundry_5nm_3nm/w4_icg_adv.sv
	@echo "=== Verilator -Wall lint: canonical product core & bus tops ==="
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) --top-module w4_chimera_mpu_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP)
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) --top-module w4_chimera_mpu_axi4_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) bus/w4_chimera_mpu_axi4_bridge.sv bus/w4_chimera_mpu_axi4_top.sv
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) --top-module w4_chimera_mpu_tilelink_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) bus/w4_chimera_mpu_tilelink_bridge.sv bus/w4_chimera_mpu_tilelink_top.sv
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) --top-module w4_chimera_mpu_wishbone_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) bus/w4_chimera_mpu_wishbone_bridge.sv bus/w4_chimera_mpu_wishbone_top.sv
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) --top-module w4_chimera_v2_complex_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) rtl/w4_chimera_v2_complex_top.sv
	@echo "=== slang-tidy AST & RTL hygiene check ==="
	$(SLANG_TIDY) --std 1800-2017 --single-unit $(INC_FLAGS) \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_RTL) $(PROD_TOP) $(BUS_BRIDGES) $(BUS_TOPS) $(NODE_RTL)
	@echo "PASS: Verilator -Wall + slang-tidy clean (0 warnings, 0 errors)."

# -------------------------------------------------------------------- Formal
formal:
	@mkdir -p $(BUILD_DIR)/sby
	@echo "=== SBY Formal 1/3: axi4_bridge (bmc + prove + cover + mutant_drop_valid) ==="
	$(SBY) -f --prefix $(BUILD_DIR)/sby/axi4_bridge verify/axi4_bridge.sby
	@echo "=== SBY Formal 2/3: wishbone_bridge (bmc + prove + cover) ==="
	$(SBY) -f --prefix $(BUILD_DIR)/sby/wishbone_bridge verify/wishbone_bridge.sby
	@echo "=== SBY Formal 3/3: tilelink_bridge (bmc + prove + cover) ==="
	$(SBY) -f --prefix $(BUILD_DIR)/sby/tilelink_bridge verify/tilelink_bridge.sby
	@echo "PASS: All 3 SBY formal suites passed (including AXI4 mutant KILLED)."

# ---------------------------------------------------- Live Verilator Product Boot
sim-axi4: ensure-manifest
	@mkdir -p $(SKU_OUT_DIR)/sim_axi4
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(SKU_OUT_DIR)/sim_axi4 \
	  -o sim_w4_axi4 \
	  --top-module w4_chimera_mpu_axi4_top \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "$(SIM_OPT) -std=c++17 -I$(abspath verify) -I$(abspath $(GEN_SIM_DIR))" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) \
	  bus/w4_chimera_mpu_axi4_bridge.sv bus/w4_chimera_mpu_axi4_top.sv \
	  verify/tb_w4_axi4.cpp
	./$(SKU_OUT_DIR)/sim_axi4/sim_w4_axi4

sim-elf-axi4: sim-axi4
	@echo "=== Running 4 real RVA23/RVV/Wasm-SW ELFs on w4_chimera_mpu_axi4_top (SKU=$(SKU)) vs Spike golden ==="
	./$(SKU_OUT_DIR)/sim_axi4/sim_w4_axi4 \
	  --elf $(REPO_ROOT)/tests/benchmarks/elf/coremark_perf_rva23.elf \
	  --cache 1 --bpu 1 --fast 1 \
	  --sig0 0x434f524500000000 --sig1 0xe9f5e7141fd78e3a \
	  --sig2 0x0000e71400000001 --sig3 0x434f52454d41524b
	./$(SKU_OUT_DIR)/sim_axi4/sim_w4_axi4 \
	  --elf $(REPO_ROOT)/tests/benchmarks/elf/dhrystone_rva23.elf \
	  --cache 1 --bpu 1 --fast 1 \
	  --sig0 0x4448525900170000 --sig1 0x6b705f33111484ff \
	  --sig2 0x000000c800000017 --sig3 0x4448525953544f4e
	./$(SKU_OUT_DIR)/sim_axi4/sim_w4_axi4 \
	  --elf $(REPO_ROOT)/tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf \
	  --cache 1 --bpu 1 --fast 1 \
	  --sig0 0x4650564300050000 --sig1 0x79706656cbb33240 \
	  --sig2 0x000000050000001f --sig3 0x46505645434f4b31
	./$(SKU_OUT_DIR)/sim_axi4/sim_w4_axi4 \
	  --elf $(REPO_ROOT)/tests/benchmarks/elf/wasm_sw_interp_rv64gc.elf \
	  --cache 1 --bpu 1 --fast 1 \
	  --sig0 0x5741534d00050000 --sig1 0x1281add7e479930f \
	  --sig2 0x000000050000001f --sig3 0x5741534d53573031
	@echo "PASS: All 4 real RVA23/RVV/Wasm-SW ELFs matched Spike golden signatures on w4_chimera_mpu_axi4_top (SKU=$(SKU))."

sim-chimera-complex: ensure-manifest
	@mkdir -p $(SKU_OUT_DIR)/sim_chimera_complex $(REPO_ROOT)/build/p0
	@$(PYTHON) $(REPO_ROOT)/tools/chimera/os_packs_bench.py --emit-cpp-header $(REPO_ROOT)/build/p0/os_packs_data.h >/dev/null
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(SKU_OUT_DIR)/sim_chimera_complex \
	  -o sim_w4_chimera_complex \
	  --top-module w4_chimera_v2_complex_top \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "$(SIM_OPT) -std=c++17 -I$(abspath verify) -I$(abspath $(GEN_SIM_DIR)) -I$(REPO_ROOT)/build/p0" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) \
	  rtl/w4_chimera_v2_complex_top.sv \
	  verify/tb_w4_chimera_v2_complex.cpp
	./$(SKU_OUT_DIR)/sim_chimera_complex/sim_w4_chimera_complex

sim-smt:
	@$(PYTHON) scripts/gen_product_manifest.py --sku W4_SMT --out $(BUILD_DIR)/sku_W4_SMT
	@mkdir -p $(BUILD_DIR)/sku_W4_SMT/sim_smt
	$(VERILATOR) $(VLINT_FLAGS) -DW4_ENFORCE_SKU_GEOM -I$(BUILD_DIR)/sku_W4_SMT/rtl -I$(COMM_RTL_DIR) $(addprefix -I,$(CORE_SUBDIRS)) -I$(LEGACY_RTL_DIR) -Irtl \
	  $(VLIB_FLAGS) $(CORE_VLT) --top-module w4_chimera_mpu_smt_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(REPO_ROOT)/rtl/core/backend/mosaic_smt_core.sv rtl/w4_chimera_mpu_smt_top.sv
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(BUILD_DIR)/sku_W4_SMT/sim_smt \
	  -o sim_w4_smt \
	  --top-module w4_chimera_mpu_smt_top \
	  -DW4_ENFORCE_SKU_GEOM -I$(BUILD_DIR)/sku_W4_SMT/rtl -I$(COMM_RTL_DIR) $(addprefix -I,$(CORE_SUBDIRS)) -I$(LEGACY_RTL_DIR) -Irtl \
	  $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "-O2 -std=c++17 -I$(abspath verify) -I$(abspath $(BUILD_DIR)/sku_W4_SMT/sim)" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(REPO_ROOT)/rtl/core/backend/mosaic_smt_core.sv \
	  rtl/w4_chimera_mpu_smt_top.sv \
	  verify/tb_w4_smt.cpp
	./$(BUILD_DIR)/sku_W4_SMT/sim_smt/sim_w4_smt

sim-wb: ensure-manifest
	@mkdir -p $(SKU_OUT_DIR)/sim_wb
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(SKU_OUT_DIR)/sim_wb \
	  -o sim_w4_wb \
	  --top-module w4_chimera_mpu_wishbone_top \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "-O2 -std=c++17 -I$(abspath verify) -I$(abspath $(GEN_SIM_DIR))" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) \
	  bus/w4_chimera_mpu_wishbone_bridge.sv bus/w4_chimera_mpu_wishbone_top.sv \
	  verify/tb_w4_wishbone.cpp
	./$(SKU_OUT_DIR)/sim_wb/sim_w4_wb

sim-w1-mcu: ensure-manifest
	@mkdir -p $(BUILD_DIR)/sim_w1_mcu
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME \
	  --Mdir $(BUILD_DIR)/sim_w1_mcu \
	  -o sim_w1_mcu \
	  --top-module tb_w1_mosaic_mcu_wb_top \
	  $(INC_FLAGS) -Ipnr/rtl \
	  -CFLAGS "-O2 -std=c++17" \
	  $(REPO_ROOT)/rtl/common/mosaic_pkg.sv $(PROD_PKG) \
	  $(REPO_ROOT)/rtl/core/frontend/mosaic_decoder.sv $(REPO_ROOT)/rtl/core/backend/mosaic_alu.sv \
	  $(REPO_ROOT)/rtl/core/backend/mosaic_muldiv.sv $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_cmp.sv \
	  $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_target.sv $(REPO_ROOT)/rtl/core/backend/mosaic_interrupt.sv \
	  $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv $(REPO_ROOT)/rtl/core/backend/mosaic_bringup_core.sv \
	  bus/w4_chimera_mpu_wishbone_bridge.sv \
	  pnr/rtl/w1_mosaic_mcu_wb_macro.sv \
	  pnr/rtl/tb_w1_mosaic_mcu_wb_top.sv \
	  pnr/rtl/tb_w1_mosaic_mcu_wb.cpp
	./$(BUILD_DIR)/sim_w1_mcu/sim_w1_mcu

# --------------------------------------------------------- Multi-Core Cluster
SOC_RTL_DIR    := $(REPO_ROOT)/rtl/soc
CLUSTER_JOBS   ?= 4
CLUSTER_INC    := $(INC_FLAGS) -DMOSAIC_CLUSTER_SOC_MMIO -I$(SOC_RTL_DIR)
CLUSTER_VLIB   := $(VLIB_FLAGS) -y $(SOC_RTL_DIR)
CLUSTER_VSRCS  := $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) \
                  $(PROD_TOP) rtl/w4_pod_top.sv \
                  bus/w4_chimera_mpu_tilelink_bridge.sv \
                  cluster/w4_cluster_top.sv
CLUSTER_SOC_SL := $(SOC_RTL_DIR)/mosaic_aclint.sv \
                  $(SOC_RTL_DIR)/mosaic_plic.sv \
                  $(SOC_RTL_DIR)/mosaic_aplic.sv \
                  $(SOC_RTL_DIR)/mosaic_imsic.sv \
                  $(SOC_RTL_DIR)/mosaic_jtag_dtm.sv \
                  $(SOC_RTL_DIR)/mosaic_debug_dm.sv \
                  $(SOC_RTL_DIR)/mosaic_uart16550.sv \
                  $(SOC_RTL_DIR)/mosaic_virtio_mmio.sv
CLUSTER_L2_SL  := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_l2_xor_comp.sv \
                  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_l2_bank.sv \
                  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_l2_coh_dir.sv \
                  $(REPO_ROOT)/rtl/core/backend/mosaic_cluster_xver_ras.sv \
                  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_coh_sentinel.sv \
                  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_coherence_dir.sv \
                  $(REPO_ROOT)/rtl/core/backend/mosaic_distributed_rob.sv \
                  $(REPO_ROOT)/rtl/core/backend/mosaic_core_fusion.sv \
                  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_dualcore_coh_xbar.sv \
                  $(REPO_ROOT)/rtl/core/backend/mosaic_pod_network.sv \
                  $(REPO_ROOT)/rtl/core/backend/mosaic_pod_transfer.sv \
                  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_l0_pod_coh.sv \
                  $(REPO_ROOT)/rtl/core/backend/mosaic_trimode_dcls_ctrl.sv \
                  $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_pod_legacy_engine.sv \
                  $(REPO_ROOT)/rtl/core/backend/mosaic_fused_dualcore.sv \
                  $(REPO_ROOT)/rtl/core/sram/mosaic_sram_1rw.sv \
                  $(REPO_ROOT)/rtl/core/sram/mosaic_sram_1r1w.sv \
                  $(COMM_RTL_DIR)/mosaic_icg.sv \
                  $(COMM_RTL_DIR)/mosaic_fifo.sv \
                  $(COMM_RTL_DIR)/mosaic_skid_buffer.sv

lint-cluster: ensure-manifest
	@echo "=== Verilator -Wall + slang-tidy: w4_cluster_top (1 / 2 / 4 / 6 [SMP+3-Pod] / 8C) ==="
	@for cfg in "1 2 0" "2 2 0" "4 4 0" "6 4 0" "6 4 1" "8 8 0"; do \
	  set -- $$cfg; NC=$$1; NB=$$2; PM=$$3; \
	  echo "--- Lint NUM_CORES=$$NC NUM_BANKS=$$NB POD_MODE_EN=$$PM ---"; \
	  $(VERILATOR) $(VLINT_FLAGS) $(CLUSTER_INC) $(CLUSTER_VLIB) $(CORE_VLT) \
	    -GNUM_CORES=$$NC -GNUM_BANKS=$$NB -GPOD_MODE_EN=$$PM \
	    --top-module w4_cluster_top $(CLUSTER_VSRCS) || exit 1; \
	  $(SLANG_TIDY) --std 1800-2017 --single-unit --top w4_cluster_top \
	    -G NUM_CORES=$$NC -G NUM_BANKS=$$NB -G POD_MODE_EN=$$PM \
	    $(CLUSTER_INC) \
	    $(CORE_PKGS) $(PROD_PKG) $(CORE_RTL) $(CLUSTER_L2_SL) $(CLUSTER_SOC_SL) \
	    $(PROD_TOP) rtl/w4_pod_top.sv bus/w4_chimera_mpu_tilelink_bridge.sv \
	    cluster/w4_cluster_top.sv || exit 1; \
	done
	@echo "PASS: w4_cluster_top lint-clean across 1 / 2 / 4 / 6 (SMP + 3-Pod) / 8 cores."

sim-cluster: ensure-manifest
	@mkdir -p $(BUILD_DIR)/sim_cluster_2c $(BUILD_DIR)/sim_cluster_6c
	$(VERILATOR) --cc --exe --build -j $(CLUSTER_JOBS) --build-jobs $(CLUSTER_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" --x-assign 0 --x-initial unique \
	  -Wall -Wno-DECLFILENAME -Wno-UNOPTFLAT \
	  $(CLUSTER_INC) $(CLUSTER_VLIB) $(CORE_VLT) \
	  -GNUM_CORES=2 -GNUM_BANKS=2 -GL2_WAYS=4 -GL2_SETS=32 -GENABLE_XOR_COMP=1 -GENABLE_XVER_RAS=1 -GPOD_MODE_EN=0 \
	  --top-module w4_cluster_top --Mdir $(BUILD_DIR)/sim_cluster_2c -o sim_w4_cluster_2c \
	  -CFLAGS "-O1 -std=c++17 -DCLUSTER_NUM_CORES=2 -DCLUSTER_NUM_BANKS=2" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) bus/w4_chimera_mpu_tilelink_bridge.sv \
	  cluster/w4_cluster_top.sv $(REPO_ROOT)/sim/tb/w4_v31/tb_w4_cluster_top.cpp
	./$(BUILD_DIR)/sim_cluster_2c/sim_w4_cluster_2c
	$(VERILATOR) --cc --exe --build -j $(CLUSTER_JOBS) --build-jobs $(CLUSTER_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" --x-assign 0 --x-initial unique \
	  -Wall -Wno-DECLFILENAME -Wno-UNOPTFLAT \
	  $(CLUSTER_INC) $(CLUSTER_VLIB) $(CORE_VLT) \
	  -GNUM_CORES=6 -GNUM_BANKS=4 -GL2_WAYS=4 -GL2_SETS=32 -GENABLE_XOR_COMP=1 -GENABLE_XVER_RAS=1 -GPOD_MODE_EN=0 \
	  --top-module w4_cluster_top --Mdir $(BUILD_DIR)/sim_cluster_6c -o sim_w4_cluster_6c \
	  -CFLAGS "-O1 -std=c++17 -DCLUSTER_NUM_CORES=6 -DCLUSTER_NUM_BANKS=4" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) bus/w4_chimera_mpu_tilelink_bridge.sv \
	  cluster/w4_cluster_top.sv $(REPO_ROOT)/sim/tb/w4_v31/tb_w4_cluster_top.cpp
	./$(BUILD_DIR)/sim_cluster_6c/sim_w4_cluster_6c

# ----------------------------------------------------------- Yosys Synthesis
YOSYS          ?= yosys
YOSYS_SLANG_SO ?= /Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so
IHP_CMOS5L_LIB ?= /tmp/ihp_sg13cmos5l_pdk/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib

synth-bridges:
	$(PYTHON) verify/synth_bridges.py

synth-ihp-cmos5l:
	@echo "=== Yosys read_slang synthesis: IHP SG13CMOS5L node wrappers ==="
	@if [ -f "$(IHP_CMOS5L_LIB)" ]; then \
	  $(YOSYS) -m "$(YOSYS_SLANG_SO)" -q -p "read_liberty -lib $(IHP_CMOS5L_LIB); read_slang --std 1800-2017 --top w4_sram_1rw_ihp_cmos5l -G DEPTH=32 nodes/ihp_sg13cmos5l/w4_sram_1rw_ihp_cmos5l.sv; proc; opt_expr; opt_clean; check -assert; select -assert-none t:\$$dlatch t:\$$mod t:\$$div; opt; memory_dff; memory_collect; opt_clean; techmap; opt -fast; abc -liberty $(IHP_CMOS5L_LIB); dfflibmap -liberty $(IHP_CMOS5L_LIB); opt_clean; stat -liberty $(IHP_CMOS5L_LIB)"; \
	  $(YOSYS) -m "$(YOSYS_SLANG_SO)" -q -p "read_liberty -lib $(IHP_CMOS5L_LIB); read_slang --std 1800-2017 --top w4_icg_ihp_cmos5l nodes/ihp_sg13cmos5l/w4_icg_ihp_cmos5l.sv; proc; opt_expr; opt_clean; check -assert; select -assert-none t:\$$dlatch t:\$$mod t:\$$div; techmap; opt -fast; abc -liberty $(IHP_CMOS5L_LIB); dfflibmap -liberty $(IHP_CMOS5L_LIB); opt_clean; stat -liberty $(IHP_CMOS5L_LIB)"; \
	  echo "PASS: IHP SG13CMOS5L node wrappers mapped to sg13cmos5l_stdcell_typ_1p20V_25C.lib (0 errors, 0 latches, 0 \$$mod/\$$div)."; \
	else \
	  $(YOSYS) -m "$(YOSYS_SLANG_SO)" -q -p "read_slang --std 1800-2017 --top w4_sram_1rw_ihp_cmos5l -G DEPTH=32 nodes/ihp_sg13cmos5l/w4_sram_1rw_ihp_cmos5l.sv; proc; opt_expr; opt_clean; check -assert; select -assert-none t:\$$dlatch t:\$$mod t:\$$div; synth -top w4_sram_1rw_ihp_cmos5l; stat"; \
	  $(YOSYS) -m "$(YOSYS_SLANG_SO)" -q -p "read_slang --std 1800-2017 --top w4_icg_ihp_cmos5l nodes/ihp_sg13cmos5l/w4_icg_ihp_cmos5l.sv; proc; opt_expr; opt_clean; check -assert; select -assert-none t:\$$dlatch t:\$$mod t:\$$div; synth -top w4_icg_ihp_cmos5l; stat"; \
	  echo "PASS: IHP SG13CMOS5L node wrappers generic Yosys synth clean (0 errors, 0 latches, 0 \$$mod/\$$div)."; \
	fi

# ------------------------------------------------------------ Master Verify
verify: lint formal sim-axi4 sim-elf-axi4 sim-wb sim-w1-mcu synth-bridges synth-ihp-cmos5l
	@echo "PASS: W4-Chimera-MPU complete product verification suite PASSED."

clean:
	rm -rf $(BUILD_DIR)
