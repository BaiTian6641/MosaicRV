# MosaicRV — Elastic RVA23S64 Out-of-Order RISC-V Processor & Hardware WebAssembly Architecture

**MosaicRV** (*Mosaic Processor for RISC-V*) is an open, single-source, parameterized 64-bit out-of-order **RVA23U64 + RVA23S64** RISC-V processor family featuring **mandatory RVV 1.0 (`VLEN=128`)**, native **`Zacas`/`Zabha`/`Zalasr`** atomics, full **RV64 `H`-extension** virtualization, formally proved **dynamic per-hart `Ztso`** snoop-violation replay, and **Project Chimera v2** — a strictly `R01`-compliant inline programmable frontend with **0% native RVA23 overhead** (`mode_key==0`) spanning **two tiers**: lightweight **hardware WebAssembly (Wasm)** sandboxing for MCU/IoT (`W2 Pod`), plus OS-capable hardware acceleration on `W4-Chimera-MPU` / `W4-SMT` / `W4 Pod` / `W8 Pod` for **QEMU-TCG DBT** (dynamic `Ztso` + `aux6` flags + `DµC`), **KVM virtualization** (`H`-ext `Sv39x4` + 1-cycle Flash-Invalidate `Tile-L0`), and **Docker/OCI containers** (register-direct `eBPF`/seccomp-BPF + Wasm/WASI).

Its flagship standalone IP product package, **`W4-Chimera-MPU` (`MR-MPU-H`, default flagship 4-wide core; plus Wave 16A verified optional parameterized `W4-Chimera-MPU-SMT` with `SKU=W4_SMT, SMT_THREADS=2` and core-integrated `w4_chimera_v2_complex_top`)**, ships under [`products/w4_chimera_mpu/`](products/w4_chimera_mpu/README.md) alongside the converged **Recursive Power-of-2 Pairwise Pod** family (**`W2 Pod` `2×W1↔W2`** & **`W4 Pod` `2×W2↔W4`**, with zero duplicated core RTL), three formally proved 64-bit SoC bus tops (**AMBA AXI4**, **TileLink TL-UH/TL-C**, **Wishbone B4 Pipelined**), **six foundry process-node integration packs** (led by **`IHP SG13G2` 7-metal Primary** and **`IHP SG13CMOS5L` 5-metal Secondary pure CMOS**), **`25/25` 0-DRC & 0-Hold (`>= +0.164 ns` 130nm / `+0.061 ns` 45nm) 4-PDK OpenROAD P&R macros** (including **`IHP SG13G2` `311.0–485.2 MHz`**, 5-metal **`IHP SG13CMOS5L` `316.9–343.6 MHz`**, archived **`Sky130HD` `242.2–365.6 MHz`**, and the **first assembled full RV64IM+Zicsr 5-stage core + Wishbone B4 master `w1_mosaic_mcu_wb_macro`** at **`217.4 MHz` `IHP SG13G2` / `216.3 MHz` `IHP SG13CMOS5L` / `723.1 MHz` `Nangate45` / `104.7 MHz` `Sky130HD`** in `28.1 MB <= 29 MB`), and a **Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`)** bare-metal UART + Hardware Wasm FPGA SoC.

> **Honesty & Attribution Boundary ([`docs/validation-plan.md`](docs/validation-plan.md) §10.3):**
> - **Directly Measured Evidence (Waves 1–16A):** All RISC-V performance metrics (`ZERO QEMU`, Spike-golden functional signatures & exact `timed_instret`), Verilator `5.052` `-Wall` + `slang-tidy` lint gates, SymbiYosys (`sby` + `z3`/`abc pdr`) formal proofs & mutant kills (**`40/40` SBY tasks, `7/7` formal + `13/13` rename mutants KILLED**), SKU-locked `W4_STD` (`4/4/4`, `ROB=128`, `PRF=160`, `LSU=3`, `FPU=1`, `VPU=1`), `W4_N1` (`PRF=192`, `FPU=2`, `VPU=2`) & **`W4_SMT` (`SMT_THREADS=2`, `1,214` agg commits / `420` cyc, `3` live `SCALAR↔SMT↔BORROW` switches, `0` traps)** product regressions (incl. 2-beat unaligned `PC % 8 == 6` / `PC % 64 == 62` fetch stitching, independent `MEIP/SEIP` + `mideleg[9]` S-mode delegation, **live KVM `H`-extension `M→HS→VS→VSEIP→VM-Exit` 6th AXI4 subtest**, and **`4/4` compiled RVA23/RVV/Wasm-SW ELFs** matching Spike signatures on live `w4_chimera_mpu_axi4_top`), live `w4_chimera_v2_complex_top` E2E (`412` cyc, `ztso_couple=0->3->0`, `smc_inv=5->7`, `oob_traps=1`), live `tb_chimera_v2_os_packs` (`214/214` checks across `ebpf_core_v1` `61` ops & `dbt_tso_assist_v1` `32` ops), live `W2 Pod` / `W4 Pod` fusion & symmetric swappable `1+1`/`2+2` Chimera v2 Pod FE simulations (`tb_pod_fusion_w2_w4`, `tb_chimera_pod_fe`), live `Vmosaic_chimera_v2_fe` (`5/5` W3C `.wasm` benchmarks + **`8/8` narrow load/store & `memory.size`/`memory.grow` W3C spec tests**, `12/12` standard `.wasm` modules bit-exact vs. live **Node.js `v26.13.1` V8 WebAssembly**, plus **`26.64×` geomean vs. real compiled `-O3` RV64GC+B SW Wasm ELF** `wasm_sw_interp_rv64gc.elf`), `tb_w1_mosaic_mcu_wb` (`119/119` bit-exact RV64IM+Zicsr Wishbone boot), native `yosys 0.69` (`read_slang`) + OpenROAD (`openroad/orfs:latest`) TT-corner STA/power & **`25/25` `0`-DRC / `0`-Hold** 4-PDK OpenRCX post-route P&R macros (strict honest SDC, zero relaxation, `6/6` `IHP SG13CMOS5L` strictly 5-metal `M1–M4+TM1`), and Gowin GW5A FPGA synthesis numbers below are directly measured on this repository.
> - **Methodology Boundaries, PDK Policy & Scope Limits:**
>   1. *CoreMark / Benchmark Scope:* Reported `CM/MHz` values measure internal `-DITERATIONS=1` microarchitectural iteration throughput (`1,000,000 / timed_cyc`, exact frozen Spike `timed_instret`) on bare-metal Verilator RTL — **not** official EEMBC `>=10 s` two-seed certification runs.
>   2. *Chimera v2 4-Way & Pack-Digest Scope:* `mosaic_chimera_v2_fe` runs as live cycle-accurate Verilator RTL loaded dynamically from `wasm_core_v1.json`, `ebpf_core_v1.json`, or `dbt_tso_assist_v1.json` (`pack_compiler.py` verifies deterministic `SHA-256` + `CRC32` integrity digests, **not** FIPS 186-5 asymmetric public-key signatures). In §3, the **`117,472`-cycle (`26.64×` geomean)** SW Wasm baseline is directly measured on live 4-wide `w4_chimera_mpu_axi4_top` executing real compiled `-O3` RV64GC+B ELF `wasm_sw_interp_rv64gc.elf` (`5/5` Spike-exact), whereas the `4,534`-cycle Chimera v2 HW column uses live `Vmosaic_chimera_v2_fe` paired with the matched `W4OoOBackend` in `tb_chimera_v2_wasm_bench.cpp` (full `w4_chimera_v2_complex_top` MMIO + `Ztso` + SMC + OOB integration is verified in Wave 16A; direct rename/ROB µop injection without MMIO is planned for Wave 16B).
>   3. *FPGA & Formal Scope:* Tang Mega 138K `sim` runs canonical `w4_chimera_mpu_wishbone_top`, whereas `synth` (`63.80%` LUT4+ALU) synthesizes the compact `mosaic_bringup_core` + full 4-wide Chimera v2 Wasm MMIO engine. SBY formal proofs use scaled structural parameters (e.g., smaller LUT/CAM/CBC/LQ depths for tractable k-induction) paired with full-size Verilator testbenches.
>   4. *PDK & Physical Scope:* Active 130nm physical optimization prioritizes **`IHP SG13G2` (Primary 7-metal)** and **`IHP SG13CMOS5L` (Secondary 5-metal pure CMOS)** alongside **`Nangate45`** (45nm reference); **`Sky130HD`** is retained strictly as a **`~100 MHz` backup validation target** and reserved for a future low-power/low-frequency derivative track. All `25/25` OpenROAD P&R macros are TT `25°C` single-corner closures covering the bus/Ztso subsystem and the assembled 5-stage RV64IM+Zicsr core `w1_mosaic_mcu_wb_macro` — **not** multi-corner PVT foundry signoff or a full 4-wide OoO `W4` 64 KiB SRAM GDSII tapeout (standalone `W4` OoO sub-blocks measure `~386–743 MHz` on `Nangate45` and `~80–170 MHz` on `Sky130HD` RT — see [`wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md`](results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) §7). Advanced-node clocks (`28/12nm`, `5/3nm`), Wave 16B plans (`W8 Pod`, `6×W4` cohort, staggered March IHP MPW windows), and future `MR-X` GPU plans are engineering projections. No commercial foundry signoff or functional-safety certification (SIL/ASIL) is claimed from RTL alone.

---

## Architecture Overview

![MosaicRV W4-Chimera-MPU Microarchitecture Block Diagram](products/w4_chimera_mpu/diagrams/w4_chimera_mpu_architecture.svg)

---

## 1. Core Highlights (`W4-Chimera-MPU` / `W2 Pod` / `W4 Pod`)

| Subsystem | Implemented & Verified Architecture (`rtl/core/`, `products/w4_chimera_mpu/`) | Key Measured Wave 13A–15B Proof |
| :--- | :--- | :--- |
| **Full RVA23 ISA** | `RVA23U64` + `RVA23S64` (`RV64IMAFDCBV` + `Zba`/`Zbb`/`Zbs`/`Zbc`/`Zbkb`/`Zbkx`/`Zicond`/`Zfa`/`Zfh`/`Zfbfmin`/`Zvfhmin`/`Zvbb`/`Zve64d`/`Zcb`/`Zcmop`/`Zimop`/`Zicbom`/`Zicbop`/`Zicboz`/`Zicclsm`/`Zawrs`/`Zkt`/`Zvkt` + `Sv39`/`Sv39x4`/`Svade`/`Svpbmt`/`Svinval`/`Svnapot` + `Supm`/`Ssnpm`/`Smnpm`) + independent `MEIP`/`SEIP` + `mideleg[9]` S-mode delegation | `p1` `127/127` RISCOF/ACT + `p3` Stage 10 suites + SKU-locked 4-wide `W4_STD` `w4_chimera_mpu_axi4_top`: `3/3` compiled RVA23/RVV ELFs (`tohost=1`, exact Spike `.signature`, `0` proto errs), `4`-offset unaligned `PC % 8` + `PC % 64 == 62` (`0/0/0`, `1/0/0`, `1/1/1`), independent `MEIP`/`SEIP` S-mode trap PASS |
| **Atomics & Dynamic `Ztso`** | Full native **`Zacas`** (`amocas.{b,h,w,d}` + **128-bit `amocas.q`**), **`Zabha`** (byte/half AMOs), **`Zalasr`** (`.aq`/`.rl` w/ O(1) `rob_st_aq_cnt_q` barrier), dynamic M-mode WARL CSR `0x7C1` (`mcfg_ztso`, reset `0` = `0%` RVWMO overhead) + `mosaic_ztso_snoop` / 4-bank `w4_ztso_snoop_banked` replay | `ztso_lq_snoop.sby` (`4/4` PASS, mutant KILLED); `zacas_atomicity.sby` (`4/4` PASS, mutant KILLED); `7/7` `amocas.q` scenarios PASS on `p3` & `W4-MCU` `3 LSU` dual-mem (`10.43 kGE @ 744 MHz` N45; banked Ztso **`335.6 / 333.4 / 271.1 MHz`** SG13G2/CMOS5L/Sky130) |
| **Frontend & OoO Core** | `64 KiB` `1RW` L1I + single shared TAGE/BTB/SRAS/FTQ BPU (`ENABLE_PRED=0` dedup), 4-wide hardwired decoder + Peek-8→Emit-4 Dual-Dest fusion, **2-stage `PIPE_RENAME=1` O(1) Rename** w/ **True RAT Zero-Idiom & Move-Elimination**, `256`-ent **Store-Set MDP**, `128`-ent FTQ-ROB, Split `2×16`/`2×24` reset-free Tag-Only IQ, `160`/`192`-ent `8`-bank `1RW` PRF, `0`-`$mod` WB Arbiter | Zero-BB `W4-MPU` RTLIL cells **`2.50M → 649k–723k`** (`-73%`); 8-lane Rename **`386.4–395.1 MHz` N45 (`2.30×`) / `80.1–94.2 MHz` Sky130HD RT**; **`13/13` rename mutants KILLED**; `W4-MPU` **`9.16–9.17 CM/MHz`**; `W10` **`9.83–9.96 CM/MHz`** |
| **Shared Execution & VPU** | `4×` shared ALU (`7.75 kGE`), `2×` `64×16` Radix-4 Booth-CSA MulDiv (`0` `$mul`), `1–2×` **11-stage `II=1` 2-phase split `53×53` FMA FPU** (`PIPE_FMA_DEEP=1` on `W4+`, `$mul 10→1`), mandatory lean no-FP64-array **`mosaic_vpu_pipe128`** (`1×128b` STD / `2×128b` N1 `II=1` `INT` + `FP32/FP16/BF16` `24×24` FMA + Wasm `v128`, `VEC_FP64_MODE=1` shared 2-phase split FP64 default / `MODE=0` trap) | `mosaic_fpu` **`742.9 MHz` N45 / `170.0 MHz` Sky130HD RT** (merged `mosaic_fp_unit` **`645.2 MHz` N45 = `2.49×`**); VPU **`L1` `175.3 kGE (-47.5%) @ 569.8 MHz` N45 / `159.5 MHz` Sky130HD RT** (`148.8 kGE -55.5%` in `MODE=0`), **`L2` `307.5 kGE (-51.6%) @ 509.7 MHz` N45**, `1,430/1,430` VPU TB (`II=1.00`) & `432/432` `Zfh`/`BF16` PASS |
| **Memory & Security** | **Asymmetric `3 LSU (2 Load + 1 Store)`** (`CORE_LSU_2L1S` on `W4+`, `Smnpm`/`Ssnpm`), Word-Aligned `LQ=32` / `SQ=24–32`, Zero-Wait **Context Flash-Invalidate** 4-Bank `16 KiB` `1RW` SRAM Tile-L0 + hybrid Hard-DTCM (`0` CAM), `64 KiB` Dual-Bank `1RW` L1D (non-blocking MSHRs), precomputed 16-ent PMP & Sv39/H-ext MMU | 4-bank Tile-L0 **`494.6 MHz` R2R N45 (`+65.7%`) / `111.8 MHz` Sky130HD RT (`+66.1%`)**, `8` SRAMs (`18.8 KiB`), **`4/4` `tile_l0_security.sby` k-ind PASS**; `0` CAMs across all L1I/L1D/L0; **`+1.93%..+2.09%`** `W4` CoreMark RVA23 |
| **Recursive Pairwise Pods (`W2 Pod` & `W4 Pod`)** | Unified **`2×W1↔W2`** (`BASE_WIDTH=1`, MCU-trimmed) & **`2×W2↔W4`** (`BASE_WIDTH=2`) live `FS_FUSED_RUN` (`rd_slice_q` producer-consumer co-steering + `pod_lsq_bridge` joint LSQ forwarding) + **`mosaic_tile_l0_pod_coh`** (`4K+4K` SWMR ↔ `8K` `pa[6]`-interleaved 2-bank L0 + 1-cycle Flash-Invalidate) + symmetric swappable **`mosaic_chimera_pod_fe`** (`1+1` / `2+2` RV↔Wasm roles) | **`tb_pod_fusion_w2_w4` `10/10` PASS:** `W2 Pod` **`1.877×`** (`1.64` IPC, `+15.5%` co-steer), `W4 Pod` **`1.595×`** (`2.34` IPC, `+54.0%` co-steer, `40` LSQ fwd, `39` dual-bank L0 hits); **`tb_chimera_pod_fe` PASS:** bidirectional `S0↔S1` live role-swap (`0` stalls/`0` leaks, `2/2+2/2` OOB trapped), Fused Wasm **`2.04×` (`W2`) / `1.72×` (`W4`)**; **`8/8` new SBY PASS (`2/2` mutants KILLED)** |
| **Inline Chimera v2 Wasm** | Strictly `R01`-compliant pipelined programmable frontend (`mosaic_chimera_v2_fe`): `0`-cycle `mode_key==0` RVA23 bypass; digest-verified `wasm_core_v1` pack (`210` opcodes), Tier-1 `256`-ent `1RW` LUT, Tier-2 `32`-ent CAM, Tier-3 `LEB128` `ParseVM` (`I16` WDT), `256`-ent `Chimera-DµC` (`549.1 MHz` N45), `32`-ent `C-Stack`, 4-wide `Stack-RAT` Emitter (`303.8 MHz` N45), **66-bit Wrap-Safe Bounds Guard** | Live `Vmosaic_chimera_v2_fe` (`5/5` benchmarks + **`8/8` W3C narrow load/store & `memory.size`/`memory.grow` spec tests**, `12/12` standard `.wasm` bit-exact vs. **Node.js `v26.13.1` V8**; `2/2` + post-grow `192 KiB` OOB blocked; `4/4` SBY PASS + mutant KILLED); analytical W4OoO/SW-model 4-way: **`14.01×`** vs SW model / **`3.78×`** vs in-order model @ `289.9 MHz` N45 |
| **Standard SoC Bus Tops & 4-PDK P&R** | SKU-locked (`W4_STD`/`W4_N1` elaboration + runtime geometry lock) 64-bit **AMBA AXI4 Master** (`ID_W=4`, LOCK, 2-beat unaligned `PC % 8 == 6` stitch, snoop sideband), **TileLink TL-UH/TL-C** (`A/B/C/D/E`, `B-Probe → Ztso → C-ProbeAck`), **Wishbone B4 Pipelined Master** + assembled 5-stage RV64IM+Zicsr **`w1_mosaic_mcu_wb_macro`** | `10/10` SBY bus tasks PASS (incl. k-inductive `PC % 8 == 6` stitching + `W4_AXI4_MUTANT_DROP_VALID_HOLD` KILLED); `W4_STD` & `W4_N1` `5/5` AXI4 + `5/5` Wishbone regressions PASS; **`tb_w1_mosaic_mcu_wb` `119/119` bit-exact**; **`25/25` 0-DRC & 0-Hold TT-corner 4-PDK P&R macros (`28.1 MB <= 29 MB`)**: `IHP SG13G2` `311–485 MHz` (W1 **`217.4 MHz`**), 5-metal `IHP SG13CMOS5L` **`316.9–343.6 MHz`** (W1 **`216.3 MHz`**), `N45` W1 **`723.1 MHz`**, `Sky130HD` W1 **`104.7 MHz`** |

---

## 2. Verified Spike-Golden (`ZERO QEMU`) Performance Scaling

All benchmarks below run on live integrated Wave 15A Verilator RTL verified against **Spike-golden** functional signatures, exact frozen `timed_instret` (`307,435` `cm_rva23`, `109,820` `dhry_rva23`, `330,730` `cm_rv64gc`, `110,220` `dhry_rv64gc`, `23,122` `fp_vec`, `299,328` `stress`), and `0` invariant violations ([`wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md`](results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md)):

| Core Tier / SKU | Geometry (`Width / ROB / PRF / LSU / LQ / SQ / L1`) | `CoreMark RVA23` (`CM/MHz`) | `CoreMark RV64GC` (`CM/MHz`) | `Dhrystone RVA23` (`DM/MHz`) | `fp_vec` (IPC)* | `general_stress` (IPC) | Wave 15A Status (vs W14C) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W2 Eff`** (`MR-EDGE` base) | `2W`, `ROB=64`, `PRF=96`, `2` LSU, `1×FPU` | **`5.4217`** | **`5.1503`** | `1.8943` | `0.8140` | **`1.0165`** | Spike-golden PASS (**100% cycle-exact**) |
| **`W4-MCU`** (`ROB=64` ref) | `4W`, `ROB=64`, `PRF=128`, `3` LSU, `16/16`, `32K/32K` | **`9.0262`** | **`8.9362`** | `2.9245` | `0.8037` | `1.1417` | Spike-golden PASS (**`+1.93%` CM, `+1.45%` DM**) |
| **`W4-Chimera-MPU-STD`** (`SQ=24`) | `4W`, `ROB=128`, `PRF=160`, `3` LSU, `32/24`, `64K/64K` | **`9.1613`** | **`9.0100`** | **`3.3925`** | `0.8311` | `1.2132` | Flagship STD SKU (**`+2.01%` CM**) |
| **`W4-Chimera-MPU-STD`** (`SQ=32`) | `4W`, `ROB=128`, `PRF=160`, `3` LSU, `32/32`, `64K/64K` | **`9.1660`** | **`9.0003`** | **`3.3926`** | `0.8311` | `1.2115` | Spike-golden PASS (**`+2.09%` CM**) |
| **`W4-Chimera-MPU-N1`** (`SQ=32`) | `4W`, `ROB=128`, `PRF=192`, `3` LSU, `IQ=2×24`, `2×FPU/VPU` | **`9.1705`** | **`9.0124`** | **`3.3925`** | **`0.9167`** | **`1.2214`** | Flagship N1 SKU (**`+1.99%` CM**) |
| **`W8`** (`MR-S8` base) | `8W`, `ROB=256`, `PRF=320`, `3` LSU, `LQ=96/SQ=64`, `64K/64K` | **`9.6765`** | **`9.8072`** | **`3.5111`** | `0.9457` | `1.2790` | Spike-golden PASS (**`+0.51%` CM, `+1.97%` DM**) |
| **`W10`** (`MR-S10` base) | `10W`, `ROB=512`, `PRF=576(16b)`, `3` LSU, `64K/128K` | **`9.8311`** | **`9.9575`** | **`3.5313`** | **`0.9653`** | **`1.6588`** | Spike-golden PASS (**`+3.43%` CM, `+0.55%` GM**) |

*\*Integrated Wave 15A Iron Law trade: enabling the 11-stage 2-phase split scalar `mosaic_fpu` (`PIPE_FMA_DEEP=1`) on `W4+` intentionally trades `-2.2%..-3.1%` raw `fp_vec` IPC on `W4-Chimera-MPU` (`-6.4%` on single-FPU `ROB=64` `W4-MCU`) for **`2.49×` higher `mosaic_fp_unit` `N45` Fmax (`259.3 → 645.2 MHz`) / `2.37×` Sky130HD RT Fmax (`61.4 → 145.5 MHz`)** = **`~2.41×` net real-time FP/Vec throughput**, while Asymmetric `3 LSU (2L+1S)` lifts integer `CoreMark RVA23` **`+1.93%..+2.09%`** across all `W4` SKUs despite 2-stage Rename (`+1c` redirect).*

- **Live Compiled ELF Execution over SKU-Locked 4-Wide Production AMBA AXI4 (`w4_chimera_mpu_axi4_top`, `SKU=W4_STD`, `cfg_hash=0x5199984f4dbc41e4`, Wave 16A `make -C products/w4_chimera_mpu sim-elf-axi4`):** `4/4` real ELFs exit `tohost == 1` with exact frozen Spike `.signature` words and **`0` AXI4 protocol errors** — `coremark_perf_rva23.elf` (`160,613` total cyc / `380,578` commits = `2.370` whole-program IPC; internal `-DITERATIONS=1` timed kernel `8.1551 CM/MHz`), `dhrystone_rva23.elf` (`65,215` cyc / `119,526` commits = `1.833` IPC), `fp_vec_bench_rv64gcv.elf` (`56,973` cyc / `41,862` commits = `0.735` IPC), and **`wasm_sw_interp_rv64gc.elf`** (`239,254` total cyc / `322,427` commits = `1.348` whole-ELF IPC; `117,472` kernel cyc / `231,982` instret = **`1.975` kernel IPC** across all `5/5` W3C `.wasm` benchmarks — giving live `Vmosaic_chimera_v2_fe` a **`26.64×` geomean speedup** vs. real compiled `-O3` RV64GC+B software interpretation!). *(Note: CoreMark `CM/MHz` numbers above are internal `-DITERATIONS=1` microarchitectural metrics, not official EEMBC `>=10 s` certified scores.)*

![MosaicRV RVA23-Native Product Spectrum and Scaling](products/w4_chimera_mpu/diagrams/mosaicrv_spectrum_overview.svg)

---

## 3. Project Chimera v2: Two-Tier Programmable Frontend (MCU Wasm & OS-Capable QEMU-TCG DBT / KVM / Docker-eBPF)

![Project Chimera v2 Hardware WebAssembly Pipeline](products/w4_chimera_mpu/diagrams/chimera_v2_wasm_pipeline.svg)

**Two-Tier Positioning & Zero Hardcoded External ISA Opcodes (`R01`):** WebAssembly (`Wasm`) is Chimera v2's compact, representative first workload — ideal for IoT/MCU plugin isolation on `W2 Pod` — while on OS-capable **`W4-Chimera-MPU` / `W4-SMT` / `W4 Pod` / `W8 Pod`** cores, Chimera v2 pairs with RVA23S64 **`H`-extension (`Sv39x4`)**, **dynamic `Ztso` (`CSR 0x7C1`)**, **`aux6` condition flags**, **1-cycle Flash-Invalidate `Tile-L0`**, and `TPL_REG_DIRECT` packs to accelerate **QEMU-TCG DBT**, **KVM hardware virtualization**, and **Docker/OCI (`eBPF` XDP/seccomp + Wasm/WASI)** workloads. Not a single external ISA opcode is hardcoded in RTL: all **210** Wasm 1.0 + Sign-Ext + `0xFC` Sat/Bulk + `0xFD` SIMD128 (`v128` → RVV 1.0) + `0xFE` Threads Atomics (`Zacas`/`Zabha`/`Zalasr`/`Ztso`) opcodes are loaded dynamically via the integrity-verified [`tools/chimera/packs/wasm_core_v1.json`](tools/chimera/packs/wasm_core_v1.json) pack (`magic=0x43484d34`, `pack_hash=0xd955a8e8`, `crc32=0xf2c19007`, `8,003 B`, deterministic `SHA-256` + `CRC32` digest check in [`tools/chimera/pack_compiler.py`](tools/chimera/pack_compiler.py) — not FIPS 186-5 asymmetric public-key signing).

### Verified 4-Way Paper Evaluation, Real Compiled RV64GC SW ELF Baseline & Wave 16A OS Packs ([`wave16a-chimera-os-smt-verification.md`](results/reports/wave16a-chimera-os-smt-verification.md))

Measured live on pipelined `Vmosaic_chimera_v2_fe` (`289.9 MHz` N45 — **`4.45×`** Wave 14B Fmax) loaded dynamically from `wasm_core_v1.json` (plus Wave 16A OS packs [`ebpf_core_v1.json`](tools/chimera/packs/ebpf_core_v1.json) `61` RFC 9669 ops & [`dbt_tso_assist_v1.json`](tools/chimera/packs/dbt_tso_assist_v1.json) `32` QEMU-TCG DBT TSO+`aux6` ops, verified `214/214` in `tb_chimera_v2_os_packs` and end-to-end on core-integrated `w4_chimera_v2_complex_top` in `412` cyc with live `Ztso` coupling `0->3->0` + host `sd` coherent SMC invalidation `5->7`). Verified **`5/5` benchmarks + `8/8` W3C narrow load/store & `memory.size`/`memory.grow` spec tests** bit-exact against `WasmRefInterpreter` AND **`12/12` standard `.wasm` modules bit-exact against live Node.js `v26.13.1` (V8 WebAssembly)**; against the **real compiled `-O3` RV64GC+B SW interpreter ELF (`wasm_sw_interp_rv64gc.elf`) executed directly on 4-wide `w4_chimera_mpu_axi4_top`** (`117,472` kernel cyc, `1.975` IPC), Chimera v2 achieves **`26.64×` geomean speedup** (proving Wave 14C's `14.01×` analytical SW model was conservative by `1.90×`):

| W3C `.wasm` Benchmark | Native RVA23 Cyc | **Chimera v2 HW Cyc** | In-Order HW Cyc | **Real `-O3` RV64GC ELF (`W4_STD` AXI4)** | Analyt. SW Model (`W14C`) | `DµC` Hit% | **vs Real SW ELF** | **vs Analyt. SW** | **vs In-Order HW** |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `wasm_coremark_kernel` | `199` | **`954`** | `4,283` | **`32,864`** (`1.81` IPC) | `17,191` | `95.6%` | **`34.45×`** | `18.02×` | `4.49×` |
| `wasm_dhrystone_kernel` | `167` | **`1,491`** | `3,394` | **`25,650`** (`1.97` IPC) | `13,215` | `94.3%` | **`17.20×`** | `8.86×` | `2.28×` |
| `wasm_fp_polybench` (`Zfa`) | `167` | **`759`** | `3,025` | **`18,739`** (`2.03` IPC) | `10,843` | `94.4%` | **`24.69×`** | `14.29×` | `3.99×` |
| `wasm_simd128_matmul` (`v128`) | `184` | **`718`** | `3,310` | **`20,718`** (`2.53` IPC) | `11,563` | `92.1%` | **`28.86×`** | `16.10×` | `4.61×` |
| `wasm_threads_sandbox` (`Ztso`) | `316` | **`612`** | `2,510` | **`19,501`** (`1.61` IPC) | `9,001` | `93.5%` | **`31.86×`** | `14.71×` | `4.10×` |
| **GEOMEAN (`5/5` bit-exact)** | — | **@ `289.9 MHz` N45 (`<100 ns` cold)** | — | **`117,472` total (`1.975` IPC)** | `61,813` | `92.1–95.6%` | **`26.64×`** | `14.01×` | **`3.78×`** |

### Wave 16B & Chimera v2.5: Same-Binary Standard W3C CoreMark/Dhrystone & Same-PDK 4-Target Horizontal Comparison ([`wave16b-wasm-hw-horizontal-comparison-verification.md`](results/reports/wave16b-wasm-hw-horizontal-comparison-verification.md))

![Wave 16B Chimera v2.5 Same-Binary W3C CoreMark and Dhrystone Comparison](products/w4_chimera_mpu/diagrams/chimera_v2_wasm_coremark_dhrystone_comparison.svg)
![Wave 16B Same-PDK Silicon and Hardware Wasm Pareto](products/w4_chimera_mpu/diagrams/chimera_v2_wasm_silicon_pareto.svg)

Upgraded strictly `R01`- & `I09`-compliant **Chimera v2.5 (`mosaic_chimera_v25_fe.sv` + `mosaic_chimera_uop_cache.sv`)** adds a **4-way 1R1W `Peek-15 -> Emit-4` Post-Fold Native Superblock Cache** (`17.4 kGE` standalone @ `775.9 MHz` N45 / `238.6 MHz` 130nm), an **alignment-agnostic 8-gate bijective XOR set hash**, **hardware `p_cmp_br_fuse_c` compare+branch macro-op fusion**, an **8-window Call-Frame Stack**, and hardened **KVM `VMID`/`ASID`/`I10` ExecPerm + QEMU-TCG SMC/`Ztso` + Docker/OCI fail-closed 66-bit live `I08` bounds checks** (`71/71` PASS in `tb_chimera_v25_features`, `12/12` SBY formal PASS). On identical frozen standard W3C `.wasm` binaries (`coremark_w3c.wasm`, `781,060` ops, `sig=0xe9f5e7141fd78e3a`; `dhrystone_w3c.wasm`, `267,051` ops, `sig=0x6b705f33111484ff` — `100%` bit-exact vs Spike & Node.js V8):
- **`W4-Chimera-v2.5-MPU (512-UOC 4W)`** reaches **`6.4530 CoreMark/MHz`** (`0.198` cyc/Wasm-op, **`70.4%`** of bare-metal Native RVA23 C `9.1613` / **`79.1%`** of AXI4 RTL `8.1551`; **`11.15×`** faster than external `Millillion/wasmetal` `0.5785`, **`70.6×`** faster than compiled `-O3` RV64 SW interp `0.0914`) and **`2.1737 DMIPS/MHz`** (`64.1%` of Native, **`11.90×`** vs `wasmetal`, **`73.4×`** vs SW interp), compressing `781,060` Wasm ops into `330,195` native RVA23 µops (`0.423` µops/Wasm-op, within `7.4%` of hand-compiled Native RVA23 C's `307,435` insns!). Default **`256-UOC`** delivers **`6.1999 CM/MHz`** & **`2.1732 DMIPS/MHz`**; compact **`W2-Pod-v2.5 (128-UOC)`** delivers **`5.3395 CM/MHz`** (`9.23×` vs `wasmetal`).
- **Same-PDK 4-Target Buffered Synthesis & OpenROAD STA (`32/32` Synth + `24/24` STA PASS, `0` undriven nets):** `mosaic_chimera_v25_fe` (`256-UOC`: `228.2 kGE` N45 @ `284.6 MHz` / `367.1 kGE` IHP 130nm @ `61.1 MHz`, `33.0 KiB` SRAM; `512-UOC`: `233.6 kGE` N45 @ `287.4 MHz` / `375.7 kGE` IHP 130nm @ `71.9 MHz`, `45.0 KiB` SRAM; GW5A `15` BSRAM) is **smaller in logic than `wasmetal_core`** (`241.1 kGE` N45 @ `99.9 MHz` / `390.4 kGE` 130nm @ `18.7 MHz`, `188.3 KiB` SRAM, `98` GW5A BSRAM) while delivering **`30.5×–32.1×` (N45)** and **`35.1×–43.0×` (130nm SG13G2/5L)** higher same-flow real-time CoreMark throughput!

---

## 4. Silicon Physical Results (`IHP SG13G2`, `IHP SG13CMOS5L`, `Nangate45` & `Sky130HD` 0-DRC / 0-Hold P&R)

### 4.1 Real Gate-Level Synthesis & OpenROAD STA Sub-Block Closures (Waves 13A–15B)

Synthesized with native `yosys 0.69+post` + `yosys-slang` (`0` `$mod`, `0` `$div`, `0` `$dlatch`, `0` combinational loops) + OpenROAD (`openroad/orfs:latest`) `repair_design` + STA on **`IHP SG13G2`** (`7.2576 µm²`/GE, `1.20V`), **`Nangate45`** (`0.798 µm²`/GE, `500 MHz` / `1.1V`), and **`Sky130HD`** (`3.7536 µm²`/GE, `100 MHz` / `1.8V`; post-`repair_timing` Sky130HD Fmax noted in parentheses):

| Refactored Core / Chimera Block | `Nangate45` Wave 14C → **Wave 15A (`Δ%`)** | `N45` Fmax (`MHz`) | `Sky130HD` **Wave 15A (`kGE` / `MHz`)** | Key Structural & High-Fmax Closure |
| :--- | :---: | :---: | :---: | :--- |
| **`mosaic_vpu_pipe128`** (`L1` `M1` / `M0`) | `334.1` → **`175.3` (`-47.5%`)** / **`148.8 kGE` (`-55.5%`)** | **`569.8`** / **`547.0`** (`+40%`) | **`185.5`/`137.9`** (`159.5` RT) & **`156.4`/`122.0`** (`138.3` RT) | No-FP64 array + `24×24` FP32/16/BF16 `II=1` + 1× split FP64 (`M1`) or Trap (`M0`) |
| **`mosaic_vpu_pipe128`** (`L2` `M1` / `M0`) | `635.1` → **`307.5` (`-51.6%`)** / **`281.1 kGE` (`-55.7%`)** | **`509.7`** / **`549.1`** (`+38%`) | **`326.9`/`120.7`** (`138.4` RT) & **`297.3`/`117.7`** (`131.9` RT) | 256-bit `II=1` VPU cuts >327 kGE vs W14C (`1,430/1,430` TB PASS) |
| **`mosaic_fpu`** (Deep 11-stg) / **`mosaic_fp_unit`** (`W4+`) | `73.9`→**`95.9`** / `67.3`→**`106.5 kGE`** | **`742.9`** (`+65%`) / **`645.2`** (**`2.49×`**) | **`105.4`/`132.4`** (`170.0` RT) & **`116.2`/`137.7`** (`145.5` RT) | 2-phase split `53×53` `II=1` FMA + `FP_SLOTS=16` (`432/432` PASS) |
| **`mosaic_rename`** (`W4` 8-lane `PIPE=1` / `W1`) | `283.0`→**`302.7`** / `58.0`→**`54.6 kGE`** | **`386.4`** (**`2.30×`**) / **`552.2`** | **`316.8`/`88.6`** (`94.2` RT) & **`54.6`/`140.9`** (`153.9` RT) | 2-stage S1/S2 Rename (`+1,199` FFs on W4; `0` extra on W1; `13/13` mutants KILLED) |
| **`mosaic_tile_l0`** (`4`-Bank `16K` Flash-Inv) | `133.0` → **`141.4 kGE`** *(20m → **`8m`** SRAM)* | **`494.6`** (**`+65.7%`**) | **`145.3` / `84.1`** (`111.8` RT, **`+66%`**) | 1-cycle Context Flash-Invalidate + 90b compact tags (`4/4` SBY k-ind PASS) |
| **`mosaic_chimera_pod_fe`** (`1+1` W2 / `2+2` W4) | **W15B NEW:** **`333.8` / `381.1 kGE`** *(25 / 28 SRAMs)* | **`425.5`** / **`311.5`** | **`IHP SG13G2`: `358.9/145.1`** & **`404.4/102.4 MHz`** | Symmetric swappable RV↔Wasm pod FE (`4/4` SBY PASS, `2.04×`/`1.72×` Fused Wasm) |
| **`mosaic_core_fusion`** / **`mosaic_tile_l0_pod_coh`** | **W15B NEW:** **`2.68–2.69`** / **`16.57 kGE`** *(0 / 4 SRAMs)* | **`1,333–1,370`** / **`286.5`** | **`IHP SG13G2`: `2.65–2.67/450–460`** & **`15.15/144.7 MHz`** | Pod FSM + `4K+4K` SWMR ↔ `8K` `pa[6]` L0 coherency (`4/4` SBY PASS) |
| **`mosaic_chimera_v2_fe`** *(Full Wasm FE)* | `295.3` → **`274.9 kGE` (`-6.9%`)** *(W14C)* | **`289.9` (`4.45×`!)** | **`277.9` / `64.4`** (`3.44×`) | Pipelined `DuC`/`ParseVM`→`Stack-RAT` + `27.79 KiB` SRAM (`14m`) |
| **`mosaic_chimera_emitter`** / **`cbc`** (`256`-ent) | **`73.9`** (`-90.2%`) / **`91.5 kGE`** (`8×` cap) | **`303.8`** / **`549.1`** (`4.4×`) | **`75.1`/`66.2`** & **`87.5`/`123.0`** | `4`-wide `Stack-RAT` + 66b Guard + `45b`-tag `DµC` (`12.0 KiB` SRAM) |
| **`mosaic_amo_unit`** (`+128b amocas.q`) | `9.02` → **`10.43 kGE` (`+1.41 kGE`)** | **`744.0`** | **`11.51` / `114.4`** (`+61.6%`) | Full 128-bit `Zacas` `amocas.q` + `Zabha` + `RV64A` |
| **`mosaic_alu`** / **`mosaic_muldiv`** (`W4-MCU`) | `19.47`→**`7.75`** / `32.53`→**`17.50 kGE`** | **`741.8`** / **`614.6`** | **`8.03` / `162.8`** & **`18.71` / `130.6`** | Shared ALU (`Zbc`/`Zbkb`/`Zbkx`) `-60.2%`; Booth-CSA MulDiv (`0` `$mul`) `-46.2%` |
| **`mosaic_iq`** / **`mosaic_rob`** (`W4-MCU` / `W10`) | `IQ` **`258.7`** / `ROB` **`81.4`** (`W10` `-79.4%`) | **`360.9`** / **`365.8`** | **`268.4` / `75.7`** & **`80.9` / `91.2`** | Tag-only reset-free IQ (`6.3×–11.9×` Fmax); FTQ-indexed ROB (`9.7×–13.1×`) |

### 4.2 4-PDK Open-Silicon `25/25` 0-DRC & 0-Hold OpenROAD P&R Suite (`IHP SG13G2` Primary / `IHP SG13CMOS5L` 5-Metal Secondary / `Nangate45` 45nm / `Sky130HD` Backup — [`products/w4_chimera_mpu/pnr/README.md`](products/w4_chimera_mpu/pnr/README.md))

All **`25/25`** committed post-route macros (**`9` × `IHP SG13G2` 7M `1.20V`** + **`6` × `IHP SG13CMOS5L` 5M pure CMOS `M1–M4+TM1` `1.20V`** + **`1` × `Nangate45` 45nm `1.10V`** + **`9` × `Sky130HD` `1.80V`**, **`28.13 MB <= 29 MB`**, zero SDC relaxation: `0.20/0.06 ns` IHP, `0.08/0.03 ns` N45, `0.25/0.08 ns` Sky130HD uncertainty, `0` raw PDK blobs) include real `.def.xz`, post-route stdcell Verilog, OpenRCX SPEF parasitics, explicit 4-edge perimeter pins, **`0` TritonRoute DRC violations**, and **`0` hold violations (`hold_WNS >= +0.164 ns` on all 130nm macros; `+0.061 ns` on `Nangate45`)**:

| Hardened Product / Core Macro | PDK (`TT 25°C`, Metal Stack) | `kGE` | Die (`µm × µm`) | Area (`mm²`) | DRC | Post-Route `Fmax` | **Hold WNS (Full / R2R)** | Power (`mW`) | Exposed 4-Edge Pins |
| :--- | :--- | ---: | :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| **`w1_mosaic_mcu_wb_macro`** *(Full 5-Stg RV64IM+WB Core)* | **`IHP SG13G2`** (`7M`, `1.20V`) | `112.29` | `1380²` | `1.905` | **`0`** | **`217.4 MHz`** | **`+0.184 / +0.184 ns`** | `149.0` `@250` | `240/207/114/113` (`674`) |
| **`w1_mosaic_mcu_wb_macro`** *(Full 5-Stg RV64IM+WB Core)* | **`IHP SG13CMOS5L`** (`5M`, `1.20V`) | `111.08` | `1474²` | `2.173` | **`0`** | **`216.3 MHz`** | **`+0.194 / +0.194 ns`** | `139.0` `@220` | `240/207/114/113` (`674`) |
| **`w1_mosaic_mcu_wb_macro`** *(Full 5-Stg RV64IM+WB Core)* | **`Nangate45`** (`45nm`, `1.10V`) | `98.18` | `428²` | `0.183` | **`0`** | **`723.1 MHz`** | **`+0.061 / +0.061 ns`** | `88.0` `@730` | `240/207/114/113` (`674`) |
| **`w1_mosaic_mcu_wb_macro`** *(1-Pass Validation Backup)* | `Sky130HD` (`1.80V`, `100M` val) | `97.14` | `1065²` | `1.133` | **`0`** | **`104.7 MHz`** | **`+0.271 / +0.271 ns`** | `59.9` `@100` | `240/207/114/113` (`674`) |
| **`w4_chimera_mpu_bus_macro`** | **`IHP SG13G2`** / **`SG13CMOS5L`** | `81.8` / `84.2` | `1299²` / `1443²` | `1.688` / `2.081` | **`0`** | **`311.0`** / **`316.9 MHz`** | **`+0.173`** / **`+0.191`** | `194.0` / `206.0` | `207/346/137/367` (`1,057`) |
| **`w4_chimera_mpu_variant_axi4`** | **`IHP SG13G2`** / **`SG13CMOS5L`** | `43.9` / `44.3` | `947²` / `1011²` | `0.898` / `1.022` | **`0`** | **`325.8`** / **`343.6 MHz`** | **`+0.181`** / **`+0.164`** | `101.0` / `101.0` | `245/346/137/115` (`843`) |
| **`w4_chimera_mpu_variant_tilelink`** | **`IHP SG13G2`** / **`SG13CMOS5L`** | `45.3` / `45.8` | `962²` / `1026²` | `0.925` / `1.053` | **`0`** | **`329.1`** / **`336.1 MHz`** | **`+0.169`** / **`+0.179`** | `105.0` / `110.0` | `245/242/302/115` (`904`) |
| **`w4_chimera_mpu_variant_wishbone`** | **`IHP SG13G2`** / **`SG13CMOS5L`** | `43.8` / `44.1` | `922²` / `979²` | `0.850` / `0.959` | **`0`** | **`329.7`** / **`335.6 MHz`** | **`+0.173`** / **`+0.192`** | `100.0` / `100.0` | `245/207/137/115` (`704`) |
| **`w4_ztso_snoop_banked`** (`LQ=16`) | **`IHP SG13G2`** / **`SG13CMOS5L`** | `27.7` / `27.6` | `754²` / `778²` | `0.569` / `0.605` | **`0`** | **`335.6`** / **`333.4 MHz`** | **`+0.218`** / **`+0.215`** | `60.8` / `61.0` | `94/60/67/2` (`223`) |
| **Standalone Bridges & Ctrl** (`axi4` / `wb` / `ctrl`) | **`IHP SG13G2`** (`7M`) / `Sky130HD` *(W15A archive)* | `3.9–5.6` / `3.4–5.2` | `360²–430²` / `340²–563²` | `0.13–0.19` / `0.12–0.32` | **`0`** | **`375.1–485.2`** / `304.9–365.6 MHz` | **`>=+0.226`** / `>=+0.364` | `8.1–12.7` / `6.7–8.9` | `582–721` pins |

*Archived Wave 15A `Sky130HD` `240 MHz` per-bus/Ztso suite (`8/8` `0`-DRC macros: `bus_macro` `242.2 MHz`, `variant_{axi4,tilelink,wishbone}` `260.2–267.1 MHz`, `ztso_banked` `271.1 MHz`) remains verified under [`pnr/sky130hd/`](products/w4_chimera_mpu/pnr/sky130hd/PNR_SIGNOFF.md).*

---

## 5. Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) Bare-Metal FPGA SoC

Packaged under [`products/w4_chimera_mpu/fpga/tang_mega_138k/`](products/w4_chimera_mpu/fpga/tang_mega_138k/README.md) with exact carrier pin constraints (`14/14` UART+BRAM pins + `81/81` DDR3 SSTL15 + `3/3` `INS_LOC`), `115200 8N1` UART, `64 KiB` 1RW BSRAM, `0x4000_0000` 1 GiB DDR3 Wishbone window, Wave 14A Chimera v2 Wasm MMIO, and a self-contained zero-gcc RV64IMAC+Zacas+Ztso monitor firmware (`fw/boot_monitor.py`):

- **Live Full-SoC Verilator Boot (`make -C products/w4_chimera_mpu/fpga/tang_mega_138k sim`, canonical `w4_chimera_mpu_wishbone_top`):** **PASS** — `74,068` cycles (improved from `74,132` via Wave 14C-2 RAT Move-Elimination), `405` serial bytes, `0` framing errors, **`6/6` interactive UART commands (`h`, `i`, `w`, `b`, `z`, `e`)**, `ZACAS+ZTSO PASS csr7c1=1->0 ddr=OK`, `WASM PASS folds=8 oob_trap=1 parse=2`.
- **Real Gowin GW5A Synthesis (`make synth`, `yosys 0.69+post` + `read_slang` + `synth_gowin -family gw5a`, compact `mosaic_bringup_core` + full 4-wide Chimera v2 Wasm MMIO engine — distinct from the full 4-wide OoO `w4_chimera_mpu_wishbone_top` used in `make sim`):** **PASS (`0` problems)** fitting cleanly inside `GW5AST-LV138FPG676A`:

| `tang138k_soc_top` Resource (`GW5AST-LV138FPG676A`) | Used | Device Capacity | Utilization |
| :--- | ---: | ---: | ---: |
| **LUT4 + ALU** (`64,025` LUT4 + `24,177` ALU) | `88,202` | `138,240` | **`63.80%`** |
| **DFF** | `9,012` | `138,240` | **`6.52%`** |
| **18 Kb BSRAM** (`32` BootROM + `15` Wasm + `4` DDR3 shim) | `51` | `340` | **`15.00%`** |
| **DSP / I/O Pins** | `0` DSP / `14` IO | `298` DSP | **`0.00%` DSP** |

---

## 6. Formal Verification & Negative-Control Ledger

Every core safety, coherence, atomic, Wasm sandbox, and bus protocol invariant is backed by SymbiYosys (`sby` + `z3`/`abc pdr`) proofs (using scaled structural formal parameters for tractable k-induction, paired with full-size Verilator testbenches) AND negative-control mutants proving the assertions catch real defects:

| Verification Suite | Scope & Engines | Measured Result | Negative Control / Mutant Verdict |
| :--- | :--- | :---: | :--- |
| [`formal/pod_tile_l0_coherency.sby`](formal/pod_tile_l0_coherency.sby) | `mosaic_tile_l0_pod_coh` (`4K+4K` SWMR ↔ `8K` `pa[6]` L0 + 1-cycle Flash-Inv `bmc`/`prove`/`cover`) | **`4/4` PASS** | `MOSAIC_POD_L0_MUTANT_NO_SNOOP_INV` **KILLED** |
| [`formal/chimera_pod_isolation.sby`](formal/chimera_pod_isolation.sby) | Symmetric `1+1`/`2+2` `mosaic_chimera_pod_fe` split non-interference & OOB containment (`bmc`/`prove`/`cover`) | **`4/4` PASS** | `MOSAIC_POD_FE_MUTANT_CROSS_BLEED` **KILLED** |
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

# 3. Run the complete SKU-locked W4-Chimera-MPU formal product verification gate
#    (SKU=W4_STD default or SKU=W4_N1: lint + 10/10 bus SBY + 5-part AXI4/WB + 3 real ELFs + W1 + Yosys)
make -C products/w4_chimera_mpu SKU=W4_STD verify
make -C products/w4_chimera_mpu SKU=W4_N1 lint sim-axi4 sim-wb

# 4. Run Chimera v2 pack compiler self-test & verify signed wasm_core_v1.json
python3 tools/chimera/pack_compiler.py --self-test
python3 tools/chimera/pack_compiler.py --pack tools/chimera/packs/wasm_core_v1.json --check-signature --report --verify

# 5. Run W3C WebAssembly reference suite & live Chimera v2 formal proof
python3 tools/chimera/wasm_benchmarks.py --self-test
sby -f --prefix build/p0/sby_chim_fe formal/chimera_v2_fe_wasm.sby

# 6. Simulate & synthesize Sipeed Tang Mega 138K bare-metal UART + Wasm FPGA SoC
make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim synth

# 7. Re-run 4-PDK OpenROAD P&R suites (requires yosys+slang & openroad/orfs:latest)
./products/w4_chimera_mpu/pnr/ihp_sg13g2/run_pnr.sh
./products/w4_chimera_mpu/pnr/ihp_sg13cmos5l/run_pnr.sh
./products/w4_chimera_mpu/pnr/nangate45/run_pnr.sh
./products/w4_chimera_mpu/pnr/sky130hd/run_pnr.sh
```

---

## 8. Repository Map & Verification Reports

```text
MosaicRV/
├── README.md                                  # Project overview, architecture SVGs & verified headline ledger
├── Makefile                                   # Top-level check, lint, lint-slang, unit, sim & record gates
├── rtl/                                       # Single-source SystemVerilog RTL (core/, common/, soc/)
├── products/w4_chimera_mpu/                   # Flagship W4-Chimera-MPU (MR-MPU-H) & W2/W4 Pod product package
│   ├── README.md & DATASHEET.md               # Product quickstart, pinout, SKU/node matrix & telemetry
│   ├── config/                                # W4-STD, W4-N1, W2 Pod (2xW1<->W2) & W4 Pod (2xW2<->W4) manifests
│   ├── diagrams/                              # Publication-grade SVG architecture, Chimera v2 & spectrum figures
│   ├── rtl/ & bus/                            # Canonical core wrapper + AXI4, TileLink TL-C & Wishbone B4 tops
│   ├── nodes/                                 # 6 foundry node packs (ihp_sg13g2, ihp_sg13cmos5l, n45, sky130hd, 28/12nm, 5/3nm)
│   ├── pnr/                                   # 25/25 0-DRC & 0-Hold 4-PDK OpenROAD P&R deliverables (incl. W1 full core)
│   ├── fpga/tang_mega_138k/                   # Sipeed Tang Mega 138K UART+DDR3+Wasm bare-metal FPGA SoC
│   └── verify/                                # Bus SBY formal suites, live AXI4/WB E2E TBs & Yosys synth
├── formal/                                    # 40/40 SymbiYosys (.sby) formal & negative-control mutant suites
├── sim/ & tests/                              # Verilator C++/SV testbenches, unit registry & Spike benchmarks
├── tools/                                     # Config/manifest generators, lint/doc/record checkers & Chimera compiler
├── config/                                    # Profiles (p0..p3), capability ladder, CSRs, PMA & status ledger
├── results/reports/                           # Signed Wave 1–15B verification, STA, P&R & Wave 15+ roadmap reports
└── docs/                                      # Frozen, append-only architecture, implementation & validation contracts
```

### Key Signed Verification & Roadmap Reports

- **Product & Hardware Guides:** [`W4-Chimera-MPU README`](products/w4_chimera_mpu/README.md) | [`W4-Chimera-MPU Datasheet`](products/w4_chimera_mpu/DATASHEET.md) | [`4-PDK P&R Summary`](products/w4_chimera_mpu/pnr/README.md) | [`Tang Mega 138K FPGA Guide`](products/w4_chimera_mpu/fpga/tang_mega_138k/README.md)
- **Wave 13–15C Verification Reports:** [`Wave 13A Silicon Cleanup`](results/reports/wave13a-silicon-cleanup-verification.md) | [`Wave 13B LSU/Cache/Ztso/Zacas`](results/reports/wave13b-lsu-cache-ztso-zacas-verification.md) | [`Wave 13C FPU/ALU/IQ & Product Drop`](results/reports/wave13c-fpu-alu-iq-mpu-product-verification.md) | [`Wave 14A Chimera v2 & 1RW Tile-L0`](results/reports/wave14a-chimera-v2-wasm-tile-l0-verification.md) | [`Wave 14B Live Wasm, VPU, 130nm P&R & Tang 138K`](results/reports/wave14b-wasm-130nm-pnr-tang138k-verification.md) | [`Wave 14C Fmax Closure, amocas.q, 16/16 Per-Bus P&R & Docs`](results/reports/wave14c-fmax-closure-perbus-pnr-docs-verification.md) | [`Wave 15A 240/300 MHz 130nm P&R, No-FP64 VPU, Split FPU, 2-Stg Rename, Flash-Inv L0 & 3-LSU`](results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md) | [`Wave 15B W2/W4 Pod Fusion, Symmetric 1+1/2+2 Chimera, IHP SG13CMOS5L 5M & 4-PDK Full-Core W1 P&R`](results/reports/wave15b-w2-w4-pod-fusion-ihp-sg13cmos5l-fullcore-pnr-verification.md) | **[`Wave 15C Silicon-Correctness Hardening & Claim-Integrity Closure`](results/reports/wave15c-silicon-hardening-verification.md)**
- **Wave 15+ Converged Roadmap:** [`Wave 15+ Recursive Power-of-2 Pairwise Pods & IHP-First Multi-PDK Roadmap`](results/reports/wave15-w4-scalable-pod-sky130-240mhz-roadmap.md) — Converged Power-of-2 product line (`W1`, MCU-trimmed `W2 Pod`, `W2`, `W4 Pod`, `W4-HP` / optional Wave 16A `W4-Chimera-MPU-SMT`, `W8 Pod`, `6×W4` Cohort `768b`), `IHP SG13G2` Primary / `IHP SG13CMOS5L` Secondary PDK priority pivot + Staggered Dual-Window MPW Plan, VPU FP64 2-phase split policy (`VEC_FP64_MODE`), and Wave 15A–16B execution schedule
- **RTL Synthesis & Microarchitecture Design Notes:** [`UW–Madison ECE 551 & ECE 552 Engineering Bridge`](results/reports/ece551-ece552-rtl-synthesis-and-microarch-design-notes.md) — Teaching & engineering case studies tying RTL topology (`O(log N)` trees, Cortadella parallel zero-detect, reset-free SRAMs, Flash-Invalidate state factorization, library/fanout hygiene) and OoO computer architecture (Iron Law 3-way ablation, Amdahl's Law VPU specialization, Store-Set MDP, Move/Zero-Elim, dynamic `Ztso`, 128-bit `amocas.q`) directly to measured MosaicRV silicon data
- **Architecture Roadmap & Live Status Ledgers:** [`RVA23-Native Spectrum Roadmap`](results/reports/wave13-core-architecture-rva23-spectrum-roadmap.md) | [`Wave 8–15B Progress Ledger`](results/reports/wave8-roadmap-and-progress.md) | [`Implementation Status JSON`](config/status/implementation_status.json) | [`Progress Log`](results/PROGRESS.md) | [`Mid-Term Revision`](results/REVISION.md)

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
