# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/uvm/cluster/Makefile -- Self-contained Verilator 5.052 IEEE 1800.2 UVM
# Verification Suite for MosaicRV Cluster Coherence, Bus/IRQ/Debug & DCLS/TMR.
#
# Low-RAM discipline: Verilator & C++ build capped at `-j 1`.
# ============================================================================

REPO_ROOT  ?= ../../..
VERILATOR  ?= verilator
BUILD_JOBS ?= 4
VFAST_SPLIT ?= --output-split 15000 --output-split-cfuncs 500
VFAST_MFLAGS ?= OPT_FAST=-O1 OPT_SLOW=-O0
BUILD_DIR  := $(REPO_ROOT)/build/uvm_cluster
BIN        := $(BUILD_DIR)/Vtb_uvm_cluster_top
SEEDS      ?= 108
BASE_SEED  ?= 1
COV_OUT    := cluster_uvm_coverage.json

# Transparent cross-worktree ccache acceleration.
CCACHE_LIBEXEC := $(wildcard /opt/homebrew/opt/ccache/libexec)
ifneq ($(CCACHE_LIBEXEC),)
  export PATH := $(CCACHE_LIBEXEC):$(PATH)
  export CCACHE_DIR ?= /Users/flare/MosaicRV/build/.ccache
  export CCACHE_BASEDIR ?= /Users/flare
  export CCACHE_NOHASHDIR ?= 1
  export CCACHE_SLOPPINESS ?= time_macros,include_file_mtime
endif

RTL_SRCS := \
	$(REPO_ROOT)/rtl/core/sram/mosaic_sram_1rw.sv \
	$(REPO_ROOT)/rtl/core/lsu_cache/mosaic_l2_xor_comp.sv \
	$(REPO_ROOT)/rtl/core/lsu_cache/mosaic_l2_bank.sv \
	$(REPO_ROOT)/rtl/core/lsu_cache/mosaic_l2_coh_dir.sv \
	$(REPO_ROOT)/products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv \
	$(REPO_ROOT)/products/w4_chimera_mpu/bus/w4_chimera_mpu_tilelink_bridge.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_aclint.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_plic.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_aplic.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_imsic.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_jtag_dtm.sv \
	$(REPO_ROOT)/rtl/soc/mosaic_debug_dm.sv \
	$(REPO_ROOT)/rtl/core/backend/mosaic_trimode_dcls_ctrl.sv \
	$(REPO_ROOT)/rtl/core/backend/mosaic_cluster_xver_ras.sv \
	$(REPO_ROOT)/rtl/core/lsu_cache/mosaic_coh_sentinel.sv

UVM_SRCS := \
	mosaic_cluster_uvm_pkg.sv \
	seq_multicore_coherence_litmus.sv \
	seq_bus_irq_debug_rand.sv \
	seq_dcls_tmr_fault_inject.sv \
	tb_uvm_cluster_top.sv

VERILATOR_FLAGS := \
	--cc --exe --build --timing --assert \
	-Wall -Wno-DECLFILENAME \
	-j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	$(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" \
	-CFLAGS "-O1 -std=c++17" \
	-I$(REPO_ROOT)/rtl/common \
	-I$(REPO_ROOT)/rtl/core/sram \
	-I$(REPO_ROOT)/rtl/core/lsu_cache \
	-I$(REPO_ROOT)/rtl/core/backend \
	-I$(REPO_ROOT)/rtl/soc \
	-I$(REPO_ROOT)/products/w4_chimera_mpu/bus \
	--top-module tb_uvm_cluster_top \
	--Mdir $(BUILD_DIR)

.PHONY: all build run neg-control mutant-check clean

all: build run neg-control

build: $(BIN)

$(BIN): $(UVM_SRCS) tb_uvm_cluster_main.cpp $(RTL_SRCS)
	@mkdir -p $(BUILD_DIR)
	$(VERILATOR) $(VERILATOR_FLAGS) $(RTL_SRCS) $(UVM_SRCS) tb_uvm_cluster_main.cpp

run: $(BIN)
	$(BIN) --seed $(BASE_SEED) --seeds $(SEEDS) --suite all --cov-out $(COV_OUT)

neg-control: $(BIN)
	$(BIN) --negative-control

# Wave 23 Track 23-D (P1-8): Real Compile-Time RTL Mutant Kill Proof (-j 1 low-RAM)
MUTANTS := \
	MOSAIC_L2_MUTANT_SKIP_PRCT_PROMOTE_PROBE:coh \
	MOSAIC_MOXOR_MUTANT_RAS_NO_MIRROR_FAILOVER:coh \
	MOSAIC_XVER_MUTANT_TMR_BYPASS_S0:dcls \
	MOSAIC_SENTINEL_MUTANT_SUPPRESS_CLAMP:dcls

mutant-check:
	@set -e; \
	killed=0; total=0; \
	for entry in $(MUTANTS); do \
	  macro=$${entry%%:*}; suite=$${entry##*:}; \
	  total=$$((total + 1)); \
	  mdir="$(BUILD_DIR)/mut_$$macro"; \
	  echo "=== [MUTANT $$total] Compiling real RTL mutant -D$$macro (suite=$$suite) ==="; \
	  rm -rf "$$mdir"; mkdir -p "$$mdir"; \
	  $(VERILATOR) --cc --exe --build --timing --assert \
	    -Wall -Wno-DECLFILENAME -j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	    $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" -CFLAGS "-O1 -std=c++17" \
	    -D$$macro \
	    -I$(REPO_ROOT)/rtl/common -I$(REPO_ROOT)/rtl/core/sram -I$(REPO_ROOT)/rtl/core/lsu_cache -I$(REPO_ROOT)/rtl/core/backend -I$(REPO_ROOT)/rtl/soc \
	    -I$(REPO_ROOT)/products/w4_chimera_mpu/bus \
	    --top-module tb_uvm_cluster_top --Mdir "$$mdir" \
	    $(RTL_SRCS) $(UVM_SRCS) tb_uvm_cluster_main.cpp >/dev/null; \
	  if "$$mdir/Vtb_uvm_cluster_top" --seed 1 --seeds 12 --suite "$$suite" --cov-out "$$mdir/mut_cov.json" >"$$mdir/run.log" 2>&1; then \
	    echo "[FAIL] RTL mutant -D$$macro SURVIVED (exit 0)! Log:"; \
	    tail -n 30 "$$mdir/run.log"; \
	    exit 1; \
	  else \
	    echo "[KILLED] Real RTL mutant -D$$macro caught cleanly by live UVM suite (suite=$$suite)!"; \
	    grep -m 3 -E "UVM_ERROR|SVA_VIOLATION|Result" "$$mdir/run.log" || true; \
	    killed=$$((killed + 1)); \
	  fi; \
	  rm -rf "$$mdir"; \
	done; \
	echo "========================================================================"; \
	echo "CLUSTER UVM REAL RTL MUTANT PROOF: $$killed / $$total KILLED (PASS)"; \
	echo "========================================================================"

clean:
	rm -rf $(BUILD_DIR)
