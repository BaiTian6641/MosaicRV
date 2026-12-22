// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_wb_interconnect.sv -- 2-Master Wishbone B4 Arbiter (CPU + ST7735S DMA)
// & 1-to-9 Balanced Address Decoder for Tang Console 138K v4 SoC.
//
// Zero latches, zero $div/$mod, Verilator `-Wall` and GowinSynthesis clean.
// ============================================================================

`ifndef TANG_WB_INTERCONNECT_SV_
`define TANG_WB_INTERCONNECT_SV_

`default_nettype none

module tang_wb_interconnect (
    input  logic        clk_i,
    input  logic        rst_i,

    // Master 0: MCU Core
    input  logic        cpu_wb_cyc_i,
    input  logic        cpu_wb_stb_i,
    input  logic        cpu_wb_we_i,
    input  logic [63:0] cpu_wb_adr_i,
    input  logic [63:0] cpu_wb_dat_i,
    input  logic [7:0]  cpu_wb_sel_i,
    output logic        cpu_wb_stall_o,
    output logic        cpu_wb_ack_o,
    output logic        cpu_wb_err_o,
    output logic [63:0] cpu_wb_dat_o,

    // Master 1: ST7735S LCD SPI DMA (priority guarantees 0 LCD underruns)
    input  logic        dma_wb_cyc_i,
    input  logic        dma_wb_stb_i,
    input  logic        dma_wb_we_i,
    input  logic [63:0] dma_wb_adr_i,
    input  logic [63:0] dma_wb_dat_i,
    input  logic [7:0]  dma_wb_sel_i,
    output logic        dma_wb_stall_o,
    output logic        dma_wb_ack_o,
    output logic        dma_wb_err_o,
    output logic [63:0] dma_wb_dat_o,

    // Shared Decoded Downstream Slave Bus
    output logic        bus_req_active_o,
    output logic        bus_busy_o,
    output logic [3:0]  bus_busy_slv_o,
    output logic        bus_we_o,
    output logic [63:0] bus_adr_o,
    output logic [63:0] bus_dat_o,
    output logic [7:0]  bus_sel_o,
    output logic        bus_is_dma_o,
    output logic [3:0]  slv_sel_o,
    output logic        bus_stall_o,

    // Per-Slave Responses
    input  logic        ddr_stall_i,
    input  logic        hpio_stall_i  = 1'b0,
    input  logic        bram_ack_i,    input logic        bram_err_i,   input logic [63:0] bram_dat_i,
    input  logic        ddr_ack_i,     input logic        ddr_err_i,    input logic [63:0] ddr_dat_i,
    input  logic        clint_ack_i,                                    input logic [63:0] clint_dat_i,
    input  logic        con_ack_i,     input logic        con_err_i,    input logic [63:0] con_dat_i,
    input  logic        lcd_ack_i,     input logic        lcd_err_i,    input logic [63:0] lcd_dat_i,
    input  logic        gpio_ack_i,    input logic        gpio_err_i,   input logic [63:0] gpio_dat_i,
    input  logic        ws_ack_i,      input logic        ws_err_i,     input logic [63:0] ws_dat_i,
    input  logic        fl_ack_i,      input logic        fl_err_i,     input logic [63:0] fl_dat_i,
    input  logic        l0_mmio_ack_i,                                  input logic [63:0] l0_mmio_dat_i,
    input  logic        xip_ack_i,     input logic        xip_err_i,    input logic [63:0] xip_dat_i,
    input  logic        plic_ack_i    = 1'b0,                           input logic [63:0] plic_dat_i    = 64'd0,
    input  logic        u16550_ack_i  = 1'b0,                           input logic [63:0] u16550_dat_i  = 64'd0,
    input  logic        hpio_ack_i    = 1'b0, input logic hpio_err_i = 1'b0, input logic [63:0] hpio_dat_i = 64'd0
);

  localparam logic [3:0] SLV_NONE      = 4'd0;
  localparam logic [3:0] SLV_BRAM      = 4'd1;
  localparam logic [3:0] SLV_DDR3      = 4'd2;
  localparam logic [3:0] SLV_CLINT     = 4'd3;
  localparam logic [3:0] SLV_CONSOLE   = 4'd4;
  localparam logic [3:0] SLV_LCD       = 4'd5;
  localparam logic [3:0] SLV_GPIO      = 4'd6;
  localparam logic [3:0] SLV_WS2812    = 4'd7;
  localparam logic [3:0] SLV_FLASH     = 4'd8;
  localparam logic [3:0] SLV_L0        = 4'd9;
  localparam logic [3:0] SLV_FLASH_XIP = 4'd10;
  localparam logic [3:0] SLV_PLIC      = 4'd11;
  localparam logic [3:0] SLV_UART16550 = 4'd12;
  localparam logic [3:0] SLV_HYPERPIO  = 4'd13;

  logic        arb_busy_q;
  logic        arb_owner_q; // 0 = CPU, 1 = DMA
  logic [3:0]  slv_rsp_q;
  logic        unmapped_err_q;

  wire grant_dma_c = arb_busy_q ? arb_owner_q : (dma_wb_cyc_i && dma_wb_stb_i);
  wire bus_cyc_c   = grant_dma_c ? dma_wb_cyc_i : cpu_wb_cyc_i;
  wire bus_stb_c   = grant_dma_c ? dma_wb_stb_i : cpu_wb_stb_i;

  assign bus_we_o     = grant_dma_c ? dma_wb_we_i  : cpu_wb_we_i;
  assign bus_adr_o    = grant_dma_c ? dma_wb_adr_i : cpu_wb_adr_i;
  assign bus_dat_o    = grant_dma_c ? dma_wb_dat_i : cpu_wb_dat_i;
  assign bus_sel_o    = grant_dma_c ? dma_wb_sel_i : cpu_wb_sel_i;
  assign bus_is_dma_o = grant_dma_c;

  // Balanced 3-LUT-level upper-32b zero tree
  (* syn_keep = 1 *) logic [7:0] bus_hi_nz4_c;
  (* syn_keep = 1 *) logic [1:0] bus_hi_nz16_c;
  (* syn_keep = 1 *) logic       bus_hi_zero_c;
  (* syn_keep = 1 *) logic       bus_mmio_base_c;
  (* syn_keep = 1 *) logic       bus_bram_lo_c;

  assign bus_hi_nz4_c[0] = |bus_adr_o[35:32];
  assign bus_hi_nz4_c[1] = |bus_adr_o[39:36];
  assign bus_hi_nz4_c[2] = |bus_adr_o[43:40];
  assign bus_hi_nz4_c[3] = |bus_adr_o[47:44];
  assign bus_hi_nz4_c[4] = |bus_adr_o[51:48];
  assign bus_hi_nz4_c[5] = |bus_adr_o[55:52];
  assign bus_hi_nz4_c[6] = |bus_adr_o[59:56];
  assign bus_hi_nz4_c[7] = |bus_adr_o[63:60];
  assign bus_hi_nz16_c[0]= |bus_hi_nz4_c[3:0];
  assign bus_hi_nz16_c[1]= |bus_hi_nz4_c[7:4];
  assign bus_hi_zero_c   = ~(bus_hi_nz16_c[0] | bus_hi_nz16_c[1]);
  assign bus_bram_lo_c   = (bus_adr_o[31:14] == 18'h20000); // 16 KiB Stage-0 BootROM (`0x8000_0000..0x8000_3FFF`)
  assign bus_mmio_base_c = (bus_adr_o[31:20] == 12'h100) && (bus_adr_o[15:8] == 8'h00);

  always_comb begin : comb_addr_dec
    slv_sel_o = SLV_NONE;
    if (bus_hi_zero_c) begin
      if (bus_adr_o[31:30] == 2'b01) begin
        slv_sel_o = SLV_DDR3;      // 0x4000_0000..0x7FFF_FFFF (1 GiB DDR3)
      end else if (bus_adr_o[31:23] == 9'b0010_0000_0) begin
        slv_sel_o = SLV_FLASH_XIP; // 0x2000_0000..0x207F_FFFF (8 MiB Hardware SPI Flash XIP)
      end else if (bus_bram_lo_c) begin
        slv_sel_o = SLV_BRAM;      // 0x8000_0000..0x8000_3FFF (16 KiB Stage-0 BootROM)
      end else if (bus_adr_o[31:16] == 16'h0200) begin
        slv_sel_o = SLV_CLINT;
      end else if (bus_adr_o[31:22] == 10'b0000_1100_00) begin
        slv_sel_o = SLV_PLIC;      // 0x0C00_0000..0x0C3F_FFFF (4 MiB PLIC v1.0)
      end else if (bus_adr_o[31:12] == 20'h10001) begin
        slv_sel_o = SLV_UART16550; // 0x1000_1000..0x1000_1FFF (NS16550A mmio32)
      end else if (bus_adr_o[31:12] == 20'h10050) begin
        slv_sel_o = SLV_L0;        // 0x1005_0000..0x1005_0FFF (PMUs + SYSMON)
      end else if (bus_adr_o[31:12] == 20'h10060) begin
        slv_sel_o = SLV_HYPERPIO;  // 0x1006_0000..0x1006_0FFF (HyperPIO v2.1)
      end else if (bus_mmio_base_c) begin
        case (bus_adr_o[19:16])
          4'h0:    slv_sel_o = SLV_CONSOLE;
          4'h1:    slv_sel_o = SLV_LCD;
          4'h2:    slv_sel_o = SLV_GPIO;
          4'h3:    slv_sel_o = SLV_WS2812;
          4'h4:    slv_sel_o = SLV_FLASH;
          4'h5:    slv_sel_o = SLV_L0;
          default: slv_sel_o = SLV_NONE;
        endcase
      end
    end
  end

  assign bus_req_active_o = bus_cyc_c && bus_stb_c && !arb_busy_q;
  assign bus_busy_o       = arb_busy_q;
  assign bus_busy_slv_o   = slv_rsp_q;
  assign bus_stall_o      = (bus_hi_zero_c && (bus_adr_o[31:30] == 2'b01) && ddr_stall_i) ||
                            (bus_hi_zero_c && (bus_adr_o[31:12] == 20'h10060) && hpio_stall_i);

  logic        bus_ack_c, bus_err_c;
  logic [63:0] bus_dat_s2m_c;

  always_comb begin : comb_bus_rsp
    unique case (slv_rsp_q)
      SLV_BRAM:      begin bus_ack_c = bram_ack_i;    bus_err_c = bram_err_i;     bus_dat_s2m_c = bram_dat_i;    end
      SLV_DDR3:      begin bus_ack_c = ddr_ack_i;     bus_err_c = ddr_err_i;      bus_dat_s2m_c = ddr_dat_i;     end
      SLV_CLINT:     begin bus_ack_c = clint_ack_i;   bus_err_c = 1'b0;           bus_dat_s2m_c = clint_dat_i;   end
      SLV_CONSOLE:   begin bus_ack_c = con_ack_i;     bus_err_c = con_err_i;      bus_dat_s2m_c = con_dat_i;     end
      SLV_LCD:       begin bus_ack_c = lcd_ack_i;     bus_err_c = lcd_err_i;      bus_dat_s2m_c = lcd_dat_i;     end
      SLV_GPIO:      begin bus_ack_c = gpio_ack_i;    bus_err_c = gpio_err_i;     bus_dat_s2m_c = gpio_dat_i;    end
      SLV_WS2812:    begin bus_ack_c = ws_ack_i;      bus_err_c = ws_err_i;       bus_dat_s2m_c = ws_dat_i;      end
      SLV_FLASH:     begin bus_ack_c = fl_ack_i;      bus_err_c = fl_err_i;       bus_dat_s2m_c = fl_dat_i;      end
      SLV_L0:        begin bus_ack_c = l0_mmio_ack_i; bus_err_c = 1'b0;           bus_dat_s2m_c = l0_mmio_dat_i; end
      SLV_FLASH_XIP: begin bus_ack_c = xip_ack_i;     bus_err_c = xip_err_i;      bus_dat_s2m_c = xip_dat_i;     end
      SLV_PLIC:      begin bus_ack_c = plic_ack_i;    bus_err_c = 1'b0;           bus_dat_s2m_c = plic_dat_i;    end
      SLV_UART16550: begin bus_ack_c = u16550_ack_i;  bus_err_c = 1'b0;           bus_dat_s2m_c = u16550_dat_i;  end
      SLV_HYPERPIO:  begin bus_ack_c = hpio_ack_i;    bus_err_c = hpio_err_i;     bus_dat_s2m_c = hpio_dat_i;    end
      default:       begin bus_ack_c = 1'b0;          bus_err_c = unmapped_err_q; bus_dat_s2m_c = 64'd0;         end
    endcase
  end

  assign dma_wb_stall_o = (!grant_dma_c) || bus_stall_o;
  assign cpu_wb_stall_o = ( grant_dma_c) || bus_stall_o;
  assign dma_wb_ack_o   = arb_busy_q &&  arb_owner_q && bus_ack_c;
  assign dma_wb_err_o   = arb_busy_q &&  arb_owner_q && bus_err_c;
  assign dma_wb_dat_o   = bus_dat_s2m_c;
  assign cpu_wb_ack_o   = arb_busy_q && !arb_owner_q && bus_ack_c;
  assign cpu_wb_err_o   = arb_busy_q && !arb_owner_q && bus_err_c;
  assign cpu_wb_dat_o   = bus_dat_s2m_c;

  always_ff @(posedge clk_i) begin : ff_wb_arb
    if (rst_i) begin
      arb_busy_q     <= 1'b0;
      arb_owner_q    <= 1'b0;
      slv_rsp_q      <= SLV_NONE;
      unmapped_err_q <= 1'b0;
    end else begin
      unmapped_err_q <= 1'b0;
      if (!arb_busy_q) begin
        if (bus_cyc_c && bus_stb_c && !bus_stall_o) begin
          arb_busy_q  <= 1'b1;
          arb_owner_q <= grant_dma_c;
          slv_rsp_q   <= slv_sel_o;
          if (slv_sel_o == SLV_NONE) unmapped_err_q <= 1'b1;
        end
      end else if (bus_ack_c || bus_err_c) begin
        arb_busy_q <= 1'b0;
      end
    end
  end

endmodule : tang_wb_interconnect

`default_nettype wire
`endif // TANG_WB_INTERCONNECT_SV_
