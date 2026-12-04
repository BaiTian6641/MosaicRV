// ============================================================================
// formal/jtag_dtm_cdc_and_aia.sv
//
// SymbiYosys formal verification harness proving:
//   Part A -- IEEE 1149.1 JTAG DTM Async Toggle CDC Bridge (mosaic_jtag_dtm):
//     CDC-P1: 7-stage toggle ring monotonicity (<= 1 transition in flight;
//             no request drop or double-launch across arbitrary tck/sys ratios)
//     CDC-P2: Request payload stability across CDC boundary & exact DMI handoff
//     CDC-P3: Response ack toggle guarantee & response payload stability
//     CDC-P4: Overrun safety (UPDATE_DR while busy latches dmistat=3 without
//             corrupting in-flight request payload)
//   Part B -- AIA IMSIC Priority, Guest Routing & Claim Conservation (mosaic_imsic):
//     AIA-P1: Minor ID 0 hardwired zero in all M/S/Guest interrupt files
//     AIA-P2: Highest-priority lowest-ID optimality & eithreshold filtering
//     AIA-P3: eidelivery gating & zero-VM-Exit hgeip / vgein guest isolation
//     AIA-P4: Atomic xtopei claim conservation & concurrent MSI non-drop
//
// Kills 5 negative-control mutants:
//   - MOSAIC_DTM_MUTANT_OVERWRITE_BUSY
//   - MOSAIC_DTM_MUTANT_DROP_ACK
//   - MOSAIC_AIA_MUTANT_WRONG_PRIO
//   - MOSAIC_AIA_MUTANT_DROP_RACE_MSI
//   - MOSAIC_AIA_MUTANT_IGNORE_THRESH
// ============================================================================

`default_nettype none

module jtag_dtm_cdc_and_aia_harness #(
    parameter int unsigned ABITS     = 2,
    parameter int unsigned DATA_W    = 2,
    parameter int unsigned NUM_HARTS = 2,
    parameter int unsigned GEILEN    = 2,
    parameter int unsigned NUM_IDS   = 8,
    localparam int unsigned HART_W         = (NUM_HARTS > 1) ? $clog2(NUM_HARTS) : 1,
    localparam int unsigned FILES_PER_HART = 2 + GEILEN,
    localparam int unsigned FILE_IDX_W     = (FILES_PER_HART > 1) ? $clog2(FILES_PER_HART) : 1,
    localparam int unsigned TOTAL_FILES    = NUM_HARTS * FILES_PER_HART,
    localparam int unsigned TOTAL_FILE_W   = (TOTAL_FILES > 1) ? $clog2(TOTAL_FILES) : 1,
    localparam int unsigned ID_W           = (NUM_IDS > 1) ? $clog2(NUM_IDS) : 1
) (
    // Async clocks & active-low resets driven under multiclock $global_clock
    input  wire                        tck_i,
    input  wire                        trst_n_i,
    input  wire                        tms_i,
    input  wire                        tdi_i,

    input  wire                        sys_clk_i,
    input  wire                        sys_rst_n_i,

    // DMI slave response inputs to JTAG DTM
    input  wire                        dmi_req_ready_i,
    input  wire                        dmi_rsp_valid_i,
    input  wire [DATA_W-1:0]           dmi_rsp_data_i,
    input  wire [1:0]                  dmi_rsp_op_i,

    // AIA IMSIC stimulus inputs
    input  wire                        imsic_mmio_req_valid_i,
    input  wire                        imsic_mmio_req_we_i,
    input  wire [31:0]                 imsic_mmio_req_addr_i,
    input  wire [31:0]                 imsic_mmio_req_wdata_i,
    input  wire                        imsic_mmio_rsp_ready_i,

    input  wire                        imsic_csr_req_valid_i,
    input  wire [1:0]                  imsic_csr_req_op_i,
    input  wire [HART_W-1:0]           imsic_csr_req_hart_i,
    input  wire [FILE_IDX_W-1:0]       imsic_csr_req_file_i,
    input  wire [11:0]                 imsic_csr_req_iselect_i,
    input  wire [63:0]                 imsic_csr_req_wdata_i,

    input  wire                        imsic_topei_claim_valid_i,
    input  wire [HART_W-1:0]           imsic_topei_claim_hart_i,
    input  wire [FILE_IDX_W-1:0]       imsic_topei_claim_file_i,
    input  wire [NUM_HARTS*3-1:0]      imsic_vgein_flat_i
);

  // ------------------------------------------------ Instantiate JTAG DTM
  wire              tdo_o;
  wire              tdo_oe_o;
  wire              dmi_req_valid_o;
  wire [ABITS-1:0]  dmi_req_addr_o;
  wire [DATA_W-1:0] dmi_req_data_o;
  wire [1:0]        dmi_req_op_o;
  wire              dmi_rsp_ready_o;
  wire              dmi_hardreset_o;
  wire              dtm_busy_tck_o;
  wire [1:0]        dtm_dmistat_tck_o;
  wire              dtm_sys_busy_o;

`ifdef FORMAL
  wire [6:0]        f_cdc_chain;
  wire [1:0]        f_sys_state;
  wire [ABITS-1:0]  f_req_addr_tck;
  wire [DATA_W-1:0] f_req_data_tck;
  wire [1:0]        f_req_op_tck;
  wire [ABITS-1:0]  f_sys_req_addr;
  wire [DATA_W-1:0] f_sys_req_data;
  wire [1:0]        f_sys_req_op;
  wire [DATA_W-1:0] f_rsp_data_sys;
  wire [1:0]        f_rsp_op_sys;
  wire [3:0]        f_tap_state;
  wire [4:0]        f_ir;
  wire [1:0]        f_dmi_upd_op;
  wire              f_ack_arrived_tck;
`endif

  mosaic_jtag_dtm #(
      .ABITS    (ABITS),
      .DATA_W   (DATA_W),
      .RESET_IR (5'h11)
  ) u_dtm (
      .tck_i             (tck_i),
      .trst_n_i          (trst_n_i),
      .tms_i             (tms_i),
      .tdi_i             (tdi_i),
      .tdo_o             (tdo_o),
      .tdo_oe_o          (tdo_oe_o),
      .sys_clk_i         (sys_clk_i),
      .sys_rst_n_i       (sys_rst_n_i),
      .dmi_req_valid_o   (dmi_req_valid_o),
      .dmi_req_ready_i   (dmi_req_ready_i),
      .dmi_req_addr_o    (dmi_req_addr_o),
      .dmi_req_data_o    (dmi_req_data_o),
      .dmi_req_op_o      (dmi_req_op_o),
      .dmi_rsp_valid_i   (dmi_rsp_valid_i),
      .dmi_rsp_ready_o   (dmi_rsp_ready_o),
      .dmi_rsp_data_i    (dmi_rsp_data_i),
      .dmi_rsp_op_i      (dmi_rsp_op_i),
      .dmi_hardreset_o   (dmi_hardreset_o),
      .dtm_busy_tck_o    (dtm_busy_tck_o),
      .dtm_dmistat_tck_o (dtm_dmistat_tck_o),
      .dtm_sys_busy_o    (dtm_sys_busy_o)
`ifdef FORMAL
      ,
      .f_cdc_chain_o       (f_cdc_chain),
      .f_sys_state_o       (f_sys_state),
      .f_req_addr_tck_o    (f_req_addr_tck),
      .f_req_data_tck_o    (f_req_data_tck),
      .f_req_op_tck_o      (f_req_op_tck),
      .f_sys_req_addr_o    (f_sys_req_addr),
      .f_sys_req_data_o    (f_sys_req_data),
      .f_sys_req_op_o      (f_sys_req_op),
      .f_rsp_data_sys_o    (f_rsp_data_sys),
      .f_rsp_op_sys_o      (f_rsp_op_sys),
      .f_tap_state_o       (f_tap_state),
      .f_ir_o              (f_ir),
      .f_dmi_upd_op_o      (f_dmi_upd_op),
      .f_ack_arrived_tck_o (f_ack_arrived_tck)
`endif
  );

  // ------------------------------------------------ Instantiate AIA IMSIC
`ifndef FORMAL_DTM_ONLY
  wire                        imsic_mmio_req_ready_o;
  wire                        imsic_mmio_rsp_valid_o;
  wire [31:0]                 imsic_mmio_rsp_rdata_o;
  wire                        imsic_mmio_rsp_err_o;
  wire [63:0]                 imsic_csr_rsp_rdata_o;
  wire                        imsic_csr_rsp_illegal_o;
  wire [31:0]                 imsic_topei_claim_val_o;
  wire [NUM_HARTS-1:0]        imsic_irq_meip_o;
  wire [NUM_HARTS-1:0]        imsic_irq_seip_o;
  wire [NUM_HARTS-1:0]        imsic_irq_vseip_o;
  wire [NUM_HARTS*GEILEN-1:0] imsic_hgeip_flat_o;
  wire [NUM_HARTS*32-1:0]     imsic_mtopei_flat_o;
  wire [NUM_HARTS*32-1:0]     imsic_stopei_flat_o;
  wire [NUM_HARTS*32-1:0]     imsic_vstopei_flat_o;

`ifdef FORMAL
  wire [TOTAL_FILES*NUM_IDS-1:0] f_eip_flat;
  wire [TOTAL_FILES*NUM_IDS-1:0] f_eie_flat;
  wire [TOTAL_FILES-1:0]         f_eidelivery_flat;
  wire [TOTAL_FILES*ID_W-1:0]    f_eithresh_flat;
  wire [TOTAL_FILES*ID_W-1:0]    f_top_id_flat;
  wire [TOTAL_FILES-1:0]         f_deliver_flat;
  wire                           f_msi_set_en;
  wire [TOTAL_FILE_W-1:0]        f_msi_set_file;
  wire [ID_W-1:0]                f_msi_set_id;
  wire                           f_claim_en;
  wire [TOTAL_FILE_W-1:0]        f_claim_file;
  wire [ID_W-1:0]                f_claim_id;
  wire                           f_csr_is_eip;
`endif

  mosaic_imsic #(
      .NUM_HARTS (NUM_HARTS),
      .GEILEN    (GEILEN),
      .NUM_IDS   (NUM_IDS)
  ) u_imsic (
      .clk_i               (sys_clk_i),
      .rst_ni              (sys_rst_n_i),
      .mmio_req_valid_i    (imsic_mmio_req_valid_i),
      .mmio_req_ready_o    (imsic_mmio_req_ready_o),
      .mmio_req_we_i       (imsic_mmio_req_we_i),
      .mmio_req_addr_i     (imsic_mmio_req_addr_i),
      .mmio_req_wdata_i    (imsic_mmio_req_wdata_i),
      .mmio_rsp_valid_o    (imsic_mmio_rsp_valid_o),
      .mmio_rsp_ready_i    (imsic_mmio_rsp_ready_i),
      .mmio_rsp_rdata_o    (imsic_mmio_rsp_rdata_o),
      .mmio_rsp_err_o      (imsic_mmio_rsp_err_o),
      .csr_req_valid_i     (imsic_csr_req_valid_i),
      .csr_req_op_i        (imsic_csr_req_op_i),
      .csr_req_hart_i      (imsic_csr_req_hart_i),
      .csr_req_file_i      (imsic_csr_req_file_i),
      .csr_req_iselect_i   (imsic_csr_req_iselect_i),
      .csr_req_wdata_i     (imsic_csr_req_wdata_i),
      .csr_rsp_rdata_o     (imsic_csr_rsp_rdata_o),
      .csr_rsp_illegal_o   (imsic_csr_rsp_illegal_o),
      .topei_claim_valid_i (imsic_topei_claim_valid_i),
      .topei_claim_hart_i  (imsic_topei_claim_hart_i),
      .topei_claim_file_i  (imsic_topei_claim_file_i),
      .topei_claim_val_o   (imsic_topei_claim_val_o),
      .vgein_flat_i        (imsic_vgein_flat_i),
      .irq_meip_o          (imsic_irq_meip_o),
      .irq_seip_o          (imsic_irq_seip_o),
      .irq_vseip_o         (imsic_irq_vseip_o),
      .hgeip_flat_o        (imsic_hgeip_flat_o),
      .mtopei_flat_o       (imsic_mtopei_flat_o),
      .stopei_flat_o       (imsic_stopei_flat_o),
      .vstopei_flat_o      (imsic_vstopei_flat_o)
`ifdef FORMAL
      ,
      .f_eip_flat_o        (f_eip_flat),
      .f_eie_flat_o        (f_eie_flat),
      .f_eidelivery_flat_o (f_eidelivery_flat),
      .f_eithresh_flat_o   (f_eithresh_flat),
      .f_top_id_flat_o     (f_top_id_flat),
      .f_deliver_flat_o    (f_deliver_flat),
      .f_msi_set_en_o      (f_msi_set_en),
      .f_msi_set_file_o    (f_msi_set_file),
      .f_msi_set_id_o      (f_msi_set_id),
      .f_claim_en_o        (f_claim_en),
      .f_claim_file_o      (f_claim_file),
      .f_claim_id_o        (f_claim_id),
      .f_csr_is_eip_o      (f_csr_is_eip)
`endif
  );
`endif

`ifdef FORMAL
  // ==========================================================================
  // Global Multiclock Reset & Edge Constraints
  // ==========================================================================
  reg f_init = 1'b1;
  reg f_past_valid = 1'b0;

  always @($global_clock) begin
    if (f_init) begin
      assume (!trst_n_i && !sys_rst_n_i);
      assume (!tck_i && !sys_clk_i);
    end else begin
      assume (trst_n_i && sys_rst_n_i);
      // Allow arbitrary clock ratio & phase while ruling out zero-ps dual edge
      assume (!(($rose(tck_i) || $fell(tck_i)) && $rose(sys_clk_i)));
    end
    f_init       <= 1'b0;
    f_past_valid <= 1'b1;
  end

  // ==========================================================================
  // Part A: JTAG DTM Async 4-Phase Toggle CDC Safety & No-Drop Proof
  // ==========================================================================
  // f_cdc_chain = {req_toggle_tck, req_sync1_sys, req_sync2_sys,
  //                ack_toggle_sys, ack_sync1_tck, ack_sync2_tck, ack_seen_tck}
  wire [2:0] cdc_transitions =
      {2'd0, (f_cdc_chain[6] ^ f_cdc_chain[5])} +
      {2'd0, (f_cdc_chain[5] ^ f_cdc_chain[4])} +
      {2'd0, (f_cdc_chain[4] ^ f_cdc_chain[3])} +
      {2'd0, (f_cdc_chain[3] ^ f_cdc_chain[2])} +
      {2'd0, (f_cdc_chain[2] ^ f_cdc_chain[1])} +
      {2'd0, (f_cdc_chain[1] ^ f_cdc_chain[0])};

  always @($global_clock) begin
    if (!f_init && trst_n_i && sys_rst_n_i) begin
      // CDC-P1: At most ONE toggle transition anywhere in the 7-stage CDC ring
      assert (cdc_transitions <= 3'd1);

      // Legal sys_state encoding & inductive handshake alignment
      assert (f_sys_state != 2'd3);
      if (f_sys_state != 2'd0) begin
        assert (f_cdc_chain[4] != f_cdc_chain[3]);  // req_sync2 != ack_toggle
        assert (f_sys_req_addr == f_req_addr_tck);
        assert (f_sys_req_data == f_req_data_tck);
        assert (f_sys_req_op   == f_req_op_tck);
      end

      // Whenever dmi_req_valid_o is asserted, payload matches TCK request exactly
      if (dmi_req_valid_o) begin
        assert (dmi_req_addr_o == f_req_addr_tck);
        assert (dmi_req_data_o == f_req_data_tck);
        assert (dmi_req_op_o   == f_req_op_tck);
      end
    end
  end

  always @($global_clock) begin
    if (f_past_valid && !$past(f_init) && trst_n_i && sys_rst_n_i &&
        $past(trst_n_i) && $past(sys_rst_n_i)) begin
      // CDC-P2: TCK request payload & toggle MUST NOT mutate while CDC is busy
      if ($rose(tck_i) && $past(dtm_busy_tck_o)) begin
        assert (f_cdc_chain[6] == $past(f_cdc_chain[6]));
        assert (f_req_addr_tck == $past(f_req_addr_tck));
        assert (f_req_data_tck == $past(f_req_data_tck));
        assert (f_req_op_tck   == $past(f_req_op_tck));
      end

      // CDC-P4: Overrunning DMI UPDATE_DR while busy latches sticky dmistat=3
      if ($rose(tck_i) && $past(f_tap_state == 4'h8) &&
          $past(f_ir == 5'h11) &&
          ($past(f_dmi_upd_op == 2'b01) || $past(f_dmi_upd_op == 2'b10)) &&
          $past(dtm_busy_tck_o)) begin
        assert (dtm_dmistat_tck_o == 2'b11);
      end

      // CDC-P3a: SYS_WAIT_RSP + dmi_rsp_valid MUST toggle ack_toggle_sys
      //          (kills MOSAIC_DTM_MUTANT_DROP_ACK)
      if ($rose(sys_clk_i) && $past(f_sys_state == 2'd2) && $past(dmi_rsp_valid_i)) begin
        assert (f_cdc_chain[3] == $past(f_cdc_chain[4]));
        assert (f_cdc_chain[3] != $past(f_cdc_chain[3]));
        assert (f_rsp_data_sys == $past(dmi_rsp_data_i));
        assert (f_rsp_op_sys   == $past(dmi_rsp_op_i));
        assert (f_sys_state    == 2'd0);
      end

      // CDC-P3b: Response payload stays stable until ack reaches ack_seen_tck
      if ($rose(sys_clk_i) && ($past(f_cdc_chain[3]) != $past(f_cdc_chain[0]))) begin
        assert (f_rsp_data_sys == $past(f_rsp_data_sys));
        assert (f_rsp_op_sys   == $past(f_rsp_op_sys));
        assert (f_cdc_chain[3] == $past(f_cdc_chain[3]));
      end
    end
  end

  // ==========================================================================
  // Part B: AIA IMSIC Priority, Guest Routing & Claim/Pending Conservation
  // ==========================================================================
`ifndef FORMAL_DTM_ONLY
  integer f_idx, i_idx, j_idx, h_idx, g_idx;

  always @($global_clock) begin
    if (!f_init && sys_rst_n_i) begin
      for (f_idx = 0; f_idx < TOTAL_FILES; f_idx = f_idx + 1) begin : g_aia_inv
        reg [NUM_IDS-1:0] eip_f;
        reg [NUM_IDS-1:0] eie_f;
        reg [ID_W-1:0]    thr_f;
        reg [ID_W-1:0]    top_f;

        eip_f = f_eip_flat[f_idx*NUM_IDS +: NUM_IDS];
        eie_f = f_eie_flat[f_idx*NUM_IDS +: NUM_IDS];
        thr_f = f_eithresh_flat[f_idx*ID_W +: ID_W];
        top_f = f_top_id_flat[f_idx*ID_W +: ID_W];

        // AIA-P1: Minor ID 0 is always 0
        assert (eip_f[0] == 1'b0);
        assert (eie_f[0] == 1'b0);

        // AIA-P2: Highest-priority lowest-ID optimality & eithreshold check
        if (top_f != {ID_W{1'b0}}) begin
          assert (eip_f[top_f] == 1'b1);
          assert (eie_f[top_f] == 1'b1);
          assert ((thr_f == {ID_W{1'b0}}) || (top_f < thr_f));
          for (j_idx = 1; j_idx < NUM_IDS; j_idx = j_idx + 1) begin
            if (j_idx < top_f) begin
              assert (!(eip_f[j_idx] && eie_f[j_idx] &&
                        ((thr_f == {ID_W{1'b0}}) || (ID_W'(j_idx) < thr_f))));
            end
          end
        end else begin
          for (j_idx = 1; j_idx < NUM_IDS; j_idx = j_idx + 1) begin
            assert (!(eip_f[j_idx] && eie_f[j_idx] &&
                      ((thr_f == {ID_W{1'b0}}) || (ID_W'(j_idx) < thr_f))));
          end
        end

        // AIA-P3a: deliver_c matches eidelivery && top_id != 0
        assert (f_deliver_flat[f_idx] == (f_eidelivery_flat[f_idx] && (top_f != {ID_W{1'b0}})));
      end

      // AIA-P3b: Zero-VM-Exit Guest hgeip & vgein isolation
      for (h_idx = 0; h_idx < NUM_HARTS; h_idx = h_idx + 1) begin
        assert (imsic_irq_meip_o[h_idx] == f_deliver_flat[h_idx * FILES_PER_HART + 0]);
        assert (imsic_irq_seip_o[h_idx] == f_deliver_flat[h_idx * FILES_PER_HART + 1]);
        for (g_idx = 0; g_idx < GEILEN; g_idx = g_idx + 1) begin
          assert (imsic_hgeip_flat_o[h_idx * GEILEN + g_idx] ==
                  f_deliver_flat[h_idx * FILES_PER_HART + 2 + g_idx]);
        end
        if (imsic_vgein_flat_i[h_idx*3 +: 3] == 3'd0 ||
            imsic_vgein_flat_i[h_idx*3 +: 3] > 3'(GEILEN)) begin
          assert (imsic_irq_vseip_o[h_idx] == 1'b0);
          assert (imsic_vstopei_flat_o[h_idx*32 +: 32] == 32'd0);
        end
      end
    end
  end

  // AIA-P4: Atomic claim conservation & concurrent MSI non-drop across sys_clk_i edge
  always @($global_clock) begin
    if (f_past_valid && !$past(f_init) && sys_rst_n_i && $past(sys_rst_n_i) && $rose(sys_clk_i)) begin
      reg [TOTAL_FILES*NUM_IDS-1:0] prev_eip_flat;
      reg [TOTAL_FILE_W-1:0]        prev_claim_file;
      reg [ID_W-1:0]                prev_claim_id;
      reg [TOTAL_FILE_W-1:0]        prev_msi_file;
      reg [ID_W-1:0]                prev_msi_id;
      reg                           prev_msi_en;

      prev_eip_flat   = $past(f_eip_flat);
      prev_claim_file = $past(f_claim_file);
      prev_claim_id   = $past(f_claim_id);
      prev_msi_file   = $past(f_msi_set_file);
      prev_msi_id     = $past(f_msi_set_id);
      prev_msi_en     = $past(f_msi_set_en);

      // 1. Any legal MMIO MSI write MUST set eip=1 on next cycle, even if
      //    a concurrent xtopei claim targets the EXACT SAME (file, id)!
      if (prev_msi_en) begin
        assert (f_eip_flat[prev_msi_file*NUM_IDS + prev_msi_id] == 1'b1);
      end

      // 2. Claim clears ONLY claimed ID (unless same-ID MSI arrived) and conserves all others
      if ($past(f_claim_en) &&
          !($past(imsic_csr_req_valid_i) && ($past(imsic_csr_req_op_i) != 2'b00) &&
            $past(f_csr_is_eip) && !$past(imsic_csr_rsp_illegal_o))) begin
        if (!(prev_msi_en && (prev_msi_file == prev_claim_file) && (prev_msi_id == prev_claim_id))) begin
          assert (f_eip_flat[prev_claim_file*NUM_IDS + prev_claim_id] == 1'b0);
        end
        for (i_idx = 1; i_idx < NUM_IDS; i_idx = i_idx + 1) begin
          if (ID_W'(i_idx) != prev_claim_id) begin
            if (!(prev_msi_en && (prev_msi_file == prev_claim_file) && (prev_msi_id == ID_W'(i_idx)))) begin
              assert (f_eip_flat[prev_claim_file*NUM_IDS + i_idx] ==
                      prev_eip_flat[prev_claim_file*NUM_IDS + i_idx]);
            end
          end
        end
      end
    end
  end
`endif // FORMAL_DTM_ONLY

  // ==========================================================================
  // Cover Witnesses
  // ==========================================================================
`ifdef FORMAL_COVER
  reg f_seen_dmi_req = 1'b0;
  reg f_seen_ack_tck = 1'b0;
  always @($global_clock) begin
    if (f_init) begin
      f_seen_dmi_req <= 1'b0;
      f_seen_ack_tck <= 1'b0;
    end else begin
      if (dmi_req_valid_o && dmi_req_ready_i) f_seen_dmi_req <= 1'b1;
      if (f_ack_arrived_tck)                  f_seen_ack_tck <= 1'b1;
    end
  end

  always @($global_clock) begin
    if (!f_init && trst_n_i && sys_rst_n_i) begin
      // C1: Full async JTAG DTM CDC round-trip (TCK launch -> SYS DMI -> TCK ack)
      cover (f_seen_dmi_req && f_seen_ack_tck && !dtm_busy_tck_o);
      // C2: JTAG CDC busy overrun cleanly trapped into sticky dmistat=3
      cover (dtm_dmistat_tck_o == 2'b11 && dtm_busy_tck_o);
`ifndef FORMAL_DTM_ONLY
      // C3: AIA Guest external interrupt delivery (hgeip + direct VSEIP + non-zero vstopei)
      cover (imsic_hgeip_flat_o[0] && imsic_irq_vseip_o[0] &&
             (imsic_vstopei_flat_o[31:0] != 32'd0));
      // C4: Simultaneous AIA claim + same-ID MSI race
      cover (f_claim_en && f_msi_set_en &&
             (f_claim_file == f_msi_set_file) && (f_claim_id == f_msi_set_id));
`endif
    end
  end
`endif

`endif // FORMAL

endmodule : jtag_dtm_cdc_and_aia_harness

`default_nettype wire
