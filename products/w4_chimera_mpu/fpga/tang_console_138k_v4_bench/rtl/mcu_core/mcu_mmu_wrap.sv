// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_mmu_wrap.sv -- W1.5 (Lake Wingra) v5.5 Micro-MMU + 8-Entry PMP Wrapper.
//
// Instantiates unmodified canonical `rtl/core/mosaic_tlb.sv` (wrapping
// `mosaic_ptw2` -> `mosaic_ptw`, single-stage Sv39/Svade/Svpbmt/Svnapot) and
// unmodified canonical `rtl/core/mosaic_pmp.sv` (8 entries, 4B grain).
//
// Key Architectural Guarantees:
//   1. Zero-Jitter Real-Time Bypass: When `!MMU_EN`, OR when `satp.MODE == 0`
//      (Bare) or effective privilege == M (2'b11), bypasses `mosaic_tlb`
//      combinationally in 0 cycles (`pa = va`, `pbmt = 2'b00`, `bare = 1'b1`).
//   2. 4-Entry Micro-ITLB + 4-Entry Fully-Associative Micro-DTLB: Serves
//      hot Sv39 instruction & data pages in 0 extra translation cycles with
//      live 4B-grain canonical `mosaic_pmp` enforcement (plus 4 KiB page
//      uniformity flag `i_pmp_uni_o` for safe S/U-mode Pipe-1 dual-issue);
//      strictly flushed on `sfence_valid_i`, `satp_write_i`, privilege/PPN/
//      mode change, or `pmp_csr_we_i`.
//   3. Strict PTW Coherency: Implicit 64-bit PTE reads wait for `stb_empty_i`
//      (Posted STB completely drained) and pass S-mode PMP read authorization
//      before issuing on the shared D-side/PTW AXI4 read channel.
//   4. 64-bit Hardware PMU Counters & Formal Observation Hooks.
//
// Strictly ISA-Agnostic (`R01 == 0`), 0 latches, Verilator `-Wall` clean.
// ============================================================================

`ifndef MCU_MMU_WRAP_SV_
`define MCU_MMU_WRAP_SV_

`default_nettype none

module mcu_mmu_wrap #(
    parameter bit          MMU_EN   = 1'b1,
    parameter bit          PMP_EN   = 1'b1,
    parameter int unsigned TLB_SETS = 8,
    parameter int unsigned TLB_WAYS = 2
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // Architectural Privilege & Address-Translation CSR Context
    input  logic [1:0]  priv_i,           // Current hart privilege (0=U, 1=S, 3=M)
    input  logic [1:0]  d_priv_i,         // Effective D-side privilege (MPRV ? MPP : priv)
    input  logic [3:0]  satp_mode_i,      // satp[63:60]: 0=Bare, 8=Sv39
    input  logic [43:0] satp_ppn_i,       // satp[43:0]
    input  logic [15:0] satp_asid_i,      // satp[59:44]
    input  logic        sum_i,            // mstatus.SUM
    input  logic        mxr_i,            // mstatus.MXR
    input  logic        pbmte_i,          // menvcfg.PBMTE (bit 62)

    // TLB / Micro-ITLB Invalidation Pulses
    input  logic        sfence_valid_i,
    input  logic [63:0] sfence_va_i,
    input  logic        sfence_has_va_i,
    input  logic [15:0] sfence_asid_i,
    input  logic        sfence_has_asid_i,
    input  logic        satp_write_i,

    // M-Mode PMP CSR Access Port (pmpcfg0 = 0x3A0, pmpaddr0..7 = 0x3B0..0x3B7)
    input  logic [11:0] pmp_csr_addr_i,
    input  logic        pmp_csr_we_i,
    input  logic [63:0] pmp_csr_wdata_i,
    output logic [63:0] pmp_csr_rdata_o,
    output logic        pmp_any_locked_o,

    // Posted Store-Buffer Empty Gate (PTW waits for STB drain before PTE reads)
    input  logic        stb_empty_i,

    // I-Side Translation & PMP Port (0-cycle Bare/M bypass + 0-cycle micro-ITLB hit)
    input  logic [63:0] i_va_i,
    input  logic [3:0]  i_bytes_i,
    input  logic        i_req_valid_i,
    input  logic        i_cancel_i,
    input  logic        i_uitlb_hit_inc_i,
    output logic        i_hit_o,
    output logic [63:0] i_pa_o,
    output logic [1:0]  i_pbmt_o,
    output logic        i_bare_o,
    output logic        i_pmp_ok_o,
    output logic        i_pmp_uni_o,
`ifdef GOWIN_FPGA_FIT
    output logic        i_pmp_gnt_o,
`endif
    output logic        i_rsp_valid_o,
    output logic [63:0] i_rsp_pa_o,
    output logic [1:0]  i_rsp_pbmt_o,
    output logic        i_rsp_fault_o,
    output logic [3:0]  i_rsp_cause_o,
    output logic [63:0] i_rsp_tval_o,

    // D-Side Translation & PMP Port (0-cycle Bare/M bypass + 4-entry uDTLB + canonical TLB/PTW)
    input  logic        d_req_valid_i,
    input  logic [63:0] d_va_i,
    input  logic [1:0]  d_kind_i,         // 0=LOAD, 1=STORE
    input  logic        d_is_amo_i,       // 1=AMO (requires both R and W in PMP)
    input  logic [3:0]  d_bytes_i,
    input  logic        d_cancel_i,
`ifdef GOWIN_FPGA_FIT
    input  logic        d_pmp_need_i        = 1'b0,
`endif
    input  logic        d_udtlb_hit_inc_i   = 1'b0,
    input  logic        d_udtlb_fault_inc_i = 1'b0,
    output logic        d_bare_o,
    output logic [63:0] d_bypass_pa_o,
    output logic        d_bypass_pmp_ok_o,
`ifdef GOWIN_FPGA_FIT
    output logic        d_pmp_gnt_o,
`endif
    output logic        d_udtlb_hit_o,
    output logic [63:0] d_udtlb_pa_o,
    output logic [1:0]  d_udtlb_pbmt_o,
    output logic        d_udtlb_pmp_ok_o,
    output logic        d_rsp_valid_o,
    output logic [63:0] d_rsp_pa_o,
    output logic [1:0]  d_rsp_pbmt_o,
    output logic        d_rsp_fault_o,
    output logic [3:0]  d_rsp_cause_o,
    output logic [63:0] d_rsp_tval_o,

    // PTW Physical 64-Bit Read Channel (shared with D-side AXI4 read arbiter, bypasses L1D/L0)
    output logic        ptw_rd_valid_o,
    input  logic        ptw_rd_ready_i,
    output logic [63:0] ptw_rd_addr_o,
    input  logic        ptw_rd_rsp_valid_i,
    input  logic [63:0] ptw_rd_rsp_data_i,
    input  logic        ptw_rd_rsp_err_i,

    // 64-Bit Hardware MMU/TLB PMU Counters
    input  logic        pmp_bare_fault_inc_i = 1'b0,
    output logic [63:0] mmu_pmu_hits_o,
    output logic [63:0] mmu_pmu_misses_o,
    output logic [63:0] mmu_pmu_walks_o,
    output logic [63:0] mmu_pmu_faults_o,

    // Clean Formal / Verification Observation Hooks
    output logic        obs_uitlb_valid_o,
    output logic [26:0] obs_uitlb_vpn_o,
    output logic [43:0] obs_uitlb_ppn_o,
    output logic [1:0]  obs_uitlb_pbmt_o,
    output logic [3:0]  obs_udtlb_valid_o,
    output logic [21:0] obs_udtlb_hit_meta_o, // {asid[15:0], g, d, perms[3:0]} of hitting uDTLB slot
    output logic        obs_tlb_busy_o,
    output logic [15:0] obs_tlb_gen_o
);

  localparam logic [1:0] PRIV_M        = 2'b11;
  localparam logic [1:0] PRIV_S        = 2'b01;
  localparam logic [3:0] SATP_MODE_BARE = 4'd0;
  localparam logic [3:0] SATP_MODE_SV39 = 4'd8;
  localparam logic [1:0] KIND_LOAD     = 2'd0;
  localparam logic [1:0] KIND_STORE    = 2'd1;
  localparam logic [1:0] KIND_FETCH    = 2'd2;

  generate
    if (!MMU_EN) begin : g_no_mmu
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_no_mmu_w = &{1'b0, clk_i, rst_i, priv_i, d_priv_i, satp_mode_i, satp_ppn_i,
                               satp_asid_i, sum_i, mxr_i, pbmte_i, sfence_valid_i, sfence_va_i,
                               sfence_has_va_i, sfence_asid_i, sfence_has_asid_i, satp_write_i,
                               pmp_csr_addr_i, pmp_csr_we_i, pmp_csr_wdata_i, stb_empty_i,
                               i_bytes_i, i_req_valid_i, i_cancel_i, i_uitlb_hit_inc_i,
`ifdef GOWIN_FPGA_FIT
                               d_req_valid_i, d_kind_i, d_is_amo_i, d_bytes_i, d_cancel_i, d_pmp_need_i,
`else
                               d_req_valid_i, d_kind_i, d_is_amo_i, d_bytes_i, d_cancel_i,
`endif
                               d_udtlb_hit_inc_i, d_udtlb_fault_inc_i,
                               ptw_rd_ready_i, ptw_rd_rsp_valid_i, ptw_rd_rsp_data_i, ptw_rd_rsp_err_i,
                               pmp_bare_fault_inc_i};
      /* verilator lint_on UNUSEDSIGNAL */
      assign pmp_csr_rdata_o   = 64'd0;
      assign pmp_any_locked_o  = 1'b0;

      assign i_hit_o           = 1'b1;
      assign i_pa_o            = i_va_i;
      assign i_pbmt_o          = 2'b00;
      assign i_bare_o          = 1'b1;
      assign i_pmp_ok_o        = 1'b1;
      assign i_pmp_uni_o       = 1'b1;
`ifdef GOWIN_FPGA_FIT
      assign i_pmp_gnt_o       = 1'b1;
`endif
      assign i_rsp_valid_o     = 1'b0;
      assign i_rsp_pa_o        = 64'd0;
      assign i_rsp_pbmt_o      = 2'b00;
      assign i_rsp_fault_o     = 1'b0;
      assign i_rsp_cause_o     = 4'd0;
      assign i_rsp_tval_o      = 64'd0;

      assign d_bare_o          = 1'b1;
      assign d_bypass_pa_o     = d_va_i;
      assign d_bypass_pmp_ok_o = 1'b1;
`ifdef GOWIN_FPGA_FIT
      assign d_pmp_gnt_o       = 1'b1;
`endif
      assign d_udtlb_hit_o     = 1'b0;
      assign d_udtlb_pa_o      = 64'd0;
      assign d_udtlb_pbmt_o    = 2'b00;
      assign d_udtlb_pmp_ok_o  = 1'b1;
      assign d_rsp_valid_o     = 1'b0;
      assign d_rsp_pa_o        = 64'd0;
      assign d_rsp_pbmt_o      = 2'b00;
      assign d_rsp_fault_o     = 1'b0;
      assign d_rsp_cause_o     = 4'd0;
      assign d_rsp_tval_o      = 64'd0;

      assign ptw_rd_valid_o    = 1'b0;
      assign ptw_rd_addr_o     = 64'd0;

      assign mmu_pmu_hits_o    = 64'd0;
      assign mmu_pmu_misses_o  = 64'd0;
      assign mmu_pmu_walks_o   = 64'd0;
      assign mmu_pmu_faults_o  = 64'd0;

      assign obs_uitlb_valid_o = 1'b0;
      assign obs_uitlb_vpn_o   = 27'd0;
      assign obs_uitlb_ppn_o   = 44'd0;
      assign obs_uitlb_pbmt_o  = 2'b00;
      assign obs_udtlb_valid_o    = 4'd0;
      assign obs_udtlb_hit_meta_o = 22'd0;
      assign obs_tlb_busy_o       = 1'b0;
      assign obs_tlb_gen_o     = 16'd0;
    end else begin : g_mmu
      // =====================================================================
      // 1. Bare / M-Mode Zero-Cycle Bypass Predicates & 4-Entry Micro-ITLB
      // =====================================================================
      wire i_bare_c = (satp_mode_i == SATP_MODE_BARE) || (priv_i == PRIV_M);
      wire d_bare_c = (satp_mode_i == SATP_MODE_BARE) || (d_priv_i == PRIV_M);

`ifdef GOWIN_FPGA_FIT
      // GW5AST-138B FPGA-Fit: 1-Entry Micro-ITLB + 2-Entry Micro-DTLB (-1.8k Logic)
      logic        uitlb_valid_q;
      logic [26:0] uitlb_vpn_q;
      logic [43:0] uitlb_ppn_q;
      logic [1:0]  uitlb_pbmt_q;
      logic [1:0]  uitlb_priv_q;
      logic [15:0] uitlb_asid_q;
`else
      logic [3:0]  uitlb_valid_q;
      logic [26:0] uitlb_vpn_q  [0:3];
      logic [43:0] uitlb_ppn_q  [0:3];
      logic [1:0]  uitlb_pbmt_q [0:3];
      logic [1:0]  uitlb_priv_q [0:3];
      logic [15:0] uitlb_asid_q [0:3];
      logic [1:0]  uitlb_rr_q;
`endif

      logic [1:0]  priv_prev_q;
      logic [3:0]  satp_mode_prev_q;
      logic [43:0] satp_ppn_prev_q;
      logic [15:0] satp_asid_prev_q;

      wire i_va_canon_c   = (i_va_i[63:39] == {25{i_va_i[38]}});
      wire uitlb_flush_c  = sfence_valid_i || satp_write_i || pmp_csr_we_i ||
                            (satp_mode_i != SATP_MODE_SV39) ||
                            (priv_i != priv_prev_q) ||
                            (satp_mode_i != satp_mode_prev_q) ||
                            (satp_ppn_i  != satp_ppn_prev_q)  ||
                            (satp_asid_i != satp_asid_prev_q);

      logic        uitlb_hit_c;
      logic [43:0] uitlb_hit_ppn_c;
      logic [1:0]  uitlb_hit_pbmt_c;

`ifdef GOWIN_FPGA_FIT
      always_comb begin : comb_uitlb_lookup
        uitlb_hit_c = !i_bare_c && !uitlb_flush_c && i_va_canon_c &&
                      uitlb_valid_q &&
                      (i_va_i[38:12] == uitlb_vpn_q) &&
                      (uitlb_priv_q  == priv_i) &&
                      (uitlb_asid_q  == satp_asid_i);
        uitlb_hit_ppn_c  = uitlb_ppn_q;
        uitlb_hit_pbmt_c = uitlb_pbmt_q;
      end
`else
      logic [3:0]  uitlb_hit_vec_c;
      always_comb begin : comb_uitlb_lookup
        for (int unsigned e = 0; e < 4; e = e + 1) begin
          uitlb_hit_vec_c[e] = !i_bare_c && !uitlb_flush_c && i_va_canon_c &&
                               uitlb_valid_q[e] &&
                               (i_va_i[38:12]   == uitlb_vpn_q[e]) &&
                               (uitlb_priv_q[e] == priv_i) &&
                               (uitlb_asid_q[e] == satp_asid_i);
        end
        uitlb_hit_c = |uitlb_hit_vec_c;
        if (uitlb_hit_vec_c[0]) begin
          uitlb_hit_ppn_c  = uitlb_ppn_q[0];
          uitlb_hit_pbmt_c = uitlb_pbmt_q[0];
        end else if (uitlb_hit_vec_c[1]) begin
          uitlb_hit_ppn_c  = uitlb_ppn_q[1];
          uitlb_hit_pbmt_c = uitlb_pbmt_q[1];
        end else if (uitlb_hit_vec_c[2]) begin
          uitlb_hit_ppn_c  = uitlb_ppn_q[2];
          uitlb_hit_pbmt_c = uitlb_pbmt_q[2];
        end else begin
          uitlb_hit_ppn_c  = uitlb_ppn_q[3];
          uitlb_hit_pbmt_c = uitlb_pbmt_q[3];
        end
      end
`endif

      assign i_bare_o     = i_bare_c;
      assign i_hit_o      = i_bare_c || uitlb_hit_c;
      assign i_pa_o       = i_bare_c ? i_va_i : {8'd0, uitlb_hit_ppn_c, i_va_i[11:0]};
      assign i_pbmt_o     = i_bare_c ? 2'b00  : uitlb_hit_pbmt_c;

      // =====================================================================
      // 1b. Fully-Associative Micro-DTLB (4-Entry default; 2-Entry under GOWIN_FPGA_FIT)
      //     Filled on non-faulting Sv39 D-side responses from `mosaic_tlb`;
      //     strictly flushed on `sfence_valid_i`, `satp_write_i`, `pmp_csr_we_i`,
      //     non-Sv39 mode, or `satp.PPN/MODE` change. Evaluated live against
      //     canonical VA, ASID/G, `mosaic_pkg::leaf_perm_ok`, `D` bit, `PBMTE`,
      //     and live 4B-grain canonical `mosaic_pmp`!
      // =====================================================================
`ifdef GOWIN_FPGA_FIT
      // GW5AST-138B FPGA-Fit: bypass Micro-DTLB (all Sv39 D-accesses hit canonical 4-entry 2-way `mosaic_tlb` + live `mosaic_pmp`!)
      wire         d_udtlb_tag_hit_c = 1'b0;
      wire [63:0]  d_udtlb_pa_c      = 64'd0;
      wire [1:0]   d_udtlb_pbmt_c    = 2'b00;
      wire [21:0]  d_udtlb_meta_c    = 22'd0;
      /* verilator lint_off UNUSEDSIGNAL */
      wire unused_udtlb_fit_w = &{1'b0, d_udtlb_hit_inc_i, d_udtlb_fault_inc_i,
                                  d_udtlb_tag_hit_c,
                                  d_udtlb_pa_c, d_udtlb_pbmt_c, d_udtlb_meta_c};
      /* verilator lint_on UNUSEDSIGNAL */
`else
      localparam int unsigned UDTLB_N = 4;
      logic [3:0]  udtlb_valid_q;
      logic [26:0] udtlb_vpn_q   [0:3];
      logic [43:0] udtlb_ppn_q   [0:3];
      logic [15:0] udtlb_asid_q  [0:3];
      logic [3:0]  udtlb_g_q;
      logic [3:0]  udtlb_perms_q [0:3];
      logic [3:0]  udtlb_d_q;
      logic [1:0]  udtlb_pbmt_q  [0:3];
      logic [1:0]  udtlb_rr_q;

      wire d_va_canon_c   = (d_va_i[63:39] == {25{d_va_i[38]}});
      wire d_kind_valid_c = (d_kind_i == KIND_LOAD) || (d_kind_i == KIND_STORE);
      wire udtlb_flush_c  = sfence_valid_i || satp_write_i || pmp_csr_we_i ||
                            (satp_mode_i != SATP_MODE_SV39) ||
                            (satp_mode_i != satp_mode_prev_q) ||
                            (satp_ppn_i  != satp_ppn_prev_q);

      logic [UDTLB_N-1:0] udtlb_hit_vec_c;
      logic        d_udtlb_tag_hit_c;
      logic [43:0] d_udtlb_ppn_c;
      logic [1:0]  d_udtlb_pbmt_c;
      logic [21:0] d_udtlb_meta_c;

      always_comb begin : comb_udtlb_lookup
        for (int unsigned e = 0; e < UDTLB_N; e = e + 1) begin
          logic asid_ok_v, ss_bad_v, perm_ok_v, d_ok_v, pbmt_ok_v;
          asid_ok_v = (udtlb_asid_q[e] == satp_asid_i) || udtlb_g_q[e];
          ss_bad_v  = (udtlb_perms_q[e][3:1] == 3'b010);
          perm_ok_v = mosaic_pkg::leaf_perm_ok(udtlb_perms_q[e], d_kind_i, d_kind_i,
                                               d_priv_i, sum_i, mxr_i) && !ss_bad_v;
          d_ok_v    = (d_kind_i != KIND_STORE) || udtlb_d_q[e];
          pbmt_ok_v = pbmte_i || (udtlb_pbmt_q[e] == 2'b00);
          udtlb_hit_vec_c[e] = !d_bare_c && !udtlb_flush_c && d_va_canon_c &&
                               d_kind_valid_c && !d_is_amo_i &&
                               udtlb_valid_q[e] && (d_va_i[38:12] == udtlb_vpn_q[e]) &&
                               asid_ok_v && perm_ok_v && d_ok_v && pbmt_ok_v;
        end

        d_udtlb_tag_hit_c = |udtlb_hit_vec_c;
        if (udtlb_hit_vec_c[0]) begin
          d_udtlb_ppn_c  = udtlb_ppn_q[0];
          d_udtlb_pbmt_c = udtlb_pbmt_q[0];
          d_udtlb_meta_c = {udtlb_asid_q[0], udtlb_g_q[0], udtlb_d_q[0], udtlb_perms_q[0]};
        end else if (udtlb_hit_vec_c[1]) begin
          d_udtlb_ppn_c  = udtlb_ppn_q[1];
          d_udtlb_pbmt_c = udtlb_pbmt_q[1];
          d_udtlb_meta_c = {udtlb_asid_q[1], udtlb_g_q[1], udtlb_d_q[1], udtlb_perms_q[1]};
        end else if (udtlb_hit_vec_c[2]) begin
          d_udtlb_ppn_c  = udtlb_ppn_q[2];
          d_udtlb_pbmt_c = udtlb_pbmt_q[2];
          d_udtlb_meta_c = {udtlb_asid_q[2], udtlb_g_q[2], udtlb_d_q[2], udtlb_perms_q[2]};
        end else begin
          d_udtlb_ppn_c  = udtlb_ppn_q[3];
          d_udtlb_pbmt_c = udtlb_pbmt_q[3];
          d_udtlb_meta_c = {udtlb_asid_q[3], udtlb_g_q[3], udtlb_d_q[3], udtlb_perms_q[3]};
        end
      end

      wire [63:0] d_udtlb_pa_c = {8'd0, d_udtlb_ppn_c, d_va_i[11:0]};
`endif

      assign d_bare_o      = d_bare_c;
      assign d_bypass_pa_o = d_va_i;

      // =====================================================================
      // 2. Shared Canonical `mosaic_tlb` Arbitration (D-Side Priority > I-Side)
      // =====================================================================
      typedef enum logic [1:0] {
        ARB_IDLE = 2'd0,
        ARB_D    = 2'd1,
        ARB_I    = 2'd2
      } arb_st_e;

      arb_st_e     arb_st_q;
      logic [63:0] arb_va_q;
      logic [1:0]  arb_kind_q;
      logic        arb_is_amo_q;
      logic [3:0]  arb_bytes_q;
      logic [1:0]  arb_priv_q;
      logic        arb_req_sent_q;

      // Canonical mosaic_tlb signals
      logic        tlb_req_valid_c;
      logic        tlb_req_ready_w;
      logic [63:0] tlb_va_c;
      logic [1:0]  tlb_kind_c;
      logic [1:0]  tlb_priv_c;
      logic        tlb_cancel_c;

      logic        tlb_rsp_valid_w;
      logic        tlb_rsp_ready_c;
      logic [63:0] tlb_rsp_pa_w;
      logic        tlb_rsp_fault_w;
      logic [3:0]  tlb_rsp_cause_w;
      logic [63:0] tlb_rsp_tval_w;
      logic [1:0]  tlb_rsp_pbmt_w;
      logic        tlb_rsp_bare_w;

      logic        pte_req_valid_w;
      logic        pte_req_ready_c;
      logic [63:0] pte_req_addr_w;
      logic        pte_rsp_valid_c;
      logic        pte_rsp_ready_w;
      logic [63:0] pte_rsp_rdata_c;
      logic        pte_rsp_fault_c;

      logic        tlb_o_busy_w;
      logic [15:0] tlb_o_gen_w;
      logic [31:0] tlb_hit_ctr_w, tlb_miss_ctr_w, tlb_walk_ctr_w;
      /* verilator lint_off UNUSEDSIGNAL */
      logic        pte_req_we_w;
      logic [63:0] pte_req_wdata_w;
      logic [7:0]  pte_req_wstrb_w;
      logic [3:0]  tlb_rsp_perms_w;
      logic [2:0]  tlb_rsp_attr_w;
      logic        tlb_rsp_guest_w;
      logic [63:0] tlb_rsp_htval_w, tlb_rsp_htinst_w;
      logic        tlb_o_hit_w, tlb_probe_hit_w, tlb_probe_perm_w, tlb_probe_a_w;
      logic [63:0] tlb_o_hit_pa_w, tlb_probe_pa_w;
      logic [1:0]  tlb_o_hit_pbmt_w, tlb_probe_pbmt_w;
      logic [31:0] tlb_perm_fault_ctr_w, tlb_install_ctr_w, tlb_evict_ctr_w, tlb_stale_ctr_w;
      logic [31:0] tlb_sfence_ctr_w, tlb_satp_flush_ctr_w, tlb_cancel_ctr_w;
      logic [31:0] tlb_leaf_ctr_w, tlb_fault_ctr_w, tlb_ad_fault_ctr_w, tlb_walk_cancel_ctr_w;
      /* verilator lint_on UNUSEDSIGNAL */

      // Opt-C: Zero-bubble direct `u_tlb` launch from ARB_IDLE (0 combinational loop since
      // `mosaic_tlb.xl_req_ready_o` depends strictly on registered `state_q == ST_IDLE`!).
      wire d_can_start_c  = (arb_st_q == ARB_IDLE) && d_req_valid_i && !d_bare_c && !d_cancel_i;
      wire i_can_start_c  = (arb_st_q == ARB_IDLE) && !d_can_start_c && i_req_valid_i && !i_bare_c && !uitlb_hit_c && !i_cancel_i;
      wire arb_direct_d_c = d_can_start_c && !sfence_valid_i && !satp_write_i;
      wire arb_direct_i_c = i_can_start_c && !sfence_valid_i && !satp_write_i;

      assign tlb_req_valid_c = arb_direct_d_c || arb_direct_i_c ||
                               ((arb_st_q == ARB_D) && !arb_req_sent_q && !d_cancel_i) ||
                               ((arb_st_q == ARB_I) && !arb_req_sent_q && !i_cancel_i);
      assign tlb_va_c        = arb_direct_d_c ? d_va_i    : (arb_direct_i_c ? i_va_i     : arb_va_q);
      assign tlb_kind_c      = arb_direct_d_c ? d_kind_i  : (arb_direct_i_c ? KIND_FETCH : arb_kind_q);
      assign tlb_priv_c      = arb_direct_d_c ? d_priv_i  : (arb_direct_i_c ? priv_i     : arb_priv_q);
      assign tlb_cancel_c    = ((arb_st_q == ARB_D) && d_cancel_i) ||
                               ((arb_st_q == ARB_I) && i_cancel_i);

      mosaic_tlb #(
          .ENABLE_PG16K  (1'b0),
          .PMP_IN_TLB_EN (1'b0),
          .TLB_SETS      (TLB_SETS),
          .TLB_WAYS      (TLB_WAYS)
      ) u_tlb (
          .clk                 (clk_i),
          .rst                 (rst_i),
          .xl_req_valid_i      (tlb_req_valid_c),
          .xl_req_ready_o      (tlb_req_ready_w),
          .xl_va_i             (tlb_va_c),
          .xl_kind_i           (tlb_kind_c),
          .xl_perm_kind_i      (2'b11),
          .xl_priv_i           (tlb_priv_c),
          .xl_satp_mode_i      (satp_mode_i),
          .xl_satp_ppn_i       (satp_ppn_i),
          .xl_satp_asid_i      (satp_asid_i),
          .xl_v_i              (1'b0),
          .xl_vsatp_mode_i     (4'd0),
          .xl_vsatp_ppn_i      (44'd0),
          .xl_hgatp_mode_i     (4'd0),
          .xl_hgatp_ppn_i      (44'd0),
          .xl_vs_sum_i         (1'b0),
          .xl_vs_mxr_i         (1'b0),
          .xl_sum_i            (sum_i),
          .xl_mxr_i            (mxr_i),
          .xl_pbmte_i          (pbmte_i),
          .xl_vs_pbmte_i       (1'b0),
          .xl_cancel_i         (tlb_cancel_c),
          .xl_rsp_valid_o      (tlb_rsp_valid_w),
          .xl_rsp_ready_i      (tlb_rsp_ready_c),
          .xl_pa_o             (tlb_rsp_pa_w),
          .xl_fault_o          (tlb_rsp_fault_w),
          .xl_cause_o          (tlb_rsp_cause_w),
          .xl_tval_o           (tlb_rsp_tval_w),
          .xl_perms_o          (tlb_rsp_perms_w),
          .xl_attr_o           (tlb_rsp_attr_w),
          .xl_pbmt_o           (tlb_rsp_pbmt_w),
          .xl_bare_o           (tlb_rsp_bare_w),
          .xl_guest_o          (tlb_rsp_guest_w),
          .xl_htval_o          (tlb_rsp_htval_w),
          .xl_htinst_o         (tlb_rsp_htinst_w),
          .sfence_valid_i      (sfence_valid_i),
          .sfence_va_i         (sfence_va_i),
          .sfence_has_va_i     (sfence_has_va_i),
          .sfence_asid_i       (sfence_asid_i),
          .sfence_has_asid_i   (sfence_has_asid_i),
          .satp_write_i        (satp_write_i && (satp_asid_i == satp_asid_prev_q)),
          .pte_req_valid_o     (pte_req_valid_w),
          .pte_req_ready_i     (pte_req_ready_c),
          .pte_req_we_o        (pte_req_we_w),
          .pte_req_addr_o      (pte_req_addr_w),
          .pte_req_wdata_o     (pte_req_wdata_w),
          .pte_req_wstrb_o     (pte_req_wstrb_w),
          .pte_rsp_valid_i     (pte_rsp_valid_c),
          .pte_rsp_ready_o     (pte_rsp_ready_w),
          .pte_rsp_rdata_i     (pte_rsp_rdata_c),
          .pte_rsp_fault_i     (pte_rsp_fault_c),
          .o_busy              (tlb_o_busy_w),
          .o_hit               (tlb_o_hit_w),
          .o_hit_pa            (tlb_o_hit_pa_w),
          .o_hit_pbmt          (tlb_o_hit_pbmt_w),
          .o_hit_ctr           (tlb_hit_ctr_w),
          .o_miss_ctr          (tlb_miss_ctr_w),
          .o_perm_fault_ctr    (tlb_perm_fault_ctr_w),
          .o_install_ctr       (tlb_install_ctr_w),
          .o_evict_ctr         (tlb_evict_ctr_w),
          .o_stale_ctr         (tlb_stale_ctr_w),
          .o_sfence_ctr        (tlb_sfence_ctr_w),
          .o_satp_flush_ctr    (tlb_satp_flush_ctr_w),
          .o_cancel_ctr        (tlb_cancel_ctr_w),
          .o_gen               (tlb_o_gen_w),
          .o_walk_ctr          (tlb_walk_ctr_w),
          .o_leaf_ctr          (tlb_leaf_ctr_w),
          .o_fault_ctr         (tlb_fault_ctr_w),
          .o_ad_fault_ctr      (tlb_ad_fault_ctr_w),
          .o_walk_cancel_ctr   (tlb_walk_cancel_ctr_w),
          .probe_valid_i       (1'b0),
          .probe_va_i          (64'd0),
          .probe_priv_i        (2'd0),
          .probe_satp_mode_i   (satp_mode_i),
          .probe_satp_asid_i   (satp_asid_i),
          .probe_sum_i         (sum_i),
          .probe_mxr_i         (mxr_i),
          .probe_pbmte_i       (pbmte_i),
          .probe_hit_o         (tlb_probe_hit_w),
          .probe_pa_o          (tlb_probe_pa_w),
          .probe_perm_ok_o     (tlb_probe_perm_w),
          .probe_a_ok_o        (tlb_probe_a_w),
          .probe_pbmt_o        (tlb_probe_pbmt_w)
      );

      // =====================================================================
      // 3. Optional Canonical `mosaic_pmp` (8 Entries, 4B Grain)
      //    Two synchronized instances (I-side + D/PTW-side) give 0-cycle
      //    contention-free PMP evaluation across sub-page NA4/TOR regions!
      // =====================================================================
      logic        pmp_i_allow_w;
      logic        pmp_i_uni_w;
      logic        pmp_d_allow_w;
      logic        pmp_pte_allow_c;
      logic        pmp_d_rsp_allow_c;
      logic        pmp_d_byp_allow_c;
      logic        pmp_i_rsp_allow_c;

      // PTW read tracking (waits for stb_empty_i + S-mode PMP before issuing AXI4 read)
      logic        ptw_bus_pend_q;
      logic        ptw_pmp_err_q;

      // D/PTW PMP query mux:
      //   1. Active PTW PTE read check (S-mode, R=1, 8 bytes)
      //   2. Completing Sv39 D-side translation (`tlb_rsp_valid_w && arb_st_q == ARB_D`)
      //   3. Live 4-entry uDTLB hit (`d_udtlb_pa_c`, 4B-grain live PMP enforcement!)
      //   4. Bare/M-mode combinational D-side query (`d_va_i`)
      //   Under GOWIN_FPGA_FIT, single shared canonical `u_pmp_d` also serves I-side
      //   (PTW > D-rsp > I-rsp > D-bare > I-fetch), saving ~4.5k LUTs with 0 security loss!
      wire         pmp_sel_ptw_c   = pte_req_valid_w && stb_empty_i && !ptw_bus_pend_q && !ptw_pmp_err_q;
      wire         pmp_sel_drsp_c  = !pmp_sel_ptw_c && (arb_st_q == ARB_D) && arb_req_sent_q && tlb_rsp_valid_w;
      wire         pmp_sel_irsp_c  = !pmp_sel_ptw_c && !pmp_sel_drsp_c && (arb_st_q == ARB_I) && arb_req_sent_q && tlb_rsp_valid_w;
`ifdef GOWIN_FPGA_FIT
      /* verilator lint_off UNUSEDSIGNAL */
      wire         pmp_sel_udtlb_c = 1'b0;
      /* verilator lint_on UNUSEDSIGNAL */
      wire         pmp_sel_dbyp_c  = !pmp_sel_ptw_c && !pmp_sel_drsp_c && !pmp_sel_irsp_c && d_pmp_need_i;
      wire         pmp_sel_ibyp_c  = !pmp_sel_ptw_c && !pmp_sel_drsp_c && !pmp_sel_irsp_c && !d_pmp_need_i;
      wire [63:0]  pmp_d_addr_c    = pmp_sel_ptw_c                    ? pte_req_addr_w
                                   : (pmp_sel_drsp_c || pmp_sel_irsp_c) ? tlb_rsp_pa_w
                                   : pmp_sel_dbyp_c                   ? d_va_i
                                                                      : i_pa_o;
      wire [3:0]   pmp_d_bytes_c   = pmp_sel_ptw_c                    ? 4'd8
                                   : (pmp_sel_drsp_c || pmp_sel_irsp_c) ? arb_bytes_q
                                   : pmp_sel_dbyp_c                   ? d_bytes_i
                                                                      : i_bytes_i;
      wire         pmp_d_r_c       = pmp_sel_ptw_c  ? 1'b1
                                   : pmp_sel_drsp_c ? ((arb_kind_q == KIND_LOAD) && !arb_is_amo_q)
                                   : pmp_sel_dbyp_c ? ((d_kind_i   == KIND_LOAD) && !d_is_amo_i)
                                                    : 1'b0;
      wire         pmp_d_w_c       = pmp_sel_ptw_c  ? 1'b0
                                   : pmp_sel_drsp_c ? ((arb_kind_q == KIND_STORE) || arb_is_amo_q)
                                   : pmp_sel_dbyp_c ? ((d_kind_i   == KIND_STORE) || d_is_amo_i)
                                                    : 1'b0;
      wire         pmp_d_x_c       = pmp_sel_irsp_c || pmp_sel_ibyp_c;
      wire [1:0]   pmp_d_priv_c    = pmp_sel_ptw_c                    ? PRIV_S
                                   : (pmp_sel_drsp_c || pmp_sel_irsp_c) ? arb_priv_q
                                   : pmp_sel_dbyp_c                   ? d_priv_i
                                                                      : priv_i;
      wire [63:0]  pmp_i_addr_c    = 64'd0;
      wire [3:0]   pmp_i_bytes_c   = 4'd4;
      wire [1:0]   pmp_i_priv_c    = 2'd0;
`else
      wire         pmp_sel_udtlb_c = !pmp_sel_ptw_c && !pmp_sel_drsp_c && d_udtlb_tag_hit_c;
      wire [63:0]  pmp_d_addr_c    = pmp_sel_ptw_c   ? pte_req_addr_w
                                   : pmp_sel_drsp_c  ? tlb_rsp_pa_w
                                   : pmp_sel_udtlb_c ? d_udtlb_pa_c
                                                     : d_va_i;
      wire [3:0]   pmp_d_bytes_c   = pmp_sel_ptw_c  ? 4'd8
                                   : pmp_sel_drsp_c ? arb_bytes_q
                                                    : d_bytes_i;
      wire         pmp_d_r_c       = pmp_sel_ptw_c  ? 1'b1
                                   : pmp_sel_drsp_c ? ((arb_kind_q == KIND_LOAD) && !arb_is_amo_q)
                                                    : ((d_kind_i   == KIND_LOAD) && !d_is_amo_i);
      wire         pmp_d_w_c       = pmp_sel_ptw_c  ? 1'b0
                                   : pmp_sel_drsp_c ? ((arb_kind_q == KIND_STORE) || arb_is_amo_q)
                                                    : ((d_kind_i   == KIND_STORE) || d_is_amo_i);
      wire         pmp_d_x_c       = 1'b0;
      wire [1:0]   pmp_d_priv_c    = pmp_sel_ptw_c  ? PRIV_S
                                   : pmp_sel_drsp_c ? arb_priv_q
                                                    : d_priv_i;
      // I-side PMP query mux: completing I-side Sv39 translation OR combinational I-side fetch PA
      wire [63:0]  pmp_i_addr_c    = pmp_sel_irsp_c ? tlb_rsp_pa_w : i_pa_o;
      wire [3:0]   pmp_i_bytes_c   = pmp_sel_irsp_c ? arb_bytes_q  : i_bytes_i;
      wire [1:0]   pmp_i_priv_c    = pmp_sel_irsp_c ? arb_priv_q   : priv_i;
`endif

      assign tlb_rsp_ready_c = 1'b1;

      if (PMP_EN) begin : g_pmp_on
        /* verilator lint_off UNUSEDSIGNAL */
        logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W-1:0]  pmp_cfg_w;
        logic        pmp_d_matched_w, pmp_d_locked_w, pmp_d_fa_w, pmp_d_fm_w, pmp_d_fl_w;
        logic        pmp_d_f2_w, pmp_d_l0_w, pmp_d_sc0_w, pmp_d_sc1_w;
        logic [31:0] pmp_d_qctr_w, pmp_d_dctr_w, pmp_d_lctr_w, pmp_d_fdctr_w;
        logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_ADDR_W-1:0] pmp_d_addr_obs_w;
`ifndef GOWIN_FPGA_FIT
        logic [63:0] pmp_i_csr_rd_w;
        logic        pmp_i_matched_w, pmp_i_locked_w, pmp_i_fa_w, pmp_i_fm_w, pmp_i_fl_w;
        logic        pmp_i_f2_w, pmp_i_l0_w, pmp_i_sc0_w, pmp_i_sc1_w;
        logic [31:0] pmp_i_qctr_w, pmp_i_dctr_w, pmp_i_lctr_w, pmp_i_fdctr_w;
        logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_CFG_W-1:0]  pmp_i_cfg_obs_w;
        logic [mosaic_cfg_pkg::MOSAIC_PMP_ENTRY_ADDR_W-1:0] pmp_i_addr_obs_w;
`endif
        /* verilator lint_on UNUSEDSIGNAL */

        mosaic_pmp u_pmp_d (
            .clk_i              (clk_i),
            .rst_i              (rst_i),
            .csr_addr_i         (pmp_csr_addr_i),
            .csr_rdata_o        (pmp_csr_rdata_o),
            .csr_we_i           (pmp_csr_we_i),
            .csr_wdata_i        (pmp_csr_wdata_i),
            .req_addr_i         (pmp_d_addr_c),
            .req_bytes_i        (pmp_d_bytes_c),
            .req_r_i            (pmp_d_r_c),
            .req_w_i            (pmp_d_w_c),
            .req_x_i            (pmp_d_x_c),
            .req_priv_i         (pmp_d_priv_c),
            .allow_o            (pmp_d_allow_w),
            .matched_o          (pmp_d_matched_w),
            .locked_o           (pmp_d_locked_w),
            .f_req_addr_i       (64'd0),
            .f_req_bytes_i      (4'd4),
            .f_req_priv_i       (2'd0),
            .f_allow_o          (pmp_d_fa_w),
            .f_matched_o        (pmp_d_fm_w),
            .f_locked_o         (pmp_d_fl_w),
            .f2_req_addr_i      (64'd0),
            .f2_req_bytes_i     (4'd4),
            .f2_allow_o         (pmp_d_f2_w),
            .l0_req_addr_i      (64'd0),
            .l0_req_bytes_i     (4'd4),
            .l0_req_priv_i      (2'd3),
            .l0_allow_o         (pmp_d_l0_w),
            .sc_req_addr0_i     (64'd0),
            .sc_req_bytes0_i    (4'd4),
            .sc_req_priv0_i     (2'd0),
            .sc_req_addr1_i     (64'd0),
            .sc_req_bytes1_i    (4'd4),
            .sc_req_priv1_i     (2'd0),
            .sc_allow0_o        (pmp_d_sc0_w),
            .sc_allow1_o        (pmp_d_sc1_w),
            .o_query_ctr        (pmp_d_qctr_w),
            .o_deny_ctr         (pmp_d_dctr_w),
            .o_locked_ctr       (pmp_d_lctr_w),
            .o_fetch_deny_ctr   (pmp_d_fdctr_w),
            .o_entry_cfg_o      (pmp_cfg_w),
            .o_entry_addr_o     (pmp_d_addr_obs_w)
        );

`ifdef GOWIN_FPGA_FIT
        /* verilator lint_off UNUSEDSIGNAL */
        wire unused_pmp_i_fit_w = &{1'b0, pmp_i_addr_c, pmp_i_bytes_c, pmp_i_priv_c};
        /* verilator lint_on UNUSEDSIGNAL */
        assign pmp_i_allow_w    = pmp_d_allow_w;
        assign pmp_i_uni_w      = 1'b0; // Pipe-1 dual-issue disabled under GOWIN_FPGA_FIT
        assign i_pmp_gnt_o      = pmp_sel_ibyp_c;
        assign d_pmp_gnt_o      = !pmp_sel_ptw_c && !pmp_sel_drsp_c && !pmp_sel_irsp_c;
`else
        mosaic_pmp u_pmp_i (
            .clk_i              (clk_i),
            .rst_i              (rst_i),
            .csr_addr_i         (pmp_csr_addr_i),
            .csr_rdata_o        (pmp_i_csr_rd_w),
            .csr_we_i           (pmp_csr_we_i),
            .csr_wdata_i        (pmp_csr_wdata_i),
            .req_addr_i         (pmp_i_addr_c),
            .req_bytes_i        (pmp_i_bytes_c),
            .req_r_i            (1'b0),
            .req_w_i            (1'b0),
            .req_x_i            (1'b1),
            .req_priv_i         (pmp_i_priv_c),
            .allow_o            (pmp_i_allow_w),
            .matched_o          (pmp_i_matched_w),
            .locked_o           (pmp_i_locked_w),
            .f_req_addr_i       (64'd0),
            .f_req_bytes_i      (4'd4),
            .f_req_priv_i       (2'd0),
            .f_allow_o          (pmp_i_fa_w),
            .f_matched_o        (pmp_i_fm_w),
            .f_locked_o         (pmp_i_fl_w),
            .f2_req_addr_i      (64'd0),
            .f2_req_bytes_i     (4'd4),
            .f2_allow_o         (pmp_i_f2_w),
            .l0_req_addr_i      (64'd0),
            .l0_req_bytes_i     (4'd4),
            .l0_req_priv_i      (2'd3),
            .l0_allow_o         (pmp_i_l0_w),
            .sc_req_addr0_i     (64'd0),
            .sc_req_bytes0_i    (4'd4),
            .sc_req_priv0_i     (2'd0),
            .sc_req_addr1_i     (64'd0),
            .sc_req_bytes1_i    (4'd4),
            .sc_req_priv1_i     (2'd0),
            .sc_allow0_o        (pmp_i_sc0_w),
            .sc_allow1_o        (pmp_i_sc1_w),
            .o_query_ctr        (pmp_i_qctr_w),
            .o_deny_ctr         (pmp_i_dctr_w),
            .o_locked_ctr       (pmp_i_lctr_w),
            .o_fetch_deny_ctr   (pmp_i_fdctr_w),
            .o_entry_cfg_o      (pmp_i_cfg_obs_w),
            .o_entry_addr_o     (pmp_i_addr_obs_w),
            .shared_mode_i      (1'b1)
        );

        assign pmp_i_uni_w      = pmp_i_fa_w;
`endif
        always_comb begin : comb_pmp_any_locked
          pmp_any_locked_o = 1'b0;
          for (int unsigned pi = 0; pi < mosaic_cfg_pkg::MOSAIC_PMP_ENTRIES; pi = pi + 1) begin
            pmp_any_locked_o = pmp_any_locked_o | pmp_cfg_w[pi*8 + 7];
          end
        end
      end else begin : g_pmp_off
        /* verilator lint_off UNUSEDSIGNAL */
        wire unused_pmp_off_w = &{1'b0, pmp_csr_addr_i, pmp_csr_wdata_i,
`ifdef GOWIN_FPGA_FIT
                                  d_pmp_need_i,
`endif
                                  pmp_d_addr_c, pmp_d_bytes_c, pmp_d_r_c, pmp_d_w_c, pmp_d_x_c, pmp_d_priv_c,
                                  pmp_i_addr_c, pmp_i_bytes_c, pmp_i_priv_c};
        /* verilator lint_on UNUSEDSIGNAL */
        assign pmp_csr_rdata_o  = 64'd0;
        assign pmp_any_locked_o = 1'b0;
        assign pmp_d_allow_w    = 1'b1;
        assign pmp_i_allow_w    = 1'b1;
        assign pmp_i_uni_w      = 1'b1;
`ifdef GOWIN_FPGA_FIT
        assign i_pmp_gnt_o      = 1'b1;
        assign d_pmp_gnt_o      = 1'b1;
`endif
      end

      assign pmp_pte_allow_c   = pmp_d_allow_w;
      assign pmp_d_rsp_allow_c = pmp_d_allow_w;
      assign pmp_d_byp_allow_c = pmp_d_allow_w;
      assign pmp_i_rsp_allow_c = pmp_i_allow_w;

      assign i_pmp_ok_o        = pmp_i_allow_w;
      assign i_pmp_uni_o       = pmp_i_uni_w && !pmp_sel_irsp_c;
      assign d_bypass_pmp_ok_o = pmp_d_byp_allow_c;
`ifdef GOWIN_FPGA_FIT
      assign d_udtlb_hit_o     = 1'b0;
      assign d_udtlb_pa_o      = 64'd0;
      assign d_udtlb_pbmt_o    = 2'b00;
      assign d_udtlb_pmp_ok_o  = 1'b1;
`else
      assign d_udtlb_hit_o     = pmp_sel_udtlb_c;
      assign d_udtlb_pa_o      = pmp_sel_udtlb_c ? d_udtlb_pa_c   : 64'd0;
      assign d_udtlb_pbmt_o    = pmp_sel_udtlb_c ? d_udtlb_pbmt_c : 2'b00;
      assign d_udtlb_pmp_ok_o  = pmp_d_allow_w;
`endif

      // =====================================================================
      // 4. PTW Read Bridge (Strictly Waits for `stb_empty_i` + PMP Check!)
      // =====================================================================
      wire pte_pmp_deny_c = pmp_sel_ptw_c && !pmp_pte_allow_c;
      wire pte_bus_go_c   = pmp_sel_ptw_c &&  pmp_pte_allow_c;

      assign ptw_rd_valid_o  = pte_bus_go_c;
      assign ptw_rd_addr_o   = pte_req_addr_w;
      assign pte_req_ready_c = pte_pmp_deny_c || (pte_bus_go_c && ptw_rd_ready_i);

      assign pte_rsp_valid_c = ptw_pmp_err_q || (ptw_bus_pend_q && ptw_rd_rsp_valid_i);
      assign pte_rsp_rdata_c = ptw_pmp_err_q ? 64'd0 : ptw_rd_rsp_data_i;
      assign pte_rsp_fault_c = ptw_pmp_err_q || ptw_rd_rsp_err_i;

      // =====================================================================
      // 5. Response Routing + 64-Bit MMU/TLB PMU Counters
      // =====================================================================
      wire i_tlb_done_c    = (arb_st_q == ARB_I) && arb_req_sent_q && tlb_rsp_valid_w && !i_cancel_i;
      wire d_tlb_done_c    = (arb_st_q == ARB_D) && arb_req_sent_q && tlb_rsp_valid_w && !d_cancel_i;
      wire i_pmp_deny_c    = i_tlb_done_c && !tlb_rsp_fault_w && !pmp_i_rsp_allow_c;
      wire d_pmp_deny_c    = d_tlb_done_c && !tlb_rsp_fault_w && !pmp_d_rsp_allow_c;

      assign i_rsp_valid_o = i_tlb_done_c;
      assign i_rsp_pa_o    = (tlb_rsp_fault_w || i_pmp_deny_c) ? 64'd0 : tlb_rsp_pa_w;
      assign i_rsp_pbmt_o  = (tlb_rsp_fault_w || i_pmp_deny_c) ? 2'b00 : tlb_rsp_pbmt_w;
      assign i_rsp_fault_o = tlb_rsp_fault_w || i_pmp_deny_c;
      assign i_rsp_cause_o = tlb_rsp_fault_w ? tlb_rsp_cause_w : 4'd1; // EXC_INSN_ACCESS on PMP deny
      assign i_rsp_tval_o  = tlb_rsp_fault_w ? tlb_rsp_tval_w  : arb_va_q;

      assign d_rsp_valid_o = d_tlb_done_c;
      assign d_rsp_pa_o    = (tlb_rsp_fault_w || d_pmp_deny_c) ? 64'd0 : tlb_rsp_pa_w;
      assign d_rsp_pbmt_o  = (tlb_rsp_fault_w || d_pmp_deny_c) ? 2'b00 : tlb_rsp_pbmt_w;
      assign d_rsp_fault_o = tlb_rsp_fault_w || d_pmp_deny_c;
      assign d_rsp_cause_o = tlb_rsp_fault_w ? tlb_rsp_cause_w
                                             : ((arb_kind_q == KIND_STORE || arb_is_amo_q) ? 4'd7 : 4'd5);
      assign d_rsp_tval_o  = tlb_rsp_fault_w ? tlb_rsp_tval_w  : arb_va_q;

`ifdef GOWIN_FPGA_FIT
      // GW5AST-138B FPGA-Fit: reuse canonical 32b `mosaic_tlb` hit/miss/walk counters directly (-224 FFs, -300 LUTs!)
      logic [31:0] uitlb_hits_q, pmu_faults_q;
`else
      logic [31:0] prev_tlb_hits_q, prev_tlb_miss_q, prev_tlb_walk_q;
      logic [63:0] pmu_hits_q, pmu_misses_q, pmu_walks_q, pmu_faults_q;
`endif

      always_ff @(posedge clk_i) begin : ff_mmu_wrap
        if (rst_i) begin
`ifdef GOWIN_FPGA_FIT
          uitlb_valid_q    <= 1'b0;
          uitlb_vpn_q      <= 27'd0;
          uitlb_ppn_q      <= 44'd0;
          uitlb_pbmt_q     <= 2'b00;
          uitlb_priv_q     <= PRIV_M;
          uitlb_asid_q     <= 16'd0;
`else
          uitlb_valid_q    <= 4'd0;
          uitlb_rr_q       <= 2'd0;
          for (int unsigned e = 0; e < 4; e = e + 1) begin
            uitlb_vpn_q[e]  <= 27'd0;
            uitlb_ppn_q[e]  <= 44'd0;
            uitlb_pbmt_q[e] <= 2'b00;
            uitlb_priv_q[e] <= PRIV_M;
            uitlb_asid_q[e] <= 16'd0;
          end

          udtlb_valid_q    <= 4'd0;
          udtlb_g_q        <= 4'd0;
          udtlb_d_q        <= 4'd0;
          udtlb_rr_q       <= 2'd0;
          for (int unsigned e = 0; e < 4; e = e + 1) begin
            udtlb_vpn_q[e]   <= 27'd0;
            udtlb_ppn_q[e]   <= 44'd0;
            udtlb_asid_q[e]  <= 16'd0;
            udtlb_perms_q[e] <= 4'd0;
            udtlb_pbmt_q[e]  <= 2'b00;
          end
`endif

          priv_prev_q      <= PRIV_M;
          satp_mode_prev_q <= SATP_MODE_BARE;
          satp_ppn_prev_q  <= 44'd0;
          satp_asid_prev_q <= 16'd0;

          arb_st_q         <= ARB_IDLE;
          arb_va_q         <= 64'd0;
          arb_kind_q       <= KIND_LOAD;
          arb_is_amo_q     <= 1'b0;
          arb_bytes_q      <= 4'd4;
          arb_priv_q       <= PRIV_M;
          arb_req_sent_q   <= 1'b0;

          ptw_bus_pend_q   <= 1'b0;
          ptw_pmp_err_q    <= 1'b0;

`ifdef GOWIN_FPGA_FIT
          uitlb_hits_q     <= 32'd0;
          pmu_faults_q     <= 32'd0;
`else
          prev_tlb_hits_q  <= 32'd0;
          prev_tlb_miss_q  <= 32'd0;
          prev_tlb_walk_q  <= 32'd0;
          pmu_hits_q       <= '0;
          pmu_misses_q     <= '0;
          pmu_walks_q      <= '0;
          pmu_faults_q     <= '0;
`endif
        end else begin
          priv_prev_q      <= priv_i;
          satp_mode_prev_q <= satp_mode_i;
          satp_ppn_prev_q  <= satp_ppn_i;
          satp_asid_prev_q <= satp_asid_i;

`ifdef GOWIN_FPGA_FIT
          // 1-Entry Micro-ITLB update & strict invalidation (uDTLB bypassed under GOWIN_FPGA_FIT)
          if (uitlb_flush_c) begin
            uitlb_valid_q <= 1'b0;
          end else if (i_tlb_done_c && !tlb_rsp_fault_w && !tlb_rsp_bare_w && !i_pmp_deny_c) begin
            uitlb_valid_q <= 1'b1;
            uitlb_vpn_q   <= arb_va_q[38:12];
            uitlb_ppn_q   <= tlb_rsp_pa_w[55:12];
            uitlb_pbmt_q  <= tlb_rsp_pbmt_w;
            uitlb_priv_q  <= arb_priv_q;
            uitlb_asid_q  <= satp_asid_i;
          end
`else
          // 4-Entry Micro-ITLB update & strict invalidation (in-place or round-robin)
          if (uitlb_flush_c) begin
            uitlb_valid_q <= 4'd0;
          end else if (i_tlb_done_c && !tlb_rsp_fault_w && !tlb_rsp_bare_w && !i_pmp_deny_c) begin
            logic [1:0] islot_v;
            logic       ifound_v;
            ifound_v = 1'b0;
            islot_v  = uitlb_rr_q;
            for (int unsigned e = 0; e < 4; e = e + 1) begin
              if (!ifound_v && uitlb_valid_q[e] && (uitlb_vpn_q[e] == arb_va_q[38:12]) &&
                  (uitlb_priv_q[e] == arb_priv_q) && (uitlb_asid_q[e] == satp_asid_i)) begin
                islot_v  = e[1:0];
                ifound_v = 1'b1;
              end
            end
            uitlb_valid_q[islot_v] <= 1'b1;
            uitlb_vpn_q[islot_v]   <= arb_va_q[38:12];
            uitlb_ppn_q[islot_v]   <= tlb_rsp_pa_w[55:12];
            uitlb_pbmt_q[islot_v]  <= tlb_rsp_pbmt_w;
            uitlb_priv_q[islot_v]  <= arb_priv_q;
            uitlb_asid_q[islot_v]  <= satp_asid_i;
            if (!ifound_v) uitlb_rr_q <= uitlb_rr_q + 2'd1;
          end

          // 4-Entry Micro-DTLB update & strict invalidation (in-place upgrade or round-robin)
          if (udtlb_flush_c) begin
            udtlb_valid_q <= 4'd0;
          end else if (d_tlb_done_c && !tlb_rsp_fault_w && !tlb_rsp_bare_w && !d_pmp_deny_c) begin
            logic [1:0] slot_v;
            logic       found_v;
            found_v = 1'b0;
            slot_v  = udtlb_rr_q;
            for (int unsigned e = 0; e < 4; e = e + 1) begin
              if (!found_v && udtlb_valid_q[e] && (udtlb_vpn_q[e] == arb_va_q[38:12]) &&
                  ((udtlb_asid_q[e] == satp_asid_i) || udtlb_g_q[e])) begin
                slot_v  = e[1:0];
                found_v = 1'b1;
              end
            end
            udtlb_valid_q[slot_v] <= 1'b1;
            udtlb_vpn_q[slot_v]   <= arb_va_q[38:12];
            udtlb_ppn_q[slot_v]   <= tlb_rsp_pa_w[55:12];
            udtlb_asid_q[slot_v]  <= satp_asid_i;
            udtlb_g_q[slot_v]     <= tlb_rsp_attr_w[2];
            udtlb_perms_q[slot_v] <= tlb_rsp_perms_w;
            udtlb_d_q[slot_v]     <= (arb_kind_q == KIND_STORE) || arb_is_amo_q || tlb_rsp_attr_w[0];
            udtlb_pbmt_q[slot_v]  <= tlb_rsp_pbmt_w;
            if (!found_v) udtlb_rr_q <= udtlb_rr_q + 2'd1;
          end
`endif

          // PTW physical read tracking
          if (ptw_pmp_err_q) begin
            if (pte_rsp_ready_w) ptw_pmp_err_q <= 1'b0;
          end else if (pte_pmp_deny_c) begin
            ptw_pmp_err_q <= 1'b1;
          end

          if (ptw_bus_pend_q) begin
            if (ptw_rd_rsp_valid_i && pte_rsp_ready_w) ptw_bus_pend_q <= 1'b0;
          end else if (pte_bus_go_c && ptw_rd_ready_i) begin
            ptw_bus_pend_q <= 1'b1;
          end

          // Shared TLB arbiter FSM
          unique case (arb_st_q)
            ARB_IDLE: begin
              arb_req_sent_q <= 1'b0;
              if (d_can_start_c) begin
                arb_st_q       <= ARB_D;
                arb_va_q       <= d_va_i;
                arb_kind_q     <= d_kind_i;
                arb_is_amo_q   <= d_is_amo_i;
                arb_bytes_q    <= d_bytes_i;
                arb_priv_q     <= d_priv_i;
                arb_req_sent_q <= arb_direct_d_c && tlb_req_ready_w;
              end else if (i_can_start_c) begin
                arb_st_q       <= ARB_I;
                arb_va_q       <= i_va_i;
                arb_kind_q     <= KIND_FETCH;
                arb_is_amo_q   <= 1'b0;
                arb_bytes_q    <= i_bytes_i;
                arb_priv_q     <= priv_i;
                arb_req_sent_q <= arb_direct_i_c && tlb_req_ready_w;
              end
            end

            ARB_D: begin
              if (d_cancel_i) begin
                arb_st_q       <= ARB_IDLE;
                arb_req_sent_q <= 1'b0;
              end else if (!arb_req_sent_q) begin
                if (tlb_req_valid_c && tlb_req_ready_w) arb_req_sent_q <= 1'b1;
              end else if (tlb_rsp_valid_w) begin
                arb_st_q       <= ARB_IDLE;
                arb_req_sent_q <= 1'b0;
              end
            end

            ARB_I: begin
              if (i_cancel_i) begin
                arb_st_q       <= ARB_IDLE;
                arb_req_sent_q <= 1'b0;
              end else if (!arb_req_sent_q) begin
                if (tlb_req_valid_c && tlb_req_ready_w) arb_req_sent_q <= 1'b1;
              end else if (tlb_rsp_valid_w && tlb_rsp_ready_c) begin
                arb_st_q       <= ARB_IDLE;
                arb_req_sent_q <= 1'b0;
              end
            end

            default: begin
              arb_st_q       <= ARB_IDLE;
              arb_req_sent_q <= 1'b0;
            end
          endcase

`ifdef GOWIN_FPGA_FIT
          if (i_uitlb_hit_inc_i) uitlb_hits_q <= uitlb_hits_q + 32'd1;
          pmu_faults_q <= pmu_faults_q
                        + ((i_tlb_done_c && i_rsp_fault_o) ? 32'd1 : 32'd0)
                        + ((d_tlb_done_c && d_rsp_fault_o) ? 32'd1 : 32'd0)
                        + (pmp_bare_fault_inc_i ? 32'd1 : 32'd0);
`else
          // Hardware PMUs (delta tracking from canonical 32-bit counters + micro-ITLB hits + PMP denies)
          prev_tlb_hits_q <= tlb_hit_ctr_w;
          prev_tlb_miss_q <= tlb_miss_ctr_w;
          prev_tlb_walk_q <= tlb_walk_ctr_w;

          pmu_hits_q   <= pmu_hits_q
                        + ((tlb_hit_ctr_w != prev_tlb_hits_q) ? 64'd1 : 64'd0)
                        + (i_uitlb_hit_inc_i ? 64'd1 : 64'd0)
                        + (d_udtlb_hit_inc_i ? 64'd1 : 64'd0);
          pmu_misses_q <= pmu_misses_q + ((tlb_miss_ctr_w != prev_tlb_miss_q) ? 64'd1 : 64'd0);
          pmu_walks_q  <= pmu_walks_q  + ((tlb_walk_ctr_w != prev_tlb_walk_q) ? 64'd1 : 64'd0);
          pmu_faults_q <= pmu_faults_q
                        + ((i_tlb_done_c && i_rsp_fault_o) ? 64'd1 : 64'd0)
                        + ((d_tlb_done_c && d_rsp_fault_o) ? 64'd1 : 64'd0)
                        + (d_udtlb_fault_inc_i ? 64'd1 : 64'd0)
                        + (pmp_bare_fault_inc_i ? 64'd1 : 64'd0);
`endif
        end
      end

`ifdef GOWIN_FPGA_FIT
      assign mmu_pmu_hits_o    = {32'd0, (tlb_hit_ctr_w + uitlb_hits_q)};
      assign mmu_pmu_misses_o  = {32'd0, tlb_miss_ctr_w};
      assign mmu_pmu_walks_o   = {32'd0, tlb_walk_ctr_w};
      assign mmu_pmu_faults_o  = {32'd0, pmu_faults_q};

      assign obs_uitlb_valid_o    = uitlb_valid_q;
      assign obs_uitlb_vpn_o      = uitlb_vpn_q;
      assign obs_uitlb_ppn_o      = uitlb_ppn_q;
      assign obs_uitlb_pbmt_o     = uitlb_pbmt_q;
      assign obs_udtlb_valid_o    = 4'd0;
      assign obs_udtlb_hit_meta_o = 22'd0;
`else
      assign mmu_pmu_hits_o    = pmu_hits_q;
      assign mmu_pmu_misses_o  = pmu_misses_q;
      assign mmu_pmu_walks_o   = pmu_walks_q;
      assign mmu_pmu_faults_o  = pmu_faults_q;

      assign obs_uitlb_valid_o    = |uitlb_valid_q;
      assign obs_uitlb_vpn_o      = uitlb_vpn_q[0];
      assign obs_uitlb_ppn_o      = uitlb_ppn_q[0];
      assign obs_uitlb_pbmt_o     = uitlb_pbmt_q[0];
      assign obs_udtlb_valid_o    = udtlb_valid_q;
      assign obs_udtlb_hit_meta_o = pmp_sel_udtlb_c ? d_udtlb_meta_c : 22'd0;
`endif
      assign obs_tlb_busy_o       = tlb_o_busy_w;
      assign obs_tlb_gen_o     = tlb_o_gen_w;
    end
  endgenerate

endmodule : mcu_mmu_wrap

`default_nettype wire
`endif // MCU_MMU_WRAP_SV_
