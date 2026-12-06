// SPDX-License-Identifier: Apache-2.0
// W4 queue parameters, two serialized accepted I-cache beats, zero backpressure.
// FD case uses the actual lowered benchmark CAM row; all immediate bytes vary.
module fetch_boundary(input wire clk,
    input wire [127:0] payload, input wire [3:0] short_length, input wire pg16k, input wire guest_page_fault);
    `include "wasm_image.svh"
    reg [3:0] phase = 0;
    always @(posedge clk) if (phase != 0) assume($stable({payload, short_length, pg16k, guest_page_fault}));
    always @(posedge clk) if (phase < 12) phase <= phase + 1'b1;
`ifdef TAIL
    wire [63:0] start_pc = pg16k ? 64'h3fff : 64'h0fff;
    wire [63:0] data = 64'h4100000000000000;  // only last byte of first beat valid
    wire second_fault = phase == 5;
`else
    wire [63:0] start_pc = 64'h1ff0;
    wire [63:0] data = phase == 3 ? {payload[63:16], 16'h0cfd} : payload[127:64];
    wire second_fault = 1'b0;
`endif
    wire [4:0] cause = guest_page_fault ? 5'd20 : 5'd12;
    wire req, win, exec_ok, tail_fault, win_fault;
    wire [63:0] req_va, pc, fault_addr;
    wire [4:0] have, fault_cause;
    wire [127:0] window;
    wire accepted, rejected, ready;
    wire [4:0] accepted_len;
    wire [3:0] consume_length;
    wire consume;
`ifdef SHORT
    assign consume_length = short_length;
    assign consume = phase == 9 && short_length != 0;
`else
    // Same truncation as u_cvm_fetch.consume_len_i in mosaic_core.
    assign consume_length = accepted_len[3:0];
    assign consume = accepted;
`endif
    mosaic_chimera_vm_fetch #(.BEAT_BYTES(8), .QUEUE_BYTES(32)) fetch (
        .clk_i(clk), .rst_n_i(phase != 0), .mode_key_i(8'd1), .pg16k_en_i(pg16k),
        .redirect_valid_i(phase == 1), .redirect_pc_i(start_pc),
        .l1i_req_valid_o(req), .l1i_req_va_o(req_va), .l1i_req_ready_i(phase == 2 || phase == 4),
        .rsp_valid_i(phase == 3 || phase == 5), .rsp_data_i(data), .page_fault_i(second_fault),
        .fault_cause_i(cause), .fault_vaddr_i(start_pc + 64'd1),
        .consume_valid_i(consume), .consume_len_i(consume_length),
`ifdef DEMAND
        .need_more_bytes_i(1'b1),
`else
        .need_more_bytes_i(1'b0),
`endif
        .win_valid_o(win), .win_valid_bytes_o(have), .win_bytes_o(window), .win_pc_o(pc),
        .win_fault_o(win_fault), .win_tail_fault_o(tail_fault), .win_exec_perm_ok_o(exec_ok),
        .win_fault_vaddr_o(fault_addr), .win_fault_cause_o(fault_cause)
    );

    wire [2:0] subword = phase[2:0] - 3'd1;
    wire [63:0] cam_data = subword == 0 ? FD_SW0 : subword == 1 ? FD_SW1 :
                           subword == 2 ? FD_SW2 : subword == 3 ? FD_SW3 : FD_SW4;
    mosaic_chimera_parsevm #(.PROG_ENTRIES(256), .LUT_XOR_COMPACT(1)) parser (
        .clk_i(clk), .rst_n_i(phase != 0), .abort_i(1'b0), .mode_key_i(8'd1), .decode_epoch_i(8'd0),
        .req_valid_i(phase == 8), .req_ready_o(ready), .valid_bytes_i(have), .bytes_i(window),
        .cfg_clear_all_i(1'b0), .cfg_cam_we_i(phase >= 1 && phase <= 5), .cfg_cam_idx_i(FD_ROW),
        .cfg_cam_subword_i(subword), .cfg_cam_wdata_i(cam_data),
        .cfg_prog_we_i(1'b0), .cfg_prog_idx_i(8'd0), .cfg_prog_wdata_i(64'd0),
        .accept_o(accepted), .reject_o(rejected), .insn_len_o(accepted_len)
    );

    always @(posedge clk) begin
        if (phase == 2) assert(req && req_va == start_pc);
        if (phase == 4) assert(req && req_va == ((start_pc & ~64'd7) + 8));
        if (phase == 8) assert(win && ready && pc == start_pc);
`ifdef TAIL
        if (phase == 8) begin
            assert(have == 1 && window[7:0] == 8'h41 && tail_fault);
            assert(fault_addr == start_pc + 1 && fault_cause == cause);
`ifdef DEMAND
            assert(win_fault && !exec_ok);
`else
            assert(!win_fault && exec_ok);
`endif
        end
        cover(phase == 8 && pg16k && tail_fault && fault_cause == 20);
        cover(phase == 8 && !pg16k && tail_fault && fault_cause == 12);
`else
        if (phase == 8) assert(have == 16 && window[15:0] == 16'h0cfd && !win_fault);
        if (phase == 9) assert(accepted && !rejected && accepted_len == 16);
        if (phase == 10) begin
`ifdef SHORT
            assert(pc == start_pc + short_length && have == 16 - short_length);
`elsif REQUIRE_ADVANCE
            assert(pc == start_pc + 16);
`else
            assert(pc == start_pc && have == 16);
`endif
        end
        cover(phase == 10 && pc == start_pc && have == 16);
`endif
    end
endmodule
