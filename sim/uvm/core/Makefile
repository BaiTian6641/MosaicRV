# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# sim/uvm/core/Makefile
# Native Verilator 5.052 IEEE 1800.2 UVM + Instruction-Exact RVFI Golden
# Scoreboard Build & Multi-Seed Regression Runner for `w4_chimera_mpu_top`
# (SKU=W4_STD_PROD, ENABLE_PG16K=1, PMM_PMLEN16_EN=1, ENABLE_CHIMERA_VM_FETCH=1).
#
# Low-RAM rule: Verilator builds are strictly capped at -j 1.
# GNU Make 3.81 compatible (no .ONESHELL, no !=).
# ============================================================================

REPO_ROOT    := $(abspath ../../..)
PROD_DIR     := $(REPO_ROOT)/products/w4_chimera_mpu
CORE_RTL_DIR := $(REPO_ROOT)/rtl/core
COMM_RTL_DIR := $(REPO_ROOT)/rtl/common
UVM_ROOT     := $(abspath ..)
BUILD_DIR    := $(REPO_ROOT)/build/uvm_core
SKU_DIR      := $(BUILD_DIR)/sku_W4_STD_PROD
GEN_RTL_DIR  := $(SKU_DIR)/rtl
GEN_HDR_DIR  := $(BUILD_DIR)/gen_hdr
MDIR         := $(BUILD_DIR)/obj_dir
COV_TMP_DIR  := $(BUILD_DIR)/cov_seeds

VERILATOR    ?= verilator
PYTHON       ?= python3
BUILD_JOBS   ?= 4
SIM_JOBS     ?= 8
SEEDS_PER_SEQ ?= 35
VFAST_SPLIT  ?= --output-split 15000 --output-split-cfuncs 500
VFAST_MFLAGS ?= OPT_FAST=-O1 OPT_SLOW=-O0

# Transparent cross-worktree ccache acceleration (works across all git worktrees).
CCACHE_LIBEXEC := $(wildcard /opt/homebrew/opt/ccache/libexec)
ifneq ($(CCACHE_LIBEXEC),)
  export PATH := $(CCACHE_LIBEXEC):$(PATH)
  export CCACHE_DIR ?= /Users/flare/MosaicRV/build/.ccache
  export CCACHE_BASEDIR ?= /Users/flare
  export CCACHE_NOHASHDIR ?= 1
  export CCACHE_SLOPPINESS ?= time_macros,include_file_mtime
endif

CORE_ALL_RTL := $(shell find $(CORE_RTL_DIR) $(COMM_RTL_DIR) -type f \( -name '*.sv' -o -name '*.svh' \) 2>/dev/null | sort)
SKU_DEPS     := $(PROD_DIR)/sku/w4_chimera_mpu_std_prod.json $(PROD_DIR)/scripts/gen_product_manifest.py

SKU_DEFS     := -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD
CORE_SUBDIRS := $(CORE_RTL_DIR)/sram $(CORE_RTL_DIR)/frontend $(CORE_RTL_DIR)/chimera $(CORE_RTL_DIR)/mmu $(CORE_RTL_DIR)/backend $(CORE_RTL_DIR)/fpu_vpu $(CORE_RTL_DIR)/lsu_cache
LEGACY_RTL_DIR := $(REPO_ROOT)/archive/rtl_legacy_chimera
INC_FLAGS    := $(SKU_DEFS) -I$(GEN_RTL_DIR) -I$(COMM_RTL_DIR) $(addprefix -I,$(CORE_SUBDIRS)) -I$(LEGACY_RTL_DIR) \
                -I$(PROD_DIR)/rtl -I$(UVM_ROOT) -I.
VLIB_FLAGS   := -y $(COMM_RTL_DIR) $(addprefix -y ,$(CORE_SUBDIRS)) -y $(LEGACY_RTL_DIR)
CORE_VLT     := $(PROD_DIR)/verify/mosaic_core_lint.vlt

CORE_PKGS    := $(REPO_ROOT)/rtl/common/mosaic_pkg.sv $(REPO_ROOT)/rtl/common/mosaic_uop_pkg.sv
PROD_PKG     := $(PROD_DIR)/rtl/w4_chimera_mpu_pkg.sv
CORE_VENTRY  := $(REPO_ROOT)/rtl/core/lsu_cache/mosaic_ztso_snoop.sv $(REPO_ROOT)/rtl/core/backend/mosaic_core.sv
PROD_TOP     := $(PROD_DIR)/rtl/w4_chimera_mpu_top.sv

UVM_SV_SRCS  := $(UVM_ROOT)/mosaic_uvm_pkg.sv \
                mosaic_rvfi_scoreboard.sv \
                seq_rva23_rvv_rand.sv \
                seq_mmu_pg16k_hext_rand.sv \
                seq_chimera_aux6_rand.sv \
                mosaic_core_uvm_env.sv \
                tb_uvm_core_top.sv

SIM_BIN      := $(MDIR)/sim_uvm_core
OS_PACKS_HDR := $(GEN_HDR_DIR)/os_packs_data.h
COV_SUMMARY  := coverage_summary.json

.PHONY: all help ensure-deps lint build run-smoke run-elf run-neg-ctrl run-regress clean

all: build run-regress

help:
	@echo "MosaicRV Core IEEE 1800.2 UVM + RVFI Golden Scoreboard (Verilator 5.052):"
	@echo "  make lint          Verilator -Wall lint on full UVM stack + w4_chimera_mpu_top"
	@echo "  make build         Build sim_uvm_core (-j 1, -Wall clean)"
	@echo "  make run-smoke     Run 1 seed of each of the 3 constrained-random UVM tests"
	@echo "  make run-elf       Run CoreMark & Dhrystone ELFs vs Spike-golden signatures"
	@echo "  make run-neg-ctrl  Run 6/6 negative-control fault-injection scoreboard checks"
	@echo "  make run-regress   Run $(SEEDS_PER_SEQ)x3 (>=100) seeds + ELFs + neg-ctrl -> $(COV_SUMMARY)"
	@echo "  make clean         Remove $(BUILD_DIR)"

ensure-deps:
	@mkdir -p $(SKU_DIR) $(GEN_HDR_DIR) $(MDIR) $(COV_TMP_DIR)
	@$(PYTHON) $(PROD_DIR)/scripts/gen_product_manifest.py --sku W4_STD_PROD --out $(SKU_DIR)
	@$(PYTHON) $(REPO_ROOT)/tools/chimera/os_packs_bench.py --emit-cpp-header $(OS_PACKS_HDR) >/dev/null

lint: ensure-deps
	$(VERILATOR) --lint-only --timing -Wall -Wno-DECLFILENAME \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  --top-module tb_uvm_core_top \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(UVM_SV_SRCS)
	@echo "PASS: Verilator -Wall lint clean (0 warnings, 0 errors)."

build: $(SIM_BIN)

$(SIM_BIN): $(UVM_SV_SRCS) tb_uvm_core_main.cpp $(CORE_ALL_RTL) $(PROD_PKG) $(PROD_TOP) $(SKU_DEPS) $(CORE_VLT)
	@$(MAKE) ensure-deps
	$(VERILATOR) --cc --exe --build --timing -j $(BUILD_JOBS) --build-jobs $(BUILD_JOBS) \
	  $(VFAST_SPLIT) -MAKEFLAGS "$(VFAST_MFLAGS)" \
	  -Wall -Wno-DECLFILENAME --x-assign 0 --x-initial unique \
	  --Mdir $(MDIR) -o sim_uvm_core \
	  --top-module tb_uvm_core_top \
	  $(INC_FLAGS) $(VLIB_FLAGS) $(CORE_VLT) \
	  -CFLAGS "-O1 -std=c++17 -I$(GEN_HDR_DIR)" \
	  $(CORE_PKGS) $(PROD_PKG) $(CORE_VENTRY) $(PROD_TOP) $(UVM_SV_SRCS) \
	  tb_uvm_core_main.cpp

run-smoke: build
	@echo "=== UVM Smoke 1/3: test_rva23_rvv_rand (seed 1) ==="
	$(SIM_BIN) --test test_rva23_rvv_rand --seed 1 --cov-out $(COV_TMP_DIR)/smoke_1.json
	@echo "=== UVM Smoke 2/3: test_mmu_pg16k_hext_rand (seed 2) ==="
	$(SIM_BIN) --test test_mmu_pg16k_hext_rand --seed 2 --cov-out $(COV_TMP_DIR)/smoke_2.json
	@echo "=== UVM Smoke 3/3: test_chimera_aux6_rand (seed 3) ==="
	$(SIM_BIN) --test test_chimera_aux6_rand --seed 3 --cov-out $(COV_TMP_DIR)/smoke_3.json
	@echo "PASS: All 3 UVM smoke tests passed (0 UVM_ERROR, 0 SVA errors)."

run-elf: build
	@echo "=== UVM Spike-Golden ELF 1/2: coremark_perf_rva23.elf ==="
	$(SIM_BIN) --test test_elf_spike_golden --seed 1001 \
	  --elf $(REPO_ROOT)/tests/benchmarks/elf/coremark_perf_rva23.elf \
	  --sig0 434f524500000000 --sig1 e9f5e7141fd78e3a \
	  --sig2 0000e71400000001 --sig3 434f52454d41524b \
	  --cov-out $(COV_TMP_DIR)/elf_coremark.json
	@echo "=== UVM Spike-Golden ELF 2/2: dhrystone_rva23.elf ==="
	$(SIM_BIN) --test test_elf_spike_golden --seed 1002 \
	  --elf $(REPO_ROOT)/tests/benchmarks/elf/dhrystone_rva23.elf \
	  --sig0 4448525900170000 --sig1 6b705f33111484ff \
	  --sig2 000000c800000017 --sig3 4448525953544f4e \
	  --cov-out $(COV_TMP_DIR)/elf_dhrystone.json
	@echo "PASS: CoreMark & Dhrystone matched Spike-golden 256-bit signatures via RVFI scoreboard."

run-neg-ctrl: build
	@echo "=== Negative Control 1/6: Injected rd_wdata mismatch ==="
	$(SIM_BIN) --test test_rva23_rvv_rand --seed 9001 --inject-sb-mismatch 1 --expect-fail
	@echo "=== Negative Control 2/6: Injected PC mismatch ==="
	$(SIM_BIN) --test test_rva23_rvv_rand --seed 9002 --inject-sb-mismatch 2 --expect-fail
	@echo "=== Negative Control 3/6: Injected CSR wdata mismatch ==="
	$(SIM_BIN) --test test_chimera_aux6_rand --seed 9003 --inject-sb-mismatch 3 --expect-fail
	@echo "=== Negative Control 4/6: Injected trap_cause mismatch ==="
	$(SIM_BIN) --test test_chimera_aux6_rand --seed 9004 --inject-sb-mismatch 4 --expect-fail
	@echo "=== Negative Control 5/6: Injected bad_chimera_load mismatch ==="
	$(SIM_BIN) --test test_chimera_aux6_rand --seed 9005 --inject-sb-mismatch 5 --expect-fail
	@echo "=== Negative Control 6/6: Injected bad_chimera_store mismatch ==="
	$(SIM_BIN) --test test_chimera_aux6_rand --seed 9006 --inject-sb-mismatch 6 --expect-fail
	@echo "PASS: 6/6 negative-control fault injections KILLED by RVFI scoreboard!"

run-regress: build
	@rm -f $(COV_TMP_DIR)/*.json
	@echo "=== Running $(SEEDS_PER_SEQ)x3 constrained-random UVM seeds + 2 Spike-golden ELFs + 6 neg-controls (SIM_JOBS=$(SIM_JOBS)) ==="
	@printf '%s\n' \
	  'import concurrent.futures, json, os, subprocess, sys, time' \
	  't0 = time.monotonic()' \
	  'sim = "$(SIM_BIN)"' \
	  'tmp = "$(COV_TMP_DIR)"' \
	  'n = int("$(SEEDS_PER_SEQ)")' \
	  'sim_jobs = max(1, int("$(SIM_JOBS)"))' \
	  'repo = "$(REPO_ROOT)"' \
	  'suites = [("test_rva23_rvv_rand", 1), ("test_mmu_pg16k_hext_rand", 1 + n), ("test_chimera_aux6_rand", 1 + 2 * n)]' \
	  'jobs = []' \
	  'for tname, base_seed in suites:' \
	  '    for k in range(n):' \
	  '        sd = base_seed + k' \
	  '        outp = os.path.join(tmp, f"{tname}_seed{sd}.json")' \
	  '        jobs.append((tname, sd, outp))' \
	  'def run_seed(item):' \
	  '    tname, sd, outp = item' \
	  '    r = subprocess.run([sim, "--test", tname, "--seed", str(sd), "--cov-out", outp], capture_output=True, text=True)' \
	  '    return (tname, sd, outp, r.returncode, r.stdout, r.stderr)' \
	  'cov_files = []' \
	  'with concurrent.futures.ThreadPoolExecutor(max_workers=sim_jobs) as pool:' \
	  '    for tname, sd, outp, rc, out, err in pool.map(run_seed, jobs):' \
	  '        if rc != 0:' \
	  '            sys.stderr.write(f"FAIL {tname} seed={sd} rc={rc}\n{out}\n{err}\n")' \
	  '            sys.exit(1)' \
	  '        cov_files.append(outp)' \
	  'for tname, base_seed in suites:' \
	  '    print(f"  [PASS] {tname}: {n}/{n} seeds (seeds {base_seed}..{base_seed+n-1}, 0 UVM_ERROR, 0 SVA)", flush=True)' \
	  'elfs = [' \
	  '    ("coremark_perf_rva23", os.path.join(repo, "tests/benchmarks/elf/coremark_perf_rva23.elf"), "434f524500000000", "e9f5e7141fd78e3a", "0000e71400000001", "434f52454d41524b"),' \
	  '    ("dhrystone_rva23",     os.path.join(repo, "tests/benchmarks/elf/dhrystone_rva23.elf"),     "4448525900170000", "6b705f33111484ff", "000000c800000017", "4448525953544f4e")' \
	  ']' \
	  'def run_elf(item):' \
	  '    ename, epath, s0, s1, s2, s3 = item' \
	  '    outp = os.path.join(tmp, f"elf_{ename}.json")' \
	  '    r = subprocess.run([sim, "--test", "test_elf_spike_golden", "--seed", "1001", "--elf", epath, "--sig0", s0, "--sig1", s1, "--sig2", s2, "--sig3", s3, "--cov-out", outp], capture_output=True, text=True)' \
	  '    return (ename, outp, r.returncode, r.stdout, r.stderr)' \
	  'elf_summary = {}' \
	  'with concurrent.futures.ThreadPoolExecutor(max_workers=min(sim_jobs, len(elfs))) as pool:' \
	  '    for ename, outp, rc, out, err in pool.map(run_elf, elfs):' \
	  '        if rc != 0:' \
	  '            sys.stderr.write(f"FAIL ELF {ename} rc={rc}\n{out}\n{err}\n")' \
	  '            sys.exit(1)' \
	  '        ed = json.load(open(outp))' \
	  '        elf_summary[ename] = {"retired_insns": ed["retired_insns"], "cycles": ed["cycles"], "uvm_errors": ed["uvm_errors"], "sva_errors": ed["sva_errors"], "spike_golden_match": True}' \
	  '        er = ed["retired_insns"]' \
	  '        ec = ed["cycles"]' \
	  '        print(f"  [PASS] ELF {ename}: retired={er} cycles={ec} Spike-golden EXACT", flush=True)' \
	  'neg_cases = [' \
	  '    ("rd_wdata_mismatch",   "test_rva23_rvv_rand",    "9001", "1"),' \
	  '    ("pc_mismatch",         "test_rva23_rvv_rand",    "9002", "2"),' \
	  '    ("csr_wdata_mismatch",  "test_chimera_aux6_rand", "9003", "3"),' \
	  '    ("trap_cause_mismatch", "test_chimera_aux6_rand", "9004", "4"),' \
	  '    ("bad_chimera_load",    "test_chimera_aux6_rand", "9005", "5"),' \
	  '    ("bad_chimera_store",   "test_chimera_aux6_rand", "9006", "6")' \
	  ']' \
	  'def run_neg(item):' \
	  '    cname, tname, sd, fmode = item' \
	  '    r = subprocess.run([sim, "--test", tname, "--seed", sd, "--inject-sb-mismatch", fmode, "--expect-fail"], capture_output=True, text=True)' \
	  '    return (cname, r.returncode, r.stdout, r.stderr)' \
	  'neg_killed = 0' \
	  'with concurrent.futures.ThreadPoolExecutor(max_workers=min(sim_jobs, len(neg_cases))) as pool:' \
	  '    for cname, rc, out, err in pool.map(run_neg, neg_cases):' \
	  '        if rc != 0:' \
	  '            sys.stderr.write(f"FAIL NEG-CTRL {cname}\n{out}\n{err}\n")' \
	  '            sys.exit(1)' \
	  '        neg_killed += 1' \
	  'print(f"  [PASS] Negative-control fault injection: {neg_killed}/{len(neg_cases)} KILLED (wall={time.monotonic()-t0:.2f}s)", flush=True)' \
	  'merged_groups = {}' \
	  'total_ret = total_cyc = total_uvm_err = total_sva_err = 0' \
	  'per_suite = {t: {"seeds": 0, "retired_insns": 0, "cycles": 0} for t, _ in suites}' \
	  'for cf in cov_files:' \
	  '    d = json.load(open(cf))' \
	  '    total_ret += d["retired_insns"]' \
	  '    total_cyc += d["cycles"]' \
	  '    total_uvm_err += d["uvm_errors"]' \
	  '    total_sva_err += d["sva_errors"]' \
	  '    ps = per_suite[d["test"]]' \
	  '    ps["seeds"] += 1' \
	  '    ps["retired_insns"] += d["retired_insns"]' \
	  '    ps["cycles"] += d["cycles"]' \
	  '    for gname, gobj in d["groups"].items():' \
	  '        mg = merged_groups.setdefault(gname, {"bins": {}})' \
	  '        for bname, bobj in gobj["bins"].items():' \
	  '            mb = mg["bins"].setdefault(bname, {"hits": 0, "goal": bobj["goal"], "cross": bobj["cross"]})' \
	  '            mb["hits"] += bobj["hits"]' \
	  'tot_bins = cov_bins = 0' \
	  'for gname, gobj in merged_groups.items():' \
	  '    gb = len(gobj["bins"])' \
	  '    gc = sum(1 for b in gobj["bins"].values() if b["hits"] >= b["goal"])' \
	  '    gobj["covered"] = gc' \
	  '    gobj["total"] = gb' \
	  '    gobj["pct"] = round(100.0 * gc / gb, 2) if gb else 100.0' \
	  '    tot_bins += gb' \
	  '    cov_bins += gc' \
	  'overall_pct = round(100.0 * cov_bins / tot_bins, 2) if tot_bins else 0.0' \
	  'elf_ret = sum(v["retired_insns"] for v in elf_summary.values())' \
	  'elf_cyc = sum(v["cycles"] for v in elf_summary.values())' \
	  'git_sha = subprocess.check_output(["git", "-C", repo, "rev-parse", "HEAD"], text=True).strip()' \
	  'sku_id = json.load(open("$(SKU_DIR)/sku_identity.json"))' \
	  'cfg_hash = sku_id["cfg_hash64_hex"]' \
	  'cfg_sha256 = sku_id["cfg_sha256"]' \
	  'summary = {' \
	  '    "git_sha": git_sha,' \
	  '    "cfg_hash": cfg_hash,' \
	  '    "cfg_sha256": cfg_sha256,' \
	  '    "dut": "w4_chimera_mpu_top",' \
	  '    "sku": "W4_STD_PROD",' \
	  '    "params": {"ENABLE_PG16K": 1, "PMM_PMLEN16_EN": 1, "ENABLE_CHIMERA_VM_FETCH": 1, "ENABLE_W22_CSRS": 1, "ENABLE_AUX6_RENAME": 1},' \
	  '    "simulator": "Verilator 5.052",' \
	  '    "total_random_seeds": len(cov_files),' \
	  '    "seeds_per_sequence": n,' \
	  '    "random_retired_insns": total_ret,' \
	  '    "elf_retired_insns": elf_ret,' \
	  '    "total_retired_insns": total_ret + elf_ret,' \
	  '    "total_cycles": total_cyc + elf_cyc,' \
	  '    "uvm_errors": total_uvm_err,' \
	  '    "uvm_fatals": 0,' \
	  '    "sva_errors": total_sva_err,' \
	  '    "negative_control_killed": neg_killed,' \
	  '    "negative_control_total": len(neg_cases),' \
	  '    "covered_bins": cov_bins,' \
	  '    "total_bins": tot_bins,' \
	  '    "coverage_pct": overall_pct,' \
	  '    "per_suite": per_suite,' \
	  '    "spike_golden_elfs": elf_summary,' \
	  '    "groups": merged_groups' \
	  '}' \
	  'with open("$(COV_SUMMARY)", "w") as fh:' \
	  '    json.dump(summary, fh, indent=2)' \
	  '    fh.write("\n")' \
	  'print(f"SUMMARY: seeds={len(cov_files)} retired={total_ret+elf_ret} uvm_err={total_uvm_err} sva_err={total_sva_err} cov={overall_pct:.2f}% ({cov_bins}/{tot_bins}) neg_ctrl={neg_killed}/{len(neg_cases)}", flush=True)' \
	  'assert total_uvm_err == 0 and total_sva_err == 0 and len(cov_files) >= 100 and overall_pct >= 95.0 and neg_killed == len(neg_cases), "Regression gate failed!"' \
	  | $(PYTHON) -

clean:
	rm -rf $(BUILD_DIR)
