// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// ics55_sram_sim_models.sv -- Simulation-Only Behavioral Models for the 7
// ICsprout55 ECOS Hard-SRAM Macros Used in W1.5-Chimera-MCU v4.6 (`mcu_core_top`).
//
// Strictly for Verilator `-Wall` lint & cycle-accurate SoC co-simulation of
// `pnr/icsprout55/rtl_sram_overrides/` (Yosys/OpenROAD synthesis uses vendor
// blackbox `*_stub.v` + foundry `.lib`/`.lef`!).
//
// Pin polarity matches `ics55_ecos_sram_*` datasheets verbatim:
//   * Active-low `CEB` (0 = active), active-low `GWEB` (0 = write, 1 = read)
//   * Active-low per-bit `WEB` (0 = write bit, 1 = preserve bit) on bit-masked macros
//   * Synchronous 1-cycle read latency; Q holds when `CEB == 1`
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef ICS55_SRAM_SIM_MODELS_SV_
`define ICS55_SRAM_SIM_MODELS_SV_

`default_nettype none

module ics55_ecos_sram_512x64_m4 (
    input  logic        CLK,
    input  logic        CEB,
    input  logic        GWEB,
    input  logic [63:0] WEB,
    input  logic [8:0]  A,
    input  logic [63:0] D,
    output logic [63:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        MARE,
    input  logic [3:0]  MAR
    /* verilator lint_on UNUSEDSIGNAL */
);
  logic [63:0] mem [0:511];
  logic [63:0] q_q;
  initial begin
    q_q = 64'd0;
    for (int i = 0; i < 512; i = i + 1) mem[i] = 64'd0;
  end
  always @(posedge CLK) begin
    if (!CEB) begin
      if (!GWEB) begin
        mem[A] <= (mem[A] & WEB) | (D & ~WEB);
      end else begin
        q_q <= mem[A];
      end
    end
  end
  assign Q = q_q;
endmodule

module ics55_ecos_sram_64x128_m4 #(
    /* verilator lint_off UNUSEDPARAM */
    parameter int Q_NO_TOG = 0
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic         CLK,
    input  logic         CEB,
    input  logic         GWEB,
    input  logic [127:0] WEB,
    input  logic [5:0]   A,
    input  logic [127:0] D,
    output logic [127:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         MARE,
    input  logic [3:0]   MAR
    /* verilator lint_on UNUSEDSIGNAL */
);
  logic [127:0] mem [0:63];
  logic [127:0] q_q;
  initial begin
    q_q = 128'd0;
    for (int i = 0; i < 64; i = i + 1) mem[i] = 128'd0;
  end
  always @(posedge CLK) begin
    if (!CEB) begin
      if (!GWEB) begin
        mem[A] <= (mem[A] & WEB) | (D & ~WEB);
      end else begin
        q_q <= mem[A];
      end
    end
  end
  assign Q = q_q;
endmodule

module ics55_ecos_sram_256x64_m4_ww #(
    /* verilator lint_off UNUSEDPARAM */
    parameter int Q_NO_TOG = 0
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic        CLK,
    input  logic        CEB,
    input  logic        GWEB,
    input  logic [7:0]  A,
    input  logic [63:0] D,
    output logic [63:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        MARE,
    input  logic [3:0]  MAR
    /* verilator lint_on UNUSEDSIGNAL */
);
  logic [63:0] mem [0:255];
  logic [63:0] q_q;
  initial begin
    q_q = 64'd0;
    for (int i = 0; i < 256; i = i + 1) mem[i] = 64'd0;
  end
  always @(posedge CLK) begin
    if (!CEB) begin
      if (!GWEB) begin
        mem[A] <= D;
      end else begin
        q_q <= mem[A];
      end
    end
  end
  assign Q = q_q;
endmodule

module ics55_ecos_sram_256x32_m4_lp (
    input  logic        CLK,
    input  logic        CEB,
    input  logic        GWEB,
    input  logic [31:0] WEB,
    input  logic [7:0]  A,
    input  logic [31:0] D,
    output logic [31:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        MARE,
    input  logic [3:0]  MAR,
    input  logic        PWD,
    input  logic        RET,
    input  logic        NAP,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        PRDYB
);
  logic [31:0] mem [0:255];
  logic [31:0] q_q;
  initial begin
    q_q = 32'd0;
    for (int i = 0; i < 256; i = i + 1) mem[i] = 32'd0;
  end
  always @(posedge CLK) begin
    if (!CEB && !PWD && !RET && !NAP) begin
      if (!GWEB) begin
        mem[A] <= (mem[A] & WEB) | (D & ~WEB);
      end else begin
        q_q <= mem[A];
      end
    end
  end
  assign Q     = q_q;
  assign PRDYB = PWD || RET || NAP;
endmodule

module ics55_ecos_sram_128x64_m4_vt2 (
    input  logic        CLK,
    input  logic        CEB,
    input  logic        GWEB,
    input  logic [63:0] WEB,
    input  logic [6:0]  A,
    input  logic [63:0] D,
    output logic [63:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        MARE,
    input  logic [3:0]  MAR
    /* verilator lint_on UNUSEDSIGNAL */
);
  logic [63:0] mem [0:127];
  logic [63:0] q_q;
  initial begin
    q_q = 64'd0;
    for (int i = 0; i < 128; i = i + 1) mem[i] = 64'd0;
  end
  always @(posedge CLK) begin
    if (!CEB) begin
      if (!GWEB) begin
        mem[A] <= (mem[A] & WEB) | (D & ~WEB);
      end else begin
        q_q <= mem[A];
      end
    end
  end
  assign Q = q_q;
endmodule

module ics55_ecos_sram_64x64_m4_ww (
    input  logic        CLK,
    input  logic        CEB,
    input  logic        GWEB,
    input  logic [5:0]  A,
    input  logic [63:0] D,
    output logic [63:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        MARE,
    input  logic [3:0]  MAR
    /* verilator lint_on UNUSEDSIGNAL */
);
  logic [63:0] mem [0:63];
  logic [63:0] q_q;
  initial begin
    q_q = 64'd0;
    for (int i = 0; i < 64; i = i + 1) mem[i] = 64'd0;
  end
  always @(posedge CLK) begin
    if (!CEB) begin
      if (!GWEB) begin
        mem[A] <= D;
      end else begin
        q_q <= mem[A];
      end
    end
  end
  assign Q = q_q;
endmodule

module ics55_ecos_sram_32x128_m4_vt2 (
    input  logic         CLK,
    input  logic         CEB,
    input  logic         GWEB,
    input  logic [127:0] WEB,
    input  logic [4:0]   A,
    input  logic [127:0] D,
    output logic [127:0] Q,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic         MARE,
    input  logic [3:0]   MAR
    /* verilator lint_on UNUSEDSIGNAL */
);
  logic [127:0] mem [0:31];
  logic [127:0] q_q;
  initial begin
    q_q = 128'd0;
    for (int i = 0; i < 32; i = i + 1) mem[i] = 128'd0;
  end
  always @(posedge CLK) begin
    if (!CEB) begin
      if (!GWEB) begin
        mem[A] <= (mem[A] & WEB) | (D & ~WEB);
      end else begin
        q_q <= mem[A];
      end
    end
  end
  assign Q = q_q;
endmodule

`default_nettype wire
`endif // ICS55_SRAM_SIM_MODELS_SV_
