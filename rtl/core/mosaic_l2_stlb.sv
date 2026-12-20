// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_l2_stlb -- W4 Chimera-Omni v3.1 Phase 1A Shared 512-Entry 4-Way 1RW
// SRAM L2-STLB + 16-Entry Fully-Associative Superpage Bypass CAM.
//
// Architecture:
//   - Main Array: 128 sets x 4 ways (512 entries) storing 4K/16K base pages,
//     indexed by `va[18:12]` (4K) or `va[20:14]` (16K). Backed by official
//     `w4_sram_1rw_ics55` (`12x ics55_ecos_sram_128x64_m4_vt2` across 4 ways
//     x 3x64b = 192b/way) when `USE_HARD_SRAM=1` or `USE_ICS55_SRAM_MACROS`
//     is defined, with bit-exact 1-cycle sync-read behavioral fallback.
//   - Superpage Bypass CAM: 16-entry fully-associative CAM storing native
//     superpages (`64K/2M/32M/512M/1G/512G`, plus `16K` when in 4K base mode)
//     so superpages NEVER crack into 4KB and never thrash 4K SRAM sets.
//   - Compact FF Metadata: `sram_valid_q[127:0][3:0]`, `sram_g_q[127:0][3:0]`,
//     `sram_v_q[127:0][3:0]` (1,536 FFs total) + 3-bit/set Tree-PLRU (384 FFs):
//       * Global SFENCE / satp_write / PMP flush / global HFENCE.GVMA: 1 cycle
//       * Single-VA SFENCE.VMA / HFENCE.VVMA: 2 cycles (1 SRAM read + clear)
//       * Per-ASID / Per-VMID / Targeted HFENCE.GVMA / TID flush: exact
//         deterministic 128-set sweep preserving all non-matching entries.
//   - Fixed 3-cycle lookup latency:
//       S0 (Accept): 2-client RR arbiter + SRAM addr + 16-entry Superpage CAM
//       S1 (Tag):    SRAM 4-way Q read + 4-way tag compare + way select
//       S2 (Perm):   Dynamic VS+G perm/A/D/PBMT/Zicfiss/PMP eval + PA compose
//                    + PLRU update -> registered `rsp_*_o` on Cycle T+3.
// ============================================================================

`ifndef MOSAIC_L2_STLB_SV_
`define MOSAIC_L2_STLB_SV_

`default_nettype none

`include "mosaic_pkg.sv"
`include "mosaic_htlb_pkg.sv"

module mosaic_l2_stlb #(
    parameter int unsigned SETS          = 128,
    parameter int unsigned WAYS          = 4,
    parameter int unsigned SUP_ENTRIES   = 16,
    parameter bit          USE_HARD_SRAM = 1'b0,
    parameter bit          PMP_IN_TLB_EN = 1'b1,
    parameter bit          HAS_PMP       = 1'b1,
    parameter bit          ENABLE_PG16K  = 1'b1
) (
    input  logic        clk,
    input  logic        rst,

    // --------------------------------------------------- Client 0 (L1-ITLB miss)
    input  logic        c0_req_valid_i,
    output logic        c0_req_ready_o,
    input  logic [1:0]  c0_req_id_i,
    input  logic [63:0] c0_va_i,
    input  logic [1:0]  c0_kind_i,
    input  logic [1:0]  c0_perm_kind_i,
    input  logic [1:0]  c0_priv_i,
    input  logic        c0_v_i,
    input  logic        c0_vs_paged_i,
    input  logic        c0_g_paged_i,
    input  logic [1:0]  c0_va_width_i,
    input  logic [1:0]  c0_g_va_width_i,
    input  logic [15:0] c0_asid_i,
    input  logic [13:0] c0_vmid_i,
    input  logic        c0_tid_i,
    input  logic        c0_pg16k_i,
    input  logic        c0_g_pg16k_i,
    input  logic        c0_sum_i,
    input  logic        c0_mxr_i,
    input  logic        c0_vs_sum_i,
    input  logic        c0_vs_mxr_i,
    input  logic        c0_pbmte_i,
    input  logic        c0_vs_pbmte_i,
    input  logic        c0_sse_en_i,
    input  logic        c0_vs_sse_en_i,
    input  logic        c0_bypass_pbmt_chk_i,

    // --------------------------------------------------- Client 1 (L1-DTLB miss)
    input  logic        c1_req_valid_i,
    output logic        c1_req_ready_o,
    input  logic [1:0]  c1_req_id_i,
    input  logic [63:0] c1_va_i,
    input  logic [1:0]  c1_kind_i,
    input  logic [1:0]  c1_perm_kind_i,
    input  logic [1:0]  c1_priv_i,
    input  logic        c1_v_i,
    input  logic        c1_vs_paged_i,
    input  logic        c1_g_paged_i,
    input  logic [1:0]  c1_va_width_i,
    input  logic [1:0]  c1_g_va_width_i,
    input  logic [15:0] c1_asid_i,
    input  logic [13:0] c1_vmid_i,
    input  logic        c1_tid_i,
    input  logic        c1_pg16k_i,
    input  logic        c1_g_pg16k_i,
    input  logic        c1_sum_i,
    input  logic        c1_mxr_i,
    input  logic        c1_vs_sum_i,
    input  logic        c1_vs_mxr_i,
    input  logic        c1_pbmte_i,
    input  logic        c1_vs_pbmte_i,
    input  logic        c1_sse_en_i,
    input  logic        c1_vs_sse_en_i,
    input  logic        c1_bypass_pbmt_chk_i,

    // --------------------------------------------------- Lookup Response (3-cyc)
    output logic        rsp_valid_o,
    input  logic        rsp_ready_i,
    output logic        rsp_client_o,      // 0 = Client 0 (I), 1 = Client 1 (D)
    output logic [1:0]  rsp_id_o,
    output logic        rsp_hit_o,
    output logic        rsp_miss_o,
    output logic        rsp_perm_fault_o,
    output logic        rsp_from_sup_o,
    output logic [63:0] rsp_pa_o,
    output logic [4:0]  rsp_cause_o,
    output logic [1:0]  rsp_pbmt_o,
    output logic [3:0]  rsp_perms_o,
    output logic        rsp_pte_ss_o,
    output logic        rsp_pmp_known_o,
    output logic        rsp_pmp_allow_o,
    // Full matched entry payload for L1 refill on L2 hit
    output logic [46:0] rsp_ent_vpn_o,
    output logic [46:0] rsp_ent_gpa_o,
    output logic [43:0] rsp_ent_ppn_o,
    output logic [2:0]  rsp_ent_pg_sz_o,
    output logic [2:0]  rsp_ent_g_pg_sz_o,
    output logic        rsp_ent_v_o,
    output logic        rsp_ent_vs_paged_o,
    output logic        rsp_ent_g_paged_o,
    output logic [1:0]  rsp_ent_va_width_o,
    output logic [1:0]  rsp_ent_g_va_width_o,
    output logic [15:0] rsp_ent_asid_o,
    output logic [13:0] rsp_ent_vmid_o,
    output logic        rsp_ent_g_o,
    output logic        rsp_ent_tid_o,
    output logic        rsp_ent_vs_pg16k_o,
    output logic        rsp_ent_g_pg16k_o,
    output logic [3:0]  rsp_ent_perms_o,
    output logic        rsp_ent_a_o,
    output logic        rsp_ent_d_o,
    output logic [1:0]  rsp_ent_pbmt_o,
    output logic [3:0]  rsp_ent_g_perms_o,
    output logic        rsp_ent_g_a_o,
    output logic        rsp_ent_g_d_o,
    output logic [1:0]  rsp_ent_g_pbmt_o,
    output logic        rsp_ent_pmp_valid_o,
    output logic [2:0]  rsp_ent_pmp_rwx_o,
    output logic        rsp_ent_pmp_l_o,
    output logic        rsp_ent_pmp_m_o,

    // --------------------------------------------------------------- Fill Port
    input  logic        fill_valid_i,
    output logic        fill_ready_o,
    input  logic [46:0] fill_vpn_i,
    input  logic [46:0] fill_gpa_i,
    input  logic [43:0] fill_ppn_i,
    input  logic [2:0]  fill_pg_sz_i,
    input  logic [2:0]  fill_g_pg_sz_i,
    input  logic        fill_v_i,
    input  logic        fill_vs_paged_i,
    input  logic        fill_g_paged_i,
    input  logic [1:0]  fill_va_width_i,
    input  logic [1:0]  fill_g_va_width_i,
    input  logic [15:0] fill_asid_i,
    input  logic [13:0] fill_vmid_i,
    input  logic        fill_g_i,
    input  logic        fill_tid_i,
    input  logic        fill_vs_pg16k_i,
    input  logic        fill_g_pg16k_i,
    input  logic [3:0]  fill_perms_i,
    input  logic        fill_a_i,
    input  logic        fill_d_i,
    input  logic [1:0]  fill_pbmt_i,
    input  logic [3:0]  fill_g_perms_i,
    input  logic        fill_g_a_i,
    input  logic        fill_g_d_i,
    input  logic [1:0]  fill_g_pbmt_i,
    input  logic        fill_pmp_valid_i,
    input  logic [2:0]  fill_pmp_rwx_i,
    input  logic        fill_pmp_l_i,
    input  logic        fill_pmp_m_i,

    // ------------------------------------------------------------ Invalidations
    input  logic        tid_tag_en_i,
    input  logic        sfence_valid_i,
    input  logic [63:0] sfence_va_i,
    input  logic        sfence_has_va_i,
    input  logic [15:0] sfence_asid_i,
    input  logic        sfence_has_asid_i,
    input  logic [1:0]  sfence_va_width_i,

    input  logic        hfence_vvma_valid_i,
    input  logic [63:0] hfence_vvma_va_i,
    input  logic        hfence_vvma_has_va_i,
    input  logic [15:0] hfence_vvma_asid_i,
    input  logic        hfence_vvma_has_asid_i,
    input  logic [13:0] hfence_vvma_vmid_i,
    input  logic [1:0]  hfence_vvma_va_width_i,

    input  logic        hfence_gvma_valid_i,
    input  logic [63:0] hfence_gvma_gpa_i,
    input  logic        hfence_gvma_has_gpa_i,
    input  logic [13:0] hfence_gvma_vmid_i,
    input  logic        hfence_gvma_has_vmid_i,
    input  logic [1:0]  hfence_gvma_va_width_i,

    input  logic        satp_write_i,
    input  logic        pmp_csr_flush_i,
    input  logic        tid_flush_valid_i,
    input  logic        tid_flush_id_i,
    input  logic        flush_all_i,

    // Optional multi-architecture permission/PBMT qualifiers (default 0 = pure RV)
    input  logic        non_rv_guest_i  = 1'b0,
    input  logic        x86_wp_bypass_i = 1'b0,
    input  logic        la_mode_i       = 1'b0,

    // ------------------------------------------------------------ Observability
    output logic        o_inv_busy,
    output logic [31:0] o_hit_ctr,
    output logic [31:0] o_sup_hit_ctr,
    output logic [31:0] o_miss_ctr,
    output logic [31:0] o_fill_ctr,
    output logic [31:0] o_sup_fill_ctr,
    output logic [31:0] o_sweep_ctr
);

  import mosaic_htlb_pkg::*;

  localparam int unsigned SET_W      = (SETS <= 1) ? 1 : $clog2(SETS);
  localparam int unsigned WAY_W      = (WAYS <= 1) ? 1 : $clog2(WAYS);
  localparam int unsigned SUP_IDX_W  = (SUP_ENTRIES <= 1) ? 1 : $clog2(SUP_ENTRIES);
  localparam int unsigned SUP_PLRU_W = (SUP_ENTRIES > 1) ? (SUP_ENTRIES - 1) : 1;
  // For production SETS=128 (SET_W=7), store 192b/way = 3x 64b ICS55 macros.
  // For scaled formal SETS<128, keep an extra 7b in behavioral RAM so full 47b VPN
  // is preserved losslessly across arbitrary formal addresses.
  localparam bit          IS_STD_128 = (SETS == 128);
  localparam int unsigned SRAM_W     = IS_STD_128 ? 192 : 199;
  // Partition compact FF metadata into 8x16-set banks (for SETS=128) so set
  // decode/read/write fanout stays <= 16 per FF pin with zero extra latency.
  localparam int unsigned META_BANKS = (SETS >= 16 && (SETS % 16 == 0)) ? (SETS / 16) : 1;
  localparam int unsigned BANK_SETS  = SETS / META_BANKS;
  localparam int unsigned BANK_W     = (META_BANKS <= 1) ? 1 : $clog2(META_BANKS);
  localparam int unsigned ROW_W      = (BANK_SETS  <= 1) ? 1 : $clog2(BANK_SETS);

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [META_BANKS-1:0] set_to_bank_oh(input logic [SET_W-1:0] s);
    logic [META_BANKS-1:0] oh;
    for (int unsigned b = 0; b < META_BANKS; b++) begin
      if (META_BANKS == 1) oh[b] = 1'b1;
      else                 oh[b] = (s[SET_W-1 -: BANK_W] == BANK_W'(b));
    end
    set_to_bank_oh = oh;
  endfunction

  function automatic logic [BANK_SETS-1:0] set_to_row_oh(input logic [SET_W-1:0] s);
    logic [BANK_SETS-1:0] oh;
    for (int unsigned r = 0; r < BANK_SETS; r++) begin
      if (BANK_SETS == 1) oh[r] = 1'b1;
      else                oh[r] = (s[ROW_W-1:0] == ROW_W'(r));
    end
    set_to_row_oh = oh;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

`ifdef MOSAIC_HTLB_MUTANT_ASID_LEAK
  localparam bit CHECK_ASID = 1'b0;
`else
  localparam bit CHECK_ASID = 1'b1;
`endif

`ifdef MOSAIC_HTLB_MUTANT_VMID_LEAK
  localparam bit CHECK_VMID = 1'b0;
`else
  localparam bit CHECK_VMID = 1'b1;
`endif

`ifdef MOSAIC_HTLB_MUTANT_NONCANON_HIT
  localparam bit CHECK_CANON = 1'b0;
`else
  localparam bit CHECK_CANON = 1'b1;
`endif

`ifdef MOSAIC_HTLB_MUTANT_STORE_IGNORES_DIRTY
  localparam bit CHECK_DIRTY = 1'b0;
`else
  localparam bit CHECK_DIRTY = 1'b1;
`endif

  // Unused low bits of fence addresses
  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_fence_lo_c;
  assign unused_fence_lo_c = (^sfence_va_i[11:0]) ^ (^hfence_vvma_va_i[11:0]) ^
                             (^hfence_gvma_gpa_i[11:0]);
  /* verilator lint_on UNUSEDSIGNAL */

  // ------------------------------------------------ Compact Valid/G/V/PLRU FFs
  // 128 sets x 4 ways x 3b = 1,536 FFs (valid, g, v) + 384 FFs PLRU + 128 FFs empty
  logic [WAYS-1:0]  sram_valid_q     [0:SETS-1];
  logic [WAYS-1:0]  sram_g_q         [0:SETS-1];
  logic [WAYS-1:0]  sram_v_q         [0:SETS-1];
  logic [2:0]       sram_plru_q      [0:SETS-1];
  logic [SETS-1:0]  sram_set_empty_q;
  logic             has_4k_ent_q;
  logic             has_16k_ent_q;

  // ---------------------------------------------- 16-Entry Superpage Bypass CAM
  logic [SUP_ENTRIES-1:0] sup_valid_q;
  logic [SUP_ENTRIES-1:0] sup_v_q;
  logic [SUP_ENTRIES-1:0] sup_vs_paged_q;
  logic [SUP_ENTRIES-1:0] sup_g_paged_q;
  logic [SUP_ENTRIES-1:0] sup_g_q;
  logic [SUP_ENTRIES-1:0] sup_tid_q;
  logic [SUP_ENTRIES-1:0] sup_vs_pg16k_q;
  logic [SUP_ENTRIES-1:0] sup_g_pg16k_q;
  logic [1:0]             sup_va_width_q   [0:SUP_ENTRIES-1];
  logic [1:0]             sup_g_va_width_q [0:SUP_ENTRIES-1];
  logic [15:0]            sup_asid_q       [0:SUP_ENTRIES-1];
  logic [13:0]            sup_vmid_q       [0:SUP_ENTRIES-1];
  logic [2:0]             sup_pg_sz_q      [0:SUP_ENTRIES-1];
  logic [2:0]             sup_g_pg_sz_q    [0:SUP_ENTRIES-1];
  logic [46:0]            sup_vpn_q        [0:SUP_ENTRIES-1];
  logic [46:0]            sup_gpa_q        [0:SUP_ENTRIES-1];
  logic [43:0]            sup_ppn_q        [0:SUP_ENTRIES-1];
  logic [3:0]             sup_perms_q      [0:SUP_ENTRIES-1];
  logic [SUP_ENTRIES-1:0] sup_a_q;
  logic [SUP_ENTRIES-1:0] sup_d_q;
  logic [1:0]             sup_pbmt_q       [0:SUP_ENTRIES-1];
  logic [3:0]             sup_g_perms_q    [0:SUP_ENTRIES-1];
  logic [SUP_ENTRIES-1:0] sup_g_a_q;
  logic [SUP_ENTRIES-1:0] sup_g_d_q;
  logic [1:0]             sup_g_pbmt_q     [0:SUP_ENTRIES-1];
  logic [SUP_ENTRIES-1:0] sup_pmp_valid_q;
  logic [2:0]             sup_pmp_rwx_q    [0:SUP_ENTRIES-1];
  logic [SUP_ENTRIES-1:0] sup_pmp_l_q;
  logic [SUP_ENTRIES-1:0] sup_pmp_m_q;
  logic [SUP_PLRU_W-1:0]  sup_plru_q;

  // ------------------------------------------------ Helper: 4-way & Sup PLRU
  function automatic logic [1:0] plru4_victim(input logic [2:0] p);
    plru4_victim = {p[0], p[0] ? p[2] : p[1]};
  endfunction

  function automatic logic [2:0] plru4_touch(input logic [2:0] p, input logic [1:0] w);
    logic [2:0] nxt;
    nxt    = p;
    nxt[0] = ~w[1];
    if (!w[1]) nxt[1] = ~w[0];
    else       nxt[2] = ~w[0];
    plru4_touch = nxt;
  endfunction

  function automatic logic [SUP_IDX_W-1:0] sup_plru_victim(input logic [SUP_PLRU_W-1:0] p);
    int unsigned node;
    sup_plru_victim = {SUP_IDX_W{1'b0}};
    if (SUP_ENTRIES > 1) begin
      node = 1;
      for (int unsigned d = 0; d < SUP_IDX_W; d++) begin
        logic dir;
        dir = p[node - 1];
        sup_plru_victim[SUP_IDX_W - 1 - d] = dir;
        node = (node << 1) | int'(dir);
      end
    end
  endfunction

  function automatic logic [SUP_PLRU_W-1:0] sup_plru_touch(
      input logic [SUP_PLRU_W-1:0] p,
      input logic [SUP_IDX_W-1:0]  idx
  );
    logic [SUP_PLRU_W-1:0] nxt;
    int unsigned node;
    nxt = p;
    if (SUP_ENTRIES > 1) begin
      node = 1;
      for (int unsigned d = 0; d < SUP_IDX_W; d++) begin
        logic b;
        b = idx[SUP_IDX_W - 1 - d];
        nxt[node - 1] = ~b;
        node = (node << 1) | int'(b);
      end
    end
    sup_plru_touch = nxt;
  endfunction

  // ------------------------------------------------ SRAM Word Pack / Unpack
  // Production 192b layout (3x 64b ICS55 128x64 macros per way):
  //   w0[39:0]  = vpn_tag (va[58:19] for 4K, {2'b0, va[58:21]} for 16K)
  //   w0[55:40] = asid[15:0]
  //   w0[57:56] = va_width[1:0]
  //   w0[58]    = pg16k (0=4K, 1=16K)
  //   w0[59]    = tid
  //   w0[60]    = vs_paged
  //   w0[61]    = g_paged
  //   w0[62]    = vs_pg16k
  //   w0[63]    = g_pg16k
  //   w1[43:0]  = ppn[43:0]
  //   w1[47:44] = perms[3:0]
  //   w1[48]    = a
  //   w1[49]    = d
  //   w1[51:50] = pbmt[1:0]
  //   w1[55:52] = g_perms[3:0]
  //   w1[56]    = g_a
  //   w1[57]    = g_d
  //   w1[59:58] = g_pbmt[1:0]
  //   w1[60]    = pmp_valid
  //   w1[63:61] = pmp_rwx[2:0]
  //   w2[13:0]  = vmid[13:0]
  //   w2[15:14] = g_va_width[1:0]
  //   w2[18:16] = g_pg_sz[2:0]
  //   w2[19]    = pmp_l
  //   w2[20]    = pmp_m
  //   w2[63:21] = gpa_ppn[42:0] (gpa[54:12])
  //   (When SETS < 128 in formal, bits [198:192] store vpn[6:0] losslessly.)
  function automatic logic [191:0] pack_sram_w192(
      input logic [39:0] vpn_46_7,
      input logic [42:0] gpa43,
      input logic [43:0] ppn,
      input logic        pg16k_base,
      input logic [2:0]  g_pg_sz,
      input logic        vs_paged,
      input logic        g_paged,
      input logic [1:0]  va_width,
      input logic [1:0]  g_va_width,
      input logic [15:0] asid,
      input logic [13:0] vmid,
      input logic        tid,
      input logic        vs_pg16k,
      input logic        g_pg16k,
      input logic [3:0]  perms,
      input logic        a,
      input logic        d,
      input logic [1:0]  pbmt,
      input logic [3:0]  g_perms,
      input logic        g_a,
      input logic        g_d,
      input logic [1:0]  g_pbmt,
      input logic        pmp_valid,
      input logic [2:0]  pmp_rwx,
      input logic        pmp_l,
      input logic        pmp_m
  );
    logic [39:0] vpn_hi;
    logic [63:0] w0, w1, w2;
    vpn_hi = pg16k_base ? {2'b00, vpn_46_7[39:2]} : vpn_46_7;
    w0 = {g_pg16k, vs_pg16k, g_paged, vs_paged, tid, pg16k_base, va_width, asid, vpn_hi};
    w1 = {pmp_rwx, pmp_valid, g_pbmt, g_d, g_a, g_perms, pbmt, d, a, perms, ppn};
    w2 = {gpa43, pmp_m, pmp_l, g_pg_sz, g_va_width, vmid};
    pack_sram_w192 = {w2, w1, w0};
  endfunction

  function automatic logic [46:0] unpack_full_vpn(
      input logic [39:0]      vpn_hi,
      input logic             pg16k_b,
      input logic [SET_W-1:0] set_idx,
      input logic [6:0]       vpn_lo
  );
    logic [6:0] lo_eff;
    if (IS_STD_128) begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_lo;
      unused_lo = ^vpn_lo;
      /* verilator lint_on UNUSEDSIGNAL */
      lo_eff = 7'(set_idx) ^ {6'd0, unused_lo & 1'b0};
    end else begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic unused_set;
      unused_set = ^set_idx;
      /* verilator lint_on UNUSEDSIGNAL */
      lo_eff = vpn_lo ^ {6'd0, unused_set & 1'b0};
    end
    unpack_full_vpn = pg16k_b ? {vpn_hi[37:0], lo_eff, 2'b00}
                              : {vpn_hi[39:0], lo_eff};
  endfunction

  // ------------------------------------------------------- Invalidation Decode
  typedef enum logic [1:0] {
    INV_IDLE       = 2'd0,
    INV_SINGLE_CHK = 2'd1,
    INV_SWEEP      = 2'd2
  } inv_state_e;

  typedef enum logic [2:0] {
    INV_OP_NONE   = 3'd0,
    INV_OP_SFENCE = 3'd1,
    INV_OP_VVMA   = 3'd2,
    INV_OP_GVMA   = 3'd3,
    INV_OP_TID    = 3'd4
  } inv_op_e;

  inv_state_e              inv_state_q;
  inv_op_e                 inv_op_q;
  logic [SET_W-1:0]        inv_rd_set_q;
  logic [SET_W-1:0]        inv_chk_set_q;
  logic [META_BANKS-1:0]   inv_chk_bank_oh_q;
  logic [BANK_SETS-1:0]    inv_chk_row_oh_q;
  logic [WAYS-1:0]         inv_meta_valid_q;
  logic [WAYS-1:0]         inv_meta_v_q;
  logic [WAYS-1:0]         inv_meta_g_q;
  logic                    inv_rd_done_q;
  logic              inv_need_16k_q;
  logic [SET_W-1:0]  inv_set_16k_q;
  logic [46:0]       inv_addr_q;
  logic [15:0]       inv_asid_q;
  logic [13:0]       inv_vmid_q;
  logic              inv_has_addr_q;
  logic              inv_has_asid_q;
  logic              inv_has_vmid_q;
  logic              inv_tid_q;

  logic        sfence_canon_c, sfence_eff_c;
  logic        hf_vvma_canon_c, hf_vvma_eff_c;
  logic        hf_gvma_canon_c, hf_gvma_eff_c;
  logic        tid_flush_eff_c;
  logic        flush_all_eff_c;
  logic        invalidate_any_c;
  logic [46:0] sfence_vpn_c;

  logic        inv_1cyc_all_c;
  logic        inv_1cyc_v0_c;
  logic        inv_1cyc_v1_c;
  logic        inv_start_single_c;
  logic        inv_start_sweep_c;
  logic [SET_W-1:0] inv_start_set0_c;
  logic             inv_start_need16k_c;
  logic [SET_W-1:0] inv_start_set16k_c;
  inv_op_e          inv_start_op_c;
  logic [46:0]      inv_start_addr_c;
  logic [15:0]      inv_start_asid_c;
  logic [13:0]      inv_start_vmid_c;
  logic             inv_start_has_addr_c;
  logic             inv_start_has_asid_c;
  logic             inv_start_has_vmid_c;

  assign sfence_canon_c  = htlb_va_is_canonical(sfence_va_i, sfence_va_width_i, 1'b0);
  assign sfence_eff_c    = sfence_valid_i && !(sfence_has_va_i && !sfence_canon_c);

  assign hf_vvma_canon_c = htlb_va_is_canonical(hfence_vvma_va_i, hfence_vvma_va_width_i, 1'b0);
  assign hf_vvma_eff_c   = hfence_vvma_valid_i && !(hfence_vvma_has_va_i && !hf_vvma_canon_c);

  assign hf_gvma_canon_c = htlb_va_is_canonical(hfence_gvma_gpa_i, hfence_gvma_va_width_i, 1'b1);
  assign hf_gvma_eff_c   = hfence_gvma_valid_i && !(hfence_gvma_has_gpa_i && !hf_gvma_canon_c);

  assign tid_flush_eff_c = tid_tag_en_i && tid_flush_valid_i;
  assign flush_all_eff_c = satp_write_i || flush_all_i || (PMP_IN_TLB_EN && pmp_csr_flush_i);

`ifdef MOSAIC_HTLB_MUTANT_SFENCE_NOOP
  assign invalidate_any_c = hf_vvma_eff_c || hf_gvma_eff_c || tid_flush_eff_c || flush_all_eff_c;
`else
  assign invalidate_any_c = sfence_eff_c || hf_vvma_eff_c || hf_gvma_eff_c ||
                            tid_flush_eff_c || flush_all_eff_c;
`endif

`ifdef MOSAIC_HTLB_MUTANT_FENCE_WRONG_ADDR
  assign sfence_vpn_c = sfence_va_i[58:12] + 47'd1;
`else
  assign sfence_vpn_c = sfence_va_i[58:12];
`endif

  always_comb begin : comb_inv_classify
    logic [SET_W-1:0] s4k, s16k;
    logic             only16k, mixed;
    inv_1cyc_all_c       = 1'b0;
    inv_1cyc_v0_c        = 1'b0;
    inv_1cyc_v1_c        = 1'b0;
    inv_start_single_c   = 1'b0;
    inv_start_sweep_c    = 1'b0;
    inv_start_set0_c     = {SET_W{1'b0}};
    inv_start_need16k_c  = 1'b0;
    inv_start_set16k_c   = {SET_W{1'b0}};
    inv_start_op_c       = INV_OP_NONE;
    inv_start_addr_c     = 47'd0;
    inv_start_asid_c     = 16'd0;
    inv_start_vmid_c     = 14'd0;
    inv_start_has_addr_c = 1'b0;
    inv_start_has_asid_c = 1'b0;
    inv_start_has_vmid_c = 1'b0;
    s4k                  = {SET_W{1'b0}};
    s16k                 = {SET_W{1'b0}};
    only16k              = ENABLE_PG16K && has_16k_ent_q && !has_4k_ent_q;
    mixed                = ENABLE_PG16K && has_16k_ent_q && has_4k_ent_q;

    if (flush_all_eff_c) begin
      inv_1cyc_all_c = 1'b1;
    end else if (inv_state_q != INV_IDLE && invalidate_any_c) begin
      // Back-to-back colliding fence during an active sweep: conservatively
      // upgrade to 1-cycle FF clear so zero stale entries can ever survive.
      inv_1cyc_all_c = 1'b1;
    end else if (({2'd0,
`ifdef MOSAIC_HTLB_MUTANT_SFENCE_NOOP
                   1'b0
`else
                   sfence_eff_c
`endif
                 } + {2'd0, hf_vvma_eff_c} + {2'd0, hf_gvma_eff_c} + {2'd0, tid_flush_eff_c}) > 3'd1) begin
      // Simultaneous distinct fence pulses: conservatively clear all in 1 cycle.
      inv_1cyc_all_c = 1'b1;
    end else begin
`ifndef MOSAIC_HTLB_MUTANT_SFENCE_NOOP
      if (sfence_eff_c) begin
        if (!sfence_has_va_i && !sfence_has_asid_i) begin
          inv_1cyc_v0_c = 1'b1;
        end else if (sfence_has_va_i) begin
          s4k  = sfence_vpn_c[SET_W-1:0];
          s16k = sfence_vpn_c[2 +: SET_W];
          inv_start_single_c   = 1'b1;
          inv_start_op_c       = INV_OP_SFENCE;
          inv_start_set0_c     = only16k ? s16k : s4k;
          inv_start_need16k_c  = mixed && (s16k != s4k);
          inv_start_set16k_c   = s16k;
          inv_start_addr_c     = sfence_vpn_c;
          inv_start_asid_c     = sfence_asid_i;
          inv_start_has_addr_c = 1'b1;
          inv_start_has_asid_c = sfence_has_asid_i;
        end else begin
          inv_start_sweep_c    = 1'b1;
          inv_start_op_c       = INV_OP_SFENCE;
          inv_start_asid_c     = sfence_asid_i;
          inv_start_has_asid_c = 1'b1;
        end
      end else
`endif
      if (hf_vvma_eff_c) begin
        if (hfence_vvma_has_va_i) begin
          s4k  = hfence_vvma_va_i[12 +: SET_W];
          s16k = hfence_vvma_va_i[14 +: SET_W];
          inv_start_single_c   = 1'b1;
          inv_start_op_c       = INV_OP_VVMA;
          inv_start_set0_c     = only16k ? s16k : s4k;
          inv_start_need16k_c  = mixed && (s16k != s4k);
          inv_start_set16k_c   = s16k;
          inv_start_addr_c     = hfence_vvma_va_i[58:12];
          inv_start_asid_c     = hfence_vvma_asid_i;
          inv_start_vmid_c     = hfence_vvma_vmid_i;
          inv_start_has_addr_c = 1'b1;
          inv_start_has_asid_c = hfence_vvma_has_asid_i;
        end else begin
          inv_start_sweep_c    = 1'b1;
          inv_start_op_c       = INV_OP_VVMA;
          inv_start_asid_c     = hfence_vvma_asid_i;
          inv_start_vmid_c     = hfence_vvma_vmid_i;
          inv_start_has_asid_c = hfence_vvma_has_asid_i;
        end
      end else if (hf_gvma_eff_c) begin
        if (!hfence_gvma_has_gpa_i && !hfence_gvma_has_vmid_i) begin
          inv_1cyc_v1_c = 1'b1;
        end else begin
          inv_start_sweep_c    = 1'b1;
          inv_start_op_c       = INV_OP_GVMA;
          inv_start_addr_c     = hfence_gvma_gpa_i[58:12];
          inv_start_vmid_c     = hfence_gvma_vmid_i;
          inv_start_has_addr_c = hfence_gvma_has_gpa_i;
          inv_start_has_vmid_c = hfence_gvma_has_vmid_i;
        end
      end else if (tid_flush_eff_c) begin
        inv_start_sweep_c = 1'b1;
        inv_start_op_c    = INV_OP_TID;
      end
    end
  end

  // Superpage CAM 1-cycle invalidation mask
  logic [SUP_ENTRIES-1:0] sup_kill_c;
  always_comb begin : comb_sup_kill
    sup_kill_c = {SUP_ENTRIES{1'b0}};
    for (int unsigned i = 0; i < SUP_ENTRIES; i++) begin
      logic sf_va_m, sf_asid_m, vv_va_m, vv_asid_m, gv_vmid_m, gv_gpa_m;
      sf_va_m   = !sfence_has_va_i || htlb_vpn_match(sup_vpn_q[i], sfence_vpn_c, sup_pg_sz_q[i]);
      sf_asid_m = !sfence_has_asid_i || (!sup_g_q[i] && (sup_asid_q[i] == sfence_asid_i));
      vv_va_m   = !hfence_vvma_has_va_i ||
                  htlb_vpn_match(sup_vpn_q[i], hfence_vvma_va_i[58:12], sup_pg_sz_q[i]);
      vv_asid_m = !hfence_vvma_has_asid_i ||
                  (!sup_g_q[i] && (sup_asid_q[i] == hfence_vvma_asid_i));
      gv_vmid_m = !hfence_gvma_has_vmid_i || (sup_vmid_q[i] == hfence_gvma_vmid_i);
      gv_gpa_m  = !hfence_gvma_has_gpa_i ||
                  (sup_g_paged_q[i] &&
                   htlb_vpn_match(sup_vs_paged_q[i] ? sup_gpa_q[i] : sup_vpn_q[i],
                                  hfence_gvma_gpa_i[58:12], sup_g_pg_sz_q[i]));
      if (flush_all_eff_c || inv_1cyc_all_c) begin
        sup_kill_c[i] = 1'b1;
      end else begin
`ifndef MOSAIC_HTLB_MUTANT_SFENCE_NOOP
        if (sfence_eff_c && sup_valid_q[i] && !sup_v_q[i] && sf_va_m && sf_asid_m)
          sup_kill_c[i] = 1'b1;
`endif
        if (hf_vvma_eff_c && sup_valid_q[i] && sup_v_q[i] &&
            (sup_vmid_q[i] == hfence_vvma_vmid_i) && vv_va_m && vv_asid_m)
          sup_kill_c[i] = 1'b1;
        if (hf_gvma_eff_c && sup_valid_q[i] && sup_v_q[i] && gv_vmid_m && gv_gpa_m)
          sup_kill_c[i] = 1'b1;
        if (tid_flush_eff_c && sup_valid_q[i] && (sup_tid_q[i] == tid_flush_id_i))
          sup_kill_c[i] = 1'b1;
      end
    end
  end

  // ------------------------------------------------ Fill Engine (SRAM + SupCAM)
  typedef enum logic [1:0] {
    FILL_IDLE = 2'd0,
    FILL_CMP  = 2'd1,
    FILL_WR   = 2'd2
  } fill_state_e;

  fill_state_e             fill_state_q;
  logic [SET_W-1:0]        fill_sram_addr_q;
  logic [META_BANKS-1:0]   fill_bank_oh_q;
  logic [BANK_SETS-1:0]    fill_row_oh_q;
  logic [SRAM_W-1:0]       fill_word_q;
  logic [39:0]             fill_vpn_hi_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [6:0]              fill_vpn_lo_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [WAYS-1:0]         fill_meta_valid_q;
  logic [WAYS-1:0]         fill_meta_v_q;
  logic [WAYS-1:0]         fill_meta_g_q;
  logic [2:0]              fill_meta_plru_q;
  logic [WAYS-1:0]         fill_wr_way_mask_q;
  logic [WAYS-1:0]         fill_wr_valid_nxt_q;
  logic [2:0]              fill_wr_plru_nxt_q;
  logic                    fill_v_q;
  logic                    fill_vs_paged_q, fill_g_paged_q;
  logic [1:0]              fill_va_width_q, fill_g_va_width_q;
  logic [15:0]             fill_asid_q;
  logic [13:0]             fill_vmid_q;
  logic                    fill_g_q, fill_tid_q;
  logic                    fill_pg16k_base_q, fill_vs_pg16k_q, fill_g_pg16k_q;

  logic                    fill_idx_pg16k_c;
  logic                    fill_is_sup_c;
  logic [SET_W-1:0]        fill_set_c;
  logic                    fill_set_empty_c;
  logic [SRAM_W-1:0]       fill_pack_c;

  // Unified single-port metadata read signals (shared by inv, fill, S0)
  logic                    inv_sram_re_c;
  logic [SET_W-1:0]        inv_sram_addr_c;
  logic [SET_W-1:0]        s0_set_c;
  logic [SET_W-1:0]        meta_rd_addr_c;
  logic [WAYS-1:0]         meta_rd_valid_c;
  logic [WAYS-1:0]         meta_rd_v_c;
  logic [WAYS-1:0]         meta_rd_g_c;
  logic [2:0]              meta_rd_plru_c;

  assign fill_idx_pg16k_c = ENABLE_PG16K &&
                            (fill_v_i
                             ? ((fill_vs_paged_i && fill_g_paged_i)
                                ? (fill_vs_pg16k_i && fill_g_pg16k_i)
                                : (fill_vs_paged_i ? fill_vs_pg16k_i : fill_g_pg16k_i))
                             : fill_vs_pg16k_i);
  assign fill_is_sup_c    = (fill_pg_sz_i >= PG_SZ_64K) ||
                            ((fill_pg_sz_i == PG_SZ_16K) && !fill_idx_pg16k_c) ||
                            (fill_v_i && fill_vs_paged_i && fill_g_paged_i &&
                             (fill_gpa_i[46:43] != 4'd0));
  assign fill_set_c       = (fill_pg_sz_i == PG_SZ_16K) ? fill_vpn_i[2 +: SET_W]
                                                        : fill_vpn_i[SET_W-1:0];
  // Direct 1-bit lookup on fill_set_c decouples SRAM CEB/WEB from inv_sram_re_c/comb_meta_read
  assign fill_set_empty_c = sram_set_empty_q[fill_set_c];
  logic [191:0] fill_pack192_c;
  assign fill_pack192_c   = pack_sram_w192(
                              fill_vpn_i[46:7], fill_gpa_i[42:0], fill_ppn_i,
                              (fill_pg_sz_i == PG_SZ_16K), fill_g_pg_sz_i,
                              fill_v_i ? fill_vs_paged_i : 1'b1,
                              fill_v_i ? fill_g_paged_i  : 1'b0,
                              fill_va_width_i,
                              fill_v_i ? fill_g_va_width_i : VA_W_39B,
                              fill_asid_i, fill_v_i ? fill_vmid_i : 14'd0,
                              fill_tid_i,
                              ENABLE_PG16K && fill_vs_pg16k_i,
                              ENABLE_PG16K && fill_v_i && fill_g_pg16k_i,
                              fill_perms_i, fill_a_i, fill_d_i, fill_pbmt_i,
                              fill_g_perms_i, fill_g_a_i, fill_g_d_i, fill_g_pbmt_i,
                              (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1 : fill_pmp_valid_i,
                              (!PMP_IN_TLB_EN || !HAS_PMP) ? 3'b111 : fill_pmp_rwx_i,
                              (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b0 : fill_pmp_l_i,
                              (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b0 : fill_pmp_m_i
                            );
  generate
    if (IS_STD_128) begin : g_pack_128
      assign fill_pack_c = fill_pack192_c;
    end else begin : g_pack_small
      assign fill_pack_c = {((fill_pg_sz_i == PG_SZ_16K) ? fill_vpn_i[8:2] : fill_vpn_i[6:0]),
                            fill_pack192_c};
    end
  endgenerate

  // --------------------------------------------------- Pipeline Control Signals
  logic        rsp_valid_q;
  logic        s1_valid_q, s2_valid_q;
  logic        pipe_stall_c;
  assign pipe_stall_c = rsp_valid_q && !rsp_ready_i;

  // Fill ready: blocked during invalidation, during 2-cycle fill write, or when
  // pipeline stall must preserve S1's SRAM Q.
  assign fill_ready_o = (inv_state_q == INV_IDLE) && !invalidate_any_c &&
                        (fill_state_q == FILL_IDLE) && !(pipe_stall_c && s1_valid_q);

  logic fill_sram_direct_we_c, fill_sram_probe_re_c, fill_sram_cmp_c, fill_sram_buf_we_c, fill_sup_do_c;
  assign fill_sup_do_c         = fill_valid_i && fill_ready_o && fill_is_sup_c;
  assign fill_sram_direct_we_c = fill_valid_i && fill_ready_o && !fill_is_sup_c && fill_set_empty_c;
  assign fill_sram_probe_re_c  = fill_valid_i && fill_ready_o && !fill_is_sup_c && !fill_set_empty_c;
  assign fill_sram_cmp_c       = (fill_state_q == FILL_CMP) && (inv_state_q == INV_IDLE) &&
                                 !invalidate_any_c;
  assign fill_sram_buf_we_c    = (fill_state_q == FILL_WR) && (inv_state_q == INV_IDLE) &&
                                 !invalidate_any_c;

  // ------------------------------------------------ 2-Client Round-Robin Arbiter
  logic        arb_last_q;
  logic        s0_can_accept_c;
  logic        s0_grant_c;
  logic        s0_client_c;
  logic [1:0]  s0_req_id_c;
  logic [63:0] s0_va_c;
  logic [1:0]  s0_kind_c, s0_perm_kind_c, s0_priv_c;
  logic        s0_v_c, s0_vs_paged_c, s0_g_paged_c;
  logic [1:0]  s0_va_width_c, s0_g_va_width_c;
  logic [15:0] s0_asid_c;
  logic [13:0] s0_vmid_c;
  logic        s0_tid_c, s0_pg16k_c, s0_g_pg16k_c;
  logic        s0_sum_c, s0_mxr_c, s0_vs_sum_c, s0_vs_mxr_c;
  logic        s0_pbmte_c, s0_vs_pbmte_c, s0_sse_en_c, s0_vs_sse_en_c;
  logic        s0_bypass_pbmt_chk_c;
  logic        s0_idx_pg16k_c;

  assign s0_can_accept_c = (inv_state_q == INV_IDLE) && !invalidate_any_c &&
                           (fill_state_q == FILL_IDLE) &&
                           !(fill_valid_i && !fill_is_sup_c) && !pipe_stall_c;

  always_comb begin : comb_rr_arb
    s0_grant_c  = 1'b0;
    s0_client_c = 1'b0;
    if (s0_can_accept_c) begin
      if (c0_req_valid_i && c1_req_valid_i) begin
        s0_grant_c  = 1'b1;
        s0_client_c = ~arb_last_q;
      end else if (c0_req_valid_i) begin
        s0_grant_c  = 1'b1;
        s0_client_c = 1'b0;
      end else if (c1_req_valid_i) begin
        s0_grant_c  = 1'b1;
        s0_client_c = 1'b1;
      end
    end
  end

  assign c0_req_ready_o = s0_grant_c && (s0_client_c == 1'b0);
  assign c1_req_ready_o = s0_grant_c && (s0_client_c == 1'b1);

  always_comb begin : comb_s0_mux
    if (s0_client_c == 1'b0) begin
      s0_req_id_c          = c0_req_id_i;
      s0_va_c              = c0_va_i;
      s0_kind_c            = c0_kind_i;
      s0_perm_kind_c       = c0_perm_kind_i;
      s0_priv_c            = c0_priv_i;
      s0_v_c               = c0_v_i;
      s0_vs_paged_c        = c0_vs_paged_i;
      s0_g_paged_c         = c0_g_paged_i;
      s0_va_width_c        = c0_va_width_i;
      s0_g_va_width_c      = c0_g_va_width_i;
      s0_asid_c            = c0_asid_i;
      s0_vmid_c            = c0_vmid_i;
      s0_tid_c             = c0_tid_i;
      s0_pg16k_c           = ENABLE_PG16K && c0_pg16k_i;
      s0_g_pg16k_c         = ENABLE_PG16K && c0_g_pg16k_i;
      s0_sum_c             = c0_sum_i;
      s0_mxr_c             = c0_mxr_i;
      s0_vs_sum_c          = c0_vs_sum_i;
      s0_vs_mxr_c          = c0_vs_mxr_i;
      s0_pbmte_c           = c0_pbmte_i;
      s0_vs_pbmte_c        = c0_vs_pbmte_i;
      s0_sse_en_c          = c0_sse_en_i;
      s0_vs_sse_en_c       = c0_vs_sse_en_i;
      s0_bypass_pbmt_chk_c = c0_bypass_pbmt_chk_i;
    end else begin
      s0_req_id_c          = c1_req_id_i;
      s0_va_c              = c1_va_i;
      s0_kind_c            = c1_kind_i;
      s0_perm_kind_c       = c1_perm_kind_i;
      s0_priv_c            = c1_priv_i;
      s0_v_c               = c1_v_i;
      s0_vs_paged_c        = c1_vs_paged_i;
      s0_g_paged_c         = c1_g_paged_i;
      s0_va_width_c        = c1_va_width_i;
      s0_g_va_width_c      = c1_g_va_width_i;
      s0_asid_c            = c1_asid_i;
      s0_vmid_c            = c1_vmid_i;
      s0_tid_c             = c1_tid_i;
      s0_pg16k_c           = ENABLE_PG16K && c1_pg16k_i;
      s0_g_pg16k_c         = ENABLE_PG16K && c1_g_pg16k_i;
      s0_sum_c             = c1_sum_i;
      s0_mxr_c             = c1_mxr_i;
      s0_vs_sum_c          = c1_vs_sum_i;
      s0_vs_mxr_c          = c1_vs_mxr_i;
      s0_pbmte_c           = c1_pbmte_i;
      s0_vs_pbmte_c        = c1_vs_pbmte_i;
      s0_sse_en_c          = c1_sse_en_i;
      s0_vs_sse_en_c       = c1_vs_sse_en_i;
      s0_bypass_pbmt_chk_c = c1_bypass_pbmt_chk_i;
    end
  end

  assign s0_idx_pg16k_c = s0_v_c
                          ? ((s0_vs_paged_c && s0_g_paged_c)
                             ? (s0_pg16k_c && s0_g_pg16k_c)
                             : (s0_vs_paged_c ? s0_pg16k_c : s0_g_pg16k_c))
                          : s0_pg16k_c;
  assign s0_set_c       = s0_idx_pg16k_c ? s0_va_c[14 +: SET_W] : s0_va_c[12 +: SET_W];

  // S0 Parallel 16-entry Superpage Bypass CAM lookup
  logic                 s0_is_gpa_only_c, s0_va_canon_c, s0_bypass_c;
  logic                 s0_sup_hit_c;
  logic [SUP_IDX_W-1:0] s0_sup_idx_c;

  assign s0_bypass_c      = (s0_priv_c == HTLB_PRIV_M) ||
                            (s0_v_c ? (!s0_vs_paged_c && !s0_g_paged_c) : !s0_vs_paged_c);
  assign s0_is_gpa_only_c = s0_v_c && !s0_vs_paged_c && s0_g_paged_c;
  assign s0_va_canon_c    = htlb_va_is_canonical(
                              s0_va_c,
                              s0_is_gpa_only_c ? s0_g_va_width_c : s0_va_width_c,
                              s0_is_gpa_only_c);

  // Balanced binary-tree priority encoder for SUP_ENTRIES (O(log2 SUP_ENTRIES) depth)
  function automatic logic [SUP_IDX_W:0] sup_pri_enc(input logic [SUP_ENTRIES-1:0] vec);
    logic [SUP_ENTRIES-1:0] val_lvl [0:SUP_IDX_W];
    logic [SUP_IDX_W-1:0]   idx_lvl [0:SUP_IDX_W][0:SUP_ENTRIES-1];
    for (int unsigned d = 0; d <= SUP_IDX_W; d++) begin
      val_lvl[d] = {SUP_ENTRIES{1'b0}};
      for (int unsigned i = 0; i < SUP_ENTRIES; i++) begin
        idx_lvl[d][i] = {SUP_IDX_W{1'b0}};
      end
    end
    for (int unsigned i = 0; i < SUP_ENTRIES; i++) begin
      val_lvl[0][i] = vec[i];
      idx_lvl[0][i] = SUP_IDX_W'(i);
    end
    for (int unsigned d = 0; d < SUP_IDX_W; d++) begin
      int unsigned pairs;
      pairs = SUP_ENTRIES >> (d + 1);
      for (int unsigned k = 0; k < pairs; k++) begin
        logic l_v, r_v;
        l_v = val_lvl[d][2 * k];
        r_v = val_lvl[d][2 * k + 1];
        val_lvl[d + 1][k] = l_v | r_v;
        idx_lvl[d + 1][k] = l_v ? idx_lvl[d][2 * k] : idx_lvl[d][2 * k + 1];
      end
    end
    sup_pri_enc = {val_lvl[SUP_IDX_W][0], idx_lvl[SUP_IDX_W][0]};
  endfunction

  always_comb begin : comb_s0_sup_cam
    logic [SUP_ENTRIES-1:0] mvec;
    logic [SUP_IDX_W:0]     enc;
    for (int unsigned i = 0; i < SUP_ENTRIES; i++) begin
      logic ctx_ok;
      if (!sup_valid_q[i] || (sup_v_q[i] != s0_v_c) ||
          (tid_tag_en_i && (sup_tid_q[i] != s0_tid_c))) begin
        ctx_ok = 1'b0;
      end else if (!s0_v_c) begin
        ctx_ok = (sup_va_width_q[i] == s0_va_width_c) &&
                 (!ENABLE_PG16K || (sup_vs_pg16k_q[i] == s0_pg16k_c)) &&
                 (!CHECK_ASID || sup_g_q[i] || (sup_asid_q[i] == s0_asid_c));
      end else begin
        ctx_ok = (!CHECK_VMID || (sup_vmid_q[i] == s0_vmid_c)) &&
                 (sup_vs_paged_q[i] == s0_vs_paged_c) &&
                 (sup_g_paged_q[i]  == s0_g_paged_c) &&
                 (!s0_vs_paged_c || (sup_va_width_q[i] == s0_va_width_c)) &&
                 (!s0_g_paged_c  || (sup_g_va_width_q[i] == s0_g_va_width_c)) &&
                 (!s0_vs_paged_c || !ENABLE_PG16K || (sup_vs_pg16k_q[i] == s0_pg16k_c)) &&
                 (!s0_g_paged_c  || !ENABLE_PG16K || (sup_g_pg16k_q[i]  == s0_g_pg16k_c)) &&
                 (!s0_vs_paged_c || !CHECK_ASID || sup_g_q[i] || (sup_asid_q[i] == s0_asid_c));
      end
      mvec[i] = !s0_bypass_c && (!CHECK_CANON || s0_va_canon_c) && ctx_ok &&
                htlb_vpn_match(sup_vpn_q[i], s0_va_c[58:12], sup_pg_sz_q[i]);
    end
    enc          = sup_pri_enc(mvec);
    s0_sup_hit_c = enc[SUP_IDX_W];
    s0_sup_idx_c = enc[SUP_IDX_W-1:0];
  end

  // ------------------------------------------------ 1RW SRAM Port Mux & Macros
  logic [SRAM_W-1:0] sram_rdata_w  [0:WAYS-1];
  logic [6:0]        sram_vpn_lo_w [0:WAYS-1];
  logic [WAY_W-1:0]  fill_wr_way_c;
  logic              sram_ce_c;
  logic [WAYS-1:0]   sram_we_way_c;
  logic [SET_W-1:0]  sram_addr_c;
  logic [SRAM_W-1:0] sram_wdata_c;

  // Unified 2-level balanced metadata read (mutually exclusive: inv / fill / S0)
  assign meta_rd_addr_c = inv_sram_re_c                    ? inv_sram_addr_c :
                          (fill_valid_i && !fill_is_sup_c) ? fill_set_c      :
                                                             s0_set_c;

  always_comb begin : comb_meta_read
    logic [WAYS-1:0] b_val  [0:META_BANKS-1];
    logic [WAYS-1:0] b_v    [0:META_BANKS-1];
    logic [WAYS-1:0] b_g    [0:META_BANKS-1];
    logic [2:0]      b_plru [0:META_BANKS-1];
    logic [ROW_W-1:0]  row_idx;
    logic [BANK_W-1:0] bank_idx;
    row_idx  = (BANK_SETS  == 1) ? {ROW_W{1'b0}}  : meta_rd_addr_c[ROW_W-1:0];
    bank_idx = (META_BANKS == 1) ? {BANK_W{1'b0}} : meta_rd_addr_c[SET_W-1 -: BANK_W];
    for (int unsigned b = 0; b < META_BANKS; b++) begin
      logic [WAYS-1:0] rv  [0:BANK_SETS-1];
      logic [WAYS-1:0] rvv [0:BANK_SETS-1];
      logic [WAYS-1:0] rg  [0:BANK_SETS-1];
      logic [2:0]      rp  [0:BANK_SETS-1];
      for (int unsigned r = 0; r < BANK_SETS; r++) begin
        rv[r]  = sram_valid_q[b * BANK_SETS + r];
        rvv[r] = sram_v_q[b * BANK_SETS + r];
        rg[r]  = sram_g_q[b * BANK_SETS + r];
        rp[r]  = sram_plru_q[b * BANK_SETS + r];
      end
      b_val[b]  = rv[row_idx];
      b_v[b]    = rvv[row_idx];
      b_g[b]    = rg[row_idx];
      b_plru[b] = rp[row_idx];
    end
    meta_rd_valid_c = b_val[bank_idx];
    meta_rd_v_c     = b_v[bank_idx];
    meta_rd_g_c     = b_g[bank_idx];
    meta_rd_plru_c  = b_plru[bank_idx];
  end

  // Determine fill write way from probed SRAM Q + pre-read metadata (during FILL_CMP)
  logic [2:0] fill_meta_plru_eff_c;
  always_comb begin : comb_fill_way_pick
    logic [WAYS-1:0]  dup_vec, free_vec;
    logic             dup_found, free_found;
    logic [WAY_W-1:0] dup_way, free_way;
    for (int unsigned w = 0; w < WAYS; w++) begin
      logic [15:0] w_asid;
      logic [13:0] w_vmid;
      logic [1:0]  w_va_w, w_g_va_w;
      logic        w_pg16k, w_tid, w_vsp, w_gp, w_vsp16, w_gp16;
      logic        vpn_eq;
      w_asid   = sram_rdata_w[w][55:40];
      w_va_w   = sram_rdata_w[w][57:56];
      w_pg16k  = sram_rdata_w[w][58];
      w_tid    = sram_rdata_w[w][59];
      w_vsp    = sram_rdata_w[w][60];
      w_gp     = sram_rdata_w[w][61];
      w_vsp16  = sram_rdata_w[w][62];
      w_gp16   = sram_rdata_w[w][63];
      w_vmid   = sram_rdata_w[w][141:128];
      w_g_va_w = sram_rdata_w[w][143:142];
      vpn_eq   = (sram_rdata_w[w][39:0] == fill_vpn_hi_q) &&
                 (IS_STD_128 || (sram_vpn_lo_w[w] == fill_vpn_lo_q));
      dup_vec[w] = fill_meta_valid_q[w] &&
                   (fill_meta_v_q[w] == fill_v_q) &&
                   (fill_meta_g_q[w] == fill_g_q) &&
                   (!tid_tag_en_i || (w_tid == fill_tid_q)) &&
                   (w_pg16k == fill_pg16k_base_q) &&
                   (w_vsp == fill_vs_paged_q) && (w_gp == fill_g_paged_q) &&
                   ((fill_v_q && !fill_vs_paged_q) || (w_va_w == fill_va_width_q)) &&
                   (!fill_v_q || (w_vmid == fill_vmid_q)) &&
                   (!fill_v_q || !fill_g_paged_q || (w_g_va_w == fill_g_va_width_q)) &&
                   ((fill_v_q && !fill_vs_paged_q) || fill_g_q || (w_asid == fill_asid_q)) &&
                   ((fill_v_q && !fill_vs_paged_q) || (w_vsp16 == fill_vs_pg16k_q)) &&
                   (!fill_v_q || !fill_g_paged_q || (w_gp16 == fill_g_pg16k_q)) &&
                   vpn_eq;
      free_vec[w] = !fill_meta_valid_q[w];
    end
    dup_found  = 1'b0;
    dup_way    = {WAY_W{1'b0}};
    free_found = 1'b0;
    free_way   = {WAY_W{1'b0}};
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (!dup_found && dup_vec[w]) begin
        dup_found = 1'b1;
        dup_way   = WAY_W'(w);
      end
      if (!free_found && free_vec[w]) begin
        free_found = 1'b1;
        free_way   = WAY_W'(w);
      end
    end
    if (dup_found)       fill_wr_way_c = dup_way;
    else if (free_found) fill_wr_way_c = free_way;
    else                 fill_wr_way_c = plru4_victim(fill_meta_plru_eff_c);
  end

  always_comb begin : comb_inv_sram_ctrl
    inv_sram_re_c   = 1'b0;
    inv_sram_addr_c = {SET_W{1'b0}};
    if (inv_state_q == INV_IDLE) begin
      if (inv_start_single_c) begin
        inv_sram_re_c   = 1'b1;
        inv_sram_addr_c = inv_start_set0_c;
      end else if (inv_start_sweep_c) begin
        inv_sram_re_c   = 1'b1;
        inv_sram_addr_c = {SET_W{1'b0}};
      end
    end else if (inv_state_q == INV_SINGLE_CHK) begin
      if (inv_need_16k_q) begin
        inv_sram_re_c   = 1'b1;
        inv_sram_addr_c = inv_set_16k_q;
      end
    end else if (inv_state_q == INV_SWEEP) begin
      if (!inv_rd_done_q) begin
        inv_sram_re_c   = 1'b1;
        inv_sram_addr_c = inv_rd_set_q;
      end
    end
  end

  logic fill_sram_any_c;
  assign fill_sram_any_c = fill_valid_i && fill_ready_o && !fill_is_sup_c;

  always_comb begin : comb_sram_port_mux
    sram_ce_c     = 1'b0;
    sram_we_way_c = {WAYS{1'b0}};
    sram_addr_c   = {SET_W{1'b0}};
    sram_wdata_c  = {SRAM_W{1'b0}};
    if (inv_sram_re_c) begin
      sram_ce_c   = 1'b1;
      sram_addr_c = inv_sram_addr_c;
    end else if (fill_sram_buf_we_c) begin
      sram_ce_c     = 1'b1;
      sram_we_way_c = fill_wr_way_mask_q;
      sram_addr_c   = fill_sram_addr_q;
      sram_wdata_c  = fill_word_q;
    end else if (fill_sram_any_c) begin
      sram_ce_c        = 1'b1;
      sram_we_way_c[0] = fill_set_empty_c;
      sram_addr_c      = fill_set_c;
      sram_wdata_c     = fill_pack_c;
    end else if (s0_grant_c && !s0_bypass_c) begin
      sram_ce_c   = 1'b1;
      sram_addr_c = s0_set_c;
    end
  end

  // Instantiate 4 parallel ways:
  //   - Production SETS=128 with USE_HARD_SRAM=1 (or USE_ICS55_SRAM_MACROS):
  //     4 ways x 3x `w4_sram_1rw_ics55(128, 64)` = 12 official
  //     `ics55_ecos_sram_128x64_m4_vt2` hard SRAM macros.
  //   - Production SETS=128 with USE_HARD_SRAM=0:
  //     Bit-exact 1-cycle sync-read 1RW 128x192b behavioral array (zero external
  //     ICS55 wrapper dependency for H0 / FPGA / lint builds).
  //   - Formal SETS!=128: behavioral 1-cycle sync-read 1RW array with identical semantics.
`ifdef USE_ICS55_SRAM_MACROS
  localparam bit L2_HARD_SRAM = 1'b1;
`else
  localparam bit L2_HARD_SRAM = USE_HARD_SRAM;
`endif
  generate
    for (genvar w = 0; w < WAYS; w++) begin : g_way
      logic way_ce_c, way_we_c;
      assign way_we_c = sram_we_way_c[w];
      assign way_ce_c = (|sram_we_way_c) ? way_we_c : sram_ce_c;

      if (IS_STD_128 && L2_HARD_SRAM) begin : g_ics55_128
        w4_sram_1rw_ics55 #(
            .DEPTH         (128),
            .DATA_W        (64),
            .USE_HARD_SRAM (1'b1)
        ) u_sram_w0 (
            .clk_i   (clk),
            .ce_i    (way_ce_c),
            .we_i    (way_we_c),
            .wmask_i (8'hFF),
            .addr_i  (sram_addr_c),
            .wdata_i (sram_wdata_c[63:0]),
            .rdata_o (sram_rdata_w[w][63:0])
        );

        w4_sram_1rw_ics55 #(
            .DEPTH         (128),
            .DATA_W        (64),
            .USE_HARD_SRAM (1'b1)
        ) u_sram_w1 (
            .clk_i   (clk),
            .ce_i    (way_ce_c),
            .we_i    (way_we_c),
            .wmask_i (8'hFF),
            .addr_i  (sram_addr_c),
            .wdata_i (sram_wdata_c[127:64]),
            .rdata_o (sram_rdata_w[w][127:64])
        );

        w4_sram_1rw_ics55 #(
            .DEPTH         (128),
            .DATA_W        (64),
            .USE_HARD_SRAM (1'b1)
        ) u_sram_w2 (
            .clk_i   (clk),
            .ce_i    (way_ce_c),
            .we_i    (way_we_c),
            .wmask_i (8'hFF),
            .addr_i  (sram_addr_c),
            .wdata_i (sram_wdata_c[191:128]),
            .rdata_o (sram_rdata_w[w][191:128])
        );
        assign sram_vpn_lo_w[w] = 7'd0;
      end else if (IS_STD_128) begin : g_behav_128
        (* ram_style = "block" *) logic [191:0] mem_q [0:127];
        logic [191:0] rdata_q;
        always_ff @(posedge clk) begin : ff_behav_128_1rw
          if (way_ce_c) begin
            if (way_we_c) mem_q[sram_addr_c] <= sram_wdata_c[191:0];
            else          rdata_q <= mem_q[sram_addr_c];
          end
        end
        assign sram_rdata_w[w]  = rdata_q;
        assign sram_vpn_lo_w[w] = 7'd0;
      end else begin : g_behav_small
        (* ram_style = "block" *) logic [SRAM_W-1:0] mem_q [0:SETS-1];
        logic [SRAM_W-1:0] rdata_q;
        always_ff @(posedge clk) begin : ff_small_1rw
          if (way_ce_c) begin
            if (way_we_c) mem_q[sram_addr_c] <= sram_wdata_c;
            else          rdata_q <= mem_q[sram_addr_c];
          end
        end
        assign sram_rdata_w[w]  = rdata_q;
        assign sram_vpn_lo_w[w] = rdata_q[198:192];
      end
    end
  endgenerate

  // ------------------------------------------------ Invalidation Check on SRAM Q
  logic [WAYS-1:0] inv_kill_ways_c;
  always_comb begin : comb_inv_chk
    logic       inv_set_eq_4k, inv_set_eq_16k;
    logic [6:0] inv_lo_4k, inv_lo_16k;
    inv_kill_ways_c = {WAYS{1'b0}};
    inv_lo_4k       = inv_addr_q[6:0];
    inv_lo_16k      = inv_addr_q[8:2];
    inv_set_eq_4k   = IS_STD_128 && (7'(inv_chk_set_q) == inv_lo_4k);
    inv_set_eq_16k  = IS_STD_128 && (7'(inv_chk_set_q) == inv_lo_16k);
    for (int unsigned w = 0; w < WAYS; w++) begin
      logic [46:0] w_vpn_4k, w_vpn_16k;
      logic [6:0]  w_lo_eff;
      logic [15:0] w_asid;
      logic [13:0] w_vmid;
      logic        w_pg16k, w_tid, w_vsp, w_gp, w_v, w_g;
      logic [2:0]  w_g_pg_sz;
      logic [42:0] w_gpa43;
      logic        va_match_4k, va_match_16k, va_match;
      logic        gvma_vpn_m_4k, gvma_vpn_m_16k, gvma_addr_m;
      w_lo_eff  = IS_STD_128 ? 7'(inv_chk_set_q) : sram_vpn_lo_w[w];
      w_vpn_4k  = {sram_rdata_w[w][39:0], w_lo_eff};
      w_vpn_16k = {sram_rdata_w[w][37:0], w_lo_eff, 2'b00};
      w_asid    = sram_rdata_w[w][55:40];
      w_pg16k   = sram_rdata_w[w][58];
      w_tid     = sram_rdata_w[w][59];
      w_vsp     = sram_rdata_w[w][60];
      w_gp      = sram_rdata_w[w][61];
      w_vmid    = sram_rdata_w[w][141:128];
      w_g_pg_sz = sram_rdata_w[w][146:144];
      w_gpa43   = sram_rdata_w[w][191:149];
      w_v       = inv_meta_v_q[w];
      w_g       = inv_meta_g_q[w];

      va_match_4k  = (sram_rdata_w[w][39:0] == inv_addr_q[46:7]) &&
                     (IS_STD_128 ? inv_set_eq_4k  : (sram_vpn_lo_w[w] == inv_lo_4k));
      va_match_16k = (sram_rdata_w[w][37:0] == inv_addr_q[46:9]) &&
                     (IS_STD_128 ? inv_set_eq_16k : (sram_vpn_lo_w[w] == inv_lo_16k));
      va_match     = w_pg16k ? va_match_16k : va_match_4k;

      gvma_vpn_m_4k  = htlb_vpn_match(w_vpn_4k,  inv_addr_q, w_g_pg_sz);
      gvma_vpn_m_16k = htlb_vpn_match(w_vpn_16k, inv_addr_q, w_g_pg_sz);
      gvma_addr_m    = w_vsp
                       ? ((inv_addr_q[46:43] == 4'd0) &&
                          htlb_gpa43_match(w_gpa43, inv_addr_q[42:0], w_g_pg_sz))
                       : (w_pg16k ? gvma_vpn_m_16k : gvma_vpn_m_4k);

      if (((inv_state_q == INV_SINGLE_CHK) || (inv_state_q == INV_SWEEP)) &&
          inv_meta_valid_q[w]) begin
        case (inv_op_q)
          INV_OP_SFENCE: begin
            if (!w_v &&
                (!inv_has_addr_q || va_match) &&
                (!inv_has_asid_q || (!w_g && (w_asid == inv_asid_q)))) begin
              inv_kill_ways_c[w] = 1'b1;
            end
          end
          INV_OP_VVMA: begin
            if (w_v && (w_vmid == inv_vmid_q) &&
                (!inv_has_addr_q || va_match) &&
                (!inv_has_asid_q || (!w_g && (w_asid == inv_asid_q)))) begin
              inv_kill_ways_c[w] = 1'b1;
            end
          end
          INV_OP_GVMA: begin
            if (w_v &&
                (!inv_has_vmid_q || (w_vmid == inv_vmid_q)) &&
                (!inv_has_addr_q || (w_gp && gvma_addr_m))) begin
              inv_kill_ways_c[w] = 1'b1;
            end
          end
          INV_OP_TID: begin
            if (w_tid == inv_tid_q) begin
              inv_kill_ways_c[w] = 1'b1;
            end
          end
          default: inv_kill_ways_c[w] = 1'b0;
        endcase
      end
    end
  end

  // ------------------------------------------------ Pipeline Stage S1 (Tag Cmp)
  logic                 s1_can_hit_q;
  logic                 s1_client_q;
  logic [1:0]           s1_req_id_q;
  logic [63:0]          s1_va_q;
  logic [1:0]           s1_kind_q, s1_perm_kind_q, s1_priv_q;
  logic                 s1_v_q, s1_vs_paged_q, s1_g_paged_q;
  logic [1:0]           s1_va_width_q, s1_g_va_width_q;
  logic [15:0]          s1_asid_q;
  logic [13:0]          s1_vmid_q;
  logic                 s1_tid_q, s1_pg16k_q, s1_g_pg16k_q, s1_idx_pg16k_q;
  logic                 s1_sum_q, s1_mxr_q, s1_vs_sum_q, s1_vs_mxr_q;
  logic                 s1_pbmte_q, s1_vs_pbmte_q, s1_sse_en_q, s1_vs_sse_en_q;
  logic                 s1_bypass_pbmt_chk_q;
  logic                 s1_non_rv_guest_q, s1_x86_wp_bypass_q, s1_la_mode_q;
  logic                 s1_bypass_q, s1_va_canon_q;
  logic [SET_W-1:0]     s1_set_q;
  logic [39:0]          s1_vpn_hi_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [6:0]           s1_vpn_lo_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [WAYS-1:0]      s1_meta_valid_q;
  logic [WAYS-1:0]      s1_meta_v_q;
  logic [WAYS-1:0]      s1_meta_g_q;
  logic                 s1_sup_hit_q;
  logic [SUP_IDX_W-1:0] s1_sup_idx_q;
  // Latched superpage entry from S0 CAM hit
  logic [46:0] s1_sup_vpn_q, s1_sup_gpa_q;
  logic [43:0] s1_sup_ppn_q;
  logic [2:0]  s1_sup_pg_sz_q, s1_sup_g_pg_sz_q;
  logic        s1_sup_v_q, s1_sup_vs_paged_q, s1_sup_g_paged_q;
  logic [1:0]  s1_sup_va_width_q, s1_sup_g_va_width_q;
  logic [15:0] s1_sup_asid_q;
  logic [13:0] s1_sup_vmid_q;
  logic        s1_sup_g_q, s1_sup_tid_q, s1_sup_vs_pg16k_q, s1_sup_g_pg16k_q;
  logic [3:0]  s1_sup_perms_q, s1_sup_g_perms_q;
  logic        s1_sup_a_q, s1_sup_d_q, s1_sup_g_a_q, s1_sup_g_d_q;
  logic [1:0]  s1_sup_pbmt_q, s1_sup_g_pbmt_q;
  logic        s1_sup_pmp_valid_q, s1_sup_pmp_l_q, s1_sup_pmp_m_q;
  logic [2:0]  s1_sup_pmp_rwx_q;

  logic             s1_sram_hit_c;
  logic [WAY_W-1:0] s1_sram_way_c;
  logic             s1_any_tag_c;
  logic             s1_win_from_sup_c;
  logic [46:0]      s1_win_vpn_c, s1_win_gpa_c;
  logic [43:0]      s1_win_ppn_c;
  logic [2:0]       s1_win_pg_sz_c, s1_win_g_pg_sz_c;
  logic             s1_win_v_c, s1_win_vs_paged_c, s1_win_g_paged_c;
  logic [1:0]       s1_win_va_width_c, s1_win_g_va_width_c;
  logic [15:0]      s1_win_asid_c;
  logic [13:0]      s1_win_vmid_c;
  logic             s1_win_g_c, s1_win_tid_c, s1_win_vs_pg16k_c, s1_win_g_pg16k_c;
  logic [3:0]       s1_win_perms_c, s1_win_g_perms_c;
  logic             s1_win_a_c, s1_win_d_c, s1_win_g_a_c, s1_win_g_d_c;
  logic [1:0]       s1_win_pbmt_c, s1_win_g_pbmt_c;
  logic             s1_win_pmp_valid_c, s1_win_pmp_l_c, s1_win_pmp_m_c;
  logic [2:0]       s1_win_pmp_rwx_c;

  always_comb begin : comb_s1_sram_tag_cmp
    logic [WAYS-1:0] s1_way_hit_vec;
    for (int unsigned w = 0; w < WAYS; w++) begin
      logic [15:0] w_asid;
      logic [13:0] w_vmid;
      logic [1:0]  w_va_w, w_g_va_w;
      logic        w_pg16k, w_tid, w_vsp, w_gp, w_vsp16, w_gp16, w_v, w_g;
      logic        ctx_ok, vpn_eq;
      w_asid   = sram_rdata_w[w][55:40];
      w_va_w   = sram_rdata_w[w][57:56];
      w_pg16k  = sram_rdata_w[w][58];
      w_tid    = sram_rdata_w[w][59];
      w_vsp    = sram_rdata_w[w][60];
      w_gp     = sram_rdata_w[w][61];
      w_vsp16  = sram_rdata_w[w][62];
      w_gp16   = sram_rdata_w[w][63];
      w_vmid   = sram_rdata_w[w][141:128];
      w_g_va_w = sram_rdata_w[w][143:142];
      w_v      = s1_meta_v_q[w];
      w_g      = s1_meta_g_q[w];
      vpn_eq   = (sram_rdata_w[w][39:0] == s1_vpn_hi_q) &&
                 (IS_STD_128 || (sram_vpn_lo_w[w] == s1_vpn_lo_q));

      if (!s1_meta_valid_q[w] || (w_v != s1_v_q) ||
          (w_pg16k != s1_idx_pg16k_q) ||
          (tid_tag_en_i && (w_tid != s1_tid_q))) begin
        ctx_ok = 1'b0;
      end else if (!s1_v_q) begin
        ctx_ok = (w_va_w == s1_va_width_q) &&
                 (!ENABLE_PG16K || (w_vsp16 == s1_pg16k_q)) &&
                 (!CHECK_ASID || w_g || (w_asid == s1_asid_q));
      end else begin
        ctx_ok = (!CHECK_VMID || (w_vmid == s1_vmid_q)) &&
                 (w_vsp == s1_vs_paged_q) &&
                 (w_gp  == s1_g_paged_q) &&
                 (!s1_vs_paged_q || (w_va_w == s1_va_width_q)) &&
                 (!s1_g_paged_q  || (w_g_va_w == s1_g_va_width_q)) &&
                 (!s1_vs_paged_q || !ENABLE_PG16K || (w_vsp16 == s1_pg16k_q)) &&
                 (!s1_g_paged_q  || !ENABLE_PG16K || (w_gp16  == s1_g_pg16k_q)) &&
                 (!s1_vs_paged_q || !CHECK_ASID || w_g || (w_asid == s1_asid_q));
      end

      s1_way_hit_vec[w] = s1_can_hit_q && !invalidate_any_c && !s1_bypass_q &&
                          (!CHECK_CANON || s1_va_canon_q) && ctx_ok && vpn_eq;
    end
    s1_sram_hit_c = 1'b0;
    s1_sram_way_c = {WAY_W{1'b0}};
    for (int unsigned w = 0; w < WAYS; w++) begin
      if (!s1_sram_hit_c && s1_way_hit_vec[w]) begin
        s1_sram_hit_c = 1'b1;
        s1_sram_way_c = WAY_W'(w);
      end
    end
  end

  always_comb begin : comb_s1_win_mux
    logic [191:0] sw;
    sw = sram_rdata_w[s1_sram_way_c][191:0];
    s1_win_from_sup_c = s1_can_hit_q && !invalidate_any_c && s1_sup_hit_q;
    s1_any_tag_c      = s1_win_from_sup_c || s1_sram_hit_c;

    if (s1_win_from_sup_c) begin
      s1_win_vpn_c        = s1_sup_vpn_q;
      s1_win_gpa_c        = s1_sup_gpa_q;
      s1_win_ppn_c        = s1_sup_ppn_q;
      s1_win_pg_sz_c      = s1_sup_pg_sz_q;
      s1_win_g_pg_sz_c    = s1_sup_g_pg_sz_q;
      s1_win_v_c          = s1_sup_v_q;
      s1_win_vs_paged_c   = s1_sup_vs_paged_q;
      s1_win_g_paged_c    = s1_sup_g_paged_q;
      s1_win_va_width_c   = s1_sup_va_width_q;
      s1_win_g_va_width_c = s1_sup_g_va_width_q;
      s1_win_asid_c       = s1_sup_asid_q;
      s1_win_vmid_c       = s1_sup_vmid_q;
      s1_win_g_c          = s1_sup_g_q;
      s1_win_tid_c        = s1_sup_tid_q;
      s1_win_vs_pg16k_c   = s1_sup_vs_pg16k_q;
      s1_win_g_pg16k_c    = s1_sup_g_pg16k_q;
      s1_win_perms_c      = s1_sup_perms_q;
      s1_win_a_c          = s1_sup_a_q;
      s1_win_d_c          = s1_sup_d_q;
      s1_win_pbmt_c       = s1_sup_pbmt_q;
      s1_win_g_perms_c    = s1_sup_g_perms_q;
      s1_win_g_a_c        = s1_sup_g_a_q;
      s1_win_g_d_c        = s1_sup_g_d_q;
      s1_win_g_pbmt_c     = s1_sup_g_pbmt_q;
      s1_win_pmp_valid_c  = s1_sup_pmp_valid_q;
      s1_win_pmp_rwx_c    = s1_sup_pmp_rwx_q;
      s1_win_pmp_l_c      = s1_sup_pmp_l_q;
      s1_win_pmp_m_c      = s1_sup_pmp_m_q;
    end else begin
      s1_win_vpn_c        = unpack_full_vpn(sw[39:0], sw[58], s1_set_q,
                                            sram_vpn_lo_w[s1_sram_way_c]);
      s1_win_gpa_c        = {4'd0, sw[191:149]};
      s1_win_ppn_c        = sw[107:64];
      s1_win_pg_sz_c      = sw[58] ? PG_SZ_16K : PG_SZ_4K;
      s1_win_g_pg_sz_c    = sw[146:144];
      s1_win_v_c          = s1_meta_v_q[s1_sram_way_c];
      s1_win_vs_paged_c   = sw[60];
      s1_win_g_paged_c    = sw[61];
      s1_win_va_width_c   = sw[57:56];
      s1_win_g_va_width_c = sw[143:142];
      s1_win_asid_c       = sw[55:40];
      s1_win_vmid_c       = sw[141:128];
      s1_win_g_c          = s1_meta_g_q[s1_sram_way_c];
      s1_win_tid_c        = sw[59];
      s1_win_vs_pg16k_c   = sw[62];
      s1_win_g_pg16k_c    = sw[63];
      s1_win_perms_c      = sw[111:108];
      s1_win_a_c          = sw[112];
      s1_win_d_c          = sw[113];
      s1_win_pbmt_c       = sw[115:114];
      s1_win_g_perms_c    = sw[119:116];
      s1_win_g_a_c        = sw[120];
      s1_win_g_d_c        = sw[121];
      s1_win_g_pbmt_c     = sw[123:122];
      s1_win_pmp_valid_c  = sw[124];
      s1_win_pmp_rwx_c    = sw[127:125];
      s1_win_pmp_l_c      = sw[147];
      s1_win_pmp_m_c      = sw[148];
    end
  end

  // ----------------------------------------------- Pipeline Stage S2 (Perm+PA)
  logic                 s2_can_hit_q;
  logic                 s2_client_q;
  logic [1:0]           s2_req_id_q;
  logic [63:0]          s2_va_q;
  logic [1:0]           s2_kind_q, s2_perm_kind_q, s2_priv_q;
  logic                 s2_v_q, s2_vs_paged_q, s2_g_paged_q;
  logic                 s2_sum_q, s2_mxr_q, s2_vs_sum_q, s2_vs_mxr_q;
  logic                 s2_pbmte_q, s2_vs_pbmte_q, s2_sse_en_q, s2_vs_sse_en_q;
  logic                 s2_bypass_pbmt_chk_q;
  logic                 s2_non_rv_guest_q, s2_x86_wp_bypass_q, s2_la_mode_q;
  logic [SET_W-1:0]     s2_set_q;
  logic [META_BANKS-1:0] s2_bank_oh_q;
  logic [BANK_SETS-1:0]  s2_row_oh_q;
  logic                 s2_tag_hit_q;
  logic                 s2_from_sup_q;
  logic [WAY_W-1:0]     s2_way_q;
  (* keep = "true" *) logic [WAY_W-1:0] s2_way_b_q [0:META_BANKS-1];
  logic [SUP_IDX_W-1:0] s2_sup_idx_q;
  logic [46:0]          s2_ent_vpn_q, s2_ent_gpa_q;
  logic [43:0]          s2_ent_ppn_q;
  logic [2:0]           s2_ent_pg_sz_q, s2_ent_g_pg_sz_q;
  logic                 s2_ent_v_q, s2_ent_vs_paged_q, s2_ent_g_paged_q;
  logic [1:0]           s2_ent_va_width_q, s2_ent_g_va_width_q;
  logic [15:0]          s2_ent_asid_q;
  logic [13:0]          s2_ent_vmid_q;
  logic                 s2_ent_g_q, s2_ent_tid_q, s2_ent_vs_pg16k_q, s2_ent_g_pg16k_q;
  logic [3:0]           s2_ent_perms_q, s2_ent_g_perms_q;
  logic                 s2_ent_a_q, s2_ent_d_q, s2_ent_g_a_q, s2_ent_g_d_q;
  logic [1:0]           s2_ent_pbmt_q, s2_ent_g_pbmt_q;
  logic                 s2_ent_pmp_valid_q, s2_ent_pmp_l_q, s2_ent_pmp_m_q;
  logic [2:0]           s2_ent_pmp_rwx_q;

  logic [1:0]  s2_eff_perm_kind_c;
  logic        s2_pte_ss_c;
  logic        s2_la_rplv_recheck_c;
  logic        s2_vs_perm_ok_c, s2_g_perm_ok_c, s2_a_ok_c, s2_d_ok_c;
  logic [1:0]  s2_pbmt_c;
  logic        s2_pmp_known_c, s2_pmp_allow_c;
  logic        s2_hit_c, s2_perm_fault_c, s2_miss_c;
  logic [63:0] s2_pa_c;
  logic [4:0]  s2_cause_c;

  assign s2_eff_perm_kind_c   = (s2_perm_kind_q == 2'b11) ? s2_kind_q : s2_perm_kind_q;
  assign s2_pte_ss_c          = !s2_non_rv_guest_q && (!s2_v_q || s2_vs_paged_q) &&
                                (s2_ent_perms_q[3:1] == 3'b010);
  assign s2_la_rplv_recheck_c = s2_la_mode_q && (!s2_v_q || s2_vs_paged_q) &&
                                (s2_priv_q == HTLB_PRIV_S) && s2_ent_perms_q[0];

  always_comb begin : comb_s2_perm
    logic [3:0] eff_perms_v;
    logic       nonrv_wo_ld_deny_v;
    eff_perms_v = {s2_ent_perms_q[3],
                   s2_ent_perms_q[2] | (s2_x86_wp_bypass_q && (s2_priv_q == HTLB_PRIV_S)),
                   s2_ent_perms_q[1:0]};
    nonrv_wo_ld_deny_v = s2_non_rv_guest_q && (s2_eff_perm_kind_c == HTLB_KIND_LOAD) &&
                         (s2_ent_perms_q[3:1] == 3'b010);
    if (!s2_v_q) begin
      s2_vs_perm_ok_c = mosaic_pkg::leaf_perm_ok(eff_perms_v, s2_kind_q,
                                                 s2_eff_perm_kind_c, s2_priv_q,
                                                 s2_sum_q, s2_mxr_q) &&
                        !nonrv_wo_ld_deny_v &&
                        (s2_sse_en_q || !s2_pte_ss_c) &&
                        (s2_bypass_pbmt_chk_q || s2_pbmte_q || (s2_ent_pbmt_q == 2'd0));
      s2_g_perm_ok_c  = 1'b1;
      s2_a_ok_c       = s2_ent_a_q;
      s2_d_ok_c       = !CHECK_DIRTY || (s2_kind_q != HTLB_KIND_STORE) || s2_ent_d_q;
      s2_pbmt_c       = s2_ent_pbmt_q;
    end else begin
      s2_vs_perm_ok_c = !s2_vs_paged_q ||
                        (mosaic_pkg::leaf_perm_ok(eff_perms_v, s2_kind_q,
                                                  s2_eff_perm_kind_c, s2_priv_q,
                                                  s2_vs_sum_q, s2_vs_mxr_q | s2_mxr_q) &&
                         !nonrv_wo_ld_deny_v &&
                         (s2_vs_sse_en_q || !s2_pte_ss_c) &&
                         (s2_bypass_pbmt_chk_q || s2_vs_pbmte_q || (s2_ent_pbmt_q == 2'd0)));
      s2_g_perm_ok_c  = !s2_g_paged_q ||
                        (mosaic_pkg::leaf_perm_ok(s2_ent_g_perms_q, s2_kind_q,
                                                  s2_eff_perm_kind_c, HTLB_PRIV_U,
                                                  1'b0, s2_mxr_q) &&
                         (s2_pbmte_q || (s2_ent_g_pbmt_q == 2'd0)));
      s2_a_ok_c       = (!s2_vs_paged_q || s2_ent_a_q) && (!s2_g_paged_q || s2_ent_g_a_q);
      s2_d_ok_c       = !CHECK_DIRTY || (s2_kind_q != HTLB_KIND_STORE) ||
                        ((!s2_vs_paged_q || s2_ent_d_q) && (!s2_g_paged_q || s2_ent_g_d_q));
      if (s2_non_rv_guest_q && s2_vs_paged_q && s2_g_paged_q) begin
        s2_pbmt_c = htlb_max_pbmt(s2_ent_pbmt_q, s2_ent_g_pbmt_q);
      end else begin
        s2_pbmt_c = (s2_vs_paged_q && (s2_ent_pbmt_q != 2'd0))
                    ? s2_ent_pbmt_q
                    : (s2_g_paged_q ? s2_ent_g_pbmt_q : s2_ent_pbmt_q);
      end
    end
  end

  assign s2_pmp_known_c  = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1 : s2_ent_pmp_valid_q;
  assign s2_pmp_allow_c  = (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1
                         : htlb_pmp_allow(HAS_PMP, s2_ent_pmp_m_q, s2_ent_pmp_l_q,
                                          s2_ent_pmp_rwx_q, s2_kind_q,
                                          s2_eff_perm_kind_c, s2_priv_q);

  assign s2_hit_c        = s2_can_hit_q && !invalidate_any_c && s2_tag_hit_q &&
                           !s2_la_rplv_recheck_c &&
                           s2_vs_perm_ok_c && s2_g_perm_ok_c && s2_a_ok_c && s2_d_ok_c;
  assign s2_perm_fault_c = s2_can_hit_q && !invalidate_any_c && s2_tag_hit_q &&
                           !s2_la_rplv_recheck_c && !s2_vs_perm_ok_c;
  assign s2_miss_c       = !s2_hit_c && !s2_perm_fault_c;
  assign s2_pa_c         = htlb_compose_pa(s2_ent_ppn_q, s2_va_q, s2_ent_pg_sz_q);
  assign s2_cause_c      = s2_perm_fault_c ? htlb_page_cause(s2_kind_q, 1'b0) :
                           (s2_hit_c && s2_pmp_known_c && !s2_pmp_allow_c)
                                           ? htlb_access_cause(s2_kind_q) : 5'd0;

  // Low-fanout banked PLRU read + unified banked metadata write decode
  logic [2:0]            s2_plru_cur_c;
  logic [2:0]            s2_plru_nxt_b_c [0:META_BANKS-1];
  logic                  s2_plru_we_c;
  logic                  inv_chk_we_c;
  logic [META_BANKS-1:0] fill_dir_bank_oh_c;
  logic [BANK_SETS-1:0]  fill_dir_row_oh_c;
  logic                  val_we_any_c;
  logic [META_BANKS-1:0] val_bank_oh_c;
  logic [BANK_SETS-1:0]  val_row_oh_c;
  logic [WAYS-1:0]       val_wdata_c;
  logic                  gv_we_any_c;
  logic [META_BANKS-1:0] gv_bank_oh_c;
  logic [BANK_SETS-1:0]  gv_row_oh_c;
  logic [WAYS-1:0]       gv_way_mask_c;
  logic                  g_wbit_c, v_wbit_c;
  logic [2:0]            fill_plru_wdata_c;

  always_comb begin : comb_s2_plru_read
    logic [2:0] b_p [0:META_BANKS-1];
    s2_plru_cur_c = 3'd0;
    for (int unsigned b = 0; b < META_BANKS; b++) begin
      b_p[b] = 3'd0;
      for (int unsigned r = 0; r < BANK_SETS; r++) begin
        if (s2_row_oh_q[r]) b_p[b] |= sram_plru_q[b * BANK_SETS + r];
      end
      if (s2_bank_oh_q[b]) s2_plru_cur_c |= b_p[b];
    end
  end

  always_comb begin : comb_s2_plru_nxt_b
    for (int unsigned b = 0; b < META_BANKS; b++) begin
      s2_plru_nxt_b_c[b] = plru4_touch(s2_plru_cur_c, s2_way_b_q[b]);
    end
  end
  assign s2_plru_we_c         = !pipe_stall_c && s2_valid_q && s2_hit_c && !s2_from_sup_q;
  assign fill_meta_plru_eff_c = (s2_plru_we_c && (s2_set_q == fill_sram_addr_q))
                                ? plru4_touch(fill_meta_plru_q, s2_way_q)
                                : fill_meta_plru_q;
  assign inv_chk_we_c       = !inv_1cyc_all_c && !inv_1cyc_v0_c && !inv_1cyc_v1_c &&
                              ((inv_state_q == INV_SINGLE_CHK) || (inv_state_q == INV_SWEEP));
  assign fill_dir_bank_oh_c = set_to_bank_oh(fill_set_c);
  assign fill_dir_row_oh_c  = set_to_row_oh(fill_set_c);

  assign val_we_any_c       = inv_chk_we_c || fill_sram_direct_we_c || fill_sram_buf_we_c;
  assign val_bank_oh_c      = inv_chk_we_c          ? inv_chk_bank_oh_q :
                              fill_sram_direct_we_c ? fill_dir_bank_oh_c :
                                                      fill_bank_oh_q;
  assign val_row_oh_c       = inv_chk_we_c          ? inv_chk_row_oh_q  :
                              fill_sram_direct_we_c ? fill_dir_row_oh_c  :
                                                      fill_row_oh_q;
  assign val_wdata_c        = inv_chk_we_c          ? (inv_meta_valid_q & ~inv_kill_ways_c) :
                              fill_sram_direct_we_c ? {{(WAYS-1){1'b0}}, 1'b1} :
                                                      fill_wr_valid_nxt_q;

  assign gv_we_any_c        = fill_sram_direct_we_c || fill_sram_buf_we_c;
  assign gv_bank_oh_c       = fill_sram_direct_we_c ? fill_dir_bank_oh_c : fill_bank_oh_q;
  assign gv_row_oh_c        = fill_sram_direct_we_c ? fill_dir_row_oh_c  : fill_row_oh_q;
  assign gv_way_mask_c      = fill_sram_direct_we_c ? {{(WAYS-1){1'b0}}, 1'b1}
                                                    : fill_wr_way_mask_q;
  assign g_wbit_c           = fill_sram_direct_we_c ? fill_g_i : fill_g_q;
  assign v_wbit_c           = fill_sram_direct_we_c ? fill_v_i : fill_v_q;
  assign fill_plru_wdata_c  = fill_sram_direct_we_c ? plru4_touch(meta_rd_plru_c, 2'd0)
                                                    : fill_wr_plru_nxt_q;

  // Superpage CAM fill slot selection
  logic                 sup_dup_found_c, sup_free_found_c;
  logic [SUP_IDX_W-1:0] sup_dup_idx_c, sup_free_idx_c, sup_fill_idx_c;

  always_comb begin : comb_sup_fill_slot
    logic [SUP_ENTRIES-1:0] dup_vec, free_vec;
    logic [SUP_IDX_W:0]     dup_enc, free_enc;
    for (int unsigned i = 0; i < SUP_ENTRIES; i++) begin
      dup_vec[i] = sup_valid_q[i] &&
                   (sup_v_q[i] == fill_v_i) &&
                   (!tid_tag_en_i || (sup_tid_q[i] == fill_tid_i)) &&
                   (sup_vs_paged_q[i] == (fill_v_i ? fill_vs_paged_i : 1'b1)) &&
                   (sup_g_paged_q[i]  == (fill_v_i ? fill_g_paged_i  : 1'b0)) &&
                   ((fill_v_i && !fill_vs_paged_i) || (sup_va_width_q[i] == fill_va_width_i)) &&
                   (!fill_v_i || !fill_g_paged_i || (sup_g_va_width_q[i] == fill_g_va_width_i)) &&
                   (!fill_v_i || (sup_vmid_q[i] == fill_vmid_i)) &&
                   ((fill_v_i && !fill_vs_paged_i) || fill_g_i || (sup_asid_q[i] == fill_asid_i)) &&
                   (sup_g_q[i] == fill_g_i) &&
                   ((fill_v_i && !fill_vs_paged_i) || (sup_vs_pg16k_q[i] == (ENABLE_PG16K && fill_vs_pg16k_i))) &&
                   (!fill_v_i || !fill_g_paged_i || (sup_g_pg16k_q[i] == (ENABLE_PG16K && fill_g_pg16k_i))) &&
                   (sup_pg_sz_q[i] == fill_pg_sz_i) &&
                   htlb_vpn_match(sup_vpn_q[i], fill_vpn_i, fill_pg_sz_i);
      free_vec[i] = !sup_valid_q[i];
    end
    dup_enc          = sup_pri_enc(dup_vec);
    free_enc         = sup_pri_enc(free_vec);
    sup_dup_found_c  = dup_enc[SUP_IDX_W];
    sup_dup_idx_c    = dup_enc[SUP_IDX_W-1:0];
    sup_free_found_c = free_enc[SUP_IDX_W];
    sup_free_idx_c   = free_enc[SUP_IDX_W-1:0];
    if (sup_dup_found_c)       sup_fill_idx_c = sup_dup_idx_c;
    else if (sup_free_found_c) sup_fill_idx_c = sup_free_idx_c;
    else                       sup_fill_idx_c = sup_plru_victim(sup_plru_q);
  end

  // ------------------------------------------------ Registered Response + State
  logic        rsp_client_q;
  logic [1:0]  rsp_id_q;
  logic        rsp_hit_q, rsp_miss_q, rsp_perm_fault_q, rsp_from_sup_q;
  logic [63:0] rsp_pa_q;
  logic [4:0]  rsp_cause_q;
  logic [1:0]  rsp_pbmt_q;
  logic [3:0]  rsp_perms_q;
  logic        rsp_pte_ss_q, rsp_pmp_known_q, rsp_pmp_allow_q;
  logic [46:0] rsp_ent_vpn_q, rsp_ent_gpa_q;
  logic [43:0] rsp_ent_ppn_q;
  logic [2:0]  rsp_ent_pg_sz_q, rsp_ent_g_pg_sz_q;
  logic        rsp_ent_v_q, rsp_ent_vs_paged_q, rsp_ent_g_paged_q;
  logic [1:0]  rsp_ent_va_width_q, rsp_ent_g_va_width_q;
  logic [15:0] rsp_ent_asid_q;
  logic [13:0] rsp_ent_vmid_q;
  logic        rsp_ent_g_q, rsp_ent_tid_q, rsp_ent_vs_pg16k_q, rsp_ent_g_pg16k_q;
  logic [3:0]  rsp_ent_perms_q, rsp_ent_g_perms_q;
  logic        rsp_ent_a_q, rsp_ent_d_q, rsp_ent_g_a_q, rsp_ent_g_d_q;
  logic [1:0]  rsp_ent_pbmt_q, rsp_ent_g_pbmt_q;
  logic        rsp_ent_pmp_valid_q, rsp_ent_pmp_l_q, rsp_ent_pmp_m_q;
  logic [2:0]  rsp_ent_pmp_rwx_q;

  logic [31:0] hit_ctr_q, sup_hit_ctr_q, miss_ctr_q, fill_ctr_q, sup_fill_ctr_q, sweep_ctr_q;

  always_ff @(posedge clk) begin : ff_l2_stlb
    if (rst) begin
      for (int unsigned s = 0; s < SETS; s++) begin
        sram_valid_q[s] <= {WAYS{1'b0}};
        sram_g_q[s]     <= {WAYS{1'b0}};
        sram_v_q[s]     <= {WAYS{1'b0}};
        sram_plru_q[s]  <= 3'd0;
      end
      sram_set_empty_q <= {SETS{1'b1}};
      has_4k_ent_q   <= 1'b0;
      has_16k_ent_q  <= 1'b0;

      sup_valid_q     <= {SUP_ENTRIES{1'b0}};
      sup_v_q         <= {SUP_ENTRIES{1'b0}};
      sup_vs_paged_q  <= {SUP_ENTRIES{1'b0}};
      sup_g_paged_q   <= {SUP_ENTRIES{1'b0}};
      sup_g_q         <= {SUP_ENTRIES{1'b0}};
      sup_tid_q       <= {SUP_ENTRIES{1'b0}};
      sup_vs_pg16k_q  <= {SUP_ENTRIES{1'b0}};
      sup_g_pg16k_q   <= {SUP_ENTRIES{1'b0}};
      sup_a_q         <= {SUP_ENTRIES{1'b0}};
      sup_d_q         <= {SUP_ENTRIES{1'b0}};
      sup_g_a_q       <= {SUP_ENTRIES{1'b0}};
      sup_g_d_q       <= {SUP_ENTRIES{1'b0}};
      sup_pmp_valid_q <= {SUP_ENTRIES{1'b0}};
      sup_pmp_l_q     <= {SUP_ENTRIES{1'b0}};
      sup_pmp_m_q     <= {SUP_ENTRIES{1'b0}};
      sup_plru_q      <= '0;
      for (int unsigned i = 0; i < SUP_ENTRIES; i++) begin
        sup_va_width_q[i]   <= VA_W_39B;
        sup_g_va_width_q[i] <= VA_W_39B;
        sup_asid_q[i]       <= 16'd0;
        sup_vmid_q[i]       <= 14'd0;
        sup_pg_sz_q[i]      <= PG_SZ_2M;
        sup_g_pg_sz_q[i]    <= PG_SZ_4K;
        sup_vpn_q[i]        <= 47'd0;
        sup_gpa_q[i]        <= 47'd0;
        sup_ppn_q[i]        <= 44'd0;
        sup_perms_q[i]      <= 4'd0;
        sup_pbmt_q[i]       <= 2'd0;
        sup_g_perms_q[i]    <= 4'hF;
        sup_g_pbmt_q[i]     <= 2'd0;
        sup_pmp_rwx_q[i]    <= 3'b111;
      end

      inv_state_q       <= INV_IDLE;
      inv_op_q          <= INV_OP_NONE;
      inv_rd_set_q      <= {SET_W{1'b0}};
      inv_chk_set_q     <= {SET_W{1'b0}};
      inv_chk_bank_oh_q <= {META_BANKS{1'b0}};
      inv_chk_row_oh_q  <= {BANK_SETS{1'b0}};
      inv_meta_valid_q  <= {WAYS{1'b0}};
      inv_meta_v_q      <= {WAYS{1'b0}};
      inv_meta_g_q      <= {WAYS{1'b0}};
      inv_rd_done_q     <= 1'b0;
      inv_need_16k_q    <= 1'b0;
      inv_set_16k_q     <= {SET_W{1'b0}};
      inv_addr_q        <= 47'd0;
      inv_asid_q        <= 16'd0;
      inv_vmid_q        <= 14'd0;
      inv_has_addr_q    <= 1'b0;
      inv_has_asid_q    <= 1'b0;
      inv_has_vmid_q    <= 1'b0;
      inv_tid_q         <= 1'b0;

      fill_state_q      <= FILL_IDLE;
      fill_sram_addr_q  <= {SET_W{1'b0}};
      fill_bank_oh_q    <= {META_BANKS{1'b0}};
      fill_row_oh_q     <= {BANK_SETS{1'b0}};
      fill_word_q       <= {SRAM_W{1'b0}};
      fill_vpn_hi_q     <= 40'd0;
      fill_vpn_lo_q     <= 7'd0;
      fill_meta_valid_q   <= {WAYS{1'b0}};
      fill_meta_v_q       <= {WAYS{1'b0}};
      fill_meta_g_q       <= {WAYS{1'b0}};
      fill_meta_plru_q    <= 3'd0;
      fill_wr_way_mask_q  <= {WAYS{1'b0}};
      fill_wr_valid_nxt_q <= {WAYS{1'b0}};
      fill_wr_plru_nxt_q  <= 3'd0;
      fill_v_q          <= 1'b0;
      fill_vs_paged_q   <= 1'b0;
      fill_g_paged_q    <= 1'b0;
      fill_va_width_q   <= VA_W_39B;
      fill_g_va_width_q <= VA_W_39B;
      fill_asid_q       <= 16'd0;
      fill_vmid_q       <= 14'd0;
      fill_g_q          <= 1'b0;
      fill_tid_q        <= 1'b0;
      fill_pg16k_base_q <= 1'b0;
      fill_vs_pg16k_q   <= 1'b0;
      fill_g_pg16k_q    <= 1'b0;

      arb_last_q        <= 1'b1;
      s1_valid_q        <= 1'b0;
      s1_can_hit_q      <= 1'b0;
      s1_client_q       <= 1'b0;
      s1_req_id_q       <= 2'd0;
      s1_va_q           <= 64'd0;
      s1_kind_q         <= HTLB_KIND_LOAD;
      s1_perm_kind_q    <= 2'b11;
      s1_priv_q         <= HTLB_PRIV_U;
      s1_v_q            <= 1'b0;
      s1_vs_paged_q     <= 1'b0;
      s1_g_paged_q      <= 1'b0;
      s1_va_width_q     <= VA_W_39B;
      s1_g_va_width_q   <= VA_W_39B;
      s1_asid_q         <= 16'd0;
      s1_vmid_q         <= 14'd0;
      s1_tid_q          <= 1'b0;
      s1_pg16k_q        <= 1'b0;
      s1_g_pg16k_q      <= 1'b0;
      s1_idx_pg16k_q    <= 1'b0;
      s1_sum_q          <= 1'b0;
      s1_mxr_q          <= 1'b0;
      s1_vs_sum_q       <= 1'b0;
      s1_vs_mxr_q       <= 1'b0;
      s1_pbmte_q        <= 1'b0;
      s1_vs_pbmte_q     <= 1'b0;
      s1_sse_en_q       <= 1'b0;
      s1_vs_sse_en_q    <= 1'b0;
      s1_bypass_pbmt_chk_q <= 1'b0;
      s1_non_rv_guest_q    <= 1'b0;
      s1_x86_wp_bypass_q   <= 1'b0;
      s1_la_mode_q         <= 1'b0;
      s1_bypass_q          <= 1'b0;
      s1_va_canon_q        <= 1'b0;
      s1_set_q             <= {SET_W{1'b0}};
      s1_vpn_hi_q          <= 40'd0;
      s1_vpn_lo_q          <= 7'd0;
      s1_meta_valid_q      <= {WAYS{1'b0}};
      s1_meta_v_q          <= {WAYS{1'b0}};
      s1_meta_g_q          <= {WAYS{1'b0}};
      s1_sup_hit_q         <= 1'b0;
      s1_sup_idx_q      <= {SUP_IDX_W{1'b0}};
      s1_sup_vpn_q      <= 47'd0;
      s1_sup_gpa_q      <= 47'd0;
      s1_sup_ppn_q      <= 44'd0;
      s1_sup_pg_sz_q    <= PG_SZ_2M;
      s1_sup_g_pg_sz_q  <= PG_SZ_4K;
      s1_sup_v_q        <= 1'b0;
      s1_sup_vs_paged_q <= 1'b0;
      s1_sup_g_paged_q  <= 1'b0;
      s1_sup_va_width_q <= VA_W_39B;
      s1_sup_g_va_width_q <= VA_W_39B;
      s1_sup_asid_q     <= 16'd0;
      s1_sup_vmid_q     <= 14'd0;
      s1_sup_g_q        <= 1'b0;
      s1_sup_tid_q      <= 1'b0;
      s1_sup_vs_pg16k_q <= 1'b0;
      s1_sup_g_pg16k_q  <= 1'b0;
      s1_sup_perms_q    <= 4'd0;
      s1_sup_a_q        <= 1'b0;
      s1_sup_d_q        <= 1'b0;
      s1_sup_pbmt_q     <= 2'd0;
      s1_sup_g_perms_q  <= 4'hF;
      s1_sup_g_a_q      <= 1'b0;
      s1_sup_g_d_q      <= 1'b0;
      s1_sup_g_pbmt_q   <= 2'd0;
      s1_sup_pmp_valid_q <= 1'b0;
      s1_sup_pmp_rwx_q  <= 3'b111;
      s1_sup_pmp_l_q    <= 1'b0;
      s1_sup_pmp_m_q    <= 1'b0;

      s2_valid_q        <= 1'b0;
      s2_can_hit_q      <= 1'b0;
      s2_client_q       <= 1'b0;
      s2_req_id_q       <= 2'd0;
      s2_va_q           <= 64'd0;
      s2_kind_q         <= HTLB_KIND_LOAD;
      s2_perm_kind_q    <= 2'b11;
      s2_priv_q         <= HTLB_PRIV_U;
      s2_v_q            <= 1'b0;
      s2_vs_paged_q     <= 1'b0;
      s2_g_paged_q      <= 1'b0;
      s2_sum_q          <= 1'b0;
      s2_mxr_q          <= 1'b0;
      s2_vs_sum_q       <= 1'b0;
      s2_vs_mxr_q       <= 1'b0;
      s2_pbmte_q        <= 1'b0;
      s2_vs_pbmte_q     <= 1'b0;
      s2_sse_en_q       <= 1'b0;
      s2_vs_sse_en_q    <= 1'b0;
      s2_bypass_pbmt_chk_q <= 1'b0;
      s2_non_rv_guest_q    <= 1'b0;
      s2_x86_wp_bypass_q   <= 1'b0;
      s2_la_mode_q         <= 1'b0;
      s2_set_q             <= {SET_W{1'b0}};
      s2_bank_oh_q         <= {META_BANKS{1'b0}};
      s2_row_oh_q          <= {BANK_SETS{1'b0}};
      s2_tag_hit_q      <= 1'b0;
      s2_from_sup_q     <= 1'b0;
      s2_way_q          <= {WAY_W{1'b0}};
      for (int unsigned b = 0; b < META_BANKS; b++) begin
        s2_way_b_q[b]   <= {WAY_W{1'b0}};
      end
      s2_sup_idx_q      <= {SUP_IDX_W{1'b0}};
      s2_ent_vpn_q      <= 47'd0;
      s2_ent_gpa_q      <= 47'd0;
      s2_ent_ppn_q      <= 44'd0;
      s2_ent_pg_sz_q    <= PG_SZ_4K;
      s2_ent_g_pg_sz_q  <= PG_SZ_4K;
      s2_ent_v_q        <= 1'b0;
      s2_ent_vs_paged_q <= 1'b0;
      s2_ent_g_paged_q  <= 1'b0;
      s2_ent_va_width_q <= VA_W_39B;
      s2_ent_g_va_width_q <= VA_W_39B;
      s2_ent_asid_q     <= 16'd0;
      s2_ent_vmid_q     <= 14'd0;
      s2_ent_g_q        <= 1'b0;
      s2_ent_tid_q      <= 1'b0;
      s2_ent_vs_pg16k_q <= 1'b0;
      s2_ent_g_pg16k_q  <= 1'b0;
      s2_ent_perms_q    <= 4'd0;
      s2_ent_a_q        <= 1'b0;
      s2_ent_d_q        <= 1'b0;
      s2_ent_pbmt_q     <= 2'd0;
      s2_ent_g_perms_q  <= 4'hF;
      s2_ent_g_a_q      <= 1'b0;
      s2_ent_g_d_q      <= 1'b0;
      s2_ent_g_pbmt_q   <= 2'd0;
      s2_ent_pmp_valid_q <= 1'b0;
      s2_ent_pmp_rwx_q  <= 3'b111;
      s2_ent_pmp_l_q    <= 1'b0;
      s2_ent_pmp_m_q    <= 1'b0;

      rsp_valid_q       <= 1'b0;
      rsp_client_q      <= 1'b0;
      rsp_id_q          <= 2'd0;
      rsp_hit_q         <= 1'b0;
      rsp_miss_q        <= 1'b0;
      rsp_perm_fault_q  <= 1'b0;
      rsp_from_sup_q    <= 1'b0;
      rsp_pa_q          <= 64'd0;
      rsp_cause_q       <= 5'd0;
      rsp_pbmt_q        <= 2'd0;
      rsp_perms_q       <= 4'd0;
      rsp_pte_ss_q      <= 1'b0;
      rsp_pmp_known_q   <= 1'b0;
      rsp_pmp_allow_q   <= 1'b1;
      rsp_ent_vpn_q     <= 47'd0;
      rsp_ent_gpa_q     <= 47'd0;
      rsp_ent_ppn_q     <= 44'd0;
      rsp_ent_pg_sz_q   <= PG_SZ_4K;
      rsp_ent_g_pg_sz_q <= PG_SZ_4K;
      rsp_ent_v_q       <= 1'b0;
      rsp_ent_vs_paged_q <= 1'b0;
      rsp_ent_g_paged_q  <= 1'b0;
      rsp_ent_va_width_q <= VA_W_39B;
      rsp_ent_g_va_width_q <= VA_W_39B;
      rsp_ent_asid_q    <= 16'd0;
      rsp_ent_vmid_q    <= 14'd0;
      rsp_ent_g_q       <= 1'b0;
      rsp_ent_tid_q     <= 1'b0;
      rsp_ent_vs_pg16k_q <= 1'b0;
      rsp_ent_g_pg16k_q  <= 1'b0;
      rsp_ent_perms_q   <= 4'd0;
      rsp_ent_a_q       <= 1'b0;
      rsp_ent_d_q       <= 1'b0;
      rsp_ent_pbmt_q    <= 2'd0;
      rsp_ent_g_perms_q <= 4'hF;
      rsp_ent_g_a_q     <= 1'b0;
      rsp_ent_g_d_q     <= 1'b0;
      rsp_ent_g_pbmt_q  <= 2'd0;
      rsp_ent_pmp_valid_q <= 1'b0;
      rsp_ent_pmp_rwx_q <= 3'b111;
      rsp_ent_pmp_l_q   <= 1'b0;
      rsp_ent_pmp_m_q   <= 1'b0;

      hit_ctr_q      <= 32'd0;
      sup_hit_ctr_q  <= 32'd0;
      miss_ctr_q     <= 32'd0;
      fill_ctr_q     <= 32'd0;
      sup_fill_ctr_q <= 32'd0;
      sweep_ctr_q    <= 32'd0;
    end else begin
      // --------------------------------------------------- 1. Unified Banked Metadata Updates
      // Pre-captured metadata on SRAM invalidation read
      if (inv_sram_re_c) begin
        inv_meta_valid_q <= meta_rd_valid_c;
        inv_meta_v_q     <= meta_rd_v_c;
        inv_meta_g_q     <= meta_rd_g_c;
      end

      if (invalidate_any_c) begin
        // Immediate 1-cycle Superpage CAM masked clear
        sup_valid_q <= sup_valid_q & ~sup_kill_c;
        if (PMP_IN_TLB_EN && pmp_csr_flush_i) begin
          sup_pmp_valid_q <= {SUP_ENTRIES{1'b0}};
        end
        // Abort any in-progress 2-cycle SRAM fill so stale entry cannot install
        fill_state_q <= FILL_IDLE;
      end

      // Banked compact metadata array updates (low fanout <= 16 per FF pin)
      for (int unsigned b = 0; b < META_BANKS; b++) begin
        logic val_b_en, gv_b_en, s2p_b_en;
        val_b_en = val_we_any_c && val_bank_oh_c[b];
        gv_b_en  = gv_we_any_c  && gv_bank_oh_c[b];
        s2p_b_en = s2_plru_we_c && s2_bank_oh_q[b];
        for (int unsigned r = 0; r < BANK_SETS; r++) begin
          if (inv_1cyc_all_c) begin
            sram_valid_q[b * BANK_SETS + r]     <= {WAYS{1'b0}};
            sram_set_empty_q[b * BANK_SETS + r] <= 1'b1;
          end else if (inv_1cyc_v0_c) begin
            sram_valid_q[b * BANK_SETS + r]     <= sram_valid_q[b * BANK_SETS + r] & sram_v_q[b * BANK_SETS + r];
          end else if (inv_1cyc_v1_c) begin
            sram_valid_q[b * BANK_SETS + r]     <= sram_valid_q[b * BANK_SETS + r] & ~sram_v_q[b * BANK_SETS + r];
          end else if (val_b_en && val_row_oh_c[r]) begin
            sram_valid_q[b * BANK_SETS + r]     <= val_wdata_c;
          end

          if (gv_b_en && gv_row_oh_c[r]) begin
            sram_set_empty_q[b * BANK_SETS + r] <= 1'b0;
            for (int unsigned w = 0; w < WAYS; w++) begin
              if (gv_way_mask_c[w]) begin
                sram_g_q[b * BANK_SETS + r][w] <= g_wbit_c;
                sram_v_q[b * BANK_SETS + r][w] <= v_wbit_c;
              end
            end
            sram_plru_q[b * BANK_SETS + r] <= fill_plru_wdata_c;
          end else if (s2p_b_en && s2_row_oh_q[r]) begin
            sram_plru_q[b * BANK_SETS + r] <= s2_plru_nxt_b_c[b];
          end
        end
      end

      if (inv_1cyc_all_c) begin
        has_4k_ent_q  <= 1'b0;
        has_16k_ent_q <= 1'b0;
        inv_state_q   <= INV_IDLE;
      end else if (inv_1cyc_v0_c || inv_1cyc_v1_c) begin
        inv_state_q <= INV_IDLE;
      end else if (inv_state_q == INV_IDLE) begin
        if (inv_start_single_c) begin
          inv_state_q       <= INV_SINGLE_CHK;
          inv_op_q          <= inv_start_op_c;
          inv_chk_set_q     <= inv_start_set0_c;
          inv_chk_bank_oh_q <= set_to_bank_oh(inv_start_set0_c);
          inv_chk_row_oh_q  <= set_to_row_oh(inv_start_set0_c);
          inv_need_16k_q    <= inv_start_need16k_c;
          inv_set_16k_q     <= inv_start_set16k_c;
          inv_addr_q        <= inv_start_addr_c;
          inv_asid_q        <= inv_start_asid_c;
          inv_vmid_q        <= inv_start_vmid_c;
          inv_has_addr_q    <= inv_start_has_addr_c;
          inv_has_asid_q    <= inv_start_has_asid_c;
          inv_has_vmid_q    <= 1'b0;
          inv_tid_q         <= 1'b0;
        end else if (inv_start_sweep_c) begin
          inv_state_q       <= INV_SWEEP;
          inv_op_q          <= inv_start_op_c;
          inv_chk_set_q     <= {SET_W{1'b0}};
          inv_chk_bank_oh_q <= set_to_bank_oh({SET_W{1'b0}});
          inv_chk_row_oh_q  <= set_to_row_oh({SET_W{1'b0}});
          inv_rd_set_q      <= (SETS > 1) ? SET_W'(1) : {SET_W{1'b0}};
          inv_rd_done_q     <= (SETS <= 1);
          inv_addr_q        <= inv_start_addr_c;
          inv_asid_q        <= inv_start_asid_c;
          inv_vmid_q        <= inv_start_vmid_c;
          inv_has_addr_q    <= inv_start_has_addr_c;
          inv_has_asid_q    <= inv_start_has_asid_c;
          inv_has_vmid_q    <= inv_start_has_vmid_c;
          inv_tid_q         <= tid_flush_id_i;
          sweep_ctr_q       <= sweep_ctr_q + 32'd1;
        end
      end else if (inv_state_q == INV_SINGLE_CHK) begin
        if (inv_need_16k_q) begin
          inv_chk_set_q     <= inv_set_16k_q;
          inv_chk_bank_oh_q <= set_to_bank_oh(inv_set_16k_q);
          inv_chk_row_oh_q  <= set_to_row_oh(inv_set_16k_q);
          inv_need_16k_q    <= 1'b0;
        end else begin
          inv_state_q <= INV_IDLE;
        end
      end else if (inv_state_q == INV_SWEEP) begin
        if (inv_rd_done_q) begin
          inv_state_q <= INV_IDLE;
        end else begin
          inv_chk_set_q     <= inv_rd_set_q;
          inv_chk_bank_oh_q <= set_to_bank_oh(inv_rd_set_q);
          inv_chk_row_oh_q  <= set_to_row_oh(inv_rd_set_q);
          if (inv_rd_set_q == SET_W'(SETS - 1)) begin
            inv_rd_done_q <= 1'b1;
          end else begin
            inv_rd_set_q <= inv_rd_set_q + SET_W'(1);
          end
        end
      end

      // --------------------------------------------------- 2. Fill Updates
      if (fill_sup_do_c) begin
        sup_valid_q[sup_fill_idx_c]      <= 1'b1;
        sup_v_q[sup_fill_idx_c]          <= fill_v_i;
        sup_vs_paged_q[sup_fill_idx_c]   <= fill_v_i ? fill_vs_paged_i : 1'b1;
        sup_g_paged_q[sup_fill_idx_c]    <= fill_v_i ? fill_g_paged_i  : 1'b0;
        sup_va_width_q[sup_fill_idx_c]   <= fill_va_width_i;
        sup_g_va_width_q[sup_fill_idx_c] <= fill_v_i ? fill_g_va_width_i : VA_W_39B;
        sup_asid_q[sup_fill_idx_c]       <= fill_asid_i;
        sup_vmid_q[sup_fill_idx_c]       <= fill_v_i ? fill_vmid_i : 14'd0;
        sup_g_q[sup_fill_idx_c]          <= fill_g_i;
        sup_tid_q[sup_fill_idx_c]        <= fill_tid_i;
        sup_vs_pg16k_q[sup_fill_idx_c]   <= ENABLE_PG16K && fill_vs_pg16k_i;
        sup_g_pg16k_q[sup_fill_idx_c]    <= ENABLE_PG16K && fill_v_i && fill_g_pg16k_i;
        sup_pg_sz_q[sup_fill_idx_c]      <= fill_pg_sz_i;
        sup_g_pg_sz_q[sup_fill_idx_c]    <= fill_g_pg_sz_i;
        sup_vpn_q[sup_fill_idx_c]        <= fill_vpn_i;
        sup_gpa_q[sup_fill_idx_c]        <= fill_gpa_i;
        sup_ppn_q[sup_fill_idx_c]        <= fill_ppn_i;
        sup_perms_q[sup_fill_idx_c]      <= fill_perms_i;
        sup_a_q[sup_fill_idx_c]          <= fill_a_i;
        sup_d_q[sup_fill_idx_c]          <= fill_d_i;
        sup_pbmt_q[sup_fill_idx_c]       <= fill_pbmt_i;
        sup_g_perms_q[sup_fill_idx_c]    <= fill_g_perms_i;
        sup_g_a_q[sup_fill_idx_c]        <= fill_g_a_i;
        sup_g_d_q[sup_fill_idx_c]        <= fill_g_d_i;
        sup_g_pbmt_q[sup_fill_idx_c]     <= fill_g_pbmt_i;
        sup_pmp_valid_q[sup_fill_idx_c]  <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b1 : fill_pmp_valid_i;
        sup_pmp_rwx_q[sup_fill_idx_c]    <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 3'b111 : fill_pmp_rwx_i;
        sup_pmp_l_q[sup_fill_idx_c]      <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b0 : fill_pmp_l_i;
        sup_pmp_m_q[sup_fill_idx_c]      <= (!PMP_IN_TLB_EN || !HAS_PMP) ? 1'b0 : fill_pmp_m_i;
        sup_plru_q                       <= sup_plru_touch(sup_plru_q, sup_fill_idx_c);
        fill_ctr_q                       <= fill_ctr_q + 32'd1;
        sup_fill_ctr_q                   <= sup_fill_ctr_q + 32'd1;
      end else if (fill_sram_direct_we_c) begin
        if (fill_pg_sz_i == PG_SZ_16K) has_16k_ent_q <= 1'b1;
        else                           has_4k_ent_q  <= 1'b1;
        fill_ctr_q <= fill_ctr_q + 32'd1;
      end else if (fill_sram_probe_re_c) begin
        fill_state_q      <= FILL_CMP;
        fill_sram_addr_q  <= fill_set_c;
        fill_bank_oh_q    <= fill_dir_bank_oh_c;
        fill_row_oh_q     <= fill_dir_row_oh_c;
        fill_word_q       <= fill_pack_c;
        fill_vpn_hi_q     <= (fill_pg_sz_i == PG_SZ_16K) ? {2'b00, fill_vpn_i[46:9]}
                                                         : fill_vpn_i[46:7];
        fill_vpn_lo_q     <= (fill_pg_sz_i == PG_SZ_16K) ? fill_vpn_i[8:2] : fill_vpn_i[6:0];
        fill_meta_valid_q <= meta_rd_valid_c;
        fill_meta_v_q     <= meta_rd_v_c;
        fill_meta_g_q     <= meta_rd_g_c;
        fill_meta_plru_q  <= (s2_plru_we_c && (s2_set_q == fill_set_c))
                             ? plru4_touch(meta_rd_plru_c, s2_way_q)
                             : meta_rd_plru_c;
        fill_v_q          <= fill_v_i;
        fill_vs_paged_q   <= fill_v_i ? fill_vs_paged_i : 1'b1;
        fill_g_paged_q    <= fill_v_i ? fill_g_paged_i  : 1'b0;
        fill_va_width_q   <= fill_va_width_i;
        fill_g_va_width_q <= fill_v_i ? fill_g_va_width_i : VA_W_39B;
        fill_asid_q       <= fill_asid_i;
        fill_vmid_q       <= fill_v_i ? fill_vmid_i : 14'd0;
        fill_g_q          <= fill_g_i;
        fill_tid_q        <= fill_tid_i;
        fill_pg16k_base_q <= (fill_pg_sz_i == PG_SZ_16K);
        fill_vs_pg16k_q   <= ENABLE_PG16K && fill_vs_pg16k_i;
        fill_g_pg16k_q    <= ENABLE_PG16K && fill_v_i && fill_g_pg16k_i;
      end else if (fill_sram_cmp_c) begin
        fill_wr_way_mask_q  <= ({{(WAYS-1){1'b0}}, 1'b1} << fill_wr_way_c);
        fill_wr_valid_nxt_q <= fill_meta_valid_q | ({{(WAYS-1){1'b0}}, 1'b1} << fill_wr_way_c);
        fill_wr_plru_nxt_q  <= plru4_touch(fill_meta_plru_eff_c, fill_wr_way_c);
        fill_state_q        <= FILL_WR;
      end else if (fill_sram_buf_we_c) begin
        if (fill_pg16k_base_q) has_16k_ent_q <= 1'b1;
        else                   has_4k_ent_q  <= 1'b1;
        fill_state_q <= FILL_IDLE;
        fill_ctr_q   <= fill_ctr_q + 32'd1;
      end

      // --------------------------------------------------- 3. Lookup Pipeline
      // Update RR toggle on contested grants so alternating simultaneous bursts
      // achieve true 50/50 anti-starvation fairness between L1I and L1D.
      if (s0_grant_c && c0_req_valid_i && c1_req_valid_i) begin
        arb_last_q <= s0_client_c;
      end

      if (!pipe_stall_c) begin
        // S2 -> Rsp (Cycle T+3 output)
        rsp_valid_q <= s2_valid_q;
        if (s2_valid_q) begin
          rsp_client_q         <= s2_client_q;
          rsp_id_q             <= s2_req_id_q;
          rsp_hit_q            <= s2_hit_c;
          rsp_miss_q           <= s2_miss_c;
          rsp_perm_fault_q     <= s2_perm_fault_c;
          rsp_from_sup_q       <= s2_hit_c && s2_from_sup_q;
          rsp_pa_q             <= s2_pa_c;
          rsp_cause_q          <= s2_cause_c;
          rsp_pbmt_q           <= s2_hit_c ? s2_pbmt_c : 2'd0;
          rsp_perms_q          <= s2_hit_c ? s2_ent_perms_q : 4'd0;
          rsp_pte_ss_q         <= s2_hit_c && s2_pte_ss_c;
          rsp_pmp_known_q      <= s2_hit_c ? s2_pmp_known_c : 1'b0;
          rsp_pmp_allow_q      <= s2_hit_c ? s2_pmp_allow_c : 1'b1;
          rsp_ent_vpn_q        <= s2_ent_vpn_q;
          rsp_ent_gpa_q        <= s2_ent_gpa_q;
          rsp_ent_ppn_q        <= s2_ent_ppn_q;
          rsp_ent_pg_sz_q      <= s2_ent_pg_sz_q;
          rsp_ent_g_pg_sz_q    <= s2_ent_g_pg_sz_q;
          rsp_ent_v_q          <= s2_ent_v_q;
          rsp_ent_vs_paged_q   <= s2_ent_vs_paged_q;
          rsp_ent_g_paged_q    <= s2_ent_g_paged_q;
          rsp_ent_va_width_q   <= s2_ent_va_width_q;
          rsp_ent_g_va_width_q <= s2_ent_g_va_width_q;
          rsp_ent_asid_q       <= s2_ent_asid_q;
          rsp_ent_vmid_q       <= s2_ent_vmid_q;
          rsp_ent_g_q          <= s2_ent_g_q;
          rsp_ent_tid_q        <= s2_ent_tid_q;
          rsp_ent_vs_pg16k_q   <= s2_ent_vs_pg16k_q;
          rsp_ent_g_pg16k_q    <= s2_ent_g_pg16k_q;
          rsp_ent_perms_q      <= s2_ent_perms_q;
          rsp_ent_a_q          <= s2_ent_a_q;
          rsp_ent_d_q          <= s2_ent_d_q;
          rsp_ent_pbmt_q       <= s2_ent_pbmt_q;
          rsp_ent_g_perms_q    <= s2_ent_g_perms_q;
          rsp_ent_g_a_q        <= s2_ent_g_a_q;
          rsp_ent_g_d_q        <= s2_ent_g_d_q;
          rsp_ent_g_pbmt_q     <= s2_ent_g_pbmt_q;
          rsp_ent_pmp_valid_q  <= s2_ent_pmp_valid_q;
          rsp_ent_pmp_rwx_q    <= s2_ent_pmp_rwx_q;
          rsp_ent_pmp_l_q      <= s2_ent_pmp_l_q;
          rsp_ent_pmp_m_q      <= s2_ent_pmp_m_q;

          if (s2_hit_c) begin
            hit_ctr_q <= hit_ctr_q + 32'd1;
            if (s2_from_sup_q) begin
              sup_hit_ctr_q <= sup_hit_ctr_q + 32'd1;
              if (!fill_sup_do_c) begin
                sup_plru_q <= sup_plru_touch(sup_plru_q, s2_sup_idx_q);
              end
            end
          end else if (s2_miss_c) begin
            miss_ctr_q <= miss_ctr_q + 32'd1;
          end
        end

        // S1 -> S2
        s2_valid_q <= s1_valid_q;
        if (s1_valid_q) begin
          s2_can_hit_q         <= s1_can_hit_q && !invalidate_any_c;
          s2_client_q          <= s1_client_q;
          s2_req_id_q          <= s1_req_id_q;
          s2_va_q              <= s1_va_q;
          s2_kind_q            <= s1_kind_q;
          s2_perm_kind_q       <= s1_perm_kind_q;
          s2_priv_q            <= s1_priv_q;
          s2_v_q               <= s1_v_q;
          s2_vs_paged_q        <= s1_vs_paged_q;
          s2_g_paged_q         <= s1_g_paged_q;
          s2_sum_q             <= s1_sum_q;
          s2_mxr_q             <= s1_mxr_q;
          s2_vs_sum_q          <= s1_vs_sum_q;
          s2_vs_mxr_q          <= s1_vs_mxr_q;
          s2_pbmte_q           <= s1_pbmte_q;
          s2_vs_pbmte_q        <= s1_vs_pbmte_q;
          s2_sse_en_q          <= s1_sse_en_q;
          s2_vs_sse_en_q       <= s1_vs_sse_en_q;
          s2_bypass_pbmt_chk_q <= s1_bypass_pbmt_chk_q;
          s2_non_rv_guest_q    <= s1_non_rv_guest_q;
          s2_x86_wp_bypass_q   <= s1_x86_wp_bypass_q;
          s2_la_mode_q         <= s1_la_mode_q;
          s2_set_q             <= s1_set_q;
          s2_bank_oh_q         <= set_to_bank_oh(s1_set_q);
          s2_row_oh_q          <= set_to_row_oh(s1_set_q);
          s2_tag_hit_q         <= s1_any_tag_c;
          s2_from_sup_q        <= s1_win_from_sup_c;
          s2_way_q             <= s1_sram_way_c;
          for (int unsigned b = 0; b < META_BANKS; b++) begin
            s2_way_b_q[b]      <= s1_sram_way_c;
          end
          s2_sup_idx_q         <= s1_sup_idx_q;
          s2_ent_vpn_q         <= s1_win_vpn_c;
          s2_ent_gpa_q         <= s1_win_gpa_c;
          s2_ent_ppn_q         <= s1_win_ppn_c;
          s2_ent_pg_sz_q       <= s1_win_pg_sz_c;
          s2_ent_g_pg_sz_q     <= s1_win_g_pg_sz_c;
          s2_ent_v_q           <= s1_win_v_c;
          s2_ent_vs_paged_q    <= s1_win_vs_paged_c;
          s2_ent_g_paged_q     <= s1_win_g_paged_c;
          s2_ent_va_width_q    <= s1_win_va_width_c;
          s2_ent_g_va_width_q  <= s1_win_g_va_width_c;
          s2_ent_asid_q        <= s1_win_asid_c;
          s2_ent_vmid_q        <= s1_win_vmid_c;
          s2_ent_g_q           <= s1_win_g_c;
          s2_ent_tid_q         <= s1_win_tid_c;
          s2_ent_vs_pg16k_q    <= s1_win_vs_pg16k_c;
          s2_ent_g_pg16k_q     <= s1_win_g_pg16k_c;
          s2_ent_perms_q       <= s1_win_perms_c;
          s2_ent_a_q           <= s1_win_a_c;
          s2_ent_d_q           <= s1_win_d_c;
          s2_ent_pbmt_q        <= s1_win_pbmt_c;
          s2_ent_g_perms_q     <= s1_win_g_perms_c;
          s2_ent_g_a_q         <= s1_win_g_a_c;
          s2_ent_g_d_q         <= s1_win_g_d_c;
          s2_ent_g_pbmt_q      <= s1_win_g_pbmt_c;
          s2_ent_pmp_valid_q   <= s1_win_pmp_valid_c;
          s2_ent_pmp_rwx_q     <= s1_win_pmp_rwx_c;
          s2_ent_pmp_l_q       <= s1_win_pmp_l_c;
          s2_ent_pmp_m_q       <= s1_win_pmp_m_c;
        end

        // S0 -> S1
        s1_valid_q <= s0_grant_c;
        if (s0_grant_c) begin
          s1_can_hit_q         <= !invalidate_any_c;
          s1_client_q          <= s0_client_c;
          s1_req_id_q          <= s0_req_id_c;
          s1_va_q              <= s0_va_c;
          s1_kind_q            <= s0_kind_c;
          s1_perm_kind_q       <= s0_perm_kind_c;
          s1_priv_q            <= s0_priv_c;
          s1_v_q               <= s0_v_c;
          s1_vs_paged_q        <= s0_vs_paged_c;
          s1_g_paged_q         <= s0_g_paged_c;
          s1_va_width_q        <= s0_va_width_c;
          s1_g_va_width_q      <= s0_g_va_width_c;
          s1_asid_q            <= s0_asid_c;
          s1_vmid_q            <= s0_vmid_c;
          s1_tid_q             <= s0_tid_c;
          s1_pg16k_q           <= s0_pg16k_c;
          s1_g_pg16k_q         <= s0_g_pg16k_c;
          s1_idx_pg16k_q       <= s0_idx_pg16k_c;
          s1_sum_q             <= s0_sum_c;
          s1_mxr_q             <= s0_mxr_c;
          s1_vs_sum_q          <= s0_vs_sum_c;
          s1_vs_mxr_q          <= s0_vs_mxr_c;
          s1_pbmte_q           <= s0_pbmte_c;
          s1_vs_pbmte_q        <= s0_vs_pbmte_c;
          s1_sse_en_q          <= s0_sse_en_c;
          s1_vs_sse_en_q       <= s0_vs_sse_en_c;
          s1_bypass_pbmt_chk_q <= s0_bypass_pbmt_chk_c;
          s1_non_rv_guest_q    <= non_rv_guest_i;
          s1_x86_wp_bypass_q   <= x86_wp_bypass_i;
          s1_la_mode_q         <= la_mode_i;
          s1_bypass_q          <= s0_bypass_c;
          s1_va_canon_q        <= s0_va_canon_c;
          s1_set_q             <= s0_set_c;
          s1_vpn_hi_q          <= s0_idx_pg16k_c ? {2'b00, s0_va_c[58:21]} : s0_va_c[58:19];
          s1_vpn_lo_q          <= s0_idx_pg16k_c ? s0_va_c[20:14] : s0_va_c[18:12];
          s1_meta_valid_q      <= meta_rd_valid_c;
          s1_meta_v_q          <= meta_rd_v_c;
          s1_meta_g_q          <= meta_rd_g_c;
          s1_sup_hit_q         <= s0_sup_hit_c;
          s1_sup_idx_q         <= s0_sup_idx_c;
          if (s0_sup_hit_c) begin
            s1_sup_vpn_q         <= sup_vpn_q[s0_sup_idx_c];
            s1_sup_gpa_q         <= sup_gpa_q[s0_sup_idx_c];
            s1_sup_ppn_q         <= sup_ppn_q[s0_sup_idx_c];
            s1_sup_pg_sz_q       <= sup_pg_sz_q[s0_sup_idx_c];
            s1_sup_g_pg_sz_q     <= sup_g_pg_sz_q[s0_sup_idx_c];
            s1_sup_v_q           <= sup_v_q[s0_sup_idx_c];
            s1_sup_vs_paged_q    <= sup_vs_paged_q[s0_sup_idx_c];
            s1_sup_g_paged_q     <= sup_g_paged_q[s0_sup_idx_c];
            s1_sup_va_width_q    <= sup_va_width_q[s0_sup_idx_c];
            s1_sup_g_va_width_q  <= sup_g_va_width_q[s0_sup_idx_c];
            s1_sup_asid_q        <= sup_asid_q[s0_sup_idx_c];
            s1_sup_vmid_q        <= sup_vmid_q[s0_sup_idx_c];
            s1_sup_g_q           <= sup_g_q[s0_sup_idx_c];
            s1_sup_tid_q         <= sup_tid_q[s0_sup_idx_c];
            s1_sup_vs_pg16k_q    <= sup_vs_pg16k_q[s0_sup_idx_c];
            s1_sup_g_pg16k_q     <= sup_g_pg16k_q[s0_sup_idx_c];
            s1_sup_perms_q       <= sup_perms_q[s0_sup_idx_c];
            s1_sup_a_q           <= sup_a_q[s0_sup_idx_c];
            s1_sup_d_q           <= sup_d_q[s0_sup_idx_c];
            s1_sup_pbmt_q        <= sup_pbmt_q[s0_sup_idx_c];
            s1_sup_g_perms_q     <= sup_g_perms_q[s0_sup_idx_c];
            s1_sup_g_a_q         <= sup_g_a_q[s0_sup_idx_c];
            s1_sup_g_d_q         <= sup_g_d_q[s0_sup_idx_c];
            s1_sup_g_pbmt_q      <= sup_g_pbmt_q[s0_sup_idx_c];
            s1_sup_pmp_valid_q   <= sup_pmp_valid_q[s0_sup_idx_c];
            s1_sup_pmp_rwx_q     <= sup_pmp_rwx_q[s0_sup_idx_c];
            s1_sup_pmp_l_q       <= sup_pmp_l_q[s0_sup_idx_c];
            s1_sup_pmp_m_q       <= sup_pmp_m_q[s0_sup_idx_c];
          end
        end
      end else if (invalidate_any_c) begin
        // Even while stalled, poison in-flight pipeline stages so no stale hit survives
        s1_can_hit_q <= 1'b0;
        s2_can_hit_q <= 1'b0;
      end
    end
  end

  assign rsp_valid_o          = rsp_valid_q;
  assign rsp_client_o         = rsp_client_q;
  assign rsp_id_o             = rsp_id_q;
  assign rsp_hit_o            = rsp_hit_q;
  assign rsp_miss_o           = rsp_miss_q;
  assign rsp_perm_fault_o     = rsp_perm_fault_q;
  assign rsp_from_sup_o       = rsp_from_sup_q;
  assign rsp_pa_o             = rsp_pa_q;
  assign rsp_cause_o          = rsp_cause_q;
  assign rsp_pbmt_o           = rsp_pbmt_q;
  assign rsp_perms_o          = rsp_perms_q;
  assign rsp_pte_ss_o         = rsp_pte_ss_q;
  assign rsp_pmp_known_o      = rsp_pmp_known_q;
  assign rsp_pmp_allow_o      = rsp_pmp_allow_q;
  assign rsp_ent_vpn_o        = rsp_ent_vpn_q;
  assign rsp_ent_gpa_o        = rsp_ent_gpa_q;
  assign rsp_ent_ppn_o        = rsp_ent_ppn_q;
  assign rsp_ent_pg_sz_o      = rsp_ent_pg_sz_q;
  assign rsp_ent_g_pg_sz_o    = rsp_ent_g_pg_sz_q;
  assign rsp_ent_v_o          = rsp_ent_v_q;
  assign rsp_ent_vs_paged_o   = rsp_ent_vs_paged_q;
  assign rsp_ent_g_paged_o    = rsp_ent_g_paged_q;
  assign rsp_ent_va_width_o   = rsp_ent_va_width_q;
  assign rsp_ent_g_va_width_o = rsp_ent_g_va_width_q;
  assign rsp_ent_asid_o       = rsp_ent_asid_q;
  assign rsp_ent_vmid_o       = rsp_ent_vmid_q;
  assign rsp_ent_g_o          = rsp_ent_g_q;
  assign rsp_ent_tid_o        = rsp_ent_tid_q;
  assign rsp_ent_vs_pg16k_o   = rsp_ent_vs_pg16k_q;
  assign rsp_ent_g_pg16k_o    = rsp_ent_g_pg16k_q;
  assign rsp_ent_perms_o      = rsp_ent_perms_q;
  assign rsp_ent_a_o          = rsp_ent_a_q;
  assign rsp_ent_d_o          = rsp_ent_d_q;
  assign rsp_ent_pbmt_o       = rsp_ent_pbmt_q;
  assign rsp_ent_g_perms_o    = rsp_ent_g_perms_q;
  assign rsp_ent_g_a_o        = rsp_ent_g_a_q;
  assign rsp_ent_g_d_o        = rsp_ent_g_d_q;
  assign rsp_ent_g_pbmt_o     = rsp_ent_g_pbmt_q;
  assign rsp_ent_pmp_valid_o  = rsp_ent_pmp_valid_q;
  assign rsp_ent_pmp_rwx_o    = rsp_ent_pmp_rwx_q;
  assign rsp_ent_pmp_l_o      = rsp_ent_pmp_l_q;
  assign rsp_ent_pmp_m_o      = rsp_ent_pmp_m_q;

  assign o_inv_busy           = (inv_state_q != INV_IDLE);
  assign o_hit_ctr            = hit_ctr_q;
  assign o_sup_hit_ctr        = sup_hit_ctr_q;
  assign o_miss_ctr           = miss_ctr_q;
  assign o_fill_ctr           = fill_ctr_q;
  assign o_sup_fill_ctr       = sup_fill_ctr_q;
  assign o_sweep_ctr          = sweep_ctr_q;

endmodule : mosaic_l2_stlb

`default_nettype wire
`endif // MOSAIC_L2_STLB_SV_
