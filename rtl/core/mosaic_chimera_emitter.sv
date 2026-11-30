// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Project Chimera v2 Native Out-of-Order Micro-Op Emitter
// (`mosaic_chimera_emitter`).
//
// Architectural highlights:
//   * Strictly R01-compliant: ZERO hardcoded external ISA opcodes anywhere in
//     RTL. All translation templates are pack-loaded into `EMIT_W` replicated
//     reset-free 1RW synchronous template SRAM banks (`tpl_mem_q`, clock-only
//     `always_ff`, clean Yosys `$mem_v2` 1RW SRAM inference and Slang
//     `[RegisterHasNoReset]` PASS).
//   * Zero duplicate Guest Int/FP/Vec RFs and zero duplicate FPU: emits 2..4
//     native RVA23 micro-ops/cycle (`EMIT_W = 4` default) directly toward
//     `Chimera-DuC` / `mosaic_rename`, targeting native RVA23 ALU, Zba/Zbb/Zbs,
//     Zicond, Zfa, Zacas/Zabha/Zalasr + Ztso, RVV 1.0 (`v128`), and renamed
//     `aux6` flags.
//   * Hardware Virtual-Stack-to-PRF Mapper (`Stack-RAT` / `TOS-Cache`):
//     - Tracks `sp_depth_q` (`0..STACK_DEPTH`, default `0..16`) and maps virtual
//       stack slots `S[0..15]` + frame locals `L[0..15]` directly onto MosaicRV
//       architectural (`x8..x23` / `f8..f23` / `v8..v23`) and transient
//       `TempSSA[0..15]` (`32..47`) register indices.
//     - Stack-folding fusion collapses `push_local(a) + push_local(b) + binop +
//       pop_local(c)` and `push_local(a) + push_imm(k) + alu_binop + pop_local(c)`
//       into 1 single native register-to-register RVA23 micro-op.
//     - O(1) 1-cycle branch-checkpoint & exception rollback (`I04-I06`) plus
//       clean overflow/underflow spill/fill trap signaling.
//   * Zero-Cycle Parallel Hardware Linear-Memory Sandbox Bounds Guard:
//     - Dedicated `linmem_base_q[63:0]` + `linmem_limit_q[63:0]` registers.
//     - Parallel per-lane 66-bit wrap-safe bounds check (`{2'b0, base_off} +
//       {2'b0, static_off} + {60'd0, access_bytes} <= {2'b0, linmem_limit_q}`)
//       BEFORE issuing any memory/AMO micro-op; traps OOB immediately with
//       zero speculative store/MMIO leak.
//   * AtomicMacro framing (`I04-I06`):
//     - Emits `{macro_first, macro_last}` boundary tags on every emitted micro-op
//       and strictly forbids non-atomic store/AMO/MMIO release before `macro_last`.
//   * Default RVA23 (`mode_key_i == 8'd0`) zero-overhead native bypass: clock-gates
//     template SRAM reads and emits zero Chimera micro-ops or traps.
//
// Active negative-control mutant (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK

`resetall
`default_nettype none
`include "mosaic_pkg.sv"

module mosaic_chimera_emitter #(
    parameter int unsigned EMIT_W      = 4,
    parameter int unsigned TPL_DEPTH   = 256,
    parameter int unsigned STACK_DEPTH = 16,
    parameter int unsigned LOCAL_DEPTH = 16,
    parameter int unsigned CKPT_N      = 4,
    localparam int unsigned TPL_IDX_W  = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH),
    localparam int unsigned SP_W       = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W     = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N)
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // Mode, lifecycle & backpressure controls
    input  logic [7:0]                      mode_key_i,
    input  logic                            active_valid_i,
    input  logic                            chimera_entered_i,
    input  logic                            ztso_en_i,
    input  logic                            stack_rat_en_i,
    input  logic                            linmem_guard_en_i,
    input  logic                            flush_i,
    input  logic                            out_ready_i,

    // Pack-loaded 1RW template SRAM programming port (R01)
    input  logic                            cfg_clear_all_i,
    input  logic                            cfg_tpl_we_i,
    input  logic [TPL_IDX_W-1:0]            cfg_tpl_idx_i,
    input  logic [63:0]                     cfg_tpl_wdata_i,

    // Linear-memory sandbox bounds configuration port
    input  logic                            linmem_cfg_we_i,
    input  logic                            linmem_cfg_en_i,
    input  logic [63:0]                     linmem_base_i,
    input  logic [63:0]                     linmem_limit_i,

    // O(1) Stack-RAT checkpoint, commit & rollback port (I04-I06)
    input  logic                            ckpt_save_i,
    input  logic [CKPT_W-1:0]               ckpt_save_id_i,
    input  logic                            arch_commit_i,
    input  logic                            rollback_valid_i,
    input  logic                            rollback_to_arch_i,
    input  logic [CKPT_W-1:0]               rollback_ckpt_id_i,

    // Incoming decoded guest-template bundle (up to EMIT_W ops/cycle)
    input  logic [EMIT_W-1:0]               in_valid_i,
    output logic                            in_ready_o,
    input  logic [EMIT_W*TPL_IDX_W-1:0]     in_tpl_id_i,
    input  logic [EMIT_W*64-1:0]            in_pc_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [EMIT_W*5-1:0]             in_len_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [EMIT_W*64-1:0]            in_field0_i,
    input  logic [EMIT_W*64-1:0]            in_field1_i,

    // Emitted native RVA23 micro-op bundle (EMIT_W lanes/cycle)
    output logic [EMIT_W-1:0]               emit_valid_o,
    output logic [EMIT_W*3-1:0]             emit_class_o,
    output logic [EMIT_W*2-1:0]             emit_domain_o,
    output logic [EMIT_W*6-1:0]             emit_rd_o,
    output logic [EMIT_W*6-1:0]             emit_rs1_o,
    output logic [EMIT_W*6-1:0]             emit_rs2_o,
    output logic [EMIT_W*6-1:0]             emit_rs3_o,
    output logic [EMIT_W*64-1:0]            emit_imm_o,
    output logic [EMIT_W*64-1:0]            emit_pc_o,
    output logic [EMIT_W*6-1:0]             emit_op_o,
    output logic [EMIT_W*3-1:0]             emit_mem_size_o,
    output logic [EMIT_W-1:0]               emit_use_imm_o,
    output logic [EMIT_W-1:0]               emit_is_amo_o,
    output logic [EMIT_W-1:0]               emit_amo_aq_o,
    output logic [EMIT_W-1:0]               emit_amo_rl_o,
    output logic [EMIT_W-1:0]               emit_ztso_o,
    output logic [EMIT_W-1:0]               emit_is_mmio_o,
    output logic [EMIT_W-1:0]               emit_is_linmem_o,
    output logic [EMIT_W-1:0]               emit_bounds_ok_o,
    output logic [EMIT_W-1:0]               emit_is_ext_alu_o,
    output logic [EMIT_W-1:0]               emit_wr_aux6_o,
    output logic [EMIT_W-1:0]               emit_rd_aux6_o,
    output logic [EMIT_W-1:0]               emit_op_flag0_o,
    output logic [EMIT_W-1:0]               emit_op_flag1_o,
    output logic [EMIT_W*3-1:0]             emit_aux_ctrl_o,
    output logic [EMIT_W-1:0]               emit_macro_first_o,
    output logic [EMIT_W-1:0]               emit_macro_last_o,
    output logic [EMIT_W-1:0]               emit_store_auth_o,

    // Status, trap & Stack-RAT observability outputs
    output logic                            native_bypass_o,
    output logic                            macro_inflight_o,
    output logic                            macro_open_o,
    output logic                            trap_valid_o,
    output logic [7:0]                      trap_code_o,
    output logic [63:0]                     trap_pc_o,
    output logic [63:0]                     trap_tval_o,
    output logic [SP_W-1:0]                 sp_depth_o,
    output logic [SP_W-1:0]                 arch_sp_depth_o,
    output logic [5:0]                      tos_reg_o,
    output logic [CKPT_N-1:0]               ckpt_valid_o,
    output logic [63:0]                     linmem_base_o,
    output logic [63:0]                     linmem_limit_o,
    output logic                            linmem_en_o,

    // Performance & security telemetry counters
    output logic [31:0]                     o_guest_op_ctr_o,
    output logic [31:0]                     o_emit_uop_ctr_o,
    output logic [31:0]                     o_fold_ctr_o,
    output logic [31:0]                     o_oob_trap_ctr_o,
    output logic [31:0]                     o_rollback_ctr_o,

    // Read-only Stage-1 & Stack-RAT observability taps (zero extra logic)
    output logic [EMIT_W-1:0]               f_s1_valid_o,
    output logic [EMIT_W-1:0]               f_s1_tpl_ok_o,
    output logic                            f_s1_advance_o,
    output logic [EMIT_W*64-1:0]            f_s1_tpl_rdata_o,
    output logic [EMIT_W*64-1:0]            f_s1_f0_o,
    output logic [EMIT_W*64-1:0]            f_s1_f1_o,
    output logic [STACK_DEPTH*6-1:0]        f_stack_rat_o,
    output logic [STACK_DEPTH*2-1:0]        f_stack_dom_o,
    output logic [STACK_DEPTH*6-1:0]        f_arch_rat_o,
    output logic [STACK_DEPTH*2-1:0]        f_arch_dom_o,
    output logic [CKPT_N*SP_W-1:0]          f_ckpt_sp_o,
    output logic [CKPT_N*STACK_DEPTH*6-1:0] f_ckpt_rat_o,
    output logic [CKPT_N*STACK_DEPTH*2-1:0] f_ckpt_dom_o
);

    // -------------------------------------------------------------------------
    // Native RVA23 uop classes (matching mosaic_uop_pkg::uop_class_e + UOP_VEC)
    // -------------------------------------------------------------------------
    localparam logic [2:0] UOP_ALU    = 3'd0;
    localparam logic [2:0] UOP_BRANCH = 3'd1;
    localparam logic [2:0] UOP_MULDIV = 3'd2;
    localparam logic [2:0] UOP_LOAD   = 3'd3;
    localparam logic [2:0] UOP_STORE  = 3'd4;
    localparam logic [2:0] UOP_SYSTEM = 3'd5;
    localparam logic [2:0] UOP_FP     = 3'd6;
    localparam logic [2:0] UOP_VEC    = 3'd7;

    // Register domains
    localparam logic [1:0] DOM_INT  = 2'd0;
    localparam logic [1:0] DOM_FP   = 2'd1;
    localparam logic [1:0] DOM_VEC  = 2'd2;

    // Generic pack-loaded template kinds (strictly R01 ISA-agnostic)
    localparam logic [3:0] TPL_NOP          = 4'd0;
    localparam logic [3:0] TPL_PUSH_LOCAL   = 4'd1;
    localparam logic [3:0] TPL_POP_LOCAL    = 4'd2;
    localparam logic [3:0] TPL_TEE_LOCAL    = 4'd3;
    localparam logic [3:0] TPL_PUSH_IMM     = 4'd4;
    localparam logic [3:0] TPL_STACK_OP     = 4'd5;
    localparam logic [3:0] TPL_ALU          = 4'd6;
    localparam logic [3:0] TPL_MULDIV       = 4'd7;
    localparam logic [3:0] TPL_FP           = 4'd8;
    localparam logic [3:0] TPL_VEC          = 4'd9;
    localparam logic [3:0] TPL_LINMEM_LOAD  = 4'd10;
    localparam logic [3:0] TPL_LINMEM_STORE = 4'd11;
    localparam logic [3:0] TPL_LINMEM_AMO   = 4'd12;
    localparam logic [3:0] TPL_BRANCH       = 4'd13;
    localparam logic [3:0] TPL_REG_DIRECT   = 4'd14;
    localparam logic [3:0] TPL_TRAP         = 4'd15;

    // Generic stack-manipulation subops for TPL_STACK_OP
    localparam logic [5:0] STK_DROP   = 6'd0;
    localparam logic [5:0] STK_DUP    = 6'd1;
    localparam logic [5:0] STK_SWAP   = 6'd2;
    localparam logic [5:0] STK_SELECT = 6'd3; // Branchless RVA23 Zicond select

    // Memory access size codes (SZ_BYTE..SZ_DBL + 16B v128)
    localparam logic [2:0] MSZ_1B  = 3'd0;
    localparam logic [2:0] MSZ_2B  = 3'd1;
    localparam logic [2:0] MSZ_4B  = 3'd2;
    localparam logic [2:0] MSZ_8B  = 3'd3;
    localparam logic [2:0] MSZ_16B = 3'd4;

    // Trap / fault codes
    localparam logic [7:0] FAULT_NONE              = 8'd0;
    localparam logic [7:0] FAULT_GUEST_TRAP        = 8'd10;
    localparam logic [7:0] FAULT_EMIT_UNDEF_TPL    = 8'd20;
    localparam logic [7:0] FAULT_STACK_UNDERFLOW   = 8'd21;
    localparam logic [7:0] FAULT_STACK_OVERFLOW    = 8'd22;
    localparam logic [7:0] FAULT_ATOMIC_MACRO_VIOL = 8'd23;
    localparam logic [7:0] FAULT_LINMEM_OOB        = 8'd24;
    localparam logic [7:0] FAULT_EMIT_SLOT_OVF     = 8'd25;

    // Internal lane emit modes (for single-pass final compactor)
    localparam logic [1:0] LEMIT_NONE   = 2'd0;
    localparam logic [1:0] LEMIT_ONE    = 2'd1;
    localparam logic [1:0] LEMIT_COW2   = 2'd2; // 2-uop copy-on-write alias save + local write
    localparam logic [1:0] LEMIT_ZIC3   = 2'd3; // 3-uop Zicond select AtomicMacro

    localparam logic [5:0] LOCAL_REG_BASE = 6'd8;
    localparam int unsigned SLOT_IDX_W    = (EMIT_W <= 1) ? 1 : $clog2(EMIT_W);
    localparam int unsigned STACK_IDX_W   = (STACK_DEPTH <= 1) ? 1 : $clog2(STACK_DEPTH);
    localparam int unsigned LOCAL_IDX_W   = (LOCAL_DEPTH <= 1) ? 1 : $clog2(LOCAL_DEPTH);
    localparam int unsigned RAT_VEC_W     = STACK_DEPTH * 6;
    localparam int unsigned DOM_VEC_W     = STACK_DEPTH * 2;

`ifdef MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK
    localparam logic MUT_SKIP_BOUNDS_CHECK = 1'b1;
`else
    localparam logic MUT_SKIP_BOUNDS_CHECK = 1'b0;
`endif

    // -------------------------------------------------------------------------
    // Compact constant-sliced helpers (ZERO $mul, ZERO $shift)
    // -------------------------------------------------------------------------
    function automatic logic [5:0] local_reg_id(input logic [LOCAL_IDX_W-1:0] idx);
        local_reg_id = LOCAL_REG_BASE + {{(6-LOCAL_IDX_W){1'b0}}, idx};
    endfunction

    function automatic logic [5:0] temp_reg_id(input logic [3:0] tid);
        temp_reg_id = {2'b10, tid};
    endfunction

    function automatic logic [5:0] mem_access_bytes(input logic [2:0] sz);
        case (sz)
            MSZ_1B:  mem_access_bytes = 6'd1;
            MSZ_2B:  mem_access_bytes = 6'd2;
            MSZ_4B:  mem_access_bytes = 6'd4;
            MSZ_8B:  mem_access_bytes = 6'd8;
            MSZ_16B: mem_access_bytes = 6'd16;
            default: mem_access_bytes = 6'd0;
        endcase
    endfunction

    function automatic logic [5:0] rat_get(
        input logic [RAT_VEC_W-1:0]   vec,
        input logic [STACK_IDX_W-1:0] idx
    );
        logic [5:0] r;
        r = 6'd0;
        for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
            if (idx == STACK_IDX_W'(s)) r = vec[s*6 +: 6];
        end
        rat_get = r;
    endfunction

    function automatic logic [1:0] dom_get(
        input logic [DOM_VEC_W-1:0]   vec,
        input logic [STACK_IDX_W-1:0] idx
    );
        logic [1:0] r;
        r = DOM_INT;
        for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
            if (idx == STACK_IDX_W'(s)) r = vec[s*2 +: 2];
        end
        dom_get = r;
    endfunction

    // -------------------------------------------------------------------------
    // Resettable control, linear-memory bounds & packed Stack-RAT state
    // -------------------------------------------------------------------------
    logic [TPL_DEPTH-1:0]         tpl_valid_q;

    logic                         linmem_en_q;
    logic [63:0]                  linmem_base_q;
    logic [63:0]                  linmem_limit_q;

    logic [EMIT_W-1:0]            s1_valid_q;
    logic [EMIT_W-1:0]            s1_tpl_ok_q;
    logic                         macro_open_q;

    logic [SP_W-1:0]              sp_depth_q;
    logic [3:0]                   temp_alloc_ptr_q;
    logic [RAT_VEC_W-1:0]         stack_rat_q;
    logic [DOM_VEC_W-1:0]         stack_dom_q;

    logic [SP_W-1:0]              arch_sp_depth_q;
    logic [3:0]                   arch_temp_ptr_q;
    logic [RAT_VEC_W-1:0]         arch_rat_q;
    logic [DOM_VEC_W-1:0]         arch_dom_q;

    logic [CKPT_N-1:0]            ckpt_valid_q;
    logic [CKPT_N*SP_W-1:0]       ckpt_sp_q;
    logic [CKPT_N*4-1:0]          ckpt_temp_q;
    logic [CKPT_N*RAT_VEC_W-1:0]  ckpt_rat_q;
    logic [CKPT_N*DOM_VEC_W-1:0]  ckpt_dom_q;

    logic [31:0]                  guest_op_ctr_q;
    logic [31:0]                  emit_uop_ctr_q;
    logic [31:0]                  fold_ctr_q;
    logic [31:0]                  oob_trap_ctr_q;
    logic [31:0]                  rollback_ctr_q;

    // -------------------------------------------------------------------------
    // Stage 0 handshake & Replicated 1RW Template SRAMs (`EMIT_W` x `$mem_v2`)
    // -------------------------------------------------------------------------
    logic                         native_bypass_c;
    logic                         s1_any_valid_c;
    logic                         s1_advance_c;
    logic                         s0_can_accept_c;
    logic                         trap_any_c;

    logic [EMIT_W*64-1:0]         s1_pc_w;
    logic [EMIT_W*64-1:0]         s1_f0_w;
    logic [EMIT_W*64-1:0]         s1_f1_w;
    logic [EMIT_W*TPL_IDX_W-1:0]  s1_tpl_id_w;
    logic [EMIT_W*64-1:0]         tpl_rdata_w;

    // Parallel per-lane pre-decoded fields & 66-bit bounds check results
    logic [EMIT_W-1:0]            p_is_linmem_w;
    logic [EMIT_W-1:0]            p_oob_w;
    logic [EMIT_W-1:0]            p_side_eff_w;
    logic [EMIT_W*64-1:0]         p_off_sum_w;
    logic [EMIT_W*64-1:0]         p_lane_imm_w;

    assign native_bypass_c = (mode_key_i == 8'd0);
    assign s1_any_valid_c  = |s1_valid_q;
    assign s1_advance_c    = s1_any_valid_c && !native_bypass_c &&
                             !flush_i && !rollback_valid_i && !cfg_clear_all_i &&
                             (out_ready_i || trap_any_c);
    assign s0_can_accept_c = !native_bypass_c && active_valid_i && chimera_entered_i &&
                             !cfg_tpl_we_i && !flush_i && !rollback_valid_i && !cfg_clear_all_i &&
                             (!s1_any_valid_c || s1_advance_c);
    assign in_ready_o      = s0_can_accept_c;

    for (genvar b = 0; b < EMIT_W; b++) begin : g_tpl_bank
        (* ram_style = "block" *) logic [63:0] tpl_mem_q [TPL_DEPTH];
        logic [63:0]           bank_rdata_q;
        logic [63:0]           lane_pc_q;
        logic [63:0]           lane_f0_q;
        logic [63:0]           lane_f1_q;
        logic [TPL_IDX_W-1:0]  lane_tpl_id_q;
        logic [TPL_IDX_W-1:0]  bank_in_id_c;
        logic [TPL_IDX_W-1:0]  bank_addr_c;
        logic                  bank_re_c;

        // Parallel bounds-guard & immediate wires for lane b
        logic [3:0]            b_kind_c;
        logic                  b_use_imm_c;
        logic [2:0]            b_aux_ctrl_c;
        logic                  b_is_mmio_c;
        logic [31:0]           b_imm32_c;
        logic [5:0]            b_acc_bytes_c;
        logic [63:0]           b_static_off_c;
        logic [64:0]           b_off_sum_c;
        logic [65:0]           b_end_off_c;
        logic                  b_is_linmem_c;
        logic                  b_oob_c;
        logic [63:0]           b_ea_c;

        assign bank_in_id_c = in_tpl_id_i[b*TPL_IDX_W +: TPL_IDX_W];
        assign bank_addr_c  = cfg_tpl_we_i ? cfg_tpl_idx_i : bank_in_id_c;
        assign bank_re_c    = s0_can_accept_c && in_valid_i[b];

        // Clock-only UNRESET 1RW synchronous template SRAM (`$mem_v2`, [RegisterHasNoReset] clean)
        always_ff @(posedge clk_i) begin : ff_tpl_sram
            if (cfg_tpl_we_i) begin
                tpl_mem_q[bank_addr_c] <= cfg_tpl_wdata_i;
            end
            if (bank_re_c) begin
                bank_rdata_q <= tpl_mem_q[bank_addr_c];
            end
        end

        // Unreset Stage-1 payload latch (guarded by reset s1_valid_q[b])
        always_ff @(posedge clk_i) begin : ff_s1_payload
            if (bank_re_c) begin
                lane_pc_q     <= in_pc_i[b*64 +: 64];
                lane_f0_q     <= in_field0_i[b*64 +: 64];
                lane_f1_q     <= in_field1_i[b*64 +: 64];
                lane_tpl_id_q <= bank_in_id_c;
            end
        end

        // Zero-cycle parallel 66-bit wrap-safe Linear-Memory Sandbox Bounds Guard
        assign b_kind_c       = bank_rdata_q[3:0];
        assign b_use_imm_c    = bank_rdata_q[10];
        assign b_aux_ctrl_c   = bank_rdata_q[24:22];
        assign b_is_mmio_c    = bank_rdata_q[26];
        assign b_imm32_c      = bank_rdata_q[63:32];
        assign b_is_linmem_c  = (b_kind_c == TPL_LINMEM_LOAD) ||
                                (b_kind_c == TPL_LINMEM_STORE) ||
                                (b_kind_c == TPL_LINMEM_AMO);
        assign b_acc_bytes_c  = mem_access_bytes(b_aux_ctrl_c);
        assign b_static_off_c = b_use_imm_c ? {32'd0, b_imm32_c} : lane_f1_q;
        assign b_off_sum_c    = {1'b0, lane_f0_q} + {1'b0, b_static_off_c};
        assign b_end_off_c    = {1'b0, b_off_sum_c} + {60'd0, b_acc_bytes_c};
        assign b_ea_c         = linmem_base_q + b_off_sum_c[63:0];
        assign b_oob_c        = (b_is_linmem_c && linmem_guard_en_i && !MUT_SKIP_BOUNDS_CHECK)
                                ? (!linmem_en_q || (b_acc_bytes_c == 6'd0) ||
                                   (b_end_off_c > {2'b00, linmem_limit_q}))
                                : 1'b0;

        assign tpl_rdata_w[b*64 +: 64]               = bank_rdata_q;
        assign s1_pc_w[b*64 +: 64]                   = lane_pc_q;
        assign s1_f0_w[b*64 +: 64]                   = lane_f0_q;
        assign s1_f1_w[b*64 +: 64]                   = lane_f1_q;
        assign s1_tpl_id_w[b*TPL_IDX_W +: TPL_IDX_W] = lane_tpl_id_q;
        assign p_is_linmem_w[b]                      = b_is_linmem_c;
        assign p_oob_w[b]                            = b_oob_c;
        assign p_side_eff_w[b]                       = (b_kind_c == TPL_LINMEM_STORE) ||
                                                       (b_kind_c == TPL_LINMEM_AMO) ||
                                                       b_is_mmio_c;
        assign p_off_sum_w[b*64 +: 64]               = b_off_sum_c[63:0];
        assign p_lane_imm_w[b*64 +: 64]              = b_is_linmem_c ? b_ea_c :
                                                       (b_kind_c == TPL_REG_DIRECT) ? lane_f1_q :
                                                       ((b_kind_c == TPL_PUSH_IMM) || b_use_imm_c)
                                                         ? lane_f0_q
                                                         : {32'd0, b_imm32_c};
    end

    // -------------------------------------------------------------------------
    // Stage 1A: Ultra-lean Per-Lane Stack-RAT & Folding Pass
    //   * ZERO 64-bit muxing inside loop (imm/pc stay indexed by lane id!)
    //   * ONE single Stack-RAT vector update per lane (zero duplicated loops!)
    // -------------------------------------------------------------------------
    logic [EMIT_W*2-1:0]   l_emode_c;      // LEMIT_NONE / ONE / COW2 / ZIC3
    logic [EMIT_W*3-1:0]   l_cls_c;
    logic [EMIT_W*2-1:0]   l_dom_c;
    logic [EMIT_W*6-1:0]   l_rd_c;
    logic [EMIT_W*6-1:0]   l_rs1_c;
    logic [EMIT_W*6-1:0]   l_rs2_c;
    logic [EMIT_W*6-1:0]   l_rs3_c;
    logic [EMIT_W*6-1:0]   l_op_c;
    logic [EMIT_W*3-1:0]   l_msz_c;
    logic [EMIT_W*3-1:0]   l_aux_c;
    logic [EMIT_W*6-1:0]   l_tmp0_c;       // extra TempSSA reg A (CoW save / Zicond tA)
    logic [EMIT_W*6-1:0]   l_tmp1_c;       // extra TempSSA reg B (Zicond tB)
    logic [EMIT_W-1:0]     l_use_imm_c;
    logic [EMIT_W-1:0]     l_imm_prev_c;   // 1 = imm folded from previous lane's f0
    logic [EMIT_W-1:0]     l_is_amo_c;
    logic [EMIT_W-1:0]     l_amo_aq_c;
    logic [EMIT_W-1:0]     l_amo_rl_c;
    logic [EMIT_W-1:0]     l_ztso_c;
    logic [EMIT_W-1:0]     l_is_mmio_c;
    logic [EMIT_W-1:0]     l_is_linmem_c;
    logic [EMIT_W-1:0]     l_bounds_ok_c;
    logic [EMIT_W-1:0]     l_is_ext_alu_c;
    logic [EMIT_W-1:0]     l_wr_aux6_c;
    logic [EMIT_W-1:0]     l_rd_aux6_c;
    logic [EMIT_W-1:0]     l_op_flag0_c;
    logic [EMIT_W-1:0]     l_op_flag1_c;
    logic [EMIT_W-1:0]     l_mfirst_c;
    logic [EMIT_W-1:0]     l_mlast_c;
    logic [EMIT_W-1:0]     l_st_auth_c;

    logic [7:0]            trap_code_c;
    logic [63:0]           trap_pc_c;
    logic [63:0]           trap_tval_c;
    logic                  trap_is_oob_c;

    logic [SP_W-1:0]       next_sp_c;
    logic [3:0]            next_temp_c;
    logic [RAT_VEC_W-1:0]  next_rat_c;
    logic [DOM_VEC_W-1:0]  next_dom_c;
    logic                  next_open_c;

    logic [2:0]            guest_ops_c;
    logic [2:0]            emitted_uops_c;
    logic [3:0]            folds_c;

    always_comb begin : comb_stack_fold
        logic [SP_W-1:0]        cur_sp_v;
        logic [3:0]             cur_temp_v;
        logic [RAT_VEC_W-1:0]   cur_rat_v;
        logic [DOM_VEC_W-1:0]   cur_dom_v;
        logic                   cur_open_v;

        logic [2:0]             out_cnt_v;
        logic                   last_prod_v;
        logic [SLOT_IDX_W-1:0]  last_prod_lane_v;
        logic [5:0]             last_prod_reg_v;
        logic                   last_prod_imm_ok_v;

        // Per-lane decoded scalars
        /* verilator lint_off UNUSEDSIGNAL */
        logic [63:0]            w_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [3:0]             kind_v;
        logic [1:0]             dom_v;
        logic [1:0]             pop_cnt_v;
        logic                   push_en_v;
        logic                   macro_cont_v;
        logic                   use_imm_v;
        logic                   wr_aux6_v;
        logic                   rd_aux6_v;
        logic                   is_ext_alu_v;
        logic                   op_flag0_v;
        logic                   op_flag1_v;
        logic [5:0]             native_op_v;
        logic [2:0]             aux_ctrl_v;
        logic                   ztso_force_v;
        logic                   is_mmio_v;
        logic                   is_sys_v;

        logic                   uses_stack_v;
        logic [SP_W-1:0]        eff_pops_v;
        logic [SP_W-1:0]        eff_pushes_v;
        logic [SP_W-1:0]        after_pop_sp_v;
        logic [SP_W:0]          after_push_sp_v;
        logic [STACK_IDX_W-1:0] idx0_v;
        logic [STACK_IDX_W-1:0] idx1_v;
        logic [STACK_IDX_W-1:0] idx2_v;

        logic [5:0]             s_top0_v;
        logic [5:0]             s_top1_v;
        logic [5:0]             s_top2_v;
        logic [1:0]             d_top0_v;
        logic [1:0]             d_top1_v;
        logic [5:0]             rs1_v;
        logic [5:0]             rs2_v;
        logic [5:0]             rs3_v;
        logic [5:0]             dst_reg_v;
        logic [5:0]             dst_loc_v;
        logic                   alias_haz_v;
        logic [2:0]             uop_cls_v;
        logic [5:0]             f0_lo_v;

        // Unified per-lane Stack-RAT update controls (ONE single update loop!)
        logic                   do_write_v;
        logic [STACK_IDX_W-1:0] wr_idx_v;
        logic [5:0]             wr_reg_v;
        logic [1:0]             wr_dom_v;
        logic                   do_swap_v;
        logic                   do_cow_v;
        logic [5:0]             cow_old_v;
        logic [5:0]             cow_new_v;
        logic [SP_W-1:0]        cow_lim_v;

        l_emode_c      = '0;
        l_cls_c        = '0;
        l_dom_c        = '0;
        l_rd_c         = '0;
        l_rs1_c        = '0;
        l_rs2_c        = '0;
        l_rs3_c        = '0;
        l_op_c         = '0;
        l_msz_c        = '0;
        l_aux_c        = '0;
        l_tmp0_c       = '0;
        l_tmp1_c       = '0;
        l_use_imm_c    = '0;
        l_imm_prev_c   = '0;
        l_is_amo_c     = '0;
        l_amo_aq_c     = '0;
        l_amo_rl_c     = '0;
        l_ztso_c       = '0;
        l_is_mmio_c    = '0;
        l_is_linmem_c  = '0;
        l_bounds_ok_c  = '0;
        l_is_ext_alu_c = '0;
        l_wr_aux6_c    = '0;
        l_rd_aux6_c    = '0;
        l_op_flag0_c   = '0;
        l_op_flag1_c   = '0;
        l_mfirst_c     = '0;
        l_mlast_c      = '0;
        l_st_auth_c    = '0;

        trap_any_c     = 1'b0;
        trap_code_c    = FAULT_NONE;
        trap_pc_c      = 64'd0;
        trap_tval_c    = 64'd0;
        trap_is_oob_c  = 1'b0;
        guest_ops_c    = 3'd0;
        emitted_uops_c = 3'd0;
        folds_c        = 4'd0;

        cur_sp_v           = sp_depth_q;
        cur_temp_v         = temp_alloc_ptr_q;
        cur_rat_v          = stack_rat_q;
        cur_dom_v          = stack_dom_q;
        cur_open_v         = macro_open_q;
        out_cnt_v          = 3'd0;
        last_prod_v        = 1'b0;
        last_prod_lane_v   = '0;
        last_prod_reg_v    = 6'd0;
        last_prod_imm_ok_v = 1'b0;

        w_v = 64'd0; kind_v = TPL_NOP; dom_v = DOM_INT; pop_cnt_v = 2'd0;
        push_en_v = 1'b0; macro_cont_v = 1'b0; use_imm_v = 1'b0;
        wr_aux6_v = 1'b0; rd_aux6_v = 1'b0; is_ext_alu_v = 1'b0;
        op_flag0_v = 1'b0; op_flag1_v = 1'b0; native_op_v = 6'd0;
        aux_ctrl_v = 3'd0; ztso_force_v = 1'b0; is_mmio_v = 1'b0; is_sys_v = 1'b0;
        uses_stack_v = 1'b0; eff_pops_v = '0; eff_pushes_v = '0;
        after_pop_sp_v = '0; after_push_sp_v = '0;
        idx0_v = '0; idx1_v = '0; idx2_v = '0;
        s_top0_v = 6'd0; s_top1_v = 6'd0; s_top2_v = 6'd0;
        d_top0_v = DOM_INT; d_top1_v = DOM_INT;
        rs1_v = 6'd0; rs2_v = 6'd0; rs3_v = 6'd0;
        dst_reg_v = 6'd0; dst_loc_v = 6'd0; alias_haz_v = 1'b0;
        uop_cls_v = UOP_ALU; f0_lo_v = 6'd0;
        do_write_v = 1'b0; wr_idx_v = '0; wr_reg_v = 6'd0; wr_dom_v = DOM_INT;
        do_swap_v = 1'b0; do_cow_v = 1'b0; cow_old_v = 6'd0; cow_new_v = 6'd0; cow_lim_v = '0;

        if (!native_bypass_c && !flush_i && !rollback_valid_i && !cfg_clear_all_i && s1_any_valid_c) begin
            for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                do_write_v = 1'b0;
                wr_idx_v   = '0;
                wr_reg_v   = 6'd0;
                wr_dom_v   = DOM_INT;
                do_swap_v  = 1'b0;
                do_cow_v   = 1'b0;
                cow_old_v  = 6'd0;
                cow_new_v  = 6'd0;
                cow_lim_v  = '0;

                if (s1_valid_q[i] && !trap_any_c) begin
                    if (!s1_tpl_ok_q[i]) begin
                        trap_any_c  = 1'b1;
                        trap_code_c = FAULT_EMIT_UNDEF_TPL;
                        trap_pc_c   = s1_pc_w[i*64 +: 64];
                        trap_tval_c = {{(64-TPL_IDX_W){1'b0}}, s1_tpl_id_w[i*TPL_IDX_W +: TPL_IDX_W]};
                    end else begin
                        w_v          = tpl_rdata_w[i*64 +: 64];
                        kind_v       = w_v[3:0];
                        dom_v        = w_v[5:4];
                        pop_cnt_v    = w_v[7:6];
                        push_en_v    = w_v[8];
                        macro_cont_v = w_v[9];
                        use_imm_v    = w_v[10];
                        wr_aux6_v    = w_v[11];
                        rd_aux6_v    = w_v[12];
                        is_ext_alu_v = w_v[13];
                        op_flag0_v   = w_v[14];
                        op_flag1_v   = w_v[15];
                        native_op_v  = w_v[21:16];
                        aux_ctrl_v   = w_v[24:22];
                        ztso_force_v = w_v[25];
                        is_mmio_v    = w_v[26];
                        is_sys_v     = w_v[27];
                        f0_lo_v      = s1_f0_w[i*64 +: 6];

                        uses_stack_v = stack_rat_en_i &&
                                       (kind_v != TPL_NOP) &&
                                       (kind_v != TPL_REG_DIRECT) &&
                                       (kind_v != TPL_TRAP);
                        eff_pops_v   = '0;
                        eff_pushes_v = '0;
                        if (uses_stack_v) begin
                            case (kind_v)
                                TPL_PUSH_LOCAL, TPL_PUSH_IMM: begin eff_pops_v = SP_W'(0); eff_pushes_v = SP_W'(1); end
                                TPL_POP_LOCAL:                begin eff_pops_v = SP_W'(1); eff_pushes_v = SP_W'(0); end
                                TPL_TEE_LOCAL:                begin eff_pops_v = SP_W'(1); eff_pushes_v = SP_W'(1); end
                                TPL_STACK_OP: begin
                                    case (native_op_v)
                                        STK_DROP:   begin eff_pops_v = SP_W'(1); eff_pushes_v = SP_W'(0); end
                                        STK_DUP:    begin eff_pops_v = SP_W'(1); eff_pushes_v = SP_W'(2); end
                                        STK_SWAP:   begin eff_pops_v = SP_W'(2); eff_pushes_v = SP_W'(2); end
                                        STK_SELECT: begin eff_pops_v = SP_W'(3); eff_pushes_v = SP_W'(1); end
                                        default:    begin eff_pops_v = SP_W'(0); eff_pushes_v = SP_W'(0); end
                                    endcase
                                end
                                default: begin
                                    eff_pops_v   = {{(SP_W-2){1'b0}}, pop_cnt_v};
                                    eff_pushes_v = {{(SP_W-1){1'b0}}, push_en_v};
                                end
                            endcase
                        end

                        after_pop_sp_v  = cur_sp_v - eff_pops_v;
                        after_push_sp_v = {1'b0, after_pop_sp_v} + {1'b0, eff_pushes_v};

                        if (kind_v == TPL_TRAP) begin
                            trap_any_c  = 1'b1;
                            trap_code_c = (native_op_v == 6'd0) ? FAULT_GUEST_TRAP : {2'b00, native_op_v};
                            trap_pc_c   = s1_pc_w[i*64 +: 64];
                            trap_tval_c = s1_f0_w[i*64 +: 64];
                        end else if (p_oob_w[i]) begin
                            trap_any_c    = 1'b1;
                            trap_is_oob_c = 1'b1;
                            trap_code_c   = FAULT_LINMEM_OOB;
                            trap_pc_c     = s1_pc_w[i*64 +: 64];
                            trap_tval_c   = p_off_sum_w[i*64 +: 64];
                        end else if (p_side_eff_w[i] && macro_cont_v) begin
                            trap_any_c  = 1'b1;
                            trap_code_c = FAULT_ATOMIC_MACRO_VIOL;
                            trap_pc_c   = s1_pc_w[i*64 +: 64];
                            trap_tval_c = s1_f0_w[i*64 +: 64];
                        end else if (uses_stack_v && (cur_sp_v < eff_pops_v)) begin
                            trap_any_c  = 1'b1;
                            trap_code_c = FAULT_STACK_UNDERFLOW;
                            trap_pc_c   = s1_pc_w[i*64 +: 64];
                            trap_tval_c = {{(64-SP_W){1'b0}}, cur_sp_v};
                        end else if (uses_stack_v && (after_push_sp_v > (SP_W+1)'(STACK_DEPTH))) begin
                            trap_any_c  = 1'b1;
                            trap_code_c = FAULT_STACK_OVERFLOW;
                            trap_pc_c   = s1_pc_w[i*64 +: 64];
                            trap_tval_c = {{(64-SP_W){1'b0}}, cur_sp_v};
                        end else begin
                            idx0_v   = (cur_sp_v >= SP_W'(1)) ? STACK_IDX_W'(cur_sp_v - SP_W'(1)) : '0;
                            idx1_v   = (cur_sp_v >= SP_W'(2)) ? STACK_IDX_W'(cur_sp_v - SP_W'(2)) : '0;
                            idx2_v   = (cur_sp_v >= SP_W'(3)) ? STACK_IDX_W'(cur_sp_v - SP_W'(3)) : '0;
                            s_top0_v = rat_get(cur_rat_v, idx0_v);
                            s_top1_v = rat_get(cur_rat_v, idx1_v);
                            s_top2_v = rat_get(cur_rat_v, idx2_v);
                            d_top0_v = dom_get(cur_dom_v, idx0_v);
                            d_top1_v = dom_get(cur_dom_v, idx1_v);

                            guest_ops_c = guest_ops_c + 3'd1;

                            case (kind_v)
                                TPL_NOP: begin
                                    last_prod_v        = 1'b0;
                                    last_prod_imm_ok_v = 1'b0;
                                end

                                TPL_PUSH_LOCAL: begin
                                    if (stack_rat_en_i) begin
                                        do_write_v = 1'b1;
                                        wr_idx_v   = cur_sp_v[STACK_IDX_W-1:0];
                                        wr_reg_v   = local_reg_id(f0_lo_v[LOCAL_IDX_W-1:0]);
                                        wr_dom_v   = dom_v;
                                        cur_sp_v   = cur_sp_v + SP_W'(1);
                                        folds_c    = folds_c + 4'd1;
                                    end
                                    last_prod_v        = 1'b0;
                                    last_prod_imm_ok_v = 1'b0;
                                end

                                TPL_POP_LOCAL,
                                TPL_TEE_LOCAL: begin
                                    if (stack_rat_en_i) begin
                                        dst_loc_v   = local_reg_id(f0_lo_v[LOCAL_IDX_W-1:0]);
                                        alias_haz_v = 1'b0;
                                        for (int unsigned j = 0; j < STACK_DEPTH; j = j + 1) begin
                                            if ((SP_W'(j) < after_pop_sp_v) &&
                                                (cur_rat_v[j*6 +: 6] == dst_loc_v)) begin
                                                alias_haz_v = 1'b1;
                                            end
                                        end

                                        if (last_prod_v && (s_top0_v == last_prod_reg_v) &&
                                            !alias_haz_v && !macro_cont_v) begin
                                            // Stack-folding fusion: redirect prior lane's rd directly to local!
                                            for (int unsigned p = 0; p < EMIT_W; p = p + 1) begin
                                                if (last_prod_lane_v == SLOT_IDX_W'(p)) begin
                                                    l_rd_c[p*6 +: 6] = dst_loc_v;
                                                end
                                            end
                                            if (kind_v == TPL_POP_LOCAL) begin
                                                cur_sp_v = after_pop_sp_v;
                                            end else begin
                                                do_write_v = 1'b1;
                                                wr_idx_v   = idx0_v;
                                                wr_reg_v   = dst_loc_v;
                                                wr_dom_v   = d_top0_v;
                                            end
                                            folds_c            = folds_c + 4'd1;
                                            last_prod_v        = 1'b0;
                                            last_prod_imm_ok_v = 1'b0;
                                        end else if (!alias_haz_v) begin
                                            if (out_cnt_v >= 3'(EMIT_W)) begin
                                                trap_any_c  = 1'b1;
                                                trap_code_c = FAULT_EMIT_SLOT_OVF;
                                                trap_pc_c   = s1_pc_w[i*64 +: 64];
                                            end else begin
                                                l_emode_c[i*2 +: 2] = LEMIT_ONE;
                                                l_cls_c[i*3 +: 3]   = (d_top0_v == DOM_FP)  ? UOP_FP  :
                                                                      (d_top0_v == DOM_VEC) ? UOP_VEC : UOP_ALU;
                                                l_dom_c[i*2 +: 2]   = d_top0_v;
                                                l_rd_c[i*6 +: 6]    = dst_loc_v;
                                                l_rs1_c[i*6 +: 6]   = s_top0_v;
                                                l_rs2_c[i*6 +: 6]   = (d_top0_v == DOM_FP) ? s_top0_v : 6'd0;
                                                l_op_c[i*6 +: 6]    = (d_top0_v == DOM_FP)  ? mosaic_pkg::FP_SGNJ :
                                                                      (d_top0_v == DOM_VEC) ? 6'd0 : mosaic_pkg::ALU_ADD;
                                                l_mfirst_c[i]       = !cur_open_v;
                                                l_mlast_c[i]        = !macro_cont_v;
                                                cur_open_v          = macro_cont_v;
                                                out_cnt_v           = out_cnt_v + 3'd1;
                                                if (kind_v == TPL_POP_LOCAL) begin
                                                    cur_sp_v = after_pop_sp_v;
                                                end else begin
                                                    do_write_v = 1'b1;
                                                    wr_idx_v   = idx0_v;
                                                    wr_reg_v   = dst_loc_v;
                                                    wr_dom_v   = d_top0_v;
                                                end
                                                last_prod_v        = 1'b0;
                                                last_prod_imm_ok_v = 1'b0;
                                            end
                                        end else begin
                                            if ((out_cnt_v + 3'd2) > 3'(EMIT_W)) begin
                                                trap_any_c  = 1'b1;
                                                trap_code_c = FAULT_EMIT_SLOT_OVF;
                                                trap_pc_c   = s1_pc_w[i*64 +: 64];
                                            end else begin
                                                cow_new_v           = temp_reg_id(cur_temp_v);
                                                cur_temp_v          = cur_temp_v + 4'd1;
                                                do_cow_v            = 1'b1;
                                                cow_old_v           = dst_loc_v;
                                                cow_lim_v           = after_pop_sp_v;
                                                l_emode_c[i*2 +: 2] = LEMIT_COW2;
                                                l_cls_c[i*3 +: 3]   = (d_top0_v == DOM_FP)  ? UOP_FP  :
                                                                      (d_top0_v == DOM_VEC) ? UOP_VEC : UOP_ALU;
                                                l_dom_c[i*2 +: 2]   = d_top0_v;
                                                l_rd_c[i*6 +: 6]    = dst_loc_v;
                                                l_rs1_c[i*6 +: 6]   = s_top0_v;
                                                l_tmp0_c[i*6 +: 6]  = cow_new_v;
                                                l_op_c[i*6 +: 6]    = (d_top0_v == DOM_FP)  ? mosaic_pkg::FP_SGNJ :
                                                                      (d_top0_v == DOM_VEC) ? 6'd0 : mosaic_pkg::ALU_ADD;
                                                l_mfirst_c[i]       = !cur_open_v;
                                                l_mlast_c[i]        = !macro_cont_v;
                                                cur_open_v          = macro_cont_v;
                                                out_cnt_v           = out_cnt_v + 3'd2;
                                                if (kind_v == TPL_POP_LOCAL) begin
                                                    cur_sp_v = after_pop_sp_v;
                                                end else begin
                                                    do_write_v = 1'b1;
                                                    wr_idx_v   = idx0_v;
                                                    wr_reg_v   = dst_loc_v;
                                                    wr_dom_v   = d_top0_v;
                                                end
                                                last_prod_v        = 1'b0;
                                                last_prod_imm_ok_v = 1'b0;
                                            end
                                        end
                                    end
                                end

                                TPL_PUSH_IMM: begin
                                    if (out_cnt_v >= 3'(EMIT_W)) begin
                                        trap_any_c  = 1'b1;
                                        trap_code_c = FAULT_EMIT_SLOT_OVF;
                                        trap_pc_c   = s1_pc_w[i*64 +: 64];
                                    end else begin
                                        dst_reg_v           = temp_reg_id(cur_temp_v);
                                        cur_temp_v          = cur_temp_v + 4'd1;
                                        l_emode_c[i*2 +: 2] = LEMIT_ONE;
                                        l_cls_c[i*3 +: 3]   = (dom_v == DOM_FP)  ? UOP_FP  :
                                                              (dom_v == DOM_VEC) ? UOP_VEC : UOP_ALU;
                                        l_dom_c[i*2 +: 2]   = dom_v;
                                        l_rd_c[i*6 +: 6]    = dst_reg_v;
                                        l_use_imm_c[i]      = 1'b1;
                                        l_op_c[i*6 +: 6]    = (dom_v == DOM_FP || dom_v == DOM_VEC)
                                                              ? native_op_v : mosaic_pkg::ALU_PASSB;
                                        l_op_flag0_c[i]     = op_flag0_v;
                                        l_aux_c[i*3 +: 3]   = aux_ctrl_v;
                                        l_mfirst_c[i]       = !cur_open_v;
                                        l_mlast_c[i]        = !macro_cont_v;

                                        if (stack_rat_en_i) begin
                                            do_write_v = 1'b1;
                                            wr_idx_v   = cur_sp_v[STACK_IDX_W-1:0];
                                            wr_reg_v   = dst_reg_v;
                                            wr_dom_v   = dom_v;
                                            cur_sp_v   = cur_sp_v + SP_W'(1);
                                        end
                                        last_prod_v        = !macro_cont_v && !cur_open_v;
                                        last_prod_lane_v   = SLOT_IDX_W'(i);
                                        last_prod_reg_v    = dst_reg_v;
                                        last_prod_imm_ok_v = (dom_v == DOM_INT) && !macro_cont_v && !cur_open_v;
                                        cur_open_v         = macro_cont_v;
                                        out_cnt_v          = out_cnt_v + 3'd1;
                                    end
                                end

                                TPL_STACK_OP: begin
                                    if (stack_rat_en_i) begin
                                        case (native_op_v)
                                            STK_DROP: begin
                                                cur_sp_v           = after_pop_sp_v;
                                                folds_c            = folds_c + 4'd1;
                                                last_prod_v        = 1'b0;
                                                last_prod_imm_ok_v = 1'b0;
                                            end
                                            STK_DUP: begin
                                                do_write_v         = 1'b1;
                                                wr_idx_v           = cur_sp_v[STACK_IDX_W-1:0];
                                                wr_reg_v           = s_top0_v;
                                                wr_dom_v           = d_top0_v;
                                                cur_sp_v           = cur_sp_v + SP_W'(1);
                                                folds_c            = folds_c + 4'd1;
                                                last_prod_v        = 1'b0;
                                                last_prod_imm_ok_v = 1'b0;
                                            end
                                            STK_SWAP: begin
                                                do_swap_v          = 1'b1;
                                                folds_c            = folds_c + 4'd1;
                                                last_prod_v        = 1'b0;
                                                last_prod_imm_ok_v = 1'b0;
                                            end
                                            STK_SELECT: begin
                                                if ((out_cnt_v + 3'd3) > 3'(EMIT_W)) begin
                                                    trap_any_c  = 1'b1;
                                                    trap_code_c = FAULT_EMIT_SLOT_OVF;
                                                    trap_pc_c   = s1_pc_w[i*64 +: 64];
                                                end else begin
                                                    dst_reg_v           = temp_reg_id(cur_temp_v + 4'd2);
                                                    l_emode_c[i*2 +: 2] = LEMIT_ZIC3;
                                                    l_cls_c[i*3 +: 3]   = UOP_ALU;
                                                    l_dom_c[i*2 +: 2]   = DOM_INT;
                                                    l_rd_c[i*6 +: 6]    = dst_reg_v;
                                                    l_rs1_c[i*6 +: 6]   = s_top2_v;
                                                    l_rs2_c[i*6 +: 6]   = s_top1_v;
                                                    l_rs3_c[i*6 +: 6]   = s_top0_v;
                                                    l_tmp0_c[i*6 +: 6]  = temp_reg_id(cur_temp_v);
                                                    l_tmp1_c[i*6 +: 6]  = temp_reg_id(cur_temp_v + 4'd1);
                                                    l_mfirst_c[i]       = !cur_open_v;
                                                    l_mlast_c[i]        = !macro_cont_v;
                                                    cur_temp_v          = cur_temp_v + 4'd3;

                                                    do_write_v = 1'b1;
                                                    wr_idx_v   = after_pop_sp_v[STACK_IDX_W-1:0];
                                                    wr_reg_v   = dst_reg_v;
                                                    wr_dom_v   = DOM_INT;
                                                    cur_sp_v   = after_pop_sp_v + SP_W'(1);
                                                    cur_open_v = macro_cont_v;
                                                    out_cnt_v  = out_cnt_v + 3'd3;

                                                    last_prod_v        = !macro_cont_v;
                                                    last_prod_lane_v   = SLOT_IDX_W'(i);
                                                    last_prod_reg_v    = dst_reg_v;
                                                    last_prod_imm_ok_v = 1'b0;
                                                end
                                            end
                                            default: begin
                                                last_prod_v        = 1'b0;
                                                last_prod_imm_ok_v = 1'b0;
                                            end
                                        endcase
                                    end
                                end

                                TPL_ALU,
                                TPL_MULDIV,
                                TPL_FP,
                                TPL_VEC,
                                TPL_LINMEM_LOAD,
                                TPL_LINMEM_STORE,
                                TPL_LINMEM_AMO,
                                TPL_BRANCH,
                                TPL_REG_DIRECT: begin
                                    if (kind_v == TPL_REG_DIRECT || !stack_rat_en_i) begin
                                        rs1_v = s1_f0_w[i*64 + 8  +: 6];
                                        rs2_v = s1_f0_w[i*64 + 16 +: 6];
                                        rs3_v = s1_f0_w[i*64 + 24 +: 6];
                                    end else begin
                                        case (pop_cnt_v)
                                            2'd1:    begin rs1_v = s_top0_v; rs2_v = 6'd0;     rs3_v = 6'd0;     end
                                            2'd2:    begin rs1_v = s_top1_v; rs2_v = s_top0_v; rs3_v = 6'd0;     end
                                            2'd3:    begin rs1_v = s_top2_v; rs2_v = s_top1_v; rs3_v = s_top0_v; end
                                            default: begin rs1_v = 6'd0;     rs2_v = 6'd0;     rs3_v = 6'd0;     end
                                        endcase
                                    end

                                    // Check in-place immediate folding from immediately preceding lane (i > 0):
                                    if ((i > 0) && (kind_v == TPL_ALU) && stack_rat_en_i &&
                                        (pop_cnt_v == 2'd2) && !use_imm_v && !is_ext_alu_v && !is_mmio_v &&
                                        last_prod_v && last_prod_imm_ok_v &&
                                        (last_prod_lane_v == SLOT_IDX_W'((i > 0) ? (i - 1) : 0)) &&
                                        (rs2_v == last_prod_reg_v) && !cur_open_v) begin
                                        // Cancel previous lane's PASSB and emit folded ALU-imm in lane i!
                                        l_emode_c[((i > 0) ? (i - 1) : 0)*2 +: 2] = LEMIT_NONE;
                                        dst_reg_v               = push_en_v ? last_prod_reg_v : 6'd0;
                                        l_emode_c[i*2 +: 2]     = LEMIT_ONE;
                                        l_cls_c[i*3 +: 3]       = UOP_ALU;
                                        l_dom_c[i*2 +: 2]       = dom_v;
                                        l_rd_c[i*6 +: 6]        = dst_reg_v;
                                        l_rs1_c[i*6 +: 6]       = rs1_v;
                                        l_rs2_c[i*6 +: 6]       = 6'd0;
                                        l_rs3_c[i*6 +: 6]       = 6'd0;
                                        l_op_c[i*6 +: 6]        = native_op_v;
                                        l_use_imm_c[i]          = 1'b1;
                                        l_imm_prev_c[i]         = 1'b1;
                                        l_wr_aux6_c[i]          = wr_aux6_v;
                                        l_rd_aux6_c[i]          = rd_aux6_v;
                                        l_aux_c[i*3 +: 3]       = aux_ctrl_v;
                                        l_mfirst_c[i]           = 1'b1;
                                        l_mlast_c[i]            = !macro_cont_v;
                                        cur_open_v              = macro_cont_v;

                                        if (push_en_v) begin
                                            do_write_v = 1'b1;
                                            wr_idx_v   = after_pop_sp_v[STACK_IDX_W-1:0];
                                            wr_reg_v   = dst_reg_v;
                                            wr_dom_v   = dom_v;
                                            cur_sp_v   = after_pop_sp_v + SP_W'(1);
                                        end else begin
                                            cur_sp_v   = after_pop_sp_v;
                                        end
                                        folds_c            = folds_c + 4'd1;
                                        last_prod_v        = push_en_v && !macro_cont_v;
                                        last_prod_lane_v   = SLOT_IDX_W'(i);
                                        last_prod_reg_v    = dst_reg_v;
                                        last_prod_imm_ok_v = 1'b0;
                                    end else if (out_cnt_v >= 3'(EMIT_W)) begin
                                        trap_any_c  = 1'b1;
                                        trap_code_c = FAULT_EMIT_SLOT_OVF;
                                        trap_pc_c   = s1_pc_w[i*64 +: 64];
                                    end else begin
                                        if (kind_v == TPL_REG_DIRECT || !stack_rat_en_i) begin
                                            dst_reg_v = push_en_v ? f0_lo_v : 6'd0;
                                        end else if (push_en_v) begin
                                            dst_reg_v  = temp_reg_id(cur_temp_v);
                                            cur_temp_v = cur_temp_v + 4'd1;
                                        end else begin
                                            dst_reg_v = 6'd0;
                                        end

                                        case (kind_v)
                                            TPL_ALU:          uop_cls_v = UOP_ALU;
                                            TPL_MULDIV:       uop_cls_v = UOP_MULDIV;
                                            TPL_FP:           uop_cls_v = UOP_FP;
                                            TPL_VEC:          uop_cls_v = UOP_VEC;
                                            TPL_LINMEM_LOAD:  uop_cls_v = (dom_v == DOM_VEC) ? UOP_VEC : UOP_LOAD;
                                            TPL_LINMEM_STORE: uop_cls_v = (dom_v == DOM_VEC) ? UOP_VEC : UOP_STORE;
                                            TPL_LINMEM_AMO:   uop_cls_v = UOP_LOAD;
                                            TPL_BRANCH:       uop_cls_v = UOP_BRANCH;
                                            default:          uop_cls_v = is_sys_v ? UOP_SYSTEM : UOP_ALU;
                                        endcase

                                        l_emode_c[i*2 +: 2] = LEMIT_ONE;
                                        l_cls_c[i*3 +: 3]   = uop_cls_v;
                                        l_dom_c[i*2 +: 2]   = dom_v;
                                        l_rd_c[i*6 +: 6]    = dst_reg_v;
                                        l_rs1_c[i*6 +: 6]   = rs1_v;
                                        l_rs2_c[i*6 +: 6]   = rs2_v;
                                        l_rs3_c[i*6 +: 6]   = rs3_v;
                                        l_op_c[i*6 +: 6]    = native_op_v;
                                        l_msz_c[i*3 +: 3]   = aux_ctrl_v;
                                        l_aux_c[i*3 +: 3]   = aux_ctrl_v;
                                        l_use_imm_c[i]      = use_imm_v || p_is_linmem_w[i];
                                        l_is_amo_c[i]       = (kind_v == TPL_LINMEM_AMO);
                                        l_amo_aq_c[i]       = (kind_v == TPL_LINMEM_AMO || kind_v == TPL_LINMEM_LOAD) && op_flag0_v;
                                        l_amo_rl_c[i]       = (kind_v == TPL_LINMEM_AMO || kind_v == TPL_LINMEM_STORE) && op_flag1_v;
                                        l_ztso_c[i]         = p_is_linmem_w[i] && (ztso_en_i || ztso_force_v);
                                        l_is_mmio_c[i]      = is_mmio_v;
                                        l_is_linmem_c[i]    = p_is_linmem_w[i];
                                        l_bounds_ok_c[i]    = p_is_linmem_w[i] && !p_oob_w[i];
                                        l_is_ext_alu_c[i]   = is_ext_alu_v;
                                        l_wr_aux6_c[i]      = wr_aux6_v;
                                        l_rd_aux6_c[i]      = rd_aux6_v;
                                        l_op_flag0_c[i]     = op_flag0_v;
                                        l_op_flag1_c[i]     = op_flag1_v;
                                        l_mfirst_c[i]       = !cur_open_v;
                                        l_mlast_c[i]        = !macro_cont_v;
                                        l_st_auth_c[i]      = p_side_eff_w[i] && !macro_cont_v;
                                        cur_open_v          = macro_cont_v;

                                        if (uses_stack_v) begin
                                            if (push_en_v) begin
                                                do_write_v = 1'b1;
                                                wr_idx_v   = after_pop_sp_v[STACK_IDX_W-1:0];
                                                wr_reg_v   = dst_reg_v;
                                                wr_dom_v   = dom_v;
                                                cur_sp_v   = after_pop_sp_v + SP_W'(1);
                                            end else begin
                                                cur_sp_v   = after_pop_sp_v;
                                            end
                                        end

                                        out_cnt_v          = out_cnt_v + 3'd1;
                                        last_prod_v        = uses_stack_v && push_en_v && !macro_cont_v &&
                                                             (kind_v != TPL_LINMEM_STORE) &&
                                                             (kind_v != TPL_BRANCH);
                                        last_prod_lane_v   = SLOT_IDX_W'(i);
                                        last_prod_reg_v    = dst_reg_v;
                                        last_prod_imm_ok_v = 1'b0;
                                    end
                                end

                                default: ;
                            endcase

                            // ONE single Stack-RAT vector update per lane
                            for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
                                if (do_cow_v && (SP_W'(s) < cow_lim_v) &&
                                    (cur_rat_v[s*6 +: 6] == cow_old_v)) begin
                                    cur_rat_v[s*6 +: 6] = cow_new_v;
                                end
                                if (do_swap_v) begin
                                    if (STACK_IDX_W'(s) == idx0_v) begin
                                        cur_rat_v[s*6 +: 6] = s_top1_v;
                                        cur_dom_v[s*2 +: 2] = d_top1_v;
                                    end else if (STACK_IDX_W'(s) == idx1_v) begin
                                        cur_rat_v[s*6 +: 6] = s_top0_v;
                                        cur_dom_v[s*2 +: 2] = d_top0_v;
                                    end
                                end else if (do_write_v && (STACK_IDX_W'(s) == wr_idx_v)) begin
                                    cur_rat_v[s*6 +: 6] = wr_reg_v;
                                    cur_dom_v[s*2 +: 2] = wr_dom_v;
                                end
                            end
                        end
                    end
                end
            end
        end

        if (trap_any_c || flush_i || rollback_valid_i || cfg_clear_all_i || native_bypass_c) begin
            l_emode_c      = '0;
            emitted_uops_c = 3'd0;
            next_sp_c      = sp_depth_q;
            next_temp_c    = temp_alloc_ptr_q;
            next_rat_c     = stack_rat_q;
            next_dom_c     = stack_dom_q;
            next_open_c    = 1'b0;
        end else begin
            emitted_uops_c = out_cnt_v;
            next_sp_c      = cur_sp_v;
            next_temp_c    = cur_temp_v;
            next_rat_c     = cur_rat_v;
            next_dom_c     = cur_dom_v;
            next_open_c    = cur_open_v;
        end
    end

    // -------------------------------------------------------------------------
    // Stage 1B: Single-Pass Prefix Compactor & 1-Level 4:1 Output Datapath Mux
    //   Maps compacted slots k in 0..EMIT_W-1 -> {valid, src_lane, sub_idx}
    //   giving ONLY 1 single 4:1 mux per 64-bit pc/imm output!
    // -------------------------------------------------------------------------
    logic [EMIT_W-1:0]             slot_valid_c;
    logic [EMIT_W*SLOT_IDX_W-1:0]  slot_src_c;
    logic [EMIT_W*2-1:0]           slot_sub_c; // 0=normal/first, 1=second(CoW/Zic), 2=third(Zic)

    always_comb begin : comb_compact_map
        logic [2:0] pos_v;
        logic [1:0] m_v;

        slot_valid_c = {EMIT_W{1'b0}};
        slot_src_c   = '0;
        slot_sub_c   = '0;
        pos_v        = 3'd0;
        m_v          = LEMIT_NONE;

        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            m_v = l_emode_c[i*2 +: 2];
            if (m_v == LEMIT_ONE) begin
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (pos_v == 3'(k)) begin
                        slot_valid_c[k]                        = 1'b1;
                        slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                        slot_sub_c[k*2 +: 2]                   = 2'd0;
                    end
                end
                pos_v = pos_v + 3'd1;
            end else if (m_v == LEMIT_COW2) begin
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (pos_v == 3'(k)) begin
                        slot_valid_c[k]                        = 1'b1;
                        slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                        slot_sub_c[k*2 +: 2]                   = 2'd1; // CoW save uop
                    end else if ((pos_v + 3'd1) == 3'(k)) begin
                        slot_valid_c[k]                        = 1'b1;
                        slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                        slot_sub_c[k*2 +: 2]                   = 2'd0; // Local write uop
                    end
                end
                pos_v = pos_v + 3'd2;
            end else if (m_v == LEMIT_ZIC3) begin
                for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                    if (pos_v == 3'(k)) begin
                        slot_valid_c[k]                        = 1'b1;
                        slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                        slot_sub_c[k*2 +: 2]                   = 2'd1; // czero.eqz
                    end else if ((pos_v + 3'd1) == 3'(k)) begin
                        slot_valid_c[k]                        = 1'b1;
                        slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                        slot_sub_c[k*2 +: 2]                   = 2'd2; // czero.nez
                    end else if ((pos_v + 3'd2) == 3'(k)) begin
                        slot_valid_c[k]                        = 1'b1;
                        slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                        slot_sub_c[k*2 +: 2]                   = 2'd3; // or
                    end
                end
                pos_v = pos_v + 3'd3;
            end
        end
    end

    // Single-level per-output-slot muxes (`EMIT_W` parallel instances!)
    for (genvar k = 0; k < EMIT_W; k++) begin : g_out_slot
        logic [SLOT_IDX_W-1:0] s_c;
        logic [1:0]            sub_c;
        logic [1:0]            em_c;
        logic [2:0]            cls_c;
        logic [1:0]            dom_c;
        logic [5:0]            rd_c;
        logic [5:0]            rs1_c;
        logic [5:0]            rs2_c;
        logic [5:0]            rs3_c;
        logic [5:0]            op_c;
        logic [5:0]            tmp0_c;
        logic [5:0]            tmp1_c;
        logic [2:0]            msz_c;
        logic [2:0]            aux_c;
        logic [63:0]           pc_c;
        logic [63:0]           imm_c;
        logic                  uimm_c;
        logic                  amo_c;
        logic                  aq_c;
        logic                  rl_c;
        logic                  ztso_c;
        logic                  mmio_c;
        logic                  linm_c;
        logic                  bok_c;
        logic                  ext_c;
        logic                  waux_c;
        logic                  raux_c;
        logic                  f0_c;
        logic                  f1_c;
        logic                  mf_c;
        logic                  ml_c;
        logic                  sa_c;

        assign s_c   = slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W];
        assign sub_c = slot_sub_c[k*2 +: 2];

        always_comb begin : comb_slot_mux
            em_c   = LEMIT_NONE;
            cls_c  = UOP_ALU;
            dom_c  = DOM_INT;
            rd_c   = 6'd0;
            rs1_c  = 6'd0;
            rs2_c  = 6'd0;
            rs3_c  = 6'd0;
            op_c   = 6'd0;
            tmp0_c = 6'd0;
            tmp1_c = 6'd0;
            msz_c  = MSZ_4B;
            aux_c  = 3'd0;
            pc_c   = 64'd0;
            imm_c  = 64'd0;
            uimm_c = 1'b0;
            amo_c  = 1'b0;
            aq_c   = 1'b0;
            rl_c   = 1'b0;
            ztso_c = 1'b0;
            mmio_c = 1'b0;
            linm_c = 1'b0;
            bok_c  = 1'b0;
            ext_c  = 1'b0;
            waux_c = 1'b0;
            raux_c = 1'b0;
            f0_c   = 1'b0;
            f1_c   = 1'b0;
            mf_c   = 1'b0;
            ml_c   = 1'b0;
            sa_c   = 1'b0;

            for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                if (s_c == SLOT_IDX_W'(i)) begin
                    em_c   = l_emode_c[i*2 +: 2];
                    cls_c  = l_cls_c[i*3 +: 3];
                    dom_c  = l_dom_c[i*2 +: 2];
                    rd_c   = l_rd_c[i*6 +: 6];
                    rs1_c  = l_rs1_c[i*6 +: 6];
                    rs2_c  = l_rs2_c[i*6 +: 6];
                    rs3_c  = l_rs3_c[i*6 +: 6];
                    op_c   = l_op_c[i*6 +: 6];
                    tmp0_c = l_tmp0_c[i*6 +: 6];
                    tmp1_c = l_tmp1_c[i*6 +: 6];
                    msz_c  = l_msz_c[i*3 +: 3];
                    aux_c  = l_aux_c[i*3 +: 3];
                    pc_c   = s1_pc_w[i*64 +: 64];
                    imm_c  = (i > 0 && l_imm_prev_c[i]) ? s1_f0_w[((i > 0) ? (i - 1) : 0)*64 +: 64]
                                                        : p_lane_imm_w[i*64 +: 64];
                    uimm_c = l_use_imm_c[i];
                    amo_c  = l_is_amo_c[i];
                    aq_c   = l_amo_aq_c[i];
                    rl_c   = l_amo_rl_c[i];
                    ztso_c = l_ztso_c[i];
                    mmio_c = l_is_mmio_c[i];
                    linm_c = l_is_linmem_c[i];
                    bok_c  = l_bounds_ok_c[i];
                    ext_c  = l_is_ext_alu_c[i];
                    waux_c = l_wr_aux6_c[i];
                    raux_c = l_rd_aux6_c[i];
                    f0_c   = l_op_flag0_c[i];
                    f1_c   = l_op_flag1_c[i];
                    mf_c   = l_mfirst_c[i];
                    ml_c   = l_mlast_c[i];
                    sa_c   = l_st_auth_c[i];
                end
            end

            // Refine multi-uop internal expansions (CoW2 / Zicond3) with zero 64b imm mux
            if (em_c == LEMIT_COW2) begin
                imm_c  = 64'd0;
                uimm_c = 1'b0;
                if (sub_c == 2'd1) begin
                    // Uop 0 of CoW: save old local (rd_c) into tmp0_c
                    rs2_c = (dom_c == DOM_FP) ? rd_c : 6'd0;
                    rs1_c = rd_c;
                    rd_c  = tmp0_c;
                    ml_c  = 1'b0;
                end else begin
                    // Uop 1 of CoW: write TOS (rs1_c) into local (rd_c)
                    rs2_c = (dom_c == DOM_FP) ? rs1_c : 6'd0;
                    mf_c  = 1'b0;
                end
            end else if (em_c == LEMIT_ZIC3) begin
                cls_c  = UOP_ALU;
                dom_c  = DOM_INT;
                imm_c  = 64'd0;
                uimm_c = 1'b0;
                if (sub_c == 2'd1) begin
                    // Uop 0: czero.eqz tmp0, v1(rs1), cond(rs3)
                    op_c  = mosaic_pkg::ALU_CZERO_EQZ;
                    rd_c  = tmp0_c;
                    rs2_c = rs3_c;
                    rs3_c = 6'd0;
                    ml_c  = 1'b0;
                end else if (sub_c == 2'd2) begin
                    // Uop 1: czero.nez tmp1, v2(rs2), cond(rs3)
                    op_c  = mosaic_pkg::ALU_CZERO_NEZ;
                    rd_c  = tmp1_c;
                    rs1_c = rs2_c;
                    rs2_c = rs3_c;
                    rs3_c = 6'd0;
                    mf_c  = 1'b0;
                    ml_c  = 1'b0;
                end else begin
                    // Uop 2: or rd, tmp0, tmp1
                    op_c  = mosaic_pkg::ALU_OR;
                    rs1_c = tmp0_c;
                    rs2_c = tmp1_c;
                    rs3_c = 6'd0;
                    mf_c  = 1'b0;
                end
            end
        end

        assign emit_valid_o[k]          = slot_valid_c[k];
        assign emit_class_o[k*3 +: 3]   = slot_valid_c[k] ? cls_c  : UOP_ALU;
        assign emit_domain_o[k*2 +: 2]  = slot_valid_c[k] ? dom_c  : DOM_INT;
        assign emit_rd_o[k*6 +: 6]      = slot_valid_c[k] ? rd_c   : 6'd0;
        assign emit_rs1_o[k*6 +: 6]     = slot_valid_c[k] ? rs1_c  : 6'd0;
        assign emit_rs2_o[k*6 +: 6]     = slot_valid_c[k] ? rs2_c  : 6'd0;
        assign emit_rs3_o[k*6 +: 6]     = slot_valid_c[k] ? rs3_c  : 6'd0;
        assign emit_imm_o[k*64 +: 64]   = slot_valid_c[k] ? imm_c  : 64'd0;
        assign emit_pc_o[k*64 +: 64]    = slot_valid_c[k] ? pc_c   : 64'd0;
        assign emit_op_o[k*6 +: 6]      = slot_valid_c[k] ? op_c   : 6'd0;
        assign emit_mem_size_o[k*3 +: 3]= slot_valid_c[k] ? msz_c  : MSZ_4B;
        assign emit_aux_ctrl_o[k*3 +: 3]= slot_valid_c[k] ? aux_c  : 3'd0;
        assign emit_use_imm_o[k]        = slot_valid_c[k] && uimm_c;
        assign emit_is_amo_o[k]         = slot_valid_c[k] && amo_c;
        assign emit_amo_aq_o[k]         = slot_valid_c[k] && aq_c;
        assign emit_amo_rl_o[k]         = slot_valid_c[k] && rl_c;
        assign emit_ztso_o[k]           = slot_valid_c[k] && ztso_c;
        assign emit_is_mmio_o[k]        = slot_valid_c[k] && mmio_c;
        assign emit_is_linmem_o[k]      = slot_valid_c[k] && linm_c;
        assign emit_bounds_ok_o[k]      = slot_valid_c[k] && bok_c;
        assign emit_is_ext_alu_o[k]     = slot_valid_c[k] && ext_c;
        assign emit_wr_aux6_o[k]        = slot_valid_c[k] && waux_c;
        assign emit_rd_aux6_o[k]        = slot_valid_c[k] && raux_c;
        assign emit_op_flag0_o[k]       = slot_valid_c[k] && f0_c;
        assign emit_op_flag1_o[k]       = slot_valid_c[k] && f1_c;
        assign emit_macro_first_o[k]    = slot_valid_c[k] && mf_c;
        assign emit_macro_last_o[k]     = slot_valid_c[k] && ml_c;
        assign emit_store_auth_o[k]     = slot_valid_c[k] && sa_c;
    end

    // -------------------------------------------------------------------------
    // Constant-sliced O(1) checkpoint read mux
    // -------------------------------------------------------------------------
    logic [SP_W-1:0]      rb_ckpt_sp_c;
    logic [3:0]           rb_ckpt_temp_c;
    logic [RAT_VEC_W-1:0] rb_ckpt_rat_c;
    logic [DOM_VEC_W-1:0] rb_ckpt_dom_c;

    always_comb begin : comb_ckpt_rd
        rb_ckpt_sp_c   = arch_sp_depth_q;
        rb_ckpt_temp_c = arch_temp_ptr_q;
        rb_ckpt_rat_c  = arch_rat_q;
        rb_ckpt_dom_c  = arch_dom_q;
        for (int unsigned c = 0; c < CKPT_N; c = c + 1) begin
            if (!rollback_to_arch_i && ckpt_valid_q[c] && (rollback_ckpt_id_i == CKPT_W'(c))) begin
                rb_ckpt_sp_c   = ckpt_sp_q[c*SP_W +: SP_W];
                rb_ckpt_temp_c = ckpt_temp_q[c*4 +: 4];
                rb_ckpt_rat_c  = ckpt_rat_q[c*RAT_VEC_W +: RAT_VEC_W];
                rb_ckpt_dom_c  = ckpt_dom_q[c*DOM_VEC_W +: DOM_VEC_W];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Sequential control, packed Stack-RAT, O(1) checkpoint/rollback & bounds
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_ctrl_state
        if (!rst_n_i) begin
            tpl_valid_q      <= {TPL_DEPTH{1'b0}};
            linmem_en_q      <= 1'b0;
            linmem_base_q    <= 64'd0;
            linmem_limit_q   <= 64'd0;
            s1_valid_q       <= {EMIT_W{1'b0}};
            s1_tpl_ok_q      <= {EMIT_W{1'b0}};
            macro_open_q     <= 1'b0;

            sp_depth_q       <= '0;
            temp_alloc_ptr_q <= 4'd0;
            stack_rat_q      <= '0;
            stack_dom_q      <= '0;

            arch_sp_depth_q  <= '0;
            arch_temp_ptr_q  <= 4'd0;
            arch_rat_q       <= '0;
            arch_dom_q       <= '0;

            ckpt_valid_q     <= {CKPT_N{1'b0}};
            ckpt_sp_q        <= '0;
            ckpt_temp_q      <= '0;
            ckpt_rat_q       <= '0;
            ckpt_dom_q       <= '0;

            guest_op_ctr_q   <= 32'd0;
            emit_uop_ctr_q   <= 32'd0;
            fold_ctr_q       <= 32'd0;
            oob_trap_ctr_q   <= 32'd0;
            rollback_ctr_q   <= 32'd0;
        end else begin
            if (cfg_clear_all_i) begin
                tpl_valid_q  <= {TPL_DEPTH{1'b0}};
                linmem_en_q  <= 1'b0;
                ckpt_valid_q <= {CKPT_N{1'b0}};
            end else if (cfg_tpl_we_i) begin
                tpl_valid_q[cfg_tpl_idx_i] <= 1'b1;
            end

            if (linmem_cfg_we_i && !cfg_clear_all_i) begin
                linmem_en_q    <= linmem_cfg_en_i;
                linmem_base_q  <= linmem_base_i;
                linmem_limit_q <= linmem_limit_i;
            end

            if (native_bypass_c || flush_i || rollback_valid_i || cfg_clear_all_i) begin
                s1_valid_q  <= {EMIT_W{1'b0}};
                s1_tpl_ok_q <= {EMIT_W{1'b0}};
            end else if (s0_can_accept_c) begin
                s1_valid_q <= in_valid_i;
                for (int unsigned b = 0; b < EMIT_W; b = b + 1) begin
                    s1_tpl_ok_q[b] <= tpl_valid_q[in_tpl_id_i[b*TPL_IDX_W +: TPL_IDX_W]];
                end
            end else if (s1_advance_c) begin
                s1_valid_q  <= {EMIT_W{1'b0}};
                s1_tpl_ok_q <= {EMIT_W{1'b0}};
            end

            if (ckpt_save_i && !cfg_clear_all_i && !rollback_valid_i) begin
                for (int unsigned c = 0; c < CKPT_N; c = c + 1) begin
                    if (ckpt_save_id_i == CKPT_W'(c)) begin
                        ckpt_valid_q[c]                      <= 1'b1;
                        ckpt_sp_q[c*SP_W +: SP_W]            <= sp_depth_q;
                        ckpt_temp_q[c*4 +: 4]                <= temp_alloc_ptr_q;
                        ckpt_rat_q[c*RAT_VEC_W +: RAT_VEC_W] <= stack_rat_q;
                        ckpt_dom_q[c*DOM_VEC_W +: DOM_VEC_W] <= stack_dom_q;
                    end
                end
            end

            if (arch_commit_i && !rollback_valid_i) begin
                arch_sp_depth_q <= sp_depth_q;
                arch_temp_ptr_q <= temp_alloc_ptr_q;
                arch_rat_q      <= stack_rat_q;
                arch_dom_q      <= stack_dom_q;
            end

            if (native_bypass_c) begin
                macro_open_q <= 1'b0;
            end else if (rollback_valid_i) begin
                macro_open_q     <= 1'b0;
                rollback_ctr_q   <= rollback_ctr_q + 32'd1;
                sp_depth_q       <= rb_ckpt_sp_c;
                temp_alloc_ptr_q <= rb_ckpt_temp_c;
                stack_rat_q      <= rb_ckpt_rat_c;
                stack_dom_q      <= rb_ckpt_dom_c;
            end else if (flush_i || cfg_clear_all_i) begin
                macro_open_q <= 1'b0;
            end else if (s1_advance_c) begin
                if (trap_any_c) begin
                    macro_open_q <= 1'b0;
                    if (trap_is_oob_c) begin
                        oob_trap_ctr_q <= oob_trap_ctr_q + 32'd1;
                    end
                end else begin
                    sp_depth_q       <= next_sp_c;
                    temp_alloc_ptr_q <= next_temp_c;
                    stack_rat_q      <= next_rat_c;
                    stack_dom_q      <= next_dom_c;
                    macro_open_q     <= next_open_c;
                    guest_op_ctr_q   <= guest_op_ctr_q + {29'd0, guest_ops_c};
                    emit_uop_ctr_q   <= emit_uop_ctr_q + {29'd0, emitted_uops_c};
                    fold_ctr_q       <= fold_ctr_q     + {28'd0, folds_c};
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Status, telemetry & observability outputs
    // -------------------------------------------------------------------------
    assign native_bypass_o  = native_bypass_c;
    assign macro_inflight_o = !native_bypass_c && (s1_any_valid_c || macro_open_q);
    assign macro_open_o     = macro_open_q;
    assign trap_valid_o     = !native_bypass_c && !flush_i && !rollback_valid_i && !cfg_clear_all_i && trap_any_c;
    assign trap_code_o      = trap_valid_o ? trap_code_c : FAULT_NONE;
    assign trap_pc_o        = trap_valid_o ? trap_pc_c   : 64'd0;
    assign trap_tval_o      = trap_valid_o ? trap_tval_c : 64'd0;
    assign sp_depth_o       = sp_depth_q;
    assign arch_sp_depth_o  = arch_sp_depth_q;
    assign tos_reg_o        = (sp_depth_q != '0)
                              ? rat_get(stack_rat_q, STACK_IDX_W'(sp_depth_q - SP_W'(1)))
                              : 6'd0;
    assign ckpt_valid_o     = ckpt_valid_q;
    assign linmem_base_o    = linmem_base_q;
    assign linmem_limit_o   = linmem_limit_q;
    assign linmem_en_o      = linmem_en_q;

    assign o_guest_op_ctr_o = guest_op_ctr_q;
    assign o_emit_uop_ctr_o = emit_uop_ctr_q;
    assign o_fold_ctr_o     = fold_ctr_q;
    assign o_oob_trap_ctr_o = oob_trap_ctr_q;
    assign o_rollback_ctr_o = rollback_ctr_q;

    assign f_s1_valid_o     = s1_valid_q;
    assign f_s1_tpl_ok_o    = s1_tpl_ok_q;
    assign f_s1_advance_o   = s1_advance_c;
    assign f_s1_tpl_rdata_o = tpl_rdata_w;
    assign f_s1_f0_o        = s1_f0_w;
    assign f_s1_f1_o        = s1_f1_w;
    assign f_stack_rat_o    = stack_rat_q;
    assign f_stack_dom_o    = stack_dom_q;
    assign f_arch_rat_o     = arch_rat_q;
    assign f_arch_dom_o     = arch_dom_q;
    assign f_ckpt_sp_o      = ckpt_sp_q;
    assign f_ckpt_rat_o     = ckpt_rat_q;
    assign f_ckpt_dom_o     = ckpt_dom_q;

endmodule : mosaic_chimera_emitter

`default_nettype wire
