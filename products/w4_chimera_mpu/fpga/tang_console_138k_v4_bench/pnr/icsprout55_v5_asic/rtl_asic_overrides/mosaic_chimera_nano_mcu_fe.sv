// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_chimera_nano_mcu_fe.sv -- Ultra-Lean Area-Bounded Chimera-Nano MCU
//                                  Generic Programmable Frontend.
//
// Purpose-built for MCU-class cores (`W1-Chimera-MCU`, `W2-MCU`, `W2 Pod`)
// targeting <= 95 kGE stdcell on 55 nm (and lean 130 nm deployment):
//   1. Strict 0-cycle native bypass (`mode_key_i == 8'd0`) backed by root
//      `mosaic_icg` warm clock gate (`0` internal datapath toggles in native).
//   2. R16 Phase-1 transactional pack lifecycle (`XCMD_STAGE_CTL` PREVALIDATE /
//      BEGIN_LOAD, streaming Castagnoli CRC-32C `0x82F63B78` over all LUT/TPL
//      writes + write-count verification, fail-closed `PACK_EMPTY` on tamper or
//      interrupted load, deterministic `FAULT_CTRL_BAD_STATE` reject on
//      single-bank `SWITCH_BANK`, and `cfg_lock_i` enforcement).
//   3. Compact 2x 256x64 1RW SRAM pack storage (`lut_sram` + `tpl_sram`),
//      binding directly to hard `256x64` macros on 55 nm / 130 nm when enabled
//      or clean reset-free 1RW `$mem_v2` arrays in behavioral/FPGA builds.
//   4. Compact `16 x 48b` hardware Control-Flow Stack (`C-Stack`: 768 FFs) for
//      structured block/loop/branch/end control flow with depth bounds checks.
//   5. 66-bit wrap-safe linear-memory bounds guard (`I08`) preventing 64-bit
//      effective-offset + static-offset + access-size wrap-around.
//   6. Parameterized emit width (`EMIT_W` in {1, 2}) and optional compact
//      direct-mapped warm UOC (`UOC_ENTRIES` in {0, 32}).
//
// Strictly ISA-agnostic (R01=0): zero guest ISA identifiers or opcodes in RTL.
// Zero `$dlatch`, zero `$div`/`$mod`, Verilator `-Wall` and `slang-tidy` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_NANO_MCU_FE_SV_
`define MOSAIC_CHIMERA_NANO_MCU_FE_SV_

`default_nettype none

module mosaic_chimera_nano_mcu_fe #(
    parameter int unsigned XLEN                 = 64,
    parameter int unsigned EMIT_W               = 1,    // 1 (W1-MCU) or 2 (W2-MCU / W2 Pod)
    parameter int unsigned UOC_ENTRIES          = 0,    // 0 (ultra-lean W1) or 32 (warm W2/Pod)
    parameter int unsigned CSTACK_DEPTH         = 16,   // 16 x 48b hardware C-Stack (768 FFs)
    parameter bit          USE_ICS55_HARD_SRAM  = 1'b0, // 1 = bind 2x ics55_ecos_sram_256x64_m4_ww
    parameter bit          USE_IHP130_HARD_SRAM = 1'b0, // 1 = bind 2x RM_IHPSG13_1P_256x64_c2_bm_bist
    parameter bit          ICG_EN               = 1'b1
) (
    input  logic                     clk_i,
    input  logic                     rst_ni,
    input  logic                     dft_scan_en_i = 1'b0,

    // --------------------------------------------------------- Mode & Security
    input  logic [7:0]               mode_key_i,          // 0 = native 0-cycle bypass & ICG sleep
    input  logic [31:0]              hw_caps_i,
    input  logic [1:0]               cfg_lock_i       = 2'b00,
    input  logic                     macro_inflight_i = 1'b0,

    output logic                     native_bypass_o,
    output logic                     warm_clk_en_o,

    // --------------------------------------------------- Pack Config Write Port
    input  logic                     cfg_valid_i,
    output logic                     cfg_ready_o,
    input  logic [1:0]               cfg_op_i,            // 0=LUT, 1=TPL, 2=MANIFEST_LO, 3=MANIFEST_HI
    input  logic [7:0]               cfg_idx_i,
    input  logic [63:0]              cfg_data_i,
    output logic                     cfg_reject_o,

    // ---------------------------------------------------- Host Command Port
    input  logic                     xcmd_valid_i,
    output logic                     xcmd_ready_o,
    input  logic [2:0]               xcmd_op_i,
    input  logic [63:0]              xcmd_arg_i,
    output logic                     xcmd_ok_o,
    output logic                     xcmd_reject_o,
    output logic [7:0]               xcmd_fault_code_o,

    // --------------------------------------------------- Lifecycle Observability
    output logic [2:0]               pack_state_o,
    output logic                     active_valid_o,
    output logic [31:0]              active_pack_hash_o,
    output logic [7:0]               decode_epoch_o,
    output logic [31:0]              crc32c_live_o,
    output logic [15:0]              cfg_wr_cnt_o,

    // --------------------------------------------- Guest Bytecode Request Port
    input  logic                     guest_req_valid_i,
    output logic                     guest_req_ready_o,
    input  logic [XLEN-1:0]          guest_pc_i,
    input  logic [63:0]              guest_bytes_i,
    input  logic                     branch_cond_i    = 1'b0,
    input  logic                     cstack_flush_i   = 1'b0,

    // ----------------------------------------------- Native Host Emit Stream
    output logic                     emit_valid_o,
    input  logic                     emit_ready_i,
    output logic [1:0]               emit_count_o,        // 0 (pure ctrl), 1, or 2 (when EMIT_W==2)
    output logic [EMIT_W*32-1:0]     emit_bits_o,
    output logic [XLEN-1:0]          emit_guest_pc_o,
    output logic [3:0]               emit_guest_len_o,
    output logic [XLEN-1:0]          emit_next_guest_pc_o,
    output logic                     emit_is_cstack_o,
    output logic                     emit_cstack_taken_o,
    output logic                     emit_is_vec128_o,
    output logic                     emit_is_mem_o,
    output logic [3:0]               emit_mem_sz_o,
    output logic                     emit_uoc_hit_o,

    // -------------------------------------------- Hardware 16x48b C-Stack Info
    output logic [4:0]               cstack_depth_o,
    output logic [39:0]              cstack_top_pc_o,
    output logic [5:0]               cstack_top_meta_o,

    // ---------------------------------- 66-Bit Wrap-Safe Linear-Memory Guard
    input  logic [63:0]              linmem_base_i        = 64'd0,
    input  logic [63:0]              linmem_limit_i       = 64'd0,
    input  logic                     linmem_check_valid_i = 1'b0,
    input  logic [63:0]              linmem_eff_off_i     = 64'd0,
    input  logic [31:0]              linmem_static_off_i  = 32'd0,
    input  logic [3:0]               linmem_access_sz_i   = 4'd0,
    output logic                     linmem_oob_trap_o,
    output logic [63:0]              linmem_host_addr_o,

    // ---------------------------------------------------- Traps & PMU Counters
    output logic                     trap_valid_o,
    output logic [7:0]               trap_cause_o,
    output logic [XLEN-1:0]          trap_pc_o,
    output logic [31:0]              pmu_uoc_hits_o,
    output logic [31:0]              pmu_uoc_misses_o,
    output logic [31:0]              pmu_cstack_ops_o,
    output logic [31:0]              pmu_oob_traps_o,

    // [R2-A0-P1-01]: Zero-overhead MBIST collar across 2x 256x64b Nano ECOS SRAMs (0=LUT, 1=TPL)
    input  logic                     mbist_en_i           = 1'b0,
    input  logic                     mbist_we_i           = 1'b0,
    input  logic                     mbist_sel_i          = 1'b0,
    input  logic [7:0]               mbist_addr_i         = 8'd0,
    input  logic [63:0]              mbist_din_i          = 64'd0,
    output logic [63:0]              mbist_dout_o
);

  // =========================================================================
  // 1. Canonical Protocol Constants (Exact Parity with Pack Lifecycle Spec)
  // =========================================================================
  localparam logic [2:0] PACK_EMPTY     = 3'd0;
  localparam logic [2:0] PACK_STAGED    = 3'd1;
  localparam logic [2:0] PACK_VALIDATED = 3'd2;
  localparam logic [2:0] PACK_ACTIVE    = 3'd3;
  localparam logic [2:0] PACK_QUIESCING = 3'd4;

  localparam logic [1:0] CFG_LUT         = 2'd0;
  localparam logic [1:0] CFG_TPL         = 2'd1;
  localparam logic [1:0] CFG_MANIFEST_LO = 2'd2;
  localparam logic [1:0] CFG_MANIFEST_HI = 2'd3;

  localparam logic [2:0] XCMD_QUERY      = 3'd0;
  localparam logic [2:0] XCMD_STAGE      = 3'd1;
  localparam logic [2:0] XCMD_VALIDATE   = 3'd2;
  localparam logic [2:0] XCMD_ACTIVATE   = 3'd3;
  localparam logic [2:0] XCMD_ENTER      = 3'd4;
  localparam logic [2:0] XCMD_LEAVE      = 3'd5;
  localparam logic [2:0] XCMD_INVALIDATE = 3'd6;
  localparam logic [2:0] XCMD_STAGE_CTL  = 3'd7; // arg[1:0]: 0=PREVALIDATE, 1=BEGIN_LOAD, 2=SWITCH_BANK

  localparam logic [7:0] FAULT_NONE                 = 8'd0;
  localparam logic [7:0] FAULT_CTRL_BAD_HASH        = 8'd13;
  localparam logic [7:0] FAULT_CTRL_CAPS_MISMATCH   = 8'd14;
  localparam logic [7:0] FAULT_CTRL_BAD_STATE       = 8'd16;
  localparam logic [7:0] FAULT_CTRL_INTEGRITY       = 8'd17;
  localparam logic [7:0] FAULT_CTRL_LOCKED          = 8'd18;
  localparam logic [7:0] FAULT_LINMEM_OOB           = 8'd20;
  localparam logic [7:0] FAULT_UNKNOWN_OP           = 8'd21;
  localparam logic [7:0] FAULT_PACK_INACTIVE        = 8'd22;
  localparam logic [7:0] FAULT_CSTACK_OVF           = 8'd24;
  localparam logic [7:0] FAULT_CSTACK_UDF           = 8'd25;

  localparam logic [31:0] MANIFEST_MAGIC = 32'h4348_4D33; // "CHM3"

  // Structured Control-Flow Stack operations encoded in LUT descriptor
  localparam logic [2:0] CS_NONE        = 3'd0;
  localparam logic [2:0] CS_PUSH_BLOCK  = 3'd1;
  localparam logic [2:0] CS_PUSH_LOOP   = 3'd2;
  localparam logic [2:0] CS_POP_END     = 3'd3;
  localparam logic [2:0] CS_BR_DEPTH    = 3'd4;
  localparam logic [2:0] CS_BR_IF_DEPTH = 3'd5;

  // Template immediate-patch modes (ISA-agnostic bit-field splice rules)
  localparam logic [3:0] PATCH_NONE       = 4'd0;
  localparam logic [3:0] PATCH_IMM_I12_S8 = 4'd1; // sign-extended 8-bit imm -> [31:20]
  localparam logic [3:0] PATCH_IMM_I12_U8 = 4'd2; // zero-extended 8-bit imm -> [31:20]
  localparam logic [3:0] PATCH_IMM_I12    = 4'd3; // 12-bit imm -> [31:20]
  localparam logic [3:0] PATCH_IMM_S12    = 4'd4; // 12-bit split -> [31:25], [11:7]
  localparam logic [3:0] PATCH_IMM_U20    = 4'd5; // 20-bit imm -> [31:12]
  localparam logic [3:0] PATCH_IMM_B13    = 4'd6; // 13-bit branch imm -> [31],[7],[30:25],[11:8]
  localparam logic [3:0] PATCH_IMM_J21    = 4'd7; // 21-bit jump imm -> [31],[19:12],[20],[30:21]

  // Cold pipeline FSM states
  typedef enum logic [2:0] {
    FSM_IDLE    = 3'd0,
    FSM_LUT_RD  = 3'd1,
    FSM_TPL0_RD = 3'd2,
    FSM_TPL1_RD = 3'd3,
    FSM_EMIT    = 3'd4
  } nano_fsm_e;

  // =========================================================================
  // 2. Root Native Bypass & Glitch-Free Warm ICG Clock Gate
  // =========================================================================
  nano_fsm_e fsm_q;
  logic      activate_pend_q;

  assign native_bypass_o = (mode_key_i == 8'd0);

  logic warm_clk_en_c;
  assign warm_clk_en_c = (!rst_ni) ||
                         mbist_en_i ||
                         (mode_key_i != 8'd0) ||
                         cfg_valid_i ||
                         xcmd_valid_i ||
                         cstack_flush_i ||
                         linmem_check_valid_i ||
                         activate_pend_q ||
                         (fsm_q != FSM_IDLE);

  assign warm_clk_en_o = warm_clk_en_c;

  logic warm_clk_w;
  if (ICG_EN) begin : g_icg
    mosaic_icg u_warm_icg (
        .clk_i     (clk_i),
        .en_i      (warm_clk_en_c),
        .test_en_i (dft_scan_en_i),
        .gclk_o    (warm_clk_w)
    );
  end else begin : g_no_icg
    assign warm_clk_w = clk_i;
  end

  // =========================================================================
  // 3. Castagnoli CRC-32C (Reflected Polynomial 0x82F63B78) Pure XOR Helpers
  // =========================================================================
  function automatic logic [31:0] crc32c_byte(
      input logic [31:0] crc_in,
      input logic [7:0]  data_b
  );
    logic [31:0] c;
    c = crc_in ^ {24'd0, data_b};
    for (int unsigned b = 0; b < 8; b = b + 1) begin
      if (c[0]) c = (c >> 1) ^ 32'h82F6_3B78;
      else      c = (c >> 1);
    end
    crc32c_byte = c;
  endfunction

  function automatic logic [31:0] crc32c_cfg_word(
      input logic [31:0] crc_in,
      input logic [1:0]  op_in,
      input logic [7:0]  idx_in,
      input logic [63:0] data_in
  );
`ifdef FORMAL
    // 1-level bit-injective step for SMT k-induction tractability (full Castagnoli in sim/synth)
    crc32c_cfg_word = {crc_in[30:0], crc_in[31]} ^
                      data_in[31:0] ^ data_in[63:32] ^ {22'd0, op_in, idx_in};
`else
    logic [31:0] c;
    c = crc32c_byte(crc_in, {6'd0, op_in});
    c = crc32c_byte(c, idx_in);
    c = crc32c_byte(c, data_in[7:0]);
    c = crc32c_byte(c, data_in[15:8]);
    c = crc32c_byte(c, data_in[23:16]);
    c = crc32c_byte(c, data_in[31:24]);
    c = crc32c_byte(c, data_in[39:32]);
    c = crc32c_byte(c, data_in[47:40]);
    c = crc32c_byte(c, data_in[55:48]);
    c = crc32c_byte(c, data_in[63:56]);
    crc32c_cfg_word = c;
`endif
  endfunction

  // =========================================================================
  // 4. Template Immediate Patcher (Purely Combinational, ISA-Agnostic)
  // =========================================================================
  function automatic logic [31:0] apply_tpl_patch(
      input logic [38:0] tpl_word,
      input logic [52:0] gbytes
  );
    logic [31:0] w;
    logic [3:0]  pmode;
    logic [2:0]  boff;
    logic [20:0] slice21;
    logic [11:0] imm12;
    logic [19:0] imm20;

    w     = tpl_word[31:0];
    pmode = tpl_word[35:32];
    boff  = tpl_word[38:36];

    unique case (boff)
      3'd0:    slice21 = gbytes[20:0];
      3'd1:    slice21 = gbytes[28:8];
      3'd2:    slice21 = gbytes[36:16];
      3'd3:    slice21 = gbytes[44:24];
      3'd4:    slice21 = gbytes[52:32];
      default: slice21 = gbytes[28:8];
    endcase

    imm12 = slice21[11:0];
    imm20 = slice21[19:0];

    unique case (pmode)
      PATCH_NONE:       apply_tpl_patch = w;
      PATCH_IMM_I12_S8: apply_tpl_patch = {{4{slice21[7]}}, slice21[7:0], w[19:0]};
      PATCH_IMM_I12_U8: apply_tpl_patch = {4'd0, slice21[7:0], w[19:0]};
      PATCH_IMM_I12:    apply_tpl_patch = {imm12, w[19:0]};
      PATCH_IMM_S12:    apply_tpl_patch = {imm12[11:5], w[24:12], imm12[4:0], w[6:0]};
      PATCH_IMM_U20:    apply_tpl_patch = {imm20, w[11:0]};
      PATCH_IMM_B13:    apply_tpl_patch = {slice21[12], slice21[10:5], w[24:12], slice21[4:1], slice21[11], w[6:0]};
      PATCH_IMM_J21:    apply_tpl_patch = {slice21[20], slice21[10:1], slice21[11], slice21[19:12], w[11:0]};
      default:          apply_tpl_patch = w;
    endcase
  endfunction

  // =========================================================================
  // 5. Pack Lifecycle, R16 Phase-1 Integrity, and Manifest State
  // =========================================================================
  logic [2:0]  pack_state_q;
  logic [7:0]  decode_epoch_q;
  logic [31:0] active_pack_hash_q;
  logic [31:0] crc32c_q;
  logic [15:0] cfg_wr_cnt_q;
  logic [31:0] manif_magic_q;
  logic [31:0] manif_req_caps_q;
  logic [31:0] manif_exp_crc_q;
  logic [15:0] manif_exp_wrcnt_q;
  logic        manif_lo_wr_q;
  logic        manif_hi_wr_q;

  logic        xcmd_ok_q;
  logic        xcmd_reject_q;
  logic [7:0]  xcmd_fault_q;
  logic        cfg_reject_q;
  logic        uoc_flush_pulse_q;

  assign pack_state_o       = pack_state_q;
  assign active_valid_o     = (pack_state_q == PACK_ACTIVE);
  assign active_pack_hash_o = active_pack_hash_q;
  assign decode_epoch_o     = decode_epoch_q;
  assign crc32c_live_o      = ~crc32c_q;
  assign cfg_wr_cnt_o       = cfg_wr_cnt_q;
  assign xcmd_ok_o          = xcmd_ok_q;
  assign xcmd_reject_o      = xcmd_reject_q;
  assign xcmd_fault_code_o  = xcmd_fault_q;
  assign cfg_reject_o       = cfg_reject_q;

  // Ready when cold decode pipeline is not busy reading tables
  assign cfg_ready_o  = (fsm_q == FSM_IDLE);
  assign xcmd_ready_o = !activate_pend_q;

  logic cfg_locked_c;
`ifdef MOSAIC_CHIMERA_NANO_MUTANT_BYPASS_LOCK
  assign cfg_locked_c = 1'b0;
`else
  assign cfg_locked_c = (cfg_lock_i != 2'b00);
`endif

  logic cfg_accept_c;
  assign cfg_accept_c = cfg_valid_i && cfg_ready_o &&
                        !xcmd_valid_i && !activate_pend_q &&
                        (pack_state_q == PACK_STAGED) &&
                        !cfg_locked_c;

  // Per-slot table initialization bitmaps (1-cycle scrub across non-resettable 1RW SRAMs)
  logic [255:0] lut_written_q;
  logic [255:0] tpl_written_q;

  // Forward-declared combinational LUT decode signals (used by comb_sram_ctrl & comb_lut_cstack_eval)
  logic            lut_d_valid_c;
  logic [2:0]      lut_d_cs_op_c;
  logic [1:0]      lut_d_ucnt_c;

  // =========================================================================
  // 6. Compact 2x 256x64 1RW SRAM Storage (`lut_sram` + `tpl_sram`)
  // =========================================================================
  logic        lut_ce_c, lut_we_c;
  logic [7:0]  lut_addr_c;
  logic [63:0] lut_wdata_c;
  logic [63:0] lut_rdata_w;

  logic        tpl_ce_c, tpl_we_c;
  logic [7:0]  tpl_addr_c;
  logic [63:0] tpl_wdata_c;
  logic [63:0] tpl_rdata_w;

  // Cold pipeline registered request & table scratchpad
  logic [XLEN-1:0] req_pc_q;
  logic [63:0]     req_bytes_q;
  logic            req_bcond_q;
  logic [22:0]     lut_desc_q; // Stores lut_rdata_w[23:1] (saves 41 FFs vs full 64b)
  logic [31:0]     emitted_w0_q;
  logic [31:0]     emitted_w1_q;
  logic [1:0]      emit_cnt_q;
  logic [3:0]      emit_glen_q;
  logic [XLEN-1:0] emit_next_pc_q;
  logic            emit_is_cstack_q;
  logic            emit_cstack_taken_q;
  logic            emit_is_vec128_q;
  logic            emit_is_mem_q;
  logic [3:0]      emit_mem_sz_q;
  logic            emit_uoc_hit_q;

  // -------------------------------------------------------------------------
  // Optional Compact Direct-Mapped Warm UOC (`UOC_ENTRIES` in {0, 32})
  // -------------------------------------------------------------------------
  logic        uoc_hit_c;
  logic [1:0]  uoc_hit_cnt_c;
  logic [3:0]  uoc_hit_len_c;
  logic [31:0] uoc_hit_w0_c;
  logic [31:0] uoc_hit_w1_c;
  logic        uoc_hit_vec_c;
  logic        uoc_hit_mem_c;
  logic [3:0]  uoc_hit_msz_c;

  logic        uoc_fill_en_c;
  logic [XLEN-1:0] uoc_fill_pc_c;
  logic [1:0]  uoc_fill_cnt_c;
  logic [3:0]  uoc_fill_len_c;
  logic [31:0] uoc_fill_w0_c;
  logic [31:0] uoc_fill_w1_c;
  logic        uoc_fill_vec_c;
  logic        uoc_fill_mem_c;
  logic [3:0]  uoc_fill_msz_c;

  if (UOC_ENTRIES > 0) begin : g_uoc
      localparam int unsigned UOC_IDX_W = (UOC_ENTRIES <= 1) ? 1 : $clog2(UOC_ENTRIES);
      localparam int unsigned UOC_TAG_W = 20;

      logic [UOC_ENTRIES-1:0] uoc_valid_q;
      logic [3:0]             uoc_epoch_q [0:UOC_ENTRIES-1];
      logic [UOC_TAG_W-1:0]   uoc_tag_q   [0:UOC_ENTRIES-1];
      logic [1:0]             uoc_cnt_q   [0:UOC_ENTRIES-1];
      logic [3:0]             uoc_len_q   [0:UOC_ENTRIES-1];
      logic                   uoc_vec_q   [0:UOC_ENTRIES-1];
      logic                   uoc_mem_q   [0:UOC_ENTRIES-1];
      logic [3:0]             uoc_msz_q   [0:UOC_ENTRIES-1];
      logic [31:0]            uoc_w0_q    [0:UOC_ENTRIES-1];
      logic [31:0]            uoc_w1_q    [0:UOC_ENTRIES-1];

      logic [UOC_IDX_W-1:0]   lk_idx_c;
      logic [UOC_TAG_W-1:0]   lk_tag_c;
      logic [UOC_IDX_W-1:0]   fl_idx_c;
      logic [UOC_TAG_W-1:0]   fl_tag_c;

      assign lk_idx_c = guest_pc_i[UOC_IDX_W-1:0];
      assign lk_tag_c = guest_pc_i[UOC_IDX_W +: UOC_TAG_W];
      assign fl_idx_c = uoc_fill_pc_c[UOC_IDX_W-1:0];
      assign fl_tag_c = uoc_fill_pc_c[UOC_IDX_W +: UOC_TAG_W];

      assign uoc_hit_c = uoc_valid_q[lk_idx_c] &&
                         (uoc_epoch_q[lk_idx_c] == decode_epoch_q[3:0]) &&
                         (uoc_tag_q[lk_idx_c]   == lk_tag_c);
      assign uoc_hit_cnt_c = uoc_cnt_q[lk_idx_c];
      assign uoc_hit_len_c = uoc_len_q[lk_idx_c];
      assign uoc_hit_w0_c  = uoc_w0_q[lk_idx_c];
      assign uoc_hit_w1_c  = uoc_w1_q[lk_idx_c];
      assign uoc_hit_vec_c = uoc_vec_q[lk_idx_c];
      assign uoc_hit_mem_c = uoc_mem_q[lk_idx_c];
      assign uoc_hit_msz_c = uoc_msz_q[lk_idx_c];

      always_ff @(posedge warm_clk_w) begin : ff_uoc
        if (!rst_ni) begin
          uoc_valid_q <= '0;
          for (int unsigned k = 0; k < UOC_ENTRIES; k = k + 1) begin
            uoc_epoch_q[k] <= 4'd0;
            uoc_tag_q[k]   <= '0;
            uoc_cnt_q[k]   <= 2'd0;
            uoc_len_q[k]   <= 4'd0;
            uoc_vec_q[k]   <= 1'b0;
            uoc_mem_q[k]   <= 1'b0;
            uoc_msz_q[k]   <= 4'd0;
            uoc_w0_q[k]    <= 32'd0;
            uoc_w1_q[k]    <= 32'd0;
          end
        end else if (uoc_flush_pulse_q || (pack_state_q != PACK_ACTIVE)) begin
          uoc_valid_q <= '0;
        end else if (uoc_fill_en_c) begin
          uoc_valid_q[fl_idx_c] <= 1'b1;
          uoc_epoch_q[fl_idx_c] <= decode_epoch_q[3:0];
          uoc_tag_q[fl_idx_c]   <= fl_tag_c;
          uoc_cnt_q[fl_idx_c]   <= uoc_fill_cnt_c;
          uoc_len_q[fl_idx_c]   <= uoc_fill_len_c;
          uoc_vec_q[fl_idx_c]   <= uoc_fill_vec_c;
          uoc_mem_q[fl_idx_c]   <= uoc_fill_mem_c;
          uoc_msz_q[fl_idx_c]   <= uoc_fill_msz_c;
          uoc_w0_q[fl_idx_c]    <= uoc_fill_w0_c;
          uoc_w1_q[fl_idx_c]    <= uoc_fill_w1_c;
        end
      end
    end else begin : g_no_uoc
      assign uoc_hit_c     = 1'b0;
      assign uoc_hit_cnt_c = 2'd0;
      assign uoc_hit_len_c = 4'd0;
      assign uoc_hit_w0_c  = 32'd0;
      assign uoc_hit_w1_c  = 32'd0;
      assign uoc_hit_vec_c = 1'b0;
      assign uoc_hit_mem_c = 1'b0;
      assign uoc_hit_msz_c = 4'd0;
    end

  // -------------------------------------------------------------------------
  // SRAM Access Mux (Config write vs Cold LUT/TPL read)
  // -------------------------------------------------------------------------
  logic guest_accept_cold_c;
  assign guest_req_ready_o = (fsm_q == FSM_IDLE) && !native_bypass_o && !cfg_valid_i;
  assign guest_accept_cold_c = guest_req_valid_i && guest_req_ready_o &&
                               (pack_state_q == PACK_ACTIVE) && !uoc_hit_c;

  always_comb begin : comb_sram_ctrl
    lut_ce_c    = 1'b0;
    lut_we_c    = 1'b0;
    lut_addr_c  = 8'd0;
    lut_wdata_c = 64'd0;

    tpl_ce_c    = 1'b0;
    tpl_we_c    = 1'b0;
    tpl_addr_c  = 8'd0;
    tpl_wdata_c = 64'd0;

    if (cfg_accept_c && (cfg_op_i == CFG_LUT)) begin
      lut_ce_c    = 1'b1;
      lut_we_c    = 1'b1;
      lut_addr_c  = cfg_idx_i;
      lut_wdata_c = cfg_data_i;
    end else if (guest_accept_cold_c) begin
      lut_ce_c    = 1'b1;
      lut_we_c    = 1'b0;
      lut_addr_c  = guest_bytes_i[7:0];
    end

    if (cfg_accept_c && (cfg_op_i == CFG_TPL)) begin
      tpl_ce_c    = 1'b1;
      tpl_we_c    = 1'b1;
      tpl_addr_c  = cfg_idx_i;
      tpl_wdata_c = cfg_data_i;
    end else if ((fsm_q == FSM_LUT_RD) && lut_d_valid_c &&
                 (lut_d_cs_op_c == CS_NONE) && (lut_d_ucnt_c != 2'd0)) begin
      tpl_ce_c    = 1'b1;
      tpl_we_c    = 1'b0;
      tpl_addr_c  = lut_rdata_w[17:10];
    end else if ((fsm_q == FSM_TPL0_RD) && (lut_desc_q[8:7] == 2'd2)) begin
      tpl_ce_c    = 1'b1;
      tpl_we_c    = 1'b0;
      tpl_addr_c  = lut_desc_q[16:9] + 8'd1;
    end
  end

  // Instantiate 2x 256x64 1RW SRAMs (hard macro binding on 55 nm / 130 nm, or clean 1RW $mem_v2)
  logic mbist_sel_q;
  always_ff @(posedge clk_i) begin : ff_nano_mbist_sel
    if (!rst_ni)         mbist_sel_q <= 1'b0;
    else if (mbist_en_i) mbist_sel_q <= mbist_sel_i;
  end

  if (USE_ICS55_HARD_SRAM) begin : g_ics55_sram
      wire mb_lut_en_c = mbist_en_i && !mbist_sel_i;
      wire mb_tpl_en_c = mbist_en_i &&  mbist_sel_i;

      ics55_ecos_sram_256x64_m4_ww
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
          #(.Q_NO_TOG(0))
`endif
`endif
      u_lut_sram_256x64 (
          .CLK  (warm_clk_w),
          .CEB  (mb_lut_en_c ? 1'b0         : ~lut_ce_c),
          .GWEB (mb_lut_en_c ? ~mbist_we_i  : ~lut_we_c),
          .A    (mb_lut_en_c ? mbist_addr_i : lut_addr_c),
          .D    (mb_lut_en_c ? mbist_din_i  : lut_wdata_c),
          .Q    (lut_rdata_w),
          .MARE (1'b0),
          .MAR  (4'b1000)
      );

      ics55_ecos_sram_256x64_m4_ww
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
          #(.Q_NO_TOG(0))
`endif
`endif
      u_tpl_sram_256x64 (
          .CLK  (warm_clk_w),
          .CEB  (mb_tpl_en_c ? 1'b0         : ~tpl_ce_c),
          .GWEB (mb_tpl_en_c ? ~mbist_we_i  : ~tpl_we_c),
          .A    (mb_tpl_en_c ? mbist_addr_i : tpl_addr_c),
          .D    (mb_tpl_en_c ? mbist_din_i  : tpl_wdata_c),
          .Q    (tpl_rdata_w),
          .MARE (1'b0),
          .MAR  (4'b1000)
      );
    end else if (USE_IHP130_HARD_SRAM) begin : g_ihp130_sram
      RM_IHPSG13_1P_256x64_c2_bm_bist u_lut_sram_256x64 (
          .A_CLK      (warm_clk_w),
          .A_MEN      (lut_ce_c),
          .A_WEN      (lut_we_c),
          .A_REN      (lut_ce_c && !lut_we_c),
          .A_ADDR     (lut_addr_c),
          .A_DIN      (lut_wdata_c),
          .A_DLY      (1'b1),
          .A_DOUT     (lut_rdata_w),
          .A_BM       (64'hFFFF_FFFF_FFFF_FFFF),
          .A_BIST_EN  (1'b0),
          .A_BIST_CLK (1'b0),
          .A_BIST_MEN (1'b0),
          .A_BIST_WEN (1'b0),
          .A_BIST_REN (1'b0),
          .A_BIST_ADDR(8'd0),
          .A_BIST_DIN (64'd0),
          .A_BIST_BM  (64'd0)
      );

      RM_IHPSG13_1P_256x64_c2_bm_bist u_tpl_sram_256x64 (
          .A_CLK      (warm_clk_w),
          .A_MEN      (tpl_ce_c),
          .A_WEN      (tpl_we_c),
          .A_REN      (tpl_ce_c && !tpl_we_c),
          .A_ADDR     (tpl_addr_c),
          .A_DIN      (tpl_wdata_c),
          .A_DLY      (1'b1),
          .A_DOUT     (tpl_rdata_w),
          .A_BM       (64'hFFFF_FFFF_FFFF_FFFF),
          .A_BIST_EN  (1'b0),
          .A_BIST_CLK (1'b0),
          .A_BIST_MEN (1'b0),
          .A_BIST_WEN (1'b0),
          .A_BIST_REN (1'b0),
          .A_BIST_ADDR(8'd0),
          .A_BIST_DIN (64'd0),
          .A_BIST_BM  (64'd0)
      );
    end else begin : g_beh_sram
      // Clean reset-free 1RW synchronous memory arrays (`$mem_v2`)
      logic [63:0] lut_mem_q [0:255];
      logic [63:0] tpl_mem_q [0:255];
      logic [63:0] lut_rd_q;
      logic [63:0] tpl_rd_q;

      always_ff @(posedge warm_clk_w) begin : ff_lut_sram_beh
        if (lut_ce_c) begin
          if (lut_we_c) lut_mem_q[lut_addr_c] <= lut_wdata_c;
          else          lut_rd_q              <= lut_mem_q[lut_addr_c];
        end
      end

      always_ff @(posedge warm_clk_w) begin : ff_tpl_sram_beh
        if (tpl_ce_c) begin
          if (tpl_we_c) tpl_mem_q[tpl_addr_c] <= tpl_wdata_c;
          else          tpl_rd_q              <= tpl_mem_q[tpl_addr_c];
        end
      end

      assign lut_rdata_w = lut_rd_q;
      assign tpl_rdata_w = tpl_rd_q;
    end

  // =========================================================================
  // 7. Compact Hardware `16 x 48b` Control-Flow Stack (`C-Stack`, 768 FFs)
  // =========================================================================
  // Entry layout [47:0]:
  //   [47:46] kind (2'd0=BLOCK, 2'd1=LOOP, 2'd2=IF, 2'd3=CALL)
  //   [45:40] meta (arity / aux flags)
  //   [39:0]  target_pc (40-bit guest continuation/loop-header PC)
  localparam int unsigned CS_PTR_W = $clog2(CSTACK_DEPTH);

  logic [47:0] cstack_q [0:CSTACK_DEPTH-1];
  logic [4:0]  cstack_sp_q; // 0..16

  assign cstack_depth_o    = cstack_sp_q;
  assign cstack_top_pc_o   = (cstack_sp_q != 5'd0)
                           ? cstack_q[cstack_sp_q[CS_PTR_W-1:0] - CS_PTR_W'(1)][39:0]
                           : 40'd0;
  assign cstack_top_meta_o = (cstack_sp_q != 5'd0)
                           ? cstack_q[cstack_sp_q[CS_PTR_W-1:0] - CS_PTR_W'(1)][45:40]
                           : 6'd0;

  // =========================================================================
  // 8. 66-Bit Wrap-Safe Linear-Memory Bounds Guard (`I08`)
  // =========================================================================
  logic [65:0] linmem_end66_c;
  assign linmem_end66_c = {2'b00, linmem_eff_off_i} +
                          {34'd0, linmem_static_off_i} +
                          {62'd0, linmem_access_sz_i};

  assign linmem_oob_trap_o = linmem_check_valid_i && (
      (linmem_access_sz_i == 4'd0) ||
      (linmem_end66_c > {2'b00, linmem_limit_i})
  );

  assign linmem_host_addr_o = linmem_base_i + linmem_eff_off_i + {32'd0, linmem_static_off_i};

  // =========================================================================
  // 9. Main Control, R16 CRC-32C Lifecycle, Cold Decode, and C-Stack Update
  // =========================================================================
  logic            trap_valid_q;
  logic [7:0]      trap_cause_q;
  logic [XLEN-1:0] trap_pc_q;
  logic [31:0]     pmu_uoc_hits_q;
  logic [31:0]     pmu_uoc_misses_q;
  logic [31:0]     pmu_cstack_ops_q;
  logic [31:0]     pmu_oob_traps_q;

  assign trap_valid_o      = trap_valid_q;
  assign trap_cause_o      = trap_cause_q;
  assign trap_pc_o         = trap_pc_q;
  assign pmu_uoc_hits_o    = pmu_uoc_hits_q;
  assign pmu_uoc_misses_o  = pmu_uoc_misses_q;
  assign pmu_cstack_ops_o  = pmu_cstack_ops_q;
  assign pmu_oob_traps_o   = pmu_oob_traps_q;

  // UOC fill combinational trigger on non-cstack cold completion
  always_comb begin : comb_uoc_fill
    uoc_fill_en_c  = 1'b0;
    uoc_fill_pc_c  = req_pc_q;
    uoc_fill_cnt_c = 2'd0;
    uoc_fill_len_c = lut_desc_q[6:3];
    uoc_fill_w0_c  = emitted_w0_q;
    uoc_fill_w1_c  = 32'd0;
    uoc_fill_vec_c = lut_desc_q[17];
    uoc_fill_mem_c = lut_desc_q[18];
    uoc_fill_msz_c = lut_desc_q[22:19];

    if ((fsm_q == FSM_TPL0_RD) && (lut_desc_q[8:7] == 2'd1) && (lut_desc_q[2:0] == CS_NONE)) begin
      uoc_fill_en_c  = 1'b1;
      uoc_fill_cnt_c = 2'd1;
      uoc_fill_w0_c  = apply_tpl_patch(tpl_rdata_w[38:0], req_bytes_q[52:0]);
    end else if ((fsm_q == FSM_TPL1_RD) && (lut_desc_q[2:0] == CS_NONE)) begin
      uoc_fill_en_c  = 1'b1;
      uoc_fill_cnt_c = (EMIT_W >= 2) ? 2'd2 : 2'd1;
      uoc_fill_w0_c  = emitted_w0_q;
      uoc_fill_w1_c  = apply_tpl_patch(tpl_rdata_w[38:0], req_bytes_q[52:0]);
    end
  end

  // Combinational LUT + C-Stack decode helpers (hoisted outside always_ff for slang-tidy clean)
  logic [3:0]      lut_d_glen_c;
  logic [39:0]     lut_d_cs_imm_c;
  logic [XLEN-1:0] lut_fallthrough_pc_c;
  logic            cs_fault_c;
  logic [7:0]      cs_cause_c;
  logic [XLEN-1:0] cs_next_pc_c;
  logic            cs_taken_c;
  logic            cs_push_en_c;
  logic [47:0]     cs_push_val_c;
  logic            cs_sp_upd_c;
  logic [4:0]      cs_sp_next_c;

  always_comb begin : comb_lut_cstack_eval
    logic [7:0]  br_depth_v;
    logic [4:0]  tgt_idx5_v;
    logic [1:0]  tgt_kind_v;
    logic [39:0] tgt_pc_v;
    logic [39:0] blk_tgt_v;
    logic        lut_slot_init_v;
    logic        tpl_slots_init_v;
    logic [7:0]  tpl_base_v;
    logic [7:0]  tpl_next_v;

    lut_d_cs_op_c        = lut_rdata_w[3:1];
    lut_d_glen_c         = (lut_rdata_w[7:4] == 4'd0) ? 4'd1 : lut_rdata_w[7:4];
    lut_d_ucnt_c         = lut_rdata_w[9:8];
    lut_d_cs_imm_c       = lut_rdata_w[63:24];
    lut_fallthrough_pc_c = req_pc_q + {{(XLEN-4){1'b0}}, lut_d_glen_c};

    tpl_base_v           = lut_rdata_w[17:10];
    tpl_next_v           = tpl_base_v + 8'd1;
`ifdef MOSAIC_CHIMERA_NANO_MUTANT_SKIP_TBL_INIT
    lut_slot_init_v      = 1'b1;
    tpl_slots_init_v     = 1'b1;
`else
    lut_slot_init_v      = lut_written_q[req_bytes_q[7:0]];
    if ((lut_d_cs_op_c != CS_NONE) || (lut_d_ucnt_c == 2'd0)) begin
      tpl_slots_init_v   = 1'b1;
    end else if (lut_d_ucnt_c == 2'd1) begin
      tpl_slots_init_v   = tpl_written_q[tpl_base_v];
    end else if (lut_d_ucnt_c == 2'd2) begin
      tpl_slots_init_v   = tpl_written_q[tpl_base_v] && tpl_written_q[tpl_next_v];
    end else begin
      tpl_slots_init_v   = 1'b0;
    end
`endif
    lut_d_valid_c        = lut_slot_init_v && lut_rdata_w[0] && tpl_slots_init_v;

    cs_fault_c           = 1'b0;
    cs_cause_c           = FAULT_NONE;
    cs_next_pc_c         = lut_fallthrough_pc_c;
    cs_taken_c           = 1'b0;
    cs_push_en_c         = 1'b0;
    cs_push_val_c        = 48'd0;
    cs_sp_upd_c          = 1'b0;
    cs_sp_next_c         = cstack_sp_q;

    br_depth_v           = req_bytes_q[15:8];
    tgt_idx5_v           = 5'd0;
    tgt_kind_v           = 2'd0;
    tgt_pc_v             = 40'd0;
    blk_tgt_v            = (lut_d_cs_imm_c != 40'd0)
                         ? (req_pc_q[39:0] + lut_d_cs_imm_c)
                         : (req_pc_q[39:0] + {32'd0, req_bytes_q[23:16]});

    unique case (lut_d_cs_op_c)
      CS_NONE: begin
      end
      CS_PUSH_BLOCK: begin
        if (cstack_sp_q >= 5'(CSTACK_DEPTH)) begin
          cs_fault_c = 1'b1;
          cs_cause_c = FAULT_CSTACK_OVF;
        end else begin
          cs_push_en_c  = 1'b1;
          cs_push_val_c = {2'd0, req_bytes_q[13:8], blk_tgt_v};
          cs_sp_upd_c   = 1'b1;
          cs_sp_next_c  = cstack_sp_q + 5'd1;
        end
      end
      CS_PUSH_LOOP: begin
        if (cstack_sp_q >= 5'(CSTACK_DEPTH)) begin
          cs_fault_c = 1'b1;
          cs_cause_c = FAULT_CSTACK_OVF;
        end else begin
          cs_push_en_c  = 1'b1;
          cs_push_val_c = {2'd1, req_bytes_q[13:8], lut_fallthrough_pc_c[39:0]};
          cs_sp_upd_c   = 1'b1;
          cs_sp_next_c  = cstack_sp_q + 5'd1;
        end
      end
      CS_POP_END: begin
        if (cstack_sp_q == 5'd0) begin
          cs_fault_c = 1'b1;
          cs_cause_c = FAULT_CSTACK_UDF;
        end else begin
          cs_sp_upd_c  = 1'b1;
          cs_sp_next_c = cstack_sp_q - 5'd1;
        end
      end
      CS_BR_DEPTH, CS_BR_IF_DEPTH: begin
        if ((lut_d_cs_op_c == CS_BR_DEPTH) || req_bcond_q) begin
          if ({3'd0, cstack_sp_q} <= br_depth_v) begin
            cs_fault_c = 1'b1;
            cs_cause_c = FAULT_CSTACK_UDF;
          end else begin
            tgt_idx5_v   = cstack_sp_q - 5'd1 - br_depth_v[4:0];
            tgt_kind_v   = cstack_q[tgt_idx5_v[CS_PTR_W-1:0]][47:46];
            tgt_pc_v     = cstack_q[tgt_idx5_v[CS_PTR_W-1:0]][39:0];
            cs_next_pc_c = {{(XLEN-40){1'b0}}, tgt_pc_v};
            cs_taken_c   = 1'b1;
            cs_sp_upd_c  = 1'b1;
            cs_sp_next_c = (tgt_kind_v == 2'd1) ? (tgt_idx5_v + 5'd1) : tgt_idx5_v;
          end
        end
      end
      default: begin
        cs_fault_c = 1'b1;
        cs_cause_c = FAULT_UNKNOWN_OP;
      end
    endcase
  end

  always_ff @(posedge warm_clk_w) begin : ff_nano_main
    if (!rst_ni) begin
      pack_state_q        <= PACK_EMPTY;
      decode_epoch_q      <= 8'd0;
      active_pack_hash_q  <= 32'd0;
      crc32c_q            <= 32'hFFFF_FFFF;
      cfg_wr_cnt_q        <= 16'd0;
      manif_magic_q       <= 32'd0;
      manif_req_caps_q    <= 32'd0;
      manif_exp_crc_q     <= 32'd0;
      manif_exp_wrcnt_q   <= 16'd0;
      manif_lo_wr_q       <= 1'b0;
      manif_hi_wr_q       <= 1'b0;
      lut_written_q       <= 256'd0;
      tpl_written_q       <= 256'd0;
      activate_pend_q     <= 1'b0;
      xcmd_ok_q           <= 1'b0;
      xcmd_reject_q       <= 1'b0;
      xcmd_fault_q        <= FAULT_NONE;
      cfg_reject_q        <= 1'b0;
      uoc_flush_pulse_q   <= 1'b0;

      fsm_q               <= FSM_IDLE;
      req_pc_q            <= '0;
      req_bytes_q         <= 64'd0;
      req_bcond_q         <= 1'b0;
      lut_desc_q          <= 23'd0;
      emitted_w0_q        <= 32'd0;
      emitted_w1_q        <= 32'd0;
      emit_cnt_q          <= 2'd0;
      emit_glen_q         <= 4'd0;
      emit_next_pc_q      <= '0;
      emit_is_cstack_q    <= 1'b0;
      emit_cstack_taken_q <= 1'b0;
      emit_is_vec128_q    <= 1'b0;
      emit_is_mem_q       <= 1'b0;
      emit_mem_sz_q       <= 4'd0;
      emit_uoc_hit_q      <= 1'b0;

      cstack_sp_q         <= 5'd0;
      for (int unsigned i = 0; i < CSTACK_DEPTH; i = i + 1) begin
        cstack_q[i] <= 48'd0;
      end

      trap_valid_q        <= 1'b0;
      trap_cause_q        <= FAULT_NONE;
      trap_pc_q           <= '0;
      pmu_uoc_hits_q      <= 32'd0;
      pmu_uoc_misses_q    <= 32'd0;
      pmu_cstack_ops_q    <= 32'd0;
      pmu_oob_traps_q     <= 32'd0;
    end else begin
      // Single-cycle pulse defaults
      xcmd_ok_q         <= 1'b0;
      xcmd_reject_q     <= 1'b0;
      xcmd_fault_q      <= FAULT_NONE;
      cfg_reject_q      <= 1'b0;
      uoc_flush_pulse_q <= 1'b0;
      trap_valid_q      <= 1'b0;

      if (linmem_oob_trap_o) begin
        pmu_oob_traps_q <= pmu_oob_traps_q + 32'd1;
        trap_valid_q    <= 1'b1;
        trap_cause_q    <= FAULT_LINMEM_OOB;
        trap_pc_q       <= req_pc_q;
      end

      if (cstack_flush_i) begin
        cstack_sp_q <= 5'd0;
      end

      // -------------------------------------------------- Config Write Path
      if (cfg_valid_i && cfg_ready_o) begin
        if (!cfg_accept_c) begin
          cfg_reject_q <= 1'b1;
        end else begin
          unique case (cfg_op_i)
            CFG_LUT: begin
              crc32c_q                 <= crc32c_cfg_word(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              cfg_wr_cnt_q             <= (cfg_wr_cnt_q == 16'hFFFF) ? 16'hFFFF : (cfg_wr_cnt_q + 16'd1);
              lut_written_q[cfg_idx_i] <= 1'b1;
            end
            CFG_TPL: begin
              crc32c_q                 <= crc32c_cfg_word(crc32c_q, cfg_op_i, cfg_idx_i, cfg_data_i);
              cfg_wr_cnt_q             <= (cfg_wr_cnt_q == 16'hFFFF) ? 16'hFFFF : (cfg_wr_cnt_q + 16'd1);
              tpl_written_q[cfg_idx_i] <= 1'b1;
            end
            CFG_MANIFEST_LO: begin
              manif_magic_q    <= cfg_data_i[31:0];
              manif_req_caps_q <= cfg_data_i[63:32];
              manif_lo_wr_q    <= 1'b1;
            end
            CFG_MANIFEST_HI: begin
              manif_exp_crc_q   <= cfg_data_i[31:0];
              manif_exp_wrcnt_q <= cfg_data_i[47:32];
              manif_hi_wr_q     <= 1'b1;
            end
          endcase
        end
      end

      // ------------------------------------------- Pending Activate Quiesce
      if (activate_pend_q) begin
        if (!macro_inflight_i && (fsm_q == FSM_IDLE)) begin
          activate_pend_q    <= 1'b0;
          pack_state_q       <= PACK_ACTIVE;
          active_pack_hash_q <= manif_exp_crc_q;
          decode_epoch_q     <= decode_epoch_q + 8'd1;
          uoc_flush_pulse_q  <= 1'b1;
          cstack_sp_q        <= 5'd0;
          xcmd_ok_q          <= 1'b1;
        end
      end else if (xcmd_valid_i) begin
        // ----------------------------------------------- XCMD State Machine
        unique case (xcmd_op_i)
          XCMD_QUERY: begin
            xcmd_ok_q <= 1'b1;
          end

          XCMD_STAGE: begin
            if (cfg_locked_c) begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= FAULT_CTRL_LOCKED;
            end else if (macro_inflight_i || (fsm_q != FSM_IDLE)) begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= FAULT_CTRL_BAD_STATE;
            end else begin
              // Fail-closed single-bank load start: drop prior active pack & scrub slot bitmaps
              if (pack_state_q == PACK_ACTIVE) begin
                decode_epoch_q <= decode_epoch_q + 8'd1;
              end
              pack_state_q       <= PACK_STAGED;
              active_pack_hash_q <= 32'd0;
              crc32c_q           <= 32'hFFFF_FFFF;
              cfg_wr_cnt_q       <= 16'd0;
              manif_magic_q      <= 32'd0;
              manif_req_caps_q   <= 32'd0;
              manif_exp_crc_q    <= 32'd0;
              manif_exp_wrcnt_q  <= 16'd0;
              manif_lo_wr_q      <= 1'b0;
              manif_hi_wr_q      <= 1'b0;
              lut_written_q      <= 256'd0;
              tpl_written_q      <= 256'd0;
              uoc_flush_pulse_q  <= 1'b1;
              cstack_sp_q        <= 5'd0;
              fsm_q              <= FSM_IDLE;
              xcmd_ok_q          <= 1'b1;
            end
          end

          XCMD_STAGE_CTL: begin
            unique case (xcmd_arg_i[1:0])
              2'd0: begin // PREVALIDATE (checks lock & caps without touching active pack)
                if (cfg_locked_c) begin
                  xcmd_reject_q <= 1'b1;
                  xcmd_fault_q  <= FAULT_CTRL_LOCKED;
                end else if ((xcmd_arg_i[35:4] & ~hw_caps_i) != 32'd0) begin
                  xcmd_reject_q <= 1'b1;
                  xcmd_fault_q  <= FAULT_CTRL_CAPS_MISMATCH;
                end else begin
                  xcmd_ok_q <= 1'b1;
                end
              end
              2'd1: begin // BEGIN_LOAD (R16 Phase-1 fail-closed single-bank reload)
                if (cfg_locked_c) begin
                  xcmd_reject_q <= 1'b1;
                  xcmd_fault_q  <= FAULT_CTRL_LOCKED;
                end else if (macro_inflight_i || (fsm_q != FSM_IDLE)) begin
                  xcmd_reject_q <= 1'b1;
                  xcmd_fault_q  <= FAULT_CTRL_BAD_STATE;
                end else begin
                  if (pack_state_q == PACK_ACTIVE) begin
                    decode_epoch_q <= decode_epoch_q + 8'd1;
                  end
                  pack_state_q       <= PACK_STAGED;
                  active_pack_hash_q <= 32'd0;
                  crc32c_q           <= 32'hFFFF_FFFF;
                  cfg_wr_cnt_q       <= 16'd0;
                  manif_magic_q      <= 32'd0;
                  manif_req_caps_q   <= 32'd0;
                  manif_exp_crc_q    <= 32'd0;
                  manif_exp_wrcnt_q  <= 16'd0;
                  manif_lo_wr_q      <= 1'b0;
                  manif_hi_wr_q      <= 1'b0;
                  lut_written_q      <= 256'd0;
                  tpl_written_q      <= 256'd0;
                  uoc_flush_pulse_q  <= 1'b1;
                  cstack_sp_q        <= 5'd0;
                  fsm_q              <= FSM_IDLE;
                  xcmd_ok_q          <= 1'b1;
                end
              end
              2'd2: begin // SWITCH_BANK (unsupported on single-bank Nano -> clean reject)
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= cfg_locked_c ? FAULT_CTRL_LOCKED : FAULT_CTRL_BAD_STATE;
              end
              default: begin
                xcmd_reject_q <= 1'b1;
                xcmd_fault_q  <= FAULT_CTRL_BAD_STATE;
              end
            endcase
          end

          XCMD_VALIDATE: begin
            if (cfg_locked_c) begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= FAULT_CTRL_LOCKED;
            end else if (pack_state_q != PACK_STAGED) begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= FAULT_CTRL_BAD_STATE;
            end else if (!manif_lo_wr_q || !manif_hi_wr_q || (manif_magic_q != MANIFEST_MAGIC)) begin
              // Fail-closed back to PACK_EMPTY on missing/corrupt manifest
              pack_state_q       <= PACK_EMPTY;
              active_pack_hash_q <= 32'd0;
              crc32c_q           <= 32'hFFFF_FFFF;
              cfg_wr_cnt_q       <= 16'd0;
              manif_lo_wr_q      <= 1'b0;
              manif_hi_wr_q      <= 1'b0;
              lut_written_q      <= 256'd0;
              tpl_written_q      <= 256'd0;
              xcmd_reject_q      <= 1'b1;
              xcmd_fault_q       <= FAULT_CTRL_BAD_HASH;
            end else if ((manif_req_caps_q & ~hw_caps_i) != 32'd0) begin
              pack_state_q       <= PACK_EMPTY;
              active_pack_hash_q <= 32'd0;
              crc32c_q           <= 32'hFFFF_FFFF;
              cfg_wr_cnt_q       <= 16'd0;
              manif_lo_wr_q      <= 1'b0;
              manif_hi_wr_q      <= 1'b0;
              lut_written_q      <= 256'd0;
              tpl_written_q      <= 256'd0;
              xcmd_reject_q      <= 1'b1;
              xcmd_fault_q       <= FAULT_CTRL_CAPS_MISMATCH;
            end else if ((manif_exp_wrcnt_q == 16'd0) ||
                         (cfg_wr_cnt_q != manif_exp_wrcnt_q) ||
                         ((~crc32c_q) != manif_exp_crc_q)) begin
              // R16 integrity/tamper or interrupted-load detection -> fail-closed PACK_EMPTY!
              pack_state_q       <= PACK_EMPTY;
              active_pack_hash_q <= 32'd0;
              crc32c_q           <= 32'hFFFF_FFFF;
              cfg_wr_cnt_q       <= 16'd0;
              manif_lo_wr_q      <= 1'b0;
              manif_hi_wr_q      <= 1'b0;
              lut_written_q      <= 256'd0;
              tpl_written_q      <= 256'd0;
              xcmd_reject_q      <= 1'b1;
              xcmd_fault_q       <= FAULT_CTRL_INTEGRITY;
            end else begin
              pack_state_q <= PACK_VALIDATED;
              xcmd_ok_q    <= 1'b1;
            end
          end

          XCMD_ACTIVATE: begin
            if (cfg_locked_c) begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= FAULT_CTRL_LOCKED;
            end else if (pack_state_q != PACK_VALIDATED) begin
              // Interrupted load (STAGED) or EMPTY fails closed & scrubs partial tables!
              if (pack_state_q == PACK_STAGED) begin
                pack_state_q       <= PACK_EMPTY;
                active_pack_hash_q <= 32'd0;
                crc32c_q           <= 32'hFFFF_FFFF;
                cfg_wr_cnt_q       <= 16'd0;
                manif_lo_wr_q      <= 1'b0;
                manif_hi_wr_q      <= 1'b0;
                lut_written_q      <= 256'd0;
                tpl_written_q      <= 256'd0;
                xcmd_fault_q       <= FAULT_CTRL_INTEGRITY;
              end else begin
                xcmd_fault_q <= FAULT_CTRL_BAD_STATE;
              end
              xcmd_reject_q <= 1'b1;
            end else if (macro_inflight_i || (fsm_q != FSM_IDLE)) begin
              pack_state_q    <= PACK_QUIESCING;
              activate_pend_q <= 1'b1;
            end else begin
              pack_state_q       <= PACK_ACTIVE;
              active_pack_hash_q <= manif_exp_crc_q;
              decode_epoch_q     <= decode_epoch_q + 8'd1;
              uoc_flush_pulse_q  <= 1'b1;
              cstack_sp_q        <= 5'd0;
              xcmd_ok_q          <= 1'b1;
            end
          end

          XCMD_ENTER: begin
            if (pack_state_q == PACK_ACTIVE) begin
              xcmd_ok_q <= 1'b1;
            end else begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= FAULT_CTRL_BAD_STATE;
            end
          end

          XCMD_LEAVE: begin
            cstack_sp_q <= 5'd0;
            fsm_q       <= FSM_IDLE;
            xcmd_ok_q   <= 1'b1;
          end

          XCMD_INVALIDATE: begin
            if (cfg_locked_c) begin
              xcmd_reject_q <= 1'b1;
              xcmd_fault_q  <= FAULT_CTRL_LOCKED;
            end else begin
              pack_state_q       <= PACK_EMPTY;
              active_pack_hash_q <= 32'd0;
              decode_epoch_q     <= decode_epoch_q + 8'd1;
              crc32c_q           <= 32'hFFFF_FFFF;
              cfg_wr_cnt_q       <= 16'd0;
              manif_lo_wr_q      <= 1'b0;
              manif_hi_wr_q      <= 1'b0;
              lut_written_q      <= 256'd0;
              tpl_written_q      <= 256'd0;
              uoc_flush_pulse_q  <= 1'b1;
              cstack_sp_q        <= 5'd0;
              fsm_q              <= FSM_IDLE;
              xcmd_ok_q          <= 1'b1;
            end
          end
        endcase
      end

      // ------------------------------------------- Guest Execution Pipeline
      if (!native_bypass_o && !xcmd_valid_i && !activate_pend_q) begin
        unique case (fsm_q)
          FSM_IDLE: begin
            if (guest_req_valid_i && !cfg_valid_i) begin
              if (pack_state_q != PACK_ACTIVE) begin
                trap_valid_q <= 1'b1;
                trap_cause_q <= FAULT_PACK_INACTIVE;
                trap_pc_q    <= guest_pc_i;
              end else if (uoc_hit_c) begin
                // Fast warm UOC hit: direct emit on next cycle (no SRAM lookup)
                req_pc_q            <= guest_pc_i;
                emitted_w0_q        <= uoc_hit_w0_c;
                emitted_w1_q        <= uoc_hit_w1_c;
                emit_cnt_q          <= uoc_hit_cnt_c;
                emit_glen_q         <= uoc_hit_len_c;
                emit_next_pc_q      <= guest_pc_i + {{(XLEN-4){1'b0}}, uoc_hit_len_c};
                emit_is_cstack_q    <= 1'b0;
                emit_cstack_taken_q <= 1'b0;
                emit_is_vec128_q    <= uoc_hit_vec_c;
                emit_is_mem_q       <= uoc_hit_mem_c;
                emit_mem_sz_q       <= uoc_hit_msz_c;
                emit_uoc_hit_q      <= 1'b1;
                pmu_uoc_hits_q      <= pmu_uoc_hits_q + 32'd1;
                fsm_q               <= FSM_EMIT;
              end else begin
                // Cold path: LUT SRAM read already launched this cycle
                req_pc_q         <= guest_pc_i;
                req_bytes_q      <= guest_bytes_i;
                req_bcond_q      <= branch_cond_i;
                emit_uoc_hit_q   <= 1'b0;
                pmu_uoc_misses_q <= pmu_uoc_misses_q + 32'd1;
                fsm_q            <= FSM_LUT_RD;
              end
            end
          end

          FSM_LUT_RD: begin
            lut_desc_q <= lut_rdata_w[23:1];

            if (!lut_d_valid_c) begin
              trap_valid_q <= 1'b1;
              trap_cause_q <= FAULT_UNKNOWN_OP;
              trap_pc_q    <= req_pc_q;
              fsm_q        <= FSM_IDLE;
            end else if (lut_d_cs_op_c != CS_NONE) begin
              if (cs_fault_c) begin
                trap_valid_q <= 1'b1;
                trap_cause_q <= cs_cause_c;
                trap_pc_q    <= req_pc_q;
                fsm_q        <= FSM_IDLE;
              end else begin
                if (cs_push_en_c) begin
                  cstack_q[cstack_sp_q[CS_PTR_W-1:0]] <= cs_push_val_c;
                end
                if (cs_sp_upd_c) begin
                  cstack_sp_q <= cs_sp_next_c;
                end
                pmu_cstack_ops_q    <= pmu_cstack_ops_q + 32'd1;
                emit_cnt_q          <= 2'd0;
                emitted_w0_q        <= 32'h0000_0013; // Architectural NOP placeholder
                emitted_w1_q        <= 32'h0000_0013;
                emit_glen_q         <= lut_d_glen_c;
                emit_next_pc_q      <= cs_next_pc_c;
                emit_is_cstack_q    <= 1'b1;
                emit_cstack_taken_q <= cs_taken_c;
                emit_is_vec128_q    <= 1'b0;
                emit_is_mem_q       <= 1'b0;
                emit_mem_sz_q       <= 4'd0;
                fsm_q               <= FSM_EMIT;
              end
            end else if (lut_d_ucnt_c == 2'd0) begin
              // Pure zero-uop guest NOP
              emit_cnt_q          <= 2'd0;
              emitted_w0_q        <= 32'h0000_0013;
              emitted_w1_q        <= 32'h0000_0013;
              emit_glen_q         <= lut_d_glen_c;
              emit_next_pc_q      <= lut_fallthrough_pc_c;
              emit_is_cstack_q    <= 1'b0;
              emit_cstack_taken_q <= 1'b0;
              emit_is_vec128_q    <= lut_rdata_w[18];
              emit_is_mem_q       <= lut_rdata_w[19];
              emit_mem_sz_q       <= lut_rdata_w[23:20];
              fsm_q               <= FSM_EMIT;
            end else begin
              // TPL0 SRAM read already launched this cycle
              emit_glen_q         <= lut_d_glen_c;
              emit_next_pc_q      <= lut_fallthrough_pc_c;
              emit_is_cstack_q    <= 1'b0;
              emit_cstack_taken_q <= 1'b0;
              emit_is_vec128_q    <= lut_rdata_w[18];
              emit_is_mem_q       <= lut_rdata_w[19];
              emit_mem_sz_q       <= lut_rdata_w[23:20];
              fsm_q               <= FSM_TPL0_RD;
            end
          end

          FSM_TPL0_RD: begin
            emitted_w0_q <= apply_tpl_patch(tpl_rdata_w[38:0], req_bytes_q[52:0]);
            if ((lut_desc_q[8:7] == 2'd2) && (EMIT_W >= 2)) begin
              // TPL1 SRAM read already launched this cycle
              fsm_q <= FSM_TPL1_RD;
            end else begin
              emit_cnt_q   <= 2'd1;
              emitted_w1_q <= 32'h0000_0013;
              fsm_q        <= FSM_EMIT;
            end
          end

          FSM_TPL1_RD: begin
            emitted_w1_q <= apply_tpl_patch(tpl_rdata_w[38:0], req_bytes_q[52:0]);
            emit_cnt_q   <= 2'd2;
            fsm_q        <= FSM_EMIT;
          end

          FSM_EMIT: begin
            if (emit_ready_i) begin
              fsm_q <= FSM_IDLE;
            end
          end

          default: begin
            fsm_q <= FSM_IDLE;
          end
        endcase
      end
    end
  end

  // =========================================================================
  // 10. Output Assignments
  // =========================================================================
  assign emit_valid_o         = (!native_bypass_o) && (fsm_q == FSM_EMIT);
  assign emit_count_o         = emit_cnt_q;
  assign emit_guest_pc_o      = req_pc_q;
  assign emit_guest_len_o     = emit_glen_q;
  assign emit_next_guest_pc_o = emit_next_pc_q;
  assign emit_is_cstack_o     = emit_is_cstack_q;
  assign emit_cstack_taken_o  = emit_cstack_taken_q;
  assign emit_is_vec128_o     = emit_is_vec128_q;
  assign emit_is_mem_o        = emit_is_mem_q;
  assign emit_mem_sz_o        = emit_mem_sz_q;
  assign emit_uoc_hit_o       = emit_uoc_hit_q;
  assign mbist_dout_o         = mbist_sel_q ? tpl_rdata_w : lut_rdata_w;

  if (EMIT_W == 1) begin : g_emit1
    assign emit_bits_o = emitted_w0_q;
  end else begin : g_emit2
    assign emit_bits_o = {emitted_w1_q, emitted_w0_q};
  end

  // Narrow unused-signal sink for parameterized configurations (EMIT_W=1 / UOC_ENTRIES=0)
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ok_w = &{1'b0,
      dft_scan_en_i,
      mbist_we_i, mbist_addr_i, mbist_din_i,
      xcmd_arg_i[63:36], xcmd_arg_i[3:2],
      req_bytes_q[63:53],
      tpl_rdata_w[63:39],
      uoc_flush_pulse_q, emitted_w1_q,
      uoc_fill_en_c, uoc_fill_pc_c, uoc_fill_cnt_c, uoc_fill_len_c,
      uoc_fill_w0_c, uoc_fill_w1_c, uoc_fill_vec_c, uoc_fill_mem_c, uoc_fill_msz_c};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
`endif // MOSAIC_CHIMERA_NANO_MCU_FE_SV_
