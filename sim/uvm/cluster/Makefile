# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/uvm/cluster/Makefile -- Self-contained Verilator 5.052 IEEE 1800.2 UVM
# Verification Suite for MosaicRV Cluster Coherence, Bus/IRQ/Debug & DCLS/TMR.
#
# Low-RAM discipline: Verilator & C++ build capped at `-j 1`.
# ============================================================================

REPO_ROOT  ?= ../../..
VERILATOR  ?= verilator
BUILD_DIR  := $(REPO_ROOT)/build/uvm_cluster
BIN        := $(BUILD_DIR)/Vtb_uvm_cluster_top
SEEDS      ?= 108
BASE_SEED  ?= 1
COV_OUT    := cluster_uvm_coverage.json

RTL_SRCS := \
	$(REPO_ROOT)/rtl/common/mosaic_sram_1rw.sv \
	$(REPO_ROOT)/rtl/core/mosaic_l2_xor_comp.sv \
	$(REPO_ROOT)/rtl/core/mosaic_l2_bank.sv \
	$(REPO_ROOT)/rtl/core/mosaic_l2_coh_dir.sv \
	$(REPO_ROOT)/products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv \
	$(REPO_ROOT)/products/w4_chimera_mpu/bus/w4_chimera_mpu_tilelink_bridge.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_aclint.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_plic.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_aplic.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_imsic.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_jtag_dtm.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_debug_dm.sv \
	$(REPO_ROOT)/rtl/core/mosaic_trimode_dcls_ctrl.sv \
	$(REPO_ROOT)/rtl/core/mosaic_cluster_xver_ras.sv \
	$(REPO_ROOT)/rtl/core/mosaic_coh_sentinel.sv

UVM_SRCS := \
	mosaic_cluster_uvm_pkg.sv \
	seq_multicore_coherence_litmus.sv \
	seq_bus_irq_debug_rand.sv \
	seq_dcls_tmr_fault_inject.sv \
	tb_uvm_cluster_top.sv

VERILATOR_FLAGS := \
	--cc --exe --build --timing --assert \
	-Wall -Wno-DECLFILENAME \
	-j 1 --build-jobs 1 \
	-I$(REPO_ROOT)/rtl/common \
	-I$(REPO_ROOT)/rtl/core \
	-I$(REPO_ROOT)/rtl/soc \
	-I$(REPO_ROOT)/products/w4_chimera_mpu/bus \
	--top-module tb_uvm_cluster_top \
	--Mdir $(BUILD_DIR)

.PHONY: all build run neg-control clean

all: build run neg-control

build: $(BIN)

$(BIN): $(UVM_SRCS) tb_uvm_cluster_main.cpp $(RTL_SRCS)
	@mkdir -p $(BUILD_DIR)
	$(VERILATOR) $(VERILATOR_FLAGS) $(RTL_SRCS) $(UVM_SRCS) tb_uvm_cluster_main.cpp

run: $(BIN)
	$(BIN) --seed $(BASE_SEED) --seeds $(SEEDS) --suite all --cov-out $(COV_OUT)

neg-control: $(BIN)
	$(BIN) --negative-control

clean:
	rm -rf $(BUILD_DIR)
