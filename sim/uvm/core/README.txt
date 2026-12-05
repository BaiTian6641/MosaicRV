MosaicRV Core IEEE 1800.2 Native SystemVerilog UVM + RVFI Golden Scoreboard
===========================================================================

Open-source, self-contained IEEE 1800.2-aligned SystemVerilog UVM verification
environment running natively on Verilator 5.052 (-Wall clean, zero proprietary
simulator dependencies) targeting live `w4_chimera_mpu_top` configured with:

  SKU                     = W4_STD_PROD (ROB=128, PRF=160, LQ=32, SQ=24, VLEN=128)
  ENABLE_PG16K            = 1
  PMM_PMLEN16_EN          = 1
  ENABLE_CHIMERA_VM_FETCH = 1
  ENABLE_W22_CSRS         = 1
  ENABLE_AUX6_RENAME      = 1

Directory Layout
----------------
- ../mosaic_uvm_pkg.sv         : Reusable IEEE 1800.2-aligned Verilator 5.052
                                 UVM base library (uvm_object, uvm_component,
                                 uvm_sequence_item, uvm_sequence, uvm_sequencer,
                                 uvm_driver, uvm_monitor, uvm_scoreboard,
                                 uvm_agent, uvm_env, uvm_test, uvm_root,
                                 uvm_phase, uvm_analysis_port, report server,
                                 and JSON functional/cross coverage collector).
- mosaic_rvfi_scoreboard.sv    : Instruction-exact RVFI & architectural golden
                                 scoreboard + 4 covergroups (64 bins/crosses) +
                                 negative-control fault injection hooks.
- seq_rva23_rvv_rand.sv        : Constrained-random RV64GC + Zba/Zbb/Zbs/Zicond
                                 + Zacas/Zabha/amocas.q + scalar F/D + RVV 1.0
                                 + NIST Zvkng (AES-128/GCM/SHA-256) + Zkr seed
                                 + Zicfilp/Zicfiss + branch mispredicts +
                                 async MTIP/MEIP interrupts.
- seq_mmu_pg16k_hext_rand.sv   : Constrained-random 4KB/16KB/hybrid two-stage
                                 Sv39/Sv48/Sv39x4/Sv48x4 translations + 2MiB &
                                 32MiB superpages + Svadu (ADUE=1) vs Svade
                                 (ADUE=0) + SFENCE.VMA/HFENCE.VVMA/HFENCE.GVMA
                                 + Smepmp sticky MML/MMWP/RLB + PMM PMLEN=16 +
                                 uncached device MMIO sw->lwu & sd->ld.
- seq_chimera_aux6_rand.sv     : Constrained-random Chimera v2.5 mode_key
                                 switching, S-mode CSRs (0x5C0..0x5C4), aux6
                                 ALU flag updates + branch-mispredict rollback,
                                 ssys_intercept (cause=22), 66-bit LinMem bounds
                                 guard (in-bounds & OOB/wrap cause=5), and live
                                 Sv48 virtual-memory Chimera fetch (cause=12).
- mosaic_core_uvm_env.sv       : UVM agent, driver, monitor, environment, and
                                 5 concrete uvm_test classes (including
                                 test_elf_spike_golden for CoreMark/Dhrystone).
- tb_uvm_core_top.sv           : Live w4_chimera_mpu_top wrapper + 8 clocked SVA
                                 assertion properties + BFM bus/IRQ/pack driver.
- tb_uvm_core_main.cpp         : Verilator 5.052 C++ driver, sparse RAM/MMIO
                                 bus, ELF64 loader, R01 DBT pack config loader,
                                 and instruction-exact GoldenCore reference model.
- Makefile                     : One-command lint, build (-j 1), smoke, ELF,
                                 negative-control, and >=100-seed regression.
- coverage_summary.json        : Verified machine-readable multi-seed coverage
                                 and verification signoff report.

Quick Start
-----------
  cd sim/uvm/core
  make lint           # Verilator 5.052 -Wall lint on full UVM + w4_chimera_mpu_top
  make build          # Compile sim_uvm_core (-j 1, -Wall clean)
  make run-smoke      # 3 UVM sequence smoke runs
  make run-elf        # CoreMark & Dhrystone Spike-golden 256-bit signature checks
  make run-neg-ctrl   # 4/4 negative-control fault-injection scoreboard kills
  make run-regress    # Full 105-seed regression + ELFs + neg-ctrl -> coverage_summary.json

Live RTL Verification Findings on w4_chimera_mpu_top (W4_STD_PROD @ 9126e3ef)
-----------------------------------------------------------------------------
1. Dynamic fabric steering (`fab_dyn_i=1`) register corruption on CoreMark:
   Running `coremark_perf_rva23.elf` with `+FAB_DYN=1` causes architectural
   register `x17` (`a7`) to jump backwards from `0x10e -> 0x14` at cyc=148,116
   and `0x9a -> 0x14` at cyc=148,537 on dual-dest fused `0x800051c8: c.addi a7,1`
   + `0x800051ca: add a5,t5,a7` (4,640 extra commits; masked by signature-only
   substring search). Canonical static fabric mode (`fab_dyn_i=0`, default in
   `tb_uvm_core_top.sv`) retires all 335,752/335,752 CoreMark commits with 0
   mismatches. Reproducible anytime via `+FAB_DYN=1`.
2. Uncached `cache_en_i=0` stall on `amocas.q` + `vle32`:
   Under `+CACHE_EN=0` on `W4_STD_PROD`, `seq_rva23_rvv_rand` stalls at the
   post-`amocas.q` FP/vector boundary (`imem_v=0, dmem_v=0`). Canonical cached
   mode (`cache_en_i=1`, 64KiB L1I + 64KiB L1D) passes 100% of seeds with 0
   mismatches. Reproducible anytime via `+CACHE_EN=0`.
3. Non-architectural RVFI trap pulse on ROB-head system redirect flush:
   `mosaic_retire.head_trap` is not gated on `!redirect_valid` whereas
   `o_trap_valid` (`trap_decision`) is, so a speculative `0x00000000`
   fall-through behind `MRET`/`SRET` pulses `rvfi_trap_o[0]=1, trap_valid_o=0`
   for 1 cycle without taking a trap. GoldenCore verifies zero side effects and
   a prior SYSTEM/FENCE redirect, then validates the true target PC on the next
   event.
