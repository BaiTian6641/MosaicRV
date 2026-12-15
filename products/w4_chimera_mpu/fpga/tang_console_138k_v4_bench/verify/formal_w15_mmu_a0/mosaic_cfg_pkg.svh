// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_mmu_a0/mosaic_cfg_pkg.svh -- Self-Contained Formal Config
// Header for W1.5 (Lake Wingra) v5.5 Gate 1 MMU Formal Suite (zero dependency
// on bench `config/` so Track A & Track B remain strictly decoupled).
// ============================================================================
`ifndef MOSAIC_CFG_PKG_SV_
`define MOSAIC_CFG_PKG_SV_

package mosaic_cfg_pkg;
  /* verilator lint_off UNUSEDPARAM */
  localparam int unsigned MOSAIC_XLEN          = 64;
  localparam int unsigned MOSAIC_HARTS         = 1;
  localparam int unsigned MOSAIC_ARCH_INT_REGS = 32;
  localparam logic [63:0] MOSAIC_RESET_VECTOR  = 64'h0000_0000_8000_0000;
  localparam int unsigned MOSAIC_PMP_ENTRIES   = 0;
  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_cfg_pkg

`endif // MOSAIC_CFG_PKG_SV_
