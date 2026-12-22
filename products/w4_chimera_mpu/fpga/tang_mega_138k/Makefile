# ============================================================================
# Sipeed Tang Mega 138K (GW5AST-LV138FPG676A) + Tang Console FPGA SoC Makefile
# Targets: firmware, lint (Verilator -Wall + slang-tidy), sim (live Verilator
# full-SoC serial 8N1 UART + Hardware Wasm boot), synth (real Yosys
# read_slang + synth_gowin -family gw5a), bitstream, clean.
#
# GNU Make 3.81 compatible (no .ONESHELL, no !=).
# ============================================================================

REPO_ROOT     := $(abspath ../../../..)
PROD_ROOT     := $(abspath ../..)
PROFILE       ?= p3
SYNTH_PROFILE ?= p0
GEN_RTL_DIR   := $(REPO_ROOT)/build/$(PROFILE)/rtl
SYNTH_GEN_DIR := $(REPO_ROOT)/build/$(SYNTH_PROFILE)/rtl
CORE_RTL_DIR  := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR  := $(REPO_ROOT)/rtl/common
BUILD_DIR     := build

VERILATOR     ?= verilator
SLANG_TIDY    ?= slang-tidy
PYTHON        ?= python3
BUILD_JOBS    ?= 8
SIM_BAUD_DIV  ?= 16

CORE_SUBDIRS  := $(CORE_RTL_DIR)/sram $(CORE_RTL_DIR)/frontend $(CORE_RTL_DIR)/chimera $(CORE_RTL_DIR)/mmu $(CORE_RTL_DIR)/backend $(CORE_RTL_DIR)/fpu_vpu $(CORE_RTL_DIR)/lsu_cache
LEGACY_DIR    := $(REPO_ROOT)/archive/rtl_legacy_chimera
INC_FLAGS     := -Iconfig -I$(GEN_RTL_DIR) -I$(COMM_RTL_DIR) $(addprefix -I,$(CORE_SUBDIRS)) -I$(LEGACY_DIR) \
                 -I$(PROD_ROOT)/rtl -I$(PROD_ROOT)/bus -Irtl
VLIB_FLAGS    := $(addprefix -y ,$(CORE_SUBDIRS)) -y $(COMM_RTL_DIR) -y $(LEGACY_DIR)

CORE_PKGS     := $(REPO_ROOT)/rtl/common/mosaic_pkg.sv $(REPO_ROOT)/rtl/common/mosaic_uop_pkg.sv $(REPO_ROOT)/rtl/common/mosaic_htlb_pkg.sv $(REPO_ROOT)/rtl/core/backend/mosaic_core_internal_pkg.sv
PROD_PKG      := $(PROD_ROOT)/rtl/w4_chimera_mpu_pkg.sv
PROD_TOP      := $(PROD_ROOT)/rtl/w4_chimera_mpu_top.sv
WB_BRIDGE     := $(PROD_ROOT)/bus/w4_chimera_mpu_wishbone_bridge.sv
WB_TOP        := $(PROD_ROOT)/bus/w4_chimera_mpu_wishbone_top.sv
CORE_VLT      := $(PROD_ROOT)/verify/mosaic_core_lint.vlt

CHIMERA_RTL   := $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv \
                 $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv \
                 $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv

FPGA_RTL      := rtl/tang138k_uart.sv \
                 rtl/tang138k_bram.sv \
                 rtl/tang138k_ddr3_wb.sv \
                 rtl/tang138k_wasm_mmio.sv \
                 rtl/tang138k_soc_top.sv

CORE_VENTRY   := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_core.sv

# Full core RTL closure for slang-tidy --single-unit
CORE_SLANG    := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_alu.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_amo_alu.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_amo_unit.sv \
                 $(REPO_ROOT)/rtl/common/mosaic_arbiter.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_bottleneck_ctrl.sv \
                 $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_cmp.sv \
                 $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_target.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_cache.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_cache_bank.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_cache_line_bridge.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_cfi_unit.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_cluster.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_cluster_bypass.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_csr.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_dataflow_fusion.sv \
                 $(REPO_ROOT)/rtl/core/frontend/mosaic_decoder.sv \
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
                 $(REPO_ROOT)/rtl/core/backend/mosaic_dual_flags_rename.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_csa_agu.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_mpp_gate.sv \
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
                 $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_uvrf.sv \
                 $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_vrf.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_slot0_hook_cam.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_bndry_predec.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d0_slicer.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_microstate.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_d3_fuser.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_v31_fe_top.sv \
                 $(REPO_ROOT)/rtl/core/frontend/mosaic_dual_fe_arb.sv \
                 $(REPO_ROOT)/rtl/core/frontend/mosaic_core_decode_group.sv \
                 $(REPO_ROOT)/rtl/core/frontend/mosaic_core_fe_fetch_ftq.sv \
                 $(REPO_ROOT)/rtl/core/frontend/mosaic_core_fe_fusion_iq.sv \
                 $(REPO_ROOT)/rtl/core/chimera/mosaic_core_chimera_v31_fe.sv \
                 $(REPO_ROOT)/rtl/core/mmu/mosaic_core_mmu_pmp_subsys.sv \
                 $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_core_vec_subsys.sv \
                 $(REPO_ROOT)/rtl/core/fpu_vpu/mosaic_core_uvrf_aux_omni.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_core_prod_tile_l0.sv \
                 $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_core_l1d_lsu_ctrl.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_core_tma_pmu.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_core_exec_clusters.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_core_sys_commit_pmu.sv \
                 $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_core_chimera_legacy_fe.sv \
                 $(REPO_ROOT)/archive/rtl_legacy_chimera/mosaic_core_unconv_legacy.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_wb_arbiter.sv \
                 $(REPO_ROOT)/rtl/core/backend/mosaic_core.sv

VLINT_FLAGS   := --lint-only -Wall -Wno-DECLFILENAME

.PHONY: help ensure-manifest ensure-synth-manifest fw lint sim synth bitstream verify clean

help:
	@echo "Sipeed Tang Mega 138K (GW5AST-LV138FPG676A) Bare-Metal FPGA SoC:"
	@echo "  make fw         Assemble bare-metal RV64 UART+Wasm monitor (fw/boot_monitor.hex)"
	@echo "  make lint       Verilator -Wall + slang-tidy across all FPGA SoC RTL"
	@echo "  make sim        Live full-SoC Verilator serial 8N1 UART + Hardware Wasm boot"
	@echo "  make synth      Real Yosys read_slang + synth_gowin -family gw5a (GW5AST-138B)"
	@echo "  make bitstream  Run scripts/build_bitstream.sh (Yosys + nextpnr/gowin_pack if installed)"
	@echo "  make verify     Run fw + lint + sim + synth"
	@echo "  make clean      Remove local build/ directory"

ensure-manifest:
	@if [ ! -f "$(GEN_RTL_DIR)/mosaic_cfg_pkg.svh" ]; then \
	  $(MAKE) -C "$(REPO_ROOT)" PROFILE=$(PROFILE) manifest; \
	fi

ensure-synth-manifest:
	@if [ ! -f "$(SYNTH_GEN_DIR)/mosaic_cfg_pkg.svh" ]; then \
	  $(MAKE) -C "$(REPO_ROOT)" PROFILE=$(SYNTH_PROFILE) manifest; \
	fi

fw: fw/boot_monitor.hex

fw/boot_monitor.hex: fw/boot_monitor.py
	$(PYTHON) fw/boot_monitor.py fw/boot_monitor.hex

# ---------------------------------------------------------------------- Lint
lint: ensure-manifest fw
	@echo "=== Verilator -Wall lint: Tang Mega 138K SoC peripherals ==="
	$(VERILATOR) $(VLINT_FLAGS) --top-module tang138k_uart rtl/tang138k_uart.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module tang138k_bram rtl/tang138k_bram.sv
	$(VERILATOR) $(VLINT_FLAGS) --top-module tang138k_ddr3_wb rtl/tang138k_ddr3_wb.sv
	$(VERILATOR) $(VLINT_FLAGS) -DTANG138K_ENABLE_DDR3_PINS --top-module tang138k_ddr3_wb rtl/tang138k_ddr3_wb.sv
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) --top-module tang138k_wasm_mmio \
	  $(REPO_ROOT)/rtl/common/mosaic_pkg.sv $(CHIMERA_RTL) rtl/tang138k_wasm_mmio.sv
	@echo "=== Verilator -Wall lint: full tang138k_soc_top (canonical W4-Chimera-MPU) ==="
	$(VERILATOR) $(VLINT_FLAGS) $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  --top-module tang138k_soc_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(WB_BRIDGE) $(WB_TOP) \
	  $(CHIMERA_RTL) $(FPGA_RTL)
	@echo "=== Verilator -Wall lint: full tang138k_soc_top (+DDR3 pins) ==="
	$(VERILATOR) $(VLINT_FLAGS) -DTANG138K_ENABLE_DDR3_PINS $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  --top-module tang138k_soc_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(WB_BRIDGE) $(WB_TOP) \
	  $(CHIMERA_RTL) $(FPGA_RTL)
	@echo "=== slang-tidy AST & RTL hygiene check ==="
	$(SLANG_TIDY) --std 1800-2017 --single-unit $(INC_FLAGS) \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_SLANG) $(PROD_TOP) $(WB_BRIDGE) $(WB_TOP) \
	  $(CHIMERA_RTL) $(FPGA_RTL)
	@echo "PASS: Verilator -Wall + slang-tidy clean (0 warnings, 0 errors)."

# ---------------------------------------------------- Live Verilator Full-SoC Boot
sim: ensure-manifest fw
	@mkdir -p $(BUILD_DIR)/sim
	$(VERILATOR) --cc --exe --build -j $(BUILD_JOBS) \
	  -Wall -Wno-DECLFILENAME \
	  -GUART_BAUD_DIV=$(SIM_BAUD_DIV) \
	  --Mdir $(BUILD_DIR)/sim \
	  -o sim_tang138k_soc \
	  --top-module tang138k_soc_top \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "-O2 -std=c++17 -DSIM_UART_BAUD_DIV=$(SIM_BAUD_DIV)" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(WB_BRIDGE) $(WB_TOP) \
	  $(CHIMERA_RTL) $(FPGA_RTL) \
	  verify/tb_tang138k_soc.cpp
	./$(BUILD_DIR)/sim/sim_tang138k_soc

# ---------------------------------------------------- Real Yosys Gowin GW5A Synth
synth: ensure-synth-manifest fw
	$(PYTHON) scripts/synth_gowin.py --profile $(SYNTH_PROFILE) --build-dir $(BUILD_DIR)/synth

bitstream: ensure-synth-manifest fw
	bash scripts/build_bitstream.sh

verify: fw lint sim synth
	@echo "PASS: Tang Mega 138K FPGA SoC complete verification suite PASSED."

clean:
	rm -rf $(BUILD_DIR)
