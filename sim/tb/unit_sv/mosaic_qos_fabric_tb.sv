// ============================================================================
// Simulation wrapper for the memory QoS fabric case (I-062 composition).
//
// The wrapper adds no timing and no policy of its own: it flattens
// `mosaic_mem_fabric_top` -- the four producer masters (data walk, instruction
// walk, dc path with its prefetch origin sideband, vector) and the single
// outstanding tagless external port -- into 32-bit-convention driver pins, so
// the C++ driver contains no geometry. The DUT's own geometry is read back on
// the `o_*` ports; a drift between the wrapper's fixed pin widths and the
// module's parameters is a runtime failure in the driver, not a silent
// truncation.
//
// There is no clock generation, no reset generation and no `$display` in here;
// the C++ side owns all three, per sim/common/sim_common.h.
// ============================================================================

`default_nettype none
`resetall

/* verilator lint_off UNUSEDSIGNAL */

module mosaic_qos_fabric_tb (
    input  logic        clk,
    input  logic        rst,
    input  logic        qos_en_i,

    // ------------------------------------------------- walk lane, data side
    input  logic        ptw_req_valid_i,
    output logic        ptw_req_ready_o,
    input  logic [63:0] ptw_req_addr_i,
    input  logic [2:0]  ptw_req_size_i,
    output logic        ptw_rsp_valid_o,
    input  logic        ptw_rsp_ready_i,
    output logic [63:0] ptw_rsp_rdata_o,
    output logic        ptw_rsp_fault_o,

    // --------------------------------------------- walk lane, instruction side
    input  logic        iptw_req_valid_i,
    output logic        iptw_req_ready_o,
    input  logic [63:0] iptw_req_addr_i,
    input  logic [2:0]  iptw_req_size_i,
    output logic        iptw_rsp_valid_o,
    input  logic        iptw_rsp_ready_i,
    output logic [63:0] iptw_rsp_rdata_o,
    output logic        iptw_rsp_fault_o,

    // ------------------------------------------------ dc path (both origins)
    input  logic        dc_req_valid_i,
    output logic        dc_req_ready_o,
    input  logic [63:0] dc_req_addr_i,
    input  logic [2:0]  dc_req_size_i,
    input  logic        dc_req_we_i,
    input  logic [7:0]  dc_req_wstrb_i,
    input  logic [63:0] dc_req_wdata_i,
    input  logic        dc_req_pf_i,
    input  logic [7:0]  dc_req_tag_i,
    input  logic        dc_pf_cancel_valid_i,
    input  logic [7:0]  dc_pf_cancel_tag_i,
    output logic        dc_rsp_valid_o,
    input  logic        dc_rsp_ready_i,
    output logic [63:0] dc_rsp_rdata_o,
    output logic        dc_rsp_fault_o,
    output logic        dc_rsp_pf_o,
    output logic [7:0]  dc_rsp_tag_o,

    // ------------------------------------------------- vector lane (bulk)
    input  logic        vec_req_valid_i,
    output logic        vec_req_ready_o,
    input  logic [63:0] vec_req_addr_i,
    input  logic [2:0]  vec_req_size_i,
    input  logic        vec_req_we_i,
    input  logic [7:0]  vec_req_wstrb_i,
    input  logic [63:0] vec_req_wdata_i,
    output logic        vec_rsp_valid_o,
    input  logic        vec_rsp_ready_i,
    output logic [63:0] vec_rsp_rdata_o,
    output logic        vec_rsp_fault_o,

    // -------------------------------- the external port: single outstanding
    output logic        dmem_req_valid_o,
    input  logic        dmem_req_ready_i,
    output logic        dmem_req_we_o,
    output logic [63:0] dmem_req_addr_o,
    output logic [2:0]  dmem_req_size_o,
    output logic [7:0]  dmem_req_wstrb_o,
    output logic [63:0] dmem_req_wdata_o,
    input  logic        dmem_rsp_valid_i,
    output logic        dmem_rsp_ready_o,
    input  logic [63:0] dmem_rsp_rdata_i,
    input  logic        dmem_rsp_fault_i,

    // -------------------------------------------------------------- counters
    output logic [31:0] o_grant_ctr_o,
    output logic [31:0] o_escape_ctr_o,
    output logic [31:0] o_accept_ctr_o,
    output logic [31:0] o_refuse_ctr_o,
    output logic [31:0] o_cancel_ctr_o,
    output logic [31:0] o_drain_ctr_o,
    output logic [31:0] o_drop_ctr_o,
    output logic [31:0] o_ret_ctr_o,
    output logic [31:0] o_stall_ctr_o,
    output logic [31:0] o_idle_ctr_o,
    output logic [31:0] o_live_ctr_o,
    output logic [31:0] o_busy_run_max_o,
    output logic        o_assumption_violated_o,

    // -------------------------------------------- policy observation (per class)
    output logic [31:0] o_used0_o,
    output logic [31:0] o_used1_o,
    output logic [31:0] o_used2_o,
    output logic [31:0] o_used3_o,
    output logic [31:0] o_pend0_o,
    output logic [31:0] o_pend1_o,
    output logic [31:0] o_pend2_o,
    output logic [31:0] o_pend3_o,
    output logic [31:0] o_maxw0_o,
    output logic [31:0] o_maxw1_o,
    output logic [31:0] o_maxw2_o,
    output logic [31:0] o_maxw3_o,
    output logic [31:0] o_quota0_o,
    output logic [31:0] o_quota1_o,
    output logic [31:0] o_quota2_o,
    output logic [31:0] o_quota3_o,
    output logic [31:0] o_clsgrant0_o,
    output logic [31:0] o_clsgrant1_o,
    output logic [31:0] o_clsgrant2_o,
    output logic [31:0] o_clsgrant3_o,

    // -------------------------------------------- bank observation (per bank)
    output logic [31:0] o_bankcnt0_o,
    output logic [31:0] o_bankcnt1_o,
    output logic [31:0] o_bankcnt2_o,
    output logic [31:0] o_bankcnt3_o,
    output logic [31:0] o_banksvc0_o,
    output logic [31:0] o_banksvc1_o,
    output logic [31:0] o_banksvc2_o,
    output logic [31:0] o_banksvc3_o,
    output logic [31:0] o_bankmaxw0_o,
    output logic [31:0] o_bankmaxw1_o,
    output logic [31:0] o_bankmaxw2_o,
    output logic [31:0] o_bankmaxw3_o,

    // -------------------------------------------------- geometry read-back
    output logic [31:0] o_window_o,
    output logic [31:0] o_age_limit_o,
    output logic [31:0] o_d_max_o,
    output logic [31:0] o_qdepth_o,
    output logic [31:0] o_banks_o,
    output logic [31:0] o_bank_depth_o,
    output logic [31:0] o_bank_sel_lsb_o,
    output logic [31:0] o_window_grants_o,
    output logic [31:0] o_window_index_o
);

  localparam int unsigned NBANKS = 4;
  localparam int unsigned N      = 4;

  mosaic_uop_pkg::mem_req_t ptw_req;
  mosaic_uop_pkg::mem_req_t iptw_req;
  mosaic_uop_pkg::mem_req_t dc_req;
  mosaic_uop_pkg::mem_req_t vec_req;
  mosaic_uop_pkg::mem_req_t dmem_req;
  mosaic_uop_pkg::mem_rsp_t ptw_rsp;
  mosaic_uop_pkg::mem_rsp_t iptw_rsp;
  mosaic_uop_pkg::mem_rsp_t dc_rsp;
  mosaic_uop_pkg::mem_rsp_t vec_rsp;
  mosaic_uop_pkg::mem_rsp_t dmem_rsp;

  logic [31:0] used_flat      [N];
  logic [31:0] pend_flat      [N];
  logic [31:0] maxw_flat      [N];
  logic [31:0] quota_flat     [N];
  logic [31:0] clsgrant_flat  [N];
  logic [31:0] bankcnt_flat   [NBANKS];
  logic [31:0] banksvc_flat   [NBANKS];
  logic [31:0] bankmaxw_flat  [NBANKS];

  always_comb begin
    ptw_req = '0;
    ptw_req.we     = 1'b0;
    ptw_req.addr   = ptw_req_addr_i;
    ptw_req.size   = ptw_req_size_i;
    ptw_req.wstrb  = 8'h00;
    ptw_req.wdata  = 64'h0;
    ptw_req.amo    = 1'b0;
    ptw_req.amo_op = mosaic_pkg::AMO_ADD;
    ptw_req.aq     = 1'b0;
    ptw_req.rl     = 1'b0;

    iptw_req = '0;
    iptw_req.we     = 1'b0;
    iptw_req.addr   = iptw_req_addr_i;
    iptw_req.size   = iptw_req_size_i;
    iptw_req.wstrb  = 8'h00;
    iptw_req.wdata  = 64'h0;
    iptw_req.amo    = 1'b0;
    iptw_req.amo_op = mosaic_pkg::AMO_ADD;
    iptw_req.aq     = 1'b0;
    iptw_req.rl     = 1'b0;

    dc_req = '0;
    dc_req.we     = dc_req_we_i;
    dc_req.addr   = dc_req_addr_i;
    dc_req.size   = dc_req_size_i;
    dc_req.wstrb  = dc_req_wstrb_i;
    dc_req.wdata  = dc_req_wdata_i;
    dc_req.amo    = 1'b0;
    dc_req.amo_op = mosaic_pkg::AMO_ADD;
    dc_req.aq     = 1'b0;
    dc_req.rl     = 1'b0;

    vec_req = '0;
    vec_req.we     = vec_req_we_i;
    vec_req.addr   = vec_req_addr_i;
    vec_req.size   = vec_req_size_i;
    vec_req.wstrb  = vec_req_wstrb_i;
    vec_req.wdata  = vec_req_wdata_i;
    vec_req.amo    = 1'b0;
    vec_req.amo_op = mosaic_pkg::AMO_ADD;
    vec_req.aq     = 1'b0;
    vec_req.rl     = 1'b0;
  end

  mosaic_mem_fabric_top #(
    .NBANKS       (NBANKS),
    .BANK_DEPTH   (4),
    .BANK_SEL_LSB (3),
    .QDEPTH       (4),
    .AGE_LIMIT    (32),
    .D_MAX        (4)
  ) u_top (
    .clk            (clk),
    .rst            (rst),
    .qos_en_i       (qos_en_i),
    .ptw_req_valid_i (ptw_req_valid_i),
    .ptw_req_ready_o (ptw_req_ready_o),
    .ptw_req_i      (ptw_req),
    .ptw_rsp_valid_o (ptw_rsp_valid_o),
    .ptw_rsp_ready_i (ptw_rsp_ready_i),
    .ptw_rsp_o      (ptw_rsp),
    .iptw_req_valid_i (iptw_req_valid_i),
    .iptw_req_ready_o (iptw_req_ready_o),
    .iptw_req_i     (iptw_req),
    .iptw_rsp_valid_o (iptw_rsp_valid_o),
    .iptw_rsp_ready_i (iptw_rsp_ready_i),
    .iptw_rsp_o     (iptw_rsp),
    .dc_req_valid_i (dc_req_valid_i),
    .dc_req_ready_o (dc_req_ready_o),
    .dc_req_i       (dc_req),
    .dc_req_pf_i    (dc_req_pf_i),
    .dc_req_tag_i   (dc_req_tag_i),
    .dc_pf_cancel_valid_i (dc_pf_cancel_valid_i),
    .dc_pf_cancel_tag_i   (dc_pf_cancel_tag_i),
    .dc_rsp_valid_o (dc_rsp_valid_o),
    .dc_rsp_ready_i (dc_rsp_ready_i),
    .dc_rsp_o       (dc_rsp),
    .dc_rsp_pf_o    (dc_rsp_pf_o),
    .dc_rsp_tag_o   (dc_rsp_tag_o),
    .vec_req_valid_i (vec_req_valid_i),
    .vec_req_ready_o (vec_req_ready_o),
    .vec_req_i      (vec_req),
    .vec_rsp_valid_o (vec_rsp_valid_o),
    .vec_rsp_ready_i (vec_rsp_ready_i),
    .vec_rsp_o      (vec_rsp),
    .dmem_req_valid_o (dmem_req_valid_o),
    .dmem_req_ready_i (dmem_req_ready_i),
    .dmem_req_o     (dmem_req),
    .dmem_rsp_valid_i (dmem_rsp_valid_i),
    .dmem_rsp_ready_o (dmem_rsp_ready_o),
    .dmem_rsp_i     (dmem_rsp),
    .o_grant_ctr    (o_grant_ctr_o),
    .o_escape_ctr   (o_escape_ctr_o),
    .o_accept_ctr   (o_accept_ctr_o),
    .o_refuse_ctr   (o_refuse_ctr_o),
    .o_cancel_ctr   (o_cancel_ctr_o),
    .o_drain_ctr    (o_drain_ctr_o),
    .o_drop_ctr     (o_drop_ctr_o),
    .o_ret_ctr      (o_ret_ctr_o),
    .o_stall_ctr    (o_stall_ctr_o),
    .o_idle_ctr     (o_idle_ctr_o),
    .o_live_ctr     (o_live_ctr_o),
    .o_busy_run_max (o_busy_run_max_o),
    .o_assumption_violated (o_assumption_violated_o),
    .o_used         (used_flat),
    .o_pend         (pend_flat),
    .o_quota        (quota_flat),
    .o_max_wait     (maxw_flat),
    .o_cls_grant    (clsgrant_flat),
    .o_window_grants (o_window_grants_o),
    .o_window_index  (o_window_index_o),
    .o_bank_cnt     (bankcnt_flat),
    .o_bank_push    (),
    .o_bank_svc     (banksvc_flat),
    .o_bank_maxw    (bankmaxw_flat),
    .o_window       (o_window_o),
    .o_age_limit    (o_age_limit_o),
    .o_d_max        (o_d_max_o),
    .o_qdepth       (o_qdepth_o),
    .o_banks        (o_banks_o),
    .o_bank_depth   (o_bank_depth_o),
    .o_bank_sel_lsb (o_bank_sel_lsb_o),
    .o_classes      (),
    .o_lanes        ()
  );

  always_comb begin
    ptw_rsp_rdata_o  = ptw_rsp.rdata;
    ptw_rsp_fault_o  = ptw_rsp.fault;
    iptw_rsp_rdata_o = iptw_rsp.rdata;
    iptw_rsp_fault_o = iptw_rsp.fault;
    dc_rsp_rdata_o   = dc_rsp.rdata;
    dc_rsp_fault_o   = dc_rsp.fault;
    vec_rsp_rdata_o  = vec_rsp.rdata;
    vec_rsp_fault_o  = vec_rsp.fault;
    dmem_req_we_o    = dmem_req.we;
    dmem_req_addr_o  = dmem_req.addr;
    dmem_req_size_o  = dmem_req.size;
    dmem_req_wstrb_o = dmem_req.wstrb;
    dmem_req_wdata_o = dmem_req.wdata;
  end

  assign o_used0_o = used_flat[0];
  assign o_used1_o = used_flat[1];
  assign o_used2_o = used_flat[2];
  assign o_used3_o = used_flat[3];
  assign o_pend0_o = pend_flat[0];
  assign o_pend1_o = pend_flat[1];
  assign o_pend2_o = pend_flat[2];
  assign o_pend3_o = pend_flat[3];
  assign o_maxw0_o = maxw_flat[0];
  assign o_maxw1_o = maxw_flat[1];
  assign o_maxw2_o = maxw_flat[2];
  assign o_maxw3_o = maxw_flat[3];
  assign o_quota0_o = quota_flat[0];
  assign o_quota1_o = quota_flat[1];
  assign o_quota2_o = quota_flat[2];
  assign o_quota3_o = quota_flat[3];
  assign o_clsgrant0_o = clsgrant_flat[0];
  assign o_clsgrant1_o = clsgrant_flat[1];
  assign o_clsgrant2_o = clsgrant_flat[2];
  assign o_clsgrant3_o = clsgrant_flat[3];
  assign o_bankcnt0_o = bankcnt_flat[0];
  assign o_bankcnt1_o = bankcnt_flat[1];
  assign o_bankcnt2_o = bankcnt_flat[2];
  assign o_bankcnt3_o = bankcnt_flat[3];
  assign o_banksvc0_o = banksvc_flat[0];
  assign o_banksvc1_o = banksvc_flat[1];
  assign o_banksvc2_o = banksvc_flat[2];
  assign o_banksvc3_o = banksvc_flat[3];
  assign o_bankmaxw0_o = bankmaxw_flat[0];
  assign o_bankmaxw1_o = bankmaxw_flat[1];
  assign o_bankmaxw2_o = bankmaxw_flat[2];
  assign o_bankmaxw3_o = bankmaxw_flat[3];

  assign dmem_rsp.rdata = dmem_rsp_rdata_i;
  assign dmem_rsp.fault = dmem_rsp_fault_i;

endmodule : mosaic_qos_fabric_tb

/* verilator lint_on UNUSEDSIGNAL */

`default_nettype wire
