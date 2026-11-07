// SPDX-License-Identifier: Apache-2.0
// MosaicRV — I-072: Intra-pod hierarchical tree switch network (2/4/8 slices).
// Provides local switch + pod uplink routing, independent virtual channels (VC0=REQ, VC1=RESP,
// VC2=CANCEL) so responses never deadlock behind stalled requests, per-VC credit pools, bounded
// hop depth, and configurable pipeline stage cuts without global combinational ready loops.

module mosaic_pod_network #(
    parameter int unsigned NUM_SLICES   = 8,
    parameter int unsigned INIT_CREDITS = 4,
    parameter int unsigned EXTRA_PIPE   = 0
) (
    input  logic        clk,
    input  logic        rst_n,

    // Request VC0 injection
    input  logic        req_valid_i,
    output logic        req_ready_o,
    input  logic [2:0]  req_src_slice_i,
    input  logic [2:0]  req_dst_slice_i,
    input  logic [7:0]  req_tag_i,
    input  logic [63:0] req_payload_i,

    // Downstream request sink backpressure
    input  logic        req_sink_ready_i,
    output logic        req_out_valid_o,
    output logic [2:0]  req_out_src_o,
    output logic [2:0]  req_out_dst_o,
    output logic [2:0]  req_out_hops_o,
    output logic [7:0]  req_out_tag_o,
    output logic [63:0] req_out_payload_o,

    // Response VC1 injection (independent virtual channel from REQ)
    input  logic        resp_valid_i,
    output logic        resp_ready_o,
    input  logic [2:0]  resp_src_slice_i,
    input  logic [2:0]  resp_dst_slice_i,
    input  logic [7:0]  resp_tag_i,
    input  logic [63:0] resp_payload_i,

    input  logic        resp_sink_ready_i,
    output logic        resp_out_valid_o,
    output logic [2:0]  resp_out_src_o,
    output logic [2:0]  resp_out_dst_o,
    output logic [2:0]  resp_out_hops_o,
    output logic [7:0]  resp_out_tag_o,
    output logic [63:0] resp_out_payload_o,

    // Cancel VC2 injection
    input  logic        cancel_valid_i,
    input  logic [7:0]  cancel_tag_i,

    // Credit and telemetry outputs
    output logic [3:0]  req_credits_o,
    output logic [3:0]  resp_credits_o,
    output logic [15:0] local_hops_count_o,
    output logic [15:0] pod_uplink_count_o
);

    // Hierarchical hop calculator:
    // Same slice = 1 hop; same local pair (src[2:1]==dst[2:1]) = 2 hops (local switch);
    // same quad (src[2]==dst[2]) = 3 hops (mid tree); cross-quad pod uplink = 4 hops (+EXTRA_PIPE).
    function automatic logic [2:0] calc_hops(
        input logic [2:0] src,
        input logic [2:0] dst
    );
        logic [2:0] base_hops;
        if (src == dst) begin
            base_hops = 3'd1;
        end else if (src[2:1] == dst[2:1]) begin
            base_hops = 3'd2;
        end else if (src[2] == dst[2]) begin
            base_hops = 3'd3;
        end else begin
            base_hops = 3'd4;
        end
        return base_hops + 3'(EXTRA_PIPE);
    endfunction

    logic [3:0]  req_credits_q, resp_credits_q;
    logic [15:0] local_cnt_q, uplink_cnt_q;

    // 2-entry skid/pipeline queue for VC0 (REQ) and VC1 (RESP)
    logic        req_q_valid;
    logic [2:0]  req_q_src, req_q_dst, req_q_hops;
    logic [7:0]  req_q_tag;
    logic [63:0] req_q_payload;

    logic        resp_q_valid;
    logic [2:0]  resp_q_src, resp_q_dst, resp_q_hops;
    logic [7:0]  resp_q_tag;
    logic [63:0] resp_q_payload;

    // Extra pipeline stage when EXTRA_PIPE > 0
    logic        req_p_valid, resp_p_valid;
    logic [2:0]  req_p_src, req_p_dst, req_p_hops;
    logic [7:0]  req_p_tag;
    logic [63:0] req_p_payload;
    logic [2:0]  resp_p_src, resp_p_dst, resp_p_hops;
    logic [7:0]  resp_p_tag;
    logic [63:0] resp_p_payload;

    wire _unused_num_slices = (NUM_SLICES == 0);

`ifdef MOSAIC_POD_NET_MUTANT_SHARED_VC_DEADLOCK
    // Mutant: couples RESP VC1 readiness to REQ VC0 sink readiness, causing protocol deadlock
    assign req_ready_o  = (req_credits_q != 4'd0) && (!req_q_valid || req_sink_ready_i);
    assign resp_ready_o = (resp_credits_q != 4'd0) && req_sink_ready_i && (!resp_q_valid || resp_sink_ready_i);
`else
    assign req_ready_o  = (req_credits_q != 4'd0) && (!req_q_valid || req_sink_ready_i);
    assign resp_ready_o = (resp_credits_q != 4'd0) && (!resp_q_valid || resp_sink_ready_i);
`endif

    generate
        if (EXTRA_PIPE > 0) begin : gen_extra_pipe
            assign req_out_valid_o    = req_p_valid;
            assign req_out_src_o      = req_p_src;
            assign req_out_dst_o      = req_p_dst;
            assign req_out_hops_o     = req_p_hops;
            assign req_out_tag_o      = req_p_tag;
            assign req_out_payload_o  = req_p_payload;

            assign resp_out_valid_o   = resp_p_valid;
            assign resp_out_src_o     = resp_p_src;
            assign resp_out_dst_o     = resp_p_dst;
            assign resp_out_hops_o    = resp_p_hops;
            assign resp_out_tag_o     = resp_p_tag;
            assign resp_out_payload_o = resp_p_payload;
        end else begin : gen_direct_pipe
            assign req_out_valid_o    = req_q_valid;
            assign req_out_src_o      = req_q_src;
            assign req_out_dst_o      = req_q_dst;
            assign req_out_hops_o     = req_q_hops;
            assign req_out_tag_o      = req_q_tag;
            assign req_out_payload_o  = req_q_payload;

            assign resp_out_valid_o   = resp_q_valid;
            assign resp_out_src_o     = resp_q_src;
            assign resp_out_dst_o     = resp_q_dst;
            assign resp_out_hops_o    = resp_q_hops;
            assign resp_out_tag_o     = resp_q_tag;
            assign resp_out_payload_o = resp_q_payload;

            wire _unused_p = req_p_valid ^ resp_p_valid ^ (^req_p_src) ^ (^req_p_dst) ^
                             (^req_p_hops) ^ (^req_p_tag) ^ (^req_p_payload) ^
                             (^resp_p_src) ^ (^resp_p_dst) ^ (^resp_p_hops) ^
                             (^resp_p_tag) ^ (^resp_p_payload);
        end
    endgenerate

    assign req_credits_o      = req_credits_q;
    assign resp_credits_o     = resp_credits_q;
    assign local_hops_count_o = local_cnt_q;
    assign pod_uplink_count_o = uplink_cnt_q;

    wire req_accept  = req_valid_i && req_ready_o;
    wire req_consume = req_out_valid_o && req_sink_ready_i;
    wire req_killed  = cancel_valid_i && req_q_valid && (req_q_tag == cancel_tag_i);

    wire resp_accept  = resp_valid_i && resp_ready_o;
`ifdef MOSAIC_POD_NET_MUTANT_SHARED_VC_DEADLOCK
    wire resp_consume = resp_out_valid_o && resp_sink_ready_i && req_sink_ready_i;
`else
    wire resp_consume = resp_out_valid_o && resp_sink_ready_i;
`endif

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            req_credits_q  <= 4'(INIT_CREDITS);
            resp_credits_q <= 4'(INIT_CREDITS);
            local_cnt_q    <= 16'd0;
            uplink_cnt_q   <= 16'd0;

            req_q_valid    <= 1'b0;
            req_q_src      <= 3'd0;
            req_q_dst      <= 3'd0;
            req_q_hops     <= 3'd0;
            req_q_tag      <= 8'd0;
            req_q_payload  <= 64'd0;

            resp_q_valid   <= 1'b0;
            resp_q_src     <= 3'd0;
            resp_q_dst     <= 3'd0;
            resp_q_hops    <= 3'd0;
            resp_q_tag     <= 8'd0;
            resp_q_payload <= 64'd0;

            req_p_valid    <= 1'b0;
            req_p_src      <= 3'd0;
            req_p_dst      <= 3'd0;
            req_p_hops     <= 3'd0;
            req_p_tag      <= 8'd0;
            req_p_payload  <= 64'd0;

            resp_p_valid   <= 1'b0;
            resp_p_src     <= 3'd0;
            resp_p_dst     <= 3'd0;
            resp_p_hops    <= 3'd0;
            resp_p_tag     <= 8'd0;
            resp_p_payload <= 64'd0;
        end else begin
            // Credit accounting for REQ VC0
`ifdef MOSAIC_POD_NET_MUTANT_CREDIT_DROP
            if (req_accept && !req_consume) begin
                req_credits_q <= req_credits_q - 4'd1;
            end
`else
            if (req_killed) begin
                req_credits_q <= req_credits_q + (req_accept ? 4'd0 : 4'd1);
            end else if (req_accept && !req_consume) begin
                req_credits_q <= req_credits_q - 4'd1;
            end else if (!req_accept && req_consume) begin
                req_credits_q <= req_credits_q + 4'd1;
            end
`endif

            // Credit accounting for RESP VC1
            if (resp_accept && !resp_consume) begin
                resp_credits_q <= resp_credits_q - 4'd1;
            end else if (!resp_accept && resp_consume) begin
                resp_credits_q <= resp_credits_q + 4'd1;
            end

            // Hop classification counters
            if (req_accept) begin
                if (req_src_slice_i[2:1] == req_dst_slice_i[2:1]) begin
                    local_cnt_q <= local_cnt_q + 16'd1;
                end else begin
                    uplink_cnt_q <= uplink_cnt_q + 16'd1;
                end
            end

            // REQ stage 0 -> stage 1
            if (EXTRA_PIPE > 0) begin
                if (req_p_valid && req_sink_ready_i && !req_q_valid && !req_accept) begin
                    req_p_valid <= 1'b0;
                end else if (!req_p_valid || req_sink_ready_i) begin
                    req_p_valid   <= req_q_valid && !req_killed;
                    req_p_src     <= req_q_src;
                    req_p_dst     <= req_q_dst;
                    req_p_hops    <= req_q_hops;
                    req_p_tag     <= req_q_tag;
                    req_p_payload <= req_q_payload;
                end
            end

            if (req_killed) begin
                req_q_valid <= 1'b0;
            end else if (req_accept) begin
                req_q_valid   <= 1'b1;
                req_q_src     <= req_src_slice_i;
                req_q_dst     <= req_dst_slice_i;
                req_q_hops    <= calc_hops(req_src_slice_i, req_dst_slice_i);
                req_q_tag     <= req_tag_i;
                req_q_payload <= req_payload_i;
            end else if ((EXTRA_PIPE > 0) ? (!req_p_valid || req_sink_ready_i) : req_sink_ready_i) begin
                req_q_valid <= 1'b0;
            end

            // RESP stage 0 -> stage 1
            if (EXTRA_PIPE > 0) begin
                if (!resp_p_valid || resp_consume) begin
                    resp_p_valid   <= resp_q_valid;
                    resp_p_src     <= resp_q_src;
                    resp_p_dst     <= resp_q_dst;
                    resp_p_hops    <= resp_q_hops;
                    resp_p_tag     <= resp_q_tag;
                    resp_p_payload <= resp_q_payload;
                end
            end

            if (resp_accept) begin
                resp_q_valid   <= 1'b1;
                resp_q_src     <= resp_src_slice_i;
                resp_q_dst     <= resp_dst_slice_i;
                resp_q_hops    <= calc_hops(resp_src_slice_i, resp_dst_slice_i);
                resp_q_tag     <= resp_tag_i;
                resp_q_payload <= resp_payload_i;
            end else if ((EXTRA_PIPE > 0) ? (!resp_p_valid || resp_consume) : resp_consume) begin
                resp_q_valid <= 1'b0;
            end
        end
    end

endmodule
