// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_l2_bank.sv -- 5-Stage Phased Banked MoXOR-L2 Slice with PRCT/SLO
// Coherence Directory, TileLink 1.8.1 TL-C Engine, Far Atomics (RV64A/Zabha/
// Zacas), Ztso Snoop Export, OPT_LOCAL_TPL_LINK, Preview-Hint Filter,
// Pod-Elastic 3-Cycle Local Fast-Lane, and 64b/128b AXI4 Master.
//
// Pipeline Stages (Phased Tag-Before-Data):
//   S0: Strict Priority Arbiter (`E > C > Refill > Prefetch > A`, zero TL-C
//       deadlock!) with non-pow2 masked doubled-vector rotating RR across
//       `NUM_MASTERS` (`1, 2, 3, 4, 6, 8`; ZERO `$mod`/`$div`).
//   S1: Tag + PRCT (4KB/16KB Page-Region Coherence Table) + SLO (Shared-Line
//       Overlay) lookup. Data SRAM `ce_i = 0`!
//   S2: Tag match, PRCT/SLO coherence resolution (0-probe `PRIV_CORE(i)` fast
//       path + sound `PRIV_CORE(i) -> RW_SHARED_UNCERTAIN(prev_owner=i)`
//       single-line targeted probe promotion — zero full-page flush!),
//       Pod-Elastic 3c fast-lane decision, Far Atomic ALU, Preview-Hint update.
//   S3: Phased Data SRAM read/write using 8x 64-bit `mosaic_sram_1rw` word
//       sub-banks (4x 16B quanta `Q0..Q3` with Hamming(72,64) SECDED and
//       `DATA_PACK_WAY_INTO_ADDR` mode 0/1). Only the 1 winning way and active
//       16B quanta assert `ce_i = 1` (`0` ways on `ZERO_0B`!).
//   S4: Constant-latency MoXOR decompression + MoXOR-RAS MBU failover/scrub/
//       refetch + Channel D response (`Grant`/`GrantData`/`AccessAck`/
//       `AccessAckData`/`ReleaseAck`).
//
// Negative-Control Mutants (NEVER defined in production builds):
//   - MOSAIC_L2_MUTANT_SKIP_PRCT_PROMOTE_PROBE
//   - MOSAIC_L2_MUTANT_DROP_DIRTY_PROBEACK
//   - MOSAIC_L2_MUTANT_NONPOW2_PTR_BUG
//   - MOSAIC_L2_MUTANT_C_BLOCKED_BY_A
//   - MOSAIC_L2_MUTANT_EARLY_GRANT_BEFORE_E
// ============================================================================

`ifndef MOSAIC_L2_BANK_SV_
`define MOSAIC_L2_BANK_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*cmo_req_ready_o*"
lint_off -rule PINMISSING -file "*" -match "*bypass_poison_o*"
lint_off -rule PINMISSING -file "*" -match "*sentinel_tag_parity_err_o*"
lint_off -rule PINMISSING -file "*" -match "*sentinel_prct_parity_err_o*"
`verilog
`endif

`default_nettype none

`ifndef MOSAIC_SRAM_1RW_SV_
`include "mosaic_sram_1rw.sv"
`endif
`ifndef MOSAIC_L2_XOR_COMP_SV_
`include "mosaic_l2_xor_comp.sv"
`endif

module mosaic_l2_bank #(
    parameter int unsigned NUM_MASTERS             = 4,   // 1, 2, 3, 4, 6 (3-Pod), 8
    parameter int unsigned NUM_SETS                = 16,  // Power of 2
    parameter int unsigned TAG_WAYS                = 4,   // e.g. 4..16 Tag ways
    parameter int unsigned DATA_WAYS               = 2,   // e.g. 2..8 Physical 64B Data ways
    parameter int unsigned PRCT_ENTRIES            = 8,   // Power of 2
    parameter int unsigned SLO_ENTRIES             = 8,   // Power of 2
    parameter int unsigned NUM_DOMAINS             = 4,
    parameter int unsigned PA_W                    = 48,
    parameter int unsigned SRC_W                   = 4,
    parameter int unsigned SINK_W                  = 4,
    parameter int unsigned AXI_DATA_W              = 64,  // 64 or 128
    parameter int unsigned BANK_ID                 = 0,
    parameter int unsigned NUM_BANKS               = 1,   // Power of 2 (stride for sink IDs)
    parameter bit          DATA_PACK_WAY_INTO_ADDR = 1'b0,
    parameter bit          ECC_EN                  = 1'b1,
    parameter bit          ICG_EN                  = 1'b1,
    parameter bit          STRICT_DOM_ISO          = 1'b1,
    parameter bit          CONST_LAT_EN            = 1'b1,
    parameter bit          MOXOR_COMP_EN           = 1'b1, // 1 = full MoXOR codec; 0 = raw passthrough (protocol proof)
    localparam int unsigned MID_W                  = (NUM_MASTERS <= 1) ? 1 : $clog2(NUM_MASTERS),
    localparam int unsigned SET_W                  = (NUM_SETS <= 1) ? 1 : $clog2(NUM_SETS),
    localparam int unsigned TWAY_W                 = (TAG_WAYS <= 1) ? 1 : $clog2(TAG_WAYS),
    localparam int unsigned DWAY_W                 = (DATA_WAYS <= 1) ? 1 : $clog2(DATA_WAYS),
    localparam int unsigned PRCT_W                 = (PRCT_ENTRIES <= 1) ? 1 : $clog2(PRCT_ENTRIES),
    localparam int unsigned SLO_W                  = (SLO_ENTRIES <= 1) ? 1 : $clog2(SLO_ENTRIES),
    localparam int unsigned DOM_W                  = (NUM_DOMAINS <= 1) ? 1 : $clog2(NUM_DOMAINS),
    localparam int unsigned LINE_ADDR_W            = PA_W - 6,
    localparam int unsigned TAG_W                  = PA_W - 6 - SET_W,
    localparam int unsigned PPN_W                  = PA_W - 12,
    localparam int unsigned AXI_STRB_W             = AXI_DATA_W >> 3
) (
    input  logic                            clk_i,
    input  logic                            rst_i,
    input  logic                            test_en_i = 1'b0,

    // ----------------------------------------- Runtime Configuration & Mode
    input  logic [1:0]                      ras_mode_i,
    input  logic                            strict_dom_iso_i,
    input  logic                            const_lat_en_i,
    input  logic                            opt_local_tpl_en_i,
    input  logic                            pod_fused_en_i,
    input  logic [MID_W-1:0]                pod_home_master_i,
    input  logic                            pod_mode_rebind_i,
    input  logic [MID_W-1:0]                pod_rebind_owner_i,
    input  logic [NUM_MASTERS-1:0]          pod_rebind_old_mask_i = {NUM_MASTERS{1'b1}},

    // Wave 24 P0-17/18/22/P1-1: L2 Physical Cache Maintenance (1=inval, 2=clean, 3=flush)
    input  logic                            cmo_req_valid_i = 1'b0,
    input  logic                            cmo_req_all_i   = 1'b0,
    input  logic [1:0]                      cmo_req_op_i    = 2'd0,
    input  logic [PA_W-1:0]                 cmo_req_pa_i    = {PA_W{1'b0}},
    output logic                            cmo_req_ready_o,
    // Read-only line lookups for the direct NC and debug RAM requesters.
    input  logic [2*LINE_ADDR_W-1:0]        bypass_line_i = '0,
    output logic [1:0]                      bypass_poison_o,

    // Domain-private immutable template install & flush
    input  logic                            tpl64_wr_valid_i,
    input  logic [DOM_W-1:0]                tpl64_wr_dom_i,
    input  logic [1:0]                      tpl64_wr_idx_i,
    input  logic [63:0]                     tpl64_wr_data_i,
    input  logic                            tpl512_wr_valid_i,
    input  logic [DOM_W-1:0]                tpl512_wr_dom_i,
    input  logic                            tpl512_wr_idx_i,
    input  logic [511:0]                    tpl512_wr_data_i,
    input  logic                            dom_flush_valid_i,
    input  logic [DOM_W-1:0]                dom_flush_id_i,
    output logic                            tpl_wr_reject_o,

    // ----------------------------------- 1-Cycle Page Epoch / Barrier Broadcast
    input  logic                            barrier_req_valid_i,
    input  logic [1:0]                      barrier_req_kind_i, // 0=FENCE.I, 1=SFENCE.VMA, 2=HFENCE, 3=PG16K_REMAP
    input  logic [PPN_W-1:0]                barrier_req_ppn_i,
    input  logic                            barrier_req_pg16k_i,
    input  logic                            barrier_req_exec_i,
    output logic                            page_inv_bcast_valid_o,
    output logic [PPN_W-1:0]                page_inv_ppn_o,
    output logic                            page_inv_pg16k_o,
    output logic [7:0]                      page_inv_epoch_o,

    // Precise line-level UOC invalidation on exec_tracked page write
    output logic                            coh_inv_uoc_valid_o,
    output logic [PA_W-1:0]                 coh_inv_uoc_pa_o,

    // Preview-Hint filter output -> core mosaic_mpp_gate
    output logic                            preview_hint_valid_o,
    output logic [PA_W-1:0]                 preview_hint_pa_o,
    output logic [DOM_W-1:0]                preview_hint_dom_o,

    // Ztso snoop sideband (holds ProbeAck until !ztso_snoop_busy_i)
    output logic                            ztso_snoop_valid_o,
    output logic [MID_W-1:0]                ztso_snoop_master_o,
    output logic [PA_W-1:0]                 ztso_snoop_pa_o,
    input  logic [NUM_MASTERS-1:0]          ztso_snoop_busy_i,

    // ---------------------------------------- TileLink 1.8.1 TL-C Slave Ports
    // Channel A (from NUM_MASTERS masters, flattened)
    input  logic [NUM_MASTERS-1:0]          tl_a_valid_i,
    // Set by the coherent L1 producer on a dirty writeback beat sent as Put.
    input  logic [NUM_MASTERS-1:0]          tl_a_dirty_wb_i = '0,
    // A safety-clamped L1 line write must record its PA without issuing AXI.
    input  logic [NUM_MASTERS-1:0]          tl_a_deny_dirty_wb_i = '0,
    output logic [NUM_MASTERS-1:0]          tl_a_ready_o,
    input  logic [NUM_MASTERS*3-1:0]        tl_a_opcode_i,
    input  logic [NUM_MASTERS*3-1:0]        tl_a_param_i,
    input  logic [NUM_MASTERS*3-1:0]        tl_a_size_i,
    input  logic [NUM_MASTERS*SRC_W-1:0]    tl_a_source_i,
    input  logic [NUM_MASTERS*PA_W-1:0]     tl_a_addr_i,
    input  logic [NUM_MASTERS*8-1:0]        tl_a_mask_i,
    input  logic [NUM_MASTERS*64-1:0]       tl_a_data_i,
    input  logic [NUM_MASTERS*DOM_W-1:0]    tl_a_dom_i,
    input  logic [NUM_MASTERS-1:0]          tl_a_pg16k_i,
    input  logic [NUM_MASTERS-1:0]          tl_a_cas_i,       // Zacas CAS flag
    input  logic [NUM_MASTERS*64-1:0]       tl_a_cas_cmp_i,   // Zacas expected value

    // Channel B (Probes to masters)
    output logic                            tl_b_valid_o,
    input  logic                            tl_b_ready_i,
    output logic [MID_W-1:0]                tl_b_master_o,
    output logic [2:0]                      tl_b_opcode_o,
    output logic [1:0]                      tl_b_param_o,     // 0=toT, 1=toB, 2=toN
    output logic [2:0]                      tl_b_size_o,
    output logic [SRC_W-1:0]                tl_b_source_o,
    output logic [PA_W-1:0]                 tl_b_addr_o,

    // Channel C (ProbeAck / ProbeAckData / Release / ReleaseData from masters)
    input  logic [NUM_MASTERS-1:0]          tl_c_valid_i,
    output logic [NUM_MASTERS-1:0]          tl_c_ready_o,
    input  logic [NUM_MASTERS*3-1:0]        tl_c_opcode_i,
    input  logic [NUM_MASTERS*3-1:0]        tl_c_param_i,
    input  logic [NUM_MASTERS*3-1:0]        tl_c_size_i,
    input  logic [NUM_MASTERS*SRC_W-1:0]    tl_c_source_i,
    input  logic [NUM_MASTERS*PA_W-1:0]     tl_c_addr_i,
    input  logic [NUM_MASTERS*512-1:0]      tl_c_line_i,      // Full 64B dirty writeback line
    input  logic [NUM_MASTERS*DOM_W-1:0]    tl_c_dom_i,

    // Channel D (Grant / GrantData / AccessAck / AccessAckData / ReleaseAck)
    output logic                            tl_d_valid_o,
    input  logic                            tl_d_ready_i,
    output logic [MID_W-1:0]                tl_d_master_o,
    output logic [2:0]                      tl_d_opcode_o,
    output logic [1:0]                      tl_d_param_o,
    output logic [2:0]                      tl_d_size_o,
    output logic [SRC_W-1:0]                tl_d_source_o,
    output logic [SINK_W-1:0]               tl_d_sink_o,
    output logic [511:0]                    tl_d_line_o,
    output logic [63:0]                     tl_d_data_o,
    output logic [3:0]                      tl_d_link_beats_o,
    output logic [2:0]                      tl_d_enc_mode_o,
    output logic                            tl_d_denied_o,
    output logic                            tl_d_corrupt_o,

    // Channel E (GrantAck from masters)
    input  logic [NUM_MASTERS-1:0]          tl_e_valid_i,
    output logic [NUM_MASTERS-1:0]          tl_e_ready_o,
    input  logic [NUM_MASTERS*SINK_W-1:0]   tl_e_sink_i,

    // ------------------------------------ Downstream AXI4 Master (64b/128b)
    output logic                            axi_arvalid_o,
    input  logic                            axi_arready_i,
    output logic [PA_W-1:0]                 axi_araddr_o,
    output logic [7:0]                      axi_arlen_o,
    output logic [2:0]                      axi_arsize_o,
    output logic [1:0]                      axi_arburst_o,    // 2'b10 WRAP CWF / 2'b01 INCR
    input  logic                            axi_rvalid_i,
    output logic                            axi_rready_o,
    input  logic [AXI_DATA_W-1:0]           axi_rdata_i,
    input  logic [1:0]                      axi_rresp_i,
    input  logic                            axi_rlast_i,

    output logic                            axi_awvalid_o,
    input  logic                            axi_awready_i,
    output logic [PA_W-1:0]                 axi_awaddr_o,
    output logic [7:0]                      axi_awlen_o,
    output logic [2:0]                      axi_awsize_o,
    output logic [1:0]                      axi_awburst_o,    // 2'b01 INCR
    output logic                            axi_wvalid_o,
    input  logic                            axi_wready_i,
    output logic [AXI_DATA_W-1:0]           axi_wdata_o,
    output logic [AXI_STRB_W-1:0]           axi_wstrb_o,
    output logic                            axi_wlast_o,
    input  logic                            axi_bvalid_i,
    output logic                            axi_bready_o,
    input  logic [1:0]                      axi_bresp_i,

    // Optional MBIST fault-injection hook on Data SRAM sub-bank 0
    input  logic                            mbist_en_i    = 1'b0,
    input  logic                            mbist_ce_i    = 1'b0,
    input  logic                            mbist_we_i    = 1'b0,
    input  logic [2:0]                      mbist_sub_i   = 3'd0,
    input  logic [DWAY_W-1:0]               mbist_way_i   = {DWAY_W{1'b0}},
    input  logic [SET_W-1:0]                mbist_set_i   = {SET_W{1'b0}},
    input  logic [71:0]                     mbist_wdata_i = 72'd0,
    output logic [71:0]                     mbist_rdata_o,

    // ----------------------------------------- Status, RAS & Sentinel Taps
    output logic                            pod_fastlane_hit_o,
    output logic [7:0]                      data_subbank_ce_o,
    output logic                            ras_mbu_healed_o,
    output logic                            ras_refetch_o,
    output logic                            ras_uncorr_fault_o,
    output logic                            sentinel_swmr_ok_o,
    output logic                            sentinel_dom_ok_o,
    output logic                            sentinel_mshr_active_o,
    output logic [15:0]                     sentinel_line_ver_o,
    output logic                            sentinel_tag_parity_err_o,
    output logic                            sentinel_prct_parity_err_o,
    input  logic [1:0]                      par_inj_err_i   = 2'b00,
    output logic [31:0]                     stat_hits_o,
    output logic [31:0]                     stat_misses_o,
    output logic [31:0]                     stat_probes_o,
    output logic [31:0]                     stat_zero_hits_o,
    output logic [31:0]                     stat_comp_16b_o,
    output logic [31:0]                     stat_comp_32b_o,
    output logic [31:0]                     stat_fastlane_hits_o
`ifdef FORMAL
    ,
    output logic [2:0]                      f_fsm_state_o,
    output logic                            f_wait_grantack_o,
    output logic [NUM_MASTERS-1:0]          f_rr_ptr_o,
    output logic [NUM_MASTERS-1:0]          f_slo_sharers0_o,
    output logic                            f_slo_has_trunk0_o,
    output logic [MID_W-1:0]                f_slo_owner0_o,
    output logic [1:0]                      f_prct_state0_o,
    output logic [MID_W-1:0]                f_prct_owner0_o,
    output logic                            f_prct_promote_req_o,
    output logic [MID_W-1:0]                f_prct_promote_prev_o,
    output logic [NUM_MASTERS-1:0]          f_probe_pend_o,
    output logic                            f_ids_valid_o,
    output logic                            f_c_served_o,
    output logic                            f_dirty_wb_committed_o
`ifdef FORMAL_QUARANTINE_OBS
    ,
    output logic                            f_wb_poison_valid_o,
    output logic                            f_wb_poison_all_o,
    output logic [LINE_ADDR_W-1:0]          f_wb_poison_addr_o,
    output logic                            f_custody_fail_o,
    output logic [LINE_ADDR_W-1:0]          f_failed_line_o
`endif
`ifdef FORMAL_MOXOR_BANK
    ,
    output logic                            f_no_data_alias_o,
    output logic                            f_healed_auth_ok_o,
    output logic [PA_W-1:0]                 f_healed_addr_o,
    output logic [DOM_W-1:0]                f_healed_dom_o,
    output logic [511:0]                    f_healed_line_o,
    output logic                            f_scrub_pend_o,
    output logic                            f_scrub_exec_o,
    output logic                            f_scrub_cancelled_o,
    output logic                            f_scrub_target_ok_o,
    output logic [PA_W-1:0]                 f_scrub_addr_o,
    output logic [DOM_W-1:0]                f_scrub_dom_o,
    output logic [511:0]                    f_scrub_line_o,
    output logic                            f_buddy_wr_pend_o,
    output logic                            f_axi_r_err_q_o,
    output logic                            f_tag_install_pulse_o
`endif
`endif
);

  // -------------------------------------------------------------------------
  // TileLink 1.8.1 Opcodes & Parameters
  // -------------------------------------------------------------------------
  localparam logic [2:0] OP_A_PUT_FULL    = 3'd0;
  localparam logic [2:0] OP_A_PUT_PARTIAL = 3'd1;
  localparam logic [2:0] OP_A_ARITH       = 3'd2;
  localparam logic [2:0] OP_A_LOGIC       = 3'd3;
  localparam logic [2:0] OP_A_GET         = 3'd4;
  localparam logic [2:0] OP_A_ACQ_BLOCK   = 3'd6;
  localparam logic [2:0] OP_A_ACQ_PERM    = 3'd7;

  localparam logic [2:0] OP_B_PROBE_BLOCK = 3'd6;
  localparam logic [2:0] OP_B_PROBE_PERM  = 3'd7;

  localparam logic [2:0] OP_C_PROBE_ACK      = 3'd4;
  localparam logic [2:0] OP_C_PROBE_ACK_DATA = 3'd5;
  localparam logic [2:0] OP_C_RELEASE        = 3'd6;
  localparam logic [2:0] OP_C_RELEASE_DATA   = 3'd7;

  localparam logic [2:0] OP_D_ACCESS_ACK      = 3'd0;
  localparam logic [2:0] OP_D_ACCESS_ACK_DATA = 3'd1;
  localparam logic [2:0] OP_D_GRANT           = 3'd4;
  localparam logic [2:0] OP_D_GRANT_DATA      = 3'd5;
  localparam logic [2:0] OP_D_RELEASE_ACK     = 3'd6;

  // TileLink Grow/Cap/Shrink/Report params
  localparam logic [2:0] GROW_NTOT = 3'd1;
  localparam logic [2:0] GROW_BTOT = 3'd2;

  localparam logic [1:0] CAP_TOT   = 2'd0;
  localparam logic [1:0] CAP_TOB   = 2'd1;
  localparam logic [1:0] CAP_TON   = 2'd2;

  // PRCT page coherence states
  localparam logic [1:0] PRCT_INVALID       = 2'd0;
  localparam logic [1:0] PRCT_PRIV_CORE     = 2'd1;
  localparam logic [1:0] PRCT_RO_SHARED     = 2'd2;
  localparam logic [1:0] PRCT_RW_SHARED_UNC = 2'd3;

  // SLO per-line states
  localparam logic [1:0] SLO_NONE   = 2'd0;
  localparam logic [1:0] SLO_BRANCH = 2'd1;
  localparam logic [1:0] SLO_TRUNK  = 2'd2;

  // Bank phased pipeline / MSHR states
  localparam logic [2:0] ST_IDLE       = 3'd0; // S0: Arbitration
  localparam logic [2:0] ST_TAG_DIR    = 3'd1; // S1/S2: Tag + PRCT + SLO + decision
  localparam logic [2:0] ST_PROBE_SEND = 3'd2; // Send targeted TL-B Probe(s)
  localparam logic [2:0] ST_PROBE_WAIT = 3'd3; // Await TL-C ProbeAck/ProbeAckData
  localparam logic [2:0] ST_AXI_RD     = 3'd4; // Downstream AXI4 CWF WRAP refill
  localparam logic [2:0] ST_DATA_RD    = 3'd5; // S3: Phased 1-way active-quanta Data SRAM read
  localparam logic [2:0] ST_DECODE_RSP = 3'd6; // S4: Constant-latency MoXOR decode + Channel D
  localparam logic [2:0] ST_WAIT_E     = 3'd7; // Hold line lock until Channel E GrantAck

  localparam int unsigned AXI_BEATS   = (AXI_DATA_W == 128) ? 4 : 8;
  localparam int unsigned AXI_BEAT_W  = (AXI_DATA_W == 128) ? 2 : 3;
  localparam logic [7:0]  AXI_LEN_VAL = (AXI_DATA_W == 128) ? 8'd3 : 8'd7;
  localparam int unsigned AXI_ADDR_LSB = $clog2(AXI_STRB_W);
  localparam logic [2:0]  AXI_SZ_VAL  = 3'(AXI_ADDR_LSB);

  // -------------------------------------------------------------------------
  // Non-Pow2 Masked Doubled-Vector Rotating RR Arbiter Helper (0 $mod/$div!)
  // -------------------------------------------------------------------------
  function automatic logic [NUM_MASTERS-1:0] rr_pick_onehot(
      input logic [NUM_MASTERS-1:0] req,
      input logic [NUM_MASTERS-1:0] ptr_oh
  );
    logic [NUM_MASTERS-1:0] hi_mask;
    logic [NUM_MASTERS-1:0] masked_req;
    logic [NUM_MASTERS-1:0] base_vec;
    logic [NUM_MASTERS-1:0] grant_oh;
    logic                   found;
    begin
      hi_mask = {NUM_MASTERS{1'b0}};
      for (int unsigned i = 0; i < NUM_MASTERS; i = i + 1) begin
        if (i == 0) begin
          hi_mask[0] = ptr_oh[0];
        end else begin
          hi_mask[i] = hi_mask[i-1] | ptr_oh[i];
        end
      end
      masked_req = req & hi_mask;
      base_vec   = (|masked_req) ? masked_req : req;
      grant_oh   = {NUM_MASTERS{1'b0}};
      found      = 1'b0;
      for (int unsigned i = 0; i < NUM_MASTERS; i = i + 1) begin
        if (base_vec[i] && !found) begin
          grant_oh[i] = 1'b1;
          found       = 1'b1;
        end
      end
      rr_pick_onehot = grant_oh;
    end
  endfunction

  function automatic logic [MID_W-1:0] oh_to_idx(input logic [NUM_MASTERS-1:0] oh);
    logic [MID_W-1:0] res;
    begin
      res = {MID_W{1'b0}};
      for (int unsigned i = 0; i < NUM_MASTERS; i = i + 1) begin
        if (oh[i]) res = MID_W'(i);
      end
      oh_to_idx = res;
    end
  endfunction

  function automatic logic [NUM_MASTERS-1:0] idx_to_oh(input logic [MID_W-1:0] idx);
    logic [NUM_MASTERS-1:0] res;
    begin
      res = {NUM_MASTERS{1'b0}};
      for (int unsigned i = 0; i < NUM_MASTERS; i = i + 1) begin
        if (idx == MID_W'(i)) res[i] = 1'b1;
      end
      idx_to_oh = res;
    end
  endfunction

  function automatic logic [NUM_MASTERS-1:0] rr_rotate_next(input logic [NUM_MASTERS-1:0] g_oh);
    logic [NUM_MASTERS-1:0] res;
    begin
      res = {NUM_MASTERS{1'b0}};
`ifdef MOSAIC_L2_MUTANT_NONPOW2_PTR_BUG
      // Negative-control mutant: locks pointer on master 0 (starves non-pow2 upper masters!)
      res[0] = 1'b1;
`else
      for (int unsigned i = 0; i < NUM_MASTERS; i = i + 1) begin
        if (i == (NUM_MASTERS - 1)) begin
          res[0] = g_oh[i];
        end else begin
          res[i + 1] = g_oh[i];
        end
      end
`endif
      rr_rotate_next = res;
    end
  endfunction

  // -------------------------------------------------------------------------
  // Far Atomic ALU (RV64A + Zabha byte/halfword + Zacas CAS)
  // -------------------------------------------------------------------------
  function automatic logic [63:0] apply_wmask64(
      input logic [63:0] old_d,
      input logic [63:0] new_d,
      input logic [7:0]  mask
  );
    logic [63:0] res;
    begin
      res = old_d;
      for (int unsigned b = 0; b < 8; b = b + 1) begin
        if (mask[b]) res[b*8 +: 8] = new_d[b*8 +: 8];
      end
      apply_wmask64 = res;
    end
  endfunction

  function automatic logic [63:0] eval_far_amo(
      input logic [2:0]  opcode,
      input logic [2:0]  param,
      input logic [2:0]  sz,
      input logic        is_cas,
      input logic [63:0] old_w,
      input logic [63:0] new_w,
      input logic [63:0] cmp_w,
      input logic [7:0]  mask
  );
    logic [63:0] op_res;
    logic signed [63:0] s_old;
    logic signed [63:0] s_new;
    begin
      s_old  = $signed(old_w);
      s_new  = $signed(new_w);
      op_res = old_w;

      if (is_cas) begin
        // Zacas Compare-And-Swap (byte/half/word/dword via sz)
        logic eq_match;
        case (sz)
          3'd0:    eq_match = (old_w[7:0]   == cmp_w[7:0]);
          3'd1:    eq_match = (old_w[15:0]  == cmp_w[15:0]);
          3'd2:    eq_match = (old_w[31:0]  == cmp_w[31:0]);
          default: eq_match = (old_w        == cmp_w);
        endcase
        op_res = eq_match ? apply_wmask64(old_w, new_w, mask) : old_w;
      end else if (opcode == OP_A_ARITH) begin
        case (param)
          3'd0:    op_res = (s_old < s_new) ? old_w : new_w; // MIN
          3'd1:    op_res = (s_old > s_new) ? old_w : new_w; // MAX
          3'd2:    op_res = (old_w < new_w) ? old_w : new_w; // MINU
          3'd3:    op_res = (old_w > new_w) ? old_w : new_w; // MAXU
          default: op_res = old_w + new_w;                   // ADD
        endcase
        op_res = apply_wmask64(old_w, op_res, mask);
      end else if (opcode == OP_A_LOGIC) begin
        case (param)
          3'd0:    op_res = old_w ^ new_w; // XOR
          3'd1:    op_res = old_w | new_w; // OR
          3'd2:    op_res = old_w & new_w; // AND
          default: op_res = new_w;         // SWAP
        endcase
        op_res = apply_wmask64(old_w, op_res, mask);
      end else begin
        op_res = apply_wmask64(old_w, new_w, mask);
      end
      eval_far_amo = op_res;
    end
  endfunction

  // -------------------------------------------------------------------------
  // MoXOR Compression & MoXOR-RAS Engine Instance
  // -------------------------------------------------------------------------
  logic         comp_enc_valid_c;
  logic [DOM_W-1:0] comp_enc_dom_c;
  logic         comp_enc_dirty_c;
  logic [511:0] comp_enc_line_c;
  logic [2:0]   comp_enc_mode_c;
  logic [4:0]   comp_enc_meta_c;
  logic [2:0]   comp_enc_qcnt_c;
  logic [3:0]   comp_enc_qmask_c;
  logic [3:0]   comp_enc_beats_c;
  logic         comp_enc_ras_mir_c;
  logic         comp_enc_buddy_mir_c;
  logic [511:0] comp_enc_stored_c;

  logic         comp_dec_valid_c;
  logic [DOM_W-1:0] comp_dec_dom_c;
  logic [2:0]   comp_dec_mode_c;
  logic [4:0]   comp_dec_meta_c;
  logic         comp_dec_dirty_c;
  logic         comp_dec_ras_mir_c;
  logic [511:0] comp_dec_stored_c;
  logic         comp_dec_h0_dbe_c;
  logic         comp_dec_h1_dbe_c;
  logic         comp_dec_buddy_v_c;
  logic [511:0] comp_dec_buddy_line_c;

  logic         comp_dec_valid_o_c;
  logic [DOM_W-1:0] comp_dec_dom_o_c;
  logic [511:0] comp_dec_line_o_c;
  logic [3:0]   comp_dec_beats_o_c;
  logic         comp_dec_healed_o_c;
  logic         comp_dec_scrub_o_c;
  logic         comp_dec_refetch_o_c;
  logic         comp_dec_uncorr_o_c;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [NUM_DOMAINS*8-1:0] comp_dom_epochs_c;
  logic [3:0]               comp_shadow_v_c;
  logic [255:0]             comp_shadow_t64_c;
  logic                     comp_q_ok_c;
  logic                     comp_q_fault_c;
  logic [7:0]               comp_q_used_c;
  logic [8*DOM_W-1:0]       comp_q_owner_c;
`ifdef FORMAL
  logic [NUM_DOMAINS*4-1:0] comp_f_t64_v_c;
  logic [NUM_DOMAINS*2-1:0] comp_f_t512_v_c;
  logic [2*512-1:0]         comp_f_t512_d0_c;
`endif
  /* verilator lint_on UNUSEDSIGNAL */

  if (MOXOR_COMP_EN) begin : g_moxor_comp
    mosaic_l2_xor_comp #(
        .NUM_DOMAINS    (NUM_DOMAINS),
        .QUANTA_PER_SET (8),
        .STRICT_DOM_ISO (STRICT_DOM_ISO),
        .CONST_LAT_EN   (CONST_LAT_EN)
    ) i_moxor_comp (
        .clk_i              (clk_i),
        .rst_i              (rst_i),
        .ras_mode_i         (ras_mode_i),
        .strict_dom_iso_i   (strict_dom_iso_i),
        .const_lat_en_i     (const_lat_en_i),
        .opt_local_tpl_en_i (opt_local_tpl_en_i),
        .tpl64_wr_valid_i   (tpl64_wr_valid_i),
        .tpl64_wr_dom_i     (tpl64_wr_dom_i),
        .tpl64_wr_idx_i     (tpl64_wr_idx_i),
        .tpl64_wr_data_i    (tpl64_wr_data_i),
        .tpl512_wr_valid_i  (tpl512_wr_valid_i),
        .tpl512_wr_dom_i    (tpl512_wr_dom_i),
        .tpl512_wr_idx_i    (tpl512_wr_idx_i),
        .tpl512_wr_data_i   (tpl512_wr_data_i),
        .tpl_wr_reject_o    (tpl_wr_reject_o),
        .dom_flush_valid_i  (dom_flush_valid_i),
        .dom_flush_id_i     (dom_flush_id_i),
        .dom_epoch_flat_o   (comp_dom_epochs_c),
        .shadow_dom_i       ({DOM_W{1'b0}}),
        .shadow_t64_valid_o (comp_shadow_v_c),
        .shadow_t64_flat_o  (comp_shadow_t64_c),
        .enc_valid_i        (comp_enc_valid_c),
        .enc_dom_i          (comp_enc_dom_c),
        .enc_dirty_i        (comp_enc_dirty_c),
        .enc_line_i         (comp_enc_line_c),
        .enc_mode_o         (comp_enc_mode_c),
        .enc_meta_o         (comp_enc_meta_c),
        .enc_quanta_cnt_o   (comp_enc_qcnt_c),
        .enc_q_ce_mask_o    (comp_enc_qmask_c),
        .enc_link_beats_o   (comp_enc_beats_c),
        .enc_ras_mirrored_o (comp_enc_ras_mir_c),
        .enc_buddy_mirror_o (comp_enc_buddy_mir_c),
        .enc_stored_line_o  (comp_enc_stored_c),
        .dec_valid_i        (comp_dec_valid_c),
        .dec_dom_i          (comp_dec_dom_c),
        .dec_mode_i         (comp_dec_mode_c),
        .dec_meta_i         (comp_dec_meta_c),
        .dec_dirty_i        (comp_dec_dirty_c),
        .dec_ras_mirrored_i (comp_dec_ras_mir_c),
        .dec_stored_line_i  (comp_dec_stored_c),
        .dec_h0_dbe_i       (comp_dec_h0_dbe_c),
        .dec_h1_dbe_i       (comp_dec_h1_dbe_c),
        .dec_buddy_valid_i  (comp_dec_buddy_v_c),
        .dec_buddy_line_i   (comp_dec_buddy_line_c),
        .dec_valid_o        (comp_dec_valid_o_c),
        .dec_dom_o          (comp_dec_dom_o_c),
        .dec_line_o         (comp_dec_line_o_c),
        .dec_link_beats_o   (comp_dec_beats_o_c),
        .dec_ras_healed_o   (comp_dec_healed_o_c),
        .dec_ras_scrub_req_o(comp_dec_scrub_o_c),
        .dec_ras_refetch_o  (comp_dec_refetch_o_c),
        .dec_ras_uncorr_o   (comp_dec_uncorr_o_c),
        .q_alloc_valid_i    (1'b0),
        .q_alloc_dom_i      ({DOM_W{1'b0}}),
        .q_alloc_idx_i      (3'd0),
        .q_alloc_ok_o       (comp_q_ok_c),
        .q_dom_iso_fault_o  (comp_q_fault_c),
        .q_free_valid_i     (1'b0),
        .q_free_idx_i       (3'd0),
        .q_used_mask_o      (comp_q_used_c),
        .q_owner_dom_flat_o (comp_q_owner_c)
`ifdef FORMAL
        ,
        .f_t64_valid_flat_o  (comp_f_t64_v_c),
        .f_t512_valid_flat_o (comp_f_t512_v_c),
        .f_t512_dom0_flat_o  (comp_f_t512_d0_c)
`endif
    );
  end else begin : g_moxor_raw_bypass
    // Raw 64B passthrough mode (used for compositional coherence-only formal proof)
    logic         dec_v_bypass_q;
    logic [511:0] dec_l_bypass_q;
    always_ff @(posedge clk_i) begin : ff_raw_dec_pipe
      if (rst_i) begin
        dec_v_bypass_q <= 1'b0;
        dec_l_bypass_q <= 512'd0;
      end else begin
        dec_v_bypass_q <= comp_dec_valid_c;
        dec_l_bypass_q <= comp_dec_stored_c;
      end
    end
    assign tpl_wr_reject_o      = 1'b0;
    assign comp_dom_epochs_c    = {(NUM_DOMAINS*8){1'b0}};
    assign comp_shadow_v_c      = 4'd0;
    assign comp_shadow_t64_c    = 256'd0;
    assign comp_enc_mode_c      = 3'd5;
    assign comp_enc_meta_c      = 5'd0;
    assign comp_enc_qcnt_c      = 3'd4;
    assign comp_enc_qmask_c     = 4'b1111;
    assign comp_enc_beats_c     = 4'd8;
    assign comp_enc_ras_mir_c   = 1'b0;
    assign comp_enc_buddy_mir_c = 1'b0;
    assign comp_enc_stored_c    = comp_enc_line_c;
    assign comp_dec_valid_o_c   = (CONST_LAT_EN && const_lat_en_i) ? dec_v_bypass_q : comp_dec_valid_c;
    assign comp_dec_dom_o_c     = comp_dec_dom_c;
    assign comp_dec_line_o_c    = (CONST_LAT_EN && const_lat_en_i) ? dec_l_bypass_q : comp_dec_stored_c;
    assign comp_dec_beats_o_c   = 4'd8;
    assign comp_dec_healed_o_c  = 1'b0;
    assign comp_dec_scrub_o_c   = 1'b0;
    assign comp_dec_refetch_o_c = 1'b0;
    assign comp_dec_uncorr_o_c  = 1'b0;
    assign comp_q_ok_c          = 1'b0;
    assign comp_q_fault_c       = 1'b0;
    assign comp_q_used_c        = 8'd0;
    assign comp_q_owner_c       = {(8*DOM_W){1'b0}};
`ifdef FORMAL
    assign comp_f_t64_v_c       = {(NUM_DOMAINS*4){1'b0}};
    assign comp_f_t512_v_c      = {(NUM_DOMAINS*2){1'b0}};
    assign comp_f_t512_d0_c     = 1024'd0;
`endif
  end

  // -------------------------------------------------------------------------
  // 8x 64-bit Reset-Free 1RW Data Sub-Banks (4x 16B Quanta Q0..Q3, SECDED)
  // Only the single winning Data Way and active 16B quanta assert `ce_i = 1`!
  // -------------------------------------------------------------------------
  logic [7:0]        data_ce_c;
  logic              data_we_c;
  logic [DWAY_W-1:0] data_way_c;
  logic [SET_W-1:0]  data_set_c;
  logic [511:0]      data_wline_c;
  logic [511:0]      data_rline_c;
  logic [7:0]        data_rvalid_c;
  logic [7:0]        data_sbe_c;
  logic [7:0]        data_dbe_c;
  logic [71:0]       sub_mbist_rdata_c [0:7];

  for (genvar sb = 0; sb < 8; sb = sb + 1) begin : g_data_subbank
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0] sub_syn_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic       sub_mbist_en_c;
    localparam int unsigned SB_STOR_W = ECC_EN ? 72 : 64;
    logic [SB_STOR_W-1:0] sub_mbist_wd_c;
    logic [SB_STOR_W-1:0] sub_mbist_rd_c;

    assign sub_mbist_en_c = mbist_en_i && (mbist_sub_i == 3'(sb));
    if (ECC_EN) begin : g_mb_72
      assign sub_mbist_wd_c      = mbist_wdata_i;
      assign sub_mbist_rdata_c[sb] = sub_mbist_rd_c;
    end else begin : g_mb_64
      assign sub_mbist_wd_c      = mbist_wdata_i[63:0];
      assign sub_mbist_rdata_c[sb] = {8'd0, sub_mbist_rd_c};
    end

    mosaic_sram_1rw #(
        .DATA_W                  (64),
        .DEPTH                   (NUM_SETS),
        .NUM_WAYS                (DATA_WAYS),
        .DATA_PACK_WAY_INTO_ADDR (DATA_PACK_WAY_INTO_ADDR),
        .BYTE_WE_EN              (1'b0),
        .ECC_EN                  (ECC_EN),
        .ICG_EN                  (ICG_EN)
    ) i_data_sram (
        .clk_i          (clk_i),
        .rst_i          (rst_i),
        .test_en_i      (test_en_i),
        .ce_i           (data_ce_c[sb]),
        .we_i           (data_we_c),
        .way_sel_i      (data_way_c),
        .addr_i         (data_set_c),
        .wmask_i        (8'hFF),
        .wdata_i        (data_wline_c[sb*64 +: 64]),
        .rdata_o        (data_rline_c[sb*64 +: 64]),
        .rvalid_o       (data_rvalid_c[sb]),
        .slp_i          (1'b0),
        .sd_i           (1'b0),
        .mbist_en_i     (sub_mbist_en_c),
        .mbist_ce_i     (mbist_ce_i),
        .mbist_we_i     (mbist_we_i),
        .mbist_way_i    (mbist_way_i),
        .mbist_addr_i   (mbist_set_i),
        .mbist_wdata_i  (sub_mbist_wd_c),
        .mbist_rdata_o  (sub_mbist_rd_c),
        .ecc_en_i       (1'b1),
        .ecc_sbe_o      (data_sbe_c[sb]),
        .ecc_dbe_o      (data_dbe_c[sb]),
        .ecc_syndrome_o (sub_syn_c)
    );
  end

  assign mbist_rdata_o     = sub_mbist_rdata_c[mbist_sub_i];
  assign data_subbank_ce_o = data_ce_c;

  // -------------------------------------------------------------------------
  // Tag Metadata Arrays (Resettable valid & version bits; reset-free 1D payload)
  // -------------------------------------------------------------------------
  localparam int unsigned TAG_META_W = TAG_W + 3 + 5 + DWAY_W + 1 + 1 + 1 + 1 + DOM_W;
  // Packed Tag Metadata: {tag, enc_mode[2:0], enc_meta[4:0], data_way, data_half, dirty, ras_mirrored, buddy_mirrored, dom_id}
  logic [TAG_WAYS-1:0]   tag_valid_q     [0:NUM_SETS-1];
  logic [TAG_WAYS-1:0]   tag_par_q       [0:NUM_SETS-1]; // Wave 24 P2-1: even parity over tag_meta_mem_q
  logic [DOM_W-1:0]      tag_dom_q       [0:NUM_SETS-1][0:TAG_WAYS-1];
  logic [7:0]            tag_ver_q       [0:NUM_SETS-1][0:TAG_WAYS-1];
  logic [7:0]            alloc_ver_ctr_q [0:NUM_SETS-1];
  logic [TWAY_W-1:0]     repl_ptr_q      [0:NUM_SETS-1];
  logic [TAG_META_W-1:0] tag_meta_mem_q  [0:NUM_SETS*TAG_WAYS-1]; // Reset-free 1D payload array

  // Per-Set Authentic ECC-Protected Buddy Tracker (for Dirty RAW_64B in RAS Mode)
  logic [NUM_SETS-1:0]   buddy_valid_q;
  logic [DWAY_W-1:0]     buddy_dway_q    [0:NUM_SETS-1];
  logic [TWAY_W-1:0]     buddy_tway_q    [0:NUM_SETS-1];
  logic [TAG_W-1:0]      buddy_tag_q     [0:NUM_SETS-1];
  logic [DOM_W-1:0]      buddy_dom_q     [0:NUM_SETS-1];
  logic [7:0]            buddy_ver_q     [0:NUM_SETS-1];

  // Pending 1-cycle Buddy SRAM Write Queue
  logic                  buddy_wr_pend_q;
  logic [SET_W-1:0]      buddy_wr_set_q;
  logic [DWAY_W-1:0]     buddy_wr_dway_q;
  logic [TWAY_W-1:0]     buddy_wr_tway_q;
  logic [TAG_W-1:0]      buddy_wr_tag_q;
  logic [DOM_W-1:0]      buddy_wr_dom_q;
  logic [7:0]            buddy_wr_ver_q;
  logic [511:0]          buddy_wr_line_q;

  // Pending 1-cycle MoXOR-RAS SRAM Scrub Writeback Queue (with live provenance revalidation)
  logic                  scrub_pend_q;
  logic [SET_W-1:0]      scrub_set_q;
  logic [TWAY_W-1:0]     scrub_tway_q;
  logic [DWAY_W-1:0]     scrub_dway_q;
  logic                  scrub_half_q;
  logic [TAG_W-1:0]      scrub_tag_q;
  logic [DOM_W-1:0]      scrub_dom_q;
  logic [7:0]            scrub_ver_q;
  logic                  scrub_dirty_q;
  logic [2:0]            scrub_mode_q;
  logic                  scrub_ras_mir_q;
  logic [511:0]          scrub_line_q;

  // Tag array write signals
  logic                 tag_we_c;
  logic [SET_W-1:0]     tag_wset_c;
  logic [TWAY_W-1:0]    tag_wway_c;
  logic [TAG_META_W-1:0] tag_wmeta_c;

  always_ff @(posedge clk_i) begin : ff_tag_payload
    if (tag_we_c) begin
      tag_meta_mem_q[{tag_wset_c, tag_wway_c}] <= tag_wmeta_c;
    end
  end

  // -------------------------------------------------------------------------
  // PRCT (4KB/16KB Page-Region Coherence Table) & SLO (Shared-Line Overlay)
  // -------------------------------------------------------------------------
  logic [PRCT_ENTRIES-1:0] prct_valid_q;
  logic [1:0]              prct_state_q    [0:PRCT_ENTRIES-1];
  logic [MID_W-1:0]        prct_owner_q    [0:PRCT_ENTRIES-1]; // PRIV owner or prev_owner in RW_UNC
  logic [NUM_MASTERS-1:0]  prct_sharers_q  [0:PRCT_ENTRIES-1];
  logic [PRCT_ENTRIES-1:0] prct_pg16k_q;
  logic [PRCT_ENTRIES-1:0] prct_exec_q;
  logic [PPN_W-1:0]        prct_ppn_q      [0:PRCT_ENTRIES-1];
  logic [7:0]              prct_epoch_q    [0:PRCT_ENTRIES-1];
  logic [PRCT_ENTRIES-1:0] prct_par_q; // Wave 24 P2-1: even parity over PRCT control fields

  function automatic logic prct_parity_calc(
      input logic [1:0]             st,
      input logic [MID_W-1:0]       own,
      input logic [NUM_MASTERS-1:0] sh,
      input logic                   pg16k,
      input logic                   ex,
      input logic [PPN_W-1:0]       ppn,
      input logic [7:0]             ep
  );
    begin
      prct_parity_calc = (^st) ^ (^own) ^ (^sh) ^ pg16k ^ ex ^ (^ppn) ^ (^ep);
    end
  endfunction

  logic [SLO_ENTRIES-1:0]  slo_valid_q;
  logic [1:0]              slo_state_q     [0:SLO_ENTRIES-1]; // NONE/BRANCH/TRUNK
  logic [NUM_MASTERS-1:0]  slo_sharers_q   [0:SLO_ENTRIES-1];
  logic [MID_W-1:0]        slo_owner_q     [0:SLO_ENTRIES-1];
  logic [LINE_ADDR_W-1:0]  slo_line_addr_q [0:SLO_ENTRIES-1];
  logic [15:0]             slo_version_q   [0:SLO_ENTRIES-1];

  // -------------------------------------------------------------------------
  // Preview-Hint 4-Entry Stride Filter (~0.8 kGE/bank, 0 SRAM, Domain-Isolated)
  // -------------------------------------------------------------------------
  logic [3:0]       ph_valid_q;
  logic [DOM_W-1:0] ph_dom_q    [0:3];
  logic [PA_W-1:0]  ph_last_pa_q[0:3];
  logic [11:0]      ph_stride_q [0:3];
  logic [1:0]       ph_conf_q   [0:3];
  logic [1:0]       ph_repl_q;
  logic             ph_out_v_q;
  logic [PA_W-1:0]  ph_out_pa_q;
  logic [DOM_W-1:0] ph_out_dom_q;

  assign preview_hint_valid_o = ph_out_v_q;
  assign preview_hint_pa_o    = ph_out_pa_q;
  assign preview_hint_dom_o   = ph_out_dom_q;

  // -------------------------------------------------------------------------
  // Bank Pipeline / MSHR Control State
  // -------------------------------------------------------------------------
  logic [2:0]             fsm_q;
  logic [NUM_MASTERS-1:0] rr_a_ptr_q;
  logic [NUM_MASTERS-1:0] rr_c_ptr_q;

  // Latched active transaction (A request)
  logic [MID_W-1:0]       req_master_q;
  logic [2:0]             req_opcode_q;
  logic [2:0]             req_param_q;
  logic [2:0]             req_size_q;
  logic [SRC_W-1:0]       req_source_q;
  logic [PA_W-1:0]        req_addr_q;
  logic [7:0]             req_mask_q;
  logic [63:0]            req_wdata_q;
  logic [DOM_W-1:0]       req_dom_q;
  logic                   req_pg16k_q;
  logic                   req_cas_q;
  logic                   req_dirty_wb_q;
  logic [63:0]            req_cas_cmp_q;

  // Resolved Tag / Coherence / MSHR context
  logic                   hit_q;
  logic [TWAY_W-1:0]      hit_tway_q;
  logic [DWAY_W-1:0]      hit_dway_q;
  logic                   hit_half_q;
  logic [7:0]             hit_ver_q;
  logic [2:0]             hit_enc_mode_q;
  logic [4:0]             hit_enc_meta_q;
  logic                   hit_dirty_q;
  logic                   hit_ras_mir_q;
  logic                   hit_buddy_mir_q;
  logic                   fastlane_hit_q;
  logic [NUM_MASTERS-1:0] probe_pend_mask_q;
  logic [NUM_MASTERS-1:0] probe_ack_wait_q;
  logic [1:0]             probe_cap_q;
  logic                   probe_got_dirty_q;
  logic [511:0]           mshr_line_q;
  logic                   mshr_line_valid_q;
  // Wave 22 STA cut (S3 -> S4): Register Data SRAM ECC output before MoXOR decode
  logic                   sram_rd_pend_q;
  logic                   buddy_rd_req_q;
  logic                   buddy_rd_pend_q;
  logic                   s3_sram_valid_q;
  logic [511:0]           s3_sram_line_q;
  logic                   s3_sram_h0_dbe_q;
  logic                   s3_sram_h1_dbe_q;
  logic                   s3_buddy_valid_q;
  logic [511:0]           s3_buddy_line_q;
  logic [AXI_BEAT_W-1:0]  axi_beat_cnt_q;
  logic                   axi_ar_sent_q;
  logic                   axi_r_err_q;
  logic                   wb_err_rsp_q;
  logic [1:0]             grant_param_q;
  logic [SINK_W-1:0]      grant_sink_q;
  logic [15:0]            last_line_ver_q;
  logic [63:0]            amo_old_word_q;
  logic                   need_data_wr_q;
  logic                   dirty_wb_committed_q;
  logic                   c_served_q;

  // Downstream AXI4 Dirty-Writeback / Write-Through Buffer (INCR 8-beat / 4-beat burst)
  logic                   wb_active_q;
  logic                   wb_wait_q;
  logic                   wb_aw_sent_q;
  logic                   wb_w_done_q;
  logic [AXI_BEAT_W-1:0]  wb_beat_cnt_q;
  logic [LINE_ADDR_W-1:0] wb_addr_q;
  logic [511:0]           wb_line_q;
  // 1-entry overflow queue for unsolicited Channel C ProbeAckData arriving while wb_active_q
  logic                   wb_pend_q;
  logic [LINE_ADDR_W-1:0] wb_pend_addr_q;
  logic [511:0]           wb_pend_line_q;
  // A ReleaseAck, a dirty probe response or an L1 dirty Put transfers custody
  // to this bank. On a failed writeback the backing line is untrustworthy, even
  // after tag replacement, a domain switch, CMO, or another write to the PA.
  // Save the first failed physical line. A second distinct failure contains
  // the entire bank without ever replacing the first failure record. Reset
  // clears containment only as part of recovery with valid backing memory.
  logic                   wb_poison_valid_q, wb_poison_all_q;
  logic [LINE_ADDR_W-1:0] wb_poison_addr_q;
  logic                   wb_b_fire_c, wb_custody_fail_c;
  logic                   req_dirty_put_c;
  assign req_dirty_put_c = req_dirty_wb_q &&
                           ((req_opcode_q == OP_A_PUT_FULL) || (req_opcode_q == OP_A_PUT_PARTIAL));
  assign wb_b_fire_c       = axi_bvalid_i && axi_bready_o;
  assign wb_custody_fail_c = wb_b_fire_c && (axi_bresp_i != 2'b00) &&
                             (!wb_wait_q || probe_got_dirty_q || req_dirty_put_c);

  // Pending ReleaseAck (from voluntary Channel C Release/ReleaseData)
  logic                   rel_ack_pend_q;
  logic [MID_W-1:0]       rel_ack_master_q;
  logic [2:0]             rel_ack_size_q;
  logic [SRC_W-1:0]       rel_ack_source_q;

  // Broadcast & UOC invalidation pulse registers
  logic                   page_inv_v_q;
  logic [PPN_W-1:0]       page_inv_ppn_q;
  logic                   page_inv_pg16k_q;
  logic [7:0]             page_inv_epoch_q;
  logic                   uoc_inv_v_q;
  logic [PA_W-1:0]        uoc_inv_pa_q;
  logic                   ras_healed_q;
  logic                   ras_refetch_q;
  logic                   ras_uncorr_q;

  // Telemetry counters
  logic [31:0]            stat_hits_q;
  logic [31:0]            stat_misses_q;
  logic [31:0]            stat_probes_q;
  logic [31:0]            stat_zero_hits_q;
  logic [31:0]            stat_comp_16b_q;
  logic [31:0]            stat_comp_32b_q;
  logic [31:0]            stat_fastlane_hits_q;

  // -------------------------------------------------------------------------
  // S0: Strict Priority Channel Arbitration (`E > C > Refill > A`)
  // -------------------------------------------------------------------------
  // Channel E (`GrantAck`) is ALWAYS ready (never blocked by anything!)
  assign tl_e_ready_o = {NUM_MASTERS{1'b1}};

  logic e_any_fire_c;
  logic e_matches_sink_c;
  always_comb begin : comb_e_match
    e_any_fire_c     = |tl_e_valid_i;
    e_matches_sink_c = 1'b0;
    for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
      if (tl_e_valid_i[m] && (tl_e_sink_i[m*SINK_W +: SINK_W] == grant_sink_q)) begin
        e_matches_sink_c = 1'b1;
      end
    end
  end

  // Channel C arbitration (strictly higher priority than A; NEVER blocked by A!)
  // Filter per-master eligibility BEFORE RR pick so a blocked voluntary Release
  // never head-of-line blocks a ProbeAck from another master!
  logic [NUM_MASTERS-1:0] c_elig_vec_c;
  logic [NUM_MASTERS-1:0] c_grant_oh_c;
  logic [MID_W-1:0]       c_grant_mid_c;
  logic                   c_can_accept_c;
  logic [2:0]             c_op_c;
  logic [2:0]             c_param_c;
  logic [2:0]             c_size_c;
  logic [SRC_W-1:0]       c_src_c;
  logic [PA_W-1:0]        c_addr_c;
  logic [511:0]           c_line_c;
  logic [DOM_W-1:0]       c_dom_c;

`ifdef MOSAIC_L2_MUTANT_C_BLOCKED_BY_A
  // Negative-control mutant: illegally blocks Channel C when Channel A is valid
  // or waiting in MSHR (creates classic TL-C priority inversion deadlock!).
  assign c_elig_vec_c = (!(|tl_a_valid_i) && (fsm_q == ST_IDLE)) ? tl_c_valid_i : {NUM_MASTERS{1'b0}};
`else
  always_comb begin : comb_c_elig
    c_elig_vec_c = {NUM_MASTERS{1'b0}};
    for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
      logic [2:0] m_op;
      logic       m_is_pa;
      logic       m_req_line, m_lookup_set, m_probe_match, m_background_ok;
      m_op    = tl_c_opcode_i[m*3 +: 3];
      m_is_pa = (m_op == OP_C_PROBE_ACK) || (m_op == OP_C_PROBE_ACK_DATA);
      m_req_line = tl_c_addr_i[m*PA_W+6 +: LINE_ADDR_W] == req_addr_q[PA_W-1:6];
      // The lookup edge has not yet latched the current hit's tag/data way.
      // After that edge the allocator can reserve it for a concurrent A.
      m_lookup_set = (fsm_q == ST_TAG_DIR) &&
                     (tl_c_addr_i[m*PA_W+6 +: SET_W] == req_addr_q[6 +: SET_W]);
      m_probe_match = ((fsm_q == ST_PROBE_SEND) || (fsm_q == ST_PROBE_WAIT)) && m_req_line;
      // A matching ProbeAckData has a reserved MSHR destination. Other dirty
      // C traffic needs a writeback slot and cannot replace an active
      // same-line transaction while its response or refill is in flight.
      m_background_ok = ((fsm_q == ST_IDLE) || !m_req_line) && !m_lookup_set && (!wb_pend_q || wb_b_fire_c) &&
                        !axi_arvalid_o; // preserve an offered AR across downstream stalls
      if (tl_c_valid_i[m]) begin
        c_elig_vec_c[m] = m_is_pa ? (!ztso_snoop_busy_i[m] &&
                                      ((m_op == OP_C_PROBE_ACK) || m_probe_match || m_background_ok))
                                  : (!rel_ack_pend_q && (fsm_q == ST_IDLE) && !wb_active_q);
      end
    end
  end
`endif

  assign c_grant_oh_c   = rr_pick_onehot(c_elig_vec_c, rr_c_ptr_q);
  assign c_grant_mid_c  = oh_to_idx(c_grant_oh_c);
  assign c_can_accept_c = |c_elig_vec_c;
  assign tl_c_ready_o   = c_can_accept_c ? c_grant_oh_c : {NUM_MASTERS{1'b0}};

  always_comb begin : comb_c_mux
    c_op_c    = 3'd0;
    c_param_c = 3'd0;
    c_size_c  = 3'd0;
    c_src_c   = {SRC_W{1'b0}};
    c_addr_c  = {PA_W{1'b0}};
    c_line_c  = 512'd0;
    c_dom_c   = {DOM_W{1'b0}};
    for (int unsigned m = 0; m < NUM_MASTERS; m = m + 1) begin
      if (c_grant_oh_c[m]) begin
        c_op_c    = tl_c_opcode_i[m*3 +: 3];
        c_param_c = tl_c_param_i[m*3 +: 3];
        c_size_c  = tl_c_size_i[m*3 +: 3];
        c_src_c   = tl_c_source_i[m*SRC_W +: SRC_W];
        c_addr_c  = tl_c_addr_i[m*PA_W +: PA_W];
        c_line_c  = tl_c_line_i[m*512 +: 512];
        c_dom_c   = tl_c_dom_i[m*DOM_W +: DOM_W];
      end
    end
  end

  logic c_is_probe_ack_c;
  logic c_is_release_c;
  logic c_has_data_c;
  assign c_is_probe_ack_c = (c_op_c == OP_C_PROBE_ACK) || (c_op_c == OP_C_PROBE_ACK_DATA);
  assign c_is_release_c   = (c_op_c == OP_C_RELEASE)   || (c_op_c == OP_C_RELEASE_DATA);
  assign c_has_data_c     = (c_op_c == OP_C_PROBE_ACK_DATA) || (c_op_c == OP_C_RELEASE_DATA);

  // Wave 24 P0-17/18/22/P1-1: Physical L2 CMO (clean/inval/flush) acceptance
  logic                   cmo_can_accept_c;
  logic [SET_W-1:0]       cmo_set_c;
  logic [TAG_W-1:0]       cmo_tag_c;
  logic [LINE_ADDR_W-1:0] cmo_line_addr_c;
  logic [SLO_W-1:0]       cmo_slo_idx_c;

  assign cmo_set_c        = cmo_req_pa_i[6 +: SET_W];
  assign cmo_tag_c        = cmo_req_pa_i[PA_W-1 : 6+SET_W];
  assign cmo_line_addr_c  = cmo_req_pa_i[PA_W-1:6];
  assign cmo_slo_idx_c    = cmo_line_addr_c[SLO_W-1:0];
  assign cmo_req_ready_o  = (fsm_q == ST_IDLE) && !wb_active_q && !wb_pend_q &&
                            !c_can_accept_c && !rel_ack_pend_q;
  assign cmo_can_accept_c = cmo_req_valid_i && cmo_req_ready_o;

  // Channel A arbitration (strictly lower priority than E, C, and CMO!)
  logic [NUM_MASTERS-1:0] a_grant_oh_c;
  logic [MID_W-1:0]       a_grant_mid_c;
  logic                   a_can_accept_c;
  logic [LINE_ADDR_W-1:0] a_line_addr_c;
  logic [2:0]             a_opcode_c;
  logic                   a_wb_conflict_c, a_quarantined_c, a_deny_dirty_put_c;

  assign a_grant_oh_c   = rr_pick_onehot(tl_a_valid_i, rr_a_ptr_q);
  assign a_grant_mid_c  = oh_to_idx(a_grant_oh_c);
  assign a_line_addr_c  = tl_a_addr_i[a_grant_mid_c*PA_W+6 +: LINE_ADDR_W];
  assign a_opcode_c     = tl_a_opcode_i[a_grant_mid_c*3 +: 3];
  assign a_deny_dirty_put_c = tl_a_dirty_wb_i[a_grant_mid_c] && tl_a_deny_dirty_wb_i[a_grant_mid_c] &&
                              ((a_opcode_c == OP_A_PUT_FULL) || (a_opcode_c == OP_A_PUT_PARTIAL));
  // Until B, even an L2 hit must not pass a same-line background write.
  // Once the first fault is recorded a different B error can quarantine
  // the whole bank, so wait for outstanding writes before admitting more A.
  // A clamped dirty Put only records a failure and returns a denied Ack. It
  // can complete even if a previously offered background AXI write is held.
  assign a_wb_conflict_c = !a_deny_dirty_put_c && !wb_poison_all_q &&
      ((wb_active_q && (wb_poison_valid_q || (wb_addr_q == a_line_addr_c))) ||
       (wb_pend_q && (wb_poison_valid_q || (wb_pend_addr_q == a_line_addr_c))));
  function automatic logic line_poisoned(input logic [LINE_ADDR_W-1:0] line);
    line_poisoned = wb_poison_all_q || (wb_poison_valid_q && (wb_poison_addr_q == line));
  endfunction
  assign a_quarantined_c = a_deny_dirty_put_c || line_poisoned(a_line_addr_c);
  for (genvar q = 0; q < 2; q++) begin : g_bypass_poison
    assign bypass_poison_o[q] = line_poisoned(bypass_line_i[q*LINE_ADDR_W +: LINE_ADDR_W]);
  end
  assign a_can_accept_c = (fsm_q == ST_IDLE) && !c_can_accept_c && !rel_ack_pend_q &&
                          !cmo_req_valid_i && !a_wb_conflict_c && (|tl_a_valid_i);
  assign tl_a_ready_o   = a_can_accept_c ? a_grant_oh_c : {NUM_MASTERS{1'b0}};

  // -------------------------------------------------------------------------
  // S1/S2 Combinational Tag, PRCT, and SLO Lookup for Latched Request
  // -------------------------------------------------------------------------
  logic [SET_W-1:0]       req_set_c;
  logic [TAG_W-1:0]       req_tag_c;
  logic [LINE_ADDR_W-1:0] req_line_addr_c;
  logic [PPN_W-1:0]       req_ppn_c;
  logic [PRCT_W-1:0]      req_prct_idx_c;
  logic [SLO_W-1:0]       req_slo_idx_c;
  logic                   req_needs_write_c;
  logic                   req_is_acquire_c;
  logic                   req_is_amo_c;

  assign req_set_c       = req_addr_q[6 +: SET_W];
  assign req_tag_c       = req_addr_q[PA_W-1 : 6+SET_W];
  assign req_line_addr_c = req_addr_q[PA_W-1:6];
  assign req_ppn_c       = req_pg16k_q ? {req_addr_q[PA_W-1:14], 2'b00} : req_addr_q[PA_W-1:12];
  assign req_prct_idx_c  = req_ppn_c[PRCT_W-1:0];
  assign req_slo_idx_c   = req_line_addr_c[SLO_W-1:0];

  assign req_is_acquire_c = (req_opcode_q == OP_A_ACQ_BLOCK) || (req_opcode_q == OP_A_ACQ_PERM);
  assign req_is_amo_c     = (req_opcode_q == OP_A_ARITH) || (req_opcode_q == OP_A_LOGIC) || req_cas_q;
  assign req_needs_write_c = (req_opcode_q == OP_A_PUT_FULL) ||
                             (req_opcode_q == OP_A_PUT_PARTIAL) ||
                             req_is_amo_c ||
                             (req_opcode_q == OP_A_ACQ_PERM) ||
                             ((req_opcode_q == OP_A_ACQ_BLOCK) &&
                              ((req_param_q == GROW_NTOT) || (req_param_q == GROW_BTOT)));

  // Parallel Tag Comparison across TAG_WAYS (shared read port for CMO lookup + P2-1 tag parity!)
  logic                   tag_hit_c;
  logic [TWAY_W-1:0]      tag_hit_way_c;
  logic [DWAY_W-1:0]      tag_hit_dway_c;
  logic                   tag_hit_half_c;
  logic [7:0]             tag_hit_ver_c;
  logic [2:0]             tag_hit_mode_c;
  logic [4:0]             tag_hit_meta_c;
  logic                   tag_hit_dirty_c;
  logic                   tag_hit_ras_mir_c;
  logic                   tag_hit_buddy_c;
  logic [DOM_W-1:0]       tag_hit_dom_c;
  logic [TWAY_W-1:0]      tag_alloc_way_c;
  logic [TAG_WAYS-1:0]    cmo_hit_ways_c;
  logic                   tag_par_err_c;
  logic [SET_W-1:0]       tag_lk_set_c;

  assign tag_lk_set_c = ((fsm_q == ST_IDLE) && cmo_req_valid_i) ? cmo_set_c : req_set_c;

  always_comb begin : comb_tag_lookup
    logic found_inv_way;
    found_inv_way     = 1'b0;
    tag_hit_c         = 1'b0;
    tag_hit_way_c     = {TWAY_W{1'b0}};
    tag_hit_dway_c    = {DWAY_W{1'b0}};
    tag_hit_half_c    = 1'b0;
    tag_hit_ver_c     = 8'd0;
    tag_hit_mode_c    = 3'd5;
    tag_hit_meta_c    = 5'd0;
    tag_hit_dirty_c   = 1'b0;
    tag_hit_ras_mir_c = 1'b0;
    tag_hit_buddy_c   = 1'b0;
    tag_hit_dom_c     = {DOM_W{1'b0}};
    tag_alloc_way_c   = repl_ptr_q[req_set_c];
    cmo_hit_ways_c    = {TAG_WAYS{1'b0}};
    tag_par_err_c     = 1'b0;

    for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
      logic [TAG_META_W-1:0] entry_v;
      logic [TAG_W-1:0]      e_tag;
      logic [2:0]            e_mode;
      logic [4:0]            e_meta;
      logic [DWAY_W-1:0]     e_dway;
      logic                  e_half;
      logic                  e_dirty;
      logic                  e_ras;
      logic                  e_buddy;
      logic [DOM_W-1:0]      e_dom;

      entry_v = tag_meta_mem_q[{tag_lk_set_c, TWAY_W'(w)}];
      {e_tag, e_mode, e_meta, e_dway, e_half, e_dirty, e_ras, e_buddy, e_dom} = entry_v;

      if (tag_valid_q[tag_lk_set_c][w] && (e_tag == cmo_tag_c)) begin
        cmo_hit_ways_c[w] = 1'b1;
      end
      if (ECC_EN && (fsm_q == ST_TAG_DIR) && tag_valid_q[tag_lk_set_c][w] &&
          ((^entry_v) != tag_par_q[tag_lk_set_c][w])) begin
        tag_par_err_c = 1'b1;
      end
      if (!tag_valid_q[tag_lk_set_c][w] && !found_inv_way) begin
        tag_alloc_way_c = TWAY_W'(w);
        found_inv_way   = 1'b1;
      end
      if (tag_valid_q[tag_lk_set_c][w] && (e_tag == req_tag_c) && !tag_hit_c) begin
        if (!strict_dom_iso_i || !STRICT_DOM_ISO || (e_dom == req_dom_q)) begin
          tag_hit_c         = 1'b1;
          tag_hit_way_c     = TWAY_W'(w);
          tag_hit_dway_c    = e_dway;
          tag_hit_half_c    = e_half;
          tag_hit_ver_c     = tag_ver_q[tag_lk_set_c][w];
          tag_hit_mode_c    = e_mode;
          tag_hit_meta_c    = e_meta;
          tag_hit_dirty_c   = e_dirty;
          tag_hit_ras_mir_c = e_ras;
          tag_hit_buddy_c   = e_buddy;
          tag_hit_dom_c     = e_dom;
        end
      end
    end
  end

  // PRCT + SLO Coherence Lookup & Targeted Probe Computation
  logic                   prct_hit_c;
  logic [1:0]             prct_st_c;
  logic [MID_W-1:0]       prct_own_c;
  logic                   slo_hit_c;
  logic [NUM_MASTERS-1:0] req_m_oh_c;
  logic [NUM_MASTERS-1:0] other_m_mask_c;
  logic [NUM_MASTERS-1:0] probe_targets_c;
  logic [1:0]             probe_target_cap_c;
  logic                   pod_fastlane_ok_c;

  assign req_m_oh_c     = idx_to_oh(req_master_q);
  assign other_m_mask_c = ~req_m_oh_c;

  assign prct_hit_c = prct_valid_q[req_prct_idx_c] &&
                      (prct_ppn_q[req_prct_idx_c] == req_ppn_c) &&
                      (prct_pg16k_q[req_prct_idx_c] == req_pg16k_q);
  assign prct_st_c  = prct_hit_c ? prct_state_q[req_prct_idx_c] : PRCT_INVALID;
  assign prct_own_c = prct_owner_q[req_prct_idx_c];

  assign slo_hit_c  = slo_valid_q[req_slo_idx_c] &&
                      (slo_line_addr_q[req_slo_idx_c] == req_line_addr_c);

  always_comb begin : comb_coh_probes
    probe_targets_c    = {NUM_MASTERS{1'b0}};
    probe_target_cap_c = req_needs_write_c ? CAP_TON : CAP_TOB;

    if (slo_hit_c) begin
      // Exact per-line tracking in SLO
      if (req_needs_write_c) begin
        probe_targets_c    = (slo_sharers_q[req_slo_idx_c] |
                              ((slo_state_q[req_slo_idx_c] == SLO_TRUNK) ? idx_to_oh(slo_owner_q[req_slo_idx_c]) : {NUM_MASTERS{1'b0}}))
                             & other_m_mask_c;
        probe_target_cap_c = CAP_TON;
      end else begin
        // Read only needs to probe if another master holds TRUNK
        if ((slo_state_q[req_slo_idx_c] == SLO_TRUNK) && (slo_owner_q[req_slo_idx_c] != req_master_q)) begin
          probe_targets_c    = idx_to_oh(slo_owner_q[req_slo_idx_c]);
          probe_target_cap_c = CAP_TOB;
        end
      end
    end else if (prct_hit_c) begin
      case (prct_st_c)
        PRCT_PRIV_CORE: begin
          if (prct_own_c == req_master_q) begin
            // 0-probe private-page fast path!
            probe_targets_c = {NUM_MASTERS{1'b0}};
          end else begin
            // Sound single-line targeted promotion PRIV_CORE(i) -> RW_SHARED_UNC(prev_owner=i)
`ifdef MOSAIC_L2_MUTANT_SKIP_PRCT_PROMOTE_PROBE
            // Negative-control mutant: skips targeted probe to prev_owner!
            probe_targets_c = {NUM_MASTERS{1'b0}};
`else
            probe_targets_c    = idx_to_oh(prct_own_c);
            probe_target_cap_c = req_needs_write_c ? CAP_TON : CAP_TOB;
`endif
          end
        end

        PRCT_RO_SHARED: begin
          if (req_needs_write_c) begin
            probe_targets_c    = prct_sharers_q[req_prct_idx_c] & other_m_mask_c;
            probe_target_cap_c = CAP_TON;
          end else begin
            probe_targets_c = {NUM_MASTERS{1'b0}};
          end
        end

        PRCT_RW_SHARED_UNC: begin
          // Untracked line in an uncertain shared page: probe prev_owner if != req_master
          if (prct_own_c != req_master_q) begin
`ifdef MOSAIC_L2_MUTANT_SKIP_PRCT_PROMOTE_PROBE
            probe_targets_c = {NUM_MASTERS{1'b0}};
`else
            probe_targets_c    = idx_to_oh(prct_own_c);
            probe_target_cap_c = req_needs_write_c ? CAP_TON : CAP_TOB;
`endif
          end else begin
            probe_targets_c = {NUM_MASTERS{1'b0}};
          end
        end

        default: begin
          probe_targets_c = {NUM_MASTERS{1'b0}};
        end
      endcase
    end
  end

  // Pod-Elastic Local Home-Bank 3-Cycle Fast-Lane Eligibility
  // Gated off while a 1-cycle buddy write or RAS scrub writeback is pending so S1/S2 leaves SRAM free
  assign pod_fastlane_ok_c = pod_fused_en_i &&
                             (req_master_q == pod_home_master_i) &&
                             prct_hit_c && (prct_st_c == PRCT_PRIV_CORE) &&
                             (prct_own_c == pod_home_master_i) &&
                             tag_hit_c && !(|probe_targets_c) && !(|tl_c_valid_i) &&
                             !buddy_wr_pend_q && !scrub_pend_q;

  // -------------------------------------------------------------------------
  // Channel B Probe Selection (lowest set bit in probe_pend_mask_q)
  // -------------------------------------------------------------------------
  logic [NUM_MASTERS-1:0] b_pick_oh_c;
  logic [MID_W-1:0]       b_pick_mid_c;
  assign b_pick_oh_c  = rr_pick_onehot(probe_pend_mask_q, {{(NUM_MASTERS-1){1'b0}}, 1'b1});
  assign b_pick_mid_c = oh_to_idx(b_pick_oh_c);

  assign tl_b_valid_o  = (fsm_q == ST_PROBE_SEND) && (|probe_pend_mask_q);
  assign tl_b_master_o = b_pick_mid_c;
  assign tl_b_opcode_o = (probe_cap_q == CAP_TON) ? OP_B_PROBE_BLOCK : OP_B_PROBE_PERM;
  assign tl_b_param_o  = probe_cap_q;
  assign tl_b_size_o   = 3'd6; // 64B cache line
  assign tl_b_source_o = req_source_q;
  assign tl_b_addr_o   = {req_addr_q[PA_W-1:6], 6'b000000};

  // Ztso snoop export on Probe(toN)
  assign ztso_snoop_valid_o  = tl_b_valid_o && (probe_cap_q == CAP_TON);
  assign ztso_snoop_master_o = b_pick_mid_c;
  assign ztso_snoop_pa_o     = tl_b_addr_o;

  // -------------------------------------------------------------------------
  // Data SRAM & MoXOR Encoder/Decoder Wiring
  // -------------------------------------------------------------------------
  function automatic logic [3:0] mode_to_qmask(
      input logic [2:0] enc_mode,
      input logic       ras_mir
  );
    begin
      if (ras_mir) begin
        mode_to_qmask = 4'b1111;
      end else begin
        case (enc_mode)
          3'd0:    mode_to_qmask = 4'b0000; // ZERO_0B -> 0% Data SRAM power!
          3'd1,
          3'd2:    mode_to_qmask = 4'b0001; // 16B -> Q0 only (2/8 sub-banks!)
          3'd3,
          3'd4:    mode_to_qmask = 4'b0011; // 32B -> Q0..Q1 (4/8 sub-banks!)
          default: mode_to_qmask = 4'b1111; // RAW_64B
        endcase
      end
    end
  endfunction

  logic [3:0] base_qmask_rd_c;
  logic [3:0] active_qmask_rd_c;
  assign base_qmask_rd_c   = mode_to_qmask(hit_enc_mode_q, hit_ras_mir_q);
  assign active_qmask_rd_c = (hit_half_q && !hit_ras_mir_q && (hit_enc_mode_q != 3'd5))
                             ? {base_qmask_rd_c[1:0], 2'b00}
                             : base_qmask_rd_c;

  // Helper to expand 4-bit quantum mask to 8-bit 64b sub-bank CE mask
  function automatic logic [7:0] qmask_to_subce(input logic [3:0] qm);
    begin
      qmask_to_subce = {qm[3], qm[3], qm[2], qm[2], qm[1], qm[1], qm[0], qm[0]};
    end
  endfunction

  // -------------------------------------------------------------------------
  // Dedicated Channel C Tag Lookup, Non-Aliasing Half-Way Slot Allocator,
  // Buddy Partner-Way Selector & Scrub Provenance Revalidator
  // -------------------------------------------------------------------------
  logic [SET_W-1:0]      c_set_c;
  logic [TAG_W-1:0]      c_tag_c;
  logic                  c_matches_active_probe_c;
  logic [DOM_W-1:0]      c_eff_dom_c;
  logic                  c_avoid_mshr_c;
  logic                  c_tag_hit_c;
  logic [TWAY_W-1:0]     c_hit_tway_c;
  logic [DWAY_W-1:0]     c_hit_dway_c;
  logic                  c_hit_half_c;
  logic [2:0]            c_hit_mode_c;
  logic [TWAY_W-1:0]     c_alloc_tway_c;
  logic [TWAY_W-1:0]     c_target_tway_c;

  assign c_set_c = c_addr_c[6 +: SET_W];
  assign c_tag_c = c_addr_c[PA_W-1 : 6+SET_W];
  assign c_matches_active_probe_c =
      c_is_probe_ack_c &&
      ((fsm_q == ST_PROBE_SEND) || (fsm_q == ST_PROBE_WAIT)) &&
      (c_addr_c[PA_W-1:6] == req_line_addr_c);
  assign c_eff_dom_c = c_matches_active_probe_c ? req_dom_q : c_dom_c;
  assign c_avoid_mshr_c =
      (fsm_q != ST_IDLE) && (c_set_c == req_set_c) && !c_matches_active_probe_c;

  always_comb begin : comb_c_tag_lookup
    logic found_inv_c;
    found_inv_c    = 1'b0;
    c_tag_hit_c    = 1'b0;
    c_hit_tway_c   = {TWAY_W{1'b0}};
    c_hit_dway_c   = {DWAY_W{1'b0}};
    c_hit_half_c   = 1'b0;
    c_hit_mode_c   = 3'd5;
    c_alloc_tway_c = repl_ptr_q[c_set_c];

    if (c_avoid_mshr_c && (TAG_WAYS >= 2) && (c_alloc_tway_c == hit_tway_q)) begin
      c_alloc_tway_c = hit_tway_q + {{(TWAY_W-1){1'b0}}, 1'b1};
    end

    for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic [TAG_META_W-1:0] entry_v;
      logic [TAG_W-1:0]      e_tag;
      logic [2:0]            e_mode;
      logic [4:0]            e_meta;
      logic [DWAY_W-1:0]     e_dway;
      logic                  e_half;
      logic                  e_dirty;
      logic                  e_ras;
      logic                  e_buddy;
      logic [DOM_W-1:0]      e_dom;
      /* verilator lint_on UNUSEDSIGNAL */

      entry_v = tag_meta_mem_q[{c_set_c, TWAY_W'(w)}];
      {e_tag, e_mode, e_meta, e_dway, e_half, e_dirty, e_ras, e_buddy, e_dom} = entry_v;

      if (!tag_valid_q[c_set_c][w] && !found_inv_c &&
          !(c_avoid_mshr_c && (TWAY_W'(w) == hit_tway_q))) begin
        c_alloc_tway_c = TWAY_W'(w);
        found_inv_c    = 1'b1;
      end
      if (tag_valid_q[c_set_c][w] && (e_tag == c_tag_c) && !c_tag_hit_c) begin
        if (!strict_dom_iso_i || !STRICT_DOM_ISO || (e_dom == c_eff_dom_c)) begin
          c_tag_hit_c  = 1'b1;
          c_hit_tway_c = TWAY_W'(w);
          c_hit_dway_c = e_dway;
          c_hit_half_c = e_half;
          c_hit_mode_c = e_mode;
        end
      end
    end
  end

  assign c_target_tway_c = c_tag_hit_c ? c_hit_tway_c :
                           (c_matches_active_probe_c ? hit_tway_q : c_alloc_tway_c);

  // Live provenance revalidation for queued RAS scrub
  logic        scrub_still_valid_c;
  logic        scrub_cur_dirty_c;
  logic        scrub_cur_buddy_c;
  always_comb begin : comb_scrub_reval
    /* verilator lint_off UNUSEDSIGNAL */
    logic [TAG_META_W-1:0] sc_entry_v;
    logic [TAG_W-1:0]      sc_tag;
    logic [2:0]            sc_mode;
    logic [4:0]            sc_meta;
    logic [DWAY_W-1:0]     sc_dway;
    logic                  sc_half;
    logic                  sc_dirty;
    logic                  sc_ras;
    logic                  sc_buddy;
    logic [DOM_W-1:0]      sc_dom;
    /* verilator lint_on UNUSEDSIGNAL */

    sc_entry_v = tag_meta_mem_q[{scrub_set_q, scrub_tway_q}];
    {sc_tag, sc_mode, sc_meta, sc_dway, sc_half, sc_dirty, sc_ras, sc_buddy, sc_dom} = sc_entry_v;

    scrub_cur_dirty_c   = sc_dirty;
    scrub_cur_buddy_c   = sc_buddy;
    scrub_still_valid_c = scrub_pend_q &&
                          tag_valid_q[scrub_set_q][scrub_tway_q] &&
                          (sc_mode != 3'd0) &&
                          (sc_mode == scrub_mode_q) &&
                          (sc_ras  == scrub_ras_mir_q) &&
                          (sc_tag  == scrub_tag_q) &&
                          (sc_dom  == scrub_dom_q) &&
                          (sc_dway == scrub_dway_q) &&
                          (sc_half == scrub_half_q) &&
                          (tag_ver_q[scrub_set_q][scrub_tway_q] == scrub_ver_q);
  end

  // Live provenance revalidation for pending 1-cycle buddy SRAM write
  logic buddy_wr_still_valid_c;
  always_comb begin : comb_buddy_wr_reval
    /* verilator lint_off UNUSEDSIGNAL */
    logic [TAG_META_W-1:0] bw_entry_v;
    logic [TAG_W-1:0]      bw_tag;
    logic [2:0]            bw_mode;
    logic [4:0]            bw_meta;
    logic [DWAY_W-1:0]     bw_dway;
    logic                  bw_half;
    logic                  bw_dirty;
    logic                  bw_ras;
    logic                  bw_buddy;
    logic [DOM_W-1:0]      bw_dom;
    /* verilator lint_on UNUSEDSIGNAL */

    bw_entry_v = tag_meta_mem_q[{buddy_wr_set_q, buddy_wr_tway_q}];
    {bw_tag, bw_mode, bw_meta, bw_dway, bw_half, bw_dirty, bw_ras, bw_buddy, bw_dom} = bw_entry_v;

    buddy_wr_still_valid_c = buddy_wr_pend_q &&
                             (ras_mode_i != 2'b00) &&
                             tag_valid_q[buddy_wr_set_q][buddy_wr_tway_q] &&
                             (bw_mode == 3'd5) &&
                             bw_dirty &&
                             (bw_dway != buddy_wr_dway_q) &&
                             (bw_tag  == buddy_wr_tag_q) &&
                             (bw_dom  == buddy_wr_dom_q) &&
                             (tag_ver_q[buddy_wr_set_q][buddy_wr_tway_q] == buddy_wr_ver_q);
  end

  // Authentic buddy hit check for active request in req_set_c
  logic auth_buddy_hit_c;
  assign auth_buddy_hit_c = (ras_mode_i != 2'b00) &&
                            buddy_valid_q[req_set_c] &&
                            (buddy_tway_q[req_set_c] == hit_tway_q) &&
                            (buddy_tag_q[req_set_c]  == req_tag_c) &&
                            (buddy_dom_q[req_set_c]  == req_dom_q) &&
                            (buddy_ver_q[req_set_c]  == hit_ver_q);

  // Writeback / refill / store / scrub data preparation -> MoXOR encoder
  logic [511:0] write_line_src_c;
  logic         c_dirty_write_c;
  logic         wb_needed_c;
  logic         mshr_store_dirty_c;
  logic         mshr_data_write_c;
  logic         fastlane_sram_rd_c;
  logic         sram_port_busy_hi_c;
  logic         buddy_wr_exec_c;
  logic         scrub_exec_c;

  assign c_dirty_write_c     = c_can_accept_c && c_has_data_c;
  assign wb_needed_c         = (req_needs_write_c && !req_is_acquire_c) || probe_got_dirty_q;
  assign mshr_store_dirty_c  = (ras_mode_i != 2'b00)
                               ? (hit_dirty_q || req_needs_write_c || probe_got_dirty_q)
                               : (wb_needed_c ? 1'b0 : (hit_dirty_q || req_needs_write_c));
  assign mshr_data_write_c   = (fsm_q == ST_DECODE_RSP) && need_data_wr_q && !axi_r_err_q &&
                               !buddy_rd_req_q && !buddy_rd_pend_q && !sram_rd_pend_q &&
                               !c_dirty_write_c && !mbist_en_i &&
                               !(wb_needed_c && (wb_active_q || wb_pend_q));
  assign fastlane_sram_rd_c  = (fsm_q == ST_TAG_DIR) && pod_fastlane_ok_c &&
                               !req_needs_write_c && (tag_hit_mode_c != 3'd0);
  assign sram_port_busy_hi_c = c_dirty_write_c || fastlane_sram_rd_c ||
                               (fsm_q == ST_DATA_RD) ||
                               ((fsm_q == ST_DECODE_RSP) && buddy_rd_req_q) ||
                               mshr_data_write_c || mbist_en_i;
  assign buddy_wr_exec_c     = !sram_port_busy_hi_c && buddy_wr_still_valid_c;
  assign scrub_exec_c        = !sram_port_busy_hi_c && !buddy_wr_exec_c && scrub_still_valid_c &&
      !(dom_flush_valid_i && dom_flush_id_i == scrub_dom_q) &&
      !(cmo_can_accept_c && cmo_req_op_i[0] &&
        (cmo_req_all_i || (cmo_set_c == scrub_set_q && cmo_tag_c == scrub_tag_q)));

  always_comb begin : comb_enc_feed
    comp_enc_valid_c = 1'b0;
    comp_enc_dom_c   = req_dom_q;
    comp_enc_dirty_c = 1'b0;
    write_line_src_c = mshr_line_q;

    if (c_dirty_write_c) begin
      comp_enc_valid_c = 1'b1;
      comp_enc_dom_c   = c_eff_dom_c;
      comp_enc_dirty_c = !c_is_release_c;
      write_line_src_c = c_line_c;
    end else if (mshr_data_write_c) begin
      comp_enc_valid_c = 1'b1;
      comp_enc_dom_c   = req_dom_q;
      comp_enc_dirty_c = mshr_store_dirty_c;
      write_line_src_c = mshr_line_q;
    end else if (scrub_exec_c) begin
      comp_enc_valid_c = 1'b1;
      comp_enc_dom_c   = scrub_dom_q;
      comp_enc_dirty_c = scrub_cur_dirty_c;
      write_line_src_c = scrub_line_q;
    end
    comp_enc_line_c = write_line_src_c;
  end

  // Combinational Physical Data-Way & Half-Way Slot Selector + Eviction Mask
  // Enforces strict pairwise disjointness across all valid tags & active buddy!
  logic [DWAY_W-1:0]  wr_sel_dway_c;
  logic               wr_sel_half_c;
  logic [TAG_WAYS-1:0] wr_evict_tways_c;
  logic               wr_kill_buddy_c;
  logic               wr_buddy_alloc_ok_c;
  logic [DWAY_W-1:0]  wr_buddy_dway_c;

  always_comb begin : comb_slot_alloc
    logic [SET_W-1:0]    s_idx;
    logic [TWAY_W-1:0]   self_tw;
    logic                was_hit_v;
    logic [2:0]          old_mode_v;
    logic [DWAY_W-1:0]   old_dw_v;
    logic                old_hf_v;
    logic                avoid_dw_en;
    logic [DWAY_W-1:0]   avoid_dw;
    logic [DATA_WAYS-1:0] busy_h0;
    logic [DATA_WAYS-1:0] busy_h1;
    logic [DATA_WAYS-1:0] dirty_dw;
    logic [DATA_WAYS-1:0] buddy_dw;
    logic [DATA_WAYS-1:0] resv_dw;
    logic                picked_slot;
    logic [DWAY_W-1:0]   fallback_dw;
    logic                need_h0;
    logic                need_h1;
    logic                picked_bd;

    if (c_dirty_write_c) begin
      s_idx       = c_set_c;
      self_tw     = c_target_tway_c;
      was_hit_v   = c_tag_hit_c;
      old_mode_v  = c_hit_mode_c;
      old_dw_v    = c_hit_dway_c;
      old_hf_v    = c_hit_half_c;
      avoid_dw_en = c_avoid_mshr_c && hit_q;
      avoid_dw    = hit_dway_q;
    end else begin
      s_idx       = req_set_c;
      self_tw     = hit_tway_q;
      was_hit_v   = hit_q;
      old_mode_v  = hit_enc_mode_q;
      old_dw_v    = hit_dway_q;
      old_hf_v    = hit_half_q;
      avoid_dw_en = 1'b0;
      avoid_dw    = {DWAY_W{1'b0}};
    end

    busy_h0  = {DATA_WAYS{1'b0}};
    busy_h1  = {DATA_WAYS{1'b0}};
    dirty_dw = {DATA_WAYS{1'b0}};
    buddy_dw = {DATA_WAYS{1'b0}};
    resv_dw  = {DATA_WAYS{1'b0}};
    need_h0  = 1'b0;
    need_h1  = 1'b0;

    for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
      if (buddy_valid_q[s_idx] && (buddy_dway_q[s_idx] == DWAY_W'(d))) begin
        buddy_dw[d] = 1'b1;
      end
      if (buddy_wr_pend_q && (buddy_wr_set_q == s_idx) && (buddy_wr_dway_q == DWAY_W'(d))) begin
        buddy_dw[d] = 1'b1;
      end
      if (avoid_dw_en && (avoid_dw == DWAY_W'(d))) begin
        resv_dw[d] = 1'b1;
      end
    end

    for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic [TAG_META_W-1:0] w_ent;
      logic [TAG_W-1:0]      w_tag;
      logic [2:0]            w_mode;
      logic [4:0]            w_meta;
      logic [DWAY_W-1:0]     w_dway;
      logic                  w_half;
      logic                  w_dirty;
      logic                  w_ras;
      logic                  w_buddy;
      logic [DOM_W-1:0]      w_dom;
      /* verilator lint_on UNUSEDSIGNAL */

      w_ent = tag_meta_mem_q[{s_idx, TWAY_W'(w)}];
      {w_tag, w_mode, w_meta, w_dway, w_half, w_dirty, w_ras, w_buddy, w_dom} = w_ent;

      if ((TWAY_W'(w) != self_tw) && tag_valid_q[s_idx][w] && (w_mode != 3'd0)) begin
        if ((w_mode == 3'd5) || w_ras) begin
          busy_h0[w_dway] = 1'b1;
          busy_h1[w_dway] = 1'b1;
        end else if (!w_half) begin
          busy_h0[w_dway] = 1'b1;
        end else begin
          busy_h1[w_dway] = 1'b1;
        end
        if (w_dirty) begin
          dirty_dw[w_dway] = 1'b1;
        end
      end
    end

    fallback_dw = self_tw[DWAY_W-1:0];
    if (avoid_dw_en && (DATA_WAYS >= 2) && (fallback_dw == avoid_dw)) begin
      fallback_dw = avoid_dw ^ {{(DWAY_W-1){1'b0}}, 1'b1};
    end

    wr_sel_dway_c = fallback_dw;
    wr_sel_half_c = 1'b0;
    picked_slot   = 1'b0;

    if (comp_enc_mode_c == 3'd0) begin
      // ZERO_0B occupies 0 physical SRAM halves
      wr_sel_dway_c = {DWAY_W{1'b0}};
      wr_sel_half_c = 1'b0;
      picked_slot   = 1'b1;
    end else if ((comp_enc_mode_c != 3'd5) && !comp_enc_ras_mir_c) begin
      // 16B / 32B unmirrored line: occupies exactly 1 half (dway, half)
      if (was_hit_v && (old_mode_v != 3'd0) && !resv_dw[old_dw_v]) begin
        wr_sel_dway_c = old_dw_v;
        wr_sel_half_c = old_hf_v;
        picked_slot   = 1'b1;
      end
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_slot && !busy_h0[d] && !buddy_dw[d] && !resv_dw[d]) begin
          wr_sel_dway_c = DWAY_W'(d);
          wr_sel_half_c = 1'b0;
          picked_slot   = 1'b1;
        end
      end
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_slot && !busy_h1[d] && !buddy_dw[d] && !resv_dw[d]) begin
          wr_sel_dway_c = DWAY_W'(d);
          wr_sel_half_c = 1'b1;
          picked_slot   = 1'b1;
        end
      end
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_slot && !busy_h0[d] && !resv_dw[d]) begin
          wr_sel_dway_c = DWAY_W'(d);
          wr_sel_half_c = 1'b0;
          picked_slot   = 1'b1;
        end
      end
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_slot && !busy_h1[d] && !resv_dw[d]) begin
          wr_sel_dway_c = DWAY_W'(d);
          wr_sel_half_c = 1'b1;
          picked_slot   = 1'b1;
        end
      end
    end else begin
      // RAW_64B or RAS-mirrored <=32B line: occupies full 64B dway (both halves)
      wr_sel_half_c = 1'b0;
      if (was_hit_v && (old_mode_v != 3'd0) && !resv_dw[old_dw_v]) begin
        wr_sel_dway_c = old_dw_v;
        picked_slot   = 1'b1;
      end
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_slot && !busy_h0[d] && !busy_h1[d] && !buddy_dw[d] && !resv_dw[d]) begin
          wr_sel_dway_c = DWAY_W'(d);
          picked_slot   = 1'b1;
        end
      end
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_slot && !busy_h0[d] && !busy_h1[d] && !resv_dw[d]) begin
          wr_sel_dway_c = DWAY_W'(d);
          picked_slot   = 1'b1;
        end
      end
    end

    // Partner Data-Way selection for Dirty RAW_64B Buddy in RAS Mode
    wr_buddy_alloc_ok_c = 1'b0;
    wr_buddy_dway_c     = {DWAY_W{1'b0}};
    picked_bd           = 1'b0;
    if (comp_enc_buddy_mir_c && (DATA_WAYS >= 2)) begin
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_bd && (DWAY_W'(d) != wr_sel_dway_c) &&
            !busy_h0[d] && !busy_h1[d] && !resv_dw[d]) begin
          wr_buddy_alloc_ok_c = 1'b1;
          wr_buddy_dway_c     = DWAY_W'(d);
          picked_bd           = 1'b1;
        end
      end
      for (int unsigned d = 0; d < DATA_WAYS; d = d + 1) begin
        if (!picked_bd && (DWAY_W'(d) != wr_sel_dway_c) &&
            !dirty_dw[d] && !resv_dw[d]) begin
          wr_buddy_alloc_ok_c = 1'b1;
          wr_buddy_dway_c     = DWAY_W'(d);
          picked_bd           = 1'b1;
        end
      end
    end

    // Compute exact tag eviction mask & buddy invalidation so zero physical aliasing can ever exist
    wr_evict_tways_c = {TAG_WAYS{1'b0}};
    wr_kill_buddy_c  = 1'b0;

    if (comp_enc_mode_c != 3'd0) begin
      need_h0 = (comp_enc_mode_c == 3'd5) || comp_enc_ras_mir_c || !wr_sel_half_c;
      need_h1 = (comp_enc_mode_c == 3'd5) || comp_enc_ras_mir_c || wr_sel_half_c;

      if (buddy_valid_q[s_idx] &&
          ((buddy_dway_q[s_idx] == wr_sel_dway_c) ||
           (buddy_tway_q[s_idx] == self_tw) ||
           wr_buddy_alloc_ok_c)) begin
        wr_kill_buddy_c = 1'b1;
      end
    end else if (buddy_valid_q[s_idx] && (buddy_tway_q[s_idx] == self_tw)) begin
      wr_kill_buddy_c = 1'b1;
    end

    for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic [TAG_META_W-1:0] w_ent2;
      logic [TAG_W-1:0]      w_tag2;
      logic [2:0]            w_mode2;
      logic [4:0]            w_meta2;
      logic [DWAY_W-1:0]     w_dway2;
      logic                  w_half2;
      logic                  w_dirty2;
      logic                  w_ras2;
      logic                  w_buddy2;
      logic [DOM_W-1:0]      w_dom2;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                  w_u_h0;
      logic                  w_u_h1;

      w_ent2 = tag_meta_mem_q[{s_idx, TWAY_W'(w)}];
      {w_tag2, w_mode2, w_meta2, w_dway2, w_half2, w_dirty2, w_ras2, w_buddy2, w_dom2} = w_ent2;
      w_u_h0 = (w_mode2 == 3'd5) || w_ras2 || !w_half2;
      w_u_h1 = (w_mode2 == 3'd5) || w_ras2 || w_half2;

      if ((comp_enc_mode_c != 3'd0) && (TWAY_W'(w) != self_tw) &&
          tag_valid_q[s_idx][w] && (w_mode2 != 3'd0)) begin
        if ((w_dway2 == wr_sel_dway_c) && ((need_h0 && w_u_h0) || (need_h1 && w_u_h1))) begin
          wr_evict_tways_c[w] = 1'b1;
        end
        if (wr_buddy_alloc_ok_c && (w_dway2 == wr_buddy_dway_c)) begin
          wr_evict_tways_c[w] = 1'b1;
        end
      end
    end

    for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
      if (wr_evict_tways_c[w] && buddy_valid_q[s_idx] && (buddy_tway_q[s_idx] == TWAY_W'(w))) begin
        wr_kill_buddy_c = 1'b1;
      end
    end
  end

  // Helper to shift encoded qmask & 256b payload into upper half when sel_half == 1
  logic [3:0]   enc_eff_qmask_c;
  logic [511:0] enc_eff_wline_c;
  assign enc_eff_qmask_c = (wr_sel_half_c && !comp_enc_ras_mir_c && (comp_enc_mode_c != 3'd5))
                           ? {comp_enc_qmask_c[1:0], 2'b00}
                           : comp_enc_qmask_c;
  assign enc_eff_wline_c = (wr_sel_half_c && !comp_enc_ras_mir_c && (comp_enc_mode_c != 3'd5))
                           ? {comp_enc_stored_c[255:0], 256'd0}
                           : comp_enc_stored_c;

  // Footprint safety guard: a queued half-way scrub may NEVER expand to a full-way write
  // (e.g. if ras_mode_i transitions 0->1 while queued, or in k-induction arbitrary state)
  logic scrub_footprint_ok_c;
  assign scrub_footprint_ok_c = (scrub_mode_q == 3'd5) || scrub_ras_mir_q ||
                                ((comp_enc_mode_c != 3'd5) && !comp_enc_ras_mir_c);

  // Data SRAM port multiplexing: Channel C > Fast-Lane/S3/Buddy Read > MSHR Write > Buddy Write > Scrub
  always_comb begin : comb_data_sram_ctrl
    logic [3:0] fl_qm;
    logic [3:0] sc_qm;

    fl_qm = mode_to_qmask(tag_hit_mode_c, tag_hit_ras_mir_c);
    if (tag_hit_half_c && !tag_hit_ras_mir_c && (tag_hit_mode_c != 3'd5)) begin
      fl_qm = {fl_qm[1:0], 2'b00};
    end
    sc_qm = (scrub_half_q && !comp_enc_ras_mir_c && (comp_enc_mode_c != 3'd5))
            ? {comp_enc_qmask_c[1:0], 2'b00}
            : comp_enc_qmask_c;

    data_ce_c    = 8'd0;
    data_we_c    = 1'b0;
    data_way_c   = hit_dway_q;
    data_set_c   = req_set_c;
    data_wline_c = enc_eff_wline_c;

    tag_we_c     = 1'b0;
    tag_wset_c   = req_set_c;
    tag_wway_c   = hit_tway_q;
    tag_wmeta_c  = {req_tag_c, comp_enc_mode_c, comp_enc_meta_c, wr_sel_dway_c, wr_sel_half_c,
                    mshr_store_dirty_c, comp_enc_ras_mir_c, wr_buddy_alloc_ok_c, req_dom_q};

    if (c_dirty_write_c) begin
`ifdef MOSAIC_L2_MUTANT_DROP_DIRTY_PROBEACK
      // Negative-control mutant: drops incoming dirty ProbeAckData / ReleaseData!
      data_ce_c = 8'd0;
      data_we_c = 1'b0;
      tag_we_c  = 1'b0;
`else
      data_ce_c    = qmask_to_subce(enc_eff_qmask_c);
      data_we_c    = 1'b1;
      data_way_c   = wr_sel_dway_c;
      data_set_c   = c_set_c;
      data_wline_c = enc_eff_wline_c;
      tag_we_c     = 1'b1;
      tag_wset_c   = c_set_c;
      tag_wway_c   = c_target_tway_c;
      tag_wmeta_c  = {c_tag_c, comp_enc_mode_c, comp_enc_meta_c, wr_sel_dway_c, wr_sel_half_c,
                      !c_is_release_c, comp_enc_ras_mir_c, wr_buddy_alloc_ok_c, c_eff_dom_c};
`endif
    end else if (fastlane_sram_rd_c) begin
      // Pod-Elastic 3c local home-bank fast-lane: issue winning-way Data SRAM read directly in S1/S2
      data_ce_c  = qmask_to_subce(fl_qm);
      data_we_c  = 1'b0;
      data_way_c = tag_hit_dway_c;
      data_set_c = req_set_c;
    end else if (fsm_q == ST_DATA_RD) begin
      // S3: Phased read — ONLY winning way & active 16B quanta! (0 on ZERO_0B!)
      data_ce_c  = qmask_to_subce(active_qmask_rd_c);
      data_we_c  = 1'b0;
      data_way_c = hit_dway_q;
      data_set_c = req_set_c;
    end else if (buddy_rd_req_q) begin
      // Authentic partner-way buddy SRAM read on primary dirty RAW_64B SECDED DBE
      data_ce_c  = 8'hFF;
      data_we_c  = 1'b0;
      data_way_c = buddy_dway_q[req_set_c];
      data_set_c = req_set_c;
    end else if (mshr_data_write_c) begin
      data_ce_c    = qmask_to_subce(enc_eff_qmask_c);
      data_we_c    = 1'b1;
      data_way_c   = wr_sel_dway_c;
      data_set_c   = req_set_c;
      data_wline_c = enc_eff_wline_c;
      tag_we_c     = 1'b1;
    end else if (buddy_wr_exec_c) begin
      // Commit authentic ECC-protected buddy copy into partner physical Data Way
      data_ce_c    = 8'hFF;
      data_we_c    = 1'b1;
      data_way_c   = buddy_wr_dway_q;
      data_set_c   = buddy_wr_set_q;
      data_wline_c = buddy_wr_line_q;
    end else if (scrub_exec_c && scrub_footprint_ok_c) begin
      // Commit MoXOR-RAS repaired encoded line + fresh SECDED ECC back to Data SRAM
      data_ce_c    = qmask_to_subce(sc_qm);
      data_we_c    = 1'b1;
      data_way_c   = scrub_dway_q;
      data_set_c   = scrub_set_q;
      data_wline_c = (scrub_half_q && !comp_enc_ras_mir_c && (comp_enc_mode_c != 3'd5))
                     ? {comp_enc_stored_c[255:0], 256'd0}
                     : comp_enc_stored_c;
      tag_we_c     = 1'b1;
      tag_wset_c   = scrub_set_q;
      tag_wway_c   = scrub_tway_q;
      tag_wmeta_c  = {scrub_tag_q, comp_enc_mode_c, comp_enc_meta_c, scrub_dway_q, scrub_half_q,
                      scrub_cur_dirty_c, comp_enc_ras_mir_c, scrub_cur_buddy_c, scrub_dom_q};
    end
  end

  // Decoder input wiring (driven from registered S3->S4 SRAM stage, severing SRAM->ECC->MoXOR path)
  logic dec_drive_sram_c;
  assign dec_drive_sram_c      = (fsm_q == ST_DECODE_RSP) && !mshr_line_valid_q && s3_sram_valid_q;
  assign comp_dec_valid_c      = dec_drive_sram_c;
  assign comp_dec_dom_c        = req_dom_q;
  assign comp_dec_mode_c       = hit_enc_mode_q;
  assign comp_dec_meta_c       = hit_enc_meta_q;
  assign comp_dec_dirty_c      = hit_dirty_q;
  assign comp_dec_ras_mir_c    = hit_ras_mir_q;
  assign comp_dec_stored_c     = s3_sram_line_q;
  assign comp_dec_h0_dbe_c     = s3_sram_h0_dbe_q;
  assign comp_dec_h1_dbe_c     = s3_sram_h1_dbe_q;
  assign comp_dec_buddy_v_c    = s3_buddy_valid_q;
  assign comp_dec_buddy_line_c = s3_buddy_line_q;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [7:0] unused_sram_status;
  assign unused_sram_status = data_rvalid_c ^ data_sbe_c ^
                              {3'd0, hit_buddy_mir_q, comp_enc_qcnt_c, |comp_enc_beats_c};
  /* verilator lint_on UNUSEDSIGNAL */

  // -------------------------------------------------------------------------
  // Downstream AXI4 Master Outputs (WRAP CWF demand read, INCR WB/PF)
  // -------------------------------------------------------------------------
  // Gate AR behind !wb_active_q && !wb_pend_q so demand refill reads never overtake an in-flight WB
  assign axi_arvalid_o = (fsm_q == ST_AXI_RD) && !axi_ar_sent_q && !wb_active_q && !wb_pend_q;
  // A WRAP starts on a bus-beat boundary, including an odd CPU word on AXI128.
  assign axi_araddr_o  = {req_addr_q[PA_W-1:AXI_ADDR_LSB], {AXI_ADDR_LSB{1'b0}}};
  assign axi_arlen_o   = AXI_LEN_VAL;
  assign axi_arsize_o  = AXI_SZ_VAL;
  assign axi_arburst_o = 2'b10; // WRAP CWF for demand refill
  assign axi_rready_o  = (fsm_q == ST_AXI_RD) && axi_ar_sent_q;

  // Writeback AXI4 channels (INCR burst on dirty writeback / eviction)
  assign axi_awvalid_o = wb_active_q && !wb_aw_sent_q;
  assign axi_awaddr_o  = {wb_addr_q, 6'b000000};
  assign axi_awlen_o   = AXI_LEN_VAL;
  assign axi_awsize_o  = AXI_SZ_VAL;
  assign axi_awburst_o = 2'b01; // INCR
  assign axi_wvalid_o  = wb_active_q && !wb_w_done_q;
  assign axi_wstrb_o   = {AXI_STRB_W{1'b1}};
  assign axi_wlast_o   = (wb_beat_cnt_q == AXI_BEAT_W'(AXI_BEATS - 1));
  assign axi_bready_o  = wb_active_q && wb_aw_sent_q && wb_w_done_q;

  logic [AXI_DATA_W-1:0] wb_wdata_c;
  logic [511:0]          axi_r_next_line_c;
  logic [63:0]           axi_r_cur_word_c;

  if (AXI_DATA_W == 128) begin : g_axi_128_pack
    always_comb begin : comb_axi_128_rw
      logic [1:0] w128;
      wb_wdata_c        = wb_line_q[wb_beat_cnt_q[1:0]*128 +: 128];
      axi_r_next_line_c = mshr_line_q;
      w128              = req_addr_q[5:4] + axi_beat_cnt_q[1:0];
      axi_r_next_line_c[w128*128 +: 128] = axi_rdata_i;
      axi_r_cur_word_c  = axi_r_next_line_c[req_addr_q[5:3]*64 +: 64];
    end
  end else begin : g_axi_64_pack
    always_comb begin : comb_axi_64_rw
      logic [2:0] wrap_widx;
      wb_wdata_c        = wb_line_q[wb_beat_cnt_q[2:0]*64 +: 64];
      axi_r_next_line_c = mshr_line_q;
      wrap_widx         = req_addr_q[5:3] + axi_beat_cnt_q[2:0];
      axi_r_next_line_c[wrap_widx*64 +: 64] = axi_rdata_i;
      axi_r_cur_word_c  = axi_r_next_line_c[req_addr_q[5:3]*64 +: 64];
    end
  end
  assign axi_wdata_o = wb_wdata_c;

  // -------------------------------------------------------------------------
  // Channel D Response Generation (ReleaseAck or Grant/GrantData/AccessAck*)
  // -------------------------------------------------------------------------
  logic        dec_sram_ready_c;
  logic        dec_refetch_eff_c;
  logic        dec_uncorr_eff_c;
  logic        rsp_data_avail_c;
  logic        rsp_ready_line_c;
  logic [511:0] rsp_line_eff_c;
  logic [3:0]   rsp_beats_eff_c;
  logic [2:0]   req_word_idx_c;

  assign dec_sram_ready_c  = s3_sram_valid_q &&
                             (!const_lat_en_i || !CONST_LAT_EN || comp_dec_valid_o_c);
  assign dec_refetch_eff_c = !mshr_line_valid_q && dec_sram_ready_c && comp_dec_refetch_o_c;
  assign dec_uncorr_eff_c  = !mshr_line_valid_q && dec_sram_ready_c && comp_dec_uncorr_o_c;

  // A dirty L1 Put may need the other words before it can issue its full-line
  // write. A failed R beat or terminal decoder error also loses that handoff.
  logic a_dirty_data_fail_c, a_clamp_fail_c;
  logic [LINE_ADDR_W-1:0] a_failed_line_c, failed_line_c;
  assign a_dirty_data_fail_c = req_dirty_put_c &&
      ((axi_rvalid_i && axi_rready_o && axi_rresp_i != 2'b00) ||
       ((fsm_q == ST_DECODE_RSP) && dec_uncorr_eff_c && !dec_refetch_eff_c));
  assign a_clamp_fail_c = a_can_accept_c && a_deny_dirty_put_c;
  assign a_failed_line_c = a_clamp_fail_c ? a_line_addr_c : req_line_addr_c;
  assign failed_line_c = wb_custody_fail_c ? wb_addr_q : a_failed_line_c;

  assign req_word_idx_c    = req_addr_q[5:3];
  assign rsp_data_avail_c  = (fsm_q == ST_DECODE_RSP) &&
                             (mshr_line_valid_q || dec_sram_ready_c);
  // Gate Channel D response so Grant/AccessAck ONLY fires on the exact cycle
  // ST_DECODE_RSP completes (never prematurely during need_data_wr_q, RMW, or
  // in-flight AXI4 write-through `wb_wait_q`!).
  assign rsp_ready_line_c = rsp_data_avail_c &&
                            !need_data_wr_q &&
                            !wb_wait_q &&
                            !(!mshr_line_valid_q && !dec_uncorr_eff_c &&
                              req_needs_write_c && !req_is_acquire_c);
  function automatic logic [3:0] mode_to_beats(
      input logic [2:0] enc_mode,
      input logic       opt_tpl_en
  );
    begin
      if (!opt_tpl_en) begin
        mode_to_beats = 4'd8;
      end else begin
        case (enc_mode)
          3'd0:    mode_to_beats = 4'd1; // ZERO_0B -> 1 metadata beat
          3'd1,
          3'd2:    mode_to_beats = 4'd2; // 16B -> 2 beats
          3'd3,
          3'd4:    mode_to_beats = 4'd4; // 32B -> 4 beats
          default: mode_to_beats = 4'd8; // RAW_64B -> 8 beats
        endcase
      end
    end
  endfunction

  logic rsp_err_c;
  assign rsp_err_c       = dec_uncorr_eff_c || axi_r_err_q || wb_err_rsp_q;
  assign rsp_line_eff_c  = rsp_err_c ? 512'd0 : (mshr_line_valid_q ? mshr_line_q : comp_dec_line_o_c);
  assign rsp_beats_eff_c = mshr_line_valid_q ? mode_to_beats(hit_enc_mode_q, opt_local_tpl_en_i)
                                             : comp_dec_beats_o_c;

  always_comb begin : comb_tl_d
    logic d_has_payload_v;
    tl_d_valid_o      = 1'b0;
    tl_d_master_o     = req_master_q;
    tl_d_opcode_o     = OP_D_ACCESS_ACK_DATA;
    tl_d_param_o      = grant_param_q;
    tl_d_size_o       = req_size_q;
    tl_d_source_o     = req_source_q;
    tl_d_sink_o       = grant_sink_q;
    tl_d_line_o       = rsp_line_eff_c;
    tl_d_data_o       = rsp_err_c ? 64'd0
                                  : (req_is_amo_c ? amo_old_word_q : rsp_line_eff_c[req_word_idx_c*64 +: 64]);
    tl_d_link_beats_o = rsp_beats_eff_c;
    tl_d_enc_mode_o   = hit_enc_mode_q;
    tl_d_denied_o     = 1'b0;
    tl_d_corrupt_o    = 1'b0;
    d_has_payload_v   = 1'b1;

    if (rel_ack_pend_q) begin
      tl_d_valid_o      = 1'b1;
      tl_d_master_o     = rel_ack_master_q;
      tl_d_opcode_o     = OP_D_RELEASE_ACK;
      tl_d_param_o      = 2'd0;
      tl_d_size_o       = rel_ack_size_q;
      tl_d_source_o     = rel_ack_source_q;
      tl_d_sink_o       = {SINK_W{1'b0}};
      tl_d_line_o       = 512'd0;
      tl_d_data_o       = 64'd0;
      tl_d_link_beats_o = 4'd1;
      tl_d_enc_mode_o   = 3'd0;
      tl_d_denied_o     = 1'b0;
      tl_d_corrupt_o    = 1'b0;
    end else if (rsp_ready_line_c && !dec_refetch_eff_c) begin
      tl_d_valid_o = 1'b1;
      if (req_opcode_q == OP_A_ACQ_BLOCK) begin
        tl_d_opcode_o   = OP_D_GRANT_DATA;
        d_has_payload_v = 1'b1;
      end else if (req_opcode_q == OP_A_ACQ_PERM) begin
        tl_d_opcode_o   = OP_D_GRANT;
        d_has_payload_v = 1'b0;
      end else if ((req_opcode_q == OP_A_PUT_FULL) || (req_opcode_q == OP_A_PUT_PARTIAL)) begin
        tl_d_opcode_o   = OP_D_ACCESS_ACK;
        d_has_payload_v = 1'b0;
      end else begin
        tl_d_opcode_o   = OP_D_ACCESS_ACK_DATA;
        d_has_payload_v = 1'b1;
      end
      tl_d_denied_o  = rsp_err_c;
      tl_d_corrupt_o = rsp_err_c && d_has_payload_v;
    end
  end

  // -------------------------------------------------------------------------
  // Main Sequential Control FSM, PRCT/SLO Updates, Barriers & Preview-Hint
  // -------------------------------------------------------------------------
  always_ff @(posedge clk_i) begin : ff_bank_ctrl
    if (rst_i) begin
      fsm_q                <= ST_IDLE;
      rr_a_ptr_q           <= {{(NUM_MASTERS-1){1'b0}}, 1'b1};
      rr_c_ptr_q           <= {{(NUM_MASTERS-1){1'b0}}, 1'b1};
      req_master_q         <= {MID_W{1'b0}};
      req_opcode_q         <= OP_A_GET;
      req_param_q          <= 3'd0;
      req_size_q           <= 3'd0;
      req_source_q         <= {SRC_W{1'b0}};
      req_addr_q           <= {PA_W{1'b0}};
      req_mask_q           <= 8'd0;
      req_wdata_q          <= 64'd0;
      req_dom_q            <= {DOM_W{1'b0}};
      req_pg16k_q          <= 1'b0;
      req_cas_q            <= 1'b0;
      req_dirty_wb_q       <= 1'b0;
      req_cas_cmp_q        <= 64'd0;
      hit_q                <= 1'b0;
      hit_tway_q           <= {TWAY_W{1'b0}};
      hit_dway_q           <= {DWAY_W{1'b0}};
      hit_half_q           <= 1'b0;
      hit_ver_q            <= 8'd0;
      hit_enc_mode_q       <= 3'd5;
      hit_enc_meta_q       <= 5'd0;
      hit_dirty_q          <= 1'b0;
      hit_ras_mir_q        <= 1'b0;
      hit_buddy_mir_q      <= 1'b0;
      fastlane_hit_q       <= 1'b0;
      probe_pend_mask_q    <= {NUM_MASTERS{1'b0}};
      probe_ack_wait_q     <= {NUM_MASTERS{1'b0}};
      probe_cap_q          <= CAP_TOB;
      probe_got_dirty_q    <= 1'b0;
      mshr_line_q          <= 512'd0;
      mshr_line_valid_q    <= 1'b0;
      sram_rd_pend_q       <= 1'b0;
      buddy_rd_req_q       <= 1'b0;
      buddy_rd_pend_q      <= 1'b0;
      s3_sram_valid_q      <= 1'b0;
      s3_sram_line_q       <= 512'd0;
      s3_sram_h0_dbe_q     <= 1'b0;
      s3_sram_h1_dbe_q     <= 1'b0;
      s3_buddy_valid_q     <= 1'b0;
      s3_buddy_line_q      <= 512'd0;
      axi_beat_cnt_q       <= {AXI_BEAT_W{1'b0}};
      axi_ar_sent_q        <= 1'b0;
      axi_r_err_q          <= 1'b0;
      wb_err_rsp_q         <= 1'b0;
      grant_param_q        <= CAP_TOB;
      grant_sink_q         <= SINK_W'(BANK_ID);
      last_line_ver_q      <= 16'd0;
      amo_old_word_q       <= 64'd0;
      need_data_wr_q       <= 1'b0;
      dirty_wb_committed_q <= 1'b0;
      c_served_q           <= 1'b0;
      wb_active_q          <= 1'b0;
      wb_wait_q            <= 1'b0;
      wb_aw_sent_q         <= 1'b0;
      wb_w_done_q          <= 1'b0;
      wb_beat_cnt_q        <= {AXI_BEAT_W{1'b0}};
      wb_addr_q            <= {LINE_ADDR_W{1'b0}};
      wb_line_q            <= 512'd0;
      wb_pend_q            <= 1'b0;
      wb_pend_addr_q       <= {LINE_ADDR_W{1'b0}};
      wb_pend_line_q       <= 512'd0;
      wb_poison_valid_q    <= 1'b0;
      wb_poison_all_q      <= 1'b0;
      wb_poison_addr_q     <= '0;
      buddy_wr_pend_q      <= 1'b0;
      buddy_wr_set_q       <= {SET_W{1'b0}};
      buddy_wr_dway_q      <= {DWAY_W{1'b0}};
      buddy_wr_tway_q      <= {TWAY_W{1'b0}};
      buddy_wr_tag_q       <= {TAG_W{1'b0}};
      buddy_wr_dom_q       <= {DOM_W{1'b0}};
      buddy_wr_ver_q       <= 8'd0;
      buddy_wr_line_q      <= 512'd0;
      scrub_pend_q         <= 1'b0;
      scrub_set_q          <= {SET_W{1'b0}};
      scrub_tway_q         <= {TWAY_W{1'b0}};
      scrub_dway_q         <= {DWAY_W{1'b0}};
      scrub_half_q         <= 1'b0;
      scrub_tag_q          <= {TAG_W{1'b0}};
      scrub_dom_q          <= {DOM_W{1'b0}};
      scrub_ver_q          <= 8'd0;
      scrub_dirty_q        <= 1'b0;
      scrub_mode_q         <= 3'd0;
      scrub_ras_mir_q      <= 1'b0;
      scrub_line_q         <= 512'd0;
      rel_ack_pend_q       <= 1'b0;
      rel_ack_master_q     <= {MID_W{1'b0}};
      rel_ack_size_q       <= 3'd0;
      rel_ack_source_q     <= {SRC_W{1'b0}};
      page_inv_v_q         <= 1'b0;
      page_inv_ppn_q       <= {PPN_W{1'b0}};
      page_inv_pg16k_q     <= 1'b0;
      page_inv_epoch_q     <= 8'd0;
      uoc_inv_v_q          <= 1'b0;
      uoc_inv_pa_q         <= {PA_W{1'b0}};
      ras_healed_q         <= 1'b0;
      ras_refetch_q        <= 1'b0;
      ras_uncorr_q         <= 1'b0;
      stat_hits_q          <= 32'd0;
      stat_misses_q        <= 32'd0;
      stat_probes_q        <= 32'd0;
      stat_zero_hits_q     <= 32'd0;
      stat_comp_16b_q      <= 32'd0;
      stat_comp_32b_q      <= 32'd0;
      stat_fastlane_hits_q <= 32'd0;
      ph_valid_q           <= 4'd0;
      ph_repl_q            <= 2'd0;
      ph_out_v_q           <= 1'b0;
      ph_out_pa_q          <= {PA_W{1'b0}};
      ph_out_dom_q         <= {DOM_W{1'b0}};
      for (int unsigned k = 0; k < 4; k = k + 1) begin
        ph_dom_q[k]     <= {DOM_W{1'b0}};
        ph_last_pa_q[k] <= {PA_W{1'b0}};
        ph_stride_q[k]  <= 12'd0;
        ph_conf_q[k]    <= 2'd0;
      end
      for (int unsigned s = 0; s < NUM_SETS; s = s + 1) begin
        tag_valid_q[s]     <= {TAG_WAYS{1'b0}};
        tag_par_q[s]       <= {TAG_WAYS{1'b0}};
        repl_ptr_q[s]      <= {TWAY_W{1'b0}};
        alloc_ver_ctr_q[s] <= 8'd1;
        buddy_valid_q[s]   <= 1'b0;
        buddy_dway_q[s]    <= {DWAY_W{1'b0}};
        buddy_tway_q[s]    <= {TWAY_W{1'b0}};
        buddy_tag_q[s]     <= {TAG_W{1'b0}};
        buddy_dom_q[s]     <= {DOM_W{1'b0}};
        buddy_ver_q[s]     <= 8'd0;
        for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
          tag_dom_q[s][w] <= {DOM_W{1'b0}};
          tag_ver_q[s][w] <= 8'd0;
        end
      end
      prct_valid_q <= {PRCT_ENTRIES{1'b0}};
      prct_pg16k_q <= {PRCT_ENTRIES{1'b0}};
      prct_exec_q  <= {PRCT_ENTRIES{1'b0}};
      prct_par_q   <= {PRCT_ENTRIES{1'b0}};
      for (int unsigned p = 0; p < PRCT_ENTRIES; p = p + 1) begin
        prct_state_q[p]   <= PRCT_INVALID;
        prct_owner_q[p]   <= {MID_W{1'b0}};
        prct_sharers_q[p] <= {NUM_MASTERS{1'b0}};
        prct_ppn_q[p]     <= {PPN_W{1'b0}};
        prct_epoch_q[p]   <= 8'd0;
      end
      slo_valid_q <= {SLO_ENTRIES{1'b0}};
      for (int unsigned l = 0; l < SLO_ENTRIES; l = l + 1) begin
        slo_state_q[l]     <= SLO_NONE;
        slo_sharers_q[l]   <= {NUM_MASTERS{1'b0}};
        slo_owner_q[l]     <= {MID_W{1'b0}};
        slo_line_addr_q[l] <= {LINE_ADDR_W{1'b0}};
        slo_version_q[l]   <= 16'd0;
      end
    end else begin
      // Default 1-cycle pulses
      page_inv_v_q         <= 1'b0;
      uoc_inv_v_q          <= 1'b0;
      ph_out_v_q           <= 1'b0;
      c_served_q           <= 1'b0;
      dirty_wb_committed_q <= 1'b0;
      fastlane_hit_q       <= 1'b0;
      ras_healed_q         <= 1'b0;
      ras_refetch_q        <= 1'b0;
      ras_uncorr_q         <= 1'b0;

      // Leaving RAS mode invalidates buddy state cleanly
      if (ras_mode_i == 2'b00) begin
        buddy_valid_q   <= {NUM_SETS{1'b0}};
        buddy_wr_pend_q <= 1'b0;
      end

      // Background 1-cycle Buddy SRAM Write Queue drain / stale cancellation
      if (buddy_wr_pend_q) begin
        if (!buddy_wr_still_valid_c) begin
          buddy_wr_pend_q <= 1'b0;
        end else if (buddy_wr_exec_c) begin
          buddy_wr_pend_q               <= 1'b0;
          buddy_valid_q[buddy_wr_set_q] <= 1'b1;
          buddy_dway_q[buddy_wr_set_q]  <= buddy_wr_dway_q;
          buddy_tway_q[buddy_wr_set_q]  <= buddy_wr_tway_q;
          buddy_tag_q[buddy_wr_set_q]   <= buddy_wr_tag_q;
          buddy_dom_q[buddy_wr_set_q]   <= buddy_wr_dom_q;
          buddy_ver_q[buddy_wr_set_q]   <= buddy_wr_ver_q;
        end
      end

      // Background 1-cycle MoXOR-RAS Scrub Queue drain / stale cancellation
      if (scrub_pend_q) begin
        if (!scrub_still_valid_c || scrub_exec_c) begin
          scrub_pend_q <= 1'b0;
        end
      end

      // Unified PRCT update (Scoped Pod mode rebind P0-12 + Barrier + ST_TAG_DIR)
      // with synchronized P2-1 even-parity maintenance across all simultaneous writers!
      begin
        logic [PRCT_ENTRIES-1:0] nxt_p_valid;
        logic [1:0]              nxt_p_state   [0:PRCT_ENTRIES-1];
        logic [MID_W-1:0]        nxt_p_owner   [0:PRCT_ENTRIES-1];
        logic [NUM_MASTERS-1:0]  nxt_p_sharers [0:PRCT_ENTRIES-1];
        logic [PRCT_ENTRIES-1:0] nxt_p_pg16k;
        logic [PRCT_ENTRIES-1:0] nxt_p_exec;
        logic [PPN_W-1:0]        nxt_p_ppn     [0:PRCT_ENTRIES-1];
        logic [7:0]              nxt_p_epoch   [0:PRCT_ENTRIES-1];
        logic [PRCT_ENTRIES-1:0] nxt_p_we;

        nxt_p_valid = prct_valid_q;
        nxt_p_pg16k = prct_pg16k_q;
        nxt_p_exec  = prct_exec_q;
        nxt_p_we    = {PRCT_ENTRIES{1'b0}};
        for (int unsigned p = 0; p < PRCT_ENTRIES; p = p + 1) begin
          nxt_p_state[p]   = prct_state_q[p];
          nxt_p_owner[p]   = prct_owner_q[p];
          nxt_p_sharers[p] = prct_sharers_q[p];
          nxt_p_ppn[p]     = prct_ppn_q[p];
          nxt_p_epoch[p]   = prct_epoch_q[p];
        end

        // 1-cycle Scoped Pod mode rebind (FUSE <-> SPLIT <-> DCLS): rebind ONLY
        // PRCT_PRIV_CORE entries whose owner is in `pod_rebind_old_mask_i`!
        if (pod_mode_rebind_i) begin
          for (int unsigned p = 0; p < PRCT_ENTRIES; p = p + 1) begin
            if (prct_valid_q[p] && (prct_state_q[p] == PRCT_PRIV_CORE) &&
                pod_rebind_old_mask_i[prct_owner_q[p]]) begin
              nxt_p_owner[p]   = pod_rebind_owner_i;
              nxt_p_sharers[p] = idx_to_oh(pod_rebind_owner_i);
              nxt_p_we[p]      = 1'b1;
            end
          end
        end

        // 1-cycle Atomic Page Epoch / Barrier Broadcast (FENCE.I / SFENCE.VMA / HFENCE / PG16K)
        if (barrier_req_valid_i) begin
          logic [PRCT_W-1:0] bp_idx;
          logic [7:0]        next_ep;
          bp_idx  = barrier_req_ppn_i[PRCT_W-1:0];
          next_ep = prct_epoch_q[bp_idx] + 8'd1;
          nxt_p_epoch[bp_idx] = next_ep;
          nxt_p_we[bp_idx]    = 1'b1;
          if (barrier_req_kind_i == 2'd0) begin
            nxt_p_exec[bp_idx] = barrier_req_exec_i;
          end else if (barrier_req_kind_i == 2'd3) begin
            nxt_p_pg16k[bp_idx] = barrier_req_pg16k_i;
          end
          page_inv_v_q     <= 1'b1;
          page_inv_ppn_q   <= barrier_req_ppn_i;
          page_inv_pg16k_q <= barrier_req_pg16k_i;
          page_inv_epoch_q <= next_ep;
        end

        // ST_TAG_DIR PRCT state transitions (Sound PRIV_CORE(i) -> RW_SHARED_UNC(prev_owner=i))
        if (fsm_q == ST_TAG_DIR) begin
          nxt_p_we[req_prct_idx_c] = 1'b1;
          if (!prct_hit_c) begin
            nxt_p_valid[req_prct_idx_c]   = 1'b1;
            nxt_p_ppn[req_prct_idx_c]     = req_ppn_c;
            nxt_p_pg16k[req_prct_idx_c]   = req_pg16k_q;
            nxt_p_state[req_prct_idx_c]   = PRCT_PRIV_CORE;
            nxt_p_owner[req_prct_idx_c]   = req_master_q;
            nxt_p_sharers[req_prct_idx_c] = req_m_oh_c;
            nxt_p_exec[req_prct_idx_c]    = 1'b0;
          end else if ((prct_st_c == PRCT_PRIV_CORE) && (prct_own_c != req_master_q)) begin
            nxt_p_state[req_prct_idx_c]   = PRCT_RW_SHARED_UNC;
            nxt_p_sharers[req_prct_idx_c] = prct_sharers_q[req_prct_idx_c] | req_m_oh_c;
          end else if (prct_st_c == PRCT_RO_SHARED) begin
            nxt_p_sharers[req_prct_idx_c] = prct_sharers_q[req_prct_idx_c] | req_m_oh_c;
            if (req_needs_write_c) begin
              nxt_p_state[req_prct_idx_c] = PRCT_RW_SHARED_UNC;
            end
          end else begin
            nxt_p_sharers[req_prct_idx_c] = prct_sharers_q[req_prct_idx_c] | req_m_oh_c;
          end
        end

        prct_valid_q <= nxt_p_valid;
        prct_pg16k_q <= nxt_p_pg16k;
        prct_exec_q  <= nxt_p_exec;
        for (int unsigned p = 0; p < PRCT_ENTRIES; p = p + 1) begin
          prct_state_q[p]   <= nxt_p_state[p];
          prct_owner_q[p]   <= nxt_p_owner[p];
          prct_sharers_q[p] <= nxt_p_sharers[p];
          prct_ppn_q[p]     <= nxt_p_ppn[p];
          prct_epoch_q[p]   <= nxt_p_epoch[p];
          if (nxt_p_we[p]) begin
            prct_par_q[p] <= prct_parity_calc(
                nxt_p_state[p], nxt_p_owner[p], nxt_p_sharers[p],
                nxt_p_pg16k[p], nxt_p_exec[p], nxt_p_ppn[p], nxt_p_epoch[p]
            ) ^ par_inj_err_i[1];
          end
        end
      end

      // Wave 24 P0-17/18/22/P1-1: Physical L2 CMO Clean / Inval / Flush
      // (Accepted only when fsm_q==ST_IDLE && !wb_active_q && !wb_pend_q so all prior
      // writes to this bank have already completed AXI4 B-response to external DRAM.)
      if (cmo_can_accept_c && ((cmo_req_op_i == 2'd1) || (cmo_req_op_i == 2'd3))) begin
        if (cmo_req_all_i) begin
          for (int unsigned s = 0; s < NUM_SETS; s = s + 1) begin
            tag_valid_q[s]   <= {TAG_WAYS{1'b0}};
            buddy_valid_q[s] <= 1'b0;
          end
          buddy_wr_pend_q <= 1'b0;
          scrub_pend_q    <= 1'b0;
          slo_valid_q     <= {SLO_ENTRIES{1'b0}};
          for (int unsigned l = 0; l < SLO_ENTRIES; l = l + 1) begin
            slo_state_q[l]   <= SLO_NONE;
            slo_sharers_q[l] <= {NUM_MASTERS{1'b0}};
          end
        end else begin
          for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
            if (cmo_hit_ways_c[w]) begin
              tag_valid_q[cmo_set_c][w] <= 1'b0;
              if (buddy_valid_q[cmo_set_c] && (buddy_tway_q[cmo_set_c] == TWAY_W'(w))) begin
                buddy_valid_q[cmo_set_c] <= 1'b0;
              end
              if (buddy_wr_pend_q && (buddy_wr_set_q == cmo_set_c) &&
                  (buddy_wr_tway_q == TWAY_W'(w))) begin
                buddy_wr_pend_q <= 1'b0;
              end
              if (scrub_pend_q && (scrub_set_q == cmo_set_c) &&
                  (scrub_tway_q == TWAY_W'(w))) begin
                scrub_pend_q <= 1'b0;
              end
            end
          end
          if (slo_valid_q[cmo_slo_idx_c] &&
              (slo_line_addr_q[cmo_slo_idx_c] == cmo_line_addr_c)) begin
            slo_valid_q[cmo_slo_idx_c]   <= 1'b0;
            slo_state_q[cmo_slo_idx_c]   <= SLO_NONE;
            slo_sharers_q[cmo_slo_idx_c] <= {NUM_MASTERS{1'b0}};
          end
        end
      end

      // Domain flush invalidates tags, buddies & pending scrubs belonging to that domain
      if (dom_flush_valid_i) begin
        for (int unsigned s = 0; s < NUM_SETS; s = s + 1) begin
          for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
            if (tag_valid_q[s][w] && (tag_dom_q[s][w] == dom_flush_id_i)) begin
              tag_valid_q[s][w] <= 1'b0;
            end
          end
          if (buddy_valid_q[s] && (buddy_dom_q[s] == dom_flush_id_i)) begin
            buddy_valid_q[s] <= 1'b0;
          end
        end
        if (buddy_wr_pend_q && (buddy_wr_dom_q == dom_flush_id_i)) begin
          buddy_wr_pend_q <= 1'b0;
        end
        if (scrub_pend_q && (scrub_dom_q == dom_flush_id_i)) begin
          scrub_pend_q <= 1'b0;
        end
        for (int unsigned k = 0; k < 4; k = k + 1) begin
          if (ph_valid_q[k] && (ph_dom_q[k] == dom_flush_id_i)) begin
            ph_valid_q[k] <= 1'b0;
          end
        end
      end

      // Independent AXI4 INCR Dirty-Writeback FSM (AW + W + B, propagating axi_bresp_i errors!)
      if (wb_active_q) begin
        if (!wb_aw_sent_q && axi_awvalid_o && axi_awready_i) begin
          wb_aw_sent_q <= 1'b1;
        end
        if (!wb_w_done_q && axi_wvalid_o && axi_wready_i) begin
          if (wb_beat_cnt_q == AXI_BEAT_W'(AXI_BEATS - 1)) begin
            wb_w_done_q <= 1'b1;
          end else begin
            wb_beat_cnt_q <= wb_beat_cnt_q + {{(AXI_BEAT_W-1){1'b0}}, 1'b1};
          end
        end
        if (wb_b_fire_c) begin
          if (axi_bresp_i != 2'b00) begin
            if (wb_wait_q) begin
              // Propagate synchronous write-through SLVERR/DECERR to waiting Channel D response
              wb_err_rsp_q                       <= 1'b1;
              tag_valid_q[req_set_c][hit_tway_q] <= 1'b0;
              if (buddy_valid_q[req_set_c] && (buddy_tway_q[req_set_c] == hit_tway_q)) begin
                buddy_valid_q[req_set_c] <= 1'b0;
              end
            end
          end
          wb_wait_q    <= 1'b0;
          wb_aw_sent_q <= 1'b0;
          wb_w_done_q  <= 1'b0;
          if (wb_pend_q) begin
            wb_active_q   <= 1'b1;
            wb_beat_cnt_q <= {AXI_BEAT_W{1'b0}};
            wb_addr_q     <= wb_pend_addr_q;
            wb_line_q     <= wb_pend_line_q;
            wb_pend_q     <= 1'b0;
          end else begin
            wb_active_q <= 1'b0;
          end
        end
      end

      // Keep tag_dom_q & P2-1 tag_par_q synchronized on every Tag write
      if (tag_we_c) begin
        tag_dom_q[tag_wset_c][tag_wway_c] <= tag_wmeta_c[DOM_W-1:0];
        tag_par_q[tag_wset_c][tag_wway_c] <= (^tag_wmeta_c) ^ par_inj_err_i[0];
      end

      // Clear pending ReleaseAck when accepted on Channel D
      if (rel_ack_pend_q && tl_d_ready_i) begin
        rel_ack_pend_q <= 1'b0;
      end

      // Channel C Acceptance (HIGHEST priority over Channel A — zero deadlock!)
      if (c_can_accept_c) begin
        c_served_q <= 1'b1;
        rr_c_ptr_q <= rr_rotate_next(c_grant_oh_c);

        if (c_is_probe_ack_c) begin
          // Clear probed master from probe wait mask & update SLO when probe active
          if (((fsm_q == ST_PROBE_SEND) || (fsm_q == ST_PROBE_WAIT)) &&
              (c_addr_c[PA_W-1:6] == req_line_addr_c)) begin
            probe_ack_wait_q[c_grant_mid_c] <= 1'b0;
            if (slo_valid_q[req_slo_idx_c] && (slo_line_addr_q[req_slo_idx_c] == req_line_addr_c)) begin
              if (probe_cap_q == CAP_TON) begin
                slo_sharers_q[req_slo_idx_c][c_grant_mid_c] <= 1'b0;
                if ((slo_state_q[req_slo_idx_c] == SLO_TRUNK) &&
                    (slo_owner_q[req_slo_idx_c] == c_grant_mid_c)) begin
                  slo_state_q[req_slo_idx_c] <= SLO_NONE;
                end
              end else begin
                // Downgraded TRUNK -> BRANCH
                if ((slo_state_q[req_slo_idx_c] == SLO_TRUNK) &&
                    (slo_owner_q[req_slo_idx_c] == c_grant_mid_c)) begin
                  slo_state_q[req_slo_idx_c]                  <= SLO_BRANCH;
                  slo_sharers_q[req_slo_idx_c][c_grant_mid_c] <= 1'b1;
                end
              end
            end
          end
        end else if (c_is_release_c) begin
          // Voluntary Release / ReleaseData from master
          logic [SLO_W-1:0] rel_slo_idx;
          rel_slo_idx = c_addr_c[6 +: SLO_W];
          if (slo_valid_q[rel_slo_idx] && (slo_line_addr_q[rel_slo_idx] == c_addr_c[PA_W-1:6])) begin
            slo_sharers_q[rel_slo_idx][c_grant_mid_c] <= 1'b0;
            if ((slo_state_q[rel_slo_idx] == SLO_TRUNK) &&
                (slo_owner_q[rel_slo_idx] == c_grant_mid_c)) begin
              slo_state_q[rel_slo_idx] <= SLO_NONE;
            end
          end
          rel_ack_pend_q   <= 1'b1;
          rel_ack_master_q <= c_grant_mid_c;
          rel_ack_size_q   <= c_size_c;
          rel_ack_source_q <= c_src_c;
        end

        // Unified non-aliasing tag/data commit for BOTH ProbeAckData and ReleaseData!
        if (c_has_data_c) begin
`ifdef MOSAIC_L2_MUTANT_DROP_DIRTY_PROBEACK
          if (c_is_probe_ack_c && c_matches_active_probe_c) begin
            probe_got_dirty_q <= 1'b0;
          end
`else
          for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
            if (wr_evict_tways_c[w]) begin
              tag_valid_q[c_set_c][w] <= 1'b0;
            end
          end
          if (wr_kill_buddy_c) begin
            buddy_valid_q[c_set_c] <= 1'b0;
          end
          if (scrub_pend_q && (scrub_set_q == c_set_c) &&
              ((scrub_tway_q == c_target_tway_c) || wr_evict_tways_c[scrub_tway_q])) begin
            scrub_pend_q <= 1'b0;
          end
          if (buddy_wr_pend_q && (buddy_wr_set_q == c_set_c) &&
              ((buddy_wr_tway_q == c_target_tway_c) || wr_evict_tways_c[buddy_wr_tway_q] ||
               ((comp_enc_mode_c != 3'd0) && (buddy_wr_dway_q == wr_sel_dway_c)) ||
               wr_buddy_alloc_ok_c)) begin
            buddy_wr_pend_q <= 1'b0;
          end

          tag_valid_q[c_set_c][c_target_tway_c] <= 1'b1;
          tag_ver_q[c_set_c][c_target_tway_c]   <= alloc_ver_ctr_q[c_set_c];
          alloc_ver_ctr_q[c_set_c]              <= alloc_ver_ctr_q[c_set_c] + 8'd1;
          if (!c_tag_hit_c) begin
            repl_ptr_q[c_set_c] <= c_target_tway_c + {{(TWAY_W-1){1'b0}}, 1'b1};
          end

          if (wr_buddy_alloc_ok_c) begin
            buddy_wr_pend_q <= 1'b1;
            buddy_wr_set_q  <= c_set_c;
            buddy_wr_dway_q <= wr_buddy_dway_c;
            buddy_wr_tway_q <= c_target_tway_c;
            buddy_wr_tag_q  <= c_tag_c;
            buddy_wr_dom_q  <= c_eff_dom_c;
            buddy_wr_ver_q  <= alloc_ver_ctr_q[c_set_c];
            buddy_wr_line_q <= c_line_c;
          end

          dirty_wb_committed_q <= 1'b1;

          if (c_is_probe_ack_c && c_matches_active_probe_c) begin
            mshr_line_q       <= c_line_c;
            mshr_line_valid_q <= 1'b1;
            probe_got_dirty_q <= 1'b1;
            hit_q             <= 1'b1;
            hit_tway_q        <= c_target_tway_c;
            hit_dway_q        <= wr_sel_dway_c;
            hit_half_q        <= wr_sel_half_c;
            hit_ver_q         <= alloc_ver_ctr_q[c_set_c];
            hit_dirty_q       <= 1'b1;
            hit_enc_mode_q    <= comp_enc_mode_c;
            hit_enc_meta_q    <= comp_enc_meta_c;
            hit_ras_mir_q     <= comp_enc_ras_mir_c;
            hit_buddy_mir_q   <= wr_buddy_alloc_ok_c;
          end else begin
            // Voluntary ReleaseData or standalone ProbeAckData -> write through to AXI DRAM
            // A completing write frees the head in this cycle. With a queued
            // tail the old tail advances and the new line occupies the tail.
            if (!wb_active_q || (wb_b_fire_c && !wb_pend_q)) begin
              wb_active_q   <= 1'b1;
              wb_aw_sent_q  <= 1'b0;
              wb_w_done_q   <= 1'b0;
              wb_beat_cnt_q <= {AXI_BEAT_W{1'b0}};
              wb_addr_q     <= c_addr_c[PA_W-1:6];
              wb_line_q     <= c_line_c;
            end else begin
              wb_pend_q      <= 1'b1;
              wb_pend_addr_q <= c_addr_c[PA_W-1:6];
              wb_pend_line_q <= c_line_c;
            end
          end
`endif
        end
      end

      // Main Bank Pipeline / MSHR State Machine
      case (fsm_q)
        ST_IDLE: begin
          if (a_can_accept_c) begin
            rr_a_ptr_q        <= rr_rotate_next(a_grant_oh_c);
            req_master_q      <= a_grant_mid_c;
            req_opcode_q      <= a_opcode_c;
            req_param_q       <= tl_a_param_i[a_grant_mid_c*3 +: 3];
            req_size_q        <= tl_a_size_i[a_grant_mid_c*3 +: 3];
            req_source_q      <= tl_a_source_i[a_grant_mid_c*SRC_W +: SRC_W];
            req_addr_q        <= tl_a_addr_i[a_grant_mid_c*PA_W +: PA_W];
            req_mask_q        <= tl_a_mask_i[a_grant_mid_c*8 +: 8];
            req_wdata_q       <= tl_a_data_i[a_grant_mid_c*64 +: 64];
            req_dom_q         <= tl_a_dom_i[a_grant_mid_c*DOM_W +: DOM_W];
            req_pg16k_q       <= tl_a_pg16k_i[a_grant_mid_c];
            req_cas_q         <= tl_a_cas_i[a_grant_mid_c];
            req_dirty_wb_q    <= tl_a_dirty_wb_i[a_grant_mid_c];
            req_cas_cmp_q     <= tl_a_cas_cmp_i[a_grant_mid_c*64 +: 64];
            mshr_line_valid_q <= a_quarantined_c;
            sram_rd_pend_q    <= 1'b0;
            buddy_rd_req_q    <= 1'b0;
            buddy_rd_pend_q   <= 1'b0;
            s3_sram_valid_q   <= 1'b0;
            s3_buddy_valid_q  <= 1'b0;
            probe_got_dirty_q <= 1'b0;
            need_data_wr_q    <= 1'b0;
            wb_wait_q         <= 1'b0;
            axi_r_err_q       <= 1'b0;
            wb_err_rsp_q      <= a_quarantined_c;
            fsm_q             <= a_quarantined_c ? ST_DECODE_RSP : ST_TAG_DIR;
            if (a_quarantined_c) begin
              // Reuse the registered D error path. No tag lookup, probe,
              // SRAM change, AXI access, or grant of ownership is issued.
              hit_enc_mode_q <= 3'd5;
              grant_param_q  <= CAP_TON;
            end
          end else begin
            sram_rd_pend_q   <= 1'b0;
            buddy_rd_req_q   <= 1'b0;
            buddy_rd_pend_q  <= 1'b0;
            s3_sram_valid_q  <= 1'b0;
            s3_buddy_valid_q <= 1'b0;
          end
        end

        ST_TAG_DIR: begin
          // S1/S2: Latch Tag match, update PRCT/SLO, launch probes/refill/Data SRAM
          hit_q           <= tag_hit_c;
          hit_tway_q      <= tag_hit_c ? tag_hit_way_c : tag_alloc_way_c;
          hit_dway_q      <= tag_hit_c ? tag_hit_dway_c : tag_alloc_way_c[DWAY_W-1:0];
          hit_half_q      <= tag_hit_c ? tag_hit_half_c : 1'b0;
          hit_ver_q       <= tag_hit_c ? tag_hit_ver_c  : 8'd0;
          hit_enc_mode_q  <= tag_hit_c ? tag_hit_mode_c : 3'd5;
          hit_enc_meta_q  <= tag_hit_c ? tag_hit_meta_c : 5'd0;
          hit_dirty_q     <= tag_hit_c ? tag_hit_dirty_c : 1'b0;
          hit_ras_mir_q   <= tag_hit_c ? tag_hit_ras_mir_c : 1'b0;
          hit_buddy_mir_q <= tag_hit_c ? tag_hit_buddy_c : 1'b0;
          grant_param_q   <= req_needs_write_c ? CAP_TOT :
                             ((!prct_hit_c || (prct_st_c == PRCT_PRIV_CORE && prct_own_c == req_master_q))
                              ? CAP_TOT : CAP_TOB);

          // Precise line-level UOC invalidation when writing to an exec_tracked page
          if (req_needs_write_c && prct_hit_c && prct_exec_q[req_prct_idx_c]) begin
            uoc_inv_v_q  <= 1'b1;
            uoc_inv_pa_q <= {req_addr_q[PA_W-1:6], 6'b000000};
          end
          // (PRCT transitions + synchronized P2-1 parity handled in unified block above.)

          // Allocate/track line in SLO whenever probes are required or page is shared
          if ((|probe_targets_c) || (prct_hit_c && (prct_st_c != PRCT_PRIV_CORE || prct_own_c != req_master_q))) begin
            slo_valid_q[req_slo_idx_c]     <= 1'b1;
            slo_line_addr_q[req_slo_idx_c] <= req_line_addr_c;
            if (!slo_hit_c) begin
              if (prct_hit_c && (prct_st_c == PRCT_PRIV_CORE)) begin
                // Seed SLO with previous exclusive page owner before probing it
                slo_state_q[req_slo_idx_c]   <= SLO_TRUNK;
                slo_owner_q[req_slo_idx_c]   <= prct_own_c;
                slo_sharers_q[req_slo_idx_c] <= idx_to_oh(prct_own_c);
              end else begin
                // Cleanly initialize fresh/replaced SLO entry (never inherit stale bits!)
                slo_state_q[req_slo_idx_c]   <= SLO_NONE;
                slo_owner_q[req_slo_idx_c]   <= req_master_q;
                slo_sharers_q[req_slo_idx_c] <= {NUM_MASTERS{1'b0}};
              end
            end
          end

          // Preview-Hint stride filter training on demand misses (strictly domain-isolated)
          if (!tag_hit_c) begin
            logic ph_found;
            stat_misses_q <= stat_misses_q + 32'd1;
            ph_found = 1'b0;
            for (int unsigned k = 0; k < 4; k = k + 1) begin
              if (ph_valid_q[k] && (ph_dom_q[k] == req_dom_q) && !ph_found) begin
                logic [11:0] delta_v;
                delta_v = req_addr_q[11:0] - ph_last_pa_q[k][11:0];
                if (delta_v == ph_stride_q[k] && (delta_v != 12'd0)) begin
                  ph_found = 1'b1;
                  ph_last_pa_q[k] <= req_addr_q;
                  if (ph_conf_q[k] != 2'd3) ph_conf_q[k] <= ph_conf_q[k] + 2'd1;
                  if (ph_conf_q[k] >= 2'd1) begin
                    ph_out_v_q   <= 1'b1;
                    ph_out_pa_q  <= req_addr_q + {{(PA_W-12){1'b0}}, delta_v};
                    ph_out_dom_q <= req_dom_q;
                  end
                end
              end
            end
            if (!ph_found) begin
              ph_valid_q[ph_repl_q]   <= 1'b1;
              ph_dom_q[ph_repl_q]     <= req_dom_q;
              ph_last_pa_q[ph_repl_q] <= req_addr_q;
              ph_stride_q[ph_repl_q]  <= 12'd64; // Seed +1 cache line stride
              ph_conf_q[ph_repl_q]    <= 2'd0;
              ph_repl_q               <= ph_repl_q + 2'd1;
            end
          end else begin
            stat_hits_q <= stat_hits_q + 32'd1;
            if (tag_hit_mode_c == 3'd0) stat_zero_hits_q <= stat_zero_hits_q + 32'd1;
            if ((tag_hit_mode_c == 3'd1) || (tag_hit_mode_c == 3'd2)) stat_comp_16b_q <= stat_comp_16b_q + 32'd1;
            if ((tag_hit_mode_c == 3'd3) || (tag_hit_mode_c == 3'd4)) stat_comp_32b_q <= stat_comp_32b_q + 32'd1;
          end

          // Decide next pipeline stage
          if (|probe_targets_c) begin
            probe_pend_mask_q <= probe_targets_c;
            probe_ack_wait_q  <= probe_targets_c;
            probe_cap_q       <= probe_target_cap_c;
            fsm_q             <= ST_PROBE_SEND;
          end else if (tag_hit_c) begin
            fastlane_hit_q <= pod_fastlane_ok_c;
            if (pod_fastlane_ok_c) stat_fastlane_hits_q <= stat_fastlane_hits_q + 32'd1;
            if (tag_hit_mode_c == 3'd0) begin
              // ZERO_0B hit: skip Data SRAM entirely (0% SRAM dynamic power!)
              mshr_line_q       <= 512'd0;
              mshr_line_valid_q <= 1'b1;
              sram_rd_pend_q    <= 1'b0;
              s3_sram_valid_q   <= 1'b0;
              if (req_needs_write_c && !req_is_acquire_c) begin
                amo_old_word_q <= 64'd0;
                mshr_line_q[req_word_idx_c*64 +: 64] <= eval_far_amo(
                    req_opcode_q, req_param_q, req_size_q, req_cas_q,
                    64'd0, req_wdata_q, req_cas_cmp_q, req_mask_q);
                need_data_wr_q <= 1'b1;
              end
              fsm_q <= ST_DECODE_RSP;
            end else if (pod_fastlane_ok_c && !req_needs_write_c) begin
              // Pod-Elastic local home-bank fast-lane: SRAM read issued in S1/S2
              mshr_line_valid_q <= 1'b0;
              sram_rd_pend_q    <= 1'b1;
              buddy_rd_req_q    <= 1'b0;
              buddy_rd_pend_q   <= 1'b0;
              s3_sram_valid_q   <= 1'b0;
              s3_buddy_valid_q  <= 1'b0;
              fsm_q             <= ST_DECODE_RSP;
            end else begin
              fsm_q <= ST_DATA_RD;
            end
          end else begin
            // Cache miss: launch downstream AXI4 CWF WRAP refill
            axi_beat_cnt_q <= {AXI_BEAT_W{1'b0}};
            axi_ar_sent_q  <= 1'b0;
            axi_r_err_q    <= 1'b0;
            fsm_q          <= ST_AXI_RD;
          end
        end

        ST_PROBE_SEND: begin
          if (tl_b_valid_o && tl_b_ready_i) begin
            probe_pend_mask_q[b_pick_mid_c] <= 1'b0;
            stat_probes_q                   <= stat_probes_q + 32'd1;
            if ((probe_pend_mask_q & ~b_pick_oh_c) == {NUM_MASTERS{1'b0}}) begin
              fsm_q <= ST_PROBE_WAIT;
            end
          end
        end

        ST_PROBE_WAIT: begin
          // Wait until ALL targeted probes have completed via Channel C
          if (probe_ack_wait_q == {NUM_MASTERS{1'b0}}) begin
            if (probe_got_dirty_q) begin
              // Dirty line arrived via ProbeAckData — always write through to AXI4 DRAM
              // (applying AMO/Put first when needed) so zero dirty lines are ever lost!
              if (req_needs_write_c && !req_is_acquire_c) begin
                amo_old_word_q <= mshr_line_q[req_word_idx_c*64 +: 64];
                mshr_line_q[req_word_idx_c*64 +: 64] <= eval_far_amo(
                    req_opcode_q, req_param_q, req_size_q, req_cas_q,
                    mshr_line_q[req_word_idx_c*64 +: 64], req_wdata_q, req_cas_cmp_q, req_mask_q);
              end
              mshr_line_valid_q <= 1'b1;
              need_data_wr_q    <= 1'b1;
              fsm_q             <= ST_DECODE_RSP;
            end else if (hit_q) begin
              fsm_q <= ST_DATA_RD;
            end else begin
              axi_beat_cnt_q <= {AXI_BEAT_W{1'b0}};
              axi_ar_sent_q  <= 1'b0;
              axi_r_err_q    <= 1'b0;
              fsm_q          <= ST_AXI_RD;
            end
          end
        end

        ST_AXI_RD: begin
          if (!axi_ar_sent_q) begin
            if (axi_arvalid_o && axi_arready_i) begin
              axi_ar_sent_q <= 1'b1;
            end
          end else if (axi_rvalid_i && axi_rready_o) begin
            logic nxt_r_err_v;
            nxt_r_err_v    = axi_r_err_q || (axi_rresp_i != 2'b00);
            axi_r_err_q    <= nxt_r_err_v;
            mshr_line_q    <= axi_r_next_line_c;
            axi_beat_cnt_q <= axi_beat_cnt_q + {{(AXI_BEAT_W-1){1'b0}}, 1'b1};
            if (axi_rlast_i || (axi_beat_cnt_q == AXI_BEAT_W'(AXI_BEATS - 1))) begin
              mshr_line_valid_q <= 1'b1;
              if (nxt_r_err_v) begin
                // Failed AXI refill burst (SLVERR/DECERR on ANY beat): NEVER install valid tag!
                need_data_wr_q <= 1'b0;
              end else begin
                need_data_wr_q        <= 1'b1;
                repl_ptr_q[req_set_c] <= hit_tway_q + {{(TWAY_W-1){1'b0}}, 1'b1};
                if (req_needs_write_c && !req_is_acquire_c) begin
                  amo_old_word_q <= axi_r_cur_word_c;
                  mshr_line_q[req_word_idx_c*64 +: 64] <= eval_far_amo(
                      req_opcode_q, req_param_q, req_size_q, req_cas_q,
                      axi_r_cur_word_c, req_wdata_q, req_cas_cmp_q, req_mask_q);
                end
              end
              fsm_q <= ST_DECODE_RSP;
            end
          end
        end

        ST_DATA_RD: begin
          // S3 -> S4: 1-cycle sync Data SRAM output ready next cycle (wait if Channel C/MBIST holds SRAM)
          if (!c_dirty_write_c && !mbist_en_i) begin
            mshr_line_valid_q <= 1'b0;
            sram_rd_pend_q    <= 1'b1;
            buddy_rd_req_q    <= 1'b0;
            buddy_rd_pend_q   <= 1'b0;
            s3_sram_valid_q   <= 1'b0;
            s3_buddy_valid_q  <= 1'b0;
            fsm_q             <= ST_DECODE_RSP;
          end
        end

        ST_DECODE_RSP: begin
          // S3 -> S4 registered boundary: capture Data SRAM ECC read output cleanly
          if (!mshr_line_valid_q && sram_rd_pend_q) begin
            logic         use_hi_half_v;
            logic [511:0] cap_line_v;
            logic         cap_h0_dbe_v;
            logic         cap_h1_dbe_v;

            use_hi_half_v = hit_half_q && !hit_ras_mir_q && (hit_enc_mode_q != 3'd5);
            cap_line_v    = use_hi_half_v ? {256'd0, data_rline_c[511:256]} : data_rline_c;
            cap_h0_dbe_v  = use_hi_half_v ? (|data_dbe_c[7:4]) : (|data_dbe_c[3:0]);
            cap_h1_dbe_v  = use_hi_half_v ? 1'b0               : (|data_dbe_c[7:4]);

            s3_sram_line_q   <= cap_line_v;
            s3_sram_h0_dbe_q <= cap_h0_dbe_v;
            s3_sram_h1_dbe_q <= cap_h1_dbe_v;
            sram_rd_pend_q   <= 1'b0;

            if ((hit_enc_mode_q == 3'd5) && hit_dirty_q &&
                (cap_h0_dbe_v || cap_h1_dbe_v) && auth_buddy_hit_c) begin
              // Primary dirty RAW_64B suffered DBE -> read ECC-protected partner-way buddy!
              buddy_rd_req_q   <= 1'b1;
              s3_sram_valid_q  <= 1'b0;
              s3_buddy_valid_q <= 1'b0;
            end else begin
              s3_sram_valid_q  <= 1'b1;
              s3_buddy_valid_q <= 1'b0;
            end
          end else if (!mshr_line_valid_q && buddy_rd_req_q) begin
            if (!auth_buddy_hit_c) begin
              // Buddy invalidated/replaced before read could issue -> fail-safe uncorrectable
              buddy_rd_req_q   <= 1'b0;
              s3_buddy_valid_q <= 1'b0;
              s3_sram_valid_q  <= 1'b1;
            end else if (!c_dirty_write_c && !mbist_en_i) begin
              buddy_rd_req_q   <= 1'b0;
              buddy_rd_pend_q  <= 1'b1;
            end
          end else if (!mshr_line_valid_q && buddy_rd_pend_q) begin
            buddy_rd_pend_q <= 1'b0;
            s3_sram_valid_q <= 1'b1;
            if (auth_buddy_hit_c && (|data_dbe_c == 1'b0)) begin
              s3_buddy_valid_q <= 1'b1;
              s3_buddy_line_q  <= data_rline_c;
            end else begin
              // Buddy also suffered SECDED DBE or lost provenance -> fail-safe uncorrectable!
              s3_buddy_valid_q         <= 1'b0;
              buddy_valid_q[req_set_c] <= 1'b0;
            end
          end

          // Capture RAS status & enqueue SRAM scrub writeback on healed lines
          if (!mshr_line_valid_q && dec_sram_ready_c && comp_dec_valid_o_c) begin
            ras_healed_q  <= comp_dec_healed_o_c;
            ras_refetch_q <= comp_dec_refetch_o_c;
            ras_uncorr_q  <= comp_dec_uncorr_o_c;
            if (comp_dec_scrub_o_c && !(req_needs_write_c && !req_is_acquire_c) &&
                !(dom_flush_valid_i && (dom_flush_id_i == req_dom_q)) &&
                !(c_dirty_write_c && (c_set_c == req_set_c) &&
                  ((c_target_tway_c == hit_tway_q) || wr_evict_tways_c[hit_tway_q]))) begin
              scrub_pend_q  <= 1'b1;
              scrub_set_q   <= req_set_c;
              scrub_tway_q  <= hit_tway_q;
              scrub_dway_q  <= hit_dway_q;
              scrub_half_q  <= hit_half_q;
              scrub_tag_q   <= req_tag_c;
              scrub_dom_q   <= req_dom_q;
              scrub_ver_q     <= hit_ver_q;
              scrub_dirty_q   <= hit_dirty_q;
              scrub_mode_q    <= hit_enc_mode_q;
              scrub_ras_mir_q <= hit_ras_mir_q;
              scrub_line_q    <= comp_dec_line_o_c;
            end
          end

          if (dec_refetch_eff_c) begin
            // Self-healing clean line DBE -> invalidate corrupted tag & launch AXI miss-refetch!
            tag_valid_q[req_set_c][hit_tway_q] <= 1'b0;
            if (buddy_valid_q[req_set_c] && (buddy_tway_q[req_set_c] == hit_tway_q)) begin
              buddy_valid_q[req_set_c] <= 1'b0;
            end
            if (scrub_pend_q && (scrub_set_q == req_set_c) && (scrub_tway_q == hit_tway_q)) begin
              scrub_pend_q <= 1'b0;
            end
            hit_q            <= 1'b0;
            sram_rd_pend_q   <= 1'b0;
            buddy_rd_req_q   <= 1'b0;
            buddy_rd_pend_q  <= 1'b0;
            s3_sram_valid_q  <= 1'b0;
            s3_buddy_valid_q <= 1'b0;
            axi_beat_cnt_q   <= {AXI_BEAT_W{1'b0}};
            axi_ar_sent_q   <= 1'b0;
            axi_r_err_q     <= 1'b0;
            fsm_q           <= ST_AXI_RD;
          end else if (need_data_wr_q) begin
            // Commit encoded line to Data SRAM + Tag metadata cleanly (yielding if Channel C writes)
            if (mshr_data_write_c) begin
              for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
                if (wr_evict_tways_c[w]) begin
                  tag_valid_q[req_set_c][w] <= 1'b0;
                end
              end
              if (wr_kill_buddy_c) begin
                buddy_valid_q[req_set_c] <= 1'b0;
              end
              if (scrub_pend_q && (scrub_set_q == req_set_c) &&
                  ((scrub_tway_q == hit_tway_q) || wr_evict_tways_c[scrub_tway_q])) begin
                scrub_pend_q <= 1'b0;
              end
              if (buddy_wr_pend_q && (buddy_wr_set_q == req_set_c) &&
                  ((buddy_wr_tway_q == hit_tway_q) || wr_evict_tways_c[buddy_wr_tway_q] ||
                   ((comp_enc_mode_c != 3'd0) && (buddy_wr_dway_q == wr_sel_dway_c)) ||
                   wr_buddy_alloc_ok_c)) begin
                buddy_wr_pend_q <= 1'b0;
              end

              hit_q                              <= 1'b1;
              hit_dway_q                         <= wr_sel_dway_c;
              hit_half_q                         <= wr_sel_half_c;
              hit_ver_q                          <= alloc_ver_ctr_q[req_set_c];
              hit_enc_mode_q                     <= comp_enc_mode_c;
              hit_enc_meta_q                     <= comp_enc_meta_c;
              hit_dirty_q                        <= mshr_store_dirty_c;
              hit_ras_mir_q                      <= comp_enc_ras_mir_c;
              hit_buddy_mir_q                    <= wr_buddy_alloc_ok_c;
              tag_valid_q[req_set_c][hit_tway_q] <= 1'b1;
              tag_ver_q[req_set_c][hit_tway_q]   <= alloc_ver_ctr_q[req_set_c];
              alloc_ver_ctr_q[req_set_c]         <= alloc_ver_ctr_q[req_set_c] + 8'd1;
              need_data_wr_q                     <= 1'b0;

              if (wr_buddy_alloc_ok_c) begin
                buddy_wr_pend_q <= 1'b1;
                buddy_wr_set_q  <= req_set_c;
                buddy_wr_dway_q <= wr_buddy_dway_c;
                buddy_wr_tway_q <= hit_tway_q;
                buddy_wr_tag_q  <= req_tag_c;
                buddy_wr_dom_q  <= req_dom_q;
                buddy_wr_ver_q  <= alloc_ver_ctr_q[req_set_c];
                buddy_wr_line_q <= mshr_line_q;
              end

              if (wb_needed_c) begin
                wb_active_q   <= 1'b1;
                wb_wait_q     <= 1'b1;
                wb_aw_sent_q  <= 1'b0;
                wb_w_done_q   <= 1'b0;
                wb_beat_cnt_q <= {AXI_BEAT_W{1'b0}};
                wb_addr_q     <= req_line_addr_c;
                wb_line_q     <= mshr_line_q;
              end
            end
          end else if (!mshr_line_valid_q && rsp_data_avail_c && !dec_uncorr_eff_c &&
                       req_needs_write_c && !req_is_acquire_c) begin
            // Apply Put / Far Atomic RMW on clean/healed hit line, then commit write
            amo_old_word_q    <= comp_dec_line_o_c[req_word_idx_c*64 +: 64];
            mshr_line_q       <= comp_dec_line_o_c;
            mshr_line_q[req_word_idx_c*64 +: 64] <= eval_far_amo(
                req_opcode_q, req_param_q, req_size_q, req_cas_q,
                comp_dec_line_o_c[req_word_idx_c*64 +: 64], req_wdata_q, req_cas_cmp_q, req_mask_q);
            mshr_line_valid_q <= 1'b1;
            s3_sram_valid_q   <= 1'b0;
            s3_buddy_valid_q  <= 1'b0;
            need_data_wr_q    <= 1'b1;
          end else if (tl_d_valid_o && tl_d_ready_i && !rel_ack_pend_q) begin
            sram_rd_pend_q   <= 1'b0;
            buddy_rd_req_q   <= 1'b0;
            buddy_rd_pend_q  <= 1'b0;
            s3_sram_valid_q  <= 1'b0;
            s3_buddy_valid_q <= 1'b0;
            axi_r_err_q      <= 1'b0;
            wb_err_rsp_q     <= 1'b0;
            // Update SLO directory permissions & monotonic line_version upon non-denied Grant!
            if (!rsp_err_c && slo_valid_q[req_slo_idx_c] &&
                (slo_line_addr_q[req_slo_idx_c] == req_line_addr_c)) begin
              slo_version_q[req_slo_idx_c] <= slo_version_q[req_slo_idx_c] + 16'd1;
              last_line_ver_q              <= slo_version_q[req_slo_idx_c] + 16'd1;
              if (req_is_acquire_c) begin
                if (grant_param_q == CAP_TOT) begin
                  slo_state_q[req_slo_idx_c]   <= SLO_TRUNK;
                  slo_owner_q[req_slo_idx_c]   <= req_master_q;
                  slo_sharers_q[req_slo_idx_c] <= req_m_oh_c;
                end else begin
                  slo_state_q[req_slo_idx_c]                  <= SLO_BRANCH;
                  slo_sharers_q[req_slo_idx_c][req_master_q]  <= 1'b1;
                end
              end
            end else if (!rsp_err_c) begin
              last_line_ver_q <= last_line_ver_q + 16'd1;
            end

            if (req_is_acquire_c) begin
`ifdef MOSAIC_L2_MUTANT_EARLY_GRANT_BEFORE_E
              // Negative-control mutant: releases line lock BEFORE Channel E GrantAck!
              fsm_q <= ST_IDLE;
`else
              fsm_q <= ST_WAIT_E;
`endif
            end else begin
              fsm_q <= ST_IDLE;
            end
          end
        end

        ST_WAIT_E: begin
          // Hold MSHR line lock strictly until Channel E GrantAck arrives
          if (e_any_fire_c && e_matches_sink_c) begin
            grant_sink_q <= grant_sink_q + SINK_W'(NUM_BANKS);
            fsm_q        <= ST_IDLE;
          end
        end

        default: begin
          fsm_q <= ST_IDLE;
        end
      endcase
      // Highest priority over simultaneous RAS decode status pulses.
      if (wb_custody_fail_c || a_dirty_data_fail_c || a_clamp_fail_c) begin
        ras_uncorr_q <= 1'b1;
        if (!wb_poison_valid_q) begin
          wb_poison_valid_q <= 1'b1;
          wb_poison_addr_q  <= failed_line_c;
        end
        if ((wb_poison_valid_q && wb_poison_addr_q != failed_line_c) ||
            (wb_custody_fail_c && (a_dirty_data_fail_c || a_clamp_fail_c) && wb_addr_q != a_failed_line_c)) begin
          wb_poison_all_q <= 1'b1;
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // Live SWMR, Isolation & Tag/PRCT Parity Feeds for mosaic_coh_sentinel
  // -------------------------------------------------------------------------
  logic swmr_ok_c;
  logic prct_par_err_c;
  always_comb begin : comb_swmr_check
    swmr_ok_c      = 1'b1;
    prct_par_err_c = 1'b0;
    for (int unsigned l = 0; l < SLO_ENTRIES; l = l + 1) begin
      if (slo_valid_q[l] && (slo_state_q[l] == SLO_TRUNK)) begin
        // SWMR: when TRUNK is held by owner, NO other master may be in sharers!
        if ((slo_sharers_q[l] & ~idx_to_oh(slo_owner_q[l])) != {NUM_MASTERS{1'b0}}) begin
          swmr_ok_c = 1'b0;
        end
      end
    end
    for (int unsigned p = 0; p < PRCT_ENTRIES; p = p + 1) begin
      if (ECC_EN && prct_valid_q[p]) begin
        if (prct_parity_calc(prct_state_q[p], prct_owner_q[p], prct_sharers_q[p],
                             prct_pg16k_q[p], prct_exec_q[p], prct_ppn_q[p],
                             prct_epoch_q[p]) != prct_par_q[p]) begin
          prct_par_err_c = 1'b1;
        end
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */
  logic [2:0] unused_c_param;
  assign unused_c_param = c_param_c;
  logic [5:0] unused_c_addr_lo;
  assign unused_c_addr_lo = c_addr_c[5:0];
  logic unused_dec_misc;
  assign unused_dec_misc = scrub_dirty_q ^ (|comp_dec_dom_o_c) ^ (|tag_hit_dom_c) ^
                           dirty_wb_committed_q ^ c_served_q ^ (|cmo_req_pa_i[5:0]);
  /* verilator lint_on UNUSEDSIGNAL */

  // Outputs
  assign page_inv_bcast_valid_o     = page_inv_v_q;
  assign page_inv_ppn_o             = page_inv_ppn_q;
  assign page_inv_pg16k_o           = page_inv_pg16k_q;
  assign page_inv_epoch_o           = page_inv_epoch_q;
  assign coh_inv_uoc_valid_o        = uoc_inv_v_q;
  assign coh_inv_uoc_pa_o           = uoc_inv_pa_q;
  assign pod_fastlane_hit_o         = fastlane_hit_q;
  assign ras_mbu_healed_o           = ras_healed_q;
  assign ras_refetch_o              = ras_refetch_q;
  assign ras_uncorr_fault_o         = ras_uncorr_q;
  assign sentinel_swmr_ok_o         = swmr_ok_c;
  assign sentinel_dom_ok_o          = !comp_q_fault_c;
  assign sentinel_mshr_active_o     = (fsm_q != ST_IDLE);
  assign sentinel_line_ver_o        = last_line_ver_q;
  assign sentinel_tag_parity_err_o  = tag_par_err_c;
  assign sentinel_prct_parity_err_o = prct_par_err_c;
  assign stat_hits_o            = stat_hits_q;
  assign stat_misses_o          = stat_misses_q;
  assign stat_probes_o          = stat_probes_q;
  assign stat_zero_hits_o       = stat_zero_hits_q;
  assign stat_comp_16b_o        = stat_comp_16b_q;
  assign stat_comp_32b_o        = stat_comp_32b_q;
  assign stat_fastlane_hits_o   = stat_fastlane_hits_q;

`ifdef FORMAL
  logic f_ids_ok_c;
  always_comb begin : comb_f_ids_ok
    f_ids_ok_c = (32'(req_master_q) < NUM_MASTERS);
    for (int unsigned p = 0; p < PRCT_ENTRIES; p = p + 1) begin
      if (32'(prct_owner_q[p]) >= NUM_MASTERS) f_ids_ok_c = 1'b0;
    end
    for (int unsigned l = 0; l < SLO_ENTRIES; l = l + 1) begin
      if (32'(slo_owner_q[l]) >= NUM_MASTERS) f_ids_ok_c = 1'b0;
    end
  end

  assign f_fsm_state_o          = fsm_q;
  assign f_wait_grantack_o      = (fsm_q == ST_WAIT_E);
  assign f_rr_ptr_o             = rr_a_ptr_q;
  assign f_slo_sharers0_o       = slo_sharers_q[0];
  assign f_slo_has_trunk0_o     = slo_valid_q[0] && (slo_state_q[0] == SLO_TRUNK);
  assign f_slo_owner0_o         = slo_owner_q[0];
  assign f_prct_state0_o        = prct_state_q[0];
  assign f_prct_owner0_o        = prct_owner_q[0];
  assign f_prct_promote_req_o   = (fsm_q == ST_TAG_DIR) && !slo_hit_c && prct_hit_c &&
                                  (prct_st_c == PRCT_PRIV_CORE) && (prct_own_c != req_master_q);
  assign f_prct_promote_prev_o  = prct_own_c;
  assign f_probe_pend_o         = probe_pend_mask_q;
  assign f_ids_valid_o          = f_ids_ok_c;
  assign f_c_served_o           = c_served_q;
  assign f_dirty_wb_committed_o = dirty_wb_committed_q;

`ifdef FORMAL_MOXOR_BANK
  // White-box inductive invariants for formal/l2_moxor_bank_coherence.sv
  logic f_no_alias_c;
  always_comb begin : comb_f_no_alias
    f_no_alias_c = 1'b1;
    for (int unsigned s = 0; s < NUM_SETS; s = s + 1) begin
      logic [DATA_WAYS-1:0] seen_h0;
      logic [DATA_WAYS-1:0] seen_h1;
      seen_h0 = {DATA_WAYS{1'b0}};
      seen_h1 = {DATA_WAYS{1'b0}};

      if (buddy_valid_q[s]) begin
        seen_h0[buddy_dway_q[s]] = 1'b1;
        seen_h1[buddy_dway_q[s]] = 1'b1;
      end

      for (int unsigned w = 0; w < TAG_WAYS; w = w + 1) begin
        /* verilator lint_off UNUSEDSIGNAL */
        logic [TAG_W-1:0]  ft_tag;
        logic [2:0]        ft_mode;
        logic [4:0]        ft_meta;
        logic [DWAY_W-1:0] ft_dway;
        logic              ft_half;
        logic              ft_dirty;
        logic              ft_ras;
        logic              ft_buddy;
        logic [DOM_W-1:0]  ft_dom;
        /* verilator lint_on UNUSEDSIGNAL */
        logic              u_h0;
        logic              u_h1;

        {ft_tag, ft_mode, ft_meta, ft_dway, ft_half, ft_dirty, ft_ras, ft_buddy, ft_dom} =
            tag_meta_mem_q[{SET_W'(s), TWAY_W'(w)}];
        u_h0 = (ft_mode == 3'd5) || ft_ras || !ft_half;
        u_h1 = (ft_mode == 3'd5) || ft_ras || ft_half;
        if (tag_valid_q[s][w] && (ft_mode != 3'd0)) begin
          if ((u_h0 && seen_h0[ft_dway]) || (u_h1 && seen_h1[ft_dway])) begin
            f_no_alias_c = 1'b0;
          end
          if (buddy_wr_pend_q && buddy_wr_still_valid_c &&
              (buddy_wr_set_q == SET_W'(s)) && (ft_dway == buddy_wr_dway_q)) begin
            f_no_alias_c = 1'b0;
          end
          if (u_h0) seen_h0[ft_dway] = 1'b1;
          if (u_h1) seen_h1[ft_dway] = 1'b1;
        end
      end
    end
  end

  // Track whether s3_buddy_valid_q came from an authentic matching buddy
  // and register healed-response provenance synchronously with ras_healed_q!
  logic             f_buddy_auth_ok_q;
  logic             f_heal_auth_ok_q;
  logic [PA_W-1:0]  f_heal_addr_q;
  logic [DOM_W-1:0] f_heal_dom_q;
  logic [511:0]     f_heal_line_q;
  logic             f_scrub_cancel_q;

  always_ff @(posedge clk_i) begin : ff_f_buddy_auth
    if (rst_i) begin
      f_buddy_auth_ok_q <= 1'b0;
      f_heal_auth_ok_q  <= 1'b1;
      f_heal_addr_q     <= {PA_W{1'b0}};
      f_heal_dom_q      <= {DOM_W{1'b0}};
      f_heal_line_q     <= 512'd0;
      f_scrub_cancel_q  <= 1'b0;
    end else begin
      f_scrub_cancel_q <= (scrub_pend_q && !scrub_exec_c &&
                           (!scrub_still_valid_c ||
                            (dom_flush_valid_i && (dom_flush_id_i == scrub_dom_q)) ||
                            (c_dirty_write_c && (c_set_c == scrub_set_q) &&
                             ((c_target_tway_c == scrub_tway_q) || wr_evict_tways_c[scrub_tway_q])) ||
                            (mshr_data_write_c && (req_set_c == scrub_set_q) &&
                             ((hit_tway_q == scrub_tway_q) || wr_evict_tways_c[scrub_tway_q])))) ||
                          (scrub_exec_c && !scrub_footprint_ok_c);

      if ((fsm_q == ST_DECODE_RSP) && !mshr_line_valid_q &&
          !sram_rd_pend_q && !buddy_rd_req_q && buddy_rd_pend_q) begin
        f_buddy_auth_ok_q <= auth_buddy_hit_c && (|data_dbe_c == 1'b0);
      end else if (!s3_buddy_valid_q) begin
        f_buddy_auth_ok_q <= 1'b0;
      end

      if (!mshr_line_valid_q && dec_sram_ready_c && comp_dec_valid_o_c && comp_dec_healed_o_c) begin
        f_heal_auth_ok_q <= hit_q &&
                            ((hit_enc_mode_q != 3'd5)
                             ? (hit_ras_mir_q && !(s3_sram_h0_dbe_q && s3_sram_h1_dbe_q))
                             : (hit_dirty_q && s3_buddy_valid_q && f_buddy_auth_ok_q));
        f_heal_addr_q    <= {req_addr_q[PA_W-1:6], 6'b000000};
        f_heal_dom_q     <= req_dom_q;
        f_heal_line_q    <= comp_dec_line_o_c;
      end
    end
  end

  logic f_s3_pipe_wf_c;
  assign f_s3_pipe_wf_c = ((fsm_q == ST_DECODE_RSP) ||
                           !(sram_rd_pend_q || buddy_rd_req_q || buddy_rd_pend_q ||
                             s3_sram_valid_q || s3_buddy_valid_q)) &&
                          (({2'd0, sram_rd_pend_q} + {2'd0, buddy_rd_req_q} +
                            {2'd0, buddy_rd_pend_q} + {2'd0, s3_sram_valid_q}) <= 3'd1) &&
                          (!mshr_line_valid_q ||
                           !(sram_rd_pend_q || buddy_rd_req_q || buddy_rd_pend_q ||
                             s3_sram_valid_q || s3_buddy_valid_q)) &&
                          (!need_data_wr_q || ((fsm_q == ST_DECODE_RSP) && mshr_line_valid_q)) &&
                          (!s3_buddy_valid_q || (s3_sram_valid_q && f_buddy_auth_ok_q));

  assign f_no_data_alias_o     = f_no_alias_c;
  assign f_healed_auth_ok_o    = f_s3_pipe_wf_c &&
                                 (!((fsm_q == ST_DATA_RD) || sram_rd_pend_q || s3_sram_valid_q ||
                                    buddy_rd_req_q || buddy_rd_pend_q) || hit_q) &&
                                 (!s3_buddy_valid_q || f_buddy_auth_ok_q) &&
                                 (!ras_healed_q || f_heal_auth_ok_q);
  assign f_healed_addr_o       = f_heal_addr_q;
  assign f_healed_dom_o        = f_heal_dom_q;
  assign f_healed_line_o       = f_heal_line_q;
  assign f_scrub_pend_o        = scrub_pend_q;
  assign f_scrub_exec_o        = scrub_exec_c && scrub_footprint_ok_c;
  assign f_scrub_cancelled_o   = f_scrub_cancel_q;
  assign f_scrub_target_ok_o   = !(scrub_exec_c && scrub_footprint_ok_c) || scrub_still_valid_c;
  assign f_scrub_addr_o        = {scrub_tag_q, scrub_set_q, 6'b000000};
  assign f_scrub_dom_o         = scrub_dom_q;
  assign f_scrub_line_o        = scrub_line_q;
  assign f_buddy_wr_pend_o     = buddy_wr_pend_q;
  assign f_axi_r_err_q_o       = axi_r_err_q;
  assign f_tag_install_pulse_o = mshr_data_write_c;
`endif
`ifdef FORMAL_QUARANTINE_OBS
  assign f_wb_poison_valid_o = wb_poison_valid_q;
  assign f_wb_poison_all_o   = wb_poison_all_q;
  assign f_wb_poison_addr_o  = wb_poison_addr_q;
  assign f_custody_fail_o    = wb_custody_fail_c || a_dirty_data_fail_c || a_clamp_fail_c;
  assign f_failed_line_o     = failed_line_c;
`endif
`endif

`ifdef FORMAL_WB_CONTAINMENT
`include "l2_wb_containment_props.svh"
`endif
endmodule : mosaic_l2_bank

`default_nettype wire
`endif // MOSAIC_L2_BANK_SV_
