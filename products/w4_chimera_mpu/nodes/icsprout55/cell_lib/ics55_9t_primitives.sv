// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_9t_primitives.sv
// Multi-VT (SVT=0 / LVT=1 / HVT=2) zero-overhead structural wrappers over
// identical-footprint ICsprout55 v2 (55nm 9T) standard cells.
//
// Under Yosys/ABC synthesis (`flatten`), each wrapper dissolves directly into
// a single real `*_9T{SVT,LVT,HVT}` Liberty cell with zero added gates.
// ============================================================================

`ifndef ICS55_9T_PRIMITIVES_SV_
`define ICS55_9T_PRIMITIVES_SV_

`default_nettype none

module ics55_gate_addf #(
    parameter int unsigned VT_CLASS = 0 // 0=SVT, 1=LVT, 2=HVT
) (
    input  logic A,
    input  logic B,
    input  logic CI,
    output logic S,
    output logic CO
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      ADDFX1_9TLVT u_c (.A(A), .B(B), .CI(CI), .S(S), .CO(CO));
    end else if (VT_CLASS == 2) begin : g_hvt
      ADDFX1_9THVT u_c (.A(A), .B(B), .CI(CI), .S(S), .CO(CO));
    end else begin : g_svt
      ADDFX1_9TSVT u_c (.A(A), .B(B), .CI(CI), .S(S), .CO(CO));
    end
  endgenerate
endmodule

module ics55_gate_addh #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    output logic S,
    output logic CO
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      ADDHX1_9TLVT u_c (.A(A), .B(B), .S(S), .CO(CO));
    end else if (VT_CLASS == 2) begin : g_hvt
      ADDHX1_9THVT u_c (.A(A), .B(B), .S(S), .CO(CO));
    end else begin : g_svt
      ADDHX1_9TSVT u_c (.A(A), .B(B), .S(S), .CO(CO));
    end
  endgenerate
endmodule

module ics55_gate_aoi21 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      AOI21X1_9TLVT u_c (.A0(A0), .A1(A1), .B0(B0), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      AOI21X1_9THVT u_c (.A0(A0), .A1(A1), .B0(B0), .Y(Y));
    end else begin : g_svt
      AOI21X1_9TSVT u_c (.A0(A0), .A1(A1), .B0(B0), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_aoi22 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    input  logic B1,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      AOI22X1_9TLVT u_c (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      AOI22X1_9THVT u_c (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y));
    end else begin : g_svt
      AOI22X1_9TSVT u_c (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_oai21 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      OAI21X1_9TLVT u_c (.A0(A0), .A1(A1), .B0(B0), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      OAI21X1_9THVT u_c (.A0(A0), .A1(A1), .B0(B0), .Y(Y));
    end else begin : g_svt
      OAI21X1_9TSVT u_c (.A0(A0), .A1(A1), .B0(B0), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_oai22 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    input  logic B1,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      OAI22X1_9TLVT u_c (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      OAI22X1_9THVT u_c (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y));
    end else begin : g_svt
      OAI22X1_9TSVT u_c (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_xnor2 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      XNOR2X1_9TLVT u_c (.A(A), .B(B), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      XNOR2X1_9THVT u_c (.A(A), .B(B), .Y(Y));
    end else begin : g_svt
      XNOR2X1_9TSVT u_c (.A(A), .B(B), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_clkxor2 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      CLKXOR2X1_9TLVT u_c (.A(A), .B(B), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      CLKXOR2X1_9THVT u_c (.A(A), .B(B), .Y(Y));
    end else begin : g_svt
      CLKXOR2X1_9TSVT u_c (.A(A), .B(B), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_nand2 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      NAND2X1_9TLVT u_c (.A(A), .B(B), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      NAND2X1_9THVT u_c (.A(A), .B(B), .Y(Y));
    end else begin : g_svt
      NAND2X1_9TSVT u_c (.A(A), .B(B), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_nand3 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    input  logic C,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      NAND3X1_9TLVT u_c (.A(A), .B(B), .C(C), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      NAND3X1_9THVT u_c (.A(A), .B(B), .C(C), .Y(Y));
    end else begin : g_svt
      NAND3X1_9TSVT u_c (.A(A), .B(B), .C(C), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_nand4 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    input  logic C,
    input  logic D,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      NAND4X1_9TLVT u_c (.A(A), .B(B), .C(C), .D(D), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      NAND4X1_9THVT u_c (.A(A), .B(B), .C(C), .D(D), .Y(Y));
    end else begin : g_svt
      NAND4X1_9TSVT u_c (.A(A), .B(B), .C(C), .D(D), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_nor2 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      NOR2X1_9TLVT u_c (.A(A), .B(B), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      NOR2X1_9THVT u_c (.A(A), .B(B), .Y(Y));
    end else begin : g_svt
      NOR2X1_9TSVT u_c (.A(A), .B(B), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_nor3 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    input  logic C,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      NOR3X1_9TLVT u_c (.A(A), .B(B), .C(C), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      NOR3X1_9THVT u_c (.A(A), .B(B), .C(C), .Y(Y));
    end else begin : g_svt
      NOR3X1_9TSVT u_c (.A(A), .B(B), .C(C), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_nor4 #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    input  logic B,
    input  logic C,
    input  logic D,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      NOR4X1_9TLVT u_c (.A(A), .B(B), .C(C), .D(D), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      NOR4X1_9THVT u_c (.A(A), .B(B), .C(C), .D(D), .Y(Y));
    end else begin : g_svt
      NOR4X1_9TSVT u_c (.A(A), .B(B), .C(C), .D(D), .Y(Y));
    end
  endgenerate
endmodule

module ics55_gate_inv #(
    parameter int unsigned VT_CLASS = 0
) (
    input  logic A,
    output logic Y
);
  generate
    if (VT_CLASS == 1) begin : g_lvt
      INVX1_9TLVT u_c (.A(A), .Y(Y));
    end else if (VT_CLASS == 2) begin : g_hvt
      INVX1_9THVT u_c (.A(A), .Y(Y));
    end else begin : g_svt
      INVX1_9TSVT u_c (.A(A), .Y(Y));
    end
  endgenerate
endmodule

`default_nettype wire
`endif // ICS55_9T_PRIMITIVES_SV_
