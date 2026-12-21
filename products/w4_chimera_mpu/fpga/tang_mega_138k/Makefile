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

INC_FLAGS     := -Iconfig -I$(GEN_RTL_DIR) -I$(COMM_RTL_DIR) -I$(CORE_RTL_DIR) \
                 -I$(PROD_ROOT)/rtl -I$(PROD_ROOT)/bus -Irtl
VLIB_FLAGS    := -y $(CORE_RTL_DIR) -y $(COMM_RTL_DIR)

CORE_PKGS     := $(CORE_RTL_DIR)/mosaic_pkg.sv $(CORE_RTL_DIR)/mosaic_uop_pkg.sv $(CORE_RTL_DIR)/mosaic_htlb_pkg.sv
PROD_PKG      := $(PROD_ROOT)/rtl/w4_chimera_mpu_pkg.sv
PROD_TOP      := $(PROD_ROOT)/rtl/w4_chimera_mpu_top.sv
WB_BRIDGE     := $(PROD_ROOT)/bus/w4_chimera_mpu_wishbone_bridge.sv
WB_TOP        := $(PROD_ROOT)/bus/w4_chimera_mpu_wishbone_top.sv
CORE_VLT      := $(PROD_ROOT)/verify/mosaic_core_lint.vlt

CHIMERA_RTL   := $(CORE_RTL_DIR)/mosaic_chimera_ctrl.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_parsevm.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_emitter.sv

FPGA_RTL      := rtl/tang138k_uart.sv \
                 rtl/tang138k_bram.sv \
                 rtl/tang138k_ddr3_wb.sv \
                 rtl/tang138k_wasm_mmio.sv \
                 rtl/tang138k_soc_top.sv

CORE_VENTRY   := $(CORE_RTL_DIR)/mosaic_ztso_snoop.sv \
                 $(CORE_RTL_DIR)/mosaic_core.sv

# Full core RTL closure for slang-tidy --single-unit
CORE_SLANG    := $(CORE_RTL_DIR)/mosaic_ztso_snoop.sv \
                 $(CORE_RTL_DIR)/mosaic_alu.sv \
                 $(CORE_RTL_DIR)/mosaic_amo_alu.sv \
                 $(CORE_RTL_DIR)/mosaic_amo_unit.sv \
                 $(CORE_RTL_DIR)/mosaic_arbiter.sv \
                 $(CORE_RTL_DIR)/mosaic_bottleneck_ctrl.sv \
                 $(CORE_RTL_DIR)/mosaic_branch_cmp.sv \
                 $(CORE_RTL_DIR)/mosaic_branch_target.sv \
                 $(CORE_RTL_DIR)/mosaic_cache.sv \
                 $(CORE_RTL_DIR)/mosaic_cache_bank.sv \
                 $(CORE_RTL_DIR)/mosaic_cache_line_bridge.sv \
                 $(CORE_RTL_DIR)/mosaic_cfi_unit.sv \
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
                 $(CORE_RTL_DIR)/mosaic_hier_mmu.sv \
                 $(CORE_RTL_DIR)/mosaic_icache.sv \
                 $(CORE_RTL_DIR)/mosaic_idec_queue.sv \
                 $(CORE_RTL_DIR)/mosaic_imc.sv \
                 $(CORE_RTL_DIR)/mosaic_interrupt.sv \
                 $(CORE_RTL_DIR)/mosaic_iq.sv \
                 $(CORE_RTL_DIR)/mosaic_l1_cache_path.sv \
                 $(CORE_RTL_DIR)/mosaic_l1_tlb.sv \
                 $(CORE_RTL_DIR)/mosaic_l2_stlb.sv \
                 $(CORE_RTL_DIR)/mosaic_lane_broker.sv \
                 $(CORE_RTL_DIR)/mosaic_llb.sv \
                 $(CORE_RTL_DIR)/mosaic_load_queue.sv \
                 $(CORE_RTL_DIR)/mosaic_locality_path.sv \
                 $(CORE_RTL_DIR)/mosaic_lsu_endpoint.sv \
                 $(CORE_RTL_DIR)/mosaic_lsu_pool.sv \
                 $(CORE_RTL_DIR)/mosaic_lt_classifier.sv \
                 $(CORE_RTL_DIR)/mosaic_macro_desc.sv \
                 $(CORE_RTL_DIR)/mosaic_md_unit.sv \
                 $(CORE_RTL_DIR)/mosaic_mmu_v31.sv \
                 $(CORE_RTL_DIR)/mosaic_dual_flags_rename.sv \
                 $(CORE_RTL_DIR)/mosaic_csa_agu.sv \
                 $(CORE_RTL_DIR)/mosaic_mpp_gate.sv \
                 $(CORE_RTL_DIR)/mosaic_mshr.sv \
                 $(CORE_RTL_DIR)/mosaic_muldiv.sv \
                 $(CORE_RTL_DIR)/mosaic_owner_fsm.sv \
                 $(CORE_RTL_DIR)/mosaic_pmask.sv \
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
                 $(CORE_RTL_DIR)/mosaic_uvrf.sv \
                 $(CORE_RTL_DIR)/mosaic_vrf.sv \
                 $(CORE_RTL_DIR)/mosaic_slot0_hook_cam.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_bndry_predec.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_d0_slicer.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_microstate.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_d1_d2_pipe.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_d3_fuser.sv \
                 $(CORE_RTL_DIR)/mosaic_chimera_v31_fe_top.sv \
                 $(CORE_RTL_DIR)/mosaic_dual_fe_arb.sv \
                 $(CORE_RTL_DIR)/mosaic_wb_arbiter.sv \
                 $(CORE_RTL_DIR)/mosaic_core.sv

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
	  $(CORE_RTL_DIR)/mosaic_pkg.sv $(CHIMERA_RTL) rtl/tang138k_wasm_mmio.sv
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
