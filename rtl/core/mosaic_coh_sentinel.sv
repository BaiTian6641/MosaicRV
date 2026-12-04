// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_coh_sentinel.sv -- Live Silicon Dual-Rail Coherence & Safety Sentinel.
//
// Continuously checks runtime hardware invariants across all `NUM_BANKS` L2
// banks and asserts a same-cycle external bus clamp (`sentinel_fault_o` /
// `bus_clamp_o`) on any violation:
//   1. SWMR invariant (`bank_swmr_ok_i[b] == 0`): TRUNK owner + other sharer.
//   2. Domain isolation (`bank_dom_ok_i[b] == 0`): cross-domain quantum/tpl.
//   3. MoXOR-RAS mirror / ECC integrity (`bank_ras_uncorr_i[b] == 1`).
//   4. MSHR bounded-progress watchdog (`bank_mshr_active_i[b]` stuck for
//      >= `wdg_limit_i` cycles).
//   5. Tag / PRCT control parity errors (`bank_tag_parity_err_i[b]`,
//      `bank_prct_parity_err_i[b]`).
//   6. Dual-rail self-checking fault latch (`fault_q` / `fault_inv_q`) with
//      totally self-checking dual-rail output `err_dr_o` (`2'b01` healthy,
//      `2'b10`/`2'b00`/`2'b11` FAULT). Any 1-bit SEU into either latch rail
//      clamps the bus on the exact same cycle.
//
// Negative-Control Mutant (NEVER defined in production builds):
//   - MOSAIC_SENTINEL_MUTANT_SUPPRESS_CLAMP
// ============================================================================

`ifndef MOSAIC_COH_SENTINEL_SV_
`define MOSAIC_COH_SENTINEL_SV_

`default_nettype none

module mosaic_coh_sentinel #(
    parameter int unsigned NUM_BANKS = 4,
    parameter int unsigned WDG_W     = 12
) (
    input  logic                    clk_i,
    input  logic                    safety_rst_n_i, // Active-low cold safety reset

    // Enable & runtime watchdog threshold
    input  logic                    sentinel_en_i,
    input  logic [WDG_W-1:0]        wdg_limit_i,

    // Live per-bank invariant monitor taps from mosaic_l2_coh_dir
    input  logic [NUM_BANKS-1:0]    bank_swmr_ok_i,
    input  logic [NUM_BANKS-1:0]    bank_dom_ok_i,
    input  logic [NUM_BANKS-1:0]    bank_ras_uncorr_i,
    input  logic [NUM_BANKS-1:0]    bank_mshr_active_i,
    input  logic [NUM_BANKS-1:0]    bank_tag_parity_err_i,
    input  logic [NUM_BANKS-1:0]    bank_prct_parity_err_i,

    // Online BIST / fault-injection hooks
    input  logic                    inj_fault_en_i,
    input  logic [2:0]              inj_fault_sel_i,
    input  logic                    inj_dualrail_seu_i,

    // Same-cycle fault & bus clamp outputs (-> mosaic_trimode_dcls_ctrl.ecc_dbe_i)
    output logic                    sentinel_fault_o,
    output logic                    bus_clamp_o,
    output logic [1:0]              err_dr_o,          // 2'b01 healthy; 2'b10/00/11 FAULT
    output logic [7:0]              fault_cause_mask_o,// Bit0..7 latched cause mask
    output logic [NUM_BANKS-1:0]    fault_bank_mask_o,
    output logic [31:0]             fault_cnt_o
`ifdef FORMAL
    ,
    output logic                    f_fault_q_o,
    output logic                    f_fault_inv_q_o,
    output logic [NUM_BANKS-1:0]    f_wdg_expired_o
`endif
);

  // Dual-rail sticky fault latch (keep prevents synthesis from merging complement rail)
  (* keep = "true" *) logic fault_q;
  (* keep = "true" *) logic fault_inv_q;

  logic [WDG_W-1:0]     wdg_cnt_q [0:NUM_BANKS-1];
  logic [NUM_BANKS-1:0] wdg_expired_c;
  logic [7:0]           live_cause_c;
  logic [NUM_BANKS-1:0] live_bank_mask_c;
  logic                 live_any_fault_c;
  logic                 dualrail_err_c;
  logic                 eff_fault_c;

  logic [7:0]           cause_mask_q;
  logic [NUM_BANKS-1:0] bank_mask_q;
  logic [31:0]          fault_cnt_q;

  // Per-bank MSHR bounded-progress watchdog & invariant evaluation
  always_comb begin : comb_sentinel_eval
    logic [WDG_W-1:0] eff_limit;
    eff_limit        = (wdg_limit_i == {WDG_W{1'b0}}) ? {{(WDG_W-1){1'b0}}, 1'b1} : wdg_limit_i;
    wdg_expired_c    = {NUM_BANKS{1'b0}};
    live_cause_c     = 8'd0;
    live_bank_mask_c = {NUM_BANKS{1'b0}};

    for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
      logic b_swmr_v;
      logic b_dom_v;
      logic b_ras_v;
      logic b_wdg_v;
      logic b_tagp_v;
      logic b_prctp_v;

      b_swmr_v  = !bank_swmr_ok_i[b];
      b_dom_v   = !bank_dom_ok_i[b];
      b_ras_v   = bank_ras_uncorr_i[b];
      b_wdg_v   = bank_mshr_active_i[b] && (wdg_cnt_q[b] >= eff_limit);
      b_tagp_v  = bank_tag_parity_err_i[b];
      b_prctp_v = bank_prct_parity_err_i[b];

      wdg_expired_c[b] = b_wdg_v;

      if (sentinel_en_i) begin
        if (b_swmr_v)        live_cause_c[0] = 1'b1;
        if (b_dom_v)         live_cause_c[1] = 1'b1;
        if (b_ras_v)         live_cause_c[2] = 1'b1;
        if (wdg_expired_c[b]) live_cause_c[3] = 1'b1;
        if (b_tagp_v)        live_cause_c[4] = 1'b1;
        if (b_prctp_v)       live_cause_c[5] = 1'b1;
        if (b_swmr_v || b_dom_v || b_ras_v || wdg_expired_c[b] || b_tagp_v || b_prctp_v) begin
          live_bank_mask_c[b] = 1'b1;
        end
      end
    end

    // Dual-rail self-check: healthy iff fault_q == 0 && fault_inv_q == 1
    dualrail_err_c = (fault_q == fault_inv_q) || inj_dualrail_seu_i;
    if (dualrail_err_c) begin
      live_cause_c[6] = 1'b1;
    end

    // Online BIST fault injection
    if (sentinel_en_i && inj_fault_en_i) begin
      live_cause_c[7]               = 1'b1;
      live_cause_c[inj_fault_sel_i] = 1'b1;
    end

    live_any_fault_c = (|live_cause_c);
    eff_fault_c      = fault_q || !fault_inv_q || live_any_fault_c;
  end

  always_ff @(posedge clk_i or negedge safety_rst_n_i) begin : ff_sentinel_state
    if (!safety_rst_n_i) begin
      fault_q      <= 1'b0;
      fault_inv_q  <= 1'b1;
      cause_mask_q <= 8'd0;
      bank_mask_q  <= {NUM_BANKS{1'b0}};
      fault_cnt_q  <= 32'd0;
      for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
        wdg_cnt_q[b] <= {WDG_W{1'b0}};
      end
    end else begin
      for (int unsigned b = 0; b < NUM_BANKS; b = b + 1) begin
        if (sentinel_en_i && bank_mshr_active_i[b]) begin
          if (wdg_cnt_q[b] != {WDG_W{1'b1}}) begin
            wdg_cnt_q[b] <= wdg_cnt_q[b] + {{(WDG_W-1){1'b0}}, 1'b1};
          end
        end else begin
          wdg_cnt_q[b] <= {WDG_W{1'b0}};
        end
      end

      if (eff_fault_c) begin
        fault_q      <= 1'b1;
        fault_inv_q  <= 1'b0;
        cause_mask_q <= cause_mask_q | live_cause_c;
        bank_mask_q  <= bank_mask_q  | live_bank_mask_c;
        if (live_any_fault_c) begin
          fault_cnt_q <= fault_cnt_q + 32'd1;
        end
      end
    end
  end

`ifdef MOSAIC_SENTINEL_MUTANT_SUPPRESS_CLAMP
  // Negative-control mutant: fails to clamp bus on detected sentinel fault!
  assign sentinel_fault_o = 1'b0;
  assign bus_clamp_o      = 1'b0;
  assign err_dr_o         = 2'b01;
`else
  assign sentinel_fault_o = eff_fault_c;
  assign bus_clamp_o      = eff_fault_c;
  // TSC dual-rail output: 2'b01 strictly healthy, 2'b10 latched fault, 2'b00/11 rail SEU
  assign err_dr_o         = dualrail_err_c ? 2'b11 :
                            (eff_fault_c   ? 2'b10 : 2'b01);
`endif

  assign fault_cause_mask_o = cause_mask_q | live_cause_c;
  assign fault_bank_mask_o  = bank_mask_q  | live_bank_mask_c;
  assign fault_cnt_o        = fault_cnt_q;

`ifdef FORMAL
  assign f_fault_q_o     = fault_q;
  assign f_fault_inv_q_o = fault_inv_q;
  assign f_wdg_expired_o = wdg_expired_c;
`endif

endmodule : mosaic_coh_sentinel

`default_nettype wire
`endif // MOSAIC_COH_SENTINEL_SV_
