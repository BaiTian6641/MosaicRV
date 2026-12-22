// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w15_plic.sv -- Standard RISC-V PLIC v1.0 Controller (`0x0C00_0000`)
// for Lake Wingra v5.8 SoC (OpenSBI / Linux / RT-Linux `PREEMPT_RT`).
//
// Configuration:
//   * `NUM_SRCS = 15` (Interrupt Source IDs 1..15; ID 0 hardwired 0 per spec).
//   * `PRIO_W = 3` (Priority levels 0..7; priority 0 = disabled).
//   * 2 Target Contexts:
//       - Context 0 (Hart 0 M-mode) -> `meip_o`
//       - Context 1 (Hart 0 S-mode) -> `seip_o`
//
// Register Map (`0x0C00_0000 .. 0x0C3F_FFFF`, 32-bit registers):
//   +0x000000 + 4*id  Source `id` priority `[PRIO_W-1:0]` (ID 0 = RO 0)
//   +0x001000         Pending bits `[NUM_SRCS:0]` (RO; bit 0 = 0)
//   +0x002000         Context 0 (M-mode) Enable bits `[NUM_SRCS:0]` (RW; bit 0 = 0)
//   +0x002080         Context 1 (S-mode) Enable bits `[NUM_SRCS:0]` (RW; bit 0 = 0)
//   +0x200000         Context 0 (M-mode) Priority Threshold `[PRIO_W-1:0]` (RW)
//   +0x200004         Context 0 (M-mode) Claim (R) / Complete (W)
//   +0x201000         Context 1 (S-mode) Priority Threshold `[PRIO_W-1:0]` (RW)
//   +0x201004         Context 1 (S-mode) Claim (R) / Complete (W)
//
// Gateway & Zero-Lost-IRQ Guarantees:
//   * Level-high active source `irq_src_i[id]` latches `ip_q[id]` whenever
//     gateway is unlocked (`!claimed_q[id]`).
//   * Atomic Claim returns highest-priority enabled pending source strictly
//     above context threshold (lowest ID breaks ties), clears `ip_q[id]`, and
//     locks gateway (`claimed_q[id] <= 1'b1`).
//   * Valid Complete (writing `id` currently enabled for the completing
//     context) unlocks gateway (`claimed_next[id] = 0`); if `irq_src_i[id]` is
//     still asserted on that cycle, `ip_next[id]` re-asserts immediately on the
//     same clock edge (zero lost interrupt race!).
//   * Unimplemented offsets inside the 4 MiB PLIC aperture are RAZ/WI (no fault).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, zero $div/$mod.
// Clean under Verilator `-Wall`, Slang `-Werror`, Yosys GW5A, and SymbiYosys.
// ============================================================================

`ifndef W15_PLIC_SV_
`define W15_PLIC_SV_

`default_nettype none

module w15_plic #(
  parameter int unsigned NUM_SRCS = 15,
  parameter int unsigned PRIO_W   = 3
) (
  input  logic                clk_i,
  input  logic                rst_i,

  // 64-Bit Wishbone B4 Slave (`0x0C00_0000 .. 0x0C3F_FFFF`)
  input  logic                wb_cyc_i,
  input  logic                wb_stb_i,
  input  logic                wb_we_i,
  input  logic [21:0]         wb_adr_i,
  input  logic [63:0]         wb_dat_i,
  input  logic [7:0]          wb_sel_i,
  output logic                wb_stall_o,
  output logic                wb_ack_o,
  output logic                wb_err_o,
  output logic [63:0]         wb_dat_o,

  // Level-High Active Interrupt Sources (ID 1..NUM_SRCS; ID 0 reserved)
  input  logic [NUM_SRCS:1]   irq_src_i,

  // Target Context External Interrupt Pending Lines
  output logic                meip_o, // Context 0: Hart 0 M-mode
  output logic                seip_o  // Context 1: Hart 0 S-mode
);

  localparam int unsigned ID_W = $clog2(NUM_SRCS + 1);

  logic [PRIO_W-1:0]  prio_q [1:NUM_SRCS];
  logic [NUM_SRCS:1]  ip_q;
  logic [NUM_SRCS:1]  claimed_q;
  logic [NUM_SRCS:1]  en_ctx0_q;
  logic [NUM_SRCS:1]  en_ctx1_q;
  logic [PRIO_W-1:0]  thresh_ctx0_q;
  logic [PRIO_W-1:0]  thresh_ctx1_q;

  logic               wb_ack_q;
  logic [63:0]        wb_dat_q;

  assign wb_stall_o = wb_ack_q;
  assign wb_ack_o   = wb_ack_q && wb_cyc_i;
  assign wb_err_o   = 1'b0;
  assign wb_dat_o   = wb_dat_q;

  wire req_fire_c = wb_cyc_i && wb_stb_i && !wb_stall_o;

  // 32-bit lane decode supporting aligned & upper-word 64-bit Wishbone accesses
  wire        wr_hi_lane_c = wb_we_i && (wb_sel_i[7:4] != 4'h0) && (wb_sel_i[3:0] == 4'h0);
  wire        eff_word_hi  = wb_we_i ? (wr_hi_lane_c ? 1'b1 : wb_adr_i[2]) : wb_adr_i[2];
  wire [21:0] eff_a22_c    = {wb_adr_i[21:3], eff_word_hi, 2'b00};
  wire [31:0] eff_wdata_c  = wr_hi_lane_c ? wb_dat_i[63:32] : wb_dat_i[31:0];
  wire [3:0]  eff_wstrb_c  = wr_hi_lane_c ? wb_sel_i[7:4]   : wb_sel_i[3:0];

  // ---------------------------------------------------------------------------
  // 1. Per-Context Fixed-Priority Arbiters (Highest Prio > Threshold; Lowest ID Tie)
  // ---------------------------------------------------------------------------
  logic [ID_W-1:0]   ctx0_best_id_c;
  logic [PRIO_W-1:0] ctx0_best_prio_c;
  logic [ID_W-1:0]   ctx1_best_id_c;
  logic [PRIO_W-1:0] ctx1_best_prio_c;

  always_comb begin : comb_plic_arb
    ctx0_best_id_c   = '0;
    ctx0_best_prio_c = thresh_ctx0_q;
    ctx1_best_id_c   = '0;
    ctx1_best_prio_c = thresh_ctx1_q;

    for (int id = 1; id <= NUM_SRCS; id++) begin
      if (ip_q[id] && en_ctx0_q[id] && (prio_q[id] != '0) && (prio_q[id] > ctx0_best_prio_c)) begin
        ctx0_best_prio_c = prio_q[id];
        ctx0_best_id_c   = ID_W'(id);
      end
      if (ip_q[id] && en_ctx1_q[id] && (prio_q[id] != '0) && (prio_q[id] > ctx1_best_prio_c)) begin
        ctx1_best_prio_c = prio_q[id];
        ctx1_best_id_c   = ID_W'(id);
      end
    end
  end

  assign meip_o = (ctx0_best_id_c != '0);
  assign seip_o = (ctx1_best_id_c != '0);

  // ---------------------------------------------------------------------------
  // 2. Address Decode, Atomic Claim/Complete, and Gateway Next-State
  // ---------------------------------------------------------------------------
  wire is_prio_area_c = (eff_a22_c[21:12] == 10'h000);
  wire [9:0] prio_idx_c = eff_a22_c[11:2];

  wire is_pend_reg_c  = (eff_a22_c == 22'h00_1000);
  wire is_en0_reg_c   = (eff_a22_c == 22'h00_2000);
  wire is_en1_reg_c   = (eff_a22_c == 22'h00_2080);
  wire is_thr0_reg_c  = (eff_a22_c == 22'h20_0000);
  wire is_cc0_reg_c   = (eff_a22_c == 22'h20_0004);
  wire is_thr1_reg_c  = (eff_a22_c == 22'h20_1000);
  wire is_cc1_reg_c   = (eff_a22_c == 22'h20_1004);

  logic [NUM_SRCS:1] claim_set_c;
  logic [NUM_SRCS:1] comp_clr_c;
  logic [NUM_SRCS:1] claimed_next_c;
  logic [NUM_SRCS:1] ip_next_c;
  logic [31:0]       rdata32_c;

  always_comb begin : comb_plic_cc_and_rd
    claim_set_c = '0;
    comp_clr_c  = '0;
    rdata32_c   = 32'd0;

    // Read Mux
    if (is_prio_area_c) begin
      for (int id = 1; id <= NUM_SRCS; id++) begin
        if (prio_idx_c == 10'(id)) rdata32_c = {{(32-PRIO_W){1'b0}}, prio_q[id]};
      end
    end else if (is_pend_reg_c) begin
      rdata32_c[NUM_SRCS:1] = ip_q;
    end else if (is_en0_reg_c) begin
      rdata32_c[NUM_SRCS:1] = en_ctx0_q;
    end else if (is_en1_reg_c) begin
      rdata32_c[NUM_SRCS:1] = en_ctx1_q;
    end else if (is_thr0_reg_c) begin
      rdata32_c = {{(32-PRIO_W){1'b0}}, thresh_ctx0_q};
    end else if (is_cc0_reg_c) begin
      rdata32_c = {{(32-ID_W){1'b0}}, ctx0_best_id_c};
    end else if (is_thr1_reg_c) begin
      rdata32_c = {{(32-PRIO_W){1'b0}}, thresh_ctx1_q};
    end else if (is_cc1_reg_c) begin
      rdata32_c = {{(32-ID_W){1'b0}}, ctx1_best_id_c};
    end

    // Atomic Claim & Valid Complete strobes
    if (req_fire_c) begin
      if (!wb_we_i) begin
        if (is_cc0_reg_c && (ctx0_best_id_c != '0)) begin
          for (int id = 1; id <= NUM_SRCS; id++) begin
            if (ctx0_best_id_c == ID_W'(id)) claim_set_c[id] = 1'b1;
          end
        end else if (is_cc1_reg_c && (ctx1_best_id_c != '0)) begin
          for (int id = 1; id <= NUM_SRCS; id++) begin
            if (ctx1_best_id_c == ID_W'(id)) claim_set_c[id] = 1'b1;
          end
        end
      end else if (eff_wstrb_c[0]) begin
        // Per PLIC v1.0 spec: completion is accepted ONLY if ID is enabled for target context!
        if (is_cc0_reg_c) begin
          for (int id = 1; id <= NUM_SRCS; id++) begin
            if ((eff_wdata_c == 32'(id)) && en_ctx0_q[id]) comp_clr_c[id] = 1'b1;
          end
        end else if (is_cc1_reg_c) begin
          for (int id = 1; id <= NUM_SRCS; id++) begin
            if ((eff_wdata_c == 32'(id)) && en_ctx1_q[id]) comp_clr_c[id] = 1'b1;
          end
        end
      end
    end

    // Gateway lock + immediate re-pend on completion if source remains asserted
    for (int id = 1; id <= NUM_SRCS; id++) begin
      claimed_next_c[id] = (claimed_q[id] & ~comp_clr_c[id]) | claim_set_c[id];
      ip_next_c[id]      = (ip_q[id] & ~claim_set_c[id]) | (!claimed_next_c[id] && irq_src_i[id]);
    end
  end

  // Helper for byte-masked 32-bit enable register updates (bit 0 hardwired 0)
  function automatic logic [31:0] merge_wstrb32(
    input logic [31:0] old_v,
    input logic [31:0] new_v,
    input logic [3:0]  strb
  );
    return {
      strb[3] ? new_v[31:24] : old_v[31:24],
      strb[2] ? new_v[23:16] : old_v[23:16],
      strb[1] ? new_v[15:8]  : old_v[15:8],
      strb[0] ? new_v[7:0]   : old_v[7:0]
    };
  endfunction

  wire [31:0] en0_full_c = {{(31-NUM_SRCS){1'b0}}, en_ctx0_q, 1'b0};
  wire [31:0] en1_full_c = {{(31-NUM_SRCS){1'b0}}, en_ctx1_q, 1'b0};
  wire [31:0] en0_nxt_c  = merge_wstrb32(en0_full_c, eff_wdata_c, eff_wstrb_c);
  wire [31:0] en1_nxt_c  = merge_wstrb32(en1_full_c, eff_wdata_c, eff_wstrb_c);

  always_ff @(posedge clk_i) begin : ff_plic
    if (rst_i) begin
      for (int id = 1; id <= NUM_SRCS; id++) begin
        prio_q[id] <= '0;
      end
      ip_q          <= '0;
      claimed_q     <= '0;
      en_ctx0_q     <= '0;
      en_ctx1_q     <= '0;
      thresh_ctx0_q <= '0;
      thresh_ctx1_q <= '0;
      wb_ack_q      <= 1'b0;
      wb_dat_q      <= 64'd0;
    end else begin
      claimed_q <= claimed_next_c;
      ip_q      <= ip_next_c;

      wb_ack_q  <= 1'b0;
      if (wb_cyc_i && req_fire_c) begin
        wb_ack_q <= 1'b1;
        wb_dat_q <= wb_we_i ? 64'd0 : {rdata32_c, rdata32_c};

        if (wb_we_i) begin
          if (is_prio_area_c && eff_wstrb_c[0]) begin
            for (int id = 1; id <= NUM_SRCS; id++) begin
              if (prio_idx_c == 10'(id)) prio_q[id] <= eff_wdata_c[PRIO_W-1:0];
            end
          end else if (is_en0_reg_c) begin
            en_ctx0_q <= en0_nxt_c[NUM_SRCS:1];
          end else if (is_en1_reg_c) begin
            en_ctx1_q <= en1_nxt_c[NUM_SRCS:1];
          end else if (is_thr0_reg_c && eff_wstrb_c[0]) begin
            thresh_ctx0_q <= eff_wdata_c[PRIO_W-1:0];
          end else if (is_thr1_reg_c && eff_wstrb_c[0]) begin
            thresh_ctx1_q <= eff_wdata_c[PRIO_W-1:0];
          end
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_plic = &{1'b0, wb_adr_i[1:0], ctx0_best_prio_c, ctx1_best_prio_c,
                        en0_nxt_c[31:NUM_SRCS+1], en0_nxt_c[0],
                        en1_nxt_c[31:NUM_SRCS+1], en1_nxt_c[0]};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : w15_plic

`default_nettype wire
`endif // W15_PLIC_SV_
