// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w4_vcu1525_soc_shell.sv -- Synthesizable W4 Chimera-Omni v3.1 SoC Subsystem
// for Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) + 4 GiB C2 DDR4 @ 2400 MT/s.
//
// Integrates:
//   1. Canonical `w4_chimera_mpu_axi4_top` (`SKU=SKU_STD_PROD`, `ICG_EN=0`,
//      default `CHIMERA_V31_FE_EN=1`, `LEGACY_PVM_FE_EN=0`, `L2_UOC_EN=0`,
//      `ENABLE_TILE_L0=1`, `USE_ICS55_HARD_SRAM=0`, `SYNC_PRED_SRAM=1`).
//   2. AMBA AXI4 Demux & Peripheral Fabric (`w4_vcu1525_axi_fabric`):
//        - 0x0000_0000_8000_0000 .. 0x0000_0001_7FFF_FFFF (4 GiB) -> C2 DDR4
//          with zero-carry PA translation (`PA - 0x8000_0000`), zero-LOCK
//          single-core EXOKAY adaptation, and 64B-burst-aware `tohost` snoop.
//        - 0x0200_0000 (64 KiB) : Canonical `mosaic_aclint` (1 hart, 10 MHz)
//        - 0x0C00_0000 (64 MiB) : Canonical `mosaic_plic`   (1 hart, 16 IRQs)
//        - 0x1000_0000 (4 KiB)  : Canonical `mosaic_uart16550` (reg-shift=2)
//        - 0x1000_1000..0x1003_FFFF, 0x0000..0x1FFF : Safe zero-OKAY probe stub
//   3. Control BAR SoC Registers + 4 KiB UART TX Capture BRAM (`0x0040..0x1FFF`)
//      plus Quiesce-Safe Core Reset Controller (drains in-flight DDR4 bursts
//      before asserting W4 core reset so consecutive ELF runs never wedge MIG).
//   4. 32-bit AXI4-Lite Control BAR Splitter (`w4_vcu1525_axil_split`) routing
//      `0x0000..0x003C` to unmodified `u200_sysmon_guard` (with `0x00` MAGIC
//      override `0x5734_3331` = "W431") and `0x0040..0xFFFF` to SoC regs/BRAM.
//
// Zero Xilinx primitives inside this file -> 100% Verilator-lintable and
// cycle-accurately simulatable before Vivado synthesis!
// ============================================================================

`ifndef W4_VCU1525_SOC_SHELL_SV_
`define W4_VCU1525_SOC_SHELL_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "w4_chimera_mpu_pkg.sv"

// ============================================================================
// 1. 32-bit AXI4-Lite Control BAR Splitter (SYSMON [0x00..0x3C] vs SoC [>=0x40])
// ============================================================================
module w4_vcu1525_axil_split #(
    parameter logic [31:0] TOP_MAGIC = 32'h5734_3331 // "W431"
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Upstream 32-bit AXI4-Lite slave (from Vivado BD M_AXIL_CTRL)
    input  logic [31:0] s_axil_awaddr_i,
    input  logic        s_axil_awvalid_i,
    output logic        s_axil_awready_o,
    input  logic [31:0] s_axil_wdata_i,
    input  logic [3:0]  s_axil_wstrb_i,
    input  logic        s_axil_wvalid_i,
    output logic        s_axil_wready_o,
    output logic [1:0]  s_axil_bresp_o,
    output logic        s_axil_bvalid_o,
    input  logic        s_axil_bready_i,

    input  logic [31:0] s_axil_araddr_i,
    input  logic        s_axil_arvalid_i,
    output logic        s_axil_arready_o,
    output logic [31:0] s_axil_rdata_o,
    output logic [1:0]  s_axil_rresp_o,
    output logic        s_axil_rvalid_o,
    input  logic        s_axil_rready_i,

    // Master 0: u200_sysmon_guard (0x0000..0x003C)
    output logic [31:0] m0_axil_awaddr_o,
    output logic        m0_axil_awvalid_o,
    input  logic        m0_axil_awready_i,
    output logic [31:0] m0_axil_wdata_o,
    output logic [3:0]  m0_axil_wstrb_o,
    output logic        m0_axil_wvalid_o,
    input  logic        m0_axil_wready_i,
    input  logic [1:0]  m0_axil_bresp_i,
    input  logic        m0_axil_bvalid_i,
    output logic        m0_axil_bready_o,

    output logic [31:0] m0_axil_araddr_o,
    output logic        m0_axil_arvalid_o,
    input  logic        m0_axil_arready_i,
    input  logic [31:0] m0_axil_rdata_i,
    input  logic [1:0]  m0_axil_rresp_i,
    input  logic        m0_axil_rvalid_i,
    output logic        m0_axil_rready_o,

    // Master 1: W4 SoC Control Regs + 4 KiB UART Capture BRAM (0x0040..0xFFFF)
    output logic [31:0] m1_axil_awaddr_o,
    output logic        m1_axil_awvalid_o,
    input  logic        m1_axil_awready_i,
    output logic [31:0] m1_axil_wdata_o,
    output logic [3:0]  m1_axil_wstrb_o,
    output logic        m1_axil_wvalid_o,
    input  logic        m1_axil_wready_i,
    input  logic [1:0]  m1_axil_bresp_i,
    input  logic        m1_axil_bvalid_i,
    output logic        m1_axil_bready_o,

    output logic [31:0] m1_axil_araddr_o,
    output logic        m1_axil_arvalid_o,
    input  logic        m1_axil_arready_i,
    input  logic [31:0] m1_axil_rdata_i,
    input  logic [1:0]  m1_axil_rresp_i,
    input  logic        m1_axil_rvalid_i,
    output logic        m1_axil_rready_o
);

  // Write FSM (accepts AW & W in any order, forwards single serialized txn)
  typedef enum logic [1:0] {
    AXW_IDLE = 2'd0,
    AXW_FWD  = 2'd1,
    AXW_B    = 2'd2
  } axw_state_e;

  axw_state_e  w_state_q;
  logic        w_aw_seen_q, w_w_seen_q;
  logic [31:0] w_addr_q, w_data_q;
  logic [3:0]  w_strb_q;
  logic        w_sel_m1_q;
  logic        w_m_aw_pend_q, w_m_w_pend_q;
  logic [1:0]  w_bresp_q;

  assign s_axil_awready_o = (w_state_q == AXW_IDLE) && !w_aw_seen_q;
  assign s_axil_wready_o  = (w_state_q == AXW_IDLE) && !w_w_seen_q;

  wire w_aw_now_c = w_aw_seen_q || (s_axil_awvalid_i && s_axil_awready_o);
  wire w_w_now_c  = w_w_seen_q  || (s_axil_wvalid_i  && s_axil_wready_o);
  wire [31:0] w_addr_eff_c = w_aw_seen_q ? w_addr_q : s_axil_awaddr_i;
  wire [31:0] w_data_eff_c = w_w_seen_q  ? w_data_q : s_axil_wdata_i;
  wire [3:0]  w_strb_eff_c = w_w_seen_q  ? w_strb_q : s_axil_wstrb_i;
  wire w_is_m1_c  = (w_addr_eff_c[15:6] != 10'd0);

  assign m0_axil_awaddr_o  = w_addr_q;
  assign m0_axil_awvalid_o = (w_state_q == AXW_FWD) && !w_sel_m1_q && w_m_aw_pend_q;
  assign m0_axil_wdata_o   = w_data_q;
  assign m0_axil_wstrb_o   = w_strb_q;
  assign m0_axil_wvalid_o  = (w_state_q == AXW_FWD) && !w_sel_m1_q && w_m_w_pend_q;
  assign m0_axil_bready_o  = (w_state_q == AXW_FWD) && !w_sel_m1_q && !w_m_aw_pend_q && !w_m_w_pend_q;

  assign m1_axil_awaddr_o  = w_addr_q;
  assign m1_axil_awvalid_o = (w_state_q == AXW_FWD) &&  w_sel_m1_q && w_m_aw_pend_q;
  assign m1_axil_wdata_o   = w_data_q;
  assign m1_axil_wstrb_o   = w_strb_q;
  assign m1_axil_wvalid_o  = (w_state_q == AXW_FWD) &&  w_sel_m1_q && w_m_w_pend_q;
  assign m1_axil_bready_o  = (w_state_q == AXW_FWD) &&  w_sel_m1_q && !w_m_aw_pend_q && !w_m_w_pend_q;

  assign s_axil_bvalid_o   = (w_state_q == AXW_B);
  assign s_axil_bresp_o    = w_bresp_q;

  // Read FSM
  typedef enum logic [1:0] {
    AXR_IDLE = 2'd0,
    AXR_AR   = 2'd1,
    AXR_R    = 2'd2,
    AXR_RET  = 2'd3
  } axr_state_e;

  axr_state_e  r_state_q;
  logic [31:0] r_addr_q;
  logic        r_sel_m1_q;
  logic        r_is_magic_q;
  logic [31:0] r_data_q;
  logic [1:0]  r_resp_q;

  assign s_axil_arready_o  = (r_state_q == AXR_IDLE);
  assign m0_axil_araddr_o  = r_addr_q;
  assign m0_axil_arvalid_o = (r_state_q == AXR_AR) && !r_sel_m1_q;
  assign m0_axil_rready_o  = (r_state_q == AXR_R)  && !r_sel_m1_q;

  assign m1_axil_araddr_o  = r_addr_q;
  assign m1_axil_arvalid_o = (r_state_q == AXR_AR) &&  r_sel_m1_q;
  assign m1_axil_rready_o  = (r_state_q == AXR_R)  &&  r_sel_m1_q;

  assign s_axil_rvalid_o   = (r_state_q == AXR_RET);
  assign s_axil_rdata_o    = r_is_magic_q ? TOP_MAGIC : r_data_q;
  assign s_axil_rresp_o    = r_resp_q;

  always_ff @(posedge clk_i) begin : ff_axil_split
    if (rst_i) begin
      w_state_q     <= AXW_IDLE;
      w_aw_seen_q   <= 1'b0;
      w_w_seen_q    <= 1'b0;
      w_addr_q      <= 32'd0;
      w_data_q      <= 32'd0;
      w_strb_q      <= 4'd0;
      w_sel_m1_q    <= 1'b0;
      w_m_aw_pend_q <= 1'b0;
      w_m_w_pend_q  <= 1'b0;
      w_bresp_q     <= 2'b00;
      r_state_q     <= AXR_IDLE;
      r_addr_q      <= 32'd0;
      r_sel_m1_q    <= 1'b0;
      r_is_magic_q  <= 1'b0;
      r_data_q      <= 32'd0;
      r_resp_q      <= 2'b00;
    end else begin
      // Write channel
      unique case (w_state_q)
        AXW_IDLE: begin
          if (s_axil_awvalid_i && s_axil_awready_o) begin
            w_aw_seen_q <= 1'b1;
            w_addr_q    <= s_axil_awaddr_i;
          end
          if (s_axil_wvalid_i && s_axil_wready_o) begin
            w_w_seen_q <= 1'b1;
            w_data_q   <= s_axil_wdata_i;
            w_strb_q   <= s_axil_wstrb_i;
          end
          if (w_aw_now_c && w_w_now_c) begin
            w_aw_seen_q   <= 1'b0;
            w_w_seen_q    <= 1'b0;
            w_addr_q      <= w_addr_eff_c;
            w_data_q      <= w_data_eff_c;
            w_strb_q      <= w_strb_eff_c;
            w_sel_m1_q    <= w_is_m1_c;
            w_m_aw_pend_q <= 1'b1;
            w_m_w_pend_q  <= 1'b1;
            w_state_q     <= AXW_FWD;
          end
        end
        AXW_FWD: begin
          if (w_m_aw_pend_q && (w_sel_m1_q ? m1_axil_awready_i : m0_axil_awready_i)) begin
            w_m_aw_pend_q <= 1'b0;
          end
          if (w_m_w_pend_q && (w_sel_m1_q ? m1_axil_wready_i : m0_axil_wready_i)) begin
            w_m_w_pend_q <= 1'b0;
          end
          if (!w_m_aw_pend_q && !w_m_w_pend_q) begin
            if (w_sel_m1_q ? m1_axil_bvalid_i : m0_axil_bvalid_i) begin
              w_bresp_q <= w_sel_m1_q ? m1_axil_bresp_i : m0_axil_bresp_i;
              w_state_q <= AXW_B;
            end
          end
        end
        AXW_B: begin
          if (s_axil_bready_i) begin
            w_state_q <= AXW_IDLE;
          end
        end
        default: w_state_q <= AXW_IDLE;
      endcase

      // Read channel
      unique case (r_state_q)
        AXR_IDLE: begin
          if (s_axil_arvalid_i) begin
            r_addr_q     <= s_axil_araddr_i;
            r_sel_m1_q   <= (s_axil_araddr_i[15:6] != 10'd0);
            r_is_magic_q <= (s_axil_araddr_i[15:2] == 14'd0);
            r_state_q    <= AXR_AR;
          end
        end
        AXR_AR: begin
          if (r_sel_m1_q ? m1_axil_arready_i : m0_axil_arready_i) begin
            r_state_q <= AXR_R;
          end
        end
        AXR_R: begin
          if (r_sel_m1_q ? m1_axil_rvalid_i : m0_axil_rvalid_i) begin
            r_data_q  <= r_sel_m1_q ? m1_axil_rdata_i : m0_axil_rdata_i;
            r_resp_q  <= r_sel_m1_q ? m1_axil_rresp_i : m0_axil_rresp_i;
            r_state_q <= AXR_RET;
          end
        end
        AXR_RET: begin
          if (s_axil_rready_i) begin
            r_state_q <= AXR_IDLE;
          end
        end
        default: r_state_q <= AXR_IDLE;
      endcase
    end
  end

endmodule : w4_vcu1525_axil_split

// ============================================================================
// 2. W4 Core 64-bit AXI4 Demux + ACLINT + PLIC + UART16550A + Tohost Snoop
// ============================================================================
module w4_vcu1525_axi_fabric #(
    parameter int unsigned AXI_ID_W = 4,
    parameter int unsigned RTC_DIV  = 5   // 50 MHz / 5 = 10.0 MHz timebase
) (
    input  logic                clk_i,
    input  logic                rst_i,
    input  logic                allow_new_req_i,
    input  logic                core_in_reset_i,
    input  logic [63:0]         tohost_addr_i,
    input  logic                perf_clr_i,

    // Upstream 64-bit AXI4 Slave (from w4_chimera_mpu_axi4_top)
    input  logic [AXI_ID_W-1:0] s_axi_awid_i,
    input  logic [63:0]         s_axi_awaddr_i,
    input  logic [7:0]          s_axi_awlen_i,
    input  logic [2:0]          s_axi_awsize_i,
    input  logic [1:0]          s_axi_awburst_i,
    input  logic                s_axi_awlock_i,
    input  logic [3:0]          s_axi_awcache_i,
    input  logic [2:0]          s_axi_awprot_i,
    input  logic [3:0]          s_axi_awqos_i,
    input  logic                s_axi_awvalid_i,
    output logic                s_axi_awready_o,

    input  logic [63:0]         s_axi_wdata_i,
    input  logic [7:0]          s_axi_wstrb_i,
    input  logic                s_axi_wlast_i,
    input  logic                s_axi_wvalid_i,
    output logic                s_axi_wready_o,

    output logic [AXI_ID_W-1:0] s_axi_bid_o,
    output logic [1:0]          s_axi_bresp_o,
    output logic                s_axi_bvalid_o,
    input  logic                s_axi_bready_i,

    input  logic [AXI_ID_W-1:0] s_axi_arid_i,
    input  logic [63:0]         s_axi_araddr_i,
    input  logic [7:0]          s_axi_arlen_i,
    input  logic [2:0]          s_axi_arsize_i,
    input  logic [1:0]          s_axi_arburst_i,
    input  logic                s_axi_arlock_i,
    input  logic [3:0]          s_axi_arcache_i,
    input  logic [2:0]          s_axi_arprot_i,
    input  logic [3:0]          s_axi_arqos_i,
    input  logic                s_axi_arvalid_i,
    output logic                s_axi_arready_o,

    output logic [AXI_ID_W-1:0] s_axi_rid_o,
    output logic [63:0]         s_axi_rdata_o,
    output logic [1:0]          s_axi_rresp_o,
    output logic                s_axi_rlast_o,
    output logic                s_axi_rvalid_o,
    input  logic                s_axi_rready_i,

    // Downstream 64-bit AXI4 Master -> Vivado BD S_AXI_W4_DUT (4 GiB C2 DDR4)
    output logic [AXI_ID_W-1:0] m_ddr_awid_o,
    output logic [35:0]         m_ddr_awaddr_o,
    output logic [7:0]          m_ddr_awlen_o,
    output logic [2:0]          m_ddr_awsize_o,
    output logic [1:0]          m_ddr_awburst_o,
    output logic                m_ddr_awlock_o,
    output logic [3:0]          m_ddr_awcache_o,
    output logic [2:0]          m_ddr_awprot_o,
    output logic [3:0]          m_ddr_awqos_o,
    output logic                m_ddr_awvalid_o,
    input  logic                m_ddr_awready_i,

    output logic [63:0]         m_ddr_wdata_o,
    output logic [7:0]          m_ddr_wstrb_o,
    output logic                m_ddr_wlast_o,
    output logic                m_ddr_wvalid_o,
    input  logic                m_ddr_wready_i,

    input  logic [AXI_ID_W-1:0] m_ddr_bid_i,
    input  logic [1:0]          m_ddr_bresp_i,
    input  logic                m_ddr_bvalid_i,
    output logic                m_ddr_bready_o,

    output logic [AXI_ID_W-1:0] m_ddr_arid_o,
    output logic [35:0]         m_ddr_araddr_o,
    output logic [7:0]          m_ddr_arlen_o,
    output logic [2:0]          m_ddr_arsize_o,
    output logic [1:0]          m_ddr_arburst_o,
    output logic                m_ddr_arlock_o,
    output logic [3:0]          m_ddr_arcache_o,
    output logic [2:0]          m_ddr_arprot_o,
    output logic [3:0]          m_ddr_arqos_o,
    output logic                m_ddr_arvalid_o,
    input  logic                m_ddr_arready_i,

    input  logic [AXI_ID_W-1:0] m_ddr_rid_i,
    input  logic [63:0]         m_ddr_rdata_i,
    input  logic [1:0]          m_ddr_rresp_i,
    input  logic                m_ddr_rlast_i,
    input  logic                m_ddr_rvalid_i,
    output logic                m_ddr_rready_o,

    // Core Interrupts & Timebase
    output logic                irq_msip_o,
    output logic                irq_mtip_o,
    output logic                irq_meip_o,
    output logic                irq_seip_o,
    output logic [63:0]         mtime_o,

    // UART16550A Host Stream
    output logic                uart_tx_valid_o,
    output logic [7:0]          uart_tx_data_o,
    input  logic                uart_rx_valid_i,
    output logic                uart_rx_ready_o,
    input  logic [7:0]          uart_rx_data_i,

    // Snoop, Telemetry & Quiesce Status
    output logic                tohost_hit_o,
    output logic [63:0]         tohost_val_o,
    output logic                fabric_idle_o,
    output logic [15:0]         ddr_rd_cnt_o,
    output logic [15:0]         ddr_wr_cnt_o,
    output logic [7:0]          axi_rd_err_cnt_o,
    output logic [7:0]          axi_wr_err_cnt_o
);

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_s_axi_c = (^s_axi_awcache_i) ^ (^s_axi_awprot_i) ^ (^s_axi_awqos_i) ^
                        (^s_axi_arcache_i) ^ (^s_axi_arprot_i) ^ (^s_axi_arqos_i) ^
                        (^m_ddr_bid_i);
  /* verilator lint_on UNUSEDSIGNAL */

  // --------------------------------------------------------------------------
  // Address Region Decode (matches mosaic_cfg_pkg_vcu1525_ddr4.svh & DTS)
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {
    SLV_DRAM   = 3'd0,
    SLV_ACLINT = 3'd1,
    SLV_PLIC   = 3'd2,
    SLV_UART   = 3'd3,
    SLV_STUB   = 3'd4,
    SLV_ERR    = 3'd5
  } slv_sel_e;

  function automatic slv_sel_e decode_pa(input logic [63:0] pa);
    if ((pa >= 64'h0000_0000_8000_0000) && (pa < 64'h0000_0001_8000_0000)) begin
      return SLV_DRAM;
    end else if ((pa >= 64'h0000_0000_0200_0000) && (pa < 64'h0000_0000_0201_0000)) begin
      return SLV_ACLINT;
    end else if ((pa >= 64'h0000_0000_0C00_0000) && (pa < 64'h0000_0000_1000_0000)) begin
      return SLV_PLIC;
    end else if ((pa >= 64'h0000_0000_1000_0000) && (pa < 64'h0000_0000_1000_1000)) begin
      return SLV_UART;
    end else if (((pa >= 64'h0000_0000_1000_1000) && (pa < 64'h0000_0000_1004_0000)) ||
                 (pa < 64'h0000_0000_0000_2000)) begin
      return SLV_STUB;
    end else begin
      return SLV_ERR;
    end
  endfunction

  // --------------------------------------------------------------------------
  // 10 MHz RTC Divider -> Canonical ACLINT / PLIC / UART16550A
  // --------------------------------------------------------------------------
  logic [3:0] rtc_div_q;
  logic       rtc_tick_c;
  assign rtc_tick_c = (rtc_div_q == 4'(RTC_DIV - 1));

  always_ff @(posedge clk_i) begin : ff_rtc_div
    if (rst_i) begin
      rtc_div_q <= 4'd0;
    end else if (rtc_tick_c) begin
      rtc_div_q <= 4'd0;
    end else begin
      rtc_div_q <= rtc_div_q + 4'd1;
    end
  end

  // Shared serialized MMIO request/response bus for ACLINT / PLIC / UART
  logic        mmio_req_valid_c;
  logic        mmio_req_we_c;
  logic [25:0] mmio_req_addr_c;
  logic [63:0] mmio_req_wdata_c;
  logic [7:0]  mmio_req_wstrb_c;
  slv_sel_e    mmio_req_slv_c;
  logic        mmio_rsp_ready_c;

  wire [31:0] mmio_wdata32_c = mmio_req_addr_c[2] ? mmio_req_wdata_c[63:32] : mmio_req_wdata_c[31:0];

  logic        aclint_req_rdy_w, aclint_rsp_v_w, aclint_rsp_err_w;
  logic [63:0] aclint_rsp_rdata_w;
  logic [0:0]  aclint_msip_w, aclint_mtip_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [0:0]  aclint_ssip_set_w, aclint_ssip_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_aclint #(
      .NUM_HARTS (1),
      .ASYNC_RTC (1'b0)
  ) u_aclint (
      .clk_i            (clk_i),
      .rst_ni           (!rst_i),
      .rtc_tick_i       (rtc_tick_c),
      .rtc_clk_i        (1'b0),
      .rtc_rst_n_i      (1'b1),
      .mmio_req_valid_i (mmio_req_valid_c && (mmio_req_slv_c == SLV_ACLINT)),
      .mmio_req_ready_o (aclint_req_rdy_w),
      .mmio_req_we_i    (mmio_req_we_c),
      .mmio_req_addr_i  (mmio_req_addr_c[15:0]),
      .mmio_req_wstrb_i (mmio_req_wstrb_c),
      .mmio_req_wdata_i (mmio_req_wdata_c),
      .mmio_rsp_valid_o (aclint_rsp_v_w),
      .mmio_rsp_ready_i (mmio_rsp_ready_c && (mmio_req_slv_c == SLV_ACLINT)),
      .mmio_rsp_rdata_o (aclint_rsp_rdata_w),
      .mmio_rsp_err_o   (aclint_rsp_err_w),
      .ssip_clr_i       (1'b0),
      .irq_msip_o       (aclint_msip_w),
      .irq_mtip_o       (aclint_mtip_w),
      .irq_ssip_set_o   (aclint_ssip_set_w),
      .irq_ssip_o       (aclint_ssip_w),
      .mtime_o          (mtime_o)
  );
  assign irq_msip_o = aclint_msip_w[0];
  assign irq_mtip_o = aclint_mtip_w[0];

  logic        uart_req_rdy_w, uart_rsp_v_w, uart_rsp_err_w, uart_irq_w;
  logic [31:0] uart_rsp_rdata_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [4:0]  uart_tx_lvl_w, uart_rx_lvl_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_uart16550 #(
      .FIFO_DEPTH (16),
      .REG_SHIFT  (2)
  ) u_uart16550 (
      .clk_i            (clk_i),
      .rst_ni           (!rst_i),
      .mmio_req_valid_i (mmio_req_valid_c && (mmio_req_slv_c == SLV_UART)),
      .mmio_req_ready_o (uart_req_rdy_w),
      .mmio_req_we_i    (mmio_req_we_c),
      .mmio_req_addr_i  (mmio_req_addr_c[7:0]),
      .mmio_req_wdata_i (mmio_wdata32_c),
      .mmio_rsp_valid_o (uart_rsp_v_w),
      .mmio_rsp_ready_i (mmio_rsp_ready_c && (mmio_req_slv_c == SLV_UART)),
      .mmio_rsp_rdata_o (uart_rsp_rdata_w),
      .mmio_rsp_err_o   (uart_rsp_err_w),
      .tx_valid_o       (uart_tx_valid_o),
      .tx_ready_i       (1'b1), // Never stall W4 on UART TX; 4 KiB capture BRAM absorbs all bytes
      .tx_data_o        (uart_tx_data_o),
      .rx_valid_i       (uart_rx_valid_i),
      .rx_ready_o       (uart_rx_ready_o),
      .rx_data_i        (uart_rx_data_i),
      .irq_o            (uart_irq_w),
      .tx_fifo_level_o  (uart_tx_lvl_w),
      .rx_fifo_level_o  (uart_rx_lvl_w)
  );

  logic        plic_req_rdy_w, plic_rsp_v_w, plic_rsp_err_w;
  logic [31:0] plic_rsp_rdata_w;
  logic [0:0]  plic_meip_w, plic_seip_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [1:0]  plic_ctx_irq_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_plic #(
      .NUM_HARTS    (1),
      .NUM_SOURCES  (16),
      .NUM_CONTEXTS (2),
      .PRIO_BITS    (3)
  ) u_plic (
      .clk_i            (clk_i),
      .rst_ni           (!rst_i),
      .irq_src_i        ({15'd0, uart_irq_w}),
      .irq_edge_i       (16'd0),
      .mmio_req_valid_i (mmio_req_valid_c && (mmio_req_slv_c == SLV_PLIC)),
      .mmio_req_ready_o (plic_req_rdy_w),
      .mmio_req_we_i    (mmio_req_we_c),
      .mmio_req_addr_i  (mmio_req_addr_c[25:0]),
      .mmio_req_wdata_i (mmio_wdata32_c),
      .mmio_rsp_valid_o (plic_rsp_v_w),
      .mmio_rsp_ready_i (mmio_rsp_ready_c && (mmio_req_slv_c == SLV_PLIC)),
      .mmio_rsp_rdata_o (plic_rsp_rdata_w),
      .mmio_rsp_err_o   (plic_rsp_err_w),
      .irq_ctx_o        (plic_ctx_irq_w),
      .irq_meip_o       (plic_meip_w),
      .irq_seip_o       (plic_seip_w)
  );
  assign irq_meip_o = plic_meip_w[0];
  assign irq_seip_o = plic_seip_w[0];

  logic        mmio_slv_rdy_c;
  logic        mmio_slv_rsp_v_c;
  logic [63:0] mmio_slv_rdata_c;
  logic        mmio_slv_err_c;

  always_comb begin : comb_mmio_slv_mux
    mmio_slv_rdy_c   = 1'b1;
    mmio_slv_rsp_v_c = 1'b1;
    mmio_slv_rdata_c = 64'd0;
    mmio_slv_err_c   = 1'b0;
    unique case (mmio_req_slv_c)
      SLV_ACLINT: begin
        mmio_slv_rdy_c   = aclint_req_rdy_w;
        mmio_slv_rsp_v_c = aclint_rsp_v_w;
        mmio_slv_rdata_c = aclint_rsp_rdata_w;
        mmio_slv_err_c   = aclint_rsp_err_w;
      end
      SLV_PLIC: begin
        mmio_slv_rdy_c   = plic_req_rdy_w;
        mmio_slv_rsp_v_c = plic_rsp_v_w;
        mmio_slv_rdata_c = {plic_rsp_rdata_w, plic_rsp_rdata_w};
        mmio_slv_err_c   = plic_rsp_err_w;
      end
      SLV_UART: begin
        mmio_slv_rdy_c   = uart_req_rdy_w;
        mmio_slv_rsp_v_c = uart_rsp_v_w;
        mmio_slv_rdata_c = {uart_rsp_rdata_w, uart_rsp_rdata_w};
        mmio_slv_err_c   = uart_rsp_err_w;
      end
      default: begin
        mmio_slv_rdy_c   = 1'b1;
        mmio_slv_rsp_v_c = 1'b1;
        mmio_slv_rdata_c = 64'd0;
        mmio_slv_err_c   = (mmio_req_slv_c == SLV_ERR);
      end
    endcase
  end

  // --------------------------------------------------------------------------
  // Write Path FSM (DDR4 1..8-beat + MMIO single-beat + Tohost Snoop)
  // --------------------------------------------------------------------------
  typedef enum logic [2:0] {
    WR_IDLE     = 3'd0,
    WR_DDR_DATA = 3'd1,
    WR_DDR_B    = 3'd2,
    WR_MMIO_W   = 3'd3,
    WR_MMIO_REQ = 3'd4,
    WR_MMIO_RSP = 3'd5,
    WR_RESP     = 3'd6
  } wr_state_e;

  typedef enum logic [1:0] {
    RDM_IDLE = 2'd0,
    RDM_REQ  = 2'd1,
    RDM_RSP  = 2'd2,
    RDM_RET  = 2'd3
  } rdm_state_e;

  wr_state_e           wr_state_q;
  slv_sel_e            wr_slv_q;
  logic [AXI_ID_W-1:0] wr_id_q;
  logic [63:0]         wr_addr_q;
  logic [7:0]          wr_len_q;
  logic [2:0]          wr_size_q;
  logic [1:0]          wr_burst_q;
  logic                wr_excl_q;
  logic                wr_ddr_aw_pend_q;
  logic                wr_ddr_w_pend_q;
  logic [7:0]          wr_beat_q;
  logic [63:0]         wr_wdata_q;
  logic [7:0]          wr_wstrb_q;
  logic [1:0]          wr_bresp_q;

  rdm_state_e          rdm_state_q;
  slv_sel_e            rdm_slv_q;
  logic [AXI_ID_W-1:0] rdm_id_q;
  logic [25:0]         rdm_addr_q;
  logic [63:0]         rdm_rdata_q;
  logic [1:0]          rdm_rresp_q;

  // Registered DDR4 AR buffer (supports up to 4 outstanding DRAM reads)
  logic                ddr_ar_valid_q;
  logic [AXI_ID_W-1:0] ddr_ar_id_q;
  logic [35:0]         ddr_ar_addr_q;
  logic [7:0]          ddr_ar_len_q;
  logic [2:0]          ddr_ar_size_q;
  logic [1:0]          ddr_ar_burst_q;
  logic [2:0]          ddr_rd_inflight_q;
  logic [(1<<AXI_ID_W)-1:0] ddr_rd_excl_q;

  // Telemetry counters
  logic [15:0]         ddr_rd_cnt_q, ddr_wr_cnt_q;
  logic [7:0]          axi_rd_err_cnt_q, axi_wr_err_cnt_q;
  logic                tohost_hit_q;
  logic [63:0]         tohost_val_q;

  wire slv_sel_e aw_slv_c = decode_pa(s_axi_awaddr_i);
  wire slv_sel_e ar_slv_c = decode_pa(s_axi_araddr_i);
  wire wr_mmio_busy_c = (wr_state_q == WR_MMIO_W) || (wr_state_q == WR_MMIO_REQ) ||
                        (wr_state_q == WR_MMIO_RSP);

  // MMIO shared bus arbitration (mutually exclusive: WR_MMIO vs RDM)
  wire wr_owns_mmio_c = (wr_state_q == WR_MMIO_REQ) || (wr_state_q == WR_MMIO_RSP);
  assign mmio_req_valid_c = (wr_state_q == WR_MMIO_REQ) || (rdm_state_q == RDM_REQ);
  assign mmio_req_we_c    = (wr_state_q == WR_MMIO_REQ);
  assign mmio_req_slv_c   = wr_owns_mmio_c ? wr_slv_q        : rdm_slv_q;
  assign mmio_req_addr_c  = wr_owns_mmio_c ? wr_addr_q[25:0] : rdm_addr_q;
  assign mmio_req_wdata_c = wr_wdata_q;
  assign mmio_req_wstrb_c = wr_wstrb_q;
  assign mmio_rsp_ready_c = (wr_state_q == WR_MMIO_RSP) || (rdm_state_q == RDM_RSP);

  // Write channel handshakes
  assign s_axi_awready_o = allow_new_req_i && (wr_state_q == WR_IDLE) &&
                           ((aw_slv_c == SLV_DRAM) || (rdm_state_q == RDM_IDLE));
  assign s_axi_wready_o  = ((wr_state_q == WR_DDR_DATA) && wr_ddr_w_pend_q && m_ddr_wready_i) ||
                           (wr_state_q == WR_MMIO_W);
  assign s_axi_bvalid_o  = (wr_state_q == WR_RESP) && !core_in_reset_i;
  assign s_axi_bid_o     = wr_id_q;
  assign s_axi_bresp_o   = wr_bresp_q;

  // Downstream DDR4 Write Master
  assign m_ddr_awvalid_o = (wr_state_q == WR_DDR_DATA) && wr_ddr_aw_pend_q;
  assign m_ddr_awid_o    = wr_id_q;
  assign m_ddr_awaddr_o  = {4'd0, ~wr_addr_q[31], wr_addr_q[30:0]}; // PA - 0x8000_0000
  assign m_ddr_awlen_o   = wr_len_q;
  assign m_ddr_awsize_o  = wr_size_q;
  assign m_ddr_awburst_o = wr_burst_q;
  assign m_ddr_awlock_o  = 1'b0;
  assign m_ddr_awcache_o = 4'b0011;
  assign m_ddr_awprot_o  = 3'b000;
  assign m_ddr_awqos_o   = 4'd0;

  assign m_ddr_wvalid_o  = (wr_state_q == WR_DDR_DATA) && wr_ddr_w_pend_q &&
                           (core_in_reset_i ? 1'b1 : s_axi_wvalid_i);
  assign m_ddr_wdata_o   = core_in_reset_i ? 64'd0 : s_axi_wdata_i;
  assign m_ddr_wstrb_o   = core_in_reset_i ? 8'd0  : s_axi_wstrb_i;
  assign m_ddr_wlast_o   = core_in_reset_i ? (wr_beat_q == wr_len_q) : s_axi_wlast_i;
  assign m_ddr_bready_o  = (wr_state_q == WR_DDR_B) || core_in_reset_i;

  // Read channel handshakes
  assign s_axi_arready_o = allow_new_req_i && !ddr_ar_valid_q && (rdm_state_q == RDM_IDLE) &&
                           ((ar_slv_c == SLV_DRAM)
                              ? (ddr_rd_inflight_q < 3'd4)
                              : ((ddr_rd_inflight_q == 3'd0) && !wr_mmio_busy_c &&
                                 !(s_axi_awvalid_i && s_axi_awready_o && (aw_slv_c != SLV_DRAM))));

  assign m_ddr_arvalid_o = ddr_ar_valid_q;
  assign m_ddr_arid_o    = ddr_ar_id_q;
  assign m_ddr_araddr_o  = ddr_ar_addr_q;
  assign m_ddr_arlen_o   = ddr_ar_len_q;
  assign m_ddr_arsize_o  = ddr_ar_size_q;
  assign m_ddr_arburst_o = ddr_ar_burst_q;
  assign m_ddr_arlock_o  = 1'b0;
  assign m_ddr_arcache_o = 4'b0011;
  assign m_ddr_arprot_o  = 3'b000;
  assign m_ddr_arqos_o   = 4'd0;

  wire r_sel_mmio_c      = (rdm_state_q == RDM_RET);
  wire [1:0] ddr_rresp_adj_c = (ddr_rd_excl_q[m_ddr_rid_i] && (m_ddr_rresp_i == 2'b00))
                               ? 2'b01 : m_ddr_rresp_i;
  assign s_axi_rvalid_o  = core_in_reset_i ? 1'b0 : (r_sel_mmio_c ? 1'b1        : m_ddr_rvalid_i);
  assign s_axi_rid_o     = r_sel_mmio_c ? rdm_id_q    : m_ddr_rid_i;
  assign s_axi_rdata_o   = r_sel_mmio_c ? rdm_rdata_q : m_ddr_rdata_i;
  assign s_axi_rresp_o   = r_sel_mmio_c ? rdm_rresp_q : ddr_rresp_adj_c;
  assign s_axi_rlast_o   = r_sel_mmio_c ? 1'b1        : m_ddr_rlast_i;
  assign m_ddr_rready_o  = core_in_reset_i ? 1'b1 : (!r_sel_mmio_c && s_axi_rready_i);

  // Outputs
  assign tohost_hit_o     = tohost_hit_q;
  assign tohost_val_o     = tohost_val_q;
  assign ddr_rd_cnt_o     = ddr_rd_cnt_q;
  assign ddr_wr_cnt_o     = ddr_wr_cnt_q;
  assign axi_rd_err_cnt_o = axi_rd_err_cnt_q;
  assign axi_wr_err_cnt_o = axi_wr_err_cnt_q;
  assign fabric_idle_o    = (wr_state_q == WR_IDLE) && !ddr_ar_valid_q &&
                            (ddr_rd_inflight_q == 3'd0) && (rdm_state_q == RDM_IDLE);

  wire [63:0] wr_cur_beat_addr_c = wr_addr_q + {53'd0, wr_beat_q, 3'b000};
  wire ddr_ar_accept_c = s_axi_arvalid_i && s_axi_arready_o && (ar_slv_c == SLV_DRAM);
  wire ddr_rlast_done_c = m_ddr_rvalid_i && m_ddr_rready_o && m_ddr_rlast_i;

  always_ff @(posedge clk_i) begin : ff_axi_fabric
    if (rst_i) begin
      wr_state_q        <= WR_IDLE;
      wr_slv_q          <= SLV_DRAM;
      wr_id_q           <= '0;
      wr_addr_q         <= 64'd0;
      wr_len_q          <= 8'd0;
      wr_size_q         <= 3'd3;
      wr_burst_q        <= 2'b01;
      wr_excl_q         <= 1'b0;
      wr_ddr_aw_pend_q  <= 1'b0;
      wr_ddr_w_pend_q   <= 1'b0;
      wr_beat_q         <= 8'd0;
      wr_wdata_q        <= 64'd0;
      wr_wstrb_q        <= 8'd0;
      wr_bresp_q        <= 2'b00;
      rdm_state_q       <= RDM_IDLE;
      rdm_slv_q         <= SLV_STUB;
      rdm_id_q          <= '0;
      rdm_addr_q        <= 26'd0;
      rdm_rdata_q       <= 64'd0;
      rdm_rresp_q       <= 2'b00;
      ddr_ar_valid_q    <= 1'b0;
      ddr_ar_id_q       <= '0;
      ddr_ar_addr_q     <= 36'd0;
      ddr_ar_len_q      <= 8'd0;
      ddr_ar_size_q     <= 3'd3;
      ddr_ar_burst_q    <= 2'b01;
      ddr_rd_inflight_q <= 3'd0;
      ddr_rd_excl_q     <= '0;
      ddr_rd_cnt_q      <= 16'd0;
      ddr_wr_cnt_q      <= 16'd0;
      axi_rd_err_cnt_q  <= 8'd0;
      axi_wr_err_cnt_q  <= 8'd0;
      tohost_hit_q      <= 1'b0;
      tohost_val_q      <= 64'd0;
    end else begin
      tohost_hit_q <= 1'b0;
      if (perf_clr_i) begin
        ddr_rd_cnt_q     <= 16'd0;
        ddr_wr_cnt_q     <= 16'd0;
        axi_rd_err_cnt_q <= 8'd0;
        axi_wr_err_cnt_q <= 8'd0;
      end

      // ---------------- Write Path ----------------
      unique case (wr_state_q)
        WR_IDLE: begin
          if (s_axi_awvalid_i && s_axi_awready_o) begin
            wr_slv_q   <= aw_slv_c;
            wr_id_q    <= s_axi_awid_i;
            wr_addr_q  <= s_axi_awaddr_i;
            wr_len_q   <= s_axi_awlen_i;
            wr_size_q  <= s_axi_awsize_i;
            wr_burst_q <= s_axi_awburst_i;
            wr_excl_q  <= s_axi_awlock_i;
            wr_beat_q  <= 8'd0;
            if (aw_slv_c == SLV_DRAM) begin
              wr_ddr_aw_pend_q <= 1'b1;
              wr_ddr_w_pend_q  <= 1'b1;
              wr_state_q       <= WR_DDR_DATA;
            end else begin
              wr_state_q       <= WR_MMIO_W;
            end
          end
        end

        WR_DDR_DATA: begin
          logic aw_done_v;
          logic w_done_v;
          aw_done_v = !wr_ddr_aw_pend_q || (m_ddr_awvalid_o && m_ddr_awready_i);
          w_done_v  = !wr_ddr_w_pend_q  || (m_ddr_wvalid_o && m_ddr_wready_i && m_ddr_wlast_o);
          if (wr_ddr_aw_pend_q && m_ddr_awvalid_o && m_ddr_awready_i) begin
            wr_ddr_aw_pend_q <= 1'b0;
          end
          if (wr_ddr_w_pend_q && m_ddr_wvalid_o && m_ddr_wready_i) begin
            if (!core_in_reset_i &&
                (wr_cur_beat_addr_c == tohost_addr_i) &&
                (|s_axi_wstrb_i) &&
                (s_axi_wdata_i != 64'd0)) begin
              tohost_hit_q <= 1'b1;
              tohost_val_q <= s_axi_wdata_i;
            end
            if (m_ddr_wlast_o) begin
              wr_ddr_w_pend_q <= 1'b0;
            end else begin
              wr_beat_q <= wr_beat_q + 8'd1;
            end
          end
          if (aw_done_v && w_done_v) begin
            wr_state_q <= WR_DDR_B;
          end
        end

        WR_DDR_B: begin
          if (m_ddr_bvalid_i && m_ddr_bready_o) begin
            ddr_wr_cnt_q <= ddr_wr_cnt_q + 16'd1;
            if (m_ddr_bresp_i[1]) begin
              axi_wr_err_cnt_q <= axi_wr_err_cnt_q + 8'd1;
            end
            wr_bresp_q <= (wr_excl_q && (m_ddr_bresp_i == 2'b00)) ? 2'b01 : m_ddr_bresp_i;
            wr_state_q <= core_in_reset_i ? WR_IDLE : WR_RESP;
          end
        end

        WR_MMIO_W: begin
          if (core_in_reset_i) begin
            wr_state_q <= WR_IDLE;
          end else if (s_axi_wvalid_i && s_axi_wready_o) begin
            wr_wdata_q <= s_axi_wdata_i;
            wr_wstrb_q <= s_axi_wstrb_i;
            if (s_axi_wlast_i) begin
              if (wr_slv_q == SLV_STUB) begin
                wr_bresp_q <= 2'b00;
                wr_state_q <= WR_RESP;
              end else if (wr_slv_q == SLV_ERR) begin
                wr_bresp_q       <= 2'b10;
                axi_wr_err_cnt_q <= axi_wr_err_cnt_q + 8'd1;
                wr_state_q       <= WR_RESP;
              end else begin
                wr_state_q <= WR_MMIO_REQ;
              end
            end
          end
        end

        WR_MMIO_REQ: begin
          if (mmio_slv_rdy_c) begin
            wr_state_q <= WR_MMIO_RSP;
          end
        end

        WR_MMIO_RSP: begin
          if (mmio_slv_rsp_v_c) begin
            wr_bresp_q <= mmio_slv_err_c ? 2'b10 : 2'b00;
            if (mmio_slv_err_c) begin
              axi_wr_err_cnt_q <= axi_wr_err_cnt_q + 8'd1;
            end
            wr_state_q <= core_in_reset_i ? WR_IDLE : WR_RESP;
          end
        end

        WR_RESP: begin
          if (core_in_reset_i || s_axi_bready_i) begin
            wr_state_q <= WR_IDLE;
          end
        end

        default: wr_state_q <= WR_IDLE;
      endcase

      // ---------------- Read Path ----------------
      // DDR4 AR register
      if (ddr_ar_valid_q && m_ddr_arready_i) begin
        ddr_ar_valid_q <= 1'b0;
      end
      if (ddr_ar_accept_c) begin
        ddr_ar_valid_q <= 1'b1;
        ddr_ar_id_q    <= s_axi_arid_i;
        ddr_ar_addr_q  <= {4'd0, ~s_axi_araddr_i[31], s_axi_araddr_i[30:0]}; // PA - 0x8000_0000
        ddr_ar_len_q   <= s_axi_arlen_i;
        ddr_ar_size_q  <= s_axi_arsize_i;
        ddr_ar_burst_q <= s_axi_arburst_i;
        ddr_rd_excl_q[s_axi_arid_i] <= s_axi_arlock_i;
      end

      // Outstanding DRAM read counter & error tracking
      if (ddr_ar_accept_c && !ddr_rlast_done_c) begin
        ddr_rd_inflight_q <= ddr_rd_inflight_q + 3'd1;
      end else if (!ddr_ar_accept_c && ddr_rlast_done_c && (ddr_rd_inflight_q != 3'd0)) begin
        ddr_rd_inflight_q <= ddr_rd_inflight_q - 3'd1;
      end
      if (ddr_rlast_done_c) begin
        ddr_rd_cnt_q <= ddr_rd_cnt_q + 16'd1;
      end
      if (m_ddr_rvalid_i && m_ddr_rready_o && m_ddr_rresp_i[1]) begin
        axi_rd_err_cnt_q <= axi_rd_err_cnt_q + 8'd1;
      end

      // MMIO Read FSM
      unique case (rdm_state_q)
        RDM_IDLE: begin
          if (s_axi_arvalid_i && s_axi_arready_o && (ar_slv_c != SLV_DRAM)) begin
            rdm_slv_q  <= ar_slv_c;
            rdm_id_q   <= s_axi_arid_i;
            rdm_addr_q <= s_axi_araddr_i[25:0];
            if (ar_slv_c == SLV_STUB) begin
              rdm_rdata_q <= 64'd0;
              rdm_rresp_q <= 2'b00;
              rdm_state_q <= RDM_RET;
            end else if (ar_slv_c == SLV_ERR) begin
              rdm_rdata_q      <= 64'd0;
              rdm_rresp_q      <= 2'b10;
              axi_rd_err_cnt_q <= axi_rd_err_cnt_q + 8'd1;
              rdm_state_q      <= RDM_RET;
            end else begin
              rdm_state_q <= RDM_REQ;
            end
          end
        end
        RDM_REQ: begin
          if (mmio_slv_rdy_c) begin
            rdm_state_q <= RDM_RSP;
          end
        end
        RDM_RSP: begin
          if (mmio_slv_rsp_v_c) begin
            rdm_rdata_q <= mmio_slv_rdata_c;
            rdm_rresp_q <= mmio_slv_err_c ? 2'b10 : 2'b00;
            if (mmio_slv_err_c) begin
              axi_rd_err_cnt_q <= axi_rd_err_cnt_q + 8'd1;
            end
            rdm_state_q <= core_in_reset_i ? RDM_IDLE : RDM_RET;
          end
        end
        RDM_RET: begin
          if (core_in_reset_i || s_axi_rready_i) begin
            rdm_state_q <= RDM_IDLE;
          end
        end
        default: rdm_state_q <= RDM_IDLE;
      endcase
    end
  end

endmodule : w4_vcu1525_axi_fabric

// ============================================================================
// 3. Complete Portable W4 v3.1 Core + Fabric + Control Regs + 4 KiB UART BRAM
// ============================================================================
module w4_vcu1525_core_subsys #(
    parameter int unsigned AXI_ID_W       = 4,
    parameter int unsigned RTC_DIV        = 5,
    parameter bit          USE_F2_BRINGUP = 1'b0
) (
    input  logic                clk_sys_i,
    input  logic                clk_dut_i,
    input  logic                sys_rst_i,
    input  logic                guard_dut_rst_i,   // from u200_sysmon_guard.dut_rst_o
    input  logic                thermal_rst_i,     // from u200_sysmon_guard.thermal_rst_o

    // Control BAR AXI4-Lite Slave (0x0040..0xFFFF)
    input  logic [31:0]         s_axil_awaddr_i,
    input  logic                s_axil_awvalid_i,
    output logic                s_axil_awready_o,
    input  logic [31:0]         s_axil_wdata_i,
    input  logic [3:0]          s_axil_wstrb_i,
    input  logic                s_axil_wvalid_i,
    output logic                s_axil_wready_o,
    output logic [1:0]          s_axil_bresp_o,
    output logic                s_axil_bvalid_o,
    input  logic                s_axil_bready_i,

    input  logic [31:0]         s_axil_araddr_i,
    input  logic                s_axil_arvalid_i,
    output logic                s_axil_arready_o,
    output logic [31:0]         s_axil_rdata_o,
    output logic [1:0]          s_axil_rresp_o,
    output logic                s_axil_rvalid_o,
    input  logic                s_axil_rready_i,

    // Downstream 64-bit AXI4 Master -> Vivado BD S_AXI_W4_DUT (4 GiB C2 DDR4)
    output logic [AXI_ID_W-1:0] m_ddr_awid_o,
    output logic [35:0]         m_ddr_awaddr_o,
    output logic [7:0]          m_ddr_awlen_o,
    output logic [2:0]          m_ddr_awsize_o,
    output logic [1:0]          m_ddr_awburst_o,
    output logic                m_ddr_awlock_o,
    output logic [3:0]          m_ddr_awcache_o,
    output logic [2:0]          m_ddr_awprot_o,
    output logic [3:0]          m_ddr_awqos_o,
    output logic                m_ddr_awvalid_o,
    input  logic                m_ddr_awready_i,

    output logic [63:0]         m_ddr_wdata_o,
    output logic [7:0]          m_ddr_wstrb_o,
    output logic                m_ddr_wlast_o,
    output logic                m_ddr_wvalid_o,
    input  logic                m_ddr_wready_i,

    input  logic [AXI_ID_W-1:0] m_ddr_bid_i,
    input  logic [1:0]          m_ddr_bresp_i,
    input  logic                m_ddr_bvalid_i,
    output logic                m_ddr_bready_o,

    output logic [AXI_ID_W-1:0] m_ddr_arid_o,
    output logic [35:0]         m_ddr_araddr_o,
    output logic [7:0]          m_ddr_arlen_o,
    output logic [2:0]          m_ddr_arsize_o,
    output logic [1:0]          m_ddr_arburst_o,
    output logic                m_ddr_arlock_o,
    output logic [3:0]          m_ddr_arcache_o,
    output logic [2:0]          m_ddr_arprot_o,
    output logic [3:0]          m_ddr_arqos_o,
    output logic                m_ddr_arvalid_o,
    input  logic                m_ddr_arready_i,

    input  logic [AXI_ID_W-1:0] m_ddr_rid_i,
    input  logic [63:0]         m_ddr_rdata_i,
    input  logic [1:0]          m_ddr_rresp_i,
    input  logic                m_ddr_rlast_i,
    input  logic                m_ddr_rvalid_i,
    output logic                m_ddr_rready_o,

    output logic                w4_running_o
);

  // --------------------------------------------------------------------------
  // Control Registers & Quiesce-Safe Core Reset FSM
  // --------------------------------------------------------------------------
  logic        dut_run_q;
  logic        cache_en_q, fe_bpu_en_q, fe_fast_fetch_en_q, ztso_force_en_q, pg16k_en_q;
  logic [63:0] tohost_addr_q;
  logic        uart_clr_pulse_q, perf_clr_pulse_q;

  typedef enum logic [1:0] {
    RST_HELD    = 2'd0,
    RST_RUNNING = 2'd1,
    RST_QUIESCE = 2'd2
  } core_rst_state_e;

  core_rst_state_e core_rst_state_q;
  logic [9:0]      quiesce_cnt_q;
  logic            fabric_idle_w;
  logic            core_rst_n_q;

  wire want_run_c = dut_run_q && !guard_dut_rst_i && !thermal_rst_i;
  wire core_active_c = (core_rst_state_q != RST_HELD) && !sys_rst_i && !thermal_rst_i;
  wire allow_new_req_c = (core_rst_state_q == RST_RUNNING) && want_run_c;
  assign w4_running_o = (core_rst_state_q == RST_RUNNING);

  always_ff @(posedge clk_sys_i) begin : ff_quiesce_rst
    if (sys_rst_i || thermal_rst_i) begin
      core_rst_state_q <= RST_HELD;
      quiesce_cnt_q    <= 10'd0;
      core_rst_n_q     <= 1'b0;
    end else begin
      unique case (core_rst_state_q)
        RST_HELD: begin
          quiesce_cnt_q <= 10'd0;
          if (want_run_c && fabric_idle_w) begin
            core_rst_state_q <= RST_RUNNING;
            core_rst_n_q     <= 1'b1;
          end else begin
            core_rst_n_q     <= 1'b0;
          end
        end
        RST_RUNNING: begin
          if (!want_run_c) begin
            quiesce_cnt_q    <= 10'd0;
            core_rst_state_q <= fabric_idle_w ? RST_HELD : RST_QUIESCE;
            core_rst_n_q     <= !fabric_idle_w;
          end else begin
            core_rst_n_q     <= 1'b1;
          end
        end
        RST_QUIESCE: begin
          if (fabric_idle_w || (quiesce_cnt_q == 10'h3FF)) begin
            core_rst_state_q <= RST_HELD;
            core_rst_n_q     <= 1'b0;
          end else begin
            quiesce_cnt_q    <= quiesce_cnt_q + 10'd1;
            core_rst_n_q     <= 1'b1;
          end
        end
        default: begin
          core_rst_state_q <= RST_HELD;
          core_rst_n_q     <= 1'b0;
        end
      endcase
    end
  end

  // --------------------------------------------------------------------------
  // Canonical W4 Chimera-Omni v3.1 Core (`w4_chimera_mpu_axi4_top`)
  // --------------------------------------------------------------------------
  logic [AXI_ID_W-1:0] w4_awid, w4_bid, w4_arid, w4_rid;
  logic [63:0]         w4_awaddr, w4_wdata, w4_araddr, w4_rdata;
  logic [7:0]          w4_awlen, w4_wstrb, w4_arlen;
  logic [2:0]          w4_awsize, w4_awprot, w4_arsize, w4_arprot;
  logic [1:0]          w4_awburst, w4_bresp, w4_arburst, w4_rresp;
  logic [3:0]          w4_awcache, w4_awqos, w4_arcache, w4_arqos;
  logic                w4_awlock, w4_awvalid, w4_awready;
  logic                w4_wlast, w4_wvalid, w4_wready;
  logic                w4_bvalid, w4_bready;
  logic                w4_arlock, w4_arvalid, w4_arready;
  logic                w4_rlast, w4_rvalid, w4_rready;

  logic                irq_msip_w, irq_mtip_w, irq_meip_w, irq_seip_w;
  logic [63:0]         mtime_w;
  logic                w4_wfi_halt, w4_inflight_busy, w4_ztso_en;
  logic [1:0]          w4_priv_mode;
  logic [63:0]         w4_arch_pc;
  logic [31:0]         w4_commit_ctr, w4_cycle_ctr;
  logic                w4_trap_valid;
  logic [63:0]         w4_trap_cause, w4_trap_epc;
  logic [31:0]         w4_vec_retire_ctr, w4_ztso_replay_ctr;
  logic [31:0]         w4_product_id;
  logic [2:0]          w4_product_sku, w4_product_node;
  logic [63:0]         w4_cfg_hash;
  logic                w4_cfg_hash_match, w4_geom_sku_match;
  logic [7:0]          w4_geom_decode_w, w4_geom_retire_w;
  logic [15:0]         w4_geom_rob_n, w4_geom_prf_n;

  // Deterministic LFSR entropy seed for Zkr CSR reads
  logic [15:0] entropy_lfsr_q;
  always_ff @(posedge clk_sys_i) begin : ff_entropy
    if (sys_rst_i) entropy_lfsr_q <= 16'hACE1;
    else           entropy_lfsr_q <= {entropy_lfsr_q[14:0],
                                      entropy_lfsr_q[15] ^ entropy_lfsr_q[13] ^
                                      entropy_lfsr_q[12] ^ entropy_lfsr_q[10]};
  end

  generate
    if (!USE_F2_BRINGUP) begin : g_std_prod_core
      /* verilator lint_off PINCONNECTEMPTY */
      w4_chimera_mpu_axi4_top #(
          .HART_ID                 (0),
          .RESET_PC                (64'h0000_0000_8000_0000),
          .SKU                     (w4_chimera_mpu_pkg::SKU_STD_PROD),
          .NODE                    (w4_chimera_mpu_pkg::NODE_NANGATE45),
          .ZTSO_SNOOP_EN           (1'b1),
          .RST_SYNC_STAGES         (2),
          .PMM_PMLEN16_EN          (1'b1),
          .ENABLE_PG16K            (1'b1),
          .L1_REG_DOUT_EN          (1'b0),
          .ICG_EN                  (1'b0),
          .ENABLE_W22_CSRS         (1'b1),
          .ENABLE_AUX6_RENAME      (1'b1),
          .ENABLE_CHIMERA_VM_FETCH (1'b1),
          .EXPECTED_CFG_HASH       (64'd0),
          .AXI_ID_W                (AXI_ID_W)
      ) u_w4_core (
          .clk_i               (clk_dut_i),
          .rst_ni              (core_rst_n_q),
          .cache_en_i          (cache_en_q),
          .fab_dyn_i           (1'b0),
          .fab_sched_mode_i    (2'd0),
          .fe_bpu_en_i         (fe_bpu_en_q),
          .fe_fast_fetch_en_i  (fe_fast_fetch_en_q),
          .ztso_force_en_i     (ztso_force_en_q),

          .m_axi_awid_o        (w4_awid),
          .m_axi_awaddr_o      (w4_awaddr),
          .m_axi_awlen_o       (w4_awlen),
          .m_axi_awsize_o      (w4_awsize),
          .m_axi_awburst_o     (w4_awburst),
          .m_axi_awlock_o      (w4_awlock),
          .m_axi_awcache_o     (w4_awcache),
          .m_axi_awprot_o      (w4_awprot),
          .m_axi_awqos_o       (w4_awqos),
          .m_axi_awvalid_o     (w4_awvalid),
          .m_axi_awready_i     (w4_awready),

          .m_axi_wdata_o       (w4_wdata),
          .m_axi_wstrb_o       (w4_wstrb),
          .m_axi_wlast_o       (w4_wlast),
          .m_axi_wvalid_o      (w4_wvalid),
          .m_axi_wready_i      (w4_wready),

          .m_axi_bid_i         (w4_bid),
          .m_axi_bresp_i       (w4_bresp),
          .m_axi_bvalid_i      (w4_bvalid),
          .m_axi_bready_o      (w4_bready),

          .m_axi_arid_o        (w4_arid),
          .m_axi_araddr_o      (w4_araddr),
          .m_axi_arlen_o       (w4_arlen),
          .m_axi_arsize_o      (w4_arsize),
          .m_axi_arburst_o     (w4_arburst),
          .m_axi_arlock_o      (w4_arlock),
          .m_axi_arcache_o     (w4_arcache),
          .m_axi_arprot_o      (w4_arprot),
          .m_axi_arqos_o       (w4_arqos),
          .m_axi_arvalid_o     (w4_arvalid),
          .m_axi_arready_i     (w4_arready),

          .m_axi_rid_i         (w4_rid),
          .m_axi_rdata_i       (w4_rdata),
          .m_axi_rresp_i       (w4_rresp),
          .m_axi_rlast_i       (w4_rlast),
          .m_axi_rvalid_i      (w4_rvalid),
          .m_axi_rready_o      (w4_rready),

          .snoop_inv_valid_i   (1'b0),
          .snoop_inv_all_i     (1'b0),
          .snoop_inv_pa_i      (64'd0),
          .ztso_en_o           (w4_ztso_en),
          .ztso_replay_valid_o (),
          .ztso_replay_rob_o   (),
          .ztso_replay_lq_idx_o(),
          .ztso_snoop_busy_o   (),
          .ztso_replay_ctr_o   (w4_ztso_replay_ctr),
          .coh_wr_valid_o      (),
          .coh_wr_addr_o       (),
          .coh_wr_bytes_o      (),
          .coh_wr_all_o        (),

          .irq_msip_i          (irq_msip_w),
          .irq_mtip_i          (irq_mtip_w),
          .irq_meip_i          (irq_meip_w),
          .irq_seip_i          (irq_seip_w),
          .mtime_i             (mtime_w),

          .wfi_halt_o          (w4_wfi_halt),
          .inflight_busy_o     (w4_inflight_busy),
          .priv_mode_o         (w4_priv_mode),
          .arch_pc_o           (w4_arch_pc),
          .commit_ctr_o        (w4_commit_ctr),
          .cycle_ctr_o         (w4_cycle_ctr),
          .trap_valid_o        (w4_trap_valid),
          .trap_cause_o        (w4_trap_cause),
          .trap_tval_o         (),
          .trap_epc_o          (w4_trap_epc),
          .vec_macro_ctr_o     (),
          .vec_elem_ctr_o      (),
          .vec_retire_ctr_o    (w4_vec_retire_ctr),
          .vec_vlenb_o         (),
          .vec_vl_o            (),
          .product_id_o        (w4_product_id),
          .product_sku_o       (w4_product_sku),
          .product_node_o      (w4_product_node),
          .product_cfg_hash_o  (w4_cfg_hash),
          .cfg_hash_match_o    (w4_cfg_hash_match),
          .geom_decode_w_o     (w4_geom_decode_w),
          .geom_rename_w_o     (),
          .geom_retire_w_o     (w4_geom_retire_w),
          .geom_rob_n_o        (w4_geom_rob_n),
          .geom_prf_n_o        (w4_geom_prf_n),
          .geom_lq_n_o         (),
          .geom_sq_n_o         (),
          .geom_lsu_n_o        (),
          .geom_fpu_n_o        (),
          .geom_vpu_lanes_o    (),
          .geom_sku_match_o    (w4_geom_sku_match),

          .rvfi_valid_o        (),
          .rvfi_trap_o         (),
          .rvfi_pc_o           (),
          .rvfi_insn_o         (),
          .rvfi_rd_we_o        (),
          .rvfi_rd_addr_o      (),
          .rvfi_rd_wdata_o     (),
          .rvfi_mem_we_o       (),
          .rvfi_mem_addr_o     (),
          .rvfi_mem_wdata_o    (),
          .rvfi_mem_size_o     (),
          .rvfi_csr_we_o       (),
          .rvfi_csr_addr_o     (),
          .rvfi_csr_wdata_o    (),

          .pg16k_en_i          (pg16k_en_q),
          .entropy_seed_i      (entropy_lfsr_q),
          .chimera_cfg_valid_i (1'b0),
          .chimera_cfg_op_i    (3'd0),
          .chimera_cfg_idx_i   (10'd0),
          .chimera_cfg_subword_i(3'd0),
          .chimera_cfg_data_i  (64'd0),
          .chimera_xcmd_valid_i(1'b0),
          .chimera_xcmd_op_i   (3'd0),
          .chimera_xcmd_arg_i  (64'd0),
          .coh_cmo_valid_o     (),
          .coh_cmo_op_o        (),
          .coh_cmo_pa_o        (),
          .coh_cmo_ready_i     (1'b1)
      );
      /* verilator lint_on PINCONNECTEMPTY */
    end else begin : g_f2_bringup_core
      // Official distinct-identity W4_F2_BRINGUP profile (SKU_130NM, 2-wide,
      // ROB=32, PRF=64, 1x IQ=4, LQ=4, SQ=4, LSU=1, 16K/16K L1) with full
      // W4 Chimera-Omni v3.1 ISA/FE/Tile-L0/WCB/SYNC_PRED_SRAM=1 enabled!
      localparam int unsigned P_XLEN    = mosaic_cfg_pkg::MOSAIC_XLEN;
      localparam int unsigned P_FETCH_N = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
      localparam int unsigned P_REQ_W   = (P_FETCH_N <= 1) ? 1 : $clog2(P_FETCH_N);
      localparam int unsigned P_ROB_N   = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
      localparam int unsigned P_EPOCH_W = (P_ROB_N <= 1) ? 2 : ($clog2(P_ROB_N) + 1);

      localparam logic [63:0] F2BU_BASE_HASH = w4_chimera_mpu_pkg::w4_compute_cfg_hash64(
          w4_chimera_mpu_pkg::SKU_130NM,
          8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH),
          8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH),
          16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES),
          16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_LSU_UNITS),
          8'(mosaic_cfg_pkg::MOSAIC_FP_UNITS),
          8'(mosaic_cfg_pkg::MOSAIC_VEC_LANES),
          8'(mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES),
          8'(mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES),
          16'(mosaic_cfg_pkg::MOSAIC_L1I_SETS),
          16'(mosaic_cfg_pkg::MOSAIC_L1D_SETS),
          8'(w4_chimera_mpu_pkg::w4_sku_br_ckpts(w4_chimera_mpu_pkg::SKU_130NM)),
          16'(w4_chimera_mpu_pkg::w4_sku_fe_lbuf_lines(w4_chimera_mpu_pkg::SKU_130NM)),
          8'(w4_chimera_mpu_pkg::w4_sku_lb_depth(w4_chimera_mpu_pkg::SKU_130NM)),
          8'(w4_chimera_mpu_pkg::w4_sku_bpu_upd_n(w4_chimera_mpu_pkg::SKU_130NM)),
          8'(w4_chimera_mpu_pkg::w4_sku_fe_pf_n(w4_chimera_mpu_pkg::SKU_130NM)),
          8'd1,
          1'b1,
          1'b1,
          1'b1,
          1'b1,
          1'b1,
          1'b1,
          w4_chimera_mpu_pkg::w4_sku_vec_compact_pipe128(w4_chimera_mpu_pkg::SKU_130NM),
          w4_chimera_mpu_pkg::w4_sku_generate_unconv(w4_chimera_mpu_pkg::SKU_130NM)
      );
      // Matches gen_f2_bringup_manifest.py (CL_PROFILE_ID=1, SYNC_PRED_SRAM=1)
      localparam logic [63:0] F2BU_ELAB_HASH = w4_chimera_mpu_pkg::w4_mix64(
          F2BU_BASE_HASH,
          {32'h4632_434C, 16'd1, 15'd0, 1'b1}
      );

      logic                 p_rst_sync;
      logic                 p_imem_req_valid, p_imem_req_ready;
      logic [P_XLEN-1:0]    p_imem_req_addr;
      logic [2:0]           p_imem_req_size;
      logic [P_REQ_W-1:0]   p_imem_req_id;
      logic [P_EPOCH_W-1:0] p_imem_req_epoch;
      logic                 p_imem_rsp_valid, p_imem_rsp_ready;
      logic [P_XLEN-1:0]    p_imem_rsp_rdata;
      logic                 p_imem_rsp_fault;
      logic [P_REQ_W-1:0]   p_imem_rsp_id;
      logic [P_EPOCH_W-1:0] p_imem_rsp_epoch;
      logic [2:0]           p_imem_rsp_len;

      logic                 p_dmem_req_valid, p_dmem_req_ready;
      logic                 p_dmem_req_we;
      logic [P_XLEN-1:0]    p_dmem_req_addr;
      logic [2:0]           p_dmem_req_size;
      logic [7:0]           p_dmem_req_wstrb;
      logic [P_XLEN-1:0]    p_dmem_req_wdata;
      logic                 p_dmem_req_amo;
      logic [3:0]           p_dmem_req_amo_op;
      logic                 p_dmem_req_aq, p_dmem_req_rl;
      logic [1:0]           p_dmem_req_pbmt;
      logic                 p_dmem_rsp_valid, p_dmem_rsp_ready;
      logic [P_XLEN-1:0]    p_dmem_rsp_rdata;
      logic                 p_dmem_rsp_fault;

      /* verilator lint_off PINCONNECTEMPTY */
      w4_vu9p_mpu_top #(
          .HART_ID                 (0),
          .RESET_PC                (64'h0000_0000_8000_0000),
          .SKU                     (w4_chimera_mpu_pkg::SKU_130NM),
          .NODE                    (w4_chimera_mpu_pkg::NODE_NANGATE45),
          .ZTSO_SNOOP_EN           (1'b1),
          .RST_SYNC_STAGES         (2),
          .PMM_PMLEN16_EN          (1'b1),
          .ENABLE_PG16K            (1'b1),
          .L1_REG_DOUT_EN          (1'b0),
          .ICG_EN                  (1'b0),
          .ENABLE_W22_CSRS         (1'b1),
          .ENABLE_AUX6_RENAME      (1'b1),
          .ENABLE_CHIMERA_VM_FETCH (1'b1),
          .SYNC_PRED_SRAM          (1'b1),
          .ENABLE_TILE_L0          (1'b0),
          .USE_ICS55_HARD_SRAM     (1'b0),
          .OMNI_EN                 (1'b1),
          .W27_CORE_WCB_EN         (1'b1),
          .CHIMERA_V31_FE_EN       (1'b1),
          .LEGACY_PVM_FE_EN        (1'b0),
          .L2_UOC_EN               (1'b0),
          .HIER_MMU_V31_EN         (1'b0),
          .CORE_TLB_SETS           (4),
          .CORE_TLB_WAYS           (2),
          .CORE_FE_LBUF_LINES_OVR  (4),
          .CORE_LB_DEPTH_OVR       (16),
          .CORE_BPU_UPD_N_OVR      (16),
          .CORE_FE_PF_N_OVR        (16),
          .EXPECTED_CFG_HASH       (64'd0)
      ) u_mpu_core (
          .clk_i               (clk_dut_i),
          .rst_ni              (core_rst_n_q),
          .rst_sync_o          (p_rst_sync),
          .cache_en_i          (cache_en_q),
          .fab_dyn_i           (1'b0),
          .fab_sched_mode_i    (2'd0),
          .fe_bpu_en_i         (fe_bpu_en_q),
          .fe_fast_fetch_en_i  (fe_fast_fetch_en_q),
          .ztso_force_en_i     (ztso_force_en_q),
          .imem_req_valid_o    (p_imem_req_valid),
          .imem_req_ready_i    (p_imem_req_ready),
          .imem_req_addr_o     (p_imem_req_addr),
          .imem_req_size_o     (p_imem_req_size),
          .imem_req_id_o       (p_imem_req_id),
          .imem_req_epoch_o    (p_imem_req_epoch),
          .imem_rsp_valid_i    (p_imem_rsp_valid),
          .imem_rsp_ready_o    (p_imem_rsp_ready),
          .imem_rsp_rdata_i    (p_imem_rsp_rdata),
          .imem_rsp_fault_i    (p_imem_rsp_fault),
          .imem_rsp_id_i       (p_imem_rsp_id),
          .imem_rsp_epoch_i    (p_imem_rsp_epoch),
          .imem_rsp_len_i      (p_imem_rsp_len),
          .dmem_req_valid_o    (p_dmem_req_valid),
          .dmem_req_ready_i    (p_dmem_req_ready),
          .dmem_req_we_o       (p_dmem_req_we),
          .dmem_req_dirty_wb_o (),
          .dmem_req_addr_o     (p_dmem_req_addr),
          .dmem_req_size_o     (p_dmem_req_size),
          .dmem_req_wstrb_o    (p_dmem_req_wstrb),
          .dmem_req_wdata_o    (p_dmem_req_wdata),
          .dmem_req_amo_o      (p_dmem_req_amo),
          .dmem_req_amo_op_o   (p_dmem_req_amo_op),
          .dmem_req_aq_o       (p_dmem_req_aq),
          .dmem_req_rl_o       (p_dmem_req_rl),
          .dmem_rsp_valid_i    (p_dmem_rsp_valid),
          .dmem_rsp_ready_o    (p_dmem_rsp_ready),
          .dmem_rsp_rdata_i    (p_dmem_rsp_rdata),
          .dmem_rsp_fault_i    (p_dmem_rsp_fault),
          .snoop_inv_valid_i   (1'b0),
          .snoop_inv_all_i     (1'b0),
          .snoop_inv_pa_i      (64'd0),
          .ztso_en_o           (w4_ztso_en),
          .ztso_replay_valid_o (),
          .ztso_replay_rob_o   (),
          .ztso_replay_lq_idx_o(),
          .ztso_snoop_busy_o   (),
          .ztso_replay_ctr_o   (w4_ztso_replay_ctr),
          .coh_wr_valid_o      (),
          .coh_wr_addr_o       (),
          .coh_wr_bytes_o      (),
          .coh_wr_all_o        (),
          .irq_msip_i          (irq_msip_w),
          .irq_mtip_i          (irq_mtip_w),
          .irq_meip_i          (irq_meip_w),
          .irq_seip_i          (irq_seip_w),
          .mtime_i             (mtime_w),
          .wfi_halt_o          (w4_wfi_halt),
          .inflight_busy_o     (w4_inflight_busy),
          .priv_mode_o         (w4_priv_mode),
          .arch_pc_o           (w4_arch_pc),
          .commit_ctr_o        (w4_commit_ctr),
          .cycle_ctr_o         (w4_cycle_ctr),
          .trap_valid_o        (w4_trap_valid),
          .trap_cause_o        (w4_trap_cause),
          .trap_tval_o         (),
          .trap_epc_o          (w4_trap_epc),
          .vec_macro_ctr_o     (),
          .vec_elem_ctr_o      (),
          .vec_retire_ctr_o    (w4_vec_retire_ctr),
          .vec_vlenb_o         (),
          .vec_vl_o            (),
          .product_id_o        (w4_product_id),
          .product_sku_o       (w4_product_sku),
          .product_node_o      (w4_product_node),
          .geom_decode_w_o     (w4_geom_decode_w),
          .geom_rename_w_o     (),
          .geom_retire_w_o     (w4_geom_retire_w),
          .geom_rob_n_o        (w4_geom_rob_n),
          .geom_prf_n_o        (w4_geom_prf_n),
          .geom_lq_n_o         (),
          .geom_sq_n_o         (),
          .geom_lsu_n_o        (),
          .geom_fpu_n_o        (),
          .geom_vpu_lanes_o    (),
          .geom_sku_match_o    (),
          .rvfi_valid_o        (),
          .rvfi_trap_o         (),
          .rvfi_pc_o           (),
          .rvfi_insn_o         (),
          .rvfi_rd_we_o        (),
          .rvfi_rd_addr_o      (),
          .rvfi_rd_wdata_o     (),
          .rvfi_mem_we_o       (),
          .rvfi_mem_addr_o     (),
          .rvfi_mem_wdata_o    (),
          .rvfi_mem_size_o     (),
          .rvfi_csr_we_o       (),
          .rvfi_csr_addr_o     (),
          .rvfi_csr_wdata_o    (),
          .pg16k_en_i          (pg16k_en_q),
          .entropy_seed_i      (entropy_lfsr_q),
          .chimera_cfg_valid_i (1'b0),
          .chimera_cfg_op_i    (3'd0),
          .chimera_cfg_idx_i   (10'd0),
          .chimera_cfg_subword_i(3'd0),
          .chimera_cfg_data_i  (64'd0),
          .chimera_xcmd_valid_i(1'b0),
          .chimera_xcmd_op_i   (3'd0),
          .chimera_xcmd_arg_i  (64'd0),
          .dmem_req_pbmt_o     (p_dmem_req_pbmt),
          .coh_cmo_valid_o     (),
          .coh_cmo_op_o        (),
          .coh_cmo_pa_o        (),
          .coh_cmo_ready_i     (1'b1),
          .chimera_inj_ready_o ()
      );

      w4_chimera_mpu_axi4_bridge #(
          .ADDR_W   (P_XLEN),
          .DATA_W   (P_XLEN),
          .ID_W     (AXI_ID_W),
          .REQ_ID_W (P_REQ_W),
          .EPOCH_W  (P_EPOCH_W)
      ) u_axi4_bridge (
          .clk_i             (clk_dut_i),
          .rst_i             (p_rst_sync),
          .imem_req_valid_i  (p_imem_req_valid),
          .imem_req_ready_o  (p_imem_req_ready),
          .imem_req_addr_i   (p_imem_req_addr),
          .imem_req_size_i   (p_imem_req_size),
          .imem_req_id_i     (p_imem_req_id),
          .imem_req_epoch_i  (p_imem_req_epoch),
          .imem_rsp_valid_o  (p_imem_rsp_valid),
          .imem_rsp_ready_i  (p_imem_rsp_ready),
          .imem_rsp_rdata_o  (p_imem_rsp_rdata),
          .imem_rsp_fault_o  (p_imem_rsp_fault),
          .imem_rsp_id_o     (p_imem_rsp_id),
          .imem_rsp_epoch_o  (p_imem_rsp_epoch),
          .imem_rsp_len_o    (p_imem_rsp_len),
          .dmem_req_valid_i  (p_dmem_req_valid),
          .dmem_req_ready_o  (p_dmem_req_ready),
          .dmem_req_we_i     (p_dmem_req_we),
          .dmem_req_addr_i   (p_dmem_req_addr),
          .dmem_req_size_i   (p_dmem_req_size),
          .dmem_req_wstrb_i  (p_dmem_req_wstrb),
          .dmem_req_wdata_i  (p_dmem_req_wdata),
          .dmem_req_amo_i    (p_dmem_req_amo),
          .dmem_req_amo_op_i (p_dmem_req_amo_op),
          .dmem_req_aq_i     (p_dmem_req_aq),
          .dmem_req_rl_i     (p_dmem_req_rl),
          .dmem_req_pbmt_i   (p_dmem_req_pbmt),
          .dmem_rsp_valid_o  (p_dmem_rsp_valid),
          .dmem_rsp_ready_i  (p_dmem_rsp_ready),
          .dmem_rsp_rdata_o  (p_dmem_rsp_rdata),
          .dmem_rsp_fault_o  (p_dmem_rsp_fault),
          .m_axi_awid_o      (w4_awid),
          .m_axi_awaddr_o    (w4_awaddr),
          .m_axi_awlen_o     (w4_awlen),
          .m_axi_awsize_o    (w4_awsize),
          .m_axi_awburst_o   (w4_awburst),
          .m_axi_awlock_o    (w4_awlock),
          .m_axi_awcache_o   (w4_awcache),
          .m_axi_awprot_o    (w4_awprot),
          .m_axi_awqos_o     (w4_awqos),
          .m_axi_awvalid_o   (w4_awvalid),
          .m_axi_awready_i   (w4_awready),
          .m_axi_wdata_o     (w4_wdata),
          .m_axi_wstrb_o     (w4_wstrb),
          .m_axi_wlast_o     (w4_wlast),
          .m_axi_wvalid_o    (w4_wvalid),
          .m_axi_wready_i    (w4_wready),
          .m_axi_bid_i       (w4_bid),
          .m_axi_bresp_i     (w4_bresp),
          .m_axi_bvalid_i    (w4_bvalid),
          .m_axi_bready_o    (w4_bready),
          .m_axi_arid_o      (w4_arid),
          .m_axi_araddr_o    (w4_araddr),
          .m_axi_arlen_o     (w4_arlen),
          .m_axi_arsize_o    (w4_arsize),
          .m_axi_arburst_o   (w4_arburst),
          .m_axi_arlock_o    (w4_arlock),
          .m_axi_arcache_o   (w4_arcache),
          .m_axi_arprot_o    (w4_arprot),
          .m_axi_arqos_o     (w4_arqos),
          .m_axi_arvalid_o   (w4_arvalid),
          .m_axi_arready_i   (w4_arready),
          .m_axi_rid_i       (w4_rid),
          .m_axi_rdata_i     (w4_rdata),
          .m_axi_rresp_i     (w4_rresp),
          .m_axi_rlast_i     (w4_rlast),
          .m_axi_rvalid_i    (w4_rvalid),
          .m_axi_rready_o    (w4_rready),
          .snoop_inv_valid_i (1'b0),
          .snoop_inv_all_i   (1'b0),
          .snoop_inv_pa_i    (64'd0)
      );
      /* verilator lint_on PINCONNECTEMPTY */

      assign w4_cfg_hash       = F2BU_ELAB_HASH;
      assign w4_cfg_hash_match = 1'b1;
      assign w4_geom_sku_match = 1'b1;
    end
  endgenerate

  // --------------------------------------------------------------------------
  // AXI4 Fabric + ACLINT + PLIC + UART16550A
  // --------------------------------------------------------------------------
  logic        uart_tx_valid_w;
  logic [7:0]  uart_tx_data_w;
  logic        uart_rx_valid_c, uart_rx_ready_w;
  logic [7:0]  uart_rx_data_c;
  logic        tohost_hit_w;
  logic [63:0] tohost_val_w;
  logic [15:0] ddr_rd_cnt_w, ddr_wr_cnt_w;
  logic [7:0]  axi_rd_err_cnt_w, axi_wr_err_cnt_w;

  w4_vcu1525_axi_fabric #(
      .AXI_ID_W (AXI_ID_W),
      .RTC_DIV  (RTC_DIV)
  ) u_axi_fabric (
      .clk_i            (clk_sys_i),
      .rst_i            (sys_rst_i),
      .allow_new_req_i  (allow_new_req_c),
      .core_in_reset_i  (!core_active_c),
      .tohost_addr_i    (tohost_addr_q),
      .perf_clr_i       (perf_clr_pulse_q),

      .s_axi_awid_i     (w4_awid),
      .s_axi_awaddr_i   (w4_awaddr),
      .s_axi_awlen_i    (w4_awlen),
      .s_axi_awsize_i   (w4_awsize),
      .s_axi_awburst_i  (w4_awburst),
      .s_axi_awlock_i   (w4_awlock),
      .s_axi_awcache_i  (w4_awcache),
      .s_axi_awprot_i   (w4_awprot),
      .s_axi_awqos_i    (w4_awqos),
      .s_axi_awvalid_i  (w4_awvalid),
      .s_axi_awready_o  (w4_awready),

      .s_axi_wdata_i    (w4_wdata),
      .s_axi_wstrb_i    (w4_wstrb),
      .s_axi_wlast_i    (w4_wlast),
      .s_axi_wvalid_i   (w4_wvalid),
      .s_axi_wready_o   (w4_wready),

      .s_axi_bid_o      (w4_bid),
      .s_axi_bresp_o    (w4_bresp),
      .s_axi_bvalid_o   (w4_bvalid),
      .s_axi_bready_i   (w4_bready),

      .s_axi_arid_i     (w4_arid),
      .s_axi_araddr_i   (w4_araddr),
      .s_axi_arlen_i    (w4_arlen),
      .s_axi_arsize_i   (w4_arsize),
      .s_axi_arburst_i  (w4_arburst),
      .s_axi_arlock_i   (w4_arlock),
      .s_axi_arcache_i  (w4_arcache),
      .s_axi_arprot_i   (w4_arprot),
      .s_axi_arqos_i    (w4_arqos),
      .s_axi_arvalid_i  (w4_arvalid),
      .s_axi_arready_o  (w4_arready),

      .s_axi_rid_o      (w4_rid),
      .s_axi_rdata_o    (w4_rdata),
      .s_axi_rresp_o    (w4_rresp),
      .s_axi_rlast_o    (w4_rlast),
      .s_axi_rvalid_o   (w4_rvalid),
      .s_axi_rready_i   (w4_rready),

      .m_ddr_awid_o     (m_ddr_awid_o),
      .m_ddr_awaddr_o   (m_ddr_awaddr_o),
      .m_ddr_awlen_o    (m_ddr_awlen_o),
      .m_ddr_awsize_o   (m_ddr_awsize_o),
      .m_ddr_awburst_o  (m_ddr_awburst_o),
      .m_ddr_awlock_o   (m_ddr_awlock_o),
      .m_ddr_awcache_o  (m_ddr_awcache_o),
      .m_ddr_awprot_o   (m_ddr_awprot_o),
      .m_ddr_awqos_o    (m_ddr_awqos_o),
      .m_ddr_awvalid_o  (m_ddr_awvalid_o),
      .m_ddr_awready_i  (m_ddr_awready_i),

      .m_ddr_wdata_o    (m_ddr_wdata_o),
      .m_ddr_wstrb_o    (m_ddr_wstrb_o),
      .m_ddr_wlast_o    (m_ddr_wlast_o),
      .m_ddr_wvalid_o   (m_ddr_wvalid_o),
      .m_ddr_wready_i   (m_ddr_wready_i),

      .m_ddr_bid_i      (m_ddr_bid_i),
      .m_ddr_bresp_i    (m_ddr_bresp_i),
      .m_ddr_bvalid_i   (m_ddr_bvalid_i),
      .m_ddr_bready_o   (m_ddr_bready_o),

      .m_ddr_arid_o     (m_ddr_arid_o),
      .m_ddr_araddr_o   (m_ddr_araddr_o),
      .m_ddr_arlen_o    (m_ddr_arlen_o),
      .m_ddr_arsize_o   (m_ddr_arsize_o),
      .m_ddr_arburst_o  (m_ddr_arburst_o),
      .m_ddr_arlock_o   (m_ddr_arlock_o),
      .m_ddr_arcache_o  (m_ddr_arcache_o),
      .m_ddr_arprot_o   (m_ddr_arprot_o),
      .m_ddr_arqos_o    (m_ddr_arqos_o),
      .m_ddr_arvalid_o  (m_ddr_arvalid_o),
      .m_ddr_arready_i  (m_ddr_arready_i),

      .m_ddr_rid_i      (m_ddr_rid_i),
      .m_ddr_rdata_i    (m_ddr_rdata_i),
      .m_ddr_rresp_i    (m_ddr_rresp_i),
      .m_ddr_rlast_i    (m_ddr_rlast_i),
      .m_ddr_rvalid_i   (m_ddr_rvalid_i),
      .m_ddr_rready_o   (m_ddr_rready_o),

      .irq_msip_o       (irq_msip_w),
      .irq_mtip_o       (irq_mtip_w),
      .irq_meip_o       (irq_meip_w),
      .irq_seip_o       (irq_seip_w),
      .mtime_o          (mtime_w),

      .uart_tx_valid_o  (uart_tx_valid_w),
      .uart_tx_data_o   (uart_tx_data_w),
      .uart_rx_valid_i  (uart_rx_valid_c),
      .uart_rx_ready_o  (uart_rx_ready_w),
      .uart_rx_data_i   (uart_rx_data_c),

      .tohost_hit_o     (tohost_hit_w),
      .tohost_val_o     (tohost_val_w),
      .fabric_idle_o    (fabric_idle_w),
      .ddr_rd_cnt_o     (ddr_rd_cnt_w),
      .ddr_wr_cnt_o     (ddr_wr_cnt_w),
      .axi_rd_err_cnt_o (axi_rd_err_cnt_w),
      .axi_wr_err_cnt_o (axi_wr_err_cnt_w)
  );

  // --------------------------------------------------------------------------
  // 4 KiB UART TX Capture BRAM (0x1000..0x1FFF) + 64B Pop/Push Host FIFOs
  // --------------------------------------------------------------------------
  (* ram_style = "block" *) logic [31:0] uart_cap_bram_q [0:1023];
  logic [15:0] uart_cap_wptr_q;
  logic [31:0] uart_cap_rdata_q;
  logic        uart_cap_rd_en_c;
  logic [9:0]  uart_cap_rd_addr_c;

  // 64-byte TX pop FIFO & 64-byte RX push FIFO
  logic [7:0]  tx_fifo_q [0:63];
  logic [5:0]  tx_rd_ptr_q, tx_wr_ptr_q;
  logic [6:0]  tx_cnt_q;
  logic [7:0]  rx_fifo_q [0:63];
  logic [5:0]  rx_rd_ptr_q, rx_wr_ptr_q;
  logic [6:0]  rx_cnt_q;

  assign uart_rx_valid_c = (rx_cnt_q != 7'd0);
  assign uart_rx_data_c  = rx_fifo_q[rx_rd_ptr_q];

  // Live 64-bit Performance, Tohost & Trap Monitors
  logic [63:0] dut_cycle_cnt_q;
  logic [63:0] dut_retire_cnt_q;
  logic [31:0] prev_commit_ctr_q;
  logic        tohost_seen_q;
  logic [63:0] tohost_latched_q;
  logic [31:0] tohost_cycle_lo_q;
  logic        trap_seen_q;
  logic [63:0] last_trap_cause_q, last_trap_epc_q;

  // --------------------------------------------------------------------------
  // AXI4-Lite Slave for SoC Control Regs (0x0040..0x00FC) & UART BRAM (0x1000..0x1FFF)
  // --------------------------------------------------------------------------
  logic        aw_seen_q, w_seen_q;
  logic [15:0] aw_addr_q;
  logic [31:0] w_data_q;
  logic [3:0]  w_strb_q;
  logic        bvalid_q;

  typedef enum logic [1:0] {
    SRD_IDLE = 2'd0,
    SRD_BRAM = 2'd1,
    SRD_RESP = 2'd2
  } srd_state_e;

  srd_state_e  srd_state_q;
  logic [31:0] rdata_q;

  assign s_axil_awready_o = !aw_seen_q && !bvalid_q;
  assign s_axil_wready_o  = !w_seen_q  && !bvalid_q;
  assign s_axil_bvalid_o  = bvalid_q;
  assign s_axil_bresp_o   = 2'b00;

  assign s_axil_arready_o = (srd_state_q == SRD_IDLE);
  assign s_axil_rvalid_o  = (srd_state_q == SRD_RESP);
  assign s_axil_rdata_o   = rdata_q;
  assign s_axil_rresp_o   = 2'b00;

  wire wr_fire_c = (aw_seen_q || (s_axil_awvalid_i && s_axil_awready_o)) &&
                   (w_seen_q  || (s_axil_wvalid_i  && s_axil_wready_o))  &&
                   !bvalid_q;
  wire [15:0] wr_addr_c = aw_seen_q ? aw_addr_q : s_axil_awaddr_i[15:0];
  wire [31:0] wr_data_c = w_seen_q  ? w_data_q  : s_axil_wdata_i;
  wire [3:0]  wr_strb_c = w_seen_q  ? w_strb_q  : s_axil_wstrb_i;

  wire host_tx_pop_c  = s_axil_arvalid_i && s_axil_arready_o &&
                        (s_axil_araddr_i[15:12] == 4'h0) && (s_axil_araddr_i[7:0] == 8'h68) &&
                        (tx_cnt_q != 7'd0);
  wire host_rx_push_c = wr_fire_c && (wr_addr_c[15:12] == 4'h0) &&
                        (wr_addr_c[7:0] == 8'h70) && wr_strb_c[0] && (rx_cnt_q < 7'd64);

  assign uart_cap_rd_en_c   = s_axil_arvalid_i && s_axil_arready_o &&
                              (s_axil_araddr_i[15:12] == 4'h1);
  assign uart_cap_rd_addr_c = s_axil_araddr_i[11:2];

  // Reset-free BRAM port (Write byte from UART TX, Read 32b word from Host)
  always_ff @(posedge clk_sys_i) begin : ff_uart_cap_bram
    if (uart_tx_valid_w) begin
      unique case (uart_cap_wptr_q[1:0])
        2'd0: uart_cap_bram_q[uart_cap_wptr_q[11:2]][7:0]   <= uart_tx_data_w;
        2'd1: uart_cap_bram_q[uart_cap_wptr_q[11:2]][15:8]  <= uart_tx_data_w;
        2'd2: uart_cap_bram_q[uart_cap_wptr_q[11:2]][23:16] <= uart_tx_data_w;
        2'd3: uart_cap_bram_q[uart_cap_wptr_q[11:2]][31:24] <= uart_tx_data_w;
      endcase
    end
    if (uart_cap_rd_en_c) begin
      uart_cap_rdata_q <= uart_cap_bram_q[uart_cap_rd_addr_c];
    end
  end

  wire [31:0] commit_delta_c = w4_commit_ctr - prev_commit_ctr_q;
  wire axi_bus_err_any_c     = (axi_rd_err_cnt_w != 8'd0) || (axi_wr_err_cnt_w != 8'd0);

  always_ff @(posedge clk_sys_i) begin : ff_soc_regs
    if (sys_rst_i) begin
      aw_seen_q         <= 1'b0;
      w_seen_q          <= 1'b0;
      aw_addr_q         <= 16'd0;
      w_data_q          <= 32'd0;
      w_strb_q          <= 4'd0;
      bvalid_q          <= 1'b0;
      srd_state_q       <= SRD_IDLE;
      rdata_q           <= 32'd0;

      dut_run_q         <= 1'b0;
      cache_en_q        <= 1'b1;
      fe_bpu_en_q       <= 1'b1;
      fe_fast_fetch_en_q<= 1'b1;
      ztso_force_en_q   <= 1'b0;
      pg16k_en_q        <= 1'b0;
      tohost_addr_q     <= 64'h0000_0000_8000_1000;
      uart_clr_pulse_q  <= 1'b0;
      perf_clr_pulse_q  <= 1'b0;

      uart_cap_wptr_q   <= 16'd0;
      tx_rd_ptr_q       <= 6'd0;
      tx_wr_ptr_q       <= 6'd0;
      tx_cnt_q          <= 7'd0;
      rx_rd_ptr_q       <= 6'd0;
      rx_wr_ptr_q       <= 6'd0;
      rx_cnt_q          <= 7'd0;

      dut_cycle_cnt_q   <= 64'd0;
      dut_retire_cnt_q  <= 64'd0;
      prev_commit_ctr_q <= 32'd0;
      tohost_seen_q     <= 1'b0;
      tohost_latched_q  <= 64'd0;
      tohost_cycle_lo_q <= 32'd0;
      trap_seen_q       <= 1'b0;
      last_trap_cause_q <= 64'd0;
      last_trap_epc_q   <= 64'd0;
    end else begin
      uart_clr_pulse_q <= 1'b0;
      perf_clr_pulse_q <= 1'b0;

      // Cycle & retire counters
      if (perf_clr_pulse_q) begin
        dut_cycle_cnt_q   <= 64'd0;
        dut_retire_cnt_q  <= 64'd0;
        prev_commit_ctr_q <= w4_commit_ctr;
        tohost_seen_q     <= 1'b0;
        tohost_latched_q  <= 64'd0;
        tohost_cycle_lo_q <= 32'd0;
        trap_seen_q       <= 1'b0;
        last_trap_cause_q <= 64'd0;
        last_trap_epc_q   <= 64'd0;
      end else begin
        if (core_active_c) begin
          dut_cycle_cnt_q   <= dut_cycle_cnt_q + 64'd1;
          dut_retire_cnt_q  <= dut_retire_cnt_q + {32'd0, commit_delta_c};
          prev_commit_ctr_q <= w4_commit_ctr;
        end else begin
          prev_commit_ctr_q <= 32'd0;
        end
        if (tohost_hit_w) begin
          if (!tohost_seen_q) begin
            tohost_cycle_lo_q <= dut_cycle_cnt_q[31:0];
          end
          tohost_seen_q    <= 1'b1;
          tohost_latched_q <= tohost_val_w;
        end
        if (core_active_c && w4_trap_valid) begin
          trap_seen_q       <= 1'b1;
          last_trap_cause_q <= w4_trap_cause;
          last_trap_epc_q   <= w4_trap_epc;
        end
      end

      // UART TX capture pointer + 64B TX pop FIFO
      if (uart_clr_pulse_q) begin
        uart_cap_wptr_q <= 16'd0;
        tx_rd_ptr_q     <= 6'd0;
        tx_wr_ptr_q     <= 6'd0;
        tx_cnt_q        <= 7'd0;
        rx_rd_ptr_q     <= 6'd0;
        rx_wr_ptr_q     <= 6'd0;
        rx_cnt_q        <= 7'd0;
      end else begin
        logic tx_push_v;
        logic rx_pop_v;
        tx_push_v = uart_tx_valid_w && ((tx_cnt_q < 7'd64) || host_tx_pop_c);
        rx_pop_v  = uart_rx_valid_c && uart_rx_ready_w;

        if (uart_tx_valid_w) begin
          uart_cap_wptr_q <= uart_cap_wptr_q + 16'd1;
        end
        if (tx_push_v) begin
          tx_fifo_q[tx_wr_ptr_q] <= uart_tx_data_w;
          tx_wr_ptr_q            <= tx_wr_ptr_q + 6'd1;
        end
        if (host_tx_pop_c) begin
          tx_rd_ptr_q <= tx_rd_ptr_q + 6'd1;
        end
        if (tx_push_v && !host_tx_pop_c) begin
          tx_cnt_q <= tx_cnt_q + 7'd1;
        end else if (!tx_push_v && host_tx_pop_c) begin
          tx_cnt_q <= tx_cnt_q - 7'd1;
        end

        if (host_rx_push_c) begin
          rx_fifo_q[rx_wr_ptr_q] <= wr_data_c[7:0];
          rx_wr_ptr_q            <= rx_wr_ptr_q + 6'd1;
        end
        if (rx_pop_v) begin
          rx_rd_ptr_q <= rx_rd_ptr_q + 6'd1;
        end
        if (host_rx_push_c && !rx_pop_v) begin
          rx_cnt_q <= rx_cnt_q + 7'd1;
        end else if (!host_rx_push_c && rx_pop_v) begin
          rx_cnt_q <= rx_cnt_q - 7'd1;
        end
      end

      // AXI4-Lite Write handling
      if (s_axil_awvalid_i && s_axil_awready_o && !wr_fire_c) begin
        aw_seen_q <= 1'b1;
        aw_addr_q <= s_axil_awaddr_i[15:0];
      end
      if (s_axil_wvalid_i && s_axil_wready_o && !wr_fire_c) begin
        w_seen_q <= 1'b1;
        w_data_q <= s_axil_wdata_i;
        w_strb_q <= s_axil_wstrb_i;
      end
      if (wr_fire_c) begin
        aw_seen_q <= 1'b0;
        w_seen_q  <= 1'b0;
        bvalid_q  <= 1'b1;
        if (wr_addr_c[15:8] == 8'h00) begin
          unique case (wr_addr_c[7:0])
            8'h40: begin
              if (wr_strb_c[0]) begin
                dut_run_q          <= wr_data_c[0];
                uart_clr_pulse_q   <= wr_data_c[1];
                perf_clr_pulse_q   <= wr_data_c[2];
                cache_en_q         <= wr_data_c[3];
                fe_bpu_en_q        <= wr_data_c[4];
                fe_fast_fetch_en_q <= wr_data_c[5];
                ztso_force_en_q    <= wr_data_c[6];
                pg16k_en_q         <= wr_data_c[7];
              end
            end
            8'h48: if (&wr_strb_c) tohost_addr_q[31:0]  <= wr_data_c;
            8'h4C: if (&wr_strb_c) tohost_addr_q[63:32] <= wr_data_c;
            default: ;
          endcase
        end
      end else if (bvalid_q && s_axil_bready_i) begin
        bvalid_q <= 1'b0;
      end

      // AXI4-Lite Read handling
      unique case (srd_state_q)
        SRD_IDLE: begin
          if (s_axil_arvalid_i) begin
            if (s_axil_araddr_i[15:12] == 4'h1) begin
              srd_state_q <= SRD_BRAM;
            end else begin
              srd_state_q <= SRD_RESP;
              unique case (s_axil_araddr_i[7:0])
                8'h40: rdata_q <= {24'd0, pg16k_en_q, ztso_force_en_q, fe_fast_fetch_en_q,
                                   fe_bpu_en_q, cache_en_q, 2'b00, dut_run_q};
                8'h44: rdata_q <= {axi_rd_err_cnt_w, axi_wr_err_cnt_w, 4'd0, fabric_idle_w,
                                   axi_bus_err_any_c, trap_seen_q, tohost_seen_q,
                                   w4_cfg_hash_match, w4_geom_sku_match, w4_ztso_en,
                                   w4_priv_mode, w4_inflight_busy, w4_wfi_halt, core_active_c};
                8'h48: rdata_q <= tohost_addr_q[31:0];
                8'h4C: rdata_q <= tohost_addr_q[63:32];
                8'h50: rdata_q <= w4_arch_pc[31:0];
                8'h54: rdata_q <= w4_arch_pc[63:32];
                8'h58: rdata_q <= dut_cycle_cnt_q[31:0];
                8'h5C: rdata_q <= dut_cycle_cnt_q[63:32];
                8'h60: rdata_q <= dut_retire_cnt_q[31:0];
                8'h64: rdata_q <= dut_retire_cnt_q[63:32];
                8'h68: rdata_q <= {15'd0, (tx_cnt_q != 7'd0), 1'b0, tx_cnt_q,
                                   (tx_cnt_q != 7'd0) ? tx_fifo_q[tx_rd_ptr_q] : 8'd0};
                8'h6C: rdata_q <= {uart_cap_wptr_q, 1'b0, rx_cnt_q, 1'b0, tx_cnt_q};
                8'h74: rdata_q <= {16'd0, uart_cap_wptr_q};
                8'h78: rdata_q <= tohost_latched_q[31:0];
                8'h7C: rdata_q <= tohost_latched_q[63:32];
                8'h80: rdata_q <= w4_cfg_hash[31:0];
                8'h84: rdata_q <= w4_cfg_hash[63:32];
                8'h88: rdata_q <= w4_product_id;
                8'h8C: rdata_q <= {w4_geom_rob_n[7:0], w4_geom_prf_n[7:0],
                                   w4_geom_decode_w[3:0], w4_geom_retire_w[3:0],
                                   2'b00, w4_product_node, w4_product_sku};
                8'h90: rdata_q <= last_trap_cause_q[31:0];
                8'h94: rdata_q <= last_trap_cause_q[63:32];
                8'h98: rdata_q <= last_trap_epc_q[31:0];
                8'h9C: rdata_q <= last_trap_epc_q[63:32];
                8'hA0: rdata_q <= w4_cycle_ctr;
                8'hA4: rdata_q <= w4_commit_ctr;
                8'hA8: rdata_q <= w4_vec_retire_ctr;
                8'hAC: rdata_q <= w4_ztso_replay_ctr;
                8'hB0: rdata_q <= mtime_w[31:0];
                8'hB4: rdata_q <= mtime_w[63:32];
                8'hB8: rdata_q <= {ddr_wr_cnt_w, ddr_rd_cnt_w};
                8'hBC: rdata_q <= tohost_cycle_lo_q;
                default: rdata_q <= 32'd0;
              endcase
            end
          end
        end
        SRD_BRAM: begin
          rdata_q     <= uart_cap_rdata_q;
          srd_state_q <= SRD_RESP;
        end
        SRD_RESP: begin
          if (s_axil_rready_i) begin
            srd_state_q <= SRD_IDLE;
          end
        end
        default: srd_state_q <= SRD_IDLE;
      endcase
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_subsys_c = (^s_axil_awaddr_i[31:16]) ^ (^s_axil_araddr_i[31:16]) ^
                         (^w4_geom_decode_w[7:4]) ^ (^w4_geom_retire_w[7:4]) ^
                         (^w4_geom_rob_n[15:8]) ^ (^w4_geom_prf_n[15:8]);
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : w4_vcu1525_core_subsys

`default_nettype wire
`endif // W4_VCU1525_SOC_SHELL_SV_
