// SPDX-License-Identifier: Apache-2.0
// Real RTL `mosaic_chimera_parsevm` conformance proof on the compiled
// `x86_64_modern_v1` (`mode_key=0x0a`) and `aarch64_v82a_v1` (`mode_key=0x0b`) packs
// across all 2^64 unconstrained trailing bytes and arbitrary wrong-mode keys.
module multi_isa_packs(
    input wire clk,
    input wire [63:0] trailing_bytes,
    input wire wrong_mode,
    input wire [7:0] alt_mode
);
    `include "case_image.svh"

`ifdef X86_MODE
    localparam [6:0] CFG_END     = (PROG_LEN > 7'd3) ? PROG_LEN : 7'd3;
`else
    localparam [6:0] CFG_END     = (PROG_LEN > 7'd9) ? PROG_LEN : 7'd9;
`endif
    localparam [6:0] START_PHASE = CFG_END + 7'd1;
    localparam [6:0] END_PHASE   = START_PHASE + RUN_BUDGET;

    reg [6:0] phase = 0;
    always @(posedge clk) if (phase != 0) assume($stable({trailing_bytes, wrong_mode, alt_mode}));
    always @(posedge clk) if (phase < END_PHASE + 7'd1) phase <= phase + 7'd1;

    always @* begin
        if (wrong_mode) assume(alt_mode != PACK_MODE);
`ifdef WITNESS
        assume(trailing_bytes == 64'd0 && !wrong_mode);
`endif
    end

    wire [2:0] sel = CASE_SEL;
    wire [7:0] eff_mode = wrong_mode ? alt_mode : PACK_MODE;
    wire [127:0] bytes;
    wire [4:0] avail = 5'd16;

`ifdef X86_MODE
    assign bytes = (sel == 3'd0) ? {trailing_bytes, 56'd0, 8'h90} :
                   (sel == 3'd1) ? {trailing_bytes, 40'd0, 24'hc1bd0f} :
                   (sel == 3'd2) ? {trailing_bytes, 32'd0, 32'hc1bd0f48} :
                   (sel == 3'd3) ? {trailing_bytes, 32'd0, 32'hc1bd0ff3} :
                                   {trailing_bytes, 16'd0, 48'hc2fe487df162};

    wire prog_we = (PROG_LEN != 7'd0) && (phase >= 7'd1) && (phase <= PROG_LEN);
    wire [6:0] prog_k7 = phase - 7'd1;
    wire lut_ctrl_we = (phase == 7'd1);
    wire lut_we = (phase >= 7'd1) && (phase <= 7'd3);
    wire [7:0] lut_idx = 8'h90;
    wire [1:0] lut_sw = (phase == 7'd1) ? 2'd0 : (phase == 7'd2) ? 2'd1 : 2'd2;
    wire [63:0] lut_wdata = (phase == 7'd1) ? LUT_NOP_SW0 : (phase == 7'd2) ? 64'd0 : LUT_NOP_SW2;
    wire cam_we = 1'b0;
    wire [4:0] cam_idx = 5'd0;
    wire [2:0] cam_sw = 3'd0;
    wire [63:0] cam_wdata = 64'd0;
`else
    wire [31:0] insn_w = (sel == 3'd0) ? 32'hd503201f :
                         (sel == 3'd1) ? 32'h8b020020 :
                         (sel == 3'd2) ? 32'h91000420 :
                         (sel == 3'd3) ? 32'h910043ff :
                         (sel == 3'd4) ? 32'h8b0103e3 :
                                         32'hf10003ff;
    assign bytes = {trailing_bytes, 32'd0, insn_w};

    wire prog_we = (PROG_LEN != 7'd0) && (phase >= 7'd1) && (phase <= PROG_LEN);
    wire [6:0] prog_k7 = phase - 7'd1;
    wire lut_ctrl_we = (phase == 7'd1);
    wire cam_we = (phase >= 7'd1) && (phase <= 7'd5);
    wire [4:0] cam_idx = NOP_CAM_IDX;
    wire [2:0] cam_sw = phase[2:0] - 3'd1;
    wire [63:0] cam_wdata = (cam_sw == 3'd0) ? NOP_CAM_SW0 :
                            (cam_sw == 3'd1) ? NOP_CAM_SW1 :
                            (cam_sw == 3'd2) ? NOP_CAM_SW2 :
                            (cam_sw == 3'd3) ? NOP_CAM_SW3 : NOP_CAM_SW4;
    wire lut_we = (phase >= 7'd1) && (phase <= 7'd9);
    wire [7:0] lut_idx = (phase <= 7'd3) ? 8'h8b : (phase <= 7'd6) ? 8'h91 : 8'hf1;
    wire [1:0] lut_sw = (phase == 7'd1 || phase == 7'd4 || phase == 7'd7) ? 2'd0 :
                        (phase == 7'd2 || phase == 7'd5 || phase == 7'd8) ? 2'd1 : 2'd2;
    wire [63:0] lut_wdata = (phase == 7'd1) ? LUT_8B_SW0 :
                            (phase == 7'd3) ? LUT_8B_SW2 :
                            (phase == 7'd4) ? LUT_91_SW0 :
                            (phase == 7'd6) ? LUT_91_SW2 :
                            (phase == 7'd7) ? LUT_F1_SW0 :
                            (phase == 7'd9) ? LUT_F1_SW2 : 64'd0;
`endif

    wire ready, accept, reject;
    wire [4:0] length;
    wire [5:0] tpl6;
    wire [63:0] f0, f1, f3;
    wire [7:0] fault;

    mosaic_chimera_parsevm #(.PROG_ENTRIES(256), .LUT_XOR_COMPACT(0)) dut (
        .clk_i(clk), .rst_n_i(phase != 7'd0), .abort_i(1'b0),
        .bytes_i(bytes), .valid_bytes_i(avail), .mode_key_i(eff_mode), .decode_epoch_i(8'd0),
        .req_valid_i(phase == START_PHASE), .req_ready_o(ready),
        .cfg_clear_all_i(1'b0),
        .cfg_cam_we_i(cam_we), .cfg_cam_idx_i(cam_idx), .cfg_cam_subword_i(cam_sw), .cfg_cam_wdata_i(cam_wdata),
        .cfg_lut_ctrl_we_i(lut_ctrl_we), .cfg_lut_ctrl_wdata_i(PACK_LUT_CTRL),
        .cfg_lut_we_i(lut_we), .cfg_lut_idx_i(lut_idx), .cfg_lut_subword_i(lut_sw), .cfg_lut_wdata_i(lut_wdata),
        .cfg_prog_we_i(prog_we), .cfg_prog_idx_i(prog_pc(prog_k7)), .cfg_prog_wdata_i(prog_val(prog_k7)),
        .accept_o(accept), .reject_o(reject),
        .template_id_o(tpl6), .insn_len_o(length),
        .field0_o(f0), .field1_o(f1), .field3_o(f3), .fault_code_o(fault)
    );

    wire [7:0] eff_tpl = (f3[8]) ? f3[7:0] : {2'b00, tpl6};
    wire [5:0] rd_slot  = f0[5:0];
    wire [5:0] rs1_slot = f0[13:8];
    wire [5:0] rs2_slot = f0[21:16];

    reg seen = 1'b0;
    always @(posedge clk) if (phase != 7'd0) begin
        if (phase == START_PHASE) assert(ready);
        if (accept || reject) begin
            assert(phase > START_PHASE && !seen && !(accept && reject));
            seen <= 1'b1;
            if (wrong_mode) begin
                assert(reject);
            end else begin
`ifdef X86_MODE
                case (sel)
                    3'd0: assert(accept && length == 5'd1 && eff_tpl == TPL_NOP);
                    3'd1: assert(accept && length == 5'd3 && eff_tpl == TPL_BSR32 && rd_slot == 6'd16 && rs1_slot == 6'd17);
                    3'd2: assert(accept && length == 5'd4 && eff_tpl == TPL_BSR64 && rd_slot == 6'd16 && rs1_slot == 6'd17);
                    3'd3: assert(accept && length == 5'd4 && eff_tpl == TPL_LZCNT32 && rd_slot == 6'd16 && rs1_slot == 6'd17);
                    3'd4: assert(reject && fault == 8'd1);
                endcase
`else
                assert(accept && length == 5'd4);
                case (sel)
                    3'd0: assert(eff_tpl == TPL_A64_NOP);
                    3'd1: assert(eff_tpl == TPL_A64_ADD_X && rd_slot == 6'd28 && rs1_slot == 6'd1 && rs2_slot == 6'd2);
                    3'd2: assert(eff_tpl == TPL_A64_ADDI_X && rd_slot == 6'd28 && rs1_slot == 6'd1 && f1 == 64'd1);
                    3'd3: assert(eff_tpl == TPL_A64_ADDI_X && rd_slot == 6'd31 && rs1_slot == 6'd31 && f1 == 64'd16);
                    3'd4: assert(eff_tpl == TPL_A64_ADD_X && rd_slot == 6'd3 && rs1_slot == 6'd0 && rs2_slot == 6'd1);
                    3'd5: assert(eff_tpl == TPL_A64_SUBSI_X && rd_slot == 6'd0 && rs1_slot == 6'd31 && f1 == 64'd0);
                endcase
`endif
            end
        end
        if (phase == END_PHASE) assert(seen);
`ifdef WITNESS
`ifdef X86_MODE
        cover(accept && !wrong_mode && length == 5'd1 && eff_tpl == TPL_NOP);
`else
        cover(accept && !wrong_mode && length == 5'd4 && eff_tpl == TPL_A64_NOP);
`endif
`endif
    end
endmodule
