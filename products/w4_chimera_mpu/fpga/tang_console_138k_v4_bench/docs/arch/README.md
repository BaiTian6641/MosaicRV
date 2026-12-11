# W1-Chimera-MCU & Tang Console 138K v4 Architecture Hub

> **Product Lineage:** Canonical MosaicRV **W1-Chimera-MCU (`MR-MCU-1`, Product ID `0x57314D43`)** ASIC Architecture Baseline & **Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) v4 Modular Processor Framework**
> **Architectural Thesis:** **One Unified RV64IMACBV Execution Backend** + **Pure `R01 == 0` Microcoded Chimera-Nano Frontend** + **Split I-Side (`BootROM + W25Q64 HW XIP + 32 KiB L1 I$`) / D-Side (`1.5-LSU + 2 KiB Canonical Tile-L0 + 64 KiB L2 + 1 GiB Physical DDR3`) Memory Hierarchy**

---

## 1. Executive Navigation

This directory is the single authoritative architectural reference for both the **Tang Console 138K v4 live-silicon FPGA prototype** and the upcoming **W1-Chimera-MCU (`MR-MCU-1`) 55 nm / 130 nm ASIC product**. Every module boundary, pipeline stage, CSR encoding, memory tier, security invariant, and FPGA-to-ASIC macro binding is documented end-to-end with zero piecemeal assumptions.

### Specification Suite

| Document | Scope & Technical Authority |
| :--- | :--- |
| **[W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md)** | Product lineage (`v4 FPGA` ↔ `W1-MCU` ↔ `W2-MCU` ↔ `W2 Pod`), 3-layer modular RTL hierarchy (`rtl/mcu_core/`, `rtl/mem/`, `rtl/soc/`), 6-stage overlapped pipeline + `mcu_bpu`, hazard/forwarding/trap rules, full ISA/VPU/CSR/64-bit PMU contract (including honest `MISA` disclosure & FreeRTOS preemption), 64-bit physical address map, and `W25Q64` flash partition table. |
| **[CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)** | Canonical **Shared-Backend + Microcoded Chimera-Nano Frontend** specification: why `R01 == 0` forbids standalone guest execution pipelines, R16 Castagnoli CRC-32C fail-closed pack lifecycle, `2× 256×64` LUT+TPL SRAM bit formats, `1024`-entry `mcu_bsram_uoc`, `mcu_chimera_ucode_seq` multi-µop sequencer, zero-BSRAM-cost Banked `u_id_rf` (`512×64b`, Host Bank `0` + Guest Banks `1..15`), Wasm 4-slot Stack-RAT & ARM Thumb-2 1:1 GPR + `mosaic_alu` `ENABLE_FLAG_TAPS` NZCV mapping, end-to-end instruction walk-throughs, and formal security/containerization matrix. |
| **[MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)** | Complete Split I-Side / D-Side Memory & Boot Specification: `16 KiB` Stage-0 BootROM + On-Chip RAM (`0x8000_0000..0x8000_3FFF`), `W25Q64` `8 MiB` Hardware XIP Controller (`0x2000_0000`, continuous sequential `CS#` burst, `.fs` at `0x00_0000`, `CHM5` Wasm at `0x58_0000`/`0x2058_0000`, `MRV4` FW at `0x60_0000`/`0x2060_0000` + CRC-32C + UART rescue fallback), `32 KiB` L1 I-Cache (`17` BSRAMs, 1-cyc hit, `FENCE.I` 1-cyc flush, MMIO PMUs `0x1005_0078/0080`), `1.5-LSU` 4-entry Posted STB, `2 KiB` unmodified canonical `mosaic_tile_l0` (2-cyc warm hit + 1-cyc Flash-Invalidate/Zero-Scrub), `64 KiB` configurable 5-cyc L2 (`33` BSRAMs), `1 GiB` physical DDR3 EMIF CDC, 4-combo `(00/10/01/11)` ablation semantics, and 55 nm / 130 nm ASIC SRAM/TCM mapping. |

---

## 2. Publication-Grade Architectural Block Diagrams (`diagrams/`)

All four vector diagrams are generated reproducibly in dark-mode ISSCC / HotChips technical notation by [`diagrams/gen_w1_arch_diagrams.py`](./diagrams/gen_w1_arch_diagrams.py), preserving the MosaicRV flagship visual language (**`★ Cyan Border = MosaicRV Innovation`** with cyan drop-shadow glow, semantic color coding, exact bus bit-widths, cycle-latency pills, and SRAM/BSRAM/DSP annotations):

| # | Diagram | Architectural Focus |
| :---: | :--- | :--- |
| **01** | **[`01_w1_mcu_soc_architecture.svg`](./diagrams/01_w1_mcu_soc_architecture.svg)** | **Full W1-MCU / Tang Console 138K v4 SoC & Peripheral Architecture** — Hard `PLL_L[0]` (`5/5` clocks `0.000 ns` Setup+Hold TNS, `25.000 MHz` Core), modular `mcu_core_top` + Shared RV64IMACBV Backend + Chimera-Nano FE (`72,728` LUT+ALU [53%], `174` BSRAM [52%], `32` DSP [11%]), 2-Master Wishbone B4 Interconnect (`CPU` + `ST7735S DMA`), Split I-Side (`16 KiB` Stage-0 BRAM/RAM + `W25Q64` HW XIP `0x2060_0000` + `32 KiB` L1 I$) & D-Side (`2 KiB` L0 + `64 KiB` L2 + `1 GiB` DDR3 EMIF), and board peripherals (`CLINT`, `UART+USB CDC`, `ST7735S`, `GPIO/LED`, `WS2812`, `W25Q64`). |
| **02** | **[`02_w1_mcu_core_shared_backend_pipeline.svg`](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)** | **6-Stage Overlapped Pipeline + BPU + Unified Shared RV64IMACBV Execution Backend** — Spotlights the canonical convergence point: **0-cycle Native Bypass (`mode_key == 0`)** and **Microcoded Chimera-Nano Frontend (`mode_key != 0`, `9,903` LUTs, `-59.2%` vs legacy)** merge into **ONE shared `u_id_rf` (16-Bank `512×64b`: Bank `0` Host, Bank `1` Guest Working/Stack-RAT, Banks `2..15` 14 Call Frames) → `u_ex_stage` (Single `mosaic_alu` + B-Ext + `ENABLE_FLAG_TAPS` + `16-DSP` MulDiv) → `u_lsu_1p5` (Posted STB + `I08` Guard + AMO) → `u_vpu_128` (`16-DSP` VLEN=128)** backend with zero duplicate execution pipes. |
| **03** | **[`03_chimera_nano_microcode_frontend_flow.svg`](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)** | **Chimera-Nano `R01 == 0` Microcoded Translation Frontend & Instruction Walk-Throughs** — R16 Castagnoli CRC-32C fail-closed pack lifecycle ribbon, unmodified canonical `mosaic_chimera_nano_mcu_fe` (`2× 256×64` LUT+TPL SRAMs + `16×48b` C-Stack + `66-bit I08`), `mcu_bsram_uoc`, `mcu_chimera_ucode_seq` (`fe_uop_insn32_o` + `fe_uop_sb_o`), Banked `u_id_rf` (`Bank 0` Host, `Bank 1` Wasm Stack-RAT + `ostack_mem` spill, `Banks 2..15` 14 Call Frames / `Bank 2 [0..15]` Thumb-2 `r0..r15`), and concrete Wasm (`i32.add`, `i32.clz`, `i32.load`, `v128.add`, `call/ret`) & Thumb-2 (`ADDS`, `LDR`, `PUSH`) walk-throughs. |
| **04** | **[`04_memory_xip_l0_l2_ddr3_datapath.svg`](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)** | **Split I-Side & D-Side Memory Hierarchy, Boot Flow & Physical Address Map** — Side-by-side I-Side (`Stage-0 16 KiB BRAM/RAM` → `W25Q64 HW XIP 0x2000_0000` [`.fs` `0x00_0000`, `CHM5` `0x58_0000`, `MRV4` `0x60_0000`/`0x2060_0000`] → `32 KiB L1 I$`) and D-Side (`1.5-LSU` + `4-entry STB` → `2 KiB Canonical mosaic_tile_l0` [2-cyc hit] → `64 KiB WB L2` [5-cyc hit] → `1 GiB DDR3` [256b BL8 + 2-FF CDC]), `MRV4` boot verification flow, 4-combo `(00/10/01/11)` ablation semantics, and full 64-bit physical address + `W25Q64` partition map. |

### Inline Diagram Previews

#### 01. W1-MCU / Tang Console 138K v4 SoC Architecture
![W1-MCU SoC Architecture](./diagrams/01_w1_mcu_soc_architecture.svg)

#### 02. 6-Stage Pipeline & Unified Shared RV64IMACBV Backend
![W1-MCU Shared Backend Pipeline](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)

#### 03. Chimera-Nano Microcoded Translation Frontend (`R01 == 0`)
![Chimera-Nano Microcode Frontend Flow](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)

#### 04. Split I-Side / D-Side Memory, XIP & Cache Datapath
![Split Memory, XIP, L0, L2 & DDR3 Datapath](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)

---

## 3. Architecture-at-a-Glance Summary

| Dimension | Tang Console 138K v4 FPGA Framework | W1-Chimera-MCU (`MR-MCU-1`) ASIC Target |
| :--- | :--- | :--- |
| **Product / Architecture ID** | `MVENDORID="MSRV"`, `MARCHID=4`, `MIMPID="NAN4"` | `SKU_W1_CHIMERA_MCU`, Product ID `0x57314D43` (`"W1MC"`) |
| **Base ISA & Honest `MISA`** | `RV64IMAC` + `Zba/Zbb/Zbs` + `Zabha/Zacas` + `Zicsr/Zifencei/Zicntr` + Experimental `VLEN=128` Int/SIMD (`MISA = 0x8000_0000_0000_1105`, bit 21 `V` honestly cleared) | `RV64IMCB + Zicsr/Zifencei/Zicntr` (`0x8000_0000_0000_1106`) + optional `VLEN=128` Lean VPU (`VEC_FP64_MODE=0` TRAP) |
| **Pipeline & Branch Prediction** | 6-stage overlapped in-order (`IF1→IF2→ID/RF→EX→MEM→WB`) + `mcu_bpu` (`128-BTB`, `256-2b GShare BHT`, `4-RAS`) | 5-stage in-order (`w1_chimera_mcu_top`) or 6-stage overlapped with optional `mcu_bpu` & 1RW TCM/L1 |
| **Chimera-Nano Frontend** | Unmodified canonical `mosaic_chimera_nano_mcu_fe` (`2× 256×64` LUT+TPL, `16×48b` C-Stack, `I08` 66b guard, `R16` CRC-32C) + `1024`-entry `mcu_bsram_uoc` + `mcu_chimera_ucode_seq` (`R01 == 0`) | Always-included `mosaic_chimera_nano_mcu_fe` (`19.09 kGE` 55 nm / `20.25 kGE` 130 nm at `UOC=0`, `1` root warm `mosaic_icg`) |
| **Shared Execution Backend** | **Single** 16-Bank `u_id_rf` (`512×64b`, `4` BSRAMs: Bank `0` Host, Bank `1` Guest Working/Stack-RAT, Banks `2..15` 14 Call Frames), **Single** canonical `mosaic_alu` (`RV64I/B/Zicond` + `ENABLE_FLAG_TAPS`), **Single** `16-DSP` `mcu_muldiv_dsp`, **Single** `mcu_lsu_1p5`, **Single** `16-DSP` `mcu_vpu_128` | Canonical `mosaic_decoder`, `mosaic_alu`, `mosaic_muldiv`, `mosaic_branch_cmp/target`, `mosaic_interrupt`, optional `mosaic_vpu_pipe128` |
| **I-Side Memory & Boot** | `16 KiB` (`8` DPB) Stage-0 BootROM (`1,808 B`) + Fast RAM (`0x8000_0000..3FFF`) → `W25Q64` `8 MiB` HW XIP (`0x2000_0000`, `CHM5` @ `0x2058_0000`, `MRV4` `232,040 B` @ `0x2060_0000`) → `32 KiB` L1 I-Cache (`17` BSRAMs, 1-cyc hit, 1-cyc `FENCE.I`, PMUs `0x1005_0078/0080`) | `4–32 KiB` 1RW ITCM + optional L1 I-Cache + QSPI XIP Flash controller |
| **D-Side Memory Hierarchy** | `1.5-LSU` (4-entry Posted STB) → `2 KiB` canonical `mosaic_tile_l0` (2-cyc warm hit, 1-cyc Flash-Inv + Zero-Scrub, `32` BSRAMs) → `64 KiB` WB L2 (`33` BSRAMs, 5-cyc default hit) → `1 GiB` Physical DDR3 (`2× H5TQ4G63EFR-RDC`, `16` EMIF BSRAMs) | `4–32 KiB` 1RW D-TCM (`512×64` hard macro) + optional `4 KiB` Hybrid Hard-DTCM `mosaic_tile_l0` + AXI4/TL-C/Wishbone B4 |
| **Clocking & Locked P&R** | `50 MHz` XTAL → `PLL_L[0]` (`Fvco=1250 MHz`): **`25.000 MHz` Core (`ODIV0=50`, Fmax `25.005 MHz`)**, `48.077 MHz` USB (`53.580 MHz`), `312.5 MHz` DDR3 / `78.125 MHz` UI (`105.083 MHz`); **5/5 clocks TRUE `0.000 ns` Setup+Hold TNS**, `72,728` LUT+ALU (`53%`), `28,148` Regs (`21%`), `0` Latches, `174` BSRAM (`52%`), `32` DSP (`11%`) | 55 nm `ICsprout55` (`81.17 kGE` scalar / `253.59 kGE` +VPU128) & 130 nm `IHP SG13G2` (`87.02 kGE` scalar / `266.59 kGE` +VPU128) |
| **Governance & Security** | `R01 == 0` (0 hardcoded guest opcodes), `R16` fail-closed CRC-32C, `I08` 66b wrap-safe bounds guard, `I16` WDT, `0 $dlatch/$div/$mod`, Verilator `-Wall` clean | Same invariants + SymbiYosys unbounded k-induction proofs + `W2 Pod` `D=2` DCLS lockstep |

---

## 4. Measured Live Physical Silicon Validation (`[SILICON-LOCK]`)

Verified on **physical Sipeed Tang Console 138K silicon (`GW5AST-LV138PG484AC1/I0` @ `25.000 MHz`)** after permanent triple-region **`Winbond W25Q64`** burn (`0x00_0000` `.fs` + `0x58_0000` `CHM5` + `0x60_0000` `MRV4` XIP), autonomous cold power-on boot (`JEDEC=0xEF4017`, `DDR3_REAL=1 CALIB=1`), and clean UART capture (`results/evidence/uart_live_silicon.log`, `CLEAN_CAPTURE_OK: True`):

| Validation Domain | Measured Physical Silicon Result (`25.000 MHz`, `L2_LAT=5` unless noted) |
| :--- | :--- |
| **Hardware XIP & `32 KiB` L1 I-Cache** | `XIP_BOOT=1`, `XIP_BASE=0x2060_0000`, `XIP_CRC_OK=1`, `ICACHE_KB=32`: **`41,803,819` hits / `24,756` misses = `99.9%` L1 I$ hit rate** running directly from external SPI NOR Flash! |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | Native `L0=ON`: `1,535,791` cyc (`0.651 CM/MHz`, `99.02%` L0 hit) vs `L0=OFF`: `1,726,177` cyc (`0.579 CM/MHz`, **`+12.4%` L0 gain**)<br>Chimera-HW Thumb-2: `3,976,802` cyc (`0.251 CM/MHz`, **`9.7×` vs `wasm3`**) · Chimera-HW Wasm: `7,604,665` cyc (`0.131 CM/MHz`, **`5.1×` vs `wasm3`**, `0 B` heap)<br>`wasm3` MIT baseline: `38,421,918` cyc (`0.026 CM/MHz`, `91.08M` compile cyc, `181.6 KiB` heap) |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | Native `L0=ON`: `2,143,369` cyc (`0.053 DMIPS/MHz`, `97.17%` L0 hit) vs `L0=OFF`: `2,248,821` cyc (**`+4.9%` L0 gain**)<br>Chimera-HW Wasm: `2,953,878` cyc (**`7.7×` vs `wasm3`**) · Chimera-HW Thumb-2: `3,845,262` cyc (**`5.9×` vs `wasm3`**) · `wasm3` MIT: `22,625,612` cyc (`32.50M` compile cyc, `122.3 KiB` heap) |
| **3-Tier Memory (`cachebench`, `L2_LAT=5`)** | Pointer-chase (`cyc/op`): `512 B..2 KiB` L0+L2 **`4.89–5.17`** vs L2-only `10.99–11.94` (**`2.25×` L0 speedup**) vs `>64 KiB` DDR3 spill `52.43–52.81` (**`4.5×` L2→DDR3 cliff**)<br>`stencil2d` (`1 KiB`): `T0 557,739 → T2 330,567 → T3 209,306` cyc (**`2.66×` vs DDR3, `1.58×` vs L2-only**) |
| **Unmodified FreeRTOS-Kernel (MIT, `1 kHz`)** | Idle 1 kHz Tick ISR latency: min `293` / avg `311` / p99 `325` / max `360` cyc (**`11.72 / 12.44 / 13.00 / 14.40 µs`**)<br>Under live Wasm guest load (`128/128` HW preemptions): min `289` / avg `406` / p99 `476` / max `511` cyc (**`11.56 / 16.24 / 19.04 / 20.44 µs`**)<br>`taskYIELD` context switch: exact deterministic **`939` cyc (`37.56 µs`)** |
| **Real GBA Emulator (`gba_emu.wasm`, `11.6 KiB`)** | `thumb.gba`: **`11,196/11,196`** insns `r7=0` `fb_crc=0x7CB92381` (`119.79M` cyc, `2,336 IPS`, `88.19%` UOC hit, **V8 BIT-EXACT PASS**)<br>`hello.gba`: **`9,677/9,677`** insns `r7=0` `fb_crc=0x9FBB1937` (`113.73M` cyc, `2,127 IPS`, `88.98%` UOC hit, **V8 BIT-EXACT PASS**) |
| **Security & Live PMU Telemetry** | `6×3` `showdown` ALL PASS (`CANARY_CORRUPT=0`, `R16=1`, `VPU_AUDIT=1`); `BPU_ACC=87.4%`, `UOC_PCT=99%`, `L0_HIT_PCT=96%`, `L2_PCT=97%`, ST7735S `col_off=2 row_off=1` |

---

## 5. Reproducing Diagrams & Running the Visual QA Gate

To regenerate all four publication-grade SVGs and execute programmatic geometry verification + macOS QuickLook PNG rasterization:

```bash
# 1. Regenerate all 4 SVGs + run strict XML / bounding-box / overlap QA checks
python3 docs/arch/diagrams/gen_w1_arch_diagrams.py --qa

# 2. Render 1800px high-resolution PNG proofs for visual inspection (macOS)
mkdir -p /tmp/w1_svg_qa
for f in docs/arch/diagrams/*.svg; do
  /usr/bin/qlmanage -t -s 1800 -o /tmp/w1_svg_qa "$f"
done
```

> **Synchronization Status (`[RTL-INTERFACE-LOCK]` + `[SILICON-LOCK]` VERIFIED):** Synchronized **100% bit-for-bit** against the locked `feat/gw5a-mini-mosaic-v4` RTL, permanent triple-region `W25Q64` XIP map (`0x00_0000` `.fs` / `0x58_0000` `CHM5` / `0x60_0000` `MRV4`), Official Gowin EDA `25.000 MHz` (`5/5` clocks `0.000 ns` Setup+Hold TNS, `0` latches, `72,728` LUT+ALU, `174` BSRAM, `32` DSP) P&R reports (`results/evidence/gowin_v4_{pnr.rpt.txt,sta.tr,syn_rsc.xml}`), and live physical Tang Console 138K silicon telemetry (`results/evidence/uart_live_silicon.log`).
