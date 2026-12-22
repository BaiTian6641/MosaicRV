// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Complete Shared-Track Frontend Top
// (`rtl/core/chimera/mosaic_chimera_v31_fe_top.sv`)
// ============================================================================
// Unites all 6 v3.1 Shared-Track Frontend modules with zero dark silicon:
//   Certified Phase 2A (instantiated directly, unmodified):
//     1. `u_hook_cam`     : `mosaic_slot0_hook_cam`      (16-entry Hook CAM)
//     2. `u_bndry_predec` : `mosaic_chimera_bndry_predec` (2x 512x64 SRAM)
//     3. `u_d0_slicer`    : `mosaic_chimera_d0_slicer`   (4-wide II=1 slicer)
//     4. `u_microstate`   : `mosaic_chimera_microstate`  (Stack-RAT/pred/BD)
//   New Phase 2B:
//     5. `u_d1_d2`        : `mosaic_chimera_d1_d2_pipe`  (4x 512x64 SRAM)
//     6. `u_d3_fuser`     : `mosaic_chimera_d3_fuser`    (Shared D3 fuser)
//
// Operating Modes:
//   - Track A (Slot 0 Hardwired Native Path):
//       1-cycle bypass `u_hook_cam -> u_d3_fuser` (0 extra cold cycles) with
//       lossless automatic Escapement Hook redirection into `u_d1_d2` on hook
//       hit (`hook_hit_o[k]`), preserving strict program order.
//   - Track B (Slots 1..3 Programmable II=1 Frontend):
//       `L2->L1I u_bndry_predec -> u_d0_slicer` (with `coh_epoch` +
//       `repair_slot_id` Trap-2 repair loop + 1-line boundary cache!) ->
//       `u_microstate` -> `u_d1_d2` -> `u_d3_fuser`.
//   - Dual-Track Concurrent Mode (`smt_coexec_en_i == 1'b1`):
//       Allows Track A (Thread 0, Slot 0 -> `u_d3_fuser` -> `out_*_o`) and
//       Track B (Thread 1, Slots 1..3 -> `u_d1_d2` -> `smt_t1_out_*_o`) to
//       issue simultaneously in the same cycle (ready for `mosaic_dual_fe_arb`).
//
// Strictly R01-clean (zero hardcoded external guest ISA opcodes or tokens),
// zero latches, zero `$div/$mod`, Verilator -Wall and slang 1800-2017 clean.
//
// Active negative-control mutant (NEVER set in shipping builds):
//   - MOSAIC_FEV31_MUTANT_HOOK_LOST : drops hooked Slot-0 insn instead of
//                                     redirecting it into `u_d1_d2`
// ============================================================================

`ifndef MOSAIC_CHIMERA_V31_FE_TOP_SV_
`define MOSAIC_CHIMERA_V31_FE_TOP_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*tb_d0_lane_byte0_o*"
`verilog
`endif

`resetall
`default_nettype none

module mosaic_chimera_v31_fe_top #(
    parameter bit          USE_HARD_SRAM = 1'b0,
    parameter int unsigned BNDRY_LINES   = 1024,
    parameter int unsigned D1D2_L0_WAYS  = 2,
    localparam int unsigned LINE_IDX_W   = (BNDRY_LINES <= 1) ? 1 : $clog2(BNDRY_LINES)
) (
    input  logic                    clk_i,
    input  logic                    rst_n_i,
    input  logic                    flush_i,
    // Independent per-track flush controls (P0-2: OR'd with backward-compatible global flush_i)
    input  logic                    s0_flush_i               = 1'b0,
    input  logic                    tb_flush_i               = 1'b0,

    // Operating mode & shared D3 controls
    input  logic                    smt_coexec_en_i          = 1'b0,
    input  logic                    d3_fuse_en_i             = 1'b1,
    input  logic [5:0]              d3_sp_reg_id_i           = 6'd0,

    // ------------------------------------------------- 1. Slot-0 Hook CAM Cfg
    input  logic                    hk_cfg_we_i              = 1'b0,
    input  logic [3:0]              hk_cfg_idx_i             = 4'd0,
    input  logic                    hk_cfg_valid_i           = 1'b0,
    input  logic [31:0]             hk_cfg_mask_i            = 32'd0,
    input  logic [31:0]             hk_cfg_match_i           = 32'd0,
    input  logic [1:0]              hk_cfg_target_slot_i     = 2'd0,
    input  logic [9:0]              hk_cfg_rule_tag_i        = 10'd0,
    input  logic                    hk_cfg_allow_u_i         = 1'b0,
    input  logic                    hk_cfg_allow_s_i         = 1'b0,
    input  logic                    hk_cfg_lock_i            = 1'b0,
    output logic                    hk_cfg_locked_o,

    // ----------------------------------------- 2. Track A (Slot 0 Native In)
    input  logic [3:0]              s0_valid_i               = 4'b0000,
    input  logic [3:0][63:0]        s0_pc_i                  = '0,
    input  logic [3:0][31:0]        s0_insn_i                = '0,
    input  logic [3:0][3:0]         s0_len_i                 = '0,
    input  logic [1:0]              s0_priv_i                = 2'b00,
    input  logic                    s0_use_ext_uop_i         = 1'b0,
    input  logic [3:0][111:0]       s0_ext_uop_i             = '0,
    output logic                    s0_ready_o,
    output logic [3:0]              s0_hook_hit_o,
    output logic [3:0][1:0]         s0_hook_target_slot_o,
    output logic [3:0][9:0]         s0_hook_rule_tag_o,
    output logic                    s0_hook_redirect_o,

    // ------------------------------------------- 3. Bndry Predecoder & Refill
    input  logic [1:0]              bp_mode_i                = 2'd0,
    input  logic                    bp_lut_we_i              = 1'b0,
    input  logic [7:0]              bp_lut_addr_i            = 8'd0,
    input  logic [5:0]              bp_lut_wdata_i           = 6'd0,
    input  logic                    bp_refill_valid_i        = 1'b0,
    input  logic [1:0]              bp_refill_beat_i         = 2'd0,
    input  logic [LINE_IDX_W-1:0]   bp_refill_line_idx_i     = '0,
    input  logic [127:0]            bp_refill_data_i         = 128'd0,
    input  logic [2:0]              bp_refill_slot_id_i      = 3'd1,
    output logic                    bp_refill_busy_o,
    output logic                    bp_refill_ready_o,
    output logic                    bp_refill_drop_o,
    output logic                    bp_refill_commit_o,
    input  logic                    bp_slot_switch_i         = 1'b0,
    input  logic [2:0]              bp_slot_switch_id_i      = 3'd1,
    input  logic                    bp_flush_all_i           = 1'b0,
    input  logic                    bp_smc_inv_valid_i       = 1'b0,
    input  logic [LINE_IDX_W-1:0]   bp_smc_inv_line_idx_i    = '0,
    output logic [2:0]              bp_active_slot_id_o,
    output logic [7:0]              bp_active_epoch_o,

    // ----------------------------------------- 4. Track B (Slots 1..3 Fetch)
    // Optional 1-cycle boundary lookup / prefetch port into u_bndry_predec
    input  logic                    tb_bndry_rd_en_i         = 1'b0,
    input  logic [LINE_IDX_W-1:0]   tb_bndry_rd_line_idx_i   = '0,
    input  logic [2:0]              tb_bndry_rd_slot_id_i    = 3'd1,
    output logic                    tb_bndry_rd_ready_o,
    output logic                    tb_bndry_rd_valid_o,
    output logic [63:0]             tb_bndry_rd_bits_o,
    output logic [7:0]              tb_bndry_rd_epoch_o,

    // D0 slicer streaming request port
    input  logic                    tb_req_valid_i           = 1'b0,
    input  logic [LINE_IDX_W-1:0]   tb_line_idx_i            = '0,
    input  logic [63:0]             tb_line_pc_i             = 64'd0,
    input  logic [5:0]              tb_pc_off_i              = 6'd0,
    input  logic [511:0]            tb_line_data_i           = 512'd0,
    input  logic [2:0]              tb_slot_id_i             = 3'd1,
    input  logic                    tb_endian_swap_i         = 1'b0,
    input  logic                    tb_use_ext_bndry_i       = 1'b0,
    input  logic                    tb_ext_bndry_valid_i     = 1'b0,
    input  logic [63:0]             tb_ext_bndry_bits_i      = 64'd0,
    input  logic                    tb_prev_strad_valid_i    = 1'b0,
    input  logic [119:0]            tb_prev_strad_bytes_i    = 120'd0,
    input  logic [3:0]              tb_prev_strad_len_i      = 4'd0,
    input  logic [3:0]              tb_prev_strad_need_i     = 4'd0,
    input  logic [63:0]             tb_prev_strad_pc_i       = 64'd0,
    output logic                    tb_d0_busy_o,
    output logic                    tb_d0_resp_valid_o,
    output logic [6:0]              tb_d0_next_off_o,
    output logic                    tb_d0_line_done_o,
    output logic                    tb_d0_strad_valid_o,
    output logic [119:0]            tb_d0_strad_bytes_o,
    output logic [3:0]              tb_d0_strad_len_o,
    output logic [3:0]              tb_d0_strad_need_o,
    output logic                    tb_d0_repair_valid_o,
    output logic [63:0]             tb_d0_repair_bits_o,
    output logic [3:0][7:0]         tb_d0_lane_byte0_o,

    // ------------------------------------------------ 5. Micro-State Controls
    input  logic                    ms_has_delay_slot_i      = 1'b0,
    input  logic [3:0]              ms_in_is_branch_i        = 4'b0000,
    input  logic [3:0][2:0]         ms_srat_op_i             = '0,
    input  logic [3:0][2:0]         ms_srat_idx_i            = '0,
    input  logic [3:0][1:0]         ms_srat_tag_i            = '0,
    input  logic [3:0][2:0]         ms_srat_src0_idx_i       = '0,
    input  logic [3:0][2:0]         ms_srat_src1_idx_i       = '0,
    input  logic [3:0]              ms_pred_load_i           = 4'b0000,
    input  logic [3:0][2:0]         ms_pred_load_cnt_i       = '0,
    input  logic [3:0][7:0]         ms_pred_load_mask_i      = '0,
    input  logic [3:0][3:0]         ms_pred_load_cond_i      = '0,
    input  logic                    ms_ckpt_save_i           = 1'b0,
    input  logic [1:0]              ms_ckpt_save_id_i        = 2'd0,
    input  logic                    ms_ckpt_save_lane_en_i   = 1'b0,
    input  logic [1:0]              ms_ckpt_save_lane_i      = 2'd0,
    input  logic                    ms_ckpt_restore_i        = 1'b0,
    input  logic [1:0]              ms_ckpt_restore_id_i     = 2'd0,
    output logic [2:0]              ms_srat_top_o,
    output logic [7:0]              ms_pred_mask_o,
    output logic [2:0]              ms_pred_cnt_o,
    output logic                    ms_defer_valid_o,
    output logic [3:0]              ms_bd_illegal_slot_o,

    // ----------------------------------------- 6. D1-D2 Pack Config Ports
    input  logic                    d1_slot_cfg_we_i         = 1'b0,
    input  logic [1:0]              d1_slot_cfg_id_i         = 2'd0,
    input  logic [1:0]              d1_slot_cfg_byte_sel_i   = 2'd0,
    input  logic [2:0]              d1_slot_cfg_shift_i      = 3'd0,
    input  logic [7:0]              d1_slot_cfg_mask_i       = 8'hFF,
    input  logic                    d1_l1_cfg_clear_i        = 1'b0,
    input  logic                    d1_l1_cfg_we_i           = 1'b0,
    input  logic [7:0]              d1_l1_cfg_addr_i         = 8'd0,
    input  logic                    d1_l1_cfg_valid_i        = 1'b0,
    input  logic [2:0]              d1_l1_cfg_uop_cnt_i      = 3'd0,
    input  logic [2:0]              d1_l1_cfg_tpl_page_i     = 3'd0,
    input  logic                    d1_cam_cfg_we_i          = 1'b0,
    input  logic [3:0]              d1_cam_cfg_idx_i         = 4'd0,
    input  logic                    d1_cam_cfg_valid_i       = 1'b0,
    input  logic [31:0]             d1_cam_cfg_mask_i        = 32'd0,
    input  logic [31:0]             d1_cam_cfg_match_i       = 32'd0,
    input  logic [10:0]             d1_cam_cfg_desc_idx_i    = 11'd0,
    input  logic [2:0]              d1_cam_cfg_uop_cnt_i     = 3'd0,
    input  logic                    d1_tpl_cfg_we_i          = 1'b0,
    input  logic [10:0]             d1_tpl_cfg_addr_i        = 11'd0,
    input  logic [63:0]             d1_tpl_cfg_wdata_i       = 64'd0,
    input  logic                    d1_fmt_cfg_we_i          = 1'b0,
    input  logic [3:0]              d1_fmt_cfg_idx_i         = 4'd0,
    input  logic [40:0]             d1_fmt_cfg_data_i        = 41'd0,

    // ------------------------------- 7. Primary Unified Output Port (D3 Out)
    input  logic                    out_ready_i              = 1'b1,
    output logic [3:0]              out_valid_o,
    output logic [3:0][111:0]       out_uop_o,
    output logic [3:0][63:0]        out_pc_o,
    output logic [3:0]              out_mfirst_o,
    output logic [3:0]              out_mlast_o,
    output logic [3:0]              out_fused_o,
    output logic [3:0][3:0]         out_sec_pc_delta_o,
    output logic [2:0]              out_slot_id_o,
    output logic [3:0]              out_trap_o,
    output logic [1:0]              out_fused_cnt_o,
    output logic [1:0]              out_elided_cnt_o,

    // --------------- 8. Secondary Concurrent SMT Thread-1 Output Port (D2 Out)
    input  logic                    smt_t1_out_ready_i       = 1'b1,
    output logic [3:0]              smt_t1_out_valid_o,
    output logic [3:0][111:0]       smt_t1_out_uop_o,
    output logic [3:0][63:0]        smt_t1_out_pc_o,
    output logic [3:0]              smt_t1_out_mfirst_o,
    output logic [3:0]              smt_t1_out_mlast_o,
    output logic [2:0]              smt_t1_out_slot_id_o,
    output logic [3:0]              smt_t1_out_trap_o,

    // Status
    output logic                    pipe_busy_o
);

  // -------------------------------------------------------------------------
  // Native Slot-0 Compact 32-Bit -> 112-Bit Superset Uop Decoder (Track A)
  // -------------------------------------------------------------------------
  localparam logic [6:0] S0_OP_LOAD    = 7'b0000011;
  localparam logic [6:0] S0_OP_LOAD_FP = 7'b0000111;
  localparam logic [6:0] S0_OP_IMM     = 7'b0010011;
  localparam logic [6:0] S0_OP_AUIPC   = 7'b0010111;
  localparam logic [6:0] S0_OP_IMM32   = 7'b0011011;
  localparam logic [6:0] S0_OP_STORE   = 7'b0100011;
  localparam logic [6:0] S0_OP_REG     = 7'b0110011;
  localparam logic [6:0] S0_OP_LUI     = 7'b0110111;
  localparam logic [6:0] S0_OP_BRANCH  = 7'b1100011;
  localparam logic [6:0] S0_OP_JALR    = 7'b1100111;
  localparam logic [6:0] S0_OP_JAL     = 7'b1101111;

  function automatic logic [111:0] decode_slot0_native(
      input logic [31:0] insn,
      input logic [3:0]  len
  );
    logic [111:0] u;
    logic [6:0]   opc, f7;
    logic [2:0]   f3;
    logic [5:0]   rd, rs1, rs2;
    logic [31:0]  imm_i, imm_s, imm_b, imm_u, imm_j;

    u     = 112'd0;
    opc   = insn[6:0];
    rd    = {1'b0, insn[11:7]};
    f3    = insn[14:12];
    rs1   = {1'b0, insn[19:15]};
    rs2   = {1'b0, insn[24:20]};
    f7    = insn[31:25];
    imm_i = {{20{insn[31]}}, insn[31:20]};
    imm_s = {{20{insn[31]}}, insn[31:25], insn[11:7]};
    imm_b = {{19{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
    imm_u = {insn[31:12], 12'd0};
    imm_j = {{11{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};

    u[57:54] = len;

    case (opc)
      S0_OP_AUIPC: begin
        u[2:0]   = 3'd0;    // UOP_ALU
        u[8:3]   = 6'd56;   // OP_AUIPC
        u[14:9]  = rd;
        u[33]    = 1'b1;
        u[47]    = 1'b1;
        u[95:64] = imm_u;
      end
      S0_OP_LUI: begin
        u[2:0]   = 3'd0;    // UOP_ALU
        u[8:3]   = 6'd57;   // OP_LUI
        u[14:9]  = rd;
        u[33]    = 1'b1;
        u[47]    = 1'b1;
        u[95:64] = imm_u;
      end
      S0_OP_IMM: begin
        u[2:0]   = 3'd0;    // UOP_ALU
        u[14:9]  = rd;
        u[20:15] = rs1;
        u[33]    = 1'b1;
        u[47]    = 1'b1;
        u[95:64] = (f3 == 3'b001 || f3 == 3'b101) ? {26'd0, insn[25:20]} : imm_i;
        case (f3)
          3'b000: u[8:3] = 6'd0; // ADD
          3'b001: u[8:3] = 6'd2; // SLL
          3'b010: u[8:3] = 6'd3; // SLT
          3'b011: u[8:3] = 6'd4; // SLTU
          3'b100: u[8:3] = 6'd5; // XOR
          3'b101: u[8:3] = insn[30] ? 6'd7 : 6'd6; // SRA / SRL
          3'b110: u[8:3] = 6'd8; // OR
          default: u[8:3] = 6'd9; // AND
        endcase
      end
      S0_OP_IMM32: begin
        u[2:0]   = 3'd0;    // UOP_ALU
        u[8:3]   = (f3 == 3'b000) ? 6'd10 : 6'd12; // ADDW / SLLW
        u[14:9]  = rd;
        u[20:15] = rs1;
        u[33]    = 1'b1;
        u[37:36] = 2'd2;    // SEXT32
        u[47]    = 1'b1;
        u[95:64] = imm_i;
      end
      S0_OP_REG: begin
        u[2:0]   = 3'd0;    // UOP_ALU
        u[14:9]  = rd;
        u[20:15] = rs1;
        u[26:21] = rs2;
        u[47]    = 1'b1;
        if (f7 == 7'b0010000) begin
          case (f3)
            3'b010:  u[8:3] = 6'd18; // SH1ADD
            3'b100:  u[8:3] = 6'd19; // SH2ADD
            3'b110:  u[8:3] = 6'd20; // SH3ADD
            default: u[8:3] = 6'd0;
          endcase
        end else begin
          case (f3)
            3'b000: u[8:3] = (f7[5]) ? 6'd1 : 6'd0; // SUB / ADD
            3'b001: u[8:3] = 6'd2;
            3'b010: u[8:3] = 6'd3;
            3'b011: u[8:3] = 6'd4;
            3'b100: u[8:3] = 6'd5;
            3'b101: u[8:3] = (f7[5]) ? 6'd7 : 6'd6;
            3'b110: u[8:3] = 6'd8;
            default: u[8:3] = 6'd9;
          endcase
        end
      end
      S0_OP_LOAD, S0_OP_LOAD_FP: begin
        u[2:0]   = 3'd3;               // UOP_LOAD
        u[8:3]   = {2'd0, 1'b0, f3};   // plain load + mem_size
        u[14:9]  = rd;
        u[20:15] = rs1;
        u[33]    = 1'b1;
        u[39]    = 1'b1;               // is_mem
        u[46]    = (opc == S0_OP_LOAD_FP);
        u[47]    = 1'b1;
        u[95:64] = imm_i;
      end
      S0_OP_STORE: begin
        u[2:0]   = 3'd4;               // UOP_STORE
        u[8:3]   = {2'd0, 1'b0, f3};   // plain store + mem_size
        u[20:15] = rs1;
        u[26:21] = rs2;
        u[33]    = 1'b1;
        u[39]    = 1'b1;               // is_mem
        u[95:64] = imm_s;
      end
      S0_OP_JALR: begin
        u[2:0]   = 3'd1;               // UOP_BRANCH
        u[8:3]   = 6'd1;               // BR_JALR
        u[14:9]  = rd;
        u[20:15] = rs1;
        u[33]    = 1'b1;
        u[40]    = 1'b1;               // is_br
        u[47]    = (rd != 6'd0);
        u[95:64] = imm_i;
      end
      S0_OP_JAL: begin
        u[2:0]   = 3'd1;               // UOP_BRANCH
        u[8:3]   = 6'd0;               // BR_JAL
        u[14:9]  = rd;
        u[33]    = 1'b1;
        u[40]    = 1'b1;
        u[47]    = (rd != 6'd0);
        u[95:64] = imm_j;
      end
      S0_OP_BRANCH: begin
        u[2:0]   = 3'd1;               // UOP_BRANCH
        u[8:3]   = 6'd2;               // BR_COND
        u[20:15] = rs1;
        u[26:21] = rs2;
        u[33]    = 1'b1;
        u[40]    = 1'b1;
        u[61:58] = {1'b0, f3};
        u[95:64] = imm_b;
      end
      default: begin
        u[2:0]   = 3'd5;               // UOP_SYSTEM / passthrough
      end
    endcase

    return u;
  endfunction

  // -------------------------------------------------------------------------
  // 0. Per-Track Flush Isolation & Slot-0 Hook Order Fence Control (P0-1/P0-2)
  // -------------------------------------------------------------------------
  logic s0_eff_flush_c;
  logic tb_eff_flush_c;
  logic s0_hook_inflight_q;
  logic d1d2_busy_w;
  logic s0_hook_fence_c;
  logic d1d2_eff_flush_c;
  logic d3_valid_q;
  logic d3_owner_tb_q;
  logic d3_eff_flush_c;

  assign s0_eff_flush_c   = flush_i || s0_flush_i;
  assign tb_eff_flush_c   = flush_i || tb_flush_i;
  assign s0_hook_fence_c  = s0_hook_inflight_q && d1d2_busy_w;
  assign d1d2_eff_flush_c = flush_i || (s0_hook_fence_c ? s0_flush_i : tb_flush_i);
  assign d3_eff_flush_c   = flush_i || (d3_valid_q && (d3_owner_tb_q ? tb_flush_i : s0_flush_i));

  // -------------------------------------------------------------------------
  // 1. Certified Phase 2A: `mosaic_slot0_hook_cam`
  // -------------------------------------------------------------------------
  logic [3:0]      hk_hit_w;
  logic [3:0][1:0] hk_target_slot_w;
  logic [3:0][9:0] hk_rule_tag_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0][3:0] hk_match_idx_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_slot0_hook_cam u_hook_cam (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .cfg_we_i           (hk_cfg_we_i),
      .cfg_idx_i          (hk_cfg_idx_i),
      .cfg_valid_i        (hk_cfg_valid_i),
      .cfg_mask_i         (hk_cfg_mask_i),
      .cfg_match_i        (hk_cfg_match_i),
      .cfg_target_slot_i  (hk_cfg_target_slot_i),
      .cfg_rule_tag_i     (hk_cfg_rule_tag_i),
      .cfg_allow_u_i      (hk_cfg_allow_u_i),
      .cfg_allow_s_i      (hk_cfg_allow_s_i),
      .cfg_lock_i         (hk_cfg_lock_i),
      .cfg_locked_o       (hk_cfg_locked_o),
      .insn_valid_i       (s0_valid_i),
      .insn_i             (s0_insn_i),
      .priv_i             (s0_priv_i),
      .hook_hit_o         (hk_hit_w),
      .hook_target_slot_o (hk_target_slot_w),
      .hook_rule_tag_o    (hk_rule_tag_w),
      .hook_match_idx_o   (hk_match_idx_w)
  );

  assign s0_hook_hit_o         = hk_hit_w;
  assign s0_hook_target_slot_o = hk_target_slot_w;
  assign s0_hook_rule_tag_o    = hk_rule_tag_w;

  // -------------------------------------------------------------------------
  // 2. Certified Phase 2A: `mosaic_chimera_bndry_predec` (2x 512x64 SRAM)
  // -------------------------------------------------------------------------
  logic       d0_lut_req_w;
  logic [7:0] d0_lut_addr0_w;
  logic [5:0] d0_lut_desc0_w;

  logic                  bp_rd_ready_w;
  logic                  bp_rd_valid_w;
  logic [63:0]           bp_rd_bits_w;
  logic [7:0]            bp_rd_epoch_w;
  logic [2:0]            bp_active_slot_w;
  logic [7:0]            bp_active_epoch_w;
  logic                  bp_repair_ready_w;

  // Trap-2 repair loop latch (connects u_d0_slicer -> u_bndry_predec)
  logic                  rep_pend_v_q;
  logic [LINE_IDX_W-1:0] rep_pend_line_q;
  logic [2:0]            rep_pend_slot_q;
  logic [7:0]            rep_pend_epoch_q;
  logic [63:0]           rep_pend_bits_q;

  logic                  d0_resp_valid_w;
  logic                  d0_repair_valid_w;
  logic [63:0]           d0_repair_bits_w;
  logic [LINE_IDX_W-1:0] d0_meta_line_q;
  logic [63:0]           d0_meta_pc_q;
  logic [2:0]            d0_meta_slot_q;
  logic [7:0]            d0_meta_epoch_q;
  logic [63:0]           d0_meta_strad_pc_q;

  logic                  rep_fire_now_c;
  logic                  rep_drive_v_c;
  logic [LINE_IDX_W-1:0] rep_drive_line_c;
  logic [2:0]            rep_drive_slot_c;
  logic [7:0]            rep_drive_epoch_c;
  logic [63:0]           rep_drive_bits_c;

  assign rep_fire_now_c    = d0_resp_valid_w && d0_repair_valid_w;
  assign rep_drive_v_c     = rep_pend_v_q || rep_fire_now_c;
  assign rep_drive_line_c  = rep_pend_v_q ? rep_pend_line_q  : d0_meta_line_q;
  assign rep_drive_slot_c  = rep_pend_v_q ? rep_pend_slot_q  : d0_meta_slot_q;
  assign rep_drive_epoch_c = rep_pend_v_q ? rep_pend_epoch_q : d0_meta_epoch_q;
  assign rep_drive_bits_c  = rep_pend_v_q ? rep_pend_bits_q  : d0_repair_bits_w;

  mosaic_chimera_bndry_predec #(
      .LINES         (BNDRY_LINES),
      .USE_HARD_SRAM (USE_HARD_SRAM)
  ) u_bndry_predec (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .mode_i              (bp_mode_i),
      .lut_we_i            (bp_lut_we_i),
      .lut_addr_i          (bp_lut_addr_i),
      .lut_wdata_i         (bp_lut_wdata_i),
      .d0_lut_req_i        (d0_lut_req_w),
      .d0_lut_addr0_i      (d0_lut_addr0_w),
      .d0_lut_desc0_o      (d0_lut_desc0_w),
      .refill_valid_i      (bp_refill_valid_i),
      .refill_beat_i       (bp_refill_beat_i),
      .refill_line_idx_i   (bp_refill_line_idx_i),
      .refill_data_i       (bp_refill_data_i),
      .refill_slot_id_i    (bp_refill_slot_id_i),
      .refill_busy_o       (bp_refill_busy_o),
      .refill_ready_o      (bp_refill_ready_o),
      .refill_drop_o       (bp_refill_drop_o),
      .refill_commit_o     (bp_refill_commit_o),
      .slot_switch_i       (bp_slot_switch_i),
      .slot_switch_id_i    (bp_slot_switch_id_i),
      .flush_all_i         (bp_flush_all_i),
      .smc_inv_valid_i     (bp_smc_inv_valid_i),
      .smc_inv_line_idx_i  (bp_smc_inv_line_idx_i),
      .repair_valid_i      (rep_drive_v_c),
      .repair_line_idx_i   (rep_drive_line_c),
      .repair_slot_id_i    (rep_drive_slot_c),
      .repair_epoch_i      (rep_drive_epoch_c),
      .repair_bndry_bits_i (rep_drive_bits_c),
      .repair_ready_o      (bp_repair_ready_w),
      .rd_en_i             (tb_bndry_rd_en_i),
      .rd_line_idx_i       (tb_bndry_rd_line_idx_i),
      .rd_slot_id_i        (tb_bndry_rd_slot_id_i),
      .rd_ready_o          (bp_rd_ready_w),
      .rd_valid_o          (bp_rd_valid_w),
      .rd_bndry_bits_o     (bp_rd_bits_w),
      .rd_epoch_o          (bp_rd_epoch_w),
      .active_slot_id_o    (bp_active_slot_w),
      .active_epoch_o      (bp_active_epoch_w)
  );

  assign bp_active_slot_id_o = bp_active_slot_w;
  assign bp_active_epoch_o   = bp_active_epoch_w;
  assign tb_bndry_rd_ready_o = bp_rd_ready_w;
  assign tb_bndry_rd_valid_o = bp_rd_valid_w;
  assign tb_bndry_rd_bits_o  = bp_rd_bits_w;
  assign tb_bndry_rd_epoch_o = bp_rd_epoch_w;

  // 1-line coherent boundary cache (zero-bubble multi-slice streaming within 64B line)
  logic                  bndry_rd_pend_q;
  logic [LINE_IDX_W-1:0] bndry_rd_line_q;
  logic [2:0]            bndry_rd_slot_q;

  logic                  bndry_cur_v_q;
  logic [LINE_IDX_W-1:0] bndry_cur_line_q;
  logic [2:0]            bndry_cur_slot_q;
  logic [7:0]            bndry_cur_epoch_q;
  logic [63:0]           bndry_cur_bits_q;

  logic bndry_cur_kill_c;
  assign bndry_cur_kill_c = bp_flush_all_i || bp_slot_switch_i ||
                            (bp_smc_inv_valid_i && (bp_smc_inv_line_idx_i == bndry_cur_line_q)) ||
                            (bp_refill_valid_i && (bp_refill_beat_i == 2'd0) &&
                             (bp_refill_slot_id_i == bp_active_slot_w) &&
                             (bp_refill_line_idx_i == bndry_cur_line_q));

  always_ff @(posedge clk_i) begin : ff_bndry_cache_and_rep
    if (!rst_n_i) begin
      bndry_rd_pend_q   <= 1'b0;
      bndry_rd_line_q   <= '0;
      bndry_rd_slot_q   <= 3'd0;
      bndry_cur_v_q     <= 1'b0;
      bndry_cur_line_q  <= '0;
      bndry_cur_slot_q  <= 3'd0;
      bndry_cur_epoch_q <= 8'd0;
      bndry_cur_bits_q  <= 64'd0;
      rep_pend_v_q      <= 1'b0;
      rep_pend_line_q   <= '0;
      rep_pend_slot_q   <= 3'd0;
      rep_pend_epoch_q  <= 8'd0;
      rep_pend_bits_q   <= 64'd0;
    end else begin
      // Track 1-cycle boundary read metadata
      bndry_rd_pend_q <= tb_bndry_rd_en_i && bp_rd_ready_w && !bp_flush_all_i && !bp_slot_switch_i;
      if (tb_bndry_rd_en_i && bp_rd_ready_w) begin
        bndry_rd_line_q <= tb_bndry_rd_line_idx_i;
        bndry_rd_slot_q <= tb_bndry_rd_slot_id_i;
      end

      // Coherent 1-line boundary cache update
      if (bp_flush_all_i || bp_slot_switch_i) begin
        bndry_cur_v_q <= 1'b0;
      end else if (bndry_rd_pend_q && bp_rd_valid_w &&
                   !(bp_smc_inv_valid_i && (bp_smc_inv_line_idx_i == bndry_rd_line_q)) &&
                   !(bp_refill_valid_i && (bp_refill_beat_i == 2'd0) &&
                     (bp_refill_slot_id_i == bp_active_slot_w) &&
                     (bp_refill_line_idx_i == bndry_rd_line_q))) begin
        bndry_cur_v_q     <= 1'b1;
        bndry_cur_line_q  <= bndry_rd_line_q;
        bndry_cur_slot_q  <= bndry_rd_slot_q;
        bndry_cur_epoch_q <= bp_rd_epoch_w;
        bndry_cur_bits_q  <= bp_rd_bits_w;
      end else if (bndry_cur_kill_c) begin
        bndry_cur_v_q <= 1'b0;
      end else if (rep_drive_v_c && bp_repair_ready_w &&
                   bndry_cur_v_q && (rep_drive_line_c == bndry_cur_line_q) &&
                   (rep_drive_slot_c == bndry_cur_slot_q) &&
                   (rep_drive_epoch_c == bp_active_epoch_w)) begin
        bndry_cur_bits_q <= rep_drive_bits_c;
      end

      // Trap-2 repair retry latch (Track B isolated flush)
      if (tb_eff_flush_c || bp_flush_all_i || bp_slot_switch_i) begin
        rep_pend_v_q <= 1'b0;
      end else if (rep_pend_v_q) begin
        if (bp_repair_ready_w) begin
          rep_pend_v_q <= 1'b0;
        end
      end else if (rep_fire_now_c && !bp_repair_ready_w) begin
        rep_pend_v_q     <= 1'b1;
        rep_pend_line_q  <= d0_meta_line_q;
        rep_pend_slot_q  <= d0_meta_slot_q;
        rep_pend_epoch_q <= d0_meta_epoch_q;
        rep_pend_bits_q  <= d0_repair_bits_w;
      end
    end
  end

  // Select live boundary bits for u_d0_slicer
  logic        d0_bndry_v_c;
  logic [63:0] d0_bndry_bits_c;
  logic [7:0]  d0_req_epoch_c;

  always_comb begin : comb_d0_bndry_sel
    if (tb_use_ext_bndry_i) begin
      d0_bndry_v_c    = tb_ext_bndry_valid_i;
      d0_bndry_bits_c = tb_ext_bndry_bits_i;
      d0_req_epoch_c  = bp_active_epoch_w;
    end else if (bndry_rd_pend_q && bp_rd_valid_w &&
                 (bndry_rd_line_q == tb_line_idx_i) &&
                 (bndry_rd_slot_q == tb_slot_id_i)) begin
      d0_bndry_v_c    = 1'b1;
      d0_bndry_bits_c = bp_rd_bits_w;
      d0_req_epoch_c  = bp_rd_epoch_w;
    end else if (bndry_cur_v_q && !bndry_cur_kill_c &&
                 (bndry_cur_line_q == tb_line_idx_i) &&
                 (bndry_cur_slot_q == tb_slot_id_i)) begin
      d0_bndry_v_c    = 1'b1;
      d0_bndry_bits_c = bndry_cur_bits_q;
      d0_req_epoch_c  = bndry_cur_epoch_q;
    end else begin
      d0_bndry_v_c    = 1'b0;
      d0_bndry_bits_c = 64'd0;
      d0_req_epoch_c  = bp_active_epoch_w;
    end
  end

  // -------------------------------------------------------------------------
  // 3. Certified Phase 2A: `mosaic_chimera_d0_slicer`
  // -------------------------------------------------------------------------
  logic             d0_busy_w;
  logic             d0_resp_ready_c;
  logic [3:0]       d0_out_valid_w;
  logic [3:0]       d0_out_straddled_w;
  logic [3:0][5:0]  d0_out_off_w;
  logic [3:0][3:0]  d0_out_len_w;
  logic [3:0][127:0] d0_out_bytes_w;

  mosaic_chimera_d0_slicer u_d0_slicer (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .req_valid_i           (tb_req_valid_i),
      .resp_ready_i          (d0_resp_ready_c),
      .flush_i               (tb_eff_flush_c),
      .busy_o                (d0_busy_w),
      .resp_valid_o          (d0_resp_valid_w),
      .line_data_i           (tb_line_data_i),
      .pc_off_i              (tb_pc_off_i),
      .bndry_valid_i         (d0_bndry_v_c),
      .bndry_bits_i          (d0_bndry_bits_c),
      .mode_i                (bp_mode_i),
      .endian_swap_i         (tb_endian_swap_i),
      .lut_rd_req_o          (d0_lut_req_w),
      .lut_rd_addr0_o        (d0_lut_addr0_w),
      .lut_rd_desc0_i        (d0_lut_desc0_w),
      .prev_straddle_valid_i (tb_prev_strad_valid_i),
      .prev_straddle_bytes_i (tb_prev_strad_bytes_i),
      .prev_straddle_len_i   (tb_prev_strad_len_i),
      .prev_straddle_need_i  (tb_prev_strad_need_i),
      .out_valid_o           (d0_out_valid_w),
      .out_straddled_o       (d0_out_straddled_w),
      .out_off_o             (d0_out_off_w),
      .out_len_o             (d0_out_len_w),
      .out_bytes_o           (d0_out_bytes_w),
      .next_off_o            (tb_d0_next_off_o),
      .line_done_o           (tb_d0_line_done_o),
      .straddle_valid_o      (tb_d0_strad_valid_o),
      .straddle_bytes_o      (tb_d0_strad_bytes_o),
      .straddle_len_o        (tb_d0_strad_len_o),
      .straddle_need_o       (tb_d0_strad_need_o),
      .repair_valid_o        (d0_repair_valid_w),
      .repair_bndry_bits_o   (d0_repair_bits_w)
  );

  assign tb_d0_busy_o         = d0_busy_w;
  assign tb_d0_resp_valid_o   = d0_resp_valid_w;
  assign tb_d0_repair_valid_o = d0_repair_valid_w;
  assign tb_d0_repair_bits_o  = d0_repair_bits_w;
  for (genvar lb = 0; lb < 4; lb = lb + 1) begin : g_tb_d0_byte0
    assign tb_d0_lane_byte0_o[lb] = d0_out_bytes_w[lb][7:0];
  end

  // Capture line/slot/epoch metadata when u_d0_slicer accepts a request
  always_ff @(posedge clk_i) begin : ff_d0_meta
    if (!rst_n_i) begin
      d0_meta_line_q     <= '0;
      d0_meta_pc_q       <= 64'd0;
      d0_meta_slot_q     <= 3'd1;
      d0_meta_epoch_q    <= 8'd0;
      d0_meta_strad_pc_q <= 64'd0;
    end else if (!tb_eff_flush_c && tb_req_valid_i && !d0_busy_w) begin
      d0_meta_line_q     <= tb_line_idx_i;
      d0_meta_pc_q       <= tb_line_pc_i;
      d0_meta_slot_q     <= tb_slot_id_i;
      d0_meta_epoch_q    <= d0_req_epoch_c;
      d0_meta_strad_pc_q <= tb_prev_strad_pc_i;
    end
  end

  // -------------------------------------------------------------------------
  // 4. Certified Phase 2A: `mosaic_chimera_microstate` (PAYLOAD_W = 132)
  // -------------------------------------------------------------------------
  logic [3:0]         d0_cons_q;
  logic [3:0]         d0_feed_v_c;
  logic [3:0][63:0]   d0_lane_pc_c;
  logic [3:0][131:0]  d0_lane_pay_c;

  logic               ms_advance_c;
  logic [3:0]         ms_consumed_mask_w;
  logic [3:0]         ms_out_valid_w;
  logic [3:0][63:0]   ms_out_pc_w;
  logic [3:0][131:0]  ms_out_payload_w;
  logic [3:0]         ms_bd_slot_w;
  logic [3:0][2:0]    ms_srat_src0_phys_w;
  logic [3:0][2:0]    ms_srat_src1_phys_w;
  logic [3:0][2:0]    ms_srat_dst_phys_w;
  logic [3:0]         ms_out_pred_en_w;
  logic [3:0][3:0]    ms_out_pred_cond_w;
  logic [3:0]         ms_out_pred_pol_w;
  logic [2:0]         ms_s1_slot_q;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0][1:0]    unused_ms_srat_src0_tag_w;
  logic [15:0]        unused_ms_srat_tag_word_w;
  logic [7:0][2:0]    unused_ms_srat_reg_map_w;
  logic [3:0]         unused_ms_pred_cond_w;
  logic [3:0][63:0]   unused_ms_bd_br_pc_w;
  logic               unused_ms_defer_bd_done_w;
  logic [63:0]        unused_ms_defer_pc_w;
  logic [131:0]       unused_ms_defer_pay_w;
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin : comb_d0_to_ms
    d0_feed_v_c = d0_resp_valid_w ? (d0_out_valid_w & ~d0_cons_q) : 4'b0000;
    for (int l = 0; l < 4; l = l + 1) begin
      d0_lane_pc_c[l]  = d0_out_straddled_w[l] ? d0_meta_strad_pc_q
                                               : (d0_meta_pc_q + {58'd0, d0_out_off_w[l]});
      d0_lane_pay_c[l] = {d0_out_len_w[l], d0_out_bytes_w[l]};
    end
  end

  mosaic_chimera_microstate #(
      .LANES     (4),
      .NUM_CKPT  (4),
      .PC_W      (64),
      .PAYLOAD_W (132)
  ) u_microstate (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .advance_i             (ms_advance_c),
      .flush_i               (tb_eff_flush_c),
      .out_accept_cnt_i      (3'd4),
      .ckpt_save_i           (ms_ckpt_save_i),
      .ckpt_save_id_i        (ms_ckpt_save_id_i),
      .ckpt_save_lane_en_i   (ms_ckpt_save_lane_en_i),
      .ckpt_save_lane_i      (ms_ckpt_save_lane_i),
      .ckpt_restore_i        (ms_ckpt_restore_i),
      .ckpt_restore_id_i     (ms_ckpt_restore_id_i),
      .lane_valid_i          (d0_feed_v_c),
      .srat_op_i             (ms_srat_op_i),
      .srat_idx_i            (ms_srat_idx_i),
      .srat_tag_i            (ms_srat_tag_i),
      .srat_src0_idx_i       (ms_srat_src0_idx_i),
      .srat_src1_idx_i       (ms_srat_src1_idx_i),
      .srat_src0_phys_o      (ms_srat_src0_phys_w),
      .srat_src1_phys_o      (ms_srat_src1_phys_w),
      .srat_dst_phys_o       (ms_srat_dst_phys_w),
      .srat_src0_tag_o       (unused_ms_srat_src0_tag_w),
      .srat_top_o            (ms_srat_top_o),
      .srat_tag_word_o       (unused_ms_srat_tag_word_w),
      .srat_reg_map_o        (unused_ms_srat_reg_map_w),
      .pred_load_i           (ms_pred_load_i),
      .pred_load_cnt_i       (ms_pred_load_cnt_i),
      .pred_load_mask_i      (ms_pred_load_mask_i),
      .pred_load_cond_i      (ms_pred_load_cond_i),
      .out_pred_en_o         (ms_out_pred_en_w),
      .out_pred_cond_o       (ms_out_pred_cond_w),
      .out_pred_pol_o        (ms_out_pred_pol_w),
      .pred_mask_o           (ms_pred_mask_o),
      .pred_cnt_o            (ms_pred_cnt_o),
      .pred_cond_o           (unused_ms_pred_cond_w),
      .has_delay_slot_i      (ms_has_delay_slot_i),
      .in_is_branch_i        (ms_in_is_branch_i),
      .in_pc_i               (d0_lane_pc_c),
      .in_payload_i          (d0_lane_pay_c),
      .consumed_mask_o       (ms_consumed_mask_w),
      .out_valid_o           (ms_out_valid_w),
      .out_pc_o              (ms_out_pc_w),
      .out_payload_o         (ms_out_payload_w),
      .bd_slot_o             (ms_bd_slot_w),
      .bd_branch_pc_o        (unused_ms_bd_br_pc_w),
      .out_bd_illegal_slot_o (ms_bd_illegal_slot_o),
      .defer_valid_o         (ms_defer_valid_o),
      .defer_bd_done_o       (unused_ms_defer_bd_done_w),
      .defer_pc_o            (unused_ms_defer_pc_w),
      .defer_payload_o       (unused_ms_defer_pay_w)
  );

  // -------------------------------------------------------------------------
  // 5. Slot-0 Native Bypass & Lossless Escapement Hook Redirect Sequencer
  // -------------------------------------------------------------------------
  logic [3:0]        s0_done_q;
  logic [3:0]        s0_rem_v_c;
  logic [3:0]        s0_rem_hit_c;
  logic              s0_send_native_c;
  logic [3:0]        s0_native_mask_c;
  logic              s0_send_hook_c;
  logic [3:0]        s0_hook_mask_c;
  logic [1:0]        s0_hook_slot_c;
  logic [3:0][111:0] s0_uop_c;
  logic              d3_accept_s0_c;
  logic              d1d2_in_ready_w;

  always_comb begin : comb_s0_decode_and_hook
    logic       first_is_hook;
    logic [1:0] first_idx;
    logic       found_first;
    logic [1:0] tgt_slot;
    logic       stop_scan;

    s0_rem_v_c       = s0_valid_i & ~s0_done_q;
    s0_rem_hit_c     = s0_rem_v_c & hk_hit_w;
    s0_send_native_c = 1'b0;
    s0_native_mask_c = 4'b0000;
    s0_send_hook_c   = 1'b0;
    s0_hook_mask_c   = 4'b0000;
    s0_hook_slot_c   = 2'd1;
    first_is_hook    = 1'b0;
    first_idx        = 2'd0;
    found_first      = 1'b0;
    tgt_slot         = 2'd1;
    stop_scan        = 1'b0;

    for (int l = 0; l < 4; l = l + 1) begin
      s0_uop_c[l] = s0_use_ext_uop_i ? s0_ext_uop_i[l]
                                     : decode_slot0_native(s0_insn_i[l], s0_len_i[l]);
    end

    if ((|s0_rem_v_c) && !s0_hook_fence_c && !s0_eff_flush_c) begin
      if (s0_rem_hit_c == 4'b0000) begin
        // 1-cycle native Slot-0 fast path (zero hook hits!)
        s0_send_native_c = 1'b1;
        s0_native_mask_c = s0_rem_v_c;
      end else begin
        // Ordered split: emit contiguous prefix before hook, OR contiguous same-slot hooks
        found_first   = 1'b0;
        first_is_hook = 1'b0;
        first_idx     = 2'd0;
        for (int l = 0; l < 4; l = l + 1) begin
          if (!found_first && s0_rem_v_c[l]) begin
            found_first   = 1'b1;
            first_idx     = 2'(l);
            first_is_hook = s0_rem_hit_c[l];
          end
        end

        if (!first_is_hook) begin
          s0_send_native_c = 1'b1;
          stop_scan        = 1'b0;
          for (int l = 0; l < 4; l = l + 1) begin
            if (!stop_scan && (2'(l) >= first_idx) && s0_rem_v_c[l]) begin
              if (s0_rem_hit_c[l]) begin
                stop_scan = 1'b1;
              end else begin
                s0_native_mask_c[l] = 1'b1;
              end
            end
          end
        end else begin
          s0_send_hook_c = 1'b1;
          tgt_slot       = hk_target_slot_w[first_idx];
          s0_hook_slot_c = tgt_slot;
          stop_scan      = 1'b0;
          for (int l = 0; l < 4; l = l + 1) begin
            if (!stop_scan && (2'(l) >= first_idx) && s0_rem_v_c[l]) begin
              if (s0_rem_hit_c[l] && (hk_target_slot_w[l] == tgt_slot)) begin
                s0_hook_mask_c[l] = 1'b1;
              end else begin
                stop_scan = 1'b1;
              end
            end
          end
        end
      end
    end
  end

  logic s0_step_accepted_c;
  logic [3:0] s0_step_mask_c;
  logic s0_bundle_done_c;

  // P0-1/P0-2: Drain u_d1_d2 before injecting a Slot-0 hook so Track B uops never
  // interleave with T0 hook uops (critical in SMT mode) and T0 younger lanes never overtake!
`ifdef MOSAIC_FEV31_MUTANT_HOOK_LOST
  // NEGATIVE CONTROL: drops hooked Slot-0 instructions without redirecting into u_d1_d2
  /* verilator lint_off UNUSEDSIGNAL */
  logic s0_hook_can_inject_c;
  /* verilator lint_on UNUSEDSIGNAL */
  assign s0_hook_can_inject_c = d1d2_in_ready_w && !d1d2_busy_w;
  assign s0_hook_redirect_o   = 1'b0;
  assign s0_step_accepted_c   = (s0_send_native_c && d3_accept_s0_c) || s0_send_hook_c;
`else
  logic s0_hook_can_inject_c;
  assign s0_hook_can_inject_c = d1d2_in_ready_w && !d1d2_busy_w;
  assign s0_hook_redirect_o   = s0_send_hook_c && s0_hook_can_inject_c && !s0_eff_flush_c;
  assign s0_step_accepted_c   = (s0_send_native_c && d3_accept_s0_c) ||
                                (s0_send_hook_c && s0_hook_can_inject_c);
`endif

  assign s0_step_mask_c   = s0_send_native_c ? s0_native_mask_c :
                            (s0_send_hook_c  ? s0_hook_mask_c   : 4'b0000);
  assign s0_bundle_done_c = ((s0_rem_v_c & ~s0_step_mask_c) == 4'b0000);
  assign s0_ready_o       = !s0_eff_flush_c && !s0_hook_fence_c &&
                            ((s0_valid_i == 4'b0000) || (s0_step_accepted_c && s0_bundle_done_c));

  always_ff @(posedge clk_i) begin : ff_s0_hook_done
    if (!rst_n_i) begin
      s0_done_q          <= 4'b0000;
      s0_hook_inflight_q <= 1'b0;
    end else if (s0_eff_flush_c) begin
      s0_done_q          <= 4'b0000;
      s0_hook_inflight_q <= 1'b0;
    end else begin
      if (s0_hook_redirect_o) begin
        s0_hook_inflight_q <= 1'b1;
      end else if (!d1d2_busy_w) begin
        s0_hook_inflight_q <= 1'b0;
      end
      if (s0_step_accepted_c) begin
        if (s0_bundle_done_c) begin
          s0_done_q <= 4'b0000;
        end else begin
          s0_done_q <= s0_done_q | s0_step_mask_c;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // 6. New Phase 2B: `mosaic_chimera_d1_d2_pipe` (4x 512x64 SRAM)
  // -------------------------------------------------------------------------
  logic               d1d2_take_hook_c;
  logic               d1d2_accept_tb_c;
  logic [3:0]         d1d2_in_valid_c;
  logic [3:0][63:0]   d1d2_in_pc_c;
  logic [3:0][3:0]    d1d2_in_len_c;
  logic [3:0][127:0]  d1d2_in_bytes_c;
  logic [2:0]         d1d2_in_slot_c;
  logic [3:0]         d1d2_in_pred_en_c;
  logic [3:0][3:0]    d1d2_in_pred_cond_c;
  logic [3:0]         d1d2_in_pred_pol_c;
  logic [3:0][2:0]    d1d2_in_srat_src0_c;
  logic [3:0][2:0]    d1d2_in_srat_src1_c;
  logic [3:0][2:0]    d1d2_in_srat_dst_c;
  logic [3:0]         d1d2_in_bd_slot_c;

  logic               d1d2_out_ready_c;
  logic [3:0]         d1d2_out_valid_w;
  logic [3:0][111:0]  d1d2_out_uop_w;
  logic [3:0][63:0]   d1d2_out_pc_w;
  logic [3:0]         d1d2_out_mfirst_w;
  logic [3:0]         d1d2_out_mlast_w;
  logic [2:0]         d1d2_out_slot_id_w;
  logic [3:0]         d1d2_out_trap_w;

`ifdef MOSAIC_FEV31_MUTANT_HOOK_LOST
  assign d1d2_take_hook_c = 1'b0;
`else
  assign d1d2_take_hook_c = s0_send_hook_c && !d1d2_busy_w;
`endif
  assign d1d2_accept_tb_c = d1d2_in_ready_w && !s0_send_hook_c && !s0_hook_fence_c && !tb_eff_flush_c;

  // Microstate & D0 backpressure wiring (Track B isolated flush)
  assign ms_advance_c    = !tb_eff_flush_c && ((ms_out_valid_w == 4'b0000) || d1d2_accept_tb_c) &&
                           ((|d0_feed_v_c) || (|ms_out_valid_w));
  assign d0_resp_ready_c = !tb_eff_flush_c && (!d0_resp_valid_w ||
                           (d0_feed_v_c == 4'b0000) ||
                           (ms_advance_c && ((d0_feed_v_c & ~ms_consumed_mask_w) == 4'b0000)));

  always_ff @(posedge clk_i) begin : ff_d0_ms_ctrl
    if (!rst_n_i) begin
      d0_cons_q    <= 4'b0000;
      ms_s1_slot_q <= 3'd1;
    end else if (tb_eff_flush_c) begin
      d0_cons_q    <= 4'b0000;
      ms_s1_slot_q <= 3'd1;
    end else begin
      if (ms_advance_c) begin
        if (|d0_feed_v_c) begin
          ms_s1_slot_q <= d0_meta_slot_q;
        end
        if ((d0_feed_v_c & ~ms_consumed_mask_w) == 4'b0000) begin
          d0_cons_q <= 4'b0000;
        end else begin
          d0_cons_q <= d0_cons_q | ms_consumed_mask_w;
        end
      end
    end
  end

  always_comb begin : comb_d1d2_in_mux
    if (d1d2_take_hook_c) begin
      d1d2_in_valid_c     = s0_hook_mask_c;
      d1d2_in_pc_c        = s0_pc_i;
      d1d2_in_len_c       = s0_len_i;
      for (int l = 0; l < 4; l = l + 1) begin
        d1d2_in_bytes_c[l] = {96'd0, s0_insn_i[l]};
      end
      d1d2_in_slot_c      = {1'b0, s0_hook_slot_c};
      d1d2_in_pred_en_c   = 4'b0000;
      d1d2_in_pred_cond_c = '0;
      d1d2_in_pred_pol_c  = 4'b0000;
      d1d2_in_srat_src0_c = '0;
      d1d2_in_srat_src1_c = '0;
      d1d2_in_srat_dst_c  = '0;
      d1d2_in_bd_slot_c   = 4'b0000;
    end else begin
      d1d2_in_valid_c     = (!s0_send_hook_c && !s0_hook_fence_c && !tb_eff_flush_c)
                            ? ms_out_valid_w : 4'b0000;
      d1d2_in_pc_c        = ms_out_pc_w;
      for (int l = 0; l < 4; l = l + 1) begin
        d1d2_in_bytes_c[l] = ms_out_payload_w[l][127:0];
        d1d2_in_len_c[l]   = ms_out_payload_w[l][131:128];
      end
      d1d2_in_slot_c      = ms_s1_slot_q;
      d1d2_in_pred_en_c   = ms_out_pred_en_w;
      d1d2_in_pred_cond_c = ms_out_pred_cond_w;
      d1d2_in_pred_pol_c  = ms_out_pred_pol_w;
      d1d2_in_srat_src0_c = ms_srat_src0_phys_w;
      d1d2_in_srat_src1_c = ms_srat_src1_phys_w;
      d1d2_in_srat_dst_c  = ms_srat_dst_phys_w;
      d1d2_in_bd_slot_c   = ms_bd_slot_w;
    end
  end

  mosaic_chimera_d1_d2_pipe #(
      .USE_HARD_SRAM (USE_HARD_SRAM),
      .L0_WAYS       (D1D2_L0_WAYS)
  ) u_d1_d2 (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .flush_i             (d1d2_eff_flush_c),
      .slot_cfg_we_i       (d1_slot_cfg_we_i),
      .slot_cfg_id_i       (d1_slot_cfg_id_i),
      .slot_cfg_byte_sel_i (d1_slot_cfg_byte_sel_i),
      .slot_cfg_shift_i    (d1_slot_cfg_shift_i),
      .slot_cfg_mask_i     (d1_slot_cfg_mask_i),
      .l1_cfg_clear_i      (d1_l1_cfg_clear_i),
      .l1_cfg_we_i         (d1_l1_cfg_we_i),
      .l1_cfg_addr_i       (d1_l1_cfg_addr_i),
      .l1_cfg_valid_i      (d1_l1_cfg_valid_i),
      .l1_cfg_uop_cnt_i    (d1_l1_cfg_uop_cnt_i),
      .l1_cfg_tpl_page_i   (d1_l1_cfg_tpl_page_i),
      .cam_cfg_we_i        (d1_cam_cfg_we_i),
      .cam_cfg_idx_i       (d1_cam_cfg_idx_i),
      .cam_cfg_valid_i     (d1_cam_cfg_valid_i),
      .cam_cfg_mask_i      (d1_cam_cfg_mask_i),
      .cam_cfg_match_i     (d1_cam_cfg_match_i),
      .cam_cfg_desc_idx_i  (d1_cam_cfg_desc_idx_i),
      .cam_cfg_uop_cnt_i   (d1_cam_cfg_uop_cnt_i),
      .tpl_cfg_we_i        (d1_tpl_cfg_we_i),
      .tpl_cfg_addr_i      (d1_tpl_cfg_addr_i),
      .tpl_cfg_wdata_i     (d1_tpl_cfg_wdata_i),
      .fmt_cfg_we_i        (d1_fmt_cfg_we_i),
      .fmt_cfg_idx_i       (d1_fmt_cfg_idx_i),
      .fmt_cfg_data_i      (d1_fmt_cfg_data_i),
      .in_valid_i          (d1d2_in_valid_c),
      .in_pc_i             (d1d2_in_pc_c),
      .in_len_i            (d1d2_in_len_c),
      .in_bytes_i          (d1d2_in_bytes_c),
      .slot_id_i           (d1d2_in_slot_c),
      .in_pred_en_i        (d1d2_in_pred_en_c),
      .in_pred_cond_i      (d1d2_in_pred_cond_c),
      .in_pred_pol_i       (d1d2_in_pred_pol_c),
      .in_srat_src0_phys_i (d1d2_in_srat_src0_c),
      .in_srat_src1_phys_i (d1d2_in_srat_src1_c),
      .in_srat_dst_phys_i  (d1d2_in_srat_dst_c),
      .in_bd_slot_i        (d1d2_in_bd_slot_c),
      .in_ready_o          (d1d2_in_ready_w),
      .out_ready_i         (d1d2_out_ready_c),
      .out_valid_o         (d1d2_out_valid_w),
      .out_uop_o           (d1d2_out_uop_w),
      .out_pc_o            (d1d2_out_pc_w),
      .out_mfirst_o        (d1d2_out_mfirst_w),
      .out_mlast_o         (d1d2_out_mlast_w),
      .out_slot_id_o       (d1d2_out_slot_id_w),
      .out_trap_o          (d1d2_out_trap_w),
      .busy_o              (d1d2_busy_w)
  );

  // -------------------------------------------------------------------------
  // 7. New Phase 2B: Shared `mosaic_chimera_d3_fuser` + Dual-Track SMT Mode
  // -------------------------------------------------------------------------
  logic              d3_in_ready_w;
  logic              arb_tb_prio_q;
  logic              d3_sel_tb_c;
  logic [3:0]        d3_in_valid_c;
  logic [3:0][111:0] d3_in_uop_c;
  logic [3:0][63:0]  d3_in_pc_c;
  logic [3:0]        d3_in_mfirst_c;
  logic [3:0]        d3_in_mlast_c;
  logic [2:0]        d3_in_slot_c;
  logic [3:0]        d3_in_trap_c;

  logic s0_wants_d3_c;
  logic tb_wants_d3_c;

  assign s0_wants_d3_c = s0_send_native_c;
  assign tb_wants_d3_c = (s0_hook_fence_c || !smt_coexec_en_i) && (|d1d2_out_valid_w);

  always_comb begin : comb_d3_arb
    if (s0_hook_fence_c) begin
      // P0-1/P0-2: Thread 0 owns u_d1_d2 for its redirected hook -> route exclusively to T0 u_d3_fuser!
      d3_sel_tb_c      = 1'b1;
      d3_accept_s0_c   = 1'b0;
      d1d2_out_ready_c = d3_in_ready_w;
    end else if (smt_coexec_en_i) begin
      // Dual-track concurrent mode: Track A owns u_d3_fuser, Track B streams on smt_t1_out_*
      d3_sel_tb_c      = 1'b0;
      d3_accept_s0_c   = d3_in_ready_w;
      d1d2_out_ready_c = smt_t1_out_ready_i;
    end else begin
      // Shared-track mode: fair round-robin arbitration into shared u_d3_fuser
      if (s0_wants_d3_c && tb_wants_d3_c) begin
        d3_sel_tb_c = arb_tb_prio_q;
      end else begin
        d3_sel_tb_c = tb_wants_d3_c;
      end
      d3_accept_s0_c   = d3_in_ready_w && !d3_sel_tb_c;
      d1d2_out_ready_c = d3_in_ready_w && d3_sel_tb_c;
    end

    if (d3_sel_tb_c) begin
      d3_in_valid_c  = d1d2_out_valid_w;
      d3_in_uop_c    = d1d2_out_uop_w;
      d3_in_pc_c     = d1d2_out_pc_w;
      d3_in_mfirst_c = d1d2_out_mfirst_w;
      d3_in_mlast_c  = d1d2_out_mlast_w;
      d3_in_slot_c   = d1d2_out_slot_id_w;
      d3_in_trap_c   = d1d2_out_trap_w;
    end else begin
      d3_in_valid_c  = s0_send_native_c ? s0_native_mask_c : 4'b0000;
      d3_in_uop_c    = s0_uop_c;
      d3_in_pc_c     = s0_pc_i;
      d3_in_mfirst_c = s0_send_native_c ? s0_native_mask_c : 4'b0000;
      d3_in_mlast_c  = s0_send_native_c ? s0_native_mask_c : 4'b0000;
      d3_in_slot_c   = 3'd0;
      d3_in_trap_c   = 4'b0000;
    end
  end

  always_ff @(posedge clk_i) begin : ff_d3_arb_rr
    if (!rst_n_i) begin
      arb_tb_prio_q <= 1'b0;
      d3_valid_q    <= 1'b0;
      d3_owner_tb_q <= 1'b0;
    end else begin
      if (flush_i) begin
        arb_tb_prio_q <= 1'b0;
      end else if (!smt_coexec_en_i && !s0_hook_fence_c && s0_wants_d3_c && tb_wants_d3_c && d3_in_ready_w) begin
        arb_tb_prio_q <= ~arb_tb_prio_q;
      end

      if (d3_eff_flush_c) begin
        d3_valid_q    <= 1'b0;
        d3_owner_tb_q <= 1'b0;
      end else if (d3_in_ready_w) begin
        d3_valid_q    <= |d3_in_valid_c;
        d3_owner_tb_q <= (|d3_in_valid_c) && d3_sel_tb_c && !s0_hook_fence_c;
      end
    end
  end

  mosaic_chimera_d3_fuser u_d3_fuser (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .flush_i            (d3_eff_flush_c),
      .fuse_en_i          (d3_fuse_en_i),
      .sp_reg_id_i        (d3_sp_reg_id_i),
      .in_valid_i         (d3_in_valid_c),
      .in_uop_i           (d3_in_uop_c),
      .in_pc_i            (d3_in_pc_c),
      .in_mfirst_i        (d3_in_mfirst_c),
      .in_mlast_i         (d3_in_mlast_c),
      .in_slot_id_i       (d3_in_slot_c),
      .in_trap_i          (d3_in_trap_c),
      .in_ready_o         (d3_in_ready_w),
      .out_ready_i        (out_ready_i),
      .out_valid_o        (out_valid_o),
      .out_uop_o          (out_uop_o),
      .out_pc_o           (out_pc_o),
      .out_mfirst_o       (out_mfirst_o),
      .out_mlast_o        (out_mlast_o),
      .out_fused_o        (out_fused_o),
      .out_sec_pc_delta_o (out_sec_pc_delta_o),
      .out_slot_id_o      (out_slot_id_o),
      .out_trap_o         (out_trap_o),
      .fused_cnt_o        (out_fused_cnt_o),
      .elided_cnt_o       (out_elided_cnt_o)
  );

  // Secondary SMT Thread-1 direct output (active ONLY when smt_coexec_en_i && !s0_hook_fence_c!)
  logic smt_t1_en_c;
  assign smt_t1_en_c          = smt_coexec_en_i && !s0_hook_fence_c;
  assign smt_t1_out_valid_o   = smt_t1_en_c ? d1d2_out_valid_w   : 4'b0000;
  assign smt_t1_out_uop_o     = smt_t1_en_c ? d1d2_out_uop_w     : '0;
  assign smt_t1_out_pc_o      = smt_t1_en_c ? d1d2_out_pc_w      : '0;
  assign smt_t1_out_mfirst_o  = smt_t1_en_c ? d1d2_out_mfirst_w  : 4'b0000;
  assign smt_t1_out_mlast_o   = smt_t1_en_c ? d1d2_out_mlast_w   : 4'b0000;
  assign smt_t1_out_slot_id_o = smt_t1_en_c ? d1d2_out_slot_id_w : 3'd0;
  assign smt_t1_out_trap_o    = smt_t1_en_c ? d1d2_out_trap_w    : 4'b0000;

  assign pipe_busy_o = d0_busy_w || d0_resp_valid_w || (|ms_out_valid_w) ||
                       d1d2_busy_w || (|out_valid_o) || rep_pend_v_q || (|s0_done_q) ||
                       s0_hook_inflight_q;

endmodule : mosaic_chimera_v31_fe_top

`default_nettype wire
`endif // MOSAIC_CHIMERA_V31_FE_TOP_SV_
