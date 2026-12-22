# Lake Wingra v5.8 HyperPIO v2.1 Integration, Edge-IoT & Linux-RT Verification Report

This document details the native Wishbone integration of **HyperPIO v2.1** into the `Lake Wingra` v5.8 SoC, the self-contained `pioasm` microcode pipeline, wire-level protocol co-simulation (`Suite B`), complex Multi-ISA + 128-bit VPU Edge-IoT Gateway stress verification (`Suite A`), and `Sv39` Linux / RT-Linux (`PREEMPT_RT`) system verification (`Suite C`).

---

## 1. HyperPIO v2.1 Native Wishbone Integration

### 1.1 Architectural Motivation & Bridge Design

In standalone ASIC form, `HyperPIO-TT v2.1` connects to an external host over 4-wire SPI. Inside `Lake Wingra` v5.8, `tang_hyperpio_wb_bridge.sv` replaces SPI serialization with a direct native Wishbone B4 MMIO slave mapped at **`0x1006_0000 .. 0x1006_0FFF`** driving `pio_core.sv`'s 32-bit `csr_req_t` / `csr_rsp_t` bus directly:

- **Zero SPI Serialization Overhead:** Single-transaction CPU loads of `64 x 24b` IMEM (`+0x400..+0x4FC`) and `256 x 32b` DMEM (`+0x800..+0xBFC`), plus immediate TX/RX FIFO streaming (`> 30x` higher control-plane bandwidth vs external SPI).
- **2-Cycle Portable DMEM Handshake & Readback:** `pio_core` is instantiated with `.IMEM_RD_EN(1'b1)` and `.CFG_SHADOW_RD_EN(1'b1)`, backed by `tech_sram_sp_portable.sv` (portable synchronous 1P `256 x 16` SRAM cleanly inferring FPGA Block RAM or ASIC hard SRAM). The bridge strictly waits for `csr_rsp_o.ready` before asserting `wb_ack_o` and cleanly drops aborted transactions if `!wb_cyc_i`.
- **Hardware Pin & Reset Safety:** Deterministic power-on / soft reset forces `hpio_uio_oe_o == 8'h00`, `hpio_uio_out_o == 8'h00`, and `hpio_uo_out_o == 8'h00`. Hardware open-drain mode (`OPEN_DRAIN` / `BR_CTRL[1]`) guarantees **`(hpio_uio_oe_o & hpio_uio_out_o) == 8'h00`** unconditionally.
- **Sticky W1C Bridge Interrupts (`+0xF00..+0xF1C`):**
  - `+0xF00` `BR_ID = 0x4850_5742` (`"HPWB"`)
  - `+0xF04` `BR_CTRL`: `[0]` `soft_rst`, `[1]` `od_force_all`, `[2]` `irq_glob_en` (reset `1`)
  - `+0xF08` `BR_IRQ_STAT` (sticky W1C): `[0]` `core_irq0`, `[1]` `core_irq1`, `[2]` `pin_conflict`, `[5:3]` `sm0..2 rx_not_empty` (simultaneous hardware set + software W1C clear never loses a new edge)
  - `+0xF0C` `BR_IRQ_EN` (reset `6'h00`; `BR_CTRL[2]` `irq_glob_en` resets to `1'b1` passing `core_irq[0/1]` directly to `pio_irq0_o`/`pio_irq1_o`, while `BR_IRQ_EN` opts in bridge sticky W1C IRQ bits)
  - `+0xF10` `BR_PIN_STAT` (`{uo_out, ui_in, uio_oe, uio_in}`)

```mermaid
flowchart LR
    CPU["mcu_core_top\n(Sv39 Svpbmt=IO)"] -->|"Wishbone B4\n0x1006_0000..0FFF"| BR["tang_hyperpio_wb_bridge.sv\ncsr_req/rsp 2c DMEM Handshake\nSticky W1C BR_IRQ_STAT + OD Force"]
    BR <--> CORE["pio_core.sv (HyperPIO v2.1)\nSM0 > SM1 > SM2 Fixed Priority\n64x24b Zero-Bubble IMEM + 1 KiB DMEM\n8-Poly CRC + Diff-NRZI / Manchester"]
    CORE -->|"core_irq[0..1]\npin_conflict"| BR
    BR -->|"PLIC ID 2 (IRQ0)\nPLIC ID 3 (IRQ1)"| PLIC["w15_plic.sv"]
    CORE <--> PINS["SoC Pins\nhpio_ui_in[7:0], hpio_uo_out[7:0]\nhpio_uio_in/out/oe[7:0]"]
```

### 1.2 Self-Contained `pioasm` Firmware Pipeline (`tools/hyperpio/`)

All HyperPIO protocol programs and assembler scripts are vendored cleanly under `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/tools/hyperpio/`:

- `tools/hyperpio/pioasm.py`: Assembles `.pio` microcode sources into 24-bit instruction words and supports `--verify-wcet` static worst-case timing/jitter checking.
- `tools/hyperpio/programs/`: Vendored real protocol microcode (`uart_8n1_fullduplex.pio`, `i2c_master_stretch.pio`, `eth_10baset_tx.pio`, `usb_ls_packet.pio`, plus SPI/SWD/QSPI programs).
- `rtl/periph/hyperpio/NOTICE.md`: Preserves upstream Apache-2.0 attribution and licensing cleanly.

---

## 2. Suite B — Full SoC + HyperPIO v2.1 Wire-Level Co-Simulation

Testbench: `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/v58_hyperpio_co/tb_w15_v58_soc_hyperpio.cpp` instantiating the real full `tang_console_138k_soc_top` RTL.

### 2.1 End-to-End Closed-Loop Dataflow

```mermaid
sequenceDiagram
    participant BFM as External Pin BFM
    participant HPIO as HyperPIO v2.1 (SM0..2)
    participant PLIC as w15_plic (ID 2/3)
    participant CPU as Lake Wingra v5.8 (eBPF + 128b VPU)
    participant OUT as ST7735S LCD / WS2812 / NS16550A

    CPU->>HPIO: Assemble via pioasm.py & load IMEM/DMEM over Wishbone
    BFM->>HPIO: Drive wire-level UART RX frame on hpio_ui_in / uio_in
    HPIO->>PLIC: Assert hpio_irq0 (RX FIFO ready)
    PLIC->>CPU: Raise MEIP / SEIP -> atomic Claim ID 2
    CPU->>HPIO: Read payload from HyperPIO RXF (+0x11C)
    CPU->>CPU: Run ebpf_v32 XDP filter -> 128-bit VPU DSP kernel
    CPU->>OUT: Emit telemetry to NS16550A + ST7735S LCD + WS2812
    CPU->>PLIC: Write Complete ID 2
```

### 2.2 Suite B Measured Receipts (`30 / 30 PASS`, `546,064` Cycles, `FW_FP64_INSNS = 0`)

Receipt source: [`products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/results/signoff/v58/w15_v58_master_signoff.json`](../products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/results/signoff/v58/w15_v58_master_signoff.json) (`CLK_HZ = 12.5 MHz`, `USE_ONCHIP_MAIN_SRAM = 1`, `MAIN_SRAM_KB = 64`, `UOC_KB = 8`, `MMU_EN = 1`, `PMP_EN = 1`, `L1D_CACHE_EN = 1`, `EXT_DMA_EN = 1`).

| Scenario | Protocol / Subsystem | Measured Result | Key Wire-Level & Bus Assertions |
| :--- | :--- | :---: | :--- |
| **B1: `eth_10baset_tx.pio`** | IEEE 802.3 `10BASE-T` Manchester TX + HW `CRC-32-IEEE` FCS | **PASS** | `576` Manchester bits, Clause 14 NLP (`6` clks), `TP_IDL` (`16` clks), hardware FCS **`0x57edb2de`**, **`0` jitter errors** |
| **B2: `i2c_master_stretch.pio`** | I2C Master write + repeated-START read under `37`-cycle slave `SCL` clock-stretch | **PASS** | **`0` open-drain violations** (`(uio_oe & uio_out) == 0`), repeated-START read exact **`0xE7`**, NACK detection **`0x100`** |
| **B3: Closed-Loop Edge Gateway** | HyperPIO UART RX (`24 B`, `2%` baud drift) -> PLIC ID `2` (`12` IRQs) -> CPU ISR -> `ebpf_v32` (`CRC 0x462F6205`) -> `mcu_vpu_128` -> LCD/WS2812/NS16550A/GPIO | **PASS** | eBPF XDP result **`0x102`**, VPU DSP sum **`668`**, ST7735S SPI DMA **`64 B`** + PLIC ID `4`, WS2812 **`1` frame (`48` GRB bits, `0` timing errors)**, GPIO `0xA5`, XIP reads `20,925 B` |
| **B4: `usb_ls_packet.pio` + Conflict + Concurrency** | USB Low-Speed bit-stuff/CRC-16 + `PINMASK` W1C conflict (PLIC ID `3`) + concurrent USB-CDC (ID `5`) & GPIO button (ID `6`) | **PASS** | USB-LS bit-stuffing & CRC-16 PASS, `PINMASK` conflict W1C IRQ PASS, USB-CDC RX + GPIO IRQ PASS, **`0` bus errors or deadlocks** |

---

## 3. Suite A — Complex Multi-ISA + 128-bit VPU Edge-IoT Industrial Gateway & Corner Storm (`54 / 54 PASS`)

Testbench: `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/v58_edge_stress/tb_w15_v58_edge_gateway.cpp` on full `mcu_core_top` (`CHIMERA_V32_NANO_EN=1, UOC_KB=8, MMU_EN=1, PMP_EN=1, L1D_CACHE_EN=1`). Combined result: **`54 / 54 PASS, 0 FAIL`**, `123,494` cycles, `trace_hash = 0x091630d5cb6d487a`, **`hw_fp64_insns_seen = 0`**.

| Stage | Workload & Architectural Stress | Measured Checks | Cycles / Throughput / Latency | Golden Integrity & Hash |
| :--- | :--- | :---: | :---: | :--- |
| **Stage 1: eBPF XDP Filter** | `ebpf_v32` 16-frame UDP/telemetry filter (`LD_IMM64`, `ALU32`, `BPF_ATOMIC AMOADD.D`, signed `[R10-8]` `I08`) | **`8/8 PASS`** | Stage `19,239c`; 16-frame kernel **`4,916c`** (`307.25` cyc/frame, `1,591` instret, `IPC 0.3236`, `1,230` UOC hits; `-1.60%` vs v5.7 `4,996c`) | `0x727220ce55e69412`, `0` mismatches |
| **Stage 2: 128-bit VPU TinyML/DSP + `Zbc`** | INT8 `64x32` GEMV+ReLU (`4,160` ops), INT16 16-tap FIR (`2,048` ops, unaligned `vle16`), FP32 Softmax-Prep+Dot (`576` FLOPs), `vwmacc.vv` (`8/8` + `4/4`), `Zbc` (`clmul/h/r`), `VS=Off` & `SEW=64` FP64 traps | **`15/15 PASS`** | Stage `18,154c`: GEMV **`6,486c`** (`0.6414` ops/c, `-5.95%`), FIR **`7,989c`** (`0.2564` ops/c, `-11.41%`), FP32 **`2,905c`** (`0.1983` flops/c, `-8.24%`); 3-kernel aggregate **`-8.91%` cyc (`+9.78%` throughput)** | `0xf48e2c4ccf93fc6a`, `SEW=64` FP64 trapped `mcause=2` with VRF preserved |
| **Stage 3: Multi-ISA + Hook CAM + 4-CSR Preempt** | Concurrent `thumb2_v32` (`132`) + `wasm2_v32` (10-deep ToS, `102`) + `mpy_v6_v32` (`TAG_CFG` + `SOFT_FP64_BAILOUT`) + `quickjs_bc_v32` (`INT32_MAX+1` bailout + `Shape Micro-IC` hit) + `rv64_errata_patch_v32` (Hook 0 `DIVW` `minstret+1`, Hook 1 `0xAAAD`) | **`16/16 PASS`** | Stage `32,121c`, `3` async preempt IRQs across 4-CSR FreeRTOS context switches | `0x5e0790b9b3efe830`, **`0` state corruptions** |
| **Stage 4: Extreme Reliability Storm** | `32` rounds `M3` Write-DMA during VPU `vle`/`vse` + `32`-page `Sv39` TLB thrash (`4` demand page faults) + `I08` signed/unsigned (`mcause=20`) & `SP_BOUND` (`mcause=24`) attacks + slow XIP (`wait=4,6,8`) + `96` randomized IRQs | **`14/14 PASS`** (+ `1/1` FP64=0 summary) | Stage `53,980c`; **`96` IRQs: `min=2 / avg=4.7917 / p99=8 / max=8` cyc** (deterministic `<= 8c`), **`64/64`** M3 snoops accepted | `0x0d34ed6a938bf7a7`, **`0` stale reads, `0` corruptions, stack canary intact** |

---

## 4. Suite C — `Sv39` Linux / RT-Linux (`PREEMPT_RT`) Boot, Preemption & Container Suite (`20 / 20 PASS`)

Testbench: `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/verify/v58_linux_rt/tb_w15_v58_linux_rt.cpp` on full `tang_console_138k_soc_top` (`USE_ONCHIP_MAIN_SRAM = 0`, L2+DDR3) executing `-mabi=lp64` (`opensbi_fp64_insns = 0`, `linux_rt_fp64_insns = 0`) OpenSBI-style M-mode firmware + S-mode kernel mapped at canonical high-half VA (`0xFFFF_FFFF_8000_0000`) via `Sv39` (`4 KiB` + `2 MiB` megapage) with `Svpbmt = IO` MMIO mappings. Combined result: **`20 / 20 PASS, 0 FAIL`**, `2,002,576` cycles.

| Verification Check | Coverage | Measured Result |
| :--- | :--- | :--- |
| **OpenSBI + High-Half `Sv39` Boot** | `MISA = 0x8000000000141127`, `M -> S` `medeleg`/`mideleg`, `sret`, `wfi` wake with `SIE=0`, `rdtime`/`mcounteren`/`scounteren`, `4 KiB + 2 MiB` megapages, `Svpbmt = IO`, `NS16550A` earlycon | **PASS** (`0` FP64 insns in OpenSBI & S-mode kernel) |
| **PLIC Priority Preemption & `Zalrsc` Coherence** | Context 1 nested preemption (PLIC ID `2` prio `6` preempts ID `1` prio `2`); high-half `LR/SC` spinlock cleared on trap & live `M3` Write-DMA snoop (`0xdeadbeefcafebabe`, `1` snoop); failed `SC` on RO/unmapped page raises `scause = 15` | **PASS** (`[P0-CORE-SC-FAULT]` verified closed) |
| **Security & Context Gates** | `sstatus.VS` clean preservation on vector stores (`vse*`/`vs1r.v`), `mstatus.FS == Off` VFP trap, U-mode `0x805..0x808` sandbox isolation (`5/5` trapped `scause = 2`) | **PASS** (`0` privilege escalations) |
| **`PREEMPT_RT` Threaded-IRQ & Timer Wake Latency + Concurrent U-Mode Containers** | Concurrent U-mode `ASID=1` 128b VPU (`16/16` lazy `VS` rounds), `ASID=2` `ebpf_v32` (`16/16`, `r0 = 650`, **`4,718` ASID UOC hits**), `ASID=3` `wasm2_v32` (`700`) | **Timer (`32` samples):** `min=132 / avg=141 / p99=171 / max=171` cyc (`2.64..3.42 us` @ 50 MHz / `1.32..1.71 us` @ 100 MHz)<br>**PLIC S-mode (`16` samples):** `min=44 / avg=50 / p99=62 / max=62` cyc (`0.88..1.24 us` @ 50 MHz / `0.44..0.62 us` @ 100 MHz) |
| **Zero-Regression Sweeps (`v32_nano` + v5.5/v5.6)** | `v32_nano all` (`6/6` suites), `v55` bare parity & native MMU/L1D, `v56` M3 DMA coherence | **`v32_nano` `267/267 PASS`** (`full_core_uoc8k` `66,968c`, `FP64_INSNS=0`); **`v55`** `10/10` bare (`267/311c`) + `4/4+4/4` IF + `40/40` native MMU/L1D; **`v56`** `300/300` rounds, `4,989/4,989` snoops, `26,922` words **`0` stale reads** (legacy v2 Chimera sub-checks transparently superseded by Nano v3.2) |

---

## 5. Reproducible Verification Commands

```bash
BENCH=products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench

# 1. Lint & Governance (6/6 Verilator -Wall, R01 == 0, pioasm WCET)
make -C "$BENCH" lint && make -C "$BENCH" r01

# 2. Run Suite A (Edge-IoT Multi-ISA + 128b VPU + Extreme Storm: 54/54 PASS)
make -C "$BENCH/verify/v58_edge_stress" run

# 3. Run Suite B (Full SoC + HyperPIO v2.1 Wire-Level Co-Sim: 30/30 PASS)
make -C "$BENCH/verify/v58_hyperpio_co" run

# 4. Run Suite C (Sv39 Linux / RT-Linux PREEMPT_RT + Lazy VPU + Chimera Containers: 20/20 PASS)
make -C "$BENCH/verify/v58_linux_rt" run

# 5. Re-run v5.7 Chimera-Nano v3.2 full regression (267/267 PASS)
make -C "$BENCH/verify/v32_nano" BUILD_ROOT=/tmp/v58_verif_sys/reg_v32_nano all

# 6. Run Dual Formal Verification (51/51 Lean 4 + 100/100 SymbiYosys)
python3 -B "$BENCH/verify/formal_w15_v58/run_w15_v58_formal.py"
```
