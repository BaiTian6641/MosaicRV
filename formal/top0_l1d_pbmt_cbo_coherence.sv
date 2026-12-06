// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/top0_l1d_pbmt_cbo_coherence.sv -- Wave 24 Track R11 Formal Proof Suite
//
// Proves 4 TOP-0 Core/L1D/Svpbmt silicon coherence invariants (plus 4 compile-time
// RTL negative-control mutants KILLED in formal/top0_l1d_pbmt_cbo_coherence.sby):
//
//   1. `top0_p0_4_bank_harness` (`mosaic_cache_bank.sv`, P0-4):
//        - Same-cycle peer snoop matching a ready MSHR (load-miss or store-miss)
//          MUST cancel install on ST_RUN (1-cycle invalid-way install),
//          ST_INST_WB_CAP, and ST_INST_CLEAN: MSHR is NOT marked installed,
//          stale pre-snoop refill is discarded (`!e_ready && !e_issued`), and
//          the pending store bytes remain queued to merge onto the fresh refill.
//        - Mutant `MOSAIC_CACHE_MUTANT_P0_4_SNOOP_ST_INSTALL` KILLED.
//
//   2. `top0_p0_5_skid_harness` (`mosaic_cache.sv` DUAL_BANK_EN=1, P0-5):
//        - Simultaneous Bank 0 + Bank 1 dirty-write pulses (`b_st_wr_valid==2'b11`)
//          NEVER silently drop Bank 1's address: Bank 0 emits immediately and
//          Bank 1 is buffered in the 1-entry skid and emitted on the next cycle
//          (or `o_st_wr_all` asserts on 3-way back-to-back overflow).
//        - Mutant `MOSAIC_CACHE_MUTANT_P0_5_DROP_ST_WR` KILLED.
//
//   3. `top0_p0_6_legacy_snoop_harness` (`mosaic_cache.sv` DUAL_BANK_EN=0, P0-6):
//        - `snoop_all_i` OR any colliding `snoop_valid_i` (while `inv_pending_q==1`
//          or simultaneously with `inv_valid==1`) MUST promote to sticky
//          `snoop_all_pend_q` and enter `ST_FLUSH_SCAN`, flushing/invalidating
//          all resident lines without spuriously pulsing `flush_done`.
//        - Mutant `MOSAIC_CACHE_MUTANT_P0_6_DROP_LEGACY_SNOOP` KILLED.
//
//   4. `top0_p0_18_axi4_pbmt_harness` (`w4_chimera_mpu_axi4_bridge.sv`, P0-18):
//        - `dmem_req_pbmt_i == 2'd1` (Svpbmt NC) on RAM drives single-beat
//          `AxLEN=0` with `AxCACHE = 4'b0010` (Normal Non-Cacheable).
//        - `dmem_req_pbmt_i == 2'd2` (Svpbmt IO) on RAM drives single-beat
//          `AxLEN=0` with `AxCACHE = 4'b0000` (Device Non-Bufferable).
//        - `dmem_req_pbmt_i == 2'd0` (PMA/WB) on RAM (non-AMO, non-aq/rl)
//          drives `AxCACHE = 4'b1111` (WB-RAWA).
//        - Mutant `W4_AXI4_MUTANT_IGNORE_PBMT` KILLED.
// ============================================================================

`default_nettype none

`ifdef TOP0_FORMAL_P0_4
module top0_p0_4_bank_harness (
    input  logic        clk,
    input  logic        rst,
    input  logic        nb_pipe_en_i,
    input  logic        req_valid_i,
    input  logic        req_we_i,
    input  logic [11:0] req_addr_i,
    input  logic [31:0] req_wdata_i,
    input  logic [3:0]  req_wmask_i,
    input  logic [1:0]  req_id_i,
    input  logic        req_epoch_i,
    input  logic        inst_grant_i,
    input  logic        mem_req_ready_i,
    input  logic        mem_resp_valid_i,
    input  logic [63:0] mem_resp_rdata_i,
    input  logic        mem_resp_fault_i,
    input  logic        snoop_valid_i,
    input  logic [11:0] snoop_addr_i,
    input  logic        snoop_all_i
);
  localparam int ADDR_W     = 12;
  localparam int OFFSET_B   = 3; // LINE_BYTES = 8 (2 x 32b words)
  localparam int BANK_MSHRS = 2;

  logic        req_ready_o;
  logic        resp_valid_o, resp_fault_o, resp_epoch_o, resp_line_valid_o;
  logic [31:0] resp_rdata_o;
  logic [1:0]  resp_id_o;
  logic [63:0] resp_line_o;
  logic [11:0] resp_line_pa_o;
  logic        inst_req_o;
  logic        mem_req_valid_o, mem_req_we_o, mem_req_urgent_o;
  logic [11:0] mem_req_addr_o;
  logic [63:0] mem_req_wdata_o;
  logic        cbo_ready_o, cbo_done_o;
  logic        flush_ready_o, flush_done_o, flush_busy_o;
  logic        dbg_valid_o, dbg_dirty_o;
  logic        ev_hit_o, ev_miss_o, ev_coalesce_o, ev_refill_o;
  logic        ev_writeback_o, ev_fault_o, ev_evict_o;
  logic [11:0] ev_evict_pa_o;
  logic        o_st_wr_valid;
  logic [11:0] o_st_wr_pa;
  logic [1:0]  o_outstanding;

  logic [3:0]  f_state_o;
  logic [1:0]  f_e_valid_o, f_e_issued_o, f_e_ready_o, f_e_installed_o;
  logic [1:0]  f_e_has_store_o, f_e_snooped_o;
  logic [23:0] f_e_line_flat_o;
  logic        f_inst_idx_o, f_inst_fire_o, f_inst_snoop_abort_o;

  mosaic_cache_bank #(
      .CPU_DATA_WIDTH (32),
      .LINE_BYTES     (8),
      .BANK_SETS      (2),
      .WAYS           (2),
      .ADDR_WIDTH     (ADDR_W),
      .BANK_MSHRS     (BANK_MSHRS),
      .ID_WIDTH       (2),
      .EPOCH_WIDTH    (1),
      .BANK_ID        (1'b0)
  ) dut (
      .clk                  (clk),
      .rst                  (rst),
      .nb_pipe_en_i         (nb_pipe_en_i),
      .req_valid_i          (req_valid_i),
      .req_we_i             (req_we_i),
      .req_addr_i           ({req_addr_i[11:4], 1'b0, req_addr_i[2:0]}),
      .req_wdata_i          (req_wdata_i),
      .req_wmask_i          (req_wmask_i),
      .req_id_i             (req_id_i),
      .req_epoch_i          (req_epoch_i),
      .req_ready_o          (req_ready_o),
      .resp_valid_o         (resp_valid_o),
      .resp_rdata_o         (resp_rdata_o),
      .resp_fault_o         (resp_fault_o),
      .resp_id_o            (resp_id_o),
      .resp_epoch_o         (resp_epoch_o),
      .resp_line_valid_o    (resp_line_valid_o),
      .resp_line_o          (resp_line_o),
      .resp_line_pa_o       (resp_line_pa_o),
      .inst_req_o           (inst_req_o),
      .inst_grant_i         (inst_grant_i),
      .mem_req_valid_o      (mem_req_valid_o),
      .mem_req_we_o         (mem_req_we_o),
      .mem_req_urgent_o     (mem_req_urgent_o),
      .mem_req_addr_o       (mem_req_addr_o),
      .mem_req_wdata_o      (mem_req_wdata_o),
      .mem_req_ready_i      (mem_req_ready_i),
      .mem_resp_valid_i     (mem_resp_valid_i),
      .mem_resp_rdata_i     (mem_resp_rdata_i),
      .mem_resp_fault_i     (mem_resp_fault_i),
      .snoop_valid_i        (snoop_valid_i),
      .snoop_addr_i         ({snoop_addr_i[11:4], 1'b0, snoop_addr_i[2:0]}),
      .snoop_all_i          (snoop_all_i),
      .inv_valid_i          (1'b0),
      .inv_addr_i           (12'd0),
      .cbo_valid_i          (1'b0),
      .cbo_ready_o          (cbo_ready_o),
      .cbo_op_i             (2'd0),
      .cbo_addr_i           (12'd0),
      .cbo_done_o           (cbo_done_o),
      .flush_valid_i        (1'b0),
      .flush_ready_o        (flush_ready_o),
      .flush_done_o         (flush_done_o),
      .flush_busy_o         (flush_busy_o),
      .dbg_index_i          (1'b0),
      .dbg_way_i            (1'b0),
      .dbg_valid_o          (dbg_valid_o),
      .dbg_dirty_o          (dbg_dirty_o),
      .ev_hit_o             (ev_hit_o),
      .ev_miss_o            (ev_miss_o),
      .ev_coalesce_o        (ev_coalesce_o),
      .ev_refill_o          (ev_refill_o),
      .ev_writeback_o       (ev_writeback_o),
      .ev_fault_o           (ev_fault_o),
      .ev_evict_o           (ev_evict_o),
      .ev_evict_pa_o        (ev_evict_pa_o),
      .o_st_wr_valid        (o_st_wr_valid),
      .o_st_wr_pa           (o_st_wr_pa),
      .o_outstanding        (o_outstanding),
      .f_state_o            (f_state_o),
      .f_e_valid_o          (f_e_valid_o),
      .f_e_issued_o         (f_e_issued_o),
      .f_e_ready_o          (f_e_ready_o),
      .f_e_installed_o      (f_e_installed_o),
      .f_e_has_store_o      (f_e_has_store_o),
      .f_e_snooped_o        (f_e_snooped_o),
      .f_e_line_flat_o      (f_e_line_flat_o),
      .f_inst_idx_o         (f_inst_idx_o),
      .f_inst_fire_o        (f_inst_fire_o),
      .f_inst_snoop_abort_o (f_inst_snoop_abort_o)
  );

  wire [11:0] snoop_line_c = {snoop_addr_i[11:4], 1'b0, 3'b000};
  wire [11:0] mshr0_line_c = f_e_line_flat_o[11:0];
  wire [11:0] mshr1_line_c = f_e_line_flat_o[23:12];

  // Track exact in-flight read count for lawful memory environment
  reg [2:0] f_mem_inflight_q = 3'd0;
  reg       f_past_valid     = 1'b0;

  reg [1:0]  f_prev_snoop_ready_q     = 2'b00;
  reg [1:0]  f_prev_snoop_ready_st_q  = 2'b00;
  reg [11:0] f_prev_m0_line_q         = 12'd0;
  reg [11:0] f_prev_m1_line_q         = 12'd0;
  reg        f_prev_snoop_all_q       = 1'b0;
  reg        f_prev_wb_cap_snoop_q    = 1'b0;
  reg        f_prev_clean_snoop_q     = 1'b0;
  reg        f_prev_inst_idx_q        = 1'b0;

  wire m0_snoop_hit_c = (snoop_valid_i || snoop_all_i) && (snoop_all_i || (mshr0_line_c == snoop_line_c));
  wire m1_snoop_hit_c = (snoop_valid_i || snoop_all_i) && (snoop_all_i || (mshr1_line_c == snoop_line_c));
  wire inst_snoop_hit_c = f_inst_idx_o ? m1_snoop_hit_c : m0_snoop_hit_c;

  always @(posedge clk) begin
    f_past_valid <= 1'b1;
    if (!f_past_valid) begin
      assume(rst);
    end else begin
      assume(!rst);
    end

    // Lawful memory protocol: responses only when a read is in flight
    if (f_mem_inflight_q == 3'd0) begin
      assume(!mem_resp_valid_i);
    end
    // Non-zero byte strobe on stores
    if (req_valid_i && req_we_i) begin
      assume(|req_wmask_i);
    end

    if (rst) begin
      f_mem_inflight_q        <= 3'd0;
      f_prev_snoop_ready_q    <= 2'b00;
      f_prev_snoop_ready_st_q <= 2'b00;
      f_prev_m0_line_q        <= 12'd0;
      f_prev_m1_line_q        <= 12'd0;
      f_prev_snoop_all_q      <= 1'b0;
      f_prev_wb_cap_snoop_q   <= 1'b0;
      f_prev_clean_snoop_q    <= 1'b0;
      f_prev_inst_idx_q       <= 1'b0;
    end else begin
      f_mem_inflight_q <= f_mem_inflight_q +
                          {2'd0, (mem_req_valid_o && mem_req_ready_i && !mem_req_we_o)} -
                          {2'd0, mem_resp_valid_i};

      f_prev_snoop_ready_q[0]    <= f_e_valid_o[0] && f_e_ready_o[0] && !f_e_installed_o[0] && m0_snoop_hit_c;
      f_prev_snoop_ready_q[1]    <= f_e_valid_o[1] && f_e_ready_o[1] && !f_e_installed_o[1] && m1_snoop_hit_c;
      f_prev_snoop_ready_st_q[0] <= f_e_valid_o[0] && f_e_ready_o[0] && !f_e_installed_o[0] && f_e_has_store_o[0] && m0_snoop_hit_c;
      f_prev_snoop_ready_st_q[1] <= f_e_valid_o[1] && f_e_ready_o[1] && !f_e_installed_o[1] && f_e_has_store_o[1] && m1_snoop_hit_c;
      f_prev_m0_line_q           <= mshr0_line_c;
      f_prev_m1_line_q           <= mshr1_line_c;
      f_prev_snoop_all_q         <= snoop_all_i;
      f_prev_wb_cap_snoop_q      <= (f_state_o == 4'd1) && inst_snoop_hit_c;
      f_prev_clean_snoop_q       <= (f_state_o == 4'd2) && inst_snoop_hit_c;
      f_prev_inst_idx_q          <= f_inst_idx_o;

      // P0-4a: A ready MSHR hit by a same-cycle peer snoop MUST NOT install!
      // Instead, stale refill data is discarded (`!e_ready && !e_issued`) for fresh re-fetch.
      if (f_prev_snoop_ready_q[0]) begin
        assert(!f_e_installed_o[0]);
        assert(!f_e_ready_o[0]);
        assert(!f_e_issued_o[0]);
      end
      if (f_prev_snoop_ready_q[1]) begin
        assert(!f_e_installed_o[1]);
        assert(!f_e_ready_o[1]);
        assert(!f_e_issued_o[1]);
      end

      // P0-4b: Store-miss MSHR hit by same-cycle snoop preserves `e_has_store`
      // and NEVER commits a stale-line refill pulse.
      if (f_prev_snoop_ready_st_q[0]) begin
        assert(f_e_valid_o[0] && f_e_has_store_o[0] && !f_e_installed_o[0]);
      end
      if (f_prev_snoop_ready_st_q[1]) begin
        assert(f_e_valid_o[1] && f_e_has_store_o[1] && !f_e_installed_o[1]);
      end

      // P0-4c: `snoop_all_i` on previous cycle forbids ANY refill install commit!
      if (f_prev_snoop_all_q) begin
        assert(!ev_refill_o);
      end

      // P0-4d: Same-cycle snoop during ST_INST_WB_CAP or ST_INST_CLEAN aborts
      // install cleanly (no ev_refill_o, no ev_evict_o, returns to ST_RUN, MSHR not installed).
      if (f_prev_wb_cap_snoop_q || f_prev_clean_snoop_q) begin
        assert(!ev_refill_o);
        assert(!ev_evict_o);
        assert(f_state_o == 4'd0);
        assert(!(f_prev_inst_idx_q ? f_e_installed_o[1] : f_e_installed_o[0]));
      end

`ifdef FORMAL_COVER
      // Cover 1: Store-miss MSHR ready in ST_RUN hit by same-cycle snoop -> cancelled & re-fetch queued!
      cover(f_prev_snoop_ready_st_q[0] && f_e_valid_o[0] && !f_e_installed_o[0] && !f_e_ready_o[0] && !f_e_issued_o[0]);
      // Cover 2: Store-miss MSHR cancelled during ST_INST_CLEAN / ST_INST_WB_CAP!
      cover((f_prev_wb_cap_snoop_q || f_prev_clean_snoop_q) && !ev_refill_o && (f_state_o == 4'd0));
`endif
    end
  end
endmodule
`endif

`ifdef TOP0_FORMAL_P0_5
module top0_p0_5_skid_harness (
    input  logic        clk,
    input  logic        rst,
    input  logic        cpu_req_valid,
    input  logic        cpu_req_we,
    input  logic [11:0] cpu_req_addr,
    input  logic [31:0] cpu_req_wdata,
    input  logic [3:0]  cpu_req_wmask,
    input  logic [1:0]  cpu_req_id_i,
    input  logic        cpu_req2_valid,
    input  logic [11:0] cpu_req2_addr,
    input  logic [1:0]  cpu_req2_id_i,
    input  logic        mem_req_ready,
    input  logic        mem_resp_valid,
    input  logic [63:0] mem_resp_rdata,
    input  logic        mem_resp_fault
);
  logic        cpu_req_ready, cpu_resp_valid, cpu_resp_fault;
  logic [31:0] cpu_resp_rdata;
  logic [1:0]  cpu_resp_id_o;
  logic        cpu_resp_epoch_o;
  logic        mem_req_valid, mem_req_we;
  logic [11:0] mem_req_addr;
  logic [63:0] mem_req_wdata;
  logic        cbo_ready, cbo_done, flush_ready, flush_done, flush_busy;
  logic        dbg_valid, dbg_dirty;
  logic [6:0]  dbg_tag;
  logic [63:0] dbg_data;
  logic        ev_hit, ev_miss, ev_coalesce, ev_refill, ev_writeback, ev_fault;
  logic        cpu_resp_line_valid_o, ev_evict_o;
  logic [63:0] cpu_resp_line_o;
  logic [11:0] cpu_resp_line_pa_o, ev_evict_pa_o;
  logic [2:0]  o_outstanding;
  logic        cpu_req2_ready, cpu_resp2_valid, cpu_resp2_fault;
  logic [31:0] cpu_resp2_rdata;
  logic [1:0]  cpu_resp2_id_o;
  logic        cpu_resp2_epoch_o, cpu_resp2_line_valid_o;
  logic [63:0] cpu_resp2_line_o;
  logic [11:0] cpu_resp2_line_pa_o;
  logic        o_st_wr_valid, o_st_wr_all;
  logic [11:0] o_st_wr_pa;

  logic [1:0]  f_b_st_wr_valid_o;
  logic [11:0] f_b0_st_wr_pa_o, f_b1_st_wr_pa_o;
  logic        f_skid_valid_o;
  logic [11:0] f_skid_pa_o;
  logic [3:0]  f_leg_state_o;
  logic        f_leg_inv_pend_o, f_leg_snoop_all_pend_o, f_leg_any_valid_o;

  mosaic_cache #(
      .CPU_DATA_WIDTH (32),
      .LINE_BYTES     (8),
      .SETS           (4),
      .WAYS           (2),
      .ADDR_WIDTH     (12),
      .READ_ONLY      (1'b0),
      .MSHR_ENTRIES   (4),
      .ID_WIDTH       (2),
      .EPOCH_WIDTH    (1),
      .NB_MSHR_EN     (1'b1),
      .DUAL_BANK_EN   (1'b1)
  ) dut (
      .clk                    (clk),
      .rst                    (rst),
      .cpu_req_valid          (cpu_req_valid),
      .cpu_req_we             (cpu_req_we),
      .cpu_req_addr           (cpu_req_addr),
      .cpu_req_wdata          (cpu_req_wdata),
      .cpu_req_wmask          (cpu_req_wmask),
      .cpu_req_id_i           (cpu_req_id_i),
      .cpu_req_epoch_i        (1'b0),
      .cpu_req_ready          (cpu_req_ready),
      .cpu_resp_valid         (cpu_resp_valid),
      .cpu_resp_rdata         (cpu_resp_rdata),
      .cpu_resp_fault         (cpu_resp_fault),
      .cpu_resp_id_o          (cpu_resp_id_o),
      .cpu_resp_epoch_o       (cpu_resp_epoch_o),
      .mem_req_valid          (mem_req_valid),
      .mem_req_we             (mem_req_we),
      .mem_req_addr           (mem_req_addr),
      .mem_req_wdata          (mem_req_wdata),
      .mem_req_ready          (mem_req_ready),
      .mem_resp_valid         (mem_resp_valid),
      .mem_resp_rdata         (mem_resp_rdata),
      .mem_resp_fault         (mem_resp_fault),
      .inv_valid              (1'b0),
      .inv_addr               (12'd0),
      .cbo_valid              (1'b0),
      .cbo_ready              (cbo_ready),
      .cbo_op                 (2'd0),
      .cbo_addr               (12'd0),
      .cbo_done               (cbo_done),
      .flush_valid            (1'b0),
      .flush_ready            (flush_ready),
      .flush_done             (flush_done),
      .flush_busy             (flush_busy),
      .dbg_index              (2'd0),
      .dbg_way                (1'b0),
      .dbg_valid              (dbg_valid),
      .dbg_dirty              (dbg_dirty),
      .dbg_tag                (dbg_tag),
      .dbg_data               (dbg_data),
      .ev_hit                 (ev_hit),
      .ev_miss                (ev_miss),
      .ev_coalesce            (ev_coalesce),
      .ev_refill              (ev_refill),
      .ev_writeback           (ev_writeback),
      .ev_fault               (ev_fault),
      .cpu_resp_line_valid_o  (cpu_resp_line_valid_o),
      .cpu_resp_line_o        (cpu_resp_line_o),
      .cpu_resp_line_pa_o     (cpu_resp_line_pa_o),
      .ev_evict_o             (ev_evict_o),
      .ev_evict_pa_o          (ev_evict_pa_o),
      .o_outstanding          (o_outstanding),
      .nb_pipe_en_i           (1'b1),
      .cpu_req2_valid         (cpu_req2_valid),
      .cpu_req2_addr          (cpu_req2_addr),
      .cpu_req2_id_i          (cpu_req2_id_i),
      .cpu_req2_epoch_i       (1'b0),
      .cpu_req2_ready         (cpu_req2_ready),
      .cpu_resp2_valid        (cpu_resp2_valid),
      .cpu_resp2_rdata        (cpu_resp2_rdata),
      .cpu_resp2_fault        (cpu_resp2_fault),
      .cpu_resp2_id_o         (cpu_resp2_id_o),
      .cpu_resp2_epoch_o      (cpu_resp2_epoch_o),
      .cpu_resp2_line_valid_o (cpu_resp2_line_valid_o),
      .cpu_resp2_line_o       (cpu_resp2_line_o),
      .cpu_resp2_line_pa_o    (cpu_resp2_line_pa_o),
      .snoop_valid_i          (1'b0),
      .snoop_addr_i           (12'd0),
      .snoop_all_i            (1'b0),
      .o_st_wr_valid          (o_st_wr_valid),
      .o_st_wr_pa             (o_st_wr_pa),
      .o_st_wr_all            (o_st_wr_all),
      .f_b_st_wr_valid_o      (f_b_st_wr_valid_o),
      .f_b0_st_wr_pa_o        (f_b0_st_wr_pa_o),
      .f_b1_st_wr_pa_o        (f_b1_st_wr_pa_o),
      .f_skid_valid_o         (f_skid_valid_o),
      .f_skid_pa_o            (f_skid_pa_o),
      .f_leg_state_o          (f_leg_state_o),
      .f_leg_inv_pend_o       (f_leg_inv_pend_o),
      .f_leg_snoop_all_pend_o (f_leg_snoop_all_pend_o),
      .f_leg_any_valid_o      (f_leg_any_valid_o)
  );

  reg       f_past_valid       = 1'b0;
  reg [3:0] f_mem_inflight_q   = 4'd0;
  reg       f_expect_b1_q      = 1'b0;
  reg [11:0] f_expect_b1_pa_q  = 12'd0;
  reg       f_expect_rot_q     = 1'b0;
  reg [11:0] f_expect_rot_pa_q = 12'd0;

  always @(posedge clk) begin
    f_past_valid <= 1'b1;
    if (!f_past_valid) begin
      assume(rst);
    end else begin
      assume(!rst);
    end

    if (f_mem_inflight_q == 4'd0) begin
      assume(!mem_resp_valid);
    end
    if (cpu_req_valid && cpu_req_we) begin
      assume(|cpu_req_wmask);
    end

    if (rst) begin
      f_mem_inflight_q  <= 4'd0;
      f_expect_b1_q     <= 1'b0;
      f_expect_b1_pa_q  <= 12'd0;
      f_expect_rot_q    <= 1'b0;
      f_expect_rot_pa_q <= 12'd0;
    end else begin
      f_mem_inflight_q <= f_mem_inflight_q +
                          {3'd0, (mem_req_valid && mem_req_ready && !mem_req_we)} -
                          {3'd0, mem_resp_valid};

      // P0-5a: Whenever Bank 0 AND Bank 1 fire simultaneously (`2'b11`):
      //   - If skid was empty: Bank 0 emits THIS cycle, Bank 1 MUST emit NEXT cycle!
      //   - If skid was full:  `o_st_wr_valid && o_st_wr_all` MUST assert (zero silent drop!).
      if (f_b_st_wr_valid_o == 2'b11) begin
        assert(o_st_wr_valid);
        if (!f_skid_valid_o) begin
          assert(o_st_wr_pa == f_b0_st_wr_pa_o);
          f_expect_b1_q    <= 1'b1;
          f_expect_b1_pa_q <= f_b1_st_wr_pa_o;
        end else begin
          assert(o_st_wr_all);
          f_expect_b1_q <= 1'b0;
        end
      end else begin
        f_expect_b1_q <= 1'b0;
      end

      // P0-5b: Verify Bank 1's buffered PA actually emerges on the next cycle!
      if (f_expect_b1_q) begin
        assert(o_st_wr_valid);
        assert((o_st_wr_pa == f_expect_b1_pa_q) || o_st_wr_all);
      end

      // P0-5c: If skid was draining while 1 new bank wrote, the new bank's PA
      // rotates into skid and MUST emerge on the following cycle!
      if (f_skid_valid_o && (f_b_st_wr_valid_o == 2'b01)) begin
        f_expect_rot_q    <= 1'b1;
        f_expect_rot_pa_q <= f_b0_st_wr_pa_o;
      end else if (f_skid_valid_o && (f_b_st_wr_valid_o == 2'b10)) begin
        f_expect_rot_q    <= 1'b1;
        f_expect_rot_pa_q <= f_b1_st_wr_pa_o;
      end else begin
        f_expect_rot_q    <= 1'b0;
      end
      if (f_expect_rot_q) begin
        assert(o_st_wr_valid);
        assert((o_st_wr_pa == f_expect_rot_pa_q) || o_st_wr_all);
      end

`ifdef FORMAL_COVER
      // Cover: genuine simultaneous Bank 0 + Bank 1 dirty write -> Bank 0 then Bank 1 emitted!
      cover(f_expect_b1_q && o_st_wr_valid && (o_st_wr_pa == f_expect_b1_pa_q));
`endif
    end
  end
endmodule
`endif

`ifdef TOP0_FORMAL_P0_6
module top0_p0_6_legacy_snoop_harness (
    input  logic        clk,
    input  logic        rst,
    input  logic        cpu_req_valid,
    input  logic        cpu_req_we,
    input  logic [11:0] cpu_req_addr,
    input  logic [31:0] cpu_req_wdata,
    input  logic [3:0]  cpu_req_wmask,
    input  logic        mem_req_ready,
    input  logic        mem_resp_valid,
    input  logic [63:0] mem_resp_rdata,
    input  logic        mem_resp_fault,
    input  logic        inv_valid,
    input  logic [11:0] inv_addr,
    input  logic        snoop_valid_i,
    input  logic [11:0] snoop_addr_i,
    input  logic        snoop_all_i
);
  logic        cpu_req_ready, cpu_resp_valid, cpu_resp_fault;
  logic [31:0] cpu_resp_rdata;
  logic        cpu_resp_id_o, cpu_resp_epoch_o;
  logic        mem_req_valid, mem_req_we;
  logic [11:0] mem_req_addr;
  logic [63:0] mem_req_wdata;
  logic        cbo_ready, cbo_done, flush_ready, flush_done, flush_busy;
  logic        dbg_valid, dbg_dirty;
  logic [7:0]  dbg_tag;
  logic [63:0] dbg_data;
  logic        ev_hit, ev_miss, ev_coalesce, ev_refill, ev_writeback, ev_fault;
  logic        cpu_resp_line_valid_o, ev_evict_o;
  logic [63:0] cpu_resp_line_o;
  logic [11:0] cpu_resp_line_pa_o, ev_evict_pa_o;
  logic [1:0]  o_outstanding;
  logic        cpu_req2_ready, cpu_resp2_valid, cpu_resp2_fault;
  logic [31:0] cpu_resp2_rdata;
  logic        cpu_resp2_id_o, cpu_resp2_epoch_o, cpu_resp2_line_valid_o;
  logic [63:0] cpu_resp2_line_o;
  logic [11:0] cpu_resp2_line_pa_o;
  logic        o_st_wr_valid, o_st_wr_all;
  logic [11:0] o_st_wr_pa;

  logic [1:0]  f_b_st_wr_valid_o;
  logic [11:0] f_b0_st_wr_pa_o, f_b1_st_wr_pa_o;
  logic        f_skid_valid_o;
  logic [11:0] f_skid_pa_o;
  logic [3:0]  f_leg_state_o;
  logic        f_leg_inv_pend_o, f_leg_snoop_all_pend_o, f_leg_any_valid_o;

  mosaic_cache #(
      .CPU_DATA_WIDTH (32),
      .LINE_BYTES     (8),
      .SETS           (2),
      .WAYS           (2),
      .ADDR_WIDTH     (12),
      .READ_ONLY      (1'b0),
      .MSHR_ENTRIES   (2),
      .ID_WIDTH       (1),
      .EPOCH_WIDTH    (1),
      .NB_MSHR_EN     (1'b0),
      .DUAL_BANK_EN   (1'b0)
  ) dut (
      .clk                    (clk),
      .rst                    (rst),
      .cpu_req_valid          (cpu_req_valid),
      .cpu_req_we             (cpu_req_we),
      .cpu_req_addr           (cpu_req_addr),
      .cpu_req_wdata          (cpu_req_wdata),
      .cpu_req_wmask          (cpu_req_wmask),
      .cpu_req_id_i           (1'b0),
      .cpu_req_epoch_i        (1'b0),
      .cpu_req_ready          (cpu_req_ready),
      .cpu_resp_valid         (cpu_resp_valid),
      .cpu_resp_rdata         (cpu_resp_rdata),
      .cpu_resp_fault         (cpu_resp_fault),
      .cpu_resp_id_o          (cpu_resp_id_o),
      .cpu_resp_epoch_o       (cpu_resp_epoch_o),
      .mem_req_valid          (mem_req_valid),
      .mem_req_we             (mem_req_we),
      .mem_req_addr           (mem_req_addr),
      .mem_req_wdata          (mem_req_wdata),
      .mem_req_ready          (mem_req_ready),
      .mem_resp_valid         (mem_resp_valid),
      .mem_resp_rdata         (mem_resp_rdata),
      .mem_resp_fault         (mem_resp_fault),
      .inv_valid              (inv_valid),
      .inv_addr               (inv_addr),
      .cbo_valid              (1'b0),
      .cbo_ready              (cbo_ready),
      .cbo_op                 (2'd0),
      .cbo_addr               (12'd0),
      .cbo_done               (cbo_done),
      .flush_valid            (1'b0),
      .flush_ready            (flush_ready),
      .flush_done             (flush_done),
      .flush_busy             (flush_busy),
      .dbg_index              (1'b0),
      .dbg_way                (1'b0),
      .dbg_valid              (dbg_valid),
      .dbg_dirty              (dbg_dirty),
      .dbg_tag                (dbg_tag),
      .dbg_data               (dbg_data),
      .ev_hit                 (ev_hit),
      .ev_miss                (ev_miss),
      .ev_coalesce            (ev_coalesce),
      .ev_refill              (ev_refill),
      .ev_writeback           (ev_writeback),
      .ev_fault               (ev_fault),
      .cpu_resp_line_valid_o  (cpu_resp_line_valid_o),
      .cpu_resp_line_o        (cpu_resp_line_o),
      .cpu_resp_line_pa_o     (cpu_resp_line_pa_o),
      .ev_evict_o             (ev_evict_o),
      .ev_evict_pa_o          (ev_evict_pa_o),
      .o_outstanding          (o_outstanding),
      .nb_pipe_en_i           (1'b0),
      .cpu_req2_valid         (1'b0),
      .cpu_req2_addr          (12'd0),
      .cpu_req2_id_i          (1'b0),
      .cpu_req2_epoch_i       (1'b0),
      .cpu_req2_ready         (cpu_req2_ready),
      .cpu_resp2_valid        (cpu_resp2_valid),
      .cpu_resp2_rdata        (cpu_resp2_rdata),
      .cpu_resp2_fault        (cpu_resp2_fault),
      .cpu_resp2_id_o         (cpu_resp2_id_o),
      .cpu_resp2_epoch_o      (cpu_resp2_epoch_o),
      .cpu_resp2_line_valid_o (cpu_resp2_line_valid_o),
      .cpu_resp2_line_o       (cpu_resp2_line_o),
      .cpu_resp2_line_pa_o    (cpu_resp2_line_pa_o),
      .snoop_valid_i          (snoop_valid_i),
      .snoop_addr_i           (snoop_addr_i),
      .snoop_all_i            (snoop_all_i),
      .o_st_wr_valid          (o_st_wr_valid),
      .o_st_wr_pa             (o_st_wr_pa),
      .o_st_wr_all            (o_st_wr_all),
      .f_b_st_wr_valid_o      (f_b_st_wr_valid_o),
      .f_b0_st_wr_pa_o        (f_b0_st_wr_pa_o),
      .f_b1_st_wr_pa_o        (f_b1_st_wr_pa_o),
      .f_skid_valid_o         (f_skid_valid_o),
      .f_skid_pa_o            (f_skid_pa_o),
      .f_leg_state_o          (f_leg_state_o),
      .f_leg_inv_pend_o       (f_leg_inv_pend_o),
      .f_leg_snoop_all_pend_o (f_leg_snoop_all_pend_o),
      .f_leg_any_valid_o      (f_leg_any_valid_o)
  );

  localparam logic [3:0] LEG_ST_RUN        = 4'd0;
  localparam logic [3:0] LEG_ST_FLUSH_SCAN = 4'd3;
  localparam logic [3:0] LEG_ST_FLUSH_DONE = 4'd5;

  reg f_past_valid           = 1'b0;
  reg f_rd_inflight_q        = 1'b0;
  reg f_prev_snoop_all_q     = 1'b0;
  reg f_prev_snoop_collide_q = 1'b0;
  reg f_saw_resident_q       = 1'b0;
  reg f_saw_snoop_flush_q    = 1'b0;

  always @(posedge clk) begin
    f_past_valid <= 1'b1;
    if (!f_past_valid) begin
      assume(rst);
    end else begin
      assume(!rst);
    end

    if (!f_rd_inflight_q) begin
      assume(!mem_resp_valid);
    end

    if (rst) begin
      f_rd_inflight_q        <= 1'b0;
      f_prev_snoop_all_q     <= 1'b0;
      f_prev_snoop_collide_q <= 1'b0;
      f_saw_resident_q       <= 1'b0;
      f_saw_snoop_flush_q    <= 1'b0;
    end else begin
      if (mem_req_valid && mem_req_ready && !mem_req_we) begin
        f_rd_inflight_q <= 1'b1;
      end else if (mem_resp_valid) begin
        f_rd_inflight_q <= 1'b0;
      end

      f_prev_snoop_all_q     <= snoop_all_i;
      f_prev_snoop_collide_q <= snoop_valid_i && (f_leg_inv_pend_o || inv_valid);
      if (f_leg_any_valid_o) f_saw_resident_q <= 1'b1;
      if (f_leg_state_o == LEG_ST_FLUSH_SCAN) f_saw_snoop_flush_q <= 1'b1;

      // P0-6a: `snoop_all_i` MUST latch `snoop_all_pend_q` (or immediately enter ST_FLUSH_SCAN)!
      if (f_prev_snoop_all_q) begin
        assert(f_leg_snoop_all_pend_o || (f_leg_state_o == LEG_ST_FLUSH_SCAN));
      end

      // P0-6b: Colliding `snoop_valid_i` (with inv_pending_q or simultaneous inv_valid)
      // MUST promote to sticky `snoop_all_pend_q` (or enter ST_FLUSH_SCAN) — NEVER dropped!
      if (f_prev_snoop_collide_q) begin
        assert(f_leg_snoop_all_pend_o || (f_leg_state_o == LEG_ST_FLUSH_SCAN));
      end

      // P0-6c: Internal snoop-triggered flush scan MUST NOT pulse external `flush_done`
      // (`flush_valid` is tied 0 in this harness).
      assert(!flush_done);

      // P0-6d: When ST_FLUSH_DONE is reached, ZERO resident lines remain valid!
      if (f_leg_state_o == LEG_ST_FLUSH_DONE) begin
        assert(!f_leg_any_valid_o);
      end

`ifdef FORMAL_COVER
      // Cover 1: Resident line present -> snoop_all_i -> ST_FLUSH_SCAN -> ST_FLUSH_DONE with 0 valid lines!
      cover(f_saw_resident_q && f_saw_snoop_flush_q && (f_leg_state_o == LEG_ST_FLUSH_DONE) && !f_leg_any_valid_o);
      // Cover 2: Colliding snoop_valid_i while inv_pending_q==1 promotes to ST_FLUSH_SCAN!
      cover(f_prev_snoop_collide_q && f_leg_snoop_all_pend_o);
`endif
    end
  end
endmodule
`endif

`ifdef TOP0_FORMAL_P0_18
module top0_p0_18_axi4_pbmt_harness (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        dmem_req_valid_i,
    input  logic        dmem_req_we_i,
    input  logic [63:0] dmem_req_addr_i,
    input  logic [2:0]  dmem_req_size_i,
    input  logic [7:0]  dmem_req_wstrb_i,
    input  logic [63:0] dmem_req_wdata_i,
    input  logic        dmem_req_amo_i,
    input  logic        dmem_req_aq_i,
    input  logic        dmem_req_rl_i,
    input  logic [1:0]  dmem_req_pbmt_i,
    input  logic        dmem_rsp_ready_i,
    input  logic        m_axi_awready_i,
    input  logic        m_axi_wready_i,
    input  logic [3:0]  m_axi_bid_i,
    input  logic [1:0]  m_axi_bresp_i,
    input  logic        m_axi_bvalid_i,
    input  logic        m_axi_arready_i,
    input  logic [3:0]  m_axi_rid_i,
    input  logic [63:0] m_axi_rdata_i,
    input  logic [1:0]  m_axi_rresp_i,
    input  logic        m_axi_rlast_i,
    input  logic        m_axi_rvalid_i
);
  logic        imem_req_ready_o, imem_rsp_valid_o, imem_rsp_fault_o;
  logic [63:0] imem_rsp_rdata_o;
  logic [1:0]  imem_rsp_id_o;
  logic [6:0]  imem_rsp_epoch_o;
  logic [2:0]  imem_rsp_len_o;
  logic        dmem_req_ready_o, dmem_rsp_valid_o, dmem_rsp_fault_o;
  logic [63:0] dmem_rsp_rdata_o;

  logic [3:0]  m_axi_awid_o, m_axi_awcache_o, m_axi_awqos_o;
  logic [63:0] m_axi_awaddr_o, m_axi_wdata_o;
  logic [7:0]  m_axi_awlen_o, m_axi_wstrb_o;
  logic [2:0]  m_axi_awsize_o, m_axi_awprot_o;
  logic [1:0]  m_axi_awburst_o;
  logic        m_axi_awlock_o, m_axi_awvalid_o, m_axi_wlast_o, m_axi_wvalid_o, m_axi_bready_o;

  logic [3:0]  m_axi_arid_o, m_axi_arcache_o, m_axi_arqos_o;
  logic [63:0] m_axi_araddr_o;
  logic [7:0]  m_axi_arlen_o;
  logic [2:0]  m_axi_arsize_o, m_axi_arprot_o;
  logic [1:0]  m_axi_arburst_o;
  logic        m_axi_arlock_o, m_axi_arvalid_o, m_axi_rready_o;

  w4_chimera_mpu_axi4_bridge #(
      .ADDR_W       (64),
      .DATA_W       (64),
      .ID_W         (4),
      .REQ_ID_W     (2),
      .EPOCH_W      (7),
      .BURST_64B_EN (1'b1)
  ) dut (
      .clk_i             (clk_i),
      .rst_i             (rst_i),
      .imem_req_valid_i  (1'b0),
      .imem_req_ready_o  (imem_req_ready_o),
      .imem_req_addr_i   (64'd0),
      .imem_req_size_i   (3'd3),
      .imem_req_id_i     (2'd0),
      .imem_req_epoch_i  (7'd0),
      .imem_rsp_valid_o  (imem_rsp_valid_o),
      .imem_rsp_ready_i  (1'b1),
      .imem_rsp_rdata_o  (imem_rsp_rdata_o),
      .imem_rsp_fault_o  (imem_rsp_fault_o),
      .imem_rsp_id_o     (imem_rsp_id_o),
      .imem_rsp_epoch_o  (imem_rsp_epoch_o),
      .imem_rsp_len_o    (imem_rsp_len_o),
      .dmem_req_valid_i  (dmem_req_valid_i),
      .dmem_req_ready_o  (dmem_req_ready_o),
      .dmem_req_we_i     (dmem_req_we_i),
      .dmem_req_addr_i   (dmem_req_addr_i),
      .dmem_req_size_i   (dmem_req_size_i),
      .dmem_req_wstrb_i  (dmem_req_wstrb_i),
      .dmem_req_wdata_i  (dmem_req_wdata_i),
      .dmem_req_amo_i    (dmem_req_amo_i),
      .dmem_req_amo_op_i (4'd0),
      .dmem_req_aq_i     (dmem_req_aq_i),
      .dmem_req_rl_i     (dmem_req_rl_i),
      .dmem_req_pbmt_i   (dmem_req_pbmt_i),
      .dmem_rsp_valid_o  (dmem_rsp_valid_o),
      .dmem_rsp_ready_i  (dmem_rsp_ready_i),
      .dmem_rsp_rdata_o  (dmem_rsp_rdata_o),
      .dmem_rsp_fault_o  (dmem_rsp_fault_o),
      .m_axi_awid_o      (m_axi_awid_o),
      .m_axi_awaddr_o    (m_axi_awaddr_o),
      .m_axi_awlen_o     (m_axi_awlen_o),
      .m_axi_awsize_o    (m_axi_awsize_o),
      .m_axi_awburst_o   (m_axi_awburst_o),
      .m_axi_awlock_o    (m_axi_awlock_o),
      .m_axi_awcache_o   (m_axi_awcache_o),
      .m_axi_awprot_o    (m_axi_awprot_o),
      .m_axi_awqos_o     (m_axi_awqos_o),
      .m_axi_awvalid_o   (m_axi_awvalid_o),
      .m_axi_awready_i   (m_axi_awready_i),
      .m_axi_wdata_o     (m_axi_wdata_o),
      .m_axi_wstrb_o     (m_axi_wstrb_o),
      .m_axi_wlast_o     (m_axi_wlast_o),
      .m_axi_wvalid_o    (m_axi_wvalid_o),
      .m_axi_wready_i    (m_axi_wready_i),
      .m_axi_bid_i       (m_axi_bid_i),
      .m_axi_bresp_i     (m_axi_bresp_i),
      .m_axi_bvalid_i    (m_axi_bvalid_i),
      .m_axi_bready_o    (m_axi_bready_o),
      .m_axi_arid_o      (m_axi_arid_o),
      .m_axi_araddr_o    (m_axi_araddr_o),
      .m_axi_arlen_o     (m_axi_arlen_o),
      .m_axi_arsize_o    (m_axi_arsize_o),
      .m_axi_arburst_o   (m_axi_arburst_o),
      .m_axi_arlock_o    (m_axi_arlock_o),
      .m_axi_arcache_o   (m_axi_arcache_o),
      .m_axi_arprot_o    (m_axi_arprot_o),
      .m_axi_arqos_o     (m_axi_arqos_o),
      .m_axi_arvalid_o   (m_axi_arvalid_o),
      .m_axi_arready_i   (m_axi_arready_i),
      .m_axi_rid_i       (m_axi_rid_i),
      .m_axi_rdata_i     (m_axi_rdata_i),
      .m_axi_rresp_i     (m_axi_rresp_i),
      .m_axi_rlast_i     (m_axi_rlast_i),
      .m_axi_rvalid_i    (m_axi_rvalid_i),
      .m_axi_rready_o    (m_axi_rready_o),
      .snoop_inv_valid_i (1'b0),
      .snoop_inv_all_i   (1'b0),
      .snoop_inv_pa_i    (64'd0)
  );

  reg       f_past_valid  = 1'b0;
  reg       f_rd_v_q      = 1'b0;
  reg [1:0] f_rd_pbmt_q   = 2'd0;
  reg       f_rd_ram_q    = 1'b0;
  reg       f_rd_amo_q    = 1'b0;
  reg       f_rd_aqrl_q   = 1'b0;
  reg       f_wr_v_q      = 1'b0;
  reg [1:0] f_wr_pbmt_q   = 2'd0;
  reg       f_wr_ram_q    = 1'b0;
  reg       f_wr_amo_q    = 1'b0;
  reg       f_wr_aqrl_q   = 1'b0;

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;
    if (!f_past_valid) begin
      assume(rst_i);
    end else begin
      assume(!rst_i);
    end
    // Legal RISC-V Svpbmt encodings (0=PMA, 1=NC, 2=IO)
    assume(dmem_req_pbmt_i != 2'd3);

    if (rst_i) begin
      f_rd_v_q    <= 1'b0;
      f_rd_pbmt_q <= 2'd0;
      f_rd_ram_q  <= 1'b0;
      f_rd_amo_q  <= 1'b0;
      f_rd_aqrl_q <= 1'b0;
      f_wr_v_q    <= 1'b0;
      f_wr_pbmt_q <= 2'd0;
      f_wr_ram_q  <= 1'b0;
      f_wr_amo_q  <= 1'b0;
      f_wr_aqrl_q <= 1'b0;
    end else begin
      if (dmem_req_valid_i && dmem_req_ready_o && !dmem_req_we_i) begin
        f_rd_v_q    <= 1'b1;
        f_rd_pbmt_q <= dmem_req_pbmt_i;
        f_rd_ram_q  <= (dmem_req_addr_i >= 64'h0000_0000_8000_0000);
        f_rd_amo_q  <= dmem_req_amo_i;
        f_rd_aqrl_q <= dmem_req_aq_i || dmem_req_rl_i;
      end else if (m_axi_arvalid_o && m_axi_arready_i) begin
        f_rd_v_q    <= 1'b0;
      end

      if (dmem_req_valid_i && dmem_req_ready_o && dmem_req_we_i && !f_wr_v_q) begin
        f_wr_v_q    <= 1'b1;
        f_wr_pbmt_q <= dmem_req_pbmt_i;
        f_wr_ram_q  <= (dmem_req_addr_i >= 64'h0000_0000_8000_0000);
        f_wr_amo_q  <= dmem_req_amo_i;
        f_wr_aqrl_q <= dmem_req_aq_i || dmem_req_rl_i;
      end else if (m_axi_awvalid_o && m_axi_awready_i) begin
        f_wr_v_q    <= 1'b0;
      end

      // P0-18a: AR channel AxCACHE & single-beat enforcement for Svpbmt NC/IO
      if (m_axi_arvalid_o && f_rd_v_q && !f_rd_amo_q && f_rd_ram_q) begin
        if (f_rd_pbmt_q == 2'd1) begin
          assert(m_axi_arcache_o == 4'b0010); // Normal Non-Cacheable
          assert(m_axi_arlen_o == 8'd0);      // No 64B prefetch burst on NC!
        end else if (f_rd_pbmt_q == 2'd2) begin
          assert(m_axi_arcache_o == 4'b0000); // Device Non-Bufferable
          assert(m_axi_arlen_o == 8'd0);      // No 64B prefetch burst on IO!
        end else if (!f_rd_aqrl_q) begin
          assert(m_axi_arcache_o == 4'b1111); // WB-RAWA
        end
      end

      // P0-18b: AW channel AxCACHE & single-beat enforcement for Svpbmt NC/IO
      if (m_axi_awvalid_o && f_wr_v_q && !f_wr_amo_q && f_wr_ram_q) begin
        if (f_wr_pbmt_q == 2'd1) begin
          assert(m_axi_awcache_o == 4'b0010); // Normal Non-Cacheable
          assert(m_axi_awlen_o == 8'd0);      // No write burst coalescing on NC!
        end else if (f_wr_pbmt_q == 2'd2) begin
          assert(m_axi_awcache_o == 4'b0000); // Device Non-Bufferable
          assert(m_axi_awlen_o == 8'd0);      // No write burst coalescing on IO!
        end else if (!f_wr_aqrl_q) begin
          assert(m_axi_awcache_o == 4'b1111); // WB-RAWA
        end
      end

`ifdef FORMAL_COVER
      cover(m_axi_arvalid_o && f_rd_v_q && f_rd_ram_q && !f_rd_amo_q && (f_rd_pbmt_q == 2'd1) && (m_axi_arcache_o == 4'b0010));
      cover(m_axi_arvalid_o && f_rd_v_q && f_rd_ram_q && !f_rd_amo_q && (f_rd_pbmt_q == 2'd2) && (m_axi_arcache_o == 4'b0000));
      cover(m_axi_awvalid_o && f_wr_v_q && f_wr_ram_q && !f_wr_amo_q && (f_wr_pbmt_q == 2'd1) && (m_axi_awcache_o == 4'b0010));
      cover(m_axi_awvalid_o && f_wr_v_q && f_wr_ram_q && !f_wr_amo_q && (f_wr_pbmt_q == 2'd2) && (m_axi_awcache_o == 4'b0000));
`endif
    end
  end
endmodule
`endif

`default_nettype wire
