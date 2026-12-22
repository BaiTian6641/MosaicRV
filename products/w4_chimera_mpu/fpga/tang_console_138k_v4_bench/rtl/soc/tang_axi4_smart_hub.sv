// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_axi4_smart_hub.sv -- 64-Bit AXI4 Smart Bus Hub (`DATA_W = 64`,
// `STRB_W = 8`, `ADDR_W = 64`) for Sipeed Tang Console 138K Mini Mosaic RV v4.1.
//
// Directly adapted from BaiTian6641/SoC_IPs (`interconnect/crossbars/axi4_xbar.sv`
// + `interconnect/smart_switch/smart_switch_interconnect.sv`, Apache-2.0) and
// widened natively to 64 bits with ZERO 32-bit narrowing:
//   * True Non-Blocking Split Write (`AW/W/B`) & Read (`AR/R`) Switch Planes
//     supporting concurrent I-Side reads, D-Side reads, Posted-STB writes, and
//     ST7735S LCD DMA reads with independent INCR bursts & decoupled AW/W.
//   * Per-Slave `SoC_IPs` `rr_arbiter` with Dynamic QoS + Anti-Starvation Aging
//     (`AGING_MAX = 16`):
//       - M2 ST7735S LCD DMA       : QoS 12 (zero LCD underrun)
//       - M0 CPU I-Fetch Demand    : QoS 10
//       - M1 CPU D-Load Demand     : QoS 10
//       - M1 CPU Posted-STB Write  : QoS  6 (decoupled zero-bubble skid slice!)
//       - XIP Prefetch (downstream): QoS  2 (yields to demand/MMIO)
//   * Zero-Bubble `skid_buffer` Register Slices (`tang_axi4_reg_slice64`) on
//     master & slave boundaries (`PIPE_MASTER`, `PIPE_MASTER_WR`, `PIPE_SLAVE`).
//   * Watchdog Timeout Protection (`TIMEOUT_CYCLES`, sticky `timeout_alert_o`),
//     4KB-Boundary & Illegal-Burst (`SLVERR`) + Unmapped (`DECERR`) Responder,
//     and 64-Bit Hardware Telemetry (`perf_txn_cnt_o`, `perf_err_cnt_o`).
//   * Clean 2-Tier Topology (4 Fast Slave Ports):
//       - SLV0 (`0x4000_0000..0x7FFF_FFFF`): On-Chip Main SRAM / L2 / DDR3 (+256b L0 fill!)
//       - SLV1 (`0x2000_0000..0x20FF_FFFF` Flash CS0#, `0x3000_0000..0x30FF_FFFF` PSRAM CS1#):
//         32 KiB Hardware Dual-CS XIP/PSRAM Cache+Prefetch (full R/W + 256b fill!)
//       - SLV2 (`0x8000_0000..0x8000_3FFF`): 16 KiB Stage-0 BootROM (Port B)
//       - SLV3 (`0x0200_0000`, `0x1000_0000..0x1005_00FF`): MMIO Sub-Bridge
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod.
// Clean under Verilator `-Wall`, Yosys, and GowinSynthesis SV2017.
// ============================================================================

`ifndef TANG_AXI4_SMART_HUB_SV_
`define TANG_AXI4_SMART_HUB_SV_

`default_nettype none

module tang_axi4_smart_hub #(
    parameter bit          PIPE_MASTER    = 1'b0,
    parameter bit          PIPE_MASTER_WR = 1'b1,   // Zero-bubble skid slice on async STB AW/W/B!
    parameter bit          PIPE_SLAVE     = 1'b0,
    parameter int unsigned AGING_MAX      = 16,
    parameter int unsigned TIMEOUT_CYCLES = 262144, // > full 64 KiB L2 dirty flush + DDR3 refresh
    parameter bit          EXT_DMA_EN     = 1'b1    // v5.6 M3 External Write-DMA -> SLV0 + snoop
) (
    input  logic         clk_i,
    input  logic         rst_i,
    input  logic         clear_ctrs_i,

    // ----------------------------------------------------------------- M0: CPU I-Side (Read-Only, QoS=10)
    input  logic         m0_arvalid_i,
    output logic         m0_arready_o,
    input  logic [63:0]  m0_araddr_i,
    input  logic [7:0]   m0_arlen_i,
    output logic         m0_rvalid_o,
    input  logic         m0_rready_i,
    output logic [63:0]  m0_rdata_o,
    output logic [1:0]   m0_rresp_o,
    output logic         m0_rlast_o,

    // ----------------------------------------------------------------- M1: CPU D-Side (Split R QoS=10, W QoS=6)
    input  logic         m1_arvalid_i,
    output logic         m1_arready_o,
    input  logic [63:0]  m1_araddr_i,
    input  logic [7:0]   m1_arlen_i,
    output logic         m1_rvalid_o,
    input  logic         m1_rready_i,
    output logic [63:0]  m1_rdata_o,
    output logic [1:0]   m1_rresp_o,
    output logic         m1_rlast_o,
    output logic         m1_fill256_valid_o,
    output logic [255:0] m1_fill256_data_o,

    input  logic         m1_awvalid_i,
    output logic         m1_awready_o,
    input  logic [63:0]  m1_awaddr_i,
    input  logic         m1_wvalid_i,
    output logic         m1_wready_o,
    input  logic [63:0]  m1_wdata_i,
    input  logic [7:0]   m1_wstrb_i,
    input  logic         m1_wlast_i,
    output logic         m1_bvalid_o,
    input  logic         m1_bready_i,
    output logic [1:0]   m1_bresp_o,

    // ----------------------------------------------------------------- M2: ST7735S LCD DMA (Read-Only, QoS=12)
    input  logic         m2_arvalid_i,
    output logic         m2_arready_o,
    input  logic [63:0]  m2_araddr_i,
    output logic         m2_rvalid_o,
    input  logic         m2_rready_i,
    output logic [63:0]  m2_rdata_o,
    output logic [1:0]   m2_rresp_o,
    output logic         m2_rlast_o,

    // ----------------------------------------------------------------- M3: External Write-DMA (Write-Only -> SLV0)
    // v5.6: 64-bit INCR bursts (AWSIZE=3, AWLEN<=255, no 4 KiB crossing) into
    // SLV0 only. Each beat is committed to SLV0 as a single-beat write; after
    // the last committed beat of every 32B line the hub presents a 32B-aligned
    // `snoop_inv_*` request and HOLDS it until the CPU (L1D + Tile-L0) accepts
    // it. M3 `bvalid` is only raised after the LAST snoop is accepted.
    input  logic         m3_awvalid_i       = 1'b0,
    output logic         m3_awready_o,
    input  logic [63:0]  m3_awaddr_i        = 64'd0,
    input  logic [7:0]   m3_awlen_i         = 8'd0,
    input  logic [2:0]   m3_awsize_i        = 3'd3,
    input  logic [1:0]   m3_awburst_i       = 2'b01,
    input  logic         m3_wvalid_i        = 1'b0,
    output logic         m3_wready_o,
    input  logic [63:0]  m3_wdata_i         = 64'd0,
    input  logic [7:0]   m3_wstrb_i         = 8'd0,
    input  logic         m3_wlast_i         = 1'b0,
    output logic         m3_bvalid_o,
    input  logic         m3_bready_i        = 1'b1,
    output logic [1:0]   m3_bresp_o,

    // ----------------------------------------------------------------- CPU Snoop-Invalidate (valid/ready, hold until ready)
    output logic         snoop_inv_valid_o,
    output logic [63:0]  snoop_inv_pa_o,
    input  logic         snoop_inv_ready_i  = 1'b1,
    output logic [63:0]  ext_dma_beats_o,
    output logic [63:0]  ext_dma_snoops_o,
    // ----------------------------------------------------------------- SLV0: 64 KiB L2 / 1 GiB DDR3
    output logic         s0_arvalid_o,
    input  logic         s0_arready_i,
    output logic [29:0]  s0_araddr_o,
    output logic [7:0]   s0_arlen_o,
    output logic [1:0]   s0_arid_o,
    output logic         s0_aruser_dma_o,
    input  logic         s0_rvalid_i,
    output logic         s0_rready_o,
    input  logic [63:0]  s0_rdata_i,
    input  logic [1:0]   s0_rresp_i,
    input  logic         s0_rlast_i,
    input  logic [1:0]   s0_rid_i,
    input  logic         s0_fill256_valid_i,
    input  logic [255:0] s0_fill256_data_i,

    output logic         s0_awvalid_o,
    input  logic         s0_awready_i,
    output logic [29:0]  s0_awaddr_o,
    output logic [1:0]   s0_awid_o,
    output logic         s0_wvalid_o,
    input  logic         s0_wready_i,
    output logic [63:0]  s0_wdata_o,
    output logic [7:0]   s0_wstrb_o,
    input  logic         s0_bvalid_i,
    output logic         s0_bready_o,
    input  logic [1:0]   s0_bresp_i,
    input  logic [1:0]   s0_bid_i,

    // ----------------------------------------------------------------- SLV1: 32 KiB Dual-CS XIP Flash/PSRAM Cache
    output logic         s1_arvalid_o,
    input  logic         s1_arready_i,
    output logic [24:0]  s1_araddr_o,       // [24]=0 Flash CS0# (0x20xx), [24]=1 PSRAM CS1# (0x30xx)
    output logic [7:0]   s1_arlen_o,
    output logic [1:0]   s1_arid_o,
    input  logic         s1_rvalid_i,
    output logic         s1_rready_o,
    input  logic [63:0]  s1_rdata_i,
    input  logic [1:0]   s1_rresp_i,
    input  logic         s1_rlast_i,
    input  logic [1:0]   s1_rid_i,
    input  logic         s1_fill256_valid_i = 1'b0,
    input  logic [255:0] s1_fill256_data_i  = 256'd0,

    output logic         s1_awvalid_o,
    input  logic         s1_awready_i,
    output logic [24:0]  s1_awaddr_o,
    output logic [1:0]   s1_awid_o,
    output logic         s1_wvalid_o,
    input  logic         s1_wready_i,
    output logic [63:0]  s1_wdata_o,
    output logic [7:0]   s1_wstrb_o,
    input  logic         s1_bvalid_i,
    output logic         s1_bready_o,
    input  logic [1:0]   s1_bresp_i,
    input  logic [1:0]   s1_bid_i           = 2'd0,

    // ----------------------------------------------------------------- SLV2: 16 KiB BootROM Port B (WB)
    output logic         bram_wb_cyc_o,
    output logic         bram_wb_stb_o,
    output logic         bram_wb_we_o,
    output logic [31:0]  bram_wb_adr_o,
    output logic [63:0]  bram_wb_dat_o,
    output logic [7:0]   bram_wb_sel_o,
    input  logic         bram_wb_ack_i,
    input  logic         bram_wb_err_i,
    input  logic [63:0]  bram_wb_dat_i,

    // ----------------------------------------------------------------- SLV3: Low-Speed MMIO Sub-Bridge (WB)
    output logic         mmio_req_active_o,
    output logic         mmio_busy_o,
    output logic [3:0]   mmio_busy_slv_o,
    output logic         mmio_we_o,
    output logic [63:0]  mmio_adr_o,
    output logic [63:0]  mmio_dat_o,
    output logic [7:0]   mmio_sel_o,
    output logic [3:0]   mmio_slv_sel_o,
    output logic         spi_mmio_req_o,

    input  logic         fl_stall_i,
    input  logic         hpio_stall_i   = 1'b0,
    input  logic         clint_ack_i,                                 input logic [63:0] clint_dat_i,
    input  logic         con_ack_i,     input logic        con_err_i, input logic [63:0] con_dat_i,
    input  logic         lcd_ack_i,     input logic        lcd_err_i, input logic [63:0] lcd_dat_i,
    input  logic         gpio_ack_i,    input logic        gpio_err_i,input logic [63:0] gpio_dat_i,
    input  logic         ws_ack_i,      input logic        ws_err_i,  input logic [63:0] ws_dat_i,
    input  logic         fl_ack_i,      input logic        fl_err_i,  input logic [63:0] fl_dat_i,
    input  logic         l0_mmio_ack_i,                               input logic [63:0] l0_mmio_dat_i,
    input  logic         plic_ack_i     = 1'b0,                       input logic [63:0] plic_dat_i     = 64'd0,
    input  logic         u16550_ack_i   = 1'b0,                       input logic [63:0] u16550_dat_i   = 64'd0,
    input  logic         hpio_ack_i     = 1'b0, input logic hpio_err_i = 1'b0, input logic [63:0] hpio_dat_i = 64'd0,

    // ----------------------------------------------------------------- Smart Hub Telemetry & Watchdog
    output logic [63:0]  perf_txn_cnt_o,
    output logic [63:0]  perf_err_cnt_o,
    output logic         timeout_alert_o
);

  localparam int unsigned NUM_MASTERS = 3;
  localparam int unsigned NUM_SLAVES  = 4;
  localparam int unsigned ERR_SLAVE   = NUM_SLAVES; // 3'd4
  localparam int unsigned M_IDX_W     = 2;
  localparam int unsigned S_IDX_W     = 3;

  localparam logic [1:0] AXI_BURST_INCR  = 2'b01;
  localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

  // Explicit QoS Tiers (BaiTian6641/SoC_IPs Dynamic QoS + Anti-Starvation Aging!)
  localparam logic [3:0] QOS_LCD_DMA     = 4'd12;
  localparam logic [3:0] QOS_CPU_DEMAND  = 4'd10;
  localparam logic [3:0] QOS_CPU_STB_WR  = 4'd6;

  // Low-Speed MMIO Sub-Slave IDs (matches tang_console_138k_soc_top & tang_wb_interconnect!)
  localparam logic [3:0] MMIO_NONE      = 4'd0;
  localparam logic [3:0] MMIO_CLINT     = 4'd3;
  localparam logic [3:0] MMIO_CONSOLE   = 4'd4;
  localparam logic [3:0] MMIO_LCD       = 4'd5;
  localparam logic [3:0] MMIO_GPIO      = 4'd6;
  localparam logic [3:0] MMIO_WS2812    = 4'd7;
  localparam logic [3:0] MMIO_FLASH     = 4'd8;
  localparam logic [3:0] MMIO_L0        = 4'd9;
  localparam logic [3:0] MMIO_PLIC      = 4'd11;
  localparam logic [3:0] MMIO_UART16550 = 4'd12;
  localparam logic [3:0] MMIO_HYPERPIO  = 4'd13;

  wire rst_ni = !rst_i;

  // =========================================================================
  // 1. 64-Bit AXI4 Address & Burst Legality Helpers (SoC_IPs AMBA A3.4 Rules)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [3:0] decode_mmio_sub(input logic [63:0] a);
    if (a[63:32] != 32'd0)                     return MMIO_NONE;
    if (a[31:16] == 16'h0200)                  return MMIO_CLINT;
    if (a[31:22] == 10'b0000_1100_00)          return MMIO_PLIC;      // 0x0C00_0000..0x0C3F_FFFF (4 MiB PLIC v1.0)
    if (a[31:8]  == 24'h1000_00)               return MMIO_CONSOLE;
    if (a[31:12] == 20'h10001)                 return MMIO_UART16550; // 0x1000_1000..0x1000_1FFF (NS16550A mmio32)
    if (a[31:8]  == 24'h1001_00)               return MMIO_LCD;
    if (a[31:8]  == 24'h1002_00)               return MMIO_GPIO;
    if (a[31:8]  == 24'h1003_00)               return MMIO_WS2812;
    if (a[31:8]  == 24'h1004_00)               return MMIO_FLASH;
    if (a[31:12] == 20'h10050)                 return MMIO_L0;        // 0x1005_0000..0x1005_0FFF (PMUs + SYSMON)
    if (a[31:12] == 20'h10060)                 return MMIO_HYPERPIO;  // 0x1006_0000..0x1006_0FFF (HyperPIO v2.1)
    return MMIO_NONE;
  endfunction

  function automatic logic [S_IDX_W-1:0] decode_target64(
      input logic [63:0] addr,
      input logic [7:0]  len
  );
    // All internal masters use fixed 64-bit (`size=3`) INCR bursts -> lean 4KB boundary check!
    if ((len != 8'd0) && ({1'b0, addr[11:3]} + {2'd0, len} >= 10'd512)) begin
      return S_IDX_W'(ERR_SLAVE);
    end
    if ((addr[63:32] == 32'd0) && (addr[31:30] == 2'b01)) return 3'd0; // SLV0: On-Chip Main SRAM / L2 / DDR3
    if ((addr[63:32] == 32'd0) && ((addr[31:24] == 8'h20) || (addr[31:24] == 8'h30))) return 3'd1; // SLV1: 16 MiB Flash (0x20xx) + 16 MiB QSPI PSRAM (0x30xx)
    if ((addr[63:32] == 32'd0) && (addr[31:14] == 18'h20000)) return 3'd2; // SLV2: 16 KiB BootROM
    if ((len == 8'd0) && (decode_mmio_sub(addr) != MMIO_NONE)) return 3'd3; // SLV3: MMIO Peripheral Sub-Bridge (single-beat)
    return S_IDX_W'(ERR_SLAVE);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // =========================================================================
  // 2. Zero-Bubble Master & Slave Register Slices (`tang_axi4_reg_slice64`)
  // =========================================================================
  // Master-side internal arrays (post master slice)
  logic [NUM_MASTERS-1:0][3:0]  ms_awid, ms_awqos, ms_arid, ms_arqos, mm_bid, mm_rid;
  logic [NUM_MASTERS-1:0][63:0] ms_awaddr, ms_wdata, ms_araddr, mm_rdata;
  logic [NUM_MASTERS-1:0][7:0]  ms_awlen, ms_wstrb, ms_arlen;
  logic [NUM_MASTERS-1:0][2:0]  ms_awsize, ms_arsize;
  logic [NUM_MASTERS-1:0][1:0]  ms_awburst, ms_arburst, mm_bresp, mm_rresp;
  logic [NUM_MASTERS-1:0]       ms_awvalid, mm_awready, ms_wlast, ms_wvalid, mm_wready;
  logic [NUM_MASTERS-1:0]       mm_bvalid, ms_bready, ms_arvalid, mm_arready, mm_rlast, mm_rvalid, ms_rready;

  // Slave-side internal arrays (pre slave slice -> post slave slice)
  logic [NUM_SLAVES-1:0][3:0]   sm_awid, sm_awqos, sm_arid, sm_arqos, ss_bid, ss_rid;
  logic [NUM_SLAVES-1:0][63:0]  sm_awaddr, sm_wdata, sm_araddr, ss_rdata;
  logic [NUM_SLAVES-1:0][7:0]   sm_awlen, sm_wstrb, sm_arlen;
  logic [NUM_SLAVES-1:0][2:0]   sm_awsize, sm_arsize;
  logic [NUM_SLAVES-1:0][1:0]   sm_awburst, sm_arburst, ss_bresp, ss_rresp;
  logic [NUM_SLAVES-1:0]        sm_awvalid, ss_awready, sm_wlast, sm_wvalid, ss_wready;
  logic [NUM_SLAVES-1:0]        ss_bvalid, sm_bready, sm_arvalid, ss_arready, ss_rlast, ss_rvalid, sm_rready;

  logic [NUM_SLAVES-1:0][3:0]   so_awid, so_awqos, so_arid, so_arqos, si_bid, si_rid;
  logic [NUM_SLAVES-1:0][63:0]  so_awaddr, so_wdata, so_araddr, si_rdata;
  logic [NUM_SLAVES-1:0][7:0]   so_awlen, so_wstrb, so_arlen;
  logic [NUM_SLAVES-1:0][2:0]   so_awsize, so_arsize;
  logic [NUM_SLAVES-1:0][1:0]   so_awburst, so_arburst, si_bresp, si_rresp;
  logic [NUM_SLAVES-1:0]        so_awvalid, si_awready, so_wlast, so_wvalid, si_wready;
  logic [NUM_SLAVES-1:0]        si_bvalid, so_bready, so_arvalid, si_arready, si_rlast, si_rvalid, so_rready;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        m0_awr_u, m0_wr_u, m0_bv_u, m0_ru_u;
  logic [3:0]  m0_bid_u, m0_rid_u, m1_bid_u, m1_rid_u, m2_bid_u, m2_rid_u;
  logic [1:0]  m0_bresp_u, m2_bresp_u;
  logic        m2_awr_u, m2_wr_u, m2_bv_u, m2_ru_u;
  logic [NUM_SLAVES-1:0] s_ru_u;
  /* verilator lint_on UNUSEDSIGNAL */
`ifdef GOWIN_FPGA_FIT
  logic        m1_ru_u;
`else
  logic [256:0] mm_ruser1_c, m1_ruser_w;
`endif

  // M0 Slice (CPU I-Side Read-Only, QoS = 10; bypassed -> saves 196 FFs + 70 LUTs & -1c I$ refill!)
  tang_axi4_reg_slice64 #(.BYPASS(1'b1)) u_m0_slice (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .s_awid_i(4'd0), .s_awaddr_i(64'd0), .s_awlen_i(8'd0), .s_awsize_i(3'd3),
      .s_awburst_i(AXI_BURST_INCR), .s_awqos_i(4'd0), .s_awvalid_i(1'b0), .s_awready_o(m0_awr_u),
      .s_wdata_i(64'd0), .s_wstrb_i(8'd0), .s_wlast_i(1'b1), .s_wvalid_i(1'b0), .s_wready_o(m0_wr_u),
      .s_bid_o(m0_bid_u), .s_bresp_o(m0_bresp_u), .s_bvalid_o(m0_bv_u), .s_bready_i(1'b1),
      .s_arid_i(4'd0), .s_araddr_i(m0_araddr_i), .s_arlen_i(m0_arlen_i), .s_arsize_i(3'd3),
      .s_arburst_i(AXI_BURST_INCR), .s_arqos_i(QOS_CPU_DEMAND), .s_arvalid_i(m0_arvalid_i), .s_arready_o(m0_arready_o),
      .s_rid_o(m0_rid_u), .s_rdata_o(m0_rdata_o), .s_rresp_o(m0_rresp_o), .s_rlast_o(m0_rlast_o), .s_ruser_o(m0_ru_u),
      .s_rvalid_o(m0_rvalid_o), .s_rready_i(m0_rready_i),
      .m_awid_o(ms_awid[0]), .m_awaddr_o(ms_awaddr[0]), .m_awlen_o(ms_awlen[0]), .m_awsize_o(ms_awsize[0]),
      .m_awburst_o(ms_awburst[0]), .m_awqos_o(ms_awqos[0]), .m_awvalid_o(ms_awvalid[0]), .m_awready_i(mm_awready[0]),
      .m_wdata_o(ms_wdata[0]), .m_wstrb_o(ms_wstrb[0]), .m_wlast_o(ms_wlast[0]), .m_wvalid_o(ms_wvalid[0]), .m_wready_i(mm_wready[0]),
      .m_bid_i(mm_bid[0]), .m_bresp_i(mm_bresp[0]), .m_bvalid_i(mm_bvalid[0]), .m_bready_o(ms_bready[0]),
      .m_arid_o(ms_arid[0]), .m_araddr_o(ms_araddr[0]), .m_arlen_o(ms_arlen[0]), .m_arsize_o(ms_arsize[0]),
      .m_arburst_o(ms_arburst[0]), .m_arqos_o(ms_arqos[0]), .m_arvalid_o(ms_arvalid[0]), .m_arready_i(mm_arready[0]),
      .m_rid_i(mm_rid[0]), .m_rdata_i(mm_rdata[0]), .m_rresp_i(mm_rresp[0]), .m_rlast_i(mm_rlast[0]), .m_ruser_i(1'b0),
      .m_rvalid_i(mm_rvalid[0]), .m_rready_o(ms_rready[0])
  );

  // M1 Slice (CPU D-Side Split R QoS = 10 + optional 257b L0 Fill Sideband, Posted-STB Write QoS = 6!)
  tang_axi4_reg_slice64 #(
`ifdef GOWIN_FPGA_FIT
      .R_USER_W  (1),
`else
      .R_USER_W  (257),
`endif
      .BYPASS_AW (!PIPE_MASTER_WR),
      .BYPASS_W  (!PIPE_MASTER_WR),
      .BYPASS_B  (!PIPE_MASTER_WR),
      .BYPASS_AR (!PIPE_MASTER),
      .BYPASS_R  (!PIPE_MASTER)
  ) u_m1_slice (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .s_awid_i(4'd1), .s_awaddr_i(m1_awaddr_i), .s_awlen_i(8'd0), .s_awsize_i(3'd3),
      .s_awburst_i(AXI_BURST_INCR), .s_awqos_i(QOS_CPU_STB_WR), .s_awvalid_i(m1_awvalid_i), .s_awready_o(m1_awready_o),
      .s_wdata_i(m1_wdata_i), .s_wstrb_i(m1_wstrb_i), .s_wlast_i(m1_wlast_i), .s_wvalid_i(m1_wvalid_i), .s_wready_o(m1_wready_o),
      .s_bid_o(m1_bid_u), .s_bresp_o(m1_bresp_o), .s_bvalid_o(m1_bvalid_o), .s_bready_i(m1_bready_i),
      .s_arid_i(4'd1), .s_araddr_i(m1_araddr_i), .s_arlen_i(m1_arlen_i), .s_arsize_i(3'd3),
      .s_arburst_i(AXI_BURST_INCR), .s_arqos_i(QOS_CPU_DEMAND), .s_arvalid_i(m1_arvalid_i), .s_arready_o(m1_arready_o),
`ifdef GOWIN_FPGA_FIT
      .s_rid_o(m1_rid_u), .s_rdata_o(m1_rdata_o), .s_rresp_o(m1_rresp_o), .s_rlast_o(m1_rlast_o), .s_ruser_o(m1_ru_u),
`else
      .s_rid_o(m1_rid_u), .s_rdata_o(m1_rdata_o), .s_rresp_o(m1_rresp_o), .s_rlast_o(m1_rlast_o), .s_ruser_o(m1_ruser_w),
`endif
      .s_rvalid_o(m1_rvalid_o), .s_rready_i(m1_rready_i),
      .m_awid_o(ms_awid[1]), .m_awaddr_o(ms_awaddr[1]), .m_awlen_o(ms_awlen[1]), .m_awsize_o(ms_awsize[1]),
      .m_awburst_o(ms_awburst[1]), .m_awqos_o(ms_awqos[1]), .m_awvalid_o(ms_awvalid[1]), .m_awready_i(mm_awready[1]),
      .m_wdata_o(ms_wdata[1]), .m_wstrb_o(ms_wstrb[1]), .m_wlast_o(ms_wlast[1]), .m_wvalid_o(ms_wvalid[1]), .m_wready_i(mm_wready[1]),
      .m_bid_i(mm_bid[1]), .m_bresp_i(mm_bresp[1]), .m_bvalid_i(mm_bvalid[1]), .m_bready_o(ms_bready[1]),
      .m_arid_o(ms_arid[1]), .m_araddr_o(ms_araddr[1]), .m_arlen_o(ms_arlen[1]), .m_arsize_o(ms_arsize[1]),
      .m_arburst_o(ms_arburst[1]), .m_arqos_o(ms_arqos[1]), .m_arvalid_o(ms_arvalid[1]), .m_arready_i(mm_arready[1]),
`ifdef GOWIN_FPGA_FIT
      .m_rid_i(mm_rid[1]), .m_rdata_i(mm_rdata[1]), .m_rresp_i(mm_rresp[1]), .m_rlast_i(mm_rlast[1]), .m_ruser_i(1'b0),
`else
      .m_rid_i(mm_rid[1]), .m_rdata_i(mm_rdata[1]), .m_rresp_i(mm_rresp[1]), .m_rlast_i(mm_rlast[1]), .m_ruser_i(mm_ruser1_c),
`endif
      .m_rvalid_i(mm_rvalid[1]), .m_rready_o(ms_rready[1])
  );

  // M2 Slice (ST7735S LCD DMA Read-Only, QoS = 12; bypassed -> saves 256 FFs + 141 LUTs!)
  tang_axi4_reg_slice64 #(.BYPASS(1'b1)) u_m2_slice (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .s_awid_i(4'd2), .s_awaddr_i(64'd0), .s_awlen_i(8'd0), .s_awsize_i(3'd3),
      .s_awburst_i(AXI_BURST_INCR), .s_awqos_i(4'd0), .s_awvalid_i(1'b0), .s_awready_o(m2_awr_u),
      .s_wdata_i(64'd0), .s_wstrb_i(8'd0), .s_wlast_i(1'b1), .s_wvalid_i(1'b0), .s_wready_o(m2_wr_u),
      .s_bid_o(m2_bid_u), .s_bresp_o(m2_bresp_u), .s_bvalid_o(m2_bv_u), .s_bready_i(1'b1),
      .s_arid_i(4'd2), .s_araddr_i(m2_araddr_i), .s_arlen_i(8'd0), .s_arsize_i(3'd3),
      .s_arburst_i(AXI_BURST_INCR), .s_arqos_i(QOS_LCD_DMA), .s_arvalid_i(m2_arvalid_i), .s_arready_o(m2_arready_o),
      .s_rid_o(m2_rid_u), .s_rdata_o(m2_rdata_o), .s_rresp_o(m2_rresp_o), .s_rlast_o(m2_rlast_o), .s_ruser_o(m2_ru_u),
      .s_rvalid_o(m2_rvalid_o), .s_rready_i(m2_rready_i),
      .m_awid_o(ms_awid[2]), .m_awaddr_o(ms_awaddr[2]), .m_awlen_o(ms_awlen[2]), .m_awsize_o(ms_awsize[2]),
      .m_awburst_o(ms_awburst[2]), .m_awqos_o(ms_awqos[2]), .m_awvalid_o(ms_awvalid[2]), .m_awready_i(mm_awready[2]),
      .m_wdata_o(ms_wdata[2]), .m_wstrb_o(ms_wstrb[2]), .m_wlast_o(ms_wlast[2]), .m_wvalid_o(ms_wvalid[2]), .m_wready_i(mm_wready[2]),
      .m_bid_i(mm_bid[2]), .m_bresp_i(mm_bresp[2]), .m_bvalid_i(mm_bvalid[2]), .m_bready_o(ms_bready[2]),
      .m_arid_o(ms_arid[2]), .m_araddr_o(ms_araddr[2]), .m_arlen_o(ms_arlen[2]), .m_arsize_o(ms_arsize[2]),
      .m_arburst_o(ms_arburst[2]), .m_arqos_o(ms_arqos[2]), .m_arvalid_o(ms_arvalid[2]), .m_arready_i(mm_arready[2]),
      .m_rid_i(mm_rid[2]), .m_rdata_i(mm_rdata[2]), .m_rresp_i(mm_rresp[2]), .m_rlast_i(mm_rlast[2]), .m_ruser_i(1'b0),
      .m_rvalid_i(mm_rvalid[2]), .m_rready_o(ms_rready[2])
  );

  // Slave Slices (register high-fanout BSRAM slave S0 [L2] AW/W/AR; bypass S1 [XIP] for 0-extra-cycle .rodata!)
  genvar gs;
  generate
    for (gs = 0; gs < NUM_SLAVES; gs = gs + 1) begin : gen_s_slice
      tang_axi4_reg_slice64 #(
          .BYPASS_AW (!(PIPE_SLAVE && (gs == 0))),
          .BYPASS_W  (!(PIPE_SLAVE && (gs == 0))),
          .BYPASS_B  (1'b1),
          .BYPASS_AR (!(PIPE_SLAVE && (gs == 0))),
          .BYPASS_R  (1'b1)
      ) u_s_slice (
          .clk_i(clk_i), .rst_ni(rst_ni),
          .s_awid_i(sm_awid[gs]), .s_awaddr_i(sm_awaddr[gs]), .s_awlen_i(sm_awlen[gs]), .s_awsize_i(sm_awsize[gs]),
          .s_awburst_i(sm_awburst[gs]), .s_awqos_i(sm_awqos[gs]), .s_awvalid_i(sm_awvalid[gs]), .s_awready_o(ss_awready[gs]),
          .s_wdata_i(sm_wdata[gs]), .s_wstrb_i(sm_wstrb[gs]), .s_wlast_i(sm_wlast[gs]), .s_wvalid_i(sm_wvalid[gs]), .s_wready_o(ss_wready[gs]),
          .s_bid_o(ss_bid[gs]), .s_bresp_o(ss_bresp[gs]), .s_bvalid_o(ss_bvalid[gs]), .s_bready_i(sm_bready[gs]),
          .s_arid_i(sm_arid[gs]), .s_araddr_i(sm_araddr[gs]), .s_arlen_i(sm_arlen[gs]), .s_arsize_i(sm_arsize[gs]),
          .s_arburst_i(sm_arburst[gs]), .s_arqos_i(sm_arqos[gs]), .s_arvalid_i(sm_arvalid[gs]), .s_arready_o(ss_arready[gs]),
          .s_rid_o(ss_rid[gs]), .s_rdata_o(ss_rdata[gs]), .s_rresp_o(ss_rresp[gs]), .s_rlast_o(ss_rlast[gs]), .s_ruser_o(s_ru_u[gs]),
          .s_rvalid_o(ss_rvalid[gs]), .s_rready_i(sm_rready[gs]),
          .m_awid_o(so_awid[gs]), .m_awaddr_o(so_awaddr[gs]), .m_awlen_o(so_awlen[gs]), .m_awsize_o(so_awsize[gs]),
          .m_awburst_o(so_awburst[gs]), .m_awqos_o(so_awqos[gs]), .m_awvalid_o(so_awvalid[gs]), .m_awready_i(si_awready[gs]),
          .m_wdata_o(so_wdata[gs]), .m_wstrb_o(so_wstrb[gs]), .m_wlast_o(so_wlast[gs]), .m_wvalid_o(so_wvalid[gs]), .m_wready_i(si_wready[gs]),
          .m_bid_i(si_bid[gs]), .m_bresp_i(si_bresp[gs]), .m_bvalid_i(si_bvalid[gs]), .m_bready_o(so_bready[gs]),
          .m_arid_o(so_arid[gs]), .m_araddr_o(so_araddr[gs]), .m_arlen_o(so_arlen[gs]), .m_arsize_o(so_arsize[gs]),
          .m_arburst_o(so_arburst[gs]), .m_arqos_o(so_arqos[gs]), .m_arvalid_o(so_arvalid[gs]), .m_arready_i(si_arready[gs]),
          .m_rid_i(si_rid[gs]), .m_rdata_i(si_rdata[gs]), .m_rresp_i(si_rresp[gs]), .m_rlast_i(si_rlast[gs]), .m_ruser_i(1'b0),
          .m_rvalid_i(si_rvalid[gs]), .m_rready_o(so_rready[gs])
      );
    end
  endgenerate

  // =========================================================================
  // 3. Per-Master Split Write & Read Trackers + Per-Slave QoS `rr_arbiter` + Watchdog
  // =========================================================================
  logic [NUM_MASTERS-1:0]              wr_busy_q, rd_busy_q;
  logic [NUM_MASTERS-1:0][S_IDX_W-1:0] wr_tgt_q,  rd_tgt_q;
  logic [NUM_MASTERS-1:0]              wr_aw_sent_q, wr_w_done_q, rd_ar_sent_q;

  logic [NUM_MASTERS-1:0][3:0]         err_wid_q, err_rid_q;
  logic [NUM_MASTERS-1:0][7:0]         err_rlen_q;
  logic [NUM_MASTERS-1:0]              err_bvalid_q, err_rvalid_q;
  logic [NUM_MASTERS-1:0]              err_wslverr_q, err_rslverr_q;
`ifndef GOWIN_FPGA_FIT
  logic [NUM_MASTERS-1:0]              err_rtimeout_q;
  logic [NUM_SLAVES-1:0]               slv_rd_quarantine_q;
  logic [NUM_SLAVES-1:0]               slv_wr_quarantine_q;
  logic [NUM_SLAVES-1:0]               slv_wr_q_send_w_q;
`else
  wire  [NUM_MASTERS-1:0]              err_rtimeout_q      = '0;
  wire  [NUM_SLAVES-1:0]               slv_rd_quarantine_q = '0;
  wire  [NUM_SLAVES-1:0]               slv_wr_quarantine_q = '0;
  wire  [NUM_SLAVES-1:0]               slv_wr_q_send_w_q   = '0;
`endif

  logic [NUM_SLAVES-1:0][NUM_MASTERS-1:0] s_wr_req, s_wr_gnt, s_rd_req, s_rd_gnt;
  logic [NUM_SLAVES-1:0][M_IDX_W-1:0]     s_wr_win, s_rd_win;
  logic [NUM_SLAVES-1:0]                  s_wr_vld, s_rd_vld;
`ifndef GOWIN_FPGA_FIT
  logic [NUM_SLAVES-1:0][18:0]            s_wr_wdog_q, s_rd_wdog_q;
`endif
  logic [NUM_SLAVES-1:0]                  s_wr_timeout, s_rd_timeout;

  genvar s_i, m_i;
  generate
    for (s_i = 0; s_i < NUM_SLAVES; s_i = s_i + 1) begin : gen_slave_arbs
      for (m_i = 0; m_i < NUM_MASTERS; m_i = m_i + 1) begin : gen_s_reqs
        // [R2-A0-P2-01]: Do NOT gate s_*_req by !slv_*_quarantine_q; quarantined-slave requests
        // fast-terminate via ERR_SLAVE (SLVERR) while downstream sm_arvalid/awvalid remain 0
        // and sm_rready/bready=1 keep sinking late orphans (ZERO Txn #2 master deadlock!).
        assign s_wr_req[s_i][m_i] = wr_busy_q[m_i] && (wr_tgt_q[m_i] == S_IDX_W'(s_i));
`ifdef GOWIN_FPGA_FIT
        assign s_rd_req[s_i][m_i] = ((m_i == 2) && (s_i != 0))
                                  ? 1'b0
                                  : (rd_busy_q[m_i] && (rd_tgt_q[m_i] == S_IDX_W'(s_i)));
`else
        assign s_rd_req[s_i][m_i] = rd_busy_q[m_i] && (rd_tgt_q[m_i] == S_IDX_W'(s_i));
`endif
      end

`ifdef GOWIN_FPGA_FIT
      assign s_wr_timeout[s_i] = 1'b0;
      assign s_rd_timeout[s_i] = 1'b0;
`else
      assign s_wr_timeout[s_i] = s_wr_vld[s_i] && (slv_wr_quarantine_q[s_i] ||
          ((TIMEOUT_CYCLES == 262144) ? s_wr_wdog_q[s_i][18] : (s_wr_wdog_q[s_i] >= 19'(TIMEOUT_CYCLES))));
      assign s_rd_timeout[s_i] = s_rd_vld[s_i] && (slv_rd_quarantine_q[s_i] ||
          ((TIMEOUT_CYCLES == 262144) ? s_rd_wdog_q[s_i][18] : (s_rd_wdog_q[s_i] >= 19'(TIMEOUT_CYCLES))));
`endif

`ifndef GOWIN_FPGA_FIT
      wire s_wr_done_c = (s_wr_vld[s_i] && !slv_wr_quarantine_q[s_i] && ss_bvalid[s_i] && sm_bready[s_i]) || s_wr_timeout[s_i];
`endif
      wire s_rd_done_c = (s_rd_vld[s_i] && !slv_rd_quarantine_q[s_i] && ss_rvalid[s_i] && sm_rready[s_i] && ss_rlast[s_i]) || s_rd_timeout[s_i];

`ifdef GOWIN_FPGA_FIT
      // GW5AST-138B FPGA-Fit: M0 (I-fetch) and M2 (LCD DMA) are read-only; M1 (D-side) is the sole writer.
      assign s_wr_gnt[s_i] = {1'b0, s_wr_req[s_i][1], 1'b0};
      assign s_wr_win[s_i] = 2'd1;
      assign s_wr_vld[s_i] = s_wr_req[s_i][1];
`else
      rr_arbiter #(
          .N            (NUM_MASTERS),
          .ENABLE_AGING (1'b1),
          .AGING_MAX    (AGING_MAX)
      ) u_wr_arb (
          .clk_i   (clk_i),
          .rst_ni  (rst_ni),
          .req_i   (s_wr_req[s_i]),
          .qos_i   (ms_awqos),
          .lock_i  (s_wr_vld[s_i] && !s_wr_done_c),
          .ack_i   (s_wr_done_c),
          .gnt_o   (s_wr_gnt[s_i]),
          .idx_o   (s_wr_win[s_i]),
          .valid_o (s_wr_vld[s_i])
      );
`endif

      rr_arbiter #(
          .N            (NUM_MASTERS),
`ifdef GOWIN_FPGA_FIT
          .ENABLE_AGING (1'b0),
`else
          .ENABLE_AGING (1'b1),
`endif
          .AGING_MAX    (AGING_MAX)
      ) u_rd_arb (
          .clk_i   (clk_i),
          .rst_ni  (rst_ni),
          .req_i   (s_rd_req[s_i]),
          .qos_i   (ms_arqos),
          .lock_i  (s_rd_vld[s_i] && !s_rd_done_c),
          .ack_i   (s_rd_done_c),
          .gnt_o   (s_rd_gnt[s_i]),
          .idx_o   (s_rd_win[s_i]),
          .valid_o (s_rd_vld[s_i])
      );

`ifndef GOWIN_FPGA_FIT
      always_ff @(posedge clk_i) begin : ff_wdog
        if (!rst_ni) begin
          s_wr_wdog_q[s_i] <= 19'd0;
          s_rd_wdog_q[s_i] <= 19'd0;
        end else begin
          // Only tick watchdog while slave has not yet presented a valid response (never on master RREADY/BREADY stall!)
          if (s_wr_vld[s_i] && !s_wr_done_c) begin
            if (!ss_bvalid[s_i]) s_wr_wdog_q[s_i] <= s_wr_wdog_q[s_i] + 19'd1;
          end else begin
            s_wr_wdog_q[s_i] <= 19'd0;
          end
          if (s_rd_vld[s_i] && !s_rd_done_c) begin
            if (!ss_rvalid[s_i]) s_rd_wdog_q[s_i] <= s_rd_wdog_q[s_i] + 19'd1;
          end else begin
            s_rd_wdog_q[s_i] <= 19'd0;
          end
        end
      end
`endif
    end
  endgenerate

  // =========================================================================
  // 4. Split-Plane Non-Blocking Crossbar Switch Matrix
  //    Factored into 5 direction/channel-disjoint combinational blocks so
  //    forward M->S valid muxes (`sm_*`) and reverse S->M ready/response muxes
  //    (`mm_*`) form a strict DAG even when all slices are bypassed.
  // =========================================================================
  always_comb begin : comb_sw_m2s_wr
    for (int s = 0; s < int'(NUM_SLAVES); s = s + 1) begin
      sm_awid[s]    = 4'd0;
      sm_awaddr[s]  = 64'd0;
      sm_awlen[s]   = 8'd0;
      sm_awsize[s]  = 3'd3;
      sm_awburst[s] = AXI_BURST_INCR;
      sm_awqos[s]   = 4'd0;
      sm_awvalid[s] = 1'b0;
      sm_wdata[s]   = 64'd0;
      sm_wstrb[s]   = 8'd0;
      sm_wlast[s]   = 1'b1;
      sm_wvalid[s]  = 1'b0;
      sm_bready[s]  = 1'b0;

      if (slv_wr_quarantine_q[s]) begin
        // Quarantine sink: drain orphaned write response (and zero-strobe W if AW was sent without W)
        sm_wdata[s]  = 64'd0;
        sm_wstrb[s]  = 8'h00;
        sm_wlast[s]  = 1'b1;
        sm_wvalid[s] = slv_wr_q_send_w_q[s];
        sm_bready[s] = 1'b1;
      end else if (s_wr_vld[s] && !s_wr_timeout[s]) begin
`ifdef GOWIN_FPGA_FIT
        sm_awid[s]    = ms_awid[1];
        sm_awaddr[s]  = ms_awaddr[1];
        sm_awlen[s]   = ms_awlen[1];
        sm_awsize[s]  = ms_awsize[1];
        sm_awburst[s] = ms_awburst[1];
        sm_awqos[s]   = ms_awqos[1];
        sm_awvalid[s] = ms_awvalid[1] && !wr_aw_sent_q[1];
        sm_wdata[s]   = ms_wdata[1];
        sm_wstrb[s]   = ms_wstrb[1];
        sm_wlast[s]   = ms_wlast[1];
        sm_wvalid[s]  = ms_wvalid[1] && !wr_w_done_q[1];
        sm_bready[s]  = ms_bready[1];
`else
        sm_awid[s]    = ms_awid[s_wr_win[s]];
        sm_awaddr[s]  = ms_awaddr[s_wr_win[s]];
        sm_awlen[s]   = ms_awlen[s_wr_win[s]];
        sm_awsize[s]  = ms_awsize[s_wr_win[s]];
        sm_awburst[s] = ms_awburst[s_wr_win[s]];
        sm_awqos[s]   = ms_awqos[s_wr_win[s]];
        sm_awvalid[s] = ms_awvalid[s_wr_win[s]] && !wr_aw_sent_q[s_wr_win[s]];
        sm_wdata[s]   = ms_wdata[s_wr_win[s]];
        sm_wstrb[s]   = ms_wstrb[s_wr_win[s]];
        sm_wlast[s]   = ms_wlast[s_wr_win[s]];
        sm_wvalid[s]  = ms_wvalid[s_wr_win[s]] && !wr_w_done_q[s_wr_win[s]];
        sm_bready[s]  = ms_bready[s_wr_win[s]];
`endif
      end
    end
  end

  always_comb begin : comb_sw_m2s_rd
    for (int s = 0; s < int'(NUM_SLAVES); s = s + 1) begin
      sm_arid[s]    = 4'd0;
      sm_araddr[s]  = 64'd0;
      sm_arlen[s]   = 8'd0;
      sm_arsize[s]  = 3'd3;
      sm_arburst[s] = AXI_BURST_INCR;
      sm_arqos[s]   = 4'd0;
      sm_arvalid[s] = 1'b0;
      sm_rready[s]  = 1'b0;

      if (slv_rd_quarantine_q[s]) begin
        // Quarantine sink: absorb and discard all orphaned read beats until ss_rlast[s]
        sm_rready[s] = 1'b1;
      end else if (s_rd_vld[s] && !s_rd_timeout[s]) begin
        sm_arid[s]    = ms_arid[s_rd_win[s]];
        sm_araddr[s]  = ms_araddr[s_rd_win[s]];
        sm_arlen[s]   = ms_arlen[s_rd_win[s]];
        sm_arsize[s]  = ms_arsize[s_rd_win[s]];
        sm_arburst[s] = ms_arburst[s_rd_win[s]];
        sm_arqos[s]   = ms_arqos[s_rd_win[s]];
        sm_arvalid[s] = ms_arvalid[s_rd_win[s]] && !rd_ar_sent_q[s_rd_win[s]];
        sm_rready[s]  = ms_rready[s_rd_win[s]];
      end
    end
  end

  always_comb begin : comb_sw_s2m_wr_rdy
    logic [$clog2(NUM_SLAVES)-1:0] sw_v;
    sw_v = '0;
    for (int m = 0; m < int'(NUM_MASTERS); m = m + 1) begin
      mm_awready[m] = 1'b0;
      mm_wready[m]  = 1'b0;
      if (wr_busy_q[m]) begin
        if (wr_tgt_q[m] == S_IDX_W'(ERR_SLAVE)) begin
          mm_awready[m] = !wr_aw_sent_q[m];
          mm_wready[m]  = !wr_w_done_q[m];
        end else begin
          sw_v = wr_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
          if (s_wr_gnt[sw_v][m] && !s_wr_timeout[sw_v]) begin
            mm_awready[m] = ss_awready[sw_v] && !wr_aw_sent_q[m];
            mm_wready[m]  = ss_wready[sw_v]  && !wr_w_done_q[m];
          end
        end
      end
    end
  end

  always_comb begin : comb_sw_s2m_wr_rsp
    logic [$clog2(NUM_SLAVES)-1:0] sw_v;
    sw_v = '0;
    for (int m = 0; m < int'(NUM_MASTERS); m = m + 1) begin
      mm_bvalid[m] = 1'b0;
      mm_bid[m]    = 4'd0;
      mm_bresp[m]  = AXI_RESP_OKAY;
      if (wr_busy_q[m]) begin
        if (wr_tgt_q[m] == S_IDX_W'(ERR_SLAVE)) begin
          mm_bvalid[m] = err_bvalid_q[m];
          mm_bid[m]    = err_wid_q[m];
          mm_bresp[m]  = err_wslverr_q[m] ? AXI_RESP_SLVERR : AXI_RESP_DECERR;
        end else begin
          sw_v = wr_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
          if (s_wr_gnt[sw_v][m] && !s_wr_timeout[sw_v]) begin
            mm_bvalid[m] = ss_bvalid[sw_v];
            mm_bid[m]    = ss_bid[sw_v];
            mm_bresp[m]  = ss_bresp[sw_v];
          end
        end
      end
    end
  end

  always_comb begin : comb_sw_s2m_rd_rdy
    logic [$clog2(NUM_SLAVES)-1:0] sr_v;
    sr_v = '0;
    for (int m = 0; m < int'(NUM_MASTERS); m = m + 1) begin
      mm_arready[m] = 1'b0;
      if (rd_busy_q[m]) begin
        if (rd_tgt_q[m] == S_IDX_W'(ERR_SLAVE)) begin
          mm_arready[m] = !rd_ar_sent_q[m];
        end else begin
`ifdef GOWIN_FPGA_FIT
          sr_v = (m == 2) ? '0 : rd_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
`else
          sr_v = rd_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
`endif
          if (s_rd_gnt[sr_v][m] && !s_rd_timeout[sr_v]) begin
            mm_arready[m] = ss_arready[sr_v] && !rd_ar_sent_q[m];
          end
        end
      end
    end
  end

  always_comb begin : comb_sw_s2m_rd_rsp
    logic [$clog2(NUM_SLAVES)-1:0] sr_v;
    sr_v = '0;
    for (int m = 0; m < int'(NUM_MASTERS); m = m + 1) begin
      mm_rvalid[m] = 1'b0;
      mm_rid[m]    = 4'd0;
      mm_rdata[m]  = 64'd0;
      mm_rresp[m]  = AXI_RESP_OKAY;
      mm_rlast[m]  = 1'b1;
      if (rd_busy_q[m]) begin
        if (rd_tgt_q[m] == S_IDX_W'(ERR_SLAVE)) begin
          mm_rvalid[m] = err_rvalid_q[m];
          mm_rid[m]    = err_rid_q[m];
          mm_rdata[m]  = err_rtimeout_q[m] ? 64'hDEAD_713E_DEAD_713E : 64'hBAD0_DEC0_BAD0_DEC0;
          mm_rresp[m]  = err_rslverr_q[m] ? AXI_RESP_SLVERR : AXI_RESP_DECERR;
          mm_rlast[m]  = (err_rlen_q[m] == 8'd0);
        end else begin
`ifdef GOWIN_FPGA_FIT
          sr_v = (m == 2) ? '0 : rd_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
`else
          sr_v = rd_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
`endif
          if (s_rd_gnt[sr_v][m] && !s_rd_timeout[sr_v]) begin
            mm_rvalid[m] = ss_rvalid[sr_v];
            mm_rid[m]    = ss_rid[sr_v];
            mm_rdata[m]  = ss_rdata[sr_v];
            mm_rresp[m]  = ss_rresp[sr_v];
            mm_rlast[m]  = ss_rlast[sr_v];
          end
        end
      end
    end
  end

  // Direct 256-Bit SLV0 (Main SRAM/L2) + SLV1 (XIP$/PSRAM) -> Core-Internal Tile-L0 Line-Fill Return (Skid-aligned with M1 R!)
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit: L1D gathers 4x64b AXI4 bursts & feeds 1-cycle 256b fills straight into Tile-L0 inside u_cpu,
  // eliminating 1,024 cross-chip SoC fill256 wires + 512 skid FFs across L2/OCSRAM/XIP/Hub!
  assign m1_fill256_valid_o = 1'b0;
  assign m1_fill256_data_o  = 256'd0;
`else
  wire         mm_fill256_s0_v_c = rd_busy_q[1] && (rd_tgt_q[1] == 3'd0) && s_rd_gnt[0][1] &&
                                   !s_rd_timeout[0] && s0_fill256_valid_i;
  wire         mm_fill256_s1_v_c = rd_busy_q[1] && (rd_tgt_q[1] == 3'd1) && s_rd_gnt[1][1] &&
                                   !s_rd_timeout[1] && s1_fill256_valid_i;
  wire         mm_fill256_v_c    = mm_fill256_s0_v_c || mm_fill256_s1_v_c;
  wire [255:0] mm_fill256_d_c    = mm_fill256_s1_v_c ? s1_fill256_data_i : s0_fill256_data_i;
  assign mm_ruser1_c             = {mm_fill256_v_c, mm_fill256_d_c};
  assign {m1_fill256_valid_o, m1_fill256_data_o} = m1_ruser_w;
`endif

  // =========================================================================
  // 5. Per-Master Tracker FSMs + Pipelined 64-Bit Telemetry Counters
  // =========================================================================
`ifdef GOWIN_FPGA_FIT
  localparam int unsigned HUB_PMU_W = 32;
`else
  localparam int unsigned HUB_PMU_W = 64;
`endif
  logic [HUB_PMU_W-1:0] txn_cnt_q, err_cnt_q;
  logic [2:0]  txn_inc_q, err_inc_q;
`ifndef GOWIN_FPGA_FIT
  logic        timeout_sticky_q;
`endif

  assign perf_txn_cnt_o  = 64'(txn_cnt_q);
  assign perf_err_cnt_o  = 64'(err_cnt_q);
`ifdef GOWIN_FPGA_FIT
  assign timeout_alert_o = 1'b0;
`else
  assign timeout_alert_o = timeout_sticky_q;
`endif

  always_ff @(posedge clk_i) begin : ff_hub_trackers
    if (!rst_ni) begin
      wr_busy_q        <= '0;
      rd_busy_q        <= '0;
      wr_tgt_q         <= '0;
      rd_tgt_q         <= '0;
      wr_aw_sent_q     <= '0;
      wr_w_done_q      <= '0;
      rd_ar_sent_q     <= '0;
      err_wid_q        <= '0;
      err_rid_q        <= '0;
      err_rlen_q       <= '0;
      err_bvalid_q     <= '0;
      err_rvalid_q     <= '0;
      err_wslverr_q       <= '0;
      err_rslverr_q       <= '0;
`ifndef GOWIN_FPGA_FIT
      err_rtimeout_q      <= '0;
      slv_rd_quarantine_q <= '0;
      slv_wr_quarantine_q <= '0;
      slv_wr_q_send_w_q   <= '0;
      timeout_sticky_q    <= 1'b0;
`endif
      txn_cnt_q           <= '0;
      err_cnt_q           <= '0;
      txn_inc_q           <= 3'd0;
      err_inc_q           <= 3'd0;
    end else begin
      automatic logic [2:0] t_inc_v = 3'd0;
      automatic logic [2:0] e_inc_v = 3'd0;

`ifndef GOWIN_FPGA_FIT
      if (|s_wr_timeout || |s_rd_timeout) timeout_sticky_q <= 1'b1;

      // Per-Slave Post-Timeout Orphan Response Quarantine State Machines
      for (int s = 0; s < int'(NUM_SLAVES); s = s + 1) begin
        if (slv_rd_quarantine_q[s]) begin
          if (ss_rvalid[s] && ss_rlast[s]) begin
            slv_rd_quarantine_q[s] <= 1'b0;
          end
        end else if (s_rd_vld[s] && s_rd_timeout[s] && rd_ar_sent_q[s_rd_win[s]]) begin
          slv_rd_quarantine_q[s] <= 1'b1;
        end

        if (slv_wr_quarantine_q[s]) begin
          if (slv_wr_q_send_w_q[s] && ss_wready[s]) begin
            slv_wr_q_send_w_q[s] <= 1'b0;
          end
          if (ss_bvalid[s]) begin
            slv_wr_quarantine_q[s] <= 1'b0;
            slv_wr_q_send_w_q[s]   <= 1'b0;
          end
        end else if (s_wr_vld[s] && s_wr_timeout[s] && wr_aw_sent_q[s_wr_win[s]]) begin
          slv_wr_quarantine_q[s] <= 1'b1;
          slv_wr_q_send_w_q[s]   <= !wr_w_done_q[s_wr_win[s]];
        end
      end
`endif

      for (int m = 0; m < int'(NUM_MASTERS); m = m + 1) begin
        automatic logic [$clog2(NUM_SLAVES)-1:0] sw_m_v = wr_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
`ifndef GOWIN_FPGA_FIT
        automatic logic [$clog2(NUM_SLAVES)-1:0] sr_m_v = rd_tgt_q[m][$clog2(NUM_SLAVES)-1:0];
`endif

        // Write Channel Tracker
`ifdef GOWIN_FPGA_FIT
        if (m == 1) begin
`endif
        if (!wr_busy_q[m]) begin
          if (ms_awvalid[m]) begin
            wr_busy_q[m]     <= 1'b1;
            wr_tgt_q[m]      <= decode_target64(ms_awaddr[m], 8'd0);
            wr_aw_sent_q[m]  <= 1'b0;
            wr_w_done_q[m]   <= 1'b0;
            err_wid_q[m]     <= ms_awid[m];
            err_wslverr_q[m] <= 1'b0;
            err_bvalid_q[m]  <= 1'b0;
          end
        end else if ((wr_tgt_q[m] != S_IDX_W'(ERR_SLAVE)) &&
                     s_wr_gnt[sw_m_v][m] && s_wr_timeout[sw_m_v]) begin
          // Transition timed-out write cleanly to ERR_SLAVE for stable AXI4 SLVERR completion
          wr_tgt_q[m]      <= S_IDX_W'(ERR_SLAVE);
          err_wslverr_q[m] <= 1'b1;
          err_bvalid_q[m]  <= wr_aw_sent_q[m] && wr_w_done_q[m];
        end else begin
          automatic logic aw_now = wr_aw_sent_q[m] || (ms_awvalid[m] && mm_awready[m]);
          automatic logic w_now  = wr_w_done_q[m]  || (ms_wvalid[m]  && mm_wready[m] && ms_wlast[m]);
          if (ms_awvalid[m] && mm_awready[m])               wr_aw_sent_q[m] <= 1'b1;
          if (ms_wvalid[m]  && mm_wready[m] && ms_wlast[m]) wr_w_done_q[m]  <= 1'b1;

          if (mm_bvalid[m] && ms_bready[m]) begin
            wr_busy_q[m]    <= 1'b0;
            err_bvalid_q[m] <= 1'b0;
            t_inc_v = t_inc_v + 3'd1;
            if (mm_bresp[m] != AXI_RESP_OKAY) e_inc_v = e_inc_v + 3'd1;
          end else if ((wr_tgt_q[m] == S_IDX_W'(ERR_SLAVE)) && aw_now && w_now && !err_bvalid_q[m]) begin
            err_bvalid_q[m] <= 1'b1;
          end
        end
`ifdef GOWIN_FPGA_FIT
        end
`endif

        // Read Channel Tracker
        if (!rd_busy_q[m]) begin
          if (ms_arvalid[m]) begin
            rd_busy_q[m]      <= 1'b1;
`ifdef GOWIN_FPGA_FIT
            rd_tgt_q[m]       <= (m == 2)
                               ? (((ms_araddr[2][63:32] == 32'd0) && (ms_araddr[2][31:30] == 2'b01)) ? 3'd0 : S_IDX_W'(ERR_SLAVE))
                               : decode_target64(ms_araddr[m], ms_arlen[m]);
`else
            rd_tgt_q[m]       <= decode_target64(ms_araddr[m], ms_arlen[m]);
`endif
            rd_ar_sent_q[m]   <= 1'b0;
            err_rid_q[m]      <= ms_arid[m];
            err_rslverr_q[m]  <= 1'b0;
`ifndef GOWIN_FPGA_FIT
            err_rtimeout_q[m] <= 1'b0;
`endif
            err_rlen_q[m]     <= ms_arlen[m];
            err_rvalid_q[m]   <= 1'b0;
          end
`ifndef GOWIN_FPGA_FIT
        end else if ((rd_tgt_q[m] != S_IDX_W'(ERR_SLAVE)) &&
                     s_rd_gnt[sr_m_v][m] && s_rd_timeout[sr_m_v]) begin
          // Transition timed-out read cleanly to ERR_SLAVE: counts down remaining err_rlen_q[m]
          // beats with RRESP=SLVERR and asserts RLAST ONLY on final beat (AMBA AXI4 A3.4.1)!
          rd_tgt_q[m]       <= S_IDX_W'(ERR_SLAVE);
          err_rslverr_q[m]  <= 1'b1;
          err_rtimeout_q[m] <= 1'b1;
          err_rvalid_q[m]   <= rd_ar_sent_q[m];
`endif
        end else begin
          if (ms_arvalid[m] && mm_arready[m]) begin
            rd_ar_sent_q[m] <= 1'b1;
            if (rd_tgt_q[m] == S_IDX_W'(ERR_SLAVE)) err_rvalid_q[m] <= 1'b1;
          end
          if (mm_rvalid[m] && ms_rready[m]) begin
            if (mm_rlast[m]) begin
              rd_busy_q[m]      <= 1'b0;
              err_rvalid_q[m]   <= 1'b0;
`ifndef GOWIN_FPGA_FIT
              err_rtimeout_q[m] <= 1'b0;
`endif
              t_inc_v = t_inc_v + 3'd1;
              if (mm_rresp[m] != AXI_RESP_OKAY) e_inc_v = e_inc_v + 3'd1;
            end else if (err_rlen_q[m] != 8'd0) begin
              err_rlen_q[m] <= err_rlen_q[m] - 8'd1;
            end
          end
        end
      end

      if (clear_ctrs_i) begin
        txn_cnt_q        <= '0;
        err_cnt_q        <= '0;
        txn_inc_q        <= 3'd0;
        err_inc_q        <= 3'd0;
`ifndef GOWIN_FPGA_FIT
        timeout_sticky_q <= 1'b0;
`endif
      end else begin
        txn_inc_q <= t_inc_v;
        err_inc_q <= e_inc_v;
        txn_cnt_q <= txn_cnt_q + HUB_PMU_W'(txn_inc_q);
        err_cnt_q <= err_cnt_q + HUB_PMU_W'(err_inc_q);
      end
    end
  end

  // =========================================================================
  // 6. Downstream Slave Connections (SLV0 L2/DDR3, SLV1 XIP, SLV2 BRAM, SLV3 MMIO)
  // =========================================================================
  // ---- SLV0: 64 KiB L2 / 1 GiB DDR3 ----
  assign s0_arvalid_o    = so_arvalid[0];
  assign si_arready[0]   = s0_arready_i;
  assign s0_araddr_o     = so_araddr[0][29:0];
  assign s0_arlen_o      = so_arlen[0];
  assign s0_arid_o       = so_arid[0][1:0];
  assign s0_aruser_dma_o = (so_arid[0][1:0] == 2'd2);
  assign si_rvalid[0]    = s0_rvalid_i;
  assign s0_rready_o     = so_rready[0];
  assign si_rdata[0]     = s0_rdata_i;
  assign si_rresp[0]     = s0_rresp_i;
  assign si_rlast[0]     = s0_rlast_i;
  assign si_rid[0]       = {2'd0, s0_rid_i};

  // ---- SLV0 Write Plane: Crossbar (M0..M2) + optional v5.6 M3 External Write-DMA Injector ----
  generate
    if (!EXT_DMA_EN) begin : g_m3_off
      assign s0_awvalid_o    = so_awvalid[0];
      assign si_awready[0]   = s0_awready_i;
      assign s0_awaddr_o     = so_awaddr[0][29:0];
      assign s0_awid_o       = so_awid[0][1:0];
      assign s0_wvalid_o     = so_wvalid[0];
      assign si_wready[0]    = s0_wready_i;
      assign s0_wdata_o      = so_wdata[0];
      assign s0_wstrb_o      = so_wstrb[0];
      assign si_bvalid[0]    = s0_bvalid_i;
      assign s0_bready_o     = so_bready[0];

      assign m3_awready_o      = 1'b0;
      assign m3_wready_o       = 1'b0;
      assign m3_bvalid_o       = 1'b0;
      assign m3_bresp_o        = AXI_RESP_OKAY;
      assign snoop_inv_valid_o = 1'b0;
      assign snoop_inv_pa_o    = 64'd0;
      assign ext_dma_beats_o   = 64'd0;
      assign ext_dma_snoops_o  = 64'd0;

      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_m3_off_w = &{1'b0, m3_awvalid_i, m3_awaddr_i, m3_awlen_i, m3_awsize_i, m3_awburst_i,
                               m3_wvalid_i, m3_wdata_i, m3_wstrb_i, m3_wlast_i, m3_bready_i,
                               snoop_inv_ready_i};
      /* verilator lint_on UNUSEDSIGNAL */
    end else begin : g_m3_on
      // -----------------------------------------------------------------------
      // M3 FSM (one outstanding burst; SLV0 is never shared mid-beat):
      //   IDLE  -> accept AW only when the crossbar SLV0 write plane is idle
      //   BEAT  -> single-beat AW + W into SLV0 (M3 owns SLV0 write plane)
      //   BWAIT -> SLV0 B = beat committed; last beat of a 32B line -> SNOOP
      //   SNOOP -> hold snoop_inv_valid_o + 32B PA until CPU accepts it
      //   GAP   -> yield SLV0 to pending CPU writes between lines, then BEAT
      //   BRSP  -> M3 B (only after the final snoop was accepted)
      //   ERRW  -> illegal AW (not SLV0 / not 64b INCR / 4 KiB cross): sink W,
      //            SLVERR / DECERR with ZERO SLV0 writes and ZERO snoops
      // -----------------------------------------------------------------------
      localparam logic [2:0] DMA_IDLE  = 3'd0;
      localparam logic [2:0] DMA_GAP   = 3'd1;
      localparam logic [2:0] DMA_BEAT  = 3'd2;
      localparam logic [2:0] DMA_BWAIT = 3'd3;
      localparam logic [2:0] DMA_SNOOP = 3'd4;
      localparam logic [2:0] DMA_BRSP  = 3'd5;
      localparam logic [2:0] DMA_ERRW  = 3'd6;
`ifdef GOWIN_FPGA_FIT
      localparam int unsigned DMA_PMU_W = 32;
`else
      localparam int unsigned DMA_PMU_W = 64;
`endif

      logic [2:0]   dma_st_q;
      logic [60:0]  dma_adr_q;       // current beat PA[63:3]
      logic [7:0]   dma_left_q;      // beats remaining AFTER the current one
      logic         dma_fin_q;       // final beat committed -> BRSP after snoop
      logic         dma_aw_done_q, dma_w_done_q;
      logic [1:0]   dma_resp_q;
      logic [58:0]  dma_snp_line_q;  // PA[63:5] of the line being snooped
      logic         xb_aw_pend_q, xb_w_pend_q;
      logic [DMA_PMU_W-1:0] dma_beats_q, dma_snoops_q;

      wire xb_busy_c   = xb_aw_pend_q || xb_w_pend_q || so_awvalid[0] || so_wvalid[0];
      wire dma_own_c   = (dma_st_q == DMA_BEAT) || (dma_st_q == DMA_BWAIT);
      wire m3_in_s0_c  = (m3_awaddr_i[63:32] == 32'd0) && (m3_awaddr_i[31:30] == 2'b01);
      wire m3_aw_ok_c  = m3_in_s0_c && (m3_awsize_i == 3'd3) && (m3_awburst_i == AXI_BURST_INCR) &&
                         (({1'b0, m3_awaddr_i[11:3]} + {2'd0, m3_awlen_i}) < 10'd512);
      wire m3_aw_hs_c  = m3_awvalid_i && m3_awready_o;
      wire dma_aw_hs_c = (dma_st_q == DMA_BEAT) && !dma_aw_done_q && s0_awready_i;
      wire dma_w_hs_c  = (dma_st_q == DMA_BEAT) && !dma_w_done_q && m3_wvalid_i && s0_wready_i;
      wire dma_b_hs_c  = (dma_st_q == DMA_BWAIT) && s0_bvalid_i;
      wire dma_line_end_c = (dma_adr_q[1:0] == 2'b11) || (dma_left_q == 8'd0);

      // SLV0 write plane mux (pure passthrough whenever M3 does not own it)
      assign s0_awvalid_o  = dma_own_c ? ((dma_st_q == DMA_BEAT) && !dma_aw_done_q) : so_awvalid[0];
      assign s0_awaddr_o   = dma_own_c ? {dma_adr_q[26:0], 3'b000}                  : so_awaddr[0][29:0];
      assign s0_awid_o     = dma_own_c ? 2'd3                                       : so_awid[0][1:0];
      assign s0_wvalid_o   = dma_own_c ? ((dma_st_q == DMA_BEAT) && !dma_w_done_q && m3_wvalid_i)
                                       : so_wvalid[0];
      assign s0_wdata_o    = dma_own_c ? m3_wdata_i : so_wdata[0];
      assign s0_wstrb_o    = dma_own_c ? m3_wstrb_i : so_wstrb[0];
      assign s0_bready_o   = dma_own_c ? (dma_st_q == DMA_BWAIT) : so_bready[0];
      assign si_awready[0] = !dma_own_c && s0_awready_i;
      assign si_wready[0]  = !dma_own_c && s0_wready_i;
      assign si_bvalid[0]  = !dma_own_c && s0_bvalid_i;

      assign m3_awready_o  = (dma_st_q == DMA_IDLE) && !xb_busy_c;
      assign m3_wready_o   = ((dma_st_q == DMA_BEAT) && !dma_w_done_q && s0_wready_i) ||
                             (dma_st_q == DMA_ERRW);
      assign m3_bvalid_o   = (dma_st_q == DMA_BRSP);
      assign m3_bresp_o    = dma_resp_q;

      assign snoop_inv_valid_o = (dma_st_q == DMA_SNOOP);
      assign snoop_inv_pa_o    = {dma_snp_line_q, 5'b00000};
      assign ext_dma_beats_o   = 64'(dma_beats_q);
      assign ext_dma_snoops_o  = 64'(dma_snoops_q);

      always_ff @(posedge clk_i) begin : ff_m3_dma
        if (rst_i) begin
          dma_st_q       <= DMA_IDLE;
          dma_adr_q      <= 61'd0;
          dma_left_q     <= 8'd0;
          dma_fin_q      <= 1'b0;
          dma_aw_done_q  <= 1'b0;
          dma_w_done_q   <= 1'b0;
          dma_resp_q     <= AXI_RESP_OKAY;
          dma_snp_line_q <= 59'd0;
          xb_aw_pend_q   <= 1'b0;
          xb_w_pend_q    <= 1'b0;
          dma_beats_q    <= '0;
          dma_snoops_q   <= '0;
        end else begin
          // Crossbar-owned SLV0 write tracking (AW/W may complete in either order;
          // set beats clear on simultaneous B_prev + AW_next/W_next handshakes!)
          if (!dma_own_c) begin
            if (so_awvalid[0] && s0_awready_i)    xb_aw_pend_q <= 1'b1;
            else if (s0_bvalid_i && so_bready[0]) xb_aw_pend_q <= 1'b0;

            if (so_wvalid[0] && s0_wready_i)      xb_w_pend_q  <= 1'b1;
            else if (s0_bvalid_i && so_bready[0]) xb_w_pend_q  <= 1'b0;
          end

          unique case (dma_st_q)
            DMA_IDLE: begin
              if (m3_aw_hs_c) begin
                dma_adr_q     <= m3_awaddr_i[63:3];
                dma_left_q    <= m3_awlen_i;
                dma_fin_q     <= 1'b0;
                dma_aw_done_q <= 1'b0;
                dma_w_done_q  <= 1'b0;
                if (m3_aw_ok_c) begin
                  dma_resp_q <= AXI_RESP_OKAY;
                  dma_st_q   <= DMA_BEAT;
                end else begin
                  dma_resp_q <= m3_in_s0_c ? AXI_RESP_SLVERR : AXI_RESP_DECERR;
                  dma_st_q   <= DMA_ERRW;
                end
              end
            end

            DMA_GAP: begin
              if (!xb_busy_c) dma_st_q <= DMA_BEAT;
            end

            DMA_BEAT: begin
              if ((dma_aw_done_q || dma_aw_hs_c) && (dma_w_done_q || dma_w_hs_c)) begin
                dma_aw_done_q <= 1'b0;
                dma_w_done_q  <= 1'b0;
                dma_st_q      <= DMA_BWAIT;
              end else begin
                if (dma_aw_hs_c) dma_aw_done_q <= 1'b1;
                if (dma_w_hs_c)  dma_w_done_q  <= 1'b1;
              end
            end

            DMA_BWAIT: begin
              if (dma_b_hs_c) begin
                dma_beats_q <= dma_beats_q + 1'b1;
                if ((s0_bresp_i != AXI_RESP_OKAY) && (dma_resp_q == AXI_RESP_OKAY)) dma_resp_q <= s0_bresp_i;
                if (dma_line_end_c) begin
                  dma_snp_line_q <= dma_adr_q[60:2];
                  dma_st_q       <= DMA_SNOOP;
                end else begin
                  dma_st_q       <= DMA_BEAT;
                end
                if (dma_left_q == 8'd0) begin
                  dma_fin_q  <= 1'b1;
                end else begin
                  dma_left_q <= dma_left_q - 8'd1;
                  dma_adr_q  <= dma_adr_q + 61'd1;
                end
              end
            end

            DMA_SNOOP: begin
              if (snoop_inv_ready_i) begin
                dma_snoops_q <= dma_snoops_q + 1'b1;
                dma_st_q     <= dma_fin_q ? DMA_BRSP : DMA_GAP;
              end
            end

            DMA_BRSP: begin
              if (m3_bready_i) dma_st_q <= DMA_IDLE;
            end

            DMA_ERRW: begin
              if (m3_wvalid_i) begin
                if (dma_left_q == 8'd0) dma_st_q   <= DMA_BRSP;
                else                    dma_left_q <= dma_left_q - 8'd1;
              end
            end

            default: dma_st_q <= DMA_IDLE;
          endcase
        end
      end

      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_m3_on_w = &{1'b0, m3_wlast_i, m3_awaddr_i[2:0]};
      /* verilator lint_on UNUSEDSIGNAL */
    end
  endgenerate
  assign si_bresp[0]     = s0_bresp_i;
  assign si_bid[0]       = {2'd0, s0_bid_i};

  // ---- SLV1: 32 KiB Dual-CS Hardware XIP Flash (CS0#) / QSPI PSRAM (CS1#) Cache ----
  assign s1_arvalid_o    = so_arvalid[1];
  assign si_arready[1]   = s1_arready_i;
  assign s1_araddr_o     = {so_araddr[1][28], so_araddr[1][23:0]};
  assign s1_arlen_o      = so_arlen[1];
  assign s1_arid_o       = so_arid[1][1:0];
  assign si_rvalid[1]    = s1_rvalid_i;
  assign s1_rready_o     = so_rready[1];
  assign si_rdata[1]     = s1_rdata_i;
  assign si_rresp[1]     = s1_rresp_i;
  assign si_rlast[1]     = s1_rlast_i;
  assign si_rid[1]       = {2'd0, s1_rid_i};

  assign s1_awvalid_o    = so_awvalid[1];
  assign si_awready[1]   = s1_awready_i;
  assign s1_awaddr_o     = {so_awaddr[1][28], so_awaddr[1][23:0]};
  assign s1_awid_o       = so_awid[1][1:0];
  assign s1_wvalid_o     = so_wvalid[1];
  assign si_wready[1]    = s1_wready_i;
  assign s1_wdata_o      = so_wdata[1];
  assign s1_wstrb_o      = so_wstrb[1];
  assign si_bvalid[1]    = s1_bvalid_i;
  assign s1_bready_o     = so_bready[1];
  assign si_bresp[1]     = s1_bresp_i;
  assign si_bid[1]       = {2'd0, s1_bid_i};

  // ---- SLV2: 16 KiB Stage-0 BootROM Port B (Thin AXI4 -> 1RW WB Bridge) ----
  logic        s2_busy_q, s2_we_q, s2_err_q, s2_ack_hold_q;
  logic [3:0]  s2_id_q;
  logic [7:0]  s2_beats_q;
  logic [31:0] s2_addr_q;

  wire s2_rd_go_c   = !s2_busy_q && so_arvalid[2];
  wire s2_wr_go_c   = !s2_busy_q && !so_arvalid[2] && so_awvalid[2] && so_wvalid[2];
  wire s2_rd_vld_c  = s2_busy_q && !s2_we_q && (s2_err_q || s2_ack_hold_q || bram_wb_ack_i || bram_wb_err_i);
  wire s2_rd_err_c  = s2_err_q || bram_wb_err_i;
  wire s2_wr_vld_c  = s2_busy_q &&  s2_we_q && (s2_err_q || s2_ack_hold_q || bram_wb_ack_i || bram_wb_err_i);
  wire s2_wr_err_c  = s2_err_q || bram_wb_err_i;
  wire s2_rd_more_c = s2_rd_vld_c && !s2_rd_err_c && so_rready[2] && (s2_beats_q != 8'd0);

  assign si_arready[2] = s2_rd_go_c;
  assign si_awready[2] = s2_wr_go_c;
  assign si_wready[2]  = s2_wr_go_c;

  assign bram_wb_cyc_o = s2_rd_go_c || s2_wr_go_c || s2_rd_more_c || (s2_busy_q && !s2_err_q);
  assign bram_wb_stb_o = s2_rd_go_c || s2_wr_go_c || s2_rd_more_c;
  assign bram_wb_we_o  = s2_wr_go_c;
  assign bram_wb_adr_o = s2_rd_more_c ? (s2_addr_q + 32'd8)
                       : s2_rd_go_c   ? so_araddr[2][31:0]
                                      : so_awaddr[2][31:0];
  assign bram_wb_dat_o = so_wdata[2];
  assign bram_wb_sel_o = s2_wr_go_c ? so_wstrb[2] : 8'hFF;

  assign si_rvalid[2]  = s2_rd_vld_c;
  assign si_rdata[2]   = s2_rd_err_c ? 64'hBAD0_DEC0_BAD0_DEC0 : bram_wb_dat_i;
  assign si_rresp[2]   = s2_rd_err_c ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
  assign si_rlast[2]   = (s2_beats_q == 8'd0);
  assign si_rid[2]     = s2_id_q;

  assign si_bvalid[2]  = s2_wr_vld_c;
  assign si_bresp[2]   = s2_wr_err_c ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
  assign si_bid[2]     = s2_id_q;

  always_ff @(posedge clk_i) begin : ff_s2_bram_bridge
    if (!rst_ni) begin
      s2_busy_q     <= 1'b0;
      s2_we_q       <= 1'b0;
      s2_err_q      <= 1'b0;
      s2_ack_hold_q <= 1'b0;
      s2_id_q       <= 4'd0;
      s2_beats_q    <= 8'd0;
      s2_addr_q     <= 32'd0;
    end else if (!s2_busy_q) begin
      if (s2_rd_go_c) begin
        s2_busy_q     <= 1'b1;
        s2_we_q       <= 1'b0;
        s2_err_q      <= 1'b0;
        s2_ack_hold_q <= 1'b0;
        s2_id_q       <= so_arid[2];
        s2_beats_q    <= so_arlen[2];
        s2_addr_q     <= so_araddr[2][31:0];
      end else if (s2_wr_go_c) begin
        s2_busy_q     <= 1'b1;
        s2_we_q       <= 1'b1;
        s2_err_q      <= 1'b0;
        s2_ack_hold_q <= 1'b0;
        s2_id_q       <= so_awid[2];
        s2_beats_q    <= 8'd0;
        s2_addr_q     <= so_awaddr[2][31:0];
      end
    end else if (!s2_we_q) begin
      if (s2_rd_vld_c) begin
        if (so_rready[2]) begin
          s2_ack_hold_q <= 1'b0;
          if (s2_beats_q != 8'd0) begin
            s2_beats_q <= s2_beats_q - 8'd1;
            if (s2_rd_err_c) begin
              s2_err_q <= 1'b1;
            end else begin
              s2_addr_q <= s2_addr_q + 32'd8;
            end
          end else begin
            s2_busy_q <= 1'b0;
            s2_err_q  <= 1'b0;
          end
        end else begin
          if (s2_rd_err_c) s2_err_q      <= 1'b1;
          else             s2_ack_hold_q <= 1'b1;
        end
      end
    end else begin
      if (s2_wr_vld_c) begin
        if (so_bready[2]) begin
          s2_busy_q     <= 1'b0;
          s2_err_q      <= 1'b0;
          s2_ack_hold_q <= 1'b0;
        end else begin
          if (s2_wr_err_c) s2_err_q      <= 1'b1;
          else             s2_ack_hold_q <= 1'b1;
        end
      end
    end
  end

  // ---- SLV3: Low-Speed MMIO Peripheral Sub-Bridge (2-Tier Isolation!) ----
  logic        s3_busy_q, s3_we_q, s3_ack_hold_q, s3_err_hold_q;
  logic [3:0]  s3_id_q, s3_sub_q;
  logic [63:0] s3_dat_hold_q;

  wire [3:0] s3_rd_sub_c   = decode_mmio_sub(so_araddr[3]);
  wire [3:0] s3_wr_sub_c   = decode_mmio_sub(so_awaddr[3]);
  wire       s3_rd_wait_slv = ((s3_rd_sub_c == MMIO_FLASH)    && fl_stall_i) ||
                              ((s3_rd_sub_c == MMIO_HYPERPIO) && hpio_stall_i);
  wire       s3_wr_wait_slv = ((s3_wr_sub_c == MMIO_FLASH)    && fl_stall_i) ||
                              ((s3_wr_sub_c == MMIO_HYPERPIO) && hpio_stall_i);

  wire s3_rd_go_c = !s3_busy_q && so_arvalid[3] && !s3_rd_wait_slv;
  wire s3_wr_go_c = !s3_busy_q && !so_arvalid[3] && so_awvalid[3] && so_wvalid[3] && !s3_wr_wait_slv;

  // Signal SPI Flash MMIO request immediately to abort background XIP prefetch cleanly!
  assign spi_mmio_req_o = (!s3_busy_q && so_arvalid[3] && (s3_rd_sub_c == MMIO_FLASH)) ||
                          (!s3_busy_q && !so_arvalid[3] && so_awvalid[3] && (s3_wr_sub_c == MMIO_FLASH));

  assign si_arready[3]     = s3_rd_go_c;
  assign si_awready[3]     = s3_wr_go_c;
  assign si_wready[3]      = s3_wr_go_c;

  assign mmio_req_active_o = s3_rd_go_c || s3_wr_go_c;
  assign mmio_busy_o       = s3_busy_q;
  assign mmio_busy_slv_o   = s3_sub_q;
  assign mmio_we_o         = s3_wr_go_c;
  assign mmio_adr_o        = s3_rd_go_c ? so_araddr[3] : so_awaddr[3];
  assign mmio_dat_o        = so_wdata[3];
  assign mmio_sel_o        = s3_wr_go_c ? so_wstrb[3] : 8'hFF;
  assign mmio_slv_sel_o    = s3_rd_go_c ? s3_rd_sub_c : s3_wr_sub_c;

  logic        s3_ack_c, s3_err_c;
  logic [63:0] s3_dat_c;
  always_comb begin : comb_s3_rsp
    s3_ack_c = 1'b0;
    s3_err_c = 1'b0;
    s3_dat_c = 64'd0;
    unique case (s3_sub_q)
      MMIO_CLINT:     begin s3_ack_c = clint_ack_i;   s3_dat_c = clint_dat_i;   end
      MMIO_CONSOLE:   begin s3_ack_c = con_ack_i;     s3_err_c = con_err_i;     s3_dat_c = con_dat_i;     end
      MMIO_LCD:       begin s3_ack_c = lcd_ack_i;     s3_err_c = lcd_err_i;     s3_dat_c = lcd_dat_i;     end
      MMIO_GPIO:      begin s3_ack_c = gpio_ack_i;    s3_err_c = gpio_err_i;    s3_dat_c = gpio_dat_i;    end
      MMIO_WS2812:    begin s3_ack_c = ws_ack_i;      s3_err_c = ws_err_i;      s3_dat_c = ws_dat_i;      end
      MMIO_FLASH:     begin s3_ack_c = fl_ack_i;      s3_err_c = fl_err_i;      s3_dat_c = fl_dat_i;      end
      MMIO_L0:        begin s3_ack_c = l0_mmio_ack_i; s3_dat_c = l0_mmio_dat_i; end
      MMIO_PLIC:      begin s3_ack_c = plic_ack_i;    s3_dat_c = plic_dat_i;    end
      MMIO_UART16550: begin s3_ack_c = u16550_ack_i;  s3_dat_c = u16550_dat_i;  end
      MMIO_HYPERPIO:  begin s3_ack_c = hpio_ack_i;    s3_err_c = hpio_err_i;    s3_dat_c = hpio_dat_i;    end
      default:        begin s3_ack_c = 1'b1;          s3_err_c = 1'b1;          end
    endcase
  end

  wire s3_rsp_vld_c = s3_busy_q && (s3_ack_hold_q || s3_err_hold_q || s3_ack_c || s3_err_c);
  wire s3_rsp_err_c = s3_err_hold_q || (!s3_ack_hold_q && s3_err_c);
  wire s3_rsp_rdy_c = s3_we_q ? so_bready[3] : so_rready[3];

  assign si_rvalid[3] = s3_rsp_vld_c && !s3_we_q;
  assign si_rdata[3]  = (s3_ack_hold_q || s3_err_hold_q) ? s3_dat_hold_q : s3_dat_c;
  assign si_rresp[3]  = s3_rsp_err_c ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
  assign si_rlast[3]  = 1'b1;
  assign si_rid[3]    = s3_id_q;

  assign si_bvalid[3] = s3_rsp_vld_c && s3_we_q;
  assign si_bresp[3]  = s3_rsp_err_c ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
  assign si_bid[3]    = s3_id_q;

  always_ff @(posedge clk_i) begin : ff_s3_mmio_bridge
    if (!rst_ni) begin
      s3_busy_q     <= 1'b0;
      s3_we_q       <= 1'b0;
      s3_ack_hold_q <= 1'b0;
      s3_err_hold_q <= 1'b0;
      s3_id_q       <= 4'd0;
      s3_sub_q      <= MMIO_NONE;
      s3_dat_hold_q <= 64'd0;
    end else if (!s3_busy_q) begin
      if (s3_rd_go_c) begin
        s3_busy_q     <= 1'b1;
        s3_we_q       <= 1'b0;
        s3_ack_hold_q <= 1'b0;
        s3_err_hold_q <= 1'b0;
        s3_id_q       <= so_arid[3];
        s3_sub_q      <= s3_rd_sub_c;
      end else if (s3_wr_go_c) begin
        s3_busy_q     <= 1'b1;
        s3_we_q       <= 1'b1;
        s3_ack_hold_q <= 1'b0;
        s3_err_hold_q <= 1'b0;
        s3_id_q       <= so_awid[3];
        s3_sub_q      <= s3_wr_sub_c;
      end
    end else if (s3_rsp_vld_c) begin
      if (s3_rsp_rdy_c) begin
        s3_busy_q     <= 1'b0;
        s3_ack_hold_q <= 1'b0;
        s3_err_hold_q <= 1'b0;
      end else if (!s3_ack_hold_q && !s3_err_hold_q) begin
        s3_ack_hold_q <= s3_ack_c && !s3_err_c;
        s3_err_hold_q <= s3_err_c;
        s3_dat_hold_q <= s3_dat_c;
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_hub_ok_w = &{1'b0, (TIMEOUT_CYCLES == 0), m0_awr_u, m0_wr_u, m0_bv_u, m0_bid_u, m0_rid_u, m0_bresp_u,
      m1_bid_u, m1_rid_u, m2_awr_u, m2_wr_u, m2_bv_u, m2_bid_u, m2_rid_u, m2_bresp_u,
      ms_awid, ms_awaddr, ms_awlen, ms_awsize, ms_awburst, ms_awqos, ms_awvalid,
      ms_wdata, ms_wstrb, ms_wlast, ms_wvalid, ms_bready, s_wr_win, s_wr_req,
      so_awid, so_awaddr, so_awlen, so_awsize, so_awburst, so_awqos, so_wdata, so_wstrb, so_wlast,
      so_arid, so_araddr, so_arlen, so_arsize, so_arburst, so_arqos, so_bready, so_rready,
      s_wr_vld, s_rd_vld, s_rd_win, slv_wr_q_send_w_q, err_rtimeout_q
`ifdef GOWIN_FPGA_FIT
      , m1_ru_u, s0_fill256_valid_i, s0_fill256_data_i, s1_fill256_valid_i, s1_fill256_data_i
`endif
      };
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : tang_axi4_smart_hub

`default_nettype wire
`endif // TANG_AXI4_SMART_HUB_SV_
