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
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*inj_reg_ext_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_uv_upper_mode_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_is_uexit_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_uexit_reason_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_uexit_raw_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_is_call_native_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_fp80_meta_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_ztso_o*"
lint_off -rule PINMISSING -file "*" -match "*inj_sec_pc_delta_o*"
`verilog
`endif
`include "mosaic_pkg.sv"

module mosaic_chimera_uop_bridge #(
    parameter int unsigned EMIT_W     = 4,
    parameter int unsigned XLEN       = 64,
    parameter bit          REG_OUT_EN = 1'b0,
    localparam int unsigned CNT_W     = (EMIT_W <= 1) ? 1 : $clog2(EMIT_W + 1),
    localparam int unsigned YOSYS_CTL_W = 385,
`ifdef YOSYS
    localparam int unsigned CTL_W     = YOSYS_CTL_W
`else
    localparam int unsigned CTL_W     = $bits(mosaic_pkg::decode_ctl_t)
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
    input  logic [EMIT_W-1:0]           emit_op_flag1_i,
    input  logic                        trap_valid_i,
    input  logic                        oob_trap_i,
    input  logic [63:0]                 trap_pc_i,
    input  logic                        virtual_trap_i       = 1'b0,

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

    // Wave 22B: Exact 1..15B guest macro boundary & aux6 metadata (all safely defaulted -> 0 PINMISSING!)
    input  logic [EMIT_W*4-1:0]         emit_guest_len_i     = '0,
    input  logic [EMIT_W-1:0]           emit_macro_first_i   = {EMIT_W{1'b1}},
    input  logic [EMIT_W-1:0]           emit_macro_last_i    = {EMIT_W{1'b1}},
    input  logic [EMIT_W-1:0]           emit_wr_aux6_i       = '0,
    input  logic [EMIT_W-1:0]           emit_rd_aux6_i       = '0,
    input  logic [EMIT_W-1:0]           emit_no_irq_i        = '0,
    input  logic                        guest_meta_pack_en_i = 1'b0,
    input  logic                        vec_vlen256_en_i     = 1'b0,
    // W4 v4.0: 48-RAT disjoint-scratch & user-mode CHIMERA.UEXIT controls (defaulted -> 0 PINMISSING!)
    input  logic                        ext_rat_en_i         = 1'b0,
    input  logic                        uexit_en_i           = 1'b0,
    input  logic [7:0]                  trap_code_i          = 8'd0,
    // W4 v3.1 Unified: Per-uop FP80/MMX/FSH_HI16 metadata ({fp80_en, to_narrow, aux[1:0], mmx, fsh_hi16, pc[1:0]}),
    // per-uop ztso override, and D3 fused secondary PC delta (all safely defaulted to '0).
    input  logic [EMIT_W*8-1:0]         emit_fp80_meta_i     = '0,
    input  logic [EMIT_W-1:0]           emit_ztso_i          = '0,
    input  logic [EMIT_W*4-1:0]         emit_sec_pc_delta_i  = '0,

    // Wave 20A: Optional 1-Cycle Output Slice Register Handshake (REG_OUT_EN=1 breaks 130nm UOC->Bridge->IQ path)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                        clk_i                = 1'b0,
    input  logic                        rst_n_i              = 1'b1,
    input  logic                        flush_i              = 1'b0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic                        inj_ready_i          = 1'b1,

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
    output logic [EMIT_W*8-1:0]         inj_tag_meta_o,
    output logic [EMIT_W*4-1:0]         inj_reg_ext_o,
    output logic [EMIT_W*2-1:0]         inj_uv_upper_mode_o,
    output logic [EMIT_W-1:0]           inj_is_uexit_o,
    output logic [7:0]                  inj_uexit_reason_o,
    output logic [31:0]                 inj_uexit_raw_o,
    output logic [EMIT_W-1:0]           inj_is_call_native_o,
    output logic [EMIT_W*8-1:0]         inj_fp80_meta_o,
    output logic [EMIT_W-1:0]           inj_ztso_o,
    output logic [EMIT_W*4-1:0]         inj_sec_pc_delta_o,
    output logic                        emit_ready_o
`ifdef MOSAIC_CHIMERA_V25_EXT_PORTS
    ,
    output logic [EMIT_W*4-1:0]         inj_guest_len_o,
    output logic [EMIT_W-1:0]           inj_macro_first_o,
    output logic [EMIT_W-1:0]           inj_macro_last_o,
    output logic [EMIT_W-1:0]           inj_wr_aux6_o,
    output logic [EMIT_W-1:0]           inj_rd_aux6_o
`endif
);

`ifndef YOSYS
    // ARCH-P2-02: Compile-time guard catching any YOSYS_CTL_W vs decode_ctl_t drift immediately
    if ($bits(mosaic_pkg::decode_ctl_t) != YOSYS_CTL_W) begin : g_err_ctl_w_mismatch
        $error("mosaic_chimera_uop_bridge: YOSYS_CTL_W (%0d) != $bits(mosaic_pkg::decode_ctl_t) (%0d)",
               YOSYS_CTL_W, $bits(mosaic_pkg::decode_ctl_t));
    end
`endif

    localparam logic [2:0] UOP_ALU            = 3'd0;
    localparam logic [2:0] UOP_BRANCH         = 3'd1;
    localparam logic [2:0] UOP_MULDIV         = 3'd2;
    localparam logic [2:0] UOP_LOAD           = 3'd3;
    localparam logic [2:0] UOP_STORE          = 3'd4;
    localparam logic [2:0] UOP_SYSTEM         = 3'd5;
    localparam logic [2:0] UOP_FP             = 3'd6;
    localparam logic [2:0] UOP_VEC            = 3'd7;

    localparam logic [3:0] AMO_OP_CAS_CODE    = 4'd9;  // Matches mosaic_uop_pkg::AMO_OP_CAS

    localparam logic [4:0] CAUSE_ILLEGAL_INSN = 5'd2;
    localparam logic [4:0] CAUSE_LOAD_ACCESS  = 5'd5;
    localparam logic [4:0] CAUSE_SW_CHECK     = 5'd18; // Generic CFI landing-pad / shadow-stack fault
    localparam logic [4:0] CAUSE_VIRTUAL_INSN = 5'd22; // RVA23 H-ext virtual-instruction VM-Exit

    localparam logic [5:0] SYS_OP_UEXIT       = 6'd6;  // W4 v4.0: User-mode 4-cycle CHIMERA.UEXIT
    localparam logic [5:0] SYS_OP_CALL_NATIVE = 6'd7;  // W4 v3.1 Phase 4B: U -> U 1-cycle CALL_NATIVE (x2 <-> e6 swap)
    localparam logic [5:0] SYS_OP_CFI_LPAD    = 6'd18; // Translated CFI landing-pad check failure
    localparam logic [5:0] SYS_OP_CFI_SSPOP   = 6'd19; // Translated CFI shadow-stack check failure

    // Vector execution family & class constants matching mosaic_core decode_ctl_t
    localparam logic [4:0] VOPC_IVV           = 5'd0;
    localparam logic [4:0] VOPC_IMUL          = 5'd1;
    localparam logic [4:0] VOPC_IWIDE         = 5'd3;
    localparam logic [4:0] VOPC_VRED          = 5'd6;
    localparam logic [4:0] VOPC_VMASK         = 5'd7;
    localparam logic [4:0] VOPC_VSLIDE        = 5'd9;
    localparam logic [4:0] VOPC_VFP           = 5'd10;
    localparam logic [4:0] VOPC_VLOAD         = 5'd13;
    localparam logic [4:0] VOPC_VSTORE        = 5'd14;
    localparam logic [4:0] VOPC_VSET          = 5'd16;

    localparam logic [4:0] VECFP_ELEM         = 5'd0;
    localparam logic [4:0] VECFP_MINMAX       = 5'd1;
    localparam logic [4:0] VECFP_SQRT         = 5'd10;
    localparam logic [4:0] VECFP_FMA          = 5'd11;
    localparam logic [4:0] VECFP_MISC         = 5'd13;

`ifdef MOSAIC_DUALFE_MUTANT_SKIP_SYS_INTERCEPT
    localparam bit MUT_SKIP_SYS_INTERCEPT = 1'b1;
`else
    localparam bit MUT_SKIP_SYS_INTERCEPT = 1'b0;
`endif

    // Map 6-bit symbolic Chimera register IDs (0..31 arch, 32..47 extended/temps):
    //   - Legacy 32-reg mode (`ext_en == 0`): 32..39 -> x24..x31, 40..47 -> x16..x23
    //   - 48-RAT disjoint mode (`ext_en == 1`): 32..47 -> {1'b1, r6[3:0]} (16..31, ALWAYS != 0)
    //     paired with sideband `ext = 1'b1` so e0..e15 never collide with x0 or x16..x31!
    function automatic logic [4:0] map_reg6_to_rv5(input logic [5:0] r6, input logic ext_en);
        if (!r6[5]) begin
            map_reg6_to_rv5 = r6[4:0];
        end else if (ext_en) begin
            map_reg6_to_rv5 = {1'b1, r6[3:0]};
        end else begin
            // 32..39 -> x24..x31 (s8..s11, t3..t6); 40..47 -> x16..x23 (a6..a7, s2..s7)
            map_reg6_to_rv5 = r6[3] ? (5'd16 + {2'b00, r6[2:0]}) : (5'd24 + {2'b00, r6[2:0]});
        end
    endfunction

    // Internal combinational bridge bundle (fed directly to outputs or 1-cycle slice when REG_OUT_EN=1)
    logic                        comb_inj_en_c;
    logic                        comb_inj_valid_c;
    logic [CNT_W-1:0]            comb_inj_count_c;
    logic [EMIT_W*XLEN-1:0]      comb_inj_pc_c;
    logic [EMIT_W*CTL_W-1:0]     comb_inj_ctl_c;
    logic [EMIT_W*3-1:0]         comb_inj_len_c;
    logic [EMIT_W*32-1:0]        comb_inj_bits_c;
    logic [EMIT_W-1:0]           comb_inj_sys_intercept_c;
    logic [EMIT_W-1:0]           comb_inj_cfi_trap_c;
    logic [EMIT_W*2-1:0]         comb_inj_cfi_kind_c;
    logic [EMIT_W-1:0]           comb_inj_tag_valid_c;
    logic [EMIT_W*2-1:0]         comb_inj_tag_pmm_c;
    logic [EMIT_W*8-1:0]         comb_inj_tag_meta_c;
    logic [EMIT_W*4-1:0]         comb_inj_reg_ext_c;
    logic [EMIT_W*2-1:0]         comb_inj_uv_upper_mode_c;
    logic [EMIT_W-1:0]           comb_inj_is_uexit_c;
    logic [7:0]                  comb_inj_uexit_reason_c;
    logic [31:0]                 comb_inj_uexit_raw_c;
    logic [EMIT_W-1:0]           comb_inj_is_call_native_c;
    logic [EMIT_W*8-1:0]         comb_inj_fp80_meta_c;
    logic [EMIT_W-1:0]           comb_inj_ztso_c;
    logic [EMIT_W*4-1:0]         comb_inj_sec_pc_delta_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [EMIT_W*4-1:0]         comb_inj_guest_len_c;
    logic [EMIT_W-1:0]           comb_inj_macro_first_c;
    logic [EMIT_W-1:0]           comb_inj_macro_last_c;
    logic [EMIT_W-1:0]           comb_inj_wr_aux6_c;
    logic [EMIT_W-1:0]           comb_inj_rd_aux6_c;
    /* verilator lint_on UNUSEDSIGNAL */

    assign comb_inj_en_c = chimera_active_i;

    always_comb begin : comb_bridge
        logic [CNT_W-1:0]        cnt_v;
        mosaic_pkg::decode_ctl_t ctl_v;
        logic [2:0]              cls_v;
        logic [1:0]              dom_v;
        logic [4:0]              rd_v, rs1_v, rs2_v, rs3_v;
        logic                    rd_ext_v, rs1_ext_v, rs2_ext_v, rs3_ext_v;
        logic [1:0]              uv_up_v;
        logic                    is_uexit_v;
        logic                    is_call_native_v;
        logic [1:0]              flag_wr_mode_v;
        logic [1:0]              mem_seg_sel_v;
        logic                    mem_addr32_v, is_mem_uop_v;
        logic [2:0]              mem_sec_delta_v;
        logic [7:0]              uexit_reason_v;
        logic [31:0]             uexit_raw_v;
        logic [5:0]              op_v;
        logic [2:0]              msz_v, aux_v;
        logic [63:0]             imm_v, pc_v;
        logic [63:0]             solo_cfi_pc_v;
        logic                    uimm_v, amo_v, ext_v, f0_v, f1_v;
        logic [7:0]              tag_v;
        logic [3:0]              glen_v;
        logic                    mfirst_v, mlast_v, waux_v, raux_v;
        logic [31:0]             meta_bits_v;
        logic                    squash_younger_v;
        logic                    is_sys_int_v;
        logic                    is_cfi_lpad_v;
        logic                    is_cfi_ss_v;
        logic                    is_cfi_fail_v;
        logic [1:0]              cfi_kind_v;
        logic                    lane_illegal_v;
        logic                    fp_rm_bad_v;
        logic                    is_cas_q_v;
        logic [7:0]              fp80_meta_v;
        logic                    fp80_en_v;
        logic [1:0]              fp80_aux_v;
        logic                    fsh_hi16_v;

        comb_inj_valid_c         = 1'b0;
        comb_inj_count_c         = '0;
        comb_inj_pc_c            = '0;
        comb_inj_ctl_c           = '0;
        comb_inj_len_c           = '0;
        comb_inj_bits_c          = '0;
        comb_inj_sys_intercept_c = '0;
        comb_inj_cfi_trap_c      = '0;
        comb_inj_cfi_kind_c      = '0;
        comb_inj_tag_valid_c     = '0;
        comb_inj_tag_pmm_c       = '0;
        comb_inj_tag_meta_c      = '0;
        comb_inj_reg_ext_c       = '0;
        comb_inj_uv_upper_mode_c = '0;
        comb_inj_is_uexit_c       = '0;
        comb_inj_uexit_reason_c   = 8'd0;
        comb_inj_uexit_raw_c      = 32'd0;
        comb_inj_is_call_native_c = '0;
        comb_inj_fp80_meta_c      = '0;
        comb_inj_ztso_c           = '0;
        comb_inj_sec_pc_delta_c   = '0;
        comb_inj_guest_len_c     = '0;
        comb_inj_macro_first_c   = '0;
        comb_inj_macro_last_c    = '0;
        comb_inj_wr_aux6_c       = '0;
        comb_inj_rd_aux6_c       = '0;
        cnt_v                    = '0;
        ctl_v                    = '0;
        cls_v                    = 3'd0;
        dom_v                    = 2'd0;
        rd_v                     = 5'd0;
        rs1_v                    = 5'd0;
        rs2_v                    = 5'd0;
        rs3_v                    = 5'd0;
        rd_ext_v                 = 1'b0;
        rs1_ext_v                = 1'b0;
        rs2_ext_v                = 1'b0;
        rs3_ext_v                = 1'b0;
        uv_up_v                  = 2'd0;
        is_uexit_v               = 1'b0;
        is_call_native_v         = 1'b0;
        flag_wr_mode_v           = 2'b00;
        mem_seg_sel_v            = 2'b00;
        mem_addr32_v             = 1'b0;
        is_mem_uop_v             = 1'b0;
        mem_sec_delta_v          = 3'd0;
        uexit_reason_v           = 8'd0;
        uexit_raw_v              = 32'd0;
        op_v                     = 6'd0;
        msz_v                    = 3'd0;
        aux_v                    = 3'd0;
        imm_v                    = 64'd0;
        pc_v                     = 64'd0;
        solo_cfi_pc_v            = 64'd0;
        uimm_v                   = 1'b0;
        amo_v                    = 1'b0;
        ext_v                    = 1'b0;
        f0_v                     = 1'b0;
        f1_v                     = 1'b0;
        tag_v                    = 8'd0;
        glen_v                   = 4'd4;
        mfirst_v                 = 1'b1;
        mlast_v                  = 1'b1;
        waux_v                   = 1'b0;
        raux_v                   = 1'b0;
        meta_bits_v              = 32'h0000_0013;
        squash_younger_v         = 1'b0;
        is_sys_int_v             = 1'b0;
        is_cfi_lpad_v            = 1'b0;
        is_cfi_ss_v              = 1'b0;
        is_cfi_fail_v            = 1'b0;
        cfi_kind_v               = 2'd0;
        lane_illegal_v           = 1'b0;
        fp_rm_bad_v              = 1'b0;
        is_cas_q_v               = 1'b0;
        fp80_meta_v              = 8'd0;
        fp80_en_v                = 1'b0;
        fp80_aux_v               = 2'd0;
        fsh_hi16_v               = 1'b0;

        if (chimera_active_i) begin
            if (trap_valid_i || cfi_trap_valid_i) begin
                // ARCH-P0-09(b): Strict trap priority:
                //   1) trap_valid_i && oob_trap_i  -> CAUSE_LOAD_ACCESS (trap_pc_i)
                //   2) trap_valid_i && !oob_trap_i -> CAUSE_ILLEGAL_INSN (trap_pc_i)
                //      (NEVER overwritten by concurrent cfi_trap_valid_i!)
                //   3) !trap_valid_i && cfi_trap_valid_i -> CAUSE_SW_CHECK
                //      with guaranteed valid PC (trap_pc_i if non-zero, else oldest valid lane PC)
                solo_cfi_pc_v = emit_pc_i[0 +: 64];
                for (int unsigned kp = EMIT_W; kp > 0; kp = kp - 1) begin
                    if (emit_valid_i[kp - 1]) begin
                        solo_cfi_pc_v = emit_pc_i[(kp - 1)*64 +: 64];
                    end
                end
                if (trap_pc_i != 64'd0) begin
                    solo_cfi_pc_v = trap_pc_i;
                end

                ctl_v                   = '0;
                ctl_v.valid             = 1'b1;
                ctl_v.illegal           = 1'b0;
                if (trap_valid_i && !oob_trap_i && !virtual_trap_i && uexit_en_i &&
                    (trap_code_i != 8'd5) && (trap_code_i != 8'd24) &&
                    (trap_code_i != 8'd26) && (trap_code_i != 8'd27)) begin
                    // W4 v4.0: Non-OOB pack fallback / undef template in U-mode with
                    // uchimera_handler != 0 routes to 4-cycle CHIMERA.UEXIT (zero kernel trap!).
                    // Security boundary: oob_trap_i (I08 bounds), FAULT_EXEC_PERM (5),
                    // FAULT_LINMEM_OOB (24), FAULT_CSTACK_* (26/27) & cfi_trap_valid_i ALWAYS trap S/M!
                    ctl_v.uses_alu          = 1'b1;
                    ctl_v.alu_op            = mosaic_pkg::ALU_ADD;
                    ctl_v.uses_imm          = 1'b1;
                    comb_inj_is_uexit_c[0]  = 1'b1;
                    comb_inj_uexit_reason_c = (trap_code_i != 8'd0) ? trap_code_i : 8'd20;
                    comb_inj_uexit_raw_c    = 32'd0;
                end else begin
                    ctl_v.is_system         = 1'b1;
                    ctl_v.is_fetch_fault    = 1'b1;
                    ctl_v.fetch_fault_cause = (trap_valid_i && oob_trap_i)     ? CAUSE_LOAD_ACCESS
                                            : (trap_valid_i && virtual_trap_i) ? CAUSE_VIRTUAL_INSN
                                            : (trap_valid_i                    ? CAUSE_ILLEGAL_INSN
                                                                               : CAUSE_SW_CHECK);
                end
                comb_inj_valid_c           = 1'b1;
                comb_inj_count_c           = CNT_W'(1);
                comb_inj_pc_c[0 +: XLEN]   = trap_valid_i ? trap_pc_i[XLEN-1:0] : solo_cfi_pc_v[XLEN-1:0];
                comb_inj_ctl_c[0 +: CTL_W] = ctl_v;
                comb_inj_len_c[0 +: 3]     = 3'd4;
                comb_inj_bits_c[0 +: 32]   = comb_inj_is_uexit_c[0]
                                             ? 32'h4348_00C4 : 32'h0000_0073;
                comb_inj_guest_len_c[3:0]  = 4'd4;
                comb_inj_macro_first_c[0]  = 1'b1;
                comb_inj_macro_last_c[0]   = 1'b1;
                if (!trap_valid_i && cfi_trap_valid_i) begin
                    comb_inj_cfi_trap_c[0]   = 1'b1;
                    comb_inj_cfi_kind_c[1:0] = (cfi_trap_kind_i != 2'd0) ? cfi_trap_kind_i : 2'd3;
                end
            end else begin
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (!squash_younger_v && emit_valid_i[k]) begin
                        cls_v     = emit_class_i[k*3 +: 3];
                        dom_v     = emit_domain_i[k*2 +: 2];
                        rd_v      = map_reg6_to_rv5(emit_rd_i[k*6 +: 6],  ext_rat_en_i);
                        rs1_v     = map_reg6_to_rv5(emit_rs1_i[k*6 +: 6], ext_rat_en_i);
                        rs2_v     = map_reg6_to_rv5(emit_rs2_i[k*6 +: 6], ext_rat_en_i);
                        rs3_v     = map_reg6_to_rv5(emit_rs3_i[k*6 +: 6], ext_rat_en_i);
                        rd_ext_v  = ext_rat_en_i && emit_rd_i[k*6 + 5];
                        rs1_ext_v = ext_rat_en_i && emit_rs1_i[k*6 + 5];
                        rs2_ext_v = ext_rat_en_i && emit_rs2_i[k*6 + 5];
                        rs3_ext_v = ext_rat_en_i && emit_rs3_i[k*6 + 5];
                        uv_up_v        = 2'd0;
                        is_uexit_v     = 1'b0;
                        is_call_native_v = 1'b0;
                        flag_wr_mode_v = 2'b00;
                        mem_seg_sel_v  = 2'b00;
                        mem_addr32_v   = 1'b0;
                        mem_sec_delta_v = 3'd0;
                        uexit_reason_v = 8'd0;
                        uexit_raw_v    = 32'd0;
                        op_v   = emit_op_i[k*6 +: 6];
                        msz_v  = emit_mem_size_i[k*3 +: 3];
                        aux_v  = emit_aux_ctrl_i[k*3 +: 3];
                        imm_v  = emit_imm_i[k*64 +: 64];
                        pc_v   = emit_pc_i[k*64 +: 64];
                        uimm_v = emit_use_imm_i[k];
                        amo_v  = emit_is_amo_i[k];
                        ext_v  = emit_is_ext_alu_i[k];
                        f0_v     = emit_op_flag0_i[k];
                        f1_v     = emit_op_flag1_i[k];
                        tag_v    = emit_tag_meta_i[k*8 +: 8];
                        glen_v   = (emit_guest_len_i[k*4 +: 4] != 4'd0) ? emit_guest_len_i[k*4 +: 4] : 4'd4;
                        mfirst_v = emit_macro_first_i[k];
                        mlast_v  = emit_macro_last_i[k];
                        waux_v   = emit_wr_aux6_i[k];
                        raux_v   = emit_rd_aux6_i[k];
                        fp80_meta_v = emit_fp80_meta_i[k*8 +: 8];
                        fp80_en_v   = fp80_meta_v[7];
                        fp80_aux_v  = fp80_meta_v[5:4];
                        fsh_hi16_v  = fp80_meta_v[2];

                        // ARCH-P0-09(c): Guard sys_intercept_mask_i indexing with !op_v[5] (zero 32..63 aliasing!)
                        is_sys_int_v  = !MUT_SKIP_SYS_INTERCEPT && (cls_v == UOP_SYSTEM) &&
                                        (emit_sys_intercept_i[k] || (!op_v[5] && sys_intercept_mask_i[op_v[4:0]]));
                        is_cfi_lpad_v = cfi_trap_en_i && (cls_v == UOP_SYSTEM) && (op_v == SYS_OP_CFI_LPAD);
                        is_cfi_ss_v   = cfi_trap_en_i && (cls_v == UOP_SYSTEM) && (op_v == SYS_OP_CFI_SSPOP);
                        is_cfi_fail_v = emit_cfi_fail_i[k] || is_cfi_lpad_v || is_cfi_ss_v;
                        cfi_kind_v    = is_cfi_lpad_v ? 2'd1
                                      : (is_cfi_ss_v  ? 2'd2
                                      : ((aux_v[1:0] != 2'd0) ? aux_v[1:0] : 2'd3));

                        ctl_v          = '0;
                        ctl_v.valid    = 1'b1;
                        ctl_v.illegal  = 1'b0;
                        lane_illegal_v = 1'b0;
                        fp_rm_bad_v    = (aux_v == 3'b101) || (aux_v == 3'b110);
                        is_cas_q_v     = amo_v && (op_v[3:0] == AMO_OP_CAS_CODE) && (msz_v == 3'd4);

                        if (is_sys_int_v) begin
                            // D3: Convert masked UOP_SYSTEM lane k in-place to EXC_VIRTUAL_INSN (cause=22),
                            // preserving older lanes 0..k-1 and squashing younger lanes k+1..EMIT_W-1.
                            ctl_v.is_system                          = 1'b1;
                            ctl_v.is_fetch_fault                     = 1'b1;
                            ctl_v.fetch_fault_cause                  = CAUSE_VIRTUAL_INSN;
                            meta_bits_v                              = {16'h4348, 3'd0, 1'b1, raux_v, waux_v, 1'b1, 1'b1, 4'd0, glen_v};
                            comb_inj_pc_c[int'(cnt_v)*XLEN +: XLEN]  = pc_v[XLEN-1:0];
                            comb_inj_ctl_c[int'(cnt_v)*CTL_W +: CTL_W] = ctl_v;
                            comb_inj_len_c[int'(cnt_v)*3 +: 3]       = 3'd4;
                            comb_inj_bits_c[int'(cnt_v)*32 +: 32]    = guest_meta_pack_en_i ? meta_bits_v : 32'h0000_0073;
                            comb_inj_sys_intercept_c[int'(cnt_v)]    = 1'b1;
                            comb_inj_guest_len_c[int'(cnt_v)*4 +: 4] = glen_v;
                            comb_inj_macro_first_c[int'(cnt_v)]      = 1'b1;
                            comb_inj_macro_last_c[int'(cnt_v)]       = 1'b1;
                            comb_inj_wr_aux6_c[int'(cnt_v)]          = 1'b0;
                            comb_inj_rd_aux6_c[int'(cnt_v)]          = 1'b0;
                            cnt_v                                    = cnt_v + CNT_W'(1);
                            squash_younger_v                         = 1'b1;
                        end else if (is_cfi_fail_v) begin
                            // D3: Generic CFI landing-pad / shadow-stack failure -> CAUSE_SW_CHECK (cause=18),
                            // preserving older lanes 0..k-1 and squashing younger lanes k+1..EMIT_W-1.
                            ctl_v.is_system                          = 1'b1;
                            ctl_v.is_fetch_fault                     = 1'b1;
                            ctl_v.fetch_fault_cause                  = CAUSE_SW_CHECK;
                            comb_inj_pc_c[int'(cnt_v)*XLEN +: XLEN]  = pc_v[XLEN-1:0];
                            comb_inj_ctl_c[int'(cnt_v)*CTL_W +: CTL_W] = ctl_v;
                            comb_inj_len_c[int'(cnt_v)*3 +: 3]       = 3'd4;
                            comb_inj_bits_c[int'(cnt_v)*32 +: 32]    = 32'h0000_0073;
                            comb_inj_cfi_trap_c[int'(cnt_v)]         = 1'b1;
                            comb_inj_cfi_kind_c[int'(cnt_v)*2 +: 2]  = cfi_kind_v;
                            comb_inj_guest_len_c[int'(cnt_v)*4 +: 4] = glen_v;
                            comb_inj_macro_first_c[int'(cnt_v)]      = 1'b1;
                            comb_inj_macro_last_c[int'(cnt_v)]       = 1'b1;
                            cnt_v                                    = cnt_v + CNT_W'(1);
                            squash_younger_v                         = 1'b1;
                        end else begin
                            ctl_v.rd      = rd_v;
                            ctl_v.rs1     = rs1_v;
                            ctl_v.rs2     = rs2_v;
                            ctl_v.rs3     = rs3_v;
                            ctl_v.imm     = imm_v;

                            case (cls_v)
                                UOP_ALU: begin
                                    if (ext_v && uimm_v && (emit_rs2_i[k*6 +: 6] == 6'd0) &&
                                        (((op_v == 6'd59) && (emit_rd_i[k*6 +: 6] == 6'd0)) ||
                                         ((op_v == 6'd60) && f1_v && !emit_rd_i[k*6 + 5]))) begin
                                        // Wave 25 P4/P6: Route `tag_guard_eq` (59) & `fold_csum` (60)
                                        // via cluster shared operand port (`MD_MULH` avoids MAC pair fusion)
                                        // into `mosaic_core`'s 1-cycle `mosaic_alu` extension hook!
                                        ctl_v.is_muldiv = 1'b1;
                                        ctl_v.md_op     = mosaic_pkg::MD_MULH;
                                        ctl_v.uses_rs1  = 1'b1;
                                        ctl_v.uses_rs2  = !uimm_v;
                                        ctl_v.uses_imm  = uimm_v;
                                        if (op_v == 6'd59) begin
                                            ctl_v.rd        = 5'd0;
                                            ctl_v.reg_write = 1'b0;
                                        end else begin
                                            ctl_v.reg_write = (rd_v != 5'd0);
                                        end
                                    end else if (ext_v && (op_v == 6'd46)) begin
                                        // Generic 32-bit zero-extend (`ALU_ADD_UW rd, rs1, zero`)
                                        ctl_v.uses_alu  = 1'b1;
                                        ctl_v.alu_op    = mosaic_pkg::ALU_ADD_UW;
                                        ctl_v.uses_rs1  = 1'b1;
                                        ctl_v.uses_rs2  = 1'b0;
                                        ctl_v.uses_imm  = 1'b0;
                                        ctl_v.rs2       = 5'd0;
                                        ctl_v.reg_write = (rd_v != 5'd0);
                                    end else if (ext_v && ((op_v == 6'd50) || (op_v == 6'd51))) begin
                                        // W4 v3.1 Phase 4B (R01==0): Generic SPAZO-only ADD/SUB
                                        // (preserves CF in dual-flag rename pool; e.g. INC/DEC)
                                        ctl_v.uses_alu     = 1'b1;
                                        ctl_v.alu_op       = (op_v == 6'd50)
                                                           ? (f0_v ? mosaic_pkg::ALU_ADDW : mosaic_pkg::ALU_ADD)
                                                           : (f0_v ? mosaic_pkg::ALU_SUBW : mosaic_pkg::ALU_SUB);
                                        ctl_v.branch_funct = aux_v;
                                        ctl_v.uses_rs1     = 1'b1;
                                        ctl_v.uses_rs2     = !uimm_v;
                                        ctl_v.uses_imm     = uimm_v;
                                        ctl_v.reg_write    = (rd_v != 5'd0);
                                        flag_wr_mode_v     = 2'b01; // SPAZO only (wr_cf=0, wr_spazo=waux_v)
                                    end else if (ext_v && (op_v == 6'd52)) begin
                                        // W4 v3.1 Phase 4B (R01==0): Generic CF-only set/clear
                                        // (preserves SPAZO in dual-flag rename pool; imm[0] -> new CF)
                                        ctl_v.uses_alu     = 1'b1;
                                        ctl_v.alu_op       = mosaic_pkg::ALU_PASSB;
                                        ctl_v.branch_funct = 3'd1;
                                        ctl_v.rd           = 5'd0;
                                        ctl_v.rs1          = 5'd0;
                                        ctl_v.rs2          = 5'd0;
                                        ctl_v.uses_rs1     = 1'b0;
                                        ctl_v.uses_rs2     = 1'b0;
                                        ctl_v.uses_imm     = 1'b1;
                                        ctl_v.reg_write    = 1'b0;
                                        rd_ext_v           = 1'b0;
                                        rs1_ext_v          = 1'b0;
                                        rs2_ext_v          = 1'b0;
                                        flag_wr_mode_v     = 2'b10; // CF only (wr_cf=waux_v, wr_spazo=0)
                                    end else if (ext_v &&
                                                 ((op_v == 6'd49) || (op_v >= 6'd56))) begin
                                        // Generic 1-cycle 32b/64b relational set-0/1 (`branch_funct = 3'd6`)
                                        ctl_v.uses_alu     = 1'b1;
                                        ctl_v.branch_funct = 3'd6;
                                        ctl_v.uses_rs1     = 1'b1;
                                        ctl_v.uses_rs2     = !uimm_v && (op_v != 6'd59);
                                        ctl_v.uses_imm     = uimm_v && (op_v != 6'd59);
                                        ctl_v.reg_write    = (rd_v != 5'd0);
                                        case (op_v)
                                            6'd60:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b00, f0_v, 3'd0}); // EQ
                                            6'd61:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b00, f0_v, 3'd1}); // NE
                                            6'd56:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b00, f0_v, 3'd4}); // GE_S
                                            6'd49:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b00, f0_v, 3'd5}); // GE_U
                                            6'd62:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b00, f0_v, 3'd6}); // GT_S
                                            6'd63:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b00, f0_v, 3'd7}); // GT_U
                                            6'd58:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b01, f0_v, 3'd0}); // LE_S
                                            6'd57:   ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b01, f0_v, 3'd1}); // LE_U
                                            default: ctl_v.alu_op = mosaic_pkg::alu_op_e'({2'b01, f0_v, 3'd2}); // EQZ (59)
                                        endcase
                                    end else if (!ext_v && f0_v && (aux_v == 3'd0) &&
                                                 ((op_v == mosaic_pkg::ALU_SLT) || (op_v == mosaic_pkg::ALU_SLTU))) begin
                                        // Generic 32-bit SLT / SLTU (`branch_funct = 3'd6`)
                                        ctl_v.uses_alu     = 1'b1;
                                        ctl_v.branch_funct = 3'd6;
                                        ctl_v.alu_op       = mosaic_pkg::alu_op_e'({2'b00, 1'b1,
                                                                (op_v == mosaic_pkg::ALU_SLTU) ? 3'd3 : 3'd2});
                                        ctl_v.uses_rs1     = 1'b1;
                                        ctl_v.uses_rs2     = !uimm_v;
                                        ctl_v.uses_imm     = uimm_v;
                                        ctl_v.reg_write    = (rd_v != 5'd0);
                                    end else begin
                                        ctl_v.uses_alu     = 1'b1;
                                        ctl_v.alu_op       = mosaic_pkg::alu_op_e'(op_v);
                                        ctl_v.branch_funct = ext_v ? 3'd0
                                                           : ((f0_v && (aux_v == 3'd0) &&
                                                               ((op_v == mosaic_pkg::ALU_XOR) ||
                                                                (op_v == mosaic_pkg::ALU_OR)  ||
                                                                (op_v == mosaic_pkg::ALU_AND))) ? 3'd4 : aux_v);
                                        ctl_v.uses_rs1     = 1'b1;
                                        ctl_v.uses_rs2     = !uimm_v;
                                        ctl_v.uses_imm     = uimm_v;
                                        ctl_v.reg_write    = (rd_v != 5'd0);
                                    end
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
                                    if (op_v == 6'd4) begin
                                        // Generic PC-relative direct jump / call
                                        ctl_v.is_jal       = 1'b1;
                                        ctl_v.writes_link  = 1'b1;
                                        ctl_v.reg_write    = (rd_v != 5'd0);
                                        ctl_v.branch_funct = aux_v;
                                        ctl_v.uses_imm     = 1'b1;
                                        ctl_v.imm          = imm_v - pc_v;
                                    end else if (op_v == 6'd5) begin
                                        // Generic register-indirect jump / call / return
                                        ctl_v.is_jalr      = 1'b1;
                                        ctl_v.writes_link  = 1'b1;
                                        ctl_v.reg_write    = (rd_v != 5'd0);
                                        ctl_v.branch_funct = aux_v;
                                        ctl_v.uses_rs1     = 1'b1;
                                        ctl_v.uses_imm     = 1'b1;
                                        ctl_v.imm          = imm_v;
                                    end else begin
                                        ctl_v.is_branch    = 1'b1;
                                        ctl_v.branch_funct = aux_v;
                                        ctl_v.alu_op       = mosaic_pkg::alu_op_e'({4'd0, (op_v == 6'd1), f1_v});
                                        ctl_v.uses_rs1     = 1'b1;
                                        ctl_v.uses_rs2     = 1'b1;
                                        ctl_v.uses_imm     = 1'b1;
                                        ctl_v.imm          = imm_v - pc_v;
                                    end
                                end
                                UOP_LOAD: begin
                                    // ARCH-P0-03: Allow mem_size=3'd4 (16B) STRICTLY ONLY for aligned
                                    // Zacas amocas.q (amo_v && amo_op==AMO_OP_CAS && even rd & rs2);
                                    // odd amocas.q traps illegal; all regular loads & non-CAS AMOs clamp <= 3'd3
                                    // so size[2]==1 NEVER aliases cbo.inval in mosaic_core/mosaic_lsu_endpoint!
                                    if (is_cas_q_v && (rd_v[0] || rs2_v[0])) begin
                                        lane_illegal_v = 1'b1;
                                    end else begin
                                        ctl_v.mem_kind   = amo_v ? mosaic_pkg::MEM_AMO : mosaic_pkg::MEM_LOAD;
                                        ctl_v.mem_size   = is_cas_q_v ? 3'd4
                                                         : ((msz_v <= 3'd3) ? msz_v : 3'd3);
                                        ctl_v.mem_signed = (!amo_v && (op_v != 6'd0) && (op_v[5:4] == 2'b00)) ? f1_v : !f0_v;
                                        if (!amo_v && (op_v[5:4] == 2'b11)) begin
                                            mem_seg_sel_v = op_v[1:0];
                                            mem_addr32_v  = op_v[2] || (op_v[1:0] == 2'b11);
                                        end else if (!amo_v && (op_v[5:4] == 2'b10)) begin
                                            mem_sec_delta_v = op_v[2:0];
                                        end
                                        ctl_v.amo_op     = mosaic_pkg::amo_op_e'(op_v[3:0]);
                                        ctl_v.amo_aq     = emit_amo_aq_i[k];
                                        ctl_v.amo_rl     = emit_amo_rl_i[k];
                                        ctl_v.uses_rs1   = 1'b1;
                                        ctl_v.uses_rs2   = amo_v || (ext_v && (aux_v != 3'd0));
                                        ctl_v.uses_imm   = !amo_v;
                                        if (!amo_v && (dom_v == 2'd1)) begin
                                            // W4 v4.0: Native scalar FP load (FLW/FLD/FLH -> UVRF)
                                            ctl_v.fp_dst_fp         = 1'b1;
                                            ctl_v.fp_fmt            = (msz_v == 3'd2);
                                            ctl_v.reg_write         = 1'b1;
                                            ctl_v.fp_modifies_state = 1'b1;
                                            ctl_v.rd                = emit_rd_i[k*6 +: 5];
                                            rd_ext_v                = 1'b0;
                                            uv_up_v                 = (!ext_v && aux_v[2] && (aux_v[1:0] <= 2'd2)) ? aux_v[1:0] : 2'd0;
                                        end else begin
                                            ctl_v.reg_write  = (rd_v != 5'd0);
                                        end
                                        if (ext_v && (aux_v != 3'd0) && !amo_v) begin
                                            ctl_v.is_fused  = 1'b1;
                                            ctl_v.fus_kind  = 5'd4; // Zba scaled-index + LOAD (1-cycle 4:2 CSA AGU + disp32)
                                            ctl_v.fus_shamt = (aux_v <= 3'd3) ? aux_v[1:0] : 2'd0;
                                            ctl_v.fus_sh_uw = (aux_v == 3'd5);
                                            ctl_v.fus_len0  = 3'd4;
                                            ctl_v.imm       = uimm_v ? imm_v : 64'd0;
                                        end
                                    end
                                end
                                UOP_STORE: begin
                                    // ARCH-P0-03: Clamp regular stores strictly <= 3'd3 so size[2]==1
                                    // NEVER aliases cbo.inval in mosaic_core/mosaic_lsu_endpoint!
                                    ctl_v.mem_kind  = mosaic_pkg::MEM_STORE;
                                    ctl_v.mem_size  = (msz_v <= 3'd3) ? msz_v : 3'd3;
                                    if (op_v[5:4] == 2'b11) begin
                                        mem_seg_sel_v = op_v[1:0];
                                        mem_addr32_v  = op_v[2] || (op_v[1:0] == 2'b11);
                                    end else if (op_v[5:4] == 2'b10) begin
                                        mem_sec_delta_v = op_v[2:0];
                                    end
                                    ctl_v.amo_rl    = emit_amo_rl_i[k];
                                    ctl_v.uses_rs1  = 1'b1;
                                    ctl_v.uses_rs2  = 1'b1;
                                    ctl_v.uses_imm  = 1'b1;
                                    if (dom_v == 2'd1) begin
                                        // W4 v4.0 / v3.1: Native scalar FP store (FSW/FSD/FSH or FP80 FSH_HI16 <- UVRF)
                                        ctl_v.fp_src2_fp = 1'b1;
                                        ctl_v.fp_fmt     = (msz_v == 3'd2);
                                        if (fsh_hi16_v) begin
                                            ctl_v.mem_size = 3'd1;
                                        end
                                        ctl_v.rs2        = emit_rs2_i[k*6 +: 5];
                                        rs2_ext_v        = 1'b0;
                                    end
                                    if (ext_v && (aux_v != 3'd0)) begin
                                        ctl_v.is_fused  = 1'b1;
                                        ctl_v.fus_kind  = 5'd7; // Zba scaled-index + STORE (1-cycle 4:2 CSA AGU + disp32)
                                        ctl_v.fus_shamt = (aux_v <= 3'd3) ? aux_v[1:0] : 2'd0;
                                        ctl_v.fus_sh_uw = (aux_v == 3'd5);
                                        ctl_v.fus_len0  = 3'd4;
                                        ctl_v.uses_rs3  = 1'b1;
                                        ctl_v.imm       = uimm_v ? imm_v : 64'd0;
                                    end
                                end
                                UOP_SYSTEM: begin
                                    if (op_v == SYS_OP_UEXIT) begin
                                        // W4 v4.0 (P0-2): Always mark SYS_OP_UEXIT with is_uexit_v=1 so
                                        // uexit_en_i=0 falls back cleanly to uexit_fallback_trap_now_c
                                        // (EXC_ILLEGAL_INSN / EXC_VIRTUAL_INSN) instead of a silent NOP.
                                        ctl_v.uses_alu   = 1'b1;
                                        ctl_v.alu_op     = mosaic_pkg::ALU_ADD;
                                        ctl_v.uses_imm   = 1'b1;
                                        ctl_v.rd         = 5'd0;
                                        ctl_v.rs1        = 5'd0;
                                        ctl_v.rs2        = 5'd0;
                                        ctl_v.imm        = 64'd0;
                                        ctl_v.reg_write  = 1'b0;
                                        rd_ext_v         = 1'b0;
                                        rs1_ext_v        = 1'b0;
                                        rs2_ext_v        = 1'b0;
                                        rs3_ext_v        = 1'b0;
                                        is_uexit_v       = 1'b1;
                                        uexit_reason_v   = imm_v[7:0];
                                        uexit_raw_v      = imm_v[39:8];
                                        squash_younger_v = uexit_en_i;
                                    end else if (op_v == SYS_OP_CALL_NATIVE) begin
                                        // W4 v3.1 Phase 4B: Same-privilege U -> U 1-cycle CALL_NATIVE:
                                        // Computes native target (rs1 + imm) via ALU_ADD (rd=x0, 0 PRF alloc),
                                        // swaps x2 <-> e6 atomically in rename, saves mode_key & ret_pc on commit.
                                        ctl_v.uses_alu   = 1'b1;
                                        ctl_v.alu_op     = mosaic_pkg::ALU_ADD;
                                        ctl_v.uses_rs1   = (rs1_v != 5'd0) || rs1_ext_v;
                                        ctl_v.uses_rs2   = 1'b0;
                                        ctl_v.uses_imm   = 1'b1;
                                        ctl_v.rd         = 5'd0;
                                        ctl_v.rs2        = 5'd0;
                                        ctl_v.imm        = uimm_v ? imm_v : 64'd0;
                                        ctl_v.reg_write  = 1'b0;
                                        rd_ext_v         = 1'b0;
                                        rs2_ext_v        = 1'b0;
                                        rs3_ext_v        = 1'b0;
                                        is_call_native_v = 1'b1;
                                    end else begin
                                        ctl_v.is_system  = (op_v != 6'd2) && (op_v != 6'd3);
                                        ctl_v.is_ecall   = (op_v == 6'd0);
                                        ctl_v.is_ebreak  = (op_v == 6'd1);
                                        ctl_v.is_miscmem = (op_v == 6'd2) || (op_v == 6'd3);
                                        ctl_v.is_fence_i = (op_v == 6'd2);
                                        rd_ext_v         = 1'b0;
                                        rs1_ext_v        = 1'b0;
                                        rs2_ext_v        = 1'b0;
                                        rs3_ext_v        = 1'b0;
                                    end
                                end
                                UOP_FP: begin
                                    // ARCH-P0-09(a): Map standard scalar FP32/FP64/Zfhmin/Zfa/FMA ops
                                    // cleanly into decode_ctl_t; fail-closed on unmapped sub-ops or reserved rm!
                                    ctl_v.is_fp             = 1'b1;
                                    ctl_v.fp_op             = mosaic_pkg::fp_op_e'(op_v);
                                    ctl_v.fp_fmt            = f0_v; // 1=single (f32), 0=double (f64)
                                    ctl_v.fp_rm             = aux_v;
                                    ctl_v.fp_iw             = ext_v;
                                    ctl_v.fp_is             = !f1_v;
                                    ctl_v.uses_imm          = 1'b0;
                                    ctl_v.imm               = 64'd0;
                                    // W4 v4.0: Generic per-uop UVRF upper-bit policy (R01==0):
                                    //   dom=0/1 -> UP_RV_NANBOX (0), dom=2 -> UP_ZERO_UPPER (1), dom=3 -> UP_KEEP_128 (2)
                                    uv_up_v                 = (dom_v == 2'd2) ? 2'd1
                                                            : ((dom_v == 2'd3) ? 2'd2 : 2'd0);
                                    case (op_v)
                                        6'd0, 6'd1, 6'd2, 6'd3: begin
                                            // FP_ADD, FP_SUB, FP_MUL, FP_DIV
                                            if (fp_rm_bad_v) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.uses_rs1          = 1'b1;
                                                ctl_v.uses_rs2          = 1'b1;
                                                ctl_v.fp_src1_fp        = 1'b1;
                                                ctl_v.fp_src2_fp        = 1'b1;
                                                ctl_v.fp_dst_fp         = 1'b1;
                                                ctl_v.reg_write         = 1'b1;
                                                ctl_v.fp_modifies_state = 1'b1;
                                            end
                                        end
                                        6'd4, 6'd29, 6'd30: begin
                                            // FP_SQRT, FP_ROUND, FP_ROUNDNX
                                            if (fp_rm_bad_v) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.uses_rs1          = 1'b1;
                                                ctl_v.fp_src1_fp        = 1'b1;
                                                ctl_v.fp_dst_fp         = 1'b1;
                                                ctl_v.reg_write         = 1'b1;
                                                ctl_v.fp_modifies_state = 1'b1;
                                            end
                                        end
                                        6'd5, 6'd6, 6'd7, 6'd8, 6'd9, 6'd27, 6'd28: begin
                                            // FP_SGNJ/N/X, FP_MIN/MAX, FP_MINM/MAXM (rm-independent)
                                            ctl_v.uses_rs1          = 1'b1;
                                            ctl_v.uses_rs2          = 1'b1;
                                            ctl_v.fp_src1_fp        = 1'b1;
                                            ctl_v.fp_src2_fp        = 1'b1;
                                            ctl_v.fp_dst_fp         = 1'b1;
                                            ctl_v.reg_write         = 1'b1;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd10, 6'd11, 6'd12, 6'd32, 6'd33: begin
                                            // FP_CMP_EQ/LT/LE/LEQ/LTQ -> integer destination
                                            ctl_v.uses_rs1          = 1'b1;
                                            ctl_v.uses_rs2          = 1'b1;
                                            ctl_v.fp_src1_fp        = 1'b1;
                                            ctl_v.fp_src2_fp        = 1'b1;
                                            ctl_v.fp_dst_fp         = 1'b0;
                                            ctl_v.reg_write         = (rd_v != 5'd0);
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd13, 6'd14, 6'd24: begin
                                            // FP_CLASS, FP_MV_X, FP_MV_X_H -> pure read to integer rd
                                            ctl_v.uses_rs1          = 1'b1;
                                            ctl_v.fp_src1_fp        = 1'b1;
                                            ctl_v.fp_dst_fp         = 1'b0;
                                            ctl_v.reg_write         = (rd_v != 5'd0);
                                            ctl_v.fp_modifies_state = 1'b0;
                                            if (op_v == 6'd24) ctl_v.fp_fmt = 1'b1;
                                        end
                                        6'd15, 6'd25: begin
                                            // FP_MV_W (or FP80_PACK when fp80_en_v: rs1=lo64, rs2=hi16), FP_MV_H_X
                                            ctl_v.uses_rs1          = 1'b1;
                                            ctl_v.fp_src1_fp        = 1'b0;
                                            if ((op_v == 6'd15) && fp80_en_v) begin
                                                ctl_v.uses_rs2      = 1'b1;
                                                ctl_v.fp_src2_fp    = 1'b0;
                                            end
                                            ctl_v.fp_dst_fp         = 1'b1;
                                            ctl_v.reg_write         = 1'b1;
                                            ctl_v.fp_modifies_state = 1'b1;
                                            if (op_v == 6'd25) ctl_v.fp_fmt = 1'b1;
                                        end
                                        6'd16: begin
                                            // FP_CVT_FI (FP -> integer)
                                            if (fp_rm_bad_v) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.uses_rs1          = 1'b1;
                                                ctl_v.fp_src1_fp        = 1'b1;
                                                ctl_v.fp_dst_fp         = 1'b0;
                                                ctl_v.reg_write         = (rd_v != 5'd0);
                                                ctl_v.fp_modifies_state = 1'b1;
                                            end
                                        end
                                        6'd17: begin
                                            // FP_CVT_IF (integer -> FP)
                                            if (fp_rm_bad_v) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.uses_rs1          = 1'b1;
                                                ctl_v.fp_src1_fp        = 1'b0;
                                                ctl_v.fp_dst_fp         = 1'b1;
                                                ctl_v.reg_write         = 1'b1;
                                                ctl_v.fp_modifies_state = 1'b1;
                                            end
                                        end
                                        6'd18, 6'd19, 6'd20, 6'd21, 6'd22, 6'd23: begin
                                            // FP_CVT_FS/SF/S_H/H_S/D_H/H_D (FP -> FP)
                                            if (fp_rm_bad_v) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.uses_rs1          = 1'b1;
                                                ctl_v.fp_src1_fp        = 1'b1;
                                                ctl_v.fp_dst_fp         = 1'b1;
                                                ctl_v.reg_write         = 1'b1;
                                                ctl_v.fp_modifies_state = 1'b1;
                                                if (!(fp80_en_v && (fp80_aux_v == 2'd3))) begin
                                                    ctl_v.fp_fmt        = (op_v == 6'd18) || (op_v == 6'd20) || (op_v == 6'd21);
                                                end
                                            end
                                        end
                                        6'd26: begin
                                            // FP_FLI (constant index in imm[4:0])
                                            ctl_v.uses_rs1          = 1'b0;
                                            ctl_v.fp_dst_fp         = 1'b1;
                                            ctl_v.reg_write         = 1'b1;
                                            ctl_v.fp_modifies_state = 1'b1;
                                            ctl_v.imm               = {59'd0, imm_v[4:0]};
                                        end
                                        6'd31: begin
                                            // FP_CVTMOD (fcvtmod.w.d: double -> int, fixed RTZ)
                                            ctl_v.fp_fmt            = 1'b0;
                                            ctl_v.fp_rm             = mosaic_pkg::FP_RM_RTZ;
                                            ctl_v.uses_rs1          = 1'b1;
                                            ctl_v.fp_src1_fp        = 1'b1;
                                            ctl_v.fp_dst_fp         = 1'b0;
                                            ctl_v.reg_write         = (rd_v != 5'd0);
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd34, 6'd35, 6'd36, 6'd37: begin
                                            // FP_MADD, FP_MSUB, FP_NMADD, FP_NMSUB (R4 FMA)
                                            if (fp_rm_bad_v) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.uses_rs1          = 1'b1;
                                                ctl_v.uses_rs2          = 1'b1;
                                                ctl_v.uses_rs3          = 1'b1;
                                                ctl_v.fp_src1_fp        = 1'b1;
                                                ctl_v.fp_src2_fp        = 1'b1;
                                                ctl_v.fp_dst_fp         = 1'b1;
                                                ctl_v.reg_write         = 1'b1;
                                                ctl_v.fp_modifies_state = 1'b1;
                                            end
                                        end
                                        default: begin
                                            // Fail-closed on any unmapped FP sub-op (NEVER silent NOP!)
                                            lane_illegal_v = 1'b1;
                                        end
                                    endcase
                                    // Ensure FP operands use 5-bit f0..f31 (never ext_rat e0..e15!)
                                    if (ctl_v.fp_dst_fp)  begin ctl_v.rd  = emit_rd_i[k*6 +: 5];  rd_ext_v  = 1'b0; end
                                    if (ctl_v.fp_src1_fp) begin ctl_v.rs1 = emit_rs1_i[k*6 +: 5]; rs1_ext_v = 1'b0; end
                                    if (ctl_v.fp_src2_fp) begin ctl_v.rs2 = emit_rs2_i[k*6 +: 5]; rs2_ext_v = 1'b0; end
                                    if (ctl_v.uses_rs3) begin
                                        ctl_v.rs3 = (fp80_en_v && (emit_rs3_i[k*6 +: 6] == 6'd0))
                                                    ? emit_rd_i[k*6 +: 5]
                                                    : emit_rs3_i[k*6 +: 5];
                                        rs3_ext_v = 1'b0;
                                    end
                                end
                                UOP_VEC: begin
                                    // ARCH-P0-09(a): Map standard RVV vector ops with direct decode_ctl_t
                                    // encodings; fail-closed on any unmapped sub-op (NEVER silent NOP!)
                                    ctl_v.is_vec      = 1'b1;
                                    ctl_v.vec_vd      = emit_rd_i[k*6 +: 5];
                                    ctl_v.vec_vs1     = emit_rs1_i[k*6 +: 5];
                                    ctl_v.vec_vs2     = emit_rs2_i[k*6 +: 5];
                                    ctl_v.vec_mask_en = vec_vlen256_en_i ? 1'b0 : f1_v;
                                    ctl_v.vec_nf      = 4'd1;
                                    ctl_v.mem_kind    = mosaic_pkg::MEM_NONE;
                                    ctl_v.alu_op      = mosaic_pkg::ALU_PASSB;
                                    ctl_v.uses_imm    = 1'b0;
                                    ctl_v.imm         = 64'd0;
                                    ctl_v.rd          = 5'd0;
                                    ctl_v.reg_write   = 1'b0;
                                    ctl_v.rs1         = 5'd0;
                                    ctl_v.rs2         = 5'd0;
                                    case (op_v)
                                        6'd1: begin // vadd.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd0; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd2: begin // vsub.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd0; ctl_v.vec_op = 4'd1; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd3: begin // vand.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd6; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd4: begin // vor.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd6; ctl_v.vec_op = 4'd1; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd5: begin // vmul.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IMUL;
                                            ctl_v.vec_family = 5'd2; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd6: begin // vxor.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd6; ctl_v.vec_op = 4'd2; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd7, 6'd11: begin // vmacc.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IMUL;
                                            ctl_v.vec_family = 5'd2; ctl_v.vec_op = 4'd4; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd8: begin // vfmv.v.f (splat FP scalar rs1 -> vd)
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_MISC; ctl_v.vec_op = 4'd2; ctl_v.vec_form = 2'd1;
                                            ctl_v.vec_vs2 = 5'd0;
                                            ctl_v.uses_rs1 = 1'b1; ctl_v.rs1 = rs1_v;
                                            ctl_v.fp_src1_fp = 1'b1; ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd9: begin // vfadd.vv
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_ELEM; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd10: begin // vfmul.vv
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_ELEM; ctl_v.vec_op = 4'd3; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd12: begin // vrgather.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_VSLIDE;
                                            ctl_v.vec_family = 5'd13; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd14: begin // vsll.vx
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd4; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd1;
                                            ctl_v.uses_rs1 = 1'b1; ctl_v.rs1 = rs1_v;
                                        end
                                        6'd15: begin // vsrl.vx
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd4; ctl_v.vec_op = 4'd1; ctl_v.vec_form = 2'd1;
                                            ctl_v.uses_rs1 = 1'b1; ctl_v.rs1 = rs1_v;
                                        end
                                        6'd16: begin // vsra.vx
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IVV;
                                            ctl_v.vec_family = 5'd4; ctl_v.vec_op = 4'd2; ctl_v.vec_form = 2'd1;
                                            ctl_v.uses_rs1 = 1'b1; ctl_v.rs1 = rs1_v;
                                        end
                                        6'd17: begin // vfsub.vv
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_ELEM; ctl_v.vec_op = 4'd1; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd18: begin // vfdiv.vv
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_ELEM; ctl_v.vec_op = 4'd4; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd19: begin // vfsqrt.v
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_SQRT; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd20: begin // vfmin.vv
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_MINMAX; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd21: begin // vfmax.vv
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_MINMAX; ctl_v.vec_op = 4'd1; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd22: begin // vfmacc.vv
                                            ctl_v.vec_kind = 3'd4; ctl_v.vec_class = VOPC_VFP;
                                            ctl_v.vec_family = VECFP_FMA; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                            ctl_v.fp_modifies_state = 1'b1;
                                        end
                                        6'd23: begin // vmseq.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_VMASK;
                                            ctl_v.vec_family = 5'd8; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd24: begin // vmslt.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_VMASK;
                                            ctl_v.vec_family = 5'd8; ctl_v.vec_op = 4'd3; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd25: begin // vwmul.vv
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_IWIDE;
                                            ctl_v.vec_family = 5'd3; ctl_v.vec_op = 4'd2; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd26: begin // vredsum.vs
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_VRED;
                                            ctl_v.vec_family = 5'd15; ctl_v.vec_op = 4'd0; ctl_v.vec_form = 2'd0;
                                        end
                                        6'd27: begin // vslidedown.vx
                                            ctl_v.vec_kind = 3'd1; ctl_v.vec_class = VOPC_VSLIDE;
                                            ctl_v.vec_family = 5'd12; ctl_v.vec_op = 4'd1; ctl_v.vec_form = 2'd1;
                                            ctl_v.uses_rs1 = 1'b1; ctl_v.rs1 = rs1_v;
                                        end
                                        6'd28: begin // vsetivli
                                            ctl_v.vec_kind      = 3'd0;
                                            ctl_v.vec_class     = VOPC_VSET;
                                            ctl_v.vec_vset_kind = 2'd1;
                                            ctl_v.vec_vset_uimm = rs1_v;
                                            ctl_v.vec_vtypei    = {1'b0, imm_v[9:0]};
                                            ctl_v.rd            = rd_v;
                                            ctl_v.reg_write     = (rd_v != 5'd0);
                                        end
                                        6'd29: begin // vle*.v unit-stride vector load
                                            if (msz_v > 3'd3) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.vec_kind     = 3'd2;
                                                ctl_v.vec_class    = VOPC_VLOAD;
                                                ctl_v.vec_lsu_mode = 4'd0;
                                                ctl_v.vec_lsu_we   = 1'b0;
                                                ctl_v.vec_eew_sew  = 3'd3 + msz_v;
                                                ctl_v.uses_rs1     = 1'b1;
                                                ctl_v.rs1          = rs1_v;
                                            end
                                        end
                                        6'd30: begin // vse*.v unit-stride vector store
                                            if (msz_v > 3'd3) begin
                                                lane_illegal_v = 1'b1;
                                            end else begin
                                                ctl_v.vec_kind     = 3'd3;
                                                ctl_v.vec_class    = VOPC_VSTORE;
                                                ctl_v.vec_lsu_mode = 4'd0;
                                                ctl_v.vec_lsu_we   = 1'b1;
                                                ctl_v.vec_eew_sew  = 3'd3 + msz_v;
                                                ctl_v.uses_rs1     = 1'b1;
                                                ctl_v.rs1          = rs1_v;
                                            end
                                        end
                                        default: begin
                                            // Fail-closed on any unmapped VEC sub-op (NEVER silent NOP!)
                                            lane_illegal_v = 1'b1;
                                        end
                                    endcase
                                    if (!ctl_v.reg_write)                    rd_ext_v  = 1'b0;
                                    if (!ctl_v.uses_rs1 || ctl_v.fp_src1_fp) rs1_ext_v = 1'b0;
                                    rs2_ext_v = 1'b0;
                                    rs3_ext_v = 1'b0;
                                end
                                default: begin
                                    // Fail-closed on any unrecognized uop class (NEVER silent NOP!)
                                    lane_illegal_v = 1'b1;
                                end
                            endcase

                            // Wave 22B I05 AtomicMacro Store/AMO Gate: mid-macro (!macro_last)
                            // stores/AMOs are strictly forbidden (traps illegal & squashes younger!)
                            if (!mlast_v && ((cls_v == UOP_STORE) || ((cls_v == UOP_LOAD) && amo_v))) begin
                                lane_illegal_v = 1'b1;
                            end

                            if (lane_illegal_v) begin
                                ctl_v                                      = '0;
                                ctl_v.valid                                = 1'b1;
                                ctl_v.illegal                              = 1'b0;
                                ctl_v.is_system                            = 1'b1;
                                ctl_v.is_fetch_fault                       = 1'b1;
                                ctl_v.fetch_fault_cause                    = CAUSE_ILLEGAL_INSN;
                                comb_inj_pc_c[int'(cnt_v)*XLEN +: XLEN]    = pc_v[XLEN-1:0];
                                comb_inj_ctl_c[int'(cnt_v)*CTL_W +: CTL_W] = ctl_v;
                                comb_inj_len_c[int'(cnt_v)*3 +: 3]         = 3'd4;
                                comb_inj_bits_c[int'(cnt_v)*32 +: 32]      = 32'h0000_0073;
                                comb_inj_guest_len_c[int'(cnt_v)*4 +: 4]   = glen_v;
                                comb_inj_macro_first_c[int'(cnt_v)]        = 1'b1;
                                comb_inj_macro_last_c[int'(cnt_v)]         = 1'b1;
                                cnt_v                                      = cnt_v + CNT_W'(1);
                                squash_younger_v                           = 1'b1;
                            end else begin
                                is_mem_uop_v = ((cls_v == UOP_LOAD) && !amo_v) || (cls_v == UOP_STORE);
                                meta_bits_v = {
                                    16'h4348,
                                    (is_mem_uop_v ? mem_sec_delta_v[2] : ((cls_v == UOP_VEC) && vec_vlen256_en_i && f1_v)),
                                    (is_mem_uop_v ? mem_sec_delta_v[1] : ((cls_v == UOP_ALU) && ext_v && uimm_v && f1_v && (op_v == 6'd60) && !emit_rd_i[k*6 + 5] && (emit_rs2_i[k*6 +: 6] == 6'd0))),
                                    (is_mem_uop_v ? mem_sec_delta_v[0] : ((cls_v == UOP_ALU) && ext_v && uimm_v && (op_v == 6'd59) && (emit_rd_i[k*6 +: 6] == 6'd0) && (emit_rs2_i[k*6 +: 6] == 6'd0))),
                                    emit_no_irq_i[k],
                                    (is_mem_uop_v ? mem_addr32_v : raux_v),
                                    waux_v,
                                    mlast_v,
                                    mfirst_v,
                                    (is_mem_uop_v ? mem_seg_sel_v : flag_wr_mode_v),
                                    2'd0,
                                    glen_v
                                };
                                comb_inj_pc_c[int'(cnt_v)*XLEN +: XLEN]    = pc_v[XLEN-1:0];
                                comb_inj_ctl_c[int'(cnt_v)*CTL_W +: CTL_W] = ctl_v;
                                comb_inj_len_c[int'(cnt_v)*3 +: 3]         = 3'd4;
                                comb_inj_bits_c[int'(cnt_v)*32 +: 32]      = guest_meta_pack_en_i ? meta_bits_v : 32'h0000_0013;
                                comb_inj_guest_len_c[int'(cnt_v)*4 +: 4]   = glen_v;
                                comb_inj_macro_first_c[int'(cnt_v)]        = mfirst_v;
                                comb_inj_macro_last_c[int'(cnt_v)]         = mlast_v;
                                comb_inj_wr_aux6_c[int'(cnt_v)]            = waux_v;
                                comb_inj_rd_aux6_c[int'(cnt_v)]            = raux_v;
                                comb_inj_reg_ext_c[int'(cnt_v)*4 +: 4]     = {rs3_ext_v, rs2_ext_v, rs1_ext_v, rd_ext_v};
                                comb_inj_uv_upper_mode_c[int'(cnt_v)*2 +: 2] = uv_up_v;
                                comb_inj_is_uexit_c[int'(cnt_v)]           = is_uexit_v;
                                comb_inj_is_call_native_c[int'(cnt_v)]     = is_call_native_v;
                                comb_inj_fp80_meta_c[int'(cnt_v)*8 +: 8]   = fp80_meta_v;
                                comb_inj_ztso_c[int'(cnt_v)]               = emit_ztso_i[k];
                                comb_inj_sec_pc_delta_c[int'(cnt_v)*4 +: 4]= emit_sec_pc_delta_i[k*4 +: 4];
                                if (is_uexit_v) begin
                                    comb_inj_uexit_reason_c = uexit_reason_v;
                                    comb_inj_uexit_raw_c    = uexit_raw_v;
                                end
                                // D3: Clean pointer-tag / masking metadata passthrough aligned to compacted slot
                                if (ptr_mask_en_i) begin
                                    comb_inj_tag_valid_c[int'(cnt_v)]        = (cls_v == UOP_LOAD) || (cls_v == UOP_STORE) || (tag_v != 8'd0);
                                    comb_inj_tag_pmm_c[int'(cnt_v)*2 +: 2]   = ptr_pmm_i;
                                    comb_inj_tag_meta_c[int'(cnt_v)*8 +: 8]  = tag_v;
                                end
                                cnt_v = cnt_v + CNT_W'(1);
                            end
                        end
                    end
                end
                comb_inj_valid_c = (cnt_v != '0);
                comb_inj_count_c = cnt_v;
            end
        end
    end

    // Optional 1-Cycle Output Slice Register (`REG_OUT_EN=1` for 130nm timing closure;
    // `REG_OUT_EN=0` default preserves literal 0-cycle combinational compatibility!)
    if (!REG_OUT_EN) begin : g_comb_out
        assign emit_ready_o        = inj_ready_i;
        assign inj_en_o            = comb_inj_en_c;
        assign inj_valid_o         = comb_inj_valid_c;
        assign inj_count_o         = comb_inj_count_c;
        assign inj_pc_o            = comb_inj_pc_c;
        assign inj_ctl_o           = comb_inj_ctl_c;
        assign inj_len_o           = comb_inj_len_c;
        assign inj_bits_o          = comb_inj_bits_c;
        assign inj_sys_intercept_o = comb_inj_sys_intercept_c;
        assign inj_cfi_trap_o      = comb_inj_cfi_trap_c;
        assign inj_cfi_kind_o      = comb_inj_cfi_kind_c;
        assign inj_tag_valid_o     = comb_inj_tag_valid_c;
        assign inj_tag_pmm_o       = comb_inj_tag_pmm_c;
        assign inj_tag_meta_o      = comb_inj_tag_meta_c;
        assign inj_reg_ext_o       = comb_inj_reg_ext_c;
        assign inj_uv_upper_mode_o = comb_inj_uv_upper_mode_c;
        assign inj_is_uexit_o      = comb_inj_is_uexit_c;
        assign inj_uexit_reason_o  = comb_inj_uexit_reason_c;
        assign inj_uexit_raw_o     = comb_inj_uexit_raw_c;
        assign inj_is_call_native_o = comb_inj_is_call_native_c;
        assign inj_fp80_meta_o      = comb_inj_fp80_meta_c;
        assign inj_ztso_o           = comb_inj_ztso_c;
        assign inj_sec_pc_delta_o   = comb_inj_sec_pc_delta_c;
`ifdef MOSAIC_CHIMERA_V25_EXT_PORTS
        assign inj_guest_len_o     = comb_inj_guest_len_c;
        assign inj_macro_first_o   = comb_inj_macro_first_c;
        assign inj_macro_last_o    = comb_inj_macro_last_c;
        assign inj_wr_aux6_o       = comb_inj_wr_aux6_c;
        assign inj_rd_aux6_o       = comb_inj_rd_aux6_c;
`endif
    end else begin : g_reg_out
        logic                        reg_valid_q;
        logic [CNT_W-1:0]            reg_count_q;
        logic [EMIT_W*XLEN-1:0]      reg_pc_q;
        logic [EMIT_W*CTL_W-1:0]     reg_ctl_q;
        logic [EMIT_W*3-1:0]         reg_len_q;
        logic [EMIT_W*32-1:0]        reg_bits_q;
        logic [EMIT_W-1:0]           reg_sys_intercept_q;
        logic [EMIT_W-1:0]           reg_cfi_trap_q;
        logic [EMIT_W*2-1:0]         reg_cfi_kind_q;
        logic [EMIT_W-1:0]           reg_tag_valid_q;
        logic [EMIT_W*2-1:0]         reg_tag_pmm_q;
        logic [EMIT_W*8-1:0]         reg_tag_meta_q;
        logic [EMIT_W*4-1:0]         reg_reg_ext_q;
        logic [EMIT_W*2-1:0]         reg_uv_upper_mode_q;
        logic [EMIT_W-1:0]           reg_is_uexit_q;
        logic [7:0]                  reg_uexit_reason_q;
        logic [31:0]                 reg_uexit_raw_q;
        logic [EMIT_W-1:0]           reg_is_call_native_q;
        logic [EMIT_W*8-1:0]         reg_fp80_meta_q;
        logic [EMIT_W-1:0]           reg_ztso_q;
        logic [EMIT_W*4-1:0]         reg_sec_pc_delta_q;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [EMIT_W*4-1:0]         reg_guest_len_q;
        logic [EMIT_W-1:0]           reg_macro_first_q;
        logic [EMIT_W-1:0]           reg_macro_last_q;
        logic [EMIT_W-1:0]           reg_wr_aux6_q;
        logic [EMIT_W-1:0]           reg_rd_aux6_q;
        /* verilator lint_on UNUSEDSIGNAL */

        logic                        slice_accept_c;
        assign slice_accept_c = !reg_valid_q || inj_ready_i;
        assign emit_ready_o   = slice_accept_c;

        always_ff @(posedge clk_i) begin : ff_out_slice
            if (!rst_n_i) begin
                reg_valid_q         <= 1'b0;
                reg_count_q         <= '0;
                reg_pc_q            <= '0;
                reg_ctl_q           <= '0;
                reg_len_q           <= '0;
                reg_bits_q          <= '0;
                reg_sys_intercept_q <= '0;
                reg_cfi_trap_q      <= '0;
                reg_cfi_kind_q      <= '0;
                reg_tag_valid_q     <= '0;
                reg_tag_pmm_q       <= '0;
                reg_tag_meta_q      <= '0;
                reg_reg_ext_q       <= '0;
                reg_uv_upper_mode_q <= '0;
                reg_is_uexit_q      <= '0;
                reg_uexit_reason_q  <= 8'd0;
                reg_uexit_raw_q     <= 32'd0;
                reg_is_call_native_q <= '0;
                reg_fp80_meta_q      <= '0;
                reg_ztso_q           <= '0;
                reg_sec_pc_delta_q   <= '0;
                reg_guest_len_q     <= '0;
                reg_macro_first_q   <= '0;
                reg_macro_last_q    <= '0;
                reg_wr_aux6_q       <= '0;
                reg_rd_aux6_q       <= '0;
            end else if (flush_i) begin
                reg_valid_q         <= 1'b0;
            end else if (slice_accept_c) begin
                reg_valid_q         <= comb_inj_valid_c;
                if (comb_inj_valid_c) begin
                    reg_count_q         <= comb_inj_count_c;
                    reg_pc_q            <= comb_inj_pc_c;
                    reg_ctl_q           <= comb_inj_ctl_c;
                    reg_len_q           <= comb_inj_len_c;
                    reg_bits_q          <= comb_inj_bits_c;
                    reg_sys_intercept_q <= comb_inj_sys_intercept_c;
                    reg_cfi_trap_q      <= comb_inj_cfi_trap_c;
                    reg_cfi_kind_q      <= comb_inj_cfi_kind_c;
                    reg_tag_valid_q     <= comb_inj_tag_valid_c;
                    reg_tag_pmm_q       <= comb_inj_tag_pmm_c;
                    reg_tag_meta_q      <= comb_inj_tag_meta_c;
                    reg_reg_ext_q       <= comb_inj_reg_ext_c;
                    reg_uv_upper_mode_q <= comb_inj_uv_upper_mode_c;
                    reg_is_uexit_q      <= comb_inj_is_uexit_c;
                    reg_uexit_reason_q  <= comb_inj_uexit_reason_c;
                    reg_uexit_raw_q     <= comb_inj_uexit_raw_c;
                    reg_is_call_native_q <= comb_inj_is_call_native_c;
                    reg_fp80_meta_q      <= comb_inj_fp80_meta_c;
                    reg_ztso_q           <= comb_inj_ztso_c;
                    reg_sec_pc_delta_q   <= comb_inj_sec_pc_delta_c;
                    reg_guest_len_q     <= comb_inj_guest_len_c;
                    reg_macro_first_q   <= comb_inj_macro_first_c;
                    reg_macro_last_q    <= comb_inj_macro_last_c;
                    reg_wr_aux6_q       <= comb_inj_wr_aux6_c;
                    reg_rd_aux6_q       <= comb_inj_rd_aux6_c;
                end
            end
        end

        assign inj_en_o            = comb_inj_en_c || reg_valid_q;
        assign inj_valid_o         = reg_valid_q;
        assign inj_count_o         = reg_valid_q ? reg_count_q         : '0;
        assign inj_pc_o            = reg_valid_q ? reg_pc_q            : '0;
        assign inj_ctl_o           = reg_valid_q ? reg_ctl_q           : '0;
        assign inj_len_o           = reg_valid_q ? reg_len_q           : '0;
        assign inj_bits_o          = reg_valid_q ? reg_bits_q          : '0;
        assign inj_sys_intercept_o = reg_valid_q ? reg_sys_intercept_q : '0;
        assign inj_cfi_trap_o      = reg_valid_q ? reg_cfi_trap_q      : '0;
        assign inj_cfi_kind_o      = reg_valid_q ? reg_cfi_kind_q      : '0;
        assign inj_tag_valid_o     = reg_valid_q ? reg_tag_valid_q     : '0;
        assign inj_tag_pmm_o       = reg_valid_q ? reg_tag_pmm_q       : '0;
        assign inj_tag_meta_o      = reg_valid_q ? reg_tag_meta_q      : '0;
        assign inj_reg_ext_o       = reg_valid_q ? reg_reg_ext_q       : '0;
        assign inj_uv_upper_mode_o = reg_valid_q ? reg_uv_upper_mode_q : '0;
        assign inj_is_uexit_o      = reg_valid_q ? reg_is_uexit_q      : '0;
        assign inj_uexit_reason_o  = reg_valid_q ? reg_uexit_reason_q  : 8'd0;
        assign inj_uexit_raw_o     = reg_valid_q ? reg_uexit_raw_q     : 32'd0;
        assign inj_is_call_native_o = reg_valid_q ? reg_is_call_native_q : '0;
        assign inj_fp80_meta_o      = reg_valid_q ? reg_fp80_meta_q      : '0;
        assign inj_ztso_o           = reg_valid_q ? reg_ztso_q           : '0;
        assign inj_sec_pc_delta_o   = reg_valid_q ? reg_sec_pc_delta_q   : '0;
`ifdef MOSAIC_CHIMERA_V25_EXT_PORTS
        assign inj_guest_len_o     = reg_valid_q ? reg_guest_len_q     : '0;
        assign inj_macro_first_o   = reg_valid_q ? reg_macro_first_q   : '0;
        assign inj_macro_last_o    = reg_valid_q ? reg_macro_last_q    : '0;
        assign inj_wr_aux6_o       = reg_valid_q ? reg_wr_aux6_q       : '0;
        assign inj_rd_aux6_o       = reg_valid_q ? reg_rd_aux6_q       : '0;
`endif
    end

endmodule
