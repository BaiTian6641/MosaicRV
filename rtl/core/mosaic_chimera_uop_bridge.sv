// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 18B — Zero-Bloat Chimera v2.5 -> `mosaic_core` `u_iqueue`
// Direct Inline Native µop Bridge (`mosaic_chimera_uop_bridge.sv`)
// ============================================================================
// Purely combinational (0 FFs, 0 SRAM, ~1.2 kGE, strictly R01-clean):
// Translates `mosaic_chimera_v25_fe`'s 4-wide native RVA23 µop stream directly
// into `mosaic_pkg::decode_ctl_t` packets accepted by `mosaic_core.u_iqueue`.
// When `mode_key_i == 8'd0` (`chimera_active_i == 1'b0`), outputs remain idle
// (`inj_valid_o == 1'b0`), ensuring literal 0-cycle Native RVA23 bypass.
// ============================================================================

`resetall
`default_nettype none
`include "mosaic_pkg.sv"

module mosaic_chimera_uop_bridge #(
    parameter int unsigned EMIT_W = 4,
    parameter int unsigned XLEN   = 64,
    localparam int unsigned CNT_W = (EMIT_W <= 1) ? 1 : $clog2(EMIT_W + 1),
`ifdef YOSYS
    localparam int unsigned CTL_W = 385
`else
    localparam int unsigned CTL_W = $bits(mosaic_pkg::decode_ctl_t)
`endif
) (
    input  logic                        chimera_active_i,
    input  logic [EMIT_W-1:0]           emit_valid_i,
    input  logic [EMIT_W*3-1:0]         emit_class_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [EMIT_W*2-1:0]         emit_domain_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [EMIT_W*6-1:0]         emit_rd_i,
    input  logic [EMIT_W*6-1:0]         emit_rs1_i,
    input  logic [EMIT_W*6-1:0]         emit_rs2_i,
    input  logic [EMIT_W*6-1:0]         emit_rs3_i,
    input  logic [EMIT_W*64-1:0]        emit_imm_i,
    input  logic [EMIT_W*64-1:0]        emit_pc_i,
    input  logic [EMIT_W*6-1:0]         emit_op_i,
    input  logic [EMIT_W*3-1:0]         emit_mem_size_i,
    input  logic [EMIT_W*3-1:0]         emit_aux_ctrl_i,
    input  logic [EMIT_W-1:0]           emit_use_imm_i,
    input  logic [EMIT_W-1:0]           emit_is_amo_i,
    input  logic [EMIT_W-1:0]           emit_amo_aq_i,
    input  logic [EMIT_W-1:0]           emit_amo_rl_i,
    input  logic [EMIT_W-1:0]           emit_is_ext_alu_i,
    input  logic [EMIT_W-1:0]           emit_op_flag0_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [EMIT_W-1:0]           emit_op_flag1_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        trap_valid_i,
    input  logic                        oob_trap_i,
    input  logic [63:0]                 trap_pc_i,

    // Wave 19B D3: Generic Virtualization Intercept, CFI Software-Check Bridge & Pointer-Tag Metadata
    // (all inputs safely defaulted to 0 -> 100% backwards compatible with existing callers!)
    input  logic [31:0]                 sys_intercept_mask_i = 32'd0,
    input  logic [EMIT_W-1:0]           emit_sys_intercept_i = '0,
    input  logic                        cfi_trap_en_i        = 1'b0,
    input  logic                        cfi_trap_valid_i     = 1'b0,
    input  logic [1:0]                  cfi_trap_kind_i      = 2'd0,
    input  logic [EMIT_W-1:0]           emit_cfi_fail_i      = '0,
    input  logic                        ptr_mask_en_i        = 1'b0,
    input  logic [1:0]                  ptr_pmm_i            = 2'd0,
    input  logic [EMIT_W*8-1:0]         emit_tag_meta_i      = '0,

    output logic                        inj_en_o,
    output logic                        inj_valid_o,
    output logic [CNT_W-1:0]            inj_count_o,
    output logic [EMIT_W*XLEN-1:0]      inj_pc_o,
    output logic [EMIT_W*CTL_W-1:0]     inj_ctl_o,
    output logic [EMIT_W*3-1:0]         inj_len_o,
    output logic [EMIT_W*32-1:0]        inj_bits_o,
    output logic [EMIT_W-1:0]           inj_sys_intercept_o,
    output logic [EMIT_W-1:0]           inj_cfi_trap_o,
    output logic [EMIT_W*2-1:0]         inj_cfi_kind_o,
    output logic [EMIT_W-1:0]           inj_tag_valid_o,
    output logic [EMIT_W*2-1:0]         inj_tag_pmm_o,
    output logic [EMIT_W*8-1:0]         inj_tag_meta_o
);

    localparam logic [2:0] UOP_ALU            = 3'd0;
    localparam logic [2:0] UOP_BRANCH         = 3'd1;
    localparam logic [2:0] UOP_MULDIV         = 3'd2;
    localparam logic [2:0] UOP_LOAD           = 3'd3;
    localparam logic [2:0] UOP_STORE          = 3'd4;
    localparam logic [2:0] UOP_SYSTEM         = 3'd5;

    localparam logic [4:0] CAUSE_ILLEGAL_INSN = 5'd2;
    localparam logic [4:0] CAUSE_LOAD_ACCESS  = 5'd5;
    localparam logic [4:0] CAUSE_SW_CHECK     = 5'd18; // Generic CFI landing-pad / shadow-stack fault
    localparam logic [4:0] CAUSE_VIRTUAL_INSN = 5'd22; // RVA23 H-ext virtual-instruction VM-Exit

    localparam logic [5:0] SYS_OP_CFI_LPAD    = 6'd18; // Translated CFI landing-pad check failure
    localparam logic [5:0] SYS_OP_CFI_SSPOP   = 6'd19; // Translated CFI shadow-stack check failure

`ifdef MOSAIC_DUALFE_MUTANT_SKIP_SYS_INTERCEPT
    localparam bit MUT_SKIP_SYS_INTERCEPT = 1'b1;
`else
    localparam bit MUT_SKIP_SYS_INTERCEPT = 1'b0;
`endif

    // Map 6-bit symbolic Chimera register IDs (0..31 arch, 32..47 canonical temps)
    // onto 5-bit architectural integer register indices (temps alias cleanly onto x24..x31
    // and x16..x23 scratch slots for live RV64 OoO renaming with zero PRF/Rename bloat).
    function automatic logic [4:0] map_reg6_to_rv5(input logic [5:0] r6);
        if (!r6[5]) begin
            map_reg6_to_rv5 = r6[4:0];
        end else begin
            // 32..39 -> x24..x31 (s8..s11, t3..t6); 40..47 -> x16..x23 (a6..a7, s2..s7)
            map_reg6_to_rv5 = r6[3] ? (5'd16 + {2'b00, r6[2:0]}) : (5'd24 + {2'b00, r6[2:0]});
        end
    endfunction

    assign inj_en_o = chimera_active_i;

    always_comb begin : comb_bridge
        logic [CNT_W-1:0]        cnt_v;
        mosaic_pkg::decode_ctl_t ctl_v;
        logic [2:0]              cls_v;
        logic [4:0]              rd_v, rs1_v, rs2_v, rs3_v;
        logic [5:0]              op_v;
        logic [2:0]              msz_v, aux_v;
        logic [63:0]             imm_v, pc_v;
        logic                    uimm_v, amo_v, ext_v, f0_v;
        logic [7:0]              tag_v;
        logic                    squash_younger_v;
        logic                    is_sys_int_v;
        logic                    is_cfi_lpad_v;
        logic                    is_cfi_ss_v;
        logic                    is_cfi_fail_v;
        logic [1:0]              cfi_kind_v;

        inj_valid_o         = 1'b0;
        inj_count_o         = '0;
        inj_pc_o            = '0;
        inj_ctl_o           = '0;
        inj_len_o           = '0;
        inj_bits_o          = '0;
        inj_sys_intercept_o = '0;
        inj_cfi_trap_o      = '0;
        inj_cfi_kind_o      = '0;
        inj_tag_valid_o     = '0;
        inj_tag_pmm_o       = '0;
        inj_tag_meta_o      = '0;
        cnt_v               = '0;
        ctl_v               = '0;
        cls_v               = 3'd0;
        rd_v                = 5'd0;
        rs1_v               = 5'd0;
        rs2_v               = 5'd0;
        rs3_v               = 5'd0;
        op_v                = 6'd0;
        msz_v               = 3'd0;
        aux_v               = 3'd0;
        imm_v               = 64'd0;
        pc_v                = 64'd0;
        uimm_v              = 1'b0;
        amo_v               = 1'b0;
        ext_v               = 1'b0;
        f0_v                = 1'b0;
        tag_v               = 8'd0;
        squash_younger_v    = 1'b0;
        is_sys_int_v        = 1'b0;
        is_cfi_lpad_v       = 1'b0;
        is_cfi_ss_v         = 1'b0;
        is_cfi_fail_v       = 1'b0;
        cfi_kind_v          = 2'd0;

        if (chimera_active_i) begin
            if (trap_valid_i || cfi_trap_valid_i) begin
                // Precise guest / I08 OOB / bundle CFI software-check trap delivery at ROB head
                ctl_v                   = '0;
                ctl_v.valid             = 1'b1;
                ctl_v.illegal           = 1'b0;
                ctl_v.is_system         = 1'b1;
                ctl_v.is_fetch_fault    = 1'b1;
                ctl_v.fetch_fault_cause = (trap_valid_i && oob_trap_i) ? CAUSE_LOAD_ACCESS
                                        : ((!trap_valid_i || !oob_trap_i) && cfi_trap_valid_i) ? CAUSE_SW_CHECK
                                        : CAUSE_ILLEGAL_INSN;
                inj_valid_o             = 1'b1;
                inj_count_o             = CNT_W'(1);
                inj_pc_o[0 +: XLEN]     = trap_pc_i[XLEN-1:0];
                inj_ctl_o[0 +: CTL_W]   = ctl_v;
                inj_len_o[0 +: 3]       = 3'd4;
                inj_bits_o[0 +: 32]     = 32'h0000_0073;
                if (!(trap_valid_i && oob_trap_i) && cfi_trap_valid_i) begin
                    inj_cfi_trap_o[0]    = 1'b1;
                    inj_cfi_kind_o[1:0]  = (cfi_trap_kind_i != 2'd0) ? cfi_trap_kind_i : 2'd3;
                end
            end else begin
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (!squash_younger_v && emit_valid_i[k]) begin
                        cls_v  = emit_class_i[k*3 +: 3];
                        rd_v   = map_reg6_to_rv5(emit_rd_i[k*6 +: 6]);
                        rs1_v  = map_reg6_to_rv5(emit_rs1_i[k*6 +: 6]);
                        rs2_v  = map_reg6_to_rv5(emit_rs2_i[k*6 +: 6]);
                        rs3_v  = map_reg6_to_rv5(emit_rs3_i[k*6 +: 6]);
                        op_v   = emit_op_i[k*6 +: 6];
                        msz_v  = emit_mem_size_i[k*3 +: 3];
                        aux_v  = emit_aux_ctrl_i[k*3 +: 3];
                        imm_v  = emit_imm_i[k*64 +: 64];
                        pc_v   = emit_pc_i[k*64 +: 64];
                        uimm_v = emit_use_imm_i[k];
                        amo_v  = emit_is_amo_i[k];
                        ext_v  = emit_is_ext_alu_i[k];
                        f0_v   = emit_op_flag0_i[k];
                        tag_v  = emit_tag_meta_i[k*8 +: 8];

                        is_sys_int_v  = !MUT_SKIP_SYS_INTERCEPT && (cls_v == UOP_SYSTEM) &&
                                        (emit_sys_intercept_i[k] || sys_intercept_mask_i[op_v[4:0]]);
                        is_cfi_lpad_v = cfi_trap_en_i && (cls_v == UOP_SYSTEM) && (op_v == SYS_OP_CFI_LPAD);
                        is_cfi_ss_v   = cfi_trap_en_i && (cls_v == UOP_SYSTEM) && (op_v == SYS_OP_CFI_SSPOP);
                        is_cfi_fail_v = emit_cfi_fail_i[k] || is_cfi_lpad_v || is_cfi_ss_v;
                        cfi_kind_v    = is_cfi_lpad_v ? 2'd1
                                      : (is_cfi_ss_v  ? 2'd2
                                      : ((aux_v[1:0] != 2'd0) ? aux_v[1:0] : 2'd3));

                        ctl_v         = '0;
                        ctl_v.valid   = 1'b1;
                        ctl_v.illegal = 1'b0;

                        if (is_sys_int_v) begin
                            // D3: Convert masked UOP_SYSTEM lane k in-place to EXC_VIRTUAL_INSN (cause=22),
                            // preserving older lanes 0..k-1 and squashing younger lanes k+1..EMIT_W-1.
                            ctl_v.is_system                  = 1'b1;
                            ctl_v.is_fetch_fault             = 1'b1;
                            ctl_v.fetch_fault_cause          = CAUSE_VIRTUAL_INSN;
                            inj_pc_o[int'(cnt_v)*XLEN +: XLEN]   = pc_v[XLEN-1:0];
                            inj_ctl_o[int'(cnt_v)*CTL_W +: CTL_W]= ctl_v;
                            inj_len_o[int'(cnt_v)*3 +: 3]        = 3'd4;
                            inj_bits_o[int'(cnt_v)*32 +: 32]     = 32'h0000_0073;
                            inj_sys_intercept_o[int'(cnt_v)]     = 1'b1;
                            cnt_v                                = cnt_v + CNT_W'(1);
                            squash_younger_v                     = 1'b1;
                        end else if (is_cfi_fail_v) begin
                            // D3: Generic CFI landing-pad / shadow-stack failure -> CAUSE_SW_CHECK (cause=18),
                            // preserving older lanes 0..k-1 and squashing younger lanes k+1..EMIT_W-1.
                            ctl_v.is_system                  = 1'b1;
                            ctl_v.is_fetch_fault             = 1'b1;
                            ctl_v.fetch_fault_cause          = CAUSE_SW_CHECK;
                            inj_pc_o[int'(cnt_v)*XLEN +: XLEN]   = pc_v[XLEN-1:0];
                            inj_ctl_o[int'(cnt_v)*CTL_W +: CTL_W]= ctl_v;
                            inj_len_o[int'(cnt_v)*3 +: 3]        = 3'd4;
                            inj_bits_o[int'(cnt_v)*32 +: 32]     = 32'h0000_0073;
                            inj_cfi_trap_o[int'(cnt_v)]          = 1'b1;
                            inj_cfi_kind_o[int'(cnt_v)*2 +: 2]   = cfi_kind_v;
                            cnt_v                                = cnt_v + CNT_W'(1);
                            squash_younger_v                     = 1'b1;
                        end else begin
                            ctl_v.rd      = rd_v;
                            ctl_v.rs1     = rs1_v;
                            ctl_v.rs2     = rs2_v;
                            ctl_v.rs3     = rs3_v;
                            ctl_v.imm     = imm_v;

                            case (cls_v)
                                UOP_ALU: begin
                                    ctl_v.uses_alu  = 1'b1;
                                    ctl_v.alu_op    = mosaic_pkg::alu_op_e'(op_v);
                                    ctl_v.uses_rs1  = 1'b1;
                                    ctl_v.uses_rs2  = !uimm_v;
                                    ctl_v.uses_imm  = uimm_v;
                                    ctl_v.reg_write = (rd_v != 5'd0);
                                end
                                UOP_MULDIV: begin
                                    ctl_v.is_muldiv = 1'b1;
                                    ctl_v.md_op     = mosaic_pkg::md_op_e'(op_v[2:0]);
                                    ctl_v.md_signed = !f0_v;
                                    ctl_v.md_w      = op_v[3];
                                    ctl_v.uses_rs1  = 1'b1;
                                    ctl_v.uses_rs2  = 1'b1;
                                    ctl_v.reg_write = (rd_v != 5'd0);
                                end
                                UOP_BRANCH: begin
                                    ctl_v.is_branch    = 1'b1;
                                    ctl_v.branch_funct = aux_v;
                                    ctl_v.uses_rs1     = 1'b1;
                                    ctl_v.uses_rs2     = 1'b1;
                                    ctl_v.uses_imm     = 1'b1;
                                    ctl_v.imm          = imm_v - pc_v;
                                end
                                UOP_LOAD: begin
                                    ctl_v.mem_kind   = amo_v ? mosaic_pkg::MEM_AMO : mosaic_pkg::MEM_LOAD;
                                    // Wave 19B D3 fix: allow 3'd4 (16B quadword, e.g., Zacas amocas.q)
                                    ctl_v.mem_size   = (msz_v <= 3'd4) ? msz_v : 3'd4;
                                    ctl_v.mem_signed = !f0_v;
                                    ctl_v.amo_op     = mosaic_pkg::amo_op_e'(op_v[3:0]);
                                    ctl_v.amo_aq     = emit_amo_aq_i[k];
                                    ctl_v.amo_rl     = emit_amo_rl_i[k];
                                    ctl_v.uses_rs1   = 1'b1;
                                    ctl_v.uses_rs2   = amo_v || (ext_v && (aux_v != 3'd0));
                                    ctl_v.uses_imm   = !amo_v;
                                    ctl_v.reg_write  = (rd_v != 5'd0);
                                    if (ext_v && (aux_v != 3'd0) && !amo_v) begin
                                        ctl_v.is_fused  = 1'b1;
                                        ctl_v.fus_kind  = 5'd4; // Zba scaled-index + LOAD
                                        ctl_v.fus_shamt = (aux_v <= 3'd3) ? aux_v[1:0] : 2'd0;
                                        ctl_v.fus_sh_uw = (aux_v == 3'd5);
                                        ctl_v.fus_len0  = 3'd4;
                                        ctl_v.imm       = 64'd0;
                                    end
                                end
                                UOP_STORE: begin
                                    ctl_v.mem_kind  = mosaic_pkg::MEM_STORE;
                                    // Wave 19B D3 fix: allow 3'd4 (16B quadword store)
                                    ctl_v.mem_size  = (msz_v <= 3'd4) ? msz_v : 3'd4;
                                    ctl_v.amo_rl    = emit_amo_rl_i[k];
                                    ctl_v.uses_rs1  = 1'b1;
                                    ctl_v.uses_rs2  = 1'b1;
                                    ctl_v.uses_imm  = 1'b1;
                                    if (ext_v && (aux_v != 3'd0)) begin
                                        ctl_v.is_fused  = 1'b1;
                                        ctl_v.fus_kind  = 5'd7; // Zba scaled-index + STORE
                                        ctl_v.fus_shamt = (aux_v <= 3'd3) ? aux_v[1:0] : 2'd0;
                                        ctl_v.fus_sh_uw = (aux_v == 3'd5);
                                        ctl_v.fus_len0  = 3'd4;
                                        ctl_v.uses_rs3  = 1'b1;
                                        ctl_v.imm       = 64'd0;
                                    end
                                end
                                UOP_SYSTEM: begin
                                    ctl_v.is_system = 1'b1;
                                    ctl_v.is_ecall  = (op_v == 6'd0);
                                    ctl_v.is_ebreak = (op_v == 6'd1);
                                end
                                default: begin
                                    ctl_v.uses_alu  = 1'b1;
                                    ctl_v.alu_op    = mosaic_pkg::ALU_ADD;
                                    ctl_v.uses_rs1  = 1'b1;
                                    ctl_v.uses_imm  = 1'b1;
                                    ctl_v.imm       = 64'd0;
                                end
                            endcase

                            inj_pc_o[int'(cnt_v)*XLEN +: XLEN]   = pc_v[XLEN-1:0];
                            inj_ctl_o[int'(cnt_v)*CTL_W +: CTL_W]= ctl_v;
                            inj_len_o[int'(cnt_v)*3 +: 3]        = 3'd4;
                            inj_bits_o[int'(cnt_v)*32 +: 32]     = 32'h0000_0013;
                            // D3: Clean pointer-tag / masking metadata passthrough aligned to compacted slot
                            if (ptr_mask_en_i) begin
                                inj_tag_valid_o[int'(cnt_v)]        = (cls_v == UOP_LOAD) || (cls_v == UOP_STORE) || (tag_v != 8'd0);
                                inj_tag_pmm_o[int'(cnt_v)*2 +: 2]   = ptr_pmm_i;
                                inj_tag_meta_o[int'(cnt_v)*8 +: 8]  = tag_v;
                            end
                            cnt_v = cnt_v + CNT_W'(1);
                        end
                    end
                end
                inj_valid_o = (cnt_v != '0);
                inj_count_o = cnt_v;
            end
        end
    end

endmodule
