# SPDX-License-Identifier: Apache-2.0
# Lake Wingra W1.5 v5.8 VCU1525 Real-Silicon Bare-Metal ELF Suite (`FP64_INSNS == 0`)
#
# Environment / Make Overrides:
#   REPO_ROOT    : MosaicRV repository root (default: auto from Makefile path)
#   BUILD_DIR    : Out-of-tree build root (default: $(REPO_ROOT)/build/vcu1525_w15_v58_silicon)
#   PACK_INC_DIR : Chimera-Nano v3.2 generated pack directory containing
#                  `packs_v32_bundle.h`, `ebpf_v32.cp32`, and `wasm2_v32.cp32`
#                  (default: $(REPO_ROOT)/sw/packs_v32/generated)
#   JTAG_ELF_DIR : Output directory for 4 KiB-safe JTAG-AXI Tcl chunks
#                  (default: $(BUILD_DIR)/jtag_elfs)

FW_DIR       := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
KIT_DIR      := $(abspath $(FW_DIR)/..)
REPO_ROOT    ?= $(abspath $(KIT_DIR)/../../../../../../..)
BENCH_DIR    := $(REPO_ROOT)/products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench
BUILD_DIR    ?= $(REPO_ROOT)/build/vcu1525_w15_v58_silicon
PACK_INC_DIR ?= $(REPO_ROOT)/sw/packs_v32/generated
PIOASM_DIR   := $(BENCH_DIR)/tools/hyperpio
PIO_PROGS    := $(BENCH_DIR)/tools/hyperpio/programs
GEN_PIO_PY   := $(BENCH_DIR)/verify/v58_hyperpio_co/gen_pio_hdr.py
GEN_JTAG_PY  := $(FW_DIR)/gen_jtag_elf_data_w15.py

CC      ?= riscv64-elf-gcc
OBJCOPY ?= riscv64-elf-objcopy
OBJDUMP ?= riscv64-elf-objdump
PYTHON  ?= python3

CFLAGS_BASE := -march=rv64imacf_zicsr_zifencei -mabi=lp64 -mcmodel=medany -O2 \
               -ffreestanding -nostdlib -fno-builtin -Wall -Wextra -I$(FW_DIR) -I$(PACK_INC_DIR)
LDFLAGS     := -nostdlib -Wl,--build-id=none

BUILD        := $(BUILD_DIR)/fw
JTAG_ELF_DIR ?= $(BUILD_DIR)/jtag_elfs

ELF1 := $(BUILD)/w15_v58_smoke_vpu_zbc.elf
ELF2 := $(BUILD)/w15_v58_chimera_5isa_hook.elf
ELF3 := $(BUILD)/w15_v58_hyperpio_closedloop.elf
ELF4 := $(BUILD)/w15_v58_linux_rt_silicon.elf

.PHONY: all elf1 elf2 elf3 elf4 check_fp64 jtag_elfs clean

all: elf1 elf2 elf3 elf4 check_fp64

$(BUILD) $(JTAG_ELF_DIR):
	@mkdir -p $@

elf1: $(ELF1)
$(ELF1): $(FW_DIR)/w15_start.S $(FW_DIR)/elf1_smoke_vpu_zbc.c $(FW_DIR)/elf1_vpu_kernels.S $(FW_DIR)/w15_silicon_common.h $(FW_DIR)/w15_silicon.ld | $(BUILD)
	$(CC) $(CFLAGS_BASE) $(LDFLAGS) -T $(FW_DIR)/w15_silicon.ld \
		$(FW_DIR)/w15_start.S $(FW_DIR)/elf1_smoke_vpu_zbc.c $(FW_DIR)/elf1_vpu_kernels.S \
		-lgcc -o $@

elf2: $(ELF2)
$(ELF2): $(FW_DIR)/w15_start.S $(FW_DIR)/elf2_chimera_5isa_hook.c $(FW_DIR)/elf2_chimera_tramp.S $(FW_DIR)/w15_silicon_common.h $(FW_DIR)/w15_silicon.ld | $(BUILD)
	$(CC) $(CFLAGS_BASE) $(LDFLAGS) -T $(FW_DIR)/w15_silicon.ld \
		$(FW_DIR)/w15_start.S $(FW_DIR)/elf2_chimera_5isa_hook.c $(FW_DIR)/elf2_chimera_tramp.S \
		-lgcc -o $@

$(BUILD)/v58_hyperpio_assets.h: $(GEN_PIO_PY) | $(BUILD)
	$(PYTHON) $(GEN_PIO_PY) \
		--pioasm-dir $(PIOASM_DIR) \
		--progs-dir $(PIO_PROGS) \
		--ebpf-cp32 $(PACK_INC_DIR)/ebpf_v32.cp32 \
		--out $@

elf3: $(ELF3)
$(ELF3): $(BUILD)/v58_hyperpio_assets.h $(FW_DIR)/elf3_hyperpio_start.S $(FW_DIR)/elf3_hyperpio_closedloop.c $(FW_DIR)/w15_silicon_common.h $(FW_DIR)/w15_silicon.ld | $(BUILD)
	$(CC) $(CFLAGS_BASE) -I$(BUILD) $(LDFLAGS) -T $(FW_DIR)/w15_silicon.ld \
		$(FW_DIR)/elf3_hyperpio_start.S $(FW_DIR)/elf3_hyperpio_closedloop.c \
		-lgcc -o $@

$(BUILD)/v58_rt_packs.h: | $(BUILD)
	$(PYTHON) -c 'from pathlib import Path; \
e=Path("$(PACK_INC_DIR)/ebpf_v32.cp32").read_bytes(); \
w=Path("$(PACK_INC_DIR)/wasm2_v32.cp32").read_bytes(); \
out=["#ifndef V58_RT_PACKS_H_","#define V58_RT_PACKS_H_","#include <stdint.h>"]; \
out.append(f"static const uint8_t __attribute__((aligned(8))) kV58RtEbpfPack[{len(e)}] = {{" + ",".join(f"0x{b:02X}" for b in e) + "};"); \
out.append(f"static const uint8_t __attribute__((aligned(8))) kV58RtWasmPack[{len(w)}] = {{" + ",".join(f"0x{b:02X}" for b in w) + "};"); \
out.append("#endif"); \
Path("$@").write_text("\n".join(out)+"\n")'

$(BUILD)/linux_rt_s.elf: $(FW_DIR)/elf4_linux_rt_s.S $(FW_DIR)/elf4_linux_rt_s.c $(FW_DIR)/elf4_linux_rt_s.ld | $(BUILD)
	$(CC) $(CFLAGS_BASE) $(LDFLAGS) -T $(FW_DIR)/elf4_linux_rt_s.ld \
		$(FW_DIR)/elf4_linux_rt_s.S $(FW_DIR)/elf4_linux_rt_s.c -o $@

$(BUILD)/linux_rt_s_blob.h: $(BUILD)/linux_rt_s.elf | $(BUILD)
	$(OBJCOPY) -O binary $(BUILD)/linux_rt_s.elf $(BUILD)/linux_rt_s.bin
	$(PYTHON) -c 'from pathlib import Path; b=Path("$(BUILD)/linux_rt_s.bin").read_bytes(); b+=b"\x00"*((8-(len(b)%8))%8); rows=["    "+",".join(f"0x{x:02X}" for x in b[i:i+16])+"," for i in range(0,len(b),16)]; out=["#ifndef LINUX_RT_S_BLOB_H_","#define LINUX_RT_S_BLOB_H_","#include <stdint.h>",f"#define LINUX_RT_S_BIN_LEN {len(b)}U",f"static const uint8_t __attribute__((aligned(8))) kLinuxRtSBin[{len(b)}] = {{"]+rows+["};","#endif"]; Path("$@").write_text("\n".join(out)+"\n")'

elf4: $(ELF4)
$(ELF4): $(BUILD)/v58_rt_packs.h $(BUILD)/linux_rt_s_blob.h $(FW_DIR)/elf4_opensbi_m.S $(FW_DIR)/elf4_opensbi_m.c $(FW_DIR)/w15_silicon_common.h $(FW_DIR)/w15_silicon.ld | $(BUILD)
	$(CC) $(CFLAGS_BASE) -I$(BUILD) $(LDFLAGS) -T $(FW_DIR)/w15_silicon.ld \
		$(FW_DIR)/elf4_opensbi_m.S $(FW_DIR)/elf4_opensbi_m.c -o $@

check_fp64:
	@for e in $(ELF1) $(ELF2) $(ELF3) $(ELF4) $(BUILD)/linux_rt_s.elf; do \
	  if [ -f "$$e" ]; then \
	    cnt=$$($(OBJDUMP) -d "$$e" | grep -E '\t(fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fcvt\..*\.d|fcvt\.d\.|fmv\.x\.d|fmv\.d\.x|feq\.d|flt\.d|fle\.d|fsgnj.*\.d|fmin\.d|fmax\.d|fclass\.d)\b' | wc -l | tr -d ' '); \
	    echo "[FP64_AUDIT] $$(basename $$e): FP64_INSNS=$$cnt"; \
	    if [ "$$cnt" != "0" ]; then echo "ERROR: FP64 detected in $$e!"; exit 1; fi; \
	  fi; \
	done

jtag_elfs: all | $(JTAG_ELF_DIR)
	$(PYTHON) $(GEN_JTAG_PY) $(ELF1) --name smoke_vpu_zbc       -o $(JTAG_ELF_DIR)/smoke_vpu_zbc.jtag.tcl
	$(PYTHON) $(GEN_JTAG_PY) $(ELF2) --name chimera_5isa_hook   -o $(JTAG_ELF_DIR)/chimera_5isa_hook.jtag.tcl
	$(PYTHON) $(GEN_JTAG_PY) $(ELF3) --name hyperpio_closedloop -o $(JTAG_ELF_DIR)/hyperpio_closedloop.jtag.tcl
	$(PYTHON) $(GEN_JTAG_PY) $(ELF4) --name linux_rt_silicon    -o $(JTAG_ELF_DIR)/linux_rt_silicon.jtag.tcl

clean:
	rm -rf $(BUILD) $(JTAG_ELF_DIR)
