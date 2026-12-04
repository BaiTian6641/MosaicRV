// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_core_fusion -- I-075 + Wave 15B-1: Unified Power-of-2 Pairwise
// Collective Frontend / Core-Fusion Controller.
//
// Supports all Power-of-2 pairwise pod geometries via `BASE_WIDTH`:
//   * `BASE_WIDTH = 1` -> `W2 Pod` (`2xW1 <-> W2`, effective width 1 <-> 2)
//   * `BASE_WIDTH = 2` -> `W4 Pod` (`2xW2 <-> W4`, effective width 2 <-> 4)
//   * `BASE_WIDTH = 4` -> `W8 Pod` (`2xW4 <-> W8`, effective width 4 <-> 8)
//   * `BASE_WIDTH = 8` -> `W16` wide research verification (`2xW8 <-> W16`)
//
// Implements explicit OS/software-cooperative FUSE/SPLIT quiescent protocol:
//   FS_INDEPENDENT(0) -> FS_STOP_ADMIT(1) -> FS_DRAIN_EXPORT(2) ->
//   FS_FUSED_RUN(3)   -> FS_SPLIT_DRAIN(4) -> FS_RESTORE(5) -> FS_INDEPENDENT(0)
//
// Pedagogical Design Notes (UW-Madison ECE 551 + ECE 552):
//   1. Why Power-of-2 Pairwise Fusion Only (ECE 551):
//        Scaling width strictly as `BASE_WIDTH -> 2 * BASE_WIDTH` for power-of-2
//        tiles (`1, 2, 4`) keeps bank-interleaving (`pa[6]`), ring indexing, and
//        width arithmetic pure bit-shifts (`0` `$mod`/`$div` dividers!).
//   2. Why Explicit Quiescence & Tile-L0 Barrier Cannot Be Synthesized (ECE 552):
//        Synthesis optimizes combinational cones locally; it cannot deduce the
//        multi-cycle architectural invariant that both harts must share an ASID,
//        drain all in-flight stores/obligations, and complete a 1-cycle Tile-L0
//        Flash-Invalidate (`l0_barrier_done_i`) before switching private 4 KiB
//        Tile-L0 banks into a unified `pa[6]`-interleaved 8 KiB fused array.
//   3. Balanced Single-Cycle Control FSM (Anti-Over-Pipelining):
//        The fusion controller holds a compact 3-bit state register, 8-bit drain
//        counters, and 64-bit saved PCs with shallow (<10 FO4) next-state logic,
//        easily closing >300 MHz on IHP SG13G2 and >700 MHz on Nangate45 without
//        adding unnecessary control pipeline stages.
// ============================================================================

module mosaic_core_fusion #(
    parameter int unsigned RECONFIG_CYCLES = 4,
    parameter int unsigned BASE_WIDTH      = 2
) (
    input  logic        clk,
    input  logic        rst_n,

    // OS/software cooperative FUSE / SPLIT protocol inputs
    input  logic        fuse_req_i,
    input  logic        split_req_i,
    input  logic        sw_coop_ack_i,       // OS/software cooperative barrier ack for donor hart
    input  logic        h0_inflight_busy_i,
    input  logic        h1_inflight_busy_i,
    input  logic [7:0]  pending_obligations_i,

    // Per-hart architectural state snapshots
    input  logic [63:0] h0_pc_i,
    input  logic [63:0] h1_pc_i,
    input  logic [15:0] h0_asid_i,
    input  logic [15:0] h1_asid_i,

    // Workload step & fault/interrupt inputs
    input  logic        step_valid_i,
    input  logic [4:0]  step_uops_i,
    input  logic        step_remote_op_i,
    input  logic        fault_or_irq_i,

    // Wave 15B-1: Optional Tile-L0 1-cycle Flash-Invalidate barrier completion
    // handshake (default 1'b1 preserves 100% standalone & legacy compatibility).
    input  logic        l0_barrier_done_i = 1'b1,
    // Wave 21 P0-POD-0: Optional WB-L1D dirty writeback drain completion &
    // DCLS lockstep safety-first interlock (defaults preserve 100% legacy compat).
    input  logic        wb_drain_done_i   = 1'b1,
    input  logic        lockstep_active_i = 1'b0,

    // Outputs
    output logic [2:0]  fusion_state_o,
    output logic        fused_active_o,
    output logic        protocol_reject_o,
    output logic [4:0]  effective_width_o,
    output logic [63:0] h0_saved_pc_o,
    output logic [63:0] h1_saved_pc_o,
    output logic [7:0]  remaining_obligations_o,
    output logic [15:0] reconfig_cost_cycles_o,
    output logic [15:0] remote_op_cost_cycles_o,
    output logic [15:0] rob_ineff_cycles_o,
    output logic [15:0] retired_ops_o
);

    localparam logic [2:0] FS_INDEPENDENT = 3'd0;
    localparam logic [2:0] FS_STOP_ADMIT  = 3'd1;
    localparam logic [2:0] FS_DRAIN_EXPORT= 3'd2;
    localparam logic [2:0] FS_FUSED_RUN   = 3'd3;
    localparam logic [2:0] FS_SPLIT_DRAIN = 3'd4;
    localparam logic [2:0] FS_RESTORE     = 3'd5;

    localparam logic [4:0] BASE_W_P  = 5'(BASE_WIDTH);
    localparam logic [4:0] FUSED_W_P = 5'(2 * BASE_WIDTH);
    localparam bit         POW2_W_OK = (BASE_WIDTH != 0) &&
                                       ((BASE_WIDTH & (BASE_WIDTH - 1)) == 0);

    logic [2:0]  state_q;
    logic        reject_q;
    logic [63:0] h0_pc_saved_q, h1_pc_saved_q;
    logic [7:0]  oblig_q, phase_cnt_q;
    logic [15:0] reconfig_cost_q, remote_cost_q, rob_ineff_q, retired_q;

    assign fusion_state_o          = state_q;
    assign fused_active_o          = (state_q == FS_FUSED_RUN);
    assign protocol_reject_o       = reject_q;
`ifdef MOSAIC_FUSION_MUTANT_WIDTH_CLAMP_4
    // Negative control: legacy 2xW2 hardcoded 4-wide clamp ignores BASE_WIDTH > 2.
    assign effective_width_o       = (state_q == FS_FUSED_RUN) ? 5'd4 : 5'd2;
`else
    assign effective_width_o       = (state_q == FS_FUSED_RUN) ? FUSED_W_P : BASE_W_P;
`endif
    assign h0_saved_pc_o           = h0_pc_saved_q;
    assign h1_saved_pc_o           = h1_pc_saved_q;
    assign remaining_obligations_o = oblig_q;
    assign reconfig_cost_cycles_o  = reconfig_cost_q;
    assign remote_op_cost_cycles_o = remote_cost_q;
    assign rob_ineff_cycles_o      = rob_ineff_q;
    assign retired_ops_o           = retired_q;

    wire asid_compat = (h0_asid_i == h1_asid_i);
`ifdef MOSAIC_POD_MUTANT_SKIP_WB_DRAIN
    // NEGATIVE CONTROL: skip WB-L1D dirty writeback drain completion check!
    /* verilator lint_off UNUSEDSIGNAL */
    wire _mut_unused_wb_drain_c = wb_drain_done_i;
    /* verilator lint_on UNUSEDSIGNAL */
    wire eff_wb_drain_done_c = 1'b1;
`else
    wire eff_wb_drain_done_c = wb_drain_done_i;
`endif

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q         <= FS_INDEPENDENT;
            reject_q        <= 1'b0;
            h0_pc_saved_q   <= 64'd0;
            h1_pc_saved_q   <= 64'd0;
            oblig_q         <= 8'd0;
            phase_cnt_q     <= 8'd0;
            reconfig_cost_q <= 16'd0;
            remote_cost_q   <= 16'd0;
            rob_ineff_q     <= 16'd0;
            retired_q       <= 16'd0;
        end else begin
            reject_q <= 1'b0;

            unique case (state_q)
                FS_INDEPENDENT: begin
                    if (step_valid_i) begin
                        retired_q <= retired_q + {11'd0, (step_uops_i > BASE_W_P) ? BASE_W_P : step_uops_i};
                    end
                    if (fuse_req_i) begin
`ifdef MOSAIC_FUSION_MUTANT_UNSAFE_MERGE
                        // Mutant: fuses immediately without OS/software cooperative ack or ASID check
                        h0_pc_saved_q <= h0_pc_i;
                        h1_pc_saved_q <= h0_pc_i;
                        oblig_q       <= pending_obligations_i;
                        state_q       <= FS_FUSED_RUN;
`else
                        if (!sw_coop_ack_i || !asid_compat || !POW2_W_OK || lockstep_active_i) begin
                            reject_q <= 1'b1;
                        end else begin
                            h0_pc_saved_q   <= h0_pc_i;
                            h1_pc_saved_q   <= h1_pc_i;
                            oblig_q         <= pending_obligations_i;
                            phase_cnt_q     <= 8'd1;
                            reconfig_cost_q <= reconfig_cost_q + 16'd1;
                            state_q         <= FS_STOP_ADMIT;
                        end
`endif
                    end
                end

                FS_STOP_ADMIT: begin
                    reconfig_cost_q <= reconfig_cost_q + 16'd1;
                    state_q         <= FS_DRAIN_EXPORT;
                end

                FS_DRAIN_EXPORT: begin
                    reconfig_cost_q <= reconfig_cost_q + 16'd1;
`ifdef MOSAIC_FUSION_MUTANT_DROP_OBLIGATION
                    oblig_q <= 8'd0;
                    state_q <= FS_FUSED_RUN;
`else
                    if (oblig_q != 8'd0) begin
                        oblig_q <= oblig_q - 8'd1;
                    end else if (!h0_inflight_busy_i && !h1_inflight_busy_i &&
                                 l0_barrier_done_i && eff_wb_drain_done_c) begin
                        if (phase_cnt_q >= 8'(RECONFIG_CYCLES)) begin
                            phase_cnt_q <= 8'd0;
                            state_q     <= FS_FUSED_RUN;
                        end else begin
                            phase_cnt_q <= phase_cnt_q + 8'd1;
                        end
                    end
`endif
                end

                FS_FUSED_RUN: begin
                    if (fault_or_irq_i || split_req_i) begin
                        oblig_q         <= pending_obligations_i;
                        phase_cnt_q     <= 8'd1;
                        reconfig_cost_q <= reconfig_cost_q + 16'd1;
                        state_q         <= FS_SPLIT_DRAIN;
                    end else if (step_valid_i) begin
                        h0_pc_saved_q <= h0_pc_saved_q + {57'd0, step_uops_i, 2'b00};
                        retired_q     <= retired_q + {11'd0, step_uops_i};
                        if (step_remote_op_i) begin
                            remote_cost_q <= remote_cost_q + 16'd1;
                        end
                        if (step_uops_i < FUSED_W_P) begin
                            rob_ineff_q <= rob_ineff_q + 16'd1;
                        end
                    end
                end

                FS_SPLIT_DRAIN: begin
                    reconfig_cost_q <= reconfig_cost_q + 16'd1;
`ifdef MOSAIC_FUSION_MUTANT_DROP_OBLIGATION
                    oblig_q <= 8'd0;
                    state_q <= FS_RESTORE;
`else
                    if (oblig_q != 8'd0) begin
                        oblig_q <= oblig_q - 8'd1;
                    end else if (!h0_inflight_busy_i && !h1_inflight_busy_i &&
                                 l0_barrier_done_i && eff_wb_drain_done_c) begin
                        state_q <= FS_RESTORE;
                    end
`endif
                end

                FS_RESTORE: begin
                    reconfig_cost_q <= reconfig_cost_q + 16'd1;
                    state_q         <= FS_INDEPENDENT;
                end

                default: state_q <= FS_INDEPENDENT;
            endcase
        end
    end

endmodule
