# W1.5-Chimera-MCU & Tang Console 138K v4.6 Architecture Hub

> **Product Lineage:** Canonical MosaicRV **W1.5-Chimera-MCU (`MR-MCU-1`, Product ID `0x57314D43`)** Mid-Performance IoT MCU Baseline & **Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) v4.6 High-Issue Chimera-Nano + Zero-Inversion L2 Framework**
> **Architectural Thesis:** **One Unified Dual-Issue RV64IMACBFV Execution Backend (`2×` Canonical `mosaic_alu` + Disaggregated Dual-Lane IEEE-754 VPU/FPU `RV64F+Zfh+Zfbfmin` + Shared Non-Blocking SRT-4 `FDIV/FSQRT`)** + **Pure `R01 == 0` 4-Entry Sliding-Window Chimera-Nano Frontend (Peak 3 Guest Ops / 2 µops/cyc, Full 16-Bank Pipe-1, 8-Slot Stack-RAT, Thumb-2 HW RAS, Non-Draining Cold Fill)** + **Split-Channel `3M × 4S` AXI4 Smart Hub + Split I-Side (`16 KiB` Stage-0 BRAM + `W25Q64` HW XIP + `32 KiB` XIP$ & Prefetcher + `32 KiB` L1 I$) / D-Side (Core-Internal Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` L0/Hard-RT DTCM + `64 KiB` `2048×32B` Zero-Inversion WB L2 with Victim WBB & Stride Prefetch + `1 GiB` Physical DDR3)**

---

## 1. Executive Navigation

This directory is the single authoritative architectural reference for both the **Tang Console 138K v4.6 live-silicon FPGA prototype** and the **W1.5-Chimera-MCU (`MR-MCU-1`) 55 nm `ICsprout55` / 130 nm ASIC product**. Every module boundary, pipeline stage, CSR encoding, memory tier, security invariant, and FPGA-to-ASIC macro binding is reconciled single-source against frozen v4.6 RTL, official Gowin EDA P&R/STA/Synthesis XML, and live physical silicon telemetry.

### Specification Suite

| Document | Scope & Technical Authority |
| :--- | :--- |
| **[W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md)** | Product lineage (`v4.6 FPGA` ↔ `W1.5-MCU` ↔ `W2-MCU` ↔ `W2 Pod`), 3-layer modular RTL hierarchy (`rtl/mcu_core/`, `rtl/mem/`, `rtl/soc/`), strictly in-order 6-stage dual-issue pipeline + shared Native+Guest `mcu_bpu` (`56b` BTB, `8`-entry RAS shared with Thumb-2), **Disaggregated Dual-Lane IEEE-754 VPU/FPU (`8` DSPs: `4` Int + `2×2` FP) + `32×64b` NaN-Boxed `u_fpr_rf` (`12` BSRAMs) + 32-bit FP Scoreboard + SRT-4 `FDIV/FSQRT`**, Zero-Dark-Silicon power gating (`.ICG_EN(0)` on GW5A FPGA vs `2× CKGTX2_9TSVT` on 55 nm ASIC, CSRs `0x7DF..0x7E1`), honest `MISA=0x8000_0000_0000_1127`, locked GW5A `10.000 MHz` 5/5 `0.000 ns` STA + P&R ledger, and `W25Q64` flash partition table. |
| **[CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)** | Canonical **Shared-Backend + High-Issue v4.6 Microcoded Chimera-Nano Frontend** specification: `R01 == 0` invariant, R16 Castagnoli CRC-32C fail-closed pack lifecycle, `2× 256×64` LUT+TPL SRAM bit formats, **4-entry in-order sliding descriptor FIFO (`gbuf_q[0..3]`)** enabling **peak 3 Guest Ops / 2 µops/cycle**, 0-cycle marker elision, cached `br`/`else` targets, **Zero-BSRAM Full-16-Bank Pipe-1 Unlock (`2`-wide `FE_STREAM_CALL_SETUP`)**, 0-cycle guest Load-Use EX bypass + arbitrary `W1g` consts, **Thumb-2 hardware 8-RAS (`1c` return)** + 1-µop imm-shift carry + 2-µop streamed reg-shifts, 2-deep guest branch speculation + non-draining cold UOC fill, **8-Slot Stack-RAT (`x16..x23`, `TOS>8` spill)**, 1-µop `i32.load`/`LDR`, and formal security matrix. |
| **[MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)** | Complete Split I-Side / D-Side Memory, `3M × 4S` AXI4 Smart Hub & Boot Specification: `16 KiB` Stage-0 BootROM + On-Chip RAM (`0x8000_0000..0x8000_3FFF`), `W25Q64` `8 MiB` Hardware XIP Controller (`0x2000_0000`, `5.00 MHz` SPI, `.fs` `5,283,840 B` at `0x00_0000`, `CHM5` `1,490 B` at `0x58_0000`, `MRV4` `270,048 B` CRC `0x7C394FCF` at `0x60_0000` + UART rescue fallback), **`32 KiB` 2-Way XIP Cache + Stream Prefetcher (`19` BSRAMs)**, `32 KiB` L1 I-Cache (`17` BSRAMs, `80 MB/s`), **Core-Internal Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` (`32` BSRAMs inside `u_lsu_1p5`, `2 KiB` L0 + `2 KiB` 0-miss Hard-RT DTCM @ `0x4003_F000..0x4003_F7FF`)**, **`64 KiB` `2048×32B` Zero-Inversion WB L2 (`34` BSRAMs, Direct `ST_TAG_CHK` Miss Launch, 1-Entry Non-Blocking Victim WBB, Single-Beat Bypass, Confidence-Filtered Stride Prefetcher)**, `1 GiB` physical DDR3 EMIF CDC (`16` BSRAMs), and 55 nm / 130 nm ASIC SRAM mapping. |

---

## 2. Publication-Grade Architectural Block Diagrams (`diagrams/`)

All four vector diagrams are generated reproducibly in dark-mode ISSCC / HotChips technical notation by [`diagrams/gen_w1_arch_diagrams.py`](./diagrams/gen_w1_arch_diagrams.py) (**`4/4 Geometry QA PASS` + Automated RTL/XML/STA/Doc Single-Source Consistency QA PASS**), preserving the MosaicRV flagship visual language (**`★ Cyan Border = MosaicRV Innovation`**):

| # | Diagram | Architectural Focus |
| :---: | :--- | :--- |
| **01** | **[`01_w1_mcu_soc_architecture.svg`](./diagrams/01_w1_mcu_soc_architecture.svg)** | **Full W1.5-MCU / Tang Console 138K v4.6 SoC & Peripheral Architecture** — Hard `PLL_L[0]` (`5/5` clocks `0.000 ns` Setup+Hold TNS, `10.000 MHz` Core `ODIV0=125`), Layer 1 `u_cpu (mcu_core_top, 112 Syn BSRAM)` embedding **Core-Internal Hybrid `mosaic_tile_l0` (`32` BSRAM) strictly inside `u_lsu_1p5`**, `3M × 4S` AXI4 Smart Hub + `MMIO/WB` Sub-Bridge (`+0xA8..+0xB8` Hub PMUs), Layer 2 off-core memory (`u_bram` `8B`, `u_xip_cache` `19B`, `u_l2_cache` `2048×32B` Zero-Inv+WBB+PF `34B`, `u_ddr3_subsys` `16B` — zero external L0!), and Layer 3 board peripherals (`101,006` Logic [74%], `33,477` FF [25%], `61,610` CLS [90%], `260` PnR BSRAM [77%], `24` DSP [9%], `0` Latch). |
| **02** | **[`02_w1_mcu_core_shared_backend_pipeline.svg`](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)** | **6-Stage Dual-Issue Pipeline & High-Issue Shared Backend** — 0-cycle Native Bypass (`mode_key == 0`) and 4-Entry Sliding `gbuf_q` Chimera-Nano Frontend (`mode_key != 0`, peak `3` guest ops / `2` µops/cyc) merge into **ONE shared `u_id_rf` (`16× SDPX9B` Full 16-Bank P1 + `12× SDPB` `32×64b` NaN-Boxed FPR = `28` BSRAMs + 0-cyc Load-Use EX bypass) → `u_ex_stage` (`2× mosaic_alu` + 1-µop imm-shift carry + `16`-DSP MulDiv) → `u_lsu_1p5` (Core-Internal `32`-BSRAM `2+2 KiB` L0/DTCM + Coalescing STB + Inline `I08`) → Disaggregated Dual-Lane `u_vpu_128` (`8` DSPs, `3.52×` dual gain, `32.5×` FIR, SRT-4 DivSqrt)**. |
| **03** | **[`03_chimera_nano_microcode_frontend_flow.svg`](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)** | **Chimera-Nano `R01 == 0` High-Issue Microcode Frontend & Walk-Throughs (v4.6)** — R16 Castagnoli CRC-32C fail-closed pack lifecycle, unmodified canonical `mosaic_chimera_nano_mcu_fe`, 2-Way Paired `mcu_bsram_uoc` (`1024`-ent `10` BS FPGA / `2048`-ent `20` BS ASIC, `10b/11b` epoch, cached `br`/`else`), 4-entry sliding `gbuf_q[0..3]` + `mcu_chimera_ucode_seq` (`3-Op/2-µop`, 0c marker elision, 2-wide `CALL_SETUP`, Thumb-2 8-RAS), 8-Slot Stack-RAT (`x16..x23`, `TOS>8`), concrete 1-µop `i32.load`/`LDR` & `BL/BX lr` walk-throughs, and formal security matrix. |
| **04** | **[`04_memory_xip_l0_l2_ddr3_datapath.svg`](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)** | **Split I-Side (`44` BSRAM) & D-Side (`82` BSRAM = `32+34+16`) Memory Datapath** — I-Side (`16 KiB` Stage-0 BRAM → `W25Q64` `5.00 MHz` HW XIP → `32 KiB` XIP$ + Prefetch → `32 KiB` L1 I$, `80 MB/s`) and D-Side (`1.5-LSU` → Core-Internal `32`-BSRAM Hybrid `2+2 KiB` L0/DTCM strictly under `u_lsu_1p5`, while **`M2 ST7735S LCD DMA` connects directly via `u_axi_hub → L2`, bypassing Core L0!** → `64 KiB` `2048×32B` Zero-Inv WB L2 with WBB & Stride Prefetch → `1 GiB` DDR3 `256b` CDC), live v4.6 zero-inversion ablation ladder (`1.25c → 12.12c → 14.22c`, `stream_128k 12.14c vs 15.36c`), and physical address map (incl. `0x4003_F000..0x4003_F7FF` DTCM). |

### Inline Diagram Previews

#### 01. W1.5-MCU / Tang Console 138K v4.6 SoC Architecture
![W1-MCU SoC Architecture](./diagrams/01_w1_mcu_soc_architecture.svg)

#### 02. 6-Stage Dual-Issue Pipeline & High-Issue Shared Backend
![W1-MCU Shared Backend Pipeline](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)

#### 03. Chimera-Nano High-Issue Microcoded Translation Frontend (`R01 == 0`)
![Chimera-Nano Microcode Frontend Flow](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)

#### 04. Split I-Side / D-Side Memory, Core-Internal L0/DTCM, Zero-Inversion L2 & DDR3 Datapath
![Split Memory, XIP, L0, L2 & DDR3 Datapath](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)

---

## 3. Architecture-at-a-Glance Summary

| Dimension | Tang Console 138K v4.6 FPGA Framework | W1.5-Chimera-MCU (`MR-MCU-1`) 55 nm ASIC Target |
| :--- | :--- | :--- |
| **Product / Architecture ID** | `MVENDORID="MSRV"`, `MARCHID=4`, `MIMPID="NAN4"` | `SKU_W1_CHIMERA_MCU`, Product ID `0x57314D43` (`"W1MC"`) |
| **Base ISA & Honest `MISA`** | `RV64IMACBF + Zfh + Zfbfmin + Zicond + Zabha/Zacas + Zicsr/Zifencei/Zicntr` + `VLEN=128` Disagg Dual-Lane VPU/FPU (`VEC_FP64_MODE=0`; **`MISA = 0x8000_0000_0000_1127`**, `F=1, B=1, V=0`) | Same strictly in-order `RV64IMACBFV` (`VEC_FP64_MODE=0`) |
| **Pipeline & Branch Prediction** | Strictly in-order 6-stage dual-issue (`IF1→IF2→ID/RF→EX→MEM→WB`, **ZERO OoO**) + 32-bit FP scoreboard + **Shared Native+Guest `mcu_bpu`** (`56b` 2W 512-BTB, TAGE-Lite, `64×42b` iBTB, **8-entry RAS shared with Thumb-2**, 2-deep guest spec) | Same strictly in-order W1.5 pipeline + 32-bit FP scoreboard |
| **Chimera-Nano Frontend (v4.6)** | Unmodified canonical `mosaic_chimera_nano_mcu_fe` + **4-Entry Sliding `gbuf_q[0..3]` (Peak `3` Guest Ops / `2` µops/cyc)** + 2W Paired `Chimera-DµC` (`1024`-ent `10` BS FPGA; `2048`-ent `20` BS RTL/ASIC default) + 0c marker elision + cached `br`/`else` + **Full 16-Bank Pipe-1 (`2`-wide `CALL_SETUP`)** + 0c Load-Use bypass + arbitrary `W1g` + Thumb-2 8-RAS + 1-µop imm-shift carry + 2-µop reg-shifts + non-draining cold fill (`R01 == 0`) | Canonical `mosaic_chimera_nano_mcu_fe` + `2048`-entry DµC + `u_icg_warm_root` (`CKGTX2_9TSVT`) + `sram_sleep_en` |
| **Shared Execution Backend** | 16-Bank `u_id_rf` (`512×64b`, `16× SDPX9B` 4R2W full-16-bank P1) + `32×64b` NaN-Boxed `u_fpr_rf` (`12× SDPB`), **2×** Canonical `mosaic_alu` (+ 1-µop shift carry), `mosaic_branch_cmp`, `16-DSP` `mcu_muldiv_dsp`, `mcu_lsu_1p5` (Core-Internal Hybrid `2+2 KiB` L0/DTCM, `32` BSRAM), **`8-DSP` Disagg Dual-Lane VPU/FPU (`4` Int + `2×2` FP) + SRT-4 `FDIV/FSQRT`** | Canonical `rtl/core/` IPs + **`54` hard `ics55_ecos_sram_*` macros (`0` blackboxes)** + `2× CKGTX2_9TSVT` hard ICGs (Note: FPGA wrapper sets `.ICG_EN(0)` to avoid FPGA clock-tree skew) |
| **Interconnect & I-Side Memory** | Split-Channel `3M × 4S` AXI4 Smart Hub (`35.87M` txns, `0` errs) + `MMIO/WB` Sub-Bridge (`+0xA8..+0xB8` PMUs) + `16 KiB` Stage-0 BRAM (`8` DPB) → `W25Q64` `5.00 MHz` HW XIP (`MRV4` `270,048 B`, CRC `0x7C394FCF`) → `32 KiB` XIP$ (`19` BSRAM, `98.8%` hit) → `32 KiB` L1 I$ (`17` BSRAM, `99.7%` hit, `80 MB/s`) | `4–32 KiB` 1RW ITCM + optional L1 I$ + QSPI XIP Flash controller |
| **D-Side Memory Hierarchy** | `1.5-LSU` (Coalescing STB) → **Core-Internal Hybrid `2+2 KiB` Canonical `mosaic_tile_l0` (`32` BSRAM inside `u_lsu_1p5`, `1.25 cyc/op` L0 + `0`-miss DTCM @ `0x4003_F000`)** → **`64 KiB` `2048×32B` Zero-Inversion WB L2 (`34` BSRAM, Direct `ST_TAG_CHK` Launch + Victim WBB + Single-Beat Bypass + Stride Prefetch)** → `1 GiB` DDR3 (`16` EMIF BSRAM) | Canonical `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`) + `ics55_ecos_sram_*` 1RW hard macros |
| **Clocking & Locked P&R** | `PLL_L[0]`: **`10.000 MHz` Core (`ODIV0=125`, Fmax `10.000 MHz`)**, `48.077 MHz` USB (`76.245 MHz`), `312.5 MHz` DDR3 / `78.125 MHz` UI (`100.157 MHz`); **5/5 clocks TRUE `0.000 ns` Setup & Hold TNS**, `101,006` Logic (`74%`), `33,477` Regs (`25%`, `-405` FF vs v4.5), `61,610` CLS (`90%`), `0` Latches, `260` PnR BSRAM (`77%`, `191` Syn), `24` DSP (`9%`), `0` unrouted nets | Frozen Stage-1 v4.6 RTL (`411e6811`) wired to `54` official `ics55_ecos_sram_*` hard macros (`0` blackboxes) in parallel Stage 2B OpenROAD PnR & 4-corner OpenSTA (`results/evidence/w15_55nm_pnr_sta_signoff.{json,md}`) |
| **Governance & Security** | `R01 == 0`, `R16` fail-closed CRC-32C, `I08` 66b bounds guard, `I16` WDT, `0 $dlatch/$div/$mod`, Verilator `-Wall` clean (`46/46` sim + `5/5` CDC) | Same invariants + SymbiYosys proofs + `W2 Pod` DCLS lockstep |

---

## 4. Measured Live Physical Silicon Validation (`[SILICON-LOCK]` v4.6)

Verified on **physical Sipeed Tang Console 138K silicon (`GW5AST-LV138PG484AC1/I0` @ `10.000 MHz`)** after permanent triple-region **`Winbond W25Q64`** burn (`0x00_0000` `.fs` `5,283,840 B` + `0x58_0000` `CHM5` `1,490 B` + `0x60_0000` `MRV4` `270,048 B` CRC `0x7C394FCF`), autonomous cold boot (`BOOT_CHECK MISA=0x8000000000001127 JEDEC=0xEF4017 DDR3_REAL=1 CALIB=1 VPU_AUDIT=1 FPU_AUDIT=1 DTCM_OK=1`), and single-fd UART capture (`results/evidence/uart_live_silicon.log`, `[COLLECT] STRICT PER-ENGINE VALIDATION: ALL PASS!`, `test_parser_negctrl.py 5/5 PASS`):

| Validation Domain | Measured Live Physical Silicon Result (v4.6 @ `10.000 MHz`, `L2_LAT=5` unless noted) |
| :--- | :--- |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | Native `-O3`: **`4.288 CM/MHz`** (`IPC = 1.127`, `1,165,996` cyc) · Native `-O2` (`L0=ON`): **`3.391 CM/MHz`** (`IPC = 1.117`, **`2.969×`** vs `L0=OFF`) · **Chimera-HW Wasm:** **`1.056 CM/MHz`** (`946,653` cyc, **`IPC = 0.934`**, **`+24.4%`** vs v4.5, **`13.08×`** exec vs `wasm3`, `98.37%` UOC, `94.73%` BPU, `0 B` heap) · **Chimera-HW Thumb-2:** **`1.416 CM/MHz`** (`705,973` cyc, **`IPC = 0.656`**, **`+19.9%`** vs v4.5, **`17.54×`** vs `wasm3`) |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | Native `-O3`: **`1.118 DMIPS/MHz`** (`IPC = 0.961`, `305,381` cyc) · Native `-O2` (`L0=ON`): **`1.084 DMIPS/MHz`** (`2.253×` vs `L0=OFF`) · Chimera-HW Wasm: `0.253 DMIPS/MHz` (`12.98×` vs `wasm3`) · Chimera-HW Thumb-2: `0.197 DMIPS/MHz` (`10.10×` vs `wasm3`) |
| **Zero-Inversion 3-Tier Memory (`cachebench`)** | `ptr_chase <= 2 KiB`: **`1.25 cyc/op`** (`T1=T3`) · `3..64 KiB`: **`12.12 cyc/op`** (`T2=T3`) · **`128 KiB..1 MiB (>64 KiB)`:** **`T0 = T1 = T2 = T3 = 14.22 cyc/op` (`0.00 cyc/op` inversion, `-1.95 cyc/op` faster than v4.5 `16.17`!)** · `ptr_chase_lat0 256 KiB` (MIE-masked): **`14.22 cyc/op`** · **`stream_128k (>64 KiB)`:** **`T3 = 12.14 cyc/op` vs `T1 = 15.36 cyc/op` (`1.265×` FASTER than `T1` past 64 KiB!)** |
| **3D Cube & GBA Emulator (`gba_emu.wasm`, V8-Exact)** | 3D Cube HW Wasm (`0xEBC79F04`): **`608,582` cyc** (`578,726` in `l0bench T3`, **`15.0×`** vs `wasm3`) · **`thumb.gba`** (`11,196/11,196`, `r7=0`, `0x7CB92381`): **`14,807,572` cyc (`7,560` IPS — `+33.8%` faster than v4.5!)** · **`hello.gba`** (`9,677/9,677`, `r7=0`, `0x9FBB1937`): **`14,246,291` cyc (`6,792` IPS — `+29.2%` faster than v4.5!)** |
| **Disaggregated VPU/FPU (`vputest 10/10`)** | **`10/10 PASS`** (`misa=0x8000000000001127`, `f1..f10 PASS`); **`3.52×` Dual-Lane FP speedup** (`141` vs `40` cyc, `fp_dual2=20`, `fp_dual_mix=5`, `nb_div=50`), **`32.5×` 64-tap FP32 FIR speedup** (`110,813` vs `3,406` cyc), **W3C Wasm `f32.*` HW = `5,017` cyc (`-27.8%` faster than v4.5, `0x40EB78B4`)** |
| **Hybrid L0/DTCM, Hub & XIP$ (`l0bench`, `stats`)** | **`[L0BENCH DTCM]`:** `256/256` DTCM hits, `0` DTCM misses under `256` Way-0 thrash (`data_ok=1 PASS`) · **`[L0BENCH ISOLATION]`:** `dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=4 PASS` · `AXI4_SMART_HUB_TXNS=35,865,427` (`HUB_ERRS=0`) · L1 I$ `99.7%` hit · XIP$ `98.8%` hit (`79.4%` prefetcher hit) · `PWR_STAT`: `WARM_CLKEN=0 VPU_FP_CLKEN=1 SRAM_SLEEP=1 FP_OPS=12236 FP_DUAL2=90 FP_DUAL_MIX=5146` |
| **FreeRTOS (`1 kHz`) & Security (`showdown 6×3`)** | Idle 1 kHz ISR jitter avg **`24.5 µs`** (`p99 = 25.6 µs`); under Wasm/Thumb-2 load avg **`26.3 µs`**; `taskYIELD` exact **`573` cyc (`57.3 µs`, `0`-cyc spread)**; `showdown 6×3` ALL PASS (`6/6 HW_CONTAINED`, `CANARY_CORRUPT=0`) |

---

## 5. Reproducing Diagrams & Running the Single-Source QA Gate

```bash
# 1. Regenerate all 4 SVGs + run strict XML / geometry / RTL+STA+Doc consistency QA (4/4 PASS)
python3 -B docs/arch/diagrams/gen_w1_arch_diagrams.py --qa

# 2. Render 1800px high-resolution PNG proofs for visual inspection (macOS)
mkdir -p /tmp/w1_svg_qa
for f in docs/arch/diagrams/*.svg; do
  /usr/bin/qlmanage -t -s 1800 -o /tmp/w1_svg_qa "$f"
done
```

> **Synchronization Status (`[RTL-INTERFACE-LOCK]` + `[SILICON-LOCK]` VERIFIED):** Synchronized **100% single-source** against locked v4.6 RTL (`v46-stage1`), permanent triple-region `W25Q64` XIP map (`0x00_0000` `.fs` `5,283,840 B` / `0x58_0000` `CHM5` `1,490 B` / `0x60_0000` `MRV4` `270,048 B` CRC `0x7C394FCF`), Official Gowin EDA `10.000 MHz` (`ODIV0=125`, `5/5` clocks TRUE `0.000 ns` Setup+Hold TNS, `0` latches, `0` unrouted, `101,006` Logic, `33,477` Regs, `61,610` CLS, `260` PnR BSRAM [`191` Syn], `24` DSP) reports (`results/evidence/gowin_v4_{pnr.rpt.txt,sta.tr,syn_rsc.xml}`), and live physical Tang Console 138K silicon telemetry (`results/evidence/uart_live_silicon.log`).
