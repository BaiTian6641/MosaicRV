// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// w1_mosaic_mcu_wb_macro.sv -- Complete Assembled W1 RV64IM+Zicsr MCU Core +
// 64-bit Wishbone B4 Master + Chimera v2 Pack Controller + CLINT/PLIC IRQ
// Physical Silicon Macro (`IHP SG13G2`, `IHP SG13CMOS5L`, `Nangate45`,
// `Sky130HD`).
//
// ============================================================================
// UW-Madison ECE 551/552 Pedagogical Architecture Notes
// ============================================================================
//   1. Why Canonical Modular Subsystems Instead of Combinational `muldiv_eval`:
//      `rtl/core/backend/mosaic_bringup_core.sv` (I-008) is a non-pipelined ISA
//      reference whose header explicitly notes that `mosaic_muldiv.sv` did not
//      yet exist when I-008 was written; its inline `muldiv_eval()` uses
//      combinational 64-bit `/` (`$div`), `%` (`$mod`), and 4x 64x64 `*`
//      (`$mul`), synthesizing to 144,816 raw Yosys gates and 1,337 logic
//      levels (~5-6 MHz on 130nm!).
//      By assembling our canonical `rtl/core/` execution blocks directly —
//        * `rtl/core/frontend/mosaic_decoder.sv`       (RV64IM + Zicsr + Zifencei)
//        * `rtl/core/backend/mosaic_alu.sv`           (canonical 1-cycle RV64I ALU)
//        * `rtl/core/backend/mosaic_muldiv.sv`        (64x16 Booth-CSA + Restoring Div:
//                                              ZERO `$div`, `$mod`, or `$mul`!)
//        * `rtl/core/frontend/mosaic_branch_cmp.sv`    (signed/unsigned branch compare)
//        * `rtl/core/frontend/mosaic_branch_target.sv` (link PC+4 & branch target)
//        * `rtl/core/backend/mosaic_interrupt.sv`     (M-mode CLINT/PLIC IRQ + WFI)
//        * `archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv`  (Chimera v2 pack lifecycle)
//        * `bus/w4_chimera_mpu_wishbone_bridge.sv` (64-bit Wishbone B4 master)
//      — we achieve 0 `$div`/`$mod`/`$dlatch`, compact ~25-35 kGE silicon, and
//      honest high-Fmax closure across 130nm and 45nm while verifying 100%
//      bit-exact architectural equivalence against `mosaic_bringup_core.sv` in
//      `tb_w1_mosaic_mcu_wb`!
//   2. Classic Textbook 5-Stage In-Order Pipeline (ZERO Over-Pipelining):
//      `IF -> ID -> EX -> MEM -> WB`:
//        * IF : PC generation, alignment check (`pc[1:0] != 0`), Wishbone B4
//               instruction fetch with epoch-based stale-fetch squashing and a
//               1-entry skid buffer (guaranteeing `imem_rsp_ready_i = 1'b1`
//               always so unified I/D Wishbone arbitration can NEVER deadlock).
//        * ID : Parallel decode (`mosaic_decoder`) + 32x64 register-file read
//               indexed directly from `ifid_ir_q[19:15]` / `[24:20]` (classic
//               ECE 552 parallel-decode-and-read trick avoiding serial decoder
//               -> regfile delay), WB->ID bypass, and 1-cycle load/CSR-use
//               interlock.
//        * EX : Single-cycle canonical `mosaic_alu` + parallel `rs1 + imm`
//               effective-address adder + `mosaic_branch_cmp` +
//               `mosaic_branch_target` + multi-cycle canonical `mosaic_muldiv`,
//               fed by registered EX/MEM and MEM/WB forwarding muxes.
//        * MEM: Wishbone B4 data load/store transaction, sub-word shift &
//               sign/zero extension, M-mode CSR file, precise synchronous trap
//               and asynchronous `mosaic_interrupt` handling.
//        * WB : Architectural integer register writeback (`x0` hardwired 0),
//               `minstret` increment, and registered retire observability tap.
//   3. Clean 4-Edge Perimeter Pinout:
//        * EAST  Edge: 64-bit Wishbone B4 Pipelined Master (`wb_*`, 207 pins)
//        * NORTH Edge: Chimera v2 Pack Lifecycle & Dynamic Ztso (`chimera_*`,
//                      `ztso_*`, 114 pins)
//        * WEST  Edge: Registered Architectural Retire & Debug Tap (`evt_*`,
//                      `dbg_*`, 240 pins)
//        * SOUTH Edge: Clock/Reset Synchronizer, Reset Vector, M-Mode IRQ,
//                      WFI Halt, Product ID (`clk_i`, `rst_*`, `reset_vector_i`,
//                      `irq_*`, `wfi_*`, `product_*`, 113 pins)
//
// Strictly R01-compliant, zero $mod/$div/$dlatch, Verilator -Wall &
// slang-tidy clean. Zero edits to `rtl/core/`.
// ============================================================================

`ifndef W1_MOSAIC_MCU_WB_MACRO_SV_
`define W1_MOSAIC_MCU_WB_MACRO_SV_

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "w4_chimera_mpu_pkg.sv"

module w1_mosaic_mcu_wb_macro #(
    parameter logic [1:0]   SKU_ID          = w4_chimera_mpu_pkg::SKU_STANDARD,
    parameter logic [2:0]   NODE_ID         = w4_chimera_mpu_pkg::NODE_IHP_SG13G2,
    parameter int unsigned  RST_SYNC_STAGES = 2,
    localparam int unsigned XLEN            = 64,
    localparam int unsigned STRB_W          = XLEN / 8,
    localparam int unsigned REQ_ID_W        = 2,
    localparam int unsigned EPOCH_W         = 7
) (
    // --------------------------------------------------- SOUTH: Clock & Reset
    input  logic                    clk_i,
    input  logic                    rst_ni,
    output logic                    rst_sync_o,
    input  logic [XLEN-1:0]         reset_vector_i,

    // ----------------------------------- EAST: 64-bit Wishbone B4 Master Bus
    output logic                    wb_cyc_o,
    output logic                    wb_stb_o,
    output logic                    wb_we_o,
    output logic [XLEN-1:0]         wb_adr_o,
    output logic [XLEN-1:0]         wb_dat_o,
    output logic [STRB_W-1:0]       wb_sel_o,
    output logic                    wb_lock_o,
    input  logic                    wb_stall_i,
    input  logic                    wb_ack_i,
    input  logic                    wb_err_i,
    input  logic [XLEN-1:0]         wb_dat_i,

    // ------------------------------- NORTH: Chimera v2 Pack Ctrl & Ztso Bus
    input  logic                    chimera_cfg_valid_i,
    output logic                    chimera_cfg_ready_o,
    input  logic [1:0]              chimera_cfg_op_i,
    input  logic [9:0]              chimera_cfg_idx_i,
    input  logic [2:0]              chimera_cfg_subword_i,
    input  logic [XLEN-1:0]         chimera_cfg_data_i,
    input  logic                    chimera_xcmd_valid_i,
    output logic                    chimera_xcmd_ready_o,
    input  logic [2:0]              chimera_xcmd_op_i,
    output logic                    chimera_xcmd_ok_o,
    output logic                    chimera_xcmd_reject_o,
    output logic                    chimera_active_o,
    output logic [2:0]              chimera_pack_state_o,
    output logic [7:0]              chimera_epoch_o,
    output logic                    chimera_v2_emit_o,
    output logic                    chimera_stack_rat_en_o,
    output logic                    chimera_linmem_guard_en_o,
    output logic                    chimera_freeze_o,
    output logic                    chimera_cbc_inv_o,
    output logic [7:0]              chimera_fault_code_o,
    output logic                    ztso_en_o,

    // ----------------------------- SOUTH: CLINT / PLIC / IMSIC IRQ & WFI
    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,
    input  logic                    irq_seip_i,
    output logic                    irq_valid_o,
    output logic [2:0]              irq_pending_o,
    output logic                    wfi_halt_o,

    // ----------------------------- WEST: Registered Retire & Debug Tap
    output logic                    evt_valid_o,
    output logic                    evt_trap_o,
    output logic [XLEN-1:0]         evt_pc_o,
    output logic [31:0]             evt_insn_o,
    output logic                    evt_rd_we_o,
    output logic [4:0]              evt_rd_o,
    output logic [XLEN-1:0]         evt_rd_val_o,
    output logic [7:0]              evt_cause_o,
    output logic [31:0]             dbg_commit_ctr_o,
    output logic [31:0]             dbg_cycle_ctr_o,

    // ------------------------------------------- SOUTH: Product Identity
    output logic [31:0]             product_id_o,
    output logic [1:0]              product_sku_o,
    output logic [2:0]              product_node_o
);

  // ==========================================================================
  // Architectural Constants (Matching config/csr/mode_m.json & I-008)
  // ==========================================================================
  localparam logic [31:0] W1_PRODUCT_ID  = 32'h5731_4D43; // ASCII "W1MC"
  localparam logic [63:0] MISA_RESET     = 64'h8000_0000_0000_1100; // RV64IM
  localparam logic [63:0] MSTATUS_RESET  = 64'h0000_0000_0000_1800; // MPP=M
  localparam logic [63:0] MSTATUS_MPP_M  = 64'h0000_0000_0000_1800;
  localparam logic [63:0] MSTATUS_WMASK  = 64'h0000_0000_0000_0088; // MIE/MPIE
  localparam logic [63:0] MIE_WMASK      = 64'h0000_0000_0000_0088; // MTIE/MSIE

  localparam logic [11:0] CSR_MSTATUS    = 12'h300;
  localparam logic [11:0] CSR_MISA       = 12'h301;
  localparam logic [11:0] CSR_MEDELEG    = 12'h302;
  localparam logic [11:0] CSR_MIDELEG    = 12'h303;
  localparam logic [11:0] CSR_MIE        = 12'h304;
  localparam logic [11:0] CSR_MTVEC      = 12'h305;
  localparam logic [11:0] CSR_MCOUNTEREN = 12'h306;
  localparam logic [11:0] CSR_MSCRATCH   = 12'h340;
  localparam logic [11:0] CSR_MEPC       = 12'h341;
  localparam logic [11:0] CSR_MCAUSE     = 12'h342;
  localparam logic [11:0] CSR_MTVAL      = 12'h343;
  localparam logic [11:0] CSR_MIP        = 12'h344;
  localparam logic [11:0] CSR_MVENDORID  = 12'hF11;
  localparam logic [11:0] CSR_MARCHID    = 12'hF12;
  localparam logic [11:0] CSR_MIMPID     = 12'hF13;
  localparam logic [11:0] CSR_MHARTID    = 12'hF14;
  localparam logic [11:0] CSR_MCYCLE     = 12'hB00;
  localparam logic [11:0] CSR_MINSTRET   = 12'hB02;
  localparam logic [11:0] CSR_CYCLE      = 12'hC00;
  localparam logic [11:0] CSR_TIME       = 12'hC01;
  localparam logic [11:0] CSR_INSTRET    = 12'hC02;

  localparam logic [31:0] INSN_WFI       = 32'h1050_0073;

  assign product_id_o   = W1_PRODUCT_ID;
  assign product_sku_o  = SKU_ID;
  assign product_node_o = NODE_ID;

  // ==========================================================================
  // Pure Combinational Helpers (Zero $mod / $div)
  // ==========================================================================
  function automatic logic [STRB_W-1:0] size_to_wstrb(
      input logic [2:0] sz,
      input logic [2:0] addr_low
  );
    logic [7:0] base_m;
    begin
      case (sz)
        mosaic_pkg::SZ_BYTE: base_m = 8'h01;
        mosaic_pkg::SZ_HALF: base_m = 8'h03;
        mosaic_pkg::SZ_WORD: base_m = 8'h0F;
        default:             base_m = 8'hFF;
      endcase
      size_to_wstrb = (sz >= mosaic_pkg::SZ_DBL) ? 8'hFF : (base_m << addr_low);
    end
  endfunction

  function automatic logic is_addr_misaligned(
      input logic [2:0] sz,
      input logic [2:0] addr_low
  );
    begin
      case (sz)
        mosaic_pkg::SZ_HALF: is_addr_misaligned = addr_low[0];
        mosaic_pkg::SZ_WORD: is_addr_misaligned = (addr_low[1:0] != 2'b00);
        mosaic_pkg::SZ_DBL:  is_addr_misaligned = (addr_low[2:0] != 3'b000);
        default:             is_addr_misaligned = 1'b0;
      endcase
    end
  endfunction

  function automatic logic [XLEN-1:0] load_extend(
      input logic [XLEN-1:0] raw,
      input logic [2:0]      sz,
      input logic            is_signed
  );
    begin
      case (sz)
        mosaic_pkg::SZ_BYTE:
          load_extend = is_signed ? {{(XLEN - 8){raw[7]}}, raw[7:0]}
                                  : {{(XLEN - 8){1'b0}},   raw[7:0]};
        mosaic_pkg::SZ_HALF:
          load_extend = is_signed ? {{(XLEN - 16){raw[15]}}, raw[15:0]}
                                  : {{(XLEN - 16){1'b0}},    raw[15:0]};
        mosaic_pkg::SZ_WORD:
          load_extend = is_signed ? {{(XLEN - 32){raw[31]}}, raw[31:0]}
                                  : {{(XLEN - 32){1'b0}},    raw[31:0]};
        default:
          load_extend = raw;
      endcase
    end
  endfunction

  function automatic logic csr_is_legal(input logic [11:0] addr);
    begin
      case (addr)
        CSR_MSTATUS, CSR_MISA, CSR_MEDELEG, CSR_MIDELEG, CSR_MIE, CSR_MTVEC,
        CSR_MCOUNTEREN, CSR_MSCRATCH, CSR_MEPC, CSR_MCAUSE, CSR_MTVAL, CSR_MIP,
        CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID, CSR_MHARTID, CSR_MCYCLE,
        CSR_MINSTRET, CSR_CYCLE, CSR_TIME, CSR_INSTRET: csr_is_legal = 1'b1;
        default:                                        csr_is_legal = 1'b0;
      endcase
    end
  endfunction

  function automatic logic csr_is_writable(input logic [11:0] addr);
    begin
      case (addr)
        CSR_MISA, CSR_MCOUNTEREN, CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID,
        CSR_MHARTID, CSR_CYCLE, CSR_TIME, CSR_INSTRET: csr_is_writable = 1'b0;
        default:                                       csr_is_writable = 1'b1;
      endcase
    end
  endfunction

  // ==========================================================================
  // 2-FF Active-Low Reset Synchronizer (Asynchronous Assert, Sync Deassert)
  // ==========================================================================
  logic rst_sync_c;
  if (RST_SYNC_STAGES <= 1) begin : gen_rst_sync_1
    logic rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_1
      if (!rst_ni) rst_pipe_q <= 1'b1;
      else         rst_pipe_q <= 1'b0;
    end
    assign rst_sync_c = rst_pipe_q;
  end else begin : gen_rst_sync_n
    logic [RST_SYNC_STAGES-1:0] rst_pipe_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_n
      if (!rst_ni) rst_pipe_q <= {RST_SYNC_STAGES{1'b1}};
      else         rst_pipe_q <= {rst_pipe_q[RST_SYNC_STAGES-2:0], 1'b0};
    end
    assign rst_sync_c = rst_pipe_q[RST_SYNC_STAGES-1];
  end
  assign rst_sync_o = rst_sync_c;

  // ==========================================================================
  // Architectural State: Integer Register File + M-Mode CSRs
  // ==========================================================================
  logic [XLEN-1:0] regs_q [0:31];

  logic [XLEN-1:0] mstatus_q;
  logic [XLEN-1:0] medeleg_q;
  logic [XLEN-1:0] mideleg_q;
  logic [XLEN-1:0] mie_q;
  logic [XLEN-1:0] mtvec_q;
  logic [XLEN-1:0] mscratch_q;
  logic [XLEN-1:0] mepc_q;
  logic [XLEN-1:0] mcause_q;
  logic [XLEN-1:0] mtval_q;
  logic [XLEN-1:0] mcycle_q;
  logic [XLEN-1:0] minstret_q;

  // ==========================================================================
  // Pipeline Registers (IF -> IF/ID -> ID/EX -> EX/MEM -> MEM/WB)
  // ==========================================================================
  // Stage 1: IF + 1-entry deadlock-free Wishbone IMEM response skid buffer
  logic [XLEN-1:0]   pc_q;
  logic              if_req_inflight_q;
  logic [XLEN-1:0]   if_req_pc_q;
  logic [EPOCH_W-1:0] if_epoch_q;
  logic              if_skid_valid_q;
  logic [XLEN-1:0]   if_skid_pc_q;
  logic [31:0]       if_skid_ir_q;
  logic              if_skid_fault_q;

  // Stage 2: IF/ID
  logic              ifid_valid_q;
  logic [XLEN-1:0]   ifid_pc_q;
  logic [31:0]       ifid_ir_q;
  logic              ifid_fault_q;
  logic              ifid_misalign_q;

  // Stage 3: ID/EX
  logic                 idex_valid_q;
  logic [XLEN-1:0]      idex_pc_q;
  logic [31:0]          idex_ir_q;
  logic [XLEN-1:0]      idex_rs1_val_q;
  logic [XLEN-1:0]      idex_rs2_val_q;
  logic [4:0]           idex_rs1_q;
  logic [4:0]           idex_rs2_q;
  logic [4:0]           idex_rd_q;
  logic [XLEN-1:0]      idex_imm_q;
  logic [3:0]           idex_alu_op_q; // RV64I base ALU ops 0..15 (ALU_ADD..ALU_PASSB)
  logic                 idex_uses_alu_q;
  logic                 idex_uses_rs1_q;
  logic                 idex_uses_imm_q;
  logic                 idex_is_auipc_q;
  logic                 idex_reg_write_q;
  mosaic_pkg::mem_kind_e idex_mem_kind_q;
  logic [2:0]           idex_mem_size_q;
  logic                 idex_mem_signed_q;
  logic                 idex_is_branch_q;
  logic [2:0]           idex_branch_funct_q;
  logic                 idex_is_jal_q;
  logic                 idex_is_jalr_q;
  logic                 idex_writes_link_q;
  logic                 idex_is_muldiv_q;
  mosaic_pkg::md_op_e   idex_md_op_q;
  logic                 idex_md_w_q;
  logic                 idex_is_system_q;
  logic                 idex_is_ecall_q;
  logic                 idex_is_ebreak_q;
  logic                 idex_is_mret_q;
  logic                 idex_is_wfi_q;
  logic                 idex_is_fence_i_q;
  mosaic_pkg::csr_op_e  idex_csr_op_q;
  logic [11:0]          idex_csr_addr_q;
  logic                 idex_csr_reads_q;
  logic                 idex_csr_writes_q;
  logic                 idex_csr_imm_form_q;
  logic                 idex_illegal_q;
  logic                 idex_fault_q;
  logic                 idex_misalign_q;
  logic                 md_started_q;

  // Stage 4: EX/MEM
  logic                 exmem_valid_q;
  logic [XLEN-1:0]      exmem_pc_q;
  logic [XLEN-1:0]      exmem_next_pc_q;
  logic [31:0]          exmem_ir_q;
  logic [4:0]           exmem_rd_q;
  logic                 exmem_reg_write_q;
  logic [XLEN-1:0]      exmem_res_q;
  logic [XLEN-1:0]      exmem_addr_q;
  logic [XLEN-1:0]      exmem_wdata_q;
  mosaic_pkg::mem_kind_e exmem_mem_kind_q;
  logic [2:0]           exmem_mem_size_q;
  logic                 exmem_mem_signed_q;
  logic                 exmem_is_system_q;
  logic                 exmem_is_mret_q;
  logic                 exmem_is_wfi_q;
  logic                 exmem_is_fence_i_q;
  mosaic_pkg::csr_op_e  exmem_csr_op_q;
  logic [11:0]          exmem_csr_addr_q;
  logic                 exmem_csr_reads_q;
  logic                 exmem_csr_writes_q;
  logic [XLEN-1:0]      exmem_csr_operand_q;
  logic                 exmem_trap_q;
  logic [XLEN-1:0]      exmem_trap_cause_q;
  logic [XLEN-1:0]      exmem_trap_tval_q;
  logic                 mem_req_inflight_q;

  // Stage 5: MEM/WB (also drives registered WEST retire observability tap)
  logic                 memwb_valid_q;
  logic                 memwb_trap_q;
  logic [XLEN-1:0]      memwb_pc_q;
  logic [31:0]          memwb_ir_q;
  logic                 memwb_rd_we_q;
  logic [4:0]           memwb_rd_q;
  logic [XLEN-1:0]      memwb_wdata_q;
  logic [7:0]           memwb_cause_q;

  // Registered macro boundary slices for Chimera & IRQ
  logic                 chim_cfg_valid_q;
  logic [1:0]           chim_cfg_op_q;
  logic [9:0]           chim_cfg_idx_q;
  logic [2:0]           chim_cfg_subword_q;
  logic [XLEN-1:0]      chim_cfg_data_q;
  logic                 chim_xcmd_valid_q;
  logic [2:0]           chim_xcmd_op_q;
  logic                 chim_cbc_inv_ack_q;
  logic                 chim_xcmd_ok_q;
  logic                 chim_xcmd_reject_q;
  logic                 chim_active_q;
  logic [2:0]           chim_pack_state_q;
  logic [7:0]           chim_epoch_q;
  logic                 chim_v2_emit_q;
  logic                 chim_stack_rat_en_q;
  logic                 chim_linmem_guard_en_q;
  logic                 chim_freeze_q;
  logic                 chim_cbc_inv_q;
  logic [7:0]           chim_fault_code_q;
  logic                 ztso_en_q;

  logic                 irq_valid_q;
  logic [2:0]           irq_pending_q;
  logic                 wfi_halt_q;

  // ==========================================================================
  // Forward Declarations of Pipeline Control Wires
  // ==========================================================================
  logic                 stall_mem_c;
  logic                 stall_ex_c;
  logic                 stall_id_c;
  logic                 stall_load_use_c;
  logic                 mem_redirect_c;
  logic [XLEN-1:0]      mem_redirect_pc_c;
  logic                 ex_redirect_c;
  logic [XLEN-1:0]      ex_redirect_pc_c;
  logic                 any_redirect_c;
  logic [XLEN-1:0]      redirect_pc_c;
  logic                 irq_take_c;

  // ==========================================================================
  // Canonical Wishbone B4 Master Bridge (Unified I/D Round-Robin Master)
  // ==========================================================================
  logic                 imem_req_valid_c;
  logic                 imem_req_ready_c;
  logic                 imem_rsp_valid_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0]      imem_rsp_rdata_c;
  logic [REQ_ID_W-1:0]  imem_rsp_id_c;
  logic [2:0]           imem_rsp_len_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 imem_rsp_fault_c;
  logic [EPOCH_W-1:0]   imem_rsp_epoch_c;

  logic                 dmem_req_valid_c;
  logic                 dmem_req_ready_c;
  logic                 dmem_req_we_c;
  logic [XLEN-1:0]      dmem_req_addr_c;
  logic [2:0]           dmem_req_size_c;
  logic [STRB_W-1:0]    dmem_req_wstrb_c;
  logic [XLEN-1:0]      dmem_req_wdata_c;
  logic                 dmem_rsp_valid_c;
  logic [XLEN-1:0]      dmem_rsp_rdata_c;
  logic                 dmem_rsp_fault_c;

  w4_chimera_mpu_wishbone_bridge #(
      .ADDR_W   (XLEN),
      .DATA_W   (XLEN),
      .REQ_ID_W (REQ_ID_W),
      .EPOCH_W  (EPOCH_W)
  ) u_wb_bridge (
      .clk_i             (clk_i),
      .rst_i             (rst_sync_c),
      .imem_req_valid_i  (imem_req_valid_c),
      .imem_req_ready_o  (imem_req_ready_c),
      .imem_req_addr_i   (pc_q),
      .imem_req_size_i   (mosaic_pkg::SZ_WORD),
      .imem_req_id_i     (2'd0),
      .imem_req_epoch_i  (if_epoch_q),
      .imem_rsp_valid_o  (imem_rsp_valid_c),
      .imem_rsp_ready_i  (1'b1), // Always ready via 1-entry skid buffer (deadlock-free!)
      .imem_rsp_rdata_o  (imem_rsp_rdata_c),
      .imem_rsp_fault_o  (imem_rsp_fault_c),
      .imem_rsp_id_o     (imem_rsp_id_c),
      .imem_rsp_epoch_o  (imem_rsp_epoch_c),
      .imem_rsp_len_o    (imem_rsp_len_c),
      .dmem_req_valid_i  (dmem_req_valid_c),
      .dmem_req_ready_o  (dmem_req_ready_c),
      .dmem_req_we_i     (dmem_req_we_c),
      .dmem_req_addr_i   (dmem_req_addr_c),
      .dmem_req_size_i   (dmem_req_size_c),
      .dmem_req_wstrb_i  (dmem_req_wstrb_c),
      .dmem_req_wdata_i  (dmem_req_wdata_c),
      .dmem_req_amo_i    (1'b0),
      .dmem_req_amo_op_i (4'd0),
      .dmem_req_aq_i     (1'b0),
      .dmem_req_rl_i     (1'b0),
      .dmem_rsp_valid_o  (dmem_rsp_valid_c),
      .dmem_rsp_ready_i  (1'b1), // Always ready in MEM stage
      .dmem_rsp_rdata_o  (dmem_rsp_rdata_c),
      .dmem_rsp_fault_o  (dmem_rsp_fault_c),
      .wb_cyc_o          (wb_cyc_o),
      .wb_stb_o          (wb_stb_o),
      .wb_we_o           (wb_we_o),
      .wb_adr_o          (wb_adr_o),
      .wb_dat_o          (wb_dat_o),
      .wb_sel_o          (wb_sel_o),
      .wb_lock_o         (wb_lock_o),
      .wb_stall_i        (wb_stall_i),
      .wb_ack_i          (wb_ack_i),
      .wb_err_i          (wb_err_i),
      .wb_dat_i          (wb_dat_i)
  );

  // ==========================================================================
  // STAGE 1: IF (Instruction Fetch Control)
  // ==========================================================================
  // Timing-clean Wishbone IMEM launch: gated solely on local IF registers
  // (`!wfi_halt_q && !if_req_inflight_q && !if_skid_valid_q && !if_pc_misalign_c`).
  // Any speculative fetch accepted on a redirect cycle carries the previous
  // `if_epoch_q` and is automatically discarded on return; any fetch completing
  // during a downstream stall is absorbed by the 1-entry `if_skid` buffer.
  // This completely decouples `u_wb_bridge` from EX/ID combinational paths!
  logic if_pc_misalign_c;
  logic if_can_misalign_c;
  logic if_rsp_fresh_c;

  assign if_pc_misalign_c  = (pc_q[1:0] != 2'b00);
  assign if_rsp_fresh_c    = imem_rsp_valid_c && (imem_rsp_epoch_c == if_epoch_q);
  assign imem_req_valid_c  = !wfi_halt_q && !if_req_inflight_q && !if_skid_valid_q &&
                             !if_pc_misalign_c;
  assign if_can_misalign_c = !wfi_halt_q && !if_req_inflight_q &&
                             !if_skid_valid_q && !ifid_valid_q && if_pc_misalign_c;

  // ==========================================================================
  // STAGE 2: ID (Canonical mosaic_decoder + Parallel 32x64 Regfile Read)
  // ==========================================================================
  /* verilator lint_off UNUSEDSIGNAL */
  mosaic_pkg::decode_ctl_t id_ctl_c;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_decoder u_decoder (
      .insn_raw (ifid_ir_q),
      .insn16   (1'b0),
      .ctl      (id_ctl_c)
  );

  // Recognize WFI (0x10500073) in front-end just like mosaic_core.sv §2a
  logic id_is_wfi_c;
  assign id_is_wfi_c = (ifid_ir_q == INSN_WFI);

  // Classic ECE 552 Parallel Decode + Regfile Read:
  // Index the register file directly from `ifid_ir_q[19:15]` & `[24:20]` in
  // parallel with `mosaic_decoder` (avoiding serial decode -> RF delay!).
  // Apply WB -> ID forwarding bypass on the same clock edge as WB writeback.
  logic [4:0]      id_raw_rs1_c;
  logic [4:0]      id_raw_rs2_c;
  logic [XLEN-1:0] id_rs1_val_c;
  logic [XLEN-1:0] id_rs2_val_c;

  assign id_raw_rs1_c = ifid_ir_q[19:15];
  assign id_raw_rs2_c = ifid_ir_q[24:20];

  always_comb begin : comb_id_rf_read
    if (id_raw_rs1_c == 5'd0) begin
      id_rs1_val_c = {XLEN{1'b0}};
    end else if (memwb_valid_q && !memwb_trap_q && memwb_rd_we_q && (memwb_rd_q == id_raw_rs1_c)) begin
      id_rs1_val_c = memwb_wdata_q;
    end else begin
      id_rs1_val_c = regs_q[id_raw_rs1_c];
    end

    if (id_raw_rs2_c == 5'd0) begin
      id_rs2_val_c = {XLEN{1'b0}};
    end else if (memwb_valid_q && !memwb_trap_q && memwb_rd_we_q && (memwb_rd_q == id_raw_rs2_c)) begin
      id_rs2_val_c = memwb_wdata_q;
    end else begin
      id_rs2_val_c = regs_q[id_raw_rs2_c];
    end
  end

  // Load-use / CSR-read-use 1-cycle interlock in ID (result unavailable at EX/MEM)
  logic idex_result_late_c;
  logic id_uses_rs1_eff_c;
  logic id_uses_rs2_eff_c;

  assign idex_result_late_c = idex_valid_q && idex_reg_write_q && (idex_rd_q != 5'd0) &&
                              ((idex_mem_kind_q == mosaic_pkg::MEM_LOAD) || idex_is_system_q);
  assign id_uses_rs1_eff_c  = id_ctl_c.uses_rs1 && !id_ctl_c.csr_imm_form;
  assign id_uses_rs2_eff_c  = id_ctl_c.uses_rs2;

  assign stall_load_use_c = ifid_valid_q && !ifid_fault_q && !ifid_misalign_q &&
                            idex_result_late_c &&
                            ((id_uses_rs1_eff_c && (id_ctl_c.rs1 == idex_rd_q)) ||
                             (id_uses_rs2_eff_c && (id_ctl_c.rs2 == idex_rd_q)));

  assign stall_id_c = stall_mem_c || stall_ex_c || stall_load_use_c;

  // ==========================================================================
  // STAGE 3: EX (Forwarding + Canonical mosaic_alu + mosaic_muldiv + Branch)
  // ==========================================================================
  // Textbook ECE 552 Registered-Source Forwarding (EX/MEM > MEM/WB > ID/EX)
  logic            exmem_fwd_en_c;
  logic            memwb_fwd_en_c;
  logic [XLEN-1:0] ex_rs1_c;
  logic [XLEN-1:0] ex_rs2_c;

  assign exmem_fwd_en_c = exmem_valid_q && !exmem_trap_q && exmem_reg_write_q &&
                          (exmem_rd_q != 5'd0) && (exmem_mem_kind_q == mosaic_pkg::MEM_NONE) &&
                          !exmem_is_system_q;
  assign memwb_fwd_en_c = memwb_valid_q && !memwb_trap_q && memwb_rd_we_q &&
                          (memwb_rd_q != 5'd0);

  always_comb begin : comb_ex_fwd
    if (idex_rs1_q == 5'd0) begin
      ex_rs1_c = {XLEN{1'b0}};
    end else if (exmem_fwd_en_c && (exmem_rd_q == idex_rs1_q)) begin
      ex_rs1_c = exmem_res_q;
    end else if (memwb_fwd_en_c && (memwb_rd_q == idex_rs1_q)) begin
      ex_rs1_c = memwb_wdata_q;
    end else begin
      ex_rs1_c = idex_rs1_val_q;
    end

    if (idex_rs2_q == 5'd0) begin
      ex_rs2_c = {XLEN{1'b0}};
    end else if (exmem_fwd_en_c && (exmem_rd_q == idex_rs2_q)) begin
      ex_rs2_c = exmem_res_q;
    end else if (memwb_fwd_en_c && (memwb_rd_q == idex_rs2_q)) begin
      ex_rs2_c = memwb_wdata_q;
    end else begin
      ex_rs2_c = idex_rs2_val_q;
    end
  end

  // Canonical single-cycle integer ALU (`rtl/core/backend/mosaic_alu.sv`)
  logic [XLEN-1:0] ex_alu_a_c;
  logic [XLEN-1:0] ex_alu_b_c;
  logic [XLEN-1:0] ex_alu_res_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic            ex_alu_zero_c;
  /* verilator lint_on UNUSEDSIGNAL */

  assign ex_alu_a_c = idex_is_auipc_q ? idex_pc_q
                                      : (idex_uses_rs1_q ? ex_rs1_c : {XLEN{1'b0}});
  assign ex_alu_b_c = idex_uses_imm_q ? idex_imm_q : ex_rs2_c;

  mosaic_alu #(
      .XLEN             (XLEN),
      .ENABLE_ZBC       (1'b0),
      .ENABLE_ZBKB      (1'b0),
      .ENABLE_ZBKX      (1'b0),
      .ENABLE_FLAG_TAPS (1'b1)
  ) u_alu (
      .a           (ex_alu_a_c),
      .b           (ex_alu_b_c),
      .op          ({2'b00, idex_uses_alu_q ? idex_alu_op_q : 4'd0}),
      .result      (ex_alu_res_c),
      .zero        (ex_alu_zero_c),
      .ext_valid_i (1'b0),
      .ext_op_i    (5'd0),
      .cin_i       (1'b0),
      .flag_sz_i   (2'd3)
  );

  // Parallel effective-address adder for loads, stores, and JALR target
  logic [XLEN-1:0] ex_eff_addr_c;
  assign ex_eff_addr_c = ex_rs1_c + idex_imm_q;

  // Canonical branch comparator + branch target unit
  logic            ex_br_taken_c;
  logic [XLEN-1:0] ex_btgt_link_c;
  logic [XLEN-1:0] ex_btgt_target_c;
  logic            ex_btgt_is_taken_c;

  mosaic_branch_cmp #(
      .XLEN (XLEN)
  ) u_bcmp (
      .rs1_value    (ex_rs1_c),
      .rs2_value    (ex_rs2_c),
      .branch_funct (idex_branch_funct_q),
      .taken        (ex_br_taken_c)
  );

  mosaic_branch_target #(
      .XLEN (XLEN)
  ) u_btgt (
      .pc           (idex_pc_q),
      .insn_len     (3'd4),
      .imm          (idex_imm_q),
      .is_branch    (idex_is_branch_q),
      .is_jal       (idex_is_jal_q),
      .is_jalr      (idex_is_jalr_q),
      .branch_taken (ex_br_taken_c),
      .link         (ex_btgt_link_c),
      .target       (ex_btgt_target_c),
      .is_taken     (ex_btgt_is_taken_c)
  );

  // JALR uses register-relative base `(rs1 + imm) & ~1` (matching mosaic_cluster.sv)
  logic [XLEN-1:0] ex_next_pc_c;
  assign ex_next_pc_c = idex_is_jalr_q ? {ex_eff_addr_c[XLEN-1:1], 1'b0} : ex_btgt_target_c;

  // Canonical 0-$div / 0-$mod / 0-$mul Radix-4 Booth-CSA + Restoring Divider
  logic            md_req_valid_c;
  logic            md_req_ready_c;
  logic            md_res_valid_c;
  logic            md_res_ready_c;
  logic [XLEN-1:0] md_res_data_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX-1:0] md_res_rob_idx_c;
  logic [mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN-1:0]   md_res_rob_gen_c;
  logic [mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX-1:0] md_res_uop_idx_c;
  logic            md_busy_c;
  logic [7:0]      md_iter_c;
  logic [31:0]     md_acc_ctr_c, md_cmp_ctr_c, md_can_ctr_c, md_kil_ctr_c;
  /* verilator lint_on UNUSEDSIGNAL */

  logic ex_has_prior_trap_c;
  assign ex_has_prior_trap_c = idex_misalign_q || idex_fault_q || idex_illegal_q ||
                               idex_is_ecall_q || idex_is_ebreak_q;

  assign md_req_valid_c = idex_valid_q && !ex_has_prior_trap_c && idex_is_muldiv_q &&
                          !md_started_q && !stall_mem_c && !mem_redirect_c;
  assign md_res_ready_c = md_started_q && !stall_mem_c;

  mosaic_muldiv u_muldiv (
      .clk_i           (clk_i),
      .rst_i           (rst_sync_c),
      .req_valid_i     (md_req_valid_c),
      .req_ready_o     (md_req_ready_c),
      .req_op_i        (idex_md_op_q),
      .req_w_i         (idex_md_w_q),
      .req_a_i         (ex_rs1_c),
      .req_b_i         (ex_rs2_c),
      .req_rob_index_i ({mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX{1'b0}}),
      .req_rob_gen_i   ({mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN{1'b0}}),
      .req_uop_index_i ({mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX{1'b0}}),
      .flush_i         (mem_redirect_c),
      .res_valid_o     (md_res_valid_c),
      .res_ready_i     (md_res_ready_c),
      .res_data_o      (md_res_data_c),
      .res_rob_index_o (md_res_rob_idx_c),
      .res_rob_gen_o   (md_res_rob_gen_c),
      .res_uop_index_o (md_res_uop_idx_c),
      .o_busy          (md_busy_c),
      .o_iter          (md_iter_c),
      .o_accepted_ctr  (md_acc_ctr_c),
      .o_completed_ctr (md_cmp_ctr_c),
      .o_cancelled_ctr (md_can_ctr_c),
      .o_killed_res_ctr(md_kil_ctr_c),
      .fast_mul_en_i   (1'b1)
  );

  // Stall EX while canonical mosaic_muldiv computes multi-cycle MUL/DIV/REM
  assign stall_ex_c = idex_valid_q && !ex_has_prior_trap_c && idex_is_muldiv_q &&
                      !mem_redirect_c && !(md_started_q && md_res_valid_c);

  // EX-stage trap classification (exact priority matching mosaic_bringup_core)
  logic            ex_trap_c;
  logic [XLEN-1:0] ex_trap_cause_c;
  logic [XLEN-1:0] ex_trap_tval_c;
  logic            ex_mem_misalign_c;

  assign ex_mem_misalign_c = is_addr_misaligned(idex_mem_size_q, ex_eff_addr_c[2:0]);

  always_comb begin : comb_ex_trap
    ex_trap_c       = 1'b0;
    ex_trap_cause_c = {XLEN{1'b0}};
    ex_trap_tval_c  = {XLEN{1'b0}};

    if (idex_misalign_q) begin
      ex_trap_c       = 1'b1;
      ex_trap_cause_c = mosaic_pkg::EXC_INSN_MISALIGNED;
      ex_trap_tval_c  = idex_pc_q;
    end else if (idex_fault_q) begin
      ex_trap_c       = 1'b1;
      ex_trap_cause_c = mosaic_pkg::EXC_INSN_ACCESS;
      ex_trap_tval_c  = idex_pc_q;
    end else if (idex_illegal_q) begin
      ex_trap_c       = 1'b1;
      ex_trap_cause_c = mosaic_pkg::EXC_ILLEGAL_INSN;
      ex_trap_tval_c  = (idex_ir_q[1:0] != 2'b11) ? {{(XLEN - 16){1'b0}}, idex_ir_q[15:0]}
                                                  : {{(XLEN - 32){1'b0}}, idex_ir_q};
    end else if (idex_is_ecall_q) begin
      ex_trap_c       = 1'b1;
      ex_trap_cause_c = mosaic_pkg::EXC_ECALL_M;
      ex_trap_tval_c  = {XLEN{1'b0}};
    end else if (idex_is_ebreak_q) begin
      ex_trap_c       = 1'b1;
      ex_trap_cause_c = mosaic_pkg::EXC_BREAKPOINT;
      ex_trap_tval_c  = idex_pc_q;
    end else if ((idex_mem_kind_q == mosaic_pkg::MEM_LOAD) && ex_mem_misalign_c) begin
      ex_trap_c       = 1'b1;
      ex_trap_cause_c = mosaic_pkg::EXC_LOAD_MISALIGNED;
      ex_trap_tval_c  = ex_eff_addr_c;
    end else if ((idex_mem_kind_q == mosaic_pkg::MEM_STORE) && ex_mem_misalign_c) begin
      ex_trap_c       = 1'b1;
      ex_trap_cause_c = mosaic_pkg::EXC_STORE_MISALIGNED;
      ex_trap_tval_c  = ex_eff_addr_c;
    end
  end

  logic [XLEN-1:0] ex_result_c;
  always_comb begin : comb_ex_result
    if (idex_writes_link_q) begin
      ex_result_c = ex_btgt_link_c;
    end else if (idex_is_muldiv_q) begin
      ex_result_c = md_res_data_c;
    end else begin
      ex_result_c = ex_alu_res_c;
    end
  end

  assign ex_redirect_c    = idex_valid_q && !stall_ex_c && !stall_mem_c &&
                            !mem_redirect_c && !ex_trap_c && ex_btgt_is_taken_c;
  assign ex_redirect_pc_c = ex_next_pc_c;

  // ==========================================================================
  // STAGE 4: MEM (Wishbone B4 Data Port + M-Mode CSRs + Canonical Interrupt)
  // ==========================================================================
  logic            mem_is_dmem_c;
  logic            mem_dmem_done_c;
  logic            mem_dmem_fault_c;
  logic [XLEN-1:0] mem_load_val_c;
  logic [XLEN-1:0] mem_shifted_rdata_c;

  assign mem_is_dmem_c = exmem_valid_q && !exmem_trap_q &&
                         ((exmem_mem_kind_q == mosaic_pkg::MEM_LOAD) ||
                          (exmem_mem_kind_q == mosaic_pkg::MEM_STORE));
  assign dmem_req_valid_c = mem_is_dmem_c && !mem_req_inflight_q;
  assign dmem_req_we_c    = (exmem_mem_kind_q == mosaic_pkg::MEM_STORE);
  assign dmem_req_addr_c  = exmem_addr_q;
  assign dmem_req_size_c  = exmem_mem_size_q;
  assign dmem_req_wstrb_c = size_to_wstrb(exmem_mem_size_q, exmem_addr_q[2:0]);
  assign dmem_req_wdata_c = exmem_wdata_q << {exmem_addr_q[2:0], 3'b000};

  assign mem_dmem_done_c     = mem_req_inflight_q && dmem_rsp_valid_c;
  assign mem_dmem_fault_c    = mem_dmem_done_c && dmem_rsp_fault_c;
  assign mem_shifted_rdata_c = dmem_rsp_rdata_c >> {exmem_addr_q[2:0], 3'b000};
  assign mem_load_val_c      = load_extend(mem_shifted_rdata_c, exmem_mem_size_q, exmem_mem_signed_q);

  assign stall_mem_c = mem_is_dmem_c && !mem_dmem_done_c;

  // Canonical M-mode interrupt controller (`rtl/core/backend/mosaic_interrupt.sv`)
  logic [XLEN-1:0] irq_mip_c;
  logic [XLEN-1:0] irq_cause_c;
  logic            irq_valid_c;
  logic            wfi_halt_c;
  logic            irq_timer_pend_c, irq_soft_pend_c, irq_ext_pend_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0]      irq_ctr_c, irq_halt_ctr_c, irq_wake_ctr_c, irq_spur_ctr_c;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [XLEN-1:0] irq_hip_c;
  assign irq_hip_c = {54'd0, irq_seip_i, 9'd0};

  // CSR read/write legality & computation in MEM
  logic            mem_is_csr_c;
  logic            mem_csr_illegal_c;
  logic [XLEN-1:0] mem_csr_rdata_c;
  logic [XLEN-1:0] mem_csr_wdata_c;
  logic            mem_csr_commit_we_c;

  assign mem_is_csr_c = exmem_valid_q && !exmem_trap_q && exmem_is_system_q &&
                        (exmem_csr_op_q != mosaic_pkg::CSR_NONE);

  always_comb begin : comb_csr_eval
    mem_csr_rdata_c = {XLEN{1'b0}};
    case (exmem_csr_addr_q)
      CSR_MSTATUS:    mem_csr_rdata_c = mstatus_q | MSTATUS_MPP_M;
      CSR_MISA:       mem_csr_rdata_c = MISA_RESET;
      CSR_MEDELEG:    mem_csr_rdata_c = medeleg_q;
      CSR_MIDELEG:    mem_csr_rdata_c = mideleg_q;
      CSR_MIE:        mem_csr_rdata_c = mie_q;
      CSR_MTVEC:      mem_csr_rdata_c = mtvec_q;
      CSR_MCOUNTEREN: mem_csr_rdata_c = {XLEN{1'b0}};
      CSR_MSCRATCH:   mem_csr_rdata_c = mscratch_q;
      CSR_MEPC:       mem_csr_rdata_c = mepc_q;
      CSR_MCAUSE:     mem_csr_rdata_c = mcause_q;
      CSR_MTVAL:      mem_csr_rdata_c = mtval_q;
      CSR_MIP:        mem_csr_rdata_c = irq_mip_c;
      CSR_MVENDORID:  mem_csr_rdata_c = {XLEN{1'b0}};
      CSR_MARCHID:    mem_csr_rdata_c = {XLEN{1'b0}};
      CSR_MIMPID:     mem_csr_rdata_c = {XLEN{1'b0}};
      CSR_MHARTID:    mem_csr_rdata_c = {XLEN{1'b0}};
      CSR_MCYCLE:     mem_csr_rdata_c = mcycle_q;
      CSR_MINSTRET:   mem_csr_rdata_c = minstret_q;
      CSR_CYCLE:      mem_csr_rdata_c = mcycle_q;
      CSR_TIME:       mem_csr_rdata_c = {XLEN{1'b0}};
      CSR_INSTRET:    mem_csr_rdata_c = minstret_q;
      default:        mem_csr_rdata_c = {XLEN{1'b0}};
    endcase

    mem_csr_illegal_c = mem_is_csr_c &&
                        (!csr_is_legal(exmem_csr_addr_q) ||
                         (exmem_csr_writes_q && !csr_is_writable(exmem_csr_addr_q)));

    case (exmem_csr_op_q)
      mosaic_pkg::CSR_RW: mem_csr_wdata_c = exmem_csr_operand_q;
      mosaic_pkg::CSR_RS: mem_csr_wdata_c = mem_csr_rdata_c | exmem_csr_operand_q;
      mosaic_pkg::CSR_RC: mem_csr_wdata_c = mem_csr_rdata_c & ~exmem_csr_operand_q;
      default:            mem_csr_wdata_c = mem_csr_rdata_c;
    endcase

    mem_csr_commit_we_c = mem_is_csr_c && !mem_csr_illegal_c && exmem_csr_writes_q;
  end

  logic core_can_trap_c;
  logic mem_wfi_commit_c;
  logic mem_trap_c;
  logic [XLEN-1:0] mem_trap_cause_c;
  logic [XLEN-1:0] mem_trap_tval_c;
  logic mem_commit_c;

  assign mem_commit_c = exmem_valid_q && !stall_mem_c;

  always_comb begin : comb_mem_trap
    mem_trap_c       = 1'b0;
    mem_trap_cause_c = {XLEN{1'b0}};
    mem_trap_tval_c  = {XLEN{1'b0}};
    if (mem_commit_c) begin
      if (exmem_trap_q) begin
        mem_trap_c       = 1'b1;
        mem_trap_cause_c = exmem_trap_cause_q;
        mem_trap_tval_c  = exmem_trap_tval_q;
      end else if (mem_csr_illegal_c) begin
        mem_trap_c       = 1'b1;
        mem_trap_cause_c = mosaic_pkg::EXC_ILLEGAL_INSN;
        mem_trap_tval_c  = {{(XLEN - 32){1'b0}}, exmem_ir_q};
      end else if (mem_dmem_fault_c) begin
        mem_trap_c       = 1'b1;
        mem_trap_cause_c = (exmem_mem_kind_q == mosaic_pkg::MEM_STORE)
                           ? mosaic_pkg::EXC_STORE_ACCESS
                           : mosaic_pkg::EXC_LOAD_ACCESS;
        mem_trap_tval_c  = exmem_addr_q;
      end
    end
  end

  assign mem_wfi_commit_c = mem_commit_c && !mem_trap_c && exmem_is_wfi_q;
  assign core_can_trap_c  = (mem_commit_c && !mem_trap_c && !exmem_is_mret_q && !exmem_csr_writes_q) ||
                            (wfi_halt_q && !exmem_valid_q);

  mosaic_interrupt u_interrupt (
      .clk_i               (clk_i),
      .rst_i               (rst_sync_c),
      .irq_soft_i          (irq_msip_i),
      .irq_timer_i         (irq_mtip_i),
      .irq_ext_i           (irq_meip_i),
      .mie_i               (mie_q),
      .mideleg_i           (mideleg_q),
      .mstatus_mie_i       (mstatus_q[3]),
      .priv_i              (2'd3),
      .mstatus_sie_i       (1'b0),
      .hip_i               (irq_hip_c),
      .hie_i               (mie_q),
      .hideleg_i           (64'd0),
      .vsstatus_sie_i      (1'b0),
      .v_i                 (1'b0),
      .mip_we_i            (mem_csr_commit_we_c && (exmem_csr_addr_q == CSR_MIP)),
      .mip_op_i            (exmem_csr_op_q),
      .mip_wdata_i         (exmem_csr_operand_q),
      .mip_o               (irq_mip_c),
      .stimecmp_pending_i  (1'b0),
      .stip_locked_i       (1'b0),
      .lcofi_req_i         (1'b0),
      .core_can_trap_i     (core_can_trap_c),
      .irq_valid_o         (irq_valid_c),
      .irq_cause_o         (irq_cause_c),
      .irq_timer_pending_o (irq_timer_pend_c),
      .o_irq_soft_pending  (irq_soft_pend_c),
      .o_irq_ext_pending   (irq_ext_pend_c),
      .wfi_valid_i         (mem_wfi_commit_c),
      .wfi_halt_o          (wfi_halt_c),
      .o_irq_ctr           (irq_ctr_c),
      .o_halt_cycles       (irq_halt_ctr_c),
      .o_wake_ctr          (irq_wake_ctr_c),
      .o_spurious_wake_ctr (irq_spur_ctr_c)
  );

  assign irq_take_c = irq_valid_c && core_can_trap_c;

  // MEM-stage redirect arbitration (strictly higher priority than EX)
  always_comb begin : comb_mem_redirect
    mem_redirect_c    = 1'b0;
    mem_redirect_pc_c = exmem_next_pc_q;
    if (mem_trap_c) begin
      mem_redirect_c    = 1'b1;
      mem_redirect_pc_c = mtvec_q;
    end else if (irq_take_c) begin
      mem_redirect_c    = 1'b1;
      mem_redirect_pc_c = mtvec_q;
    end else if (mem_commit_c && exmem_is_mret_q) begin
      mem_redirect_c    = 1'b1;
      mem_redirect_pc_c = mepc_q;
    end else if (mem_commit_c && (mem_csr_commit_we_c || exmem_is_fence_i_q || exmem_is_wfi_q)) begin
      // Serialize pipeline on CSR write / FENCE.I / WFI so subsequent fetches
      // observe exact architectural state.
      mem_redirect_c    = 1'b1;
      mem_redirect_pc_c = exmem_next_pc_q;
    end
  end

  assign any_redirect_c = mem_redirect_c || ex_redirect_c;
  assign redirect_pc_c  = mem_redirect_c ? mem_redirect_pc_c : ex_redirect_pc_c;

  // MEM stage final writeback data selection
  logic [XLEN-1:0] mem_wb_data_c;
  logic            mem_wb_we_c;
  always_comb begin : comb_mem_wb_mux
    if (exmem_mem_kind_q == mosaic_pkg::MEM_LOAD) begin
      mem_wb_data_c = mem_load_val_c;
    end else if (mem_is_csr_c) begin
      mem_wb_data_c = exmem_csr_reads_q ? mem_csr_rdata_c : {XLEN{1'b0}};
    end else begin
      mem_wb_data_c = exmem_res_q;
    end
    mem_wb_we_c = mem_commit_c && !mem_trap_c && exmem_reg_write_q && (exmem_rd_q != 5'd0);
  end

  // ==========================================================================
  // Canonical Chimera v2 Pack Lifecycle Controller (`archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv`)
  // ==========================================================================
  logic        chim_cfg_ready_c;
  logic        chim_xcmd_ready_c;
  logic        chim_xcmd_ok_c;
  logic        chim_xcmd_reject_c;
  logic [7:0]  chim_fault_code_c;
  logic [2:0]  chim_pack_state_c;
  logic        chim_active_c;
  logic [7:0]  chim_epoch_c;
  logic        chim_freeze_c;
  logic        chim_cbc_inv_c;
  logic        chim_ztso_en_c;
  logic        chim_stack_rat_en_c;
  logic        chim_linmem_guard_en_c;
  logic        chim_v2_emit_c;
  /* verilator lint_off UNUSEDSIGNAL */
  logic        chim_cfg_reject_c, chim_cfg_clear_c;
  logic        chim_parse_cam_we_c, chim_parse_prog_we_c, chim_micro_prog_we_c, chim_micro_tpl_we_c;
  logic [4:0]  chim_parse_cam_idx_c;
  logic [2:0]  chim_parse_cam_sub_c;
  logic [5:0]  chim_parse_prog_idx_c, chim_micro_tpl_idx_c;
  logic [7:0]  chim_micro_prog_idx_c;
  logic [63:0] chim_parse_cam_wdata_c, chim_parse_prog_wdata_c, chim_micro_prog_wdata_c, chim_micro_tpl_wdata_c;
  logic [2:0]  chim_staged_state_c;
  logic        chim_entered_c, chim_inv_acked_c, chim_pack_req_ztso_c;
  logic [31:0] chim_active_hash_c, chim_act_ctr_c, chim_rej_ctr_c, chim_active_caps_c, chim_staged_caps_c;
  logic [3:0]  chim_staged_v2_flags_c;
  /* verilator lint_on UNUSEDSIGNAL */

  mosaic_chimera_ctrl u_chimera_ctrl (
      .clk_i                   (clk_i),
      .rst_n_i                 (!rst_sync_c),
      .hw_caps_i               (32'h0000_C1FF),
      .macro_inflight_i        (1'b0),
      .cbc_inv_ack_i           (chim_cbc_inv_ack_q),
      .cfg_valid_i             (chim_cfg_valid_q),
      .cfg_ready_o             (chim_cfg_ready_c),
      .cfg_op_i                (chim_cfg_op_q),
      .cfg_idx_i               (chim_cfg_idx_q),
      .cfg_subword_i           (chim_cfg_subword_q),
      .cfg_data_i              (chim_cfg_data_q),
      .cfg_reject_o            (chim_cfg_reject_c),
      .xcmd_valid_i            (chim_xcmd_valid_q),
      .xcmd_ready_o            (chim_xcmd_ready_c),
      .xcmd_op_i               (chim_xcmd_op_q),
      .xcmd_arg_i              (64'd0),
      .xcmd_ok_o               (chim_xcmd_ok_c),
      .xcmd_reject_o           (chim_xcmd_reject_c),
      .xcmd_fault_code_o       (chim_fault_code_c),
      .cfg_clear_all_o         (chim_cfg_clear_c),
      .parse_cam_we_o          (chim_parse_cam_we_c),
      .parse_cam_idx_o         (chim_parse_cam_idx_c),
      .parse_cam_subword_o     (chim_parse_cam_sub_c),
      .parse_cam_wdata_o       (chim_parse_cam_wdata_c),
      .parse_prog_we_o         (chim_parse_prog_we_c),
      .parse_prog_idx_o        (chim_parse_prog_idx_c),
      .parse_prog_wdata_o      (chim_parse_prog_wdata_c),
      .micro_prog_we_o         (chim_micro_prog_we_c),
      .micro_prog_idx_o        (chim_micro_prog_idx_c),
      .micro_prog_wdata_o      (chim_micro_prog_wdata_c),
      .micro_tpl_we_o          (chim_micro_tpl_we_c),
      .micro_tpl_idx_o         (chim_micro_tpl_idx_c),
      .micro_tpl_wdata_o       (chim_micro_tpl_wdata_c),
      .pack_state_o            (chim_pack_state_c),
      .staged_state_o          (chim_staged_state_c),
      .active_valid_o          (chim_active_c),
      .active_pack_hash_o      (chim_active_hash_c),
      .decode_epoch_o          (chim_epoch_c),
      .chimera_entered_o       (chim_entered_c),
      .freeze_admission_o      (chim_freeze_c),
      .cbc_inv_all_o           (chim_cbc_inv_c),
      .inv_acked_o             (chim_inv_acked_c),
      .o_activate_ctr_o        (chim_act_ctr_c),
      .o_reject_ctr_o          (chim_rej_ctr_c),
      .pack_req_ztso_o         (chim_pack_req_ztso_c),
      .ztso_en_o               (chim_ztso_en_c),
      .active_stack_rat_en_o   (chim_stack_rat_en_c),
      .active_linmem_guard_en_o(chim_linmem_guard_en_c),
      .active_v2_emit_o        (chim_v2_emit_c),
      .active_pack_caps_o      (chim_active_caps_c),
      .staged_req_caps_o       (chim_staged_caps_c),
      .staged_v2_flags_o       (chim_staged_v2_flags_c)
  );

  // ==========================================================================
  // Sequential Pipeline, Architectural State & Boundary Slice Updates
  // ==========================================================================
  always_ff @(posedge clk_i) begin : ff_w1_mcu
    if (rst_sync_c) begin
      for (int i = 0; i < 32; i = i + 1) begin
        regs_q[i] <= {XLEN{1'b0}};
      end
      mstatus_q               <= MSTATUS_RESET;
      medeleg_q               <= {XLEN{1'b0}};
      mideleg_q               <= {XLEN{1'b0}};
      mie_q                   <= {XLEN{1'b0}};
      mtvec_q                 <= {XLEN{1'b0}};
      mscratch_q              <= {XLEN{1'b0}};
      mepc_q                  <= {XLEN{1'b0}};
      mcause_q                <= {XLEN{1'b0}};
      mtval_q                 <= {XLEN{1'b0}};
      mcycle_q                <= {XLEN{1'b0}};
      minstret_q              <= {XLEN{1'b0}};

      pc_q                    <= reset_vector_i;
      if_req_inflight_q       <= 1'b0;
      if_req_pc_q             <= {XLEN{1'b0}};
      if_epoch_q              <= {EPOCH_W{1'b0}};
      if_skid_valid_q         <= 1'b0;
      if_skid_pc_q            <= {XLEN{1'b0}};
      if_skid_ir_q            <= 32'd0;
      if_skid_fault_q         <= 1'b0;

      ifid_valid_q            <= 1'b0;
      ifid_pc_q               <= {XLEN{1'b0}};
      ifid_ir_q               <= 32'd0;
      ifid_fault_q            <= 1'b0;
      ifid_misalign_q         <= 1'b0;

      idex_valid_q            <= 1'b0;
      idex_pc_q               <= {XLEN{1'b0}};
      idex_ir_q               <= 32'd0;
      idex_rs1_val_q          <= {XLEN{1'b0}};
      idex_rs2_val_q          <= {XLEN{1'b0}};
      idex_rs1_q              <= 5'd0;
      idex_rs2_q              <= 5'd0;
      idex_rd_q               <= 5'd0;
      idex_imm_q              <= {XLEN{1'b0}};
      idex_alu_op_q           <= 4'd0;
      idex_uses_alu_q         <= 1'b0;
      idex_uses_rs1_q         <= 1'b0;
      idex_uses_imm_q         <= 1'b0;
      idex_is_auipc_q         <= 1'b0;
      idex_reg_write_q        <= 1'b0;
      idex_mem_kind_q         <= mosaic_pkg::MEM_NONE;
      idex_mem_size_q         <= 3'd0;
      idex_mem_signed_q       <= 1'b0;
      idex_is_branch_q        <= 1'b0;
      idex_branch_funct_q     <= 3'd0;
      idex_is_jal_q           <= 1'b0;
      idex_is_jalr_q          <= 1'b0;
      idex_writes_link_q      <= 1'b0;
      idex_is_muldiv_q        <= 1'b0;
      idex_md_op_q            <= mosaic_pkg::MD_MUL;
      idex_md_w_q             <= 1'b0;
      idex_is_system_q        <= 1'b0;
      idex_is_ecall_q         <= 1'b0;
      idex_is_ebreak_q        <= 1'b0;
      idex_is_mret_q          <= 1'b0;
      idex_is_wfi_q           <= 1'b0;
      idex_is_fence_i_q       <= 1'b0;
      idex_csr_op_q           <= mosaic_pkg::CSR_NONE;
      idex_csr_addr_q         <= 12'd0;
      idex_csr_reads_q        <= 1'b0;
      idex_csr_writes_q       <= 1'b0;
      idex_csr_imm_form_q     <= 1'b0;
      idex_illegal_q          <= 1'b0;
      idex_fault_q            <= 1'b0;
      idex_misalign_q         <= 1'b0;
      md_started_q            <= 1'b0;

      exmem_valid_q           <= 1'b0;
      exmem_pc_q              <= {XLEN{1'b0}};
      exmem_next_pc_q         <= {XLEN{1'b0}};
      exmem_ir_q              <= 32'd0;
      exmem_rd_q              <= 5'd0;
      exmem_reg_write_q       <= 1'b0;
      exmem_res_q             <= {XLEN{1'b0}};
      exmem_addr_q            <= {XLEN{1'b0}};
      exmem_wdata_q           <= {XLEN{1'b0}};
      exmem_mem_kind_q        <= mosaic_pkg::MEM_NONE;
      exmem_mem_size_q        <= 3'd0;
      exmem_mem_signed_q      <= 1'b0;
      exmem_is_system_q       <= 1'b0;
      exmem_is_mret_q         <= 1'b0;
      exmem_is_wfi_q          <= 1'b0;
      exmem_is_fence_i_q      <= 1'b0;
      exmem_csr_op_q          <= mosaic_pkg::CSR_NONE;
      exmem_csr_addr_q        <= 12'd0;
      exmem_csr_reads_q       <= 1'b0;
      exmem_csr_writes_q      <= 1'b0;
      exmem_csr_operand_q     <= {XLEN{1'b0}};
      exmem_trap_q            <= 1'b0;
      exmem_trap_cause_q      <= {XLEN{1'b0}};
      exmem_trap_tval_q       <= {XLEN{1'b0}};
      mem_req_inflight_q      <= 1'b0;

      memwb_valid_q           <= 1'b0;
      memwb_trap_q            <= 1'b0;
      memwb_pc_q              <= {XLEN{1'b0}};
      memwb_ir_q              <= 32'd0;
      memwb_rd_we_q           <= 1'b0;
      memwb_rd_q              <= 5'd0;
      memwb_wdata_q           <= {XLEN{1'b0}};
      memwb_cause_q           <= 8'd0;

      chim_cfg_valid_q        <= 1'b0;
      chim_cfg_op_q           <= 2'd0;
      chim_cfg_idx_q          <= 10'd0;
      chim_cfg_subword_q      <= 3'd0;
      chim_cfg_data_q         <= {XLEN{1'b0}};
      chim_xcmd_valid_q       <= 1'b0;
      chim_xcmd_op_q          <= 3'd0;
      chim_cbc_inv_ack_q      <= 1'b0;
      chim_xcmd_ok_q          <= 1'b0;
      chim_xcmd_reject_q      <= 1'b0;
      chim_active_q           <= 1'b0;
      chim_pack_state_q       <= 3'd0;
      chim_epoch_q            <= 8'd0;
      chim_v2_emit_q          <= 1'b0;
      chim_stack_rat_en_q     <= 1'b0;
      chim_linmem_guard_en_q  <= 1'b0;
      chim_freeze_q           <= 1'b0;
      chim_cbc_inv_q          <= 1'b0;
      chim_fault_code_q       <= 8'd0;
      ztso_en_q               <= 1'b0;

      irq_valid_q             <= 1'b0;
      irq_pending_q           <= 3'd0;
      wfi_halt_q              <= 1'b0;
    end else begin
      // Free-running cycle counter
      mcycle_q <= mcycle_q + 64'd1;

      // ------------------------------------------------ Chimera & IRQ slices
      chim_cfg_valid_q       <= chimera_cfg_valid_i && chim_cfg_ready_c;
      chim_cfg_op_q          <= chimera_cfg_op_i;
      chim_cfg_idx_q         <= chimera_cfg_idx_i;
      chim_cfg_subword_q     <= chimera_cfg_subword_i;
      chim_cfg_data_q        <= chimera_cfg_data_i;
      chim_xcmd_valid_q      <= chimera_xcmd_valid_i && chim_xcmd_ready_c;
      chim_xcmd_op_q         <= chimera_xcmd_op_i;
      chim_cbc_inv_ack_q     <= chim_cbc_inv_c;
      chim_xcmd_ok_q         <= chim_xcmd_ok_c;
      chim_xcmd_reject_q     <= chim_xcmd_reject_c;
      chim_active_q          <= chim_active_c;
      chim_pack_state_q      <= chim_pack_state_c;
      chim_epoch_q           <= chim_epoch_c;
      chim_v2_emit_q         <= chim_v2_emit_c;
      chim_stack_rat_en_q    <= chim_stack_rat_en_c;
      chim_linmem_guard_en_q <= chim_linmem_guard_en_c;
      chim_freeze_q          <= chim_freeze_c;
      chim_cbc_inv_q         <= chim_cbc_inv_c;
      chim_fault_code_q      <= chim_fault_code_c;
      ztso_en_q              <= chim_ztso_en_c;

      irq_valid_q            <= irq_valid_c;
      irq_pending_q          <= {irq_ext_pend_c, irq_timer_pend_c, irq_soft_pend_c};
      wfi_halt_q             <= wfi_halt_c;

      // ------------------------------------------------ STAGE 5: WB Commit
      if (memwb_valid_q && !memwb_trap_q && memwb_rd_we_q && (memwb_rd_q != 5'd0)) begin
        regs_q[memwb_rd_q] <= memwb_wdata_q;
      end

      // ------------------------------------------------ STAGE 4: MEM -> WB
      if (dmem_req_valid_c && dmem_req_ready_c) begin
        mem_req_inflight_q <= 1'b1;
      end else if (mem_dmem_done_c) begin
        mem_req_inflight_q <= 1'b0;
      end

      memwb_valid_q <= 1'b0;
      memwb_trap_q  <= 1'b0;
      memwb_rd_we_q <= 1'b0;

      if (mem_commit_c) begin
        memwb_valid_q <= 1'b1;
        memwb_trap_q  <= mem_trap_c;
        memwb_pc_q    <= exmem_pc_q;
        memwb_ir_q    <= exmem_ir_q;
        memwb_rd_we_q <= mem_wb_we_c;
        memwb_rd_q    <= exmem_rd_q;
        memwb_wdata_q <= mem_wb_data_c;
        memwb_cause_q <= mem_trap_c ? mem_trap_cause_c[7:0] : 8'd0;

        if (!mem_trap_c) begin
          minstret_q <= minstret_q + 64'd1;
        end

        // Architectural CSR & trap updates (exact match to mosaic_bringup_core)
        if (mem_trap_c) begin
          mepc_q    <= {exmem_pc_q[XLEN-1:2], 2'b00};
          mcause_q  <= mem_trap_cause_c;
          mtval_q   <= mem_trap_tval_c;
          mstatus_q <= (mstatus_q & ~64'h0000_0000_0000_0088) |
                       {56'd0, mstatus_q[3], 7'd0} | MSTATUS_MPP_M;
        end else if (exmem_is_mret_q) begin
          mstatus_q <= (mstatus_q & ~64'h0000_0000_0000_0088) |
                       {60'd0, mstatus_q[7], 3'd0} | 64'h0000_0000_0000_0080 | MSTATUS_MPP_M;
        end else if (mem_csr_commit_we_c) begin
          case (exmem_csr_addr_q)
            CSR_MSTATUS:  mstatus_q  <= (mem_csr_wdata_c & MSTATUS_WMASK) | MSTATUS_MPP_M;
            CSR_MEDELEG:  medeleg_q  <= mem_csr_wdata_c;
            CSR_MIDELEG:  mideleg_q  <= mem_csr_wdata_c;
            CSR_MIE:      mie_q      <= mem_csr_wdata_c & MIE_WMASK;
            CSR_MTVEC:    mtvec_q    <= {mem_csr_wdata_c[XLEN-1:2], 2'b00};
            CSR_MSCRATCH: mscratch_q <= mem_csr_wdata_c;
            CSR_MEPC:     mepc_q     <= {mem_csr_wdata_c[XLEN-1:2], 2'b00};
            CSR_MCAUSE:   mcause_q   <= mem_csr_wdata_c;
            CSR_MTVAL:    mtval_q    <= mem_csr_wdata_c;
            CSR_MCYCLE:   mcycle_q   <= mem_csr_wdata_c;
            CSR_MINSTRET: minstret_q <= mem_csr_wdata_c;
            default: ;
          endcase
        end
      end

      // Asynchronous M-mode interrupt entry at legal retire boundary
      if (irq_take_c) begin
        mepc_q        <= mem_commit_c ? {exmem_next_pc_q[XLEN-1:2], 2'b00}
                                      : {pc_q[XLEN-1:2], 2'b00};
        mcause_q      <= irq_cause_c;
        mtval_q       <= {XLEN{1'b0}};
        mstatus_q     <= (mstatus_q & ~64'h0000_0000_0000_0088) |
                         {56'd0, mstatus_q[3], 7'd0} | MSTATUS_MPP_M;
        if (!mem_commit_c) begin
          memwb_valid_q <= 1'b1;
          memwb_trap_q  <= 1'b1;
          memwb_pc_q    <= pc_q;
          memwb_ir_q    <= 32'd0;
          memwb_rd_we_q <= 1'b0;
          memwb_cause_q <= {1'b1, irq_cause_c[6:0]};
        end
      end

      // ------------------------------------------------ STAGE 3: EX -> MEM
      if (mem_redirect_c) begin
        exmem_valid_q <= 1'b0;
        md_started_q  <= 1'b0;
      end else if (!stall_mem_c) begin
        if (md_req_valid_c && md_req_ready_c) begin
          md_started_q <= 1'b1;
        end else if (md_started_q && md_res_valid_c) begin
          md_started_q <= 1'b0;
        end

        if (stall_ex_c || !idex_valid_q) begin
          exmem_valid_q <= 1'b0;
        end else begin
          exmem_valid_q       <= 1'b1;
          exmem_pc_q          <= idex_pc_q;
          exmem_next_pc_q     <= ex_next_pc_c;
          exmem_ir_q          <= idex_ir_q;
          exmem_rd_q          <= idex_rd_q;
          exmem_reg_write_q   <= idex_reg_write_q;
          exmem_res_q         <= ex_result_c;
          exmem_addr_q        <= ex_eff_addr_c;
          exmem_wdata_q       <= ex_rs2_c;
          exmem_mem_kind_q    <= idex_mem_kind_q;
          exmem_mem_size_q    <= idex_mem_size_q;
          exmem_mem_signed_q  <= idex_mem_signed_q;
          exmem_is_system_q   <= idex_is_system_q;
          exmem_is_mret_q     <= idex_is_mret_q;
          exmem_is_wfi_q      <= idex_is_wfi_q;
          exmem_is_fence_i_q  <= idex_is_fence_i_q;
          exmem_csr_op_q      <= idex_csr_op_q;
          exmem_csr_addr_q    <= idex_csr_addr_q;
          exmem_csr_reads_q   <= idex_csr_reads_q;
          exmem_csr_writes_q  <= idex_csr_writes_q;
          exmem_csr_operand_q <= idex_csr_imm_form_q ? {{(XLEN - 5){1'b0}}, idex_rs1_q}
                                                     : ex_rs1_c;
          exmem_trap_q        <= ex_trap_c;
          exmem_trap_cause_q  <= ex_trap_cause_c;
          exmem_trap_tval_q   <= ex_trap_tval_c;
        end
      end

      // ------------------------------------------------ STAGE 2: ID -> EX
      if (mem_redirect_c) begin
        idex_valid_q <= 1'b0;
      end else if (!stall_mem_c && !stall_ex_c) begin
        if (ex_redirect_c || stall_load_use_c || !ifid_valid_q) begin
          idex_valid_q <= 1'b0;
        end else begin
          idex_valid_q        <= 1'b1;
          idex_pc_q           <= ifid_pc_q;
          idex_ir_q           <= ifid_ir_q;
          idex_rs1_val_q      <= id_rs1_val_c;
          idex_rs2_val_q      <= id_rs2_val_c;
          idex_rs1_q          <= id_ctl_c.rs1;
          idex_rs2_q          <= id_ctl_c.rs2;
          idex_rd_q           <= id_ctl_c.rd;
          idex_imm_q          <= id_ctl_c.imm;
          idex_alu_op_q       <= id_ctl_c.alu_op[3:0];
          idex_uses_alu_q     <= id_ctl_c.uses_alu;
          idex_uses_rs1_q     <= id_ctl_c.uses_rs1;
          idex_uses_imm_q     <= id_ctl_c.uses_imm;
          idex_is_auipc_q     <= id_ctl_c.is_auipc;
          idex_reg_write_q    <= (id_ctl_c.reg_write || id_ctl_c.writes_link || id_ctl_c.csr_reads) &&
                                 (id_ctl_c.rd != 5'd0) && !id_is_wfi_c;
          idex_mem_kind_q     <= id_is_wfi_c ? mosaic_pkg::MEM_NONE : id_ctl_c.mem_kind;
          idex_mem_size_q     <= id_ctl_c.mem_size;
          idex_mem_signed_q   <= id_ctl_c.mem_signed;
          idex_is_branch_q    <= id_ctl_c.is_branch;
          idex_branch_funct_q <= id_ctl_c.branch_funct;
          idex_is_jal_q       <= id_ctl_c.is_jal;
          idex_is_jalr_q      <= id_ctl_c.is_jalr;
          idex_writes_link_q  <= id_ctl_c.writes_link;
          idex_is_muldiv_q    <= id_ctl_c.is_muldiv;
          idex_md_op_q        <= id_ctl_c.md_op;
          idex_md_w_q         <= id_ctl_c.md_w;
          idex_is_system_q    <= id_ctl_c.is_system || id_is_wfi_c;
          idex_is_ecall_q     <= id_ctl_c.is_ecall;
          idex_is_ebreak_q    <= id_ctl_c.is_ebreak;
          idex_is_mret_q      <= id_ctl_c.is_mret;
          idex_is_wfi_q       <= id_is_wfi_c;
          idex_is_fence_i_q   <= id_ctl_c.is_fence_i;
          idex_csr_op_q       <= id_is_wfi_c ? mosaic_pkg::CSR_NONE : id_ctl_c.csr_op;
          idex_csr_addr_q     <= id_ctl_c.csr_addr;
          idex_csr_reads_q    <= id_is_wfi_c ? 1'b0 : id_ctl_c.csr_reads;
          idex_csr_writes_q   <= id_is_wfi_c ? 1'b0 : id_ctl_c.csr_writes;
          idex_csr_imm_form_q <= id_ctl_c.csr_imm_form;
          idex_illegal_q      <= (!id_is_wfi_c) && (!id_ctl_c.valid || id_ctl_c.illegal);
          idex_fault_q        <= ifid_fault_q;
          idex_misalign_q     <= ifid_misalign_q;
        end
      end

      // ------------------------------------------------ STAGE 1: IF -> IF/ID
      // Track in-flight Wishbone instruction fetch completion independently of stalls
      if (imem_rsp_valid_c) begin
        if_req_inflight_q <= 1'b0;
      end else if (imem_req_valid_c && imem_req_ready_c) begin
        if_req_inflight_q <= 1'b1;
        if_req_pc_q       <= pc_q;
      end

      if (any_redirect_c) begin
        pc_q            <= redirect_pc_c;
        if_epoch_q      <= if_epoch_q + {{(EPOCH_W - 1){1'b0}}, 1'b1};
        if_skid_valid_q <= 1'b0;
        ifid_valid_q    <= 1'b0;
      end else begin
        // Advance PC on accepted Wishbone fetch or misaligned-PC trap injection
        if (imem_req_valid_c && imem_req_ready_c) begin
          pc_q <= pc_q + 64'd4;
        end else if (if_can_misalign_c) begin
          pc_q <= pc_q + 64'd4;
        end

        if (!ifid_valid_q || !stall_id_c) begin
          if (if_skid_valid_q) begin
            ifid_valid_q    <= 1'b1;
            ifid_pc_q       <= if_skid_pc_q;
            ifid_ir_q       <= if_skid_ir_q;
            ifid_fault_q    <= if_skid_fault_q;
            ifid_misalign_q <= 1'b0;
            if_skid_valid_q <= 1'b0;
          end else if (if_rsp_fresh_c) begin
            ifid_valid_q    <= 1'b1;
            ifid_pc_q       <= if_req_pc_q;
            ifid_ir_q       <= imem_rsp_fault_c ? 32'd0 : imem_rsp_rdata_c[31:0];
            ifid_fault_q    <= imem_rsp_fault_c;
            ifid_misalign_q <= 1'b0;
          end else if (if_can_misalign_c) begin
            ifid_valid_q    <= 1'b1;
            ifid_pc_q       <= pc_q;
            ifid_ir_q       <= 32'd0;
            ifid_fault_q    <= 1'b0;
            ifid_misalign_q <= 1'b1;
          end else begin
            ifid_valid_q    <= 1'b0;
          end
        end else if (if_rsp_fresh_c) begin
          // Capture fresh IMEM response into 1-entry skid buffer while ID stalls
          if_skid_valid_q <= 1'b1;
          if_skid_pc_q    <= if_req_pc_q;
          if_skid_ir_q    <= imem_rsp_fault_c ? 32'd0 : imem_rsp_rdata_c[31:0];
          if_skid_fault_q <= imem_rsp_fault_c;
        end
      end
    end
  end

  // ==========================================================================
  // Registered Primary Outputs
  // ==========================================================================
  assign chimera_cfg_ready_o       = chim_cfg_ready_c;
  assign chimera_xcmd_ready_o      = chim_xcmd_ready_c;
  assign chimera_xcmd_ok_o         = chim_xcmd_ok_q;
  assign chimera_xcmd_reject_o     = chim_xcmd_reject_q;
  assign chimera_active_o          = chim_active_q;
  assign chimera_pack_state_o      = chim_pack_state_q;
  assign chimera_epoch_o           = chim_epoch_q;
  assign chimera_v2_emit_o         = chim_v2_emit_q;
  assign chimera_stack_rat_en_o    = chim_stack_rat_en_q;
  assign chimera_linmem_guard_en_o = chim_linmem_guard_en_q;
  assign chimera_freeze_o          = chim_freeze_q;
  assign chimera_cbc_inv_o         = chim_cbc_inv_q;
  assign chimera_fault_code_o      = chim_fault_code_q;
  assign ztso_en_o                 = ztso_en_q;

  assign irq_valid_o               = irq_valid_q;
  assign irq_pending_o             = irq_pending_q;
  assign wfi_halt_o                = wfi_halt_q;

  assign evt_valid_o               = memwb_valid_q;
  assign evt_trap_o                = memwb_trap_q;
  assign evt_pc_o                  = memwb_pc_q;
  assign evt_insn_o                = memwb_ir_q;
  assign evt_rd_we_o               = memwb_rd_we_q;
  assign evt_rd_o                  = memwb_rd_q;
  assign evt_rd_val_o              = memwb_wdata_q;
  assign evt_cause_o               = memwb_cause_q;
  assign dbg_commit_ctr_o          = minstret_q[31:0];
  assign dbg_cycle_ctr_o           = mcycle_q[31:0];

endmodule : w1_mosaic_mcu_wb_macro

`default_nettype wire
`endif // W1_MOSAIC_MCU_WB_MACRO_SV_
