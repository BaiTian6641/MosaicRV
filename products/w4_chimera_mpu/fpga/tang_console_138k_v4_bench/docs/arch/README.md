# W1.5-Chimera-MCU & Tang Console 138K v4.5 Architecture Hub

> **Product Lineage:** Canonical MosaicRV **W1.5-Chimera-MCU (`MR-MCU-1`, Product ID `0x57314D43`)** Mid-Performance IoT MCU Baseline & **Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) v4.5 Zero-Dark-Silicon Wave A+B Framework**
> **Architectural Thesis:** **One Unified Dual-Issue RV64IMACBFV Execution Backend (`2×` Canonical `mosaic_alu` + Disaggregated Dual-Lane IEEE-754 VPU/FPU `RV64F+Zfh+Zfbfmin` + Shared Non-Blocking SRT-4 `FDIV/FSQRT`)** + **Pure `R01 == 0` 2-Way `2048`-Entry Paired `Chimera-DµC` & 2-Wide Streamed Microcoded Chimera-Nano Frontend + Shared Native+Guest BPU** + **Split-Channel `SoC_IPs` AXI4 Smart Hub + Split I-Side (`BootROM + W25Q64 HW XIP + 32 KiB XIP$ & Prefetcher + 32 KiB L1 I$`) / D-Side (`Hybrid 2+2 KiB Canonical mosaic_tile_l0 L0/Hard-RT DTCM + 64 KiB CWF L2 + 1 GiB Physical DDR3`) Memory Hierarchy** + **Zero-Dark-Silicon ICG/SRAM Power Gating**

---

## 1. Executive Navigation

This directory is the single authoritative architectural reference for both the **Tang Console 138K v4.5 live-silicon FPGA prototype** and the **W1.5-Chimera-MCU (`MR-MCU-1`) 55 nm `ICsprout55` / 130 nm ASIC product**. Every module boundary, pipeline stage, CSR encoding, memory tier, security invariant, and FPGA-to-ASIC macro binding is documented end-to-end with zero piecemeal assumptions.

### Specification Suite

| Document | Scope & Technical Authority |
| :--- | :--- |
| **[W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md)** | Product lineage (`v4.5 FPGA` ↔ `W1.5-MCU` ↔ `W2-MCU` ↔ `W2 Pod`), 3-layer modular RTL hierarchy (`rtl/mcu_core/`, `rtl/mem/`, `rtl/soc/`), dual-issue 6-stage overlapped pipeline + shared Native+Guest `mcu_bpu`, **Disaggregated Dual-Lane IEEE-754 VPU/FPU + Independent `32×64b` NaN-Boxed FPR + 32-bit In-Order Scoreboard + SRT-4 `FDIV/FSQRT`**, Zero-Dark-Silicon power gating (`u_icg_warm_root`, `u_icg_vpu_fp`, `PWR_STAT 0x7DF`), honest `MISA=0x8000_0000_0000_1127`, 55 nm `ICsprout55` PPA (`555.04 kGE`), and `W25Q64` flash partition table. |
| **[CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)** | Canonical **Shared-Backend + 2-Wide Streamed Pipelined Microcoded Chimera-Nano Frontend** specification: `R01 == 0` invariant, R16 Castagnoli CRC-32C fail-closed pack lifecycle, `2× 256×64` LUT+TPL SRAM bit formats, **2-way `2048`-entry Paired `Chimera-DµC` (`20` BSRAMs)**, unlocked Guest Pipe-1 dual-issue (`P0+P1` + `F1`/`F2` fusion), Wasm `f32.*` hardware path (`R01==0`), Banked `u_id_rf` (`512×64b`, Host Bank `0` + Guest Banks `1..15`), Wasm Stack-RAT & ARM Thumb-2 GPR + `ENABLE_FLAG_TAPS` NZCV mapping, and formal security matrix. |
| **[MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)** | Complete Split I-Side / D-Side Memory, AXI4 Smart Hub & Boot Specification: `16 KiB` Stage-0 BootROM + On-Chip RAM (`0x8000_0000..0x8000_3FFF`), `W25Q64` `8 MiB` Hardware XIP Controller (`0x2000_0000`, `.fs` at `0x00_0000`, `CHM5` Wasm at `0x58_0000`, `MRV4` FW at `0x60_0000` + CRC-32C + UART rescue fallback), **`32 KiB` Hardware XIP Cache + Next-Line Stream Prefetcher**, `32 KiB` L1 I-Cache, **Split-Channel `3M × 4S` `SoC_IPs` AXI4 Smart Hub**, **Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`, `2 KiB` 2W L0 + `2 KiB` 0-miss Hard-RT DTCM @ `0x4003_F000`)**, `64 KiB` CWF WB L2, `1 GiB` physical DDR3 EMIF CDC, and 55 nm / 130 nm ASIC SRAM/TCM mapping. |

---

## 2. Publication-Grade Architectural Block Diagrams (`diagrams/`)

All four vector diagrams are generated reproducibly in dark-mode ISSCC / HotChips technical notation by [`diagrams/gen_w1_arch_diagrams.py`](./diagrams/gen_w1_arch_diagrams.py) (**`4/4 QA PASS`**), preserving the MosaicRV flagship visual language (**`★ Cyan Border = MosaicRV Innovation`**):

| # | Diagram | Architectural Focus |
| :---: | :--- | :--- |
| **01** | **[`01_w1_mcu_soc_architecture.svg`](./diagrams/01_w1_mcu_soc_architecture.svg)** | **Full W1.5-MCU / Tang Console 138K v4.5 SoC & Peripheral Architecture** — Hard `PLL_L[0]` (`5/5` clocks `0.000 ns` Setup+Hold TNS, `10.000 MHz` Core `ODIV0=125`, Fmax `10.754 MHz`), modular `mcu_core_top` + Dual-Issue Shared RV64IMACBFV Backend + **Disaggregated Dual-Lane IEEE-754 VPU/FPU** + 2W Paired `Chimera-DµC` (`100,767` LUT+ALU [73%], `61,293` CLS [89%], `259` BSRAM [77%], `24` DSP [9%]), Split-Channel `3M × 4S` AXI4 Smart Hub, Split I-Side (`16 KiB` Stage-0 BRAM/RAM + `W25Q64` HW XIP + `32 KiB` XIP$ & Prefetcher + `32 KiB` L1 I$) & D-Side (**Hybrid `2+2 KiB` Canonical L0/DTCM** + `64 KiB` CWF L2 + `1 GiB` DDR3 EMIF), and board peripherals. |
| **02** | **[`02_w1_mcu_core_shared_backend_pipeline.svg`](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)** | **6-Stage Dual-Issue Overlapped Pipeline + Disaggregated Dual-Lane VPU/FPU** — 0-cycle Native Bypass (`mode_key == 0`) and 2-Wide Chimera-Nano Frontend (`mode_key != 0`) merge into **ONE shared `u_id_rf` (16-Bank `512×64b` + `32×64b` NaN-Boxed FPR + 32b FP Scoreboard) → `u_ex_stage` (`2×` Canonical `mosaic_alu` + `mosaic_branch_cmp` + 16-DSP MulDiv) → `u_lsu_1p5` (Hybrid `2+2 KiB` L0/DTCM + Coalescing Posted STB + Inline `I08`) → Disaggregated Dual-Lane `u_vpu_128` (`8` DSPs, `2× FP32 FMA/c`, `3.68×` dual gain, `31.9×` FIR, SRT-4 DivSqrt, `u_icg_vpu_fp`)**. |
| **03** | **[`03_chimera_nano_microcode_frontend_flow.svg`](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)** | **Chimera-Nano `R01 == 0` Microcoded Translation Frontend & Instruction Walk-Throughs** — R16 Castagnoli CRC-32C fail-closed pack lifecycle, unmodified canonical `mosaic_chimera_nano_mcu_fe`, 2-Way `2048`-Entry Paired `mcu_bsram_uoc`, 2-Wide `mcu_chimera_ucode_seq`, Banked `u_id_rf`, concrete Wasm (`i32`, `v128`, `f32.*`) & Thumb-2 walk-throughs, and formal security matrix. |
| **04** | **[`04_memory_xip_l0_l2_ddr3_datapath.svg`](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)** | **Split I-Side & D-Side Memory Hierarchy, Hybrid L0/DTCM, Boot Flow & Address Map** — I-Side (`16 KiB` Stage-0 BRAM → `W25Q64` HW XIP → `32 KiB` XIP$ + Prefetcher → `32 KiB` L1 I$) and D-Side (`1.5-LSU` → **Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` L0/Hard-RT DTCM** → `64 KiB` CWF WB L2 → `1 GiB` DDR3 `256b` CDC), monotonic 4-combo ablation ladder, and 64-bit physical address + `W25Q64` partition map. |

### Inline Diagram Previews

#### 01. W1.5-MCU / Tang Console 138K v4.5 SoC Architecture
![W1-MCU SoC Architecture](./diagrams/01_w1_mcu_soc_architecture.svg)

#### 02. 6-Stage Dual-Issue Pipeline & Disaggregated Dual-Lane VPU/FPU
![W1-MCU Shared Backend Pipeline](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)

#### 03. Chimera-Nano Microcoded Translation Frontend (`R01 == 0`)
![Chimera-Nano Microcode Frontend Flow](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)

#### 04. Split I-Side / D-Side Memory, Hybrid L0/DTCM, XIP & DDR3 Datapath
![Split Memory, XIP, L0, L2 & DDR3 Datapath](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)

---

## 3. Architecture-at-a-Glance Summary

| Dimension | Tang Console 138K v4.5 (Wave B) FPGA Framework | W1.5-Chimera-MCU (`MR-MCU-1`) 55 nm ASIC Target |
| :--- | :--- | :--- |
| **Product / Architecture ID** | `MVENDORID="MSRV"`, `MARCHID=4`, `MIMPID="NAN4"` | `SKU_W1_CHIMERA_MCU`, Product ID `0x57314D43` (`"W1MC"`) |
| **Base ISA & Honest `MISA`** | `RV64IMACBF + Zfh + Zfbfmin + Zicond + Zabha/Zacas + Zicsr/Zifencei/Zicntr` + `VLEN=128` Disagg Dual-Lane VPU/FPU (`VEC_FP64_MODE=0`; **`MISA = 0x8000_0000_0000_1127`**, `F=1, B=1, V=0`) | `RV64IMCB[F]` + optional Disaggregated Dual-Lane VPU/FPU (`VEC_FP64_MODE=0`) |
| **Pipeline & Branch Prediction** | Dual-issue 6-stage in-order (`IF1→IF2→ID/RF→EX→MEM→WB`) + 32-bit in-order FP scoreboard (ZERO OoO!) + **Shared Native+Guest `mcu_bpu`** (`96.2–98.3%` live accuracy) | Same strictly in-order W1.5 pipeline + 32-bit FP scoreboard |
| **Chimera-Nano Frontend** | Unmodified canonical `mosaic_chimera_nano_mcu_fe` + **2-Way `2048`-Entry Paired `Chimera-DµC` (`20` BSRAMs)** + **2-Wide Guest Dual-Issue (`P0+P1`)** + `F1`/`F2` Macro Fusion + Wasm `f32.*` HW path (`R01 == 0`) | Canonical `mosaic_chimera_nano_mcu_fe` + `u_icg_warm_root` (`CKGTX2_9TSVT`) + `sram_sleep_en` |
| **Shared Execution Backend** | 16-Bank `u_id_rf` (`512×64b`, 4R2W LVT) + Independent `32×64b` NaN-Boxed `u_fpr_rf`, **2×** Canonical `mosaic_alu`, Canonical `mosaic_branch_cmp`, `16-DSP` `mcu_muldiv_dsp`, `mcu_lsu_1p5` (Hybrid `2+2 KiB` L0/DTCM), **`8-DSP` Disaggregated Dual-Lane VPU/FPU + Shared Non-Blocking SRT-4 `FDIV/FSQRT`** (`u_icg_vpu_fp`) | Canonical `mosaic_decoder`, `mosaic_alu`, `mosaic_muldiv`, `mosaic_branch_cmp/target`, `mosaic_fpu` semantics, `2× CKGTX2_9TSVT` ICGs |
| **Interconnect & I-Side Memory** | Split-Channel `3M × 4S` AXI4 Smart Hub (`26.2M` txns, `0` errs) + `16 KiB` Stage-0 BootROM/RAM → `W25Q64` HW XIP (`MRV4` `269,504 B` @ `0x2060_0000`) → `32 KiB` XIP$ + Prefetcher (`99.0%` hit) → `32 KiB` L1 I$ (`99.7%` hit) | `4–32 KiB` 1RW ITCM + optional L1 I$ + QSPI XIP Flash controller |
| **D-Side Memory Hierarchy** | `1.5-LSU` (Coalescing STB) → **Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`, `1.25 cyc/op` L0 + `0`-miss Hard-RT DTCM @ `0x4003_F000`)** → `64 KiB` CWF WB L2 → `1 GiB` Physical DDR3 | Canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`) + `ics55_ecos_sram_*` 1RW hard macros |
| **Clocking, Locked P&R & 55 nm PPA** | `PLL_L[0]`: **`10.000 MHz` Core (`ODIV0=125`, Fmax `10.754 MHz`)**, `48.077 MHz` USB (`97.63 MHz`), `312.5 MHz` DDR3 / `78.125 MHz` UI (`104.72 MHz`); **5/5 clocks TRUE `0.000 ns` TNS**, `100,767` Logic (`73%`), CLS `89%`, `33,882` Regs (`25%`), `0` Latches, `259` BSRAM (`77%`), `24` DSP (`9%`) | **55 nm `ICsprout55_9TSVT` (`mcu_core_top` v4.5):** **`555.04 kGE`** (`0.7993 mm²`, `16,315` FFs, `2× CKGTX2_9TSVT`, `101` abstract `$mem_v2` macros, `0` latches) |
| **Governance & Security** | `R01 == 0`, `R16` fail-closed CRC-32C, `I08` 66b bounds guard, `I16` WDT, `0 $dlatch/$div/$mod`, Verilator `-Wall` clean | Same invariants + SymbiYosys proofs + `W2 Pod` DCLS lockstep |

---

## 4. Measured Live Physical Silicon Validation (`[SILICON-LOCK]`)

Verified on **physical Sipeed Tang Console 138K silicon (`GW5AST-LV138PG484AC1/I0` @ `10.000 MHz`)** after permanent triple-region **`Winbond W25Q64`** burn (`0x00_0000` `.fs` + `0x58_0000` `CHM5` + `0x60_0000` `MRV4` XIP), autonomous cold boot (`JEDEC=0xEF4017`, `DDR3_REAL=1 CALIB=1`, `VPU_AUDIT=1 FPU_AUDIT=1 DTCM_OK=1`), and single-fd UART capture (`results/evidence/uart_live_silicon.log`, `[COLLECT] STRICT PER-ENGINE VALIDATION: ALL PASS!`):

| Validation Domain | Measured Physical Silicon Result (`10.000 MHz`, `L2_LAT=5` unless noted) |
| :--- | :--- |
| **Disaggregated VPU/FPU (`vputest 10/10`)** | **`10/10 PASS`** (`misa=0x8000000000001127`, `f1..f10 PASS`); **`3.68×` Dual-Lane FP speedup** (`dep32=140` vs `dual32=38` cyc, `fp_dual2=20`, `fp_dual_mix=5`, `nb_div=49`), **`31.4×–31.9×` 64-tap FP32 FIR speedup** (`107,118–108,760` vs `3,407` cyc), W3C Wasm `f32.*` HW (`6,953` cyc, `0x40EB78B4`)! |
| **Hybrid L0/DTCM & Power Gating (`l0bench`)** | **`[L0BENCH DTCM]`:** `256/256` DTCM hits, **`0` DTCM misses** under `256` Way-0 thrash misses (`data_ok=1 PASS`) · **`[L0BENCH ISOLATION]`:** `dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=3 PASS` · **`PWR_STAT`:** `WARM_CLKEN=0 VPU_FP_CLKEN=1 SRAM_SLEEP=1 FP_OPS=12236 FP_DUAL2=86 FP_DUAL_MIX=5146` |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | W1.5 Native (`-O3`): **`4.283 CM/MHz`** (`IPC = 1.126`, `1,167,401` cyc) · Baseline (`-O2`, `L0=ON`): **`3.393 CM/MHz`** (`IPC = 1.118`, **`2.971×`** vs `L0=OFF`) · Chimera-HW Thumb-2: **`1.181 CM/MHz`** (`14.76×` vs `wasm3`) · Chimera-HW Wasm: **`0.849 CM/MHz`** (`10.59×` exec / `10.10×` total vs `wasm3`, `99.05%` UOC, `94.98%` BPU, `0 B` heap) |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | W1.5 Native (`-O3`): **`1.118 DMIPS/MHz`** (`IPC = 0.961`) · Baseline (`-O2`, `L0=ON`): **`1.084 DMIPS/MHz`** (`2.252×` vs `L0=OFF`) · Chimera-HW Wasm: **`0.259 DMIPS/MHz`** (`13.63×` vs `wasm3`) · Chimera-HW Thumb-2: **`0.209 DMIPS/MHz`** (`11.00×` vs `wasm3`) |
| **3-Tier Memory (`cachebench`) & AXI4/XIP$** | Pointer-chase: `<= 2 KiB` **`1.25`**, `3..64 KiB` **`12.12`** (`T3 == T2`), `128 KiB..1 MiB` **`16.17`** (`T3 == T2`, `0.00 cyc/op` L0 miss penalty!); `AXI4_SMART_HUB_TXNS=26,188,666` (`0` errs); L1 I$ `99.7%` hit; XIP$ `99.0%` hit (`82.4%` prefetcher hit) |
| **3D Cube & GBA Emulator (`gba_emu.wasm`)** | 3D Cube HW Wasm: **`635,737` cyc** (`585,152` `l0bench T3`, **`14.5×`** vs `wasm3`, `0xEBC79F04`) · `thumb.gba`: **`11,196/11,196`** `r7=0` `0x7CB92381` (`19.81M` cyc, `98.59%` UOC, `98.10%` BPU, **PASS**) · `hello.gba`: **`9,677/9,677`** `r7=0` `0x9FBB1937` (`18.40M` cyc, `98.71%` UOC, `98.26%` BPU, **PASS**) |
| **FreeRTOS (MIT, `1 kHz`) & Security (`6×3`)** | Idle 1 kHz ISR jitter avg **`24.9 µs`** (`p99 = 26.0 µs`); under Wasm load avg **`27.2 µs`**; `taskYIELD` exact **`577` cyc (`57.7 µs`, `0`-cyc spread)**; `showdown 6×3` ALL PASS (`6/6` `HW_CONTAINED`, `CANARY_CORRUPT=0`) |

---

## 5. Reproducing Diagrams & Running the Visual QA Gate

```bash
# 1. Regenerate all 4 SVGs + run strict XML / bounding-box / overlap QA checks (4/4 QA PASS)
python3 -B docs/arch/diagrams/gen_w1_arch_diagrams.py --qa

# 2. Render 1800px high-resolution PNG proofs for visual inspection (macOS)
mkdir -p /tmp/w1_svg_qa
for f in docs/arch/diagrams/*.svg; do
  /usr/bin/qlmanage -t -s 1800 -o /tmp/w1_svg_qa "$f"
done
```

> **Synchronization Status (`[RTL-INTERFACE-LOCK]` + `[SILICON-LOCK]` VERIFIED):** Synchronized **100% bit-for-bit** against the locked `feat/gw5a-mini-mosaic-v4` v4.5 Wave B RTL, permanent triple-region `W25Q64` XIP map (`0x00_0000` `.fs` / `0x58_0000` `CHM5` / `0x60_0000` `MRV4`), Official Gowin EDA `10.000 MHz` (`ODIV0=125`, `5/5` clocks TRUE `0.000 ns` Setup+Hold TNS, `0` latches, `100,767` LUT+ALU, `61,293` CLS, `259` BSRAM, `24` DSP) P&R reports (`results/evidence/gowin_v4_{pnr.rpt.txt,sta.tr,syn_rsc.xml}`), 55 nm `ICsprout55_9TSVT` PPA (`results/evidence/w15_55nm_ppa.json`), and live physical Tang Console 138K silicon telemetry (`results/evidence/uart_live_silicon.log`).
