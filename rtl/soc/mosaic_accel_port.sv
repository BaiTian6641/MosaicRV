// SPDX-License-Identifier: Apache-2.0
// MosaicRV / LoomRV -- Heterogeneous Accelerator Command, Ownership,
// Quiescent Cluster Reshape, and Coherent DMA Port (`mosaic_accel_port`).
//
// Bridges MosaicRV scalar/cluster control with external LoomRV accelerators
// (NPU, openTPU, Vortex GPGPU, 2D GDMA):
//   1. Command Ownership & Ticket Guard: admits commands only when
//      `cmd_hart_i == owner_hart_q && cmd_epoch_i == owner_epoch_q &&
//      active_tickets_q < eff_max_credits && !reshape_blocking`, forwards
//      `EXTERNAL_ATOMICS` (`ext_cmd_amo_o`), rejects wrong-hart/stale-epoch
//      commands, and retires tickets strictly by matching `{epoch, ticket}`.
//   2. Quiescent Cluster Reshape FSM:
//      RS_IDLE -> RS_DRAIN -> RS_EXPORT -> RS_SCRUB -> RS_IMPORT -> RS_INSTALL -> RS_IDLE
//      blocks admission during drain until `active_tickets_q == 0`, runs
//      export/scrub/import barriers, and atomically installs new owner hart,
//      target mask, incremented epoch, and `reshape_gen_o`.
//   3. Coherent External DMA Hook: translates external DMA writes into
//      `OP_DMA_WRITE` (`3'd3`) requests for `rtl/core/lsu_cache/mosaic_coherence_dir.sv`.

`default_nettype none
`resetall

module mosaic_accel_port #(
  parameter int unsigned HART_W      = 2,
  parameter int unsigned EPOCH_W     = 16,
  parameter int unsigned MAX_CREDITS = 8,
  parameter int unsigned TARGET_W    = 4,
  parameter int unsigned OPCODE_W    = 8,
  parameter int unsigned ADDR_WIDTH  = 64,
  parameter int unsigned DATA_WIDTH  = 64
) (
  input  logic                  clk,
  input  logic                  rst_n,

  // Runtime credit ceiling (clamped internally to <= MAX_CREDITS)
  input  logic [((MAX_CREDITS > 0) ? $clog2(MAX_CREDITS + 1) : 1)-1:0] max_credits_i,

  // Core / hart command dispatch interface
  input  logic                  cmd_valid_i,
  output logic                  cmd_ready_o,
  input  logic [HART_W-1:0]     cmd_hart_i,
  input  logic [EPOCH_W-1:0]    cmd_epoch_i,
  input  logic [OPCODE_W-1:0]   cmd_opcode_i,
  input  logic                  cmd_ext_amo_i,
  input  logic [ADDR_WIDTH-1:0] cmd_addr_i,
  input  logic [DATA_WIDTH-1:0] cmd_arg_i,
  output logic                  cmd_reject_o,

  // External accelerator command port
  output logic                  ext_cmd_valid_o,
  input  logic                  ext_cmd_ready_i,
  output logic [HART_W-1:0]     ext_cmd_hart_o,
  output logic [EPOCH_W-1:0]    ext_cmd_epoch_o,
  output logic [((MAX_CREDITS > 1) ? $clog2(MAX_CREDITS) : 1)-1:0] ext_cmd_ticket_o,
  output logic [OPCODE_W-1:0]   ext_cmd_opcode_o,
  output logic                  ext_cmd_amo_o,
  output logic [ADDR_WIDTH-1:0] ext_cmd_addr_o,
  output logic [DATA_WIDTH-1:0] ext_cmd_arg_o,

  // Accelerator completion channel
  input  logic                  done_valid_i,
  output logic                  done_ready_o,
  input  logic [EPOCH_W-1:0]    done_epoch_i,
  input  logic [((MAX_CREDITS > 1) ? $clog2(MAX_CREDITS) : 1)-1:0] done_ticket_i,

  // Quiescent Cluster Reshape interface
  input  logic                  reshape_req_i,
  output logic                  reshape_ready_o,
  input  logic [HART_W-1:0]     reshape_new_hart_i,
  input  logic [TARGET_W-1:0]   reshape_target_mask_i,
  output logic                  reshape_export_req_o,
  input  logic                  reshape_export_ack_i,
  output logic                  reshape_scrub_req_o,
  input  logic                  reshape_scrub_ack_i,
  output logic                  reshape_import_req_o,
  input  logic                  reshape_import_ack_i,
  output logic [2:0]            reshape_state_o,
  output logic [31:0]           reshape_gen_o,
  output logic [TARGET_W-1:0]   reshape_active_mask_o,
  output logic                  reshape_done_o,

  // Coherent External DMA write ingress -> mosaic_coherence_dir OP_DMA_WRITE
  input  logic                  dma_wr_valid_i,
  output logic                  dma_wr_ready_o,
  input  logic [ADDR_WIDTH-1:0] dma_wr_addr_i,
  input  logic [DATA_WIDTH-1:0] dma_wr_data_i,
  input  logic [7:0]            dma_wr_wstrb_i,
  output logic                  dma_wr_ack_o,

  output logic                  coh_req_valid_o,
  input  logic                  coh_req_ready_i,
  output logic                  coh_req_hart_o,
  output logic [2:0]            coh_req_op_o,
  output logic [ADDR_WIDTH-1:0] coh_req_addr_o,
  output logic [DATA_WIDTH-1:0] coh_req_wdata_o,
  output logic [7:0]            coh_req_wstrb_o,
  input  logic                  coh_resp_valid_i,

  // Ownership and observability outputs
  output logic [HART_W-1:0]     owner_hart_o,
  output logic [EPOCH_W-1:0]    owner_epoch_o,
  output logic [((MAX_CREDITS > 0) ? $clog2(MAX_CREDITS + 1) : 1)-1:0] active_tickets_o,
  output logic [31:0]           cmd_accept_ctr_o,
  output logic [31:0]           reject_epoch_ctr_o,
  output logic [31:0]           stale_done_ctr_o,
  output logic [31:0]           dma_wr_ctr_o
);

  localparam int unsigned CREDIT_W = (MAX_CREDITS > 0) ? $clog2(MAX_CREDITS + 1) : 1;
  localparam int unsigned TICKET_W = (MAX_CREDITS > 1) ? $clog2(MAX_CREDITS) : 1;

  localparam logic [2:0] RS_IDLE    = 3'd0;
  localparam logic [2:0] RS_DRAIN   = 3'd1;
  localparam logic [2:0] RS_EXPORT  = 3'd2;
  localparam logic [2:0] RS_SCRUB   = 3'd3;
  localparam logic [2:0] RS_IMPORT  = 3'd4;
  localparam logic [2:0] RS_INSTALL = 3'd5;

  localparam logic [2:0] COH_OP_DMA_WRITE = 3'd3;

  // Elaboration geometry checks
  if (MAX_CREDITS < 1) begin : g_bad_credits
    mosaic_accel_port_invalid_credits u_bad_credits ();
  end

  // Ownership, credit, and ticket state
  logic [HART_W-1:0]   owner_hart_q;
  logic [EPOCH_W-1:0]  owner_epoch_q;
  logic [CREDIT_W-1:0] active_tickets_q;
  logic [MAX_CREDITS-1:0] ticket_busy_q;
  logic                ext_stalled_q;
  logic                cmd_reject_q;

  // Reshape FSM state
  logic [2:0]          reshape_state_q;
  logic [HART_W-1:0]   pending_hart_q;
  logic [TARGET_W-1:0] pending_mask_q;
  logic [TARGET_W-1:0] active_mask_q;
  logic [31:0]         reshape_gen_q;
  logic                reshape_done_q;

  // Counters
  logic [31:0]         cmd_accept_ctr_q;
  logic [31:0]         reject_epoch_ctr_q;
  logic [31:0]         stale_done_ctr_q;
  logic [31:0]         dma_wr_ctr_q;

  // Combinational guard & ticket allocation/retirement signals
  logic [CREDIT_W-1:0] eff_max_credits_c;
  logic                reshape_blocking_c;
  logic                hart_ok_c;
  logic                epoch_ok_c;
  logic                slot_found_c;
  logic [TICKET_W-1:0] alloc_slot_c;
  logic                dispatch_ok_c;
  logic                reject_c;
  logic                alloc_fire_c;
  logic                done_match_c;
  logic [TICKET_W-1:0] done_slot_c;
  logic                done_fire_c;
  logic                drain_ready_c;

  always_comb begin : comb_accel_guard
    eff_max_credits_c = (max_credits_i > MAX_CREDITS[CREDIT_W-1:0])
                      ? MAX_CREDITS[CREDIT_W-1:0]
                      : max_credits_i;

    reshape_blocking_c = (reshape_state_q != RS_IDLE) || (reshape_req_i && !ext_stalled_q);
    hart_ok_c          = (cmd_hart_i == owner_hart_q);

`ifdef MOSAIC_ACCEL_MUTANT_STALE_EPOCH
    epoch_ok_c         = (cmd_epoch_i == owner_epoch_q) || 1'b1;
`else
    epoch_ok_c         = (cmd_epoch_i == owner_epoch_q);
`endif

    slot_found_c = 1'b0;
    alloc_slot_c = {TICKET_W{1'b0}};
    for (int unsigned i = 0; i < MAX_CREDITS; i++) begin
      if (!slot_found_c && !ticket_busy_q[i]) begin
        slot_found_c = 1'b1;
        alloc_slot_c = i[TICKET_W-1:0];
      end
    end

    dispatch_ok_c = hart_ok_c && epoch_ok_c &&
                    (active_tickets_q < eff_max_credits_c) &&
                    !reshape_blocking_c && slot_found_c;

    reject_c      = cmd_valid_i && (!hart_ok_c || !epoch_ok_c);

    ext_cmd_valid_o  = cmd_valid_i && dispatch_ok_c;
    cmd_ready_o      = reject_c || (dispatch_ok_c && ext_cmd_ready_i);
    alloc_fire_c     = ext_cmd_valid_o && ext_cmd_ready_i;

    // Match incoming completion against live epoch and active ticket bitmap
    done_match_c = 1'b0;
    done_slot_c  = {TICKET_W{1'b0}};
    for (int unsigned i = 0; i < MAX_CREDITS; i++) begin
      if ((done_ticket_i == i[TICKET_W-1:0]) && ticket_busy_q[i]) begin
        done_match_c = 1'b1;
        done_slot_c  = i[TICKET_W-1:0];
      end
    end
    done_fire_c = done_valid_i && (done_epoch_i == owner_epoch_q) && done_match_c &&
                  (active_tickets_q != {CREDIT_W{1'b0}});

`ifdef MOSAIC_ACCEL_MUTANT_CREDIT_LEAK
    drain_ready_c = 1'b1;
`else
    drain_ready_c = (active_tickets_q == {CREDIT_W{1'b0}});
`endif
  end

  // Accelerator dispatch outputs
  assign ext_cmd_hart_o   = owner_hart_q;
  assign ext_cmd_epoch_o  = owner_epoch_q;
  assign ext_cmd_ticket_o = alloc_slot_c;
  assign ext_cmd_opcode_o = cmd_opcode_i;
  assign ext_cmd_amo_o    = cmd_ext_amo_i;
  assign ext_cmd_addr_o   = cmd_addr_i;
  assign ext_cmd_arg_o    = cmd_arg_i;
  assign cmd_reject_o     = cmd_reject_q;
  assign done_ready_o     = 1'b1;

  // Reshape FSM outputs
  assign reshape_ready_o       = (reshape_state_q == RS_IDLE) && !ext_stalled_q;
  assign reshape_export_req_o  = (reshape_state_q == RS_EXPORT);
  assign reshape_scrub_req_o   = (reshape_state_q == RS_SCRUB);
  assign reshape_import_req_o  = (reshape_state_q == RS_IMPORT);
  assign reshape_state_o       = reshape_state_q;
  assign reshape_gen_o         = reshape_gen_q;
  assign reshape_active_mask_o = active_mask_q;
  assign reshape_done_o        = reshape_done_q;

  // Coherent External DMA write translation (OP_DMA_WRITE = 3'd3)
  assign coh_req_valid_o = dma_wr_valid_i;
  assign dma_wr_ready_o  = coh_req_ready_i;
  assign coh_req_hart_o  = owner_hart_q[0];
  assign coh_req_op_o    = COH_OP_DMA_WRITE;
  assign coh_req_addr_o  = dma_wr_addr_i;
  assign coh_req_wdata_o = dma_wr_data_i;
  assign coh_req_wstrb_o = dma_wr_wstrb_i;
  assign dma_wr_ack_o    = coh_resp_valid_i;

  // Status & counters
  assign owner_hart_o       = owner_hart_q;
  assign owner_epoch_o      = owner_epoch_q;
  assign active_tickets_o   = active_tickets_q;
  assign cmd_accept_ctr_o   = cmd_accept_ctr_q;
  assign reject_epoch_ctr_o = reject_epoch_ctr_q;
  assign stale_done_ctr_o   = stale_done_ctr_q;
  assign dma_wr_ctr_o       = dma_wr_ctr_q;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      owner_hart_q       <= {HART_W{1'b0}};
      owner_epoch_q      <= {EPOCH_W{1'b0}};
      active_tickets_q   <= {CREDIT_W{1'b0}};
      ticket_busy_q      <= {MAX_CREDITS{1'b0}};
      ext_stalled_q      <= 1'b0;
      cmd_reject_q       <= 1'b0;
      reshape_state_q    <= RS_IDLE;
      pending_hart_q     <= {HART_W{1'b0}};
      pending_mask_q     <= {TARGET_W{1'b0}};
      active_mask_q      <= {TARGET_W{1'b0}};
      reshape_gen_q      <= 32'd0;
      reshape_done_q     <= 1'b0;
      cmd_accept_ctr_q   <= 32'd0;
      reject_epoch_ctr_q <= 32'd0;
      stale_done_ctr_q   <= 32'd0;
      dma_wr_ctr_q       <= 32'd0;
    end else begin
      ext_stalled_q  <= ext_cmd_valid_o && !ext_cmd_ready_i;
      cmd_reject_q   <= reject_c;
      reshape_done_q <= 1'b0;

      if (reject_c) begin
        reject_epoch_ctr_q <= reject_epoch_ctr_q + 32'd1;
      end

      if (alloc_fire_c) begin
        ticket_busy_q[alloc_slot_c] <= 1'b1;
        cmd_accept_ctr_q            <= cmd_accept_ctr_q + 32'd1;
      end

      if (done_valid_i) begin
        if (done_fire_c) begin
`ifdef MOSAIC_ACCEL_MUTANT_CREDIT_LEAK
          ticket_busy_q[done_slot_c] <= ticket_busy_q[done_slot_c];
`else
          ticket_busy_q[done_slot_c] <= 1'b0;
`endif
        end else begin
          stale_done_ctr_q <= stale_done_ctr_q + 32'd1;
        end
      end

      // Exact credit accounting without underflow or double-count
`ifdef MOSAIC_ACCEL_MUTANT_CREDIT_LEAK
      if (alloc_fire_c) begin
        active_tickets_q <= active_tickets_q + {{(CREDIT_W-1){1'b0}}, 1'b1};
      end
`else
      if (alloc_fire_c && !done_fire_c) begin
        active_tickets_q <= active_tickets_q + {{(CREDIT_W-1){1'b0}}, 1'b1};
      end else if (!alloc_fire_c && done_fire_c) begin
        active_tickets_q <= active_tickets_q - {{(CREDIT_W-1){1'b0}}, 1'b1};
      end
`endif

      if (coh_req_valid_o && coh_req_ready_i) begin
        dma_wr_ctr_q <= dma_wr_ctr_q + 32'd1;
      end

      // Quiescent Cluster Reshape FSM
      case (reshape_state_q)
        RS_IDLE: begin
          if (reshape_req_i && !ext_stalled_q) begin
            pending_hart_q  <= reshape_new_hart_i;
            pending_mask_q  <= reshape_target_mask_i;
            reshape_state_q <= RS_DRAIN;
          end
        end

        RS_DRAIN: begin
          if (drain_ready_c) begin
            reshape_state_q <= RS_EXPORT;
          end
        end

        RS_EXPORT: begin
          if (reshape_export_ack_i) begin
            reshape_state_q <= RS_SCRUB;
          end
        end

        RS_SCRUB: begin
          if (reshape_scrub_ack_i) begin
            reshape_state_q <= RS_IMPORT;
          end
        end

        RS_IMPORT: begin
          if (reshape_import_ack_i) begin
            reshape_state_q <= RS_INSTALL;
          end
        end

        RS_INSTALL: begin
          owner_hart_q    <= pending_hart_q;
          owner_epoch_q   <= owner_epoch_q + {{(EPOCH_W-1){1'b0}}, 1'b1};
          active_mask_q   <= pending_mask_q;
          reshape_gen_q   <= reshape_gen_q + 32'd1;
          reshape_done_q  <= 1'b1;
          reshape_state_q <= RS_IDLE;
        end

        default: begin
          reshape_state_q <= RS_IDLE;
        end
      endcase
    end
  end

endmodule

`resetall
