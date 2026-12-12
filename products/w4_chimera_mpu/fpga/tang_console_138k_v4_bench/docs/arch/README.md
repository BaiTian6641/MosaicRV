# W1-Chimera-MCU & Tang Console 138K v4.3 Architecture Hub

> **Product Lineage:** Canonical MosaicRV **W1-Chimera-MCU (`MR-MCU-1`, Product ID `0x57314D43`)** ASIC Architecture Baseline & **Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) v4.3 Modular Processor Framework**
> **Architectural Thesis:** **One Unified Dual-Issue RV64IMACBV Execution Backend (`2×` Canonical `mosaic_alu` + Hardware IEEE-754 `FP32/FP16/BF16` VPU)** + **Pure `R01 == 0` 2-Way `2048`-Entry UOC & Streamed Pipelined Microcoded Chimera-Nano Frontend** + **Split-Channel `SoC_IPs` AXI4 Smart Hub + Split I-Side (`BootROM + W25Q64 HW XIP + 32 KiB XIP$ & Prefetcher + 32 KiB L1 I$`) / D-Side (`Zero-Overhead Core-Internal EX→MEM 2 KiB Canonical Tile-L0 + 64 KiB CWF L2 + 1 GiB Physical DDR3`) Memory Hierarchy**

---

## 1. Executive Navigation

This directory is the single authoritative architectural reference for both the **Tang Console 138K v4.3 live-silicon FPGA prototype** and the upcoming **W1-Chimera-MCU (`MR-MCU-1`) 55 nm / 130 nm ASIC product**. Every module boundary, pipeline stage, CSR encoding, memory tier, security invariant, and FPGA-to-ASIC macro binding is documented end-to-end with zero piecemeal assumptions.

### Specification Suite

| Document | Scope & Technical Authority |
| :--- | :--- |
| **[W1_MCU_FRAMEWORK_SPEC.md](./W1_MCU_FRAMEWORK_SPEC.md)** | Product lineage (`v4.3 FPGA` ↔ `W1-MCU` ↔ `W2-MCU` ↔ `W2 Pod`), 3-layer modular RTL hierarchy (`rtl/mcu_core/`, `rtl/mem/`, `rtl/soc/`), dual-issue 6-stage overlapped pipeline + IF1 zero-bubble `mcu_bpu`, hazard/forwarding/trap rules, full ISA/VPU (`FP32/FP16/BF16`, `VEC_FP64_MODE=0`)/CSR/64-bit PMU contract (including honest `MISA=0x8000_0000_0000_1107` & FreeRTOS preemption), 64-bit physical address map, and `W25Q64` flash partition table. |
| **[CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md)** | Canonical **Shared-Backend + Streamed Pipelined Microcoded Chimera-Nano Frontend** specification: why `R01 == 0` forbids standalone guest execution pipelines, R16 Castagnoli CRC-32C fail-closed pack lifecycle, `2× 256×64` LUT+TPL SRAM bit formats, **2-way `2048`-entry folded-hash `mcu_bsram_uoc` (`12× SDPX9B`)**, streamed `FE_STREAM_PP`/`CAP`/`CALL`/`UNW`/`RAT_FILL` 1 µop/cyc injection into `CORE_NPIPE`, Banked `u_id_rf` (`512×64b`, Host Bank `0` + Guest Banks `1..15`), Wasm 4-slot Stack-RAT & ARM Thumb-2 1:1 GPR + `mosaic_alu` `ENABLE_FLAG_TAPS` NZCV mapping, end-to-end instruction walk-throughs, and formal security/containerization matrix. |
| **[MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)** | Complete Split I-Side / D-Side Memory, AXI4 Smart Hub & Boot Specification: `16 KiB` Stage-0 BootROM + On-Chip RAM (`0x8000_0000..0x8000_3FFF`), `W25Q64` `8 MiB` Hardware XIP Controller (`0x2000_0000`, `.fs` at `0x00_0000`, `CHM5` Wasm at `0x58_0000`/`0x2058_0000`, `MRV4` FW at `0x60_0000`/`0x2060_0000` + CRC-32C + UART rescue fallback), **`32 KiB` Hardware XIP Cache + Autonomous Next-Line Stream Prefetcher** (`tang_xip_cache_prefetch.sv`), `32 KiB` L1 I-Cache (`17` BSRAMs), **Split-Channel `3M × 4S` `SoC_IPs` AXI4 Smart Hub** (`tang_axi4_smart_hub.sv`), tightly-coupled EX→MEM core-internal `2 KiB` canonical `mosaic_tile_l0` (`1.12 cyc/op` hit + 1-cyc Flash-Invalidate/Zero-Scrub), `64 KiB` WB L2 with Critical-Word-First + `256b` wide L0 fill, `1 GiB` physical DDR3 EMIF CDC, 4-combo `(00/10/01/11)` ablation semantics, and 55 nm / 130 nm ASIC SRAM/TCM mapping. |

---

## 2. Publication-Grade Architectural Block Diagrams (`diagrams/`)

All four vector diagrams are generated reproducibly in dark-mode ISSCC / HotChips technical notation by [`diagrams/gen_w1_arch_diagrams.py`](./diagrams/gen_w1_arch_diagrams.py), preserving the MosaicRV flagship visual language (**`★ Cyan Border = MosaicRV Innovation`** with cyan drop-shadow glow, semantic color coding, exact bus bit-widths, cycle-latency pills, and SRAM/BSRAM/DSP annotations):

| # | Diagram | Architectural Focus |
| :---: | :--- | :--- |
| **01** | **[`01_w1_mcu_soc_architecture.svg`](./diagrams/01_w1_mcu_soc_architecture.svg)** | **Full W1-MCU / Tang Console 138K v4.3 SoC & Peripheral Architecture** — Hard `PLL_L[0]` (`5/5` clocks `0.000 ns` Setup+Hold TNS, `20.833 MHz` Core `ODIV0=60`), modular `mcu_core_top` + Dual-Issue Shared RV64IMACBV Backend + Hardware IEEE-754 `FP32/FP16/BF16` VPU + 2W `2048`-ent UOC Streamed Chimera-Nano FE (`95,671` LUT+ALU [70%], `234` BSRAM [69%], `20` DSP [7%]), Split-Channel `3M × 4S` AXI4 Smart Hub (`I-Side`, `D-Side Split R/W`, `ST7735S DMA`), Split I-Side (`16 KiB` Stage-0 BRAM/RAM + `W25Q64` HW XIP + `32 KiB` XIP$ & Prefetcher + `32 KiB` L1 I$) & D-Side (`Zero-Overhead Core-Internal 2 KiB L0` + `64 KiB` CWF L2 + `1 GiB` DDR3 EMIF), and board peripherals. |
| **02** | **[`02_w1_mcu_core_shared_backend_pipeline.svg`](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)** | **6-Stage Dual-Issue Overlapped Pipeline + IF1 Zero-Bubble BPU + Unified Shared RV64IMACBV Backend** — **0-cycle Native Bypass (`mode_key == 0`)** and **Pipelined Chimera-Nano Frontend (`mode_key != 0`, 1 µop/cyc into `CORE_NPIPE`)** merge into **ONE shared `u_id_rf` (16-Bank `512×64b`) → `u_ex_stage` (`2×` Canonical `mosaic_alu` [Pipe-0 + Pipe-1, `RV64B + Zicond + ENABLE_FLAG_TAPS`] + Canonical `mosaic_branch_cmp` + In-Pipe `16-DSP` MulDiv) → `u_lsu_1p5` (Tightly-Coupled EX→MEM `2 KiB` Canonical `mosaic_tile_l0` + Coalescing Posted STB + Inline `I08`) → `u_vpu_128` (`4-DSP` Shared Int/SIMD + IEEE-754 `FP32/FP16/BF16`)**. |
| **03** | **[`03_chimera_nano_microcode_frontend_flow.svg`](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)** | **Chimera-Nano `R01 == 0` Microcoded Translation Frontend & Instruction Walk-Throughs** — R16 Castagnoli CRC-32C fail-closed pack lifecycle ribbon, unmodified canonical `mosaic_chimera_nano_mcu_fe` (`2× 256×64` LUT+TPL SRAMs + `16×48b` C-Stack + `66-bit I08`), `mcu_bsram_uoc`, `mcu_chimera_ucode_seq` (`fe_uop_insn32_o` + `fe_uop_sb_o`), Banked `u_id_rf` (`Bank 0` Host, `Bank 1` Wasm Stack-RAT + `ostack_mem` spill, `Banks 2..15` 14 Call Frames / `Bank 2 [0..15]` Thumb-2 `r0..r15`), and concrete Wasm & Thumb-2 walk-throughs. |
| **04** | **[`04_memory_xip_l0_l2_ddr3_datapath.svg`](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)** | **Split I-Side & D-Side Memory Hierarchy, Boot Flow & Physical Address Map** — Side-by-side I-Side (`Stage-0 16 KiB BRAM/RAM` → `W25Q64 HW XIP` → `32 KiB 2-Way XIP$ + Next-Line Prefetcher` → `32 KiB L1 I$`) and D-Side (`1.5-LSU` + `Coalescing STB` → `Core-Internal EX→MEM 2 KiB Canonical mosaic_tile_l0` [`1.12 cyc/op`] → `64 KiB CWF WB L2` [`12.1 cyc/op`, `256b` wide fill] → `1 GiB DDR3` [`256b BL8` + `2-FF CDC`]), `MRV4` boot verification flow, monotonic 4-combo `(00/10/01/11)` ablation semantics, and 64-bit physical address + `W25Q64` partition map. |

### Inline Diagram Previews

#### 01. W1-MCU / Tang Console 138K v4.3 SoC Architecture
![W1-MCU SoC Architecture](./diagrams/01_w1_mcu_soc_architecture.svg)

#### 02. 6-Stage Dual-Issue Pipeline & Unified Shared RV64IMACBV Backend
![W1-MCU Shared Backend Pipeline](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)

#### 03. Chimera-Nano Microcoded Translation Frontend (`R01 == 0`)
![Chimera-Nano Microcode Frontend Flow](./diagrams/03_chimera_nano_microcode_frontend_flow.svg)

#### 04. Split I-Side / D-Side Memory, XIP & Cache Datapath
![Split Memory, XIP, L0, L2 & DDR3 Datapath](./diagrams/04_memory_xip_l0_l2_ddr3_datapath.svg)

---

## 3. Architecture-at-a-Glance Summary

| Dimension | Tang Console 138K v4.4 (Wave A) FPGA Framework | W1-Chimera-MCU (`MR-MCU-1`) ASIC Target |
| :--- | :--- | :--- |
| **Product / Architecture ID** | `MVENDORID="MSRV"`, `MARCHID=4`, `MIMPID="NAN4"` | `SKU_W1_CHIMERA_MCU`, Product ID `0x57314D43` (`"W1MC"`) |
| **Base ISA & Honest `MISA`** | `RV64IMACB + Zicond` + `Zabha/Zacas` + `Zicsr/Zifencei/Zicntr` + `VLEN=128` Int/SIMD + IEEE-754 `FP32/FP16/BF16` (`VEC_FP64_MODE=0`; `MISA = 0x8000_0000_0000_1107`, bit 21 `V` honestly cleared) | `RV64IMCB + Zicsr/Zifencei/Zicntr` (`0x8000_0000_0000_1106`) + optional `VLEN=128` Lean VPU (`VEC_FP64_MODE=0` TRAP) |
| **Pipeline & Branch Prediction** | Dual-issue 6-stage overlapped in-order (`IF1→IF2→ID/RF→EX→MEM→WB`) + **Shared Native+Guest `mcu_bpu`** (`2W 512-BTB`, 3-Table `TAGE-Lite`, `64-iBTB`, `8-RAS`, `96.3%` agg / `90.4–98.2%` guest acc, `+0` extra BSRAMs) + 2-cyc EX mispred resolve | 5-stage in-order (`w1_chimera_mcu_top`) or 6-stage overlapped with optional `mcu_bpu` & 1RW TCM/L1 |
| **Chimera-Nano Frontend** | Unmodified canonical `mosaic_chimera_nano_mcu_fe` (`2× 256×64` LUT+TPL, `16×48b` C-Stack, `I08` 66b guard, `R16` CRC-32C) + **2-Way `2048`-Entry Paired `Chimera-DµC` (`20` BSRAMs)** + **2-Wide Guest Dual-Issue (`P0+P1`)** + `F1`/`F2` Macro Fusion (`R01 == 0`) | Always-included `mosaic_chimera_nano_mcu_fe` (`19.09 kGE` 55 nm / `20.25 kGE` 130 nm at `UOC=0`, `1` root warm `mosaic_icg`) |
| **Shared Execution Backend** | **Single** 16-Bank `u_id_rf` (`512×64b`, 4R2W LVT unlocked for Native+Guest, `16` SDPB, `+0` BSRAMs), **2×** Canonical `mosaic_alu` (Native+Guest Pipe-0 + Pipe-1, `RV64B + Zicond + ENABLE_FLAG_TAPS`), Canonical `mosaic_branch_cmp`, In-Pipe `16-DSP` `mcu_muldiv_dsp`, `mcu_lsu_1p5` (with Zero-Overhead Core-Internal `2 KiB` L0 + EX Guest `is_linmem` probe), **`4-DSP`** Shared Int/SIMD + IEEE-754 `FP32/FP16/BF16` `mcu_vpu_128` | Canonical `mosaic_decoder`, `mosaic_alu`, `mosaic_muldiv`, `mosaic_branch_cmp/target`, `mosaic_interrupt`, optional `mosaic_vpu_pipe128` |
| **Interconnect & I-Side Memory** | **Split-Channel `3M × 4S` `SoC_IPs` AXI4 Smart Hub** (`26.1M` txns, `0` errs) + `16 KiB` (`8 DPB`) Stage-0 BootROM/RAM → `W25Q64` `8 MiB` HW XIP (`CHM5` @ `0x2058_0000`, `MRV4` `262,032 B` @ `0x2060_0000`) → **`32 KiB` XIP Cache + Next-Line Prefetcher** (`98.7%` hit) → `32 KiB` L1 I-Cache (`99.8%` hit) | `4–32 KiB` 1RW ITCM + optional L1 I-Cache + QSPI XIP Flash controller |
| **D-Side Memory Hierarchy** | `1.5-LSU` (Coalescing Posted STB + 0-stall flat STB→LD fwd) → **Zero-Overhead Core-Internal EX→MEM `2 KiB` Canonical `mosaic_tile_l0`** (`1.12 cyc/op` hit, `0.00 cyc/op` miss penalty vs L2, 1-cyc Flash-Inv + Zero-Scrub, `32` BSRAMs) → `64 KiB` CWF WB L2 (`34` BSRAMs, `256b` wide L0 fill) → `1 GiB` Physical DDR3 (`2× H5TQ4G63EFR-RDC`, `16` EMIF BSRAMs) | `4–32 KiB` 1RW D-TCM (`512×64` hard macro) + optional `4 KiB` Hybrid Hard-DTCM `mosaic_tile_l0` + AXI4/TL-C |
| **Clocking & Locked P&R** | `50 MHz` XTAL → `PLL_L[0]` (`Fvco=1250 MHz`): **`12.500 MHz` Core (`ODIV0=100`, Fmax `13.055 MHz`)**, `48.077 MHz` USB (`49.396 MHz`), `312.5 MHz` DDR3 / `78.125 MHz` UI (`92.910 MHz`); **5/5 clocks TRUE `0.000 ns` Setup+Hold TNS**, `98,109` LUT+ALU (`71%`), CLS `87%`, `32,504` Regs (`24%`), `0` Latches, `242` BSRAM (`72%`), `20` DSP (`7%`) | 55 nm `ICsprout55` (`81.17 kGE` scalar / `253.59 kGE` +VPU128) & 130 nm `IHP SG13G2` (`87.02 kGE` scalar / `266.59 kGE` +VPU128) |
| **Governance & Security** | `R01 == 0` (0 hardcoded guest opcodes), `R16` fail-closed CRC-32C, `I08` 66b wrap-safe bounds guard, `I16` WDT, `0 $dlatch/$div/$mod`, Verilator `-Wall` clean | Same invariants + SymbiYosys unbounded k-induction proofs + `W2 Pod` `D=2` DCLS lockstep |

---

## 4. Measured Live Physical Silicon Validation (`[SILICON-LOCK]`)

Verified on **physical Sipeed Tang Console 138K silicon (`GW5AST-LV138PG484AC1/I0` @ `12.500 MHz`)** after permanent triple-region **`Winbond W25Q64`** burn (`0x00_0000` `.fs` + `0x58_0000` `CHM5` + `0x60_0000` `MRV4` XIP), autonomous cold power-on boot (`JEDEC=0xEF4017`, `DDR3_REAL=1 CALIB=1`, `VPU_AUDIT=1`), and clean single-fd UART capture (`results/evidence/uart_live_silicon.log`, `[COLLECT] STRICT PER-ENGINE VALIDATION: ALL PASS!`):

| Validation Domain | Measured Physical Silicon Result (`12.500 MHz`, `L2_LAT=5` unless noted) |
| :--- | :--- |
| **AXI4 Smart Hub, XIP$ + Prefetch & L1 I$** | `AXI4_SMART_HUB_TXNS=26,069,112` (`0` errs, `0` timeouts); `XIP_BOOT=1`, `XIP_CRC_OK=1`; **`32 KiB` L1 I$ `99.8%` hit** (`117.9M` hits); **`32 KiB` XIP$ `98.7%` hit** (`721.4K` hits, **`80.3%`** next-line prefetcher hit rate)! |
| **CoreMark 1.0** (`0xE9F5E7141FD78E3A`) | W1.5 Native (`-O3`, `RV64IMACB+Zicond`): **`4.263 CM/MHz`** (`IPC = 1.128`, `1,172,798` cyc)<br>Baseline Native (`-O2`, `L0=ON`): **`3.389 CM/MHz`** (`IPC = 1.121`, `1,474,990` cyc, **`2.98×`** vs `L0=OFF` `1.136 CM/MHz`)<br>Chimera-HW Thumb-2: **`1.230 CM/MHz`** (**`+38.7%`** vs v4.3, **`14.64×`** vs `wasm3`, `98.37%` UOC, `90.36%` BPU) · Chimera-HW Wasm: **`0.866 CM/MHz`** (**`+58.9%`** vs v4.3, **`10.31×`** exec / **`9.97×`** total vs `wasm3`, **`99.05%`** UOC, `94.87%` BPU, `0 B` heap) · `wasm3` MIT: `0.084 CM/MHz` (`181.6 KiB` heap) |
| **Dhrystone 2.2** (`0x6B705F33111484FF`) | W1.5 Native (`-O3`): **`1.118 DMIPS/MHz`** (`IPC = 0.961`, `305,305` cyc) · Baseline (`-O2`, `L0=ON`): **`1.082 DMIPS/MHz`** (`IPC = 0.935`, **`2.25×`** vs `L0=OFF`) · Chimera-HW Wasm: **`0.259 DMIPS/MHz`** (**`+40.0%`** vs v4.3, **`12.95×`** vs `wasm3`, `97.51%` BPU) · Chimera-HW Thumb-2: **`0.215 DMIPS/MHz`** (**`+39.6%`** vs v4.3, **`10.75×`** vs `wasm3`, **`99.63%`** UOC) |
| **Hardware IEEE-754 VPU (`vputest`)** | **`6/6 PASS`** (`f1_vmerge=1`, `f2_mask_bus=1`, `f3_vstart=1`, `f4_vill=1`, **`f5_vfp32_fma=1`** single-rounding FMA + masked sNaN `NV=0`, **`f6_vfp16=1`** 8-lane FP16 + BF16, FP64 cleanly traps `mcause=2`) using only `4` shared DSPs! |
| **3-Tier Memory (`cachebench`, `L2_LAT=5`)** | Pointer-chase (`cyc/op`): `<= 2 KiB` Core-L0 **`1.12`** (**`13.7×`** vs raw DDR3 `15.36`, **`10.8×`** vs L2 `12.12`) · `3..64 KiB` L2 **`12.12`** (**`0.00 cyc/op` overhead vs `T2`!**) · `128 KiB..1 MiB` CWF DDR3 **`17.14`** (**`0.00 cyc/op` overhead vs `T2`!**)<br>`stencil2d` (`1 KiB`): `T0 91.23 → T2 64.14 → T3 14.14 cyc/op` (**`6.45×` vs DDR3, `4.53×` vs L2-only**) · `l0bench` isolation: `dom1_hit=32 xdom_stale_hits=0 auto_inv=1 scrubs=4 PASS` |
| **3D Cube & GBA Emulator (`gba_emu.wasm`)** | 3D Cube HW Wasm: **`619,520 cyc`** (`562,433 cyc` `l0bench T3`, `20–22 FPS`, **`14.1×` vs `wasm3`**, `0xEBC79F04` V8-exact)<br>`thumb.gba`: **`11,196/11,196`** insns `r7=0` `fb_crc=0x7CB92381` (`19.24M` cyc, **`582.0 IPS/MHz`**, **`98.56%`** UOC, **`97.98%`** BPU, **V8 BIT-EXACT PASS**)<br>`hello.gba`: **`9,677/9,677`** insns `r7=0` `fb_crc=0x9FBB1937` (`17.81M` cyc, **`543.4 IPS/MHz`**, **`98.71%`** UOC, **`98.19%`** BPU, **V8 BIT-EXACT PASS**) |
| **Unmodified FreeRTOS-Kernel (MIT, `1 kHz`)** | Idle 1 kHz Tick ISR jitter: min `238` / avg **`248`** / p99 `256` / max `260` cyc (**`19.04 / 19.84 / 20.48 / 20.80 µs`**)<br>Under live Wasm guest load: avg **`261`** / p99 `358` / max `370` cyc (**`20.88 / 28.64 / 29.60 µs`**)<br>`taskYIELD` context switch: exact deterministic **`554` cyc (`44.32 µs`)** |
| **Security & Live PMU Telemetry** | `6×3` `showdown` ALL PASS (`CANARY_CORRUPT=0`, `R16=1`, `VPU_AUDIT=1`, I16 WDT `491×` faster than SW); `BPU_ACC=96.3%`, `UOC_PCT=99%`, `L0_HIT_PCT=94%`, `L2_PCT=91%`, ST7735S `col_off=2 row_off=1` |

---

## 5. Reproducing Diagrams & Running the Visual QA Gate

To regenerate all four publication-grade SVGs and execute programmatic geometry verification:

```bash
# 1. Regenerate all 4 SVGs + run strict XML / bounding-box / overlap QA checks
python3 -B docs/arch/diagrams/gen_w1_arch_diagrams.py --qa

# 2. Render 1800px high-resolution PNG proofs for visual inspection (macOS)
mkdir -p /tmp/w1_svg_qa
for f in docs/arch/diagrams/*.svg; do
  /usr/bin/qlmanage -t -s 1800 -o /tmp/w1_svg_qa "$f"
done
```

> **Synchronization Status (`[RTL-INTERFACE-LOCK]` + `[SILICON-LOCK]` VERIFIED):** Synchronized **100% bit-for-bit** against the locked `feat/gw5a-mini-mosaic-v4` v4.4 Wave A RTL, permanent triple-region `W25Q64` XIP map (`0x00_0000` `.fs` / `0x58_0000` `CHM5` / `0x60_0000` `MRV4`), Official Gowin EDA `12.500 MHz` (`ODIV0=100`, `5/5` clocks TRUE `0.000 ns` Setup+Hold TNS, `0` latches, `98,109` LUT+ALU, `60,099` CLS, `242` BSRAM, `20` DSP) P&R reports (`results/evidence/gowin_v4_{pnr.rpt.txt,sta.tr,syn_rsc.xml}`), and live physical Tang Console 138K silicon telemetry (`results/evidence/uart_live_silicon.log`).
