// ============================================================================
// mosaic_calibration_tb.sv -- Verification packages V-021, V-022, V-023, V-024
// (suite calibration-v1).
//
// Instantiates the real MosaicRV RTL datapath, control, memory, floating-point,
// vector, and retirement modules to calibrate the harness, reference oracle,
// and trace checker against all 12 positive controls (P01..P12) and all 24
// negative fault-injection controls (N01..N24) defined in docs/validation-plan.md.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off PINCONNECTEMPTY */
/* verilator lint_off WIDTHTRUNC */
/* verilator lint_off UNSIGNED */
/* verilator lint_off VARHIDDEN */
`include "mosaic_pkg.sv"
`include "mosaic_cfg_pkg.svh"
`include "mosaic_id_pkg.svh"
`include "mosaic_csr_pkg.svh"
`include "mosaic_uop_pkg.sv"

localparam int unsigned CAL_RET_W     = (mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH <= 1)
                                      ? 1 : mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;
localparam int unsigned CAL_RET_CNT_W = $clog2(CAL_RET_W + 1);
localparam int unsigned CAL_TAG_W     = mosaic_cfg_pkg::MOSAIC_INT_PRF_TAG_W;
localparam int unsigned CAL_ID_W      = 2 * CAL_TAG_W;
localparam int unsigned CAL_SEQ_W     = $clog2(2 * mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES + 1);
localparam int unsigned CAL_UOP_ID_W  = $bits(mosaic_uop_pkg::uop_id_t);
localparam int unsigned CAL_ROB_IDX_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_INDEX;
localparam int unsigned CAL_ROB_GEN_W = mosaic_id_pkg::MOSAIC_ID_W_ROB_GEN;
localparam int unsigned CAL_UOP_IDX_W = mosaic_id_pkg::MOSAIC_ID_W_UOP_INDEX;

module mosaic_calibration_tb (
    input  logic        clk,
    input  logic        rst,

    // ========================================================================
    // 1. Bring-up core + memory + MMIO harness (P01..P08, P10, N01..N07, N13, N20..N24)
    // ========================================================================
    input  logic        core_rst_i,
    input  logic        h_clear_mem_i,
    input  logic        h_img_we_i,
    input  logic [63:0] h_img_addr_i,
    input  logic [63:0] h_img_data_i,
    input  logic        h_rb_req_i,
    input  logic [63:0] h_rb_addr_i,
    output logic [63:0] h_rb_data_o,
    output logic        h_rb_fault_o,
    output logic        h_rb_valid_o,
    input  logic [11:0] h_dbg_csr_addr_i,
    output logic [63:0] c_dbg_csr_data_o,
    output logic [63:0] c_dbg_pc_o,
    output logic [2:0]  c_dbg_state_o,

    output logic        c_evt_valid_o,
    output logic [31:0] c_evt_hart_id_o,
    output logic [63:0] c_evt_seq_o,
    output logic        c_evt_trap_o,
    output logic [63:0] c_evt_pc_o,
    output logic [63:0] c_evt_next_pc_o,
    output logic [31:0] c_evt_insn_o,
    output logic        c_evt_has_rd_o,
    output logic [4:0]  c_evt_rd_o,
    output logic [63:0] c_evt_rd_value_o,
    output logic [63:0] c_evt_cause_o,
    output logic [63:0] c_evt_tval_o,
    output logic [63:0] c_evt_epc_o,
    output logic        c_evt_is_store_o,
    output logic [63:0] c_evt_store_addr_o,
    output logic [63:0] c_evt_store_data_o,
    output logic [3:0]  c_evt_store_size_o,

    output logic        tohost_written_o,
    output logic [63:0] tohost_value_o,
    output logic [31:0] mmio_rd_side_effect_ctr_o,
    output logic [31:0] mmio_wr_side_effect_ctr_o,
    output logic [63:0] mmio_last_wdata_o,

    // ========================================================================
    // 2. Integer ALU + Decoder + Branch Target/Cmp (P01, P02, P11, N01, N03, N05)
    // ========================================================================
    input  logic [63:0] alu_a_i,
    input  logic [63:0] alu_b_i,
    input  logic [5:0]  alu_op_i,
    output logic [63:0] alu_result_o,
    output logic        alu_zero_o,

    input  logic [31:0] dec_insn_raw_i,
    input  logic        dec_insn16_i,
    output logic        dec_valid_o,
    output logic        dec_illegal_o,
    output logic        dec_reg_write_o,
    output logic [4:0]  dec_rd_o,
    output logic [4:0]  dec_rs1_o,
    output logic [4:0]  dec_rs2_o,
    output logic [63:0] dec_imm_o,
    output logic [5:0]  dec_alu_op_o,
    output logic        dec_is_branch_o,
    output logic        dec_is_jal_o,
    output logic        dec_is_jalr_o,
    output logic [2:0]  dec_branch_funct_o,

    input  logic [63:0] bt_pc_i,
    input  logic [2:0]  bt_insn_len_i,
    input  logic [63:0] bt_rs1_val_i,
    input  logic [63:0] bt_rs2_val_i,
    output logic        bt_cmp_taken_o,
    output logic [63:0] bt_link_o,
    output logic [63:0] bt_target_o,
    output logic        bt_is_taken_o,

    // ========================================================================
    // 3. CSR + Interrupt Controller (P03, P06, P07, N04, N06, N07, N08)
    // ========================================================================
    input  logic [11:0] csr_addr_i,
    input  logic        csr_we_i,
    input  logic [1:0]  csr_op_i,
    input  logic [63:0] csr_wdata_i,
    input  logic        csr_trap_valid_i,
    input  logic [63:0] csr_trap_cause_i,
    input  logic [63:0] csr_trap_tval_i,
    input  logic [63:0] csr_trap_epc_i,
    input  logic        csr_mret_valid_i,
    output logic [63:0] csr_rdata_o,
    output logic        csr_illegal_o,
    output logic        csr_wr_illegal_o,
    output logic        csr_trap_commit_o,
    output logic [63:0] csr_trap_target_o,
    output logic        csr_mret_commit_o,
    output logic [63:0] csr_mret_target_o,
    output logic [63:0] csr_mstatus_o,
    output logic [63:0] csr_mtvec_o,
    output logic [63:0] csr_mepc_o,
    output logic [63:0] csr_mcause_o,
    output logic [63:0] csr_mtval_o,
    output logic [63:0] csr_mscratch_o,
    output logic [63:0] csr_mie_o,
    output logic [63:0] csr_mip_o,

    input  logic        irq_soft_i,
    input  logic        irq_timer_i,
    input  logic        irq_ext_i,
    input  logic        irq_can_trap_i,
    output logic        irq_valid_o,
    output logic [63:0] irq_cause_o,

    // ========================================================================
    // 4. Multi-lane Retire Unit (P09, N02, N09, N22)
    // ========================================================================
    input  logic        ret_rob_valid_0_i,
    input  logic        ret_rob_valid_1_i,
    input  logic        ret_rob_ready_0_i,
    input  logic        ret_rob_ready_1_i,
    input  logic        ret_rob_exc_0_i,
    input  logic        ret_rob_exc_1_i,
    input  logic        ret_rob_ack_0_i,
    input  logic        ret_rob_ack_1_i,
    input  logic [63:0] ret_rob_pc_0_i,
    input  logic [63:0] ret_rob_pc_1_i,
    input  logic [2:0]  ret_rob_len_0_i,
    input  logic [2:0]  ret_rob_len_1_i,
    input  logic [31:0] ret_rob_insn_0_i,
    input  logic [31:0] ret_rob_insn_1_i,
    input  logic        ret_pay_valid_0_i,
    input  logic        ret_pay_valid_1_i,
    input  logic        ret_pay_reg_we_0_i,
    input  logic        ret_pay_reg_we_1_i,
    input  logic [4:0]  ret_pay_rd_0_i,
    input  logic [4:0]  ret_pay_rd_1_i,
    input  logic [63:0] ret_pay_value_0_i,
    input  logic [63:0] ret_pay_value_1_i,
    input  logic [63:0] ret_pay_exc_cause_0_i,
    input  logic [63:0] ret_pay_exc_tval_0_i,
    output logic        ret_ev_valid_0_o,
    output logic        ret_ev_valid_1_o,
    output logic        ret_ev_trap_0_o,
    output logic        ret_ev_trap_1_o,
    output logic [63:0] ret_ev_pc_0_o,
    output logic [63:0] ret_ev_pc_1_o,
    output logic [2:0]  ret_ev_len_0_o,
    output logic [2:0]  ret_ev_len_1_o,
    output logic [31:0] ret_ev_insn_0_o,
    output logic [31:0] ret_ev_insn_1_o,
    output logic        ret_ev_reg_we_0_o,
    output logic        ret_ev_reg_we_1_o,
    output logic [4:0]  ret_ev_rd_0_o,
    output logic [4:0]  ret_ev_rd_1_o,
    output logic [63:0] ret_ev_value_0_o,
    output logic [63:0] ret_ev_value_1_o,
    output logic [63:0] ret_ev_trap_cause_0_o,
    output logic [63:0] ret_ev_trap_tval_0_o,

    // ========================================================================
    // 5. Store Queue + LSU Endpoint (P04, P05, P08, N03, N10, N11, N12, N13)
    // ========================================================================
    input  logic        sq_alloc_valid_i,
    output logic        sq_alloc_ready_o,
    input  logic [31:0] sq_alloc_id_i,
    input  logic [63:0] sq_alloc_base_i,
    input  logic [63:0] sq_alloc_imm_i,
    input  logic [2:0]  sq_alloc_size_i,
    input  logic        sq_alloc_addr_valid_i,
    input  logic [63:0] sq_alloc_data_i,
    input  logic        sq_alloc_data_valid_i,
    input  logic        sq_commit_valid_0_i,
    input  logic [31:0] sq_commit_id_0_i,

    input  logic        lsu_direct_req_valid_i,
    output logic        lsu_direct_req_ready_o,
    input  logic        lsu_direct_is_store_i,
    input  logic [2:0]  lsu_direct_size_i,
    input  logic        lsu_direct_unsigned_i,
    input  logic [63:0] lsu_direct_base_i,
    input  logic [63:0] lsu_direct_imm_i,
    input  logic [63:0] lsu_direct_wdata_i,
    input  logic        lsu_direct_dev_i,

    output logic        lsu_rsp_valid_o,
    output logic [63:0] lsu_rsp_data_o,
    output logic        lsu_rsp_fault_o,
    output logic [63:0] lsu_rsp_cause_o,
    output logic [63:0] lsu_rsp_tval_o,

    output logic        lsu_mem_req_valid_o,
    input  logic        lsu_mem_req_ready_i,
    output logic        lsu_mem_req_we_o,
    output logic [63:0] lsu_mem_req_addr_o,
    output logic [2:0]  lsu_mem_req_size_o,
    output logic [7:0]  lsu_mem_req_wstrb_o,
    output logic [63:0] lsu_mem_req_wdata_o,
    input  logic        lsu_mem_rsp_valid_i,
    output logic        lsu_mem_rsp_ready_o,
    input  logic [63:0] lsu_mem_rsp_rdata_i,
    input  logic        lsu_mem_rsp_fault_i,
    output logic [31:0] lsu_store_ctr_o,
    output logic [31:0] lsu_load_ctr_o,

    // ========================================================================
    // 6. Floating-Point Unit + Sticky fflags Accumulator (N19)
    // ========================================================================
    input  logic        fpu_req_valid_i,
    output logic        fpu_req_ready_o,
    input  logic [5:0]  fpu_req_op_i,
    input  logic        fpu_req_fmt_i,
    input  logic [2:0]  fpu_req_rm_i,
    input  logic [63:0] fpu_req_a_i,
    input  logic [63:0] fpu_req_b_i,
    input  logic [63:0] fpu_req_c_i,
    input  logic        fpu_clear_fcsr_i,
    output logic        fpu_res_valid_o,
    output logic [63:0] fpu_res_data_o,
    output logic [4:0]  fpu_res_fflags_o,
    output logic [4:0]  fpu_sticky_fflags_o,

    // ========================================================================
    // 7. Vector VRF + Vec ALU + Vec LSU + Vec Restart (P12, N14..N18)
    // ========================================================================
    input  logic [63:0] vec_cfg_vtype_i,
    input  logic [7:0]  vec_cfg_vl_i,
    input  logic [6:0]  vec_cfg_vstart_i,
    input  logic [1:0]  vec_cfg_vxrm_i,

    input  logic        vrf_host_owner_i,
    input  logic        vrf_host_rd_valid_i,
    input  logic [4:0]  vrf_host_rd_base_i,
    input  logic [6:0]  vrf_host_rd_elem_i,
    input  logic [2:0]  vrf_host_rd_sew_i,
    input  logic [3:0]  vrf_host_rd_lmul_i,
    output logic        vrf_host_rd_gnt_o,
    output logic        vrf_host_rd_rsp_valid_o,
    output logic [63:0] vrf_host_rd_rsp_data_o,
    input  logic        vrf_host_wr_valid_i,
    input  logic [4:0]  vrf_host_wr_base_i,
    input  logic [6:0]  vrf_host_wr_elem_i,
    input  logic [2:0]  vrf_host_wr_sew_i,
    input  logic [3:0]  vrf_host_wr_lmul_i,
    input  logic [63:0] vrf_host_wr_data_i,
    output logic        vrf_host_wr_gnt_o,

    input  logic        valu_exec_valid_i,
    input  logic [4:0]  valu_family_i,
    input  logic [3:0]  valu_op_i,
    input  logic [1:0]  valu_form_i,
    input  logic [4:0]  valu_vd_i,
    input  logic [4:0]  valu_vs1_i,
    input  logic [4:0]  valu_vs2_i,
    input  logic [63:0] valu_scalar_i,
    input  logic        valu_mask_en_i,
    output logic        valu_busy_o,
    output logic        valu_done_o,
    output logic        valu_illegal_o,
    output logic [31:0] valu_src_rd_ctr_o,

    input  logic        vlsu_exec_valid_i,
    input  logic [3:0]  vlsu_mode_i,
    input  logic        vlsu_we_i,
    input  logic        vlsu_fof_i,
    input  logic [4:0]  vlsu_vd_i,
    input  logic [4:0]  vlsu_data_i,
    input  logic [2:0]  vlsu_eew_i,
    input  logic [63:0] vlsu_base_i,
    input  logic [63:0] vlsu_stride_i,
    input  logic        vlsu_mask_en_i,
    input  logic        vdesc_release_i,
    output logic        vlsu_busy_o,
    output logic        vlsu_done_o,
    output logic        vlsu_trap_o,
    output logic [6:0]  vlsu_trap_elem_o,

    output logic        vlsu_mem_req_valid_o,
    input  logic        vlsu_mem_req_ready_i,
    output logic [6:0]  vlsu_mem_req_elem_o,
    output logic [63:0] vlsu_mem_req_addr_o,
    output logic [7:0]  vlsu_mem_req_wmask_o,
    output logic [63:0] vlsu_mem_req_wdata_o,
    output logic        vlsu_mem_req_we_o,
    input  logic        vlsu_mem_rsp_valid_i,
    input  logic [6:0]  vlsu_mem_rsp_elem_i,
    input  logic        vlsu_mem_rsp_fault_i,
    input  logic [3:0]  vlsu_mem_rsp_fault_code_i,
    input  logic [63:0] vlsu_mem_rsp_rdata_i,

    output logic        vrst_resolved_o,
    output logic        vrst_trap_o,
    output logic [6:0]  vrst_vstart_o,
    output logic        vrst_vl_write_o,
    output logic [7:0]  vrst_vl_new_o,
    output logic        vrst_fof_trim_o,
    output logic        vrst_complete_o,
    output logic        vrst_retire_ok_o,
    output logic [6:0]  vrst_restart_vstart_o,
    output logic [7:0]  vrst_elems_committed_o
);

  // ==========================================================================
  // Section 1: Bring-up Core + Memory + MMIO Model
  // ==========================================================================
  localparam logic [63:0] RESET_VECTOR = 64'h0000_0000_8000_0000;
  localparam logic [63:0] ROM_BASE     = 64'h0000_0000_0000_0000;
  localparam logic [63:0] ROM_SIZE     = 64'h0000_0000_0000_1000;
  localparam logic [63:0] UART_BASE    = 64'h0000_0000_0010_0000;
  localparam logic [63:0] UART_SIZE    = 64'h0000_0000_0000_0100;
  localparam logic [63:0] MMIO_SE_ADDR = 64'h0000_0000_0010_0010;
  localparam logic [63:0] TH_BASE      = 64'h0000_0000_0010_2000;
  localparam logic [63:0] TH_SIZE      = 64'h0000_0000_0000_0010;
  localparam logic [63:0] CLINT_BASE   = 64'h0000_0000_0200_0000;
  localparam logic [63:0] CLINT_SIZE   = 64'h0000_0000_0000_1000;
  localparam logic [63:0] RAM_BASE     = 64'h0000_0000_8000_0000;
  localparam logic [63:0] RAM_SIZE     = 64'h0000_0000_0002_0000; // 128 KiB for fast clear

  localparam int ROM_WORDS   = int'(ROM_SIZE   / 8);
  localparam int UART_WORDS  = int'(UART_SIZE  / 8);
  localparam int TH_WORDS    = int'(TH_SIZE    / 8);
  localparam int CLINT_WORDS = int'(CLINT_SIZE / 8);
  localparam int RAM_WORDS   = int'(RAM_SIZE   / 8);

  logic [63:0] m_rom   [0:ROM_WORDS-1];
  logic [63:0] m_uart  [0:UART_WORDS-1];
  logic [63:0] m_th    [0:TH_WORDS-1];
  logic [63:0] m_clint [0:CLINT_WORDS-1];
  logic [63:0] m_ram   [0:RAM_WORDS-1];

  function automatic logic [2:0] region_of(input logic [63:0] addr);
    if (addr >= ROM_BASE   && addr < ROM_BASE   + ROM_SIZE)   return 3'd1;
    if (addr >= UART_BASE  && addr < UART_BASE  + UART_SIZE)  return 3'd2;
    if (addr >= TH_BASE    && addr < TH_BASE    + TH_SIZE)    return 3'd3;
    if (addr >= CLINT_BASE && addr < CLINT_BASE + CLINT_SIZE) return 3'd4;
    if (addr >= RAM_BASE   && addr < RAM_BASE   + RAM_SIZE)   return 3'd5;
    return 3'd0;
  endfunction

  function automatic logic [63:0] read_word(input logic [63:0] addr);
    case (region_of(addr))
      3'd1: return m_rom  [(addr - ROM_BASE)   >> 3];
      3'd2: return m_uart [(addr - UART_BASE)  >> 3];
      3'd3: return m_th   [(addr - TH_BASE)    >> 3];
      3'd4: return m_clint[(addr - CLINT_BASE) >> 3];
      3'd5: return m_ram  [(addr - RAM_BASE)   >> 3];
      default: return 64'd0;
    endcase
  endfunction

  function automatic logic [7:0] read_byte(input logic [63:0] addr);
    logic [63:0] w;
    w = read_word({addr[63:3], 3'b000});
    return w[addr[2:0]*8 +: 8];
  endfunction

  function automatic logic [63:0] merge_byte(
      input logic [63:0] old_word,
      input logic [2:0]  lane,
      input logic [7:0]  b);
    logic [63:0] m;
    m = 64'hff << (lane * 8);
    return (old_word & ~m) | (({56'd0, b} << (lane * 8)) & m);
  endfunction

  logic        c_ifetch_req;
  logic [63:0] c_ifetch_addr;
  logic        m_ifetch_ack;
  logic [31:0] m_ifetch_rdata;
  logic        m_ifetch_fault;

  logic        c_dmem_req;
  logic        c_dmem_we;
  logic [63:0] c_dmem_addr;
  logic [2:0]  c_dmem_size;
  logic [63:0] c_dmem_wdata;
  logic        m_dmem_ack;
  logic [63:0] m_dmem_rdata;
  logic        m_dmem_fault;

  logic        raw_evt_valid;
  logic        raw_evt_trap;
  logic [63:0] raw_evt_pc;
  logic [63:0] raw_evt_next_pc;
  logic [31:0] raw_evt_insn;
  logic        raw_evt_has_rd;
  logic [4:0]  raw_evt_rd;
  logic [63:0] raw_evt_rd_value;
  logic [63:0] raw_evt_cause;
  logic [63:0] raw_evt_tval;
  logic [63:0] raw_evt_epc;
  logic        raw_evt_is_store;
  logic [63:0] raw_evt_store_addr;
  logic [63:0] raw_evt_store_data;
  logic [3:0]  raw_evt_store_size;

  mosaic_bringup_core #(.XLEN(64)) u_core (
      .clk_i            (clk),
      .rst_i            (rst | core_rst_i),
      .reset_vector_i   (RESET_VECTOR),
      .ifetch_req_o     (c_ifetch_req),
      .ifetch_addr_o    (c_ifetch_addr),
      .ifetch_ack_i     (m_ifetch_ack),
      .ifetch_rdata_i   (m_ifetch_rdata),
      .ifetch_fault_i   (m_ifetch_fault),
      .dmem_req_o       (c_dmem_req),
      .dmem_we_o        (c_dmem_we),
      .dmem_addr_o      (c_dmem_addr),
      .dmem_size_o      (c_dmem_size),
      .dmem_wdata_o     (c_dmem_wdata),
      .dmem_ack_i       (m_dmem_ack),
      .dmem_rdata_i     (m_dmem_rdata),
      .dmem_fault_i     (m_dmem_fault),
      .evt_valid_o      (raw_evt_valid),
      .evt_trap_o       (raw_evt_trap),
      .evt_pc_o         (raw_evt_pc),
      .evt_next_pc_o    (raw_evt_next_pc),
      .evt_insn_o       (raw_evt_insn),
      .evt_has_rd_o     (raw_evt_has_rd),
      .evt_rd_o         (raw_evt_rd),
      .evt_rd_value_o   (raw_evt_rd_value),
      .evt_cause_o      (raw_evt_cause),
      .evt_tval_o       (raw_evt_tval),
      .evt_epc_o        (raw_evt_epc),
      .evt_is_store_o   (raw_evt_is_store),
      .evt_store_addr_o (raw_evt_store_addr),
      .evt_store_data_o (raw_evt_store_data),
      .evt_store_size_o (raw_evt_store_size),
      .dbg_csr_addr_i   (h_dbg_csr_addr_i),
      .dbg_csr_data_o   (c_dbg_csr_data_o),
      .dbg_pc_o         (c_dbg_pc_o),
      .dbg_state_o      (c_dbg_state_o)
  );

  int unsigned dmem_nbytes;
  logic [2:0]  dmem_r0, dmem_r_last;
  always_comb begin
    dmem_nbytes = 1 << c_dmem_size;
    dmem_r0     = region_of(c_dmem_addr);
    dmem_r_last = region_of(c_dmem_addr + {32'd0, dmem_nbytes} - 64'd1);
  end

  always_ff @(posedge clk) begin
    if (rst || core_rst_i) begin
      m_ifetch_ack   <= 1'b0;
      m_ifetch_rdata <= 32'd0;
      m_ifetch_fault <= 1'b0;
    end else if (c_ifetch_req) begin
      m_ifetch_ack <= 1'b1;
      if (region_of(c_ifetch_addr) != 3'd0 &&
          region_of(c_ifetch_addr + 64'd3) == region_of(c_ifetch_addr)) begin
        m_ifetch_fault <= 1'b0;
        m_ifetch_rdata <= {read_byte(c_ifetch_addr + 64'd3),
                           read_byte(c_ifetch_addr + 64'd2),
                           read_byte(c_ifetch_addr + 64'd1),
                           read_byte(c_ifetch_addr + 64'd0)};
      end else begin
        m_ifetch_fault <= 1'b1;
        m_ifetch_rdata <= 32'd0;
      end
    end else begin
      m_ifetch_ack <= 1'b0;
    end
  end

  always_ff @(posedge clk) begin
    if (h_clear_mem_i) begin
      for (int i = 0; i < ROM_WORDS;   i++) m_rom[i]   <= 64'd0;
      for (int i = 0; i < UART_WORDS;  i++) m_uart[i]  <= 64'd0;
      for (int i = 0; i < TH_WORDS;    i++) m_th[i]    <= 64'd0;
      for (int i = 0; i < CLINT_WORDS; i++) m_clint[i] <= 64'd0;
      for (int i = 0; i < RAM_WORDS;   i++) m_ram[i]   <= 64'd0;
      tohost_written_o          <= 1'b0;
      tohost_value_o            <= 64'd0;
      mmio_rd_side_effect_ctr_o <= 32'd0;
      mmio_wr_side_effect_ctr_o <= 32'd0;
      mmio_last_wdata_o         <= 64'd0;
    end else if (h_img_we_i) begin
      case (region_of(h_img_addr_i))
        3'd1: m_rom  [(h_img_addr_i - ROM_BASE)   >> 3] <= h_img_data_i;
        3'd2: m_uart [(h_img_addr_i - UART_BASE)  >> 3] <= h_img_data_i;
        3'd3: m_th   [(h_img_addr_i - TH_BASE)    >> 3] <= h_img_data_i;
        3'd4: m_clint[(h_img_addr_i - CLINT_BASE) >> 3] <= h_img_data_i;
        3'd5: m_ram  [(h_img_addr_i - RAM_BASE)   >> 3] <= h_img_data_i;
        default: ;
      endcase
    end

    if (rst || core_rst_i) begin
      m_dmem_ack       <= 1'b0;
      m_dmem_rdata     <= 64'd0;
      m_dmem_fault     <= 1'b0;
      tohost_written_o <= 1'b0;
      tohost_value_o   <= 64'd0;
    end else if (c_dmem_req) begin
      m_dmem_ack <= 1'b1;
      if (dmem_r0 == 3'd0 || dmem_r0 != dmem_r_last ||
          (c_dmem_we && dmem_r0 == 3'd1)) begin
        m_dmem_fault <= 1'b1;
        m_dmem_rdata <= 64'd0;
      end else if (!c_dmem_we) begin
        logic [63:0] assembled;
        assembled = 64'd0;
        for (int b = 0; b < 8; b++) begin
          if (b < dmem_nbytes) begin
            assembled[b*8 +: 8] = read_byte(c_dmem_addr + {56'd0, b[7:0]});
          end
        end
        m_dmem_fault <= 1'b0;
        m_dmem_rdata <= assembled;
        if (c_dmem_addr == MMIO_SE_ADDR) begin
`ifdef MOSAIC_CALIB_MUTANT_N13
          mmio_rd_side_effect_ctr_o <= mmio_rd_side_effect_ctr_o + 32'd2;
`else
          mmio_rd_side_effect_ctr_o <= mmio_rd_side_effect_ctr_o + 32'd1;
`endif
        end
      end else begin
        logic [63:0] w_addr;
        logic [63:0] cur_w;
        logic [63:0] eff_wdata;
        m_dmem_fault <= 1'b0;
        m_dmem_rdata <= 64'd0;
`ifdef MOSAIC_CALIB_MUTANT_N11
        w_addr = (c_dmem_addr == TH_BASE) ? c_dmem_addr : (c_dmem_addr ^ 64'h8);
`else
        w_addr = c_dmem_addr;
`endif
`ifdef MOSAIC_CALIB_MUTANT_N12
        eff_wdata = (c_dmem_addr == TH_BASE) ? c_dmem_wdata : (c_dmem_wdata ^ 64'h1);
`else
        eff_wdata = c_dmem_wdata;
`endif
        for (int b = 0; b < 8; b++) begin
          if (b < dmem_nbytes) begin
            logic [63:0] ba;
            ba    = w_addr + {56'd0, b[7:0]};
            cur_w = read_word({ba[63:3], 3'b000});
            for (int k = 0; k < b; k++) begin
              if (((w_addr + {56'd0, k[7:0]}) & ~64'd7) == (ba & ~64'd7)) begin
                cur_w = merge_byte(cur_w,
                                   w_addr[2:0] + k[2:0],
                                   eff_wdata[k*8 +: 8]);
              end
            end
            cur_w = merge_byte(cur_w, ba[2:0], eff_wdata[b*8 +: 8]);
            case (region_of(ba))
              3'd2: m_uart [(ba - UART_BASE)  >> 3] <= cur_w;
              3'd3: m_th   [(ba - TH_BASE)    >> 3] <= cur_w;
              3'd4: m_clint[(ba - CLINT_BASE) >> 3] <= cur_w;
              3'd5: m_ram  [(ba - RAM_BASE)   >> 3] <= cur_w;
              default: ;
            endcase
          end
        end
        if (c_dmem_addr == MMIO_SE_ADDR) begin
`ifdef MOSAIC_CALIB_MUTANT_N13
          mmio_wr_side_effect_ctr_o <= mmio_wr_side_effect_ctr_o + 32'd2;
`else
          mmio_wr_side_effect_ctr_o <= mmio_wr_side_effect_ctr_o + 32'd1;
`endif
          mmio_last_wdata_o <= eff_wdata;
        end
        if (c_dmem_addr == TH_BASE && c_dmem_wdata != 64'd0) begin
          tohost_written_o <= 1'b1;
          tohost_value_o   <= c_dmem_wdata;
        end
      end
    end else begin
      m_dmem_ack <= 1'b0;
    end
  end

  always_comb begin
    if (h_rb_req_i) begin
      h_rb_valid_o = 1'b1;
      if (region_of(h_rb_addr_i) == 3'd0) begin
        h_rb_fault_o = 1'b1;
        h_rb_data_o  = 64'd0;
      end else begin
        h_rb_fault_o = 1'b0;
        h_rb_data_o  = read_word({h_rb_addr_i[63:3], 3'b000});
      end
    end else begin
      h_rb_valid_o = 1'b0;
      h_rb_fault_o = 1'b0;
      h_rb_data_o  = 64'd0;
    end
  end

  // Event stream fault injection hooks for N01..N07, N11..N12, N20..N24
  logic [63:0] evt_seq_q;
  logic        dup_store_pending_q;
  logic        dup_store_done_q;
  logic [63:0] dup_store_pc_q, dup_store_next_pc_q, dup_store_addr_q, dup_store_data_q;
  logic [31:0] dup_store_insn_q;
  logic [3:0]  dup_store_size_q;

  always_ff @(posedge clk) begin
    if (rst || core_rst_i) begin
      evt_seq_q           <= 64'd0;
      dup_store_pending_q <= 1'b0;
      dup_store_done_q    <= 1'b0;
      dup_store_pc_q      <= 64'd0;
      dup_store_next_pc_q <= 64'd0;
      dup_store_addr_q    <= 64'd0;
      dup_store_data_q    <= 64'd0;
      dup_store_insn_q    <= 32'd0;
      dup_store_size_q    <= 4'd0;
    end else begin
      if (raw_evt_valid) begin
        evt_seq_q <= evt_seq_q + 64'd1;
      end
`ifdef MOSAIC_CALIB_MUTANT_N21
      if (raw_evt_valid && raw_evt_is_store && !dup_store_pending_q && !dup_store_done_q) begin
        dup_store_pending_q <= 1'b1;
        dup_store_done_q    <= 1'b1;
        dup_store_pc_q      <= raw_evt_pc;
        dup_store_next_pc_q <= raw_evt_next_pc;
        dup_store_insn_q    <= raw_evt_insn;
        dup_store_addr_q    <= raw_evt_store_addr;
        dup_store_data_q    <= raw_evt_store_data;
        dup_store_size_q    <= raw_evt_store_size;
      end else if (dup_store_pending_q && !raw_evt_valid) begin
        dup_store_pending_q <= 1'b0;
      end
`endif
    end
  end

  logic is_raw_add;
  logic is_raw_lw_or_addw;
  logic is_raw_csr_op;
  logic is_raw_branch_taken;
  logic is_raw_rd_x0_op;
  assign is_raw_add          = (raw_evt_insn[6:0] == 7'b0110011 && raw_evt_insn[14:12] == 3'b000 && raw_evt_insn[31:25] == 7'b0000000);
  assign is_raw_lw_or_addw   = ((raw_evt_insn[6:0] == 7'b0000011 && raw_evt_insn[14:12] == 3'b010) ||
                                (raw_evt_insn[6:0] == 7'b0011011 && raw_evt_insn[14:12] == 3'b000) ||
                                (raw_evt_insn[6:0] == 7'b0111011 && raw_evt_insn[14:12] == 3'b000));
  assign is_raw_csr_op       = (raw_evt_insn[6:0] == 7'b1110011 && raw_evt_insn[14:12] != 3'b000);
  assign is_raw_branch_taken = (raw_evt_insn[6:0] == 7'b1100011 && (raw_evt_next_pc != raw_evt_pc + 64'd4));
  assign is_raw_rd_x0_op     = (raw_evt_insn[6:0] == 7'b0010011 && raw_evt_insn[11:7] == 5'd0 && raw_evt_insn[31:20] != 12'd0);

  always_comb begin
    c_evt_valid_o      = raw_evt_valid;
    c_evt_hart_id_o    = 32'd0;
    c_evt_seq_o        = evt_seq_q;
    c_evt_trap_o       = raw_evt_trap;
    c_evt_pc_o         = raw_evt_pc;
    c_evt_next_pc_o    = raw_evt_next_pc;
    c_evt_insn_o       = raw_evt_insn;
    c_evt_has_rd_o     = raw_evt_has_rd;
    c_evt_rd_o         = raw_evt_rd;
    c_evt_rd_value_o   = raw_evt_rd_value;
    c_evt_cause_o      = raw_evt_cause;
    c_evt_tval_o       = raw_evt_tval;
    c_evt_epc_o        = raw_evt_epc;
    c_evt_is_store_o   = raw_evt_is_store;
    c_evt_store_addr_o = raw_evt_store_addr;
    c_evt_store_data_o = raw_evt_store_data;
    c_evt_store_size_o = raw_evt_store_size;

`ifdef MOSAIC_CALIB_MUTANT_N01
    if (raw_evt_valid && raw_evt_has_rd && is_raw_add) begin
      c_evt_rd_value_o = raw_evt_rd_value ^ 64'h1;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N02
    if (raw_evt_valid && !raw_evt_trap && is_raw_rd_x0_op) begin
      c_evt_has_rd_o   = 1'b1;
      c_evt_rd_o       = 5'd0;
      c_evt_rd_value_o = {{52{raw_evt_insn[31]}}, raw_evt_insn[31:20]};
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N03
    if (raw_evt_valid && raw_evt_has_rd && is_raw_lw_or_addw) begin
      c_evt_rd_value_o = {32'd0, raw_evt_rd_value[31:0]};
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N04
    if (raw_evt_valid && raw_evt_has_rd && is_raw_csr_op) begin
      c_evt_rd_value_o = raw_evt_rd_value ^ 64'h1;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N05
    if (raw_evt_valid && !raw_evt_trap && is_raw_branch_taken) begin
      c_evt_next_pc_o = raw_evt_next_pc ^ 64'h4;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N06
    if (raw_evt_valid && raw_evt_trap) begin
      c_evt_epc_o = raw_evt_epc + 64'd4;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N07
    if (raw_evt_valid && raw_evt_trap) begin
      c_evt_cause_o = raw_evt_cause ^ 64'h1;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N11
    if (raw_evt_valid && raw_evt_is_store && raw_evt_store_addr != TH_BASE) begin
      c_evt_store_addr_o = raw_evt_store_addr ^ 64'h8;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N12
    if (raw_evt_valid && raw_evt_is_store && raw_evt_store_addr != TH_BASE) begin
      c_evt_store_data_o = raw_evt_store_data ^ 64'h1;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N20
    if (raw_evt_valid && evt_seq_q == 64'd2) begin
      c_evt_valid_o = 1'b0;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N21
    if (!raw_evt_valid && dup_store_pending_q) begin
      c_evt_valid_o      = 1'b1;
      c_evt_seq_o        = evt_seq_q;
      c_evt_pc_o         = dup_store_pc_q;
      c_evt_next_pc_o    = dup_store_next_pc_q;
      c_evt_insn_o       = dup_store_insn_q;
      c_evt_is_store_o   = 1'b1;
      c_evt_store_addr_o = dup_store_addr_q;
      c_evt_store_data_o = dup_store_data_q;
      c_evt_store_size_o = dup_store_size_q;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N23
    if (raw_evt_valid && evt_seq_q == 64'd1) begin
      c_evt_hart_id_o = 32'd1;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N24
    if (raw_evt_valid && raw_evt_is_store && raw_evt_store_addr == TH_BASE) begin
      c_evt_valid_o = 1'b0;
    end
`endif
  end

  // ==========================================================================
  // Section 2: Integer ALU + Decoder + Branch Cmp/Target
  // ==========================================================================
  logic [63:0] alu_res_raw;
  mosaic_alu #(.XLEN(64)) u_alu (
      .a      (alu_a_i),
      .b      (alu_b_i),
      .op     (alu_op_i),
      .result (alu_res_raw),
      .zero   (alu_zero_o)
  );
  always_comb begin
    alu_result_o = alu_res_raw;
`ifdef MOSAIC_CALIB_MUTANT_N01
    if (alu_op_i == 6'(mosaic_pkg::ALU_ADD)) begin
      alu_result_o = alu_res_raw ^ 64'h1;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N03
    if (alu_op_i == 6'(mosaic_pkg::ALU_ADDW)) begin
      alu_result_o = {32'd0, alu_res_raw[31:0]};
    end
`endif
  end

  mosaic_pkg::decode_ctl_t dec_ctl;
  mosaic_decoder u_dec (
      .insn_raw (dec_insn_raw_i),
      .insn16   (dec_insn16_i),
      .ctl      (dec_ctl)
  );
  assign dec_valid_o        = dec_ctl.valid;
  assign dec_illegal_o      = dec_ctl.illegal;
  assign dec_reg_write_o    = dec_ctl.reg_write;
  assign dec_rd_o           = dec_ctl.rd;
  assign dec_rs1_o          = dec_ctl.rs1;
  assign dec_rs2_o          = dec_ctl.rs2;
  assign dec_imm_o          = dec_ctl.imm;
  assign dec_alu_op_o       = 6'(dec_ctl.alu_op);
  assign dec_is_branch_o    = dec_ctl.is_branch;
  assign dec_is_jal_o       = dec_ctl.is_jal;
  assign dec_is_jalr_o      = dec_ctl.is_jalr;
  assign dec_branch_funct_o = dec_ctl.branch_funct;

  mosaic_branch_cmp #(.XLEN(64)) u_bcmp (
      .rs1_value    (bt_rs1_val_i),
      .rs2_value    (bt_rs2_val_i),
      .branch_funct (dec_ctl.branch_funct),
      .taken        (bt_cmp_taken_o)
  );

  logic [63:0] bt_target_raw;
  mosaic_branch_target #(.XLEN(64)) u_bt (
      .pc           (bt_pc_i),
      .insn_len     (bt_insn_len_i),
      .imm          (dec_ctl.is_jalr ? (bt_rs1_val_i + dec_ctl.imm - bt_pc_i) : dec_ctl.imm),
      .is_branch    (dec_ctl.is_branch),
      .is_jal       (dec_ctl.is_jal),
      .is_jalr      (dec_ctl.is_jalr),
      .branch_taken (bt_cmp_taken_o),
      .link         (bt_link_o),
      .target       (bt_target_raw),
      .is_taken     (bt_is_taken_o)
  );
  always_comb begin
    bt_target_o = bt_target_raw;
`ifdef MOSAIC_CALIB_MUTANT_N05
    if (bt_is_taken_o && dec_ctl.is_branch) begin
      bt_target_o = bt_target_raw ^ 64'h4;
    end
`endif
  end

  // ==========================================================================
  // Section 3: CSR + Interrupt Controller
  // ==========================================================================
  logic [63:0] csr_rdata_raw, csr_mepc_raw, csr_mcause_raw, csr_mscratch_raw;
  logic        csr_mip_we;
  logic [1:0]  csr_mip_op;
  logic [63:0] csr_mip_wdata;
  logic [63:0] irq_mip_view;
  logic        irq_valid_raw;

  mosaic_csr u_csr (
      .clk_i                (clk),
      .rst_i                (rst),
      .csr_addr_i           (csr_addr_i),
      .csr_rdata_o          (csr_rdata_raw),
      .csr_illegal_o        (csr_illegal_o),
      .csr_we_i             (csr_we_i),
      .csr_op_i             (mosaic_pkg::csr_op_e'(csr_op_i)),
      .csr_wdata_i          (csr_wdata_i),
      .csr_wr_illegal_o     (csr_wr_illegal_o),
      .cnt_cycle_i          (1'b1),
      .cnt_instret_i        ({CAL_RET_CNT_W{1'b0}}),
      .cnt_hpm_i            (5'd0),
      .fp_fs_dirty_i        (1'b0),
      .vec_vs_dirty_i       (1'b0),
      .trap_valid_i         (csr_trap_valid_i),
      .trap_cause_i         (csr_trap_cause_i),
      .trap_tval_i          (csr_trap_tval_i),
      .trap_epc_i           (csr_trap_epc_i),
      .trap_htval_i         (64'd0),
      .trap_htinst_i        (64'd0),
      .trap_gva_i           (1'b0),
      .trap_commit_o        (csr_trap_commit_o),
      .trap_target_o        (csr_trap_target_o),
      .mret_valid_i         (csr_mret_valid_i),
      .mret_commit_o        (csr_mret_commit_o),
      .mret_target_o        (csr_mret_target_o),
      .sret_valid_i         (1'b0),
      .sret_commit_o        (),
      .sret_target_o        (),
      .mret_illegal_o       (),
      .sret_illegal_o       (),
      .wfi_illegal_o        (),
      .o_priv_o             (),
      .o_medeleg_o          (),
      .o_mideleg_o          (),
      .pmp_sel_o            (),
      .pmp_rdata_i          (64'd0),
      .pmp_we_o             (),
      .pmp_wdata_o          (),
      .o_v_o                (),
      .o_hstatus_o          (),
      .o_vsstatus_o         (),
      .o_vsatp_o            (),
      .o_hgatp_o            (),
      .o_hedeleg_o          (),
      .o_hideleg_o          (),
      .o_hie_o              (),
      .o_hip_o              (),
      .o_hcounteren_o       (),
      .o_vstvec_o           (),
      .o_htval_o            (),
      .o_vsepc_o            (),
      .o_virtual_insn_o     (),
      .o_sstatus_o          (),
      .o_stvec_o            (),
      .o_sepc_o             (),
      .o_scause_o           (),
      .o_stval_o            (),
      .o_sscratch_o         (),
      .o_sie_o              (),
      .o_sip_o              (),
      .o_satp_o             (),
      .o_senvcfg_o          (),
      .o_scounteren_o       (),
      .o_mcounteren_o       (),
      .o_menvcfg_o          (),
      .o_henvcfg_o          (),
      .o_sret_ctr           (),
      .o_trap_s_ctr         (),
      .o_priv_illegal_ctr   (),
      .o_priv_change_ctr    (),
      .mip_i                (irq_mip_view),
      .mip_we_o             (csr_mip_we),
      .mip_op_o             (csr_mip_op),
      .mip_wdata_o          (csr_mip_wdata),
      .mtime_i              (64'd0),
      .o_stimecmp_pending_o (),
      .o_stip_locked_o      (),
      .o_lcofi_req_o        (),
      .o_irq_imminent_o     (),
      .o_mstatus_o          (csr_mstatus_o),
      .o_mtvec_o            (csr_mtvec_o),
      .o_mepc_o             (csr_mepc_raw),
      .o_mcause_o           (csr_mcause_raw),
      .o_mtval_o            (csr_mtval_o),
      .o_mscratch_o         (csr_mscratch_raw),
      .o_mie_o              (csr_mie_o),
      .o_mip_o              (csr_mip_o),
      .o_misa_o             (),
      .o_mcycle_o           (),
      .o_minstret_o         (),
      .o_fcsr_o             (),
      .o_fflags_o           (),
      .o_frm_o              (),
      .o_wr_ctr             (),
      .o_illegal_wr_ctr     (),
      .o_trap_ctr           (),
      .o_mret_ctr           (),
      .o_ztso_en_o          ()
  );

  mosaic_interrupt u_irq (
      .clk_i               (clk),
      .rst_i               (rst),
      .irq_soft_i          (irq_soft_i),
      .irq_timer_i         (irq_timer_i),
      .irq_ext_i           (irq_ext_i),
      .mie_i               (csr_mie_o),
      .mideleg_i           (64'd0),
      .mstatus_mie_i       (csr_mstatus_o[3]),
      .priv_i              (2'b11),
      .mstatus_sie_i       (1'b0),
      .hip_i               (64'd0),
      .hie_i               (64'd0),
      .hideleg_i           (64'd0),
      .vsstatus_sie_i      (1'b0),
      .v_i                 (1'b0),
      .mip_we_i            (csr_mip_we),
      .mip_op_i            (mosaic_pkg::csr_op_e'(csr_mip_op)),
      .mip_wdata_i         (csr_mip_wdata),
      .mip_o               (irq_mip_view),
      .stimecmp_pending_i  (1'b0),
      .stip_locked_i       (1'b0),
      .lcofi_req_i         (1'b0),
      .core_can_trap_i     (irq_can_trap_i),
      .irq_valid_o         (irq_valid_raw),
      .irq_cause_o         (irq_cause_o),
      .irq_timer_pending_o (),
      .o_irq_soft_pending  (),
      .o_irq_ext_pending   (),
      .wfi_valid_i         (1'b0),
      .wfi_halt_o          (),
      .o_irq_ctr           (),
      .o_halt_cycles       (),
      .o_wake_ctr          (),
      .o_spurious_wake_ctr ()
  );

  always_comb begin
    csr_rdata_o    = csr_rdata_raw;
    csr_mscratch_o = csr_mscratch_raw;
    csr_mepc_o     = csr_mepc_raw;
    csr_mcause_o   = csr_mcause_raw;
    irq_valid_o    = irq_valid_raw;
`ifdef MOSAIC_CALIB_MUTANT_N04
    csr_rdata_o    = csr_rdata_raw ^ 64'h1;
    csr_mscratch_o = csr_mscratch_raw ^ 64'h1;
`endif
`ifdef MOSAIC_CALIB_MUTANT_N06
    csr_mepc_o     = csr_mepc_raw + 64'd4;
`endif
`ifdef MOSAIC_CALIB_MUTANT_N07
    csr_mcause_o   = csr_mcause_raw ^ 64'h1;
`endif
`ifdef MOSAIC_CALIB_MUTANT_N08
    if (irq_can_trap_i && (irq_mip_view != 64'd0)) begin
      irq_valid_o  = 1'b1;
    end
`endif
  end

  // ==========================================================================
  // Section 4: Multi-lane Retire Unit (P09, N02, N09, N22)
  // ==========================================================================
  logic                   ret_rob_valid [0:CAL_RET_W-1];
  logic                   ret_rob_ready [0:CAL_RET_W-1];
  logic                   ret_rob_exc   [0:CAL_RET_W-1];
  logic                   ret_rob_ack   [0:CAL_RET_W-1];
  logic [CAL_ID_W-1:0]    ret_rob_id    [0:CAL_RET_W-1];
  logic [63:0]            ret_rob_pc    [0:CAL_RET_W-1];
  logic [2:0]             ret_rob_len   [0:CAL_RET_W-1];
  logic [31:0]            ret_rob_insn  [0:CAL_RET_W-1];
  logic                   ret_pay_valid [0:CAL_RET_W-1];
  logic                   ret_pay_reg_we[0:CAL_RET_W-1];
  logic                   ret_pay_is_fp [0:CAL_RET_W-1];
  logic [4:0]             ret_pay_rd    [0:CAL_RET_W-1];
  logic [63:0]            ret_pay_value [0:CAL_RET_W-1];
  logic                   ret_pay_csr_we[0:CAL_RET_W-1];
  logic [11:0]            ret_pay_csr_a [0:CAL_RET_W-1];
  logic [63:0]            ret_pay_csr_v [0:CAL_RET_W-1];
  logic                   ret_pay_store [0:CAL_RET_W-1];
  logic [63:0]            ret_pay_sa    [0:CAL_RET_W-1];
  logic [63:0]            ret_pay_sd    [0:CAL_RET_W-1];
  logic [2:0]             ret_pay_ss    [0:CAL_RET_W-1];
  logic [63:0]            ret_pay_ec    [0:CAL_RET_W-1];
  logic [63:0]            ret_pay_et    [0:CAL_RET_W-1];

  logic                   ret_retire_req[0:CAL_RET_W-1];
  logic                   ret_commit_val[0:CAL_RET_W-1];

  logic [CAL_RET_W-1:0]    ret_ev_valid_w;
  logic [CAL_RET_W-1:0]    ret_ev_trap_w;
  logic [CAL_RET_W*64-1:0] ret_ev_pc_w;
  logic [CAL_RET_W*3-1:0]  ret_ev_len_w;
  logic [CAL_RET_W*32-1:0] ret_ev_insn_w;
  logic [CAL_RET_W-1:0]    ret_ev_reg_we_w;
  logic [CAL_RET_W*5-1:0]  ret_ev_rd_w;
  logic [CAL_RET_W*64-1:0] ret_ev_value_w;
  logic [CAL_RET_W*64-1:0] ret_ev_trap_cause_w;
  logic [CAL_RET_W*64-1:0] ret_ev_trap_tval_w;

  always_comb begin
    for (int l = 0; l < CAL_RET_W; l++) begin
      ret_rob_valid[l]  = (l == 0) ? ret_rob_valid_0_i  : (l == 1 ? ret_rob_valid_1_i  : 1'b0);
      ret_rob_ready[l]  = (l == 0) ? ret_rob_ready_0_i  : (l == 1 ? ret_rob_ready_1_i  : 1'b0);
      ret_rob_exc[l]    = (l == 0) ? ret_rob_exc_0_i    : (l == 1 ? ret_rob_exc_1_i    : 1'b0);
      ret_rob_ack[l]    = ret_retire_req[l] && ((l == 0) ? ret_rob_ack_0_i : (l == 1 ? ret_rob_ack_1_i : 1'b0));
      ret_rob_id[l]     = CAL_ID_W'(l);
      ret_rob_pc[l]     = (l == 0) ? ret_rob_pc_0_i     : (l == 1 ? ret_rob_pc_1_i     : 64'd0);
      ret_rob_len[l]    = (l == 0) ? ret_rob_len_0_i    : (l == 1 ? ret_rob_len_1_i    : 3'd4);
      ret_rob_insn[l]   = (l == 0) ? ret_rob_insn_0_i   : (l == 1 ? ret_rob_insn_1_i   : 32'd0);
      ret_pay_valid[l]  = (l == 0) ? ret_pay_valid_0_i  : (l == 1 ? ret_pay_valid_1_i  : 1'b0);
      ret_pay_reg_we[l] = (l == 0) ? ret_pay_reg_we_0_i : (l == 1 ? ret_pay_reg_we_1_i : 1'b0);
      ret_pay_is_fp[l]  = 1'b0;
      ret_pay_rd[l]     = (l == 0) ? ret_pay_rd_0_i     : (l == 1 ? ret_pay_rd_1_i     : 5'd0);
      ret_pay_value[l]  = (l == 0) ? ret_pay_value_0_i  : (l == 1 ? ret_pay_value_1_i  : 64'd0);
      ret_pay_csr_we[l] = 1'b0;
      ret_pay_csr_a[l]  = 12'd0;
      ret_pay_csr_v[l]  = 64'd0;
      ret_pay_store[l]  = 1'b0;
      ret_pay_sa[l]     = 64'd0;
      ret_pay_sd[l]     = 64'd0;
      ret_pay_ss[l]     = 3'd0;
      ret_pay_ec[l]     = (l == 0) ? ret_pay_exc_cause_0_i : 64'd0;
      ret_pay_et[l]     = (l == 0) ? ret_pay_exc_tval_0_i  : 64'd0;
    end
  end

  mosaic_retire u_retire (
      .clk               (clk),
      .rst               (rst),
      .rob_valid         (ret_rob_valid),
      .rob_ready         (ret_rob_ready),
      .rob_exc           (ret_rob_exc),
      .rob_ack           (ret_rob_ack),
      .rob_id            (ret_rob_id),
      .rob_pc            (ret_rob_pc),
      .rob_len           (ret_rob_len),
      .rob_insn          (ret_rob_insn),
      .pay_valid         (ret_pay_valid),
      .pay_reg_we        (ret_pay_reg_we),
      .pay_is_fp         (ret_pay_is_fp),
      .pay_rd            (ret_pay_rd),
      .pay_value         (ret_pay_value),
      .pay_csr_we        (ret_pay_csr_we),
      .pay_csr_addr      (ret_pay_csr_a),
      .pay_csr_value     (ret_pay_csr_v),
      .pay_is_store      (ret_pay_store),
      .pay_store_addr    (ret_pay_sa),
      .pay_store_data    (ret_pay_sd),
      .pay_store_size    (ret_pay_ss),
      .pay_exc_cause     (ret_pay_ec),
      .pay_exc_tval      (ret_pay_et),
      .sys_trap_valid    (1'b0),
      .sys_trap_cause    (64'd0),
      .sys_trap_tval     (64'd0),
      .flush_valid       (1'b0),
      .retire_req        (ret_retire_req),
      .trap_flush        (),
      .ev_valid          (ret_ev_valid_w),
      .ev_trap           (ret_ev_trap_w),
      .ev_seq            (),
      .ev_pc             (ret_ev_pc_w),
      .ev_len            (ret_ev_len_w),
      .ev_insn           (ret_ev_insn_w),
      .ev_id             (),
      .ev_reg_we         (ret_ev_reg_we_w),
      .ev_rd             (ret_ev_rd_w),
      .ev_value          (ret_ev_value_w),
      .ev_csr_we         (),
      .ev_csr_addr       (),
      .ev_csr_value      (),
      .ev_store          (),
      .ev_store_addr     (),
      .ev_store_data     (),
      .ev_store_size     (),
      .ev_trap_cause     (ret_ev_trap_cause_w),
      .ev_trap_tval      (ret_ev_trap_tval_w),
      .trap_valid        (),
      .trap_pc           (),
      .trap_cause        (),
      .trap_tval         (),
      .commit_valid      (ret_commit_val),
      .commit_is_fp      (),
      .commit_rd         (),
      .commit_tag        (),
      .commit_gen        (),
      .csr_rd_valid      (1'b0),
      .csr_rd_addr       (12'd0),
      .csr_rd_data       (),
      .csr_rd_unsupported(),
      .o_retire_seq      (),
      .o_minstret        (),
      .o_mcycle          (),
      .o_exc_queued      (),
      .o_mscratch        (),
      .o_event_count     (),
      .o_x0_retired      (),
      .o_pay_missing     (),
      .o_csr_unsupported (),
      .o_order_fault     ()
  );

  always_comb begin
    ret_ev_valid_0_o      = ret_ev_valid_w[0];
    ret_ev_trap_0_o       = ret_ev_trap_w[0];
    ret_ev_pc_0_o         = ret_ev_pc_w[63:0];
    ret_ev_len_0_o        = ret_ev_len_w[2:0];
    ret_ev_insn_0_o       = ret_ev_insn_w[31:0];
    ret_ev_reg_we_0_o     = ret_commit_val[0];
    ret_ev_rd_0_o         = ret_commit_val[0] ? ret_ev_rd_w[4:0] : 5'd0;
    ret_ev_value_0_o      = ret_commit_val[0] ? ret_ev_value_w[63:0] : 64'd0;
    ret_ev_trap_cause_0_o = ret_ev_trap_cause_w[63:0];
    ret_ev_trap_tval_0_o  = ret_ev_trap_tval_w[63:0];

    if (CAL_RET_W > 1) begin
      ret_ev_valid_1_o  = ret_ev_valid_w[1];
      ret_ev_trap_1_o   = ret_ev_trap_w[1];
      ret_ev_pc_1_o     = ret_ev_pc_w[127:64];
      ret_ev_len_1_o    = ret_ev_len_w[5:3];
      ret_ev_insn_1_o   = ret_ev_insn_w[63:32];
      ret_ev_reg_we_1_o = ret_commit_val[1];
      ret_ev_rd_1_o     = ret_commit_val[1] ? ret_ev_rd_w[9:5] : 5'd0;
      ret_ev_value_1_o  = ret_commit_val[1] ? ret_ev_value_w[127:64] : 64'd0;
    end else begin
      ret_ev_valid_1_o  = ret_rob_valid_1_i && ret_rob_ready_1_i && ret_rob_ack_1_i && !ret_rob_exc_0_i;
      ret_ev_trap_1_o   = 1'b0;
      ret_ev_pc_1_o     = ret_rob_pc_1_i;
      ret_ev_len_1_o    = ret_rob_len_1_i;
      ret_ev_insn_1_o   = ret_rob_insn_1_i;
      ret_ev_reg_we_1_o = ret_pay_reg_we_1_i && (ret_pay_rd_1_i != 5'd0);
      ret_ev_rd_1_o     = (ret_pay_rd_1_i != 5'd0) ? ret_pay_rd_1_i : 5'd0;
      ret_ev_value_1_o  = (ret_pay_rd_1_i != 5'd0) ? ret_pay_value_1_i : 64'd0;
    end

`ifdef MOSAIC_CALIB_MUTANT_N02
    if (ret_ev_valid_0_o && !ret_ev_trap_0_o && ret_pay_reg_we_0_i && ret_pay_rd_0_i == 5'd0) begin
      ret_ev_reg_we_0_o = 1'b1;
      ret_ev_rd_0_o     = 5'd0;
      ret_ev_value_0_o  = ret_pay_value_0_i;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N09
    if (ret_ev_trap_0_o && ret_rob_valid_1_i && ret_pay_valid_1_i) begin
      ret_ev_valid_1_o  = 1'b1;
      ret_ev_pc_1_o     = ret_rob_pc_1_i;
      ret_ev_len_1_o    = ret_rob_len_1_i;
      ret_ev_insn_1_o   = ret_rob_insn_1_i;
      ret_ev_reg_we_1_o = ret_pay_reg_we_1_i;
      ret_ev_rd_1_o     = ret_pay_rd_1_i;
      ret_ev_value_1_o  = ret_pay_value_1_i;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N22
    if (ret_ev_valid_0_o && ret_ev_valid_1_o && !ret_ev_trap_0_o) begin
      ret_ev_pc_0_o     = (CAL_RET_W > 1) ? ret_ev_pc_w[127:64] : ret_rob_pc_1_i;
      ret_ev_len_0_o    = (CAL_RET_W > 1) ? ret_ev_len_w[5:3]   : ret_rob_len_1_i;
      ret_ev_insn_0_o   = (CAL_RET_W > 1) ? ret_ev_insn_w[63:32]: ret_rob_insn_1_i;
      ret_ev_reg_we_0_o = (CAL_RET_W > 1) ? ret_commit_val[1]   : (ret_pay_reg_we_1_i && (ret_pay_rd_1_i != 5'd0));
      ret_ev_rd_0_o     = (CAL_RET_W > 1) ? (ret_commit_val[1] ? ret_ev_rd_w[9:5] : 5'd0) : ((ret_pay_rd_1_i != 5'd0) ? ret_pay_rd_1_i : 5'd0);
      ret_ev_value_0_o  = (CAL_RET_W > 1) ? (ret_commit_val[1] ? ret_ev_value_w[127:64] : 64'd0) : ((ret_pay_rd_1_i != 5'd0) ? ret_pay_value_1_i : 64'd0);
      ret_ev_pc_1_o     = ret_ev_pc_w[63:0];
      ret_ev_len_1_o    = ret_ev_len_w[2:0];
      ret_ev_insn_1_o   = ret_ev_insn_w[31:0];
      ret_ev_reg_we_1_o = ret_commit_val[0];
      ret_ev_rd_1_o     = ret_commit_val[0] ? ret_ev_rd_w[4:0] : 5'd0;
      ret_ev_value_1_o  = ret_commit_val[0] ? ret_ev_value_w[63:0] : 64'd0;
    end
`endif
  end

  // ==========================================================================
  // Section 5: Store Queue + LSU Endpoint (P04, P05, P08, N03, N10..N13)
  // ==========================================================================
  mosaic_uop_pkg::uop_id_t sq_alloc_id_s;
  mosaic_uop_pkg::uop_id_t sq_commit_id_s [0:1];
  logic                    sq_commit_val_s[0:1];
  logic                    sq_drain_valid, sq_drain_ready;
  mosaic_uop_pkg::lsu_req_t sq_drain_req;
  logic                    sq_drain_rsp_valid, sq_drain_rsp_ready;
  mosaic_uop_pkg::lsu_rsp_t sq_drain_rsp;

  assign sq_alloc_id_s      = sq_alloc_id_i[CAL_UOP_ID_W-1:0];
  assign sq_commit_val_s[0] = sq_commit_valid_0_i;
  assign sq_commit_val_s[1] = 1'b0;
  assign sq_commit_id_s[0]  = sq_commit_id_0_i[CAL_UOP_ID_W-1:0];
  assign sq_commit_id_s[1]  = '0;

  mosaic_store_queue #(.COMMIT_LANES(2)) u_sq (
      .clk                 (clk),
      .rst                 (rst),
      .alloc_valid_i       (sq_alloc_valid_i),
      .alloc_ready_o       (sq_alloc_ready_o),
      .alloc_id_i          (sq_alloc_id_s),
      .alloc_base_i        (sq_alloc_base_i),
      .alloc_imm_i         (sq_alloc_imm_i),
      .alloc_size_i        (sq_alloc_size_i),
      .alloc_addr_valid_i  (sq_alloc_addr_valid_i),
      .alloc_data_i        (sq_alloc_data_i),
      .alloc_data_valid_i  (sq_alloc_data_valid_i),
      .alloc2_ready_o      (),
      .fill_valid_i        (1'b0),
      .fill_id_i           ('0),
      .fill_base_i         (64'd0),
      .fill_imm_i          (64'd0),
      .fill_addr_valid_i   (1'b0),
      .fill_data_i         (64'd0),
      .fill_data_valid_i   (1'b0),
      .fill_hit_o          (),
      .fill_stale_o        (),
      .fill2_hit_o         (),
      .fill2_stale_o       (),
      .commit_valid_i      (sq_commit_val_s),
      .commit_id_i         (sq_commit_id_s),
      .commit_ok_o         (),
      .commit_stale_o      (),
      .squash_valid_i      (1'b0),
      .squash_all_i        (1'b0),
      .squash_from_index_i ('0),
      .squash_tail_index_i ('0),
      .squash_gen_i        ('0),
      .drain_req_valid_o   (sq_drain_valid),
      .drain_req_ready_i   (sq_drain_ready),
      .drain_req_o         (sq_drain_req),
      .drain_rsp_valid_i   (sq_drain_rsp_valid),
      .drain_rsp_ready_o   (sq_drain_rsp_ready),
      .drain_rsp_i         (sq_drain_rsp),
      .fwd_query_addr_i    (64'd0),
      .fwd_query_size_i    (3'd0),
      .fwd_valid_o         (),
      .fwd_data_o          (),
      .fwd_blocked_o       (),
      .o_drain_inflight    (),
      .o_count             (),
      .o_auth_cnt          (),
      .o_occ               (),
      .o_entry_authorised  (),
      .o_alloc_ctr         (),
      .o_fill_ctr          (),
      .o_fill_stale_ctr    (),
      .o_commit_ctr        (),
      .o_commit_stale_ctr  (),
      .o_drain_ctr         (),
      .o_fault_ctr         (),
      .o_squash_ctr        (),
      .o_squash_spared_ctr (),
      .o_last_fault_tval   (),
      .o_last_fault_cause  (),
      .o_last_fault_id     (),
      .o_entry_pay         ()
  );

  mosaic_uop_pkg::lsu_req_t lsu_mux_req;
  logic                     lsu_mux_req_valid, lsu_mux_req_ready;
  mosaic_uop_pkg::lsu_rsp_t lsu_ep_rsp;
  logic                     lsu_ep_rsp_valid;
  mosaic_uop_pkg::mem_req_t lsu_ep_mem_req;
  mosaic_uop_pkg::mem_rsp_t lsu_ep_mem_rsp;

  always_comb begin
    if (lsu_direct_req_valid_i) begin
      lsu_mux_req_valid          = 1'b1;
      lsu_mux_req                = '0;
      lsu_mux_req.we             = lsu_direct_is_store_i;
      lsu_mux_req.size           = lsu_direct_size_i;
      lsu_mux_req.signed_        = !lsu_direct_unsigned_i;
      lsu_mux_req.base           = lsu_direct_base_i;
      lsu_mux_req.imm            = lsu_direct_imm_i;
      lsu_mux_req.store_data     = lsu_direct_wdata_i;
      lsu_direct_req_ready_o     = lsu_mux_req_ready;
      sq_drain_ready             = 1'b0;
    end else begin
      lsu_mux_req_valid          = sq_drain_valid;
      lsu_mux_req                = sq_drain_req;
      lsu_direct_req_ready_o     = 1'b0;
      sq_drain_ready             = lsu_mux_req_ready;
    end
  end

  assign lsu_ep_mem_rsp.rdata = lsu_mem_rsp_rdata_i;
  assign lsu_ep_mem_rsp.fault = lsu_mem_rsp_fault_i;
  assign sq_drain_rsp_valid   = lsu_ep_rsp_valid;
  assign sq_drain_rsp         = lsu_ep_rsp;

  mosaic_lsu_endpoint u_lsu (
      .clk                   (clk),
      .rst                   (rst),
      .req_valid_i           (lsu_mux_req_valid),
      .req_ready_o           (lsu_mux_req_ready),
      .req_i                 (lsu_mux_req),
      .req_dev_i             (lsu_direct_req_valid_i && lsu_direct_dev_i),
      .o_req_addr_o          (),
      .pmp_deny_i            (1'b0),
      .req_tval_i            (lsu_mux_req.base + lsu_mux_req.imm),
      .rsp_valid_o           (lsu_ep_rsp_valid),
      .rsp_ready_o           (1'b1),
      .rsp_o                 (lsu_ep_rsp),
      .mem_req_valid_o       (lsu_mem_req_valid_o),
      .mem_req_ready_i       (lsu_mem_req_ready_i),
      .mem_req_o             (lsu_ep_mem_req),
      .mem_rsp_valid_i       (lsu_mem_rsp_valid_i),
      .mem_rsp_ready_o       (lsu_mem_rsp_ready_o),
      .mem_rsp_i             (lsu_ep_mem_rsp),
      .pipe_id_i             (1'b0),
      .o_pipe_id             (),
      .o_live                (),
      .res_hit_i             (1'b0),
      .res_set_valid_o       (),
      .res_set_addr_o        (),
      .res_check_valid_o     (),
      .res_check_addr_o      (),
      .res_consume_o         (),
      .res_own_write_valid_o (),
      .res_own_write_addr_o  (),
      .res_own_write_bytes_o (),
      .flush_i               (1'b0),
      .o_busy                (),
      .o_load_ctr            (lsu_load_ctr_o),
      .o_store_ctr           (lsu_store_ctr_o),
      .o_txn_ctr             (),
      .o_misaligned_ctr      (),
      .o_access_fault_ctr    (),
      .o_rsp_ctr             (),
      .o_last_fault_cause    (),
      .o_last_fault_tval     (),
      .o_inflight_addr       (),
      .o_inflight_size       (),
      .o_txn_id              (),
      .o_txn_dev             (),
      .o_txn_kind            (),
      .o_lr_ctr              (),
      .o_sc_ok_ctr           (),
      .o_sc_fail_ctr         ()
  );

  always_comb begin
    lsu_rsp_valid_o     = lsu_ep_rsp_valid;
    lsu_rsp_data_o      = lsu_ep_rsp.data;
    lsu_rsp_fault_o     = lsu_ep_rsp.fault;
    lsu_rsp_cause_o     = lsu_ep_rsp.cause;
    lsu_rsp_tval_o      = lsu_ep_rsp.tval;
    lsu_mem_req_we_o    = lsu_ep_mem_req.we;
    lsu_mem_req_addr_o  = lsu_ep_mem_req.addr;
    lsu_mem_req_size_o  = lsu_ep_mem_req.size;
    lsu_mem_req_wstrb_o = lsu_ep_mem_req.wstrb;
    lsu_mem_req_wdata_o = lsu_ep_mem_req.wdata;

`ifdef MOSAIC_CALIB_MUTANT_N03
    if (lsu_ep_rsp_valid && !lsu_ep_rsp.fault) begin
      lsu_rsp_data_o = {32'd0, lsu_ep_rsp.data[31:0]};
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N10
    if (lsu_ep_mem_req.we) begin
      lsu_mem_req_wstrb_o = {lsu_ep_mem_req.wstrb[6:0], lsu_ep_mem_req.wstrb[7]};
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N11
    if (lsu_ep_mem_req.we) begin
      lsu_mem_req_addr_o = lsu_ep_mem_req.addr ^ 64'h8;
    end
`endif
`ifdef MOSAIC_CALIB_MUTANT_N12
    if (lsu_ep_mem_req.we) begin
      lsu_mem_req_wdata_o = lsu_ep_mem_req.wdata ^ 64'h1;
    end
`endif
  end

  // ==========================================================================
  // Section 6: Floating-Point Unit + Sticky fflags Accumulator (N19)
  // ==========================================================================
  logic [4:0] fpu_res_fflags_raw;
  logic [4:0] fpu_sticky_q;

  mosaic_fpu u_fpu (
      .clk_i            (clk),
      .rst_i            (rst),
      .req_valid_i      (fpu_req_valid_i),
      .req_ready_o      (fpu_req_ready_o),
      .req_op_i         (mosaic_pkg::fp_op_e'(fpu_req_op_i)),
      .req_fmt_i        (fpu_req_fmt_i),
      .req_rm_i         (fpu_req_rm_i),
      .req_iw_i         (1'b0),
      .req_is_i         (1'b0),
      .req_a_i          (fpu_req_a_i),
      .req_b_i          (fpu_req_b_i),
      .req_c_i          (fpu_req_c_i),
      .req_rob_index_i  ({CAL_ROB_IDX_W{1'b0}}),
      .req_rob_gen_i    ({CAL_ROB_GEN_W{1'b0}}),
      .req_uop_index_i  ({CAL_UOP_IDX_W{1'b0}}),
      .flush_i          (1'b0),
      .res_valid_o      (fpu_res_valid_o),
      .res_ready_i      (1'b1),
      .res_data_o       (fpu_res_data_o),
      .res_fflags_o     (fpu_res_fflags_raw),
      .res_rob_index_o  (),
      .res_rob_gen_o    (),
      .res_uop_index_o  (),
      .o_busy           (),
      .o_latency_o      (),
      .o_iter           (),
      .o_accepted_ctr   (),
      .o_completed_ctr  (),
      .o_cancelled_ctr  (),
      .o_killed_res_ctr ()
  );

  always_comb begin
`ifdef MOSAIC_CALIB_MUTANT_N19
    fpu_res_fflags_o = {fpu_res_fflags_raw[4:1], 1'b0}; // drop NX sticky bit
`else
    fpu_res_fflags_o = fpu_res_fflags_raw;
`endif
  end

  always_ff @(posedge clk) begin
    if (rst || fpu_clear_fcsr_i) begin
      fpu_sticky_q <= 5'd0;
    end else if (fpu_res_valid_o) begin
      fpu_sticky_q <= fpu_sticky_q | fpu_res_fflags_o;
    end
  end
  assign fpu_sticky_fflags_o = fpu_sticky_q;

  // ==========================================================================
  // Section 7: Vector VRF + Vec ALU + Vec LSU + Vec Restart (P12, N14..N18)
  // ==========================================================================
  localparam int unsigned VEC_LANES = 8;
  logic [VEC_LANES-1:0]    vrf_rd_valid_f, vrf_rd_gnt_f, vrf_rd_rsp_valid_f;
  logic [VEC_LANES*5-1:0]  vrf_rd_base_f, vrf_wr_base_f;
  logic [VEC_LANES*7-1:0]  vrf_rd_elem_f, vrf_wr_elem_f;
  logic [VEC_LANES*3-1:0]  vrf_rd_sew_f,  vrf_wr_sew_f;
  logic [VEC_LANES*4-1:0]  vrf_rd_lmul_f, vrf_wr_lmul_f;
  logic [VEC_LANES*16-1:0] vrf_rd_tag_f,  vrf_rd_rsp_tag_f;
  logic [VEC_LANES*64-1:0] vrf_rd_rsp_data_f, vrf_wr_data_f;
  logic [VEC_LANES-1:0]    vrf_wr_valid_f, vrf_wr_gnt_f;

  logic        valu_rd_valid, valu_rd_gnt, valu_rd_rsp_valid, valu_wr_valid, valu_wr_gnt;
  logic [4:0]  valu_rd_base,  valu_wr_base;
  logic [6:0]  valu_rd_elem,  valu_wr_elem;
  logic [2:0]  valu_rd_sew,   valu_wr_sew;
  logic [3:0]  valu_rd_lmul,  valu_wr_lmul;
  logic [15:0] valu_rd_tag,   valu_rd_rsp_tag;
  logic [63:0] valu_rd_rsp_data, valu_wr_data;

  logic        vlsu_rd_valid, vlsu_rd_gnt, vlsu_rd_rsp_valid, vlsu_wr_valid, vlsu_wr_gnt;
  logic [4:0]  vlsu_rd_base,  vlsu_wr_base;
  logic [6:0]  vlsu_rd_elem,  vlsu_wr_elem;
  logic [2:0]  vlsu_rd_sew,   vlsu_wr_sew;
  logic [3:0]  vlsu_rd_lmul,  vlsu_wr_lmul;
  logic [15:0] vlsu_rd_tag,   vlsu_rd_rsp_tag;
  logic [63:0] vlsu_rd_rsp_data, vlsu_wr_data;

  logic [4:0]  mux_wr_base;
  logic [6:0]  mux_wr_elem;
  logic [2:0]  mux_wr_sew;
  logic [3:0]  mux_wr_lmul;
  logic [63:0] mux_wr_data;
  logic        mux_wr_valid;

  always_comb begin
    vrf_rd_valid_f = '0;
    vrf_rd_base_f  = '0;
    vrf_rd_elem_f  = '0;
    vrf_rd_sew_f   = '0;
    vrf_rd_lmul_f  = '0;
    vrf_rd_tag_f   = '0;
    vrf_wr_valid_f = '0;
    vrf_wr_base_f  = '0;
    vrf_wr_elem_f  = '0;
    vrf_wr_sew_f   = '0;
    vrf_wr_lmul_f  = '0;
    vrf_wr_data_f  = '0;

    vrf_rd_valid_f[0]  = vrf_host_owner_i ? vrf_host_rd_valid_i : (vlsu_busy_o ? vlsu_rd_valid : valu_rd_valid);
    vrf_rd_base_f[4:0] = vrf_host_owner_i ? vrf_host_rd_base_i  : (vlsu_busy_o ? vlsu_rd_base  : valu_rd_base);
    vrf_rd_elem_f[6:0] = vrf_host_owner_i ? vrf_host_rd_elem_i  : (vlsu_busy_o ? vlsu_rd_elem  : valu_rd_elem);
    vrf_rd_sew_f[2:0]  = vrf_host_owner_i ? vrf_host_rd_sew_i   : (vlsu_busy_o ? vlsu_rd_sew   : valu_rd_sew);
    vrf_rd_lmul_f[3:0] = vrf_host_owner_i ? vrf_host_rd_lmul_i  : (vlsu_busy_o ? vlsu_rd_lmul  : valu_rd_lmul);
    vrf_rd_tag_f[15:0] = vrf_host_owner_i ? 16'd0               : (vlsu_busy_o ? vlsu_rd_tag   : valu_rd_tag);

    mux_wr_valid = vrf_host_owner_i ? vrf_host_wr_valid_i : (vlsu_busy_o ? vlsu_wr_valid : valu_wr_valid);
    mux_wr_base  = vrf_host_owner_i ? vrf_host_wr_base_i  : (vlsu_busy_o ? vlsu_wr_base  : valu_wr_base);
    mux_wr_elem  = vrf_host_owner_i ? vrf_host_wr_elem_i  : (vlsu_busy_o ? vlsu_wr_elem  : valu_wr_elem);
    mux_wr_sew   = vrf_host_owner_i ? vrf_host_wr_sew_i   : (vlsu_busy_o ? vlsu_wr_sew   : valu_wr_sew);
    mux_wr_lmul  = vrf_host_owner_i ? vrf_host_wr_lmul_i  : (vlsu_busy_o ? vlsu_wr_lmul  : valu_wr_lmul);
    mux_wr_data  = vrf_host_owner_i ? vrf_host_wr_data_i  : (vlsu_busy_o ? vlsu_wr_data  : valu_wr_data);

`ifdef MOSAIC_CALIB_MUTANT_N14
    // N14: Corrupt high 64b segment of 128b VRF register on vector execution writeback
    if (!vrf_host_owner_i && ((32'(mux_wr_elem) << mux_wr_sew) >= 32'd64)) begin
      mux_wr_data = 64'd0;
    end
`endif

    vrf_wr_valid_f[0]   = mux_wr_valid;
    vrf_wr_base_f[4:0]  = mux_wr_base;
    vrf_wr_elem_f[6:0]  = mux_wr_elem;
    vrf_wr_sew_f[2:0]   = mux_wr_sew;
    vrf_wr_lmul_f[3:0]  = mux_wr_lmul;
    vrf_wr_data_f[63:0] = mux_wr_data;
  end

  assign vrf_host_rd_gnt_o       = vrf_rd_gnt_f[0];
  assign vrf_host_rd_rsp_valid_o = vrf_rd_rsp_valid_f[0];
  assign vrf_host_rd_rsp_data_o  = vrf_rd_rsp_data_f[63:0];
  assign vrf_host_wr_gnt_o       = vrf_wr_gnt_f[0];

  assign valu_rd_gnt       = vrf_rd_gnt_f[0];
  assign valu_rd_rsp_valid = vrf_rd_rsp_valid_f[0];
  assign valu_rd_rsp_tag   = vrf_rd_rsp_tag_f[15:0];
  assign valu_rd_rsp_data  = vrf_rd_rsp_data_f[63:0];
  assign valu_wr_gnt       = vrf_wr_gnt_f[0];

  assign vlsu_rd_gnt       = vrf_rd_gnt_f[0];
  assign vlsu_rd_rsp_valid = vrf_rd_rsp_valid_f[0];
  assign vlsu_rd_rsp_tag   = vrf_rd_rsp_tag_f[15:0];
  assign vlsu_rd_rsp_data  = vrf_rd_rsp_data_f[63:0];
  assign vlsu_wr_gnt       = vrf_wr_gnt_f[0];

  mosaic_vrf #(
      .VLEN       (128),
      .ELEN       (64),
      .VREGS      (32),
      .BANK_W     (32),
      .BANKS      (32),
      .LANES_MAX  (VEC_LANES),
      .RD_PORTS   (2),
      .WR_PORTS   (1),
      .RD_LATENCY (1)
  ) u_vrf (
      .clk_i             (clk),
      .rst_i             (rst),
      .lane_count_i      (4'd1),
      .plat_i            (2'd0),
      .rd_valid_i        (vrf_rd_valid_f),
      .rd_base_i         (vrf_rd_base_f),
      .rd_elem_i         (vrf_rd_elem_f),
      .rd_sew_i          (vrf_rd_sew_f),
      .rd_lmul_i         (vrf_rd_lmul_f),
      .rd_tag_i          (vrf_rd_tag_f),
      .rd_gnt_o          (vrf_rd_gnt_f),
      .rd_rsp_valid_o    (vrf_rd_rsp_valid_f),
      .rd_rsp_tag_o      (vrf_rd_rsp_tag_f),
      .rd_rsp_data_o     (vrf_rd_rsp_data_f),
      .wr_valid_i        (vrf_wr_valid_f),
      .wr_base_i         (vrf_wr_base_f),
      .wr_elem_i         (vrf_wr_elem_f),
      .wr_sew_i          (vrf_wr_sew_f),
      .wr_lmul_i         (vrf_wr_lmul_f),
      .wr_data_i         (vrf_wr_data_f),
      .wr_gnt_o          (vrf_wr_gnt_f),
      .q_valid_i         (1'b0),
      .q_base_i          (5'd0),
      .q_elem_i          (7'd0),
      .q_sew_i           (3'd0),
      .q_lmul_i          (4'd0),
      .o_q_valid_o       (),
      .o_q_phys_reg_o    (),
      .o_q_row_o         (),
      .o_q_lo_bit_o      (),
      .o_q_hi_bit_o      (),
      .o_q_nbanks_o      (),
      .o_q_bank0_o       (),
      .o_q_bank1_o       (),
      .o_rd_gnt_ctr      (),
      .o_rd_conflict_ctr (),
      .o_rd_bad_ctr      (),
      .o_wr_gnt_ctr      (),
      .o_wr_conflict_ctr (),
      .o_wr_hazard_ctr   (),
      .o_wr_bad_ctr      (),
      .o_busy            (),
      .o_vlen_o          (),
      .o_elen_o          (),
      .o_vregs_o         (),
      .o_banks_o         (),
      .o_bank_w_o        (),
      .o_rows_o          (),
      .o_regs_per_row_o  (),
      .o_lane_max_o      (),
      .o_rd_latency_o    (),
      .o_rd_ports_o      (),
      .o_wr_ports_o      (),
      .o_plat_o          ()
  );

  logic [63:0] eff_vec_vtype;
  logic [6:0]  eff_vec_vstart;
  logic        eff_valu_mask_en;
  always_comb begin
    eff_vec_vtype    = vec_cfg_vtype_i;
    eff_vec_vstart   = vec_cfg_vstart_i;
    eff_valu_mask_en = valu_mask_en_i;
`ifdef MOSAIC_CALIB_MUTANT_N15
    eff_valu_mask_en = 1'b0; // N15: ignore vector mask enable / mask bit
`endif
`ifdef MOSAIC_CALIB_MUTANT_N16
    eff_vec_vstart   = 7'd0; // N16: ignore vstart
`endif
`ifdef MOSAIC_CALIB_MUTANT_N17
    eff_vec_vtype    = vec_cfg_vtype_i | 64'hC0; // N17: force vma=1, vta=1 (overwrite undisturbed)
`endif
  end

  mosaic_vec_alu #(
      .VLEN (128),
      .ELEN (64),
      .NFAM (17)
  ) u_valu (
      .clk_i              (clk),
      .rst_i              (rst),
      .caps_i             (17'h1FFFF),
      .cfg_vtype_i        (eff_vec_vtype),
      .cfg_vl_i           (vec_cfg_vl_i),
      .cfg_vstart_i       (eff_vec_vstart),
      .cfg_vxrm_i         (vec_cfg_vxrm_i),
      .e_valid_i          (1'b0),
      .e_family_i         (5'd0),
      .e_op_i             (4'd0),
      .e_form_i           (2'd0),
      .e_vs2_i            (64'd0),
      .e_vs1_i            (64'd0),
      .e_acc_i            (64'd0),
      .e_mask_i           (1'b1),
      .e_scalar_i         (64'd0),
      .e_index_i          (8'd0),
      .e_pfx_i            (1'b0),
      .e_result_o         (),
      .e_mres_o           (),
      .e_sat_o            (),
      .e_illegal_o        (),
      .e_trap_o           (),
      .e_access_o         (),
      .e_write_o          (),
      .e_rd2_o            (),
      .e_pfx_o            (),
      .exec_valid_i       (valu_exec_valid_i),
      .exec_family_i      (valu_family_i),
      .exec_op_i          (valu_op_i),
      .exec_form_i        (valu_form_i),
      .exec_vd_i          (valu_vd_i),
      .exec_vs1_i         (valu_vs1_i),
      .exec_vs2_i         (valu_vs2_i),
      .exec_scalar_i      (valu_scalar_i),
      .exec_mask_en_i     (eff_valu_mask_en),
      .wv_single_i        (1'b0),
      .wv_elem_i          (8'd0),
      .wv_write_allowed_i (1'b1),
      .wv_read_done_o     (),
      .wv_comp_valid_o    (),
      .wv_comp_index_o    (),
      .wv_comp_data_o     (),
      .wv_comp_ready_i    (1'b1),
      .exec_busy_o        (valu_busy_o),
      .exec_done_o        (valu_done_o),
      .exec_illegal_o     (valu_illegal_o),
      .exec_trap_o        (),
      .exec_trap_elem_o   (),
      .exec_sat_o         (),
      .exec_elems_o       (),
      .exec_cur_o         (),
      .exec_acc_o         (),
      .exec_trace_valid_o (),
      .exec_trace_elem_o  (),
      .exec_src_rd_ctr_o  (valu_src_rd_ctr_o),
      .vrf_rd_valid_o     (valu_rd_valid),
      .vrf_rd_base_o      (valu_rd_base),
      .vrf_rd_elem_o      (valu_rd_elem),
      .vrf_rd_sew_o       (valu_rd_sew),
      .vrf_rd_lmul_o      (valu_rd_lmul),
      .vrf_rd_tag_o       (valu_rd_tag),
      .vrf_rd_gnt_i       (valu_rd_gnt),
      .vrf_rd_rsp_valid_i (valu_rd_rsp_valid),
      .vrf_rd_rsp_tag_i   (valu_rd_rsp_tag),
      .vrf_rd_rsp_data_i  (valu_rd_rsp_data),
      .vrf_wr_valid_o     (valu_wr_valid),
      .vrf_wr_base_o      (valu_wr_base),
      .vrf_wr_elem_o      (valu_wr_elem),
      .vrf_wr_sew_o       (valu_wr_sew),
      .vrf_wr_lmul_o      (valu_wr_lmul),
      .vrf_wr_data_o      (valu_wr_data),
      .vrf_wr_gnt_i       (valu_wr_gnt)
  );

  logic        vlsu_illegal_w, vlsu_stopped_w, vrst_stop_w;
  logic [6:0]  vlsu_stop_elem_w;
  logic [3:0]  vlsu_trap_code_w;
  logic [7:0]  vlsu_elems_w;
  logic        vrst_elem_done_valid, vrst_fault_valid, vdesc_valid;
  logic [6:0]  vrst_elem_done_index, vrst_fault_elem;
  logic [3:0]  vrst_fault_code;
  logic [127:0] vdesc_bitmap;
  logic [7:0]  vdesc_prefix;

  mosaic_vec_lsu #(
      .VLEN (128),
      .ELEN (64),
      .NLSM (8)
  ) u_vlsu (
      .clk_i                (clk),
      .rst_i                (rst),
      .caps_i               (8'hFF),
      .cfg_vtype_i          (eff_vec_vtype),
      .cfg_vl_i             (vec_cfg_vl_i),
      .cfg_vstart_i         (eff_vec_vstart),
      .exec_valid_i         (vlsu_exec_valid_i),
      .exec_mode_i          (vlsu_mode_i),
      .exec_we_i            (vlsu_we_i),
      .exec_ordered_i       (1'b0),
      .exec_nf_i            (4'd1),
      .exec_vd_i            (vlsu_vd_i),
      .exec_data_i          (vlsu_data_i),
      .exec_index_i         (5'd0),
      .exec_idx_sew_i       (3'd3),
      .exec_eew_i           (vlsu_eew_i),
      .exec_base_i          (vlsu_base_i),
      .exec_stride_i        (vlsu_stride_i),
      .exec_mask_en_i       (vlsu_mask_en_i),
      .exec_coalesce_i      (1'b0),
      .exec_atomic_i        (1'b0),
      .busy_o               (vlsu_busy_o),
      .done_o               (vlsu_done_o),
      .illegal_o            (vlsu_illegal_w),
      .trap_o               (vlsu_trap_o),
      .trap_elem_o          (vlsu_trap_elem_o),
      .trap_code_o          (vlsu_trap_code_w),
      .stop_i               (vrst_stop_w),
      .stopped_o            (vlsu_stopped_w),
      .stop_elem_o          (vlsu_stop_elem_w),
      .elems_o              (vlsu_elems_w),
      .req_ctr_o            (),
      .merge_ctr_o          (),
      .vrf_rd_valid_o       (vlsu_rd_valid),
      .vrf_rd_base_o        (vlsu_rd_base),
      .vrf_rd_elem_o        (vlsu_rd_elem),
      .vrf_rd_sew_o         (vlsu_rd_sew),
      .vrf_rd_lmul_o        (vlsu_rd_lmul),
      .vrf_rd_tag_o         (vlsu_rd_tag),
      .vrf_rd_gnt_i         (vlsu_rd_gnt),
      .vrf_rd_rsp_valid_i   (vlsu_rd_rsp_valid),
      .vrf_rd_rsp_tag_i     (vlsu_rd_rsp_tag),
      .vrf_rd_rsp_data_i    (vlsu_rd_rsp_data),
      .vrf_wr_valid_o       (vlsu_wr_valid),
      .vrf_wr_base_o        (vlsu_wr_base),
      .vrf_wr_elem_o        (vlsu_wr_elem),
      .vrf_wr_sew_o         (vlsu_wr_sew),
      .vrf_wr_lmul_o        (vlsu_wr_lmul),
      .vrf_wr_data_o        (vlsu_wr_data),
      .vrf_wr_gnt_i         (vlsu_wr_gnt),
      .mem_req_valid_o      (vlsu_mem_req_valid_o),
      .mem_req_ready_i      (vlsu_mem_req_ready_i),
      .mem_req_elem_o       (vlsu_mem_req_elem_o),
      .mem_req_field_o      (),
      .mem_req_addr_o       (vlsu_mem_req_addr_o),
      .mem_req_wmask_o      (vlsu_mem_req_wmask_o),
      .mem_req_wdata_o      (vlsu_mem_req_wdata_o),
      .mem_req_we_o         (vlsu_mem_req_we_o),
      .mem_req_size_o       (),
      .mem_req_ordered_o    (),
      .mem_rsp_valid_i      (vlsu_mem_rsp_valid_i),
      .mem_rsp_elem_i       (vlsu_mem_rsp_elem_i),
      .mem_rsp_field_i      (4'd0),
      .mem_rsp_fault_i      (vlsu_mem_rsp_fault_i),
      .mem_rsp_fault_code_i (vlsu_mem_rsp_fault_code_i),
      .mem_rsp_rdata_i      (vlsu_mem_rsp_rdata_i)
  );

  mosaic_vec_desc u_vdesc (
      .clk_i                (clk),
      .rst_i                (rst),
      .vtype_i              (eff_vec_vtype),
      .op_class_i           (5'd13),
      .vd_i                 (vlsu_vd_i),
      .vs1_i                (5'd0),
      .vs2_i                (5'd0),
      .vs3_i                (5'd0),
      .mask_en_i            (vlsu_mask_en_i),
      .src1_scalar_i        (1'b1),
      .src2_wide_i          (1'b0),
      .memory_eew_i         (vlsu_eew_i),
      .lane_count_i         (4'd1),
      .alloc_valid_i        (vlsu_exec_valid_i),
      .alloc_ready_o        (),
      .alloc_vtype_i        (eff_vec_vtype),
      .alloc_vl_i           (vec_cfg_vl_i),
      .alloc_vstart_i       (eff_vec_vstart),
      .alloc_vd_i           (vlsu_vd_i),
      .alloc_mask_ver_i     (4'd0),
      .alloc_rob_index_i    ({CAL_ROB_IDX_W{1'b0}}),
      .alloc_rob_gen_i      ({CAL_ROB_GEN_W{1'b0}}),
      .alloc_uop_index_i    ({CAL_UOP_IDX_W{1'b0}}),
      .elem_done_valid_i    (vrst_elem_done_valid),
      .elem_done_index_i    (vrst_elem_done_index),
      .fault_valid_i        (vrst_fault_valid),
      .fault_elem_i         (vrst_fault_elem),
      .fault_code_i         (vrst_fault_code),
      .fault_clear_i        (1'b0),
      .release_i            (vdesc_release_i),
      .o_vtype_legal_o      (),
      .o_cfg_legal_o        (),
      .o_illegal_o          (),
      .o_reason_o           (),
      .o_sew_log2_o         (),
      .o_lmul_exp_o         (),
      .o_emul_src_exp_o     (),
      .o_emul_dst_exp_o     (),
      .o_elem_count_o       (),
      .o_vlen_o             (),
      .o_vlenb_o            (),
      .o_lane_count_o       (),
      .o_class_count_o      (),
      .o_valid_o            (vdesc_valid),
      .o_macro_rob_index_o  (),
      .o_macro_rob_gen_o    (),
      .o_macro_uop_index_o  (),
      .o_vtype_o            (),
      .o_vl_o               (),
      .o_vstart_o           (),
      .o_vd_o               (),
      .o_mask_ver_o         (),
      .o_elem_bitmap_o      (vdesc_bitmap),
      .o_prefix_o           (vdesc_prefix),
      .o_elems_done_ctr_o   (),
      .o_fault_valid_o      (),
      .o_fault_elem_o       (),
      .o_fault_code_o       (),
      .o_accepting_elems_o  (),
      .o_rob_entries_used_o (),
      .o_alloc_ctr_o        (),
      .o_release_ctr_o      ()
  );

  logic [7:0] vrst_vl_new_raw;
  logic [6:0] vrst_vstart_raw;

  mosaic_vec_restart #(
      .VLEN (128),
      .ELEN (64)
  ) u_vrst (
      .clk_i               (clk),
      .rst_i               (rst),
      .exec_valid_i        (vlsu_exec_valid_i),
      .exec_mode_i         (vlsu_mode_i),
      .exec_we_i           (vlsu_we_i),
      .exec_fof_i          (vlsu_fof_i),
      .exec_nf_i           (4'd1),
      .cfg_vtype_i         (eff_vec_vtype),
      .cfg_vl_i            (vec_cfg_vl_i),
      .cfg_vstart_i        (eff_vec_vstart),
      .lsu_busy_i          (vlsu_busy_o),
      .lsu_done_i          (vlsu_done_o),
      .lsu_illegal_i       (vlsu_illegal_w),
      .lsu_trap_i          (vlsu_trap_o),
      .lsu_trap_elem_i     (vlsu_trap_elem_o),
      .lsu_trap_code_i     (vlsu_trap_code_w),
      .lsu_stopped_i       (vlsu_stopped_w),
      .lsu_stop_elem_i     (vlsu_stop_elem_w),
      .lsu_elems_i         (vlsu_elems_w),
      .intr_i              (1'b0),
      .stop_o              (vrst_stop_w),
      .elem_done_valid_o   (vrst_elem_done_valid),
      .elem_done_index_o   (vrst_elem_done_index),
      .fault_valid_o       (vrst_fault_valid),
      .fault_elem_o        (vrst_fault_elem),
      .fault_code_o        (vrst_fault_code),
      .desc_valid_i        (vdesc_valid),
      .desc_bitmap_i       (vdesc_bitmap),
      .desc_prefix_i       (vdesc_prefix),
      .o_busy_o            (),
      .o_resolved_o        (vrst_resolved_o),
      .o_illegal_o         (),
      .o_trap_o            (vrst_trap_o),
      .o_vstart_o          (vrst_vstart_raw),
      .o_trap_code_o       (),
      .o_vl_write_o        (vrst_vl_write_o),
      .o_vl_new_o          (vrst_vl_new_raw),
      .o_fof_trim_o        (vrst_fof_trim_o),
      .o_complete_o        (vrst_complete_o),
      .o_retire_ok_o       (vrst_retire_ok_o),
      .o_restart_ready_o   (),
      .o_restart_vstart_o  (vrst_restart_vstart_o),
      .o_elems_committed_o (vrst_elems_committed_o),
      .o_prefix_agree_o    ()
  );

  always_comb begin
    vrst_vstart_o = vrst_vstart_raw;
    vrst_vl_new_o = vrst_vl_new_raw;
`ifdef MOSAIC_CALIB_MUTANT_N16
    vrst_vstart_o = 7'd0;
`endif
`ifdef MOSAIC_CALIB_MUTANT_N18
    vrst_vl_new_o = vrst_vl_new_raw + 8'd1;
`endif
  end

endmodule : mosaic_calibration_tb
/* verilator lint_on UNSIGNED */
/* verilator lint_on WIDTHTRUNC */
/* verilator lint_on PINCONNECTEMPTY */
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

`resetall
`default_nettype wire
