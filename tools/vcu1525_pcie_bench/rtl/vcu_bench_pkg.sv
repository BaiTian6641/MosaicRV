// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// vcu_bench_pkg.sv -- Shared Constants, Host Address Map, and SYSMONE4 Thermal
// Conversion Definitions for the Reusable Xilinx VCU1525 (xcvu9p-fsgd2104-2L-e)
// PCIe Gen3 x4 + JTAG-AXI Verification & Interactive Platform.
//
// Designed for W1.5 (Lake Wingra) and future W4 (Chimera-Omni) DUTs.
// Strictly ISA-Agnostic (R01 == 0), 0 latches, Verilator -Wall & Vivado clean.
// ============================================================================

`ifndef VCU_BENCH_PKG_SV_
`define VCU_BENCH_PKG_SV_

`default_nettype none

package vcu_bench_pkg;

  // --------------------------------------------------------------------------
  // 1. Platform Identification Constants
  // --------------------------------------------------------------------------
  localparam logic [31:0] VCU_BENCH_MAGIC      = 32'h5643_5531; // "VCU1"
  localparam logic [31:0] VCU_BENCH_VERSION    = 32'h0001_0056; // v1.56
  localparam logic [31:0] VCU_BOARD_ID_LO      = 32'h3135_3235; // "1525"
  localparam logic [31:0] VCU_BOARD_ID_HI      = 32'h5643_555F; // "VCU_"
  localparam logic [31:0] VCU_THERMAL_ACK_KEY  = 32'h5448_4D43; // "THMC"
  localparam logic [15:0] VCU_THERMAL_CFG_KEY  = 16'h5448;      // "TH"

  // --------------------------------------------------------------------------
  // 2. UltraScale+ SYSMONE4 Thermal Safety Thresholds (Xilinx UG580 Eq. 2-12)
  //    T(C) = (ADC16 * 509.3140064 / 65536.0) - 280.2308787
  //    Verified against Vivado 2026.2 System Management Wizard (1.3):
  //      - 31.0 C idle baseline -> 16'h9C72 (40050)
  //      - 70.0 C OT reset      -> 16'hB00A (45066)
  //      - 75.0 C soft clear    -> 16'hB28C (45708)
  //      - 85.0 C soft trip max -> 16'hB794 (46996)
  //      - 95.0 C HW OT_UPPER   -> 16'hBC93 (48275, [3:0]=4'h3 enables auto OT)
  // --------------------------------------------------------------------------
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [15:0] SYSMON_ADC16_IDLE_31C   = 16'h9C72;
  localparam logic [15:0] SYSMON_ADC16_OT_RST_70C = 16'hB00A;
  localparam logic [15:0] SYSMON_ADC16_CLEAR_75C  = 16'hB28C;
  localparam logic [15:0] SYSMON_ADC16_SOFT_85C   = 16'hB794;
  localparam logic [15:0] SYSMON_INIT53_OT_95C    = 16'hBC93;

  localparam logic [15:0] SYSMON_ADC16_VCCINT_0V85  = 16'h4888; // ~0.850 V
  localparam logic [15:0] SYSMON_ADC16_VCCAUX_1V80  = 16'h9999; // ~1.800 V
  localparam logic [15:0] SYSMON_ADC16_VCCBRAM_0V85 = 16'h4888; // ~0.850 V

  // --------------------------------------------------------------------------
  // 3. AXI4 / AXI4-Lite Response Encodings
  // --------------------------------------------------------------------------
  localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0] AXI_RESP_EXOKAY = 2'b01;
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;
  /* verilator lint_on UNUSEDPARAM */

  // --------------------------------------------------------------------------
  // 4. Integer Millidegree Celsius & Millivolt Conversion Helpers (0 FP, 0 div)
  // --------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic signed [31:0] adc16_to_temp_mc(input logic [15:0] adc16);
    logic [47:0] prod;
    logic signed [31:0] scaled;
    begin
      prod   = 48'(adc16) * 48'd509314;
      scaled = 32'(signed'({1'b0, prod[46:16]}));
      return scaled - 32'sd280231;
    end
  endfunction

  function automatic logic [15:0] adc16_to_mv(input logic [15:0] adc16);
    logic [31:0] prod;
    begin
      prod = 32'(adc16) * 32'd3000;
      return prod[31:16];
    end
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

endpackage : vcu_bench_pkg

`default_nettype wire
`endif // VCU_BENCH_PKG_SV_
