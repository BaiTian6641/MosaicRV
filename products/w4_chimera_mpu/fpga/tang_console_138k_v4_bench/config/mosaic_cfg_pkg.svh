// SPDX-License-Identifier: Apache-2.0
// Self-contained configuration header for Tang Console 138K W1.5 v5.5 Bench
// (Satisfies canonical rtl/core/mosaic_{amo_alu,tlb,ptw,pmp}.sv includes with
//  zero edits to root rtl/core/.)
`ifndef MOSAIC_CFG_PKG_SV_
`define MOSAIC_CFG_PKG_SV_

package mosaic_cfg_pkg;
  /* verilator lint_off UNUSEDPARAM */
  localparam int unsigned MOSAIC_XLEN              = 64;
  localparam int unsigned MOSAIC_HARTS             = 1;
  localparam int unsigned MOSAIC_ARCH_INT_REGS     = 32;
  localparam logic [63:0] MOSAIC_RESET_VECTOR      = 64'h0000_0000_8000_0000;

  // W1.5 v5.5 Micro-MMU + PMP Geometry (matches canonical rtl/core/mosaic_pmp.sv)
  // GW5AST-138B FPGA-Fit: 4 PMP entries (full TOR/NA4/NAPOT/Lock/S/U/M); ASIC/non-FIT: 8 entries.
`ifdef GOWIN_FPGA_FIT
  localparam int unsigned MOSAIC_PMP_ENTRIES       = 4;
`else
  localparam int unsigned MOSAIC_PMP_ENTRIES       = 8;
`endif
  localparam int unsigned MOSAIC_PMP_GRAIN_BYTES   = 4;
  localparam int unsigned MOSAIC_PMP_G             = 0;
  localparam int unsigned MOSAIC_PMP_CFG_COUNT     = 1;
  localparam int unsigned MOSAIC_PMP_ENTRY_CFG_W   = (MOSAIC_PMP_ENTRIES > 0) ? (8 * MOSAIC_PMP_ENTRIES) : 1;
  localparam int unsigned MOSAIC_PMP_ENTRY_ADDR_W  = (MOSAIC_PMP_ENTRIES > 0) ? (64 * MOSAIC_PMP_ENTRIES) : 1;
  localparam logic [11:0] MOSAIC_PMPCFG_ADDR_BASE  = 12'h3A0;
  localparam logic [11:0] MOSAIC_PMPADDR_ADDR_BASE = 12'h3B0;
  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_cfg_pkg

`endif // MOSAIC_CFG_PKG_SV_
