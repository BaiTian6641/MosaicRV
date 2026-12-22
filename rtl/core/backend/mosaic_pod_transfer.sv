// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-073: Inter-pod coarse-grain task/vector packet transfer controller.
// Transfers complete cancellable task/vector packets across pods while preserving home hart
// commit/context ownership, separating data-movement latency from execution latency, handling
// destination pod refusal/timeout/lease reclamation, and returning cancellations/faults home.

module mosaic_pod_transfer #(
    parameter int unsigned XFER_CYCLES = 3,
    parameter int unsigned EXEC_CYCLES = 2,
    parameter int unsigned TIMEOUT_MAX = 12
) (
    input  logic        clk,
    input  logic        rst_n,

    // Task descriptor submission from Home Pod
    input  logic        task_valid_i,
    output logic        task_ready_o,
    input  logic [1:0]  task_home_hart_i,
    input  logic [1:0]  task_home_pod_i,
    input  logic [1:0]  task_target_pod_i,
    input  logic        task_is_single_cycle_alu_i, // Forbidden cross-pod single-cycle ALU bypass
    input  logic [7:0]  task_id_i,
    input  logic [5:0]  task_rob_idx_i,
    input  logic [63:0] task_op_a_i,
    input  logic [63:0] task_op_b_i,
    input  logic        task_inject_fault_i,

    // Target pod availability / backpressure / cancel
    input  logic        target_pod_accept_i,
    input  logic        target_pod_stall_i,
    input  logic        cancel_valid_i,
    input  logic [7:0]  cancel_task_id_i,

    // Home completion / recovery return channel
    output logic        done_valid_o,
    output logic [1:0]  done_home_hart_o,
    output logic [1:0]  done_home_pod_o,
    output logic [7:0]  done_task_id_o,
    output logic [5:0]  done_rob_idx_o,
    output logic [2:0]  done_status_o,   // 0=OK, 1=CANCELLED, 2=REMOTE_FAULT, 3=REJECTED_BYPASS, 4=TIMEOUT_RECLAIMED
    output logic [63:0] done_result_o,
    output logic [15:0] xfer_latency_cycles_o,
    output logic [15:0] exec_latency_cycles_o,
    output logic        lease_active_o
);

    localparam logic [2:0] ST_IDLE      = 3'd0;
    localparam logic [2:0] ST_XFER_OUT  = 3'd1;
    localparam logic [2:0] ST_REMOTE_EX = 3'd2;
    localparam logic [2:0] ST_XFER_BACK = 3'd3;
    localparam logic [2:0] ST_COMPLETE  = 3'd4;

    localparam logic [2:0] STATUS_OK        = 3'd0;
    localparam logic [2:0] STATUS_CANCELLED = 3'd1;
    localparam logic [2:0] STATUS_FAULT     = 3'd2;
    localparam logic [2:0] STATUS_REJECTED  = 3'd3;
    localparam logic [2:0] STATUS_TIMEOUT   = 3'd4;

    logic [2:0]  state_q;
    logic [1:0]  home_hart_q, home_pod_q, target_pod_q;
    logic [7:0]  task_id_q;
    logic [5:0]  rob_idx_q;
    logic [63:0] op_a_q, op_b_q;
    logic        fault_q;
    logic [2:0]  status_q;
    logic [7:0]  phase_cnt_q, stall_cnt_q;
    logic [15:0] xfer_lat_q, exec_lat_q;

    assign task_ready_o          = (state_q == ST_IDLE);
    assign lease_active_o        = (state_q != ST_IDLE);
    assign xfer_latency_cycles_o = xfer_lat_q;
    assign exec_latency_cycles_o = exec_lat_q;

    assign done_valid_o     = (state_q == ST_COMPLETE);
`ifdef MOSAIC_POD_XFER_MUTANT_LOSE_HOME_ID
    assign done_home_hart_o = target_pod_q;
`else
    assign done_home_hart_o = home_hart_q;
`endif
    wire _unused_target_pod = &{1'b0, target_pod_q};
    assign done_home_pod_o  = home_pod_q;
    assign done_task_id_o   = task_id_q;
    assign done_rob_idx_o   = rob_idx_q;
    assign done_status_o    = status_q;
    assign done_result_o    = (status_q == STATUS_OK) ? (op_a_q + op_b_q) : 64'd0;

`ifdef MOSAIC_POD_XFER_MUTANT_IGNORE_CANCEL
    wire cancel_hit = 1'b0;
`else
    wire cancel_hit = cancel_valid_i && (state_q != ST_IDLE) && (state_q != ST_COMPLETE) &&
                      (cancel_task_id_i == task_id_q);
`endif

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q      <= ST_IDLE;
            home_hart_q  <= 2'd0;
            home_pod_q   <= 2'd0;
            target_pod_q <= 2'd0;
            task_id_q    <= 8'd0;
            rob_idx_q    <= 6'd0;
            op_a_q       <= 64'd0;
            op_b_q       <= 64'd0;
            fault_q      <= 1'b0;
            status_q     <= STATUS_OK;
            phase_cnt_q  <= 8'd0;
            stall_cnt_q  <= 8'd0;
            xfer_lat_q   <= 16'd0;
            exec_lat_q   <= 16'd0;
        end else begin
            if (cancel_hit) begin
                status_q <= STATUS_CANCELLED;
                state_q  <= ST_COMPLETE;
            end else begin
                unique case (state_q)
                    ST_IDLE: begin
                        if (task_valid_i) begin
                            home_hart_q  <= task_home_hart_i;
                            home_pod_q   <= task_home_pod_i;
                            target_pod_q <= task_target_pod_i;
                            task_id_q    <= task_id_i;
                            rob_idx_q    <= task_rob_idx_i;
                            op_a_q       <= task_op_a_i;
                            op_b_q       <= task_op_b_i;
                            fault_q      <= task_inject_fault_i;
                            phase_cnt_q  <= 8'd1;
                            stall_cnt_q  <= 8'd0;

                            if (task_is_single_cycle_alu_i) begin
                                // Default single-cycle cross-pod ALU bypass is forbidden
                                status_q   <= STATUS_REJECTED;
                                xfer_lat_q <= 16'd0;
                                exec_lat_q <= 16'd0;
                                state_q    <= ST_COMPLETE;
                            end else if (!target_pod_accept_i) begin
                                status_q   <= STATUS_TIMEOUT;
                                xfer_lat_q <= 16'd1;
                                exec_lat_q <= 16'd0;
                                state_q    <= ST_COMPLETE;
                            end else begin
                                xfer_lat_q <= 16'd1;
                                exec_lat_q <= 16'd0;
                                state_q    <= ST_XFER_OUT;
                            end
                        end
                    end
                    ST_XFER_OUT: begin
                        xfer_lat_q <= xfer_lat_q + 16'd1;
                        if (phase_cnt_q >= 8'(XFER_CYCLES)) begin
                            phase_cnt_q <= 8'd1;
                            state_q     <= ST_REMOTE_EX;
                        end else begin
                            phase_cnt_q <= phase_cnt_q + 8'd1;
                        end
                    end
                    ST_REMOTE_EX: begin
                        if (target_pod_stall_i) begin
                            stall_cnt_q <= stall_cnt_q + 8'd1;
                            if (stall_cnt_q + 8'd1 >= 8'(TIMEOUT_MAX)) begin
                                status_q <= STATUS_TIMEOUT;
                                state_q  <= ST_COMPLETE;
                            end
                        end else begin
                            exec_lat_q <= exec_lat_q + 16'd1;
                            if (phase_cnt_q >= 8'(EXEC_CYCLES)) begin
                                phase_cnt_q <= 8'd1;
                                state_q     <= ST_XFER_BACK;
                            end else begin
                                phase_cnt_q <= phase_cnt_q + 8'd1;
                            end
                        end
                    end
                    ST_XFER_BACK: begin
                        xfer_lat_q <= xfer_lat_q + 16'd1;
                        if (phase_cnt_q >= 8'(XFER_CYCLES)) begin
                            status_q <= fault_q ? STATUS_FAULT : STATUS_OK;
                            state_q  <= ST_COMPLETE;
                        end else begin
                            phase_cnt_q <= phase_cnt_q + 8'd1;
                        end
                    end
                    ST_COMPLETE: begin
                        state_q <= ST_IDLE;
                    end
                    default: state_q <= ST_IDLE;
                endcase
            end
        end
    end

endmodule
