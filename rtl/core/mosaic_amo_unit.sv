// ============================================================================
// mosaic_amo_unit -- work package I-039: the issue record for the one atomic
// read-modify-write the load queue is currently carrying.
//
// ------------------------------------------------------------------- why
//
// An AMO is issued through the load queue, and that is deliberate: the load
// queue is the only structure that (a) returns a value to a destination
// register before retirement and (b) *blocks younger loads behind an older
// unissued entry*, which is what stops a younger load to the same address from
// observing the pre-AMO value. An AMO issued any other way would be a coherence
// hole that p0 has no mechanism (I-036) to repair.
//
// But the load queue's entry cannot carry the operation, the ordering bits or
// the operand: `lsu_req_t` is a frozen interface and the load queue's ports are
// owned by CASE=load_queue.forwarding. So the fact the load queue cannot carry
// is carried here, keyed by the macro identity the load queue *does* present on
// its request port. The macro identity is exact (`rob_index` + `rob_gen` +
// `uop_index`, with the hart field), so the match cannot confuse two macros, and
// it cannot go stale inside a live queue entry.
//
// ------------------------------------------------------------- one at a time
//
// `busy` reports that a record is held. The core refuses to allocate a second
// AMO while one is held, so at most one AMO is resident in the load queue and
// the record needs exactly one entry. That is a throughput choice, not a
// correctness one: it is the smallest structure that keeps the record exact,
// and the load queue remains able to hold ordinary loads behind the AMO.
//
// The record lives from the cycle the load queue accepts the macro until the
// transaction is handed to the serialization point (`taken`) or the queue is
// flushed (`flush`). After `taken` the operation and operand are latched in the
// endpoint's own transaction register, so a second copy here would only be a
// second thing to keep in step.
// ============================================================================

`ifndef MOSAIC_AMO_UNIT_SV_
`define MOSAIC_AMO_UNIT_SV_

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
`include "mosaic_uop_pkg.sv"
`include "mosaic_amo_alu.sv"

module mosaic_amo_unit (
    input  logic                       clk,
    input  logic                       rst,

    // ---------------------------------------------------- staging (allocation)
    // The cycle the load queue accepts the AMO/LR/SC/Zalasr-LD macro.
    // `alloc_ready` (the negation of `busy`) is what the core feeds into
    // dispatch's readiness, so these never arrive while a record is already held.
    input  logic                       alloc_valid_i,
    input  mosaic_uop_pkg::uop_id_t    alloc_id_i,
    input  mosaic_pkg::amo_op_e        alloc_op_i,
    input  logic                       alloc_aq_i,
    input  logic                       alloc_rl_i,
    // LR/SC (I-040) + Wave 13B-5 Zacas/Zabha/Zalasr-LD:
    // `alloc_is_amo_i` distinguishes read-modify-write AMOs (including Zabha and
    // Zacas) from Zalasr load-acquire (`is_amo=0, is_lr=0, is_sc=0, aq=1`).
    input  logic                       alloc_is_amo_i = 1'b1,
    input  logic                       alloc_is_lr_i,
    input  logic                       alloc_is_sc_i,
    input  logic [mosaic_cfg_pkg::MOSAIC_XLEN-1:0] alloc_operand_i,

    // The transaction has been handed to the serialization point, or the load
    // queue is being flushed; either way the staging record must go.
    input  logic                       taken_i,
    input  logic                       flush_i,

    // ------------------------------------------------------- lookup (issue)
    // The load queue's current request identity.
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

    // The identity and validity of the held record, published so the load queue
    // can recognise its *own* atomic head (preventing STLF and ordering younger
    // loads behind it), plus held store-class markers for Sv39 translation.
    output mosaic_uop_pkg::uop_id_t    atomic_id_o,
    output logic                       atomic_valid_o,
    output logic                       held_is_amo_o,
    output logic                       held_is_sc_o,

    // ------------------------------------------- Wave 13B-5 / 14C-2: Zacas CAS engine
    // Strictly atomic read-compare-conditional-write FSM for scalar amocas.{b,h,w,d}
    // and RV64 128-bit pair amocas.q (`funct3=3'b100`, Zama16b 16B atomic granule
    // when `cas_q_en_i == 1'b1`).
    // Runs at the core's non-speculative ROB-head serialization point:
    //   1. Checks alignment first (EXC_STORE_MISALIGNED; 16B aligned for amocas.q),
    //      then PMP (EXC_STORE_ACCESS); faults produce zero memory beats.
    //   2. Issues atomic read beat(s) (`amo=1, we=0`); on compare-miss
    //      (`old != exp`, or `old_lo != exp_lo || old_hi != exp_hi` for amocas.q),
    //      suppresses all write beats completely (zero partial store leak) and
    //      returns sign-extended `old` (plus `old_hi` on `cas_rsp_data_hi_o`).
    //   3. On compare-hit, holds `cas_lock_o` continuously into the atomic write
    //      beat(s) (`amo=1, we=1`), then returns `old` (and `old_hi` for amocas.q).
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

    // The core refuses a further atomic allocation while this is high.
    output logic                       busy_o
);

  localparam int unsigned XLEN = mosaic_cfg_pkg::MOSAIC_XLEN;
  localparam logic [63:0] EXC_STORE_MISALIGNED = mosaic_pkg::EXC_STORE_MISALIGNED;
  localparam logic [63:0] EXC_STORE_ACCESS     = mosaic_pkg::EXC_STORE_ACCESS;

  // --------------------------------------------------------- staging state
  logic                    valid_q;
  mosaic_uop_pkg::uop_id_t id_q;
  mosaic_pkg::amo_op_e     op_q;
  logic                    aq_q, rl_q;
  logic                    is_amo_q, is_lr_q, is_sc_q;
  logic [XLEN-1:0]         operand_q;

  // -------------------------------------------------------- Zacas CAS state
  typedef enum logic [2:0] {
    CAS_IDLE    = 3'd0,
    CAS_RD_REQ  = 3'd1,
    CAS_RD_WAIT = 3'd2,
    CAS_WR_REQ  = 3'd3,
    CAS_WR_WAIT = 3'd4,
    CAS_DONE    = 3'd5
  } cas_state_e;

  cas_state_e              cas_state_q;
  logic                    cas_rsp_valid_q;
  mosaic_uop_pkg::lsu_rsp_t cas_rsp_q;
  mosaic_uop_pkg::uop_id_t cas_id_q;
  logic [XLEN-1:0]         cas_addr_q;
  logic [XLEN-1:0]         cas_tval_q;
  logic [2:0]              cas_size_q;
  logic [XLEN-1:0]         cas_swap_q;
  logic [XLEN-1:0]         cas_exp_q;
  logic [XLEN-1:0]         cas_swap_hi_q;
  logic [XLEN-1:0]         cas_exp_hi_q;
  logic [XLEN-1:0]         cas_old_hi_q;
  logic                    cas_lo_match_q;
  logic                    cas_hi_beat_q;
  logic                    cas_aq_q;
  logic                    cas_rl_q;
  logic [XLEN-1:0]         cas_old_sext_q;
  logic [XLEN-1:0]         cas_new_win_q;
`ifdef MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP
  // NEGATIVE CONTROL: releases the atomic CAS lock (`cas_lock_o`) to IDLE for
  // one cycle between the compare-read and the swap-write, allowing a competing
  // agent to mutate memory in between so the stale CAS write clobbers it.
  logic                    cas_def_wr_q;
`endif

  // --------------------------------------------------- staging outputs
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

  // ------------------------------------------------ Zacas combinational logic
  logic cas_is_q_c;
  assign cas_is_q_c = cas_q_en_i && (cas_size_q == 3'b100);

  logic cas_misalign_c;
  always_comb begin
    case (cas_req_size_i)
      mosaic_pkg::SZ_BYTE: cas_misalign_c = 1'b0;
      mosaic_pkg::SZ_HALF: cas_misalign_c = cas_req_addr_i[0];
      mosaic_pkg::SZ_WORD: cas_misalign_c = |cas_req_addr_i[1:0];
      mosaic_pkg::SZ_DBL:  cas_misalign_c = |cas_req_addr_i[2:0];
      default:             cas_misalign_c = cas_q_en_i ? (|cas_req_addr_i[3:0])
                                                       : (|cas_req_addr_i[2:0]);
    endcase
  end

  logic [XLEN-1:0] cas_old_shifted_c;
  logic [XLEN-1:0] cas_old_sext_c;
  logic            cas_match_c;
  logic [XLEN-1:0] cas_new_win_c;

  assign cas_old_shifted_c = cas_mem_rsp_i.rdata >> {cas_addr_q[2:0], 3'b000};

  always_comb begin
    case (cas_size_q)
      mosaic_pkg::SZ_BYTE: begin
        cas_match_c    = (cas_old_shifted_c[7:0] == cas_exp_q[7:0]);
        cas_old_sext_c = {{56{cas_old_shifted_c[7]}}, cas_old_shifted_c[7:0]};
      end
      mosaic_pkg::SZ_HALF: begin
        cas_match_c    = (cas_old_shifted_c[15:0] == cas_exp_q[15:0]);
        cas_old_sext_c = {{48{cas_old_shifted_c[15]}}, cas_old_shifted_c[15:0]};
      end
      mosaic_pkg::SZ_WORD: begin
        cas_match_c    = (cas_old_shifted_c[31:0] == cas_exp_q[31:0]);
        cas_old_sext_c = {{32{cas_old_shifted_c[31]}}, cas_old_shifted_c[31:0]};
      end
      default: begin
        cas_match_c    = (cas_old_shifted_c == cas_exp_q);
        cas_old_sext_c = cas_old_shifted_c;
      end
    endcase
  end

  mosaic_amo_alu u_cas_alu (
      .op_i      (mosaic_uop_pkg::AMO_OP_CAS),
      .size_i    (cas_is_q_c ? mosaic_pkg::SZ_DBL : cas_size_q),
      .lane_i    (cas_addr_q[2:0]),
      .old_win_i (cas_mem_rsp_i.rdata),
      .operand_i (cas_swap_q),
      .new_win_o (cas_new_win_c),
      .cas_en_i  (1'b1),
      .cas_exp_i (cas_exp_q)
  );

`ifdef MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP
  assign cas_req_ready_o = (cas_state_q == CAS_IDLE) && !cas_rsp_valid_q && !cas_def_wr_q;
  assign cas_busy_o      = (cas_state_q != CAS_IDLE) || cas_rsp_valid_q || cas_def_wr_q;
  // Mutant: atomic lock drops whenever FSM visits CAS_IDLE between read and write!
  assign cas_lock_o      = (cas_state_q != CAS_IDLE);
`else
  assign cas_req_ready_o = (cas_state_q == CAS_IDLE) && !cas_rsp_valid_q;
  assign cas_busy_o      = (cas_state_q != CAS_IDLE) || cas_rsp_valid_q;
  assign cas_lock_o      = (cas_state_q != CAS_IDLE);
`endif
  assign cas_id_o          = cas_id_q;

  assign cas_rsp_valid_o   = cas_rsp_valid_q;
  assign cas_rsp_o         = cas_rsp_q;
  assign cas_rsp_data_hi_o = cas_old_hi_q;
  assign cas_rsp_is_q_o    = cas_is_q_c;

  assign cas_mem_req_valid_o = (cas_state_q == CAS_RD_REQ) || (cas_state_q == CAS_WR_REQ);
  assign cas_mem_rsp_ready_o = (cas_state_q == CAS_RD_WAIT) || (cas_state_q == CAS_WR_WAIT);

  always_comb begin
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

  // --------------------------------------------------------- sequential state
  always_ff @(posedge clk) begin
    if (rst) begin
      // Reset-free payload discipline (matching mosaic_lsu_endpoint / mosaic_ram):
      // only the control/valid state registers are reset; staging and CAS
      // payload registers are written before any consumer can observe them.
      valid_q         <= 1'b0;
      cas_state_q     <= CAS_IDLE;
      cas_rsp_valid_q <= 1'b0;
      cas_hi_beat_q   <= 1'b0;
`ifdef MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP
      cas_def_wr_q    <= 1'b0;
`endif
    end else begin
      // Staging record lifecycle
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

      // Zacas CAS atomic execution FSM
      if (cas_rsp_valid_q && cas_rsp_ready_i) begin
        cas_rsp_valid_q <= 1'b0;
      end

      case (cas_state_q)
        CAS_IDLE: begin
`ifdef MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP
          if (cas_def_wr_q) begin
            cas_def_wr_q <= 1'b0;
            cas_state_q  <= CAS_WR_REQ;
          end else if (cas_req_valid_i && cas_req_ready_o) begin
`else
          if (cas_req_valid_i && cas_req_ready_o) begin
`endif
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
              // amocas.q beat 0 (low 64b): latch old_lo and lo-match, then
              // always read high 64b so both old_lo & old_hi return cleanly.
              cas_old_sext_q <= cas_mem_rsp_i.rdata;
              cas_lo_match_q <= (cas_mem_rsp_i.rdata == cas_exp_q);
              cas_hi_beat_q  <= 1'b1;
              cas_state_q    <= CAS_RD_REQ;
            end else if (cas_is_q_c && cas_hi_beat_q) begin
              // amocas.q beat 1 (high 64b): compare full 128b atomically.
              cas_old_hi_q  <= cas_mem_rsp_i.rdata;
              cas_hi_beat_q <= 1'b0;
              if (cas_lo_match_q && (cas_mem_rsp_i.rdata == cas_exp_hi_q)) begin
`ifdef MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP
                cas_def_wr_q <= 1'b1;
                cas_state_q  <= CAS_IDLE;
`else
                cas_state_q  <= CAS_WR_REQ;
`endif
              end else begin
                // 128b compare miss: ZERO store beats (zero partial store leak!)
                cas_rsp_q.id    <= cas_id_q;
                cas_rsp_q.fault <= 1'b0;
                cas_rsp_q.cause <= {XLEN{1'b0}};
                cas_rsp_q.tval  <= cas_tval_q;
                cas_rsp_q.data  <= cas_old_sext_q;
                cas_rsp_valid_q <= 1'b1;
                cas_state_q     <= CAS_DONE;
              end
            end else begin
              cas_old_sext_q <= cas_old_sext_c;
              cas_new_win_q  <= cas_new_win_c;
              if (cas_match_c) begin
`ifdef MOSAIC_ZACAS_MUTANT_NONATOMIC_CMP
                cas_def_wr_q <= 1'b1;
                cas_state_q  <= CAS_IDLE;
`else
                cas_state_q  <= CAS_WR_REQ;
`endif
              end else begin
                // Compare miss: zero store leak, return sign-extended old value.
                cas_rsp_q.id    <= cas_id_q;
                cas_rsp_q.fault <= 1'b0;
                cas_rsp_q.cause <= {XLEN{1'b0}};
                cas_rsp_q.tval  <= cas_tval_q;
                cas_rsp_q.data  <= cas_old_sext_c;
                cas_rsp_valid_q <= 1'b1;
                cas_state_q     <= CAS_DONE;
              end
            end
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

endmodule

`endif  // MOSAIC_AMO_UNIT_SV_
