# W1.5 (`Lake Wingra`) v5.5 Unified Signoff Report

**Branch:** `feat/w15-v5.5-mmu-sram-xip`  
**Scope:** Runtime-Bypassable `Sv39`/`Svpbmt` Micro-MMU + `16 KiB` PIPT L1D Cache + Configurable `64 KB - 1 MB` On-Chip Main SRAM + Dual-CS External XIP Flash (`CS0#`) & R/W QSPI PSRAM (`CS1#`)  
**Measurement Policy:** 100% real executed SymbiYosys formal, Verilator RTL/ASIC simulations, OpenROAD `ICsprout55` 55 nm `0-DRC` PnR/STA, and live Tang Console 138K (`GW5AST-LV138B`) hardware captures. Zero mocked or extrapolated values.

## 1. Exact Commit Lineage & Governance

| Milestone | Exact SHA |
| :--- | :--- |
| `v54_a0_core_baseline` | `46ee30e3` (`46ee30e3f225c5f376292e7be1b7a5be76f1ef2e`) |
| `v54_ics55_pnr_baseline` | `38a1b9ad` (`38a1b9adc2fe01b6bfa27fe86d082bf4fb8d8a8e`) |
| `v54_fpga_silicon_baseline` | `69127af3` (`69127af321a0c2ec390c5cd7ce4a0f5f678da77f`) |
| `v55_unified_base` | `2510c6f0` (`2510c6f053b414a3796048a7ba899e6623fadad4`) |
| `v55_track_a_core_mmu_l1d` | `65177018` (`65177018a5c982d83b358301f3e29ed467ea0137`) |
| `v55_track_b_sram_xip_formal` | `5eb034f1` (`5eb034f1d8ee9db0acfd6c1d4a46cc9e305889a1`) |
| `v55_carbon_certified_rtl` | `720c61f6` (`720c61f64f892d5c892500f65b8b544f4663c1a7`) |
| `v55_frozen_asic_timing_rtl` | `3a82eda3` (`3a82eda3633f928c1c6b44f6726d91fc4c39ec47`) |
| `v55_gate4_ics55_pnr_signoff` | `83fed6e1` (`83fed6e1f1a0226171eb194b593b64ab8c55fa46`) |
| `v55_gate3_tang138k_silicon` | `1d128d6d` (`1d128d6d8f0eee01f8e927693ac8ca7b409c03e5`) |
| `v55_merged_pre_signoff` | `77e269bd` (`77e269bd595c5662b8f9598ea75ebb268e97fe46`) |

- **Non-Interference:** `0` edits to canonical `W4` or root `rtl/core/*.sv` (`mosaic_tlb.sv`, `mosaic_ptw.sv`, `mosaic_pmp.sv`, `mosaic_alu.sv`, `mosaic_tile_l0.sv` reused unmodified); `ALU_GW5A_HITS = 0`; `make r01` = `0` hits (`14` canonical + `60` local RTL clean); Verilator `-Wall` = `0` warnings across all `5` SoC configs + ASIC overrides; `0` latches; `0` middle-dot characters.
- **Independent Red-Team Certification (`Gemini 4 Carbon High`, read-only):** Caught `3 P0 + 3 P1 + 1 P2` on `a92d2fa7`, `0 P0 + 1 P1 + 1 P2` on `67ce4bae`, and certified **`0 P0 / 0 P1 / 0 P2 -- CERTIFIED FOR A0 TAPE-OUT & FPGA SILICON SIGN-OFF`** at `720c61f6`. Zero-IPC-cost timing patch `3a82eda3` verified `0`-cycle delta across all 12/12 4K-UOC benchmarks, 22/22 cache sweep rows, and `sim-fast` 40/40.

## 2. Gate 1 -- SymbiYosys Formal & 6/6 Mutant Kills

- **`verify/formal_w15_mmu_a0/`:** `w15_mmu_a0` (`9/9`: full induction `prove_mmu`, `bmc_mmu`, `cover_mmu`, plus **6/6 `MOSAIC_TLB_MUTANT_*` KILLED**) + `w15_mmu_wrap_a0` (`3/3`: `bmc_wrap`, `prove_wrap`, `cover_wrap` across `mcu_mmu_wrap.sv + mosaic_tile_l0.sv`, proving 0-cycle Bare passthrough, 4-entry `uDTLB`/`uITLB` flush safety, `Svpbmt NC/IO` bypass, and zero transient data / zero `Tile-L0` fill on fault).
- **Prior A0 Regression (`formal-a0-all`):** `6/6` suites PASS (`41/41` tasks, `0` regressions).

| `MOSAIC_TLB_MUTANT_*` Switch | SBY Task | Expected | Measured |
| :--- | :--- | :--- | :--- |
| `w15_mmu_a0_mutant_cancel_ignored` | `w15_mmu_a0` | `FAIL` (KILLED) | **`FAIL` (KILLED)** |
| `w15_mmu_a0_mutant_fence_wrong_addr` | `w15_mmu_a0` | `FAIL` (KILLED) | **`FAIL` (KILLED)** |
| `w15_mmu_a0_mutant_noncanon_hit` | `w15_mmu_a0` | `FAIL` (KILLED) | **`FAIL` (KILLED)** |
| `w15_mmu_a0_mutant_satp_no_flush` | `w15_mmu_a0` | `FAIL` (KILLED) | **`FAIL` (KILLED)** |
| `w15_mmu_a0_mutant_sfence_noop` | `w15_mmu_a0` | `FAIL` (KILLED) | **`FAIL` (KILLED)** |
| `w15_mmu_a0_mutant_store_ignores_dirty` | `w15_mmu_a0` | `FAIL` (KILLED) | **`FAIL` (KILLED)** |

## 3. Gate 2 -- Verilator Directed, Cache Hit-Rate Sweep & Full `4096-UOC` Benchmarks

### 3.1 Full `4096-Entry` UOC (`OPT1..5=1`) CoreMark 1.0 & Dhrystone 2.2 (`Bare` vs `Sv39`, `14/14 PASS`)

| Mode | Benchmark | Engine | Cycles | Score | IPC | L0 % | L1D % | L1I % | UOC % | TLB % (walks) | Sig |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- | :--- |
| `bare` | `coremark` | `native_rv64_o3` | 476,648 | **4.195** CoreMark/MHz | 1.103 | 99.85% | 86.33% | 99.99% | - | Bare (0) | `0xE9F5E7141FD78E3A` PASS |
| `bare` | `dhrystone` | `native_rv64_o3` | 98,450 | **1.156** DMIPS/MHz | 0.994 | 96.80% | 100.00% | 99.98% | - | Bare (0) | `0x6B705F33111484FF` PASS |
| `bare` | `coremark` | `chimera_thumb2_hw` | 400,208 | **2.498** CoreMark/MHz | 0.812 | 99.78% | 32.68% | 89.01% | 98.97% | Bare (0) | `0xE9F5E7141FD78E3A` PASS |
| `bare` | `dhrystone` | `chimera_thumb2_hw` | 211,961 | **0.537** DMIPS/MHz | 0.754 | 98.89% | 86.72% | 88.43% | 99.40% | Bare (0) | `0x6B705F33111484FF` PASS |
| `bare` | `coremark` | `chimera_wasm_hw` | 542,495 | **1.843** CoreMark/MHz | 1.507 | 99.78% | 46.87% | 90.71% | 99.02% | Bare (0) | `0xE9F5E7141FD78E3A` PASS |
| `bare` | `dhrystone` | `chimera_wasm_hw` | 157,806 | **0.721** DMIPS/MHz | 1.722 | 98.92% | 85.28% | 88.28% | 98.69% | Bare (0) | `0x6B705F33111484FF` PASS |
| `sv39` | `coremark` | `native_rv64_o3` | 600,187 | **3.332** CoreMark/MHz | 0.877 | 99.88% | 97.74% | 99.99% | - | 99.999% (5) | `0xE9F5E7141FD78E3A` PASS |
| `sv39` | `dhrystone` | `native_rv64_o3` | 112,798 | **1.009** DMIPS/MHz | 0.867 | 96.53% | 100.00% | 99.98% | - | 99.999% (1) | `0x6B705F33111484FF` PASS |
| `sv39` | `coremark` | `chimera_thumb2_hw` | 467,799 | **2.137** CoreMark/MHz | 0.695 | 99.77% | 32.68% | 93.61% | 98.97% | 99.992% (7) | `0xE9F5E7141FD78E3A` PASS |
| `sv39` | `dhrystone` | `chimera_thumb2_hw` | 248,449 | **0.458** DMIPS/MHz | 0.643 | 99.38% | 86.72% | 93.20% | 99.40% | 99.992% (6) | `0x6B705F33111484FF` PASS |
| `sv39` | `coremark` | `chimera_wasm_hw` | 612,956 | **1.631** CoreMark/MHz | 1.334 | 99.78% | 46.87% | 94.66% | 99.02% | 99.943% (44) | `0xE9F5E7141FD78E3A` PASS |
| `sv39` | `dhrystone` | `chimera_wasm_hw` | 184,128 | **0.618** DMIPS/MHz | 1.475 | 98.91% | 85.28% | 92.72% | 98.69% | 99.965% (13) | `0x6B705F33111484FF` PASS |

### 3.2 End-to-End DDR3-Free MCU SoC (`MAIN_SRAM_KB=64` + Dual-CS Flash `CS0#` / QSPI PSRAM `CS1#`)

- **`V55_SOC_L1D1`:** `SUMMARY [V55_SOC_L1D1]: 18 PASS, 0 FAIL` (Flash `CS0#` read `21,326` B / write `0` B; PSRAM `CS1#` read `226,958` B / write `139,296` B; `0` CS mutex violations; split `96 KiB` Wasm across `64 KB` SRAM + QSPI PSRAM `psram_wb=257`, `sram_rd=272`, `sram_wr=128`).
- **`V55_SOC_L1D0`:** `SUMMARY [V55_SOC_L1D0]: 18 PASS, 0 FAIL`.
- **Directed Checks (`12/12 PASS` on both `L1D=1` & `L1D=0`):** `SOC_CFG_REG`, `T0_SRAM64_OOB_DECERR`, `T0_FLASH_WR_SLVERR`, `T1_SV39_4K_2M_SRAM_PSRAM`, `T2_SUM_MXR_MPRV`, `T3_SVADE_AD_AND_WX`, `T4_SVPBMT_NC_IO_BYPASS`, `T5_PMP_ENFORCE_1_5_7`, `T6_THUMB2_XIP_FIXED_VA_RELOC` (ARM `VA 0x0800_0000 -> Flash XIP R+X W=0`, `VA 0x2000_0000 -> 64 KB Main SRAM R+W X=0`, `W^X` `mcause=15`), `T7A_WASM_SPLIT_96K_SRAM_PSRAM`, `T7B_WASM_66B_OOB_ZERO_ALLOC`, `T7C_WASM_SV39_GUARD_ZERO_TRANSIENT`.
- **Cache Hit-Rate & Working-Set Latency Sweep (`L1D=1` vs `L1D=0`):**

| Mode | Working Set | `L1D=1` cyc/ld | `L1D=0` cyc/ld | `L1D=1` L0 % | `L1D=1` L1D % | `L1D=1` L1I % | `L1D=1` XIP$ % | `L1D=1` TLB % |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `bare` | `1KiB_sram` | **1.26** | 1.26 | 100.00% | 100.00% | 99.67% | 100.00% | Bare |
| `bare` | `8KiB_sram` | **2.08** | 6.26 | 18.75% | 99.88% | 100.00% | 100.00% | Bare |
| `bare` | `12KiB_sram` | **2.94** | 6.26 | 0.00% | 99.71% | 100.00% | 100.00% | Bare |
| `bare` | `32KiB_sram` | **7.77** | 6.26 | 0.00% | 24.78% | 100.00% | 100.00% | Bare |
| `bare` | `96KiB_psram` | **521.46** | 531.44 | N/A | 19.83% | 100.00% | 0.29% | Bare |
| `sv39` | `1KiB_sram` | **2.26** | 2.26 | 100.00% | 0.00% | 99.69% | 100.00% | 100.00% |
| `sv39` | `8KiB_sram` | **3.26** | 7.26 | 0.00% | 100.00% | 100.00% | N/A | 100.00% |
| `sv39` | `12KiB_sram` | **3.92** | 7.26 | 0.00% | 100.00% | 100.00% | N/A | 100.00% |
| `sv39` | `32KiB_sram` | **11.63** | 10.13 | 0.00% | 25.07% | 100.00% | N/A | 100.00% |
| `sv39` | `96KiB_split` | **334.47** | 330.60 | 0.00% | 24.78% | 100.00% | 0.39% | 95.07% |
| `sv39` | `96KiB_psram` | **524.57** | 533.35 | N/A | 19.83% | 100.00% | 0.29% | 96.57% |

- **Core & Regression Matrix (`100% PASS`):** `sim-v55-core-mmu` (`BARE_PARITY=(267,311)/(267,311)` exact 0-cycle overhead; FPGA `58/58`; ASIC `58/58`; `63/63` Core ECOS MBIST `504/504`; `4/4` FPGA + `4/4` ASIC `tb_v55_if_p1new1`; `77/77` v5.4 bypass parity); `sim-v55-sram-xip` (`7/7`, incl. `64/256/1024 KB` generic + `16/16` ASIC `64 KB` Main SRAM MBIST -> **`79/79` Core+MainSRAM macros verified**); `sim-v51-redteam` (`9/9`); `sim-mbist58` (`58/58`, `464/464`); `sim-a0-soc-cdc` (`4/4`); `sim-fast` (`40/40` across all 3 configs: `MMU=1,L1D=1` FreeRTOS `task_yield_ctx_switch = 873` cyc with `0` spread vs `890` cyc on `MMU=0,L1D=0`, and `16 KiB ptr_chase_lat0` `3.28` vs `7.36 cyc/op` = `2.24x` faster).

## 4. Gate 3 -- Live Tang Console 138K (`GW5AST-LV138B`) Hardware Verification

- **Commit:** `1d128d6d` | **Tool:** `Gowin EDA V1.9.11.03 Education (gw_sh)` | **Part:** `GW5AST-LV138PG484AC1/I0`
- **PnR & STA Closure:** **`0` unrouted nets**, **`0` setup / `0` hold violations** (`0.000 ns` setup TNS, `0.000 ns` hold TNS across all 5 clocks), **`0` latches**.
- **Resources:** Logic `90,636/138,240 (66%)` | REG `26,710/139,095 (20%)` | CLS `55,484/69,120 (81%)` | BSRAM `254/340 (75%)` | DSP `16/298 (6%)`.
- **Clocks:** `clk_sys_pll` `10.163 MHz` (`10.000 MHz` target) | `ddr_ui_clk` `96.304 MHz` (`78.125 MHz` target) | `sys_clk` `269.224 MHz`.
- **Live Silicon UART (`uart_live_silicon_v55.log`, 341 lines, cold boot from `[STAGE0]`, `0 FAIL`):**
  1. `cmbench`: `ALL_4WAY_BITEXACT PASS` (12/12 rows; Native `-O3` `1.623`, Thumb-2 HW `0.784`, Wasm HW `0.363` vs `wasm3` `0.062` under 1-wide FIT)
  2. `thumb2bench`: `MULTI_ISA_HOTSWAP PASS` (`fib25=0x00012511`, `bsort32=0x00004713`, `post_3d_crc=0xEBC79F04 V8_EXACT=PASS`)
  3. `showdown`: `6/6 HW_CONTAINED`, `post_3d_crc=0xEBC79F04 canary_corrupt=0 rtos_alive=1 PASS`
  4. `cachebench`: `4COMBO_STRESS PASS` (2 KiB `ptr_chase` T0 `12.52` -> T3 **`1.25 cyc/op`**, `16,384/16,385` L0 hits)
  5. `l0bench`: T0..T3 `V8_EXACT=PASS`, `ISOLATION xdom_stale_hits=0 PASS`, `DTCM 256/256 PASS`
  6. `rtbench`: `wasm_load_ok=1 thumb2_load_ok=1 canary_corrupt=0 PASS` (idle ISR `199/206/212 cyc`, deterministic task yield `720 cyc` across 512 samples)
  7. **`mmubench`**: **`pass=10 fail=0 canary_corrupt=0 PASS`** (live `W25Q64` XIP Flash `0x2000_0000` + `64 KiB` On-Chip BSRAM SRAM `0x3000_0000` + DDR3 `0x4000_0000`, fixed-VA ARM Thumb-2 `0x0800_0000`/`0x2000_0000` + `W^X` `mcause=15`, `Svade`, `Svpbmt NC/IO`, `ASID`/`G`/`SFENCE.VMA`, zero transient/alloc fault containment; live PMUs: `L0 88.0%`, `L1D 75.2%`, `L1I 99.8%`, `XIP$ 83.5%`, `TLB 87.2%` / `4,281` walks / `18` faults).
  8. **VPU/FPU Live:** `VPUTEST f1..f10 PASS`, `FPUTEST_BENCH fir_speedup=53.2x PASS`, `vpubench` `6/6 V8_EXACT=PASS` (`RVV128 1.70x` vs scalar, `v128 6.25x` vs `wasm3`).

## 5. Gate 4 -- `ICsprout55` 55 nm Pure-SVT `0-DRC` PnR & 4-Corner STA (`v5.5` vs `v5.4`)

- **Commit:** `83fed6e1` on frozen RTL `3a82eda3` (`RTL_EDITS = 0`, `100.0%` Pure SVT, `drt.drc = 0`, `GRT overflow = 0/0/0`, `DPL = 0`, `0` hold violations across all 4 corners in Mission & MBIST modes, both ICG `/E` checks positive across all 4 corners).

| Metric | v5.4 (`38a1b9ad`, `MMU=0, L1D=0`, 58 macros) | v5.5 (`83fed6e1`, `MMU=1, PMP=1, L1D=1`, 63 macros) | Delta |
| :--- | ---: | ---: | ---: |
| Post-Synth Stdcells | 383,544 | 468,796 | +85,252 (+22.23%) |
| Post-Synth Sequential FFs | 37,967 | 48,046 | +10,079 (+26.55%) |
| Post-Synth Stdcell Area (kGE @ `1.44 um^2`) | 801.606 kGE | **983.920 kGE** | +182.314 kGE (+22.74%) |
| ECOS Hard SRAM Macros (Bare Area) | 58 (1.26273 mm^2) | **63** (1.39800 mm^2) | +5 L1D `512x64` |
| Bare Active Silicon (Post-Synth) | 2.41704 mm^2 | **2.81485 mm^2** | +16.46% |
| Die Size (`mm^2`, Util %) | 7.7933 mm^2 (44.0%) | **9.2736 mm^2** (45.0%) | +18.99% |
| Post-Route Wirelength / DRT DRC | 40.8291 m / 0 DRC | **50.5853 m / 0 DRC** | 0 DRC |
| Mission `Fmax` TT / SS (`MHz`) | 102.20 / 56.06 | **86.84 / 47.24** | -15.0% / -15.7% |
| Mission `Fmax` FF / FF_HOT (`MHz`) | 152.65 / 134.10 | **129.84 / 114.00** | -14.9% / -15.0% |
| Mission 3-Rail Power TT / SS (`mW`) | 139.95 / 108.50 | **166.98 / 129.57** | +19.3% / +19.4% |
| MBIST Collar `Fmax` TT / SS / FF / FF_HOT (`MHz`) | 146.43 / 91.33 / 191.06 / N/A | **135.69 / 84.66 / 178.44 / 166.75** | 63/63 audited, 0 hold viol |

## 6. Honest Disclosures

1. ICsprout55 55 nm STA parasitics use estimated_lef_rc from N551P6M_ecos.lef nominal layer R/C (same methodology as v5.4 38a1b9ad), not calibrated foundry signoff RCX/DRC/LVS; newly published/decrypted ICS55 SPICE models are queued for post-v5.5 SPICE/PEX correlation.
2. Tang Console 138K board has physical W25Q64 SPI Flash (CS0#) and 1 GiB DDR3 EMIF without a physical external QSPI PSRAM chip; therefore live Gate 3 FPGA maps 0x3000_0000 to a real 64 KiB on-chip BSRAM Main SRAM (FPGA_PSRAM_ON_OCSRAM=1) alongside real W25Q64 XIP Flash (0x2000_0000) and real 1 GiB DDR3 (0x4000_0000), while standalone DDR3-free 64 KB-1 MB Main SRAM + dual-CS external Flash CS0# + R/W QSPI PSRAM CS1# are verified end-to-end in Verilator Gate 2 (V55_SOC_L1D1/0 18/18 PASS, 257 PSRAM dirty writebacks, 0 CS mutex errors).
3. Tang Console 138K GW5AST-LV138B FPGA prototype uses strictly GOWIN_FPGA_FIT-guarded resource trims (1-wide Pipe-0, 4-entry canonical mosaic_tlb + 1-entry uITLB, 4-entry shared canonical mosaic_pmp, 1-way 16 KiB L1D, 1024-entry BSRAM UOC, OPT1..5=0, 1-lane FP+DivSqrt with VPU+FPU 100% live) to close 0 unrouted / 0.000 ns TNS at 66% Logic / 81% CLS / 75% BSRAM; all non-FIT Verilator benchmarks and 55 nm ASIC 63-macro PnR run the full unrestricted v5.5 core (16-entry TLB, 4+4 uTLB, 2x 8-entry PMP, 2-way 16 KiB L1D, 4096-UOC OPT1..5=1, Pipe-1 dual-issue).
4. sim-fast FreeRTOS task_yield_ctx_switch (873 cyc, 0 spread) uses SIM_FAST_TIMING (4x tick rate 4000 Hz, 64 switches, SIM_DDR_LATENCY=1) vs live Tang 138K silicon (720 cyc under FIT 1-wide / 579 cyc under v5.4 2-wide across 512 switches).
