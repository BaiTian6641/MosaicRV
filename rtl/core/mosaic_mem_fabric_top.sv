// ============================================================================
// mosaic_mem_fabric_top -- the standalone memory-QoS fabric wrapper (I-062).
//
// This is the integration boundary the core's `dmem` arbiter is replaced with
// (the exact cutover is the proposal that accompanies this module): the four
// masters the core mux arbitrates today -- the data-side page-table walker,
// the instruction-side walker, the L1 data cache path, the vector engine --
// become the fabric's producer lanes, and the single outstanding, tagless
// external port is unchanged. What the wrapper adds over instantiating
// `mosaic_mem_fabric` directly is the one piece of glue the core should not
// have to write:
//
//   * the **dc path origin split**. The dc path's memory side carries both
//     demand traffic (refills, writeback beats, MMIO/store/AMO bypasses) and
//     prefetch line beats; with the origin sideband (the `dc_req_pf_i` /
//     `dc_req_tag_i` pair the line path now exports) a prefetch beat enters
//     the PREFETCH class and everything else enters SCALAR. The two lanes are
//     mutually exclusive every cycle -- the dc path presents at most one
//     request -- so exactly one admission is offered and there is no double
//     admission. Only already-eligible work is queued: the fabric classifies
//     and queues what the producers present, and changes no semantics.
//   * the **egress fan-in**. Responses return per lane; the dc egress carries
//     both SCALAR and PREFETCH responses (the line bridge assembles the line),
//     tagged with the prefetch id so the locality path can account for it.
//   * the observation fan-out, flattened per class and per bank.
//
// Nothing here has a policy of its own: qos_en and the geometry are the
// fabric's; the wrapper's only decisions are the lane mapping above, which is
// the identity of the request, not a scheduling choice.
// ============================================================================

`default_nettype none
`resetall

`ifndef MOSAIC_MEM_FABRIC_TOP_SV_
`define MOSAIC_MEM_FABRIC_TOP_SV_

`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"

module mosaic_mem_fabric_top #(
  parameter int unsigned NBANKS       = 4,
  parameter int unsigned BANK_DEPTH   = 4,
  parameter int unsigned BANK_SEL_LSB = 3,
  parameter int unsigned QDEPTH       = 4,
  parameter int unsigned AGE_LIMIT    = 32,
  parameter int unsigned D_MAX        = 4,
  parameter int unsigned TAGW         = 8,
  parameter int unsigned Q_WALK       = 1,
  parameter int unsigned Q_SCALAR     = 4,
  parameter int unsigned Q_PREFETCH   = 1,
  parameter int unsigned Q_BULK       = 2,
  localparam int unsigned LANES       = 5,
  localparam int unsigned EGR         = 4,
  localparam int unsigned N           = 4
) (
    input  logic clk,
    input  logic rst,

    // The policy selector: 1 = the fabric rule, 0 = the naive control.
    input  logic                           qos_en_i,

    // ------------------------------------------------- walk lane, data side
    input  logic                           ptw_req_valid_i,
    output logic                           ptw_req_ready_o,
    input  mosaic_uop_pkg::mem_req_t       ptw_req_i,
    output logic                           ptw_rsp_valid_o,
    input  logic                           ptw_rsp_ready_i,
    output mosaic_uop_pkg::mem_rsp_t       ptw_rsp_o,

    // --------------------------------------------- walk lane, instruction side
    input  logic                           iptw_req_valid_i,
    output logic                           iptw_req_ready_o,
    input  mosaic_uop_pkg::mem_req_t       iptw_req_i,
    output logic                           iptw_rsp_valid_o,
    input  logic                           iptw_rsp_ready_i,
    output mosaic_uop_pkg::mem_rsp_t       iptw_rsp_o,

    // ------------------------------------------------ dc path (both origins)
    // `dc_req_pf_i` / `dc_req_tag_i` are the line path's origin sideband: 1 =
    // this beat belongs to a prefetch line read carrying the tag (the
    // prefetcher's id), 0 = demand. `dc_pf_cancel_*` withdraws queued beats of
    // a cancelled prefetch line. Under the serialized line bridge a cancelled
    // line has at most one beat past the bridge, and that beat completes and
    // is absorbed there, so this withdrawal is a no-op in the shipping wiring
    // -- it is carried for a line path that ever goes multi-beat outstanding,
    // and the standalone driver exercises it directly.
    input  logic                           dc_req_valid_i,
    output logic                           dc_req_ready_o,
    input  mosaic_uop_pkg::mem_req_t       dc_req_i,
    input  logic                           dc_req_pf_i,
    input  logic [TAGW-1:0]                dc_req_tag_i,
    input  logic                           dc_pf_cancel_valid_i,
    input  logic [TAGW-1:0]                dc_pf_cancel_tag_i,
    output logic                           dc_rsp_valid_o,
    input  logic                           dc_rsp_ready_i,
    output mosaic_uop_pkg::mem_rsp_t       dc_rsp_o,
    // The dc egress's class/tag sidebands: evidence that a response routed to
    // the cache path is the demand or the prefetch beat it belongs to.
    output logic                           dc_rsp_pf_o,
    output logic [TAGW-1:0]                dc_rsp_tag_o,

    // ------------------------------------------------- vector lane (bulk)
    input  logic                           vec_req_valid_i,
    output logic                           vec_req_ready_o,
    input  mosaic_uop_pkg::mem_req_t       vec_req_i,
    output logic                           vec_rsp_valid_o,
    input  logic                           vec_rsp_ready_i,
    output mosaic_uop_pkg::mem_rsp_t       vec_rsp_o,

    // -------------------------------- the external port: single outstanding,
    // tagless -- the core's `dmem`, unchanged. The serialized limit of the
    // bank layer is stated by this port, not papered over: one transaction in
    // service at a time, whatever the bank queues hold.
    output logic                           dmem_req_valid_o,
    input  logic                           dmem_req_ready_i,
    output mosaic_uop_pkg::mem_req_t       dmem_req_o,
    input  logic                           dmem_rsp_valid_i,
    output logic                           dmem_rsp_ready_o,
    input  mosaic_uop_pkg::mem_rsp_t       dmem_rsp_i,

    // ---------------------------------------------------------- counters
    output logic [31:0]                    o_grant_ctr,
    output logic [31:0]                    o_escape_ctr,
    output logic [31:0]                    o_accept_ctr,
    output logic [31:0]                    o_refuse_ctr,
    output logic [31:0]                    o_cancel_ctr,
    output logic [31:0]                    o_drain_ctr,
    output logic [31:0]                    o_drop_ctr,
    output logic [31:0]                    o_ret_ctr,
    output logic [31:0]                    o_stall_ctr,
    output logic [31:0]                    o_idle_ctr,
    output logic [31:0]                    o_live_ctr,
    output logic [31:0]                    o_busy_run_max,
    output logic                           o_assumption_violated,

    // ------------------------------------------- policy observation (per class)
    output logic [31:0]                    o_used      [N],
    output logic [31:0]                    o_pend      [N],
    output logic [31:0]                    o_quota     [N],
    output logic [31:0]                    o_max_wait  [N],
    output logic [31:0]                    o_cls_grant [N],
    output logic [31:0]                    o_window_grants,
    output logic [31:0]                    o_window_index,

    // -------------------------------------------- bank observation (per bank)
    output logic [31:0]                    o_bank_cnt  [NBANKS],
    output logic [31:0]                    o_bank_push [NBANKS],
    output logic [31:0]                    o_bank_svc  [NBANKS],
    output logic [31:0]                    o_bank_maxw [NBANKS],

    // --------------------------------------------------- geometry read-back
    output logic [31:0]                    o_window,
    output logic [31:0]                    o_age_limit,
    output logic [31:0]                    o_d_max,
    output logic [31:0]                    o_qdepth,
    output logic [31:0]                    o_banks,
    output logic [31:0]                    o_bank_depth,
    output logic [31:0]                    o_bank_sel_lsb,
    output logic [31:0]                    o_classes,
    output logic [31:0]                    o_lanes
);

  localparam int unsigned CLSW = 2;

  // ---------------------------------------------------------------- the lanes
  logic [LANES-1:0]                  lane_valid;
  logic [LANES-1:0]                  lane_ready;
  mosaic_uop_pkg::mem_req_t [LANES-1:0] lane_payload;
  logic [LANES-1:0][TAGW-1:0]        lane_tag;
  logic [LANES-1:0]                  lane_cancel;
  logic [LANES-1:0][TAGW-1:0]        lane_cancel_tag;

  logic [EGR-1:0]                    egr_valid;
  logic [EGR-1:0]                    egr_ready;
  mosaic_uop_pkg::mem_rsp_t [EGR-1:0] egr_rsp;
  logic [EGR-1:0][CLSW-1:0]          egr_cls;
  logic [EGR-1:0][TAGW-1:0]          egr_tag;

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_cls;
  assign unused_cls = ^{egr_cls[0], egr_cls[1], egr_cls[3], egr_tag[0], egr_tag[1], egr_tag[3]};
  /* verilator lint_on UNUSEDSIGNAL */

  // The dc origin split: the two lanes are exclusive because the dc path
  // presents at most one request per cycle (its own memory side is one port).
  always_comb begin
    lane_valid        = '0;
    lane_payload      = '0;
    lane_tag          = '0;
    lane_cancel       = '0;
    lane_cancel_tag   = '0;

    lane_valid[0]     = ptw_req_valid_i;            // WALK-D
    lane_payload[0]   = ptw_req_i;
    lane_valid[1]     = iptw_req_valid_i;           // WALK-I
    lane_payload[1]   = iptw_req_i;
    lane_valid[2]     = dc_req_valid_i && !dc_req_pf_i;   // SCALAR (demand)
    lane_payload[2]   = dc_req_i;
    lane_valid[3]     = dc_req_valid_i && dc_req_pf_i;    // PREFETCH (line beat)
    lane_payload[3]   = dc_req_i;
    lane_tag[3]       = dc_req_tag_i;
    lane_cancel[3]    = dc_pf_cancel_valid_i;
    lane_cancel_tag[3] = dc_pf_cancel_tag_i;
    lane_valid[4]     = vec_req_valid_i;            // BULK
    lane_payload[4]   = vec_req_i;
  end

  assign ptw_req_ready_o   = lane_ready[0];
  assign iptw_req_ready_o  = lane_ready[1];
  assign dc_req_ready_o    = dc_req_pf_i ? lane_ready[3] : lane_ready[2];
  assign vec_req_ready_o   = lane_ready[4];

  assign ptw_rsp_valid_o   = egr_valid[0];
  assign ptw_rsp_o         = egr_rsp[0];
  assign iptw_rsp_valid_o  = egr_valid[1];
  assign iptw_rsp_o        = egr_rsp[1];
  assign dc_rsp_valid_o    = egr_valid[2];
  assign dc_rsp_o          = egr_rsp[2];
  // A dc-egress response is a prefetch beat when its class says so; its tag is
  // the prefetch id (0 for demand).
  assign dc_rsp_pf_o       = (egr_cls[2] == 2'd2);
  assign dc_rsp_tag_o      = egr_tag[2];
  assign vec_rsp_valid_o   = egr_valid[3];
  assign vec_rsp_o         = egr_rsp[3];

  assign egr_ready = {vec_rsp_ready_i, dc_rsp_ready_i, iptw_rsp_ready_i,
                      ptw_rsp_ready_i};

  // ---------------------------------------------------------------- the fabric
  mosaic_mem_fabric #(
    .NBANKS       (NBANKS),
    .BANK_DEPTH   (BANK_DEPTH),
    .BANK_SEL_LSB (BANK_SEL_LSB),
    .QDEPTH       (QDEPTH),
    .AGE_LIMIT    (AGE_LIMIT),
    .D_MAX        (D_MAX),
    .TAGW         (TAGW),
    .Q_WALK       (Q_WALK),
    .Q_SCALAR     (Q_SCALAR),
    .Q_PREFETCH   (Q_PREFETCH),
    .Q_BULK       (Q_BULK)
  ) u_fabric (
    .clk            (clk),
    .rst            (rst),
    .qos_en         (qos_en_i),
    .req_valid      (lane_valid),
    .req_ready      (lane_ready),
    .req_payload    (lane_payload),
    .req_tag        (lane_tag),
    .req_cancel     (lane_cancel),
    .req_cancel_tag (lane_cancel_tag),
    .rsp_valid      (egr_valid),
    .rsp_ready      (egr_ready),
    .rsp_payload    (egr_rsp),
    .rsp_cls        (egr_cls),
    .rsp_tag        (egr_tag),
    .svc_valid      (dmem_req_valid_o),
    .svc_ready      (dmem_req_ready_i),
    .svc_req        (dmem_req_o),
    .ret_valid      (dmem_rsp_valid_i),
    .ret_ready      (dmem_rsp_ready_o),
    .ret_rsp        (dmem_rsp_i),
    .o_grant_ctr    (o_grant_ctr),
    .o_escape_ctr   (o_escape_ctr),
    .o_accept_ctr   (o_accept_ctr),
    .o_refuse_ctr   (o_refuse_ctr),
    .o_cancel_ctr   (o_cancel_ctr),
    .o_drain_ctr    (o_drain_ctr),
    .o_drop_ctr     (o_drop_ctr),
    .o_ret_ctr      (o_ret_ctr),
    .o_stall_ctr    (o_stall_ctr),
    .o_idle_ctr     (o_idle_ctr),
    .o_live_ctr     (o_live_ctr),
    .o_busy_run_max (o_busy_run_max),
    .o_assumption_violated (o_assumption_violated),
    .o_used         (o_used),
    .o_pend         (o_pend),
    .o_quota        (o_quota),
    .o_max_wait     (o_max_wait),
    .o_cls_grant    (o_cls_grant),
    .o_window_grants (o_window_grants),
    .o_window_index  (o_window_index),
    .o_bank_cnt     (o_bank_cnt),
    .o_bank_push    (o_bank_push),
    .o_bank_svc     (o_bank_svc),
    .o_bank_maxw    (o_bank_maxw),
    .o_window       (o_window),
    .o_age_limit    (o_age_limit),
    .o_d_max        (o_d_max),
    .o_qdepth       (o_qdepth),
    .o_banks        (o_banks),
    .o_bank_depth   (o_bank_depth),
    .o_bank_sel_lsb (o_bank_sel_lsb),
    .o_classes      (o_classes),
    .o_lanes        (o_lanes)
  );

endmodule

`endif  // MOSAIC_MEM_FABRIC_TOP_SV_
`resetall
