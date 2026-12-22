// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v2 Generic Programmable Frontend:
// 3-Tier Decoder: Pack-Configurable 256-Entry 1RW SRAM Primary-Opcode LUT +
// Overflow Parallel Masked-CAM + Bounded LEB128-Capable ParseVM (`mosaic_chimera_parsevm`).
//
// Properties enforced:
//   * Strictly generic (R01): zero hardcoded external ISA opcodes anywhere.
//   * Tier 1 Fast Path: Pack-configurable 256-entry synchronous 1RW `$mem_v2` SRAM
//     Primary-Opcode LUT indexed dynamically via `(bytes_i[63:0] >> lut_op_shift_q) &
//     lut_op_mask_q` (1-cycle latency, 1.0 op/cycle streaming throughput with zero CAM;
//     also supports direct 8-bit ParseVM entry-PC dispatch for variable-length opcodes).
//   * Tier 2 Overflow Path: Parameterizable loadable Parallel Masked-CAM with
//     balanced binary priority tree (lowest index wins deterministically) and
//     unreset 1RW `$mem_v2` SRAM payload storage, sharing one single 4-lane
//     bitfield extractor with Tier 1 LUT.
//   * Tier 3 Fallback Path: Bounded generic ParseVM in true synchronous 1RW
//     `$mem_v2` SRAM with ISA-agnostic bounded 7-bit-continuation varint (`LEB128`,
//     max 5B for 32b / 10B for 64b) opcode (`PVM_VARINT7`) and mandatory MAX_STEPS
//     watchdog counter guaranteeing termination (I16).
//   * Unreset clock-only bulk SRAM arrays (`slang-tidy` `[RegisterHasNoReset]` clean,
//     zero `$mod`/`$div`).
//
// Active negative-control mutants (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_NO_STEP_CAP
//   - MOSAIC_CHIMERA_MUTANT_IGNORE_MODE

`resetall
`default_nettype none
`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*m2_wbq_busy_o*"
`verilog
`endif

module mosaic_chimera_parsevm #(
    parameter int unsigned CAM_ENTRIES         = 32,
    parameter int unsigned PROG_ENTRIES        = 64,
    parameter int unsigned MAX_STEPS           = 128,
    parameter int unsigned LUT_ENTRIES         = 256,
    parameter bit          LUT_XOR_COMPACT     = 1'b0,
    // Wave 19A Anti-Bloat CAM Parameters (100% R01-clean & Pack API compatible):
    //   CAM_MATCH_W  : match/mask key width (64 default; 32 halves CAM FFs & fits 1..4B opcodes/prefixes!)
    //   CAM_SEQ_SRAM : 0 = parallel 1-cycle FF CAM; 1 = 4-way chunked 1RW `$mem_v2` SRAM CAM scanner
    //                  (eliminates all CAM key FFs & 32-way comparators with early-exit on empty/match rows!)
    parameter int unsigned CAM_MATCH_W         = 64,
    parameter bit          CAM_SEQ_SRAM        = 1'b0,
    parameter int unsigned CKPT_N              = 4,
    parameter bit          USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN = 1'b1,
    localparam int unsigned CKPT_W             = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N)
) (
    input  logic         clk_i,
    input  logic         rst_n_i,
    input  logic         cold_en_i = 1'b1,
    // R16 Cold A/B Shadow-Bank Select & Stage Scrub Controls (defaulted -> 100% standalone compat)
    input  logic         active_bank_i        = 1'b0,
    input  logic         cfg_bank_i           = 1'b0,
    input  logic         cfg_stage_scrub_i    = 1'b0,
    output logic         m2_wbq_busy_o,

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

    // Config programming ports (v0.4 CAM + ParseVM, 100% preserved)
    input  logic         cfg_clear_all_i,
    input  logic         cfg_cam_we_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [4:0]   cfg_cam_idx_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [2:0]   cfg_cam_subword_i,
    input  logic [63:0]  cfg_cam_wdata_i,

    input  logic         cfg_prog_we_i,
    input  logic [((PROG_ENTRIES <= 64) ? 6 : $clog2(PROG_ENTRIES))-1:0] cfg_prog_idx_i,
    input  logic [63:0]  cfg_prog_wdata_i,

    // Optional Tier 1 Primary-Opcode 1RW SRAM LUT config ports (defaulted to '0)
    input  logic         cfg_lut_ctrl_we_i    = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]  cfg_lut_ctrl_wdata_i = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic         cfg_lut_we_i         = 1'b0,
    input  logic [7:0]   cfg_lut_idx_i        = 8'd0,
    input  logic [1:0]   cfg_lut_subword_i    = 2'd0,
    input  logic [63:0]  cfg_lut_wdata_i      = 64'd0,
    // Wave 22B: Optional ParseVM v2 metadata packing onto field3_o when not written (default 0 -> 0 PINMISSING)
    input  logic         pvm_v2_meta_en_i     = 1'b0,
    // Generic multi-chunk streaming continuation handshake (defaulted -> 100% standalone compatible)
    input  logic         chunk_ready_i        = 1'b0,
    input  logic         chunk_ack_i          = 1'b0,
    output logic         chunk_req_o,
    output logic [4:0]   chunk_bytes_o,
    output logic         chunk_active_o,
    output logic         need_more_o,
    output logic [6:0]   total_insn_len_o,

    // Wave 25 P2 Generic Checkpointed 8-Bit Parse Micro-State & BE/Packet Fast-Path Controls
    input  logic [1:0]      ustate_mode_i        = 2'd0,
    input  logic            be_extract_en_i      = 1'b0,
    input  logic            pkt_fast_en_i        = 1'b0,
    input  logic [63:0]     req_pc_i             = 64'd0,
    input  logic            ckpt_save_i          = 1'b0,
    input  logic [CKPT_W-1:0] ckpt_save_id_i     = '0,
    input  logic            arch_commit_i        = 1'b0,
    input  logic            rollback_valid_i     = 1'b0,
    input  logic            rollback_to_arch_i   = 1'b0,
    input  logic [CKPT_W-1:0] rollback_ckpt_id_i = '0,
    input  logic            ustate_ext_we_i      = 1'b0,
    input  logic [7:0]      ustate_ext_wdata_i   = 8'd0,
    input  logic            ustate_bus_en_i      = 1'b0,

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
`ifdef MOSAIC_CHIMERA_PARSEVM_EXT_PORTS
    ,
    output logic [15:0]  pfx_flags_o,
    output logic [2:0]   pfx_cnt_o,
    output logic         sec_table_o,
    output logic [7:0]   vec_lane_hint_o,
    output logic [3:0]   guest_len_o,
    output logic [7:0]   parse_ustate_o,
    output logic [7:0]   accept_ustate_entry_o,
    output logic [7:0]   accept_ustate_exit_o,
    output logic         defer_slot_active_o,
    output logic [63:0]  defer_br_pc_o,
    output logic [63:0]  defer_tgt_pc_o
`endif
);

    localparam int unsigned CAM_ADDR_W      = (CAM_ENTRIES <= 1)  ? 1 : $clog2(CAM_ENTRIES);
    localparam int unsigned PROG_ADDR_W     = (PROG_ENTRIES <= 1) ? 1 : $clog2(PROG_ENTRIES);
    // Keep full 256-entry 1RW LUT for all architectural configs (PROG_ENTRIES >= 8);
    // scale cleanly to 4 entries for minimal formal-only instances (PROG_ENTRIES <= 4).
    localparam int unsigned EFF_LUT_ENTRIES = (PROG_ENTRIES <= 4) ? 4 : LUT_ENTRIES;
    localparam int unsigned LUT_ADDR_W      = (EFF_LUT_ENTRIES <= 1) ? 1 : $clog2(EFF_LUT_ENTRIES);
    localparam int unsigned PC_W            = (PROG_ENTRIES <= 64) ? 6 : $clog2(PROG_ENTRIES);

    // ParseVM opcodes (frozen in spec/chimera_idl.json + v2 PVM_VARINT7)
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
    // Generic bounded 7-bit-continuation varint (LEB128) decode step:
    //   cmode[0]: 0=unsigned, 1=signed; cmode[1]: 0=32b (max 5B), 1=64b (max 10B)
    //   cmode[2]: 1=strict canonical overflow check on final byte
    //   cmode[3]: 1=also write decoded value directly to field[dst]
    localparam logic [3:0] PVM_VARINT7      = 4'd10;
    // Signed 7-bit-continuation varint alias (aligned 1:1 with pack_compiler DECODE_SLEB128)
    localparam logic [3:0] PVM_VARINT7_S    = 4'd11;
    // Little-endian multi-byte peek + optional auto-consume (aligned 1:1 with PEEK_LE)
    localparam logic [3:0] PVM_PEEK_LE      = 4'd12;
    // Generic multi-byte prefix accumulator (up to 4 prefix bytes) + 128b vec lane hint (cmode[3:2]==2'b11)
    localparam logic [3:0] PVM_PREFIX_ACC   = 4'd13;
    // Generic 2-level opcode table escape dispatch
    localparam logic [3:0] PVM_SEC_DISPATCH = 4'd14;
    // Generic [hi:lo] bitfield extract, shift, OR-assemble for fixed-32b and reg-mem descriptors
    localparam logic [3:0] PVM_BITFIELD_ASM = 4'd15;

    // Fault codes (frozen in spec/chimera_idl.json)
    localparam logic [7:0] FAULT_NONE             = 8'd0;
    localparam logic [7:0] FAULT_PARSE_REJECT     = 8'd1;
    localparam logic [7:0] FAULT_PARSE_STEP_LIMIT = 8'd2;
    localparam logic [7:0] FAULT_PARSE_TRUNCATED  = 8'd3;
    localparam logic [7:0] FAULT_PARSE_UNDEF      = 8'd4;

    localparam int unsigned NBANKS          = COLD_SHADOW_BANK_EN ? 2 : 1;
    localparam int unsigned BANK_IDX_W      = (NBANKS <= 1) ? 1 : $clog2(NBANKS);

    localparam logic [2:0] ST_IDLE        = 3'd0;
    localparam logic [2:0] ST_VM_RUN      = 3'd1;
    localparam logic [2:0] ST_LUT_EVAL    = 3'd2;
    localparam logic [2:0] ST_CAM_DEFER   = 3'd3;
    localparam logic [2:0] ST_CAM_SCAN    = 3'd4;
    localparam logic [2:0] ST_VM_WAIT_WIN = 3'd5;

    localparam logic [6:0] MAX_STREAM_BYTES = 7'd64;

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

    // Generic 128-bit bitfield extraction (single shift + MSB mask identity, 0 $mod/$div)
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
        logic [63:0]  msb_mask;
        logic [63:0]  raw64;
        logic         sign_bit;
        begin
            if (width_in == 6'd0) begin
                extract_bits_128 = 64'd0;
            end else begin
                shifted  = win_in >> off_in;
                mask64   = (64'd1 << width_in) - 64'd1;
                raw64    = shifted[63:0] & mask64;
                msb_mask = mask64 ^ {1'b0, mask64[63:1]};
                sign_bit = |(raw64 & msb_mask);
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
            wide_in         = {64'd0, val_in};
            extract_bits_64 = extract_bits_128(wide_in, {1'b0, off_in}, width_in, sign_ext_in);
        end
    endfunction

    // Generic big-endian byte-reversal helper for 1..8B extracted slices (P2 `be_extract_en_i`)
    function automatic logic [63:0] reverse_be_bytes(
        input logic [63:0] le_in,
        input logic [4:0]  nbytes_in,
        input logic        sign_ext_in
    );
        logic [63:0] rev_v;
        logic        sgn_v;
        begin
            case (nbytes_in)
                5'd1: begin
                    rev_v = {56'd0, le_in[7:0]};
                    sgn_v = le_in[7];
                    if (sign_ext_in && sgn_v) rev_v[63:8] = {56{1'b1}};
                end
                5'd2: begin
                    rev_v = {48'd0, le_in[7:0], le_in[15:8]};
                    sgn_v = le_in[7];
                    if (sign_ext_in && sgn_v) rev_v[63:16] = {48{1'b1}};
                end
                5'd3: begin
                    rev_v = {40'd0, le_in[7:0], le_in[15:8], le_in[23:16]};
                    sgn_v = le_in[7];
                    if (sign_ext_in && sgn_v) rev_v[63:24] = {40{1'b1}};
                end
                5'd4: begin
                    rev_v = {32'd0, le_in[7:0], le_in[15:8], le_in[23:16], le_in[31:24]};
                    sgn_v = le_in[7];
                    if (sign_ext_in && sgn_v) rev_v[63:32] = {32{1'b1}};
                end
                default: begin
                    rev_v = {le_in[7:0], le_in[15:8], le_in[23:16], le_in[31:24],
                             le_in[39:32], le_in[47:40], le_in[55:48], le_in[63:56]};
                end
            endcase
            reverse_be_bytes = rev_v;
        end
    endfunction

    // Generic predicate-mask shift step for `ustate_mode_i == 2'd1` / `USTATE_SHIFT`
    function automatic logic [7:0] shift_ustate_pred(
        /* verilator lint_off UNUSEDSIGNAL */
        input logic [7:0] us_in
        /* verilator lint_on UNUSEDSIGNAL */
    );
        begin
            if (us_in[2:0] == 3'b000) begin
                shift_ustate_pred = 8'd0;
            end else begin
                shift_ustate_pred = {us_in[7:5], us_in[3:0], 1'b0};
            end
        end
    endfunction

    // -------------------------------------------------------------------------
    // Resettable Control, Per-Bank Valid Vectors, Runtime State & Output Registers
    // (Packed register banks avoid fake multi-port `$mem_v2` inference)
    // -------------------------------------------------------------------------
    logic [BANK_IDX_W-1:0]      act_b_c;
    logic [BANK_IDX_W-1:0]      cfg_b_c;
    assign act_b_c = COLD_SHADOW_BANK_EN ? BANK_IDX_W'(active_bank_i) : {BANK_IDX_W{1'b0}};
    assign cfg_b_c = COLD_SHADOW_BANK_EN ? BANK_IDX_W'(cfg_bank_i)    : {BANK_IDX_W{1'b0}};

    logic [EFF_LUT_ENTRIES-1:0] b_lut_valid_q     [0:NBANKS-1];
    logic                       b_lut_en_q        [0:NBANKS-1];
    logic [5:0]                 b_lut_op_shift_q  [0:NBANKS-1];
    logic [7:0]                 b_lut_op_mask_q   [0:NBANKS-1];
    logic [7:0]                 b_lut_mode_val_q  [0:NBANKS-1];
    logic [7:0]                 b_lut_mode_mask_q [0:NBANKS-1];
    logic [CAM_ENTRIES-1:0]     b_cam_valid_q     [0:NBANKS-1];
    logic [CAM_ENTRIES-1:0]     b_cam_to_vm_vec_q [0:NBANKS-1];
    logic [PROG_ENTRIES-1:0]    b_prog_valid_q    [0:NBANKS-1];

    logic [EFF_LUT_ENTRIES-1:0] lut_valid_q;
    logic                       lut_en_q;
    logic [5:0]                 lut_op_shift_q;
    logic [7:0]                 lut_op_mask_q;
    logic [7:0]                 lut_mode_val_q;
    logic [7:0]                 lut_mode_mask_q;
    logic [CAM_ENTRIES-1:0]     cam_valid_q;
    logic [CAM_ENTRIES-1:0]     cam_to_vm_vec_q;
    logic [PROG_ENTRIES-1:0]    prog_valid_q;

    assign lut_valid_q     = b_lut_valid_q[act_b_c];
    assign lut_en_q        = b_lut_en_q[act_b_c];
    assign lut_op_shift_q  = b_lut_op_shift_q[act_b_c];
    assign lut_op_mask_q   = b_lut_op_mask_q[act_b_c];
    assign lut_mode_val_q  = b_lut_mode_val_q[act_b_c];
    assign lut_mode_mask_q = b_lut_mode_mask_q[act_b_c];
    assign cam_valid_q     = b_cam_valid_q[act_b_c];
    assign cam_to_vm_vec_q = b_cam_to_vm_vec_q[act_b_c];
    assign prog_valid_q    = b_prog_valid_q[act_b_c];

    // ParseVM & fast-path runtime state
    logic [2:0]                state_q;
    logic [127:0]              win_bytes_q;
    logic [4:0]                valid_bytes_q;
    logic [7:0]                mode_key_q;
    logic [PC_W-1:0]           pc_q;
    logic [4:0]                ptr_q;
    logic [7:0]                step_cnt_q;
    logic                      pred_q;
    logic [4:0]                vm_insn_len_q;
    logic                      varint_active_q;
    logic [3:0]                varint_cnt_q;
    logic [4:0]                cam_defer_len_q;
    logic                      cam_defer_to_vm_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [CAM_ADDR_W-1:0]     cam_defer_idx_q;
    logic [2:0]                cam_scan_ph_q;
    logic [CAM_ADDR_W-1:0]     cam_scan_idx_q;
    logic [CAM_ENTRIES-1:0]    cam_scan_rem_q;
    logic [CAM_MATCH_W-1:0]    cam_scan_mask_q;
    logic [CAM_MATCH_W-1:0]    cam_scan_pat_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0][63:0]          acc_q;
    logic [3:0][63:0]          field_q;
    // Wave 22B ParseVM v2 prefix accumulator, 2-level escape, and 128b vec lane hint state
    logic [15:0]               pfx_flags_q;
    logic [2:0]                pfx_cnt_q;
    logic [7:0]                vec_lane_hint_q;
    logic                      vm_field3_wr_q;
    logic                      vec_scan_active_q;
    logic [6:0]                stream_bytes_q;
    logic                      chunk_req_q;
    logic [4:0]                chunk_bytes_q;
    logic                      wait_more_q;
    logic [6:0]                out_total_len_q;
    logic                      cam_scan_trunc_q;

    // Registered output pulse state (CAM & ParseVM)
    logic                  accept_q;
    logic                  reject_q;
    logic                  used_cam_q;
    logic [4:0]            insn_len_q;
    logic [5:0]            template_id_q;
    logic [3:0][63:0]      out_field_q;
    logic [7:0]            fault_code_q;
    logic [15:0]           out_pfx_flags_q;
    logic [2:0]            out_pfx_cnt_q;
    logic [7:0]            out_vec_lane_hint_q;
    logic                  out_field3_wr_q;

    logic [31:0]           cam_hit_ctr_q;
    logic [31:0]           vm_accept_ctr_q;
    logic [31:0]           reject_ctr_q;

    // Wave 25 P2 Unified 8-bit Checkpointed `parse_ustate_q` & Deferred-Branch Slot State
    logic [7:0]                parse_ustate_q;
    logic [7:0]                arch_ustate_q;
    logic [CKPT_N-1:0][7:0]    ckpt_ustate_q;
    logic [7:0]                cur_entry_ustate_q;
    logic [7:0]                vm_ustate_q;
    logic                      vm_wrote_ustate_q;
    logic [63:0]               req_pc_q;
    logic                      defer_active_q;
    logic [63:0]               defer_br_pc_q;
    logic [63:0]               defer_tgt_pc_q;
    logic [7:0]                out_entry_ustate_q;
    logic [7:0]                out_exit_ustate_q;
    logic                      out_defer_slot_q;
    logic [63:0]               out_defer_br_pc_q;
    logic [63:0]               out_defer_tgt_pc_q;

    // -------------------------------------------------------------------------
    // Tier 1: Pack-Configurable 256-Entry Synchronous 1RW `$mem_v2` Opcode LUT
    //   Subword 0: [0]=valid, [5:1]=insn_len, [11:6]=tpl_id, [12]=to_vm,
    //              [20:13]=vm_pc (8b for up to 256-entry ParseVM),
    //              [21]=imm_valid, [23:22]=imm_slot
    //   Subword 1: 4 x 16b bitfield extraction descriptors (same format as CAM)
    //   Subword 2: 64b immediate value injected at imm_slot when imm_valid==1
    // -------------------------------------------------------------------------
    logic [22:0] lut_meta_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0]  lut_meta_ext_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [63:0] lut_desc_q;
    logic [63:0] lut_imm_q;
    logic [63:0] prog_rdata_q;

    // Wave 18B XOR-1: Lossless Split Low-32b + 8-Entry High-32b LUT Immediate Palette
    // (`LUT_XOR_COMPACT=1`): supports 256/256 unique 32-bit `sw2` metadata words with
    // ZERO palette overflow while compressing `lut_imm_mem_q` (256x64b = 2.00 KiB ->
    // 256x35b = 1.09 KiB + 8x32b hi-palette = -45.3% SRAM, 0 extra cycles!).
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0][31:0] lut_hi_pal_w;
    logic [3:0]       cfg_lut_hi_idx_c;
    /* verilator lint_on UNUSEDSIGNAL */

    if (LUT_XOR_COMPACT) begin : g_lut_imm_pal_on
        logic [7:0][31:0] lut_hi_pal_q     [0:NBANKS-1];
        logic [3:0]       lut_hi_pal_cnt_q [0:NBANKS-1];
        logic             cfg_lut_hi_new_c;

        assign lut_hi_pal_w = lut_hi_pal_q[act_b_c];

        always_comb begin : comb_lut_imm_pal
            logic found_v;
            cfg_lut_hi_idx_c = 4'd0;
            cfg_lut_hi_new_c = 1'b0;
            found_v          = 1'b0;
            if (cfg_lut_wdata_i[63:32] != 32'd0) begin
                for (int unsigned pi = 0; pi < 8; pi = pi + 1) begin
                    if (!found_v && (4'(pi) < lut_hi_pal_cnt_q[cfg_b_c]) &&
                        (lut_hi_pal_q[cfg_b_c][pi] == cfg_lut_wdata_i[63:32])) begin
                        cfg_lut_hi_idx_c = 4'(pi) + 4'd1;
                        found_v          = 1'b1;
                    end
                end
                if (!found_v && (lut_hi_pal_cnt_q[cfg_b_c] < 4'd8)) begin
                    cfg_lut_hi_idx_c = lut_hi_pal_cnt_q[cfg_b_c] + 4'd1;
                    cfg_lut_hi_new_c = 1'b1;
                end
            end
        end

        always_ff @(posedge clk_i) begin : ff_lut_imm_pal_ctrl
            if (!rst_n_i) begin
                for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                    lut_hi_pal_cnt_q[bi] <= 4'd0;
                end
            end else if (cold_en_i) begin
                if (cfg_clear_all_i) begin
                    for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                        lut_hi_pal_cnt_q[bi] <= 4'd0;
                    end
                end else begin
                    if (cfg_stage_scrub_i) begin
                        lut_hi_pal_cnt_q[cfg_b_c] <= 4'd0;
                    end
                    if (cfg_lut_we_i && (cfg_lut_subword_i == 2'd2)) begin
                        if (cfg_stage_scrub_i) begin
                            if (cfg_lut_wdata_i[63:32] != 32'd0) begin
                                lut_hi_pal_q[cfg_b_c][3'd0] <= cfg_lut_wdata_i[63:32];
                                lut_hi_pal_cnt_q[cfg_b_c]   <= 4'd1;
                            end
                        end else if (cfg_lut_hi_new_c) begin
                            lut_hi_pal_q[cfg_b_c][lut_hi_pal_cnt_q[cfg_b_c][2:0]] <= cfg_lut_wdata_i[63:32];
                            lut_hi_pal_cnt_q[cfg_b_c]                             <= lut_hi_pal_cnt_q[cfg_b_c] + 4'd1;
                        end
                    end
                end
            end
        end
    end else begin : g_lut_imm_pal_off
        assign lut_hi_pal_w     = '0;
        assign cfg_lut_hi_idx_c = 4'd0;
    end

    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0]           lut_shifted_c;
    logic [11:0]           lut_vm_pc_c;
    logic [LUT_ADDR_W-1:0] lut_sram_addr_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [7:0]            lut_idx_c;
    logic                  lut_mode_ok_c;
    logic                  lut_op_trunc_c;
    logic                  lut_req_hit_c;
    logic                  lut_sram_re_c;
    logic                  req_accept_c;

    logic [4:0]            lut_len_c;
    logic [5:0]            lut_tpl_c;
    logic                  lut_to_vm_c;
    logic                  lut_imm_en_c;
    logic [1:0]            lut_imm_sl_c;
    logic                  lut_bytes_ok_c;
    logic                  lut_eval_accept_c;
    logic                  lut_eval_reject_c;
    logic                  lut_eval_to_vm_c;
    logic                  cam_defer_accept_c;
    logic                  cam_defer_to_vm_c;

    logic [7:0]            req_entry_ustate_c;
    logic [7:0]            eff_accept_exit_ustate_c;
    logic                  hdr_state_byp_c;

    assign req_entry_ustate_c = (lut_eval_accept_c || cam_defer_accept_c)
                              ? eff_accept_exit_ustate_c
                              : parse_ustate_q;
    // P2 packet-header state bypass (`pkt_fast_en_i=1, ustate_mode_i=3`): when `ustate != 0`,
    // enter the ParseVM header-graph dispatcher (`PC=0`) directly for all 256 first-octet values.
    assign hdr_state_byp_c = pkt_fast_en_i && (ustate_mode_i == 2'd3) && (req_entry_ustate_c != 8'd0);

    assign lut_shifted_c  = bytes_i[63:0] >> lut_op_shift_q;
    assign lut_idx_c      = lut_shifted_c[7:0] & lut_op_mask_q;
    assign lut_mode_ok_c  = MUT_IGNORE_MODE
                          ? 1'b1
                          : ((mode_key_i & lut_mode_mask_q) == lut_mode_val_q);
    assign lut_op_trunc_c = lut_en_q && lut_mode_ok_c && !hdr_state_byp_c &&
                            ({1'b0, valid_bytes_i} <= {3'b000, lut_op_shift_q[5:3]});
    assign lut_req_hit_c  = lut_en_q && lut_mode_ok_c && !hdr_state_byp_c && !lut_op_trunc_c &&
                            lut_valid_q[lut_idx_c[LUT_ADDR_W-1:0]];

    assign lut_len_c    = lut_meta_q[4:0];
    assign lut_tpl_c    = lut_meta_q[10:5];
    assign lut_to_vm_c  = lut_meta_q[11];
    assign lut_vm_pc_c  = {lut_meta_ext_q, lut_meta_q[19:12]};
    assign lut_imm_en_c = lut_meta_q[20];
    assign lut_imm_sl_c = lut_meta_q[22:21];

    assign lut_bytes_ok_c     = (lut_len_c != 5'd0) &&
                                (lut_len_c <= 5'd16) &&
                                (valid_bytes_q >= lut_len_c);
    assign lut_eval_accept_c  = (state_q == ST_LUT_EVAL) && !abort_i && !lut_to_vm_c && lut_bytes_ok_c;
    assign lut_eval_reject_c  = (state_q == ST_LUT_EVAL) && !abort_i && !lut_bytes_ok_c;
    assign lut_eval_to_vm_c   = (state_q == ST_LUT_EVAL) && !abort_i && lut_to_vm_c && lut_bytes_ok_c;
    assign cam_defer_accept_c = (state_q == ST_CAM_DEFER) && !abort_i && !cam_defer_to_vm_q;
    assign cam_defer_to_vm_c  = (state_q == ST_CAM_DEFER) && !abort_i && cam_defer_to_vm_q;

    assign req_accept_c    = req_valid_i && !abort_i &&
                             ((state_q == ST_IDLE) ||
                              ((state_q == ST_LUT_EVAL) && !lut_to_vm_c) ||
                              ((state_q == ST_CAM_DEFER) && !cam_defer_to_vm_q));
    assign lut_sram_re_c   = req_accept_c && lut_req_hit_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [PROG_ADDR_W-1:0]  prog_rd_addr_c;
    logic [PROG_ADDR_W-1:0]  prog_sram_addr_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                    prog_sram_re_c;
    assign lut_sram_addr_c = cfg_lut_we_i ? cfg_lut_idx_i[LUT_ADDR_W-1:0] : lut_idx_c[LUT_ADDR_W-1:0];

    if (USE_ICS55_HARD_SRAM && (EFF_LUT_ENTRIES == 256) &&
        ((PROG_ENTRIES == 256) || (PROG_ENTRIES == 1024)) && LUT_XOR_COMPACT) begin : g_ics55_pvm_sram
        logic [63:0]         b_prog_rdata_w   [0:NBANKS-1];
        logic [22:0]         b_lut_meta_w     [0:NBANKS-1];
        logic [3:0]          b_lut_meta_ext_w [0:NBANKS-1];
        logic [63:0]         b_lut_desc_w     [0:NBANKS-1];
        logic [35:0]         b_lut_imm_cmp_w  [0:NBANKS-1];
        logic [NBANKS-1:0]   b_m2_wbq_busy_w;
        logic [35:0]         lut_imm_cmp_w;
        logic [31:0]         lut_imm_hi_c;

        for (genvar gb = 0; gb < NBANKS; gb = gb + 1) begin : g_pvm_bank
            logic                   gb_is_act_c, gb_is_cfg_c;
            logic                   gb_prog_we_c, gb_prog_re_c;
            logic [PROG_ADDR_W-1:0] gb_prog_addr_c;
            logic                   gb_lut_we_any_c, gb_lut_re_c;
            logic [7:0]             gb_lut_addr_c;
            logic                   gb_clear_c;

            assign gb_is_act_c     = (BANK_IDX_W'(gb) == act_b_c);
            assign gb_is_cfg_c     = (BANK_IDX_W'(gb) == cfg_b_c);
            assign gb_prog_we_c    = gb_is_cfg_c && cfg_prog_we_i;
            assign gb_prog_re_c    = gb_is_act_c && prog_sram_re_c && !gb_prog_we_c;
            assign gb_prog_addr_c  = gb_prog_we_c ? cfg_prog_idx_i[PROG_ADDR_W-1:0] : prog_rd_addr_c;
            assign gb_lut_we_any_c = gb_is_cfg_c && cfg_lut_we_i;
            assign gb_lut_re_c     = gb_is_act_c && lut_sram_re_c && !gb_lut_we_any_c;
            assign gb_lut_addr_c   = gb_lut_we_any_c ? cfg_lut_idx_i[7:0] : lut_idx_c[7:0];
            assign gb_clear_c      = cfg_clear_all_i || (cfg_stage_scrub_i && gb_is_cfg_c);

            w4_chimera_pvm_sram_ics55 #(
                .PROG_ENTRIES (PROG_ENTRIES)
            ) u_pvm_sram_ics55 (
                .clk_i                (clk_i),
                .rst_ni               (rst_n_i),
                .clear_all_i          (cold_en_i && gb_clear_c),
                .prog_re_i            (cold_en_i && gb_prog_re_c),
                .prog_we_i            (cold_en_i && gb_prog_we_c),
                .prog_addr_i          (gb_prog_addr_c),
                .prog_wdata_i         (cfg_prog_wdata_i),
                .prog_rdata_o         (b_prog_rdata_w[gb]),
                .lut_re_i             (cold_en_i && gb_lut_re_c),
                .lut_addr_i           (gb_lut_addr_c),
                .lut_meta_we_i        (cold_en_i && gb_lut_we_any_c && (cfg_lut_subword_i == 2'd0)),
                .lut_meta_wdata_i     (cfg_lut_wdata_i[23:1]),
                .lut_meta_rdata_o     (b_lut_meta_w[gb]),
                .lut_meta_ext_wdata_i (cfg_lut_wdata_i[27:24]),
                .lut_meta_ext_rdata_o (b_lut_meta_ext_w[gb]),
                .lut_desc_we_i        (cold_en_i && gb_lut_we_any_c && (cfg_lut_subword_i == 2'd1)),
                .lut_desc_wdata_i     (cfg_lut_wdata_i),
                .lut_desc_rdata_o     (b_lut_desc_w[gb]),
                .lut_imm_we_i         (cold_en_i && gb_lut_we_any_c && (cfg_lut_subword_i == 2'd2)),
                .lut_imm_wdata_i      ({cfg_lut_hi_idx_c, cfg_lut_wdata_i[31:0]}),
                .lut_imm_rdata_o      (b_lut_imm_cmp_w[gb]),
                .m2_wbq_busy_o        (b_m2_wbq_busy_w[gb])
            );
        end

        assign m2_wbq_busy_o = |b_m2_wbq_busy_w;
        assign prog_rdata_q  = b_prog_rdata_w[act_b_c];
        assign lut_meta_q    = b_lut_meta_w[act_b_c];
        assign lut_meta_ext_q= b_lut_meta_ext_w[act_b_c];
        assign lut_desc_q    = b_lut_desc_w[act_b_c];
        assign lut_imm_cmp_w = b_lut_imm_cmp_w[act_b_c];
        assign lut_imm_hi_c  = (lut_imm_cmp_w[35:32] == 4'd0)
                               ? 32'd0
                               : lut_hi_pal_w[3'(lut_imm_cmp_w[35:32] - 4'd1)];
        assign lut_imm_q     = {lut_imm_hi_c, lut_imm_cmp_w[31:0]};
    end else begin : g_behav_pvm_sram
        logic [22:0] b_lut_meta_q     [0:NBANKS-1];
        logic [3:0]  b_lut_meta_ext_q [0:NBANKS-1];
        logic [63:0] b_lut_desc_q     [0:NBANKS-1];
        logic [63:0] b_lut_imm_q      [0:NBANKS-1];
        logic [63:0] b_prog_rdata_q   [0:NBANKS-1];

        assign m2_wbq_busy_o = 1'b0;

        for (genvar gb = 0; gb < NBANKS; gb = gb + 1) begin : g_behav_pvm_bank
            (* ram_style = "block" *) logic [22:0] lut_meta_mem_q     [0:EFF_LUT_ENTRIES-1];
            (* ram_style = "block" *) logic [3:0]  lut_meta_ext_mem_q [0:EFF_LUT_ENTRIES-1];
            (* ram_style = "block" *) logic [63:0] lut_desc_mem_q     [0:EFF_LUT_ENTRIES-1];
            (* ram_style = "block" *) logic [63:0] prog_mem_q         [0:PROG_ENTRIES-1];
            logic                  gb_is_act_c, gb_is_cfg_c;
            logic                  gb_lut_we_c, gb_lut_re_c;
            logic [LUT_ADDR_W-1:0] gb_lut_addr_c;
            logic                  gb_prog_we_c, gb_prog_re_c;
            logic [PROG_ADDR_W-1:0] gb_prog_addr_c;

            assign gb_is_act_c    = (BANK_IDX_W'(gb) == act_b_c);
            assign gb_is_cfg_c    = (BANK_IDX_W'(gb) == cfg_b_c);
            assign gb_lut_we_c    = gb_is_cfg_c && cfg_lut_we_i;
            assign gb_lut_re_c    = gb_is_act_c && lut_sram_re_c && !gb_lut_we_c;
            assign gb_lut_addr_c  = gb_lut_we_c ? cfg_lut_idx_i[LUT_ADDR_W-1:0] : lut_idx_c[LUT_ADDR_W-1:0];
            assign gb_prog_we_c   = gb_is_cfg_c && cfg_prog_we_i;
            assign gb_prog_re_c   = gb_is_act_c && prog_sram_re_c && !gb_prog_we_c;
            assign gb_prog_addr_c = gb_prog_we_c ? cfg_prog_idx_i[PROG_ADDR_W-1:0] : prog_rd_addr_c;

            always_ff @(posedge clk_i) begin : ff_lut_meta_sram
                if (cold_en_i && gb_lut_we_c && (cfg_lut_subword_i == 2'd0)) begin
                    lut_meta_mem_q[gb_lut_addr_c]     <= cfg_lut_wdata_i[23:1];
                    lut_meta_ext_mem_q[gb_lut_addr_c] <= cfg_lut_wdata_i[27:24];
                end else if (cold_en_i && gb_lut_re_c) begin
                    b_lut_meta_q[gb]     <= lut_meta_mem_q[gb_lut_addr_c];
                    b_lut_meta_ext_q[gb] <= lut_meta_ext_mem_q[gb_lut_addr_c];
                end
            end

            always_ff @(posedge clk_i) begin : ff_lut_desc_sram
                if (cold_en_i && gb_lut_we_c && (cfg_lut_subword_i == 2'd1)) begin
                    lut_desc_mem_q[gb_lut_addr_c] <= cfg_lut_wdata_i;
                end else if (cold_en_i && gb_lut_re_c) begin
                    b_lut_desc_q[gb] <= lut_desc_mem_q[gb_lut_addr_c];
                end
            end

            always_ff @(posedge clk_i) begin : ff_prog_sram
                if (cold_en_i && gb_prog_we_c) begin
                    prog_mem_q[gb_prog_addr_c] <= cfg_prog_wdata_i;
                end else if (cold_en_i && gb_prog_re_c) begin
                    b_prog_rdata_q[gb] <= prog_mem_q[gb_prog_addr_c];
                end
            end

            if (!LUT_XOR_COMPACT) begin : g_lut_imm_full64
                (* ram_style = "block" *) logic [63:0] lut_imm_mem_q [0:EFF_LUT_ENTRIES-1];
                always_ff @(posedge clk_i) begin : ff_lut_imm_sram
                    if (cold_en_i && gb_lut_we_c && (cfg_lut_subword_i == 2'd2)) begin
                        lut_imm_mem_q[gb_lut_addr_c] <= cfg_lut_wdata_i;
                    end else if (cold_en_i && gb_lut_re_c) begin
                        b_lut_imm_q[gb] <= lut_imm_mem_q[gb_lut_addr_c];
                    end
                end
            end else begin : g_lut_imm_pal4
                (* ram_style = "block" *) logic [35:0] lut_imm_cmp_mem_q [0:EFF_LUT_ENTRIES-1];
                logic [35:0] lut_imm_cmp_q;
                logic [31:0] lut_imm_hi_c;
                always_ff @(posedge clk_i) begin : ff_lut_imm_sram_cmp
                    if (cold_en_i && gb_lut_we_c && (cfg_lut_subword_i == 2'd2)) begin
                        lut_imm_cmp_mem_q[gb_lut_addr_c] <= {cfg_lut_hi_idx_c, cfg_lut_wdata_i[31:0]};
                    end else if (cold_en_i && gb_lut_re_c) begin
                        lut_imm_cmp_q <= lut_imm_cmp_mem_q[gb_lut_addr_c];
                    end
                end
                assign lut_imm_hi_c    = (lut_imm_cmp_q[35:32] == 4'd0)
                                         ? 32'd0
                                         : lut_hi_pal_w[3'(lut_imm_cmp_q[35:32] - 4'd1)];
                assign b_lut_imm_q[gb] = {lut_imm_hi_c, lut_imm_cmp_q[31:0]};
            end
        end

        assign lut_meta_q     = b_lut_meta_q[act_b_c];
        assign lut_meta_ext_q = b_lut_meta_ext_q[act_b_c];
        assign lut_desc_q     = b_lut_desc_q[act_b_c];
        assign lut_imm_q      = b_lut_imm_q[act_b_c];
        assign prog_rdata_q   = b_prog_rdata_q[act_b_c];
    end

    // -------------------------------------------------------------------------
    // Tier 2: Overflow Masked-CAM (Parallel FF Mode vs. Unified 256x64 1RW SRAM)
    // -------------------------------------------------------------------------
    logic                  cam_hit_c;
    logic                  cam_partial_trunc_c;
    logic [CAM_ADDR_W-1:0] cam_win_idx_c;
    logic [16:0]           cam_meta_rd_c;
    logic [63:0]           cam_desc_rd_c;
    logic [63:0]           cam_imm_rd_c;
    logic [4:0]            cam_len_c;
    logic [5:0]            cam_tpl_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0]            cam_vm_pc_c;
    logic                  cam_scan_hit_c;
    logic                  cam_scan_part_trunc_c;
    logic [CAM_ADDR_W-1:0] cam_scan_first_idx_c;
    logic [CAM_ADDR_W-1:0] cam_scan_next_idx_c;
    logic [4:0]            cam_scan_win_len_c;
    logic                  cam_scan_more_c;
    logic [63:0]           cam_seq_rdata_w;
    /* verilator lint_on UNUSEDSIGNAL */

    if (!CAM_SEQ_SRAM) begin : g_cam_parallel
        logic [16:0]                        b_cam_meta_rd_w [0:NBANKS-1];
        logic [63:0]                        b_cam_desc_rd_w [0:NBANKS-1];
        logic [63:0]                        b_cam_imm_rd_w  [0:NBANKS-1];
        logic [CAM_ENTRIES*CAM_MATCH_W-1:0] b_cam_mask_q    [0:NBANKS-1];
        logic [CAM_ENTRIES*CAM_MATCH_W-1:0] b_cam_pattern_q [0:NBANKS-1];
        logic [CAM_ENTRIES*8-1:0]           b_cam_mode_val_q[0:NBANKS-1];
        logic [CAM_ENTRIES*8-1:0]           b_cam_mode_msk_q[0:NBANKS-1];
        logic [CAM_ENTRIES*5-1:0]           b_cam_insn_len_q[0:NBANKS-1];
        logic [CAM_ADDR_W-1:0]              cam_rd_idx_c;
        // Read-only active-bank hierarchical aliases for formal invariant compatibility
        /* verilator lint_off UNUSEDSIGNAL */
        logic [CAM_ENTRIES*CAM_MATCH_W-1:0] cam_mask_q;
        logic [CAM_ENTRIES*CAM_MATCH_W-1:0] cam_pattern_q;
        logic [CAM_ENTRIES*8-1:0]           cam_mode_val_q;
        logic [CAM_ENTRIES*8-1:0]           cam_mode_mask_q;
        logic [CAM_ENTRIES*5-1:0]           cam_insn_len_q;
        assign cam_mask_q      = b_cam_mask_q[act_b_c];
        assign cam_pattern_q   = b_cam_pattern_q[act_b_c];
        assign cam_mode_val_q  = b_cam_mode_val_q[act_b_c];
        assign cam_mode_mask_q = b_cam_mode_msk_q[act_b_c];
        assign cam_insn_len_q  = b_cam_insn_len_q[act_b_c];
        /* verilator lint_on UNUSEDSIGNAL */

        assign cam_rd_idx_c = (state_q == ST_CAM_DEFER) ? cam_defer_idx_q : cam_win_idx_c;

        for (genvar gb = 0; gb < NBANKS; gb = gb + 1) begin : g_cam_par_bank
            (* ram_style = "block" *) logic [16:0] cam_meta_mem_q [0:CAM_ENTRIES-1];
            (* ram_style = "block" *) logic [63:0] cam_desc_mem_q [0:CAM_ENTRIES-1];
            (* ram_style = "block" *) logic [63:0] cam_imm_mem_q  [0:CAM_ENTRIES-1];
            logic                  gb_is_cfg_c;
            logic                  gb_cam_we_c;
            logic [CAM_ADDR_W-1:0] gb_cam_addr_c;

            assign gb_is_cfg_c   = (BANK_IDX_W'(gb) == cfg_b_c);
            assign gb_cam_we_c   = gb_is_cfg_c && cfg_cam_we_i;
            assign gb_cam_addr_c = gb_cam_we_c ? cfg_cam_idx_i[CAM_ADDR_W-1:0] : cam_rd_idx_c;

            always_ff @(posedge clk_i) begin : ff_cam_pay_sram
                if (cold_en_i && gb_cam_we_c) begin
                    case (cfg_cam_subword_i)
                        3'd2: cam_meta_mem_q[gb_cam_addr_c] <= {
                            cfg_cam_wdata_i[39:32],
                            cfg_cam_wdata_i[27:22],
                            cfg_cam_wdata_i[28],
                            cfg_cam_wdata_i[30:29]
                        };
                        3'd3: cam_desc_mem_q[gb_cam_addr_c] <= cfg_cam_wdata_i;
                        3'd4: cam_imm_mem_q[gb_cam_addr_c]  <= cfg_cam_wdata_i;
                        default: ;
                    endcase
                end
            end
            assign b_cam_meta_rd_w[gb] = cam_meta_mem_q[gb_cam_addr_c];
            assign b_cam_desc_rd_w[gb] = cam_desc_mem_q[gb_cam_addr_c];
            assign b_cam_imm_rd_w[gb]  = cam_imm_mem_q[gb_cam_addr_c];

            always_ff @(posedge clk_i) begin : ff_cam_keys_unreset
                if (cold_en_i && gb_cam_we_c) begin
                    for (int unsigned i = 0; i < CAM_ENTRIES; i = i + 1) begin
                        if (cfg_cam_idx_i[CAM_ADDR_W-1:0] == CAM_ADDR_W'(i)) begin
                            case (cfg_cam_subword_i)
                                3'd0: b_cam_mask_q[gb][i*CAM_MATCH_W +: CAM_MATCH_W]    <= cfg_cam_wdata_i[CAM_MATCH_W-1:0];
                                3'd1: b_cam_pattern_q[gb][i*CAM_MATCH_W +: CAM_MATCH_W] <= cfg_cam_wdata_i[CAM_MATCH_W-1:0];
                                3'd2: begin
                                    b_cam_mode_val_q[gb][i*8 +: 8] <= cfg_cam_wdata_i[8:1];
                                    b_cam_mode_msk_q[gb][i*8 +: 8] <= cfg_cam_wdata_i[16:9];
                                    b_cam_insn_len_q[gb][i*5 +: 5] <= cfg_cam_wdata_i[21:17];
                                end
                                default: ;
                            endcase
                        end
                    end
                end
            end
        end

        assign cam_meta_rd_c = b_cam_meta_rd_w[act_b_c];
        assign cam_desc_rd_c = b_cam_desc_rd_w[act_b_c];
        assign cam_imm_rd_c  = b_cam_imm_rd_w[act_b_c];

        // Parallel match + balanced 5-level binary priority tree
        always_comb begin : comb_cam_match
            logic [31:0] m32_v;
            logic [15:0] l1_v;
            logic        l1_i [0:15];
            logic [7:0]  l2_v;
            logic [1:0]  l2_i [0:7];
            logic [3:0]  l3_v;
            logic [2:0]  l3_i [0:3];
            logic [1:0]  l4_v;
            logic [3:0]  l4_i [0:1];
            logic        found_v;
            /* verilator lint_off UNUSEDSIGNAL */
            logic [4:0]  win5_v;
            /* verilator lint_on UNUSEDSIGNAL */
            logic        bytes_ok_v;
            logic        mode_ok_v;
            logic        pat_ok_v;
            logic        part_ok_v;
            logic        any_trunc_v;
            logic [CAM_MATCH_W-1:0] vis_mask_v;
            logic [4:0]  ci_len_v;

            m32_v       = 32'd0;
            bytes_ok_v  = 1'b0;
            mode_ok_v   = 1'b0;
            pat_ok_v    = 1'b0;
            part_ok_v   = 1'b0;
            any_trunc_v = 1'b0;
            vis_mask_v  = '0;
            ci_len_v    = 5'd0;

            for (int unsigned bi = 0; bi < (CAM_MATCH_W / 8); bi = bi + 1) begin
                if (5'(bi) < valid_bytes_i) begin
                    vis_mask_v[bi*8 +: 8] = 8'hFF;
                end
            end

            for (int unsigned i = 0; i < CAM_ENTRIES; i = i + 1) begin
                ci_len_v   = b_cam_insn_len_q[act_b_c][i*5 +: 5];
                bytes_ok_v = (ci_len_v != 5'd0) &&
                             (ci_len_v <= 5'd16) &&
                             (valid_bytes_i >= ci_len_v);
                pat_ok_v   = ((bytes_i[CAM_MATCH_W-1:0] & b_cam_mask_q[act_b_c][i*CAM_MATCH_W +: CAM_MATCH_W]) ==
                              b_cam_pattern_q[act_b_c][i*CAM_MATCH_W +: CAM_MATCH_W]);
                part_ok_v  = (ci_len_v != 5'd0) &&
                             (ci_len_v <= 5'd16) &&
                             (valid_bytes_i < ci_len_v) &&
                             ((bytes_i[CAM_MATCH_W-1:0] & b_cam_mask_q[act_b_c][i*CAM_MATCH_W +: CAM_MATCH_W] & vis_mask_v) ==
                              (b_cam_pattern_q[act_b_c][i*CAM_MATCH_W +: CAM_MATCH_W] & vis_mask_v));
                mode_ok_v  = MUT_IGNORE_MODE
                           ? 1'b1
                           : ((mode_key_i & b_cam_mode_msk_q[act_b_c][i*8 +: 8]) == b_cam_mode_val_q[act_b_c][i*8 +: 8]);
                m32_v[i]   = cam_valid_q[i] && bytes_ok_v && pat_ok_v && mode_ok_v;
                if (cam_valid_q[i] && mode_ok_v && part_ok_v) begin
                    any_trunc_v = 1'b1;
                end
            end

            for (int unsigned j = 0; j < 16; j = j + 1) begin
                l1_v[j] = m32_v[2 * j] || m32_v[2 * j + 1];
                l1_i[j] = m32_v[2 * j] ? 1'b0 : 1'b1;
            end
            for (int unsigned j = 0; j < 8; j = j + 1) begin
                l2_v[j] = l1_v[2 * j] || l1_v[2 * j + 1];
                l2_i[j] = l1_v[2 * j] ? {1'b0, l1_i[2 * j]} : {1'b1, l1_i[2 * j + 1]};
            end
            for (int unsigned j = 0; j < 4; j = j + 1) begin
                l3_v[j] = l2_v[2 * j] || l2_v[2 * j + 1];
                l3_i[j] = l2_v[2 * j] ? {1'b0, l2_i[2 * j]} : {1'b1, l2_i[2 * j + 1]};
            end
            for (int unsigned j = 0; j < 2; j = j + 1) begin
                l4_v[j] = l3_v[2 * j] || l3_v[2 * j + 1];
                l4_i[j] = l3_v[2 * j] ? {1'b0, l3_i[2 * j]} : {1'b1, l3_i[2 * j + 1]};
            end

            found_v             = l4_v[0] || l4_v[1];
            win5_v              = l4_v[0] ? {1'b0, l4_i[0]} : {1'b1, l4_i[1]};
            cam_hit_c           = found_v;
            cam_partial_trunc_c = !found_v && any_trunc_v && (valid_bytes_i < 5'd16);
            cam_win_idx_c = win5_v[CAM_ADDR_W-1:0];
            cam_len_c     = 5'd0;
            if (found_v) begin
                for (int unsigned i = 0; i < CAM_ENTRIES; i = i + 1) begin
                    if (cam_win_idx_c == CAM_ADDR_W'(i)) begin
                        cam_len_c = b_cam_insn_len_q[act_b_c][i*5 +: 5];
                    end
                end
            end
        end

        assign cam_scan_hit_c        = 1'b0;
        assign cam_scan_part_trunc_c = 1'b0;
        assign cam_scan_first_idx_c  = {CAM_ADDR_W{1'b0}};
        assign cam_scan_next_idx_c   = {CAM_ADDR_W{1'b0}};
        assign cam_scan_win_len_c    = 5'd0;
        assign cam_scan_more_c       = 1'b0;
        assign cam_seq_rdata_w       = 64'd0;
    end else begin : g_cam_seq_sram
        // Unified 1x `256x64` 1RW SRAM per-bank 32-Entry CAM (`160 <= 256` rows = `{subword[2:0], idx[4:0]}`):
        // Reclaims 100% of CAM key & payload FFs (`4,704` FFs) into 1 hard `ics55_ecos_sram_256x64_m4_ww`
        // per bank while preserving full 32-rule capacity and cycle-exact hard/soft lockstep equivalence!
        logic [16:0] cam_meta_rd_q;
        logic [63:0] cam_desc_rd_q;
        logic [63:0] cam_imm_rd_q;
        logic        cam_seq_re_c;
        logic [7:0]  cam_seq_raddr_c;
        logic [63:0] b_cam_seq_rdata_w [0:NBANKS-1];
        logic [16:0] cam_scan_meta17_c;
        logic        cam_start_scan_c;

        assign cam_seq_rdata_w  = b_cam_seq_rdata_w[act_b_c];
        assign cam_meta_rd_c    = cam_meta_rd_q;
        assign cam_desc_rd_c    = cam_desc_rd_q;
        assign cam_imm_rd_c     = cam_imm_rd_q;
        assign cam_start_scan_c = req_accept_c && !lut_op_trunc_c && !lut_req_hit_c &&
                                  !hdr_state_byp_c && (|cam_valid_q);

        for (genvar gb = 0; gb < NBANKS; gb = gb + 1) begin : g_cam_seq_bank
            logic       gb_is_act_c, gb_is_cfg_c;
            logic       gb_we_c, gb_re_c;
            logic [7:0] gb_waddr_c;

            assign gb_is_act_c = (BANK_IDX_W'(gb) == act_b_c);
            assign gb_is_cfg_c = (BANK_IDX_W'(gb) == cfg_b_c);
            assign gb_we_c     = gb_is_cfg_c && cfg_cam_we_i && (cfg_cam_subword_i <= 3'd4);
            assign gb_re_c     = gb_is_act_c && cam_seq_re_c && !gb_we_c;
            assign gb_waddr_c  = {cfg_cam_subword_i[2:0], 5'(cfg_cam_idx_i[CAM_ADDR_W-1:0])};

            if (USE_ICS55_HARD_SRAM && (CAM_ENTRIES <= 32)) begin : g_hard_cam_sram
                w4_chimera_cam_sram_ics55 u_cam_sram_ics55 (
                    .clk_i   (clk_i),
                    .rst_ni  (rst_n_i),
                    .re_i    (cold_en_i && gb_re_c),
                    .raddr_i (cam_seq_raddr_c),
                    .rdata_o (b_cam_seq_rdata_w[gb]),
                    .we_i    (cold_en_i && gb_we_c),
                    .waddr_i (gb_waddr_c),
                    .wdata_i (cfg_cam_wdata_i)
                );
            end else begin : g_behav_cam_sram
                (* ram_style = "block" *) logic [63:0] cam_seq_mem_q [0:255];
                logic [63:0] cam_seq_rdata_q;
                always_ff @(posedge clk_i) begin : ff_cam_seq_sram
                    if (cold_en_i && gb_we_c) begin
                        cam_seq_mem_q[gb_waddr_c] <= cfg_cam_wdata_i;
                    end else if (cold_en_i && gb_re_c) begin
                        cam_seq_rdata_q <= cam_seq_mem_q[cam_seq_raddr_c];
                    end
                end
                assign b_cam_seq_rdata_w[gb] = cam_seq_rdata_q;
            end
        end

        always_comb begin : comb_cam_scan_eval
            logic [7:0]             mv_v, mm_v;
            logic [4:0]             ln_v;
            logic                   bok_v, pok_v, mok_v, ppart_v;
            logic [CAM_MATCH_W-1:0] s_vis_mask_v;
            logic                   f0_v, fn_v;

            s_vis_mask_v          = '0;
            f0_v                  = 1'b0;
            fn_v                  = 1'b0;
            cam_scan_first_idx_c  = {CAM_ADDR_W{1'b0}};
            cam_scan_next_idx_c   = {CAM_ADDR_W{1'b0}};
            cam_scan_more_c       = (|cam_scan_rem_q);

            for (int unsigned i = 0; i < CAM_ENTRIES; i = i + 1) begin
                if (!f0_v && cam_valid_q[i]) begin
                    f0_v                 = 1'b1;
                    cam_scan_first_idx_c = CAM_ADDR_W'(i);
                end
                if (!fn_v && cam_scan_rem_q[i]) begin
                    fn_v                = 1'b1;
                    cam_scan_next_idx_c = CAM_ADDR_W'(i);
                end
            end

            for (int unsigned bi = 0; bi < (CAM_MATCH_W / 8); bi = bi + 1) begin
                if (5'(bi) < valid_bytes_q) begin
                    s_vis_mask_v[bi*8 +: 8] = 8'hFF;
                end
            end

            mv_v  = cam_seq_rdata_w[8:1];
            mm_v  = cam_seq_rdata_w[16:9];
            ln_v  = cam_seq_rdata_w[21:17];
            bok_v = (ln_v != 5'd0) && (ln_v <= 5'd16) && (valid_bytes_q >= ln_v);
            pok_v = ((win_bytes_q[CAM_MATCH_W-1:0] & cam_scan_mask_q) == cam_scan_pat_q);
            ppart_v = (ln_v != 5'd0) && (ln_v <= 5'd16) && (valid_bytes_q < ln_v) &&
                      ((win_bytes_q[CAM_MATCH_W-1:0] & cam_scan_mask_q & s_vis_mask_v) ==
                       (cam_scan_pat_q & s_vis_mask_v));
            mok_v = MUT_IGNORE_MODE ? 1'b1 : ((mode_key_q & mm_v) == mv_v);

            cam_scan_hit_c        = (cam_scan_ph_q == 3'd2) && bok_v && pok_v && mok_v;
            cam_scan_part_trunc_c = (cam_scan_ph_q == 3'd2) && !cam_scan_hit_c &&
                                    mok_v && ppart_v && (valid_bytes_q < 5'd16);
            cam_scan_win_len_c    = ln_v;
            cam_scan_meta17_c     = {
                cam_seq_rdata_w[39:32],
                cam_seq_rdata_w[27:22],
                cam_seq_rdata_w[28],
                cam_seq_rdata_w[30:29]
            };

            cam_seq_re_c    = 1'b0;
            cam_seq_raddr_c = 8'd0;
            if ((state_q == ST_CAM_SCAN) && !abort_i) begin
                case (cam_scan_ph_q)
                    3'd0: begin
                        cam_seq_re_c    = 1'b1;
                        cam_seq_raddr_c = {3'd1, 5'(cam_scan_idx_q)};
                    end
                    3'd1: begin
                        cam_seq_re_c    = 1'b1;
                        cam_seq_raddr_c = {3'd2, 5'(cam_scan_idx_q)};
                    end
                    3'd2: begin
                        if (cam_scan_hit_c) begin
                            cam_seq_re_c    = 1'b1;
                            cam_seq_raddr_c = {3'd3, 5'(cam_scan_idx_q)};
                        end else if (cam_scan_more_c) begin
                            cam_seq_re_c    = 1'b1;
                            cam_seq_raddr_c = {3'd0, 5'(cam_scan_next_idx_c)};
                        end
                    end
                    3'd3: begin
                        cam_seq_re_c    = 1'b1;
                        cam_seq_raddr_c = {3'd4, 5'(cam_scan_idx_q)};
                    end
                    default: ;
                endcase
            end else if (cam_start_scan_c) begin
                cam_seq_re_c    = 1'b1;
                cam_seq_raddr_c = {3'd0, 5'(cam_scan_first_idx_c)};
            end
        end

        always_ff @(posedge clk_i) begin : ff_cam_seq_pay_latch
            if (cold_en_i && (state_q == ST_CAM_SCAN) && !abort_i) begin
                if ((cam_scan_ph_q == 3'd2) && cam_scan_hit_c) begin
                    cam_meta_rd_q <= cam_scan_meta17_c;
                end else if (cam_scan_ph_q == 3'd3) begin
                    cam_desc_rd_q <= cam_seq_rdata_w;
                end else if (cam_scan_ph_q == 3'd4) begin
                    cam_imm_rd_q  <= cam_seq_rdata_w;
                end
            end
        end

        // Zero combinational CAM compare on bytes_i during ST_IDLE!
        assign cam_hit_c           = 1'b0;
        assign cam_partial_trunc_c = 1'b0;
        assign cam_win_idx_c       = {CAM_ADDR_W{1'b0}};
        assign cam_len_c           = 5'd0;
    end
    assign cam_tpl_c     = cam_meta_rd_c[8:3];
    assign cam_vm_pc_c   = cam_meta_rd_c[16:9];

    // -------------------------------------------------------------------------
    // Single Shared 4-Lane Bitfield Extractor (shared by Tier 1 LUT & Tier 2 CAM)
    // -------------------------------------------------------------------------
    logic [3:0][63:0] shared_field_c;

    always_comb begin : comb_shared_extract
        logic         use_lut_v;
        logic         active_v;
        logic [127:0] win_v;
        logic [63:0]  descs_v;
        logic         imm_en_v;
        logic [1:0]   imm_sl_v;
        logic [63:0]  imm_val_v;
        logic [15:0]  d_v;
        logic [6:0]   d_off_v;
        logic [5:0]   d_wid_v;
        logic         d_sext_v;
        logic [1:0]   d_tgt_v;

        shared_field_c = '0;
        use_lut_v      = (state_q == ST_LUT_EVAL);
        active_v       = use_lut_v || (state_q == ST_CAM_DEFER) || cam_hit_c;
        win_v          = (use_lut_v || (state_q == ST_CAM_DEFER)) ? win_bytes_q : bytes_i;
        descs_v        = use_lut_v ? lut_desc_q   : cam_desc_rd_c;
        imm_en_v       = use_lut_v ? lut_imm_en_c : cam_meta_rd_c[2];
        imm_sl_v       = use_lut_v ? lut_imm_sl_c : cam_meta_rd_c[1:0];
        imm_val_v      = use_lut_v ? lut_imm_q    : cam_imm_rd_c;

        d_v      = 16'd0;
        d_off_v  = 7'd0;
        d_wid_v  = 6'd0;
        d_sext_v = 1'b0;
        d_tgt_v  = 2'd0;

        if (active_v) begin
            if (imm_en_v) begin
                case (imm_sl_v)
                    2'd0:    shared_field_c[0] = imm_val_v;
                    2'd1:    shared_field_c[1] = imm_val_v;
                    2'd2:    shared_field_c[2] = imm_val_v;
                    default: shared_field_c[3] = imm_val_v;
                endcase
            end
            for (int unsigned k = 0; k < 4; k = k + 1) begin
                d_v      = descs_v[k * 16 +: 16];
                d_off_v  = {d_v[15], d_v[5:0]};
                d_wid_v  = {d_v[14], d_v[10:6]};
                d_sext_v = d_v[11];
                d_tgt_v  = d_v[13:12];
                if (d_wid_v != 6'd0) begin
                    case (d_tgt_v)
                        2'd0:    shared_field_c[0] = extract_bits_128(win_v, d_off_v, d_wid_v, d_sext_v);
                        2'd1:    shared_field_c[1] = extract_bits_128(win_v, d_off_v, d_wid_v, d_sext_v);
                        2'd2:    shared_field_c[2] = extract_bits_128(win_v, d_off_v, d_wid_v, d_sext_v);
                        default: shared_field_c[3] = extract_bits_128(win_v, d_off_v, d_wid_v, d_sext_v);
                    endcase
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Tier 3: Bounded ParseVM Program Control
    // -------------------------------------------------------------------------
    logic                    vm_step_accept_c;
    logic                    vm_step_reject_c;
    logic [7:0]              vm_step_fault_c;
    logic [PC_W-1:0]         vm_next_pc_c;
    logic [4:0]              vm_next_ptr_c;
    logic                    vm_next_pred_c;
    logic [4:0]              vm_next_len_c;
    logic                    vm_next_varint_active_c;
    logic [3:0]              vm_next_varint_cnt_c;
    logic [5:0]              vm_accept_tpl_c;
    logic [4:0]              vm_accept_len_c;
    logic                    vm_wr_acc_c;
    logic [1:0]              vm_wr_acc_idx_c;
    logic [63:0]             vm_wr_acc_val_c;
    logic                    vm_wr_field_c;
    logic [1:0]              vm_wr_field_idx_c;
    logic [63:0]             vm_wr_field_val_c;
    logic [15:0]             vm_next_pfx_flags_c;
    logic [2:0]              vm_next_pfx_cnt_c;
    logic [7:0]              vm_next_vec_hint_c;
    logic                    vm_sec_branched_c;
    logic                    vm_next_vec_scan_c;
    logic [7:0]              vm_next_ustate_c;
    logic                    vm_wr_ustate_c;

    always_comb begin : comb_prog_sram_ctrl
        prog_sram_re_c = 1'b0;
        prog_rd_addr_c = {PROG_ADDR_W{1'b0}};
        if (lut_eval_to_vm_c) begin
            prog_sram_re_c = 1'b1;
            prog_rd_addr_c = lut_vm_pc_c[PROG_ADDR_W-1:0];
        end else if (cam_defer_to_vm_c) begin
            prog_sram_re_c = 1'b1;
            prog_rd_addr_c = PROG_ADDR_W'(cam_vm_pc_c);
        end else if (state_q == ST_VM_RUN) begin
            prog_sram_re_c = !abort_i && !vm_step_accept_c && !vm_step_reject_c;
            prog_rd_addr_c = vm_next_pc_c[PROG_ADDR_W-1:0];
        end else if ((state_q == ST_VM_WAIT_WIN) && chunk_ack_i) begin
            prog_sram_re_c = !abort_i;
            prog_rd_addr_c = pc_q[PROG_ADDR_W-1:0];
        end else if (req_accept_c && !lut_op_trunc_c && !lut_req_hit_c &&
                     (hdr_state_byp_c || (!cam_hit_c && !cam_partial_trunc_c))) begin
            prog_sram_re_c = 1'b1;
            prog_rd_addr_c = {PROG_ADDR_W{1'b0}};
        end
        prog_sram_addr_c = cfg_prog_we_i ? cfg_prog_idx_i[PROG_ADDR_W-1:0] : prog_rd_addr_c;
    end

    // -------------------------------------------------------------------------
    // Bounded ParseVM Step Evaluation (combinational on registered prog_rdata_q)
    // -------------------------------------------------------------------------
    always_comb begin : comb_vm_step
        logic [63:0]   insn_v;
        logic [3:0]    op_v;
        logic [1:0]    dst_v;
        logic [1:0]    src_v;
        logic [5:0]    off_v;
        logic [5:0]    wid_v;
        logic [3:0]    cmode_v;
        logic [7:0]    aux8_v;
        logic [31:0]   imm32_v;

        logic [4:0]    start_byte_v;
        logic [4:0]    nbytes_v;
        logic [5:0]    end_byte_v;
        logic [5:0]    cand_len_v;
        logic [63:0]   src_acc_v;
        logic [63:0]   dst_acc_v;
        logic [63:0]   sext32_v;
        logic [63:0]   zext32_v;
        logic [6:0]    bit_off_v;
        logic [7:0]    bit_off8_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [127:0]  peek_shift_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic          test_res_v;
        logic          take_br_v;
        logic [PC_W:0] br_tgt_v;
        logic          mode_ok_v;
        // ParseVM v2 prefix / secondary-table / bitfield-assemble working variables
        logic [7:0]    p_byte_v;
        logic [15:0]   p_new_flags_v;
        logic [63:0]   bf_ext_v;
        logic [63:0]   bf_sh_v;
        logic [63:0]   bf_res_v;
        logic [63:0]   le_val_v;
        logic [7:0]    vh_v;
        logic [8:0]    bf_end_bit_v;
        logic [5:0]    bf_end_byte_v;

        // Varint7 / LEB128 working variables
        logic          v_signed_v;
        logic          v_is64_v;
        logic          v_strict_v;
        logic          v_to_fld_v;
        logic [3:0]    v_cnt_v;
        logic [3:0]    v_max_last_v;
        logic [63:0]   v_prev_v;
        logic [7:0]    v_byte_v;
        logic          v_cont_v;
        logic [6:0]    v_pay7_v;
        logic [6:0]    v_shamt_v;
        logic [6:0]    v_next_shamt_v;
        logic [63:0]   v_merged_v;
        logic [63:0]   v_final_v;
        logic [63:0]   v_rem_v;
        logic          v_overlong_v;
        logic          v_noncanon_v;

        vm_step_accept_c        = 1'b0;
        vm_step_reject_c        = 1'b0;
        vm_step_fault_c         = FAULT_NONE;
        vm_next_pc_c            = pc_q + PC_W'(1);
        vm_next_ptr_c           = ptr_q;
        vm_next_pred_c          = pred_q;
        vm_next_len_c           = vm_insn_len_q;
        vm_next_varint_active_c = 1'b0;
        vm_next_varint_cnt_c    = 4'd0;
        vm_next_vec_scan_c      = 1'b0;
        vm_accept_tpl_c         = 6'd0;
        vm_accept_len_c         = 5'd0;
        vm_wr_acc_c             = 1'b0;
        vm_wr_acc_idx_c         = 2'd0;
        vm_wr_acc_val_c         = 64'd0;
        vm_wr_field_c           = 1'b0;
        vm_wr_field_idx_c       = 2'd0;
        vm_wr_field_val_c       = 64'd0;
        vm_next_pfx_flags_c     = pfx_flags_q;
        vm_next_pfx_cnt_c       = pfx_cnt_q;
        vm_next_vec_hint_c      = vec_lane_hint_q;
        vm_sec_branched_c       = 1'b0;
        vm_next_ustate_c        = vm_ustate_q;
        vm_wr_ustate_c          = 1'b0;

        p_byte_v       = 8'd0;
        p_new_flags_v  = 16'd0;
        bf_ext_v       = 64'd0;
        bf_sh_v        = 64'd0;
        bf_res_v       = 64'd0;
        le_val_v       = 64'd0;
        vh_v           = 8'd0;
        bf_end_bit_v   = 9'd0;
        bf_end_byte_v  = 6'd0;

        bit_off_v      = 7'd0;
        bit_off8_v     = 8'd0;
        peek_shift_v   = 128'd0;
        test_res_v     = 1'b0;
        start_byte_v   = 5'd0;
        nbytes_v       = 5'd0;
        end_byte_v     = 6'd0;
        cand_len_v     = 6'd0;
        take_br_v      = 1'b0;
        br_tgt_v       = {(PC_W+1){1'b0}};
        mode_ok_v      = 1'b0;

        v_signed_v     = 1'b0;
        v_is64_v       = 1'b0;
        v_strict_v     = 1'b0;
        v_to_fld_v     = 1'b0;
        v_cnt_v        = 4'd0;
        v_max_last_v   = 4'd4;
        v_prev_v       = 64'd0;
        v_byte_v       = 8'd0;
        v_cont_v       = 1'b0;
        v_pay7_v       = 7'd0;
        v_shamt_v      = 7'd0;
        v_next_shamt_v = 7'd0;
        v_merged_v     = 64'd0;
        v_final_v      = 64'd0;
        v_rem_v        = 64'd0;
        v_overlong_v   = 1'b0;
        v_noncanon_v   = 1'b0;

        insn_v    = prog_rdata_q;
        op_v      = insn_v[3:0];
        dst_v     = insn_v[5:4];
        src_v     = insn_v[7:6];
        off_v     = insn_v[13:8];
        wid_v     = insn_v[19:14];
        cmode_v   = insn_v[23:20];
        aux8_v    = insn_v[31:24];
        imm32_v   = insn_v[63:32];
        case (src_v)
            2'd0:    src_acc_v = acc_q[0];
            2'd1:    src_acc_v = acc_q[1];
            2'd2:    src_acc_v = acc_q[2];
            default: src_acc_v = acc_q[3];
        endcase
        case (dst_v)
            2'd0:    dst_acc_v = acc_q[0];
            2'd1:    dst_acc_v = acc_q[1];
            2'd2:    dst_acc_v = acc_q[2];
            default: dst_acc_v = acc_q[3];
        endcase
        sext32_v  = {{32{imm32_v[31]}}, imm32_v};
        zext32_v  = {32'd0, imm32_v};

        if (state_q == ST_VM_RUN) begin
            if (!prog_valid_q[pc_q[PROG_ADDR_W-1:0]]) begin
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
                            if (be_extract_en_i) begin
                                vm_wr_acc_val_c = reverse_be_bytes(peek_shift_v[63:0], nbytes_v, 1'b0);
                            end else if (nbytes_v == 5'd8) begin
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
                        if (cmode_v[1]) begin
                            // Generic bounded 7-bit-continuation varint-vector scan across 1..N chunks
                            v_strict_v   = cmode_v[2];
                            v_cnt_v      = varint_active_q ? varint_cnt_q : 4'd0;
                            v_max_last_v = 4'd4;
                            v_rem_v      = vec_scan_active_q ? dst_acc_v : (src_acc_v + {56'd0, aux8_v});
                            if (v_rem_v == 64'd0) begin
                                vm_next_vec_scan_c      = 1'b0;
                                vm_next_varint_active_c = 1'b0;
                                vm_next_varint_cnt_c    = 4'd0;
                            end else if (ptr_q >= valid_bytes_q) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                            end else begin
                                peek_shift_v = win_bytes_q >> ({ptr_q[3:0], 3'b000});
                                v_byte_v     = peek_shift_v[7:0];
                                v_cont_v     = v_byte_v[7];
                                v_pay7_v     = v_byte_v[6:0];
                                v_overlong_v = (v_cnt_v == v_max_last_v) && v_cont_v;
                                v_noncanon_v = v_strict_v && (v_cnt_v == v_max_last_v) && !v_cont_v &&
                                               (v_pay7_v[6:4] != 3'b000);
                                if (v_overlong_v || v_noncanon_v) begin
                                    vm_step_reject_c = 1'b1;
                                    vm_step_fault_c  = FAULT_PARSE_REJECT;
                                end else if (v_cont_v) begin
                                    vm_next_ptr_c           = ptr_q + 5'd1;
                                    vm_next_pc_c            = pc_q;
                                    vm_next_varint_active_c = 1'b1;
                                    vm_next_varint_cnt_c    = v_cnt_v + 4'd1;
                                    vm_next_vec_scan_c      = 1'b1;
                                    vm_wr_acc_c             = 1'b1;
                                    vm_wr_acc_idx_c         = dst_v;
                                    vm_wr_acc_val_c         = v_rem_v;
                                end else if (v_rem_v > 64'd1) begin
                                    vm_next_ptr_c           = ptr_q + 5'd1;
                                    vm_next_pc_c            = pc_q;
                                    vm_next_varint_active_c = 1'b0;
                                    vm_next_varint_cnt_c    = 4'd0;
                                    vm_next_vec_scan_c      = 1'b1;
                                    vm_wr_acc_c             = 1'b1;
                                    vm_wr_acc_idx_c         = dst_v;
                                    vm_wr_acc_val_c         = v_rem_v - 64'd1;
                                end else begin
                                    vm_next_ptr_c           = ptr_q + 5'd1;
                                    vm_next_pc_c            = pc_q + PC_W'(1);
                                    vm_next_varint_active_c = 1'b0;
                                    vm_next_varint_cnt_c    = 4'd0;
                                    vm_next_vec_scan_c      = 1'b0;
                                    vm_wr_acc_c             = 1'b1;
                                    vm_wr_acc_idx_c         = dst_v;
                                    vm_wr_acc_val_c         = 64'd0;
                                end
                            end
                        end else begin
                            nbytes_v   = cmode_v[0] ? src_acc_v[4:0] : aux8_v[4:0];
                            end_byte_v = {1'b0, ptr_q} + {1'b0, nbytes_v};
                            if (end_byte_v > {1'b0, valid_bytes_q}) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                            end else begin
                                vm_next_ptr_c = end_byte_v[4:0];
                            end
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
                        logic [PC_W-1:0] br_arg_v;
                        take_br_v = 1'b0;
                        br_arg_v  = ((PC_W > 8) && (imm32_v[PC_W-1:0] != {PC_W{1'b0}}))
                                  ? imm32_v[PC_W-1:0]
                                  : PC_W'(aux8_v);
                        case (cmode_v[1:0])
                            2'd0:    take_br_v = 1'b1;
                            2'd1:    take_br_v = pred_q;
                            2'd2:    take_br_v = !pred_q;
                            default: take_br_v = 1'b0;
                        endcase
                        if (take_br_v) begin
                            br_tgt_v = cmode_v[3]
                                     ? {1'b0, br_arg_v}
                                     : ({1'b0, pc_q} + {1'b0, br_arg_v});
                            if (br_tgt_v >= (PC_W+1)'(PROG_ENTRIES)) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_UNDEF;
                            end else begin
                                vm_next_pc_c = br_tgt_v[PC_W-1:0];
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

                    PVM_VARINT7,
                    PVM_VARINT7_S: begin
                        v_signed_v   = (op_v == PVM_VARINT7_S) ? 1'b1 : cmode_v[0];
                        v_is64_v     = cmode_v[1];
                        v_strict_v   = cmode_v[2];
                        v_to_fld_v   = cmode_v[3];
                        v_cnt_v      = varint_active_q ? varint_cnt_q : 4'd0;
                        v_max_last_v = v_is64_v ? 4'd9 : 4'd4;
                        if (varint_active_q) begin
                            case (dst_v)
                                2'd0:    v_prev_v = acc_q[0];
                                2'd1:    v_prev_v = acc_q[1];
                                2'd2:    v_prev_v = acc_q[2];
                                default: v_prev_v = acc_q[3];
                            endcase
                        end else begin
                            v_prev_v = 64'd0;
                        end

                        if (ptr_q >= valid_bytes_q) begin
                            vm_step_reject_c = 1'b1;
                            vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                        end else begin
                            peek_shift_v = win_bytes_q >> ({ptr_q[3:0], 3'b000});
                            v_byte_v     = peek_shift_v[7:0];
                            v_cont_v     = v_byte_v[7];
                            v_pay7_v     = v_byte_v[6:0];
                            // Shift = cnt * 7 (0, 7, 14, ..., 63) without multiplier
                            v_shamt_v    = {v_cnt_v, 3'b000} - {3'b000, v_cnt_v};
                            v_merged_v   = v_prev_v | ({57'd0, v_pay7_v} << v_shamt_v[5:0]);
                            v_overlong_v = (v_cnt_v == v_max_last_v) && v_cont_v;
                            v_noncanon_v = 1'b0;

                            if (v_strict_v && (v_cnt_v == v_max_last_v) && !v_cont_v) begin
                                if (!v_is64_v) begin
                                    if (!v_signed_v) begin
                                        v_noncanon_v = (v_pay7_v[6:4] != 3'b000);
                                    end else begin
                                        v_noncanon_v = (v_pay7_v[6:4] != {3{v_pay7_v[3]}});
                                    end
                                end else begin
                                    if (!v_signed_v) begin
                                        v_noncanon_v = (v_pay7_v[6:1] != 6'b000000);
                                    end else begin
                                        v_noncanon_v = (v_pay7_v[6:1] != {6{v_pay7_v[0]}});
                                    end
                                end
                            end

                            if (v_overlong_v || v_noncanon_v) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_REJECT;
                            end else if (v_cont_v) begin
                                vm_next_ptr_c           = ptr_q + 5'd1;
                                vm_next_pc_c            = pc_q;
                                vm_next_varint_active_c = 1'b1;
                                vm_next_varint_cnt_c    = v_cnt_v + 4'd1;
                                vm_wr_acc_c             = 1'b1;
                                vm_wr_acc_idx_c         = dst_v;
                                vm_wr_acc_val_c         = v_merged_v;
                            end else begin
                                vm_next_ptr_c           = ptr_q + 5'd1;
                                vm_next_pc_c            = pc_q + PC_W'(1);
                                vm_next_varint_active_c = 1'b0;
                                vm_next_varint_cnt_c    = 4'd0;
                                v_next_shamt_v          = v_shamt_v + 7'd7;
                                if (v_signed_v) begin
                                    if (!v_is64_v && (v_cnt_v == 4'd4)) begin
                                        v_final_v = {{32{v_merged_v[31]}}, v_merged_v[31:0]};
                                    end else if (v_pay7_v[6] && (v_next_shamt_v < 7'd64)) begin
                                        v_final_v = v_merged_v | (~64'd0 << v_next_shamt_v[5:0]);
                                    end else begin
                                        v_final_v = v_merged_v;
                                    end
                                end else begin
                                    v_final_v = v_is64_v ? v_merged_v : {32'd0, v_merged_v[31:0]};
                                end
                                vm_wr_acc_c     = 1'b1;
                                vm_wr_acc_idx_c = dst_v;
                                vm_wr_acc_val_c = v_final_v;
                                if (v_to_fld_v) begin
                                    vm_wr_field_c     = 1'b1;
                                    vm_wr_field_idx_c = dst_v;
                                    vm_wr_field_val_c = v_final_v;
                                end
                            end
                        end
                    end

                    PVM_PEEK_LE: begin
                        // Little-endian multi-byte peek + optional auto-consume (1..8 bytes)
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
                            peek_shift_v = win_bytes_q >> ({start_byte_v[3:0], 3'b000});
                            if (be_extract_en_i) begin
                                le_val_v = reverse_be_bytes(peek_shift_v[63:0], nbytes_v, cmode_v[1]);
                            end else if (nbytes_v == 5'd8) begin
                                le_val_v = peek_shift_v[63:0];
                            end else begin
                                le_val_v = extract_bits_128(
                                    win_bytes_q,
                                    {start_byte_v[3:0], 3'b000},
                                    {nbytes_v[2:0], 3'b000},
                                    cmode_v[1]
                                );
                            end
                            vm_wr_acc_c     = 1'b1;
                            vm_wr_acc_idx_c = dst_v;
                            vm_wr_acc_val_c = le_val_v;
                            if (cmode_v[3]) begin
                                vm_wr_field_c     = 1'b1;
                                vm_wr_field_idx_c = dst_v;
                                vm_wr_field_val_c = le_val_v;
                            end
                            if (!cmode_v[2]) begin
                                vm_next_ptr_c = end_byte_v[4:0];
                            end
                        end
                    end

                    PVM_PREFIX_ACC: begin
                        // Generic multi-byte prefix accumulator + 128b vec lane hint (cmode[3:2]==2'b11) +
                        // Wave 25 P2 USTATE_SET/USTATE_CMP/USTATE_SHIFT/SUB_LUT (cmode[3:2]==2'b10)
                        if (cmode_v[3:2] == 2'b11) begin
                            vh_v                = cmode_v[0]
                                                ? ((aux8_v != 8'd0)
                                                   ? (src_acc_v[{3'd0, off_v[2:0]}]
                                                      ? {aux8_v[7], ~aux8_v[6], aux8_v[5:0]}
                                                      : aux8_v)
                                                   : src_acc_v[7:0])
                                                : aux8_v;
                            vm_next_vec_hint_c  = vh_v;
                            vm_next_pfx_flags_c = pfx_flags_q | 16'h0040; // PFX_VEC_128
                            if (cmode_v[1]) begin
                                vm_wr_acc_c       = 1'b1;
                                vm_wr_acc_idx_c   = dst_v;
                                vm_wr_acc_val_c   = {56'd0, vh_v};
                                vm_wr_field_c     = 1'b1;
                                vm_wr_field_idx_c = dst_v;
                                vm_wr_field_val_c = {56'd0, vh_v};
                            end
                        end else if (cmode_v[3:2] == 2'b10) begin
                            case (cmode_v[1:0])
                                2'd0: begin // 0x8: USTATE_SET (`off_v[1]`=imm_sel, `off_v[0]`=to_field)
                                    vh_v             = off_v[1] ? aux8_v : src_acc_v[7:0];
                                    vm_next_ustate_c = vh_v;
                                    vm_wr_ustate_c   = 1'b1;
                                    vm_wr_acc_c      = 1'b1;
                                    vm_wr_acc_idx_c  = dst_v;
                                    vm_wr_acc_val_c  = {56'd0, vh_v};
                                    if (off_v[0]) begin
                                        vm_wr_field_c     = 1'b1;
                                        vm_wr_field_idx_c = dst_v;
                                        vm_wr_field_val_c = {56'd0, vh_v};
                                    end
                                end
                                2'd1: begin // 0x9: USTATE_CMP (`off_v[0]`=invert, `imm32[7:0]`=mask, `imm32[15:8]`=expect)
                                    test_res_v     = ((vm_ustate_q & imm32_v[7:0]) == imm32_v[15:8]);
                                    vm_next_pred_c = off_v[0] ? !test_res_v : test_res_v;
                                end
                                2'd2: begin // 0xA: USTATE_SHIFT
                                    vh_v             = shift_ustate_pred(vm_ustate_q);
                                    vm_next_ustate_c = vh_v;
                                    vm_wr_ustate_c   = 1'b1;
                                    vm_wr_acc_c      = 1'b1;
                                    vm_wr_acc_idx_c  = dst_v;
                                    vm_wr_acc_val_c  = {56'd0, vh_v};
                                end
                                default: begin // 0xB: SUB_LUT 2-level secondary index compute
                                    if (ptr_q >= valid_bytes_q) begin
                                        vm_step_reject_c = 1'b1;
                                        vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                                    end else begin
                                        peek_shift_v    = win_bytes_q >> ({ptr_q[3:0], 3'b000});
                                        p_byte_v        = peek_shift_v[7:0];
                                        vh_v            = (p_byte_v & imm32_v[7:0]) + imm32_v[15:8];
                                        vm_next_ptr_c   = ptr_q + 5'd1;
                                        vm_wr_acc_c     = 1'b1;
                                        vm_wr_acc_idx_c = dst_v;
                                        vm_wr_acc_val_c = {56'd0, vh_v};
                                        vm_next_pred_c  = lut_valid_q[vh_v[LUT_ADDR_W-1:0]];
                                    end
                                end
                            endcase
                        end else if (cmode_v[2]) begin
                            // Read accumulated prefix flags into acc[dst] (and field[dst] if cmode[0])
                            vm_wr_acc_c     = 1'b1;
                            vm_wr_acc_idx_c = dst_v;
                            vm_wr_acc_val_c = {48'd0, pfx_flags_q};
                            if (cmode_v[0]) begin
                                vm_wr_field_c     = 1'b1;
                                vm_wr_field_idx_c = dst_v;
                                vm_wr_field_val_c = {48'd0, pfx_flags_q};
                            end
                        end else begin
                            // Match current byte against pack-programmed (byte & mask) == pattern
                            if (ptr_q >= valid_bytes_q) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                            end else begin
                                peek_shift_v = win_bytes_q >> ({ptr_q[3:0], 3'b000});
                                p_byte_v     = peek_shift_v[7:0];
                                if ((p_byte_v & imm32_v[7:0]) == imm32_v[15:8]) begin
                                    if ((pfx_cnt_q >= 3'd4) && cmode_v[1]) begin
                                        vm_step_reject_c = 1'b1;
                                        vm_step_fault_c  = FAULT_PARSE_REJECT;
                                    end else begin
                                        p_new_flags_v = pfx_flags_q | imm32_v[31:16];
                                        if (cmode_v[0]) begin
                                            p_new_flags_v[11:8] = p_byte_v[3:0];
                                        end
                                        vm_next_ptr_c       = ptr_q + 5'd1;
                                        vm_next_pfx_flags_c = p_new_flags_v;
                                        vm_next_pfx_cnt_c   = (pfx_cnt_q < 3'd4) ? (pfx_cnt_q + 3'd1) : 3'd4;
                                        vm_next_pred_c      = 1'b1;
                                        if (cmode_v[3]) begin
                                            vm_wr_acc_c     = 1'b1;
                                            vm_wr_acc_idx_c = dst_v;
                                            vm_wr_acc_val_c = {48'd0, p_new_flags_v};
                                        end
                                    end
                                end else begin
                                    vm_next_pred_c = 1'b0;
                                end
                            end
                        end
                    end

                    PVM_SEC_DISPATCH: begin
                        // Generic 2-level opcode table escape dispatch
                        if (cmode_v[0]) begin
                            logic [PC_W-1:0] sec_arg_v;
                            sec_arg_v = ((PC_W > 8) && (imm32_v[PC_W-1:0] != {PC_W{1'b0}}))
                                      ? imm32_v[PC_W-1:0]
                                      : PC_W'(aux8_v);
                            // Test accumulated PFX_ESC_SEC flag (bit 5) and branch if set
                            vm_next_pred_c = pfx_flags_q[5];
                            if (pfx_flags_q[5] && (sec_arg_v != {PC_W{1'b0}})) begin
                                br_tgt_v = cmode_v[3]
                                         ? {1'b0, sec_arg_v}
                                         : ({1'b0, pc_q} + {1'b0, sec_arg_v});
                                if (br_tgt_v >= (PC_W+1)'(PROG_ENTRIES)) begin
                                    vm_step_reject_c = 1'b1;
                                    vm_step_fault_c  = FAULT_PARSE_UNDEF;
                                end else begin
                                    vm_next_pc_c      = br_tgt_v[PC_W-1:0];
                                    vm_sec_branched_c = 1'b1;
                                end
                            end
                        end else begin
                            if (ptr_q >= valid_bytes_q) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                            end else begin
                                peek_shift_v = win_bytes_q >> ({ptr_q[3:0], 3'b000});
                                p_byte_v     = peek_shift_v[7:0];
                                if ((p_byte_v & imm32_v[7:0]) == imm32_v[15:8]) begin
                                    if (({1'b0, ptr_q} + 6'd2) > {1'b0, valid_bytes_q}) begin
                                        vm_step_reject_c = 1'b1;
                                        vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                                    end else begin
                                        vm_next_pfx_flags_c = pfx_flags_q | 16'h0020; // PFX_ESC_SEC
                                        vm_next_ptr_c       = cmode_v[1] ? (ptr_q + 5'd2) : (ptr_q + 5'd1);
                                        vm_next_pred_c      = 1'b1;
                                        vm_wr_acc_c         = 1'b1;
                                        vm_wr_acc_idx_c     = dst_v;
                                        vm_wr_acc_val_c     = {56'd0, peek_shift_v[15:8]};
                                        if (aux8_v != 8'd0) begin
                                            br_tgt_v = cmode_v[3]
                                                     ? {1'b0, PC_W'(aux8_v)}
                                                     : ({1'b0, pc_q} + {1'b0, PC_W'(aux8_v)});
                                            if (br_tgt_v >= (PC_W+1)'(PROG_ENTRIES)) begin
                                                vm_step_reject_c = 1'b1;
                                                vm_step_fault_c  = FAULT_PARSE_UNDEF;
                                            end else begin
                                                vm_next_pc_c      = br_tgt_v[PC_W-1:0];
                                                vm_sec_branched_c = 1'b1;
                                            end
                                        end
                                    end
                                end else begin
                                    vm_next_pred_c = 1'b0;
                                end
                            end
                        end
                    end

                    PVM_BITFIELD_ASM: begin
                        // Generic [off + wid - 1 : off] bitfield extract + shift + OR-assemble
                        if (cmode_v[0]) begin
                            bit_off8_v    = {1'b0, ptr_q[3:0], 3'b000} + {2'b00, off_v};
                            bf_end_bit_v  = {1'b0, bit_off8_v} + ((wid_v == 6'd0) ? 9'd64 : {3'b000, wid_v});
                            bf_end_byte_v = bf_end_bit_v[8:3] + {5'd0, (|bf_end_bit_v[2:0])};
                            if ((bit_off8_v > 8'd127) || (bf_end_byte_v > {1'b0, valid_bytes_q})) begin
                                vm_step_reject_c = 1'b1;
                                vm_step_fault_c  = FAULT_PARSE_TRUNCATED;
                            end else begin
                                bit_off_v = bit_off8_v[6:0];
                                if (wid_v == 6'd0) begin
                                    peek_shift_v = win_bytes_q >> bit_off_v;
                                    bf_ext_v     = peek_shift_v[63:0];
                                end else begin
                                    bf_ext_v     = extract_bits_128(win_bytes_q, bit_off_v, wid_v, cmode_v[1]);
                                end
                                bf_sh_v          = bf_ext_v << aux8_v[5:0];
                                bf_res_v         = cmode_v[2] ? (dst_acc_v | bf_sh_v) : bf_sh_v;
                                vm_wr_acc_c      = 1'b1;
                                vm_wr_acc_idx_c  = dst_v;
                                vm_wr_acc_val_c  = bf_res_v;
                                if (cmode_v[3]) begin
                                    vm_wr_field_c     = 1'b1;
                                    vm_wr_field_idx_c = dst_v;
                                    vm_wr_field_val_c = bf_res_v;
                                end
                            end
                        end else begin
                            if (wid_v == 6'd0) begin
                                bf_ext_v = src_acc_v >> off_v;
                            end else begin
                                bf_ext_v = extract_bits_64(src_acc_v, off_v, wid_v, cmode_v[1]);
                            end
                            bf_sh_v          = bf_ext_v << aux8_v[5:0];
                            bf_res_v         = cmode_v[2] ? (dst_acc_v | bf_sh_v) : bf_sh_v;
                            vm_wr_acc_c      = 1'b1;
                            vm_wr_acc_idx_c  = dst_v;
                            vm_wr_acc_val_c  = bf_res_v;
                            if (cmode_v[3]) begin
                                vm_wr_field_c     = 1'b1;
                                vm_wr_field_idx_c = dst_v;
                                vm_wr_field_val_c = bf_res_v;
                            end
                        end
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
                             !vm_sec_branched_c &&
                             !(((op_v == PVM_VARINT7) || (op_v == PVM_VARINT7_S)) && vm_next_varint_active_c) &&
                             !((op_v == PVM_CONSUME) && vm_next_vec_scan_c) &&
                             ({1'b0, pc_q} + (PC_W+1)'(1) >= (PC_W+1)'(PROG_ENTRIES))) begin
                    vm_step_reject_c = 1'b1;
                    vm_step_fault_c  = FAULT_PARSE_UNDEF;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Main Resettable Control, Valid Vectors, FSM & Counter Registers
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_parsevm
        if (!rst_n_i) begin
            for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                b_lut_valid_q[bi]     <= {EFF_LUT_ENTRIES{1'b0}};
                b_lut_en_q[bi]        <= 1'b0;
                b_lut_op_shift_q[bi]  <= 6'd0;
                b_lut_op_mask_q[bi]   <= 8'd0;
                b_lut_mode_val_q[bi]  <= 8'd0;
                b_lut_mode_mask_q[bi] <= 8'd0;
                b_cam_valid_q[bi]     <= {CAM_ENTRIES{1'b0}};
                b_cam_to_vm_vec_q[bi] <= {CAM_ENTRIES{1'b0}};
                b_prog_valid_q[bi]    <= {PROG_ENTRIES{1'b0}};
            end
            state_q         <= ST_IDLE;
            win_bytes_q     <= 128'd0;
            valid_bytes_q   <= 5'd0;
            mode_key_q      <= 8'd0;
            pc_q            <= {PC_W{1'b0}};
            ptr_q           <= 5'd0;
            step_cnt_q      <= 8'd0;
            pred_q          <= 1'b0;
            vm_insn_len_q   <= 5'd0;
            varint_active_q <= 1'b0;
            varint_cnt_q    <= 4'd0;
            cam_defer_idx_q   <= {CAM_ADDR_W{1'b0}};
            cam_defer_len_q   <= 5'd0;
            cam_defer_to_vm_q <= 1'b0;
            cam_scan_ph_q     <= 3'd0;
            cam_scan_idx_q    <= {CAM_ADDR_W{1'b0}};
            cam_scan_rem_q    <= {CAM_ENTRIES{1'b0}};
            cam_scan_mask_q   <= {CAM_MATCH_W{1'b0}};
            cam_scan_pat_q    <= {CAM_MATCH_W{1'b0}};
            acc_q           <= '0;
            field_q         <= '0;
            pfx_flags_q     <= 16'd0;
            pfx_cnt_q       <= 3'd0;
            vec_lane_hint_q <= 8'd0;
            vm_field3_wr_q  <= 1'b0;
            vec_scan_active_q <= 1'b0;
            stream_bytes_q  <= 7'd0;
            chunk_req_q     <= 1'b0;
            chunk_bytes_q   <= 5'd0;
            wait_more_q     <= 1'b0;
            out_total_len_q <= 7'd0;
            cam_scan_trunc_q <= 1'b0;
            out_field_q     <= '0;
            accept_q        <= 1'b0;
            reject_q        <= 1'b0;
            used_cam_q      <= 1'b0;
            insn_len_q      <= 5'd0;
            template_id_q   <= 6'd0;
            fault_code_q    <= FAULT_NONE;
            out_pfx_flags_q     <= 16'd0;
            out_pfx_cnt_q       <= 3'd0;
            out_vec_lane_hint_q <= 8'd0;
            out_field3_wr_q     <= 1'b0;
            cam_hit_ctr_q   <= 32'd0;
            vm_accept_ctr_q <= 32'd0;
            reject_ctr_q    <= 32'd0;
            cur_entry_ustate_q <= 8'd0;
            vm_ustate_q        <= 8'd0;
            vm_wrote_ustate_q  <= 1'b0;
            req_pc_q           <= 64'd0;
            out_entry_ustate_q <= 8'd0;
            out_exit_ustate_q  <= 8'd0;
            out_defer_slot_q   <= 1'b0;
            out_defer_br_pc_q  <= 64'd0;
            out_defer_tgt_pc_q <= 64'd0;
        end else if (cold_en_i) begin
            // Output pulses default low every cycle
            accept_q    <= 1'b0;
            reject_q    <= 1'b0;
            chunk_req_q <= 1'b0;

            // Config programming (R16: scrubs/writes strictly `cfg_b_c`; `cfg_clear_all_i` scrubs all banks!)
            if (cfg_clear_all_i) begin
                for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                    b_lut_valid_q[bi]     <= {EFF_LUT_ENTRIES{1'b0}};
                    b_lut_en_q[bi]        <= 1'b0;
                    b_lut_op_shift_q[bi]  <= 6'd0;
                    b_lut_op_mask_q[bi]   <= 8'd0;
                    b_lut_mode_val_q[bi]  <= 8'd0;
                    b_lut_mode_mask_q[bi] <= 8'd0;
                    b_cam_valid_q[bi]     <= {CAM_ENTRIES{1'b0}};
                    b_cam_to_vm_vec_q[bi] <= {CAM_ENTRIES{1'b0}};
                    b_prog_valid_q[bi]    <= {PROG_ENTRIES{1'b0}};
                end
            end else begin
                if (cfg_stage_scrub_i) begin
                    b_lut_valid_q[cfg_b_c]     <= {EFF_LUT_ENTRIES{1'b0}};
                    b_lut_en_q[cfg_b_c]        <= 1'b0;
                    b_lut_op_shift_q[cfg_b_c]  <= 6'd0;
                    b_lut_op_mask_q[cfg_b_c]   <= 8'd0;
                    b_lut_mode_val_q[cfg_b_c]  <= 8'd0;
                    b_lut_mode_mask_q[cfg_b_c] <= 8'd0;
                    b_cam_valid_q[cfg_b_c]     <= {CAM_ENTRIES{1'b0}};
                    b_cam_to_vm_vec_q[cfg_b_c] <= {CAM_ENTRIES{1'b0}};
                    b_prog_valid_q[cfg_b_c]    <= {PROG_ENTRIES{1'b0}};
                end
                if (cfg_lut_ctrl_we_i) begin
                    b_lut_en_q[cfg_b_c]        <= cfg_lut_ctrl_wdata_i[0];
                    b_lut_op_shift_q[cfg_b_c]  <= cfg_lut_ctrl_wdata_i[6:1];
                    b_lut_op_mask_q[cfg_b_c]   <= cfg_lut_ctrl_wdata_i[14:7];
                    b_lut_mode_val_q[cfg_b_c]  <= cfg_lut_ctrl_wdata_i[22:15];
                    b_lut_mode_mask_q[cfg_b_c] <= cfg_lut_ctrl_wdata_i[30:23];
                end
                if (cfg_lut_we_i && (cfg_lut_subword_i == 2'd0)) begin
                    b_lut_valid_q[cfg_b_c][cfg_lut_idx_i[LUT_ADDR_W-1:0]] <= cfg_lut_wdata_i[0];
                end
                if (cfg_cam_we_i && (cfg_cam_subword_i == 3'd2)) begin
                    b_cam_valid_q[cfg_b_c][cfg_cam_idx_i[CAM_ADDR_W-1:0]]     <= cfg_cam_wdata_i[0];
                    b_cam_to_vm_vec_q[cfg_b_c][cfg_cam_idx_i[CAM_ADDR_W-1:0]] <= cfg_cam_wdata_i[31];
                end
                if (cfg_prog_we_i) begin
                    b_prog_valid_q[cfg_b_c][cfg_prog_idx_i[PROG_ADDR_W-1:0]] <= 1'b1;
                end
            end

            if (abort_i) begin
                state_q           <= ST_IDLE;
                step_cnt_q        <= 8'd0;
                varint_active_q   <= 1'b0;
                varint_cnt_q      <= 4'd0;
                vec_scan_active_q <= 1'b0;
                stream_bytes_q    <= 7'd0;
                chunk_req_q       <= 1'b0;
                chunk_bytes_q     <= 5'd0;
                wait_more_q       <= 1'b0;
                cam_scan_trunc_q  <= 1'b0;
                cam_scan_ph_q     <= 3'd0;
                pfx_flags_q       <= 16'd0;
                pfx_cnt_q         <= 3'd0;
                vec_lane_hint_q   <= 8'd0;
                vm_field3_wr_q    <= 1'b0;
            end else begin
                // Account counters for direct 1-cycle LUT / deferred-CAM completions
                if (lut_eval_accept_c || cam_defer_accept_c) begin
                    cam_hit_ctr_q <= cam_hit_ctr_q + 32'd1;
                end else if (lut_eval_reject_c) begin
                    reject_ctr_q <= reject_ctr_q + 32'd1;
                end

                case (state_q)
                    ST_IDLE, ST_LUT_EVAL, ST_CAM_DEFER: begin
                        if ((state_q == ST_LUT_EVAL) && lut_to_vm_c) begin
                            if (lut_bytes_ok_c) begin
                                // Direct LUT -> ParseVM handoff (preloaded ptr, tpl_id in acc[0], fields)
                                state_q           <= ST_VM_RUN;
                                pc_q              <= PC_W'(lut_vm_pc_c);
                                ptr_q             <= lut_len_c;
                                step_cnt_q        <= 8'd0;
                                pred_q            <= 1'b0;
                                vm_insn_len_q     <= 5'd0;
                                varint_active_q   <= 1'b0;
                                varint_cnt_q      <= 4'd0;
                                vec_scan_active_q <= 1'b0;
                                stream_bytes_q    <= 7'd0;
                                wait_more_q       <= 1'b0;
                                pfx_flags_q       <= 16'd0;
                                pfx_cnt_q         <= 3'd0;
                                vec_lane_hint_q   <= 8'd0;
                                vm_field3_wr_q    <= 1'b0;
                                vm_ustate_q       <= cur_entry_ustate_q;
                                vm_wrote_ustate_q <= 1'b0;
                                acc_q[0]          <= {58'd0, lut_tpl_c};
                                acc_q[1]          <= 64'd0;
                                acc_q[2]          <= 64'd0;
                                acc_q[3]          <= 64'd0;
                                field_q           <= shared_field_c;
                            end else begin
                                state_q <= ST_IDLE;
                            end
                        end else if ((state_q == ST_CAM_DEFER) && cam_defer_to_vm_q) begin
                            // Tier 2 CAM -> ParseVM handoff (preloaded ptr, tpl_id in acc[0], fields)
                            state_q           <= ST_VM_RUN;
                            pc_q              <= PC_W'(cam_vm_pc_c);
                            ptr_q             <= cam_defer_len_q;
                            step_cnt_q        <= 8'd0;
                            pred_q            <= 1'b0;
                            vm_insn_len_q     <= 5'd0;
                            varint_active_q   <= 1'b0;
                            varint_cnt_q      <= 4'd0;
                            vec_scan_active_q <= 1'b0;
                            stream_bytes_q    <= 7'd0;
                            wait_more_q       <= 1'b0;
                            pfx_flags_q       <= 16'd0;
                            pfx_cnt_q         <= 3'd0;
                            vec_lane_hint_q   <= 8'd0;
                            vm_field3_wr_q    <= 1'b0;
                            vm_ustate_q       <= cur_entry_ustate_q;
                            vm_wrote_ustate_q <= 1'b0;
                            acc_q[0]          <= {58'd0, cam_tpl_c};
                            acc_q[1]          <= 64'd0;
                            acc_q[2]          <= 64'd0;
                            acc_q[3]          <= 64'd0;
                            field_q           <= shared_field_c;
                        end else if (req_valid_i) begin
                            cur_entry_ustate_q <= req_entry_ustate_c;
                            req_pc_q           <= req_pc_i;
                            stream_bytes_q <= 7'd0;
                            wait_more_q    <= 1'b0;
                            if (lut_op_trunc_c) begin
                                state_q      <= ST_IDLE;
                                reject_q     <= 1'b1;
                                used_cam_q   <= 1'b0;
                                fault_code_q <= FAULT_PARSE_TRUNCATED;
                                reject_ctr_q <= reject_ctr_q + 32'd1;
                            end else if (lut_req_hit_c) begin
                                // Tier 1 256-entry 1RW SRAM LUT hit (completes next cycle in ST_LUT_EVAL)
                                state_q       <= ST_LUT_EVAL;
                                win_bytes_q   <= bytes_i;
                                valid_bytes_q <= (valid_bytes_i > 5'd16) ? 5'd16 : valid_bytes_i;
                                mode_key_q    <= mode_key_i;
                            end else if (cam_hit_c && !hdr_state_byp_c) begin
                                if ((state_q == ST_IDLE) && !cam_to_vm_vec_q[cam_win_idx_c]) begin
                                    // Tier 2 Overflow Masked-CAM hit (1 cycle, shared extractor idle)
                                    state_q         <= ST_IDLE;
                                    accept_q        <= 1'b1;
                                    used_cam_q      <= 1'b1;
                                    insn_len_q      <= cam_len_c;
                                    out_total_len_q <= {2'b00, cam_len_c};
                                    template_id_q   <= cam_tpl_c;
                                    fault_code_q    <= FAULT_NONE;
                                    out_field_q     <= shared_field_c;
                                    out_pfx_flags_q     <= 16'd0;
                                    out_pfx_cnt_q       <= 3'd0;
                                    out_vec_lane_hint_q <= 8'd0;
                                    out_field3_wr_q     <= 1'b1;
                                    out_entry_ustate_q  <= req_entry_ustate_c;
                                    out_exit_ustate_q   <= ((ustate_mode_i == 2'd1) && (req_entry_ustate_c[3:0] != 4'd0))
                                                           ? shift_ustate_pred(req_entry_ustate_c)
                                                           : (((ustate_mode_i == 2'd2) && req_entry_ustate_c[0])
                                                              ? 8'd0 : req_entry_ustate_c);
                                    out_defer_slot_q    <= (ustate_mode_i == 2'd2) && req_entry_ustate_c[0];
                                    out_defer_br_pc_q   <= defer_br_pc_q;
                                    out_defer_tgt_pc_q  <= defer_tgt_pc_q;
                                    cam_hit_ctr_q <= cam_hit_ctr_q + 32'd1;
                                end else begin
                                    // Back-to-back LUT/CAM -> CAM edge or CAM -> ParseVM handoff
                                    state_q           <= ST_CAM_DEFER;
                                    win_bytes_q       <= bytes_i;
                                    valid_bytes_q     <= (valid_bytes_i > 5'd16) ? 5'd16 : valid_bytes_i;
                                    mode_key_q        <= mode_key_i;
                                    cam_defer_idx_q   <= cam_win_idx_c;
                                    cam_defer_len_q   <= cam_len_c;
                                    cam_defer_to_vm_q <= cam_to_vm_vec_q[cam_win_idx_c];
                                end
                            end else if (cam_partial_trunc_c && !hdr_state_byp_c) begin
                                // Visible prefix matches a longer Tier-2 CAM rule: demand more bytes!
                                state_q      <= ST_IDLE;
                                reject_q     <= 1'b1;
                                used_cam_q   <= 1'b0;
                                fault_code_q <= FAULT_PARSE_TRUNCATED;
                                reject_ctr_q <= reject_ctr_q + 32'd1;
                            end else if (CAM_SEQ_SRAM && (|cam_valid_q) && !hdr_state_byp_c) begin
                                // Tier 2 Unified 256x64 1RW SRAM CAM Scan (zero CAM key/payload FFs!)
                                state_q          <= ST_CAM_SCAN;
                                win_bytes_q      <= bytes_i;
                                valid_bytes_q    <= (valid_bytes_i > 5'd16) ? 5'd16 : valid_bytes_i;
                                mode_key_q       <= mode_key_i;
                                cam_scan_ph_q    <= 3'd0;
                                cam_scan_idx_q   <= cam_scan_first_idx_c;
                                cam_scan_rem_q   <= cam_valid_q & ~(CAM_ENTRIES'(1) << cam_scan_first_idx_c);
                                cam_scan_trunc_q <= 1'b0;
                            end else begin
                                // Tier 3 Bounded ParseVM fallback (starts at PC=0)
                                state_q           <= ST_VM_RUN;
                                win_bytes_q       <= bytes_i;
                                valid_bytes_q     <= (valid_bytes_i > 5'd16) ? 5'd16 : valid_bytes_i;
                                mode_key_q        <= mode_key_i;
                                pc_q              <= {PC_W{1'b0}};
                                ptr_q             <= 5'd0;
                                step_cnt_q        <= 8'd0;
                                pred_q            <= 1'b0;
                                vm_insn_len_q     <= 5'd0;
                                varint_active_q   <= 1'b0;
                                varint_cnt_q      <= 4'd0;
                                vec_scan_active_q <= 1'b0;
                                pfx_flags_q       <= 16'd0;
                                pfx_cnt_q         <= 3'd0;
                                vec_lane_hint_q   <= 8'd0;
                                vm_field3_wr_q    <= 1'b0;
                                vm_ustate_q       <= req_entry_ustate_c;
                                vm_wrote_ustate_q <= 1'b0;
                                acc_q             <= '0;
                                field_q           <= '0;
                            end
                        end else begin
                            state_q <= ST_IDLE;
                        end
                    end

                    ST_CAM_SCAN: begin
                        case (cam_scan_ph_q)
                            3'd0: begin
                                cam_scan_mask_q <= cam_seq_rdata_w[CAM_MATCH_W-1:0];
                                cam_scan_ph_q   <= 3'd1;
                            end
                            3'd1: begin
                                cam_scan_pat_q <= cam_seq_rdata_w[CAM_MATCH_W-1:0];
                                cam_scan_ph_q  <= 3'd2;
                            end
                            3'd2: begin
                                if (cam_scan_hit_c) begin
                                    cam_defer_idx_q   <= cam_scan_idx_q;
                                    cam_defer_len_q   <= cam_scan_win_len_c;
                                    cam_defer_to_vm_q <= cam_to_vm_vec_q[cam_scan_idx_q];
                                    cam_scan_ph_q     <= 3'd3;
                                end else if (cam_scan_more_c) begin
                                    cam_scan_idx_q   <= cam_scan_next_idx_c;
                                    cam_scan_rem_q   <= cam_scan_rem_q & ~(CAM_ENTRIES'(1) << cam_scan_next_idx_c);
                                    cam_scan_trunc_q <= cam_scan_trunc_q | cam_scan_part_trunc_c;
                                    cam_scan_ph_q    <= 3'd0;
                                end else if (cam_scan_trunc_q || cam_scan_part_trunc_c) begin
                                    state_q          <= ST_IDLE;
                                    reject_q         <= 1'b1;
                                    used_cam_q       <= 1'b0;
                                    fault_code_q     <= FAULT_PARSE_TRUNCATED;
                                    reject_ctr_q     <= reject_ctr_q + 32'd1;
                                    cam_scan_trunc_q <= 1'b0;
                                    cam_scan_ph_q    <= 3'd0;
                                end else begin
                                    // All populated CAM rules missed -> Tier 3 Bounded ParseVM fallback
                                    state_q           <= ST_VM_RUN;
                                    pc_q              <= {PC_W{1'b0}};
                                    ptr_q             <= 5'd0;
                                    step_cnt_q        <= 8'd0;
                                    pred_q            <= 1'b0;
                                    vm_insn_len_q     <= 5'd0;
                                    varint_active_q   <= 1'b0;
                                    varint_cnt_q      <= 4'd0;
                                    vec_scan_active_q <= 1'b0;
                                    pfx_flags_q       <= 16'd0;
                                    pfx_cnt_q         <= 3'd0;
                                    vec_lane_hint_q   <= 8'd0;
                                    vm_field3_wr_q    <= 1'b0;
                                    vm_ustate_q       <= cur_entry_ustate_q;
                                    vm_wrote_ustate_q <= 1'b0;
                                    acc_q             <= '0;
                                    field_q           <= '0;
                                    cam_scan_ph_q     <= 3'd0;
                                end
                            end
                            3'd3: begin
                                cam_scan_ph_q <= 3'd4;
                            end
                            default: begin // 3'd4: sw4 (imm) latched -> complete in ST_CAM_DEFER
                                state_q       <= ST_CAM_DEFER;
                                cam_scan_ph_q <= 3'd0;
                            end
                        endcase
                    end

                    ST_VM_WAIT_WIN: begin
                        if (chunk_ack_i) begin
                            state_q       <= ST_VM_RUN;
                            win_bytes_q   <= bytes_i;
                            valid_bytes_q <= (valid_bytes_i > 5'd16) ? 5'd16 : valid_bytes_i;
                            wait_more_q   <= 1'b0;
                        end
                    end

                    ST_VM_RUN: begin
                        if (vm_step_accept_c) begin
                            if (({1'b0, stream_bytes_q} + {3'b000, vm_accept_len_c}) > {1'b0, MAX_STREAM_BYTES}) begin
                                state_q           <= ST_IDLE;
                                reject_q          <= 1'b1;
                                used_cam_q        <= 1'b0;
                                fault_code_q      <= FAULT_PARSE_STEP_LIMIT;
                                reject_ctr_q      <= reject_ctr_q + 32'd1;
                                step_cnt_q        <= 8'd0;
                                varint_active_q   <= 1'b0;
                                varint_cnt_q      <= 4'd0;
                                vec_scan_active_q <= 1'b0;
                                stream_bytes_q    <= 7'd0;
                                wait_more_q       <= 1'b0;
                            end else begin
                                state_q             <= ST_IDLE;
                                accept_q            <= 1'b1;
                                used_cam_q          <= 1'b0;
                                insn_len_q          <= vm_accept_len_c;
                                out_total_len_q     <= stream_bytes_q + {2'b00, vm_accept_len_c};
                                template_id_q       <= vm_accept_tpl_c;
                                fault_code_q        <= FAULT_NONE;
                                out_field_q         <= field_q;
                                out_pfx_flags_q     <= pfx_flags_q;
                                out_pfx_cnt_q       <= pfx_cnt_q;
                                out_vec_lane_hint_q <= vec_lane_hint_q;
                                out_field3_wr_q     <= vm_field3_wr_q;
                                out_entry_ustate_q  <= cur_entry_ustate_q;
                                if (vm_wrote_ustate_q) begin
                                    out_exit_ustate_q <= vm_ustate_q;
                                end else if ((ustate_mode_i == 2'd1) && (cur_entry_ustate_q[3:0] != 4'd0)) begin
                                    out_exit_ustate_q <= shift_ustate_pred(cur_entry_ustate_q);
                                end else if ((ustate_mode_i == 2'd2) && cur_entry_ustate_q[0]) begin
                                    out_exit_ustate_q <= 8'd0;
                                end else begin
                                    out_exit_ustate_q <= vm_ustate_q;
                                end
                                out_defer_slot_q    <= (ustate_mode_i == 2'd2) && cur_entry_ustate_q[0];
                                out_defer_br_pc_q   <= defer_br_pc_q;
                                out_defer_tgt_pc_q  <= defer_tgt_pc_q;
                                vm_accept_ctr_q     <= vm_accept_ctr_q + 32'd1;
                                step_cnt_q          <= 8'd0;
                                varint_active_q     <= 1'b0;
                                varint_cnt_q        <= 4'd0;
                                vec_scan_active_q   <= 1'b0;
                                stream_bytes_q      <= 7'd0;
                                wait_more_q         <= 1'b0;
                            end
                        end else if (vm_step_reject_c) begin
                            if (chunk_ready_i && (vm_step_fault_c == FAULT_PARSE_TRUNCATED) &&
                                (valid_bytes_q == 5'd16) && (ptr_q != 5'd0)) begin
                                if (({1'b0, stream_bytes_q} + {3'b000, ptr_q}) >= {1'b0, MAX_STREAM_BYTES}) begin
                                    state_q           <= ST_IDLE;
                                    reject_q          <= 1'b1;
                                    used_cam_q        <= 1'b0;
                                    fault_code_q      <= FAULT_PARSE_STEP_LIMIT;
                                    reject_ctr_q      <= reject_ctr_q + 32'd1;
                                    step_cnt_q        <= 8'd0;
                                    varint_active_q   <= 1'b0;
                                    varint_cnt_q      <= 4'd0;
                                    vec_scan_active_q <= 1'b0;
                                    stream_bytes_q    <= 7'd0;
                                    wait_more_q       <= 1'b0;
                                end else begin
                                    // Slide 16B window forward by ptr_q bytes and continue in-place!
                                    state_q        <= ST_VM_WAIT_WIN;
                                    chunk_req_q    <= 1'b1;
                                    chunk_bytes_q  <= ptr_q;
                                    stream_bytes_q <= stream_bytes_q + {2'b00, ptr_q};
                                    ptr_q          <= 5'd0;
                                    vm_insn_len_q  <= 5'd0;
                                    wait_more_q    <= 1'b0;
                                end
                            end else if (chunk_ready_i && (vm_step_fault_c == FAULT_PARSE_TRUNCATED) &&
                                         (stream_bytes_q != 7'd0) && (valid_bytes_q < 5'd16)) begin
                                // Subsequent chunk needs another beat in the current window (or page fault!)
                                state_q     <= ST_VM_WAIT_WIN;
                                chunk_req_q <= 1'b0;
                                wait_more_q <= 1'b1;
                            end else begin
                                state_q           <= ST_IDLE;
                                reject_q          <= 1'b1;
                                used_cam_q        <= 1'b0;
                                fault_code_q      <= vm_step_fault_c;
                                reject_ctr_q      <= reject_ctr_q + 32'd1;
                                step_cnt_q        <= 8'd0;
                                varint_active_q   <= 1'b0;
                                varint_cnt_q      <= 4'd0;
                                vec_scan_active_q <= 1'b0;
                                stream_bytes_q    <= 7'd0;
                                wait_more_q       <= 1'b0;
                            end
                        end else begin
                            pc_q              <= vm_next_pc_c;
                            ptr_q             <= vm_next_ptr_c;
                            pred_q            <= vm_next_pred_c;
                            vm_insn_len_q     <= vm_next_len_c;
                            varint_active_q   <= vm_next_varint_active_c;
                            varint_cnt_q      <= vm_next_varint_cnt_c;
                            vec_scan_active_q <= vm_next_vec_scan_c;
                            pfx_flags_q       <= vm_next_pfx_flags_c;
                            pfx_cnt_q         <= vm_next_pfx_cnt_c;
                            vec_lane_hint_q   <= vm_next_vec_hint_c;
                            vm_ustate_q       <= vm_next_ustate_c;
                            if (vm_wr_ustate_c) begin
                                vm_wrote_ustate_q <= 1'b1;
                            end
                            step_cnt_q        <= step_cnt_q + 8'd1;
                            if (vm_wr_acc_c) begin
                                case (vm_wr_acc_idx_c)
                                    2'd0:    acc_q[0] <= vm_wr_acc_val_c;
                                    2'd1:    acc_q[1] <= vm_wr_acc_val_c;
                                    2'd2:    acc_q[2] <= vm_wr_acc_val_c;
                                    default: acc_q[3] <= vm_wr_acc_val_c;
                                endcase
                            end
                            if (vm_wr_field_c) begin
                                case (vm_wr_field_idx_c)
                                    2'd0:    field_q[0] <= vm_wr_field_val_c;
                                    2'd1:    field_q[1] <= vm_wr_field_val_c;
                                    2'd2:    field_q[2] <= vm_wr_field_val_c;
                                    default: begin
                                        field_q[3]     <= vm_wr_field_val_c;
                                        vm_field3_wr_q <= 1'b1;
                                    end
                                endcase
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

    // -------------------------------------------------------------------------
    // Output Muxing & Full-Rate Checkpointed `parse_ustate_q` Maintenance
    // -------------------------------------------------------------------------
    logic        fast_comb_accept_c;
    logic [7:0]  fast_comb_exit_ustate_c;
    logic [7:0]  eff_accept_entry_ustate_c;
    logic        eff_defer_slot_active_c;
    logic [63:0] eff_defer_br_pc_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] eff_defer_tgt_pc_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [63:0] raw_field2_c;
    logic [63:0] raw_field3_c;

    assign fast_comb_accept_c = lut_eval_accept_c || cam_defer_accept_c;
    assign fast_comb_exit_ustate_c =
        ((ustate_mode_i == 2'd1) && (cur_entry_ustate_q[3:0] != 4'd0))
            ? shift_ustate_pred(cur_entry_ustate_q)
            : (((ustate_mode_i == 2'd2) && cur_entry_ustate_q[0])
               ? 8'd0 : cur_entry_ustate_q);

    assign eff_accept_entry_ustate_c = fast_comb_accept_c ? cur_entry_ustate_q      : out_entry_ustate_q;
    assign eff_accept_exit_ustate_c  = fast_comb_accept_c ? fast_comb_exit_ustate_c : out_exit_ustate_q;
    assign eff_defer_slot_active_c   = (fast_comb_accept_c || lut_eval_reject_c)
                                       ? ((ustate_mode_i == 2'd2) && cur_entry_ustate_q[0])
                                       : (accept_q ? out_defer_slot_q
                                                   : ((ustate_mode_i == 2'd2) && defer_active_q));
    assign eff_defer_br_pc_c         = (accept_q && out_defer_slot_q) ? out_defer_br_pc_q  : defer_br_pc_q;
    assign eff_defer_tgt_pc_c        = (accept_q && out_defer_slot_q) ? out_defer_tgt_pc_q : defer_tgt_pc_q;

    // Runs at full 1x core clock (`clk_i`) so warm DµC hits, branch checkpoints,
    // and mispredict/exception rollbacks update `parse_ustate_q` in 1 cycle!
    always_ff @(posedge clk_i) begin : ff_ustate_ckpt
        if (!rst_n_i) begin
            parse_ustate_q <= 8'd0;
            arch_ustate_q  <= 8'd0;
            ckpt_ustate_q  <= '0;
            defer_active_q <= 1'b0;
            defer_br_pc_q  <= 64'd0;
            defer_tgt_pc_q <= 64'd0;
        end else begin
            logic [7:0] next_us_v;
            next_us_v = parse_ustate_q;

            if (cfg_clear_all_i || (ustate_mode_i == 2'd0)) begin
                next_us_v      = 8'd0;
                arch_ustate_q  <= 8'd0;
                ckpt_ustate_q  <= '0;
                defer_active_q <= 1'b0;
            end else if (rollback_valid_i) begin
                next_us_v      = rollback_to_arch_i ? arch_ustate_q : ckpt_ustate_q[rollback_ckpt_id_i];
                defer_active_q <= 1'b0;
            end else if (abort_i) begin
                next_us_v      = arch_ustate_q;
                defer_active_q <= 1'b0;
            end else if (ustate_ext_we_i) begin
                next_us_v      = ustate_ext_wdata_i;
                defer_active_q <= (ustate_mode_i == 2'd2) && ustate_ext_wdata_i[0];
            end else if (cold_en_i && (accept_q || fast_comb_accept_c)) begin
                next_us_v = eff_accept_exit_ustate_c;
                if (ustate_mode_i == 2'd2) begin
                    if (!eff_accept_entry_ustate_c[0] && eff_accept_exit_ustate_c[0]) begin
                        defer_active_q <= 1'b1;
                        defer_br_pc_q  <= req_pc_q;
                        defer_tgt_pc_q <= req_pc_q + {59'd0, insn_len_o} + field1_o;
                    end else if (eff_accept_entry_ustate_c[0]) begin
                        defer_active_q <= 1'b0;
                    end
                end
            end

            parse_ustate_q <= next_us_v;
            if (ckpt_save_i && !rollback_valid_i && !abort_i && !cfg_clear_all_i) begin
                ckpt_ustate_q[ckpt_save_id_i] <= next_us_v;
            end
            if (arch_commit_i && !cfg_clear_all_i) begin
                arch_ustate_q <= next_us_v;
            end
        end
    end

    assign req_ready_o              = !abort_i &&
                                      ((state_q == ST_IDLE) ||
                                       ((state_q == ST_LUT_EVAL) && !lut_to_vm_c) ||
                                       ((state_q == ST_CAM_DEFER) && !cam_defer_to_vm_q));
    assign accept_o                 = accept_q || fast_comb_accept_c;
    assign reject_o                 = reject_q || lut_eval_reject_c;
    assign busy_o                   = (state_q == ST_VM_RUN) ||
                                      (state_q == ST_VM_WAIT_WIN) ||
                                      (state_q == ST_CAM_SCAN) ||
                                      ((state_q == ST_LUT_EVAL) && lut_to_vm_c) ||
                                      ((state_q == ST_CAM_DEFER) && cam_defer_to_vm_q);
    assign used_cam_o               = fast_comb_accept_c ? 1'b1
                                    : (lut_eval_reject_c ? 1'b0 : used_cam_q);
    assign insn_len_o               = lut_eval_accept_c  ? lut_len_c
                                    : (cam_defer_accept_c ? cam_defer_len_q : insn_len_q);
    assign chunk_req_o              = chunk_req_q;
    assign chunk_bytes_o            = chunk_bytes_q;
    assign chunk_active_o           = (state_q == ST_VM_WAIT_WIN) || (stream_bytes_q != 7'd0);
    assign need_more_o              = (state_q == ST_VM_WAIT_WIN) && !chunk_req_q && wait_more_q;
    assign total_insn_len_o         = lut_eval_accept_c   ? {2'b00, lut_len_c}
                                    : (cam_defer_accept_c ? {2'b00, cam_defer_len_q} : out_total_len_q);
    assign template_id_o            = lut_eval_accept_c  ? lut_tpl_c
                                    : (cam_defer_accept_c ? cam_tpl_c : template_id_q);
    assign field0_o                 = fast_comb_accept_c ? shared_field_c[0] : out_field_q[0];
    assign field1_o                 = fast_comb_accept_c ? shared_field_c[1] : out_field_q[1];
    assign raw_field2_c             = fast_comb_accept_c ? shared_field_c[2] : out_field_q[2];
    assign raw_field3_c             = fast_comb_accept_c
                                      ? shared_field_c[3]
                                      : ((pvm_v2_meta_en_i && !pkt_fast_en_i && !out_field3_wr_q)
                                         ? {36'd0, out_vec_lane_hint_q, out_pfx_cnt_q, out_pfx_flags_q[5], out_pfx_flags_q}
                                         : out_field_q[3]);
    assign field2_o                 = ustate_bus_en_i ? eff_defer_br_pc_c : raw_field2_c;
    assign field3_o                 = ustate_bus_en_i
                                      ? {eff_accept_exit_ustate_c, eff_accept_entry_ustate_c,
                                         parse_ustate_q, eff_defer_slot_active_c,
                                         (fast_comb_accept_c ? 8'd0 : out_vec_lane_hint_q),
                                         raw_field3_c[30:0]}
                                      : raw_field3_c;
    assign fault_code_o             = fast_comb_accept_c ? FAULT_NONE
                                    : (lut_eval_reject_c ? FAULT_PARSE_TRUNCATED : fault_code_q);
    assign step_cnt_o               = step_cnt_q;
    assign vm_running_o             = (state_q == ST_VM_RUN);
    assign vm_accepted_this_cycle_o = vm_step_accept_c;
    assign o_cam_hit_ctr_o          = cam_hit_ctr_q;
    assign o_vm_accept_ctr_o        = vm_accept_ctr_q;
    assign o_reject_ctr_o           = reject_ctr_q;
`ifdef MOSAIC_CHIMERA_PARSEVM_EXT_PORTS
    assign pfx_flags_o              = fast_comb_accept_c ? 16'd0 : out_pfx_flags_q;
    assign pfx_cnt_o                = fast_comb_accept_c ? 3'd0  : out_pfx_cnt_q;
    assign sec_table_o              = fast_comb_accept_c ? 1'b0  : out_pfx_flags_q[5];
    assign vec_lane_hint_o          = fast_comb_accept_c ? 8'd0  : out_vec_lane_hint_q;
    assign guest_len_o              = (insn_len_o > 5'd15) ? 4'd15 : insn_len_o[3:0];
    assign parse_ustate_o           = parse_ustate_q;
    assign accept_ustate_entry_o    = eff_accept_entry_ustate_c;
    assign accept_ustate_exit_o     = eff_accept_exit_ustate_c;
    assign defer_slot_active_o      = eff_defer_slot_active_c;
    assign defer_br_pc_o            = eff_defer_br_pc_c;
    assign defer_tgt_pc_o           = eff_defer_tgt_pc_c;
`endif

endmodule : mosaic_chimera_parsevm

`default_nettype wire
