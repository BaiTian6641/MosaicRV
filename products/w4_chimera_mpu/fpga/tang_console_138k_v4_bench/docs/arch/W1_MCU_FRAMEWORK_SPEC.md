# W1.5-Chimera-MCU Baseline & Tang Console 138K v4.6 Modular Framework Specification

**Document ID:** `MOSAIC-W1-MCU-ARCH-001`
**Applies To:** `W1.5-Chimera-MCU` (`MR-MCU-1`, Product ID `0x57314D43`) Mid-Performance IoT MCU Baseline & Tang Console 138K (`GW5AST-LV138PG484AC1/I0`) v4.6 High-Issue Chimera-Nano + Zero-Inversion L2 FPGA Framework (`v46-stage1`)
**Companion Specs:** [CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md](./CHIMERA_SHARED_BACKEND_MICROCODE_SPEC.md) · [MEMORY_XIP_CACHE_SPEC.md](./MEMORY_XIP_CACHE_SPEC.md)
**Key Diagrams:** [01_w1_mcu_soc_architecture.svg](./diagrams/01_w1_mcu_soc_architecture.svg) · [02_w1_mcu_core_shared_backend_pipeline.svg](./diagrams/02_w1_mcu_core_shared_backend_pipeline.svg)

---

## 1. Product Lineage & Architectural Positioning

The MosaicRV MCU processor family spans from an ultra-compact single-core microcontroller (`W1-Chimera-MCU`) to a dynamically morphic dual-slice safety/performance pod (`W2 Pod`) and an out-of-order vector MCU (`W2-MCU`). The **Tang Console 138K v4.6 Modular Framework** is the live-silicon FPGA engineering platform for **W1.5-Chimera-MCU**, strictly **in-order** (**ZERO OoO**: no ROB, no IQ, no PRF!) and deliberately structured so that the RTL hierarchy, unified shared execution backend, unmodified canonical `rtl/core/` IPs (`2× mosaic_alu`, `mosaic_branch_cmp`, `mosaic_decoder`, `mosaic_tile_l0` with `ENABLE_DTCM_MODE=1`, `mosaic_chimera_nano_mcu_fe`, `2× mosaic_icg`, `mosaic_muldiv`, `mosaic_amo_alu`, `mosaic_branch_target`), CSR/PMU ABI, and FreeRTOS container contract translate 1:1 into 55 nm (`ICsprout55`) and 130 nm (`IHP SG13G2` / `SG13CMOS5L`) tapeout vehicles.

### 1.1 MosaicRV MCU-to-Pod Scaling Matrix

Baseline W1/W2 ASIC stdcell areas below reflect canonical `master @ c323adc2` (`results/reports/w25_5_mcu_nano_vpu_ppa.md`); Tang Console 138K v4.6 figures reflect locked Gowin EDA GW5AST-LV138 P&R and the parallel Stage 2B 55 nm `ICsprout55` hard-SRAM OpenROAD/OpenSTA track on frozen Stage-1 v4.6 RTL (`411e6811`).

| Attribute | **Tang Console 138K v4.6 (FPGA Prototype)** | **W1-Chimera-MCU (`MR-MCU-1`, `VPU=0`)** | **W1-Chimera-MCU (`MR-MCU-1`, `VPU=1`)** | **W2-MCU (`MR-MCU-2`)** | **W2 Pod (`MR-W2-POD`, `2×W1↔W2`)** |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **SKU / Product ID** | `NAN4` (`MARCHID=4`, `MVENDORID="MSRV"`) | `SKU_W1_CHIMERA_MCU` (`0x57314D43`) | `SKU_W1_CHIMERA_MCU` (`0x57314D43`) | `SKU_W2_CHIMERA_MCU` (`0x57324D43`) | `SKU_W2_POD_2XW1_MCU` (`0x57325044`) |
| **Canonical Top RTL** | `rtl/soc/tang_console_138k_v4_gowin_top.sv` → `mcu_core_top` | `products/w4_chimera_mpu/rtl/w1_chimera_mcu_top.sv` | `products/w4_chimera_mpu/rtl/w1_chimera_mcu_top.sv` | `products/w4_chimera_mpu/rtl/w2_chimera_mcu_top.sv` | `products/w4_chimera_mpu/rtl/w2_pod_top.sv` |
| **Core Topology** | Strictly In-Order 2-Wide Dual-Issue, 6-Stage Overlapped + 32-bit FP Scoreboard + Shared `mcu_bpu` (**0 OoO**) | 1-Wide, 5-Stage In-Order (M-mode, Bare) | 1-Wide, 5-Stage In-Order + Internal VPU | 2-Wide OoO (`mosaic_core` `p2`, ROB=64, PRF=96) | 2×W1 Split ↔ 2W Fused ↔ `D=2` DCLS Lockstep |
| **Base ISA Profile** | `RV64IMACBF + Zfh + Zfbfmin + Zicond + Zabha/Zacas` + Disagg `VLEN=128` VPU/FPU (`VEC_FP64_MODE=0`, **`MISA=0x8000_0000_0000_1127`**) | `RV64IMCB + Zicsr/Zifencei/Zicntr` | `RV64IMCB + Zicsr` + Lean `VLEN=128` (`FP64=0`) | `RV64IMACBV + Zicsr/Zicond` (Mandatory `VLEN>=128`) | Lean `RV64IMCB + Zaamo/Zalrsc + Zicond` + Shared `VLEN=128` |
| **Privilege / MMU** | M-mode Only, Bare (0 MMU bloat) | M-mode Only, Bare (0 MMU bloat) | M-mode Only, Bare (0 MMU bloat) | M / S / U (Canonical `mosaic_core`) | M / U, Bare + 16-entry PMP (0 MMU bloat) |
| **Chimera-Nano FE** | Unmodified `mosaic_chimera_nano_mcu_fe` + **4-Ent Sliding `gbuf_q` (`3-Op/2-µop` peak)** + 2W Paired `Chimera-DµC` (`1024`-ent FPGA / `2048`-ent ASIC default) + Full 16-Bank Pipe-1 + Thumb-2 8-RAS + Non-Draining Cold Fill | Always-included `mosaic_chimera_nano_mcu_fe` (`EMIT_W=1, UOC=0`) | Always-included `mosaic_chimera_nano_mcu_fe` (`EMIT_W=1, UOC=0`) | Always-included `mosaic_chimera_nano_mcu_fe` (`EMIT_W=2, UOC=32`) | `2×` `mosaic_chimera_nano_mcu_fe` (`EMIT_W=1`, 1+1 Fused) |
| **Vector / Scalar FP (`VLEN=128`)** | **Disagg Dual-Lane VPU/FPU** (`8` DSPs: `4` Int + `2×2` FP lanes, `2×FP32 FMA/c`, SRT-4 DivSqrt, `32×64b` NaN-Box FPR `12` BSRAMs) | Omitted (`VPU_EN=0`) | `mosaic_vpu_pipe128` (`VEC_FP64_MODE=0` TRAP) | Mandatory `mosaic_vpu_pipe128` (`$error` if disabled) | `1×` Shared `mosaic_pod_shared_vpu` (`2×` isolated VRFs, `-50%` pipe) |
| **Local Memory / Cache** | `16 KiB` Stage-0 BRAM + `32 KiB` XIP$ & Prefetch + `32 KiB` L1 I$ + **Core-Internal Hybrid `2+2 KiB` L0/DTCM (`32` BS)** + **`64 KiB` `2048×32B` Zero-Inv WB L2 (WBB+PF)** + `1 GiB` DDR3 | `4 KiB` 1RW D-TCM (`512×64`) + `64b` I/D Bus | `4 KiB` 1RW D-TCM (`512×64`) + `64b` I/D Bus | `16–32 KiB` L1I/D + `4–8 KiB` Tile-L0 | `2×(8K L1I/D + 4K L0)` ↔ Fused `16K/16K + 8K` `pa[6]` L0 |
| **55 nm `ICsprout55` / FPGA** | FPGA: **`10.000 MHz` `ODIV0=125`, `5/5` `0.000 ns` TNS**, `101,006` Logic (`74%`), `260` BSRAM · 55 nm Stage 2B: `54` hard `ics55_ecos_sram_*` macros (`0` blackboxes) | **`81.17 kGE`** (`4,927` FFs, `0.1789 mm²` bare) | **`253.59 kGE`** (`15,491` FFs, `0.4272 mm²` bare) | `mosaic_core p2` + **`50.83 kGE`** Nano (`UOC=32`) | **`534.94 kGE`** (`36,750` FFs, `0.8403 mm²` w/ `L0=8L`) |
| **Chimera-Nano Share** | **`17,231` LUT / `2,412` ALU / `4,506` FF / `22` Syn BSRAM** (`1024`-ent FPGA DµC + 4-ent sliding `gbuf_q`, `R01 == 0`) | **`19.09 kGE`** (`23.5%` of scalar MCU) | **`19.09 kGE`** (`7.5%` of vector MCU) | **`50.83 kGE`** (`-88.6%` vs legacy `P2`) | `2× 19.09 kGE` (`7.1%` of W2 Pod) |

> **Clock-Gating Parity Note (`.ICG_EN`):** Canonical `mcu_core_top` instantiates two `mosaic_icg` cells (`u_icg_warm_root` gating `u_chimera_fe` in Native mode and `u_icg_vpu_fp` gating `u_vpu_128` when `mstatus.FS == Off && mstatus.VS == Off`). On **55 nm `ICsprout55` ASIC (`SYNTH_ICSPROUT55`)**, these map directly to `2× CKGTX2_9TSVT` hard ICG cells. On the **GW5A FPGA top wrapper (`tang_console_138k_v4_gowin_top.sv`)**, `.ICG_EN(0)` is set intentionally so the FPGA avoids fabric-gated clock-tree skew while still exposing live `WARM_CLKEN`, `VPU_FP_CLKEN`, and `SRAM_SLEEP` telemetry in `CSR_MCU_PWR_STAT` (`0x7DF`).

---

## 2. Three-Layer Modular RTL Hierarchy

The Tang Console 138K v4.6 framework strictly enforces a **3-layer processor architecture** under `rtl/` (driven by one authoritative source manifest `rtl/rtl_sources.f`), separating reusable MCU processor IP (`rtl/mcu_core/`), off-core physical memory (`rtl/mem/`), and board-level SoC interconnect & peripherals (`rtl/soc/`). Crucially, **`mosaic_tile_l0` (`Hybrid 2+2 KiB L0/DTCM`, `32` BSRAMs) lives STRICTLY INSIDE Layer 1 `u_cpu (mcu_core_top) → u_lsu_1p5`** — NEVER in Layer 2! All RTL satisfies **`R01 == 0`**, **`0` `$dlatch`/`$div`/`$mod`**, **`Verilator -Wall` clean (`0` warnings)**, and clean **GowinSynthesis** inference.

```text
products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/rtl/
├── rtl_sources.f                        # Single authoritative compilation manifest (Verilator/Gowin/Yosys)
├── mcu_core/                            # Layer 1: Reusable W1.5-MCU Core IP (112 Syn BSRAMs on GW5A)
│   ├── mcu_core_pkg.sv                  # MISA=0x8000_0000_0000_1127, CSRs 0x7C0..0x7E1, exception IDs, pipeline structs
│   ├── mcu_core_top.sv                  # Structural core top (BSRAM_UOC_ENTRIES=2048 default; 1024 on FPGA wrapper)
│   ├── mcu_if_stage.sv                  # IF1/IF2 Fetch + 16B NPIPE/IBUF Aligner + RVC 16/32b Expander
│   ├── mcu_icache_32k.sv                # 32 KiB Direct-Mapped L1 I-Cache (1024×32B, 17 BSRAMs, 1-cyc FENCE.I)
│   ├── mcu_bpu.sv                       # 2W 512-BTB (56b) + 3-Table TAGE-Lite + 64×42b iBTB + Shared 8-RAS (9 BSRAMs)
│   ├── mcu_id_rf_stage.sv               # Dual mosaic_decoder + Full 16-Bank 512×64b 4R2W RF (16 SDPX9B) + 0c Load-Use Bypass
│   ├── mcu_ex_stage.sv                  # 2× Canonical mosaic_alu (Pipe0+Pipe1, 1-µop Shift-Carry NZCV) + mosaic_branch_cmp + MulDiv
│   ├── mcu_muldiv_dsp.sv                # 16× MULTALU27X18 2-cyc In-Pipe 64×64 MUL + canonical mosaic_muldiv DIV
│   ├── mcu_lsu_1p5.sv                   # 1.5-LSU + CORE-INTERNAL Hybrid 2+2 KiB mosaic_tile_l0 (32 BSRAM) + STB + Inline I08
│   ├── mcu_amo_alu.sv                   # Single-carry-chain RV64A + Zabha (.B/.H) + Zacas (AMOCAS) Atomic ALU
│   ├── mcu_fp_lane.sv                   # IEEE-754 FP32/FP16/BF16 Single-Rounding FMA/ALU/CVT Lane (2× MULTALU27X18 DSPs each)
│   ├── mcu_fp_divsqrt.sv                # Shared Non-Blocking Iterative SRT-4 IEEE-754 FDIV/FSQRT Unit (Scalar + Vector)
│   ├── mcu_fpr_rf.sv                    # Independent 32×64b 6R3W NaN-Boxed Architectural Scalar FPR (`f0..f31`, 12 SDPB BSRAMs)
│   ├── mcu_vpu_128.sv                   # Disaggregated Dual-Lane VPU/FPU (4 Int + 2×2 FP = 8 DSPs, 4 BSRAM VRF, u_icg_vpu_fp)
│   ├── mcu_csr_pmu_trap.sv              # M-Mode/FP/RVV/Chimera/Power CSRs (0x7C0..0x7E1), 64b PMUs, I16 WDT, MEI>MSI>MTI IRQ
│   ├── mcu_chimera_fe.sv                # Pure R01=0 High-Issue Chimera-FE: 4-ent sliding gbuf_q (3-Op/2-µop), 2-deep spec, non-drain fill
│   ├── mcu_chimera_ucode_seq.sv         # 2-Wide Microcode Sequencer (2W CALL_SETUP, 1-µop shift-C, 2-µop reg-shift, arbitrary W1g)
│   └── mcu_bsram_uoc.sv                 # Bijective 2W Paired DµC (1024-ent 10 BS FPGA / 2048-ent 20 BS ASIC, 10b/11b gen, cached br)
├── mem/                                 # Layer 2: Off-Core BootROM, XIP Cache, Zero-Inversion L2 & DDR3 (77 Syn BSRAMs)
│   ├── tang_bram_bootrom.sv             # 16 KiB True Dual-Port Stage-0 BootROM + RAM (8 DPB BSRAMs; Port-A IF, Port-B AXI4)
│   ├── tang_xip_cache_prefetch.sv       # 32 KiB 2-Way Hardware XIP Cache + Autonomous Next-Line Stream Prefetcher (19 BSRAMs)
│   ├── w4_tile_l0_data_gw5a.sv          # GW5A SDPX9B 1RW SRAM Mapping Adapter instantiated INSIDE u_cpu -> u_lsu_1p5 -> L0
│   ├── tang_l2_cache_64k.sv             # 64 KiB Zero-Inversion WB L2 (2048×32B, 34 BSRAMs, 1-ent Victim WBB + Stride Prefetch)
│   └── tang_ddr3_subsys.sv              # Real 1 GiB Physical DDR3 EMIF v5.9 (2× H5TQ4G63EFR-RDC, 16 BSRAMs) + 2-FF Toggle CDC
└── soc/                                 # Layer 3: Split-Channel 3×4 AXI4 Smart Hub, MMIO/WB Peripherals & Clocking (2 Syn BSRAMs)
    ├── tang_axi4_smart_hub.sv           # Split-Channel 3-Master × 4-Slave AXI4 Smart Hub (AR/R || AW/W/B) + 256b L2->L0 fast-path
    ├── tang_spi_flash.sv                # Dual-Port Mode-0 W25Q64 Master: MMIO (0x1004_0000) + 8 MiB HW XIP (5.00 MHz)
    ├── tang_uart_console.sv             # Unified Console Tee: 115200 8N1 UART (U15/V14) + USB CDC-ACM (1 BSRAM)
    ├── tang_usb_cdc_soft.sv             # Pure-Verilog 12 Mbps Full-Speed USB 1.1 CDC-ACM Device (48.077 MHz, 1 BSRAM)
    ├── tang_st7735s_spi_dma.sv          # ST7735S 128×160 RGB565 SPI Master + Priority AXI4 Master M2 DMA (bypasses Core L0!)
    ├── tang_gpio_btn_led.sv             # Debounced Buttons (AA13/AB13), Edge IRQ, 2s Dual-Hold Soft-Reset, PMOD1 8-LED
    ├── tang_ws2812_ctrl.sv              # Hardware 800 kHz NZR Dual WS2812 RGB Controller (J16, 0x1003_0000)
    ├── tang_console_138k_soc_top.sv     # Structural SoC Top (3×4 AXI4 Hub, MMIO/WB Sub-Bridge, CLINT, 0x1005 PMUs)
    └── tang_console_138k_v4_gowin_top.sv# GW5AST-138B Hard PLL_L[0] + PLL_INIT Wrapper (ODIV0=125 -> 10.000 MHz, UOC=1024, ICG_EN=0)
```

### 2.1 Layer 1 Module Specification (`rtl/mcu_core/`)

| Module | Instance | Key Parameters | Storage / Hard Macros | Core Responsibility & Interface Contract |
| :--- | :--- | :--- | :--- | :--- |
| `mcu_core_pkg` | `package` | **`MISA_VAL=64'h8000_0000_0000_1127`** | 0 | Honest `RV64IMACBF` MISA, CSRs `0x7C0..0x7E1`, exception causes (`20..27`), `core_top_st_e`, `bpu_pred_t`, `id_to_ex_t`, `ex_to_mem_t`, `amo_dec_t`, `rvv_dec_t`, `fp_lane_req_t`, microcode sidebands. |
| `mcu_if_stage` | `u_if_stage` | `RESET_PC=0x8000_0000` | `16 B` NPIPE + `16 B` IBUF FFs | Fetches 64b words from Port-A Stage-0 BRAM (`0x8000_0000..0x8000_3FFF`) or `u_icache` (`0x2000_0000` XIP & `0x4000_0000` DDR3); aligns 16b RVC / 32b RV64 instructions; manages 4-beat `32 B` AXI4 I-Cache refills and 2-beat guest `IBUF` window refills. |
| `mcu_icache_32k` | `u_icache` | `1024 lines × 32 B` | `16` SDPB data + `1` SDPX9B tag (`17` BSRAMs) + `1024` valid FFs | Direct-mapped 1-cycle hit L1 I-Cache (`80 MB/s` @ `10.000 MHz`, `99.7%` live hit); `FENCE.I` 1-cycle synchronous flash invalidation; 64-bit `pmu_hits_o` / `pmu_misses_o`. |
| `mcu_bpu` | `u_bpu` | `2W 512-BTB, TAGE-Lite, 64-iBTB, 8-RAS` | `9` BSRAMs (`+0` for Guest!) | **Shared Native + Guest BPU**: 1-cycle lookup with domain-isolated `guest_mode` + epoch tag; `2W 512`-entry **`56b` BTB**; 3-table TAGE-Lite (`T0/T1/T2`, 16b Spec/Arch GHRs); `64×42b` `iBTB`; **8-entry Shadow RAS shared with Thumb-2 `BL`/`BX lr`/`POP {pc}` (`1c` guest return!)**; 1024-cyc POR scrubber; 64-bit `BPU_PREDS` / `BPU_MISPREDS`. |
| `mcu_id_rf_stage` | `u_id_rf` | `BANKS=16 (512×64b), 4R2W` | **`16` SDPX9B BSRAMs** (Full 16-Bank P1!) | Dual-issue canonical `mosaic_decoder`, RV64A/Zabha/Zacas + RV64F/Zfh/Zfbfmin + RVV 1.0 decode, **Full-16-Bank Pipe-1 Unlock (`p{0,1}_w1_r{1,2}_mem[0:511]`, `+0` extra BSRAMs!)**, bank-aware 9-bit RAW/WAW hazard checks, **0-cycle Load-Use EX bypass** (including guest `wr_nzcv`/`cmp_to_rd` ALU ops!), and 4-tap forwarding (`MEM → WB → RF_WB → BSRAM`). |
| `mcu_fpr_rf` | `u_fpr_rf` | `32×64b` 6R3W NaN-Boxed | **`12` SDPB BSRAMs** (`u_id_rf + u_fpr_rf = 28` BSRAMs) | Independent architectural scalar FP register file (`f0..f31`, canonical NaN-boxing for FP32/FP16/BF16) with 32-bit in-order FP scoreboard (`0` OoO!) supporting 2× FP32 FMA/cyc dual-lane dispatch and Int/LSU + FP mixed dual-issue. |
| `mcu_ex_stage` | `u_ex_stage` | `PIPE_MUL_EN=1`, `ENABLE_FLAG_TAPS=1` | `16` `MULTALU27X18` DSPs (via `u_muldiv`) | **2× unmodified canonical `mosaic_alu`** (Pipe-0 + Pipe-1, full `RV64B` `Zba/Zbb/Zbs` + `Zicond` + `ENABLE_FLAG_TAPS` 32-bit `NZCV` + **v4.6 1-µop immediate-shift carry-out** inside `eval_fast_nzcv32` freeing Pipe-1!), canonical `mosaic_branch_cmp`, dedicated AGU + split detector, and in-pipeline `u_muldiv`. |
| `mcu_muldiv_dsp` | `u_muldiv` | `PIPE_MUL_EN=1` | `16× MULTALU27X18` DSPs | 2-cycle in-pipeline `64×64 → 128b` signed/unsigned multiplier (`4×17b` limb decomposition) + unmodified canonical `mosaic_muldiv #(.PIPE_MUL_EN(0))` iterative divider (`0 $div/$mod`, zero pipeline flush). |
| `mcu_lsu_1p5` | `u_lsu_1p5` | `STB_ENTRIES=4`, `SETS=16, WAYS=4, DTCM_WAYS=2` | **`32` SDPX9B L0 BSRAMs** + `4×133b` STB FFs | Unified `1.5-LSU` embedding unmodified canonical **Hybrid `2+2 KiB` `mosaic_tile_l0` (`ENABLE_DTCM_MODE=1`) directly inside EX→MEM** (`1.25 cyc/op` 2-way L0 hit + `0`-miss deterministic `2 KiB` Hard-RT DTCM @ `0x4003_F000..0x4003_F7FF`), 4-entry Coalescing Posted STB with `0`-stall byte-exact store-to-load forwarding, 2-beat unaligned split engine, RV64A+Zabha+Zacas via `mcu_amo_alu`, LR/SC, mask-exact VMEM, and inline `I08` 66-bit guest bounds guard. |
| `mcu_amo_alu` | `u_amo_alu` | `B/H/W/D` | 0 | Single-carry-chain atomic RMW ALU supporting RV64A, Zabha (`.B`/`.H`), and Zacas (`AMOCAS.{B,H,W,D}`). |
| `mcu_vpu_128` + `mcu_fp_lane` + `mcu_fp_divsqrt` | `u_vpu_128` | `VLEN=128, ELEN=64, VEC_FP64_MODE=0` | **`8× MULTALU27X18` DSPs (`4` Int + `2×2` FP lanes)** + `4` SDPX9B VRF (`32×128b`) | **Disaggregated Dual-Lane VPU/FPU**: `2× mcu_fp_lane` (`2` DSPs/FP lane) + `4` Int/SIMD DSPs + shared non-blocking iterative SRT-4 `mcu_fp_divsqrt`. Serves native scalar `RV64F+Zfh+Zfbfmin` (`2× FP32 FMA/cyc`, `3.52×` dual gain), native RVV 1.0 (`32.5×` 64-tap FP32 FIR), guest Wasm `v128`, AND guest W3C Wasm `f32.*` (`5,017` cyc warm, `vputest 10/10 PASS`). `FP64` traps cleanly (`mcause=2`). |
| `mcu_csr_pmu_trap` | `u_csr_pmu_trap` | `RESET_PC=0x8000_0000` | CSR & 64b PMU FFs | M-Mode, FP (`mstatus.FS/VS/SD`, `fflags/frm/fcsr`), RVV, Chimera & Power CSRs (**`0x7C0..0x7E1`**); 64-bit PMUs; `I16` Guest Cycle WDT; `MEI > MSI > MTI` priority IRQ controller. |
| `mcu_chimera_fe` + `mcu_chimera_ucode_seq` + `mcu_bsram_uoc` | `u_chimera_fe` | `BSRAM_UOC_ENTRIES=1024` (FPGA) / `2048` (ASIC), `R01=0` | **`22` Syn BSRAMs** on FPGA (`4` Nano + `10` DµC + `8` tables) | **v4.6 High-Issue Pure Translation Frontend**: wraps unmodified `mosaic_chimera_nano_mcu_fe` + **4-entry sliding `gbuf_q[0..3]`** (**peak `3` Guest Ops / `2` µops/cyc**), 0c marker elision, cached `br`/`else` targets, 2-wide `FE_STREAM_CALL_SETUP`, arbitrary `W1g` consts, Thumb-2 8-RAS + 1-µop shift carry + 2-µop streamed reg-shifts, 2-deep guest spec checkpoints, non-draining cold UOC fill, and **8-Slot Stack-RAT (`x16..x23`, `TOS>8` spill)** (`0` guest ALUs!). |

---

## 3. Six-Stage Overlapped Pipeline & Unified Execution Backend

### 3.1 Pipeline Stages & Mode Convergence

The core maintains a strictly in-order **6-stage overlapped dual-issue pipeline (`CORE_NPIPE`)** for fast-path native `RV64IMACBF+Zfh+Zfbfmin+Zicond` execution directly out of Stage-0 BootROM (`0x8000_0000`), Hardware SPI Flash XIP (`0x2000_0000`), and DDR3 (`0x4000_0000`), while Chimera-Nano guest containers (`mode_key != 0`) stream up to **2 native RV64IMACBFV µops/cycle (3 guest ops/cycle peak)** directly down the **exact same `u_id_rf` → `u_ex_stage` → `u_lsu_1p5` → `u_vpu_128` backend** (ZERO duplicate execution pipes, ZERO OoO structures!).

| Stage | Module(s) | Key Operations | Latency / Bypass |
| :---: | :--- | :--- | :--- |
| **1. IF1** | `mcu_if_stage`, `mcu_bpu` | Issue 64-bit word address to Port-A Stage-0 BRAM (`0x8000_0000..0x8000_3FFF`) OR `32 KiB` L1 I-Cache (`0x2000_0000` XIP / `0x4000_0000` DDR3); concurrently launch 1-cycle synchronous `mcu_bpu` lookup. | 1 cyc SRAM launch; **0-bubble IF1 BPU taken redirect** |
| **2. IF2 / Align / Chimera-FE** | `mcu_if_stage`, `mcu_icache_32k`, `mcu_chimera_fe` | Compare L1 I-Cache tag (`99.7%` live hit); align 16b RVC / 32b RV64 across 16B buffer (`nib_lo_q`/`nib_hi_q`). On I$ miss, issue 4-beat `32 B` AXI4 AR/R refill via `u_axi_hub`. **In Guest Mode (`mode_key != 0`):** 4-entry sliding `gbuf_q[0..3]` inspects `[Op0, Op1, Op2]` every cycle, emitting up to `2` native µops/cyc (`P0+P1`) with `0`-cycle native bypass when `mode_key == 0`. | **1-cyc L1 I$ hit (`80 MB/s`)**; 0-cyc native bypass; peak 3 guest ops / 2 µops/cyc |
| **3. ID / Banked-RF & FPR** | `mcu_id_rf_stage`, `mcu_fpr_rf` | Dual-issue canonical `mosaic_decoder` (native) or pre-decoded 2-wide guest µops (`P0+P1`); read 16-Bank `512×64b` 4R2W `u_id_rf` (`16× SDPX9B`, full 16-bank Pipe-1 write unlocked!) and `32×64b` 6R3W NaN-boxed `u_fpr_rf` (`12× SDPB`); 32-bit in-order FP scoreboard; **0-cycle Load-Use EX bypass** (`id_guest_alu_byp_ok_c` relaxed for guest `wr_nzcv`/`cmp_to_rd`). | 1 cyc sync RF read; **0-cyc Load-Use EX bypass** |
| **4. EX / Shared-ALU & MulDiv** | `mcu_ex_stage`, `mcu_muldiv_dsp` | 4-level forwarding (`MEM → WB → RF_WB → BSRAM`) + `mem_ld_fin_i` EX bypass; execute on **2× unmodified canonical `mosaic_alu`** (Pipe-0 + Pipe-1, `RV64B` + `Zicond` + `ENABLE_FLAG_TAPS` 32b `NZCV` + **1-µop imm-shift carry**) + canonical `mosaic_branch_cmp`; compute `AGU = rs1 + imm` + inline `I08` guest `linmem_base` fold (1-µop `i32.load`/`LDR`!) + split check; resolve branches & emit authoritative `bpu_upd_o`; dispatch 2-cyc in-pipeline `16-DSP` MUL or iterative DIV. | 1 cyc ALU/AGU/Branch; 2 cyc 64×64 MUL; 2-cyc mispred flush |
| **5. MEM / 1.5-LSU & VPU/FPU** | `mcu_lsu_1p5`, `mcu_amo_alu`, `mcu_vpu_128` | Core-Internal Hybrid **`2+2 KiB` `mosaic_tile_l0` (`32` BSRAMs)** serves `1.25 cyc/op` L0 hits and `0`-miss deterministic `2 KiB` Hard-RT DTCM (`0x4003_F000..0x4003_F7FF`); 4-entry Coalescing Posted STB absorbs aligned stores in 1 cycle with **`0`-stall byte-exact STB→LD forwarding**; guest accesses pass inline through `I08` 66-bit wrap-safe bounds guard before bus commit; Disaggregated Dual-Lane `u_vpu_128` executes scalar `RV64F+Zfh+Zfbfmin` (`2× FP32 FMA/cyc`), RVV 1.0, Wasm `v128`, and Wasm `f32.*`. | **1.25c L0 hit / 0-miss DTCM**; **0-stall STB→LD fwd**; 12.12c L2 hit; 14.22c 0-Inv DDR3 |
| **6. WB** | `mcu_lsu_1p5`, `mcu_id_rf_stage` | Pure-FF registered writeback (`rf_wb_*_q`) commits to active `rf_bank[3:0]` (suppressing `rd == x0` in Host Bank `0`), updates `u_fpr_rf` & `fflags`, increments 64-bit `minstret` (and `chim_guest_cnt_q` with exact multi-op retire accounting). | 1 cyc registered commit |

### 3.2 Shared Native + Guest Branch Prediction Unit (`mcu_bpu`)

- **2-Way 512-Entry BTB (`256 sets × 2 ways × 56b` BSRAM):** Indexed by `pc[8:1]` with 19-bit domain-isolated tag `{is_guest, epoch[2:0], pc[31:29], pc[19:9], is_guest & pc[0]}` and 32-bit target `target[31:0]` plus `{is_cond, is_call, is_ret, is_indir}`, 1-cycle write-to-read bypass, and non-polluting write policy.
- **3-Table TAGE-Lite Conditional Predictor (`16-bit` Separate Native & Guest Spec/Arch GHRs):** `T0` base bimodal (`1024 × 2b`, domain-split MSB), `T1` short-history (`512 × 14b`), and `T2` long-history (`512 × 14b`) with longest-matching provider selection (`T2 > T1 > T0`), usefulness aging, and deterministic 1024-cycle POR scrubber.
- **64-Entry History-Hashed Indirect BTB (`iBTB`, `64 × 42b` BSRAM):** Domain-tagged `{valid, is_guest, tag[7:0], target[31:0]}` indexed by `pc[6:1] ^ ghr[5:0] ^ ghr[11:6]`.
- **Shared 8-Entry Shadow RAS (Native + Thumb-2):** Maintains speculative (`spec_ras_q[0:7]`) and architectural (`arch_ras_q[0:7]`) return stacks (`+0` extra FFs for guest!). In v4.6, Thumb-2 `BL` pushes `next_pc` and `BX lr`/`POP {pc}` pops the predicted return address with EX verification—dropping guest returns from `4–5` cycles (`FE_STREAM_CAP`) to **`1` cycle**!
- **64-Bit PMUs:** `CSR_BPU_PREDS64` (`0x7D9`) and `CSR_BPU_MISPREDS64` (`0x7DA`) measure `94.7%–99.9%` live silicon accuracy.

### 3.3 Hazard, Forwarding, Stall, Flush & Trap Contract

1. **Data Hazards & 0-Cycle Load-Use EX Bypass:** `u_id_rf` forwards EX operands in priority order (`x0 → 0` > `MEM non-load ALU` > `mem_ld_fin_i EX bypass` > `WB` > `RF_WB` > `BSRAM bypass` > `BSRAM read`). In v4.6, `id_guest_alu_byp_ok_c` is relaxed so `mem_ld_fin_i` EX bypass also applies to guest flag-writing ALU (`wr_nzcv != 0`) and compare (`cmp_to_rd == 1`) instructions (provided `!g_br_chk && !is_linmem && !is_muldiv && !is_branch`), eliminating load-use bubbles on Thumb-1 `LDR → ADDS/SUBS/CMP` and Wasm `i32.load → i32.eq/lt` with zero impact on the `g_ex_squash_c` critical path.
2. **Store-to-Load Ordering (`0.5-LSU` Coalescing Posted STB):** Aligned DDR3 stores post into the 4-entry coalescing STB in 1 cycle and drain asynchronously over AXI4 `AW/W/B` without blocking `AR/R` reads. Younger loads hitting a buffered STB entry receive **0-stall byte-exact Store-to-Load forwarding** directly from the STB when all requested bytes are covered (falling back to clean drain only on partial byte mismatch). MMIO, AMOs, LR/SC, `FENCE`/`FENCE.I`, VMEM, and traps enforce `stb_empty_w == 1`.
3. **Unaligned Memory Accesses:** Any scalar load/store crossing an 8-byte doubleword boundary (`({1'b0, addr[2:0]} + size_bytes) > 8`) drains cleanly into `u_lsu_1p5`'s hardware 2-beat split FSM (zero misalignment traps for RV64 unaligned integer accesses).
4. **Precise Traps & Interrupts:** Synchronous traps (`mcause = 2, 5, 7, 11, 20..27`) and asynchronous M-mode interrupts (`MEI=11 > MSI=3 > MTI=7` when `mstatus.MIE == 1`) flush younger stages, drain pending STB entries cleanly if required, latch `mepc`/`mcause`/`mtval`, push `MPIE <= MIE; MIE <= 0`, switch `rf_bank` back to **Host Bank `0`**, and vector deterministically to `{mtvec[63:2], 2'b00}`.

---

## 4. ISA, Disaggregated VPU/FPU, CSR & 64-Bit PMU Contract

### 4.1 Honest ISA & `MISA` Disclosure

| Profile Item | Tang Console 138K v4.6 FPGA Prototype | Canonical `W1-Chimera-MCU` ASIC (`w1_chimera_mcu_top`) |
| :--- | :--- | :--- |
| **`MISA` Register (`0x301`)** | **`0x8000_0000_0000_1127`** (`RV64IMACBF`: bit 12 `M`, bit 8 `I`, **bit 5 `F=1`**, bit 2 `C`, bit 1 `B=1`, bit 0 `A`; bit 21 `V` **explicitly 0**) | `0x8000_0000_0000_1106` (`VPU_EN=0`) or `0x8000_0000_0000_1127` (`W1.5` Disagg VPU/FPU) |
| **Mandatory Scalar ISA** | `RV64I` + `M` (`16-DSP` In-Pipe MUL + canonical DIV) + `A` (`LR/SC` + AMO + `Zabha` `.B/.H` + `Zacas` `AMOCAS.{B,H,W,D}`) + `C` (RVC) + `B` (`Zba`/`Zbb`/`Zbs`) + **`F` + `Zfh` + `Zfbfmin`** (hardware single/half/bfloat16 FP + SRT-4 `FDIV/FSQRT`) + `Zicond` + `Zicsr`/`Zifencei`/`Zicntr` | `RV64IMCB[F]` + `Zicsr`/`Zifencei`/`Zicntr` |
| **Vector ISA Disclosure** | **Disaggregated Dual-Lane `VLEN=128` VPU/FPU (`ELEN=64, LMUL <= 1, VEC_FP64_MODE=0`) + Wasm `v128` & `f32.*` HW Accelerator (`vputest 10/10 PASS`).** Per RVV 1.0, setting `MISA.V=1` mandates `Zve64d` (vector FP64); because v4.6 implements complete hardware `FP32`/`FP16`/`BF16` while intentionally trapping `FP64` (`SEW=64`, `mcause=2`) to match canonical `VEC_FP64_MODE=0`, `MISA[21]` is **honestly cleared to `0`** while `MISA[5]` (`F`) is honestly set to `1`. | Same `VEC_FP64_MODE=0` trap contract |

### 4.2 Disaggregated Dual-Lane VPU/FPU Semantics (`vputest 10/10 PASS`)

1. **Dual-Lane Scalar + Lockstep Vector Sharing (`8` DSPs total = `4` Int + `2×2` FP lanes):** Two identical `mcu_fp_lane` pipelines (`2× MULTALU27X18` DSPs per FP lane) run either independently on scalar `RV64F+Zfh+Zfbfmin` instructions (**`2× FP32 FMA/cyc`**, **`3.52×`** measured dual-lane speedup vs dependent chain, plus concurrent Int/LSU + FP mixed issue) or in 64-bit lockstep on RVV 1.0 `OPFVV`/`OPFVF` (`2× FP32` or `4× FP16`/`BF16` per beat, **`32.5×`** 64-tap FP32 FIR speedup!) and Wasm `f32.*` (`5,017` cyc warm, bit-exact `0x40EB78B4`).
2. **Non-Blocking Shared SRT-4 `FDIV`/`FSQRT` (`mcu_fp_divsqrt`):** Executes IEEE-754 compliant radix-4 SRT division and square root in the background under the 32-bit in-order FP scoreboard while independent FMA/ALU instructions proceed without stalling.
3. **Strict RVV 1.0 Edge-Case Compliance:** Exact `vtype`/`LMUL`/`vill` validation (`vill=1, vl=0` on illegal config; traps `mcause=2` if executed), exact `vstart` prestart preservation (0 bus cycles for `i < vstart`, auto-cleared on retire), `vmerge` source-selection semantics, unified `vmem_elem_active_c` zero-stray-bus masking, all 5 `frm` rounding modes, and strict sticky `fflags` suppression on masked/prestart/tail elements (`vputest 10/10 PASS`!).

### 4.3 Complete CSR & 64-Bit PMU Contract

#### Standard M-Mode, FP, Vector & Identification CSRs

| Address | Name | Access | Reset / Fixed Value | Description |
| :---: | :--- | :---: | :--- | :--- |
| `0x001..0x003` | `fflags`, `frm`, `fcsr` | RW | `0` | Accrued IEEE-754 FP/vector exception flags & rounding mode (`f1..f10` audited) |
| `0x008..0x00A`, `0x00F` | `vstart`, `vxsat`, `vxrm`, `vcsr` | RW | `0` | RVV 1.0 element start index (7b, auto-cleared on retire), fixed-point saturation & rounding |
| `0x300` | `mstatus` | RW | `0x0000_0000_0000_3A00` | Machine status (`MPP=M(3)`, `FS=Initial(1)`, `VS=Initial(1)`, `SD` bit 63, `MIE` [3], `MPIE` [7]) |
| `0x301` | `misa` | RO | **`0x8000_0000_0000_1127`** | Honest `RV64IMACBF` declaration (`F=1, B=1, V=0`, see §4.1) |
| `0x304`, `0x344` | `mie`, `mip` | RW/RO | `0` | Interrupt enables/pending: `MSIE/MSIP` [3], `MTIE/MTIP` [7], `MEIE/MEIP` [11] |
| `0x305`, `0x340..0x343` | `mtvec`, `mscratch`, `mepc`, `mcause`, `mtval` | RW | `mtvec=RESET_PC` | Direct-mode trap vector & precise trap context |
| `0xB00`/`0xC00`, `0xB02`/`0xC02`, `0xC01` | `mcycle`/`cycle`, `minstret`/`instret`, `time` | RW/RO | `0` | Full 64-bit hardware cycle, retired instruction, and CLINT `mtime` counters |
| `0xC20..0xC22` | `vl`, `vtype`, `vlenb` | RO | `vl=4, vtype=0x10, vlenb=16` | Active vector length, `vtype` (incl. `vill` bit 63), `VLEN/8 = 16` bytes |
| `0xF11..0xF14` | `mvendorid`, `marchid`, `mimpid`, `mhartid` | RO | `"MSRV"`, `4`, `"NAN4"`, `0` | Silicon & prototype identification CSRs |

#### Chimera-Nano Supervisor, Power-Gating & 64-Bit PMU CSRs (`0x7C0..0x7E1`)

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
| `0x7CC` | `CSR_CHIM_GUEST_CNT` | RO | **64-bit** retired guest macro-instruction counter (exact accounting incl. elided markers!) |
| `0x7CD`, `0x7CE` | `PMU_UOC`, `PMU_SEC` | RO | Legacy 32b-packed UOC/Security counters |
| `0x7CF..0x7D3` | `CF_TBL`, `GSUB_CFG`, `VSUB_CFG`, `VLOC_MASK`, `RET_SENT` | RW | Control-flow metadata, generic sub-op dispatch tables, v128 local mask, return sentinel (`0xFFFF_FFFE`) |
| `0x7D4` | `CSR_CHIM_VPU_PMU` | RO | **64-bit** VPU retired operation counter |
| `0x7D5`, `0x7D6` | `UOC_HITS64`, `UOC_MISS64` | RO | **64-bit** warm BSRAM-UOC + canonical UOC hit/miss counters |
| `0x7D7`, `0x7D8` | `CSTACK_OPS64`, `OOB_TRAPS64` | RO | **64-bit** hardware C-Stack ops & `I08` bounds-trap counters |
| `0x7D9`, `0x7DA` | `BPU_PREDS64`, `BPU_MISPREDS64` | RO | **64-bit** `mcu_bpu` total branch predictions & mispredictions |
| `0x7DB..0x7DE` | `CODE_BASE`, `CF_BASE`, `FTBL_WR`, `ITBL_WR` | RW | Multi-function code base, CF side-table base, function table (`ftbl`), HW CFI indirect-call table (`itbl`) + `linmem_max` |
| **`0x7DF`** | **`CSR_MCU_PWR_STAT`** | **RO** | **Power-Gating & Hybrid DTCM Telemetry:** `[0]` `warm_clk_en`, `[1]` `vpu_fp_clken`, `[2]` `sram_sleep_en`, `[3]` `l0_dtcm_en`, `[5:4]` `mstatus.FS`, `[7:6]` `mstatus.VS` |
| **`0x7E0`** | **`CSR_FP_OPS64`** | **RO** | **64-bit** completed scalar IEEE-754 FP operations (`0/1/2` per cycle) |
| **`0x7E1`** | **`CSR_FP_DUAL64`** | **RO** | **64-bit** packed dual-issue FP telemetry: `[31:0]` `fp_dual2_cnt` (`2× FP/cyc` dual-lane dispatches), `[63:32]` `fp_dual_mix_cnt` (Int/LSU + FP mixed dispatches) |
| `0x1005_0078..0x1005_00B8` *(MMIO)* | `ICACHE` / `XIP$` / `HUB` PMUs | RO | **64-bit** MMIO PMUs inside `SLV_L0`: `+0x78/+0x80` L1 I$, `+0x88..+0xA0` XIP$ & Prefetcher, **`+0xA8` `HUB_TXNS`, `+0xB0` `HUB_ERRS`, `+0xB8` `HUB_TIMEOUT_ALERT`** |

### 4.4 CLINT, Watchdog & FreeRTOS Interrupt Preemption Contract

- **CLINT (`0x0200_0000`):** 64-bit monotonic `mtime` (`+0xBFF8`) increments every `clk_sys_pll` cycle (**`10.000000 MHz`**, `ODIV0=125`, exact `100.000 ns` period). Writing `mtimecmp` (`+0x4000`, delta `10,000` cycles = exact **`1.000 ms` / `1 kHz`** FreeRTOS tick) asserts `irq_mtip_i` when `mtime >= mtimecmp`. `msip` (`+0x0000`) drives software IPI (`IRQ_CAUSE_MSI = 0x8000_0000_0000_0003`).
- **Preemptible Guest Execution:** `chimera_launch_guest_asm` atomically enters guest mode via `mret` with `mstatus.MPIE = 1, MPP = M`, enabling `MTI` (`1 kHz` FreeRTOS tick) and `MEI` (`GPIO` buttons) **mid-guest execution** (mid-Wasm, mid-Thumb-2, mid-GBA!).
- **Zero Host Register Clobber (`Bank 0` Isolation):** Because host M-mode / FreeRTOS owns Bank `0` of the 16-bank `u_id_rf` (`512×64b`) while guests execute strictly in Bank `1` (working/globals/**8-slot Stack-RAT `x16..x23`**) and Banks `2..15` (14 call frames; Bank `2 [0..15]` = Thumb-2 `r0..r15`), any asynchronous IRQ or synchronous guest trap immediately switches `rf_bank_i <= 4'd0`, saves `chim_saved_mode_q <= chim_mode_key_q`, clears `chim_mode_key_q <= 8'd0` (0-cycle native bypass), and runs `freertos_risc_v_trap_handler` at full 6-stage `CORE_NPIPE` speed. Measured live silicon jitter at `10.000 MHz`: idle 1 kHz ISR avg **`24.5 µs`** (`p99 = 25.6 µs`), under Wasm/Thumb-2 load avg **`26.3 µs`**, `taskYIELD` exact **`573` cyc (`57.3 µs`, `0`-cyc spread)**.
- **Dual-Layer Watchdog Protection:** Untrusted Chimera-Nano guests are bounded by the hardware `I16` Guest Cycle WDT (`CSR_CHIM_WDT_QUOTA = 0x7C6`, trapping in 1 cycle with `mcause = 26`). Unsandboxed Native C and software `wasm3` tasks are bounded by FreeRTOS `vApplicationTickHook()` supervisor watchdog (`250 ms` deadline).

---

## 5. 64-Bit Physical Address Map, `W25Q64` Flash Layout & Clocking

### 5.1 Complete 64-Bit SoC Physical Address Map

All active slaves reside in the lower 4 GiB (`adr[63:32] == 32'd0`, decoded inside `tang_axi4_smart_hub.sv` `3M × 4S` split-channel crossbar + `MMIO/WB` sub-bridge inside `tang_console_138k_soc_top.sv`). Accesses to unmapped ranges return `DECERR` (`mcause = 5` load / `7` store access fault).

| Physical Address Range | Size | AXI4 Slave / Sub-Slave | Target Module | Access / Attributes |
| :--- | :---: | :--- | :--- | :--- |
| `0x0200_0000 .. 0x0200_FFFF` | `64 KiB` | `SLV3 → SLV_CLINT` | `u_soc` CLINT | RW (MMIO/WB); `+0x0000 msip`, `+0x4000 mtimecmp`, `+0xBFF8 mtime` (`10.000 MHz`) |
| `0x1000_0000 .. 0x1000_00FF` | `256 B` | `SLV3 → SLV_CONSOLE` | `tang_uart_console` + `tang_usb_cdc_soft` | RW (MMIO/WB); Unified 115200 8N1 UART (`U15`/`V14`) + USB 1.1 FS CDC-ACM (`H13`/`G13`) Tee |
| `0x1001_0000 .. 0x1001_00FF` | `256 B` | `SLV3 → SLV_LCD` | `tang_st7735s_spi_dma` | RW (MMIO/WB); `ST7735S` `128×160` RGB565 SPI + **Priority AXI4 Master M2 DMA** (directly to `u_axi_hub → L2`, bypassing Core L0!) |
| `0x1002_0000 .. 0x1002_00FF` | `256 B` | `SLV3 → SLV_GPIO` | `tang_gpio_btn_led` | RW (MMIO/WB); Debounced `AA13`/`AB13` buttons + edge MEI IRQ + 2s dual-hold soft-reset + PMOD1 8-LED + `BOARD_ID="TC138KNA"` |
| `0x1003_0000 .. 0x1003_00FF` | `256 B` | `SLV3 → SLV_WS2812` | `tang_ws2812_ctrl` | RW (MMIO/WB); Dual chained 800 kHz NZR WS2812 RGB LEDs (`J16`: LED0 security, LED1 RTOS heartbeat) |
| `0x1004_0000 .. 0x1004_00FF` | `256 B` | `SLV3 → SLV_FLASH` | `tang_spi_flash` (Port A) | RW (MMIO/WB); Mode-0 SPI Flash MMIO (`+0x00 TXRX`, `+0x08 CTRL`, `+0x10 STATUS`, JEDEC `0xEF4017`); auto-releases XIP `CS#` |
| `0x1005_0000 .. 0x1005_00FF` | `256 B` | `SLV3 → SLV_L0` | `u_soc` Cache/XIP$/Hub PMUs | RW (MMIO/WB); `+0x00..+0x20` L0/DTCM Ctrl & 64b PMUs; `+0x40..+0x70` L2 Ctrl & PMUs; `+0x78..+0xA0` I$ & XIP$ PMUs; **`+0xA8..+0xB8` AXI4 Hub Txns/Errs/Timeout** |
| `0x2000_0000 .. 0x207F_FFFF` | **`8 MiB`** | `SLV1 (AXI4)` | `tang_xip_cache_prefetch` → `tang_spi_flash` (Port B) | **RO Hardware XIP Window** -> `W25Q64` (`CHM5` @ `0x2058_0000`, `MRV4` FW @ `0x2060_0000`); writes return `SLVERR`; cached by `32 KiB` XIP$ + `32 KiB` L1 I$! |
| `0x4003_F000 .. 0x4003_F7FF` | **`2 KiB`** | **Core-Internal (`u_lsu_1p5`)** | **Core-Internal `mosaic_tile_l0` (Ways 2..3)** | **Runtime `L0_CTRL[2]` Deterministic Hard-RT DTCM** (intercepted inside `u_lsu_1p5`, **`0` misses guaranteed under thrash**; aliases cleanly to DDR3 when `dtcm_en=0`) |
| `0x4000_0000 .. 0x7FFF_FFFF` | **`1 GiB`** | `SLV0 (AXI4)` | `u_l2_cache` → `u_ddr3_subsys` | RW Cacheable Main Memory (`2× SK hynix H5TQ4G63EFR-RDC`, 32b DQ `SSTL15`); Core-Internal L0 + `2048×32B` Zero-Inv WB L2 (WBB+PF) + 256b BL8 EMIF |
| `0x8000_0000 .. 0x8000_3FFF` | **`16 KiB`** | `SLV2 (AXI4)` + Port-A IF | `tang_bram_bootrom` (`8` DPB) | RW On-Chip BootROM + Fast RAM: `0x8000_0000..0FFF` Stage-0 BootROM (`1,808 B`, `RESET_PC`), `0x8000_1000..3EFF` `.data` (`568 B` @ `0x8000_1000`) / `.bss` (`7,536 B` @ `0x8000_1240`) / FreeRTOS IRQ & boot stack (`__stack_top=0x8000_3EF0`), `0x8000_3F00` `STG0` handoff struct |

#### DDR3 `1 GiB` Runtime Partition Map (`0x4000_0000` Base, Zero Overlap)

| DDR3 Address Range | Size | Purpose |
| :--- | :---: | :--- |
| `0x4000_0000 .. 0x4001_FFFF` | `128 KiB` | Dual `ST7735S` RGB565 framebuffers (`FB0` @ `0x4000_0000`, `FB1` @ `0x4001_0000`, `40 KiB` each) |
| `0x4002_0000 .. 0x4003_DFFF` | `120 KiB` | Native RV64IMAC `.data`/`.bss` & CoreMark/Dhrystone working arrays |
| `0x4003_E000 .. 0x4003_EFFF` | `4 KiB` | RTOS telemetry struct (`0x4003_E000`) & scratchpad |
| **`0x4003_F000 .. 0x4003_F7FF`** | **`2 KiB`** | **Core-Internal Hybrid Hard-RT DTCM Window (`L0_CTRL[2]=1`, Ways 2..3 of `mosaic_tile_l0` inside `u_lsu_1p5`)** |
| `0x4003_FF00 .. 0x4003_FFFF` | `256 B` | **Pre-Arena Security Canary** (`0xA55AC33C_000000xx`) |
| `0x4004_0000 .. 0x4004_FFFF` | `64 KiB` | **Default `I08`-Guarded Guest Container Arena** (3D Wasm, CoreMark/Dhrystone, Thumb-2 @ `+0x1000`, Attack Suite) |
| `0x4005_0000 .. 0x4005_00FF` | `256 B` | **Post-Arena Security Canary** (`0x5AA53CC3_000000xx`) |
| `0x4005_0400 .. 0x4005_FFFF` | `63 KiB` | Staged single-function Wasm bytecode slots (`3D`, `OOB`, `WRAP`, `DOS`, `V128`, `CFI`, `DYN`, `FLASH`) |
| `0x4006_0000 .. 0x400B_FFFF` | `384 KiB` | Multi-function Wasm loader staging (`0x4006_0000` code, `0x4006_8000` UART upload buf, `0x4008_0000` `256 KiB` CF side-table) |
| `0x400C_0000 .. 0x400F_FFFF` | `256 KiB` | **4-Page Wasm GBA Emulator Arena** (`gba_emu.wasm`: Shadow stack, IWRAM, EWRAM, VRAM, `.gba` ROM, `128×142` RGB565 FB) |
| `0x4010_0000 .. 0x401F_FFFF` | `1 MiB` | Cache-stress sweep (`512 B .. 1 MiB` + `stream_128k`) & contiguous 1 MiB DDR3 walking-pattern memtest |
| `0x4020_0000 .. 0x4037_FFFF` | `1.5 MiB` | Unmodified upstream **FreeRTOS-Kernel `heap_4`** (`ucHeap[]`) |
| `0x4038_0000 .. 0x403F_FFFF` | `512 KiB` | Dedicated heap for unmodified upstream **`wasm3` (MIT)** interpreter |
| `0x4040_0000 .. 0x7FFF_FFFF` | `~1020 MiB` | Upper physical DDR3 verified by sparse 6-region span check up to `0x7FFF_FF00` |

### 5.2 Locked Non-Overlapping Winbond `W25Q64` (`8 MiB`) SPI Flash Partition Table

| Flash Offset | XIP Physical Address | Size / Actual Payload (v4.6) | Partition Contents | Integrity / Boot Rule |
| :---: | :---: | :---: | :--- | :--- |
| `0x00_0000 .. 0x57_FFFF` | `0x2000_0000 .. 0x2057_FFFF` | `5.5 MiB` (**`5,283,840 B`**, `0x50A000`, `5.04 MiB`) | Compressed Gowin GW5AST-138B FPGA Bitstream (`.fs`) | **`472 KiB` clear margin** before `0x58_0000`; programmed at `0x000000` with `--verify`. |
| `0x58_0000 .. 0x5F_FFFF` | **`0x2058_0000 .. 0x205F_FFFF`** | `512 KiB` (**`1,490 B`**, code `1,474 B`, CRC `0x941CD669`) | **Signed `CHM5` Wasm Payload** | Directly readable via Hardware XIP at `0x2058_0000` without touching `.fs` or `MRV4` sectors. |
| `0x60_0000 .. 0x7F_FFFF` | **`0x2060_0000 .. 0x207F_FFFF`** | **`2.0 MiB`** (**`270,048 B`**, payload `269,984 B`, CRC **`0x7C394FCF`**) | **Main `MRV4` XIP Firmware Image** (`firmware_flash.bin`) | 64-byte `MRV4` (`0x4D525634`) header at `0x2060_0000`, entry **`0x2060_0040`**, Castagnoli CRC-32C checked by Stage-0 BootROM; copies `.data` (`568 B`) → `0x8000_1000`, zeroes `.bss` (`7,536 B`) → `0x8000_1240`, writes `STG0` handoff at `0x8000_3F00`; UART rescue fallback on mismatch! |

### 5.3 Clocking, Timing Closure & Official Gowin EDA P&R Resource Ledger (v4.6)

The Gowin top wrapper (`tang_console_138k_v4_gowin_top.sv`) instantiates one hard `PLL` (`PLL_L[0]`) + `PLL_INIT` (`Fvco = 50 MHz × 25 = 1250 MHz`). Official Gowin EDA P&R (`results/evidence/gowin_v4_sta.tr`, `-maxfan 200 -place_option 4 -route_option 0`) closes **ALL 5/5 clocks at TRUE `0.000 ns` Setup TNS AND `0.000 ns` Hold TNS with `0` failing endpoints, `0` latches, and `0` unrouted nets**:

| Clock Domain | Source / Divider | Target Frequency | Period (`ns`) | Measured STA Fmax | Setup / Hold TNS | Primary Consumers |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| `sys_clk` | Board XTAL (`V22`) | `50.000 MHz` | `20.000` | **`216.275 MHz`** | **`0.000 / 0.000 ns`** | `PLL_INIT`, DDR3 EMIF ref clock |
| `clk_sys_pll` | `PLL CLKOUT0` (**`ODIV0=125`**) | **`10.000 MHz`** | `100.000` | **`10.000 MHz`** | **`0.000 / 0.000 ns`** | `mcu_core_top`, `u_icache`, `u_xip_cache`, `u_l2_cache`, `u_axi_hub`, Peripherals (`SPI = 5.00 MHz`) |
| `clk_usb_48m` | `PLL CLKOUT1` (`ODIV1=26`) | `48.077 MHz` | `20.800` | **`76.245 MHz`** | **`0.000 / 0.000 ns`** | `tang_usb_cdc_soft` (`+0.16%` USB 1.1 FS spec) |
| `ddr_mem_clk` | `PLL CLKOUT2` (`ODIV2=4`) | `312.500 MHz` | `3.200` | **`2016.129 MHz`** | **`0.000 / 0.000 ns`** | `DDR3_Memory_Interface_Top` PHY (`DDR3-625`, `ENCLK2=ddr_pll_stop`) |
| `ddr_ui_clk` | EMIF `fclkdiv` (`1:4`) | `78.125 MHz` | `12.800` | **`100.157 MHz`** | **`0.000 / 0.000 ns`** | DDR3 EMIF User Interface + 2-FF Toggle CDC Slave |

#### Official Gowin EDA GW5AST-LV138PG484AC1/I0 Per-Submodule Resource Breakdown (`results/evidence/gowin_v4_{pnr.rpt.txt,syn_rsc.xml}`)

| Subsystem / Module | LUT4 (`T_Lut`) | ALU (`T_Alu`) | Regs (`T_Reg`) | BSRAM (Syn XML) | DSP (`298` max) | Architectural Notes |
| :--- | ---: | ---: | ---: | :---: | :---: | :--- |
| **`u_cpu` (`mcu_core_top` Subtotal)** | **`77,008`** | **`8,165`** | **`20,153`** | **`112`** | **`24`** | **High-Issue 3-Op/2-µop Chimera-FE + Core-Internal L0/DTCM + Disagg Dual-Lane VPU/FPU (`R01==0`)** |
| &nbsp;&nbsp;├ `u_if_stage` (incl. `mcu_icache_32k`) | `4,020` | `310` | `1,859` | `17` | `0` | `32 KiB` L1 I-Cache (`16` SDPB + `1` Tag) + dual fetch aligner |
| &nbsp;&nbsp;├ `u_bpu` (`56b` 2W BTB + TAGE + `42b` iBTB + 8-RAS) | `1,534` | `226` | `909` | `9` | `0` | Shared Native+Guest BPU + Thumb-2 HW RAS (`+0` BSRAMs) |
| &nbsp;&nbsp;├ `u_id_rf` (Full 16-Bank `512×64b` 4R2W RF) | `9,182` | `237` | `989` | `16` | `0` | Dual-issue decode + **Full 16-Bank Pipe-1 Unlock (`+0` BSRAMs)** + 0c Load-Use EX bypass |
| &nbsp;&nbsp;├ `u_fpr_rf` (`32×64b` 6R3W NaN-Boxed FPR) | `303` | `54` | `152` | `12` | `0` | Independent scalar FP RF + 32b in-order FP scoreboard (`u_id_rf + u_fpr_rf = 28` BSRAMs) |
| &nbsp;&nbsp;├ `u_ex_stage` (`2× mosaic_alu` + `u_muldiv`) | `9,573` | `1,093` | `1,768` | `0` | **`16`** | Pipe-0/1 canonical `mosaic_alu` (+ 1-µop imm-shift carry) + `mosaic_branch_cmp` + 2c MUL |
| &nbsp;&nbsp;├ `u_lsu_1p5` (incl. **Core-Internal `2+2K` L0/DTCM**) | `12,864` | `2,014` | `4,961` | **`32`** | `0` | Core-Internal Hybrid `mosaic_tile_l0` (`1.25c` L0 + `0m` DTCM @ `0x4003_F000`) + STB + `I08` |
| &nbsp;&nbsp;├ `u_csr_pmu_trap` (`0x7C0..0x7E1`, 64b PMUs) | `1,899` | `537` | `1,386` | `0` | `0` | M-Mode/FP/RVV/Chimera/Power CSRs (`0x7DF..0x7E1`), `I16` WDT, `MEI>MSI>MTI` IRQ |
| &nbsp;&nbsp;├ `u_chimera_fe` (`mosaic_chimera_nano` + `gbuf_q` + DµC) | `17,231` | `2,412` | `4,506` | `22` | `0` | Pure `R01==0` 4-ent sliding FE (`3-Op/2-µop`) + `1024`-ent FPGA DµC (`10` BS) + `4` Nano + `8` tables |
| &nbsp;&nbsp;└ `u_vpu_128` (Disagg Dual-Lane VPU/FPU) | `15,567` | `1,018` | `2,180` | `4` | **`8`** | `2× mcu_fp_lane` (`2×2` FP + `4` Int = `8` DSPs) + SRT-4 DivSqrt (`vputest 10/10 PASS`) |
| **`u_axi_hub`** (`3M × 4S` Split-Channel AXI4 Smart Hub) | `2,843` | `377` | `1,488` | `0` | `0` | Split `AR/R` & `AW/W/B` crossbar + registered slices (`35.87M` txns, `0` errs) |
| **`u_bram`** (`16 KiB` Stage-0 BootROM + Fast RAM) | `10` | `0` | `1` | **`8`** (`DPB`) | `0` | Stage-0 BootROM + `.data` (`568 B`) + `.bss` (`7,536 B`) + IRQ stack |
| **`u_xip_cache`** (`32 KiB` XIP$ + Next-Line Prefetch) | `1,147` | `105` | `588` | `19` | `0` | Serves I-Side + D-Side `.rodata` (`98.8%` hit, `79.4%` prefetcher hit) |
| **`u_l2_cache`** (`64 KiB` `2048×32B` Zero-Inv WB L2) | `2,768` | `340` | `1,235` | `34` | `0` | Direct `ST_TAG_CHK` launch (`0.00c` inv) + 1-ent Victim WBB + single-beat bypass + stride PF |
| **`u_ddr3_subsys`** (Real `1 GiB` EMIF v5.9 + CDC) | `3,067` | `190` | `6,826` | `16` | `0` | `2× SK hynix H5TQ4G63EFR-RDC` + 2-FF toggle CDC (`10.000 <-> 78.125 MHz`) |
| **Peripherals & `u_pll_init` (`rtl/soc/`)** | `3,022` | `277` | `2,889` | `2` | `0` | `u_usb_cdc` (`1` B), `u_console` (`1` B), `u_st7735s`, `u_spi_flash`, `u_gpio`, `u_ws2812`, `u_pll_init` |
| **Final Post-P&R SoC Total (`GW5AST-LV138`)** | **`91,101`** | **`9,905`** | **`33,477`** | **`260 / 340` PnR** *(191 Syn)* | **`24 / 298`** | **Logic `101,006` (`74%`) · Regs `25%` · Latches `0` (`0%`) · CLS `61,610` (`90%`) · BSRAM `77%` · DSP `9%` · `0` Unrouted** |
