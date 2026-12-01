# Wave 15+ Converged Architecture Roadmap: Power-of-2 3-Tile Scalable Pod (`W1` / `2×W2↔W4` / `2×W4↔W8`) & Sky130HD 240 MHz (`15-FO4`) Physical Closure

> **Authority, Scope & Honesty Boundary ([`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3, [`docs/configuration-plan.md`](../../docs/configuration-plan.md), [`docs/scalability-plan.md`](../../docs/scalability-plan.md)):**
> - **Directly Measured Wave 14C (`3e4a9125`) & Wave 15A (`81a2858f`) Integrated Signoff:** Every Wave 14C baseline in §1 and every **Wave 15A Verified** metric stamped below (`16/16` 0-DRC / 0-Hold `240/300 MHz` dual-130nm P&R macros, `20/20` OpenROAD STA + `10/10` Sky130HD post-`repair_timing` sub-blocks, `32/32` SBY formal + `13/13` rename mutants, `432/432` FPU + `1,430/1,430` VPU TBs, and `42/42` 7-tier Spike-golden `ZERO QEMU` benchmarks) is directly measured and independently verified on merged `master` ([`wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md`](wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md)).
> - **Honest Macro vs. Full-Core Fmax Boundary & Wave 15B–16B Targets:** Wave 15A's `242.2–365.6 MHz` (`Sky130HD`) and `311.0–485.2 MHz` (`IHP SG13G2`) post-route P&R closure covers all **`16/16` hardened bus/Ztso/ALU/AMO product macros** (`11.59 MB < 15 MB`); full 4-wide OoO `W4` core sub-blocks (`rename`, `tile_l0`, `vpu`, `fpu`, `iq`, `dispatch`) honestly measure `~80–170 MHz` on `Sky130HD` RT and `~386–743 MHz` on `Nangate45` (see Anti-Over-Pipelining Audit in `wave15a-...-verification.md` §7). All **Wave 15B, Wave 16A, and Wave 16B** items in §4–§6 and analytical cross-node clocks (`90nm` through `7nm`) remain **engineering targets/projections**, not measured foundry silicon.
> - **Pure MosaicRV Native Naming & Strict `R01`:** This roadmap uses exclusively MosaicRV native product/tile names (`W1` / `MR-MCU-1`, `W2` / `2×W2↔W4` Pod, `W4-HP` / `W4-Chimera-MPU` (`MR-MPU-H`), `2×W4↔W8` Pod, `6×W4` Server Cluster) and open standards (`RVA23U64/S64`, `W3C WebAssembly`, `eBPF`, `Sky130HD`, `IHP SG13G2`, `Nangate45`). All Chimera v2 guest ISAs remain dynamically loaded via signed packs with zero hardcoded external ISA opcodes in RTL (`R01`). No functional-safety certification (SIL/ASIL) is claimed from RTL alone.
> - **Relationship to Wave 13–14 Spectrum Roadmap & Engineering Design Notes:** This document supersedes the multi-width exploratory server/embedded taxonomy in [`wave13-core-architecture-rva23-spectrum-roadmap.md`](wave13-core-architecture-rva23-spectrum-roadmap.md) with the converged **Power-of-2 3-Tile + Adjacent Pairwise Fusion** product strategy for Wave 15+, while retaining the Wave 13 roadmap as the historical Wave 12–14C baseline and `Chimera v2`/`Ztso` extension reference. For the companion teaching and engineering rationale linking these RTL synthesis (`14–16 FO4`, tree topology, parallel arithmetic, reset-free SRAMs, Flash-Invalidate) and computer architecture (Iron Law ablation, Amdahl's Law VPU specialization, OoO invariants) decisions to UW–Madison ECE 551 & ECE 552 principles, see [`ece551-ece552-rtl-synthesis-and-microarch-design-notes.md`](ece551-ece552-rtl-synthesis-and-microarch-design-notes.md).

---

## 1. Wave 14C Verified Baseline (`3e4a9125`) & Whole-Core Bottleneck Audit

### 1.1 Directly Measured Wave 14C Performance & Silicon Baselines

Across Wave 13A–14C (`3e4a9125`), MosaicRV reduced zero-blackbox `W4-Chimera-MPU` RTLIL cell count by **`-72.9%` (`2.50M → 649k–723k`)**, closed **`32/32`** SymbiYosys formal tasks (`5/5` formal mutants + `13/13` rename negative-control mutants KILLED), achieved **`16/16` 0-DRC & 0-Hold (`>= +0.174 ns`)** dual-130nm OpenROAD P&R bus-exposing macros, and verified **`42/42`** 7-tier **Spike-golden (`ZERO QEMU`)** benchmark runs with exact frozen `timed_instret` and `0` invariant violations:

| Verified Wave 14C Tier / SKU (`3e4a9125`) | Geometry (`Width / ROB / PRF / LQ / SQ / L1`) | `CoreMark RVA23` (`CM/MHz`) | `CoreMark RV64GC` (`CM/MHz`) | `Dhrystone RVA23` (`DM/MHz`) | `fp_vec` (IPC) | `general_stress` (IPC) | Geomean IPC | Converged Role in Wave 15+ |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`W2`** (`MR-EDGE` base) | `2W`, `ROB=64`, `PRF=96`, `1×FPU` | **`5.4217`** | **`5.1503`** | `1.8943` | `0.8140` | `1.0165` | `1.4088` | **Tile 2 (`W2` / `2×W2↔W4` Pod slice)** |
| **`W4-MCU`** (`ROB=64` ref) | `4W`, `ROB=64`, `PRF=128`, `16/16`, `32K/32K` | **`8.8555`** | **`8.9623`** | `2.8828` | `0.8590` | `1.1840` | `2.0054` | Compact `W4` embedded reference |
| **`W4-Chimera-MPU-STD` (`SQ=24`)** | `4W`, `ROB=128`, `PRF=160`, `32/24`, `64K/64K` | **`8.9811`** | **`9.0414`** | **`3.3925`** | `0.8579` | `1.2301` | `2.1263` | **Tile 3 Flagship (`W4-HP` / `MR-MPU-H` STD)** |
| **`W4-Chimera-MPU-STD` (`SQ=32`)** | `4W`, `ROB=128`, `PRF=160`, `32/32`, `64K/64K` | **`8.9783`** | **`9.0431`** | **`3.3924`** | `0.8579` | `1.2305` | `2.1263` | `W4-HP` STD (`SQ=32` sensitivity point) |
| **`W4-Chimera-MPU-N1` (`SQ=32`)** | `4W`, `ROB=128`, `PRF=192`, `IQ=2×24`, `2×FPU/VPU` | **`8.9916`** | **`9.0673`** | **`3.3925`** | **`0.9376`** | **`1.2480`** | `2.1646` | **Tile 3 Vector-Enhanced (`W4-HP` N1)** |
| **`W8`** (`MR-S8` base) | `8W`, `ROB=384`, `PRF=384(16b)`, `64K/64K` | **`9.6273`** | **`10.1122`** | `3.4431` | `0.9604` | `1.2814` | `2.2713` | **`2×W4↔W8` Fused Burst Ceiling Ref** |
| **`W10`** *(exploratory ref)* | `10W`, `ROB=512`, `PRF=576(16b)`, `64K/64K` | `9.5054` | `9.9189` | `3.4966` | `0.9642` | `1.6785` | `2.3742` | Historical research sweep anchor |

- **Chimera v2 Hardware WebAssembly Measured Baseline (`3e4a9125`):** Pipelined `Vmosaic_chimera_v2_fe` (`289.9 MHz` `Nangate45` / `64.4 MHz` `Sky130HD`) running signed `wasm_core_v1.json` (`210` opcodes, `0` hardcoded in RTL) delivers **`14.01×`** geomean speedup over software Wasm interpretation and **`3.78×`** over in-order stack hardware (`0.516` native µops/Wasm-op, `92.1%–95.6%` `Chimera-DµC` hit rate, `<100 ns` cold start, `5/5` bit-exact, `2/2` OOB sandbox attacks blocked — **`4.15×`** net wall-clock gain over Wave 14B).
- **Dual-130nm Post-Route P&R Baseline (`16/16` 0-DRC / 0-Hold `>= +0.174 ns`):** `w4_chimera_mpu_bus_macro` closes **`149.8 MHz` (`Sky130HD`) / `205.8 MHz` (`IHP SG13G2`)**; standalone per-bus variants close **`152.3 / 207.9 MHz`** (`AXI4`), **`152.1 / 212.0 MHz`** (`TileLink TL-C`), and **`150.0 / 210.1 MHz`** (`Wishbone B4`); monolithic `mosaic_ztso_snoop (LQ=16)` closes **`115.2 / 166.2 MHz`**.

### 1.2 Honest OpenROAD Whole-Core Critical-Path & Area Bottleneck Audit

Despite strong `9.0 CM/MHz` IPC on `W4-Chimera-MPU`, an honest rank-ordered OpenROAD STA audit (`Nangate45` 45nm & `Sky130HD` 130nm, `0` `$mod`/`$div`/`$dlatch`, `LTP = 0`) exposes exactly why wall-clock performance (`IPC × Fmax`) and silicon density (`CM/MHz/mm²`) are currently bottlenecked by **six concrete RTL/physical choke points**:

| Rank | Core / VPU / FE Sub-Block | Wave 14C Measured `Nangate45` (`kGE` / `Fmax`) | Wave 14C Measured `Sky130HD` (`kGE` / `Fmax`) | Exact Measured Structural Bottleneck | Wave 15A Verified Result (`81a2858f`) / Wave 15B Target |
| :---: | :--- | :---: | :---: | :--- | :--- |
| **#1 (P0)** | **`mosaic_rename` (`W4` 8-lane Dual-Dst)** | `283.03 kGE` / **`168.3 MHz`** | `277.19 kGE` / **`41.0 MHz`** | **#1 whole-core critical path:** single-cycle 8-lane intra-group RAW scan + 8-lane free-list allocation + speculative RAT update + `br_ckpt` snapshot. | **Wave 15A-3 VERIFIED (`PIPE_RENAME=1`):** **`386.4 MHz` R2R N45 (`2.30×`) / `94.2 MHz` Sky130HD RT** (`CKPT=4`: `395.1 / 80.1 MHz`; `W1`: `552.2 MHz`; `13/13` mutants KILLED). |
| **#2 (P0)** | **`mosaic_fpu` (Scalar 3-stg `PIPE_FMA=1`)** | `64.52 kGE` / **`267.9 MHz`** *(Deep VPU: `73.90 kGE` / `451.1 MHz`)* | `69.33 kGE` / **`57.8 MHz`** *(Deep: `79.47 kGE` / `100.4 MHz`)* | Monolithic single-cycle `53×53` FP64 mantissa multiply inside scalar 3-stage FMA; `W4+` scalar core still uses 3-stage mode instead of deep split pipe. | **Wave 15A-2+3 VERIFIED (11-stg split `53×53`, `PIPE_FMA_DEEP=1`):** **`742.9 MHz` N45 (`+64.7%`) / `170.0 MHz` Sky130HD RT**; merged `mosaic_fp_unit` **`645.2 MHz` N45 (`2.49×`) / `145.5 MHz` Sky130HD RT (`2.37×`)**. |
| **#3 (P1)** | **`mosaic_chimera_v2_fe`** (`emitter` / `cbc`) | `274.89 kGE` / **`289.9 MHz`** (`emit: 303.8` / `cbc: 549.1`) | `277.89 kGE` / **`64.4 MHz`** (`emit: 66.2` / `cbc: 123.0`) | 4-wide `Stack-RAT` emit muxing + 66-bit bounds check + multi-tier frontend handoff (`mode_key == 0` native RVA23 bypasses this path completely). | **Wave 15B Target:** Parameterized template emitter + unified RVA23 `DµC` Mop Cache (`>= 450+ MHz` N45 / `>= 120+ MHz` Sky130HD). |
| **#4 (P0)** | **`mosaic_tile_l0` (`4-Bank 16 KiB`)** | `132.97 kGE` / **`298.5 MHz`** *(1-bank `W4-MCU`: `408.0 MHz`)* | `137.17 kGE` / **`67.3 MHz`** *(1-bank: `89.3 MHz`)* | Wide per-cycle combinational tag comparison includes low-frequency context metadata (`asid`, `vmid`, `priv`, `virt`, `perm_gen`, `owner_gen`, `hart_id`). | **Wave 15A-3 VERIFIED (Flash-Invalidate):** **`494.6 MHz` R2R N45 (`+65.7%`) / `111.8 MHz` Sky130HD RT (`+66.1%`)**, `8` SRAMs (`18.8 KiB`), **`4/4` SBY k-ind PASS**. |
| **#5 (P1)** | **`mosaic_iq` (`W4-MCU`)** & **`mosaic_rob`** | `258.66 kGE` / **`360.9 MHz`** (`ROB: 81.4 kGE / 365.8 MHz`) | `268.39 kGE` / **`75.7 MHz`** (`ROB: 80.9 kGE / 91.2 MHz`) | Combined tag wakeup broadcast + age-ordered select matrix inside single-cycle `IS` stage. | **Wave 15B / 16A Target:** Split `IS1` wakeup / `IS2` age-select pipeline (`>= 650+ MHz` N45). |
| **#6 (P0)** | **`mosaic_vpu_pipe128` (`L1` 128b / `L2` 256b)** | `334.11` / `635.12 kGE` / **`408.3` / `398.6 MHz`** | `357.23` / `681.22 kGE` / **`86.2` / `87.4 MHz`** | **Bloated by `2×` independent full FP64 `mosaic_fpu` units per 128-bit lane** (`~160 kGE`/lane — ~50% of total VPU area!) + `53×53` FP64 timing ceiling. | **Wave 15A-2 VERIFIED (`VEC_FP64_MODE=1/0`):** `L1` **`175.3 / 148.8 kGE (-47.5%/-55.5%) @ 569.8 / 547.0 MHz` N45 & `159.5 / 138.3 MHz` Sky130HD RT**; `L2` **`307.5 / 281.1 kGE (-51.6%/-55.7%) @ 509.7 / 549.1 MHz` N45**. |
| **Ref (Fast)** | **`mosaic_amo_unit` (`+128b amocas.q`) / `mosaic_alu` / `mosaic_muldiv`** | `10.4 kGE @ 744.0` / `7.75 kGE @ 741.8` / `17.5 kGE @ 614.6 MHz` | `11.5 kGE @ 114.4` / `8.03 kGE @ 162.8` / `18.7 kGE @ 130.6 MHz` | Already clean & compact (`0` `$mul` in MulDiv, `128b amocas.q` at `+1.41 kGE`); single-cycle 64b ALU needs 2-stage split to reach `240 MHz` Sky130HD. | **Wave 15A-1 VERIFIED (`w4_alu_pipe240` + `w4_amo_unit_pipe240`):** `bus_macro` **`242.2 MHz` Sky130HD / `311.0 MHz` IHP**; 3 per-bus variants **`260.2–267.1 / 325.8–329.7 MHz`** (`0` DRC). |

**Strategic Conclusion from the Audit:** `W4-Chimera-MPU` already sustains `8.98–9.07 CM/MHz`, whereas `W8` (`9.63–10.11 CM/MHz`) and `W10` (`9.51–9.92 CM/MHz`) show diminishing single-thread scalar IPC returns relative to `O(W²)` rename/IQ area and clock drag. Therefore, the highest-leverage engineering path for Wave 15+ is:
1. **Crush logic depth to `14–16 FO4`** across `W4-HP` and all bus/Ztso P&R macros (`240 MHz` Sky130HD / `300 MHz` IHP SG13G2).
2. **Strip redundant FP64 vector arrays out of the CPU VPU** (`-45%` to `-60%` VPU area, `+50%` to `+100%` VPU Fmax).
3. **Standardize on three Power-of-2 base tiles (`W1`, `W2`, `W4-HP`)** with strictly adjacent pairwise fusion (`2×W2 ↔ W4` and `2×W4 ↔ W8`) and `6×W4` cohort vector scaling.

---

## 2. Sky130HD 240 MHz (`4.167 ns`) Physical Engineering Budget & Cross-Node Leverage

### 2.1 Anatomy of Wave 14C's `150 MHz` (`6.667 ns`) Sky130HD Ceiling

Post-route OpenRCX timing reports from Wave 14C (`w4_chimera_mpu_bus_macro` at `149.8 MHz` / `6.676 ns` R2R and `variant_{axi4,tilelink,wishbone}` at `150.0–152.3 MHz`) pinpointed four exact physical culprits responsible for the `~2.5 ns` gap to `240 MHz`:

1. **Excess Logic Depth (`25–28` levels):** Single-cycle 64-bit `mosaic_alu` (`xnor2`/`mux2i`/`nor4`/`maj3`/`or4b` carry + barrel shifter + bitmanip mux) consumes **`~4.8 ns` (`~22` levels)** on `Sky130HD`; 4-bank `w4_ztso_snoop_banked` (52-bit PA compare + 4-way age tournament) consumes **`~5.8–6.0 ns`**.
2. **High-Fanout Control Buffer Tree (`0.84 ns` tax):** Unreplicated control signals fanned out through `dfxtp → buf_12 → buf_12 → bufbuf_16 → lpflow_isobufsrc_1 → buf_4`, wasting **20%** of a `4.167 ns` cycle before reaching the first logic gate.
3. **Slow Standard-Cell Leakage into Synthesis:** `sky130_fd_sc_hd__lpflow_*` isolation/low-power buffers and ultra-weak `*_0` cells (e.g., `o21ai_0`) slipped past the Wave 14C don't-use filter.
4. **Honest SDC Discipline Maintained:** Wave 15A **strictly forbids** relaxing clock uncertainty (`0.25 ns` setup / `0.08 ns` hold on `Sky130HD`; `0.20 ns` setup / `0.06 ns` hold on `IHP SG13G2`), omitting OpenRCX SPEF extraction, or waiving `0`-DRC / `hold_WNS >= +0.100 ns` closure. All `240 MHz` / `300 MHz` gains must come from true RTL depth reduction and physical flow engineering.

### 2.2 Explicit `4.167 ns` (`240 MHz` Sky130HD) & `3.333 ns` (`300 MHz` IHP SG13G2) Timing Budget

| Timing Budget Component | `Sky130HD` (`1.80V TT 25°C`, `240 MHz` Target) | `IHP SG13G2` (`1.20V TT 25°C`, `300 MHz` Target) | Wave 15A-1 Physical / RTL Closure Mechanism |
| :--- | :---: | :---: | :--- |
| **Target Clock Period (`T_clk`)** | **`4.167 ns`** (`240.0 MHz`) | **`3.333 ns`** (`300.0 MHz`) | Target `240–260 MHz` Sky130HD / `300–330 MHz` IHP in `run_130nm_pnr.py`. |
| **Flip-Flop `T_clk_to_q` + `T_setup`** | `~0.36 ns` (`0.26 + 0.10`) | `~0.28 ns` (`0.20 + 0.08`) | Fast `dfxtp_2`/`4` launch flops; zero weak `*_0` or `dl*` latches. |
| **Clock Uncertainty (Strict, Unchanged)** | **`0.25 ns`** *(hold: `0.08 ns`)* | **`0.20 ns`** *(hold: `0.06 ns`)* | **Zero SDC cheating** — identical conservative margins to Wave 14B/14C. |
| **Residual CTS Skew & Margin** | `~0.14 ns` | `~0.12 ns` | Balanced CTS + post-GRT/post-route `repair_timing -setup -hold` (`hold_WNS >= +0.100 ns`). |
| **Total Sequential + Clock Overhead** | **`~0.75 ns`** | **`~0.60 ns`** | Fixed floor independent of combinational cone. |
| **Available Combinational + Wire-RC Budget** | **`~3.40 ns`** (**`<= 14–16` levels**) | **`~2.73 ns`** (**`<= 14–16` levels**) | `~0.21–0.24 ns/level` post-route Sky130HD; `~0.17–0.19 ns/level` IHP SG13G2. |
| **Fanout Control Budget (Subset)** | **`<= 0.25 ns`** *(down from `0.84 ns`)* | **`<= 0.20 ns`** | Ban `lpflow_*`/`*_0`/`dl*` in Yosys `abc` & OpenROAD `set_dont_use`; `-max_fanout 8` + RTL control register replication. |
| **Datapath Core Cone (Subset)** | **`<= 3.15 ns`** (`<= 14–15` FO4) | **`<= 2.53 ns`** (`<= 14–15` FO4) | **2-stage `II=1` `w4_alu_pipe240.sv`** (32b lo/hi carry-select + split barrel shift/bitmanip, 100% bit-exact vs. `mosaic_alu.sv`) & **3-stage 14-FO4 `w4_ztso_snoop_banked.sv`** (26b+26b PA compare → 4-ent bank oldest → 4-way binary-tree merge). |

### 2.3 Cross-Node Leverage: Why `15-FO4` Closure at `130nm` Scales Cleanly to `7nm` Without RTL Re-Architecture

Clock frequency in synchronous CMOS is governed directly by `Fmax ≈ 1 / (T_seq_clk + N_FO4 × τ_FO4(node))`. Designing RTL on forgiving `45nm` academic synthesis alone hides `24–30` FO4 combinational cones, wide CAM comparators, and high-fanout control nets that silently cap advanced-node silicon far below its process potential. Conversely, forcing every MosaicRV pipeline stage to close **`<= 14–16 FO4`** under real post-route wire parasitics on open **`130nm`** (`Sky130HD` `240 MHz` / `IHP SG13G2` `300 MHz`) permanently guarantees shallow, wire-friendly microarchitecture that transfers across every foundry generation **with zero RTL pipeline re-architecture**:

| Process Node Class | Indicative Loaded `τ_FO4` *(incl. wire RC)* | Target Pipeline Depth | Target / Projected `Fmax` (`W4-HP` / Macros) | Attribution Status ([`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3) |
| :--- | :---: | :---: | :---: | :--- |
| **`Sky130HD` (`130nm`, `1.80V TT`)** | `~210–230 ps` | `14–16 FO4` | **`242–366 MHz` P&R Macros** *(OoO core blocks `~80–170 MHz` RT)* | **Wave 15A VERIFIED OpenROAD + OpenRCX P&R (`16/16` `0`-DRC)** *(vs. `150–152 MHz` W14C)* |
| **`IHP SG13G2` (`130nm BiCMOS`, `1.20V TT`)** | `~165–185 ps` | `14–16 FO4` | **`311–485 MHz` P&R Macros** | **Wave 15A VERIFIED OpenROAD + OpenRCX P&R (`16/16` `0`-DRC)** *(vs. `206–212 MHz` W14C)* |
| **`90nm` Bulk CMOS** | `~105–125 ps` | `15–16 FO4` | **`450–550 MHz`** | Analytical `FO4` scaling projection |
| **`Nangate45` / `45nm–40nm`** | `~45–55 ps` | `15–16 FO4` | **`386–743 MHz` W15A OoO STA** *(Wave 15B target: `850–1,050+ MHz`)* | **Wave 15A VERIFIED OpenROAD `N45` STA** / `40nm` foundry projection |
| **`28nm` / `24nm` / `20nm` (Planar / FD-SOI)** | `~24–33 ps` | `15–17 FO4` | **`1.5–2.2+ GHz`** | Analytical projection *(Wave 16B `28nm` shuttle target)* |
| **`14nm` / `12nm` / `7nm` FinFET** | `~14–19 ps` | `16–18 FO4` | **`2.8–3.5+ GHz`** | Analytical projection *(zero RTL re-architecture required)* |

---

## 3. Vector Unit FP64 Removal & 2-Phase Split Policy (`VEC_FP64_MODE`)

### 3.1 Why Independent Vector FP64 Arrays Are Removed from CPU Tiles

In Wave 14C, `mosaic_vpu_pipe128` achieved `II=1.00` throughput (`279/279` `L1`, `281/281` `L2`), but instantiating **`2×` full 64-bit `mosaic_fpu` units per 128-bit lane** (`4×` on `N1` `L2`) consumed **`~160 kGE` per 128-bit lane**—nearly half of total VPU logic—while dragging VPU Fmax down to `408 / 399 MHz` (`N45`) and `86 / 87 MHz` (`Sky130HD`).

In MosaicRV's converged platform architecture, **dense throughput FP64 vector/matrix compute is reserved for a future integrated GPU / SIMT compute domain (`MR-X` / dedicated compute accelerator)** rather than duplicated across every general-purpose CPU tile. CPU vector pipelines (`W4-HP`, `W2` DSP, `W1-DSP`) optimize directly for the workloads that dominate embedded, edge-AI, media, networking, and browser/serverless execution:
- **`INT8 / INT16 / INT32 / INT64`** arithmetic, widening multiply-accumulate, shifts, mask, and permutation at **`II=1`**.
- **`FP16` (`Zvfh`), `BF16` (`Zvfbfwma`), and `FP32`** via compact **`24×24` mantissa FMA lanes** (`4×` per 128-bit lane — `~¼` the silicon area and `~½` the logic depth of `53×53` FP64!).
- **1-to-1 `W3C WebAssembly` `v128` SIMD** (`0xFD` prefix through Chimera v2) at full `II=1`.
- **Full Native Scalar FP64 (`D` + `Zfa`) Preserved:** Every `W4-HP` tile retains its dedicated scalar `mosaic_fpu` (`PIPE_FMA_DEEP=1`, `II=1`) for full-rate scalar IEEE-754 double-precision execution.

### 3.2 Parameterized `VEC_FP64_MODE` Policy (Default 2-Phase Split + Optional MCU Trap)

`rtl/core/mosaic_vpu_pipe128.sv` introduces `parameter int unsigned VEC_FP64_MODE = 1` (and clean `fp64_trap_o` signaling integrated through `mosaic_vec_exec_pool.sv`):

| Mode Parameter | Mode Name | Hardware Implementation Inside `mosaic_vpu_pipe128` | `SEW=64` Vector FP Semantics | Target SKU / Product Usage |
| :---: | :--- | :--- | :--- | :--- |
| **`VEC_FP64_MODE = 1`** *(Default)* | **`SPLIT_2PHASE`** | **Zero independent `2×`/`4×` FP64 arrays.** Native `II=1` vector FP uses compact `24×24` `FP32/FP16/BF16` FMA lanes; rare `SEW=64` vector FP ops micro-sequence automatically across a **single shared deeply-pipelined 2-phase FP64 engine** (`1` element/phase split with exact backpressure). | **100% IEEE-754 bit-exact, software-transparent `RVA23` / `Zve64d` compliance** (`0` SW traps, `0` Fmax drag). | **Default on `W4-Chimera-MPU` (`STD` & `N1`), `2×W4↔W8`, `6×W4` Server, and `W2` Full-RVA23.** |
| **`VEC_FP64_MODE = 0`** | **`TRAP`** | **Zero FP64 hardware inside the VPU.** Only native `II=1` `INT8/16/32/64` + `FP32/FP16/BF16` `24×24` FMA + `Wasm v128` + Permute/Mask. | Any `SEW=64` vector FP op cleanly raises `fp64_trap_o` for M/S-mode trap emulation or GPU compute offload. | **Ultra-lean `W1`/`W2` Edge-AI MCUs and GPU-coupled SoCs prioritizing minimum silicon area.** |

### 3.3 Wave 14C Measured Baseline vs. Wave 15A-2 Directly Measured Integrated Signoff (`81a2858f`)

| Sub-Block & Configuration | Wave 14C Measured `N45` (`kGE` / `MHz`) | Wave 14C Measured `Sky130HD` (`kGE` / `MHz`) | **Wave 15A-2 Verified `N45`** *(Integrated `master`)* | **Wave 15A-2 Verified `Sky130HD`** *(RD → Post-RT)* |
| :--- | :---: | :---: | :---: | :---: |
| **`mosaic_vpu_pipe128` `L1` (`128b`, `MODE=1` Split)** | `334.11 kGE` / `408.3 MHz` | `357.23 kGE` / `86.2 MHz` | **`175.27 kGE (-47.5%)`** / **`569.8 MHz (+39.6%)`** | `185.5→189.4 kGE` (**`-48.1%`**) / `137.9 →` **`159.5 MHz (+85.0%)`** |
| **`mosaic_vpu_pipe128` `L1` (`128b`, `MODE=0` Trap)** | *(N/A in W14C)* | *(N/A in W14C)* | **`148.79 kGE (-55.5%)`** / **`547.0 MHz (+34.0%)`** | `156.4→158.9 kGE` (**`-56.2%`**) / `122.0 →` **`138.3 MHz (+60.4%)`** |
| **`mosaic_vpu_pipe128` `L2` (`256b`, `MODE=1` Split)** | `635.12 kGE` / `398.6 MHz` | `681.22 kGE` / `87.4 MHz` | **`307.46 kGE (-51.6%)`** / **`509.7 MHz (+27.9%)`** | `326.9→328.9 kGE` (**`-52.0%`**) / `120.7 →` **`138.4 MHz (+58.4%)`** |
| **`mosaic_vpu_pipe128` `L2` (`256b`, `MODE=0` Trap)** | *(N/A in W14C)* | *(N/A in W14C)* | **`281.13 kGE (-55.7%)`** / **`549.1 MHz (+37.8%)`** | `297.3→299.8 kGE` (**`-56.4%`**) / `117.7 →` **`131.9 MHz (+50.9%)`** |
| **`mosaic_fpu` (Scalar `PIPE_FMA_DEEP=1`, 11-stg split `53×53`)** | `73.90 kGE` / `451.1 MHz` | `79.47 kGE` / `100.4 MHz` | **`95.87 kGE`** / **`742.9 MHz (+64.7%)`** *(merged `fp_unit`: `645.2 MHz`, `2.49×`)* | `105.4→106.8 kGE` / `132.4 →` **`170.0 MHz (+69.3%)`** *(merged `fp_unit`: `145.5 MHz`, `2.37×`)* |

---

## 4. `W4-HP` (`W4-Chimera-MPU` / `MR-MPU-H`) Priority Optimizations (`P0` / `P1` / `P2`)

### 4.1 Priority `P0` — Core Critical-Path Closure (Wave 15A Active Targets)

1. **2-Stage Pipelined `mosaic_rename` (`PIPE_RENAME = (ALLOC_LANES >= 4)`):**
   - Splits the Wave 14C #1 core bottleneck (`168.3 MHz` N45 / `41.0 MHz` Sky130HD on 8-lane `W4`) cleanly across a registered pipeline boundary (`ren_s1_*_q`):
     - **Stage 1 (`Rename-1`):** 8-lane intra-group RAW dependency scan, 8-lane free-list pre-allocation, bank-striping offset calculation, and zero-idiom/move-elimination classification.
     - **Stage 2 (`Rename-2`):** Speculative RAT lookup & update, zero-idiom/move-elimination aliasing, O(1) `br_ckpt` checkpoint snapshot, back-to-back Stage-1↔Stage-2 dependency forwarding, and precise 1-cycle redirect squash (`ren_s1_valid_q <= 0`) guaranteeing zero free-list tag leaks.
   - Retains `PIPE_RENAME = 0` for lean `W1`/`W2` single-cycle paths and requires **all `13/13` rename negative-control mutants KILLED** (`tools/run_rename_controls.py` + `MOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE`).
2. **Deep 2-Stage Split `53×53` Scalar `mosaic_fpu` (`PIPE_FMA_DEEP = 1` on `W4+`):**
   - Splits the `53×53` FP64 mantissa multiplier into two pipelined phases (`27×53` lo/hi partial products + CSA compression → final 106-bit carry-save sum) followed by balanced align/add/LZC/normalize/round stages (`<= 16` logic levels per stage, `II=1`).
   - Enabled on scalar `u_fpu` inside `mosaic_core.sv` for `CORE_ALLOC_N >= 4` using existing valid/ready handshake tracking (backward-compatible ports, `108/108` `mosaic_fpu_zfh_bf16_tb` PASS across `PIPE_FMA=0/1/DEEP`).
3. **Context Flash-Invalidate `mosaic_tile_l0` / `mosaic_tile_l0_bank`:**
   - Strips low-frequency context metadata (`asid`, `vmid`, `priv`, `virt`, `perm_gen`, `owner_gen`, `hart_id`) out of the per-cycle parallel tag comparator, replacing it with active-context tracking registers that trigger a deterministic **1-cycle Flash-Invalidate** of all bank valid bits on any context, privilege, or permission-generation transition.
   - Preserves exact `line_inst_gen`/`line_ver` isolation, all `9/9` `MOSAIC_L0_MUTANT_*` hooks, and **`4/4` `formal/tile_l0_security.sby` k-induction proofs** while targeting `298.5 → >= 500+ MHz` N45 (`67.3 → >= 130–200+ MHz` Sky130HD) — and directly provides the fast flush hook needed for `FS_FUSED_RUN` Tile-L0 mode transitions (§5.3)!

### 4.2 Priority `P1` — Memory Bandwidth, Programmable Frontend & Open Pack Ecosystem

1. **Asymmetric `3 LSU (2 Load + 1 Store)` (`CORE_LSU_2L1S = (CORE_ALLOC_N >= 4)`, Wave 15A-3):**
   - Upgrades `W4+` memory dispatch and execution (`mosaic_dispatch.sv` + `mosaic_core.sv`) from symmetric `2` LSU to **`2 Load + 1 Store` per cycle** — matching real integer/pointer workloads' `~2:1` Load:Store ratio while keeping the 4-bank `1RW` `Tile-L0` strictly within `<= 2 reads + 1 store-update/invalidation` per cycle (**zero 3-read-port SRAM bloat**).
   - Maintains strict program-order age comparison, youngest-older SQ→LQ forwarding, 256-entry Store-Set MDP integration, dynamic `Ztso` replay, and full `Zacas` (`amocas.q`)/`Zabha`/`Zalasr` atomicity (`7/7` dual-mem + `p3` scenarios PASS).
2. **`FUS_LD_PAIR` / `FUS_ST_PAIR` 512-Bit Tile-L0 Dual-Load Fusion (`Pattern 20` & `Pattern 21`, Wave 15B/16A):**
   - Exploits `mosaic_tile_l0`'s 512-bit cache-line width, dual-bank `pa[3]` interleaving, and `CORE_DUAL_DST = 1` to fuse contiguous `ld`/`ld` or `sd`/`sd` (`Pattern 20`) and `ld/st + addi` (`Pattern 21`) into single 128-bit memory µops — delivering up to `2 × 128b` peak load bandwidth across the two Load pipes on prologues, epilogues, struct copies, and matrix kernels with zero extra AGU or SRAM ports.
3. **Parameterized Chimera v2 Templates + Native RVA23 `DµC` Mop Cache (Wave 15B/16A):**
   - Parameterizes `mosaic_chimera_emitter` template entries to shrink template SRAM and host multiple compact guest packs concurrently.
   - Activates `Chimera-DµC` (`256–512` entries, `45`-bit compressed tag, `549.1 MHz` N45) as a first-class **native RVA23 decoded macro-op (`Mop`) cache** (`mode_key == 0`), delivering 4-wide fused native µop rows in 1 cycle while clock-gating raw L1I decode/fusion logic (`-35–45%` frontend dynamic power on hot loops).
4. **Software-Controlled L0 Locality (`Pin-in-L0` / `Bypass-L0` / `Zihintntl`, Wave 15B):**
   - Connects mandatory RVA23 **`Zihintntl`** (`ntl.p1`, `ntl.pall`, `ntl.s1`, `ntl.all`) directly to `Tile-L0` allocation bypass so streaming DMA/AI/copy buffers never pollute hot stack and table entries.
   - Exposes CSR-controlled **`Pin-in-L0`** (`ENABLE_DTCM_MODE` bank locking) for deterministic real-time ISR stacks, constant cryptographic S-boxes, and Wasm linear-memory metadata.
5. **Open Chimera v2 Guest Packs — `W3C WebAssembly` + `eBPF` (Wave 15B/16A):**
   - Extends the verified `R01`-compliant signed pack compiler ([`tools/chimera/pack_compiler.py`](../../tools/chimera/pack_compiler.py)) beyond [`tools/chimera/packs/wasm_core_v1.json`](../../tools/chimera/packs/wasm_core_v1.json) (`210` opcodes) with an open **`ebpf_core_v1.json`** pack targeting hardware-sandboxed packet filtering, telemetry, and kernel-bypass micro-programs. Because `eBPF` is a register-based 64-bit ISA, it bypasses `Stack-RAT` completely and reuses Chimera v2's formally proved **66-bit wrap-safe AGU Bounds Guard** for zero-overhead hardware packet/map memory safety!

### 4.3 Priority `P2` — Large Working-Set Checkpointed SPECint Workload Slices (Wave 16A)

To validate microarchitectural scaling beyond L1-resident benchmarks (`CoreMark`, `Dhrystone`), Wave 16A introduces **Spike-golden (`ZERO QEMU`) deterministic checkpointed workload slices** representative of large-footprint integer workloads:
- **`gcc` slice:** Large instruction footprint, dense indirect branches, and stack-frame churn (stresses `Chimera-DµC`, TAGE/ITTAGE BPU, `FUS_LD_PAIR`, and `2`-stage Rename redirect recovery).
- **`mcf` slice:** Pointer-chasing graph traversal with high L1D/L2 miss rates (stresses `ROB=128`, `3 LSU (2L+1S)`, `LQ=32`, non-blocking MSHRs, `Zihintntl`/L2 prefetcher, and `2×W4↔W8` MLP).
- **`omnetpp` slice:** C++ virtual-dispatch and dynamic allocator churn (stresses Store-Set MDP, SQ→LQ forwarding, `amocas.q` lock-free queues, and indirect branch prediction).
- **`hmmer` slice:** Tight dynamic-programming inner loops with high memory-to-compute intensity (stresses `3 LSU`, `FUS_LD_PAIR`, and `1×/2×128b` lean integer/FP32 VPU).

---

## 5. Power-of-2 3-Tile Converged Product Line & Pairwise Fusion (`2×W2 ↔ W4` & `2×W4 ↔ W8`)

### 5.1 Retirement of Non-Power-of-2 Scalar Widths (`W1.5`, `W3`, `W6`) & Enforcement of Pairwise Fusion

Wave 15+ permanently converges the MosaicRV silicon portfolio by **explicitly retiring non-power-of-2 scalar widths (`W1.5`, `W3`, `W6`) and forbidding 3-way or 6-way scalar core fusion**:
- **Why Retire `W1.5` / `W3` / `W6`:** Non-power-of-2 widths require non-power-of-2 wraparound/modulo indexing (`$mod` synthesis hazards), unbalanced cluster/PRF/L0 bank striping, asymmetric cross-slice fusion tables, and fragmented verification matrices—while offering negligible PPA advantage over clean Power-of-2 scaling.
- **Converged Rule:** Build **only three Power-of-2 base tiles (`W1`, `W2`, `W4-HP`)**, scale single-thread scalar width strictly via **2-way adjacent pairwise fusion (`2×W2 ↔ W4` and `2×W4 ↔ W8`)**, and scale cluster vector throughput via **Same-PC Cohort Vector Broadcast** (`6×128b = 768b` across `6×W4` server clusters)!

### 5.2 Converged 3-Tile Power-of-2 Product Spectrum

| Base Silicon Tile / Scaled Pod | Native MosaicRV Profile | Scalar Geometry (`W / ROB / PRF / LSU`) | VPU Policy (`VEC_FP64_MODE`) | Chimera v2 & Memory Stack | Fusion / Safety / Cluster Modes | Engineering Target Logic (`kGE`) & `Fmax` (`Sky130` / `IHP` / `N45` / `28nm`*) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Tile 1: `W1`** *(Control & Safety MCU)* | **`MR-MCU-1`** *(opt `W1-DSP`)* | `1W` (`2`-peek), `ROB=0/32`, `RF=32/64`, `1` LSU | **`VEC=0` default** *(opt `1×128b` `MODE=0` TRAP)* | `16–32K` ITCM/DTCM (`0` CAM), `Smclic` `<10c` IRQ, precomp 16-ent PMP | Standalone MCU or **`D=2` `MR-S-DCLS` / `TMR`** lockstep (`mode_key=0` locked) | `~45–65 kGE` *(scalar)* / `240+` / `300+` / `950+ MHz` / `1.8+ GHz` |
| **Tile 2: `W2`** *(Edge / Efficiency Core)* | **`MR-EDGE`** | `2W` (`4`-peek), `ROB=64`, `PRF=96–128`, `1–2` LSU | Lean `1×128b` (`MODE=1` or `MODE=0` TRAP) | `32K` L1I/D + `8K` (2-bank) Flash-Inv `Tile-L0`, `2`-wide Chimera v2 FE | Standalone full-RVA23S64 Linux/RTOS core or slice of **`2×W2 ↔ W4` Pod** | `~260–340 kGE` + `72K` SRAM / `240+` / `300+` / `950+ MHz` / `2.0+ GHz` |
| **Pod A: `2×W2 ↔ W4`** *(Tri-Mode Morphic Pod)* | **`MR-RT4-POD`** | Split: `2×` (`2W`, `ROB=64`) ↔ Fused: **`4W`, `ROB=128`** | Shared `1×128b` (`MODE=1`) or `2×128b` split | **Symmetric `2+2` Chimera v2 FE** + splittable/merged `16K` 4-bank L0 + `256K` L2 | **3-in-1:** Split `2×W2` (RVA23 + isolated Wasm/eBPF container!) / Fused `W4` burst / **`D=2` DCLS** | `~540–660 kGE` + `~384K` SRAM / `240+` / `300+` / `850+ MHz` / `1.8+ GHz` |
| **Tile 3: `W4-HP`** *(Flagship Application MPU)* | **`W4-Chimera-MPU` (`MR-MPU-H`, `STD` & `N1`)** | `4W` (`8`-peek Dual-Dst), `ROB=128`, `PRF=160/192`, **`3` LSU (`2L+1S`)** + `FUS_LD_PAIR` | **`STD`:** `1×128b` (`MODE=1`) / **`N1`:** `2×128b` (`MODE=1` shared split FP64) | 2-stg Rename, Deep Split FPU, Flash-Inv `16K` 4-bank L0, `64K/64K` `1RW` L1, `Chimera-DµC` (`Wasm`+`eBPF`+RVA23 Mop) | Standalone MPU (`AXI4`/`TileLink`/`Wishbone`), Dynamic 2T SMT, or slice of **`2×W4↔W8`** / **`6×W4`** | `STD ~580–680 kGE` / `N1 ~700–830 kGE` + `160K` SRAM / `240+` / `300+` / `850+ MHz` / `2.0+ GHz` |
| **Pod B: `2×W4 ↔ W8`** *(Pairwise Server Pod)* | **`MR-S8-POD`** | Split: `2×` `W4-HP` ↔ Fused: **`8W`, `ROB=256`, `6` LSU** | `2×128b` (`256b`) or `4×128b` (`512b`) `MODE=1` | Unified `32K` 8-bank merged L0 in `FS_FUSED_RUN` + `1–2 MiB` ECC L2 | Split `2×W4` (`4T` w/ SMT) ↔ **Fused `W8` (`>10+ CM/MHz` burst target!)** | `~1.25–1.55M GE` + `~1.5 MiB` SRAM / `—` / `—` / `850+ MHz` / `2.0–3.5 GHz` *(28→7nm)* |
| **Cluster: `6×W4`** *(Server / Edge-AI Cluster)* | **`MR-S24-CL`** | **`3 × (2×W4 ↔ W8)`** pairwise pods (`6` tiles, `0` 3-way scalar fusion!) | **Same-PC Cohort Vector Broadcast: `6×128b = 768b`** (`1,536b` on `N1`!) | Coherent directory mesh + `Ztso` snoop-to-`u_lq` MCA + `4–8 MiB` shared LLC | Up to `6×W4` (`12T` SMT), `3×W8` fused bursts, OR **`768b` Cohort Vector** loop broadcast | `3× Pod B` + directory / `—` / `—` / `850+ MHz` / `2.0–3.5 GHz` *(28→7nm)* |

*\*All Wave 15+ logic estimates and `28nm`/`7nm` clocks are engineering targets/projections per [`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3.*

### 5.3 Pairwise Pod Architecture: Symmetric `2+2` Chimera Frontend, Tile-L0 Split/Merge Coherency & `6×W4` Cohort Vector Broadcast

```text
  ┌───────────────────────────────────────── 2×W2 ↔ W4 Morphic Pod ─────────────────────────────────────────┐
  │                                                                                                         │
  │  ┌────────────────────────────────────┐    1-Cycle Pod Ring    ┌────────────────────────────────────┐   │
  │  │          Slice 0 (W2 Tile)         │◄── XCOPY + DROB Ack ──►│          Slice 1 (W2 Tile)         │   │
  │  │  • 2-Wide Chimera v2 FE (mode 0:   │                        │  • 2-Wide Chimera v2 FE (mode != 0:│   │
  │  │    Native RVA23 Linux / RTOS)      │  Symmetric 2+2 FE:     │    Isolated Wasm / eBPF Container  │   │
  │  │  • 2×ALU, 1×LSU, ROB=64, Ztso      │  Split = 2 Concurrent  │    w/ 66b Hardware Bounds Guard!)  │   │
  │  │  • Private 8 KiB (2-bank) Tile-L0  │  Fused = 4W Even/Odd   │  • Private 8 KiB (2-bank) Tile-L0  │   │
  │  └─────────────────┬──────────────────┘                        └──────────────────┬─────────────────┘   │
  │                    └────────► mosaic_core_fusion (FS_FUSED_RUN) + SWMR Xbar ◄─────┘                     │
  │                               • Split: 2× Private 8K L0 + SWMR snoop -> u_lq (Ztso MCA)                 │
  │                               • Transition: 1-cycle Tile-L0 Context Flash-Invalidate + SQ drain         │
  │                               • Fused: Merged 16K 4-Bank (pa[5:4]) L0 + lockstepped ztso_en_c           │
  └─────────────────────────────────────────────────────────────────────────────────────────────────────────┘

  ┌─────────────────────────────────────── 6×W4 Server Cluster Scaling ─────────────────────────────────────┐
  │   [ Pod 0: 2×W4 ↔ W8 ]  ◄═══════════►  [ Pod 1: 2×W4 ↔ W8 ]  ◄═══════════►  [ Pod 2: 2×W4 ↔ W8 ]       │
  │     (Pairwise Scalar)                    (Pairwise Scalar)                    (Pairwise Scalar)         │
  │            │                                    │                                    │                  │
  │            └──────────────────► Same-PC Cohort Vector Broadcast Bus ◄────────────────┘                  │
  │             Single RVV instruction broadcast across 6×128b = 768b VPU (INT8/16/32 + FP16/BF16/FP32)     │
  └─────────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

- **Symmetric `2+2` Chimera Frontend on `2×W2 ↔ W4`:** Because each `W2` slice carries an identical `2`-wide Chimera v2 frontend (`Chimera-DµC` + `SRAM-LUT` + `Stack-RAT` + 66-bit AGU Bounds Guard), **Split Mode** natively executes a full RVA23 Linux/RTOS kernel on Slice 0 (`mode_key == 0`) **simultaneously** with a hardware-sandboxed `W3C WebAssembly` or `eBPF` micro-container on Slice 1 (`mode_key != 0`, `<100 ns` cold start, zero JIT heap, zero shared `DµC` state). On single-thread burst demand, `mosaic_core_fusion` transitions to `FS_FUSED_RUN` and interleaves even/odd fetch across both `2`-wide frontends into a collective **`4`-wide** stream.
- **Tile-L0 Split/Merged Coherency Protocol (`FS_FUSED_RUN`):**
  1. **In `FS_INDEPENDENT` (Split):** Slice 0 and Slice 1 address their local 2-bank (`8 KiB`) `Tile-L0` partitions privately; `mosaic_dualcore_coh_xbar` broadcasts SWMR store invalidations to the peer slice's L1D/L0 and `u_lq` snoop port so multi-hart `Ztso` and `Zacas` (`amocas.q`) maintain strict multi-copy atomicity (MCA).
  2. **On `FUSE` (`FS_STOP_ADMIT → FS_DRAIN_EXPORT → FS_FUSED_RUN`):** Both slices halt admission, drain `u_sq` to coherent L1D/L2, fire Wave 15A's **1-cycle Tile-L0 Context Flash-Invalidate** (clearing all local valid bits cleanly with zero tag scrub stalls), lockstep `ztso_en_c`, and switch L0 bank indexing from local 2-bank to unified **4-bank (`pa[5:4]`) merged `16 KiB`** addressing (or 8-bank `32 KiB` on `2×W4 ↔ W8`).
  3. **On `SPLIT` (`FS_SPLIT_DRAIN → FS_RESTORE` / IRQ / Trap):** Credit-backpressured `mosaic_distributed_rob` drains to an exact architectural commit point, flushes `u_sq`, executes a 1-cycle Tile-L0 Flash-Invalidate, and hands back clean private L0 partitions to both independent harts.
- **`6×W4` Server Cluster Scaling Without Scalar Fusion Bloat:** Scalar core fusion never crosses pod boundaries—each of the `3` pods inside a `6×W4` cluster fuses strictly `2×W4 ↔ W8`. For wide SIMD/AI/DSP loops, the cluster activates **Same-PC Cohort Vector Broadcast** (`docs/architecture-review.md`), broadcasting one fetched/decoded RVV vector stream across all six `W4-HP` tiles' lean no-FP64 VPUs to form a **`6 × 128b = 768-bit`** (`STD`) or **`6 × 256b = 1,536-bit`** (`N1`) coherent vector execution array with zero cross-pod scalar rename or bypass wiring!

---

## 6. Phased Execution & Prototype Tapeout Plan (`Wave 15A → Wave 15B → Wave 16A → Wave 16B`)

Every wave preserves MosaicRV's non-negotiable signoff discipline: `make PROFILE=p0..p3 lint` + `p3 lint-slang` (`0` warnings), `make check-docs` + `make check-records` + `docs/` byte-frozen, `0` `$mod`/`$div`/`$dlatch`, SymbiYosys formal proofs + negative-control mutant kills, `ZERO QEMU` Spike-golden verification with exact `timed_instret`, and honest OpenROAD + OpenRCX SPEF physical reporting.

| Phase | Core Engineering Deliverables | Hard Verification & Physical Exit Gates | Status |
| :--- | :--- | :--- | :---: |
| **Wave 15A** *(Verified Integrated Signoff `81a2858f`)* | **15A-1:** `w4_alu_pipe240.sv` (`15-FO4` 2-stg ALU), 3-stg `14-FO4` `w4_ztso_snoop_banked.sv`, pipelined `w4_amo_unit_pipe240.sv`, zero `lpflow`/`*_0` flow across all `16/16` 130nm P&R macros.<br>**15A-2:** Removed independent FP64 arrays from `mosaic_vpu_pipe128` (`VEC_FP64_MODE=1` 2-phase split default + `MODE=0` trap); 11-stage split `53×53` `mosaic_fpu` (`PIPE_FMA_DEEP=1`).<br>**15A-3:** 2-stage `mosaic_rename` (`PIPE_RENAME=1`), Flash-Invalidate `mosaic_tile_l0`, scalar `PIPE_FMA_DEEP=1` (`FP_SLOTS=16`), asymmetric **`3 LSU (2L+1S)`** (`CORE_LSU_2L1S`).<br>**15A-4:** Converged Wave 15+ roadmap, ECE 551/552 design notes, `w4_chimera_mpu_{std,n1}.json` sync & signoff closeout. | • **PASS:** `16/16` 0-DRC / 0-Hold (`>= +0.169 ns`) 130nm macros (`11.59 MB < 15 MB`, unchanged SDC): `bus_macro` **`242.2/311.0 MHz`**, 3 per-bus variants **`260.2–267.1 / 325.8–329.7 MHz`**, banked Ztso **`271.1/335.6 MHz`** Sky130HD/IHP.<br>• **PASS:** `vpu_pipe128` `L1` **`175.3 / 148.8 kGE (-47.5%/-55.5%) @ 569.8 / 547.0 MHz` N45 (`159.5/138.3 MHz` Sky130 RT)**; `fpu_deep` **`742.9/170.0 MHz`** (merged `fp_unit` **`645.2/145.5 MHz`**); `1,430/1,430` VPU + `432/432` FPU TBs PASS.<br>• **PASS:** `rename_W4` **`386.4–395.1 MHz` R2R N45 (`2.30×`)** (`13/13` mutants KILLED); `tile_l0_4bank` **`494.6 MHz` R2R N45 (`+65.7%`, `4/4` SBY k-ind)**; `32/32` SBY PASS; **`42/42` 7-tier Spike-golden PASS** (`W4-MPU` **`9.16–9.17 CM/MHz`**, `7/7` `amocas.q`). | **DONE & VERIFIED** ([report](wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md)) |
| **Wave 15B** *(`2×W2↔W4` Fusion, `W1`/`W2` 130nm P&R & Open Packs)* | • Live **`2×W2 ↔ W4` Pairwise Morphic Pod** (`mosaic_morphic_pod`: interleaved `2+2` Chimera FE, dependency-chain granule steering + `XCOPY`, `DROB` commit, `FS_FUSED_RUN` Tile-L0 split/merge Flash-Invalidate, `D=2` DCLS lockstep).<br>• Full-core **`W1` (`MR-MCU-1`)** & **`W2` (`MR-EDGE`)** macro-hierarchical `130nm` OpenROAD P&R with open SRAM macros (`Sky130HD` `240 MHz` / `IHP SG13G2` `300 MHz` targets).<br>• `Pin-in-L0` / `Bypass-L0` (`Zihintntl`), parameterized Chimera templates, native RVA23 `DµC` Mop Cache, and open **`ebpf_core_v1.json`** pack (`R01`-clean). | • Spike `-p2` live `Split ↔ Fused ↔ DCLS` mode-switch & multi-hart **`Ztso` litmus suite** (`MP`/`SB`/`IRIW`/`LB-TSO`) PASS.<br>• Live concurrent `2×W2` demo: Slice 0 native RVA23 + Slice 1 isolated Wasm/eBPF micro-container (`0` cross-slice leak).<br>• Full-core `W1`/`W2` `0`-DRC / `0`-Hold macro-hierarchical 130nm P&R closure with real SRAM timing arcs. | **Planned** |
| **Wave 16A** *(Large Workloads, `FUS_LD_PAIR`, `2×W4↔W8` & FPGA Multi-Container)* | • Checkpointed large working-set Spike-golden SPECint slices (**`gcc`, `mcf`, `omnetpp`, `hmmer`**) + private `512 KiB–1 MiB` ECC L2 + `Zicbop` spatial/stride prefetcher.<br>• **`FUS_LD_PAIR` / `FUS_ST_PAIR`** (`Pattern 20`) 512b-line dual-load fusion + `FUS_LDST_POSTINC` (`Pattern 21`).<br>• Live **`2×W4 ↔ W8` Pairwise Server Pod** + **`6×W4` Same-PC Cohort `768b` Vector Broadcast** RTL verification.<br>• Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) multi-container hardware Wasm + eBPF live FPGA SoC demo. | • Verified Spike-golden IPC & MPKI characterization across `gcc`/`mcf`/`omnetpp`/`hmmer` on `W4-HP` (`3 LSU` + `FUS_LD_PAIR`) and `2×W4↔W8`.<br>• `2×W4↔W8` fused burst `> 10.0 CM/MHz` + `6×W4` cohort `768b` VPU functional & timing closure (`>= 850 MHz` N45).<br>• Real `GW5A` synthesis + live UART/DDR3 multi-container Wasm/eBPF FPGA verification (`0` framing/OOB errors). | **Planned** |
| **Wave 16B** *(130nm Full-Core Tapeout & `65/28nm` Shuttle Eval)* | • **130nm Open-Silicon Full-Core Tapeout Package** (`IHP SG13G2` / `Sky130HD`): full `W1`/`W2` (and `W4-HP` macro-hierarchical SRAM floorplan) with padring, PLL/clock tree, open SRAM macros, DRC/LVS/antenna/IR-drop signoff, and silicon bring-up firmware.<br>• **`65nm` / `28nm` Shuttle Evaluation Package:** Directly port Wave 15A's `15-FO4` RTL onto commercial/MPW `65nm`/`28nm` node packs (`products/w4_chimera_mpu/nodes/foundry_28nm_12nm/`) with SECDED ECC, MBIST, UPF power domains, and `2×W4 ↔ W8` pod timing closure (`1.5–2.2+ GHz` `28nm` target). | • Tapeout-ready GDSII/OASIS signoff checklist (`0` DRC, `0` LVS, `0` hold, full corner STA `SS/TT/FF`, IR-drop & EM clean) for 130nm prototype shuttle.<br>• Synthesized/closed `65nm`/`28nm` physical feasibility report confirming zero RTL re-architecture from `130nm` `15-FO4` closure. | **Planned** |

---

*Wave 15A Signoff Complete: Full independent integrated verification (`81a2858f`), OpenROAD STA/P&R audits, 7-tier Spike-golden tables, and the Anti-Over-Pipelining Audit are published in [`results/reports/wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md`](wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md).*
