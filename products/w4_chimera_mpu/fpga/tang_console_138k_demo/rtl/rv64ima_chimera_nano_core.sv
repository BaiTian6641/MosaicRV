// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// rv64ima_chimera_nano_core.sv -- Compact High-Fmax RV64IMA + Zicsr Core with
// Tightly-Coupled Unmodified Canonical `Chimera-Nano` Frontend
// (`rtl/core/mosaic_chimera_nano_mcu_fe.sv`).
//
// Canonical MosaicRV RTL Modules Reused Directly (100% Unmodified):
//   * rtl/core/mosaic_pkg.sv
//   * rtl/core/mosaic_decoder.sv           (RV64IM + Zicsr base decode)
//   * rtl/core/mosaic_alu.sv               (Scalar integer ALU)
//   * rtl/core/mosaic_branch_cmp.sv        (Signed/unsigned branch compare)
//   * rtl/core/mosaic_branch_target.sv     (Jump/branch target & link PC)
//   * rtl/core/mosaic_muldiv.sv            (3-stage Booth-CSA MUL + restoring DIV)
//   * rtl/core/mosaic_amo_alu.sv           (RV64A atomic RMW datapath)
//   * rtl/core/mosaic_chimera_nano_mcu_fe.sv (R16 CRC-32C + 16x48b C-Stack +
//                                             66-bit I08 guard + 64-entry UOC +
//                                             root mosaic_icg 0-cycle bypass)
//   * rtl/common/mosaic_icg.sv
//
// Key Capabilities:
//   * Full RV64IMA + Zicsr Machine-mode ISA (MISA = 0x8000_0000_0000_1101)
//     with LR.W/SC.W/LR.D/SC.D reservation register and all 9 AMO*.W/D ops.
//   * Hardware Container Preemption & Context Switch:
//       - MTIME (`irq_mtip_i`) / External (`irq_meip_i`) interrupts preempt an
//         executing guest container at an exact guest instruction boundary,
//         saving `mode_key` -> `saved_mode_key`, clearing `mode_key` -> 0
//         (instant native RV64IMA ISR), preserving C-Stack/O-Stack/Locals, and
//         atomically resuming guest execution on `mret`!
//   * Hardware `I16` Cycle Watchdog Timer (WDT) (`CSR_CHIM_WDT_QUOTA`):
//       - Deterministically preempts infinite-loop / DoS containers with
//         `mcause = 26` (`EXC_CHIM_WDT`) and returns control to RTOS.
//   * Strictly ISA-Agnostic (`R01 == 0`):
//       - ZERO hardcoded external guest opcodes in RTL. All guest bytecode
//         mappings are loaded dynamically via R16 Castagnoli CRC-32C verified
//         LUT/TPL packs into `mosaic_chimera_nano_mcu_fe`.
//       - Generic `custom-0` (`7'b0001011`) stack-machine host micro-ops
//         (operand stack, locals, VLQ/LEB128 decoder, I08-guarded memory op,
//         guest return, forward control-flow table) reuse canonical `mosaic_alu`
//         and `mosaic_muldiv`.
//   * 16-byte sliding fetch buffer (2x64b) delivering 0-wait sequential native
//     and unaligned guest bytecode windows.
//
// Zero $dlatch, zero $div/$mod, Verilator -Wall and Yosys GW5A clean.
// ============================================================================

`ifndef RV64IMA_CHIMERA_NANO_CORE_SV_
`define RV64IMA_CHIMERA_NANO_CORE_SV_

`default_nettype none

module rv64ima_chimera_nano_core #(
    parameter logic [63:0] RESET_PC          = 64'h0000_0000_8000_0000,
    parameter int unsigned NANO_UOC_ENTRIES  = 0,
    parameter bit          BSRAM_UOC_EN      = 1'b1,
    parameter int unsigned BSRAM_UOC_ENTRIES = 512,
    parameter bit          PIPE_MUL_EN       = 1'b1,
    parameter bit          ICG_EN            = 1'b1
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // 64-bit Wishbone B4 Pipelined Master
    output logic        wb_cyc_o,
    output logic        wb_stb_o,
    output logic        wb_we_o,
    output logic [63:0] wb_adr_o,
    output logic [63:0] wb_dat_o,
    output logic [7:0]  wb_sel_o,
    input  logic        wb_stall_i,
    input  logic        wb_ack_i,
    input  logic        wb_err_i,
    input  logic [63:0] wb_dat_i,

    // Interrupts & Wall-Clock Time
    input  logic        irq_msip_i,
    input  logic        irq_mtip_i,
    input  logic        irq_meip_i,
    input  logic [63:0] mtime_i,

    // Observability / LEDs / Telemetry Sideband
    output logic        chim_guest_active_o,
    output logic        chim_native_bypass_o,
    output logic        chim_warm_clk_en_o,
    output logic [2:0]  chim_pack_state_o,
    output logic [31:0] chim_oob_traps_o,
    output logic [31:0] chim_cstack_ops_o,
    output logic [63:0] arch_pc_o,
    output logic [63:0] mcycle_o,
    output logic [63:0] minstret_o
);

  // =========================================================================
  // 1. Constants, CSR Addresses, and Exception Codes
  // =========================================================================
  // MISA = RV64 (2<<62) | M(12) | I(8) | A(0) = 0x8000_0000_0000_1101
  localparam logic [63:0] MISA_VAL       = 64'h8000_0000_0000_1101;
  localparam logic [63:0] MSTATUS_RESET  = 64'h0000_0000_0000_1800; // MPP = M(3)
  localparam logic [6:0]  OP_CUSTOM0     = 7'b000_1011;
  localparam logic [31:0] INSN_WFI       = 32'h1050_0073;

  // Standard M-mode CSRs
  localparam logic [11:0] CSR_MSTATUS    = 12'h300;
  localparam logic [11:0] CSR_MISA       = 12'h301;
  localparam logic [11:0] CSR_MIE        = 12'h304;
  localparam logic [11:0] CSR_MTVEC      = 12'h305;
  localparam logic [11:0] CSR_MSCRATCH   = 12'h340;
  localparam logic [11:0] CSR_MEPC       = 12'h341;
  localparam logic [11:0] CSR_MCAUSE     = 12'h342;
  localparam logic [11:0] CSR_MTVAL      = 12'h343;
  localparam logic [11:0] CSR_MIP        = 12'h344;
  localparam logic [11:0] CSR_MCYCLE     = 12'hB00;
  localparam logic [11:0] CSR_MINSTRET   = 12'hB02;
  localparam logic [11:0] CSR_CYCLE      = 12'hC00;
  localparam logic [11:0] CSR_TIME       = 12'hC01;
  localparam logic [11:0] CSR_INSTRET    = 12'hC02;
  localparam logic [11:0] CSR_MVENDORID  = 12'hF11;
  localparam logic [11:0] CSR_MARCHID    = 12'hF12;
  localparam logic [11:0] CSR_MIMPID     = 12'hF13;
  localparam logic [11:0] CSR_MHARTID    = 12'hF14;

  // Custom M-mode Chimera-Nano Container Supervisor CSRs (0x7C0..0x7CF)
  localparam logic [11:0] CSR_CHIM_MODE        = 12'h7C0;
  localparam logic [11:0] CSR_CHIM_XCMD        = 12'h7C1;
  localparam logic [11:0] CSR_CHIM_CFG_ADDR    = 12'h7C2;
  localparam logic [11:0] CSR_CHIM_CFG_DATA    = 12'h7C3;
  localparam logic [11:0] CSR_CHIM_LINMEM_BASE = 12'h7C4;
  localparam logic [11:0] CSR_CHIM_LINMEM_LIM  = 12'h7C5;
  localparam logic [11:0] CSR_CHIM_WDT_QUOTA   = 12'h7C6;
  localparam logic [11:0] CSR_CHIM_STATUS      = 12'h7C7;
  localparam logic [11:0] CSR_CHIM_LOCAL_IDX   = 12'h7C8;
  localparam logic [11:0] CSR_CHIM_LOCAL_DATA  = 12'h7C9;
  localparam logic [11:0] CSR_CHIM_TRAP_INFO   = 12'h7CA;
  localparam logic [11:0] CSR_CHIM_CRC_LIVE    = 12'h7CB;
  localparam logic [11:0] CSR_CHIM_GUEST_CNT   = 12'h7CC;
  localparam logic [11:0] CSR_CHIM_PMU_UOC     = 12'h7CD;
  localparam logic [11:0] CSR_CHIM_PMU_SEC     = 12'h7CE;
  localparam logic [11:0] CSR_CHIM_CF_TBL      = 12'h7CF;

  // Chimera custom exception causes (M-mode sync causes 20..27)
  localparam logic [63:0] EXC_CHIM_OOB         = 64'd20;
  localparam logic [63:0] EXC_CHIM_WDT         = 64'd26;
  localparam logic [63:0] EXC_CHIM_GUEST_RET   = 64'd27;

  // Interrupt causes (bit 63 = 1)
  localparam logic [63:0] IRQ_CAUSE_MSI        = 64'h8000_0000_0000_0003;
  localparam logic [63:0] IRQ_CAUSE_MTI        = 64'h8000_0000_0000_0007;
  localparam logic [63:0] IRQ_CAUSE_MEI        = 64'h8000_0000_0000_000B;

  logic rst_n_c;
  assign rst_n_c = !rst_i;

  // =========================================================================
  // 2. Helper Functions (Load Extend, Write Strobe, VLQ/LEB128 Decoder)
  // =========================================================================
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

  function automatic logic [63:0] load_extend(
      input logic [63:0] raw,
      input logic [2:0]  sz,
      input logic        is_signed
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

  // Generic 1..5 byte LEB128 decoder (purely combinational, 0 latches)
  // Returns {len[3:0], val64[63:0]} = 68 bits
  function automatic logic [67:0] decode_leb128(
      input logic [38:0] b5,
      input logic        is_signed,
      input logic        is_64b
  );
    logic [7:0]  b0, b1, b2, b3;
    logic [6:0]  b4;
    logic [3:0]  nbytes;
    logic [63:0] raw_v;
    logic [31:0] v32;
    logic [63:0] out_v;

    b0 = b5[7:0];
    b1 = b5[15:8];
    b2 = b5[23:16];
    b3 = b5[31:24];
    b4 = b5[38:32];

    if (!b0[7]) begin
      nbytes = 4'd1;
      raw_v  = is_signed ? {{57{b0[6]}}, b0[6:0]} : {57'd0, b0[6:0]};
    end else if (!b1[7]) begin
      nbytes = 4'd2;
      raw_v  = is_signed ? {{50{b1[6]}}, b1[6:0], b0[6:0]} : {50'd0, b1[6:0], b0[6:0]};
    end else if (!b2[7]) begin
      nbytes = 4'd3;
      raw_v  = is_signed ? {{43{b2[6]}}, b2[6:0], b1[6:0], b0[6:0]}
                         : {43'd0, b2[6:0], b1[6:0], b0[6:0]};
    end else if (!b3[7]) begin
      nbytes = 4'd4;
      raw_v  = is_signed ? {{36{b3[6]}}, b3[6:0], b2[6:0], b1[6:0], b0[6:0]}
                         : {36'd0, b3[6:0], b2[6:0], b1[6:0], b0[6:0]};
    end else begin
      nbytes = 4'd5;
      raw_v  = is_signed ? {{29{b4[6]}}, b4[6:0], b3[6:0], b2[6:0], b1[6:0], b0[6:0]}
                         : {29'd0, b4[6:0], b3[6:0], b2[6:0], b1[6:0], b0[6:0]};
    end

    v32   = raw_v[31:0];
    out_v = is_64b ? raw_v : {32'd0, v32};
    decode_leb128 = {nbytes, out_v};
  endfunction

  // =========================================================================
  // 3. Architectural State & Core FSM
  // =========================================================================
  typedef enum logic [3:0] {
    ST_FETCH        = 4'd0,
    ST_IFETCH_WB0   = 4'd1,
    ST_IFETCH_WB1   = 4'd2,
    ST_WAIT_NANO    = 4'd3,
    ST_EXEC         = 4'd4,
    ST_WAIT_MD      = 4'd5,
    ST_DMEM_WB      = 4'd6,
    ST_AMO_RD_WB    = 4'd7,
    ST_AMO_WR_WB    = 4'd8,
    ST_GPIPE        = 4'd9,
    ST_OST_REFILL   = 4'd10,
    ST_AMO_CALC     = 4'd11
  } core_st_e;

  core_st_e    st_q;
  logic [63:0] pc_q;
  logic [63:0] cur_pc_q;
  logic [31:0] cur_ir_q;
  logic [31:0] emit_w1_q;
  logic        emit_has_w1_q;
  logic [63:0] cur_next_pc_q;
  logic [3:0]  cur_glen_q;
  logic        cur_from_nano_q;
  logic        cur_nano_is_mem_q;
  logic [3:0]  cur_nano_msz_q;
  logic        wfi_halt_q;

  // Overlapped Guest BSRAM-UOC Pipeline State (Stage 2 = uoc_rd + g2_pc_q, Stage 3 = cur_*)
  logic        g2_valid_q;
  logic [63:0] g2_pc_q;
  logic        g3_valid_q;
  logic [63:0] g3_aux_q;
  logic        uoc_skip_q;
  logic [7:0]  prev_decode_epoch_q;
  logic [31:0] bsram_uoc_hits_q;

  // 16-byte sliding instruction fetch buffer (2 x 64-bit aligned words)
  logic        ibuf_valid_q;
  logic [63:0] ibuf_base_q;
  logic [63:0] ibuf_base_p8_q;
  logic [63:0] ibuf_lo_q;
  logic [63:0] ibuf_hi_q;
  logic        ibuf_need_hi_q;
  logic [63:0] guest_bytes_q;

  // RV64IMA Integer Register File (2 x 32 x 64b SDP BSRAM copies -> 4 GW5A BSRAMs)
  (* ram_style = "block" *) logic [63:0] regs_rs1_mem [0:31];
  (* ram_style = "block" *) logic [63:0] regs_rs2_mem [0:31];
  logic        rf_we_c;
  logic [4:0]  rf_waddr_c;
  logic [63:0] rf_wdata_c;
  logic        rf_re_c;
  logic [4:0]  rf_r1_addr_c, rf_r2_addr_c;
  logic [63:0] rf_rd1_q, rf_rd2_q;
  logic        rf_byp1_q, rf_byp2_q;
  logic [63:0] rf_byp_data_q;

  // RV64A LR/SC Reservation Register
  logic        rsv_valid_q;
  logic [60:0] rsv_addr_q;

  // M-Mode CSRs
  logic [63:0] mstatus_q, mie_q, mtvec_q, mscratch_q, mepc_q, mcause_q, mtval_q;
  logic [63:0] mcycle_q, minstret_q;

  // Chimera-Nano Container Supervisor CSRs & Generic Stack Engine State
  logic [7:0]  chim_mode_key_q;
  logic [7:0]  chim_saved_mode_q;
  logic [7:0]  chim_cond_pop_op_q;
  logic [1:0]  chim_cfg_lock_q;
  logic [1:0]  chim_cfg_op_q;
  logic [7:0]  chim_cfg_idx_q;
  logic [63:0] chim_linmem_base_q;
  logic [63:0] chim_linmem_lim_q;
  logic [31:0] chim_wdt_cnt_q;
  logic [5:0]  chim_local_idx_q;
  logic [63:0] chim_guest_cnt_q;

  // Registered 1-cycle command pulses to Chimera-Nano (100% glitch-free for mosaic_icg!)
  logic        chim_xcmd_v_q;
  logic [2:0]  chim_xcmd_op_q;
  logic [63:0] chim_xcmd_arg_q;
  logic        chim_cfg_v_q;
  logic [63:0] chim_cfg_data_q;
  logic        chim_cstack_flush_q;

  // Latched XCMD / Trap observability
  logic        chim_xcmd_ok_lat_q;
  logic        chim_xcmd_rej_lat_q;
  logic [7:0]  chim_xcmd_fault_lat_q;
  logic [7:0]  chim_last_trap_q;
  logic        chim_guest_ret_seen_q;
  logic        chim_oob_trap_seen_q;
  logic        chim_wdt_trap_seen_q;

  // Generic Stack Machine: 3-Deep FF Top-of-Stack Cache (`tos0..2_q`) + 1 x 32x64b SDP BSRAM Backing Store
  (* ram_style = "block" *) logic [63:0] ostack_mem [0:31];
  logic        ost_we_c;
  logic [4:0]  ost_waddr_c;
  logic [63:0] ost_wdata_c;
  logic        ost_re_c;
  logic [4:0]  ost_raddr_c;
  logic [63:0] ost_rd_q;
  logic [63:0] tos0_q, tos1_q, tos2_q, ost_spill_q;
  logic        ost_below_from_spill_q;
  logic [63:0] ost_below_c;
  logic [5:0]  osp_q;
  logic [1:0]  dmem_ost_fix_q;

  assign ost_below_c = ost_below_from_spill_q ? ost_spill_q : ost_rd_q;

  (* ram_style = "block" *) logic [63:0] wlocals_mem [0:31];
  logic        wloc_we_c;
  logic [4:0]  wloc_waddr_c;
  logic [63:0] wloc_wdata_c;
  logic        wloc_re_c;
  logic [4:0]  wloc_raddr_c;
  logic [63:0] wloc_rd_q;
  logic        wloc_byp_v_q;
  logic [63:0] wloc_byp_data_q;
  logic [63:0] wloc_val_c;
  assign wloc_val_c = wloc_byp_v_q ? wloc_byp_data_q : wloc_rd_q;

  // Generic 16-entry Forward Control-Flow Target Table (ISA-agnostic)
  logic [15:0] cf_valid_q;
  logic [23:0] cf_match_q [0:15];
  logic [23:0] cf_tgt_q   [0:15];

  // Wishbone transaction staging registers
  logic        wb_sent_q;
  logic        dmem_we_q;
  logic [63:0] dmem_adr_q;
  logic [63:0] dmem_wdat_q;
  logic [7:0]  dmem_sel_q;
  logic [2:0]  dmem_size_q;
  logic        dmem_signed_q;
  logic [4:0]  dmem_rd_q;
  logic        dmem_to_ostack_q;
  logic        dmem_is_lr_q;
  logic        dmem_is_sc_q;
  mosaic_pkg::amo_op_e amo_op_q;
  logic [63:0] amo_operand_q;
  logic [63:0] amo_old_win_q;

  // =========================================================================
  // 4. Unmodified Canonical `mosaic_chimera_nano_mcu_fe` Instance
  // =========================================================================
  logic        nano_native_bypass_w;
  logic        nano_warm_clk_en_w;
  logic        nano_cfg_ready_w, nano_cfg_reject_w;
  logic        nano_xcmd_ready_w, nano_xcmd_ok_w, nano_xcmd_reject_w;
  logic [7:0]  nano_xcmd_fault_w;
  logic [2:0]  nano_pack_state_w;
  logic        nano_active_valid_w;
  logic [31:0] nano_active_hash_w;
  logic [7:0]  nano_decode_epoch_w;
  logic [31:0] nano_crc32c_live_w;
  logic [15:0] nano_cfg_wr_cnt_w;

  logic        nano_guest_req_v_c;
  logic        nano_guest_req_r_w;
  logic        nano_sent_q;
  logic        nano_emit_v_w;
  logic        nano_emit_r_c;
  logic [1:0]  nano_emit_cnt_w;
  logic [63:0] nano_emit_bits_w;
  logic [63:0] nano_emit_gpc_w;
  logic [3:0]  nano_emit_glen_w;
  logic [63:0] nano_emit_next_gpc_w;
  logic        nano_emit_is_cs_w;
  logic        nano_emit_cs_taken_w;
  logic        nano_emit_is_v128_w;
  logic        nano_emit_is_mem_w;
  logic [3:0]  nano_emit_msz_w;
  logic        nano_emit_uoc_hit_w;

  logic [4:0]  nano_cstack_depth_w;
  logic [39:0] nano_cstack_top_pc_w;
  logic [5:0]  nano_cstack_top_meta_w;

  logic        nano_linmem_chk_v_c;
  logic [63:0] nano_linmem_eff_c;
  logic [31:0] nano_linmem_stat_c;
  logic [3:0]  nano_linmem_sz_c;
  logic        nano_linmem_oob_w;
  logic [63:0] nano_linmem_host_w;

  logic        nano_trap_v_w;
  logic [7:0]  nano_trap_cause_w;
  logic [63:0] nano_trap_pc_w;
  logic [31:0] nano_pmu_uoc_hits_w;
  logic [31:0] nano_pmu_uoc_misses_w;
  logic [31:0] nano_pmu_cstack_ops_w;
  logic [31:0] nano_pmu_oob_traps_w;

  logic        nano_bcond_c;
  assign nano_bcond_c = (osp_q != 6'd0) && (tos0_q[31:0] != 32'd0);

  assign nano_guest_req_v_c = (st_q == ST_WAIT_NANO) && !nano_sent_q;
  assign nano_emit_r_c      = (st_q == ST_WAIT_NANO) && nano_sent_q;

  mosaic_chimera_nano_mcu_fe #(
      .XLEN                 (64),
      .EMIT_W               (2),
      .UOC_ENTRIES          (NANO_UOC_ENTRIES),
      .CSTACK_DEPTH         (16),
      .USE_ICS55_HARD_SRAM  (1'b0),
      .USE_IHP130_HARD_SRAM (1'b0),
      .ICG_EN               (ICG_EN)
  ) u_chimera_nano (
      .clk_i                (clk_i),
      .rst_ni               (rst_n_c),
      .dft_scan_en_i        (1'b0),
      .mode_key_i           (chim_mode_key_q),
      .hw_caps_i            (32'h0000_00FF),
      .cfg_lock_i           (chim_cfg_lock_q),
      .macro_inflight_i     (1'b0),
      .native_bypass_o      (nano_native_bypass_w),
      .warm_clk_en_o        (nano_warm_clk_en_w),
      .cfg_valid_i          (chim_cfg_v_q),
      .cfg_ready_o          (nano_cfg_ready_w),
      .cfg_op_i             (chim_cfg_op_q),
      .cfg_idx_i            (chim_cfg_idx_q),
      .cfg_data_i           (chim_cfg_data_q),
      .cfg_reject_o         (nano_cfg_reject_w),
      .xcmd_valid_i         (chim_xcmd_v_q),
      .xcmd_ready_o         (nano_xcmd_ready_w),
      .xcmd_op_i            (chim_xcmd_op_q),
      .xcmd_arg_i           (chim_xcmd_arg_q),
      .xcmd_ok_o            (nano_xcmd_ok_w),
      .xcmd_reject_o        (nano_xcmd_reject_w),
      .xcmd_fault_code_o    (nano_xcmd_fault_w),
      .pack_state_o         (nano_pack_state_w),
      .active_valid_o       (nano_active_valid_w),
      .active_pack_hash_o   (nano_active_hash_w),
      .decode_epoch_o       (nano_decode_epoch_w),
      .crc32c_live_o        (nano_crc32c_live_w),
      .cfg_wr_cnt_o         (nano_cfg_wr_cnt_w),
      .guest_req_valid_i    (nano_guest_req_v_c),
      .guest_req_ready_o    (nano_guest_req_r_w),
      .guest_pc_i           (cur_pc_q),
      .guest_bytes_i        (guest_bytes_q),
      .branch_cond_i        (nano_bcond_c),
      .cstack_flush_i       (chim_cstack_flush_q),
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
      .cstack_depth_o       (nano_cstack_depth_w),
      .cstack_top_pc_o      (nano_cstack_top_pc_w),
      .cstack_top_meta_o    (nano_cstack_top_meta_w),
      .linmem_base_i        (chim_linmem_base_q),
      .linmem_limit_i       (chim_linmem_lim_q),
      .linmem_check_valid_i (nano_linmem_chk_v_c),
      .linmem_eff_off_i     (nano_linmem_eff_c),
      .linmem_static_off_i  (nano_linmem_stat_c),
      .linmem_access_sz_i   (nano_linmem_sz_c),
      .linmem_oob_trap_o    (nano_linmem_oob_w),
      .linmem_host_addr_o   (nano_linmem_host_w),
      .trap_valid_o         (nano_trap_v_w),
      .trap_cause_o         (nano_trap_cause_w),
      .trap_pc_o            (nano_trap_pc_w),
      .pmu_uoc_hits_o       (nano_pmu_uoc_hits_w),
      .pmu_uoc_misses_o     (nano_pmu_uoc_misses_w),
      .pmu_cstack_ops_o     (nano_pmu_cstack_ops_w),
      .pmu_oob_traps_o      (nano_pmu_oob_traps_w)
  );

  assign chim_guest_active_o  = (chim_mode_key_q != 8'd0);
  assign chim_native_bypass_o = nano_native_bypass_w;
  assign chim_warm_clk_en_o   = nano_warm_clk_en_w;
  assign chim_pack_state_o    = nano_pack_state_w;
  assign chim_oob_traps_o     = nano_pmu_oob_traps_w;
  assign chim_cstack_ops_o    = nano_pmu_cstack_ops_w;
  assign arch_pc_o            = pc_q;
  assign mcycle_o             = mcycle_q;
  assign minstret_o           = minstret_q;

  // =========================================================================
  // 4B. FPGA BSRAM Direct-Mapped Generic Micro-Op Cache (3 x SDPX9B, R01=0)
  // =========================================================================
  logic        uoc_flush_c;
  logic        uoc_rd_en_c;
  logic [63:0] uoc_rd_pc_c;
  logic        uoc_wr_en_c;
  logic [3:0]  uoc_wr_len_c;
  logic [31:0] uoc_wr_aux32_c;
  logic        uoc_wr_sext64_c;
  logic        uoc_rd_hit_w;
  logic [31:0] uoc_rd_ir_w;
  logic [3:0]  uoc_rd_len_w;
  logic [63:0] uoc_rd_aux64_w;
  logic [3:0]  uoc_rd_msz_w;
  logic        uoc_rd_is_mem_w;
  logic        uoc_scrub_busy_w;

  tang_nano_bsram_uoc #(
      .ENTRIES (BSRAM_UOC_ENTRIES)
  ) u_bsram_uoc (
      .clk_i        (clk_i),
      .rst_i        (rst_i),
      .flush_i      (uoc_flush_c),
      .rd_en_i      (uoc_rd_en_c),
      .rd_pc_i      (uoc_rd_pc_c),
      .wr_en_i      (uoc_wr_en_c),
      .wr_pc_i      (cur_pc_q),
      .wr_ir_i      (cur_ir_q),
      .wr_len_i     (uoc_wr_len_c),
      .wr_aux32_i   (uoc_wr_aux32_c),
      .wr_msz_i     (cur_nano_msz_q),
      .wr_is_mem_i  (cur_nano_is_mem_q),
      .wr_sext64_i  (uoc_wr_sext64_c),
      .rd_hit_o     (uoc_rd_hit_w),
      .rd_ir_o      (uoc_rd_ir_w),
      .rd_len_o     (uoc_rd_len_w),
      .rd_aux64_o   (uoc_rd_aux64_w),
      .rd_msz_o     (uoc_rd_msz_w),
      .rd_is_mem_o  (uoc_rd_is_mem_w),
      .scrub_busy_o (uoc_scrub_busy_w)
  );

  // =========================================================================
  // 5. Canonical RV64IM Decoder + RV64A Overlay + Generic Custom-0 Stack Decode
  // =========================================================================
  mosaic_pkg::decode_ctl_t base_ctl_w;
  mosaic_decoder u_decoder (
      .insn_raw (cur_ir_q),
      .insn16   (1'b0),
      .ctl      (base_ctl_w)
  );

  // RV64A Decode Overlay (OP_AMO = 7'b0101111, funct3 = 010 (.W) or 011 (.D))
  logic                amo_valid_c;
  logic                amo_is_lr_c;
  logic                amo_is_sc_c;
  logic [2:0]          amo_size_c;
  mosaic_pkg::amo_op_e amo_op_c;

  always_comb begin : comb_amo_dec
    logic [2:0] f3_v;
    logic [4:0] f5_v;
    amo_valid_c = 1'b0;
    amo_is_lr_c = 1'b0;
    amo_is_sc_c = 1'b0;
    amo_size_c  = mosaic_pkg::SZ_WORD;
    amo_op_c    = mosaic_pkg::AMO_ADD;
    f3_v        = cur_ir_q[14:12];
    f5_v        = cur_ir_q[31:27];

    if ((cur_ir_q[6:0] == mosaic_pkg::OP_AMO) && ((f3_v == 3'b010) || (f3_v == 3'b011))) begin
      amo_size_c = (f3_v == 3'b011) ? mosaic_pkg::SZ_DBL : mosaic_pkg::SZ_WORD;
      case (f5_v)
        5'b00010: if (cur_ir_q[24:20] == 5'd0) begin amo_valid_c = 1'b1; amo_is_lr_c = 1'b1; end
        5'b00011: begin amo_valid_c = 1'b1; amo_is_sc_c = 1'b1; end
        5'b00001: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_SWAP; end
        5'b00000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_ADD;  end
        5'b00100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_XOR;  end
        5'b01100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_AND;  end
        5'b01000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_OR;   end
        5'b10000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MIN;  end
        5'b10100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MAX;  end
        5'b11000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MINU; end
        5'b11100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MAXU; end
        default: ;
      endcase
    end
  end

  // Generic Custom-0 Stack-Machine Micro-Op Decode (ISA-agnostic, R01=0)
  logic       c0_valid_c;
  logic [2:0] c0_f3_c;
  logic [4:0] c0_sub_c;
  logic [6:0] c0_f7_c;
  assign c0_valid_c = (cur_ir_q[6:0] == OP_CUSTOM0);
  assign c0_f3_c    = cur_ir_q[14:12];
  assign c0_sub_c   = cur_ir_q[19:15];
  assign c0_f7_c    = cur_ir_q[31:25];

  // Top 3 operand stack peeks directly from zero-latency FF TOS register cache!
  logic [63:0] tos_c, nos_c, ths_c;
  assign tos_c = (osp_q >= 6'd1) ? tos0_q : 64'd0;
  assign nos_c = (osp_q >= 6'd2) ? tos1_q : 64'd0;
  assign ths_c = (osp_q >= 6'd3) ? tos2_q : 64'd0;

  // Generic LEB128 immediate decode on guest_bytes_q (used on cold path; cached in g3_aux_q on UOC hit)
  logic [67:0] leb_const_c;
  logic [67:0] leb_memoff_c;
  assign leb_const_c  = decode_leb128(guest_bytes_q[46:8],  cur_ir_q[24], cur_ir_q[25]);
  assign leb_memoff_c = decode_leb128(guest_bytes_q[54:16], 1'b0, 1'b0);

  logic [63:0] exec_const_val_c;
  logic [31:0] exec_memoff_c;
  assign exec_const_val_c = (st_q == ST_GPIPE) ? g3_aux_q       : leb_const_c[63:0];
  assign exec_memoff_c    = (st_q == ST_GPIPE) ? g3_aux_q[31:0] : leb_memoff_c[31:0];

  // Generic stack-op memory parameters & 66-bit I08 guard wiring
  logic        c0_is_mem_c;
  logic        c0_mem_we_c;
  logic        c0_mem_signed_c;
  logic [2:0]  c0_mem_sz_c;
  logic [3:0]  c0_mem_bytes_c;
  logic [63:0] c0_mem_eff_c;
  logic [63:0] c0_mem_wval_c;

  assign c0_is_mem_c     = c0_valid_c && (c0_f3_c == 3'd3);
  assign c0_mem_we_c     = cur_ir_q[15];
  assign c0_mem_signed_c = cur_ir_q[16];
  assign c0_mem_sz_c     = cur_ir_q[19:17];
  always_comb begin : comb_c0_mbytes
    case (c0_mem_sz_c)
      mosaic_pkg::SZ_BYTE: c0_mem_bytes_c = 4'd1;
      mosaic_pkg::SZ_HALF: c0_mem_bytes_c = 4'd2;
      mosaic_pkg::SZ_WORD: c0_mem_bytes_c = 4'd4;
      default:             c0_mem_bytes_c = 4'd8;
    endcase
  end
  assign c0_mem_eff_c  = c0_mem_we_c ? nos_c : tos_c;
  assign c0_mem_wval_c = tos_c;

  // Register source/dest indices & values (declared before I08 guard hookup)
  logic [4:0]  rs1_idx_c, rs2_idx_c, rd_idx_c;
  logic [63:0] rs1_val_c, rs2_val_c;

  assign rs1_idx_c = amo_valid_c ? cur_ir_q[19:15] : base_ctl_w.rs1;
  assign rs2_idx_c = amo_valid_c ? cur_ir_q[24:20] : base_ctl_w.rs2;
  assign rd_idx_c  = amo_valid_c ? cur_ir_q[11:7]  : base_ctl_w.rd;
  assign rs1_val_c = (rs1_idx_c == 5'd0) ? 64'd0 : (rf_byp1_q ? rf_byp_data_q : rf_rd1_q);
  assign rs2_val_c = (rs2_idx_c == 5'd0) ? 64'd0 : (rf_byp2_q ? rf_byp_data_q : rf_rd2_q);

  // Interrupt & WDT hold qualifiers for overlapped ST_GPIPE execution
  logic gpipe_wdt_exp_c;
  logic gpipe_hold_trap_c;
  logic c0_exec_active_c;
  logic g2_hit_c;
  logic [63:0] g2_next_pc_c;
  logic g3_fast_cont_c;

  // Forward declarations for irq_take_c (assigned in Section 7 below)
  logic [63:0] mip64_c;
  logic        irq_pending_c;
  logic        irq_take_c;
  logic [63:0] irq_cause_c;

  assign gpipe_wdt_exp_c   = (chim_mode_key_q != 8'd0) && (chim_wdt_cnt_q == 32'd1);
  assign gpipe_hold_trap_c = irq_take_c || gpipe_wdt_exp_c;
  assign c0_exec_active_c  = ((st_q == ST_EXEC) && c0_valid_c) ||
                             ((st_q == ST_GPIPE) && g3_valid_q && !gpipe_hold_trap_c && c0_valid_c);
  assign g2_hit_c          = BSRAM_UOC_EN && g2_valid_q && uoc_rd_hit_w;
  assign g2_next_pc_c      = g2_pc_q + {60'd0, uoc_rd_len_w};
  assign g3_fast_cont_c    = c0_valid_c && (
      ((c0_f3_c == 3'd0) && (
          (c0_sub_c == 5'd0) || (c0_sub_c == 5'd2) ||
          ((c0_sub_c == 5'd3) && (osp_q <= 6'd4)) ||
          (c0_sub_c == 5'd4) || (c0_sub_c == 5'd5) || (c0_sub_c == 5'd6)
      )) ||
      (c0_f3_c == 3'd1) ||
      (c0_f3_c == 3'd2)
  );

  // Drive canonical Chimera-Nano 66-bit wrap-safe I08 guard for guest memory ops!
  assign nano_linmem_chk_v_c = (c0_exec_active_c && c0_is_mem_c) ||
                               ((st_q == ST_EXEC) && cur_from_nano_q && cur_nano_is_mem_q);
  assign nano_linmem_eff_c   = c0_is_mem_c ? c0_mem_eff_c : rs1_val_c;
  assign nano_linmem_stat_c  = c0_is_mem_c ? exec_memoff_c : base_ctl_w.imm[31:0];
  assign nano_linmem_sz_c    = c0_is_mem_c ? c0_mem_bytes_c : cur_nano_msz_q;

  // Generic Forward Control-Flow Target CAM Lookup (for `c0_f3_c == 3'd5`)
  logic        cf_hit_c;
  logic [23:0] cf_tgt_pc_c;
  always_comb begin : comb_cf_lookup
    cf_hit_c    = 1'b0;
    cf_tgt_pc_c = 24'd0;
    for (int unsigned k = 0; k < 16; k = k + 1) begin
      if (cf_valid_q[k] && (cf_match_q[k] == cur_pc_q[23:0])) begin
        cf_hit_c    = 1'b1;
        cf_tgt_pc_c = cf_tgt_q[k];
      end
    end
  end

  // =========================================================================
  // 6. Canonical Execution Units (ALU, Branch, MulDiv, AMO ALU)
  // =========================================================================

  // Shared canonical mosaic_alu (serves BOTH RV64I and Custom-0 stack ALU!)
  logic        c0_is_alu_c;
  assign c0_is_alu_c = c0_valid_c && (c0_f3_c == 3'd0) && (c0_sub_c == 5'd0);

  logic [63:0] alu_a_c, alu_b_c, alu_res_w;
  logic [5:0]  alu_op_c;
  logic        alu_zero_w;

  assign alu_a_c  = c0_is_alu_c ? nos_c
                  : (base_ctl_w.is_auipc ? cur_pc_q : (base_ctl_w.uses_rs1 ? rs1_val_c : 64'd0));
  assign alu_b_c  = c0_is_alu_c ? tos_c
                  : (base_ctl_w.uses_imm ? base_ctl_w.imm : rs2_val_c);
  assign alu_op_c = c0_is_alu_c ? c0_f7_c[5:0] : 6'(base_ctl_w.alu_op);

  mosaic_alu #(
      .XLEN             (64),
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

  // Generic Stack Compare evaluator (for c0_f3==0, c0_sub==2)
  logic        c0_cmp_res_c;
  logic [31:0] nos32_c, tos32_c;
  assign nos32_c = nos_c[31:0];
  assign tos32_c = tos_c[31:0];
  always_comb begin : comb_c0_cmp
    if (c0_f7_c[6]) begin
      // 64-bit compare
      case (c0_f7_c[3:0])
        4'd0:  c0_cmp_res_c = (tos_c == 64'd0);
        4'd1:  c0_cmp_res_c = (nos_c == tos_c);
        4'd2:  c0_cmp_res_c = (nos_c != tos_c);
        4'd3:  c0_cmp_res_c = ($signed(nos_c) <  $signed(tos_c));
        4'd4:  c0_cmp_res_c = (nos_c <  tos_c);
        4'd5:  c0_cmp_res_c = ($signed(nos_c) >  $signed(tos_c));
        4'd6:  c0_cmp_res_c = (nos_c >  tos_c);
        4'd7:  c0_cmp_res_c = ($signed(nos_c) <= $signed(tos_c));
        4'd8:  c0_cmp_res_c = (nos_c <= tos_c);
        4'd9:  c0_cmp_res_c = ($signed(nos_c) >= $signed(tos_c));
        4'd10: c0_cmp_res_c = (nos_c >= tos_c);
        default: c0_cmp_res_c = 1'b0;
      endcase
    end else begin
      // 32-bit compare
      case (c0_f7_c[3:0])
        4'd0:  c0_cmp_res_c = (tos32_c == 32'd0);
        4'd1:  c0_cmp_res_c = (nos32_c == tos32_c);
        4'd2:  c0_cmp_res_c = (nos32_c != tos32_c);
        4'd3:  c0_cmp_res_c = ($signed(nos32_c) <  $signed(tos32_c));
        4'd4:  c0_cmp_res_c = (nos32_c <  tos32_c);
        4'd5:  c0_cmp_res_c = ($signed(nos32_c) >  $signed(tos32_c));
        4'd6:  c0_cmp_res_c = (nos32_c >  tos32_c);
        4'd7:  c0_cmp_res_c = ($signed(nos32_c) <= $signed(tos32_c));
        4'd8:  c0_cmp_res_c = (nos32_c <= tos32_c);
        4'd9:  c0_cmp_res_c = ($signed(nos32_c) >= $signed(tos32_c));
        4'd10: c0_cmp_res_c = (nos32_c >= tos32_c);
        default: c0_cmp_res_c = 1'b0;
      endcase
    end
  end

  // Canonical Branch Compare & Target
  logic        br_taken_w, btgt_taken_w;
  logic [63:0] btgt_link_w, btgt_target_w;

  mosaic_branch_cmp #(.XLEN(64)) u_br_cmp (
      .rs1_value    (rs1_val_c),
      .rs2_value    (rs2_val_c),
      .branch_funct (base_ctl_w.branch_funct),
      .taken        (br_taken_w)
  );

  mosaic_branch_target #(.XLEN(64)) u_br_tgt (
      .pc           (base_ctl_w.is_jalr ? rs1_val_c : cur_pc_q),
      .insn_len     (3'd4),
      .imm          (base_ctl_w.imm),
      .is_branch    (base_ctl_w.is_branch),
      .is_jal       (base_ctl_w.is_jal),
      .is_jalr      (base_ctl_w.is_jalr),
      .branch_taken (br_taken_w),
      .link         (btgt_link_w),
      .target       (btgt_target_w),
      .is_taken     (btgt_taken_w)
  );

  logic [63:0] rv_link_c;
  assign rv_link_c = cur_pc_q + 64'd4;

  // Canonical MulDiv (shared between RV64M and Custom-0 stack mul/div/rem!)
  logic        c0_is_md_c;
  assign c0_is_md_c = c0_valid_c && (c0_f3_c == 3'd0) && (c0_sub_c == 5'd1);

  logic                md_req_v_c, md_req_r_w, md_res_v_w;
  logic [63:0]         md_res_data_w;
  mosaic_pkg::md_op_e  md_op_c;
  logic                md_w_c;
  logic [63:0]         md_a_c, md_b_c;
  logic                md_to_ostack_q;
  logic                md_is_64b_q;

  assign md_req_v_c = ((st_q == ST_EXEC) && base_ctl_w.valid && base_ctl_w.is_muldiv) ||
                      (c0_exec_active_c && c0_is_md_c);
  assign md_op_c    = c0_is_md_c ? mosaic_pkg::md_op_e'(c0_f7_c[2:0]) : base_ctl_w.md_op;
  assign md_w_c     = c0_is_md_c ? c0_f7_c[3] : base_ctl_w.md_w;
  assign md_a_c     = c0_is_md_c ? nos_c : rs1_val_c;
  assign md_b_c     = c0_is_md_c ? tos_c : rs2_val_c;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0]  md_rob_i_w;
  logic [1:0]  md_rob_g_w;
  logic [2:0]  md_uop_i_w;
  logic        md_busy_w;
  logic [7:0]  md_iter_w;
  logic [31:0] md_c0_w, md_c1_w, md_c2_w, md_c3_w;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_muldiv #(.PIPE_MUL_EN(PIPE_MUL_EN)) u_muldiv (
      .clk_i            (clk_i),
      .rst_i            (rst_i),
      .req_valid_i      (md_req_v_c),
      .req_ready_o      (md_req_r_w),
      .req_op_i         (md_op_c),
      .req_w_i          (md_w_c),
      .req_a_i          (md_a_c),
      .req_b_i          (md_b_c),
      .req_rob_index_i  (4'd0),
      .req_rob_gen_i    (2'd0),
      .req_uop_index_i  (3'd0),
      .flush_i          (1'b0),
      .res_valid_o      (md_res_v_w),
      .res_ready_i      (st_q == ST_WAIT_MD),
      .res_data_o       (md_res_data_w),
      .res_rob_index_o  (md_rob_i_w),
      .res_rob_gen_o    (md_rob_g_w),
      .res_uop_index_o  (md_uop_i_w),
      .o_busy           (md_busy_w),
      .o_iter           (md_iter_w),
      .o_accepted_ctr   (md_c0_w),
      .o_completed_ctr  (md_c1_w),
      .o_cancelled_ctr  (md_c2_w),
      .o_killed_res_ctr (md_c3_w),
      .fast_mul_en_i    (PIPE_MUL_EN),
      .pipe_kill_i      (3'b000)
  );

  // Canonical RV64A AMO ALU
  logic [63:0] amo_new_win_w;
  mosaic_amo_alu u_amo_alu (
      .op_i      (amo_op_q),
      .size_i    (dmem_size_q),
      .lane_i    (dmem_adr_q[2:0]),
      .old_win_i (amo_old_win_q),
      .operand_i (amo_operand_q),
      .new_win_o (amo_new_win_w),
      .cas_en_i  (1'b0),
      .cas_exp_i (64'd0)
  );

  // =========================================================================
  // 7. Interrupt Priority & CSR Evaluator
  // =========================================================================
  assign mip64_c = {52'd0, irq_meip_i, 3'd0, irq_mtip_i, 3'd0, irq_msip_i, 3'd0};
  assign irq_pending_c = ((mip64_c & mie_q) != 64'd0);
  assign irq_take_c    = mstatus_q[3] && irq_pending_c;

  always_comb begin : comb_irq_prio
    if (mip64_c[11] && mie_q[11])      irq_cause_c = IRQ_CAUSE_MEI;
    else if (mip64_c[3] && mie_q[3])   irq_cause_c = IRQ_CAUSE_MSI;
    else                               irq_cause_c = IRQ_CAUSE_MTI;
  end

  // CSR Read/Write Combinational Evaluator
  logic [31:0] total_uoc_hits_c;
  logic [63:0] ost_csr_rd_c;
  logic [63:0] csr_rdata_c, csr_wdata_c;
  logic        csr_legal_c;

  assign total_uoc_hits_c = nano_pmu_uoc_hits_w + bsram_uoc_hits_q;

  always_comb begin : comb_ost_csr_rd
    if ((osp_q >= 6'd1) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd1)))      ost_csr_rd_c = tos0_q;
    else if ((osp_q >= 6'd2) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd2))) ost_csr_rd_c = tos1_q;
    else if ((osp_q >= 6'd3) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd3))) ost_csr_rd_c = tos2_q;
    else                                                                            ost_csr_rd_c = ost_rd_q;
  end

  always_comb begin : comb_csr
    logic [63:0] op_v;
    csr_rdata_c = 64'd0;
    csr_legal_c = 1'b1;

    case (base_ctl_w.csr_addr)
      CSR_MSTATUS:   csr_rdata_c = mstatus_q;
      CSR_MISA:      csr_rdata_c = MISA_VAL;
      CSR_MIE:       csr_rdata_c = mie_q;
      CSR_MTVEC:     csr_rdata_c = mtvec_q;
      CSR_MSCRATCH:  csr_rdata_c = mscratch_q;
      CSR_MEPC:      csr_rdata_c = mepc_q;
      CSR_MCAUSE:    csr_rdata_c = mcause_q;
      CSR_MTVAL:     csr_rdata_c = mtval_q;
      CSR_MIP:       csr_rdata_c = mip64_c;
      CSR_MCYCLE,
      CSR_CYCLE:     csr_rdata_c = mcycle_q;
      CSR_MINSTRET,
      CSR_INSTRET:   csr_rdata_c = minstret_q;
      CSR_TIME:      csr_rdata_c = mtime_i;
      CSR_MVENDORID: csr_rdata_c = 64'h0000_0000_4D53_5256; // "MSRV"
      CSR_MARCHID:   csr_rdata_c = 64'h0000_0000_0000_0002;
      CSR_MIMPID:    csr_rdata_c = 64'h0000_0000_4E41_4E4F; // "NANO"
      CSR_MHARTID:   csr_rdata_c = 64'd0;

      // Chimera-Nano Supervisor CSRs
      CSR_CHIM_MODE: csr_rdata_c = {36'd0, chim_cfg_lock_q, 2'd0,
                                    chim_cond_pop_op_q, chim_saved_mode_q, chim_mode_key_q};
      CSR_CHIM_XCMD: csr_rdata_c = {15'd0, osp_q, nano_cstack_depth_w,
                                    nano_cfg_wr_cnt_w, nano_decode_epoch_w,
                                    chim_xcmd_fault_lat_q,
                                    chim_xcmd_rej_lat_q, chim_xcmd_ok_lat_q,
                                    nano_active_valid_w, nano_pack_state_w};
      CSR_CHIM_CFG_ADDR:    csr_rdata_c = {48'd0, chim_cfg_idx_q, 6'd0, chim_cfg_op_q};
      CSR_CHIM_CFG_DATA:    csr_rdata_c = {nano_active_hash_w, nano_crc32c_live_w};
      CSR_CHIM_LINMEM_BASE: csr_rdata_c = chim_linmem_base_q;
      CSR_CHIM_LINMEM_LIM:  csr_rdata_c = chim_linmem_lim_q;
      CSR_CHIM_WDT_QUOTA:   csr_rdata_c = {32'd0, chim_wdt_cnt_q};
      CSR_CHIM_STATUS:      csr_rdata_c = {nano_pmu_oob_traps_w[15:0],
                                           nano_pmu_cstack_ops_w[15:0],
                                           total_uoc_hits_c[15:0],
                                           nano_pmu_uoc_misses_w[15:0]};
      CSR_CHIM_LOCAL_IDX:   csr_rdata_c = {58'd0, chim_local_idx_q};
      CSR_CHIM_LOCAL_DATA:  csr_rdata_c = chim_local_idx_q[5]
                                        ? ost_csr_rd_c
                                        : wloc_val_c;
      CSR_CHIM_TRAP_INFO:   csr_rdata_c = {53'd0, chim_wdt_trap_seen_q, chim_oob_trap_seen_q,
                                           chim_guest_ret_seen_q, chim_last_trap_q};
      CSR_CHIM_CRC_LIVE:    csr_rdata_c = {nano_active_hash_w, nano_crc32c_live_w};
      CSR_CHIM_GUEST_CNT:   csr_rdata_c = chim_guest_cnt_q;
      CSR_CHIM_PMU_UOC:     csr_rdata_c = {nano_pmu_uoc_misses_w, total_uoc_hits_c};
      CSR_CHIM_PMU_SEC:     csr_rdata_c = {nano_pmu_oob_traps_w, nano_pmu_cstack_ops_w};
      CSR_CHIM_CF_TBL:      csr_rdata_c = {48'd0, cf_valid_q};
      default:              csr_legal_c = 1'b0;
    endcase

    op_v = base_ctl_w.csr_imm_form ? {59'd0, base_ctl_w.rs1} : rs1_val_c;
    case (base_ctl_w.csr_op)
      mosaic_pkg::CSR_RW: csr_wdata_c = op_v;
      mosaic_pkg::CSR_RS: csr_wdata_c = csr_rdata_c | op_v;
      mosaic_pkg::CSR_RC: csr_wdata_c = csr_rdata_c & ~op_v;
      default:            csr_wdata_c = csr_rdata_c;
    endcase
  end

  // =========================================================================
  // 8. 16-Byte Fetch Buffer Hit/Extract Logic & Wishbone Master Drive
  // =========================================================================
  logic        ibuf_hit_c;
  logic [63:0] ibuf_off_c;
  logic [127:0] ibuf_cat_c;
  logic [63:0] ibuf_win64_c;

  assign ibuf_off_c = pc_q - ibuf_base_q;
  assign ibuf_hit_c = ibuf_valid_q && (pc_q >= ibuf_base_q) &&
                      (chim_mode_key_q != 8'd0 ? (ibuf_off_c <= 64'd8) : (ibuf_off_c <= 64'd12));
  assign ibuf_cat_c   = {ibuf_hi_q, ibuf_lo_q};
  assign ibuf_win64_c = ibuf_cat_c[{ibuf_off_c[3:0], 3'b000} +: 64];

  // Combinational Wishbone Master Drive
  always_comb begin : comb_wb_master
    wb_cyc_o = 1'b0;
    wb_stb_o = 1'b0;
    wb_we_o  = 1'b0;
    wb_adr_o = 64'd0;
    wb_dat_o = 64'd0;
    wb_sel_o = 8'hFF;

    case (st_q)
      ST_IFETCH_WB0: begin
        wb_cyc_o = 1'b1;
        wb_stb_o = !wb_sent_q;
        wb_we_o  = 1'b0;
        wb_adr_o = ibuf_base_q;
        wb_sel_o = 8'hFF;
      end
      ST_IFETCH_WB1: begin
        wb_cyc_o = 1'b1;
        wb_stb_o = !wb_sent_q;
        wb_we_o  = 1'b0;
        wb_adr_o = ibuf_base_p8_q;
        wb_sel_o = 8'hFF;
      end
      ST_DMEM_WB: begin
        wb_cyc_o = 1'b1;
        wb_stb_o = !wb_sent_q;
        wb_we_o  = dmem_we_q;
        wb_adr_o = {dmem_adr_q[63:3], 3'b000};
        wb_dat_o = dmem_wdat_q;
        wb_sel_o = dmem_sel_q;
      end
      ST_AMO_RD_WB: begin
        wb_cyc_o = 1'b1;
        wb_stb_o = !wb_sent_q;
        wb_we_o  = 1'b0;
        wb_adr_o = {dmem_adr_q[63:3], 3'b000};
        wb_sel_o = 8'hFF;
      end
      ST_AMO_WR_WB: begin
        wb_cyc_o = 1'b1;
        wb_stb_o = !wb_sent_q;
        wb_we_o  = 1'b1;
        wb_adr_o = {dmem_adr_q[63:3], 3'b000};
        wb_dat_o = dmem_wdat_q;
        wb_sel_o = dmem_sel_q;
      end
      default: ;
    endcase
  end

  // Shared Custom-0 result helpers & DMEM load-extend wire
  logic [63:0] c0_alu_val_c, c0_cmp_val_c, c0_sel_val_c, c0_ext_val_c, c0_wrap_val_c;
  logic [63:0] dmem_ext_c;
  assign c0_alu_val_c  = c0_f7_c[6] ? alu_res_w : {32'd0, alu_res_w[31:0]};
  assign c0_cmp_val_c  = {63'd0, c0_cmp_res_c};
  assign c0_sel_val_c  = (tos_c[31:0] != 32'd0) ? ths_c : nos_c;
  assign c0_ext_val_c  = c0_f7_c[0] ? {{32{tos_c[31]}}, tos_c[31:0]} : {32'd0, tos_c[31:0]};
  assign c0_wrap_val_c = {32'd0, tos_c[31:0]};
  assign dmem_ext_c    = load_extend(wb_dat_i >> {dmem_adr_q[2:0], 3'b000}, dmem_size_q, dmem_signed_q);

  // BSRAM UOC flush, read, and cold-miss fill control (strictly ISA-agnostic, R01=0)
  assign uoc_flush_c = (nano_decode_epoch_w != prev_decode_epoch_q) ||
                       (chim_xcmd_v_q && ((chim_xcmd_op_q == 3'd1) ||
                                          (chim_xcmd_op_q == 3'd3) ||
                                          (chim_xcmd_op_q == 3'd6) ||
                                          ((chim_xcmd_op_q == 3'd7) && (chim_xcmd_arg_q[1:0] == 2'd1)))) ||
                       ((st_q == ST_EXEC) && !c0_valid_c && base_ctl_w.valid && base_ctl_w.is_fence_i);

  always_comb begin : comb_bsram_uoc_ctrl
    logic const_fits_s32_v;
    uoc_rd_en_c     = 1'b0;
    uoc_rd_pc_c     = pc_q;
    uoc_wr_en_c     = 1'b0;
    uoc_wr_len_c    = cur_glen_q;
    uoc_wr_aux32_c  = 32'd0;
    uoc_wr_sext64_c = 1'b0;

    // 1. UOC Synchronous Lookup Drive (1 cycle ahead of ST_GPIPE consumption)
    if (BSRAM_UOC_EN) begin
      unique case (st_q)
        ST_FETCH: begin
          if ((chim_mode_key_q != 8'd0) && !irq_take_c && (chim_wdt_cnt_q != 32'd1) &&
              !wfi_halt_q && !uoc_skip_q) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = pc_q;
          end
        end
        ST_GPIPE: begin
          if (!gpipe_hold_trap_c && g2_hit_c && (!g3_valid_q || g3_fast_cont_c)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = g2_next_pc_c;
          end
        end
        ST_WAIT_NANO: begin
          if (nano_sent_q && !nano_trap_v_w && nano_emit_v_w && (nano_emit_cnt_w == 2'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = nano_emit_next_gpc_w;
          end
        end
        ST_EXEC: begin
          if (!c0_valid_c && base_ctl_w.valid && base_ctl_w.is_mret && (chim_saved_mode_q != 8'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = mepc_q;
          end
        end
        ST_DMEM_WB: begin
          if (wb_sent_q && wb_ack_i && !wb_err_i && (chim_mode_key_q != 8'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = cur_next_pc_q;
          end
        end
        ST_WAIT_MD: begin
          if (md_res_v_w && (chim_mode_key_q != 8'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = cur_next_pc_q;
          end
        end
        ST_OST_REFILL: begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = pc_q;
        end
        default: ;
      endcase
    end

    // 2. UOC Cold-Miss Fill Drive (only in ST_EXEC on generic single-uop emit from u_chimera_nano)
    const_fits_s32_v = (!cur_ir_q[25]) ||
                       (leb_const_c[63:31] == 33'd0) ||
                       (leb_const_c[63:31] == 33'h1_FFFF_FFFF);
    if (BSRAM_UOC_EN && (st_q == ST_EXEC) && cur_from_nano_q && !emit_has_w1_q && c0_valid_c) begin
      if ((c0_f3_c == 3'd0) || (c0_f3_c == 3'd2)) begin
        uoc_wr_en_c     = 1'b1;
        uoc_wr_len_c    = cur_glen_q;
        uoc_wr_aux32_c  = 32'd0;
        uoc_wr_sext64_c = 1'b0;
      end else if ((c0_f3_c == 3'd1) && const_fits_s32_v) begin
        uoc_wr_en_c     = 1'b1;
        uoc_wr_len_c    = 4'd1 + leb_const_c[67:64];
        uoc_wr_aux32_c  = leb_const_c[31:0];
        uoc_wr_sext64_c = cur_ir_q[25];
      end else if ((c0_f3_c == 3'd3) && !nano_linmem_oob_w) begin
        uoc_wr_en_c     = 1'b1;
        uoc_wr_len_c    = 4'd2 + leb_memoff_c[67:64];
        uoc_wr_aux32_c  = leb_memoff_c[31:0];
        uoc_wr_sext64_c = 1'b0;
      end
    end
  end

  // =========================================================================
  // 9. Main Sequential Core FSM
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_core
    if (rst_i) begin
      st_q                  <= ST_FETCH;
      pc_q                  <= RESET_PC;
      cur_pc_q              <= RESET_PC;
      cur_ir_q              <= 32'h0000_0013;
      emit_w1_q             <= 32'h0000_0013;
      emit_has_w1_q         <= 1'b0;
      cur_next_pc_q         <= RESET_PC + 64'd4;
      cur_glen_q            <= 4'd1;
      cur_from_nano_q       <= 1'b0;
      cur_nano_is_mem_q     <= 1'b0;
      cur_nano_msz_q        <= 4'd0;
      wfi_halt_q            <= 1'b0;

      g2_valid_q            <= 1'b0;
      g2_pc_q               <= 64'd0;
      g3_valid_q            <= 1'b0;
      g3_aux_q              <= 64'd0;
      uoc_skip_q            <= 1'b0;
      prev_decode_epoch_q   <= 8'd0;
      bsram_uoc_hits_q      <= 32'd0;

      ibuf_valid_q          <= 1'b0;
      ibuf_base_q           <= 64'd0;
      ibuf_base_p8_q        <= 64'd8;
      ibuf_lo_q             <= 64'd0;
      ibuf_hi_q             <= 64'd0;
      ibuf_need_hi_q        <= 1'b0;
      guest_bytes_q         <= 64'd0;
      nano_sent_q           <= 1'b0;

      osp_q                 <= 6'd0;
      tos0_q                <= 64'd0;
      tos1_q                <= 64'd0;
      tos2_q                <= 64'd0;
      ost_spill_q           <= 64'd0;
      ost_below_from_spill_q <= 1'b0;
      dmem_ost_fix_q        <= 2'd0;
      cf_valid_q            <= 16'd0;
      for (int unsigned k = 0; k < 16; k = k + 1) begin
        cf_match_q[k] <= 24'd0;
        cf_tgt_q[k]   <= 24'd0;
      end

      rsv_valid_q           <= 1'b0;
      rsv_addr_q            <= 61'd0;

      mstatus_q             <= MSTATUS_RESET;
      mie_q                 <= 64'd0;
      mtvec_q               <= RESET_PC;
      mscratch_q            <= 64'd0;
      mepc_q                <= 64'd0;
      mcause_q              <= 64'd0;
      mtval_q               <= 64'd0;
      mcycle_q              <= 64'd0;
      minstret_q            <= 64'd0;

      chim_mode_key_q       <= 8'd0;
      chim_saved_mode_q     <= 8'd0;
      chim_cond_pop_op_q    <= 8'hFF;
      chim_cfg_lock_q       <= 2'b00;
      chim_cfg_op_q         <= 2'd0;
      chim_cfg_idx_q        <= 8'd0;
      chim_linmem_base_q    <= 64'd0;
      chim_linmem_lim_q     <= 64'd0;
      chim_wdt_cnt_q        <= 32'd0;
      chim_local_idx_q      <= 6'd0;
      chim_guest_cnt_q      <= 64'd0;

      chim_xcmd_v_q         <= 1'b0;
      chim_xcmd_op_q        <= 3'd0;
      chim_xcmd_arg_q       <= 64'd0;
      chim_cfg_v_q          <= 1'b0;
      chim_cfg_data_q       <= 64'd0;
      chim_cstack_flush_q   <= 1'b0;

      chim_xcmd_ok_lat_q    <= 1'b0;
      chim_xcmd_rej_lat_q   <= 1'b0;
      chim_xcmd_fault_lat_q <= 8'd0;
      chim_last_trap_q      <= 8'd0;
      chim_guest_ret_seen_q <= 1'b0;
      chim_oob_trap_seen_q  <= 1'b0;
      chim_wdt_trap_seen_q  <= 1'b0;

      wb_sent_q             <= 1'b0;
      dmem_we_q             <= 1'b0;
      dmem_adr_q            <= 64'd0;
      dmem_wdat_q           <= 64'd0;
      dmem_sel_q            <= 8'd0;
      dmem_size_q           <= 3'd0;
      dmem_signed_q         <= 1'b0;
      dmem_rd_q             <= 5'd0;
      dmem_to_ostack_q      <= 1'b0;
      dmem_is_lr_q          <= 1'b0;
      dmem_is_sc_q          <= 1'b0;
      amo_op_q              <= mosaic_pkg::AMO_ADD;
      amo_operand_q         <= 64'd0;
      amo_old_win_q         <= 64'd0;
      md_to_ostack_q        <= 1'b0;
      md_is_64b_q           <= 1'b0;
    end else begin
      mcycle_q            <= mcycle_q + 64'd1;
      prev_decode_epoch_q <= nano_decode_epoch_w;

      // Clear single-cycle registered pulses to Chimera-Nano
      chim_xcmd_v_q       <= 1'b0;
      chim_cfg_v_q        <= 1'b0;
      chim_cstack_flush_q <= 1'b0;

      // Latch Chimera-Nano XCMD response flags
      if (nano_xcmd_ok_w) begin
        chim_xcmd_ok_lat_q    <= 1'b1;
        chim_xcmd_rej_lat_q   <= 1'b0;
        chim_xcmd_fault_lat_q <= 8'd0;
      end else if (nano_xcmd_reject_w) begin
        chim_xcmd_ok_lat_q    <= 1'b0;
        chim_xcmd_rej_lat_q   <= 1'b1;
        chim_xcmd_fault_lat_q <= nano_xcmd_fault_w;
      end

      // Hardware I16 Cycle Watchdog Timer (counts down ONLY while executing in guest mode)
      if ((chim_mode_key_q != 8'd0) && (chim_wdt_cnt_q > 32'd1)) begin
        chim_wdt_cnt_q <= chim_wdt_cnt_q - 32'd1;
      end

      // Wake from WFI on any enabled pending interrupt
      if (wfi_halt_q && irq_pending_c) begin
        wfi_halt_q <= 1'b0;
      end

      unique case (st_q)
        // ----------------------------------------------------------- ST_FETCH
        ST_FETCH: begin
          // Priority 1: Hardware Interrupt (MTIME / GPIO MEIP / MSIP) at exact instruction boundary!
          if (irq_take_c) begin
            wfi_halt_q        <= 1'b0;
            rsv_valid_q       <= 1'b0;
            mepc_q            <= pc_q;
            mcause_q          <= irq_cause_c;
            mtval_q           <= 64'd0;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0; // Instant native RV64IMA ISR!
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
          end
          // Priority 2: Hardware I16 Watchdog Expiry in Guest Mode
          else if ((chim_mode_key_q != 8'd0) && (chim_wdt_cnt_q == 32'd1)) begin
            rsv_valid_q          <= 1'b0;
            chim_wdt_cnt_q       <= 32'd0;
            chim_wdt_trap_seen_q <= 1'b1;
            chim_last_trap_q     <= 8'd26;
            mepc_q               <= pc_q;
            mcause_q             <= EXC_CHIM_WDT;
            mtval_q              <= pc_q;
            mstatus_q[7]         <= mstatus_q[3];
            mstatus_q[3]         <= 1'b0;
            chim_saved_mode_q    <= 8'd0;
            chim_mode_key_q      <= 8'd0;
            pc_q                 <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q         <= 1'b0;
          end else if (!wfi_halt_q) begin
            if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0) && !uoc_skip_q) begin
              // Fast path: 1-cycle BSRAM UOC lookup launched this cycle -> enter overlapped ST_GPIPE!
              g2_valid_q <= 1'b1;
              g2_pc_q    <= pc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else if (ibuf_hit_c) begin
              uoc_skip_q <= 1'b0;
              cur_pc_q   <= pc_q;
              if (chim_mode_key_q != 8'd0) begin
                guest_bytes_q <= ibuf_win64_c;
                nano_sent_q   <= 1'b0;
                st_q          <= ST_WAIT_NANO;
              end else begin
                cur_ir_q          <= ibuf_win64_c[31:0];
                emit_has_w1_q     <= 1'b0;
                cur_next_pc_q     <= pc_q + 64'd4;
                cur_from_nano_q   <= 1'b0;
                cur_nano_is_mem_q <= 1'b0;
                cur_nano_msz_q    <= 4'd0;
                st_q              <= ST_EXEC;
              end
            end else begin
              // Refill 16-byte sliding fetch buffer aligned to 8 bytes
              ibuf_base_q    <= {pc_q[63:3], 3'b000};
              ibuf_base_p8_q <= {pc_q[63:3], 3'b000} + 64'd8;
              ibuf_need_hi_q <= 1'b1;
              wb_sent_q      <= 1'b0;
              st_q           <= ST_IFETCH_WB0;
            end
          end
        end

        // ----------------------------------------------------------- ST_GPIPE
        // Zero-bubble overlapped guest pipeline (Stage 2 = UOC hit + wlocals rd,
        // Stage 3 = 1-cycle TOS-cached execution, Stage 1 = next UOC lookup)!
        ST_GPIPE: begin
          // Priority 1: Exact-boundary Hardware Interrupt (MTIME / GPIO MEIP / MSIP)
          if (irq_take_c) begin
            wfi_halt_q        <= 1'b0;
            rsv_valid_q       <= 1'b0;
            mepc_q            <= g3_valid_q ? cur_pc_q : (g2_valid_q ? g2_pc_q : pc_q);
            mcause_q          <= irq_cause_c;
            mtval_q           <= 64'd0;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            g2_valid_q        <= 1'b0;
            g3_valid_q        <= 1'b0;
            uoc_skip_q        <= 1'b0;
            st_q              <= ST_FETCH;
          end
          // Priority 2: Exact-boundary Hardware I16 Cycle Watchdog Expiry
          else if (gpipe_wdt_exp_c) begin
            rsv_valid_q          <= 1'b0;
            chim_wdt_cnt_q       <= 32'd0;
            chim_wdt_trap_seen_q <= 1'b1;
            chim_last_trap_q     <= 8'd26;
            mepc_q               <= g3_valid_q ? cur_pc_q : (g2_valid_q ? g2_pc_q : pc_q);
            mcause_q             <= EXC_CHIM_WDT;
            mtval_q              <= g3_valid_q ? cur_pc_q : (g2_valid_q ? g2_pc_q : pc_q);
            mstatus_q[7]         <= mstatus_q[3];
            mstatus_q[3]         <= 1'b0;
            chim_saved_mode_q    <= 8'd0;
            chim_mode_key_q      <= 8'd0;
            pc_q                 <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q         <= 1'b0;
            g2_valid_q           <= 1'b0;
            g3_valid_q           <= 1'b0;
            uoc_skip_q           <= 1'b0;
            st_q                 <= ST_FETCH;
          end else begin
            // Execute Stage 3 (`g3_valid_q`) if present
            if (g3_valid_q) begin
              unique case (c0_f3_c)
                3'd0: begin
                  unique case (c0_sub_c)
                    5'd0: begin // Binary ALU (pop 2, push 1 -> net -1)
                      if (osp_q >= 6'd2) begin
                        tos0_q                 <= c0_alu_val_c;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd1: begin // MulDiv (stalls pipeline into ST_WAIT_MD)
                      if (md_req_r_w) begin
                        md_to_ostack_q <= 1'b1;
                        md_is_64b_q    <= c0_f7_c[6];
                        g2_valid_q     <= 1'b0;
                        g3_valid_q     <= 1'b0;
                        st_q           <= ST_WAIT_MD;
                      end else begin
                        g2_valid_q     <= 1'b0;
                      end
                    end
                    5'd2: begin // Compare (eqz unary delta=0, binary delta=-1)
                      if (c0_f7_c[3:0] == 4'd0) begin
                        if (osp_q >= 6'd1) tos0_q <= c0_cmp_val_c;
                      end else begin
                        if (osp_q >= 6'd2) begin
                          tos0_q                 <= c0_cmp_val_c;
                          tos1_q                 <= tos2_q;
                          tos2_q                 <= ost_below_c;
                          ost_below_from_spill_q <= 1'b0;
                          osp_q                  <= osp_q - 6'd1;
                        end
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd3: begin // Select (pop 3, push 1 -> net -2)
                      if (osp_q >= 6'd3) begin
                        tos0_q <= c0_sel_val_c;
                        tos1_q <= ost_below_c;
                        osp_q  <= osp_q - 6'd2;
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                      if (osp_q >= 6'd5) begin
                        // 1-cycle backing fill for tos2_q & ost_below_c
                        pc_q       <= cur_next_pc_q;
                        g2_valid_q <= 1'b0;
                        g3_valid_q <= 1'b0;
                        st_q       <= ST_OST_REFILL;
                      end
                    end
                    5'd4: begin // Drop (pop 1)
                      if (osp_q != 6'd0) begin
                        tos0_q                 <= tos1_q;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd5: begin // Extend 32b -> 64b (delta=0)
                      if (osp_q >= 6'd1) tos0_q <= c0_ext_val_c;
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd6: begin // Wrap 64b -> 32b (delta=0)
                      if (osp_q >= 6'd1) tos0_q <= c0_wrap_val_c;
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    default: ;
                  endcase
                end

                3'd1: begin // Cached LEB128 Constant Push (delta=+1)
                  if (osp_q < 6'd32) begin
                    ost_spill_q            <= tos2_q;
                    ost_below_from_spill_q <= 1'b1;
                    tos2_q                 <= tos1_q;
                    tos1_q                 <= tos0_q;
                    tos0_q                 <= g3_aux_q;
                    osp_q                  <= osp_q + 6'd1;
                  end
                  minstret_q       <= minstret_q + 64'd1;
                  chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                end

                3'd2: begin // Local Access (0=get, 1=set, 2=tee)
                  unique case (c0_sub_c[1:0])
                    2'd0: begin // get (push 1, zero-bubble via wloc_val_c!)
                      if (osp_q < 6'd32) begin
                        ost_spill_q            <= tos2_q;
                        ost_below_from_spill_q <= 1'b1;
                        tos2_q                 <= tos1_q;
                        tos1_q                 <= tos0_q;
                        tos0_q                 <= wloc_val_c;
                        osp_q                  <= osp_q + 6'd1;
                      end
                    end
                    2'd1: begin // set (pop 1; write performed in comb_bsram_rf_writes)
                      if (osp_q != 6'd0) begin
                        tos0_q                 <= tos1_q;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                    end
                    default: ; // tee (write performed in comb_bsram_rf_writes, stack unchanged)
                  endcase
                  minstret_q       <= minstret_q + 64'd1;
                  chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                end

                3'd3: begin // I08 Bounds-Guarded Linear-Memory Load/Store (cur_next_pc_q already exact!)
                  g2_valid_q <= 1'b0;
                  g3_valid_q <= 1'b0;
                  if (nano_linmem_oob_w) begin
                    rsv_valid_q          <= 1'b0;
                    chim_oob_trap_seen_q <= 1'b1;
                    chim_last_trap_q     <= 8'd20;
                    mepc_q               <= cur_pc_q;
                    mcause_q             <= EXC_CHIM_OOB;
                    mtval_q              <= c0_mem_eff_c + {32'd0, g3_aux_q[31:0]};
                    mstatus_q[7]         <= mstatus_q[3];
                    mstatus_q[3]         <= 1'b0;
                    chim_saved_mode_q    <= 8'd0;
                    chim_mode_key_q      <= 8'd0;
                    pc_q                 <= {mtvec_q[63:2], 2'b00};
                    ibuf_valid_q         <= 1'b0;
                    uoc_skip_q           <= 1'b0;
                    st_q                 <= ST_FETCH;
                  end else begin
                    dmem_we_q        <= c0_mem_we_c;
                    dmem_adr_q       <= nano_linmem_host_w;
                    dmem_size_q      <= c0_mem_sz_c;
                    dmem_signed_q    <= c0_mem_signed_c;
                    dmem_sel_q       <= size_to_wstrb(c0_mem_sz_c, nano_linmem_host_w[2:0]);
                    dmem_wdat_q      <= c0_mem_wval_c << {nano_linmem_host_w[2:0], 3'b000};
                    dmem_rd_q        <= 5'd0;
                    dmem_to_ostack_q <= 1'b1;
                    dmem_is_lr_q     <= 1'b0;
                    dmem_is_sc_q     <= 1'b0;
                    wb_sent_q        <= 1'b0;
                    if (c0_mem_we_c) begin
                      tos0_q         <= tos2_q;
                      tos1_q         <= ost_below_c;
                      osp_q          <= (osp_q >= 6'd2) ? (osp_q - 6'd2) : 6'd0;
                      dmem_ost_fix_q <= (osp_q >= 6'd5) ? 2'd2 : 2'd0;
                    end else begin
                      dmem_ost_fix_q <= 2'd0;
                    end
                    st_q <= ST_DMEM_WB;
                  end
                end

                default: begin
                  g2_valid_q <= 1'b0;
                  g3_valid_q <= 1'b0;
                  pc_q       <= cur_next_pc_q;
                  st_q       <= ST_FETCH;
                end
              endcase
            end

            // Advance Stage 2 -> Stage 3 and Stage 1 -> Stage 2 whenever Stage 3 continues fast (or empty)
            if (!g3_valid_q || g3_fast_cont_c) begin
              if (g2_hit_c) begin
                g3_valid_q        <= 1'b1;
                cur_pc_q          <= g2_pc_q;
                cur_ir_q          <= uoc_rd_ir_w;
                cur_next_pc_q     <= g2_next_pc_c;
                g3_aux_q          <= uoc_rd_aux64_w;
                cur_from_nano_q   <= 1'b1;
                cur_nano_is_mem_q <= uoc_rd_is_mem_w;
                cur_nano_msz_q    <= uoc_rd_msz_w;
                emit_has_w1_q     <= 1'b0;
                g2_valid_q        <= 1'b1;
                g2_pc_q           <= g2_next_pc_c;
                bsram_uoc_hits_q  <= bsram_uoc_hits_q + 32'd1;
              end else begin
                // Stage 2 missed BSRAM UOC (e.g., C-Stack op or cold PC): hand off to cold path!
                g3_valid_q <= 1'b0;
                g2_valid_q <= 1'b0;
                pc_q       <= g2_valid_q ? g2_pc_q : cur_next_pc_q;
                uoc_skip_q <= g2_valid_q;
                st_q       <= ST_FETCH;
              end
            end
          end
        end

        // ------------------------------------------------------- ST_OST_REFILL
        // Single-cycle backing fill after select with osp >= 5 (zero extra penalty on common osp <= 4)
        ST_OST_REFILL: begin
          tos2_q                 <= ost_rd_q;
          ost_below_from_spill_q <= 1'b0;
          if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
            g2_valid_q <= 1'b1;
            g2_pc_q    <= pc_q;
            g3_valid_q <= 1'b0;
            st_q       <= ST_GPIPE;
          end else begin
            st_q       <= ST_FETCH;
          end
        end

        // ----------------------------------------------------- ST_IFETCH_WB0/1
        ST_IFETCH_WB0: begin
          if (!wb_sent_q) begin
            if (!wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= pc_q;
              mcause_q          <= mosaic_pkg::EXC_INSN_ACCESS;
              mtval_q           <= pc_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              ibuf_lo_q <= wb_dat_i;
              if (ibuf_need_hi_q) begin
                st_q <= ST_IFETCH_WB1;
              end else begin
                ibuf_valid_q <= 1'b1;
                st_q         <= ST_FETCH;
              end
            end
          end
        end

        ST_IFETCH_WB1: begin
          if (!wb_sent_q) begin
            if (!wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q    <= 1'b0;
            ibuf_hi_q    <= wb_err_i ? 64'd0 : wb_dat_i;
            ibuf_valid_q <= 1'b1;
            st_q         <= ST_FETCH;
          end
        end

        // -------------------------------------------------------- ST_WAIT_NANO
        ST_WAIT_NANO: begin
          if (!nano_sent_q) begin
            if (nano_guest_req_r_w) nano_sent_q <= 1'b1;
          end else if (nano_trap_v_w) begin
            // Guest trap from Chimera-Nano (unknown op, C-Stack OVF/UDF, inactive pack)
            rsv_valid_q       <= 1'b0;
            chim_last_trap_q  <= nano_trap_cause_w;
            mepc_q            <= cur_pc_q;
            mcause_q          <= {56'd0, nano_trap_cause_w};
            mtval_q           <= nano_trap_pc_w;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= 8'd0;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else if (nano_emit_v_w) begin
            if (nano_emit_cnt_w == 2'd0) begin
              // Pure hardware C-Stack control op (loop/block/br/br_if/end) or guest NOP!
              if (nano_emit_is_cs_w && (guest_bytes_q[7:0] == chim_cond_pop_op_q) && (osp_q != 6'd0)) begin
                tos0_q                 <= tos1_q;
                tos1_q                 <= tos2_q;
                tos2_q                 <= ost_below_c;
                ost_below_from_spill_q <= 1'b0;
                osp_q                  <= osp_q - 6'd1;
              end
              pc_q             <= nano_emit_next_gpc_w;
              minstret_q       <= minstret_q + 64'd1;
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              if (BSRAM_UOC_EN) begin
                g2_valid_q <= 1'b1;
                g2_pc_q    <= nano_emit_next_gpc_w;
                g3_valid_q <= 1'b0;
                st_q       <= ST_GPIPE;
              end else begin
                st_q       <= ST_FETCH;
              end
            end else begin
              cur_ir_q          <= nano_emit_bits_w[31:0];
              emit_w1_q         <= nano_emit_bits_w[63:32];
              emit_has_w1_q     <= (nano_emit_cnt_w == 2'd2);
              cur_next_pc_q     <= nano_emit_next_gpc_w;
              cur_glen_q        <= nano_emit_glen_w;
              cur_from_nano_q   <= 1'b1;
              cur_nano_is_mem_q <= nano_emit_is_mem_w;
              cur_nano_msz_q    <= nano_emit_msz_w;
              st_q              <= ST_EXEC;
            end
          end
        end

        // ------------------------------------------------------------- ST_EXEC
        ST_EXEC: begin
          // ---- 1. Generic Custom-0 Stack-Machine Host Micro-Ops (R01=0) ----
          if (c0_valid_c) begin
            unique case (c0_f3_c)
              3'd0: begin
                // Stack ALU / MulDiv / Cmp / Select / Drop / Cast
                unique case (c0_sub_c)
                  5'd0: begin // Binary ALU via canonical mosaic_alu
                    if (osp_q >= 6'd2) begin
                      tos0_q                 <= c0_alu_val_c;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd1: begin // Binary MulDiv via canonical mosaic_muldiv
                    if (md_req_r_w) begin
                      md_to_ostack_q <= 1'b1;
                      md_is_64b_q    <= c0_f7_c[6];
                      st_q           <= ST_WAIT_MD;
                    end
                  end
                  5'd2: begin // Compare (eqz unary, others binary)
                    if (c0_f7_c[3:0] == 4'd0) begin
                      if (osp_q >= 6'd1) tos0_q <= c0_cmp_val_c;
                    end else begin
                      if (osp_q >= 6'd2) begin
                        tos0_q                 <= c0_cmp_val_c;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd3: begin // Select (pops cond, v2, v1 -> pushes cond!=0 ? v1 : v2)
                    if (osp_q >= 6'd3) begin
                      tos0_q <= c0_sel_val_c;
                      tos1_q <= ost_below_c;
                      osp_q  <= osp_q - 6'd2;
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= (osp_q >= 6'd5) ? ST_OST_REFILL : ST_FETCH;
                  end
                  5'd4: begin // Drop (pop 1)
                    if (osp_q != 6'd0) begin
                      tos0_q                 <= tos1_q;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd5: begin // Extend 32b -> 64b (signed if f7[0], else unsigned)
                    if (osp_q >= 6'd1) tos0_q <= c0_ext_val_c;
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd6: begin // Wrap 64b -> 32b
                    if (osp_q >= 6'd1) tos0_q <= c0_wrap_val_c;
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  default: begin
                    pc_q <= cur_next_pc_q;
                    st_q <= ST_FETCH;
                  end
                endcase
              end

              3'd1: begin // Generic LEB128 Constant Push
                if (osp_q < 6'd32) begin
                  ost_spill_q            <= tos2_q;
                  ost_below_from_spill_q <= 1'b1;
                  tos2_q                 <= tos1_q;
                  tos1_q                 <= tos0_q;
                  tos0_q                 <= leb_const_c[63:0];
                  osp_q                  <= osp_q + 6'd1;
                end
                pc_q             <= cur_pc_q + 64'd1 + {60'd0, leb_const_c[67:64]};
                minstret_q       <= minstret_q + 64'd1;
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                st_q             <= ST_FETCH;
              end

              3'd2: begin // Generic Local Access (0=get, 1=set, 2=tee), idx patched in [24:20]
                unique case (c0_sub_c[1:0])
                  2'd0: begin // get
                    if (osp_q < 6'd32) begin
                      ost_spill_q            <= tos2_q;
                      ost_below_from_spill_q <= 1'b1;
                      tos2_q                 <= tos1_q;
                      tos1_q                 <= tos0_q;
                      tos0_q                 <= wloc_val_c;
                      osp_q                  <= osp_q + 6'd1;
                    end
                  end
                  2'd1: begin // set
                    if (osp_q != 6'd0) begin
                      tos0_q                 <= tos1_q;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                  end
                  default: ;
                endcase
                pc_q             <= cur_next_pc_q;
                minstret_q       <= minstret_q + 64'd1;
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                st_q             <= ST_FETCH;
              end

              3'd3: begin // Generic I08 Bounds-Guarded Linear-Memory Load/Store (LEB128 memarg)
                if (nano_linmem_oob_w) begin
                  // 66-bit Wrap-Safe Hardware Guard BLOCKED access (0 memory writes!)
                  rsv_valid_q          <= 1'b0;
                  chim_oob_trap_seen_q <= 1'b1;
                  chim_last_trap_q     <= 8'd20;
                  mepc_q               <= cur_pc_q;
                  mcause_q             <= EXC_CHIM_OOB;
                  mtval_q              <= c0_mem_eff_c + {32'd0, leb_memoff_c[31:0]};
                  mstatus_q[7]         <= mstatus_q[3];
                  mstatus_q[3]         <= 1'b0;
                  chim_saved_mode_q    <= 8'd0;
                  chim_mode_key_q      <= 8'd0;
                  pc_q                 <= {mtvec_q[63:2], 2'b00};
                  ibuf_valid_q         <= 1'b0;
                  st_q                 <= ST_FETCH;
                end else begin
                  dmem_we_q        <= c0_mem_we_c;
                  dmem_adr_q       <= nano_linmem_host_w;
                  dmem_size_q      <= c0_mem_sz_c;
                  dmem_signed_q    <= c0_mem_signed_c;
                  dmem_sel_q       <= size_to_wstrb(c0_mem_sz_c, nano_linmem_host_w[2:0]);
                  dmem_wdat_q      <= c0_mem_wval_c << {nano_linmem_host_w[2:0], 3'b000};
                  dmem_rd_q        <= 5'd0;
                  dmem_to_ostack_q <= 1'b1;
                  dmem_is_lr_q     <= 1'b0;
                  dmem_is_sc_q     <= 1'b0;
                  wb_sent_q        <= 1'b0;
                  cur_next_pc_q    <= cur_pc_q + 64'd2 + {60'd0, leb_memoff_c[67:64]};
                  if (c0_mem_we_c) begin
                    tos0_q         <= tos2_q;
                    tos1_q         <= ost_below_c;
                    osp_q          <= (osp_q >= 6'd2) ? (osp_q - 6'd2) : 6'd0;
                    dmem_ost_fix_q <= (osp_q >= 6'd5) ? 2'd2 : 2'd0;
                  end else begin
                    dmem_ost_fix_q <= 2'd0;
                  end
                  st_q <= ST_DMEM_WB;
                end
              end

              3'd4: begin // Clean Guest Return to RTOS
                rsv_valid_q           <= 1'b0;
                chim_guest_ret_seen_q <= 1'b1;
                chim_last_trap_q      <= 8'd27;
                chim_wdt_cnt_q        <= 32'd0;
                mepc_q                <= cur_pc_q;
                mcause_q              <= EXC_CHIM_GUEST_RET;
                mtval_q               <= (osp_q != 6'd0) ? tos_c : 64'd0;
                mstatus_q[7]          <= mstatus_q[3];
                mstatus_q[3]          <= 1'b0;
                chim_saved_mode_q     <= 8'd0;
                chim_mode_key_q       <= 8'd0;
                pc_q                  <= {mtvec_q[63:2], 2'b00};
                ibuf_valid_q          <= 1'b0;
                minstret_q            <= minstret_q + 64'd1;
                chim_guest_cnt_q      <= chim_guest_cnt_q + 64'd1;
                st_q                  <= ST_FETCH;
              end

              3'd5: begin // Generic Forward Control-Flow Skip (if / else via cf_tbl)
                logic take_skip_v;
                take_skip_v = cur_ir_q[15] ? ((osp_q == 6'd0) || (tos_c[31:0] == 32'd0)) : 1'b1;
                if (cur_ir_q[15] && (osp_q != 6'd0)) begin
                  tos0_q                 <= tos1_q;
                  tos1_q                 <= tos2_q;
                  tos2_q                 <= ost_below_c;
                  ost_below_from_spill_q <= 1'b0;
                  osp_q                  <= osp_q - 6'd1;
                end
                if (take_skip_v && cf_hit_c) begin
                  pc_q <= {cur_pc_q[63:24], cf_tgt_pc_c};
                end else begin
                  pc_q <= cur_next_pc_q;
                end
                minstret_q       <= minstret_q + 64'd1;
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                st_q             <= ST_FETCH;
              end

              default: begin
                pc_q <= cur_next_pc_q;
                st_q <= ST_FETCH;
              end
            endcase
          end
          // ---- 2. WFI ----
          else if (cur_ir_q == INSN_WFI) begin
            wfi_halt_q <= !irq_pending_c;
            pc_q       <= cur_next_pc_q;
            minstret_q <= minstret_q + 64'd1;
            st_q       <= ST_FETCH;
          end
          // ---- 3. RV64A Atomics (LR / SC / AMO*.W / AMO*.D) ----
          else if (amo_valid_c) begin
            if (amo_is_lr_c) begin
              dmem_we_q        <= 1'b0;
              dmem_adr_q       <= rs1_val_c;
              dmem_size_q      <= amo_size_c;
              dmem_signed_q    <= 1'b1;
              dmem_sel_q       <= 8'hFF;
              dmem_rd_q        <= rd_idx_c;
              dmem_to_ostack_q <= 1'b0;
              dmem_is_lr_q     <= 1'b1;
              dmem_is_sc_q     <= 1'b0;
              wb_sent_q        <= 1'b0;
              st_q             <= ST_DMEM_WB;
            end else if (amo_is_sc_c) begin
              if (rsv_valid_q && (rsv_addr_q == rs1_val_c[63:3])) begin
                // Reservation matched -> perform conditional store, return 0
                rsv_valid_q      <= 1'b0;
                dmem_we_q        <= 1'b1;
                dmem_adr_q       <= rs1_val_c;
                dmem_size_q      <= amo_size_c;
                dmem_sel_q       <= size_to_wstrb(amo_size_c, rs1_val_c[2:0]);
                dmem_wdat_q      <= rs2_val_c << {rs1_val_c[2:0], 3'b000};
                dmem_rd_q        <= rd_idx_c;
                dmem_to_ostack_q <= 1'b0;
                dmem_is_lr_q     <= 1'b0;
                dmem_is_sc_q     <= 1'b1;
                wb_sent_q        <= 1'b0;
                st_q             <= ST_DMEM_WB;
              end else begin
                // Reservation lost -> skip store, return 1 (written via rf_we_c)
                rsv_valid_q <= 1'b0;
                pc_q        <= cur_next_pc_q;
                minstret_q  <= minstret_q + 64'd1;
                st_q        <= ST_FETCH;
              end
            end else begin
              // Atomic RMW via canonical mosaic_amo_alu!
              rsv_valid_q   <= 1'b0;
              dmem_adr_q    <= rs1_val_c;
              dmem_size_q   <= amo_size_c;
              dmem_sel_q    <= size_to_wstrb(amo_size_c, rs1_val_c[2:0]);
              dmem_rd_q     <= rd_idx_c;
              amo_op_q      <= amo_op_c;
              amo_operand_q <= rs2_val_c;
              wb_sent_q     <= 1'b0;
              st_q          <= ST_AMO_RD_WB;
            end
          end
          // ---- 4. Illegal Instruction ----
          else if (!base_ctl_w.valid) begin
            rsv_valid_q       <= 1'b0;
            mepc_q            <= cur_pc_q;
            mcause_q          <= mosaic_pkg::EXC_ILLEGAL_INSN;
            mtval_q           <= {32'd0, cur_ir_q};
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end
          // ---- 5. ECALL / EBREAK / MRET ----
          else if (base_ctl_w.is_ecall) begin
            rsv_valid_q       <= 1'b0;
            mepc_q            <= cur_pc_q;
            mcause_q          <= mosaic_pkg::EXC_ECALL_M;
            mtval_q           <= 64'd0;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else if (base_ctl_w.is_ebreak) begin
            rsv_valid_q       <= 1'b0;
            mepc_q            <= cur_pc_q;
            mcause_q          <= mosaic_pkg::EXC_BREAKPOINT;
            mtval_q           <= cur_pc_q;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else if (base_ctl_w.is_mret) begin
            rsv_valid_q     <= 1'b0;
            mstatus_q[3]    <= mstatus_q[7];
            mstatus_q[7]    <= 1'b1;
            // Atomically restore guest mode_key when returning to preempted container!
            chim_mode_key_q <= chim_saved_mode_q;
            pc_q            <= mepc_q;
            ibuf_valid_q    <= 1'b0;
            uoc_skip_q      <= 1'b0;
            minstret_q      <= minstret_q + 64'd1;
            if (BSRAM_UOC_EN && (chim_saved_mode_q != 8'd0)) begin
              g2_valid_q <= 1'b1;
              g2_pc_q    <= mepc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else begin
              st_q       <= ST_FETCH;
            end
          end
          // ---- 6. RV64M MulDiv ----
          else if (base_ctl_w.is_muldiv) begin
            if (md_req_r_w) begin
              md_to_ostack_q <= 1'b0;
              md_is_64b_q    <= 1'b1;
              st_q           <= ST_WAIT_MD;
            end
          end
          // ---- 7. RV64I Load / Store ----
          else if (base_ctl_w.mem_kind != mosaic_pkg::MEM_NONE) begin
            if (cur_from_nano_q && cur_nano_is_mem_q && nano_linmem_oob_w) begin
              rsv_valid_q          <= 1'b0;
              chim_oob_trap_seen_q <= 1'b1;
              chim_last_trap_q     <= 8'd20;
              mepc_q               <= cur_pc_q;
              mcause_q             <= EXC_CHIM_OOB;
              mtval_q              <= rs1_val_c + base_ctl_w.imm;
              mstatus_q[7]         <= mstatus_q[3];
              mstatus_q[3]         <= 1'b0;
              chim_saved_mode_q    <= 8'd0;
              chim_mode_key_q      <= 8'd0;
              pc_q                 <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q         <= 1'b0;
              st_q                 <= ST_FETCH;
            end else begin
              logic [63:0] eff_a_v;
              eff_a_v          = (cur_from_nano_q && cur_nano_is_mem_q)
                               ? nano_linmem_host_w
                               : (rs1_val_c + base_ctl_w.imm);
              dmem_we_q        <= (base_ctl_w.mem_kind == mosaic_pkg::MEM_STORE);
              dmem_adr_q       <= eff_a_v;
              dmem_size_q      <= base_ctl_w.mem_size;
              dmem_signed_q    <= base_ctl_w.mem_signed;
              dmem_sel_q       <= size_to_wstrb(base_ctl_w.mem_size, eff_a_v[2:0]);
              dmem_wdat_q      <= rs2_val_c << {eff_a_v[2:0], 3'b000};
              dmem_rd_q        <= rd_idx_c;
              dmem_to_ostack_q <= 1'b0;
              dmem_is_lr_q     <= 1'b0;
              dmem_is_sc_q     <= 1'b0;
              wb_sent_q        <= 1'b0;
              if (base_ctl_w.mem_kind == mosaic_pkg::MEM_STORE) rsv_valid_q <= 1'b0;
              st_q             <= ST_DMEM_WB;
            end
          end
          // ---- 8. Zicsr & Chimera-Nano Supervisor CSRs ----
          else if (base_ctl_w.csr_reads || base_ctl_w.csr_writes) begin
            if (!csr_legal_c) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= cur_pc_q;
              mcause_q          <= mosaic_pkg::EXC_ILLEGAL_INSN;
              mtval_q           <= {32'd0, cur_ir_q};
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
            end else begin
              if (base_ctl_w.csr_writes) begin
                case (base_ctl_w.csr_addr)
                  CSR_MSTATUS: mstatus_q  <= {51'd0, 2'b11, 3'd0, csr_wdata_c[7], 3'd0, csr_wdata_c[3], 3'd0};
                  CSR_MIE:     mie_q      <= csr_wdata_c & 64'h0000_0000_0000_0888;
                  CSR_MTVEC:   mtvec_q    <= {csr_wdata_c[63:2], 2'b00};
                  CSR_MSCRATCH: mscratch_q <= csr_wdata_c;
                  CSR_MEPC:    mepc_q     <= csr_wdata_c;
                  CSR_MCAUSE:  mcause_q   <= csr_wdata_c;
                  CSR_MTVAL:   mtval_q    <= csr_wdata_c;

                  CSR_CHIM_MODE: begin
                    chim_mode_key_q    <= csr_wdata_c[7:0];
                    chim_saved_mode_q  <= csr_wdata_c[15:8];
                    chim_cond_pop_op_q <= csr_wdata_c[23:16];
                    if (csr_wdata_c[24]) chim_cstack_flush_q <= 1'b1;
                    if (csr_wdata_c[25]) begin
                      osp_q                  <= 6'd0;
                      ost_below_from_spill_q <= 1'b0;
                    end
                    chim_cfg_lock_q    <= csr_wdata_c[27:26];
                    ibuf_valid_q       <= 1'b0;
                    uoc_skip_q         <= 1'b0;
                  end
                  CSR_CHIM_XCMD: begin
                    chim_xcmd_v_q   <= 1'b1;
                    chim_xcmd_op_q  <= csr_wdata_c[2:0];
                    chim_xcmd_arg_q <= {8'd0, csr_wdata_c[63:8]};
                  end
                  CSR_CHIM_CFG_ADDR: begin
                    chim_cfg_op_q  <= csr_wdata_c[1:0];
                    chim_cfg_idx_q <= csr_wdata_c[15:8];
                  end
                  CSR_CHIM_CFG_DATA: begin
                    chim_cfg_v_q    <= 1'b1;
                    chim_cfg_data_q <= csr_wdata_c;
                  end
                  CSR_CHIM_LINMEM_BASE: chim_linmem_base_q <= csr_wdata_c;
                  CSR_CHIM_LINMEM_LIM:  chim_linmem_lim_q  <= csr_wdata_c;
                  CSR_CHIM_WDT_QUOTA:   chim_wdt_cnt_q     <= csr_wdata_c[31:0];
                  CSR_CHIM_LOCAL_IDX:   chim_local_idx_q   <= csr_wdata_c[5:0];
                  CSR_CHIM_LOCAL_DATA: begin
                    if (chim_local_idx_q[5]) begin
                      if ((osp_q >= 6'd1) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd1)))      tos0_q <= csr_wdata_c;
                      else if ((osp_q >= 6'd2) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd2))) tos1_q <= csr_wdata_c;
                      else if ((osp_q >= 6'd3) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd3))) tos2_q <= csr_wdata_c;
                    end
                  end
                  CSR_CHIM_CF_TBL: begin
                    cf_valid_q[csr_wdata_c[3:0]] <= csr_wdata_c[56];
                    cf_match_q[csr_wdata_c[3:0]] <= csr_wdata_c[31:8];
                    cf_tgt_q[csr_wdata_c[3:0]]   <= csr_wdata_c[55:32];
                  end
                  default: ;
                endcase
              end
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
            end
            st_q <= ST_FETCH;
          end
          // ---- 9. Single-Cycle RV64I ALU / Branch / JAL / JALR / FENCE ----
          else begin
            if (base_ctl_w.is_fence_i) begin
              ibuf_valid_q <= 1'b0;
            end
            if (emit_has_w1_q) begin
              cur_ir_q      <= emit_w1_q;
              emit_has_w1_q <= 1'b0;
              st_q          <= ST_EXEC;
            end else begin
              pc_q       <= btgt_taken_w ? btgt_target_w : cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              if (cur_from_nano_q) chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              st_q       <= ST_FETCH;
            end
          end
        end

        // ---------------------------------------------------------- ST_WAIT_MD
        ST_WAIT_MD: begin
          if (md_res_v_w) begin
            if (md_to_ostack_q) begin
              if (osp_q >= 6'd2) begin
                tos0_q                 <= md_is_64b_q ? md_res_data_w : {32'd0, md_res_data_w[31:0]};
                tos1_q                 <= tos2_q;
                tos2_q                 <= ost_below_c;
                ost_below_from_spill_q <= 1'b0;
                osp_q                  <= osp_q - 6'd1;
              end
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
            end
            pc_q       <= cur_next_pc_q;
            minstret_q <= minstret_q + 64'd1;
            if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
              g2_valid_q <= 1'b1;
              g2_pc_q    <= cur_next_pc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else begin
              st_q       <= ST_FETCH;
            end
          end
        end

        // ---------------------------------------------------------- ST_DMEM_WB
        ST_DMEM_WB: begin
          // Parallel TOS backing refill during Wishbone cycle 1 for stores with osp_old >= 5!
          if (dmem_ost_fix_q == 2'd2) begin
            tos2_q                 <= ost_rd_q;
            ost_below_from_spill_q <= 1'b0;
            dmem_ost_fix_q         <= 2'd0;
          end

          if (!wb_sent_q) begin
            if (!wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q      <= 1'b0;
            dmem_ost_fix_q <= 2'd0;
            if (wb_err_i) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= cur_pc_q;
              mcause_q          <= dmem_we_q ? mosaic_pkg::EXC_STORE_ACCESS : mosaic_pkg::EXC_LOAD_ACCESS;
              mtval_q           <= dmem_adr_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              if (!dmem_is_sc_q && !dmem_we_q) begin
                if (dmem_to_ostack_q) begin
                  // Load replaces top-of-stack address directly (net delta = 0, zero stack spill!)
                  tos0_q <= (dmem_size_q == mosaic_pkg::SZ_DBL)
                          ? dmem_ext_c
                          : {32'd0, dmem_ext_c[31:0]};
                  if (osp_q == 6'd0) osp_q <= 6'd1;
                end
                if (dmem_is_lr_q) begin
                  rsv_valid_q <= 1'b1;
                  rsv_addr_q  <= dmem_adr_q[63:3];
                end
              end
              if (dmem_to_ostack_q || cur_from_nano_q) begin
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              end
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
                g2_valid_q <= 1'b1;
                g2_pc_q    <= cur_next_pc_q;
                g3_valid_q <= 1'b0;
                st_q       <= ST_GPIPE;
              end else begin
                st_q       <= ST_FETCH;
              end
            end
          end
        end

        // -------------------------------------------------------- ST_AMO_RD_WB
        ST_AMO_RD_WB: begin
          if (!wb_sent_q) begin
            if (!wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              mepc_q            <= cur_pc_q;
              mcause_q          <= mosaic_pkg::EXC_STORE_ACCESS;
              mtval_q           <= dmem_adr_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              amo_old_win_q <= wb_dat_i;
              st_q          <= ST_AMO_CALC;
            end
          end
        end

        // -------------------------------------------------------- ST_AMO_CALC
        // Register mosaic_amo_alu output before driving Wishbone write data bus
        // so wb_dat_o is 100% pure-FF across all states (high GW5A Fmax).
        ST_AMO_CALC: begin
          dmem_wdat_q <= amo_new_win_w;
          st_q        <= ST_AMO_WR_WB;
        end

        // -------------------------------------------------------- ST_AMO_WR_WB
        ST_AMO_WR_WB: begin
          if (!wb_sent_q) begin
            if (!wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              mepc_q            <= cur_pc_q;
              mcause_q          <= mosaic_pkg::EXC_STORE_ACCESS;
              mtval_q           <= dmem_adr_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              st_q       <= ST_FETCH;
            end
          end
        end

        default: st_q <= ST_FETCH;
      endcase
    end
  end

  // =========================================================================
  // 14B. Synchronous SDP BSRAM Register Files (GPRs + Single Backing OStack + Locals)
  // =========================================================================
  assign rf_re_c      = (st_q == ST_FETCH) || (st_q == ST_WAIT_NANO) || ((st_q == ST_EXEC) && emit_has_w1_q);
  assign rf_r1_addr_c = (st_q == ST_FETCH)     ? ibuf_win64_c[19:15]
                      : (st_q == ST_WAIT_NANO) ? nano_emit_bits_w[19:15]
                                               : emit_w1_q[19:15];
  assign rf_r2_addr_c = (st_q == ST_FETCH)     ? ibuf_win64_c[24:20]
                      : (st_q == ST_WAIT_NANO) ? nano_emit_bits_w[24:20]
                                               : emit_w1_q[24:20];

  assign wloc_re_c    = ((st_q == ST_FETCH) && (chim_mode_key_q == 8'd0)) ||
                        (st_q == ST_WAIT_NANO) ||
                        ((st_q == ST_GPIPE) && g2_valid_q);
  assign wloc_raddr_c = (st_q == ST_GPIPE)     ? uoc_rd_ir_w[24:20]
                      : (st_q == ST_WAIT_NANO) ? nano_emit_bits_w[24:20]
                                               : chim_local_idx_q[4:0];

  always_comb begin : comb_bsram_rf_writes
    logic [63:0] amo_ext_v;
    amo_ext_v = load_extend(amo_old_win_q >> {dmem_adr_q[2:0], 3'b000}, dmem_size_q, 1'b1);

    rf_we_c      = 1'b0;
    rf_waddr_c   = 5'd0;
    rf_wdata_c   = 64'd0;
    wloc_we_c    = 1'b0;
    wloc_waddr_c = 5'd0;
    wloc_wdata_c = 64'd0;
    ost_we_c     = 1'b0;
    ost_waddr_c  = 5'd0;
    ost_wdata_c  = 64'd0;
    ost_re_c     = 1'b0;
    ost_raddr_c  = 5'd0;

    if (!rst_i) begin
      // 1. OStack BSRAM Spill (write) & Fill (read) + WLocals write for active Custom-0 op
      if (c0_exec_active_c) begin
        unique case (c0_f3_c)
          3'd0: begin
            unique case (c0_sub_c)
              5'd0, 5'd3, 5'd4: begin // Binary ALU (-1), Select (-2), Drop (-1)
                if (osp_q >= 6'd5) begin
                  ost_re_c    = 1'b1;
                  ost_raddr_c = osp_q[4:0] - 5'd5;
                end
              end
              5'd2: begin // Binary Compare (-1)
                if ((c0_f7_c[3:0] != 4'd0) && (osp_q >= 6'd5)) begin
                  ost_re_c    = 1'b1;
                  ost_raddr_c = osp_q[4:0] - 5'd5;
                end
              end
              default: ;
            endcase
          end
          3'd1: begin // Constant push (+1): spill tos2_q when osp >= 3
            if ((osp_q >= 6'd3) && (osp_q < 6'd32)) begin
              ost_we_c    = 1'b1;
              ost_waddr_c = osp_q[4:0] - 5'd3;
              ost_wdata_c = tos2_q;
            end
          end
          3'd2: begin // Local get (+1) / set (-1) / tee (0)
            unique case (c0_sub_c[1:0])
              2'd0: begin
                if ((osp_q >= 6'd3) && (osp_q < 6'd32)) begin
                  ost_we_c    = 1'b1;
                  ost_waddr_c = osp_q[4:0] - 5'd3;
                  ost_wdata_c = tos2_q;
                end
              end
              2'd1: begin
                if (osp_q != 6'd0) begin
                  wloc_we_c    = 1'b1;
                  wloc_waddr_c = cur_ir_q[24:20];
                  wloc_wdata_c = tos_c;
                end
                if (osp_q >= 6'd5) begin
                  ost_re_c    = 1'b1;
                  ost_raddr_c = osp_q[4:0] - 5'd5;
                end
              end
              2'd2: begin
                if (osp_q != 6'd0) begin
                  wloc_we_c    = 1'b1;
                  wloc_waddr_c = cur_ir_q[24:20];
                  wloc_wdata_c = tos_c;
                end
              end
              default: ;
            endcase
          end
          3'd3: begin // Store (-2): prefetch stack[osp-5] into ost_rd_q
            if (c0_mem_we_c && !nano_linmem_oob_w && (osp_q >= 6'd5)) begin
              ost_re_c    = 1'b1;
              ost_raddr_c = osp_q[4:0] - 5'd5;
            end
          end
          3'd5: begin // Conditional CF skip (-1)
            if (cur_ir_q[15] && (osp_q >= 6'd5)) begin
              ost_re_c    = 1'b1;
              ost_raddr_c = osp_q[4:0] - 5'd5;
            end
          end
          default: ;
        endcase
      end

      // 2. Per-state BSRAM reads/writes for Native RV64IMA, C-Stack pop, MD, DMEM, AMO, Refill
      unique case (st_q)
        ST_FETCH: begin
          if (chim_mode_key_q == 8'd0) begin
            ost_re_c    = 1'b1;
            ost_raddr_c = chim_local_idx_q[4:0];
          end
        end

        ST_WAIT_NANO: begin
          if (nano_sent_q && !nano_trap_v_w && nano_emit_v_w && (nano_emit_cnt_w == 2'd0) &&
              nano_emit_is_cs_w && (guest_bytes_q[7:0] == chim_cond_pop_op_q) && (osp_q >= 6'd5)) begin
            ost_re_c    = 1'b1;
            ost_raddr_c = osp_q[4:0] - 5'd5;
          end
        end

        ST_EXEC: begin
          if (c0_valid_c || (cur_ir_q == INSN_WFI)) begin
            // handled above (or no regfile write)
          end else if (amo_valid_c) begin
            if (!amo_is_lr_c && amo_is_sc_c &&
                !(rsv_valid_q && (rsv_addr_q == rs1_val_c[63:3])) &&
                (rd_idx_c != 5'd0)) begin
              rf_we_c    = 1'b1;
              rf_waddr_c = rd_idx_c;
              rf_wdata_c = 64'd1;
            end
          end else if (!base_ctl_w.valid || base_ctl_w.is_ecall || base_ctl_w.is_ebreak ||
                       base_ctl_w.is_mret || base_ctl_w.is_muldiv ||
                       (base_ctl_w.mem_kind != mosaic_pkg::MEM_NONE)) begin
            // no immediate regfile write
          end else if (base_ctl_w.csr_reads || base_ctl_w.csr_writes) begin
            if (csr_legal_c) begin
              if (base_ctl_w.reg_write && (rd_idx_c != 5'd0)) begin
                rf_we_c    = 1'b1;
                rf_waddr_c = rd_idx_c;
                rf_wdata_c = csr_rdata_c;
              end
              if (base_ctl_w.csr_writes && (base_ctl_w.csr_addr == CSR_CHIM_LOCAL_DATA)) begin
                if (chim_local_idx_q[5]) begin
                  ost_we_c    = 1'b1;
                  ost_waddr_c = chim_local_idx_q[4:0];
                  ost_wdata_c = csr_wdata_c;
                end else begin
                  wloc_we_c    = 1'b1;
                  wloc_waddr_c = chim_local_idx_q[4:0];
                  wloc_wdata_c = csr_wdata_c;
                end
              end
            end
          end else begin
            if (base_ctl_w.reg_write && (rd_idx_c != 5'd0)) begin
              rf_we_c    = 1'b1;
              rf_waddr_c = rd_idx_c;
              rf_wdata_c = base_ctl_w.writes_link ? rv_link_c : alu_res_w;
            end
          end
        end

        ST_WAIT_MD: begin
          if (md_res_v_w) begin
            if (md_to_ostack_q) begin
              if (osp_q >= 6'd5) begin
                ost_re_c    = 1'b1;
                ost_raddr_c = osp_q[4:0] - 5'd5;
              end
            end else if (base_ctl_w.reg_write && (rd_idx_c != 5'd0)) begin
              rf_we_c    = 1'b1;
              rf_waddr_c = rd_idx_c;
              rf_wdata_c = md_res_data_w;
            end
          end
        end

        ST_DMEM_WB: begin
          if (dmem_ost_fix_q == 2'd2) begin
            ost_re_c    = 1'b1;
            ost_raddr_c = osp_q[4:0] - 5'd4;
          end
          if (wb_sent_q && wb_ack_i && !wb_err_i) begin
            if (dmem_is_sc_q) begin
              if (dmem_rd_q != 5'd0) begin
                rf_we_c    = 1'b1;
                rf_waddr_c = dmem_rd_q;
                rf_wdata_c = 64'd0;
              end
            end else if (!dmem_we_q && !dmem_to_ostack_q && (dmem_rd_q != 5'd0)) begin
              rf_we_c    = 1'b1;
              rf_waddr_c = dmem_rd_q;
              rf_wdata_c = dmem_ext_c;
            end
          end
        end

        ST_OST_REFILL: begin
          ost_re_c    = 1'b1;
          ost_raddr_c = osp_q[4:0] - 5'd4;
        end

        ST_AMO_WR_WB: begin
          if (wb_sent_q && wb_ack_i && !wb_err_i && (dmem_rd_q != 5'd0)) begin
            rf_we_c    = 1'b1;
            rf_waddr_c = dmem_rd_q;
            rf_wdata_c = amo_ext_v;
          end
        end

        default: ;
      endcase
    end
  end

  // Clean unreset synchronous 1R1W BSRAM blocks (8 x GW5A SDPX9B total: 4 GPR + 2 Locals + 2 OStack!)
  always_ff @(posedge clk_i) begin : ff_bsram_rf_rs1
    if (rf_we_c) regs_rs1_mem[rf_waddr_c] <= rf_wdata_c;
    if (rf_re_c) rf_rd1_q                 <= regs_rs1_mem[rf_r1_addr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_rs2
    if (rf_we_c) regs_rs2_mem[rf_waddr_c] <= rf_wdata_c;
    if (rf_re_c) rf_rd2_q                 <= regs_rs2_mem[rf_r2_addr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_byp
    if (rst_i) begin
      rf_byp1_q     <= 1'b0;
      rf_byp2_q     <= 1'b0;
      rf_byp_data_q <= 64'd0;
    end else if (rf_re_c) begin
      rf_byp1_q     <= rf_we_c && (rf_waddr_c == rf_r1_addr_c);
      rf_byp2_q     <= rf_we_c && (rf_waddr_c == rf_r2_addr_c);
      rf_byp_data_q <= rf_wdata_c;
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_wlocals
    if (wloc_we_c) wlocals_mem[wloc_waddr_c] <= wloc_wdata_c;
    if (wloc_re_c) wloc_rd_q                 <= wlocals_mem[wloc_raddr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_wloc_byp
    if (rst_i) begin
      wloc_byp_v_q    <= 1'b0;
      wloc_byp_data_q <= 64'd0;
    end else if (wloc_re_c) begin
      wloc_byp_v_q    <= wloc_we_c && (wloc_waddr_c == wloc_raddr_c);
      wloc_byp_data_q <= wloc_wdata_c;
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_ostack
    if (ost_we_c) ostack_mem[ost_waddr_c] <= ost_wdata_c;
    if (ost_re_c) ost_rd_q                <= ostack_mem[ost_raddr_c];
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_core_ok_w = &{1'b0,
      alu_zero_w, btgt_link_w,
      nano_cfg_ready_w, nano_cfg_reject_w, nano_xcmd_ready_w,
      nano_emit_gpc_w, nano_emit_cs_taken_w,
      nano_emit_is_v128_w, nano_emit_uoc_hit_w,
      nano_cstack_top_pc_w, nano_cstack_top_meta_w,
      uoc_scrub_busy_w, exec_const_val_c,
      leb_memoff_c[63:32],
      base_ctl_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : rv64ima_chimera_nano_core

`default_nettype wire
`endif // RV64IMA_CHIMERA_NANO_CORE_SV_
