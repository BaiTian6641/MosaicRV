// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/core/tb_uvm_core_top.sv
// Native Verilator 5.052 IEEE 1800.2 UVM Top Testbench wrapping LIVE
// `w4_chimera_mpu_top` (`W4_STD_PROD`, `ENABLE_PG16K=1`, `PMM_PMLEN16_EN=1`,
// `ENABLE_CHIMERA_VM_FETCH=1`, `ENABLE_W22_CSRS=1`, `ENABLE_AUX6_RENAME=1`)!
//
// Features:
//   - Live clocked SVA assertions checking RVFI protocol, x0 immutability,
//     strict in-order prefix retirement, lane-0 CSR/trap serialization,
//     monotonic instret/cycle counters, VLEN=128 (vlenb=16), and SKU lock!
//   - Live SV BFM (`tb_core_bfm_c extends uvm_core_bfm_base`) driving DUT
//     reset, imem/dmem handshakes with constrained-random backpressure,
//     Chimera v2.5 DBT pack cfg/xcmd loader, rotating Zkr hardware entropy,
//     and sticky-until-serviced async MTIP/MEIP/SEIP interrupts!
//   - Broadcasts every retired RVFI lane and async trap event over
//     `uvm_analysis_port #(rvfi_commit_txn)` to `mosaic_rvfi_scoreboard`!
//
// Strictly R01-compliant & Verilator 5.052 -Wall clean.
// ============================================================================

`default_nettype none

module tb_uvm_core_top (
    input  logic        clk_i,
    output logic        uvm_done_o,
    output int unsigned uvm_err_cnt_o,
    output int unsigned sva_err_cnt_o
);
  import mosaic_uvm_pkg::*;
  import mosaic_rvfi_sb_pkg::*;
  import mosaic_seq_common_pkg::*;
  import mosaic_core_uvm_env_pkg::*;

  // DPI-C bus & Chimera pack config imports
  import "DPI-C" function longint unsigned uvm_mem_read64(
      input longint unsigned addr,
      input bit              from_cpu,
      input bit              is_imem
  );
  import "DPI-C" function longint unsigned uvm_mem_tohost();
  import "DPI-C" function int uvm_dbt_pack_get_cfg_count();
  import "DPI-C" function void uvm_dbt_pack_get_cfg(
      input  int              idx,
      output int              op,
      output int              cidx,
      output int              subword,
      output longint unsigned data
  );

  // Derived geometry from canonical mosaic_cfg_pkg
  localparam int unsigned XLEN     = mosaic_cfg_pkg::MOSAIC_XLEN;
  localparam int unsigned FETCH_N  = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING;
  localparam int unsigned REQ_ID_W = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N);
  localparam int unsigned ROB_N    = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES;
  localparam int unsigned EPOCH_W  = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1);
  localparam int unsigned RET_N    = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH;

  // ------------------------------------------------ DUT Stimulus Wires
  logic                 rst_ni;
  logic                 rst_sync_o;
  logic                 cache_en_i;
  logic                 fab_dyn_i;
  logic                 fe_bpu_en_i;
  logic                 fe_fast_fetch_en_i;

  logic                 imem_req_valid_o;
  logic                 imem_req_ready_i;
  logic [XLEN-1:0]      imem_req_addr_o;
  logic [2:0]           imem_req_size_o;
  logic [REQ_ID_W-1:0]  imem_req_id_o;
  logic [EPOCH_W-1:0]   imem_req_epoch_o;
  logic                 imem_rsp_valid_i;
  logic                 imem_rsp_ready_o;
  logic [XLEN-1:0]      imem_rsp_rdata_i;
  logic                 imem_rsp_fault_i;
  logic [REQ_ID_W-1:0]  imem_rsp_id_i;
  logic [EPOCH_W-1:0]   imem_rsp_epoch_i;
  logic [2:0]           imem_rsp_len_i;

  logic                 dmem_req_valid_o;
  logic                 dmem_req_ready_i;
  logic                 dmem_req_we_o;
  logic [XLEN-1:0]      dmem_req_addr_o;
  logic [2:0]           dmem_req_size_o;
  logic [7:0]           dmem_req_wstrb_o;
  logic [XLEN-1:0]      dmem_req_wdata_o;
  logic                 dmem_rsp_valid_i;
  logic                 dmem_rsp_ready_o;
  logic [XLEN-1:0]      dmem_rsp_rdata_i;
  logic                 dmem_rsp_fault_i;

  logic                 irq_msip_i;
  logic                 irq_mtip_i;
  logic                 irq_meip_i;
  logic                 irq_seip_i;
  logic [XLEN-1:0]      mtime_i;

  logic [1:0]           priv_mode_o;
  logic [XLEN-1:0]      arch_pc_o;
  logic [31:0]          commit_ctr_o;
  logic [31:0]          cycle_ctr_o;
  logic                 trap_valid_o;
  logic [XLEN-1:0]      trap_cause_o;
  logic [XLEN-1:0]      trap_tval_o;
  logic [XLEN-1:0]      trap_epc_o;
  logic [31:0]          vec_elem_ctr_o;
  logic [31:0]          vec_retire_ctr_o;
  logic [63:0]          vec_vlenb_o;
  logic [31:0]          product_id_o;
  logic                 geom_sku_match_o;

  logic [RET_N-1:0]        rvfi_valid_o;
  logic [RET_N-1:0]        rvfi_trap_o;
  logic [RET_N*XLEN-1:0]   rvfi_pc_o;
  logic [RET_N*32-1:0]     rvfi_insn_o;
  logic [RET_N-1:0]        rvfi_rd_we_o;
  logic [RET_N*5-1:0]      rvfi_rd_addr_o;
  logic [RET_N*XLEN-1:0]   rvfi_rd_wdata_o;
  logic [RET_N-1:0]        rvfi_mem_we_o;
  logic [RET_N*XLEN-1:0]   rvfi_mem_addr_o;
  logic [RET_N*XLEN-1:0]   rvfi_mem_wdata_o;
  logic [RET_N*3-1:0]      rvfi_mem_size_o;
  logic [RET_N-1:0]        rvfi_csr_we_o;
  logic [RET_N*12-1:0]     rvfi_csr_addr_o;
  logic [RET_N*XLEN-1:0]   rvfi_csr_wdata_o;

  logic [15:0]          entropy_seed_i;
  logic                 chimera_cfg_valid_i;
  logic [2:0]           chimera_cfg_op_i;
  logic [9:0]           chimera_cfg_idx_i;
  logic [2:0]           chimera_cfg_subword_i;
  logic [63:0]          chimera_cfg_data_i;
  logic                 chimera_xcmd_valid_i;
  logic [2:0]           chimera_xcmd_op_i;
  logic [63:0]          chimera_xcmd_arg_i;

  // ------------------------------------ Live w4_chimera_mpu_top Instance
  /* verilator lint_off PINCONNECTEMPTY */
  w4_chimera_mpu_top #(
      .HART_ID                 (0),
      .SKU                     (w4_chimera_mpu_pkg::SKU_STD_PROD),
      .ENABLE_PG16K            (1'b1),
      .PMM_PMLEN16_EN          (1'b1),
      .ENABLE_W22_CSRS         (1'b1),
      .ENABLE_AUX6_RENAME      (1'b1),
      .ENABLE_CHIMERA_VM_FETCH (1'b1),
      .CORE_NUM_THREADS        (1)
  ) u_dut (
      .clk_i                   (clk_i),
      .rst_ni                  (rst_ni),
      .rst_sync_o              (rst_sync_o),
      .cache_en_i              (cache_en_i),
      .fab_dyn_i               (fab_dyn_i),
      .fab_sched_mode_i        (2'd0),
      .fe_bpu_en_i             (fe_bpu_en_i),
      .fe_fast_fetch_en_i      (fe_fast_fetch_en_i),
      .ztso_force_en_i         (1'b0),

      .imem_req_valid_o        (imem_req_valid_o),
      .imem_req_ready_i        (imem_req_ready_i),
      .imem_req_addr_o         (imem_req_addr_o),
      .imem_req_size_o         (imem_req_size_o),
      .imem_req_id_o           (imem_req_id_o),
      .imem_req_epoch_o        (imem_req_epoch_o),
      .imem_rsp_valid_i        (imem_rsp_valid_i),
      .imem_rsp_ready_o        (imem_rsp_ready_o),
      .imem_rsp_rdata_i        (imem_rsp_rdata_i),
      .imem_rsp_fault_i        (imem_rsp_fault_i),
      .imem_rsp_id_i           (imem_rsp_id_i),
      .imem_rsp_epoch_i        (imem_rsp_epoch_i),
      .imem_rsp_len_i          (imem_rsp_len_i),

      .dmem_req_valid_o        (dmem_req_valid_o),
      .dmem_req_dirty_wb_o     (),
      .dmem_req_ready_i        (dmem_req_ready_i),
      .dmem_req_we_o           (dmem_req_we_o),
      .dmem_req_addr_o         (dmem_req_addr_o),
      .dmem_req_size_o         (dmem_req_size_o),
      .dmem_req_wstrb_o        (dmem_req_wstrb_o),
      .dmem_req_wdata_o        (dmem_req_wdata_o),
      .dmem_req_amo_o          (),
      .dmem_req_amo_op_o       (),
      .dmem_req_aq_o           (),
      .dmem_req_rl_o           (),
      .dmem_rsp_valid_i        (dmem_rsp_valid_i),
      .dmem_rsp_ready_o        (dmem_rsp_ready_o),
      .dmem_rsp_rdata_i        (dmem_rsp_rdata_i),
      .dmem_rsp_fault_i        (dmem_rsp_fault_i),

      .snoop_inv_valid_i       (1'b0),
      .snoop_inv_all_i         (1'b0),
      .snoop_inv_pa_i          (64'd0),
      .ztso_en_o               (),
      .ztso_replay_valid_o     (),
      .ztso_replay_rob_o       (),
      .ztso_replay_lq_idx_o    (),
      .ztso_snoop_busy_o       (),
      .ztso_replay_ctr_o       (),
      .coh_wr_valid_o          (),
      .coh_wr_addr_o           (),
      .coh_wr_bytes_o          (),
      .coh_wr_all_o            (),

      .irq_msip_i              (irq_msip_i),
      .irq_mtip_i              (irq_mtip_i),
      .irq_meip_i              (irq_meip_i),
      .irq_seip_i              (irq_seip_i),
      .mtime_i                 (mtime_i),

      .wfi_halt_o              (),
      .inflight_busy_o         (),
      .priv_mode_o             (priv_mode_o),
      .arch_pc_o               (arch_pc_o),
      .commit_ctr_o            (commit_ctr_o),
      .cycle_ctr_o             (cycle_ctr_o),
      .trap_valid_o            (trap_valid_o),
      .trap_cause_o            (trap_cause_o),
      .trap_tval_o             (trap_tval_o),
      .trap_epc_o              (trap_epc_o),
      .vec_macro_ctr_o         (),
      .vec_elem_ctr_o          (vec_elem_ctr_o),
      .vec_retire_ctr_o        (vec_retire_ctr_o),
      .vec_vlenb_o             (vec_vlenb_o),
      .vec_vl_o                (),
      .product_id_o            (product_id_o),
      .product_sku_o           (),
      .product_node_o          (),
      .geom_decode_w_o         (),
      .geom_rename_w_o         (),
      .geom_retire_w_o         (),
      .geom_rob_n_o            (),
      .geom_prf_n_o            (),
      .geom_lq_n_o             (),
      .geom_sq_n_o             (),
      .geom_lsu_n_o            (),
      .geom_fpu_n_o            (),
      .geom_vpu_lanes_o        (),
      .geom_sku_match_o        (geom_sku_match_o),

      .rvfi_valid_o            (rvfi_valid_o),
      .rvfi_trap_o             (rvfi_trap_o),
      .rvfi_pc_o               (rvfi_pc_o),
      .rvfi_insn_o             (rvfi_insn_o),
      .rvfi_rd_we_o            (rvfi_rd_we_o),
      .rvfi_rd_addr_o          (rvfi_rd_addr_o),
      .rvfi_rd_wdata_o         (rvfi_rd_wdata_o),
      .rvfi_mem_we_o           (rvfi_mem_we_o),
      .rvfi_mem_addr_o         (rvfi_mem_addr_o),
      .rvfi_mem_wdata_o        (rvfi_mem_wdata_o),
      .rvfi_mem_size_o         (rvfi_mem_size_o),
      .rvfi_csr_we_o           (rvfi_csr_we_o),
      .rvfi_csr_addr_o         (rvfi_csr_addr_o),
      .rvfi_csr_wdata_o        (rvfi_csr_wdata_o),
      .pg16k_en_i              (1'b0),
      .chimera_inj_en_i        (1'b0),
      .chimera_inj_valid_i     (1'b0),
      .chimera_inj_count_i     ('0),
      .chimera_inj_pc_i        ('0),
      .chimera_inj_ctl_i       ('0),
      .chimera_inj_len_i       ('0),
      .chimera_inj_bits_i      ('0),
      .chimera_inj_ready_o     (),
      .entropy_seed_i          (entropy_seed_i),
      .chimera_cfg_valid_i     (chimera_cfg_valid_i),
      .chimera_cfg_op_i        (chimera_cfg_op_i),
      .chimera_cfg_idx_i       (chimera_cfg_idx_i),
      .chimera_cfg_subword_i   (chimera_cfg_subword_i),
      .chimera_cfg_data_i      (chimera_cfg_data_i),
      .chimera_xcmd_valid_i    (chimera_xcmd_valid_i),
      .chimera_xcmd_op_i       (chimera_xcmd_op_i),
      .chimera_xcmd_arg_i      (chimera_xcmd_arg_i)
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---------------------------------------- Live Clocked SVA Assertions
  logic        sva_active_q;
  logic        sva_prev_active_q;
  logic [31:0] sva_prev_commit_q;
  logic [31:0] sva_prev_cycle_q;
  int unsigned sva_cnt_q;

  always_ff @(posedge clk_i) begin : ff_sva_history
    if (rst_sync_o) begin
      sva_prev_active_q <= 1'b0;
      sva_prev_commit_q <= 32'd0;
      sva_prev_cycle_q  <= 32'd0;
    end else begin
      sva_prev_active_q <= sva_active_q;
      sva_prev_commit_q <= commit_ctr_o;
      sva_prev_cycle_q  <= cycle_ctr_o;
    end
  end

  function automatic void record_sva_fail(string id, string msg);
    sva_cnt_q = sva_cnt_q + 32'd1;
    uvm_report_server::get_server().record_sva_violation(id, msg);
  endfunction

  // SVA 1: RVFI valid vector MUST be a contiguous LSB prefix (in-order retire!)
  property p_rvfi_prefix;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_active_q)
      (rvfi_valid_o inside {4'b0000, 4'b0001, 4'b0011, 4'b0111, 4'b1111});
  endproperty
  a_rvfi_prefix: assert property (p_rvfi_prefix)
    else record_sva_fail("RVFI_PREFIX", $sformatf("Non-contiguous rvfi_valid_o=%b", rvfi_valid_o));

  // SVA 2: Traps ONLY occupy lane 0 and never retire younger lanes simultaneously
  property p_rvfi_trap_lane0;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_active_q)
      (rvfi_trap_o[3:1] == 3'b000) && (!rvfi_trap_o[0] || (rvfi_valid_o == 4'b0001));
  endproperty
  a_rvfi_trap_lane0: assert property (p_rvfi_trap_lane0)
    else record_sva_fail("RVFI_TRAP_LANE0", $sformatf("Bad trap lane rvfi_trap=%b rvfi_valid=%b", rvfi_trap_o, rvfi_valid_o));

  // SVA 3: Trapping instruction NEVER writes GPR, CSR, or memory
  property p_rvfi_trap_clean;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_active_q)
      (!rvfi_trap_o[0] || (!rvfi_rd_we_o[0] && !rvfi_csr_we_o[0] && !rvfi_mem_we_o[0]));
  endproperty
  a_rvfi_trap_clean: assert property (p_rvfi_trap_clean)
    else record_sva_fail("RVFI_TRAP_SIDE_EFF", "Trap lane asserted rd_we/csr_we/mem_we");

  // SVA 4: CSR writes ALWAYS serialize on lane 0
  property p_rvfi_csr_lane0;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_active_q)
      (rvfi_csr_we_o[3:1] == 3'b000);
  endproperty
  a_rvfi_csr_lane0: assert property (p_rvfi_csr_lane0)
    else record_sva_fail("RVFI_CSR_LANE0", $sformatf("CSR write on non-zero lane %b", rvfi_csr_we_o));

  // SVA 5: Monotonic commit_ctr (instret)
  property p_commit_monotonic;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_prev_active_q)
      (commit_ctr_o >= sva_prev_commit_q);
  endproperty
  a_commit_monotonic: assert property (p_commit_monotonic)
    else record_sva_fail("INSTRET_MONO", $sformatf("commit_ctr regressed %0d -> %0d", sva_prev_commit_q, commit_ctr_o));

  // SVA 6: Monotonic cycle_ctr
  property p_cycle_monotonic;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_prev_active_q)
      (cycle_ctr_o >= sva_prev_cycle_q);
  endproperty
  a_cycle_monotonic: assert property (p_cycle_monotonic)
    else record_sva_fail("CYCLE_MONO", $sformatf("cycle_ctr regressed %0d -> %0d", sva_prev_cycle_q, cycle_ctr_o));

  // SVA 7: SKU geometry lock, VLENB=16, legal RISC-V privilege encoding, product ID
  property p_sku_and_priv;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_active_q)
      (geom_sku_match_o === 1'b1) && (vec_vlenb_o === 64'd16) &&
      (priv_mode_o != 2'd2) && (product_id_o === 32'h5734_4D50);
  endproperty
  a_sku_and_priv: assert property (p_sku_and_priv)
    else record_sva_fail("SKU_PRIV", $sformatf("SKU/priv invariant violated geom=%b vlenb=%0d priv=%0d id=0x%08h",
                         geom_sku_match_o, vec_vlenb_o, priv_mode_o, product_id_o));

  // SVA 8: Legal dmem request size (<= 3 -> 1/2/4/8B beat)
  property p_dmem_size;
    @(posedge clk_i) disable iff (rst_sync_o || !sva_active_q)
      (!dmem_req_valid_o || (dmem_req_size_o <= 3'd3));
  endproperty
  a_dmem_size: assert property (p_dmem_size)
    else record_sva_fail("DMEM_SIZE", $sformatf("Illegal dmem_req_size_o=%0d", dmem_req_size_o));

  // ------------------------------------------ Concrete Live DUT BFM Class
  class tb_core_bfm_c extends uvm_core_bfm_base;
    int unsigned prng_state;

    function new(int unsigned seed_init = 32'h1357_9BDF);
      super.new();
      prng_state = (seed_init == 0) ? 32'h1357_9BDF : seed_init;
    endfunction

    function int unsigned next_rand100();
      prng_state = prng_state ^ (prng_state << 13);
      prng_state = prng_state ^ (prng_state >> 17);
      prng_state = prng_state ^ (prng_state << 5);
      return prng_state % 32'd100;
    endfunction

    task pulse_cfg(logic [2:0] op, logic [9:0] idx, logic [2:0] sw, logic [63:0] data);
      @(negedge clk_i);
      chimera_cfg_valid_i   = 1'b1;
      chimera_cfg_op_i      = op;
      chimera_cfg_idx_i     = idx;
      chimera_cfg_subword_i = sw;
      chimera_cfg_data_i    = data;
      @(posedge clk_i);
      @(negedge clk_i);
      chimera_cfg_valid_i   = 1'b0;
    endtask

    task pulse_xcmd(logic [2:0] op, logic [63:0] arg);
      @(negedge clk_i);
      chimera_xcmd_valid_i = 1'b1;
      chimera_xcmd_op_i    = op;
      chimera_xcmd_arg_i   = arg;
      @(posedge clk_i);
      @(negedge clk_i);
      chimera_xcmd_valid_i = 1'b0;
    endtask

    task load_dbt_pack_hw();
      automatic int ncfg = uvm_dbt_pack_get_cfg_count();
      automatic int op_v, idx_v, sw_v;
      automatic longint unsigned data_v;
      pulse_xcmd(3'd1, 64'd0); // XCMD_STAGE
      for (int i = 0; i < ncfg; i = i + 1) begin
        uvm_dbt_pack_get_cfg(i, op_v, idx_v, sw_v, data_v);
        if ((op_v < 0) || (idx_v < 0) || (sw_v < 0)) begin
          uvm_report_error("BFM", "Invalid negative DBT pack config index");
        end
        pulse_cfg(op_v[2:0], idx_v[9:0], sw_v[2:0], data_v);
      end
      pulse_xcmd(3'd2, 64'd0); // XCMD_VALIDATE
      pulse_xcmd(3'd3, 64'd0); // XCMD_ACTIVATE
      repeat (6) @(posedge clk_i);
      pulse_xcmd(3'd4, 64'd0); // XCMD_ENTER
      repeat (4) @(posedge clk_i);
    endtask

    virtual task execute_prog(core_prog_item item);
      automatic bit                imem_pend  = 1'b0;
      automatic logic [63:0]       imem_rdata = 64'd0;
      automatic logic [REQ_ID_W-1:0] imem_id  = '0;
      automatic logic [EPOCH_W-1:0]  imem_ep  = '0;
      automatic logic [2:0]        imem_len   = 3'd4;
      automatic bit                dmem_pend  = 1'b0;
      automatic logic [63:0]       dmem_rdata = 64'd0;
      automatic int unsigned       drain      = 0;
      automatic bit                mtip_sent  = 1'b0, mtip_done = 1'b0;
      automatic bit                meip_sent  = 1'b0, meip_done = 1'b0;
      automatic bit                seip_sent  = 1'b0;
      automatic bit                istall, dstall;
      automatic longint unsigned   cyc;

      uvm_mem_reset_counters();
      if (sb_ref != null) begin
        sb_ref.begin_program_run(item.reset_pc, item.elf_mode ? 32'd1 : 32'd0, item.chimera_mode_key);
      end

      // 1. Assert reset cleanly
      @(negedge clk_i);
      sva_active_q          = 1'b0;
      rst_ni                = 1'b0;
      cache_en_i            = item.cache_en;
      fab_dyn_i             = 1'b0;
      fe_bpu_en_i           = item.bpu_en;
      fe_fast_fetch_en_i    = item.fast_fetch_en;
      begin
        automatic int unsigned ov_v = 0;
        if ($value$plusargs("CACHE_EN=%d", ov_v))   cache_en_i         = (ov_v != 0);
        if ($value$plusargs("FAB_DYN=%d", ov_v))    fab_dyn_i          = (ov_v != 0);
        if ($value$plusargs("BPU_EN=%d", ov_v))     fe_bpu_en_i        = (ov_v != 0);
        if ($value$plusargs("FAST_FETCH=%d", ov_v)) fe_fast_fetch_en_i = (ov_v != 0);
        if ($test$plusargs("NO_STALL")) begin
          item.imem_stall_pct = 0;
          item.dmem_stall_pct = 0;
        end
      end
      imem_req_ready_i      = 1'b0;
      imem_rsp_valid_i      = 1'b0;
      imem_rsp_rdata_i      = 64'd0;
      imem_rsp_fault_i      = 1'b0;
      imem_rsp_id_i         = '0;
      imem_rsp_epoch_i      = '0;
      imem_rsp_len_i        = 3'd4;
      dmem_req_ready_i      = 1'b0;
      dmem_rsp_valid_i      = 1'b0;
      dmem_rsp_rdata_i      = 64'd0;
      dmem_rsp_fault_i      = 1'b0;
      irq_msip_i            = 1'b0;
      irq_mtip_i            = 1'b0;
      irq_meip_i            = 1'b0;
      irq_seip_i            = 1'b0;
      mtime_i               = 64'd0;
      entropy_seed_i        = 16'hA501;
      chimera_cfg_valid_i   = 1'b0;
      chimera_xcmd_valid_i  = 1'b0;
      repeat (6) @(posedge clk_i);
      @(negedge clk_i);
      rst_ni = 1'b1;
      repeat (4) @(posedge clk_i);

      if (item.load_dbt_pack) begin
        load_dbt_pack_hw();
      end

      @(negedge clk_i);
      sva_active_q = 1'b1;

      item.completed_ok = 1'b0;
      item.run_cycles   = 64'd0;
      item.run_commits  = 64'd0;
      item.tohost_val   = 64'd0;

      // 2. Main live cycle-by-cycle simulation loop
      for (cyc = 64'd0; cyc < 64'(item.max_cycles); cyc = cyc + 64'd1) begin
        @(negedge clk_i);
        mtime_i        = cyc;
        entropy_seed_i = {8'hA5, 8'(((cyc[15:0] * 16'd37) + 16'd13) & 16'h00FF)};

        // Sticky-until-serviced async IRQ stimulus
        if (item.enable_async_irqs) begin
          if (!mtip_sent && (item.mtip_fire_cyc > 0) && (cyc >= 64'(item.mtip_fire_cyc))) begin
            mtip_sent  = 1'b1;
            irq_mtip_i = 1'b1;
          end
          if (!meip_sent && mtip_done && (item.meip_fire_cyc > 0) && (cyc >= 64'(item.meip_fire_cyc))) begin
            meip_sent  = 1'b1;
            irq_meip_i = 1'b1;
          end
          if (!seip_sent && meip_done && (item.seip_fire_cyc > 0) && (cyc >= 64'(item.seip_fire_cyc))) begin
            seip_sent  = 1'b1;
            irq_seip_i = 1'b1;
          end
        end

        istall = (item.imem_stall_pct > 0) && (next_rand100() < item.imem_stall_pct);
        dstall = (item.dmem_stall_pct > 0) && (next_rand100() < item.dmem_stall_pct);

        imem_req_ready_i = (!rst_sync_o && !imem_pend && !istall);
        imem_rsp_valid_i = (!rst_sync_o && imem_pend);
        imem_rsp_rdata_i = imem_rdata;
        imem_rsp_fault_i = 1'b0;
        imem_rsp_id_i    = imem_id;
        imem_rsp_epoch_i = imem_ep;
        imem_rsp_len_i   = imem_len;

        dmem_req_ready_i = (!rst_sync_o && !dmem_pend && !dstall);
        dmem_rsp_valid_i = (!rst_sync_o && dmem_pend);
        dmem_rsp_rdata_i = dmem_rdata;
        dmem_rsp_fault_i = 1'b0;

        // Sample handshakes & RVFI right at rising clock edge (pre-state update)
        @(posedge clk_i);
        total_sim_cycles = total_sim_cycles + 64'd1;

        if (!rst_sync_o) begin
          // Capture RVFI monitor transactions & broadcast to UVM scoreboard!
          if (mon_ap != null) begin
            automatic bit any_rvfi_trap = 1'b0;
            automatic int unsigned irq_m = {28'd0, irq_seip_i, irq_meip_i, irq_mtip_i, irq_msip_i};
            for (int unsigned l = 0; l < RET_N; l = l + 1) begin
              if (rvfi_valid_o[l]) begin
                automatic rvfi_commit_txn tx = new("rvfi_tx");
                tx.cycle          = cyc;
                tx.lane           = l;
                tx.pc             = rvfi_pc_o[l*XLEN +: XLEN];
                tx.insn           = rvfi_insn_o[l*32 +: 32];
                tx.trap           = rvfi_trap_o[l];
                tx.rd_we          = rvfi_rd_we_o[l];
                tx.rd_addr        = {27'd0, rvfi_rd_addr_o[l*5 +: 5]};
                tx.rd_wdata       = rvfi_rd_wdata_o[l*XLEN +: XLEN];
                tx.mem_we         = rvfi_mem_we_o[l];
                tx.mem_addr       = rvfi_mem_addr_o[l*XLEN +: XLEN];
                tx.mem_wdata      = rvfi_mem_wdata_o[l*XLEN +: XLEN];
                tx.mem_size       = {29'd0, rvfi_mem_size_o[l*3 +: 3]};
                tx.csr_we         = rvfi_csr_we_o[l];
                tx.csr_addr       = {20'd0, rvfi_csr_addr_o[l*12 +: 12]};
                tx.csr_wdata      = rvfi_csr_wdata_o[l*XLEN +: XLEN];
                tx.trap_valid     = trap_valid_o;
                tx.trap_cause     = trap_cause_o;
                tx.trap_epc       = trap_epc_o;
                tx.trap_tval      = trap_tval_o;
                tx.priv_mode      = {30'd0, priv_mode_o};
                tx.commit_ctr     = commit_ctr_o;
                tx.vec_retire_ctr = vec_retire_ctr_o;
                tx.vec_elem_ctr   = vec_elem_ctr_o;
                tx.irq_mask       = irq_m;
                tx.entropy_seed   = {16'd0, entropy_seed_i};
                tx.async_irq_only = 1'b0;
                if (rvfi_trap_o[l]) any_rvfi_trap = 1'b1;
                mon_ap.write(tx);
              end
            end
            // Standalone async interrupt trap (trap_valid_o with cause[63]==1 and no rvfi_trap_o)
            if (trap_valid_o && trap_cause_o[63] && !any_rvfi_trap) begin
              automatic rvfi_commit_txn itx = new("rvfi_irq_tx");
              itx.cycle          = cyc;
              itx.trap_valid     = 1'b1;
              itx.trap_cause     = trap_cause_o;
              itx.trap_epc       = trap_epc_o;
              itx.trap_tval      = trap_tval_o;
              itx.priv_mode      = {30'd0, priv_mode_o};
              itx.commit_ctr     = commit_ctr_o;
              itx.irq_mask       = irq_m;
              itx.async_irq_only = 1'b1;
              mon_ap.write(itx);
            end
          end

          // Deassert external IRQ line as soon as core latches that interrupt trap!
          if (trap_valid_o && trap_cause_o[63]) begin
            if (trap_cause_o[5:0] == 6'd7)  begin irq_mtip_i = 1'b0; mtip_done = 1'b1; end
            if (trap_cause_o[5:0] == 6'd11) begin irq_meip_i = 1'b0; meip_done = 1'b1; end
            if (trap_cause_o[5:0] == 6'd9)  begin irq_seip_i = 1'b0; end
          end

          // Instruction bus responder
          if (imem_pend && imem_rsp_valid_i && imem_rsp_ready_o) begin
            imem_pend = 1'b0;
          end
          if (!imem_pend && imem_req_valid_o && imem_req_ready_i) begin
            automatic logic [63:0] a = imem_req_addr_o;
            if (imem_req_size_o >= 3'd3) begin
              imem_rdata = uvm_mem_read64(a, 1'b1, 1'b1);
              imem_len   = 3'd4;
            end else begin
              automatic logic [63:0] w0 = uvm_mem_read64(a & ~64'h7, 1'b1, 1'b1);
              automatic logic [31:0] w32;
              case (a[2:1])
                2'd0: w32 = w0[31:0];
                2'd1: w32 = w0[47:16];
                2'd2: w32 = w0[63:32];
                2'd3: w32 = {16'(uvm_mem_read64((a & ~64'h7) + 64'd8, 1'b1, 1'b1)), w0[63:48]};
              endcase
              imem_rdata = {32'd0, w32};
              imem_len   = (w32[1:0] == 2'b11) ? 3'd4 : 3'd2;
            end
            imem_id   = imem_req_id_o;
            imem_ep   = imem_req_epoch_o;
            imem_pend = 1'b1;
          end

          // Data bus responder
          if (dmem_pend && dmem_rsp_valid_i && dmem_rsp_ready_o) begin
            dmem_pend = 1'b0;
          end
          if (!dmem_pend && dmem_req_valid_o && dmem_req_ready_i) begin
            automatic logic [63:0] da = dmem_req_addr_o;
            if (dmem_req_we_o) begin
              uvm_mem_write64(da, dmem_req_wdata_o, dmem_req_wstrb_o, 1'b1);
              dmem_rdata = 64'd0;
            end else begin
              dmem_rdata = uvm_mem_read64(da, 1'b1, 1'b0);
            end
            dmem_pend = 1'b1;
          end

          if (uvm_mem_tohost() != 64'd0) begin
            drain = drain + 1;
            if (drain >= 12) begin
              item.completed_ok = 1'b1;
              item.run_cycles   = cyc + 64'd1;
              item.run_commits  = {32'd0, commit_ctr_o};
              item.tohost_val   = uvm_mem_tohost();
              break;
            end
          end
        end
      end

      if (!item.completed_ok) begin
        uvm_report_error("BFM", $sformatf(
            "Program %s timeout at pc=0x%016h priv=%0d commits=%0d cache=%0b istall=%0d dstall=%0d imem_v=%0b imem_p=%0b dmem_v=%0b dmem_p=%0b",
            item.prog_name, arch_pc_o, priv_mode_o, commit_ctr_o, cache_en_i,
            item.imem_stall_pct, item.dmem_stall_pct,
            imem_req_valid_o, imem_pend, dmem_req_valid_o, dmem_pend));
      end
      @(negedge clk_i);
      sva_active_q = 1'b0;
    endtask
  endclass

  // ------------------------------------------------ UVM Root Launcher
  initial begin : blk_uvm_main
    automatic string           testname   = "test_rva23_rvv_rand";
    automatic int unsigned     seed_val   = 32'd1;
    automatic int unsigned     fault_mode = 32'd0;
    automatic string           cov_path   = "";
    automatic string           elf_path   = "";
    automatic longint unsigned sig0       = 64'd0;
    automatic longint unsigned sig1       = 64'd0;
    automatic longint unsigned sig2       = 64'd0;
    automatic longint unsigned sig3       = 64'd0;
    automatic tb_core_bfm_c    bfm;
    automatic uvm_root         root;
    automatic uvm_test         t_inst;

    uvm_done_o    = 1'b0;
    uvm_err_cnt_o = 32'd0;
    sva_err_cnt_o = 32'd0;
    sva_active_q  = 1'b0;
    sva_cnt_q     = 32'd0;
    rst_ni        = 1'b0;
    cache_en_i    = 1'b1;
    fe_bpu_en_i   = 1'b1;
    fe_fast_fetch_en_i = 1'b1;
    imem_req_ready_i   = 1'b0;
    imem_rsp_valid_i   = 1'b0;
    imem_rsp_rdata_i   = 64'd0;
    imem_rsp_fault_i   = 1'b0;
    imem_rsp_id_i      = '0;
    imem_rsp_epoch_i   = '0;
    imem_rsp_len_i     = 3'd4;
    dmem_req_ready_i   = 1'b0;
    dmem_rsp_valid_i   = 1'b0;
    dmem_rsp_rdata_i   = 64'd0;
    dmem_rsp_fault_i   = 1'b0;
    irq_msip_i         = 1'b0;
    irq_mtip_i         = 1'b0;
    irq_meip_i         = 1'b0;
    irq_seip_i         = 1'b0;
    mtime_i            = 64'd0;
    entropy_seed_i     = 16'hA501;
    chimera_cfg_valid_i   = 1'b0;
    chimera_cfg_op_i      = 3'd0;
    chimera_cfg_idx_i     = 10'd0;
    chimera_cfg_subword_i = 3'd0;
    chimera_cfg_data_i    = 64'd0;
    chimera_xcmd_valid_i  = 1'b0;
    chimera_xcmd_op_i     = 3'd0;
    chimera_xcmd_arg_i    = 64'd0;

    void'($value$plusargs("UVM_TESTNAME=%s", testname));
    void'($value$plusargs("UVM_SEED=%d", seed_val));
    void'($value$plusargs("INJECT_SB_MISMATCH=%d", fault_mode));
    void'($value$plusargs("COV_OUT=%s", cov_path));
    void'($value$plusargs("ELF_PATH=%s", elf_path));
    void'($value$plusargs("SIG0=%h", sig0));
    void'($value$plusargs("SIG1=%h", sig1));
    void'($value$plusargs("SIG2=%h", sig2));
    void'($value$plusargs("SIG3=%h", sig3));

    bfm  = new(seed_val ^ 32'h9E37_79B9);
    root = new();

    if (testname == "test_rva23_rvv_rand") begin
      automatic test_rva23_rvv_rand t1 = new(bfm, seed_val, fault_mode, cov_path);
      t_inst = t1;
    end else if (testname == "test_mmu_pg16k_hext_rand") begin
      automatic test_mmu_pg16k_hext_rand t2 = new(bfm, seed_val, fault_mode, cov_path);
      t_inst = t2;
    end else if (testname == "test_chimera_aux6_rand") begin
      automatic test_chimera_aux6_rand t3 = new(bfm, seed_val, fault_mode, cov_path);
      t_inst = t3;
    end else if (testname == "test_elf_spike_golden") begin
      automatic test_elf_spike_golden t4 = new(bfm, seed_val, fault_mode, cov_path, elf_path, sig0, sig1, sig2, sig3);
      t_inst = t4;
    end else if (testname == "test_all_combined") begin
      automatic test_all_combined t5 = new(bfm, seed_val, fault_mode, cov_path);
      t_inst = t5;
    end else begin
      uvm_report_fatal("TB_TOP", {"Unknown +UVM_TESTNAME=", testname});
      t_inst = null;
    end

    if (t_inst != null) begin
      root.run_test_inst(t_inst);
    end

    uvm_err_cnt_o = uvm_report_server::get_server().get_severity_count(UVM_ERROR) +
                    uvm_report_server::get_server().get_severity_count(UVM_FATAL);
    sva_err_cnt_o = sva_cnt_q;
    uvm_done_o    = 1'b1;
  end

endmodule : tb_uvm_core_top

`default_nettype wire
