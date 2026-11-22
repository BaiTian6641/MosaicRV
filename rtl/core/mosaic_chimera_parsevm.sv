// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v0.3 L1 Generic Programmable Frontend:
// Hybrid Parallel Masked-CAM + Bounded ParseVM Fallback (`mosaic_chimera_parsevm`).
//
// Properties enforced:
//   * Strictly generic (R01): zero hardcoded external ISA opcodes.
//   * Evolution 1 Hybrid Fast Path: 32-entry loadable Parallel Masked-CAM SRAM
//     (lowest index wins deterministically), matching in 1 cycle.
//   * Bounded ParseVM Fallback Path: 64-entry loadable generic ParseVM program
//     with watchdog counter enforcing guaranteed termination within MAX_STEPS=128 (I16).
//
// Active negative-control mutants (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP
//   - MOSAIC_CHIMERA_MUTANT_IGNORE_MODE

`resetall
`default_nettype none

module mosaic_chimera_parsevm #(
    parameter int unsigned CAM_ENTRIES  = 32,
    parameter int unsigned PROG_ENTRIES = 64,
    parameter int unsigned MAX_STEPS    = 128
) (
    input  logic         clk_i,
    input  logic         rst_n_i,

    // Instruction window lookup/parse request
    input  logic         req_valid_i,
    output logic         req_ready_o,
    input  logic         abort_i,
    input  logic [127:0] bytes_i,
    input  logic [4:0]   valid_bytes_i,
    input  logic [7:0]   mode_key_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]   decode_epoch_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Config programming ports
    input  logic         cfg_clear_all_i,
    input  logic         cfg_cam_we_i,
    input  logic [4:0]   cfg_cam_idx_i,
    input  logic [2:0]   cfg_cam_subword_i,
    input  logic [63:0]  cfg_cam_wdata_i,

    input  logic         cfg_prog_we_i,
    input  logic [5:0]   cfg_prog_idx_i,
    input  logic [63:0]  cfg_prog_wdata_i,

    // Parse outcome & extracted generic fields
    output logic         accept_o,
    output logic         reject_o,
    output logic         busy_o,
    output logic         used_cam_o,
    output logic [4:0]   insn_len_o,
    output logic [5:0]   template_id_o,
    output logic [63:0]  field0_o,
    output logic [63:0]  field1_o,
    output logic [63:0]  field2_o,
    output logic [63:0]  field3_o,
    output logic [7:0]   fault_code_o,

    // Observability / formal status
    output logic [7:0]   step_cnt_o,
    output logic         vm_running_o,
    output logic         vm_accepted_this_cycle_o,
    output logic [31:0]  o_cam_hit_ctr_o,
    output logic [31:0]  o_vm_accept_ctr_o,
    output logic [31:0]  o_reject_ctr_o
);

    // ParseVM opcodes (frozen in spec/chimera_idl.json)
    localparam logic [3:0] PVM_PEEK       = 4'd0;
    localparam logic [3:0] PVM_CONSUME    = 4'd1;
    localparam logic [3:0] PVM_EXTRACT    = 4'd2;
    localparam logic [3:0] PVM_SIGN_EXT   = 4'd3;
    localparam logic [3:0] PVM_TEST_MASK  = 4'd4;
    localparam logic [3:0] PVM_BRANCH_FWD = 4'd5;
    localparam logic [3:0] PVM_SET_FIELD  = 4'd6;
    localparam logic [3:0] PVM_SET_LEN    = 4'd7;
    localparam logic [3:0] PVM_ACCEPT     = 4'd8;
    localparam logic [3:0] PVM_REJECT     = 4'd9;

    // Fault codes (frozen in spec/chimera_idl.json)
    localparam logic [7:0] FAULT_NONE             = 8'd0;
    localparam logic [7:0] FAULT_PARSE_REJECT     = 8'd1;
    localparam logic [7:0] FAULT_PARSE_STEP_LIMIT = 8'd2;
    localparam logic [7:0] FAULT_PARSE_TRUNCATED  = 8'd3;
    localparam logic [7:0] FAULT_PARSE_UNDEF      = 8'd4;

    localparam logic [1:0] ST_IDLE   = 2'd0;
    localparam logic [1:0] ST_VM_RUN = 2'd1;

    localparam logic [7:0] STEP_LIMIT_LAST = 8'(MAX_STEPS - 1);

`ifdef MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP
    localparam logic MUT_NO_STEP_CAP = 1'b1;
`else
    localparam logic MUT_NO_STEP_CAP = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_IGNORE_MODE
    localparam logic MUT_IGNORE_MODE = 1'b1;
`else
    localparam logic MUT_IGNORE_MODE = 1'b0;
`endif

    // Generic 128-bit bitfield extraction (no dynamic part selects or fn()[hi:lo])
    function automatic logic [63:0] extract_bits_128(
        input logic [127:0] win_in,
        input logic [6:0]   off_in,
        input logic [5:0]   width_in,
        input logic         sign_ext_in
    );
        /* verilator lint_off UNUSEDSIGNAL */
        logic [127:0] shifted;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [63:0]  mask64;
        logic [63:0]  raw64;
        logic [5:0]   msb_idx;
        logic         sign_bit;
        begin
            if (width_in == 6'd0) begin
                extract_bits_128 = 64'd0;
            end else begin
                shifted  = win_in >> off_in;
                mask64   = (64'd1 << width_in) - 64'd1;
                raw64    = shifted[63:0] & mask64;
                msb_idx  = width_in - 6'd1;
                sign_bit = ((raw64 >> msb_idx) & 64'd1) != 64'd0;
                if (sign_ext_in && sign_bit) begin
                    extract_bits_128 = raw64 | ~mask64;
                end else begin
                    extract_bits_128 = raw64;
                end
            end
        end
    endfunction

    function automatic logic [63:0] extract_bits_64(
        input logic [63:0] val_in,
        input logic [5:0]  off_in,
        input logic [5:0]  width_in,
        input logic        sign_ext_in
    );
        logic [127:0] wide_in;
        begin
            wide_in = {64'd0, val_in};
            extract_bits_64 = extract_bits_128(wide_in, {1'b0, off_in}, width_in, sign_ext_in);
        end
    endfunction

    // CAM entry storage (32 entries)
    logic [CAM_ENTRIES-1:0] cam_valid_q;
    logic [63:0]            cam_mask_q        [0:CAM_ENTRIES-1];
    logic [63:0]            cam_pattern_q     [0:CAM_ENTRIES-1];
    logic [7:0]             cam_mode_val_q    [0:CAM_ENTRIES-1];
    logic [7:0]             cam_mode_mask_q   [0:CAM_ENTRIES-1];
    logic [4:0]             cam_insn_len_q    [0:CAM_ENTRIES-1];
    logic [5:0]             cam_template_id_q [0:CAM_ENTRIES-1];
    logic                   cam_imm_valid_q   [0:CAM_ENTRIES-1];
    logic [1:0]             cam_imm_slot_q    [0:CAM_ENTRIES-1];
    logic [63:0]            cam_desc_packed_q [0:CAM_ENTRIES-1];
    logic [63:0]            cam_imm_val_q     [0:CAM_ENTRIES-1];

    // ParseVM program SRAM (64 x 64b) + valid vector
    logic [PROG_ENTRIES-1:0] prog_valid_q;
    logic [63:0]             prog_mem_q [0:PROG_ENTRIES-1];

    // ParseVM runtime state
    logic [1:0]   state_q;
    logic [127:0] win_bytes_q;
    logic [4:0]   valid_bytes_q;
    logic [7:0]   mode_key_q;
    logic [5:0]   pc_q;
    logic [4:0]   ptr_q;
    logic [7:0]   step_cnt_q;
    logic         pred_q;
    logic [4:0]   vm_insn_len_q;
    logic [63:0]  acc_q   [0:3];
    logic [63:0]  field_q [0:3];

    // Output registers
    logic         accept_q;
    logic         reject_q;
    logic         used_cam_q;
    logic [4:0]   insn_len_q;
    logic [5:0]   template_id_q;
    logic [63:0]  out_field_q [0:3];
    logic [7:0]   fault_code_q;

    logic [31:0]  cam_hit_ctr_q;
    logic [31:0]  vm_accept_ctr_q;
    logic [31:0]  reject_ctr_q;

    // ---------------------------------------------------------
    // Evolution 1: Parallel Masked-CAM Fast Path (combinational)
    // ---------------------------------------------------------
    logic        cam_hit_c;
    logic [4:0]  cam_len_c;
    logic [5:0]  cam_tpl_c;
    logic [63:0] cam_field_c [0:3];

    always_comb begin : comb_cam_match
        logic        found_v;
        logic [4:0]  win_idx_v;
        logic [63:0] descs_v;
        logic [63:0] imm_v;
        logic        imm_en_v;
        logic [1:0]  imm_sl_v;
        logic [15:0] d_v;
        logic [6:0]  d_off_v;
        logic [5:0]  d_wid_v;
        logic        d_sext_v;
        logic [1:0]  d_tgt_v;
        logic [63:0] ext_val_v;
        logic        bytes_ok_v;
        logic        mode_ok_v;
        logic        pat_ok_v;

        cam_hit_c = 1'b0;
        cam_len_c = 5'd0;
        cam_tpl_c = 6'd0;
        for (int unsigned f = 0; f < 4; f = f + 1) begin
            cam_field_c[f] = 64'd0;
        end

        found_v    = 1'b0;
        win_idx_v  = 5'd0;
        descs_v    = 64'd0;
        imm_v      = 64'd0;
        imm_en_v   = 1'b0;
        imm_sl_v   = 2'd0;
        d_v        = 16'd0;
        d_off_v    = 7'd0;
        d_wid_v    = 6'd0;
        d_sext_v   = 1'b0;
        d_tgt_v    = 2'd0;
        ext_val_v  = 64'd0;
        bytes_ok_v = 1'b0;
        mode_ok_v  = 1'b0;
        pat_ok_v   = 1'b0;

        for (int unsigned i = 0; i < CAM_ENTRIES; i = i + 1) begin
            bytes_ok_v = (cam_insn_len_q[i] != 5'd0) &&
                         (cam_insn_len_q[i] <= 5'd16) &&
                         (valid_bytes_i >= cam_insn_len_q[i]);
            pat_ok_v   = ((bytes_i[63:0] & cam_mask_q[i]) == cam_pattern_q[i]);
            if (MUT_IGNORE_MODE) begin
                mode_ok_v = 1'b1;
            end else begin
                mode_ok_v = ((mode_key_i & cam_mode_mask_q[i]) == cam_mode_val_q[i]);
            end

            if (!found_v && cam_valid_q[i] && bytes_ok_v && pat_ok_v && mode_ok_v) begin
                found_v   = 1'b1;
                win_idx_v = 5'(i);
            end
        end

        if (found_v) begin
            cam_hit_c     = 1'b1;
            cam_len_c     = cam_insn_len_q[win_idx_v];
            cam_tpl_c     = cam_template_id_q[win_idx_v];
            descs_v       = cam_desc_packed_q[win_idx_v];
            imm_en_v      = cam_imm_valid_q[win_idx_v];
            imm_sl_v      = cam_imm_slot_q[win_idx_v];
            imm_v         = cam_imm_val_q[win_idx_v];

            if (imm_en_v) begin
                cam_field_c[imm_sl_v] = imm_v;
            end

            for (int unsigned k = 0; k < 4; k = k + 1) begin
                d_v      = descs_v[k * 16 +: 16];
                d_off_v  = {d_v[15], d_v[5:0]};
                d_wid_v  = {d_v[14], d_v[10:6]};
                d_sext_v = d_v[11];
                d_tgt_v  = d_v[13:12];
                if (d_wid_v != 6'd0) begin
                    ext_val_v = extract_bits_128(bytes_i, d_off_v, d_wid_v, d_sext_v);
                    cam_field_c[d_tgt_v] = ext_val_v;
                end
            end
        end
    end

    // ---------------------------------------------------------
    // Bounded ParseVM Step Evaluation (combinational)
    // ---------------------------------------------------------
    logic        vm_step_accept_c;
    logic        vm_step_reject_c;
    logic [7:0]  vm_step_fault_c;
    logic [5:0]  vm_next_pc_c;
    logic [4:0]  vm_next_ptr_c;
    logic        vm_next_pred_c;
    logic [4:0]  vm_next_len_c;
    logic [5:0]  vm_accept_tpl_c;
    logic [4:0]  vm_accept_len_c;
    logic        vm_wr_acc_c;
    logic [1:0]  vm_wr_acc_idx_c;
    logic [63:0] vm_wr_acc_val_c;
    logic        vm_wr_field_c;
    logic [1:0]  vm_wr_field_idx_c;
    logic [63:0] vm_wr_field_val_c;

    always_comb begin : comb_vm_step
        logic [63:0] insn_v;
        logic [3:0]  op_v;
        logic [1:0]  dst_v;
        logic [1:0]  src_v;
        logic [5:0]  off_v;
        logic [5:0]  wid_v;
        logic [3:0]  cmode_v;
        logic [7:0]  aux8_v;
        logic [31:0] imm32_v;

        logic [4:0]  start_byte_v;
        logic [4:0]  nbytes_v;
        logic [5:0]  end_byte_v;
        logic [5:0]  cand_len_v;
        logic [63:0] src_acc_v;
        logic [63:0] sext32_v;
        logic [63:0] zext32_v;
        logic [6:0]  bit_off_v;
        logic [7:0]  bit_off8_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [127:0] peek_shift_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        test_res_v;
        logic        take_br_v;
        logic [6:0]  br_tgt_v;
        logic        mode_ok_v;

        vm_step_accept_c  = 1'b0;
        vm_step_reject_c  = 1'b0;
        vm_step_fault_c   = FAULT_NONE;
        vm_next_pc_c      = pc_q + 6'd1;
        vm_next_ptr_c     = ptr_q;
        vm_next_pred_c    = pred_q;
        vm_next_len_c     = vm_insn_len_q;
        vm_accept_tpl_c   = 6'd0;
        vm_accept_len_c   = 5'd0;
        vm_wr_acc_c       = 1'b0;
        vm_wr_acc_idx_c   = 2'd0;
        vm_wr_acc_val_c   = 64'd0;
        vm_wr_field_c     = 1'b0;
        vm_wr_field_idx_c = 2'd0;
        vm_wr_field_val_c = 64'd0;

        bit_off_v    = 7'd0;
        bit_off8_v   = 8'd0;
        peek_shift_v = 128'd0;
        test_res_v   = 1'b0;
        start_byte_v = 5'd0;
        nbytes_v     = 5'd0;
        end_byte_v   = 6'd0;
        cand_len_v   = 6'd0;
        take_br_v    = 1'b0;
        br_tgt_v     = 7'd0;
        mode_ok_v    = 1'b0;

        insn_v    = prog_mem_q[pc_q];
        op_v      = insn_v[3:0];
        dst_v     = insn_v[5:4];
        src_v     = insn_v[7:6];
        off_v     = insn_v[13:8];
        wid_v     = insn_v[19:14];
        cmode_v   = insn_v[23:20];
        aux8_v    = insn_v[31:24];
        imm32_v   = insn_v[63:32];
        src_acc_v = acc_q[src_v];
        sext32_v  = {{32{imm32_v[31]}}, imm32_v};
        zext32_v  = {32'd0, imm32_v};

        if (state_q == ST_VM_RUN) begin
            if (!prog_valid_q[pc_q]) begin
                vm_step_reject_c = 1'b1;
                vm_step_fault_c  = FAULT_PARSE_UNDEF;
            end else begin
                case (op_v)
                    PVM_PEEK: begin
                        start_byte_v = cmode_v[0] ? {1'b0, off_v[3:0]} : (ptr_q + {1'b0, off_v[3:0]});
                        if (wid_v[3:0] == 4'd0) begin
                            nbytes_v = 5'd1;
                        end else if (wid_v[3:0] > 4'd8) begin
                            nbytes_v = 5'd8;
                        end else begin
                            nbytes_v = {1'b0, wid_v[3:0]};
                        end
                        end_byte_v = {1'b0, start_byte_v} + {1'b0, nbytes_v};
                        if (end_byte_v > {1'b0, valid_bytes_q}) begin
                            vm_step_reject_c = 1'b1;
                            vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                        end else begin
                            vm_wr_acc_c     = 1'b1;
                            vm_wr_acc_idx_c = dst_v;
                            peek_shift_v    = win_bytes_q >> ({start_byte_v[3:0], 3'b000});
                            if (nbytes_v == 5'd8) begin
                                vm_wr_acc_val_c = peek_shift_v[63:0];
                            end else begin
                                vm_wr_acc_val_c = extract_bits_128(
                                    win_bytes_q,
                                    {start_byte_v[3:0], 3'b000},
                                    {nbytes_v[2:0], 3'b000},
                                    1'b0
                                );
                            end
                        end
                    end

                    PVM_CONSUME: begin
                        nbytes_v   = cmode_v[0] ? src_acc_v[4:0] : aux8_v[4:0];
                        end_byte_v = {1'b0, ptr_q} + {1'b0, nbytes_v};
                        if (end_byte_v > {1'b0, valid_bytes_q}) begin
                            vm_step_reject_c = 1'b1;
                            vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                        end else begin
                            vm_next_ptr_c = end_byte_v[4:0];
                        end
                    end

                    PVM_EXTRACT: begin
                        if (cmode_v[0]) begin
                            bit_off8_v = {1'b0, ptr_q[3:0], 3'b000} + {2'b00, off_v};
                            if (bit_off8_v > 8'd127) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                            end else begin
                                bit_off_v       = bit_off8_v[6:0];
                                vm_wr_acc_c     = 1'b1;
                                vm_wr_acc_idx_c = dst_v;
                                if (wid_v == 6'd0) begin
                                    peek_shift_v    = win_bytes_q >> bit_off_v;
                                    vm_wr_acc_val_c = peek_shift_v[63:0];
                                end else begin
                                    vm_wr_acc_val_c = extract_bits_128(
                                        win_bytes_q, bit_off_v, wid_v, cmode_v[1]);
                                end
                            end
                        end else begin
                            vm_wr_acc_c     = 1'b1;
                            vm_wr_acc_idx_c = dst_v;
                            if (wid_v == 6'd0) begin
                                vm_wr_acc_val_c = src_acc_v >> off_v;
                            end else begin
                                vm_wr_acc_val_c = extract_bits_64(
                                    src_acc_v, off_v, wid_v, cmode_v[1]);
                            end
                        end
                    end

                    PVM_SIGN_EXT: begin
                        vm_wr_acc_c     = 1'b1;
                        vm_wr_acc_idx_c = dst_v;
                        if (wid_v == 6'd0) begin
                            vm_wr_acc_val_c = src_acc_v;
                        end else begin
                            vm_wr_acc_val_c = extract_bits_64(src_acc_v, 6'd0, wid_v, 1'b1);
                        end
                    end

                    PVM_TEST_MASK: begin
                        test_res_v = 1'b0;
                        case (cmode_v[1:0])
                            2'd0: test_res_v = ((src_acc_v[31:0] & imm32_v) != 32'd0);
                            2'd1: test_res_v = ((src_acc_v[15:0] & imm32_v[15:0]) == imm32_v[31:16]);
                            2'd2: begin
                                if (MUT_IGNORE_MODE) begin
                                    test_res_v = 1'b1;
                                end else begin
                                    test_res_v = ((mode_key_q & imm32_v[7:0]) == imm32_v[23:16]);
                                end
                            end
                            default: test_res_v = (src_acc_v[31:0] == imm32_v);
                        endcase
                        vm_next_pred_c = cmode_v[2] ? !test_res_v : test_res_v;
                    end

                    PVM_BRANCH_FWD: begin
                        take_br_v = 1'b0;
                        case (cmode_v[1:0])
                            2'd0:    take_br_v = 1'b1;
                            2'd1:    take_br_v = pred_q;
                            2'd2:    take_br_v = !pred_q;
                            default: take_br_v = 1'b0;
                        endcase
                        if (take_br_v) begin
                            br_tgt_v = cmode_v[3] ? {1'b0, aux8_v[5:0]} : ({1'b0, pc_q} + {1'b0, aux8_v[5:0]});
                            if (br_tgt_v >= 7'(PROG_ENTRIES)) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_UNDEF;
                            end else begin
                                vm_next_pc_c = br_tgt_v[5:0];
                            end
                        end
                    end

                    PVM_SET_FIELD: begin
                        vm_wr_field_c     = 1'b1;
                        vm_wr_field_idx_c = dst_v;
                        if (cmode_v[2]) begin
                            vm_wr_field_val_c = src_acc_v + sext32_v;
                        end else if (cmode_v[0]) begin
                            vm_wr_field_val_c = cmode_v[1] ? sext32_v : zext32_v;
                        end else begin
                            vm_wr_field_val_c = src_acc_v;
                        end
                    end

                    PVM_SET_LEN: begin
                        cand_len_v = cmode_v[0] ? {1'b0, ptr_q} : {1'b0, aux8_v[4:0]};
                        if ((cand_len_v == 6'd0) || (cand_len_v > 6'd16) ||
                            (cand_len_v > {1'b0, valid_bytes_q})) begin
                            vm_step_reject_c = 1'b1;
                            vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                        end else begin
                            vm_next_len_c = cand_len_v[4:0];
                        end
                    end

                    PVM_ACCEPT: begin
                        cand_len_v = (vm_insn_len_q != 5'd0) ? {1'b0, vm_insn_len_q} : {1'b0, ptr_q};
                        if (MUT_IGNORE_MODE) begin
                            mode_ok_v = 1'b1;
                        end else begin
                            mode_ok_v = !cmode_v[1] || ((mode_key_q & imm32_v[7:0]) == imm32_v[23:16]);
                        end

                        if (!mode_ok_v) begin
                            vm_step_reject_c = 1'b1;
                            vm_step_fault_c  = FAULT_PARSE_REJECT;
                        end else if ((cand_len_v == 6'd0) || (cand_len_v > 6'd16) ||
                                     (cand_len_v > {1'b0, valid_bytes_q})) begin
                            vm_step_reject_c = 1'b1;
                            vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                        end else begin
                            vm_step_accept_c = 1'b1;
                            vm_accept_tpl_c  = cmode_v[0] ? src_acc_v[5:0] : aux8_v[5:0];
                            vm_accept_len_c  = cand_len_v[4:0];
                        end
                    end

                    PVM_REJECT: begin
                        vm_step_reject_c = 1'b1;
                        vm_step_fault_c  = (aux8_v != 8'd0) ? aux8_v : FAULT_PARSE_REJECT;
                    end

                    default: begin
                        vm_step_reject_c = 1'b1;
                        vm_step_fault_c  = FAULT_PARSE_UNDEF;
                    end
                endcase

                // I16 bounded termination watchdog: enforce step cap unless mutant disabled
                if (!MUT_NO_STEP_CAP && !vm_step_accept_c && !vm_step_reject_c &&
                    (step_cnt_q >= STEP_LIMIT_LAST)) begin
                    vm_step_reject_c = 1'b1;
                    vm_step_fault_c  = FAULT_PARSE_STEP_LIMIT;
                end else if (!vm_step_accept_c && !vm_step_reject_c &&
                             (op_v != PVM_BRANCH_FWD) &&
                             ({1'b0, pc_q} + 7'd1 >= 7'(PROG_ENTRIES))) begin
                    vm_step_reject_c = 1'b1;
                    vm_step_fault_c  = FAULT_PARSE_UNDEF;
                end
            end
        end
    end

    // Separate SRAM write port for ParseVM program (keeps large RAM clean)
    always_ff @(posedge clk_i) begin : ff_prog_mem
        if (cfg_prog_we_i) begin
            prog_mem_q[cfg_prog_idx_i] <= cfg_prog_wdata_i;
        end
    end

    // Main resettable state & CAM registers
    always_ff @(posedge clk_i) begin : ff_parsevm
        if (!rst_n_i) begin
            cam_valid_q <= {CAM_ENTRIES{1'b0}};
            for (int unsigned i = 0; i < CAM_ENTRIES; i = i + 1) begin
                cam_mask_q[i]        <= 64'd0;
                cam_pattern_q[i]     <= 64'd0;
                cam_mode_val_q[i]    <= 8'd0;
                cam_mode_mask_q[i]   <= 8'd0;
                cam_insn_len_q[i]    <= 5'd0;
                cam_template_id_q[i] <= 6'd0;
                cam_imm_valid_q[i]   <= 1'b0;
                cam_imm_slot_q[i]    <= 2'd0;
                cam_desc_packed_q[i] <= 64'd0;
                cam_imm_val_q[i]     <= 64'd0;
            end
            prog_valid_q    <= {PROG_ENTRIES{1'b0}};
            state_q         <= ST_IDLE;
            win_bytes_q     <= 128'd0;
            valid_bytes_q   <= 5'd0;
            mode_key_q      <= 8'd0;
            pc_q            <= 6'd0;
            ptr_q           <= 5'd0;
            step_cnt_q      <= 8'd0;
            pred_q          <= 1'b0;
            vm_insn_len_q   <= 5'd0;
            for (int unsigned f = 0; f < 4; f = f + 1) begin
                acc_q[f]       <= 64'd0;
                field_q[f]     <= 64'd0;
                out_field_q[f] <= 64'd0;
            end
            accept_q        <= 1'b0;
            reject_q        <= 1'b0;
            used_cam_q      <= 1'b0;
            insn_len_q      <= 5'd0;
            template_id_q   <= 6'd0;
            fault_code_q    <= FAULT_NONE;
            cam_hit_ctr_q   <= 32'd0;
            vm_accept_ctr_q <= 32'd0;
            reject_ctr_q    <= 32'd0;
        end else begin
            // Output pulses default low every cycle
            accept_q <= 1'b0;
            reject_q <= 1'b0;

            // Config programming
            if (cfg_clear_all_i) begin
                cam_valid_q  <= {CAM_ENTRIES{1'b0}};
                prog_valid_q <= {PROG_ENTRIES{1'b0}};
            end else begin
                if (cfg_cam_we_i) begin
                    case (cfg_cam_subword_i)
                        3'd0: cam_mask_q[cfg_cam_idx_i]    <= cfg_cam_wdata_i;
                        3'd1: cam_pattern_q[cfg_cam_idx_i] <= cfg_cam_wdata_i;
                        3'd2: begin
                            cam_valid_q[cfg_cam_idx_i]       <= cfg_cam_wdata_i[0];
                            cam_mode_val_q[cfg_cam_idx_i]    <= cfg_cam_wdata_i[8:1];
                            cam_mode_mask_q[cfg_cam_idx_i]   <= cfg_cam_wdata_i[16:9];
                            cam_insn_len_q[cfg_cam_idx_i]    <= cfg_cam_wdata_i[21:17];
                            cam_template_id_q[cfg_cam_idx_i] <= cfg_cam_wdata_i[27:22];
                            cam_imm_valid_q[cfg_cam_idx_i]   <= cfg_cam_wdata_i[28];
                            cam_imm_slot_q[cfg_cam_idx_i]    <= cfg_cam_wdata_i[30:29];
                        end
                        3'd3: cam_desc_packed_q[cfg_cam_idx_i] <= cfg_cam_wdata_i;
                        3'd4: cam_imm_val_q[cfg_cam_idx_i]     <= cfg_cam_wdata_i;
                        default: ;
                    endcase
                end
                if (cfg_prog_we_i) begin
                    prog_valid_q[cfg_prog_idx_i] <= 1'b1;
                end
            end

            if (abort_i) begin
                state_q    <= ST_IDLE;
                step_cnt_q <= 8'd0;
            end else begin
                case (state_q)
                    ST_IDLE: begin
                        if (req_valid_i) begin
                            if (cam_hit_c) begin
                                accept_q       <= 1'b1;
                                used_cam_q     <= 1'b1;
                                insn_len_q     <= cam_len_c;
                                template_id_q  <= cam_tpl_c;
                                fault_code_q   <= FAULT_NONE;
                                for (int unsigned f = 0; f < 4; f = f + 1) begin
                                    out_field_q[f] <= cam_field_c[f];
                                end
                                cam_hit_ctr_q <= cam_hit_ctr_q + 32'd1;
                            end else begin
                                state_q       <= ST_VM_RUN;
                                win_bytes_q   <= bytes_i;
                                valid_bytes_q <= (valid_bytes_i > 5'd16) ? 5'd16 : valid_bytes_i;
                                mode_key_q    <= mode_key_i;
                                pc_q          <= 6'd0;
                                ptr_q         <= 5'd0;
                                step_cnt_q    <= 8'd0;
                                pred_q        <= 1'b0;
                                vm_insn_len_q <= 5'd0;
                                for (int unsigned f = 0; f < 4; f = f + 1) begin
                                    acc_q[f]   <= 64'd0;
                                    field_q[f] <= 64'd0;
                                end
                            end
                        end
                    end

                    ST_VM_RUN: begin
                        if (vm_step_accept_c) begin
                            state_q         <= ST_IDLE;
                            accept_q        <= 1'b1;
                            used_cam_q      <= 1'b0;
                            insn_len_q      <= vm_accept_len_c;
                            template_id_q   <= vm_accept_tpl_c;
                            fault_code_q    <= FAULT_NONE;
                            for (int unsigned f = 0; f < 4; f = f + 1) begin
                                out_field_q[f] <= field_q[f];
                            end
                            vm_accept_ctr_q <= vm_accept_ctr_q + 32'd1;
                            step_cnt_q      <= 8'd0;
                        end else if (vm_step_reject_c) begin
                            state_q      <= ST_IDLE;
                            reject_q     <= 1'b1;
                            used_cam_q   <= 1'b0;
                            fault_code_q <= vm_step_fault_c;
                            reject_ctr_q <= reject_ctr_q + 32'd1;
                            step_cnt_q   <= 8'd0;
                        end else begin
                            pc_q          <= vm_next_pc_c;
                            ptr_q         <= vm_next_ptr_c;
                            pred_q        <= vm_next_pred_c;
                            vm_insn_len_q <= vm_next_len_c;
                            step_cnt_q    <= step_cnt_q + 8'd1;
                            if (vm_wr_acc_c) begin
                                acc_q[vm_wr_acc_idx_c] <= vm_wr_acc_val_c;
                            end
                            if (vm_wr_field_c) begin
                                field_q[vm_wr_field_idx_c] <= vm_wr_field_val_c;
                            end
                        end
                    end

                    default: begin
                        state_q <= ST_IDLE;
                    end
                endcase
            end
        end
    end

    assign req_ready_o              = (state_q == ST_IDLE) && !abort_i;
    assign accept_o                 = accept_q;
    assign reject_o                 = reject_q;
    assign busy_o                   = (state_q != ST_IDLE);
    assign used_cam_o               = used_cam_q;
    assign insn_len_o               = insn_len_q;
    assign template_id_o            = template_id_q;
    assign field0_o                 = out_field_q[0];
    assign field1_o                 = out_field_q[1];
    assign field2_o                 = out_field_q[2];
    assign field3_o                 = out_field_q[3];
    assign fault_code_o             = fault_code_q;
    assign step_cnt_o               = step_cnt_q;
    assign vm_running_o             = (state_q == ST_VM_RUN);
    assign vm_accepted_this_cycle_o = vm_step_accept_c;
    assign o_cam_hit_ctr_o          = cam_hit_ctr_q;
    assign o_vm_accept_ctr_o        = vm_accept_ctr_q;
    assign o_reject_ctr_o           = reject_ctr_q;

endmodule : mosaic_chimera_parsevm

`default_nettype wire
