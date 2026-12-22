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
// Active negative-control mutants (none defined in shipping build):
//   - MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK
//   - MOSAIC_CHIMERA_MUTANT_LOOP_UNBOUNDED

`resetall
`default_nettype none
`include "mosaic_pkg.sv"

module mosaic_chimera_emitter #(
    parameter int unsigned EMIT_W              = 4,
    parameter int unsigned TPL_DEPTH           = 256,
    parameter int unsigned STACK_DEPTH         = 16,
    parameter int unsigned LOCAL_DEPTH         = 16,
    parameter int unsigned CKPT_N              = 4,
    parameter bit          TPL_XOR_COMPACT     = 1'b0,
    parameter bit          USE_ICS55_HARD_SRAM = 1'b0,
    parameter bit          COLD_SHADOW_BANK_EN = 1'b1,
    localparam int unsigned TPL_IDX_W      = (TPL_DEPTH <= 1) ? 1 : $clog2(TPL_DEPTH),
    localparam int unsigned SP_W           = $clog2(STACK_DEPTH + 1),
    localparam int unsigned CKPT_W         = (CKPT_N <= 1) ? 1 : $clog2(CKPT_N)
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
    // Wave 18B O1/O3 zero-bloat controls (defaulted for 100% backward compat)
    input  logic                            canon_rat_en_i       = 1'b0,
    input  logic                            xor_zero_elim_en_i   = 1'b1,
    input  logic                            addr_mem_fuse_en_i   = 1'b0,
    input  logic                            cold_en_i            = 1'b1,

    // Pack-loaded 1RW template SRAM programming port (R01 + R16 dual-bank shadow controls)
    input  logic                            cfg_clear_all_i,
    input  logic                            cfg_tpl_we_i,
    input  logic [TPL_IDX_W-1:0]            cfg_tpl_idx_i,
    input  logic [63:0]                     cfg_tpl_wdata_i,
    input  logic                            active_bank_i        = 1'b0,
    input  logic                            cfg_bank_i           = 1'b0,
    input  logic                            cfg_stage_scrub_i    = 1'b0,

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
    input  logic [EMIT_W*5-1:0]             in_len_i,
    input  logic [EMIT_W*64-1:0]            in_field0_i,
    input  logic [EMIT_W*64-1:0]            in_field1_i,
    // Wave 22B: Default-0 128b vector lane routing hint & packed guest-meta enable (0 PINMISSING!)
    input  logic [EMIT_W*8-1:0]             in_vec_hint_i        = '0,
    input  logic                            guest_meta_pack_en_i = 1'b0,
    // Wave 25 Chimera-Omni P2-P6 controls (all defaulted -> 0 PINMISSING!)
    input  logic                            omni_tpl_en_i        = 1'b0,
    input  logic                            vreg_win_en_i        = 1'b0,
    input  logic                            vreg_acc_en_i        = 1'b0,
    input  logic [63:0]                     vreg_base_pa_i       = 64'd0,
    input  logic [1:0]                      ustate_mode_i        = 2'd0,
    input  logic [EMIT_W*8-1:0]             in_ustate_i          = '0,
    input  logic                            vec_vlen256_en_i     = 1'b0,
    input  logic [EMIT_W-1:0]               in_defer_slot_i      = '0,
    input  logic [EMIT_W*64-1:0]            in_defer_br_pc_i     = '0,
    input  logic                            sp_ext_we_i          = 1'b0,
    input  logic [SP_W-1:0]                 sp_ext_wdata_i       = '0,
    // Autonomous ISA-agnostic Stage-1 hardware C-Stack hooks (all defaulted -> 0 PINMISSING!)
    input  logic                            cstack_auto_en_i         = 1'b0,
    input  logic                            cstack_auto_hold_i       = 1'b0,
    input  logic                            cstack_auto_func_end_i   = 1'b0,
    input  logic [63:0]                     cstack_auto_br_tgt_i     = 64'd0,
    input  logic                            cstack_auto_trap_i       = 1'b0,
    input  logic [7:0]                      cstack_auto_trap_code_i  = 8'd0,
    output logic [2:0]                      cstack_auto_op_o,
    output logic [4:0]                      cstack_auto_depth_o,
    output logic                            cstack_auto_depth_ovf_o,
    output logic                            cstack_auto_cond_o,
    output logic [63:0]                     cstack_auto_cont_pc_o,
    output logic                            cstack_auto_commit_o,
    output logic                            cstack_auto_nocache_o,
    // Wave 26 v2.6 Structured Bytecode CF-Descriptor & Frame Engine ports (defaulted -> 0 PINMISSING!)
    input  logic                            cf_table_en_i            = 1'b0,
    input  logic [63:0]                     cf_code_base_i           = 64'd0,
    input  logic [EMIT_W*64-1:0]            in_cf_desc0_i            = '0,
    // W4 v4.0: 48-RAT disjoint-scratch enable (routes internal v2.6 temps to e8..e11 -> 0 GPR collision!)
    input  logic                            ext_rat_en_i             = 1'b0,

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
    output logic [CKPT_N*STACK_DEPTH*2-1:0] f_ckpt_dom_o,
    output logic                            stack_rat_canonical_o,
    output logic [EMIT_W-1:0]               emit_is_guard_o,
    output logic [EMIT_W-1:0]               emit_is_fold_csum_o,
    output logic                            loop_busy_o,
    output logic                            loop_v26_more_o,
    output logic                            loop_v26_cont_o,
    output logic [EMIT_W*4-1:0]             emit_guest_len_o,
    output logic                            emit_step_valid_o,
    output logic [63:0]                     emit_end_pc_o
`ifdef MOSAIC_CHIMERA_EMITTER_EXT_PORTS
    ,
    output logic [EMIT_W-1:0]               emit_is_sys_intercept_o,
    output logic [EMIT_W*8-1:0]             emit_vec_hint_o
`endif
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

    // Generic autonomous C-Stack subops (matches mosaic_chimera_v2_fe CFOP_*)
    localparam logic [2:0] CS_OP_NONE       = 3'd0;
    localparam logic [2:0] CS_OP_PUSH_BLOCK = 3'd1;
    localparam logic [2:0] CS_OP_PUSH_LOOP  = 3'd2;
    localparam logic [2:0] CS_OP_POP_END    = 3'd5;
    localparam logic [2:0] CS_OP_BRANCH     = 3'd6;
    localparam logic [2:0] CS_OP_FUNC_RET   = 3'd7;

    // Memory access size codes (SZ_BYTE..SZ_DBL + 16B v128 + 32B pair/wide-vec)
    localparam logic [2:0] MSZ_1B  = 3'd0;
    localparam logic [2:0] MSZ_2B  = 3'd1;
    localparam logic [2:0] MSZ_4B  = 3'd2;
    localparam logic [2:0] MSZ_8B  = 3'd3;
    localparam logic [2:0] MSZ_16B = 3'd4;
    localparam logic [2:0] MSZ_32B = 3'd5;

    // Trap / fault codes
    localparam logic [7:0] FAULT_NONE              = 8'd0;
    localparam logic [7:0] FAULT_GUEST_TRAP        = 8'd10;
    localparam logic [7:0] FAULT_EMIT_UNDEF_TPL    = 8'd20;
    localparam logic [7:0] FAULT_STACK_UNDERFLOW   = 8'd21;
    localparam logic [7:0] FAULT_STACK_OVERFLOW    = 8'd22;
    localparam logic [7:0] FAULT_ATOMIC_MACRO_VIOL = 8'd23;
    localparam logic [7:0] FAULT_LINMEM_OOB        = 8'd24;
    localparam logic [7:0] FAULT_EMIT_SLOT_OVF     = 8'd25;
    localparam logic [7:0] FAULT_CF_CACHE_MISS     = 8'd28;
    localparam logic [7:0] FAULT_WCALL_OVERFLOW    = 8'd29;

    // Internal lane emit modes (for single-pass final compactor)
    localparam logic [1:0] LEMIT_NONE   = 2'd0;
    localparam logic [1:0] LEMIT_ONE    = 2'd1;
    localparam logic [1:0] LEMIT_COW2   = 2'd2; // 2-uop copy-on-write alias save + local write
    localparam logic [1:0] LEMIT_ZIC3   = 2'd3; // 3-uop Zicond select AtomicMacro

    localparam logic [5:0] LOCAL_REG_BASE    = 6'd8;
    localparam logic [5:0] TEMP_ACC_REG      = 6'd24; // x24 Sliding-VReg accumulator / spill scratch
    localparam logic [5:0] SHAPE_IC_REG      = 6'd25; // x25 shape_ic_guard load scratch
    localparam logic [5:0] OMNI_OP_GUARD     = 6'd59; // tag_guard_eq (flag0=0) / shape_ic_guard (flag0=1)
    localparam logic [5:0] OMNI_OP_FOLD_CSUM = 6'd60; // fold_csum (RFC 1071 / CRC32C)
    localparam logic [5:0] OMNI_OP_LOOP_MASK = 6'd62; // loop_bitmask (<=16 iters, I16)
    localparam logic [5:0] OMNI_OP_LOOP_TILE = 6'd63; // loop_tile_mac (<=16 iters, I16)
    localparam int unsigned SLOT_IDX_W       = (EMIT_W <= 1) ? 1 : $clog2(EMIT_W);
    localparam int unsigned STACK_IDX_W      = (STACK_DEPTH <= 1) ? 1 : $clog2(STACK_DEPTH);
    localparam int unsigned LOCAL_IDX_W      = (LOCAL_DEPTH <= 1) ? 1 : $clog2(LOCAL_DEPTH);
    localparam int unsigned RAT_VEC_W        = STACK_DEPTH * 6;
    localparam int unsigned DOM_VEC_W        = STACK_DEPTH * 2;

`ifdef MOSAIC_CHIMERA_MUTANT_SKIP_BOUNDS_CHECK
    localparam logic MUT_SKIP_BOUNDS_CHECK = 1'b1;
`else
    localparam logic MUT_SKIP_BOUNDS_CHECK = 1'b0;
`endif

`ifdef MOSAIC_CHIMERA_MUTANT_LOOP_UNBOUNDED
    localparam logic MUT_LOOP_UNBOUNDED = 1'b1;
`else
    localparam logic MUT_LOOP_UNBOUNDED = 1'b0;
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

    function automatic logic [5:0] map_direct_reg(
        input logic [5:0] r6,
        input logic       idx31_z
    );
        map_direct_reg = (idx31_z && !r6[5] && (r6[4:0] == 5'd31)) ? 6'd0 : r6;
    endfunction

    function automatic logic [3:0] ctz16_idx(input logic [15:0] m);
        logic [3:0] r_v;
        begin
            r_v = 4'd0;
            for (int k = 15; k >= 0; k = k - 1) begin
                if (m[k]) r_v = 4'(k);
            end
            ctz16_idx = r_v;
        end
    endfunction

    function automatic logic [4:0] popcnt16_cnt(input logic [15:0] m);
        logic [4:0] c_v;
        begin
            c_v = 5'd0;
            for (int k = 0; k < 16; k = k + 1) begin
                c_v = c_v + {4'd0, m[k]};
            end
            popcnt16_cnt = c_v;
        end
    endfunction

    function automatic logic [5:0] map_v26_reg_sel(
        input logic [2:0]  sel,
        input logic [23:0] f0_regs,
        input logic [4:0]  fixed_r,
        input logic        alt_tmp,
        input logic        idx31_z,
        input logic        ext_rat_en
    );
        case (sel)
            3'd0:    map_v26_reg_sel = map_direct_reg(f0_regs[5:0],   idx31_z);
            3'd1:    map_v26_reg_sel = map_direct_reg(f0_regs[11:6],  idx31_z);
            3'd2:    map_v26_reg_sel = map_direct_reg(f0_regs[17:12], idx31_z);
            3'd3:    map_v26_reg_sel = map_direct_reg(f0_regs[23:18], idx31_z);
            3'd4:    map_v26_reg_sel = map_direct_reg({1'b0, fixed_r}, idx31_z);
            3'd5:    map_v26_reg_sel = ext_rat_en ? (alt_tmp ? 6'd42 : 6'd40) : (alt_tmp ? 6'd27 : 6'd29);
            3'd6:    map_v26_reg_sel = ext_rat_en ? (alt_tmp ? 6'd43 : 6'd41) : (alt_tmp ? 6'd28 : 6'd30);
            default: map_v26_reg_sel = 6'd0;
        endcase
    endfunction

    function automatic logic [5:0] map_global_reg6(input logic [1:0] gidx);
        case (gidx)
            2'd0:    map_global_reg6 = 6'd2;
            2'd1:    map_global_reg6 = 6'd4;
            2'd2:    map_global_reg6 = 6'd5;
            default: map_global_reg6 = 6'd6;
        endcase
    endfunction

    function automatic logic [5:0] mem_access_bytes(input logic [2:0] sz);
        case (sz)
            MSZ_1B:  mem_access_bytes = 6'd1;
            MSZ_2B:  mem_access_bytes = 6'd2;
            MSZ_4B:  mem_access_bytes = 6'd4;
            MSZ_8B:  mem_access_bytes = 6'd8;
            MSZ_16B: mem_access_bytes = 6'd16;
            MSZ_32B: mem_access_bytes = 6'd32;
            default: mem_access_bytes = 6'd0;
        endcase
    endfunction

    // Balanced binary-tree mux helpers (log2(STACK_DEPTH) levels, zero serial chain, zero $shiftx)
    function automatic logic [5:0] rat_get(
        input logic [RAT_VEC_W-1:0]   vec,
        input logic [STACK_IDX_W-1:0] idx
    );
        logic [15:0][5:0] pad_v;
        logic [7:0][5:0]  l1_v;
        logic [3:0][5:0]  l2_v;
        logic [1:0][5:0]  l3_v;
        logic [3:0]       i4_v;
        begin
            pad_v = '0;
            for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
                pad_v[s] = vec[s*6 +: 6];
            end
            i4_v = 4'(idx);
            // MSB-first binary mux tree: keeps LSB sp_depth_q[0] fanout minimal (root level)
            for (int unsigned j = 0; j < 8; j = j + 1) begin
                l1_v[j] = i4_v[3] ? pad_v[j + 8] : pad_v[j];
            end
            for (int unsigned j = 0; j < 4; j = j + 1) begin
                l2_v[j] = i4_v[2] ? l1_v[j + 4] : l1_v[j];
            end
            for (int unsigned j = 0; j < 2; j = j + 1) begin
                l3_v[j] = i4_v[1] ? l2_v[j + 2] : l2_v[j];
            end
            rat_get = i4_v[0] ? l3_v[1] : l3_v[0];
        end
    endfunction

    function automatic logic [1:0] dom_get(
        input logic [DOM_VEC_W-1:0]   vec,
        input logic [STACK_IDX_W-1:0] idx
    );
        logic [15:0][1:0] pad_v;
        logic [7:0][1:0]  l1_v;
        logic [3:0][1:0]  l2_v;
        logic [1:0][1:0]  l3_v;
        logic [3:0]       i4_v;
        begin
            pad_v = '0;
            for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
                pad_v[s] = vec[s*2 +: 2];
            end
            i4_v = 4'(idx);
            for (int unsigned j = 0; j < 8; j = j + 1) begin
                l1_v[j] = i4_v[3] ? pad_v[j + 8] : pad_v[j];
            end
            for (int unsigned j = 0; j < 4; j = j + 1) begin
                l2_v[j] = i4_v[2] ? l1_v[j + 4] : l1_v[j];
            end
            for (int unsigned j = 0; j < 2; j = j + 1) begin
                l3_v[j] = i4_v[1] ? l2_v[j + 2] : l2_v[j];
            end
            dom_get = i4_v[0] ? l3_v[1] : l3_v[0];
        end
    endfunction

    // Precomputed bitmask: bit s == 1 iff s < lim
    function automatic logic [STACK_DEPTH-1:0] sp_lt_mask(input logic [SP_W-1:0] lim);
        logic [STACK_DEPTH-1:0] m_v;
        begin
            for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
                m_v[s] = (SP_W'(s) < lim);
            end
            sp_lt_mask = m_v;
        end
    endfunction

    // Balanced 4-level MSB-first binary mux tree for 1-bit alias mask reads
    function automatic logic bit16_get(
        input logic [STACK_DEPTH-1:0] vec,
        input logic [STACK_IDX_W-1:0] idx
    );
        logic [15:0] pad_v;
        logic [7:0]  l1_v;
        logic [3:0]  l2_v;
        logic [1:0]  l3_v;
        logic [3:0]  i4_v;
        begin
            pad_v = 16'd0;
            for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
                pad_v[s] = vec[s];
            end
            i4_v = 4'(idx);
            for (int unsigned j = 0; j < 8; j = j + 1) begin
                l1_v[j] = i4_v[3] ? pad_v[j + 8] : pad_v[j];
            end
            for (int unsigned j = 0; j < 4; j = j + 1) begin
                l2_v[j] = i4_v[2] ? l1_v[j + 4] : l1_v[j];
            end
            for (int unsigned j = 0; j < 2; j = j + 1) begin
                l3_v[j] = i4_v[1] ? l2_v[j + 2] : l2_v[j];
            end
            bit16_get = i4_v[0] ? l3_v[1] : l3_v[0];
        end
    endfunction

    // -------------------------------------------------------------------------
    // Resettable control, per-bank template valid bitmap, linear-memory bounds & Stack-RAT
    // -------------------------------------------------------------------------
    localparam int unsigned NBANKS     = COLD_SHADOW_BANK_EN ? 2 : 1;
    localparam int unsigned BANK_IDX_W = (NBANKS <= 1) ? 1 : $clog2(NBANKS);

    logic [BANK_IDX_W-1:0]        act_b_c;
    logic [BANK_IDX_W-1:0]        cfg_b_c;
    assign act_b_c = COLD_SHADOW_BANK_EN ? BANK_IDX_W'(active_bank_i) : {BANK_IDX_W{1'b0}};
    assign cfg_b_c = COLD_SHADOW_BANK_EN ? BANK_IDX_W'(cfg_bank_i)    : {BANK_IDX_W{1'b0}};

    logic [TPL_DEPTH-1:0]         b_tpl_valid_q [0:NBANKS-1];
    logic [TPL_DEPTH-1:0]         tpl_valid_q;
    assign tpl_valid_q = b_tpl_valid_q[act_b_c];

    logic                         linmem_en_q;
    logic [63:0]                  linmem_base_q;
    logic [63:0]                  linmem_limit_q;

    logic [EMIT_W-1:0]            s1_valid_q;
    logic [EMIT_W-1:0]            s1_tpl_ok_q;
    logic                         macro_open_q;
    logic                         zic3_beat1_q;

    // Wave 25 P5 bounded micro-loop state (`<=16` iterations, I16 guaranteed) + v2.6 base writeback/return
    logic                         loop_active_q;
    logic                         loop_is_tile_q;
    logic                         loop_is_store_q;
    logic                         loop_v26_q;
    logic                         loop_wb_pend_q;
    logic                         loop_ret_pend_q;
    logic                         loop_zext_ld_q;
    logic signed [7:0]            loop_base_off_q;
    logic signed [7:0]            loop_wb_delta_q;
    logic [15:0]                  loop_mask_q;
    logic [5:0]                   loop_rem_q;
    logic [5:0]                   loop_idx_q;
    logic [5:0]                   loop_base_reg_q;
    logic [5:0]                   loop_vd_reg_q;
    logic [2:0]                   loop_msz_q;
    logic [63:0]                  loop_pc_q;
    logic [3:0]                   loop_glen_q;

    // v2.6 Generic Multi-Function Call-Frame & Table Jump Micro-Sequencer (`cf_table_en_i`)
    logic                         wcf_active_q;
    logic                         wcf_wait_redir_q;
    logic                         wcf_top_exit_q;
    logic [2:0]                   wcf_kind_q;
    logic [2:0]                   wcf_phase_q;
    logic [5:0]                   wcf_idx_q;
    logic [63:0]                  wcf_pc_q;
    logic [3:0]                   wcf_glen_q;
    logic [63:0]                  wcf_tgt_pc_q;
    logic [11:0]                  wcf_max_idx_q;
    logic [19:0]                  wcf_tbl_off_q;
    logic [3:0]                   wcf_n_params_q;
    logic [5:0]                   wcf_n_locals_q;
    logic [4:0]                   wcf_save_regs_q;
    logic [3:0]                   wcf_rem_sp_q;
    logic                         wcf_has_res_q;
    logic [5:0]                   wcf_ret_src_q;
    logic [5:0]                   wcall_sp_q;
    logic [41:0]                  wcall_stk_q [0:31];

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
    logic                         s1_out_advance_c;
    logic                         s1_advance_c;
    logic                         s0_can_accept_c;
    logic                         s1_hold_next_c;
    logic                         trap_any_c;
    logic                         eff_omni_tpl_en_c;
    logic                         eff_loop_active_c;
    logic                         eff_wcf_active_c;
    logic                         eff_wcf_hold_c;
    logic                         eff_zic3_beat1_c;
    logic                         eff_macro_open_c;

    logic [EMIT_W*64-1:0]         s1_pc_w;
    logic [EMIT_W*4-1:0]          s1_len_w;
    logic [EMIT_W*8-1:0]          s1_vhint_w;
    logic [EMIT_W*8-1:0]          s1_ustate_w;
    logic [EMIT_W*64-1:0]         s1_f0_w;
    logic [EMIT_W*64-1:0]         s1_f1_w;
    logic [EMIT_W*64-1:0]         s1_cf_desc0_w;
    logic [EMIT_W*TPL_IDX_W-1:0]  s1_tpl_id_w;
    logic [EMIT_W*64-1:0]         tpl_rdata_w;
    logic [EMIT_W*32-1:0]         p_tpl_imm32_w;
    logic [EMIT_W*4-1:0]          out_guest_len_w;
    logic [EMIT_W-1:0]            out_sys_int_w;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [EMIT_W*8-1:0]          out_vec_hint_w;
    /* verilator lint_on UNUSEDSIGNAL */

    // Parallel per-lane pre-decoded fields & 66-bit bounds check results
    logic [EMIT_W-1:0]            p_is_linmem_w;
    logic [EMIT_W-1:0]            p_oob_w;
    logic [EMIT_W-1:0]            p_side_eff_w;
    logic [EMIT_W*64-1:0]         p_off_sum_w;
    logic [EMIT_W*64-1:0]         p_lane_imm_w;
    logic [EMIT_W-1:0]            p_zero_imm_w;

    assign eff_omni_tpl_en_c = !cf_table_en_i && (omni_tpl_en_i || vreg_win_en_i ||
                               vreg_acc_en_i || (ustate_mode_i != 2'd0) || vec_vlen256_en_i);
    assign eff_loop_active_c = eff_omni_tpl_en_c && loop_active_q;
    assign eff_wcf_active_c  = cf_table_en_i && wcf_active_q;
    assign eff_wcf_hold_c    = cf_table_en_i && (wcf_active_q || wcf_wait_redir_q);
    assign eff_zic3_beat1_c  = (EMIT_W == 2) && zic3_beat1_q;
    assign eff_macro_open_c  = eff_loop_active_c ? (!loop_is_store_q && !loop_v26_q)
                                                 : (eff_zic3_beat1_c ? 1'b1 : macro_open_q);

    // Decouple s0_can_accept_c (in_ready_o) from Stage-1 combinational trap_any_c:
    // eliminates the full emitter-to-frontend ready feedback loop!
    assign native_bypass_c  = (mode_key_i == 8'd0);
    assign s1_any_valid_c   = |s1_valid_q;
    assign s1_out_advance_c = s1_any_valid_c && !eff_loop_active_c && !eff_wcf_hold_c && !native_bypass_c &&
                              !flush_i && !rollback_valid_i && !cfg_clear_all_i &&
                              !cstack_auto_hold_i && out_ready_i;
    assign s1_advance_c     = s1_any_valid_c && !eff_loop_active_c && !eff_wcf_hold_c && !native_bypass_c &&
                              !flush_i && !rollback_valid_i && !cfg_clear_all_i &&
                              !cstack_auto_hold_i && (out_ready_i || trap_any_c);
    assign s0_can_accept_c  = !native_bypass_c && active_valid_i && chimera_entered_i &&
                              !(cfg_tpl_we_i && (cfg_b_c == act_b_c)) &&
                              !flush_i && !rollback_valid_i && !cfg_clear_all_i &&
                              !eff_loop_active_c && !eff_wcf_hold_c && !cstack_auto_hold_i &&
                              (!s1_any_valid_c || (out_ready_i && !s1_hold_next_c));
    assign in_ready_o       = s0_can_accept_c;

    // Wave 18B XOR-1: Shared 16-entry 32-bit Immediate Palette + 16-group XOR-Base
    // Control Dictionary (per-bank under COLD_SHADOW_BANK_EN so hot-switches never leak!).
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0][31:0] tpl_imm_pal_w;
    logic [15:0][31:0] tpl_xor_base_w;
    logic [4:0]        cfg_imm_pal_idx_c;
    logic [31:0]       cfg_xor_base_eff_c;
    /* verilator lint_on UNUSEDSIGNAL */

    localparam bit EFF_TPL_XOR_COMPACT =
        (USE_ICS55_HARD_SRAM && (EMIT_W == 2) && ((TPL_DEPTH == 256) || (TPL_DEPTH == 512))) ? 1'b0 : TPL_XOR_COMPACT;

    if (EFF_TPL_XOR_COMPACT) begin : g_tpl_xor_pal_on
        logic [15:0][31:0] tpl_imm_pal_q     [0:NBANKS-1];
        logic [4:0]        tpl_imm_pal_cnt_q [0:NBANKS-1];
        logic [15:0][31:0] tpl_xor_base_q    [0:NBANKS-1];
        logic [15:0]       tpl_xor_base_v_q  [0:NBANKS-1];
        logic              cfg_imm_pal_new_c;
        logic [3:0]        cfg_xor_grp_c;

        assign tpl_imm_pal_w      = tpl_imm_pal_q[act_b_c];
        assign tpl_xor_base_w     = tpl_xor_base_q[act_b_c];
        assign cfg_xor_grp_c      = 4'(cfg_tpl_idx_i >> 4);
        assign cfg_xor_base_eff_c = (!cfg_stage_scrub_i && tpl_xor_base_v_q[cfg_b_c][cfg_xor_grp_c])
                                  ? tpl_xor_base_q[cfg_b_c][cfg_xor_grp_c]
                                  : cfg_tpl_wdata_i[31:0];

        always_comb begin : comb_tpl_imm_pal_alloc
            logic found_v;
            cfg_imm_pal_idx_c = 5'd0;
            cfg_imm_pal_new_c = 1'b0;
            found_v           = 1'b0;
            if (cfg_tpl_wdata_i[63:32] != 32'd0) begin
                if (cfg_stage_scrub_i) begin
                    cfg_imm_pal_idx_c = 5'd1;
                    cfg_imm_pal_new_c = 1'b1;
                end else begin
                    for (int unsigned pi = 0; pi < 16; pi = pi + 1) begin
                        if (!found_v && (5'(pi) < tpl_imm_pal_cnt_q[cfg_b_c]) &&
                            (tpl_imm_pal_q[cfg_b_c][pi] == cfg_tpl_wdata_i[63:32])) begin
                            cfg_imm_pal_idx_c = 5'(pi) + 5'd1;
                            found_v           = 1'b1;
                        end
                    end
                    if (!found_v && (tpl_imm_pal_cnt_q[cfg_b_c] < 5'd16)) begin
                        cfg_imm_pal_idx_c = tpl_imm_pal_cnt_q[cfg_b_c] + 5'd1;
                        cfg_imm_pal_new_c = 1'b1;
                    end
                end
            end
        end

        always_ff @(posedge clk_i) begin : ff_tpl_xor_pal
            if (!rst_n_i) begin
                for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                    tpl_imm_pal_cnt_q[bi] <= 5'd0;
                    tpl_xor_base_v_q[bi]  <= 16'd0;
                end
            end else if (cold_en_i) begin
                if (cfg_clear_all_i) begin
                    for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                        tpl_imm_pal_cnt_q[bi] <= 5'd0;
                        tpl_xor_base_v_q[bi]  <= 16'd0;
                    end
                end else if (cfg_stage_scrub_i) begin
                    if (cfg_tpl_we_i) begin
                        tpl_xor_base_v_q[cfg_b_c]               <= (16'd1 << cfg_xor_grp_c);
                        tpl_xor_base_q[cfg_b_c][cfg_xor_grp_c]  <= cfg_tpl_wdata_i[31:0];
                        if (cfg_tpl_wdata_i[63:32] != 32'd0) begin
                            tpl_imm_pal_q[cfg_b_c][4'd0] <= cfg_tpl_wdata_i[63:32];
                            tpl_imm_pal_cnt_q[cfg_b_c]   <= 5'd1;
                        end else begin
                            tpl_imm_pal_cnt_q[cfg_b_c]   <= 5'd0;
                        end
                    end else begin
                        tpl_imm_pal_cnt_q[cfg_b_c] <= 5'd0;
                        tpl_xor_base_v_q[cfg_b_c]  <= 16'd0;
                    end
                end else if (cfg_tpl_we_i) begin
                    if (!tpl_xor_base_v_q[cfg_b_c][cfg_xor_grp_c]) begin
                        tpl_xor_base_v_q[cfg_b_c][cfg_xor_grp_c] <= 1'b1;
                        tpl_xor_base_q[cfg_b_c][cfg_xor_grp_c]   <= cfg_tpl_wdata_i[31:0];
                    end
                    if (cfg_imm_pal_new_c) begin
                        tpl_imm_pal_q[cfg_b_c][tpl_imm_pal_cnt_q[cfg_b_c][3:0]] <= cfg_tpl_wdata_i[63:32];
                        tpl_imm_pal_cnt_q[cfg_b_c]                              <= tpl_imm_pal_cnt_q[cfg_b_c] + 5'd1;
                    end
                end
            end
        end
    end else begin : g_tpl_xor_pal_off
        assign tpl_imm_pal_w      = '0;
        assign tpl_xor_base_w     = '0;
        assign cfg_imm_pal_idx_c  = 5'd0;
        assign cfg_xor_base_eff_c = 32'd0;
    end

    /* verilator lint_off UNUSEDSIGNAL */
    logic [EMIT_W*64-1:0] hard_tpl_rdata_w;
    /* verilator lint_on UNUSEDSIGNAL */

    if (USE_ICS55_HARD_SRAM && !EFF_TPL_XOR_COMPACT && (EMIT_W == 2) &&
        ((TPL_DEPTH == 256) || (TPL_DEPTH == 512))) begin : g_hard_emit_sram
        logic [1:0]             hard_tpl_re_c;
        logic [2*TPL_IDX_W-1:0] hard_tpl_raddr_c;
        logic [EMIT_W*64-1:0]   b_hard_tpl_rdata_w [0:NBANKS-1];
        for (genvar hb = 0; hb < 2; hb++) begin : g_hard_tpl_req
            assign hard_tpl_re_c[hb]                           = cold_en_i && s0_can_accept_c && in_valid_i[hb];
            assign hard_tpl_raddr_c[hb*TPL_IDX_W +: TPL_IDX_W] = in_tpl_id_i[hb*TPL_IDX_W +: TPL_IDX_W];
        end
        for (genvar gb = 0; gb < NBANKS; gb++) begin : g_hard_emit_bank
            logic gb_is_act_c, gb_is_cfg_c;
            logic gb_we_c;
            assign gb_is_act_c = (BANK_IDX_W'(gb) == act_b_c);
            assign gb_is_cfg_c = (BANK_IDX_W'(gb) == cfg_b_c);
            assign gb_we_c     = cold_en_i && gb_is_cfg_c && cfg_tpl_we_i;

            w4_chimera_emit_sram_ics55 #(
                .LANES     (2),
                .TPL_DEPTH (TPL_DEPTH)
            ) u_emit_sram_ics55 (
                .clk_i   (clk_i),
                .rst_ni  (rst_n_i),
                .re_i    ((gb_is_act_c && !gb_we_c) ? hard_tpl_re_c : 2'b00),
                .raddr_i (hard_tpl_raddr_c),
                .rdata_o (b_hard_tpl_rdata_w[gb]),
                .we_i    (gb_we_c),
                .waddr_i (cfg_tpl_idx_i[TPL_IDX_W-1:0]),
                .wdata_i (cfg_tpl_wdata_i)
            );
        end
        assign hard_tpl_rdata_w = b_hard_tpl_rdata_w[act_b_c];
    end else begin : g_no_hard_emit_sram
        assign hard_tpl_rdata_w = '0;
    end

    for (genvar b = 0; b < EMIT_W; b++) begin : g_tpl_bank
        logic [63:0]           bank_rdata_q;
        logic [63:0]           lane_pc_q;
        logic [3:0]            lane_len_q;
        logic [7:0]            lane_vhint_q;
        logic [7:0]            lane_ustate_q;
        logic                  lane_defer_slot_q;
        logic [63:0]           lane_defer_br_pc_q;
        logic [63:0]           lane_f0_q;
        logic [63:0]           lane_f1_q;
        logic [63:0]           lane_cf_desc0_q;
        logic [TPL_IDX_W-1:0]  lane_tpl_id_q;
        logic [4:0]            in_len_raw_c;
        logic [3:0]            in_len_clamp_c;
        logic [TPL_IDX_W-1:0]  bank_in_id_c;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [TPL_IDX_W-1:0]  bank_addr_c;
        /* verilator lint_on UNUSEDSIGNAL */
        logic                  bank_re_c;

        // Parallel bounds-guard & immediate wires for lane b
        logic [3:0]            b_kind_c;
        logic [1:0]            b_dom_c;
        logic                  b_use_imm_c;
        logic                  b_ext_alu_c;
        logic                  b_flag0_c;
        logic                  b_flag1_c;
        logic [5:0]            b_native_op_c;
        logic [2:0]            b_aux_ctrl_c;
        logic [2:0]            b_aux_ext_c;
        logic [2:0]            b_eff_msz_c;
        logic                  b_is_mmio_c;
        logic [31:0]           b_imm32_c;
        logic [5:0]            b_acc_bytes_c;
        logic [63:0]           b_static_off_c;
        logic [63:0]           b_off_sum_c;
        logic [64:0]           b_f0_plus_acc_c;
        logic [65:0]           b_end66_c;
        logic [63:0]           b_base_plus_f0_c;
        logic                  b_is_linmem_c;
        logic                  b_oob_c;
        logic [63:0]           b_ea_c;
        logic [63:0]           b_br_rel_tgt_c;
        logic [5:0]            b_guard_m6_c;
        logic [15:0]           b_guard_mask16_c;
        logic                  b_guard_hi48_c;
        logic [63:0]           b_guard_imm_c;
        logic [63:0]           b_csum_imm_c;
        logic                  b_f0_zero_c;
        logic                  b_f1_zero_c;
        logic                  b_imm32_zero_c;

        assign bank_in_id_c = in_tpl_id_i[b*TPL_IDX_W +: TPL_IDX_W];
        assign bank_addr_c  = cfg_tpl_we_i ? cfg_tpl_idx_i : bank_in_id_c;
        assign bank_re_c    = s0_can_accept_c && in_valid_i[b];

        if (USE_ICS55_HARD_SRAM && !EFF_TPL_XOR_COMPACT && (EMIT_W == 2) &&
            ((TPL_DEPTH == 256) || (TPL_DEPTH == 512))) begin : g_tpl_hard64
            /* verilator lint_off UNUSEDSIGNAL */
            logic [TPL_IDX_W-1:0] unused_bank_addr_c;
            assign unused_bank_addr_c = bank_addr_c;
            /* verilator lint_on UNUSEDSIGNAL */
            assign bank_rdata_q = hard_tpl_rdata_w[b*64 +: 64];
        end else if (!EFF_TPL_XOR_COMPACT) begin : g_tpl_full64
            logic [NBANKS*64-1:0] b_lane_rdata_w;
            for (genvar gb = 0; gb < NBANKS; gb = gb + 1) begin : g_behav_full64_bank
                (* ram_style = "block" *) logic [63:0] tpl_mem_q [TPL_DEPTH];
                logic [63:0]          lane_rdata_q;
                logic                 gb_is_act_c, gb_is_cfg_c, gb_we_c, gb_re_c;
                logic [TPL_IDX_W-1:0] gb_addr_c;
                assign gb_is_act_c = (BANK_IDX_W'(gb) == act_b_c);
                assign gb_is_cfg_c = (BANK_IDX_W'(gb) == cfg_b_c);
                assign gb_we_c     = gb_is_cfg_c && cfg_tpl_we_i;
                assign gb_re_c     = gb_is_act_c && bank_re_c && !gb_we_c;
                assign gb_addr_c   = gb_we_c ? cfg_tpl_idx_i : bank_in_id_c;
                always_ff @(posedge clk_i) begin : ff_tpl_sram
                    if (cold_en_i && gb_we_c) begin
                        tpl_mem_q[gb_addr_c] <= cfg_tpl_wdata_i;
                    end
                    if (cold_en_i && gb_re_c) begin
                        lane_rdata_q <= tpl_mem_q[gb_addr_c];
                    end
                end
                assign b_lane_rdata_w[gb*64 +: 64] = lane_rdata_q;
            end
            assign bank_rdata_q = b_lane_rdata_w[act_b_c*64 +: 64];
        end else begin : g_tpl_xor_cmp37
            logic [63:0] b_lane_rdata_w [0:NBANKS-1];
            for (genvar gb = 0; gb < NBANKS; gb = gb + 1) begin : g_behav_cmp37_bank
                (* ram_style = "block" *) logic [36:0] tpl_mem_cmp_q [TPL_DEPTH];
                logic [36:0]          bank_cmp_q;
                logic [3:0]           bank_grp_q;
                logic [31:0]          bank_imm_dec_c;
                logic                 gb_is_act_c, gb_is_cfg_c, gb_we_c, gb_re_c;
                logic [TPL_IDX_W-1:0] gb_addr_c;
                assign gb_is_act_c = (BANK_IDX_W'(gb) == act_b_c);
                assign gb_is_cfg_c = (BANK_IDX_W'(gb) == cfg_b_c);
                assign gb_we_c     = gb_is_cfg_c && cfg_tpl_we_i;
                assign gb_re_c     = gb_is_act_c && bank_re_c && !gb_we_c;
                assign gb_addr_c   = gb_we_c ? cfg_tpl_idx_i : bank_in_id_c;
                always_ff @(posedge clk_i) begin : ff_tpl_sram_cmp
                    if (cold_en_i && gb_we_c) begin
                        tpl_mem_cmp_q[gb_addr_c] <= {cfg_imm_pal_idx_c, cfg_tpl_wdata_i[31:0] ^ cfg_xor_base_eff_c};
                    end
                    if (cold_en_i && gb_re_c) begin
                        bank_cmp_q <= tpl_mem_cmp_q[gb_addr_c];
                        bank_grp_q <= 4'(gb_addr_c >> 4);
                    end
                end
                assign bank_imm_dec_c     = (bank_cmp_q[36:32] == 5'd0)
                                            ? 32'd0
                                            : tpl_imm_pal_w[4'(bank_cmp_q[36:32] - 5'd1)];
                assign b_lane_rdata_w[gb] = {bank_imm_dec_c, bank_cmp_q[31:0] ^ tpl_xor_base_w[bank_grp_q]};
            end
            assign bank_rdata_q = b_lane_rdata_w[act_b_c];
        end

        // Unreset Stage-1 payload latch (guarded by reset s1_valid_q[b])
        assign in_len_raw_c   = in_len_i[b*5 +: 5];
        assign in_len_clamp_c = (in_len_raw_c == 5'd0)  ? 4'd4
                              : (in_len_raw_c > 5'd15)  ? 4'd15
                                                        : in_len_raw_c[3:0];

        always_ff @(posedge clk_i) begin : ff_s1_payload
            if (cold_en_i && bank_re_c) begin
                lane_pc_q          <= in_pc_i[b*64 +: 64];
                lane_len_q         <= in_len_clamp_c;
                lane_vhint_q       <= in_vec_hint_i[b*8 +: 8];
                lane_ustate_q      <= in_ustate_i[b*8 +: 8];
                lane_defer_slot_q  <= in_defer_slot_i[b];
                lane_defer_br_pc_q <= in_defer_br_pc_i[b*64 +: 64];
                lane_f0_q          <= in_field0_i[b*64 +: 64];
                lane_f1_q          <= in_field1_i[b*64 +: 64];
                lane_cf_desc0_q    <= in_cf_desc0_i[b*64 +: 64];
                lane_tpl_id_q      <= bank_in_id_c;
            end
        end

        // Zero-cycle parallel 66-bit wrap-safe Linear-Memory Sandbox Bounds Guard:
        // Reassociates (f0 + acc_bytes) in parallel with static_off mux (pure word-level bvadd
        // for fast SMT/k-induction + shallow carry tree).
        assign b_kind_c        = bank_rdata_q[3:0];
        assign b_dom_c         = bank_rdata_q[5:4];
        assign b_use_imm_c     = bank_rdata_q[10];
        assign b_ext_alu_c     = bank_rdata_q[13];
        assign b_flag0_c       = bank_rdata_q[14];
        assign b_flag1_c       = bank_rdata_q[15];
        assign b_native_op_c   = bank_rdata_q[21:16];
        assign b_aux_ctrl_c    = bank_rdata_q[24:22];
        assign b_is_mmio_c     = bank_rdata_q[26];
        assign b_aux_ext_c     = bank_rdata_q[30:28];
        assign b_imm32_c       = bank_rdata_q[63:32];

        logic        b_v26_desc_en_c;
        logic        b_is_static_slot_c;
        logic        b_is_reg_global_c;
        logic [63:0] b_v26_sext13_c;
        logic [63:0] b_v26_imm_c;
        assign b_v26_desc_en_c    = !stack_rat_en_i && b_imm32_c[31] &&
                                    !((b_kind_c == TPL_ALU) && b_ext_alu_c && (b_native_op_c >= OMNI_OP_GUARD));
        assign b_is_static_slot_c = cf_table_en_i && stack_rat_en_i && b_use_imm_c &&
                                    (((b_kind_c == TPL_LINMEM_LOAD)  && (bank_rdata_q[7:6] == 2'd0)) ||
                                     ((b_kind_c == TPL_LINMEM_STORE) && (bank_rdata_q[7:6] == 2'd1)));
        assign b_is_reg_global_c  = b_is_static_slot_c && (lane_f0_q[63:2] == 62'd0);
        assign b_v26_sext13_c    = {{51{b_imm32_c[29]}}, b_imm32_c[29:17]};
        always_comb begin : comb_b_v26_imm
            case (b_imm32_c[11:9])
                3'd0:    b_v26_imm_c = lane_f1_q;
                3'd1:    b_v26_imm_c = lane_f1_q + b_v26_sext13_c;
                3'd2:    b_v26_imm_c = b_v26_sext13_c;
                3'd3:    b_v26_imm_c = (b_imm32_c[17] ? ((lane_pc_q + 64'd4) & ~64'd3)
                                                      : (lane_pc_q + (b_imm32_c[18] ? 64'd4 : 64'd0))) + lane_f1_q;
                3'd4:    b_v26_imm_c = lane_pc_q + {60'd0, lane_len_q} +
                                       (b_imm32_c[17] ? {63'd0, b_imm32_c[18]}
                                                      : (b_imm32_c[18] ? {{32{lane_f1_q[31]}}, lane_f1_q[31:0]} : lane_f1_q));
                3'd5:    b_v26_imm_c = {lane_pc_q[63:12], 12'd0} + lane_f1_q;
                3'd6:    b_v26_imm_c = b_imm32_c[18]
                                       ? (b_imm32_c[17] ? {{32{lane_f1_q[63]}}, lane_f1_q[63:32]} : {32'd0, lane_f1_q[63:32]})
                                       : (b_imm32_c[17] ? {{48{lane_f1_q[31]}}, lane_f1_q[31:16]} : {48'd0, lane_f1_q[31:16]});
                default: b_v26_imm_c = b_imm32_c[18]
                                       ? (b_imm32_c[17] ? {{32{lane_f1_q[31]}}, lane_f1_q[31:0]}  : {32'd0, lane_f1_q[31:0]})
                                       : (b_imm32_c[17] ? {{48{lane_f1_q[15]}}, lane_f1_q[15:0]}  : {48'd0, lane_f1_q[15:0]});
            endcase
        end

        assign b_is_linmem_c   = !b_is_reg_global_c &&
                                 ((b_kind_c == TPL_LINMEM_LOAD) ||
                                  (b_kind_c == TPL_LINMEM_STORE) ||
                                  (b_kind_c == TPL_LINMEM_AMO));
        assign b_eff_msz_c     = ((b_dom_c == DOM_VEC) && (b_aux_ctrl_c == MSZ_16B) &&
                                  ((vec_vlen256_en_i && !lane_vhint_q[7]) ||
                                   (lane_vhint_q[7:5] == 3'b101)))
                                 ? MSZ_32B : b_aux_ctrl_c;
        assign b_acc_bytes_c   = mem_access_bytes(b_eff_msz_c);
        assign b_static_off_c  = b_v26_desc_en_c ? b_v26_imm_c : (b_use_imm_c ? {32'd0, b_imm32_c} : lane_f1_q);

        logic [63:0] b_eff_f0_off_c;
        assign b_eff_f0_off_c  = (b_is_static_slot_c && !b_is_reg_global_c)
                                 ? {lane_f0_q[60:0], 3'b000}
                                 : ((cf_table_en_i ||
                                     (!stack_rat_en_i && !linmem_guard_en_i && (bank_rdata_q[6] || b_v26_desc_en_c)))
                                    ? 64'd0 : lane_f0_q);
        assign b_f0_plus_acc_c = {1'b0, b_eff_f0_off_c} + {59'd0, b_acc_bytes_c};
        assign b_end66_c       = {1'b0, b_f0_plus_acc_c} + {2'b00, b_static_off_c};
        assign b_oob_c         = (b_is_linmem_c && linmem_guard_en_i && !MUT_SKIP_BOUNDS_CHECK)
                                 ? (!linmem_en_q || (b_acc_bytes_c == 6'd0) || (b_end66_c > {2'b00, linmem_limit_q}))
                                 : 1'b0;

        // Effective address starts (linmem_base + eff_f0_off) straight from FFs, parallel to static_off mux
        assign b_off_sum_c      = b_eff_f0_off_c + b_static_off_c;
        assign b_base_plus_f0_c = linmem_base_q + b_eff_f0_off_c;
        assign b_ea_c           = b_base_plus_f0_c + b_static_off_c;

        assign b_guard_m6_c     = {b_aux_ext_c, b_aux_ctrl_c};
        assign b_guard_mask16_c = {{10{b_guard_m6_c[5]}}, b_guard_m6_c};
        assign b_guard_hi48_c   = b_flag1_c ||
                                  ((b_guard_mask16_c == 16'hFFFF) && (b_imm32_c[31:28] == 4'hF));
        assign b_guard_imm_c    = (lane_f1_q != 64'd0)
                                  ? lane_f1_q
                                  : {15'd0, b_guard_hi48_c, b_imm32_c[15:0], b_guard_mask16_c, b_imm32_c[31:16]};
        assign b_csum_imm_c     = {lane_f1_q[63:1], lane_f1_q[0] | b_imm32_c[0]};

        assign tpl_rdata_w[b*64 +: 64]               = bank_rdata_q;
        assign p_tpl_imm32_w[b*32 +: 32]             = b_imm32_c;
        assign s1_pc_w[b*64 +: 64]                   = ((ustate_mode_i == 2'd2) && lane_defer_slot_q)
                                                       ? lane_defer_br_pc_q : lane_pc_q;
        assign s1_len_w[b*4 +: 4]                    = lane_len_q;
        assign s1_vhint_w[b*8 +: 8]                  = lane_vhint_q;
        assign s1_ustate_w[b*8 +: 8]                 = lane_ustate_q;
        assign s1_f0_w[b*64 +: 64]                   = lane_f0_q;
        assign s1_f1_w[b*64 +: 64]                   = lane_f1_q;
        assign s1_cf_desc0_w[b*64 +: 64]             = cf_table_en_i ? lane_cf_desc0_q : 64'd0;
        assign s1_tpl_id_w[b*TPL_IDX_W +: TPL_IDX_W] = lane_tpl_id_q;
        assign p_is_linmem_w[b]                      = b_is_linmem_c;
        assign p_oob_w[b]                            = b_oob_c;
        assign p_side_eff_w[b]                       = !b_is_reg_global_c &&
                                                       ((b_kind_c == TPL_LINMEM_STORE) ||
                                                        (b_kind_c == TPL_LINMEM_AMO) ||
                                                        b_is_mmio_c);
        assign p_off_sum_w[b*64 +: 64]               = b_off_sum_c;
        assign b_f0_zero_c     = (lane_f0_q == 64'd0);
        assign b_f1_zero_c     = (lane_f1_q == 64'd0);
        assign b_imm32_zero_c  = (b_imm32_c == 32'd0);
        assign p_zero_imm_w[b] = b_v26_desc_en_c
                                   ? (b_v26_imm_c == 64'd0)
                                   : (((b_kind_c == TPL_REG_DIRECT) || !stack_rat_en_i)
                                      ? b_f1_zero_c
                                      : (b_use_imm_c ? b_f0_zero_c : b_imm32_zero_c));
        assign b_br_rel_tgt_c  = lane_pc_q + (b_ext_alu_c ? {60'd0, lane_len_q} : 64'd0) + lane_f1_q;
        assign p_lane_imm_w[b*64 +: 64]              = (cf_table_en_i && (lane_cf_desc0_q[2:0] >= 3'd1) && (lane_cf_desc0_q[2:0] <= 3'd3))
                                                         ? (cf_code_base_i + {49'd0, lane_cf_desc0_q[17:3]}) :
                                                       b_is_reg_global_c ? 64'd0 :
                                                       b_is_linmem_c ? b_ea_c :
                                                       b_v26_desc_en_c ? b_v26_imm_c :
                                                       (eff_omni_tpl_en_c && !cf_table_en_i && (b_kind_c == TPL_ALU) && b_ext_alu_c && b_use_imm_c && (b_native_op_c == OMNI_OP_GUARD) && !b_flag0_c) ? b_guard_imm_c :
                                                       (eff_omni_tpl_en_c && !cf_table_en_i && (b_kind_c == TPL_ALU) && b_ext_alu_c && b_use_imm_c && (b_native_op_c == OMNI_OP_FOLD_CSUM)) ? b_csum_imm_c :
                                                       ((b_kind_c == TPL_BRANCH) && b_flag0_c) ? b_br_rel_tgt_c :
                                                       (cstack_auto_en_i && (b_kind_c == TPL_BRANCH) && !b_flag0_c &&
                                                        ((b_native_op_c == 6'd2) || (b_native_op_c == 6'd3))) ? cstack_auto_br_tgt_i :
                                                       ((b_kind_c == TPL_REG_DIRECT) || !stack_rat_en_i) ? lane_f1_q :
                                                       ((b_kind_c == TPL_PUSH_IMM) || b_use_imm_c)
                                                         ? lane_f0_q
                                                         : {32'd0, b_imm32_c};
    end

    // -------------------------------------------------------------------------
    // Stage 1A: Parallel Pre-Decode, 5-Bit SP/Open Prefix-Sum, Parallel
    //           Stack-RAT Read + 4-Lane Forwarding Bypass & Single-Pass Update
    //   * Decouples 66-bit bounds check & static traps from Stack-RAT chain!
    //   * Eliminates 4-deep serial 16-entry RAT mux/CAM/update cascade!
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
    logic [EMIT_W-1:0]     l_imm_zero_c;   // 1 = forced 0 immediate (Wave 18B O3a Self-XOR)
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
    logic [EMIT_W-1:0]     l_pair_imm_c;
    logic [EMIT_W-1:0]     l_post_zext_c;
    logic [EMIT_W-1:0]     l_lane_sh32_c;
    logic [EMIT_W-1:0]     l_shape_ic2_c;
    logic [EMIT_W-1:0]     l_vreg_fill2_c;
    logic [EMIT_W-1:0]     l_vreg_spill2_c;
    logic [EMIT_W-1:0]     l_func_exit2_c;
    logic [EMIT_W-1:0]     l_it4_c;
    logic [EMIT_W*64-1:0]  l_aux_imm_c;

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

    logic                  s1_active_c;
    assign s1_active_c = !native_bypass_c && !flush_i && !rollback_valid_i &&
                         !cfg_clear_all_i && !eff_loop_active_c && !eff_wcf_hold_c &&
                         !cstack_auto_hold_i && s1_any_valid_c;

    // Parallel per-lane pre-decoded fields, single-adder SP prefix, and base Stack-RAT reads
    logic [EMIT_W-1:0]                  p_lane_en_c;
    logic [EMIT_W-1:0]                  p_v26_desc_c;
    logic [EMIT_W-1:0]                  p_hi_local_c;
    logic [EMIT_W-1:0]                  p_reg_global_c;
    logic [EMIT_W-1:0][2:0]             p_cf_kind_c;
    logic                               wcf_start_c;
    logic                               loop_start_v26_c;
    logic                               loop_start_wb_en_c;
    logic                               loop_start_ret_en_c;
    logic                               loop_start_zext_ld_c;
    logic signed [7:0]                  loop_start_base_off_c;
    logic signed [7:0]                  loop_start_wb_delta_c;
    logic signed [7:0]                  loop_iter0_off_c;
    logic [EMIT_W-1:0]                  p_idx31_zero_c;
    logic [EMIT_W-1:0]                  p_is_omni_guard_c;
    logic [EMIT_W-1:0]                  p_is_omni_csum_c;
    logic [EMIT_W-1:0]                  p_is_shape_ic_c;
    logic [EMIT_W-1:0]                  p_is_loop_mask_c;
    logic [EMIT_W-1:0]                  p_is_loop_tile_c;
    logic [EMIT_W-1:0]                  p_is_it4_c;
    logic [EMIT_W-1:0]                  p_vreg_move_c;
    logic [EMIT_W-1:0]                  p_vreg_src_hi_c;
    logic [EMIT_W-1:0]                  p_vreg_dst_hi_c;
    logic [EMIT_W-1:0]                  p_cs_push_blk_c;
    logic [EMIT_W-1:0]                  p_cs_push_loop_c;
    logic [EMIT_W-1:0]                  p_cs_pop_end_c;
    logic [EMIT_W-1:0]                  p_cs_func_ret_c;
    logic [EMIT_W-1:0]                  p_cs_func_exit_c;
    logic [EMIT_W-1:0]                  p_cs_branch_c;
    logic [EMIT_W-1:0]                  p_cs_unsup_cf_c;
    logic [EMIT_W-1:0]                  p_cs_any_c;
    logic                               lane1_defer_c;
    logic                               zic3_split_req_c;
    logic                               loop_start_c;
    logic                               loop_more_after_start_c;
    logic [SLOT_IDX_W-1:0]              loop_start_lane_c;
    logic                               loop_start_is_tile_c;
    logic                               loop_start_is_store_c;
    logic [15:0]                        loop_start_mask_c;
    logic [15:0]                        loop_start_next_mask_c;
    logic [5:0]                         loop_start_iters_c;
    logic [5:0]                         loop_start_base_reg_c;
    logic [5:0]                         loop_start_vd_reg_c;
    logic [2:0]                         loop_start_msz_c;
    logic [63:0]                        eff_vreg_base_c;

    assign eff_vreg_base_c = (vreg_base_pa_i != 64'd0) ? vreg_base_pa_i : linmem_base_q;
    logic [EMIT_W-1:0][3:0]             p_kind_c;
    logic [EMIT_W-1:0][1:0]             p_dom_c;
    logic [EMIT_W-1:0][1:0]             p_pop_cnt_c;
    logic [EMIT_W-1:0]                  p_push_en_c;
    logic [EMIT_W-1:0]                  p_macro_cont_c;
    logic [EMIT_W-1:0]                  p_use_imm_c;
    logic [EMIT_W-1:0]                  p_wr_aux6_c;
    logic [EMIT_W-1:0]                  p_rd_aux6_c;
    logic [EMIT_W-1:0]                  p_is_ext_alu_c;
    logic [EMIT_W-1:0]                  p_op_flag0_c;
    logic [EMIT_W-1:0]                  p_op_flag1_c;
    logic [EMIT_W-1:0][5:0]             p_native_op_c;
    logic [EMIT_W-1:0][2:0]             p_aux_ctrl_c;
    logic [EMIT_W-1:0][2:0]             p_aux_ext_c;
    logic [EMIT_W-1:0]                  p_aux_ext_en_c;
    logic [EMIT_W-1:0]                  p_ztso_force_c;
    logic [EMIT_W-1:0]                  p_is_mmio_c;
    logic [EMIT_W-1:0]                  p_is_sys_c;
    logic [EMIT_W-1:0][5:0]             p_f0_lo_c;
    logic [EMIT_W-1:0][5:0]             p_dst_loc_c;
    logic [EMIT_W-1:0]                  p_uses_stack_c;
    logic [EMIT_W-1:0][SP_W-1:0]        p_sp_in_c;
    logic [EMIT_W-1:0][SP_W-1:0]        p_after_pop_c;
    logic [EMIT_W-1:0]                  p_open_in_c;
    logic [EMIT_W-1:0][STACK_IDX_W-1:0] p_idx0_c;
    logic [EMIT_W-1:0][STACK_IDX_W-1:0] p_idx1_c;
    logic [EMIT_W-1:0][STACK_IDX_W-1:0] p_idx2_c;
    logic [EMIT_W-1:0][5:0]             p_base_r0_c;
    logic [EMIT_W-1:0][5:0]             p_base_r1_c;
    logic [EMIT_W-1:0][5:0]             p_base_r2_c;
    logic [EMIT_W-1:0][1:0]             p_base_d0_c;
    logic [EMIT_W-1:0][1:0]             p_base_d1_c;
    logic [EMIT_W-1:0][STACK_DEPTH-1:0] p_base_alias_c;
    logic [EMIT_W-1:0]                  p_pre_trap_c;
    logic [EMIT_W-1:0]                  p_pre_trap_oob_c;
    logic [EMIT_W-1:0][7:0]             p_pre_trap_code_c;
    logic [EMIT_W-1:0][63:0]            p_pre_trap_tval_c;
    logic [SP_W-1:0]                    p_final_sp_c;
    logic                               p_final_open_c;

    // Parallel alias hazard, fold decisions, slot positions, temp offsets (ZERO 6-bit RAT dependency!)
    logic [EMIT_W-1:0]                  p_alias_haz_c;
    logic [EMIT_W-1:0][SLOT_IDX_W-1:0]  p_lp_lane_c;
    logic [EMIT_W-1:0]                  p_imm_fold_c;
    logic [EMIT_W-1:0]                  p_cmp_br_fuse_c;
    logic [EMIT_W-1:0]                  p_addr_mem_fuse_c;
    logic [EMIT_W-1:0][2:0]             p_addr_mem_scale_c;
    logic [EMIT_W-1:0]                  p_stk_fold_c;
    logic [EMIT_W-1:0][3:0]             p_lane_slot_pos_c;
    logic [EMIT_W-1:0][3:0]             p_temp_base_c;
    logic [EMIT_W-1:0]                  l_slot_ovf_c;

    // Decoupled per-lane Stack-RAT action descriptors (indices & enables ready BEFORE 6-bit bypass!)
    logic [EMIT_W-1:0]                  act_wr_en_c;
    logic [EMIT_W-1:0][STACK_IDX_W-1:0] act_widx_c;
    logic [EMIT_W-1:0]                  act_is_tee_c;
    logic [EMIT_W-1:0]                  act_is_dup_c;
    logic [EMIT_W-1:0]                  act_swap_en_c;
    logic [EMIT_W-1:0][5:0]             act_static_wreg_c;
    logic [EMIT_W-1:0][1:0]             act_static_wdom_c;
    logic [EMIT_W-1:0]                  act_cow_c;
    logic [EMIT_W-1:0][5:0]             act_cow_new_c;
    logic [EMIT_W-1:0][STACK_DEPTH-1:0] p_alias_vec_c;
    logic [EMIT_W-1:0]                  p_push_loc_fold_c;
    logic                               canon_flush_req_c;
    logic [3:0]                         canon_slot_c;
    logic [5:0]                         canon_src_reg_c;
    logic                               canon_more_c;
    logic                               canon_close_macro_c;
    logic [1:0]                         nc_uop_cnt_q;
    logic                               next_rat_canon_c;
    logic [EMIT_W-1:0][5:0]             act_wreg_c;
    logic [EMIT_W-1:0][1:0]             act_wdom_c;
    logic [EMIT_W-1:0][5:0]             act_sr0_c;
    logic [EMIT_W-1:0][5:0]             act_sr1_c;
    logic [EMIT_W-1:0][1:0]             act_sd0_c;
    logic [EMIT_W-1:0][1:0]             act_sd1_c;

    // Stage 1A-0 scratch vectors (module-scope for Yosys read_verilog -sv formal compatibility)
    logic [EMIT_W-1:0][SP_W-1:0] p_pops_c;
    logic [EMIT_W-1:0][SP_W-1:0] p_pushes_c;
    logic [EMIT_W-1:0][SP_W-1:0] p_delta_sp_c;
    logic [EMIT_W:0][SP_W-1:0]   p_pref_d_c;

    // Stage 1A-0: Parallel per-lane template decode + balanced 2-level SP prefix + parallel RAT reads
    always_comb begin : comb_predecode_sp_rat_rd
        logic [SP_W-1:0]             sp_v;
        logic [SP_W-1:0]             apop_v;
        logic [SP_W:0]               apush_v;
        logic [SP_W-1:0]             d01_v;
        logic [SP_W-1:0]             d23_v;
        logic [SP_W-1:0]             d_raw_v;
        logic                        open_v;
        logic                        upd_open_v;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [EMIT_W-1:0]           raw_multi_v;
        logic [63:0]                 w_v;
        /* verilator lint_on UNUSEDSIGNAL */
        logic [7:0]                  vd8_v, vs18_v, vs28_v;

        p_pops_c         = '0;
        p_pushes_c       = '0;
        p_delta_sp_c     = '0;
        p_pref_d_c       = '0;
        p_v26_desc_c     = '0;
        p_hi_local_c     = '0;
        p_reg_global_c   = '0;
        p_cf_kind_c      = '0;
        p_idx31_zero_c    = '0;
        p_is_omni_guard_c = '0;
        p_is_omni_csum_c  = '0;
        p_is_shape_ic_c   = '0;
        p_is_loop_mask_c  = '0;
        p_is_loop_tile_c  = '0;
        p_is_it4_c        = '0;
        p_vreg_move_c     = '0;
        p_vreg_src_hi_c   = '0;
        p_vreg_dst_hi_c   = '0;
        p_cs_push_blk_c   = '0;
        p_cs_push_loop_c  = '0;
        p_cs_pop_end_c    = '0;
        p_cs_func_ret_c   = '0;
        p_cs_func_exit_c  = '0;
        p_cs_branch_c     = '0;
        p_cs_unsup_cf_c   = '0;
        p_cs_any_c        = '0;
        lane1_defer_c    = 1'b0;
        raw_multi_v      = '0;
        vd8_v            = 8'd0;
        vs18_v           = 8'd0;
        vs28_v           = 8'd0;
        act_wr_en_c      = '0;
        act_widx_c       = '0;
        act_is_tee_c     = '0;
        act_is_dup_c     = '0;
        act_swap_en_c    = '0;
        sp_v             = '0;
        apop_v           = '0;
        apush_v          = '0;
        d01_v            = '0;
        d23_v            = '0;
        d_raw_v          = '0;
        open_v           = eff_macro_open_c;
        upd_open_v       = 1'b0;
        w_v              = 64'd0;

        // 1a. Pre-extract static template & Omni flags per lane (zero RAT chain!)
        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            w_v               = tpl_rdata_w[i*64 +: 64];
            p_kind_c[i]       = w_v[3:0];
            p_dom_c[i]        = w_v[5:4];
            p_pop_cnt_c[i]    = w_v[7:6];
            p_push_en_c[i]    = w_v[8];
            p_macro_cont_c[i] = w_v[9];
            p_use_imm_c[i]    = w_v[10];
            p_wr_aux6_c[i]    = w_v[11];
            p_rd_aux6_c[i]    = w_v[12];
            p_is_ext_alu_c[i] = w_v[13];
            p_op_flag0_c[i]   = w_v[14];
            p_op_flag1_c[i]   = w_v[15];
            p_native_op_c[i]  = w_v[21:16];
            p_aux_ctrl_c[i]   = w_v[24:22];
            p_ztso_force_c[i] = w_v[25];
            p_is_mmio_c[i]    = w_v[26];
            p_is_sys_c[i]     = w_v[27];
            p_aux_ext_c[i]    = w_v[30:28];
            p_aux_ext_en_c[i] = w_v[31];
            p_f0_lo_c[i]      = s1_f0_w[i*64 +: 6];
            p_dst_loc_c[i]    = local_reg_id(p_f0_lo_c[i][LOCAL_IDX_W-1:0]);
            p_idx31_zero_c[i] = w_v[7] && ((p_kind_c[i] == TPL_REG_DIRECT) || !stack_rat_en_i);

            p_v26_desc_c[i]   = !stack_rat_en_i && w_v[63] &&
                                !((p_kind_c[i] == TPL_ALU) && p_is_ext_alu_c[i] && (p_native_op_c[i] >= OMNI_OP_GUARD));
            p_hi_local_c[i]   = cf_table_en_i && stack_rat_en_i && (s1_f0_w[i*64 + 4 +: 4] != 4'd0);
            p_reg_global_c[i] = cf_table_en_i && stack_rat_en_i && p_use_imm_c[i] &&
                                (((p_kind_c[i] == TPL_LINMEM_LOAD)  && (p_pop_cnt_c[i] == 2'd0)) ||
                                 ((p_kind_c[i] == TPL_LINMEM_STORE) && (p_pop_cnt_c[i] == 2'd1))) &&
                                (s1_f0_w[i*64 + 2 +: 62] == 62'd0);
            p_cf_kind_c[i]    = cf_table_en_i ? s1_cf_desc0_w[i*64 +: 3] : 3'd0;

            p_is_omni_guard_c[i]= eff_omni_tpl_en_c && !cf_table_en_i && (p_kind_c[i] == TPL_ALU) && p_is_ext_alu_c[i] && p_use_imm_c[i] && (p_native_op_c[i] == OMNI_OP_GUARD) && !p_op_flag0_c[i];
            p_is_omni_csum_c[i] = eff_omni_tpl_en_c && !cf_table_en_i && (p_kind_c[i] == TPL_ALU) && p_is_ext_alu_c[i] && p_use_imm_c[i] && (p_native_op_c[i] == OMNI_OP_FOLD_CSUM);
            p_is_shape_ic_c[i]  = eff_omni_tpl_en_c && !cf_table_en_i && (p_kind_c[i] == TPL_ALU) && p_is_ext_alu_c[i] && p_use_imm_c[i] && (p_native_op_c[i] == OMNI_OP_GUARD) && p_op_flag0_c[i];
            p_is_loop_mask_c[i] = eff_omni_tpl_en_c && (p_kind_c[i] == TPL_ALU) && p_is_ext_alu_c[i] && (p_native_op_c[i] == OMNI_OP_LOOP_MASK);
            p_is_loop_tile_c[i] = eff_omni_tpl_en_c && (p_kind_c[i] == TPL_ALU) && p_is_ext_alu_c[i] && (p_native_op_c[i] == OMNI_OP_LOOP_TILE);
            p_is_it4_c[i]       = !stack_rat_en_i && (ustate_mode_i == 2'd1) &&
                                  (s1_ustate_w[i*8 +: 4] != 4'd0) &&
                                  ((p_kind_c[i] == TPL_ALU) || (p_kind_c[i] == TPL_REG_DIRECT)) &&
                                  p_push_en_c[i] && !p_is_sys_c[i] && !p_is_mmio_c[i] &&
                                  !(p_is_ext_alu_c[i] && (p_native_op_c[i] >= OMNI_OP_GUARD));

            if (cstack_auto_en_i) begin
                p_cs_push_blk_c[i]  = ((p_kind_c[i] == TPL_NOP) ||
                                       ((p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] && (p_native_op_c[i] == 6'd0))) &&
                                      (p_aux_ctrl_c[i] == 3'd1);
                p_cs_push_loop_c[i] = ((p_kind_c[i] == TPL_NOP) ||
                                       ((p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] && (p_native_op_c[i] == 6'd0))) &&
                                      (p_aux_ctrl_c[i] == 3'd2);
                p_cs_pop_end_c[i]   = ((p_kind_c[i] == TPL_NOP) ||
                                       ((p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] && (p_native_op_c[i] == 6'd0))) &&
                                      (p_aux_ctrl_c[i] == 3'd3);
                p_cs_func_ret_c[i]  = (p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] && (p_native_op_c[i] == 6'd5);
                p_cs_func_exit_c[i] = p_cs_func_ret_c[i] || (p_cs_pop_end_c[i] && cstack_auto_func_end_i);
                p_cs_branch_c[i]    = (p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] &&
                                      ((p_native_op_c[i] == 6'd2) || (p_native_op_c[i] == 6'd3));
                p_cs_unsup_cf_c[i]  = (p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] &&
                                      !p_cs_push_blk_c[i] && !p_cs_push_loop_c[i] &&
                                      !p_cs_pop_end_c[i] && !p_cs_func_ret_c[i] && !p_cs_branch_c[i];
                p_cs_any_c[i]       = p_cs_push_blk_c[i] || p_cs_push_loop_c[i] ||
                                      p_cs_pop_end_c[i] || p_cs_func_ret_c[i] ||
                                      p_cs_branch_c[i] || p_cs_unsup_cf_c[i];
            end

            vd8_v  = s1_f0_w[i*64 + 0  +: 8];
            vs18_v = s1_f0_w[i*64 + 8  +: 8];
            vs28_v = s1_f0_w[i*64 + 16 +: 8];
            if (vreg_win_en_i && !stack_rat_en_i &&
                ((p_kind_c[i] == TPL_ALU) || (p_kind_c[i] == TPL_MULDIV) || (p_kind_c[i] == TPL_REG_DIRECT)) &&
                !p_is_shape_ic_c[i] && !p_is_loop_mask_c[i] && !p_is_loop_tile_c[i] &&
                !p_is_it4_c[i] && !p_is_sys_c[i]) begin
                if (p_is_omni_guard_c[i]) begin
                    p_vreg_src_hi_c[i] = (vs18_v[7:4] != 4'd0) && !(vreg_acc_en_i && (vs18_v == 8'hFF));
                    p_vreg_dst_hi_c[i] = 1'b0;
                    p_vreg_move_c[i]   = 1'b0;
                end else if (p_is_omni_csum_c[i]) begin
                    p_vreg_src_hi_c[i] = (vs18_v[7:4] != 4'd0) && !(vreg_acc_en_i && (vs18_v == 8'hFF));
                    p_vreg_dst_hi_c[i] = p_push_en_c[i] && (vd8_v[7:4] != 4'd0) && !(vreg_acc_en_i && (vd8_v == 8'hFF));
                    p_vreg_move_c[i]   = 1'b0;
                end else if (!p_op_flag1_c[i] &&
                             !(p_is_ext_alu_c[i] && (p_native_op_c[i] >= OMNI_OP_GUARD)) &&
                             !(p_push_en_c[i] && p_rd_aux6_c[i] && p_is_ext_alu_c[i] && !p_op_flag0_c[i] &&
                               (p_kind_c[i] == TPL_ALU) && !p_is_mmio_c[i])) begin
                    p_vreg_src_hi_c[i] = ((vs18_v[7:4] != 4'd0) && !(vreg_acc_en_i && (vs18_v == 8'hFF))) ||
                                         (!p_use_imm_c[i] && (vs28_v[7:4] != 4'd0) && !(vreg_acc_en_i && (vs28_v == 8'hFF)));
                    p_vreg_dst_hi_c[i] = p_push_en_c[i] && (vd8_v[7:4] != 4'd0) && !(vreg_acc_en_i && (vd8_v == 8'hFF));
                    p_vreg_move_c[i]   = p_push_en_c[i] && !p_wr_aux6_c[i] && !p_rd_aux6_c[i] &&
                                         ((p_native_op_c[i] == mosaic_pkg::ALU_PASSB && !p_use_imm_c[i]) ||
                                          (p_native_op_c[i] == mosaic_pkg::ALU_ADD && !p_use_imm_c[i] && (vs28_v == 8'd0))) &&
                                         (p_vreg_src_hi_c[i] ^ p_vreg_dst_hi_c[i]);
                end
            end

            for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
                p_base_alias_c[i][s] = !p_hi_local_c[i] && (stack_rat_q[s*6 +: 6] == p_dst_loc_c[i]);
            end

            raw_multi_v[i] = (stack_rat_en_i &&
                              (((p_kind_c[i] == TPL_POP_LOCAL) || (p_kind_c[i] == TPL_TEE_LOCAL)) && (|p_base_alias_c[i]))) ||
                             (stack_rat_en_i && (p_kind_c[i] == TPL_PUSH_IMM) && (p_dom_c[i] == DOM_INT) && p_op_flag1_c[i]) ||
                             (stack_rat_en_i && (p_kind_c[i] == TPL_STACK_OP) && (p_native_op_c[i] == STK_SELECT)) ||
                             (!stack_rat_en_i && p_push_en_c[i] && p_is_ext_alu_c[i]) ||
                             p_is_shape_ic_c[i] || p_is_loop_mask_c[i] || p_is_loop_tile_c[i] || p_is_it4_c[i] ||
                             p_cs_any_c[i] || (p_cf_kind_c[i] != 3'd0) ||
                             (!p_vreg_move_c[i] && (p_vreg_src_hi_c[i] || p_vreg_dst_hi_c[i]));
        end

        if (EMIT_W == 2) begin
            lane1_defer_c = s1_active_c && s1_valid_q[0] && s1_valid_q[1] &&
                            s1_tpl_ok_q[0] && s1_tpl_ok_q[1] &&
                            (raw_multi_v[0] || raw_multi_v[1] ||
                             (stack_rat_en_i && (p_kind_c[0] == TPL_BRANCH)));
        end

        // 1b. Per-lane SP delta & RAT action decode with COLD_EMIT_W=2 lane-1 defer gating
        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            p_lane_en_c[i]    = s1_active_c && s1_valid_q[i] && s1_tpl_ok_q[i] &&
                                !((i == 1) && lane1_defer_c);

            p_uses_stack_c[i] = stack_rat_en_i &&
                                !p_cs_push_blk_c[i] && !p_cs_push_loop_c[i] &&
                                !p_cs_pop_end_c[i] && !p_cs_func_exit_c[i] && !p_cs_unsup_cf_c[i] &&
                                !(cf_table_en_i &&
                                  ((p_cf_kind_c[i] == 3'd1) || (p_cf_kind_c[i] >= 3'd4) ||
                                   ((p_cf_kind_c[i] == 3'd0) && (p_kind_c[i] == TPL_BRANCH) &&
                                    !p_op_flag0_c[i] && (p_native_op_c[i] == 6'd0)))) &&
                                (p_kind_c[i] != TPL_NOP) &&
                                (p_kind_c[i] != TPL_REG_DIRECT) &&
                                (p_kind_c[i] != TPL_TRAP);

            p_pops_c[i]   = '0;
            p_pushes_c[i] = '0;
            d_raw_v       = '0;
            if (p_uses_stack_c[i]) begin
                if (cf_table_en_i && ((p_cf_kind_c[i] == 3'd2) || (p_cf_kind_c[i] == 3'd3))) begin
                    p_pops_c[i]   = SP_W'(1);
                    p_pushes_c[i] = SP_W'(0);
                    d_raw_v       = SP_W'(0) - SP_W'(1);
                end else case (p_kind_c[i])
                    TPL_PUSH_LOCAL, TPL_PUSH_IMM: begin p_pops_c[i] = SP_W'(0); p_pushes_c[i] = SP_W'(1); d_raw_v = SP_W'(1); end
                    TPL_POP_LOCAL:                begin p_pops_c[i] = SP_W'(1); p_pushes_c[i] = SP_W'(0); d_raw_v = SP_W'(0) - SP_W'(1); end
                    TPL_TEE_LOCAL:                begin p_pops_c[i] = SP_W'(1); p_pushes_c[i] = SP_W'(1); d_raw_v = SP_W'(0); end
                    TPL_STACK_OP: begin
                        case (p_native_op_c[i])
                            STK_DROP:   begin p_pops_c[i] = SP_W'(1); p_pushes_c[i] = SP_W'(0); d_raw_v = SP_W'(0) - SP_W'(1); end
                            STK_DUP:    begin p_pops_c[i] = SP_W'(1); p_pushes_c[i] = SP_W'(2); d_raw_v = SP_W'(1); end
                            STK_SWAP:   begin p_pops_c[i] = SP_W'(2); p_pushes_c[i] = SP_W'(2); d_raw_v = SP_W'(0); end
                            STK_SELECT: begin p_pops_c[i] = SP_W'(3); p_pushes_c[i] = SP_W'(1); d_raw_v = SP_W'(0) - SP_W'(2); end
                            default:    begin p_pops_c[i] = SP_W'(0); p_pushes_c[i] = SP_W'(0); d_raw_v = SP_W'(0); end
                        endcase
                    end
                    default: begin
                        p_pops_c[i]   = {{(SP_W-2){1'b0}}, p_pop_cnt_c[i]};
                        p_pushes_c[i] = {{(SP_W-1){1'b0}}, p_push_en_c[i]};
                        case ({p_push_en_c[i], p_pop_cnt_c[i]})
                            3'b0_00: d_raw_v = SP_W'(0);
                            3'b0_01: d_raw_v = SP_W'(0) - SP_W'(1);
                            3'b0_10: d_raw_v = SP_W'(0) - SP_W'(2);
                            3'b0_11: d_raw_v = SP_W'(0) - SP_W'(3);
                            3'b1_00: d_raw_v = SP_W'(1);
                            3'b1_01: d_raw_v = SP_W'(0);
                            3'b1_10: d_raw_v = SP_W'(0) - SP_W'(1);
                            default: d_raw_v = SP_W'(0) - SP_W'(2);
                        endcase
                    end
                endcase
            end

            p_delta_sp_c[i] = p_lane_en_c[i] ? d_raw_v : '0;

            p_open_in_c[i] = open_v;
            upd_open_v = (p_kind_c[i] == TPL_PUSH_IMM) ||
                         ((p_kind_c[i] >= TPL_ALU) && (p_kind_c[i] <= TPL_REG_DIRECT)) ||
                         (stack_rat_en_i &&
                          ((p_kind_c[i] == TPL_POP_LOCAL) || (p_kind_c[i] == TPL_TEE_LOCAL) ||
                           ((p_kind_c[i] == TPL_STACK_OP) && (p_native_op_c[i] == STK_SELECT))));
            if (p_lane_en_c[i] && upd_open_v) begin
                open_v = p_macro_cont_c[i];
            end

            if (p_lane_en_c[i] && stack_rat_en_i && !(cf_table_en_i && (p_cf_kind_c[i] != 3'd0))) begin
                act_is_tee_c[i]  = (p_kind_c[i] == TPL_TEE_LOCAL);
                act_is_dup_c[i]  = (p_kind_c[i] == TPL_STACK_OP) && (p_native_op_c[i] == STK_DUP);
                act_swap_en_c[i] = (p_kind_c[i] == TPL_STACK_OP) && (p_native_op_c[i] == STK_SWAP);
                act_wr_en_c[i]   = (p_kind_c[i] == TPL_PUSH_LOCAL) ||
                                   (p_kind_c[i] == TPL_TEE_LOCAL) ||
                                   (p_kind_c[i] == TPL_PUSH_IMM) ||
                                   ((p_kind_c[i] == TPL_STACK_OP) &&
                                    ((p_native_op_c[i] == STK_DUP) || (p_native_op_c[i] == STK_SELECT))) ||
                                   ((p_kind_c[i] >= TPL_ALU) && (p_kind_c[i] <= TPL_BRANCH) && p_push_en_c[i]);
            end
        end
        p_final_open_c = open_v;

        // 2. Balanced 2-level prefix sum of lane SP deltas (off sp_depth_q critical path!)
        p_pref_d_c[0] = '0;
        /* verilator lint_off SELRANGE */
        if (EMIT_W == 4) begin
            d01_v         = p_delta_sp_c[0] + p_delta_sp_c[1];
            d23_v         = p_delta_sp_c[2] + p_delta_sp_c[3];
            p_pref_d_c[1] = p_delta_sp_c[0];
            p_pref_d_c[2] = d01_v;
            p_pref_d_c[3] = d01_v + p_delta_sp_c[2];
            p_pref_d_c[4] = d01_v + d23_v;
        end else begin
            for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                p_pref_d_c[i + 1] = p_pref_d_c[i] + p_delta_sp_c[i];
            end
        end
        /* verilator lint_on SELRANGE */
        p_final_sp_c = sp_depth_q + p_pref_d_c[EMIT_W];

        // 3. Low-fanout SP/idx calculation + parallel 12x balanced RAT reads + static traps
        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            sp_v             = sp_depth_q + p_pref_d_c[i];
            apop_v           = sp_v - p_pops_c[i];
            apush_v          = {1'b0, apop_v} + {1'b0, p_pushes_c[i]};
            p_sp_in_c[i]     = sp_v;
            p_after_pop_c[i] = apop_v;

            p_idx0_c[i] = sp_v[STACK_IDX_W-1:0] - STACK_IDX_W'(1);
            p_idx1_c[i] = sp_v[STACK_IDX_W-1:0] - STACK_IDX_W'(2);
            p_idx2_c[i] = sp_v[STACK_IDX_W-1:0] - STACK_IDX_W'(3);

            act_widx_c[i] = ((p_kind_c[i] == TPL_PUSH_LOCAL) || (p_kind_c[i] == TPL_PUSH_IMM) ||
                             act_is_dup_c[i])
                            ? sp_v[STACK_IDX_W-1:0]
                            : (act_is_tee_c[i] ? p_idx0_c[i] : apop_v[STACK_IDX_W-1:0]);

            p_base_r0_c[i] = rat_get(stack_rat_q, p_idx0_c[i]);
            p_base_r1_c[i] = rat_get(stack_rat_q, p_idx1_c[i]);
            p_base_r2_c[i] = rat_get(stack_rat_q, p_idx2_c[i]);
            p_base_d0_c[i] = dom_get(stack_dom_q, p_idx0_c[i]);
            p_base_d1_c[i] = dom_get(stack_dom_q, p_idx1_c[i]);

            p_pre_trap_c[i]      = 1'b0;
            p_pre_trap_oob_c[i]  = 1'b0;
            p_pre_trap_code_c[i] = FAULT_NONE;
            p_pre_trap_tval_c[i] = 64'd0;
            if (s1_active_c && s1_valid_q[i] && !((i == 1) && lane1_defer_c)) begin
                if (!s1_tpl_ok_q[i]) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_EMIT_UNDEF_TPL;
                    p_pre_trap_tval_c[i] = {{(64-TPL_IDX_W){1'b0}}, s1_tpl_id_w[i*TPL_IDX_W +: TPL_IDX_W]};
                end else if (p_kind_c[i] == TPL_TRAP) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = (p_native_op_c[i] == 6'd0) ? FAULT_GUEST_TRAP : {2'b00, p_native_op_c[i]};
                    p_pre_trap_tval_c[i] = s1_f0_w[i*64 +: 64];
                end else if (p_oob_w[i]) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_oob_c[i]  = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_LINMEM_OOB;
                    p_pre_trap_tval_c[i] = p_off_sum_w[i*64 +: 64];
                end else if ((p_side_eff_w[i] && p_macro_cont_c[i]) ||
                             (p_is_loop_mask_c[i] && p_op_flag1_c[i] && (p_macro_cont_c[i] || p_open_in_c[i])) ||
                             ((p_vreg_dst_hi_c[i] && !p_vreg_src_hi_c[i]) && p_macro_cont_c[i])) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_ATOMIC_MACRO_VIOL;
                    p_pre_trap_tval_c[i] = s1_f0_w[i*64 +: 64];
                end else if (p_cs_unsup_cf_c[i]) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_GUEST_TRAP;
                    p_pre_trap_tval_c[i] = s1_f0_w[i*64 +: 64];
                end else if (cf_table_en_i && (p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] &&
                             (p_native_op_c[i] != 6'd0) && (p_cf_kind_c[i] == 3'd0)) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_CF_CACHE_MISS;
                    p_pre_trap_tval_c[i] = s1_pc_w[i*64 +: 64];
                end else if (cf_table_en_i && ((p_cf_kind_c[i] == 3'd6) || (p_cf_kind_c[i] == 3'd7)) &&
                             (wcall_sp_q >= 6'd32)) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_WCALL_OVERFLOW;
                    p_pre_trap_tval_c[i] = {58'd0, wcall_sp_q};
                end else if (p_uses_stack_c[i] && (sp_v < p_pops_c[i])) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_STACK_UNDERFLOW;
                    p_pre_trap_tval_c[i] = {{(64-SP_W){1'b0}}, sp_v};
                end else if (p_uses_stack_c[i] && (apush_v > (SP_W+1)'(STACK_DEPTH))) begin
                    p_pre_trap_c[i]      = 1'b1;
                    p_pre_trap_code_c[i] = FAULT_STACK_OVERFLOW;
                    p_pre_trap_tval_c[i] = {{(64-SP_W){1'b0}}, sp_v};
                end
            end
        end
    end

    // Stage 1A-1 scratch vectors (module-scope for Yosys read_verilog -sv formal compatibility)
    logic [EMIT_W-1:0][1:0]      p_uop_delta_c;
    logic [EMIT_W-1:0][1:0]      p_temp_delta_c;
    logic [EMIT_W:0][3:0]        p_out_pos_c;
    logic [EMIT_W:0][3:0]        p_temp_pref_c;

    // Stage 1A-1: Decoupled 1-Bit Alias Hazard + Parallel Fold / Slot / Temp / Trap Planner
    always_comb begin : comb_alias_and_plan
        logic [STACK_DEPTH-1:0]      a_vec_v;
        logic                        t0_v;
        logic                        t1_v;
        logic                        lp_v;
        logic [SLOT_IDX_W-1:0]       lp_lane_v;
        logic                        lp_imm_ok_v;
        logic [EMIT_W-1:0]           lane_trap_v;
        logic [2:0]                  gops_v;
        logic [3:0]                  flds_v;
        logic [1:0]                  em_v;
        logic [15:0]                 raw_lmask_v;
        logic [5:0]                  raw_lit6_v;
        logic                        any_it4_beat1_v;
        logic [3:0]                  cow_slot_v;
        logic [SP_W-1:0]             canon_lim_v;
        logic                        canon_cf_nop_v;
        logic                        canon_found_v;
        logic                        canon_more_v;
        logic [3:0]                  alias_cnt_v;
        logic [3:0]                  surv_alias_cnt_v;
        logic [3:0]                  inc_uops_v;

        p_alias_haz_c     = '0;
        p_alias_vec_c     = '0;
        p_push_loc_fold_c = '0;
        canon_flush_req_c   = 1'b0;
        canon_slot_c        = 4'd0;
        canon_src_reg_c     = 6'd0;
        canon_more_c        = 1'b0;
        canon_close_macro_c = 1'b0;
        cow_slot_v          = 4'd0;
        canon_lim_v         = '0;
        canon_cf_nop_v      = 1'b0;
        canon_found_v       = 1'b0;
        canon_more_v        = 1'b0;
        alias_cnt_v         = 4'd0;
        surv_alias_cnt_v    = 4'd0;
        inc_uops_v          = 4'd0;
        p_lp_lane_c       = '0;
        p_imm_fold_c      = '0;
        p_cmp_br_fuse_c   = '0;
        p_addr_mem_fuse_c = '0;
        p_addr_mem_scale_c = '0;
        p_stk_fold_c      = '0;
        p_lane_slot_pos_c = '0;
        p_temp_base_c     = '0;
        l_slot_ovf_c      = '0;
        l_emode_c         = '0;

        p_uop_delta_c  = '0;
        p_temp_delta_c = '0;
        p_out_pos_c    = '0;
        p_temp_pref_c  = '0;
        a_vec_v        = '0;
        t0_v           = 1'b0;
        t1_v           = 1'b0;
        lp_v           = 1'b0;
        lp_lane_v      = '0;
        lp_imm_ok_v    = 1'b0;
        gops_v         = 3'd0;
        flds_v         = 4'd0;
        em_v           = LEMIT_NONE;

        // 1. Compact per-lane 1-bit local-alias tracker (ZERO 6-bit reg / temp / out_cnt dep!)
        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            a_vec_v = p_base_alias_c[i];
            for (int unsigned p = 0; p < EMIT_W; p = p + 1) begin
                if ((p < i) && p_lane_en_c[p] && stack_rat_en_i) begin
                    case (p_kind_c[p])
                        TPL_PUSH_LOCAL: begin
                            a_vec_v[p_sp_in_c[p][STACK_IDX_W-1:0]] = (p_dst_loc_c[p] == p_dst_loc_c[i]);
                        end
                        TPL_POP_LOCAL: begin
                            if (p_dst_loc_c[p] == p_dst_loc_c[i]) begin
                                a_vec_v = a_vec_v & ~sp_lt_mask(p_after_pop_c[p]);
                            end
                        end
                        TPL_TEE_LOCAL: begin
                            if (p_dst_loc_c[p] == p_dst_loc_c[i]) begin
                                a_vec_v = a_vec_v & ~sp_lt_mask(p_after_pop_c[p]);
                            end
                            a_vec_v[p_idx0_c[p]] = (p_dst_loc_c[p] == p_dst_loc_c[i]);
                        end
                        TPL_PUSH_IMM: begin
                            a_vec_v[p_sp_in_c[p][STACK_IDX_W-1:0]] = 1'b0;
                        end
                        TPL_STACK_OP: begin
                            case (p_native_op_c[p])
                                STK_DUP: begin
                                    a_vec_v[p_sp_in_c[p][STACK_IDX_W-1:0]] = bit16_get(a_vec_v, p_idx0_c[p]);
                                end
                                STK_SWAP: begin
                                    t0_v = bit16_get(a_vec_v, p_idx0_c[p]);
                                    t1_v = bit16_get(a_vec_v, p_idx1_c[p]);
                                    a_vec_v[p_idx0_c[p]] = t1_v;
                                    a_vec_v[p_idx1_c[p]] = t0_v;
                                end
                                STK_SELECT: begin
                                    a_vec_v[p_after_pop_c[p][STACK_IDX_W-1:0]] = 1'b0;
                                end
                                default: ;
                            endcase
                        end
                        TPL_ALU, TPL_MULDIV, TPL_FP, TPL_VEC,
                        TPL_LINMEM_LOAD, TPL_LINMEM_STORE, TPL_LINMEM_AMO, TPL_BRANCH: begin
                            if (p_push_en_c[p]) begin
                                a_vec_v[p_after_pop_c[p][STACK_IDX_W-1:0]] = 1'b0;
                            end
                        end
                        default: ;
                    endcase
                end
            end
            p_alias_vec_c[i] = a_vec_v & sp_lt_mask(p_after_pop_c[i]);
            p_alias_haz_c[i] = |p_alias_vec_c[i];
        end

        // 2. Last-producer chain (tiny 1-bit flags) + fold decisions + per-lane uop/temp/fold deltas
        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            p_lp_lane_c[i]   = lp_lane_v;

            // Chimera v2.5: allow imm-fold on extended ALU ops too (all i32/i64 compares & bitmanip!)
            p_imm_fold_c[i] = p_lane_en_c[i] && (i > 0) &&
                              (p_kind_c[i] == TPL_ALU) && stack_rat_en_i &&
                              (p_pop_cnt_c[i] == 2'd2) && !p_use_imm_c[i] &&
                              !p_is_mmio_c[i] && !p_is_sys_c[i] &&
                              !(!cf_table_en_i && p_is_ext_alu_c[i] && (p_native_op_c[i] >= OMNI_OP_GUARD)) &&
                              lp_v && lp_imm_ok_v &&
                              (lp_lane_v == SLOT_IDX_W'((i > 0) ? (i - 1) : 0)) &&
                              !p_open_in_c[i];

            // Chimera v2.5: R01 Pack-Driven Compare+Branch Macro-Op Fusion (0 hardcoded opcodes!)
            // Fuses adjacent reg-reg [Compare/Flag-Producer (wr_aux6=1)] + [Cond Branch (rd_aux6=1)]
            // into 1 single native RVA23 conditional branch uop while strictly preserving branch target
            // immediates and AtomicMacro (I04-I06) framing in BOTH Stack-RAT and Register-Direct modes.
            p_cmp_br_fuse_c[i] = !cf_table_en_i && p_lane_en_c[i] && (i > 0) &&
                                 (p_kind_c[i] == TPL_BRANCH) && p_rd_aux6_c[i] &&
                                 !p_push_en_c[i] &&
                                 !p_macro_cont_c[i] && !p_open_in_c[i] &&
                                 p_lane_en_c[(i > 0) ? (i - 1) : 0] &&
                                 p_wr_aux6_c[(i > 0) ? (i - 1) : 0] &&
                                 (!p_use_imm_c[(i > 0) ? (i - 1) : 0] ||
                                  p_zero_imm_w[(i > 0) ? (i - 1) : 0]) &&
                                 !p_open_in_c[(i > 0) ? (i - 1) : 0] &&
                                 !p_is_mmio_c[(i > 0) ? (i - 1) : 0] &&
                                 !p_is_sys_c[(i > 0) ? (i - 1) : 0] &&
                                 (p_dom_c[(i > 0) ? (i - 1) : 0] == DOM_INT) &&
                                 !p_imm_fold_c[(i > 0) ? (i - 1) : 0] &&
                                 !p_macro_cont_c[(i > 0) ? (i - 1) : 0] &&
                                 !p_is_it4_c[(i > 0) ? (i - 1) : 0] &&
                                 !p_vreg_src_hi_c[(i > 0) ? (i - 1) : 0] &&
                                 !p_vreg_dst_hi_c[(i > 0) ? (i - 1) : 0] &&
                                 !(p_is_ext_alu_c[(i > 0) ? (i - 1) : 0] &&
                                   (p_native_op_c[(i > 0) ? (i - 1) : 0] >= OMNI_OP_GUARD)) &&
                                 (stack_rat_en_i
                                   ? ((p_kind_c[(i > 0) ? (i - 1) : 0] == TPL_ALU) &&
                                      p_push_en_c[(i > 0) ? (i - 1) : 0] &&
                                      (p_pop_cnt_c[i] == 2'd1))
                                   : (((p_kind_c[(i > 0) ? (i - 1) : 0] == TPL_ALU) ||
                                       (p_kind_c[(i > 0) ? (i - 1) : 0] == TPL_REG_DIRECT)) &&
                                      !p_push_en_c[(i > 0) ? (i - 1) : 0]));

            // Wave 18B O3b: R01 Pack-Driven Zba Scaled-Index Address + Load/Store Fusion
            // Fuses adjacent reg-direct [ADD/SH{1,2,3}ADD/ADD.UW rd_tmp, base, idx] +
            // [LOAD/STORE rd_tmp+0] into 1 single native Load/Store uop carrying scale in aux_ctrl[2:0]
            // (and store data in rs3[5:0]), saving 1 full AGU uop with 0 hardcoded guest opcodes!
            if (addr_mem_fuse_en_i && !vreg_win_en_i && p_lane_en_c[i] && (i > 0) && !stack_rat_en_i &&
                !p_v26_desc_c[i] && !p_v26_desc_c[(i > 0) ? (i - 1) : 0] &&
                ((p_kind_c[i] == TPL_LINMEM_LOAD) || (p_kind_c[i] == TPL_LINMEM_STORE)) &&
                !p_macro_cont_c[i] && !p_open_in_c[i] && p_zero_imm_w[i] &&
                !p_is_mmio_c[i] && !p_is_sys_c[i] &&
                p_lane_en_c[(i > 0) ? (i - 1) : 0] &&
                !p_is_it4_c[(i > 0) ? (i - 1) : 0] &&
                ((p_kind_c[(i > 0) ? (i - 1) : 0] == TPL_ALU) ||
                 (p_kind_c[(i > 0) ? (i - 1) : 0] == TPL_REG_DIRECT)) &&
                (p_dom_c[(i > 0) ? (i - 1) : 0] == DOM_INT) &&
                p_push_en_c[(i > 0) ? (i - 1) : 0] &&
                !p_use_imm_c[(i > 0) ? (i - 1) : 0] &&
                !p_wr_aux6_c[(i > 0) ? (i - 1) : 0] &&
                !p_macro_cont_c[(i > 0) ? (i - 1) : 0] &&
                !p_open_in_c[(i > 0) ? (i - 1) : 0] &&
                !p_is_mmio_c[(i > 0) ? (i - 1) : 0] &&
                !p_is_sys_c[(i > 0) ? (i - 1) : 0] &&
                !p_cmp_br_fuse_c[(i > 0) ? (i - 1) : 0] &&
                (p_f0_lo_c[(i > 0) ? (i - 1) : 0] != 6'd0) &&
                (s1_f0_w[i*64 + 8 +: 6] == p_f0_lo_c[(i > 0) ? (i - 1) : 0])) begin
                case (p_native_op_c[(i > 0) ? (i - 1) : 0])
                    mosaic_pkg::ALU_SH1ADD: begin p_addr_mem_fuse_c[i] = 1'b1; p_addr_mem_scale_c[i] = 3'd1; end
                    mosaic_pkg::ALU_SH2ADD: begin p_addr_mem_fuse_c[i] = 1'b1; p_addr_mem_scale_c[i] = 3'd2; end
                    mosaic_pkg::ALU_SH3ADD: begin p_addr_mem_fuse_c[i] = 1'b1; p_addr_mem_scale_c[i] = 3'd3; end
                    mosaic_pkg::ALU_ADD:    begin p_addr_mem_fuse_c[i] = 1'b1; p_addr_mem_scale_c[i] = 3'd4; end
                    mosaic_pkg::ALU_ADD_UW: begin p_addr_mem_fuse_c[i] = 1'b1; p_addr_mem_scale_c[i] = 3'd5; end
                    default: ;
                endcase
            end

            p_stk_fold_c[i] = p_lane_en_c[i] && stack_rat_en_i &&
                              !p_hi_local_c[i] &&
                              !(!cf_table_en_i && p_is_ext_alu_c[p_lp_lane_c[i]] && (p_native_op_c[p_lp_lane_c[i]] == 6'd60)) &&
                              ((p_kind_c[i] == TPL_POP_LOCAL) || (p_kind_c[i] == TPL_TEE_LOCAL)) &&
                              lp_v && !p_alias_haz_c[i] && !p_macro_cont_c[i];
            p_push_loc_fold_c[i] = stack_rat_en_i &&
                                   (!cf_table_en_i ||
                                    (!p_hi_local_c[i] && (p_sp_in_c[i] < SP_W'(8)) && (p_dom_c[i] == DOM_INT)));

            if (p_lane_en_c[i]) begin
                gops_v = gops_v + 3'd1;
                if (cf_table_en_i && (p_cf_kind_c[i] >= 3'd4)) begin
                    p_uop_delta_c[i]  = 2'd0;
                    p_temp_delta_c[i] = 2'd0;
                    lp_v              = 1'b0;
                    lp_imm_ok_v       = 1'b0;
                end else if (cf_table_en_i && ((p_cf_kind_c[i] >= 3'd1) && (p_cf_kind_c[i] <= 3'd3))) begin
                    p_uop_delta_c[i]  = 2'd1;
                    p_temp_delta_c[i] = 2'd0;
                    lp_v              = 1'b0;
                    lp_imm_ok_v       = 1'b0;
                end else if (cf_table_en_i && (p_cf_kind_c[i] == 3'd0) &&
                             (p_kind_c[i] == TPL_BRANCH) && !p_op_flag0_c[i] && (p_native_op_c[i] == 6'd0)) begin
                    p_uop_delta_c[i]  = 2'd0;
                    p_temp_delta_c[i] = 2'd0;
                    lp_v              = 1'b0;
                    lp_imm_ok_v       = 1'b0;
                end else if (p_cs_func_exit_c[i]) begin
                    p_uop_delta_c[i]  = (stack_rat_en_i && (p_sp_in_c[i] != '0) && (EMIT_W >= 2)) ? 2'd2 : 2'd1;
                    p_temp_delta_c[i] = 2'd0;
                    lp_v              = 1'b0;
                    lp_imm_ok_v       = 1'b0;
                end else if (p_cs_push_blk_c[i] || p_cs_push_loop_c[i] ||
                             (p_cs_pop_end_c[i] && !p_cs_func_exit_c[i])) begin
                    p_uop_delta_c[i]  = 2'd0;
                    p_temp_delta_c[i] = 2'd0;
                    lp_v              = 1'b0;
                    lp_imm_ok_v       = 1'b0;
                end else case (p_kind_c[i])
                    TPL_NOP: begin
                        lp_v        = 1'b0;
                        lp_imm_ok_v = 1'b0;
                    end
                    TPL_PUSH_LOCAL: begin
                        if (cf_table_en_i && stack_rat_en_i && !p_push_loc_fold_c[i]) begin
                            p_uop_delta_c[i]  = 2'd1;
                            p_temp_delta_c[i] = 2'd1;
                            lp_v              = !p_macro_cont_c[i] && !p_open_in_c[i];
                            lp_lane_v         = SLOT_IDX_W'(i);
                            lp_imm_ok_v       = 1'b0;
                        end else begin
                            if (stack_rat_en_i) flds_v = flds_v + 4'd1;
                            lp_v        = 1'b0;
                            lp_imm_ok_v = 1'b0;
                        end
                    end
                    TPL_POP_LOCAL,
                    TPL_TEE_LOCAL: begin
                        if (stack_rat_en_i) begin
                            if (p_stk_fold_c[i]) begin
                                p_uop_delta_c[i]  = 2'd0;
                                p_temp_delta_c[i] = 2'd0;
                                flds_v            = flds_v + 4'd1;
                            end else if (!p_alias_haz_c[i]) begin
                                p_uop_delta_c[i]  = 2'd1;
                                p_temp_delta_c[i] = 2'd0;
                            end else begin
                                p_uop_delta_c[i]  = 2'd2;
                                p_temp_delta_c[i] = 2'd1;
                            end
                            lp_v        = 1'b0;
                            lp_imm_ok_v = 1'b0;
                        end
                    end
                    TPL_PUSH_IMM: begin
                        if (stack_rat_en_i && (p_dom_c[i] == DOM_INT) && p_op_flag1_c[i]) begin
                            // Generic 2-uop 128b pair constant push (field0 -> rd_lo, field1 -> rd_hi)
                            p_uop_delta_c[i]  = 2'd2;
                            p_temp_delta_c[i] = 2'd1;
                            lp_v              = 1'b0;
                            lp_imm_ok_v       = 1'b0;
                        end else begin
                            p_uop_delta_c[i]  = 2'd1;
                            p_temp_delta_c[i] = 2'd1;
                            lp_v              = !p_macro_cont_c[i] && !p_open_in_c[i];
                            lp_lane_v         = SLOT_IDX_W'(i);
                            lp_imm_ok_v       = (p_dom_c[i] == DOM_INT) && !p_macro_cont_c[i] && !p_open_in_c[i];
                        end
                    end
                    TPL_STACK_OP: begin
                        if (stack_rat_en_i) begin
                            case (p_native_op_c[i])
                                STK_DROP, STK_DUP, STK_SWAP: begin
                                    flds_v      = flds_v + 4'd1;
                                    lp_v        = 1'b0;
                                    lp_imm_ok_v = 1'b0;
                                end
                                STK_SELECT: begin
                                    p_uop_delta_c[i]  = 2'd3;
                                    p_temp_delta_c[i] = 2'd3;
                                    lp_v              = !p_macro_cont_c[i];
                                    lp_lane_v         = SLOT_IDX_W'(i);
                                    lp_imm_ok_v       = 1'b0;
                                end
                                default: begin
                                    lp_v        = 1'b0;
                                    lp_imm_ok_v = 1'b0;
                                end
                            endcase
                        end
                    end
                    TPL_ALU, TPL_MULDIV, TPL_FP, TPL_VEC,
                    TPL_LINMEM_LOAD, TPL_LINMEM_STORE, TPL_LINMEM_AMO,
                    TPL_BRANCH, TPL_REG_DIRECT: begin
                        if (p_imm_fold_c[i]) begin
                            p_uop_delta_c[i]  = 2'd0;
                            p_temp_delta_c[i] = 2'd0;
                            flds_v            = flds_v + 4'd1;
                            lp_v              = p_push_en_c[i] && !p_macro_cont_c[i];
                            lp_lane_v         = SLOT_IDX_W'(i);
                            lp_imm_ok_v       = 1'b0;
                        end else if (p_cmp_br_fuse_c[i] || p_addr_mem_fuse_c[i]) begin
                            p_uop_delta_c[i]  = 2'd0;
                            p_temp_delta_c[i] = 2'd0;
                            flds_v            = flds_v + 4'd1;
                            lp_v              = 1'b0;
                            lp_imm_ok_v       = 1'b0;
                        end else begin
                            if (p_is_loop_tile_c[i]) begin
                                // Wave 25 P5 bounded Tile-L0 -> VLEN=256 MAC micro-loop (2 uops/iter)
                                p_uop_delta_c[i]  = (EMIT_W >= 2) ? 2'd2 : 2'd1;
                                p_temp_delta_c[i] = 2'd0;
                                lp_v              = 1'b0;
                                lp_imm_ok_v       = 1'b0;
                            end else if (p_is_loop_mask_c[i]) begin
                                // Wave 25 P5 bounded bitmask load/store micro-loop (1 uop/iter)
                                p_uop_delta_c[i]  = 2'd1;
                                p_temp_delta_c[i] = 2'd0;
                                lp_v              = 1'b0;
                                lp_imm_ok_v       = 1'b0;
                            end else if (p_is_shape_ic_c[i] ||
                                         (!p_vreg_move_c[i] && (p_vreg_src_hi_c[i] || p_vreg_dst_hi_c[i]))) begin
                                // Wave 25 P4 shape_ic_guard (2-uop Load + Guard) or P3 VReg spill/fill
                                p_uop_delta_c[i]  = 2'd2;
                                p_temp_delta_c[i] = 2'd0;
                                lp_v              = 1'b0;
                                lp_imm_ok_v       = 1'b0;
                            end else if (p_is_it4_c[i]) begin
                                // Wave 25 P3 IT-block predicated ALU via native Zicond (4 uops)
                                p_uop_delta_c[i]  = 2'd3; // flagged via p_is_it4_c (4 slots on W=4, 2+2 beats on W=2)
                                p_temp_delta_c[i] = 2'd0;
                                lp_v              = 1'b0;
                                lp_imm_ok_v       = 1'b0;
                            end else if (!stack_rat_en_i && p_push_en_c[i] && p_is_ext_alu_c[i] && p_op_flag0_c[i] &&
                                 !(p_is_ext_alu_c[i] && (p_native_op_c[i] >= OMNI_OP_GUARD)) &&
                                 ((p_kind_c[i] == TPL_ALU) || (p_kind_c[i] == TPL_MULDIV) || (p_kind_c[i] == TPL_REG_DIRECT)) &&
                                 !p_is_sys_c[i] && !p_is_mmio_c[i]) begin
                                // Generic 2-uop 32b zero-extension / MSB-index post-op in reg-direct mode
                                p_uop_delta_c[i]  = 2'd2;
                                p_temp_delta_c[i] = 2'd0;
                                lp_v              = 1'b0;
                                lp_imm_ok_v       = 1'b0;
                            end else if (!stack_rat_en_i && p_push_en_c[i] && p_rd_aux6_c[i] && p_is_ext_alu_c[i] && !p_op_flag0_c[i] &&
                                         !(p_is_ext_alu_c[i] && (p_native_op_c[i] >= OMNI_OP_GUARD)) &&
                                         (p_kind_c[i] == TPL_ALU) && !p_is_sys_c[i] && !p_is_mmio_c[i]) begin
                                // Generic 3-uop 2-source conditional select via aux6 in reg-direct mode
                                p_uop_delta_c[i]  = 2'd3;
                                p_temp_delta_c[i] = 2'd0;
                                lp_v              = 1'b0;
                                lp_imm_ok_v       = 1'b0;
                            end else begin
                                p_uop_delta_c[i]  = 2'd1;
                                p_temp_delta_c[i] = (p_uses_stack_c[i] && p_push_en_c[i]) ? 2'd1 : 2'd0;
                                lp_v              = p_uses_stack_c[i] && p_push_en_c[i] && !p_macro_cont_c[i] &&
                                                    !p_is_omni_guard_c[i] &&
                                                    (p_kind_c[i] != TPL_LINMEM_STORE) &&
                                                    (p_kind_c[i] != TPL_BRANCH) &&
                                                    !(stack_rat_en_i && (p_kind_c[i] == TPL_ALU) && p_op_flag1_c[i]);
                                lp_lane_v         = SLOT_IDX_W'(i);
                                lp_imm_ok_v       = 1'b0;
                            end
                        end
                    end
                    default: ;
                endcase
            end
        end

        guest_ops_c = gops_v;
        folds_c     = flds_v;

        // 3. Balanced 2-level prefix sums for output slot index & TempSSA allocation
        p_out_pos_c[0]   = 4'd0;
        p_temp_pref_c[0] = 4'd0;
        /* verilator lint_off SELRANGE */
        if (EMIT_W == 4) begin
            p_out_pos_c[1]   = {2'b00, p_uop_delta_c[0]};
            p_out_pos_c[2]   = {2'b00, p_uop_delta_c[0]} + {2'b00, p_uop_delta_c[1]};
            p_out_pos_c[3]   = p_out_pos_c[2] + {2'b00, p_uop_delta_c[2]};
            p_out_pos_c[4]   = p_out_pos_c[2] + ({2'b00, p_uop_delta_c[2]} + {2'b00, p_uop_delta_c[3]});

            p_temp_pref_c[1] = {2'b00, p_temp_delta_c[0]};
            p_temp_pref_c[2] = {2'b00, p_temp_delta_c[0]} + {2'b00, p_temp_delta_c[1]};
            p_temp_pref_c[3] = p_temp_pref_c[2] + {2'b00, p_temp_delta_c[2]};
            p_temp_pref_c[4] = p_temp_pref_c[2] + ({2'b00, p_temp_delta_c[2]} + {2'b00, p_temp_delta_c[3]});
        end else begin
            for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                p_out_pos_c[i + 1]   = p_out_pos_c[i] + {2'b00, p_uop_delta_c[i]};
                p_temp_pref_c[i + 1] = p_temp_pref_c[i] + {2'b00, p_temp_delta_c[i]};
            end
        end
        /* verilator lint_on SELRANGE */
        wcf_start_c             = 1'b0;
        zic3_split_req_c        = 1'b0;
        loop_start_c            = 1'b0;
        loop_more_after_start_c = 1'b0;
        loop_start_lane_c       = '0;
        loop_start_is_tile_c    = 1'b0;
        loop_start_is_store_c   = 1'b0;
        loop_start_v26_c        = 1'b0;
        loop_start_wb_en_c      = 1'b0;
        loop_start_ret_en_c     = 1'b0;
        loop_start_zext_ld_c    = 1'b0;
        loop_start_base_off_c   = 8'sd0;
        loop_start_wb_delta_c   = 8'sd0;
        loop_iter0_off_c        = 8'sd0;
        loop_start_mask_c       = 16'h0001;
        loop_start_next_mask_c  = 16'd0;
        loop_start_iters_c      = 6'd1;
        loop_start_base_reg_c   = 6'd10;
        loop_start_vd_reg_c     = 6'd8;
        loop_start_msz_c        = MSZ_4B;
        raw_lmask_v             = 16'h0001;
        raw_lit6_v              = 6'd1;
        any_it4_beat1_v         = 1'b0;

        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            p_temp_base_c[i] = temp_alloc_ptr_q + p_temp_pref_c[i];
            if ((EMIT_W == 2) && p_lane_en_c[i] &&
                ((p_uop_delta_c[i] == 2'd3) || p_is_it4_c[i]) && (p_out_pos_c[i] == 4'd0)) begin
                l_slot_ovf_c[i] = 1'b0;
                if (!eff_zic3_beat1_c) zic3_split_req_c = 1'b1;
                if (eff_zic3_beat1_c && p_is_it4_c[i]) any_it4_beat1_v = 1'b1;
            end else if (p_lane_en_c[i] && p_is_it4_c[i]) begin
                l_slot_ovf_c[i] = (EMIT_W < 4) || (p_out_pos_c[i] != 4'd0) || (p_out_pos_c[EMIT_W] > 4'd3);
            end else if (p_lane_en_c[i] && (p_is_loop_mask_c[i] || p_is_loop_tile_c[i])) begin
                l_slot_ovf_c[i] = (p_out_pos_c[i] != 4'd0) ||
                                  (p_out_pos_c[EMIT_W] > {2'b00, p_uop_delta_c[i]}) ||
                                  (p_is_loop_tile_c[i] && (EMIT_W < 2));
            end else begin
                l_slot_ovf_c[i] = p_lane_en_c[i] && (p_uop_delta_c[i] != 2'd0) &&
                                  (p_out_pos_c[i + 1] > 4'(EMIT_W));
            end
            p_lane_slot_pos_c[i] = (p_imm_fold_c[i] || p_cmp_br_fuse_c[i] || p_addr_mem_fuse_c[i])
                                   ? p_out_pos_c[(i > 0) ? (i - 1) : 0] : p_out_pos_c[i];

            if (p_lane_en_c[i] && (p_is_loop_mask_c[i] || p_is_loop_tile_c[i]) && (p_out_pos_c[i] == 4'd0)) begin
                loop_start_c          = 1'b1;
                loop_start_lane_c     = SLOT_IDX_W'(i);
                loop_start_is_tile_c  = p_is_loop_tile_c[i];
                loop_start_is_store_c = p_op_flag1_c[i];
                loop_start_msz_c      = p_aux_ctrl_c[i];
                loop_start_v26_c      = p_is_loop_mask_c[i] && p_op_flag0_c[i];
                raw_lmask_v = (s1_f1_w[i*64 +: 16] != 16'd0)
                              ? s1_f1_w[i*64 +: 16]
                              : ((s1_f0_w[i*64 + 16 +: 16] != 16'd0)
                                 ? s1_f0_w[i*64 + 16 +: 16]
                                 : 16'h0001);
                if (loop_start_v26_c) begin
                    logic [4:0]  pcnt_v;
                    logic [6:0]  tbytes_v;
                    logic        pre_dec_v;
                    pcnt_v                = popcnt16_cnt(raw_lmask_v);
                    tbytes_v              = (p_aux_ctrl_c[i] == MSZ_8B) ? {pcnt_v[3:0], 3'b000} : {pcnt_v, 2'b00};
                    pre_dec_v             = p_tpl_imm32_w[i*32 + 8];
                    loop_start_wb_en_c    = p_tpl_imm32_w[i*32 + 9];
                    loop_start_ret_en_c   = p_tpl_imm32_w[i*32 + 10] && raw_lmask_v[15];
                    loop_start_zext_ld_c  = p_tpl_imm32_w[i*32 + 11];
                    loop_start_base_reg_c = p_tpl_imm32_w[i*32 + 17]
                                            ? map_direct_reg({1'b0, p_tpl_imm32_w[i*32 + 12 +: 5]}, p_idx31_zero_c[i])
                                            : map_direct_reg(s1_f0_w[i*64 + 8 +: 6], p_idx31_zero_c[i]);
                    loop_start_base_off_c = pre_dec_v ? -($signed({1'b0, tbytes_v})) : 8'sd0;
                    loop_start_wb_delta_c = pre_dec_v ? -($signed({1'b0, tbytes_v})) : $signed({1'b0, tbytes_v});
                    loop_iter0_off_c      = loop_start_base_off_c;
                    loop_start_iters_c    = {1'b0, pcnt_v};
                end else begin
                    loop_start_base_reg_c = (s1_f0_w[i*64 + 8 +: 6] != 6'd0)
                                            ? map_direct_reg(s1_f0_w[i*64 + 8 +: 6], p_idx31_zero_c[i])
                                            : 6'd10;
                    raw_lit6_v  = p_is_loop_tile_c[i]
                                  ? ((s1_f1_w[i*64 +: 6] != 6'd0) ? s1_f1_w[i*64 +: 6] : {1'b0, p_tpl_imm32_w[i*32 +: 5]})
                                  : ((s1_f1_w[i*64 + 16 +: 6] != 6'd0) ? s1_f1_w[i*64 + 16 +: 6] : {1'b0, p_tpl_imm32_w[i*32 +: 5]});
                    if (MUT_LOOP_UNBOUNDED) begin
                        loop_start_iters_c = (raw_lit6_v == 6'd0) ? 6'd16 : raw_lit6_v;
                    end else begin
                        loop_start_iters_c = ((raw_lit6_v == 6'd0) || (raw_lit6_v > 6'd16)) ? 6'd16 : raw_lit6_v;
                    end
                end
                loop_start_vd_reg_c    = (s1_f0_w[i*64 + 0 +: 6] != 6'd0)
                                         ? s1_f0_w[i*64 + 0 +: 6]
                                         : 6'd8;
                loop_start_mask_c      = raw_lmask_v;
                loop_start_next_mask_c = raw_lmask_v & (raw_lmask_v - 16'd1);
            end
        end

        loop_more_after_start_c = loop_start_c &&
                                  (((loop_start_iters_c > 6'd1) &&
                                    (loop_start_is_tile_c || (loop_start_next_mask_c != 16'd0))) ||
                                   (loop_start_v26_c && (loop_start_wb_en_c || loop_start_ret_en_c)));

        next_sp_c      = (|(p_lane_en_c & p_cs_func_exit_c)) ? '0 : p_final_sp_c;
        next_temp_c    = (|(p_lane_en_c & p_cs_func_exit_c)) ? 4'd0 : (temp_alloc_ptr_q + p_temp_pref_c[EMIT_W]);
        next_open_c    = (|(p_lane_en_c & p_cs_any_c)) ? 1'b0 : p_final_open_c;
        if (zic3_split_req_c) begin
            guest_ops_c    = 3'd0;
            folds_c        = 4'd0;
            emitted_uops_c = 3'd2;
        end else if (eff_zic3_beat1_c) begin
            emitted_uops_c = any_it4_beat1_v ? 3'd2 : 3'd1;
        end else if ((EMIT_W >= 4) && p_lane_en_c[0] && p_is_it4_c[0]) begin
            emitted_uops_c = 3'd4;
        end else begin
            emitted_uops_c = p_out_pos_c[EMIT_W][2:0];
        end

        // 4. Exact lowest-lane-first trap priority mux (completely independent of 6-bit RAT!)
        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            lane_trap_v[i] = p_pre_trap_c[i] || l_slot_ovf_c[i] ||
                             (p_lane_en_c[i] && cstack_auto_trap_i &&
                              (p_cs_push_blk_c[i] || p_cs_push_loop_c[i] ||
                               (p_cs_pop_end_c[i] && !p_cs_func_exit_c[i]) || p_cs_branch_c[i]));
        end
        trap_any_c    = s1_active_c && (|lane_trap_v);
        trap_code_c   = FAULT_NONE;
        trap_pc_c     = 64'd0;
        trap_tval_c   = 64'd0;
        trap_is_oob_c = 1'b0;
        for (int unsigned i = EMIT_W; i > 0; i = i - 1) begin
            if (lane_trap_v[i - 1]) begin
                if (p_lane_en_c[i - 1] && cstack_auto_trap_i &&
                    (p_cs_push_blk_c[i - 1] || p_cs_push_loop_c[i - 1] ||
                     (p_cs_pop_end_c[i - 1] && !p_cs_func_exit_c[i - 1]) || p_cs_branch_c[i - 1]) &&
                    !(p_pre_trap_c[i - 1] && (p_pre_trap_code_c[i - 1] != FAULT_STACK_UNDERFLOW))) begin
                    trap_code_c   = cstack_auto_trap_code_i;
                    trap_pc_c     = s1_pc_w[(i - 1)*64 +: 64];
                    trap_tval_c   = s1_f0_w[(i - 1)*64 +: 64];
                    trap_is_oob_c = 1'b0;
                end else if (p_pre_trap_c[i - 1]) begin
                    trap_code_c   = p_pre_trap_code_c[i - 1];
                    trap_pc_c     = s1_pc_w[(i - 1)*64 +: 64];
                    trap_tval_c   = p_pre_trap_tval_c[i - 1];
                    trap_is_oob_c = p_pre_trap_oob_c[i - 1];
                end else begin
                    trap_code_c   = FAULT_EMIT_SLOT_OVF;
                    trap_pc_c     = s1_pc_w[(i - 1)*64 +: 64];
                    trap_tval_c   = 64'd0;
                    trap_is_oob_c = 1'b0;
                end
            end
        end

        // 4b. Intra-BB Stack-RAT canonicalization at CF/call/block/join & 4-uop UOC boundaries under `cf_table_en_i`
        if (cf_table_en_i && stack_rat_en_i && p_lane_en_c[0] && !trap_any_c) begin
            for (int unsigned cs = 0; cs < 8; cs = cs + 1) begin
                if ((SP_W'(cs) < sp_depth_q) &&
                    ((stack_rat_q[cs*6 +: 6] != temp_reg_id(4'(cs))) ||
                     (stack_dom_q[cs*2 +: 2] != DOM_INT))) begin
                    alias_cnt_v = alias_cnt_v + 4'd1;
                    if (SP_W'(cs) < p_after_pop_c[0]) begin
                        surv_alias_cnt_v = surv_alias_cnt_v + 4'd1;
                    end
                end
            end
            if ((p_kind_c[0] == TPL_PUSH_LOCAL) && p_push_loc_fold_c[0]) begin
                surv_alias_cnt_v = surv_alias_cnt_v + 4'd1;
            end
            inc_uops_v = (p_cf_kind_c[0] == 3'd4) ? 4'd4 : {2'b00, p_uop_delta_c[0]};

            canon_cf_nop_v = (p_kind_c[0] == TPL_NOP) ||
                             ((p_cf_kind_c[0] == 3'd0) && (p_kind_c[0] == TPL_BRANCH) &&
                              !p_op_flag0_c[0] && (p_native_op_c[0] == 6'd0));
            canon_lim_v    = '0;
            if ((p_cf_kind_c[0] == 3'd1) || (p_cf_kind_c[0] == 3'd6) || canon_cf_nop_v) begin
                canon_lim_v = sp_depth_q;
            end else if ((p_cf_kind_c[0] == 3'd4) && (nc_uop_cnt_q != 2'd0)) begin
                canon_lim_v = sp_depth_q;
            end else if ((p_cf_kind_c[0] == 3'd2) || (p_cf_kind_c[0] == 3'd3) ||
                         (p_cf_kind_c[0] == 3'd4) || (p_cf_kind_c[0] == 3'd7)) begin
                canon_lim_v = (sp_depth_q != '0) ? (sp_depth_q - SP_W'(1)) : '0;
            end else if (sp_depth_q >= SP_W'(8)) begin
                canon_lim_v = SP_W'(8);
            end
            // Guarantee `nc_uop_cnt_q + alias_cnt <= 4` so every cold superblock canonicalizes inside 1 UOC line!
            if ((alias_cnt_v != 4'd0) &&
                (((surv_alias_cnt_v != 4'd0) && (({2'b00, nc_uop_cnt_q} + inc_uops_v + surv_alias_cnt_v) > 4'd4)) ||
                 (({2'b00, nc_uop_cnt_q} + inc_uops_v) > 4'd4))) begin
                canon_lim_v = sp_depth_q;
            end

            for (int unsigned cs = 0; cs < 8; cs = cs + 1) begin
                if ((SP_W'(cs) < canon_lim_v) &&
                    ((stack_rat_q[cs*6 +: 6] != temp_reg_id(4'(cs))) ||
                     (stack_dom_q[cs*2 +: 2] != DOM_INT))) begin
                    if (!canon_found_v) begin
                        canon_found_v   = 1'b1;
                        canon_slot_c    = 4'(cs);
                        canon_src_reg_c = stack_rat_q[cs*6 +: 6];
                    end else begin
                        canon_more_v = 1'b1;
                    end
                end
            end
            canon_flush_req_c   = canon_found_v;
            canon_more_c        = canon_more_v;
            canon_close_macro_c = !canon_more_v;
        end
        wcf_start_c    = cf_table_en_i && p_lane_en_c[0] && (p_cf_kind_c[0] >= 3'd4) && !canon_flush_req_c;
        s1_hold_next_c = s1_any_valid_c &&
                         (lane1_defer_c || zic3_split_req_c || loop_more_after_start_c ||
                          wcf_start_c || canon_flush_req_c);

        // 5. Static write values (zero s_top dependency!) & per-lane emit modes
        act_static_wreg_c = '0;
        act_static_wdom_c = '0;
        act_cow_c         = '0;
        act_cow_new_c     = '0;

        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            act_cow_c[i] = p_lane_en_c[i] && stack_rat_en_i &&
                           ((p_kind_c[i] == TPL_POP_LOCAL) || (p_kind_c[i] == TPL_TEE_LOCAL)) &&
                           p_alias_haz_c[i];
            cow_slot_v = 4'd0;
            for (int unsigned cs = 8; cs > 0; cs = cs - 1) begin
                if (p_alias_vec_c[i][cs - 1]) begin
                    cow_slot_v = 4'(cs - 1);
                end
            end
            act_cow_new_c[i] = cf_table_en_i ? temp_reg_id(cow_slot_v) : temp_reg_id(p_temp_base_c[i]);
            case (p_kind_c[i])
                TPL_PUSH_LOCAL: begin
                    act_static_wreg_c[i] = p_push_loc_fold_c[i]
                                           ? p_dst_loc_c[i]
                                           : temp_reg_id(4'(act_widx_c[i]));
                    act_static_wdom_c[i] = p_dom_c[i];
                end
                TPL_TEE_LOCAL: begin
                    act_static_wreg_c[i] = cf_table_en_i
                                           ? temp_reg_id(4'(act_widx_c[i]))
                                           : p_dst_loc_c[i];
                    act_static_wdom_c[i] = p_dom_c[i];
                end
                TPL_PUSH_IMM: begin
                    act_static_wreg_c[i] = canon_rat_en_i
                                           ? temp_reg_id(4'(act_widx_c[i]))
                                           : temp_reg_id(p_temp_base_c[i]);
                    act_static_wdom_c[i] = p_dom_c[i];
                end
                TPL_STACK_OP: begin
                    act_static_wreg_c[i] = canon_rat_en_i
                                           ? temp_reg_id(4'(act_widx_c[i]))
                                           : temp_reg_id(p_temp_base_c[i] + 4'd2);
                    act_static_wdom_c[i] = DOM_INT;
                end
                default: begin
                    act_static_wreg_c[i] = canon_rat_en_i
                                           ? temp_reg_id(4'(act_widx_c[i]))
                                           : (p_imm_fold_c[i]
                                              ? temp_reg_id(p_temp_base_c[(i > 0) ? (i - 1) : 0])
                                              : temp_reg_id(p_temp_base_c[i]));
                    act_static_wdom_c[i] = p_dom_c[i];
                end
            endcase
        end

        if (trap_any_c || !s1_active_c) begin
            l_emode_c = '0;
        end else begin
            for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                em_v = LEMIT_NONE;
                if ((i + 1 < EMIT_W) &&
                    (p_imm_fold_c[(i + 1 < EMIT_W) ? (i + 1) : 0] ||
                     p_cmp_br_fuse_c[(i + 1 < EMIT_W) ? (i + 1) : 0] ||
                     p_addr_mem_fuse_c[(i + 1 < EMIT_W) ? (i + 1) : 0])) begin
                    em_v = LEMIT_NONE;
                end else if (p_imm_fold_c[i] || p_cmp_br_fuse_c[i] || p_addr_mem_fuse_c[i] || (p_uop_delta_c[i] == 2'd1)) begin
                    em_v = LEMIT_ONE;
                end else if (p_uop_delta_c[i] == 2'd2) begin
                    em_v = LEMIT_COW2;
                end else if (p_uop_delta_c[i] == 2'd3) begin
                    em_v = LEMIT_ZIC3;
                end
                l_emode_c[i*2 +: 2] = em_v;
            end
        end
    end

    // Stage 1A-2A: Ultra-Slim 4-Lane Data-Only Bypass (ONLY DUP/SWAP/TEE/CoW values!)
    logic [EMIT_W-1:0][5:0] p_stop0_c;
    logic [EMIT_W-1:0][5:0] p_stop1_c;
    logic [EMIT_W-1:0][5:0] p_stop2_c;
    logic [EMIT_W-1:0][1:0] p_dtop0_c;

    always_comb begin : comb_data_bypass
        logic [5:0]             s0_v, s1_v, s2_v;
        logic [1:0]             d0_v, d1_v;
        logic [STACK_IDX_W-1:0] idx0_v, idx1_v, idx2_v;

        p_stop0_c  = '0;
        p_stop1_c  = '0;
        p_stop2_c  = '0;
        p_dtop0_c  = '0;
        act_wreg_c = act_static_wreg_c;
        act_wdom_c = act_static_wdom_c;
        act_sr0_c  = '0;
        act_sr1_c  = '0;
        act_sd0_c  = '0;
        act_sd1_c  = '0;

        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            idx0_v = p_idx0_c[i];
            idx1_v = p_idx1_c[i];
            idx2_v = p_idx2_c[i];
            s0_v   = p_base_r0_c[i];
            s1_v   = p_base_r1_c[i];
            s2_v   = p_base_r2_c[i];
            d0_v   = p_base_d0_c[i];
            d1_v   = p_base_d1_c[i];

            for (int unsigned p = 0; p < EMIT_W; p = p + 1) begin
                if (p < i) begin
                    if (act_cow_c[p]) begin
                        if (({{(SP_W-STACK_IDX_W){1'b0}}, idx0_v} < p_after_pop_c[p]) &&
                            (s0_v == p_dst_loc_c[p])) s0_v = act_cow_new_c[p];
                        if (({{(SP_W-STACK_IDX_W){1'b0}}, idx1_v} < p_after_pop_c[p]) &&
                            (s1_v == p_dst_loc_c[p])) s1_v = act_cow_new_c[p];
                        if (({{(SP_W-STACK_IDX_W){1'b0}}, idx2_v} < p_after_pop_c[p]) &&
                            (s2_v == p_dst_loc_c[p])) s2_v = act_cow_new_c[p];
                    end
                    if (act_swap_en_c[p]) begin
                        if (idx0_v == p_idx0_c[p])      begin s0_v = act_sr1_c[p]; d0_v = act_sd1_c[p]; end
                        else if (idx0_v == p_idx1_c[p]) begin s0_v = act_sr0_c[p]; d0_v = act_sd0_c[p]; end
                        if (idx1_v == p_idx0_c[p])      begin s1_v = act_sr1_c[p]; d1_v = act_sd1_c[p]; end
                        else if (idx1_v == p_idx1_c[p]) begin s1_v = act_sr0_c[p]; d1_v = act_sd0_c[p]; end
                        if (idx2_v == p_idx0_c[p])      begin s2_v = act_sr1_c[p]; end
                        else if (idx2_v == p_idx1_c[p]) begin s2_v = act_sr0_c[p]; end
                    end else if (act_wr_en_c[p]) begin
                        if (idx0_v == act_widx_c[p]) begin s0_v = act_wreg_c[p]; d0_v = act_wdom_c[p]; end
                        if (idx1_v == act_widx_c[p]) begin s1_v = act_wreg_c[p]; d1_v = act_wdom_c[p]; end
                        if (idx2_v == act_widx_c[p]) begin s2_v = act_wreg_c[p]; end
                    end
                end
            end

            p_stop0_c[i] = s0_v;
            p_stop1_c[i] = s1_v;
            p_stop2_c[i] = s2_v;
            p_dtop0_c[i] = d0_v;

            if (act_is_dup_c[i]) begin
                act_wreg_c[i] = s0_v;
                act_wdom_c[i] = d0_v;
            end else if (act_is_tee_c[i]) begin
                if (cf_table_en_i) begin
                    if (p_hi_local_c[i] || (!p_stk_fold_c[i] && (s0_v == temp_reg_id(4'(act_widx_c[i]))))) begin
                        act_wreg_c[i] = s0_v;
                    end else begin
                        act_wreg_c[i] = p_dst_loc_c[i];
                    end
                end
                act_wdom_c[i] = d0_v;
            end
            act_sr0_c[i] = s0_v;
            act_sr1_c[i] = s1_v;
            act_sd0_c[i] = d0_v;
            act_sd1_c[i] = d1_v;
        end
    end

    // Stage 1A-2B: Fully Parallel Per-Lane Uop Field Formatting (ZERO lane-to-lane data chain!)
    always_comb begin : comb_stack_fold
        logic [5:0]  s_top0_v;
        logic [5:0]  s_top1_v;
        logic [5:0]  s_top2_v;
        logic [1:0]  d_top0_v;
        logic [5:0]  rs1_v;
        logic [5:0]  rs2_v;
        logic [5:0]  rs3_v;
        logic [5:0]  dst_reg_v;
        logic [5:0]  dst_loc_v;
        logic [2:0]  uop_cls_v;
        logic [3:0]  kind_v;
        logic [1:0]  dom_v;
        logic [1:0]  pop_cnt_v;
        logic        push_en_v;
        logic        macro_cont_v;
        logic        use_imm_v;
        logic [5:0]  native_op_v;
        logic [2:0]  aux_ctrl_v;
        logic        cur_open_v;
        logic [7:0]  vd8_v, vs18_v, vs28_v, vs_hi8_v;
        logic [5:0]  sh_off6_v;
        logic [31:0] timm32_v;
        logic [3:0]  lbit_v;

        l_cls_c         = '0;
        l_dom_c         = '0;
        l_rd_c          = '0;
        l_rs1_c         = '0;
        l_rs2_c         = '0;
        l_rs3_c         = '0;
        l_op_c          = '0;
        l_msz_c         = '0;
        l_aux_c         = '0;
        l_tmp0_c        = '0;
        l_tmp1_c        = '0;
        l_use_imm_c     = '0;
        l_imm_prev_c    = '0;
        l_imm_zero_c    = '0;
        l_is_amo_c      = '0;
        l_amo_aq_c      = '0;
        l_amo_rl_c      = '0;
        l_ztso_c        = '0;
        l_is_mmio_c     = '0;
        l_is_linmem_c   = '0;
        l_bounds_ok_c   = '0;
        l_is_ext_alu_c  = '0;
        l_wr_aux6_c     = '0;
        l_rd_aux6_c     = '0;
        l_op_flag0_c    = '0;
        l_op_flag1_c    = '0;
        l_mfirst_c      = '0;
        l_mlast_c       = '0;
        l_st_auth_c     = '0;
        l_pair_imm_c    = '0;
        l_post_zext_c   = '0;
        l_lane_sh32_c   = '0;
        l_shape_ic2_c   = '0;
        l_vreg_fill2_c  = '0;
        l_vreg_spill2_c = '0;
        l_func_exit2_c  = '0;
        l_it4_c         = '0;
        l_aux_imm_c     = '0;

        s_top0_v = 6'd0; s_top1_v = 6'd0; s_top2_v = 6'd0; d_top0_v = DOM_INT;
        rs1_v = 6'd0; rs2_v = 6'd0; rs3_v = 6'd0;
        dst_reg_v = 6'd0; dst_loc_v = 6'd0; uop_cls_v = UOP_ALU;
        kind_v = TPL_NOP; dom_v = DOM_INT; pop_cnt_v = 2'd0;
        push_en_v = 1'b0; macro_cont_v = 1'b0; use_imm_v = 1'b0;
        native_op_v = 6'd0; aux_ctrl_v = 3'd0; cur_open_v = 1'b0;
        vd8_v = 8'd0; vs18_v = 8'd0; vs28_v = 8'd0; vs_hi8_v = 8'd0;
        sh_off6_v = 6'd0; timm32_v = 32'd0; lbit_v = 4'd0;

        for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
            if (p_lane_en_c[i]) begin
                kind_v       = p_kind_c[i];
                dom_v        = p_dom_c[i];
                pop_cnt_v    = p_pop_cnt_c[i];
                push_en_v    = p_push_en_c[i];
                macro_cont_v = p_macro_cont_c[i];
                use_imm_v    = p_use_imm_c[i];
                native_op_v  = p_native_op_c[i];
                aux_ctrl_v   = p_aux_ctrl_c[i];
                dst_loc_v    = p_dst_loc_c[i];
                cur_open_v   = p_open_in_c[i];
                s_top0_v     = p_stop0_c[i];
                s_top1_v     = p_stop1_c[i];
                s_top2_v     = p_stop2_c[i];
                d_top0_v     = p_dtop0_c[i];

                if (cf_table_en_i && ((p_cf_kind_c[i] >= 3'd1) && (p_cf_kind_c[i] <= 3'd3))) begin
                    l_cls_c[i*3 +: 3] = UOP_BRANCH;
                    l_dom_c[i*2 +: 2] = DOM_INT;
                    l_rd_c[i*6 +: 6]  = 6'd0;
                    l_rs1_c[i*6 +: 6] = (p_cf_kind_c[i] == 3'd1) ? 6'd0 : s_top0_v;
                    l_rs2_c[i*6 +: 6] = 6'd0;
                    l_rs3_c[i*6 +: 6] = 6'd0;
                    l_op_c[i*6 +: 6]  = (p_cf_kind_c[i] == 3'd1) ? 6'd4 : 6'd2;
                    l_aux_c[i*3 +: 3] = (p_cf_kind_c[i] == 3'd2) ? 3'b001 : 3'b000;
                    l_use_imm_c[i]    = 1'b1;
                    l_mfirst_c[i]     = !cur_open_v;
                    l_mlast_c[i]      = !macro_cont_v;
                end else if (p_cs_func_exit_c[i]) begin
                    if (stack_rat_en_i && (p_sp_in_c[i] != '0) && (EMIT_W >= 2)) begin
                        l_func_exit2_c[i] = 1'b1;
                        l_cls_c[i*3 +: 3] = UOP_ALU;
                        l_dom_c[i*2 +: 2] = DOM_INT;
                        l_rd_c[i*6 +: 6]  = temp_reg_id(4'd0);
                        l_rs1_c[i*6 +: 6] = s_top0_v;
                        l_rs2_c[i*6 +: 6] = 6'd0;
                        l_op_c[i*6 +: 6]  = mosaic_pkg::ALU_ADD;
                        l_use_imm_c[i]    = 1'b1;
                        l_imm_zero_c[i]   = 1'b1;
                        l_mfirst_c[i]     = !cur_open_v;
                        l_mlast_c[i]      = 1'b1;
                    end else begin
                        l_cls_c[i*3 +: 3] = UOP_SYSTEM;
                        l_dom_c[i*2 +: 2] = DOM_INT;
                        l_rd_c[i*6 +: 6]  = 6'd0;
                        l_rs1_c[i*6 +: 6] = 6'd0;
                        l_rs2_c[i*6 +: 6] = 6'd0;
                        l_op_c[i*6 +: 6]  = 6'd0;
                        l_mfirst_c[i]     = !cur_open_v;
                        l_mlast_c[i]      = 1'b1;
                    end
                end else if (p_cs_branch_c[i]) begin
                    l_cls_c[i*3 +: 3] = UOP_BRANCH;
                    l_dom_c[i*2 +: 2] = DOM_INT;
                    l_rd_c[i*6 +: 6]  = 6'd0;
                    l_rs1_c[i*6 +: 6] = (native_op_v == 6'd2) ? s_top0_v : 6'd0;
                    l_rs2_c[i*6 +: 6] = 6'd0;
                    l_rs3_c[i*6 +: 6] = 6'd0;
                    l_op_c[i*6 +: 6]  = native_op_v;
                    l_aux_c[i*3 +: 3] = (native_op_v == 6'd2) ? 3'b001 : 3'b000;
                    l_use_imm_c[i]    = 1'b1;
                    l_mfirst_c[i]     = !cur_open_v;
                    l_mlast_c[i]      = !macro_cont_v;
                end else case (kind_v)
                    TPL_PUSH_LOCAL: begin
                        if (cf_table_en_i && stack_rat_en_i && !p_push_loc_fold_c[i]) begin
                            dst_reg_v = temp_reg_id(4'(act_widx_c[i]));
                            if (p_hi_local_c[i]) begin
                                l_cls_c[i*3 +: 3]       = UOP_LOAD;
                                l_dom_c[i*2 +: 2]       = DOM_INT;
                                l_rd_c[i*6 +: 6]        = dst_reg_v;
                                l_rs1_c[i*6 +: 6]       = 6'd3;
                                l_msz_c[i*3 +: 3]       = MSZ_8B;
                                l_use_imm_c[i]          = 1'b1;
                                l_aux_imm_c[i*64 +: 64] = {56'd0, s1_f0_w[i*64 +: 5], 3'b000};
                                l_vreg_fill2_c[i]       = 1'b1;
                            end else begin
                                l_cls_c[i*3 +: 3]       = UOP_ALU;
                                l_dom_c[i*2 +: 2]       = DOM_INT;
                                l_rd_c[i*6 +: 6]        = dst_reg_v;
                                l_rs1_c[i*6 +: 6]       = dst_loc_v;
                                l_op_c[i*6 +: 6]        = mosaic_pkg::ALU_ADD;
                                l_use_imm_c[i]          = 1'b1;
                                l_imm_zero_c[i]         = 1'b1;
                            end
                            l_mfirst_c[i] = !cur_open_v;
                            l_mlast_c[i]  = !macro_cont_v;
                        end
                    end
                    TPL_POP_LOCAL,
                    TPL_TEE_LOCAL: begin
                        if (stack_rat_en_i && !p_stk_fold_c[i]) begin
                            if (p_hi_local_c[i]) begin
                                l_cls_c[i*3 +: 3]       = UOP_STORE;
                                l_dom_c[i*2 +: 2]       = DOM_INT;
                                l_rd_c[i*6 +: 6]        = 6'd0;
                                l_rs1_c[i*6 +: 6]       = 6'd3;
                                l_rs2_c[i*6 +: 6]       = s_top0_v;
                                l_msz_c[i*3 +: 3]       = MSZ_8B;
                                l_use_imm_c[i]          = 1'b1;
                                l_aux_imm_c[i*64 +: 64] = {56'd0, s1_f0_w[i*64 +: 5], 3'b000};
                                l_vreg_spill2_c[i]      = 1'b1;
                                l_st_auth_c[i]          = !macro_cont_v;
                            end else begin
                                l_cls_c[i*3 +: 3] = (d_top0_v == DOM_FP)  ? UOP_FP  :
                                                    (d_top0_v == DOM_VEC) ? UOP_VEC : UOP_ALU;
                                l_dom_c[i*2 +: 2] = d_top0_v;
                                l_rd_c[i*6 +: 6]  = dst_loc_v;
                                l_rs1_c[i*6 +: 6] = s_top0_v;
                                l_rs2_c[i*6 +: 6] = (d_top0_v == DOM_FP) ? s_top0_v : 6'd0;
                                l_tmp0_c[i*6 +: 6]= act_cow_new_c[i];
                                l_op_c[i*6 +: 6]  = (d_top0_v == DOM_FP)  ? mosaic_pkg::FP_SGNJ :
                                                    (d_top0_v == DOM_VEC) ? 6'd0 : mosaic_pkg::ALU_ADD;
                                l_use_imm_c[i]    = cf_table_en_i && (d_top0_v == DOM_INT);
                                l_imm_zero_c[i]   = cf_table_en_i && (d_top0_v == DOM_INT);
                            end
                            l_mfirst_c[i]     = !cur_open_v;
                            l_mlast_c[i]      = !macro_cont_v;
                        end
                    end

                    TPL_PUSH_IMM: begin
                        dst_reg_v         = canon_rat_en_i
                                            ? temp_reg_id(4'(act_widx_c[i]))
                                            : temp_reg_id(p_temp_base_c[i]);
                        l_cls_c[i*3 +: 3] = (dom_v == DOM_FP)  ? UOP_FP  :
                                            (dom_v == DOM_VEC) ? UOP_VEC : UOP_ALU;
                        l_dom_c[i*2 +: 2] = dom_v;
                        l_rd_c[i*6 +: 6]  = dst_reg_v;
                        l_tmp0_c[i*6 +: 6]= dst_reg_v ^ 6'b00_1000;
                        l_use_imm_c[i]    = 1'b1;
                        l_op_c[i*6 +: 6]  = (dom_v == DOM_FP || dom_v == DOM_VEC)
                                            ? native_op_v : mosaic_pkg::ALU_PASSB;
                        l_op_flag0_c[i]   = p_op_flag0_c[i];
                        l_op_flag1_c[i]   = p_op_flag1_c[i];
                        l_pair_imm_c[i]   = stack_rat_en_i && (dom_v == DOM_INT) && p_op_flag1_c[i];
                        l_aux_c[i*3 +: 3] = p_aux_ext_en_c[i] ? p_aux_ext_c[i] : aux_ctrl_v;
                        l_mfirst_c[i]     = !cur_open_v;
                        l_mlast_c[i]      = !macro_cont_v;
                    end

                    TPL_STACK_OP: begin
                        if (stack_rat_en_i && (native_op_v == STK_SELECT)) begin
                            dst_reg_v          = canon_rat_en_i
                                                 ? temp_reg_id(4'(act_widx_c[i]))
                                                 : temp_reg_id(p_temp_base_c[i] + 4'd2);
                            l_cls_c[i*3 +: 3]  = UOP_ALU;
                            l_dom_c[i*2 +: 2]  = DOM_INT;
                            l_rd_c[i*6 +: 6]   = dst_reg_v;
                            l_rs1_c[i*6 +: 6]  = s_top2_v;
                            l_rs2_c[i*6 +: 6]  = s_top1_v;
                            l_rs3_c[i*6 +: 6]  = s_top0_v;
                            l_tmp0_c[i*6 +: 6] = cf_table_en_i
                                                 ? 6'd1
                                                 : (canon_rat_en_i
                                                    ? temp_reg_id(4'd14)
                                                    : temp_reg_id(p_temp_base_c[i]));
                            l_tmp1_c[i*6 +: 6] = cf_table_en_i
                                                 ? 6'd7
                                                 : (canon_rat_en_i
                                                    ? temp_reg_id(4'd15)
                                                    : temp_reg_id(p_temp_base_c[i] + 4'd1));
                            l_mfirst_c[i]      = !cur_open_v;
                            l_mlast_c[i]       = !macro_cont_v;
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
                        vd8_v    = s1_f0_w[i*64 + 0  +: 8];
                        vs18_v   = s1_f0_w[i*64 + 8  +: 8];
                        vs28_v   = s1_f0_w[i*64 + 16 +: 8];
                        timm32_v = p_tpl_imm32_w[i*32 +: 32];
                        sh_off6_v = {p_aux_ext_c[i], aux_ctrl_v};

                        if (kind_v == TPL_REG_DIRECT || !stack_rat_en_i) begin
                            if (p_v26_desc_c[i]) begin
                                logic [23:0] f0_regs_v;
                                f0_regs_v = {s1_f0_w[i*64 + 24 +: 6], s1_f0_w[i*64 + 16 +: 6],
                                             s1_f0_w[i*64 + 8  +: 6], s1_f0_w[i*64 + 0  +: 6]};
                                rs1_v = map_v26_reg_sel(timm32_v[5:3], f0_regs_v, timm32_v[16:12], timm32_v[30], p_idx31_zero_c[i], ext_rat_en_i);
                                rs2_v = map_v26_reg_sel(timm32_v[8:6], f0_regs_v, timm32_v[16:12], timm32_v[30], p_idx31_zero_c[i], ext_rat_en_i);
                                rs3_v = map_direct_reg(s1_f0_w[i*64 + 24 +: 6], p_idx31_zero_c[i]);
                            end else if (p_op_flag1_c[i] && !p_is_linmem_w[i] &&
                                !((kind_v == TPL_ALU) && p_is_ext_alu_c[i] && (native_op_v >= OMNI_OP_GUARD))) begin
                                // Generic 2-op packed 4-bit nibble register mode (R01 ISA-agnostic):
                                // field0[3:0] -> rd & rs1 (mapped to x8..x23), field0[7:4] -> rs2.
                                rs1_v = {2'b00, s1_f0_w[i*64 + 0 +: 4]} + LOCAL_REG_BASE;
                                rs2_v = {2'b00, s1_f0_w[i*64 + 4 +: 4]} + LOCAL_REG_BASE;
                                rs3_v = 6'd0;
                            end else if (vreg_win_en_i) begin
                                rs1_v = (vreg_acc_en_i && (vs18_v == 8'hFF)) ? TEMP_ACC_REG :
                                        ((vs18_v[7:4] == 4'd0) ? (LOCAL_REG_BASE + {2'b00, vs18_v[3:0]}) : TEMP_ACC_REG);
                                rs2_v = (vreg_acc_en_i && (vs28_v == 8'hFF)) ? TEMP_ACC_REG :
                                        ((vs28_v[7:4] == 4'd0) ? (LOCAL_REG_BASE + {2'b00, vs28_v[3:0]}) : TEMP_ACC_REG);
                                rs3_v = s1_f0_w[i*64 + 24 +: 6];
                            end else begin
                                rs1_v = map_direct_reg(s1_f0_w[i*64 + 8  +: 6], p_idx31_zero_c[i]);
                                rs2_v = map_direct_reg(s1_f0_w[i*64 + 16 +: 6], p_idx31_zero_c[i]);
                                rs3_v = map_direct_reg(s1_f0_w[i*64 + 24 +: 6], p_idx31_zero_c[i]);
                            end
                        end else begin
                            case (pop_cnt_v)
                                2'd1:    begin rs1_v = s_top0_v; rs2_v = 6'd0;     rs3_v = 6'd0;     end
                                2'd2:    begin rs1_v = s_top1_v; rs2_v = s_top0_v; rs3_v = 6'd0;     end
                                2'd3:    begin rs1_v = s_top2_v; rs2_v = s_top1_v; rs3_v = s_top0_v; end
                                default: begin rs1_v = 6'd0;     rs2_v = 6'd0;     rs3_v = 6'd0;     end
                            endcase
                        end

                        if (p_imm_fold_c[i]) begin
                            dst_reg_v           = push_en_v
                                                  ? (canon_rat_en_i
                                                     ? temp_reg_id(4'(act_widx_c[i]))
                                                     : temp_reg_id(p_temp_base_c[(i > 0) ? (i - 1) : 0]))
                                                  : 6'd0;
                            l_cls_c[i*3 +: 3]   = UOP_ALU;
                            l_dom_c[i*2 +: 2]   = dom_v;
                            l_rd_c[i*6 +: 6]    = dst_reg_v;
                            l_rs1_c[i*6 +: 6]   = rs1_v;
                            l_rs2_c[i*6 +: 6]   = 6'd0;
                            l_rs3_c[i*6 +: 6]   = 6'd0;
                            l_op_c[i*6 +: 6]    = native_op_v;
                            l_use_imm_c[i]      = 1'b1;
                            l_imm_prev_c[i]     = 1'b1;
                            l_is_ext_alu_c[i]   = p_is_ext_alu_c[i];
                            l_wr_aux6_c[i]      = p_wr_aux6_c[i];
                            l_rd_aux6_c[i]      = p_rd_aux6_c[i];
                            l_op_flag0_c[i]     = p_op_flag0_c[i];
                            l_op_flag1_c[i]     = p_op_flag1_c[i];
                            l_aux_c[i*3 +: 3]   = p_aux_ext_en_c[i] ? p_aux_ext_c[i] : aux_ctrl_v;
                            l_mfirst_c[i]       = 1'b1;
                            l_mlast_c[i]        = !macro_cont_v;
                        end else if (p_cmp_br_fuse_c[i]) begin
                            // Fused Compare+Branch uop: merges previous lane's compare operands/op
                            // with this lane's branch condition/target into 1 native RVA23 branch!
                            l_cls_c[i*3 +: 3]   = UOP_BRANCH;
                            l_dom_c[i*2 +: 2]   = DOM_INT;
                            l_rd_c[i*6 +: 6]    = 6'd0;
                            l_rs1_c[i*6 +: 6]   = l_rs1_c[((i > 0) ? (i - 1) : 0)*6 +: 6];
                            l_rs2_c[i*6 +: 6]   = p_use_imm_c[(i > 0) ? (i - 1) : 0]
                                                    ? 6'd0
                                                    : l_rs2_c[((i > 0) ? (i - 1) : 0)*6 +: 6];
                            l_rs3_c[i*6 +: 6]   = 6'd0;
                            l_op_c[i*6 +: 6]    = l_op_c[((i > 0) ? (i - 1) : 0)*6 +: 6];
                            l_use_imm_c[i]      = p_use_imm_c[i];
                            l_imm_prev_c[i]     = 1'b0;
                            l_is_ext_alu_c[i]   = l_is_ext_alu_c[(i > 0) ? (i - 1) : 0];
                            l_wr_aux6_c[i]      = 1'b1; // wr_aux6 & rd_aux6 on UOP_BRANCH = FUSED CMP+BR
                            l_rd_aux6_c[i]      = 1'b1;
                            l_op_flag0_c[i]     = l_op_flag0_c[(i > 0) ? (i - 1) : 0];
                            l_op_flag1_c[i]     = p_op_flag1_c[i];
                            l_aux_c[i*3 +: 3]   = p_aux_ext_en_c[i] ? p_aux_ext_c[i] : aux_ctrl_v;
                            l_mfirst_c[i]       = 1'b1;
                            l_mlast_c[i]        = 1'b1;
                        end else begin
                            if (kind_v == TPL_REG_DIRECT || !stack_rat_en_i) begin
                                if (p_v26_desc_c[i]) begin
                                    logic [23:0] f0_regs_d_v;
                                    f0_regs_d_v = {s1_f0_w[i*64 + 24 +: 6], s1_f0_w[i*64 + 16 +: 6],
                                                   s1_f0_w[i*64 + 8  +: 6], s1_f0_w[i*64 + 0  +: 6]};
                                    dst_reg_v = push_en_v
                                                ? map_v26_reg_sel(timm32_v[2:0], f0_regs_d_v, timm32_v[16:12], timm32_v[30], p_idx31_zero_c[i], ext_rat_en_i)
                                                : 6'd0;
                                end else if (p_op_flag1_c[i] && !p_is_linmem_w[i] &&
                                    !((kind_v == TPL_ALU) && p_is_ext_alu_c[i] && (native_op_v >= OMNI_OP_GUARD))) begin
                                    dst_reg_v = push_en_v ? ({2'b00, s1_f0_w[i*64 + 0 +: 4]} + LOCAL_REG_BASE) : 6'd0;
                                end else if (vreg_win_en_i) begin
                                    if (push_en_v) begin
                                        dst_reg_v = (vreg_acc_en_i && (vd8_v == 8'hFF)) ? TEMP_ACC_REG :
                                                    ((vd8_v[7:4] == 4'd0) ? (LOCAL_REG_BASE + {2'b00, vd8_v[3:0]}) : TEMP_ACC_REG);
                                    end else if (vreg_acc_en_i &&
                                                 ((kind_v == TPL_ALU) || (kind_v == TPL_MULDIV) || (kind_v == TPL_LINMEM_LOAD)) &&
                                                 !p_is_sys_c[i] && !p_wr_aux6_c[i] &&
                                                 !(p_is_ext_alu_c[i] && (native_op_v == OMNI_OP_GUARD)) &&
                                                 !(p_is_ext_alu_c[i] && (native_op_v == OMNI_OP_LOOP_MASK)) &&
                                                 !((kind_v == TPL_ALU) && (native_op_v == 6'd0) && !use_imm_v &&
                                                   (vd8_v == 8'd0) && (vs18_v == 8'd0) && (vs28_v == 8'd0))) begin
                                        dst_reg_v = ((vd8_v != 8'd0) && (vd8_v != 8'hFF) && (vd8_v[7:4] == 4'd0))
                                                    ? (LOCAL_REG_BASE + {2'b00, vd8_v[3:0]})
                                                    : TEMP_ACC_REG;
                                    end else begin
                                        dst_reg_v = 6'd0;
                                    end
                                end else begin
                                    dst_reg_v = push_en_v ? map_direct_reg(p_f0_lo_c[i], p_idx31_zero_c[i]) : 6'd0;
                                end
                            end else if (push_en_v) begin
                                dst_reg_v = canon_rat_en_i
                                            ? temp_reg_id(4'(act_widx_c[i]))
                                            : temp_reg_id(p_temp_base_c[i]);
                            end else begin
                                dst_reg_v = 6'd0;
                            end

                            if (cf_table_en_i && ((p_cf_kind_c[i] >= 3'd1) && (p_cf_kind_c[i] <= 3'd3))) begin
                    l_cls_c[i*3 +: 3] = UOP_BRANCH;
                    l_dom_c[i*2 +: 2] = DOM_INT;
                    l_rd_c[i*6 +: 6]  = 6'd0;
                    l_rs1_c[i*6 +: 6] = (p_cf_kind_c[i] == 3'd1) ? 6'd0 : s_top0_v;
                    l_rs2_c[i*6 +: 6] = 6'd0;
                    l_rs3_c[i*6 +: 6] = 6'd0;
                    l_op_c[i*6 +: 6]  = (p_cf_kind_c[i] == 3'd1) ? 6'd4 : 6'd2;
                    l_aux_c[i*3 +: 3] = (p_cf_kind_c[i] == 3'd2) ? 3'b001 : 3'b000;
                    l_use_imm_c[i]    = 1'b1;
                    l_mfirst_c[i]     = !cur_open_v;
                    l_mlast_c[i]      = !macro_cont_v;
                end else if (p_cs_func_exit_c[i]) begin
                    if (stack_rat_en_i && (p_sp_in_c[i] != '0) && (EMIT_W >= 2)) begin
                        l_func_exit2_c[i] = 1'b1;
                        l_cls_c[i*3 +: 3] = UOP_ALU;
                        l_dom_c[i*2 +: 2] = DOM_INT;
                        l_rd_c[i*6 +: 6]  = temp_reg_id(4'd0);
                        l_rs1_c[i*6 +: 6] = s_top0_v;
                        l_rs2_c[i*6 +: 6] = 6'd0;
                        l_op_c[i*6 +: 6]  = mosaic_pkg::ALU_ADD;
                        l_use_imm_c[i]    = 1'b1;
                        l_imm_zero_c[i]   = 1'b1;
                        l_mfirst_c[i]     = !cur_open_v;
                        l_mlast_c[i]      = 1'b1;
                    end else begin
                        l_cls_c[i*3 +: 3] = UOP_SYSTEM;
                        l_dom_c[i*2 +: 2] = DOM_INT;
                        l_rd_c[i*6 +: 6]  = 6'd0;
                        l_rs1_c[i*6 +: 6] = 6'd0;
                        l_rs2_c[i*6 +: 6] = 6'd0;
                        l_op_c[i*6 +: 6]  = 6'd0;
                        l_mfirst_c[i]     = !cur_open_v;
                        l_mlast_c[i]      = 1'b1;
                    end
                end else if (p_cs_branch_c[i]) begin
                    l_cls_c[i*3 +: 3] = UOP_BRANCH;
                    l_dom_c[i*2 +: 2] = DOM_INT;
                    l_rd_c[i*6 +: 6]  = 6'd0;
                    l_rs1_c[i*6 +: 6] = (native_op_v == 6'd2) ? s_top0_v : 6'd0;
                    l_rs2_c[i*6 +: 6] = 6'd0;
                    l_rs3_c[i*6 +: 6] = 6'd0;
                    l_op_c[i*6 +: 6]  = native_op_v;
                    l_aux_c[i*3 +: 3] = (native_op_v == 6'd2) ? 3'b001 : 3'b000;
                    l_use_imm_c[i]    = 1'b1;
                    l_mfirst_c[i]     = !cur_open_v;
                    l_mlast_c[i]      = !macro_cont_v;
                end else case (kind_v)
                                TPL_ALU:          uop_cls_v = p_is_sys_c[i] ? UOP_SYSTEM : UOP_ALU;
                                TPL_MULDIV:       uop_cls_v = UOP_MULDIV;
                                TPL_FP:           uop_cls_v = UOP_FP;
                                TPL_VEC:          uop_cls_v = UOP_VEC;
                                TPL_LINMEM_LOAD:  uop_cls_v = (dom_v == DOM_VEC) ? UOP_VEC : UOP_LOAD;
                                TPL_LINMEM_STORE: uop_cls_v = (dom_v == DOM_VEC) ? UOP_VEC : UOP_STORE;
                                TPL_LINMEM_AMO:   uop_cls_v = UOP_LOAD;
                                TPL_BRANCH:       uop_cls_v = UOP_BRANCH;
                                default:          uop_cls_v = p_is_sys_c[i] ? UOP_SYSTEM : UOP_ALU;
                            endcase

                            // Wave 25 Omni P4/P5/P6 + P3 Sliding-VReg & IT-block decode
                            if (p_reg_global_c[i]) begin
                                l_cls_c[i*3 +: 3] = UOP_ALU;
                                l_dom_c[i*2 +: 2] = DOM_INT;
                                l_rd_c[i*6 +: 6]  = (kind_v == TPL_LINMEM_LOAD) ? dst_reg_v : map_global_reg6(s1_f0_w[i*64 +: 2]);
                                l_rs1_c[i*6 +: 6] = (kind_v == TPL_LINMEM_LOAD) ? map_global_reg6(s1_f0_w[i*64 +: 2]) : s_top0_v;
                                l_op_c[i*6 +: 6]  = mosaic_pkg::ALU_ADD;
                                l_use_imm_c[i]    = 1'b1;
                                l_imm_zero_c[i]   = 1'b1;
                                l_mfirst_c[i]     = !cur_open_v;
                                l_mlast_c[i]      = !macro_cont_v;
                            end else if (p_is_loop_mask_c[i]) begin
                                // P5 loop_bitmask iteration 0: ctz16 lowest set register -> Load/Store
                                lbit_v              = ctz16_idx(loop_start_mask_c);
                                l_cls_c[i*3 +: 3]   = loop_start_is_store_c ? UOP_STORE : UOP_LOAD;
                                l_dom_c[i*2 +: 2]   = DOM_INT;
                                l_rd_c[i*6 +: 6]    = loop_start_is_store_c
                                                      ? 6'd0
                                                      : (loop_start_v26_c
                                                         ? ((lbit_v == 4'd15) ? 6'd30 : map_direct_reg({2'b00, lbit_v}, 1'b0))
                                                         : (LOCAL_REG_BASE + {2'b00, lbit_v}));
                                l_rs1_c[i*6 +: 6]   = loop_start_base_reg_c;
                                l_rs2_c[i*6 +: 6]   = loop_start_is_store_c
                                                      ? (loop_start_v26_c
                                                         ? map_direct_reg({2'b00, lbit_v}, 1'b0)
                                                         : (LOCAL_REG_BASE + {2'b00, lbit_v}))
                                                      : 6'd0;
                                l_msz_c[i*3 +: 3]   = loop_start_msz_c;
                                l_op_flag0_c[i]     = loop_start_v26_c && loop_start_zext_ld_c && !loop_start_is_store_c;
                                l_use_imm_c[i]      = 1'b1;
                                l_imm_zero_c[i]     = !loop_start_v26_c;
                                if (loop_start_v26_c) begin
                                    l_aux_imm_c[i*64 +: 64] = {{56{loop_iter0_off_c[7]}}, loop_iter0_off_c};
                                    l_vreg_fill2_c[i]       = 1'b1;
                                end
                                l_mfirst_c[i]       = (loop_start_is_store_c || loop_start_v26_c) ? 1'b1 : !cur_open_v;
                                l_mlast_c[i]        = (loop_start_is_store_c || loop_start_v26_c) ? 1'b1 : (!loop_more_after_start_c && !macro_cont_v);
                                l_st_auth_c[i]      = loop_start_is_store_c;
                            end else if (p_is_loop_tile_c[i]) begin
                                // P5 loop_tile_mac iteration 0: {Tile-L0 VecLoad, VLEN=256 VecMAC}
                                l_cls_c[i*3 +: 3]   = UOP_VEC;
                                l_dom_c[i*2 +: 2]   = DOM_VEC;
                                l_rd_c[i*6 +: 6]    = loop_start_vd_reg_c;
                                l_rs1_c[i*6 +: 6]   = loop_start_base_reg_c;
                                l_rs2_c[i*6 +: 6]   = TEMP_ACC_REG;
                                l_op_c[i*6 +: 6]    = ((loop_start_msz_c == 3'd0) || (loop_start_msz_c == 3'd7))
                                                    ? 6'd1 : {3'd0, loop_start_msz_c};
                                l_msz_c[i*3 +: 3]   = MSZ_4B;
                                l_op_flag0_c[i]     = vec_vlen256_en_i;
                                l_op_flag1_c[i]     = vec_vlen256_en_i;
                                l_use_imm_c[i]      = 1'b1;
                                l_imm_zero_c[i]     = 1'b1;
                                l_mfirst_c[i]       = !cur_open_v;
                                l_mlast_c[i]        = !loop_more_after_start_c && !macro_cont_v;
                                l_shape_ic2_c[i]    = 1'b0;
                                l_tmp0_c[i*6 +: 6]  = TEMP_ACC_REG;
                                l_aux_imm_c[i*64 +: 64] = 64'h8000_0000_0000_0000; // marks loop_tile_mac iter-0 pair
                            end else if (p_is_shape_ic_c[i]) begin
                                // P4 shape_ic_guard: 2-uop AtomicMacro {LD x25, [rs1 + shape_off]; TAG_GUARD_EQ x25}
                                l_cls_c[i*3 +: 3]   = UOP_ALU;
                                l_dom_c[i*2 +: 2]   = DOM_INT;
                                l_rd_c[i*6 +: 6]    = 6'd0;
                                l_rs1_c[i*6 +: 6]   = (rs1_v != 6'd0) ? rs1_v : (LOCAL_REG_BASE + {2'b00, vd8_v[3:0]});
                                l_op_c[i*6 +: 6]    = OMNI_OP_GUARD;
                                l_msz_c[i*3 +: 3]   = MSZ_8B;
                                l_use_imm_c[i]      = 1'b1;
                                l_is_ext_alu_c[i]   = 1'b1;
                                l_tmp0_c[i*6 +: 6]  = SHAPE_IC_REG;
                                l_shape_ic2_c[i]    = 1'b1;
                                l_aux_imm_c[i*64 +: 64] = {10'd0, sh_off6_v, timm32_v[15:0], 16'hFFFF, timm32_v[31:16]};
                                l_mfirst_c[i]       = !cur_open_v;
                                l_mlast_c[i]        = !macro_cont_v;
                            end else if (p_is_omni_guard_c[i]) begin
                                // P4 tag_guard_eq: 1-cycle parallel type/tag guard (or 2-uop Tile-L0 fill + guard on high VReg v16..254)
                                l_cls_c[i*3 +: 3]   = UOP_ALU;
                                l_dom_c[i*2 +: 2]   = DOM_INT;
                                l_rd_c[i*6 +: 6]    = 6'd0;
                                l_rs1_c[i*6 +: 6]   = (rs1_v != 6'd0) ? rs1_v
                                                    : (vreg_acc_en_i ? TEMP_ACC_REG : (LOCAL_REG_BASE + {2'b00, vd8_v[3:0]}));
                                l_op_c[i*6 +: 6]    = OMNI_OP_GUARD;
                                l_use_imm_c[i]      = 1'b1;
                                l_is_ext_alu_c[i]   = 1'b1;
                                if (p_vreg_src_hi_c[i]) begin
                                    l_vreg_fill2_c[i]       = 1'b1;
                                    l_tmp0_c[i*6 +: 6]      = TEMP_ACC_REG;
                                    l_aux_imm_c[i*64 +: 64] = eff_vreg_base_c + {53'd0, vs18_v, 3'b000};
                                end
                                l_mfirst_c[i]       = !cur_open_v;
                                l_mlast_c[i]        = !macro_cont_v;
                            end else if (p_is_omni_csum_c[i]) begin
                                // P6 fold_csum: 1-cycle RFC 1071 ones'-complement 16b fold / CRC32C step (+ VReg spill/fill)
                                l_cls_c[i*3 +: 3]   = UOP_ALU;
                                l_dom_c[i*2 +: 2]   = DOM_INT;
                                l_rd_c[i*6 +: 6]    = (dst_reg_v != 6'd0) ? dst_reg_v : LOCAL_REG_BASE;
                                l_rs1_c[i*6 +: 6]   = (rs1_v != 6'd0) ? rs1_v
                                                    : ((dst_reg_v != 6'd0) ? dst_reg_v : LOCAL_REG_BASE);
                                l_op_c[i*6 +: 6]    = OMNI_OP_FOLD_CSUM;
                                l_use_imm_c[i]      = 1'b1;
                                l_is_ext_alu_c[i]   = 1'b1;
                                l_op_flag0_c[i]     = p_op_flag0_c[i];
                                l_op_flag1_c[i]     = 1'b1;
                                if (p_vreg_src_hi_c[i]) begin
                                    l_vreg_fill2_c[i]       = 1'b1;
                                    l_tmp0_c[i*6 +: 6]      = TEMP_ACC_REG;
                                    l_aux_imm_c[i*64 +: 64] = eff_vreg_base_c + {53'd0, vs18_v, 3'b000};
                                end else if (p_vreg_dst_hi_c[i]) begin
                                    l_vreg_spill2_c[i]      = 1'b1;
                                    l_tmp0_c[i*6 +: 6]      = TEMP_ACC_REG;
                                    l_aux_imm_c[i*64 +: 64] = eff_vreg_base_c + {53'd0, vd8_v, 3'b000};
                                end
                                l_mfirst_c[i]       = !cur_open_v;
                                l_mlast_c[i]        = !macro_cont_v;
                            end else if (p_vreg_move_c[i]) begin
                                // P3 Sliding VReg-Window 1-cycle deterministic Tile-L0 spill/fill move (`v16..255 <-> x8..x23`)
                                if (p_vreg_src_hi_c[i]) begin
                                    l_cls_c[i*3 +: 3]       = UOP_LOAD;
                                    l_dom_c[i*2 +: 2]       = DOM_INT;
                                    l_rd_c[i*6 +: 6]        = dst_reg_v;
                                    l_rs1_c[i*6 +: 6]       = 6'd0;
                                    l_msz_c[i*3 +: 3]       = MSZ_8B;
                                    l_use_imm_c[i]          = 1'b1;
                                    l_aux_imm_c[i*64 +: 64] = eff_vreg_base_c + {53'd0, vs18_v, 3'b000};
                                    l_vreg_fill2_c[i]       = 1'b1; // with LEMIT_ONE, selects l_aux_imm_c
                                end else begin
                                    l_cls_c[i*3 +: 3]       = UOP_STORE;
                                    l_dom_c[i*2 +: 2]       = DOM_INT;
                                    l_rd_c[i*6 +: 6]        = 6'd0;
                                    l_rs1_c[i*6 +: 6]       = 6'd0;
                                    l_rs2_c[i*6 +: 6]       = rs1_v;
                                    l_msz_c[i*3 +: 3]       = MSZ_8B;
                                    l_use_imm_c[i]          = 1'b1;
                                    l_aux_imm_c[i*64 +: 64] = eff_vreg_base_c + {53'd0, vd8_v, 3'b000};
                                    l_vreg_spill2_c[i]      = 1'b1;
                                    l_st_auth_c[i]          = !macro_cont_v;
                                end
                                l_mfirst_c[i] = !cur_open_v;
                                l_mlast_c[i]  = !macro_cont_v;
                            end else if (xor_zero_elim_en_i && (uop_cls_v == UOP_ALU) && (dom_v == DOM_INT) &&
                                !p_is_it4_c[i] && !p_vreg_src_hi_c[i] && !p_vreg_dst_hi_c[i] &&
                                (native_op_v == mosaic_pkg::ALU_XOR) && !use_imm_v &&
                                !p_wr_aux6_c[i] && !p_is_mmio_c[i] && !p_is_sys_c[i] &&
                                !macro_cont_v && !cur_open_v &&
                                (rs1_v == rs2_v) && (dst_reg_v != 6'd0)) begin
                                l_cls_c[i*3 +: 3]   = UOP_ALU;
                                l_dom_c[i*2 +: 2]   = DOM_INT;
                                l_rd_c[i*6 +: 6]    = dst_reg_v;
                                l_rs1_c[i*6 +: 6]   = 6'd0;
                                l_rs2_c[i*6 +: 6]   = 6'd0;
                                l_rs3_c[i*6 +: 6]   = 6'd0;
                                l_op_c[i*6 +: 6]    = mosaic_pkg::ALU_ADD;
                                l_msz_c[i*3 +: 3]   = aux_ctrl_v;
                                l_aux_c[i*3 +: 3]   = 3'd0;
                                l_use_imm_c[i]      = 1'b1;
                                l_imm_zero_c[i]     = 1'b1;
                                l_is_ext_alu_c[i]   = 1'b0;
                                l_mfirst_c[i]       = 1'b1;
                                l_mlast_c[i]        = 1'b1;
                            end else if (p_addr_mem_fuse_c[i]) begin
                                // Wave 18B O3b: Fused Zba Scaled-Index Addr + Load/Store uop
                                l_cls_c[i*3 +: 3]   = uop_cls_v;
                                l_dom_c[i*2 +: 2]   = dom_v;
                                l_rd_c[i*6 +: 6]    = dst_reg_v;
                                l_rs1_c[i*6 +: 6]   = l_rs1_c[((i > 0) ? (i - 1) : 0)*6 +: 6];
                                l_rs2_c[i*6 +: 6]   = l_rs2_c[((i > 0) ? (i - 1) : 0)*6 +: 6];
                                l_rs3_c[i*6 +: 6]   = (kind_v == TPL_LINMEM_STORE) ? rs2_v : 6'd0;
                                l_op_c[i*6 +: 6]    = native_op_v;
                                l_msz_c[i*3 +: 3]   = aux_ctrl_v;
                                l_aux_c[i*3 +: 3]   = p_addr_mem_scale_c[i];
                                l_use_imm_c[i]      = 1'b0;
                                l_is_amo_c[i]       = 1'b0;
                                l_amo_aq_c[i]       = (kind_v == TPL_LINMEM_LOAD) &&
                                                      (stack_rat_en_i ? (p_op_flag0_c[i] && p_ztso_force_c[i]) : p_op_flag1_c[i]);
                                l_amo_rl_c[i]       = (kind_v == TPL_LINMEM_STORE) && p_op_flag1_c[i];
                                l_ztso_c[i]         = p_is_linmem_w[i] && (ztso_en_i || p_ztso_force_c[i]);
                                l_is_mmio_c[i]      = 1'b0;
                                l_is_linmem_c[i]    = p_is_linmem_w[i];
                                l_bounds_ok_c[i]    = p_is_linmem_w[i] && !p_oob_w[i];
                                l_is_ext_alu_c[i]   = 1'b1; // marks fused scaled-index AGU
                                l_wr_aux6_c[i]      = 1'b0;
                                l_rd_aux6_c[i]      = 1'b0;
                                l_op_flag0_c[i]     = p_op_flag0_c[i];
                                l_op_flag1_c[i]     = p_op_flag1_c[i];
                                l_mfirst_c[i]       = 1'b1;
                                l_mlast_c[i]        = 1'b1;
                                l_st_auth_c[i]      = p_side_eff_w[i];
                            end else if (stack_rat_en_i && (kind_v == TPL_ALU) && p_op_flag1_c[i]) begin
                                // Generic 128b pair 32-bit word-lane extract (field0[1]=hi_half, field0[0]=odd_word)
                                l_cls_c[i*3 +: 3]   = UOP_ALU;
                                l_dom_c[i*2 +: 2]   = DOM_INT;
                                l_rd_c[i*6 +: 6]    = dst_reg_v;
                                l_rs1_c[i*6 +: 6]   = s1_f0_w[i*64 + 1] ? (rs1_v ^ 6'b00_1000) : rs1_v;
                                l_rs2_c[i*6 +: 6]   = 6'd0;
                                l_rs3_c[i*6 +: 6]   = 6'd0;
                                l_op_c[i*6 +: 6]    = s1_f0_w[i*64 + 0] ? mosaic_pkg::ALU_SRA : mosaic_pkg::ALU_ADDW;
                                l_msz_c[i*3 +: 3]   = aux_ctrl_v;
                                l_aux_c[i*3 +: 3]   = 3'd0;
                                l_use_imm_c[i]      = 1'b1;
                                l_imm_zero_c[i]     = !s1_f0_w[i*64 + 0];
                                l_lane_sh32_c[i]    = s1_f0_w[i*64 + 0];
                                l_mfirst_c[i]       = !cur_open_v;
                                l_mlast_c[i]        = !macro_cont_v;
                            end else begin
                                if (vreg_win_en_i && vreg_acc_en_i && !stack_rat_en_i &&
                                    (uop_cls_v == UOP_ALU) && (native_op_v == mosaic_pkg::ALU_PASSB) &&
                                    !use_imm_v && (vs28_v == 8'd0)) begin
                                    rs2_v = (vs18_v != 8'd0) ? rs1_v : TEMP_ACC_REG;
                                end
                                l_cls_c[i*3 +: 3]   = uop_cls_v;
                                l_dom_c[i*2 +: 2]   = dom_v;
                                l_rd_c[i*6 +: 6]    = dst_reg_v;
                                l_rs1_c[i*6 +: 6]   = rs1_v;
                                l_rs2_c[i*6 +: 6]   = rs2_v;
                                l_rs3_c[i*6 +: 6]   = rs3_v;
                                l_op_c[i*6 +: 6]    = native_op_v;
                                l_msz_c[i*3 +: 3]   = aux_ctrl_v;
                                l_aux_c[i*3 +: 3]   = p_is_it4_c[i]
                                                      ? {2'b00, s1_ustate_w[i*8 + 4]}
                                                      : (((uop_cls_v == UOP_VEC) && s1_vhint_w[i*8 + 7] && s1_vhint_w[i*8 + 5])
                                                         ? {1'b1, aux_ctrl_v[1:0]}
                                                         : (p_aux_ext_en_c[i] ? p_aux_ext_c[i] : aux_ctrl_v));
                                l_use_imm_c[i]      = use_imm_v || p_is_linmem_w[i];
                                l_is_amo_c[i]       = (kind_v == TPL_LINMEM_AMO);
                                l_amo_aq_c[i]       = ((kind_v == TPL_LINMEM_AMO) && p_op_flag0_c[i]) ||
                                                      ((kind_v == TPL_LINMEM_LOAD) &&
                                                       (stack_rat_en_i ? (p_op_flag0_c[i] && p_ztso_force_c[i]) : p_op_flag1_c[i]));
                                l_amo_rl_c[i]       = (kind_v == TPL_LINMEM_AMO || kind_v == TPL_LINMEM_STORE) && p_op_flag1_c[i];
                                l_ztso_c[i]         = p_is_linmem_w[i] && (ztso_en_i || p_ztso_force_c[i]);
                                l_is_mmio_c[i]      = p_is_mmio_c[i];
                                l_is_linmem_c[i]    = p_is_linmem_w[i];
                                l_bounds_ok_c[i]    = p_is_linmem_w[i] && !p_oob_w[i];
                                l_is_ext_alu_c[i]   = p_is_ext_alu_c[i];
                                l_wr_aux6_c[i]      = p_is_it4_c[i] ? 1'b0 : p_wr_aux6_c[i];
                                l_rd_aux6_c[i]      = p_rd_aux6_c[i];
                                l_op_flag0_c[i]     = ((dom_v == DOM_VEC) && (s1_vhint_w[i*8 + 7] && s1_vhint_w[i*8 + 5]))
                                                      ? !s1_vhint_w[i*8 + 6]
                                                      : ((vec_vlen256_en_i && (dom_v == DOM_VEC))
                                                         ? !s1_vhint_w[i*8 + 7] : p_op_flag0_c[i]);
                                l_op_flag1_c[i]     = ((dom_v == DOM_VEC) && (s1_vhint_w[i*8 + 7] && s1_vhint_w[i*8 + 5]))
                                                      ? p_op_flag1_c[i]
                                                      : ((vec_vlen256_en_i && (dom_v == DOM_VEC))
                                                         ? (s1_vhint_w[i*8 + 7] ? s1_vhint_w[i*8 + 6] : 1'b1)
                                                         : p_op_flag1_c[i]);
                                l_it4_c[i]          = p_is_it4_c[i];
                                if (p_vreg_src_hi_c[i] && !p_vreg_move_c[i]) begin
                                    vs_hi8_v                = ((vs18_v[7:4] != 4'd0) && !(vreg_acc_en_i && (vs18_v == 8'hFF))) ? vs18_v : vs28_v;
                                    l_vreg_fill2_c[i]       = 1'b1;
                                    l_tmp0_c[i*6 +: 6]      = TEMP_ACC_REG;
                                    l_aux_imm_c[i*64 +: 64] = eff_vreg_base_c + {53'd0, vs_hi8_v, 3'b000};
                                end else if (p_vreg_dst_hi_c[i] && !p_vreg_move_c[i]) begin
                                    l_vreg_spill2_c[i]      = 1'b1;
                                    l_tmp0_c[i*6 +: 6]      = TEMP_ACC_REG;
                                    l_aux_imm_c[i*64 +: 64] = eff_vreg_base_c + {53'd0, vd8_v, 3'b000};
                                end
                                l_post_zext_c[i]    = !stack_rat_en_i && !p_is_it4_c[i] && push_en_v && p_is_ext_alu_c[i] && p_op_flag0_c[i] &&
                                                      ((kind_v == TPL_ALU) || (kind_v == TPL_MULDIV) || (kind_v == TPL_REG_DIRECT)) &&
                                                      !p_is_sys_c[i] && !p_is_mmio_c[i];
                                if (p_is_it4_c[i]) begin
                                    l_tmp0_c[i*6 +: 6] = 6'd29;
                                    l_tmp1_c[i*6 +: 6] = 6'd30;
                                end else if (!stack_rat_en_i && push_en_v && p_rd_aux6_c[i] && p_is_ext_alu_c[i] && !p_op_flag0_c[i] &&
                                             (kind_v == TPL_ALU) && !p_is_sys_c[i] && !p_is_mmio_c[i]) begin
                                    l_tmp0_c[i*6 +: 6] = l_aux_c[i*3 + 2] ? 6'd6 : 6'd29;
                                    l_tmp1_c[i*6 +: 6] = l_aux_c[i*3 + 2] ? 6'd7 : 6'd30;
                                end
                                l_mfirst_c[i]       = !cur_open_v;
                                l_mlast_c[i]        = !macro_cont_v;
                                l_st_auth_c[i]      = p_side_eff_w[i] && !macro_cont_v;
                            end
                        end
                    end

                    default: ;
                endcase

                // Stack-folding rd redirect: at most one later lane j > i targets lane i
                for (int unsigned j = 0; j < EMIT_W; j = j + 1) begin
                    if ((j > i) && p_stk_fold_c[j] && (p_lp_lane_c[j] == SLOT_IDX_W'(i))) begin
                        l_rd_c[i*6 +: 6] = p_dst_loc_c[j];
                    end
                end
            end
        end
    end

    // Stage 1A-3: Compact Single-Pass 16-Slot Stack-RAT Commit (ZERO extra rat_get muxes!)
    always_comb begin : comb_rat_commit
        logic [5:0] slot_r_v;
        logic [1:0] slot_d_v;
        for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
            slot_r_v = stack_rat_q[s*6 +: 6];
            slot_d_v = stack_dom_q[s*2 +: 2];
            for (int unsigned p = 0; p < EMIT_W; p = p + 1) begin
                if (act_cow_c[p] && (SP_W'(s) < p_after_pop_c[p]) && (slot_r_v == p_dst_loc_c[p])) begin
                    slot_r_v = act_cow_new_c[p];
                end
                if (act_swap_en_c[p]) begin
                    if (STACK_IDX_W'(s) == p_idx0_c[p]) begin
                        slot_r_v = act_sr1_c[p];
                        slot_d_v = act_sd1_c[p];
                    end else if (STACK_IDX_W'(s) == p_idx1_c[p]) begin
                        slot_r_v = act_sr0_c[p];
                        slot_d_v = act_sd0_c[p];
                    end
                end else if (act_wr_en_c[p] && (STACK_IDX_W'(s) == act_widx_c[p])) begin
                    slot_r_v = act_wreg_c[p];
                    slot_d_v = act_wdom_c[p];
                end
            end
            next_rat_c[s*6 +: 6] = slot_r_v;
            next_dom_c[s*2 +: 2] = slot_d_v;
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

    logic [3:0]                    loop_cur_bit_c;
    logic [15:0]                   loop_next_mask_c;
    logic                          loop_mask_done_c;
    logic                          loop_last_iter_c;

    assign loop_cur_bit_c   = ctz16_idx(loop_mask_q);
    assign loop_next_mask_c = loop_mask_q & (loop_mask_q - 16'd1);
    assign loop_mask_done_c = (loop_rem_q <= 6'd1) || (!loop_is_tile_q && (loop_next_mask_c == 16'd0));
    assign loop_last_iter_c = (loop_rem_q != 6'd0)
                              ? (loop_mask_done_c && !loop_wb_pend_q && !loop_ret_pend_q)
                              : (loop_wb_pend_q ? !loop_ret_pend_q : 1'b1);

    // v2.6 Multi-Function Call-Frame & Table Jump Micro-Sequencer Uop Generator (`cf_table_en_i`)
    // v2.7: Dual-issue (2 uops/beat when EMIT_W >= 2) for save/restore/arg-move/zero/epilogue loops.
    localparam bit WCF_DUAL_EN = (EMIT_W >= 2);
    logic [2:0]  wcf_uop_cls_c;
    logic [5:0]  wcf_uop_rd_c;
    logic [5:0]  wcf_uop_rs1_c;
    logic [5:0]  wcf_uop_rs2_c;
    logic [5:0]  wcf_uop_op_c;
    logic [2:0]  wcf_uop_msz_c;
    logic [2:0]  wcf_uop_aux_c;
    logic [63:0] wcf_uop_imm_c;
    logic        wcf_uop_uimm_c;
    logic        wcf_uop_linmem_c;
    logic        wcf_uop_f0_c;
    logic        wcf_uop_sa_c;
    logic        wcf_uop1_valid_c;
    logic [2:0]  wcf_uop1_cls_c;
    logic [5:0]  wcf_uop1_rd_c;
    logic [5:0]  wcf_uop1_rs1_c;
    logic [5:0]  wcf_uop1_rs2_c;
    logic [5:0]  wcf_uop1_op_c;
    logic [2:0]  wcf_uop1_msz_c;
    logic [2:0]  wcf_uop1_aux_c;
    logic [63:0] wcf_uop1_imm_c;
    logic        wcf_uop1_uimm_c;
    logic        wcf_uop1_sa_c;
    logic        wcf_done_c;
    logic        wcf_set_wait_c;
    logic [4:0]  wcall_top_idx_c;
    logic [41:0] wcall_top_entry_c;
    logic [5:0]  wcf_idx_p1_c;

    assign wcall_top_idx_c   = (wcall_sp_q != 6'd0) ? 5'(wcall_sp_q - 6'd1) : 5'd0;
    assign wcall_top_entry_c = wcall_stk_q[wcall_top_idx_c];
    assign wcf_idx_p1_c      = wcf_idx_q + 6'd1;

    always_comb begin : comb_wcf_seq
        logic [3:0] ret_top_idx_v;
        wcf_uop_cls_c    = UOP_ALU;
        wcf_uop_rd_c     = 6'd0;
        wcf_uop_rs1_c    = 6'd0;
        wcf_uop_rs2_c    = 6'd0;
        wcf_uop_op_c     = mosaic_pkg::ALU_ADD;
        wcf_uop_msz_c    = MSZ_8B;
        wcf_uop_aux_c    = 3'd0;
        wcf_uop_imm_c    = 64'd0;
        wcf_uop_uimm_c   = 1'b1;
        wcf_uop_linmem_c = 1'b0;
        wcf_uop_f0_c     = 1'b0;
        wcf_uop_sa_c     = 1'b0;
        wcf_uop1_valid_c = 1'b0;
        wcf_uop1_cls_c   = UOP_ALU;
        wcf_uop1_rd_c    = 6'd0;
        wcf_uop1_rs1_c   = 6'd0;
        wcf_uop1_rs2_c   = 6'd0;
        wcf_uop1_op_c    = mosaic_pkg::ALU_ADD;
        wcf_uop1_msz_c   = MSZ_8B;
        wcf_uop1_aux_c   = 3'd0;
        wcf_uop1_imm_c   = 64'd0;
        wcf_uop1_uimm_c  = 1'b1;
        wcf_uop1_sa_c    = 1'b0;
        wcf_done_c       = 1'b0;
        wcf_set_wait_c   = 1'b0;
        ret_top_idx_v    = wcall_top_entry_c[40:37];

        if (eff_wcf_active_c) begin
            case (wcf_kind_q)
                3'd4: begin
                    // Compact 4-uop UOC-cacheable table jump: clamp -> scale*4 -> LWU [x1 + linmem_base + tbl_off] -> JALR
                    case (wcf_phase_q)
                        3'd0: begin
                            wcf_uop_cls_c  = UOP_ALU;
                            wcf_uop_op_c   = mosaic_pkg::ALU_MINU;
                            wcf_uop_rd_c   = 6'd1;
                            wcf_uop_rs1_c  = wcf_ret_src_q;
                            wcf_uop_uimm_c = 1'b1;
                            wcf_uop_imm_c  = {52'd0, wcf_max_idx_q};
                        end
                        3'd1: begin
                            wcf_uop_cls_c  = UOP_ALU;
                            wcf_uop_op_c   = mosaic_pkg::ALU_SLL;
                            wcf_uop_rd_c   = 6'd1;
                            wcf_uop_rs1_c  = 6'd1;
                            wcf_uop_uimm_c = 1'b1;
                            wcf_uop_imm_c  = 64'd2;
                        end
                        3'd2: begin
                            wcf_uop_cls_c    = UOP_LOAD;
                            wcf_uop_msz_c    = MSZ_4B;
                            wcf_uop_f0_c     = 1'b1;
                            wcf_uop_linmem_c = 1'b1;
                            wcf_uop_rd_c     = 6'd1;
                            wcf_uop_rs1_c    = 6'd1;
                            wcf_uop_uimm_c   = 1'b1;
                            wcf_uop_imm_c    = linmem_base_q + {44'd0, wcf_tbl_off_q};
                        end
                        default: begin
                            wcf_uop_cls_c  = UOP_BRANCH;
                            wcf_uop_op_c   = 6'd5;
                            wcf_uop_aux_c  = 3'b001;
                            wcf_uop_rd_c   = 6'd0;
                            wcf_uop_rs1_c  = 6'd1;
                            wcf_uop_uimm_c = 1'b1;
                            wcf_uop_imm_c  = 64'd0;
                            wcf_done_c     = 1'b1;
                            wcf_set_wait_c = 1'b1;
                        end
                    endcase
                end

                3'd5: begin
                    // Function return / function-level end
                    if (wcf_top_exit_q) begin
                        case (wcf_phase_q)
                            3'd0: begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                                wcf_uop_rd_c   = 6'd24;
                                wcf_uop_rs1_c  = wcf_has_res_q ? wcf_ret_src_q : 6'd0;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd0;
                            end
                            3'd1: begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                                wcf_uop_rd_c   = 6'd10;
                                wcf_uop_rs1_c  = wcf_has_res_q ? 6'd24 : 6'd0;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd0;
                            end
                            default: begin
                                wcf_uop_cls_c  = UOP_SYSTEM;
                                wcf_uop_op_c   = 6'd0;
                                wcf_uop_uimm_c = 1'b0;
                                wcf_done_c     = 1'b1;
                                wcf_set_wait_c = 1'b1;
                            end
                        endcase
                    end else begin
                        case (wcf_phase_q)
                            3'd0: begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                                wcf_uop_rd_c   = 6'd7;
                                wcf_uop_rs1_c  = wcf_ret_src_q;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd0;
                                if (WCF_DUAL_EN) begin
                                    wcf_uop1_valid_c = 1'b1;
                                    wcf_uop1_cls_c   = UOP_ALU;
                                    wcf_uop1_op_c    = mosaic_pkg::ALU_ADD;
                                    wcf_uop1_rd_c    = 6'd3;
                                    wcf_uop1_rs1_c   = 6'd3;
                                    wcf_uop1_uimm_c  = 1'b1;
                                    wcf_uop1_imm_c   = -64'd512;
                                end
                            end
                            3'd1: begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                                wcf_uop_rd_c   = 6'd3;
                                wcf_uop_rs1_c  = 6'd3;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = -64'd512;
                            end
                            3'd2: begin
                                wcf_uop_cls_c  = UOP_LOAD;
                                wcf_uop_msz_c  = MSZ_8B;
                                wcf_uop_rd_c   = LOCAL_REG_BASE + wcf_idx_q;
                                wcf_uop_rs1_c  = 6'd3;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = {55'd0, wcf_idx_q, 3'b000};
                                if (WCF_DUAL_EN && (wcf_idx_p1_c < {1'b0, wcall_top_entry_c[36:32]})) begin
                                    wcf_uop1_valid_c = 1'b1;
                                    wcf_uop1_cls_c   = UOP_LOAD;
                                    wcf_uop1_msz_c   = MSZ_8B;
                                    wcf_uop1_rd_c    = LOCAL_REG_BASE + wcf_idx_p1_c;
                                    wcf_uop1_rs1_c   = 6'd3;
                                    wcf_uop1_uimm_c  = 1'b1;
                                    wcf_uop1_imm_c   = {55'd0, wcf_idx_p1_c, 3'b000};
                                end
                            end
                            3'd3: begin
                                wcf_uop_cls_c  = UOP_LOAD;
                                wcf_uop_msz_c  = MSZ_8B;
                                wcf_uop_rd_c   = temp_reg_id(wcf_idx_q[3:0]);
                                wcf_uop_rs1_c  = 6'd3;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd256 + {55'd0, wcf_idx_q, 3'b000};
                                if (WCF_DUAL_EN && (wcf_idx_p1_c < {2'b00, wcall_top_entry_c[40:37]})) begin
                                    wcf_uop1_valid_c = 1'b1;
                                    wcf_uop1_cls_c   = UOP_LOAD;
                                    wcf_uop1_msz_c   = MSZ_8B;
                                    wcf_uop1_rd_c    = temp_reg_id(wcf_idx_p1_c[3:0]);
                                    wcf_uop1_rs1_c   = 6'd3;
                                    wcf_uop1_uimm_c  = 1'b1;
                                    wcf_uop1_imm_c   = 64'd256 + {55'd0, wcf_idx_p1_c, 3'b000};
                                end
                            end
                            3'd4: begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                                wcf_uop_rd_c   = temp_reg_id(ret_top_idx_v);
                                wcf_uop_rs1_c  = 6'd7;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd0;
                                if (WCF_DUAL_EN) begin
                                    wcf_uop1_valid_c = 1'b1;
                                    wcf_uop1_cls_c   = UOP_BRANCH;
                                    wcf_uop1_op_c    = 6'd4;
                                    wcf_uop1_rd_c    = 6'd0;
                                    wcf_uop1_uimm_c  = 1'b1;
                                    wcf_uop1_imm_c   = cf_code_base_i + {32'd0, wcall_top_entry_c[31:0]};
                                    wcf_done_c       = 1'b1;
                                    wcf_set_wait_c   = 1'b1;
                                end
                            end
                            default: begin
                                wcf_uop_cls_c  = UOP_BRANCH;
                                wcf_uop_op_c   = 6'd4;
                                wcf_uop_rd_c   = 6'd0;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = cf_code_base_i + {32'd0, wcall_top_entry_c[31:0]};
                                wcf_done_c     = 1'b1;
                                wcf_set_wait_c = 1'b1;
                            end
                        endcase
                    end
                end

                default: begin
                    // Direct call (kind 6) and indirect call (kind 7)
                    case (wcf_phase_q)
                        3'd0: begin
                            // Indirect call only: compute table address & load target guest PC into x7
                            if (wcf_idx_q == 6'd0) begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD_UW;
                                wcf_uop_rd_c   = 6'd7;
                                wcf_uop_rs1_c  = wcf_ret_src_q;
                                wcf_uop_uimm_c = 1'b0;
                            end else if (wcf_idx_q == 6'd1) begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_SLL;
                                wcf_uop_rd_c   = 6'd7;
                                wcf_uop_rs1_c  = 6'd7;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd2;
                            end else if (wcf_idx_q == 6'd2) begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                                wcf_uop_rd_c   = 6'd7;
                                wcf_uop_rs1_c  = 6'd7;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = linmem_base_q + {44'd0, wcf_tbl_off_q};
                            end else begin
                                wcf_uop_cls_c  = UOP_LOAD;
                                wcf_uop_msz_c  = MSZ_4B;
                                wcf_uop_f0_c   = 1'b1;
                                wcf_uop_rd_c   = 6'd7;
                                wcf_uop_rs1_c  = 6'd7;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd0;
                            end
                        end
                        3'd1: begin
                            // Save caller locals x8..x8+save_regs-1
                            wcf_uop_cls_c  = UOP_STORE;
                            wcf_uop_msz_c  = MSZ_8B;
                            wcf_uop_rs1_c  = 6'd3;
                            wcf_uop_rs2_c  = LOCAL_REG_BASE + wcf_idx_q;
                            wcf_uop_uimm_c = 1'b1;
                            wcf_uop_imm_c  = {55'd0, wcf_idx_q, 3'b000};
                            wcf_uop_sa_c   = 1'b1;
                            if (WCF_DUAL_EN && (wcf_idx_p1_c < {1'b0, wcf_save_regs_q})) begin
                                wcf_uop1_valid_c = 1'b1;
                                wcf_uop1_cls_c   = UOP_STORE;
                                wcf_uop1_msz_c   = MSZ_8B;
                                wcf_uop1_rs1_c   = 6'd3;
                                wcf_uop1_rs2_c   = LOCAL_REG_BASE + wcf_idx_p1_c;
                                wcf_uop1_uimm_c  = 1'b1;
                                wcf_uop1_imm_c   = {55'd0, wcf_idx_p1_c, 3'b000};
                                wcf_uop1_sa_c    = 1'b1;
                            end
                        end
                        3'd2: begin
                            // Save caller live eval stack x24..x24+rem_sp-1
                            wcf_uop_cls_c  = UOP_STORE;
                            wcf_uop_msz_c  = MSZ_8B;
                            wcf_uop_rs1_c  = 6'd3;
                            wcf_uop_rs2_c  = temp_reg_id(wcf_idx_q[3:0]);
                            wcf_uop_uimm_c = 1'b1;
                            wcf_uop_imm_c  = 64'd256 + {55'd0, wcf_idx_q, 3'b000};
                            wcf_uop_sa_c   = 1'b1;
                            if (WCF_DUAL_EN && (wcf_idx_p1_c < {2'b00, wcf_rem_sp_q})) begin
                                wcf_uop1_valid_c = 1'b1;
                                wcf_uop1_cls_c   = UOP_STORE;
                                wcf_uop1_msz_c   = MSZ_8B;
                                wcf_uop1_rs1_c   = 6'd3;
                                wcf_uop1_rs2_c   = temp_reg_id(wcf_idx_p1_c[3:0]);
                                wcf_uop1_uimm_c  = 1'b1;
                                wcf_uop1_imm_c   = 64'd256 + {55'd0, wcf_idx_p1_c, 3'b000};
                                wcf_uop1_sa_c    = 1'b1;
                            end
                        end
                        3'd3: begin
                            // Move arguments from caller eval stack into callee L[0..n_params-1]
                            wcf_uop_cls_c  = UOP_ALU;
                            wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                            wcf_uop_rd_c   = LOCAL_REG_BASE + wcf_idx_q;
                            wcf_uop_rs1_c  = temp_reg_id(wcf_rem_sp_q + wcf_idx_q[3:0]);
                            wcf_uop_uimm_c = 1'b1;
                            wcf_uop_imm_c  = 64'd0;
                            if (WCF_DUAL_EN && (wcf_idx_p1_c < {2'b00, wcf_n_params_q}) &&
                                ((LOCAL_REG_BASE + wcf_idx_q) != temp_reg_id(wcf_rem_sp_q + wcf_idx_p1_c[3:0]))) begin
                                wcf_uop1_valid_c = 1'b1;
                                wcf_uop1_cls_c   = UOP_ALU;
                                wcf_uop1_op_c    = mosaic_pkg::ALU_ADD;
                                wcf_uop1_rd_c    = LOCAL_REG_BASE + wcf_idx_p1_c;
                                wcf_uop1_rs1_c   = temp_reg_id(wcf_rem_sp_q + wcf_idx_p1_c[3:0]);
                                wcf_uop1_uimm_c  = 1'b1;
                                wcf_uop1_imm_c   = 64'd0;
                            end
                        end
                        3'd4: begin
                            // Advance frame pointer x3 += 512 for callee frame
                            wcf_uop_cls_c  = UOP_ALU;
                            wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                            wcf_uop_rd_c   = 6'd3;
                            wcf_uop_rs1_c  = 6'd3;
                            wcf_uop_uimm_c = 1'b1;
                            wcf_uop_imm_c  = 64'd512;
                            if (WCF_DUAL_EN && ({2'b00, wcf_n_params_q} >= wcf_n_locals_q)) begin
                                wcf_uop1_valid_c = 1'b1;
                                wcf_uop1_cls_c   = UOP_BRANCH;
                                wcf_uop1_rd_c    = 6'd0;
                                wcf_uop1_uimm_c  = 1'b1;
                                wcf_done_c       = 1'b1;
                                wcf_set_wait_c   = 1'b1;
                                if (wcf_kind_q == 3'd6) begin
                                    wcf_uop1_op_c  = 6'd4;
                                    wcf_uop1_imm_c = wcf_tgt_pc_q;
                                end else begin
                                    wcf_uop1_op_c  = 6'd5;
                                    wcf_uop1_aux_c = 3'b001;
                                    wcf_uop1_rs1_c = 6'd7;
                                    wcf_uop1_imm_c = 64'd0;
                                end
                            end
                        end
                        3'd5: begin
                            // Zero-initialize non-param locals L[n_params .. n_locals-1]
                            if (wcf_idx_q < 6'd16) begin
                                wcf_uop_cls_c  = UOP_ALU;
                                wcf_uop_op_c   = mosaic_pkg::ALU_ADD;
                                wcf_uop_rd_c   = LOCAL_REG_BASE + wcf_idx_q;
                                wcf_uop_rs1_c  = 6'd0;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = 64'd0;
                            end else begin
                                wcf_uop_cls_c  = UOP_STORE;
                                wcf_uop_msz_c  = MSZ_8B;
                                wcf_uop_rs1_c  = 6'd3;
                                wcf_uop_rs2_c  = 6'd0;
                                wcf_uop_uimm_c = 1'b1;
                                wcf_uop_imm_c  = {55'd0, wcf_idx_q, 3'b000};
                                wcf_uop_sa_c   = 1'b1;
                            end
                            if (WCF_DUAL_EN && (wcf_idx_p1_c < wcf_n_locals_q)) begin
                                wcf_uop1_valid_c = 1'b1;
                                if (wcf_idx_p1_c < 6'd16) begin
                                    wcf_uop1_cls_c  = UOP_ALU;
                                    wcf_uop1_op_c   = mosaic_pkg::ALU_ADD;
                                    wcf_uop1_rd_c   = LOCAL_REG_BASE + wcf_idx_p1_c;
                                    wcf_uop1_rs1_c  = 6'd0;
                                    wcf_uop1_uimm_c = 1'b1;
                                    wcf_uop1_imm_c  = 64'd0;
                                end else begin
                                    wcf_uop1_cls_c  = UOP_STORE;
                                    wcf_uop1_msz_c  = MSZ_8B;
                                    wcf_uop1_rs1_c  = 6'd3;
                                    wcf_uop1_rs2_c  = 6'd0;
                                    wcf_uop1_uimm_c = 1'b1;
                                    wcf_uop1_imm_c  = {55'd0, wcf_idx_p1_c, 3'b000};
                                    wcf_uop1_sa_c   = 1'b1;
                                end
                            end
                        end
                        default: begin
                            // Jump to callee body PC
                            wcf_uop_cls_c  = UOP_BRANCH;
                            wcf_uop_rd_c   = 6'd0;
                            wcf_uop_uimm_c = 1'b1;
                            wcf_done_c     = 1'b1;
                            if (wcf_kind_q == 3'd6) begin
                                wcf_uop_op_c   = 6'd4;
                                wcf_uop_imm_c  = wcf_tgt_pc_q;
                                wcf_set_wait_c = 1'b1;
                            end else begin
                                wcf_uop_op_c   = 6'd5;
                                wcf_uop_aux_c  = 3'b001;
                                wcf_uop_rs1_c  = 6'd7;
                                wcf_uop_imm_c  = 64'd0;
                                wcf_set_wait_c = 1'b1;
                            end
                        end
                    endcase
                end
            endcase
        end
    end

    always_comb begin : comb_compact_map
        logic [3:0] pos_v;
        logic [1:0] m_v;

        slot_valid_c = {EMIT_W{1'b0}};
        slot_src_c   = '0;
        slot_sub_c   = '0;
        pos_v        = 4'd0;
        m_v          = LEMIT_NONE;

        if (eff_wcf_active_c && !native_bypass_c && !flush_i && !rollback_valid_i && !cfg_clear_all_i) begin
            slot_valid_c[0] = 1'b1;
            slot_sub_c[1:0] = 2'd0;
            if (WCF_DUAL_EN && wcf_uop1_valid_c) begin
                /* verilator lint_off SELRANGE */
                slot_valid_c[1] = 1'b1;
                slot_sub_c[3:2] = 2'd1;
                /* verilator lint_on SELRANGE */
            end
        end else if (canon_flush_req_c && !native_bypass_c && !flush_i && !rollback_valid_i && !cfg_clear_all_i) begin
            slot_valid_c[0] = 1'b1;
            slot_sub_c[1:0] = 2'd0;
        end else if (eff_loop_active_c && !native_bypass_c && !flush_i && !rollback_valid_i && !cfg_clear_all_i) begin
            slot_valid_c[0] = 1'b1;
            slot_sub_c[1:0] = 2'd1;
            if (loop_is_tile_q && (EMIT_W >= 2)) begin
                /* verilator lint_off SELRANGE */
                slot_valid_c[1] = 1'b1;
                slot_sub_c[3:2] = 2'd0;
                /* verilator lint_on SELRANGE */
            end
        end else begin
            for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                m_v   = l_emode_c[i*2 +: 2];
                pos_v = p_lane_slot_pos_c[i];
                if (m_v == LEMIT_ONE) begin
                    for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                        if (pos_v == 4'(k)) begin
                            slot_valid_c[k]                        = 1'b1;
                            slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                            slot_sub_c[k*2 +: 2]                   = 2'd0;
                        end
                    end
                end else if (m_v == LEMIT_COW2) begin
                    for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                        if (pos_v == 4'(k)) begin
                            slot_valid_c[k]                        = 1'b1;
                            slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                            slot_sub_c[k*2 +: 2]                   = 2'd1; // Uop 0
                        end else if ((pos_v + 4'd1) == 4'(k)) begin
                            slot_valid_c[k]                        = 1'b1;
                            slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                            slot_sub_c[k*2 +: 2]                   = 2'd0; // Uop 1
                        end
                    end
                end else if (m_v == LEMIT_ZIC3) begin
                    if (l_it4_c[i]) begin
                        /* verilator lint_off SELRANGE */
                        if (EMIT_W == 2) begin
                            slot_valid_c[0]                        = 1'b1;
                            slot_src_c[0 +: SLOT_IDX_W]            = SLOT_IDX_W'(i);
                            slot_sub_c[1:0]                        = eff_zic3_beat1_c ? 2'd2 : 2'd0;
                            slot_valid_c[1]                        = 1'b1;
                            slot_src_c[SLOT_IDX_W +: SLOT_IDX_W]   = SLOT_IDX_W'(i);
                            slot_sub_c[3:2]                        = eff_zic3_beat1_c ? 2'd3 : 2'd1;
                        end else if (EMIT_W >= 4) begin
                            for (int unsigned k = 0; k < 4; k = k + 1) begin
                                slot_valid_c[k]                        = 1'b1;
                                slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                                slot_sub_c[k*2 +: 2]                   = 2'(k);
                            end
                        end
                        /* verilator lint_on SELRANGE */
                    end else if ((EMIT_W == 2) && (pos_v == 4'd0)) begin
                        /* verilator lint_off SELRANGE */
                        if (!eff_zic3_beat1_c) begin
                            slot_valid_c[0]                        = 1'b1;
                            slot_src_c[0 +: SLOT_IDX_W]            = SLOT_IDX_W'(i);
                            slot_sub_c[1:0]                        = 2'd1;
                            slot_valid_c[1]                        = 1'b1;
                            slot_src_c[SLOT_IDX_W +: SLOT_IDX_W]   = SLOT_IDX_W'(i);
                            slot_sub_c[3:2]                        = 2'd2;
                        end else begin
                            slot_valid_c[0]                        = 1'b1;
                            slot_src_c[0 +: SLOT_IDX_W]            = SLOT_IDX_W'(i);
                            slot_sub_c[1:0]                        = 2'd3;
                        end
                        /* verilator lint_on SELRANGE */
                    end else begin
                        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
                            if (pos_v == 4'(k)) begin
                                slot_valid_c[k]                        = 1'b1;
                                slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                                slot_sub_c[k*2 +: 2]                   = 2'd1; // czero.eqz
                            end else if ((pos_v + 4'd1) == 4'(k)) begin
                                slot_valid_c[k]                        = 1'b1;
                                slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                                slot_sub_c[k*2 +: 2]                   = 2'd2; // czero.nez
                            end else if ((pos_v + 4'd2) == 4'(k)) begin
                                slot_valid_c[k]                        = 1'b1;
                                slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W] = SLOT_IDX_W'(i);
                                slot_sub_c[k*2 +: 2]                   = 2'd3; // or
                            end
                        end
                    end
                end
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
        logic [3:0]            glen_c;
        logic [7:0]            vhint_c;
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
        logic                  pimm_c;
        logic                  pzext_c;
        logic                  sh32_c;
        logic                  shic_c;
        logic                  vfill_c;
        logic                  vspill_c;
        logic                  fexit2_c;
        logic                  it4_c;
        logic [63:0]           f1_val_c;
        logic [63:0]           aux_imm_c;

        assign s_c   = slot_src_c[k*SLOT_IDX_W +: SLOT_IDX_W];
        assign sub_c = slot_sub_c[k*2 +: 2];

        always_comb begin : comb_slot_mux
            em_c      = LEMIT_NONE;
            cls_c     = UOP_ALU;
            dom_c     = DOM_INT;
            rd_c      = 6'd0;
            rs1_c     = 6'd0;
            rs2_c     = 6'd0;
            rs3_c     = 6'd0;
            op_c      = 6'd0;
            tmp0_c    = 6'd0;
            tmp1_c    = 6'd0;
            msz_c     = MSZ_4B;
            aux_c     = 3'd0;
            pc_c      = 64'd0;
            glen_c    = 4'd4;
            vhint_c   = 8'd0;
            imm_c     = 64'd0;
            uimm_c    = 1'b0;
            amo_c     = 1'b0;
            aq_c      = 1'b0;
            rl_c      = 1'b0;
            ztso_c    = 1'b0;
            mmio_c    = 1'b0;
            linm_c    = 1'b0;
            bok_c     = 1'b0;
            ext_c     = 1'b0;
            waux_c    = 1'b0;
            raux_c    = 1'b0;
            f0_c      = 1'b0;
            f1_c      = 1'b0;
            mf_c      = 1'b0;
            ml_c      = 1'b0;
            sa_c      = 1'b0;
            pimm_c    = 1'b0;
            pzext_c   = 1'b0;
            sh32_c    = 1'b0;
            shic_c    = 1'b0;
            vfill_c   = 1'b0;
            vspill_c  = 1'b0;
            fexit2_c  = 1'b0;
            it4_c     = 1'b0;
            f1_val_c  = 64'd0;
            aux_imm_c = 64'd0;

            if (eff_wcf_active_c) begin
                pc_c   = wcf_pc_q;
                glen_c = wcf_glen_q;
                dom_c  = DOM_INT;
                if (WCF_DUAL_EN && (k == 1)) begin
                    cls_c  = wcf_uop1_cls_c;
                    rd_c   = wcf_uop1_rd_c;
                    rs1_c  = wcf_uop1_rs1_c;
                    rs2_c  = wcf_uop1_rs2_c;
                    op_c   = wcf_uop1_op_c;
                    msz_c  = wcf_uop1_msz_c;
                    aux_c  = wcf_uop1_aux_c;
                    imm_c  = wcf_uop1_imm_c;
                    uimm_c = wcf_uop1_uimm_c;
                    linm_c = 1'b0;
                    bok_c  = 1'b0;
                    f0_c   = 1'b0;
                    mf_c   = 1'b1;
                    ml_c   = 1'b1;
                    sa_c   = wcf_uop1_sa_c;
                end else begin
                    cls_c  = wcf_uop_cls_c;
                    rd_c   = wcf_uop_rd_c;
                    rs1_c  = wcf_uop_rs1_c;
                    rs2_c  = wcf_uop_rs2_c;
                    op_c   = wcf_uop_op_c;
                    msz_c  = wcf_uop_msz_c;
                    aux_c  = wcf_uop_aux_c;
                    imm_c  = wcf_uop_imm_c;
                    uimm_c = wcf_uop_uimm_c;
                    linm_c = wcf_uop_linmem_c;
                    bok_c  = wcf_uop_linmem_c;
                    f0_c   = wcf_uop_f0_c;
                    mf_c   = (wcf_kind_q == 3'd4) ? ((wcf_phase_q == 3'd0) ? !macro_open_q : 1'b0) : 1'b1;
                    ml_c   = (wcf_kind_q == 3'd4) ? wcf_done_c : 1'b1;
                    sa_c   = wcf_uop_sa_c;
                end
            end else if (canon_flush_req_c) begin
                pc_c   = s1_pc_w[0 +: 64];
                glen_c = s1_len_w[0 +: 4];
                cls_c  = UOP_ALU;
                dom_c  = DOM_INT;
                rd_c   = temp_reg_id(canon_slot_c);
                rs1_c  = canon_src_reg_c;
                rs2_c  = 6'd0;
                op_c   = mosaic_pkg::ALU_ADD;
                uimm_c = 1'b1;
                imm_c  = 64'd0;
                mf_c   = !macro_open_q;
                ml_c   = canon_close_macro_c;
            end else if (eff_loop_active_c) begin
                pc_c   = loop_pc_q;
                glen_c = loop_glen_q;
                if (!loop_is_tile_q) begin
                    if (loop_rem_q != 6'd0) begin
                        cls_c  = loop_is_store_q ? UOP_STORE : UOP_LOAD;
                        dom_c  = DOM_INT;
                        rd_c   = loop_is_store_q
                                 ? 6'd0
                                 : (loop_v26_q
                                    ? ((loop_cur_bit_c == 4'd15) ? 6'd30 : map_direct_reg({2'b00, loop_cur_bit_c}, 1'b0))
                                    : (LOCAL_REG_BASE + {2'b00, loop_cur_bit_c}));
                        rs1_c  = loop_base_reg_q;
                        rs2_c  = loop_is_store_q
                                 ? (loop_v26_q
                                    ? map_direct_reg({2'b00, loop_cur_bit_c}, 1'b0)
                                    : (LOCAL_REG_BASE + {2'b00, loop_cur_bit_c}))
                                 : 6'd0;
                        msz_c  = loop_msz_q;
                        f0_c   = loop_v26_q && loop_zext_ld_q && !loop_is_store_q;
                        uimm_c = 1'b1;
                        imm_c  = (loop_v26_q ? {{56{loop_base_off_q[7]}}, loop_base_off_q} : 64'd0) +
                                 ((loop_msz_q == MSZ_8B) ? {55'd0, loop_idx_q, 3'b000} : {56'd0, loop_idx_q, 2'b00});
                        mf_c   = (loop_is_store_q || loop_v26_q) ? 1'b1 : 1'b0;
                        ml_c   = (loop_is_store_q || loop_v26_q) ? 1'b1 : loop_last_iter_c;
                        sa_c   = loop_is_store_q;
                    end else if (loop_wb_pend_q) begin
                        cls_c  = UOP_ALU;
                        dom_c  = DOM_INT;
                        op_c   = mosaic_pkg::ALU_ADD;
                        rd_c   = loop_base_reg_q;
                        rs1_c  = loop_base_reg_q;
                        uimm_c = 1'b1;
                        imm_c  = {{56{loop_wb_delta_q[7]}}, loop_wb_delta_q};
                        mf_c   = 1'b1;
                        ml_c   = 1'b1;
                    end else begin
                        cls_c  = UOP_BRANCH;
                        dom_c  = DOM_INT;
                        op_c   = 6'd5;
                        aux_c  = 3'd0;
                        rd_c   = 6'd0;
                        rs1_c  = 6'd30;
                        uimm_c = 1'b1;
                        imm_c  = 64'd0;
                        f1_c   = 1'b1;
                        mf_c   = 1'b1;
                        ml_c   = 1'b1;
                    end
                end else begin
                    cls_c  = UOP_VEC;
                    dom_c  = DOM_VEC;
                    msz_c  = MSZ_4B;
                    f0_c   = vec_vlen256_en_i;
                    f1_c   = vec_vlen256_en_i;
                    if (k == 0) begin
                        op_c   = 6'd29; // unit-stride vector load from Tile-L0
                        rd_c   = TEMP_ACC_REG;
                        rs1_c  = loop_base_reg_q;
                        uimm_c = 1'b1;
                        imm_c  = vec_vlen256_en_i ? {53'd0, loop_idx_q, 5'b00000} : {54'd0, loop_idx_q, 4'b0000};
                        mf_c   = 1'b0;
                        ml_c   = 1'b0;
                    end else begin
                        op_c   = ((loop_msz_q == 3'd0) || (loop_msz_q == 3'd7))
                                 ? 6'd1 : {3'd0, loop_msz_q};
                        rd_c   = loop_vd_reg_q;
                        rs1_c  = loop_vd_reg_q;
                        rs2_c  = TEMP_ACC_REG;
                        uimm_c = 1'b0;
                        imm_c  = 64'd0;
                        mf_c   = 1'b0;
                        ml_c   = loop_last_iter_c;
                    end
                end
            end else begin
                for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                    if (s_c == SLOT_IDX_W'(i)) begin
                        em_c      = l_emode_c[i*2 +: 2];
                        cls_c     = l_cls_c[i*3 +: 3];
                        dom_c     = l_dom_c[i*2 +: 2];
                        rd_c      = l_rd_c[i*6 +: 6];
                        rs1_c     = l_rs1_c[i*6 +: 6];
                        rs2_c     = l_rs2_c[i*6 +: 6];
                        rs3_c     = l_rs3_c[i*6 +: 6];
                        op_c      = l_op_c[i*6 +: 6];
                        tmp0_c    = l_tmp0_c[i*6 +: 6];
                        tmp1_c    = l_tmp1_c[i*6 +: 6];
                        msz_c     = l_msz_c[i*3 +: 3];
                        aux_c     = l_aux_c[i*3 +: 3];
                        pc_c      = s1_pc_w[i*64 +: 64];
                        glen_c    = s1_len_w[i*4 +: 4];
                        vhint_c   = s1_vhint_w[i*8 +: 8];
                        sh32_c    = l_lane_sh32_c[i];
                        shic_c    = l_shape_ic2_c[i];
                        vfill_c   = l_vreg_fill2_c[i];
                        vspill_c  = l_vreg_spill2_c[i];
                        fexit2_c  = l_func_exit2_c[i];
                        it4_c     = l_it4_c[i];
                        f1_val_c  = s1_f1_w[i*64 +: 64];
                        aux_imm_c = l_aux_imm_c[i*64 +: 64];
                        imm_c     = ((em_c == LEMIT_ONE) && (vfill_c || vspill_c)) ? aux_imm_c
                                  : (sh32_c ? 64'd32
                                  : (l_imm_zero_c[i] ? 64'd0
                                  : ((i > 0 && l_imm_prev_c[i]) ? s1_f0_w[((i > 0) ? (i - 1) : 0)*64 +: 64]
                                                                : p_lane_imm_w[i*64 +: 64])));
                        uimm_c    = l_use_imm_c[i];
                        amo_c     = l_is_amo_c[i];
                        aq_c      = l_amo_aq_c[i];
                        rl_c      = l_amo_rl_c[i];
                        ztso_c    = l_ztso_c[i];
                        mmio_c    = l_is_mmio_c[i];
                        linm_c    = l_is_linmem_c[i];
                        bok_c     = l_bounds_ok_c[i];
                        ext_c     = l_is_ext_alu_c[i];
                        waux_c    = l_wr_aux6_c[i];
                        raux_c    = l_rd_aux6_c[i];
                        f0_c      = l_op_flag0_c[i];
                        f1_c      = l_op_flag1_c[i];
                        mf_c      = l_mfirst_c[i];
                        ml_c      = l_mlast_c[i];
                        sa_c      = l_st_auth_c[i];
                        pimm_c    = l_pair_imm_c[i];
                        pzext_c   = l_post_zext_c[i];
                    end
                end

                // Refine multi-uop internal expansions (CoW2 / PairImm2 / PostZext2 / ShapeIC2 / VReg2 / LoopTile0 / Zicond3 / IT4)
                if (em_c == LEMIT_COW2) begin
                    if (fexit2_c) begin
                        if (sub_c == 2'd1) begin
                            // Uop 0 of function-scope exit: move top-of-stack return value into canonical x24
                            mf_c = 1'b1;
                            ml_c = 1'b1;
                        end else begin
                            // Uop 1 of function-scope exit: clean host ECALL / VM-Exit
                            cls_c  = UOP_SYSTEM;
                            dom_c  = DOM_INT;
                            op_c   = 6'd0;
                            rd_c   = 6'd0;
                            rs1_c  = 6'd0;
                            rs2_c  = 6'd0;
                            rs3_c  = 6'd0;
                            uimm_c = 1'b0;
                            imm_c  = 64'd0;
                            mf_c   = 1'b1;
                            ml_c   = 1'b1;
                        end
                    end else if (shic_c) begin
                        if (sub_c == 2'd1) begin
                            // Uop 0 of shape_ic_guard: 64b Tile-L0 load [rs1 + shape_off] -> x25
                            cls_c  = UOP_LOAD;
                            dom_c  = DOM_INT;
                            op_c   = 6'd0;
                            msz_c  = MSZ_8B;
                            rd_c   = SHAPE_IC_REG;
                            rs2_c  = 6'd0;
                            rs3_c  = 6'd0;
                            uimm_c = 1'b1;
                            imm_c  = {58'd0, aux_imm_c[53:48]};
                            ext_c  = 1'b0;
                            f0_c   = 1'b0;
                            f1_c   = 1'b0;
                            ml_c   = 1'b0;
                            sa_c   = 1'b0;
                        end else begin
                            // Uop 1 of shape_ic_guard: tag_guard_eq on x25 with expect_shape & deopt_id
                            cls_c  = UOP_ALU;
                            dom_c  = DOM_INT;
                            op_c   = OMNI_OP_GUARD;
                            rd_c   = 6'd0;
                            rs1_c  = SHAPE_IC_REG;
                            rs2_c  = 6'd0;
                            rs3_c  = 6'd0;
                            uimm_c = 1'b1;
                            imm_c  = {16'd0, aux_imm_c[47:0]};
                            ext_c  = 1'b1;
                            mf_c   = 1'b0;
                        end
                    end else if (aux_imm_c[63] && !vfill_c && !vspill_c) begin
                        // Iteration 0 of loop_tile_mac: {Tile-L0 VecLoad, VLEN=256 VecMAC}
                        cls_c = UOP_VEC;
                        dom_c = DOM_VEC;
                        msz_c = MSZ_4B;
                        if (sub_c == 2'd1) begin
                            op_c   = 6'd29;
                            rd_c   = TEMP_ACC_REG;
                            rs2_c  = 6'd0;
                            uimm_c = 1'b1;
                            imm_c  = 64'd0;
                            ml_c   = 1'b0;
                        end else begin
                            rs1_c  = rd_c;
                            rs2_c  = TEMP_ACC_REG;
                            uimm_c = 1'b0;
                            imm_c  = 64'd0;
                            mf_c   = 1'b0;
                        end
                    end else if (vfill_c) begin
                        if (sub_c == 2'd1) begin
                            // Uop 0: fill v16..255 from Tile-L0 into x24
                            cls_c  = UOP_LOAD;
                            dom_c  = DOM_INT;
                            op_c   = 6'd0;
                            msz_c  = MSZ_8B;
                            rd_c   = TEMP_ACC_REG;
                            rs1_c  = 6'd0;
                            rs2_c  = 6'd0;
                            rs3_c  = 6'd0;
                            uimm_c = 1'b1;
                            imm_c  = aux_imm_c;
                            ext_c  = 1'b0;
                            waux_c = 1'b0;
                            raux_c = 1'b0;
                            f0_c   = 1'b0;
                            f1_c   = 1'b0;
                            ml_c   = 1'b0;
                        end else begin
                            mf_c   = 1'b0;
                        end
                    end else if (vspill_c) begin
                        if (sub_c == 2'd1) begin
                            // Uop 0: compute into x24
                            rd_c   = TEMP_ACC_REG;
                            ml_c   = 1'b0;
                        end else begin
                            // Uop 1: spill x24 to Tile-L0 v16..255 slot
                            cls_c  = UOP_STORE;
                            dom_c  = DOM_INT;
                            op_c   = 6'd0;
                            msz_c  = MSZ_8B;
                            rd_c   = 6'd0;
                            rs1_c  = 6'd0;
                            rs2_c  = TEMP_ACC_REG;
                            rs3_c  = 6'd0;
                            uimm_c = 1'b1;
                            imm_c  = aux_imm_c;
                            ext_c  = 1'b0;
                            waux_c = 1'b0;
                            raux_c = 1'b0;
                            f0_c   = 1'b0;
                            f1_c   = 1'b0;
                            mf_c   = 1'b0;
                            sa_c   = ml_c;
                        end
                    end else if (pimm_c) begin
                        if (sub_c == 2'd1) begin
                            // Uop 0 of 128b pair push: lo64 -> rd_c
                            ml_c = 1'b0;
                        end else begin
                            // Uop 1 of 128b pair push: hi64 -> tmp0_c (rd_c ^ 8)
                            rd_c  = tmp0_c;
                            imm_c = f1_val_c;
                            mf_c  = 1'b0;
                        end
                    end else if (pzext_c) begin
                        if (sub_c == 2'd1) begin
                            // Uop 0: primary 32b / leading-zero op (writes rd_c & optional aux6)
                            ml_c = 1'b0;
                        end else begin
                            // Uop 1: generic 32b zero-extend (add.uw rd, rd, x0) or MSB-index invert (xor 31/63)
                            cls_c  = UOP_ALU;
                            dom_c  = DOM_INT;
                            rs1_c  = rd_c;
                            rs2_c  = 6'd0;
                            rs3_c  = 6'd0;
                            waux_c = 1'b0;
                            raux_c = 1'b0;
                            mf_c   = 1'b0;
                            if (aux_c == 3'd1) begin
                                imm_c  = (op_c == mosaic_pkg::ALU_CLZW) ? 64'd31 : 64'd63;
                                op_c   = mosaic_pkg::ALU_XOR;
                                uimm_c = 1'b1;
                            end else begin
                                op_c   = mosaic_pkg::ALU_ADD_UW;
                                uimm_c = 1'b0;
                                imm_c  = 64'd0;
                            end
                        end
                    end else begin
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
                    end
                end else if (em_c == LEMIT_ZIC3) begin
                    if (it4_c) begin
                        // P3 4-uop predicated ALU via native Zicond (`sub_c == 0..3`)
                        if (sub_c == 2'd0) begin
                            rd_c   = 6'd28;
                            waux_c = 1'b0;
                            raux_c = 1'b0;
                            ml_c   = 1'b0;
                        end else if (sub_c == 2'd1) begin
                            cls_c  = UOP_ALU;
                            dom_c  = DOM_INT;
                            op_c   = aux_c[0] ? mosaic_pkg::ALU_CZERO_NEZ : mosaic_pkg::ALU_CZERO_EQZ;
                            rd_c   = 6'd29;
                            rs1_c  = 6'd28;
                            rs2_c  = 6'd0;
                            rs3_c  = 6'd0;
                            imm_c  = 64'd0;
                            uimm_c = 1'b0;
                            ext_c  = 1'b0;
                            waux_c = 1'b0;
                            raux_c = 1'b1;
                            mf_c   = 1'b0;
                            ml_c   = 1'b0;
                        end else if (sub_c == 2'd2) begin
                            cls_c  = UOP_ALU;
                            dom_c  = DOM_INT;
                            op_c   = aux_c[0] ? mosaic_pkg::ALU_CZERO_EQZ : mosaic_pkg::ALU_CZERO_NEZ;
                            rd_c   = 6'd30;
                            rs1_c  = rd_c;
                            rs1_c  = l_rd_c[s_c*6 +: 6];
                            rs2_c  = 6'd0;
                            rs3_c  = 6'd0;
                            imm_c  = 64'd0;
                            uimm_c = 1'b0;
                            ext_c  = 1'b0;
                            waux_c = 1'b0;
                            raux_c = 1'b1;
                            mf_c   = 1'b0;
                            ml_c   = 1'b0;
                        end else begin
                            cls_c  = UOP_ALU;
                            dom_c  = DOM_INT;
                            op_c   = mosaic_pkg::ALU_OR;
                            rs1_c  = 6'd29;
                            rs2_c  = 6'd30;
                            rs3_c  = 6'd0;
                            imm_c  = 64'd0;
                            uimm_c = 1'b0;
                            ext_c  = 1'b0;
                            waux_c = 1'b0;
                            raux_c = 1'b0;
                            mf_c   = 1'b0;
                        end
                    end else begin
                        cls_c  = UOP_ALU;
                        dom_c  = DOM_INT;
                        imm_c  = 64'd0;
                        uimm_c = 1'b0;
                        ext_c  = 1'b0;
                        if (raux_c) begin
                            if (sub_c == 2'd1) begin
                                // Uop 0: select rs1 when aux6[3] matches !aux_c[0]
                                op_c   = aux_c[0] ? mosaic_pkg::ALU_CZERO_EQZ : mosaic_pkg::ALU_CZERO_NEZ;
                                rd_c   = tmp0_c;
                                rs2_c  = 6'd0;
                                rs3_c  = 6'd0;
                                raux_c = 1'b1;
                                ml_c   = 1'b0;
                            end else if (sub_c == 2'd2) begin
                                // Uop 1: select rs2 when aux6[3] matches aux_c[0]
                                op_c   = aux_c[0] ? mosaic_pkg::ALU_CZERO_NEZ : mosaic_pkg::ALU_CZERO_EQZ;
                                rd_c   = tmp1_c;
                                rs1_c  = rs2_c;
                                rs2_c  = 6'd0;
                                rs3_c  = 6'd0;
                                raux_c = 1'b1;
                                mf_c   = 1'b0;
                                ml_c   = 1'b0;
                            end else begin
                                // Uop 2: combine disjoint conditional arms into rd
                                op_c   = mosaic_pkg::ALU_OR;
                                rs1_c  = tmp0_c;
                                rs2_c  = tmp1_c;
                                rs3_c  = 6'd0;
                                raux_c = 1'b0;
                                mf_c   = 1'b0;
                            end
                        end else if (sub_c == 2'd1) begin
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
            end
        end

        assign emit_valid_o[k]          = slot_valid_c[k];
        assign emit_is_guard_o[k]       = slot_valid_c[k] && eff_omni_tpl_en_c && !cf_table_en_i && (cls_c == UOP_ALU) && ext_c && uimm_c && (op_c == OMNI_OP_GUARD);
        assign emit_is_fold_csum_o[k]   = slot_valid_c[k] && eff_omni_tpl_en_c && !cf_table_en_i && (cls_c == UOP_ALU) && ext_c && uimm_c && f1_c && (op_c == OMNI_OP_FOLD_CSUM);
        assign emit_class_o[k*3 +: 3]   = slot_valid_c[k] ? cls_c  : UOP_ALU;
        assign emit_domain_o[k*2 +: 2]  = slot_valid_c[k] ? dom_c  : DOM_INT;
        assign emit_rd_o[k*6 +: 6]      = slot_valid_c[k] ? rd_c   : 6'd0;
        assign emit_rs1_o[k*6 +: 6]     = slot_valid_c[k] ? rs1_c  : 6'd0;
        assign emit_rs2_o[k*6 +: 6]     = slot_valid_c[k] ? rs2_c  : 6'd0;
        assign emit_rs3_o[k*6 +: 6]     = slot_valid_c[k] ? rs3_c  : 6'd0;
        // Bulk 64b imm/pc are qualified by emit_valid_o[k] (removes 512 loads from trap_any_c!);
        // on 0-uop folded steps (e.g. leading TPL_PUSH_LOCAL), lane 0 exposes s1_pc_w[0] for UOC start-PC tracking.
        assign emit_imm_o[k*64 +: 64]   = imm_c;
        assign emit_pc_o[k*64 +: 64]    = ((k == 0) && !slot_valid_c[0] && !eff_loop_active_c && !eff_wcf_active_c && (|p_lane_en_c))
                                          ? (p_lane_en_c[0] ? s1_pc_w[0 +: 64] : s1_pc_w[((EMIT_W > 1) ? 64 : 0) +: 64])
                                          : pc_c;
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
        assign out_guest_len_w[k*4 +: 4] = slot_valid_c[k] ? glen_c : 4'd0;
        assign out_sys_int_w[k]          = slot_valid_c[k] && (cls_c == UOP_SYSTEM);
        assign out_vec_hint_w[k*8 +: 8]  = slot_valid_c[k] ? vhint_c : 8'd0;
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

    // Wave 18B O1 + Wave 25 Perf: Live & next-cycle Stack-RAT canonical status
    always_comb begin : comb_canon_rat_check
        logic ok_v;
        logic nxt_ok_v;
        ok_v     = 1'b1;
        nxt_ok_v = 1'b1;
        if (stack_rat_en_i) begin
            for (int unsigned s = 0; s < STACK_DEPTH; s = s + 1) begin
                if ((SP_W'(s) < sp_depth_q) &&
                    ((stack_rat_q[s*6 +: 6] != temp_reg_id(4'(s))) ||
                     (stack_dom_q[s*2 +: 2] != DOM_INT))) begin
                    ok_v = 1'b0;
                end
                if ((SP_W'(s) < next_sp_c) &&
                    ((next_rat_c[s*6 +: 6] != temp_reg_id(4'(s))) ||
                     (next_dom_c[s*2 +: 2] != DOM_INT))) begin
                    nxt_ok_v = 1'b0;
                end
            end
        end
        stack_rat_canonical_o = ok_v;
        next_rat_canon_c      = nxt_ok_v;
    end

    // Carry-select 32-bit telemetry counter pre-incrementers (removes 28b carry chain off critical path!)
    logic [27:0] guest_ctr_hi_inc_c;
    logic [27:0] emit_ctr_hi_inc_c;
    logic [27:0] fold_ctr_hi_inc_c;
    logic [4:0]  guest_ctr_lo_sum_c;
    logic [4:0]  emit_ctr_lo_sum_c;
    logic [4:0]  fold_ctr_lo_sum_c;

    assign guest_ctr_hi_inc_c = guest_op_ctr_q[31:4] + 28'd1;
    assign emit_ctr_hi_inc_c  = emit_uop_ctr_q[31:4] + 28'd1;
    assign fold_ctr_hi_inc_c  = fold_ctr_q[31:4]     + 28'd1;
    assign guest_ctr_lo_sum_c = {1'b0, guest_op_ctr_q[3:0]} + {2'b00, guest_ops_c};
    assign emit_ctr_lo_sum_c  = {1'b0, emit_uop_ctr_q[3:0]} + {2'b00, emitted_uops_c};
    assign fold_ctr_lo_sum_c  = {1'b0, fold_ctr_q[3:0]}     + {1'b0,  folds_c};

    // -------------------------------------------------------------------------
    // Sequential control, packed Stack-RAT, O(1) checkpoint/rollback & bounds
    // -------------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    logic [SP_W+3:0] sp_ext_pad_c;
    /* verilator lint_on UNUSEDSIGNAL */
    assign sp_ext_pad_c = {4'd0, sp_ext_wdata_i};

    always_ff @(posedge clk_i) begin : ff_ctrl_state
        if (!rst_n_i) begin
            for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                b_tpl_valid_q[bi] <= {TPL_DEPTH{1'b0}};
            end
            linmem_en_q      <= 1'b0;
            linmem_base_q    <= 64'd0;
            linmem_limit_q   <= 64'd0;
            s1_valid_q       <= {EMIT_W{1'b0}};
            s1_tpl_ok_q      <= {EMIT_W{1'b0}};
            macro_open_q     <= 1'b0;
            zic3_beat1_q     <= 1'b0;
            loop_active_q    <= 1'b0;
            loop_is_tile_q   <= 1'b0;
            loop_is_store_q  <= 1'b0;
            loop_v26_q       <= 1'b0;
            loop_wb_pend_q   <= 1'b0;
            loop_ret_pend_q  <= 1'b0;
            loop_zext_ld_q   <= 1'b0;
            loop_base_off_q  <= 8'sd0;
            loop_wb_delta_q  <= 8'sd0;
            loop_mask_q      <= 16'd0;
            loop_rem_q       <= 6'd0;
            loop_idx_q       <= 6'd0;
            loop_base_reg_q  <= 6'd0;
            loop_vd_reg_q    <= 6'd0;
            loop_msz_q       <= MSZ_4B;
            loop_pc_q        <= 64'd0;
            loop_glen_q      <= 4'd4;

            wcf_active_q     <= 1'b0;
            wcf_wait_redir_q <= 1'b0;
            wcf_top_exit_q   <= 1'b0;
            wcf_kind_q       <= 3'd0;
            wcf_phase_q      <= 3'd0;
            wcf_idx_q        <= 6'd0;
            wcf_pc_q         <= 64'd0;
            wcf_glen_q       <= 4'd4;
            wcf_tgt_pc_q     <= 64'd0;
            wcf_max_idx_q    <= 12'd0;
            wcf_tbl_off_q    <= 20'd0;
            wcf_n_params_q   <= 4'd0;
            wcf_n_locals_q   <= 6'd0;
            wcf_save_regs_q  <= 5'd0;
            wcf_rem_sp_q     <= 4'd0;
            wcf_has_res_q    <= 1'b0;
            wcf_ret_src_q    <= 6'd0;
            wcall_sp_q       <= 6'd0;

            sp_depth_q       <= '0;
            temp_alloc_ptr_q <= 4'd0;
            stack_rat_q      <= '0;
            stack_dom_q      <= '0;
            nc_uop_cnt_q     <= 2'd0;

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
        end else if (cold_en_i) begin
            if (cfg_clear_all_i) begin
                for (int unsigned bi = 0; bi < NBANKS; bi = bi + 1) begin
                    b_tpl_valid_q[bi] <= {TPL_DEPTH{1'b0}};
                end
                linmem_en_q  <= 1'b0;
                ckpt_valid_q <= {CKPT_N{1'b0}};
            end else begin
                if (cfg_stage_scrub_i) begin
                    b_tpl_valid_q[cfg_b_c] <= {TPL_DEPTH{1'b0}};
                end
                if (cfg_tpl_we_i) begin
                    b_tpl_valid_q[cfg_b_c][cfg_tpl_idx_i] <= 1'b1;
                end
            end

            if (linmem_cfg_we_i && !cfg_clear_all_i) begin
                linmem_en_q    <= linmem_cfg_en_i;
                linmem_base_q  <= linmem_base_i;
                linmem_limit_q <= linmem_limit_i;
            end

            if (native_bypass_c || cfg_clear_all_i) begin
                wcall_sp_q <= 6'd0;
            end

            if (native_bypass_c || flush_i || rollback_valid_i || cfg_clear_all_i) begin
                s1_valid_q       <= {EMIT_W{1'b0}};
                s1_tpl_ok_q      <= {EMIT_W{1'b0}};
                zic3_beat1_q     <= 1'b0;
                loop_active_q    <= 1'b0;
                loop_wb_pend_q   <= 1'b0;
                loop_ret_pend_q  <= 1'b0;
                wcf_active_q     <= 1'b0;
                wcf_wait_redir_q <= 1'b0;
            end else if (eff_wcf_active_c) begin
                if (out_ready_i) begin
                    logic [5:0] wcf_step_v;
                    wcf_step_v = (WCF_DUAL_EN && wcf_uop1_valid_c) ? 6'd2 : 6'd1;
                    emit_uop_ctr_q <= emit_uop_ctr_q + {26'd0, wcf_step_v};
                    if (wcf_done_c) begin
                        wcf_active_q     <= 1'b0;
                        wcf_wait_redir_q <= wcf_set_wait_c;
                        macro_open_q     <= 1'b0;
                        if (wcf_kind_q == 3'd4) begin
                            sp_depth_q <= (sp_depth_q != '0) ? (sp_depth_q - SP_W'(1)) : '0;
                        end else if (wcf_kind_q == 3'd5) begin
                            if (wcf_top_exit_q) begin
                                sp_depth_q       <= '0;
                                temp_alloc_ptr_q <= 4'd0;
                            end else begin
                                logic [3:0] rsp_v;
                                rsp_v            = wcall_top_entry_c[40:37] + {3'd0, wcall_top_entry_c[41]};
                                sp_depth_q       <= {{(SP_W-4){1'b0}}, rsp_v};
                                temp_alloc_ptr_q <= rsp_v;
                                wcall_sp_q       <= (wcall_sp_q != 6'd0) ? (wcall_sp_q - 6'd1) : 6'd0;
                            end
                            for (int unsigned cs = 0; cs < STACK_DEPTH; cs = cs + 1) begin
                                stack_rat_q[cs*6 +: 6] <= temp_reg_id(4'(cs));
                                stack_dom_q[cs*2 +: 2] <= DOM_INT;
                            end
                        end else if ((wcf_kind_q == 3'd6) || (wcf_kind_q == 3'd7)) begin
                            logic [31:0] ret_rel32_v;
                            ret_rel32_v = (wcf_pc_q[31:0] + {28'd0, (wcf_glen_q != 4'd0) ? wcf_glen_q : 4'd4}) - cf_code_base_i[31:0];
                            wcall_stk_q[wcall_sp_q[4:0]] <= {wcf_has_res_q, wcf_rem_sp_q, wcf_save_regs_q, ret_rel32_v};
                            wcall_sp_q                   <= wcall_sp_q + 6'd1;
                            sp_depth_q                   <= '0;
                            temp_alloc_ptr_q             <= 4'd0;
                            for (int unsigned cs = 0; cs < STACK_DEPTH; cs = cs + 1) begin
                                stack_rat_q[cs*6 +: 6] <= temp_reg_id(4'(cs));
                                stack_dom_q[cs*2 +: 2] <= DOM_INT;
                            end
                        end
                    end else begin
                        case (wcf_kind_q)
                            3'd4: begin
                                wcf_phase_q  <= wcf_phase_q + 3'd1;
                                macro_open_q <= 1'b1;
                            end
                            3'd5: begin
                                if (wcf_top_exit_q) begin
                                    wcf_phase_q <= wcf_phase_q + 3'd1;
                                end else begin
                                    case (wcf_phase_q)
                                        3'd0: begin
                                            if (WCF_DUAL_EN) begin
                                                wcf_idx_q <= 6'd0;
                                                if (wcall_top_entry_c[36:32] != 5'd0) begin
                                                    wcf_phase_q <= 3'd2;
                                                end else if (wcall_top_entry_c[40:37] != 4'd0) begin
                                                    wcf_phase_q <= 3'd3;
                                                end else if (wcall_top_entry_c[41]) begin
                                                    wcf_phase_q <= 3'd4;
                                                end else begin
                                                    wcf_phase_q <= 3'd5;
                                                end
                                            end else begin
                                                wcf_phase_q <= 3'd1;
                                            end
                                        end
                                        3'd1: begin
                                            wcf_idx_q <= 6'd0;
                                            if (wcall_top_entry_c[36:32] != 5'd0) begin
                                                wcf_phase_q <= 3'd2;
                                            end else if (wcall_top_entry_c[40:37] != 4'd0) begin
                                                wcf_phase_q <= 3'd3;
                                            end else if (wcall_top_entry_c[41]) begin
                                                wcf_phase_q <= 3'd4;
                                            end else begin
                                                wcf_phase_q <= 3'd5;
                                            end
                                        end
                                        3'd2: begin
                                            if ((wcf_idx_q + wcf_step_v) < {1'b0, wcall_top_entry_c[36:32]}) begin
                                                wcf_idx_q <= wcf_idx_q + wcf_step_v;
                                            end else begin
                                                wcf_idx_q <= 6'd0;
                                                if (wcall_top_entry_c[40:37] != 4'd0) begin
                                                    wcf_phase_q <= 3'd3;
                                                end else if (wcall_top_entry_c[41]) begin
                                                    wcf_phase_q <= 3'd4;
                                                end else begin
                                                    wcf_phase_q <= 3'd5;
                                                end
                                            end
                                        end
                                        3'd3: begin
                                            if ((wcf_idx_q + wcf_step_v) < {2'b00, wcall_top_entry_c[40:37]}) begin
                                                wcf_idx_q <= wcf_idx_q + wcf_step_v;
                                            end else if (wcall_top_entry_c[41]) begin
                                                wcf_phase_q <= 3'd4;
                                            end else begin
                                                wcf_phase_q <= 3'd5;
                                            end
                                        end
                                        default: wcf_phase_q <= 3'd5;
                                    endcase
                                end
                            end
                            default: begin
                                case (wcf_phase_q)
                                    3'd0: begin
                                        if (wcf_idx_q < 6'd3) begin
                                            wcf_idx_q <= wcf_idx_q + 6'd1;
                                        end else begin
                                            wcf_idx_q <= 6'd0;
                                            if (wcf_save_regs_q != 5'd0) begin
                                                wcf_phase_q <= 3'd1;
                                            end else if (wcf_rem_sp_q != 4'd0) begin
                                                wcf_phase_q <= 3'd2;
                                            end else if (wcf_n_params_q != 4'd0) begin
                                                wcf_phase_q <= 3'd3;
                                            end else begin
                                                wcf_phase_q <= 3'd4;
                                            end
                                        end
                                    end
                                    3'd1: begin
                                        if ((wcf_idx_q + wcf_step_v) < {1'b0, wcf_save_regs_q}) begin
                                            wcf_idx_q <= wcf_idx_q + wcf_step_v;
                                        end else begin
                                            wcf_idx_q <= 6'd0;
                                            if (wcf_rem_sp_q != 4'd0) begin
                                                wcf_phase_q <= 3'd2;
                                            end else if (wcf_n_params_q != 4'd0) begin
                                                wcf_phase_q <= 3'd3;
                                            end else begin
                                                wcf_phase_q <= 3'd4;
                                            end
                                        end
                                    end
                                    3'd2: begin
                                        if ((wcf_idx_q + wcf_step_v) < {2'b00, wcf_rem_sp_q}) begin
                                            wcf_idx_q <= wcf_idx_q + wcf_step_v;
                                        end else begin
                                            wcf_idx_q <= 6'd0;
                                            if (wcf_n_params_q != 4'd0) begin
                                                wcf_phase_q <= 3'd3;
                                            end else begin
                                                wcf_phase_q <= 3'd4;
                                            end
                                        end
                                    end
                                    3'd3: begin
                                        if ((wcf_idx_q + wcf_step_v) < {2'b00, wcf_n_params_q}) begin
                                            wcf_idx_q <= wcf_idx_q + wcf_step_v;
                                        end else begin
                                            wcf_phase_q <= 3'd4;
                                        end
                                    end
                                    3'd4: begin
                                        wcf_idx_q <= {2'b00, wcf_n_params_q};
                                        if ({2'b00, wcf_n_params_q} < wcf_n_locals_q) begin
                                            wcf_phase_q <= 3'd5;
                                        end else begin
                                            wcf_phase_q <= 3'd6;
                                        end
                                    end
                                    default: begin
                                        if ((wcf_idx_q + wcf_step_v) < wcf_n_locals_q) begin
                                            wcf_idx_q <= wcf_idx_q + wcf_step_v;
                                        end else begin
                                            wcf_phase_q <= 3'd6;
                                        end
                                    end
                                endcase
                            end
                        endcase
                    end
                end
            end else if (eff_loop_active_c) begin
                if (out_ready_i) begin
                    emit_uop_ctr_q <= emit_uop_ctr_q + ((loop_is_tile_q && (EMIT_W >= 2)) ? 32'd2 : 32'd1);
                    if (loop_rem_q != 6'd0) begin
                        loop_idx_q  <= loop_idx_q + 6'd1;
                        loop_rem_q  <= loop_mask_done_c ? 6'd0 : (loop_rem_q - 6'd1);
                        loop_mask_q <= loop_next_mask_c;
                        if (loop_last_iter_c) begin
                            loop_active_q <= 1'b0;
                            macro_open_q  <= 1'b0;
                        end
                    end else if (loop_wb_pend_q) begin
                        loop_wb_pend_q <= 1'b0;
                        if (!loop_ret_pend_q) begin
                            loop_active_q <= 1'b0;
                            macro_open_q  <= 1'b0;
                        end
                    end else begin
                        loop_ret_pend_q <= 1'b0;
                        loop_active_q   <= 1'b0;
                        macro_open_q    <= 1'b0;
                    end
                end
            end else begin
                if (!eff_omni_tpl_en_c) begin
                    loop_active_q <= 1'b0;
                end
                if (s0_can_accept_c) begin
                    zic3_beat1_q <= 1'b0;
                    s1_valid_q   <= in_valid_i;
                    for (int unsigned b = 0; b < EMIT_W; b = b + 1) begin
                        s1_tpl_ok_q[b] <= tpl_valid_q[in_tpl_id_i[b*TPL_IDX_W +: TPL_IDX_W]];
                    end
                end else if (s1_advance_c) begin
                    if (trap_any_c) begin
                        s1_valid_q   <= {EMIT_W{1'b0}};
                        s1_tpl_ok_q  <= {EMIT_W{1'b0}};
                        zic3_beat1_q <= 1'b0;
                    end else if (canon_flush_req_c) begin
                        // Hold s1_valid_q until aliased stack slots are canonicalized
                    end else if (zic3_split_req_c) begin
                        zic3_beat1_q <= 1'b1;
                    end else begin
                        zic3_beat1_q <= 1'b0;
                        if (lane1_defer_c) begin
                            s1_valid_q[0]  <= 1'b0;
                            s1_tpl_ok_q[0] <= 1'b0;
                        end else begin
                            s1_valid_q  <= {EMIT_W{1'b0}};
                            s1_tpl_ok_q <= {EMIT_W{1'b0}};
                        end
                    end
                end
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
                nc_uop_cnt_q <= 2'd0;
            end else if (rollback_valid_i) begin
                macro_open_q     <= 1'b0;
                nc_uop_cnt_q     <= 2'd0;
                rollback_ctr_q   <= rollback_ctr_q + 32'd1;
                sp_depth_q       <= rb_ckpt_sp_c;
                temp_alloc_ptr_q <= rb_ckpt_temp_c;
                stack_rat_q      <= rb_ckpt_rat_c;
                stack_dom_q      <= rb_ckpt_dom_c;
            end else if (flush_i || cfg_clear_all_i) begin
                macro_open_q <= 1'b0;
                nc_uop_cnt_q <= 2'd0;
                if (sp_ext_we_i && !cfg_clear_all_i) begin
                    sp_depth_q       <= sp_ext_wdata_i;
                    temp_alloc_ptr_q <= sp_ext_pad_c[3:0];
                    for (int unsigned cs = 0; cs < STACK_DEPTH; cs = cs + 1) begin
                        stack_rat_q[cs*6 +: 6] <= temp_reg_id(4'(cs));
                        stack_dom_q[cs*2 +: 2] <= DOM_INT;
                    end
                end
            end else if (sp_ext_we_i) begin
                macro_open_q     <= 1'b0;
                nc_uop_cnt_q     <= 2'd0;
                sp_depth_q       <= sp_ext_wdata_i;
                temp_alloc_ptr_q <= sp_ext_pad_c[3:0];
                for (int unsigned cs = 0; cs < STACK_DEPTH; cs = cs + 1) begin
                    stack_rat_q[cs*6 +: 6] <= temp_reg_id(4'(cs));
                    stack_dom_q[cs*2 +: 2] <= DOM_INT;
                end
            end else if (s1_out_advance_c && !trap_any_c) begin
                if (canon_flush_req_c) begin
                    logic cf_rem_alias_v;
                    cf_rem_alias_v = 1'b0;
                    for (int unsigned cs = 0; cs < 8; cs = cs + 1) begin
                        if ((SP_W'(cs) < sp_depth_q) && (4'(cs) != canon_slot_c) &&
                            ((stack_rat_q[cs*6 +: 6] != temp_reg_id(4'(cs))) ||
                             (stack_dom_q[cs*2 +: 2] != DOM_INT))) begin
                            cf_rem_alias_v = 1'b1;
                        end
                    end
                    stack_rat_q[canon_slot_c*6 +: 6] <= temp_reg_id(canon_slot_c);
                    stack_dom_q[canon_slot_c*2 +: 2] <= DOM_INT;
                    macro_open_q                     <= !canon_close_macro_c;
                    nc_uop_cnt_q                     <= cf_rem_alias_v
                                                        ? ((nc_uop_cnt_q == 2'd3) ? 2'd3 : (nc_uop_cnt_q + 2'd1))
                                                        : 2'd0;
                    emit_uop_ctr_q                   <= emit_uop_ctr_q + 32'd1;
                end else if (zic3_split_req_c) begin
                    macro_open_q   <= 1'b1;
                    emit_uop_ctr_q <= {emit_ctr_lo_sum_c[4] ? emit_ctr_hi_inc_c : emit_uop_ctr_q[31:4],
                                       emit_ctr_lo_sum_c[3:0]};
                end else begin
                    logic [3:0] nc_sum_v;
                    nc_sum_v = {2'b00, nc_uop_cnt_q} + {1'b0, emitted_uops_c};
                    sp_depth_q       <= next_sp_c;
                    temp_alloc_ptr_q <= next_temp_c;
                    stack_rat_q      <= next_rat_c;
                    stack_dom_q      <= next_dom_c;
                    nc_uop_cnt_q     <= (!cf_table_en_i || !stack_rat_en_i || next_rat_canon_c || wcf_start_c)
                                        ? 2'd0
                                        : ((nc_sum_v >= 4'd3) ? 2'd3 : nc_sum_v[1:0]);
                    macro_open_q     <= wcf_start_c ? macro_open_q
                                      : (loop_more_after_start_c ? (!loop_start_is_store_c && !loop_start_v26_c) : next_open_c);
                    guest_op_ctr_q   <= {guest_ctr_lo_sum_c[4] ? guest_ctr_hi_inc_c : guest_op_ctr_q[31:4],
                                         guest_ctr_lo_sum_c[3:0]};
                    emit_uop_ctr_q   <= {emit_ctr_lo_sum_c[4]  ? emit_ctr_hi_inc_c  : emit_uop_ctr_q[31:4],
                                         emit_ctr_lo_sum_c[3:0]};
                    fold_ctr_q       <= {fold_ctr_lo_sum_c[4]  ? fold_ctr_hi_inc_c  : fold_ctr_q[31:4],
                                         fold_ctr_lo_sum_c[3:0]};
                    if (wcf_start_c) begin
                        logic [49:0] d0_v;
                        logic [3:0]  np_v;
                        logic [5:0]  nl_v;
                        logic [4:0]  sv_v;
                        logic [3:0]  rem_v;
                        d0_v             = s1_cf_desc0_w[0 +: 50];
                        np_v             = d0_v[21:18];
                        nl_v             = d0_v[27:22];
                        sv_v             = (nl_v > 6'd16) ? 5'd16 : nl_v[4:0];
                        rem_v            = (d0_v[2:0] == 3'd6)
                                           ? ((sp_depth_q >= {{(SP_W-4){1'b0}}, np_v})
                                              ? (sp_depth_q[3:0] - np_v) : 4'd0)
                                           : ((sp_depth_q >= ({{(SP_W-4){1'b0}}, np_v} + SP_W'(1)))
                                              ? (sp_depth_q[3:0] - np_v - 4'd1) : 4'd0);
                        wcf_active_q     <= 1'b1;
                        wcf_kind_q       <= d0_v[2:0];
                        wcf_pc_q         <= s1_pc_w[0 +: 64];
                        wcf_glen_q       <= s1_len_w[0 +: 4];
                        wcf_tgt_pc_q     <= cf_code_base_i + {49'd0, d0_v[17:3]};
                        wcf_max_idx_q    <= d0_v[29:18];
                        wcf_tbl_off_q    <= d0_v[49:30];
                        wcf_n_params_q   <= np_v;
                        wcf_n_locals_q   <= nl_v;
                        wcf_save_regs_q  <= sv_v;
                        wcf_rem_sp_q     <= rem_v;
                        wcf_has_res_q    <= d0_v[28];
                        wcf_ret_src_q    <= (sp_depth_q != '0) ? p_base_r0_c[0] : 6'd0;
                        wcf_top_exit_q   <= (d0_v[2:0] == 3'd5) && (wcall_sp_q == 6'd0);
                        wcf_idx_q        <= 6'd0;
                        if (d0_v[2:0] == 3'd4) begin
                            wcf_phase_q  <= 3'd0;
                        end else if (d0_v[2:0] == 3'd5) begin
                            if (wcall_sp_q == 6'd0) begin
                                wcf_phase_q <= 3'd0;
                            end else if (wcall_top_entry_c[41]) begin
                                wcf_phase_q <= 3'd0;
                            end else begin
                                wcf_phase_q <= 3'd1;
                            end
                        end else if (d0_v[2:0] == 3'd7) begin
                            wcf_phase_q <= 3'd0;
                        end else begin
                            if (sv_v != 5'd0) begin
                                wcf_phase_q <= 3'd1;
                            end else if (rem_v != 4'd0) begin
                                wcf_phase_q <= 3'd2;
                            end else if (np_v != 4'd0) begin
                                wcf_phase_q <= 3'd3;
                            end else begin
                                wcf_phase_q <= 3'd4;
                            end
                        end
                    end else if (loop_more_after_start_c) begin
                        loop_active_q   <= 1'b1;
                        loop_is_tile_q  <= loop_start_is_tile_c;
                        loop_is_store_q <= loop_start_is_store_c;
                        loop_v26_q      <= loop_start_v26_c;
                        loop_wb_pend_q  <= loop_start_v26_c && loop_start_wb_en_c;
                        loop_ret_pend_q <= loop_start_v26_c && loop_start_ret_en_c;
                        loop_zext_ld_q  <= loop_start_v26_c && loop_start_zext_ld_c;
                        loop_base_off_q <= loop_start_base_off_c;
                        loop_wb_delta_q <= loop_start_wb_delta_c;
                        loop_mask_q     <= loop_start_next_mask_c;
                        loop_rem_q      <= ((loop_start_iters_c > 6'd1) &&
                                            (loop_start_is_tile_c || (loop_start_next_mask_c != 16'd0)))
                                           ? (loop_start_iters_c - 6'd1) : 6'd0;
                        loop_idx_q      <= 6'd1;
                        loop_base_reg_q <= loop_start_base_reg_c;
                        loop_vd_reg_q   <= loop_start_vd_reg_c;
                        loop_msz_q      <= loop_start_msz_c;
                        loop_pc_q       <= s1_pc_w[loop_start_lane_c*64 +: 64];
                        loop_glen_q     <= s1_len_w[loop_start_lane_c*4 +: 4];
                    end
                end
            end else if (s1_active_c && trap_any_c) begin
                macro_open_q <= 1'b0;
                if (trap_is_oob_c) begin
                    oob_trap_ctr_q <= oob_trap_ctr_q + 32'd1;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Status, telemetry & observability outputs
    // -------------------------------------------------------------------------
    assign native_bypass_o  = native_bypass_c;
    assign macro_inflight_o = !native_bypass_c && (s1_any_valid_c || eff_macro_open_c || eff_loop_active_c || eff_wcf_hold_c);
    assign macro_open_o     = eff_macro_open_c;
    assign loop_busy_o      = (eff_loop_active_c && !loop_v26_q) ||
                              (loop_start_c && !loop_start_v26_c) ||
                              (cf_table_en_i && (wcf_active_q || wcf_wait_redir_q) && (wcf_kind_q >= 3'd5)) ||
                              (wcf_start_c && (p_cf_kind_c[0] >= 3'd5));
    assign loop_v26_more_o  = (loop_start_c && (loop_start_v26_c || loop_start_is_store_c) && loop_more_after_start_c) ||
                              (eff_loop_active_c && (loop_v26_q || loop_is_store_q) && !loop_last_iter_c);
    assign loop_v26_cont_o  = eff_loop_active_c && (loop_v26_q || loop_is_store_q);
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

    logic [31:0] guest_meta_pack_c;
    always_comb begin : comb_guest_meta_pack
        guest_meta_pack_c = 32'd0;
        for (int unsigned k = 0; k < EMIT_W; k = k + 1) begin
            if (k < 4) begin
                guest_meta_pack_c[k*4 +: 4]  = out_guest_len_w[k*4 +: 4];
                guest_meta_pack_c[16 + k]    = out_sys_int_w[k];
                guest_meta_pack_c[20 + k]    = emit_macro_first_o[k];
                guest_meta_pack_c[24 + k]    = emit_macro_last_o[k];
            end
        end
    end

    logic        out_step_valid_w;
    logic [63:0] out_end_pc_w;
    always_comb begin : comb_out_end_pc
        out_step_valid_w = 1'b0;
        out_end_pc_w     = 64'd0;
        if (!native_bypass_c && !flush_i && !rollback_valid_i && !cfg_clear_all_i && !trap_any_c) begin
            if (eff_wcf_active_c) begin
                out_step_valid_w = out_ready_i && wcf_done_c;
                out_end_pc_w     = wcf_pc_q + {60'd0, (wcf_glen_q != 4'd0) ? wcf_glen_q : 4'd4};
            end else if (canon_flush_req_c) begin
                out_step_valid_w = out_ready_i && !canon_more_c;
                out_end_pc_w     = s1_pc_w[0 +: 64];
            end else if (eff_loop_active_c) begin
                out_step_valid_w = out_ready_i;
                out_end_pc_w     = loop_pc_q + {60'd0, (loop_glen_q != 4'd0) ? loop_glen_q : 4'd4};
            end else if ((|p_lane_en_c) && !wcf_start_c) begin
                out_step_valid_w = out_ready_i;
                for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                    if (p_lane_en_c[i]) begin
                        out_end_pc_w = s1_pc_w[i*64 +: 64] +
                                       {60'd0, (s1_len_w[i*4 +: 4] != 4'd0) ? s1_len_w[i*4 +: 4] : 4'd4};
                    end
                end
            end
        end
    end

    assign o_guest_op_ctr_o = guest_op_ctr_q;
    assign o_emit_uop_ctr_o = emit_uop_ctr_q;
    assign o_fold_ctr_o     = guest_meta_pack_en_i ? guest_meta_pack_c : fold_ctr_q;
    assign o_oob_trap_ctr_o = oob_trap_ctr_q;
    assign o_rollback_ctr_o = rollback_ctr_q;
    assign emit_guest_len_o        = out_guest_len_w;
    assign emit_step_valid_o       = out_step_valid_w;
    assign emit_end_pc_o           = out_end_pc_w;

    always_comb begin : comb_cstack_auto_out
        cstack_auto_op_o        = CS_OP_NONE;
        cstack_auto_depth_o     = 5'd0;
        cstack_auto_depth_ovf_o = 1'b0;
        cstack_auto_cond_o      = 1'b0;
        cstack_auto_cont_pc_o   = 64'd0;
        cstack_auto_nocache_o   = 1'b0;
        if (cstack_auto_en_i && s1_active_c) begin
            for (int unsigned i = 0; i < EMIT_W; i = i + 1) begin
                if (p_lane_en_c[i] && p_cs_any_c[i]) begin
                    cstack_auto_depth_o     = s1_f0_w[i*64 +: 5];
                    cstack_auto_depth_ovf_o = (|s1_f0_w[i*64 + 5 +: 59]);
                    cstack_auto_cond_o      = (p_native_op_c[i] == 6'd2);
                    cstack_auto_cont_pc_o   = s1_pc_w[i*64 +: 64] +
                                              {60'd0, (s1_len_w[i*4 +: 4] != 4'd0) ? s1_len_w[i*4 +: 4] : 4'd4};
                    if (p_cs_push_blk_c[i]) begin
                        cstack_auto_op_o      = CS_OP_PUSH_BLOCK;
                        cstack_auto_nocache_o = 1'b1;
                    end else if (p_cs_push_loop_c[i]) begin
                        cstack_auto_op_o      = CS_OP_PUSH_LOOP;
                        cstack_auto_nocache_o = 1'b1;
                    end else if (p_cs_pop_end_c[i] && !p_cs_func_exit_c[i]) begin
                        cstack_auto_op_o      = CS_OP_POP_END;
                        cstack_auto_nocache_o = 1'b1;
                    end else if (p_cs_func_exit_c[i]) begin
                        cstack_auto_op_o      = CS_OP_FUNC_RET;
                        cstack_auto_nocache_o = 1'b1;
                    end else if (p_cs_branch_c[i]) begin
                        cstack_auto_op_o      = CS_OP_BRANCH;
                        cstack_auto_nocache_o = (s1_f0_w[i*64 +: 64] != 64'd0);
                    end
                end
            end
        end
    end
    assign cstack_auto_commit_o = cstack_auto_en_i && (cstack_auto_op_o != CS_OP_NONE) &&
                                  s1_out_advance_c && !trap_any_c && !zic3_split_req_c;
`ifdef MOSAIC_CHIMERA_EMITTER_EXT_PORTS
    assign emit_is_sys_intercept_o = out_sys_int_w;
    assign emit_vec_hint_o         = out_vec_hint_w;
`endif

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
