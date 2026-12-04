// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 19B D2 — Simultaneous Dual-Frontend Co-Execution Arbiter &
// Cross-Hart SMC Coherency Bridge (`mosaic_dual_fe_arb.sv`)
// ============================================================================
// Eliminates frontend dark silicon by allowing Native RVA23 FE (Source 0:
// Host / Hypervisor / Thread 0) and Chimera v2.5 FE (Source 1: Guest /
// Translated Container / Thread 1) to fetch and issue SIMULTANEOUSLY in the
// same cycle while enforcing strict domain isolation and non-blocking SMC
// coherency:
//   * Simultaneous Same-Cycle Co-Issue:
//       - Shared-backend mode (`dual_backend_en_i == 0`): packs Host + Guest
//         valid lanes together in the same cycle whenever
//         `popcount(host_mask) + popcount(guest_mask) <= OUT_W`.
//       - Dual-backend SMT mode (`dual_backend_en_i == 1`, e.g.
//         `mosaic_smt_core` H0 Native + H1 Chimera): issues Host -> H0 and
//         Guest -> H1 at full width simultaneously in the same cycle.
//   * Configurable QoS Policies (`qos_mode_i`):
//       - `2'd0` `QOS_RR`: Strict round-robin alternation on contention.
//       - `2'd1` `QOS_HOST_PRIO`: Host-priority with literal 0-cycle VM-Exit
//         preemption (`host_vmexit_urgent_i`) and bounded anti-starvation.
//       - `2'd2` `QOS_WEIGHTED`: Programmable weighted round-robin.
//       - `2'd3` `QOS_PRESSURE`: Backend-occupancy-aware arbitration.
//   * Strict Per-Lane Domain Tagging:
//       - Every issued lane carries immutable `{fe_src, hart_id, vmid, asid}`
//         derived strictly from its originating frontend (zero cross-domain
//         aliasing).
//   * Non-Blocking Cross-Hart SMC `coh_inv` Propagation:
//       - Propagates Host stores and `fence.i` to Guest Chimera UOC with
//         0-cycle fast-bypass (or fail-closed buffered FIFO + global fence
//         escalation under backpressure) without ever stalling Host, while
//         suppressing stale Guest UOC hits while an invalidation is pending.
//   * Strictly R01- & I09-compliant: purely generic architectural naming.
// ============================================================================

`resetall
`default_nettype none

module mosaic_dual_fe_arb #(
    parameter int unsigned HOST_W         = 4,
    parameter int unsigned GUEST_W        = 4,
    parameter int unsigned OUT_W          = 4,
    parameter int unsigned PAYLOAD_W      = 64,
    parameter int unsigned HART_W         = 2,
    parameter int unsigned VMID_W         = 8,
    parameter int unsigned ASID_W         = 16,
    parameter int unsigned SMC_FIFO_DEPTH = 4
) (
    input  logic                            clk_i,
    input  logic                            rst_n_i,

    // Policy & Co-Execution Controls
    input  logic [1:0]                      qos_mode_i             = 2'd0,
    input  logic                            coexec_en_i            = 1'b1,
    input  logic                            dual_backend_en_i      = 1'b0,
    input  logic [3:0]                      host_weight_i          = 4'd2,
    input  logic [3:0]                      guest_weight_i         = 4'd2,
    input  logic [3:0]                      max_wait_i             = 4'd4,
    input  logic                            vmexit_quiesce_guest_i = 1'b0,
    input  logic                            enforce_domain_sep_i   = 1'b0,
    // Wave 22 Track 22-C: Shared-Core SMT External ICOUNT / RT Priority & TID/Mode-Key Hooks
    input  logic                            host_tid_i             = 1'b0,
    input  logic                            guest_tid_i            = 1'b1,
    input  logic [7:0]                      host_mode_key_i        = 8'd0,
    input  logic [7:0]                      guest_mode_key_i       = 8'd1,
    input  logic                            ext_pri_en_i           = 1'b0,
    input  logic                            ext_pri_tid_i          = 1'b0,
    input  logic                            ext_rt_override_i      = 1'b0,

    // Source 0: Native RVA23 Frontend (Host / Hypervisor / Thread 0)
    input  logic                            host_valid_i,
    input  logic [HOST_W-1:0]               host_lane_mask_i,
    input  logic [HOST_W*64-1:0]            host_pc_i,
    input  logic [HOST_W*PAYLOAD_W-1:0]     host_payload_i,
    input  logic [HART_W-1:0]               host_hart_id_i,
    input  logic [VMID_W-1:0]               host_vmid_i,
    input  logic [ASID_W-1:0]               host_asid_i,
    input  logic [7:0]                      host_occ_i             = 8'd0,
    input  logic                            host_vmexit_urgent_i   = 1'b0,
    output logic                            host_ready_o,

    // Source 1: Chimera v2.5 Frontend (Guest / Translated Container / Thread 1)
    input  logic                            guest_valid_i,
    input  logic [GUEST_W-1:0]              guest_lane_mask_i,
    input  logic [GUEST_W*64-1:0]           guest_pc_i,
    input  logic [GUEST_W*PAYLOAD_W-1:0]    guest_payload_i,
    input  logic [HART_W-1:0]               guest_hart_id_i,
    input  logic [VMID_W-1:0]               guest_vmid_i,
    input  logic [ASID_W-1:0]               guest_asid_i,
    input  logic [7:0]                      guest_occ_i            = 8'd0,
    input  logic                            guest_from_uoc_i       = 1'b0,
    output logic                            guest_ready_o,

    // Cross-Hart SMC Coherency Bridge (Host Store / FENCE.I -> Guest Chimera UOC)
    input  logic                            host_store_valid_i     = 1'b0,
    input  logic [63:0]                     host_store_addr_i      = 64'd0,
    input  logic                            host_fence_i_i         = 1'b0,
    input  logic                            guest_uoc_inv_ready_i  = 1'b1,
    output logic                            guest_coh_inv_valid_o,
    output logic [63:0]                     guest_coh_inv_addr_o,
    output logic                            guest_fence_i_o,
    output logic                            smc_inv_pending_o,
    output logic                            smc_fifo_full_o,

    // Unified Shared-Backend Arbitrated Output Port (dual_backend_en_i == 0)
    input  logic                            out_ready_i            = 1'b1,
    output logic                            out_valid_o,
    output logic [OUT_W-1:0]                out_lane_valid_o,
    output logic [OUT_W*64-1:0]             out_lane_pc_o,
    output logic [OUT_W*PAYLOAD_W-1:0]      out_lane_payload_o,
    output logic [OUT_W-1:0]                out_lane_fe_src_o,     // 0=Native Host FE, 1=Chimera Guest FE
    output logic [OUT_W*HART_W-1:0]         out_lane_hart_id_o,
    output logic [OUT_W*VMID_W-1:0]         out_lane_vmid_o,
    output logic [OUT_W*ASID_W-1:0]         out_lane_asid_o,
    output logic [OUT_W-1:0]                out_lane_tid_o,        // Wave 22-C: Shared-Core SMT per-lane tid
    output logic [OUT_W*8-1:0]              out_lane_mode_key_o,   // Wave 22-C: 0=Native RVA23, !=0=Chimera v2.5

    // Dual-Backend Simultaneous Issue Ports (dual_backend_en_i == 1, e.g. SMT H0/H1)
    input  logic                            h0_issue_ready_i       = 1'b1,
    output logic                            h0_issue_valid_o,
    output logic [HOST_W-1:0]               h0_issue_mask_o,
    output logic [HOST_W*64-1:0]            h0_issue_pc_o,
    output logic [HOST_W*PAYLOAD_W-1:0]     h0_issue_payload_o,
    output logic                            h0_issue_fe_src_o,
    output logic [HART_W-1:0]               h0_issue_hart_id_o,
    output logic [VMID_W-1:0]               h0_issue_vmid_o,
    output logic [ASID_W-1:0]               h0_issue_asid_o,
    output logic                            h0_issue_tid_o,
    output logic [7:0]                      h0_issue_mode_key_o,

    input  logic                            h1_issue_ready_i       = 1'b1,
    output logic                            h1_issue_valid_o,
    output logic [GUEST_W-1:0]              h1_issue_mask_o,
    output logic [GUEST_W*64-1:0]           h1_issue_pc_o,
    output logic [GUEST_W*PAYLOAD_W-1:0]    h1_issue_payload_o,
    output logic                            h1_issue_fe_src_o,
    output logic [HART_W-1:0]               h1_issue_hart_id_o,
    output logic [VMID_W-1:0]               h1_issue_vmid_o,
    output logic [ASID_W-1:0]               h1_issue_asid_o,
    output logic                            h1_issue_tid_o,
    output logic [7:0]                      h1_issue_mode_key_o,

    // Grant Status & Telemetry Counters
    output logic                            grant_host_o,
    output logic                            grant_guest_o,
    output logic                            coissue_same_cyc_o,
    output logic                            domain_alias_blocked_o,
    output logic [3:0]                      o_host_wait_o,
    output logic [3:0]                      o_guest_wait_o,
    output logic [31:0]                     o_host_grant_ctr_o,
    output logic [31:0]                     o_guest_grant_ctr_o,
    output logic [31:0]                     o_coissue_ctr_o,
    output logic [31:0]                     o_smc_inv_ctr_o,
    output logic [31:0]                     o_vmexit_preempt_ctr_o
);

    localparam logic [1:0] QOS_RR        = 2'd0;
    localparam logic [1:0] QOS_HOST_PRIO = 2'd1;
    localparam logic [1:0] QOS_WEIGHTED  = 2'd2;
    localparam logic [1:0] QOS_PRESSURE  = 2'd3;

    localparam int unsigned FIFO_D       = (SMC_FIFO_DEPTH < 2) ? 2 : SMC_FIFO_DEPTH;
    localparam int unsigned FIFO_PTR_W   = $clog2(FIFO_D);
    localparam int unsigned FIFO_CNT_W   = $clog2(FIFO_D + 1);
    localparam int unsigned CNT_W        = 4;

`ifndef YOSYS
    // ARCH-P1-03: Elaboration check preventing silent high-lane truncation when HOST_W/GUEST_W > OUT_W
    generate
        if (HOST_W > OUT_W) begin : g_err_host_w
            $error("mosaic_dual_fe_arb: HOST_W (%0d) must be <= OUT_W (%0d)", HOST_W, OUT_W);
        end
        if (GUEST_W > OUT_W) begin : g_err_guest_w
            $error("mosaic_dual_fe_arb: GUEST_W (%0d) must be <= OUT_W (%0d)", GUEST_W, OUT_W);
        end
    endgenerate
`endif

`ifdef MOSAIC_DUALFE_MUTANT_ALIAS_DOMAIN
    localparam bit MUT_ALIAS_DOMAIN = 1'b1;
`else
    localparam bit MUT_ALIAS_DOMAIN = 1'b0;
`endif
`ifdef MOSAIC_DUALFE_MUTANT_DROP_SMC_INV
    localparam bit MUT_DROP_SMC_INV = 1'b1;
`else
    localparam bit MUT_DROP_SMC_INV = 1'b0;
`endif
`ifdef MOSAIC_DUALFE_MUTANT_STARVE_GUEST
    localparam bit MUT_STARVE_GUEST = 1'b1;
`else
    localparam bit MUT_STARVE_GUEST = 1'b0;
`endif

    // =========================================================================
    // 1. Non-Blocking Cross-Hart SMC Coherency Bridge (Host -> Guest UOC)
    // =========================================================================
    logic [63:0]           smc_addr_mem_q [0:FIFO_D-1];
    logic [FIFO_PTR_W-1:0] smc_rd_ptr_q;
    logic [FIFO_PTR_W-1:0] smc_wr_ptr_q;
    logic [FIFO_CNT_W-1:0] smc_cnt_q;
    logic                  smc_fence_pend_q;

    logic smc_fifo_empty_c;
    logic smc_fifo_full_c;
    logic smc_bypass_store_c;
    logic smc_out_store_v_c;
    logic [63:0] smc_out_addr_c;
    logic smc_out_fence_c;
    logic smc_inv_any_c;
    logic smc_pop_c;
    logic smc_push_c;
    logic smc_overflow_c;

    assign smc_fifo_empty_c   = (smc_cnt_q == '0);
    assign smc_fifo_full_c    = (smc_cnt_q == FIFO_CNT_W'(FIFO_D));
    assign smc_bypass_store_c = smc_fifo_empty_c && host_store_valid_i;

    assign smc_out_store_v_c  = !MUT_DROP_SMC_INV && (!smc_fifo_empty_c || host_store_valid_i);
    assign smc_out_addr_c     = smc_fifo_empty_c ? host_store_addr_i : smc_addr_mem_q[smc_rd_ptr_q];
    assign smc_out_fence_c    = !MUT_DROP_SMC_INV && (smc_fence_pend_q || host_fence_i_i);
    assign smc_inv_any_c      = !MUT_DROP_SMC_INV && (smc_out_store_v_c || smc_out_fence_c);

    // Pop buffered entry when Guest UOC accepts single-entry inv (suppressed while global fence drains)
    assign smc_pop_c          = !smc_out_fence_c && !smc_fifo_empty_c && guest_uoc_inv_ready_i;
    assign smc_push_c         = !smc_out_fence_c && host_store_valid_i && !(smc_bypass_store_c && guest_uoc_inv_ready_i);
    assign smc_overflow_c     = smc_push_c && smc_fifo_full_c && !smc_pop_c;

    // ARCH-P1-03: Suppress single-entry coh_inv while global fence.i / smc_fence_pend_q is active
    // so guest_coh_inv_valid_o and guest_fence_i_o NEVER fire ambiguously on the same cycle!
    assign guest_coh_inv_valid_o = smc_out_store_v_c && !smc_out_fence_c;
    assign guest_coh_inv_addr_o  = smc_out_addr_c;
    assign guest_fence_i_o       = smc_out_fence_c;
    assign smc_inv_pending_o     = smc_inv_any_c;
    assign smc_fifo_full_o       = smc_fifo_full_c;

    always_ff @(posedge clk_i) begin : ff_smc_bridge
        if (!rst_n_i) begin
            smc_rd_ptr_q     <= '0;
            smc_wr_ptr_q     <= '0;
            smc_cnt_q        <= '0;
            smc_fence_pend_q <= 1'b0;
            for (int unsigned fi = 0; fi < FIFO_D; fi = fi + 1) begin
                smc_addr_mem_q[fi] <= 64'd0;
            end
        end else begin
            // Fail-closed global fence escalation if Host bursts exceed FIFO while UOC is busy
            if (smc_out_fence_c && guest_uoc_inv_ready_i) begin
                // Accepted global fence covers ALL pending buffered addresses + any concurrent store!
                smc_fence_pend_q <= 1'b0;
                smc_rd_ptr_q     <= '0;
                smc_wr_ptr_q     <= '0;
                smc_cnt_q        <= '0;
            end else begin
                if (smc_out_fence_c && !guest_uoc_inv_ready_i) begin
                    smc_fence_pend_q <= 1'b1;
                end else if (smc_overflow_c) begin
                    smc_fence_pend_q <= 1'b1;
                end

                if (smc_push_c && !smc_overflow_c) begin
                    smc_addr_mem_q[smc_wr_ptr_q] <= host_store_addr_i;
                    smc_wr_ptr_q                 <= (smc_wr_ptr_q == FIFO_PTR_W'(FIFO_D - 1))
                                                    ? '0 : (smc_wr_ptr_q + FIFO_PTR_W'(1));
                end
                if (smc_pop_c) begin
                    smc_rd_ptr_q <= (smc_rd_ptr_q == FIFO_PTR_W'(FIFO_D - 1))
                                    ? '0 : (smc_rd_ptr_q + FIFO_PTR_W'(1));
                end
                case ({(smc_push_c && !smc_overflow_c), smc_pop_c})
                    2'b10:   smc_cnt_q <= smc_cnt_q + FIFO_CNT_W'(1);
                    2'b01:   smc_cnt_q <= smc_cnt_q - FIFO_CNT_W'(1);
                    default: ;
                endcase
            end
        end
    end

    // =========================================================================
    // 2. Lane Compaction & Valid-Count Extraction (Shallow Parallel Mux Tree)
    // =========================================================================
    logic [HOST_W-1:0]           h_pk_v_c;
    logic [HOST_W*64-1:0]        h_pk_pc_c;
    logic [HOST_W*PAYLOAD_W-1:0] h_pk_pay_c;
    logic [CNT_W-1:0]            host_mask_cnt_c;
    logic [CNT_W-1:0]            host_cnt_c;

    logic [GUEST_W-1:0]           g_pk_v_c;
    logic [GUEST_W*64-1:0]        g_pk_pc_c;
    logic [GUEST_W*PAYLOAD_W-1:0] g_pk_pay_c;
    logic [CNT_W-1:0]             guest_mask_cnt_c;
    logic [CNT_W-1:0]             guest_cnt_c;

    always_comb begin : comb_compact_inputs
        logic [CNT_W-1:0] hc_v;
        logic [CNT_W-1:0] gc_v;
        h_pk_v_c    = '0;
        h_pk_pc_c   = '0;
        h_pk_pay_c  = '0;
        g_pk_v_c    = '0;
        g_pk_pc_c   = '0;
        g_pk_pay_c  = '0;
        hc_v        = '0;
        gc_v        = '0;

        for (int unsigned i = 0; i < HOST_W; i = i + 1) begin
            if (host_lane_mask_i[i]) begin
                for (int unsigned s = 0; s < HOST_W; s = s + 1) begin
                    if (hc_v == CNT_W'(s)) begin
                        h_pk_v_c[s]                          = host_valid_i;
                        h_pk_pc_c[s*64 +: 64]                = host_pc_i[i*64 +: 64];
                        h_pk_pay_c[s*PAYLOAD_W +: PAYLOAD_W] = host_payload_i[i*PAYLOAD_W +: PAYLOAD_W];
                    end
                end
                hc_v = hc_v + CNT_W'(1);
            end
        end
        host_mask_cnt_c = hc_v;
        host_cnt_c      = host_valid_i ? hc_v : '0;

        for (int unsigned i = 0; i < GUEST_W; i = i + 1) begin
            if (guest_lane_mask_i[i]) begin
                for (int unsigned s = 0; s < GUEST_W; s = s + 1) begin
                    if (gc_v == CNT_W'(s)) begin
                        g_pk_v_c[s]                          = guest_valid_i;
                        g_pk_pc_c[s*64 +: 64]                = guest_pc_i[i*64 +: 64];
                        g_pk_pay_c[s*PAYLOAD_W +: PAYLOAD_W] = guest_payload_i[i*PAYLOAD_W +: PAYLOAD_W];
                    end
                end
                gc_v = gc_v + CNT_W'(1);
            end
        end
        guest_mask_cnt_c = gc_v;
        guest_cnt_c      = guest_valid_i ? gc_v : '0;
    end

    // =========================================================================
    // 3. QoS Priority, Anti-Starvation Guard & Domain Separation Control
    // =========================================================================
    logic       rr_prio_q;
    logic       wrr_owner_q;
    logic [3:0] wrr_rem_q;
    logic       wrr_init_q;
    logic [3:0] host_wait_q;
    logic [3:0] guest_wait_q;

    logic [3:0] eff_max_wait_c;
    logic [3:0] eff_host_w_c;
    logic [3:0] eff_guest_w_c;
    logic [3:0] cur_wrr_rem_c;
    logic       guest_smc_block_c;
    logic       guest_vmexit_pause_c;
    logic       host_req_c;
    logic       guest_req_c;
    logic       same_domain_c;
    logic       domain_alias_blk_c;
    logic       vmexit_prio_c;
    logic       vmexit_preempt_c;
    logic       ext_pri_is_guest_c;
    logic       base_pri_is_guest_c;
    logic       pri_is_guest_c;

    assign eff_max_wait_c       = (max_wait_i == 4'd0) ? 4'd4 : max_wait_i;
    assign eff_host_w_c         = (host_weight_i == 4'd0) ? 4'd1
                                : ((host_weight_i > eff_max_wait_c) ? eff_max_wait_c : host_weight_i);
    assign eff_guest_w_c        = (guest_weight_i == 4'd0) ? 4'd1
                                : ((guest_weight_i > eff_max_wait_c) ? eff_max_wait_c : guest_weight_i);
    // ARCH-P1-03: Initialize first QOS_WEIGHTED quota dynamically from eff_host_w_c (not hardcoded 1!)
    assign cur_wrr_rem_c        = wrr_init_q ? (wrr_owner_q ? eff_guest_w_c : eff_host_w_c) : wrr_rem_q;

    // Block stale Guest UOC hits while cross-hart SMC invalidation is pending!
    assign guest_smc_block_c    = guest_from_uoc_i && smc_inv_any_c;
    assign guest_vmexit_pause_c = vmexit_quiesce_guest_i && host_vmexit_urgent_i;

    assign host_req_c           = host_valid_i && (host_mask_cnt_c != '0);
    assign guest_req_c          = guest_valid_i && (guest_mask_cnt_c != '0) &&
                                  !guest_smc_block_c && !guest_vmexit_pause_c;

    assign same_domain_c        = (host_hart_id_i == guest_hart_id_i) &&
                                  (host_vmid_i    == guest_vmid_i) &&
                                  (host_asid_i    == guest_asid_i);
    assign domain_alias_blk_c   = enforce_domain_sep_i && host_req_c && guest_req_c && same_domain_c;
    assign domain_alias_blocked_o = domain_alias_blk_c;

    assign vmexit_prio_c        = (qos_mode_i == QOS_HOST_PRIO) && host_vmexit_urgent_i;
    assign vmexit_preempt_c     = vmexit_prio_c && host_req_c;
    assign ext_pri_is_guest_c   = (ext_pri_tid_i == guest_tid_i) && !(ext_pri_tid_i == host_tid_i);

    // Pure state/policy priority (ZERO combinational dependence on host_valid_i or guest_valid_i!)
    always_comb begin : comb_base_qos_pri
        if (vmexit_prio_c) begin
            // Literal 0-cycle VM-Exit readiness: Host preempts immediately
            base_pri_is_guest_c = 1'b0;
        end else if (ext_rt_override_i) begin
            // Wave 22-C: Literal 0-cycle RT thread borrow override from mosaic_smt_shared_ctrl
            base_pri_is_guest_c = ext_pri_is_guest_c;
        end else if (!MUT_STARVE_GUEST && (guest_wait_q >= eff_max_wait_c)) begin
            // Bounded fairness guarantee: Guest never starves
            base_pri_is_guest_c = 1'b1;
        end else if (host_wait_q >= eff_max_wait_c) begin
            // Bounded fairness guarantee: Host never starves
            base_pri_is_guest_c = 1'b0;
        end else if (ext_pri_en_i) begin
            // Wave 22-C: ICOUNT / shared-core SMT priority steering (under bounded fairness guard)
            base_pri_is_guest_c = ext_pri_is_guest_c;
        end else begin
            case (qos_mode_i)
                QOS_RR:        base_pri_is_guest_c = rr_prio_q;
                QOS_HOST_PRIO: base_pri_is_guest_c = 1'b0;
                QOS_WEIGHTED:  base_pri_is_guest_c = wrr_owner_q;
                QOS_PRESSURE:  base_pri_is_guest_c = (guest_occ_i < host_occ_i) ? 1'b1
                                                   : ((host_occ_i < guest_occ_i) ? 1'b0 : rr_prio_q);
                default:       base_pri_is_guest_c = rr_prio_q;
            endcase
        end
    end

    always_comb begin : comb_qos_pri
        if (!host_req_c && guest_req_c) begin
            pri_is_guest_c = 1'b1;
        end else if (host_req_c && !guest_req_c) begin
            pri_is_guest_c = 1'b0;
        end else begin
            pri_is_guest_c = base_pri_is_guest_c;
        end
    end

    // =========================================================================
    // 4. Simultaneous Co-Issue Arbitration & Strict Per-Lane Domain Tagging
    // =========================================================================
    logic [CNT_W:0] sum_lanes_c;
    logic           shared_coissue_fit_c;
    logic           host_sh_coissue_c;
    logic           guest_sh_coissue_c;
    logic           sh_grant_host_c;
    logic           sh_grant_guest_c;
    logic           db_h0_valid_c;
    logic           db_h1_valid_c;
    logic           db_grant_host_c;
    logic           db_grant_guest_c;
    logic           grant_host_c;
    logic           grant_guest_c;
    logic           contested_single_c;

    assign sum_lanes_c          = {1'b0, host_cnt_c} + {1'b0, guest_cnt_c};
    assign shared_coissue_fit_c = coexec_en_i && host_req_c && guest_req_c &&
                                  !domain_alias_blk_c && !vmexit_preempt_c &&
                                  (sum_lanes_c <= (CNT_W + 1)'(OUT_W));

    // ARCH-P1-03: Acyclic co-issue fit predicates for ready_o (ZERO dependence on own valid_i!)
    assign host_sh_coissue_c    = coexec_en_i && !(enforce_domain_sep_i && same_domain_c) &&
                                  !vmexit_prio_c &&
                                  (({1'b0, host_mask_cnt_c} + {1'b0, guest_cnt_c}) <= (CNT_W + 1)'(OUT_W));
    assign guest_sh_coissue_c   = coexec_en_i && !(enforce_domain_sep_i && same_domain_c) &&
                                  !vmexit_prio_c &&
                                  (({1'b0, host_cnt_c} + {1'b0, guest_mask_cnt_c}) <= (CNT_W + 1)'(OUT_W));

    // Shared-backend grants (dual_backend_en_i == 0)
    assign sh_grant_host_c      = out_ready_i && host_req_c &&
                                  (!pri_is_guest_c || shared_coissue_fit_c);
    assign sh_grant_guest_c     = out_ready_i && guest_req_c &&
                                  (pri_is_guest_c || shared_coissue_fit_c);

    // Dual-backend SMT simultaneous grants (dual_backend_en_i == 1)
    assign db_h0_valid_c        = host_req_c &&
                                  (!domain_alias_blk_c || !pri_is_guest_c) &&
                                  (coexec_en_i || !pri_is_guest_c || !guest_req_c);
    assign db_h1_valid_c        = guest_req_c &&
                                  (!domain_alias_blk_c || pri_is_guest_c) &&
                                  (coexec_en_i || pri_is_guest_c || !host_req_c);
    assign db_grant_host_c      = db_h0_valid_c && h0_issue_ready_i;
    assign db_grant_guest_c     = db_h1_valid_c && h1_issue_ready_i;

    assign grant_host_c         = dual_backend_en_i ? db_grant_host_c  : sh_grant_host_c;
    assign grant_guest_c        = dual_backend_en_i ? db_grant_guest_c : sh_grant_guest_c;
    assign contested_single_c   = host_req_c && guest_req_c && (grant_host_c ^ grant_guest_c);

    // ARCH-P1-03: Acyclic non-blocking ready signals:
    //   - host_ready_o NEVER depends combinationally on host_valid_i!
    //   - guest_ready_o NEVER depends combinationally on guest_valid_i!
    //   - Host NEVER stalled by cross-hart SMC FIFO!
    assign host_ready_o         = dual_backend_en_i
                                  ? (h0_issue_ready_i &&
                                     (!(enforce_domain_sep_i && guest_req_c && same_domain_c) || !base_pri_is_guest_c) &&
                                     (coexec_en_i || !base_pri_is_guest_c || !guest_req_c))
                                  : (out_ready_i && (!guest_req_c || !base_pri_is_guest_c || host_sh_coissue_c));
    assign guest_ready_o        = !guest_smc_block_c && !guest_vmexit_pause_c &&
                                  (dual_backend_en_i
                                   ? (h1_issue_ready_i &&
                                      (!(enforce_domain_sep_i && host_req_c && same_domain_c) || base_pri_is_guest_c) &&
                                      (coexec_en_i || base_pri_is_guest_c || !host_req_c))
                                   : (out_ready_i && (!host_req_c || base_pri_is_guest_c || guest_sh_coissue_c)));

    assign grant_host_o         = grant_host_c;
    assign grant_guest_o        = grant_guest_c;
    assign coissue_same_cyc_o   = grant_host_c && grant_guest_c;

    // Dual-backend outputs (strictly domain-tagged per hart!)
    assign h0_issue_valid_o     = dual_backend_en_i && db_h0_valid_c;
    assign h0_issue_mask_o      = h0_issue_valid_o ? host_lane_mask_i : '0;
    assign h0_issue_pc_o        = h0_issue_valid_o ? host_pc_i        : '0;
    assign h0_issue_payload_o   = h0_issue_valid_o ? host_payload_i   : '0;
    assign h0_issue_fe_src_o    = 1'b0;
    assign h0_issue_hart_id_o   = host_hart_id_i;
    assign h0_issue_vmid_o      = host_vmid_i;
    assign h0_issue_asid_o      = host_asid_i;
    assign h0_issue_tid_o       = host_tid_i;
    assign h0_issue_mode_key_o  = host_mode_key_i;

    assign h1_issue_valid_o     = dual_backend_en_i && db_h1_valid_c;
    assign h1_issue_mask_o      = h1_issue_valid_o ? guest_lane_mask_i : '0;
    assign h1_issue_pc_o        = h1_issue_valid_o ? guest_pc_i        : '0;
    assign h1_issue_payload_o   = h1_issue_valid_o ? guest_payload_i   : '0;
    assign h1_issue_fe_src_o    = 1'b1;
    assign h1_issue_hart_id_o   = MUT_ALIAS_DOMAIN ? host_hart_id_i : guest_hart_id_i;
    assign h1_issue_vmid_o      = MUT_ALIAS_DOMAIN ? host_vmid_i    : guest_vmid_i;
    assign h1_issue_asid_o      = guest_asid_i;
    assign h1_issue_tid_o       = MUT_ALIAS_DOMAIN ? host_tid_i      : guest_tid_i;
    assign h1_issue_mode_key_o  = MUT_ALIAS_DOMAIN ? host_mode_key_i : guest_mode_key_i;

    // Unified shared-backend lane packer with strict per-lane `{fe_src, hart_id, vmid, asid, tid, mode_key}`
    always_comb begin : comb_shared_pack
        logic              take_h_v;
        logic              take_g_v;
        logic [CNT_W-1:0]  pri_cnt_v;
        logic [CNT_W-1:0]  sec_idx_v;

        out_valid_o         = 1'b0;
        out_lane_valid_o    = '0;
        out_lane_pc_o       = '0;
        out_lane_payload_o  = '0;
        out_lane_fe_src_o   = '0;
        out_lane_hart_id_o  = '0;
        out_lane_vmid_o     = '0;
        out_lane_asid_o     = '0;
        out_lane_tid_o      = '0;
        out_lane_mode_key_o = '0;

        take_h_v           = !dual_backend_en_i && host_req_c && (!pri_is_guest_c || shared_coissue_fit_c);
        take_g_v           = !dual_backend_en_i && guest_req_c && (pri_is_guest_c || shared_coissue_fit_c);
        pri_cnt_v          = pri_is_guest_c ? guest_cnt_c : host_cnt_c;
        sec_idx_v          = '0;

        if (take_h_v || take_g_v) begin
            out_valid_o = 1'b1;
            for (int unsigned j = 0; j < OUT_W; j = j + 1) begin
                if (!pri_is_guest_c) begin
                    // Host is primary in slots [0 .. host_cnt_c-1]; Guest packs into [host_cnt_c ..]
                    if (take_h_v && (CNT_W'(j) < host_cnt_c) && (j < HOST_W)) begin
                        out_lane_valid_o[j]                          = h_pk_v_c[j];
                        out_lane_pc_o[j*64 +: 64]                    = h_pk_pc_c[j*64 +: 64];
                        out_lane_payload_o[j*PAYLOAD_W +: PAYLOAD_W] = h_pk_pay_c[j*PAYLOAD_W +: PAYLOAD_W];
                        out_lane_fe_src_o[j]                         = 1'b0;
                        out_lane_hart_id_o[j*HART_W +: HART_W]       = host_hart_id_i;
                        out_lane_vmid_o[j*VMID_W +: VMID_W]          = host_vmid_i;
                        out_lane_asid_o[j*ASID_W +: ASID_W]          = host_asid_i;
                        out_lane_tid_o[j]                            = host_tid_i;
                        out_lane_mode_key_o[j*8 +: 8]                = host_mode_key_i;
                    end else if (take_g_v && (CNT_W'(j) >= pri_cnt_v)) begin
                        sec_idx_v = CNT_W'(j) - pri_cnt_v;
                        if (sec_idx_v < guest_cnt_c) begin
                            for (int unsigned g = 0; g < GUEST_W; g = g + 1) begin
                                if (sec_idx_v == CNT_W'(g)) begin
                                    out_lane_valid_o[j]                          = g_pk_v_c[g];
                                    out_lane_pc_o[j*64 +: 64]                    = g_pk_pc_c[g*64 +: 64];
                                    out_lane_payload_o[j*PAYLOAD_W +: PAYLOAD_W] = g_pk_pay_c[g*PAYLOAD_W +: PAYLOAD_W];
                                    out_lane_fe_src_o[j]                         = 1'b1;
                                    out_lane_hart_id_o[j*HART_W +: HART_W]       = MUT_ALIAS_DOMAIN ? host_hart_id_i : guest_hart_id_i;
                                    out_lane_vmid_o[j*VMID_W +: VMID_W]          = MUT_ALIAS_DOMAIN ? host_vmid_i    : guest_vmid_i;
                                    out_lane_asid_o[j*ASID_W +: ASID_W]          = guest_asid_i;
                                    out_lane_tid_o[j]                            = MUT_ALIAS_DOMAIN ? host_tid_i      : guest_tid_i;
                                    out_lane_mode_key_o[j*8 +: 8]                = MUT_ALIAS_DOMAIN ? host_mode_key_i : guest_mode_key_i;
                                end
                            end
                        end
                    end
                end else begin
                    // Guest is primary in slots [0 .. guest_cnt_c-1]; Host packs into [guest_cnt_c ..]
                    if (take_g_v && (CNT_W'(j) < guest_cnt_c) && (j < GUEST_W)) begin
                        out_lane_valid_o[j]                          = g_pk_v_c[j];
                        out_lane_pc_o[j*64 +: 64]                    = g_pk_pc_c[j*64 +: 64];
                        out_lane_payload_o[j*PAYLOAD_W +: PAYLOAD_W] = g_pk_pay_c[j*PAYLOAD_W +: PAYLOAD_W];
                        out_lane_fe_src_o[j]                         = 1'b1;
                        out_lane_hart_id_o[j*HART_W +: HART_W]       = MUT_ALIAS_DOMAIN ? host_hart_id_i : guest_hart_id_i;
                        out_lane_vmid_o[j*VMID_W +: VMID_W]          = MUT_ALIAS_DOMAIN ? host_vmid_i    : guest_vmid_i;
                        out_lane_asid_o[j*ASID_W +: ASID_W]          = guest_asid_i;
                        out_lane_tid_o[j]                            = MUT_ALIAS_DOMAIN ? host_tid_i      : guest_tid_i;
                        out_lane_mode_key_o[j*8 +: 8]                = MUT_ALIAS_DOMAIN ? host_mode_key_i : guest_mode_key_i;
                    end else if (take_h_v && (CNT_W'(j) >= pri_cnt_v)) begin
                        sec_idx_v = CNT_W'(j) - pri_cnt_v;
                        if (sec_idx_v < host_cnt_c) begin
                            for (int unsigned h = 0; h < HOST_W; h = h + 1) begin
                                if (sec_idx_v == CNT_W'(h)) begin
                                    out_lane_valid_o[j]                          = h_pk_v_c[h];
                                    out_lane_pc_o[j*64 +: 64]                    = h_pk_pc_c[h*64 +: 64];
                                    out_lane_payload_o[j*PAYLOAD_W +: PAYLOAD_W] = h_pk_pay_c[h*PAYLOAD_W +: PAYLOAD_W];
                                    out_lane_fe_src_o[j]                         = 1'b0;
                                    out_lane_hart_id_o[j*HART_W +: HART_W]       = host_hart_id_i;
                                    out_lane_vmid_o[j*VMID_W +: VMID_W]          = host_vmid_i;
                                    out_lane_asid_o[j*ASID_W +: ASID_W]          = host_asid_i;
                                    out_lane_tid_o[j]                            = host_tid_i;
                                    out_lane_mode_key_o[j*8 +: 8]                = host_mode_key_i;
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    // =========================================================================
    // 5. Fairness State Machine & Telemetry Counters
    // =========================================================================
    logic [31:0] host_grant_ctr_q;
    logic [31:0] guest_grant_ctr_q;
    logic [31:0] coissue_ctr_q;
    logic [31:0] smc_inv_ctr_q;
    logic [31:0] vmexit_preempt_ctr_q;

    assign o_host_wait_o          = host_wait_q;
    assign o_guest_wait_o         = guest_wait_q;
    assign o_host_grant_ctr_o     = host_grant_ctr_q;
    assign o_guest_grant_ctr_o    = guest_grant_ctr_q;
    assign o_coissue_ctr_o        = coissue_ctr_q;
    assign o_smc_inv_ctr_o        = smc_inv_ctr_q;
    assign o_vmexit_preempt_ctr_o = vmexit_preempt_ctr_q;

    always_ff @(posedge clk_i) begin : ff_qos_and_ctr
        if (!rst_n_i) begin
            rr_prio_q            <= 1'b0;
            wrr_owner_q          <= 1'b0;
            wrr_rem_q            <= 4'd1;
            wrr_init_q           <= 1'b1;
            host_wait_q          <= 4'd0;
            guest_wait_q         <= 4'd0;
            host_grant_ctr_q     <= 32'd0;
            guest_grant_ctr_q    <= 32'd0;
            coissue_ctr_q        <= 32'd0;
            smc_inv_ctr_q        <= 32'd0;
            vmexit_preempt_ctr_q <= 32'd0;
        end else begin
            // Round-robin & weighted credit updates on contested single-winner grants
            if (contested_single_c) begin
                rr_prio_q <= ~grant_guest_c;
                if (qos_mode_i == QOS_WEIGHTED) begin
                    wrr_init_q <= 1'b0;
                    if (wrr_owner_q == grant_guest_c) begin
                        if (cur_wrr_rem_c <= 4'd1) begin
                            wrr_owner_q <= ~wrr_owner_q;
                            wrr_rem_q   <= wrr_owner_q ? eff_host_w_c : eff_guest_w_c;
                        end else begin
                            wrr_rem_q <= cur_wrr_rem_c - 4'd1;
                        end
                    end else begin
                        // Anti-starvation override flipped winner: sync WRR ownership cleanly
                        wrr_owner_q <= ~grant_guest_c;
                        wrr_rem_q   <= grant_guest_c ? eff_host_w_c : eff_guest_w_c;
                    end
                end
            end else if (qos_mode_i != QOS_WEIGHTED) begin
                wrr_owner_q <= 1'b0;
                wrr_rem_q   <= eff_host_w_c;
                wrr_init_q  <= 1'b1;
            end

            // Bounded starvation wait trackers (advance only when own backend is ready & peer won)
            if (!host_req_c || grant_host_c) begin
                host_wait_q <= 4'd0;
            end else if (grant_guest_c && (dual_backend_en_i ? h0_issue_ready_i : out_ready_i)) begin
                host_wait_q <= (host_wait_q == 4'hF) ? 4'hF : (host_wait_q + 4'd1);
            end

            if (!guest_req_c || grant_guest_c) begin
                guest_wait_q <= 4'd0;
            end else if (grant_host_c && (dual_backend_en_i ? h1_issue_ready_i : out_ready_i)) begin
                guest_wait_q <= (guest_wait_q == 4'hF) ? 4'hF : (guest_wait_q + 4'd1);
            end

            // Performance & Coherency Telemetry
            if (grant_host_c)                  host_grant_ctr_q     <= host_grant_ctr_q + 32'd1;
            if (grant_guest_c)                 guest_grant_ctr_q    <= guest_grant_ctr_q + 32'd1;
            if (grant_host_c && grant_guest_c) coissue_ctr_q        <= coissue_ctr_q + 32'd1;
            if (smc_inv_any_c && guest_uoc_inv_ready_i) smc_inv_ctr_q <= smc_inv_ctr_q + 32'd1;
            if (vmexit_preempt_c && grant_host_c) vmexit_preempt_ctr_q <= vmexit_preempt_ctr_q + 32'd1;
        end
    end

endmodule
