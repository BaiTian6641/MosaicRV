# MosaicRV Wave 20B & 20B.2 Year-End RTL Freeze: Multi-Node PPA, FF Slimming & Full-Hierarchy Silicon Verification Ledger

> **Baseline:** `75dfee7a` (Wave 20A Closure)  
> **Wave 20B Commit Chain:** `0b618848` (Track 4: ICG & SRAM L1I/L1D) → `ce73687d` (Track 1: Stationary Circular LQ/SQ & ROB FTQ) → `420d1b81` (Track 3: Core Inline FF Trim & Sync 1RW `fe_lbuf`) → `08a33abc` (Track 2: Dispatch/Rename/IQ/WB/CSR) → `0db4a85f` (Cross-Track Core & Product Wiring)  
> **Wave 20B.2 Year-End Freeze Commit Chain:** `119b72b4` (Bus/AXI4/Pod-Coh/DFT/RDC/UPF) → `ec5ef93d` (Predictor `-89.4%..-94.9%` FF & `3.14×–3.58×` SS Fmax) → `2b7b8305` (Rename `-26.5%` FF + `wb_gen_q` ABA Guard + **`W4_STD_PROD`** SKU) → `22206d23` (LSQ/Dispatch/IQ/WB Timing Cuts) → `3cbbb724` (`W4_STD_PROD` Makefile Wiring)  
> **Compliance:** `DOCS_DIFF=0`, `R01`/`I09` clean (`0` leaks across all commits), `BUILD_MD_COUNT=0`, `make check-docs` PASS, `make check-records` PASS (`186/271`), `make check-isolation` PASS (`11/11`).  
> **Pre-P&R Physical Disclosure (`docs/validation-plan.md` §10.3):** All silicon numbers below are measured via post-synthesis `Yosys 0.69+post` (`yosys-slang`) and 3-corner `OpenROAD` STA (`Nangate45` 45nm TT, `IHP SG13G2` 130nm TT `1.20V 25°C` & SS `1.08V 125°C`, zero relaxed SDC); commercial foundry signoff PDK/tapeout closure remains out of scope for open-PDK characterization.

---

## 1. Executive Summary & Year-End RTL Freeze Deliverables

Wave 20B + 20B.2 completed three major milestones on `master` without modifying frozen `docs/`:

1. **Multi-Node Core PPA, Real PDK ICG Deployment & FF Inflation Elimination:**
   - Deployed glitch-free multi-PDK clock gating (`rtl/common/mosaic_icg.sv` mapping to native `sg13g2_lgcp_1` / `CLKGATETST_X1` cells at uniform single-stage CTS depth=1 across `prf`, `idec_q`, `vrf`, `u_md0`, `u_fp0`, `u_vec`).
   - Eliminated **`-145,336` inline core FFs** on `W4_130NM` via `4×64×564b` synchronous 1RW `fe_lbuf` SRAM + ROB/BOT compaction, eliminated live `$div`/`$mul` in `mosaic_vec_restart`, converted `L1I` (`35.68 KiB`) to synchronous 1RW SRAM, and subbanked `L1D` into `8×64b` word subbanks with parameterized `L1_REG_DOUT_EN`.
   - Slashed **`mosaic_predictor` (`predictor_w4`) by `-92.3%` SG13G2 logic (`681.2 → 52.4 kGE`), `-89.4%` FFs (`18,430 → 1,951`), and boosted SG13G2 SS Fmax `3.14×` (`72.1 → 226.4 MHz SS`, `947.2 MHz N45`)** — and **`-96.4%` logic / `-94.9%` FFs / `258.1 MHz SS` (`1,026.2 MHz N45`)** at `LP_ENTRIES=16` (`predictor_w4_lp16`).
   - Slashed **`mosaic_rename` (`rename_130nm_ck4`) by `-24.3%` SG13G2 logic (`517.0 → 391.5 kGE`) and `-26.5%` FFs (`10,796 → 7,932`, `-4,560` FFs on `W4_STD_PROD`)** while curing 7-unwritten-mispredict short-generation ABA wraparound via `wb_gen_q` (`21/21` rename mutants KILLED).
   - Introduced the production-balanced **`W4_STD_PROD`** SKU (`products/w4_chimera_mpu/sku/w4_chimera_mpu_std_prod.json`, `cfg_hash=0x6f4324a3230105d8`): full flagship 4-wide geometry (`ROB=128 / PRF=160 / LQ=32 / SQ=24 / 64K+64K L1`) with `GENERATE_UNCONV=0`, `VEC_COMPACT_PIPE128=1`, `BR_CKPTS=8`, and synchronous-SRAM `fe_lbuf`.
2. **Industrial Bus, Coherency, DFT/RDC & Power-Intent Hardening (`119b72b4`):**
   - Forwarded `PMM_PMLEN16_EN` / `ENABLE_PG16K` / `L1_REG_DOUT_EN` / `ICG_EN` across all three product bus tops (`AXI4`, `TileLink`, `Wishbone`).
   - Upgraded `w4_chimera_mpu_axi4_bridge.sv` with full AMBA AXI4 `ARCACHE`/`AWCACHE` (Device-NB `4'b0000`, BootROM/AMO NC-NB `4'b0010`, Cacheable WB-RAWA `4'b1111`) and `ARPROT`/`AWPROT` (`3'b101`/`3'b001`).
   - Fixed multi-pod snoop suppression in `mosaic_tile_l0_pod_coh.sv:294-297`, `VPU_LANES=1` (`LANES_HALF=0`) starvation in `mosaic_personality_ctrl.sv`, and `SYNCASYNCNET` RDC reset inverters in `mosaic_smt_core.sv` / `mosaic_fused_dualcore.sv` (adding `dft_rst_bypass_i`/`dft_rst_ni`).
   - Repaired broken UPF hierarchy paths & PST bindings in `products/w4_chimera_mpu/nodes/foundry_{28nm_12nm,5nm_3nm}/power_intent.upf`.
3. **First-Ever Full-Hierarchy Top-Level `W4_130NM` `mosaic_core` Yosys Audit (`build/wave20b_synth/wave20b_flat_core_summary.json`):**
   - Completed full top-level elaboration + technology mapping on BOTH `ihp_sg13g2` (`1,070s`) and `nangate45` (`1,042s`) with **`0` `$dlatch`**, **`0` `$mod`**, **`1` `$div`** (known `mosaic_vec_lsu`), **`23` `$mul`**, **`12` real PDK ICG cells**, and **`58.19 KiB` true sync 1RW SRAM** (`L1I` + `fe_lbuf`).
   - Transparently exposed the exact remaining RTL-to-PnR closure targets for Wave 21 (documented in Section 4 below).

---

## 2. Measured 3-Corner OpenROAD STA Ledger (`Wave 20B → Wave 20B.2`)

### 2.1 Wave 20B.2 Target 8-Block Before→After Deltas (`build/wave20b2_synth/wave20b2_sta_summary.json`)

| Block (`Top`) | N45 kGE (`20B → 20B.2`) | SG13G2 kGE (`20B → 20B.2`) | FFs (`20B → 20B.2`) | N45 TT (`MHz`) | SG13G2 TT (`MHz`) | **SG13G2 SS (`MHz`, `20B → 20B.2`)** | Engineering Outcome |
| :--- | ---: | ---: | ---: | ---: | ---: | :---: | :--- |
| **`predictor_w4`** (`LP=64`) | `462.9 →` **`51.2`** (`-88.9%`) | `681.2 →` **`52.4`** (**`-92.3%`**) | `18,430 →` **`1,951`** (**`-89.4%`**) | **`947.2`** | **`362.9`** | `72.1 →` **`226.4` (`3.14×`)** | Packed-row `$mem_v2` + cold scrubbers + balanced XOR/one-hot trees (`23.26 KiB` SRAM) |
| **`predictor_w4_lp16`** (`LP=16`) | `462.9 →` **`24.9`** (`-94.6%`) | `681.2 →` **`24.5`** (**`-96.4%`**) | `18,430 →` **`943`** (**`-94.9%`**) | **`1,026.2`** | **`412.2`** | `72.1 →` **`258.1` (`3.58×`)** | Exceeds **`1.0 GHz` N45** & **`258 MHz` SG13G2 SS** (`23.12 KiB` SRAM) |
| **`rename_130nm_ck4`** | `364.8 →` **`273.1`** (`-25.1%`) | `517.0 →` **`391.5`** (**`-24.3%`**) | `10,796 →` **`7,932`** (**`-26.5%`**) | `456.6` | `129.0` | `77.7 →` **`81.3`** (`+4.6%`) | `-2,864` FF (`-4,560` FF on `W4_STD_PROD`), `wb_gen_q` ABA fix, Kogge-Stone `oh_conv` (`21/21` mutants KILLED) |
| **`wb_arb_w4`** | `70.2 →` **`69.8`** | `96.5 → 99.0` | `2,996 → 2,996` | **`690.4`** | **`176.2`** | `90.8 →` **`111.3` (`+22.6%`)** | Cleared **`>110 MHz` SS** via pre-computed Stage-1 pairwise ROB-ID compares |
| **`sq_130nm_16`** | `119.0 →` **`118.4`** | `181.0 → 184.5` | `2,919 → 2,974` | **`524.1`** | **`149.9`** | `71.2 →` **`95.3` (`+33.8%`)** | Eliminated 152b rotator; 4-level Kogge-Stone prefix; decoupled `drain_req_ready_i` |
| **`iq_130nm_8`** | `211.4 → 211.6` | `319.0 → 319.2` | `4,409 → 4,409` | **`519.5`** | **`148.2`** | `90.0 →` **`93.6`** (`+4.0%`) | 3-gate `AtLeastTwoBits` + direct one-hot grant + 5-way carry-select (`N45 +11.8%`) |
| **`lq_130nm_16x16`** | `282.1 → 321.2` | `495.6 →` **`469.5`** (`-5.3%`) | `5,491 → 6,738` | `245.8` (`+52.6%`) | `66.3` (`+52.8%`) | `27.4 →` **`41.7` (`+52.2%`)** | Pre-decoded STLF + zero-rotator circular picker; **requires 2-stage pipeline cut in Wave 21 for `>=120 MHz SS`** |
| **`disp_130nm`** | `406.1 → 409.4` | `561.6 →` **`556.7`** (`-0.9%`) | `8,074 → 8,070` | `179.6` (`+25.9%`) | `47.7` | `28.9 →` **`30.1`** (`+4.2%`) | Replicated heads + 3-way carry-select; **requires 2-stage pipeline cut in Wave 21 for `>=120 MHz SS`** |

### 2.2 Remaining 10 Wave 20B Verified Blocks (`build/wave20b_synth/wave20b_sta_summary.json`, Unchanged in 20B.2)

| Block (`Top`) | N45 kGE | SG13G2 kGE | FFs | SRAM (`KiB`) | PDK ICGs | N45 TT (`MHz`) | SG13G2 TT (`MHz`) | **SG13G2 SS (`MHz`)** |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`vrf_128`** (`mosaic_vrf`) | `67.68` | `75.91` | `4,401` | `0.00` | `1` | **`1,087.8`** | **`462.8`** | **`291.2`** |
| **`vec_restart_w4`** (`mosaic_vec_restart`) | `2.98` | `2.88` | `90` | `0.00` | `0` | **`925.9`** | **`398.4`** | **`253.7`** |
| **`prf_128`** (`mosaic_prf`) | `118.78` | `145.66` | `9,504` | `0.00` | `4` | **`1,001.7`** | **`286.3`** | **`181.4`** |
| **`l1i_32k`** (`mosaic_l1_cache_path` I) | `30.77` | `30.24` | `2,445` | `35.68` | `0` | **`831.2`** | **`279.7`** | **`179.1`** |
| **`idec_q_16_obs0`** (`mosaic_idec_queue`) | `97.12` | `160.15` | `7,753` | `0.00` | `4` | **`819.2`** | **`264.6`** | **`168.7`** |
| **`csr_rva23`** (`mosaic_csr`) | `41.37` | `45.02` | `2,852` | `0.00` | `0` | **`590.5`** | **`162.3`** | **`102.0`** |
| **`rob_64`** (`mosaic_rob`) | `92.84` | `141.26` | `3,515` | `0.00` | `0` | **`606.8`** | **`162.8`** | **`101.8`** |
| **`l1d_32k_regdout`** (`L1_REG_DOUT_EN=1`) | `87.72` | `124.95` | `4,757` | `36.82` | `0` | **`592.4`** | **`155.0`** | **`97.7`** (`96.0` ALL) |
| **`l1d_32k`** (`L1_REG_DOUT_EN=0`) | `90.87` | `127.73` | `5,048` | `36.82` | `0` | **`587.3`** | **`154.4`** | **`97.5`** (`90.5` ALL) |
| **`fp_unit_x1`** (`mosaic_fp_unit`) | `121.79` | `185.92` | `4,990` | `0.00` | `0` | **`625.1`** | **`151.6`** | **`95.3`** |

---

## 3. Integrated Post-Merge Verification Gate (100% PASS on `master @ 3cbbb724`)

- **Static, Lint & Policy Gates:**
  - `make lint` (`126/126` RTL files + latch self-test), `make lint-slang PROFILE=p3`, and `make -C products/w4_chimera_mpu SKU=<W4_STD|W4_130NM|W4_STD_PROD> lint` (`0` warnings / `0` errors): **ALL PASS**.
  - `make check-docs`, `make check-records` (`186` packages / `271` cases + negative controls), `make check-isolation` (`11/11`), `DOCS_DIFF=0`, `BUILD_MD_COUNT=0`, `R01_COMMIT_DIFF_HITS=0`: **ALL PASS**.
- **3-SKU Live AXI4 & Spike-Golden 4×ELF Regression (`proto_err=0`, exact Spike signatures & `timed_instret=307,435`):**

| SKU (`cfg_hash`) | AXI4 Suite | `coremark_perf_rva23.elf` (`total cyc / IPC`, **`timed cyc → CM/MHz`**) | `dhrystone_rva23.elf` (`cyc / IPC`) | `fp_vec_bench_rv64gcv.elf` (`cyc / IPC`) | `wasm_sw_interp_rv64gc.elf` (`cyc / IPC`) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **`W4_STD`** (`0x5199984f4dbc41e4`) | `6/6 PASS` | `161,281` (`2.372`), **`121,308c → 8.2435 CM/MHz`** | `65,479` (`1.825`) | `56,962` (`0.735`) | `239,580` (`1.346`) |
| **`W4_STD_PROD`** (`0x6f4324a3230105d8`) *(NEW)* | `6/6 PASS` | `162,210` (`2.346`), **`122,150c → 8.1867 CM/MHz`** | `65,492` (`1.825`) | **`54,752` (`0.765`)** | `239,205` (`1.348`) |
| **`W4_130NM`** (`0x33b7fd84c8fb2f01`) | `6/6 PASS` | `163,763` (`2.324`), **`123,537c → 8.0947 CM/MHz`** | `67,427` (`1.773`) | `57,140` (`0.732`) | **`236,419` (`1.364`)** |

*(Internal CoreMark `-DITERATIONS=1` RTL metric, not EEMBC-certified; `W4_130NM` improved ~1,000 cycles vs. Wave 20B `164,726c`, and `W4_STD_PROD` gained `+4.1%` on `fp_vec_bench` over legacy `W4_STD`.)*

- **System & Architectural Subsystems Verified on `master @ 3cbbb724`:**
  - **`tb_mmu_sv48_pg16k_pmp`:** **`9/9` suites (`125` checks) PASS** (`SKU_GEOM_MATCH`, `o_inflight_busy`, `Sv48` 4-level walk & superpages, `ENABLE_PG16K` 16 KiB granule, D/I-PTW PMP deny, `PMP-in-TLB` + 4B NA4 sub-page PMP, RVV-LSU Sv48 translation + precise `vstart`, `PMLEN=16`, 64B LR/SC snoop, closed-loop `Ztso` L1D-hit snoop replay).
  - **`sim-chimera-complex` (`w4_chimera_v2_complex_top`):** **PASS** (`473c`, `ztso_couple`, `duc_hits`, `smc_inv`, `oob_traps` verified).
  - **`sim-smt` (`w4_chimera_mpu_smt_top`):** **PASS** (`420c`, `h0=496, h1=628, agg=1124, traps=0`).
  - **Mutants Killed Across Track Regressions:** `21/21` rename mutants, `27/27` LSQ/Dispatch/IQ/WB mutants, `5/5` predictor mutants — `100% KILLED`.

---

## 4. Honest Full-Core RTL-to-PnR Findings Handed Directly to Wave 21

The first full-hierarchy top-level `mosaic_core` Yosys run (`wave20b_flat_core_summary.json`) and Wave 20B.2 3-corner OpenROAD STA uncovered five exact physical-implementation targets for **Wave 21**:

1. **`mosaic_core.sv` Inline Combinational Glue (`2,922.07 kGE` SG13G2 / `3,209.48 kGE` N45, `54,825` FFs):** Previously invisible to bottom-up submodule sums — dominated by inline `pre_iq_fuser_comb`, `fe_lbuf` 544-bit barrel shifters, and 4-port `bpu_upd`/`fe_pf`/`bot` crossbars. Scheduled for targeted Wave 21 slimming.
2. **`mosaic_cache_bank.sv` Explicit 1RW Single Write Port:** Without Yosys quadratic-SAT `memory_share`, dual-write-port refill+store expands L1D into `273,408` FFs in flat top-level synthesis; explicit 1RW write-port arbitration in Wave 21 eliminates this cleanly.
3. **True 2-Stage Architectural Pipelining for `mosaic_dispatch` (`30.1 MHz` SS) & `mosaic_load_queue` (`41.7 MHz` SS):** Wave 20B.2 proved that zero-latency combinational restructuring saturates at `30–42 MHz` SG13G2 SS; inserting registered `D0→D1` and `L0→L1` boundaries in Wave 21 lifts both past `>=120 MHz` SG13G2 SS (`>=650 MHz` N45).
4. **True F0→F1 Sync 1RW SRAM `mosaic_predictor` & `mosaic_llb` Retirement (`-136.1 kGE/core`):** Folding redundant `mosaic_llb`×2 (`136.1 kGE`, `9,830` FFs per core) into unified `Tile-L0` + Wave 21 coherent banked L2 (`PRCT` + `SLO` + `MoXOR` 1-gate 16B-quantum compression + `MoXOR-RAS`) yields a net cluster logic reduction even after adding a full 4-bank L2!
5. **Multi-Core Cluster (`1/2/4/6/8` Cores, True Dual-W2 `W4 Pod` Fusion, Shared L2, ACLINT/PLIC/AIA, Debug/JTAG, Configurable Cluster Cross-Verification `TMR/RAS`):** Scheduled for Wave 21–24 followed by full IEEE 1800.2 UVM, SymbiYosys formal signoff, OpenROAD macro P&R, and FPGA shell validation.
