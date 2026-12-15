// SPDX-License-Identifier: Apache-2.0
// Self-contained privilege and CSR constants for Tang Console 138K W1.5 v5.5 Bench
// (Satisfies canonical rtl/core/mosaic_pmp.sv include with zero edits to root rtl/core/.)
`ifndef MOSAIC_CSR_PKG_SV_
`define MOSAIC_CSR_PKG_SV_

package mosaic_csr_pkg;
  /* verilator lint_off UNUSEDPARAM */
  /* verilator lint_off UNUSEDSIGNAL */
  localparam logic [1:0] MOSAIC_PRIV_U     = 2'd0;
  localparam logic [1:0] MOSAIC_PRIV_S     = 2'd1;
  localparam logic [1:0] MOSAIC_PRIV_H     = 2'd2;
  localparam logic [1:0] MOSAIC_PRIV_M     = 2'd3;

  localparam logic       MOSAIC_CSR_HAS_S  = 1'b1;
  localparam logic       MOSAIC_CSR_HAS_U  = 1'b1;
  localparam logic       MOSAIC_CSR_HAS_H  = 1'b0;
  localparam logic [1:0] MOSAIC_PRIV_LEAST = 2'd0;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_csr_pkg

`endif // MOSAIC_CSR_PKG_SV_
