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
    parameter logic [63:0] RESET_PC            = 64'h0000_0000_8000_0000,
    parameter bit          PIPE_MUL_EN         = 1'b1,
    parameter logic [31:0] EPOCH_WRAP_MAX      = 32'hFFFF_FFFE,
    parameter bit          CHIMERA_V32_NANO_EN = 1'b1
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
    output logic                       rf_scrub_busy_o,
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
    output logic [63:0]                rs1_val_o,
    output logic [63:0]                rs2_val_o,
    output logic [63:0]                amo_rd_val_o,
    input  logic [4:0]                 amo_rd_idx_i,

    // Chimera-Nano v3.2 Live Bank-0 Guest SP & Dynamic Engine Operand Taps (0 BSRAMs!)
    input  logic [4:0]                 v32_rf_sp_idx_i   = 5'd2,
    output logic [63:0]                v32_rf_sp_val_o,
    input  logic [3:0]                 v32_dyn_r1_bank_i = 4'd0,
    input  logic [4:0]                 v32_dyn_r1_idx_i  = 5'd0,
    output logic [63:0]                v32_dyn_r1_val_o,
    input  logic [3:0]                 v32_dyn_r2_bank_i = 4'd0,
    input  logic [4:0]                 v32_dyn_r2_idx_i  = 5'd0,
    output logic [63:0]                v32_dyn_r2_val_o,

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
    output logic [7:0]                 vset_new_vl_o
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
`ifdef GOWIN_FPGA_FIT
  /* verilator lint_off UNUSEDSIGNAL */
  bpu_pred_t    id_pred_q;
  fe_sideband_t id_sb_q;
  /* verilator lint_on UNUSEDSIGNAL */
`else
  bpu_pred_t    id_pred_q;
  fe_sideband_t id_sb_q;
`endif

  // W1.5 Sidecar Pipe-1 ID Registers (Unified Native + Guest Dual-Issue!)
  logic         id_p1_v_q;
`ifdef GOWIN_FPGA_FIT
  wire [31:0]   id_p1_ir_q     = 32'h0000_0013;
  wire          id_p1_is_rvc_q = 1'b0;
  wire fe_p1_sb_t id_p1_sb_q   = '0;
`else
  logic [31:0]  id_p1_ir_q;
  logic         id_p1_is_rvc_q;
  fe_p1_sb_t    id_p1_sb_q;
`endif

  logic         ex_held_q;
  logic [63:0]  ex_rs1_hold_q;
  logic [63:0]  ex_rs2_hold_q;
`ifndef GOWIN_FPGA_FIT
  logic [63:0]  ex_p1_rs1_hold_q;
  logic [63:0]  ex_p1_rs2_hold_q;
`endif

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
`ifdef GOWIN_FPGA_FIT
  assign p1_dec_ext_c   = '0;
`else
  assign p1_dec_ext_c   = decode_p1_alu_fast(id_p1_ir_q, id_p1_is_rvc_q);
`endif

  // Share one `decode_scalar_fp()` across mutually-exclusive NPIPE ID & slow CORE_EXEC!
  wire [31:0] fp_dec0_ir_c  = in_npipe_i ? id_ir_q     : cur_ir_i;
  wire        fp_dec0_rvc_c = in_npipe_i ? id_is_rvc_q : cur_is_rvc_i;
  fp_dec_t np_fp_dec_c, p1_fp_dec_c;
  assign np_fp_dec_c    = decode_scalar_fp(fp_dec0_ir_c, fp_dec0_rvc_c, frm_i);
`ifdef GOWIN_FPGA_FIT
  assign p1_fp_dec_c    = '0;
`else
  assign p1_fp_dec_c    = decode_p1_fp_fast(id_p1_ir_q,  id_p1_is_rvc_q, frm_i);
`endif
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
`ifdef GOWIN_FPGA_FIT
  wire id_p1_fp_act_c  = 1'b0;
`else
  wire id_p1_fp_act_c  = id_v_q && id_p1_v_q && !id_from_guest_q && mstatus_fs_on_i &&
                         p1_fp_dec_c.valid && p1_fp_dec_c.is_p1_ok;
`endif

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
  wire id_needs_rs2_c    = !id_p0_fp_fast_c &&
                           (np_dec_ext_c.uses_rs2 || np_dec_ext_c.is_branch ||
                            np_dec_ext_c.is_muldiv || (np_dec_ext_c.mem_kind == mosaic_pkg::MEM_STORE) ||
                            id_idx_uses_rs2_c);
`ifdef GOWIN_FPGA_FIT
  wire id_p1_act_c       = 1'b0;
  wire [3:0] id_p1_r1_bank_c = 4'd0;
  wire [3:0] id_p1_r2_bank_c = 4'd0;
  wire [3:0] id_p1_rd_bank_c = 4'd0;
  wire [4:0] id_p1_rd_c      = 5'd0;
  wire       id_p1_reg_wr_c  = 1'b0;
`else
  wire id_p1_act_c       = id_v_q && id_p1_v_q && !id_p1_fp_act_c && p1_dec_ext_c.valid;
  wire [3:0] id_p1_r1_bank_c = id_from_guest_q ? id_p1_sb_q.r1_bank : 4'd0;
  wire [3:0] id_p1_r2_bank_c = id_from_guest_q ? id_p1_sb_q.r2_bank : 4'd0;
  wire [3:0] id_p1_rd_bank_c = id_from_guest_q ? id_p1_sb_q.rd_bank : 4'd0;
  wire [4:0] id_p1_rd_c      = p1_dec_ext_c.rd;
  wire       id_p1_reg_wr_c  = id_p1_act_c &&
                               (p1_dec_ext_c.reg_write ||
                                (id_from_guest_q && (id_p1_rd_bank_c >= 4'd2))) &&
                               !((id_p1_rd_bank_c[3:1] == 3'd0) && (id_p1_rd_c == 5'd0));
`endif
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

  // True 0-Cycle Load-Use on Pipe-0 (Native + Pure Guest ALU + Guest Store-Data)!
  // 1-Cycle Interlock ONLY for MUL-Use, Guest I08/Branch/NZCV Load-Use, Int-Load->FP-CVT, Pipe-0 LOAD->Pipe-1, FP Scoreboard, or Epoch Scrub!
  logic         ep_scrub_busy_w;
  assign rf_scrub_busy_o = ep_scrub_busy_w;

  // [A0-P3-01]: Bank 0 (Host M-mode) never reads ep_*_mem; disabled under CHIMERA_V32_NANO_EN=1
  wire np_csr_loc_rd_c    = !CHIMERA_V32_NANO_EN && in_npipe_i && id_v_q && !id_from_guest_q && !id_is_rvc_q &&
                            (id_ir_q[6:0] == mosaic_pkg::OP_SYSTEM) &&
                            (id_ir_q[14:12] != 3'b000) &&
                            (id_ir_q[31:20] == CSR_CHIM_LOCAL_DATA);

  assign np_id_lu_c      = np_id_fp_haz_c || (ep_scrub_busy_w && (in_guest_pipe_i || np_csr_loc_rd_c)) || (
                           id_v_q && ex_v_i && !ex_rd_is_x0_c && (
                             (ex_is_mul_i && (p0_uses_ex_rd_c || p1_uses_ex_rd_c)) ||
                             ((ex_mem_kind_i == mosaic_pkg::MEM_LOAD) &&
                              ((ex_from_guest_i && p0_uses_ex_rd_c && !(id_guest_alu_byp_ok_c || id_guest_st_dat_only_c)) ||
                               id_fp_int_rs1_lu_c ||
                               p1_uses_ex_rd_c))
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
    id_to_ex_o.next_pc       = (id_from_guest_q && id_sb_q.g_br_chk)
                             ? {((id_sb_q.g_br_next_pc < id_pc_q[31:0]) ? (id_pc_q[63:32] + 32'd1) : id_pc_q[63:32]),
                                id_sb_q.g_br_next_pc}
                             : id_next_pc_q;
    id_to_ex_o.pred_taken    = id_from_guest_q ? (id_sb_q.g_br_chk && id_sb_q.g_br_pred_tkn) : id_pred_q.taken;
    id_to_ex_o.pred_tgt      = id_pred_q.target;
    id_to_ex_o.pred_btb_hit  = id_pred_q.btb_hit;
    id_to_ex_o.pred_btb_way  = id_pred_q.btb_way;
    id_to_ex_o.pred_cnt      = id_pred_q.bht_cnt;
`ifdef GOWIN_FPGA_FIT
    id_to_ex_o.pred_ghr      = '0;
    id_to_ex_o.pred_prov     = 2'd0;
    id_to_ex_o.pred_alt_diff = 1'b0;
    id_to_ex_o.pred_t1_ctr   = 3'd0;
    id_to_ex_o.pred_t2_ctr   = 3'd0;
    id_to_ex_o.pred_t1_u     = 1'b0;
    id_to_ex_o.pred_t2_u     = 1'b0;
`else
    id_to_ex_o.pred_ghr      = id_pred_q.ghr;
    id_to_ex_o.pred_prov     = id_pred_q.prov;
    id_to_ex_o.pred_alt_diff = id_pred_q.alt_diff;
    id_to_ex_o.pred_t1_ctr   = id_pred_q.t1_ctr;
    id_to_ex_o.pred_t2_ctr   = id_pred_q.t2_ctr;
    id_to_ex_o.pred_t1_u     = id_pred_q.t1_u;
    id_to_ex_o.pred_t2_u     = id_pred_q.t2_u;
`endif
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
    id_to_ex_o.br_tgt        = (id_from_guest_q && id_sb_q.g_br_chk)
                             ? (CHIMERA_V32_NANO_EN ? id_sb_q.imm_val : {32'd0, id_sb_q.g_br_tgt})
                             : (id_pc_q + np_dec_ext_c.imm);

    // Canonical W1.5 Sidecar Pipe-1 Payload (Host Bank-0 + Guest Banks 1..15 + Disaggregated Scalar FP!)
`ifdef GOWIN_FPGA_FIT
    id_to_ex_o.p1_valid          = 1'b0;
    id_to_ex_o.p1_reg_write      = 1'b0;
    id_to_ex_o.p1_uses_rs1       = 1'b0;
    id_to_ex_o.p1_uses_imm       = 1'b0;
    id_to_ex_o.p1_is_auipc       = 1'b0;
    id_to_ex_o.p1_r1_bank        = 4'd0;
    id_to_ex_o.p1_r2_bank        = 4'd0;
    id_to_ex_o.p1_rd_bank        = 4'd0;
    id_to_ex_o.p1_rs1            = 5'd0;
    id_to_ex_o.p1_rs2            = 5'd0;
    id_to_ex_o.p1_rd             = 5'd0;
    id_to_ex_o.p1_imm            = 64'd0;
    id_to_ex_o.p1_alu_op         = mosaic_pkg::ALU_ADD;
    id_to_ex_o.p1_zext32         = 1'b0;
    id_to_ex_o.p1_wr_nzcv        = 3'd0;
    id_to_ex_o.p1_guest_commit   = 1'b0;
    id_to_ex_o.p1_guest_extra_ret= 2'd0;
    id_to_ex_o.p1_spec_guard     = 1'b0;
`else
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
`endif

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

`ifdef GOWIN_FPGA_FIT
    id_to_ex_o.p1_is_fp       = 1'b0;
    id_to_ex_o.p1_fp_op       = 5'd0;
    id_to_ex_o.p1_fp_fmt      = 2'd0;
    id_to_ex_o.p1_fp_rm       = 3'd0;
    id_to_ex_o.p1_fp_rd       = 5'd0;
    id_to_ex_o.p1_fp_rs1      = 5'd0;
    id_to_ex_o.p1_fp_rs2      = 5'd0;
    id_to_ex_o.p1_fp_rs3      = 5'd0;
    id_to_ex_o.p1_fp_src2_fp  = 1'b0;
    id_to_ex_o.p1_fp_src3_fp  = 1'b0;
`else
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
`endif

    // Chimera-Nano Shared-Backend Sideband
    id_to_ex_o.from_guest     = id_from_guest_q;
    id_to_ex_o.zext32         = id_from_guest_q && id_sb_q.zext32;
    id_to_ex_o.cmp_to_rd      = id_from_guest_q && id_sb_q.cmp_to_rd;
    id_to_ex_o.cmp32          = id_from_guest_q && id_sb_q.cmp32;
    id_to_ex_o.cmp_imm_swap   = id_from_guest_q && id_sb_q.cmp_imm_swap;
    id_to_ex_o.is_linmem      = id_from_guest_q && id_sb_q.is_linmem;
`ifdef GOWIN_FPGA_FIT
    id_to_ex_o.linmem_idx_en  = 1'b0;
    id_to_ex_o.linmem_idx_p1  = 1'b0;
    id_to_ex_o.linmem_idx_sh  = 2'd0;
`else
    id_to_ex_o.linmem_idx_en  = id_from_guest_q && id_sb_q.linmem_idx_en;
    id_to_ex_o.linmem_idx_p1  = id_from_guest_q && id_sb_q.linmem_idx_p1;
    id_to_ex_o.linmem_idx_sh  = id_sb_q.linmem_idx_sh;
`endif
    id_to_ex_o.linmem_off     = chim_linmem_base32_i + id_sb_q.imm_val[31:0];
    begin
      logic [5:0] id_zbc_v;
      id_zbc_v = decode_zbc_ext(id_ir_q, id_is_rvc_q);
      id_to_ex_o.alu_ext_v  = id_from_guest_q ? id_sb_q.alu_ext_v  : id_zbc_v[5];
      id_to_ex_o.alu_ext_op = id_from_guest_q ? id_sb_q.alu_ext_op : id_zbc_v[4:0];
    end
    id_to_ex_o.alu_cin        = id_from_guest_q && id_sb_q.alu_cin;
    id_to_ex_o.wr_nzcv        = id_from_guest_q ? id_sb_q.wr_nzcv : 3'd0;
    id_to_ex_o.guest_commit   = id_from_guest_q && id_sb_q.guest_commit;
    id_to_ex_o.guest_commit2  = id_from_guest_q && id_sb_q.guest_commit2;
    id_to_ex_o.guest_commit3  = id_from_guest_q && id_sb_q.guest_commit3;
    id_to_ex_o.guest_extra_ret= id_from_guest_q ? id_sb_q.guest_extra_ret : 3'd0;
    id_to_ex_o.cap_kind       = id_from_guest_q ? id_sb_q.cap_kind : 2'd0;
`ifdef GOWIN_FPGA_FIT
    id_to_ex_o.g_br_chk       = CHIMERA_V32_NANO_EN && id_from_guest_q && id_sb_q.g_br_chk;
    id_to_ex_o.g_br_kind      = id_sb_q.g_br_kind;
    id_to_ex_o.g_br_cc        = 4'd0;
    id_to_ex_o.g_br_inv       = 1'b0;
    id_to_ex_o.g_br_use_fe_tgt= 1'b0;
`else
    id_to_ex_o.g_br_chk       = id_from_guest_q && id_sb_q.g_br_chk;
    id_to_ex_o.g_br_kind      = id_sb_q.g_br_kind;
    id_to_ex_o.g_br_cc        = id_sb_q.g_br_cc;
    id_to_ex_o.g_br_inv       = id_from_guest_q && id_sb_q.g_br_inv;
    id_to_ex_o.g_br_use_fe_tgt= id_from_guest_q && id_sb_q.g_br_use_fe_tgt;
`endif
    id_to_ex_o.pred_en           = id_from_guest_q && id_sb_q.pred_en;
    id_to_ex_o.pred_cc           = id_sb_q.pred_cc;
`ifdef GOWIN_FPGA_FIT
    id_to_ex_o.p0_is_younger_swap = 1'b0;
`else
    id_to_ex_o.p0_is_younger_swap = id_from_guest_q && id_sb_q.p0_is_younger_swap;
`endif
  end

  // =========================================================================
  // 2. Register File Subsystem:
  //    * CHIMERA_V32_NANO_EN == 1: Standard 32x64b (0.25 KiB) Bank-0 GPR File
  //      ONLY! Eliminates W1.5's 48 KiB 16-bank LVT+epoch BSRAM RF (-47.75 KiB
  //      SRAM saved, CN-P0-06 closed; Virtual K=4 ToS maps onto x28..x31!).
  //    * CHIMERA_V32_NANO_EN == 0: Legacy 16-bank 4R2W LVT BSRAM GPR.
  // =========================================================================
  logic        rf_re_c;
  logic [8:0]  rf_r1_addr9_c, rf_r2_addr9_c, rf_p1_r1_addr9_c, rf_p1_r2_addr9_c;
  logic [8:0]  rf_wb_addr9_c, rf_wb_p1_addr9_c;
  logic        rf_wb_is_x0_c, rf_wb_p1_is_x0_c;
  logic [63:0] p0_rf_r1_c, p0_rf_r2_c;
`ifndef GOWIN_FPGA_FIT
  logic [63:0] p1_rf_r1_c, p1_rf_r2_c;
`endif

  assign rf_re_c          = pipe_active_c ? (!np_stall_ex_i && !np_id_lu_c) : slow_rf_re_i;
  assign rf_r1_addr9_c    = pipe_active_c ? {id_r1_bank_c,    np_id_rs12_c[4:0]} : {slow_rf_r1_bank_i, slow_rf_r1_i};
  assign rf_r2_addr9_c    = np_csr_loc_rd_c ? {slow_rf_r2_bank_i, slow_rf_r2_i}
                          : pipe_active_c   ? {id_r2_bank_c,    np_id_rs12_c[9:5]}
                                            : {slow_rf_r2_bank_i, slow_rf_r2_i};
  assign rf_p1_r1_addr9_c = {id_p1_r1_bank_c, p1_id_rs12_c[4:0]};
  assign rf_p1_r2_addr9_c = {id_p1_r2_bank_c, p1_id_rs12_c[9:5]};
  assign rf_wb_addr9_c    = {rf_wb_bank_i,    rf_wb_addr_i};
  assign rf_wb_p1_addr9_c = {rf_wb_p1_bank_i, rf_wb_p1_addr_i};

  assign rf_wb_is_x0_c    = (CHIMERA_V32_NANO_EN ? 1'b1 : (rf_wb_addr9_c[8:6]    == 3'd0)) && (rf_wb_addr9_c[4:0]    == 5'd0);
  assign rf_wb_p1_is_x0_c = (CHIMERA_V32_NANO_EN ? 1'b1 : (rf_wb_p1_addr9_c[8:6] == 3'd0)) && (rf_wb_p1_addr9_c[4:0] == 5'd0);

  wire        w0_en_c        = rf_wb_we_i    && !rf_wb_is_x0_c;
`ifdef GOWIN_FPGA_FIT
  wire        w1_en_c        = 1'b0;
`else
  wire        w1_en_c        = rf_wb_p1_we_i && !rf_wb_p1_is_x0_c;
`endif

  if (CHIMERA_V32_NANO_EN) begin : g_std_rf_32x64
    // Compact standard 32 x 64-bit (0.25 KiB) Bank-0 GPR file + 2 x 64-bit
    // private non-architectural hook micro-scratch FFs (`e8=40`, `e9=41` on
    // bank 4'd1 reg 5'd8/5'd9 -> 0 BSRAM macros, 0 epoch tags, 0 s0/s1 clobber!)
    logic [63:0] std_gpr_q [0:31];
    logic [63:0] micro_scratch_q [0:1];
    logic [63:0] std_p0_r1_q, std_p0_r2_q;
`ifndef GOWIN_FPGA_FIT
    logic [63:0] std_p1_r1_q, std_p1_r2_q;
`endif

    function automatic logic is_micro_scratch(input logic [3:0] bk, input logic [3:0] ridx_hi);
      return (bk == 4'd1) && (ridx_hi == 4'd4); // 5'd8 (e8=40) or 5'd9 (e9=41)
    endfunction

    function automatic logic [63:0] std_rf_read_byp(input logic [3:0] bk, input logic [4:0] ridx);
      if (is_micro_scratch(bk, ridx[4:1])) begin
        if (w1_en_c && is_micro_scratch(rf_wb_p1_bank_i, rf_wb_p1_addr_i[4:1]) && (rf_wb_p1_addr_i[0] == ridx[0]))
          return rf_wb_p1_data_i;
        else if (w0_en_c && is_micro_scratch(rf_wb_bank_i, rf_wb_addr_i[4:1]) && (rf_wb_addr_i[0] == ridx[0]))
          return rf_wb_data_i;
        else
          return micro_scratch_q[ridx[0]];
      end else if (ridx == 5'd0) begin
        return 64'd0;
      end else if (w1_en_c && (rf_wb_p1_bank_i == 4'd0) && (rf_wb_p1_addr_i == ridx)) begin
        return rf_wb_p1_data_i;
      end else if (w0_en_c && (rf_wb_bank_i == 4'd0) && (rf_wb_addr_i == ridx)) begin
        return rf_wb_data_i;
      end else begin
        return std_gpr_q[ridx];
      end
    endfunction

    always_ff @(posedge clk_i) begin : ff_std_gpr_32x64
      if (rst_i) begin
        for (int i = 0; i < 32; i = i + 1) begin
          std_gpr_q[i] <= 64'd0;
        end
        micro_scratch_q[0] <= 64'd0;
        micro_scratch_q[1] <= 64'd0;
        std_p0_r1_q <= 64'd0;
        std_p0_r2_q <= 64'd0;
`ifndef GOWIN_FPGA_FIT
        std_p1_r1_q <= 64'd0;
        std_p1_r2_q <= 64'd0;
`endif
      end else begin
        if (w0_en_c) begin
          if (is_micro_scratch(rf_wb_bank_i, rf_wb_addr_i[4:1]))
            micro_scratch_q[rf_wb_addr_i[0]] <= rf_wb_data_i;
          else if (rf_wb_bank_i == 4'd0)
            std_gpr_q[rf_wb_addr_i] <= rf_wb_data_i;
        end
        if (w1_en_c) begin
          if (is_micro_scratch(rf_wb_p1_bank_i, rf_wb_p1_addr_i[4:1]))
            micro_scratch_q[rf_wb_p1_addr_i[0]] <= rf_wb_p1_data_i;
          else if (rf_wb_p1_bank_i == 4'd0)
            std_gpr_q[rf_wb_p1_addr_i] <= rf_wb_p1_data_i;
        end
        if (rf_re_c) begin
          std_p0_r1_q <= std_rf_read_byp(rf_r1_addr9_c[8:5], rf_r1_addr9_c[4:0]);
          std_p0_r2_q <= std_rf_read_byp(rf_r2_addr9_c[8:5], rf_r2_addr9_c[4:0]);
`ifndef GOWIN_FPGA_FIT
          std_p1_r1_q <= std_rf_read_byp(rf_p1_r1_addr9_c[8:5], rf_p1_r1_addr9_c[4:0]);
          std_p1_r2_q <= std_rf_read_byp(rf_p1_r2_addr9_c[8:5], rf_p1_r2_addr9_c[4:0]);
`endif
        end
      end
    end

    assign ep_scrub_busy_w = 1'b0;
    assign p0_rf_r1_c      = std_p0_r1_q;
    assign p0_rf_r2_c      = std_p0_r2_q;
    assign v32_rf_sp_val_o  = std_rf_read_byp(4'd0, v32_rf_sp_idx_i);
    assign v32_dyn_r1_val_o = std_rf_read_byp(v32_dyn_r1_bank_i, v32_dyn_r1_idx_i);
    assign v32_dyn_r2_val_o = std_rf_read_byp(v32_dyn_r2_bank_i, v32_dyn_r2_idx_i);
`ifndef GOWIN_FPGA_FIT
    assign p1_rf_r1_c      = std_p1_r1_q;
    assign p1_rf_r2_c      = std_p1_r2_q;
`endif
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_std_rf_ok_w = &{1'b0, EPOCH_WRAP_MAX, chim_guest_flush_i, rf_wb_host_preload_i,
                                rf_wb_addr9_c[8:5], rf_wb_p1_addr9_c[8:5]};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_legacy_16bank_rf
    assign v32_rf_sp_val_o  = 64'd0;
    assign v32_dyn_r1_val_o = 64'd0;
    assign v32_dyn_r2_val_o = 64'd0;
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_legacy_v32_taps_w = &{1'b0, v32_rf_sp_idx_i, v32_dyn_r1_bank_i, v32_dyn_r1_idx_i,
                                      v32_dyn_r2_bank_i, v32_dyn_r2_idx_i};
    /* verilator lint_on UNUSEDSIGNAL */
    logic         ep_scrub_busy_q;
    logic [8:0]   ep_scrub_idx_q;
    assign ep_scrub_busy_w = ep_scrub_busy_q;
`ifdef GOWIN_FPGA_FIT
  // GW5AST-138B FPGA-Fit 2R1W BSRAM GPR (Pipe-1 disabled -> 0 LVT, 6 BSRAMs vs 24 BSRAMs = -18 BSRAMs, -16 SSRAMs, -5.5k LUTs!)
`else
  logic [127:0] rf_lvt_q;             // 128-bit LVT: [0..63]=Banks 0..1[0..31], [64..127]=Banks 2..5[0..15]
`endif
  logic [31:0]  host_init_q;          // Tracks post-reset written Bank-0 registers so uninitialized reads return 0!
  logic [31:0]  guest_epoch_q;        // Cross-guest BSRAM epoch (incremented on chim_guest_flush_i -> 0 LUT4 bloat!)
  logic [7:0]   host_preload_b1_q;    // Tracks Host CSR 0x7C9 preloaded Bank 1 globals [1..8]
  logic [31:0]  host_preload_b2_q;    // Tracks Host CSR 0x7C9 preloaded Bank 2 args/locals [0..31]
  logic [7:0]   survive_b1_q;         // Preloaded Bank 1 globals surviving the latest chim_guest_flush_i
  logic [31:0]  survive_b2_q;         // Preloaded Bank 2 regs surviving the latest chim_guest_flush_i

  // W0 (512x64b) BSRAM Banks + 32-bit Epoch-Tag BSRAMs (Zero-Leakage Cross-Guest Isolation!)
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] regs_rs1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] regs_rs2_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w0_p0_r1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w0_p0_r2_mem [0:511];
`ifndef GOWIN_FPGA_FIT
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] p1_w0_r1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] p1_w0_r2_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] p0_w1_r1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] p0_w1_r2_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] p1_w1_r1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [63:0] p1_w1_r2_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w0_p1_r1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w0_p1_r2_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w1_p0_r1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w1_p0_r2_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w1_p1_r1_mem [0:511];
  (* ram_style = "block", syn_ramstyle = "block_ram" *) logic [31:0] ep_w1_p1_r2_mem [0:511];
`endif

  logic [63:0] rf_rd1_q, rf_rd2_q;
  logic [31:0] ep_w0_p0_rd1_q, ep_w0_p0_rd2_q;
  logic [63:0] rf_byp_data_q;
  logic [5:0]  p0_r1_sel_q, p0_r2_sel_q;
`ifndef GOWIN_FPGA_FIT
  logic [63:0] p1_w0_rd1_q, p1_w0_rd2_q;
  logic [63:0] p0_w1_rd1_q, p0_w1_rd2_q;
  logic [63:0] p1_w1_rd1_q, p1_w1_rd2_q;
  logic [31:0] ep_w0_p1_rd1_q, ep_w0_p1_rd2_q;
  logic [31:0] ep_w1_p0_rd1_q, ep_w1_p0_rd2_q, ep_w1_p1_rd1_q, ep_w1_p1_rd2_q;
  logic [63:0] rf_byp_p1_data_q;
  logic [5:0]  p1_r1_sel_q, p1_r2_sel_q;
`endif

  function automatic logic rf_lvt_ok(input logic [2:0] b3, input logic r4);
    return (b3 == 3'd0) || (!b3[2] && (b3[1] ^ b3[0]) && !r4);
  endfunction

  function automatic logic [6:0] rf_lvt_idx7(input logic [8:0] a9);
    return (a9[8:6] == 3'd0) ? {1'b0, a9[5:0]} : {1'b1, ~a9[6], a9[5], a9[3:0]};
  endfunction

  function automatic logic is_survive_reg(input logic [8:0] a9);
    if ((a9[8:5] == 4'd1) && (a9[4:0] >= 5'd1) && (a9[4:0] <= 5'd8))
      return survive_b1_q[3'(a9[4:0] - 5'd1)];
    if (a9[8:5] == 4'd2)
      return survive_b2_q[a9[4:0]];
    return 1'b0;
  endfunction

  // Returns {is_guest[5], is_survive[4], use_zero[3], use_byp_w1[2], use_byp_w0[1], sel_w1[0]} for ANY 9-bit {bank, reg}
  function automatic logic [5:0] rf_lvt_ctrl(input logic [8:0] a9);
    logic is_g_v, is_s_v;
    is_g_v = (a9[8:5] != 4'd0);
    is_s_v = is_survive_reg(a9);
    if ((a9[8:6] == 3'd0) && (a9[4:0] == 5'd0))     return 6'b00_1000;
    if (w1_en_c && (rf_wb_p1_addr9_c == a9))        return 6'b00_0100;
    if (w0_en_c && (rf_wb_addr9_c    == a9))        return 6'b00_0010;
    if ((a9[8:5] == 4'd0) && !host_init_q[a9[4:0]]) return 6'b00_1000;
`ifdef GOWIN_FPGA_FIT
    return {is_g_v, is_s_v, 3'b000, 1'b0};
`else
    return {is_g_v, is_s_v, 3'b000, rf_lvt_ok(a9[8:6], a9[4]) ? rf_lvt_q[rf_lvt_idx7(a9)] : 1'b0};
`endif
  endfunction

`ifdef GOWIN_FPGA_FIT
  // Compact 1-write-port RF reader (zero W1/LVT mux!)
  function automatic logic [63:0] mux_rf_rd_1w(
      input logic [5:0]  sel,
      input logic [63:0] w0_dat,
      input logic [31:0] w0_ep,
      input logic [63:0] byp0_dat
  );
    logic ep_ok_v;
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_sel_v;
    unused_sel_v = sel[2] ^ sel[0];
    /* verilator lint_on UNUSEDSIGNAL */
    ep_ok_v = !sel[3] && (!sel[5] || sel[4] || (w0_ep == guest_epoch_q));
    if (sel[1]) return byp0_dat;
    return ep_ok_v ? w0_dat : 64'd0;
  endfunction
`else
  function automatic logic [63:0] mux_rf_rd(
      input logic [5:0]  sel,
      input logic [63:0] w0_dat,
      input logic [63:0] w1_dat,
      input logic [31:0] w0_ep,
      input logic [31:0] w1_ep,
      input logic [63:0] byp0_dat,
      input logic [63:0] byp1_dat
  );
    logic [31:0] ep_v;
    logic        ep_ok_v;
    ep_v    = sel[0] ? w1_ep : w0_ep;
    ep_ok_v = !sel[3] && (!sel[5] || sel[4] || (ep_v == guest_epoch_q));
    if (sel[2]) return byp1_dat;
    if (sel[1]) return byp0_dat;
    return ep_ok_v ? (sel[0] ? w1_dat : w0_dat) : 64'd0;
  endfunction
`endif

  wire        ep_w0_we_c   = ep_scrub_busy_q || (w0_en_c && (rf_wb_bank_i != 4'd0));
  wire [8:0]  ep_w0_addr_c = ep_scrub_busy_q ? ep_scrub_idx_q : rf_wb_addr9_c;
  wire [31:0] ep_w0_dat_c  = ep_scrub_busy_q ? 32'd0          : guest_epoch_q;
`ifndef GOWIN_FPGA_FIT
  wire        ep_w1_we_c   = ep_scrub_busy_q || (w1_en_c && (rf_wb_p1_bank_i != 4'd0));
  wire [8:0]  ep_w1_addr_c = ep_scrub_busy_q ? ep_scrub_idx_q : rf_wb_p1_addr9_c;
  wire [31:0] ep_w1_dat_c  = ep_scrub_busy_q ? 32'd0          : guest_epoch_q;
`endif

  always_ff @(posedge clk_i) begin : ff_bsram_rf_w0_p0_r1
    if (w0_en_c)    regs_rs1_mem[rf_wb_addr9_c]   <= rf_wb_data_i;
    if (ep_w0_we_c) ep_w0_p0_r1_mem[ep_w0_addr_c] <= ep_w0_dat_c;
    if (rf_re_c) begin
      rf_rd1_q       <= regs_rs1_mem[rf_r1_addr9_c];
      ep_w0_p0_rd1_q <= ep_w0_p0_r1_mem[rf_r1_addr9_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_w0_p0_r2
    if (w0_en_c)    regs_rs2_mem[rf_wb_addr9_c]   <= rf_wb_data_i;
    if (ep_w0_we_c) ep_w0_p0_r2_mem[ep_w0_addr_c] <= ep_w0_dat_c;
    if (rf_re_c) begin
      rf_rd2_q       <= regs_rs2_mem[rf_r2_addr9_c];
      ep_w0_p0_rd2_q <= ep_w0_p0_r2_mem[rf_r2_addr9_c];
    end
  end

`ifndef GOWIN_FPGA_FIT
  always_ff @(posedge clk_i) begin : ff_bsram_rf_w0_p1_r1
    if (w0_en_c)    p1_w0_r1_mem[rf_wb_addr9_c]   <= rf_wb_data_i;
    if (ep_w0_we_c) ep_w0_p1_r1_mem[ep_w0_addr_c] <= ep_w0_dat_c;
    if (rf_re_c) begin
      p1_w0_rd1_q    <= p1_w0_r1_mem[rf_p1_r1_addr9_c];
      ep_w0_p1_rd1_q <= ep_w0_p1_r1_mem[rf_p1_r1_addr9_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_w0_p1_r2
    if (w0_en_c)    p1_w0_r2_mem[rf_wb_addr9_c]   <= rf_wb_data_i;
    if (ep_w0_we_c) ep_w0_p1_r2_mem[ep_w0_addr_c] <= ep_w0_dat_c;
    if (rf_re_c) begin
      p1_w0_rd2_q    <= p1_w0_r2_mem[rf_p1_r2_addr9_c];
      ep_w0_p1_rd2_q <= ep_w0_p1_r2_mem[rf_p1_r2_addr9_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_w1_p0_r1
    if (w1_en_c)    p0_w1_r1_mem[rf_wb_p1_addr9_c] <= rf_wb_p1_data_i;
    if (ep_w1_we_c) ep_w1_p0_r1_mem[ep_w1_addr_c]  <= ep_w1_dat_c;
    if (rf_re_c) begin
      p0_w1_rd1_q    <= p0_w1_r1_mem[rf_r1_addr9_c];
      ep_w1_p0_rd1_q <= ep_w1_p0_r1_mem[rf_r1_addr9_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_w1_p0_r2
    if (w1_en_c)    p0_w1_r2_mem[rf_wb_p1_addr9_c] <= rf_wb_p1_data_i;
    if (ep_w1_we_c) ep_w1_p0_r2_mem[ep_w1_addr_c]  <= ep_w1_dat_c;
    if (rf_re_c) begin
      p0_w1_rd2_q    <= p0_w1_r2_mem[rf_r2_addr9_c];
      ep_w1_p0_rd2_q <= ep_w1_p0_r2_mem[rf_r2_addr9_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_w1_p1_r1
    if (w1_en_c)    p1_w1_r1_mem[rf_wb_p1_addr9_c] <= rf_wb_p1_data_i;
    if (ep_w1_we_c) ep_w1_p1_r1_mem[ep_w1_addr_c]  <= ep_w1_dat_c;
    if (rf_re_c) begin
      p1_w1_rd1_q    <= p1_w1_r1_mem[rf_p1_r1_addr9_c];
      ep_w1_p1_rd1_q <= ep_w1_p1_r1_mem[rf_p1_r1_addr9_c];
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_w1_p1_r2
    if (w1_en_c)    p1_w1_r2_mem[rf_wb_p1_addr9_c] <= rf_wb_p1_data_i;
    if (ep_w1_we_c) ep_w1_p1_r2_mem[ep_w1_addr_c]  <= ep_w1_dat_c;
    if (rf_re_c) begin
      p1_w1_rd2_q    <= p1_w1_r2_mem[rf_p1_r2_addr9_c];
      ep_w1_p1_rd2_q <= ep_w1_p1_r2_mem[rf_p1_r2_addr9_c];
    end
  end
`endif

  // Resetless RF bypass data capture (qualified by p*_r*_sel_q which resets to 6'b00_1000!)
  always_ff @(posedge clk_i) begin : ff_rf_byp_data
    if (rf_re_c) begin
      rf_byp_data_q    <= rf_wb_data_i;
`ifndef GOWIN_FPGA_FIT
      rf_byp_p1_data_q <= rf_wb_p1_data_i;
`endif
    end
  end

  always_ff @(posedge clk_i) begin : ff_lvt_and_byp
    if (rst_i) begin
`ifndef GOWIN_FPGA_FIT
      rf_lvt_q          <= 128'd0;
      p1_r1_sel_q       <= 6'b00_1000;
      p1_r2_sel_q       <= 6'b00_1000;
`endif
      host_init_q       <= 32'd0;
      guest_epoch_q     <= 32'd1;
      ep_scrub_busy_q   <= 1'b0;
      ep_scrub_idx_q    <= 9'd0;
      host_preload_b1_q <= 8'd0;
      host_preload_b2_q <= 32'd0;
      survive_b1_q      <= 8'd0;
      survive_b2_q      <= 32'd0;
      p0_r1_sel_q       <= 6'b00_1000;
      p0_r2_sel_q       <= 6'b00_1000;
    end else begin
      if (w0_en_c) begin
`ifndef GOWIN_FPGA_FIT
        if (rf_lvt_ok(rf_wb_addr9_c[8:6], rf_wb_addr9_c[4])) rf_lvt_q[rf_lvt_idx7(rf_wb_addr9_c)] <= 1'b0;
`endif
        if (rf_wb_bank_i == 4'd0) host_init_q[rf_wb_addr_i] <= 1'b1;
      end
`ifndef GOWIN_FPGA_FIT
      if (w1_en_c) begin
        if (rf_lvt_ok(rf_wb_p1_addr9_c[8:6], rf_wb_p1_addr9_c[4])) rf_lvt_q[rf_lvt_idx7(rf_wb_p1_addr9_c)] <= 1'b1;
        if (rf_wb_p1_bank_i == 4'd0) host_init_q[rf_wb_p1_addr_i] <= 1'b1;
      end
`endif

      if (ep_scrub_busy_q) begin
        if (ep_scrub_idx_q == 9'd511) begin
          ep_scrub_busy_q <= 1'b0;
          ep_scrub_idx_q  <= 9'd0;
        end else begin
          ep_scrub_idx_q  <= ep_scrub_idx_q + 9'd1;
        end
      end

      if (chim_guest_flush_i) begin
        if (guest_epoch_q >= EPOCH_WRAP_MAX) begin
          guest_epoch_q   <= 32'd1;
          ep_scrub_busy_q <= 1'b1;
          ep_scrub_idx_q  <= 9'd0;
        end else begin
          guest_epoch_q   <= guest_epoch_q + 32'd1;
        end
        survive_b1_q      <= host_preload_b1_q;
        survive_b2_q      <= host_preload_b2_q;
        host_preload_b1_q <= 8'd0;
        host_preload_b2_q <= 32'd0;
      end else if (rf_wb_host_preload_i && w0_en_c) begin
        if ((rf_wb_bank_i == 4'd1) && (rf_wb_addr_i >= 5'd1) && (rf_wb_addr_i <= 5'd8)) begin
          host_preload_b1_q[3'(rf_wb_addr_i - 5'd1)] <= 1'b1;
        end else if (rf_wb_bank_i == 4'd2) begin
          host_preload_b2_q[rf_wb_addr_i] <= 1'b1;
        end
      end else if (in_guest_pipe_i ||
                   (!rf_wb_host_preload_i && w0_en_c && (rf_wb_bank_i != 4'd0)) ||
                   (w1_en_c && (rf_wb_p1_bank_i != 4'd0))) begin
        host_preload_b1_q <= 8'd0;
        host_preload_b2_q <= 32'd0;
      end

      if (rf_re_c) begin
        p0_r1_sel_q      <= rf_lvt_ctrl(rf_r1_addr9_c);
        p0_r2_sel_q      <= rf_lvt_ctrl(rf_r2_addr9_c);
`ifndef GOWIN_FPGA_FIT
        p1_r1_sel_q      <= rf_lvt_ctrl(rf_p1_r1_addr9_c);
        p1_r2_sel_q      <= rf_lvt_ctrl(rf_p1_r2_addr9_c);
`endif
      end
    end
  end

`ifdef GOWIN_FPGA_FIT
  assign p0_rf_r1_c = mux_rf_rd_1w(p0_r1_sel_q, rf_rd1_q, ep_w0_p0_rd1_q, rf_byp_data_q);
  assign p0_rf_r2_c = mux_rf_rd_1w(p0_r2_sel_q, rf_rd2_q, ep_w0_p0_rd2_q, rf_byp_data_q);
`else
  assign p0_rf_r1_c = mux_rf_rd(p0_r1_sel_q, rf_rd1_q,    p0_w1_rd1_q, ep_w0_p0_rd1_q, ep_w1_p0_rd1_q, rf_byp_data_q, rf_byp_p1_data_q);
  assign p0_rf_r2_c = mux_rf_rd(p0_r2_sel_q, rf_rd2_q,    p0_w1_rd2_q, ep_w0_p0_rd2_q, ep_w1_p0_rd2_q, rf_byp_data_q, rf_byp_p1_data_q);
  assign p1_rf_r1_c = mux_rf_rd(p1_r1_sel_q, p1_w0_rd1_q, p1_w1_rd1_q, ep_w0_p1_rd1_q, ep_w1_p1_rd1_q, rf_byp_data_q, rf_byp_p1_data_q);
  assign p1_rf_r2_c = mux_rf_rd(p1_r2_sel_q, p1_w0_rd2_q, p1_w1_rd2_q, ep_w0_p1_rd2_q, ep_w1_p1_rd2_q, rf_byp_data_q, rf_byp_p1_data_q);
`endif
  end // g_std_rf_32x64 / g_legacy_16bank_rf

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
`ifdef GOWIN_FPGA_FIT
  wire mem_p1_r1_c  = 1'b0;
  wire mem_p1_r2_c  = 1'b0;
`else
  wire mem_p1_r1_c  = !ex_r1_x0_c && mem_p1_v_i && mem_p1_reg_wr_i && (mem_p1_rd_a9_c == ex_r1_a9_c);
  wire mem_p1_r2_c  = !ex_r2_x0_c && mem_p1_v_i && mem_p1_reg_wr_i && (mem_p1_rd_a9_c == ex_r2_a9_c);
`endif
  wire mem_fwd_r1_c = !ex_r1_x0_c && mem_v_i && mem_reg_wr_i && !mem_is_mul_i && (mem_rd_a9_c == ex_r1_a9_c);
  wire mem_fwd_r2_c = !ex_r2_x0_c && mem_v_i && mem_reg_wr_i && !mem_is_mul_i && (mem_rd_a9_c == ex_r2_a9_c);

  logic [63:0] np_rs1_nonmem_c, np_rs2_nonmem_c;
`ifdef GOWIN_FPGA_FIT
  function automatic logic [63:0] mux_ex_nonmem(
      input logic        is_x0,
      input logic [8:0]  a9,
      input logic [63:0] hold_d,
      input logic [63:0] rf_d
  );
    logic [2:0] s;
    if (is_x0)                                                  s = 3'd0;
    else if (wb_v_i    && wb_reg_wr_i    && (wb_rd_a9_c == a9)) s = 3'd2;
    else if (w0_en_c   && (rf_wb_addr9_c == a9))                s = 3'd4;
    else if (ex_held_q)                                         s = 3'd5;
    else                                                        s = 3'd6;
    unique case (s)
      3'd2:    return wb_data_i;
      3'd4:    return rf_wb_data_i;
      3'd5:    return hold_d;
      3'd6:    return rf_d;
      default: return 64'd0;
    endcase
  endfunction
  assign np_rs1_nonmem_c = mux_ex_nonmem(ex_r1_x0_c, ex_r1_a9_c, ex_rs1_hold_q, p0_rf_r1_c);
  assign np_rs2_nonmem_c = mux_ex_nonmem(ex_r2_x0_c, ex_r2_a9_c, ex_rs2_hold_q, p0_rf_r2_c);
`else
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
`endif

  // Bank-Aware Pipe-0 EX Forwarding (`MEM.P1 > MEM.P0[L0/STB/ALU] > WB.P1 > WB.P0 > RF_WB > RF`)
  wire mem_ld_r1_c  = mem_fwd_r1_c && mem_is_load_i && !mem_p1_r1_c;
  wire mem_ld_r2_c  = mem_fwd_r2_c && mem_is_load_i && !mem_p1_r2_c;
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
`ifdef GOWIN_FPGA_FIT
  assign np_p1_rs1_nonmem_c = 64'd0;
  assign np_p1_rs2_nonmem_c = 64'd0;
  assign np_p1_rs1_fwd_o    = 64'd0;
  assign np_p1_rs2_fwd_o    = 64'd0;
`else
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
`endif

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
      // [A0-P1-06] / v5.8: Gate strictly on mew==0, nf==0, and supported unit/whole (`vl1r.v` + `vs1r.v`)/strided!
      if (((f3_v == 3'b000) || (f3_v == 3'b101) || (f3_v == 3'b110) || (f3_v == 3'b111)) &&
          ((mop_v == 2'b00) || (mop_v == 2'b10)) &&
          !cur_ir_i[28] && (cur_ir_i[31:29] == 3'b000) &&
          ((mop_v == 2'b10) || (cur_ir_i[24:20] == 5'b00000) ||
           ((opc_v == mosaic_pkg::OP_LOAD_FP)  && (cur_ir_i[24:20] == 5'b01000) && cur_ir_i[25]) ||
           ((opc_v == mosaic_pkg::OP_STORE_FP) && (cur_ir_i[24:20] == 5'b01000) && cur_ir_i[25] && (f3_v == 3'b000)))) begin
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
          6'b111100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd41; rvv_dec_o.need_src3 = 1'b1; end // vwmaccu
          6'b111101: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd42; rvv_dec_o.need_src3 = 1'b1; end // vwmacc
          6'b111111: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd43; rvv_dec_o.need_src3 = 1'b1; end // vwmaccsu
          6'b111110: if (f3_v == 3'b110) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd44; rvv_dec_o.need_src3 = 1'b1; end // vwmaccus.vx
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
          6'b011000: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd12; rvv_dec_o.need_src3 = 1'b1; end // vmfeq
          6'b011001: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd15; rvv_dec_o.need_src3 = 1'b1; end // vmfle
          6'b011011: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd14; rvv_dec_o.need_src3 = 1'b1; end // vmflt
          6'b011100: begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd13; rvv_dec_o.need_src3 = 1'b1; end // vmfne
          6'b011101: if (f3_v == 3'b101) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd16; rvv_dec_o.need_src3 = 1'b1; end // vmfgt
          6'b011111: if (f3_v == 3'b101) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd17; rvv_dec_o.need_src3 = 1'b1; end // vmfge
          6'b010011: if ((f3_v == 3'b001) && (vs1_v == 5'd0)) begin rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd6; rvv_dec_o.need_vs1 = 1'b0; end // vfsqrt.v
          6'b010111: if ((f3_v == 3'b101) && !rvv_dec_o.mask_en && (vs2_v == 5'd0)) begin
            rvv_dec_o.is_op = 1'b1; rvv_dec_o.op = 6'd26; rvv_dec_o.need_vs1 = 1'b0; // vfmv.v.f (FP splat, traps on SEW=64!)
          end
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
`ifndef GOWIN_FPGA_FIT
      ex_p1_rs1_hold_q <= np_p1_rs1_nonmem_c;
      ex_p1_rs2_hold_q <= np_p1_rs2_nonmem_c;
`endif
    end
    // ID stage data advance (pure !np_stall_id_i CE, qualified by id_v_q/id_p1_v_q!)
`ifdef GOWIN_FPGA_FIT
    if (!np_stall_id_i && ((in_guest_pipe_i && fe_pipe_valid_i) || (!in_guest_pipe_i && nif_ready_i))) begin
      id_pc_q        <= in_guest_pipe_i ? fe_pipe_pc_i        : nif_pc_i;
      id_ir_q        <= in_guest_pipe_i ? fe_pipe_insn32_i    : nif_word32_i;
      id_is_rvc_q    <= in_guest_pipe_i ? 1'b0                : nif_is_rvc_i;
    end
    if (!np_stall_id_i && in_guest_pipe_i && fe_pipe_valid_i) begin
      id_sb_q    <= fe_pipe_sb_i;
    end
    if (!np_stall_id_i && !in_guest_pipe_i && nif_ready_i) begin
      id_next_pc_q <= nif_next_pc_i;
      id_pred_q    <= nif_pred_i;
    end
`else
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
`endif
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
`ifdef GOWIN_FPGA_FIT
          id_p1_v_q       <= 1'b0;
`else
          id_p1_v_q       <= fe_pipe_valid_i && fe_pipe_p1_valid_i;
`endif
          id_acc_err_q    <= 1'b0;
          id_acc_err_hi_q <= 1'b0;
          id_exc_cause_q  <= 4'd1;
        end else if (nif_ready_i) begin
          id_v_q          <= 1'b1;
          id_from_guest_q <= 1'b0;
`ifdef GOWIN_FPGA_FIT
          id_p1_v_q       <= 1'b0;
`else
          id_p1_v_q       <= nif_p1_valid_i && !nif_acc_err_i;
`endif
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
  wire unused_id_ok_w = &{1'b0, RESET_PC, nif_pred_i.valid, nif_pred_i.is_cond, nif_pred_i.is_call, nif_pred_i.is_ret,
                          fe_pipe_pred_i.valid, fe_pipe_pred_i.is_cond, fe_pipe_pred_i.is_call, fe_pipe_pred_i.is_ret,
                          id_pred_q.valid, id_pred_q.is_cond, id_pred_q.is_call, id_pred_q.is_ret,
                          np_dec_ext_c, np_dec_raw_w, p1_dec_ext_c,
                          np_fp_dec_c, p1_fp_dec_c,
                          nif_p1_valid_i, nif_p1_word32_i, nif_p1_is_rvc_i,
                          fe_pipe_p1_valid_i, fe_pipe_p1_insn32_i, fe_pipe_p1_sb_i,
                          ex_p1_r1_bank_i, ex_p1_r2_bank_i, ex_p1_rs1_i, ex_p1_rs2_i,
                          mem_p1_v_i, mem_p1_reg_wr_i, mem_p1_rd_bank_i, mem_p1_rd_i, mem_p1_data_i,
                          wb_p1_v_i, wb_p1_reg_wr_i, wb_p1_rd_bank_i, wb_p1_rd_i, wb_p1_data_i,
                          rf_wb_p1_we_i, rf_wb_p1_bank_i, rf_wb_p1_addr_i, rf_wb_p1_data_i,
                          id_p1_ir_q, id_p1_is_rvc_q, id_p1_sb_q, id_p1_v_q,
`ifndef GOWIN_FPGA_FIT
                          ex_p1_rs1_hold_q, ex_p1_rs2_hold_q,
`else
                          np_p1_rs1_nonmem_c, np_p1_rs2_nonmem_c,
`endif
`ifdef GOWIN_FPGA_FIT
                          fe_pipe_pred_i,
`endif
                          p1_id_rs12_c,
                          rf_p1_r1_addr9_c, rf_p1_r2_addr9_c, rf_wb_p1_addr9_c, rf_wb_p1_is_x0_c,
                          ex_p1_r1_a9_c, ex_p1_r2_a9_c, mem_p1_rd_a9_c, wb_p1_rd_a9_c,
                          ex_p1_r1_x0_c, ex_p1_r2_x0_c};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : mcu_id_rf_stage

`default_nettype wire
`endif // MCU_ID_RF_STAGE_SV_
