// SPDX-License-Identifier: Apache-2.0
// Strict AXI WRAP responder. Each of eight CPU word offsets starts cold.
module tb_w26_l2_axi_wrap #(
    parameter int unsigned WIDTH = 64,
    parameter int unsigned WAYS = 4
);
  localparam int unsigned BYTES = WIDTH / 8;
  localparam int unsigned BEATS = 64 / BYTES;
  localparam int unsigned PA_W = 32;
  bit clk, rst, a_valid, ar_ready, r_valid, r_last, d_ready;
  bit [31:0] a_addr;
  bit [WIDTH-1:0] r_data;
  bit [1:0] r_resp;
  wire [1:0] a_ready;
  wire ar_valid, r_ready, d_valid, d_denied, d_corrupt;
  wire [31:0] ar_addr;
  wire [2:0] ar_size, d_opcode;
  wire [7:0] ar_len;
  wire [1:0] ar_burst;
  wire [63:0] d_data;
  wire [511:0] d_line;
  mosaic_l2_bank #(.NUM_MASTERS(2), .NUM_SETS(16), .TAG_WAYS(4),
                   .DATA_WAYS(WAYS), .PA_W(PA_W), .AXI_DATA_W(WIDTH)) bank (
      .clk_i(clk), .rst_i(rst), .test_en_i(1'b1),
      .ras_mode_i('0), .const_lat_en_i('0), .pod_fused_en_i('0),
      .tpl64_wr_valid_i('0), .tpl512_wr_valid_i('0), .dom_flush_valid_i('0),
      .pod_mode_rebind_i('0), .barrier_req_valid_i('0), .ztso_snoop_busy_i('0),
      .tl_a_valid_i({1'b0,a_valid}), .tl_a_ready_o(a_ready), .tl_a_opcode_i(6'd4),
      .tl_a_addr_i({32'b0,a_addr}), .tl_a_size_i(6'd3), .tl_a_mask_i(16'h00ff),
      .tl_a_cas_i('0), .tl_a_dom_i('0), .tl_a_param_i('0), .tl_a_source_i('0),
      .tl_c_valid_i('0), .tl_e_valid_i('0), .tl_b_ready_i(1'b1),
      .tl_d_valid_o(d_valid), .tl_d_ready_i(d_ready), .tl_d_opcode_o(d_opcode),
      .tl_d_line_o(d_line), .tl_d_data_o(d_data), .tl_d_denied_o(d_denied), .tl_d_corrupt_o(d_corrupt),
      .axi_arvalid_o(ar_valid), .axi_arready_i(ar_ready), .axi_araddr_o(ar_addr),
      .axi_arsize_o(ar_size), .axi_arlen_o(ar_len), .axi_arburst_o(ar_burst),
      .axi_rvalid_i(r_valid), .axi_rready_o(r_ready), .axi_rdata_i(r_data),
      .axi_rlast_i(r_last), .axi_rresp_i(r_resp), .axi_bvalid_i(1'b0));

  task automatic tick();
    #1; clk = 1; #1; clk = 0; #1;
  endtask

  function automatic logic [63:0] memory_word(input logic [31:0] byte_addr);
    return (64'h7c82e6a4_d5b9f301 * (64'(byte_addr) >> 3)) ^ 64'h55aa98f6_12ed348b;
  endfunction

  initial begin
    int failures;
    failures = 0;
    for (int word = 0; word < 8; ++word) begin
      logic [31:0] base, start, expected_start, bus_addr;
      logic [511:0] expected_line;
      logic [7:0] visited;
      bit legal, okay;
      base = 32'h80001000 + 64 * word;
      a_addr = base + 8 * word;
      expected_start = a_addr & ~(BYTES - 1);
      for (int k = 0; k < 8; ++k) expected_line[64*k +: 64] = memory_word(base + 8*k);
      rst = 1; a_valid = 0; ar_ready = 0; r_valid = 0; r_last = 0; r_resp = 0; d_ready = 0;
      repeat (3) tick();
      rst = 0; a_valid = 1; #1;
      if (!a_ready[0]) $fatal(1, "cold A was not accepted");
      tick(); a_valid = 0;
      for (int i = 0; i < 16 && !ar_valid; ++i) tick();
      if (!ar_valid) $fatal(1, "no AR after cold A");
      start = ar_addr;
      legal = ar_burst == 2 && (1 << ar_size) == BYTES && (int'(ar_len) + 1) == BEATS &&
              (start % BYTES) == 0;
      repeat (2) begin
        tick();
        if (!ar_valid || ar_addr != start) $fatal(1, "unstable stalled AR");
      end
      ar_ready = 1; tick(); ar_ready = 0;
      visited = 0;
      for (int beat = 0; beat < BEATS; ++beat) begin
        // A strict slave rejects illegal WRAP addresses. Legal transfers wrap
        // at the 64-byte boundary and supply bytes from their own bus address.
        bus_addr = (start & ~32'd63) | ((start + BYTES * beat) & 32'd63);
        for (int lane = 0; lane < WIDTH / 64; ++lane) begin
          r_data[64*lane +: 64] = legal ? memory_word(bus_addr + 8*lane) : 64'hbad0bad0_bad0bad0;
          if (legal) visited[((bus_addr + 8*lane) >> 3) & 7] = 1;
        end
        r_valid = 0; tick();
        r_resp = legal ? 0 : 3; r_valid = 1; r_last = beat == BEATS - 1; #1;
        if (!r_ready) $fatal(1, "R beat was not consumed");
        tick();
      end
      r_valid = 0; r_last = 0;
      for (int i = 0; i < 32 && !d_valid; ++i) tick();
      if (!d_valid) $fatal(1, "no D after complete WRAP");
      okay = legal && start == expected_start && visited == '1 && d_opcode == 1 &&
             !d_denied && !d_corrupt && d_line == expected_line && d_data == memory_word(a_addr);
      $display("WRAP AXI%0d 4:%0d word=%0d start=%08x expected=%08x legal=%0d denied=%0d corrupt=%0d visited=%02x line=%0d data=%0d pass=%0d",
               WIDTH, WAYS, word, start, expected_start, legal, d_denied, d_corrupt, visited,
               d_line == expected_line, d_data == memory_word(a_addr), okay);
      if (!okay) ++failures;
      d_ready = 1; tick();
    end
    $display("WRAP SUMMARY passed=%0d failed=%0d", 8-failures, failures);
    $finish;
  end
endmodule
