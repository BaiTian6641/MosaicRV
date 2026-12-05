// SPDX-License-Identifier: Apache-2.0
// AWS EC2 F2 HDK Custom Logic Defines for cl_mosaicrv (W4_STD_PROD)

`ifndef CL_MOSAICRV_DEFINES_VH
`define CL_MOSAICRV_DEFINES_VH

`define CL_NAME                 cl_mosaicrv
`define SYNTHESIS               1
`define W4_ENFORCE_SKU_GEOM     1
`define W4_DEFAULT_SKU_STD_PROD 1

// AWS F2 Shell interface enables (OCL 32b AXI4-Lite + DDR/HBM 512b AXI4)
`define SH_CL_DDR_PRESENT       1
`define SH_CL_OCL_PRESENT       1
`define FPGA_LESS_RST           1

// Default 256-cycle OCL watchdog (<2.05 us @ 125 MHz, <1.03 us @ 250 MHz, strictly <8 us)
`define CL_MOSAICRV_OCL_WDG_CYC 256

`endif
