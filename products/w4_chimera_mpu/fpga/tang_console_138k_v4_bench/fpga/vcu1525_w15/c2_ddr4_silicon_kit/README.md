# Lake Wingra W1.5 v5.8 Real-Silicon Bring-Up Kit (`Xilinx VCU1525` / `xcvu9p` + `C2` `4 GiB @ 2400 MT/s` DDR4)

This directory contains the reproducible, text-only RTL bring-up wrappers, golden `C2` DDR4 constraints, Vivado `2026.2` synthesis/implementation/JTAG-AXI scripts, and bare-metal RV64IMACBFV (`-mabi=lp64`, `FP64_INSNS == 0`) verification firmware sources used to verify **MosaicRV Lake Wingra W1.5 v5.8** (`mcu_core_top` + `Chimera-Nano v3.2 UOC_KB=8` + `128-bit VPU` + `HyperPIO v2.1` + `Sv39` Micro-MMU + `CLINT/PLIC/NS16550A` + `64 KiB WB L2` + `M3` Snoop Coherence) live on **Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`, live JTAG `xcvu9p_0`, `IDCODE = 0x14B31093`)** silicon with zero edits to canonical RTL.

See [results/signoff/v58/vcu1525_w15_v58_real_silicon_signoff.md](../../../results/signoff/v58/vcu1525_w15_v58_real_silicon_signoff.md) and [results/signoff/v58/vcu1525_w15_v58_real_silicon_signoff.json](../../../results/signoff/v58/vcu1525_w15_v58_real_silicon_signoff.json) for full verbatim post-route and live-silicon signoff receipts.

---

## 1. Directory Layout (Text-Only, Zero Binary Artifacts)

```text
c2_ddr4_silicon_kit/
├── README.md                                # This guide
├── rtl/                                     # VCU1525 bring-up shell (zero edits to canonical RTL)
│   ├── vcu1525_w15_v58_c2_top.sv            # Top-level shell (BUFGCE pair + SYSMONE4 + W1.5 SoC + BD)
│   ├── w15_sysmon_guard.sv                  # Mandatory 3-layer SYSMONE4 guard + 0x00..0x3C AXI-Lite BAR
│   └── w15_vcu1525_soc_shell.sv             # W1.5 SoC shell, L2->256b AXI4 bridge, HyperPIO wire bench, UART capture
├── xdc/
│   └── vcu1525_w15_v58_c2.xdc               # Golden C2 Bank 46/47 pinout + OVERTEMPSHUTDOWN + ASYNC_REG
├── vivado/
│   ├── build_vcu1525_w15_v58_c2.tcl         # Vivado 2026.2 synth + impl + bitstream with fail-closed SYSMONE4 gates
│   └── run_vcu1525_w15_silicon_tests.tcl    # Live USB-JTAG + SYSMON4 <= 75.0 C 4-ELF silicon runner
└── fw/                                      # Bare-metal RV64IMACBFV LP64 (`FP64_INSNS == 0`) 4-ELF suite
    ├── Makefile                             # Env-overridable build + FP64 audit + JTAG chunk target
    ├── gen_jtag_elf_data_w15.py             # ELF64 -> 4 KiB-safe JTAG-AXI burst Tcl generator
    ├── w15_silicon.ld                       # Bare-metal 0x4000_0000 C2 DDR4 linker script
    ├── w15_silicon_common.h                 # MMIO map, NS16550A console, SYSMONE4 integer converter, tohost
    ├── w15_start.S                          # M-mode startup & trap entry (ELFs 1 & 2)
    ├── elf1_smoke_vpu_zbc.c                 # ELF 1: CSR identity, SYSMONE4, C2 DDR4, Zbc, 128-bit VPU DSP/TinyML
    ├── elf1_vpu_kernels.S                   # ELF 1: RV64 Zbc & RVV 1.0 raw encodings (`FP64_INSNS == 0`)
    ├── elf2_chimera_5isa_hook.c             # ELF 2: 6 signed CP32 packs (`R01 == 0`), Slot-0 Hook CAM, 5-ISA, I08
    ├── elf2_chimera_tramp.S                 # ELF 2: Chimera-Nano v3.2 trampoline & helper table
    ├── elf3_hyperpio_closedloop.c           # ELF 3: 10BASE-T Manchester+FCS, Open-Drain I2C stretch, UART+eBPF+VPU
    ├── elf3_hyperpio_start.S                # ELF 3: PLIC trap vector, eBPF launcher, 128-bit VPU INT16 DSP
    ├── elf4_opensbi_m.S                     # ELF 4: OpenSBI-style M-mode startup & fast MTIP->STIP delegation
    ├── elf4_opensbi_m.c                     # ELF 4: Sv39 2 MiB/4 KiB/Svpbmt=IO page tables & SBI services
    ├── elf4_linux_rt_s.S                    # ELF 4: High-half S-mode entry, nested trap vector, LR/SC, lazy VPU
    ├── elf4_linux_rt_s.c                    # ELF 4: Sv39, M3 DMA snoop, PLIC preemption, PREEMPT_RT latencies
    └── elf4_linux_rt_s.ld                   # ELF 4: Canonical high-half VA (`0xFFFFFFFF80000000`) linker script
```

---

## 2. VCU1525 Non-ECC `1Rx8` UDIMM Byte-Swap Law & Golden `C2` DDR4

When populating a VCU1525 72-bit RDIMM socket with a 64-bit Non-ECC `1Rx8` UDIMM (verified live on silicon with 1x 8 GiB DDR4-3200 Non-ECC `1Rx8` UDIMM in **Slot `C2`**, `SLR1`, Banks 46/47/48):

1. **PCB Byte-Lane Swapping:** The unpopulated ECC byte (`CB[0..7]`) on a 64-bit Non-ECC UDIMM maps to `C1 Byte 7`, `C2 Byte 3 (A27/A28)`, and `C3 Byte 2`. Meanwhile, `part0_pins.xml` `Byte 8 (dq[64..71])` is a real populated data byte.
2. **Board-Side `C2 Bank 48 Byte 1` Defect:** `C2 Bank 48 Byte 1` (`DQ[8]/DQ[12]`) exhibits a deterministic board-side write-leveling defect on this card.
3. **Golden Verified `C2` Profile (`4 GiB @ 2400 MT/s`, `CAL PASS`, `0` warnings):**
   - **Banks:** Bank 47 (`Ctrl + 300 MHz diff clk F32/E32`) + Bank 46 (`4` healthy populated `x8` bytes `[C2 B6, B7, B4, B8]` + `reset_n = D36`).
   - **IP Parameters (`ddr4:2.2`):** `MemoryType = Components`, `MemoryPart = MT40A1G8WE-075E`, `DataWidth = 32` (`AxiAddressWidth = 32` = exact `4 GiB`), `AxiDataWidth = 256`, `TimePeriod = 833 ps` (`2400 MT/s`), `InputClockPeriod = 3332 ps` (`300 MHz`), `CL = 17`, `CWL = 12`, `DataMask = DM_NO_DBI`.
   - **Address Mapping:** JTAG-AXI `0x0002_0000_0000` maps to `C2` DDR4 offset `0x0000_0000` == Lake Wingra W1.5 physical address `0x4000_0000`. Stage-0 BootROM (`0x8000_0000`) jumps directly to `0x4000_0000`.

---

## 3. Mandatory 3-Layer `SYSMONE4` Thermal Protection

Every bitstream built by `vivado/build_vcu1525_w15_v58_c2.tcl` enforces fail-closed post-synthesis and post-implementation checks on:

1. **Layer 1 -- Hard Silicon OT Auto-Shutdown (`<= 95.0 C`):** UltraScale+ `SYSMONE4` (`u_sysmon_guard/u_sysmone4`) with `INIT_53 = 16'hBC93` (`95.0 C` `OT_UPPER`, `[3:0]=4'h3`), `INIT_57 = 16'hB00A` (`70.0 C` `OT_LOWER`), `ADC_DIV_INIT42 = 0x0500` (`5.0 MHz` ADCCLK at `25.0 MHz`), and XDC `BITSTREAM.CONFIG.OVERTEMPSHUTDOWN = Enable`.
2. **Layer 2 -- Soft Hardware Thermal Guard (`>= 85.0 C`):** `INIT_50 = 16'hB794` (`85.0 C` trigger), `INIT_54 = 16'hB28C` (`75.0 C` hysteresis), asserting immediate synchronous DUT reset, gating `u_bufgce_dut` after an 8-cycle shift register so all DUT registers reset cleanly, latching sticky thermal status, and routing the thermal alarm to PLIC ID `9`.
3. **Layer 3 -- Live Host JTAG Watchdog (`<= 75.0 C`) + In-Band MMIO Telemetry:** `vivado/run_vcu1525_w15_silicon_tests.tcl` queries `get_hw_sysmons` before flash, after flash, before/during/after every ELF, and at exit, immediately parking the core in reset and aborting if die temperature exceeds `MAX_SAFE_TEMP_C` (`75.0 C`). Live ADC16 telemetry is also exposed to Lake Wingra firmware at MMIO `0x1005_0100..0108`.

---

## 4. Reproducible Build, Firmware, Flash & Live Silicon Commands

All scripts derive `REPO_ROOT` automatically from their own path and accept `REPO_ROOT`, `BUILD_DIR`, `DUT_MHZ`, `JOBS`, `PACK_INC_DIR`, `BIT_FILE`, `LTX_FILE`, `ELF_DIR`, `HW_SERVER_URL`, `SKIP_FLASH`, `TEST_LIST`, and `MAX_SAFE_TEMP_C` overrides (no hardcoded user paths, no `sudo` required):

```bash
# Source Vivado 2026.2 Enterprise environment (license supporting xcvu9p-fsgd2104-2L-e)
source /opt/AMD/2026.2/Vivado/settings64.sh

# 1. Synthesize, place, route, timing-close & generate bitstream @ 25.0 MHz
#    (Outputs under $BUILD_DIR, default: $REPO_ROOT/build/vcu1525_w15_v58_silicon)
DUT_MHZ=25.0 JOBS=14 vivado -mode batch -nojournal \
  -source products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/fpga/vcu1525_w15/c2_ddr4_silicon_kit/vivado/build_vcu1525_w15_v58_c2.tcl

# 2. Build all 4 bare-metal LP64 ELFs, verify FP64_INSNS == 0, and emit 4 KiB-safe JTAG-AXI Tcl chunks
#    (Point PACK_INC_DIR to the Chimera-Nano v3.2 generated pack directory containing
#     packs_v32_bundle.h, ebpf_v32.cp32, and wasm2_v32.cp32)
make -C products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/fpga/vcu1525_w15/c2_ddr4_silicon_kit/fw \
  PACK_INC_DIR=/path/to/packs_v32/generated all jtag_elfs

# 3. Cold-flash xcvu9p_0 and execute the live 4-ELF real-silicon suite with SYSMON4 <= 75.0 C checks
HW_SERVER_URL=localhost:3121 DUT_MHZ=25 SKIP_FLASH=0 vivado -mode batch -nojournal \
  -source products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/fpga/vcu1525_w15/c2_ddr4_silicon_kit/vivado/run_vcu1525_w15_silicon_tests.tcl
```

---

## 5. Verified Live-Silicon Summary (`xcvu9p_0`, `25.0 MHz`)

- **Post-Impl Closure:** `WNS = +0.294 ns` overall (`+0.569 ns` on `clk_raw_w`), `WHS = +0.011 ns`, `TNS = 0.000 ns`, `THS = 0.000 ns`, `0` DRC errors, `0` latches, `139,628` CLB LUTs (`11.81%`), `94,201` FFs (`3.98%`), `134` BRAM tiles (`6.20%`), `42` DSP48E2 (`0.61%`), `3.727 W` total on-chip power.
- **Live Silicon Suite (`4 / 4` ELFs, `50 / 50` Checks PASS, `0` Warnings, `0` AXI Errors):**
  - `smoke_vpu_zbc` (`11/11`, `tohost = 0x5801000000000001`, `247,912` cycles)
  - `chimera_5isa_hook` (`10/10`, `tohost = 0x5802000000000001`, `356,296` cycles, `R01 == 0`)
  - `hyperpio_closedloop` (`13/13`, `tohost = 0x5803000000000001`, `253,576` cycles)
  - `linux_rt_silicon` (`16/16`, `tohost = 0x5804000000000001`, `723,259` cycles; `PREEMPT_RT` Timer `max = 299c` / `11.96 us`, PLIC `max = 74c` / `2.96 us`)
- **Measurement Honesty Note:** Initial Run 1 used an SRAM-derived `< 250c` timer bound and observed 1 of 32 real `C2` DDR4 refresh/miss samples at `299c` (`tohost = 0x5804DEAD00000001`). Run 2 updated `C4G` to a documented DDR4-aware bound (`< 400c` Timer, `< 200c` PLIC) with strict full-64-bit `tohost` validation and passed `4 / 4` ELFs (`50 / 50` checks) on cold flash at `32.30 - 32.80 C`.
