// SPDX-License-Identifier: Apache-2.0
module wasm_pack(input wire clk,
    input wire [127:0] unconstrained_bytes, input wire [4:0] unconstrained_length, input wire [7:0] unconstrained_mode, input wire wide, input wire malformed);
    `include "wasm_image.svh"
    reg [4:0] phase = 0;
    always @(posedge clk) if (phase != 0) assume($stable({unconstrained_bytes, unconstrained_length, unconstrained_mode, wide, malformed}));
    always @(posedge clk) if (phase < 23) phase <= phase + 1'b1;
    wire [7:0] op;
    wire [4:0] avail;
    wire [7:0] mode_key;
    wire [127:0] bytes;
`ifdef FAST
    assign bytes = unconstrained_bytes;
    assign op = bytes[7:0];
    assign avail = unconstrained_length;
    assign mode_key = unconstrained_mode;
`else
    assign op = wide ? 8'h42 : 8'h41;
    // Padded i32(0), i64(INT64_MIN), or a malformed terminal group.
    assign bytes = wide ? {40'b0, (malformed ? 8'h01 : 8'h7f), {9{8'h80}}, op} :
                          {80'b0, (malformed ? 8'h08 : 8'h00), {4{8'h80}}, op};
    assign avail = wide ? 11 : 6;
    assign mode_key = 8'd1;
`endif
    wire [63:0] meta = lut_meta(op);
    wire [7:0] entry_pc = meta[20:13];
    wire [7:0] addr = entry_pc + {3'd0, phase} - 8'd1;
    wire ready, accept, reject;
    wire [4:0] length;
    wire [5:0] template_id;
    wire [63:0] field0;
    wire [7:0] fault;
`ifdef FAST
    wire write_program = 1'b0;
    // Enumerate every direct-emission row in the checked-out hardware image.
    always @* assume(meta[0] && !meta[12]);
`else
    wire write_program = phase >= 1 && phase <= 3;
`endif
    mosaic_chimera_parsevm #(.PROG_ENTRIES(256), .LUT_XOR_COMPACT(1)) dut (
        .clk_i(clk), .rst_n_i(phase != 0), .abort_i(1'b0),
        .bytes_i(bytes), .valid_bytes_i(avail), .mode_key_i(mode_key), .decode_epoch_i(8'd0),
        .req_valid_i(phase == 4), .req_ready_o(ready),
        .cfg_clear_all_i(1'b0), .cfg_cam_we_i(1'b0), .cfg_cam_idx_i(5'd0),
        .cfg_cam_subword_i(3'd0), .cfg_cam_wdata_i(64'd0),
        .cfg_lut_ctrl_we_i(phase == 1), .cfg_lut_ctrl_wdata_i(LUT_CTRL),
        .cfg_lut_we_i(phase == 1), .cfg_lut_idx_i(op), .cfg_lut_subword_i(2'd0),
        .cfg_lut_wdata_i(meta), .cfg_prog_we_i(write_program), .cfg_prog_idx_i(addr),
        .cfg_prog_wdata_i(prog_word(addr)), .accept_o(accept), .reject_o(reject),
        .template_id_o(template_id), .insn_len_o(length), .field0_o(field0), .fault_code_o(fault)
    );
    reg seen = 0;
    always @(posedge clk) if (phase != 0) begin
        if (phase == 4) assert(ready);
        if (accept || reject) begin
            assert(phase > 4 && !seen && !(accept && reject));
            seen <= 1;
`ifdef FAST
            if (mode_key != 1 || avail < meta[5:1]) assert(reject);
            else assert(accept && length == meta[5:1] && template_id == meta[11:6]);
`else
            if (!malformed) begin
                assert(accept && length == avail && fault == 0);
                assert(field0 == (wide ? 64'h8000_0000_0000_0000 : 0));
            end
`ifdef CONFORM
            if (malformed) assert(reject);
`endif
`endif
        end
`ifdef FAST
        if (phase == 8) assert(seen);
        cover(accept && op == 8'h6a && length == 1);
        cover(reject && mode_key != 1);
`else
        if (phase == 21) assert(seen);
        cover(accept && malformed && !wide && length == 6);
        cover(accept && malformed && wide && length == 11);
        cover(accept && !malformed && !wide && field0 == 0);
        cover(accept && !malformed && wide && field0[63]);
`endif
    end
endmodule
