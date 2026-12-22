# MosaicRV W1.5 Lake Wingra v5.8 Architecture Specification

**W1.5 (`Lake Wingra` v5.8)** on branch **`feat/w15-v5.8-edge-hyperpio-linux`** extends the `Chimera-Nano v3.2` full-core baseline (`feat/w15-v5.7-chimera-nano-v32 @ a0a52c4b`) into a unified **software-defined ISA + software-defined I/O + 128-bit VPU + `Sv39` Linux / RT-Linux (`PREEMPT_RT`)** edge computing SoC.

> **Governance & Honesty Notice:** Every RTL module across `rtl/chimera_v32/`, `rtl/mcu_core/`, `rtl/periph/hyperpio/`, `rtl/linux_soc/`, `rtl/soc/`, and `pnr/` strictly enforces **`R01 == 0`** (zero hardcoded external guest ISA opcodes or mnemonics) and **`FP64_INSNS == 0`** (no RV64D / `Zve64d` FP64 hardware). All quantitative metrics in Sections 5 through 7 are verbatim measured receipts from executed Verilator, SymbiYosys, Lean 4, and Yosys runs. Inherited 55 nm ASIC PnR and Tang Console 138K physical silicon baselines from the frozen v5.5/v5.6 track are explicitly separated in Section 8.

---

## 1. System-Level Block Architecture

`Lake Wingra` v5.8 combines four tightly integrated hardware subsystems around a strictly in-order 1.5-issue RV64 core:

1. **Unified `Chimera-Nano v3.2` Programmable Multi-ISA & Post-Silicon Patching Frontend (`CHIMERA_V32_NANO_EN = 1`, `R01 == 0`):**
   - `11/11` shared RTL files under `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/rtl/chimera_v32/` synchronized with the unified v3.2 frontend (`mosaic_chimera_v32_fe_top`).
   - Parameterizable Nano UOC (`UOC_KB` in `{0, 4, 8, 16}`, default `8`) tagged with `{asid[7:0], pack_id[7:0], patch_epoch[7:0]}` plus `ibuf_pa0_o` physical code-page bloom tracking for `Sv39` container UOC retention.
   - Zero-BSRAM Register File (`mcu_id_rf_stage`: Bank-0 `32 x 64b` GPRs + `2 x 64b` private `e8/e9` micro-scratch FFs = `0.266 KiB`, `0` GW5A RF BSRAMs, `-99.45%` RF SRAM vs legacy v5.6 16-bank `48.000 KiB`).
   - `Slot-0 Hook CAM v3.2` (`16` entries, M-mode write-locked, 1-cycle Castagnoli CRC-32C, `ACT_INLINE_UCODE` `1..8` uops with exact `minstret += 1` and restartable `upc[3:0]`, `ACT_MILLI_TRAP` preserving caller privilege).
   - Native execution of signed `"CP32"` packs (`ebpf_v32`, `mpy_v6_v32`, `quickjs_bc_v32`, `wasm2_v32`, `thumb2_v32`, `rv64_errata_patch_v32`) with `16 B` streaming `XIP_SBUF`, `TAG_CFG0..3`, `16`-entry `Shape Micro-IC`, `2-3c` `BAILOUT_HELPER`/`CHIMERA.RESUME`, load-time `SOFT_FP64_BAILOUT` rewriting, and 65-bit wrap-safe `CSR_CHIM_SP_BOUND`.
2. **Compact `128-bit` VPU & Disaggregated Scalar FPU (`mcu_vpu_128.sv`, `FP64_INSNS == 0`):**
   - Honest `MISA_VAL_MMU = 64'h8000_0000_0014_1127` (`RV64IMACBF + S + U`, `D == 0`, `V == 0` per RVV 1.0 Section 18.2 because `Zve64d` is intentionally absent); advertises `zba_zbb_zbc_zbs_zicond_zve64f_zve32f_zvl128b` + `sv39` + `svpbmt` cleanly in the Device Tree (native `Zbc` `clmul`/`clmulh`/`clmulr` enabled with `ENABLE_ZBC = 1`).
   - `VLEN = 128`, integer `SEW = 8/16/32` (`vadd/vsub/vmul/vmadd/vmacc/vwmacc/vwmaccu/vwmaccsu/vwmaccus/vredsum/vsll/vsrl/vxor`), FP32 (`vfmv.v.f`, `vfadd/vfmul/vfmacc`), unit-stride/strided vector loads & stores (`vle8/16/32`, `vse8/16/32`) traversing `Sv39 + PMP + L1D/M3` snoop coherence, with `SEW = 64` FP64 strictly trapping (`mcause = 2`).
   - Strict RVV 1.0 Section 13.1 `sstatus.VS` & `sstatus.FS` cross-gating: all vector FP operations (`OPFVV` and `OPFVF`) check `mstatus.FS != Off` and dirty `FS` on `fflags` mutation; vector stores (`vse*`, `vs1r.v`) never falsely mark `sstatus.VS = Dirty`, preserving Linux lazy VPU context switching.
3. **HyperPIO v2.1 Software-Defined Deterministic I/O Peripheral (`rtl/periph/hyperpio/`):**
   - Vendored Apache-2.0 `pio_core.sv` (`NUM_SM = 3`, `PIO_PINS = 16`, `64 x 24b` zero-bubble 3-read-port IMEM, `256 x 32b` portable `DMEM`, orthogonal `4b Delay` + `4b Side-Set`, 2-level zero-overhead hardware loops, 4-level subroutine stack, 32-bit ALU/`BITOP`, 8-polynomial GF(2) CRC, hardware differential NRZI/Manchester line coders, deterministic `SM0 > SM1 > SM2` arbitration guaranteeing `0`-cycle jitter on `SM0`, hardware open-drain clamp `(uio_oe & uio_out) == 0`).
   - Connected directly via `tang_hyperpio_wb_bridge.sv` to the SoC Wishbone B4 bus (zero SPI serialization latency, `csr_rsp_o.ready` 2-cycle DMEM SRAM handshake, `IMEM_RD_EN = 1`, `CFG_SHADOW_RD_EN = 1`, sticky W1C bridge IRQ status routed to PLIC IDs `2` and `3`).
4. **Linux / RT-Linux (`PREEMPT_RT`) SoC Peripherals & Core Compliance (`rtl/linux_soc/`):**
   - `w15_clint.sv` (`0x0200_0000`): `msip`, monotonic `mtime`, `mtimecmp` with per-byte `wb_sel_i[7:0]` split-write handling and registered `mtip_o == (mtime_q >= mtimecmp_q)` every cycle.
   - `w15_plic.sv` (`0x0C00_0000`): RISC-V PLIC v1.0 (`NUM_SRCS = 15`, 3-bit priorities `0..7`, Context 0 M-mode -> `meip_o`, Context 1 S-mode -> `seip_o`, gateway lock & race-free level re-pend on complete).
   - `w15_ns16550_wb.sv` (`0x1000_1000`): Linux `earlycon=uart8250,mmio32,0x10001000` (`reg-io-width = 4`, `reg-shift = 2`) sharing live `tang_uart_console` TX/RX FIFOs and driving PLIC ID `1`.
   - Core privileged compliance: `irq_seip_i` wired with `mip[9] = seip_q | irq_seip_i` (Priv Spec 3.1.9), `medeleg`/`mideleg`, `mcounteren`/`scounteren` gating `rdcycle`/`rdtime`/`rdinstret`, `wfi` wake even when `MIE/SIE == 0`, `mepc[0] == 0` (`IALIGN = 16`), physical-address `Zalrsc` `LR/SC` reservation checking after `Sv39 + PMP` translation and cleared on `M3` Write-DMA snoop (including in-flight `LR` poison), and `araddr[2:0]` preservation on all non-cacheable/MMIO bypass reads.

```mermaid
flowchart TB
    subgraph CORE["W1.5 Lake Wingra v5.8 Core (mcu_core_top, RV64IMACBF + Zve64f/Zvl128b, FP64_INSNS==0)"]
        IF["mcu_if_stage\n32 KiB L1I + 9-BSRAM BPU\n16B XIP_SBUF + ibuf_pa0_o"]
        FE["mcu_chimera_fe + mcu_chimera_v32_nano_wrap\nUnified R01==0 v3.2 FE (UOC_KB=0/4/8/16)\nSlot-0 Hook CAM + Shape Micro-IC + ToS"]
        RF["mcu_id_rf_stage\n32x64b GPR + 2x64b e8/e9 FFs\n0 RF BSRAMs (-99.45% RF SRAM)"]
        EX["1.5-Issue Shared Execution Backend\n2x mosaic_alu + MulDiv + Disagg FP32 Lanes\nmcu_vpu_128 (VLEN=128 SEW=8/16/32 + vwmacc)"]
        LSU["mcu_lsu_1p5 + mcu_mmu_wrap\nSv39 (4K/2M/1G) + Svpbmt + PMP + 66b I08\n16 KiB WT L1D + 2+2 KiB Tile-L0/DTCM\nPA-Checked LR/SC + MMIO araddr[2:0]"]
        CSR["mcu_csr_pmu_trap\nM/S/U Priv + medeleg/mideleg + wfi\nFS/VS Cross-Gating + 4-CSR RTOS Ctx"]
        IF --> FE
        IF --> RF
        FE --> RF
        RF --> EX
        EX <--> LSU
        EX <--> CSR
    end

    subgraph HUB["Split-Channel AXI4 Smart Hub + Wishbone B4 Interconnect"]
        AXI["tang_axi4_smart_hub\nM0 I-Side | M1 D-Side | M2 LCD DMA | M3 Ext Write-DMA"]
        WB["tang_wb_interconnect (4 KiB Page-Aligned MMIO)"]
        AXI --> WB
    end

    subgraph LINUX["Linux / RT-Linux Peripherals (rtl/linux_soc/)"]
        CLINT["w15_clint (0x0200_0000)\nmsip / mtime / mtimecmp"]
        PLIC["w15_plic (0x0C00_0000)\n15-Src PLIC v1.0 (Ctx0 M / Ctx1 S)"]
        U16550["w15_ns16550_wb (0x1000_1000)\n8250 earlycon + Live UART FIFOs"]
    end

    subgraph IO["Software-Defined & Legacy I/O"]
        HPIO["HyperPIO v2.1 (0x1006_0000)\ntang_hyperpio_wb_bridge + pio_core\n3-SM 64x24b IMEM + 1 KiB DMEM\n10BASE-T / I2C / UART / USB-LS"]
        LEG["Legacy Peripherals (0x1000_0000..0x1005_00FF)\nConsole/USB-CDC | ST7735S LCD | GPIO | WS2812 | SPI Flash | L0"]
    end

    subgraph MEM["Memory Hierarchy"]
        BOOT["16 KiB Stage-0 BootROM (0x8000_0000)"]
        XIP["Dual-CS XIP Flash/PSRAM + 32 KiB XIP$ (0x2000_0000)"]
        DRAM["Main RAM / L2 / DDR3-DDR4 (0x4000_0000)"]
    end

    IF <--> AXI
    LSU <--> AXI
    AXI -->|"M3 Exact 32B Snoop-Inv\n(L1D + Tile-L0 + LR/SC)"| LSU
    AXI <--> BOOT
    AXI <--> XIP
    AXI <--> DRAM
    WB <--> CLINT
    WB <--> PLIC
    WB <--> U16550
    WB <--> HPIO
    WB <--> LEG
    CLINT -->|"mtip, msip, mtime"| CSR
    PLIC -->|"meip, seip"| CSR
    U16550 -->|"ID 1"| PLIC
    HPIO -->|"IDs 2, 3"| PLIC
    LEG -->|"IDs 4..8"| PLIC
```

---

## 2. SoC MMIO Address Map & PLIC v1.0 Interrupt Routing

All MMIO regions are 4 KiB page-aligned for clean `Sv39` `Svpbmt = IO` mapping while remaining 100% backward-compatible with v5.5/v5.6/v5.7 firmware.

### 2.1 Memory & MMIO Map

| Base Address | End Address | Slave ID | Module | Description |
| :--- | :--- | :---: | :--- | :--- |
| `0x0200_0000` | `0x0200_FFFF` | `SLV_CLINT (3)` | `w15_clint.sv` | RISC-V CLINT: `+0x0000` `msip`, `+0x4000` `mtimecmp` (64b/32b), `+0xBFF8` `mtime` (64b/32b) |
| `0x0C00_0000` | `0x0C3F_FFFF` | `SLV_PLIC (11)` | `w15_plic.sv` | RISC-V PLIC v1.0: `+0x000000+4*id` prio, `+0x001000` pending, `+0x002000/2080` Ctx0/1 enable, `+0x200000/201000` thresh & claim/complete |
| `0x1000_0000` | `0x1000_00FF` | `SLV_CONSOLE (4)` | `tang_uart_console.sv` | Legacy 64-bit UART + USB-CDC console tee (unchanged) |
| `0x1000_1000` | `0x1000_1FFF` | `SLV_UART16550 (12)` | `w15_ns16550_wb.sv` | Linux/OpenSBI NS16550A overlay (`reg-io-width=4, reg-shift=2`, `+0x00..+0x1C`), shares live UART TX/RX FIFOs |
| `0x1001_0000` | `0x1001_00FF` | `SLV_LCD (5)` | `tang_st7735s_spi_dma.sv` | ST7735S LCD SPI DMA controller |
| `0x1002_0000` | `0x1002_00FF` | `SLV_GPIO (6)` | `tang_gpio_btn_led.sv` | Buttons & PMOD LEDs |
| `0x1003_0000` | `0x1003_00FF` | `SLV_WS2812 (7)` | `tang_ws2812_ctrl.sv` | WS2812 RGB LED driver |
| `0x1004_0000` | `0x1004_00FF` | `SLV_FLASH (8)` | `tang_spi_flash.sv` | Mode-0 SPI Flash MMIO control |
| `0x1005_0000` | `0x1005_0FFF` | `SLV_L0 (9)` | Core `Tile-L0` + SYSMON MMIO | `Tile-L0`/DTCM control & PMUs (`+0x00..+0xFF`) + RO VCU1525 `SYSMONE4` live telemetry `+0x100` (`{vccbram, vccaux, vccint, temp}`) & `+0x108` (`{63'd0, therm_trip}`) |
| `0x1006_0000` | `0x1006_0FFF` | `SLV_HYPERPIO (13)` | `tang_hyperpio_wb_bridge.sv` | HyperPIO v2.1: `+0x000..+0x3FF` Global/SM CSRs, `+0x400..+0x4FC` IMEM (`64x24b`), `+0x800..+0xBFC` DMEM (`256x32b`), `+0xF00..+0xF1C` Bridge regs (`BR_ID=0x4850_5742` `"HPWB"`) |
| `0x2000_0000` | `0x207F_FFFF` | `SLV_FLASH_XIP (10)` | `tang_spi_flash.sv` + XIP$ | 8 MiB hardware SPI Flash XIP (plus optional `CS1#` QSPI PSRAM) |
| `0x4000_0000` | `0x7FFF_FFFF` | `SLV_DDR3 (2)` | Main SRAM / L2 / DDR | Main RAM window (on-chip SRAM in sim/MCU, DDR3 on Tang 138K, DDR4 on VCU1525) |
| `0x8000_0000` | `0x8000_3FFF` | `SLV_BRAM (1)` | Stage-0 BootROM | 16 KiB dual-port BootROM |

### 2.2 PLIC v1.0 Interrupt Source Table (`NUM_SRCS = 15`, Level-High Active)

| PLIC Source ID | Source Signal | Peripheral / Event |
| :---: | :--- | :--- |
| `0` | Reserved | Hardwired `0` (per RISC-V PLIC specification) |
| `1` | `uart16550_irq_w` | NS16550A UART TX/RX interrupt |
| `2` | `hpio_irq0_w` | HyperPIO IRQ0 (`core_irq[0]` / sticky W1C bridge IRQ0) |
| `3` | `hpio_irq1_w` | HyperPIO IRQ1 (`core_irq[1]` / `PINMASK` conflict W1C IRQ1) |
| `4` | `lcd_dma_irq_w` | ST7735S LCD SPI DMA completion |
| `5` | `usb_cdc_irq_w` | Soft USB-CDC RX / event |
| `6` | `gpio_irq_w` | Debounced GPIO buttons |
| `7` | `ext_dma_irq_w` | `M3` External Write-DMA completion |
| `8` | `hub_timeout_alert_w` | AXI4 Smart Hub watchdog timeout |
| `9..15` | `soc_ext_irq_i[6:0]` | Board/platform expansion (VCU1525 maps ID `9` to `SYSMONE4 >= 85 C` thermal alarm) |

---

## 3. Core ISA, VPU & Linux/RT-Linux Compliance Summary

- **Base & Extension Profile (`FP64_INSNS == 0`):**
  - `MISA_VAL_MMU = 64'h8000_0000_0014_1127` (`I, M, A, C, B, F, S, U`; `D == 0`, `V == 0`).
  - Device Tree `riscv,isa` advertises `Zba/Zbb/Zbc/Zbs` + `Zicond` + `Zve64f` + `Zve32f` + `Zvl128b` + `Sv39` + `Svpbmt` (matching exact implemented hardware, including `Zbc` `ENABLE_ZBC = 1` — zero unimplemented extensions advertised).
  - Bare-metal firmware and OpenSBI/Linux-RT test images compile strictly with `-mabi=lp64` (`FW_LP64_FP64_INSNS == 0`).
- **Privileged & RT-Linux Correctness Fixes Landed in v5.8:**
  1. `mcu_lsu_1p5.sv` & `mcu_l1d_cache_16k.sv`: Preserved `araddr[2:0]` on non-cacheable/MMIO bypass reads across both `CORE_NPIPE` and `1.0-LSU` paths, preventing 32-bit `+0x04` read aliasing on PLIC Claim, HyperPIO `RXF`, and NS16550A `IER`.
  2. `mcu_core_top.sv` & `mcu_lsu_1p5.sv`: Routed aligned `SC.W/D` unconditionally through `Sv39 + PMP` translation before checking the physical cache-line reservation (`rsv_pa_line_q`) in `LSU_DMEM_WB`, with reservation clear on `M3` DMA snoop (including in-flight `LR` poison), traps, `sret`/`mret`, and `sfence.vma`.
  3. `mcu_core_top.sv` & `mcu_csr_pmu_trap.sv`: Enforced RVV 1.0 Section 13.1 `mstatus.FS` gating and dirtying on all vector FP (`OPFVV`/`OPFVF`) instructions, decoupled `sstatus.VS` dirtying from vector stores (`vse*`/`vs1r.v`), hardwired `mepc[0] = 0` (`IALIGN = 16`), implemented Priv Spec 3.1.9 `mip.SEIP = seip_q | irq_seip_i` without sticky-latching hardware `irq_seip_i`, and ensured `wfi` wakes whenever `(mip & mie) != 0` regardless of `MIE/SIE`.
  4. `mcu_mmu_wrap.sv`: Fixed `satp_write_i` ASID comparison against the new incoming `satp.ASID` (restoring cross-ASID `mosaic_tlb` retention) and enforced both R and W PMP permission checks on AMO accesses.

---

## 4. Microarchitectural Performance Optimization Ledger (Before vs. After)

To eliminate real measured pipeline bubbles on strictly in-order 1.5-issue execution while maintaining `0` latches, `0` RF BSRAMs, and `R01 == 0`, v5.8 implements three targeted RTL optimizations (`Opt A`, `Opt B`, `Opt C`):

- **Opt A (`mcu_chimera_fe.sv` — Nano v3.2 Branch Prediction):** Zero-mispredict direct `JAL` target redirect plus backward conditional branch BTFNT prediction (`g_br_pred_tkn = 1`), removing per-iteration loop flush stalls in `ebpf_v32`, `thumb2_v32`, and `wasm2_v32`.
- **Opt B (`mcu_vpu_128.sv` + `mcu_lsu_1p5.sv` + `mcu_core_top.sv` — VPU & VMEM Fast Path):** Eliminated `VST_MERGE -> VST_WB` dead bubble (`-1` cycle/VPU op), added `vl`-bounded early beat termination in `VST_EX_ALU`/`VST_EX_MUL`, added single-beat `fast64` `vle/vse` for 8B-aligned fractional-LMUL transfers, and added direct `CORE_FETCH -> CORE_EXEC` dispatch for back-to-back VPU/VMEM instructions avoiding `CORE_NPIPE` bounce.
- **Opt C (`mcu_mmu_wrap.sv` — MMU Latency & ASID Retention):** Zero-bubble `ARB_IDLE` direct `u_tlb` launch (`-1` cycle on every uITLB/uDTLB miss) plus real ASID TLB retention across `csrw satp`.

| Optimization / Workload | Baseline v5.7 (`a0a52c4b`) | Optimized v5.8 | Measured Improvement | Verification Scope |
| :--- | :---: | :---: | :---: | :--- |
| **Core Profiler: `VPU_PARTIAL_VL_8B` (Opt-B1..B4)** | `2,612` cyc | **`1,876` cyc** | **`-28.2%` (`1.39x`)** | Bit-exact core microarchitecture profiler (`5/5 ALL_OK=1`) |
| **Core Profiler: `EBPF_HOT_LOOP` (Opt-A BTFNT + UOC `JAL x0`)** | `1,346` cyc | **`1,096` cyc** | **`-18.6%` (`1.23x`)** | `252` warm UOC hits, bit-exact |
| **Core Profiler: `SV39_TLB_STRIDE` (Opt-C Direct `u_tlb`)** | `1,315` cyc | **`1,237` cyc** | **`-5.9%` (`1.06x`)** | Zero-bubble `ARB_IDLE` launch, bit-exact |
| **Core Profiler: `VPU_INT16_FIR` / `VPU_FP32_DOT` (Opt-B1/B4)** | `375` / `783` cyc | **`366` / `767` cyc** | **`-2.4%` / `-2.0%`** | Bit-exact core microarchitecture profiler |
| **Suite A: `INT16_FIR_16tap_64s` (`2,048` ops, `789` instret)** | `9,018` cyc (`0.2271` ops/c) | **`7,989` cyc (`0.2564` ops/c)** | **`-11.41%` cyc (`+12.88%` throughput)** | Identical `instret`, includes unaligned `vle16` (`w15_v58_master_signoff.json`) |
| **Suite A: `FP32_SoftmaxPrep_Dot_64e` (`576` FLOPs, `364` instret)** | `3,166` cyc (`0.1819` flops/c) | **`2,905` cyc (`0.1983` flops/c)** | **`-8.24%` cyc (`+8.98%` throughput)** | Identical `instret`, bit-exact (`w15_v58_master_signoff.json`) |
| **Suite A: `INT8_GEMV_64x32_ReLU` (`4,160` ops, `819` instret)** | `6,896` cyc (`0.6032` ops/c) | **`6,486` cyc (`0.6414` ops/c)** | **`-5.95%` cyc (`+6.32%` throughput)** | Identical `instret`, bit-exact (`w15_v58_master_signoff.json`) |
| **Suite A: 3-Kernel VPU Aggregate** | `19,080` cyc | **`17,380` cyc** | **`-8.91%` cyc (`+9.78%` throughput)** | Aggregate across identical-`instret` VPU DSP/TinyML kernels |
| **Suite A: `eBPF XDP 16-Frame Filter`** | `4,996` cyc (`IPC 0.3153`) | **`4,916` cyc (`IPC 0.3236`)** | **`-1.60%` cyc (`307.25` cyc/frame)** | `1,230` UOC hits; v5.8 TB added `+16` PMU check `instret` yet finished `80` cycles faster |
| **v5.7 Full Core Regression (`tb_w15_v57_full_core_uoc8k`)** | `67,015` cyc | **`66,968` cyc** | **`-47` cyc (`-0.07%`)** | `58/58 PASS`, `FP64_INSNS == 0` |

---

## 5. System Verification Receipts (`w15_v58_master_signoff.json`)

Receipt source: [`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/results/signoff/v58/w15_v58_master_signoff.json`](../products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/results/signoff/v58/w15_v58_master_signoff.json) (`status = PASS`, **`371/371` combined core+SoC checks PASS**, `0 FAIL`, `fp64_insns_detected_total = 0`).

| Verification Suite | Scope | Checks | Key Measured Receipts |
| :--- | :--- | :---: | :--- |
| **Suite A (`tb_w15_v58_edge_gateway_uoc8k`)** | Full `mcu_core_top` (`UOC_KB=8`): eBPF XDP + 128b VPU (INT8 GEMV / INT16 FIR / FP32 dot / `vwmacc` / `Zbc`) + Multi-ISA + Hook CAM + Extreme Storm | **`54/54 PASS`** | `123,494` cyc, `trace_hash = 0x091630d5cb6d487a`, `hw_fp64_insns_seen = 0`; Stage 4 IRQ storm `96` IRQs **`min=2 / avg=4.79 / p99=8 / max=8` cyc**, `64/64` M3 DMA+VPU snoops, `0` corruptions |
| **Suite B (`tb_w15_v58_soc_hyperpio`)** | Full `tang_console_138k_soc_top` + HyperPIO v2.1 (`10BASE-T`, `I2C` stretch, `UART->PLIC->eBPF->VPU->LCD`, `USB-LS`, `PINMASK` W1C) | **`30/30 PASS`** | `546,064` cyc, `fw_fp64_insns = 0`; `10BASE-T` FCS `0x57edb2de` (`0` jitter), I2C `37c` SCL stretch (`0` OD violations), closed-loop eBPF `0x102` -> VPU `668` -> ST7735S `64 B` + WS2812 `1` frame `0` timing errs, `0` deadlocks |
| **Suite C (`tb_w15_v58_linux_rt`)** | Full `tang_console_138k_soc_top` (`L2+DDR3`): `Sv39` high-half (`0xFFFFFFFF80000000`, 2M+4K+`Svpbmt=IO`) OpenSBI + Linux/RT-Linux (`PREEMPT_RT`), CLINT/PLIC/NS16550A, lazy `VS`, U-mode VPU + `ebpf_v32` + `wasm2_v32` | **`20/20 PASS`** | `2,002,576` cyc, `opensbi/linux_rt_fp64_insns = 0`, `MISA = 0x8000000000141127`; Timer wake (`32` samples): **`min=132 / avg=141 / p99=171 / max=171` cyc**; PLIC S-mode (`16` samples): **`min=44 / avg=50 / p99=62 / max=62` cyc**; `4,718` ASID UOC hits, `0` privilege escalations |
| **Core v5.8 Compliance & Adversarial Suite** | All privileged/VPU/SC/Zbc/Sv39/WFI/SEIP compliance checks | **`42/42` + `42/42`** | `42/42 PASS` on DEFAULT AND `42/42 PASS` on `GOWIN_FPGA_FIT` |
| **Zero-Regression Sweeps (`v32_nano` + v5.5/v5.6)** | `v32_nano all` (`6/6` suites), `v55` bare parity (`267/311c`), `P1-NEW-1` FPGA/ASIC, `40/40` native MMU/L1D, `v56` M3 DMA (`300` rounds) | **`267/267 PASS`** + **`0` Regressions** | `v32_nano` `267/267` (`full_core_uoc8k` `66,968c`, `FP64_INSNS=0`); `v55` `10/10` bare + `4/4+4/4` IF + `40/40` MMU/L1D; `v56` `4,989/4,989` snoops across `26,922` words `0` stale reads |

For complete protocol waveforms, pin-BFM details, and edge gateway telemetry, see [HYPERPIO_AND_EDGE_IOT_VERIFICATION.md](HYPERPIO_AND_EDGE_IOT_VERIFICATION.md).

---

## 6. Dual Formal Verification (`SymbiYosys` + `Lean 4`) & Governance

Receipt source: [`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/formal_w15_v58/receipts_w15_v58_formal.json`](../products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/formal_w15_v58/receipts_w15_v58_formal.json) (`overall_pass = true`) and [FORMAL_SBY_LEAN4_FRAMING_W15.md](FORMAL_SBY_LEAN4_FRAMING_W15.md).

- **`R01 == 0` Governance:** `isa_oracles.py --check-r01` PASS (`66` Chimera + `82` local RTL files, `0` violations).
- **Layer 1 `Lean 4.19.0` (`formal/lake_wingra_v58_lean/`):** **`51 / 51` theorems PASS**, `0` Mathlib, `0` `sorry`, `0` `ofReduceBool`/`bv_decide`, `#print axioms` strictly `['Classical.choice', 'Quot.sound', 'propext']` (`1` pure-kernel `0`-axiom theorem: `wcet_hook_inline_1_cycle`).
- **Layer 2 `SymbiYosys` Real-RTL (`verify/formal_w15_v58/` + Regressions):** **`100 / 100` SBY tasks PASS (`rc=0`)**, **`39` real-RTL mutants KILLED** (`29/29` new v5.8 tasks with `21/21` covers & `13/13` killed mutants + `71/71` existing W1.5 regression tasks across `11` `.sby` suites with `26` killed mutants). Caught and closed live RTL bug `w15_clint.sv:79-85` (`+0x0004` mixed-strobe `msip_q` aliasing).

---

## 7. Synthesis, Lint & FPGA Packaging Receipts

| Gate / Tool | Scope | Measured Result |
| :--- | :--- | :--- |
| **`verilator --lint-only -Wall`** | `6/6` SoC configs (incl. `GOWIN_FPGA_FIT`), `top_vcu1525_w15_v58`, `4` synced ASIC overrides + `tb_v51_asic_rf_wrap` | **`0` warnings / `0` errors** across all targets |
| **`slang --single-unit --std 1800-2017 -Werror`** | Full v5.8 Core + SoC (`DEFAULT` & `GOWIN_FPGA_FIT`), `top_vcu1525_w15_v58`, `tang_wb_interconnect`, ASIC overrides | **`0` warnings / `0` errors** (`0` waivers) |
| **Yosys `read_slang` + `synth_gowin -family gw5a`** | Full `tang_console_138k_soc_top` + new v5.8 peripherals (`DEFAULT` & `GOWIN_FPGA_FIT`) | **`0` latches (`$dlatch/$adlatch/$dlatchsr`), `0` `$div/$mod`, `0` GW5A RF BSRAMs**. New v5.8 peripherals total **`17,320` LUT1..4 (`12.5%` GW5AST-138B), `2,502` DFFs (`1.8%`), `4` `SPX9` BSRAM (`1.2%`)**: `tang_hyperpio_wb_bridge` (`14,837` LUT / `2,108` DFF / `4` SPX9 / `120` RAM16SDP4), `w15_clint` (`936`/`195`/`0`), `w15_plic` (`1,204`/`128`/`0`), `w15_ns16550_wb` (`343`/`71`/`2` RAM16SDP4) |
| **FPGA Board Packages & `pioasm` / `dtc`** | `fpga/tang_console_138k/` (`GW5AST-LV138B`) & `fpga/vcu1525_w15/` (`xcvu9p-fsgd2104-2L-e`, `C2` `4 GiB @ 2400 MT/s` DDR4 + 3-layer `SYSMONE4` `95/70/85 C`, 8-cycle sync-reset `BUFGCE` gate, `OVERTEMPSHUTDOWN Enable`, live MMIO `0x1005_0100..0x1005_0108`, PLIC ID `9`) | `7/7` `.pio` programs pass `pioasm.py --verify-wcet`; both `w15_v58_linux_rt.dts` & `w15_v58_tang138k_linux_rt.dts` compile via `dtc` with **`0` warnings** |

---

## 8. Inherited Physical Baselines & Future Work

- **Inherited Frozen Physical Baselines (Prior v5.5/v5.6 Track — NOT v5.8 Post-PnR Measurements):**
  - 55 nm `ICsprout55` ASIC PnR (`feat/w15-v5.5-gate4-ics55-pnr @ 83fed6e1`): `0` DRC violations, `63/63` ECOS hard SRAM macros, `9.27 mm^2` die, `86.84 MHz` TT reg2reg (`0` hold violations across 4 corners).
  - Sipeed Tang Console 138K (`GW5AST-LV138B`, `feat/w15-v5.5-gate3-fpga @ 1d128d6d`): live physical silicon `0` unrouted nets, `0.000 ns` Setup/Hold TNS.
  - Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`): live silicon verified `C2` `4 GiB @ 2400 MT/s` Bank 46/47 DDR4 (`CAL PASS`, `WNS = +0.479 ns`, `1.41%` LUTs, `3.567 W`, `31.9 - 32.1 C`) and reusable PCIe Gen3 x4 + JTAG-AXI + `SYSMONE4` bench (`tools/vcu1525_pcie_bench/`).
- **Future Work (Next Physical Implementation Wave):** Full 55 nm `ICsprout55` OpenROAD PnR/4-corner STA on v5.8 `mcu_core_top` + `HyperPIO` + `linux_soc`, physical Gowin EDA bitstream programming on Tang Console 138K, and live VCU1525 `C2` DDR4 Linux/RT-Linux hardware boot using `fpga/vcu1525_w15/`.

## 9. Related Documentation

- [docs/HYPERPIO_AND_EDGE_IOT_VERIFICATION.md](HYPERPIO_AND_EDGE_IOT_VERIFICATION.md)
- [docs/FORMAL_SBY_LEAN4_FRAMING_W15.md](FORMAL_SBY_LEAN4_FRAMING_W15.md)
- [docs/DIRECTORY_ORGANIZATION_W15.md](DIRECTORY_ORGANIZATION_W15.md)
- [docs/ARCHITECTURE_W15_V57.md](ARCHITECTURE_W15_V57.md)
- [products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/README.md](../products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/README.md)
