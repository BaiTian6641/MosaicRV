# MosaicRV W1.5 Lake Wingra v5.7 (`Chimera-Nano v3.2`) Architecture & Verification Summary

**W1.5 (`Lake Wingra` v5.7)** upgrades MosaicRV's compact IoT/edge MCU-class processor track on branch **`feat/w15-v5.7-chimera-nano-v32`** from the legacy v5.6 16-bank SRAM / `1024-UOC` frontend to the unified **`Chimera-Nano v3.2`** programmable multi-ISA & post-silicon errata-patching frontend (`CHIMERA_V32_NANO_EN = 1` default, `11/11` shared RTL files 0-byte identical with `feat/chimera-v32-unified`).

All verification, formal, and synthesis numbers in Sections 2 through 4 are verbatim measured receipts from `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/v32_nano/w15_v57_full_signoff.json` (`all_gates_pass = true`). Physical 55 nm ASIC PnR and live FPGA bitstream metrics from the prior v5.5/v5.6 frozen track are strictly labeled as inherited historical baselines in Section 5.

---

## 1. Architectural Highlights

- **Strict MCU ISA Profile (`FP64_INSNS == 0`):** `RV64IMACBF + Zba/Zbb/Zbc/Zbs + Zicond` with **no RV64D FP64 extension**. Bare-metal firmware compiles strictly with `-mabi=lp64` (`FW_LP64_FP64_INSNS = 0`), and guest FP64 operations (`SOFT_FP64_BAILOUT`) route cleanly through `BAILOUT_HELPER` to software FP64 routines before returning via `CHIMERA.RESUME` (`hw_fp64_insns_seen = 0`, formally proved over all `2^112` uop encodings).
- **Unified `Chimera-Nano v3.2` Frontend (`R01 == 0`):** Instantiates the shared `mosaic_chimera_v32_fe_top` (`11/11` files 0-byte identical with `wt_chimera_v32/rtl/core/chimera/`) via `mcu_chimera_v32_nano_wrap` and `mcu_chimera_fe` with:
  - Parameterizable Nano UOC (`UOC_KB` in `{0, 4, 8, 16}`, default `8`) tagged with `{asid[7:0], pack_id[7:0]}` and physical code-page bloom tracking (`ibuf_pa0_o`) so `Sv39` container switches retain warm UOC hits without spurious full flushes (`CN-P1-07`), invalidating strictly on `SFENCE.VMA`, `FENCE.I`, `patch_epoch` bumps, `INVALIDATE`, or exact physical-page SMC writes.
  - `16 B` streaming `XIP_SBUF` guest fetch path from `mcu_if_stage` `IBUF` (eliminating single-byte Wishbone fetch loops, closing `CN-P1-02`).
  - Hardware-enforced 3-layer guest sandbox (`66-bit` signed/unsigned `I08` linear-memory AGU -> `Sv39` Micro-MMU -> `PMP`), dynamic tag/overflow guards (`TAG_CFG0..3`), `Shape Micro-IC` with NaN-box pointer unboxing, and hardware `ToS` register-cache spill/fill with `CSR_CHIM_SP_BOUND` overflow trapping (`mcause = 24`).
  - Zero hardcoded guest ISA opcodes (`R01 == 0` across all RTL and `pnr/` override trees); all 5 MCU-targeted signed `"CP32"` CRC-32C packs (`ebpf_v32`, `mpy_v6_v32`, `quickjs_bc_v32`, `wasm2_v32`, `thumb2_v32`) plus `rv64_errata_patch_v32` load dynamically via M-mode CSRs.
- **Zero-BSRAM Hybrid-Free Register File (`-99.45%` RF SRAM):** Retires the legacy 16-bank `48.000 KiB` (`24` GW5A `SDPX9B` BSRAMs / `RF_Cold_512x64` ASIC macro) guest register file in `mcu_id_rf_stage`, keeping only Bank-0 `32 x 64b` architectural GPRs plus `2 x 64b` private `e8/e9` micro-scratch FFs (`0.266 KiB`, **`0` GW5A RF BSRAMs**).
- **Post-Silicon `Slot-0 Hook CAM v3.2`:** Intercepts native RV64 instructions directly in `mcu_core_top` for:
  - `ACT_INLINE_UCODE` (`1..8` replacement uops using private `e8/e9` scratch, exact `minstret += 1` on `mlast`, `0` trap overhead, mid-sequence `CORE_WAIT_MD` IRQ preemption in `1` HW cycle with exact restartable `CSR_CHIM_USTATE.upc[3:0]`), and
  - `ACT_MILLI_TRAP` (non-wrapping `16 KiB` Millicode jump preserving caller privilege), guarded by M-only `V32_XCMD_LOCK_PATCH` (`sticky_lock`).
- **Compact `4`-CSR (`32 B`) FreeRTOS Context Switch:** `fw/rtos/freertos_risc_v_chip_specific_extensions.h` saves/restores strictly `0x7C0` (`CSR_CHIM_MODE`, including bit `48` `chim_bailout_active_q` to preserve `saved_pack_id` across async IRQs inside native `BAILOUT_HELPER` C handlers), `0x7C7` (`CSR_CHIM_USTATE`), `0x7C8` (`CSR_CHIM_SP_BOUND`), and `0x7C9` (`CSR_CHIM_VM_CTX`), with `mscratch` kernel-SP discipline preventing host ISR frames from colliding with guest ToS stacks.
- **Preserved v5.5/v5.6 Core & Memory Subsystem:** Full 1.5-issue Pipe-0/Pipe-1 native execution, `32 KiB` L1I + 9-BSRAM BPU, `Sv39` Micro-MMU (`Svade` + `Svpbmt` + `PMP`), `16 KiB` write-through L1D, `2+2 KiB` `Tile-L0`/DTCM, dual-CS XIP Flash/PSRAM, and hardware External Write-DMA (`M3`) snoop coherence remain 100% intact.

```mermaid
flowchart LR
    subgraph W15V57["W1.5 Lake Wingra v5.7 Core (feat/w15-v5.7-chimera-nano-v32)"]
        XIP["Dual-CS XIP Flash/PSRAM + 32 KiB XIP$"]
        L1I["mcu_if_stage (32 KiB L1I + 16B IBUF + ibuf_pa0_o)"]
        FE["mcu_chimera_fe + mcu_chimera_v32_nano_wrap (R01 == 0, UOC_KB = 0/4/8/16, Slot-0 Hook CAM)"]
        RF["mcu_id_rf_stage (32x64b GPR + 2x64b e8/e9 FFs, 0 RF BSRAMs)"]
        PIPE["1.5-Issue RV64IMACBF+B+Zicond (NO FP64) + Sv39 uMMU + PMP + 66b I08"]
        MEM["16 KiB WT L1D + 4 KiB Tile-L0/DTCM"]
    end
    M3["External Write-DMA (M3) Hardware Snoop Bus"] -->|"Exact Line Invalidate + Fill-Race Squash"| MEM
    XIP --> L1I
    L1I --> FE
    L1I --> RF
    FE --> RF
    RF --> PIPE
    PIPE --> MEM
```

---

## 2. Gate 1 & Gate 2 Verification Receipts (Verilator Simulation)

Receipt file: `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/v32_nano/w15_v57_full_signoff.json`.

### A. Gate 1: Full `mcu_core_top` + Wrapper Nano v3.2 Matrix (`267/267 PASS, 0 FAIL`)

| Suite / SKU | Scope | Checks | Cycles | Trace Hash / Key Measured Metrics |
| :--- | :--- | :---: | :---: | :--- |
| **`tb_w15_v57_full_core` (`UOC_KB=0`)** | Full `mcu_core_top` (`MMU_EN=1, PMP_EN=1, L1D=1`) Tests 1A..1E | **`58/58 PASS`** | `67,165` | `0xd60f22df64847e9d`; `sv39_asid_warm_uoc_hits_delta=0`; `hw_fp64_insns_seen=0` |
| **`tb_w15_v57_full_core` (`UOC_KB=8`)** | Full `mcu_core_top` (`MMU_EN=1, PMP_EN=1, L1D=1`) Tests 1A..1E | **`58/58 PASS`** | `67,015` | `0x9493efd7f9e88a80`; **`sv39_asid_warm_uoc_hits_delta=12`**; `hw_fp64_insns_seen=0` |
| **`tb_w15_v57_full_core` (`UOC_KB=16`)** | Full `mcu_core_top` (`MMU_EN=1, PMP_EN=1, L1D=1`) Tests 1A..1E | **`58/58 PASS`** | `67,015` | `0x9493efd7f9e88a80`; **`sv39_asid_warm_uoc_hits_delta=12`**; `hw_fp64_insns_seen=0` |
| **`tb_w15_nano_v32` (`UOC_KB=0/8/16`)** | Wrapper `mcu_chimera_v32_nano_wrap` (3 SKUs) | **`93/93 PASS`** (`31` each) | `11,225` (`3,741`/`3,742`/`3,742`) | `hook_irq_preempt=2c`, `xip_safepoint_fire=5c`, `drain=8c`, `pmu_fp64_rewrites=13`, `0` HW FP64 |
| **Gate 1 Combined Total** | `6` suites + LP64 FW build (`-mabi=lp64`) | **`267/267 PASS`** | **`212,420`** | **`FW_LP64_FP64_INSNS=0`**, **`hw_fp64_insns_seen=0`**, `0` TB warnings |

Key end-to-end capabilities proved inside real `mcu_core_top` (`Tests 1A..1E`):
- **Test 1A (`13/13`):** Native RV64IMACBF + `Sv39` + `Svpbmt` NC bypass + `PMP` deny (`mcause=5`, `0` AXI AR, `0` leak) + `M3` hardware snoop invalidation.
- **Test 1B (`11/11`):** Live `"CP32"` `rv64_errata_patch_v32` Hook 0 `DIVW` `ACT_INLINE_UCODE` (`-100/7 == -14`, exact `minstret += 1`, GPRs preserved), Hook 1 `ACT_MILLI_TRAP` in U-mode, mid-`CORE_WAIT_MD` Hook IRQ HW preemption in **`1` cycle** (`10` cycles to first SW ISR insn, captured `CSR_CHIM_USTATE.upc[3:0] = 2`, exact post-`mret` `1000000/13 == 76923` & `76923/13 == 5917`), U-mode CSR write rejection (`mcause=2`), and sticky `V32_XCMD_LOCK_PATCH` rejecting post-lock `STAGE` and `INVALIDATE`.
- **Test 1C (`16/16`):** All 5 signed `"CP32"` packs executing end-to-end inside `mcu_core_top`: `ebpf_v32` (XDP checksum via signed `[R10-8]` I08, `R0(x14)` preserved across `BAILOUT_HELPER` ABI `a0..a3`, async timer IRQ inside native `BAILOUT_HELPER` before `CHIMERA.RESUME`, 16B `LD_IMM64`, RV64A `AMOADD.D`, `ALU32` zero-extension), `mpy_v6_v32` (`TAG_CFG0` SMI fast path + `TRUE_DIVIDE` `SOFT_FP64_BAILOUT` + `CHIMERA.RESUME`), `quickjs_bc_v32` (NaN-box `INT32_MAX+1` overflow bailout + Shape `Micro-IC` cold miss -> fill -> HW hit loading `9876`), `wasm2_v32` (8-deep ToS spill/fill `sum(1..8) == 36` + `CSR_CHIM_SP_BOUND` trapping `mcause = 24`), and `thumb2_v32` (100% Pack-driven `0xBF` `IT NE` + `MOVW` + `BL` J1/J2 + `BX LR` == `0x1249`).
- **Test 1D (`5/5`):** 2-ASID `Sv39` 4-CSR (`32 B`) FreeRTOS context switch at identical VA (`ASID=1` `10+20==30`, `ASID=2` `100+23==123`), `CN-P1-07` retaining **`12` warm `ASID=1` UOC hits** across `ASID=2` execution (`UOC_KB=8/16`), and `SFENCE.VMA + FENCE.I` invalidation observing patched code (`42+20==62`).
- **Test 1E (`12/12`):** Slow-XIP (`wait=4`) eBPF backward-branch loop preempted by timer IRQ in **`5` cycles** (`<= 8c`), plus 3-layer sandbox (`I08` signed underflow `mcause=20` with `0` PTW walks -> `Sv39` unmapped page `mcause=13` with `0` Tile-L0 allocs -> `PMP` deny `mcause=5` with `0` AXI AR; `0` transient data leak on all 3 layers).

### B. Gate 2: Existing W1.5 Regressions on Frozen v5.7 RTL (`0` Regressions)

| Regression Gate | Measured Result | Scope Disclosure |
| :--- | :--- | :--- |
| **`make lint`** | **`5/5` SoC configs PASS** (`0` warnings/errors) | Plus Verilator `-Wall` 6/6 (`UOC_KB={0,4,8,16}`, `GOWIN_FPGA_FIT`, `ASIC_CORE_RTL`) and `slang --single-unit --std 1800-2017 -Werror` 3/3 (`0` waivers). |
| **`sim_v55_if_{fpga,asic}`** | **`4/4` FPGA & `4/4` ASIC PASS** | Direct `mcu_if_stage` (`P1-NEW-1`) unit parity. |
| **`sim_v55` `bare-latency`** | **`5/5` `fpga_byp`, `5/5` `fpga_full`, `5/5` `asic_full` PASS** | Exact 3-way parity: `BARE_HOT_L0_CYC = 267`, `BARE_ALU_CYC = 311`. |
| **`sim_v55` `mmu-full`** | **`40/40` FPGA & `40/40` ASIC PASS** (`0` native/Sv39/PMP/L1D regressions) | `18` legacy v5.6 128B CRF subtests fail identically on FPGA & ASIC (deprecated v5.6 loader removed in v5.7). |
| **`sim_v55_asic_full --mode=mbist63`** | **`29/29` active ECOS hard-SRAM macros PASS bit-exact** | `9` I-Cache + `5` L1D + `6` BPU + `1` VPU + `8` Tile-L0 pass March R/W; `16` deleted legacy v5.6 RF/FE/UOC macros read `0` as intentionally removed in v5.7. |
| **`sim-v55-sram-xip`** | **`7/7` binaries, `42/42` PASS (`0` FAIL)** | `sram64/256/1024`, `sram64_asic` (`16` ECOS MBIST macros), `xip_psram`, `hub_p0/p1`. |
| **`sim-v56-dma-coherence`** | **`0` actual DMA stale words, `0` B-order violations** (`L1D=1` & `L1D=0`) | `300`/`240` randomized Bare/Sv39-PMA/Sv39-NC rounds, `48,804` words, `3,202` M3 bursts, **`9,030/9,030` exact snoops**, `1,502` fill races; reported `0x8000` (`32768`) is solely Phase 0's deprecated v5.6 CRF bit (`fw_v56_dma_coherence.c:287`). |
| **Existing Formal Suites** | **`59/59` SBY tasks `rc=0`** (`30` proofs/covers + `29` mutants KILLED) | `formal-w15-a0` (`36/36`: 19 pass + 17 mutants), `formal-v56-snoop` (`11/11`: 5 + 6), `formal-v55-mmu` (`12/12`: 6 + 6). |

Two P0 bugs were caught and closed during full-core and ASIC verification: **`P0-W2-W15-HKIRQ`** (`rtl/mcu_core/mcu_chimera_fe.sv` saving/exporting `hk_next_upc_q` on mid-`CORE_WAIT_MD` hook IRQ) and **`P0-W2-W15-ASIC-RST`** (`pnr/icsprout55_v5_asic/rtl_asic_overrides/w4_tile_l0_data_ics55.sv:35` removing `= 1'b0` default on `rst_i`).

---

## 3. Gate 3: R01 Governance & Formal Verification

- **`R01 == 0` Governance:** `tools/chimera/isa_oracles.py --check-r01` (**`66/66`** Chimera/W1.5 RTL files clean, `0` violations, 0-byte identical with `wt_chimera_v32`) + local `rtl/` & `pnr/` regex scan (**`71/71`** files clean, `0` violations).
- **Shared RTL Sync:** `11/11` files in `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/rtl/chimera_v32/*.sv` are 0-byte identical with `wt_chimera_v32/rtl/core/chimera/`.
- **New `verify/formal_w15_v57_nano/w15_nano_v32_wrap.sby` (`7/7 PASS`):**
  - `prove_i08_signed_unsigned` + `cover_i08_signed_unsigned` (66-bit signed/unsigned `I08` bounds safety),
  - `prove_fp64_e8e9_all_uops` + `cover_fp64_e8e9_all_uops` (universal proof over all `2^112` uops: `0` RV64D FP64 instructions emitted and strict `e8/e9` bank isolation),
  - `prove_warm_clk_and_pmu` (k-induction on clock-gate & PMU accounting),
  - `bmc_wrap_live_e2e` + `cover_wrap_live_e2e` (live wrapper end-to-end properties).
- **Combined W1.5 Formal Total:** **`66/66` SBY tasks `rc=0`** (`37` proofs/covers PASS + `29` mutants KILLED).

---

## 4. Gate 3: Real Yosys Synthesis PPA & SRAM Reduction Receipts

Flow: Yosys `read_slang` (`--std 1800-2017 -DSYNTHESIS`) generic techmap + `stat` (`9/9` runs: **`0` latches**, **`0` `$div/$mod`**), plus Gowin `synth_gowin -family gw5a` RF BSRAM proof.

| Module / Configuration | Techmapped Comb Cells | FF Cells | `$mem_v2` Arrays | Total SRAM (`KiB`) | Delta vs Legacy (`CHIMERA_V32_NANO_EN=0`) |
| :--- | ---: | ---: | ---: | ---: | :--- |
| **`mcu_id_rf_stage` (`NANO_EN=0`, Legacy 16-Bank)** | `28,071` | `1,996` | `16` (`24` GW5A `SDPX9B`) | `48.000` | Baseline (`49,152 B`) |
| **`mcu_id_rf_stage` (`NANO_EN=1`, v5.7 Bank-0 + `e8/e9`)** | `29,809` | `1,018` | `2` (**`0` GW5A BSRAMs**) | **`0.266`** | **`-47.734 KiB` (`-99.45%` RF SRAM, `-24` GW5A BSRAMs)** |
| **`mcu_chimera_v32_nano_wrap` (`UOC_KB=0, OUT_W=1`)** | `491,593` | `12,533` | `21` | `6.308` | Wrapper standalone (`6,459 B`) |
| **`mcu_chimera_v32_nano_wrap` (`UOC_KB=8, OUT_W=1`)** | `505,504` | `13,077` | `29` | `20.308` | Wrapper standalone (`20,795 B`) |
| **`mcu_chimera_v32_nano_wrap` (`UOC_KB=16, OUT_W=1`)** | `508,605` | `13,589` | `29` | `34.308` | Wrapper standalone (`35,131 B`) |
| **`mcu_core_top` (`NANO_EN=0`, Legacy Baseline)** | `1,321,912` | `28,899` | `168` (`179` arrays) | `133.579` | Baseline (`136,784 B`) |
| **`mcu_core_top` (`NANO_EN=1, UOC_KB=0`)** | `1,491,526` | `34,393` | `146` (`157` arrays) | **`71.844`** | **`-61.735 KiB` (`-46.22%` total core SRAM)**, `-22` `$mem_v2` |
| **`mcu_core_top` (`NANO_EN=1, UOC_KB=8`, Default)** | `1,507,655` | `34,971` | `154` (`165` arrays) | **`85.844`** | **`-47.735 KiB` (`-35.74%` total core SRAM)**, `-14` `$mem_v2` |
| **`mcu_core_top` (`NANO_EN=1, UOC_KB=16`)** | `1,510,756` | `35,483` | `154` (`165` arrays) | **`99.844`** | **`-33.735 KiB` (`-25.25%` total core SRAM)**, `-14` `$mem_v2` |

Gowin `GW5AST-LV138` (`synth_gowin -family gw5a -top mcu_id_rf_stage`) confirms **`0` BSRAMs** (`3,187` DFFs, `24,847` LUT/MUX cells) under `CHIMERA_V32_NANO_EN=1` versus **`24` `SDPX9B` BSRAMs** (`1,604` DFFs, `12,403` LUT/MUX cells) under `CHIMERA_V32_NANO_EN=0`.

---

## 5. Inherited Physical Baselines & Future Work Scope Disclosure

- **Inherited Frozen Physical Baselines (Prior v5.5/v5.6 Track — NOT v5.7 Post-PnR Measurements):**
  - 55 nm `ICsprout55` ASIC PnR (`feat/w15-v5.5-gate4-ics55-pnr @ 83fed6e1`): `0` DRC violations, `63/63` ECOS hard SRAM macros, `9.27 mm^2` die, `86.84 MHz` TT reg2reg (`0` hold violations across 4 corners).
  - Sipeed Tang Console 138K (`GW5AST-LV138B`, `feat/w15-v5.5-gate3-fpga @ 1d128d6d`): live silicon `0` unrouted nets, `0.000 ns` Setup/Hold TNS.
  - Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`, `tools/vcu1525_pcie_bench/`): reusable PCIe Gen3 x4 XDMA + JTAG-AXI + `SYSMONE4` dual-layer thermal guard bench.
- **Future Work (Next Physical Implementation Wave):** Re-running full 55 nm `ICsprout55` OpenROAD PnR/4-corner STA on v5.7 `mcu_core_top` (retiring the 16 deleted legacy SRAM macros from floorplan), Gowin EDA bitstream PnR on Tang Console 138K (`tang_console_138k_demo.gprj` already updated for v5.7 RTL), and live VCU1525 PCIe bring-up of v5.7.
