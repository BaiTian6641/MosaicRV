# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# Makefile -- Build, Simulation, and Remote VCU1525 FPGA Verification Flow for
# `tools/vcu1525_pcie_bench/` (Reusable W1.5 `Lake Wingra` & W4 `Chimera-Omni`).
# ==============================================================================

REPO_ROOT  := $(abspath ../..)
W15_DIR    ?= $(REPO_ROOT)/products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench
BUILD_DIR  ?= $(abspath build)
VERIFY_DIR := $(abspath verify)
JOBS       ?= 10

ifeq ($(filter clean remote-program,$(MAKECMDGOALS)),)
  ifeq ($(wildcard $(W15_DIR)/rtl/mcu_core),)
    $(error W15_DIR='$(W15_DIR)' does not exist on this branch. Stage 1 W1.5 harness builds require frozen W1.5 Lake Wingra RTL from 'origin/feat/w15-v5.6-uoc-snoop'; check out a W1.5 worktree or pass W15_DIR=/path/to/wt_w15_v56/products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench)
  endif
endif

RISCV_GCC     ?= riscv64-elf-gcc
RISCV_OBJCOPY ?= riscv64-elf-objcopy
RISCV_OBJDUMP ?= riscv64-elf-objdump
VERILATOR     ?= verilator

REMOTE_HOST ?= baitian6641@192.168.8.235
REMOTE_WORK ?= /home/baitian6641/mosaicrv_vcu1525_work
FPGA_PART   ?= xcvu9p-fsgd2104-2L-e

VLT_INCS := \
  -I$(W15_DIR)/config \
  -I$(REPO_ROOT)/rtl/common \
  -I$(REPO_ROOT)/rtl/core/sram \
  -I$(REPO_ROOT)/rtl/core/frontend \
  -I$(REPO_ROOT)/rtl/core/chimera \
  -I$(REPO_ROOT)/rtl/core/mmu \
  -I$(REPO_ROOT)/rtl/core/backend \
  -I$(REPO_ROOT)/rtl/core/lsu_cache \
  -I$(W15_DIR)/rtl \
  -I$(W15_DIR)/rtl/mcu_core \
  -I$(W15_DIR)/rtl/mem \
  -I$(W15_DIR)/rtl/soc \
  -I$(abspath rtl)

RTL_SRCS := \
  $(REPO_ROOT)/rtl/common/mosaic_pkg.sv \
  $(REPO_ROOT)/rtl/common/mosaic_icg.sv \
  $(REPO_ROOT)/rtl/core/frontend/mosaic_decoder.sv \
  $(REPO_ROOT)/rtl/core/backend/mosaic_alu.sv \
  $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_cmp.sv \
  $(REPO_ROOT)/rtl/core/frontend/mosaic_branch_target.sv \
  $(REPO_ROOT)/rtl/core/backend/mosaic_muldiv.sv \
  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_amo_alu.sv \
  $(REPO_ROOT)/rtl/core/mmu/mosaic_ptw.sv \
  $(REPO_ROOT)/rtl/core/mmu/mosaic_ptw2.sv \
  $(REPO_ROOT)/rtl/core/mmu/mosaic_tlb.sv \
  $(REPO_ROOT)/rtl/core/mmu/mosaic_pmp.sv \
  $(REPO_ROOT)/rtl/core/chimera/mosaic_chimera_nano_mcu_fe.sv \
  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_l0_bank.sv \
  $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_tile_l0.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_core_pkg.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_amo_alu.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_muldiv_dsp.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_bsram_uoc.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_bpu.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_fp_lane.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_fp_divsqrt.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_fpr_rf.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_vpu_128.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_icache_32k.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_if_stage.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_id_rf_stage.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_ex_stage.sv \
  $(W15_DIR)/rtl/mem/w4_tile_l0_data_gw5a.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_lsu_1p5.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_l1d_cache_16k.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_mmu_wrap.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_csr_pmu_trap.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_chimera_ucode_seq.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_chimera_fillopt.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_chimera_fe.sv \
  $(W15_DIR)/rtl/mcu_core/mcu_core_top.sv \
  $(W15_DIR)/rtl/mem/tang_xip_cache_prefetch.sv \
  $(W15_DIR)/rtl/soc/rr_arbiter.sv \
  $(W15_DIR)/rtl/soc/skid_buffer.sv \
  $(W15_DIR)/rtl/soc/tang_axi4_reg_slice64.sv \
  $(W15_DIR)/rtl/soc/tang_axi4_smart_hub.sv \
  $(W15_DIR)/rtl/soc/tang_st7735s_spi_dma.sv \
  $(abspath rtl/vcu_bench_pkg.sv) \
  $(abspath rtl/vcu_sysmon_guard.sv) \
  $(abspath rtl/vcu_dma_coherence_inj.sv) \
  $(abspath rtl/vcu_emu_ram_axi.sv) \
  $(abspath rtl/vcu_emu_flash_psram.sv) \
  $(abspath rtl/vcu_emu_periph.sv) \
  $(abspath rtl/vcu_ctrl_sysmon_regs.sv) \
  $(abspath rtl/vcu_dut_w15_adapter.sv) \
  $(abspath rtl/vcu_bench_core.sv) \
  $(abspath rtl/vcu_host_router.sv) \
  $(abspath rtl/vcu_sim_top.sv)

DIAG_BIN  := $(BUILD_DIR)/fw_vcu1525_diag.bin
BENCH_BIN := $(BUILD_DIR)/fw_v55_sv39_bench.bin
SIM_EXE   := $(BUILD_DIR)/vlt/sim_vcu1525

.PHONY: all lint fw sim sim-diag sim-bench remote-sync remote-bitstream remote-program clean

all: lint sim

lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module vcu_sim_top $(VLT_INCS) $(RTL_SRCS)

$(DIAG_BIN): $(VERIFY_DIR)/fw_vcu1525_diag.S $(VERIFY_DIR)/fw_vcu1525_diag.c $(VERIFY_DIR)/fw_vcu1525_diag.ld
	@mkdir -p $(BUILD_DIR)
	$(RISCV_GCC) -march=rv64imac_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64 \
	  -mcmodel=medany -mno-relax -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles \
	  -Wall -Wextra -T $(VERIFY_DIR)/fw_vcu1525_diag.ld \
	  $(VERIFY_DIR)/fw_vcu1525_diag.S $(VERIFY_DIR)/fw_vcu1525_diag.c \
	  -o $(BUILD_DIR)/fw_vcu1525_diag.elf
	@FP64=$$($(RISCV_OBJDUMP) -d $(BUILD_DIR)/fw_vcu1525_diag.elf | grep -cE '\b(fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fmadd\.d|fcvt\.[wdl]+\.d|fcvt\.d\.)\b' || true); \
	  echo "[ISA_CHECK] fw_vcu1525_diag.elf FP64_INSNS=$$FP64"; \
	  test "$$FP64" -eq 0
	$(RISCV_OBJCOPY) -O binary $(BUILD_DIR)/fw_vcu1525_diag.elf $(DIAG_BIN)

$(BENCH_BIN):
	@mkdir -p $(BUILD_DIR)
	$(MAKE) -C $(W15_DIR) -s build/fw/cm_o3_bundle.o build/fw/dhry_o3_bundle.o
	$(RISCV_GCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -Os \
	  -ffunction-sections -fdata-sections -ffreestanding -fno-builtin -nostdlib -nostartfiles \
	  -Wall -Wextra -I$(W15_DIR)/fw/rtos -I$(W15_DIR)/fw/rtos/bare_include \
	  -I$(W15_DIR)/fw/thumb2 -I$(W15_DIR)/fw/benchmarks \
	  -T $(W15_DIR)/verify/fw_v55_sv39_bench.ld \
	  $(W15_DIR)/verify/fw_v55_sv39_bench.S $(W15_DIR)/verify/fw_v55_sv39_bench.c \
	  $(W15_DIR)/fw/rtos/bare_libc.c \
	  $(W15_DIR)/build/fw/cm_o3_bundle.o $(W15_DIR)/build/fw/dhry_o3_bundle.o \
	  -Wl,--gc-sections -o $(BUILD_DIR)/fw_v55_sv39_bench.elf
	@FP64=$$($(RISCV_OBJDUMP) -d $(BUILD_DIR)/fw_v55_sv39_bench.elf | grep -cE '\b(fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fmadd\.d|fcvt\.[wdl]+\.d|fcvt\.d\.)\b' || true); \
	  echo "[ISA_CHECK] fw_v55_sv39_bench.elf FP64_INSNS=$$FP64"; \
	  test "$$FP64" -eq 0
	$(RISCV_OBJCOPY) -O binary $(BUILD_DIR)/fw_v55_sv39_bench.elf $(BENCH_BIN)

fw: $(DIAG_BIN) $(BENCH_BIN)

$(SIM_EXE): $(RTL_SRCS) $(VERIFY_DIR)/tb_vcu1525_harness.cpp
	@mkdir -p $(BUILD_DIR)/vlt
	$(VERILATOR) --cc --exe --build -j $(JOBS) -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD \
	  --top-module vcu_sim_top $(VLT_INCS) $(RTL_SRCS) $(VERIFY_DIR)/tb_vcu1525_harness.cpp \
	  --Mdir $(BUILD_DIR)/vlt -o sim_vcu1525 -CFLAGS "-O2 -std=c++17"

sim-diag: $(SIM_EXE) $(DIAG_BIN)
	$(SIM_EXE) --diag $(DIAG_BIN) | tee $(VERIFY_DIR)/stage1_verilator_diag.log

sim-bench: $(SIM_EXE) $(BENCH_BIN)
	$(SIM_EXE) --bench $(BENCH_BIN) | tee $(VERIFY_DIR)/stage1_verilator_w15_bench.log

sim: sim-diag sim-bench

remote-sync:
	ssh -o BatchMode=yes $(REMOTE_HOST) 'mkdir -p $(REMOTE_WORK)/repo/products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench'
	cd $(REPO_ROOT) && rsync -azR --exclude 'tools/vcu1525_pcie_bench/build' \
	  ./rtl \
	  ./tools/vcu1525_pcie_bench \
	  $(REMOTE_HOST):$(REMOTE_WORK)/repo/
	rsync -az \
	  $(W15_DIR)/config \
	  $(W15_DIR)/rtl \
	  $(REMOTE_HOST):$(REMOTE_WORK)/repo/products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/

remote-bitstream: remote-sync
	ssh -o BatchMode=yes $(REMOTE_HOST) 'bash -lc "\
	  source /opt/AMD/2026.2/Vivado/settings64.sh && \
	  export FPGA_PART=$(FPGA_PART) && \
	  export REPO_ROOT=$(REMOTE_WORK)/repo && \
	  export BUILD_DIR=$(REMOTE_WORK)/vivado_out_$(FPGA_PART) && \
	  export JOBS=12 && \
	  mkdir -p \$$BUILD_DIR && \
	  vivado -mode batch -nojournal -log \$$BUILD_DIR/vivado_build.log \
	    -source \$$REPO_ROOT/tools/vcu1525_pcie_bench/vivado/build_vcu1525_w15.tcl"'

remote-program:
	ssh -o BatchMode=yes $(REMOTE_HOST) 'bash -lc "\
	  source /opt/AMD/2026.2/Vivado/settings64.sh && \
	  export BITFILE=$(REMOTE_WORK)/vivado_out_$(FPGA_PART)/vcu1525_w15_$(FPGA_PART).bit && \
	  vivado -mode batch -nojournal -nolog \
	    -source $(REMOTE_WORK)/repo/tools/vcu1525_pcie_bench/vivado/program_vcu1525.tcl"'

clean:
	rm -rf $(BUILD_DIR)
