# W1.5-Chimera-MCU Baseline & Tang Console 138K v4.5 (Wave B) Modular Framework Specification

**Document ID:** `MOSAIC-W1-MCU-ARCH-001`
**Applies To:** `W1.5-Chimera-MCU` (`MR-MCU-1`, Product ID `0x57314D43`) Mid-Performance IoT MCU Baseline & Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) v4.5 Wave B FPGA Framework (`feat/gw5a-mini-mosaic-v4`)
**Companion Specs:** [CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md) · [MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)
**Key Diagrams:** [01_w1_mcu_soc_architecture.svg](./diagrams/01_w1_mcu_soc_architecture.svg) · [02_w1_mcu_core_shared_backend_pipeline.svg](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)

---

## 1. Product Lineage & Architectural Positioning

The MosaicRV MCU processor family spans from an ultra-compact single-core microcontroller (`W1-Chimera-MCU`) to a dynamically morphic dual-slice safety/performance pod (`W2 Pod`) and an out-of-order vector MCU (`W2-MCU`). The **Tang Console 138K v4 Modular Framework** is the live-silicon FPGA engineering platform for **W1-Chimera-MCU**, deliberately structured so that the RTL hierarchy, shared execution backend, unmodified canonical `mosaic_chimera_nano_mcu_fe` frontend, unmodified canonical `mosaic_tile_l0` sector cache, CSR/PMU ABI, and FreeRTOS container contract translate 1:1 into 55 nm (`ICsprout55`) and 130 nm (`IHP SG13G2` / `SG13CMOS5L`) tapeout vehicles.

### 1.1 MosaicRV MCU-to-Pod Scaling Matrix

All ASIC stdcell areas and SRAM macro footprints below are live Yosys + OpenSTA measurements from canonical `master @ 5e36ae93` (`results/reports/w25_5_mcu_nano_vpu_ppa.md`); FPGA figures reflect the Tang Console 138K v4 (`GW5AST-LV138`) modular architecture.

| Attribute | **Tang Console 138K v4 (FPGA Prototype)** | **W1-Chimera-MCU (`MR-MCU-1`, `VPU=0`)** | **W1-Chimera-MCU (`MR-MCU-1`, `VPU=1`)** | **W2-MCU (`MR-MCU-2`)** | **W2 Pod (`MR-W2-POD`, `2×W1↔W2`)** |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **SKU / Product ID** | `NAN4` (`MARCHID=4`, `MVENDORID="MSRV"`) | `SKU_W1_CHIMERA_MCU` (`0x57314D43`) | `SKU_W1_CHIMERA_MCU` (`0x57314D43`) | `SKU_W2_CHIMERA_MCU` (`0x57324D43`) | `SKU_W2_POD_2XW1_MCU` (`0x57325044`) |
| **Canonical Top RTL** | `rtl/soc/tang_console_138k_v4_gowin_top.sv` → `mcu_core_top` | `products/w4_chimera_mpu/rtl/w1_chimera_mcu_top.sv` | `products/w4_chimera_mpu/rtl/w1_chimera_mcu_top.sv` | `products/w4_chimera_mpu/rtl/w2_chimera_mcu_top.sv` | `products/w4_chimera_mpu/rtl/w2_pod_top.sv` |
| **Core Topology** | 2-Wide Dual-Issue, 6-Stage Overlapped In-Order + IF1 Zero-Bubble `mcu_bpu` | 1-Wide, 5-Stage In-Order (M-mode, Bare) | 1-Wide, 5-Stage In-Order + Internal VPU | 2-Wide OoO (`mosaic_core` `p2`, ROB=64, PRF=96) | 2×W1 Split ↔ 2W Fused ↔ `D=2` DCLS Lockstep |
| **Base ISA Profile** | `RV64IMACBF + Zfh + Zfbfmin + Zicond + Zabha/Zacas` + Disagg `VLEN=128` VPU/FPU (`VEC_FP64_MODE=0`, `MISA=...1127`) | `RV64IMCB + Zicsr/Zifencei/Zicntr` | `RV64IMCB + Zicsr` + Lean `VLEN=128` (`FP64=0`) | `RV64IMACBV + Zicsr/Zicond` (Mandatory `VLEN>=128`) | Lean `RV64IMCB + Zaamo/Zalrsc + Zicond` + Shared `VLEN=128` |
| **Privilege / MMU** | M-mode Only, Bare (0 MMU bloat) | M-mode Only, Bare (0 MMU bloat) | M-mode Only, Bare (0 MMU bloat) | M / S / U (Canonical `mosaic_core`) | M / U, Bare + 16-entry PMP (0 MMU bloat) |
| **Chimera-Nano FE** | Unmodified `mosaic_chimera_nano_mcu_fe` + **2W `2048`-ent Paired `Chimera-DµC`** + Shared `u_bpu` + 2-Wide Guest Dual-Issue + Wasm `f32.*` | Always-included `mosaic_chimera_nano_mcu_fe` (`EMIT_W=1, UOC=0`) | Always-included `mosaic_chimera_nano_mcu_fe` (`EMIT_W=1, UOC=0`) | Always-included `mosaic_chimera_nano_mcu_fe` (`EMIT_W=2, UOC=32`) | `2×` `mosaic_chimera_nano_mcu_fe` (`EMIT_W=1`, 1+1 Fused) |
| **Vector / Scalar FP (`VLEN=128`)** | **Disagg Dual-Lane VPU/FPU** (`8×` Shared DSPs, `2×FP32 FMA/c`, SRT-4 DivSqrt, `32×64b` NaN-Box FPR, `u_icg_vpu_fp`) | Omitted (`VPU_EN=0`) | `mosaic_vpu_pipe128` (`VEC_FP64_MODE=0` TRAP) | Mandatory `mosaic_vpu_pipe128` (`$error` if disabled) | `1×` Shared `mosaic_pod_shared_vpu` (`2×` isolated VRFs, `-50%` pipe) |
| **Local Memory / Cache** | `16 KiB` Stage-0 BRAM + `32 KiB` XIP$ & Prefetcher + `32 KiB` L1 I$ + **Hybrid `2+2 KiB` L0/DTCM** + `64 KiB` CWF L2 + `1 GiB` DDR3 | `4 KiB` 1RW D-TCM (`512×64`) + `64b` I/D Bus | `4 KiB` 1RW D-TCM (`512×64`) + `64b` I/D Bus | `16–32 KiB` L1I/D + `4–8 KiB` Tile-L0 | `2×(8K L1I/D + 4K L0)` ↔ Fused `16K/16K + 8K` `pa[6]` L0 |
| **55 nm `ICsprout55` Stdcell** | **`555.04 kGE`** (`0.799 mm²`, `16,315` FFs, `2× CKGTX2` ICG) · FPGA: `10.000 MHz` `ODIV0=125`, `5/5 0 TNS` | **`81.17 kGE`** (`4,927` FFs, `0.1789 mm²` bare) | **`253.59 kGE`** (`15,491` FFs, `0.4272 mm²` bare) | `mosaic_core p2` + **`50.83 kGE`** Nano (`UOC=32`) | **`534.94 kGE`** (`36,750` FFs, `0.8403 mm²` w/ `L0=8L`) |
| **130 nm `IHP SG13G2` Stdcell** | — | **`87.02 kGE`** (`3` hard SRAMs, `7.44 uW` TT leak) | **`266.59 kGE`** (`3` hard SRAMs, `22.71 uW` TT leak) | `mosaic_core p2` + **`56.98 kGE`** Nano (`UOC=32`) | **`572.48 kGE`** (`4` Nano SRAMs, `48.50 uW` TT leak) |
| **Chimera-Nano Share** | **`16,368` LUT / `2,520` ALU / `31` BSRAM** (2-Wide Paired `Chimera-DµC` + Shared `u_bpu`, legacy slow-path retired) | **`19.09 kGE`** (`23.5%` of scalar MCU) | **`19.09 kGE`** (`7.5%` of vector MCU) | **`50.83 kGE`** (`-88.6%` vs legacy `P2`) | `2× 19.09 kGE` (`7.1%` of W2 Pod) |

> **Methodology & Honesty Disclosure:** Canonical ASIC kGE and leakage figures above are pre-placement Yosys/OpenSTA measurements (`master @ 5e36ae93`); full-core post-PnR silicon frequency signoff requires CTS, high-fanout buffer trees, and hard-SRAM VRF/L0 macro binding. No functional-safety certification (`SIL`/`ASIL`) is claimed from RTL alone.

---

## 2. Three-Layer Modular RTL Hierarchy

The Tang Console 138K v4 framework strictly enforces a textbook **3-layer processor architecture** under `rtl/` (driven by one authoritative source manifest `rtl/rtl_sources.f`), separating the reusable MCU processor IP (`rtl/mcu_core/`), the physical memory subsystem (`rtl/mem/`), and the board-level SoC peripherals (`rtl/soc/`). All files across all three layers must satisfy **`R01 == 0`** (zero hardcoded external guest ISA opcodes or identifiers), **`0` `$dlatch`/`$div`/`$mod`**, **`Verilator -Wall` clean (`0` warnings)**, and clean **GowinSynthesis** inference.

```text
products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/rtl/
├── rtl_sources.f                        # Single authoritative compilation manifest (Verilator/Gowin/OSS)
├── mcu_core/                            # Layer 1: Reusable W1-MCU Core IP (Shared RV64IMACBV Backend + Chimera-Nano FE)
│   ├── mcu_core_pkg.sv                  # Shared enums, CSR/trap IDs, BPU/pipeline/LSU/microcode structs
│   ├── mcu_core_top.sv                  # Lean structural core top & unified native/guest arbitration glue
│   ├── mcu_if_stage.sv                  # IF1/IF2 Fetch + 16B NPIPE/IBUF Aligner + RVC 16/32b Expander
│   ├── mcu_icache_32k.sv                # 32 KiB Direct-Mapped L1 I-Cache (1024×32B, 17 BSRAMs, 1-cyc FENCE.I)
│   ├── mcu_bpu.sv                       # 2W 512-BTB + 3-Table TAGE-Lite + 64-iBTB + 8-Entry Shadow RAS + 64b PMU (9 BSRAMs)
│   ├── mcu_id_rf_stage.sv               # Dual-Issue mosaic_decoder + 16-Bank 512×64b 4R2W BSRAM RF + Forwarding
│   ├── mcu_ex_stage.sv                  # Dual-Issue EX/AGU: 2× Canonical mosaic_alu (Pipe0+Pipe1, RV64B+Zicond+FlagTaps) + mosaic_branch_cmp + In-Pipe 16-DSP MulDiv
│   ├── mcu_muldiv_dsp.sv                # 16× MULTALU27X18 2-cyc In-Pipe 64×64 Multiplier + canonical mosaic_muldiv Divider
│   ├── mcu_lsu_1p5.sv                   # 1.5-LSU + Hybrid 2+2 KiB Canonical mosaic_tile_l0 (ENABLE_DTCM_MODE=1) + Posted STB + Inline I08
│   ├── mcu_amo_alu.sv                   # Single-carry-chain RV64A + Zabha (.B/.H) + Zacas (AMOCAS) Atomic ALU
│   ├── mcu_fp_lane.sv                   # IEEE-754 FP32/FP16/BF16 Single-Rounding FMA/ALU/CVT Lane (4× MULTALU27X18 DSPs each)
│   ├── mcu_fp_divsqrt.sv                # Shared Non-Blocking Iterative SRT-4 IEEE-754 FDIV/FSQRT Unit (Scalar + Vector)
│   ├── mcu_fpr_rf.sv                    # Independent 32×64b 6R3W NaN-Boxed Architectural Scalar FPR (`f0..f31`, 12 BSRAMs)
│   ├── mcu_vpu_128.sv                   # Disaggregated Dual-Lane VPU/FPU (2× mcu_fp_lane = 8 DSPs, 4 BSRAM VRF, u_icg_vpu_fp)
│   ├── mcu_csr_pmu_trap.sv              # M-Mode/FP(mstatus.FS/fcsr)/RVV/Chimera/Power CSRs (0x7C0..0x7E1), 64b PMUs, I16 WDT
│   ├── mcu_chimera_fe.sv                # Pure R01=0 2-Wide Pipelined Chimera-Nano Wrapper (unmodified mosaic_chimera_nano_mcu_fe)
│   ├── mcu_chimera_ucode_seq.sv         # 2-Wide Microcode Sequencer (P0+P1 + F1/F2 fusion + Wasm f32.* HW path)
│   └── mcu_bsram_uoc.sv                 # 2-Way 2048-Entry Paired Folded-Hash BSRAM Generic µop Cache (20 BSRAMs, sram_sleep_en)
├── mem/                                 # Layer 2: Split BootROM + XIP Cache + 3-Tier Data Memory Hierarchy
│   ├── tang_bram_bootrom.sv             # 16 KiB True Dual-Port Stage-0 BootROM (8 DPB BSRAMs; Port-A IF, Port-B AXI4)
│   ├── tang_xip_cache_prefetch.sv       # 32 KiB 2-Way Hardware XIP Cache + Autonomous Next-Line Stream Prefetcher (19 BSRAMs)
│   ├── w4_tile_l0_data_gw5a.sv          # GW5A SDPX9B 1RW Data SRAM Mapping Adapter for Core-Internal mosaic_tile_l0
│   ├── tang_l2_cache_64k.sv             # 64 KiB Write-Back Direct-Mapped BSRAM L2 (34 BSRAMs, 256b L0 Fill + Critical-Word-First)
│   └── tang_ddr3_subsys.sv              # Real 1 GiB Physical DDR3 EMIF v5.9 (2× H5TQ4G63EFR-RDC) + 2-FF Toggle CDC
└── soc/                                 # Layer 3: Split-Channel AXI4 Smart Hub, Peripherals & Clocking Wrappers
    ├── tang_axi4_smart_hub.sv           # SoC_IPs Split-Channel 3-Master × 4-Slave AXI4 Smart Hub + Registered Slices (AR/R || AW/W/B)
    ├── tang_spi_flash.sv                # Dual-Port Mode-0 W25Q64 Master: MMIO (0x1004_0000) + 8 MiB HW XIP (0x2000_0000)
    ├── tang_uart_console.sv             # Unified Console Tee: 115200 8N1 UART (U15/V14) + USB CDC-ACM (0x1000_0000)
    ├── tang_usb_cdc_soft.sv             # Pure-Verilog 12 Mbps Full-Speed USB 1.1 CDC-ACM Device (48.077 MHz)
    ├── tang_st7735s_spi_dma.sv          # ST7735S 128×160 RGB565 SPI Master + AXI4 Read-Master Framebuffer DMA (0x1001_0000)
    ├── tang_gpio_btn_led.sv             # Debounced Buttons (AA13/AB13), Edge IRQ, 2s Dual-Hold Soft-Reset, PMOD1 8-LED
    ├── tang_ws2812_ctrl.sv              # Hardware 800 kHz NZR Dual WS2812 RGB Controller (J16, 0x1003_0000)
    ├── tang_console_138k_soc_top.sv     # Structural SoC Top (CLINT, L0/L2 MMIO, Reset Sync, all Layer 1-3 blocks)
    └── tang_console_138k_v4_gowin_top.sv# GW5AST-138B Hard PLL_L[0] + PLL_INIT Top Wrapper (5 Clock Domains)
```

### 2.1 Layer 1 Module Specification (`rtl/mcu_core/`)

| Module | Instance | Key Parameters | Storage / Hard Macros | Core Responsibility & Interface Contract |
| :--- | :--- | :--- | :--- | :--- |
| `mcu_core_pkg` | `package` | `MISA_VAL=64'h8000_0000_0000_1107` | 0 | Canonical CSR map, exception causes (`20..27`), `core_top_st_e`, `bpu_pred_t`, `bpu_upd_t`, `id_to_ex_t`, `ex_to_mem_t`, `amo_dec_t`, `rvv_dec_t` (incl. 23 canonical `VFOP_*` FP ops), microcode sideband structs. |
| `mcu_if_stage` | `u_if_stage` | `RESET_PC=0x8000_0000` | `16 B` NPIPE + `16 B` IBUF FFs | Fetches 64b words from Port-A Stage-0 BRAM (`0x8000_0000..0x8000_3FFF`) or `u_icache` (`0x2000_0000` XIP & `0x4000_0000` DDR3); aligns 16b RVC / 32b RV64 instructions; manages 4-beat `32 B` I-Cache refills and 2-beat guest `IBUF` window refills. |
| `mcu_icache_32k` | `u_icache` | `1024 lines × 32 B` | `16` SDPB data + `1` SDPX9B tag (`17` BSRAMs) + `1024` valid FFs | Direct-mapped 1-cycle hit L1 I-Cache; `FENCE.I` 1-cycle synchronous flash invalidation; 64-bit `pmu_hits_o` / `pmu_misses_o`. |
| `mcu_bpu` | `u_bpu` | `2W 512-BTB, TAGE-Lite, 64-iBTB, 8-RAS` | `9` BSRAMs (`2W` BTB + `T0/T1/T2` + `iBTB`, **`+0` for Guest!**) | **Shared Native + Guest BPU** (`+0` BSRAMs): 1-cycle lookup from Native IF1 (`mode_key == 0`) or Guest `FE_STREAM` (`mode_key != 0`) with `guest_mode` domain tag bit & epoch/pack-hash isolation; `2W 512`-entry `51b` BTB; 3-table TAGE-Lite (`T0/T1/T2`, 16b Spec/Arch GHR); `64×40b` `iBTB`; 8-entry shadow RAS; 1024-cyc POR scrubber; 64-bit `BPU_PREDS` / `BPU_MISPREDS`. |
| `mcu_id_rf_stage` | `u_id_rf` | `BANKS=16 (512×64b), 4R2W` | `16` SDPX9B BSRAMs (`+0` for Guest!) | Instantiates dual-issue canonical `mosaic_decoder`, RV64A/Zabha/Zacas + RVV 1.0 decode overlays, Banked `512×64b` 4R2W GPR file (`{rf_bank_i[3:0], reg_idx[4:0]}`) unlocked for **both Native and 2-wide Guest Dual-Issue** with bank-aware 9-bit RAW/WAW hazard checks + Pipe-1 Stack-RAT snoop, load-use interlock, and 4-tap forwarding (`MEM → WB → RF_WB → BSRAM`). |
| `mcu_ex_stage` | `u_ex_stage` | `PIPE_MUL_EN=1`, `ENABLE_FLAG_TAPS=1` | `16` `MULTALU27X18` DSPs (via `u_muldiv`) | **Dual-Issue Unified Scalar Execution Engine** serving `CORE_NPIPE` and 2-wide pipelined `CORE_GUEST`: **two** unmodified canonical `mosaic_alu` units (Pipe-0 + Pipe-1 unlocked for Guest Mode, full `RV64B` `Zba/Zbb/Zbs` + `Zicond` + `ENABLE_FLAG_TAPS` 32-bit `NZCV`), unmodified canonical `mosaic_branch_cmp` (resolving Native branches + Guest `F1`/`F2` fused branches & `u_bpu` updates), dedicated AGU + unaligned split detector, and in-pipeline `u_muldiv`. |
| `mcu_muldiv_dsp` | `u_muldiv` | `PIPE_MUL_EN=1` | `16× MULTALU27X18` DSPs | 2-cycle in-pipeline `64×64 → 128b` signed/unsigned multiplier (`4×17b` limb decomposition) + unmodified canonical `mosaic_muldiv #(.PIPE_MUL_EN(0))` iterative divider (`0 $div/$mod`, zero pipeline exit/flush). |
| `mcu_lsu_1p5` | `u_lsu_1p5` | `STB_ENTRIES=4`, `SETS=16` | `32` SDPX9B L0 BSRAMs + `4×133b` STB FFs | Unified `1.5-LSU` embedding unmodified canonical `2 KiB` `mosaic_tile_l0` directly inside EX→MEM (`1.12 cyc/op` hit, zero load-use stall, zero miss overhead!) for both Native and Guest `is_linmem` accesses, `0.5-LSU` 4-entry Coalescing Posted STB with 0-stall byte-exact store-to-load forwarding, `1.0-LSU` 2-beat unaligned split engine, RV64A+Zabha+Zacas via `mcu_amo_alu`, LR/SC reservation, `vstart`/mask-exact VMEM, and inline `I08` 66-bit guest bounds gating. |
| `mcu_amo_alu` | `u_amo_alu` | `B/H/W/D` | 0 | Single-carry-chain atomic RMW ALU supporting RV64A (`SWAP/ADD/XOR/AND/OR/MIN/MAX/MINU/MAXU`), Zabha (`.B`/`.H`), and Zacas (`AMOCAS.{B,H,W,D}`). |
| `mcu_vpu_128` | `u_vpu_128` | `VLEN=128, ELEN=64, VEC_FP64_MODE=0` | **`4× MULTALU27X18` Shared Int+FP DSPs** + `4` SDPX9B VRF (`32×128b`) | Lean `VLEN=128` Integer/SIMD + **Real Hardware IEEE-754 `FP32 / FP16 / BF16`** VPU serving BOTH native RVV 1.0 and Chimera-Nano Wasm `v128`: 2-beat 64b ALU & funnel shifter, 4-beat byte permute crossbar, shared `4×(17×17)` Int/FP DSP array, single-rounding `vfmacc` FMA, all 5 `frm` rounding modes, sticky `fflags` with strict masked/`vstart`/tail suppression, `v0` shadow register; `FP64` (`SEW=64`) cleanly traps (`mcause=2`). |
| `mcu_csr_pmu_trap` | `u_csr_pmu_trap` | `RESET_PC=0x8000_0000` | CSR & 64b PMU FFs | M-Mode, RVV, and Chimera Supervisor CSRs (`0x7C0..0x7DE`); 64-bit MSB-wrap extension over canonical 32-bit counters; `I16` Guest Cycle WDT; `MEI > MSI > MTI` priority interrupt controller. |
| `mcu_chimera_fe` | `u_chimera_fe` | `EMIT_W=2, CSTACK_DEPTH=16, R01=0` | `2× 256×64` BSRAM (LUT+TPL) + `16×48b` C-Stack FFs | **Pure 2-Wide Translation Frontend**: wraps 100% unmodified canonical `rtl/core/mosaic_chimera_nano_mcu_fe.sv` (`R16` CRC-32C fail-closed pack lifecycle, `I08` 66-bit guard, 0-cycle native bypass + warm ICG) + paired `mcu_bsram_uoc` + `mcu_chimera_ucode_seq`; wired into shared `u_bpu` for zero-bubble guest branch speculation (`F1`/`F2` fusion) + exact rollback; emits up to **2 standard 32-bit RV64IMACBV µops/cycle** into Pipe-0 + Pipe-1 (`0` guest ALUs/shifters/RFs!). |
| `mcu_chimera_ucode_seq` | `u_ucode_seq` | `R01=0` | Compact BSRAM spill/CF/itbl tables | Expands multi-µop guest macros (LEB128 varint, Stack-RAT spill/fill when TOS>4, `call`/`call_indirect`/`return`, UOC-cached `br_table`, `memory.grow`, `0xFD` v128 prefix, Thumb-2 `PUSH`/`POP`/`LDMIA`/`STMIA`) into deterministic native RV64IMACBV µop sequences. |
| `mcu_bsram_uoc` | `u_bsram_uoc` | `ENTRIES=2048 (2W×1024), Paired, R01=0` | `20× SDPX9B` BSRAMs (`2 ways × 180b`/entry) | **2-Way Paired `Chimera-DµC`**: ISA-agnostic folded-hash (`{pc[10]^pc[0], pc[9:1]}`) warm µop cache (`22b` tag, 256b folded PLRU, `1-cycle` hit, `12-bit` epoch + dual-way scrubber) with dynamic sequential **Slot-1 pair learning** (`W1..W4`, `T2`, `T2-Shift`, `T2-Swap`, `F1`/`F2` fused pairs) emitting up to 2 RV64 µops/cycle into Pipe-0 + Pipe-1. |

---

## 3. Six-Stage Overlapped Pipeline & Unified Execution Backend

### 3.1 Pipeline Stages & Mode Convergence

The core maintains a **6-stage overlapped in-order pipeline (`CORE_NPIPE`)** for fast-path native RV64IMAC execution directly out of Stage-0 BootROM (`0x8000_0000`), Hardware SPI Flash XIP (`0x2000_0000`), and DDR3 (`0x4000_0000`), while multi-cycle instructions (`M` Mul/Div, `A`/Zabha/Zacas atomics, `V` 128-bit VPU, CSR/System, unaligned 2-beat splits) drain cleanly through `CORE_EXEC`, and Chimera-Nano guest containers (`mode_key != 0`) enter `CORE_GUEST` where the microcoded frontend injects standard native RV64IMACBV µops directly into the **exact same `u_id_rf` → `u_ex_stage` → `u_lsu_1p5` → `u_vpu_128` execution backend**.

| Stage | Module(s) | Key Operations | Latency / Bypass |
| :---: | :--- | :--- | :--- |
| **1. IF1** | `mcu_if_stage`, `mcu_bpu` | Issue 64-bit word address to Port-A Stage-0 BRAM (`0x8000_0000..0x8000_3FFF`) OR `32 KiB` L1 I-Cache (`0x2000_0000` XIP / `0x4000_0000` DDR3); concurrently launch 1-cycle synchronous `mcu_bpu` BTB+BHT lookup on `nif_pc_q`. | 1 cyc SRAM launch |
| **2. IF2 / Align** | `mcu_if_stage`, `mcu_icache_32k` | Compare L1 I-Cache tag (`valid_q[lidx] && tag == req_tag`); align 16-bit RVC or 32-bit RV64 word across the 16-byte dual-slot streaming buffer (`nib_lo_q`/`nib_hi_q`). On I-Cache miss, issue 4-beat `32 B` continuous-burst Wishbone refill. **In Guest Mode (`mode_key != 0`):** route guest bytecode window to `mcu_chimera_fe` (`0-cycle` bypass when `mode_key == 0`). | **1-cyc L1 I$ hit** (0-wait steady state); 0-cyc native bypass |
| **3. ID / Banked-RF** | `mcu_id_rf_stage` | Decode via canonical `mosaic_decoder` (native) or consume pre-decoded native µop from `mcu_chimera_fe`; qualify BPU prediction (`bpu_id_redir_o`, redirecting IF1 with only 1-cycle taken penalty on BTB hit!); read Banked `512×64b` 2R1W BSRAM GPR file (`{rf_bank_i[3:0], rs1/rs2}`); detect load-use interlock (`np_id_lu_c`). | 1 cyc synchronous RF read; **1-cyc BPU taken redirect** |
| **4. EX / Shared-ALU** | `mcu_ex_stage`, `mcu_muldiv_dsp` | Apply 4-level forwarding (`MEM → WB → RF_WB → BSRAM`); execute on **dual-issue `2×` unmodified canonical `mosaic_alu`** (Pipe-0 shared + Pipe-1 dual-issue, RV64I + RV64B `Zba/Zbb/Zbs` + `Zicond` + `ENABLE_FLAG_TAPS` NZCV) + canonical `mosaic_branch_cmp`; compute `AGU = rs1 + imm` + unaligned split check; resolve branches/JAL/JALR & emit authoritative `bpu_upd_o`; dispatch 2-cyc in-pipeline `16-DSP` MUL or iterative DIV. | 1 cyc ALU/AGU/Branch; 2 cyc 64×64 MUL; 2-cyc mispred flush |
| **5. MEM / 1.5-LSU** | `mcu_lsu_1p5`, `mcu_amo_alu`, `mcu_vpu_128` | DDR3 aligned stores enqueue into the **4-entry Posted STB (`0.5-LSU`)** in **1 cycle** (zero stall unless STB full); loads check STB address-match hazard (`stb_ld_hit_c`) before issuing to Wishbone (`2 KiB` L0 → `64 KiB` L2 → DDR3); **guest memory µops pass inline through `I08` 66-bit wrap-safe bounds guard before bus commit**; AMOs, 2-beat unaligned splits, and VMEM/VPU execute via shared `1.0-LSU` / `u_vpu_128`. | **1-cyc posted store**; 2-cyc L0 hit; 7-cyc L2 hit (5-cyc lat) |
| **6. WB** | `mcu_lsu_1p5`, `mcu_id_rf_stage` | Register load/ALU/MulDiv/CSR result into pure-FF `rf_wb_*_q`, commit to Banked `u_id_rf` (`{rf_bank_i, rd}`, suppressing `rd == x0` in Host Bank `0`), increment 64-bit `minstret` (and `chim_guest_cnt_q` on guest macro completion). | 1 cyc registered commit |

### 3.2 Branch Prediction Unit (`mcu_bpu`)

- **2-Way 512-Entry BTB (`256 sets × 2 ways × 50b` BSRAM):** Indexed by `pc[8:1]` (2-byte RVC granularity) with 14-bit tag `{pc[31:29], pc[19:9]}`, unambiguously distinguishing Stage-0 BootROM (`0x8000_*`), Hardware XIP Flash (`0x2000_*`), and DDR3 (`0x4000_*`) targets, plus `{is_cond, is_call, is_ret, is_indir}`, 1-cycle write-to-read bypass, and non-polluting write policy.
- **3-Table TAGE-Lite Conditional Predictor (`16-bit` Spec/Arch GHR):** `T0` base bimodal (`1024 × 2b`), `T1` short-history (`512 × 13b`, `ghr[5:0]`), and `T2` long-history (`512 × 13b`, `ghr[15:0]`) with longest-matching provider selection (`T2 > T1 > T0`), usefulness aging, and deterministic 1024-cycle POR hardware scrubber (`scrub_busy_q`).
- **64-Entry History-Hashed Indirect BTB (`iBTB`, `64 × 40b` BSRAM):** Indexed by `pc[6:1] ^ ghr[5:0] ^ ghr[11:6]` for indirect `JALR` dispatch (function pointers and switch tables).
- **8-Entry Shadow RAS:** Maintains both speculative (`spec_ras_q[0:7]`, `spec_sp_q`, `spec_cnt_q`) and architectural (`arch_ras_q[0:7]`, `arch_sp_q`, `arch_cnt_q`) return address stacks. Any EX-stage misprediction (`upd_mispred_i`) restores `spec_ras_q <= arch_ras_q` in 1 cycle with zero return-stack corruption.
- **64-Bit PMUs:** `CSR_BPU_PREDS64` (`0x7D9`) and `CSR_BPU_MISPREDS64` (`0x7DA`) report exact prediction accuracy (`BPU_ACC%`).

### 3.3 Hazard, Forwarding, Stall, Flush & Trap Contract

1. **Data Hazards & Forwarding:** `u_id_rf` forwards EX operands (`np_rs1_fwd_o`, `np_rs2_fwd_o`) in priority order:
   `x0 → 0` > `MEM (non-load ALU result)` > `WB (registered load/ALU)` > `RF_WB (in-flight BSRAM write port)` > `BSRAM read bypass (rf_byp_q)` > `BSRAM output (rf_rd_q)`.
   For back-to-back Load-Use dependencies (`ex_mem_kind == MEM_LOAD && (id_rs1 == ex_rd || id_rs2 == ex_rd)`), `np_id_lu_c` inserts a single 1-cycle bubble while holding `IF2`/`ID`, then forwards the loaded word from `WB` on the next cycle.
2. **Store-to-Load Ordering (`0.5-LSU` STB):** Every DDR3 store from `CORE_NPIPE` or `CORE_GUEST` posts into the 4-entry FIFO STB in 1 cycle. A younger load whose 64-bit word address matches any valid STB entry (`stb_ld_hit_c`) stalls until the STB drains that line to `u_tile_l0`/`u_l2_cache`, guaranteeing exact store-to-load coherence without an associative byte-merge CAM. Non-cacheable MMIO writes, AMOs, LR/SC, `FENCE`/`FENCE.I`, VMEM, and mode/trap transitions drain the STB completely (`stb_empty_w == 1`) prior to execution.
3. **Unaligned Memory Accesses:** `u_ex_stage` detects any load/store crossing an 8-byte doubleword boundary (`({1'b0, addr[2:0]} + size_bytes) > 8`) via `np_ex_split_c`, draining cleanly into `u_lsu_1p5`'s hardware 2-beat split FSM (zero misalignment traps for RV64 unaligned integer accesses, matching full `W1`/`W4` hardware alignment policy).
4. **Precise Traps & Interrupts:** Synchronous traps (`EXC_ILLEGAL_INSN=2`, `EXC_LOAD/STORE_ACCESS=5/7`, `EXC_ECALL_M=11`, Chimera traps `20..27`) and asynchronous M-mode interrupts (`MEI=11 > MSI=3 > MTI=7` when `mstatus.MIE == 1`) flush younger pipeline stages, drain pending STB entries cleanly if required, latch `mepc`, `mcause`, `mtval`, push `mstatus.MPIE <= mstatus.MIE; mstatus.MIE <= 0`, switch `rf_bank` back to **Host Bank `0`**, and vector deterministically to `{mtvec[63:2], 2'b00}`.

---

## 4. ISA, Lean VPU, CSR & 64-Bit PMU Contract

### 4.1 Honest ISA & `MISA` Disclosure

| Profile Item | Tang Console 138K v4 FPGA Prototype | Canonical `W1-Chimera-MCU` ASIC (`w1_chimera_mcu_top`) |
| :--- | :--- | :--- |
| **`MISA` Register (`0x301`)** | **`0x8000_0000_0000_1107`** (`RV64IMACB`, bit 1 `B=1`, bit 21 `V` **explicitly 0**) | `0x8000_0000_0000_1106` (`RV64IMCB`, `VPU_EN=0`) or `0x8000_0000_0020_1106` (`VPU_EN=1`) |
| **Mandatory Scalar ISA** | `RV64I` + `M` (`16-DSP` In-Pipe MUL + canonical DIV) + `A` (`LR/SC` + AMO + `Zabha` `.B/.H` + `Zacas` `AMOCAS.{B,H,W,D}`) + `C` (16-bit RVC) + `B` (`Zba`/`Zbb`/`Zbs`) + `Zicond` + `Zicsr`/`Zifencei`/`Zicntr` | `RV64IMCB` + `Zicsr`/`Zifencei`/`Zicntr` (`Zba`/`Zbb`/`Zbs`) |
| **Vector ISA Disclosure** | **Lean RVV 1.0 Integer/SIMD + Real Hardware IEEE-754 `FP32 / FP16 / BF16` (`VLEN=128, ELEN=64, LMUL <= 1, VEC_FP64_MODE=0`) + Wasm `v128` Accelerator.** Per RVV 1.0, setting `MISA.V=1` mandates `Zve64d` (vector FP64); because v4.3 implements full hardware `FP32`/`FP16`/`BF16` (`vputest 6/6 PASS`) while intentionally trapping `FP64` (`SEW=64`, `mcause=2`) to match canonical `VEC_FP64_MODE=0`, `MISA[21]` is **honestly cleared to `0`**. | `VPU_EN=1` wraps canonical `mosaic_vpu_pipe128` (`VEC_FP64_MODE=0` TRAP default, INT8/16/32/64 + FP32/FP16/BF16 + Wasm `v128`, zero FP64 vector HW). |

### 4.2 Lean `VLEN=128` VPU Semantics (GPT-6 Astra Pro Red-Team Verified)

Every RVV 1.0 edge case audited in v4 is strictly enforced in `mcu_vpu_128.sv`, `mcu_lsu_1p5.sv`, and `mcu_id_rf_stage.sv`:

1. **`vtype` / `LMUL` / `vill` Validation:** `vsetvli` / `vsetivli` / `vsetvl` validate all bits of `zimm`/`rs2`: legal `vsew in {0..3}` (`SEW = 8, 16, 32, 64`) and fractional/unit `LMUL in {1, 1/2, 1/4, 1/8}` compute exact `VLMAX = (VLEN / SEW) * LMUL` (requiring `VLMAX >= 1`). Any nonzero reserved bit, `vsew > 3`, `LMUL > 1` (`vlmul in {1, 2, 3, 4}`), or `SEW / LMUL > VLEN` sets **`vtype = 64'h8000_0000_0000_0000` (`vill=1`) and `vl = 0`**. Executing any vector op or vector load/store while `vill == 1` traps cleanly with `mcause = 2` (`EXC_ILLEGAL_INSN`).
2. **`vstart` Prestart Preservation:** Both `mcu_vpu_128` (arithmetic/permute/reduce/merge) and `mcu_lsu_1p5` (unit-stride/strided vector loads & stores) strictly leave elements `i < vstart` untouched (regardless of `vta`/`vma`) and emit **zero Wishbone bus transactions** for `i < vstart`. Upon legal vector op retirement, `vstart` clears to `0` per RVV 1.0.
3. **`vmerge` Body Write Semantics:** For `VOP_MERGE` (`vmerge.vvm/vxm/vim`), `v0[i]` acts strictly as the **source selector** (`v0[i] ? vs1/scalar/imm : vs2`) across all active body elements (`vstart <= i < vl`) — NEVER as a write-enable mask — while still preserving prestart (`i < vstart`) and tail (`i >= vl`, respecting `vta`).
4. **Masked Vector LSU Zero-Stray-Bus Guarantee:** `mcu_lsu_1p5` computes a single unified `vmem_elem_active_c = (!vmem_masked_q || v0_mask[idx])` gating **both** Wishbone `wb_cyc_o`/`wb_stb_o` assertion and FSM element advancement. Masked-off elements generate **literally 0 external bus transactions**.
5. **Real Hardware IEEE-754 `FP32 / FP16 / BF16` (`VEC_FP64_MODE = 0`):** `mcu_vpu_128` executes all 23 canonical `OPFVV`/`OPFVF` operations (`vfadd/sub/rsub`, `vfmul`, single-rounding FMA `vfmacc/vfnmacc/vfmsac/vfnmsac/vfmadd/vfnmadd/vfmsub/vfnmsub`, `vfmin/vfmax`, `vfsgnj/jn/jx`, `vmfeq/ne/lt/le/gt/ge`, `vfmerge/vfmv`, `vfclass`, `vfcvt`) across `SEW=32` (`FP32`) and `SEW=16` (`FP16`, or `BF16` when `vtype[8] altfmt=1`) using the live `frm` CSR and OR-accumulating exact sticky `fflags` (strictly suppressed for masked-off, prestart `< vstart`, and tail `>= vl` elements — verified by `vputest` 6/6 PASS!). Any `SEW=64` (`FP64`), `SEW=8` FP, or reserved `frm >= 5` traps deterministically (`mcause = 2`, `mtval = ir`).

### 4.3 Complete CSR & 64-Bit PMU Contract

#### Standard M-Mode, Vector & Identification CSRs

| Address | Name | Access | Reset / Fixed Value | Description |
| :---: | :--- | :---: | :--- | :--- |
| `0x001..0x003` | `fflags`, `frm`, `fcsr` | RW | `0` | Accrued FP/vector rounding & exception flags |
| `0x008..0x00A`, `0x00F` | `vstart`, `vxsat`, `vxrm`, `vcsr` | RW | `0` | RVV 1.0 element start index (7b, auto-cleared on retire), fixed-point saturation & rounding |
| `0x300` | `mstatus` | RW | `0x0000_0000_0000_1800` | Machine status (`MPP=M`, `MIE` bit 3, `MPIE` bit 7) |
| `0x301` | `misa` | RO | `0x8000_0000_0000_1107` | Honest `RV64IMACB` declaration (see §4.1) |
| `0x304`, `0x344` | `mie`, `mip` | RW/RO | `0` | Interrupt enables/pending: `MSIE/MSIP` [3], `MTIE/MTIP` [7], `MEIE/MEIP` [11] |
| `0x305`, `0x340..0x343` | `mtvec`, `mscratch`, `mepc`, `mcause`, `mtval` | RW | `mtvec=RESET_PC` | Direct-mode trap vector & precise trap context |
| `0xB00`/`0xC00`, `0xB02`/`0xC02`, `0xC01` | `mcycle`/`cycle`, `minstret`/`instret`, `time` | RW/RO | `0` | Full 64-bit hardware cycle, retired instruction, and CLINT `mtime` counters |
| `0xC20..0xC22` | `vl`, `vtype`, `vlenb` | RO | `vl=4, vtype=0x10, vlenb=16` | Active vector length, `vtype` (incl. `vill` bit 63), `VLEN/8 = 16` bytes |
| `0xF11..0xF14` | `mvendorid`, `marchid`, `mimpid`, `mhartid` | RO | `"MSRV"`, `4`, `"NAN4"`, `0` | Silicon & prototype identification CSRs |

#### Chimera-Nano Supervisor & 64-Bit PMU CSRs (`0x7C0..0x7DF`)

| Address | Name | Access | Description |
| :---: | :--- | :---: | :--- |
| `0x7C0` | `CSR_CHIM_MODE` | RW | `[7:0]` `mode_key` (`0`=0-cyc native bypass; `!=0`=guest active), `[15:8]` `saved_mode`, `[23:16]` `cond_pop_op`, `[27:26]` `cfg_lock[1:0]`, `[28]` `op_byte_sel` |
| `0x7C1` | `CSR_CHIM_XCMD` | RW | W: `{arg[55:0], op[2:0]}` issues `XCMD_{QUERY,STAGE,VALIDATE,ACTIVATE,ENTER,LEAVE,INVALIDATE,STAGE_CTL}`. R: `{osp, cstack_depth, cfg_wr_cnt, decode_epoch, xcmd_fault, rej, ok, active, pack_state[2:0]}` |
| `0x7C2` | `CSR_CHIM_CFG_ADDR` | RW | `[1:0]` `cfg_op` (`0=LUT, 1=TPL, 2=MANIFEST_LO, 3=MANIFEST_HI`), `[15:8]` `cfg_idx` (`0..255`) |
| `0x7C3` | `CSR_CHIM_CFG_DATA` | RW | W: streams 64-bit word to canonical `mosaic_chimera_nano_mcu_fe` & updates live Castagnoli CRC-32C. R: `{active_pack_hash[31:0], crc32c_live[31:0]}` |
| `0x7C4`, `0x7C5` | `CSR_CHIM_LINMEM_BASE`, `LIM` | RW | 64-bit guest linear-memory physical base & byte limit enforced inline by `I08` 66-bit guard |
| `0x7C6` | `CSR_CHIM_WDT_QUOTA` | RW | 32-bit `I16` Guest Cycle Watchdog countdown (decrements ONLY while `mode_key != 0`; triggers `mcause=26` at `1 -> 0`) |
| `0x7C7`, `0x7CA`, `0x7CB` | `STATUS`, `TRAP_INFO`, `CRC_LIVE` | RO | Compact telemetry, latched trap cause + `wdt/oob/guest_ret` sticky flags, live CRC-32C |
| `0x7C8`, `0x7C9` | `LOCAL_IDX`, `LOCAL_DATA` | RW | Supervisor peek/poke into active guest Banked-RF locals/registers |
| `0x7CC` | `CSR_CHIM_GUEST_CNT` | RO | **64-bit** retired guest macro-instruction counter |
| `0x7CD`, `0x7CE` | `PMU_UOC`, `PMU_SEC` | RO | Legacy 32b-packed UOC/Security counters (kept for backward compatibility) |
| `0x7CF..0x7D3` | `CF_TBL`, `GSUB_CFG`, `VSUB_CFG`, `VLOC_MASK`, `RET_SENT` | RW | Control-flow metadata, generic sub-op dispatch tables, v128 local mask, return sentinel (`0xFFFF_FFFE`) |
| `0x7D4` | `CSR_CHIM_VPU_PMU` | RO | **64-bit** VPU retired operation counter |
| `0x7D5`, `0x7D6` | `UOC_HITS64`, `UOC_MISS64` | RO | **64-bit** warm BSRAM-UOC + canonical UOC hit/miss counters (zero `2^32` wrap!) |
| `0x7D7`, `0x7D8` | `CSTACK_OPS64`, `OOB_TRAPS64` | RO | **64-bit** hardware C-Stack ops & `I08` bounds-trap counters |
| `0x7D9`, `0x7DA` | `BPU_PREDS64`, `BPU_MISPREDS64` | RO | **64-bit** `mcu_bpu` total branch predictions & mispredictions |
| `0x7DB..0x7DE` | `CODE_BASE`, `CF_BASE`, `FTBL_WR`, `ITBL_WR` | RW | Multi-function code base, CF side-table base, function table (`ftbl`), HW CFI indirect-call table (`itbl`) + `linmem_max` |
| `0x1005_0078`, `0x1005_0080` *(MMIO)* | `ICACHE_HITS`, `ICACHE_MISSES` | RO | **64-bit** `32 KiB` L1 I-Cache (`mcu_icache_32k`) hits & misses inside `SLV_L0` MMIO (`0x1005_0000`) |

### 4.4 CLINT, Watchdog & FreeRTOS Interrupt Preemption Contract

- **CLINT (`0x0200_0000`):** 64-bit monotonic `mtime` (`+0xBFF8`) increments every `clk_sys_pll` cycle (**`12.500000 MHz`**, `ODIV0=100`, exact `80.000 ns` period). Writing `mtimecmp` (`+0x4000`, delta `12,500` cycles = exact **`1.000 ms` / `1 kHz`** FreeRTOS tick) asserts `irq_mtip_i` when `mtime >= mtimecmp`. `msip` (`+0x0000`) drives software IPI (`IRQ_CAUSE_MSI = 0x8000_0000_0000_0003`).
- **Preemptible Guest Execution:** `chimera_launch_guest_asm` atomically enters guest mode via `mret` with `mstatus.MPIE = 1, MPP = M` (`0x1880`), enabling `MTI` (`1 kHz` FreeRTOS tick) and `MEI` (`GPIO` buttons) **mid-guest execution** (mid-Wasm, mid-Thumb-2, mid-GBA!).
- **Zero Host Register Clobber (`Bank 0` Isolation):** Because host M-mode / FreeRTOS owns Bank `0` of the 16-bank `u_id_rf` (`512×64b`) while guests execute strictly in Bank `1` (working/globals/4-slot Stack-RAT) and Banks `2..15` (14 call frames; Bank `2 [0..15]` = Thumb-2 `r0..r15`), any asynchronous IRQ or synchronous guest trap immediately switches `rf_bank_i <= 4'd0`, saves `chim_saved_mode_q <= chim_mode_key_q`, clears `chim_mode_key_q <= 8'd0` (0-cycle native bypass), and runs `freertos_risc_v_trap_handler` at full 6-stage `CORE_NPIPE` speed. On `mret` back to the preempted guest task, `chim_mode_key_q` and the guest's `rf_bank` restore transparently with **zero lost state** and deterministic sub-microsecond ISR jitter.
- **Dual-Layer Watchdog Protection:** Untrusted Chimera-Nano guests are bounded by the hardware `I16` Guest Cycle WDT (`CSR_CHIM_WDT_QUOTA = 0x7C6`, trapping in 1 cycle with `mcause = 26`). Unsandboxed Native C and software `wasm3` tasks are bounded by FreeRTOS `vApplicationTickHook()` supervisor watchdog (`250 ms` deadline) via `rtos_run_guarded_container_asm`.

---

## 5. 64-Bit Physical Address Map, `W25Q64` Flash Layout & Clocking

### 5.1 Complete 64-Bit SoC Physical Address Map

All active slaves reside in the lower 4 GiB (`adr[63:32] == 32'd0`, checked via a balanced 3-LUT-level zero-detection tree in `tang_wb_interconnect.sv`). Accesses to unmapped ranges return `wb_err = 1` in 1 cycle (`mcause = 5` load / `7` store access fault).

| Physical Address Range | Size | Slave ID | Target Module | Access / Attributes |
| :--- | :---: | :--- | :--- | :--- |
| `0x0200_0000 .. 0x0200_FFFF` | `64 KiB` | `SLV_CLINT` (`3`) | `u_soc` CLINT | RW; `+0x0000 msip`, `+0x4000 mtimecmp`, `+0xBFF8 mtime` |
| `0x1000_0000 .. 0x1000_00FF` | `256 B` | `SLV_CONSOLE` (`4`) | `tang_uart_console` + `tang_usb_cdc_soft` | RW; Unified 115200 8N1 UART (`U15`/`V14`) + USB 1.1 FS CDC-ACM (`H13`/`G13`) Tee |
| `0x1001_0000 .. 0x1001_00FF` | `256 B` | `SLV_LCD` (`5`) | `tang_st7735s_spi_dma` | RW; `ST7735S` `128×160` RGB565 SPI (`C22/B22/F18/G21/V18`) + Priority WB Master DMA (`col_off=2, row_off=1`) |
| `0x1002_0000 .. 0x1002_00FF` | `256 B` | `SLV_GPIO` (`6`) | `tang_gpio_btn_led` | RW; Debounced `AA13`/`AB13` buttons + edge IRQ + 2s dual-hold soft-reset + PMOD1 8-LED + `BOARD_ID="TC138KNA"` |
| `0x1003_0000 .. 0x1003_00FF` | `256 B` | `SLV_WS2812` (`7`) | `tang_ws2812_ctrl` | RW; Dual chained 800 kHz NZR WS2812 RGB LEDs (`J16`: LED0 container health, LED1 RTOS heartbeat) |
| `0x1004_0000 .. 0x1004_00FF` | `256 B` | `SLV_FLASH` (`8`) | `tang_spi_flash` (Port A) | RW; Mode-0 SPI Flash MMIO (`+0x00 TXRX`, `+0x08 CTRL`, `+0x10 STATUS`, JEDEC `0xEF4017`); auto-releases XIP `CS#` |
| `0x1005_0000 .. 0x1005_00FF` | `256 B` | `SLV_L0` (`9`) | `u_soc` Cache/DDR3 Control | RW; `+0x00..+0x20` `2 KiB` L0 Ctrl & 64b PMUs; `+0x40..+0x70` `64 KiB` L2 Ctrl (`L2_LAT_CYC`) & 64b Demand/Word/DDR3 PMUs; `+0x78/+0x80` `32 KiB` L1 `ICACHE_HITS`/`ICACHE_MISSES` |
| `0x2000_0000 .. 0x207F_FFFF` | **`8 MiB`** | `SLV_FLASH_XIP` (`10`) | `tang_spi_flash` (Port B) | **RO Hardware XIP Window** -> `W25Q64` (`0x00_0000..0x7F_FFFF`: `CHM5` @ `0x2058_0000`, `MRV4` FW @ `0x2060_0000`); writes return `wb_err=1`; cached by `32 KiB` L1 I-Cache! |
| `0x4000_0000 .. 0x7FFF_FFFF` | **`1 GiB`** | `SLV_DDR3` (`2`) | `u_tile_l0` → `u_l2_cache` → `u_ddr3_subsys` | RW Cacheable Main Memory (`2× SK hynix H5TQ4G63EFR-RDC`, 32b DQ `SSTL15`); Posted STB + L0 + L2 + 256b BL8 EMIF |
| `0x8000_0000 .. 0x8000_3FFF` | **`16 KiB`** | `SLV_BRAM` (`1`) | `tang_bram_bootrom` (`8` DPB) | RW On-Chip BootROM + Fast RAM: `0x8000_0000..0FFF` Stage-0 BootROM (`1,808 B`, `RESET_PC`), `0x8000_1000..3EFF` `.data` (`280 B`) / `.bss` (`6,400 B`) / FreeRTOS IRQ & boot stack (`__stack_top=0x8000_3EF0`), `0x8000_3F00` `STG0` handoff struct |

#### DDR3 `1 GiB` Runtime Partition Map (`0x4000_0000` Base, Zero Overlap)

| DDR3 Address Range | Size | Purpose |
| :--- | :---: | :--- |
| `0x4000_0000 .. 0x4001_FFFF` | `128 KiB` | Dual `ST7735S` RGB565 framebuffers (`FB0` @ `0x4000_0000`, `FB1` @ `0x4001_0000`, `40 KiB` each) |
| `0x4002_0000 .. 0x4003_DFFF` | `120 KiB` | Native RV64IMAC `.data`/`.bss` & CoreMark/Dhrystone working arrays |
| `0x4003_E000 .. 0x4003_FEFF` | `7.75 KiB` | RTOS telemetry struct (`0x4003_E000`) & scratchpad |
| `0x4003_FF00 .. 0x4003_FFFF` | `256 B` | **Pre-Arena Security Canary** (`0xA55AC33C_000000xx`) |
| `0x4004_0000 .. 0x4004_FFFF` | `64 KiB` | **Default `I08`-Guarded Guest Container Arena** (3D Wasm, CoreMark/Dhrystone, Thumb-2 @ `+0x1000`, Attack Suite) |
| `0x4005_0000 .. 0x4005_00FF` | `256 B` | **Post-Arena Security Canary** (`0x5AA53CC3_000000xx`) |
| `0x4005_0400 .. 0x4005_FFFF` | `63 KiB` | Staged single-function Wasm bytecode slots (`3D`, `OOB`, `WRAP`, `DOS`, `V128`, `CFI`, `DYN`, `FLASH`) |
| `0x4006_0000 .. 0x400B_FFFF` | `384 KiB` | Multi-function Wasm loader staging (`0x4006_0000` code, `0x4006_8000` UART upload buf, `0x4008_0000` `256 KiB` CF side-table) |
| `0x400C_0000 .. 0x400F_FFFF` | `256 KiB` | **4-Page Wasm GBA Emulator Arena** (`gba_emu.wasm`: Shadow stack, IWRAM, EWRAM, VRAM, `.gba` ROM, `128×142` RGB565 FB) |
| `0x4010_0000 .. 0x401F_FFFF` | `1 MiB` | Cache-stress sweep (`512 B .. 1 MiB`) & contiguous 1 MiB DDR3 walking-pattern memtest |
| `0x4020_0000 .. 0x4037_FFFF` | `1.5 MiB` | Unmodified upstream **FreeRTOS-Kernel `heap_4`** (`ucHeap[]`) |
| `0x4038_0000 .. 0x403F_FFFF` | `512 KiB` | Dedicated heap for unmodified upstream **`wasm3` (MIT)** interpreter |
| `0x4040_0000 .. 0x7FFF_FFFF` | `~1020 MiB` | Upper physical DDR3 verified by sparse 6-region span check up to `0x7FFF_FF00` |

### 5.2 Locked Non-Overlapping Winbond `W25Q64` (`8 MiB`) SPI Flash Partition Table

| Flash Offset | XIP Physical Address | Size / Actual Payload | Partition Contents | Integrity / Boot Rule |
| :---: | :---: | :---: | :--- | :--- |
| `0x00_0000 .. 0x57_FFFF` | `0x2000_0000 .. 0x2057_FFFF` | `5.5 MiB` (**`5,283,212 B`**, `0x509D8C`, `5.04 MiB`) | Compressed Gowin GW5AST-138B FPGA Bitstream (`.fs`) | **`472 KiB` clear margin** before `0x58_0000`; programmed at offset `0x000000` with `--verify`. |
| `0x58_0000 .. 0x5F_FFFF` | **`0x2058_0000 .. 0x205F_FFFF`** | `512 KiB` (**`1,490 B`**) | **Signed `CHM5` Wasm Payload** | Directly readable via Hardware XIP at `0x2058_0000` without touching `.fs` or `MRV4` sectors. |
| `0x60_0000 .. 0x7F_FFFF` | **`0x2060_0000 .. 0x207F_FFFF`** | **`2.0 MiB`** (**`262,032 B`**) | **Main `MRV4` XIP Firmware Image** (`firmware_flash.bin`) | 64-byte `MRV4` (`0x4D525634`) header at `0x2060_0000`, entry **`0x2060_0040`**, Castagnoli CRC-32C (`0xDE06E6D3`) checked by Stage-0 BootROM; copies `.data` (`472 B`) → `0x8000_1000`, zeroes `.bss` (`7,472 B`) → `0x8000_11E0`, writes `STG0` handoff at `0x8000_3F00`; UART rescue fallback on mismatch! |

### 5.3 Clocking, Timing Closure & Official Gowin EDA P&R Resource Ledger

The Gowin top wrapper (`tang_console_138k_v4_gowin_top.sv`) instantiates one hard `PLL` (`PLL_L[0]`) + `PLL_INIT` (`Fvco = 50 MHz × 25 = 1250 MHz`). Official Gowin EDA P&R (`results/evidence/gowin_v4_sta.tr`) closes **ALL 5/5 clocks at TRUE `0.000 ns` Setup TNS AND `0.000 ns` Hold TNS with `0` failing endpoints** (`110,955` EPs / `98,175` paths):

| Clock Domain | Source / Divider | Target Frequency | Period (`ns`) | Measured STA Fmax | Setup / Hold TNS | Primary Consumers |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| `sys_clk` | Board XTAL (`V22`) | `50.000 MHz` | `20.000` | **`214.909 MHz`** | **`0.000 / 0.000 ns`** | `PLL_INIT`, DDR3 EMIF ref clock |
| `clk_sys_pll` | `PLL CLKOUT0` (**`ODIV0=100`**) | **`12.500 MHz`** | `80.000` | **`13.055 MHz`** | **`0.000 / 0.000 ns`** | `mcu_core_top`, `u_icache`, `u_xip_cache`, `u_l2_cache`, AXI4 Hub, Peripherals |
| `clk_usb_48m` | `PLL CLKOUT1` (`ODIV1=26`) | `48.077 MHz` | `20.800` | **`49.396 MHz`** | **`0.000 / 0.000 ns`** | `tang_usb_cdc_soft` (`+0.16%` USB 1.1 FS spec) |
| `ddr_mem_clk` | `PLL CLKOUT2` (`ODIV2=4`) | `312.500 MHz` | `3.200` | **`2016.129 MHz`** | **`0.000 / 0.000 ns`** | `DDR3_Memory_Interface_Top` PHY (`DDR3-625`, `ENCLK2=ddr_pll_stop`) |
| `ddr_ui_clk` | EMIF `fclkdiv` (`1:4`) | `78.125 MHz` | `12.800` | **`92.910 MHz`** | **`0.000 / 0.000 ns`** | DDR3 EMIF User Interface + 2-FF Toggle CDC Slave |

#### Official Gowin EDA GW5AST-LV138PG484AC1/I0 Per-Submodule Resource Breakdown (`results/evidence/gowin_v4_{pnr.rpt.txt,syn_rsc.xml}`)

| Subsystem / Module | LUT4 (`T_Lut`) | ALU (`T_Alu`) | Regs (`T_Reg`) | BSRAM (Syn XML) | DSP (`298` max) | Architectural Notes |
| :--- | ---: | ---: | ---: | :---: | :---: | :--- |
| **`u_cpu` (`mcu_core_top` Subtotal)** | **`72,340`** | **`8,283`** | **`19,006`** | **`109`** | **`20`** | **2-Wide Native+Guest Dual-Issue + Shared `u_bpu` + Zero-OH L0 + IEEE-754 VPU + Paired `Chimera-DµC` (`R01==0`)** |
| &nbsp;&nbsp;├ `u_if_stage` (incl. `mcu_icache_32k`) | `3,821` | `290` | `1,858` | `17` | `0` | `32 KiB` L1 I-Cache (`16` SDPB + `1` Tag) + dual fetch aligner |
| &nbsp;&nbsp;├ `u_bpu` (`2W 512-BTB + TAGE-Lite + 64-iBTB + 8-RAS`) | `1,936` | `226` | `908` | `9` | `0` | **Shared Native+Guest BPU (`+0` BSRAMs)**: `90.4%–98.2%` live silicon Guest accuracy! |
| &nbsp;&nbsp;├ `u_id_rf` (16-Bank `512×64b` 4R2W RF) | `8,322` | `338` | `973` | `16` | `0` | Dual-issue decode + 4R2W 16-bank RF unlocked for both Native & Guest (`+0` BSRAMs) |
| &nbsp;&nbsp;├ `u_ex_stage` (`2× mosaic_alu` + `u_muldiv`) | `9,381` | `1,093` | `1,789` | `0` | **`16`** | Pipe-0 + Pipe-1 canonical `mosaic_alu` (`RV64B+Zicond`) + `mosaic_branch_cmp` + `F1`/`F2` fusion + 2c MUL |
| &nbsp;&nbsp;├ `u_lsu_1p5` (incl. Core-Internal `2K` L0) | `12,251` | `1,785` | `4,382` | `32` | `0` | Zero-miss-overhead EX→MEM `mosaic_tile_l0` (`1.12`/`12.12`/`17.14`) + Guest `is_linmem` L0 probe + STB + `I08` |
| &nbsp;&nbsp;├ `u_csr_pmu_trap` (`0x7C0..0x7DE`, 64b PMUs) | `2,555` | `283` | `1,254` | `0` | `0` | M-Mode/FP(`frm`/`fflags`)/RVV/Chimera CSRs, `I16` WDT, `MEI>MSI>MTI` IRQ |
| &nbsp;&nbsp;├ `u_chimera_fe` (`mosaic_chimera_nano` + Paired `DµC` + Seq) | `16,484` | `2,662` | `4,294` | `31` | `0` | Pure `R01==0` 2-wide paired FE + 2W `2048`-ent `Chimera-DµC` (`20` SDPX9B, `98.4–99.6%` hit!) |
| &nbsp;&nbsp;└ `u_vpu_128` (`VLEN=128`, Int + **FP32/16/BF16**) | `12,199` | `1,352` | `2,177` | `4` | **`4`** | Shared Int/SIMD + IEEE-754 `FP32/FP16/BF16` (`4` Shared DSPs, `vputest 6/6 PASS`) |
| **`u_axi_hub`** (`SoC_IPs` `3M × 4S` AXI4 Smart Hub) | `2,908` | `411` | `1,936` | `0` | `0` | Split `AR/R` & `AW/W/B` crossbar + registered slices (`0` errs) |
| **`u_bram`** (`16 KiB` Stage-0 BootROM + Fast RAM) | `9` | `0` | `1` | **`8`** (`DPB`) | `0` | Stage-0 BootROM + `.data`/`472 B` + `.bss`/`7,472 B` + IRQ stack |
| **`u_xip_cache`** (`32 KiB` XIP$ + Next-Line Prefetch) | `1,169` | `105` | `588` | `19` | `0` | Serves I-Side + D-Side `.rodata` (`98.9%` hit, `81%+` prefetch hit!) |
| **`u_l2_cache`** (`64 KiB` WB L2 + CWF, `L2_LAT=5`) | `2,182` | `140` | `891` | `34` | `0` | `256b` wide L0 fill + Critical-Word-First DDR3 miss delivery |
| **`u_ddr3_subsys`** (Real `1 GiB` EMIF v5.9 + CDC) | `3,065` | `190` | `6,826` | `16` | `0` | `2× SK hynix H5TQ4G63EFR-RDC` + 2-FF toggle CDC (`12.500 <-> 78.125 MHz`) |
| **Peripherals (`rtl/soc/`)** | `5,282` | `293` | `2,920` | `9` | `0` | `u_usb_cdc`, `u_console`, `u_st7735s`, `u_spi_flash`, `u_gpio`, `u_ws2812` |
| **Final Post-P&R SoC Total (`GW5AST-LV138`)** | **`88,236`** | **`9,873`** | **`32,504`** | **`242 / 340` PnR** | **`20 / 298`** | **Logic `98,109` (`71%`) · Regs `24%` · Latches `0` (`0%`) · CLS `87%` · BSRAM `72%` · DSP `7%` · `0` Unrouted** |
