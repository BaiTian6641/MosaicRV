# MosaicRV — Elastic RVA23S64 Out-of-Order RISC-V Processor & Hardware WebAssembly Architecture

**MosaicRV** (*Mosaic Processor for RISC-V*) is an open, single-source, parameterized 64-bit out-of-order **RVA23U64 + RVA23S64** RISC-V processor family featuring **mandatory RVV 1.0 (`VLEN=128`)**, native **`Zacas`/`Zabha`/`Zalasr`** atomics, formally proved **dynamic per-hart `Ztso`** snoop-violation replay, and **Project Chimera v2** — a strictly `R01`-compliant inline programmable frontend delivering **hardware WebAssembly (Wasm) acceleration** with **0% native RVA23 overhead**.

Its flagship standalone IP product package, **`W4-Chimera-MPU` (`MR-MPU-H`)**, ships under [`products/w4_chimera_mpu/`](products/w4_chimera_mpu/README.md) with zero duplicated core RTL, three formally proved 64-bit SoC bus tops (**AMBA AXI4**, **TileLink TL-UH/TL-C**, **Wishbone B4 Pipelined**), five foundry process-node integration packs, **`16/16` 0-DRC & 0-Hold (`>= +0.174 ns`) 130nm OpenROAD P&R macros** (`Sky130HD` `149.8–152.3 MHz` & `IHP SG13G2` `205.8–212.0 MHz`, including standalone per-bus AXI4/TileLink/Wishbone variants), and a **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`)** bare-metal UART + Hardware Wasm FPGA SoC.

> **Honesty & Attribution Boundary ([`docs/validation-plan.md`](docs/validation-plan.md) §10.3):**
> - **Directly Measured Evidence (Waves 1–14C):** All performance metrics (`ZERO QEMU`, Spike-golden functional & exact `timed_instret` verification), Verilator `5.052` `-Wall` + `slang-tidy` lint gates, SymbiYosys (`sby` + `z3`/`abc pdr`) formal proofs & mutant kills (`32/32` SBY tasks, `5/5` formal + `13/13` rename mutants KILLED), native `yosys 0.69` (`read_slang`) + OpenROAD (`openroad/orfs:latest`) STA/power & **`16/16` `0`-DRC / `0`-Hold** 130nm OpenRCX post-route P&R macros, live AXI4/Wishbone ELF boots, and Gowin GW5A FPGA synthesis numbers below are directly measured on this repository.
> - **Engineering Targets & Scope Limits:** Advanced-node clocks (`28/12nm`, `5/3nm` analytical `24 FO4`), dashed roadmap profiles (`MR-MCU-1/2`, `MR-S-DCLS`, `MR-RT4-POD`, `MR-B4`, `MR-K`, `MR-X`), and Wave 15–16 targets are engineering projections — not measured tapeout silicon. Hardened 130nm P&R packages cover the unified bus-exposing `w4_chimera_mpu_bus_macro`, all 3 standalone per-bus product variants (`AXI4`, `TileLink`, `Wishbone`), and 4 sub-macros (`16/16` macros), not a full-core 64 KiB SRAM GDSII tapeout. External FPGA bitstream tools (`nextpnr-himbaechel`, `gowin_pack`, `openFPGALoader`) are documented as external host commands. No commercial foundry signoff or functional-safety certification (SIL/ASIL) is claimed from RTL alone.

---

## Architecture Overview

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](products/w4_chimera_mpu/diagrams/w4_chimera_mpu_architecture.svg)

---

## 1. Core Highlights (`W4-Chimera-MPU` / `MR-MPU-H`)

| Subsystem | Implemented & Verified Architecture (`rtl/core/`, `products/w4_chimera_mpu/`) | Key Measured Wave 13A–14C Proof |
| :--- | :--- | :--- |
| **Full RVA23 ISA** | `RVA23U64` + `RVA23S64` (`RV64IMAFDCBV` + `Zba`/`Zbb`/`Zbs`/`Zbc`/`Zbkb`/`Zbkx`/`Zicond`/`Zfa`/`Zfh`/`Zfbfmin`/`Zvfhmin`/`Zvbb`/`Zve64d`/`Zcb`/`Zcmop`/`Zimop`/`Zicbom`/`Zicbop`/`Zicboz`/`Zicclsm`/`Zawrs`/`Zkt`/`Zvkt` + `Sv39`/`Sv39x4`/`Svade`/`Svpbmt`/`Svinval`/`Svnapot` + `Supm`/`Ssnpm`/`Smnpm`) | `3/3` compiled RVA23/RVV ELFs booted live over AXI4 (`tohost=1`, exact Spike `.signature`, `0` proto errs) |
| **Atomics & Dynamic `Ztso`** | Full native **`Zacas`** (`amocas.{b,h,w,d}` + **128-bit `amocas.q`**), **`Zabha`** (byte/half AMOs), **`Zalasr`** (`.aq`/`.rl` w/ O(1) `rob_st_aq_cnt_q` barrier), dynamic M-mode WARL CSR `0x7C1` (`mcfg_ztso`, reset `0` = `0%` RVWMO overhead) + `mosaic_ztso_snoop` replay | `ztso_lq_snoop.sby` (`4/4` PASS, mutant KILLED); `zacas_atomicity.sby` (`4/4` PASS, mutant KILLED); `7/7` `amocas.q` scenarios PASS on `p3` & `W4-MCU` dual-mem (`10.43 kGE @ 744 MHz` N45) |
| **Frontend & OoO Core** | `64 KiB` `1RW` L1I + single shared TAGE/BTB/SRAS/FTQ BPU (`ENABLE_PRED=0` dedup), 4-wide hardwired decoder + Peek-8→Emit-4 Dual-Dest fusion, O(1) Rename w/ **True RAT Zero-Idiom & Move-Elimination** (`0` extra FFs), `256`-ent **Store-Set MDP**, `128`-ent FTQ-ROB, Split `2×16`/`2×24` reset-free Tag-Only IQ, `160`/`192`-ent `8`-bank `1RW` PRF, `0`-`$mod` WB Arbiter | Zero-BB `W4-MPU` RTLIL cells **`2.50M → 649k–723k`** (`-73%`); **`13/13` rename mutants KILLED**; `W4-MPU` **`8.98–9.07 CM/MHz`**; `W8` **`10.11 CM/MHz`** |
| **Shared Execution & VPU** | `4×` shared ALU (`7.75 kGE`), `2×` `64×16` Radix-4 Booth-CSA MulDiv (`0` `$mul`), `1–2×` Unified `II=1` FMA FPU (`3`-stg scalar / **`6`-stg Deep `451.1 MHz` N45** VPU mode, `$mul 10→1`), mandatory **`mosaic_vpu_pipe128`** (`1×128b` STD / `2×128b` N1 4-stage `II=1` RVV 1.0 + Wasm `v128`, `2× mosaic_fpu`/lane + reset-free `2R1W` VRF) | FPU **`-88.7%`** (`451.1 MHz` Deep N45 / `100.4 MHz` Sky130); VPU **`408.3 / 398.6 MHz` N45 (`2.55×–2.64×`) & `86.2 / 87.4 MHz` Sky130 (`6.83×` L2!)**, `279/279` L1 & `281/281` L2 PASS at `II=1.00` |
| **Memory & Security** | `2×` AGU (`Smnpm`/`Ssnpm`), Word-Aligned `LQ=32` / `SQ=24–32`, Zero-Wait 4-Bank `16 KiB` `1RW` SRAM Tile-L0 + hybrid Hard-DTCM (`0` CAM), `64 KiB` Dual-Bank `1RW` L1D (non-blocking MSHRs), precomputed 16-ent PMP & Sv39/H-ext MMU | Tile-L0 **`-87.2%`..`-97.5%`** area (`4/4` `tile_l0_security.sby` k-ind PASS); `0` CAMs across all L1I/L1D/L0 |
| **Inline Chimera v2 Wasm** | Strictly `R01`-compliant pipelined programmable frontend (`mosaic_chimera_v2_fe`): `0`-cycle `mode_key==0` RVA23 bypass; signed `wasm_core_v1` pack (`210` opcodes), Tier-1 `256`-ent `1RW` LUT, Tier-2 `32`-ent CAM, Tier-3 `LEB128` `ParseVM` (`I16` WDT), `256`-ent `Chimera-DµC` (`549.1 MHz` N45), `32`-ent `C-Stack`, 4-wide `Stack-RAT` Emitter (`303.8 MHz` N45), **66-bit Wrap-Safe Bounds Guard** | **`14.01×`** geomean vs SW Wasm interp / **`3.78×`** vs in-order stack HW @ **`4.45×` higher `289.9 MHz` N45 FE Fmax = `4.15×` net wall-clock gain vs W14B** (`5/5` bit-exact, `2/2` OOB blocked, `4/4` SBY PASS + mutant KILLED) |
| **Standard SoC Bus Tops** | 64-bit **AMBA AXI4 Master** (`ID_W=4`, LOCK, snoop sideband), **TileLink TL-UH/TL-C** (`A/B/C/D/E`, `B-Probe → Ztso → C-ProbeAck`), **Wishbone B4 Pipelined Master** (`CYC/STB/WE/SEL/LOCK/STALL`) | `10/10` SBY bus tasks PASS (`W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED); **`16/16` 0-DRC & 0-Hold (`>= +0.174 ns`) 130nm P&R macros** (`150–152` Sky130 / `206–212 MHz` IHP) |

---

## 2. Verified Spike-Golden (`ZERO QEMU`) Performance Scaling

All benchmarks below run on live Verilator RTL verified against **Spike-golden** functional signatures, exact frozen `timed_instret` (`307,435` `cm_rva23`, `109,820` `dhry_rva23`, `330,730` `cm_rv64gc`, `110,220` `dhry_rv64gc`, `23,122` `fp_vec`, `299,328` `stress`), and `0` invariant violations ([`wave14c-fmax-closure-perbus-pnr-docs-verification.md`](results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md)):

| Core Tier / SKU | Geometry (`Width / ROB / PRF / LQ / SQ / L1`) | `CoreMark RVA23` (`CM/MHz`) | `CoreMark RV64GC` (`CM/MHz`) | `Dhrystone RVA23` (`DM/MHz`) | `fp_vec` (IPC) | `general_stress` (IPC) | Wave 14C Status (vs W14A) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W2 Eff`** (`MR-EDGE` base) | `2W`, `ROB=64`, `PRF=96`, `1×FPU` | **`5.4217`** | **`5.1503`** | `1.8943` | `0.8140` | **`1.0165`** | Spike-golden PASS (`+1.7%/+1.3%` CM) |
| **`W4-MCU`** (`ROB=64` ref) | `4W`, `ROB=64`, `PRF=128`, `LQ=16/SQ=16`, `32K/32K` | **`8.8555`** | **`8.9623`** | `2.8828` | `0.8590` | `1.1840` | Spike-golden PASS (`+5.5%/+5.5%` CM) |
| **`W4-Chimera-MPU-STD`** (`SQ=24`) | `4W`, `ROB=128`, `PRF=160`, `LQ=32/SQ=24`, `64K/64K` | **`8.9811`** | **`9.0414`** | **`3.3925`** | `0.8579` | `1.2301` | Flagship STD SKU (`+5.4%/+6.0%` CM) |
| **`W4-Chimera-MPU-STD`** (`SQ=32`) | `4W`, `ROB=128`, `PRF=160`, `LQ=32/SQ=32`, `64K/64K` | **`8.9783`** | **`9.0431`** | **`3.3924`** | `0.8579` | `1.2305` | Spike-golden PASS (`+5.3%/+6.0%` CM) |
| **`W4-Chimera-MPU-N1`** (`SQ=32`) | `4W`, `ROB=128`, `PRF=192`, `IQ=2×24`, `2×FPU/VPU` | **`8.9916`** | **`9.0673`** | **`3.3925`** | **`0.9376`** | **`1.2480`** | Flagship N1 SKU (`+5.3%/+5.8%` CM) |
| **`W8`** (`MR-S8` base) | `8W`, `ROB=384`, `PRF=384(16b)`, `64K/64K` | **`9.6273`** | **`10.1122`** | `3.4431` | `0.9604` | `1.2814` | **First tier >10 CM/MHz** (`+5.6%/+6.4%`) |
| **`W10`** (`MR-S10` base) | `10W`, `ROB=512`, `PRF=576(16b)`, `64K/64K` | **`9.5054`** | **`9.9189`** | **`3.4966`** | **`0.9642`** | **`1.6785`** | Spike-golden PASS (`+1.1%/+2.2%` CM) |

- **Live Compiled ELF Execution over Production AMBA AXI4 (`w4_chimera_mpu_axi4_top`, Wave 13C):** `dhrystone_rva23.elf` (`109,820` instret, `45,870` cyc), `coremark_perf_rva23.elf` (`307,435` instret, `122,623` cyc = **`8.1551 CM/MHz`** end-to-end over serialized 64-bit AXI4), and `fp_vec_bench_rv64gcv.elf` (`23,122` instret, `30,141` cyc) all exit `tohost == 1` with exact Spike `.signature` and **`0` AXI4 protocol errors**.

![MosaicRV RVA23-Native Product Spectrum and Scaling](products/w4_chimera_mpu/diagrams/mosaicrv_spectrum_overview.svg)

---

## 3. Project Chimera v2: Hardware WebAssembly (Wasm) Acceleration

![Project Chimera v2 Hardware WebAssembly Pipeline](products/w4_chimera_mpu/diagrams/chimera_v2_wasm_pipeline.svg)

**Zero Hardcoded External ISA Opcodes (`R01`):** Not a single WebAssembly opcode is hardcoded in RTL. All **210** Wasm 1.0 + Sign-Ext + `0xFC` Sat/Bulk + `0xFD` SIMD128 (`v128` → RVV 1.0) + `0xFE` Threads Atomics (`Zacas`/`Zabha`/`Zalasr`/`Ztso`) opcodes are loaded dynamically via the signed [`tools/chimera/packs/wasm_core_v1.json`](tools/chimera/packs/wasm_core_v1.json) pack (`magic=0x43484d34`, `pack_hash=0xd955a8e8`, `crc32=0xf2c19007`, `8,003 B`, `SHA-256` verified by [`tools/chimera/pack_compiler.py`](tools/chimera/pack_compiler.py)).

### Verified 4-Way Paper Evaluation (Wave 14C — [`wave14c-fmax-closure-perbus-pnr-docs-verification.md`](results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) §4.1)

Measured live on Wave 14C pipelined `Vmosaic_chimera_v2_fe` (`289.9 MHz` N45 — **`4.45×`** Wave 14B Fmax!) loaded dynamically from `wasm_core_v1.json`, paired with a matched 4-wide OoO `W4-Chimera-MPU` backend model (`sim/tb/tb_chimera_v2_wasm_bench.cpp`), verified `5/5` bit-exact against pure-Python `WasmRefInterpreter` (`tools/chimera/wasm_benchmarks.py`) with `2/2` intentional linear-memory OOB attacks (`0x10000` & `0xFFFFFFF0 + 0x20` 32-bit wrap-around) blocked in hardware (`0` bytes leaked):

| W3C `.wasm` Benchmark | Native RVA23 Cyc | **W14C Chimera v2 Cyc** | In-Order Stack HW Cyc | SW Wasm Interp Cyc | Wasm-ops / cyc | Native µops / Wasm-op | `DµC` Hit% | Cold Start | **vs SW Interp** | **vs In-Order HW** | `%` Native |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `wasm_coremark_kernel` | `199` | **`954`** | `4,283` | `17,191` | `1.76` | `0.518` | `95.6%` | `28c` | **`18.02×`** | **`4.49×`** | `20.9%` |
| `wasm_dhrystone_kernel` | `167` | **`1,491`** | `3,394` | `13,215` | `0.84` | `0.448` | `94.3%` | `27c` | **`8.86×`** | **`2.28×`** | `11.2%` |
| `wasm_fp_polybench` (`Zfa`) | `167` | **`759`** | `3,025` | `10,843` | `1.31` | `0.513` | `94.4%` | `23c` | **`14.29×`** | **`3.99×`** | `22.0%` |
| `wasm_simd128_matmul` (`v128`) | `184` | **`718`** | `3,310` | `11,563` | `1.39` | `0.610` | `92.1%` | `27c` | **`16.10×`** | **`4.61×`** | `25.6%` |
| `wasm_threads_sandbox` (`Ztso`) | `316` | **`612`** | `2,510` | `9,001` | `1.36` | `0.501` | `93.5%` | `27c` | **`14.71×`** | **`4.10×`** | `51.6%` |
| **GEOMEAN (`5/5` bit-exact)** | — | **@ `4.45×` FE Fmax (`4.15×` net real-time gain!)** | — | — | **`1.30`** | **`0.516`** | — | **`<100 ns`** | **`14.01×`** | **`3.78×`** | **`23.3%`** |

---

## 4. Silicon Physical Results (`Nangate45`, `Sky130HD` & `IHP SG13G2` 0-DRC / 0-Hold P&R)

### 4.1 Real Gate-Level Synthesis & OpenROAD STA Sub-Block Closures (Waves 13A–14C)

Synthesized with native `yosys 0.69+post` + `yosys-slang` (`0` `$mod`, `0` `$div`, `0` `$dlatch`) + OpenROAD (`openroad/orfs:latest`) `repair_design` + STA on **`Nangate45`** (`0.798 µm²`/GE, `500 MHz` / `1.1V`) and **`Sky130HD`** (`3.7536 µm²`/GE, `100 MHz` / `1.8V`):

| Refactored Core / Chimera Block | `Nangate45` Before → **Wave 14C (`Δ%`)** | `N45` Fmax (`MHz`) | `Sky130HD` **Wave 14C (`kGE` / `MHz`)** | Key Structural & High-Fmax Closure |
| :--- | :---: | :---: | :---: | :--- |
| **`mosaic_chimera_v2_fe`** *(Full Wasm FE)* | `295.29` → **`274.89 kGE` (`-6.9%`)** | **`289.9` (`4.45×`!)** | **`277.89` / `64.4`** (`3.44×`) | Pipelined `DuC`/`ParseVM`→`Stack-RAT` + `27.79 KiB` SRAM (`14m`) |
| **`mosaic_chimera_emitter`** *(vs v0.4 `microvm`)* | `755.14` → **`73.94 kGE` (`-90.2%`)** | **`303.8` (`7.6×`!)** | **`75.11` / `66.2`** (`2.40×` W14B) | `4`-wide `Stack-RAT` + 66b Guard + `8 KiB` SRAM; `-18.5%` smaller vs W14A |
| **`mosaic_chimera_cbc`** (`256`-ent `DµC`, `8×` cap) | `125.94`*(32e)* → **`91.49 kGE` (`-27.4%`)** | **`549.1` (`4.39×`!)** | **`87.45` / `123.0`** (`2.54×` W14B) | `188b → 45b` compressed tag + 16-ent `cbc_pg_tbl` + `12.0 KiB` SRAM |
| **`mosaic_vpu_pipe128`** (`L1` 128b / `L2` 256b) | `302.9`→**`334.1`** / `595.1`→**`635.1 kGE`** | **`408.3`** / **`398.6`** (`2.6×`) | **`357.2`/`86.2`** & **`681.2`/`87.4`** (`6.83×` L2!) | 4-stage `II=1` int/mul/shift + Deep-6 FMA; `-92%` vs 8-slot legacy pool |
| **`mosaic_fpu`** (`3`-stg scalar / **`6`-stg Deep VPU**) | `567.31` → **`64.52`** / **`73.90 kGE`** | `267.9` / **`451.1`** (`1.68×`) | **`69.3`/`57.8`** & **`79.5`/`100.4`** (`1.74×`) | `$mul 10→1`, full `Zfa`/`Zfh`/`Zfbfmin`; `-88.7%` scalar area |
| **`mosaic_tile_l0`** (`W4-MCU` `32×4` / `4`-Bank `16K`) | `~1,949` → **`49.42`** / `1,042` → **`132.97 kGE`** | `408.0` / `298.5` | **`50.06`** / **`137.17`** | **`-97.5%` / `-87.2%`**; reset-free `1RW` SRAM + Hard-DTCM, `0` CAM |
| **`mosaic_rename`** (`W1` + Move/Zero-Elim) | `316.8` → **`58.04 kGE` (`-81.7%`)** | **`526.0`** (`10.3×`) | **`57.25` / `128.7`** | True RAT Zero-Idiom & Move-Elim (`+0` FFs, `13/13` mutants KILLED) |
| **`mosaic_amo_unit`** (`+128b amocas.q`) | `9.02` → **`10.43 kGE` (`+1.41 kGE`)** | **`744.0`** | **`11.51` / `114.4`** (`+61.6%`) | Full 128-bit `Zacas` `amocas.q` + `Zabha` + `RV64A` |
| **`mosaic_alu`** / **`mosaic_muldiv`** (`W4-MCU`) | `19.47`→**`7.75`** / `32.53`→**`17.50 kGE`** | **`741.8`** / **`614.6`** | **`8.03` / `162.8`** & **`18.71` / `130.6`** | Shared ALU (`Zbc`/`Zbkb`/`Zbkx`) `-60.2%`; Booth-CSA MulDiv (`0` `$mul`) `-46.2%` |
| **`mosaic_iq`** / **`mosaic_rob`** (`W4-MCU` / `W10`) | `IQ` **`258.7`** / `ROB` **`81.4`** (`W10` `-79.4%`) | **`360.9`** / **`365.8`** | **`268.4` / `75.7`** & **`80.9` / `91.2`** | Tag-only reset-free IQ (`6.3×–11.9×` Fmax); FTQ-indexed ROB (`9.7×–13.1×`) |

### 4.2 Dual 130nm Open-Silicon `16/16` 0-DRC & 0-Hold OpenROAD P&R Product Suite ([`products/w4_chimera_mpu/pnr/README.md`](products/w4_chimera_mpu/pnr/README.md))

All **`16/16`** committed post-route macros (`8` × `Sky130HD` `1.80V` @ `150 MHz` + `8` × `IHP SG13G2` `1.20V` @ `200 MHz`, `12.5 MB < 15 MB`) include real `.def.xz`, post-route stdcell Verilog, OpenRCX SPEF parasitics, explicit 4-edge perimeter bus pins, **`0` TritonRoute DRC violations**, and **`hold_WNS >= +0.174 ns` (0 hold violations across all 16/16 runs)**:

| Hardened Bus-Exposing Macro | PDK (`TT 25°C`) | `kGE` | Die (`µm × µm`) | Area (`mm²`) | DRC | Post-Route `Fmax` | **Hold WNS** | Power (`mW`) | Exposed 4-Edge Pins (W/E/N/S) |
| :--- | :--- | ---: | :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| **`w4_chimera_mpu_bus_macro`** | **Sky130HD** (`1.80V`) | `70.23` | `940.75²` | `0.885` | **`0`** | **`149.8 MHz`** (`+71%`) | **`+0.216 ns`** | `79.90` `@150` | `207 / 346 / 137 / 367` (`1,057`) |
| **`w4_chimera_mpu_bus_macro`** | **IHP SG13G2** (`1.20V`) | `70.87` | `1258.65²` | `1.584` | **`0`** | **`205.8 MHz`** (`+108%`) | **`+0.195 ns`** | `92.30` `@200` | `207 / 346 / 137 / 367` (`1,057`) |
| **`w4_chimera_mpu_variant_axi4`** | Sky130HD / IHP SG13G2 | `39.9` / `42.1` | `693²` / `946²` | `0.481` / `0.895` | **`0`** | **`152.3`** / **`207.9 MHz`** | **`+0.223`** / **`+0.191`** | `39.2` / `53.5` | `245 / 346 / 137 / 115` (`843`) |
| **`w4_chimera_mpu_variant_tilelink`** | Sky130HD / IHP SG13G2 | `42.4` / `44.0` | `709²` / `964²` | `0.503` / `0.930` | **`0`** | **`152.1`** / **`212.0 MHz`** | **`+0.216`** / **`+0.193`** | `43.9` / `57.3` | `245 / 242 / 302 / 115` (`904`) |
| **`w4_chimera_mpu_variant_wishbone`** | Sky130HD / IHP SG13G2 | `39.9` / `42.0` | `669²` / `918²` | `0.447` / `0.842` | **`0`** | **`150.0`** / **`210.1 MHz`** | **`+0.243`** / **`+0.198`** | `40.2` / `52.9` | `245 / 207 / 137 / 115` (`704`) |
| **`w4_chimera_mpu_wishbone_bridge`** | Sky130HD / IHP SG13G2 | `3.36` / `3.74` | `338²` / `394²` | `0.114` / `0.155` | **`0`** | **`363.1`** / **`406.8 MHz`** | **`+0.374`** / **`+0.237`** | `3.63` / `4.68` | `216 / 207 / 157 / 2` (`582`) |
| **`w4_chimera_mpu_axi4_bridge`** | Sky130HD / IHP SG13G2 | `3.53` / `3.56` | `564²` / `427²` | `0.318` / `0.182` | **`0`** | **`364.2`** / **`436.3 MHz`** | **`+0.373`** / **`+0.233`** | `3.83` / `4.86` | `216 / 346 / 157 / 2` (`721`) |
| **`mosaic_ztso_snoop`** (`LQ=16`) | Sky130HD / IHP SG13G2 | `27.1` / `28.3` | `482²` / `723²` | `0.232` / `0.523` | **`0`** | **`115.2`** / **`166.2 MHz`** | **`+0.174`** / **`+0.225`** | `19.5` / `29.7` | `94 / 60 / 67 / 2` (`223`) |
| **`mosaic_chimera_ctrl`** | Sky130HD / IHP SG13G2 | `5.28` / `4.98` | `515²` / `357²` | `0.265` / `0.127` | **`0`** | **`282.1`** / **`325.2 MHz`** | **`+0.365`** / **`+0.227`** | `4.98` / `6.35` | `195 / 289 / 188 / 2` (`674`) |

---

## 5. Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) Bare-Metal FPGA SoC

Packaged under [`products/w4_chimera_mpu/fpga/tang_mega_138k/`](products/w4_chimera_mpu/fpga/tang_mega_138k/README.md) with exact carrier pin constraints (`14/14` UART+BRAM pins + `81/81` DDR3 SSTL15 + `3/3` `INS_LOC`), `115200 8N1` UART, `64 KiB` 1RW BSRAM, `0x4000_0000` 1 GiB DDR3 Wishbone window, Wave 14A Chimera v2 Wasm MMIO, and a self-contained zero-gcc RV64IMAC+Zacas+Ztso monitor firmware (`fw/boot_monitor.py`):

- **Live Full-SoC Verilator Boot (`make -C products/w4_chimera_mpu/fpga/tang_mega_138k sim`, canonical `w4_chimera_mpu_wishbone_top`):** **PASS** — `74,068` cycles (improved from `74,132` via Wave 14C-2 RAT Move-Elimination), `405` serial bytes, `0` framing errors, **`6/6` interactive UART commands (`h`, `i`, `w`, `b`, `z`, `e`)**, `ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK`, `WASM PASS folds=8 oob_trap=1 parse=2`.
- **Real Gowin GW5A Synthesis (`make synth`, `yosys 0.69+post` + `read_slang` + `synth_gowin -family gw5a`, compact core + full 4-wide Chimera v2 Wasm engine):** **PASS (`0` problems)** fitting cleanly inside `GW5AST-LV138FPG676A`:

| `tang138k_soc_top` Resource (`GW5AST-LV138FPG676A`) | Used | Device Capacity | Utilization |
| :--- | ---: | ---: | ---: |
| **LUT4 + ALU** (`64,025` LUT4 + `24,177` ALU) | `88,202` | `138,240` | **`63.80%`** |
| **DFF** | `9,012` | `138,240` | **`6.52%`** |
| **18 Kb BSRAM** (`32` BootROM + `15` Wasm + `4` DDR3 shim) | `51` | `340` | **`15.00%`** |
| **DSP / I/O Pins** | `0` DSP / `14` IO | `298` DSP | **`0.00%` DSP** |

---

## 6. Formal Verification & Negative-Control Ledger

Every core safety, coherence, atomic, Wasm sandbox, and bus protocol invariant is backed by SymbiYosys (`sby` + `z3`/`abc pdr`) proofs AND negative-control mutants proving the assertions catch real defects:

| Verification Suite | Scope & Engines | Measured Result | Negative Control / Mutant Verdict |
| :--- | :--- | :---: | :--- |
| [`formal/chimera_v2_fe_wasm.sby`](formal/chimera_v2_fe_wasm.sby) | Full `mosaic_chimera_v2_fe` (`bmc`, `prove` k-ind, `cover` 8/8, `mode_key==0` bypass, `C-Stack`, 66b Guard) | **`4/4` PASS** | `MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK` **KILLED** (step 14) |
| [`formal/chimera_v2_wasm_sandbox.sby`](formal/chimera_v2_wasm_sandbox.sby) | `mosaic_chimera_emitter` (`Stack-RAT`, 66b wrap-safe linear-mem guard, `I04–I06`) | **`4/4` PASS** | `MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK` **KILLED** |
| [`formal/chimera_invariants.sby`](formal/chimera_invariants.sby) & [`formal/chimera_security.sby`](formal/chimera_security.sby) | `abc pdr` `58/58` Chimera invariants + Z3 k-induction security isolation (`I09/I10/I13/I15/I16`) | **PASS** | `10/10` v0.4 RTL + `22/22` pack compiler negative controls **KILLED/REJECTED** |
| [`formal/ztso_lq_snoop.sby`](formal/ztso_lq_snoop.sby) | Dynamic `Ztso` oldest-violator snoop replay (`bmc`, `prove` k-ind, `cover` 4/4) | **`4/4` PASS** | `MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY` **KILLED** (step 3) |
| [`formal/zacas_atomicity.sby`](formal/zacas_atomicity.sby) | `Zacas` CAS atomicity + exhaustive `Zabha` ALU (`bmc`, `prove` k-ind) | **`4/4` PASS** | `MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP` **KILLED** (step 5) |
| [`formal/tile_l0_security.sby`](formal/tile_l0_security.sby) | 1RW SRAM Tile-L0 cross-hart non-interference (`port1`, `port2`, `banked`, `banked4` k-ind) | **`4/4` PASS** | `9/9` `MOSAIC_L0_MUTANT_*` hooks intact |
| [`formal/coherence_swmr.sby`](formal/coherence_swmr.sby) & [`formal/owner_fsm.sby`](formal/owner_fsm.sby) | SWMR multi-core directory coherence & cluster/lane ownership FSM | **PASS** | Verified in `make check-records` |
| `products/w4_chimera_mpu/verify/*.sby` | AMBA AXI4 (`4/4`), TileLink TL-UH/TL-C (`3/3`), Wishbone B4 (`3/3`) bridges | **`10/10` PASS** | `W4_AXI4_MUTANT_DROP_VALID_HOLD` **KILLED** (step 4) |
| **Rename Negative Controls** | `tools/run_rename_controls.py` (`12/12`) + `MOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE` (Move/Zero-Elim active) | **`13/13` KILLED** | Proves zero RAT/free-list checkpoint leak under move & zero elimination |
| **Static, Policy & Records Gates** | `make PROFILE=p0..p3 lint` + `lint-slang` + `make check-docs` + `make check-records` | **ALL PASS** | **`186` delivered pkgs, `271` cases, `8/8` record controls PASS** |

---

## 7. Quick Start Commands

```bash
# 1. Verify planning contracts, documentation links, and delivery/case records
make check-docs && make check-records

# 2. Lint all SystemVerilog RTL across profiles (p0..p3) + slang-tidy AST hygiene
make PROFILE=p3 lint && make PROFILE=p3 lint-slang

# 3. Run the complete W4-Chimera-MPU formal product verification gate
#    (lint + 10/10 bus SBY proofs + live AXI4/Wishbone boots + Yosys bridge synth)
make -C products/w4_chimera_mpu verify

# 4. Run Chimera v2 pack compiler self-test & verify signed wasm_core_v1.json
python3 tools/chimera/pack_compiler.py --self-test
python3 tools/chimera/pack_compiler.py --pack tools/chimera/packs/wasm_core_v1.json --check-signature --report --verify

# 5. Run W3C WebAssembly reference suite & live Chimera v2 formal proof
python3 tools/chimera/wasm_benchmarks.py --self-test
sby -f --prefix build/p0/sby_chim_fe formal/chimera_v2_fe_wasm.sby

# 6. Simulate & synthesize Sipeed Tang Mega 138K bare-metal UART + Wasm FPGA SoC
make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim synth

# 7. Re-run 130nm OpenROAD P&R suites (requires yosys+slang & openroad/orfs:latest)
./products/w4_chimera_mpu/pnr/sky130hd/run_pnr.sh
./products/w4_chimera_mpu/pnr/ihp_sg13g2/run_pnr.sh
```

---

## 8. Repository Map & Verification Reports

```text
MosaicRV/
├── README.md                                  # Project overview, architecture SVGs & verified headline ledger
├── Makefile                                   # Top-level check, lint, lint-slang, unit, sim & record gates
├── rtl/                                       # Single-source SystemVerilog RTL (core/, common/, soc/)
├── products/w4_chimera_mpu/                   # Flagship W4-Chimera-MPU (MR-MPU-H) formal product package
│   ├── README.md & DATASHEET.md               # Product quickstart, pinout, SKU/node matrix & telemetry
│   ├── diagrams/                              # Publication-grade SVG architecture, Chimera v2 & spectrum figures
│   ├── rtl/ & bus/                            # Canonical core wrapper + AXI4, TileLink TL-C & Wishbone B4 tops
│   ├── nodes/                                 # 5 foundry node packs (sky130hd, ihp_sg13g2, n45, 28/12nm, 5/3nm)
│   ├── pnr/                                   # 16/16 0-DRC & 0-Hold Sky130HD & IHP SG13G2 OpenROAD P&R deliverables
│   ├── fpga/tang_mega_138k/                   # Sipeed Tang Mega 138K UART+DDR3+Wasm bare-metal FPGA SoC
│   └── verify/                                # Bus SBY formal suites, live AXI4/WB E2E TBs & Yosys synth
├── formal/                                    # SymbiYosys (.sby) formal & negative-control mutant suites
├── sim/ & tests/                              # Verilator C++/SV testbenches, unit registry & Spike benchmarks
├── tools/                                     # Config/manifest generators, lint/doc/record checkers & Chimera compiler
├── config/                                    # Profiles (p0..p3), capability ladder, CSRs, PMA & status ledger
├── results/reports/                           # Signed Wave 1–14C verification, STA, P&R & Wave 15+ roadmap reports
└── docs/                                      # Frozen, append-only architecture, implementation & validation contracts
```

### Key Signed Verification & Roadmap Reports

- **Product & Hardware Guides:** [`W4-Chimera-MPU README`](products/w4_chimera_mpu/README.md) | [`W4-Chimera-MPU Datasheet`](products/w4_chimera_mpu/DATASHEET.md) | [`Dual 130nm P&R Summary`](products/w4_chimera_mpu/pnr/README.md) | [`Tang Mega 138K FPGA Guide`](products/w4_chimera_mpu/fpga/tang_mega_138k/README.md)
- **Wave 13–14C Verification Reports:** [`Wave 13A Silicon Cleanup`](results/reports/wave13a-silicon-cleanup-verification.md) | [`Wave 13B LSU/Cache/Ztso/Zacas`](results/reports/wave13b-lsu-cache-ztso-zacas-verification.md) | [`Wave 13C FPU/ALU/IQ & Product Drop`](results/reports/wave13c-fpu-alu-iq-mpu-product-verification.md) | [`Wave 14A Chimera v2 & 1RW Tile-L0`](results/reports/wave14a-chimera-v2-wasm-tile-l0-verification.md) | [`Wave 14B Live Wasm, VPU, 130nm P&R & Tang 138K`](results/reports/wave14b-wasm-130nm-pnr-tang138k-verification.md) | [`Wave 14C Fmax Closure, amocas.q, 16/16 Per-Bus P&R & Docs`](results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md)
- **Wave 15+ Converged Roadmap:** [`Wave 15+ 3-Tile Scalable Pod & Sky130HD 240 MHz Roadmap`](results/reports/wave15-w4-scalable-pod-sky130-240mhz-roadmap.md) — Converged Power-of-2 3-Tile product line (`W1`, `2×W2↔W4`, `W4-HP`/`2×W4↔W8`, `6×W4` Cohort `768b`), `15-FO4` Sky130HD `240 MHz` / IHP `300 MHz` physical budget (`130nm → 7nm` leverage), VPU FP64 2-phase split policy (`VEC_FP64_MODE`), and Wave 15A–16B execution & tapeout plan
- **RTL Synthesis & Microarchitecture Design Notes:** [`UW–Madison ECE 551 & ECE 552 Engineering Bridge`](results/reports/ece551-ece552-rtl-synthesis-and-microarch-design-notes.md) — Teaching & engineering case studies tying RTL topology (`O(log N)` trees, Cortadella parallel zero-detect, reset-free SRAMs, Flash-Invalidate state factorization, library/fanout hygiene) and OoO computer architecture (Iron Law 3-way ablation, Amdahl's Law VPU specialization, Store-Set MDP, Move/Zero-Elim, dynamic `Ztso`, 128-bit `amocas.q`) directly to measured MosaicRV silicon data
- **Architecture Roadmap & Live Status Ledgers:** [`RVA23-Native Spectrum Roadmap`](results/reports/wave13-core-architecture-rva23-spectrum-roadmap.md) | [`Wave 8–14 Progress Ledger`](results/reports/wave8-roadmap-and-progress.md) | [`Implementation Status JSON`](config/status/implementation_status.json) | [`Progress Log`](results/PROGRESS.md) | [`Mid-Term Revision`](results/REVISION.md)

---

## 9. Frozen Planning Contracts (`docs/`, Append-Only)

All foundational planning documents under `docs/` are preserved byte-frozen and append-only, checked continuously by `make check-docs` (`239` tasks: `98` `I`, `90` `V`, `51` `H`; `102` source headings; `642` acyclic dependency edges; `62` reference IDs):

1. [Source Inventory](docs/source-inventory.md) — Complete section coverage and hash verification of the original research reports.
2. [Architecture Review](docs/architecture-review.md) — Dynamic tile aggregation, per-hart exact commit, memory ordering, RVV, LLB, cohort, and core-fusion boundaries.
3. [Implementation Plan](docs/implementation-plan.md) — `I-001`..`I-098` work packages, RVA23U64/S64 mandatory vs. optional matrix ([RVA23 v1.0](https://docs.riscv.org/reference/rva23/v1.0/index.html), [ratified text](https://raw.githubusercontent.com/riscv/riscv-profiles/rva23-rvb23-ratified/src/rva23-profile.adoc)), and release gates.
4. [Validation Plan](docs/validation-plan.md) — `V-001`..`V-090` work packages, Difftest/Spike/Sail reference calibration, formal/litmus gates, and §10.3 honesty rules.
5. [Scalability Plan](docs/scalability-plan.md) — Parameterized geometry rules (`config/geometry/*.json`) and matched-resource comparison discipline.
6. [Platform & ASIC Plan](docs/platform-plan.md) — `H-001`..`H-051` work packages, SRAM/clock/reset/CDC contracts, FPGA bring-up, and ASIC signoff boundaries.
7. [Core Block Diagram](docs/core-block-diagram.md) & [Configuration Family Plan](docs/configuration-plan.md) — `MR-MCU`, `MR-EDGE`, `MR-S-DCLS`/`MR-S-TMR`, `MR-B4`, `MR-K`, and `MR-X` native profiles.
8. [References Ledger](docs/references.md) & [Plan Verification Checker](docs/verification.md) — Embedded checker, upstream pin calibration (`make check-upstream-pinned`), and provenance bounds.
9. **Eleven Stage Execution Guides:** [Stage 0](docs/stage-0-contracts-bringup.md) | [Stage 1](docs/stage-1-scalar-control.md) | [Stage 2](docs/stage-2-execution-fabric.md) | [Stage 3](docs/stage-3-memory-system.md) | [Stage 4](docs/stage-4-vector-locality.md) | [Stage 5](docs/stage-5-multihart-aggregation.md) | [Stage 6](docs/stage-6-verification-quality.md) | [Stage 7](docs/stage-7-fpga-hardware.md) | [Stage 8](docs/stage-8-asic-release.md) | [Stage 9](docs/stage-9-lockstep-safety.md) | [Stage 10](docs/stage-10-rva23-security.md).

### Generated Logs & Evidence Policy

`results/**/*.log` and root `tmp*_out/` hold re-runnable raw transcripts kept local (untracked in Git). Formal signed reports under `results/reports/`, `results/PROGRESS.md`, `results/REVISION.md`, structured JSON manifests/results, and compressed 130nm P&R artifacts under `products/w4_chimera_mpu/pnr/` remain tracked in Git.
