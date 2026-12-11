// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// rr_arbiter.sv -- QoS-Aware Round-Robin Arbiter with Anti-Starvation Aging
// & Combinational Burst Lock Support.
//
// Vendored from BaiTian6641/SoC_IPs (`common/rtl/rr_arbiter.sv`, Apache-2.0)
// with wrap-around modulo replaced by exact conditional subtraction to ensure
// zero `$mod` cells under Yosys / GW5A synthesis (`R01 == 0`, 0 latches).
// ============================================================================

`ifndef RR_ARBITER_SV_
`define RR_ARBITER_SV_

`default_nettype none

module rr_arbiter #(
    parameter int unsigned N            = 4,
    parameter bit          ENABLE_AGING = 1'b1,
    parameter int unsigned AGING_MAX    = 16,   // must be <= 255 (8-bit wait counters)
    parameter int unsigned IDX_W        = (N <= 1) ? 1 : $clog2(N)
) (
    input  logic               clk_i,
    input  logic               rst_ni,
    input  logic [N-1:0]       req_i,
    input  logic [N-1:0][3:0]  qos_i,
    input  logic               lock_i,  // Hold grant while current master locks burst
    input  logic               ack_i,   // Advance round-robin pointer on beat/txn completion
    output logic [N-1:0]       gnt_o,
    output logic [IDX_W-1:0]   idx_o,
    output logic               valid_o
);

  logic [IDX_W-1:0]  rr_ptr_q;
  logic [IDX_W-1:0]  locked_idx_q;
  logic              locked_q;
  logic [N-1:0][7:0] wait_cnt_q;

  // Filter requests to highest effective QoS tier (promoting starved waiters)
  logic [3:0]        max_qos;
  logic [N-1:0]      qos_filtered_req;
  logic [N-1:0][3:0] eff_qos;

  always_comb begin : comb_qos_filter
    max_qos = 4'd0;
    for (int i = 0; i < int'(N); i = i + 1) begin
      eff_qos[i] = (ENABLE_AGING && (wait_cnt_q[i] >= 8'(AGING_MAX))) ? 4'hF : qos_i[i];
      if (req_i[i] && (eff_qos[i] > max_qos)) begin
        max_qos = eff_qos[i];
      end
    end
    for (int i = 0; i < int'(N); i = i + 1) begin
      qos_filtered_req[i] = req_i[i] && (eff_qos[i] == max_qos);
    end
  end

  always_comb begin : comb_rr_grant
    logic [IDX_W:0]   raw_cand;
    logic [IDX_W-1:0] cand;
    gnt_o    = '0;
    idx_o    = '0;
    valid_o  = 1'b0;
    raw_cand = '0;
    cand     = '0;

    // A registered lock owns the grant until lock_i falls, even if the owner's request
    // bubbles low for a cycle (prevents stealing a locked burst).
    if (locked_q) begin
      gnt_o[locked_idx_q] = 1'b1;
      idx_o               = locked_idx_q;
      valid_o             = 1'b1;
    end else begin
      for (int offset = 0; offset < int'(N); offset = offset + 1) begin
        raw_cand = {1'b0, rr_ptr_q} + (IDX_W+1)'(offset);
        cand     = (raw_cand >= (IDX_W+1)'(N)) ? IDX_W'(raw_cand - (IDX_W+1)'(N)) : raw_cand[IDX_W-1:0];
        if (!valid_o && qos_filtered_req[cand]) begin
          gnt_o[cand] = 1'b1;
          idx_o       = cand;
          valid_o     = 1'b1;
        end
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_rr_state
    if (!rst_ni) begin
      rr_ptr_q     <= '0;
      locked_idx_q <= '0;
      locked_q     <= 1'b0;
      wait_cnt_q   <= '0;
    end else begin
      if (valid_o && lock_i) begin
        locked_q     <= 1'b1;
        locked_idx_q <= idx_o;
      end else if (!lock_i) begin
        locked_q <= 1'b0;
      end
      if (valid_o && ack_i && !lock_i) begin
        rr_ptr_q <= (idx_o == IDX_W'(N - 1)) ? '0 : (idx_o + IDX_W'(1));
      end
      for (int i = 0; i < int'(N); i = i + 1) begin
        if (!req_i[i] || (valid_o && ack_i && (idx_o == IDX_W'(i)))) begin
          wait_cnt_q[i] <= 8'd0;
        end else if (valid_o && ack_i && !lock_i && (wait_cnt_q[i] < 8'(AGING_MAX))) begin
          wait_cnt_q[i] <= wait_cnt_q[i] + 8'd1;
        end
      end
    end
  end

endmodule : rr_arbiter

`default_nettype wire
`endif // RR_ARBITER_SV_
