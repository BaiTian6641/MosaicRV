// SPDX-License-Identifier: Apache-2.0
// Strict WebAssembly LEB immediates at byte 0. Operand bytes and validity are
// symbolic. This two-instruction audit program isolates the hardware primitive.
module leb_window(input wire clk);
    (* anyconst *) reg [127:0] bytes;
    (* anyconst *) reg [4:0] available;
    (* anyconst *) reg signed_leb;
    (* anyconst *) reg wide;
    reg [4:0] phase = 0;
    always @(posedge clk) if (phase < 20) phase <= phase + 1'b1;

    // W3C binary integer grammar: stop at first terminator, constrain unused
    // bits on the final possible group. Non-shortest legal encodings are valid.
    reg decided, good;
    reg [7:0] error_code;
    reg [4:0] n;
    reg [63:0] value;
    reg [7:0] b;
    always @* begin
        decided = 0;
        good = 0;
        error_code = 0;
        n = 0;
        value = 0;
        for (integer i = 0; i < 10; i = i + 1) begin
            b = bytes[8*i +: 8];
            if (!decided) begin
                if (i >= available) begin
                    decided = 1;
                    error_code = 3; // truncated
                end else if ((!wide && i == 4) || i == 9) begin
                    decided = 1;
                    if (wide)
                        good = signed_leb ? (b == 0 || b == 127) : b <= 1;
                    else
                        good = signed_leb ? (b <= 7 || (b >= 120 && b <= 127)) : b <= 15;
                    if (!good) error_code = 1;
                end else if (!b[7]) begin
                    decided = 1;
                    good = 1;
                end
                value = value | ({57'b0, b[6:0]} << (7*i));
                if (good && signed_leb && b[6])
                    value = value | (64'hffff_ffff_ffff_ffff << (7*(i+1)));
                n = i + 1;
            end
        end
    end

    wire ready, accept, reject;
    wire [4:0] length;
    wire [5:0] template_id;
    wire [7:0] fault;
    wire [63:0] result;
    // bit 23 writes field0, bit 22 selects strict terminal checking.
    wire [63:0] program_word = phase == 1 ?
        {40'd0, 2'b11, wide, signed_leb, 16'd0, 4'ha} : 64'h0d00_0008;
    // The bare ParseVM defaults here are PROG_ENTRIES=64 and LUT_XOR_COMPACT=0.
    // No LUT or CAM is installed; the pack and fetch harnesses use the W4 configuration.
    mosaic_chimera_parsevm dut(
        .clk_i(clk), .rst_n_i(phase != 0), .cold_en_i(1'b1), .abort_i(1'b0),
        .req_valid_i(phase == 3), .req_ready_o(ready), .bytes_i(bytes),
        .valid_bytes_i(available), .mode_key_i(8'd1), .decode_epoch_i(8'd0),
        .cfg_clear_all_i(1'b0), .cfg_cam_we_i(1'b0), .cfg_cam_idx_i(5'd0),
        .cfg_cam_subword_i(3'd0), .cfg_cam_wdata_i(64'd0),
        .cfg_prog_we_i(phase == 1 || phase == 2), .cfg_prog_idx_i(phase == 2 ? 6'd1 : 6'd0),
        .cfg_prog_wdata_i(program_word), .accept_o(accept), .reject_o(reject),
        .insn_len_o(length), .field0_o(result), .fault_code_o(fault), .template_id_o(template_id)
    );
    reg done = 0;
    always @(posedge clk) if (phase != 0) begin
        if (phase == 3) assert(ready);
        if (accept || reject) begin
            assert(phase > 3 && !done && decided);
            assert(accept == good && reject == !good);
            if (accept) assert(result == value && length == n && template_id == 13 && fault == 0);
            if (reject) assert(fault == error_code);
            done <= 1;
        end
        if (phase == 18) assert(done);
        cover(accept && signed_leb && wide && length == 10 && result[63]);
        cover(accept && !signed_leb && !wide && length == 5 && result == 0);
        cover(reject && fault == 3);
        cover(reject && fault == 1);
    end
endmodule
