// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_9t_primitives.sv
// Multi-VT (SVT=0 / LVT=1 / HVT=2) & Multi-Drive (DRIVE=1/2/4 -> X1/X2/X4)
// zero-overhead structural wrappers over identical-footprint ICsprout55 v2
// (55nm 9T) standard cells.
//
// Under Yosys/ABC synthesis (`flatten`), each wrapper dissolves directly into
// a single real `*_9T{SVT,LVT,HVT}` Liberty cell with zero added gates.
// ============================================================================

`ifndef ICS55_9T_PRIMITIVES_SV_
`define ICS55_9T_PRIMITIVES_SV_

`default_nettype none

// Internal helper macro: stamps VT_CLASS (0=SVT,1=LVT,2=HVT) x DRIVE (1/2/4)
// selection with compile-time elaboration guards for each cell family.
`define ICS55_VT_DRIVE_SEL(BASE, PORTS) \
  generate \
    if (VT_CLASS > 2) begin : g_err_vt \
      $error("ics55_9t_primitives: VT_CLASS (%0d) must be 0(SVT), 1(LVT), or 2(HVT)", VT_CLASS); \
    end \
    if ((DRIVE != 1) && (DRIVE != 2) && (DRIVE != 4)) begin : g_err_drv \
      $error("ics55_9t_primitives: DRIVE (%0d) must be 1, 2, or 4", DRIVE); \
    end \
    if (VT_CLASS == 1) begin : g_lvt \
      if (DRIVE == 2) begin : g_x2 \
        BASE``X2_9TLVT u_c PORTS; \
      end else if (DRIVE == 4) begin : g_x4 \
        BASE``X4_9TLVT u_c PORTS; \
      end else begin : g_x1 \
        BASE``X1_9TLVT u_c PORTS; \
      end \
    end else if (VT_CLASS == 2) begin : g_hvt \
      if (DRIVE == 2) begin : g_x2 \
        BASE``X2_9THVT u_c PORTS; \
      end else if (DRIVE == 4) begin : g_x4 \
        BASE``X4_9THVT u_c PORTS; \
      end else begin : g_x1 \
        BASE``X1_9THVT u_c PORTS; \
      end \
    end else begin : g_svt \
      if (DRIVE == 2) begin : g_x2 \
        BASE``X2_9TSVT u_c PORTS; \
      end else if (DRIVE == 4) begin : g_x4 \
        BASE``X4_9TSVT u_c PORTS; \
      end else begin : g_x1 \
        BASE``X1_9TSVT u_c PORTS; \
      end \
    end \
  endgenerate

module ics55_gate_addf #(
    parameter int unsigned VT_CLASS = 0, // 0=SVT, 1=LVT, 2=HVT
    parameter int unsigned DRIVE    = 1  // 1=X1, 2=X2, 4=X4
) (
    input  logic A,
    input  logic B,
    input  logic CI,
    output logic S,
    output logic CO
);
  `ICS55_VT_DRIVE_SEL(ADDF, (.A(A), .B(B), .CI(CI), .S(S), .CO(CO)))
endmodule

module ics55_gate_addh #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    output logic S,
    output logic CO
);
  `ICS55_VT_DRIVE_SEL(ADDH, (.A(A), .B(B), .S(S), .CO(CO)))
endmodule

module ics55_gate_aoi21 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(AOI21, (.A0(A0), .A1(A1), .B0(B0), .Y(Y)))
endmodule

module ics55_gate_aoi22 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    input  logic B1,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(AOI22, (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y)))
endmodule

module ics55_gate_oai21 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(OAI21, (.A0(A0), .A1(A1), .B0(B0), .Y(Y)))
endmodule

module ics55_gate_oai22 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A0,
    input  logic A1,
    input  logic B0,
    input  logic B1,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(OAI22, (.A0(A0), .A1(A1), .B0(B0), .B1(B1), .Y(Y)))
endmodule

module ics55_gate_xnor2 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(XNOR2, (.A(A), .B(B), .Y(Y)))
endmodule

module ics55_gate_clkxor2 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(CLKXOR2, (.A(A), .B(B), .Y(Y)))
endmodule

module ics55_gate_nand2 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(NAND2, (.A(A), .B(B), .Y(Y)))
endmodule

module ics55_gate_nand3 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    input  logic C,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(NAND3, (.A(A), .B(B), .C(C), .Y(Y)))
endmodule

module ics55_gate_nand4 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    input  logic C,
    input  logic D,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(NAND4, (.A(A), .B(B), .C(C), .D(D), .Y(Y)))
endmodule

module ics55_gate_nor2 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(NOR2, (.A(A), .B(B), .Y(Y)))
endmodule

module ics55_gate_nor3 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    input  logic C,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(NOR3, (.A(A), .B(B), .C(C), .Y(Y)))
endmodule

module ics55_gate_nor4 #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    input  logic B,
    input  logic C,
    input  logic D,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(NOR4, (.A(A), .B(B), .C(C), .D(D), .Y(Y)))
endmodule

module ics55_gate_inv #(
    parameter int unsigned VT_CLASS = 0,
    parameter int unsigned DRIVE    = 1
) (
    input  logic A,
    output logic Y
);
  `ICS55_VT_DRIVE_SEL(INV, (.A(A), .Y(Y)))
endmodule

`undef ICS55_VT_DRIVE_SEL
`default_nettype wire
`endif // ICS55_9T_PRIMITIVES_SV_
