// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_id_rf_stage.sv -- High-IPC Instruction Decode (RV64IMACB + Zicond +
// Chimera-Nano Pipelined µop Injection), 16-Bank 2R1W SDP BSRAM Register File,
// RV64A/Zabha/Zacas & RVV 1.0 Decode Overlays, Bank-Aware Forwarding Network.
//
// v4.1 Upgrades:
//   * Full RV64B (`Zba/Zbb/Zbs`) + `Zicond` wired directly into BOTH
//     `u_np_decoder` (`CORE_NPIPE` fast path!) and `u_decoder`!
//   * In-pipeline `MUL/DIV/REM` stays in `CORE_NPIPE` fast path (no drain!).
//   * Zero-Bubble IF1/IF2 BPU handoff (`nif_pred_i` latched straight into ID).
//   * Pipelined Chimera-Nano Shared-Backend Injection (`in_guest_pipe_i` /
//     `fe_pipe_*`) with 9-bit bank-aware `{bank[3:0], reg[4:0]}` load-use
//     hazard detection and `MEM -> WB -> RF_WB -> BSRAM` forwarding!
//   * Exact `uses_rs1`/`uses_rs2`-qualified load-use hazard check (eliminates
//     false load-use stalls when immediate bits [24:20] match `ex_rd`!).
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_ID_RF_STAGE_SV_
`define MCU_ID_RF_STAGE_SV_

`default_nettype none

module mcu_id_rf_stage #(
    parameter logic [63:0] RESET_PC      = 64'h0000_0000_8000_0000,
    parameter bit          PIPE_MUL_EN   = 1'b1,
    parameter bit          ASIC_PIPE_OPT = 1'b0
) (
    input  logic                       clk_i,
    input  logic                       rst_i,

    // Pipeline Mode & Stall/Flush Controls
    input  logic                       in_npipe_i,
    input  logic                       in_guest_pipe_i,
    input  logic                       np_enter_i,
    input  logic                       np_flush_id_i,
    input  logic                       np_flush_ex_i,
    input  logic                       np_flush_all_i,
    input  logic                       np_stall_id_i,
    input  logic                       np_stall_ex_i,
    input  logic                       irq_take_i,
    input  logic                       chim_guest_flush_i,
    // Disaggregated Scalar FPU Scoreboard & Mode Controls
    input  logic                       mstatus_fs_on_i,
    input  logic [2:0]                 frm_i,
    input  logic [31:0]                fp_busy_mask_i,
    input  logic [31:0]                fp_wb_clr_mask_i,
    input  logic [31:0]                ex_fp_wr_mask_i,
    input  logic                       vpu_sca_lanes_ready_i,
    input  logic                       vpu_scad_ready_i,
    input  logic                       fpr_scrub_busy_i = 1'b0,

    // IF2 -> ID Inputs (Native NPIPE + IF1/IF2 BPU Prediction + W1.5 Sidecar Pipe-1)
    input  logic                       nif_ready_i,
    input  logic [63:0]                nif_pc_i,
    input  logic [63:0]                nif_next_pc_i,
    input  logic [31:0]                nif_word32_i,
    input  logic                       nif_is_rvc_i,
    input  logic                       nif_in_bram_i,
    input  mcu_core_pkg::bpu_pred_t    nif_pred_i,
    input  logic                       nif_p1_valid_i,
    input  logic [31:0]                nif_p1_word32_i,
    input  logic                       nif_p1_is_rvc_i,
    input  logic                       nif_acc_err_i    = 1'b0,
    input  logic                       nif_acc_err_hi_i = 1'b0,
    input  logic [3:0]                 nif_exc_cause_i  = 4'd1,

    // Chimera-Nano Pipelined Guest µop Injection -> Shared CORE_NPIPE ID (2-Wide Pipe-0 + Pipe-1!)
    input  logic                       fe_pipe_valid_i,
    input  logic [63:0]                fe_pipe_pc_i,
    input  logic [31:0]                fe_pipe_insn32_i,
    input  mcu_core_pkg::fe_sideband_t fe_pipe_sb_i,
    input  mcu_core_pkg::bpu_pred_t    fe_pipe_pred_i,
    input  logic                       fe_pipe_p1_valid_i,
    input  logic [31:0]                fe_pipe_p1_insn32_i,
    input  mcu_core_pkg::fe_p1_sb_t    fe_pipe_p1_sb_i,
    input  logic [31:0]                chim_linmem_base32_i,
    output logic                       fe_pipe_ready_o,

    // ID Stage Outputs (to EX, Core Top Drain Handoff, and Chimera-FE Snoop)
    output logic                       id_v_o,
    output logic                       id_from_guest_o,
    output logic [63:0]                id_pc_o,
    output logic [63:0]                id_next_pc_o,
    output logic [31:0]                id_ir_o,
    output logic                       id_is_rvc_o,
    output logic                       id_acc_err_o,
    output logic                       id_acc_err_hi_o,
    output logic [3:0]                 id_exc_cause_o,
    output mosaic_pkg::decode_ctl_t    np_dec_o,
    output logic                       np_id_is_fast_o,
    output logic                       np_id_lu_o,
    output logic                       np_id_drain_o,
    output mcu_core_pkg::id_to_ex_t    id_to_ex_o,
    output logic                       id_wr_nzcv_o,
    output logic [7:0]                 id_tos_busy_mask_o,

    // EX Load/Mul-Use Hazard Check + Bank-Aware Forwarding Inputs
    input  logic                       ex_v_i,
    input  logic                       ex_from_guest_i,
    input  logic                       ex_is_mul_i,
    input  mosaic_pkg::mem_kind_e      ex_mem_kind_i,
    input  logic [3:0]                 ex_r1_bank_i,
    input  logic [3:0]                 ex_r2_bank_i,
    input  logic [3:0]                 ex_rd_bank_i,
    input  logic [4:0]                 ex_rs1_i,
    input  logic [4:0]                 ex_rs2_i,
    input  logic [4:0]                 ex_rd_i,
    input  logic [3:0]                 ex_p1_r1_bank_i,
    input  logic [3:0]                 ex_p1_r2_bank_i,
    input  logic [4:0]                 ex_p1_rs1_i,
    input  logic [4:0]                 ex_p1_rs2_i,
    input  logic                       mem_v_i,
    input  logic                       mem_reg_wr_i,
    input  logic                       mem_is_load_i,
    input  logic                       mem_is_mul_i,
    input  logic [3:0]                 mem_rd_bank_i,
    input  logic [4:0]                 mem_rd_i,
    input  logic [63:0]                mem_alu_res_i,
    input  logic [63:0]                mem_fwd_data_i,
    input  logic                       mem_ld_hi0_i,
    input  logic                       mem_p1_v_i,
    input  logic                       mem_p1_reg_wr_i,
    input  logic [3:0]                 mem_p1_rd_bank_i,
    input  logic [4:0]                 mem_p1_rd_i,
    input  logic [63:0]                mem_p1_data_i,
    input  logic                       wb_v_i,
    input  logic                       wb_reg_wr_i,
    input  logic [3:0]                 wb_rd_bank_i,
    input  logic [4:0]                 wb_rd_i,
    input  logic [63:0]                wb_data_i,
    input  logic                       wb_p1_v_i,
    input  logic                       wb_p1_reg_wr_i,
    input  logic [3:0]                 wb_p1_rd_bank_i,
    input  logic [4:0]                 wb_p1_rd_i,
    input  logic [63:0]                wb_p1_data_i,

    output logic [63:0]                np_rs1_fwd_o,
    output logic [63:0]                np_rs2_fwd_o,
    output logic [63:0]                np_rs1_nol0_fwd_o,
    output logic [63:0]                np_rs2_nol0_fwd_o,
    output logic                       ex_rs1_from_mem_ld_o,
    output logic                       ex_rs2_from_mem_ld_o,
    output logic                       ex_rs1_hi0_o,
    output logic [63:0]                np_p1_rs1_fwd_o,
    output logic [63:0]                np_p1_rs2_fwd_o,

    // Slow / Non-NPIPE Decode & GPR Read Interface
    input  logic [31:0]                slow_dec_word_i,
    input  logic                       slow_dec_16_i,
    output mosaic_pkg::decode_ctl_t    slow_dec_o,

    input  logic                       slow_rf_re_i,
    input  logic [3:0]                 slow_rf_r1_bank_i,
    input  logic [4:0]                 slow_rf_r1_i,
    input  logic [3:0]                 slow_rf_r2_bank_i,
    input  logic [4:0]                 slow_rf_r2_i,
    output logic                       slow_rf_busy_o,
    output logic [63:0]                rs1_val_o,
    output logic [63:0]                rs2_val_o,
    output logic [63:0]                amo_rd_val_o,
    input  logic [4:0]                 amo_rd_idx_i,

    // Registered Banked GPR Writeback Ports (W0: Primary + Guest/Slow; W1: Unified Sidecar Pipe-1!)
    input  logic                       rf_wb_we_i,
    input  logic                       rf_wb_host_preload_i,
    input  logic [3:0]                 rf_wb_bank_i,
    input  logic [4:0]                 rf_wb_addr_i,
    input  logic [63:0]                rf_wb_data_i,
    input  logic                       rf_wb_p1_we_i,
    input  logic [3:0]                 rf_wb_p1_bank_i,
    input  logic [4:0]                 rf_wb_p1_addr_i,
    input  logic [63:0]                rf_wb_p1_data_i,

    // RV64A/Zabha/Zacas + RVV 1.0 Decode Overlays on Current Slow EXEC Instruction
    input  logic [31:0]                cur_ir_i,
    input  logic                       cur_is_rvc_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]                vtype_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [7:0]                 vl_i,
    input  logic [6:0]                 vstart_i,
    output mcu_core_pkg::amo_dec_t     amo_dec_o,
    output mcu_core_pkg::rvv_dec_t     rvv_dec_o,
    output mcu_core_pkg::fp_dec_t      cur_fp_dec_o,
    output logic [63:0]                vset_new_vtype_o,
    output logic [7:0]                 vset_new_vl_o,
    // [A0-P1-01]: Zero-overhead MBIST collar for u_rf_cold_sram (512x64 ECOS SRAM)
    input  logic                       mbist_en_i   = 1'b0,
    input  logic                       mbist_we_i   = 1'b0,
    input  logic [8:0]                 mbist_addr_i = 9'd0,
    input  logic [63:0]                mbist_din_i  = 64'd0,
    output logic [63:0]                mbist_dout_o
);

  import mcu_core_pkg::*;

  wire pipe_active_c = in_npipe_i || in_guest_pipe_i;

  // =========================================================================
  // 1. NPIPE ID Stage Registers (Native + Pipelined Chimera-Nano Guest)
  // =========================================================================
  logic         id_v_q;
  logic         id_from_guest_q;
  logic [63:0]  id_pc_q;
  logic [63:0]  id_next_pc_q;
  logic [31:0]  id_ir_q;
  logic         id_is_rvc_q;
  logic         id_acc_err_q;
  logic         id_acc_err_hi_q;
  logic [3:0]   id_exc_cause_q;
  bpu_pred_t    id_pred_q;
  fe_sideband_t id_sb_q;

  // W1.5 Sidecar Pipe-1 ID Registers (Unified Native + Guest Dual-Issue!)
  logic         id_p1_v_q;
  logic [31:0]  id_p1_ir_q;
  logic         id_p1_is_rvc_q;
  fe_p1_sb_t    id_p1_sb_q;

  logic         ex_held_q;
  logic [63:0]  ex_rs1_hold_q;
  logic [63:0]  ex_rs2_hold_q;
  logic [63:0]  ex_p1_rs1_hold_q;
  logic [63:0]  ex_p1_rs2_hold_q;

  // Share ONE canonical `mosaic_decoder` + `apply_rvb_zicond_dec` across mutually-exclusive
  // active pipeline (`in_npipe_i || in_guest_pipe_i`) vs slow (`CORE_FETCH` / slow `CORE_GUEST_FE`)!
  wire [31:0] dec0_word_c = pipe_active_c ? id_ir_q     : slow_dec_word_i;
  wire        dec0_16_c   = pipe_active_c ? id_is_rvc_q : slow_dec_16_i;

  mosaic_pkg::decode_ctl_t np_dec_raw_w, np_dec_ext_c;
  p1_alu_dec_t             p1_dec_ext_c;

  mosaic_decoder u_np_decoder (
      .insn_raw (dec0_word_c),
      .insn16   (dec0_16_c),
      .ctl      (np_dec_raw_w)
  );

  // Full RV64B (Zba/Zbb/Zbs) + Zicond + Compact Pipe-1 ALU & Disaggregated Scalar FP Decoders
  assign np_dec_ext_c   = apply_rvb_zicond_dec(dec0_word_c, dec0_16_c, np_dec_raw_w);
  assign p1_dec_ext_c   = decode_p1_alu_fast(id_p1_ir_q, id_p1_is_rvc_q);

  // Share one `decode_scalar_fp()` across mutually-exclusive NPIPE ID & slow CORE_EXEC!
  wire [31:0] fp_dec0_ir_c  = in_npipe_i ? id_ir_q     : cur_ir_i;
  wire        fp_dec0_rvc_c = in_npipe_i ? id_is_rvc_q : cur_is_rvc_i;
  fp_dec_t np_fp_dec_c, p1_fp_dec_c;
  assign np_fp_dec_c    = decode_scalar_fp(fp_dec0_ir_c, fp_dec0_rvc_c, frm_i);
  assign p1_fp_dec_c    = decode_p1_fp_fast(id_p1_ir_q,  id_p1_is_rvc_q, frm_i);
  assign cur_fp_dec_o   = np_fp_dec_c;

  assign np_dec_o       = np_dec_ext_c;
  assign slow_dec_o     = np_dec_ext_c;

  assign id_v_o          = id_v_q;
  assign id_from_guest_o = id_from_guest_q;
  assign id_pc_o         = id_pc_q;
  assign id_next_pc_o    = id_next_pc_q;
  assign id_ir_o         = id_ir_q;
  assign id_is_rvc_o     = id_is_rvc_q;
  assign id_acc_err_o    = id_acc_err_q;
  assign id_acc_err_hi_o = id_acc_err_hi_q;
  assign id_exc_cause_o  = id_exc_cause_q;
  // Guest pipe is strictly independent of native EX branch squash (`ex_squash_w`): use `np_flush_all_i`!
  assign fe_pipe_ready_o = in_guest_pipe_i && !np_stall_id_i && !np_flush_all_i;

  // Bank-Aware ID Classification & Exact Load-Use Hazard Detection
  logic [9:0] np_id_rs12_c;
  logic [3:0] id_r1_bank_c, id_r2_bank_c, id_rd_bank_c;
  logic [4:0] id_rd_c;
  logic       id_reg_wr_c;
  logic       np_id_is_fast_c;
  logic       np_id_lu_c;
  logic       np_id_drain_c;
  logic       pipe_cold_stall_c;

  assign id_r1_bank_c = id_from_guest_q ? id_sb_q.r1_bank : 4'd0;
  assign id_r2_bank_c = id_from_guest_q ? id_sb_q.r2_bank : 4'd0;
  assign id_rd_bank_c = id_from_guest_q ? id_sb_q.rd_bank : 4'd0;
  assign id_rd_c      = (id_from_guest_q && id_sb_q.cmp_to_rd) ? id_ir_q[11:7] : np_dec_ext_c.rd;
  assign id_reg_wr_c  = (np_dec_ext_c.reg_write ||
                         (id_from_guest_q && (id_sb_q.cmp_to_rd ||
                          ((id_rd_bank_c >= 4'd2) && !np_dec_ext_c.is_branch &&
                           (np_dec_ext_c.mem_kind != mosaic_pkg::MEM_STORE))))) &&
                        !((id_rd_bank_c[3:1] == 3'd0) && (id_rd_c == 5'd0));

  // Disaggregated Scalar FP (`RV64F + Zfh + Zfbfmin`) NPIPE Fast Qualification
  wire id_p0_fp_fast_c = !id_from_guest_q && mstatus_fs_on_i && np_fp_dec_c.valid && np_fp_dec_c.is_npipe_ok;
  wire id_p1_fp_act_c  = id_v_q && id_p1_v_q && !id_from_guest_q && mstatus_fs_on_i &&
                         p1_fp_dec_c.valid && p1_fp_dec_c.is_p1_ok;

  // MUL/DIV/REM + Full RV64B + Zicond + Disaggregated Scalar FP + Pipelined Guest µops ALL stay in CORE_NPIPE!
  assign np_id_is_fast_c = id_acc_err_q    ? 1'b0
                         : id_from_guest_q ? 1'b1
                         : np_fp_dec_c.is_fp_insn ? id_p0_fp_fast_c
                         : (
                           np_dec_ext_c.valid && !np_dec_ext_c.illegal &&
                           !np_dec_ext_c.is_system &&
                           !np_dec_ext_c.is_miscmem && !np_dec_ext_c.csr_reads && !np_dec_ext_c.csr_writes &&
                           (id_is_rvc_q || (
                             (id_ir_q[6:0] != mosaic_pkg::OP_V) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_LOAD_FP) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_STORE_FP) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_AMO) &&
                             (id_ir_q[6:0] != OP_CUSTOM0))) &&
                           ((np_dec_ext_c.mem_kind == mosaic_pkg::MEM_NONE) ||
                            (np_dec_ext_c.mem_kind == mosaic_pkg::MEM_LOAD) ||
                            (np_dec_ext_c.mem_kind == mosaic_pkg::MEM_STORE)));

  assign np_id_rs12_c       = pre_extract_rs1_rs2(id_ir_q[24:0]);
  wire [9:0] p1_id_rs12_c   = pre_extract_rs1_rs2(id_p1_ir_q[24:0]);

  wire id_idx_uses_rs2_c = id_from_guest_q && id_sb_q.linmem_idx_en && !id_sb_q.linmem_idx_p1;
  wire id_idx_uses_p1_c  = id_from_guest_q && id_sb_q.linmem_idx_en &&  id_sb_q.linmem_idx_p1;

  wire id_needs_rs1_c    = id_p0_fp_fast_c
                         ? !np_fp_dec_c.src1_fp
                         : (np_dec_ext_c.uses_rs1 || np_dec_ext_c.is_branch || np_dec_ext_c.is_jalr ||
                            np_dec_ext_c.is_muldiv || (np_dec_ext_c.mem_kind != mosaic_pkg::MEM_NONE));
  wire np_csr_loc_rd_c   = in_npipe_i && id_v_q && !id_from_guest_q && !id_is_rvc_q &&
                           (id_ir_q[6:0] == mosaic_pkg::OP_SYSTEM) &&
                           (id_ir_q[14:12] != 3'b000) &&
                           (id_ir_q[31:20] == CSR_CHIM_LOCAL_DATA);
  wire id_needs_rs2_c    = (!id_p0_fp_fast_c &&
                            (np_dec_ext_c.uses_rs2 || np_dec_ext_c.is_branch ||
                             np_dec_ext_c.is_muldiv || (np_dec_ext_c.mem_kind == mosaic_pkg::MEM_STORE) ||
                             id_idx_uses_rs2_c)) || np_csr_loc_rd_c;
  wire id_p1_act_c       = id_v_q && id_p1_v_q && !id_p1_fp_act_c && p1_dec_ext_c.valid;
  wire [3:0] id_p1_r1_bank_c = id_from_guest_q ? id_p1_sb_q.r1_bank : 4'd0;
  wire [3:0] id_p1_r2_bank_c = id_from_guest_q ? id_p1_sb_q.r2_bank : 4'd0;
  wire [3:0] id_p1_rd_bank_c = id_from_guest_q ? id_p1_sb_q.rd_bank : 4'd0;
  wire [4:0] id_p1_rd_c      = p1_dec_ext_c.rd;
  wire       id_p1_reg_wr_c  = id_p1_act_c &&
                               (p1_dec_ext_c.reg_write ||
                                (id_from_guest_q && (id_p1_rd_bank_c >= 4'd2))) &&
                               !((id_p1_rd_bank_c[3:1] == 3'd0) && (id_p1_rd_c == 5'd0));
  wire p1_needs_rs1_c    = (id_p1_act_c && p1_dec_ext_c.uses_rs1) || (id_v_q && id_idx_uses_p1_c);
  wire p1_needs_rs2_c    = id_p1_act_c && p1_dec_ext_c.uses_rs2 && !(id_from_guest_q && id_p1_sb_q.imm_override);
  wire ex_rd_is_x0_c     = (ex_rd_bank_i[3:1] == 3'd0) && (ex_rd_i == 5'd0);

  wire [4:0] id_eff_rs1_c    = id_p0_fp_fast_c ? np_fp_dec_c.rs1 : np_dec_ext_c.rs1;
  wire [4:0] id_eff_rs2_c    = id_idx_uses_rs2_c ? id_ir_q[24:20] : np_dec_ext_c.rs2;
  wire [4:0] id_eff_p1_rs1_c = id_idx_uses_p1_c  ? id_p1_ir_q[19:15] : p1_dec_ext_c.rs1;
  wire p0_uses_ex_rd_c   = (id_needs_rs1_c && ({id_r1_bank_c, id_eff_rs1_c} == {ex_rd_bank_i, ex_rd_i})) ||
                           (id_needs_rs2_c && !(id_from_guest_q && id_sb_q.imm_override && !np_dec_ext_c.is_branch &&
                                                (np_dec_ext_c.mem_kind != mosaic_pkg::MEM_STORE) && !id_idx_uses_rs2_c) &&
                            ({id_r2_bank_c, id_eff_rs2_c} == {ex_rd_bank_i, ex_rd_i}));
  wire p1_uses_ex_rd_c   = (p1_needs_rs1_c && ({id_p1_r1_bank_c, id_eff_p1_rs1_c} == {ex_rd_bank_i, ex_rd_i})) ||
                           (p1_needs_rs2_c && ({id_p1_r2_bank_c, p1_dec_ext_c.rs2} == {ex_rd_bank_i, ex_rd_i}));

  // v4.6: Pure Guest Pipe-0 ALU (incl. flag-setting ALU/shifts & non-branch compares!) & Guest Store-Data
  // bypass `mem_ld_fin_i` with 0-cycle load-use while keeping `L0 -> I08` and `L0 -> g_ex_squash_c` 100% severed!
  wire id_guest_alu_byp_ok_c  = id_from_guest_q &&
                                (np_dec_ext_c.mem_kind == mosaic_pkg::MEM_NONE) &&
                                !np_dec_ext_c.is_muldiv && (!np_dec_ext_c.is_branch || id_sb_q.cmp_to_rd) &&
                                !id_sb_q.is_linmem && !id_sb_q.g_br_chk &&
                                !id_sb_q.alu_ext_v;
  wire id_guest_st_dat_only_c = id_from_guest_q &&
                                (np_dec_ext_c.mem_kind == mosaic_pkg::MEM_STORE) &&
                                !(id_needs_rs1_c && ({id_r1_bank_c, np_dec_ext_c.rs1} == {ex_rd_bank_i, ex_rd_i}));
  wire id_fp_int_rs1_lu_c     = id_p0_fp_fast_c && np_fp_dec_c.is_alu && !np_fp_dec_c.src1_fp &&
                                ({4'd0, np_fp_dec_c.rs1} == {ex_rd_bank_i, ex_rd_i});

  // 32-bit In-Order Scalar FP Scoreboard Hazard Check (RAW + WAW + Structural Lane/DivSqrt!)
  wire [31:0] fp_eff_busy_c = (fp_busy_mask_i & ~fp_wb_clr_mask_i) | ex_fp_wr_mask_i;
  wire p0_fp_sb_haz_c       = id_v_q && id_p0_fp_fast_c && (
                                (np_fp_dec_c.src1_fp && fp_eff_busy_c[np_fp_dec_c.rs1]) ||
                                (np_fp_dec_c.src2_fp && fp_eff_busy_c[np_fp_dec_c.rs2]) ||
                                (np_fp_dec_c.src3_fp && fp_eff_busy_c[np_fp_dec_c.rs3]) ||
                                (np_fp_dec_c.dst_fp  && fp_eff_busy_c[np_fp_dec_c.rd])
                              );
  wire p1_fp_sb_haz_c       = id_p1_fp_act_c && (
                                (p1_fp_dec_c.src1_fp && fp_eff_busy_c[p1_fp_dec_c.rs1]) ||
                                (p1_fp_dec_c.src2_fp && fp_eff_busy_c[p1_fp_dec_c.rs2]) ||
                                (p1_fp_dec_c.src3_fp && fp_eff_busy_c[p1_fp_dec_c.rs3]) ||
                                (p1_fp_dec_c.dst_fp  && fp_eff_busy_c[p1_fp_dec_c.rd])
                              );
  wire fp_struct_haz_c      = id_v_q && (
                                (((id_p0_fp_fast_c && np_fp_dec_c.is_alu) || id_p1_fp_act_c) && !vpu_sca_lanes_ready_i) ||
                                (id_p0_fp_fast_c && np_fp_dec_c.is_divsqrt && !vpu_scad_ready_i)
                              );
  wire np_id_fp_haz_c       = p0_fp_sb_haz_c || p1_fp_sb_haz_c || fp_struct_haz_c ||
                              (fpr_scrub_busy_i && id_v_q && (id_p0_fp_fast_c || id_p1_fp_act_c || np_fp_dec_c.valid));

  // True 0-Cycle Load-Use on Pipe-0 (ASIC_PIPE_OPT=0) OR clean 1-Cycle Load-Use Interlock (ASIC_PIPE_OPT=1)!
  // Plus 1-cycle-per-port Cold GPR backing-SRAM refill stall (0 cycles on all Hot tier regs!).
  assign np_id_lu_c      = np_id_fp_haz_c || pipe_cold_stall_c || (
                           id_v_q && ex_v_i && !ex_rd_is_x0_c && (
                             (ex_is_mul_i && (p0_uses_ex_rd_c || p1_uses_ex_rd_c)) ||
                             ((ex_mem_kind_i == mosaic_pkg::MEM_LOAD) &&
                              (ASIC_PIPE_OPT
                                ? (p0_uses_ex_rd_c || id_fp_int_rs1_lu_c || p1_uses_ex_rd_c)
                                : ((ex_from_guest_i && p0_uses_ex_rd_c && !(id_guest_alu_byp_ok_c || id_guest_st_dat_only_c)) ||
                                   id_fp_int_rs1_lu_c ||
                                   p1_uses_ex_rd_c)))
                           ));

  // Drain only applies to Native NPIPE (Guest pipeline drain is driven directly by u_chimera_fe!)
  assign np_id_drain_c   = in_npipe_i && (irq_take_i || (id_v_q && !np_id_is_fast_c) || (!id_v_q && !nif_in_bram_i));

  assign np_id_is_fast_o = np_id_is_fast_c;
  assign np_id_lu_o      = np_id_lu_c;
  assign np_id_drain_o   = np_id_drain_c;

  // Chimera-FE Hazard Snoop Signals (NZCV writes & Bank-1 8-Slot Stack-RAT x16..x23 writes in ID P0+P1)
  assign id_wr_nzcv_o = id_v_q && id_from_guest_q &&
                        ((id_sb_q.wr_nzcv != 3'd0) || (id_p1_act_c && (id_p1_sb_q.wr_nzcv != 3'd0)));
  always_comb begin : comb_id_tos_busy
    id_tos_busy_mask_o = 8'd0;
    if (id_v_q && id_from_guest_q && id_reg_wr_c && (id_rd_bank_c == 4'd1) && (id_rd_c[4:3] == 2'b10)) begin
      id_tos_busy_mask_o[id_rd_c[2:0]] = 1'b1;
    end
    if (id_p1_act_c && id_from_guest_q && id_p1_reg_wr_c && (id_p1_rd_bank_c == 4'd1) && (id_p1_rd_c[4:3] == 2'b10)) begin
      id_tos_busy_mask_o[id_p1_rd_c[2:0]] = 1'b1;
    end
  end

  // Pack ID -> EX Payload (Canonical W1.5 Dual-Issue Pipe-0 + Pipe-1 + Pipelined Chimera-Nano!)
  always_comb begin : comb_id_to_ex
    logic p0_go_v;
    p0_go_v = id_v_q && np_id_is_fast_c && !np_id_lu_c && (id_from_guest_q || !irq_take_i);

    id_to_ex_o               = '0;
    id_to_ex_o.valid         = p0_go_v;
    id_to_ex_o.pc            = id_pc_q;
    id_to_ex_o.next_pc       = (id_from_guest_q && id_sb_q.g_br_chk) ? {32'd0, id_sb_q.g_br_next_pc} : id_next_pc_q;
    id_to_ex_o.pred_taken    = id_from_guest_q ? (id_sb_q.g_br_chk && id_sb_q.g_br_pred_tkn) : id_pred_q.taken;
    id_to_ex_o.pred_tgt      = id_pred_q.target;
    id_to_ex_o.pred_ghr      = id_pred_q.ghr;
    id_to_ex_o.pred_btb_hit  = id_pred_q.btb_hit;
    id_to_ex_o.pred_btb_way  = id_pred_q.btb_way;
    id_to_ex_o.pred_cnt      = id_pred_q.bht_cnt;
    id_to_ex_o.pred_prov     = id_pred_q.prov;
    id_to_ex_o.pred_alt_diff = id_pred_q.alt_diff;
    id_to_ex_o.pred_t1_ctr   = id_pred_q.t1_ctr;
    id_to_ex_o.pred_t2_ctr   = id_pred_q.t2_ctr;
    id_to_ex_o.pred_t1_u     = id_pred_q.t1_u;
    id_to_ex_o.pred_t2_u     = id_pred_q.t2_u;
    id_to_ex_o.r1_bank       = id_r1_bank_c;
    id_to_ex_o.r2_bank       = id_r2_bank_c;
    id_to_ex_o.rd_bank       = id_rd_bank_c;
    id_to_ex_o.rs1           = id_p0_fp_fast_c ? np_fp_dec_c.rs1 : np_dec_ext_c.rs1;
    id_to_ex_o.rs2           = id_idx_uses_rs2_c ? id_ir_q[24:20]
                             : (id_p0_fp_fast_c ? np_fp_dec_c.rs2 : np_dec_ext_c.rs2);
    id_to_ex_o.rd            = id_p0_fp_fast_c ? np_fp_dec_c.rd  : id_rd_c;
    id_to_ex_o.reg_write     = id_p0_fp_fast_c ? 1'b0            : id_reg_wr_c;
    id_to_ex_o.uses_rs1      = id_p0_fp_fast_c ? !np_fp_dec_c.src1_fp : np_dec_ext_c.uses_rs1;
    id_to_ex_o.uses_imm      = id_p0_fp_fast_c
                             ? (np_fp_dec_c.is_load || np_fp_dec_c.is_store)
                             : ((np_dec_ext_c.uses_imm && !(id_from_guest_q && np_dec_ext_c.is_branch)) ||
                                (id_from_guest_q && id_sb_q.imm_override));
    id_to_ex_o.is_auipc      = !id_p0_fp_fast_c && np_dec_ext_c.is_auipc;
    id_to_ex_o.writes_link   = !id_p0_fp_fast_c && np_dec_ext_c.writes_link;
    id_to_ex_o.is_branch     = !id_p0_fp_fast_c && np_dec_ext_c.is_branch;
    id_to_ex_o.is_jal        = !id_p0_fp_fast_c && np_dec_ext_c.is_jal;
    id_to_ex_o.is_jalr       = !id_p0_fp_fast_c && np_dec_ext_c.is_jalr;
    id_to_ex_o.branch_funct  = np_dec_ext_c.branch_funct;
    id_to_ex_o.alu_op        = np_dec_ext_c.alu_op;
    id_to_ex_o.is_mul        = !id_p0_fp_fast_c && PIPE_MUL_EN && np_dec_ext_c.is_muldiv && !np_dec_ext_c.md_op[2];
    id_to_ex_o.is_muldiv     = !id_p0_fp_fast_c && np_dec_ext_c.is_muldiv && (!PIPE_MUL_EN || np_dec_ext_c.md_op[2]);
    id_to_ex_o.md_op         = np_dec_ext_c.md_op;
    id_to_ex_o.md_w          = np_dec_ext_c.md_w;
    id_to_ex_o.mem_kind      = id_p0_fp_fast_c
                             ? (np_fp_dec_c.is_load  ? mosaic_pkg::MEM_LOAD
                              : np_fp_dec_c.is_store ? mosaic_pkg::MEM_STORE
                                                     : mosaic_pkg::MEM_NONE)
                             : np_dec_ext_c.mem_kind;
    id_to_ex_o.mem_size      = id_p0_fp_fast_c ? np_fp_dec_c.mem_size : np_dec_ext_c.mem_size;
    id_to_ex_o.mem_signed    = id_p0_fp_fast_c ? 1'b0                 : np_dec_ext_c.mem_signed;
    id_to_ex_o.imm           = id_p0_fp_fast_c ? np_fp_dec_c.imm
                             : ((id_from_guest_q && id_sb_q.imm_override) ? id_sb_q.imm_val : np_dec_ext_c.imm);
    id_to_ex_o.br_tgt        = (id_from_guest_q && id_sb_q.g_br_chk) ? id_sb_q.imm_val : (id_pc_q + np_dec_ext_c.imm);

    // Canonical W1.5 Sidecar Pipe-1 Payload (Host Bank-0 + Guest Banks 1..15 + Disaggregated Scalar FP!)
    id_to_ex_o.p1_valid       = p0_go_v && (id_p1_act_c || id_p1_fp_act_c);
    id_to_ex_o.p1_reg_write   = id_p1_reg_wr_c;
    id_to_ex_o.p1_uses_rs1    = id_p1_act_c && p1_dec_ext_c.uses_rs1;
    id_to_ex_o.p1_uses_imm    = id_p1_act_c && (p1_dec_ext_c.uses_imm || (id_from_guest_q && id_p1_sb_q.imm_override));
    id_to_ex_o.p1_is_auipc    = id_p1_act_c && !id_from_guest_q && p1_dec_ext_c.is_auipc;
    id_to_ex_o.p1_r1_bank     = id_p1_r1_bank_c;
    id_to_ex_o.p1_r2_bank     = id_p1_r2_bank_c;
    id_to_ex_o.p1_rd_bank     = id_p1_rd_bank_c;
    id_to_ex_o.p1_rs1         = id_eff_p1_rs1_c;
    id_to_ex_o.p1_rs2         = p1_dec_ext_c.rs2;
    id_to_ex_o.p1_rd          = id_p1_rd_c;
    id_to_ex_o.p1_imm         = (id_from_guest_q && id_p1_sb_q.imm_override)
                              ? (id_p1_sb_q.imm_sext64 ? {{32{id_p1_sb_q.imm_val[31]}}, id_p1_sb_q.imm_val} : {32'd0, id_p1_sb_q.imm_val})
                              : p1_dec_ext_c.imm;
    id_to_ex_o.p1_alu_op      = p1_dec_ext_c.alu_op;
    id_to_ex_o.p1_zext32      = id_from_guest_q && id_p1_sb_q.zext32;
    id_to_ex_o.p1_wr_nzcv        = id_from_guest_q ? id_p1_sb_q.wr_nzcv : 3'd0;
    id_to_ex_o.p1_guest_commit   = id_from_guest_q && id_p1_sb_q.guest_commit;
    id_to_ex_o.p1_guest_extra_ret= id_from_guest_q ? id_p1_sb_q.guest_extra_ret : 2'd0;
    id_to_ex_o.p1_spec_guard     = id_from_guest_q && id_p1_sb_q.spec_guard;

    // Disaggregated Scalar FPU Payload (Pipe-0 -> Lane 0 / DivSqrt / LSU; Pipe-1 -> Lane 1!)
    id_to_ex_o.is_fp_ld       = id_p0_fp_fast_c && np_fp_dec_c.is_load;
    id_to_ex_o.is_fp_st       = id_p0_fp_fast_c && np_fp_dec_c.is_store;
    id_to_ex_o.fp_is_h        = id_p0_fp_fast_c && (np_fp_dec_c.mem_size == mosaic_pkg::SZ_HALF);
    id_to_ex_o.is_fp_alu      = id_p0_fp_fast_c && np_fp_dec_c.is_alu;
    id_to_ex_o.is_fp_ds       = id_p0_fp_fast_c && np_fp_dec_c.is_divsqrt;
    id_to_ex_o.fp_ds_sqrt     = np_fp_dec_c.is_sqrt;
    id_to_ex_o.fp_op          = np_fp_dec_c.op;
    id_to_ex_o.fp_src_fmt     = np_fp_dec_c.src_fmt;
    id_to_ex_o.fp_dst_fmt     = np_fp_dec_c.dst_fmt;
    id_to_ex_o.fp_rm          = np_fp_dec_c.rm;
    id_to_ex_o.fp_rd          = np_fp_dec_c.rd;
    id_to_ex_o.fp_rs1         = np_fp_dec_c.rs1;
    id_to_ex_o.fp_rs2         = np_fp_dec_c.rs2;
    id_to_ex_o.fp_rs3         = np_fp_dec_c.rs3;
    id_to_ex_o.fp_src1_fp     = np_fp_dec_c.src1_fp;
    id_to_ex_o.fp_src2_fp     = np_fp_dec_c.src2_fp;
    id_to_ex_o.fp_src3_fp     = np_fp_dec_c.src3_fp;
    id_to_ex_o.fp_dst_fp      = np_fp_dec_c.dst_fp;
    id_to_ex_o.fp_cvt_is64    = np_fp_dec_c.cvt_is64;
    id_to_ex_o.fp_cvt_signed  = np_fp_dec_c.cvt_signed;
    id_to_ex_o.fp_mod_fs      = np_fp_dec_c.mod_fs;

    id_to_ex_o.p1_is_fp       = id_p1_fp_act_c;
    id_to_ex_o.p1_fp_op       = p1_fp_dec_c.op;
    id_to_ex_o.p1_fp_fmt      = p1_fp_dec_c.dst_fmt;
    id_to_ex_o.p1_fp_rm       = p1_fp_dec_c.rm;
    id_to_ex_o.p1_fp_rd       = p1_fp_dec_c.rd;
    id_to_ex_o.p1_fp_rs1      = p1_fp_dec_c.rs1;
    id_to_ex_o.p1_fp_rs2      = p1_fp_dec_c.rs2;
    id_to_ex_o.p1_fp_rs3      = p1_fp_dec_c.rs3;
    id_to_ex_o.p1_fp_src2_fp  = p1_fp_dec_c.src2_fp;
    id_to_ex_o.p1_fp_src3_fp  = p1_fp_dec_c.src3_fp;

    // Chimera-Nano Shared-Backend Sideband
    id_to_ex_o.from_guest     = id_from_guest_q;
    id_to_ex_o.zext32         = id_from_guest_q && id_sb_q.zext32;
    id_to_ex_o.cmp_to_rd      = id_from_guest_q && id_sb_q.cmp_to_rd;
    id_to_ex_o.cmp32          = id_from_guest_q && id_sb_q.cmp32;
    id_to_ex_o.cmp_imm_swap   = id_from_guest_q && id_sb_q.cmp_imm_swap;
    id_to_ex_o.is_linmem      = id_from_guest_q && id_sb_q.is_linmem;
    id_to_ex_o.linmem_idx_en  = id_from_guest_q && id_sb_q.linmem_idx_en;
    id_to_ex_o.linmem_idx_p1  = id_from_guest_q && id_sb_q.linmem_idx_p1;
    id_to_ex_o.linmem_idx_sh  = id_sb_q.linmem_idx_sh;
    id_to_ex_o.linmem_off     = chim_linmem_base32_i + id_sb_q.imm_val[31:0];
    // [P1-CORE-ZBC-MISMATCH]: Native Zbc carry-less multiply (`clmul`/`clmulh`/`clmulr`) routes through u_shared_alu ext!
    begin
      logic [5:0] zbc_p0_v;
      zbc_p0_v              = (!id_from_guest_q && !id_p0_fp_fast_c) ? decode_zbc_ext(id_ir_q, id_is_rvc_q) : 6'd0;
      id_to_ex_o.alu_ext_v  = id_from_guest_q ? id_sb_q.alu_ext_v  : zbc_p0_v[5];
      id_to_ex_o.alu_ext_op = id_from_guest_q ? id_sb_q.alu_ext_op : zbc_p0_v[4:0];
    end
    id_to_ex_o.alu_cin        = id_sb_q.alu_cin;
    id_to_ex_o.wr_nzcv        = id_from_guest_q ? id_sb_q.wr_nzcv : 3'd0;
    id_to_ex_o.guest_commit   = id_from_guest_q && id_sb_q.guest_commit;
    id_to_ex_o.guest_commit2  = id_from_guest_q && id_sb_q.guest_commit2;
    id_to_ex_o.guest_commit3  = id_from_guest_q && id_sb_q.guest_commit3;
    id_to_ex_o.guest_extra_ret= id_from_guest_q ? id_sb_q.guest_extra_ret : 3'd0;
    id_to_ex_o.cap_kind       = id_from_guest_q ? id_sb_q.cap_kind : 2'd0;
    id_to_ex_o.g_br_chk       = id_from_guest_q && id_sb_q.g_br_chk;
    id_to_ex_o.g_br_kind      = id_sb_q.g_br_kind;
    id_to_ex_o.g_br_cc        = id_sb_q.g_br_cc;
    id_to_ex_o.g_br_inv       = id_from_guest_q && id_sb_q.g_br_inv;
    id_to_ex_o.g_br_use_fe_tgt= id_from_guest_q && id_sb_q.g_br_use_fe_tgt;
    id_to_ex_o.pred_en           = id_from_guest_q && id_sb_q.pred_en;
    id_to_ex_o.pred_cc           = id_sb_q.pred_cc;
    id_to_ex_o.p0_is_younger_swap = id_from_guest_q && id_sb_q.p0_is_younger_swap;
  end

  // =========================================================================
  // 2. W1.5-v5 Dedicated ICS55 55 nm Compact Hybrid Split 4R2W ASIC GPR
  //    Eliminates 11 of 12 FPGA-1RW BSRAM emulation macros (-91.7% GPR SRAM area,
  //    -39.5% total GPR silicon) AND eliminates 100% of u_id_rf SRAM->EX paths!
  //    * Hot Tier (126 x 64b resetless FF 4R2W, x0 hardwired 0 in Banks 0..1):
  //        - Bank 0 [0..31]  : Host M-Mode / FreeRTOS RV64 (0 cold stalls!)
  //        - Bank 1 [0..31]  : Guest Work / Globals / 8-Slot Stack-RAT (0 cold stalls!)
  //        - Banks 2..5[0..15]: Guest Reg-Bank r0..r15 + 4 nested call frames (0 cold stalls!)
  //    * Cold Tier (384 regs, W0-only per v5 LVT invariant -> 1x 512x64_m4 ECOS SRAM):
  //        - Banks 2..5[16..31] + Banks 6..15[0..31]
  //        - Write-Allocate 32-entry Direct-Mapped Cold Register Cache
  //          (`cold_cache_q[0:31]`, indexed by `{bank[0]^reg[4], reg[3:0]}` so
  //          caller Bank N & callee Bank N+1 never conflict on locals 0..15!).
  //          Coherent write-through into `u_rf_cold_sram`; SRAM/Q feeds ONLY
  //          `cold_cache_q` on rare misses (~0.1% of reads, ZERO SRAM->EX path!).
  // =========================================================================
  logic [63:0]  hot_rf_q [0:127];     // Unreset Hot FF tier (slots 0 & 32 unused -> 126x64b!)
  logic [31:0]  host_init_q;          // Tracks post-reset written Bank-0 regs (uninit reads return 0)
  logic [479:0] guest_init_q;         // Tracks written Banks 1..15 regs (scrubbed on rst_i & chim_guest_flush_i)
  logic [7:0]   host_preload_b1_q;    // Tracks Host CSR 0x7C9 preloaded Bank 1 globals [1..8]
  logic [31:0]  host_preload_b2_q;    // Tracks Host CSR 0x7C9 preloaded Bank 2 args/locals [0..31]

  logic         rf_re_c;
  logic [8:0]   rf_r1_addr9_c, rf_r2_addr9_c, rf_p1_r1_addr9_c, rf_p1_r2_addr9_c;
  logic [8:0]   rf_wb_addr9_c, rf_wb_p1_addr9_c;
  logic         rf_wb_is_x0_c, rf_wb_p1_is_x0_c;
  logic [63:0]  rf_rd1_q, rf_rd2_q, p1_rd1_q, p1_rd2_q;

  // Cold-tier backing SRAM (1x 512x64_m4) + 32-entry Write-Allocate Direct-Mapped Cold Cache + 1-entry Victim Bypass
  logic [63:0]  cold_sram_q_w;
  logic [63:0]  cold_cache_q [0:31];
  logic [3:0]   cold_tag_q   [0:31];
  logic [31:0]  cold_v_q;
  logic         cold_pend_q;
  logic [8:0]   cold_pend_addr_q;
  logic         cold_victim_v_q;
  logic [8:0]   cold_victim_addr_q;
  logic [63:0]  cold_victim_dat_q;

  assign rf_r1_addr9_c    = pipe_active_c ? {id_r1_bank_c,    np_id_rs12_c[4:0]} : {slow_rf_r1_bank_i, slow_rf_r1_i};
  assign rf_r2_addr9_c    = np_csr_loc_rd_c ? {slow_rf_r2_bank_i, slow_rf_r2_i}
                          : pipe_active_c   ? {id_r2_bank_c,    np_id_rs12_c[9:5]}
                                            : {slow_rf_r2_bank_i, slow_rf_r2_i};
  assign rf_p1_r1_addr9_c = {id_p1_r1_bank_c, p1_id_rs12_c[4:0]};
  assign rf_p1_r2_addr9_c = {id_p1_r2_bank_c, p1_id_rs12_c[9:5]};
  assign rf_wb_addr9_c    = {rf_wb_bank_i,    rf_wb_addr_i};
  assign rf_wb_p1_addr9_c = {rf_wb_p1_bank_i, rf_wb_p1_addr_i};

  // x0 is hardwired zero in Bank 0 (Host RV64) and Bank 1 (Guest Working Bank); Banks 2..15 are 32 writable locals!
  assign rf_wb_is_x0_c    = (rf_wb_addr9_c[8:6]    == 3'd0) && (rf_wb_addr9_c[4:0]    == 5'd0);
  assign rf_wb_p1_is_x0_c = (rf_wb_p1_addr9_c[8:6] == 3'd0) && (rf_wb_p1_addr9_c[4:0] == 5'd0);

  wire        w0_en_c        = rf_wb_we_i    && !rf_wb_is_x0_c;
  wire        w1_en_c        = rf_wb_p1_we_i && !rf_wb_p1_is_x0_c;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_hot_reg(input logic [8:0] a9);
    return (a9[8:6] == 3'd0) || (!a9[8] && (a9[7] ^ a9[6]) && !a9[4]);
  endfunction

  function automatic logic [6:0] hot_idx7(input logic [8:0] a9);
    return (a9[8:6] == 3'd0) ? {1'b0, a9[5:0]} : {1'b1, ~a9[6], a9[5], a9[3:0]};
  endfunction

  // Caller/callee parity-interleaved 32-entry Cold Cache index (`{bank[0]^reg[4], reg[3:0]}`):
  //   - Bank 2[16..31] -> 16..31; Bank 3[16..31] -> 0..15 (0 conflicts!)
  //   - Bank 6[0..15]  -> 0..15;  Bank 7[0..15]  -> 16..31; Bank 8[0..15] -> 0..15 (0 caller/callee conflicts!)
  function automatic logic [4:0] cold_cidx5(input logic [8:0] a9);
    return {a9[5] ^ a9[4], a9[3:0]};
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic reg_is_init(input logic [8:0] a9);
    if (a9[8:5] == 4'd0) return host_init_q[a9[4:0]];
    return guest_init_q[a9 - 9'd32];
  endfunction

  // Cold-tier miss detection & single-port backing SRAM arbiter (Write-first priority!)
  wire [8:0] cold_a_c [0:3];
  assign cold_a_c[0] = rf_r1_addr9_c;
  assign cold_a_c[1] = rf_r2_addr9_c;
  assign cold_a_c[2] = rf_p1_r1_addr9_c;
  assign cold_a_c[3] = rf_p1_r2_addr9_c;

  wire [3:0] cold_req_port_c;
  assign cold_req_port_c[0] = pipe_active_c ? (id_v_q && id_needs_rs1_c) : slow_rf_re_i;
  assign cold_req_port_c[1] = pipe_active_c ? (id_v_q && id_needs_rs2_c) : slow_rf_re_i;
  assign cold_req_port_c[2] = pipe_active_c && p1_needs_rs1_c;
  assign cold_req_port_c[3] = pipe_active_c && p1_needs_rs2_c;

  logic [3:0] cold_miss_c;
  logic [3:0] cold_fetch_req_c;
  always_comb begin : comb_cold_miss
    for (int k = 0; k < 4; k = k + 1) begin
      logic       is_cold_v, byp_w0_v, cache_hit_v, vic_hit_v, inflight_v;
      logic [4:0] ci_v;
      ci_v                = cold_cidx5(cold_a_c[k]);
      is_cold_v           = cold_req_port_c[k] && !is_hot_reg(cold_a_c[k]) && reg_is_init(cold_a_c[k]);
      byp_w0_v            = w0_en_c && (rf_wb_addr9_c == cold_a_c[k]);
      cache_hit_v         = cold_v_q[ci_v] && (cold_tag_q[ci_v] == cold_a_c[k][8:5]);
      vic_hit_v           = cold_victim_v_q && (cold_victim_addr_q == cold_a_c[k]);
      cold_miss_c[k]      = is_cold_v && !byp_w0_v && !cache_hit_v && !vic_hit_v;
      inflight_v          = cold_pend_q && (cold_pend_addr_q == cold_a_c[k]);
      cold_fetch_req_c[k] = cold_miss_c[k] && !inflight_v;
    end
  end

  assign pipe_cold_stall_c = pipe_active_c && (|cold_miss_c);
  wire   slow_rf_busy_c    = !pipe_active_c && slow_rf_re_i && (cold_miss_c[0] || cold_miss_c[1]);
  assign slow_rf_busy_o    = slow_rf_busy_c;
  assign rf_re_c           = pipe_active_c ? (!np_stall_ex_i && !np_id_lu_c) : (slow_rf_re_i && !slow_rf_busy_c);

  wire        cold_we_c    = w0_en_c && !is_hot_reg(rf_wb_addr9_c);
  wire        cold_rd_go_c = !cold_we_c && (|cold_fetch_req_c);
  logic [8:0] cold_rd_addr_c;
  always_comb begin : comb_cold_rd_pick
    if (cold_fetch_req_c[0])      cold_rd_addr_c = cold_a_c[0];
    else if (cold_fetch_req_c[1]) cold_rd_addr_c = cold_a_c[1];
    else if (cold_fetch_req_c[2]) cold_rd_addr_c = cold_a_c[2];
    else                          cold_rd_addr_c = cold_a_c[3];
  end

  ics55_ecos_sram_512x64_m4 u_rf_cold_sram (
      .CLK  (clk_i),
      .CEB  (mbist_en_i ? 1'b0         : !(cold_we_c || cold_rd_go_c)),
      .GWEB (mbist_en_i ? ~mbist_we_i  : !cold_we_c),
      .WEB  (64'h0000_0000_0000_0000),
      .A    (mbist_en_i ? mbist_addr_i : (cold_we_c ? rf_wb_addr9_c : cold_rd_addr_c)),
      .D    (mbist_en_i ? mbist_din_i  : rf_wb_data_i),
      .Q    (cold_sram_q_w),
      .MARE (1'b0),
      .MAR  (4'b1000)
  );
  assign mbist_dout_o = cold_sram_q_w;

`ifndef SYNTHESIS
  always_ff @(posedge clk_i) begin : assert_w1_hot_only
    if (!rst_i && w1_en_c && !is_hot_reg(rf_wb_p1_addr9_c)) begin
      $fatal(1, "ASIC GPR invariant violated: W1 wrote cold reg bank=%0d reg=%0d",
             rf_wb_p1_bank_i, rf_wb_p1_addr_i);
    end
  end
`endif

  function automatic logic [63:0] read_hybrid_rf(input logic [8:0] a9);
    logic [4:0] ci_v;
    if ((a9[8:6] == 3'd0) && (a9[4:0] == 5'd0))     return 64'd0;
    if (w1_en_c && (rf_wb_p1_addr9_c == a9))        return rf_wb_p1_data_i;
    if (w0_en_c && (rf_wb_addr9_c    == a9))        return rf_wb_data_i;
    if (!reg_is_init(a9))                           return 64'd0;
    if (is_hot_reg(a9))                             return hot_rf_q[hot_idx7(a9)];
    ci_v = cold_cidx5(a9);
    if (cold_v_q[ci_v] && (cold_tag_q[ci_v] == a9[8:5])) return cold_cache_q[ci_v];
    if (cold_victim_v_q && (cold_victim_addr_q == a9))   return cold_victim_dat_q;
    return cold_cache_q[ci_v];
  endfunction

  // Resetless Hot FF write array (126 live 64-bit registers; x0 in Banks 0..1 never written!)
  always_ff @(posedge clk_i) begin : ff_hot_rf_wr
    if (w0_en_c && is_hot_reg(rf_wb_addr9_c)) begin
      hot_rf_q[hot_idx7(rf_wb_addr9_c)] <= rf_wb_data_i;
    end
    if (w1_en_c && is_hot_reg(rf_wb_p1_addr9_c)) begin
      hot_rf_q[hot_idx7(rf_wb_p1_addr9_c)] <= rf_wb_p1_data_i;
    end
  end

  wire [4:0] cold_w_cidx_c     = cold_cidx5(rf_wb_addr9_c);
  wire [4:0] cold_p_cidx_c     = cold_cidx5(cold_pend_addr_q);
  wire       cold_refill_go_c  = cold_pend_q && !(cold_we_c && (cold_w_cidx_c == cold_p_cidx_c));
  wire       cold_vic_in_use_c = cold_victim_v_q && (
                                   (cold_req_port_c[0] && (cold_a_c[0] == cold_victim_addr_q)) ||
                                   (cold_req_port_c[1] && (cold_a_c[1] == cold_victim_addr_q)) ||
                                   (cold_req_port_c[2] && (cold_a_c[2] == cold_victim_addr_q)) ||
                                   (cold_req_port_c[3] && (cold_a_c[3] == cold_victim_addr_q)));
  wire       cold_evict_vic_c  = cold_refill_go_c && !cold_vic_in_use_c && cold_v_q[cold_p_cidx_c] &&
                                 (cold_tag_q[cold_p_cidx_c] != cold_pend_addr_q[8:5]);
  wire [8:0] cold_evict_a9_c   = {cold_tag_q[cold_p_cidx_c],
                                  cold_tag_q[cold_p_cidx_c][0] ^ cold_p_cidx_c[4],
                                  cold_p_cidx_c[3:0]};

  // Resetless 32-Entry Write-Allocate Cold Cache + 1-Entry Victim Bypass payload/tags
  always_ff @(posedge clk_i) begin : ff_cold_cache_data
    if (cold_refill_go_c) begin
      if (cold_evict_vic_c) begin
        cold_victim_addr_q <= cold_evict_a9_c;
        cold_victim_dat_q  <= cold_cache_q[cold_p_cidx_c];
      end
      cold_cache_q[cold_p_cidx_c] <= cold_sram_q_w;
      cold_tag_q[cold_p_cidx_c]   <= cold_pend_addr_q[8:5];
    end
    if (cold_we_c) begin
      cold_cache_q[cold_w_cidx_c] <= rf_wb_data_i;
      cold_tag_q[cold_w_cidx_c]   <= rf_wb_addr9_c[8:5];
    end
    if (cold_rd_go_c) begin
      cold_pend_addr_q <= cold_rd_addr_c;
    end
  end

  // Reset control + guest scrub bitmap + registered 4R read output FFs (pure DFF->EX, ZERO SRAM CLK->Q!)
  always_ff @(posedge clk_i) begin : ff_rf_ctrl_and_rd
    if (rst_i) begin
      host_init_q       <= 32'd0;
      guest_init_q      <= 480'd0;
      host_preload_b1_q <= 8'd0;
      host_preload_b2_q <= 32'd0;
      cold_v_q          <= 32'd0;
      cold_victim_v_q   <= 1'b0;
      cold_pend_q       <= 1'b0;
      rf_rd1_q          <= 64'd0;
      rf_rd2_q          <= 64'd0;
      p1_rd1_q          <= 64'd0;
      p1_rd2_q          <= 64'd0;
    end else begin
      if (w0_en_c && (rf_wb_bank_i == 4'd0))    host_init_q[rf_wb_addr_i]    <= 1'b1;
      if (w1_en_c && (rf_wb_p1_bank_i == 4'd0)) host_init_q[rf_wb_p1_addr_i] <= 1'b1;

      if (chim_guest_flush_i) begin
        // Scrub ALL Banks 3..15 (416 nested-frame regs), Bank 1 scratch, and un-preloaded
        // Bank 1/2 regs; preserve ONLY Host CSR 0x7C9 preloaded globals & args for this launch!
        guest_init_q      <= {416'd0, host_preload_b2_q, 23'd0, host_preload_b1_q, 1'b0};
        host_preload_b1_q <= 8'd0;
        host_preload_b2_q <= 32'd0;
        cold_v_q          <= 32'd0;
        cold_victim_v_q   <= 1'b0;
        cold_pend_q       <= 1'b0;
      end else begin
        if (w0_en_c && (rf_wb_bank_i != 4'd0))    guest_init_q[rf_wb_addr9_c - 9'd32]    <= 1'b1;
        if (w1_en_c && (rf_wb_p1_bank_i != 4'd0)) guest_init_q[rf_wb_p1_addr9_c - 9'd32] <= 1'b1;
        if (rf_wb_host_preload_i && w0_en_c) begin
          if ((rf_wb_bank_i == 4'd1) && (rf_wb_addr_i >= 5'd1) && (rf_wb_addr_i <= 5'd8)) begin
            host_preload_b1_q[3'(rf_wb_addr_i - 5'd1)] <= 1'b1;
          end else if (rf_wb_bank_i == 4'd2) begin
            host_preload_b2_q[rf_wb_addr_i] <= 1'b1;
          end
        end else if (in_guest_pipe_i ||
                     (!rf_wb_host_preload_i && w0_en_c && (rf_wb_bank_i != 4'd0)) ||
                     (w1_en_c && (rf_wb_p1_bank_i != 4'd0))) begin
          // End pre-launch preload window once guest executes/writes so stale preloads never
          // leak across a subsequent cross-guest `chim_guest_flush_i`!
          host_preload_b1_q <= 8'd0;
          host_preload_b2_q <= 32'd0;
        end

        if (cold_refill_go_c) begin
          cold_v_q[cold_p_cidx_c] <= 1'b1;
          if (cold_evict_vic_c) cold_victim_v_q <= 1'b1;
        end
        if (cold_we_c) begin
          cold_v_q[cold_w_cidx_c] <= 1'b1;
          if (cold_victim_v_q && (cold_victim_addr_q == rf_wb_addr9_c) && !cold_evict_vic_c) begin
            cold_victim_v_q <= 1'b0;
          end
        end
        cold_pend_q <= cold_rd_go_c;
      end

      if (rf_re_c) begin
        rf_rd1_q <= read_hybrid_rf(rf_r1_addr9_c);
        rf_rd2_q <= read_hybrid_rf(rf_r2_addr9_c);
        p1_rd1_q <= read_hybrid_rf(rf_p1_r1_addr9_c);
        p1_rd2_q <= read_hybrid_rf(rf_p1_r2_addr9_c);
      end
    end
  end

  wire [63:0] p0_rf_r1_c = rf_rd1_q;
  wire [63:0] p0_rf_r2_c = rf_rd2_q;
  wire [63:0] p1_rf_r1_c = p1_rd1_q;
  wire [63:0] p1_rf_r2_c = p1_rd2_q;

  assign rs1_val_o    = p0_rf_r1_c;
  assign rs2_val_o    = p0_rf_r2_c;
  assign amo_rd_val_o = (amo_rd_idx_i == 5'd0) ? 64'd0 : p0_rf_r1_c;

  // =========================================================================
  // 2B. Bank-Aware W1.5 Dual-Issue EX-Stage Forwarding (`MEM.P1 > MEM.P0 > WB.P1 > WB.P0 > RF_WB > RF`)
  // =========================================================================
  wire [8:0] ex_r1_a9_c     = {ex_r1_bank_i,     ex_rs1_i};
  wire [8:0] ex_r2_a9_c     = {ex_r2_bank_i,     ex_rs2_i};
  wire [8:0] ex_p1_r1_a9_c  = {ex_p1_r1_bank_i,  ex_p1_rs1_i};
  wire [8:0] ex_p1_r2_a9_c  = {ex_p1_r2_bank_i,  ex_p1_rs2_i};
  wire [8:0] mem_rd_a9_c    = {mem_rd_bank_i,    mem_rd_i};
  wire [8:0] mem_p1_rd_a9_c = {mem_p1_rd_bank_i, mem_p1_rd_i};
  wire [8:0] wb_rd_a9_c     = {wb_rd_bank_i,     wb_rd_i};
  wire [8:0] wb_p1_rd_a9_c  = {wb_p1_rd_bank_i,  wb_p1_rd_i};
  wire       ex_r1_x0_c     = (ex_r1_bank_i[3:1]    == 3'd0) && (ex_rs1_i    == 5'd0);
  wire       ex_r2_x0_c     = (ex_r2_bank_i[3:1]    == 3'd0) && (ex_rs2_i    == 5'd0);
  wire       ex_p1_r1_x0_c  = (ex_p1_r1_bank_i[3:1] == 3'd0) && (ex_p1_rs1_i == 5'd0);
  wire       ex_p1_r2_x0_c  = (ex_p1_r2_bank_i[3:1] == 3'd0) && (ex_p1_rs2_i == 5'd0);

  // Pipe-0 Top-Level MEM -> EX Forwarding (Younger MEM.P1 pure-FF > MEM.P0 L0/STB/ALU!)
  wire mem_p1_r1_c  = !ex_r1_x0_c && mem_p1_v_i && mem_p1_reg_wr_i && (mem_p1_rd_a9_c == ex_r1_a9_c);
  wire mem_p1_r2_c  = !ex_r2_x0_c && mem_p1_v_i && mem_p1_reg_wr_i && (mem_p1_rd_a9_c == ex_r2_a9_c);
  wire mem_fwd_r1_c = !ex_r1_x0_c && mem_v_i && mem_reg_wr_i && !mem_is_mul_i && (mem_rd_a9_c == ex_r1_a9_c);
  wire mem_fwd_r2_c = !ex_r2_x0_c && mem_v_i && mem_reg_wr_i && !mem_is_mul_i && (mem_rd_a9_c == ex_r2_a9_c);

  logic [63:0] np_rs1_nonmem_c, np_rs2_nonmem_c;
  assign np_rs1_nonmem_c = ex_r1_x0_c ? 64'd0
                         : (wb_p1_v_i && wb_p1_reg_wr_i && (wb_p1_rd_a9_c    == ex_r1_a9_c)) ? wb_p1_data_i
                         : (wb_v_i    && wb_reg_wr_i    && (wb_rd_a9_c       == ex_r1_a9_c)) ? wb_data_i
                         : (w1_en_c                     && (rf_wb_p1_addr9_c == ex_r1_a9_c)) ? rf_wb_p1_data_i
                         : (w0_en_c                     && (rf_wb_addr9_c    == ex_r1_a9_c)) ? rf_wb_data_i
                         : (ex_held_q ? ex_rs1_hold_q : p0_rf_r1_c);

  assign np_rs2_nonmem_c = ex_r2_x0_c ? 64'd0
                         : (wb_p1_v_i && wb_p1_reg_wr_i && (wb_p1_rd_a9_c    == ex_r2_a9_c)) ? wb_p1_data_i
                         : (wb_v_i    && wb_reg_wr_i    && (wb_rd_a9_c       == ex_r2_a9_c)) ? wb_data_i
                         : (w1_en_c                     && (rf_wb_p1_addr9_c == ex_r2_a9_c)) ? rf_wb_p1_data_i
                         : (w0_en_c                     && (rf_wb_addr9_c    == ex_r2_a9_c)) ? rf_wb_data_i
                         : (ex_held_q ? ex_rs2_hold_q : p0_rf_r2_c);

  // Bank-Aware Pipe-0 EX Forwarding (`MEM.P1 > MEM.P0[L0/STB/ALU] > WB.P1 > WB.P0 > RF_WB > RF`)
  // Under ASIC_PIPE_OPT=1, 1-cycle load-use interlock guarantees no EX instruction reads MEM load data!
  wire mem_ld_r1_c  = !ASIC_PIPE_OPT && mem_fwd_r1_c && mem_is_load_i && !mem_p1_r1_c;
  wire mem_ld_r2_c  = !ASIC_PIPE_OPT && mem_fwd_r2_c && mem_is_load_i && !mem_p1_r2_c;
  wire [63:0] np_rs1_nol0_fwd_c = mem_p1_r1_c                      ? mem_p1_data_i
                                : (mem_fwd_r1_c && !mem_is_load_i) ? mem_alu_res_i
                                                                   : np_rs1_nonmem_c;
  wire [63:0] np_rs2_nol0_fwd_c = mem_p1_r2_c                      ? mem_p1_data_i
                                : (mem_fwd_r2_c && !mem_is_load_i) ? mem_alu_res_i
                                                                   : np_rs2_nonmem_c;

  assign np_rs1_nol0_fwd_o    = np_rs1_nol0_fwd_c;
  assign np_rs2_nol0_fwd_o    = np_rs2_nol0_fwd_c;
  assign ex_rs1_from_mem_ld_o = mem_ld_r1_c;
  assign ex_rs2_from_mem_ld_o = mem_ld_r2_c;
  assign ex_rs1_hi0_o         = mem_ld_r1_c ? mem_ld_hi0_i : (np_rs1_nol0_fwd_c[63:32] == 32'd0);
  assign np_rs1_fwd_o         = mem_ld_r1_c ? mem_fwd_data_i : np_rs1_nol0_fwd_c;
  assign np_rs2_fwd_o         = mem_ld_r2_c ? mem_fwd_data_i : np_rs2_nol0_fwd_c;

  // Bank-Aware Pipe-1 EX Forwarding (100% Pure D-FF Sources Only — ZERO L0 combinational load path!)
  logic [63:0] np_p1_rs1_nonmem_c, np_p1_rs2_nonmem_c;
  assign np_p1_rs1_nonmem_c = ex_p1_r1_x0_c ? 64'd0
                            : (wb_p1_v_i && wb_p1_reg_wr_i && (wb_p1_rd_a9_c    == ex_p1_r1_a9_c)) ? wb_p1_data_i
                            : (wb_v_i    && wb_reg_wr_i    && (wb_rd_a9_c       == ex_p1_r1_a9_c)) ? wb_data_i
                            : (w1_en_c                     && (rf_wb_p1_addr9_c == ex_p1_r1_a9_c)) ? rf_wb_p1_data_i
                            : (w0_en_c                     && (rf_wb_addr9_c    == ex_p1_r1_a9_c)) ? rf_wb_data_i
                            : (ex_held_q ? ex_p1_rs1_hold_q : p1_rf_r1_c);

  assign np_p1_rs2_nonmem_c = ex_p1_r2_x0_c ? 64'd0
                            : (wb_p1_v_i && wb_p1_reg_wr_i && (wb_p1_rd_a9_c    == ex_p1_r2_a9_c)) ? wb_p1_data_i
                            : (wb_v_i    && wb_reg_wr_i    && (wb_rd_a9_c       == ex_p1_r2_a9_c)) ? wb_data_i
                            : (w1_en_c                     && (rf_wb_p1_addr9_c == ex_p1_r2_a9_c)) ? rf_wb_p1_data_i
                            : (w0_en_c                     && (rf_wb_addr9_c    == ex_p1_r2_a9_c)) ? rf_wb_data_i
                            : (ex_held_q ? ex_p1_rs2_hold_q : p1_rf_r2_c);

  assign np_p1_rs1_fwd_o = ex_p1_r1_x0_c ? 64'd0
                         : (mem_p1_v_i && mem_p1_reg_wr_i && (mem_p1_rd_a9_c == ex_p1_r1_a9_c)) ? mem_p1_data_i
                         : (mem_v_i && mem_reg_wr_i && !mem_is_mul_i && !mem_is_load_i &&
                            (mem_rd_a9_c == ex_p1_r1_a9_c))                                      ? mem_alu_res_i
                                                                                                 : np_p1_rs1_nonmem_c;

  assign np_p1_rs2_fwd_o = ex_p1_r2_x0_c ? 64'd0
                         : (mem_p1_v_i && mem_p1_reg_wr_i && (mem_p1_rd_a9_c == ex_p1_r2_a9_c)) ? mem_p1_data_i
                         : (mem_v_i && mem_reg_wr_i && !mem_is_mul_i && !mem_is_load_i &&
                            (mem_rd_a9_c == ex_p1_r2_a9_c))                                      ? mem_alu_res_i
                                                                                                 : np_p1_rs2_nonmem_c;

  // =========================================================================
  // 3. RV64A + Zabha + Zacas & RVV 1.0 Decode Overlays (Slow EXEC Path)
  // =========================================================================
  always_comb begin : comb_amo_dec
    logic [2:0] f3_v;
    logic [4:0] f5_v;
    amo_dec_o       = '0;
    amo_dec_o.size  = mosaic_pkg::SZ_WORD;
    amo_dec_o.op    = mosaic_pkg::AMO_ADD;
    f3_v            = cur_ir_i[14:12];
    f5_v            = cur_ir_i[31:27];

    if (!cur_is_rvc_i && (cur_ir_i[6:0] == mosaic_pkg::OP_AMO)) begin
      if (f3_v <= 3'b011) begin
        amo_dec_o.size = f3_v;
        case (f5_v)
          5'b00010: if ((cur_ir_i[24:20] == 5'd0) && (f3_v >= 3'b010)) begin
            amo_dec_o.valid = 1'b1; amo_dec_o.is_lr = 1'b1;
          end
          5'b00011: if (f3_v >= 3'b010) begin
            amo_dec_o.valid = 1'b1; amo_dec_o.is_sc = 1'b1;
          end
          5'b00101: begin
            amo_dec_o.valid = 1'b1; amo_dec_o.is_cas = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_SWAP;
          end
          5'b00001: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_SWAP; end
          5'b00000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_ADD;  end
          5'b00100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_XOR;  end
          5'b01100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_AND;  end
          5'b01000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_OR;   end
          5'b10000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MIN;  end
          5'b10100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MAX;  end
          5'b11000: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MINU; end
          5'b11100: begin amo_dec_o.valid = 1'b1; amo_dec_o.op = mosaic_pkg::AMO_MAXU; end
          default: ;
        endcase
      end else if ((f3_v == 3'b100) && (f5_v == 5'b00101) && !cur_ir_i[7] && !cur_ir_i[20]) begin
        // [A0-P2-03]: Ratified RV64 Zacas AMOCAS.Q (even register pairs rd[0]==0 && rs2[0]==0)
        amo_dec_o.valid  = 1'b1;
        amo_dec_o.is_cas = 1'b1;
        amo_dec_o.size   = 3'b100;
        amo_dec_o.op     = mosaic_pkg::AMO_SWAP;
      end
    end
  end

  always_comb begin : comb_rvv_dec
    logic [6:0] opc_v;
    logic [2:0] f3_v;
    logic [5:0] f6_v;
    logic [1:0] mop_v;
    logic [4:0] vs1_v, vs2_v;

    rvv_dec_o          = '0;
    rvv_dec_o.ldst_eew = 2'd2;
    rvv_dec_o.fp_fmt   = (vtype_i[5:3] == 3'd3) ? 2'd0
                       : (vtype_i[5:3] == 3'd1) ? (vtype_i[8] ? 2'd3 : 2'd2)
                                                : 2'd1;
    rvv_dec_o.mask_en  = !cur_ir_i[25];

    opc_v = cur_ir_i[6:0];
    f3_v  = cur_ir_i[14:12];
    f6_v  = cur_ir_i[31:26];
    mop_v = cur_ir_i[27:26];
    vs1_v = cur_ir_i[19:15];
    vs2_v = cur_ir_i[24:20];

    if (!cur_is_rvc_i && ((opc_v == mosaic_pkg::OP_LOAD_FP) || (opc_v == mosaic_pkg::OP_STORE_FP))) begin
      // [A0-P1-06] / v5.8: Gate strictly on mew==0, nf==0, and supported unit/whole/strided lumop/sumop (incl. vl1r.v & vs1r.v)!
      if (((f3_v == 3'b000) || (f3_v == 3'b101) || (f3_v == 3'b110) || (f3_v == 3'b111)) &&
          ((mop_v == 2'b00) || (mop_v == 2'b10)) &&
          !cur_ir_i[28] && (cur_ir_i[31:29] == 3'b000) &&
          ((mop_v == 2'b10) || (cur_ir_i[24:20] == 5'b00000) ||
           ((cur_ir_i[24:20] == 5'b01000) && cur_ir_i[25] &&
            ((opc_v == mosaic_pkg::OP_LOAD_FP) || (f3_v == 3'b000))))) begin
        rvv_dec_o.is_ldst      = 1'b1;
        rvv_dec_o.ldst_we      = (opc_v == mosaic_pkg::OP_STORE_FP);
        rvv_dec_o.ldst_strided = (mop_v == 2'b10);
        rvv_dec_o.ldst_whole   = (mop_v == 2'b00) && (cur_ir_i[24:20] == 5'b01000);
        unique case (f3_v)
          3'b000:  rvv_dec_o.ldst_eew = 2'd0;
          3'b101:  rvv_dec_o.ldst_eew = 2'd1;
          3'b110:  rvv_dec_o.ldst_eew = 2'd2;
          default: rvv_dec_o.ldst_eew = 2'd3;
        endcase
      end
    end else if (!cur_is_rvc_i && (opc_v == mosaic_pkg::OP_V)) begin
      if ((f3_v == 3'b111) && ((cur_ir_i[31:30] != 2'b10) || (cur_ir_i[29:25] == 5'b00000))) begin
        rvv_dec_o.is_vset = 1'b1;
      end else if ((f3_v == 3'b000) || (f3_v == 3'b100) || (f3_v == 3'b011)) begin
        rvv_dec_o.form      = (f3_v == 3'b100) ? 2'd1 : ((f3_v == 3'b011) ? 2'd2 : 2'd0);
        rvv_dec_o.need_vs1  = (f3_v == 3'b000);
        rvv_dec_o.need_src3 = rvv_dec_o.mask_en || (vstart_i != 7'd0) || (vl_i < compute_vlmax(vtype_i[5:3]));
        case (f6_v)
          6'b000000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd0;  end
          6'b000010: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd1;  end
          6'b000011: if (f3_v != 3'b000) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd2;  end
          6'b000100: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd13; end
          6'b000101: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd14; end
          6'b000110: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd15; end
          6'b000111: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd16; end
          6'b001001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd3;  end
          6'b001010: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd4;  end
          6'b001011: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd5;  end
          6'b001100: begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd5;
            rvv_dec_o.aux_sub = (f3_v == 3'b000) ? 3'd0 : 3'd1;
            rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001110: if (f3_v != 3'b000) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd3; rvv_dec_o.aux_sub = 3'd0;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001111: if (f3_v != 3'b000) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd4; rvv_dec_o.aux_sub = 3'd0;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b010111: begin
            if (!rvv_dec_o.mask_en && (vs2_v == 5'd0)) begin
              rvv_dec_o.is_op     = 1'b1;
              rvv_dec_o.aux_class = 3'd1;
              rvv_dec_o.aux_sub   = (f3_v == 3'b000) ? 3'd0 : ((f3_v == 3'b100) ? 3'd1 : 3'd2);
              rvv_dec_o.need_vs1  = (f3_v == 3'b000);
              rvv_dec_o.need_src3 = 1'b1;
            end else begin
              rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd53;
            end
          end
          6'b011000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd17; rvv_dec_o.need_src3 = 1'b1; end
          6'b011001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd18; rvv_dec_o.need_src3 = 1'b1; end
          6'b011010: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd19; rvv_dec_o.need_src3 = 1'b1; end
          6'b011011: if (f3_v != 3'b011) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd20; rvv_dec_o.need_src3 = 1'b1; end
          6'b011100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd21; rvv_dec_o.need_src3 = 1'b1; end
          6'b011101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd22; rvv_dec_o.need_src3 = 1'b1; end
          6'b011110: if (f3_v != 3'b000) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd23; rvv_dec_o.need_src3 = 1'b1; end
          6'b011111: if (f3_v != 3'b000) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd24; rvv_dec_o.need_src3 = 1'b1; end
          6'b100101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd8;  end
          6'b101000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd9;  end
          6'b101001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd10; end
          6'b100111: if (f3_v == 3'b011) begin
            rvv_dec_o.is_op     = 1'b1;
            rvv_dec_o.aux_class = 3'd1;
            rvv_dec_o.aux_sub   = 3'd0;
            rvv_dec_o.need_vs1  = 1'b1;
            rvv_dec_o.need_src3 = 1'b0;
          end
          default: ;
        endcase
      end else if ((f3_v == 3'b010) || (f3_v == 3'b110)) begin
        rvv_dec_o.form      = (f3_v == 3'b110) ? 2'd1 : 2'd0;
        rvv_dec_o.need_vs1  = (f3_v == 3'b010);
        rvv_dec_o.need_src3 = rvv_dec_o.mask_en || (vstart_i != 7'd0) || (vl_i < compute_vlmax(vtype_i[5:3]));
        case (f6_v)
          6'b000000: if (f3_v == 3'b010) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd2;
            rvv_dec_o.need_vs1 = 1'b1; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001110: if (f3_v == 3'b110) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd3; rvv_dec_o.aux_sub = 3'd1;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b001111: if (f3_v == 3'b110) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd4; rvv_dec_o.aux_sub = 3'd1;
            rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
          end
          6'b010000: begin
            if ((f3_v == 3'b010) && (vs1_v == 5'd0)) begin
              rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd1; rvv_dec_o.aux_sub = 3'd3;
              rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b0; rvv_dec_o.writes_rd = 1'b1;
            end else if ((f3_v == 3'b110) && (vs2_v == 5'd0)) begin
              rvv_dec_o.is_op = 1'b1; rvv_dec_o.aux_class = 3'd1; rvv_dec_o.aux_sub = 3'd4;
              rvv_dec_o.need_vs1 = 1'b0; rvv_dec_o.need_src3 = 1'b1;
            end
          end
          6'b100100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd35; end
          6'b100101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd33; end
          6'b100110: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd36; end
          6'b100111: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd34; end
          6'b101001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd39; rvv_dec_o.need_src3 = 1'b1; end
          6'b101011: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd40; rvv_dec_o.need_src3 = 1'b1; end
          6'b101101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd37; rvv_dec_o.need_src3 = 1'b1; end
          6'b101111: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd38; rvv_dec_o.need_src3 = 1'b1; end
          6'b111100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd41; rvv_dec_o.need_src3 = 1'b1; end // vwmaccu.{vv,vx}
          6'b111101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd42; rvv_dec_o.need_src3 = 1'b1; end // vwmacc.{vv,vx}
          6'b111111: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd43; rvv_dec_o.need_src3 = 1'b1; end // vwmaccsu.{vv,vx}
          6'b111110: if (f3_v == 3'b110) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd44; rvv_dec_o.need_src3 = 1'b1; // vwmaccus.vx
          end
          default: ;
        endcase
      end else if ((f3_v == 3'b001) || (f3_v == 3'b101)) begin
        rvv_dec_o.is_fp     = 1'b1;
        rvv_dec_o.form      = (f3_v == 3'b101) ? 2'd1 : 2'd0;
        rvv_dec_o.need_vs1  = (f3_v == 3'b001);
        rvv_dec_o.need_src3 = rvv_dec_o.mask_en || (vstart_i != 7'd0) || (vl_i < compute_vlmax(vtype_i[5:3]));
        case (f6_v)
          6'b000000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd0;  end // vfadd
          6'b000010: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd1;  end // vfsub
          6'b000100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd7;  end // vfmin
          6'b000110: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd8;  end // vfmax
          6'b001000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd9;  end // vfsgnj
          6'b001001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd10; end // vfsgnjn
          6'b001010: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd11; end // vfsgnjx
          6'b010111: if ((f3_v == 3'b101) && !rvv_dec_o.mask_en && (vs2_v == 5'd0)) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd26; rvv_dec_o.need_vs1 = 1'b0; // vfmv.v.f
          end
          6'b011000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd12; rvv_dec_o.need_src3 = 1'b1; end // vmfeq
          6'b011001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd15; rvv_dec_o.need_src3 = 1'b1; end // vmfle
          6'b011011: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd14; rvv_dec_o.need_src3 = 1'b1; end // vmflt
          6'b011100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd13; rvv_dec_o.need_src3 = 1'b1; end // vmfne
          6'b011101: if (f3_v == 3'b101) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd16; rvv_dec_o.need_src3 = 1'b1; end // vmfgt
          6'b011111: if (f3_v == 3'b101) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd17; rvv_dec_o.need_src3 = 1'b1; end // vmfge
          6'b010011: if ((f3_v == 3'b001) && (vs1_v == 5'd0)) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd6; rvv_dec_o.need_vs1 = 1'b0; end // vfsqrt.v
          6'b100000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd4;  end // vfdiv
          6'b100001: if (f3_v == 3'b101) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd5;  end // vfrdiv
          6'b100100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd3;  end // vfmul
          6'b100111: if (f3_v == 3'b101) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd2;  end // vfrsub
          6'b101000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd22; rvv_dec_o.need_src3 = 1'b1; end // vfmadd
          6'b101001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd23; rvv_dec_o.need_src3 = 1'b1; end // vfnmadd
          6'b101010: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd24; rvv_dec_o.need_src3 = 1'b1; end // vfmsub
          6'b101011: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd25; rvv_dec_o.need_src3 = 1'b1; end // vfnmsub
          6'b101100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd18; rvv_dec_o.need_src3 = 1'b1; end // vfmacc
          6'b101101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd19; rvv_dec_o.need_src3 = 1'b1; end // vfnmacc
          6'b101110: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd20; rvv_dec_o.need_src3 = 1'b1; end // vfmsac
          6'b101111: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd21; rvv_dec_o.need_src3 = 1'b1; end // vfnmsac
          default: ;
        endcase
      end
    end
  end

  always_comb begin : comb_vset_calc
    logic [63:0] raw_vt_v;
    logic [8:0]  vt_res_v, old_vt_res_v;
    logic        vt_ok_v, keep_vl_v, keep_vl_bad_v;
    logic [7:0]  vlmax_v, old_vlmax_v;
    logic [63:0] avl_v;
    if (cur_ir_i[31] == 1'b0) begin
      raw_vt_v = {53'd0, cur_ir_i[30:20]};
      avl_v    = (cur_ir_i[19:15] == 5'd0) ? ((cur_ir_i[11:7] == 5'd0) ? {56'd0, vl_i} : 64'd255) : rs1_val_o;
    end else if (cur_ir_i[30] == 1'b1) begin
      raw_vt_v = {54'd0, cur_ir_i[29:20]};
      avl_v    = {59'd0, cur_ir_i[19:15]};
    end else begin
      raw_vt_v = rs2_val_o;
      avl_v    = (cur_ir_i[19:15] == 5'd0) ? ((cur_ir_i[11:7] == 5'd0) ? {56'd0, vl_i} : 64'd255) : rs1_val_o;
    end
    vt_res_v      = compute_vtype_vlmax(raw_vt_v);
    vt_ok_v       = vt_res_v[8];
    vlmax_v       = vt_res_v[7:0];
    // [A0-P1-06]: RVV 1.0 vsetvli/vsetvl x0, x0 must set vill=1, vl=0 if old vill=1 or VLMAX changes!
    old_vt_res_v  = compute_vtype_vlmax(vtype_i);
    old_vlmax_v   = old_vt_res_v[7:0];
    keep_vl_v     = (cur_ir_i[31:30] != 2'b11) && (cur_ir_i[19:15] == 5'd0) && (cur_ir_i[11:7] == 5'd0);
    keep_vl_bad_v = keep_vl_v && (vtype_i[63] || !old_vt_res_v[8] || (vlmax_v != old_vlmax_v));
    if (vt_ok_v && !keep_vl_bad_v) begin
      vset_new_vtype_o = raw_vt_v;
      vset_new_vl_o    = (avl_v > {56'd0, vlmax_v}) ? vlmax_v : avl_v[7:0];
    end else begin
      vset_new_vtype_o = 64'h8000_0000_0000_0000;
      vset_new_vl_o    = 8'd0;
    end
  end

  // =========================================================================
  // 4. ID Stage & Forwarding Hold Registers (Resetless Data FFs + Reset Valid FFs!)
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_id_data
    // Unified BSRAM EX operand hold across MEM or EX-MulDiv stalls (qualified by ex_held_q!)
    if (np_stall_ex_i && ex_v_i) begin
      ex_rs1_hold_q    <= np_rs1_nonmem_c;
      ex_rs2_hold_q    <= np_rs2_nonmem_c;
      ex_p1_rs1_hold_q <= np_p1_rs1_nonmem_c;
      ex_p1_rs2_hold_q <= np_p1_rs2_nonmem_c;
    end
    // ID stage data advance (pure !np_stall_id_i CE, qualified by id_v_q/id_p1_v_q!)
    if (!np_stall_id_i) begin
      if (in_guest_pipe_i && fe_pipe_valid_i) begin
        id_pc_q        <= fe_pipe_pc_i;
        id_ir_q        <= fe_pipe_insn32_i;
        id_is_rvc_q    <= 1'b0;
        id_pred_q      <= fe_pipe_pred_i;
        id_sb_q        <= fe_pipe_sb_i;
        id_p1_ir_q     <= fe_pipe_p1_insn32_i;
        id_p1_is_rvc_q <= 1'b0;
        id_p1_sb_q     <= fe_pipe_p1_sb_i;
      end else if (!in_guest_pipe_i && nif_ready_i) begin
        id_pc_q        <= nif_pc_i;
        id_next_pc_q   <= nif_next_pc_i;
        id_ir_q        <= nif_word32_i;
        id_is_rvc_q    <= nif_is_rvc_i;
        id_pred_q      <= nif_pred_i;
        id_p1_ir_q     <= nif_p1_word32_i;
        id_p1_is_rvc_q <= nif_p1_is_rvc_i;
      end
    end
  end

  always_ff @(posedge clk_i) begin : ff_id_stage
    if (rst_i) begin
      id_v_q          <= 1'b0;
      id_from_guest_q <= 1'b0;
      id_p1_v_q       <= 1'b0;
      id_acc_err_q    <= 1'b0;
      id_acc_err_hi_q <= 1'b0;
      id_exc_cause_q  <= 4'd1;
      ex_held_q       <= 1'b0;
    end else begin
      if (np_enter_i || np_flush_ex_i || !pipe_active_c) begin
        ex_held_q <= 1'b0;
      end else if (np_stall_ex_i) begin
        if (ex_v_i) ex_held_q <= 1'b1;
      end else begin
        ex_held_q <= 1'b0;
      end

      // ID stage valid bits ONLY (4 FFs on np_flush_id_i instead of 400+ FFs!)
      if (np_enter_i || np_flush_id_i || !pipe_active_c) begin
        id_v_q          <= 1'b0;
        id_from_guest_q <= 1'b0;
        id_p1_v_q       <= 1'b0;
        id_acc_err_q    <= 1'b0;
        id_acc_err_hi_q <= 1'b0;
        id_exc_cause_q  <= 4'd1;
      end else if (!np_stall_id_i) begin
        if (in_guest_pipe_i) begin
          id_v_q          <= fe_pipe_valid_i;
          id_from_guest_q <= fe_pipe_valid_i;
          id_p1_v_q       <= fe_pipe_valid_i && fe_pipe_p1_valid_i;
          id_acc_err_q    <= 1'b0;
          id_acc_err_hi_q <= 1'b0;
          id_exc_cause_q  <= 4'd1;
        end else if (nif_ready_i) begin
          id_v_q          <= 1'b1;
          id_from_guest_q <= 1'b0;
          id_p1_v_q       <= nif_p1_valid_i && !nif_acc_err_i;
          id_acc_err_q    <= nif_acc_err_i;
          id_acc_err_hi_q <= nif_acc_err_hi_i;
          id_exc_cause_q  <= nif_exc_cause_i;
        end else begin
          id_v_q          <= 1'b0;
          id_from_guest_q <= 1'b0;
          id_p1_v_q       <= 1'b0;
          id_acc_err_q    <= 1'b0;
          id_acc_err_hi_q <= 1'b0;
          id_exc_cause_q  <= 4'd1;
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_id_ok_w = &{1'b0, RESET_PC, ASIC_PIPE_OPT, nif_pred_i.valid, nif_pred_i.is_cond, nif_pred_i.is_call, nif_pred_i.is_ret,
                          fe_pipe_pred_i.valid, fe_pipe_pred_i.is_cond, fe_pipe_pred_i.is_call, fe_pipe_pred_i.is_ret,
                          id_pred_q.valid, id_pred_q.is_cond, id_pred_q.is_call, id_pred_q.is_ret,
                          np_dec_ext_c, np_dec_raw_w, p1_dec_ext_c,
                          np_fp_dec_c, p1_fp_dec_c, id_guest_alu_byp_ok_c, id_guest_st_dat_only_c,
                          id_sb_q.g_br_tgt, mem_fwd_data_i, mem_ld_hi0_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_id_rf_stage

`default_nettype wire
`endif // MCU_ID_RF_STAGE_SV_
