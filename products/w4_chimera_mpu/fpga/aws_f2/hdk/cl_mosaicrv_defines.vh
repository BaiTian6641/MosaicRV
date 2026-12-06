// SPDX-License-Identifier: Apache-2.0
// AWS EC2 F2 HDK Custom Logic Defines for cl_mosaicrv

`ifndef CL_MOSAICRV_DEFINES_VH
`define CL_MOSAICRV_DEFINES_VH

`define CL_NAME                     cl_mosaicrv
`define SYNTHESIS                   1
`define W4_DEFAULT_SKU_STD_PROD     1

// AWS F2 Shell interface enables (OCL 32b AXI4-Lite + DMA PCIS 512b + DDR/HBM 512b)
`define SH_CL_OCL_PRESENT           1
`define SH_CL_DMA_PCIS_PRESENT      1
`define SH_CL_DDR_PRESENT           1
`define FPGA_LESS_RST               1

// Official AWS F2 Clock Group A Recipe A1: clk_main_a0 = 250.0 MHz (4.000 ns)
`define CL_MOSAICRV_CLK_RECIPE_A    A1
`define CL_MOSAICRV_CLK_MAIN_MHZ    250

// Programmable OCL hardware watchdog: default 256 cyc (1.024 us @ 250 MHz),
// hardware-clamped <= 1984 cyc (7.936 us @ 250 MHz, strictly <8.0 us / 2000 cyc)
`define CL_MOSAICRV_OCL_WDG_CYC     256
`define CL_MOSAICRV_OCL_WDG_MAX_CYC 1984

`endif
