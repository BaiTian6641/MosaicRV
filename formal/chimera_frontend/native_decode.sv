// SPDX-License-Identifier: Apache-2.0
module native_decode(input wire [31:0] insn, input wire [15:0] suffix);
    wire is16 = insn[1:0] != 2'b11;
    mosaic_pkg::decode_ctl_t d, changed;
    mosaic_decoder orig (.insn_raw(insn), .insn16(is16), .ctl(d));
    mosaic_decoder other (.insn_raw({suffix, insn[15:0]}), .insn16(is16), .ctl(changed));
    wire [4:0] rd = insn[11:7], rs = insn[19:15];
    wire [2:0] f3 = insn[14:12];
    wire [63:0] imm_i = {{52{insn[31]}}, insn[31:20]};
    wire [63:0] imm_j = {{43{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};
    wire [63:0] imm_ci = {{58{insn[12]}}, insn[12], insn[6:2]};
    always @* begin
        assert(d.valid != d.illegal);
        if (is16) assert(d == changed);
        if (insn[1:0] == 2'b01 &&
                (insn[15:13] == 3'b000 || insn[15:13] == 3'b010)) begin
            assert(d.valid && d.uses_alu && d.uses_imm && d.alu_op == mosaic_pkg::ALU_ADD);
            assert(d.rd == rd && d.rs1 == (insn[15:13] == 0 ? rd : 0));
            assert(d.reg_write == (rd != 0) && d.imm == imm_ci);
        end
        if (insn[4:0] == 5'b11111) begin
            assert(d.illegal && !d.valid && !d.reg_write &&
                   d.mem_kind == mosaic_pkg::MEM_NONE && !d.is_branch && !d.is_jal && !d.is_jalr);
        end
        if (insn[15:0] == 0 || (insn[1:0] == 1 && insn[15:13] == 1 && rd == 0))
            assert(d.illegal);
        if (insn[6:0] == 7'h13 && f3 == 0) begin
            assert(d.valid && d.uses_rs1 && d.uses_imm && d.uses_alu);
            assert(d.rs1 == rs && d.rd == rd && d.reg_write == (rd != 0));
            assert(d.alu_op == mosaic_pkg::ALU_ADD && d.imm == imm_i);
        end
        if (insn[6:0] == 7'h6f) begin
            assert(d.valid && d.is_jal && d.writes_link && d.rd == rd);
            assert(d.reg_write == (rd != 0) && d.imm == imm_j);
        end
        if (insn[6:0] == 7'h67) begin
            if (f3 != 0) assert(d.illegal);
            else begin
                assert(d.valid && d.is_jalr && d.writes_link && d.rs1 == rs && d.rd == rd);
                assert(d.reg_write == (rd != 0) && d.imm == imm_i);
            end
        end
    end
endmodule
