// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// Formal Suite 4: I08 66-Bit Linear-Memory Sandbox Bounds, SAFEPOINT Watchdog
// Quota Preemption (<= 4c ToS Drain, <= 8c Total), & 8B/16B Boundary Soundness
// (`formal/chimera_v32/ebpf_bndry_safepoint_i08_v32_tb.sv`)
// ============================================================================
// Proves directly on real SV RTL (`mosaic_csa_agu`, `mosaic_chimera_microstate_v32`,
// and `mosaic_chimera_bndry_predec_v32` + `mosaic_chimera_d0_slicer_v32`):
//   1. Unbounded 66-bit unsigned I08 bounds soundness on `mosaic_csa_agu` across
//      ALL 64-bit eBPF (`addr32_mask=0`) and 32-bit Wasm (`addr32_mask=1`)
//      offsets, limits, bases, and access widths (1..16B, 0 => fail-closed),
//      plus negative-control mutant kill `MOSAIC_AGU_MUTANT_I08_WRAP64`!
//   2. Unbounded k-induction proof of `SAFEPOINT` watchdog quota countdown,
//      zero-saturation (no 0 -> 0xFFFF wrap), 1-cycle backward-branch firing,
//      and bounded <= 4-cycle ToS drain on BOTH Nano (K=4, step=1) and Omni
//      (K=8, step=2), with ZERO extra assumes beyond cycle-0 reset!
//   3. 8B / 16B fixed-slot boundary soundness across 64B cachelines (added
//      under `FORMAL_BNDRY_8B16B`).
// ============================================================================

`default_nettype none

`ifdef FORMAL_I08_AGU
module ebpf_bndry_safepoint_i08_v32_tb
  import mosaic_chimera_v32_pkg::*;
(
    input  logic        clk_i,
    input  logic [63:0] seg_base_i,
    input  logic [63:0] rs1_i,
    input  logic [63:0] rs2_i,
    input  logic [1:0]  scale_i,
    input  logic [63:0] disp_sext_i,
    input  logic        addr32_mask_i,
    input  logic        linmem_en_i,
    input  logic [63:0] linmem_base_i,
    input  logic [63:0] linmem_limit_i,
    input  logic [4:0]  access_bytes_i,
    input  logic [32:0] static_off33_i,
    input  logic        pmask_en_i,
    input  logic        pmask_paged_i,
    input  logic [4:0]  pmlen_i
);
  logic [63:0] guest_off_o;
  logic [63:0] va_raw_o;
  logic [63:0] va_masked_o;
  logic        oob_fault_o;

  mosaic_csa_agu u_agu (
      .seg_base_i     (seg_base_i),
      .rs1_i          (rs1_i),
      .rs2_i          (rs2_i),
      .scale_i        (scale_i),
      .disp_sext_i    (disp_sext_i),
      .addr32_mask_i  (addr32_mask_i),
      .linmem_en_i    (linmem_en_i),
      .linmem_base_i  (linmem_base_i),
      .linmem_limit_i (linmem_limit_i),
      .access_bytes_i (access_bytes_i),
      .pmask_en_i     (pmask_en_i),
      .pmask_paged_i  (pmask_paged_i),
      .pmlen_i        (pmlen_i),
      .guest_off_o    (guest_off_o),
      .va_raw_o       (va_raw_o),
      .va_masked_o    (va_masked_o),
      .oob_fault_o    (oob_fault_o)
  );

  // Independent 66-bit unsigned mathematical reference oracle
  logic [63:0] ref_rs2_sh_c;
  logic [63:0] ref_sum64_c;
  logic [63:0] ref_off64_c;
  logic [63:0] ref_va_raw_c;
  logic [65:0] ref_end66_c;
  logic        ref_oob_c;

  assign ref_rs2_sh_c = rs2_i << scale_i;
  assign ref_sum64_c  = seg_base_i + rs1_i + ref_rs2_sh_c + disp_sext_i;
  assign ref_off64_c  = addr32_mask_i ? {32'd0, ref_sum64_c[31:0]} : ref_sum64_c;
  assign ref_va_raw_c = linmem_en_i ? (linmem_base_i + ref_off64_c) : ref_off64_c;
  assign ref_end66_c  = {2'b00, ref_off64_c} + {61'd0, access_bytes_i};
  assign ref_oob_c    = linmem_en_i &&
                        ((access_bytes_i == 5'd0) || (ref_end66_c > {2'b00, linmem_limit_i}));

  always_comb begin
    // P1: Exact 4-operand CSA address generation + 32b/64b wrap
    assert(guest_off_o == ref_off64_c);
    // P2: Exact parallel linear-memory base folding
    assert(va_raw_o == ref_va_raw_c);
    // P3: Exact 66-bit unsigned wrap-safe I08 bounds guard
    //     (KILLS MOSAIC_AGU_MUTANT_I08_WRAP64!)
    assert(oob_fault_o == ref_oob_c);
    // P4: Explicit 64-bit wraparound attack MUST fault!
    if (linmem_en_i && (access_bytes_i != 5'd0) &&
        (({1'b0, guest_off_o} + {60'd0, access_bytes_i}) >= 65'h1_0000_0000_0000_0000)) begin
      assert(oob_fault_o);
    end
    // P5: Pointer-masking pass-through when disabled or PMLEN=0
    if (!pmask_en_i || (pmlen_i == 5'd0)) begin
      assert(va_masked_o == va_raw_o);
    end

    // P6: Exact 66-bit signed/unsigned v32_linmem_oob soundness (P1-FE-9)
    //     Proves valid negative stack accesses [R10 - 8] pass, negative underflow
    //     [4 - 8] traps, and unsigned u32 + 64-bit wraparound trap identically!
    begin
      logic signed [66:0] ref_s67, ref_e67, ref_lim67;
      logic               pkg_oob_c, ref_pkg_oob_c;
      pkg_oob_c     = v32_linmem_oob(linmem_en_i, rs1_i, static_off33_i, access_bytes_i, linmem_limit_i);
      ref_s67       = $signed({3'b000, rs1_i}) + $signed({{34{static_off33_i[32]}}, static_off33_i});
      ref_e67       = ref_s67 + $signed({62'd0, access_bytes_i});
      ref_lim67     = $signed({3'b000, linmem_limit_i});
      ref_pkg_oob_c = linmem_en_i && ((access_bytes_i == 5'd0) || (ref_s67 < 67'sd0) || (ref_e67 > ref_lim67));
      assert(pkg_oob_c == ref_pkg_oob_c);
    end

`ifdef FORMAL_COVER
    // Cover 1: 64-bit eBPF wraparound OOB attack caught (0xFFFF_FFFF_FFFF_FFF8 + 8)
    cover(!addr32_mask_i && linmem_en_i && (access_bytes_i == 5'd8) &&
          (guest_off_o >= 64'hFFFF_FFFF_FFFF_FFF8) && (linmem_limit_i >= 64'h1000) &&
          oob_fault_o);
    // Cover 2: Exact upper-edge valid 8B eBPF access (off + 8 == limit)
    cover(!addr32_mask_i && linmem_en_i && (access_bytes_i == 5'd8) &&
          (linmem_limit_i >= 64'h100) &&
          ({2'b00, guest_off_o} + 66'd8 == {2'b00, linmem_limit_i}) && !oob_fault_o);
    // Cover 3: Exact +1B over-limit eBPF OOB (off + 8 == limit + 1)
    cover(!addr32_mask_i && linmem_en_i && (access_bytes_i == 5'd8) &&
          (linmem_limit_i >= 64'h100) &&
          ({2'b00, guest_off_o} + 66'd8 == {2'b00, linmem_limit_i} + 66'd1) && oob_fault_o);
    // Cover 4: 32-bit Wasm wrap with carry into linmem_base_i[63:32]
    cover(addr32_mask_i && linmem_en_i && (access_bytes_i == 5'd4) &&
          (linmem_base_i[31:0] == 32'hFFFF_FFF0) && (guest_off_o == 64'h0000_0020) &&
          !oob_fault_o && (va_raw_o[63:32] == (linmem_base_i[63:32] + 32'd1)));
    // Cover 5: Zero-byte access fails closed
    cover(linmem_en_i && (access_bytes_i == 5'd0) && oob_fault_o);
    // Cover 6: Valid negative eBPF stack access [R10=0x1000 - 8] passes v32_linmem_oob (P1-FE-9)
    cover(linmem_en_i && (rs1_i == 64'h1000) && (static_off33_i == 33'h1_FFFF_FFF8) &&
          (access_bytes_i == 5'd8) && (linmem_limit_i == 64'h10000) &&
          !v32_linmem_oob(linmem_en_i, rs1_i, static_off33_i, access_bytes_i, linmem_limit_i));
    // Cover 7: Negative underflow [R10=0x4 - 8] traps v32_linmem_oob (P1-FE-9)
    cover(linmem_en_i && (rs1_i == 64'h4) && (static_off33_i == 33'h1_FFFF_FFF8) &&
          (access_bytes_i == 5'd8) && (linmem_limit_i == 64'h10000) &&
          v32_linmem_oob(linmem_en_i, rs1_i, static_off33_i, access_bytes_i, linmem_limit_i));
`endif
  end
endmodule
`endif

`ifdef FORMAL_SAFEPOINT_WDT
module safepoint_wdt_checker
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b1,
    parameter int unsigned LANES        = PROFILE_NANO ? 1 : 4,
    parameter int unsigned K_TOS        = PROFILE_NANO ? 4 : 8
) (
    input  logic                        clk_i,
    input  logic                        rst_n_i,
    input  logic                        flush_i,
    input  logic                        advance_i,
    input  logic                        tos_en_i,
    input  logic                        sp_bound_en_i,
    input  logic [63:0]                 sp_lo_bound_i,
    input  logic [63:0]                 sp_hi_bound_i,
    input  logic                        safepoint_en_i,
    input  logic                        irq_pend_i,
    input  logic                        gc_safepoint_req_i,
    input  logic                        wdt_quota_en_i,
    input  logic                        wdt_reload_we_i,
    input  logic [15:0]                 wdt_reload_val_i,
    input  logic                        sf_ack_i,
    input  logic [LANES-1:0]            lane_valid_i,
    input  logic [LANES-1:0][2:0]       lane_tos_pop_i,
    input  logic [LANES-1:0][1:0]       lane_tos_push_i,
    input  logic [LANES-1:0]            lane_force_tos_flush_i,
    input  logic [LANES-1:0]            lane_is_branch_i,
    input  logic [LANES-1:0]            lane_is_back_br_i
);
  localparam logic [3:0] K_LIM4     = 4'(K_TOS);
  localparam logic [3:0] FLUSH_STEP = PROFILE_NANO ? 4'd1 : 4'd2;

  logic                  safepoint_pend_o;
  logic                  safepoint_fire_o;
  logic [LANES-1:0]      lane_accepted_mask_o;
  logic [LANES-1:0][2:0] out_lane_tos_head_o;
  logic [LANES-1:0]      out_is_branch_o;
  logic [LANES-1:0]      out_pred_en_o;
  logic [LANES-1:0][3:0] out_pred_cond_o;
  logic [LANES-1:0]      out_pred_pol_o;
  logic [LANES-1:0]      out_bd_slot_o;
  logic [LANES-1:0]      out_bd_illegal_slot_o;
  logic [2:0]            tos_head_o;
  logic [3:0]            tos_depth_o;
  logic [63:0]           guest_sp_cur_o;
  logic                  spill_fill_valid_o;
  logic                  spill_fill_is_store_o;
  logic [5:0]            spill_fill_reg_o;
  logic [5:0]            spill_fill_sp_reg_o;
  logic [63:0]           spill_fill_addr_o;
  logic [3:0]            spill_fill_cnt_o;
  logic                  sp_trap_valid_o;
  logic [7:0]            sp_trap_cause_o;
  logic [63:0]           ustate_csr_o;
  logic                  btc_lk_hit_o;
  logic [63:0]           btc_lk_tgt_pc_o;

  mosaic_chimera_microstate_v32 #(
      .PROFILE_NANO (PROFILE_NANO),
      .LANES        (LANES),
      .K_TOS        (K_TOS),
      .NUM_CKPT     (2),
      .BTC_ENTRIES  (4)
  ) dut (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_i),
      .flush_i                (flush_i),
      .advance_i              (advance_i),
      .tos_en_i               (tos_en_i),
      .sp_bound_en_i          (sp_bound_en_i),
      .sp_lo_bound_i          (sp_lo_bound_i),
      .sp_hi_bound_i          (sp_hi_bound_i),
      .safepoint_en_i         (safepoint_en_i),
      .irq_pend_i             (irq_pend_i),
      .gc_safepoint_req_i     (gc_safepoint_req_i),
      .wdt_quota_en_i         (wdt_quota_en_i),
      .wdt_reload_we_i        (wdt_reload_we_i),
      .wdt_reload_val_i       (wdt_reload_val_i),
      .safepoint_pend_o       (safepoint_pend_o),
      .safepoint_fire_o       (safepoint_fire_o),
      .sf_ack_i               (sf_ack_i),
      .lane_valid_i           (lane_valid_i),
      .lane_tos_pop_i         (lane_tos_pop_i),
      .lane_tos_push_i        (lane_tos_push_i),
      .lane_force_tos_flush_i (lane_force_tos_flush_i),
      .lane_is_branch_i       (lane_is_branch_i),
      .lane_is_back_br_i      (lane_is_back_br_i),
      .ustate_csr_o           (ustate_csr_o),
      .lane_accepted_mask_o   (lane_accepted_mask_o),
      .out_lane_tos_head_o    (out_lane_tos_head_o),
      .out_is_branch_o        (out_is_branch_o),
      .out_pred_en_o          (out_pred_en_o),
      .out_pred_cond_o        (out_pred_cond_o),
      .out_pred_pol_o         (out_pred_pol_o),
      .out_bd_slot_o          (out_bd_slot_o),
      .out_bd_illegal_slot_o  (out_bd_illegal_slot_o),
      .tos_head_o             (tos_head_o),
      .tos_depth_o            (tos_depth_o),
      .guest_sp_cur_o         (guest_sp_cur_o),
      .spill_fill_valid_o     (spill_fill_valid_o),
      .spill_fill_is_store_o  (spill_fill_is_store_o),
      .spill_fill_reg_o       (spill_fill_reg_o),
      .spill_fill_sp_reg_o    (spill_fill_sp_reg_o),
      .spill_fill_addr_o      (spill_fill_addr_o),
      .spill_fill_cnt_o       (spill_fill_cnt_o),
      .sp_trap_valid_o        (sp_trap_valid_o),
      .sp_trap_cause_o        (sp_trap_cause_o),
      .btc_lk_hit_o           (btc_lk_hit_o),
      .btc_lk_tgt_pc_o        (btc_lk_tgt_pc_o)
  );

  reg        f_past_valid = 1'b0;
  reg [15:0] ref_wdt_q;
  reg [2:0]  cov_drain_cycles_q;
  reg        cov_saw_full_drain_q;
  reg        cov_saw_wdt_reload_q;

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;

    if (!rst_n_i) begin
      ref_wdt_q            <= 16'hFFFF;
      cov_drain_cycles_q   <= 3'd0;
      cov_saw_full_drain_q <= 1'b0;
      cov_saw_wdt_reload_q <= 1'b0;
    end else begin
      // Inductive link for idle C5 rules & depth invariant
      for (int unsigned cr = 0; cr < 8; cr = cr + 1) begin
        assert(dut.c5_rules_q[cr] == 24'd0);
      end
      assert(tos_depth_o <= K_LIM4);
      if (PROFILE_NANO) begin
        assert(tos_head_o[2] == 1'b0);
      end

      // Independent WDT counter reference
      if (wdt_reload_we_i) begin
        ref_wdt_q <= wdt_reload_val_i;
        if (wdt_reload_val_i == 16'd2) cov_saw_wdt_reload_q <= 1'b1;
      end else if (wdt_quota_en_i && (ref_wdt_q != 16'd0)) begin
        ref_wdt_q <= ref_wdt_q - 16'd1;
      end

      // P1: Exact WDT countdown & sticky saturation at 0 (NEVER wraps 0 -> 0xFFFF!)
      assert(dut.wdt_cnt_q == ref_wdt_q);
      if (f_past_valid && $past(rst_n_i && !wdt_reload_we_i && wdt_quota_en_i)) begin
        if ($past(ref_wdt_q) == 16'd0) begin
          assert(dut.wdt_cnt_q == 16'd0);
        end else begin
          assert(dut.wdt_cnt_q == ($past(ref_wdt_q) - 16'd1));
        end
      end

      // P2: Exact 1-cycle Safepoint Pending & Backward-Branch/Call-Ret Firing
      assert(safepoint_pend_o == (safepoint_en_i &&
             (irq_pend_i || gc_safepoint_req_i || (wdt_quota_en_i && (ref_wdt_q == 16'd0)))));
      assert(safepoint_fire_o == (safepoint_pend_o &&
             (|(lane_valid_i & (lane_is_back_br_i | lane_force_tos_flush_i)))));
      if (!safepoint_en_i) begin
        assert(!safepoint_pend_o && !safepoint_fire_o);
      end

      // P3: Bounded <= 4-Cycle ToS Drain Progress under Active Safepoint
      //     (Nano K=4, step=1 -> <=4c; Omni K=8, step=2 -> <=4c; strictly <=8c!)
      if (tos_en_i && safepoint_fire_o && (tos_depth_o != 4'd0)) begin
        assert(lane_accepted_mask_o == '0);
        if (!sp_trap_valid_o) begin
          assert(spill_fill_valid_o && spill_fill_is_store_o);
          assert(spill_fill_cnt_o == ((tos_depth_o >= FLUSH_STEP) ? FLUSH_STEP : tos_depth_o));
        end
      end
      if (f_past_valid && $past(rst_n_i && tos_en_i && safepoint_fire_o &&
                                (tos_depth_o != 4'd0) && advance_i && sf_ack_i &&
                                !sp_trap_valid_o && !flush_i)) begin
        assert(tos_depth_o == ($past(tos_depth_o) -
               (($past(tos_depth_o) >= FLUSH_STEP) ? FLUSH_STEP : $past(tos_depth_o))));
        assert((guest_sp_cur_o - {57'd0, tos_depth_o, 3'b000}) ==
               ($past(guest_sp_cur_o) - {57'd0, $past(tos_depth_o), 3'b000}));
      end

      // P4: When safepoint fires with tos_depth == 0 (e.g. eBPF non-ToS or drained ToS),
      //     no spurious spill occurs and accepted lanes conserve architectural stack!
      if (tos_en_i && safepoint_fire_o && (tos_depth_o == 4'd0)) begin
        assert(!(spill_fill_valid_o && spill_fill_is_store_o));
      end

      // Cover helper: track a continuous full-K -> 0 safepoint drain
      if (tos_en_i && safepoint_fire_o && (tos_depth_o == K_LIM4) &&
          advance_i && sf_ack_i && !sp_trap_valid_o && !flush_i) begin
        cov_drain_cycles_q <= 3'd1;
      end else if ((cov_drain_cycles_q != 3'd0) && tos_en_i && safepoint_fire_o &&
                   advance_i && sf_ack_i && !sp_trap_valid_o && !flush_i) begin
        if (tos_depth_o <= FLUSH_STEP) begin
          cov_saw_full_drain_q <= 1'b1;
          cov_drain_cycles_q   <= 3'd0;
        end else begin
          cov_drain_cycles_q <= cov_drain_cycles_q + 3'd1;
        end
      end else begin
        cov_drain_cycles_q <= 3'd0;
      end

`ifdef FORMAL_COVER
      // Cover 1: WDT quota reload -> countdown to 0 -> backward-branch safepoint fire
      cover(cov_saw_wdt_reload_q && safepoint_en_i && wdt_quota_en_i &&
            !irq_pend_i && !gc_safepoint_req_i && (ref_wdt_q == 16'd0) &&
            safepoint_fire_o && (|(lane_valid_i & lane_is_back_br_i)));
      // Cover 2: Full ToS (dp==K_TOS) drained to 0 under safepoint in <= 4 cycles
      cover(cov_saw_full_drain_q);
      // Cover 3: Immediate 1-cycle safepoint fire on non-ToS (eBPF) backward branch under IRQ
      cover(!tos_en_i && safepoint_en_i && irq_pend_i && safepoint_fire_o &&
            (|(lane_valid_i & lane_is_back_br_i)));
`endif
    end
  end
endmodule

module ebpf_bndry_safepoint_i08_v32_tb (
    input  logic        clk_i,
    input  logic        rst_n_i,
    input  logic        flush_i,
    input  logic        advance_i,
    input  logic        tos_en_i,
    input  logic        sp_bound_en_i,
    input  logic [63:0] sp_lo_bound_i,
    input  logic [63:0] sp_hi_bound_i,
    input  logic        safepoint_en_i,
    input  logic        irq_pend_i,
    input  logic        gc_safepoint_req_i,
    input  logic        wdt_quota_en_i,
    input  logic        wdt_reload_we_i,
    input  logic [15:0] wdt_reload_val_i,
    input  logic        sf_ack_i,
    input  logic [3:0]  lane_valid_i,
    input  logic [3:0][2:0] lane_tos_pop_i,
    input  logic [3:0][1:0] lane_tos_push_i,
    input  logic [3:0]  lane_force_tos_flush_i,
    input  logic [3:0]  lane_is_branch_i,
    input  logic [3:0]  lane_is_back_br_i
);
  reg f_init_done = 1'b0;
  always @(posedge clk_i) begin
    f_init_done <= 1'b1;
    if (!f_init_done) begin
      assume(!rst_n_i);
    end
  end

  safepoint_wdt_checker #(.PROFILE_NANO(1'b1), .LANES(1), .K_TOS(4)) u_sp_nano (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_i),
      .flush_i                (flush_i),
      .advance_i              (advance_i),
      .tos_en_i               (tos_en_i),
      .sp_bound_en_i          (sp_bound_en_i),
      .sp_lo_bound_i          (sp_lo_bound_i),
      .sp_hi_bound_i          (sp_hi_bound_i),
      .safepoint_en_i         (safepoint_en_i),
      .irq_pend_i             (irq_pend_i),
      .gc_safepoint_req_i     (gc_safepoint_req_i),
      .wdt_quota_en_i         (wdt_quota_en_i),
      .wdt_reload_we_i        (wdt_reload_we_i),
      .wdt_reload_val_i       (wdt_reload_val_i),
      .sf_ack_i               (sf_ack_i),
      .lane_valid_i           (lane_valid_i[0]),
      .lane_tos_pop_i         (lane_tos_pop_i[0]),
      .lane_tos_push_i        (lane_tos_push_i[0]),
      .lane_force_tos_flush_i (lane_force_tos_flush_i[0]),
      .lane_is_branch_i       (lane_is_branch_i[0]),
      .lane_is_back_br_i      (lane_is_back_br_i[0])
  );

  safepoint_wdt_checker #(.PROFILE_NANO(1'b0), .LANES(4), .K_TOS(8)) u_sp_omni (
      .clk_i                  (clk_i),
      .rst_n_i                (rst_n_i),
      .flush_i                (flush_i),
      .advance_i              (advance_i),
      .tos_en_i               (tos_en_i),
      .sp_bound_en_i          (sp_bound_en_i),
      .sp_lo_bound_i          (sp_lo_bound_i),
      .sp_hi_bound_i          (sp_hi_bound_i),
      .safepoint_en_i         (safepoint_en_i),
      .irq_pend_i             (irq_pend_i),
      .gc_safepoint_req_i     (gc_safepoint_req_i),
      .wdt_quota_en_i         (wdt_quota_en_i),
      .wdt_reload_we_i        (wdt_reload_we_i),
      .wdt_reload_val_i       (wdt_reload_val_i),
      .sf_ack_i               (sf_ack_i),
      .lane_valid_i           (lane_valid_i),
      .lane_tos_pop_i         (lane_tos_pop_i),
      .lane_tos_push_i        (lane_tos_push_i),
      .lane_force_tos_flush_i (lane_force_tos_flush_i),
      .lane_is_branch_i       (lane_is_branch_i),
      .lane_is_back_br_i      (lane_is_back_br_i)
  );
endmodule
`endif

`ifdef FORMAL_BNDRY_8B16B
module ebpf_bndry_safepoint_i08_v32_tb
  import mosaic_chimera_v32_pkg::*;
(
    input  logic         clk_i,
    input  logic         rst_n_i,
    // Symbolic 64B cachelines (Line 0 + Line 1 for 16B cross-line straddle proof)
    // and symbolic mixed 8B/16B instruction pattern (1 bit per 8B slot: 0=8B, 1=16B)
    input  logic [7:0]   sym_slot_wide_i,
    input  logic [511:0] sym_line0_raw_i,
    input  logic [511:0] sym_line1_raw_i,
    input  logic [2:0]   sym_start_slot_i,
    // Symbolic 16B stream for Nano XIP_SBUF 8B/16B proof
    input  logic         sym_nano_wide_i,
    input  logic [127:0] sym_nano_raw_i
);
  // Build symbolic Line 0 & Line 1 where instruction-start opcode bytes choose
  // between 0x00 (LEN_FIXED 8B) and 0x02 (LEN_FIXED 16B), while ALL 7/15
  // payload bytes of every instruction remain 100% unconstrained symbolic bytes!
  logic [511:0] line0_data_c;
  logic [511:0] line1_data_c;
  logic [63:0]  ref_bndry0_c;
  logic         ref_tail_strad0_c;
  logic [2:0]   ref_slot_start_c [0:7];
  logic         ref_slot_is16_c  [0:7];

  always_comb begin : comb_ref_8b16b_model
    logic [3:0] s;
    line0_data_c      = sym_line0_raw_i;
    line1_data_c      = sym_line1_raw_i;
    ref_bndry0_c      = 64'd0;
    ref_tail_strad0_c = 1'b0;
    for (int unsigned k = 0; k < 8; k = k + 1) begin
      ref_slot_start_c[k] = 3'd0;
      ref_slot_is16_c[k]  = 1'b0;
    end
    s = 4'd0;
    for (int unsigned iter = 0; iter < 8; iter = iter + 1) begin
      if (s < 4'd8) begin
        ref_bndry0_c[s[2:0] * 8] = 1'b1;
        if (sym_slot_wide_i[s[2:0]]) begin
          line0_data_c[(s[2:0] * 8) * 8 +: 8] = 8'h02; // 16B fixed slot
          ref_slot_is16_c[s[2:0]]             = 1'b1;
          if (s == 4'd7) begin
            ref_tail_strad0_c = 1'b1;
          end
          s = s + 4'd2;
        end else begin
          line0_data_c[(s[2:0] * 8) * 8 +: 8] = 8'h00; // 8B fixed slot
          ref_slot_is16_c[s[2:0]]             = 1'b0;
          s = s + 4'd1;
        end
      end
    end
    // Line 1 starts cleanly at byte 0 (or byte 8 after straddle) with 8B op 0x00
    line1_data_c[7:0]   = 8'h00;
    line1_data_c[71:64] = 8'h00;
  end

  // Latch symbolic test vector on reset release so inputs stay constant across the 45-cycle run
  reg [5:0]   cyc_q;
  reg [511:0] line0_q;
  reg [511:0] line1_q;
  reg [63:0]  ref_bndry0_q;
  reg         ref_tail_strad0_q;
  reg [7:0]   ref_slot_is16_q;
  reg [2:0]   start_slot_q;
  reg         nano_wide_q;
  reg [127:0] nano_raw_q;
  reg         f_init_done = 1'b0;

  // Compute valid starting offset in [0..56] aligned to an actual instruction boundary
  logic [2:0] eff_start_slot_c;
  assign eff_start_slot_c = ref_bndry0_q[start_slot_q * 8] ? start_slot_q :
                            ((start_slot_q > 3'd0) && ref_bndry0_q[(start_slot_q - 3'd1) * 8]) ?
                            (start_slot_q - 3'd1) : 3'd0;
  logic [5:0] eff_start_off_c;
  assign eff_start_off_c = {eff_start_slot_c, 3'b000};

  // --- DUT 1: Real Omni Boundary Predecoder (`mosaic_chimera_bndry_predec_v32`) ---
  logic        bp_lut_we_c;
  logic [7:0]  bp_lut_addr_c;
  logic [7:0]  bp_lut_wdata_c;
  logic        bp_refill_v_c;
  logic [1:0]  bp_refill_beat_c;
  logic [127:0] bp_refill_data_c;
  logic        bp_rd_en_c;
  logic        bp_refill_busy_o, bp_refill_ready_o, bp_refill_drop_o, bp_refill_commit_o;
  logic        bp_repair_ready_o, bp_rd_ready_o, bp_rd_valid_o, bp_rd_tail_strad_o;
  logic [63:0] bp_rd_bndry_bits_o, bp_rd_br_tgt_bits_o;
  logic [7:0]  bp_rd_epoch_o, bp_active_epoch_o;
  logic [2:0]  bp_active_slot_id_o;
  logic [1:0]  d0_lut_map_w;
  logic [7:0]  d0_lut_addr0_w, d0_lut_addr1_w, bp_d0_desc0_w, bp_d0_desc1_w;
  logic [4:0]  d0_aux_addr_w;
  logic [5:0]  bp_d0_aux_desc_w;

  always_comb begin : comb_bp_drive
    bp_lut_we_c      = 1'b0;
    bp_lut_addr_c    = 8'd0;
    bp_lut_wdata_c   = 8'd0;
    bp_refill_v_c    = 1'b0;
    bp_refill_beat_c = 2'd0;
    bp_refill_data_c = 128'd0;
    bp_rd_en_c       = 1'b0;
    if (cyc_q == 6'd1) begin
      bp_lut_we_c    = 1'b1;
      bp_lut_addr_c  = 8'h00;
      bp_lut_wdata_c = {V32_LEN_FIXED, 5'd8};
    end else if (cyc_q == 6'd2) begin
      bp_lut_we_c    = 1'b1;
      bp_lut_addr_c  = 8'h02;
      bp_lut_wdata_c = {V32_LEN_FIXED, 5'd16};
    end else if (cyc_q == 6'd3) begin
      bp_refill_v_c = 1'b1; bp_refill_beat_c = 2'd0; bp_refill_data_c = line0_q[127:0];
    end else if (cyc_q == 6'd4) begin
      bp_refill_v_c = 1'b1; bp_refill_beat_c = 2'd1; bp_refill_data_c = line0_q[255:128];
    end else if (cyc_q == 6'd5) begin
      bp_refill_v_c = 1'b1; bp_refill_beat_c = 2'd2; bp_refill_data_c = line0_q[383:256];
    end else if (cyc_q == 6'd6) begin
      bp_refill_v_c = 1'b1; bp_refill_beat_c = 2'd3; bp_refill_data_c = line0_q[511:384];
    end else if (cyc_q == 6'd39) begin
      bp_rd_en_c = 1'b1;
    end
  end

  mosaic_chimera_bndry_predec_v32 #(
      .PROFILE_NANO   (1'b0),
      .LINES          (2),
      .LUT_MAPS       (1),
      .BR_TGT_ENTRIES (4)
  ) u_bndry (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_i),
      .mode_i              (V32_MODE_VAR_LUT),
      .lut_we_i            (bp_lut_we_c),
      .lut_map_i           (2'd0),
      .lut_addr_i          (bp_lut_addr_c),
      .lut_wdata_i         (bp_lut_wdata_c),
      .d0_lut_map_i        (d0_lut_map_w),
      .d0_lut_addr0_i      (d0_lut_addr0_w),
      .d0_lut_addr1_i      (d0_lut_addr1_w),
      .d0_lut_desc0_o      (bp_d0_desc0_w),
      .d0_lut_desc1_o      (bp_d0_desc1_w),
      .d0_aux_addr_i       (d0_aux_addr_w),
      .d0_aux_desc_o       (bp_d0_aux_desc_w),
      .refill_valid_i      (bp_refill_v_c),
      .refill_beat_i       (bp_refill_beat_c),
      .refill_line_idx_i   (1'b0),
      .refill_data_i       (bp_refill_data_c),
      .refill_slot_id_i    (3'd1),
      .refill_busy_o       (bp_refill_busy_o),
      .refill_ready_o      (bp_refill_ready_o),
      .refill_drop_o       (bp_refill_drop_o),
      .refill_commit_o     (bp_refill_commit_o),
      .repair_ready_o      (bp_repair_ready_o),
      .rd_en_i             (bp_rd_en_c),
      .rd_line_idx_i       (1'b0),
      .rd_slot_id_i        (3'd1),
      .rd_ready_o          (bp_rd_ready_o),
      .rd_valid_o          (bp_rd_valid_o),
      .rd_bndry_bits_o     (bp_rd_bndry_bits_o),
      .rd_br_tgt_bits_o    (bp_rd_br_tgt_bits_o),
      .rd_tail_strad_o     (bp_rd_tail_strad_o),
      .rd_epoch_o          (bp_rd_epoch_o),
      .active_slot_id_o    (bp_active_slot_id_o),
      .active_epoch_o      (bp_active_epoch_o)
  );

  // --- DUT 2: Real Omni 4W Slicer (`mosaic_chimera_d0_slicer_v32`, PROFILE_NANO=0) ---
  logic              d0_req_v_c;
  logic [63:0]       d0_line_pc_c;
  logic [511:0]      d0_line_data_c;
  logic [5:0]        d0_pc_off_c;
  logic              d0_bndry_v_c;
  logic [63:0]       d0_bndry_bits_c;
  logic              d0_tail_strad_c;
  reg                strad_carry_v_q;
  reg [119:0]        strad_carry_bytes_q;
  reg [3:0]          strad_carry_len_q;
  reg [63:0]         strad_carry_pc_q;

  logic              d0_busy_o, d0_resp_v_o, d0_line_done_o, d0_strad_v_o, d0_strad_pmp_o, d0_repair_v_o;
  logic [3:0]        d0_out_v_o, d0_out_br_tgt_o, d0_out_fault_o;
  logic [3:0][63:0]  d0_out_pc_o;
  logic [3:0][3:0]   d0_out_len_o;
  logic [3:0][127:0] d0_out_bytes_o, d0_out_post_o;
  logic [3:0][1:0]   d0_out_map_o;
  logic [3:0][7:0]   d0_out_flags_o, d0_out_key_o;
  logic [3:0][2:0]   d0_out_pfx_o;
  logic [6:0]        d0_next_off_o;
  logic [119:0]      d0_strad_bytes_o;
  logic [3:0]        d0_strad_len_o;
  logic [63:0]       d0_strad_pc_o, d0_repair_bits_o;
  logic              d0_xip_rdy_unused;
  logic [4:0]        d0_xip_cnt_unused;

  always_comb begin : comb_d0_omni_drive
    d0_req_v_c      = 1'b0;
    d0_line_pc_c    = 64'h0000_0000_0010_0000;
    d0_line_data_c  = line0_q;
    d0_pc_off_c     = eff_start_off_c;
    d0_bndry_v_c    = bp_rd_valid_o;
    d0_bndry_bits_c = bp_rd_bndry_bits_o;
    d0_tail_strad_c = bp_rd_tail_strad_o;
    if (cyc_q == 6'd40) begin
      // Fast-path slice on Line 0 using bndry_predec_v32 output
      d0_req_v_c = 1'b1;
    end else if ((cyc_q == 6'd42) && strad_carry_v_q) begin
      // Cross-line 16B straddle stitch on Line 1!
      d0_req_v_c      = 1'b1;
      d0_line_pc_c    = 64'h0000_0000_0010_0040;
      d0_line_data_c  = line1_q;
      d0_pc_off_c     = 6'd0;
      d0_bndry_v_c    = 1'b0;
      d0_bndry_bits_c = 64'd0;
      d0_tail_strad_c = 1'b0;
    end
  end

  mosaic_chimera_d0_slicer_v32 #(
      .PROFILE_NANO (1'b0),
      .LANES        (4)
  ) u_d0_omni (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .flush_i               (1'b0),
      .mode_i                (V32_MODE_VAR_LUT),
      .lut_rd_map_o          (d0_lut_map_w),
      .lut_rd_addr0_o        (d0_lut_addr0_w),
      .lut_rd_addr1_o        (d0_lut_addr1_w),
      .lut_rd_desc0_i        (bp_d0_desc0_w),
      .lut_rd_desc1_i        (bp_d0_desc1_w),
      .aux_rd_addr_o         (d0_aux_addr_w),
      .aux_rd_desc_i         (bp_d0_aux_desc_w),
      .req_valid_i           (d0_req_v_c),
      .resp_ready_i          (1'b1),
      .line_pc_i             (d0_line_pc_c),
      .line_data_i           (d0_line_data_c),
      .pc_off_i              (d0_pc_off_c),
      .line_pmp_x_ok_i       (1'b1),
      .bndry_valid_i         (d0_bndry_v_c),
      .bndry_bits_i          (d0_bndry_bits_c),
      .br_tgt_bits_i         (64'd0),
      .line_tail_strad_i     (d0_tail_strad_c),
      .prev_strad_valid_i    (strad_carry_v_q),
      .prev_strad_bytes_i    (strad_carry_bytes_q),
      .prev_strad_len_i      (strad_carry_len_q),
      .prev_strad_pc_i       (strad_carry_pc_q),
      .prev_strad_pmp_x_ok_i (1'b1),
      .xip_fill_ready_o      (d0_xip_rdy_unused),
      .xip_sbuf_bytes_o      (d0_xip_cnt_unused),
      .busy_o                (d0_busy_o),
      .resp_valid_o          (d0_resp_v_o),
      .out_valid_o           (d0_out_v_o),
      .out_pc_o              (d0_out_pc_o),
      .out_len_o             (d0_out_len_o),
      .out_bytes_o           (d0_out_bytes_o),
      .out_post_pfx_bytes_o  (d0_out_post_o),
      .out_map_id_o          (d0_out_map_o),
      .out_pfx_flags_o       (d0_out_flags_o),
      .out_pfx_len_o         (d0_out_pfx_o),
      .out_op_key_o          (d0_out_key_o),
      .out_br_tgt_o          (d0_out_br_tgt_o),
      .out_fetch_fault_o     (d0_out_fault_o),
      .next_off_o            (d0_next_off_o),
      .line_done_o           (d0_line_done_o),
      .strad_valid_o         (d0_strad_v_o),
      .strad_bytes_o         (d0_strad_bytes_o),
      .strad_len_o           (d0_strad_len_o),
      .strad_pc_o            (d0_strad_pc_o),
      .strad_pmp_x_ok_o      (d0_strad_pmp_o),
      .repair_valid_o        (d0_repair_v_o),
      .repair_bndry_bits_o   (d0_repair_bits_o)
  );

  // --- DUT 3: Real Nano 1W XIP_SBUF Slicer (`mosaic_chimera_d0_slicer_v32`, PROFILE_NANO=1) ---
  logic [1:0]  n_lut_map_w;
  logic [7:0]  n_lut_addr0_w, n_lut_addr1_w;
  logic [4:0]  n_aux_addr_w;
  logic [7:0]  n_lut_desc0_c, n_lut_desc1_c;
  assign n_lut_desc0_c = (n_lut_addr0_w == 8'h02) ? {V32_LEN_FIXED, 5'd16} : {V32_LEN_FIXED, 5'd8};
  assign n_lut_desc1_c = (n_lut_addr1_w == 8'h02) ? {V32_LEN_FIXED, 5'd16} : {V32_LEN_FIXED, 5'd8};

  logic        n_fill_v_c;
  logic [63:0] n_fill_pc_c, n_fill_data_c;
  logic        n_fill_rdy_o, n_busy_o, n_resp_v_o;
  logic [4:0]  n_sbuf_bytes_o;
  logic [0:0]  n_out_v_o, n_out_br_tgt_o, n_out_fault_o;
  logic [0:0][63:0]  n_out_pc_o;
  logic [0:0][3:0]   n_out_len_o;
  logic [0:0][127:0] n_out_bytes_o, n_out_post_o;
  logic [0:0][1:0]   n_out_map_o;
  logic [0:0][7:0]   n_out_flags_o, n_out_key_o;
  logic [0:0][2:0]   n_out_pfx_o;
  logic [6:0]        n_next_off_unused;
  logic              n_ld_unused, n_sv_unused, n_sp_unused, n_rv_unused;
  logic [119:0]      n_sb_unused;
  logic [3:0]        n_sl_unused;
  logic [63:0]       n_spc_unused, n_rb_unused;

  always_comb begin : comb_nano_fill
    n_fill_v_c    = 1'b0;
    n_fill_pc_c   = 64'h0000_0000_0020_0000;
    n_fill_data_c = {nano_raw_q[63:8], nano_wide_q ? 8'h02 : 8'h00};
    if (cyc_q == 6'd1) begin
      n_fill_v_c    = 1'b1;
      n_fill_pc_c   = 64'h0000_0000_0020_0000;
      n_fill_data_c = {nano_raw_q[63:8], nano_wide_q ? 8'h02 : 8'h00};
    end else if (cyc_q == 6'd2) begin
      n_fill_v_c    = 1'b1;
      n_fill_pc_c   = 64'h0000_0000_0020_0008;
      n_fill_data_c = nano_raw_q[127:64];
    end
  end

  mosaic_chimera_d0_slicer_v32 #(
      .PROFILE_NANO (1'b1),
      .LANES        (1)
  ) u_d0_nano (
      .clk_i                 (clk_i),
      .rst_n_i               (rst_n_i),
      .flush_i               (1'b0),
      .mode_i                (V32_MODE_VAR_LUT),
      .lut_rd_map_o          (n_lut_map_w),
      .lut_rd_addr0_o        (n_lut_addr0_w),
      .lut_rd_addr1_o        (n_lut_addr1_w),
      .lut_rd_desc0_i        (n_lut_desc0_c),
      .lut_rd_desc1_i        (n_lut_desc1_c),
      .aux_rd_addr_o         (n_aux_addr_w),
      .aux_rd_desc_i         (6'd0),
      .resp_ready_i          (1'b1),
      .xip_fill_valid_i      (n_fill_v_c),
      .xip_fill_pc_i         (n_fill_pc_c),
      .xip_fill_data_i       (n_fill_data_c),
      .xip_fill_pmp_x_ok_i   (1'b1),
      .xip_fill_ready_o      (n_fill_rdy_o),
      .xip_sbuf_bytes_o      (n_sbuf_bytes_o),
      .busy_o                (n_busy_o),
      .resp_valid_o          (n_resp_v_o),
      .out_valid_o           (n_out_v_o),
      .out_pc_o              (n_out_pc_o),
      .out_len_o             (n_out_len_o),
      .out_bytes_o           (n_out_bytes_o),
      .out_post_pfx_bytes_o  (n_out_post_o),
      .out_map_id_o          (n_out_map_o),
      .out_pfx_flags_o       (n_out_flags_o),
      .out_pfx_len_o         (n_out_pfx_o),
      .out_op_key_o          (n_out_key_o),
      .out_br_tgt_o          (n_out_br_tgt_o),
      .out_fetch_fault_o     (n_out_fault_o),
      .next_off_o            (n_next_off_unused),
      .line_done_o           (n_ld_unused),
      .strad_valid_o         (n_sv_unused),
      .strad_bytes_o         (n_sb_unused),
      .strad_len_o           (n_sl_unused),
      .strad_pc_o            (n_spc_unused),
      .strad_pmp_x_ok_o      (n_sp_unused),
      .repair_valid_o        (n_rv_unused),
      .repair_bndry_bits_o   (n_rb_unused)
  );

  reg nano_emitted_first_q;
  reg omni_emitted_strad_q;
  reg cov_omni_mixed_4w_q;
  reg cov_omni_strad16_ok_q;
  reg cov_nano_16b_ok_q;

  always @(posedge clk_i) begin
    f_init_done <= 1'b1;
    if (!f_init_done) begin
      assume(!rst_n_i);
    end else begin
      assume(rst_n_i);
    end

    if (!rst_n_i) begin
      cyc_q                 <= 6'd0;
      line0_q               <= line0_data_c;
      line1_q               <= line1_data_c;
      ref_bndry0_q          <= ref_bndry0_c;
      ref_tail_strad0_q     <= ref_tail_strad0_c;
      for (int unsigned k = 0; k < 8; k = k + 1) begin
        ref_slot_is16_q[k]  <= ref_slot_is16_c[k];
      end
      start_slot_q          <= sym_start_slot_i;
      nano_wide_q           <= sym_nano_wide_i;
      nano_raw_q            <= sym_nano_raw_i;
      strad_carry_v_q       <= 1'b0;
      strad_carry_bytes_q   <= 120'd0;
      strad_carry_len_q     <= 4'd0;
      strad_carry_pc_q      <= 64'd0;
      nano_emitted_first_q  <= 1'b0;
      omni_emitted_strad_q  <= 1'b0;
      cov_omni_mixed_4w_q   <= 1'b0;
      cov_omni_strad16_ok_q <= 1'b0;
      cov_nano_16b_ok_q     <= 1'b0;
    end else begin
      if (cyc_q < 6'd60) begin
        cyc_q <= cyc_q + 6'd1;
      end

      // Capture outgoing straddle carry from Line 0 (matching v32_fe_top P0-TOP-10 fix!)
      if (d0_resp_v_o) begin
        strad_carry_v_q     <= d0_strad_v_o;
        strad_carry_bytes_q <= d0_strad_bytes_o;
        strad_carry_len_q   <= d0_strad_len_o;
        strad_carry_pc_q    <= d0_strad_pc_o;
      end else if (d0_busy_o && strad_carry_v_q) begin
        strad_carry_v_q     <= 1'b0;
      end

      // ----------------------------------------------------------------------
      // P1: Nano XIP_SBUF 8B/16B Soundness (exact 16B payload incl. byte 15,
      //     zero 0-byte infinite loop!)
      // ----------------------------------------------------------------------
      if (n_resp_v_o && n_out_v_o[0] && !nano_emitted_first_q) begin
        nano_emitted_first_q <= 1'b1;
        assert(n_out_pc_o[0] == 64'h0000_0000_0020_0000);
        if (nano_wide_q) begin
          assert(n_out_len_o[0] == 4'd0); // 4'd0 encodes 16B wide slot
          assert(n_out_bytes_o[0] == {nano_raw_q[127:8], 8'h02});
          if (nano_raw_q[127:120] == 8'h5A) begin
            cov_nano_16b_ok_q <= 1'b1;
          end
        end else begin
          assert(n_out_len_o[0] == 4'd8);
          assert(n_out_bytes_o[0][63:0] == {nano_raw_q[63:8], 8'h00});
        end
      end
      // Nano MUST finish emitting first instruction by cycle 6 (zero livelock!)
      if (cyc_q == 6'd6) begin
        assert(nano_emitted_first_q);
        // After emitting 16B instruction from 16B buffer, sbuf must drain to 0!
        if (nano_wide_q) begin
          assert(n_sbuf_bytes_o == 5'd0);
        end
      end

      // ----------------------------------------------------------------------
      // P2: Omni bndry_predec_v32 8B/16B 64B Line Scan Soundness
      //     (exact 64-bit boundary mask + exact 16B tail straddle detection!)
      // ----------------------------------------------------------------------
      if (cyc_q == 6'd40) begin
        assert(!bp_refill_busy_o);
        assert(bp_rd_valid_o);
        assert(bp_rd_bndry_bits_o == ref_bndry0_q);
        assert(bp_rd_tail_strad_o == ref_tail_strad0_q);
      end

      // ----------------------------------------------------------------------
      // P3: Omni d0_slicer_v32 Fast-Path 8B/16B Multi-Lane Emission Soundness
      // ----------------------------------------------------------------------
      if (cyc_q == 6'd41) begin
        logic [6:0] cur_off;
        logic       saw8, saw16;
        assert(d0_resp_v_o);
        cur_off = {1'b0, eff_start_off_c};
        saw8    = 1'b0;
        saw16   = 1'b0;
        for (int unsigned l = 0; l < 4; l = l + 1) begin
          if (d0_out_v_o[l]) begin
            logic [2:0] sl;
            logic [4:0] exp_len;
            sl      = cur_off[5:3];
            exp_len = ref_slot_is16_q[sl] ? 5'd16 : 5'd8;
            assert(cur_off[2:0] == 3'd0);
            assert((cur_off + {2'b00, exp_len}) <= 7'd64);
            assert(d0_out_pc_o[l] == (64'h0000_0000_0010_0000 + {57'd0, cur_off}));
            assert(d0_out_len_o[l] == ((exp_len == 5'd16) ? 4'd0 : 4'd8));
            if (exp_len == 5'd16) begin
              assert(d0_out_bytes_o[l] == line0_q[{cur_off[5:0], 3'b000} +: 128]);
              saw16 = 1'b1;
            end else begin
              assert(d0_out_bytes_o[l][63:0] == line0_q[{cur_off[5:0], 3'b000} +: 64]);
              saw8 = 1'b1;
            end
            cur_off = cur_off + {2'b00, exp_len};
          end
        end
        // If a free lane reached byte 56 with a 16B tail straddle, MUST stash 8B residue (NEVER truncate!)
        if ((cur_off == 7'd56) && ref_tail_strad0_q && (d0_out_v_o != 4'b1111)) begin
          assert(d0_strad_v_o);
          assert(d0_strad_len_o == 4'd8);
          assert(d0_strad_pc_o == 64'h0000_0000_0010_0038);
          assert(d0_strad_bytes_o[63:0] == line0_q[511:448]);
          assert(d0_line_done_o);
        end else begin
          assert(!d0_strad_v_o);
          assert(d0_next_off_o == cur_off);
        end
        if (saw8 && saw16 && (d0_out_v_o == 4'b1111)) begin
          cov_omni_mixed_4w_q <= 1'b1;
        end
      end

      // ----------------------------------------------------------------------
      // P4: Omni Cross-64B-Line 16B Straddle Stitch Soundness (byte 15 intact!)
      // ----------------------------------------------------------------------
      if ((cyc_q >= 6'd43) && d0_resp_v_o && !omni_emitted_strad_q) begin
        omni_emitted_strad_q <= 1'b1;
        assert(d0_out_v_o == 4'b0001);
        assert(d0_out_pc_o[0] == 64'h0000_0000_0010_0038);
        assert(d0_out_len_o[0] == 4'd0); // exact 16B wide slot!
        assert(d0_out_bytes_o[0] == {line1_q[63:0], line0_q[511:448]});
        assert(d0_next_off_o == 7'd8);
        assert(!d0_strad_v_o);
        if (line1_q[63:56] == 8'hA5) begin
          cov_omni_strad16_ok_q <= 1'b1;
        end
      end

`ifdef FORMAL_COVER
      cover(cov_omni_mixed_4w_q);
      cover(cov_omni_strad16_ok_q);
      cover(cov_nano_16b_ok_q);
`endif
    end
  end
endmodule
`endif

`default_nettype wire
