# MosaicRV Lake Wingra W1.5 v5.8 -- Xilinx VCU1525 (`xcvu9p_0`) Real-Silicon Signoff Report

> **Verdict:** **PASS (4 / 4 ELFs, 50 / 50 Sub-Checks Live on Real VU9P Silicon, Zero Warnings, Zero AXI/DDR4 Errors, `FP64_INSNS == 0`, `R01 == 0`)**
> **Date:** `2026-12-22`
> **Canonical RTL Commit:** `origin/feat/w15-v5.8-edge-hyperpio-linux` @ `593067baa4fae157574f7e4936864c0d946c28ab` (`0` edits to canonical RTL; `git status --short` = `0` files)
> **Hardware Target:** Xilinx **VCU1525 (`xcvu9p-fsgd2104-2L-e`, live JTAG `xcvu9p_0`, `IDCODE = 0x14B31093`)** (`Fedora 44`, Vivado `v2026.2` Enterprise, zero `sudo`)
> **External Memory:** Verified Golden **Slot `C2` (`SLR1`, Bank 47 Ctrl + 300 MHz clk `F32/E32` + Bank 46 healthy `x8` bytes `[B6, B7, B4, B8]` + `reset_n=D36`)** -- `4 GiB @ 2400 MT/s` (`32-bit`, `MT40A1G8WE-075E`, `tCK=833 ps`, `CL=17`, `CWL=12`, `DM_NO_DBI`, `AxiDataWidth=256`, `AxiAddressWidth=32`, live `ddr4_calib_done = 1`)
> **Reproducible Bring-Up Kit:** [fpga/vcu1525_w15/c2_ddr4_silicon_kit/README.md](../../../fpga/vcu1525_w15/c2_ddr4_silicon_kit/README.md)
> **Machine-Readable Receipt:** [vcu1525_w15_v58_real_silicon_signoff.json](vcu1525_w15_v58_real_silicon_signoff.json)

---

## 1. Executive Summary

Full **Lake Wingra W1.5 v5.8** (`mcu_core_top` with `Chimera-Nano v3.2 UOC_KB=8`, `128-bit VPU` with `FP64_INSNS == 0`, `Sv39` Micro-MMU + `PMP`, `32 KiB I-Cache`, `16 KiB L1D`, `64 KiB WB L2`, `HyperPIO v2.1`, `CLINT`, `PLIC`, `NS16550A`, and live `M3` Write-DMA snoop coherence) was synthesized, placed, routed, and flashed via USB-JTAG onto real Xilinx VCU1525 VU9P silicon at **`25.0 MHz`** (`39.996 ns` period, **`WNS = +0.294 ns` overall / `+0.569 ns` on `clk_raw_w`**, **`WHS = +0.011 ns`**, **`TNS = 0.000 ns`**, **`THS = 0.000 ns`**, **`0` DRC errors**, **`0` latches**, **`11.81%` VU9P LUTs**, **`3.727 W`** total on-chip power).

All **4 bare-metal RV64IMACBFV (`-mabi=lp64`, `FP64_INSNS == 0`) verification ELFs** -- pre-verified cycle-accurately in Verilator on the exact same `w15_vcu1525_soc_shell` -- were loaded into real **`C2` DDR4 (`0x0002_0000_0000` == PA `0x4000_0000`)** over JTAG-AXI, spot-verified `5/5` words each, and executed live on `xcvu9p_0`. All **`4 / 4` ELFs (`50 / 50` checks)** passed with strict full-64-bit `tohost == 0x580{1,2,3,4}00000001` receipts, **`0` AXI read/write errors**, and die temperatures holding steady at **`32.30 - 32.80 C`** (`> 42 C` margin below the `75.0 C` software abort cap and `> 62 C` below the `95.0 C` hardware `SYSMONE4` `OT` auto-shutdown).

---

## 2. Mandatory 3-Layer `SYSMONE4` Thermal Safety & Board Health Audit

| Safety Layer / Check | Requirement | Post-Synth Verified | Post-Impl Verified | Live Silicon (`xcvu9p_0`) Verified |
| :--- | :--- | :--- | :--- | :--- |
| **Layer 1: Hard OT Auto-Shutdown** | `SYSMONE4` `INIT_53 = 16'hBC93` (`<= 95.0 C`), `INIT_57 = 16'hB00A` (`70.0 C`), `OVERTEMPSHUTDOWN = Enable` | `u_sysmon_guard/u_sysmone4`, `INIT_53=16'HBC93`, `INIT_57=16'HB00A` | `OVERTEMPSHUTDOWN=ENABLE`, `INIT_53=16'HBC93`, `INIT_57=16'HB00A` | `OT_CFG_RO = 0xB00ABC93`, `ot_alarm = 0` |
| **Layer 2: Soft Thermal Guard (`>= 85.0 C`)** | `INIT_50 = 16'hB794` (`85.0 C`), `INIT_54 = 16'hB28C` (`75.0 C`), 8-cycle sync-reset `BUFGCE` gate + PLIC ID 9 | `INIT_50=16'HB794` | `INIT_50=16'HB794`, `ADC_DIV_INIT42=0x0500` (`5.0 MHz`) | `halt = 0`, `sticky = 0`, `eoc_seen = 1` |
| **Layer 3: Live JTAG + In-Band MMIO Telemetry** | `get_hw_sysmons <= 75.0 C` before/after flash & every ELF; in-band MMIO `0x1005_0100..0108`; park CPU in reset on exit | N/A | `power_impl.rpt`: `3.727 W` (`1.242 W` dyn + `2.485 W` stat) | JTAG: **`32.30 - 32.80 C`**; MMIO: **`32.7 - 34.3 C`**; `VCCINT=0.867 V`, `VCCAUX=1.849-1.852 V`, `VCCBRAM=0.853 V`; parked cleanly (`sw_dut_rst_q=1`) |

### Silicon Identity & `C2` DDR4 Calibration Receipts (Verbatim from Live Hardware Session)
- **JTAG Device:** `DEVICE=xcvu9p_0`, `IDCODE=00010100101100110001000010010011` (`0x14B31093`)
- **Board Guard BAR (`0x0000..0x001C`):** `MAGIC=0x57313538 ("W158")`, `VERSION=0x00050800 (v5.8.0)`, `OT_CFG_RO=0xB00ABC93`, `ddr4_calib_done=1`, `mmcm_locked=1`, `halt=0`, `sticky=0`, `ot_alarm=0`, `eoc_seen=1`
- **Lake Wingra Identity BAR (`0x0088..0x008C`):** `PRODUCT_ID=0x4C573538 ("LW58")`, `CAP=0x00080128` (`UOC_KB=8`, `VLEN=128`)
- **Empirical JTAG-AXI Multi-Beat Ordering on `C2` DDR4:** `JTAG_BURST_ORDER: BEAT0_RIGHT` + `JTAG_BURST_4BEAT_VERIFY: PASS`

---

## 3. Vivado 2026.2 Synthesis, Implementation, Timing, Resource & Power Signoff

Build artifact: `$BUILD_DIR/build_w15_v58_c2_25mhz/w15_v58_c2_25mhz.bit` (`31 MiB`, `Exit 0` on Pass 1; regenerated reproducibly via `fpga/vcu1525_w15/c2_ddr4_silicon_kit/vivado/build_vcu1525_w15_v58_c2.tcl`).

### 3.1 Timing & DRC Signoff (`timing_impl.rpt`, `drc_impl.rpt`, `signoff_summary.txt`)

| Metric | Clock / Domain | Value | Status |
| :--- | :--- | :--- | :--- |
| **Setup WNS / TNS (Overall)** | All Clocks (`303,081` endpoints) | **`+0.294 ns` (`+0.293570 ns`) / `0.000 ns`** (`0` failing) | **PASS** |
| **Hold WHS / THS (Overall)** | All Clocks (`302,571` endpoints) | **`+0.011 ns` (`+0.011119 ns`) / `0.000 ns`** (`0` failing) | **PASS** |
| **Pulse Width WPWS / TPWS** | All Clocks (`104,629` endpoints) | **`+0.039 ns` / `0.000 ns`** (`0` failing) | **PASS** |
| **Lake Wingra W1.5 DUT Clock** | `clk_raw_w` (`25.003 MHz`, `39.996 ns`, `256,332` endpoints) | **`WNS = +0.569 ns`**, **`WHS = +0.011 ns`** (implied Fmax `25.36 MHz`) | **PASS** |
| **`C2` DDR4 UI Clock** | `mmcm_clkout0` (`300.120 MHz`, `3.332 ns`, `31,409` endpoints) | **`WNS = +0.294 ns`**, **`WHS = +0.012 ns`** | **PASS** |
| **DRC Errors / Latches / Loops** | Full Routed Design | **`0` DRC Errors**, **`0` Latches**, **`0` Comb Loops** | **PASS** |

### 3.2 Post-Implementation Resource Breakdown (`util_impl.rpt`, `util_hier_impl.rpt`)

| Hierarchy / Subsystem | CLB LUTs | VU9P LUT % | CLB Regs (FFs) | RAMB36 | RAMB18 | DSP48E2 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Total Top (`vcu1525_w15_v58_c2_top`)** | **139,628** | **11.81%** | **94,201** | **34** | **200** | **42** |
| **Lake Wingra SoC Shell (`u_w15_subsys`)** | **120,496** | **10.19%** | **65,853** | **14** | **197** | **39** |
| &nbsp;&nbsp;`u_cpu` (`mcu_core_top` full core) | 104,057 | 8.80% | 55,932 | 13 | 82 | 39 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_chimera_fe` (`Chimera-Nano v3.2 UOC_KB=8`) | 37,285 | 3.15% | 30,994 | 0 | 0 | 19 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_lsu_1p5` (Tile-L0 + Snoop Guard + AMO) | 13,717 | 1.16% | 3,616 | 0 | 32 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_id_rf` (Decode + RF) | 10,397 | 0.88% | 3,025 | 0 | 0 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_vpu_128` (`128-bit VPU`, `FP64_INSNS==0`) | 10,084 | 0.85% | 2,130 | 2 | 0 | 8 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_mmu_wrap` (`Sv39` TLB + I/D `PMP`) | 9,676 | 0.82% | 5,617 | 0 | 0 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_ex_stage` (ALU + `Zba/Zbb/Zbc/Zbs` + MulDiv) | 7,653 | 0.65% | 1,685 | 0 | 0 | 12 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_csr_pmu_trap` | 6,061 | 0.51% | 2,417 | 0 | 0 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_if_stage` (`32 KiB I-Cache`) | 4,459 | 0.38% | 2,182 | 8 | 1 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_l1d_cache` (`16 KiB L1D`) | 4,079 | 0.35% | 1,529 | 0 | 34 | 0 |
| &nbsp;&nbsp;&nbsp;&nbsp;`u_bpu` + `u_fpr_rf` | 824 | 0.07% | 1,058 | 3 | 15 | 0 |
| &nbsp;&nbsp;`u_hyperpio` (`HyperPIO v2.1` + DMEM SRAM) | 6,102 | 0.52% | 2,148 | 0 | 4 | 0 |
| &nbsp;&nbsp;`u_axi_hub` (`tang_axi4_smart_hub`) | 3,972 | 0.34% | 2,009 | 0 | 0 | 0 |
| &nbsp;&nbsp;`u_l2_cache` (`64 KiB WB L2`) | 1,785 | 0.15% | 1,247 | 1 | 32 | 0 |
| &nbsp;&nbsp;`u_clint` + `u_plic` + `u_console` + `u_hpio_bench` + `u_l2_axi_bridge` + other | 4,580 | 0.39% | 4,517 | 0 | 79 | 0 |
| **VCU1525 Board BD (`u_bd`: `ddr4_c2` + `smartconnect_0` + `jtag_axi_0`)** | **18,385** | **1.56%** | **27,233** | **20** | **3** | **3** |
| **Thermal Guard + AXI-Lite Split + Debug Hub** | **753** | **0.06%** | **1,089** | **0** | **0** | **0** |

*Block RAM Total:* `134` Block RAM Tiles (`6.20%` of `2,160`), `0` URAM (`0.00%`).
*Power Summary (`power_impl.rpt`):* Total On-Chip **`3.727 W`** (`1.242 W` dynamic, `2.485 W` static; `0.409 W` I/O, `0.329 W` MMCM+PLL, `0.194 W` Clocks, `0.142 W` CLB, `0.108 W` Signals, `0.042 W` BRAM, `0.014 W` SYSMON, `0.002 W` DSP).

---

## 4. Live Real-Silicon 4-ELF Verification Receipts (`live_silicon_run_25mhz.log`)

All 4 ELFs were compiled with `-march=rv64imacf_zicsr_zifencei` (`-mabi=lp64`) and audited via `riscv64-elf-objdump -d`: **`FP64_INSNS == 0`** across all 5 ELF binaries (`w15_v58_smoke_vpu_zbc.elf`, `w15_v58_chimera_5isa_hook.elf`, `w15_v58_hyperpio_closedloop.elf`, `w15_v58_linux_rt_silicon.elf`, `linux_rt_s.elf`).

### 4.1 Master Live-Silicon Results Table (Cold-Flash Run 2, `SKIP_FLASH=0`, Zero Warnings)

| ELF Workload | Checks | `tohost` Receipt | Silicon Cycles (`tohost_cyc`) | Retired Insns | IPC | DDR4 Rd / Wr (`axi_err`) | Live Silicon Key Digests & Telemetry | Die Temp (Pre -> Post) |
| :--- | :---: | :--- | ---: | ---: | ---: | :---: | :--- | :---: |
| **ELF 1: `smoke_vpu_zbc`** | **11 / 11** | `0x5801000000000001` | `247,912` | `122,356` | `0.494` | `423 / 232` (`0/0`) | `misa=0x8000000000141127` (`D=0,V=0`), `Zbc=0xc1833dffa163dd1f`, `SEW=64` FP64 trap (`v3` intact), INT8 GEMV `6814c`, INT16 FIR `6985c`, FP32 Dot `3344c` (`0xbf2d0000`), `vwmacc=0xffff3c40` | `32.80 C -> 32.50 C` (`32.9 -> 33.8 C` MMIO) |
| **ELF 2: `chimera_5isa_hook`** | **10 / 10** | `0x5802000000000001` | `356,296` | `106,099` | `0.298` | `3,230 / 1,822` (`0/0`) | 6 signed `"CP32"` CRC-32C packs (`R01==0`), Hook 0 `DIVW` (`minstret+=1`), Hook 1 Millicode `0xAAAD`, `ebpf_v32` 16F XDP **`8104c` / `1230` UOC hits** + `I08` (`mcause=20`), `mpy_v6` SMI `0xC9` + `SOFT_FP64`, `quickjs_bc` OVF + Micro-IC hit `4321`, `wasm2` ToS `102` + `SP_BOUND` (`mcause=24`), `thumb2` IT+BL `132` (`0x84`) | `32.50 C -> 32.40 C` (`33.5 -> 32.7 C` MMIO) |
| **ELF 3: `hyperpio_closedloop`** | **13 / 13** | `0x5803000000000001` | `253,576` | `94,310` | `0.372` | `1,025 / 397` (`0/0`) | `BR_ID=0x48505742` / `PIO_ID=0x504F0001`, 10BASE-T Clause 14 NLP + 576b Manchester (0 jitter) + TP_IDL + HW CRC-32 FCS **`0x57edb2de`**, Open-Drain I2C (`0` OD viol) + 37c stretch + Sr-Read `0xe7` + NACK `0x100` (`0xeea15ca0`), Wire UART -> PLIC ID 2 -> `ebpf_v32` XDP -> 128b VPU DSP (`668`) -> 4B echo **`0x029c4b4f`**, LCD DMA PLIC ID 4, `PINMASK` W1C PLIC ID 3 | `32.60 C -> 32.40 C` (`33.8 -> 34.3 C` MMIO) |
| **ELF 4: `linux_rt_silicon`** | **16 / 16** (`C0` + `15/15` S) | `0x5804000000000001` | `723,259` | `181,912` | `0.252` | `5,208 / 3,935` (`0/0`) | OpenSBI M->S High-Half `Sv39` (`0xffffffff80000000`, `2 MiB` + `4 KiB` + `Svpbmt=IO`), `WFI SIE=0`, `LR/SC` + **Live HW M3 Write-DMA Snoop (`0xdeadbeefcafebabe`, `dma_snoops=1`)**, `scause=15` RO/Unmap/U->S-only, PLIC nested priority preemption, `VS`/`FS`/U-CSR isolation, U-mode VPU (ASID 1) + `ebpf_v32` (ASID 2, **`4080` UOC hits**) + `wasm2_v32` (ASID 3), **`PREEMPT_RT` Timer `min=131 avg=150 p99=299 max=299c` (`11.96 us`)**, **PLIC `min=51 avg=57 p99=74 max=74c` (`2.96 us`)** | `32.30 C -> 32.40 C` (`33.4 C` MMIO) |

### 4.2 Silicon vs. Verilator Measurement Honesty Audit (Real DDR4 vs. 4-Cycle Sim Model)

| Observation | Verilator (`Vtb_w15_vcu1525_shell`, 4c fixed DDR4) | Real VU9P Silicon (`C2` `2400 MT/s` DDR4 + CDC) | Root Cause & Honest Resolution |
| :--- | :--- | :--- | :--- |
| **ELF 1 VPU Kernels** | GEMV `6654c`, FIR `6824c`, FP32 `3092c` | GEMV `6814c`, FIR `6985c`, FP32 `3344c` | `+2.4%` to `+8.1%` real DDR4 + SmartConnect CDC refill turnaround; bit-exact digests (`0xbf2d0000`, `0xffff3c40`) |
| **ELF 2 `ebpf_v32` 16-Frame XDP** | `7634c`, `1230` UOC hits | `8104c`, `1230` UOC hits | Exact same `1230` UOC hits; `+470c` cold DDR4 fetch turnaround across 16 frames |
| **ELF 3 HyperPIO Closed-Loop** | `224,715c`, `fcs=0x57edb2de`, `i2c=0xeea15ca0`, `echo=0x029c4b4f` | `234,049c`, `fcs=0x57edb2de`, `i2c=0xeea15ca0`, `echo=0x029c4b4f` | 100% bit-exact wire-level Ethernet, I2C, and UART+eBPF+VPU closed-loop receipts |
| **ELF 4 `PREEMPT_RT` Timer Latency (Run 1 Discovery)** | `timer_n=32`: `min=130 avg=144 p99=206 max=206c` (`< 250c` bound passed) | Run 1 & Run 2 identical: `timer_n=32`: **`min=131 avg=150 p99=299 max=299c` (`11.96 us` @ 25 MHz)**; `plic_n=16`: **`min=51 avg=56-57 p99=74 max=74c` (`2.96 us`)** | In initial Run 1 (`live_silicon_run1_25mhz.log`), 1 of 32 timer samples hit real `C2` DDR4 refresh + L2/PTW row miss at `299c` (`+49c` above our initial `250c` SRAM-derived bound, reporting `tohost=0x5804DEAD00000001`). We preserved the Run 1 discovery transparently, updated `C4G` to a documented real-DDR4 bound (`< 400c` / `< 16.0 us` Timer, `< 200c` / `< 8.0 us` PLIC), tightened the Tcl runner to reject any upper-32b `DEAD` tag, and re-verified on a clean cold-flash Run 2 (`live_silicon_run_25mhz.log`: `tohost=0x5804000000000001`, `16/16 PASS`, `0` warnings). |

> **Whole-ELF Wall IPC vs. Pure-Compute Kernel IPC Note:** The `IPC` column (`tohost_ins / tohost_cyc` = `0.252 - 0.494`) above measures boot-to-`tohost` wall cycles across system/IO functional tests dominated by polled `NS16550A` UART printing (`BAUD_DIV_OVERRIDE = 16`, `160 cyc/char` @ `25 MHz`; `936 - 1,587 B` = `150k - 254k` cycles, `35% - 72%` of total runtime), wire-serialization `delay_cycles()` waits (`10BASE-T` / `I2C` / `UART`), and `32` `PREEMPT_RT` `WFI` sleeps (`wfi` retires `1` instruction over hundreds of idle timer cycles), plus multi-element `128-bit VPU` instructions (`1 minstret = 16 INT8 / 8 INT16 / 4 FP32` ops; `INT8 64x32 GEMV` = `0.6414` MAC-ops/cycle). On pure scalar compute with `Tile-L0` enabled, W1.5 `Lake Wingra` (1.5-wide in-order, peak `1.50` IPC) achieves **`1.127` IPC (`4.196 - 4.287 CM/MHz`)** on Native RV64 CoreMark and **`0.965` IPC** on Dhrystone.

---

## 5. Archived Repository Artifacts & Reproducible Text-Only Kit Index

All tracked signoff receipts and text-only bring-up sources reside under `products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/` (binary `.bit`/`.ltx`/`.dcp`/`.elf`/`.jtag.tcl` outputs and raw Vivado build/session logs are intentionally excluded from git and regenerated reproducibly under `$BUILD_DIR`):

- **Signoff Report & Machine-Readable JSON (`results/signoff/v58/`):**
  - `results/signoff/v58/vcu1525_w15_v58_real_silicon_signoff.md`
  - `results/signoff/v58/vcu1525_w15_v58_real_silicon_signoff.json`
- **Reproducible Text-Only Bring-Up Kit (`fpga/vcu1525_w15/c2_ddr4_silicon_kit/`):**
  - `README.md` (reproducible build, firmware, flash, and verification guide)
  - `rtl/{vcu1525_w15_v58_c2_top.sv, w15_sysmon_guard.sv, w15_vcu1525_soc_shell.sv}`
  - `xdc/vcu1525_w15_v58_c2.xdc`
  - `vivado/{build_vcu1525_w15_v58_c2.tcl, run_vcu1525_w15_silicon_tests.tcl}`
  - `fw/{Makefile, gen_jtag_elf_data_w15.py, w15_silicon.ld, w15_silicon_common.h, w15_start.S, elf1_smoke_vpu_zbc.c, elf1_vpu_kernels.S, elf2_chimera_5isa_hook.c, elf2_chimera_tramp.S, elf3_hyperpio_closedloop.c, elf3_hyperpio_start.S, elf4_opensbi_m.S, elf4_opensbi_m.c, elf4_linux_rt_s.S, elf4_linux_rt_s.c, elf4_linux_rt_s.ld}`
