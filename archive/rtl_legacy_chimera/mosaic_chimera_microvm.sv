// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v0.4 L1 Generic Programmable Frontend:
// Generic Micro-VM Execution Engine & AtomicMacro Delta Log (`mosaic_chimera_microvm`).
//
// Properties enforced:
//   * Strictly generic uISA (R01): zero hardcoded external ISA logic.
//   * 256 x 64b loadable micro-program SRAM + 64-entry template descriptor table.
//   * 32 x 64b GuestStateBank + 32 x 64b GuestFPBank + 32 x 128b GuestVecBank
//     + 16 x 64b TempSSA + aux6 + fp_aux5/fp_rm + vector cfg (vl/vsew/vmask).
//   * AtomicMacro Delta Log (int/FP/Vec deltas + buffered scalar/128b vector store):
//     - UOP_STORE / UOP_FSTORE / UOP_VSTORE buffer into Delta Log and NEVER
//       issue dmem_req_valid_o until EXPANSION_DONE commit authorization (I04/I05).
//     - All deltas commit atomically on EXPANSION_DONE with zero fault
//       and !redirect_i, and roll back in 1 cycle on any fault/trap/redirect (I06).
//   * Reuses read-only mosaic_fpu for scalar and 128b lane-wise IEEE-754 F32/F64 math.
//
// Active negative-control mutants (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_PARTIAL_COMMIT
//   - MOSAIC_CHIMERA_MUTANT_SPEC_MMIO
//   - MOSAIC_CHIMERA_MUTANT_FP_PARTIAL_COMMIT
//   - MOSAIC_CHIMERA_MUTANT_VEC_NO_ROLLBACK

`resetall
`default_nettype none
`include "mosaic_pkg.sv"

module mosaic_chimera_microvm #(
    parameter int unsigned MICRO_DEPTH     = 256,
    parameter int unsigned TEMPLATE_N      = 64,
    parameter int unsigned GUEST_N         = 32,
    parameter int unsigned FP_N            = 32,
    parameter int unsigned VEC_N           = 32,
    parameter int unsigned TEMP_N          = 16,
    parameter int unsigned DELTA_N         = 4,
    parameter int unsigned FP_DELTA_N      = 2,
    parameter int unsigned VEC_DELTA_N     = 2,
    parameter int unsigned MAX_MICRO_STEPS = 128
) (
    input  logic        clk_i,
    input  logic        rst_n_i,

    // Macro launch handshake
    input  logic        start_valid_i,
    output logic        start_ready_o,
    input  logic        redirect_i,
    input  logic [63:0] start_pc_i,
    input  logic [4:0]  start_len_i,
    input  logic [5:0]  start_template_id_i,
    input  logic [63:0] start_field0_i,
    input  logic [63:0] start_field1_i,
    input  logic [63:0] start_field2_i,
    input  logic [63:0] start_field3_i,

    // Config programming ports
    input  logic        cfg_clear_all_i,
    input  logic        cfg_prog_we_i,
    input  logic [7:0]  cfg_prog_idx_i,
    input  logic [63:0] cfg_prog_wdata_i,

    input  logic        cfg_tpl_we_i,
    input  logic [5:0]  cfg_tpl_idx_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] cfg_tpl_wdata_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Template metadata query for CBC Evolution 4 MPP hint resolution
    input  logic [5:0]  tpl_query_id_i,
    output logic        tpl_query_valid_o,
    output logic        tpl_query_mpp_valid_o,
    output logic        tpl_query_mpp_is_store_o,
    output logic [1:0]  tpl_query_mpp_size_o,
    output logic        tpl_query_mpp_base_is_field_o,
    output logic [4:0]  tpl_query_mpp_base_sel_o,
    output logic        tpl_query_mpp_disp_is_field_o,
    output logic [1:0]  tpl_query_mpp_disp_field_sel_o,
    output logic [63:0] tpl_query_mpp_disp_imm_o,

    // Data / MMIO memory port
    output logic        dmem_req_valid_o,
    input  logic        dmem_req_ready_i,
    output logic        dmem_req_we_o,
    output logic [63:0] dmem_req_addr_o,
    output logic [63:0] dmem_req_wdata_o,
    output logic [1:0]  dmem_req_size_o,
    output logic        dmem_req_commit_auth_o,

    input  logic        dmem_rsp_valid_i,
    output logic        dmem_rsp_ready_o,
    input  logic [63:0] dmem_rsp_rdata_i,
    input  logic        dmem_rsp_fault_i,

    // Commit, fault, assist & status outputs
    output logic        macro_inflight_o,
    output logic        commit_authorized_o,
    output logic        commit_will_fire_o,
    output logic [63:0] commit_will_next_pc_o,
    output logic        fault_will_fire_o,
    output logic        assist_will_fire_o,
    output logic        commit_valid_o,
    output logic [63:0] commit_pc_o,
    output logic [63:0] commit_next_pc_o,
    output logic [4:0]  commit_len_o,
    output logic [31:0] commit_slots_mask_o,
    output logic        fault_valid_o,
    output logic [7:0]  fault_code_o,
    output logic        assist_valid_o,
    output logic [7:0]  assist_code_o,
    output logic [5:0]   aux6_o,
    output logic [4:0]   fp_aux5_o,
    output logic [2:0]   fp_rm_o,
    output logic [4:0]   vl_o,
    output logic [1:0]   vsew_o,
    output logic [15:0]  vmask_o,
    output logic [2:0]   delta_count_o,
    output logic [1:0]   fp_delta_count_o,
    output logic [1:0]   vec_delta_count_o,
    output logic         buf_store_valid_o,
    output logic         buf_vstore_valid_o,

    // GuestStateBank / GuestFPBank / GuestVecBank inspection & idle debug write port
    input  logic [4:0]   dbg_guest_idx_i,
    output logic [63:0]  dbg_guest_val_o,
    input  logic         dbg_guest_wr_en_i,
    input  logic [4:0]   dbg_guest_wr_idx_i,
    input  logic [63:0]  dbg_guest_wr_val_i,

    input  logic [4:0]   dbg_fp_idx_i,
    output logic [63:0]  dbg_fp_val_o,
    input  logic         dbg_fp_wr_en_i,
    input  logic [4:0]   dbg_fp_wr_idx_i,
    input  logic [63:0]  dbg_fp_wr_val_i,

    input  logic [4:0]   dbg_vec_idx_i,
    output logic [127:0] dbg_vec_val_o,
    input  logic         dbg_vec_wr_en_i,
    input  logic [4:0]   dbg_vec_wr_idx_i,
    input  logic [127:0] dbg_vec_wr_val_i,

    // Counters
    output logic [31:0]  o_uop_ctr_o,
    output logic [31:0]  o_commit_ctr_o,
    output logic [31:0]  o_rollback_ctr_o,
    output logic [31:0]  o_fast_fold_ctr_o,
    output logic [31:0]  o_fp_uop_ctr_o,
    output logic [31:0]  o_vec_uop_ctr_o,
    output logic         o_micro_any_valid_o,
    output logic         o_tpl_any_valid_o,
    output logic [63:0]  o_dbg_micro0_o,
    output logic [7:0]   o_dbg_tpl0_start_o
);

    // uISA opcodes (frozen in spec/chimera_idl.json)
    localparam logic [4:0] UOP_NOP              = 5'd0;
    localparam logic [4:0] UOP_ADD              = 5'd1;
    localparam logic [4:0] UOP_SUB              = 5'd2;
    localparam logic [4:0] UOP_AND              = 5'd3;
    localparam logic [4:0] UOP_OR               = 5'd4;
    localparam logic [4:0] UOP_XOR              = 5'd5;
    localparam logic [4:0] UOP_SHL              = 5'd6;
    localparam logic [4:0] UOP_SHR              = 5'd7;
    localparam logic [4:0] UOP_SAR              = 5'd8;
    localparam logic [4:0] UOP_MUL              = 5'd9;
    localparam logic [4:0] UOP_CMP              = 5'd10;
    localparam logic [4:0] UOP_BIT_PERMUTE_PACK = 5'd11;
    localparam logic [4:0] UOP_MASK_MERGE       = 5'd12;
    localparam logic [4:0] UOP_ZERO_EXT         = 5'd13;
    localparam logic [4:0] UOP_SIGN_EXT         = 5'd14;
    localparam logic [4:0] UOP_LOAD             = 5'd15;
    localparam logic [4:0] UOP_STORE            = 5'd16;
    localparam logic [4:0] UOP_BRANCH_COND      = 5'd17;
    localparam logic [4:0] UOP_TRAP             = 5'd18;
    localparam logic [4:0] UOP_ASSIST           = 5'd19;
    localparam logic [4:0] UOP_EXPANSION_DONE   = 5'd20;
    localparam logic [4:0] UOP_FP_OP            = 5'd21;
    localparam logic [4:0] UOP_FLOAD            = 5'd22;
    localparam logic [4:0] UOP_FSTORE           = 5'd23;
    localparam logic [4:0] UOP_VSET_CFG         = 5'd24;
    localparam logic [4:0] UOP_VINT_OP          = 5'd25;
    localparam logic [4:0] UOP_VFP_OP           = 5'd26;
    localparam logic [4:0] UOP_VREDUCE          = 5'd27;
    localparam logic [4:0] UOP_VLOAD            = 5'd28;
    localparam logic [4:0] UOP_VSTORE           = 5'd29;

    // Operand mux types
    localparam logic [2:0] REG_GUEST_SLOT   = 3'd0;
    localparam logic [2:0] REG_TEMP_SSA     = 3'd1;
    localparam logic [2:0] REG_PARSED_FIELD = 3'd2;
    localparam logic [2:0] REG_IMM          = 3'd3;
    localparam logic [2:0] REG_AUX6         = 3'd4;
    localparam logic [2:0] REG_NEXT_PC      = 3'd5;
    localparam logic [2:0] REG_FP_SLOT      = 3'd6;
    localparam logic [2:0] REG_FP_AUX5      = 3'd7;

    // Index widths (clamp cleanly for small formal parameterizations)
    localparam int unsigned MICRO_IDX_W = (MICRO_DEPTH <= 1) ? 1 : $clog2(MICRO_DEPTH);
    localparam int unsigned TPL_IDX_W   = (TEMPLATE_N <= 1) ? 1 : $clog2(TEMPLATE_N);
    localparam int unsigned GUEST_IDX_W = (GUEST_N <= 1) ? 1 : $clog2(GUEST_N);
    localparam int unsigned FP_IDX_W    = (FP_N <= 1) ? 1 : $clog2(FP_N);
    localparam int unsigned VEC_IDX_W   = (VEC_N <= 1) ? 1 : $clog2(VEC_N);
    localparam int unsigned TEMP_IDX_W  = (TEMP_N <= 1) ? 1 : $clog2(TEMP_N);

    // FP subops (generic IEEE-754 v0.4)
    localparam logic [7:0] FP_SUB_ADD     = 8'd0;
    localparam logic [7:0] FP_SUB_SUB     = 8'd1;
    localparam logic [7:0] FP_SUB_MUL     = 8'd2;
    localparam logic [7:0] FP_SUB_DIV     = 8'd3;
    localparam logic [7:0] FP_SUB_SQRT    = 8'd4;
    localparam logic [7:0] FP_SUB_FMADD   = 8'd5;
    localparam logic [7:0] FP_SUB_FMIN    = 8'd6;
    localparam logic [7:0] FP_SUB_FMAX    = 8'd7;
    localparam logic [7:0] FP_SUB_CMP_EQ  = 8'd8;
    localparam logic [7:0] FP_SUB_CMP_LT  = 8'd9;
    localparam logic [7:0] FP_SUB_CMP_LE  = 8'd10;
    localparam logic [7:0] FP_SUB_CVT_I2F = 8'd11;
    localparam logic [7:0] FP_SUB_CVT_F2I = 8'd12;
    localparam logic [7:0] FP_SUB_CVT_F2F = 8'd13;
    localparam logic [7:0] FP_SUB_MV_I2F  = 8'd14;
    localparam logic [7:0] FP_SUB_MV_F2I  = 8'd15;
    localparam logic [7:0] FP_SUB_FMSUB   = 8'd16;
    localparam logic [7:0] FP_SUB_FNMADD  = 8'd17;
    localparam logic [7:0] FP_SUB_FNMSUB  = 8'd18;
    localparam logic [7:0] FP_SUB_FCLASS  = 8'd19;

    // Vector integer subops
    localparam logic [7:0] VINT_ADD   = 8'd0;
    localparam logic [7:0] VINT_SUB   = 8'd1;
    localparam logic [7:0] VINT_AND   = 8'd2;
    localparam logic [7:0] VINT_OR    = 8'd3;
    localparam logic [7:0] VINT_XOR   = 8'd4;
    localparam logic [7:0] VINT_MUL   = 8'd5;
    localparam logic [7:0] VINT_MIN   = 8'd6;
    localparam logic [7:0] VINT_MAX   = 8'd7;
    localparam logic [7:0] VINT_SPLAT = 8'd8;

    // Vector FP subops
    localparam logic [7:0] VFP_ADD    = 8'd0;
    localparam logic [7:0] VFP_SUB    = 8'd1;
    localparam logic [7:0] VFP_MUL    = 8'd2;
    localparam logic [7:0] VFP_MADD   = 8'd3;
    localparam logic [7:0] VFP_DIV    = 8'd4;
    localparam logic [7:0] VFP_SQRT   = 8'd5;
    localparam logic [7:0] VFP_MIN    = 8'd6;
    localparam logic [7:0] VFP_MAX    = 8'd7;
    localparam logic [7:0] VFP_MSUB   = 8'd8;
    localparam logic [7:0] VFP_NMADD  = 8'd9;
    localparam logic [7:0] VFP_NMSUB  = 8'd10;

    // Vector reduction subops
    localparam logic [7:0] VRED_SUM_INT = 8'd0;
    localparam logic [7:0] VRED_MAX_INT = 8'd1;
    localparam logic [7:0] VRED_MIN_INT = 8'd2;
    localparam logic [7:0] VRED_SUM_FP  = 8'd3;
    localparam logic [7:0] VRED_MAX_FP  = 8'd4;
    localparam logic [7:0] VRED_MIN_FP  = 8'd5;

    // Fault codes
    localparam logic [7:0] FAULT_NONE             = 8'd0;
    localparam logic [7:0] FAULT_MICRO_UNDEF_TPL  = 8'd7;
    localparam logic [7:0] FAULT_MICRO_STEP_LIMIT = 8'd8;
    localparam logic [7:0] FAULT_MICRO_DELTA_OVF  = 8'd9;
    localparam logic [7:0] FAULT_MICRO_TRAP       = 8'd10;
    localparam logic [7:0] FAULT_MEM_LOAD         = 8'd11;
    localparam logic [7:0] FAULT_MEM_STORE        = 8'd12;

    // FSM states
    localparam logic [3:0] ST_IDLE        = 4'd0;
    localparam logic [3:0] ST_EXEC        = 4'd1;
    localparam logic [3:0] ST_LOAD_REQ    = 4'd2;
    localparam logic [3:0] ST_LOAD_RSP    = 4'd3;
    localparam logic [3:0] ST_STORE_REQ   = 4'd4;
    localparam logic [3:0] ST_STORE_RSP   = 4'd5;
    localparam logic [3:0] ST_FP_WAIT     = 4'd6;
    localparam logic [3:0] ST_VFP_STEP    = 4'd7;
    localparam logic [3:0] ST_VLOAD0_REQ  = 4'd8;
    localparam logic [3:0] ST_VLOAD0_RSP  = 4'd9;
    localparam logic [3:0] ST_VLOAD1_REQ  = 4'd10;
    localparam logic [3:0] ST_VLOAD1_RSP  = 4'd11;
    localparam logic [3:0] ST_VSTORE0_REQ = 4'd12;
    localparam logic [3:0] ST_VSTORE0_RSP = 4'd13;
    localparam logic [3:0] ST_VSTORE1_REQ = 4'd14;
    localparam logic [3:0] ST_VSTORE1_RSP = 4'd15;

`ifdef MOSAIC_CHIMERA_MUTANT_PARTIAL_COMMIT
    localparam logic MUT_PARTIAL_COMMIT = 1'b1;
`else
    localparam logic MUT_PARTIAL_COMMIT = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_SPEC_MMIO
    localparam logic MUT_SPEC_MMIO = 1'b1;
`else
    localparam logic MUT_SPEC_MMIO = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_FP_PARTIAL_COMMIT
    localparam logic MUT_FP_PARTIAL_COMMIT = 1'b1;
`else
    localparam logic MUT_FP_PARTIAL_COMMIT = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_VEC_NO_ROLLBACK
    localparam logic MUT_VEC_NO_ROLLBACK = 1'b1;
`else
    localparam logic MUT_VEC_NO_ROLLBACK = 1'b0;
`endif

    // Helper: size mask for 8/16/32/64b
    function automatic logic [63:0] size_mask64(input logic [1:0] sz);
        begin
            case (sz)
                2'd0:    size_mask64 = 64'h0000_0000_0000_00FF;
                2'd1:    size_mask64 = 64'h0000_0000_0000_FFFF;
                2'd2:    size_mask64 = 64'h0000_0000_FFFF_FFFF;
                default: size_mask64 = 64'hFFFF_FFFF_FFFF_FFFF;
            endcase
        end
    endfunction

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic sign_bit64(input logic [63:0] v, input logic [1:0] sz);
    /* verilator lint_on UNUSEDSIGNAL */
        begin
            case (sz)
                2'd0:    sign_bit64 = v[7];
                2'd1:    sign_bit64 = v[15];
                2'd2:    sign_bit64 = v[31];
                default: sign_bit64 = v[63];
            endcase
        end
    endfunction

    function automatic logic [63:0] sign_ext_size64(input logic [63:0] v, input logic [1:0] sz);
        begin
            case (sz)
                2'd0:    sign_ext_size64 = {{56{v[7]}},  v[7:0]};
                2'd1:    sign_ext_size64 = {{48{v[15]}}, v[15:0]};
                2'd2:    sign_ext_size64 = {{32{v[31]}}, v[31:0]};
                default: sign_ext_size64 = v;
            endcase
        end
    endfunction

    function automatic logic [63:0] unbox_f32(input logic [63:0] v);
        begin
            unbox_f32 = (v[63:32] == 32'hFFFF_FFFF) ? {32'd0, v[31:0]} : 64'h0000_0000_7FC0_0000;
        end
    endfunction

    function automatic mosaic_pkg::fp_op_e map_fp_subop(input logic [7:0] subop);
        begin
            case (subop)
                FP_SUB_ADD:     map_fp_subop = mosaic_pkg::FP_ADD;
                FP_SUB_SUB:     map_fp_subop = mosaic_pkg::FP_SUB;
                FP_SUB_MUL:     map_fp_subop = mosaic_pkg::FP_MUL;
                FP_SUB_DIV:     map_fp_subop = mosaic_pkg::FP_DIV;
                FP_SUB_SQRT:    map_fp_subop = mosaic_pkg::FP_SQRT;
                FP_SUB_FMADD:   map_fp_subop = mosaic_pkg::FP_MADD;
                FP_SUB_FMIN:    map_fp_subop = mosaic_pkg::FP_MIN;
                FP_SUB_FMAX:    map_fp_subop = mosaic_pkg::FP_MAX;
                FP_SUB_CMP_EQ:  map_fp_subop = mosaic_pkg::FP_CMP_EQ;
                FP_SUB_CMP_LT:  map_fp_subop = mosaic_pkg::FP_CMP_LT;
                FP_SUB_CMP_LE:  map_fp_subop = mosaic_pkg::FP_CMP_LE;
                FP_SUB_CVT_I2F: map_fp_subop = mosaic_pkg::FP_CVT_IF;
                FP_SUB_CVT_F2I: map_fp_subop = mosaic_pkg::FP_CVT_FI;
                FP_SUB_FMSUB:   map_fp_subop = mosaic_pkg::FP_MSUB;
                FP_SUB_FNMADD:  map_fp_subop = mosaic_pkg::FP_NMADD;
                FP_SUB_FNMSUB:  map_fp_subop = mosaic_pkg::FP_NMSUB;
                FP_SUB_FCLASS:  map_fp_subop = mosaic_pkg::FP_CLASS;
                FP_SUB_MV_I2F:  map_fp_subop = mosaic_pkg::FP_MV_W;
                FP_SUB_MV_F2I:  map_fp_subop = mosaic_pkg::FP_MV_X;
                default:        map_fp_subop = mosaic_pkg::FP_ADD;
            endcase
        end
    endfunction

    function automatic mosaic_pkg::fp_op_e map_vfp_subop(input logic [7:0] subop);
        begin
            case (subop)
                VFP_ADD:   map_vfp_subop = mosaic_pkg::FP_ADD;
                VFP_SUB:   map_vfp_subop = mosaic_pkg::FP_SUB;
                VFP_MUL:   map_vfp_subop = mosaic_pkg::FP_MUL;
                VFP_MADD:  map_vfp_subop = mosaic_pkg::FP_MADD;
                VFP_DIV:   map_vfp_subop = mosaic_pkg::FP_DIV;
                VFP_SQRT:  map_vfp_subop = mosaic_pkg::FP_SQRT;
                VFP_MIN:   map_vfp_subop = mosaic_pkg::FP_MIN;
                VFP_MAX:   map_vfp_subop = mosaic_pkg::FP_MAX;
                VFP_MSUB:  map_vfp_subop = mosaic_pkg::FP_MSUB;
                VFP_NMADD: map_vfp_subop = mosaic_pkg::FP_NMADD;
                VFP_NMSUB: map_vfp_subop = mosaic_pkg::FP_NMSUB;
                default:   map_vfp_subop = mosaic_pkg::FP_ADD;
            endcase
        end
    endfunction

    function automatic logic [2:0] next_act_lane(
        input logic [2:0] start_ln,
        input logic [3:0] mask4,
        input logic [2:0] max_lanes
    );
        logic [2:0] res_ln_v;
        logic       found_v;
        begin
            res_ln_v = max_lanes;
            found_v  = 1'b0;
            for (int unsigned i = 0; i < 4; i = i + 1) begin
                if (!found_v && (3'(i) >= start_ln) && (3'(i) < max_lanes) && mask4[i]) begin
                    res_ln_v = 3'(i);
                    found_v  = 1'b1;
                end
            end
            next_act_lane = res_ln_v;
        end
    endfunction

    // Micro-program SRAM (256 x 64b) + valid vector
    logic [MICRO_DEPTH-1:0] micro_valid_q;
    logic [63:0]            micro_mem_q [0:MICRO_DEPTH-1];

    // Template descriptor table (64 entries)
    logic [TEMPLATE_N-1:0] tpl_valid_q;
    logic [7:0]            tpl_start_pc_q       [0:TEMPLATE_N-1];
    logic                  tpl_mpp_valid_q      [0:TEMPLATE_N-1];
    logic                  tpl_mpp_store_q      [0:TEMPLATE_N-1];
    logic [1:0]            tpl_mpp_size_q       [0:TEMPLATE_N-1];
    logic                  tpl_mpp_base_fld_q   [0:TEMPLATE_N-1];
    logic [4:0]            tpl_mpp_base_sel_q   [0:TEMPLATE_N-1];
    logic                  tpl_mpp_disp_fld_q   [0:TEMPLATE_N-1];
    logic [1:0]            tpl_mpp_disp_sel_q   [0:TEMPLATE_N-1];
    logic [31:0]           tpl_mpp_disp_imm_q   [0:TEMPLATE_N-1];

    // Architectural GuestStateBank + GuestFPBank + GuestVecBank + TempSSA + aux/vcfg
    logic [63:0]  guest_regs_q [0:GUEST_N-1];
    logic [63:0]  guest_fp_q   [0:FP_N-1];
    logic [127:0] guest_vec_q  [0:VEC_N-1];
    logic [63:0]  temps_q      [0:TEMP_N-1];
    logic [5:0]   aux6_q;
    logic [5:0]   pre_aux6_q;
    logic [4:0]   fp_aux5_q;
    logic [4:0]   staged_fp_aux5_q;
    logic [2:0]   fp_rm_q;
    logic [2:0]   staged_fp_rm_q;
    logic [4:0]   vl_q;
    logic [4:0]   staged_vl_q;
    logic [1:0]   vsew_q;
    logic [1:0]   staged_vsew_q;
    logic [15:0]  vmask_q;
    logic [15:0]  staged_vmask_q;

    // AtomicMacro Delta Log (int + FP + Vec + buffered scalar/vector stores)
    logic         delta_valid_q     [0:DELTA_N-1];
    logic [4:0]   delta_slot_q      [0:DELTA_N-1];
    logic [63:0]  delta_val_q       [0:DELTA_N-1];
    logic         fp_delta_valid_q  [0:FP_DELTA_N-1];
    logic [4:0]   fp_delta_slot_q   [0:FP_DELTA_N-1];
    logic [63:0]  fp_delta_val_q    [0:FP_DELTA_N-1];
    logic         vec_delta_valid_q [0:VEC_DELTA_N-1];
    logic [4:0]   vec_delta_slot_q  [0:VEC_DELTA_N-1];
    logic [127:0] vec_delta_val_q   [0:VEC_DELTA_N-1];

    logic         buf_store_valid_q;
    logic [63:0]  buf_store_addr_q;
    logic [63:0]  buf_store_data_q;
    logic [1:0]   buf_store_size_q;

    logic         buf_vstore_valid_q;
    logic [63:0]  buf_vstore_addr_q;
    logic [127:0] buf_vstore_data_q;

    // Macro execution state
    logic [3:0]  state_q;
    logic [7:0]  upc_q;
    logic [7:0]  step_cnt_q;
    logic [63:0] macro_pc_q;
    logic [63:0] macro_next_pc_q;
    logic [63:0] macro_fallthrough_pc_q;
    logic [4:0]  macro_len_q;
    logic [63:0] parsed_fields_q [0:3];

    // Pending scalar / vector load context
    logic [63:0] load_addr_q;
    logic [1:0]  load_size_q;
    logic [2:0]  load_dst_type_q;
    logic [4:0]  load_dst_idx_q;
    logic [7:0]  load_next_upc_q;
    logic        load_is_fp_q;

    logic [63:0] vload_addr_q;
    logic [63:0] vload_lo64_q;
    logic [4:0]  vload_dst_slot_q;
    logic [7:0]  vload_next_upc_q;

    // Pending scalar FP execution context
    logic                     fp_issued_q;
    mosaic_pkg::fp_op_e       fp_op_q;
    logic                     fp_fmt_q;
    logic [2:0]               fp_rm_req_q;
    logic                     fp_iw_q;
    logic                     fp_is_q;
    logic                     fp_box_res_q;
    logic                     fp_zext32_res_q;
    logic                     fp_suppress_aux5_q;
    logic [63:0]              fp_a_q;
    logic [63:0]              fp_b_q;
    logic [63:0]              fp_c_q;
    logic [2:0]               fp_dst_type_q;
    logic [4:0]               fp_dst_slot_q;
    logic [7:0]               fp_next_upc_q;

    // Pending Vector FP / FP-Reduce multi-lane execution context
    logic         vfp_is_reduce_q;
    logic [7:0]   vfp_subop_q;
    logic         vfp_fmt_q;
    logic [2:0]   vfp_rm_req_q;
    logic [3:0]   vfp_mask_q;
    logic         pending_undef_tpl_q;
    logic [2:0]   vfp_max_lanes_q;
    logic [2:0]   vfp_lane_q;
    logic         vfp_issued_q;
    logic [127:0] vfp_s1_val_q;
    logic [127:0] vfp_s2_val_q;
    logic [127:0] vfp_s3_val_q;
    logic [127:0] vfp_acc_q;
    logic         vfp_dst_is_scalar_guest_q;
    logic [2:0]   vfp_dst_type_q;
    logic [4:0]   vfp_dst_slot_q;
    logic [7:0]   vfp_next_upc_q;

    // Registered outputs & counters
    logic        commit_valid_q;
    logic [63:0] commit_pc_q;
    logic [63:0] commit_next_pc_q;
    logic [4:0]  commit_len_q;
    logic [31:0] commit_slots_mask_q;
    logic        fault_valid_q;
    logic [7:0]  fault_code_q;
    logic        assist_valid_q;
    logic [7:0]  assist_code_q;

    logic [31:0] uop_ctr_q;
    logic [31:0] commit_ctr_q;
    logic [31:0] rollback_ctr_q;
    logic [31:0] fast_fold_ctr_q;
    logic [31:0] fp_uop_ctr_q;
    logic [31:0] vec_uop_ctr_q;

    // ---------------------------------------------------------
    // Delta Log forwarding & commit maps (combinational)
    // ---------------------------------------------------------
    logic [GUEST_N-1:0] slot_commit_en_c;
    logic [63:0]        slot_commit_val_c [0:GUEST_N-1];
    logic [31:0]        delta_slots_mask_c;
    logic [2:0]         delta_count_c;

    logic [FP_N-1:0]    fp_commit_en_c;
    logic [63:0]        fp_commit_val_c [0:FP_N-1];
    logic [1:0]         fp_delta_count_c;

    logic [VEC_N-1:0]   vec_commit_en_c;
    logic [127:0]       vec_commit_val_c [0:VEC_N-1];
    logic [1:0]         vec_delta_count_c;

    always_comb begin : comb_delta_map
        slot_commit_en_c   = {GUEST_N{1'b0}};
        delta_slots_mask_c = 32'd0;
        delta_count_c      = 3'd0;
        for (int unsigned r = 0; r < GUEST_N; r = r + 1) begin
            slot_commit_val_c[r] = guest_regs_q[r];
        end
        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
            if (delta_valid_q[k]) begin
                delta_count_c = delta_count_c + 3'd1;
                delta_slots_mask_c[delta_slot_q[k]]                = 1'b1;
                slot_commit_en_c[delta_slot_q[k][GUEST_IDX_W-1:0]] = 1'b1;
                slot_commit_val_c[delta_slot_q[k][GUEST_IDX_W-1:0]] = delta_val_q[k];
            end
        end

        fp_commit_en_c   = {FP_N{1'b0}};
        fp_delta_count_c = 2'd0;
        for (int unsigned r = 0; r < FP_N; r = r + 1) begin
            fp_commit_val_c[r] = guest_fp_q[r];
        end
        for (int unsigned k = 0; k < FP_DELTA_N; k = k + 1) begin
            if (fp_delta_valid_q[k]) begin
                fp_delta_count_c = fp_delta_count_c + 2'd1;
                fp_commit_en_c[fp_delta_slot_q[k][FP_IDX_W-1:0]]  = 1'b1;
                fp_commit_val_c[fp_delta_slot_q[k][FP_IDX_W-1:0]] = fp_delta_val_q[k];
            end
        end

        vec_commit_en_c   = {VEC_N{1'b0}};
        vec_delta_count_c = 2'd0;
        for (int unsigned r = 0; r < VEC_N; r = r + 1) begin
            vec_commit_val_c[r] = guest_vec_q[r];
        end
        for (int unsigned k = 0; k < VEC_DELTA_N; k = k + 1) begin
            if (vec_delta_valid_q[k]) begin
                vec_delta_count_c = vec_delta_count_c + 2'd1;
                vec_commit_en_c[vec_delta_slot_q[k][VEC_IDX_W-1:0]]  = 1'b1;
                vec_commit_val_c[vec_delta_slot_q[k][VEC_IDX_W-1:0]] = vec_delta_val_q[k];
            end
        end
    end

    // Operand mux helper (delta-forwarded guest/FP + temp/field/imm/aux/pc)
    function automatic logic [63:0] read_operand(
        input logic [2:0]  otype,
        input logic [4:0]  oidx,
        input logic [31:0] imm32_in,
        input logic [63:0] next_pc_in,
        input logic [5:0]  aux_in,
        input logic [4:0]  fp_aux5_in,
        input logic [2:0]  fp_rm_in,
        input logic [63:0] f0,
        input logic [63:0] f1,
        input logic [63:0] f2,
        input logic [63:0] f3,
        input logic [63:0] guest_slot_val,
        input logic [63:0] temp_slot_val,
        input logic [63:0] fp_slot_val
    );
        begin
            case (otype)
                REG_GUEST_SLOT: read_operand = guest_slot_val;
                REG_TEMP_SSA:   read_operand = temp_slot_val;
                REG_PARSED_FIELD: begin
                    case (oidx[1:0])
                        2'd0:    read_operand = f0;
                        2'd1:    read_operand = f1;
                        2'd2:    read_operand = f2;
                        default: read_operand = f3;
                    endcase
                end
                REG_IMM: begin
                    case (oidx)
                        5'd1:    read_operand = {{32{imm32_in[31]}}, imm32_in};
                        5'd2:    read_operand = {imm32_in, 32'd0};
                        default: read_operand = {32'd0, imm32_in};
                    endcase
                end
                REG_AUX6:    read_operand = {58'd0, aux_in};
                REG_NEXT_PC: read_operand = next_pc_in;
                REG_FP_SLOT: read_operand = fp_slot_val;
                REG_FP_AUX5: read_operand = oidx[0] ? {61'd0, fp_rm_in} : {59'd0, fp_aux5_in};
                default:     read_operand = 64'd0;
            endcase
        end
    endfunction

    // Shared read-only mosaic_fpu instance for scalar and 128b lane-wise IEEE-754 math
    logic                     fpu_req_valid_c;
    logic                     fpu_req_ready_w;
    mosaic_pkg::fp_op_e       fpu_req_op_c;
    logic                     fpu_req_fmt_c;
    logic [2:0]               fpu_req_rm_c;
    logic                     fpu_req_iw_c;
    logic                     fpu_req_is_c;
    logic [63:0]              fpu_req_a_c;
    logic [63:0]              fpu_req_b_c;
    logic [63:0]              fpu_req_c_c;
    logic                     fpu_flush_c;
    logic                     fpu_res_valid_w;
    logic [63:0]              fpu_res_data_w;
    logic [4:0]               fpu_res_flags_w;

    always_comb begin : comb_fpu_req
        logic [63:0] vfp_a_ln_v;
        logic [63:0] vfp_b_ln_v;
        logic [63:0] vfp_c_ln_v;
        fpu_req_valid_c = 1'b0;
        fpu_req_op_c    = mosaic_pkg::FP_ADD;
        fpu_req_fmt_c   = 1'b0;
        fpu_req_rm_c    = 3'd0;
        fpu_req_iw_c    = 1'b0;
        fpu_req_is_c    = 1'b0;
        fpu_req_a_c     = 64'd0;
        fpu_req_b_c     = 64'd0;
        fpu_req_c_c     = 64'd0;
        fpu_flush_c     = redirect_i && ((state_q == ST_FP_WAIT) || (state_q == ST_VFP_STEP));

        if (vfp_fmt_q) begin
            vfp_a_ln_v = {32'hFFFF_FFFF, vfp_s1_val_q[(vfp_lane_q[1:0] * 32) +: 32]};
            vfp_b_ln_v = {32'hFFFF_FFFF, vfp_s2_val_q[(vfp_lane_q[1:0] * 32) +: 32]};
            vfp_c_ln_v = {32'hFFFF_FFFF, vfp_s3_val_q[(vfp_lane_q[1:0] * 32) +: 32]};
        end else begin
            vfp_a_ln_v = vfp_lane_q[0] ? vfp_s1_val_q[127:64] : vfp_s1_val_q[63:0];
            vfp_b_ln_v = vfp_lane_q[0] ? vfp_s2_val_q[127:64] : vfp_s2_val_q[63:0];
            vfp_c_ln_v = vfp_lane_q[0] ? vfp_s3_val_q[127:64] : vfp_s3_val_q[63:0];
        end

        if ((state_q == ST_FP_WAIT) && !fp_issued_q && !redirect_i) begin
            fpu_req_valid_c = 1'b1;
            fpu_req_op_c    = fp_op_q;
            fpu_req_fmt_c   = fp_fmt_q;
            fpu_req_rm_c    = fp_rm_req_q;
            fpu_req_iw_c    = fp_iw_q;
            fpu_req_is_c    = fp_is_q;
            fpu_req_a_c     = fp_a_q;
            fpu_req_b_c     = fp_b_q;
            fpu_req_c_c     = fp_c_q;
        end else if ((state_q == ST_VFP_STEP) && !vfp_issued_q && !redirect_i &&
                     (vfp_lane_q < vfp_max_lanes_q)) begin
            fpu_req_valid_c = 1'b1;
            fpu_req_fmt_c   = vfp_fmt_q;
            fpu_req_rm_c    = vfp_rm_req_q;
            fpu_req_iw_c    = 1'b0;
            fpu_req_is_c    = 1'b0;
            if (!vfp_is_reduce_q) begin
                fpu_req_op_c = map_vfp_subop(vfp_subop_q);
                fpu_req_a_c  = vfp_a_ln_v;
                fpu_req_b_c  = vfp_b_ln_v;
                fpu_req_c_c  = vfp_c_ln_v;
            end else begin
                if (vfp_subop_q == VRED_SUM_FP)      fpu_req_op_c = mosaic_pkg::FP_ADD;
                else if (vfp_subop_q == VRED_MAX_FP) fpu_req_op_c = mosaic_pkg::FP_MAX;
                else                                 fpu_req_op_c = mosaic_pkg::FP_MIN;
                fpu_req_a_c = vfp_fmt_q ? {32'hFFFF_FFFF, vfp_acc_q[31:0]} : vfp_acc_q[63:0];
                fpu_req_b_c = vfp_a_ln_v;
                fpu_req_c_c = 64'd0;
            end
        end
    end

    /* verilator lint_off PINCONNECTEMPTY */
    mosaic_fpu u_fpu (
        .clk_i           (clk_i),
        .rst_i           (!rst_n_i),
        .req_valid_i     (fpu_req_valid_c),
        .req_ready_o     (fpu_req_ready_w),
        .req_op_i        (fpu_req_op_c),
        .req_fmt_i       (fpu_req_fmt_c),
        .req_rm_i        (fpu_req_rm_c),
        .req_iw_i        (fpu_req_iw_c),
        .req_is_i        (fpu_req_is_c),
        .req_a_i         (fpu_req_a_c),
        .req_b_i         (fpu_req_b_c),
        .req_c_i         (fpu_req_c_c),
        .req_rob_index_i ('0),
        .req_rob_gen_i   ('0),
        .req_uop_index_i ('0),
        .flush_i         (fpu_flush_c),
        .res_valid_o     (fpu_res_valid_w),
        .res_ready_i     (1'b1),
        .res_data_o      (fpu_res_data_w),
        .res_fflags_o    (fpu_res_flags_w),
        .res_rob_index_o (),
        .res_rob_gen_o   (),
        .res_uop_index_o (),
        .o_busy          (),
        .o_latency_o     (),
        .o_iter          (),
        .o_accepted_ctr  (),
        .o_completed_ctr (),
        .o_cancelled_ctr (),
        .o_killed_res_ctr()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // ---------------------------------------------------------
    // MicroVM Step Evaluation (combinational)
    // ---------------------------------------------------------
    logic        exec_do_commit_c;
    logic        exec_fast_fold_c;
    logic        exec_do_fault_c;
    logic [7:0]  exec_fault_code_c;
    logic        exec_do_assist_c;
    logic [7:0]  exec_assist_code_c;
    logic        exec_start_load_c;
    logic        exec_load_is_fp_c;
    logic [63:0] exec_load_addr_c;
    logic [1:0]  exec_load_size_c;
    logic [2:0]  exec_load_dst_type_c;
    logic [4:0]  exec_load_dst_idx_c;
    logic        exec_start_store_commit_c;
    logic        exec_start_vstore_commit_c;
    logic        exec_start_fp_c;
    mosaic_pkg::fp_op_e exec_fp_op_c;
    logic        exec_fp_fmt_c;
    logic [2:0]  exec_fp_rm_c;
    logic        exec_fp_iw_c;
    logic        exec_fp_is_c;
    logic        exec_fp_box_res_c;
    logic        exec_fp_zext32_res_c;
    logic        exec_fp_suppress_aux5_c;
    logic [63:0] exec_fp_a_c;
    logic [63:0] exec_fp_b_c;
    logic [63:0] exec_fp_c_c;
    logic [2:0]  exec_fp_dst_type_c;
    logic [4:0]  exec_fp_dst_slot_c;

    logic         exec_start_vfp_c;
    logic         exec_vfp_is_reduce_c;
    logic [7:0]   exec_vfp_subop_c;
    logic         exec_vfp_fmt_c;
    logic [2:0]   exec_vfp_rm_c;
    logic [3:0]   exec_vfp_mask_c;
    logic [2:0]   exec_vfp_max_lanes_c;
    logic [2:0]   exec_vfp_init_lane_c;
    logic [127:0] exec_vfp_s1_val_c;
    logic [127:0] exec_vfp_s2_val_c;
    logic [127:0] exec_vfp_s3_val_c;
    logic [127:0] exec_vfp_acc_init_c;
    logic         exec_vfp_dst_is_scalar_guest_c;
    logic [2:0]   exec_vfp_dst_type_c;
    logic [4:0]   exec_vfp_dst_slot_c;

    logic        exec_start_vload_c;
    logic [63:0] exec_vload_addr_c;
    logic [4:0]  exec_vload_dst_slot_c;

    logic        exec_spec_mmio_c;
    logic [63:0] exec_spec_mmio_addr_c;
    logic [63:0] exec_spec_mmio_data_c;
    logic [1:0]  exec_spec_mmio_size_c;

    logic [7:0]   exec_next_upc_c;
    logic         exec_wr_reg_c;
    logic [2:0]   exec_wr_type_c;
    logic [4:0]   exec_wr_idx_c;
    logic [63:0]  exec_wr_val_c;
    logic         exec_wr_fp_reg_c;
    logic [4:0]   exec_wr_fp_slot_c;
    logic [63:0]  exec_wr_fp_val_c;
    logic         exec_wr_vec_reg_c;
    logic [4:0]   exec_wr_vec_slot_c;
    logic [127:0] exec_wr_vec_val_c;
    logic         exec_wr_vcfg_c;
    logic [4:0]   exec_new_vl_c;
    logic [1:0]   exec_new_vsew_c;
    logic [15:0]  exec_new_vmask_c;
    logic         exec_wr_aux_c;
    logic [5:0]   exec_new_aux_c;
    logic         exec_wr_next_pc_c;
    logic [63:0]  exec_new_next_pc_c;
    logic         exec_buf_store_c;
    logic [63:0]  exec_buf_store_addr_c;
    logic [63:0]  exec_buf_store_data_c;
    logic [1:0]   exec_buf_store_size_c;
    logic         exec_buf_vstore_c;
    logic [63:0]  exec_buf_vstore_addr_c;
    logic [127:0] exec_buf_vstore_data_c;
    logic         exec_count_fp_uop_c;
    logic         exec_count_vec_uop_c;

    // Delta allocation decisions (int / FP / Vec)
    logic        dlog_req_c;
    logic [4:0]  dlog_slot_c;
    logic [1:0]  dlog_target_idx_c;
    logic        dlog_ovf_c;
    logic        fp_dlog_req_c;
    logic [4:0]  fp_dlog_slot_c;
    logic        fp_dlog_target_idx_c;
    logic        fp_dlog_ovf_c;
    logic        vec_dlog_req_c;
    logic [4:0]  vec_dlog_slot_c;
    logic        vec_dlog_target_idx_c;
    logic        vec_dlog_ovf_c;

    always_comb begin : comb_micro_step
        logic [63:0] uop_v;
        logic [4:0]  op_v;
        logic [2:0]  dst_type_v;
        logic [4:0]  dst_idx_v;
        logic [2:0]  s1_type_v;
        logic [4:0]  s1_idx_v;
        logic [2:0]  s2_type_v;
        logic [4:0]  s2_idx_v;
        logic [1:0]  op_sz_v;
        logic        upd_aux_v;
        logic [31:0] imm32_v;

        logic [63:0] v1_v;
        logic [63:0] v2_v;
        logic [63:0] smask_v;
        logic [63:0] a_m_v;
        logic [63:0] b_m_v;
        logic [64:0] wide_sum_v;
        logic [63:0] diff_v;
        logic [63:0] res_v;
        logic [5:0]  shamt_v;
        logic [6:0]  width_bits_v;
        logic [6:0]  c_bit_pos_v;
        logic [63:0] sar_in_v;
        logic        c_v;
        logic        v_v;
        logic        z_v;
        logic        s_v;
        logic        pf_v;
        logic        hc_v;

        // BIT_PERMUTE_PACK temporaries
        logic [5:0]  aux_en_v;
        logic [63:0] perm_wmask_v;
        logic [63:0] perm_packed_v;
        logic [4:0]  pos_v;
        logic [5:0]  tgt_bit_v;

        // MASK_MERGE temporaries
        logic [63:0] mm_mask_v;

        // BRANCH_COND temporaries
        logic        br_cond_v;
        logic [63:0] br_base_v;
        logic [63:0] br_tgt_v;

        // STORE temporaries
        logic [63:0] st_ea_v;
        logic [63:0] st_data_v;

        // Shared indirect slot & FP/Vector temporaries
        logic [4:0]   s1_fp_idx_eff_v;
        logic [4:0]   s2_fp_idx_eff_v;
        logic [4:0]   s3_fp_idx_eff_v;
        logic [4:0]   dst_fp_idx_eff_v;
        logic [4:0]   s1_guest_eff_v;
        logic [4:0]   dst_guest_eff_v;
        logic [4:0]   s1_vec_eff_v;
        logic [4:0]   s2_vec_eff_v;
        logic [4:0]   s3_vec_eff_v;
        logic [4:0]   dst_vec_eff_v;
        logic [63:0]  v1_offs_v;
        logic [63:0]  mem_base_v;
        logic [63:0]  mem_disp_v;
        logic [7:0]   fp_subop_v;
        logic         fp_fmt_v;
        logic [2:0]   fp_rm_raw_v;
        logic [2:0]   fp_rm_eff_v;
        logic         fp_indirect_v;
        logic [63:0]  raw_fp1_v;
        logic [63:0]  raw_fp2_v;
        logic [63:0]  raw_fp3_v;
        logic [63:0]  fp1_u_v;
        logic [63:0]  fp2_u_v;
        logic [63:0]  fp3_u_v;
        logic [4:0]   v_eff_vl_v;
        logic [1:0]   v_eff_sew_v;
        logic [15:0]  v_eff_mask_v;
        logic [4:0]   v_max_lanes_v;
        logic [7:0]   v_subop_v;
        logic [127:0] v_s1_val_v;
        logic [127:0] v_s2_val_v;
        logic [127:0] v_dst_old_v;
        logic [127:0] v_res_vec_v;
        logic [63:0]  v_splat_scalar_v;
        logic [7:0]   v_a8_v;
        logic [7:0]   v_b8_v;
        logic [15:0]  v_a16_v;
        logic [15:0]  v_b16_v;
        logic [31:0]  v_a32_v;
        logic [31:0]  v_b32_v;
        logic [63:0]  v_a64_v;
        logic [63:0]  v_b64_v;
        logic [3:0]   v_act4_v;
        logic [2:0]   v_first_act_v;
        logic         v_has_act_v;
        logic [63:0]  v_red_acc_v;
        logic [63:0]  v_red_emask_v;
        logic [63:0]  v_red_seed_v;
        logic [63:0]  v_red_sbit_v;
        logic         v_red_en_v  [0:15];
        logic [63:0]  v_red_val_v [0:15];
        logic         v_red8_en_v [0:7];
        logic [63:0]  v_red8_val_v [0:7];
        logic         v_red4_en_v [0:3];
        logic [63:0]  v_red4_val_v [0:3];
        logic         v_red2_en_v [0:1];
        logic [63:0]  v_red2_val_v [0:1];
        logic         v_red_sel_b_v;

        exec_do_commit_c             = 1'b0;
        exec_fast_fold_c             = 1'b0;
        exec_do_fault_c              = 1'b0;
        exec_fault_code_c            = FAULT_NONE;
        exec_do_assist_c             = 1'b0;
        exec_assist_code_c           = 8'd0;
        exec_start_load_c            = 1'b0;
        exec_load_is_fp_c            = 1'b0;
        exec_load_addr_c             = 64'd0;
        exec_load_size_c             = 2'd0;
        exec_load_dst_type_c         = 3'd0;
        exec_load_dst_idx_c          = 5'd0;
        exec_start_store_commit_c    = 1'b0;
        exec_start_vstore_commit_c   = 1'b0;
        exec_start_fp_c              = 1'b0;
        exec_fp_op_c                 = mosaic_pkg::FP_ADD;
        exec_fp_fmt_c                = 1'b0;
        exec_fp_rm_c                 = 3'd0;
        exec_fp_iw_c                 = 1'b0;
        exec_fp_is_c                 = 1'b0;
        exec_fp_box_res_c            = 1'b0;
        exec_fp_zext32_res_c         = 1'b0;
        exec_fp_suppress_aux5_c      = 1'b0;
        exec_fp_a_c                  = 64'd0;
        exec_fp_b_c                  = 64'd0;
        exec_fp_c_c                  = 64'd0;
        exec_fp_dst_type_c           = REG_FP_SLOT;
        exec_fp_dst_slot_c           = 5'd0;
        exec_start_vfp_c             = 1'b0;
        exec_vfp_is_reduce_c         = 1'b0;
        exec_vfp_subop_c             = 8'd0;
        exec_vfp_fmt_c               = 1'b0;
        exec_vfp_rm_c                = 3'd0;
        exec_vfp_mask_c              = 4'd0;
        exec_vfp_max_lanes_c         = 3'd0;
        exec_vfp_init_lane_c         = 3'd0;
        exec_vfp_s1_val_c            = 128'd0;
        exec_vfp_s2_val_c            = 128'd0;
        exec_vfp_s3_val_c            = 128'd0;
        exec_vfp_acc_init_c          = 128'd0;
        exec_vfp_dst_is_scalar_guest_c = 1'b0;
        exec_vfp_dst_type_c          = REG_GUEST_SLOT;
        exec_vfp_dst_slot_c          = 5'd0;
        exec_start_vload_c           = 1'b0;
        exec_vload_addr_c            = 64'd0;
        exec_vload_dst_slot_c        = 5'd0;
        exec_spec_mmio_c             = 1'b0;
        exec_spec_mmio_addr_c        = 64'd0;
        exec_spec_mmio_data_c        = 64'd0;
        exec_spec_mmio_size_c        = 2'd0;

        exec_next_upc_c        = upc_q + 8'd1;
        exec_wr_reg_c          = 1'b0;
        exec_wr_type_c         = REG_TEMP_SSA;
        exec_wr_idx_c          = 5'd0;
        exec_wr_val_c          = 64'd0;
        exec_wr_fp_reg_c       = 1'b0;
        exec_wr_fp_slot_c      = 5'd0;
        exec_wr_fp_val_c       = 64'd0;
        exec_wr_vec_reg_c      = 1'b0;
        exec_wr_vec_slot_c     = 5'd0;
        exec_wr_vec_val_c      = 128'd0;
        exec_wr_vcfg_c         = 1'b0;
        exec_new_vl_c          = staged_vl_q;
        exec_new_vsew_c        = staged_vsew_q;
        exec_new_vmask_c       = staged_vmask_q;
        exec_wr_aux_c          = 1'b0;
        exec_new_aux_c         = aux6_q;
        exec_wr_next_pc_c      = 1'b0;
        exec_new_next_pc_c     = macro_next_pc_q;
        exec_buf_store_c       = 1'b0;
        exec_buf_store_addr_c  = 64'd0;
        exec_buf_store_data_c  = 64'd0;
        exec_buf_store_size_c  = 2'd0;
        exec_buf_vstore_c      = 1'b0;
        exec_buf_vstore_addr_c = 64'd0;
        exec_buf_vstore_data_c = 128'd0;
        exec_count_fp_uop_c    = 1'b0;
        exec_count_vec_uop_c   = 1'b0;

        uop_v      = micro_mem_q[upc_q[MICRO_IDX_W-1:0]];
        op_v       = uop_v[4:0];
        dst_type_v = uop_v[7:5];
        dst_idx_v  = uop_v[12:8];
        s1_type_v  = uop_v[15:13];
        s1_idx_v   = uop_v[20:16];
        s2_type_v  = uop_v[23:21];
        s2_idx_v   = uop_v[28:24];
        op_sz_v    = uop_v[30:29];
        upd_aux_v  = uop_v[31];
        imm32_v    = uop_v[63:32];

        v1_v = read_operand(
            s1_type_v, s1_idx_v, imm32_v, macro_next_pc_q, aux6_q, staged_fp_aux5_q, staged_fp_rm_q,
            parsed_fields_q[0], parsed_fields_q[1], parsed_fields_q[2], parsed_fields_q[3],
            slot_commit_val_c[s1_idx_v[GUEST_IDX_W-1:0]],
            temps_q[s1_idx_v[TEMP_IDX_W-1:0]],
            fp_commit_val_c[s1_idx_v[FP_IDX_W-1:0]]
        );
        v2_v = read_operand(
            s2_type_v, s2_idx_v, imm32_v, macro_next_pc_q, aux6_q, staged_fp_aux5_q, staged_fp_rm_q,
            parsed_fields_q[0], parsed_fields_q[1], parsed_fields_q[2], parsed_fields_q[3],
            slot_commit_val_c[s2_idx_v[GUEST_IDX_W-1:0]],
            temps_q[s2_idx_v[TEMP_IDX_W-1:0]],
            fp_commit_val_c[s2_idx_v[FP_IDX_W-1:0]]
        );

        s1_fp_idx_eff_v = 5'd0;
        s2_fp_idx_eff_v = 5'd0;
        s3_fp_idx_eff_v = 5'd0;
        dst_fp_idx_eff_v = 5'd0;
        s1_guest_eff_v  = 5'd0;
        dst_guest_eff_v = 5'd0;
        s1_vec_eff_v    = 5'd0;
        s2_vec_eff_v    = 5'd0;
        s3_vec_eff_v    = 5'd0;
        dst_vec_eff_v   = 5'd0;
        v1_offs_v       = 64'd0;
        mem_base_v      = 64'd0;
        mem_disp_v      = 64'd0;
        fp_subop_v      = 8'd0;
        fp_fmt_v        = 1'b0;
        fp_rm_raw_v     = 3'd0;
        fp_rm_eff_v     = 3'd0;
        fp_indirect_v   = 1'b0;
        raw_fp1_v       = 64'd0;
        raw_fp2_v       = 64'd0;
        raw_fp3_v       = 64'd0;
        fp1_u_v         = 64'd0;
        fp2_u_v         = 64'd0;
        fp3_u_v         = 64'd0;
        v_eff_vl_v      = 5'd0;
        v_eff_sew_v     = 2'd0;
        v_eff_mask_v    = 16'd0;
        v_max_lanes_v   = 5'd0;
        v_subop_v       = 8'd0;
        v_s1_val_v      = 128'd0;
        v_s2_val_v      = 128'd0;
        v_dst_old_v     = 128'd0;
        v_res_vec_v     = 128'd0;
        v_splat_scalar_v = 64'd0;
        v_a8_v          = 8'd0;
        v_b8_v          = 8'd0;
        v_a16_v         = 16'd0;
        v_b16_v         = 16'd0;
        v_a32_v         = 32'd0;
        v_b32_v         = 32'd0;
        v_a64_v         = 64'd0;
        v_b64_v         = 64'd0;
        v_act4_v        = 4'd0;
        v_first_act_v   = 3'd0;
        v_has_act_v     = 1'b0;
        v_red_acc_v     = 64'd0;
        v_red_emask_v   = 64'd0;
        v_red_seed_v    = 64'd0;
        v_red_sbit_v    = 64'd0;
        v_red_sel_b_v   = 1'b0;
        for (int unsigned l = 0; l < 16; l = l + 1) begin
            v_red_en_v[l]  = 1'b0;
            v_red_val_v[l] = 64'd0;
        end
        for (int unsigned l = 0; l < 8; l = l + 1) begin
            v_red8_en_v[l]  = 1'b0;
            v_red8_val_v[l] = 64'd0;
        end
        for (int unsigned l = 0; l < 4; l = l + 1) begin
            v_red4_en_v[l]  = 1'b0;
            v_red4_val_v[l] = 64'd0;
        end
        for (int unsigned l = 0; l < 2; l = l + 1) begin
            v_red2_en_v[l]  = 1'b0;
            v_red2_val_v[l] = 64'd0;
        end

        smask_v      = size_mask64(op_sz_v);
        a_m_v        = v1_v & smask_v;
        b_m_v        = v2_v & smask_v;
        wide_sum_v   = 65'd0;
        diff_v       = 64'd0;
        res_v        = 64'd0;
        shamt_v      = (op_sz_v == 2'd3) ? v2_v[5:0] : {1'b0, v2_v[4:0]};
        case (op_sz_v)
            2'd0:    width_bits_v = 7'd8;
            2'd1:    width_bits_v = 7'd16;
            2'd2:    width_bits_v = 7'd32;
            default: width_bits_v = 7'd64;
        endcase
        sar_in_v     = sign_ext_size64(v1_v, op_sz_v);
        c_bit_pos_v  = 7'd0;
        c_v          = aux6_q[5];
        v_v          = aux6_q[4];
        z_v          = 1'b0;
        s_v          = 1'b0;
        pf_v         = 1'b0;
        hc_v         = aux6_q[0];

        aux_en_v      = 6'd0;
        perm_wmask_v  = 64'd0;
        perm_packed_v = 64'd0;
        pos_v         = 5'd0;
        tgt_bit_v     = 6'd0;
        mm_mask_v     = 64'd0;
        br_cond_v     = 1'b0;
        br_base_v     = 64'd0;
        br_tgt_v      = 64'd0;
        st_ea_v       = 64'd0;
        st_data_v     = 64'd0;

        if (state_q == ST_EXEC) begin
            if (redirect_i) begin
                exec_do_fault_c   = 1'b0;
            end else if (pending_undef_tpl_q || !micro_valid_q[upc_q[MICRO_IDX_W-1:0]]) begin
                exec_do_fault_c   = 1'b1;
                exec_fault_code_c = FAULT_MICRO_UNDEF_TPL;
            end else if (step_cnt_q >= 8'(MAX_MICRO_STEPS - 1)) begin
                exec_do_fault_c   = 1'b1;
                exec_fault_code_c = FAULT_MICRO_STEP_LIMIT;
            end else begin
                case (op_v)
                    UOP_NOP: begin
                        // no-op
                    end

                    UOP_ADD: begin
                        wide_sum_v = {1'b0, a_m_v} + {1'b0, b_m_v};
                        res_v      = wide_sum_v[63:0] & smask_v;
                        case (op_sz_v)
                            2'd0:    c_v = wide_sum_v[8];
                            2'd1:    c_v = wide_sum_v[16];
                            2'd2:    c_v = wide_sum_v[32];
                            default: c_v = wide_sum_v[64];
                        endcase
                        v_v        = (sign_bit64(a_m_v, op_sz_v) == sign_bit64(b_m_v, op_sz_v)) &&
                                     (sign_bit64(res_v, op_sz_v) != sign_bit64(a_m_v, op_sz_v));
                        hc_v       = (({1'b0, a_m_v[3:0]} + {1'b0, b_m_v[3:0]}) >= 5'd16);
                        z_v        = (res_v == 64'd0);
                        s_v        = sign_bit64(res_v, op_sz_v);
                        pf_v       = ~(^res_v[7:0]);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                        if (upd_aux_v) begin
                            exec_wr_aux_c  = 1'b1;
                            exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v};
                        end
                    end

                    UOP_SUB, UOP_CMP: begin
                        diff_v      = a_m_v - b_m_v;
                        res_v       = diff_v & smask_v;
                        c_v         = (a_m_v < b_m_v);
                        v_v         = (sign_bit64(a_m_v, op_sz_v) != sign_bit64(b_m_v, op_sz_v)) &&
                                      (sign_bit64(res_v, op_sz_v) != sign_bit64(a_m_v, op_sz_v));
                        hc_v        = (a_m_v[3:0] < b_m_v[3:0]);
                        z_v         = (res_v == 64'd0);
                        s_v         = sign_bit64(res_v, op_sz_v);
                        pf_v        = ~(^res_v[7:0]);
                        if (op_v == UOP_SUB) begin
                            exec_wr_reg_c  = 1'b1;
                            exec_wr_type_c = dst_type_v;
                            exec_wr_idx_c  = dst_idx_v;
                            exec_wr_val_c  = res_v;
                        end
                        if (upd_aux_v || (op_v == UOP_CMP)) begin
                            exec_wr_aux_c  = 1'b1;
                            exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v};
                        end
                    end

                    UOP_AND, UOP_OR, UOP_XOR: begin
                        if (op_v == UOP_AND)      res_v = (a_m_v & b_m_v) & smask_v;
                        else if (op_v == UOP_OR)  res_v = (a_m_v | b_m_v) & smask_v;
                        else                      res_v = (a_m_v ^ b_m_v) & smask_v;
                        c_v  = 1'b0;
                        v_v  = 1'b0;
                        z_v  = (res_v == 64'd0);
                        s_v  = sign_bit64(res_v, op_sz_v);
                        pf_v = ~(^res_v[7:0]);
                        hc_v = 1'b0;
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                        if (upd_aux_v) begin
                            exec_wr_aux_c  = 1'b1;
                            exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v};
                        end
                    end

                    UOP_SHL: begin
                        res_v = (a_m_v << shamt_v) & smask_v;
                        if ((shamt_v != 6'd0) && ({1'b0, shamt_v} <= width_bits_v)) begin
                            c_bit_pos_v = width_bits_v - {1'b0, shamt_v};
                            c_v = (((a_m_v >> c_bit_pos_v) & 64'd1) != 64'd0);
                        end else if (shamt_v != 6'd0) begin
                            c_v = 1'b0;
                        end
                        if (shamt_v == 6'd1) begin
                            v_v = sign_bit64(res_v, op_sz_v) ^ c_v;
                        end
                        z_v  = (res_v == 64'd0);
                        s_v  = sign_bit64(res_v, op_sz_v);
                        pf_v = ~(^res_v[7:0]);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                        if (upd_aux_v) begin
                            exec_wr_aux_c  = 1'b1;
                            exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v};
                        end
                    end

                    UOP_SHR: begin
                        res_v = (a_m_v >> shamt_v) & smask_v;
                        if ((shamt_v != 6'd0) && ({1'b0, shamt_v} <= width_bits_v)) begin
                            c_v = (((a_m_v >> (shamt_v - 6'd1)) & 64'd1) != 64'd0);
                        end else if (shamt_v != 6'd0) begin
                            c_v = 1'b0;
                        end
                        if (shamt_v == 6'd1) begin
                            v_v = sign_bit64(a_m_v, op_sz_v);
                        end
                        z_v  = (res_v == 64'd0);
                        s_v  = sign_bit64(res_v, op_sz_v);
                        pf_v = ~(^res_v[7:0]);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                        if (upd_aux_v) begin
                            exec_wr_aux_c  = 1'b1;
                            exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v};
                        end
                    end

                    UOP_SAR: begin
                        res_v = $unsigned($signed(sar_in_v) >>> shamt_v) & smask_v;
                        if ((shamt_v != 6'd0) && ({1'b0, shamt_v} <= width_bits_v)) begin
                            c_v = (((a_m_v >> (shamt_v - 6'd1)) & 64'd1) != 64'd0);
                        end else if (shamt_v != 6'd0) begin
                            c_v = sign_bit64(a_m_v, op_sz_v);
                        end
                        if (shamt_v == 6'd1) begin
                            v_v = 1'b0;
                        end
                        z_v  = (res_v == 64'd0);
                        s_v  = sign_bit64(res_v, op_sz_v);
                        pf_v = ~(^res_v[7:0]);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                        if (upd_aux_v) begin
                            exec_wr_aux_c  = 1'b1;
                            exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v};
                        end
                    end

                    UOP_MUL: begin
                        res_v = (a_m_v * b_m_v) & smask_v;
                        z_v   = (res_v == 64'd0);
                        s_v   = sign_bit64(res_v, op_sz_v);
                        pf_v  = ~(^res_v[7:0]);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                        if (upd_aux_v) begin
                            exec_wr_aux_c  = 1'b1;
                            exec_new_aux_c = {c_v, v_v, z_v, s_v, pf_v, hc_v};
                        end
                    end

                    // Evolution 3: Generic aux6 -> destination bit permutation + write mask
                    UOP_BIT_PERMUTE_PACK: begin
                        if (s2_type_v != REG_IMM) begin
                            perm_wmask_v = v2_v;
                        end else begin
                            aux_en_v = (s2_idx_v == 5'd0) ? 6'b111111 : {upd_aux_v, s2_idx_v};
                            for (int unsigned b = 0; b < 6; b = b + 1) begin
                                if (aux_en_v[b]) begin
                                    pos_v     = imm32_v[b * 5 +: 5];
                                    tgt_bit_v = {imm32_v[30], pos_v};
                                    perm_wmask_v = perm_wmask_v | (64'd1 << tgt_bit_v);
                                end
                            end
                        end
                        for (int unsigned b = 0; b < 6; b = b + 1) begin
                            if (aux6_q[b]) begin
                                pos_v     = imm32_v[b * 5 +: 5];
                                tgt_bit_v = {imm32_v[30], pos_v};
                                if ((s2_type_v != REG_IMM) || aux_en_v[b]) begin
                                    perm_packed_v = perm_packed_v | (64'd1 << tgt_bit_v);
                                end
                            end
                        end
                        res_v = (v1_v & ~perm_wmask_v) | (perm_packed_v & perm_wmask_v);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                    end

                    UOP_MASK_MERGE: begin
                        mm_mask_v = (imm32_v != 32'd0) ? {32'd0, imm32_v} : smask_v;
                        res_v     = (v1_v & ~mm_mask_v) | (v2_v & mm_mask_v);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                    end

                    UOP_ZERO_EXT: begin
                        res_v = a_m_v;
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                    end

                    UOP_SIGN_EXT: begin
                        res_v = sign_ext_size64(v1_v, op_sz_v);
                        exec_wr_reg_c  = 1'b1;
                        exec_wr_type_c = dst_type_v;
                        exec_wr_idx_c  = dst_idx_v;
                        exec_wr_val_c  = res_v;
                    end

                    UOP_LOAD: begin
                        exec_start_load_c    = 1'b1;
                        exec_load_is_fp_c    = 1'b0;
                        exec_load_addr_c     = v1_v + v2_v;
                        exec_load_size_c     = op_sz_v;
                        exec_load_dst_type_c = dst_type_v;
                        exec_load_dst_idx_c  = dst_idx_v;
                    end

                    UOP_STORE: begin
                        st_ea_v   = (s1_type_v == REG_IMM)
                                    ? v1_v
                                    : (v1_v + {{32{imm32_v[31]}}, imm32_v});
                        st_data_v = b_m_v;
                        if (MUT_SPEC_MMIO) begin
                            // NEGATIVE CONTROL: emits store to memory/MMIO before EXPANSION_DONE!
                            exec_spec_mmio_c      = 1'b1;
                            exec_spec_mmio_addr_c = st_ea_v;
                            exec_spec_mmio_data_c = st_data_v;
                            exec_spec_mmio_size_c = op_sz_v;
                        end
                        if (buf_store_valid_q) begin
                            exec_do_fault_c   = 1'b1;
                            exec_fault_code_c = FAULT_MICRO_DELTA_OVF;
                        end else begin
                            exec_buf_store_c      = 1'b1;
                            exec_buf_store_addr_c = st_ea_v;
                            exec_buf_store_data_c = st_data_v;
                            exec_buf_store_size_c = op_sz_v;
                        end
                    end

                    UOP_BRANCH_COND: begin
                        case (dst_idx_v[3:0])
                            4'd0:    br_cond_v = 1'b1;
                            4'd1:    br_cond_v = aux6_q[3];                         // EQ: Z==1
                            4'd2:    br_cond_v = !aux6_q[3];                        // NE: Z==0
                            4'd3:    br_cond_v = aux6_q[5];                         // CS: C==1
                            4'd4:    br_cond_v = !aux6_q[5];                        // CC: C==0
                            4'd5:    br_cond_v = aux6_q[2];                         // MI: S==1
                            4'd6:    br_cond_v = !aux6_q[2];                        // PL: S==0
                            4'd7:    br_cond_v = aux6_q[4];                         // VS: V==1
                            4'd8:    br_cond_v = !aux6_q[4];                        // VC: V==0
                            4'd9:    br_cond_v = (aux6_q[2] != aux6_q[4]);          // LT: S!=V
                            4'd10:   br_cond_v = (aux6_q[2] == aux6_q[4]);          // GE: S==V
                            4'd11:   br_cond_v = aux6_q[3] || (aux6_q[2] != aux6_q[4]); // LE
                            4'd12:   br_cond_v = !aux6_q[3] && (aux6_q[2] == aux6_q[4]); // GT
                            4'd13:   br_cond_v = aux6_q[5] || aux6_q[3];            // LS: C||Z
                            4'd14:   br_cond_v = !aux6_q[5] && !aux6_q[3];          // HI: !C&&!Z
                            default: br_cond_v = (v1_v != 64'd0);                   // NZ: src1!=0
                        endcase
                        if (br_cond_v) begin
                            if (dst_type_v == REG_NEXT_PC) begin
                                br_base_v = (s2_idx_v == 5'd1) ? macro_fallthrough_pc_q : macro_pc_q;
                                br_tgt_v  = (s2_type_v == REG_IMM)
                                            ? (br_base_v + {{32{imm32_v[31]}}, imm32_v})
                                            : v2_v;
                                exec_wr_next_pc_c  = 1'b1;
                                exec_new_next_pc_c = br_tgt_v;
                            end else begin
                                exec_next_upc_c = imm32_v[7:0];
                            end
                        end
                    end

                    UOP_TRAP: begin
                        exec_do_fault_c   = 1'b1;
                        exec_fault_code_c = (imm32_v[7:0] != 8'd0) ? imm32_v[7:0] : FAULT_MICRO_TRAP;
                    end

                    UOP_ASSIST: begin
                        exec_do_assist_c   = 1'b1;
                        exec_assist_code_c = imm32_v[7:0];
                    end

                    UOP_EXPANSION_DONE: begin
                        if (buf_store_valid_q) begin
                            exec_start_store_commit_c = 1'b1;
                        end else if (buf_vstore_valid_q) begin
                            exec_start_vstore_commit_c = 1'b1;
                        end else begin
                            exec_do_commit_c = 1'b1;
                        end
                    end

                    UOP_FP_OP: begin
                        exec_count_fp_uop_c     = 1'b1;
                        fp_subop_v              = imm32_v[7:0];
                        fp_fmt_v                = imm32_v[8];
                        fp_rm_raw_v             = imm32_v[11:9];
                        fp_rm_eff_v             = (fp_rm_raw_v == 3'd7) ? staged_fp_rm_q : fp_rm_raw_v;
                        fp_indirect_v           = imm32_v[23];
                        s1_fp_idx_eff_v         = fp_indirect_v ? parsed_fields_q[s1_idx_v[1:0]][4:0] : s1_idx_v;
                        s2_fp_idx_eff_v         = fp_indirect_v ? parsed_fields_q[s2_idx_v[1:0]][4:0] : s2_idx_v;
                        s3_fp_idx_eff_v         = fp_indirect_v ? parsed_fields_q[imm32_v[13:12]][4:0] : imm32_v[16:12];
                        dst_fp_idx_eff_v        = fp_indirect_v ? parsed_fields_q[dst_idx_v[1:0]][4:0] : dst_idx_v;
                        s1_guest_eff_v          = (fp_indirect_v && (s1_type_v == REG_PARSED_FIELD))
                                                  ? parsed_fields_q[s1_idx_v[1:0]][4:0]
                                                  : s1_idx_v;
                        dst_guest_eff_v         = (dst_type_v == REG_PARSED_FIELD)
                                                  ? parsed_fields_q[dst_idx_v[1:0]][4:0]
                                                  : dst_idx_v;

                        raw_fp1_v = (s1_type_v == REG_FP_SLOT)
                                    ? fp_commit_val_c[s1_fp_idx_eff_v[FP_IDX_W-1:0]]
                                    : v1_v;
                        raw_fp2_v = (s2_type_v == REG_FP_SLOT)
                                    ? fp_commit_val_c[s2_fp_idx_eff_v[FP_IDX_W-1:0]]
                                    : v2_v;
                        raw_fp3_v = imm32_v[21]
                                    ? temps_q[imm32_v[12 +: TEMP_IDX_W]]
                                    : fp_commit_val_c[s3_fp_idx_eff_v[FP_IDX_W-1:0]];
                        fp1_u_v   = fp_fmt_v ? unbox_f32(raw_fp1_v) : raw_fp1_v;
                        fp2_u_v   = fp_fmt_v ? unbox_f32(raw_fp2_v) : raw_fp2_v;
                        fp3_u_v   = fp_fmt_v ? unbox_f32(raw_fp3_v) : raw_fp3_v;

                        if (fp_subop_v > FP_SUB_FCLASS) begin
                            exec_do_fault_c   = 1'b1;
                            exec_fault_code_c = FAULT_MICRO_UNDEF_TPL;
                        end else begin
                            exec_start_fp_c         = 1'b1;
                            exec_fp_op_c            = map_fp_subop(fp_subop_v);
                            exec_fp_fmt_c           = fp_fmt_v;
                            exec_fp_rm_c            = fp_rm_eff_v;
                            exec_fp_iw_c            = (op_sz_v == 2'd3);
                            exec_fp_is_c            = ~imm32_v[20];
                            exec_fp_suppress_aux5_c = imm32_v[22];
                            exec_fp_dst_type_c      = (dst_type_v == REG_PARSED_FIELD) ? REG_GUEST_SLOT : dst_type_v;
                            exec_fp_dst_slot_c      = (dst_type_v == REG_FP_SLOT) ? dst_fp_idx_eff_v : dst_guest_eff_v;

                            if (fp_subop_v == FP_SUB_CVT_F2F) begin
                                exec_fp_op_c      = fp_fmt_v ? mosaic_pkg::FP_CVT_FS : mosaic_pkg::FP_CVT_SF;
                                exec_fp_a_c       = fp_fmt_v ? raw_fp1_v : unbox_f32(raw_fp1_v);
                                exec_fp_box_res_c = fp_fmt_v;
                            end else if ((fp_subop_v == FP_SUB_CVT_I2F) || (fp_subop_v == FP_SUB_MV_I2F)) begin
                                exec_fp_a_c       = (fp_indirect_v && (s1_type_v == REG_PARSED_FIELD))
                                                    ? slot_commit_val_c[s1_guest_eff_v[GUEST_IDX_W-1:0]]
                                                    : v1_v;
                                exec_fp_box_res_c = fp_fmt_v;
                            end else if (fp_subop_v == FP_SUB_MV_F2I) begin
                                exec_fp_a_c          = raw_fp1_v;
                                exec_fp_box_res_c    = 1'b0;
                                exec_fp_zext32_res_c = fp_fmt_v && imm32_v[20];
                            end else if ((fp_subop_v == FP_SUB_CVT_F2I) ||
                                         (fp_subop_v == FP_SUB_CMP_EQ)  ||
                                         (fp_subop_v == FP_SUB_CMP_LT)  ||
                                         (fp_subop_v == FP_SUB_CMP_LE)  ||
                                         (fp_subop_v == FP_SUB_FCLASS)) begin
                                exec_fp_a_c       = fp1_u_v;
                                exec_fp_b_c       = fp2_u_v;
                                exec_fp_box_res_c = 1'b0;
                            end else begin
                                exec_fp_a_c       = fp1_u_v;
                                exec_fp_b_c       = fp2_u_v;
                                exec_fp_c_c       = fp3_u_v;
                                exec_fp_box_res_c = fp_fmt_v;
                            end
                        end
                    end

                    UOP_FLOAD: begin
                        exec_count_fp_uop_c  = 1'b1;
                        mem_base_v           = (s1_type_v == REG_PARSED_FIELD)
                                               ? slot_commit_val_c[parsed_fields_q[s1_idx_v[1:0]][GUEST_IDX_W-1:0]]
                                               : v1_v;
                        v1_offs_v            = ((s1_type_v == REG_IMM) && (s2_type_v == REG_IMM)) ? 64'd0 : v2_v;
                        exec_start_load_c    = 1'b1;
                        exec_load_is_fp_c    = 1'b1;
                        exec_load_addr_c     = mem_base_v + v1_offs_v;
                        exec_load_size_c     = op_sz_v;
                        exec_load_dst_type_c = (dst_type_v == REG_TEMP_SSA) ? REG_TEMP_SSA : REG_FP_SLOT;
                        exec_load_dst_idx_c  = (dst_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[dst_idx_v[1:0]][4:0]
                                               : dst_idx_v;
                    end

                    UOP_FSTORE: begin
                        exec_count_fp_uop_c = 1'b1;
                        mem_base_v  = (s1_type_v == REG_PARSED_FIELD)
                                      ? slot_commit_val_c[parsed_fields_q[s1_idx_v[1:0]][GUEST_IDX_W-1:0]]
                                      : v1_v;
                        mem_disp_v  = (dst_type_v == REG_PARSED_FIELD)
                                      ? (parsed_fields_q[dst_idx_v[1:0]] + {{32{imm32_v[31]}}, imm32_v})
                                      : {{32{imm32_v[31]}}, imm32_v};
                        st_ea_v     = (s1_type_v == REG_IMM) ? mem_base_v : (mem_base_v + mem_disp_v);
                        s2_fp_idx_eff_v = (s2_type_v == REG_PARSED_FIELD)
                                          ? parsed_fields_q[s2_idx_v[1:0]][4:0]
                                          : s2_idx_v;
                        raw_fp2_v   = (s2_type_v == REG_TEMP_SSA)
                                      ? temps_q[s2_idx_v[TEMP_IDX_W-1:0]]
                                      : fp_commit_val_c[s2_fp_idx_eff_v[FP_IDX_W-1:0]];
                        st_data_v   = (op_sz_v == 2'd2) ? {32'd0, raw_fp2_v[31:0]} : raw_fp2_v;
                        if (MUT_SPEC_MMIO) begin
                            exec_spec_mmio_c      = 1'b1;
                            exec_spec_mmio_addr_c = st_ea_v;
                            exec_spec_mmio_data_c = st_data_v;
                            exec_spec_mmio_size_c = op_sz_v;
                        end
                        if (buf_store_valid_q) begin
                            exec_do_fault_c   = 1'b1;
                            exec_fault_code_c = FAULT_MICRO_DELTA_OVF;
                        end else begin
                            exec_buf_store_c      = 1'b1;
                            exec_buf_store_addr_c = st_ea_v;
                            exec_buf_store_data_c = st_data_v;
                            exec_buf_store_size_c = op_sz_v;
                        end
                    end

                    UOP_VSET_CFG: begin
                        exec_count_vec_uop_c = 1'b1;
                        exec_wr_vcfg_c       = 1'b1;
                        exec_new_vsew_c      = op_sz_v;
                        if (s1_type_v == REG_IMM) begin
                            exec_new_vl_c    = (imm32_v[4:0] > 5'd16) ? 5'd16 : imm32_v[4:0];
                            exec_new_vmask_c = imm32_v[21] ? 16'hFFFF : imm32_v[20:5];
                        end else begin
                            exec_new_vl_c    = (v1_v[63:0] > 64'd16) ? 5'd16 : v1_v[4:0];
                            exec_new_vmask_c = ((s2_type_v != REG_IMM) || (s2_idx_v != 5'd0))
                                               ? v2_v[15:0]
                                               : (imm32_v[21] ? 16'hFFFF : imm32_v[15:0]);
                        end
                        if ((dst_type_v == REG_TEMP_SSA) ||
                            ((dst_type_v == REG_GUEST_SLOT) && imm32_v[22])) begin
                            exec_wr_reg_c  = 1'b1;
                            exec_wr_type_c = dst_type_v;
                            exec_wr_idx_c  = dst_idx_v;
                            exec_wr_val_c  = {59'd0, exec_new_vl_c};
                        end
                    end

                    UOP_VINT_OP: begin
                        exec_count_vec_uop_c = 1'b1;
                        v_subop_v            = imm32_v[7:0];
                        v_eff_sew_v          = imm32_v[24] ? op_sz_v : staged_vsew_q;
                        v_max_lanes_v        = (5'd16 >> v_eff_sew_v);
                        v_eff_vl_v           = imm32_v[24]
                                               ? v_max_lanes_v
                                               : ((staged_vl_q > v_max_lanes_v) ? v_max_lanes_v : staged_vl_q);
                        v_eff_mask_v         = imm32_v[24] ? 16'hFFFF : staged_vmask_q;
                        dst_vec_eff_v        = (dst_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[dst_idx_v[1:0]][4:0]
                                               : dst_idx_v;
                        s1_vec_eff_v         = (s1_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[s1_idx_v[1:0]][4:0]
                                               : s1_idx_v;
                        s2_vec_eff_v         = (s2_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[s2_idx_v[1:0]][4:0]
                                               : s2_idx_v;
                        v_s1_val_v           = vec_commit_val_c[s1_vec_eff_v[VEC_IDX_W-1:0]];
                        v_s2_val_v           = vec_commit_val_c[s2_vec_eff_v[VEC_IDX_W-1:0]];
                        v_dst_old_v          = vec_commit_val_c[dst_vec_eff_v[VEC_IDX_W-1:0]];
                        v_splat_scalar_v     = (imm32_v[19] && (s1_type_v == REG_PARSED_FIELD))
                                               ? slot_commit_val_c[parsed_fields_q[s1_idx_v[1:0]][GUEST_IDX_W-1:0]]
                                               : v1_v;
                        v_res_vec_v          = v_dst_old_v;
                        if (v_subop_v > VINT_SPLAT) begin
                            exec_do_fault_c   = 1'b1;
                            exec_fault_code_c = FAULT_MICRO_UNDEF_TPL;
                        end else begin
                            case (v_eff_sew_v)
                                2'd0: begin
                                    for (int unsigned l = 0; l < 16; l = l + 1) begin
                                        if ((5'(l) < v_eff_vl_v) && v_eff_mask_v[l]) begin
                                            v_a8_v = (v_subop_v == VINT_SPLAT)
                                                     ? v_splat_scalar_v[7:0]
                                                     : v_s1_val_v[(l * 8) +: 8];
                                            v_b8_v = ((s2_type_v == REG_IMM) || (s2_type_v == REG_TEMP_SSA))
                                                     ? v2_v[7:0]
                                                     : v_s2_val_v[(l * 8) +: 8];
                                            case (v_subop_v)
                                                VINT_ADD:   v_res_vec_v[(l * 8) +: 8] = v_a8_v + v_b8_v;
                                                VINT_SUB:   v_res_vec_v[(l * 8) +: 8] = v_a8_v - v_b8_v;
                                                VINT_AND:   v_res_vec_v[(l * 8) +: 8] = v_a8_v & v_b8_v;
                                                VINT_OR:    v_res_vec_v[(l * 8) +: 8] = v_a8_v | v_b8_v;
                                                VINT_XOR:   v_res_vec_v[(l * 8) +: 8] = v_a8_v ^ v_b8_v;
                                                VINT_MUL:   v_res_vec_v[(l * 8) +: 8] = v_a8_v * v_b8_v;
                                                VINT_MIN:   v_res_vec_v[(l * 8) +: 8] =
                                                    ((imm32_v[8] ? v_a8_v : (v_a8_v ^ 8'h80)) <
                                                     (imm32_v[8] ? v_b8_v : (v_b8_v ^ 8'h80))) ? v_a8_v : v_b8_v;
                                                VINT_MAX:   v_res_vec_v[(l * 8) +: 8] =
                                                    ((imm32_v[8] ? v_a8_v : (v_a8_v ^ 8'h80)) >
                                                     (imm32_v[8] ? v_b8_v : (v_b8_v ^ 8'h80))) ? v_a8_v : v_b8_v;
                                                default:    v_res_vec_v[(l * 8) +: 8] = v_a8_v;
                                            endcase
                                        end
                                    end
                                end
                                2'd1: begin
                                    for (int unsigned l = 0; l < 8; l = l + 1) begin
                                        if ((5'(l) < v_eff_vl_v) && v_eff_mask_v[l]) begin
                                            v_a16_v = (v_subop_v == VINT_SPLAT)
                                                      ? v_splat_scalar_v[15:0]
                                                      : v_s1_val_v[(l * 16) +: 16];
                                            v_b16_v = ((s2_type_v == REG_IMM) || (s2_type_v == REG_TEMP_SSA))
                                                      ? v2_v[15:0]
                                                      : v_s2_val_v[(l * 16) +: 16];
                                            case (v_subop_v)
                                                VINT_ADD:   v_res_vec_v[(l * 16) +: 16] = v_a16_v + v_b16_v;
                                                VINT_SUB:   v_res_vec_v[(l * 16) +: 16] = v_a16_v - v_b16_v;
                                                VINT_AND:   v_res_vec_v[(l * 16) +: 16] = v_a16_v & v_b16_v;
                                                VINT_OR:    v_res_vec_v[(l * 16) +: 16] = v_a16_v | v_b16_v;
                                                VINT_XOR:   v_res_vec_v[(l * 16) +: 16] = v_a16_v ^ v_b16_v;
                                                VINT_MUL:   v_res_vec_v[(l * 16) +: 16] = v_a16_v * v_b16_v;
                                                VINT_MIN:   v_res_vec_v[(l * 16) +: 16] =
                                                    ((imm32_v[8] ? v_a16_v : (v_a16_v ^ 16'h8000)) <
                                                     (imm32_v[8] ? v_b16_v : (v_b16_v ^ 16'h8000))) ? v_a16_v : v_b16_v;
                                                VINT_MAX:   v_res_vec_v[(l * 16) +: 16] =
                                                    ((imm32_v[8] ? v_a16_v : (v_a16_v ^ 16'h8000)) >
                                                     (imm32_v[8] ? v_b16_v : (v_b16_v ^ 16'h8000))) ? v_a16_v : v_b16_v;
                                                default:    v_res_vec_v[(l * 16) +: 16] = v_a16_v;
                                            endcase
                                        end
                                    end
                                end
                                2'd2: begin
                                    for (int unsigned l = 0; l < 4; l = l + 1) begin
                                        if ((5'(l) < v_eff_vl_v) && v_eff_mask_v[l]) begin
                                            v_a32_v = (v_subop_v == VINT_SPLAT)
                                                      ? v_splat_scalar_v[31:0]
                                                      : v_s1_val_v[(l * 32) +: 32];
                                            v_b32_v = ((s2_type_v == REG_IMM) || (s2_type_v == REG_TEMP_SSA))
                                                      ? v2_v[31:0]
                                                      : v_s2_val_v[(l * 32) +: 32];
                                            case (v_subop_v)
                                                VINT_ADD:   v_res_vec_v[(l * 32) +: 32] = v_a32_v + v_b32_v;
                                                VINT_SUB:   v_res_vec_v[(l * 32) +: 32] = v_a32_v - v_b32_v;
                                                VINT_AND:   v_res_vec_v[(l * 32) +: 32] = v_a32_v & v_b32_v;
                                                VINT_OR:    v_res_vec_v[(l * 32) +: 32] = v_a32_v | v_b32_v;
                                                VINT_XOR:   v_res_vec_v[(l * 32) +: 32] = v_a32_v ^ v_b32_v;
                                                VINT_MUL:   v_res_vec_v[(l * 32) +: 32] = v_a32_v * v_b32_v;
                                                VINT_MIN:   v_res_vec_v[(l * 32) +: 32] =
                                                    ((imm32_v[8] ? v_a32_v : (v_a32_v ^ 32'h8000_0000)) <
                                                     (imm32_v[8] ? v_b32_v : (v_b32_v ^ 32'h8000_0000))) ? v_a32_v : v_b32_v;
                                                VINT_MAX:   v_res_vec_v[(l * 32) +: 32] =
                                                    ((imm32_v[8] ? v_a32_v : (v_a32_v ^ 32'h8000_0000)) >
                                                     (imm32_v[8] ? v_b32_v : (v_b32_v ^ 32'h8000_0000))) ? v_a32_v : v_b32_v;
                                                default:    v_res_vec_v[(l * 32) +: 32] = v_a32_v;
                                            endcase
                                        end
                                    end
                                end
                                default: begin
                                    for (int unsigned l = 0; l < 2; l = l + 1) begin
                                        if ((5'(l) < v_eff_vl_v) && v_eff_mask_v[l]) begin
                                            v_a64_v = (v_subop_v == VINT_SPLAT)
                                                      ? v_splat_scalar_v
                                                      : v_s1_val_v[(l * 64) +: 64];
                                            v_b64_v = ((s2_type_v == REG_IMM) || (s2_type_v == REG_TEMP_SSA))
                                                      ? v2_v
                                                      : v_s2_val_v[(l * 64) +: 64];
                                            case (v_subop_v)
                                                VINT_ADD:   v_res_vec_v[(l * 64) +: 64] = v_a64_v + v_b64_v;
                                                VINT_SUB:   v_res_vec_v[(l * 64) +: 64] = v_a64_v - v_b64_v;
                                                VINT_AND:   v_res_vec_v[(l * 64) +: 64] = v_a64_v & v_b64_v;
                                                VINT_OR:    v_res_vec_v[(l * 64) +: 64] = v_a64_v | v_b64_v;
                                                VINT_XOR:   v_res_vec_v[(l * 64) +: 64] = v_a64_v ^ v_b64_v;
                                                VINT_MUL:   v_res_vec_v[(l * 64) +: 64] = v_a64_v * v_b64_v;
                                                VINT_MIN:   v_res_vec_v[(l * 64) +: 64] =
                                                    ((imm32_v[8] ? v_a64_v : (v_a64_v ^ 64'h8000_0000_0000_0000)) <
                                                     (imm32_v[8] ? v_b64_v : (v_b64_v ^ 64'h8000_0000_0000_0000))) ? v_a64_v : v_b64_v;
                                                VINT_MAX:   v_res_vec_v[(l * 64) +: 64] =
                                                    ((imm32_v[8] ? v_a64_v : (v_a64_v ^ 64'h8000_0000_0000_0000)) >
                                                     (imm32_v[8] ? v_b64_v : (v_b64_v ^ 64'h8000_0000_0000_0000))) ? v_a64_v : v_b64_v;
                                                default:    v_res_vec_v[(l * 64) +: 64] = v_a64_v;
                                            endcase
                                        end
                                    end
                                end
                            endcase
                            exec_wr_vec_reg_c  = 1'b1;
                            exec_wr_vec_slot_c = dst_vec_eff_v;
                            exec_wr_vec_val_c  = v_res_vec_v;
                        end
                    end

                    UOP_VFP_OP: begin
                        exec_count_vec_uop_c = 1'b1;
                        v_subop_v            = imm32_v[7:0];
                        v_eff_sew_v          = imm32_v[24] ? op_sz_v : staged_vsew_q;
                        v_max_lanes_v        = (v_eff_sew_v == 2'd2) ? 5'd4 : 5'd2;
                        v_eff_vl_v           = imm32_v[24]
                                               ? v_max_lanes_v
                                               : ((staged_vl_q > v_max_lanes_v) ? v_max_lanes_v : staged_vl_q);
                        v_eff_mask_v         = imm32_v[24] ? 16'hFFFF : staged_vmask_q;
                        dst_vec_eff_v        = (dst_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[dst_idx_v[1:0]][4:0]
                                               : dst_idx_v;
                        s1_vec_eff_v         = (s1_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[s1_idx_v[1:0]][4:0]
                                               : s1_idx_v;
                        s2_vec_eff_v         = (s2_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[s2_idx_v[1:0]][4:0]
                                               : s2_idx_v;
                        s3_vec_eff_v         = imm32_v[21]
                                               ? parsed_fields_q[imm32_v[13:12]][4:0]
                                               : imm32_v[16:12];
                        fp_rm_raw_v          = imm32_v[11:9];
                        fp_rm_eff_v          = (fp_rm_raw_v == 3'd7) ? staged_fp_rm_q : fp_rm_raw_v;

                        if (((v_eff_sew_v != 2'd2) && (v_eff_sew_v != 2'd3)) || (v_subop_v > VFP_NMSUB)) begin
                            exec_do_fault_c   = 1'b1;
                            exec_fault_code_c = FAULT_MICRO_UNDEF_TPL;
                        end else begin
                            for (int unsigned l = 0; l < 4; l = l + 1) begin
                                if ((5'(l) < v_eff_vl_v) && v_eff_mask_v[l]) begin
                                    v_act4_v[l] = 1'b1;
                                end
                            end
                            exec_start_vfp_c               = 1'b1;
                            exec_vfp_is_reduce_c           = 1'b0;
                            exec_vfp_subop_c               = v_subop_v;
                            exec_vfp_fmt_c                 = (v_eff_sew_v == 2'd2);
                            exec_vfp_rm_c                  = fp_rm_eff_v;
                            exec_vfp_mask_c                = v_act4_v;
                            exec_vfp_max_lanes_c           = v_max_lanes_v[2:0];
                            exec_vfp_init_lane_c           = next_act_lane(3'd0, v_act4_v, v_max_lanes_v[2:0]);
                            exec_vfp_s1_val_c              = vec_commit_val_c[s1_vec_eff_v[VEC_IDX_W-1:0]];
                            exec_vfp_s2_val_c              = vec_commit_val_c[s2_vec_eff_v[VEC_IDX_W-1:0]];
                            exec_vfp_s3_val_c              = vec_commit_val_c[s3_vec_eff_v[VEC_IDX_W-1:0]];
                            exec_vfp_acc_init_c            = vec_commit_val_c[dst_vec_eff_v[VEC_IDX_W-1:0]];
                            exec_vfp_dst_is_scalar_guest_c = 1'b0;
                            exec_vfp_dst_type_c            = REG_GUEST_SLOT;
                            exec_vfp_dst_slot_c            = dst_vec_eff_v;
                        end
                    end

                    UOP_VREDUCE: begin
                        exec_count_vec_uop_c = 1'b1;
                        v_subop_v            = imm32_v[7:0];
                        v_eff_sew_v          = imm32_v[24] ? op_sz_v : staged_vsew_q;
                        v_max_lanes_v        = (5'd16 >> v_eff_sew_v);
                        v_eff_vl_v           = imm32_v[24]
                                               ? v_max_lanes_v
                                               : ((staged_vl_q > v_max_lanes_v) ? v_max_lanes_v : staged_vl_q);
                        v_eff_mask_v         = imm32_v[24] ? 16'hFFFF : staged_vmask_q;
                        s1_vec_eff_v         = (s1_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[s1_idx_v[1:0]][4:0]
                                               : s1_idx_v;
                        s2_vec_eff_v         = (s2_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[s2_idx_v[1:0]][4:0]
                                               : s2_idx_v;
                        dst_vec_eff_v        = (dst_type_v == REG_PARSED_FIELD)
                                               ? parsed_fields_q[dst_idx_v[1:0]][4:0]
                                               : dst_idx_v;
                        v_s1_val_v           = vec_commit_val_c[s1_vec_eff_v[VEC_IDX_W-1:0]];
                        v_s2_val_v           = vec_commit_val_c[s2_vec_eff_v[VEC_IDX_W-1:0]];
                        v_red_emask_v        = size_mask64(v_eff_sew_v);

                        if (s2_type_v == REG_IMM)           v_red_seed_v = 64'd0;
                        else if (s2_type_v == REG_FP_SLOT)  v_red_seed_v = fp_commit_val_c[s2_idx_v[FP_IDX_W-1:0]];
                        else if (s2_type_v == REG_TEMP_SSA) v_red_seed_v = temps_q[s2_idx_v[TEMP_IDX_W-1:0]];
                        else                                v_red_seed_v = v_s2_val_v[63:0];

                        if (v_subop_v <= VRED_MIN_INT) begin
                            case (v_eff_sew_v)
                                2'd0:    v_red_sbit_v = 64'h0000_0000_0000_0080;
                                2'd1:    v_red_sbit_v = 64'h0000_0000_0000_8000;
                                2'd2:    v_red_sbit_v = 64'h0000_0000_8000_0000;
                                default: v_red_sbit_v = 64'h8000_0000_0000_0000;
                            endcase
                            for (int unsigned l = 0; l < 16; l = l + 1) begin
                                v_red_en_v[l] = (5'(l) < v_eff_vl_v) && v_eff_mask_v[l];
                                case (v_eff_sew_v)
                                    2'd0:    v_red_val_v[l] = {56'd0, v_s1_val_v[(l * 8) +: 8]};
                                    2'd1:    v_red_val_v[l] = (l < 8) ? {48'd0, v_s1_val_v[(l * 16) +: 16]} : 64'd0;
                                    2'd2:    v_red_val_v[l] = (l < 4) ? {32'd0, v_s1_val_v[(l * 32) +: 32]} : 64'd0;
                                    default: v_red_val_v[l] = (l < 2) ? v_s1_val_v[(l * 64) +: 64] : 64'd0;
                                endcase
                                if (!v_red_en_v[l]) v_red_val_v[l] = 64'd0;
                            end
                            if (v_subop_v == VRED_SUM_INT) begin
                                for (int unsigned l = 0; l < 8; l = l + 1) begin
                                    v_red8_val_v[l] = v_red_val_v[l * 2] + v_red_val_v[l * 2 + 1];
                                    v_red8_en_v[l]  = v_red_en_v[l * 2] | v_red_en_v[l * 2 + 1];
                                end
                                for (int unsigned l = 0; l < 4; l = l + 1) begin
                                    v_red4_val_v[l] = v_red8_val_v[l * 2] + v_red8_val_v[l * 2 + 1];
                                    v_red4_en_v[l]  = v_red8_en_v[l * 2] | v_red8_en_v[l * 2 + 1];
                                end
                                for (int unsigned l = 0; l < 2; l = l + 1) begin
                                    v_red2_val_v[l] = v_red4_val_v[l * 2] + v_red4_val_v[l * 2 + 1];
                                    v_red2_en_v[l]  = v_red4_en_v[l * 2] | v_red4_en_v[l * 2 + 1];
                                end
                                v_red_acc_v = ((imm32_v[17] ? 64'd0 : v_red_seed_v) +
                                               v_red2_val_v[0] + v_red2_val_v[1]) & v_red_emask_v;
                            end else begin
                                for (int unsigned l = 0; l < 8; l = l + 1) begin
                                    v_red8_en_v[l] = v_red_en_v[l * 2] | v_red_en_v[l * 2 + 1];
                                    v_red_sel_b_v  = (!v_red_en_v[l * 2]) ||
                                                     (v_red_en_v[l * 2 + 1] &&
                                                      ((v_subop_v == VRED_MAX_INT)
                                                       ? ((imm32_v[8] ? v_red_val_v[l * 2 + 1] : (v_red_val_v[l * 2 + 1] ^ v_red_sbit_v)) >
                                                          (imm32_v[8] ? v_red_val_v[l * 2]     : (v_red_val_v[l * 2]     ^ v_red_sbit_v)))
                                                       : ((imm32_v[8] ? v_red_val_v[l * 2 + 1] : (v_red_val_v[l * 2 + 1] ^ v_red_sbit_v)) <
                                                          (imm32_v[8] ? v_red_val_v[l * 2]     : (v_red_val_v[l * 2]     ^ v_red_sbit_v)))));
                                    v_red8_val_v[l] = v_red_sel_b_v ? v_red_val_v[l * 2 + 1] : v_red_val_v[l * 2];
                                end
                                for (int unsigned l = 0; l < 4; l = l + 1) begin
                                    v_red4_en_v[l] = v_red8_en_v[l * 2] | v_red8_en_v[l * 2 + 1];
                                    v_red_sel_b_v  = (!v_red8_en_v[l * 2]) ||
                                                     (v_red8_en_v[l * 2 + 1] &&
                                                      ((v_subop_v == VRED_MAX_INT)
                                                       ? ((imm32_v[8] ? v_red8_val_v[l * 2 + 1] : (v_red8_val_v[l * 2 + 1] ^ v_red_sbit_v)) >
                                                          (imm32_v[8] ? v_red8_val_v[l * 2]     : (v_red8_val_v[l * 2]     ^ v_red_sbit_v)))
                                                       : ((imm32_v[8] ? v_red8_val_v[l * 2 + 1] : (v_red8_val_v[l * 2 + 1] ^ v_red_sbit_v)) <
                                                          (imm32_v[8] ? v_red8_val_v[l * 2]     : (v_red8_val_v[l * 2]     ^ v_red_sbit_v)))));
                                    v_red4_val_v[l] = v_red_sel_b_v ? v_red8_val_v[l * 2 + 1] : v_red8_val_v[l * 2];
                                end
                                for (int unsigned l = 0; l < 2; l = l + 1) begin
                                    v_red2_en_v[l] = v_red4_en_v[l * 2] | v_red4_en_v[l * 2 + 1];
                                    v_red_sel_b_v  = (!v_red4_en_v[l * 2]) ||
                                                     (v_red4_en_v[l * 2 + 1] &&
                                                      ((v_subop_v == VRED_MAX_INT)
                                                       ? ((imm32_v[8] ? v_red4_val_v[l * 2 + 1] : (v_red4_val_v[l * 2 + 1] ^ v_red_sbit_v)) >
                                                          (imm32_v[8] ? v_red4_val_v[l * 2]     : (v_red4_val_v[l * 2]     ^ v_red_sbit_v)))
                                                       : ((imm32_v[8] ? v_red4_val_v[l * 2 + 1] : (v_red4_val_v[l * 2 + 1] ^ v_red_sbit_v)) <
                                                          (imm32_v[8] ? v_red4_val_v[l * 2]     : (v_red4_val_v[l * 2]     ^ v_red_sbit_v)))));
                                    v_red2_val_v[l] = v_red_sel_b_v ? v_red4_val_v[l * 2 + 1] : v_red4_val_v[l * 2];
                                end
                                v_red_sel_b_v = (!v_red2_en_v[0]) ||
                                                (v_red2_en_v[1] &&
                                                 ((v_subop_v == VRED_MAX_INT)
                                                  ? ((imm32_v[8] ? v_red2_val_v[1] : (v_red2_val_v[1] ^ v_red_sbit_v)) >
                                                     (imm32_v[8] ? v_red2_val_v[0] : (v_red2_val_v[0] ^ v_red_sbit_v)))
                                                  : ((imm32_v[8] ? v_red2_val_v[1] : (v_red2_val_v[1] ^ v_red_sbit_v)) <
                                                     (imm32_v[8] ? v_red2_val_v[0] : (v_red2_val_v[0] ^ v_red_sbit_v)))));
                                v_red_acc_v = (v_red2_en_v[0] | v_red2_en_v[1])
                                              ? (v_red_sel_b_v ? v_red2_val_v[1] : v_red2_val_v[0])
                                              : 64'd0;
                                if (!imm32_v[17]) begin
                                    v_red_sel_b_v = (v_red2_en_v[0] | v_red2_en_v[1]) &&
                                                    ((v_subop_v == VRED_MAX_INT)
                                                     ? ((imm32_v[8] ? v_red_acc_v : (v_red_acc_v ^ v_red_sbit_v)) >
                                                        (imm32_v[8] ? (v_red_seed_v & v_red_emask_v) : ((v_red_seed_v & v_red_emask_v) ^ v_red_sbit_v)))
                                                     : ((imm32_v[8] ? v_red_acc_v : (v_red_acc_v ^ v_red_sbit_v)) <
                                                        (imm32_v[8] ? (v_red_seed_v & v_red_emask_v) : ((v_red_seed_v & v_red_emask_v) ^ v_red_sbit_v))));
                                    v_red_acc_v = v_red_sel_b_v ? v_red_acc_v : (v_red_seed_v & v_red_emask_v);
                                end
                            end
                            v_red_acc_v = v_red_acc_v & v_red_emask_v;
                            if (dst_type_v == REG_TEMP_SSA) begin
                                exec_wr_reg_c  = 1'b1;
                                exec_wr_type_c = REG_TEMP_SSA;
                                exec_wr_idx_c  = dst_idx_v;
                                exec_wr_val_c  = v_red_acc_v;
                            end else if (imm32_v[18]) begin
                                exec_wr_reg_c  = 1'b1;
                                exec_wr_type_c = REG_GUEST_SLOT;
                                exec_wr_idx_c  = dst_vec_eff_v;
                                exec_wr_val_c  = v_red_acc_v;
                            end else begin
                                exec_wr_vec_reg_c  = 1'b1;
                                exec_wr_vec_slot_c = dst_vec_eff_v;
                                exec_wr_vec_val_c  = {64'd0, v_red_acc_v};
                            end
                        end else if ((v_subop_v <= VRED_MIN_FP) && ((v_eff_sew_v == 2'd2) || (v_eff_sew_v == 2'd3))) begin
                            fp_rm_raw_v = imm32_v[11:9];
                            fp_rm_eff_v = (fp_rm_raw_v == 3'd7) ? staged_fp_rm_q : fp_rm_raw_v;
                            for (int unsigned l = 0; l < 4; l = l + 1) begin
                                if ((5'(l) < v_eff_vl_v) && v_eff_mask_v[l]) begin
                                    v_act4_v[l] = 1'b1;
                                    if (!v_has_act_v) begin
                                        v_first_act_v = 3'(l);
                                        v_has_act_v   = 1'b1;
                                    end
                                end
                            end
                            exec_start_vfp_c               = 1'b1;
                            exec_vfp_is_reduce_c           = 1'b1;
                            exec_vfp_subop_c               = v_subop_v;
                            exec_vfp_fmt_c                 = (v_eff_sew_v == 2'd2);
                            exec_vfp_rm_c                  = fp_rm_eff_v;
                            exec_vfp_mask_c                = v_act4_v;
                            exec_vfp_max_lanes_c           = v_max_lanes_v[2:0];
                            exec_vfp_s1_val_c              = v_s1_val_v;
                            exec_vfp_s2_val_c              = v_s2_val_v;
                            exec_vfp_dst_is_scalar_guest_c = imm32_v[18];
                            exec_vfp_dst_type_c            = (dst_type_v == REG_PARSED_FIELD) ? REG_GUEST_SLOT : dst_type_v;
                            exec_vfp_dst_slot_c            = dst_vec_eff_v;
                            if (imm32_v[17]) begin
                                if (!v_has_act_v) begin
                                    exec_vfp_acc_init_c  = 128'd0;
                                    exec_vfp_init_lane_c = v_max_lanes_v[2:0];
                                end else begin
                                    if (v_eff_sew_v == 2'd2) begin
                                        exec_vfp_acc_init_c = {96'd0, v_s1_val_v[(v_first_act_v[1:0] * 32) +: 32]};
                                    end else begin
                                        exec_vfp_acc_init_c = {64'd0, (v_first_act_v[0] ? v_s1_val_v[127:64] : v_s1_val_v[63:0])};
                                    end
                                    exec_vfp_init_lane_c = next_act_lane(v_first_act_v + 3'd1, v_act4_v, v_max_lanes_v[2:0]);
                                end
                            end else begin
                                exec_vfp_acc_init_c  = {64'd0, v_red_seed_v};
                                exec_vfp_init_lane_c = next_act_lane(3'd0, v_act4_v, v_max_lanes_v[2:0]);
                            end
                        end else begin
                            exec_do_fault_c   = 1'b1;
                            exec_fault_code_c = FAULT_MICRO_UNDEF_TPL;
                        end
                    end

                    UOP_VLOAD: begin
                        exec_count_vec_uop_c  = 1'b1;
                        mem_base_v            = (s1_type_v == REG_PARSED_FIELD)
                                                ? slot_commit_val_c[parsed_fields_q[s1_idx_v[1:0]][GUEST_IDX_W-1:0]]
                                                : v1_v;
                        v1_offs_v             = ((s1_type_v == REG_IMM) && (s2_type_v == REG_IMM)) ? 64'd0 : v2_v;
                        exec_start_vload_c    = 1'b1;
                        exec_vload_addr_c     = mem_base_v + v1_offs_v;
                        exec_vload_dst_slot_c = (dst_type_v == REG_PARSED_FIELD)
                                                ? parsed_fields_q[dst_idx_v[1:0]][4:0]
                                                : dst_idx_v;
                    end

                    UOP_VSTORE: begin
                        exec_count_vec_uop_c = 1'b1;
                        mem_base_v    = (s1_type_v == REG_PARSED_FIELD)
                                        ? slot_commit_val_c[parsed_fields_q[s1_idx_v[1:0]][GUEST_IDX_W-1:0]]
                                        : v1_v;
                        mem_disp_v    = (dst_type_v == REG_PARSED_FIELD)
                                        ? (parsed_fields_q[dst_idx_v[1:0]] + {{32{imm32_v[31]}}, imm32_v})
                                        : {{32{imm32_v[31]}}, imm32_v};
                        st_ea_v       = (s1_type_v == REG_IMM) ? mem_base_v : (mem_base_v + mem_disp_v);
                        s2_vec_eff_v  = (s2_type_v == REG_PARSED_FIELD)
                                        ? parsed_fields_q[s2_idx_v[1:0]][4:0]
                                        : s2_idx_v;
                        v_s2_val_v    = vec_commit_val_c[s2_vec_eff_v[VEC_IDX_W-1:0]];
                        if (MUT_SPEC_MMIO) begin
                            exec_spec_mmio_c      = 1'b1;
                            exec_spec_mmio_addr_c = st_ea_v;
                            exec_spec_mmio_data_c = v_s2_val_v[63:0];
                            exec_spec_mmio_size_c = 2'd3;
                        end
                        if (buf_vstore_valid_q) begin
                            exec_do_fault_c   = 1'b1;
                            exec_fault_code_c = FAULT_MICRO_DELTA_OVF;
                        end else begin
                            exec_buf_vstore_c      = 1'b1;
                            exec_buf_vstore_addr_c = st_ea_v;
                            exec_buf_vstore_data_c = v_s2_val_v;
                        end
                    end

                    default: begin
                        exec_do_fault_c   = 1'b1;
                        exec_fault_code_c = FAULT_MICRO_UNDEF_TPL;
                    end
                endcase

                // Lookahead UOP_EXPANSION_DONE fold for single-cycle non-memory/non-FPU uOPs
                if (!exec_do_commit_c && !exec_do_fault_c && !exec_do_assist_c &&
                    !exec_start_load_c && !exec_start_store_commit_c &&
                    !exec_start_vstore_commit_c && !exec_start_fp_c &&
                    !exec_start_vfp_c && !exec_start_vload_c &&
                    !exec_buf_store_c && !exec_buf_vstore_c &&
                    !buf_store_valid_q && !buf_vstore_valid_q &&
                    (step_cnt_q < 8'(MAX_MICRO_STEPS - 2)) &&
                    micro_valid_q[exec_next_upc_c[MICRO_IDX_W-1:0]] &&
                    (micro_mem_q[exec_next_upc_c[MICRO_IDX_W-1:0]][4:0] == UOP_EXPANSION_DONE)) begin
                    exec_fast_fold_c = 1'b1;
                end
            end
        end
    end

    // Delta Log slot allocators (int / FP / Vec across ST_EXEC, ST_LOAD_RSP, ST_FP_WAIT, ST_VFP_STEP, ST_VLOAD1_RSP)
    always_comb begin : comb_delta_alloc
        logic       found_existing_v;
        logic       found_free_v;
        logic [1:0] exist_idx_v;
        logic [1:0] free_idx_v;
        logic       fp_exist_v;
        logic       fp_free_v;
        logic       fp_exist_idx_v;
        logic       fp_free_idx_v;
        logic       vec_exist_v;
        logic       vec_free_v;
        logic       vec_exist_idx_v;
        logic       vec_free_idx_v;
        logic       vfp_done_v;

        dlog_req_c        = 1'b0;
        dlog_slot_c       = 5'd0;
        dlog_target_idx_c = 2'd0;
        dlog_ovf_c        = 1'b0;

        fp_dlog_req_c        = 1'b0;
        fp_dlog_slot_c       = 5'd0;
        fp_dlog_target_idx_c = 1'b0;
        fp_dlog_ovf_c        = 1'b0;

        vec_dlog_req_c        = 1'b0;
        vec_dlog_slot_c       = 5'd0;
        vec_dlog_target_idx_c = 1'b0;
        vec_dlog_ovf_c        = 1'b0;

        vfp_done_v = (state_q == ST_VFP_STEP) && !redirect_i && (vfp_lane_q >= vfp_max_lanes_q);

        // Integer guest delta allocation request
        if ((state_q == ST_LOAD_RSP) && dmem_rsp_valid_i && !dmem_rsp_fault_i && !redirect_i &&
            !load_is_fp_q && (load_dst_type_q == REG_GUEST_SLOT)) begin
            dlog_req_c  = 1'b1;
            dlog_slot_c = load_dst_idx_q;
        end else if ((state_q == ST_FP_WAIT) && fp_issued_q && fpu_res_valid_w && !redirect_i &&
                     (fp_dst_type_q == REG_GUEST_SLOT)) begin
            dlog_req_c  = 1'b1;
            dlog_slot_c = fp_dst_slot_q;
        end else if (vfp_done_v && vfp_is_reduce_q && vfp_dst_is_scalar_guest_q &&
                     (vfp_dst_type_q == REG_GUEST_SLOT)) begin
            dlog_req_c  = 1'b1;
            dlog_slot_c = vfp_dst_slot_q;
        end else if ((state_q == ST_EXEC) && exec_wr_reg_c &&
                     (exec_wr_type_c == REG_GUEST_SLOT) && !exec_do_fault_c) begin
            dlog_req_c  = 1'b1;
            dlog_slot_c = exec_wr_idx_c;
        end

        found_existing_v = 1'b0;
        found_free_v     = 1'b0;
        exist_idx_v      = 2'd0;
        free_idx_v       = 2'd0;
        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
            if (delta_valid_q[k] && (delta_slot_q[k] == dlog_slot_c) && !found_existing_v) begin
                found_existing_v = 1'b1;
                exist_idx_v      = 2'(k);
            end
            if (!delta_valid_q[k] && !found_free_v) begin
                found_free_v = 1'b1;
                free_idx_v   = 2'(k);
            end
        end
        if (dlog_req_c) begin
            if (found_existing_v)  dlog_target_idx_c = exist_idx_v;
            else if (found_free_v) dlog_target_idx_c = free_idx_v;
            else                   dlog_ovf_c        = 1'b1;
        end

        // FP guest delta allocation request
        if ((state_q == ST_LOAD_RSP) && dmem_rsp_valid_i && !dmem_rsp_fault_i && !redirect_i &&
            load_is_fp_q && (load_dst_type_q == REG_FP_SLOT)) begin
            fp_dlog_req_c  = 1'b1;
            fp_dlog_slot_c = load_dst_idx_q;
        end else if ((state_q == ST_FP_WAIT) && fp_issued_q && fpu_res_valid_w && !redirect_i &&
                     (fp_dst_type_q == REG_FP_SLOT)) begin
            fp_dlog_req_c  = 1'b1;
            fp_dlog_slot_c = fp_dst_slot_q;
        end else if (vfp_done_v && vfp_is_reduce_q && (vfp_dst_type_q == REG_FP_SLOT)) begin
            fp_dlog_req_c  = 1'b1;
            fp_dlog_slot_c = vfp_dst_slot_q;
        end else if ((state_q == ST_EXEC) && exec_wr_fp_reg_c && !exec_do_fault_c) begin
            fp_dlog_req_c  = 1'b1;
            fp_dlog_slot_c = exec_wr_fp_slot_c;
        end

        fp_exist_v     = 1'b0;
        fp_free_v      = 1'b0;
        fp_exist_idx_v = 1'b0;
        fp_free_idx_v  = 1'b0;
        for (int unsigned k = 0; k < FP_DELTA_N; k = k + 1) begin
            if (fp_delta_valid_q[k] && (fp_delta_slot_q[k] == fp_dlog_slot_c) && !fp_exist_v) begin
                fp_exist_v     = 1'b1;
                fp_exist_idx_v = k[0];
            end
            if (!fp_delta_valid_q[k] && !fp_free_v) begin
                fp_free_v     = 1'b1;
                fp_free_idx_v = k[0];
            end
        end
        if (fp_dlog_req_c) begin
            if (fp_exist_v)      fp_dlog_target_idx_c = fp_exist_idx_v;
            else if (fp_free_v)  fp_dlog_target_idx_c = fp_free_idx_v;
            else                 fp_dlog_ovf_c        = 1'b1;
        end

        // Vec guest delta allocation request
        if ((state_q == ST_VLOAD1_RSP) && dmem_rsp_valid_i && !dmem_rsp_fault_i && !redirect_i) begin
            vec_dlog_req_c  = 1'b1;
            vec_dlog_slot_c = vload_dst_slot_q;
        end else if (vfp_done_v && (!vfp_is_reduce_q || (!vfp_dst_is_scalar_guest_q &&
                     (vfp_dst_type_q != REG_TEMP_SSA) && (vfp_dst_type_q != REG_FP_SLOT)))) begin
            vec_dlog_req_c  = 1'b1;
            vec_dlog_slot_c = vfp_dst_slot_q;
        end else if ((state_q == ST_EXEC) && exec_wr_vec_reg_c && !exec_do_fault_c) begin
            vec_dlog_req_c  = 1'b1;
            vec_dlog_slot_c = exec_wr_vec_slot_c;
        end

        vec_exist_v     = 1'b0;
        vec_free_v      = 1'b0;
        vec_exist_idx_v = 1'b0;
        vec_free_idx_v  = 1'b0;
        for (int unsigned k = 0; k < VEC_DELTA_N; k = k + 1) begin
            if (vec_delta_valid_q[k] && (vec_delta_slot_q[k] == vec_dlog_slot_c) && !vec_exist_v) begin
                vec_exist_v     = 1'b1;
                vec_exist_idx_v = k[0];
            end
            if (!vec_delta_valid_q[k] && !vec_free_v) begin
                vec_free_v     = 1'b1;
                vec_free_idx_v = k[0];
            end
        end
        if (vec_dlog_req_c) begin
            if (vec_exist_v)     vec_dlog_target_idx_c = vec_exist_idx_v;
            else if (vec_free_v) vec_dlog_target_idx_c = vec_free_idx_v;
            else                 vec_dlog_ovf_c        = 1'b1;
        end
    end

    // Microprogram storage (zero-scrubbed on reset or idle cfg_clear_all_i)
    always_ff @(posedge clk_i) begin : ff_micro_mem
        if (!rst_n_i || (cfg_clear_all_i && (state_q == ST_IDLE))) begin
            for (int unsigned i = 0; i < MICRO_DEPTH; i = i + 1) begin
                micro_mem_q[i] <= 64'd0;
            end
        end else if (cfg_prog_we_i && !cfg_clear_all_i) begin
            micro_mem_q[cfg_prog_idx_i[MICRO_IDX_W-1:0]] <= cfg_prog_wdata_i;
        end
    end

    // Main resettable state & AtomicMacro Delta Log
    always_ff @(posedge clk_i) begin : ff_microvm
        logic        do_commit_v;
        logic        do_fold_wr_v;
        logic        do_rollback_v;
        logic        do_launch_v;
        logic [5:0]  eff_post_aux6_v;
        logic [4:0]  eff_post_fp_aux5_v;
        logic [2:0]  eff_post_fp_rm_v;
        logic [4:0]  eff_post_vl_v;
        logic [1:0]  eff_post_vsew_v;
        logic [15:0] eff_post_vmask_v;
        logic [63:0] eff_post_next_pc_v;
        logic [63:0] fp_final_v;
        logic [63:0] ld_val_v;
        logic [63:0] vfp_red_scalar_v;

        if (!rst_n_i) begin
            micro_valid_q <= {MICRO_DEPTH{1'b0}};
            tpl_valid_q   <= {TEMPLATE_N{1'b0}};
            for (int unsigned t = 0; t < TEMPLATE_N; t = t + 1) begin
                tpl_start_pc_q[t]     <= 8'd0;
                tpl_mpp_valid_q[t]    <= 1'b0;
                tpl_mpp_store_q[t]    <= 1'b0;
                tpl_mpp_size_q[t]     <= 2'd0;
                tpl_mpp_base_fld_q[t] <= 1'b0;
                tpl_mpp_base_sel_q[t] <= 5'd0;
                tpl_mpp_disp_fld_q[t] <= 1'b0;
                tpl_mpp_disp_sel_q[t] <= 2'd0;
                tpl_mpp_disp_imm_q[t] <= 32'd0;
            end
            for (int unsigned r = 0; r < GUEST_N; r = r + 1) begin
                guest_regs_q[r] <= 64'd0;
            end
            for (int unsigned r = 0; r < FP_N; r = r + 1) begin
                guest_fp_q[r] <= 64'd0;
            end
            for (int unsigned r = 0; r < VEC_N; r = r + 1) begin
                guest_vec_q[r] <= 128'd0;
            end
            for (int unsigned t = 0; t < TEMP_N; t = t + 1) begin
                temps_q[t] <= 64'd0;
            end
            for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                delta_valid_q[k] <= 1'b0;
                delta_slot_q[k]  <= 5'd0;
                delta_val_q[k]   <= 64'd0;
            end
            for (int unsigned k = 0; k < FP_DELTA_N; k = k + 1) begin
                fp_delta_valid_q[k] <= 1'b0;
                fp_delta_slot_q[k]  <= 5'd0;
                fp_delta_val_q[k]   <= 64'd0;
            end
            for (int unsigned k = 0; k < VEC_DELTA_N; k = k + 1) begin
                vec_delta_valid_q[k] <= 1'b0;
                vec_delta_slot_q[k]  <= 5'd0;
                vec_delta_val_q[k]   <= 128'd0;
            end
            aux6_q                 <= 6'd0;
            pre_aux6_q             <= 6'd0;
            fp_aux5_q              <= 5'd0;
            staged_fp_aux5_q       <= 5'd0;
            fp_rm_q                <= 3'd0;
            staged_fp_rm_q         <= 3'd0;
            vl_q                   <= 5'd0;
            staged_vl_q            <= 5'd0;
            vsew_q                 <= 2'd0;
            staged_vsew_q          <= 2'd0;
            vmask_q                <= 16'hFFFF;
            staged_vmask_q         <= 16'hFFFF;
            buf_store_valid_q      <= 1'b0;
            buf_store_addr_q       <= 64'd0;
            buf_store_data_q       <= 64'd0;
            buf_store_size_q       <= 2'd0;
            buf_vstore_valid_q     <= 1'b0;
            buf_vstore_addr_q      <= 64'd0;
            buf_vstore_data_q      <= 128'd0;
            state_q                <= ST_IDLE;
            upc_q                  <= 8'd0;
            step_cnt_q             <= 8'd0;
            macro_pc_q             <= 64'd0;
            macro_next_pc_q        <= 64'd0;
            macro_fallthrough_pc_q <= 64'd0;
            macro_len_q            <= 5'd0;
            for (int unsigned f = 0; f < 4; f = f + 1) begin
                parsed_fields_q[f] <= 64'd0;
            end
            load_addr_q         <= 64'd0;
            load_size_q         <= 2'd0;
            load_dst_type_q     <= 3'd0;
            load_dst_idx_q      <= 5'd0;
            load_next_upc_q     <= 8'd0;
            load_is_fp_q        <= 1'b0;
            vload_addr_q        <= 64'd0;
            vload_lo64_q        <= 64'd0;
            vload_dst_slot_q    <= 5'd0;
            vload_next_upc_q    <= 8'd0;
            fp_issued_q         <= 1'b0;
            fp_op_q             <= mosaic_pkg::FP_ADD;
            fp_fmt_q            <= 1'b0;
            fp_rm_req_q         <= 3'd0;
            fp_iw_q             <= 1'b0;
            fp_is_q             <= 1'b0;
            fp_box_res_q        <= 1'b0;
            fp_zext32_res_q     <= 1'b0;
            fp_suppress_aux5_q  <= 1'b0;
            fp_a_q              <= 64'd0;
            fp_b_q              <= 64'd0;
            fp_c_q              <= 64'd0;
            fp_dst_type_q       <= 3'd0;
            fp_dst_slot_q       <= 5'd0;
            fp_next_upc_q       <= 8'd0;
            vfp_is_reduce_q     <= 1'b0;
            vfp_subop_q         <= 8'd0;
            vfp_fmt_q           <= 1'b0;
            vfp_rm_req_q        <= 3'd0;
            vfp_mask_q          <= 4'd0;
            pending_undef_tpl_q <= 1'b0;
            vfp_max_lanes_q     <= 3'd0;
            vfp_lane_q          <= 3'd0;
            vfp_issued_q        <= 1'b0;
            vfp_s1_val_q        <= 128'd0;
            vfp_s2_val_q        <= 128'd0;
            vfp_s3_val_q        <= 128'd0;
            vfp_acc_q           <= 128'd0;
            vfp_dst_is_scalar_guest_q <= 1'b0;
            vfp_dst_type_q      <= 3'd0;
            vfp_dst_slot_q      <= 5'd0;
            vfp_next_upc_q      <= 8'd0;
            commit_valid_q      <= 1'b0;
            commit_pc_q         <= 64'd0;
            commit_next_pc_q    <= 64'd0;
            commit_len_q        <= 5'd0;
            commit_slots_mask_q <= 32'd0;
            fault_valid_q       <= 1'b0;
            fault_code_q        <= FAULT_NONE;
            assist_valid_q      <= 1'b0;
            assist_code_q       <= 8'd0;
            uop_ctr_q           <= 32'd0;
            commit_ctr_q        <= 32'd0;
            rollback_ctr_q      <= 32'd0;
            fast_fold_ctr_q     <= 32'd0;
            fp_uop_ctr_q        <= 32'd0;
            vec_uop_ctr_q       <= 32'd0;
        end else begin
            do_commit_v   = 1'b0;
            do_fold_wr_v  = 1'b0;
            do_rollback_v = 1'b0;
            do_launch_v   = 1'b0;
            fp_final_v    = 64'd0;
            ld_val_v      = 64'd0;
            vfp_red_scalar_v = 64'd0;
            eff_post_aux6_v    = aux6_q;
            eff_post_fp_aux5_v = staged_fp_aux5_q;
            eff_post_fp_rm_v   = staged_fp_rm_q;
            eff_post_vl_v      = staged_vl_q;
            eff_post_vsew_v    = staged_vsew_q;
            eff_post_vmask_v   = staged_vmask_q;
            eff_post_next_pc_v = macro_next_pc_q;

            commit_valid_q <= 1'b0;
            fault_valid_q  <= 1'b0;
            assist_valid_q <= 1'b0;

            // Config programming
            if (cfg_clear_all_i) begin
                micro_valid_q <= {MICRO_DEPTH{1'b0}};
                tpl_valid_q   <= {TEMPLATE_N{1'b0}};
                if (state_q == ST_IDLE) begin
                    for (int unsigned t = 0; t < TEMPLATE_N; t = t + 1) begin
                        tpl_start_pc_q[t]     <= 8'd0;
                        tpl_mpp_valid_q[t]    <= 1'b0;
                        tpl_mpp_store_q[t]    <= 1'b0;
                        tpl_mpp_size_q[t]     <= 2'd0;
                        tpl_mpp_base_fld_q[t] <= 1'b0;
                        tpl_mpp_base_sel_q[t] <= 5'd0;
                        tpl_mpp_disp_fld_q[t] <= 1'b0;
                        tpl_mpp_disp_sel_q[t] <= 2'd0;
                        tpl_mpp_disp_imm_q[t] <= 32'd0;
                    end
                    for (int unsigned t = 0; t < TEMP_N; t = t + 1) begin
                        temps_q[t] <= 64'd0;
                    end
                end
            end else begin
                if (cfg_prog_we_i) begin
                    micro_valid_q[cfg_prog_idx_i[MICRO_IDX_W-1:0]] <= 1'b1;
                end
                if (cfg_tpl_we_i) begin
                    tpl_valid_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]]        <= cfg_tpl_wdata_i[0];
                    tpl_start_pc_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]]     <= cfg_tpl_wdata_i[8:1];
                    tpl_mpp_valid_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]]    <= cfg_tpl_wdata_i[9];
                    tpl_mpp_store_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]]    <= cfg_tpl_wdata_i[10];
                    tpl_mpp_size_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]]     <= cfg_tpl_wdata_i[12:11];
                    tpl_mpp_base_fld_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]] <= cfg_tpl_wdata_i[13];
                    tpl_mpp_base_sel_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]] <= cfg_tpl_wdata_i[18:14];
                    tpl_mpp_disp_fld_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]] <= cfg_tpl_wdata_i[19];
                    tpl_mpp_disp_sel_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]] <= cfg_tpl_wdata_i[21:20];
                    tpl_mpp_disp_imm_q[cfg_tpl_idx_i[TPL_IDX_W-1:0]] <= cfg_tpl_wdata_i[63:32];
                end
            end

            // Idle debug GuestStateBank / GuestFPBank / GuestVecBank preload
            if (!cfg_clear_all_i && (state_q == ST_IDLE)) begin
                if (dbg_guest_wr_en_i) begin
                    guest_regs_q[dbg_guest_wr_idx_i[GUEST_IDX_W-1:0]] <= dbg_guest_wr_val_i;
                end
                if (dbg_fp_wr_en_i) begin
                    guest_fp_q[dbg_fp_wr_idx_i[FP_IDX_W-1:0]] <= dbg_fp_wr_val_i;
                end
                if (dbg_vec_wr_en_i) begin
                    guest_vec_q[dbg_vec_wr_idx_i[VEC_IDX_W-1:0]] <= dbg_vec_wr_val_i;
                end
            end

            case (state_q)
                ST_IDLE: begin
                    if (start_valid_i && !redirect_i) begin
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        for (int unsigned k = 0; k < FP_DELTA_N; k = k + 1) begin
                            fp_delta_valid_q[k] <= 1'b0;
                        end
                        for (int unsigned k = 0; k < VEC_DELTA_N; k = k + 1) begin
                            vec_delta_valid_q[k] <= 1'b0;
                        end
                        buf_store_valid_q  <= 1'b0;
                        buf_vstore_valid_q <= 1'b0;

                        if (!tpl_valid_q[start_template_id_i[TPL_IDX_W-1:0]]) begin
                            fault_valid_q  <= 1'b1;
                            fault_code_q   <= FAULT_MICRO_UNDEF_TPL;
                            rollback_ctr_q <= rollback_ctr_q + 32'd1;
                        end else begin
                            pre_aux6_q       <= aux6_q;
                            staged_fp_aux5_q <= fp_aux5_q;
                            staged_fp_rm_q   <= fp_rm_q;
                            staged_vl_q      <= vl_q;
                            staged_vsew_q    <= vsew_q;
                            staged_vmask_q   <= vmask_q;
                            do_launch_v      = 1'b1;
                        end
                    end
                end

                ST_EXEC: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (exec_do_fault_c || dlog_ovf_c || fp_dlog_ovf_c || vec_dlog_ovf_c) begin
                        do_rollback_v = 1'b1;
                        fault_valid_q <= 1'b1;
                        fault_code_q  <= (dlog_ovf_c || fp_dlog_ovf_c || vec_dlog_ovf_c)
                                         ? FAULT_MICRO_DELTA_OVF
                                         : exec_fault_code_c;
                    end else if (exec_do_assist_c) begin
                        do_rollback_v  = 1'b1;
                        assist_valid_q <= 1'b1;
                        assist_code_q  <= exec_assist_code_c;
                    end else if (exec_do_commit_c) begin
                        do_commit_v = 1'b1;
                        uop_ctr_q   <= uop_ctr_q + 32'd1;
                    end else if (exec_fast_fold_c) begin
                        do_commit_v     = 1'b1;
                        do_fold_wr_v    = 1'b1;
                        uop_ctr_q       <= uop_ctr_q + 32'd2;
                        fast_fold_ctr_q <= fast_fold_ctr_q + 32'd1;
                        if (exec_count_fp_uop_c)  fp_uop_ctr_q  <= fp_uop_ctr_q + 32'd1;
                        if (exec_count_vec_uop_c) vec_uop_ctr_q <= vec_uop_ctr_q + 32'd1;
                    end else if (exec_start_store_commit_c) begin
                        state_q   <= ST_STORE_REQ;
                        uop_ctr_q <= uop_ctr_q + 32'd1;
                    end else if (exec_start_vstore_commit_c) begin
                        state_q   <= ST_VSTORE0_REQ;
                        uop_ctr_q <= uop_ctr_q + 32'd1;
                    end else if (exec_start_load_c) begin
                        state_q         <= ST_LOAD_REQ;
                        load_addr_q     <= exec_load_addr_c;
                        load_size_q     <= exec_load_size_c;
                        load_dst_type_q <= exec_load_dst_type_c;
                        load_dst_idx_q  <= exec_load_dst_idx_c;
                        load_next_upc_q <= upc_q + 8'd1;
                        load_is_fp_q    <= exec_load_is_fp_c;
                        uop_ctr_q       <= uop_ctr_q + 32'd1;
                        if (exec_count_fp_uop_c) fp_uop_ctr_q <= fp_uop_ctr_q + 32'd1;
                    end else if (exec_start_fp_c) begin
                        state_q            <= ST_FP_WAIT;
                        fp_issued_q        <= 1'b0;
                        fp_op_q            <= exec_fp_op_c;
                        fp_fmt_q           <= exec_fp_fmt_c;
                        fp_rm_req_q        <= exec_fp_rm_c;
                        fp_iw_q            <= exec_fp_iw_c;
                        fp_is_q            <= exec_fp_is_c;
                        fp_box_res_q       <= exec_fp_box_res_c;
                        fp_zext32_res_q    <= exec_fp_zext32_res_c;
                        fp_suppress_aux5_q <= exec_fp_suppress_aux5_c;
                        fp_a_q             <= exec_fp_a_c;
                        fp_b_q             <= exec_fp_b_c;
                        fp_c_q             <= exec_fp_c_c;
                        fp_dst_type_q      <= exec_fp_dst_type_c;
                        fp_dst_slot_q      <= exec_fp_dst_slot_c;
                        fp_next_upc_q      <= upc_q + 8'd1;
                        uop_ctr_q          <= uop_ctr_q + 32'd1;
                        fp_uop_ctr_q       <= fp_uop_ctr_q + 32'd1;
                    end else if (exec_start_vfp_c) begin
                        state_q                   <= ST_VFP_STEP;
                        vfp_is_reduce_q           <= exec_vfp_is_reduce_c;
                        vfp_subop_q               <= exec_vfp_subop_c;
                        vfp_fmt_q                 <= exec_vfp_fmt_c;
                        vfp_rm_req_q              <= exec_vfp_rm_c;
                        vfp_mask_q                <= exec_vfp_mask_c;
                        vfp_max_lanes_q           <= exec_vfp_max_lanes_c;
                        vfp_lane_q                <= exec_vfp_init_lane_c;
                        vfp_issued_q              <= 1'b0;
                        vfp_s1_val_q              <= exec_vfp_s1_val_c;
                        vfp_s2_val_q              <= exec_vfp_s2_val_c;
                        vfp_s3_val_q              <= exec_vfp_s3_val_c;
                        vfp_acc_q                 <= exec_vfp_acc_init_c;
                        vfp_dst_is_scalar_guest_q <= exec_vfp_dst_is_scalar_guest_c;
                        vfp_dst_type_q            <= exec_vfp_dst_type_c;
                        vfp_dst_slot_q            <= exec_vfp_dst_slot_c;
                        vfp_next_upc_q            <= upc_q + 8'd1;
                        uop_ctr_q                 <= uop_ctr_q + 32'd1;
                        vec_uop_ctr_q             <= vec_uop_ctr_q + 32'd1;
                    end else if (exec_start_vload_c) begin
                        state_q          <= ST_VLOAD0_REQ;
                        vload_addr_q     <= exec_vload_addr_c;
                        vload_dst_slot_q <= exec_vload_dst_slot_c;
                        vload_next_upc_q <= upc_q + 8'd1;
                        uop_ctr_q        <= uop_ctr_q + 32'd1;
                        vec_uop_ctr_q    <= vec_uop_ctr_q + 32'd1;
                    end else begin
                        upc_q      <= exec_next_upc_c;
                        step_cnt_q <= step_cnt_q + 8'd1;
                        uop_ctr_q  <= uop_ctr_q + 32'd1;
                        if (exec_count_fp_uop_c)  fp_uop_ctr_q  <= fp_uop_ctr_q + 32'd1;
                        if (exec_count_vec_uop_c) vec_uop_ctr_q <= vec_uop_ctr_q + 32'd1;

                        if (exec_wr_aux_c) begin
                            aux6_q <= exec_new_aux_c;
                        end
                        if (exec_wr_next_pc_c) begin
                            macro_next_pc_q <= exec_new_next_pc_c;
                        end
                        if (exec_wr_vcfg_c) begin
                            staged_vl_q    <= exec_new_vl_c;
                            staged_vsew_q  <= exec_new_vsew_c;
                            staged_vmask_q <= exec_new_vmask_c;
                            if (MUT_VEC_NO_ROLLBACK) begin
                                vl_q    <= exec_new_vl_c;
                                vsew_q  <= exec_new_vsew_c;
                                vmask_q <= exec_new_vmask_c;
                            end
                        end
                        if (exec_buf_store_c) begin
                            buf_store_valid_q <= 1'b1;
                            buf_store_addr_q  <= exec_buf_store_addr_c;
                            buf_store_data_q  <= exec_buf_store_data_c;
                            buf_store_size_q  <= exec_buf_store_size_c;
                        end
                        if (exec_buf_vstore_c) begin
                            buf_vstore_valid_q <= 1'b1;
                            buf_vstore_addr_q  <= exec_buf_vstore_addr_c;
                            buf_vstore_data_q  <= exec_buf_vstore_data_c;
                        end
                        if (exec_wr_reg_c) begin
                            if (exec_wr_type_c == REG_TEMP_SSA) begin
                                temps_q[exec_wr_idx_c[TEMP_IDX_W-1:0]] <= exec_wr_val_c;
                            end else if (exec_wr_type_c == REG_AUX6) begin
                                aux6_q <= exec_wr_val_c[5:0];
                            end else if (exec_wr_type_c == REG_NEXT_PC) begin
                                macro_next_pc_q <= exec_wr_val_c;
                            end else if (exec_wr_type_c == REG_FP_AUX5) begin
                                if (exec_wr_idx_c[0]) begin
                                    staged_fp_aux5_q <= exec_wr_val_c[4:0];
                                    if (MUT_FP_PARTIAL_COMMIT) begin
                                        fp_aux5_q <= exec_wr_val_c[4:0];
                                    end
                                end else begin
                                    staged_fp_rm_q <= exec_wr_val_c[2:0];
                                    if (MUT_FP_PARTIAL_COMMIT) begin
                                        fp_rm_q <= exec_wr_val_c[2:0];
                                    end
                                end
                            end else if (exec_wr_type_c == REG_GUEST_SLOT) begin
                                delta_valid_q[dlog_target_idx_c] <= 1'b1;
                                delta_slot_q[dlog_target_idx_c]  <= exec_wr_idx_c;
                                delta_val_q[dlog_target_idx_c]   <= exec_wr_val_c;
                                if (MUT_PARTIAL_COMMIT && (dlog_target_idx_c == 2'd0)) begin
                                    guest_regs_q[exec_wr_idx_c[GUEST_IDX_W-1:0]] <= exec_wr_val_c;
                                end
                            end
                        end
                        if (exec_wr_fp_reg_c) begin
                            fp_delta_valid_q[fp_dlog_target_idx_c] <= 1'b1;
                            fp_delta_slot_q[fp_dlog_target_idx_c]  <= exec_wr_fp_slot_c;
                            fp_delta_val_q[fp_dlog_target_idx_c]   <= exec_wr_fp_val_c;
                            if (MUT_FP_PARTIAL_COMMIT) begin
                                guest_fp_q[exec_wr_fp_slot_c[FP_IDX_W-1:0]] <= exec_wr_fp_val_c;
                            end
                        end
                        if (exec_wr_vec_reg_c) begin
                            vec_delta_valid_q[vec_dlog_target_idx_c] <= 1'b1;
                            vec_delta_slot_q[vec_dlog_target_idx_c]  <= exec_wr_vec_slot_c;
                            vec_delta_val_q[vec_dlog_target_idx_c]   <= exec_wr_vec_val_c;
                            if (MUT_VEC_NO_ROLLBACK) begin
                                guest_vec_q[exec_wr_vec_slot_c[VEC_IDX_W-1:0]] <= exec_wr_vec_val_c;
                            end
                        end
                    end
                end

                ST_LOAD_REQ: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_LOAD_RSP;
                    end
                end

                ST_LOAD_RSP: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i || dlog_ovf_c || fp_dlog_ovf_c) begin
                            do_rollback_v = 1'b1;
                            fault_valid_q <= 1'b1;
                            fault_code_q  <= dmem_rsp_fault_i ? FAULT_MEM_LOAD : FAULT_MICRO_DELTA_OVF;
                        end else begin
                            if (load_is_fp_q) begin
                                ld_val_v = (load_size_q == 2'd2)
                                           ? {32'hFFFF_FFFF, dmem_rsp_rdata_i[31:0]}
                                           : dmem_rsp_rdata_i;
                                if (load_dst_type_q == REG_TEMP_SSA) begin
                                    temps_q[load_dst_idx_q[TEMP_IDX_W-1:0]] <= ld_val_v;
                                end else if (load_dst_type_q == REG_FP_SLOT) begin
                                    fp_delta_valid_q[fp_dlog_target_idx_c] <= 1'b1;
                                    fp_delta_slot_q[fp_dlog_target_idx_c]  <= load_dst_idx_q;
                                    fp_delta_val_q[fp_dlog_target_idx_c]   <= ld_val_v;
                                    if (MUT_FP_PARTIAL_COMMIT) begin
                                        guest_fp_q[load_dst_idx_q[FP_IDX_W-1:0]] <= ld_val_v;
                                    end
                                end
                            end else begin
                                ld_val_v = dmem_rsp_rdata_i & size_mask64(load_size_q);
                                if (load_dst_type_q == REG_TEMP_SSA) begin
                                    temps_q[load_dst_idx_q[TEMP_IDX_W-1:0]] <= ld_val_v;
                                end else if (load_dst_type_q == REG_GUEST_SLOT) begin
                                    delta_valid_q[dlog_target_idx_c] <= 1'b1;
                                    delta_slot_q[dlog_target_idx_c]  <= load_dst_idx_q;
                                    delta_val_q[dlog_target_idx_c]   <= ld_val_v;
                                    if (MUT_PARTIAL_COMMIT && (dlog_target_idx_c == 2'd0)) begin
                                        guest_regs_q[load_dst_idx_q[GUEST_IDX_W-1:0]] <= ld_val_v;
                                    end
                                end
                            end
                            state_q    <= ST_EXEC;
                            upc_q      <= load_next_upc_q;
                            step_cnt_q <= step_cnt_q + 8'd1;
                        end
                    end
                end

                ST_STORE_REQ: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_STORE_RSP;
                    end
                end

                ST_STORE_RSP: begin
                    if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i || redirect_i) begin
                            do_rollback_v = 1'b1;
                            if (dmem_rsp_fault_i) begin
                                fault_valid_q <= 1'b1;
                                fault_code_q  <= FAULT_MEM_STORE;
                            end
                        end else if (buf_vstore_valid_q) begin
                            buf_store_valid_q <= 1'b0;
                            state_q           <= ST_VSTORE0_REQ;
                        end else begin
                            do_commit_v = 1'b1;
                        end
                    end
                end

                ST_FP_WAIT: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (!fp_issued_q) begin
                        if (fpu_req_ready_w) begin
                            fp_issued_q <= 1'b1;
                        end
                    end else if (fpu_res_valid_w) begin
                        if (dlog_ovf_c || fp_dlog_ovf_c) begin
                            do_rollback_v = 1'b1;
                            fault_valid_q <= 1'b1;
                            fault_code_q  <= FAULT_MICRO_DELTA_OVF;
                        end else begin
                            fp_final_v = fp_box_res_q
                                         ? {32'hFFFF_FFFF, fpu_res_data_w[31:0]}
                                         : (fp_zext32_res_q ? {32'd0, fpu_res_data_w[31:0]} : fpu_res_data_w);
                            if (!fp_suppress_aux5_q) begin
                                staged_fp_aux5_q <= staged_fp_aux5_q | fpu_res_flags_w;
                                if (MUT_FP_PARTIAL_COMMIT) begin
                                    fp_aux5_q <= fp_aux5_q | fpu_res_flags_w;
                                end
                            end
                            if (fp_dst_type_q == REG_TEMP_SSA) begin
                                temps_q[fp_dst_slot_q[TEMP_IDX_W-1:0]] <= fp_final_v;
                            end else if (fp_dst_type_q == REG_AUX6) begin
                                aux6_q <= fp_final_v[5:0];
                            end else if (fp_dst_type_q == REG_GUEST_SLOT) begin
                                delta_valid_q[dlog_target_idx_c] <= 1'b1;
                                delta_slot_q[dlog_target_idx_c]  <= fp_dst_slot_q;
                                delta_val_q[dlog_target_idx_c]   <= fp_final_v;
                                if (MUT_PARTIAL_COMMIT && (dlog_target_idx_c == 2'd0)) begin
                                    guest_regs_q[fp_dst_slot_q[GUEST_IDX_W-1:0]] <= fp_final_v;
                                end
                            end else if (fp_dst_type_q == REG_FP_SLOT) begin
                                fp_delta_valid_q[fp_dlog_target_idx_c] <= 1'b1;
                                fp_delta_slot_q[fp_dlog_target_idx_c]  <= fp_dst_slot_q;
                                fp_delta_val_q[fp_dlog_target_idx_c]   <= fp_final_v;
                                if (MUT_FP_PARTIAL_COMMIT) begin
                                    guest_fp_q[fp_dst_slot_q[FP_IDX_W-1:0]] <= fp_final_v;
                                end
                            end
                            state_q    <= ST_EXEC;
                            upc_q      <= fp_next_upc_q;
                            step_cnt_q <= step_cnt_q + 8'd1;
                        end
                    end
                end

                ST_VFP_STEP: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (vfp_lane_q >= vfp_max_lanes_q) begin
                        if (dlog_ovf_c || fp_dlog_ovf_c || vec_dlog_ovf_c) begin
                            do_rollback_v = 1'b1;
                            fault_valid_q <= 1'b1;
                            fault_code_q  <= FAULT_MICRO_DELTA_OVF;
                        end else begin
                            if (vfp_is_reduce_q) begin
                                vfp_red_scalar_v = vfp_fmt_q ? {32'd0, vfp_acc_q[31:0]} : vfp_acc_q[63:0];
                                if (vfp_dst_type_q == REG_TEMP_SSA) begin
                                    temps_q[vfp_dst_slot_q[TEMP_IDX_W-1:0]] <= vfp_red_scalar_v;
                                end else if (vfp_dst_type_q == REG_FP_SLOT) begin
                                    fp_final_v = vfp_fmt_q ? {32'hFFFF_FFFF, vfp_acc_q[31:0]} : vfp_acc_q[63:0];
                                    fp_delta_valid_q[fp_dlog_target_idx_c] <= 1'b1;
                                    fp_delta_slot_q[fp_dlog_target_idx_c]  <= vfp_dst_slot_q;
                                    fp_delta_val_q[fp_dlog_target_idx_c]   <= fp_final_v;
                                    if (MUT_FP_PARTIAL_COMMIT) begin
                                        guest_fp_q[vfp_dst_slot_q[FP_IDX_W-1:0]] <= fp_final_v;
                                    end
                                end else if (vfp_dst_is_scalar_guest_q && (vfp_dst_type_q == REG_GUEST_SLOT)) begin
                                    delta_valid_q[dlog_target_idx_c] <= 1'b1;
                                    delta_slot_q[dlog_target_idx_c]  <= vfp_dst_slot_q;
                                    delta_val_q[dlog_target_idx_c]   <= vfp_red_scalar_v;
                                    if (MUT_PARTIAL_COMMIT && (dlog_target_idx_c == 2'd0)) begin
                                        guest_regs_q[vfp_dst_slot_q[GUEST_IDX_W-1:0]] <= vfp_red_scalar_v;
                                    end
                                end else begin
                                    vec_delta_valid_q[vec_dlog_target_idx_c] <= 1'b1;
                                    vec_delta_slot_q[vec_dlog_target_idx_c]  <= vfp_dst_slot_q;
                                    vec_delta_val_q[vec_dlog_target_idx_c]   <= {64'd0, vfp_red_scalar_v};
                                    if (MUT_VEC_NO_ROLLBACK) begin
                                        guest_vec_q[vfp_dst_slot_q[VEC_IDX_W-1:0]] <= {64'd0, vfp_red_scalar_v};
                                    end
                                end
                            end else begin
                                vec_delta_valid_q[vec_dlog_target_idx_c] <= 1'b1;
                                vec_delta_slot_q[vec_dlog_target_idx_c]  <= vfp_dst_slot_q;
                                vec_delta_val_q[vec_dlog_target_idx_c]   <= vfp_acc_q;
                                if (MUT_VEC_NO_ROLLBACK) begin
                                    guest_vec_q[vfp_dst_slot_q[VEC_IDX_W-1:0]] <= vfp_acc_q;
                                end
                            end
                            state_q    <= ST_EXEC;
                            upc_q      <= vfp_next_upc_q;
                            step_cnt_q <= step_cnt_q + 8'd1;
                        end
                    end else if (!vfp_issued_q) begin
                        if (fpu_req_ready_w) begin
                            vfp_issued_q <= 1'b1;
                        end
                    end else if (fpu_res_valid_w) begin
                        staged_fp_aux5_q <= staged_fp_aux5_q | fpu_res_flags_w;
                        if (MUT_FP_PARTIAL_COMMIT) begin
                            fp_aux5_q <= fp_aux5_q | fpu_res_flags_w;
                        end
                        if (vfp_is_reduce_q) begin
                            vfp_acc_q <= vfp_fmt_q ? {96'd0, fpu_res_data_w[31:0]} : {64'd0, fpu_res_data_w};
                        end else if (vfp_fmt_q) begin
                            vfp_acc_q[(vfp_lane_q[1:0] * 32) +: 32] <= fpu_res_data_w[31:0];
                        end else if (vfp_lane_q[0]) begin
                            vfp_acc_q[127:64] <= fpu_res_data_w;
                        end else begin
                            vfp_acc_q[63:0] <= fpu_res_data_w;
                        end
                        vfp_lane_q   <= next_act_lane(vfp_lane_q + 3'd1, vfp_mask_q, vfp_max_lanes_q);
                        vfp_issued_q <= 1'b0;
                    end
                end

                ST_VLOAD0_REQ: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_VLOAD0_RSP;
                    end
                end

                ST_VLOAD0_RSP: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i) begin
                            do_rollback_v = 1'b1;
                            fault_valid_q <= 1'b1;
                            fault_code_q  <= FAULT_MEM_LOAD;
                        end else begin
                            vload_lo64_q <= dmem_rsp_rdata_i;
                            state_q      <= ST_VLOAD1_REQ;
                        end
                    end
                end

                ST_VLOAD1_REQ: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_VLOAD1_RSP;
                    end
                end

                ST_VLOAD1_RSP: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i || vec_dlog_ovf_c) begin
                            do_rollback_v = 1'b1;
                            fault_valid_q <= 1'b1;
                            fault_code_q  <= dmem_rsp_fault_i ? FAULT_MEM_LOAD : FAULT_MICRO_DELTA_OVF;
                        end else begin
                            vec_delta_valid_q[vec_dlog_target_idx_c] <= 1'b1;
                            vec_delta_slot_q[vec_dlog_target_idx_c]  <= vload_dst_slot_q;
                            vec_delta_val_q[vec_dlog_target_idx_c]   <= {dmem_rsp_rdata_i, vload_lo64_q};
                            if (MUT_VEC_NO_ROLLBACK) begin
                                guest_vec_q[vload_dst_slot_q[VEC_IDX_W-1:0]] <= {dmem_rsp_rdata_i, vload_lo64_q};
                            end
                            state_q    <= ST_EXEC;
                            upc_q      <= vload_next_upc_q;
                            step_cnt_q <= step_cnt_q + 8'd1;
                        end
                    end
                end

                ST_VSTORE0_REQ: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_VSTORE0_RSP;
                    end
                end

                ST_VSTORE0_RSP: begin
                    if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i || redirect_i) begin
                            do_rollback_v = 1'b1;
                            if (dmem_rsp_fault_i) begin
                                fault_valid_q <= 1'b1;
                                fault_code_q  <= FAULT_MEM_STORE;
                            end
                        end else begin
                            state_q <= ST_VSTORE1_REQ;
                        end
                    end
                end

                ST_VSTORE1_REQ: begin
                    if (redirect_i) begin
                        do_rollback_v = 1'b1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_VSTORE1_RSP;
                    end
                end

                ST_VSTORE1_RSP: begin
                    if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i || redirect_i) begin
                            do_rollback_v = 1'b1;
                            if (dmem_rsp_fault_i) begin
                                fault_valid_q <= 1'b1;
                                fault_code_q  <= FAULT_MEM_STORE;
                            end
                        end else begin
                            do_commit_v = 1'b1;
                        end
                    end
                end

                default: begin
                    state_q <= ST_IDLE;
                end
            endcase

            // Unified 1-cycle rollback path
            if (do_rollback_v) begin
                state_q             <= ST_IDLE;
                pending_undef_tpl_q <= 1'b0;
                buf_store_valid_q   <= 1'b0;
                buf_vstore_valid_q <= 1'b0;
                aux6_q             <= pre_aux6_q;
                if (!MUT_FP_PARTIAL_COMMIT) begin
                    staged_fp_aux5_q <= fp_aux5_q;
                    staged_fp_rm_q   <= fp_rm_q;
                end
                if (!MUT_VEC_NO_ROLLBACK) begin
                    staged_vl_q    <= vl_q;
                    staged_vsew_q  <= vsew_q;
                    staged_vmask_q <= vmask_q;
                end
                for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                    delta_valid_q[k] <= 1'b0;
                end
                for (int unsigned k = 0; k < FP_DELTA_N; k = k + 1) begin
                    fp_delta_valid_q[k] <= 1'b0;
                end
                for (int unsigned k = 0; k < VEC_DELTA_N; k = k + 1) begin
                    vec_delta_valid_q[k] <= 1'b0;
                end
                rollback_ctr_q <= rollback_ctr_q + 32'd1;
            end

            // Unified atomic commit path (supports FAST_DONE_FOLD + same-cycle relaunch)
            if (do_commit_v) begin
                if (do_fold_wr_v) begin
                    if (exec_wr_aux_c) begin
                        eff_post_aux6_v = exec_new_aux_c;
                    end else if (exec_wr_reg_c && (exec_wr_type_c == REG_AUX6)) begin
                        eff_post_aux6_v = exec_wr_val_c[5:0];
                    end
                    if (exec_wr_reg_c && (exec_wr_type_c == REG_FP_AUX5)) begin
                        if (exec_wr_idx_c[0]) eff_post_fp_aux5_v = exec_wr_val_c[4:0];
                        else                  eff_post_fp_rm_v   = exec_wr_val_c[2:0];
                    end
                    if (exec_wr_vcfg_c) begin
                        eff_post_vl_v    = exec_new_vl_c;
                        eff_post_vsew_v  = exec_new_vsew_c;
                        eff_post_vmask_v = exec_new_vmask_c;
                    end
                    if (exec_wr_next_pc_c) begin
                        eff_post_next_pc_v = exec_new_next_pc_c;
                    end else if (exec_wr_reg_c && (exec_wr_type_c == REG_NEXT_PC)) begin
                        eff_post_next_pc_v = exec_wr_val_c;
                    end
                end

                aux6_q    <= eff_post_aux6_v;
                fp_aux5_q <= eff_post_fp_aux5_v;
                fp_rm_q   <= eff_post_fp_rm_v;
                vl_q      <= eff_post_vl_v;
                vsew_q    <= eff_post_vsew_v;
                vmask_q   <= eff_post_vmask_v;

                for (int unsigned r = 0; r < GUEST_N; r = r + 1) begin
                    if (do_fold_wr_v && exec_wr_reg_c && (exec_wr_type_c == REG_GUEST_SLOT) &&
                        (exec_wr_idx_c[GUEST_IDX_W-1:0] == r[GUEST_IDX_W-1:0])) begin
                        guest_regs_q[r] <= exec_wr_val_c;
                    end else if (slot_commit_en_c[r]) begin
                        guest_regs_q[r] <= slot_commit_val_c[r];
                    end
                end
                for (int unsigned r = 0; r < FP_N; r = r + 1) begin
                    if (do_fold_wr_v && exec_wr_fp_reg_c &&
                        (exec_wr_fp_slot_c[FP_IDX_W-1:0] == r[FP_IDX_W-1:0])) begin
                        guest_fp_q[r] <= exec_wr_fp_val_c;
                    end else if (fp_commit_en_c[r]) begin
                        guest_fp_q[r] <= fp_commit_val_c[r];
                    end
                end
                for (int unsigned r = 0; r < VEC_N; r = r + 1) begin
                    if (do_fold_wr_v && exec_wr_vec_reg_c &&
                        (exec_wr_vec_slot_c[VEC_IDX_W-1:0] == r[VEC_IDX_W-1:0])) begin
                        guest_vec_q[r] <= exec_wr_vec_val_c;
                    end else if (vec_commit_en_c[r]) begin
                        guest_vec_q[r] <= vec_commit_val_c[r];
                    end
                end
                for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                    delta_valid_q[k] <= 1'b0;
                end
                for (int unsigned k = 0; k < FP_DELTA_N; k = k + 1) begin
                    fp_delta_valid_q[k] <= 1'b0;
                end
                for (int unsigned k = 0; k < VEC_DELTA_N; k = k + 1) begin
                    vec_delta_valid_q[k] <= 1'b0;
                end
                buf_store_valid_q   <= 1'b0;
                buf_vstore_valid_q  <= 1'b0;
                commit_valid_q      <= 1'b1;
                commit_pc_q         <= macro_pc_q;
                commit_next_pc_q    <= eff_post_next_pc_v;
                commit_len_q        <= macro_len_q;
                commit_slots_mask_q <= delta_slots_mask_c |
                                       ((do_fold_wr_v && exec_wr_reg_c && (exec_wr_type_c == REG_GUEST_SLOT))
                                        ? (32'd1 << exec_wr_idx_c)
                                        : 32'd0);
                commit_ctr_q        <= commit_ctr_q + 32'd1;

                if (start_valid_i && start_ready_o) begin
                    pre_aux6_q       <= eff_post_aux6_v;
                    staged_fp_aux5_q <= eff_post_fp_aux5_v;
                    staged_fp_rm_q   <= eff_post_fp_rm_v;
                    staged_vl_q      <= eff_post_vl_v;
                    staged_vsew_q    <= eff_post_vsew_v;
                    staged_vmask_q   <= eff_post_vmask_v;
                    do_launch_v      = 1'b1;
                end else begin
                    staged_fp_aux5_q    <= eff_post_fp_aux5_v;
                    staged_fp_rm_q      <= eff_post_fp_rm_v;
                    staged_vl_q         <= eff_post_vl_v;
                    staged_vsew_q       <= eff_post_vsew_v;
                    staged_vmask_q      <= eff_post_vmask_v;
                    state_q             <= ST_IDLE;
                    pending_undef_tpl_q <= 1'b0;
                end
            end

            // Unified macro launch helper
            if (do_launch_v) begin
                state_q                <= ST_EXEC;
                pending_undef_tpl_q    <= !tpl_valid_q[start_template_id_i[TPL_IDX_W-1:0]];
                upc_q                  <= tpl_start_pc_q[start_template_id_i[TPL_IDX_W-1:0]];
                step_cnt_q             <= 8'd0;
                macro_pc_q             <= start_pc_i;
                macro_fallthrough_pc_q <= start_pc_i + {59'd0, start_len_i};
                macro_next_pc_q        <= start_pc_i + {59'd0, start_len_i};
                macro_len_q            <= start_len_i;
                parsed_fields_q[0]     <= start_field0_i;
                parsed_fields_q[1]     <= start_field1_i;
                parsed_fields_q[2]     <= start_field2_i;
                parsed_fields_q[3]     <= start_field3_i;
                for (int unsigned t = 0; t < TEMP_N; t = t + 1) begin
                    temps_q[t] <= 64'd0;
                end
            end
        end
    end

    // Data/MMIO memory port outputs
    always_comb begin : comb_dmem_out
        dmem_req_valid_o       = 1'b0;
        dmem_req_we_o          = 1'b0;
        dmem_req_addr_o        = 64'd0;
        dmem_req_wdata_o       = 64'd0;
        dmem_req_size_o        = 2'd0;
        dmem_req_commit_auth_o = 1'b0;
        dmem_rsp_ready_o       = 1'b0;

        if (state_q == ST_LOAD_REQ) begin
            dmem_req_valid_o = !redirect_i;
            dmem_req_we_o    = 1'b0;
            dmem_req_addr_o  = load_addr_q;
            dmem_req_size_o  = load_size_q;
        end else if (state_q == ST_VLOAD0_REQ) begin
            dmem_req_valid_o = !redirect_i;
            dmem_req_we_o    = 1'b0;
            dmem_req_addr_o  = vload_addr_q;
            dmem_req_size_o  = 2'd3;
        end else if (state_q == ST_VLOAD1_REQ) begin
            dmem_req_valid_o = !redirect_i;
            dmem_req_we_o    = 1'b0;
            dmem_req_addr_o  = vload_addr_q + 64'd8;
            dmem_req_size_o  = 2'd3;
        end else if (state_q == ST_STORE_REQ) begin
            dmem_req_valid_o       = !redirect_i;
            dmem_req_we_o          = 1'b1;
            dmem_req_addr_o        = buf_store_addr_q;
            dmem_req_wdata_o       = buf_store_data_q;
            dmem_req_size_o        = buf_store_size_q;
            dmem_req_commit_auth_o = 1'b1;
        end else if (state_q == ST_VSTORE0_REQ) begin
            dmem_req_valid_o       = !redirect_i;
            dmem_req_we_o          = 1'b1;
            dmem_req_addr_o        = buf_vstore_addr_q;
            dmem_req_wdata_o       = buf_vstore_data_q[63:0];
            dmem_req_size_o        = 2'd3;
            dmem_req_commit_auth_o = 1'b1;
        end else if (state_q == ST_VSTORE1_REQ) begin
            dmem_req_valid_o       = !redirect_i;
            dmem_req_we_o          = 1'b1;
            dmem_req_addr_o        = buf_vstore_addr_q + 64'd8;
            dmem_req_wdata_o       = buf_vstore_data_q[127:64];
            dmem_req_size_o        = 2'd3;
            dmem_req_commit_auth_o = 1'b1;
        end else if (MUT_SPEC_MMIO && (state_q == ST_EXEC) && exec_spec_mmio_c) begin
            // NEGATIVE CONTROL: speculative un-authorized store/MMIO before EXPANSION_DONE!
            dmem_req_valid_o       = 1'b1;
            dmem_req_we_o          = 1'b1;
            dmem_req_addr_o        = exec_spec_mmio_addr_c;
            dmem_req_wdata_o       = exec_spec_mmio_data_c;
            dmem_req_size_o        = exec_spec_mmio_size_c;
            dmem_req_commit_auth_o = 1'b0;
        end

        if ((state_q == ST_LOAD_RSP)    || (state_q == ST_STORE_RSP)  ||
            (state_q == ST_VLOAD0_RSP)  || (state_q == ST_VLOAD1_RSP) ||
            (state_q == ST_VSTORE0_RSP) || (state_q == ST_VSTORE1_RSP)) begin
            dmem_rsp_ready_o = 1'b1;
        end
    end

    assign start_ready_o                  = !redirect_i &&
                                            ((state_q == ST_IDLE) || commit_will_fire_o);
    assign macro_inflight_o               = (state_q != ST_IDLE);
    assign commit_authorized_o            = (state_q == ST_STORE_REQ)   || (state_q == ST_STORE_RSP)   ||
                                            (state_q == ST_VSTORE0_REQ) || (state_q == ST_VSTORE0_RSP) ||
                                            (state_q == ST_VSTORE1_REQ) || (state_q == ST_VSTORE1_RSP);
    assign commit_will_fire_o             = !redirect_i &&
                                            (((state_q == ST_EXEC) && (exec_do_commit_c || exec_fast_fold_c) &&
                                              !dlog_ovf_c && !fp_dlog_ovf_c && !vec_dlog_ovf_c) ||
                                             ((state_q == ST_STORE_RSP) && dmem_rsp_valid_i &&
                                              !dmem_rsp_fault_i && !buf_vstore_valid_q) ||
                                             ((state_q == ST_VSTORE1_RSP) && dmem_rsp_valid_i && !dmem_rsp_fault_i));
    assign commit_will_next_pc_o          = ((state_q == ST_EXEC) && exec_wr_next_pc_c)
                                            ? exec_new_next_pc_c
                                            : (((state_q == ST_EXEC) && exec_wr_reg_c && (exec_wr_type_c == REG_NEXT_PC))
                                               ? exec_wr_val_c
                                               : macro_next_pc_q);
    assign fault_will_fire_o              = !redirect_i &&
                                            (((state_q == ST_IDLE) && start_valid_i &&
                                              !tpl_valid_q[start_template_id_i[TPL_IDX_W-1:0]]) ||
                                             ((state_q == ST_EXEC) &&
                                              (exec_do_fault_c || dlog_ovf_c || fp_dlog_ovf_c || vec_dlog_ovf_c)) ||
                                             ((state_q == ST_LOAD_RSP) && dmem_rsp_valid_i &&
                                              (dmem_rsp_fault_i || dlog_ovf_c || fp_dlog_ovf_c)) ||
                                             ((state_q == ST_STORE_RSP) && dmem_rsp_valid_i && dmem_rsp_fault_i) ||
                                             ((state_q == ST_FP_WAIT) && fp_issued_q && fpu_res_valid_w &&
                                              (dlog_ovf_c || fp_dlog_ovf_c)) ||
                                             ((state_q == ST_VFP_STEP) && (vfp_lane_q >= vfp_max_lanes_q) &&
                                              (dlog_ovf_c || fp_dlog_ovf_c || vec_dlog_ovf_c)) ||
                                             (((state_q == ST_VLOAD0_RSP) || (state_q == ST_VLOAD1_RSP)) &&
                                              dmem_rsp_valid_i && (dmem_rsp_fault_i || vec_dlog_ovf_c)) ||
                                             (((state_q == ST_VSTORE0_RSP) || (state_q == ST_VSTORE1_RSP)) &&
                                              dmem_rsp_valid_i && dmem_rsp_fault_i));
    assign assist_will_fire_o             = !redirect_i && (state_q == ST_EXEC) && exec_do_assist_c;
    assign commit_valid_o                 = commit_valid_q;
    assign commit_pc_o                    = commit_pc_q;
    assign commit_next_pc_o               = commit_next_pc_q;
    assign commit_len_o                   = commit_len_q;
    assign commit_slots_mask_o            = commit_slots_mask_q;
    assign fault_valid_o                  = fault_valid_q;
    assign fault_code_o                   = fault_code_q;
    assign assist_valid_o                 = assist_valid_q;
    assign assist_code_o                  = assist_code_q;
    assign aux6_o                         = aux6_q;
    assign fp_aux5_o                      = fp_aux5_q;
    assign fp_rm_o                        = fp_rm_q;
    assign vl_o                           = vl_q;
    assign vsew_o                         = vsew_q;
    assign vmask_o                        = vmask_q;
    assign delta_count_o                  = delta_count_c;
    assign fp_delta_count_o               = fp_delta_count_c;
    assign vec_delta_count_o              = vec_delta_count_c;
    assign buf_store_valid_o              = buf_store_valid_q;
    assign buf_vstore_valid_o             = buf_vstore_valid_q;
    assign dbg_guest_val_o                = guest_regs_q[dbg_guest_idx_i[GUEST_IDX_W-1:0]];
    assign dbg_fp_val_o                   = guest_fp_q[dbg_fp_idx_i[FP_IDX_W-1:0]];
    assign dbg_vec_val_o                  = guest_vec_q[dbg_vec_idx_i[VEC_IDX_W-1:0]];
    assign tpl_query_valid_o              = tpl_valid_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_valid_o          = tpl_mpp_valid_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_is_store_o       = tpl_mpp_store_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_size_o           = tpl_mpp_size_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_base_is_field_o  = tpl_mpp_base_fld_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_base_sel_o       = tpl_mpp_base_sel_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_disp_is_field_o  = tpl_mpp_disp_fld_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_disp_field_sel_o = tpl_mpp_disp_sel_q[tpl_query_id_i[TPL_IDX_W-1:0]];
    assign tpl_query_mpp_disp_imm_o       = {{32{tpl_mpp_disp_imm_q[tpl_query_id_i[TPL_IDX_W-1:0]][31]}},
                                             tpl_mpp_disp_imm_q[tpl_query_id_i[TPL_IDX_W-1:0]]};
    assign o_uop_ctr_o                    = uop_ctr_q;
    assign o_commit_ctr_o                 = commit_ctr_q;
    assign o_rollback_ctr_o               = rollback_ctr_q;
    assign o_fast_fold_ctr_o              = fast_fold_ctr_q;
    assign o_fp_uop_ctr_o                 = fp_uop_ctr_q;
    assign o_vec_uop_ctr_o                = vec_uop_ctr_q;
    assign o_micro_any_valid_o            = |micro_valid_q;
    assign o_tpl_any_valid_o              = |tpl_valid_q;
    assign o_dbg_micro0_o                 = micro_mem_q[0];
    assign o_dbg_tpl0_start_o             = tpl_start_pc_q[0];

endmodule : mosaic_chimera_microvm

`default_nettype wire
