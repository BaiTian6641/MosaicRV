// SPDX-License-Identifier: Apache-2.0
// Self-contained ID width header for Tang Console 138K Chimera-Nano Demo
// (Satisfies canonical rtl/core/mosaic_muldiv.sv include with zero repo edits.)
`ifndef MOSAIC_ID_PKG_SV_
`define MOSAIC_ID_PKG_SV_

package mosaic_id_pkg;
  /* verilator lint_off UNUSEDPARAM */
  localparam int unsigned MOSAIC_ID_W_HART      = 1;
  localparam int unsigned MOSAIC_ID_W_ROB_INDEX = 4;
  localparam int unsigned MOSAIC_ID_W_ROB_GEN   = 2;
  localparam int unsigned MOSAIC_ID_W_UOP_INDEX = 3;
  localparam int unsigned MOSAIC_ID_W_PRF_TAG   = 6;
  localparam int unsigned MOSAIC_ID_W_PRF_GEN   = 2;
  /* verilator lint_on UNUSEDPARAM */
endpackage : mosaic_id_pkg

`endif // MOSAIC_ID_PKG_SV_
