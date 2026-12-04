// ============================================================================
// mosaic_aclint.sv -- Parameterized Multi-Hart RISC-V ACLINT (1..16 Harts)
//
// Implements the standard ACLINT v1.0 register layout:
//   +0x0000 .. +0x3FFF : MSWI   msip[h]     (32-bit RW per hart, bit 0)
//   +0x4000 .. +0xBFF7 : MTIMER mtimecmp[h] (64-bit RW per hart, reset all-1s)
//   +0xBFF8 .. +0xBFFF : MTIMER mtime       (64-bit shared counter, optional
//                                            Gray-code async RTC CDC)
//   +0xC000 .. +0xFFFF : SSWI   setssip[h]  (32-bit WO per hart, bit 0 pulse)
//
// Features:
//   - Parameterized NUM_HARTS (1..16) for 1/2/4/6/8-core SMP/SMT platforms.
//   - Optional ASYNC_RTC=1 Gray-code 2-stage FF CDC from rtc_clk_i -> clk_i
//     combined with a sys-domain offset so software writes to mtime are exact.
//   - Supports both 32-bit and 64-bit byte-strobed MMIO accesses.
//   - Zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef MOSAIC_ACLINT_SV_
`define MOSAIC_ACLINT_SV_

`default_nettype none

module mosaic_aclint #(
    parameter int unsigned NUM_HARTS = 8,
    parameter bit          ASYNC_RTC = 1'b0
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,

    // Real-time clock input (sync tick when ASYNC_RTC=0; async clock when ASYNC_RTC=1)
    input  logic                 rtc_tick_i,
    input  logic                 rtc_clk_i,
    input  logic                 rtc_rst_n_i,

    // 64-bit byte-strobed MMIO slave port (16-bit offset covers 64 KiB ACLINT)
    input  logic                 mmio_req_valid_i,
    output logic                 mmio_req_ready_o,
    input  logic                 mmio_req_we_i,
    input  logic [15:0]          mmio_req_addr_i,
    input  logic [7:0]           mmio_req_wstrb_i,
    input  logic [63:0]          mmio_req_wdata_i,

    output logic                 mmio_rsp_valid_o,
    input  logic                 mmio_rsp_ready_i,
    output logic [63:0]          mmio_rsp_rdata_o,
    output logic                 mmio_rsp_err_o,

    // Per-hart SSIP clear handshake (from core sip.SSIP write-0, optional)
    input  logic [NUM_HARTS-1:0] ssip_clr_i,

    // Per-hart interrupt outputs and global 64-bit mtime broadcast
    output logic [NUM_HARTS-1:0] irq_msip_o,
    output logic [NUM_HARTS-1:0] irq_mtip_o,
    output logic [NUM_HARTS-1:0] irq_ssip_set_o,
    output logic [NUM_HARTS-1:0] irq_ssip_o,
    output logic [63:0]          mtime_o
);

  // ------------------------------------------------------- Helper Functions
  function automatic logic [63:0] bin2gray64(input logic [63:0] b);
    begin
      bin2gray64 = b ^ (b >> 1);
    end
  endfunction

  function automatic logic [63:0] gray2bin64(input logic [63:0] g);
    logic [63:0] b;
    begin
      b[63] = g[63];
      for (int i = 62; i >= 0; i = i - 1) begin
        b[i] = b[i + 1] ^ g[i];
      end
      gray2bin64 = b;
    end
  endfunction

  function automatic logic [63:0] apply_wstrb64(
      input logic [63:0] cur,
      input logic [63:0] wdata,
      input logic [7:0]  wstrb
  );
    logic [63:0] nxt;
    begin
      nxt = cur;
      for (int b = 0; b < 8; b = b + 1) begin
        if (wstrb[b]) begin
          nxt[b*8 +: 8] = wdata[b*8 +: 8];
        end
      end
      apply_wstrb64 = nxt;
    end
  endfunction

  // ------------------------------------------------ Shared 64-bit MTIMER
  logic [63:0] mtime_q;
  logic        mtime_wr_c;
  logic [63:0] mtime_wr_val_c;

  if (ASYNC_RTC) begin : g_async_rtc
    logic [63:0] rtc_cnt_q;
    logic [63:0] rtc_gray_q;
    logic [63:0] rtc_gray_sync1_q;
    logic [63:0] rtc_gray_sync2_q;
    logic [63:0] mtime_raw_c;
    logic [63:0] mtime_offset_q;

    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_tick;
    assign unused_tick = rtc_tick_i;
    /* verilator lint_on UNUSEDSIGNAL */

    always_ff @(posedge rtc_clk_i or negedge rtc_rst_n_i) begin : ff_rtc_cnt
      if (!rtc_rst_n_i) begin
        rtc_cnt_q  <= 64'd0;
        rtc_gray_q <= 64'd0;
      end else begin
        rtc_cnt_q  <= rtc_cnt_q + 64'd1;
        rtc_gray_q <= bin2gray64(rtc_cnt_q + 64'd1);
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rtc_sync
      if (!rst_ni) begin
        rtc_gray_sync1_q <= 64'd0;
        rtc_gray_sync2_q <= 64'd0;
      end else begin
        rtc_gray_sync1_q <= rtc_gray_q;
        rtc_gray_sync2_q <= rtc_gray_sync1_q;
      end
    end

    assign mtime_raw_c = gray2bin64(rtc_gray_sync2_q);

    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_mtime_off
      if (!rst_ni) begin
        mtime_offset_q <= 64'd0;
      end else if (mtime_wr_c) begin
        mtime_offset_q <= mtime_wr_val_c - mtime_raw_c;
      end
    end

    assign mtime_q = mtime_raw_c + mtime_offset_q;
  end else begin : g_sync_rtc
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_async_rtc;
    assign unused_async_rtc = rtc_clk_i ^ rtc_rst_n_i;
    /* verilator lint_on UNUSEDSIGNAL */

    logic [63:0] mtime_sync_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_mtime_sync
      if (!rst_ni) begin
        mtime_sync_q <= 64'd0;
      end else if (mtime_wr_c) begin
        mtime_sync_q <= mtime_wr_val_c;
      end else if (rtc_tick_i) begin
        mtime_sync_q <= mtime_sync_q + 64'd1;
      end
    end

    assign mtime_q = mtime_sync_q;
  end

  // ------------------------------------------------ Architectural Registers
  logic [NUM_HARTS-1:0] msip_q;
  logic [NUM_HARTS-1:0] ssip_q;
  logic [NUM_HARTS-1:0] ssip_set_q;
  logic [63:0]          mtimecmp_q [0:NUM_HARTS-1];

  // Single-entry MMIO response register (zero combinational ready loop)
  logic        rsp_valid_q;
  logic [63:0] rsp_rdata_q;
  logic        rsp_err_q;

  assign mmio_req_ready_o = !rsp_valid_q || mmio_rsp_ready_i;
  assign mmio_rsp_valid_o = rsp_valid_q;
  assign mmio_rsp_rdata_o = rsp_rdata_q;
  assign mmio_rsp_err_o   = rsp_err_q;

  logic req_fire_c;
  assign req_fire_c = mmio_req_valid_i && mmio_req_ready_o;

  // Region decode (ACLINT v1.0 map)
  logic is_mswi_c;
  logic is_mtimecmp_c;
  logic is_mtime_c;
  logic is_sswi_c;

  assign is_mswi_c     = (mmio_req_addr_i < 16'h4000);
  assign is_mtimecmp_c = (mmio_req_addr_i >= 16'h4000) && (mmio_req_addr_i < 16'hBFF8);
  assign is_mtime_c    = (mmio_req_addr_i >= 16'hBFF8) && (mmio_req_addr_i < 16'hC000);
  assign is_sswi_c     = (mmio_req_addr_i >= 16'hC000);

  // Word/doubleword indices
  logic [11:0] mswi_idx_lo_c;
  logic [11:0] mswi_idx_hi_c;
  logic [11:0] sswi_idx_lo_c;
  logic [11:0] sswi_idx_hi_c;
  logic [11:0] cmp_idx_c;

  // Support both 32-bit aligned (addr[2]=0 or 1, data in matching lane or low lane)
  // and 64-bit paired accesses for MSWI / SSWI.
  assign cmp_idx_c     = mmio_req_addr_i[14:3] - 12'h800;
  assign mswi_idx_lo_c = mmio_req_addr_i[13:2];
  assign mswi_idx_hi_c = mmio_req_addr_i[13:2] + 12'd1;
  assign sswi_idx_lo_c = mmio_req_addr_i[13:2];
  assign sswi_idx_hi_c = mmio_req_addr_i[13:2] + 12'd1;

  // Combinational write decode for mtime
  always_comb begin : comb_mtime_wr
    mtime_wr_c     = 1'b0;
    mtime_wr_val_c = mtime_q;
    if (req_fire_c && mmio_req_we_i && is_mtime_c) begin
      mtime_wr_c     = 1'b1;
      mtime_wr_val_c = apply_wstrb64(mtime_q, mmio_req_wdata_i, mmio_req_wstrb_i);
    end
  end

  // Combinational read data & error decode
  logic [63:0] rdata_c;
  logic        err_c;
  logic [31:0] mswi_lo_word_c;
  logic [31:0] mswi_hi_word_c;

  always_comb begin : comb_read_decode
    rdata_c        = 64'd0;
    err_c          = 1'b0;
    mswi_lo_word_c = 32'd0;
    mswi_hi_word_c = 32'd0;

    if (is_mswi_c) begin
      if (mmio_req_addr_i[1:0] != 2'b00) begin
        err_c = 1'b1;
      end else begin
        for (int h = 0; h < NUM_HARTS; h = h + 1) begin
          if (mswi_idx_lo_c == 12'(h)) begin
            mswi_lo_word_c = {31'd0, msip_q[h]};
          end
          if (!mmio_req_addr_i[2] && (mswi_idx_hi_c == 12'(h))) begin
            mswi_hi_word_c = {31'd0, msip_q[h]};
          end
        end
        if (mmio_req_addr_i[2]) begin
          // 32-bit access at +4 offset: replicate to both lanes for 32/64b masters
          rdata_c = {mswi_lo_word_c, mswi_lo_word_c};
        end else begin
          rdata_c = {mswi_hi_word_c, mswi_lo_word_c};
        end
      end
    end else if (is_mtimecmp_c) begin
      if (mmio_req_addr_i[2:0] != 3'b000) begin
        err_c = 1'b1;
      end else begin
        for (int h = 0; h < NUM_HARTS; h = h + 1) begin
          if (cmp_idx_c == 12'(h)) begin
            rdata_c = mtimecmp_q[h];
          end
        end
      end
    end else if (is_mtime_c) begin
      if (mmio_req_addr_i[2:0] != 3'b000) begin
        err_c = 1'b1;
      end else begin
        rdata_c = mtime_q;
      end
    end else if (is_sswi_c) begin
      if (mmio_req_addr_i[1:0] != 2'b00) begin
        err_c = 1'b1;
      end else begin
        // ACLINT SSWI setssip registers always read as 0
        rdata_c = 64'd0;
      end
    end else begin
      err_c = 1'b1;
    end
  end

  // Sequential state updates
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_aclint_state
    if (!rst_ni) begin
      msip_q      <= '0;
      ssip_q      <= '0;
      ssip_set_q  <= '0;
      rsp_valid_q <= 1'b0;
      rsp_rdata_q <= 64'd0;
      rsp_err_q   <= 1'b0;
      for (int h = 0; h < NUM_HARTS; h = h + 1) begin
        mtimecmp_q[h] <= 64'hFFFF_FFFF_FFFF_FFFF;
      end
    end else begin
      // Default: clear 1-cycle SSWI set pulses; honor core SSIP clear inputs
      ssip_set_q <= '0;
      for (int h = 0; h < NUM_HARTS; h = h + 1) begin
        if (ssip_clr_i[h]) begin
          ssip_q[h] <= 1'b0;
        end
      end

      // Response channel progression
      if (rsp_valid_q && mmio_rsp_ready_i && !req_fire_c) begin
        rsp_valid_q <= 1'b0;
      end

      if (req_fire_c) begin
        rsp_valid_q <= 1'b1;
        rsp_rdata_q <= mmio_req_we_i ? 64'd0 : rdata_c;
        rsp_err_q   <= err_c;

        if (mmio_req_we_i && !err_c) begin
          if (is_mswi_c) begin
            if (mmio_req_addr_i[2]) begin
              // Unpaired +4 word write: accept lane [63:32] if wstrb[4], else lane [31:0] if wstrb[0]
              for (int h = 0; h < NUM_HARTS; h = h + 1) begin
                if (mswi_idx_lo_c == 12'(h)) begin
                  if (mmio_req_wstrb_i[4]) begin
                    msip_q[h] <= mmio_req_wdata_i[32];
                  end else if (mmio_req_wstrb_i[0]) begin
                    msip_q[h] <= mmio_req_wdata_i[0];
                  end
                end
              end
            end else begin
              for (int h = 0; h < NUM_HARTS; h = h + 1) begin
                if ((mswi_idx_lo_c == 12'(h)) && mmio_req_wstrb_i[0]) begin
                  msip_q[h] <= mmio_req_wdata_i[0];
                end
                if ((mswi_idx_hi_c == 12'(h)) && mmio_req_wstrb_i[4]) begin
                  msip_q[h] <= mmio_req_wdata_i[32];
                end
              end
            end
          end else if (is_mtimecmp_c) begin
            for (int h = 0; h < NUM_HARTS; h = h + 1) begin
              if (cmp_idx_c == 12'(h)) begin
                mtimecmp_q[h] <= apply_wstrb64(mtimecmp_q[h], mmio_req_wdata_i, mmio_req_wstrb_i);
              end
            end
          end else if (is_sswi_c) begin
            if (mmio_req_addr_i[2]) begin
              for (int h = 0; h < NUM_HARTS; h = h + 1) begin
                if (sswi_idx_lo_c == 12'(h)) begin
                  if (mmio_req_wstrb_i[4] && mmio_req_wdata_i[32]) begin
                    ssip_set_q[h] <= 1'b1;
                    ssip_q[h]     <= 1'b1;
                  end else if (mmio_req_wstrb_i[0] && mmio_req_wdata_i[0]) begin
                    ssip_set_q[h] <= 1'b1;
                    ssip_q[h]     <= 1'b1;
                  end
                end
              end
            end else begin
              for (int h = 0; h < NUM_HARTS; h = h + 1) begin
                if ((sswi_idx_lo_c == 12'(h)) && mmio_req_wstrb_i[0] && mmio_req_wdata_i[0]) begin
                  ssip_set_q[h] <= 1'b1;
                  ssip_q[h]     <= 1'b1;
                end
                if ((sswi_idx_hi_c == 12'(h)) && mmio_req_wstrb_i[4] && mmio_req_wdata_i[32]) begin
                  ssip_set_q[h] <= 1'b1;
                  ssip_q[h]     <= 1'b1;
                end
              end
            end
          end
        end
      end
    end
  end

  // --------------------------------------------------- Interrupt Generation
  assign irq_msip_o     = msip_q;
  assign irq_ssip_set_o = ssip_set_q;
  assign irq_ssip_o     = ssip_q;
  assign mtime_o        = mtime_q;

  always_comb begin : comb_mtip
    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      irq_mtip_o[h] = (mtime_q >= mtimecmp_q[h]);
    end
  end

endmodule : mosaic_aclint

`default_nettype wire
`endif // MOSAIC_ACLINT_SV_
