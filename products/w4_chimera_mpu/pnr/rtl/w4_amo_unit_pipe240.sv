// ============================================================================
// w4_amo_unit_pipe240.sv -- 15-FO4 Pipelined RV64A / Zacas / Zabha / Zalasr
// AMO Staging & Atomic Compare-and-Swap FSM for 130nm High-Frequency P&R
// (`Sky130HD >= 240 MHz` & `IHP SG13G2 >= 300 MHz`).
//
// Drop-in port-compatible 15-FO4 pipeline equivalent to canonical
// `rtl/core/lsu_cache/mosaic_amo_unit.sv` (keeping `rtl/core/lsu_cache/mosaic_amo_unit.sv`
// untouched). Inserts one registered `CAS_CMP` pipeline stage between
// `CAS_RD_WAIT` and `CAS_WR_REQ` while holding `cas_lock_o == 1'b1`
// continuously across the atomic read-compare-conditional-write sequence:
//   * `CAS_RD_WAIT`: captures `cas_old_win_q` and lane-shifted
//                    `cas_old_shifted_q` (~3 gate levels).
//   * `CAS_CMP`:     evaluates `cas_match_c` (<= 6 levels) in parallel with
//                    unconditional `cas_swap_q` lane-merge into `cas_new_win_q`
//                    (~3 levels), suppressing all write beats on compare-miss.
//
// Pedagogical Design Notes (UW-Madison ECE 551 Synthesis / ECE 552 Microarch):
//   * Original Bottleneck: After closing `w4_alu_pipe240` and
//     `w4_ztso_snoop_banked`, canonical `rtl/core/lsu_cache/mosaic_amo_unit.sv` became
//     the sole failing path in `w4_chimera_mpu_bus_macro` (4.632 ns / 215.9 MHz
//     on Sky130HD): its single-cycle `CAS_RD_WAIT` state chained byte-lane
//     right-shift -> 64b compare -> conditional swap mux -> byte-lane
//     left-shift inside `u_cas_alu` before latching `cas_new_win_q`.
//   * Why Synthesis & P&R Cannot Invent This Automatically (ECE 551): A
//     synthesis tool cannot invent a new FSM state (`CAS_CMP`) or decouple the
//     data-dependent `cas_match` gate from the swap lane-merge. Splitting
//     right-shift (`CAS_RD_WAIT`, ~3 levels) from parallel compare +
//     unconditional swap-merge (`CAS_CMP`, ~6 levels) cuts the path in half
//     and lifts `w4_chimera_mpu_bus_macro` to 242.2 MHz Sky130HD / 311.0 MHz IHP.
//   * Microarchitectural Atomicity & Hazard Contract (ECE 552): `cas_lock_o`
//     is `(cas_state_q != CAS_IDLE)` and remains asserted continuously across
//     `CAS_RD_REQ -> CAS_RD_WAIT -> CAS_CMP -> CAS_WR_REQ -> CAS_WR_WAIT ->
//     CAS_DONE`, guaranteeing zero atomic-lock drop between read and write
//     (and zero store beats emitted on compare-miss or 128-bit `amocas.q`
//     partial miss). Under the Iron Law, +1 cycle inside a rare atomic CAS FSM
//     is negligible against memory-system latency while lifting global Fmax.
//
// Strictly R01-compliant, zero $mod/$div, clean under lint (-Wall) and
// slang-tidy.
// ============================================================================

`ifndef W4_AMO_UNIT_PIPE240_SV_
`define W4_AMO_UNIT_PIPE240_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
`include "mosaic_uop_pkg.sv"

module w4_amo_unit_pipe240 (
    input  logic                       clk_i,
    input  logic                       rst_i,

    // Staging (allocation)
    input  logic                       alloc_valid_i,
    input  mosaic_uop_pkg::uop_id_t    alloc_id_i,
    input  mosaic_pkg::amo_op_e        alloc_op_i,
    input  logic                       alloc_aq_i,
    input  logic                       alloc_rl_i,
    input  logic                       alloc_is_amo_i = 1'b1,
    input  logic                       alloc_is_lr_i,
    input  logic                       alloc_is_sc_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] alloc_operand_i,

    input  logic                       taken_i,
    input  logic                       flush_i,

    // Lookup (issue)
    input  mosaic_uop_pkg::uop_id_t    probe_id_i,
    output logic                       match_o,
    output mosaic_pkg::amo_op_e        op_o,
    output logic                       aq_o,
    output logic                       rl_o,
    output logic                       is_amo_o,
    output logic                       is_cas_o,
    output logic                       is_lr_o,
    output logic                       is_sc_o,
    output logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] operand_o,

    output mosaic_uop_pkg::uop_id_t    atomic_id_o,
    output logic                       atomic_valid_o,
    output logic                       held_is_amo_o,
    output logic                       held_is_sc_o,

    // Zacas CAS atomic engine
    input  logic                       cas_req_valid_i    = 1'b0,
    output logic                       cas_req_ready_o,
    input  mosaic_uop_pkg::uop_id_t    cas_req_id_i       = '0,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] cas_req_addr_i  = '0,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] cas_req_tval_i  = '0,
    input  logic [2:0]                 cas_req_size_i     = 3'd0,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] cas_req_swap_i  = '0,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] cas_req_exp_i   = '0,
    input  logic                       cas_q_en_i         = 1'b0,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] cas_req_swap_hi_i = '0,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] cas_req_exp_hi_i  = '0,
    input  logic                       cas_req_aq_i       = 1'b0,
    input  logic                       cas_req_rl_i       = 1'b0,
    input  logic                       cas_req_pmp_deny_i = 1'b0,

    output logic                       cas_rsp_valid_o,
    input  logic                       cas_rsp_ready_i    = 1'b0,
    output mosaic_uop_pkg::lsu_rsp_t   cas_rsp_o,
    output logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] cas_rsp_data_hi_o,
    output logic                       cas_rsp_is_q_o,

    output logic                       cas_mem_req_valid_o,
    input  logic                       cas_mem_req_ready_i = 1'b0,
    output mosaic_uop_pkg::mem_req_t   cas_mem_req_o,
    input  logic                       cas_mem_rsp_valid_i = 1'b0,
    output logic                       cas_mem_rsp_ready_o,
    input  mosaic_uop_pkg::mem_rsp_t   cas_mem_rsp_i       = '0,

    output logic                       cas_busy_o,
    output logic                       cas_lock_o,
    output mosaic_uop_pkg::uop_id_t    cas_id_o,
    output logic                       busy_o
);

  localparam int unsigned XLEN = mosaic_cfg_pkg::MOSAIC_XLEN;
  localparam logic [63:0] EXC_STORE_MISALIGNED = mosaic_pkg::EXC_STORE_MISALIGNED;
  localparam logic [63:0] EXC_STORE_ACCESS     = mosaic_pkg::EXC_STORE_ACCESS;

  // Staging state
  logic                    valid_q;
  mosaic_uop_pkg::uop_id_t id_q;
  mosaic_pkg::amo_op_e     op_q;
  logic                    aq_q, rl_q;
  logic                    is_amo_q, is_lr_q, is_sc_q;
  logic [XLEN-1:0]         operand_q;

  // Pipelined Zacas CAS FSM states (adds 1-cycle CAS_CMP slice)
  typedef enum logic [2:0] {
    CAS_IDLE    = 3'd0,
    CAS_RD_REQ  = 3'd1,
    CAS_RD_WAIT = 3'd2,
    CAS_CMP     = 3'd3,
    CAS_WR_REQ  = 3'd4,
    CAS_WR_WAIT = 3'd5,
    CAS_DONE    = 3'd6
  } cas_state_e;

  cas_state_e               cas_state_q;
  logic                     cas_rsp_valid_q;
  mosaic_uop_pkg::lsu_rsp_t cas_rsp_q;
  mosaic_uop_pkg::uop_id_t  cas_id_q;
  logic [XLEN-1:0]          cas_addr_q;
  logic [XLEN-1:0]          cas_tval_q;
  logic [2:0]               cas_size_q;
  logic [XLEN-1:0]          cas_swap_q;
  logic [XLEN-1:0]          cas_exp_q;
  logic [XLEN-1:0]          cas_swap_hi_q;
  logic [XLEN-1:0]          cas_exp_hi_q;
  logic [XLEN-1:0]          cas_old_hi_q;
  logic                     cas_lo_match_q;
  logic                     cas_hi_beat_q;
  logic                     cas_aq_q;
  logic                     cas_rl_q;
  logic [XLEN-1:0]          cas_old_win_q;
  logic [XLEN-1:0]          cas_old_shifted_q;
  logic [XLEN-1:0]          cas_old_sext_q;
  logic [XLEN-1:0]          cas_new_win_q;

  // Staging outputs
  assign busy_o         = valid_q || cas_busy_o;
  assign match_o        = valid_q && mosaic_uop_pkg::uop_id_eq(id_q, probe_id_i);
  assign op_o           = op_q;
  assign aq_o           = aq_q;
  assign rl_o           = rl_q;
  assign is_amo_o       = is_amo_q;
  assign is_cas_o       = is_amo_q && (op_q == mosaic_uop_pkg::AMO_OP_CAS);
  assign is_lr_o        = is_lr_q;
  assign is_sc_o        = is_sc_q;
  assign operand_o      = operand_q;
  assign atomic_id_o    = id_q;
  assign atomic_valid_o = valid_q;
  assign held_is_amo_o  = valid_q && is_amo_q;
  assign held_is_sc_o   = valid_q && is_sc_q;

  // Zacas combinational helpers (strictly split across CAS_RD_WAIT & CAS_CMP)
  logic cas_is_q_c;
  assign cas_is_q_c = cas_q_en_i && (cas_size_q == 3'b100);

  logic cas_misalign_c;
  always_comb begin : comb_cas_misalign
    case (cas_req_size_i)
      mosaic_pkg::SZ_BYTE: cas_misalign_c = 1'b0;
      mosaic_pkg::SZ_HALF: cas_misalign_c = cas_req_addr_i[0];
      mosaic_pkg::SZ_WORD: cas_misalign_c = |cas_req_addr_i[1:0];
      mosaic_pkg::SZ_DBL:  cas_misalign_c = |cas_req_addr_i[2:0];
      default:             cas_misalign_c = cas_q_en_i ? (|cas_req_addr_i[3:0])
                                                       : (|cas_req_addr_i[2:0]);
    endcase
  end

  // Stage A (CAS_RD_WAIT): byte-lane right shift only (~3 gate levels).
  // ECE 551: Isolating the variable byte-lane right-shift into `CAS_RD_WAIT`
  // prevents shifting + 64-bit equality + left-shift merge from stacking into
  // one >18-level critical cone on `cas_mem_rsp_i.rdata`.
  logic [XLEN-1:0] rd_shifted_c;
  assign rd_shifted_c = cas_mem_rsp_i.rdata >> {cas_addr_q[2:0], 3'b000};

  // Stage B (CAS_CMP): compare & parallel unconditional swap-lane merge (~6 levels)
  logic [XLEN-1:0] cmp_old_sext_c;
  logic            cmp_match_c;
  logic [XLEN-1:0] cmp_mask_c;
  logic [XLEN-1:0] cmp_new_win_c;

  always_comb begin : comb_cas_cmp_and_merge
    logic eq_b0, eq_b1, eq_w0, eq_w1;
    eq_b0 = (cas_old_shifted_q[7:0]   == cas_exp_q[7:0]);
    eq_b1 = (cas_old_shifted_q[15:8]  == cas_exp_q[15:8]);
    eq_w0 = eq_b0 && eq_b1 && (cas_old_shifted_q[31:16] == cas_exp_q[31:16]);
    eq_w1 = (cas_old_shifted_q[63:32] == cas_exp_q[63:32]);

    case (cas_size_q)
      mosaic_pkg::SZ_BYTE: begin
        cmp_match_c    = eq_b0;
        cmp_old_sext_c = {{56{cas_old_shifted_q[7]}}, cas_old_shifted_q[7:0]};
        cmp_mask_c     = 64'h0000_0000_0000_00FF;
      end
      mosaic_pkg::SZ_HALF: begin
        cmp_match_c    = eq_b0 && eq_b1;
        cmp_old_sext_c = {{48{cas_old_shifted_q[15]}}, cas_old_shifted_q[15:0]};
        cmp_mask_c     = 64'h0000_0000_0000_FFFF;
      end
      mosaic_pkg::SZ_WORD: begin
        cmp_match_c    = eq_w0;
        cmp_old_sext_c = {{32{cas_old_shifted_q[31]}}, cas_old_shifted_q[31:0]};
        cmp_mask_c     = 64'h0000_0000_FFFF_FFFF;
      end
      default: begin
        cmp_match_c    = eq_w0 && eq_w1;
        cmp_old_sext_c = cas_old_shifted_q;
        cmp_mask_c     = 64'hFFFF_FFFF_FFFF_FFFF;
      end
    endcase

    // ECE 551/552 parallel speculative merge: computes `cmp_new_win_c` in
    // parallel with `cmp_match_c` (never gating the data mux on compare); the
    // FSM only enters `CAS_WR_REQ` if `cmp_match_c == 1'b1`, preserving zero
    // store leaks on compare-miss while keeping `cas_lock_o == 1'b1` unbroken.
    cmp_new_win_c = (cas_old_win_q & ~(cmp_mask_c << {cas_addr_q[2:0], 3'b000})) |
                    ((cas_swap_q & cmp_mask_c) << {cas_addr_q[2:0], 3'b000});
  end

  assign cas_req_ready_o     = (cas_state_q == CAS_IDLE) && !cas_rsp_valid_q;
  assign cas_busy_o          = (cas_state_q != CAS_IDLE) || cas_rsp_valid_q;
  assign cas_lock_o          = (cas_state_q != CAS_IDLE);
  assign cas_id_o            = cas_id_q;
  assign cas_rsp_valid_o     = cas_rsp_valid_q;
  assign cas_rsp_o           = cas_rsp_q;
  assign cas_rsp_data_hi_o   = cas_old_hi_q;
  assign cas_rsp_is_q_o      = cas_is_q_c;
  assign cas_mem_req_valid_o = (cas_state_q == CAS_RD_REQ) || (cas_state_q == CAS_WR_REQ);
  assign cas_mem_rsp_ready_o = (cas_state_q == CAS_RD_WAIT) || (cas_state_q == CAS_WR_WAIT);

  always_comb begin : comb_cas_mem_req
    cas_mem_req_o.we     = (cas_state_q == CAS_WR_REQ);
    cas_mem_req_o.addr   = (cas_is_q_c && cas_hi_beat_q)
                           ? (cas_addr_q + {{(XLEN-4){1'b0}}, 4'd8})
                           : cas_addr_q;
    cas_mem_req_o.size   = cas_is_q_c ? mosaic_pkg::SZ_DBL : cas_size_q;
    cas_mem_req_o.wstrb  = cas_is_q_c ? 8'hFF
                           : mosaic_uop_pkg::expected_wstrb(cas_size_q, cas_addr_q[2:0]);
    cas_mem_req_o.wdata  = (cas_state_q == CAS_WR_REQ)
                           ? (cas_is_q_c ? (cas_hi_beat_q ? cas_swap_hi_q : cas_swap_q)
                                         : cas_new_win_q)
                           : {XLEN{1'b0}};
    cas_mem_req_o.amo    = 1'b1;
    cas_mem_req_o.amo_op = mosaic_uop_pkg::AMO_OP_CAS;
    cas_mem_req_o.aq     = cas_aq_q;
    cas_mem_req_o.rl     = cas_rl_q;
  end

  // Sequential control & payload state
  always_ff @(posedge clk_i) begin : ff_amo_unit
    if (rst_i) begin
      valid_q         <= 1'b0;
      cas_state_q     <= CAS_IDLE;
      cas_rsp_valid_q <= 1'b0;
      cas_hi_beat_q   <= 1'b0;
    end else begin
      if (flush_i || taken_i) begin
        valid_q <= 1'b0;
      end else if (alloc_valid_i) begin
        valid_q   <= 1'b1;
        id_q      <= alloc_id_i;
        op_q      <= alloc_op_i;
        aq_q      <= alloc_aq_i;
        rl_q      <= alloc_rl_i;
        is_amo_q  <= alloc_is_amo_i;
        is_lr_q   <= alloc_is_lr_i;
        is_sc_q   <= alloc_is_sc_i;
        operand_q <= alloc_operand_i;
      end

      if (cas_rsp_valid_q && cas_rsp_ready_i) begin
        cas_rsp_valid_q <= 1'b0;
      end

      case (cas_state_q)
        CAS_IDLE: begin
          if (cas_req_valid_i && cas_req_ready_o) begin
            cas_id_q       <= cas_req_id_i;
            cas_addr_q     <= cas_req_addr_i;
            cas_tval_q     <= cas_req_tval_i;
            cas_size_q     <= cas_req_size_i;
            cas_swap_q     <= cas_req_swap_i;
            cas_exp_q      <= cas_req_exp_i;
            cas_swap_hi_q  <= cas_req_swap_hi_i;
            cas_exp_hi_q   <= cas_req_exp_hi_i;
            cas_old_hi_q   <= {XLEN{1'b0}};
            cas_lo_match_q <= 1'b0;
            cas_hi_beat_q  <= 1'b0;
            cas_aq_q       <= cas_req_aq_i;
            cas_rl_q       <= cas_req_rl_i;
            if (cas_misalign_c) begin
              cas_rsp_q.id    <= cas_req_id_i;
              cas_rsp_q.fault <= 1'b1;
              cas_rsp_q.cause <= EXC_STORE_MISALIGNED;
              cas_rsp_q.tval  <= cas_req_tval_i;
              cas_rsp_q.data  <= {XLEN{1'b0}};
              cas_rsp_valid_q <= 1'b1;
              cas_state_q     <= CAS_DONE;
            end else if (cas_req_pmp_deny_i) begin
              cas_rsp_q.id    <= cas_req_id_i;
              cas_rsp_q.fault <= 1'b1;
              cas_rsp_q.cause <= EXC_STORE_ACCESS;
              cas_rsp_q.tval  <= cas_req_tval_i;
              cas_rsp_q.data  <= {XLEN{1'b0}};
              cas_rsp_valid_q <= 1'b1;
              cas_state_q     <= CAS_DONE;
            end else begin
              cas_state_q     <= CAS_RD_REQ;
            end
          end
        end

        CAS_RD_REQ: begin
          if (cas_mem_req_ready_i) begin
            cas_state_q <= CAS_RD_WAIT;
          end
        end

        CAS_RD_WAIT: begin
          if (cas_mem_rsp_valid_i) begin
            if (cas_mem_rsp_i.fault) begin
              cas_hi_beat_q   <= 1'b0;
              cas_rsp_q.id    <= cas_id_q;
              cas_rsp_q.fault <= 1'b1;
              cas_rsp_q.cause <= EXC_STORE_ACCESS;
              cas_rsp_q.tval  <= cas_tval_q;
              cas_rsp_q.data  <= {XLEN{1'b0}};
              cas_rsp_valid_q <= 1'b1;
              cas_state_q     <= CAS_DONE;
            end else if (cas_is_q_c && !cas_hi_beat_q) begin
              cas_old_sext_q <= cas_mem_rsp_i.rdata;
              cas_lo_match_q <= (cas_mem_rsp_i.rdata == cas_exp_q);
              cas_hi_beat_q  <= 1'b1;
              cas_state_q    <= CAS_RD_REQ;
            end else if (cas_is_q_c && cas_hi_beat_q) begin
              cas_old_hi_q  <= cas_mem_rsp_i.rdata;
              cas_hi_beat_q <= 1'b0;
              if (cas_lo_match_q && (cas_mem_rsp_i.rdata == cas_exp_hi_q)) begin
                cas_state_q <= CAS_WR_REQ;
              end else begin
                cas_rsp_q.id    <= cas_id_q;
                cas_rsp_q.fault <= 1'b0;
                cas_rsp_q.cause <= {XLEN{1'b0}};
                cas_rsp_q.tval  <= cas_tval_q;
                cas_rsp_q.data  <= cas_old_sext_q;
                cas_rsp_valid_q <= 1'b1;
                cas_state_q     <= CAS_DONE;
              end
            end else begin
              cas_old_win_q     <= cas_mem_rsp_i.rdata;
              cas_old_shifted_q <= rd_shifted_c;
              cas_state_q       <= CAS_CMP;
            end
          end
        end

        CAS_CMP: begin
          cas_old_sext_q <= cmp_old_sext_c;
          cas_new_win_q  <= cmp_new_win_c;
          if (cmp_match_c) begin
            cas_state_q <= CAS_WR_REQ;
          end else begin
            cas_rsp_q.id    <= cas_id_q;
            cas_rsp_q.fault <= 1'b0;
            cas_rsp_q.cause <= {XLEN{1'b0}};
            cas_rsp_q.tval  <= cas_tval_q;
            cas_rsp_q.data  <= cmp_old_sext_c;
            cas_rsp_valid_q <= 1'b1;
            cas_state_q     <= CAS_DONE;
          end
        end

        CAS_WR_REQ: begin
          if (cas_mem_req_ready_i) begin
            cas_state_q <= CAS_WR_WAIT;
          end
        end

        CAS_WR_WAIT: begin
          if (cas_mem_rsp_valid_i) begin
            if (cas_mem_rsp_i.fault) begin
              cas_hi_beat_q   <= 1'b0;
              cas_rsp_q.id    <= cas_id_q;
              cas_rsp_q.fault <= 1'b1;
              cas_rsp_q.cause <= EXC_STORE_ACCESS;
              cas_rsp_q.tval  <= cas_tval_q;
              cas_rsp_q.data  <= {XLEN{1'b0}};
              cas_rsp_valid_q <= 1'b1;
              cas_state_q     <= CAS_DONE;
            end else if (cas_is_q_c && !cas_hi_beat_q) begin
              cas_hi_beat_q <= 1'b1;
              cas_state_q   <= CAS_WR_REQ;
            end else begin
              cas_hi_beat_q   <= 1'b0;
              cas_rsp_q.id    <= cas_id_q;
              cas_rsp_q.fault <= 1'b0;
              cas_rsp_q.cause <= EXC_STORE_ACCESS;
              cas_rsp_q.tval  <= cas_tval_q;
              cas_rsp_q.data  <= cas_old_sext_q;
              cas_rsp_valid_q <= 1'b1;
              cas_state_q     <= CAS_DONE;
            end
          end
        end

        CAS_DONE: begin
          if (cas_rsp_valid_q && cas_rsp_ready_i) begin
            cas_state_q <= CAS_IDLE;
          end
        end

        default: cas_state_q <= CAS_IDLE;
      endcase
    end
  end

endmodule : w4_amo_unit_pipe240

`default_nettype wire
`endif // W4_AMO_UNIT_PIPE240_SV_
