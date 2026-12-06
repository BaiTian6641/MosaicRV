// SPDX-License-Identifier: Apache-2.0
// W4 queue parameters (`BEAT_BYTES=8`, `QUEUE_BYTES=32`) + production `mosaic_chimera_parsevm`:
//   - `short`: 1..15B window advance;
//   - `fd_advance` / `fd_witness`: 16B full-window single-chunk advance (`pc == start_pc + 16`)
//     using widened 5-bit `consume_len_i[4:0]`;
//   - `fd_stream18` / `fd_stream18_fault` / `fd_stream18_witness`: real lowered 18-byte `FD 0C`
//     `v128.const` CAM->ParseVM multi-chunk streaming across 4K & 16K page boundaries, proving
//     all 128 immediate bits (including unseen bytes 16..17 on Page 1) reconstruct bit-exactly
//     into `{field1_o, field0_o}`, `pc` advances to `start_pc + 18`, and faulting Page 1 raises
//     precise `win_fault` via `parser.need_more_o -> fetch.need_more_bytes_i` with zero false positives;
//   - `tail_tied` / `tail_demand` / `tail_witness`: single-byte tail-fault gating across 4K & 16K.
module fetch_boundary(input wire clk,
    input wire [127:0] payload, input wire [3:0] short_length, input wire pg16k, input wire guest_page_fault);
    `include "wasm_image.svh"
    reg [4:0] phase = 0;
    always @(posedge clk) if (phase != 0) assume($stable({payload, short_length, pg16k, guest_page_fault}));
    always @(posedge clk) if (phase < 5'd24) phase <= phase + 5'd1;

    wire [4:0] cause = guest_page_fault ? 5'd20 : 5'd12;

`ifdef TAIL
    wire [63:0] start_pc = pg16k ? 64'h3fff : 64'h0fff;
    wire [63:0] data = 64'h4100000000000000;  // only last byte of first beat valid
    wire req_rdy = (phase == 5'd2 || phase == 5'd4);
    wire rsp_val = (phase == 5'd3 || phase == 5'd5);
    wire rsp_flt = (phase == 5'd5);
    wire [63:0] flt_va = start_pc + 64'd1;
    localparam [4:0] PARSE_REQ_PHASE = 5'd8;
`elsif STREAM18
    wire [63:0] start_pc = pg16k ? 64'h3ff0 : 64'h0ff0;
    wire [63:0] imm_lo = payload[63:0];
    wire [63:0] imm_hi = payload[127:64];
    wire [63:0] data = (phase == 5'd3) ? {imm_lo[47:0], 16'h0cfd} :
                       (phase == 5'd5) ? {imm_hi[47:0], imm_lo[63:48]} :
                                         {48'hcafe_babe_1234, imm_hi[63:48]};
    wire req_rdy = (phase == 5'd2 || phase == 5'd4 || phase == 5'd6);
    wire rsp_val = (phase == 5'd3 || phase == 5'd5 || phase == 5'd7);
`ifdef STREAM18_FAULT
    wire rsp_flt = (phase == 5'd7);
`else
    wire rsp_flt = 1'b0;
`endif
    wire [63:0] flt_va = start_pc + 64'd16;
    localparam [4:0] PARSE_REQ_PHASE = 5'd9;
`else
    wire [63:0] start_pc = 64'h1ff0;
    wire [63:0] data = (phase == 5'd3) ? {payload[63:16], 16'h0cfd} : payload[127:64];
    wire req_rdy = (phase == 5'd2 || phase == 5'd4);
    wire rsp_val = (phase == 5'd3 || phase == 5'd5);
    wire rsp_flt = 1'b0;
    wire [63:0] flt_va = start_pc + 64'd1;
    localparam [4:0] PARSE_REQ_PHASE = 5'd8;
`endif

    wire req, win, exec_ok, tail_fault, win_fault;
    wire [63:0] req_va, pc, fault_addr;
    wire [4:0] have, fault_cause;
    wire [127:0] window;
    wire accepted, rejected, ready;
    wire [4:0] accepted_len;
    wire [6:0] total_len;
    wire [63:0] field0, field1;
    wire chunk_req, parser_need_more;
    wire [4:0] chunk_bytes;
    wire [4:0] consume_length;
    wire consume;

`ifdef SHORT
    assign consume_length = {1'b0, short_length};
    assign consume = (phase == 5'd9) && (short_length != 4'd0);
`elsif STREAM18
    assign consume_length = chunk_req ? chunk_bytes : accepted_len;
    assign consume = chunk_req || accepted;
`else
    // Upgraded 5-bit consume_len_i connection in `mosaic_core` (`0..16` bytes, zero truncation!).
    assign consume_length = accepted_len;
    assign consume = accepted;
`endif

    wire demand_wire;
`ifdef DEMAND
    assign demand_wire = 1'b1;
`elsif STREAM18
    assign demand_wire = parser_need_more;
`else
    assign demand_wire = 1'b0;
`endif

    mosaic_chimera_vm_fetch #(.BEAT_BYTES(8), .QUEUE_BYTES(32)) fetch (
        .clk_i(clk), .rst_n_i(phase != 5'd0), .mode_key_i(8'd1), .pg16k_en_i(pg16k),
        .redirect_valid_i(phase == 5'd1), .redirect_pc_i(start_pc),
        .l1i_req_valid_o(req), .l1i_req_va_o(req_va), .l1i_req_ready_i(req_rdy),
        .rsp_valid_i(rsp_val), .rsp_data_i(data), .page_fault_i(rsp_flt),
        .fault_cause_i(cause), .fault_vaddr_i(flt_va),
        .consume_valid_i(consume), .consume_len_i(consume_length),
        .need_more_bytes_i(demand_wire),
        .win_valid_o(win), .win_valid_bytes_o(have), .win_bytes_o(window), .win_pc_o(pc),
        .win_fault_o(win_fault), .win_tail_fault_o(tail_fault), .win_exec_perm_ok_o(exec_ok),
        .win_fault_vaddr_o(fault_addr), .win_fault_cause_o(fault_cause)
    );

    wire [2:0] subword = phase[2:0] - 3'd1;
    // For single-chunk 16B `fd_advance`, configure a 16B direct-accept CAM entry (`insn_len=16`, `cam_to_vm=0`);
    // for `STREAM18`, load the exact production `FD_SW0..FD_SW4` (`cam_to_vm=1`) + 8-word `p_fd_const128` ParseVM slice.
`ifdef STREAM18
    wire [63:0] fd_sw2_cfg = FD_SW2;
    wire prog_we = (phase >= 5'd1 && phase <= 5'd8);
    wire [7:0] prog_idx = FD_VM_PC + {3'd0, phase} - 8'd1;
    wire [63:0] prog_wdata = prog_word(prog_idx);
    wire stream_en = 1'b1;
`else
    wire [63:0] fd_sw2_cfg = (FD_SW2 & ~(64'h1 << 31) & ~(64'h1f << 17)) | (64'd16 << 17);
    wire prog_we = 1'b0;
    wire [7:0] prog_idx = 8'd0;
    wire [63:0] prog_wdata = 64'd0;
    wire stream_en = 1'b0;
`endif
    wire [63:0] cam_data = subword == 3'd0 ? FD_SW0 : subword == 3'd1 ? FD_SW1 :
                           subword == 3'd2 ? fd_sw2_cfg : subword == 3'd3 ? FD_SW3 : FD_SW4;

    reg chunk_pending = 1'b0;
    wire chunk_ack = stream_en && chunk_pending && !chunk_req && win && !win_fault;
    always @(posedge clk) begin
        if (phase == 5'd0) chunk_pending <= 1'b0;
        else if (chunk_req) chunk_pending <= 1'b1;
        else if (chunk_ack) chunk_pending <= 1'b0;
    end

    mosaic_chimera_parsevm #(.PROG_ENTRIES(256), .LUT_XOR_COMPACT(1)) parser (
        .clk_i(clk), .rst_n_i(phase != 5'd0), .abort_i(1'b0), .mode_key_i(8'd1), .decode_epoch_i(8'd0),
        .req_valid_i(phase == PARSE_REQ_PHASE), .req_ready_o(ready), .valid_bytes_i(have), .bytes_i(window),
        .cfg_clear_all_i(1'b0), .cfg_cam_we_i(phase >= 5'd1 && phase <= 5'd5), .cfg_cam_idx_i(FD_ROW),
        .cfg_cam_subword_i(subword), .cfg_cam_wdata_i(cam_data),
        .cfg_prog_we_i(prog_we), .cfg_prog_idx_i(prog_idx), .cfg_prog_wdata_i(prog_wdata),
        .chunk_ready_i(stream_en), .chunk_ack_i(chunk_ack),
        .chunk_req_o(chunk_req), .chunk_bytes_o(chunk_bytes),
        .need_more_o(parser_need_more), .total_insn_len_o(total_len),
        .field0_o(field0), .field1_o(field1),
        .accept_o(accepted), .reject_o(rejected), .insn_len_o(accepted_len)
    );

    reg accepted_seen = 1'b0;
    always @(posedge clk) begin
        if (phase == 5'd0) accepted_seen <= 1'b0;
        else if (accepted) accepted_seen <= 1'b1;

        if (phase != 5'd0) begin
            if (phase == 5'd2) assert(req && req_va == start_pc);
            if (phase == 5'd4) assert(req && req_va == ((start_pc & ~64'd7) + 64'd8));
            if (phase == PARSE_REQ_PHASE) assert(win && ready && pc == start_pc);
`ifdef TAIL
            if (phase == 5'd8) begin
                assert(have == 5'd1 && window[7:0] == 8'h41 && tail_fault);
                assert(fault_addr == start_pc + 64'd1 && fault_cause == cause);
`ifdef DEMAND
                assert(win_fault && !exec_ok);
`else
                assert(!win_fault && exec_ok);
`endif
            end
            cover(phase == 5'd8 && pg16k && tail_fault && fault_cause == 5'd20);
            cover(phase == 5'd8 && !pg16k && tail_fault && fault_cause == 5'd12);
`elsif STREAM18
            if (phase == 5'd6) assert(req && req_va == start_pc + 64'd16);
            if (phase == 5'd9) assert(have == 5'd16 && window[15:0] == 16'h0cfd && !win_fault);
            if (phase == 5'd10) assert(!accepted && !rejected);
            if (chunk_req) assert(chunk_bytes == 5'd10 && !accepted && !rejected);
`ifdef STREAM18_FAULT
            assert(!accepted && !rejected);
            if (phase >= 5'd9 && phase <= 5'd12) assert(tail_fault && !win_fault);
            if (phase == 5'd20) begin
                assert(parser_need_more && win_fault && !exec_ok);
                assert(fault_addr == start_pc + 64'd16 && fault_cause == cause);
            end
`else
            if (accepted) begin
                assert(!rejected && accepted_len == 5'd8 && total_len == 7'd18);
                assert(field0 == imm_lo && field1 == imm_hi);
            end
            if (phase == 5'd23) begin
                assert(accepted_seen && pc == start_pc + 64'd18 && have == 5'd6 && !win_fault);
            end
            cover(phase == 5'd23 && accepted_seen && pg16k && imm_hi[63:48] == 16'h0001 && pc == start_pc + 64'd18);
            cover(phase == 5'd23 && accepted_seen && !pg16k && imm_hi[63:48] == 16'h0000 && pc == start_pc + 64'd18);
`endif
`else
            if (phase == 5'd8) assert(have == 5'd16 && window[15:0] == 16'h0cfd && !win_fault);
            if (phase == 5'd9) assert(accepted && !rejected && accepted_len == 5'd16);
            if (phase == 5'd10) begin
`ifdef SHORT
                assert(pc == start_pc + short_length && have == 5'd16 - short_length);
`elsif REQUIRE_ADVANCE
                assert(pc == start_pc + 64'd16 && have == 5'd0);
`endif
            end
            cover(phase == 5'd10 && pc == start_pc + 64'd16 && have == 5'd0);
`endif
        end
    end
endmodule
