// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v0.3 L1 Generic Programmable Frontend:
// Generic Micro-VM Execution Engine & AtomicMacro Delta Log (`mosaic_chimera_microvm`).
//
// Properties enforced:
//   * Strictly generic uISA (R01): zero hardcoded external ISA logic.
//   * 256 x 64b loadable micro-program SRAM + 64-entry template descriptor table.
//   * 32 x 64b GuestStateBank + 16 x 64b TempSSA + Evolution 3 aux6 flags
//     {C, V, Z, S, even_low_byte, half_carry} + generic UOP_BIT_PERMUTE_PACK.
//   * Evolution 2 AtomicMacro Delta Log (up to 4 slot deltas + 1 buffered store):
//     - UOP_STORE buffers into Delta Log and NEVER issues dmem_req_valid_o
//       until EXPANSION_DONE commit authorization (I04/I05).
//     - All slot deltas commit atomically on EXPANSION_DONE with zero fault
//       and !redirect_i, and roll back in 1 cycle on any fault/trap/redirect (I06).
//
// Active negative-control mutants (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_PARTIAL_COMMIT
//   - MOSAIC_CHIMERA_MUTANT_SPEC_MMIO

`resetall
`default_nettype none

module mosaic_chimera_microvm #(
    parameter int unsigned MICRO_DEPTH     = 256,
    parameter int unsigned TEMPLATE_N      = 64,
    parameter int unsigned GUEST_N         = 32,
    parameter int unsigned TEMP_N          = 16,
    parameter int unsigned DELTA_N         = 4,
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
    output logic [5:0]  aux6_o,
    output logic [2:0]  delta_count_o,
    output logic        buf_store_valid_o,

    // GuestStateBank inspection & idle debug write port
    input  logic [4:0]  dbg_guest_idx_i,
    output logic [63:0] dbg_guest_val_o,
    input  logic        dbg_guest_wr_en_i,
    input  logic [4:0]  dbg_guest_wr_idx_i,
    input  logic [63:0] dbg_guest_wr_val_i,

    // Counters
    output logic [31:0] o_uop_ctr_o,
    output logic [31:0] o_commit_ctr_o,
    output logic [31:0] o_rollback_ctr_o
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

    // Operand mux types
    localparam logic [2:0] REG_GUEST_SLOT   = 3'd0;
    localparam logic [2:0] REG_TEMP_SSA     = 3'd1;
    localparam logic [2:0] REG_PARSED_FIELD = 3'd2;
    localparam logic [2:0] REG_IMM          = 3'd3;
    localparam logic [2:0] REG_AUX6         = 3'd4;
    localparam logic [2:0] REG_NEXT_PC      = 3'd5;

    // Fault codes
    localparam logic [7:0] FAULT_NONE             = 8'd0;
    localparam logic [7:0] FAULT_MICRO_UNDEF_TPL  = 8'd7;
    localparam logic [7:0] FAULT_MICRO_STEP_LIMIT = 8'd8;
    localparam logic [7:0] FAULT_MICRO_DELTA_OVF  = 8'd9;
    localparam logic [7:0] FAULT_MICRO_TRAP       = 8'd10;
    localparam logic [7:0] FAULT_MEM_LOAD         = 8'd11;
    localparam logic [7:0] FAULT_MEM_STORE        = 8'd12;

    // FSM states
    localparam logic [2:0] ST_IDLE      = 3'd0;
    localparam logic [2:0] ST_EXEC      = 3'd1;
    localparam logic [2:0] ST_LOAD_REQ  = 3'd2;
    localparam logic [2:0] ST_LOAD_RSP  = 3'd3;
    localparam logic [2:0] ST_STORE_REQ = 3'd4;
    localparam logic [2:0] ST_STORE_RSP = 3'd5;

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

    // Architectural GuestStateBank + TempSSA + aux6
    logic [63:0] guest_regs_q [0:GUEST_N-1];
    logic [63:0] temps_q      [0:TEMP_N-1];
    logic [5:0]  aux6_q;
    logic [5:0]  pre_aux6_q;

    // AtomicMacro Delta Log (up to 4 slot writes + 1 buffered store)
    logic        delta_valid_q [0:DELTA_N-1];
    logic [4:0]  delta_slot_q  [0:DELTA_N-1];
    logic [63:0] delta_val_q   [0:DELTA_N-1];
    logic        buf_store_valid_q;
    logic [63:0] buf_store_addr_q;
    logic [63:0] buf_store_data_q;
    logic [1:0]  buf_store_size_q;

    // Macro execution state
    logic [2:0]  state_q;
    logic [7:0]  upc_q;
    logic [7:0]  step_cnt_q;
    logic [63:0] macro_pc_q;
    logic [63:0] macro_next_pc_q;
    logic [63:0] macro_fallthrough_pc_q;
    logic [4:0]  macro_len_q;
    logic [63:0] parsed_fields_q [0:3];

    // Pending load context
    logic [63:0] load_addr_q;
    logic [1:0]  load_size_q;
    logic [2:0]  load_dst_type_q;
    logic [4:0]  load_dst_idx_q;
    logic [7:0]  load_next_upc_q;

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

    // ---------------------------------------------------------
    // Delta Log forwarding & commit map (combinational)
    // ---------------------------------------------------------
    logic [GUEST_N-1:0] slot_commit_en_c;
    logic [63:0]        slot_commit_val_c [0:GUEST_N-1];
    logic [31:0]        delta_slots_mask_c;
    logic [2:0]         delta_count_c;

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
                delta_slots_mask_c[delta_slot_q[k]] = 1'b1;
                slot_commit_en_c[delta_slot_q[k]]   = 1'b1;
                slot_commit_val_c[delta_slot_q[k]]  = delta_val_q[k];
            end
        end
    end

    // Operand mux helper (uses Delta-forwarded GuestStateBank!)
    function automatic logic [63:0] read_operand(
        input logic [2:0]  otype,
        input logic [4:0]  oidx,
        input logic [31:0] imm32_in,
        input logic [63:0] next_pc_in,
        input logic [5:0]  aux_in,
        input logic [63:0] f0,
        input logic [63:0] f1,
        input logic [63:0] f2,
        input logic [63:0] f3
    );
        begin
            case (otype)
                REG_GUEST_SLOT: read_operand = slot_commit_val_c[oidx];
                REG_TEMP_SSA:   read_operand = temps_q[oidx[3:0]];
                REG_PARSED_FIELD: begin
                    case (oidx[1:0])
                        2'd0: read_operand = f0;
                        2'd1: read_operand = f1;
                        2'd2: read_operand = f2;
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
                default:     read_operand = 64'd0;
            endcase
        end
    endfunction

    // ---------------------------------------------------------
    // MicroVM Step Evaluation (combinational)
    // ---------------------------------------------------------
    logic        exec_do_commit_c;
    logic        exec_do_fault_c;
    logic [7:0]  exec_fault_code_c;
    logic        exec_do_assist_c;
    logic [7:0]  exec_assist_code_c;
    logic        exec_start_load_c;
    logic        exec_start_store_commit_c;
    logic        exec_spec_mmio_c;
    logic [63:0] exec_spec_mmio_addr_c;
    logic [63:0] exec_spec_mmio_data_c;
    logic [1:0]  exec_spec_mmio_size_c;

    logic [7:0]  exec_next_upc_c;
    logic        exec_wr_reg_c;
    logic [2:0]  exec_wr_type_c;
    logic [4:0]  exec_wr_idx_c;
    logic [63:0] exec_wr_val_c;
    logic        exec_wr_aux_c;
    logic [5:0]  exec_new_aux_c;
    logic        exec_wr_next_pc_c;
    logic [63:0] exec_new_next_pc_c;
    logic        exec_buf_store_c;
    logic [63:0] exec_buf_store_addr_c;
    logic [63:0] exec_buf_store_data_c;
    logic [1:0]  exec_buf_store_size_c;

    // Delta allocation decision (shared by ST_EXEC & ST_LOAD_RSP)
    logic        dlog_req_c;
    logic [4:0]  dlog_slot_c;
    logic [1:0]  dlog_target_idx_c;
    logic        dlog_ovf_c;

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

        exec_do_commit_c          = 1'b0;
        exec_do_fault_c           = 1'b0;
        exec_fault_code_c         = FAULT_NONE;
        exec_do_assist_c          = 1'b0;
        exec_assist_code_c        = 8'd0;
        exec_start_load_c         = 1'b0;
        exec_start_store_commit_c = 1'b0;
        exec_spec_mmio_c          = 1'b0;
        exec_spec_mmio_addr_c     = 64'd0;
        exec_spec_mmio_data_c     = 64'd0;
        exec_spec_mmio_size_c     = 2'd0;

        exec_next_upc_c       = upc_q + 8'd1;
        exec_wr_reg_c         = 1'b0;
        exec_wr_type_c        = REG_TEMP_SSA;
        exec_wr_idx_c         = 5'd0;
        exec_wr_val_c         = 64'd0;
        exec_wr_aux_c         = 1'b0;
        exec_new_aux_c        = aux6_q;
        exec_wr_next_pc_c     = 1'b0;
        exec_new_next_pc_c    = macro_next_pc_q;
        exec_buf_store_c      = 1'b0;
        exec_buf_store_addr_c = 64'd0;
        exec_buf_store_data_c = 64'd0;
        exec_buf_store_size_c = 2'd0;

        uop_v      = micro_mem_q[upc_q];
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
            s1_type_v, s1_idx_v, imm32_v, macro_next_pc_q, aux6_q,
            parsed_fields_q[0], parsed_fields_q[1], parsed_fields_q[2], parsed_fields_q[3]
        );
        v2_v = read_operand(
            s2_type_v, s2_idx_v, imm32_v, macro_next_pc_q, aux6_q,
            parsed_fields_q[0], parsed_fields_q[1], parsed_fields_q[2], parsed_fields_q[3]
        );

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
            end else if (!micro_valid_q[upc_q]) begin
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
                        exec_start_load_c = 1'b1;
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
                        end else begin
                            exec_do_commit_c = 1'b1;
                        end
                    end

                    default: begin
                        exec_do_fault_c   = 1'b1;
                        exec_fault_code_c = FAULT_MICRO_UNDEF_TPL;
                    end
                endcase
            end
        end
    end

    // Delta Log slot allocator (handles both ST_EXEC reg write and ST_LOAD_RSP write)
    always_comb begin : comb_delta_alloc
        logic       found_existing_v;
        logic       found_free_v;
        logic [1:0] exist_idx_v;
        logic [1:0] free_idx_v;
        logic       do_load_wr_v;

        dlog_req_c        = 1'b0;
        dlog_slot_c       = 5'd0;
        dlog_target_idx_c = 2'd0;
        dlog_ovf_c        = 1'b0;

        do_load_wr_v = (state_q == ST_LOAD_RSP) && dmem_rsp_valid_i &&
                       !dmem_rsp_fault_i && !redirect_i &&
                       (load_dst_type_q == REG_GUEST_SLOT);

        if (do_load_wr_v) begin
            dlog_req_c  = 1'b1;
            dlog_slot_c = load_dst_idx_q;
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
            if (found_existing_v) begin
                dlog_target_idx_c = exist_idx_v;
            end else if (found_free_v) begin
                dlog_target_idx_c = free_idx_v;
            end else begin
                dlog_ovf_c = 1'b1;
            end
        end
    end

    // Separate SRAM write block (zero reset on 256x64 microprogram array)
    always_ff @(posedge clk_i) begin : ff_micro_mem
        if (cfg_prog_we_i) begin
            micro_mem_q[cfg_prog_idx_i] <= cfg_prog_wdata_i;
        end
    end

    // Main resettable state & AtomicMacro Delta Log
    always_ff @(posedge clk_i) begin : ff_microvm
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
            for (int unsigned t = 0; t < TEMP_N; t = t + 1) begin
                temps_q[t] <= 64'd0;
            end
            for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                delta_valid_q[k] <= 1'b0;
                delta_slot_q[k]  <= 5'd0;
                delta_val_q[k]   <= 64'd0;
            end
            aux6_q                 <= 6'd0;
            pre_aux6_q             <= 6'd0;
            buf_store_valid_q      <= 1'b0;
            buf_store_addr_q       <= 64'd0;
            buf_store_data_q       <= 64'd0;
            buf_store_size_q       <= 2'd0;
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
        end else begin
            commit_valid_q <= 1'b0;
            fault_valid_q  <= 1'b0;
            assist_valid_q <= 1'b0;

            // Config programming
            if (cfg_clear_all_i) begin
                micro_valid_q <= {MICRO_DEPTH{1'b0}};
                tpl_valid_q   <= {TEMPLATE_N{1'b0}};
            end else begin
                if (cfg_prog_we_i) begin
                    micro_valid_q[cfg_prog_idx_i] <= 1'b1;
                end
                if (cfg_tpl_we_i) begin
                    tpl_valid_q[cfg_tpl_idx_i]        <= cfg_tpl_wdata_i[0];
                    tpl_start_pc_q[cfg_tpl_idx_i]     <= cfg_tpl_wdata_i[8:1];
                    tpl_mpp_valid_q[cfg_tpl_idx_i]    <= cfg_tpl_wdata_i[9];
                    tpl_mpp_store_q[cfg_tpl_idx_i]    <= cfg_tpl_wdata_i[10];
                    tpl_mpp_size_q[cfg_tpl_idx_i]     <= cfg_tpl_wdata_i[12:11];
                    tpl_mpp_base_fld_q[cfg_tpl_idx_i] <= cfg_tpl_wdata_i[13];
                    tpl_mpp_base_sel_q[cfg_tpl_idx_i] <= cfg_tpl_wdata_i[18:14];
                    tpl_mpp_disp_fld_q[cfg_tpl_idx_i] <= cfg_tpl_wdata_i[19];
                    tpl_mpp_disp_sel_q[cfg_tpl_idx_i] <= cfg_tpl_wdata_i[21:20];
                    tpl_mpp_disp_imm_q[cfg_tpl_idx_i] <= cfg_tpl_wdata_i[63:32];
                end
            end

            // Idle debug GuestStateBank preload
            if ((state_q == ST_IDLE) && dbg_guest_wr_en_i) begin
                guest_regs_q[dbg_guest_wr_idx_i] <= dbg_guest_wr_val_i;
            end

            case (state_q)
                ST_IDLE: begin
                    if (start_valid_i && !redirect_i) begin
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        buf_store_valid_q <= 1'b0;
                        pre_aux6_q        <= aux6_q;

                        if (!tpl_valid_q[start_template_id_i]) begin
                            fault_valid_q  <= 1'b1;
                            fault_code_q   <= FAULT_MICRO_UNDEF_TPL;
                            rollback_ctr_q <= rollback_ctr_q + 32'd1;
                        end else begin
                            state_q                <= ST_EXEC;
                            upc_q                  <= tpl_start_pc_q[start_template_id_i];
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

                ST_EXEC: begin
                    if (redirect_i) begin
                        // 1-cycle rollback on redirect
                        state_q           <= ST_IDLE;
                        buf_store_valid_q <= 1'b0;
                        aux6_q            <= pre_aux6_q;
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        rollback_ctr_q <= rollback_ctr_q + 32'd1;
                    end else if (exec_do_fault_c || dlog_ovf_c) begin
                        // 1-cycle rollback on fault / delta overflow
                        state_q           <= ST_IDLE;
                        buf_store_valid_q <= 1'b0;
                        aux6_q            <= pre_aux6_q;
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        fault_valid_q  <= 1'b1;
                        fault_code_q   <= dlog_ovf_c ? FAULT_MICRO_DELTA_OVF : exec_fault_code_c;
                        rollback_ctr_q <= rollback_ctr_q + 32'd1;
                    end else if (exec_do_assist_c) begin
                        state_q           <= ST_IDLE;
                        buf_store_valid_q <= 1'b0;
                        aux6_q            <= pre_aux6_q;
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        assist_valid_q <= 1'b1;
                        assist_code_q  <= exec_assist_code_c;
                        rollback_ctr_q <= rollback_ctr_q + 32'd1;
                    end else if (exec_do_commit_c) begin
                        // Atomic commit of all logged slot deltas
                        for (int unsigned r = 0; r < GUEST_N; r = r + 1) begin
                            if (slot_commit_en_c[r]) begin
                                guest_regs_q[r] <= slot_commit_val_c[r];
                            end
                        end
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        buf_store_valid_q   <= 1'b0;
                        state_q             <= ST_IDLE;
                        commit_valid_q      <= 1'b1;
                        commit_pc_q         <= macro_pc_q;
                        commit_next_pc_q    <= macro_next_pc_q;
                        commit_len_q        <= macro_len_q;
                        commit_slots_mask_q <= delta_slots_mask_c;
                        commit_ctr_q        <= commit_ctr_q + 32'd1;
                        uop_ctr_q           <= uop_ctr_q + 32'd1;
                    end else if (exec_start_store_commit_c) begin
                        state_q   <= ST_STORE_REQ;
                        uop_ctr_q <= uop_ctr_q + 32'd1;
                    end else if (exec_start_load_c) begin : blk_start_ld
                        /* verilator lint_off UNUSEDSIGNAL */
                        logic [63:0] uop_ld_v;
                        /* verilator lint_on UNUSEDSIGNAL */
                        logic [2:0]  ld_s1_t_v;
                        logic [4:0]  ld_s1_i_v;
                        logic [2:0]  ld_s2_t_v;
                        logic [4:0]  ld_s2_i_v;
                        logic [31:0] ld_imm_v;
                        logic [63:0] ld_v1_v;
                        logic [63:0] ld_v2_v;
                        uop_ld_v  = micro_mem_q[upc_q];
                        ld_s1_t_v = uop_ld_v[15:13];
                        ld_s1_i_v = uop_ld_v[20:16];
                        ld_s2_t_v = uop_ld_v[23:21];
                        ld_s2_i_v = uop_ld_v[28:24];
                        ld_imm_v  = uop_ld_v[63:32];
                        ld_v1_v   = read_operand(
                            ld_s1_t_v, ld_s1_i_v, ld_imm_v, macro_next_pc_q, aux6_q,
                            parsed_fields_q[0], parsed_fields_q[1], parsed_fields_q[2], parsed_fields_q[3]);
                        ld_v2_v   = read_operand(
                            ld_s2_t_v, ld_s2_i_v, ld_imm_v, macro_next_pc_q, aux6_q,
                            parsed_fields_q[0], parsed_fields_q[1], parsed_fields_q[2], parsed_fields_q[3]);
                        state_q         <= ST_LOAD_REQ;
                        load_addr_q     <= ld_v1_v + ld_v2_v;
                        load_size_q     <= uop_ld_v[30:29];
                        load_dst_type_q <= uop_ld_v[7:5];
                        load_dst_idx_q  <= uop_ld_v[12:8];
                        load_next_upc_q <= upc_q + 8'd1;
                        uop_ctr_q       <= uop_ctr_q + 32'd1;
                    end else begin
                        upc_q      <= exec_next_upc_c;
                        step_cnt_q <= step_cnt_q + 8'd1;
                        uop_ctr_q  <= uop_ctr_q + 32'd1;

                        if (exec_wr_aux_c) begin
                            aux6_q <= exec_new_aux_c;
                        end
                        if (exec_wr_next_pc_c) begin
                            macro_next_pc_q <= exec_new_next_pc_c;
                        end
                        if (exec_buf_store_c) begin
                            buf_store_valid_q <= 1'b1;
                            buf_store_addr_q  <= exec_buf_store_addr_c;
                            buf_store_data_q  <= exec_buf_store_data_c;
                            buf_store_size_q  <= exec_buf_store_size_c;
                        end
                        if (exec_wr_reg_c) begin
                            if (exec_wr_type_c == REG_TEMP_SSA) begin
                                temps_q[exec_wr_idx_c[3:0]] <= exec_wr_val_c;
                            end else if (exec_wr_type_c == REG_AUX6) begin
                                aux6_q <= exec_wr_val_c[5:0];
                            end else if (exec_wr_type_c == REG_NEXT_PC) begin
                                macro_next_pc_q <= exec_wr_val_c;
                            end else if (exec_wr_type_c == REG_GUEST_SLOT) begin
                                delta_valid_q[dlog_target_idx_c] <= 1'b1;
                                delta_slot_q[dlog_target_idx_c]  <= exec_wr_idx_c;
                                delta_val_q[dlog_target_idx_c]   <= exec_wr_val_c;
                                if (MUT_PARTIAL_COMMIT && (dlog_target_idx_c == 2'd0)) begin
                                    // NEGATIVE CONTROL: corrupts GuestStateBank before EXPANSION_DONE!
                                    guest_regs_q[exec_wr_idx_c] <= exec_wr_val_c;
                                end
                            end
                        end
                    end
                end

                ST_LOAD_REQ: begin
                    if (redirect_i) begin
                        state_q           <= ST_IDLE;
                        buf_store_valid_q <= 1'b0;
                        aux6_q            <= pre_aux6_q;
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        rollback_ctr_q <= rollback_ctr_q + 32'd1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_LOAD_RSP;
                    end
                end

                ST_LOAD_RSP: begin
                    if (redirect_i) begin
                        state_q           <= ST_IDLE;
                        buf_store_valid_q <= 1'b0;
                        aux6_q            <= pre_aux6_q;
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        rollback_ctr_q <= rollback_ctr_q + 32'd1;
                    end else if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i || dlog_ovf_c) begin
                            state_q           <= ST_IDLE;
                            buf_store_valid_q <= 1'b0;
                            aux6_q            <= pre_aux6_q;
                            for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                                delta_valid_q[k] <= 1'b0;
                            end
                            fault_valid_q  <= 1'b1;
                            fault_code_q   <= dmem_rsp_fault_i ? FAULT_MEM_LOAD : FAULT_MICRO_DELTA_OVF;
                            rollback_ctr_q <= rollback_ctr_q + 32'd1;
                        end else begin
                            if (load_dst_type_q == REG_TEMP_SSA) begin
                                temps_q[load_dst_idx_q[3:0]] <= dmem_rsp_rdata_i & size_mask64(load_size_q);
                            end else if (load_dst_type_q == REG_GUEST_SLOT) begin
                                delta_valid_q[dlog_target_idx_c] <= 1'b1;
                                delta_slot_q[dlog_target_idx_c]  <= load_dst_idx_q;
                                delta_val_q[dlog_target_idx_c]   <= dmem_rsp_rdata_i & size_mask64(load_size_q);
                                if (MUT_PARTIAL_COMMIT && (dlog_target_idx_c == 2'd0)) begin
                                    guest_regs_q[load_dst_idx_q] <= dmem_rsp_rdata_i & size_mask64(load_size_q);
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
                        state_q           <= ST_IDLE;
                        buf_store_valid_q <= 1'b0;
                        aux6_q            <= pre_aux6_q;
                        for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                            delta_valid_q[k] <= 1'b0;
                        end
                        rollback_ctr_q <= rollback_ctr_q + 32'd1;
                    end else if (dmem_req_ready_i) begin
                        state_q <= ST_STORE_RSP;
                    end
                end

                ST_STORE_RSP: begin
                    if (dmem_rsp_valid_i) begin
                        if (dmem_rsp_fault_i || redirect_i) begin
                            state_q           <= ST_IDLE;
                            buf_store_valid_q <= 1'b0;
                            aux6_q            <= pre_aux6_q;
                            for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                                delta_valid_q[k] <= 1'b0;
                            end
                            if (dmem_rsp_fault_i) begin
                                fault_valid_q <= 1'b1;
                                fault_code_q  <= FAULT_MEM_STORE;
                            end
                            rollback_ctr_q <= rollback_ctr_q + 32'd1;
                        end else begin
                            for (int unsigned r = 0; r < GUEST_N; r = r + 1) begin
                                if (slot_commit_en_c[r]) begin
                                    guest_regs_q[r] <= slot_commit_val_c[r];
                                end
                            end
                            for (int unsigned k = 0; k < DELTA_N; k = k + 1) begin
                                delta_valid_q[k] <= 1'b0;
                            end
                            buf_store_valid_q   <= 1'b0;
                            state_q             <= ST_IDLE;
                            commit_valid_q      <= 1'b1;
                            commit_pc_q         <= macro_pc_q;
                            commit_next_pc_q    <= macro_next_pc_q;
                            commit_len_q        <= macro_len_q;
                            commit_slots_mask_q <= delta_slots_mask_c;
                            commit_ctr_q        <= commit_ctr_q + 32'd1;
                        end
                    end
                end

                default: begin
                    state_q <= ST_IDLE;
                end
            endcase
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
        end else if (state_q == ST_STORE_REQ) begin
            dmem_req_valid_o       = !redirect_i;
            dmem_req_we_o          = 1'b1;
            dmem_req_addr_o        = buf_store_addr_q;
            dmem_req_wdata_o       = buf_store_data_q;
            dmem_req_size_o        = buf_store_size_q;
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

        if ((state_q == ST_LOAD_RSP) || (state_q == ST_STORE_RSP)) begin
            dmem_rsp_ready_o = 1'b1;
        end
    end

    assign start_ready_o                  = (state_q == ST_IDLE) && !redirect_i;
    assign macro_inflight_o               = (state_q != ST_IDLE);
    assign commit_authorized_o            = (state_q == ST_STORE_REQ) || (state_q == ST_STORE_RSP);
    assign commit_will_fire_o             = !redirect_i &&
                                            (((state_q == ST_EXEC) && exec_do_commit_c && !dlog_ovf_c) ||
                                             ((state_q == ST_STORE_RSP) && dmem_rsp_valid_i && !dmem_rsp_fault_i));
    assign commit_will_next_pc_o          = (state_q == ST_EXEC) && exec_wr_next_pc_c
                                            ? exec_new_next_pc_c
                                            : macro_next_pc_q;
    assign fault_will_fire_o              = !redirect_i &&
                                            (((state_q == ST_IDLE) && start_valid_i && !tpl_valid_q[start_template_id_i]) ||
                                             ((state_q == ST_EXEC) && (exec_do_fault_c || dlog_ovf_c)) ||
                                             ((state_q == ST_LOAD_RSP) && dmem_rsp_valid_i && (dmem_rsp_fault_i || dlog_ovf_c)) ||
                                             ((state_q == ST_STORE_RSP) && dmem_rsp_valid_i && dmem_rsp_fault_i));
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
    assign delta_count_o                  = delta_count_c;
    assign buf_store_valid_o              = buf_store_valid_q;
    assign dbg_guest_val_o                = guest_regs_q[dbg_guest_idx_i];
    assign tpl_query_valid_o              = tpl_valid_q[tpl_query_id_i];
    assign tpl_query_mpp_valid_o          = tpl_mpp_valid_q[tpl_query_id_i];
    assign tpl_query_mpp_is_store_o       = tpl_mpp_store_q[tpl_query_id_i];
    assign tpl_query_mpp_size_o           = tpl_mpp_size_q[tpl_query_id_i];
    assign tpl_query_mpp_base_is_field_o  = tpl_mpp_base_fld_q[tpl_query_id_i];
    assign tpl_query_mpp_base_sel_o       = tpl_mpp_base_sel_q[tpl_query_id_i];
    assign tpl_query_mpp_disp_is_field_o  = tpl_mpp_disp_fld_q[tpl_query_id_i];
    assign tpl_query_mpp_disp_field_sel_o = tpl_mpp_disp_sel_q[tpl_query_id_i];
    assign tpl_query_mpp_disp_imm_o       = {{32{tpl_mpp_disp_imm_q[tpl_query_id_i][31]}},
                                             tpl_mpp_disp_imm_q[tpl_query_id_i]};
    assign o_uop_ctr_o                    = uop_ctr_q;
    assign o_commit_ctr_o                 = commit_ctr_q;
    assign o_rollback_ctr_o               = rollback_ctr_q;

endmodule : mosaic_chimera_microvm

`default_nettype wire
