# HyperPIO v2.1 Vendored IP Notice

This directory (`rtl/periph/hyperpio/`) contains vendored RTL from **HyperPIO-TT v2.1** (`hyperpio-tt-asic`), licensed under the **Apache License, Version 2.0** (`SPDX-License-Identifier: Apache-2.0`).

## Vendored Source Modules

- `bus_pkg.sv`: Internal 32-bit CSR request/response packed struct package (`csr_req_t`, `csr_rsp_t`).
- `pio_core.sv`: 3-SM 24-bit cycle-accurate programmable I/O core (`IMEM_DEPTH=64`, `DMEM_WORDS=256`, `FIFO_DEPTH=4`, 8-polynomial hardware CRC, USB Diff-NRZI + SE0, 10BASE-T Diff-Manchester, BITOP, hardware `PINMASK` conflict tracking). Local SoC adaptation: instantiates `tech_sram_sp_portable` in place of the PDK-specific IHP 130nm SRAM wrapper and exports `pin_conflict_o` (`conflict_q`) for bridge W1C IRQ wiring.
- `pio_fifo.sv`: First-Word-Fall-Through 4-deep FIFO with indexed `RFGET`/`RFPUT` access.
- `pio_sm.sv`: `pio_sm_state`, `pio_sm_exec`, and `pio_sm` 24-bit execution datapath and fractional clock divider.
- `tech_cdc_sync.sv`: Multi-stage CDC synchronizer for asynchronous external I/O pins.
- `tech_icg.sv`: Technology-portable integrated clock gate wrapper.

## Lake Wingra v5.8 Integration Modules

- `tech_sram_sp_portable.sv`: Portable synchronous single-port dual `256x16` (`256x32b`) byte-masked SRAM wrapper supporting FPGA Block RAM (Gowin GW5A BSRAM, Xilinx UltraScale+ RAMB18E2), generic ASIC synthesis, optional `HYPERPIO_ASIC_IHP130` dual `RM_IHPSG13_1P_256x16_c2_bm_bist` hard macros, and `FORMAL` sound over-approximation.
- `tang_hyperpio_wb_bridge.sv`: Zero-SPI-latency 64-bit Wishbone B4 MMIO slave bridge directly driving `pio_core`'s internal CSR bus with deterministic reset clamp (`uio_oe == 0`), hardware open-drain contention-freedom, and set-wins-over-W1C sticky IRQ status.
- Companion assembler and verified `.pio` protocol firmwares are archived in `tools/hyperpio/` (`pioasm.py` and `programs/*.pio`, `programs/*.json`).
