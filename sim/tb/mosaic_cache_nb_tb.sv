// ============================================================================
// mosaic_cache_nb_tb -- unit-test wrapper for Wave 10D-3 Non-Blocking
// Multi-Outstanding 2-Bank pa[6] L1D + Pipelined Bridge (`mosaic_l1_cache_path`
// with NB_L1D_EN=1, DUAL_BANK_EN=1, PIPE_BRIDGE_EN=1).
// ============================================================================

`include "mosaic_cache_bank.sv"
`include "mosaic_llb.sv"
`include "mosaic_prefetch.sv"
`include "mosaic_cache_line_bridge.sv"
`include "mosaic_locality_path.sv"
`include "mosaic_l1_cache_path.sv"

`default_nettype none
`resetall

module mosaic_cache_nb_tb (
  input  logic         clk,
  input  logic         rst,

  input  logic         en_i,
  input  logic         flush_i,
  output logic         flush_done_o,
  input  logic         inv_valid_i,
  input  logic [63:0]  inv_pa_i,
  input  logic         cancel_i,
  input  logic         snoop_valid_i,
  input  logic [63:0]  snoop_pa_i,
  input  logic         snoop_all_i,

  // CPU Port 0 (loads, stores, AMOs, CBOs)
  input  logic         p0_req_valid_i,
  output logic         p0_req_ready_o,
  input  logic         p0_req_we_i,
  input  logic [63:0]  p0_req_addr_i,
  input  logic [2:0]   p0_req_size_i,
  input  logic [7:0]   p0_req_wstrb_i,
  input  logic [63:0]  p0_req_wdata_i,
  input  logic         p0_req_amo_i,
  input  logic [1:0]   p0_req_pbmt_i,
  input  logic [3:0]   p0_req_id_i,
  input  logic [1:0]   p0_req_epoch_i,

  output logic         p0_rsp_valid_o,
  input  logic         p0_rsp_ready_i,
  output logic [63:0]  p0_rsp_rdata_o,
  output logic         p0_rsp_fault_o,
  output logic [3:0]   p0_rsp_id_o,
  output logic [1:0]   p0_rsp_epoch_o,
  output logic         p0_rsp_line_valid_o,
  output logic [63:0]  p0_rsp_line_pa_o,

  // CPU Port 1 (parallel cacheable demand loads)
  input  logic         p1_req_valid_i,
  output logic         p1_req_ready_o,
  input  logic [63:0]  p1_req_addr_i,
  input  logic [2:0]   p1_req_size_i,
  input  logic [3:0]   p1_req_id_i,
  input  logic [1:0]   p1_req_epoch_i,

  output logic         p1_rsp_valid_o,
  input  logic         p1_rsp_ready_i,
  output logic [63:0]  p1_rsp_rdata_o,
  output logic         p1_rsp_fault_o,
  output logic [3:0]   p1_rsp_id_o,
  output logic [1:0]   p1_rsp_epoch_o,
  output logic         p1_rsp_line_valid_o,
  output logic [63:0]  p1_rsp_line_pa_o,

  // 8B pipelined memory service
  output logic         mem_req_valid_o,
  input  logic         mem_req_ready_i,
  output logic         mem_req_we_o,
  output logic [63:0]  mem_req_addr_o,
  output logic [2:0]   mem_req_size_o,
  output logic [7:0]   mem_req_wstrb_o,
  output logic [63:0]  mem_req_wdata_o,
  output logic         mem_req_amo_o,
  output logic         mem_req_cpu_o,

  input  logic         mem_rsp_valid_i,
  output logic         mem_rsp_ready_o,
  input  logic [63:0]  mem_rsp_rdata_i,
  input  logic         mem_rsp_fault_i,

  // Events & counters
  output logic         ev_hit_o,
  output logic         ev_miss_o,
  output logic         ev_refill_o,
  output logic         ev_writeback_o,
  output logic         ev_fault_o,
  output logic         ev_evict_valid_o,
  output logic [63:0]  ev_evict_pa_o,
  output logic         ev_st_wr_valid_o,
  output logic [63:0]  ev_st_wr_pa_o,
  output logic [31:0]  cnt_cpu_txn_o,
  output logic [31:0]  cnt_mem_beat_o,
  output logic [31:0]  cnt_line_txn_o,
  output logic [31:0]  cnt_bypass_txn_o
);

  localparam int LINE_BYTES      = 64;
  localparam int SETS            = 16;   // 8 sets per bank (even/odd pa[6])
  localparam int WAYS            = 2;
  localparam int MSHR_ENTRIES    = 8;    // 4 MSHRs per bank
  localparam int ID_W            = 4;
  localparam int EPOCH_W         = 2;
  localparam int MAX_OUTSTANDING = 16;

  mosaic_uop_pkg::mem_req_t p0_req, p1_req, mem_req;
  mosaic_uop_pkg::mem_rsp_t p0_rsp, p1_rsp, mem_rsp;

  always_comb begin
    p0_req        = '0;
    p0_req.we     = p0_req_we_i;
    p0_req.addr   = p0_req_addr_i;
    p0_req.size   = p0_req_size_i;
    p0_req.wstrb  = p0_req_wstrb_i;
    p0_req.wdata  = p0_req_wdata_i;
    p0_req.amo    = p0_req_amo_i;
    p0_req.amo_op = mosaic_pkg::AMO_ADD;

    p1_req        = '0;
    p1_req.we     = 1'b0;
    p1_req.addr   = p1_req_addr_i;
    p1_req.size   = p1_req_size_i;
    p1_req.amo_op = mosaic_pkg::AMO_ADD;
  end

  assign p0_rsp_rdata_o  = p0_rsp.rdata;
  assign p0_rsp_fault_o  = p0_rsp.fault;
  assign p1_rsp_rdata_o  = p1_rsp.rdata;
  assign p1_rsp_fault_o  = p1_rsp.fault;

  assign mem_req_we_o    = mem_req.we;
  assign mem_req_addr_o  = mem_req.addr;
  assign mem_req_size_o  = mem_req.size;
  assign mem_req_wstrb_o = mem_req.wstrb;
  assign mem_req_wdata_o = mem_req.wdata;
  assign mem_req_amo_o   = mem_req.amo;

  assign mem_rsp.rdata   = mem_rsp_rdata_i;
  assign mem_rsp.fault   = mem_rsp_fault_i;

  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_l1_cache_path #(
    .IS_FETCH       (1'b0),
    .LINE_BYTES     (LINE_BYTES),
    .SETS           (SETS),
    .WAYS           (WAYS),
    .MSHR_ENTRIES   (MSHR_ENTRIES),
    .ADDR_WIDTH     (64),
    .CPU_DATA_WIDTH (64),
    .ID_W           (ID_W),
    .EPOCH_W        (EPOCH_W),
    .MAX_OUTSTANDING(MAX_OUTSTANDING),
    .NB_L1D_EN      (1'b1),
    .DUAL_BANK_EN   (1'b1),
    .PIPE_BRIDGE_EN (1'b1)
  ) u_dut (
    .clk                   (clk),
    .rst                   (rst),
    .en_i                  (en_i),
    .cpu_req_pbmt_i        (p0_req_pbmt_i),
    .flush_i               (flush_i),
    .flush_done            (flush_done_o),
    .inv_valid_i           (inv_valid_i),
    .inv_pa_i              (inv_pa_i),
    .cpu_req_valid_i       (p0_req_valid_i),
    .cpu_req_ready_o       (p0_req_ready_o),
    .cpu_req_i             (p0_req),
    .cpu_req_id_i          (p0_req_id_i),
    .cpu_req_epoch_i       (p0_req_epoch_i),
    .cpu_rsp_valid_o       (p0_rsp_valid_o),
    .cpu_rsp_ready_i       (p0_rsp_ready_i),
    .cpu_rsp_o             (p0_rsp),
    .cpu_rsp_id_o          (p0_rsp_id_o),
    .cpu_rsp_epoch_o       (p0_rsp_epoch_o),
    .cpu_rsp_len_o         (),
    .cpu_rsp_line_valid_o  (p0_rsp_line_valid_o),
    .cpu_rsp_line_o        (),
    .cpu_rsp_line_pa_o     (p0_rsp_line_pa_o),
    .o_evict_valid         (ev_evict_valid_o),
    .o_evict_pa            (ev_evict_pa_o),
    .mem_req_valid_o       (mem_req_valid_o),
    .mem_req_ready_i       (mem_req_ready_i),
    .mem_req_o             (mem_req),
    .mem_req_id_o          (),
    .mem_req_pf_o          (),
    .mem_req_tag_o         (),
    .mem_req_cpu_o         (mem_req_cpu_o),
    .mem_req_epoch_o       (),
    .mem_rsp_valid_i       (mem_rsp_valid_i),
    .mem_rsp_ready_o       (mem_rsp_ready_o),
    .mem_rsp_i             (mem_rsp),
    .mem_rsp_id_i          ({ID_W{1'b0}}),
    .mem_rsp_epoch_i       ({EPOCH_W{1'b0}}),
    .mem_rsp_len_i         (3'd0),
    .o_hit                 (ev_hit_o),
    .o_miss                (ev_miss_o),
    .o_refill              (ev_refill_o),
    .o_writeback           (ev_writeback_o),
    .o_fault               (ev_fault_o),
    .o_cpu_txn             (cnt_cpu_txn_o),
    .o_mem_beat            (cnt_mem_beat_o),
    .o_line_txn            (cnt_line_txn_o),
    .o_bypass_txn          (cnt_bypass_txn_o),
    .loc_llb_en_i          (1'b0),
    .loc_pf_en_i           (1'b0),
    .loc_pf_conf_thresh_i  (2'd0),
    .loc_vpn_i             (27'd0),
    .loc_asid_i            (16'd0),
    .loc_pc_i              (64'd0),
    .loc_inv_store_valid_i (1'b0),
    .loc_inv_store_pa_i    (64'd0),
    .loc_inv_snoop_valid_i (snoop_valid_i),
    .loc_inv_snoop_pa_i    (snoop_pa_i),
    .loc_inv_snoop_all_i   (snoop_all_i),
    .loc_fence_valid_i     (1'b0),
    .loc_fence_kind_i      (2'd0),
    .loc_fence_vpn_i       (27'd0),
    .loc_fence_has_vpn_i   (1'b0),
    .loc_fence_asid_i      (16'd0),
    .loc_fence_has_asid_i  (1'b0),
    .loc_ctx_flush_valid_i (cancel_i),
    .o_loc_llb_hit         (),
    .o_loc_llb_miss        (),
    .o_loc_llb_bypass      (),
    .o_loc_llb_fill        (),
    .o_loc_llb_fill_refused(),
    .o_loc_llb_inv         (),
    .o_loc_mem_line        (),
    .o_loc_pf_issued       (),
    .o_loc_pf_useful       (),
    .o_loc_pf_useless      (),
    .o_loc_pf_late         (),
    .o_loc_pf_cancelled    (),
    .o_loc_pf_admitted     (),
    .o_loc_pf_fill         (),
    .o_loc_pf_fill_refused (),
    .o_loc_pf_mem          (),
    .dbg_index_i           (4'd0),
    .dbg_valid_o           (),
    .dbg_dirty_o           (),
    .cpu_req2_valid_i      (p1_req_valid_i),
    .cpu_req2_ready_o      (p1_req_ready_o),
    .cpu_req2_i            (p1_req),
    .cpu_req2_id_i         (p1_req_id_i),
    .cpu_req2_epoch_i      (p1_req_epoch_i),
    .cpu_rsp2_valid_o      (p1_rsp_valid_o),
    .cpu_rsp2_ready_i      (p1_rsp_ready_i),
    .cpu_rsp2_o            (p1_rsp),
    .cpu_rsp2_id_o         (p1_rsp_id_o),
    .cpu_rsp2_epoch_o      (p1_rsp_epoch_o),
    .cpu_rsp2_line_valid_o (p1_rsp_line_valid_o),
    .cpu_rsp2_line_o       (),
    .cpu_rsp2_line_pa_o    (p1_rsp_line_pa_o),
    .o_st_wr_valid         (ev_st_wr_valid_o),
    .o_st_wr_pa            (ev_st_wr_pa_o),
    .o_snoop_busy_o        ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

endmodule

`resetall
