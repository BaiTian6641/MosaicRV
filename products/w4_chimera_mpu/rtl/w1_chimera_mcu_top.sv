// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w1_chimera_mcu_top.sv -- Canonical MosaicRV W1-Chimera-MCU Product Top
//                          (MR-MCU-1, Product ID 0x57314D43 "W1MC").
//
// Ultra-compact 5-stage in-order RV64IMCB+Zicsr microcontroller assembling
// canonical MosaicRV execution primitives (`mosaic_decoder`, `mosaic_alu`,
// `mosaic_muldiv`, `mosaic_branch_cmp`, `mosaic_branch_target`,
// `mosaic_interrupt`) with:
//   * Full RV64IMCB + Zicsr (16-bit RVC `C` + Zba/Zbb/Zbs `B` + M + Zicsr),
//     zero MMU/Hypervisor/server bloat.
//   * Tightly-coupled 1-cycle 4 KiB 1RW local D-TCM (`TCM_BASE`, optional hard
//     512x64 SRAM macro binding on 55 nm / 130 nm) + clean 64-bit native I/D
//     master bus interfaces.
//   * Always-included ultra-lean `Chimera-Nano` (`mosaic_chimera_nano_mcu_fe`,
//     0-cycle native bypass + root warm ICG, R16 CRC-32C fail-closed, 16x48b
//     hardware C-Stack, 66-bit wrap-safe I08 linear-memory guard).
//   * Optional parameterized lean VLEN=128 VPU (`VPU_EN` in {0, 1}, wrapping
//     canonical `mosaic_vpu_pipe128`, `VEC_FP64_MODE=0` default TRAP) OR
//     external shared-VPU port (`EXTERNAL_VPU_EN=1` for `W2 Pod`).
//   * Clean DCLS retire/store/CSR/trap observation taps for `W2 Pod` Tri-Mode
//     `SPLIT <-> FUSED <-> D=2 DCLS` integration.
//
// Zero `$dlatch`, zero `$div`/`$mod`, Verilator `-Wall` and `slang-tidy` clean.
// ============================================================================

`ifndef W1_CHIMERA_MCU_TOP_SV_
`define W1_CHIMERA_MCU_TOP_SV_

`default_nettype none

module w1_chimera_mcu_top #(
    parameter int unsigned HART_ID              = 0,
    parameter logic [63:0] RESET_PC             = 64'h0000_0000_8000_0000,
    parameter logic [63:0] TCM_BASE             = 64'h0000_0000_2000_0000,
    parameter int unsigned TCM_WORDS            = 512,   // 512 x 64b = 4 KiB 1RW local D-TCM
    parameter bit          TCM_EN               = 1'b1,
    parameter bit          VPU_EN               = 1'b0,  // 0: scalar MCU; 1: internal lean VLEN=128 VPU
    parameter bit          EXTERNAL_VPU_EN      = 1'b0,  // 1: forward OP-V to Pod shared VPU
    parameter int unsigned VEC_FP64_MODE        = 0,     // 0: TRAP (zero FP64 HW); 1: SPLIT_2PHASE
    parameter bit          NANO_EN              = 1'b1,  // Always-included Chimera-Nano FE
    parameter int unsigned NANO_UOC_ENTRIES     = 0,     // 0 (19.69 kGE 55nm) or 32 (53.61 kGE)
    parameter bit          USE_ICS55_HARD_SRAM  = 1'b0,
    parameter bit          USE_IHP130_HARD_SRAM = 1'b0,
    parameter bit          ICG_EN               = 1'b1,
    localparam int unsigned XLEN                = 64
) (
    input  logic                 clk_i,
    input  logic                 rst_ni,
    input  logic                 dft_scan_en_i        = 1'b0,
    input  logic                 admit_hold_i         = 1'b0,

    // --------------------------------------------------- Native IMEM Master
    output logic                 imem_req_valid_o,
    input  logic                 imem_req_ready_i,
    output logic [XLEN-1:0]      imem_req_addr_o,
    input  logic                 imem_rsp_valid_i,
    input  logic [63:0]          imem_rsp_rdata_i,
    input  logic                 imem_rsp_fault_i,

    // --------------------------------------------------- Native DMEM Master
    output logic                 dmem_req_valid_o,
    input  logic                 dmem_req_ready_i,
    output logic                 dmem_req_we_o,
    output logic [XLEN-1:0]      dmem_req_addr_o,
    output logic [2:0]           dmem_req_size_o,
    output logic [7:0]           dmem_req_wstrb_o,
    output logic [XLEN-1:0]      dmem_req_wdata_o,
    input  logic                 dmem_rsp_valid_i,
    input  logic [XLEN-1:0]      dmem_rsp_rdata_i,
    input  logic                 dmem_rsp_fault_i,

    // --------------------------------------------------- Interrupts & Timer
    input  logic                 irq_msip_i           = 1'b0,
    input  logic                 irq_mtip_i           = 1'b0,
    input  logic                 irq_meip_i           = 1'b0,
    input  logic [63:0]          mtime_i              = 64'd0,

    // ------------------------------------------- Chimera-Nano Control & Guard
    input  logic [7:0]           chim_mode_key_i      = 8'd0,
    input  logic [31:0]          chim_hw_caps_i       = 32'h0000_00FF,
    input  logic [1:0]           chim_cfg_lock_i      = 2'b00,
    input  logic                 chim_cfg_valid_i     = 1'b0,
    output logic                 chim_cfg_ready_o,
    input  logic [1:0]           chim_cfg_op_i        = 2'd0,
    input  logic [7:0]           chim_cfg_idx_i       = 8'd0,
    input  logic [63:0]          chim_cfg_data_i      = 64'd0,
    output logic                 chim_cfg_reject_o,
    input  logic                 chim_xcmd_valid_i    = 1'b0,
    output logic                 chim_xcmd_ready_o,
    input  logic [2:0]           chim_xcmd_op_i       = 3'd0,
    input  logic [63:0]          chim_xcmd_arg_i      = 64'd0,
    output logic                 chim_xcmd_ok_o,
    output logic                 chim_xcmd_reject_o,
    output logic [7:0]           chim_xcmd_fault_o,
    output logic [2:0]           chim_pack_state_o,
    output logic                 chim_active_o,
    output logic [7:0]           chim_decode_epoch_o,
    output logic                 chim_native_bypass_o,
    output logic                 chim_warm_clk_en_o,
    output logic [4:0]           chim_cstack_depth_o,
    output logic [31:0]          chim_pmu_cstack_ops_o,
    output logic [31:0]          chim_pmu_oob_traps_o,

    input  logic [63:0]          chim_linmem_base_i   = 64'd0,
    input  logic [63:0]          chim_linmem_limit_i  = 64'd0,
    input  logic                 chim_linmem_chk_v_i  = 1'b0,
    input  logic [63:0]          chim_linmem_eff_i    = 64'd0,
    input  logic [31:0]          chim_linmem_stat_i   = 32'd0,
    input  logic [3:0]           chim_linmem_sz_i     = 4'd0,
    output logic                 chim_linmem_oob_o,

    // ------------------------------- Optional Internal / External VPU Ports
    input  logic                 vrf_ext_wr_en_i      = 1'b0,
    input  logic [4:0]           vrf_ext_wr_addr_i    = 5'd0,
    input  logic [127:0]         vrf_ext_wr_data_i    = 128'd0,
    input  logic                 vrf_ext_rd_en_i      = 1'b0,
    input  logic [4:0]           vrf_ext_rd_addr_i    = 5'd0,
    output logic                 vrf_ext_rd_valid_o,
    output logic [127:0]         vrf_ext_rd_data_o,

    // External Shared-VPU Master Channel (used when EXTERNAL_VPU_EN == 1)
    output logic                 ext_vpu_req_valid_o,
    input  logic                 ext_vpu_req_ready_i  = 1'b1,
    output logic                 ext_vpu_req_is_fp_o,
    output logic                 ext_vpu_req_is_wasm_o,
    output logic [1:0]           ext_vpu_req_fp_fmt_o,
    output logic [5:0]           ext_vpu_req_op_o,
    output logic [1:0]           ext_vpu_req_form_o,
    output logic [2:0]           ext_vpu_req_frm_o,
    output logic                 ext_vpu_req_mask_en_o,
    output logic [4:0]           ext_vpu_req_vd_o,
    output logic [4:0]           ext_vpu_req_vs1_o,
    output logic [4:0]           ext_vpu_req_vs2_o,
    output logic [63:0]          ext_vpu_req_scalar_o,
    output logic [6:0]           ext_vpu_req_tag_o,
    output logic                 ext_vpu_vcsr_wr_en_o,
    output logic [63:0]          ext_vpu_vtype_wdata_o,
    output logic [7:0]           ext_vpu_vl_wdata_o,
    output logic [6:0]           ext_vpu_vstart_wdata_o,
    output logic [1:0]           ext_vpu_vxrm_wdata_o,
    input  logic                 ext_vpu_rsp_valid_i  = 1'b0,
    output logic                 ext_vpu_rsp_ready_o,
    input  logic                 ext_vpu_rsp_illegal_i = 1'b0,
    input  logic                 ext_vpu_fp64_trap_i  = 1'b0,
    input  logic [4:0]           ext_vpu_rsp_fflags_i = 5'd0,
    input  logic                 ext_vpu_rsp_vxsat_i  = 1'b0,

    // ------------------------------- Product ID, Retire & DCLS Safety Taps
    output logic [31:0]          product_id_o,
    output logic [XLEN-1:0]      arch_pc_o,
    output logic [31:0]          commit_ctr_o,
    output logic [31:0]          cycle_ctr_o,
    output logic                 wfi_halt_o,
    output logic                 inflight_busy_o,
    output logic                 vpu_fp64_trap_seen_o,
    output logic [31:0]          vpu_retire_cnt_o,

    // DCLS / RVFI Retire Taps (1-wide architectural commit stream)
    output logic                 ret_valid_o,
    output logic [XLEN-1:0]      ret_pc_o,
    output logic [4:0]           ret_rd_o,
    output logic [XLEN-1:0]      ret_val_o,
    output logic                 ret_store_valid_o,
    output logic [XLEN-1:0]      ret_store_addr_o,
    output logic [XLEN-1:0]      ret_store_data_o,
    output logic [7:0]           ret_store_strb_o,
    output logic                 ret_csr_we_o,
    output logic [11:0]          ret_csr_addr_o,
    output logic [XLEN-1:0]      ret_csr_val_o,
    output logic                 ret_trap_valid_o,
    output logic [5:0]           ret_trap_cause_o,
    output logic                 ret_chimera_oob_o,

    // Register debug peek (for fast Spike/golden check in testbench)
    input  logic [4:0]           dbg_reg_addr_i       = 5'd0,
    output logic [XLEN-1:0]      dbg_reg_data_o
);

  // =========================================================================
  // 1. Constants & Helpers
  // =========================================================================
  localparam logic [31:0] W1_PRODUCT_ID = 32'h5731_4D43; // ASCII "W1MC"
  assign product_id_o = W1_PRODUCT_ID;

  localparam bit HAS_VPU_DEC = VPU_EN || EXTERNAL_VPU_EN;
  // MISA: RV64 (2<<62) | I(8) | M(12) | C(2) | B(1) | optional V(21)
  localparam logic [63:0] W1_MISA_VAL = 64'h8000_0000_0000_1106 |
                                        (HAS_VPU_DEC ? 64'h0000_0000_0020_0000 : 64'd0);

  localparam logic [11:0] CSR_FFLAGS    = 12'h001;
  localparam logic [11:0] CSR_FRM       = 12'h002;
  localparam logic [11:0] CSR_VSTART    = 12'h008;
  localparam logic [11:0] CSR_VXSAT     = 12'h009;
  localparam logic [11:0] CSR_VXRM      = 12'h00A;
  localparam logic [11:0] CSR_MSTATUS   = 12'h300;
  localparam logic [11:0] CSR_MISA      = 12'h301;
  localparam logic [11:0] CSR_MIE       = 12'h304;
  localparam logic [11:0] CSR_MTVEC     = 12'h305;
  localparam logic [11:0] CSR_MSCRATCH  = 12'h340;
  localparam logic [11:0] CSR_MEPC      = 12'h341;
  localparam logic [11:0] CSR_MCAUSE    = 12'h342;
  localparam logic [11:0] CSR_MTVAL     = 12'h343;
  localparam logic [11:0] CSR_MIP       = 12'h344;
  localparam logic [11:0] CSR_MCYCLE    = 12'hB00;
  localparam logic [11:0] CSR_MINSTRET  = 12'hB02;
  localparam logic [11:0] CSR_VL        = 12'hC20;
  localparam logic [11:0] CSR_VTYPE     = 12'hC21;
  localparam logic [11:0] CSR_VLENB     = 12'hC22;
  localparam logic [11:0] CSR_CYCLE     = 12'hC00;
  localparam logic [11:0] CSR_TIME      = 12'hC01;
  localparam logic [11:0] CSR_INSTRET   = 12'hC02;
  localparam logic [11:0] CSR_MVENDORID = 12'hF11;
  localparam logic [11:0] CSR_MARCHID   = 12'hF12;
  localparam logic [11:0] CSR_MIMPID    = 12'hF13;
  localparam logic [11:0] CSR_MHARTID   = 12'hF14;

  localparam logic [31:0] INSN_WFI      = 32'h1050_0073;
  localparam logic [6:0]  OP_V          = 7'b101_0111;

  function automatic logic [7:0] size_to_wstrb(
      input logic [2:0] sz,
      input logic [2:0] addr_low
  );
    logic [7:0] base_m;
    case (sz)
      mosaic_pkg::SZ_BYTE: base_m = 8'h01;
      mosaic_pkg::SZ_HALF: base_m = 8'h03;
      mosaic_pkg::SZ_WORD: base_m = 8'h0F;
      default:             base_m = 8'hFF;
    endcase
    size_to_wstrb = (sz >= mosaic_pkg::SZ_DBL) ? 8'hFF : (base_m << addr_low);
  endfunction

  function automatic logic [XLEN-1:0] load_extend(
      input logic [XLEN-1:0] raw,
      input logic [2:0]      sz,
      input logic            is_signed
  );
    case (sz)
      mosaic_pkg::SZ_BYTE:
        load_extend = is_signed ? {{56{raw[7]}},  raw[7:0]}  : {56'd0, raw[7:0]};
      mosaic_pkg::SZ_HALF:
        load_extend = is_signed ? {{48{raw[15]}}, raw[15:0]} : {48'd0, raw[15:0]};
      mosaic_pkg::SZ_WORD:
        load_extend = is_signed ? {{32{raw[31]}}, raw[31:0]} : {32'd0, raw[31:0]};
      default:
        load_extend = raw;
    endcase
  endfunction

  function automatic logic [7:0] compute_vlmax(input logic [2:0] vsew);
    case (vsew)
      3'd0:    compute_vlmax = 8'd16; // VLEN=128 / SEW=8
      3'd1:    compute_vlmax = 8'd8;  // VLEN=128 / SEW=16
      3'd2:    compute_vlmax = 8'd4;  // VLEN=128 / SEW=32
      3'd3:    compute_vlmax = 8'd2;  // VLEN=128 / SEW=64
      default: compute_vlmax = 8'd4;
    endcase
  endfunction

  // =========================================================================
  // 2. Architectural State (32x64 Regfile, M-mode CSRs, Vector CSRs)
  // =========================================================================
  logic [XLEN-1:0] regs_q [0:31];
  assign dbg_reg_data_o = (dbg_reg_addr_i == 5'd0) ? 64'd0 : regs_q[dbg_reg_addr_i];

  logic [XLEN-1:0] mstatus_q, mie_q, mtvec_q, mscratch_q, mepc_q, mcause_q, mtval_q;
  logic [XLEN-1:0] mcycle_q, minstret_q;
  logic [63:0]     vtype_q;
  logic [7:0]      vl_q;
  logic [6:0]      vstart_q;
  logic            vxsat_q;
  logic [1:0]      vxrm_q;
  logic [4:0]      fflags_q;
  logic [2:0]      frm_q;
  logic            vpu_fp64_trap_seen_q;
  logic [31:0]     vpu_retire_cnt_q;

  assign cycle_ctr_o          = mcycle_q[31:0];
  assign commit_ctr_o         = minstret_q[31:0];
  assign vpu_fp64_trap_seen_o = vpu_fp64_trap_seen_q;
  assign vpu_retire_cnt_o     = vpu_retire_cnt_q;

  // =========================================================================
  // 3. Always-Included Ultra-Lean `Chimera-Nano` Frontend
  // =========================================================================
  logic        nano_guest_req_v_c, nano_guest_req_r_w;
  logic [63:0] nano_guest_pc_c, nano_guest_bytes_c;
  logic        nano_emit_v_w, nano_emit_r_c;
  logic [1:0]  nano_emit_cnt_w;
  logic [31:0] nano_emit_bits_w;
  logic [63:0] nano_emit_gpc_w, nano_emit_next_gpc_w;
  logic [3:0]  nano_emit_glen_w;
  logic        nano_emit_is_cs_w, nano_emit_cs_taken_w;
  logic        nano_emit_is_v128_w, nano_emit_is_mem_w;
  logic [3:0]  nano_emit_msz_w;
  logic        nano_emit_uoc_hit_w;
  logic [39:0] nano_cs_top_pc_w;
  logic [5:0]  nano_cs_top_meta_w;
  logic [63:0] nano_linmem_host_w;
  logic        nano_trap_v_w;
  logic [7:0]  nano_trap_cause_w;
  logic [63:0] nano_trap_pc_w;
  logic [31:0] nano_pack_hash_w, nano_crc_live_w;
  logic [15:0] nano_wr_cnt_w;
  logic [31:0] nano_uoc_hits_w, nano_uoc_misses_w;

  logic        pipe_busy_c;
  logic        nano_bcond_c;
  assign nano_bcond_c = (regs_q[10] != 64'd0); // a0 != 0 architectural condition

  if (NANO_EN) begin : g_chimera_nano
    mosaic_chimera_nano_mcu_fe #(
        .XLEN                 (XLEN),
        .EMIT_W               (1),
        .UOC_ENTRIES          (NANO_UOC_ENTRIES),
        .CSTACK_DEPTH         (16),
        .USE_ICS55_HARD_SRAM  (USE_ICS55_HARD_SRAM),
        .USE_IHP130_HARD_SRAM (USE_IHP130_HARD_SRAM),
        .ICG_EN               (ICG_EN)
    ) u_chimera_nano (
        .clk_i                (clk_i),
        .rst_ni               (rst_ni),
        .dft_scan_en_i        (dft_scan_en_i),
        .mode_key_i           (chim_mode_key_i),
        .hw_caps_i            (chim_hw_caps_i),
        .cfg_lock_i           (chim_cfg_lock_i),
        .macro_inflight_i     (pipe_busy_c),
        .native_bypass_o      (chim_native_bypass_o),
        .warm_clk_en_o        (chim_warm_clk_en_o),
        .cfg_valid_i          (chim_cfg_valid_i),
        .cfg_ready_o          (chim_cfg_ready_o),
        .cfg_op_i             (chim_cfg_op_i),
        .cfg_idx_i            (chim_cfg_idx_i),
        .cfg_data_i           (chim_cfg_data_i),
        .cfg_reject_o         (chim_cfg_reject_o),
        .xcmd_valid_i         (chim_xcmd_valid_i),
        .xcmd_ready_o         (chim_xcmd_ready_o),
        .xcmd_op_i            (chim_xcmd_op_i),
        .xcmd_arg_i           (chim_xcmd_arg_i),
        .xcmd_ok_o            (chim_xcmd_ok_o),
        .xcmd_reject_o        (chim_xcmd_reject_o),
        .xcmd_fault_code_o    (chim_xcmd_fault_o),
        .pack_state_o         (chim_pack_state_o),
        .active_valid_o       (chim_active_o),
        .active_pack_hash_o   (nano_pack_hash_w),
        .decode_epoch_o       (chim_decode_epoch_o),
        .crc32c_live_o        (nano_crc_live_w),
        .cfg_wr_cnt_o         (nano_wr_cnt_w),
        .guest_req_valid_i    (nano_guest_req_v_c),
        .guest_req_ready_o    (nano_guest_req_r_w),
        .guest_pc_i           (nano_guest_pc_c),
        .guest_bytes_i        (nano_guest_bytes_c),
        .branch_cond_i        (nano_bcond_c),
        .cstack_flush_i       (1'b0),
        .emit_valid_o         (nano_emit_v_w),
        .emit_ready_i         (nano_emit_r_c),
        .emit_count_o         (nano_emit_cnt_w),
        .emit_bits_o          (nano_emit_bits_w),
        .emit_guest_pc_o      (nano_emit_gpc_w),
        .emit_guest_len_o     (nano_emit_glen_w),
        .emit_next_guest_pc_o (nano_emit_next_gpc_w),
        .emit_is_cstack_o     (nano_emit_is_cs_w),
        .emit_cstack_taken_o  (nano_emit_cs_taken_w),
        .emit_is_vec128_o     (nano_emit_is_v128_w),
        .emit_is_mem_o        (nano_emit_is_mem_w),
        .emit_mem_sz_o        (nano_emit_msz_w),
        .emit_uoc_hit_o       (nano_emit_uoc_hit_w),
        .cstack_depth_o       (chim_cstack_depth_o),
        .cstack_top_pc_o      (nano_cs_top_pc_w),
        .cstack_top_meta_o    (nano_cs_top_meta_w),
        .linmem_base_i        (chim_linmem_base_i),
        .linmem_limit_i       (chim_linmem_limit_i),
        .linmem_check_valid_i (chim_linmem_chk_v_i),
        .linmem_eff_off_i     (chim_linmem_eff_i),
        .linmem_static_off_i  (chim_linmem_stat_i),
        .linmem_access_sz_i   (chim_linmem_sz_i),
        .linmem_oob_trap_o    (chim_linmem_oob_o),
        .linmem_host_addr_o   (nano_linmem_host_w),
        .trap_valid_o         (nano_trap_v_w),
        .trap_cause_o         (nano_trap_cause_w),
        .trap_pc_o            (nano_trap_pc_w),
        .pmu_uoc_hits_o       (nano_uoc_hits_w),
        .pmu_uoc_misses_o     (nano_uoc_misses_w),
        .pmu_cstack_ops_o     (chim_pmu_cstack_ops_o),
        .pmu_oob_traps_o      (chim_pmu_oob_traps_o)
    );
  end else begin : g_no_nano
    assign chim_native_bypass_o  = 1'b1;
    assign chim_warm_clk_en_o    = 1'b0;
    assign chim_cfg_ready_o      = 1'b0;
    assign chim_cfg_reject_o     = 1'b0;
    assign chim_xcmd_ready_o     = 1'b0;
    assign chim_xcmd_ok_o        = 1'b0;
    assign chim_xcmd_reject_o    = 1'b0;
    assign chim_xcmd_fault_o     = 8'd0;
    assign chim_pack_state_o     = 3'd0;
    assign chim_active_o         = 1'b0;
    assign chim_decode_epoch_o   = 8'd0;
    assign chim_cstack_depth_o   = 5'd0;
    assign chim_pmu_cstack_ops_o = 32'd0;
    assign chim_pmu_oob_traps_o  = 32'd0;
    assign chim_linmem_oob_o     = 1'b0;
    assign nano_guest_req_r_w    = 1'b0;
    assign nano_emit_v_w         = 1'b0;
    assign nano_emit_cnt_w       = 2'd0;
    assign nano_emit_bits_w      = 32'd0;
    assign nano_emit_gpc_w       = 64'd0;
    assign nano_emit_next_gpc_w  = 64'd0;
    assign nano_emit_glen_w      = 4'd0;
    assign nano_emit_is_cs_w     = 1'b0;
    assign nano_emit_cs_taken_w  = 1'b0;
    assign nano_emit_is_v128_w   = 1'b0;
    assign nano_emit_is_mem_w    = 1'b0;
    assign nano_emit_msz_w       = 4'd0;
    assign nano_emit_uoc_hit_w   = 1'b0;
    assign nano_cs_top_pc_w      = 40'd0;
    assign nano_cs_top_meta_w    = 6'd0;
    assign nano_linmem_host_w    = 64'd0;
    assign nano_trap_v_w         = 1'b0;
    assign nano_trap_cause_w     = 8'd0;
    assign nano_trap_pc_w        = 64'd0;
    assign nano_pack_hash_w      = 32'd0;
    assign nano_crc_live_w       = 32'd0;
    assign nano_wr_cnt_w         = 16'd0;
    assign nano_uoc_hits_w       = 32'd0;
    assign nano_uoc_misses_w     = 32'd0;
  end

  // =========================================================================
  // 4. Compact 5-Stage In-Order Pipeline State (IF / ID / EX / MEM / WB)
  // =========================================================================
  typedef enum logic [2:0] {
    CORE_FETCH      = 3'd0,
    CORE_WAIT_IMEM  = 3'd1,
    CORE_WAIT_NANO  = 3'd2,
    CORE_EXEC       = 3'd3,
    CORE_WAIT_MD    = 3'd4,
    CORE_WAIT_VPU   = 3'd5,
    CORE_WAIT_DMEM  = 3'd6,
    CORE_TCM_RD     = 3'd7
  } w1_state_e;

  w1_state_e       st_q;
  logic [XLEN-1:0] pc_q;
  logic [XLEN-1:0] cur_pc_q;
  logic [31:0]     cur_ir_q;
  logic [XLEN-1:0] cur_fallthrough_pc_q;
  logic            cur_is_rvc_q;
  logic            cur_if_fault_q;
  logic            cur_from_nano_q;
  logic            cur_is_wasm_v128_q;
  logic            wfi_halt_q;

  assign arch_pc_o       = pc_q;
  assign wfi_halt_o      = wfi_halt_q;
  assign pipe_busy_c     = (st_q != CORE_FETCH);
  assign inflight_busy_o = pipe_busy_c;

  // =========================================================================
  // 5. Canonical Interrupt Controller (`mosaic_interrupt`)
  // =========================================================================
  logic        irq_valid_w;
  logic [63:0] irq_cause64_w;
  logic [63:0] irq_mip64_w;
  logic        wfi_halted_w;
  logic        can_take_irq_c;
  assign can_take_irq_c = (st_q == CORE_FETCH) && !admit_hold_i;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_interrupt u_irq (
      .clk_i               (clk_i),
      .rst_i               (!rst_ni),
      .irq_soft_i          (irq_msip_i),
      .irq_timer_i         (irq_mtip_i),
      .irq_ext_i           (irq_meip_i),
      .irq_seip_i          (1'b0),
      .mie_i               (mie_q),
      .mideleg_i           (64'd0),
      .mstatus_mie_i       (mstatus_q[3]),
      .priv_i              (2'b11),
      .mstatus_sie_i       (1'b0),
      .hip_i               (64'd0),
      .hie_i               (64'd0),
      .hideleg_i           (64'd0),
      .vsstatus_sie_i      (1'b0),
      .v_i                 (1'b0),
      .mip_we_i            (1'b0),
      .mip_op_i            (mosaic_pkg::CSR_NONE),
      .mip_wdata_i         (64'd0),
      .mip_o               (irq_mip64_w),
      .stimecmp_pending_i  (1'b0),
      .stip_locked_i       (1'b0),
      .lcofi_req_i         (1'b0),
      .core_can_trap_i     (can_take_irq_c),
      .irq_valid_o         (irq_valid_w),
      .irq_cause_o         (irq_cause64_w),
      .irq_timer_pending_o (),
      .o_irq_soft_pending  (),
      .o_irq_ext_pending   (),
      .wfi_valid_i         (1'b0),
      .wfi_halt_o          (wfi_halted_w),
      .o_irq_ctr           (),
      .o_halt_cycles       (),
      .o_wake_ctr          (),
      .o_spurious_wake_ctr ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // =========================================================================
  // 6. Canonical Decode (`mosaic_decoder` + RV64B `Zba/Zbb/Zbs` + Lean `OP-V`)
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_pkg::decode_ctl_t base_ctl_c;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_decoder u_decoder (
      .insn_raw (cur_ir_q),
      .insn16   (cur_is_rvc_q),
      .ctl      (base_ctl_c)
  );

  // Canonical RV64B (Zba/Zbb/Zbs) Combinational Decode Overlay -> mosaic_alu
  logic       b_legal_c, b_rs2_c, b_imm_c;
  logic [5:0] b_alu_c;
  logic [63:0] b_immval_c;

  always_comb begin : comb_b_ext_decode
    logic [6:0] op_v, f7_v;
    logic [5:0] f6_v;
    logic [2:0] f3_v;
    logic [4:0] rs2_v;

    b_legal_c  = 1'b0;
    b_rs2_c    = 1'b0;
    b_imm_c    = 1'b0;
    b_alu_c    = 6'd0;
    b_immval_c = 64'd0;

    op_v  = cur_ir_q[6:0];
    f7_v  = cur_ir_q[31:25];
    f6_v  = cur_ir_q[31:26];
    f3_v  = cur_ir_q[14:12];
    rs2_v = cur_ir_q[24:20];

    if (!cur_is_rvc_q) begin
      if (op_v == mosaic_pkg::OP_MUL_DIV) begin
        case (f7_v)
          7'b0010000: begin // Zba sh{1,2,3}add
            b_rs2_c = 1'b1;
            case (f3_v)
              3'b010: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH1ADD; end
              3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH2ADD; end
              3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH3ADD; end
              default: ;
            endcase
          end
          7'b0100000: begin // Zbb andn/orn/xnor
            b_rs2_c = 1'b1;
            case (f3_v)
              3'b111: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ANDN; end
              3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ORN;  end
              3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_XNOR; end
              default: ;
            endcase
          end
          7'b0000101: begin // Zbb min/minu/max/maxu
            b_rs2_c = 1'b1;
            case (f3_v)
              3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MIN;  end
              3'b101: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MINU; end
              3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MAX;  end
              3'b111: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_MAXU; end
              default: ;
            endcase
          end
          7'b0110000: begin // Zbb rol/ror
            b_rs2_c = 1'b1;
            if (f3_v == 3'b001)      begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROL; end
            else if (f3_v == 3'b101) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROR; end
          end
          7'b0010100: if (f3_v == 3'b001) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BSET; b_rs2_c = 1'b1; end
          7'b0100100: begin
            b_rs2_c = 1'b1;
            if (f3_v == 3'b001)      begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BCLR; end
            else if (f3_v == 3'b101) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BEXT; end
          end
          7'b0110100: if (f3_v == 3'b001) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BINV; b_rs2_c = 1'b1; end
          default: ;
        endcase
      end else if (op_v == mosaic_pkg::OP_IMM) begin
        case (f6_v)
          6'b011000: begin
            if (f3_v == 3'b101) begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_RORI; b_imm_c = 1'b1;
              b_immval_c = {58'd0, cur_ir_q[25:20]};
            end else if (f3_v == 3'b001) begin
              case (cur_ir_q[25:20])
                6'd0: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CLZ; end
                6'd1: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CTZ; end
                6'd2: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CPOP; end
                6'd4: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SEXT_B; end
                6'd5: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SEXT_H; end
                default: ;
              endcase
            end
          end
          6'b001010: begin
            if (f3_v == 3'b001) begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BSETI; b_imm_c = 1'b1;
              b_immval_c = {58'd0, cur_ir_q[25:20]};
            end else if ((f3_v == 3'b101) && (cur_ir_q[25:20] == 6'd7)) begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ORC_B;
            end
          end
          6'b010010: begin
            if (f3_v == 3'b001) begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BCLRI; b_imm_c = 1'b1;
              b_immval_c = {58'd0, cur_ir_q[25:20]};
            end else if (f3_v == 3'b101) begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BEXTI; b_imm_c = 1'b1;
              b_immval_c = {58'd0, cur_ir_q[25:20]};
            end
          end
          6'b011010: begin
            if (f3_v == 3'b001) begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_BINVI; b_imm_c = 1'b1;
              b_immval_c = {58'd0, cur_ir_q[25:20]};
            end else if ((f3_v == 3'b101) && (cur_ir_q[31:20] == 12'h6B8)) begin
              b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_REV8;
            end
          end
          default: ;
        endcase
      end else if (op_v == mosaic_pkg::OP_32) begin
        b_rs2_c = 1'b1;
        case (f7_v)
          7'b0000100: begin
            if (f3_v == 3'b000) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ADD_UW; end
            else if ((f3_v == 3'b100) && (rs2_v == 5'd0)) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ZEXT_H; b_rs2_c = 1'b0; end
          end
          7'b0010000: begin
            case (f3_v)
              3'b010: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH1ADD_UW; end
              3'b100: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH2ADD_UW; end
              3'b110: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SH3ADD_UW; end
              default: ;
            endcase
          end
          7'b0110000: begin
            if (f3_v == 3'b001)      begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_ROLW; end
            else if (f3_v == 3'b101) begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_RORW; end
          end
          default: ;
        endcase
      end else if (op_v == mosaic_pkg::OP_IMM_32) begin
        if ((f6_v == 6'b000010) && (f3_v == 3'b001)) begin
          b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_SLLI_UW; b_imm_c = 1'b1;
          b_immval_c = {58'd0, cur_ir_q[25:20]};
        end else if (f7_v == 7'b0110000) begin
          if (f3_v == 3'b101) begin
            b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_RORIW; b_imm_c = 1'b1;
            b_immval_c = {59'd0, cur_ir_q[24:20]};
          end else if (f3_v == 3'b001) begin
            case (rs2_v)
              5'd0: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CLZW; end
              5'd1: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CTZW; end
              5'd2: begin b_legal_c = 1'b1; b_alu_c = mosaic_pkg::ALU_CPOPW; end
              default: ;
            endcase
          end
        end
      end
    end
  end

  // Compact Lean RVV 1.0 OP-V Decode (vsetvli/vsetivli/vsetvl + Int/FP/Wasm v128)
  logic       vec_is_vset_c;
  logic       vec_is_op_c;
  logic       vec_is_fp_c;
  logic [1:0] vec_fp_fmt_c;
  logic [5:0] vec_op_c;
  logic [1:0] vec_form_c;
  logic       vec_mask_en_c;
  logic [4:0] vec_vd_c, vec_vs1_c, vec_vs2_c;

  always_comb begin : comb_opv_decode
    logic [2:0] f3_v;
    logic [5:0] f6_v;

    vec_is_vset_c = 1'b0;
    vec_is_op_c   = 1'b0;
    vec_is_fp_c   = 1'b0;
    vec_fp_fmt_c  = (vtype_q[5:3] == 3'd3) ? 2'd0 : ((vtype_q[5:3] == 3'd1) ? 2'd2 : 2'd1);
    vec_op_c      = 6'd0;
    vec_form_c    = 2'd0;
    vec_mask_en_c = !cur_ir_q[25];
    vec_vd_c      = cur_ir_q[11:7];
    vec_vs1_c     = cur_ir_q[19:15];
    vec_vs2_c     = cur_ir_q[24:20];
    f3_v          = cur_ir_q[14:12];
    f6_v          = cur_ir_q[31:26];

    if (HAS_VPU_DEC && !cur_is_rvc_q && (cur_ir_q[6:0] == OP_V)) begin
      if (f3_v == 3'b111) begin
        vec_is_vset_c = 1'b1;
      end else if ((f3_v == 3'b000) || (f3_v == 3'b100) || (f3_v == 3'b011) || (f3_v == 3'b010)) begin
        // OPIVV(000), OPIVX(100), OPIVI(011), OPMVV(010)
        vec_form_c = (f3_v == 3'b100) ? 2'd1 : ((f3_v == 3'b011) ? 2'd2 : 2'd0);
        case (f6_v)
          6'b000000: begin vec_is_op_c = 1'b1; vec_op_c = 6'd0;  end // vadd
          6'b000010: begin vec_is_op_c = 1'b1; vec_op_c = 6'd1;  end // vsub
          6'b000011: begin vec_is_op_c = 1'b1; vec_op_c = 6'd2;  end // vrsub
          6'b001001: begin vec_is_op_c = 1'b1; vec_op_c = 6'd3;  end // vand
          6'b001010: begin vec_is_op_c = 1'b1; vec_op_c = 6'd4;  end // vor
          6'b001011: begin vec_is_op_c = 1'b1; vec_op_c = 6'd5;  end // vxor
          6'b100101: begin
            if (f3_v == 3'b010) begin vec_is_op_c = 1'b1; vec_op_c = 6'd33; end // vmul (OPMVV, VOP_MUL=33)
            else                begin vec_is_op_c = 1'b1; vec_op_c = 6'd8;  end // vsll
          end
          6'b101000: begin vec_is_op_c = 1'b1; vec_op_c = 6'd9;  end // vsrl
          6'b101001: begin vec_is_op_c = 1'b1; vec_op_c = 6'd10; end // vsra
          default: ;
        endcase
      end else if ((f3_v == 3'b001) || (f3_v == 3'b101)) begin
        // OPFVV(001), OPFVF(101)
        vec_is_fp_c = 1'b1;
        vec_form_c  = (f3_v == 3'b101) ? 2'd1 : 2'd0;
        case (f6_v)
          6'b000000: begin vec_is_op_c = 1'b1; vec_op_c = 6'd0; end // vfadd
          6'b000010: begin vec_is_op_c = 1'b1; vec_op_c = 6'd1; end // vfsub
          6'b100100: begin vec_is_op_c = 1'b1; vec_op_c = 6'd2; end // vfmul
          6'b101100: begin vec_is_op_c = 1'b1; vec_op_c = 6'd3; end // vfmacc
          default: ;
        endcase
      end
    end
  end

  // =========================================================================
  // 7. Operand Read, Canonical ALU, Branch, MulDiv, Optional Lean VPU
  // =========================================================================
  logic [4:0]  rs1_idx_c, rs2_idx_c, rd_idx_c;
  logic [63:0] rs1_val_c, rs2_val_c;

  assign rs1_idx_c = (b_legal_c || vec_is_vset_c || vec_is_op_c) ? cur_ir_q[19:15] : base_ctl_c.rs1;
  assign rs2_idx_c = (b_legal_c || vec_is_vset_c)                ? cur_ir_q[24:20] : base_ctl_c.rs2;
  assign rd_idx_c  = (b_legal_c || vec_is_vset_c)                ? cur_ir_q[11:7]  : base_ctl_c.rd;
  assign rs1_val_c = (rs1_idx_c == 5'd0) ? 64'd0 : regs_q[rs1_idx_c];
  assign rs2_val_c = (rs2_idx_c == 5'd0) ? 64'd0 : regs_q[rs2_idx_c];

  logic [63:0] alu_a_c, alu_b_c, alu_res_w;
  logic [5:0]  alu_op_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        alu_zero_w;
  /* verilator lint_on UNUSEDSIGNAL */

  assign alu_a_c  = b_legal_c ? rs1_val_c
                  : (base_ctl_c.is_auipc ? cur_pc_q : (base_ctl_c.uses_rs1 ? rs1_val_c : 64'd0));
  assign alu_b_c  = b_legal_c ? (b_imm_c ? b_immval_c : rs2_val_c)
                  : (base_ctl_c.uses_imm ? base_ctl_c.imm : rs2_val_c);
  assign alu_op_c = b_legal_c ? b_alu_c : (base_ctl_c.uses_alu ? base_ctl_c.alu_op : 6'd0);

  mosaic_alu #(
      .XLEN             (XLEN),
      .ENABLE_ZBC       (1'b0),
      .ENABLE_ZBKB      (1'b0),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b0)
  ) u_alu (
      .a           (alu_a_c),
      .b           (alu_b_c),
      .op          (alu_op_c),
      .result      (alu_res_w),
      .zero        (alu_zero_w),
      .ext_valid_i (1'b0),
      .ext_op_i    (5'd0),
      .cin_i       (1'b0),
      .flag_sz_i   (2'd3)
  );

  logic        br_taken_w, btgt_taken_w;
  logic [63:0] btgt_link_w, btgt_target_w;

  mosaic_branch_cmp #(.XLEN(XLEN)) u_bcmp (
      .rs1_value    (rs1_val_c),
      .rs2_value    (rs2_val_c),
      .branch_funct (base_ctl_c.branch_funct),
      .taken        (br_taken_w)
  );

  mosaic_branch_target #(.XLEN(XLEN)) u_btgt (
      .pc           (cur_pc_q),
      .insn_len     (cur_is_rvc_q ? 3'd2 : 3'd4),
      .imm          (base_ctl_c.imm),
      .is_branch    (base_ctl_c.is_branch),
      .is_jal       (base_ctl_c.is_jal),
      .is_jalr      (base_ctl_c.is_jalr),
      .branch_taken (br_taken_w),
      .link         (btgt_link_w),
      .target       (btgt_target_w),
      .is_taken     (btgt_taken_w)
  );

  logic [63:0] eff_addr_c, next_pc_c;
  assign eff_addr_c = rs1_val_c + base_ctl_c.imm;
  assign next_pc_c  = base_ctl_c.is_jalr ? {eff_addr_c[63:1], 1'b0}
                    : (btgt_taken_w ? btgt_target_w : cur_fallthrough_pc_q);

  // Canonical MulDiv (`mosaic_muldiv`)
  logic        md_req_v_c, md_req_r_w, md_res_v_w, md_res_r_c;
  logic [63:0] md_res_data_w;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX-1:0] md_rob_i_w;
  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN-1:0]   md_rob_g_w;
  logic [mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX-1:0] md_uop_i_w;
  logic        md_busy_w;
  logic [7:0]  md_iter_w;
  logic [31:0] md_c0_w, md_c1_w, md_c2_w, md_c3_w;
  /* verilator lint_on UNUSEDSIGNAL */

  assign md_req_v_c = (st_q == CORE_EXEC) && !cur_if_fault_q && base_ctl_c.valid && base_ctl_c.is_muldiv;
  assign md_res_r_c = (st_q == CORE_WAIT_MD);

  mosaic_muldiv u_muldiv (
      .clk_i           (clk_i),
      .rst_i           (!rst_ni),
      .req_valid_i     (md_req_v_c),
      .req_ready_o     (md_req_r_w),
      .req_op_i        (base_ctl_c.md_op),
      .req_w_i         (base_ctl_c.md_w),
      .req_a_i         (rs1_val_c),
      .req_b_i         (rs2_val_c),
      .req_rob_index_i ({mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX{1'b0}}),
      .req_rob_gen_i   ({mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN{1'b0}}),
      .req_uop_index_i ({mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX{1'b0}}),
      .flush_i         (1'b0),
      .res_valid_o     (md_res_v_w),
      .res_ready_i     (md_res_r_c),
      .res_data_o      (md_res_data_w),
      .res_rob_index_o (md_rob_i_w),
      .res_rob_gen_o   (md_rob_g_w),
      .res_uop_index_o (md_uop_i_w),
      .o_busy          (md_busy_w),
      .o_iter          (md_iter_w),
      .o_accepted_ctr  (md_c0_w),
      .o_completed_ctr (md_c1_w),
      .o_cancelled_ctr (md_c2_w),
      .o_killed_res_ctr(md_c3_w),
      .fast_mul_en_i   (1'b1)
  );

  // =========================================================================
  // 8. Optional Internal Lean VLEN=128 VPU OR External Pod Shared-VPU Channel
  // =========================================================================
  logic        vpu_req_v_c, vpu_req_r_w;
  logic        vpu_rsp_v_w, vpu_rsp_r_c;
  logic        vpu_rsp_ill_w, vpu_fp64_trap_w;
  logic [4:0]  vpu_rsp_fflags_w;
  logic        vpu_rsp_vxsat_w;

  assign vpu_req_v_c = (st_q == CORE_EXEC) && !cur_if_fault_q && vec_is_op_c;
  assign vpu_rsp_r_c = (st_q == CORE_WAIT_VPU);

  // Compute vsetvli/vsetivli/vsetvl next vtype & vl
  logic [63:0] vset_new_vtype_c;
  logic [7:0]  vset_new_vl_c;
  always_comb begin : comb_vset_calc
    logic [10:0] zimm11_v;
    logic [7:0]  vlmax_v;
    logic [63:0] avl_v;
    if (cur_ir_q[31] == 1'b0) begin
      // vsetvli
      zimm11_v = cur_ir_q[30:20];
      avl_v    = (cur_ir_q[19:15] == 5'd0) ? 64'd255 : rs1_val_c;
    end else if (cur_ir_q[30] == 1'b1) begin
      // vsetivli
      zimm11_v = {1'b0, cur_ir_q[29:20]};
      avl_v    = {59'd0, cur_ir_q[19:15]};
    end else begin
      // vsetvl
      zimm11_v = rs2_val_c[10:0];
      avl_v    = (cur_ir_q[19:15] == 5'd0) ? 64'd255 : rs1_val_c;
    end
    vset_new_vtype_c = {53'd0, zimm11_v};
    vlmax_v          = compute_vlmax(zimm11_v[5:3]);
    vset_new_vl_c    = (avl_v > {56'd0, vlmax_v}) ? vlmax_v : avl_v[7:0];
  end

  logic [63:0] vec_scalar_op_c;
  assign vec_scalar_op_c = (vec_form_c == 2'd2) ? {{59{vec_vs1_c[4]}}, vec_vs1_c} : rs1_val_c;

  if (VPU_EN && !EXTERNAL_VPU_EN) begin : g_internal_vpu128
    /* verilator lint_off UNUSEDSIGNAL */
    logic [127:0] iv_rsp_data_w;
    logic [15:0]  iv_rsp_mask_w;
    logic         iv_rsp_ismk_w;
    logic [7:0]   iv_rsp_tag_w;
    logic [4:0]   iv_rsp_vd_w;
    logic         iv_busy_w;
    logic [31:0]  iv_c0_w, iv_c1_w, iv_c2_w;
    logic [7:0]   iv_lat_w;
    /* verilator lint_on UNUSEDSIGNAL */

    mosaic_vpu_pipe128 #(
        .VPU_LANES     (1),
        .VLEN          (128),
        .ELEN          (64),
        .INTERNAL_VRF  (1'b1),
        .VEC_FP64_MODE (VEC_FP64_MODE)
    ) u_vpu_pipe128 (
        .clk_i              (clk_i),
        .rst_i              (!rst_ni),
        .flush_i            (1'b0),
        .req_valid_i        (vpu_req_v_c),
        .req_ready_o        (vpu_req_r_w),
        .req_is_fp_i        (vec_is_fp_c),
        .req_is_wasm_i      (cur_is_wasm_v128_q),
        .req_fp_fmt_i       (vec_fp_fmt_c),
        .req_op_i           (vec_op_c),
        .req_form_i         (vec_form_c),
        .req_vsew_i         (vtype_q[5:3]),
        .req_vta_i          (vtype_q[6]),
        .req_vma_i          (vtype_q[7]),
        .req_vxrm_i         (vxrm_q),
        .req_frm_i          (frm_q),
        .req_vl_i           (vl_q),
        .req_vstart_i       (vstart_q),
        .req_elem_base_i    (7'd0),
        .req_mask_en_i      (vec_mask_en_c),
        .req_use_vrf_i      (1'b1),
        .req_vd_i           (vec_vd_c),
        .req_vs1_i          (vec_vs1_c),
        .req_vs2_i          (vec_vs2_c),
        .req_scalar_i       (vec_scalar_op_c),
        .req_vs2_data_i     (128'd0),
        .req_vs1_data_i     (128'd0),
        .req_vd_old_data_i  (128'd0),
        .req_mask_i         (16'd0),
        .req_tag_i          ({3'd0, vec_vd_c}),
        .vrf_ext_wr_en_i    (vrf_ext_wr_en_i),
        .vrf_ext_wr_addr_i  (vrf_ext_wr_addr_i),
        .vrf_ext_wr_data_i  (vrf_ext_wr_data_i),
        .vrf_ext_rd_en_i    (vrf_ext_rd_en_i),
        .vrf_ext_rd_addr_i  (vrf_ext_rd_addr_i),
        .vrf_ext_rd_valid_o (vrf_ext_rd_valid_o),
        .vrf_ext_rd_data_o  (vrf_ext_rd_data_o),
        .rsp_valid_o        (vpu_rsp_v_w),
        .rsp_ready_i        (vpu_rsp_r_c),
        .rsp_data_o         (iv_rsp_data_w),
        .rsp_mask_o         (iv_rsp_mask_w),
        .rsp_is_mask_o      (iv_rsp_ismk_w),
        .rsp_fflags_o       (vpu_rsp_fflags_w),
        .rsp_vxsat_o        (vpu_rsp_vxsat_w),
        .rsp_illegal_o      (vpu_rsp_ill_w),
        .fp64_trap_o        (vpu_fp64_trap_w),
        .rsp_tag_o          (iv_rsp_tag_w),
        .rsp_vd_o           (iv_rsp_vd_w),
        .o_busy_o           (iv_busy_w),
        .o_issue_cnt_o      (iv_c0_w),
        .o_retire_cnt_o     (iv_c1_w),
        .o_fpu_issue_cnt_o  (iv_c2_w),
        .o_fpu_latency_o    (iv_lat_w)
    );

    assign ext_vpu_req_valid_o    = 1'b0;
    assign ext_vpu_req_is_fp_o    = 1'b0;
    assign ext_vpu_req_is_wasm_o  = 1'b0;
    assign ext_vpu_req_fp_fmt_o   = 2'd0;
    assign ext_vpu_req_op_o       = 6'd0;
    assign ext_vpu_req_form_o     = 2'd0;
    assign ext_vpu_req_frm_o      = 3'd0;
    assign ext_vpu_req_mask_en_o  = 1'b0;
    assign ext_vpu_req_vd_o       = 5'd0;
    assign ext_vpu_req_vs1_o      = 5'd0;
    assign ext_vpu_req_vs2_o      = 5'd0;
    assign ext_vpu_req_scalar_o   = 64'd0;
    assign ext_vpu_req_tag_o      = 7'd0;
    assign ext_vpu_vcsr_wr_en_o   = 1'b0;
    assign ext_vpu_vtype_wdata_o  = 64'd0;
    assign ext_vpu_vl_wdata_o     = 8'd0;
    assign ext_vpu_vstart_wdata_o = 7'd0;
    assign ext_vpu_vxrm_wdata_o   = 2'd0;
    assign ext_vpu_rsp_ready_o    = 1'b0;
  end else if (EXTERNAL_VPU_EN) begin : g_external_vpu
    assign ext_vpu_req_valid_o    = vpu_req_v_c;
    assign vpu_req_r_w            = ext_vpu_req_ready_i;
    assign ext_vpu_req_is_fp_o    = vec_is_fp_c;
    assign ext_vpu_req_is_wasm_o  = cur_is_wasm_v128_q;
    assign ext_vpu_req_fp_fmt_o   = vec_fp_fmt_c;
    assign ext_vpu_req_op_o       = vec_op_c;
    assign ext_vpu_req_form_o     = vec_form_c;
    assign ext_vpu_req_frm_o      = frm_q;
    assign ext_vpu_req_mask_en_o  = vec_mask_en_c;
    assign ext_vpu_req_vd_o       = vec_vd_c;
    assign ext_vpu_req_vs1_o      = vec_vs1_c;
    assign ext_vpu_req_vs2_o      = vec_vs2_c;
    assign ext_vpu_req_scalar_o   = vec_scalar_op_c;
    assign ext_vpu_req_tag_o      = {2'd0, vec_vd_c};
    assign ext_vpu_vcsr_wr_en_o   = (st_q == CORE_EXEC) && !cur_if_fault_q && vec_is_vset_c;
    assign ext_vpu_vtype_wdata_o  = vset_new_vtype_c;
    assign ext_vpu_vl_wdata_o     = vset_new_vl_c;
    assign ext_vpu_vstart_wdata_o = 7'd0;
    assign ext_vpu_vxrm_wdata_o   = vxrm_q;
    assign ext_vpu_rsp_ready_o    = vpu_rsp_r_c;

    assign vpu_rsp_v_w            = ext_vpu_rsp_valid_i;
    assign vpu_rsp_ill_w          = ext_vpu_rsp_illegal_i;
    assign vpu_fp64_trap_w        = ext_vpu_fp64_trap_i;
    assign vpu_rsp_fflags_w       = ext_vpu_rsp_fflags_i;
    assign vpu_rsp_vxsat_w        = ext_vpu_rsp_vxsat_i;
    assign vrf_ext_rd_valid_o     = 1'b0;
    assign vrf_ext_rd_data_o      = 128'd0;
  end else begin : g_no_vpu
    assign vpu_req_r_w            = 1'b0;
    assign vpu_rsp_v_w            = 1'b0;
    assign vpu_rsp_ill_w          = 1'b0;
    assign vpu_fp64_trap_w        = 1'b0;
    assign vpu_rsp_fflags_w       = 5'd0;
    assign vpu_rsp_vxsat_w        = 1'b0;
    assign vrf_ext_rd_valid_o     = 1'b0;
    assign vrf_ext_rd_data_o      = 128'd0;
    assign ext_vpu_req_valid_o    = 1'b0;
    assign ext_vpu_req_is_fp_o    = 1'b0;
    assign ext_vpu_req_is_wasm_o  = 1'b0;
    assign ext_vpu_req_fp_fmt_o   = 2'd0;
    assign ext_vpu_req_op_o       = 6'd0;
    assign ext_vpu_req_form_o     = 2'd0;
    assign ext_vpu_req_frm_o      = 3'd0;
    assign ext_vpu_req_mask_en_o  = 1'b0;
    assign ext_vpu_req_vd_o       = 5'd0;
    assign ext_vpu_req_vs1_o      = 5'd0;
    assign ext_vpu_req_vs2_o      = 5'd0;
    assign ext_vpu_req_scalar_o   = 64'd0;
    assign ext_vpu_req_tag_o      = 7'd0;
    assign ext_vpu_vcsr_wr_en_o   = 1'b0;
    assign ext_vpu_vtype_wdata_o  = 64'd0;
    assign ext_vpu_vl_wdata_o     = 8'd0;
    assign ext_vpu_vstart_wdata_o = 7'd0;
    assign ext_vpu_vxrm_wdata_o   = 2'd0;
    assign ext_vpu_rsp_ready_o    = 1'b0;
  end

  // =========================================================================
  // 9. Local 4 KiB 1RW D-TCM (`TCM_BASE .. TCM_BASE + TCM_WORDS*8 - 1`)
  // =========================================================================
  localparam int unsigned TCM_IDX_W = (TCM_WORDS <= 1) ? 1 : $clog2(TCM_WORDS);
  localparam logic [63:0] TCM_BYTES = 64'(TCM_WORDS) * 64'd8;

  logic        tcm_hit_c;
  logic        tcm_ce_c, tcm_we_c;
  logic [TCM_IDX_W-1:0] tcm_idx_c;
  logic [63:0] tcm_wdata_c, tcm_rdata_w;
  logic [7:0]  tcm_wstrb_c;

  assign tcm_hit_c = TCM_EN &&
                     (eff_addr_c >= TCM_BASE) &&
                     (eff_addr_c < (TCM_BASE + TCM_BYTES));
  assign tcm_idx_c = eff_addr_c[3 +: TCM_IDX_W];
  assign tcm_wstrb_c = size_to_wstrb(base_ctl_c.mem_size, eff_addr_c[2:0]);
  assign tcm_wdata_c = rs2_val_c << {eff_addr_c[2:0], 3'b000};
  assign tcm_ce_c    = (st_q == CORE_EXEC) && !cur_if_fault_q && base_ctl_c.valid &&
                       (base_ctl_c.mem_kind != mosaic_pkg::MEM_NONE) && tcm_hit_c;
  assign tcm_we_c    = (base_ctl_c.mem_kind == mosaic_pkg::MEM_STORE);

  if (TCM_EN && USE_ICS55_HARD_SRAM && (TCM_WORDS == 512)) begin : g_tcm_ics55
    logic [63:0] tcm_bm64_c;
    always_comb begin : comb_tcm_bm
      for (int unsigned b = 0; b < 8; b = b + 1) begin
        tcm_bm64_c[b*8 +: 8] = {8{tcm_wstrb_c[b]}};
      end
    end
    ics55_ecos_sram_512x64_m4
`ifndef SYNTHESIS
`ifndef ICS55_SRAM_STUB
        #(.Q_NO_TOG(0))
`endif
`endif
    u_dtcm_512x64 (
        .CLK  (clk_i),
        .CEB  (~tcm_ce_c),
        .GWEB (~tcm_we_c),
        .WEB  (~tcm_bm64_c),
        .A    (tcm_idx_c),
        .D    (tcm_wdata_c),
        .Q    (tcm_rdata_w),
        .MARE (1'b0),
        .MAR  (4'b1000)
    );
  end else if (TCM_EN && USE_IHP130_HARD_SRAM && (TCM_WORDS == 512)) begin : g_tcm_ihp130
    logic [63:0] tcm_bm64_c;
    always_comb begin : comb_tcm_ihp_bm
      for (int unsigned b = 0; b < 8; b = b + 1) begin
        tcm_bm64_c[b*8 +: 8] = {8{tcm_wstrb_c[b]}};
      end
    end
    RM_IHPSG13_1P_512x64_c2_bm_bist u_dtcm_512x64 (
        .A_CLK      (clk_i),
        .A_MEN      (tcm_ce_c),
        .A_WEN      (tcm_we_c),
        .A_REN      (tcm_ce_c && !tcm_we_c),
        .A_ADDR     (tcm_idx_c),
        .A_DIN      (tcm_wdata_c),
        .A_DLY      (1'b1),
        .A_DOUT     (tcm_rdata_w),
        .A_BM       (tcm_bm64_c),
        .A_BIST_EN  (1'b0),
        .A_BIST_CLK (1'b0),
        .A_BIST_MEN (1'b0),
        .A_BIST_WEN (1'b0),
        .A_BIST_REN (1'b0),
        .A_BIST_ADDR(9'd0),
        .A_BIST_DIN (64'd0),
        .A_BIST_BM  (64'd0)
    );
  end else if (TCM_EN) begin : g_tcm_beh
    logic [63:0] dtcm_mem_q [0:TCM_WORDS-1];
    logic [63:0] dtcm_rd_q;
    always_ff @(posedge clk_i) begin : ff_dtcm_beh
      if (tcm_ce_c) begin
        if (tcm_we_c) begin
          for (int unsigned b = 0; b < 8; b = b + 1) begin
            if (tcm_wstrb_c[b]) dtcm_mem_q[tcm_idx_c][b*8 +: 8] <= tcm_wdata_c[b*8 +: 8];
          end
        end else begin
          dtcm_rd_q <= dtcm_mem_q[tcm_idx_c];
        end
      end
    end
    assign tcm_rdata_w = dtcm_rd_q;
  end else begin : g_no_tcm
    assign tcm_rdata_w = 64'd0;
  end

  // =========================================================================
  // 10. CSR Read/Write Combinational Evaluator
  // =========================================================================
  logic [63:0] csr_rdata_c, csr_wdata_c;
  logic        csr_legal_c;

  always_comb begin : comb_csr_eval
    logic [63:0] op_v;
    csr_rdata_c = 64'd0;
    csr_legal_c = 1'b1;
    case (base_ctl_c.csr_addr)
      CSR_FFLAGS:    csr_rdata_c = {59'd0, fflags_q};
      CSR_FRM:       csr_rdata_c = {61'd0, frm_q};
      CSR_VSTART:    csr_rdata_c = {57'd0, vstart_q};
      CSR_VXSAT:     csr_rdata_c = {63'd0, vxsat_q};
      CSR_VXRM:      csr_rdata_c = {62'd0, vxrm_q};
      CSR_MSTATUS:   csr_rdata_c = mstatus_q;
      CSR_MISA:      csr_rdata_c = W1_MISA_VAL;
      CSR_MIE:       csr_rdata_c = mie_q;
      CSR_MTVEC:     csr_rdata_c = mtvec_q;
      CSR_MSCRATCH:  csr_rdata_c = mscratch_q;
      CSR_MEPC:      csr_rdata_c = mepc_q;
      CSR_MCAUSE:    csr_rdata_c = mcause_q;
      CSR_MTVAL:     csr_rdata_c = mtval_q;
      CSR_MIP:       csr_rdata_c = irq_mip64_w;
      CSR_MCYCLE,
      CSR_CYCLE:     csr_rdata_c = mcycle_q;
      CSR_MINSTRET,
      CSR_INSTRET:   csr_rdata_c = minstret_q;
      CSR_TIME:      csr_rdata_c = mtime_i;
      CSR_VL:        csr_rdata_c = {56'd0, vl_q};
      CSR_VTYPE:     csr_rdata_c = vtype_q;
      CSR_VLENB:     csr_rdata_c = 64'd16; // VLEN=128 -> 16 bytes
      CSR_MVENDORID: csr_rdata_c = 64'h0000_0000_4D53_5256;
      CSR_MARCHID:   csr_rdata_c = 64'h0000_0000_0000_0001;
      CSR_MIMPID:    csr_rdata_c = {32'd0, W1_PRODUCT_ID};
      CSR_MHARTID:   csr_rdata_c = 64'(HART_ID);
      default:       csr_legal_c = 1'b0;
    endcase

    op_v = base_ctl_c.csr_imm_form ? {59'd0, base_ctl_c.rs1} : rs1_val_c;
    case (base_ctl_c.csr_op)
      mosaic_pkg::CSR_RW: csr_wdata_c = op_v;
      mosaic_pkg::CSR_RS: csr_wdata_c = csr_rdata_c | op_v;
      mosaic_pkg::CSR_RC: csr_wdata_c = csr_rdata_c & ~op_v;
      default:            csr_wdata_c = csr_rdata_c;
    endcase
  end

  // =========================================================================
  // 11. Bus Master Drive & Main Control FSM
  // =========================================================================
  logic        dmem_we_q;
  logic [63:0] dmem_addr_q, dmem_wdata_q;
  logic [2:0]  dmem_size_q;
  logic [7:0]  dmem_wstrb_q;
  logic        dmem_signed_q;
  logic [4:0]  dmem_rd_q;
  logic        dmem_req_sent_q;

  logic [63:0] nano_saved_bytes_q;
  logic        nano_sent_q;

  assign imem_req_valid_o = (st_q == CORE_FETCH) && !wfi_halt_q && !admit_hold_i && !irq_valid_w;
  assign imem_req_addr_o  = pc_q;

  assign nano_guest_req_v_c = (st_q == CORE_WAIT_NANO) && !nano_sent_q;
  assign nano_guest_pc_c    = cur_pc_q;
  assign nano_guest_bytes_c = nano_saved_bytes_q;
  assign nano_emit_r_c      = (st_q == CORE_WAIT_NANO) && nano_sent_q;

  assign dmem_req_valid_o = (st_q == CORE_WAIT_DMEM) && !dmem_req_sent_q;
  assign dmem_req_we_o    = dmem_we_q;
  assign dmem_req_addr_o  = dmem_addr_q;
  assign dmem_req_size_o  = dmem_size_q;
  assign dmem_req_wstrb_o = dmem_wstrb_q;
  assign dmem_req_wdata_o = dmem_wdata_q;

  // DCLS / RVFI retire pulse registers
  logic        ret_valid_q;
  logic [63:0] ret_pc_q, ret_val_q;
  logic [4:0]  ret_rd_q;
  logic        ret_st_v_q;
  logic [63:0] ret_st_a_q, ret_st_d_q;
  logic [7:0]  ret_st_s_q;
  logic        ret_csr_we_q;
  logic [11:0] ret_csr_a_q;
  logic [63:0] ret_csr_v_q;
  logic        ret_trap_v_q;
  logic [5:0]  ret_trap_c_q;
  logic        ret_oob_q;

  assign ret_valid_o       = ret_valid_q;
  assign ret_pc_o          = ret_pc_q;
  assign ret_rd_o          = ret_rd_q;
  assign ret_val_o         = ret_val_q;
  assign ret_store_valid_o = ret_st_v_q;
  assign ret_store_addr_o  = ret_st_a_q;
  assign ret_store_data_o  = ret_st_d_q;
  assign ret_store_strb_o  = ret_st_s_q;
  assign ret_csr_we_o      = ret_csr_we_q;
  assign ret_csr_addr_o    = ret_csr_a_q;
  assign ret_csr_val_o     = ret_csr_v_q;
  assign ret_trap_valid_o  = ret_trap_v_q;
  assign ret_trap_cause_o  = ret_trap_c_q;
  assign ret_chimera_oob_o = ret_oob_q;

  always_ff @(posedge clk_i) begin : ff_w1_core
    if (!rst_ni) begin
      st_q                 <= CORE_FETCH;
      pc_q                 <= RESET_PC;
      cur_pc_q             <= RESET_PC;
      cur_ir_q             <= 32'h0000_0013;
      cur_fallthrough_pc_q <= RESET_PC + 64'd4;
      cur_is_rvc_q         <= 1'b0;
      cur_if_fault_q       <= 1'b0;
      cur_from_nano_q      <= 1'b0;
      cur_is_wasm_v128_q   <= 1'b0;
      wfi_halt_q           <= 1'b0;
      nano_saved_bytes_q   <= 64'd0;
      nano_sent_q          <= 1'b0;

      dmem_we_q            <= 1'b0;
      dmem_addr_q          <= 64'd0;
      dmem_wdata_q         <= 64'd0;
      dmem_size_q          <= 3'd0;
      dmem_wstrb_q         <= 8'd0;
      dmem_signed_q        <= 1'b0;
      dmem_rd_q            <= 5'd0;
      dmem_req_sent_q      <= 1'b0;

      for (int unsigned r = 0; r < 32; r = r + 1) begin
        regs_q[r] <= 64'd0;
      end
      mstatus_q            <= 64'h0000_0000_0000_1800; // MPP=M
      mie_q                <= 64'd0;
      mtvec_q              <= 64'd0;
      mscratch_q           <= 64'd0;
      mepc_q               <= 64'd0;
      mcause_q             <= 64'd0;
      mtval_q              <= 64'd0;
      mcycle_q             <= 64'd0;
      minstret_q           <= 64'd0;
      vtype_q              <= 64'h0000_0000_0000_0010; // SEW=32 default
      vl_q                 <= 8'd4;
      vstart_q             <= 7'd0;
      vxsat_q              <= 1'b0;
      vxrm_q               <= 2'd0;
      fflags_q             <= 5'd0;
      frm_q                <= 3'd0;
      vpu_fp64_trap_seen_q <= 1'b0;
      vpu_retire_cnt_q     <= 32'd0;

      ret_valid_q          <= 1'b0;
      ret_pc_q             <= 64'd0;
      ret_rd_q             <= 5'd0;
      ret_val_q            <= 64'd0;
      ret_st_v_q           <= 1'b0;
      ret_st_a_q           <= 64'd0;
      ret_st_d_q           <= 64'd0;
      ret_st_s_q           <= 8'd0;
      ret_csr_we_q         <= 1'b0;
      ret_csr_a_q          <= 12'd0;
      ret_csr_v_q          <= 64'd0;
      ret_trap_v_q         <= 1'b0;
      ret_trap_c_q         <= 6'd0;
      ret_oob_q            <= 1'b0;
    end else begin
      mcycle_q     <= mcycle_q + 64'd1;
      ret_valid_q  <= 1'b0;
      ret_st_v_q   <= 1'b0;
      ret_csr_we_q <= 1'b0;
      ret_trap_v_q <= 1'b0;
      ret_oob_q    <= chim_linmem_oob_o;

      // Wake from WFI on any enabled pending interrupt
      if (wfi_halt_q && ((irq_mip64_w & mie_q) != 64'd0)) begin
        wfi_halt_q <= 1'b0;
      end

      unique case (st_q)
        CORE_FETCH: begin
          if (irq_valid_w && !admit_hold_i) begin
            mepc_q       <= pc_q;
            mcause_q     <= irq_cause64_w;
            mtval_q      <= 64'd0;
            mstatus_q[7] <= mstatus_q[3];
            mstatus_q[3] <= 1'b0;
            pc_q         <= {mtvec_q[63:2], 2'b00};
            ret_trap_v_q <= 1'b1;
            ret_trap_c_q <= irq_cause64_w[5:0];
          end else if (imem_req_valid_o && imem_req_ready_i) begin
            cur_pc_q <= pc_q;
            st_q     <= CORE_WAIT_IMEM;
          end
        end

        CORE_WAIT_IMEM: begin
          if (imem_rsp_valid_i) begin
            cur_if_fault_q <= imem_rsp_fault_i;
            if (!chim_native_bypass_o && !imem_rsp_fault_i) begin
              // Guest mode -> hand 8-byte guest window to ultra-lean Chimera-Nano
              nano_saved_bytes_q <= imem_rsp_rdata_i;
              nano_sent_q        <= 1'b0;
              st_q               <= CORE_WAIT_NANO;
            end else begin
              // 0-cycle Native RV64IMCB bypass!
              cur_ir_q             <= imem_rsp_rdata_i[31:0];
              cur_is_rvc_q         <= (imem_rsp_rdata_i[1:0] != 2'b11);
              cur_fallthrough_pc_q <= cur_pc_q + ((imem_rsp_rdata_i[1:0] != 2'b11) ? 64'd2 : 64'd4);
              cur_from_nano_q      <= 1'b0;
              cur_is_wasm_v128_q   <= 1'b0;
              st_q                 <= CORE_EXEC;
            end
          end
        end

        CORE_WAIT_NANO: begin
          if (!nano_sent_q) begin
            if (nano_guest_req_r_w) begin
              nano_sent_q <= 1'b1;
            end
          end else if (nano_trap_v_w) begin
            // Guest trap from Chimera-Nano (unknown op / C-Stack OVF/UDF / inactive pack)
            mepc_q       <= cur_pc_q;
            mcause_q     <= {56'd0, nano_trap_cause_w};
            mtval_q      <= nano_trap_pc_w;
            mstatus_q[7] <= mstatus_q[3];
            mstatus_q[3] <= 1'b0;
            pc_q         <= {mtvec_q[63:2], 2'b00};
            ret_trap_v_q <= 1'b1;
            ret_trap_c_q <= nano_trap_cause_w[5:0];
            st_q         <= CORE_FETCH;
          end else if (nano_emit_v_w) begin
            if (nano_emit_cnt_w == 2'd0) begin
              // Pure hardware C-Stack control op (loop/block/br/br_if/end) or guest NOP!
              pc_q         <= nano_emit_next_gpc_w;
              minstret_q   <= minstret_q + 64'd1;
              ret_valid_q  <= 1'b1;
              ret_pc_q     <= cur_pc_q;
              ret_rd_q     <= 5'd0;
              ret_val_q    <= nano_emit_next_gpc_w;
              st_q         <= CORE_FETCH;
            end else begin
              cur_ir_q             <= nano_emit_bits_w;
              cur_is_rvc_q         <= 1'b0;
              cur_fallthrough_pc_q <= nano_emit_next_gpc_w;
              cur_from_nano_q      <= 1'b1;
              cur_is_wasm_v128_q   <= nano_emit_is_v128_w;
              st_q                 <= CORE_EXEC;
            end
          end
        end

        CORE_EXEC: begin
          if (cur_if_fault_q) begin
            mepc_q       <= cur_pc_q;
            mcause_q     <= mosaic_pkg::EXC_INSN_ACCESS;
            mtval_q      <= cur_pc_q;
            mstatus_q[7] <= mstatus_q[3];
            mstatus_q[3] <= 1'b0;
            pc_q         <= {mtvec_q[63:2], 2'b00};
            ret_trap_v_q <= 1'b1;
            ret_trap_c_q <= mosaic_pkg::EXC_INSN_ACCESS[5:0];
            st_q         <= CORE_FETCH;
          end else if (cur_ir_q == INSN_WFI) begin
            wfi_halt_q  <= 1'b1;
            pc_q        <= cur_fallthrough_pc_q;
            minstret_q  <= minstret_q + 64'd1;
            ret_valid_q <= 1'b1;
            ret_pc_q    <= cur_pc_q;
            st_q        <= CORE_FETCH;
          end else if (b_legal_c) begin
            // RV64B Zba/Zbb/Zbs single-cycle execution on canonical mosaic_alu
            if (rd_idx_c != 5'd0) regs_q[rd_idx_c] <= alu_res_w;
            pc_q        <= cur_fallthrough_pc_q;
            minstret_q  <= minstret_q + 64'd1;
            ret_valid_q <= 1'b1;
            ret_pc_q    <= cur_pc_q;
            ret_rd_q    <= rd_idx_c;
            ret_val_q   <= (rd_idx_c != 5'd0) ? alu_res_w : 64'd0;
            st_q        <= CORE_FETCH;
          end else if (vec_is_vset_c) begin
            vtype_q  <= vset_new_vtype_c;
            vl_q     <= vset_new_vl_c;
            vstart_q <= 7'd0;
            if (rd_idx_c != 5'd0) regs_q[rd_idx_c] <= {56'd0, vset_new_vl_c};
            pc_q        <= cur_fallthrough_pc_q;
            minstret_q  <= minstret_q + 64'd1;
            ret_valid_q <= 1'b1;
            ret_pc_q    <= cur_pc_q;
            ret_rd_q    <= rd_idx_c;
            ret_val_q   <= {56'd0, vset_new_vl_c};
            st_q        <= CORE_FETCH;
          end else if (vec_is_op_c) begin
            if (vpu_req_r_w) begin
              st_q <= CORE_WAIT_VPU;
            end
          end else if (!base_ctl_c.valid) begin
            mepc_q       <= cur_pc_q;
            mcause_q     <= mosaic_pkg::EXC_ILLEGAL_INSN;
            mtval_q      <= cur_is_rvc_q ? {48'd0, cur_ir_q[15:0]} : {32'd0, cur_ir_q};
            mstatus_q[7] <= mstatus_q[3];
            mstatus_q[3] <= 1'b0;
            pc_q         <= {mtvec_q[63:2], 2'b00};
            ret_trap_v_q <= 1'b1;
            ret_trap_c_q <= mosaic_pkg::EXC_ILLEGAL_INSN[5:0];
            st_q         <= CORE_FETCH;
          end else if (base_ctl_c.is_ecall) begin
            mepc_q       <= cur_pc_q;
            mcause_q     <= mosaic_pkg::EXC_ECALL_M;
            mtval_q      <= 64'd0;
            mstatus_q[7] <= mstatus_q[3];
            mstatus_q[3] <= 1'b0;
            pc_q         <= {mtvec_q[63:2], 2'b00};
            ret_trap_v_q <= 1'b1;
            ret_trap_c_q <= mosaic_pkg::EXC_ECALL_M[5:0];
            st_q         <= CORE_FETCH;
          end else if (base_ctl_c.is_ebreak) begin
            mepc_q       <= cur_pc_q;
            mcause_q     <= mosaic_pkg::EXC_BREAKPOINT;
            mtval_q      <= cur_pc_q;
            mstatus_q[7] <= mstatus_q[3];
            mstatus_q[3] <= 1'b0;
            pc_q         <= {mtvec_q[63:2], 2'b00};
            ret_trap_v_q <= 1'b1;
            ret_trap_c_q <= mosaic_pkg::EXC_BREAKPOINT[5:0];
            st_q         <= CORE_FETCH;
          end else if (base_ctl_c.is_mret) begin
            mstatus_q[3] <= mstatus_q[7];
            mstatus_q[7] <= 1'b1;
            pc_q         <= mepc_q;
            minstret_q   <= minstret_q + 64'd1;
            ret_valid_q  <= 1'b1;
            ret_pc_q     <= cur_pc_q;
            st_q         <= CORE_FETCH;
          end else if (base_ctl_c.is_muldiv) begin
            if (md_req_r_w) begin
              st_q <= CORE_WAIT_MD;
            end
          end else if (base_ctl_c.mem_kind != mosaic_pkg::MEM_NONE) begin
            dmem_we_q       <= (base_ctl_c.mem_kind == mosaic_pkg::MEM_STORE);
            dmem_addr_q     <= eff_addr_c;
            dmem_size_q     <= base_ctl_c.mem_size;
            dmem_wstrb_q    <= size_to_wstrb(base_ctl_c.mem_size, eff_addr_c[2:0]);
            dmem_wdata_q    <= rs2_val_c << {eff_addr_c[2:0], 3'b000};
            dmem_signed_q   <= base_ctl_c.mem_signed;
            dmem_rd_q       <= rd_idx_c;
            dmem_req_sent_q <= 1'b0;
            if (tcm_hit_c) begin
              if (base_ctl_c.mem_kind == mosaic_pkg::MEM_STORE) begin
                // 1-cycle local D-TCM store completed on this edge
                pc_q        <= cur_fallthrough_pc_q;
                minstret_q  <= minstret_q + 64'd1;
                ret_valid_q <= 1'b1;
                ret_pc_q    <= cur_pc_q;
                ret_st_v_q  <= 1'b1;
                ret_st_a_q  <= eff_addr_c;
                ret_st_d_q  <= rs2_val_c;
                ret_st_s_q  <= size_to_wstrb(base_ctl_c.mem_size, eff_addr_c[2:0]);
                st_q        <= CORE_FETCH;
              end else begin
                st_q <= CORE_TCM_RD;
              end
            end else begin
              st_q <= CORE_WAIT_DMEM;
            end
          end else if (base_ctl_c.csr_reads || base_ctl_c.csr_writes) begin
            if (!csr_legal_c) begin
              mepc_q       <= cur_pc_q;
              mcause_q     <= mosaic_pkg::EXC_ILLEGAL_INSN;
              mtval_q      <= {32'd0, cur_ir_q};
              mstatus_q[7] <= mstatus_q[3];
              mstatus_q[3] <= 1'b0;
              pc_q         <= {mtvec_q[63:2], 2'b00};
              ret_trap_v_q <= 1'b1;
              ret_trap_c_q <= mosaic_pkg::EXC_ILLEGAL_INSN[5:0];
            end else begin
              if (base_ctl_c.reg_write && (rd_idx_c != 5'd0)) begin
                regs_q[rd_idx_c] <= csr_rdata_c;
              end
              if (base_ctl_c.csr_writes) begin
                ret_csr_we_q <= 1'b1;
                ret_csr_a_q  <= base_ctl_c.csr_addr;
                ret_csr_v_q  <= csr_wdata_c;
                case (base_ctl_c.csr_addr)
                  CSR_FFLAGS:   fflags_q   <= csr_wdata_c[4:0];
                  CSR_FRM:      frm_q      <= csr_wdata_c[2:0];
                  CSR_VSTART:   vstart_q   <= csr_wdata_c[6:0];
                  CSR_VXSAT:    vxsat_q    <= csr_wdata_c[0];
                  CSR_VXRM:     vxrm_q     <= csr_wdata_c[1:0];
                  CSR_MSTATUS:  mstatus_q  <= csr_wdata_c;
                  CSR_MIE:      mie_q      <= csr_wdata_c;
                  CSR_MTVEC:    mtvec_q    <= csr_wdata_c;
                  CSR_MSCRATCH: mscratch_q <= csr_wdata_c;
                  CSR_MEPC:     mepc_q     <= csr_wdata_c;
                  CSR_MCAUSE:   mcause_q   <= csr_wdata_c;
                  CSR_MTVAL:    mtval_q    <= csr_wdata_c;
                  default: ;
                endcase
              end
              pc_q        <= cur_fallthrough_pc_q;
              minstret_q  <= minstret_q + 64'd1;
              ret_valid_q <= 1'b1;
              ret_pc_q    <= cur_pc_q;
              ret_rd_q    <= base_ctl_c.reg_write ? rd_idx_c : 5'd0;
              ret_val_q   <= base_ctl_c.reg_write ? csr_rdata_c : 64'd0;
            end
            st_q <= CORE_FETCH;
          end else begin
            // Single-cycle ALU, Branch, JAL/JALR, FENCE/FENCE.I
            logic [63:0] wb_val_v;
            wb_val_v = base_ctl_c.writes_link ? btgt_link_w : alu_res_w;
            if (base_ctl_c.reg_write && (rd_idx_c != 5'd0)) begin
              regs_q[rd_idx_c] <= wb_val_v;
            end
            pc_q        <= next_pc_c;
            minstret_q  <= minstret_q + 64'd1;
            ret_valid_q <= 1'b1;
            ret_pc_q    <= cur_pc_q;
            ret_rd_q    <= base_ctl_c.reg_write ? rd_idx_c : 5'd0;
            ret_val_q   <= (base_ctl_c.reg_write && (rd_idx_c != 5'd0)) ? wb_val_v : 64'd0;
            st_q        <= CORE_FETCH;
          end
        end

        CORE_WAIT_MD: begin
          if (md_res_v_w) begin
            if (base_ctl_c.reg_write && (rd_idx_c != 5'd0)) begin
              regs_q[rd_idx_c] <= md_res_data_w;
            end
            pc_q        <= cur_fallthrough_pc_q;
            minstret_q  <= minstret_q + 64'd1;
            ret_valid_q <= 1'b1;
            ret_pc_q    <= cur_pc_q;
            ret_rd_q    <= rd_idx_c;
            ret_val_q   <= md_res_data_w;
            st_q        <= CORE_FETCH;
          end
        end

        CORE_WAIT_VPU: begin
          if (vpu_rsp_v_w) begin
            if (vpu_rsp_ill_w || vpu_fp64_trap_w) begin
              if (vpu_fp64_trap_w) vpu_fp64_trap_seen_q <= 1'b1;
              mepc_q       <= cur_pc_q;
              mcause_q     <= mosaic_pkg::EXC_ILLEGAL_INSN;
              mtval_q      <= {32'd0, cur_ir_q};
              mstatus_q[7] <= mstatus_q[3];
              mstatus_q[3] <= 1'b0;
              pc_q         <= {mtvec_q[63:2], 2'b00};
              ret_trap_v_q <= 1'b1;
              ret_trap_c_q <= mosaic_pkg::EXC_ILLEGAL_INSN[5:0];
            end else begin
              fflags_q         <= fflags_q | vpu_rsp_fflags_w;
              vxsat_q          <= vxsat_q  | vpu_rsp_vxsat_w;
              vstart_q         <= 7'd0;
              vpu_retire_cnt_q <= vpu_retire_cnt_q + 32'd1;
              pc_q             <= cur_fallthrough_pc_q;
              minstret_q       <= minstret_q + 64'd1;
              ret_valid_q      <= 1'b1;
              ret_pc_q         <= cur_pc_q;
            end
            st_q <= CORE_FETCH;
          end
        end

        CORE_TCM_RD: begin
          logic [63:0] shifted_v, ext_v;
          shifted_v = tcm_rdata_w >> {dmem_addr_q[2:0], 3'b000};
          ext_v     = load_extend(shifted_v, dmem_size_q, dmem_signed_q);
          if (dmem_rd_q != 5'd0) regs_q[dmem_rd_q] <= ext_v;
          pc_q        <= cur_fallthrough_pc_q;
          minstret_q  <= minstret_q + 64'd1;
          ret_valid_q <= 1'b1;
          ret_pc_q    <= cur_pc_q;
          ret_rd_q    <= dmem_rd_q;
          ret_val_q   <= (dmem_rd_q != 5'd0) ? ext_v : 64'd0;
          st_q        <= CORE_FETCH;
        end

        CORE_WAIT_DMEM: begin
          if (!dmem_req_sent_q) begin
            if (dmem_req_ready_i) begin
              dmem_req_sent_q <= 1'b1;
            end
          end else if (dmem_rsp_valid_i) begin
            if (dmem_rsp_fault_i) begin
              mepc_q       <= cur_pc_q;
              mcause_q     <= dmem_we_q ? mosaic_pkg::EXC_STORE_ACCESS : mosaic_pkg::EXC_LOAD_ACCESS;
              mtval_q      <= dmem_addr_q;
              mstatus_q[7] <= mstatus_q[3];
              mstatus_q[3] <= 1'b0;
              pc_q         <= {mtvec_q[63:2], 2'b00};
              ret_trap_v_q <= 1'b1;
              ret_trap_c_q <= dmem_we_q ? mosaic_pkg::EXC_STORE_ACCESS[5:0] : mosaic_pkg::EXC_LOAD_ACCESS[5:0];
            end else if (dmem_we_q) begin
              pc_q        <= cur_fallthrough_pc_q;
              minstret_q  <= minstret_q + 64'd1;
              ret_valid_q <= 1'b1;
              ret_pc_q    <= cur_pc_q;
              ret_st_v_q  <= 1'b1;
              ret_st_a_q  <= dmem_addr_q;
              ret_st_d_q  <= dmem_wdata_q >> {dmem_addr_q[2:0], 3'b000};
              ret_st_s_q  <= dmem_wstrb_q;
            end else begin
              logic [63:0] shifted_v, ext_v;
              shifted_v = dmem_rsp_rdata_i >> {dmem_addr_q[2:0], 3'b000};
              ext_v     = load_extend(shifted_v, dmem_size_q, dmem_signed_q);
              if (dmem_rd_q != 5'd0) regs_q[dmem_rd_q] <= ext_v;
              pc_q        <= cur_fallthrough_pc_q;
              minstret_q  <= minstret_q + 64'd1;
              ret_valid_q <= 1'b1;
              ret_pc_q    <= cur_pc_q;
              ret_rd_q    <= dmem_rd_q;
              ret_val_q   <= (dmem_rd_q != 5'd0) ? ext_v : 64'd0;
            end
            st_q <= CORE_FETCH;
          end
        end

        default: begin
          st_q <= CORE_FETCH;
        end
      endcase
    end
  end

  // Narrow unused-signal sink for parameterized configurations
  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_ok_w = &{1'b0,
      b_rs2_c, cur_from_nano_q, cur_is_wasm_v128_q, wfi_halted_w,
      vec_is_fp_c, vec_fp_fmt_c, vec_op_c, vec_mask_en_c,
      vec_vd_c, vec_vs1_c, vec_vs2_c, vpu_req_v_c, vpu_rsp_r_c, vec_scalar_op_c,
      tcm_ce_c, tcm_we_c, tcm_idx_c, tcm_wdata_c, tcm_wstrb_c,
      nano_emit_gpc_w, nano_emit_glen_w, nano_emit_is_cs_w, nano_emit_cs_taken_w,
      nano_emit_is_mem_w, nano_emit_msz_w, nano_emit_uoc_hit_w,
      nano_cs_top_pc_w, nano_cs_top_meta_w, nano_linmem_host_w,
      nano_pack_hash_w, nano_crc_live_w, nano_wr_cnt_w,
      nano_uoc_hits_w, nano_uoc_misses_w,
      vrf_ext_wr_en_i, vrf_ext_wr_addr_i, vrf_ext_wr_data_i,
      vrf_ext_rd_en_i, vrf_ext_rd_addr_i,
      ext_vpu_req_ready_i, ext_vpu_rsp_valid_i, ext_vpu_rsp_illegal_i,
      ext_vpu_fp64_trap_i, ext_vpu_rsp_fflags_i, ext_vpu_rsp_vxsat_i};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
`endif // W1_CHIMERA_MCU_TOP_SV_
