// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/formal_w15_v58/w15_clint_plic_rt_v58_formal.sv
// Real-RTL SymbiYosys Formal Proof Harness for Lake Wingra v5.8 Linux-RT
// `w15_clint.sv` + `w15_plic.sv` (`rtl/linux_soc/`).
//
// Proves unconditionally (unbounded k-induction + reachable covers + 4 real-RTL
// negative-control mutants):
//   A. CLINT (`w15_clint.sv`):
//      1. Wishbone B4 protocol safety (`wb_ack_o => wb_cyc_i && wb_stb_i`,
//         1-cycle response, abort-safe on `!wb_cyc_i`).
//      2. Monotonic `mtime_o` increment (`+1/clk` whenever not explicitly written).
//      3. Exact `mtip_o == (mtime_o >= mtimecmp_q)` unconditionally on EVERY cycle
//         (zero 1-cycle stale-IRQ window across reset, normal ticks, atomic 64b
//         writes, AND 32b split writes at `+0x4000` / `+0x4004`).
//      4. 32-bit split-write lane isolation on `mtimecmp` (lower/upper preservation).
//      5. `msip_o` write-strobe isolation (`sw` to `0x0200_0004` never touches `msip`).
//   B. PLIC (`w15_plic.sv`, `NUM_SRCS=15`, `PRIO_W=3`, M-mode Ctx0 + S-mode Ctx1):
//      1. Wishbone B4 protocol safety + `{rdata32, rdata32}` lane replication.
//      2. Gateway mutual exclusion: `!(ip_q[id] && claimed_q[id])` for all IDs 1..15.
//      3. Priority arbitration & lowest-ID tie-break for BOTH Ctx0 (`meip_o`) &
//         Ctx1 (`seip_o`), plus completeness (zero silent IRQ drop).
//      4. Atomic claim clears `ip_q[w]`, locks `claimed_q[w]`, isolates all `j != w`.
//      5. Zero lost interrupt on valid completion when level source stays asserted.
//      6. M-mode vs S-mode context isolation & invalid-context complete rejection.
// ============================================================================

`resetall
`default_nettype none

module w15_clint_plic_rt_v58_formal #(
  parameter int unsigned NUM_SRCS = 15,
  parameter int unsigned PRIO_W   = 3
) (
  input  logic                clk_i,
  input  logic                rst_i,

  // CLINT Wishbone Slave inputs
  input  logic                c_wb_cyc_i,
  input  logic                c_wb_stb_i,
  input  logic                c_wb_we_i,
  input  logic [15:0]         c_wb_adr_i,
  input  logic [63:0]         c_wb_dat_i,
  input  logic [7:0]          c_wb_sel_i,

  // PLIC Wishbone Slave & IRQ inputs
  input  logic                p_wb_cyc_i,
  input  logic                p_wb_stb_i,
  input  logic                p_wb_we_i,
  input  logic [21:0]         p_wb_adr_i,
  input  logic [63:0]         p_wb_dat_i,
  input  logic [7:0]          p_wb_sel_i,
  input  logic [NUM_SRCS:1]   irq_src_i
);

  // ---------------------------------------------------------------------------
  // 1. Instantiate REAL `w15_clint` & `w15_plic`
  // ---------------------------------------------------------------------------
  logic        c_wb_stall_w, c_wb_ack_w, c_wb_err_w;
  logic [63:0] c_wb_dat_w;
  logic [63:0] mtime_w;
  logic        mtip_w, msip_w;

  w15_clint u_clint (
    .clk_i      (clk_i),
    .rst_i      (rst_i),
    .wb_cyc_i   (c_wb_cyc_i),
    .wb_stb_i   (c_wb_stb_i),
    .wb_we_i    (c_wb_we_i),
    .wb_adr_i   (c_wb_adr_i),
    .wb_dat_i   (c_wb_dat_i),
    .wb_sel_i   (c_wb_sel_i),
    .wb_stall_o (c_wb_stall_w),
    .wb_ack_o   (c_wb_ack_w),
    .wb_err_o   (c_wb_err_w),
    .wb_dat_o   (c_wb_dat_w),
    .mtime_o    (mtime_w),
    .mtip_o     (mtip_w),
    .msip_o     (msip_w)
  );

  logic        p_wb_stall_w, p_wb_ack_w, p_wb_err_w;
  logic [63:0] p_wb_dat_w;
  logic        meip_w, seip_w;

  w15_plic #(
    .NUM_SRCS (NUM_SRCS),
    .PRIO_W   (PRIO_W)
  ) u_plic (
    .clk_i      (clk_i),
    .rst_i      (rst_i),
    .wb_cyc_i   (p_wb_cyc_i),
    .wb_stb_i   (p_wb_stb_i),
    .wb_we_i    (p_wb_we_i),
    .wb_adr_i   (p_wb_adr_i),
    .wb_dat_i   (p_wb_dat_i),
    .wb_sel_i   (p_wb_sel_i),
    .wb_stall_o (p_wb_stall_w),
    .wb_ack_o   (p_wb_ack_w),
    .wb_err_o   (p_wb_err_w),
    .wb_dat_o   (p_wb_dat_w),
    .irq_src_i  (irq_src_i),
    .meip_o     (meip_w),
    .seip_o     (seip_w)
  );

  // ---------------------------------------------------------------------------
  // 2. Minimal Non-Vacuous Wishbone Master Assumptions
  // ---------------------------------------------------------------------------
  reg f_past_valid = 1'b0;
  reg f_c_inflight_q = 1'b0;
  reg f_p_inflight_q = 1'b0;
  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;
    if (rst_i) begin
      f_c_inflight_q <= 1'b0;
      f_p_inflight_q <= 1'b0;
    end else begin
      f_c_inflight_q <= c_wb_cyc_i && c_wb_stb_i && !c_wb_stall_w;
      f_p_inflight_q <= p_wb_cyc_i && p_wb_stb_i && !p_wb_stall_w;
    end
  end

  always @(*) begin
    if (!f_past_valid) assume (rst_i);
    // Standard WB B4 invariant: stb implies cyc.
    // Deliberately does NOT assume stb stays high during ACK, proving BOTH
    // Classic WB and Pipelined WB B4 (`tang_axi4_smart_hub` 1c stb pulse)!
    if (c_wb_stb_i) assume (c_wb_cyc_i);
    if (p_wb_stb_i) assume (p_wb_cyc_i);
  end

  // ---------------------------------------------------------------------------
  // 3. CLINT Formal Safety & Liveness Properties
  // ---------------------------------------------------------------------------
  wire c_fire_c = !rst_i && c_wb_cyc_i && c_wb_stb_i && !c_wb_stall_w;
  wire c_wr_mtime_c    = c_fire_c && c_wb_we_i && (c_wb_adr_i[15:3] == 13'h17FF) && (c_wb_sel_i != 8'h00);
  wire c_wr_mtimecmp_c = c_fire_c && c_wb_we_i && (c_wb_adr_i[15:3] == 13'h0800);
  wire c_wr_msip_hi_c  = c_fire_c && c_wb_we_i && (c_wb_adr_i[15:3] == 13'h0000) &&
                         ((c_wb_adr_i[2] == 1'b1) || (c_wb_sel_i[0] == 1'b0));

  always @(posedge clk_i) begin
    if (f_past_valid && $past(rst_i)) begin
      assert (mtime_w == 64'd0);
      assert (u_clint.mtimecmp_q == 64'hFFFF_FFFF_FFFF_FFFF);
      assert (msip_w == 1'b0);
      assert (mtip_w == 1'b0);
      assert (!c_wb_ack_w);
    end

    if (f_past_valid) begin
      // Exact cycle-accurate MTIP invariant (holds on EVERY cycle including split writes!)
      assert (mtip_w == (mtime_w >= u_clint.mtimecmp_q));
      assert (!c_wb_err_w);

      if (!rst_i) begin
        assert (f_c_inflight_q == u_clint.wb_ack_q);
        if (c_wb_ack_w) begin
          assert (c_wb_cyc_i && f_c_inflight_q);
        end
        if (!$past(rst_i) && !$past(c_wb_cyc_i)) begin
          assert (!c_wb_ack_w && !c_wb_stall_w);
        end

        if (!$past(rst_i)) begin
          // Monotonic +1/clk mtime increment whenever not explicitly written
          if (!$past(c_wr_mtime_c)) begin
            assert (mtime_w == ($past(mtime_w) + 64'd1));
          end

          // 32-bit split-write lane isolation on mtimecmp:
          // Lower-word write preserves upper 32 bits
          if ($past(c_wr_mtimecmp_c && !c_wb_adr_i[2] && (c_wb_sel_i == 8'h0F))) begin
            assert (u_clint.mtimecmp_q[63:32] == $past(u_clint.mtimecmp_q[63:32]));
            assert (u_clint.mtimecmp_q[31:0]  == $past(c_wb_dat_i[31:0]));
          end
          // Upper-word write (NPIPE sel=8'hF0 OR 1.0-LSU adr[2]=1, sel=8'h0F) preserves lower 32 bits
          if ($past(c_wr_mtimecmp_c && (c_wb_sel_i == 8'hF0))) begin
            assert (u_clint.mtimecmp_q[31:0]  == $past(u_clint.mtimecmp_q[31:0]));
            assert (u_clint.mtimecmp_q[63:32] == $past(c_wb_dat_i[63:32]));
          end
          if ($past(c_wr_mtimecmp_c && c_wb_adr_i[2] && (c_wb_sel_i == 8'h0F))) begin
            assert (u_clint.mtimecmp_q[31:0]  == $past(u_clint.mtimecmp_q[31:0]));
            assert (u_clint.mtimecmp_q[63:32] == $past(c_wb_dat_i[31:0]));
          end

          // MSIP isolation: writing +0x0004 (or any write with byte-0 strobed off) NEVER mutates msip!
          if ($past(c_wr_msip_hi_c)) begin
            assert (msip_w == $past(msip_w));
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 4. PLIC Formal Priority Arbitration, Gateway & Context Isolation Properties
  // ---------------------------------------------------------------------------
  wire p_fire_c = !rst_i && p_wb_cyc_i && p_wb_stb_i && !p_wb_stall_w;

  // Independent golden eligibility predicates for all sources 1..NUM_SRCS
  logic [NUM_SRCS:1] f_elig0_c, f_elig1_c;
  always_comb begin
    for (int id = 1; id <= NUM_SRCS; id++) begin
      f_elig0_c[id] = u_plic.ip_q[id] && u_plic.en_ctx0_q[id] &&
                      (u_plic.prio_q[id] != '0) && (u_plic.prio_q[id] > u_plic.thresh_ctx0_q);
      f_elig1_c[id] = u_plic.ip_q[id] && u_plic.en_ctx1_q[id] &&
                      (u_plic.prio_q[id] != '0) && (u_plic.prio_q[id] > u_plic.thresh_ctx1_q);
    end
  end

  always @(posedge clk_i) begin
    if (f_past_valid && $past(rst_i)) begin
      assert (u_plic.ip_q      == '0);
      assert (u_plic.claimed_q == '0);
      assert (meip_w           == 1'b0);
      assert (seip_w           == 1'b0);
      assert (!p_wb_ack_w);
    end

    if (f_past_valid) begin
      assert (!p_wb_err_w);

      // Gateway mutual exclusion invariant: a source is NEVER simultaneously pending AND claimed!
      for (int id = 1; id <= NUM_SRCS; id++) begin
        assert (!(u_plic.ip_q[id] && u_plic.claimed_q[id]));
      end

      // Context 0 (M-mode) priority arbitration + lowest-ID tie-break + completeness
      assert (meip_w == (|f_elig0_c));
      if (u_plic.ctx0_best_id_c != '0) begin
        assert (u_plic.ctx0_best_id_c <= NUM_SRCS);
        assert (f_elig0_c[u_plic.ctx0_best_id_c]);
        for (int j = 1; j <= NUM_SRCS; j++) begin
          if (f_elig0_c[j]) begin
            assert (u_plic.prio_q[j] <= u_plic.prio_q[u_plic.ctx0_best_id_c]);
            if (u_plic.prio_q[j] == u_plic.prio_q[u_plic.ctx0_best_id_c]) begin
              assert (u_plic.ctx0_best_id_c <= j);
            end
          end
        end
      end else begin
        assert (f_elig0_c == '0);
      end

      // Context 1 (S-mode) priority arbitration + lowest-ID tie-break + completeness
      assert (seip_w == (|f_elig1_c));
      if (u_plic.ctx1_best_id_c != '0) begin
        assert (u_plic.ctx1_best_id_c <= NUM_SRCS);
        assert (f_elig1_c[u_plic.ctx1_best_id_c]);
        for (int j = 1; j <= NUM_SRCS; j++) begin
          if (f_elig1_c[j]) begin
            assert (u_plic.prio_q[j] <= u_plic.prio_q[u_plic.ctx1_best_id_c]);
            if (u_plic.prio_q[j] == u_plic.prio_q[u_plic.ctx1_best_id_c]) begin
              assert (u_plic.ctx1_best_id_c <= j);
            end
          end
        end
      end else begin
        assert (f_elig1_c == '0);
      end

      if (!rst_i) begin
        assert (f_p_inflight_q == u_plic.wb_ack_q);
        if (p_wb_ack_w) begin
          assert (p_wb_cyc_i && f_p_inflight_q);
          if (!$past(p_wb_we_i)) begin
            assert (p_wb_dat_w[63:32] == p_wb_dat_w[31:0]);
          end
        end
        if (!$past(rst_i) && !$past(p_wb_cyc_i)) begin
          assert (!p_wb_ack_w && !p_wb_stall_w);
        end

        if (!$past(rst_i)) begin
          // Atomic Claim clears pending bit, locks gateway, and preserves other sources
          if ($past(p_fire_c && !p_wb_we_i && u_plic.is_cc0_reg_c && (u_plic.ctx0_best_id_c != '0))) begin
            assert (u_plic.ip_q[$past(u_plic.ctx0_best_id_c)]      == 1'b0);
            assert (u_plic.claimed_q[$past(u_plic.ctx0_best_id_c)] == 1'b1);
            for (int j = 1; j <= NUM_SRCS; j++) begin
              if (j != int'($past(u_plic.ctx0_best_id_c))) begin
                assert (u_plic.claimed_q[j] == $past(u_plic.claimed_q[j]));
                if ($past(u_plic.ip_q[j])) assert (u_plic.ip_q[j] == 1'b1);
              end
            end
          end
          if ($past(p_fire_c && !p_wb_we_i && u_plic.is_cc1_reg_c && (u_plic.ctx1_best_id_c != '0))) begin
            assert (u_plic.ip_q[$past(u_plic.ctx1_best_id_c)]      == 1'b0);
            assert (u_plic.claimed_q[$past(u_plic.ctx1_best_id_c)] == 1'b1);
          end

          // Valid completion unlocks gateway AND immediately re-pends if level source stays high!
          for (int id = 1; id <= NUM_SRCS; id++) begin
            if ($past(u_plic.comp_clr_c[id])) begin
              assert (u_plic.claimed_q[id] == 1'b0);
              if ($past(irq_src_i[id])) begin
                assert (u_plic.ip_q[id] == 1'b1);
              end
            end
          end

          // Context isolation: S-mode (Ctx1) writes NEVER mutate M-mode (Ctx0) enables/threshold, & vice versa
          if ($past(p_fire_c && p_wb_we_i && (u_plic.is_en1_reg_c || u_plic.is_thr1_reg_c))) begin
            assert (u_plic.en_ctx0_q     == $past(u_plic.en_ctx0_q));
            assert (u_plic.thresh_ctx0_q == $past(u_plic.thresh_ctx0_q));
          end
          if ($past(p_fire_c && p_wb_we_i && (u_plic.is_en0_reg_c || u_plic.is_thr0_reg_c))) begin
            assert (u_plic.en_ctx1_q     == $past(u_plic.en_ctx1_q));
            assert (u_plic.thresh_ctx1_q == $past(u_plic.thresh_ctx1_q));
          end

          // Invalid completion from disabled context MUST NOT unlock claimed_q[id]
          for (int id = 1; id <= NUM_SRCS; id++) begin
            if ($past(p_fire_c && p_wb_we_i && u_plic.is_cc1_reg_c &&
                      (u_plic.eff_wdata_c == 32'(id)) && !u_plic.en_ctx1_q[id])) begin
              assert (u_plic.claimed_q[id] == $past(u_plic.claimed_q[id]));
            end
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // 5. Non-Vacuity Reachability Covers
  // ---------------------------------------------------------------------------
`ifdef FORMAL_COVER
  always @(posedge clk_i) begin
    if (f_past_valid && !rst_i && !$past(rst_i)) begin
      // Cover 1: CLINT mtip rises via monotonic mtime increment
      cover (!$past(mtip_w) && mtip_w && !$past(c_wr_mtime_c) && !$past(c_wr_mtimecmp_c));
      // Cover 2: CLINT mtip clears via 32-bit upper split write to +0x4004
      cover ($past(mtip_w) && !mtip_w && $past(c_wr_mtimecmp_c && (c_wb_sel_i == 8'hF0)));
      // Cover 3: CLINT write to +0x0004 while msip==1 keeps msip==1
      cover ($past(c_wr_msip_hi_c && msip_w) && msip_w);
      // Cover 4: PLIC equal-priority tie-break (ID 2 & ID 5 both eligible with equal prio -> ID 2 wins!)
      cover (f_elig0_c[2] && f_elig0_c[5] && (u_plic.prio_q[2] == u_plic.prio_q[5]) &&
             (u_plic.ctx0_best_id_c == 4'd2));
      // Cover 5: PLIC higher-priority higher-ID preempts lower-ID (ID 3 prio > ID 1 prio -> ID 3 wins!)
      cover (f_elig0_c[1] && f_elig0_c[3] && (u_plic.prio_q[3] > u_plic.prio_q[1]) &&
             (u_plic.ctx0_best_id_c == 4'd3));
      // Cover 6: PLIC completion with level source still asserted immediately re-pends!
      cover ($past(u_plic.comp_clr_c[2] && irq_src_i[2]) && !u_plic.claimed_q[2] && u_plic.ip_q[2]);
      // Cover 7: Simultaneous M-mode & S-mode different winning IRQ IDs!
      cover (meip_w && seip_w && (u_plic.ctx0_best_id_c != u_plic.ctx1_best_id_c));
    end
  end
`endif

endmodule : w15_clint_plic_rt_v58_formal

`default_nettype wire
