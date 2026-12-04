// ============================================================================
// mosaic_plic.sv -- Standard Platform-Level Interrupt Controller (PLIC v1.0)
//
// Parameterized multi-hart PLIC:
//   - NUM_HARTS    : 1..16 (default 8)
//   - NUM_SOURCES  : 1..1023 (default 64; source 0 reserved / hardwired 0)
//   - NUM_CONTEXTS : 2 * NUM_HARTS (context 2*h = M-mode, 2*h+1 = S-mode)
//   - PRIO_BITS    : 3 (priorities 0..7; 0 = disabled, 7 = highest)
//
// Standard PLIC Memory Map (26-bit byte offset, 64 MiB window):
//   0x000000 + 4*s          : Source s Priority (RW, s=1..NUM_SOURCES)
//   0x001000 + 4*w          : Interrupt Pending bits (RO, 32 sources/word)
//   0x002000 + 0x80*c + 4*w : Context c Enable bits (RW, 32 sources/word)
//   0x200000 + 0x1000*c + 0 : Context c Priority Threshold (RW)
//   0x200000 + 0x1000*c + 4 : Context c Claim (RO-side-effect) / Complete (WO)
//
// Gateway semantics (PLIC v1.0):
//   - Per-source level/edge trigger mode (`irq_edge_i[s]`: 0=level, 1=rising).
//   - Atomic claim clears `ip[s]` while keeping `inflight[s]` set until a
//     context with source `s` enabled writes `s` to its Claim/Complete register.
//   - Highest priority wins; equal priorities tie-break to lowest source ID.
//   - Zero latches, Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef MOSAIC_PLIC_SV_
`define MOSAIC_PLIC_SV_

`default_nettype none

module mosaic_plic #(
    parameter int unsigned NUM_HARTS    = 8,
    parameter int unsigned NUM_SOURCES  = 64,
    parameter int unsigned NUM_CONTEXTS = 2 * NUM_HARTS,
    parameter int unsigned PRIO_BITS    = 3
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,

    // External wired interrupt sources (1..NUM_SOURCES; index 0 maps to source 1)
    input  logic [NUM_SOURCES-1:0]  irq_src_i,
    // Trigger mode per source (0 = active-high level, 1 = rising-edge)
    input  logic [NUM_SOURCES-1:0]  irq_edge_i,

    // 32-bit MMIO slave port (26-bit byte offset)
    input  logic                    mmio_req_valid_i,
    output logic                    mmio_req_ready_o,
    input  logic                    mmio_req_we_i,
    input  logic [25:0]             mmio_req_addr_i,
    input  logic [31:0]             mmio_req_wdata_i,

    output logic                    mmio_rsp_valid_o,
    input  logic                    mmio_rsp_ready_i,
    output logic [31:0]             mmio_rsp_rdata_o,
    output logic                    mmio_rsp_err_o,

    // Target context interrupt outputs
    output logic [NUM_CONTEXTS-1:0] irq_ctx_o,
    output logic [NUM_HARTS-1:0]    irq_meip_o,
    output logic [NUM_HARTS-1:0]    irq_seip_o
);

  localparam int unsigned SRC_SLOTS = NUM_SOURCES + 1;  // 0..NUM_SOURCES (0 unused)
  localparam int unsigned ID_W      = (SRC_SLOTS > 1) ? $clog2(SRC_SLOTS) : 1;
  localparam int unsigned NUM_WORDS = (SRC_SLOTS + 31) / 32;

  // ------------------------------------------------ Architectural State
  logic [PRIO_BITS-1:0] prio_q     [0:SRC_SLOTS-1];
  logic [SRC_SLOTS-1:0] ip_q;
  logic [SRC_SLOTS-1:0] inflight_q;
  logic [NUM_SOURCES-1:0] src_prev_q;

  logic [SRC_SLOTS-1:0] ie_q       [0:NUM_CONTEXTS-1];
  logic [PRIO_BITS-1:0] thresh_q   [0:NUM_CONTEXTS-1];

  // Best pending+enabled source per context
  logic [ID_W-1:0]      best_id_c   [0:NUM_CONTEXTS-1];
  logic [PRIO_BITS-1:0] best_prio_c [0:NUM_CONTEXTS-1];

  always_comb begin : comb_arbiter
    for (int c = 0; c < NUM_CONTEXTS; c = c + 1) begin
      best_id_c[c]   = '0;
      best_prio_c[c] = thresh_q[c];
      // Scan ascending so strictly-greater priority wins and ties keep lowest ID
      for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
        if (ip_q[s] && ie_q[c][s] && (prio_q[s] > best_prio_c[c])) begin
          best_prio_c[c] = prio_q[s];
          best_id_c[c]   = ID_W'(s);
        end
      end
      irq_ctx_o[c] = (best_id_c[c] != '0);
    end

    for (int h = 0; h < NUM_HARTS; h = h + 1) begin
      irq_meip_o[h] = ((2 * h) < NUM_CONTEXTS)     ? irq_ctx_o[2 * h]     : 1'b0;
      irq_seip_o[h] = ((2 * h + 1) < NUM_CONTEXTS) ? irq_ctx_o[2 * h + 1] : 1'b0;
    end
  end

  // ------------------------------------------------ MMIO Address Decode
  logic        rsp_valid_q;
  logic [31:0] rsp_rdata_q;
  logic        rsp_err_q;

  assign mmio_req_ready_o = !rsp_valid_q || mmio_rsp_ready_i;
  assign mmio_rsp_valid_o = rsp_valid_q;
  assign mmio_rsp_rdata_o = rsp_rdata_q;
  assign mmio_rsp_err_o   = rsp_err_q;

  logic req_fire_c;
  assign req_fire_c = mmio_req_valid_i && mmio_req_ready_o;

  logic is_prio_c;
  logic is_pend_c;
  logic is_en_c;
  logic is_ctx_c;
  logic unaligned_c;

  assign unaligned_c = (mmio_req_addr_i[1:0] != 2'b00);
  assign is_prio_c   = (mmio_req_addr_i < 26'h0001000);
  assign is_pend_c   = (mmio_req_addr_i >= 26'h0001000) && (mmio_req_addr_i < 26'h0001080);
  assign is_en_c     = (mmio_req_addr_i >= 26'h0002000) && (mmio_req_addr_i < 26'h01F2000);
  assign is_ctx_c    = (mmio_req_addr_i >= 26'h0200000);

  logic [9:0]  prio_src_idx_c;
  logic [4:0]  pend_word_idx_c;
  logic [13:0] en_ctx_idx_c;
  logic [4:0]  en_word_idx_c;
  logic [25:0] ctx_off_c;
  logic [13:0] ctx_idx_c;
  logic [11:0] ctx_reg_off_c;

  assign prio_src_idx_c  = mmio_req_addr_i[11:2];
  assign pend_word_idx_c = mmio_req_addr_i[6:2];
  assign en_ctx_idx_c    = mmio_req_addr_i[20:7] - 14'h0040;
  assign en_word_idx_c   = mmio_req_addr_i[6:2];
  assign ctx_off_c       = mmio_req_addr_i - 26'h0200000;
  assign ctx_idx_c       = ctx_off_c[25:12];
  assign ctx_reg_off_c   = ctx_off_c[11:0];

  // Combinational read decode & claim/complete trigger identification
  logic [31:0]     rdata_c;
  logic            err_c;
  logic            claim_fire_c;
  logic [ID_W-1:0] claim_id_c;
  logic            complete_fire_c;
  logic [ID_W-1:0] complete_id_c;

  always_comb begin : comb_mmio_decode
    rdata_c         = 32'd0;
    err_c           = unaligned_c;
    claim_fire_c    = 1'b0;
    claim_id_c      = '0;
    complete_fire_c = 1'b0;
    complete_id_c   = '0;

    if (!unaligned_c) begin
      if (is_prio_c) begin
        for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
          if (prio_src_idx_c == 10'(s)) begin
            rdata_c = {{(32-PRIO_BITS){1'b0}}, prio_q[s]};
          end
        end
      end else if (is_pend_c) begin
        for (int w = 0; w < NUM_WORDS; w = w + 1) begin
          if (pend_word_idx_c == 5'(w)) begin
            for (int b = 0; b < 32; b = b + 1) begin
              if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                rdata_c[b] = ip_q[w * 32 + b];
              end
            end
          end
        end
      end else if (is_en_c) begin
        for (int c = 0; c < NUM_CONTEXTS; c = c + 1) begin
          if (en_ctx_idx_c == 14'(c)) begin
            for (int w = 0; w < NUM_WORDS; w = w + 1) begin
              if (en_word_idx_c == 5'(w)) begin
                for (int b = 0; b < 32; b = b + 1) begin
                  if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                    rdata_c[b] = ie_q[c][w * 32 + b];
                  end
                end
              end
            end
          end
        end
      end else if (is_ctx_c) begin
        if (ctx_reg_off_c == 12'h000) begin
          for (int c = 0; c < NUM_CONTEXTS; c = c + 1) begin
            if (ctx_idx_c == 14'(c)) begin
              rdata_c = {{(32-PRIO_BITS){1'b0}}, thresh_q[c]};
            end
          end
        end else if (ctx_reg_off_c == 12'h004) begin
          for (int c = 0; c < NUM_CONTEXTS; c = c + 1) begin
            if (ctx_idx_c == 14'(c)) begin
              if (!mmio_req_we_i) begin
                rdata_c = {{(32-ID_W){1'b0}}, best_id_c[c]};
                if (req_fire_c && (best_id_c[c] != '0)) begin
                  claim_fire_c = 1'b1;
                  claim_id_c   = best_id_c[c];
                end
              end else begin
                // Complete: only valid if 1..NUM_SOURCES and enabled for this context
                if (req_fire_c && (mmio_req_wdata_i >= 32'd1) &&
                    (mmio_req_wdata_i <= 32'(NUM_SOURCES))) begin
                  for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
                    if ((mmio_req_wdata_i == 32'(s)) && ie_q[c][s]) begin
                      complete_fire_c = 1'b1;
                      complete_id_c   = ID_W'(s);
                    end
                  end
                end
              end
            end
          end
        end else begin
          err_c = 1'b1;
        end
      end else begin
        err_c = 1'b1;
      end
    end
  end

  // Gateway trigger detection (level or rising-edge)
  logic [SRC_SLOTS-1:0] trig_vec_c;
  always_comb begin : comb_gw_trig
    trig_vec_c    = '0;
    trig_vec_c[0] = 1'b0;
    for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
      trig_vec_c[s] = irq_edge_i[s-1] ? (irq_src_i[s-1] && !src_prev_q[s-1])
                                      : irq_src_i[s-1];
    end
  end

  // ------------------------------------------------ Sequential State Update
  always_ff @(posedge clk_i or negedge rst_ni) begin : ff_plic_state
    if (!rst_ni) begin
      ip_q        <= '0;
      inflight_q  <= '0;
      src_prev_q  <= '0;
      rsp_valid_q <= 1'b0;
      rsp_rdata_q <= 32'd0;
      rsp_err_q   <= 1'b0;
      for (int s = 0; s < SRC_SLOTS; s = s + 1) begin
        prio_q[s] <= '0;
      end
      for (int c = 0; c < NUM_CONTEXTS; c = c + 1) begin
        ie_q[c]     <= '0;
        thresh_q[c] <= '0;
      end
    end else begin
      src_prev_q <= irq_src_i;

      // 1. Interrupt gateways: latch new trigger when not already inflight
      ip_q[0]       <= 1'b0;
      inflight_q[0] <= 1'b0;
      for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
        if (complete_fire_c && (complete_id_c == ID_W'(s))) begin
          // Completion releases gateway; level-high source re-triggers next cycle
          inflight_q[s] <= 1'b0;
        end else if (claim_fire_c && (claim_id_c == ID_W'(s))) begin
          // Atomic claim clears pending while keeping inflight asserted
          ip_q[s] <= 1'b0;
        end else if (!inflight_q[s] && trig_vec_c[s]) begin
          ip_q[s]       <= 1'b1;
          inflight_q[s] <= 1'b1;
        end
      end

      // 2. MMIO response channel
      if (rsp_valid_q && mmio_rsp_ready_i && !req_fire_c) begin
        rsp_valid_q <= 1'b0;
      end

      if (req_fire_c) begin
        rsp_valid_q <= 1'b1;
        rsp_rdata_q <= mmio_req_we_i ? 32'd0 : rdata_c;
        rsp_err_q   <= err_c;

        if (mmio_req_we_i && !err_c) begin
          if (is_prio_c) begin
            for (int s = 1; s <= NUM_SOURCES; s = s + 1) begin
              if (prio_src_idx_c == 10'(s)) begin
                prio_q[s] <= mmio_req_wdata_i[PRIO_BITS-1:0];
              end
            end
          end else if (is_en_c) begin
            for (int c = 0; c < NUM_CONTEXTS; c = c + 1) begin
              if (en_ctx_idx_c == 14'(c)) begin
                for (int w = 0; w < NUM_WORDS; w = w + 1) begin
                  if (en_word_idx_c == 5'(w)) begin
                    for (int b = 0; b < 32; b = b + 1) begin
                      if ((w * 32 + b) >= 1 && (w * 32 + b) <= NUM_SOURCES) begin
                        ie_q[c][w * 32 + b] <= mmio_req_wdata_i[b];
                      end
                    end
                  end
                end
              end
            end
          end else if (is_ctx_c && (ctx_reg_off_c == 12'h000)) begin
            for (int c = 0; c < NUM_CONTEXTS; c = c + 1) begin
              if (ctx_idx_c == 14'(c)) begin
                thresh_q[c] <= mmio_req_wdata_i[PRIO_BITS-1:0];
              end
            end
          end
        end
      end
    end
  end

endmodule : mosaic_plic

`default_nettype wire
`endif // MOSAIC_PLIC_SV_
