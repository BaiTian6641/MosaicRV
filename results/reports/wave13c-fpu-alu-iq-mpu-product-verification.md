# Wave 13C Unified Datapath/IQ Silicon Closure & First Formal Product (`W4-Chimera-MPU` / `MR-MPU-H`) — Independent Verification & Physical Re-Synthesis Report

> **Scope & Honesty Boundary (`docs/validation-plan.md` §10.3):** All RTL static, SBY formal, negative-control mutant, unit, live product E2E, and benchmark verification below ran on final merged `master` (`b8bd0a54`, `ZERO QEMU`, Spike-golden functional & `timed_instret` verification). All physical area, FF, Fmax, and power measurements come from real gate-level synthesis (`yosys 0.69+post` + native `yosys-slang`, `alumacc`, `abc &nf; buffer -N 16; upsize; dnsize`) and real **OpenROAD** (`openroad/orfs:latest`) `repair_design` + STA + Liberty power on **`Nangate45`** (45nm academic PDK, `NAND2_X1 = 0.798 µm²`, power @ `500 MHz` / `1.1V`) and **`Sky130HD`** (130nm open foundry PDK, `sky130_fd_sc_hd__nand2_1 = 3.7536 µm²`, power @ `100 MHz` / `1.8V`), matching the exact Wave 12E/13A/13B methodology ([`wave12e-physical-synth-pnr.md`](wave12e-physical-synth-pnr.md), [`wave13a-silicon-cleanup-verification.md`](wave13a-silicon-cleanup-verification.md), [`wave13b-lsu-cache-ztso-zacas-verification.md`](wave13b-lsu-cache-ztso-zacas-verification.md)). Foundry-node constraint/SRAM/ICG templates under `products/w4_chimera_mpu/nodes/{foundry_28nm_12nm,foundry_5nm_3nm}` are architectural integration templates; no commercial foundry signoff PDK or tapeout closure is claimed.

---

## 1. Executive Summary & Architectural Positioning

**Wave 13C** landed four parallel RTL/product tracks plus an independent pre-merge audit fix (`a091f7bb`..`b8bd0a54`, 5 commits above Wave 13B `8ecb8208`) with **zero `docs/` modifications**, **zero RTL regressions**, **`-72.9%` (`-1,821,691` cells) full zero-blackbox `W4-Chimera-MPU` RTLIL collapse**, **`6×`–`12×` Issue Queue Fmax acceleration**, and the **first formal MosaicRV standalone product drop (`products/w4_chimera_mpu/`)** with three formally verified bus fabrics (`AXI4`, `TileLink TL-UH`, `Wishbone B4`), live compiled RVA23/RVV 1.0 ELF execution over AXI4, and five process-node integration packs:

### Headline Measured Wins (Wave 13B `8ecb8208` → Wave 13C `b8bd0a54`)

1. **Wave 13C-1 (`fpu-uni`) — Unified Pipelined FMA `mosaic_fpu` + Full `Zfa`/`Zfh`/`Zfbfmin`:**
   - Replaced 10 disjoint combinational `$mul` arrays with a single shared `53×53` 3-stage `II=1` pipelined FMA datapath (`$mul`: **`10 → 1`**) plus an iterative Radix-4 `fdiv`/`fsqrt` engine and full IEEE-754 `FP16` (`Zfh`) / `BF16` (`Zfbfmin`) / `Zfa` support (`108/108` standalone `mosaic_fpu_zfh_bf16_tb` checks PASS).
   - **`mosaic_fpu` (`FAST_DIV_SQRT=1, PIPE_FMA=1`):** **`567.31 → 64.33 kGE` (`-88.7%`, `8.82×` smaller!)**, `all_ns` **`14.706 → 3.784 ns` (`68.0 → 264.3 MHz`, `3.89×` faster!)**, `r2r` `146.3 → 267.9 MHz`, power **`28.2 → 16.9 mW` (`-40.1%`)** `N45` | **`658.64 → 69.14 kGE` (`-89.5%`, `9.53×` smaller!)**, `all_ns` **`65.855 → 17.296 ns` (`15.2 → 57.8 MHz`, `3.81×` faster!)** `Sky130HD`.
   - **`mosaic_fp_unit` (`W4-MCU`):** **`565.95 → 67.34 kGE` (`-88.1%`, `-498.61 kGE`)**, `all_ns` **`14.788 → 3.856 ns` (`67.6 → 259.3 MHz`, `3.84×`)**, power **`27.5 → 16.9 mW` (`-38.5%`)** `N45` | **`649.46 → 72.17 kGE` (`-88.9%`, `-577.29 kGE`)**, `all_ns` **`64.194 → 16.296 ns` (`15.6 → 61.4 MHz`, `3.94×`)** `Sky130HD`.
   - **Bonus core-wide vector impact:** Because `mosaic_vec_fp` instantiates `8× mosaic_fpu` in `W4-Chimera-MPU` (`9×` total `mosaic_fpu` instances across the core), Wave 13C-1 automatically retires an additional **`-4,023.8 kGE` `N45` / `-4,716.0 kGE` `Sky130HD`** (`-853,120` RTLIL cells) inside `mosaic_vec_fp`!

2. **Wave 13C-2 (`alu-md`) — Shared-Datapath `mosaic_alu` (`Zbc`/`Zbkb`/`Zbkx`/Flags) & `64×16` Booth-CSA `mosaic_muldiv`:**
   - **`mosaic_alu` (`W4-MCU`, `ALU_HAS_ZBC=1`):** **`19.47 → 7.75 kGE` (`-60.2%`, `-11.72 kGE`/lane = `-93.8 kGE` across 8 lanes!)**, **`207.0 → 741.8 MHz` (`3.58×` faster!)**, power **`2.95 → 1.55 mW` (`-47.5%`)** `N45` | **`20.98 → 8.03 kGE` (`-61.7%`)**, **`52.4 → 162.8 MHz` (`3.11×`!)**, power **`-46.4%`** `Sky130HD`. Pure non-CLMUL lane (`ALU_HAS_ZBC=0`): **`6.83 kGE @ 815.0 MHz` `N45`** / **`6.89 kGE @ 188.0 MHz` `Sky130HD`**; full scalar crypto (`Zkn`/`Zks` `ALU_HAS_CRYPTO=1`): `15.32 kGE @ 730.5 MHz` `N45` / `16.52 kGE @ 153.6 MHz` `Sky130HD`.
   - **`mosaic_muldiv` (`W4-MCU`, `64×16` Radix-4 Booth-CSA):** **`32.53 → 17.50 kGE` (`-46.2%`)**, FFs **`867 → 494` (`-43.0%`)**, `$mul` **`1 → 0`**, **`490.4 → 614.6 MHz` (`+25.3%`)**, power **`-34.4%`** `N45` | **`39.21 → 18.71 kGE` (`-52.3%`)**, **`70.3 → 130.6 MHz` (`+85.8%`)**, power **`-40.1%`** `Sky130HD`.
   - **`mosaic_md_unit` (`W4-MCU`, 2× engines):** **`69.82 → 39.04 kGE` (`-44.1%`)**, FFs **`1,948 → 1,200` (`-38.4%`)**, `$mul` **`2 → 0`**, **`462.3 → 559.3 MHz`**, power **`-36.3%`** `N45` | **`77.24 → 41.62 kGE` (`-46.1%`)**, power **`-37.6%`** `Sky130HD`.

3. **Wave 13C-3 (`iq-pipe`) — Tag-Only Reset-Free `mosaic_iq`, `mosaic_cluster_bypass` Hygiene & O(1) `Zalasr` `sd.aqrl` Barrier:**
   - **`mosaic_iq` (`W1` / `W4-MCU` / `W10`):** Eliminated deep age-chain serial muxing and reset trees on payload storage:
     - `W1`: `112.54 → 108.48 kGE` (`-3.6%`), **`164.2 → 446.8 MHz` (`2.72×`!)**, power `-14.8%` `N45` | `116.02 → 113.64 kGE`, **`35.6 → 111.8 MHz` (`3.14×`!)**, power `-13.0%` `Sky130HD`.
     - `W4-MCU`: **`286.41 → 258.66 kGE` (`-9.7%`, `-55.5 kGE` for 2 clusters)**, **`57.5 → 360.9 MHz` (`6.28×` faster!)**, power **`-15.8%`** `N45` | `289.66 → 268.39 kGE` (`-7.3%`), **`11.8 → 75.7 MHz` (`6.42×` faster!)**, power `-10.5%` `Sky130HD`.
     - `W10`: **`642.24 → 560.72 kGE` (`-12.7%`, `-407.6 kGE` across 5 clusters!)**, **`27.6 → 291.7 MHz` (`10.57×` faster!)**, power **`-22.1%`** `N45` | `640.75 → 582.01 kGE` (`-9.2%`), **`5.9 → 70.1 MHz` (`11.88×` faster!)**, power `-14.0%` `Sky130HD`.
   - **`mosaic_cluster_bypass` (`W4-MCU`):** `3.11 → 2.96 kGE` (`-4.8%`, `1,191.9 MHz`) `N45` | `3.36 → 3.09 kGE` (`-8.0%`, `all_fmax 189.1 → 248.6 MHz`) `Sky130HD`.
   - **O(1) `rob_st_aq_cnt_q` barrier (`mosaic_core.sv`):** Retired the Wave 13B `O(CORE_ROB_N)` `rob_st_aq_q` scan — cutting `mosaic_core` top-level glue **`-15,424` RTLIL cells (`-3.5%`) on `W10`** and **`-1,786` cells on `W4-MCU`** while passing `core.zacas_zabha_zalasr_ztso` `6/6` on both `p3` and `W4-MCU` dual-mem!

4. **First Formal Product Drop (`products/w4_chimera_mpu/`) — `W4-Chimera-MPU` (`MR-MPU-H`) Production Package:**
   - Complete standalone deliverable (`51` files): canonical `w4_chimera_mpu_top.sv` (`VEC_ENABLE = 1` mandatory RVV 1.0 + live `mosaic_ztso_snoop` + dual-SKU `Standard` / `N1`), 3 formally verified bus wrappers (`AXI4`, `TileLink TL-UH`, `Wishbone B4`), 5 process-node integration packs (`Nangate45`, `Sky130HD`, `IHP SG13G2`, `foundry_28nm_12nm`, `foundry_5nm_3nm`), `DATASHEET.md`, and turnkey `Makefile` (`verify`).
   - **Independent Bus Bridge OpenROAD STA (`0` latches, `0` `$mod`/`$div`):** `axi4_bridge` **`3.05 kGE @ 1,607.7 MHz`** (`N45`) / **`3.32 kGE @ 253.5 MHz`** (`Sky130HD`); `tilelink_bridge` **`3.83 kGE @ 1,362.4 MHz`** / **`3.89 kGE @ 310.5 MHz`**; `wishbone_bridge` **`3.10 kGE @ 1,618.1 MHz`** / **`3.22 kGE @ 354.9 MHz`**.
   - **Formal + Live E2E + Real Compiled ELF Signoff:** `10/10` SBY product tasks PASS (all 3 bus bridges `bmc`/`prove`/`cover` + **`W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED**); live AXI4 (`1,412` cyc, `235` commits, `16` RVV elems, `13` locked AMOs, `1` live Ztso replay, `0` proto errs) & Wishbone (`1,485` cyc, `0` proto errs) E2E boots PASS; **plus 3 real compiled RV64 RVA23 / RVV 1.0 ELFs (`dhrystone_rva23.elf`, `coremark_perf_rva23.elf`, `fp_vec_bench_rv64gcv.elf`) booted directly through `w4_chimera_mpu_axi4_top` with `tohost == 1`, exact Spike-golden `.signature` and `timed_instret`, and `0` AXI4 protocol errors!**

5. **Cumulative Silicon & Zero-Regression Functional Signoff (`64/64` Spike-Golden PASS, `ZERO QEMU`):**
   - Instance-weighted Wave 13C savings on `W4-Chimera-MPU` (`MR-MCU-H`): **`-678.95 kGE` (`-49.5%`) `N45` / `-759.59 kGE` (`-51.3%`) `Sky130HD`** across scalar datapath+IQ (**`-2,861+ kGE` cumulative Waves 13A+13B+13C scalar**), and **`-4,702.79 kGE` (`-79.6%`) `N45` / `-5,475.59 kGE` (`-81.1%`) `Sky130HD`** including `8× mosaic_fpu` inside `mosaic_vec_fp`! Full zero-blackbox `W4-Chimera-MPU` RTLIL cells dropped **`2,498,715 → 677,024` (`-72.9%`)**; `MR-MCU-1` (`W1 VEC=0`) dropped **`530,047 → 210,791` (`-60.2%`)** with `0` `$div`/`$mod`; `W10` matched-BB dropped **`3,359,138 → 1,125,455` (`-66.5%`)**.
   - **`64/64` Spike-golden benchmark sweeps PASS** (`0` invariants, `0` `timed_instret` diffs): ALL CoreMark & Dhrystone runs (`RVA23` & `RV64GC`) across ALL tiers (`W2`, `W2` eff, `W4-MCU` `VEC=1` & `0`, `W4`, `W8`, `W10`) are **`+0.000%` cycle-for-cycle bit-exact** vs. Wave 13B! `fp_vec_bench_rv64gcv` **gained IPC** on wider multi-FP tiers (`W4 +0.34%` tier / `+0.54%` iso, `W8 +0.34%`, `W10 +0.03%` / `+0.11%`) via `II=1` pipelined FMA, with an intentional `-4.59%..-5.09%` cycle trade on single-FP `W2`/`W4-MCU` (`1c → 3c` FMA + Radix-4 div/sqrt) in exchange for **`-88.5%` area and `3.8×`–`3.9×` Fmax (net `~3.7×` higher real FLOPS/s!)**.

---

## 2. Landed Wave 13C Commits Audited (`a091f7bb`..`b8bd0a54`)

| Commit | Author Track | Owned Files Modified | Scope & Audit Notes |
| :--- | :--- | :--- | :--- |
| `a091f7bb` | `fpu-uni` | `rtl/core/mosaic_fpu.sv`, `rtl/core/mosaic_fp_unit.sv`, `rtl/core/mosaic_uop_pkg.sv`, `sim/tb/mosaic_fpu_zfh_bf16_tb.sv` | Single shared `53×53` 3-stage `II=1` pipelined FMA (`$mul 10→1`), Radix-4 `fdiv`/`fsqrt`, full `Zfa`/`Zfh`/`Zfbfmin` FP16/BF16 conversion & arithmetic, standalone `108/108` `mosaic_fpu_zfh_bf16_tb.sv`; zero overlap, `[RegisterHasNoReset]` clean |
| `3c3e7a4d` | `alu-md` | `rtl/core/mosaic_alu.sv`, `rtl/core/mosaic_muldiv.sv`, `rtl/core/mosaic_md_unit.sv` | Shared adder/shifter/logic datapath in `mosaic_alu` (`ALU_HAS_ZBC`, `ALU_HAS_CRYPTO`, `Zbc`/`Zbkb`/`Zbkx`, Chimera v2 carry/borrow/flag hooks); `64×16` Radix-4 Booth-CSA `mosaic_muldiv` (`$mul 1→0`, FFs `-43.0%`) & slimmed `mosaic_md_unit`; zero overlap |
| `b790f0ce` | `iq-pipe` | `rtl/core/mosaic_iq.sv`, `rtl/core/mosaic_cluster_bypass.sv`, `rtl/core/mosaic_core.sv` | Tag-only reset-free payload `mosaic_iq` with collapsed wakeup/age-select critical path (`6.3×`–`11.9×` Fmax), `mosaic_cluster_bypass` hygiene, O(1) `rob_st_aq_cnt_q` Zalasr store-aq barrier retiring `O(CORE_ROB_N)` scan in `mosaic_core.sv` |
| `199b7094` | `mpu-product` | `products/w4_chimera_mpu/**` (`51` files) | Complete standalone `W4-Chimera-MPU` (`MR-MPU-H`) formal product: `w4_chimera_mpu_top.sv` (`VEC_ENABLE=1`, live `mosaic_ztso_snoop`), `AXI4` / `TileLink TL-UH` / `Wishbone B4` bridges & tops, 3 SBY formal suites + AXI4 mutant, live AXI4 & Wishbone Verilator E2E TBs, `synth_bridges.py`, `5` node packs, `DATASHEET.md`, `Makefile` |
| `b8bd0a54` | `mpu-product` | `products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv` | **Pre-merge independent audit fix (`#278`):** Fixed multi-lane (`RET_N=4`) `Ztso` load retirement drain and modulo `ROB_N` alloc-pointer wrap in `w4_chimera_mpu_top.sv` (caught during read-only audit before merge; zero regressions across product formal & E2E) |

*Independent Audit Hygiene Verification: Zero file overlap across all 4 tracks; `docs/` untouched (`git diff --stat 8ecb8208 HEAD -- docs/` empty); zero third-party commercial processor names introduced; all `slang-tidy` reset/latch rules (`16/16` checks) clean.*

---

## 3. Static, Policy, Core SBY Formal, Product & Unit Verification Ledger

### 3.1 Static & Policy Gate (`7/7` PASS + `6/6` Multi-Tier `-Wall` PASS on `b8bd0a54`)

- `make PROFILE=p0..p3 lint`: **PASS (`4/4`)** (`115/115` RTL files + latch self-test PASS on all four profiles)
- `make PROFILE=p3 lint-slang`: **PASS** (`16/16` checks incl. `[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]`)
- `make check-docs`: **PASS** (`239` tasks, local links & `git_whitespace: PASS`)
- `make check-records`: **PASS** (`186` delivered packages, `271` registered cases, `8/8` record-ownership controls PASS)
- `git diff --stat 8ecb8208 HEAD -- docs/`: **empty** (`docs/` strictly untouched)
- Multi-tier Verilator `-Wall` lint on `mosaic_core` (`W2`, `W4-MCU` `VEC_ENABLE=1`, `W4-MCU` `VEC_ENABLE=0`, `W4`, `W8`, `W10`): **`6/6` PASS** (`0` warnings, `0` errors)

### 3.2 First Formal Product Verification (`make -C products/w4_chimera_mpu verify` + Real ELF AXI4 Boots)

| Verification Gate | Command / Target | Measured Telemetry & Result | Verdict |
| :--- | :--- | :--- | :---: |
| **Product Static Lint** | `make -C products/w4_chimera_mpu lint` | Verilator `-Wall` + `slang-tidy` (`16/16` checks) on core top, AXI4/TileLink/Wishbone wrappers & all 5 node packs (`0` warnings, `0` errors) | **PASS** |
| **AXI4 Bus SBY + Mutant** | `verify/axi4_bridge.sby` (`4` tasks) | `bmc` PASS, `prove` (k-ind) PASS, `cover` PASS, **`mutant_drop_valid` (`W4_AXI4_MUTANT_DROP_VALID_HOLD`, `expect fail`) KILLED (`rc=0`)** | **PASS** |
| **TileLink TL-UH SBY** | `verify/tilelink_bridge.sby` (`3` tasks) | `bmc` PASS, `prove` (k-ind) PASS, `cover` PASS | **PASS** |
| **Wishbone B4 SBY** | `verify/wishbone_bridge.sby` (`3` tasks) | `bmc` PASS, `prove` (k-ind) PASS, `cover` PASS | **PASS** |
| **Live AXI4 E2E Boot** | `make -C products/w4_chimera_mpu sim-axi4` | `cycles=1,412`, `commits=235`, `vec_ret=5` (`16` RVV elems), `axi_ar=251`, `axi_aw=25`, `axi_lock=13`, **`ztso_replays=1`**, **`proto_err=0`** | **PASS** |
| **Live Wishbone E2E Boot** | `make -C products/w4_chimera_mpu sim-wb` | `cycles=1,485`, `commits=235`, `vec_ret=5` (`16` RVV elems), `wb_txns=275`, `wb_lock=13`, **`ztso_replays=1`**, **`proto_err=0`** | **PASS** |
| **Product Bridge Synth** | `make -C products/w4_chimera_mpu synth-bridges` | Yosys `read_slang` across `Nangate45` & `Sky130HD` (`0` errors, `0` latches, `0` `$mod`/`$div`) + full OpenROAD STA in §5 | **PASS** |
| **Real ELF: `dhrystone_rva23.elf`** | `w4_chimera_mpu_axi4_top` live AXI4 TB | `tohost=1`, exact Spike `.signature` (`DHRYSTON`), exact **`timed_ins=109,820`**, `timed_cyc=45,870` (`2.3942` IPC), `axi_ar=2,553`, `axi_aw=1,424`, **`proto_err=0`** | **PASS** |
| **Real ELF: `coremark_perf_rva23.elf`** | `w4_chimera_mpu_axi4_top` live AXI4 TB | `tohost=1`, exact Spike `.signature` (`COREMARK`), exact **`timed_ins=307,435`**, `timed_cyc=122,623` (`2.5072` IPC, `8.1551` CM/MHz*), `axi_ar=3,376`, `axi_aw=464`, **`proto_err=0`** | **PASS** |
| **Real ELF: `fp_vec_bench_rv64gcv.elf`** | `w4_chimera_mpu_axi4_top` live AXI4 TB | `tohost=1`, exact Spike `.signature` (`FPVECOK1`), exact **`timed_ins=23,122`**, `timed_cyc=30,141` (`0.7671` IPC, `5` iters), `axi_ar=1,988`, `axi_aw=728`, **`proto_err=0`** | **PASS** |

*\*Note on live AXI4 ELF throughput: `w4_chimera_mpu_top` currently ties `unconv_spec_off_i=1` and refills 64B cache lines over serialized single-beat 64-bit AXI4 (`ARLEN=0`) transactions; even so, `coremark_perf_rva23.elf` achieves `8.1551 CM/MHz` (`2.5072` IPC) end-to-end through the production AXI4 master port with `0` protocol violations. See §6 for a minor Verilator `eval_initial` port-drive note and uncached-RVC `imem_rsp_len_o` follow-on.*

### 3.3 Core SBY Formal + `Zfh`/`Zfbfmin` TB + Unit Regressions (`0` Regressions)

- **Core SBY Formal (`5/5` Suites PASS, `rc=0`):** `formal/ztso_lq_snoop.sby` (`bmc`/`prove`/`cover` PASS + `MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY` KILLED), `formal/zacas_atomicity.sby` (`zabha_alu`/`bmc`/`prove` PASS + `MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP` KILLED), `formal/coherence_swmr.sby` PASS, `formal/owner_fsm.sby` PASS, `formal/tile_l0_security.sby` (`port1`, `port2`, `banked`, `banked4` `4/4` k-induction PASS).
- **Standalone `Zfh`/`Zfbfmin` FPU Testbench (`sim/tb/mosaic_fpu_zfh_bf16_tb.sv`):** **`108/108` checks PASS (`0` failures)** covering IEEE-754 half-precision (`FP16`) & `BF16` conversions, rounding modes, NaN-boxing, subnormals, and exception flags.
- **Core Unit Regressions (`--jobs 4 --build-jobs 4`, `0` Wave 13C regressions):**
  - **`p3` suite (`87/87` valid `p3` cases PASS):** all `fp.*` (`5/5`), `muldiv.*` (`3/3`), `iq.*` (`1/1`), `bypass.*` (`1/1`), `cluster.*` (`1/1`), `rva23.*` (`5/5`), `rvv.*` (`29/29`), `vec.integrated`, `vx.vec_rep`, `lsu.physical_count`, `cache.nb_dualbank_mshr`, `mem.icache_post_mmu`, `rob.*` (`3/3`), `fetch.*` (`2/2`), `rename.*` (`6/6`), `prf.*` (`1/1`), `wb.*` (`2/2`), `privilege.*` (`2/2`), `amo.*` (`2/2`), `chimera.*` (`3/3`), `smt.*` (`2/2`), `recovery.*` (`3/3`), `soc.system_coherence_smp`, `core.zacas_zabha_zalasr_ztso` (`6/6`), `core.perf_benchmarks_smoke`, `core.wave11c_chimera_fe`, `core.fp_vec_throughput`, `security.rva23_optional_platform`, `hypervisor.csr_block`, `mmu.rva23_extensions`.
  - **`p1` (`2/2` PASS):** `lsu.misaligned_access`, `cache.integrated_path`.
  - **`p0` (`6/6` PASS):** `csr.precise_trap_mret`, `csr.rule_ledger`, `core.trap_csr_program`, `lsu.byte_forwarding`, `lsu.late_alias_replay`, `lsu.size_fault_boundaries`.
  - **Live `W4-MCU` Dual-Mem (`DSP_DUAL_MEM=1`) `core.zacas_zabha_zalasr_ztso`:** **`6/6` scenarios PASS**, confirming the new O(1) `rob_st_aq_cnt_q` barrier preserves Scenario 6 back-to-back dual-mem `sd.aqrl` ordering.
  - *(Pre-existing Wave 13B baseline failures unrelated to Wave 13C: `cache.mshr_nonblocking` and `cache.refill_evict_fault` fail build on stale `sim/tb/mosaic_cache_tb.sv:259,299 .o_snoop_busy_o`, identically recorded in [`wave13b-lsu-cache-ztso-zacas-verification.md`](wave13b-lsu-cache-ztso-zacas-verification.md#L94).)*

---

## 4. Spike-Golden (`ZERO QEMU`) Performance Regression Audit (vs. Wave 13B)

All **`64/64`** runs (`58/58` core matrix + `6/6` sandboxed `W2` efficiency cache config) verified Spike-golden functional signatures, exact frozen `timed_instret` (`307,435` `cm_rva23`, `109,820` `dhry_rva23`, `330,730` `cm_rv64gc`, `110,220` `dhry_rv64gc`, `23,122` `fp_vec`, `299,328` `stress`), and **`0` invariant violations** (`lq_mismatch == squash_nc == squash_under == journal_ovf == 0`).

### 4.1 Iso-Cache Sweep (`30/30` PASS)

| Tier | `cm_rva23` (`CM/MHz`) | `dhry_rva23` (`DM/MHz`) | `cm_rv64gc` (`CM/MHz`) | `dhry_rv64gc` (`DM/MHz`) | `fp_vec` IPC | `stress` IPC | **Iso GM IPC (vs. 13B)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W2`** | `5.3326` (`+0.00%`) | `1.8943` (`+0.00%`) | `5.0834` (`+0.00%`) | `1.8807` (`+0.00%`) | `0.8124` (`-4.59%`*) | `1.0186` (`-0.28%`) | **`1.4019` (`-0.83%`)** |
| **`W4-MCU`** (`VEC=1`) | `8.3951` (`+0.00%`) | `2.9118` (`+0.00%`) | `8.4957` (`+0.00%`) | `2.9351` (`+0.00%`) | `0.8590` (`-5.09%`*) | `1.1903` (`-0.17%`) | **`1.9742` (`-0.90%`)** |
| **`W4`** | `7.9918` (`+0.00%`) | `3.1670` (`+0.00%`) | `7.9569` (`+0.00%`) | `3.1622` (`+0.00%`) | **`0.9415` (`+0.54%`)** | `1.1887` (`-0.57%`) | **`2.0188` (`-0.01%`)** |
| **`W8`** | `9.1239` (`+0.00%`) | `3.5074` (`+0.00%`) | `9.5227` (`+0.00%`) | `3.4863` (`+0.00%`) | **`0.9604` (`+0.33%`)** | `1.2405` (`-0.32%`) | **`2.2216` (`+0.00%`)** |
| **`W10`** | `9.4243` (`+0.00%`) | `3.5087` (`+0.00%`) | `9.7265` (`+0.00%`) | `3.5225` (`+0.00%`) | **`0.9644` (`+0.11%`)** | `1.2528` (`-0.07%`) | **`2.2508` (`+0.01%`)** |

### 4.2 Tier-Cache Sweep (`24/24` PASS + `4/4` `VEC_ENABLE=0` + `6/6` `W2` Eff)

| Tier | `cm_rva23` (`CM/MHz`) | `dhry_rva23` (`DM/MHz`) | `cm_rv64gc` (`CM/MHz`) | `dhry_rv64gc` (`DM/MHz`) | `fp_vec` IPC | `stress` IPC | **Tier GM IPC (vs. 13B)** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`W2` Eff** *(sandbox)* | `5.3504` (`+0.00%`) | `1.8944` (`+0.00%`) | `5.0983` (`+0.00%`) | `1.8813` (`+0.00%`) | `0.8153` (`-4.84%`*) | `1.0093` (`-0.29%`) | **`1.4021` (`-0.87%`)** |
| **`W4-MCU`** (`VEC=1`, primary) | `8.3990` (`+0.00%`) | `2.9118` (`+0.00%`) | `8.4831` (`+0.00%`) | `2.9352` (`+0.00%`) | `0.8590` (`-5.09%`*) | `1.1848` (`-0.20%`) | **`1.9723` (`-0.90%`)** |
| **`W4-MCU`** (`VEC=0` check) | `8.3990` (`0` cyc diff) | `2.9118` (`0` cyc diff) | `8.4831` (`0` cyc diff) | `2.9352` (`0` cyc diff) | *(RVV gated)* | *(RVV gated)* | **100% bit-exact vs `VEC=1`** |
| **`W4`** | `7.9907` (`+0.00%`) | `3.1682` (`+0.00%`) | `7.9585` (`+0.00%`) | `3.1622` (`+0.00%`) | **`0.9407` (`+0.34%`)** | `1.2277` (`-0.52%`) | **`2.0296` (`-0.03%`)** |
| **`W8`** | `9.1159` (`+0.00%`) | `3.4442` (`+0.00%`) | `9.5074` (`+0.00%`) | `3.4867` (`+0.00%`) | **`0.9604` (`+0.34%`)** | `1.2820` (`-0.34%`) | **`2.2262` (`-0.00%`)** |
| **`W10`** | `9.4011` (`+0.00%`) | `3.5138` (`+0.00%`) | `9.7077` (`+0.00%`) | `3.5331` (`+0.00%`) | **`0.9639` (`+0.03%`)** | `1.6779` (`-0.11%`) | **`2.3629` (`-0.01%`)** |

*\*Architectural FPU Latency-vs-Frequency Analysis: Every integer benchmark (`CoreMark` and `Dhrystone`, both `RVA23` and `RV64GC`) across all tiers is **100.000% cycle-for-cycle bit-exact (`0` cycle delta)** against Wave 13B — proving zero latency regression from the shared `mosaic_alu`, `64×16` Booth-CSA `mosaic_muldiv`, tag-only `mosaic_iq`, or O(1) `rob_st_aq_cnt_q` barrier. On `fp_vec_bench_rv64gcv`, wider multi-FPU tiers (`W4`/`W8`/`W10`) **gain** `+0.03%`..`+0.54%` IPC from the new `II=1` 3-stage pipelined FMA, while single-FPU `W2`/`W4-MCU` trade `-4.59%`..`-5.09%` raw IPC (`1c → 3c` FMA + Radix-4 vs. Radix-16 `fdiv`/`fsqrt`) in exchange for **`-88.1%`..`-89.5%` smaller FPU silicon and `3.81×`–`3.94×` higher FPU Fmax** (a net `~3.65×`–`3.74×` gain in real wall-clock FLOPS/s).*

---

## 5. Real Physical Re-Synthesis & OpenROAD STA (Before Wave 13B `8ecb8208` vs. After Wave 13C `b8bd0a54`)

### 5.1 `Nangate45` (45nm, `NAND2_X1 = 0.798 µm²`, OpenROAD `repair_design` STA Power @ `500 MHz`)

| Sub-Block | Wave 13B kGE | **Wave 13C kGE (Δ%)** | 13B FFs | **13C FFs** | 13B Fmax (R2R / ALL) | **13C Fmax (R2R / ALL)** | 13B mW | **13C mW (Δ%)** | `$mul` (13B → 13C) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`fpu_fast`** (`mosaic_fpu` pipe+fast) | `567.31` | **`64.33` (`-88.7%`!)** | `713` | `957` | `146.3` / `68.0` | **`267.9` / `264.3` (`3.89×` ALL)** | `28.20` | **`16.90` (`-40.1%`)** | **`10 → 1`** |
| **`fpu_leg`** (`mosaic_fpu` non-pipe) | `558.53` | **`59.63` (`-89.3%`!)** | `712` | `451` | `147.3` / `67.6` | **`224.1` / `105.3`** | `25.80` | **`17.90` (`-30.6%`)** | **`10 → 1`** |
| **`fp_unit_W4MCU`** | `565.95` | **`67.34` (`-88.1%`!)** | `704` | `1,022` | `144.2` / `67.6` | **`261.4` / `259.3` (`3.84×` ALL)** | `27.50` | **`16.90` (`-38.5%`)** | **`10 → 1`** |
| **`alu_W4MCU`** (`Zbc=1`) | `19.47` | **`7.75` (`-60.2%`)** | `0` | `0` | `—` / `207.0` | **`—` / `741.8` (`3.58×`)** | `2.95` | **`1.55` (`-47.5%`)** | `0 → 0` |
| **`alu_pure_W4MCU`** (`Zbc=0`, NEW) | `—` | **`6.83`** | `—` | `0` | `—` | **`—` / `815.0`** | `—` | **`1.42`** | `0` |
| **`alu_crypto_W4MCU`** (`Crypto=1`, NEW) | `—` | **`15.32`** | `—` | `0` | `—` | **`—` / `730.5`** | `—` | **`3.91`** | `0` |
| **`muldiv_W4MCU`** (`64×16` Booth-CSA) | `32.53` | **`17.50` (`-46.2%`)** | `867` | **`494`** | `490.4` / `456.2` | **`614.6` / `587.9` (`+25.3%`)** | `4.18` | **`2.74` (`-34.4%`)** | **`1 → 0`** |
| **`md_unit_W4MCU`** (`2×` engines) | `69.82` | **`39.04` (`-44.1%`)** | `1,948` | **`1,200`** | `462.3` / `345.4` | **`559.3` / `466.0` (`+21.0%`)** | `8.90` | **`5.67` (`-36.3%`)** | **`2 → 0`** |
| **`iq_W1`** | `112.54` | **`108.48` (`-3.6%`)** | `4,568` | **`4,344`** | `164.2` / `163.6` | **`446.8` / `446.8` (`2.72×`)** | `27.10` | **`23.10` (`-14.8%`)** | `0 → 0` |
| **`iq_W4MCU`** | `286.41` | **`258.66` (`-9.7%`)** | `9,049` | **`8,729`** | `57.5` / `57.4` | **`360.9` / `360.9` (`6.28×`!)** | `58.10` | **`48.90` (`-15.8%`)** | `0 → 0` |
| **`iq_W10`** | `642.24` | **`560.72` (`-12.7%`)** | `18,974` | **`18,846`** | `27.6` / `27.6` | **`291.7` / `291.7` (`10.57×`!)** | `127.00` | **`98.90` (`-22.1%`)** | `0 → 0` |
| **`bypass_W4MCU`** | `3.11` | **`2.96` (`-4.8%`)** | `256` | `256` | `1,190.5` / `1,116.1` | **`1,191.9` / `1,116.1`** | `1.07` | **`1.04` (`-2.8%`)** | `0 → 0` |
| **`w4_chimera_mpu_axi4_bridge`** *(NEW)* | `—` | **`3.05`** | `—` | `223` | `—` | **`1,607.7` / `1,577.3`** | `—` | **`1.01`** | `0` |
| **`w4_chimera_mpu_tilelink_bridge`** *(NEW)* | `—` | **`3.83`** | `—` | `306` | `—` | **`1,362.4` / `1,328.0`** | `—` | **`1.33`** | `0` |
| **`w4_chimera_mpu_wishbone_bridge`** *(NEW)* | `—` | **`3.10`** | `—` | `220` | `—` | **`1,618.1` / `1,582.3`** | `—` | **`1.03`** | `0` |

### 5.2 `Sky130HD` (130nm Open Foundry PDK, `NAND2 = 3.7536 µm²`, OpenROAD `repair_design` STA Power @ `100 MHz`)

| Sub-Block | Wave 13B kGE | **Wave 13C kGE (Δ%)** | 13B FFs | **13C FFs** | 13B Fmax (R2R / ALL) | **13C Fmax (R2R / ALL)** | 13B mW | **13C mW (Δ%)** | `$mul` (13B → 13C) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`fpu_fast`** (`mosaic_fpu` pipe+fast) | `658.64` | **`69.14` (`-89.5%`!)** | `713` | `957` | `38.4` / `15.2` | **`57.8` / `57.8` (`3.81×` ALL)** | `13.80` | **`13.50` (`-2.2%`)** | **`10 → 1`** |
| **`fpu_leg`** (`mosaic_fpu` non-pipe) | `658.27` | **`72.49` (`-89.0%`!)** | `712` | `451` | `35.9` / `15.1` | **`49.1` / `25.1`** | `13.10` | `15.40` (`+17.6%`) | **`10 → 1`** |
| **`fp_unit_W4MCU`** | `649.46` | **`72.17` (`-88.9%`!)** | `704` | `1,022` | `38.3` / `15.6` | **`63.4` / `61.4` (`3.94×` ALL)** | `14.30` | **`13.80` (`-3.5%`)** | **`10 → 1`** |
| **`alu_W4MCU`** (`Zbc=1`) | `20.98` | **`8.03` (`-61.7%`)** | `0` | `0` | `—` / `52.4` | **`—` / `162.8` (`3.11×`)** | `1.96` | **`1.05` (`-46.4%`)** | `0 → 0` |
| **`alu_pure_W4MCU`** (`Zbc=0`, NEW) | `—` | **`6.89`** | `—` | `0` | `—` | **`—` / `188.0`** | `—` | **`0.95`** | `0` |
| **`alu_crypto_W4MCU`** (`Crypto=1`, NEW) | `—` | **`16.52`** | `—` | `0` | `—` | **`—` / `153.6`** | `—` | **`2.97`** | `0` |
| **`muldiv_W4MCU`** (`64×16` Booth-CSA) | `39.21` | **`18.71` (`-52.3%`)** | `867` | **`494`** | `70.3` / `70.3` | **`130.6` / `126.3` (`+85.8%`)** | `4.34` | **`2.60` (`-40.1%`)** | **`1 → 0`** |
| **`md_unit_W4MCU`** (`2×` engines) | `77.24` | **`41.62` (`-46.1%`)** | `1,948` | **`1,200`** | `59.1` / `58.9` | **`59.9` / `59.5`** | `9.27` | **`5.78` (`-37.6%`)** | **`2 → 0`** |
| **`iq_W1`** | `116.02` | **`113.64` (`-2.1%`)** | `4,568` | **`4,344`** | `35.6` / `35.6` | **`111.8` / `111.8` (`3.14×`)** | `26.20` | **`22.80` (`-13.0%`)** | `0 → 0` |
| **`iq_W4MCU`** | `289.66` | **`268.39` (`-7.3%`)** | `9,049` | **`8,729`** | `11.8` / `11.8` | **`75.7` / `75.6` (`6.42×`!)** | `54.50` | **`48.80` (`-10.5%`)** | `0 → 0` |
| **`iq_W10`** | `640.75` | **`582.01` (`-9.2%`)** | `18,974` | **`18,846`** | `5.9` / `5.9` | **`70.1` / `70.1` (`11.88×`!)** | `121.00` | **`104.00` (`-14.0%`)** | `0 → 0` |
| **`bypass_W4MCU`** | `3.36` | **`3.09` (`-8.0%`)** | `256` | `256` | `245.0` / `189.1` | **`254.7` / `248.6` (`+31.5%` ALL)** | `1.15` | `1.15` (`+0.0%`) | `0 → 0` |
| **`w4_chimera_mpu_axi4_bridge`** *(NEW)* | `—` | **`3.32`** | `—` | `223` | `—` | **`253.5` / `253.5`** | `—` | **`1.09`** | `0` |
| **`w4_chimera_mpu_tilelink_bridge`** *(NEW)* | `—` | **`3.89`** | `—` | `306` | `—` | **`310.5` / `310.5`** | `—` | **`1.42`** | `0` |
| **`w4_chimera_mpu_wishbone_bridge`** *(NEW)* | `—` | **`3.22`** | `—` | `220` | `—` | **`354.9` / `260.4`** | `—` | **`1.08`** | `0` |

*Instance-Weighted Core Silicon Savings (Wave 13B → Wave 13C):*
- **`W4-Chimera-MPU` (`MR-MCU-H`, `VEC=1`) scalar datapath+IQ** (`1× fp_unit` + `8× alu` + `1× md_unit` + `2× iq` + `2× bypass`): **`1,370.57 → 691.62 kGE` (`-678.95 kGE`, `-49.5%`) `N45`** | **`1,480.58 → 720.99 kGE` (`-759.59 kGE`, `-51.3%`) `Sky130HD`**.
- **`W4-Chimera-MPU` including `8× mosaic_fpu` inside `mosaic_vec_fp`:** **`5,909.05 → 1,206.26 kGE` (`-4,702.79 kGE`, `-79.6%`!) `N45`** | **`6,749.70 → 1,274.11 kGE` (`-5,475.59 kGE`, `-81.1%`!) `Sky130HD`**.
- **`MR-MCU-1` (`W1 VEC=0`) datapath+IQ** (`1× fp_unit` + `2× alu` + `1× muldiv` + `1× iq_W1` + `1× bypass`): **`753.07 → 211.78 kGE` (`-541.29 kGE`, `-71.9%`!) `N45`** | **`850.01 → 223.67 kGE` (`-626.34 kGE`, `-73.7%`!) `Sky130HD`**.
- **`W10` (`MR-S10`) scalar datapath+IQ** (`4× fpu` + `15× alu` + `4× muldiv` + `5× iq_W10` + `5× bypass`): **`5,918.16 → 3,261.97 kGE` (`-2,656.19 kGE`, `-44.9%`) `N45`** | **`6,326.65 → 3,397.35 kGE` (`-2,929.30 kGE`, `-46.3%`) `Sky130HD`**.

### 5.3 Hierarchical RTLIL / Cell & Resource Census (Wave 13B `8ecb8208` → Wave 13C `b8bd0a54`)

| Configuration | Target Profile | Total RTLIL Cells (13B → 13C) | Mem KiB (13B → 13C) | `$mul` (13B → 13C) | `$div`/`$mod` | `mosaic_core` Glue Cells | Key Architectural Delta |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W4-MCU` (`VEC=1`)** *(matched BB)* | **`W4-Chimera-MPU` (`MR-MCU-H`)** | **`1,488,509 → 519,938` (`-65.1%`, `-968.6k`)** | `149.61 → 147.50` | `338 → 325` | `137` (`0` scalar) | `240,784 → 238,998` (`-0.7%`) | `alu` `832.7k → 7.8k` (`-99.1%`); `fpu` `110.3k → 3.6k` (`-96.8%`); `iq` `70.1k → 35.4k` (`-49.6%`); elab `55.6s → 26.3s` |
| **`W4-MCU` (`VEC=1`)** *(**ZERO BLACKBOXES!**)* | **`W4-Chimera-MPU` Full Core** | **`2,498,715 → 677,024` (`-72.9%`, `-1.82M`!)** | `153.61 → 151.50` | **`610 → 509` (`-16.6%`)** | `153` (`0` scalar) | `240,782 → 238,996` (`-0.7%`) | **`9× mosaic_fpu` `992.0k → 32.2k` (`-96.8%`)**; **`8× mosaic_alu` `832.7k → 7.8k` (`-99.1%`)**; elab **`149.5s → 55.6s` (`2.69×` faster)** |
| **`W1` (`VEC=0`)** *(**ZERO BLACKBOXES!**)* | **`MR-MCU-1` Scalar MCU** | **`530,047 → 210,791` (`-60.2%`, `-319.3k`)** | `81.23 → 80.73` | **`47 → 35` (`-25.5%`)** | **`0` (ZERO!)** | `60,616 → 60,005` (`-1.0%`) | `alu` `208.2k → 1.9k` (`-99.1%`); `fpu` `110.3k → 3.6k` (`-96.8%`); `iq` `11.7k → 6.0k` (`-49.1%`); elab `34.2s → 8.5s` |
| **`W10` (`VEC=1`)** *(matched BB)* | **`MR-S10` Server** | **`3,359,138 → 1,125,455` (`-66.5%`, `-2.23M`!)** | `382.15 → 370.86` | **`412 → 364` (`-11.7%`)** | `137` (`0` scalar) | **`441,568 → 426,144` (`-3.5%`, `-15.4k`)** | **`15× alu` `1.56M → 14.6k` (`-99.1%`)**; `4× fpu` `441.0k → 14.3k` (`-96.8%`); `5× iq` `464.8k → 222.3k` (`-52.2%`); **O(1) `rob_st_aq_cnt_q` saves `-15,424` glue cells!** |

---

## 6. Follow-On Engineering Notes for Wave 13D / Wave 14

1. **Product Bus Bridge Uncached-RVC `imem_rsp_len_o` & Verilator `eval_initial` Integration Note (`products/w4_chimera_mpu/`):**
   - When booting compiled `RVA23` ELFs (which mix 16-bit RVC and 32-bit instructions) through `w4_chimera_mpu_axi4_top`, `cache_en_i=1, fe_fast_fetch_en_i=1, fe_bpu_en_i=1` boots cleanly (`3/3` ELFs PASS, `0` AXI4 errors). Note two minor integration behaviors observed during ELF verification:
     1. *Verilator C++ TB port-drive note:* Because `mosaic_core.sv` declares default input values `fe_bpu_en_i = 1'b0` / `fe_fast_fetch_en_i = 1'b0`, Verilator propagates those defaults into `___eval_initial()` on the first `dut->eval()`, zeroing values assigned only prior to the first `eval()`. C++ testbenches driving `w4_chimera_mpu_*_top` should drive `fe_bpu_en_i` and `fe_fast_fetch_en_i` inside the cycle loop (matching `sim/unit/tb_perf_benchmarks.cpp`), or remove the redundant port defaults on `mosaic_core` in Wave 13D.
     2. *Uncached-RVC follow-on:* In all 3 product bus bridges (`axi4_bridge:252`, `tilelink_bridge:358`, `wishbone_bridge:161`), `imem_rsp_len_o = (req_size_q == 3'd1) ? 3'd2 : 3'd4;` works for cached 8-byte refill beats (`req_size_q == 3'd3`) and 32-bit aligned uncached code, while uncached (`cache_en_i == 0`) 16-bit RVC code emitted with `SZ_WORD` would benefit from inspecting `(rsp_rdata_q[1:0] == 2'b11) ? 3'd4 : 3'd2` (plus handling uncached 4-byte fetches straddling `addr[2:0] == 6`) in Wave 14.
2. **Remaining Path to `W4-Chimera-MPU` (`MR-MCU-H`) Sub-700 kGE Silicon Closure (Waves 13D / 14):**
   - Waves 13A + 13B + 13C have now retired **`-2,861+ kGE` of scalar bloat** (`-821` in 13A + `-1,361+` in 13B + `-679` in 13C) plus **`-4,024 kGE`** inside `mosaic_vec_fp` (`-6,885+ kGE` total on `W4-Chimera-MPU`!).
   - Next milestones: **Wave 13D** (`6 → 8–9` stage Fmax pipeline split targeting `820–1,000 MHz` `N45` / `145–175 MHz` `Sky130HD`, plus `W4-Chimera-MPU` burst AXI4 `ARLEN=7` cache-line refills and `W0-TinyTT` bring-up), **Wave 14A** (`1RW` SRAM `mosaic_tile_l0` + enabling Tile-L0 inside `w4_chimera_mpu_top`), **Wave 14B** (live `mosaic_ztso_snoop` wired into `u_lq` & `mosaic_dualcore_coh_xbar`), and **Wave 14C** (compact 1-lane 128b pipelined RVV 1.0 VPU replacing 8-lane `u_vec_pool`).
