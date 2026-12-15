// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_spi_flash.sv -- Dual-CS Mode-0 SPI/QSPI Controller for External XIP
// Flash (`CS0#`, 16 MiB) + Direct-Mapped R/W QSPI PSRAM (`CS1#`, 16 MiB) +
// Backward-Compatible SPI Flash MMIO (`0x1004_0000`).
//
// Interface 1 -- MMIO Register Port (`0x1004_0000`, 8-byte aligned, `CS0#`):
//   +0x00 SPI_TXRX   (RW): W[7:0] starts 8-bit full-duplex transfer (MSB first);
//                          R[7:0] = last RX byte, R[8] = busy
//   +0x08 SPI_CTRL   (RW): [0] = cs_assert (1 drives flash_cs_no LOW, 0 HIGH),
//                          [15:8] = half_period_div (min 1 -> SCK = clk/(2*div))
//   +0x10 SPI_STATUS (R) : [0] = busy, [1] = cs_asserted, [15:8] = half_period_div
//
// Interface 2 -- Dual-CS Hardware XIP Stream Port (backed by `tang_xip_cache_prefetch`):
//   * `xip_cs_sel_i == 1'b0` (`CS0#` Flash, Read-Only, `0x2000_0000..0x20FF_FFFF`):
//       - 64-bit read issues Mode-0 SPI Read Data (`0x03`, or Quad `0xEB` when
//         `ENABLE_QSPI=1`) returning 8 little-endian bytes per beat.
//       - Write attempt to `CS0#` returns immediate `xip_wb_err_o` (zero CS# glitch).
//   * `xip_cs_sel_i == 1'b1` (`CS1#` PSRAM, Read/Write, `0x3000_0000..0x30FF_FFFF`):
//       - 64-bit read issues Mode-0 SPI Read (`0x03` / Quad `0xEB`).
//       - 64-bit write issues Mode-0 SPI Burst Write (`0x02` / Quad `0x38`)
//         streaming contiguous 32B dirty writebacks under a single `CS1#` low
//         window, plus exact byte-granular sub-writes when `xip_wstrb_i != 8'hFF`.
//   * Strict CS# Mutual Exclusion: `flash_cs_no` (`CS0#`) and `psram_cs_no`
//     (`CS1#`) are NEVER asserted simultaneously, with >=4-cycle `tSHSL` gap
//     on every CS switch, direction switch, or non-sequential jump.
//
// Zero latches, zero $div/$mod, Verilator -Wall and GowinSynthesis clean.
// ============================================================================

`ifndef TANG_SPI_FLASH_SV_
`define TANG_SPI_FLASH_SV_

`default_nettype none

module tang_spi_flash #(
    parameter int unsigned DEFAULT_HALF_DIV  = 2,    // MMIO default: clk / 4
    parameter int unsigned XIP_HALF_DIV      = 1,    // XIP fast clock: clk / 2
    parameter bit          ENABLE_QSPI       = 1'b0, // 0 = 1-bit SPI Mode-0, 1 = 4-bit QSPI data phase
    parameter int unsigned QSPI_DUMMY_CYCLES = 6     // Fast Quad Read (0xEB) dummy clocks
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Port A: 64-bit Wishbone B4 MMIO Slave (`0x1004_0000`, CS0# Flash)
    input  logic        wb_cyc_i,
    input  logic        wb_stb_i,
    input  logic        wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  wb_adr_i,
    input  logic [63:0] wb_dat_i,
    input  logic [7:0]  wb_sel_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        wb_stall_o,
    output logic        wb_ack_o,
    output logic        wb_err_o,
    output logic [63:0] wb_dat_o,

    // Port B: 64-bit Dual-CS Hardware XIP Stream Slave (from `tang_xip_cache_prefetch`)
    input  logic        xip_wb_cyc_i,
    input  logic        xip_wb_stb_i,
    input  logic        xip_wb_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [23:0] xip_wb_adr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        xip_cs_sel_i = 1'b0, // 0 = Flash CS0#, 1 = PSRAM CS1#
    input  logic        xip_we_i     = 1'b0, // Alias OR'd with xip_wb_we_i
    input  logic [63:0] xip_wdata_i  = 64'd0,
    input  logic [7:0]  xip_wstrb_i  = 8'hFF,
    input  logic        xip_abort_i  = 1'b0,
    output logic        xip_wb_ack_o,
    output logic        xip_wb_err_o,
    output logic [63:0] xip_wb_dat_o,
    output logic        xip_busy_o,
    output logic        mmio_active_o,

    // SPI / QSPI Pins (Mode 0: CPOL=0, CPHA=0)
    output logic        flash_sck_o,
    output logic        flash_cs_no,   // CS0# (External XIP Flash)
    output logic        psram_cs_no,   // CS1# (External QSPI PSRAM)
    output logic        flash_mosi_o,
    input  logic        flash_miso_i,

    // Optional 4-Bit QSPI Data Pins (active when ENABLE_QSPI = 1)
    output logic [3:0]  qspi_io_o,
    output logic [3:0]  qspi_io_oe_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [3:0]  qspi_io_i    = 4'd0
    /* verilator lint_on UNUSEDSIGNAL */
);

  typedef enum logic [2:0] {
    XIP_IDLE    = 3'd0,
    XIP_CS_GAP  = 3'd1,
    XIP_SEND_H  = 3'd2,
    XIP_DUMMY   = 3'd3,
    XIP_READ_B  = 3'd4,
    XIP_WRITE_B = 3'd5
  } xip_st_e;

  // Shared Mode-0 SPI/QSPI shifter
  logic       mmio_cs_q;
  logic [7:0] half_div_q;
  logic       busy_q;
  logic       sck_q;
  logic [7:0] div_cnt_q;
  logic [2:0] bit_rem_q;
  logic       quad_mode_q;
  logic       quad_oe_q;
  logic [7:0] tx_shift_q;
  logic [7:0] rx_shift_q;
  logic [7:0] rx_data_q;
  logic       cur_is_xip_q;

  // Dual-CS Hardware XIP burst state
  xip_st_e     xip_st_q;
  logic        xip_cs_active_q;
  logic        xip_active_cs_sel_q;
  logic        xip_active_we_q;
  logic        xip_req_cs_sel_q;
  logic        xip_req_we_q;
  logic [23:0] xip_req_adr_q;
  logic [23:0] xip_next_adr_q;
  logic [63:0] xip_req_wdata_q;
  logic [7:0]  xip_req_wstrb_q;
  logic        xip_sub_wr_q;
  logic [2:0]  xip_gap_cnt_q;
  logic [3:0]  xip_dummy_cnt_q;
  logic [2:0]  xip_byte_idx_q;
  logic [63:0] xip_dat_q;
  logic        xip_ack_q;
  logic        xip_err_q;

  // MMIO Wishbone responses
  logic        wb_ack_q;
  logic [63:0] wb_dat_q;

  wire        wb_req_c     = wb_cyc_i && wb_stb_i;
  wire [2:0]  reg_sel_c    = wb_adr_i[5:3];
  wire        xip_req_c    = xip_wb_cyc_i && xip_wb_stb_i;
  wire        eff_xip_we_c = xip_wb_we_i || xip_we_i;
  wire [7:0]  eff_div_c    = cur_is_xip_q ? 8'(XIP_HALF_DIV) : half_div_q;
  wire [7:0]  div_load_c   = (eff_div_c == 8'd0) ? 8'd0 : (eff_div_c - 8'd1);
  wire [7:0]  xip_div_c    = (XIP_HALF_DIV <= 1) ? 8'd0 : 8'(XIP_HALF_DIV - 1);

  // Find lowest enabled byte index in an 8-bit write strobe (for partial writes)
  function automatic logic [2:0] first_strb_idx(input logic [7:0] strb, input logic [2:0] start_idx);
    logic [2:0] res_v;
    logic       found_v;
    res_v   = 3'd7;
    found_v = 1'b0;
    for (int i = 0; i < 8; i = i + 1) begin
      if (!found_v && (3'(i) >= start_idx) && strb[i]) begin
        res_v   = 3'(i);
        found_v = 1'b1;
      end
    end
    return res_v;
  endfunction

  function automatic logic has_more_strb(input logic [7:0] strb, input logic [2:0] cur_idx);
    logic more_v;
    more_v = 1'b0;
    for (int i = 0; i < 8; i = i + 1) begin
      if ((3'(i) > cur_idx) && strb[i]) more_v = 1'b1;
    end
    return more_v;
  endfunction

  assign xip_busy_o    = (xip_st_q != XIP_IDLE) || (busy_q && cur_is_xip_q);
  assign mmio_active_o = mmio_cs_q || (busy_q && !cur_is_xip_q);

  assign wb_stall_o    = xip_busy_o;
  assign wb_ack_o      = wb_ack_q;
  assign wb_err_o      = 1'b0;
  assign wb_dat_o      = wb_dat_q;

  assign xip_wb_ack_o  = xip_ack_q;
  assign xip_wb_err_o  = xip_err_q;
  assign xip_wb_dat_o  = xip_dat_q;

  assign flash_sck_o   = sck_q;
  assign flash_cs_no   = !((xip_cs_active_q && !xip_active_cs_sel_q) || mmio_cs_q);
  assign psram_cs_no   = !(xip_cs_active_q && xip_active_cs_sel_q);
  assign flash_mosi_o  = tx_shift_q[7];

  // QSPI 4-bit pin drivers (fallback to SPI MOSI on IO[0] when quad_mode_q == 0)
  assign qspi_io_o     = quad_mode_q ? tx_shift_q[7:4] : {3'b111, tx_shift_q[7]};
  assign qspi_io_oe_o  = quad_mode_q ? (quad_oe_q ? 4'b1111 : 4'b0000) : 4'b0001;

  always_ff @(posedge clk_i) begin : ff_spi_flash
    if (rst_i) begin
      mmio_cs_q           <= 1'b0;
      half_div_q          <= 8'(DEFAULT_HALF_DIV);
      busy_q              <= 1'b0;
      sck_q               <= 1'b0;
      div_cnt_q           <= 8'd0;
      bit_rem_q           <= 3'd0;
      quad_mode_q         <= 1'b0;
      quad_oe_q           <= 1'b0;
      tx_shift_q          <= 8'hFF;
      rx_shift_q          <= 8'd0;
      rx_data_q           <= 8'd0;
      cur_is_xip_q        <= 1'b0;

      xip_st_q            <= XIP_IDLE;
      xip_cs_active_q     <= 1'b0;
      xip_active_cs_sel_q <= 1'b0;
      xip_active_we_q     <= 1'b0;
      xip_req_cs_sel_q    <= 1'b0;
      xip_req_we_q        <= 1'b0;
      xip_req_adr_q       <= 24'd0;
      xip_next_adr_q      <= 24'd0;
      xip_req_wdata_q     <= 64'd0;
      xip_req_wstrb_q     <= 8'hFF;
      xip_sub_wr_q        <= 1'b0;
      xip_gap_cnt_q       <= 3'd0;
      xip_dummy_cnt_q     <= 4'd0;
      xip_byte_idx_q      <= 3'd0;
      xip_dat_q           <= 64'd0;
      xip_ack_q           <= 1'b0;
      xip_err_q           <= 1'b0;

      wb_ack_q            <= 1'b0;
      wb_dat_q            <= 64'd0;
    end else begin
      wb_ack_q  <= wb_req_c && !xip_busy_o;
      xip_ack_q <= 1'b0;
      xip_err_q <= 1'b0;

      // ---------------------------------------------------------------------
      // 1. Shared Mode-0 SPI / QSPI Byte Shift Engine
      // ---------------------------------------------------------------------
      if (busy_q) begin
        if (div_cnt_q != 8'd0) begin
          div_cnt_q <= div_cnt_q - 8'd1;
        end else begin
          div_cnt_q <= div_load_c;
          if (!sck_q) begin
            // Rising edge: sample MISO (1-bit) or QSPI IO[3:0] (4-bit)
            sck_q <= 1'b1;
            if (quad_mode_q) begin
              rx_shift_q <= {rx_shift_q[3:0], qspi_io_i};
            end else begin
              rx_shift_q <= {rx_shift_q[6:0], flash_miso_i};
            end
          end else begin
            // Falling edge: shift MOSI/QSPI or finish byte
            sck_q <= 1'b0;
            if (bit_rem_q == 3'd0) begin
              busy_q    <= 1'b0;
              rx_data_q <= rx_shift_q;
            end else begin
              bit_rem_q <= bit_rem_q - 3'd1;
              if (quad_mode_q) begin
                tx_shift_q <= {tx_shift_q[3:0], 4'hF};
              end else begin
                tx_shift_q <= {tx_shift_q[6:0], 1'b1};
              end
            end
          end
        end
      end

      // ---------------------------------------------------------------------
      // 2. Port B: Dual-CS Hardware XIP Read/Write Burst FSM
      // ---------------------------------------------------------------------
      unique case (xip_st_q)
        XIP_IDLE: begin
          if (xip_abort_i || (xip_cs_active_q && xip_active_we_q && !xip_wb_cyc_i)) begin
            xip_cs_active_q <= 1'b0;
            quad_mode_q     <= 1'b0;
            quad_oe_q       <= 1'b0;
          end else if (xip_req_c && !xip_ack_q && !xip_err_q && !wb_req_c) begin
            if (eff_xip_we_c && !xip_cs_sel_i) begin
              // CS0# Flash is strictly Read-Only!
              xip_cs_active_q <= 1'b0;
              xip_err_q       <= 1'b1;
            end else if (eff_xip_we_c && (xip_wstrb_i == 8'h00)) begin
              // Zero-strobe write completes as NOP without toggling CS1#
              xip_ack_q <= 1'b1;
            end else begin
              logic [23:0] aligned_adr_v;
              logic        full_word_wr_v;
              logic        seq_cont_v;
              aligned_adr_v  = {xip_wb_adr_i[23:3], 3'b000};
              full_word_wr_v = (xip_wstrb_i == 8'hFF);
              seq_cont_v     = xip_cs_active_q &&
                               (xip_cs_sel_i == xip_active_cs_sel_q) &&
                               (eff_xip_we_c == xip_active_we_q) &&
                               (aligned_adr_v == xip_next_adr_q) &&
                               (!eff_xip_we_c || full_word_wr_v);

              xip_req_cs_sel_q <= xip_cs_sel_i;
              xip_req_we_q     <= eff_xip_we_c;
              xip_req_wdata_q  <= xip_wdata_i;
              xip_req_wstrb_q  <= xip_wstrb_i;
              mmio_cs_q        <= 1'b0;

              if (seq_cont_v) begin
                // Continuous sequential burst on SAME CS# & direction! Zero header overhead!
                xip_req_adr_q  <= aligned_adr_v;
                xip_sub_wr_q   <= 1'b0;
                xip_byte_idx_q <= 3'd0;
                cur_is_xip_q   <= 1'b1;
                quad_mode_q    <= ENABLE_QSPI;
                quad_oe_q      <= eff_xip_we_c;
                tx_shift_q     <= eff_xip_we_c ? xip_wdata_i[7:0] : 8'hFF;
                rx_shift_q     <= 8'd0;
                bit_rem_q      <= ENABLE_QSPI ? 3'd1 : 3'd7;
                sck_q          <= 1'b0;
                div_cnt_q      <= xip_div_c;
                busy_q         <= 1'b1;
                xip_st_q       <= eff_xip_we_c ? XIP_WRITE_B : XIP_READ_B;
              end else begin
                // CS switch, direction switch, non-sequential jump, or partial strobe:
                // Deassert CS# for >=4 cycles (`tSHSL`) before starting new command header!
                logic [2:0] first_b_v;
                first_b_v = first_strb_idx(xip_wstrb_i, 3'd0);
                xip_cs_active_q <= 1'b0;
                quad_mode_q     <= 1'b0;
                quad_oe_q       <= 1'b0;
                if (eff_xip_we_c && !full_word_wr_v) begin
                  xip_sub_wr_q   <= 1'b1;
                  xip_byte_idx_q <= first_b_v;
                  xip_req_adr_q  <= {xip_wb_adr_i[23:3], first_b_v};
                end else begin
                  xip_sub_wr_q   <= 1'b0;
                  xip_byte_idx_q <= 3'd0;
                  xip_req_adr_q  <= aligned_adr_v;
                end
                xip_gap_cnt_q <= 3'd4;
                xip_st_q      <= XIP_CS_GAP;
              end
            end
          end
        end

        XIP_CS_GAP: begin
          if (xip_abort_i && !xip_req_we_q && !busy_q) begin
            xip_cs_active_q <= 1'b0;
            quad_mode_q     <= 1'b0;
            quad_oe_q       <= 1'b0;
            xip_st_q        <= XIP_IDLE;
          end else if (!busy_q) begin
            if (xip_gap_cnt_q != 3'd0) begin
              xip_gap_cnt_q <= xip_gap_cnt_q - 3'd1;
            end else begin
              // Assert target CS# (CS0# Flash or CS1# PSRAM) and send 8-bit opcode (1-bit SPI)
              xip_cs_active_q     <= 1'b1;
              xip_active_cs_sel_q <= xip_req_cs_sel_q;
              xip_active_we_q     <= xip_req_we_q;
              cur_is_xip_q        <= 1'b1;
              quad_mode_q         <= 1'b0;
              quad_oe_q           <= 1'b0;
              if (xip_req_we_q) begin
                tx_shift_q <= ENABLE_QSPI ? 8'h38 : 8'h02; // Quad Write / Standard Write
              end else begin
                tx_shift_q <= ENABLE_QSPI ? 8'hEB : 8'h03; // Fast Quad Read / Standard Read
              end
              rx_shift_q    <= 8'd0;
              bit_rem_q     <= 3'd7;
              sck_q         <= 1'b0;
              div_cnt_q     <= xip_div_c;
              busy_q        <= 1'b1;
              xip_dummy_cnt_q <= 4'd0; // reused as header byte counter in XIP_SEND_H (0..2)
              xip_st_q      <= XIP_SEND_H;
            end
          end
        end

        XIP_SEND_H: begin
          if (!busy_q) begin
            if (xip_abort_i && !xip_req_we_q) begin
              xip_cs_active_q <= 1'b0;
              quad_mode_q     <= 1'b0;
              quad_oe_q       <= 1'b0;
              xip_st_q        <= XIP_IDLE;
            end else if (xip_dummy_cnt_q < 4'd3) begin
              xip_dummy_cnt_q <= xip_dummy_cnt_q + 4'd1;
              cur_is_xip_q    <= 1'b1;
              quad_mode_q     <= ENABLE_QSPI;
              quad_oe_q       <= ENABLE_QSPI;
              unique case (xip_dummy_cnt_q[1:0])
                2'd0:    tx_shift_q <= xip_req_adr_q[23:16];
                2'd1:    tx_shift_q <= xip_req_adr_q[15:8];
                default: tx_shift_q <= xip_req_adr_q[7:0];
              endcase
              rx_shift_q <= 8'd0;
              bit_rem_q  <= ENABLE_QSPI ? 3'd1 : 3'd7;
              sck_q      <= 1'b0;
              div_cnt_q  <= xip_div_c;
              busy_q     <= 1'b1;
            end else if (!xip_req_we_q && ENABLE_QSPI && (QSPI_DUMMY_CYCLES > 0)) begin
              // Insert QSPI Fast Read dummy clocks before sampling data
              xip_dummy_cnt_q <= 4'(QSPI_DUMMY_CYCLES - 1);
              cur_is_xip_q    <= 1'b1;
              quad_mode_q     <= 1'b1;
              quad_oe_q       <= 1'b0;
              tx_shift_q      <= 8'hFF;
              rx_shift_q      <= 8'd0;
              bit_rem_q       <= 3'd0;
              sck_q           <= 1'b0;
              div_cnt_q       <= xip_div_c;
              busy_q          <= 1'b1;
              xip_st_q        <= XIP_DUMMY;
            end else if (xip_req_we_q) begin
              // Send first data byte of PSRAM write!
              cur_is_xip_q <= 1'b1;
              quad_mode_q  <= ENABLE_QSPI;
              quad_oe_q    <= ENABLE_QSPI;
              tx_shift_q   <= xip_req_wdata_q[xip_byte_idx_q * 8 +: 8];
              rx_shift_q   <= 8'd0;
              bit_rem_q    <= ENABLE_QSPI ? 3'd1 : 3'd7;
              sck_q        <= 1'b0;
              div_cnt_q    <= xip_div_c;
              busy_q       <= 1'b1;
              xip_st_q     <= XIP_WRITE_B;
            end else begin
              // 4-byte {0x03, addr24} header sent -> clock first read data byte!
              xip_byte_idx_q <= 3'd0;
              cur_is_xip_q   <= 1'b1;
              quad_mode_q    <= ENABLE_QSPI;
              quad_oe_q      <= 1'b0;
              tx_shift_q     <= 8'hFF;
              rx_shift_q     <= 8'd0;
              bit_rem_q      <= ENABLE_QSPI ? 3'd1 : 3'd7;
              sck_q          <= 1'b0;
              div_cnt_q      <= xip_div_c;
              busy_q         <= 1'b1;
              xip_st_q       <= XIP_READ_B;
            end
          end
        end

        XIP_DUMMY: begin
          if (!busy_q) begin
            if (xip_abort_i) begin
              xip_cs_active_q <= 1'b0;
              quad_mode_q     <= 1'b0;
              quad_oe_q       <= 1'b0;
              xip_st_q        <= XIP_IDLE;
            end else if (xip_dummy_cnt_q != 4'd0) begin
              xip_dummy_cnt_q <= xip_dummy_cnt_q - 4'd1;
              cur_is_xip_q    <= 1'b1;
              quad_mode_q     <= 1'b1;
              quad_oe_q       <= 1'b0;
              bit_rem_q       <= 3'd0;
              sck_q           <= 1'b0;
              div_cnt_q       <= xip_div_c;
              busy_q          <= 1'b1;
            end else begin
              xip_byte_idx_q <= 3'd0;
              cur_is_xip_q   <= 1'b1;
              quad_mode_q    <= 1'b1;
              quad_oe_q      <= 1'b0;
              tx_shift_q     <= 8'hFF;
              rx_shift_q     <= 8'd0;
              bit_rem_q      <= 3'd1;
              sck_q          <= 1'b0;
              div_cnt_q      <= xip_div_c;
              busy_q         <= 1'b1;
              xip_st_q       <= XIP_READ_B;
            end
          end
        end

        XIP_READ_B: begin
          if (!busy_q) begin
            if (xip_abort_i) begin
              xip_cs_active_q <= 1'b0;
              quad_mode_q     <= 1'b0;
              quad_oe_q       <= 1'b0;
              xip_st_q        <= XIP_IDLE;
            end else begin
              xip_dat_q[xip_byte_idx_q * 8 +: 8] <= rx_data_q;
              if (xip_byte_idx_q == 3'd7) begin
                xip_next_adr_q <= xip_req_adr_q + 24'd8;
                xip_ack_q      <= 1'b1;
                xip_st_q       <= XIP_IDLE;
              end else begin
                xip_byte_idx_q <= xip_byte_idx_q + 3'd1;
                cur_is_xip_q   <= 1'b1;
                quad_mode_q    <= ENABLE_QSPI;
                quad_oe_q      <= 1'b0;
                tx_shift_q     <= 8'hFF;
                rx_shift_q     <= 8'd0;
                bit_rem_q      <= ENABLE_QSPI ? 3'd1 : 3'd7;
                sck_q          <= 1'b0;
                div_cnt_q      <= xip_div_c;
                busy_q         <= 1'b1;
              end
            end
          end
        end

        XIP_WRITE_B: begin
          if (!busy_q) begin
            if (xip_sub_wr_q) begin
              // Partial byte-strobe write: release CS1# after each byte, loop if more strobes
              if (has_more_strb(xip_req_wstrb_q, xip_byte_idx_q)) begin
                logic [2:0] next_b_v;
                next_b_v        = first_strb_idx(xip_req_wstrb_q, xip_byte_idx_q + 3'd1);
                xip_cs_active_q <= 1'b0;
                quad_mode_q     <= 1'b0;
                quad_oe_q       <= 1'b0;
                xip_byte_idx_q  <= next_b_v;
                xip_req_adr_q   <= {xip_req_adr_q[23:3], next_b_v};
                xip_gap_cnt_q   <= 3'd4;
                xip_st_q        <= XIP_CS_GAP;
              end else begin
                xip_cs_active_q <= 1'b0;
                quad_mode_q     <= 1'b0;
                quad_oe_q       <= 1'b0;
                xip_sub_wr_q    <= 1'b0;
                xip_ack_q       <= 1'b1;
                xip_st_q        <= XIP_IDLE;
              end
            end else if (xip_byte_idx_q == 3'd7) begin
              // Full 64-bit word written! Keep CS1# asserted if burst continues on next beat!
              xip_next_adr_q <= xip_req_adr_q + 24'd8;
              xip_ack_q      <= 1'b1;
              xip_st_q       <= XIP_IDLE;
            end else begin
              logic [2:0] nb_v;
              nb_v           = xip_byte_idx_q + 3'd1;
              xip_byte_idx_q <= nb_v;
              cur_is_xip_q   <= 1'b1;
              quad_mode_q    <= ENABLE_QSPI;
              quad_oe_q      <= ENABLE_QSPI;
              tx_shift_q     <= xip_req_wdata_q[nb_v * 8 +: 8];
              rx_shift_q     <= 8'd0;
              bit_rem_q      <= ENABLE_QSPI ? 3'd1 : 3'd7;
              sck_q          <= 1'b0;
              div_cnt_q      <= xip_div_c;
              busy_q         <= 1'b1;
            end
          end
        end

        default: xip_st_q <= XIP_IDLE;
      endcase

      // ---------------------------------------------------------------------
      // 3. Port A: Wishbone MMIO (`0x1004_0000`, CS0#) -- auto-releases XIP CS#
      // ---------------------------------------------------------------------
      if (wb_req_c && !xip_busy_o) begin
        xip_cs_active_q <= 1'b0;
        quad_mode_q     <= 1'b0;
        quad_oe_q       <= 1'b0;
        if (wb_we_i) begin
          wb_dat_q <= 64'd0;
          unique case (reg_sel_c)
            3'd0: begin
              if (!busy_q) begin
                cur_is_xip_q <= 1'b0;
                quad_mode_q  <= 1'b0;
                quad_oe_q    <= 1'b0;
                tx_shift_q   <= wb_dat_i[7:0];
                rx_shift_q   <= 8'd0;
                bit_rem_q    <= 3'd7;
                sck_q        <= 1'b0;
                div_cnt_q    <= (half_div_q == 8'd0) ? 8'd0 : (half_div_q - 8'd1);
                busy_q       <= 1'b1;
              end
            end
            3'd1: begin
              if (wb_sel_i[0]) mmio_cs_q  <= wb_dat_i[0];
              if (wb_sel_i[1]) half_div_q <= (wb_dat_i[15:8] == 8'd0) ? 8'd1 : wb_dat_i[15:8];
            end
            default: ;
          endcase
        end else begin
          unique case (reg_sel_c)
            3'd0: wb_dat_q <= {55'd0, busy_q, rx_data_q};
            3'd1: wb_dat_q <= {48'd0, half_div_q, 7'd0, mmio_cs_q};
            3'd2: wb_dat_q <= {48'd0, half_div_q, 6'd0, mmio_cs_q, busy_q};
            default: wb_dat_q <= 64'd0;
          endcase
        end
      end
    end
  end

endmodule : tang_spi_flash

`default_nettype wire
`endif // TANG_SPI_FLASH_SV_
