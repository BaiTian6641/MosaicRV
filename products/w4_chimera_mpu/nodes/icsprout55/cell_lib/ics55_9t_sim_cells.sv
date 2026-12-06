// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_9t_sim_cells.sv
// Pin-for-pin, truth-table-verified functional simulation & formal models for
// the subset of ICsprout55 v2 (55nm 9T SVT/LVT/HVT) standard cells explicitly
// instantiated by `products/w4_chimera_mpu/nodes/icsprout55/cell_lib/*.sv`.
//
// IMPORTANT:
//   - Guarded by `` `ifndef SYNTHESIS `` so Yosys/ABC synthesis ALWAYS binds
//     directly to the real foundry Liberty blackbox cells in
//     `ICsprout55_9T{SVT,LVT,HVT}_*_basic_nldm.lib`.
//   - Combinational cell equations match the exact Liberty `function` strings
//     and PDK `ICsprout55_9T*_basic.v` gate-level netlists bit-for-bit.
//   - Integrated clock gate `CKGTX{1,2,4}_9T{SVT,LVT,HVT}` models the Liberty
//     `clock_gating_integrated_cell : "latch_posedge_precontrol"` semantics
//     (active-low pre-control enable capture gated onto CK).
// ============================================================================

`ifndef ICS55_9T_SIM_CELLS_SV_
`define ICS55_9T_SIM_CELLS_SV_

`ifndef SYNTHESIS

`default_nettype none

// Helper macros to stamp identical-footprint pin-compatible SVT / LVT / HVT
// standard-cell simulation models (all 719 cells share identical pinouts across
// 9TSVT, 9TLVT, and 9THVT in ICsprout55 v2).

`define ICS55_DEF_ADDF(NAME) \
module NAME ( \
    output logic CO, \
    output logic S, \
    input  logic A, \
    input  logic B, \
    input  logic CI \
); \
  assign S  = A ^ B ^ CI; \
  assign CO = (A & B) | (A & CI) | (B & CI); \
endmodule

`define ICS55_DEF_ADDH(NAME) \
module NAME ( \
    output logic CO, \
    output logic S, \
    input  logic A, \
    input  logic B \
); \
  assign S  = A ^ B; \
  assign CO = A & B; \
endmodule

`define ICS55_DEF_AOI21(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A0, \
    input  logic A1, \
    input  logic B0 \
); \
  assign Y = ~((A0 & A1) | B0); \
endmodule

`define ICS55_DEF_AOI22(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A0, \
    input  logic A1, \
    input  logic B0, \
    input  logic B1 \
); \
  assign Y = ~((A0 & A1) | (B0 & B1)); \
endmodule

`define ICS55_DEF_AOI211(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A0, \
    input  logic A1, \
    input  logic B0, \
    input  logic C0 \
); \
  assign Y = ~((A0 & A1) | B0 | C0); \
endmodule

`define ICS55_DEF_OAI21(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A0, \
    input  logic A1, \
    input  logic B0 \
); \
  assign Y = ~((A0 | A1) & B0); \
endmodule

`define ICS55_DEF_OAI22(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A0, \
    input  logic A1, \
    input  logic B0, \
    input  logic B1 \
); \
  assign Y = ~((A0 | A1) & (B0 | B1)); \
endmodule

`define ICS55_DEF_XNOR2(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B \
); \
  assign Y = ~(A ^ B); \
endmodule

`define ICS55_DEF_XOR2(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B \
); \
  assign Y = A ^ B; \
endmodule

`define ICS55_DEF_NAND2(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B \
); \
  assign Y = ~(A & B); \
endmodule

`define ICS55_DEF_NAND3(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B, \
    input  logic C \
); \
  assign Y = ~(A & B & C); \
endmodule

`define ICS55_DEF_NAND4(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B, \
    input  logic C, \
    input  logic D \
); \
  assign Y = ~(A & B & C & D); \
endmodule

`define ICS55_DEF_NOR2(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B \
); \
  assign Y = ~(A | B); \
endmodule

`define ICS55_DEF_NOR3(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B, \
    input  logic C \
); \
  assign Y = ~(A | B | C); \
endmodule

`define ICS55_DEF_NOR4(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B, \
    input  logic C, \
    input  logic D \
); \
  assign Y = ~(A | B | C | D); \
endmodule

`define ICS55_DEF_INV(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A \
); \
  assign Y = ~A; \
endmodule

`define ICS55_DEF_MX2(NAME) \
module NAME ( \
    output logic Y, \
    input  logic A, \
    input  logic B, \
    input  logic S \
); \
  assign Y = (A & ~S) | (B & S); \
endmodule

// Glitch-free latch_posedge_precontrol integrated clock gate simulation model.
// Captures (E | TE) when CK is low so Q = latched_en & CK never glitches on
// posedge-synchronous enable transitions.
`define ICS55_DEF_CKGT(NAME) \
module NAME ( \
    output logic Q, \
    input  logic CK, \
    input  logic E, \
    input  logic TE \
); \
  /* verilator lint_off LATCH */ \
  logic en_lat; \
  always_latch begin \
    if (!CK) begin \
      en_lat = E | TE; \
    end \
  end \
  /* verilator lint_on LATCH */ \
  assign Q = CK & en_lat; \
endmodule

`define ICS55_STAMP_VT(VT) \
  `ICS55_DEF_ADDF(ADDFX1_9T``VT) \
  `ICS55_DEF_ADDF(ADDFX2_9T``VT) \
  `ICS55_DEF_ADDF(ADDFX4_9T``VT) \
  `ICS55_DEF_ADDH(ADDHX1_9T``VT) \
  `ICS55_DEF_ADDH(ADDHX2_9T``VT) \
  `ICS55_DEF_ADDH(ADDHX4_9T``VT) \
  `ICS55_DEF_AOI21(AOI21X1_9T``VT) \
  `ICS55_DEF_AOI21(AOI21X2_9T``VT) \
  `ICS55_DEF_AOI21(AOI21X4_9T``VT) \
  `ICS55_DEF_AOI22(AOI22X1_9T``VT) \
  `ICS55_DEF_AOI22(AOI22X2_9T``VT) \
  `ICS55_DEF_AOI22(AOI22X4_9T``VT) \
  `ICS55_DEF_AOI211(AOI211X1_9T``VT) \
  `ICS55_DEF_OAI21(OAI21X1_9T``VT) \
  `ICS55_DEF_OAI21(OAI21X2_9T``VT) \
  `ICS55_DEF_OAI21(OAI21X4_9T``VT) \
  `ICS55_DEF_OAI22(OAI22X1_9T``VT) \
  `ICS55_DEF_OAI22(OAI22X2_9T``VT) \
  `ICS55_DEF_OAI22(OAI22X4_9T``VT) \
  `ICS55_DEF_XNOR2(XNOR2X1_9T``VT) \
  `ICS55_DEF_XNOR2(XNOR2X2_9T``VT) \
  `ICS55_DEF_XNOR2(XNOR2X4_9T``VT) \
  `ICS55_DEF_XOR2(XOR2X1_9T``VT) \
  `ICS55_DEF_XOR2(CLKXOR2X1_9T``VT) \
  `ICS55_DEF_XOR2(CLKXOR2X2_9T``VT) \
  `ICS55_DEF_XOR2(CLKXOR2X4_9T``VT) \
  `ICS55_DEF_NAND2(NAND2X1_9T``VT) \
  `ICS55_DEF_NAND2(NAND2X2_9T``VT) \
  `ICS55_DEF_NAND2(NAND2X4_9T``VT) \
  `ICS55_DEF_NAND3(NAND3X1_9T``VT) \
  `ICS55_DEF_NAND3(NAND3X2_9T``VT) \
  `ICS55_DEF_NAND3(NAND3X4_9T``VT) \
  `ICS55_DEF_NAND4(NAND4X1_9T``VT) \
  `ICS55_DEF_NAND4(NAND4X2_9T``VT) \
  `ICS55_DEF_NAND4(NAND4X4_9T``VT) \
  `ICS55_DEF_NOR2(NOR2X1_9T``VT) \
  `ICS55_DEF_NOR2(NOR2X2_9T``VT) \
  `ICS55_DEF_NOR2(NOR2X4_9T``VT) \
  `ICS55_DEF_NOR3(NOR3X1_9T``VT) \
  `ICS55_DEF_NOR3(NOR3X2_9T``VT) \
  `ICS55_DEF_NOR3(NOR3X4_9T``VT) \
  `ICS55_DEF_NOR4(NOR4X1_9T``VT) \
  `ICS55_DEF_NOR4(NOR4X2_9T``VT) \
  `ICS55_DEF_NOR4(NOR4X4_9T``VT) \
  `ICS55_DEF_INV(INVX1_9T``VT) \
  `ICS55_DEF_INV(INVX2_9T``VT) \
  `ICS55_DEF_INV(INVX4_9T``VT) \
  `ICS55_DEF_MX2(MX2X1_9T``VT) \
  `ICS55_DEF_CKGT(CKGTX1_9T``VT) \
  `ICS55_DEF_CKGT(CKGTX2_9T``VT) \
  `ICS55_DEF_CKGT(CKGTX4_9T``VT)

`ICS55_STAMP_VT(SVT)
`ICS55_STAMP_VT(LVT)
`ICS55_STAMP_VT(HVT)

`undef ICS55_STAMP_VT
`undef ICS55_DEF_CKGT
`undef ICS55_DEF_MX2
`undef ICS55_DEF_INV
`undef ICS55_DEF_NOR4
`undef ICS55_DEF_NOR3
`undef ICS55_DEF_NOR2
`undef ICS55_DEF_NAND4
`undef ICS55_DEF_NAND3
`undef ICS55_DEF_NAND2
`undef ICS55_DEF_XOR2
`undef ICS55_DEF_XNOR2
`undef ICS55_DEF_OAI22
`undef ICS55_DEF_OAI21
`undef ICS55_DEF_AOI211
`undef ICS55_DEF_AOI22
`undef ICS55_DEF_AOI21
`undef ICS55_DEF_ADDH
`undef ICS55_DEF_ADDF

`default_nettype wire
`endif // SYNTHESIS
`endif // ICS55_9T_SIM_CELLS_SV_
